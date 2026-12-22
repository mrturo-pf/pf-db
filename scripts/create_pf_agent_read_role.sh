#!/usr/bin/env bash
# Create the dedicated read-only Neon login role of the pf-agt-cloud-auditor agent (IMP-053, slice 2).
#
# Run this script from modules/pf-db while the Neon database is reachable and the
# administrative connection is available locally. It never prints connection URLs or the
# generated password. The password goes only to a 0600 pgpass file in a dedicated directory;
# it is not published to Secret Manager.
#
# Usage:
#   create_pf_agent_read_role.sh          create the role, apply the grants, verify, write the pgpass file
#   create_pf_agent_read_role.sh grants   re-apply and verify the table grants on the existing role
#
# Required environment:
#   NEON_DATABASE_URL            administrative PostgreSQL URL, loaded locally from secrets/neon.env
#   PF_SCHEMA_OWNER_DATABASE_URL  URL of the table owner (secrets/pf-schema-owner.env). The tables belong
#                                 to that role and the administrative user can neither GRANT on them (it
#                                 only warns) nor SET ROLE to it (Neon grants inheritance, not SET). An
#                                 asyncpg-style scheme is converted to the libpq one.
#
# Optional environment:
#   PF_AGENT_READ_ROLE  role name (default: pf_agent_read)
#   PF_AGENT_NEON_DIR   directory for the pgpass file (default: ~/.config/pf-agent-neon)
#
# The role may read the four financial-rate tables and the migration version table, nothing
# else: no payroll (INC_*), user (USR_*) or export-job table, no write, no sequence.
# Grants: docs/agent-read-role.md. Drift check: scripts/check_agent_read_role.py.

set -euo pipefail

MODE="${1:-create}"
if [[ "$MODE" != "create" && "$MODE" != "grants" ]]; then
  echo "Usage: $0 [create|grants]" >&2
  exit 64
fi
: "${NEON_DATABASE_URL:?NEON_DATABASE_URL must be available locally}"
: "${PF_SCHEMA_OWNER_DATABASE_URL:?PF_SCHEMA_OWNER_DATABASE_URL must be available locally (secrets/pf-schema-owner.env)}"
OWNER_URL="${PF_SCHEMA_OWNER_DATABASE_URL/postgresql+asyncpg:/postgresql:}"

ROLE_NAME="${PF_AGENT_READ_ROLE:-pf_agent_read}"
AGENT_DIR="${PF_AGENT_NEON_DIR:-$HOME/.config/pf-agent-neon}"

if [[ ! "$ROLE_NAME" =~ ^[a-z][a-z0-9_]{0,62}$ ]]; then
  echo "Invalid PF_AGENT_READ_ROLE: use lowercase letters, digits, and underscores." >&2
  exit 1
fi
for tool in psql openssl python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "$tool is required." >&2; exit 1; }
done

ROLE_PASSWORD="$(openssl rand -base64 48 | tr -d '\n' | tr '/+' '_-')"
export ROLE_NAME ROLE_PASSWORD
created_role=false
# psql repeats the connection string in some errors: hide any URL in the messages.
run_psql() {
  PGCONNECT_TIMEOUT=15 psql "$1" -X -v ON_ERROR_STOP=1 "${@:2}" \
    2> >(sed -E 's#postgres(ql)?(\+[a-z]+)?://[^ "]*#<url>#g' >&2)
}

