#!/usr/bin/env bash
# Repair the existing pf-svc-user Neon runtime role and publish its secret safely.
#
# The script has two modes:
#   repair  - validates the database, applies grants, rotates the role password,
#             and stores the runtime URL in an ignored 0600 local file.
#   publish - publishes that local runtime URL to Secret Manager without
#             connecting to Neon.
#
# Required for repair:
#   NEON_DATABASE_URL  administrative PostgreSQL URL, loaded locally.
#
# Required for publish:
#   GCP_PROJECT_ID and the local runtime URL file created by repair.
#
# Usage with the VPN disconnected and proxies unset:
#   set -a; source secrets/neon.env; set +a
#   ./scripts/repair_pf_svc_user_runtime_role.sh repair
#   unset HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy
#   GCP_PROJECT_ID=coreassistant-474022 \
#     ./scripts/repair_pf_svc_user_runtime_role.sh publish

set -euo pipefail

MODE="${1:-}"
ROLE_NAME="${PF_SVC_USER_ROLE:-pf_svc_user_runtime}"
SCHEMA_OWNER_ROLE="${PF_SCHEMA_OWNER_ROLE:-pf_schema_owner}"
SECRET_NAME="${GCP_SECRET_NAME:-PF_SVC_USER_DATABASE_URL}"
RUNTIME_URL_FILE="${PF_SVC_USER_RUNTIME_URL_FILE:-secrets/.pf-svc-user-runtime-url}"

if [[ "$MODE" != "repair" && "$MODE" != "publish" ]]; then
  echo "Usage: $0 repair|publish" >&2
  exit 64
fi

if [[ ! "$ROLE_NAME" =~ ^[a-z][a-z0-9_]{0,62}$ ]]; then
  echo "Invalid PF_SVC_USER_ROLE." >&2
  exit 64
fi
if [[ ! "$SCHEMA_OWNER_ROLE" =~ ^[a-z][a-z0-9_]{0,62}$ ]]; then
  echo "Invalid PF_SCHEMA_OWNER_ROLE." >&2
  exit 64
fi

if [[ "$MODE" == "publish" ]]; then
  : "${GCP_PROJECT_ID:?GCP_PROJECT_ID is required for publish}"
  if [[ ! -s "$RUNTIME_URL_FILE" ]]; then
    echo "Runtime URL file not found: $RUNTIME_URL_FILE" >&2
    exit 1
  fi
  if ! command -v gcloud >/dev/null 2>&1; then
    echo "gcloud is required for publish." >&2
    exit 1
  fi
  if gcloud secrets describe "$SECRET_NAME" --project="$GCP_PROJECT_ID" >/dev/null 2>&1; then
    gcloud secrets versions add "$SECRET_NAME" \
      --project="$GCP_PROJECT_ID" --data-file="$RUNTIME_URL_FILE" >/dev/null
  else
    gcloud secrets create "$SECRET_NAME" \
      --project="$GCP_PROJECT_ID" --replication-policy=automatic \
      --data-file="$RUNTIME_URL_FILE" >/dev/null
  fi
  rm -f "$RUNTIME_URL_FILE"
  printf 'Published Secret Manager secret: %s\n' "$SECRET_NAME"
  exit 0
fi

if [[ -n "${PF_SCHEMA_OWNER_DATABASE_URL:-}" ]]; then
  DATABASE_URL="$PF_SCHEMA_OWNER_DATABASE_URL"
elif [[ -n "${NEON_DATABASE_URL:-}" ]]; then
  DATABASE_URL="$NEON_DATABASE_URL"
else
  echo "PF_SCHEMA_OWNER_DATABASE_URL or NEON_DATABASE_URL is required for repair." >&2
  exit 64
