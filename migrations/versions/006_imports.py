"""Add the imports table (review cards for imported expenses)

Revision ID: 006
Revises: 005
Create Date: 2026-12-22
"""
from typing import Sequence, Union

import sqlalchemy as sa
from alembic import op
from sqlalchemy.dialects import postgresql

revision: str = "006"
down_revision: Union[str, None] = "005"
branch_labels: Union[str, Sequence[str], None] = None
depends_on: Union[str, Sequence[str], None] = None


def upgrade() -> None:
    op.create_table(
        "imports",
        sa.Column("id", postgresql.UUID(as_uuid=True), primary_key=True),
        sa.Column(
            "user_id",
            postgresql.UUID(as_uuid=True),
            sa.ForeignKey("users.id", ondelete="CASCADE"),
            nullable=False,
        ),
        sa.Column("upload_id", sa.String(64), nullable=True),
        sa.Column("source", sa.String(10), nullable=False),
        sa.Column("rows", postgresql.JSONB(), nullable=False, server_default="[]"),
        sa.Column(
            "created_at", sa.DateTime(timezone=True), nullable=False, server_default=sa.func.now()
        ),
        sa.Column("dismissed_at", sa.DateTime(timezone=True), nullable=True),
        sa.UniqueConstraint("user_id", "upload_id", name="uq_imports_user_upload"),
    )
    op.create_index("ix_imports_user_id", "imports", ["user_id"])
    # See 003: keeps Supabase's public REST API away from the table.
    op.execute('ALTER TABLE "imports" ENABLE ROW LEVEL SECURITY')


def downgrade() -> None:
    op.drop_index("ix_imports_user_id", table_name="imports")
    op.drop_table("imports")
