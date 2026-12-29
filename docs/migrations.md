# Migrations Guide

Creating, testing, and managing Alembic migrations for pf-db.

## Overview

pf-db uses **Alembic** for database migrations. Migrations are the authoritative source of truth for production schema changes.

**Key facts:**
- All migrations are **hand-written SQL** (no autogenerate)
- Migrations always run **before traffic** (the GitHub Actions `migrate` job applies them to Neon on merge to `main`)
- Every migration must have an `upgrade()` and `downgrade()` function; downgrades are local or disposable only, and a destructive one refuses when data exists (production is fixed forward)
- All migrations must be **idempotent** (safe to run multiple times)

## Migration file structure

Migration files live in `alembic/versions/`:

```
alembic/
├── env.py                     # async runner; reads DATABASE_URL from .env
└── versions/
    ├── 0001_rates_schema.py   # currencies, exchange_rates, economic_indices, income_tax_brackets
    ├── 0002_payroll_schema.py # pension/health/contribution tables + employers + payroll core + mv
    ├── 0003_rename_tables_service_prefix.py # historical RAT_*/INC_* prefix migration
    └── 0017_rename_payroll_objects_to_income.py # current INC_* → INC_* migration
```

Migration `0017_rename_payroll_objects_to_income.py` is the current service-identity/schema boundary: production payroll objects use `INC_*`, while `INC_*` references in migrations `0003`–`0012` describe the historical pre-rename schema and must remain replayable.

### File naming convention

```
NNNN_description.py
```

- `NNNN`: Sequential revision number (e.g., `0001`, `0002`, `0003`)
- `description`: Brief description in snake_case (e.g., `add_currencies_table`, `payroll_schema`)

### File template

```python
"""Brief description of the change

Revision ID: NNNN
Revises: NNNN-1
Create Date: YYYY-MM-DD
"""
from alembic import op

# Revision identifiers
revision = 'NNNN'
down_revision = 'NNNN-1'  # or None for first migration

def upgrade() -> None:
    """Apply the migration."""
    op.execute("""
        CREATE TABLE example (
            id SERIAL PRIMARY KEY,
            name VARCHAR(100) NOT NULL
        );
    """)

def downgrade() -> None:
    """Rollback the migration."""
    op.execute("""
        DROP TABLE example;
    """)
```

## Identifier policy

Before approving a migration that creates or renames database objects, run:

```bash
make identifier-check
```

The policy is:

- PostgreSQL identifiers must remain within 63 UTF-8 bytes;
- tables and materialized views use uppercase ASCII names of at most 30 characters
  with an explicit `RAT_`, `INC_`, or `INC_` prefix;
- sequences, indexes, constraints, schemas, and other auxiliary names must use
  explicit deterministic names below the 63-byte ceiling;
- automatic PostgreSQL identifier truncation is forbidden;
- proposed physical names must be validated in migration upgrade/downgrade and
  consumer compatibility checks before production.

`make identifier-check` validates the versioned base DDL and proposed names can be
passed explicitly with `--identifier KIND:NAME` to the underlying script.


### Step 1: Determine the revision number

```bash
# List existing migrations
ls alembic/versions/

# Output:
# 0001_rates_schema.py
# 0002_payroll_schema.py

# Next revision: 0003
```

### Step 2: Create the migration file

Create `alembic/versions/0003_description.py`:

```python
"""Add example table

Revision ID: 0003
Revises: 0002
Create Date: 2024-01-15
"""
from alembic import op

revision = '0003'
down_revision = '0002'

def upgrade() -> None:
    op.execute("""
        CREATE TABLE example (
            id SERIAL PRIMARY KEY,
            name VARCHAR(100) NOT NULL,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
        );
        
        CREATE INDEX idx_example_name ON example(name);
    """)

def downgrade() -> None:
    op.execute("""
        DROP INDEX idx_example_name;
        DROP TABLE example;
    ")
```

### Step 3: Update db/01_schema.sql

