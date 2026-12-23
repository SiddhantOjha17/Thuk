"""Chat endpoints — text, voice, image input to the agent."""

import asyncio
import uuid
from datetime import date, timedelta

from fastapi import APIRouter, Depends, File, Form, HTTPException, UploadFile, status
from sqlalchemy.ext.asyncio import AsyncSession

from app.agents import process_message
from app.agents.budget_agent import BudgetAgent
from app.auth.dependencies import get_current_user
from app.database import crud
from app.database.base import get_db
from app.database.models import User
from app.database.schemas import ChatMessageRequest, ChatResponse
from app.processors.image_processor import ImageProcessor
from app.processors.voice_processor import VoiceProcessor
from app.services import importer
from app.utils.logging import get_logger

router = APIRouter()
logger = get_logger(__name__)

_MAX_FILE_BYTES = 25 * 1024 * 1024  # 25 MB
_EXTRACT_TIMEOUT_SECS = 90


async def _agent_reply(text: str, user: User, db: AsyncSession, source_type: str) -> ChatResponse:
    user_id = user.id  # a rollback inside the agent would expire `user`
    response, import_id = await process_message(text, user, db, source_type=source_type)
    card = None
    if import_id:
        record = await importer.get_import(db, user_id, import_id)
        if record:
            card = await importer.build_response(db, record)
    await db.commit()  # the app acts on the card as soon as it gets it
    return ChatResponse(response=response, import_result=card)


@router.post("/message", response_model=ChatResponse)
async def chat_message(
    body: ChatMessageRequest,
    user: User = Depends(get_current_user),
    db: AsyncSession = Depends(get_db),
):
    """Process a plain text message through the agent."""
    return await _agent_reply(body.text, user, db, "text")


@router.post("/voice", response_model=ChatResponse)
async def chat_voice(
    file: UploadFile = File(...),
    user: User = Depends(get_current_user),
    db: AsyncSession = Depends(get_db),
):
    """Transcribe an audio file and process through the agent."""
    if file.content_type and not file.content_type.startswith("audio/"):
        raise HTTPException(
            status_code=status.HTTP_415_UNSUPPORTED_MEDIA_TYPE,
            detail="File must be an audio type",
        )

    audio_data = await file.read()
    if len(audio_data) > _MAX_FILE_BYTES:
        raise HTTPException(
            status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
            detail="Audio file too large (max 25 MB)",
        )

    processor = VoiceProcessor(user)
    transcript = await processor.transcribe(audio_data)

    if not transcript:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Could not transcribe audio. Please try again.",
        )

    return await _agent_reply(transcript, user, db, "voice")


@router.post("/image", response_model=ChatResponse)
async def chat_image(
    file: UploadFile = File(...),
    upload_id: str | None = Form(None, max_length=64),
    local_date: date | None = Form(None),
    user: User = Depends(get_current_user),
    db: AsyncSession = Depends(get_db),
):
    """Import every transaction in a screenshot or receipt.

    `upload_id` makes retries safe: the same id returns the same result without saving twice.
    """
    if file.content_type and not file.content_type.startswith("image/"):
        raise HTTPException(
            status_code=status.HTTP_415_UNSUPPORTED_MEDIA_TYPE,
            detail="File must be an image type",
        )

    image_data = await file.read()
    if len(image_data) > _MAX_FILE_BYTES:
        raise HTTPException(
            status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
            detail="Image too large (max 25 MB)",
        )

    user_id: uuid.UUID = user.id
    upload_id = upload_id or None
    record = await importer.get_import_by_upload(db, user_id, upload_id) if upload_id else None

    if record is None:
        # The phone's date, so "Today" is right across time zones; ignore implausible values.
        today = date.today()
        if local_date and abs(local_date - today) <= timedelta(days=2):
            today = local_date

        categories = [c.name for c in await crud.get_user_categories(db, user_id)]
        try:
            transactions = await asyncio.wait_for(
                ImageProcessor(user).extract_transactions(image_data, categories, today),
                timeout=_EXTRACT_TIMEOUT_SECS,
            )
        except TimeoutError:
            transactions = None
        if transactions is None:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail="Couldn't read that image. Please try again.",
            )
        if not transactions:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail="No transactions found in that image.",
            )
        record = await importer.import_transactions(db, user_id, transactions, today, upload_id)

    card = await importer.build_response(db, record)
    response = importer.summarize(card)
    if any(row.status == "saved" for row in card.rows):
        current_user = await crud.get_user_by_id(db, user_id)
        warning = await BudgetAgent().check_budget(db, current_user)
        if warning:
            response += f"\n\n{warning}"
    await db.commit()
    return ChatResponse(response=response, import_result=card)
