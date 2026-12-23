"""Turn extracted transactions into expenses, and keep the review card for them."""

import uuid
from datetime import UTC, date, datetime, timedelta
from decimal import Decimal, InvalidOperation

from sqlalchemy import select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession
from sqlalchemy.orm import selectinload

from app.database import crud
from app.database.models import Category, Expense, Import, SourceType
from app.database.schemas import ImportResponse, ImportRowResponse
from app.utils.currency import format_amount
from app.utils.merchant import merchant_key, similar_merchants

_MAX_ROWS = 100
_MAX_AMOUNT = Decimal("9999999999")  # fits Numeric(12, 2)
_OPEN_FOR = timedelta(days=7)


def resolve_date(value: str | None, year_shown: bool, today: date) -> date:
    """Parse an extracted date, never returning one in the future."""
    try:
        parsed = date.fromisoformat(value or "")
    except ValueError:
        return today
    if year_shown:
        return min(parsed, today)
    # No year on screen: take the most recent past occurrence of that day.
    for year in range(today.year, today.year - 5, -1):
        try:
            candidate = parsed.replace(year=year)
        except ValueError:  # 29 Feb outside a leap year
            continue
        if candidate <= today:
            return candidate
    return today


def _clean_amount(value: float | None) -> Decimal | None:
    if value is None:
        return None
    try:
        amount = abs(Decimal(str(value))).quantize(Decimal("0.01"))
    except InvalidOperation:
        return None
    return amount if 0 < amount <= _MAX_AMOUNT else None


def _skip_reason(txn, amount: Decimal | None) -> str | None:
    if amount is None:
        return "unreadable"
    if txn.status != "success":
        return txn.status  # "failed" | "pending"
    if txn.direction == "credit":
        return "received"
    if txn.own_transfer:
        return "own_transfer"
    return None


def _is_bank_reference(reference: str) -> bool:
    """UPI reference numbers are 12 digits and comparable across apps and banks."""
    return len(reference) == 12 and reference.isdigit()


def _match_rank(row: dict, expense: Expense) -> int | None:
    """How strongly an existing expense looks like this row (lower is stronger)."""
    meta = expense.metadata_ or {}
    original = Decimal(meta.get("original_amount") or expense.amount)
    if (
        original != Decimal(row["amount"])
        or expense.expense_date.isoformat() != row["expense_date"]
        or expense.currency != row["currency"]
    ):
        return None

    ref, other_ref = row["reference"], meta.get("reference")
    if ref and other_ref:
        if ref == other_ref:
            return 0
        if _is_bank_reference(ref) and _is_bank_reference(other_ref):
            return None

    # Only names read from a screenshot are comparable. A typed "lunch" says nothing about the payee.
    other_key = meta.get("merchant_key") if expense.source_type == SourceType.IMAGE.value else None
    if not other_key or not row["merchant_key"]:
        return 2
    return 1 if similar_merchants(row["merchant_key"], other_key) else None


async def _mark_duplicates(db: AsyncSession, user_id: uuid.UUID, rows: list[dict]) -> None:
    """Skip rows already recorded. Each existing expense accounts for at most one row."""
    candidates = [r for r in rows if not r["skip_reason"]]
    if not candidates:
        return
    result = await db.execute(
        select(Expense).where(
            Expense.user_id == user_id,
            Expense.expense_date.in_({date.fromisoformat(r["expense_date"]) for r in candidates}),
        )
    )
    existing = list(result.scalars().all())
    used: set[uuid.UUID] = set()
    for rank in (0, 1, 2):
        for row in candidates:
            if row["skip_reason"]:
                continue
            for expense in existing:
                if expense.id not in used and _match_rank(row, expense) == rank:
                    used.add(expense.id)
                    row["skip_reason"] = "duplicate"
                    break


