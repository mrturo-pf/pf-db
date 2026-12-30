# Payroll runtime role (`pf_payroll_app`)

Status: the roles exist in production; this document and `scripts/create_pf_payroll_runtime_role.sh` make them reproducible. The owner observed the matrix below in production on 2026-12-30.
Owner: `pf-db` (the roles and their grants); `pf-svc-income` consumes the login role.

`pf-svc-income` connects as the login role `pf_payroll_app`. All privileges sit on the group role
`pf_payroll_runtime`, which the login role inherits through membership.

## Matrix

| Item | Value |
| --- | --- |
| Group role | `pf_payroll_runtime`, `NOLOGIN`, `NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS`, owns nothing (checked by the script and the SQL verification) |
| Login role | `pf_payroll_app`, `LOGIN`, same restrictions, owns nothing, inherits from the group through exactly one membership (checked); no other role holds the privileges of either role, and neither holds those of another role, `USAGE` and, on PostgreSQL 16 and later, `SET` (checked by privilege, not by `pg_auth_members` row: the automatic creator `ADMIN` rows with inherit false and set false that PostgreSQL 16 and later gives a non-superuser creator pass); connection limit: unrestricted in the production observation of 2026-12-30, not enforced |
| Schema | `USAGE` on `public`; no `CREATE` |
| Read and write (`SELECT`, `INSERT`, `UPDATE`, `DELETE`) | `INC_CNTRB_CAP`, `INC_COMP_PLAN`, `INC_COMP_PROV`, `INC_EMPLOYER`, `INC_EMP_CONT`, `INC_HLTH_INST`, `INC_HLTH_PLAN`, `INC_PAYROLL`, `INC_PAY_CONCEPT`, `INC_PAY_ITEM`, `INC_PAY_PDF_TEMPLATE`, `INC_PAY_PDF_TEMPLATE_FIELD`, `INC_PAY_PRD_COMP`, `INC_PAY_PRD_HLTH`, `INC_PENS_INST`, `INC_PENS_PLAN` |
| Read only | materialized view `INC_MV_PAY_SUMMARY` |
| Function | `EXECUTE` on `public."INC_FN_REFRESH_PAY_SUMMARY"()`, the `SECURITY DEFINER` refresh function of migration `0022`; its definition and privilege model are not changed here |
| Sequences | `USAGE` and `SELECT` on exactly the union of (a) the sequences owned by a column of those 16 tables (serial or identity) and (b) the sequences named by a `nextval` default of a column of those 16 tables, derived at run time, not by name, because some have legacy names. The grant step derives (a) with `pg_get_serial_sequence`; the verification derives (a) independently from `pg_depend` and fails if a sequence of the union lacks `USAGE` or `SELECT`, has `UPDATE`, or if any other sequence in `public` has any of the three |
| Excluded on purpose | every `REF_*` table, every `USR_*` table, `alembic_version`, every other sequence, `CREATE` on `public`, ownership, `TRUNCATE`, `REFERENCES`, `TRIGGER`, `CREATEROLE`, `CREATEDB`, `BYPASSRLS` |
| Credential | the password is set by the owner on `pf_payroll_app` interactively; the connection URL lives only in the Secret Manager secret `PF_SVC_INCOME_DATABASE_URL`, never in this repository, a script argument or any output |

Only `pf-svc-income` may write these tables; no other service uses this identity.

## Run and verify (owner)

The tables and the refresh function belong to the schema owner role `pf_schema_owner`, so the grants run
on its connection (`PF_SCHEMA_OWNER_DATABASE_URL`, from `secrets/pf-schema-owner.env`, asyncpg scheme
converted) and the role creation and membership on the administrative connection, exactly as in
[`agent-read-role.md`](agent-read-role.md). The script is idempotent, checks the effective privileges,
never silences an error, hides any connection string in its messages, and never generates, prints or
stores a password. It does not publish to Secret Manager.

```bash
cd modules/pf-db
set -a; source secrets/neon.env; source secrets/pf-schema-owner.env; set +a
./scripts/create_pf_payroll_runtime_role.sh          # create the group if absent, grants, membership, verification
./scripts/create_pf_payroll_runtime_role.sh grants   # re-apply and verify on the existing roles
psql "$NEON_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f scripts/verify_payroll_runtime_role.sql
```

The script exports `PGSSLMODE=require` unless it is already set. A local test against a database without
TLS must set `PGSSLMODE=disable` explicitly.

The grants converge on sequences: besides granting `USAGE` and `SELECT`, the script revokes `UPDATE` from the
group role on the sequences of the matrix, because older environments granted `ALL` on them. It revokes
nothing else (no other privilege, object or role). Direct grants of the login role `pf_payroll_app` (for
example the legacy direct `SELECT` on the summary view and `EXECUTE` on the refresh function) are left as
they are: they are harmless, since they stay within the matrix. The revoke removes only grants made by the schema owner to the group: an `UPDATE` held through `PUBLIC`, by another grantor or directly by the login role is not converged, and the verification then fails closed naming the sequence. Revoke it by hand in that case.

