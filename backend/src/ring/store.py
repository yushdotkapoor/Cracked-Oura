"""
The raw store and the ring tables (design v3 A3, A4, D1, D2; amendments 1, 2, 3, 10, 14 and 15).

Every function takes a connection from `ring.db.connect()` and runs **inside the caller's transaction**:
the caller has issued `BEGIN IMMEDIATE` (a plain `BEGIN` is enough for `ring_object`, which only reads)
and commits or rolls back. Nothing here begins, commits or rolls back, so a failure anywhere leaves the
caller free to roll the whole request back: a batch is stored completely or not at all.

The raw store, `ring_record`, is the only copy of the ring's data. This module never updates and never
deletes a row of it. A record is inserted with `ON CONFLICT(ring_id, tag, ring_ms, body) DO NOTHING`, so
a second upload of a record, by any device, changes nothing: the first copy, its `ctl`, its `flags` and
the batch that brought it (its seen time) stay as they are. Time-zone entries and phone anchors are
insert-or-ignore in the same way.

Every value written to or compared with a DateTime column goes through `db.sql_datetime`
(amendment 1 D2-1). Re-decode requests are written by `request_redecode` only (amendment 14 F-6).

This module does not import the decoder, does not check the instance role and does not read
ring_keys.json; `service` does the last two.
"""
from __future__ import annotations

import json
import re
import sqlite3
import time
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone, tzinfo
from typing import Any, Dict, List, Optional, Tuple
from zoneinfo import ZoneInfo

from ..ingestion.timezones import TimezoneMap
from . import devices, intervals, wire
from .db import sql_datetime
from .errors import RingError
from .layouts import TAG_ACTIVITY_MET

DAY_MS = 86_400_000
RESUME_MARGIN_MS = DAY_MS                 # A3: the resume cursor is one day before the newest batch's last record
TZ_FUTURE_LIMIT_MS = 600_000              # D2: a tz entry more than 10 minutes after the server clock is dropped
TZ_PAST_LIMIT_MS = DAY_MS                 # D2: so is one before the ring's created_at_ms less one day
VOLUME_WARNING_RECORDS = 400_000          # amendment 1 A4-1: ten times a normal day
CUTOVER_BOUND_MARGIN_MS = 1_000           # amendment 3 C3-A4: one second after the newest export reading
OWN_CLOCK_TAG = 0x42                      # the session's own clock record; it is not new data (T S)
CLEAN_SKEW_MS = 300_000                   # PKG-7a: a clean time counts only from a phone within 5 min of this clock
RESET_ALLOWED_MS = 30 * 60_000            # amendment 29 8.6: `cli ring allow-reset` allows one reset within 30 min,
RESET_REPORT_MS = DAY_MS                  # and its report is accepted up to 24 hours after the permission was issued
# The report's window is not stored: ring.service computes it at check time from the stored end, as
# until - RESET_ALLOWED_MS + RESET_REPORT_MS. A change to RESET_ALLOWED_MS (or RESET_REPORT_MS) in a later version
# therefore also shifts the windows of permissions already issued.
# Amendment 29 7.1: the permission, the reset record and the repair device (ring_device's six reset columns).
RESET_COLUMNS = ("reset_allowed_until_ms", "reset_allowed_device_id", "reset_allowed_to_device_id", "reset_at_ms",
                 "reset_device_id", "repair_device_id")

SERIAL_RE = re.compile(r"[A-Za-z0-9]{1,32}")
ATTRIBUTES = ("hardware_id", "firmware", "bootloader", "api")
_ATTRIBUTE_COLUMNS = {"hardware_id": "hardware_id", "firmware": "firmware_version",
                      "bootloader": "bootloader_version", "api": "api_version"}
_EXPORT_READING_TABLES = ("heart_rate", "temperature")           # the readings the cutover bound looks at
_RING_READING_TABLES = ("heart_rate", "temperature", "ring_battery", "ring_activity_5min", "ring_met_5min")
_EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)
_ONE_MS = timedelta(milliseconds=1)

_INSERT_RECORD = (
    "INSERT INTO ring_record (ring_id, tag, ring_ms, body, ctl, flags, batch_pk, seq) VALUES (?,?,?,?,?,?,?,?) "
    "ON CONFLICT(ring_id, tag, ring_ms, body) DO NOTHING"
)
# Amendment 14 F-6: the one statement that writes a re-decode request. It can only lower the request.
_REQUEST_REDECODE = (
    "UPDATE ring_decode_state SET pending = 1, "
    "redecode_from_ms = MIN(COALESCE(redecode_from_ms, :x), :x), "
    "redecode_requests = redecode_requests + 1 "
    "WHERE ring_id = :ring"
)


@dataclass(frozen=True)
class IngestResult:
    status: str                # "stored" | "duplicate"
    received: int              # records in the batch
    new: int                   # records this request inserted (0 for a duplicate)
    serial: str
    resume_cursor_ms: int
    records_total: int


class IntervalError(ValueError):
    """
    `set_cutover` or `end_ownership` refused; nothing was changed. `reason` is a fixed identifier and
    the message a fixed text: neither holds a reading. For "before_export_rows", `newest_export` is the
    value the check compared against: the newest export reading's local time, naive, as stored; and
    `suggested_start` a start that check takes (`_start_after_export`), or None.
    """

    def __init__(self, reason: str, newest_export: Optional[datetime] = None,
                 suggested_start: Optional[datetime] = None) -> None:
        super().__init__(INTERVAL_REFUSALS[reason])
        self.reason = reason
        self.newest_export = newest_export
        self.suggested_start = suggested_start


