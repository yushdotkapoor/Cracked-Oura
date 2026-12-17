"""
The ring upload service (design v3 A1 to A5 and C; amendments 1, 2, 3, 14 and 15).

Each function is one request of the ring API, without HTTP: it validates the raw body itself, checks the
instance role, runs one database transaction on its own connection from `ring.db.connect()` and returns
plain data. Every refusal is a `RingError` with a code of A3, which `api/ring_routes.py` turns into the
fixed JSON error; nothing raised or returned here contains any part of a request body, and the ring key
never appears in a return value, an exception or a log line.

The functions block (file locks, a database busy timeout of 30 s), so the routes call them through
`asyncio.to_thread`. A connection is opened, used and closed inside the one thread that runs the call.

Order of checks, after the route's authentication, role and request limits (A1): the role marker again
(the functions are also called without the route), the body, the serial against the role (A5), then
whether the ring is authorised.
"""
from __future__ import annotations

import contextlib
import hashlib
import json
import logging
import re
import sqlite3
from pathlib import Path
from typing import Any, Dict, Iterator, List, Mapping, Optional

from . import db, devices, keys, role, store, synclog, wire
from .errors import RingError

logger = logging.getLogger("RingService")

CONTRACT = 1
BATCH_MEDIA_TYPE = "application/vnd.cracked-oura.ring-batch"
SYNTHETIC_PREFIX = "SYNTHETIC"
BACKUP_STATUS_NAME = "backup_status.json"
MAX_SMALL_BODY_BRACKETS = 64            # endpoints 3 to 5 take flat objects; this bounds JSON nesting
KEY_WARNING = "Fewer than two confirmed copies of this ring's key exist."
# The key block of every ring while ring_keys.json cannot be read (a ruling of the project lead; the design
# has no shape for it): the same keys, the copies unknown. Uploads do not read the file.
KEY_FILE_WARNING = ("The ring-key file cannot be read, so the key's copies are unknown. "
                    "Check ring_keys.json in the data folder; uploads still work.")
UNKNOWN_KEY_BLOCK: Dict[str, Any] = {
    "escrowed": None, "fingerprint": None, "verified": None, "offline_copy_confirmed": None,
    "confirmed_copies": 0, "warning": KEY_FILE_WARNING, "pending": None,
}

_KEY_HEX_RE = re.compile(r"[0-9a-f]{32}")
_SHA256_RE = re.compile(r"[0-9a-f]{64}")


# --- Transactions ----------------------------------------------------------------------------------

@contextlib.contextmanager
def _transaction(write: bool) -> Iterator[sqlite3.Connection]:
    """
    One transaction on a new connection: `BEGIN IMMEDIATE` for a write (D2), a plain `BEGIN` for a read
    (a consistent snapshot that does not take the write reservation). Commits when the block ends,
    rolls back when it raises. "database is locked" after the busy timeout, at any point including the
    commit, becomes RingError 503 `busy` with nothing written.
    """
    conn = db.connect()
    try:
        try:
            conn.execute("BEGIN IMMEDIATE" if write else "BEGIN")
            yield conn
            conn.execute("COMMIT")
        except BaseException as e:
            if conn.in_transaction:
                with contextlib.suppress(sqlite3.Error):
                    conn.execute("ROLLBACK")
            if db.is_lock_error(e):
                raise RingError(503, "busy") from None
            raise
    finally:
        conn.close()


# --- Role ------------------------------------------------------------------------------------------

def _require_role() -> str:
    current = role.read_role()
    if current is None:
        raise RingError(503, "role_not_set")
    return current


def _check_serial_for_role(current_role: str, serial: str) -> None:
    """A5: a live instance refuses synthetic serials; a scratch instance takes nothing else."""
    synthetic = serial.startswith(SYNTHETIC_PREFIX)
    if current_role == "live" and synthetic:
        raise RingError(403, "synthetic_serial")
    if current_role == "scratch" and not synthetic:
        raise RingError(403, "role_mismatch")


def _require_live_for_keys(current_role: str, serial: str) -> None:
    """A5: key escrow (endpoints 4 and 5) exists on a live instance only."""
    if current_role != "live":
        raise RingError(403, "role_mismatch")
    _check_serial_for_role(current_role, serial)


# --- Small JSON bodies (endpoints 3 to 5) -----------------------------------------------------------

class _BadBody(Exception):
    pass