Add the corresponding DDL to `db/01_schema.sql` for local development reference:

```sql
-- Example table
CREATE TABLE IF NOT EXISTS example (
    id SERIAL PRIMARY KEY,
    name VARCHAR(100) NOT NULL,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

CREATE INDEX IF NOT EXISTS idx_example_name ON example(name);
```

**Important:** Use `CREATE ... IF NOT EXISTS` to make it idempotent.

### Runtime grants for recreated objects

When a migration drops and recreates a table or materialized view, PostgreSQL does
not preserve grants from the old object. Re-apply the least-privilege runtime grant
in the same migration chain. For example, revision `0019` restores `SELECT` on
`INC_MV_PAY_SUMMARY` for existing login roles that already have `SELECT` on
`INC_PAYROLL`, which avoids assuming a provider-specific role name. Do not grant
access to `PUBLIC` or use a migration-owner credential for service traffic.

### Partial unique indexes and guarded downgrades

Migration `0030` is the reference for narrowing a uniqueness rule: create the new
(partial) unique index first with `IF NOT EXISTS`, then drop the old constraint with
`IF EXISTS`, so uniqueness is never absent. When the downgrade would re-impose a
stricter rule that data created after the upgrade may violate, check for violations
first and `RAISE EXCEPTION` with an explicit message instead of deleting rows. An
index change does not affect table privileges, so no grants are re-applied.

### Employer-scoped contract intervals

Employment-contract date ranges may overlap across different employers. The
exclusion constraint must compare both `employer_id` equality and date-range
overlap; a global date-range exclusion incorrectly rejects valid contracts for
unrelated employers. Revision `0020` enforces this scope in production and the
base DDL. Revision `0021` reapplies the materialized-view grant after provider
runtime roles are provisioned, so grants added after revision `0019` are covered.

### Step 4: Test the migration locally

```bash
# Start with migrations
make local-up-real

# Or if database is already running
make migrate

# Verify migration applied
docker exec -it pf-db-postgres psql -U pf_db -d pf_db -c "SELECT * FROM alembic_version;"
# Should show: 0003

# Test rollback (local or disposable database only)
make rollback

# Verify rolled back
docker exec -it pf-db-postgres psql -U pf_db -d pf_db -c "SELECT * FROM alembic_version;"
# Should show: 0002

# Re-apply
make migrate
```

### Step 5: Run quality checks

```bash
make check
```

This runs:
- `make lint` - ensures migration file follows code style
- `make migration-check` - ensures all migration files have corresponding DB versions

### Step 6: Commit

```bash
git add alembic/versions/0003_description.py db/01_schema.sql
git commit -m "feat: add example table for feature X"
```

## Migration patterns

### Adding a table

```python
def upgrade() -> None:
    op.execute("""
        CREATE TABLE new_table (
            id SERIAL PRIMARY KEY,
            name VARCHAR(100) NOT NULL,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
        );
    """)

def downgrade() -> None:
    op.execute("DROP TABLE new_table;")
```

### Adding a column

```python
def upgrade() -> None:
    op.execute("""
        ALTER TABLE existing_table 
        ADD COLUMN new_column VARCHAR(50);
    """)

def downgrade() -> None:
    op.execute("""
        ALTER TABLE existing_table 
        DROP COLUMN new_column;
    """)
```

### Adding an index

```python
def upgrade() -> None:
    op.execute("""
        CREATE INDEX idx_table_column ON table_name(column_name);
    """)

def downgrade() -> None:
    op.execute("DROP INDEX idx_table_column;")
```

### Adding a foreign key

```python
def upgrade() -> None:
    op.execute("""
        ALTER TABLE child_table 
        ADD CONSTRAINT fk_parent 
        FOREIGN KEY (parent_id) REFERENCES parent_table(id);
    """)

def downgrade() -> None:
    op.execute("""
        ALTER TABLE child_table 
        DROP CONSTRAINT fk_parent;
    """)
```

### Renaming a column

