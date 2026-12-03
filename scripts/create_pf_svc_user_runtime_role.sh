#!/usr/bin/env bash
# Create the dedicated pf-svc-user Neon runtime role and least-privilege grants.
#
# Run this script from modules/pf-db while the Neon database is reachable and the
# administrative connection is available locally. It never prints connection URLs
# or generated passwords.
#
# Required environment:
#   NEON_DATABASE_URL  administrative PostgreSQL URL, loaded locally from secrets/neon.env
#
# Optional environment:
#   PF_SVC_USER_ROLE       role name (default: pf_svc_user_runtime)
#   GCP_PROJECT_ID         GCP project for Secret Manager publication
#   GCP_SECRET_NAME        Secret Manager name (default: PF_SVC_USER_DATABASE_URL)
#   SKIP_SECRET_PUBLICATION=true  create the role only
#
# Example:
#   set -a; source secrets/neon.env; set +a
#   GCP_PROJECT_ID=coreassistant-474022 \
#     ./scripts/create_pf_svc_user_runtime_role.sh

set -euo pipefail

: "${NEON_DATABASE_URL:?NEON_DATABASE_URL must be available locally}"

ROLE_NAME="${PF_SVC_USER_ROLE:-pf_svc_user_runtime}"
SECRET_NAME="${GCP_SECRET_NAME:-PF_SVC_USER_DATABASE_URL}"
SKIP_SECRET_PUBLICATION="${SKIP_SECRET_PUBLICATION:-false}"

if [[ ! "$ROLE_NAME" =~ ^[a-z][a-z0-9_]{0,62}$ ]]; then
  echo "Invalid PF_SVC_USER_ROLE: use lowercase letters, digits, and underscores." >&2
  exit 1
fi

if ! command -v psql >/dev/null 2>&1; then
  echo "psql is required." >&2
  exit 1
fi

if ! command -v openssl >/dev/null 2>&1; then
  echo "openssl is required to generate the runtime password." >&2
  exit 1
fi

if [[ "$SKIP_SECRET_PUBLICATION" != "true" ]] && ! command -v gcloud >/dev/null 2>&1; then
  echo "gcloud is required unless SKIP_SECRET_PUBLICATION=true." >&2
  exit 1
fi

ROLE_PASSWORD="$(openssl rand -base64 48 | tr -d '\n' | tr '/+' '_-')"
export ROLE_NAME ROLE_PASSWORD
created_role=false
cleanup_on_failure() {
  status=$?
  if [[ "$status" -ne 0 && "$created_role" == "true" ]]; then
    PGCONNECT_TIMEOUT=15 psql "$NEON_DATABASE_URL" -X -v ON_ERROR_STOP=0 \
      -c "DROP OWNED BY \"$ROLE_NAME\"; DROP ROLE \"$ROLE_NAME\";" >/dev/null 2>&1 || true
  fi
  exit "$status"
}
trap cleanup_on_failure EXIT

# Fail before changing anything if the role already exists. This avoids rotating a
# credential that may already be used by a deployed service.
database_name="$(PGCONNECT_TIMEOUT=15 psql "$NEON_DATABASE_URL" -X -At -v ON_ERROR_STOP=1 \
  -c "SELECT current_database();")"
if [[ ! "$database_name" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
  echo "Unexpected database identifier returned by PostgreSQL." >&2
  exit 1
fi
role_exists="$(PGCONNECT_TIMEOUT=15 psql "$NEON_DATABASE_URL" -X -At -v ON_ERROR_STOP=1 \
  -c "SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '$ROLE_NAME');")"
if [[ "$role_exists" == "t" ]]; then
  echo "Role already exists: $ROLE_NAME. No changes made." >&2
  exit 2
fi

PGCONNECT_TIMEOUT=15 psql "$NEON_DATABASE_URL" -X -v ON_ERROR_STOP=1 <<SQL
CREATE ROLE "$ROLE_NAME" LOGIN PASSWORD '$ROLE_PASSWORD'
  NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT;

GRANT CONNECT ON DATABASE "$database_name" TO "$ROLE_NAME";
GRANT USAGE ON SCHEMA public TO "$ROLE_NAME";

GRANT SELECT ON TABLE
  "USR_REGISTRATION_ALLOWLIST"
TO "$ROLE_NAME";

GRANT SELECT, INSERT, UPDATE ON TABLE
  "USR_USER",
  "USR_WORKSPACE",
  "USR_WORKSPACE_MEMBER",
  "USR_WORKSPACE_INVITATION",
  "USR_IDENTITY_ACTION_OUTBOX"
TO "$ROLE_NAME";

SELECT format('GRANT USAGE, SELECT ON SEQUENCE %I.%I TO %I',
              sequence_schema, sequence_name, '$ROLE_NAME')
FROM information_schema.sequences
WHERE sequence_schema = 'public' AND sequence_name LIKE 'USR_%';
\gexec
SQL
created_role=true

if [[ "$SKIP_SECRET_PUBLICATION" == "true" ]]; then
  echo "Created role and grants: $ROLE_NAME"
  echo "Secret publication skipped. Store the generated runtime URL through the approved secret process."
  trap - EXIT
  exit 0
fi

: "${GCP_PROJECT_ID:?GCP_PROJECT_ID is required unless SKIP_SECRET_PUBLICATION=true}"

runtime_url="$(python3 - <<'PY'
import os
from urllib.parse import quote, urlsplit, urlunsplit

source = os.environ["NEON_DATABASE_URL"]
parts = urlsplit(source)
if not parts.hostname or not parts.path:
    raise SystemExit("NEON_DATABASE_URL must include a host and database path")
scheme = parts.scheme
if scheme == "postgresql":
    scheme = "postgresql+asyncpg"
password = quote(os.environ["ROLE_PASSWORD"], safe="")
userinfo = f"{quote(os.environ['ROLE_NAME'], safe='')}:{password}@"
host = parts.hostname
if parts.port:
    host = f"{host}:{parts.port}"
netloc = userinfo + host
print(urlunsplit((scheme, netloc, parts.path, parts.query, parts.fragment)))
PY
)"

if gcloud secrets describe "$SECRET_NAME" --project="$GCP_PROJECT_ID" >/dev/null 2>&1; then
  printf '%s' "$runtime_url" | gcloud secrets versions add "$SECRET_NAME" \
    --project="$GCP_PROJECT_ID" --data-file=- >/dev/null
else
  printf '%s' "$runtime_url" | gcloud secrets create "$SECRET_NAME" \
    --project="$GCP_PROJECT_ID" --replication-policy=automatic --data-file=- >/dev/null
fi

unset runtime_url ROLE_PASSWORD
trap - EXIT
printf 'Created role, grants, and Secret Manager version: %s\n' "$SECRET_NAME"