def _reject_pairs(pairs: List[Any]) -> Dict[str, Any]:
    result = dict(pairs)
    if len(result) != len(pairs):
        raise _BadBody()
    return result


def _reject_constant(name: str) -> Any:
    raise _BadBody()


def _json_object(body: bytes) -> Dict[str, Any]:
    """The body as a JSON object, or RingError 400 `bad_body`. No part of the body reaches the error."""
    try:
        if not isinstance(body, (bytes, bytearray)) or body.count(b"[") + body.count(b"{") > MAX_SMALL_BODY_BRACKETS:
            raise _BadBody()
        value = json.loads(bytes(body).decode("utf-8"), object_pairs_hook=_reject_pairs,
                           parse_constant=_reject_constant)
        if not isinstance(value, dict):
            raise _BadBody()
        return value
    except (_BadBody, ValueError, RecursionError):
        raise RingError(400, "bad_body") from None


def _is_text(value: Any) -> bool:
    if not isinstance(value, str) or len(value) > wire.MAX_STRING:
        return False
    try:
        value.encode("utf-8")
    except UnicodeEncodeError:  # a lone surrogate could not be stored
        return False
    return True


def _is_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _exact_keys(value: Dict[str, Any], names: tuple, optional: tuple = ()) -> None:
    if not set(names) <= set(value) <= set(names) | set(optional):
        raise RingError(400, "bad_body")


def _optional_flag(value: Dict[str, Any], name: str) -> bool:
    """An optional true/false field (amendment 29): absent or null is false, as for the other optional fields."""
    flag = value.get(name)
    if flag is not None and not isinstance(flag, bool):
        raise RingError(400, "bad_body")
    return flag is True


# --- Files a read can do without -------------------------------------------------------------------

class _Unreadable:
    """
    The ring files one call could not read and answered without (ring_keys.json for the key blocks,
    ring_devices.json for the device list). `warn` logs them once per call, on one WARNING line that
    names the files and never holds any of their content.

    The WARNING can follow the reader's own ERROR line, which is kept: it says what else stops
    working. A malformed file gets one from keys.py ("... No ring key can be read or changed until it
    is repaired.") or devices.py ("... No device token is accepted until it is repaired.") on the first
    call after it changed; the readers then cache it by its stat, so later calls log only the WARNING.
    A ring_devices.json that the system cannot read gets devices.py's "... cannot be read (...); this
    request is refused." on every call (a failed read is not cached). Neither line holds file content.
    """

    def __init__(self) -> None:
        self.names: List[str] = []

    def add(self, name: str) -> None:
        if name not in self.names:
            self.names.append(name)

    def warn(self) -> None:
        if self.names:
            logger.warning("Cannot read %s in %s; answering with what depends on %s shown as unknown.",
                           " and ".join(self.names), _data_dir(), "it" if len(self.names) == 1 else "them")


# --- Key block -------------------------------------------------------------------------------------

def _key_block(serial: str, unreadable: _Unreadable) -> Dict[str, Any]:
    """
    The `key` block of the ring object (A4; amendment 1 C-1): the confirmed copies are {server copy
    escrowed, offline copy confirmed}; `verified` is separate. `pending` is a re-pair's key not yet proven
    on the ring (amendment 29 section 7.1): its fingerprint, the device that escrowed it and when, or null.
    Never the key. While ring_keys.json cannot be read, `UNKNOWN_KEY_BLOCK`, and the file is noted in
    `unreadable` (it is then not read again for the other rings of the same call).
    """
    if keys.FILE_NAME in unreadable.names:
        return dict(UNKNOWN_KEY_BLOCK)
    try:
        summary = keys.summary(serial)
    except keys.KeyFileError:
        unreadable.add(keys.FILE_NAME)
        return dict(UNKNOWN_KEY_BLOCK)
    confirmed = int(summary.escrowed) + int(summary.offline_copy_confirmed)
    pending = None
    if summary.pending_fingerprint is not None:
        pending = {"fingerprint": summary.pending_fingerprint, "device": store.device_name(summary.pending_device_id),
                   "set_at_ms": summary.pending_set_at_ms}
    return {
        "escrowed": summary.escrowed,
        "fingerprint": summary.fingerprint,
        "verified": summary.verified,
        "offline_copy_confirmed": summary.offline_copy_confirmed,
        "confirmed_copies": confirmed,
        "warning": KEY_WARNING if confirmed < 2 else None,
        "pending": pending,
    }


