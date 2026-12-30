#!/usr/bin/env bash
# Define the production payroll runtime identity of pf-svc-income: the group role
# pf_payroll_runtime (NOLOGIN, holds every grant) and the membership of the login role
# pf_payroll_app. Idempotent: safe to re-run.
#
# Run this script from modules/pf-db while the Neon database is reachable and the connections are
# available locally. It never prints connection URLs and never generates, prints or stores a
# password: the owner creates the login role and sets its password interactively.
#
# Usage:
#   create_pf_payroll_runtime_role.sh          create the group role if absent, apply the grants, add the
#                                              membership if the login role exists, verify
#   create_pf_payroll_runtime_role.sh grants   re-apply and verify on the existing group role (no creation);
#                                              also adds the login-role membership when the login role exists
#
# Required environment:
#   NEON_DATABASE_URL            administrative PostgreSQL URL, loaded locally from secrets/neon.env
#   PF_SCHEMA_OWNER_DATABASE_URL  URL of the table owner (secrets/pf-schema-owner.env). The tables belong
#                                 to that role and the administrative user cannot GRANT on them. An
#                                 asyncpg-style scheme is converted to the libpq one.
#
# The role names are fixed (pf_payroll_runtime, pf_payroll_app); there is no override.
#
# Matrix: docs/payroll-runtime-role.md. Drift check: scripts/check_payroll_runtime_role.py.

set -euo pipefail
export PGSSLMODE="${PGSSLMODE:-require}"

MODE="${1:-create}"
if [[ "$MODE" != "create" && "$MODE" != "grants" ]]; then
  echo "Usage: $0 [create|grants]" >&2
  exit 64
fi
: "${NEON_DATABASE_URL:?NEON_DATABASE_URL must be available locally}"
: "${PF_SCHEMA_OWNER_DATABASE_URL:?PF_SCHEMA_OWNER_DATABASE_URL must be available locally (secrets/pf-schema-owner.env)}"
OWNER_URL="${PF_SCHEMA_OWNER_DATABASE_URL/postgresql+asyncpg:/postgresql:}"

GROUP_ROLE="pf_payroll_runtime"
LOGIN_ROLE="pf_payroll_app"
SUMMARY_VIEW="INC_MV_PAY_SUMMARY"
REFRESH_FUNCTION="INC_FN_REFRESH_PAY_SUMMARY"
# The only tables with write access (the 16 INC_ tables of pf-svc-income).
INC_TABLES=(
  INC_CNTRB_CAP INC_COMP_PLAN INC_COMP_PROV INC_EMPLOYER INC_EMP_CONT INC_HLTH_INST INC_HLTH_PLAN
  INC_PAYROLL INC_PAY_CONCEPT INC_PAY_ITEM INC_PAY_PDF_TEMPLATE INC_PAY_PDF_TEMPLATE_FIELD
  INC_PAY_PRD_COMP INC_PAY_PRD_HLTH INC_PENS_INST INC_PENS_PLAN
)

command -v psql >/dev/null 2>&1 || { echo "psql is required." >&2; exit 1; }

write_tables="" table_names=""
for table in "${INC_TABLES[@]}"; do
  write_tables+="${write_tables:+, }\"$table\""
  table_names+="${table_names:+, }'$table'"
done

# psql repeats the connection string in some errors: hide any URL in the messages.
run_psql() {
  PGCONNECT_TIMEOUT=15 psql "$1" -X -v ON_ERROR_STOP=1 "${@:2}" \
    2> >(sed -E 's#postgres(ql)?(\+[a-z]+)?://[^ "]*#<url>#g' >&2)
}
admin_query() { run_psql "$NEON_DATABASE_URL" -At -c "$1"; }

# Every column of the INC_ tables whose default calls nextval, with the sequence name taken out of the default
# expression (NULL when it cannot be parsed: the verification then fails closed).
NEXTVAL_SQL="SELECT c.relname || '.' || a.attname AS col,
       (regexp_match(pg_get_expr(d.adbin, d.adrelid), 'nextval\\(''(.+)''::regclass\\)'))[1] AS seqname
  FROM pg_attrdef d JOIN pg_class c ON c.oid = d.adrelid
  JOIN pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum
  WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ($table_names)
    AND pg_get_expr(d.adbin, d.adrelid) ILIKE '%nextval%'"

