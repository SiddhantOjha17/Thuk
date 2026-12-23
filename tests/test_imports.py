"""Screenshot import and category cards. The vision and LLM calls are stubbed."""

from datetime import date, timedelta
from decimal import Decimal

import pytest

from app.agents.expense_agent import ExpenseAgent
from app.agents.supervisor import SupervisorAgent
from app.config import get_settings
from app.database import crud
from app.memory.redis_store import store
from app.processors.image_processor import ImageProcessor, Transaction
from app.processors.text_parser import Intent, ParsedMessage
from app.services.importer import resolve_date
from app.utils.currency import format_amount
from app.utils.merchant import merchant_key

TODAY = date.today()


def txn(amount=100, merchant="Swiggy", **kw):
    kw.setdefault("transaction_date", TODAY.isoformat())
    kw.setdefault("year_shown", True)
    kw.setdefault("counterparty", "merchant")
    return Transaction(amount=amount, merchant=merchant, **kw)


@pytest.fixture
def screenshot(monkeypatch):
    """Set what the next screenshot "contains"."""
    seen = {"rows": [], "calls": 0}

    async def fake(self, image_data, categories, today):
        seen["calls"] += 1
        return seen["rows"]

    monkeypatch.setattr(ImageProcessor, "extract_transactions", fake)
    return seen


async def _auth(client, email="imports@example.com"):
    resp = await client.post(
        "/auth/register", json={"name": "Test", "email": email, "password": "password123"}
    )
    return {"Authorization": f"Bearer {resp.json()['access_token']}"}


async def _upload(client, headers, **data):
    return await client.post(
        "/api/chat/image",
        headers=headers,
        files={"file": ("s.png", b"\x89PNG fake", "image/png")},
        data=data,
    )


async def _rows(client, headers, **data):
    resp = await _upload(client, headers, **data)
    assert resp.status_code == 200, resp.text
    return resp.json()["import_result"]["rows"]


async def _category(client, headers, name):
    cats = (await client.get("/api/categories", headers=headers)).json()
    return next(c["id"] for c in cats if c["name"] == name)


async def _expenses(client, headers):
    return (await client.get("/api/expenses?limit=200", headers=headers)).json()


async def _assign(client, headers, card_id, row_id, name):
    category_id = await _category(client, headers, name)
    return await client.post(
        f"/api/imports/{card_id}/rows/{row_id}/category",
        headers=headers,
        json={"category_id": category_id},
    )


def test_merchant_key_normalises_bank_and_app_names():
    assert merchant_key("UPI-SWIGGY LIMITED-swiggy@axl-412345678901") == "swiggy"
    assert merchant_key("Paid to Swiggy") == "swiggy"
    assert merchant_key("  ") is None


def test_resolve_date_never_returns_the_future():
    today = date(2027, 1, 3)
    assert resolve_date("2027-12-28", False, today) == date(2026, 12, 28)
    assert resolve_date("2025-01-02", False, today) == date(2027, 1, 2)
    assert resolve_date("2027-02-01", True, today) == today
    assert resolve_date("2025-06-01", True, today) == date(2025, 6, 1)
    assert resolve_date("nonsense", True, today) == today


async def test_saves_every_row_and_flags_the_unsure_ones(client, screenshot):
    headers = await _auth(client)
    screenshot["rows"] = [
        txn(250, "Swiggy", category="Food", category_certain=True),
        txn(90.5, "Uber", category="Transport", category_certain=True),
        txn(40, "Ramu Stores", category="Food", category_certain=False),
        txn(75, "XYZ", category="Other", category_certain=True),
    ]
    rows = await _rows(client, headers)
    assert [r["status"] for r in rows] == ["saved"] * 4
    assert [r["needs_category"] for r in rows] == [False, False, True, True]
    saved = await _expenses(client, headers)
    assert sorted(e["amount"] for e in saved) == [40, 75, 90.5, 250]
    assert {e["source_type"] for e in saved} == {"image"}


async def test_non_spend_rows_are_listed_but_not_saved(client, screenshot):
    headers = await _auth(client)
    screenshot["rows"] = [
        txn(1, direction="credit"),
        txn(2, status="failed"),
        txn(3, status="pending"),
        txn(4, own_transfer=True),
        txn(None),
    ]
    rows = await _rows(client, headers)
    assert [r["skip_reason"] for r in rows] == [
        "received", "failed", "pending", "own_transfer", "unreadable",
    ]
    assert await _expenses(client, headers) == []