```python
def upgrade() -> None:
    op.execute("""
        ALTER TABLE table_name 
        RENAME COLUMN old_name TO new_name;
    """)

def downgrade() -> None:
    op.execute("""
        ALTER TABLE table_name 
        RENAME COLUMN new_name TO old_name;
    """)
```

### Data migration

```python
def upgrade() -> None:
    # 1. Add new column
    op.execute("""
        ALTER TABLE users ADD COLUMN status VARCHAR(20);
    """)
    
    # 2. Migrate data
    op.execute("""
        UPDATE users SET status = 'active' WHERE is_active = true;
    """)
    op.execute("""
        UPDATE users SET status = 'inactive' WHERE is_active = false;
    """)
    
    # 3. Drop old column (optional, or in a separate migration)
    op.execute("""
        ALTER TABLE users DROP COLUMN is_active;
    """)

def downgrade() -> None:
    # Reverse: add old column, migrate data, drop new column
    op.execute("""
        ALTER TABLE users ADD COLUMN is_active BOOLEAN;
    """)
    op.execute("""
        UPDATE users SET is_active = true WHERE status = 'active';
    """)
    op.execute("""
        UPDATE users SET is_active = false WHERE status = 'inactive';
    """)
    op.execute("""
        ALTER TABLE users DROP COLUMN status;
    """)
```

## Invariants (never violate)

### 1. Migrations before traffic

Any deployment that consumes this DB needs the schema migrated first. The GitHub Actions `migrate` job (merge to `main`, Neon) is the only production path.

**Production workflow:**
```
1. pf-db: merge to main, migrate job runs alembic upgrade head on Neon
2. pf-svc-reference, pf-svc-income and pf-svc-user: deploy and rely on the new schema
```

### 2. No application code

This repo has no `src/`, no FastAPI routes, no business logic. ORM models live in the consuming microservices (pf-svc-reference, pf-svc-income).

### 3. No autogenerate

`target_metadata = None` in `alembic/env.py`. Migrations are hand-written raw SQL. Never use `alembic revision --autogenerate`.

### 4. Idempotent seeds

All `INSERT` statements in `db/02_seed_base.sql` use `ON CONFLICT DO UPDATE` or `ON CONFLICT DO NOTHING`. Running seeds multiple times must be safe.

Example:

```sql
-- Idempotent insert
INSERT INTO "REF_RATE_UNIT" (code, name)
VALUES ('USD', 'United States Dollar')
ON CONFLICT (code) DO UPDATE SET name = EXCLUDED.name;
```

### 5. No float columns

All monetary/rate columns use `NUMERIC`. Never `FLOAT`.

```sql
-- Correct
exchange_rate NUMERIC(12, 4)

-- Wrong
exchange_rate FLOAT
```

**Reason:** `FLOAT` has precision issues. Financial calculations require exact decimal arithmetic.

### 6. Schema-apply is local only

`db/01_schema.sql` is never applied in CI or production. Alembic is the production path.

**Local:** `make schema-apply` (fast, for development)  
**CI/Prod:** `alembic upgrade head` (authoritative)

### 7. Always provide downgrade()

Never leave `downgrade()` as `pass`. Provide a downgrade that works on a local or disposable database. If it would drop or rewrite data, it must refuse when data exists (`RAISE EXCEPTION`, "no rows were changed") instead of destroying it.

```python
# Wrong
def downgrade() -> None:
    pass

# Correct
def downgrade() -> None:
    op.execute("DROP TABLE new_table;")
```

