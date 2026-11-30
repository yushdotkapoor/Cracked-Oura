"""
The advisor's chat loop: Ollama's native tool calling over plain HTTP, streamed as events.

    async for kind, data in chat_events([{"role": "user", "content": "How did I sleep?"}]):
        ...  # ("status"|"tool_call"|"tool_result"|"token"|"done"|"error", dict)

Bounded on every axis: at most MAX_TOOL_ROUNDS rounds of tool calls (then one final answer without
tools), MAX_CALLS_PER_ROUND calls per round, one retry after an invalid tool call, tool results
truncated to ~4 KB, a timeout per tool and per answer, and one generation at a time per process
(the GPU is shared). Models without tool support get a precomputed digest instead of tools.
"""
from __future__ import annotations

import asyncio
import json
import logging
import re
import threading
import time
from datetime import date
from typing import Any, AsyncIterator, Dict, List, Optional, Tuple

from . import tools as toolbox
from .digest import build_digest
from .models import configured_host, configured_model, fetch_models, find_model, pick_current
from .ollama import OllamaClient, OllamaError, ToolsUnsupported
from .prompts import FINAL_ANSWER_NUDGE, digest_system_prompt, tool_system_prompt

logger = logging.getLogger("Advisor")

MAX_TOOL_ROUNDS = 6
MAX_CALLS_PER_ROUND = 4
MAX_INVALID_CALLS = 1  # invalid calls answered with an error; one more and tools are switched off
TOOL_TIMEOUT_S = 30.0
ANSWER_TIMEOUT_S = 600.0
GATE_WAIT_S = 300.0
KEEP_ALIVE = "2m"
NUM_CTX = 12288
TEMPERATURE = 0.2
MAX_HISTORY_MESSAGES = 20
MAX_HISTORY_CHARS = 24000
MAX_MESSAGE_CHARS = 8000

Event = Tuple[str, Dict[str, Any]]

# One generation at a time per process: a second chat waits instead of loading a second model.
_GATE = threading.Lock()


class AdvisorError(Exception):
    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code
        self.message = message


def trim_history(messages: List[Dict[str, Any]]) -> List[Dict[str, str]]:
    """user/assistant turns only, newest last, within the message and size limits."""
    cleaned = []
    for m in messages or []:
        if not isinstance(m, dict) or m.get("role") not in ("user", "assistant"):
            continue
        content = m.get("content")
        if not isinstance(content, str) or not content.strip():
            continue
        cleaned.append({"role": m["role"], "content": content[:MAX_MESSAGE_CHARS]})
    cleaned = cleaned[-MAX_HISTORY_MESSAGES:]
    while len(cleaned) > 1 and sum(len(m["content"]) for m in cleaned) > MAX_HISTORY_CHARS:
        cleaned.pop(0)
    while cleaned and cleaned[0]["role"] != "user":
        cleaned.pop(0)
    return cleaned


# --- Tool calls written as text ----------------------------------------------------------

_SUSPICIOUS_START = ("{", "[", "<", "`")


class _ContentGate:
    """
    Streams a round's text straight through, unless it starts like a tool call written as text
    (JSON, <tool_call>, a code fence). Then it is held back until the round ends, so it can be
    executed as a tool call instead of being shown to the user.
    """

    def __init__(self, enabled: bool):
        self.decided = not enabled
        self.holding = False
        self.buffer = ""

    def feed(self, piece: str) -> str:
        if self.decided and not self.holding:
            return piece
        self.buffer += piece
        stripped = self.buffer.lstrip()
        if self.holding or not stripped:
            return ""
        self.decided = True
        if stripped[0] in _SUSPICIOUS_START:
            self.holding = True
            return ""
        out, self.buffer = self.buffer, ""
        return out

    def held(self) -> str:
        out, self.buffer = self.buffer, ""
        return out


def _parse_args(args: Any) -> Any:
    if isinstance(args, str):
        try:
            return json.loads(args)
        except ValueError:
            return args
    return args


