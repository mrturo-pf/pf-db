-- Effective-privilege check of the payroll runtime identity of pf-svc-income.
-- Run as the administrative user: psql "$NEON_DATABASE_URL" -X -f scripts/verify_payroll_runtime_role.sql
-- Read-only. Prints relation, sequence and role names, role settings and booleans; no table data and no secret.
-- Expected result: docs/payroll-runtime-role.md. Columns marked DISPLAY are shown, not enforced.

\echo '== role attributes (expect: group NOLOGIN; app LOGIN; neither superuser/createdb/createrole/replication/bypassrls; app rolinherit true)'
\echo '   DISPLAY: rolconnlimit (expected -1, unrestricted, observed 2026-12-30) and rolconfig (expected empty)'
SELECT rolname, rolcanlogin, rolinherit, rolsuper, rolcreatedb, rolcreaterole, rolreplication, rolbypassrls,
       rolconnlimit, rolconfig
FROM pg_roles WHERE rolname IN ('pf_payroll_runtime', 'pf_payroll_app') ORDER BY rolname;

-- Creator ADMIN rows (admin_option true, inherit_option false, set_option false) are expected on PostgreSQL 16
-- and later: they grant no privilege. The enforced check is by privilege (the next query), not by row.
\echo '== memberships (DISPLAY: the full pg_auth_members listing; expect the row member pf_payroll_app, member_of pf_payroll_runtime, and on PostgreSQL 16 and later creator ADMIN-only rows)'
SELECT m.rolname AS member, g.rolname AS member_of
FROM pg_auth_members a JOIN pg_roles m ON m.oid = a.member JOIN pg_roles g ON g.oid = a.roleid
WHERE m.rolname IN ('pf_payroll_runtime', 'pf_payroll_app') OR g.rolname IN ('pf_payroll_runtime', 'pf_payroll_app');

\echo '== roles related by privilege (expect: only the two rows between the two roles themselves, app holds group and group held by app; any other role listed is a failure; USAGE only, the script also checks SET on PostgreSQL 16 and later)'
SELECT x.rolname AS role, r.rolname AS other_role,
       pg_has_role(x.oid, r.oid, 'USAGE') AS role_holds_other,
       pg_has_role(r.oid, x.oid, 'USAGE') AS other_holds_role
FROM pg_roles x JOIN pg_roles r ON r.oid <> x.oid
WHERE x.rolname IN ('pf_payroll_runtime', 'pf_payroll_app')
  AND (pg_has_role(x.oid, r.oid, 'USAGE') OR (NOT r.rolsuper AND pg_has_role(r.oid, x.oid, 'USAGE')))
ORDER BY 1, 2;

\echo '== objects owned by the roles (expect: 0 each)'
SELECT r.rolname,
       (SELECT count(*) FROM pg_class WHERE relowner = r.oid) + (SELECT count(*) FROM pg_proc WHERE proowner = r.oid)
       + (SELECT count(*) FROM pg_namespace WHERE nspowner = r.oid) + (SELECT count(*) FROM pg_type WHERE typowner = r.oid)
       + (SELECT count(*) FROM pg_database WHERE datdba = r.oid) AS owned
FROM pg_roles r WHERE r.rolname IN ('pf_payroll_runtime', 'pf_payroll_app') ORDER BY r.rolname;

\echo '== every relation in public, for the login role (expect: the 16 INC_ tables select/insert/update/delete true; INC_MV_PAY_SUMMARY select only; every other relation, all REF_, all USR_ and alembic_version, false in all four columns)'
SELECT c.relname,
       has_table_privilege('pf_payroll_app', c.oid, 'SELECT') AS can_select,
       has_table_privilege('pf_payroll_app', c.oid, 'INSERT') AS can_insert,
       has_table_privilege('pf_payroll_app', c.oid, 'UPDATE') AS can_update,
       has_table_privilege('pf_payroll_app', c.oid, 'DELETE') AS can_delete,
       has_table_privilege('pf_payroll_app', c.oid, 'TRUNCATE, REFERENCES, TRIGGER') AS can_other
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'v', 'm')
ORDER BY can_select DESC, c.relname;

\echo '== same check for the group role (expect: identical to the login role; can_other false everywhere)'
SELECT c.relname,
       has_table_privilege('pf_payroll_runtime', c.oid, 'SELECT') AS can_select,
       has_table_privilege('pf_payroll_runtime', c.oid, 'INSERT') AS can_insert,
       has_table_privilege('pf_payroll_runtime', c.oid, 'UPDATE') AS can_update,
       has_table_privilege('pf_payroll_runtime', c.oid, 'DELETE') AS can_delete,
       has_table_privilege('pf_payroll_runtime', c.oid, 'TRUNCATE, REFERENCES, TRIGGER') AS can_other
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'v', 'm')
ORDER BY can_select DESC, c.relname;

