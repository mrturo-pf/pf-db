#!/usr/bin/env bash
# Build a scratch database from db/01_schema.sql, apply db/02_seed_base.sql twice, and check the
# contribution caps (IMP-052). Needs psql and a server where the connection may CREATE DATABASE.
# Connection: the standard PG* variables (PGHOST, PGPORT, PGUSER, PGPASSWORD).
set -euo pipefail
cd "$(dirname "$0")/.."

scratch="${CAPS_CHECK_DB:-pf_caps_check}"
admin=(psql -X -v ON_ERROR_STOP=1 -q -d "${PGDATABASE:-postgres}")
run=(psql -X -v ON_ERROR_STOP=1 -q -d "$scratch")
digest="SELECT COUNT(*) || ':' || COALESCE(md5(string_agg(c::TEXT, ',' ORDER BY cap_type, valid_from)), '') FROM \"INC_CNTRB_CAP\" c"

# No seed file other than the base seed may touch the caps (01 only defines the table).
others=$(grep -il 'INC_CNTRB_CAP' db/*.sql | grep -v -e '/01_schema.sql$' -e '/02_seed_base.sql$' || true)
if [ -n "$others" ]; then
    echo "ERROR: INC_CNTRB_CAP is referenced outside 01_schema.sql and 02_seed_base.sql: $others" >&2
    exit 1
fi

"${admin[@]}" -c "DROP DATABASE IF EXISTS \"$scratch\"" -c "CREATE DATABASE \"$scratch\""
trap '"${admin[@]}" -c "DROP DATABASE IF EXISTS \"$scratch\"" >/dev/null' EXIT

"${run[@]}" -f db/01_schema.sql >/dev/null
"${run[@]}" -f db/02_seed_base.sql >/dev/null
first=$("${run[@]}" -At -c "$digest")
case "$first" in 0:*|"") echo "ERROR: no cap rows after the base seed" >&2; exit 1 ;; esac
"${run[@]}" -f db/02_seed_base.sql >/dev/null
second=$("${run[@]}" -At -c "$digest")
if [ "$first" != "$second" ]; then
    echo "ERROR: a second seed run changed INC_CNTRB_CAP ($first -> $second)" >&2
    exit 1
fi
"${run[@]}" -f db/checks/contribution_caps.sql
echo "Contribution caps check passed ($first)."
