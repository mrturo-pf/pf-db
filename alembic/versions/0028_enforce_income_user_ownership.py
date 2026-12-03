"""Enforce non-null local-user ownership on income entities.

Revision ID: 0028
Revises: 0027
Create Date: 2026-12-03

This is the contract phase of the staged income ownership migration. It must
run only after the verified legacy-owner backfill and null-ownership check.
"""

from __future__ import annotations

from alembic import op

revision: str = "0028"
down_revision: str | None = "0027"
branch_labels: str | None = None
depends_on: str | None = None

_OWNED_TABLES = (
    "INC_EMPLOYER",
    "INC_EMP_CONT",
    "INC_PENS_PLAN",
    "INC_HLTH_PLAN",
    "INC_COMP_PLAN",
    "INC_PAY_CONCEPT",
    "INC_PAYROLL",
    "INC_PAY_PRD_HLTH",
    "INC_PAY_PRD_COMP",
    "INC_PAY_ITEM",
    "INC_PAY_PDF_TEMPLATE",
)


def upgrade() -> None:
    """Validate ownership and make USER_ID mandatory for every income table."""
    for table_name in _OWNED_TABLES:
        fk_name = f"fk_{table_name.lower()}_user_id"
        check_name = f"ck_{table_name.lower()}_user_id_not_null"
        op.execute(
            f'ALTER TABLE "{table_name}" '
            f'VALIDATE CONSTRAINT "{fk_name}"'
        )
        op.execute(
            f'ALTER TABLE "{table_name}" '
            f'ADD CONSTRAINT "{check_name}" '
            'CHECK ("USER_ID" IS NOT NULL) NOT VALID'
        )
        op.execute(
            f'ALTER TABLE "{table_name}" '
            f'VALIDATE CONSTRAINT "{check_name}"'
        )
        op.execute(
            f'ALTER TABLE "{table_name}" ALTER COLUMN "USER_ID" SET NOT NULL'
        )
        op.execute(
            f'ALTER TABLE "{table_name}" '
            f'DROP CONSTRAINT "{check_name}"'
        )


def downgrade() -> None:
    """Restore nullable USER_ID while retaining the ownership foreign keys."""
    for table_name in reversed(_OWNED_TABLES):
        op.execute(
            f'ALTER TABLE "{table_name}" ALTER COLUMN "USER_ID" DROP NOT NULL'
        )
