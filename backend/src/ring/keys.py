"""
Ring key custody (design C; amendment 1 C-1 and I1-1 WP2k; amendment 3 C3-A4).

A ring key is 16 raw bytes. Its hash is SHA-256 over those 16 bytes, as 64 lowercase hex characters;
the fingerprint is the first 16 of them.

`<data_dir>/ring_keys.json`, mode 0600:

    {"version": 1, "rings": {"<serial>": {"key_hex": 32 lowercase hex, "set_at": ISO UTC, "device_id": str,
        "verified_at": ISO UTC|null, "offline_copy_confirmed_at": ISO UTC|null,
        "previous": [{"key_hex", "set_at", "replaced_at"}],
        "pending": {"key_hex", "set_at", "device_id"}}}}      # optional (amendment 29 section 7.1)

Times are written with millisecond precision, so `verified_at_ms` (the V of the cutover rule, C3-A4)
is exact. `verified_at` and `offline_copy_confirmed_at` are set once and never changed afterwards.

`pending` is a re-pair's new key, escrowed by the repair device after a recorded reset and not yet
proven on the ring. Absent means none, so a file written before it existed loads unchanged (and an
older server loads a file that has one: it only checks that the required keys are present). It
becomes the current key only by `promote`, with its full hash, and goes only by that or by the next
`escrow_pending`; `replace` keeps it.

**Key material is a secret.** This module never logs it and never puts it in an exception message.
The stat cache holds summaries only, never a key. `all_keys` (for `cli ring show-key`) is the only
function that returns a key.

Writes are read-modify-writes under a module lock (threads of this process) and an exclusive flock
on `ring_keys.json.lock` (processes), using the helpers of ring/devices.py: temporary file, fsync,
chmod 0600, os.replace, directory fsync. The file has its own lock file; ring_devices.json has
another. Reads need no lock, because a write replaces the file in one step.

A file with an unexpected shape fails closed: every function raises KeyFileError, and no write
replaces it (the owner repairs or removes it by hand). This module does not use the database and
does not check the instance role; service does for the HTTP endpoints. The CLI's key commands do not
check it either (final audit gap-g1-3).

The data directory is the one holding the database this process opened (`database.BASE_DIR`), like
the role marker and ring_devices.json.
"""
from __future__ import annotations

import hashlib
import hmac
import json
import logging
import os
import re
import threading
import time
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple, TypeVar

from . import devices

logger = logging.getLogger("RingKeys")

FILE_NAME = "ring_keys.json"
VERSION = 1
KEY_BYTES = 16
FINGERPRINT_LENGTH = 16
# The device id recorded for a key stored with `cli ring set-key` (a device id is 8 hex characters).
CLI_DEVICE_ID = devices.RESERVED_NAME

SERIAL_RE = re.compile(r"[A-Za-z0-9]{1,32}")
_KEY_HEX_RE = re.compile(r"[0-9a-f]{32}")
_SHA256_RE = re.compile(r"[0-9a-f]{64}")
_DEVICE_ID_RE = re.compile(r"[0-9a-f]{8}")
_ENTRY_KEYS = frozenset({"key_hex", "set_at", "device_id", "verified_at", "offline_copy_confirmed_at", "previous"})
_PREVIOUS_KEYS = frozenset({"key_hex", "set_at", "replaced_at"})
_PENDING_KEYS = frozenset({"key_hex", "set_at", "device_id"})
_EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)
_ONE_MS = timedelta(milliseconds=1)

_T = TypeVar("_T")

# Serialises the read-modify-writes of this process; the flock serialises them across processes.
_write_lock = threading.Lock()
# Guards _cache only, so a reader never waits for a write in progress.
_cache_lock = threading.Lock()
# The stat key of the file and the summaries of every serial in it (None: the file is malformed).
_cache: Dict[str, Any] = {"key": None, "summaries": None}


class KeyStoreError(ValueError):
    """A key cannot be stored or changed. The message is safe to show and holds no key material."""


class KeyFileError(KeyStoreError):
    """ring_keys.json cannot be read or has an unexpected shape; it is left as it is."""


class KeyExists(KeyStoreError):
    """A different key is already stored for the serial; nothing was changed."""


class KeyMismatch(KeyStoreError):
    """The hash does not match the key stored for the serial; nothing was changed."""


class NoKey(KeyMismatch):
    """No key is stored for the serial. A KeyMismatch, because no stored key matches the hash."""


