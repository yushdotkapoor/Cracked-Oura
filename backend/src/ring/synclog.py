"""
The phones' sync logs (amendment 31, sections 4 and 5): `<data_dir>/sync_logs/<device id>.log`, the last body
each phone sent to `POST /api/ring/v1/diagnostics`, as sent. The file's modification time is the time received.

They are files and not rows, so that no backup, no query of the advisor and no upload ever meets them. A phone
wrote every line: the line check keeps control characters and other scripts out, but plain words pass it, so
every reader treats the text as data and names the phone.

The directory is 0700 and is made by the first store only. Names of the form `[0-9a-f]{8}.log` are logs; the
lock files and temporary files beside them (ring/devices.py) never are.
"""

from __future__ import annotations

import os
import re
from pathlib import Path
from typing import Any, Dict, List, NamedTuple, Optional, Set, Tuple

from . import devices
from .errors import RingError

DIR_NAME = "sync_logs"
MAX_BYTES = 1_048_576
TAIL_LINES = 50

# One fullmatch over the whole body, never splitlines(): that also splits at CR, VT, FF and others.
_BODY_RE = re.compile(
    rb"(?:[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z [a-z]{1,16} [\x20-\x7e]{1,512}\n)+"
)
_LOG_NAME_RE = re.compile(r"([0-9a-f]{8})\.log")
# A log, its lock file or its temporary file.
_ANY_NAME_RE = re.compile(r"\.?([0-9a-f]{8})\.log(?:\..+)?")


class Log(NamedTuple):
    """One stored log. `name` is the device's name, or its id when ring_devices.json does not tell it."""

    device_id: str
    name: str
    received_at_ms: int


def _dir() -> Path:
    return devices._data_dir() / DIR_NAME


def _path(device_id: str) -> Path:
    return _dir() / f"{device_id}.log"


def may_store(device_id: str) -> bool:
    """True for an unrevoked ring device bound to a certificate (amendment 31, section 4)."""
    try:
        listed = devices.list_devices()
    except devices.DeviceFileError:
        return False
    return any(
        d["id"] == device_id
        and d["scope"] == devices.SCOPE
        and not d["revoked"]
        and d["cert_sha1"] is not None
        for d in listed
    )


def store(device_id: str, body: bytes) -> None:
    """
    Replaces the device's log with `body`. RingError 400 `bad_body` when any byte does not fit, without saying
    which; 401 `bad_token` when the device may not send (any longer). That is looked at under the lock
    `delete` takes, so a body that was still arriving cannot come back after `revoke-device` and a delete.
    """
    if not _BODY_RE.fullmatch(body):
        raise RingError(400, "bad_body")
    path = _path(device_id)
    path.parent.mkdir(mode=0o700, exist_ok=True)
    with devices.file_lock(path):
        if not may_store(device_id):
            raise RingError(401, "bad_token")
        devices.write_private(path, body.decode("ascii"))


def stored() -> List[Log]:
    """
    Every stored log, the one to show first: the newest of the phones that are not revoked, then the newest of
    the others (revoked, or not in ring_devices.json), so a stolen phone cannot hide the log the owner wants.
    While ring_devices.json cannot be read, newest first. OSError when the directory cannot be read.
    """
    try:
        known = {d["id"]: d for d in devices.list_devices()}
    except devices.DeviceFileError:
        known = {}
    found = []
    for name in _names():
        match = _LOG_NAME_RE.fullmatch(name)
        if not match:
            continue
        device_id = match[1]
        try:
            received_ns = os.lstat(_path(device_id)).st_mtime_ns
        except FileNotFoundError:  # deleted since the listing
            continue
        device = known.get(device_id)
        active = device is not None and not device["revoked"]
        found.append(
            (
                (active, received_ns),
                Log(
                    device_id,
                    device["name"] if device else device_id,
                    received_ns // 1_000_000,
                ),
            )
        )
    return [log for _, log in sorted(found, reverse=True)]


def _names() -> List[str]:
    try:
        return os.listdir(_dir())
    except FileNotFoundError:
        return []


def read(log: Log) -> Tuple[int, List[str]]:
    """The size in bytes and the lines of a log; a damaged file gives whatever lines it has. OSError if unreadable."""
    data = devices.read_private(_path(log.device_id))
    lines = data.decode("ascii", errors="replace").split("\n")
    return len(data), lines[:-1] if lines[-1] == "" else lines


def summary() -> Optional[Dict[str, Any]]:
    """`sync_log` of the status (A4): the log to show with its last lines; None without one, or if it is unreadable."""
    try:
        logs = stored()
        if not logs:
            return None
        size, lines = read(logs[0])
    except OSError:
        return None
    return {
        "device": logs[0].name,
        "received_at_ms": logs[0].received_at_ms,
        "bytes": size,
        "tail": lines[-TAIL_LINES:],
    }


def delete(device_id: Optional[str] = None) -> int:
    """
    Removes the log of this device, or of every device, with the temporary files a killed write left (one can
    hold a whole log). Returns for how many devices anything was removed. The lock files stay: another process
    may hold one. A lock file alone also counts as a trace of the device, because a store may be under way.
    """
    ids: Set[str] = {
        match[1] for match in map(_ANY_NAME_RE.fullmatch, _names()) if match
    }
    removed = 0
    for found_id in sorted(ids if device_id is None else ids & {device_id}):
        path = _path(found_id)
        with devices.file_lock(path):
            files = devices.remove_stale_temp_files(path)
            try:
                os.unlink(path)
                files += 1
            except FileNotFoundError:
                pass
        removed += files > 0
    return removed