INTERVAL_REFUSALS: Dict[str, str] = {
    "unknown_ring": "This ring is not authorised on this server.",
    "not_registered": "This ring has no start yet: it is not registered.",
    "before_created": "The start cannot be before the time the ring was authorised.",
    "in_future": "The time cannot be in the future.",
    "not_before_end": "The start must be before the ring's end.",
    "overlap": "The new interval would overlap another ring's interval.",
    "before_export_rows": "The start would be before the newest reading imported from Oura.",
    "already_ended": "This ring's ownership has already ended.",
    "not_after_cutover": "The end must be after the ring's start.",
    "decoded_rows_after_end": "The ring has decoded readings after this end.",
}


def clock_ms() -> int:
    """The server clock in Unix milliseconds."""
    return time.time_ns() // 1_000_000


# --- Time zones ------------------------------------------------------------------------------------

def zone_for(name: str, utc_offset_s: int) -> tzinfo:
    """
    The zone of one stored entry (amendment 2 B-E2, amendment 3 C3-A2): by name when the server knows the
    name and can load it, otherwise the entry's fixed offset. ZoneInfo is called only for a known name.
    """
    if wire.known_zone(name):
        try:
            return ZoneInfo(name)
        except Exception:  # the known set is cached; a zone file can vanish
            pass
    return timezone(timedelta(seconds=utc_offset_s))


def _utc(ms: int) -> datetime:
    return _EPOCH + timedelta(milliseconds=ms)


def _zone_changes(conn: sqlite3.Connection, ring_id: int) -> List[Tuple[datetime, tzinfo]]:
    rows = conn.execute(
        "SELECT at_ms, tz_name, utc_offset_s FROM ring_timezone WHERE ring_id = ? ORDER BY at_ms", (ring_id,)
    ).fetchall()
    return [(_utc(at_ms), zone_for(name, offset)) for at_ms, name, offset in rows]


def _to_local(changes: List[Tuple[datetime, tzinfo]], utc_ms: int) -> datetime:
    """
    `utc_ms` as naive local time in the zone the ring's history puts there (before the first entry, the
    first entry's zone; E2). A ring without any entry gets UTC, never this machine's zone.
    """
    if not changes:
        return _utc(utc_ms).replace(tzinfo=None)
    return TimezoneMap(changes).to_local(_utc(utc_ms))