@dataclass(frozen=True)
class KeySummary:
    """What may be shown about a serial's key: never the key itself."""

    escrowed: bool
    fingerprint: Optional[str]
    verified: bool
    offline_copy_confirmed: bool
    verified_at_ms: Optional[int] = None
    # The pending key (amendment 29 section 7.1); all three None when there is none.
    pending_fingerprint: Optional[str] = None
    pending_device_id: Optional[str] = None
    pending_set_at_ms: Optional[int] = None


_NO_KEY = KeySummary(escrowed=False, fingerprint=None, verified=False, offline_copy_confirmed=False,
                     verified_at_ms=None)


# --- Paths, time, hashes -------------------------------------------------------------------------

def _data_dir() -> Path:
    from .. import database  # late import: the data dir is resolved when the database module loads

    return Path(database.BASE_DIR)


def _path() -> Path:
    return _data_dir() / FILE_NAME


def _now_ms() -> int:
    return time.time_ns() // 1_000_000


def _iso_from_ms(ms: int) -> str:
    return (_EPOCH + ms * _ONE_MS).isoformat(timespec="milliseconds")


def _ms_from_iso(text: str) -> int:
    """Milliseconds since the epoch; ValueError unless `text` is an ISO 8601 time with an offset."""
    moment = datetime.fromisoformat(text)
    if moment.tzinfo is None or moment.utcoffset() is None:
        raise ValueError("no offset")
    return (moment - _EPOCH) // _ONE_MS


def _key_hex(key: Any) -> str:
    """The key as 32 lowercase hex characters; KeyStoreError unless it is exactly 16 bytes."""
    if not isinstance(key, (bytes, bytearray)) or len(key) != KEY_BYTES:
        raise KeyStoreError(f"A ring key is exactly {KEY_BYTES} bytes.")
    return bytes(key).hex()


def key_sha256(key: bytes) -> str:
    """SHA-256 over the 16 raw key bytes, as 64 lowercase hex characters (design C)."""
    _key_hex(key)  # checks that it is 16 bytes
    return hashlib.sha256(bytes(key)).hexdigest()


def fingerprint(key: bytes) -> str:
    """The first 16 characters of `key_sha256(key)`."""
    return key_sha256(key)[:FINGERPRINT_LENGTH]


def _hash_of_hex(key_hex: str) -> str:
    return hashlib.sha256(bytes.fromhex(key_hex)).hexdigest()


def _check_serial(serial: Any) -> str:
    if not isinstance(serial, str) or not SERIAL_RE.fullmatch(serial):
        raise KeyStoreError("A ring serial is 1 to 32 characters: A-Z, a-z and 0-9.")
    return serial


def _check_device_id(device_id: Any) -> str:
    if device_id != CLI_DEVICE_ID and not (isinstance(device_id, str) and _DEVICE_ID_RE.fullmatch(device_id)):
        raise KeyStoreError("A device id is 8 lowercase hex characters.")
    return device_id


# --- Reading -------------------------------------------------------------------------------------

def _empty_state() -> Dict[str, Any]:
    return {"version": VERSION, "rings": {}}


def _is_time(value: Any) -> bool:
    if not isinstance(value, str):
        return False
    try:
        _ms_from_iso(value)
    except (ValueError, OverflowError):
        return False
    return True


def _is_key_hex(value: Any) -> bool:
    return isinstance(value, str) and _KEY_HEX_RE.fullmatch(value) is not None


def _valid_entry(entry: Any) -> bool:
    if not isinstance(entry, dict) or not _ENTRY_KEYS <= entry.keys():
        return False
    if not _is_key_hex(entry["key_hex"]) or not _is_time(entry["set_at"]) or not isinstance(entry["device_id"], str):
        return False
    for field in ("verified_at", "offline_copy_confirmed_at"):
        if entry[field] is not None and not _is_time(entry[field]):
            return False
    if not isinstance(entry["previous"], list):
        return False
    for old in entry["previous"]:
        if not isinstance(old, dict) or not _PREVIOUS_KEYS <= old.keys():
            return False
        if not _is_key_hex(old["key_hex"]) or not _is_time(old["set_at"]) or not _is_time(old["replaced_at"]):
            return False
    pending = entry.get("pending")
    if pending is not None:
        if not isinstance(pending, dict) or not _PENDING_KEYS <= pending.keys():
            return False
        if not _is_key_hex(pending["key_hex"]) or not _is_time(pending["set_at"]) or not isinstance(
                pending["device_id"], str):
            return False
    return True