fi
if [[ "$DATABASE_URL" == postgresql+asyncpg://* ]]; then
  DATABASE_URL="postgresql://${DATABASE_URL#postgresql+asyncpg://}"
fi
export DATABASE_URL
if [[ -n "${NEON_DATABASE_URL:-}" ]]; then
  ADMIN_DATABASE_URL="$NEON_DATABASE_URL"
  if [[ "$ADMIN_DATABASE_URL" == postgresql+asyncpg://* ]]; then
    ADMIN_DATABASE_URL="postgresql://${ADMIN_DATABASE_URL#postgresql+asyncpg://}"
  fi
else
  ADMIN_DATABASE_URL=""
fi
if ! command -v psql >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
  echo "psql and openssl are required for repair." >&2
  exit 1
fi

if [[ -e "$RUNTIME_URL_FILE" ]]; then
  echo "Runtime URL file already exists: $RUNTIME_URL_FILE" >&2
  echo "Publish it or remove it through the approved local secret process before retrying." >&2
  exit 2
fi

role_exists="$(PGCONNECT_TIMEOUT=15 psql "$DATABASE_URL" -X -At \
  -v ON_ERROR_STOP=1 -c "SELECT 1 FROM pg_roles WHERE rolname = '$ROLE_NAME';")" || {
  echo "Unable to connect to Neon or query PostgreSQL role metadata." >&2
  echo "Run this phase with the VPN disconnected and proxies unset." >&2
  exit 1
}
if [[ "$role_exists" != "1" ]]; then
  echo "Role does not exist: $ROLE_NAME" >&2
  exit 1
fi

database_name="$(PGCONNECT_TIMEOUT=15 psql "$DATABASE_URL" -X -At \
  -v ON_ERROR_STOP=1 -c 'SELECT current_database();')"
if [[ ! "$database_name" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
  echo "Unexpected database identifier returned by PostgreSQL." >&2
  exit 1
fi

missing_tables="$(PGCONNECT_TIMEOUT=15 psql "$DATABASE_URL" -X -At \
  -v ON_ERROR_STOP=1 <<SQL
WITH required(name) AS (
  VALUES
    ('USR_USER'),
    ('USR_REGISTRATION_ALLOWLIST'),
    ('USR_WORKSPACE'),
    ('USR_WORKSPACE_MEMBER'),
    ('USR_WORKSPACE_INVITATION'),
    ('USR_IDENTITY_ACTION_OUTBOX')
)
SELECT string_agg(required.name, ', ' ORDER BY required.name)
FROM required
LEFT JOIN pg_class ON pg_class.relname = required.name
LEFT JOIN pg_namespace ON pg_namespace.oid = pg_class.relnamespace
  AND pg_namespace.nspname = 'public'
WHERE pg_class.oid IS NULL OR pg_namespace.oid IS NULL;
SQL
)"
if [[ -n "$missing_tables" ]]; then
  echo "Required USR_ tables are missing: $missing_tables" >&2
  echo "Check NEON_DATABASE_URL branch/database and apply pf-db migrations first." >&2
  exit 1
fi

ROLE_PASSWORD="$(openssl rand -base64 48 | tr -d '\n' | tr '/+' '_-')"

# Grants run before password rotation. The schema owner must be assumable by
# the administrative connection; otherwise the role remains unchanged.
if [[ -z "$ADMIN_DATABASE_URL" ]]; then
  echo "Source secrets/neon.env as well as secrets/pf-schema-owner.env." >&2
  echo "neondb_owner must grant CONNECT and schema USAGE." >&2
  exit 1
fi
PGCONNECT_TIMEOUT=15 psql "$ADMIN_DATABASE_URL" -X -v ON_ERROR_STOP=1 -c \
  "GRANT CONNECT ON DATABASE \"$database_name\" TO \"$ROLE_NAME\"; GRANT USAGE ON SCHEMA public TO \"$ROLE_NAME\";"

PGCONNECT_TIMEOUT=15 psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 <<SQL
GRANT SELECT ON TABLE "USR_REGISTRATION_ALLOWLIST" TO "$ROLE_NAME";
GRANT SELECT, INSERT, UPDATE ON TABLE
  "USR_USER", "USR_WORKSPACE", "USR_WORKSPACE_MEMBER",
  "USR_WORKSPACE_INVITATION", "USR_IDENTITY_ACTION_OUTBOX"
TO "$ROLE_NAME";
SELECT format('GRANT USAGE, SELECT ON SEQUENCE %I.%I TO %I',
              sequence_schema, sequence_name, '$ROLE_NAME')
FROM information_schema.sequences
WHERE sequence_schema = 'public' AND sequence_name LIKE 'USR_%';
\gexec
RESET ROLE;
SQL

missing_privileges="$(PGCONNECT_TIMEOUT=15 psql "$DATABASE_URL" -X -At \
  -v ON_ERROR_STOP=1 -c "
WITH required(table_name, privilege) AS (
  VALUES
    ('USR_REGISTRATION_ALLOWLIST', 'SELECT'),
    ('USR_USER', 'SELECT'), ('USR_USER', 'INSERT'), ('USR_USER', 'UPDATE'),
    ('USR_WORKSPACE', 'SELECT'), ('USR_WORKSPACE', 'INSERT'), ('USR_WORKSPACE', 'UPDATE'),
    ('USR_WORKSPACE_MEMBER', 'SELECT'), ('USR_WORKSPACE_MEMBER', 'INSERT'), ('USR_WORKSPACE_MEMBER', 'UPDATE'),
    ('USR_WORKSPACE_INVITATION', 'SELECT'), ('USR_WORKSPACE_INVITATION', 'INSERT'), ('USR_WORKSPACE_INVITATION', 'UPDATE'),
    ('USR_IDENTITY_ACTION_OUTBOX', 'SELECT'), ('USR_IDENTITY_ACTION_OUTBOX', 'INSERT'), ('USR_IDENTITY_ACTION_OUTBOX', 'UPDATE')
)
SELECT count(*)
FROM required
WHERE NOT has_table_privilege('$ROLE_NAME', format('public.%I', table_name), privilege);
")" || {
  echo "Unable to verify grants on the Neon USR_ tables." >&2
  exit 1
}
if [[ "$missing_privileges" != "0" ]]; then
  echo "Required table grants are still missing: $missing_privileges" >&2
  echo "Use the pf-db owner/migration connection, not a runtime role." >&2
  exit 1
fi

PGCONNECT_TIMEOUT=15 psql "$ADMIN_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -c "ALTER ROLE $ROLE_NAME PASSWORD '$ROLE_PASSWORD';"

mkdir -p "$(dirname "$RUNTIME_URL_FILE")"
export ROLE_NAME ROLE_PASSWORD
python3 - "$RUNTIME_URL_FILE" <<PY
import os
import stat
import sys
from pathlib import Path
from urllib.parse import quote, urlsplit, urlunsplit

source = os.environ["DATABASE_URL"]
parts = urlsplit(source)
if not parts.hostname or not parts.path:
    raise SystemExit("NEON_DATABASE_URL must include host and database path")
scheme = "postgresql+asyncpg" if parts.scheme == "postgresql" else parts.scheme
password = quote(os.environ["ROLE_PASSWORD"], safe="")
role_name = os.environ["ROLE_NAME"]
userinfo = quote(role_name, safe="") + ":" + password + "@"
host = parts.hostname + (f":{parts.port}" if parts.port else "")
url = urlunsplit((scheme, userinfo + host, parts.path, parts.query, parts.fragment))
path = Path(sys.argv[1])
path.write_text(url + "\n", encoding="utf-8")
path.chmod(stat.S_IRUSR | stat.S_IWUSR)
PY

unset ROLE_PASSWORD
printf 'Role grants repaired. Runtime URL staged at %s\n' "$RUNTIME_URL_FILE"
printf 'Run the publish mode only after confirming GCP connectivity and proxy settings.\n'
