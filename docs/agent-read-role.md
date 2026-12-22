# Agent read-only role (`pf_agent_read`)

Status: proposed with `IMP-053` slice 2; the owner runs the script and records the effective privileges.
Owner: `pf-db` (the role and its grants); `pf-base` owns the agent and wrapper that use it.

The read-only cloud agent (`pf-agt-cloud-auditor`) answers Neon evidence questions through this
login role and pre-approved query files. The grants are the boundary: a hook cannot stop a
`SELECT`, so the role can read only what the matrix below lists.

## Matrix

| Item | Value |
| --- | --- |
| Role | `pf_agent_read`, login, created by `scripts/create_pf_agent_read_role.sh` |
| Attributes | `NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS NOINHERIT`, `CONNECTION LIMIT 1`, no memberships, owns nothing |
| Session settings | `statement_timeout 15s`, `idle_in_transaction_session_timeout 30s`, `lock_timeout 5s`, `default_transaction_read_only on` (a hint only; the grants are the control) |
| Database and schema | `CONNECT` on the database, `USAGE` on `public`; no `CREATE` on `public` (revoked from `PUBLIC` by PostgreSQL 15+ defaults, checked 2026-12-18) |
| Readable (`SELECT` only) | `REF_RATE_UNIT`, `REF_RATE_VALUE`, `REF_ECON_INDEX`, `REF_TAX_BRCKT`, `alembic_version` |
| Excluded on purpose | every `INC_*` payroll table, every `USR_*` user table, `REF_EXPORT_JOB` (job tracking), every sequence, every materialized view, every write |
| Credential | a generated password in a 0600 pgpass file under `~/.config/pf-agent-neon/` (mode 700); never in Secret Manager, the repository, or any output |
| Rotation and rollback | rotate by dropping and re-creating the role; rollback: `DROP OWNED BY pf_agent_read; DROP ROLE pf_agent_read;` and delete the pgpass file |

Approximate row counts of every table come from `pg_stat_user_tables`, which the role can read;
this is accepted in the `IMP-053` brief. `PUBLIC` keeps `TEMPORARY` on the database (temporary
tables, no persistent effect).

## Run and verify (owner)

The tables belong to the schema owner role `pf_schema_owner`. The administrative user of
`secrets/neon.env` cannot grant on them (a plain `GRANT` only warns, "no privileges were granted") and
cannot `SET ROLE` to that owner (Neon grants it inheritance without the `SET` option). The script runs
the table grants on the owner's connection (`PF_SCHEMA_OWNER_DATABASE_URL`, from
`secrets/pf-schema-owner.env`, with the asyncpg scheme converted), checks the effective privileges, never
silences an error, and hides any connection string in its messages.

```bash
cd modules/pf-db
set -a; source secrets/neon.env; source secrets/pf-schema-owner.env; set +a
./scripts/create_pf_agent_read_role.sh          # create the role, grants, verification, pgpass file
./scripts/create_pf_agent_read_role.sh grants   # re-apply and verify the grants on an existing role
psql "$NEON_DATABASE_URL" -X -f scripts/verify_agent_read_role.sql
```

Expected from the verification: the role attributes above; zero memberships and zero owned
objects; `can_select` true only for the five readable relations and every other relation false in
all four columns; no sequence privilege; `public_create` false.

## Drift

`make agent-role-check` (part of `make check`) fails when the role script grants a table that is not
in the allowed list, any `INC_*` or `USR_*` table, a table missing from `db/01_schema.sql`, any write
or sequence grant, or when a role attribute above is removed. A new reference table needs an explicit
grant here and an approved matrix change; no payroll or user table may ever be granted.
