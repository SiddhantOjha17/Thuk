"""Review cards for imported (and uncategorised) expenses."""

import uuid
from datetime import UTC, datetime

from fastapi import APIRouter, Depends, HTTPException, status
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.auth.dependencies import get_current_user
from app.database.base import get_db
from app.database.models import Category, User
from app.database.schemas import ImportCategoryAssign, ImportResponse
from app.services import importer

router = APIRouter()


async def _load(db: AsyncSession, user: User, import_id: uuid.UUID):
    record = await importer.get_import(db, user.id, import_id, lock=True)
    if not record:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Import not found")
    return record


@router.get("", response_model=list[ImportResponse])
async def list_open_imports(
    user: User = Depends(get_current_user),
    db: AsyncSession = Depends(get_db),
):
    """Cards the user hasn't dismissed, oldest first."""
    records = await importer.get_open_imports(db, user.id)
    return [await importer.build_response(db, r) for r in records]


@router.post("/{import_id}/rows/{row_id}/category", response_model=ImportResponse)
async def set_row_category(
    import_id: uuid.UUID,
    row_id: int,
    body: ImportCategoryAssign,
    user: User = Depends(get_current_user),
    db: AsyncSession = Depends(get_db),
):
    record = await _load(db, user, import_id)
    result = await db.execute(
        select(Category).where(Category.id == body.category_id, Category.user_id == user.id)
    )
    category = result.scalar_one_or_none()
    if not category:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Category not found")
    if not await importer.assign_category(db, record, row_id, category):
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Expense not found")
    response = await importer.build_response(db, record)
    await db.commit()
    return response


@router.post("/{import_id}/rows/{row_id}/add", response_model=ImportResponse)
async def add_skipped_row(
    import_id: uuid.UUID,
    row_id: int,
    user: User = Depends(get_current_user),
    db: AsyncSession = Depends(get_db),
):
    record = await _load(db, user, import_id)
    if not await importer.add_skipped_row(db, record, row_id):
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail="Row can't be added")
    response = await importer.build_response(db, record)
    await db.commit()
    return response


@router.post("/{import_id}/dismiss", status_code=status.HTTP_204_NO_CONTENT)
async def dismiss_import(
    import_id: uuid.UUID,
    user: User = Depends(get_current_user),
    db: AsyncSession = Depends(get_db),
):
    record = await _load(db, user, import_id)
    record.dismissed_at = datetime.now(UTC)
    await db.commit()