async def _save_row(db: AsyncSession, user_id: uuid.UUID, import_id: uuid.UUID, row: dict) -> None:
    """Create the expense for a row, categorising it only when we have good reason to."""
    learned = await crud.get_learned_category_id(db, user_id, row["merchant_key"])
    category_id = None
    if row["counterparty"] == "person":
        # The same person gets paid for different things, so always ask.
        row["suggested_category_id"] = str(learned) if learned else None
    elif learned:
        category_id = learned
    elif row["certain_category_id"]:
        category = await db.get(Category, uuid.UUID(row["certain_category_id"]))
        category_id = category.id if category else None

    expense = await crud.create_expense(
        db,
        user_id=user_id,
        amount=Decimal(row["amount"]),
        currency=row["currency"],
        description=row["merchant"],
        category_id=category_id,
        source_type=SourceType.IMAGE,
        expense_date=date.fromisoformat(row["expense_date"]),
        payment_method=row["payment_method"],
        metadata={
            "merchant": row["merchant"],
            "merchant_key": row["merchant_key"],
            "reference": row["reference"],
            "import_id": str(import_id),
        },
    )
    row["status"] = "saved"
    row["skip_reason"] = None
    row["expense_id"] = str(expense.id)


async def get_import(
    db: AsyncSession, user_id: uuid.UUID, import_id: uuid.UUID, *, lock: bool = False
) -> Import | None:
    query = select(Import).where(Import.id == import_id, Import.user_id == user_id)
    if lock:  # serialise double taps on the same card
        query = query.with_for_update()
    return (await db.execute(query)).scalar_one_or_none()


async def get_import_by_upload(db: AsyncSession, user_id: uuid.UUID, upload_id: str) -> Import | None:
    result = await db.execute(
        select(Import).where(Import.user_id == user_id, Import.upload_id == upload_id)
    )
    return result.scalar_one_or_none()


async def get_open_imports(
    db: AsyncSession,
    user_id: uuid.UUID,
    source: str | None = None,
    within: timedelta = _OPEN_FOR,
) -> list[Import]:
    """Cards not yet dismissed, oldest first."""
    query = select(Import).where(
        Import.user_id == user_id,
        Import.dismissed_at.is_(None),
        Import.created_at >= datetime.now(UTC) - within,
    )
    if source:
        query = query.where(Import.source == source)
    result = await db.execute(query.order_by(Import.created_at.desc()).limit(10))
    return list(reversed(result.scalars().all()))


async def import_transactions(
    db: AsyncSession,
    user_id: uuid.UUID,
    transactions: list,
    today: date,
    upload_id: str | None = None,
) -> Import:
    """Save the spend rows and record every row (saved or skipped) on a new card."""
    categories = {c.name.lower(): c for c in await crud.get_user_categories(db, user_id)}
    record = Import(user_id=user_id, upload_id=upload_id, source="image", rows=[])
    db.add(record)
    try:
        await db.flush()  # claims upload_id before any expense is written
    except IntegrityError:
        await db.rollback()
        existing = await get_import_by_upload(db, user_id, upload_id)
        if existing is None:
            raise
        return existing

    rows = []
    for index, txn in enumerate(transactions[:_MAX_ROWS]):
        amount = _clean_amount(txn.amount)
        merchant = (txn.merchant or "").strip()[:100] or None
        currency = txn.currency.strip().upper()
        category = categories.get((txn.category or "").lower())
        certain = txn.category_certain and category and category.name.lower() != "other"
        rows.append(
            {
                "row_id": index,
                "status": "skipped",
                "skip_reason": _skip_reason(txn, amount),
                "amount": str(amount) if amount else None,
                "currency": currency if len(currency) == 3 else "INR",
                "expense_date": resolve_date(txn.transaction_date, txn.year_shown, today).isoformat(),
                "merchant": merchant,
                "merchant_key": merchant_key(merchant),
                "counterparty": txn.counterparty,
                "reference": "".join((txn.reference or "").split())[:64] or None,
                "payment_method": txn.payment_method,
                "certain_category_id": str(category.id) if certain else None,
                "suggested_category_id": None,
                "expense_id": None,
            }
        )

    await _mark_duplicates(db, user_id, rows)
    for row in rows:
        if not row["skip_reason"]:
            await _save_row(db, user_id, record.id, row)
    record.rows = rows
    await db.flush()
    return record