def _valid_state(data: Any) -> bool:
    """True when `data` has the shape of the file, with every field of its type and form."""
    if not isinstance(data, dict) or not isinstance(data.get("rings"), dict):
        return False
    if type(data.get("version")) is not int or data["version"] != VERSION:  # not true, not 1.0
        return False
    return all(SERIAL_RE.fullmatch(serial) and _valid_entry(entry) for serial, entry in data["rings"].items())


def _stat_key(path: Path, st: os.stat_result) -> tuple:
    return (str(path), st.st_ino, st.st_mtime_ns, st.st_ctime_ns, st.st_size)


# ring_keys.json is read like ring_devices.json: no symbolic link, no FIFO, narrowed to 0600 (devices.read_private).
_read_bytes = devices.read_private


def _parse_bytes(raw: bytes, path: Path) -> Dict[str, Any]:
    """The state in `raw`; KeyFileError, naming no content, when it is not UTF-8 JSON of the expected shape."""
    try:
        data = json.loads(raw.decode("utf-8"))
    except (ValueError, RecursionError) as e:  # UnicodeDecodeError and JSONDecodeError are ValueErrors
        raise KeyFileError(f"{path} cannot be read ({e.__class__.__name__}).") from None
    if not _valid_state(data):
        raise KeyFileError(f"{path} does not have the expected structure.")
    return data


def _parse_file(path: Path) -> Dict[str, Any]:
    """The state in `path` (empty when it does not exist); KeyFileError when it cannot be read or is malformed."""
    try:
        raw = _read_bytes(path)
    except FileNotFoundError:
        return _empty_state()
    except OSError as e:
        raise KeyFileError(f"{path} cannot be read ({e.__class__.__name__}).") from None
    return _parse_bytes(raw, path)


def _pending_of(entry: Dict[str, Any]) -> Optional[Dict[str, Any]]:
    """The pending key, unless it is the current key (a file written before audit 1 F3): then nothing is pending."""
    pending = entry.get("pending")
    return None if pending is None or _same_key(pending["key_hex"], entry["key_hex"]) else pending


def _summary_of(entry: Dict[str, Any]) -> KeySummary:
    verified_at = entry["verified_at"]
    pending = _pending_of(entry)
    return KeySummary(
        escrowed=True,
        fingerprint=_hash_of_hex(entry["key_hex"])[:FINGERPRINT_LENGTH],
        verified=verified_at is not None,
        offline_copy_confirmed=entry["offline_copy_confirmed_at"] is not None,
        verified_at_ms=_ms_from_iso(verified_at) if verified_at is not None else None,
        pending_fingerprint=_hash_of_hex(pending["key_hex"])[:FINGERPRINT_LENGTH] if pending else None,
        pending_device_id=pending["device_id"] if pending else None,
        pending_set_at_ms=_ms_from_iso(pending["set_at"]) if pending else None,
    )


def _summaries_of(data: Dict[str, Any]) -> Dict[str, KeySummary]:
    return {serial: _summary_of(entry) for serial, entry in data["rings"].items()}


def _load_summaries() -> Dict[str, KeySummary]:
    """
    The summaries of every serial, re-read only when the file's stat changed. A missing file has none.
    KeyFileError when the file cannot be read or is malformed. A malformed file is remembered under its
    stat (its content cannot change without the stat changing); a failed read is not.
    """
    path = _path()
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return {}
    except OSError as e:
        raise KeyFileError(f"{path} cannot be read ({e.__class__.__name__}).") from None
    key = _stat_key(path, st)
    with _cache_lock:
        if _cache["key"] == key:
            cached = _cache["summaries"]
            if cached is None:
                raise KeyFileError(f"{path} does not have the expected structure.")
            return cached
    try:
        raw = _read_bytes(path)
    except OSError as e:
        raise KeyFileError(f"{path} cannot be read ({e.__class__.__name__}).") from None
    try:
        summaries: Optional[Dict[str, KeySummary]] = _summaries_of(_parse_bytes(raw, path))
    except KeyFileError as e:
        logger.error("%s No ring key can be read or changed until it is repaired.", e)
        summaries = None
    with _cache_lock:
        _cache["key"], _cache["summaries"] = key, summaries
    if summaries is None:
        raise KeyFileError(f"{path} does not have the expected structure.")
    return summaries