def _ring_with_key(conn: sqlite3.Connection, serial: str, now_ms: int,
                   unreadable: _Unreadable) -> Optional[Dict[str, Any]]:
    ring = store.ring_object(conn, serial, now_ms=now_ms)
    if ring is not None:
        ring["key"] = _key_block(serial, unreadable)
    return ring


# --- Endpoint 1: upload ----------------------------------------------------------------------------

def check_upload_headers(headers: Mapping) -> None:
    """A1: the media type of endpoint 1, and no Content-Encoding. RingError 415 `bad_media_type`."""
    lowered = {str(name).lower(): value for name, value in headers.items()}
    content_type = str(lowered.get("content-type", "")).split(";", 1)[0].strip().lower()
    encoding = str(lowered.get("content-encoding", "")).strip().lower()
    if content_type != BATCH_MEDIA_TYPE or encoding not in ("", "identity"):
        raise RingError(415, "bad_media_type")


def upload(device_id: str, headers: Mapping, body: bytes) -> dict:
    """
    Stores one batch and returns the 200 body of A3. The body is parsed and checked completely before
    anything is written; the write is one `BEGIN IMMEDIATE` transaction, so the batch is stored whole or
    not at all, and a retry of the same bytes after any failure is safe.
    """
    current_role = _require_role()
    check_upload_headers(headers)
    try:
        batch = wire.parse_batch(body)
    except wire.WireError as e:
        raise RingError(400, e.code) from None
    _check_serial_for_role(current_role, batch.header.ring.serial)
    body_sha256 = hashlib.sha256(body).hexdigest()
    now_ms = store.clock_ms()
    with _transaction(write=True) as conn:
        result = store.ingest(conn, device_id, body_sha256, batch, now_ms)
    logger.info("Ring batch %s from device %s: %s, %d records, %d new.", batch.header.batch_id, device_id,
                result.status, result.received, result.new)
    return {
        "status": result.status,
        "batch_id": batch.header.batch_id,
        "received": result.received,
        "new": result.new,
        "server_time_ms": now_ms,
        "ring": {"serial": result.serial, "resume_cursor_ms": result.resume_cursor_ms,
                 "records_total": result.records_total},
    }


# --- Endpoints 2 and 3: the ring object and registration --------------------------------------------

def get_ring(serial: str) -> dict:
    """
    The ring object with its `key` block; RingError 404 `unknown_ring` for a serial not authorised here.
    An unreadable ring_keys.json gives the unknown key block and one WARNING line, not an error.
    """
    _require_role()
    unreadable = _Unreadable()
    with _transaction(write=False) as conn:
        ring = _ring_with_key(conn, serial, store.clock_ms(), unreadable)
    unreadable.warn()
    if ring is None:
        raise RingError(404, "unknown_ring")
    return ring


def _registration_body(body: bytes) -> Dict[str, Any]:
    """
    `{"hardware_id", "firmware", "bootloader", "api": str|null, "tz": str, "utc_offset_s": int,
    "start_hint_ms", "clean_before_ms", "phone_now_ms": int >= 0|null}`; extras ignored. A null or missing
    attribute or time is absent.
    """
    value = _json_object(body)
    attrs = {}
    for name in store.ATTRIBUTES:
        attr = value.get(name)
        if attr is not None and not _is_text(attr):
            raise RingError(400, "bad_body")
        attrs[name] = attr
    tz, offset = value.get("tz"), value.get("utc_offset_s")
    if not _is_text(tz) or not _is_int(offset) or not -wire.UTC_OFFSET_LIMIT_S <= offset <= wire.UTC_OFFSET_LIMIT_S:
        raise RingError(400, "bad_body")
    times = {name: value.get(name) for name in ("start_hint_ms", "clean_before_ms", "phone_now_ms")}
    if any(ms is not None and not (_is_int(ms) and ms >= 0) for ms in times.values()):
        raise RingError(400, "bad_body")
    return {"attrs": attrs, "tz": tz, "utc_offset_s": offset, **times}