def _local_to_utc_ms(local: datetime, zone: tzinfo) -> int:
    """
    The UTC instant of a naive local time in `zone`: the later of the two readings (fold 0 and fold 1).
    For a time that occurs twice that is its later occurrence; for a time that does not exist it is the
    instant after the gap (amendment 14 A-4), so the result is never before `local`.
    """
    instants = [(local.replace(tzinfo=zone, fold=fold) - _EPOCH) // _ONE_MS for fold in (0, 1)]
    return max(instants)


def _parse_stored(text: Optional[str]) -> Optional[datetime]:
    return None if text is None else datetime.fromisoformat(text)


def _iso_seconds(text: Optional[str]) -> Optional[str]:
    """A stored DateTime text as "YYYY-MM-DDTHH:MM:SS" (A4)."""
    value = _parse_stored(text)
    return None if value is None else value.replace(microsecond=0).isoformat(timespec="seconds")


# --- Lookups ---------------------------------------------------------------------------------------

def _ring_row(conn: sqlite3.Connection, serial: str) -> Optional[Dict[str, Any]]:
    cur = conn.execute(
        "SELECT id, serial, hardware_id, firmware_version, bootloader_version, api_version, created_at_ms, "
        "registered_at_ms, cutover_utc_ms, cutover_at, cutover_clamped_from_ms, end_utc_ms, end_at, "
        "battery_percent, battery_at_ms, clean_before_ms, " + ", ".join(RESET_COLUMNS) +
        " FROM ring_device WHERE serial = ?", (serial,))
    row = cur.fetchone()
    if row is None:
        return None
    return dict(zip([c[0] for c in cur.description], row))


def ring_id_of(conn: sqlite3.Connection, serial: str) -> Optional[int]:
    """The id of an authorised serial, else None."""
    row = conn.execute("SELECT id FROM ring_device WHERE serial = ?", (serial,)).fetchone()
    return None if row is None else row[0]


def serials(conn: sqlite3.Connection) -> List[str]:
    """Every authorised serial, in the order the rings were authorised."""
    return [row[0] for row in conn.execute("SELECT serial FROM ring_device ORDER BY id")]


def _resume_cursor_ms(conn: sqlite3.Connection, ring_id: int) -> int:
    """A3: from stored rows only: the ring's batch with the greatest id that has records."""
    row = conn.execute(
        "SELECT max_ring_ms FROM ring_upload_batch WHERE ring_id = ? AND record_count > 0 ORDER BY id DESC LIMIT 1",
        (ring_id,)).fetchone()
    if row is None or row[0] is None:
        return 0
    return max(0, row[0] - RESUME_MARGIN_MS)


def _records_total(conn: sqlite3.Connection, ring_id: int) -> int:
    return conn.execute("SELECT COALESCE(SUM(new_count), 0) FROM ring_upload_batch WHERE ring_id = ?",
                        (ring_id,)).fetchone()[0]


# Amendment 19 section 2 (T S): the newest of the ring's batches by id that inserted a record other than
# the session's own clock record. A record row names the batch that inserted it (`batch_pk`; a re-sent
# record keeps its first batch), so "inserted" is "some ring_record row has batch_pk = this batch". The
# batches are walked newest first through ix_ring_batch_ring and each one is probed through
# ix_ring_record_batch.
_LAST_NEW_RECORDS_SQL = (
    "SELECT b.received_at_ms FROM ring_upload_batch AS b WHERE b.ring_id = ? AND EXISTS ("
    "SELECT 1 FROM ring_record AS r WHERE r.batch_pk = b.id AND r.tag != ?) ORDER BY b.id DESC LIMIT 1"
)


def _last_new_records_received_ms(conn: sqlite3.Connection, ring_id: int) -> Optional[int]:
    """
    `last_new_records_received_ms` (T S): the `received_at_ms` of the newest batch **by id** among this
    ring's batches that inserted at least one record with a tag other than 0x42; None when there is none.
    By id, not by time, so a time stamped by a wrong server clock is replaced by the next such batch.
    """
    row = conn.execute(_LAST_NEW_RECORDS_SQL, (ring_id, OWN_CLOCK_TAG)).fetchone()
    return None if row is None else row[0]


def _newest_export_reading(conn: sqlite3.Connection) -> Optional[datetime]:
    """The newest timestamp among heart_rate and temperature rows that no ring owns (local, naive)."""
    newest: Optional[datetime] = None
    for table in _EXPORT_READING_TABLES:
        row = conn.execute(
            f"SELECT timestamp FROM {table} WHERE ring_id IS NULL ORDER BY timestamp DESC LIMIT 1").fetchone()
        value = _parse_stored(row[0]) if row is not None else None
        if value is not None and (newest is None or value > newest):
            newest = value
    return newest


def _before_export(conn: sqlite3.Connection, changes: List[Tuple[datetime, tzinfo]], utc_ms: int) -> Optional[datetime]:
    """set_cutover's export check: the newest export reading when the ring's local time at `utc_ms` is before it."""
    newest = _newest_export_reading(conn)
    return newest if newest is not None and _to_local(changes, utc_ms) < newest else None


def _start_after_export(conn: sqlite3.Connection, changes: List[Tuple[datetime, tzinfo]], newest: datetime,
                        now_ms: int) -> Optional[datetime]:
    """
    A start `_before_export` lets through, as an aware time in the ring's zone there, or None: `newest` up to the
    whole second, read in each zone of the ring's log with the offset from before a change (fold 0: in a DST gap
    the instant after the gap, in a repeated hour its first occurrence, whose local time is already past the
    reading's), and the earliest of those the check takes that is not after `now_ms` (set_cutover's in_future
    rule). Not always the earliest start the check takes: with a zone change between them, a time no zone's
    reading of `newest` gives can pass too.
    """
    local = newest.replace(microsecond=0)
    if local < newest:
        local += timedelta(seconds=1)
    zones = [zone for _, zone in changes] or [timezone.utc]
    for utc_ms in sorted({(local.replace(tzinfo=zone) - _EPOCH) // _ONE_MS for zone in zones}):
        if utc_ms <= now_ms and _before_export(conn, changes, utc_ms) is None:
            ring_local = _to_local(changes, utc_ms)
            return ring_local.replace(tzinfo=timezone(ring_local - _utc(utc_ms).replace(tzinfo=None)))
    return None


# --- Authorising and registering -------------------------------------------------------------------

def authorise_ring(conn: sqlite3.Connection, serial: str, now_ms: int) -> int:
    """
    The id of the ring with this serial, creating the row (created_at_ms = now_ms) when there is none.
    Idempotent: an existing row is not touched. ValueError for a serial outside ^[A-Za-z0-9]{1,32}$.
    """
    if not isinstance(serial, str) or not SERIAL_RE.fullmatch(serial):
        raise ValueError("a serial is 1 to 32 letters and digits")
    conn.execute("INSERT INTO ring_device (serial, created_at_ms) VALUES (?, ?) ON CONFLICT(serial) DO NOTHING",
                 (serial, now_ms))
    return conn.execute("SELECT id FROM ring_device WHERE serial = ?", (serial,)).fetchone()[0]


def _update_attributes(conn: sqlite3.Connection, ring_id: int, attrs: Dict[str, Any]) -> None:
    """Sets the device attributes that are given; a null or missing one never erases a stored value."""
    for key in ATTRIBUTES:
        value = attrs.get(key)
        if value is not None:
            conn.execute(f"UPDATE ring_device SET {_ATTRIBUTE_COLUMNS[key]} = ? WHERE id = ?", (value, ring_id))


def _take_clean_before(conn: sqlite3.Connection, ring: Dict[str, Any], clean_before_ms: Optional[int],
                       phone_now_ms: Optional[int], now_ms: int, device_id: str) -> None:
    """
    Stores the phone's clean time (PKG-7a, rule CLEAN) when its clock is within CLEAN_SKEW_MS of the server's and
    the time has passed; otherwise nothing changes, without an error. A stored one never moves, except while a reset
    is recorded: then only the device the record names to set the ring up again may store one, replacing any, and no
    later than the record plus CLEAN_SKEW_MS. A late clean time could let a later reset erase records the server
    never got.
    """
    if clean_before_ms is None or phone_now_ms is None:
        return
    reset_at_ms = ring["reset_at_ms"]
    if reset_at_ms is None:
        if ring["clean_before_ms"] is not None:
            return
        latest_ms = now_ms
    else:
        if ring["repair_device_id"] != device_id:
            return
        latest_ms = min(now_ms, reset_at_ms + CLEAN_SKEW_MS)
    if abs(phone_now_ms - now_ms) <= CLEAN_SKEW_MS and clean_before_ms <= latest_ms:
        conn.execute("UPDATE ring_device SET clean_before_ms = ? WHERE id = ?", (clean_before_ms, ring["id"]))


def register_ring(conn: sqlite3.Connection, serial: str, attrs: dict, tz: str, now_ms: int,
                  verified_at_ms: Optional[int] = None, *, utc_offset_s: Optional[int] = None,
                  device_id: str = "server", start_hint_ms: Optional[int] = None,
                  clean_before_ms: Optional[int] = None, phone_now_ms: Optional[int] = None) -> None:
    """
    Registration (A4, rule 4 as replaced by amendment 3 C3-A4, amendment 14 A-4 and amendment 29 6.1).

    1. The serial must be authorised: RingError 403 ring_not_authorised.
    2. A ring that already has a cutover only gets its device attributes updated; the cutover never moves.
    3. Another ring in state "registered": RingError 409 another_ring_active.
    4. Otherwise the cutover is set from server clocks only:
       c0 = max(min(now, V), E), V = `verified_at_ms` (None: now), E = the greatest end of any other ring;
       c1 = the instant of the newest export reading's local time in the registration's zone, plus 1 s;
       cutover = min(now, max(c0, c1)); `cutover_clamped_from_ms` = c0 when the bound moved it.
       c0 is also never before the ring's `created_at_ms` (D2).
       The phone's `start_hint_ms` takes V's place when created_at_ms <= hint <= now. The caller passes it
       only on a live instance whose key for the serial was never verified (amendment 29 6.1); rules 2
       and 3 come first, so a hint never moves a start and never bypasses the 409.

    `tz` is stored as sent; an unknown name is resolved by `utc_offset_s` (amendment 2 B-E2). The
    `ring_timezone` entry for the zone is stored at the cutover instant, for `device_id`.
    A registration that rules 1 and 3 accept also offers the phone's clean time (`_take_clean_before`).
    """
    ring = _ring_row(conn, serial)
    if ring is None:
        raise RingError(403, "ring_not_authorised")
    ring_id = ring["id"]
    if ring["cutover_utc_ms"] is not None:
        _update_attributes(conn, ring_id, attrs)
        _take_clean_before(conn, ring, clean_before_ms, phone_now_ms, now_ms, device_id)
        return
    if conn.execute("SELECT 1 FROM ring_device WHERE id != ? AND cutover_utc_ms IS NOT NULL AND end_utc_ms IS NULL "
                    "LIMIT 1", (ring_id,)).fetchone() is not None:
        raise RingError(409, "another_ring_active")

    zone = zone_for(tz, utc_offset_s if utc_offset_s is not None else 0)
    verified = now_ms if verified_at_ms is None else verified_at_ms
    if start_hint_ms is not None and ring["created_at_ms"] <= start_hint_ms <= now_ms:
        verified = start_hint_ms
    other_end = conn.execute("SELECT COALESCE(MAX(end_utc_ms), 0) FROM ring_device WHERE id != ?",
                             (ring_id,)).fetchone()[0]
    c0 = max(min(now_ms, verified), other_end, ring["created_at_ms"])
    cutover = c0
    newest = _newest_export_reading(conn)
    if newest is not None:
        cutover = max(c0, _local_to_utc_ms(newest, zone) + CUTOVER_BOUND_MARGIN_MS)
    cutover = min(now_ms, cutover)
    clamped_from = c0 if cutover > c0 else None
    cutover_at = _utc(cutover).astimezone(zone).replace(tzinfo=None)
    offset = utc_offset_s
    if offset is None:
        offset = int(_utc(cutover).astimezone(zone).utcoffset().total_seconds())

    _update_attributes(conn, ring_id, attrs)
    _take_clean_before(conn, ring, clean_before_ms, phone_now_ms, now_ms, device_id)
    conn.execute(
        "UPDATE ring_device SET cutover_utc_ms = ?, cutover_at = ?, cutover_clamped_from_ms = ?, "
        "registered_at_ms = ? WHERE id = ?",
        (cutover, sql_datetime(cutover_at), clamped_from, now_ms, ring_id))
    conn.execute(
        "INSERT OR IGNORE INTO ring_timezone (ring_id, at_ms, tz_name, utc_offset_s, device_id, batch_pk) "
        "VALUES (?, ?, ?, ?, ?, NULL)", (ring_id, cutover, tz, offset, device_id))


# --- Upload ----------------------------------------------------------------------------------------

def _stored_batch(conn: sqlite3.Connection, batch_id: str) -> Optional[Tuple[int, int, str, int, int]]:
    """(id, ring_id, body_sha256, record_count, new_count) of the stored batch with this id."""
    return conn.execute("SELECT id, ring_id, body_sha256, record_count, new_count FROM ring_upload_batch "
                        "WHERE batch_id = ?", (batch_id,)).fetchone()


def _duplicate_or_conflict(conn: sqlite3.Connection, stored: Tuple[int, int, str, int, int], ring: Dict[str, Any],
                           body_sha256: str) -> IngestResult:
    """
    A batch id that is already stored: the same bytes are a duplicate, anything else a conflict (A3). A duplicate
    answers the stored `new`, so a phone that never got the first 200 still learns the batch added records.
    """
    _, stored_ring_id, stored_sha, record_count, new_count = stored
    if stored_sha != body_sha256 or stored_ring_id != ring["id"]:
        raise RingError(409, "batch_conflict")
    return IngestResult(status="duplicate", received=record_count, new=new_count, serial=ring["serial"],
                        resume_cursor_ms=_resume_cursor_ms(conn, ring["id"]),
                        records_total=_records_total(conn, ring["id"]))


def ingest(conn: sqlite3.Connection, device_id: str, body_sha256: str, batch: wire.Batch,
           now_ms: int) -> IngestResult:
    """
    Stores one parsed batch (A1 "Server handling", A3, D1, D2), all inside the caller's transaction:
    the batch row, the records, the time-zone entries, the phone anchor, the battery and the decode-state
    row. RingError 403 ring_not_authorised / ring_not_registered, 409 batch_conflict.

    A `batch_id` that is already stored with the same body hash answers "duplicate" and writes nothing.
    A ring whose ownership has ended is stored like any other: raw data is never refused for being late.
    """
    header = batch.header
    ring = _ring_row(conn, header.ring.serial)
    if ring is None:
        raise RingError(403, "ring_not_authorised")
    if ring["cutover_utc_ms"] is None:
        raise RingError(403, "ring_not_registered")
    ring_id = ring["id"]

    stored = _stored_batch(conn, header.batch_id)
    if stored is not None:
        return _duplicate_or_conflict(conn, stored, ring, body_sha256)

    records = batch.records
    session = header.session
    max_ring_ms = max((r.ring_ms for r in records), default=None)
    try:
        cur = conn.execute(
            "INSERT INTO ring_upload_batch (batch_id, device_id, ring_id, session_id, session_seq, final, "
            "captured_at_ms, received_at_ms, record_count, new_count, max_ring_ms, body_sha256, cursor_start_ms, "
            "cursor_end_ms, header) VALUES (?,?,?,?,?,?,?,?,?,0,?,?,?,?,?)",
            (header.batch_id, device_id, ring_id, session.id, session.seq, int(session.final),
             session.captured_at_ms, now_ms, len(records), max_ring_ms, body_sha256, session.cursor_start_ms,
             session.cursor_end_ms, batch.header_json.decode("utf-8")))
    except sqlite3.IntegrityError:
        # A3: a unique-index conflict on batch_id is handled like the check above, after re-reading the
        # stored row. Nothing has been written yet, so there is nothing to undo.
        stored = _stored_batch(conn, header.batch_id)
        if stored is None:
            raise
        return _duplicate_or_conflict(conn, stored, ring, body_sha256)
    batch_pk = cur.lastrowid

    new = 0
    if records:
        # executemany: 8192 rows x 8 values in one statement would pass SQLite's bound-parameter limit (D2).
        before = conn.total_changes
        conn.executemany(_INSERT_RECORD, ((ring_id, r.tag, r.ring_ms, r.body, r.ctl, r.flags, batch_pk, seq)
                                          for seq, r in enumerate(records)))
        new = conn.total_changes - before
        conn.execute("UPDATE ring_upload_batch SET new_count = ? WHERE id = ?", (new, batch_pk))

    earliest, latest = ring["created_at_ms"] - TZ_PAST_LIMIT_MS, now_ms + TZ_FUTURE_LIMIT_MS
    for entry in header.tz_log:
        if earliest <= entry.at_ms <= latest:  # others are dropped; the batch is still accepted (D2)
            conn.execute(
                "INSERT OR IGNORE INTO ring_timezone (ring_id, at_ms, tz_name, utc_offset_s, device_id, batch_pk) "
                "VALUES (?,?,?,?,?,?)", (ring_id, entry.at_ms, entry.tz, entry.utc_offset_s, device_id, batch_pk))

    if header.anchor is not None:
        conn.execute("INSERT OR IGNORE INTO ring_phone_anchor (ring_id, batch_pk, ring_ms, unix_ms) VALUES (?,?,?,?)",
                     (ring_id, batch_pk, header.anchor.ring_ms, header.anchor.unix_ms))

    if header.battery is not None:
        # A4: only a newer reading replaces the stored one.
        conn.execute(
            "UPDATE ring_device SET battery_percent = ?, battery_at_ms = ? "
            "WHERE id = ? AND (battery_at_ms IS NULL OR battery_at_ms < ?)",
            (header.battery.percent, header.battery.at_ms, ring_id, header.battery.at_ms))

    # D1: created with version 0 and pending; otherwise only marked pending. The decoder is not imported.
    conn.execute("INSERT INTO ring_decode_state (ring_id, decoder_version, pending) VALUES (?, 0, 1) "
                 "ON CONFLICT(ring_id) DO UPDATE SET pending = 1", (ring_id,))

    return IngestResult(status="stored", received=len(records), new=new, serial=ring["serial"],
                        resume_cursor_ms=_resume_cursor_ms(conn, ring_id),
                        records_total=_records_total(conn, ring_id))


# --- Re-decode requests and interval changes -------------------------------------------------------

def request_redecode(conn: sqlite3.Connection, ring_id: int, from_utc_ms: int) -> None:
    """
    Asks for a re-decode from `from_utc_ms` (amendment 14 F-6): marks the ring pending, lowers
    `redecode_from_ms` to the value when it is higher or unset, never raises it, and counts the request.
    A ring that has no decode-state row has never stored a batch: there is nothing to decode again, and
    its first upload creates the row as "never decoded".
    """
    conn.execute(_REQUEST_REDECODE, {"x": from_utc_ms, "ring": ring_id})


def _clear_failed_chunks(conn: sqlite3.Connection, ring_id: int) -> None:
    conn.execute("UPDATE ring_decode_state SET failed_chunks = '{}' WHERE ring_id = ?", (ring_id,))


def set_cutover(conn: sqlite3.Connection, serial: str, new_utc_ms: int, now_ms: int, *,
                allow_overlap: bool = False) -> None:
    """
    Moves a ring's start (D2; amendment 1 D2-3; amendment 3 C3-D2, C3-A4). All of these must hold, else
    IntervalError and nothing changes: the ring has a cutover; created_at_ms <= new <= now; new is before
    the ring's end when it has one; the new interval overlaps no other ring's; and, unless
    `allow_overlap`, the new start's local time is not before the newest export heart-rate or
    temperature reading. Then: the cutover and its local form, `cutover_clamped_from_ms` cleared,
    `failed_chunks` emptied, and one re-decode request from the earlier of the old and the new start.
    """
    ring = _ring_row(conn, serial)
    if ring is None:
        raise IntervalError("unknown_ring")
    ring_id, old = ring["id"], ring["cutover_utc_ms"]
    if old is None:
        raise IntervalError("not_registered")
    if new_utc_ms < ring["created_at_ms"]:
        raise IntervalError("before_created")
    if new_utc_ms > now_ms:
        raise IntervalError("in_future")
    end = ring["end_utc_ms"]
    if end is not None and new_utc_ms >= end:
        raise IntervalError("not_before_end")
    for (other_id,) in conn.execute("SELECT id FROM ring_device WHERE id != ? AND cutover_utc_ms IS NOT NULL",
                                    (ring_id,)).fetchall():
        other_start, other_end = intervals.ring_interval(conn, other_id)
        if (other_end is None or new_utc_ms < other_end) and (end is None or other_start < end):
            raise IntervalError("overlap")
    changes = _zone_changes(conn, ring_id)
    new_local = _to_local(changes, new_utc_ms)
    newest = None if allow_overlap else _before_export(conn, changes, new_utc_ms)
    if newest is not None:
        raise IntervalError("before_export_rows", newest_export=newest,
                            suggested_start=_start_after_export(conn, changes, newest, now_ms))

    conn.execute("UPDATE ring_device SET cutover_utc_ms = ?, cutover_at = ?, cutover_clamped_from_ms = NULL "
                 "WHERE id = ?", (new_utc_ms, sql_datetime(new_local), ring_id))
    _clear_failed_chunks(conn, ring_id)
    request_redecode(conn, ring_id, min(old, new_utc_ms))


def _has_decoded_rows_from(conn: sqlite3.Connection, ring_id: int, serial: str, local: datetime) -> bool:
    """
    True when the ring has a decoded reading at or after `local`, or a session that reaches past it: a
    session that straddles the new end is not written again after it (amendment 10 F-5 rule 7), so it
    counts as a decoded row after the end.
    """
    bound = sql_datetime(local)
    for table in _RING_READING_TABLES:
        if conn.execute(f"SELECT 1 FROM {table} WHERE ring_id = ? AND timestamp >= ? LIMIT 1",
                        (ring_id, bound)).fetchone() is not None:
            return True
    prefix = f"ring-{serial}-"  # exact and case-sensitive, never LIKE (amendment 1 D1-1)
    return conn.execute(
        "SELECT 1 FROM sleep_session WHERE substr(id, 1, ?) = ? AND (bedtime_start >= ? OR bedtime_end > ?) LIMIT 1",
        (len(prefix), prefix, bound, bound)).fetchone() is not None


def end_ownership(conn: sqlite3.Connection, serial: str, end_utc_ms: int, now_ms: int, force: bool) -> None:
    """
    Ends a ring's interval (D2; amendment 1 D2-3). All of these must hold, else IntervalError and nothing
    changes: the ring has a cutover and no end; cutover < end <= now; and, without `force`, the ring has
    no decoded row at or after the end. Then: the end and its local form, `failed_chunks` emptied, and
    one re-decode request from the cutover (the earlier of "no end" and the new end, amendment 14 F-6).
    An ended interval cannot be reopened.
    """
    ring = _ring_row(conn, serial)
    if ring is None:
        raise IntervalError("unknown_ring")
    ring_id, cutover = ring["id"], ring["cutover_utc_ms"]
    if cutover is None:
        raise IntervalError("not_registered")
    if ring["end_utc_ms"] is not None:
        raise IntervalError("already_ended")
    if end_utc_ms <= cutover:
        raise IntervalError("not_after_cutover")
    if end_utc_ms > now_ms:
        raise IntervalError("in_future")
    end_local = _to_local(_zone_changes(conn, ring_id), end_utc_ms)
    if not force and _has_decoded_rows_from(conn, ring_id, serial, end_local):
        raise IntervalError("decoded_rows_after_end")

    conn.execute("UPDATE ring_device SET end_utc_ms = ?, end_at = ? WHERE id = ?",
                 (end_utc_ms, sql_datetime(end_local), ring_id))
    _clear_failed_chunks(conn, ring_id)
    request_redecode(conn, ring_id, min(cutover, end_utc_ms))


# --- The reset permission and record (amendment 29 sections 7.1 and 8.6) -----------------------------
#
# The checks are the callers': ring.service for the device's report, withdrawal, escrow and promotion,
# cli.py for the owner's allow-reset and mark-reset. These only read and write the six columns.

def _state(ring: Dict[str, Any]) -> str:
    if ring["cutover_utc_ms"] is None:
        return "authorised"
    return "registered" if ring["end_utc_ms"] is None else "ended"


def reset_state(conn: sqlite3.Connection, serial: str) -> Optional[Dict[str, Any]]:
    """The ring's state ("authorised", "registered" or "ended") and its six reset columns; None when not authorised."""
    ring = _ring_row(conn, serial)
    if ring is None:
        return None
    return {"state": _state(ring), **{name: ring[name] for name in RESET_COLUMNS}}


def allow_reset(conn: sqlite3.Connection, serial: str, device_id: str, to_device_id: str, now_ms: int) -> int:
    """The permission for one reset sent by `device_id`, replacing any earlier one; returns its end."""
    until = now_ms + RESET_ALLOWED_MS
    conn.execute("UPDATE ring_device SET reset_allowed_until_ms = ?, reset_allowed_device_id = ?, "
                 "reset_allowed_to_device_id = ? WHERE serial = ?", (until, device_id, to_device_id, serial))
    return until


def record_reset(conn: sqlite3.Connection, serial: str, device_id: str, repair_device_id: str, now_ms: int) -> None:
    """The reset record (by a device's report, or "cli"), bound to `repair_device_id`; any permission is consumed."""
    conn.execute("UPDATE ring_device SET reset_at_ms = ?, reset_device_id = ?, repair_device_id = ?, "
                 "reset_allowed_until_ms = NULL, reset_allowed_device_id = NULL, reset_allowed_to_device_id = NULL "
                 "WHERE serial = ?", (now_ms, device_id, repair_device_id, serial))


def mark_reset(conn: sqlite3.Connection, serial: str, repair_device_id: str, now_ms: int) -> None:
    """
    `cli ring mark-reset`: the record made by "cli", bound to `repair_device_id`. The ring was reset outside the
    controlled path, so an open permission is consumed as a report consumes it: a later report cannot bring back a
    record the owner cleared.
    """
    record_reset(conn, serial, devices.RESERVED_NAME, repair_device_id, now_ms)


def clear_reset(conn: sqlite3.Connection, serial: str) -> bool:
    """Clears the record and its binding (promotion; `mark-reset --clear`). True when one stood."""
    cur = conn.execute("UPDATE ring_device SET reset_at_ms = NULL, reset_device_id = NULL, repair_device_id = NULL "
                       "WHERE serial = ? AND reset_at_ms IS NOT NULL", (serial,))
    return cur.rowcount > 0


def withdraw_reset(conn: sqlite3.Connection, serial: str, device_id: str) -> bool:
    """
    `DELETE rings/{serial}/reset`: closes a permission bound to `device_id` and withdraws a record `device_id`
    reported. Nothing made for another device or by the CLI is touched. True when anything changed.
    """
    closed = conn.execute("UPDATE ring_device SET reset_allowed_until_ms = NULL, reset_allowed_device_id = NULL, "
                          "reset_allowed_to_device_id = NULL WHERE serial = ? AND reset_allowed_device_id = ?",
                          (serial, device_id)).rowcount
    withdrawn = conn.execute("UPDATE ring_device SET reset_at_ms = NULL, reset_device_id = NULL, "
                             "repair_device_id = NULL WHERE serial = ? AND reset_device_id = ?",
                             (serial, device_id)).rowcount
    return closed + withdrawn > 0


# --- The ring object -------------------------------------------------------------------------------

def device_name(device_id: str) -> str:
    """The name of a device in ring_devices.json; the id itself when it is not listed or unreadable."""
    try:
        for device in devices.list_devices():
            if device["id"] == device_id:
                return device["name"]
    except devices.DeviceError:
        pass
    return device_id


def _records_24h(conn: sqlite3.Connection, ring_id: int, now_ms: int) -> int:
    """Amendment 1 A4-1: walk the batches newest first and stop at the first one older than 24 hours."""
    total = 0
    cur = conn.execute("SELECT received_at_ms, record_count FROM ring_upload_batch WHERE ring_id = ? "
                       "ORDER BY id DESC", (ring_id,))
    for received_at_ms, record_count in cur:
        if received_at_ms < now_ms - DAY_MS:
            break
        total += record_count
    return total


def _export_rows_after_cutover(conn: sqlite3.Connection, ring: Dict[str, Any]) -> int:
    """
    Amendment 15 A-4: heart_rate and temperature rows with a null ring_id whose stored timestamp is after
    `cutover_at` and, when the ring has an end, before `end_at`. Stored local timestamps are compared, so
    inside a repeated hour the count can be off by that hour's readings (the stated limit).
    """
    if ring["cutover_at"] is None:
        return 0
    total = 0
    for table in _EXPORT_READING_TABLES:
        sql, args = f"SELECT COUNT(*) FROM {table} WHERE ring_id IS NULL AND timestamp > ?", [ring["cutover_at"]]
        if ring["end_at"] is not None:
            sql, args = sql + " AND timestamp < ?", args + [ring["end_at"]]
        total += conn.execute(sql, args).fetchone()[0]
    return total


def _last_record_local(conn: sqlite3.Connection, ring_id: int) -> Optional[str]:
    """`last_record_local` (A4): the newest heart_rate timestamp carrying this ring's id; None when it has none."""
    row = conn.execute("SELECT timestamp FROM heart_rate WHERE ring_id = ? ORDER BY timestamp DESC LIMIT 1",
                       (ring_id,)).fetchone()
    return None if row is None else _iso_seconds(row[0])


def _decode_object(conn: sqlite3.Connection, ring_id: int) -> Dict[str, Any]:
    cur = conn.execute(
        "SELECT decoder_version, pending, last_ok_at_ms, last_error, undated_records, outside_interval_records, "
        "approx_dated_records, ambiguous_records, collided_rows, failed_chunks, undated_windows, far_windows, "
        "dropped_anchors FROM ring_decode_state WHERE ring_id = ?", (ring_id,))
    row = cur.fetchone()
    state = dict(zip([c[0] for c in cur.description], row)) if row is not None else {}
    try:
        failed_chunks = sorted(json.loads(state.get("failed_chunks") or "{}"))
    except (ValueError, TypeError):
        failed_chunks = []
    failed_records, failed_met_records = conn.execute(
        "SELECT COUNT(*), COALESCE(SUM(r.tag = ?), 0) FROM ring_decode_error e "
        "JOIN ring_record r ON r.id = e.record_id WHERE r.ring_id = ?", (TAG_ACTIVITY_MET, ring_id)).fetchone()
    return {
        "version": state.get("decoder_version", 0),
        "pending": bool(state.get("pending", 0)),
        "last_ok_at_ms": state.get("last_ok_at_ms"),
        "last_error": state.get("last_error"),
        "undated_records": state.get("undated_records", 0),
        "outside_interval_records": state.get("outside_interval_records", 0),
        "approx_dated_records": state.get("approx_dated_records", 0),
        "ambiguous_records": state.get("ambiguous_records", 0),
        "collided_rows": state.get("collided_rows", 0),
        "failed_records": failed_records,
        "failed_met_records": failed_met_records,
        "failed_chunks": [str(day) for day in failed_chunks],
        "undated_windows": state.get("undated_windows", 0),
        "far_windows": state.get("far_windows", 0),
        "dropped_anchors": state.get("dropped_anchors", 0),
    }


def _last_upload_row(conn: sqlite3.Connection, ring_id: int) -> Optional[tuple]:
    """(received_at_ms, device_id, record_count) of the ring's newest batch by id; None when it has none."""
    return conn.execute("SELECT received_at_ms, device_id, record_count FROM ring_upload_batch WHERE ring_id = ? "
                        "ORDER BY id DESC LIMIT 1", (ring_id,)).fetchone()


def freshness(conn: sqlite3.Connection) -> List[dict]:
    """
    For each authorised ring, in the order of `serials`: `last_upload_at_ms` and `last_record_local`, the
    values ring_object serves as last_upload.at_ms and last_record_local. Nothing else: no serial, no device
    name (so ring_devices.json is not read) and no key.
    """
    out = []
    for (ring_id,) in conn.execute("SELECT id FROM ring_device ORDER BY id").fetchall():
        last = _last_upload_row(conn, ring_id)
        out.append({"last_upload_at_ms": last[0] if last else None,
                    "last_record_local": _last_record_local(conn, ring_id)})
    return out


def ring_object(conn: sqlite3.Connection, serial: str, *, now_ms: Optional[int] = None) -> Optional[dict]:
    """
    The ring object of A4 (as extended by amendments 1, 3, 10, 14 and 15) without its `key` block, or
    None when the serial is not authorised. It holds counts, times and states, never a reading value.
    `now_ms` (default: the server clock) bounds `records_24h`. `last_new_records_received_ms` is the field
    behind the card's 36-hour warning (amendment 19 section 2); `last_record_local` stays a displayed fact
    only. `last_record_utc_ms` is withdrawn and not served (amendment 17 section S). The reset permission
    and record (amendment 29 section 7.1) are served as stored, devices by name, the same for every caller.
    `clean_before_ms` is served with the server's clock, so a phone can judge its own before adopting it (PKG-7a).
    """
    ring = _ring_row(conn, serial)
    if ring is None:
        return None
    ring_id = ring["id"]
    current_ms = clock_ms() if now_ms is None else now_ms

    def name(device_id: Optional[str]) -> Optional[str]:
        return None if device_id is None else device_name(device_id)

    state = _state(ring)
    battery = None
    if ring["battery_percent"] is not None and ring["battery_at_ms"] is not None:
        battery = {"percent": ring["battery_percent"], "at_ms": ring["battery_at_ms"]}
    last = _last_upload_row(conn, ring_id)
    last_upload = None
    if last is not None:
        last_upload = {"at_ms": last[0], "device": device_name(last[1]), "records": last[2]}
    records_24h = _records_24h(conn, ring_id, current_ms)

    return {
        "serial": ring["serial"],
        "hardware_id": ring["hardware_id"],
        "firmware": ring["firmware_version"],
        "state": state,
        "registered_at_ms": ring["registered_at_ms"],
        "cutover_at": _iso_seconds(ring["cutover_at"]),
        "cutover_utc_ms": ring["cutover_utc_ms"],
        "cutover_clamped_from_ms": ring["cutover_clamped_from_ms"],
        "end_at": _iso_seconds(ring["end_at"]),
        "end_utc_ms": ring["end_utc_ms"],
        "battery": battery,
        "records_total": _records_total(conn, ring_id),
        "resume_cursor_ms": _resume_cursor_ms(conn, ring_id),
        "last_upload": last_upload,
        "last_new_records_received_ms": _last_new_records_received_ms(conn, ring_id),
        "last_record_local": _last_record_local(conn, ring_id),
        "records_24h": records_24h,
        "volume_warning": records_24h > VOLUME_WARNING_RECORDS,
        "export_rows_after_cutover": _export_rows_after_cutover(conn, ring),
        "decode": _decode_object(conn, ring_id),
        "reset_at_ms": ring["reset_at_ms"],
        "reset_device": name(ring["reset_device_id"]),
        "repair_device": name(ring["repair_device_id"]),
        "reset_allowed_until_ms": ring["reset_allowed_until_ms"],
        "reset_allowed_device": name(ring["reset_allowed_device_id"]),
        "reset_allowed_to_device": name(ring["reset_allowed_to_device_id"]),
        "clean_before_ms": ring["clean_before_ms"],
        "server_now_ms": current_ms,
    }