# --- Writing -------------------------------------------------------------------------------------

def _mutate(fn: Callable[[Dict[str, Any]], Tuple[_T, bool]]) -> _T:
    """
    Read-modify-write under both locks. `fn` changes the state it is given in place and returns
    (result, changed); the file is written only when it changed. A missing file starts empty; an
    unreadable or malformed one raises KeyFileError and is not touched; an exception raised by `fn`
    leaves the file as it was.
    """
    path = _path()
    with _write_lock:
        with devices.file_lock(path):
            data = _parse_file(path)
            result, changed = fn(data)
            if changed:
                devices.write_private(path, json.dumps(data, indent=2, sort_keys=True) + "\n")
                key = _stat_key(path, path.stat())
                summaries = _summaries_of(data)
                with _cache_lock:
                    _cache["key"], _cache["summaries"] = key, summaries
            return result


def _new_entry(key_hex: str, device_id: str, now_ms: int) -> Dict[str, Any]:
    return {
        "key_hex": key_hex,
        "set_at": _iso_from_ms(now_ms),
        "device_id": device_id,
        "verified_at": None,
        "offline_copy_confirmed_at": None,
        "previous": [],
    }


def _same_key(stored_hex: str, key_hex: str) -> bool:
    return hmac.compare_digest(stored_hex.encode("ascii"), key_hex.encode("ascii"))


def _matches(entry: Dict[str, Any], hash_hex: Any) -> bool:
    """True when `hash_hex` is the stored key's hash (64 lowercase hex)."""
    if not isinstance(hash_hex, str) or not _SHA256_RE.fullmatch(hash_hex):
        return False
    return hmac.compare_digest(_hash_of_hex(entry["key_hex"]).encode("ascii"), hash_hex.encode("ascii"))


# --- Public functions ----------------------------------------------------------------------------

def escrow(serial: str, key: bytes, device_id: str) -> None:
    """
    Stores `key` for `serial` when no key is stored. The same key again changes nothing. A different
    key raises KeyExists and changes nothing: only `replace` replaces a key (design C).
    """
    serial = _check_serial(serial)
    key_hex = _key_hex(key)
    device_id = _check_device_id(device_id)

    def apply(data: Dict[str, Any]) -> Tuple[bool, bool]:
        entry = data["rings"].get(serial)
        if entry is None:
            data["rings"][serial] = _new_entry(key_hex, device_id, _now_ms())
            return True, True
        if _same_key(entry["key_hex"], key_hex):
            return False, False
        raise KeyExists(f"A different key is already stored for ring {serial}; it is not changed.")

    if _mutate(apply):
        logger.info("A key was stored for ring %s by %s (fingerprint %s).", serial, device_id,
                    _hash_of_hex(key_hex)[:FINGERPRINT_LENGTH])


def replace(serial: str, key: bytes) -> Optional[str]:
    """
    For `cli ring set-key --replace` only. Stores `key` for `serial`; a different key stored before
    moves to "previous" with its set_at and the time it was replaced. The new key starts unverified
    and without a confirmed offline copy. The same key again changes nothing. A pending key stays,
    unless it is the new key.

    Returns the fingerprint of the key moved to "previous", or None when none was (no key was stored,
    or it was this key).
    """
    serial = _check_serial(serial)
    key_hex = _key_hex(key)

    def apply(data: Dict[str, Any]) -> Tuple[Tuple[bool, Optional[str]], bool]:
        now_ms = _now_ms()
        entry = data["rings"].get(serial)
        if entry is None:
            data["rings"][serial] = _new_entry(key_hex, CLI_DEVICE_ID, now_ms)
            return (True, None), True
        if _same_key(entry["key_hex"], key_hex):
            return (False, None), False
        new = _new_entry(key_hex, CLI_DEVICE_ID, now_ms)
        new["previous"] = list(entry["previous"]) + [
            {"key_hex": entry["key_hex"], "set_at": entry["set_at"], "replaced_at": _iso_from_ms(now_ms)},
        ]
        pending = entry.get("pending")
        # A pending key goes by promotion, the next escrow_pending, or here when it is the new key (audit 1 F3).
        if pending is not None and not _same_key(pending["key_hex"], key_hex):
            new["pending"] = pending
        data["rings"][serial] = new
        return (True, _hash_of_hex(entry["key_hex"])[:FINGERPRINT_LENGTH]), True

    changed, replaced = _mutate(apply)
    if changed:
        logger.info("The key of ring %s was set from the command line (fingerprint %s).", serial,
                    _hash_of_hex(key_hex)[:FINGERPRINT_LENGTH])
    return replaced