def register(device_id: str, serial: str, body: bytes) -> dict:
    """
    Registration at pairing (A4): the server sets the cutover. Answers the ring object. Safe to repeat: a
    ring that has a cutover only gets its device attributes updated. The phone's optional start hint
    (amendment 29 section 6.1) counts only on a live instance whose key for the serial was never verified,
    and only inside store.register_ring's bounds: it gives back a start a server restore lost. Its optional
    clean time and clock (PKG-7a) go to the store, which keeps or ignores them.
    """
    current_role = _require_role()
    parsed = _registration_body(body)
    _check_serial_for_role(current_role, serial)
    # V of the cutover rule (amendment 3 C3-A4): when this serial's current key was first marked verified.
    # A scratch instance holds no keys, so its cutover is the server clock.
    verified_at_ms = keys.summary(serial).verified_at_ms if current_role == "live" else None
    hint = parsed["start_hint_ms"] if current_role == "live" and verified_at_ms is None else None
    now_ms = store.clock_ms()
    unreadable = _Unreadable()
    with _transaction(write=True) as conn:
        store.register_ring(conn, serial, parsed["attrs"], parsed["tz"], now_ms, verified_at_ms,
                            utc_offset_s=parsed["utc_offset_s"], device_id=device_id, start_hint_ms=hint,
                            clean_before_ms=parsed["clean_before_ms"], phone_now_ms=parsed["phone_now_ms"])
        ring = _ring_with_key(conn, serial, now_ms, unreadable)
    unreadable.warn()
    logger.info("Ring %s registered or updated by device %s.", serial, device_id)
    return ring


# --- Endpoints 4 and 5: the key --------------------------------------------------------------------

def _require_authorised(serial: str) -> None:
    with _transaction(write=False) as conn:
        if store.ring_id_of(conn, serial) is None:
            raise RingError(403, "ring_not_authorised")


def escrow_key(device_id: str, serial: str, body: bytes) -> None:
    """
    Key escrow (C): no key stored, or the same key again, succeeds; a different key is always RingError
    409 `key_exists` and changes nothing. Only `cli ring set-key --replace` replaces a key.

    With `"replacement": true` (amendment 29 section 7.1) the key is stored as the pending key, the current
    one untouched, and only from the repair device of a standing reset record: otherwise RingError 409
    `not_repair_device` and nothing is stored.
    """
    current_role = _require_role()
    value = _json_object(body)
    _exact_keys(value, ("key_hex",), ("replacement",))
    replacement = _optional_flag(value, "replacement")
    key_hex = value["key_hex"]
    if not isinstance(key_hex, str) or not _KEY_HEX_RE.fullmatch(key_hex):
        raise RingError(400, "bad_body")
    _require_live_for_keys(current_role, serial)
    _require_authorised(serial)
    if replacement:
        # The transaction is held while the key file is written, so a promotion's clear of the record waits.
        with _transaction(write=True) as conn:
            record = store.reset_state(conn, serial)
            if record is None or record["reset_at_ms"] is None or record["repair_device_id"] != device_id:
                raise RingError(409, "not_repair_device")
            try:
                keys.escrow_pending(serial, bytes.fromhex(key_hex), device_id)
            except keys.NoKey:  # no current key to replace (a hand-edited file): nothing is stored
                raise RingError(409, "not_repair_device") from None
        return
    try:
        keys.escrow(serial, bytes.fromhex(key_hex), device_id)
    except keys.KeyExists:
        raise RingError(409, "key_exists") from None


