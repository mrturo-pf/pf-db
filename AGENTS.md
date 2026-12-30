# AGENTS.md — pf-db

Ecosystem rules are defined once in the root
[`AGENTS.md`](https://github.com/mrturo-pf/pf-base/blob/main/AGENTS.md); this file adds
only what is specific to `pf-db`.

## Scope

PostgreSQL schema and Alembic migrations for the PF (Personal Finances) ecosystem. **This repo owns DDL and migrations only** — no application code, no HTTP API, no ORM models.

### Purpose

`pf-db` is the single source of truth for all PostgreSQL database objects shared across the PF ecosystem microservices. All consuming microservices connect to the same PostgreSQL instance; each microservice keeps its own SQLAlchemy models and repositories.

```
pf-db/
├── alembic/
│   ├── env.py                     # async runner; reads DATABASE_URL from .env
│   └── versions/
│       ├── 0001_rates_schema.py   # currencies, exchange_rates, economic_indices, income_tax_brackets
│       ├── 0002_payroll_schema.py # pension/health/contribution tables + employers + payroll core + mv
│       ├── 0003_rename_tables_service_prefix.py # historical REF_*/INC_* prefix migration; current payroll objects use INC_*
│       └── 0004_export_jobs_table.py # REF_EXPORT_JOB: async CSV export job tracking
├── db/
│   ├── 01_schema.sql              # idempotent DDL reference (do NOT run in production)
│   ├── 02_seed_base.sql           # base seed: currencies, institutions, caps (only source), brackets, concepts
│   ├── 03_seed_test.sql           # test fixtures: plans, insurance providers/plans
│   └── 04_seed_real.sql           # production-realistic data
├── tests/
│   └── acceptance/                # downgrade_guards.sh, seed_real_owner.sh (run by CI)
├── alembic.ini
├── docker-compose.yml             # postgres:16, port ${PF_DB_PORT:-5432}
├── Makefile
└── pyproject.toml
```

## Architecture

### Design principles

- Idempotent migrations: all DDL uses `CREATE ... IF NOT EXISTS` or equivalent patterns
- Idempotent seeds: all `INSERT` use `ON CONFLICT DO UPDATE` or `ON CONFLICT DO NOTHING`
- Hand-written SQL only — no autogenerate (`target_metadata = None`)
- Always provide `downgrade()` — never leave it as `pass`
- Monetary/rate columns: `NUMERIC` only, never `FLOAT`
- Migrations before traffic: the GitHub Actions `migrate` job applies `alembic upgrade head` to Neon on every merge to `main`, before consumers deploy against the new schema
- **Cloud cost is always the priority in cloud decisions**: cheapest viable option first.
  This is why migrations run in a free GitHub Actions job against Neon instead of an
  always-on or provisioned service. Any future infra addition here must justify its cost
  vs. this alternative — see [`docs/ci.md`](docs/ci.md#invariants-never-violate).

### Local vs production schema application

| Context | Method |
|---|---|
| Local dev | `make schema-apply` (runs `db/01_schema.sql` via `docker exec psql`) |
| CI | `make migrate` → `alembic upgrade head` (requires DB access) |
| Production (Neon) | GitHub Actions `migrate` job (`Apply migrations & seed database`, `needs: check`): `alembic upgrade head` on push to `main`. This is the only production migration path |

The `db/01_schema.sql` file is **idempotent DDL** for human reference and local bootstrapping.
Alembic migration files are the **authoritative source of truth** for production and CI.

## Invariants

### CLI policy

Do not implement, add, restore, or expand any product-facing CLI command in `pf-db`. Existing development, migration, deployment, and automation commands such as `make` and repository scripts may still be used unless explicitly prohibited. Use migrations, Make targets, and existing automation instead. Any exception requires explicit user approval first.

### Invariants (never violate)

1. **Migrations before traffic** — any deployment that consumes this DB needs the schema
   migrated first. The GitHub Actions `migrate` job (merge to `main`, Neon) is the only
   production path.
2. **No application code** — this repo has no `src/`, no FastAPI routes, no business logic.
   ORM models live in the consuming microservices.
3. **No autogenerate** — `target_metadata = None` in `alembic/env.py`. Migrations are hand-written raw SQL.
4. **Idempotent seeds** — all `INSERT` statements in `db/02_seed_base.sql` use `ON CONFLICT DO UPDATE`
   or `ON CONFLICT DO NOTHING`. Running seeds multiple times must be safe.
5. **No float columns** — all monetary/rate columns use `NUMERIC`. Never `FLOAT`.
6. **Schema-apply is local only** — `db/01_schema.sql` is never applied in CI or production.
   Alembic is the production path.

## Contracts

### Table ownership

Current tables follow the `REF_*` (pf-svc-reference) / `INC_*` (pf-svc-income) naming convention
introduced by the production schema migration (uppercase, service prefix, maximum 30 ASCII
characters for table/materialized-view names). Migration `0003` is retained as historical
context for the original `INC_*` names. PostgreSQL's technical ceiling is
63 bytes for every identifier; indexes, constraints, sequences, and other
auxiliary identifiers must remain below that ceiling with explicit names. See
[`docs/tables.md`](docs/tables.md) for the full list with schemas and sample data.

| Tables | Domain |
|---|---|
| `REF_RATE_UNIT`, `REF_RATE_VALUE`, `REF_ECON_INDEX`, `REF_TAX_BRCKT`, `REF_EXPORT_JOB` | financial rates |
| 15 payroll tables + `INC_MV_PAY_SUMMARY` materialized view | payroll |
| `USR_*` identity and workspace tables | identity and workspaces (`pf-svc-user`) |

Ownership means: only the microservices that own a domain write to those tables.
Any microservice may read shared tables when required by an approved integration
contract. Consumers should prefer documented service APIs when one exists.

### Consuming microservices

| Microservice | Domain | Connection env var | Repo |
|---|---|---|---|
| `pf-svc-reference` | financial rates | `PF_SVC_REFERENCE_DATABASE_URL` | `../pf-svc-reference` |
| `pf-svc-income` | payroll | `PF_SVC_INCOME_DATABASE_URL` | `../pf-svc-income` |
| `pf-svc-user` | identity and workspaces | `PF_SVC_USER_DATABASE_URL` | `../pf-svc-user` |

All services connect to the same PostgreSQL instance managed by this repo.
Each keeps its own SQLAlchemy ORM models and repositories — no ORM code lives here.

### Service database identity policy

`pf-db` owns the database role and grant contract consumed by `pf-svc-reference`,
`pf-svc-income` and `pf-svc-user`. Every service must have its own login user/role with explicit,
least-privilege permissions for its domain. Runtime identities must not be
shared between services and must not be an owner, superuser, migrator, backup,
or operator identity.

Maintain and review an explicit matrix covering, at minimum:

- service-to-role mapping;
- tables, schemas, sequences, and materialized views readable or writable by
  each service;
- explicit exclusions for other domains and migration metadata;
- role attributes, memberships, ownership, and default privileges;
- credential storage, rotation, cutover, rollback, and consumer validation.

The read-only agent role `pf_agent_read` (`IMP-053`) is documented in [`docs/agent-read-role.md`](docs/agent-read-role.md); `make agent-role-check` guards its grants.
The `pf-svc-income` runtime identity (`pf_payroll_app`, group `pf_payroll_runtime`) is documented in [`docs/payroll-runtime-role.md`](docs/payroll-runtime-role.md); `make payroll-role-check` guards its grants.

Derive grants from the consuming service's actual code-backed read/write paths,
apply them idempotently, and validate them with effective-privilege checks and
service compatibility checks. A service must never receive broader access as a
local workaround; changes to the matrix require explicit approval and
coordination with the affected service repository.

## Development

### Code style

- ruff: `extend-select = ["D", "E", "W", "UP"]`, `pep257` convention
- Docstrings required for `alembic/env.py` and migration files
- PEPs: 484 (type hints), 498 (f-strings), 621 (pyproject.toml)
- Never use `print` — use alembic logger if needed

### Development commands

See [`docs/development.md`](docs/development.md) for the complete development workflow:
- Database commands (local-up, db-reset, adminer-up, etc.)
- Migration commands (migrate, rollback, migration-check)
- Quality checks (lint, check)
- Common workflows (schema.sql vs Alembic, adding tables)

Quick reference:

```bash
make local-up              # full bootstrap: DB + schema + base seed
make local-up-test         # same + test fixtures
make migrate               # alembic upgrade head
make check                 # lint + migration-check
```

### Git hooks

Installed automatically by `make install` via `git config core.hooksPath .githooks`:

| Hook | Runs | Bypass |
|---|---|---|
| `pre-commit` | lint | `git commit --no-verify` |

### Environment variables

See [Configure environment](docs/getting-started.md#step-3-configure-environment) for the default `DATABASE_URL`.

| Variable | Default | Purpose |
|---|---|---|
| `DATABASE_URL` | `postgresql+asyncpg://pf_db:pf_db@localhost:5432/pf_db` | Connection for Alembic and seed targets |
| `PF_DB_PORT` | `5432` | Host port exposed by docker-compose |
| `PIP_ARTIFACTORY` | *(unset)* | Pip index URL for `make install`/`reinstall`; set to Corporative Artifactory URL when on VPN |

### Destructive downgrades and tests

- A `downgrade()` that would drop or rewrite data refuses (`RAISE EXCEPTION`, "no rows were changed") when data exists; migrations `0026` and `0027` do this and have no data-preserving path. Downgrades are for local or disposable databases only.
- Production is fixed forward with a new migration. Never run `alembic downgrade` or `make rollback` against production.
- `tests/acceptance/` holds the acceptance tests run by CI: `downgrade_guards.sh` (`make downgrade-check`) and `seed_real_owner.sh` (`make seed-real-check`). Do not edit them to make code pass; if code and a test disagree, stop and report.
- `make seed-real` is local only: it inserts a synthetic owner and loads `db/04_seed_real.sql` with `seed_owner_uid`.

### Adding a migration

See [`docs/migrations.md`](docs/migrations.md) for the complete migration guide:
- Creating a new migration (step-by-step)
- Migration patterns (add table, column, index, FK, data migration)
- Invariants (never violate)
- Testing migrations (upgrade, local-only downgrade, from scratch)
- Common mistakes and best practices

Quick reference:

1. Create `alembic/versions/NNNN_description.py` with correct `revision` and `down_revision`
2. Implement `upgrade()` and `downgrade()` using raw SQL via `op.execute()`
3. Update `db/01_schema.sql` with corresponding DDL
4. Run `make migrate` to apply; on a local or disposable database only, `make rollback` to verify the downgrade (a downgrade that would destroy data refuses, see [`docs/migrations.md`](docs/migrations.md#rollback-strategy))
5. Run `make check` - must pass clean before committing

## Validation

### Migration TDD

Develop database changes with test-first executable schema assertions. Before or alongside the migration, define checks for the expected upgrade behavior, schema objects, constraints, indexes, data invariants, and compatibility with consuming services.

Every migration must validate:

- upgrade from the previous revision;
- downgrade to the previous revision on a disposable database (or a refusal when data exists);
- idempotency where applicable;
- schema and data invariants;
- consumer compatibility when shared objects change.

This is the database-specific form of the ecosystem's TDD policy; a migration does not need artificial unit tests when an executable migration/schema check is the meaningful test.

### CI

See [`docs/ci.md`](docs/ci.md) for the complete CI guide:
- Pipeline structure (`check` job and the post-merge `migrate` job)
- Migration application workflow (GitHub Actions `migrate` job to Neon)
- Common CI failures and solutions
- Rollback strategy
- Deployment coordination with pf-svc-reference and pf-svc-income

Quick reference:

- **Every PR (`check` job, `Database migration validation`):** `alembic upgrade head` + `make migration-check` against fresh postgres:16, plus `make downgrade-check` and `make seed-real-check` (`tests/acceptance/`) and lint
- **Production:** A merge to protected `main` runs the `migrate` job (`Apply migrations & seed database`, `needs: check`), which applies migrations and the base seed to Neon. The real seed (`db/04_seed_real.sql`) is local only and never runs in production

## Workflow

### Repository contribution workflow

Work on a dedicated branch and submit every change through a pull request targeting
`main`. Direct pushes, force-pushes, and deletion of `main` are blocked. This
single-maintainer repository does not currently require an additional approval,
but all review conversations must be resolved before merge. Validate migrations
locally and in CI before merging; the merge itself releases the migration through
the `migrate` job.

### Language policy

Follow the root [language rule](https://github.com/mrturo-pf/pf-base/blob/main/AGENTS.md#shared-rules): English for code, identifiers, comments,
and documentation, including migration files (official Chilean regulatory terms,
SQL literals, and seed data may stay in Spanish when translation would change their
meaning).

### Versioning

Follow the root [shared rules](https://github.com/mrturo-pf/pf-base/blob/main/AGENTS.md#shared-rules) (SemVer, English Conventional Commits, no
autonomous commit/push/PR/issue) and [GitHub and network operations](https://github.com/mrturo-pf/pf-base/blob/main/AGENTS.md#github-and-network-operations)
(post-push monitoring and network resilience).