# Sequences to grant: the union of those owned by a column of the INC_ tables (serial or identity) and those
# named by a nextval default of such a column (this includes legacy sequences not owned by their column).
SEQUENCES_SQL="SELECT seq FROM (
  SELECT pg_get_serial_sequence(c.oid::regclass::text, a.attname)::regclass::oid AS seq
  FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
  WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ($table_names)
  UNION
  SELECT nv.seqname::regclass::oid FROM ($NEXTVAL_SQL) nv) u WHERE seq IS NOT NULL"

# The same union for the verification, derived independently: owned sequences from pg_depend, not from
# pg_get_serial_sequence.
VERIFY_SEQUENCES_SQL="SELECT seq FROM (
  SELECT d.objid::oid AS seq
  FROM pg_depend d JOIN pg_class c ON c.oid = d.refobjid JOIN pg_class s ON s.oid = d.objid
  WHERE d.classid = 'pg_class'::regclass AND d.refclassid = 'pg_class'::regclass AND d.refobjsubid > 0
    AND d.deptype IN ('a', 'i') AND s.relkind = 'S'
    AND c.relnamespace = 'public'::regnamespace AND c.relname IN ($table_names)
  UNION
  SELECT nv.seqname::regclass::oid FROM ($NEXTVAL_SQL) nv) u WHERE seq IS NOT NULL"

apply_grants() {
  run_psql "$NEON_DATABASE_URL" -q -c "GRANT USAGE ON SCHEMA public TO \"$GROUP_ROLE\";"
  run_psql "$OWNER_URL" -q -c "
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE $write_tables TO \"$GROUP_ROLE\";
GRANT SELECT ON TABLE \"INC_MV_PAY_SUMMARY\" TO \"$GROUP_ROLE\";
GRANT EXECUTE ON FUNCTION public.\"$REFRESH_FUNCTION\"() TO \"$GROUP_ROLE\";
DO \$\$
DECLARE seq_oid oid;
BEGIN
  FOR seq_oid IN $SEQUENCES_SQL LOOP
    EXECUTE format('GRANT USAGE, SELECT ON SEQUENCE %s TO %I', seq_oid::regclass, '$GROUP_ROLE');
    EXECUTE format('REVOKE UPDATE ON SEQUENCE %s FROM %I', seq_oid::regclass, '$GROUP_ROLE');
  END LOOP;
END
\$\$;"
}

# Check the effective privileges of one role (the group, then the login role through its membership):
# any difference from the matrix fails the run. Errors are never silenced. Every query answers a fixed
# word ("none", "t", "f", a count), so an empty answer (failed connection) never reads as success.
verify_role() {
  local role="$1" kind="$2" bad attrs
  bad="$(admin_query "
SELECT COALESCE(string_agg(c.relname, ', ' ORDER BY c.relname), 'none')
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'v', 'm')
  AND (has_table_privilege('$role', c.oid, 'SELECT')
         <> (c.relname IN ($table_names, '$SUMMARY_VIEW'))
       OR (has_table_privilege('$role', c.oid, 'INSERT') AND has_table_privilege('$role', c.oid, 'UPDATE')
           AND has_table_privilege('$role', c.oid, 'DELETE')) <> (c.relname IN ($table_names))
       OR (c.relname NOT IN ($table_names) AND has_table_privilege('$role', c.oid, 'INSERT, UPDATE, DELETE'))
       OR has_table_privilege('$role', c.oid, 'TRUNCATE, REFERENCES, TRIGGER'));")"
  [[ "$bad" == "none" ]] || { echo "Table privileges of $role do not match the matrix for: $bad" >&2; return 1; }
  bad="$(admin_query "
