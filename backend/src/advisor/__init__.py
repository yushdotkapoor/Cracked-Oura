"""
AI health advisor v2: local Ollama models with native tool calling (no LangChain, no cloud).

- engine.py   chat loop (tool rounds, digest fallback), `chat_events` / `chat_once`
- tools.py    the read-only tools the model can call, argument validation, truncation
- sql.py      the read-only SQLite connection behind `run_sql`
- digest.py   precomputed context for models without tool support
- models.py   installed models, the recommended one, GET /api/advisor/models payload
- ollama.py   async HTTP client for Ollama (httpx)
- sse.py      Server-Sent Events framing with heartbeats
- eval.py     scores the installed models on synthetic data (python -m backend.src.advisor.eval)
"""
from .engine import AdvisorError, chat_events, chat_once
from .models import models_payload

__all__ = ["AdvisorError", "chat_events", "chat_once", "models_payload"]
