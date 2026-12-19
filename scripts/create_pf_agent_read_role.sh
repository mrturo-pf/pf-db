#!/usr/bin/env bash
# Create the dedicated read-only Neon login role of the pf-cloud-reader agent (IMP-053, slice 2).
#
# Run this script from modules/pf-db while the Neon database is reachable and the
# administrative connection is available locally. It never prints connection URLs or the
# generated password. The password goes only to a 0600 pgpass file in a dedicated directory;
# it is not published to Secret Manager.
#
# Required environment:
#   NEON_DATABASE_URL  administrative PostgreSQL URL, loaded locally from secrets/neon.env
#
# Optional environment:
#   PF_AGENT_READ_ROLE  role name (default: pf_agent_read)
#   PF_AGENT_NEON_DIR   directory for the pgpass file (default: ~/.config/pf-agent-neon)
#
# The role may read the four financial-rate tables and the migration version table, nothing
# else: no payroll (INC_*), user (USR_*) or export-job table, no write, no sequence.
# Grants: docs/agent-read-role.md. Drift check: scripts/check_agent_read_role.py.

set -euo pipefail

: "${NEON_DATABASE_URL:?NEON_DATABASE_URL must be available locally}"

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
if [[ "$role_exists" == "t" ]]; then
  echo "Role already exists: $ROLE_NAME. No changes made." >&2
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

GRANT SELECT ON TABLE
  "REF_RATE_UNIT",
  "REF_RATE_VALUE",
  "REF_ECON_INDEX",
  "REF_TAX_BRCKT",
  alembic_version
TO "$ROLE_NAME";
SQL
created_role=true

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
