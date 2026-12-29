# CI Guide

Continuous Integration pipeline for pf-db: validation and production migration workflow.

## Overview

Every PR to `main` runs against a fresh PostgreSQL 16 service container to validate:
- Migrations apply cleanly
- The database is at the migration head
- The destructive downgrades refuse when data exists, and the real seed is owner-scoped
- Code style is consistent

A merge to `main` applies the migrations to Neon automatically through the GitHub Actions
`migrate` job. This repository's workflow does not use a Cloud Run Job for migrations.

## Pipeline structure

The workflow is `.github/workflows/deploy.yml` (`CI / Deploy migrations to Neon`).

### PR workflow

```
Pull Request → main
  └─> changes job (Detect release changes)
        └─> check job (Database migration validation)
              ├─> Checkout code and pf-svc-common composite actions
              ├─> Setup Python and install dependencies
              ├─> Run migrations against fresh PostgreSQL 16 (alembic upgrade head)
              ├─> Verify the database is at migration head (make migration-check)
              ├─> Check the contribution caps seed (scripts/check_contribution_caps.sh)
              ├─> Check the destructive downgrades (make downgrade-check)
              ├─> Check the owner-scoped real seed (make seed-real-check)
              └─> Lint (make check)
```

**Duration:** ~2 minutes

### Push to main workflow

A merge to the protected `main` branch produces the `push` event that starts the
production workflow. Direct pushes, force-pushes, and deletion of `main` are
blocked by repository settings; changes must first arrive through a pull request
targeting `main`.

```
Push → main after a pull request merge
  └─> changes job
        └─> check job (same as PR)
              └─> migrate job (Apply migrations & seed database, needs: check)
                    └─> Notify (SMTP notification)
```

A push that changes only documentation files skips the `check` and `migrate` jobs.

**Duration:** 2 minutes

## Check job

The `check` job (`Database migration validation`) validates migrations against a fresh
PostgreSQL 16 service container.

### Steps

1. **Checkout code**
   - Checks out pf-db and the `pf-svc-common` composite actions

2. **Setup Python with dependencies**
   - Uses the shared `setup-python-deps` composite action and installs `.[dev]`

3. **Run migrations against fresh PostgreSQL**
   - `DATABASE_URL` points to the service container (`pf_db` / `pf_db` / `pf_db`)
   - Runs `alembic upgrade head`
   - **This is the critical validation step** - if migrations fail, PR is blocked

4. **Verify database is at migration head**
   - Runs `make migration-check`
   - Fails if `alembic current` does not report `(head)`

5. **Check the contribution caps seed**
   - Runs `scripts/check_contribution_caps.sh`

6. **Check the destructive downgrades**
   - Runs `make downgrade-check` (`tests/acceptance/downgrade_guards.sh`)
   - Migrations `0026` and `0027` must refuse to downgrade when data exists

7. **Check the real seed**
   - Runs `make seed-real-check` (`tests/acceptance/seed_real_owner.sh`)
   - The real seed must be scoped to the owner given by `seed_owner_uid`

8. **Lint**
   - Runs `make check` (ruff on the migration files)

### Success criteria

All of the following must pass:
- the PostgreSQL service container starts successfully
- `alembic upgrade head` exits with code 0
- `make migration-check` exits with code 0
- the contribution caps check passes (`scripts/check_contribution_caps.sh`: seed applied twice on a scratch database, no change on the second run, caps list and coverage verified)
- `make downgrade-check` and `make seed-real-check` exit with code 0
- lint exits with code 0

If any step fails, the PR cannot be merged.

## Production migration workflow

On a successful merge to protected `main`, the `migrate` job applies migrations and
the base seed to Neon automatically. The merge is the release approval; there is no
separate manual production approval gate.

## Migration application workflow

After the merge, migrations are applied to production by the GitHub Actions `migrate`
job (`Apply migrations & seed database`, `needs: check`). It is the only production
migration path.

### The `migrate` job

1. Validates that the migration identity (`MIGRATION_DATABASE_URL` secret, never a
   service runtime credential) owns the target schema objects
2. Runs `alembic upgrade head` (errors are redacted before they are printed)
3. Runs `make migration-check`
4. Applies the base seed `db/02_seed_base.sql`

The real seed (`db/04_seed_real.sql`) is not applied in production. It is local only:
`make seed-real` inserts a synthetic owner and loads it with `seed_owner_uid`.

The job uses the concurrency group `deploy-pf-db-production` and never cancels a
running migration.

### Verification

After the job completes, check the workflow run in GitHub Actions: the job and
`Verify DB is at migration head` steps must be green. To read the production revision
(owner or authorized operator only):

```sql
SELECT * FROM alembic_version;
```

## Common CI failures

### Failure: "relation already exists"

**Cause:** Migration DDL is not idempotent.

**Example:**
```python
def upgrade() -> None:
    op.execute("CREATE TABLE example (...);")  # Fails if table exists
```

**Solution:**
```python
def upgrade() -> None:
    op.execute("CREATE TABLE IF NOT EXISTS example (...);")
```

### Failure: "target database is newer than migration script"

**Cause:** Database has a revision that doesn't exist in the codebase.

**Solution:**
1. Check `alembic_version` table in the test database
2. Ensure all revisions in `alembic/versions/` are sequential
3. Reset the local test database: `make db-reset`