def parse_text_tool_calls(text: str) -> List[Dict[str, Any]]:
    """Tool calls a model wrote as text instead of using the tool-call channel, else []."""
    blocks = [m.group(1) for m in re.finditer(r"<tool_call>\s*(.*?)\s*</tool_call>", text, re.S)]
    if not blocks:
        stripped = text.strip()
        fence = re.fullmatch(r"```[a-z_]*\s*(.*?)\s*```", stripped, re.S)
        blocks = [fence.group(1) if fence else stripped]
    calls = []
    for block in blocks:
        try:
            parsed = json.loads(block)
        except ValueError:
            return []
        for item in parsed if isinstance(parsed, list) else [parsed]:
            if not isinstance(item, dict):
                return []
            fn = item.get("function") if isinstance(item.get("function"), dict) else item
            name = fn.get("name") or item.get("tool")
            if name not in toolbox.TOOLS:
                return []
            args = _parse_args(fn.get("arguments", fn.get("parameters", item.get("args", {}))))
            calls.append({"function": {"name": name, "arguments": args}})
    return calls


def _safe_data_range():
    from backend.src.metric_catalog import data_range

    try:
        return data_range()
    except Exception as e:  # e.g. no database yet: the prompt then says there is no data
        logger.info("No data range: %s", type(e).__name__)
        return None


# --- The run ------------------------------------------------------------------------------

