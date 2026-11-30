"""
Server-Sent Events framing for the advisor stream.

Each event is `event: <type>\\ndata: <one line of JSON>\\n\\n`, sent as its own chunk (no
buffering). While the model is loading or thinking, a comment line goes out every HEARTBEAT_S
seconds so proxies (nginx: proxy_read_timeout) and phones keep the connection open.
"""
from __future__ import annotations

import asyncio
import contextlib
import json
import logging
from typing import Any, AsyncIterator, Dict, Tuple

logger = logging.getLogger("Advisor.sse")

HEARTBEAT_S = 15.0

SSE_HEADERS = {
    "Cache-Control": "no-store",
    "X-Accel-Buffering": "no",  # nginx: pass each event through immediately
}

_END = object()


def format_event(kind: str, data: Dict[str, Any]) -> bytes:
    payload = json.dumps(data, ensure_ascii=False, separators=(",", ":"), default=str)
    return f"event: {kind}\ndata: {payload}\n\n".encode("utf-8")


async def sse_stream(
    events: AsyncIterator[Tuple[str, Dict[str, Any]]], heartbeat_s: float = HEARTBEAT_S
) -> AsyncIterator[bytes]:
    """Frames `events` as SSE, adding heartbeats; closes `events` if the client goes away."""
    queue: asyncio.Queue = asyncio.Queue()

    async def pump() -> None:
        try:
            async for kind, data in events:
                await queue.put(format_event(kind, data))
        except Exception as e:
            logger.warning("Advisor stream failed: %s", type(e).__name__)
            await queue.put(format_event("error", {"message": "The advisor failed unexpectedly."}))
        finally:
            await queue.put(_END)

    task = asyncio.create_task(pump())
    try:
        yield b": stream open\n\n"
        while True:
            try:
                item = await asyncio.wait_for(queue.get(), heartbeat_s)
            except asyncio.TimeoutError:
                yield b": keep-alive\n\n"
                continue
            if item is _END:
                break
            yield item
    finally:
        task.cancel()
        with contextlib.suppress(BaseException):
            await task
        aclose = getattr(events, "aclose", None)
        if aclose is not None:
            with contextlib.suppress(BaseException):
                await aclose()
