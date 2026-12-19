-- Effective-privilege check of the pf_agent_read role (IMP-053, slice 2).
-- Run as the administrative user: psql "$NEON_DATABASE_URL" -X -f scripts/verify_agent_read_role.sql
-- Prints no data row and no secret. Expected result: docs/agent-read-role.md.

\echo '== role attributes (expect: login, no superuser/createdb/createrole/replication/bypassrls, limit 1)'
SELECT rolname, rolcanlogin, rolsuper, rolcreatedb, rolcreaterole, rolreplication, rolbypassrls,
       rolconnlimit, rolconfig
FROM pg_roles WHERE rolname = 'pf_agent_read';

\echo '== role memberships (expect: none)'
SELECT count(*) AS memberships FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member
WHERE r.rolname = 'pf_agent_read';

\echo '== objects owned by the role (expect: 0)'
SELECT count(*) AS owned FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner WHERE r.rolname = 'pf_agent_read';

\echo '== every relation in public: privileges the role holds (expect SELECT only on the five listed)'
SELECT c.relname,
       has_table_privilege('pf_agent_read', c.oid, 'SELECT') AS can_select,
       has_table_privilege('pf_agent_read', c.oid, 'INSERT') AS can_insert,
       has_table_privilege('pf_agent_read', c.oid, 'UPDATE') AS can_update,
       has_table_privilege('pf_agent_read', c.oid, 'DELETE') AS can_delete
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'v', 'm')
ORDER BY can_select DESC, c.relname;

\echo '== sequences (expect: no privilege)'
SELECT c.relname, has_sequence_privilege('pf_agent_read', c.oid, 'USAGE') AS can_use
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public' AND c.relkind = 'S' AND has_sequence_privilege('pf_agent_read', c.oid, 'USAGE');

\echo '== schema CREATE (expect: false) and database CREATE/TEMP'
SELECT has_schema_privilege('pf_agent_read', 'public', 'CREATE') AS public_create,
       has_database_privilege('pf_agent_read', current_database(), 'CREATE') AS db_create,
       has_database_privilege('pf_agent_read', current_database(), 'TEMP') AS db_temp;