If `pf_payroll_app` does not exist, the script applies and verifies the group and prints the next step:
the owner creates the login role with the attributes above, sets its password interactively (psql
`\password pf_payroll_app`), and re-runs the script to add the membership.

Expected from the verification: the attributes above; membership of `pf_payroll_app` in
`pf_payroll_runtime`; zero owned objects; the 16 tables true in all four columns, `INC_MV_PAY_SUMMARY`
`can_select` only, every other relation false; sequence privileges true only where `owned_by_inc_table`
or `used_by_inc_default` is true; `can_refresh` and `public_usage` true; `public_create` and `db_create` false.

## Rotation and rollback

Rotate the credential without changing the grants. This is not a zero-downtime change: between the
password change and the moment the running instances read the new secret version, new connections
from live instances through the pooler fail authentication. Keep that window short by doing the steps
in this order:

1. Prepare the new connection URL locally (not in this repository, not in a shell history).
2. Change the password on `pf_payroll_app` (`\password pf_payroll_app` in psql, as the owner).
3. Add the new version of the secret `PF_SVC_INCOME_DATABASE_URL` immediately afterwards.
4. Force new instances of `pf-svc-income` so they read the new version.
5. Check the connection snapshot (`pg_stat_activity` by user and application) shows `pf_payroll_app` connecting, and a read and a reversible write through the API succeed.
6. Disable the old secret version.

Rollback of a rotation: set the old password again (`\password pf_payroll_app`), re-enable the old
secret version, and force new instances.

## Rollback

The script never removes a role or object, not even after a failure (its only revoke is `UPDATE` on the matrix sequences): if it fails after the group role exists, it
prints that `pf_payroll_runtime` (`NOLOGIN`, matrix grants only) exists and points here. Remove it by
hand, only after `pf-svc-income` uses another approved identity. The login role `pf_payroll_app` is never
dropped by this procedure.

On the schema-owner connection (`PF_SCHEMA_OWNER_DATABASE_URL`):

```sql
REVOKE ALL PRIVILEGES ON ALL TABLES IN SCHEMA public FROM pf_payroll_runtime;
REVOKE ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public FROM pf_payroll_runtime;
REVOKE ALL PRIVILEGES ON ALL FUNCTIONS IN SCHEMA public FROM pf_payroll_runtime;
```

On the administrative connection (`NEON_DATABASE_URL`), in this order (the membership first, if it exists):

```sql
REVOKE pf_payroll_runtime FROM pf_payroll_app;
REVOKE USAGE ON SCHEMA public FROM pf_payroll_runtime;
DROP ROLE pf_payroll_runtime;
```

The rotation rollback above stays as it is.

## Accepted risks

- The connection URLs are passed to `psql` as command-line arguments, so a local user can see them in a process listing while the script runs (same as the sibling role scripts).
- Column-level grants, `WITH GRANT OPTION` and the PostgreSQL 17 `MAINTAIN` privilege are shown by the SQL verification but not enforced by the script.
- The run-time derivation of the sequences, including the second `nextval` derivation, has not been compared with production yet: the owner runs `scripts/verify_payroll_runtime_role.sql` against production and records the result.
- A legacy sequence used as a `nextval` default by an `INC_` column but not owned by it is included automatically. A default whose sequence name cannot be parsed fails closed: the verification reports it and the run stops.
- The role names are fixed in the script; the connection limit and role settings are displayed by the SQL verification, not enforced.

## Drift

`make payroll-role-check` (part of `make check`) fails closed: every `GRANT`, `REVOKE` and
`ALTER DEFAULT PRIVILEGES` statement in the script must match one of the approved exact shapes, each
exactly once (the only approved `REVOKE` is `UPDATE` on the matrix sequences from the group role; any other
`REVOKE`, a second copy or another grantee fails; so a wider privilege, `ALL TABLES IN SCHEMA`, a column-level grant, `WITH GRANT OPTION`,
another membership or a duplicated statement fails), `INC_TABLES` must be assigned exactly once and list the 16 tables, a table
must exist in `db/01_schema.sql`, no `REF_*` or `USR_*` table or `alembic_version` may be named, a
password operand or connection string must not appear in the script, `ALTER ROLE`, `ALTER USER`,
`ALTER GROUP`, `SET ROLE` and `SET SESSION AUTHORIZATION` must not appear, and the `CREATE ROLE`
statement of the group role must carry exactly `NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS`.
The role-name and view-name constants, the sequence SQL definitions, the sequence grant and revoke statements and the
loops that build the table lists are pinned verbatim, each exactly once. A new income table needs an explicit entry here and an approved matrix change.