WITH expected AS ($VERIFY_SEQUENCES_SQL)
SELECT COALESCE(string_agg(s.relname, ', ' ORDER BY s.relname), 'none')
FROM pg_class s
WHERE s.relkind = 'S' AND s.relnamespace = 'public'::regnamespace
  AND ((s.oid NOT IN (SELECT seq FROM expected)
        AND (has_sequence_privilege('$role', s.oid, 'USAGE') OR has_sequence_privilege('$role', s.oid, 'SELECT')
             OR has_sequence_privilege('$role', s.oid, 'UPDATE')))
       OR (s.oid IN (SELECT seq FROM expected)
           AND (NOT has_sequence_privilege('$role', s.oid, 'USAGE') OR NOT has_sequence_privilege('$role', s.oid, 'SELECT')
                OR has_sequence_privilege('$role', s.oid, 'UPDATE'))));")"
  [[ "$bad" == "none" ]] || { echo "Sequence privileges of $role do not match the matrix for: $bad" >&2; return 1; }
  # nextval defaults. A name that cannot be resolved stops the run: the cast raises an
  # error, or the name is NULL and reported here. It is never skipped.
  bad="$(admin_query "
WITH expected AS ($VERIFY_SEQUENCES_SQL), nv AS ($NEXTVAL_SQL)
SELECT COALESCE(string_agg(col, ', ' ORDER BY col), 'none') FROM nv
WHERE seqname IS NULL
   OR NOT (has_sequence_privilege('$role', seqname::regclass::oid, 'USAGE')
           AND has_sequence_privilege('$role', seqname::regclass::oid, 'SELECT'))
   OR seqname::regclass::oid NOT IN (SELECT seq FROM expected);")"
  [[ "$bad" == "none" ]] || { echo "Nextval sequence unresolved, not granted or not expected for $role in columns: $bad" >&2; return 1; }
  bad="$(admin_query "
SELECT NOT (has_function_privilege('$role', 'public.\"$REFRESH_FUNCTION\"()', 'EXECUTE')
            AND has_schema_privilege('$role', 'public', 'USAGE'))
       OR has_schema_privilege('$role', 'public', 'CREATE')
       OR has_database_privilege('$role', current_database(), 'CREATE');")"
  [[ "$bad" == "f" ]] || { echo "Function, schema or database privileges of $role do not match the matrix." >&2; return 1; }
  bad="$(admin_query "
SELECT (SELECT count(*) FROM pg_class WHERE relowner = r.oid) + (SELECT count(*) FROM pg_proc WHERE proowner = r.oid)
     + (SELECT count(*) FROM pg_namespace WHERE nspowner = r.oid) + (SELECT count(*) FROM pg_type WHERE typowner = r.oid)
     + (SELECT count(*) FROM pg_database WHERE datdba = r.oid)
FROM pg_roles r WHERE r.rolname = '$role';")"
  [[ "$bad" == "0" ]] || { echo "$role must own nothing (owned objects: ${bad:-unknown})." >&2; return 1; }
  # By privilege, not by pg_auth_members row: the role holds no other role's privileges, and no other
  # non-superuser role holds its privileges (USAGE; SET too on PostgreSQL 16 and later). The creator's ADMIN-only
  # row (inherit false, set false) on PostgreSQL 16 and later grants neither, so it passes.
  bad="$(admin_query "
SELECT count(*) FROM pg_roles r WHERE r.rolname NOT IN ('$GROUP_ROLE', '$LOGIN_ROLE')
  AND (pg_has_role('$role'::name, r.oid, 'USAGE')
       OR (NOT r.rolsuper AND pg_has_role(r.oid, '$role'::name, 'USAGE'))
       OR CASE WHEN current_setting('server_version_num')::int >= 160000
               THEN pg_has_role('$role'::name, r.oid, 'SET') OR (NOT r.rolsuper AND pg_has_role(r.oid, '$role'::name, 'SET'))
               ELSE false END);")"
  [[ "$bad" == "0" ]] || { echo "Unexpected role privileges involving $role (roles: ${bad:-unknown})." >&2; return 1; }
  if [[ "$kind" == "group" ]]; then
    attrs="NOT rolcanlogin"
  else
    bad="$(admin_query "
