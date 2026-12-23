"""Expense Agent - handles adding, updating, and deleting expenses."""

import uuid
from datetime import date
from decimal import Decimal

from langchain_core.messages import AIMessage, HumanMessage, SystemMessage
from pydantic import BaseModel, Field
from sqlalchemy.ext.asyncio import AsyncSession

from app.database import crud
from app.database.models import SourceType
from app.llm.factory import ModelTask, get_llm
from app.memory.redis_store import store
from app.processors.text_parser import ParsedMessage
from app.services import importer
from app.utils.currency import format_amount
from app.utils.logging import get_logger
from app.utils.merchant import merchant_key

logger = get_logger(__name__)

_VALID_PAYMENT_METHODS = ("cash", "card", "upi", "bank_transfer", "other")


class CategoryDetectionResult(BaseModel):
    """Structured output for category detection."""
    category_name: str | None = Field(
        None,
        description="The best matching category name from the allowed list, or None if it should be 'Other'."
    )
    short_description: str | None = Field(
        None,
        description="A very short and clean description of the transaction (e.g. 'football turf', 'netflix', 'groceries'). This is optional."
    )


class ExpenseAgent:
    """Agent for managing expenses."""

    async def _detect_category_with_llm(
        self,
        description: str,
        available_categories: list[str],
        history: list[dict] | None = None,
    ) -> tuple[str | None, str | None]:
        """Use LLM to detect the best category for an expense description.

        Args:
            description: The expense description (e.g., "sandwich", "uber to office")
            available_categories: List of available category names
            history: Conversation history for context

        Returns:
            Tuple of (category_name, short_description)
        """
        if not description or not available_categories:
            return None, None

        try:
            llm = get_llm(ModelTask.FAST).with_structured_output(CategoryDetectionResult)

            categories_str = ", ".join(available_categories)
            system_prompt = f"""Categorize this expense into one of these exact categories: {categories_str}

Rules:
- If the expense clearly fits a category, return that category name exactly as listed.
- If unsure or it could fit multiple, return null/None for the category.
- Also extract a concise `short_description` (1-3 words) directly describing the transaction (e.g., 'football turf', 'uber ride').
- Use the conversation history for context if the description is ambiguous.
- Your output should be purely categorical and descriptive.
"""

            messages = [SystemMessage(content=system_prompt)]

            if history:
                for msg in history:
                    if msg["role"] == "user":
                        messages.append(HumanMessage(content=msg["content"]))
                    else:
                        messages.append(AIMessage(content=msg["content"]))

            messages.append(HumanMessage(content=f"Expense description: {description}"))

            result: CategoryDetectionResult = await llm.ainvoke(messages)
            detected = result.category_name
            short_desc = result.short_description

            if not detected:
                return None, short_desc

            for cat in available_categories:
                if cat.lower() == detected.lower():
                    return cat, short_desc

            return None, short_desc

        except Exception as e:
            logger.error("LLM category detection failed", error=str(e))
            return None, None

    async def add_expense(
        self,
        db: AsyncSession,
        user,
        parsed: ParsedMessage,
        source_type: str = "text",
        history: list[dict] | None = None,
    ) -> tuple[str, uuid.UUID | None]:
        """Add a new expense.

        Args:
            db: Database session
            user: User model instance
            parsed: Parsed message with extracted entities
            source_type: Source of the expense (text/image/voice)
            history: Conversation history context

        Returns:
            Response message, and the id of a category card if one is needed
        """
        if parsed.amount is None:
            return "I couldn't detect an amount. Please try again with a clear amount like '500' or '$20'.", None

        payment_method = parsed.payment_method if parsed.payment_method in _VALID_PAYMENT_METHODS else None
        tags = parsed.tags or []

        user_categories = await crud.get_user_categories(db, user.id)
        category_names = [c.name for c in user_categories]

        # LLM detects category and extracts a clean short description
        short_desc = parsed.description
        detected = None
        if parsed.description:
            detected, extracted_desc = await self._detect_category_with_llm(
                parsed.description, category_names, history
            )
            if extracted_desc:
                short_desc = extracted_desc

        # What the user chose for this merchant before beats the model's guess
        learned_id = await crud.get_learned_category_id(db, user.id, merchant_key(short_desc))
        category = next((c for c in user_categories if c.id == learned_id), None)
        if category is None and detected and detected.lower() != "other":
            category = await crud.get_category_by_name(db, user.id, detected)

        expense = await crud.create_expense(
            db=db,
            user_id=user.id,
            amount=parsed.amount,
            currency=parsed.currency,
            description=short_desc, # Use the optionally refined short description
            category_id=category.id if category else None,
            source_type=SourceType(source_type),
            expense_date=parsed.expense_date or date.today(),
            payment_method=payment_method,
            tags=tags,
        )

        # Format response
        amount_str = format_amount(parsed.amount, parsed.currency)
        category_str = f" ({category.name})" if category else ""
        date_str = ""
        if parsed.expense_date and parsed.expense_date != date.today():
            date_str = f" on {parsed.expense_date.strftime('%b %d')}"

        response = f"Added expense: {amount_str}{category_str}{date_str}"
        if category:
            return response, None
        card = await importer.create_chat_card(db, user.id, expense)
        return f"{response}. What was it for? Pick below or reply with a category name.", card.id

    async def delete_last(self, db: AsyncSession, user) -> str:
        """Delete the most recent expense with confirmation.

        Args:
            db: Database session
            user: User model instance

        Returns:
            Response message
        """
        # Check if already confirmed
        is_pending = await store.get_flag(str(user.id), "pending_delete")

        if not is_pending:
            # First step: get the latest expense and ask for confirmation
            expenses = await crud.get_user_expenses(db, user.id, limit=1)
            if not expenses:
                return "No expenses found to delete."

            expense = expenses[0]
            amount_str = format_amount(expense.amount, expense.currency)
            desc_str = f" for '{expense.description}'" if expense.description else ""

            # Set flag for 60 seconds
            await store.set_flag(str(user.id), "pending_delete", True, ttl=60)

            return f"Are you sure you want to delete the expense of {amount_str}{desc_str}? Reply 'yes' to confirm."

        # Second step: actually delete
        await store.delete_flag(str(user.id), "pending_delete")
        expense = await crud.delete_last_expense(db, user.id)

        if expense:
            amount_str = format_amount(expense.amount, expense.currency)
            return f"Deleted last expense: {amount_str}"
        else:
            return "No expenses found to delete."

    async def edit_last(
        self,
        db: AsyncSession,
        user,
        instructions: str,
    ) -> str:
        """Edit the most recent expense using natural language instructions.

        Args:
            db: Database session
            user: User model instance
            instructions: Natural language instructions (e.g., 'shift it to groceries')

        Returns:
            Response message
        """
        expenses = await crud.get_user_expenses(db, user.id, limit=1)
        if not expenses:
            return "No expenses found to edit."

        expense = expenses[0]

        class ExpensePatch(BaseModel):
            new_amount: float | None = Field(None, description="The updated numeric amount, if the user requested to change the amount.")
            new_description: str | None = Field(None, description="The updated description, if the user requested to change what it was for.")
            new_category_name: str | None = Field(None, description="The distinct new category name, if the user requested to shift/re-categorize it.")
            new_payment_method: str | None = Field(None, description="One of 'cash', 'card', 'upi', 'bank_transfer', 'other', only if the user asked to change how it was paid.")
            new_tags: list[str] | None = Field(None, description="The full replacement tag list (lowercase, hyphenated), only if the user asked to add/change/remove tags.")

        # Smart model for precise instruction parsing
        llm = get_llm(ModelTask.SMART).with_structured_output(ExpensePatch)

        user_categories = await crud.get_user_categories(db, user.id)
        cat_str = ", ".join([c.name for c in user_categories])
        curr_cat = expense.category.name if expense.category else 'Others'

        prompt = f"""Apply this exact user instruction: '{instructions}' to the user's most recent expense object.

Current Amount: {expense.amount}
Current Description: {expense.description}
Current Category: {curr_cat}
Current Payment Method: {expense.payment_method or "not set"}
Current Tags: {", ".join(expense.tags) if expense.tags else "none"}

Available Existing Categories: {cat_str}

RULES:
1. Return ONLY the fields that should mathematically or categorically change.
2. If changing the category, match carefully against the available lists. If it is entirely new, return the newly capitalized spelled category.
3. If an instruction says "shift this 278 expense to food", it means changing the category, NOT the amount or description.
4. For tags: return the FULL new tag list, not just additions — e.g. adding "work" to existing tags ["goa-trip"] means returning ["goa-trip", "work"].
"""
        try:
            patch: ExpensePatch = await llm.ainvoke([HumanMessage(content=prompt)])
        except Exception as e:
            logger.error("LLM edit instruction parsing failed", error=str(e))
            return "I couldn't process that edit instruction. Try being more specific, e.g. 'change the amount to 500'."

        # Update fields dynamically
        changes = []
        if patch.new_amount is not None:
            expense.amount = Decimal(str(patch.new_amount))
            changes.append(f"amount to {patch.new_amount}")

        if patch.new_description is not None:
            expense.description = patch.new_description
            changes.append(f"description to '{patch.new_description}'")

        if patch.new_category_name is not None and patch.new_category_name.lower() != curr_cat.lower():
            if patch.new_category_name.lower() == "others":
                crud.set_expense_category(expense, None)
                changes.append("category to Others")
            else:
                cat = await crud.get_category_by_name(db, user.id, patch.new_category_name)
                if not cat:
                    cat = await crud.create_category(db, user.id, patch.new_category_name)
                crud.set_expense_category(expense, cat.id)
                changes.append(f"category to {cat.name}")

        if patch.new_payment_method is not None:
            method = patch.new_payment_method.lower()
            if method in _VALID_PAYMENT_METHODS:
                expense.payment_method = method
                changes.append(f"payment method to {method}")

        if patch.new_tags is not None:
            expense.tags = [t.strip().lower() for t in patch.new_tags if t.strip()]
            changes.append(f"tags to {', '.join(expense.tags) if expense.tags else 'none'}")

        if not changes:
            return "No specific modifications were understood from your message. Try being more direct (e.g. 'Make it 500 dollars')."

        await db.flush()

        # Format final
        amount_str = format_amount(expense.amount, expense.currency)
        return f"Updated expense: {amount_str}. (Changed {', '.join(changes)})"