def mark_key_verified(device_id: str, serial: str, body: bytes) -> None:
    """
    The ring accepted the key with this hash (C): sets `verified_at` once and, when asked, the offline
    confirmation once. RingError 409 `key_mismatch` when it is not the stored key's hash (or no key is
    stored).

    Amendment 29 sections 5.6 and 7.1: with `"check_only": true` it only compares the hash with the
    current key's (204 or 409 `key_mismatch`) and changes nothing. Otherwise a hash of the pending key, and
    not of the current one, promotes it: first the reset record is cleared in the database, then the
    pending key becomes the current key, verified now; a failure between the two leaves the pending key
    for the retry. The database is written only on that branch. A hash that is no longer pending when the
    write lock is held, or that a duplicate call promoted first, is answered as the plain verification.
    """
    current_role = _require_role()
    value = _json_object(body)
    _exact_keys(value, ("key_sha256", "offline_copy_confirmed"), ("check_only",))
    check_only = _optional_flag(value, "check_only")
    key_sha256, offline = value["key_sha256"], value["offline_copy_confirmed"]
    if not isinstance(key_sha256, str) or not _SHA256_RE.fullmatch(key_sha256) or not isinstance(offline, bool):
        raise RingError(400, "bad_body")
    _require_live_for_keys(current_role, serial)
    _require_authorised(serial)
    try:
        if check_only:
            if not keys.matches(serial, key_sha256):
                raise RingError(409, "key_mismatch")
            logger.info("The key of ring %s was checked by device %s; nothing changed.", serial, device_id)
            return
        if not keys.matches(serial, key_sha256) and keys.matches(serial, key_sha256, pending=True):
            with _transaction(write=True) as conn:
                # Again under the write lock, which escrow_key holds while it stores a pending key: a replacement
                # stored since the first check is seen here, and one after the commit finds no record (audit 1 F2).
                promoting = keys.matches(serial, key_sha256, pending=True)
                if promoting:
                    store.clear_reset(conn, serial)
            if promoting:
                try:
                    keys.promote(serial, key_sha256, offline)
                except keys.KeyMismatch:
                    pass  # a duplicate of this call promoted it first: the plain verification below answers
                else:
                    logger.info("The pending key of ring %s was reported verified by device %s; the reset record "
                                "is cleared.", serial, device_id)
                    return
        keys.mark_verified(serial, key_sha256, offline)
    except keys.KeyMismatch:
        raise RingError(409, "key_mismatch") from None
    logger.info("The key of ring %s was reported verified by device %s.", serial, device_id)


# --- The reset report and its withdrawal (amendment 29 section 8.6) ---------------------------------

def report_reset(device_id: str, serial: str, body: bytes) -> None:
    """
    `PUT rings/{serial}/reset`, `{"key_sha256"}`: this device sent the ring the reset command. With the rules of
    endpoints 4 and 5; the ring must be registered (403 `ring_not_registered`). Then, in order:
    1. a repeat while this device's own report stands changes nothing;
    2. else a permission bound to this device, issued less than 24 hours ago, is needed, and
    3. no record made by another device or the CLI may stand: otherwise 409 `reset_not_allowed`;
    4. the hash must be the current key's, never the pending one's: otherwise 409 `key_mismatch`;
    5. the record is set (now, this device, the permission's repair device) and the permission consumed.
    Nothing returned holds key material.
    """
    current_role = _require_role()
    value = _json_object(body)
    _exact_keys(value, ("key_sha256",))
    key_sha256 = value["key_sha256"]
    if not isinstance(key_sha256, str) or not _SHA256_RE.fullmatch(key_sha256):
        raise RingError(400, "bad_body")
    _require_live_for_keys(current_role, serial)
    now_ms = store.clock_ms()
    with _transaction(write=True) as conn:
        record = store.reset_state(conn, serial)
        if record is None:
            raise RingError(403, "ring_not_authorised")
        if record["state"] != "registered":
            raise RingError(403, "ring_not_registered")
        if record["reset_at_ms"] is not None and record["reset_device_id"] == device_id:
            return
        # Steps 2 and 3 come before the hash, so a token without a usable permission learns nothing about the key.
        until = record["reset_allowed_until_ms"]
        if not (record["reset_allowed_device_id"] == device_id and until is not None
                and now_ms < until - store.RESET_ALLOWED_MS + store.RESET_REPORT_MS):
            raise RingError(409, "reset_not_allowed")
        if record["reset_at_ms"] is not None:
            raise RingError(409, "reset_not_allowed")
        if not keys.matches(serial, key_sha256):
            raise RingError(409, "key_mismatch")
        store.record_reset(conn, serial, device_id, record["reset_allowed_to_device_id"], now_ms)
    logger.info("Ring %s: device %s reported that it reset the ring.", serial, device_id)


def withdraw_reset(device_id: str, serial: str) -> None:
    """
    `DELETE rings/{serial}/reset`: closes a permission bound to this device and withdraws a reset record this
    device reported. Never touches another device's or the CLI's record, nor a pending key. No body; done
    also when there was nothing to do. The rules of endpoints 4 and 5 for the role and the serial.
    """
    current_role = _require_role()
    _require_live_for_keys(current_role, serial)
    with _transaction(write=True) as conn:
        if store.ring_id_of(conn, serial) is None:
            raise RingError(403, "ring_not_authorised")
        changed = store.withdraw_reset(conn, serial, device_id)
    if changed:
        logger.info("Ring %s: device %s withdrew its reset permission or report.", serial, device_id)