# Apply the table grants on the table owner's connection, then check the effective privileges: SELECT on
# exactly the five listed relations and no write anywhere. Any error or mismatch fails the run (and drops
# a role this run created). Errors are never silenced.
apply_and_verify_grants() {
  local grants
  grants="GRANT SELECT ON TABLE
  \"REF_RATE_UNIT\",
  \"REF_RATE_VALUE\",
  \"REF_ECON_INDEX\",
  \"REF_TAX_BRCKT\",
  alembic_version
TO \"$ROLE_NAME\";"
  run_psql "$OWNER_URL" -q -c "$grants"
  local bad
  bad="$(run_psql "$NEON_DATABASE_URL" -At -c "
SELECT string_agg(c.relname, ', ' ORDER BY c.relname)
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'v', 'm')
  AND (has_table_privilege('$ROLE_NAME', c.oid, 'SELECT')
         <> (c.relname IN ('REF_RATE_UNIT', 'REF_RATE_VALUE', 'REF_ECON_INDEX', 'REF_TAX_BRCKT', 'alembic_version'))
       OR has_table_privilege('$ROLE_NAME', c.oid, 'INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER'));")"
  if [[ -n "$bad" ]]; then
    echo "Effective privileges do not match the matrix for: $bad" >&2
    return 1
  fi
}
cleanup_on_failure() {
  status=$?
  if [[ "$status" -ne 0 && "$created_role" == "true" ]]; then
    PGCONNECT_TIMEOUT=15 psql "$NEON_DATABASE_URL" -X -v ON_ERROR_STOP=0 \
      -c "DROP OWNED BY \"$ROLE_NAME\"; DROP ROLE \"$ROLE_NAME\";" >/dev/null 2>&1 || true
  fi
  exit "$status"
}
trap cleanup_on_failure EXIT

database_name="$(PGCONNECT_TIMEOUT=15 psql "$NEON_DATABASE_URL" -X -At -v ON_ERROR_STOP=1 \
  -c "SELECT current_database();")"
if [[ ! "$database_name" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
  echo "Unexpected database identifier returned by PostgreSQL." >&2
  exit 1
fi
# Fail before changing anything if the role exists: never rotate a credential in use.
role_exists="$(PGCONNECT_TIMEOUT=15 psql "$NEON_DATABASE_URL" -X -At -v ON_ERROR_STOP=1 \
  -c "SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '$ROLE_NAME');")"
if [[ "$MODE" == "grants" ]]; then
  [[ "$role_exists" == "t" ]] || { echo "Role does not exist: $ROLE_NAME." >&2; exit 2; }
  apply_and_verify_grants
  trap - EXIT
  echo "Grants applied and verified for $ROLE_NAME."
  exit 0
fi
if [[ "$role_exists" == "t" ]]; then
  echo "Role already exists: $ROLE_NAME. No changes made; use the grants mode to repair its grants." >&2
  exit 2
fi

PGCONNECT_TIMEOUT=15 psql "$NEON_DATABASE_URL" -X -v ON_ERROR_STOP=1 <<SQL
CREATE ROLE "$ROLE_NAME" LOGIN PASSWORD '$ROLE_PASSWORD'
  NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS NOINHERIT CONNECTION LIMIT 1;
ALTER ROLE "$ROLE_NAME" SET statement_timeout = '15s';
ALTER ROLE "$ROLE_NAME" SET idle_in_transaction_session_timeout = '30s';
ALTER ROLE "$ROLE_NAME" SET lock_timeout = '5s';
ALTER ROLE "$ROLE_NAME" SET default_transaction_read_only = on;

GRANT CONNECT ON DATABASE "$database_name" TO "$ROLE_NAME";
GRANT USAGE ON SCHEMA public TO "$ROLE_NAME";
SQL
created_role=true
apply_and_verify_grants

umask 077
mkdir -p "$AGENT_DIR"
chmod 700 "$AGENT_DIR"
python3 - <<'PY'
import os
from urllib.parse import urlsplit

parts = urlsplit(os.environ["NEON_DATABASE_URL"])
if not parts.hostname or not parts.path:
    raise SystemExit("NEON_DATABASE_URL must include a host and database path")
fields = [parts.hostname, str(parts.port or 5432), parts.path.lstrip("/"),
          os.environ["ROLE_NAME"], os.environ["ROLE_PASSWORD"]]
line = ":".join(f.replace("\\", "\\\\").replace(":", "\\:") for f in fields)
path = os.path.join(os.environ.get("PF_AGENT_NEON_DIR", os.path.expanduser("~/.config/pf-agent-neon")), "pgpass")
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as handle:
    handle.write(line + "\n")
PY

unset ROLE_PASSWORD
trap - EXIT
printf 'Created role %s and wrote its 0600 pgpass file under %s.\n' "$ROLE_NAME" "$AGENT_DIR"
printf 'Next: run scripts/verify_agent_read_role.sql as the administrative user and compare with docs/agent-read-role.md.\n'