\echo '== sequences for the login role (expect: usage and select true and update false exactly where owned_by_inc_table or used_by_inc_default is true, the union; every other sequence false in all three; a legacy sequence used as a default but not owned is expected to show only used_by_inc_default)'
SELECT s.relname AS sequence,
       has_sequence_privilege('pf_payroll_app', s.oid, 'USAGE') AS can_use,
       has_sequence_privilege('pf_payroll_app', s.oid, 'SELECT') AS can_select,
       has_sequence_privilege('pf_payroll_app', s.oid, 'UPDATE') AS can_update,
       s.oid IN (
         -- owned by a column (serial or identity) of the 16 tables, from pg_depend
         SELECT d.objid
         FROM pg_depend d JOIN pg_class c ON c.oid = d.refobjid
         WHERE d.classid = 'pg_class'::regclass AND d.refclassid = 'pg_class'::regclass AND d.refobjsubid > 0
           AND d.deptype IN ('a', 'i') AND c.relnamespace = 'public'::regnamespace AND c.relname IN (
           'INC_CNTRB_CAP', 'INC_COMP_PLAN', 'INC_COMP_PROV', 'INC_EMPLOYER', 'INC_EMP_CONT', 'INC_HLTH_INST',
           'INC_HLTH_PLAN', 'INC_PAYROLL', 'INC_PAY_CONCEPT', 'INC_PAY_ITEM', 'INC_PAY_PDF_TEMPLATE',
           'INC_PAY_PDF_TEMPLATE_FIELD', 'INC_PAY_PRD_COMP', 'INC_PAY_PRD_HLTH', 'INC_PENS_INST', 'INC_PENS_PLAN')) AS owned_by_inc_table,
       s.oid IN (
         -- the sequence named by a nextval default of a column of the same 16 tables
         SELECT (regexp_match(pg_get_expr(d.adbin, d.adrelid), 'nextval\(''(.+)''::regclass\)'))[1]::regclass::oid
         FROM pg_attrdef d JOIN pg_class c ON c.oid = d.adrelid
         WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN (
           'INC_CNTRB_CAP', 'INC_COMP_PLAN', 'INC_COMP_PROV', 'INC_EMPLOYER', 'INC_EMP_CONT', 'INC_HLTH_INST',
           'INC_HLTH_PLAN', 'INC_PAYROLL', 'INC_PAY_CONCEPT', 'INC_PAY_ITEM', 'INC_PAY_PDF_TEMPLATE',
           'INC_PAY_PDF_TEMPLATE_FIELD', 'INC_PAY_PRD_COMP', 'INC_PAY_PRD_HLTH', 'INC_PENS_INST', 'INC_PENS_PLAN')
           AND pg_get_expr(d.adbin, d.adrelid) ILIKE '%nextval%') AS used_by_inc_default
FROM pg_class s
WHERE s.relkind = 'S' AND s.relnamespace = 'public'::regnamespace
ORDER BY can_use DESC, s.relname;
\echo '== nextval defaults of the 16 INC_ tables (expect: every row resolved = true, and usage and select true for the login role; a NULL sequence means the name could not be parsed and must be investigated)'
SELECT c.relname || '.' || a.attname AS col,
       (regexp_match(pg_get_expr(d.adbin, d.adrelid), 'nextval\(''(.+)''::regclass\)'))[1] AS sequence_name,
       (regexp_match(pg_get_expr(d.adbin, d.adrelid), 'nextval\(''(.+)''::regclass\)'))[1] IS NOT NULL AS resolved
FROM pg_attrdef d JOIN pg_class c ON c.oid = d.adrelid
JOIN pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum
WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN (
  'INC_CNTRB_CAP', 'INC_COMP_PLAN', 'INC_COMP_PROV', 'INC_EMPLOYER', 'INC_EMP_CONT', 'INC_HLTH_INST',
  'INC_HLTH_PLAN', 'INC_PAYROLL', 'INC_PAY_CONCEPT', 'INC_PAY_ITEM', 'INC_PAY_PDF_TEMPLATE',
  'INC_PAY_PDF_TEMPLATE_FIELD', 'INC_PAY_PRD_COMP', 'INC_PAY_PRD_HLTH', 'INC_PENS_INST', 'INC_PENS_PLAN')
  AND pg_get_expr(d.adbin, d.adrelid) ILIKE '%nextval%'
ORDER BY col;

\echo '== refresh function, schema, database (expect: execute true; schema usage true, schema create false; database create false)'
SELECT has_function_privilege('pf_payroll_app', 'public."INC_FN_REFRESH_PAY_SUMMARY"()', 'EXECUTE') AS can_refresh,
       has_schema_privilege('pf_payroll_app', 'public', 'USAGE') AS public_usage,
       has_schema_privilege('pf_payroll_app', 'public', 'CREATE') AS public_create,
       has_database_privilege('pf_payroll_app', current_database(), 'CREATE') AS db_create;
