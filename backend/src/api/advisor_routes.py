"""
Advisor API routes (AI health advisor v2, local Ollama models only).

- POST /api/advisor/chat/stream   Server-Sent Events: status, tool_call, tool_result, token, done | error
- POST /api/advisor/chat          non-streaming answer (also accepts the old {"message", "history"} body)
- GET  /api/advisor/models        installed models, the current and the recommended one
- POST /api/advisor/settings      {"model"}: choose the model (must be installed)

All of them sit behind the auth middleware like every other /api route.
"""
from typing import Any, Dict, List, Literal, Optional

from fastapi import APIRouter, HTTPException
from fastapi.responses import StreamingResponse
from pydantic import BaseModel, ConfigDict, Field

from ..advisor import AdvisorError, chat_events, chat_once, models_payload
from ..advisor.engine import MAX_MESSAGE_CHARS
from ..advisor.models import configured_host, fetch_models, find_model
from ..advisor.ollama import OllamaClient, OllamaError
from ..advisor.sse import SSE_HEADERS, sse_stream
from ..config import config_manager

router = APIRouter()

MAX_REQUEST_MESSAGES = 100
# Long pasted questions are cut by the engine; this only rejects absurd bodies.
MAX_CONTENT_CHARS = 4 * MAX_MESSAGE_CHARS


class ChatMessage(BaseModel):
    role: Literal["user", "assistant"]
    content: str = Field(max_length=MAX_CONTENT_CHARS)


class ChatRequest(BaseModel):
    """`messages` (+ optional `model`); the old body was `message` + `history`."""

    messages: Optional[List[ChatMessage]] = Field(default=None, max_length=MAX_REQUEST_MESSAGES)
    model: Optional[str] = Field(default=None, max_length=200)
    message: Optional[str] = Field(default=None, max_length=MAX_CONTENT_CHARS)
    history: List[Dict[str, Any]] = Field(default_factory=list, max_length=MAX_REQUEST_MESSAGES)

    def conversation(self) -> List[Dict[str, str]]:
        if self.messages:
            turns = [m.model_dump() for m in self.messages]
        else:
            turns = [
                {"role": h.get("role"), "content": h.get("content")}
                for h in self.history
                if h.get("role") in ("user", "assistant") and isinstance(h.get("content"), str)
            ]
            if self.message is not None:
                turns.append({"role": "user", "content": self.message})
        if not turns or turns[-1]["role"] != "user" or not turns[-1]["content"].strip():
            raise HTTPException(status_code=400, detail="Send a question as the last user message.")
        return turns


class AdvisorSettingsRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    model: str = Field(min_length=1, max_length=200)


_ERROR_STATUS = {
    "bad_request": 400,
    "model_not_found": 400,
    "unreachable": 503,
    "no_models": 503,
    "busy": 503,
    "timeout": 504,
}


@router.post("/api/advisor/chat/stream")
async def advisor_chat_stream(body: ChatRequest):
    """Streams the answer as Server-Sent Events (see backend/src/advisor/sse.py)."""
    conversation = body.conversation()
    events = chat_events(conversation, model=body.model)
    return StreamingResponse(
        sse_stream(events), media_type="text/event-stream; charset=utf-8", headers=SSE_HEADERS
    )


@router.post("/api/advisor/chat")
async def advisor_chat(body: ChatRequest):
    """Non-streaming answer: {"response", "thoughts": [{"tool", "input", "output"}], "model"}."""
    conversation = body.conversation()
    try:
        return await chat_once(conversation, model=body.model)
    except AdvisorError as e:
        raise HTTPException(status_code=_ERROR_STATUS.get(e.code, 502), detail=e.message) from None


@router.get("/api/advisor/models")
async def advisor_models():
    return await models_payload()


@router.post("/api/advisor/settings")
async def advisor_settings(body: AdvisorSettingsRequest):
    client = OllamaClient(configured_host())
    try:
        models = await fetch_models(client, use_cache=False)
    except OllamaError:
        raise HTTPException(status_code=503, detail=f"Can't reach Ollama at {client.host}.") from None
    info = find_model(models, body.model.strip())
    if info is None:
        raise HTTPException(status_code=400, detail=f"The model '{body.model}' isn't installed in Ollama.")
    config_manager.update_config(llm_model=info["name"])
    return await models_payload(client, use_cache=True)
