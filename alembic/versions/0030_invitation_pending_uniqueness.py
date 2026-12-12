"""Scope workspace invitation uniqueness to pending invitations.

Revision ID: 0030
Revises: 0029
Create Date: 2026-12-11

Migration 0026 made (workspace_id, normalized_email) unique across every
invitation status, so an email could never be invited again to a workspace after
its earlier invitation was accepted, expired, or revoked. The approved design
allows at most one PENDING invitation per workspace and email. This migration
replaces the table-wide constraint with a partial unique index over PENDING rows.

Existing rows already satisfy the stricter old constraint, so the new index
cannot fail on existing data. The index is created before the constraint is
dropped so uniqueness among PENDING rows is never absent. The downgrade refuses
to run, without deleting anything, when non-pending history contains duplicates.
"""

from __future__ import annotations

from alembic import op

revision: str = "0030"
down_revision: str | None = "0029"
branch_labels: str | None = None
depends_on: str | None = None


def upgrade() -> None:
    """Create the pending-only unique index, then drop the table-wide constraint."""
    op.execute(
        'CREATE UNIQUE INDEX IF NOT EXISTS uq_usr_invitation_pending '
        'ON "USR_WORKSPACE_INVITATION" (workspace_id, normalized_email) '
        "WHERE status = 'PENDING'"
    )
    op.execute(
        'ALTER TABLE "USR_WORKSPACE_INVITATION" '
        "DROP CONSTRAINT IF EXISTS uq_usr_invitation_target"
    )


def downgrade() -> None:
    """Restore the table-wide constraint, refusing if duplicates exist."""
    op.execute(
        """
        DO $$
        DECLARE
            duplicate_targets BIGINT;
        BEGIN
            SELECT count(*) INTO duplicate_targets FROM (
                SELECT 1
                FROM "USR_WORKSPACE_INVITATION"
                GROUP BY workspace_id, normalized_email
                HAVING count(*) > 1
            ) AS duplicates;
            IF duplicate_targets > 0 THEN
                RAISE EXCEPTION
                    'Cannot downgrade 0030: % (workspace_id, normalized_email) '
                    'pair(s) have more than one invitation, which would violate '
                    'uq_usr_invitation_target. Resolve the duplicate invitation '
                    'rows manually (no rows were changed) and retry.',
                    duplicate_targets;
            END IF;
        END
        $$
        """
    )
    op.execute(
        """
        DO $$
        BEGIN
            IF NOT EXISTS (
                SELECT 1 FROM pg_constraint
                WHERE conname = 'uq_usr_invitation_target'
                  AND conrelid = '"USR_WORKSPACE_INVITATION"'::regclass
            ) THEN
                ALTER TABLE "USR_WORKSPACE_INVITATION"
                    ADD CONSTRAINT uq_usr_invitation_target
                    UNIQUE (workspace_id, normalized_email);
            END IF;
        END
        $$
        """
    )
    op.execute('DROP INDEX IF EXISTS uq_usr_invitation_pending')