def mark_verified(serial: str, key_sha256: str, offline_copy_confirmed: bool) -> None:
    """
    The ring accepted the key whose hash is `key_sha256` (endpoint 5). When it is the stored key's
    hash: sets `verified_at` if it is null and, when `offline_copy_confirmed` is true,
    `offline_copy_confirmed_at` if it is null. Either is set once and never moved. Otherwise raises
    KeyMismatch (NoKey when no key is stored) and changes nothing. Never changes key material.
    """
    serial = _check_serial(serial)
    if not isinstance(offline_copy_confirmed, bool):
        raise KeyStoreError("offline_copy_confirmed is true or false.")

    def apply(data: Dict[str, Any]) -> Tuple[None, bool]:
        entry = data["rings"].get(serial)
        if entry is None:
            raise NoKey(f"No key is stored for ring {serial}.")
        if not _matches(entry, key_sha256):
            raise KeyMismatch(f"The hash does not match the key stored for ring {serial}.")
        changed = False
        now_iso = _iso_from_ms(_now_ms())
        if entry["verified_at"] is None:
            entry["verified_at"] = now_iso
            changed = True
        if offline_copy_confirmed and entry["offline_copy_confirmed_at"] is None:
            entry["offline_copy_confirmed_at"] = now_iso
            changed = True
        return None, changed

    _mutate(apply)


def escrow_pending(serial: str, key: bytes, device_id: str) -> None:
    """
    Stores `key` as the pending key of `serial` (amendment 29 section 7.1, a re-pair's `PUT key` with
    `"replacement": true`; the service has checked that a reset record names `device_id` as the repair
    device). The current key is not touched. A pending key stored before is replaced; the same key again
    changes nothing. NoKey, and nothing changes, when no current key is stored: there is nothing to replace.
    """
    serial = _check_serial(serial)
    key_hex = _key_hex(key)
    device_id = _check_device_id(device_id)

    def apply(data: Dict[str, Any]) -> Tuple[bool, bool]:
        entry = data["rings"].get(serial)
        if entry is None:
            raise NoKey(f"No key is stored for ring {serial}.")
        pending = entry.get("pending")
        if pending is not None and _same_key(pending["key_hex"], key_hex):
            return False, False
        entry["pending"] = {"key_hex": key_hex, "set_at": _iso_from_ms(_now_ms()), "device_id": device_id}
        return True, True

    if _mutate(apply):
        logger.info("A pending key was stored for ring %s by %s (fingerprint %s); its key is unchanged.", serial,
                    device_id, _hash_of_hex(key_hex)[:FINGERPRINT_LENGTH])


def promote(serial: str, key_sha256: str, offline_copy_confirmed: bool) -> None:
    """
    The ring accepted the pending key whose hash is `key_sha256` (amendment 29 section 7.1, endpoint 5): it
    becomes the current key, with its own set_at and device, verified now and, when `offline_copy_confirmed`
    is true, with its offline copy confirmed now. The key it replaces moves to "previous" as `replace` moves
    it. Otherwise raises KeyMismatch (NoKey when no key is stored) and changes nothing.
    """
    serial = _check_serial(serial)
    if not isinstance(offline_copy_confirmed, bool):
        raise KeyStoreError("offline_copy_confirmed is true or false.")

    def apply(data: Dict[str, Any]) -> Tuple[None, bool]:
        entry = data["rings"].get(serial)
        if entry is None:
            raise NoKey(f"No key is stored for ring {serial}.")
        pending = entry.get("pending")
        if pending is None or not _matches(pending, key_sha256):
            raise KeyMismatch(f"The hash does not match the pending key of ring {serial}.")
        now_iso = _iso_from_ms(_now_ms())
        data["rings"][serial] = {
            "key_hex": pending["key_hex"],
            "set_at": pending["set_at"],
            "device_id": pending["device_id"],
            "verified_at": now_iso,
            "offline_copy_confirmed_at": now_iso if offline_copy_confirmed else None,
            "previous": list(entry["previous"]) + [
                {"key_hex": entry["key_hex"], "set_at": entry["set_at"], "replaced_at": now_iso},
            ],
        }
        return None, True

    _mutate(apply)
    logger.info("The pending key of ring %s was proven on the ring and is now its key (fingerprint %s).", serial,
                key_sha256[:FINGERPRINT_LENGTH])


