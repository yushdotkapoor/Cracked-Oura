"""
The kept copies of a failed import, read-only: which copies there are, when the last import completed, and
the "import_retry" object of the server status. Moved out of sync.py, which re-exports every name, so that
the ring status (`cli ring status`, ring/service.py) can read them without loading the sync service, whose
ConfigManager rewrites oura_config.json on load.
"""
import json
import re
import stat
from pathlib import Path
from typing import Optional, Tuple

from .paths import get_user_data_dir

IMPORT_RETRY_SUBDIR = "import_retry"
IMPORT_STATE_FILE = "import_state.json"
IMPORT_RETRY_MAX_AGE_MS = 30 * 24 * 3600 * 1000
_RETRY_COPY_RE = re.compile(r"^([0-9a-f]{64})\.zip$")


def _import_retry_dir() -> Path:
    return Path(get_user_data_dir()) / IMPORT_RETRY_SUBDIR


def _import_state_path() -> Path:
    return Path(get_user_data_dir()) / IMPORT_STATE_FILE


def _retry_copies() -> list:
    """(made_at_ms, sha256, path, size) of every kept copy, oldest first. A copy's age is its mtime, nothing else."""
    out = []
    try:
        entries = list(_import_retry_dir().iterdir())
    except OSError:
        return out
    for entry in entries:
        match = _RETRY_COPY_RE.match(entry.name)
        if not match:
            continue
        try:
            st = entry.lstat()
        except OSError:
            continue
        if not stat.S_ISREG(st.st_mode):
            continue
        out.append((st.st_mtime_ns // 1_000_000, match.group(1), entry, st.st_size))
    return sorted(out, key=lambda c: (c[0], c[1]))


def _import_state() -> Tuple[Optional[int], bool]:
    """
    (last_completed_ms, removal_pending) of import_state.json: (None, False) when the file is absent or
    unreadable. A missing or non-boolean "removal_pending" reads as false (amendment 17 D-1 point 2).
    """
    try:
        with open(_import_state_path(), "r", encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError, RecursionError):  # RecursionError: a hand-written, deeply nested file
        return None, False
    if not isinstance(data, dict):
        return None, False
    value = data.get("last_completed_ms")
    last = value if isinstance(value, int) and not isinstance(value, bool) else None
    return last, last is not None and data.get("removal_pending") is True


def import_retry_last_completed_ms() -> Optional[int]:
    """When the last import completed, or None when none is recorded (the file is absent or unreadable)."""
    return _import_state()[0]


def _verdict(sha256: str, now_ms: int, copies: list, last_completed_ms: Optional[int]) -> Optional[str]:
    made_at = next((c[0] for c in copies if c[1] == sha256), None)
    if made_at is None:
        return "unknown"
    if now_ms - made_at > IMPORT_RETRY_MAX_AGE_MS:
        return "expired"
    if last_completed_ms is not None and made_at < last_completed_ms:
        return "older_than_last_import"
    if copies[-1][1] != sha256:  # sorted by (made at, hash): exactly one copy is the newest
        return "superseded"
    return None


def import_retry_copies(now_ms: int) -> list:
    """Every kept copy, oldest first: {"sha256", "size", "made_at_ms", "verdict": str or None}."""
    copies, last = _retry_copies(), import_retry_last_completed_ms()
    return [
        {"sha256": sha, "size": size, "made_at_ms": made_at, "verdict": _verdict(sha, now_ms, copies, last)}
        for made_at, sha, _path, size in copies
    ]


def import_retry_status(now_ms: int) -> dict:
    """
    The "import_retry" object of the server status: how many copies are kept, the age of the oldest, the
    hash of the one copy that may be retried (None when no copy may be), and the age of the newest copy
    (None when none is kept; amendment 16 Z S): the age of the retryable copy whenever there is one.
    """
    copies = import_retry_copies(now_ms)
    return {
        "count": len(copies),
        "oldest_age_s": max(0, (now_ms - copies[0]["made_at_ms"]) // 1000) if copies else None,
        "retryable_sha256": next((c["sha256"] for c in copies if c["verdict"] is None), None),
        "retryable_age_s": max(0, (now_ms - copies[-1]["made_at_ms"]) // 1000) if copies else None,
    }
