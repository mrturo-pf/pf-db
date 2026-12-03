-- IMP-022 temporary migration role setup and cleanup.
-- Run the setup block in Neon SQL Editor with the current database owner/admin.
-- Generate a strong password locally and never commit or paste it into Git.

-- SETUP: replace the placeholder before execution.
BEGIN;
CREATE ROLE pf_imp022_migrator LOGIN PASSWORD 'REPLACE_WITH_RANDOM_PASSWORD';

-- Membership lets the temporary role perform ALTER TABLE as the existing
-- object owners without transferring ownership to a disposable role.
DO $setup$
DECLARE
    owner_name text;
BEGIN
    FOR owner_name IN
        SELECT DISTINCT r.rolname
        FROM pg_class AS c
        JOIN pg_namespace AS n ON n.oid = c.relnamespace
        JOIN pg_roles AS r ON r.oid = c.relowner
        WHERE n.nspname = 'public'
          AND c.relkind IN ('r', 'S', 'v', 'm')
          AND c.relname LIKE ANY (ARRAY['INC_%', 'USR_%', 'alembic_version'])
    LOOP
        EXECUTE format('GRANT %I TO pf_imp022_migrator', owner_name);
    END LOOP;
END
$setup$;
COMMIT;

-- After `alembic upgrade head` succeeds, run this cleanup block with the
-- owner/admin connection. It changes no table ownership.
BEGIN;
DO $cleanup$
DECLARE
    owner_name text;
BEGIN
    FOR owner_name IN
        SELECT DISTINCT r.rolname
        FROM pg_class AS c
        JOIN pg_namespace AS n ON n.oid = c.relnamespace
        JOIN pg_roles AS r ON r.oid = c.relowner
        WHERE n.nspname = 'public'
          AND c.relkind IN ('r', 'S', 'v', 'm')
          AND c.relname LIKE ANY (ARRAY['INC_%', 'USR_%', 'alembic_version'])
    LOOP
        EXECUTE format('REVOKE pf_imp022_migrator FROM %I', owner_name);
    END LOOP;
END
$cleanup$;
DROP ROLE pf_imp022_migrator;
COMMIT;