def matches(serial: str, key_sha256: Any, pending: bool = False) -> bool:
    """
    True when `key_sha256` (64 lowercase hex) is the hash of the current key of `serial` or, with
    `pending`, of its pending key; False when there is no such key. The 64 characters are compared in
    constant time (hmac.compare_digest). Reads the file itself, never the cache. KeyFileError when it
    cannot be read.
    """
    serial = _check_serial(serial)
    entry = _parse_file(_path())["rings"].get(serial)
    if entry is not None and pending:
        entry = entry.get("pending")
    return entry is not None and _matches(entry, key_sha256)


def mark_offline_confirmed(serial: str, key_sha256: Optional[str] = None) -> None:
    """
    The owner re-entered the whole key and it matched (`cli ring confirm-key`): sets
    `offline_copy_confirmed_at` if it is null. NoKey when no key is stored.

    With `key_sha256` (the hash of what the owner typed), the comparison is made here, under the lock,
    against the key stored at that moment: KeyMismatch and no change when it is not that key's hash.
    """
    serial = _check_serial(serial)

    def apply(data: Dict[str, Any]) -> Tuple[None, bool]:
        entry = data["rings"].get(serial)
        if entry is None:
            raise NoKey(f"No key is stored for ring {serial}.")
        if key_sha256 is not None and not _matches(entry, key_sha256):
            raise KeyMismatch(f"That is not the key stored for ring {serial}.")
        if entry["offline_copy_confirmed_at"] is not None:
            return None, False
        entry["offline_copy_confirmed_at"] = _iso_from_ms(_now_ms())
        return None, True

    _mutate(apply)


def summary(serial: str) -> KeySummary:
    """
    What may be shown about the key of `serial`, never the key: whether one is stored, its
    fingerprint, whether the ring accepted it (and when), whether its offline copy is confirmed.
    Read through the stat cache. KeyFileError when the file cannot be read or is malformed.
    """
    serial = _check_serial(serial)
    return _load_summaries().get(serial, _NO_KEY)


def all_keys(serial: str) -> List[Dict[str, Any]]:
    """
    For `cli ring show-key` only: every key held for `serial`, the current one first, then the pending
    one if there is one, then the previous ones from the most recently replaced. Each is a dict with
    `current`, `pending`, `key_hex`, `fingerprint`, `set_at`, `replaced_at`, `device_id`, `verified_at`
    and `offline_copy_confirmed_at` (the last three are null for a previous key, and the last two for
    the pending key). Empty when no key is stored. Reads the file itself, never the cache.
    """
    serial = _check_serial(serial)
    entry = _parse_file(_path())["rings"].get(serial)
    if entry is None:
        return []
    out = [{
        "current": True,
        "pending": False,
        "key_hex": entry["key_hex"],
        "fingerprint": _hash_of_hex(entry["key_hex"])[:FINGERPRINT_LENGTH],
        "set_at": entry["set_at"],
        "replaced_at": None,
        "device_id": entry["device_id"],
        "verified_at": entry["verified_at"],
        "offline_copy_confirmed_at": entry["offline_copy_confirmed_at"],
    }]
    pending = _pending_of(entry)
    if pending is not None:
        out.append({
            "current": False,
            "pending": True,
            "key_hex": pending["key_hex"],
            "fingerprint": _hash_of_hex(pending["key_hex"])[:FINGERPRINT_LENGTH],
            "set_at": pending["set_at"],
            "replaced_at": None,
            "device_id": pending["device_id"],
            "verified_at": None,
            "offline_copy_confirmed_at": None,
        })
    for old in reversed(entry["previous"]):
        out.append({
            "current": False,
            "pending": False,
            "key_hex": old["key_hex"],
            "fingerprint": _hash_of_hex(old["key_hex"])[:FINGERPRINT_LENGTH],
            "set_at": old["set_at"],
            "replaced_at": old["replaced_at"],
            "device_id": None,
            "verified_at": None,
            "offline_copy_confirmed_at": None,
        })
    return out


def _reset_for_tests() -> None:
    """Forgets the cached summaries (the conftest removes the file itself)."""
    with _cache_lock:
        _cache["key"], _cache["summaries"] = None, None