class _Run:
    def __init__(self, messages, model, client, keep_alive, think, trace):
        self.history = trim_history(messages)
        self.requested = (model or "").strip() or None
        self.client = client or OllamaClient(configured_host())
        self.keep_alive = keep_alive
        self.think = think
        self.trace = trace
        self.started = time.monotonic()
        self.text = ""
        self.separate_next = False
        self.results: List[toolbox.ToolResult] = []
        self.seen: Dict[str, toolbox.ToolResult] = {}
        self.invalid = 0
        self.mode = "tools"
        self.model: Optional[str] = None
        self.info: Dict[str, Any] = {}
        self.round: Tuple[str, List[Dict[str, Any]]] = ("", [])

    # -- helpers --

    def _check_deadline(self) -> None:
        if time.monotonic() - self.started > ANSWER_TIMEOUT_S:
            raise AdvisorError("timeout", "The answer took too long. Try a shorter question or a smaller model.")

    def _token(self, text: str) -> Event:
        if self.separate_next and self.text.strip() and not self.text.endswith("\n\n"):
            text = ("\n" if self.text.endswith("\n") else "\n\n") + text.lstrip("\n")
        self.separate_next = False
        self.text += text
        return "token", {"text": text}

    def _payload(self, messages: List[Dict[str, Any]], tools: Optional[list]) -> Dict[str, Any]:
        payload: Dict[str, Any] = {
            "model": self.model,
            "messages": messages,
            "keep_alive": self.keep_alive,
            "options": {"temperature": TEMPERATURE, "num_ctx": NUM_CTX},
        }
        if tools:
            payload["tools"] = tools
        if self.info.get("supports_thinking"):
            payload["think"] = bool(self.think)
        return payload

    # -- main --

    async def events(self) -> AsyncIterator[Event]:
        held = False
        try:
            if not self.history or self.history[-1]["role"] != "user":
                raise AdvisorError("bad_request", "Send a question as the last message.")
            if not _GATE.acquire(blocking=False):
                yield "status", {"text": "Waiting for another answer to finish…"}
                while not _GATE.acquire(blocking=False):
                    if time.monotonic() - self.started > GATE_WAIT_S:
                        raise AdvisorError("busy", "The advisor is busy with another answer. Try again soon.")
                    await asyncio.sleep(0.25)
            held = True
            await self._pick_model()
            async for event in self._answer():
                yield event
            if not self.text.strip():
                yield self._token("Sorry, I couldn't come up with an answer. Try rephrasing the question "
                                  "or choosing another model.")
            yield "done", {
                "message": self.text.strip(),
                "model": self.model,
                "mode": self.mode,
                "tool_calls": [
                    {"id": r.id, "name": r.name, "arguments": r.arguments, "ok": r.ok, "summary": r.summary}
                    for r in self.results
                ],
                "duration_ms": int((time.monotonic() - self.started) * 1000),
            }
        except AdvisorError as e:
            yield "error", {"message": e.message, "code": e.code}
        except OllamaError as e:
            yield "error", {"message": str(e), "code": e.code}
        except Exception as e:
            logger.warning("Advisor failed: %s", type(e).__name__)
            yield "error", {"message": "The advisor failed unexpectedly.", "code": "failed"}
        finally:
            if held:
                _GATE.release()

    async def _pick_model(self) -> None:
        models = await fetch_models(self.client)
        if not models:
            raise AdvisorError("no_models", "No Ollama models are installed. Install one with "
                                            "`ollama pull gemma4:12b`, then try again.")
        if self.requested:
            info = find_model(models, self.requested)
            if info is None:
                raise AdvisorError("model_not_found", f"The model '{self.requested}' isn't installed in Ollama.")
        else:
            info = find_model(models, pick_current(models, configured_model()) or "")
        self.info = info or models[0]
        self.model = self.info["name"]

    async def _answer(self) -> AsyncIterator[Event]:
        rng = await asyncio.to_thread(_safe_data_range)
        if self.info.get("supports_tools") is False:
            async for event in self._digest(rng):
                yield event
            return
        try:
            async for event in self._tool_loop(rng):
                yield event
        except OllamaError as e:
            if not isinstance(e, ToolsUnsupported) or self.text or self.results:
                raise
            async for event in self._digest(rng):
                yield event

    async def _stream(self, payload: Dict[str, Any], allow_text_calls: bool) -> AsyncIterator[Event]:
        """One model call. Leaves (content, tool_calls) in self.round."""
        gate = _ContentGate(enabled=allow_text_calls)
        parts: List[str] = []
        calls: List[Dict[str, Any]] = []
        noted_thinking = False
        async for chunk in self.client.chat_stream(payload):
            self._check_deadline()
            message = chunk.get("message") if isinstance(chunk.get("message"), dict) else {}
            if message.get("thinking") and not noted_thinking:
                noted_thinking = True
                yield "status", {"text": "Thinking…"}
            for call in message.get("tool_calls") or []:
                if isinstance(call, dict):
                    calls.append(call)
            piece = message.get("content") or ""
            if piece:
                parts.append(piece)
                out = gate.feed(piece)
                if out:
                    yield self._token(out)
        content = "".join(parts)
        rest = gate.held()
        if rest:
            text_calls = parse_text_tool_calls(rest) if allow_text_calls and not calls else []
            if text_calls:
                calls, content = text_calls, ""
            elif rest.strip():
                yield self._token(rest)
        self.round = (content, calls)

    async def _tool_loop(self, rng) -> AsyncIterator[Event]:
        today = date.today()
        convo: List[Dict[str, Any]] = [
            {"role": "system", "content": tool_system_prompt(today, rng)},
            *self.history,
        ]
        specs = toolbox.tool_specs()
        tools_off = False
        for round_no in range(MAX_TOOL_ROUNDS + 1):
            use_tools = not tools_off and round_no < MAX_TOOL_ROUNDS
            if not use_tools and round_no > 0:
                convo.append({"role": "user", "content": FINAL_ANSWER_NUDGE})
            if round_no == 0:
                yield "status", {"text": f"Asking {self.model}…"}
            async for event in self._stream(self._payload(convo, specs if use_tools else None), use_tools):
                yield event
            content, raw_calls = self.round
            if not raw_calls or not use_tools:
                return
            calls = [self._normalize_call(c, i) for i, c in enumerate(raw_calls)]
            convo.append({"role": "assistant", "content": content,
                          "tool_calls": [c["echo"] for c in calls]})
            for index, call in enumerate(calls):
                yield "tool_call", {"id": call["id"], "name": call["name"], "arguments": call["arguments"]}
                if index >= MAX_CALLS_PER_ROUND:
                    result = toolbox.ToolResult(
                        id=call["id"], name=call["name"], arguments=call["arguments"], ok=False,
                        summary="Skipped: too many lookups at once.",
                        model_text=toolbox.dumps({"error": f"At most {MAX_CALLS_PER_ROUND} tool calls "
                                                           "per step. Call this again if you still need it."}))
                else:
                    result = await self._execute(call)
                self._record(result)
                event = {"id": result.id, "name": result.name, "ok": result.ok, "summary": result.summary}
                if result.data:
                    event["data"] = result.data
                yield "tool_result", event
                message = {"role": "tool", "tool_name": result.name, "content": result.model_text}
                if call.get("ollama_id"):
                    message["tool_call_id"] = call["ollama_id"]
                convo.append(message)
            self.separate_next = True
            if self.invalid > MAX_INVALID_CALLS:
                tools_off = True

    def _normalize_call(self, raw: Dict[str, Any], index: int) -> Dict[str, Any]:
        fn = raw.get("function") if isinstance(raw.get("function"), dict) else raw
        name = str(fn.get("name") or "")
        args = _parse_args(fn.get("arguments"))
        if args is None:
            args = {}
        ollama_id = raw.get("id") if isinstance(raw.get("id"), str) else None
        call_id = ollama_id or f"call_{len(self.results) + index + 1}"
        # Echoed back to Ollama, whose message format needs arguments to be an object.
        echo: Dict[str, Any] = {"function": {"name": name, "arguments": args if isinstance(args, dict) else {}}}
        if ollama_id:
            echo["id"] = ollama_id
        return {"id": call_id, "ollama_id": ollama_id, "name": name, "arguments": args, "echo": echo}

    async def _execute(self, call: Dict[str, Any]) -> toolbox.ToolResult:
        key = call["name"] + ":" + toolbox.dumps(call["arguments"])
        previous = self.seen.get(key)
        if previous is not None:
            return toolbox.ToolResult(
                id=call["id"], name=call["name"], arguments=previous.arguments, ok=previous.ok,
                summary=previous.summary + " (repeated)", data=previous.data, invalid=previous.invalid,
                model_text=previous.model_text)
        try:
            result = await asyncio.wait_for(
                asyncio.to_thread(toolbox.execute, call["name"], call["arguments"], call["id"]),
                TOOL_TIMEOUT_S)
        except asyncio.TimeoutError:
            result = toolbox.ToolResult(
                id=call["id"], name=call["name"], arguments=call["arguments"] if isinstance(
                    call["arguments"], dict) else {}, ok=False, summary="The lookup took too long.",
                model_text=toolbox.dumps({"error": "The lookup took too long. Try a narrower request."}))
        self.seen[key] = result
        return result

    def _record(self, result: toolbox.ToolResult) -> None:
        self.results.append(result)
        if result.invalid:
            self.invalid += 1
        if self.trace is not None:
            self.trace.append(result)

    async def _digest(self, rng) -> AsyncIterator[Event]:
        self.mode = "digest"
        yield "status", {"text": f"{self.model} can't look up data, so it's answering from a summary "
                                 "of your recent data."}
        digest = await asyncio.to_thread(build_digest)
        convo = [{"role": "system", "content": digest_system_prompt(date.today(), rng, digest)},
                 *self.history]
        async for event in self._stream(self._payload(convo, None), allow_text_calls=False):
            yield event