**Why:** Enables a local schema round trip and keeps the revision chain testable. It is not a production rollback path: production is fixed forward (see [Rollback strategy](#rollback-strategy)).

## Testing migrations

### Test upgrade

```bash
make local-up-real  # starts with all migrations applied
```

### Test upgrade + downgrade cycle

```bash
# Start with migrations
make local-up-real

# Get current revision
docker exec -it pf-db-postgres psql -U pf_db -d pf_db -c "SELECT * FROM alembic_version;"

# Roll back one migration (local or disposable database only)
make rollback

# Verify data still consistent
docker exec -it pf-db-postgres psql -U pf_db -d pf_db -c "\dt"

# Re-apply
make migrate

# Verify migration check passes
make migration-check
```

### Test from scratch

```bash
# Destroy database
make db-reset

# Start with migrations
make local-up-real

# All migrations should apply cleanly
make migration-check
```

## Common mistakes

### Mistake 1: Non-idempotent DDL

```python
# Wrong (fails if run twice)
def upgrade() -> None:
    op.execute("CREATE TABLE example (...);")

# Correct (idempotent)
def upgrade() -> None:
    op.execute("CREATE TABLE IF NOT EXISTS example (...);")
```

### Mistake 2: Using application logic

```python
# Wrong (imports from pf-svc-income)
from payroll.domain.payroll_period import PayrollPeriod

def upgrade() -> None:
    # Don't do this - migrations should be pure SQL
    pass
```

Migrations should contain **only SQL**. No imports from application code.

### Mistake 3: Forgetting to update schema.sql

```python
# alembic/versions/0003_add_column.py
def upgrade() -> None:
    op.execute("ALTER TABLE users ADD COLUMN status VARCHAR(20);")
```

**Don't forget:**
```sql
-- db/01_schema.sql
ALTER TABLE users ADD COLUMN IF NOT EXISTS status VARCHAR(20);
```

Both files must stay in sync.

### Mistake 4: Breaking changes without coordination

```python
# Wrong (breaks pf-svc-income immediately)
def upgrade() -> None:
    op.execute("DROP COLUMN critical_field;")
```

**Correct approach (multi-step migration):**

**Migration 1:** Add new column, keep old one
```python
def upgrade() -> None:
    op.execute("ALTER TABLE users ADD COLUMN new_field VARCHAR(50);")
    op.execute("UPDATE users SET new_field = old_field;")
```

**Application change:** Update pf-svc-income to use `new_field`

**Migration 2:** Drop old column (after application deployed)
```python
def upgrade() -> None:
    op.execute("ALTER TABLE users DROP COLUMN old_field;")
```

## CI pipeline

See [CI Guide](ci.md) for details on how migrations are validated in CI.

**Quick summary:**
1. PR runs `alembic upgrade head` and `make migration-check` against a fresh PostgreSQL, then `make downgrade-check`, `make seed-real-check` and lint (`make check`)
2. Merge to protected `main` after CI validation
3. The GitHub Actions `migrate` job applies `alembic upgrade head` to Neon

## Production deployment

Migrations are applied by the GitHub Actions `migrate` job
(`Apply migrations & seed database`, `needs: check`) on every merge to `main`. It is
the only production migration path; there is no manual job. It validates the migration
identity, runs `alembic upgrade head`, runs `make migration-check` and applies the base
seed. The real seed is local only (`make seed-real`).

Consumers deploy from their own repositories after the `migrate` run succeeds.

## Rollback strategy

Production is fixed forward. Never run `alembic downgrade` or `make rollback` against
production; downgrades are for local or disposable databases only.

**Destructive-downgrade policy:** a `downgrade()` that would drop or rewrite data
refuses (`RAISE EXCEPTION`, "no rows were changed") when data exists. Migrations `0026`
and `0027` do this and have no data-preserving path. `make downgrade-check` verifies the
refusal in CI.

**Fix forward:** if a migration causes issues in production, deploy a new migration
that fixes it.
```python
# alembic/versions/0004_fix_issue.py
def upgrade() -> None:
    # Fix the issue introduced by 0003
    op.execute("ALTER TABLE example DROP COLUMN problematic_field;")
```

## See also

- [Development Guide](development.md) - Make commands and workflows
- [Tables Reference](tables.md) - Schema documentation
- [CI Guide](ci.md) - Pipeline validation
- [Getting Started](getting-started.md) - Installation and setup