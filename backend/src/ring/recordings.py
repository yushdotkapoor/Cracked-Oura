"""
The owner's labelled gesture recordings (GEST-1): `<data_dir>/gesture_recordings/<device id>-<body hash>.json`, one
file for each body a phone sent to `POST /api/ring/v1/gesture-recordings`.

They tune the app's gesture recognizer and are deleted after that. They are files and not rows, so that no backup, no
score, no export and no app view ever meets them. The name comes from the content, so a send whose answer was lost and
is repeated leaves one file.

Version 1: `{"v": 1, "steps": [step, ...]}`, each label at most once. A step is `label`; `rate_hz`, as measured over the
step; `samples`, the raw `[x, y, z]` counts (about 1000 per g); `gaps`, the positions in `samples` of the first sample
after a jump of the ring's sequence number; `cues`, the positions at which the owner was told to do the gesture.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
from pathlib import Path
from typing import Any, Dict, List, NamedTuple

from . import devices, synclog
from .errors import RingError

DIR_NAME = "gesture_recordings"
VERSION = 1
MAX_BYTES = 1_048_576
MAX_SAMPLES = 6_000  # of a step: a live motion session is 2 minutes of about 49 a second
CUES = 10
# label -> the cues of a complete step (GestureLabel in ios/App/Sources/GestureRecording.swift)
LABELS: Dict[str, int] = {
    **dict.fromkeys(("wave", "flick", "double_tap", "twist", "clap", "double_clap", "snap", "double_snap"), CUES),
    **dict.fromkeys(("typing", "walking", "resting"), 0),
}
_STEP_KEYS = {"label", "rate_hz", "samples", "gaps", "cues"}
_NAME_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{16}\.json")
_TEMP_RE = re.compile(r"\.[0-9a-f]{8}-[0-9a-f]{16}\.json\..+")


class Recording(NamedTuple):
    name: str
    received_at_ms: int
    size: int
    steps: List[Dict[str, Any]]


def _dir() -> Path:
    return devices._data_dir() / DIR_NAME


def _lock_path() -> Path:
    return _dir() / "recordings"


def _is_int(value: Any, low: int, high: int) -> bool:
    return type(value) is int and low <= value <= high  # type(): a bool is an int to isinstance


def _ascending(values: Any, low: int, high: int) -> bool:
    return (
        isinstance(values, list)
        and all(_is_int(v, low, high) for v in values)
        and all(a < b for a, b in zip(values, values[1:]))
    )


def _valid_step(step: Any) -> bool:
    if not isinstance(step, dict) or set(step) != _STEP_KEYS:
        return False
    label, rate, samples = step["label"], step["rate_hz"], step["samples"]
    return (
        isinstance(label, str)
        and label in LABELS
        and type(rate) in (int, float)
        and 25 <= rate <= 100
        and isinstance(samples, list)
        and 1 <= len(samples) <= MAX_SAMPLES
        and all(isinstance(s, list) and len(s) == 3 and all(_is_int(v, -32768, 32767) for v in s) for s in samples)
        and _ascending(step["gaps"], 1, len(samples) - 1)
        and _ascending(step["cues"], 0, len(samples) - 1)
        and len(step["cues"]) == LABELS[label]
    )


def parse(body: bytes) -> List[Dict[str, Any]]:
    """The steps of a body. ValueError, which never says what was wrong, when any part does not fit."""
    try:
        data = json.loads(body)
    except (ValueError, RecursionError):
        raise ValueError("not a recording") from None
    if (
        not isinstance(data, dict)
        or set(data) != {"v", "steps"}
        or not _is_int(data["v"], VERSION, VERSION)
        or not isinstance(data["steps"], list)
        or not data["steps"]
        or not all(map(_valid_step, data["steps"]))
        or len({step["label"] for step in data["steps"]}) != len(data["steps"])
    ):
        raise ValueError("not a recording")
    return data["steps"]


def store(device_id: str, body: bytes) -> None:
    """
    Keeps `body` as a new file. RingError 400 `bad_body` when it does not fit; 401 `bad_token` when the device may not
    send (any longer), looked at under the lock `delete` takes, as for the sync log.
    """
    try:
        steps = parse(body)
    except ValueError:
        raise RingError(400, "bad_body") from None
    # Written again from what was checked, so nothing unchecked (a repeated key) is kept.
    text = json.dumps({"v": VERSION, "steps": steps}, separators=(",", ":"))
    name = f"{device_id}-{hashlib.sha256(text.encode()).hexdigest()[:16]}.json"
    _dir().mkdir(mode=0o700, exist_ok=True)
    with devices.file_lock(_lock_path()):
        if not synclog.may_store(device_id):
            raise RingError(401, "bad_token")
        devices.write_private(_dir() / name, text)


def _names() -> List[str]:
    try:
        return sorted(os.listdir(_dir()))
    except FileNotFoundError:
        return []


def stored() -> List[Recording]:
    """Every recording, oldest first. OSError when one cannot be read, ValueError when one is damaged."""
    found = []
    for name in filter(_NAME_RE.fullmatch, _names()):
        path = _dir() / name
        data = devices.read_private(path)
        found.append(Recording(name, os.lstat(path).st_mtime_ns // 1_000_000, len(data), parse(data)))
    return sorted(found, key=lambda r: (r.received_at_ms, r.name))


def files() -> Dict[str, int]:
    """The name and size of every file that holds recordings, damaged ones and what a killed write left included."""
    return {
        name: os.lstat(_dir() / name).st_size
        for name in _names()
        if _NAME_RE.fullmatch(name) or _TEMP_RE.fullmatch(name)
    }


def delete(names: List[str]) -> int:
    """Removes these files (of `files`), so one that arrives while the owner is asked stays. Returns how many went."""
    removed = 0
    with devices.file_lock(_lock_path()):
        for name in names:
            try:
                os.unlink(_dir() / name)
                removed += 1
            except FileNotFoundError:
                pass
    return removed