async def chat_events(
    messages: List[Dict[str, Any]],
    model: Optional[str] = None,
    *,
    client: Optional[OllamaClient] = None,
    keep_alive: str = KEEP_ALIVE,
    think: Optional[bool] = None,
    trace: Optional[List[toolbox.ToolResult]] = None,
) -> AsyncIterator[Event]:
    """Answers the last user message. Ends with exactly one `done` or `error` event."""
    run = _Run(messages, model, client, keep_alive, think, trace)
    async for event in run.events():
        yield event


async def chat_once(messages: List[Dict[str, Any]], model: Optional[str] = None, **kwargs) -> Dict[str, Any]:
    """Non-streaming answer: {"response", "thoughts", "model"}. Raises AdvisorError."""
    trace: List[toolbox.ToolResult] = []
    final: Optional[Dict[str, Any]] = None
    async for kind, data in chat_events(messages, model, trace=trace, **kwargs):
        if kind == "error":
            raise AdvisorError(data.get("code", "failed"), data["message"])
        if kind == "done":
            final = data
    if final is None:
        raise AdvisorError("failed", "The advisor stopped without an answer.")
    thoughts = []
    for step, r in enumerate(trace, start=1):
        thoughts.append({
            "tool": r.name, "input": r.arguments, "output": r.model_text,
            # Aliases for the current chat UI (ThoughtsDisplay); Phase B can drop them.
            "step": step, "type": "tool_call", "params": r.arguments, "content": r.model_text,
        })
    return {"response": final["message"], "thoughts": thoughts, "model": final["model"]}