async def test_identical_rows_are_kept_but_a_second_upload_adds_nothing(client, screenshot):
    headers = await _auth(client)
    screenshot["rows"] = [txn(20, "Chai Point"), txn(20, "Chai Point")]
    assert [r["status"] for r in await _rows(client, headers)] == ["saved", "saved"]
    again = await _rows(client, headers)
    assert [r["skip_reason"] for r in again] == ["duplicate", "duplicate"]

    # One more identical payment than last time: only the extra one is new.
    screenshot["rows"] = [txn(20, "Chai Point")] * 3
    third = await _rows(client, headers)
    assert [r["status"] for r in third] == ["skipped", "skipped", "saved"]
    assert len(await _expenses(client, headers)) == 3


async def test_duplicate_rules(client, screenshot):
    headers = await _auth(client)
    # Typed by hand and split two ways: the bank shows the full 600.
    await client.post(
        "/api/expenses",
        headers=headers,
        json={"amount": 600, "description": "dinner", "split_count": 2},
    )
    screenshot["rows"] = [txn(600, "Barbeque Nation")]
    assert (await _rows(client, headers))[0]["skip_reason"] == "duplicate"

    # Same amount and day at another merchant is a different payment.
    screenshot["rows"] = [txn(50, "Metro")]
    await _rows(client, headers)
    screenshot["rows"] = [txn(50, "Bakery")]
    assert (await _rows(client, headers))[0]["status"] == "saved"

    # Different 12-digit UPI references are different payments, even at one merchant.
    screenshot["rows"] = [txn(30, "Cafe", reference="111111111111")]
    await _rows(client, headers)
    screenshot["rows"] = [txn(30, "Cafe", reference="222222222222")]
    assert (await _rows(client, headers))[0]["status"] == "saved"

    # Yesterday's payment isn't today's.
    screenshot["rows"] = [txn(50, "Metro", transaction_date=(TODAY - timedelta(1)).isoformat())]
    assert (await _rows(client, headers))[0]["status"] == "saved"


async def test_one_tap_covers_a_merchant_and_is_remembered(client, screenshot):
    headers = await _auth(client)
    screenshot["rows"] = [txn(10, "Ramu Stores"), txn(11, "Ramu Stores"), txn(12, "Other Shop")]
    resp = await _upload(client, headers)
    card = resp.json()["import_result"]

    updated = (await _assign(client, headers, card["id"], 0, "Food")).json()
    assert [r["needs_category"] for r in updated["rows"]] == [False, False, True]

    screenshot["rows"] = [txn(13, "Ramu Stores")]
    row = (await _rows(client, headers))[0]
    assert row["category"]["name"] == "Food"

    # Correcting an expense corrects the memory, even an older one.
    oldest = next(e for e in await _expenses(client, headers) if e["amount"] == 10)
    await client.put(
        f"/api/expenses/{oldest['id']}",
        headers=headers,
        json={"category_id": await _category(client, headers, "Shopping")},
    )
    screenshot["rows"] = [txn(14, "Ramu Stores")]
    assert (await _rows(client, headers))[0]["category"]["name"] == "Shopping"


async def test_payments_to_people_always_ask(client, screenshot):
    headers = await _auth(client)
    screenshot["rows"] = [txn(100, "Rahul", counterparty="person"), txn(101, "Rahul", counterparty="person")]
    card = (await _upload(client, headers)).json()["import_result"]
    updated = (await _assign(client, headers, card["id"], 0, "Food")).json()
    assert [r["needs_category"] for r in updated["rows"]] == [False, True]

    screenshot["rows"] = [
        txn(102, "Rahul", counterparty="person", category="Food", category_certain=True)
    ]
    row = (await _rows(client, headers))[0]
    assert row["needs_category"] is True
    assert row["suggested_category_id"] == await _category(client, headers, "Food")


async def test_add_anyway_remove_and_dismiss(client, screenshot):
    headers = await _auth(client)
    screenshot["rows"] = [txn(500, "Refund Co", direction="credit")]
    card = (await _upload(client, headers)).json()["import_result"]
    url = f"/api/imports/{card['id']}/rows/0/add"

    added = (await client.post(url, headers=headers)).json()["rows"][0]
    assert added["status"] == "saved"
    assert (await client.post(url, headers=headers)).status_code == 409

    await client.delete(f"/api/expenses/{added['expense_id']}", headers=headers)
    open_cards = (await client.get("/api/imports", headers=headers)).json()
    assert open_cards[0]["rows"][0]["status"] == "removed"

    await client.post(f"/api/imports/{card['id']}/dismiss", headers=headers)
    assert (await client.get("/api/imports", headers=headers)).json() == []