SELECT count(*) FROM pg_auth_members a JOIN pg_roles m ON m.oid = a.member JOIN pg_roles g ON g.oid = a.roleid
WHERE m.rolname = '$LOGIN_ROLE' AND g.rolname = '$GROUP_ROLE';")"
    [[ "$bad" == "1" ]] || { echo "$LOGIN_ROLE must have exactly one membership, in $GROUP_ROLE." >&2; return 1; }
    attrs="rolcanlogin AND rolinherit AND pg_has_role('$role', '$GROUP_ROLE', 'USAGE') AND NOT pg_has_role('$GROUP_ROLE', '$LOGIN_ROLE', 'USAGE')"
  fi
  bad="$(admin_query "
SELECT count(*) FROM pg_roles WHERE rolname = '$role' AND $attrs
  AND NOT rolsuper AND NOT rolcreatedb AND NOT rolcreaterole AND NOT rolreplication AND NOT rolbypassrls;")"
  [[ "$bad" == "1" ]] || { echo "Attributes or membership of $role do not match the matrix." >&2; return 1; }
}

# Sets ROLE_EXISTS to t or f. Anything else (a connection or query failure) stops the script.
check_role_exists() {
  local out
  out="$(admin_query "SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '$1');")"
  [[ "$out" == "t" || "$out" == "f" ]] || { echo "Cannot tell whether role $1 exists (connection or query failure)." >&2; exit 1; }
  ROLE_EXISTS="$out"
}

check_role_exists "$GROUP_ROLE"
if [[ "$ROLE_EXISTS" == "f" ]]; then
  if [[ "$MODE" == "grants" ]]; then
    echo "Role does not exist: $GROUP_ROLE." >&2
    exit 2
  fi
  run_psql "$NEON_DATABASE_URL" -q -c "CREATE ROLE \"$GROUP_ROLE\" NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;"
fi
# Nothing is removed automatically: a failure from here on only points to the manual rollback.
trap '[[ $? -eq 0 ]] || echo "$GROUP_ROLE (NOLOGIN, matrix grants only) exists; nothing was removed. See the Rollback section of docs/payroll-runtime-role.md." >&2' EXIT

apply_grants
verify_role "$GROUP_ROLE" group

check_role_exists "$LOGIN_ROLE"
if [[ "$ROLE_EXISTS" == "t" ]]; then
  # Refuse to put a privileged login role into the group.
  login_ok="$(admin_query "SELECT count(*) FROM pg_roles WHERE rolname = '$LOGIN_ROLE' AND rolcanlogin
  AND NOT rolsuper AND NOT rolcreatedb AND NOT rolcreaterole AND NOT rolreplication AND NOT rolbypassrls;")"
  [[ "$login_ok" == "1" ]] || { echo "$LOGIN_ROLE must have LOGIN and no superuser, createdb, createrole, replication or bypassrls rights: refusing to add the membership." >&2; exit 1; }
  is_member="$(admin_query "SELECT EXISTS (SELECT 1 FROM pg_auth_members a JOIN pg_roles m ON m.oid = a.member
  JOIN pg_roles g ON g.oid = a.roleid WHERE m.rolname = '$LOGIN_ROLE' AND g.rolname = '$GROUP_ROLE');")"
  [[ "$is_member" == "t" || "$is_member" == "f" ]] || { echo "Cannot read the membership of $LOGIN_ROLE (connection or query failure)." >&2; exit 1; }
  if [[ "$is_member" == "f" ]]; then
    run_psql "$NEON_DATABASE_URL" -q -c "GRANT \"$GROUP_ROLE\" TO \"$LOGIN_ROLE\";"
  fi
  verify_role "$LOGIN_ROLE" login
  echo "Grants applied and verified for $GROUP_ROLE and its member $LOGIN_ROLE."
else
  echo "Grants applied and verified for $GROUP_ROLE. The login role $LOGIN_ROLE does not exist."
  echo "Next: as the administrative user, create it as a login role without superuser, createdb, createrole, replication or bypassrls rights,"
  echo "then set its password interactively with the psql command \\password $LOGIN_ROLE, and re-run this script to add the membership."
fi
