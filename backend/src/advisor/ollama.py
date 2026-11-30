"""
A small async client for the local Ollama server (plain HTTP via httpx, no SDK).

Only the endpoints the advisor needs: /api/tags, /api/show, /api/chat (streaming NDJSON),
/api/ps and unloading a model. `trust_env=False` so an HTTP(S)_PROXY in the environment can
never route health data off the machine.

Tests replace the network with `httpx.MockTransport` by setting `TRANSPORT`.
"""
from __future__ import annotations

import json
from typing import Any, AsyncIterator, Dict, List, Optional

import httpx

DEFAULT_HOST = "http://127.0.0.1:11434"

# Waiting for the first chunk can take minutes: the model may have to be loaded from disk and,
# on a shared GPU, partly run on the CPU.
READ_TIMEOUT_S = 300.0
CONNECT_TIMEOUT_S = 5.0
LIST_TIMEOUT_S = 10.0

# Overridden in tests with httpx.MockTransport(handler).
TRANSPORT: Optional[httpx.AsyncBaseTransport] = None


class OllamaError(RuntimeError):
    """Ollama answered with an error (or not at all)."""

    code = "failed"


class OllamaUnavailable(OllamaError):
    code = "unreachable"


class ModelNotFound(OllamaError):
    code = "model_not_found"


class ToolsUnsupported(OllamaError):
    code = "tools_unsupported"


def _error_text(response: httpx.Response, body: bytes) -> str:
    try:
        data = json.loads(body.decode("utf-8", "replace"))
        if isinstance(data, dict) and data.get("error"):
            return str(data["error"])
    except ValueError:
        pass
    text = body.decode("utf-8", "replace").strip()
    return text[:300] or f"HTTP {response.status_code}"


def classify_error(message: str, status: Optional[int] = None) -> OllamaError:
    lowered = message.lower()
    if "does not support tools" in lowered:
        return ToolsUnsupported(message)
    if status == 404 or ("model" in lowered and "not found" in lowered):
        return ModelNotFound(message)
    return OllamaError(message)


def normalize_host(host: Optional[str]) -> str:
    host = (host or "").strip().rstrip("/") or DEFAULT_HOST
    if not host.startswith(("http://", "https://")):
        host = "http://" + host
    return host


class OllamaClient:
    def __init__(self, host: Optional[str] = None, transport: Optional[httpx.AsyncBaseTransport] = None):
        self.host = normalize_host(host)
        self._transport = transport if transport is not None else TRANSPORT

    def _client(self, read_timeout: float) -> httpx.AsyncClient:
        timeout = httpx.Timeout(CONNECT_TIMEOUT_S, read=read_timeout, write=30.0, pool=CONNECT_TIMEOUT_S)
        return httpx.AsyncClient(
            base_url=self.host, timeout=timeout, transport=self._transport, trust_env=False
        )

    async def _json(self, method: str, path: str, payload: Optional[dict] = None,
                    timeout: float = LIST_TIMEOUT_S) -> Dict[str, Any]:
        try:
            async with self._client(timeout) as client:
                response = await client.request(method, path, json=payload)
        except httpx.TimeoutException as e:
            raise OllamaUnavailable(f"Ollama at {self.host} did not respond in time.") from e
        except httpx.HTTPError as e:
            raise OllamaUnavailable(f"Can't reach Ollama at {self.host}. Is it running?") from e
        if response.status_code != 200:
            raise classify_error(_error_text(response, response.content), response.status_code)
        try:
            data = response.json()
        except ValueError as e:
            raise OllamaError("Ollama sent an invalid response.") from e
        return data if isinstance(data, dict) else {}

    async def list_models(self) -> List[Dict[str, Any]]:
        data = await self._json("GET", "/api/tags")
        models = data.get("models")
        return [m for m in models if isinstance(m, dict)] if isinstance(models, list) else []

    async def show(self, model: str) -> Dict[str, Any]:
        return await self._json("POST", "/api/show", {"model": model})

    async def running(self) -> List[Dict[str, Any]]:
        data = await self._json("GET", "/api/ps")
        models = data.get("models")
        return [m for m in models if isinstance(m, dict)] if isinstance(models, list) else []

    async def unload(self, model: str) -> None:
        """Frees the model's memory right away (keep_alive 0)."""
        await self._json("POST", "/api/generate", {"model": model, "keep_alive": 0}, timeout=60.0)

    async def chat_stream(self, payload: Dict[str, Any]) -> AsyncIterator[Dict[str, Any]]:
        """POST /api/chat with stream=true; yields each NDJSON chunk as a dict."""
        body = dict(payload, stream=True)
        try:
            async with self._client(READ_TIMEOUT_S) as client:
                async with client.stream("POST", "/api/chat", json=body) as response:
                    if response.status_code != 200:
                        raw = await response.aread()
                        raise classify_error(_error_text(response, raw), response.status_code)
                    async for line in response.aiter_lines():
                        line = line.strip()
                        if not line:
                            continue
                        try:
                            chunk = json.loads(line)
                        except ValueError:
                            continue
                        if not isinstance(chunk, dict):
                            continue
                        if chunk.get("error"):
                            raise classify_error(str(chunk["error"]))
                        yield chunk
                        if chunk.get("done"):
                            return
        except httpx.TimeoutException as e:
            raise OllamaError("The model took too long to respond.") from e
        except httpx.HTTPError as e:
            raise OllamaUnavailable(f"Can't reach Ollama at {self.host}. Is it running?") from e