# --- Endpoint 7: the dashboard token (amendment 30) --------------------------------------------------

def dashboard_token(device_id: str, body: bytes) -> dict:
    """
    `POST dashboard-token`: the new dashboard token of this device, against the one-time code of
    `cli ring grant-dashboard`. One refusal for no grant, an expired or used one and a wrong code, so a caller
    without the code cannot learn that a grant is open.
    """
    _require_role()
    value = _json_object(body)
    _exact_keys(value, ("code",))
    if not isinstance(value["code"], str) or not devices.GRANT_CODE_RE.fullmatch(value["code"]):
        raise RingError(400, "bad_body")
    token = devices.redeem_dashboard_grant(device_id, value["code"])
    if token is None:
        raise RingError(409, "dashboard_not_granted")
    return {"contract": CONTRACT, "token": token}


# --- Endpoint 6: status ----------------------------------------------------------------------------

def _data_dir() -> Path:
    from .. import database  # late import: the data dir is resolved when the database module loads

    return Path(database.BASE_DIR)


def _backup_last_ok_at_ms() -> Optional[int]:
    """`last_ok_at_ms` of <data_dir>/backup_status.json (WP-B); None when the file is absent or unreadable."""
    try:
        value = json.loads((_data_dir() / BACKUP_STATUS_NAME).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    at = value.get("last_ok_at_ms") if isinstance(value, dict) else None
    return at if _is_int(at) and at >= 0 else None


def _import_retry_status(now_ms: int) -> Dict[str, Any]:
    """
    The `import_retry` object of the status (amendment 15 D-1 point 7; amendment 16 S): what WP4's
    `sync.import_retry_status(now_ms)` returns, unchanged: `count`, `oldest_age_s`, `retryable_sha256`
    and `retryable_age_s` (the age in whole seconds of the newest kept copy, null when none is kept).
    The kept copies are read by sync.py only, never here.
    """
    from .. import import_retry as sync  # not sync itself: loading it rewrites oura_config.json (ConfigManager)

    return dict(sync.import_retry_status(now_ms))


def _device_rows(unreadable: _Unreadable) -> Optional[List[Dict[str, Any]]]:
    """The status's upload devices (no dashboard token); None, noted in `unreadable`, if the file cannot be read."""
    try:
        listed = devices.list_devices()
    except devices.DeviceFileError:
        unreadable.add(devices.FILE_NAME)
        return None
    return [{"id": d["id"], "name": d["name"], "created_at": d["created_at"], "first_used_at": d["first_used_at"],
             "revoked": d["revoked"]} for d in listed if d["scope"] == devices.SCOPE]


def freshness() -> Optional[dict]:
    """
    What the phone's "Data up to" line needs (api/app_routes.py): the server time and, per ring in status()
    order, the last upload's time and the newest record's local time (store.freshness). It reads neither
    ring_keys.json nor ring_devices.json, unlike status(). None when the role is not set (no ring here).
    """
    if role.read_role() is None:
        return None
    with _transaction(write=False) as conn:
        rings = store.freshness(conn)
    return {"server_time_ms": store.clock_ms(), "rings": rings}


def status(include_devices: bool) -> dict:
    """
    `GET status` (A4): every ring object, the backup's last success and the failed imports kept for
    retry; the device list and the sync log (a31) only when asked (session and launch-token callers). No
    reading value.

    A damaged ring file does not fail the status: while ring_keys.json cannot be read every key block
    is `UNKNOWN_KEY_BLOCK`; while ring_devices.json cannot be read `devices` is null (and stays absent
    when it was not asked for). One WARNING line per call names the files.
    """
    current_role = _require_role()
    now_ms = store.clock_ms()
    unreadable = _Unreadable()
    with _transaction(write=False) as conn:
        rings = [_ring_with_key(conn, serial, now_ms, unreadable) for serial in store.serials(conn)]
    out = {
        "contract": CONTRACT,
        "role": current_role,
        "server_time_ms": now_ms,
        "rings": rings,
        "backup": {"last_ok_at_ms": _backup_last_ok_at_ms()},
        "import_retry": _import_retry_status(now_ms),
    }
    if include_devices:
        out["devices"] = _device_rows(unreadable)
        out["sync_log"] = synclog.summary()
    unreadable.warn()
    return out
