"""
Which local models exist, which one to use, and the payload of GET /api/advisor/models.

`RECOMMENDED_ORDER` comes from the eval in `backend/src/advisor/eval.py` (best first). When none of
those is installed, the recommendation is the first model that supports tools, else any model.
"""
from __future__ import annotations

import time
from typing import Any, Dict, List, Optional

from .ollama import OllamaClient, OllamaError, normalize_host

# Best first, from the eval (see the eval report). Names are matched exactly.
RECOMMENDED_ORDER = (
    "gemma4:26b",
    "gemma4:12b",
    "qwen3.8:27b-16k",
    "qwen3.8:27b",
)

# /api/show answers are cached per (name, digest): capabilities don't change without a re-pull.
_SHOW_CACHE: Dict[tuple, Dict[str, Any]] = {}
# Short cache of the model list so every chat doesn't hit /api/tags.
_LIST_CACHE: Dict[str, tuple] = {}
LIST_CACHE_S = 30.0


def configured_host() -> str:
    from backend.src.config import config_manager

    return normalize_host(config_manager.get_config().get("llm_host"))


def configured_model() -> str:
    from backend.src.config import config_manager

    return str(config_manager.get_config().get("llm_model") or "").strip()


def _supports(capabilities: Any, name: str) -> Optional[bool]:
    if isinstance(capabilities, list):
        return name in capabilities
    return None


def _info(raw: Dict[str, Any], show: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    details = raw.get("details") if isinstance(raw.get("details"), dict) else {}
    caps = raw.get("capabilities")
    if caps is None and show:
        caps = show.get("capabilities")
    size = raw.get("size")
    return {
        "name": raw.get("name") or raw.get("model"),
        "size_gb": round(size / 1e9, 1) if isinstance(size, (int, float)) else None,
        "parameter_size": details.get("parameter_size"),
        "family": details.get("family"),
        "supports_tools": _supports(caps, "tools"),
        "supports_thinking": _supports(caps, "thinking"),
    }


async def fetch_models(client: OllamaClient, use_cache: bool = True) -> List[Dict[str, Any]]:
    """Installed models as info dicts. Raises OllamaError when Ollama is unreachable."""
    cached = _LIST_CACHE.get(client.host)
    if use_cache and cached and time.monotonic() - cached[0] < LIST_CACHE_S:
        return cached[1]
    raw_models = await client.list_models()
    infos = []
    for raw in raw_models:
        show = None
        if raw.get("capabilities") is None and raw.get("name"):
            key = (raw.get("name"), raw.get("digest"))
            if key not in _SHOW_CACHE:
                try:
                    _SHOW_CACHE[key] = await client.show(raw["name"])
                except OllamaError:
                    _SHOW_CACHE[key] = {}
            show = _SHOW_CACHE[key]
        info = _info(raw, show)
        if info["name"]:
            infos.append(info)
    infos.sort(key=lambda m: m["name"])
    _LIST_CACHE[client.host] = (time.monotonic(), infos)
    return infos


def clear_cache() -> None:
    _SHOW_CACHE.clear()
    _LIST_CACHE.clear()


def pick_recommended(models: List[Dict[str, Any]]) -> Optional[str]:
    names = {m["name"] for m in models}
    for name in RECOMMENDED_ORDER:
        if name in names:
            return name
    with_tools = [m["name"] for m in models if m.get("supports_tools")]
    if with_tools:
        return with_tools[0]
    return models[0]["name"] if models else None


def pick_current(models: List[Dict[str, Any]], configured: str) -> Optional[str]:
    """The configured model when installed (also matching a missing ':latest'), else the recommendation."""
    names = {m["name"] for m in models}
    if configured in names:
        return configured
    if configured and f"{configured}:latest" in names:
        return f"{configured}:latest"
    return pick_recommended(models)


def find_model(models: List[Dict[str, Any]], name: str) -> Optional[Dict[str, Any]]:
    for m in models:
        if m["name"] == name or m["name"] == f"{name}:latest":
            return m
    return None


async def models_payload(client: Optional[OllamaClient] = None, use_cache: bool = False) -> Dict[str, Any]:
    client = client or OllamaClient(configured_host())
    configured = configured_model()
    try:
        models = await fetch_models(client, use_cache=use_cache)
    except OllamaError:
        return {
            "reachable": False,
            "host": client.host,
            "current": configured or None,
            "recommended": None,
            "models": [],
        }
    public = [{k: m[k] for k in ("name", "size_gb", "parameter_size", "family", "supports_tools")}
              for m in models]
    return {
        "reachable": True,
        "host": client.host,
        "current": pick_current(models, configured),
        "recommended": pick_recommended(models),
        "models": public,
    }