### Failure: "DB is not at migration head"

**Cause:** `make migration-check` found the database behind the latest revision.

**Example:**
- `alembic/versions/0003_new_feature.py` exists
- But `down_revision = '0002'` and `revision = '0003'`
- And the database only has revision `0001`

**Solution:**
- Ensure migrations are applied: `alembic upgrade head`
- Or fix the `down_revision` chain

### Failure: "ruff check failed"

**Cause:** Migration file violates code style.

**Common issues:**
- Missing docstring
- Lines too long (> 120 chars)
- Trailing whitespace

**Solution:**
```bash
# Run ruff locally
ruff check alembic/

# Auto-fix
ruff check --fix alembic/
```

## Rollback strategy

Production is fixed forward. Never run `alembic downgrade` or `make rollback` against
production: downgrades are for local or disposable databases only.

### Destructive downgrades refuse when data exists

A `downgrade()` that would drop or rewrite data must refuse instead. Migrations `0026`
and `0027` raise an exception ("no rows were changed") when data exists, and have no
data-preserving path. `make downgrade-check` verifies this in CI.

### Fix-forward migration

If a migration misbehaves in production, create a new migration that fixes the issue:

```python
# alembic/versions/0004_fix_issue.py
"""Fix issue introduced in 0003

Revision ID: 0004
Revises: 0003
"""
from alembic import op

revision = '0004'
down_revision = '0003'

def upgrade() -> None:
    # Undo the problematic change from 0003
    op.execute("ALTER TABLE example DROP COLUMN problematic_field;")

def downgrade() -> None:
    # Re-add the field (mirrors 0003 upgrade)
    op.execute("ALTER TABLE example ADD COLUMN problematic_field VARCHAR(50);")
```

Merging it runs the `migrate` job again. See also
[Migrations Guide](migrations.md#rollback-strategy).

## Notifications

The pipeline sends SMTP notifications on push to `main`.

### Configuring notifications

Set the following GitHub Secrets:

| Secret | Example |
|---|---|
| `MAIL_SERVER` | `smtp.gmail.com` |
| `MAIL_PORT` | `587` |
| `MAIL_USERNAME` | `ci@example.com` |
| `MAIL_PASSWORD` | `<app-password>` |
| `MAIL_FROM` | `pf-db CI <ci@example.com>` |
| `MAIL_TO` | `team@example.com` |

### Notification triggers

**Failure:**
- Sent if the `changes`, `check` or `migrate` job fails on push to `main`
- Does not fire on PR failures
- Does not fire when a job is skipped

**Success:**
- Sent after migrations are successfully applied

## Deployment coordination

pf-db migrations must complete **before** consumers that need the new schema deploy
(pf-svc-reference, pf-svc-income, pf-svc-user).

### Correct order

```
1. pf-db: merge to main → migrate job (alembic upgrade head on Neon)
   └─> wait for the run to succeed

2. Consumer services (pf-svc-reference, pf-svc-income, pf-svc-user): deploy
   └─> can now rely on the new schema
```

Each consumer deploys from its own repository workflow; pf-db does not trigger them.
Follow each service's deployment guide.

## Invariants (never violate)

### 1. Cost first, always

Any cloud infra decision here must default to the cheapest viable option. This is why
migrations run in a free GitHub Actions job against Neon instead of an always-on or
provisioned service.

**Why:** No reason to keep compute running 24/7 for a task that fires once per merge.

### 2. Migrations before traffic

The `migrate` job must complete before a consumer relies on the new schema.

**Why:** Ensures schema is up-to-date before application code runs.

### 3. Merge is the production release approval

Production migrations run only after a pull request is merged into protected
`main`. CI validation must pass before merge.

### 4. CI must pass

Never merge a PR if CI fails.

**Why:** Indicates the migration will fail in production.

### 5. No autogenerate

Never use `alembic revision --autogenerate`.

**Why:** pf-db has no ORM models (`target_metadata = None`). Autogenerate would fail or produce incorrect migrations.

## Troubleshooting CI

### CI is slow

**Expected duration:** ~2 minutes

**If slower:**
1. Check if the PostgreSQL service container is starting slowly
2. Check if migrations are taking a long time (complex DDL)
3. Check GitHub Actions runner queue

### CI fails intermittently

**Possible causes:**
- Network issues (image pull)
- PostgreSQL startup timeout
- Flaky migration (race condition)

**Solution:**
- Retry the workflow
- If persists, investigate migration code

### CI passes locally but fails in CI

**Possible causes:**
- Different PostgreSQL version (local vs CI)
- Different environment variables
- Migration assumes existing data (CI starts from scratch)

**Solution:**
- Run `make local-up-real` to test migrations from scratch
- Ensure migrations are idempotent

## See also

- [Getting Started](getting-started.md) - Installation and setup
- [Development Guide](development.md) - Make commands and workflows
- [Migrations Guide](migrations.md) - Creating and managing migrations
- [pf-svc-reference Deployment Guide](https://github.com/mrturo-pf/pf-svc-reference/blob/main/docs/deployment.md) - Service deployment
- [pf-svc-income Deployment Guide](https://github.com/mrturo-pf/pf-svc-income/blob/main/docs/deployment.md) - Service deployment