async def test_retry_with_same_upload_id_does_not_resave(client, screenshot):
    headers = await _auth(client)
    screenshot["rows"] = [txn(99)]
    first = await _upload(client, headers, upload_id="abc")
    second = await _upload(client, headers, upload_id="abc")
    assert first.json()["import_result"]["id"] == second.json()["import_result"]["id"]
    assert screenshot["calls"] == 1
    assert len(await _expenses(client, headers)) == 1


async def test_cards_are_private(client, screenshot):
    mine = await _auth(client)
    theirs = await _auth(client, "other@example.com")
    screenshot["rows"] = [txn(99)]
    card = (await _upload(client, mine)).json()["import_result"]

    assert (await client.get("/api/imports", headers=theirs)).json() == []
    assert (await _assign(client, theirs, card["id"], 0, "Food")).status_code == 404
    assert (await client.post(f"/api/imports/{card['id']}/dismiss", headers=theirs)).status_code == 404
    # Nor can their category be put on my expense.
    foreign = await _category(client, theirs, "Food")
    resp = await client.post(
        f"/api/imports/{card['id']}/rows/0/category", headers=mine, json={"category_id": foreign}
    )
    assert resp.status_code == 404


async def test_unreadable_image_is_an_error(client, screenshot):
    headers = await _auth(client)
    screenshot["rows"] = []
    assert (await _upload(client, headers)).status_code == 422
    screenshot["rows"] = None
    assert (await _upload(client, headers)).status_code == 422


# ── Typed chat ────────────────────────────────────────────────────────────────


@pytest.fixture
def chat(monkeypatch):
    """Stub Redis, intent classification and category detection."""

    async def no_flag(*args, **kwargs):
        return None

    async def no_history(*args, **kwargs):
        return []

    # Building the agents needs a key to be set (CI has none); nothing calls the model.
    monkeypatch.setattr(get_settings(), "gemini_api_key", "test-key")
    monkeypatch.setattr(store, "get_flag", no_flag)
    monkeypatch.setattr(store, "get_history", no_history)
    monkeypatch.setattr(store, "add_message", no_flag)

    seen = {"detected": None, "classified": []}

    async def detect(self, description, categories, history=None):
        return seen["detected"], description

    monkeypatch.setattr(ExpenseAgent, "_detect_category_with_llm", detect)

    async def route(db, user, message):
        supervisor = SupervisorAgent(user)

        async def classify(text, history=None):
            seen["classified"].append(text)
            amount, _, what = text.partition(" ")
            return ParsedMessage(
                intent=Intent.ADD_EXPENSE, amount=Decimal(amount), description=what, raw_text=text
            )

        supervisor.intent_classifier.classify = classify
        return await supervisor.process(message, db)

    seen["send"] = route
    return seen


async def test_unsure_typed_expense_saves_then_takes_a_category_reply(client, db_session, chat):
    await _auth(client)
    user = await crud.get_user_by_email(db_session, "imports@example.com")
    send = chat["send"]

    reply, card_id = await send(db_session, user, "500 mystery")
    assert reply.startswith("Added expense") and card_id
    assert (await crud.get_user_expenses(db_session, user.id))[0].category_id is None

    # An unrelated next message is a new expense, not a category answer.
    await send(db_session, user, "200 chai")
    assert chat["classified"] == ["500 mystery", "200 chai"]
    names = {c.name for c in await crud.get_user_categories(db_session, user.id)}
    assert "200 chai" not in names

    reply, _ = await send(db_session, user, "food")
    assert reply == "Updated expense: filed under Food."
    filed = [e for e in await crud.get_user_expenses(db_session, user.id) if e.category]
    assert len(filed) == 1

    # The merchant is now known, so no card.
    chai_or_mystery = filed[0].description
    reply, card_id = await send(db_session, user, f"60 {chai_or_mystery}")
    assert card_id is None and "(Food)" in reply


def test_amounts_keep_their_paise():
    assert format_amount(Decimal("1862.50")) == "₹1,862.50"
    assert format_amount(Decimal("150000")) == "₹1,50,000"
