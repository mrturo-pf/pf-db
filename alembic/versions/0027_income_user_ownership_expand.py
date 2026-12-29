"""Add nullable local-user ownership columns to income entities.

Revision ID: 0027
Revises: 0026
Create Date: 2026-12-02

This is the expand phase of the staged income ownership migration. Existing
rows remain valid with nullable USER_ID until the verified legacy-owner login
and backfill are complete. Constraint enforcement belongs to a later migration.
Reference/catalog tables remain global and are intentionally unchanged.
"""

from __future__ import annotations

from alembic import op

revision: str = "0027"
down_revision: str | None = "0026"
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
    """Add nullable USER_ID ownership references to user-owned income tables."""
    for table_name in _OWNED_TABLES:
        constraint_name = f"fk_{table_name.lower()}_user_id"
        index_name = f"idx_{table_name.lower()}_user_id"
        op.execute(
            f'ALTER TABLE "{table_name}" '
            'ADD COLUMN IF NOT EXISTS "USER_ID" BIGINT'
        )
        op.execute(
            f'ALTER TABLE "{table_name}" '
            f'ADD CONSTRAINT "{constraint_name}" '
            'FOREIGN KEY ("USER_ID") REFERENCES "USR_USER" (id) '
            'ON DELETE RESTRICT'
        )
        op.execute(
            f'CREATE INDEX IF NOT EXISTS "{index_name}" '
            f'ON "{table_name}" ("USER_ID")'
        )


def downgrade() -> None:
    """Remove nullable ownership columns, refusing if any owner value exists."""
    counts = " UNION ALL ".join(
        f'SELECT count("USER_ID") AS c FROM "{table_name}"'
        for table_name in _OWNED_TABLES
    )
    op.execute(
        f"""
        DO $$
        DECLARE
            owned_values BIGINT;
        BEGIN
            SELECT sum(c) INTO owned_values FROM ({counts}) AS owned;
            IF owned_values > 0 THEN
                RAISE EXCEPTION
                    'Cannot downgrade 0027: % non-null "USER_ID" value(s) exist '
                    'in the user-owned income tables, and dropping the column '
                    'would destroy the ownership data. Back up and resolve the '
                    'ownership data manually (no rows were changed) and retry.',
                    owned_values;
            END IF;
        END
        $$
        """
    )
    for table_name in reversed(_OWNED_TABLES):
        constraint_name = f"fk_{table_name.lower()}_user_id"
        index_name = f"idx_{table_name.lower()}_user_id"
        op.execute(f'DROP INDEX IF EXISTS "{index_name}"')
        op.execute(
            f'ALTER TABLE "{table_name}" '
            f'DROP CONSTRAINT IF EXISTS "{constraint_name}"'
        )
        op.execute(f'ALTER TABLE "{table_name}" DROP COLUMN IF EXISTS "USER_ID"')
