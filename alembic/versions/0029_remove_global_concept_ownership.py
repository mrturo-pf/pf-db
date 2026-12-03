"""Remove user ownership from the global payroll concept catalog.

Revision ID: 0029
Revises: 0028
Create Date: 2026-12-03

INC_PAY_CONCEPT is a shared seeded catalog. It must not carry local-user
ownership even though the earlier expand migration added USER_ID broadly.
"""

from __future__ import annotations

from alembic import op

revision: str = "0029"
down_revision: str | None = "0028"
branch_labels: str | None = None
depends_on: str | None = None


def upgrade() -> None:
    """Drop the accidental ownership objects from the global catalog."""
    op.execute(
        'ALTER TABLE "INC_PAY_CONCEPT" '
        'DROP CONSTRAINT IF EXISTS "fk_inc_pay_concept_user_id"'
    )
    op.execute('DROP INDEX IF EXISTS "idx_inc_pay_concept_user_id"')
    op.execute('ALTER TABLE "INC_PAY_CONCEPT" DROP COLUMN IF EXISTS "USER_ID"')


def downgrade() -> None:
    """Restore the transitional nullable ownership column if rolled back."""
    op.execute(
        'ALTER TABLE "INC_PAY_CONCEPT" '
        'ADD COLUMN IF NOT EXISTS "USER_ID" BIGINT'
    )
    op.execute(
        'ALTER TABLE "INC_PAY_CONCEPT" '
        'ADD CONSTRAINT "fk_inc_pay_concept_user_id" '
        'FOREIGN KEY ("USER_ID") REFERENCES "USR_USER" (id) ON DELETE RESTRICT'
    )
    op.execute(
        'CREATE INDEX IF NOT EXISTS "idx_inc_pay_concept_user_id" '
        'ON "INC_PAY_CONCEPT" ("USER_ID")'
    )