async def create_chat_card(db: AsyncSession, user_id: uuid.UUID, expense: Expense) -> Import:
    """A one-row card for a typed or spoken expense whose category is unknown."""
    meta = expense.metadata_ or {}
    record = Import(
        user_id=user_id,
        source="chat",
        rows=[
            {
                "row_id": 0,
                "status": "saved",
                "skip_reason": None,
                "amount": str(expense.amount),
                "currency": expense.currency,
                "expense_date": expense.expense_date.isoformat(),
                "merchant": expense.description,
                "merchant_key": meta.get("merchant_key"),
                "counterparty": "unknown",
                "suggested_category_id": None,
                "expense_id": str(expense.id),
            }
        ],
    )
    db.add(record)
    await db.flush()
    return record


async def add_skipped_row(db: AsyncSession, record: Import, row_id: int) -> bool:
    """'Add anyway'. Returns False if the row can't be added."""
    rows = [dict(r) for r in record.rows]
    row = next((r for r in rows if r["row_id"] == row_id), None)
    if row is None or row["status"] != "skipped" or not row["amount"]:
        return False
    await _save_row(db, record.user_id, record.id, row)
    record.rows = rows
    await db.flush()
    return True


async def _expenses_by_id(db: AsyncSession, user_id: uuid.UUID, rows: list[dict]) -> dict:
    ids = [uuid.UUID(r["expense_id"]) for r in rows if r.get("expense_id")]
    if not ids:
        return {}
    result = await db.execute(
        select(Expense)
        .options(selectinload(Expense.category))
        .where(Expense.id.in_(ids), Expense.user_id == user_id)
        .execution_options(populate_existing=True)
    )
    return {str(e.id): e for e in result.scalars().all()}


async def assign_category(
    db: AsyncSession, record: Import, row_id: int, category: Category
) -> bool:
    """Categorise a row, and any uncategorised rows from the same merchant on this card."""
    target = next((r for r in record.rows if r["row_id"] == row_id), None)
    if target is None:
        return False
    expenses = await _expenses_by_id(db, record.user_id, record.rows)
    if target.get("expense_id") not in expenses:
        return False

    crud.set_expense_category(expenses[target["expense_id"]], category.id)
    if target["counterparty"] != "person" and target["merchant_key"]:
        for row in record.rows:
            expense = expenses.get(row.get("expense_id"))
            if expense and row["merchant_key"] == target["merchant_key"] and not expense.category_id:
                crud.set_expense_category(expense, category.id)
    await db.flush()

    if record.source == "chat":
        record.dismissed_at = datetime.now(UTC)
        await db.flush()
    return True


async def build_response(db: AsyncSession, record: Import) -> ImportResponse:
    """Hydrate a card with the current state of its expenses."""
    expenses = await _expenses_by_id(db, record.user_id, record.rows)
    rows = []
    for row in record.rows:
        expense = expenses.get(row.get("expense_id"))
        status = row["status"]
        if status == "saved" and expense is None:
            status = "removed"
        rows.append(
            ImportRowResponse(
                row_id=row["row_id"],
                status=status,
                skip_reason=row["skip_reason"],
                amount=expense.amount if expense else row["amount"],
                currency=expense.currency if expense else row["currency"],
                expense_date=expense.expense_date if expense else row["expense_date"],
                merchant=row["merchant"],
                category=expense.category if expense else None,
                needs_category=bool(expense and expense.category_id is None),
                suggested_category_id=row["suggested_category_id"],
                expense_id=expense.id if expense else None,
            )
        )
    return ImportResponse(id=record.id, created_at=record.created_at, rows=rows)


def summarize(card: ImportResponse) -> str:
    saved = [r for r in card.rows if r.status == "saved"]
    skipped = sum(1 for r in card.rows if r.status == "skipped")
    unsure = sum(1 for r in saved if r.needs_category)
    if not saved:
        return f"Nothing new to add. {skipped} skipped — see below."

    totals: dict[str, Decimal] = {}
    for row in saved:
        totals[row.currency] = totals.get(row.currency, Decimal("0")) + row.amount
    total = " + ".join(format_amount(value, code) for code, value in totals.items())
    parts = [f"Added {len(saved)} expense{'s' if len(saved) != 1 else ''} totalling {total}."]
    if unsure:
        parts.append(f"{unsure} need{'s' if unsure == 1 else ''} a category.")
    if skipped:
        parts.append(f"{skipped} skipped.")
    return " ".join(parts)
