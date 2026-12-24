"""
The decode run (design v3, section F3): raw ring records to the rows of heart_rate, temperature, ring_battery and
sleep_session, incrementally after each upload, so that the rows always equal a decode from scratch.

    run_decode(ring_id, now_ms) -> DecodeReport          one run, in a worker thread
    decode_loop()                                        the 30-second loop main.py starts (when a role is set)

Specification. v3 F3 as changed by: amendment 1 F3-1 (the chunk grid), F3-3 (lock stops), E2-1 (determinism);
amendment 2 B-E2 (unknown zone names) and B-F3 (steps 5c and 5d); amendment 3 C3-A2 (`ZoneInfo` only for a known
name), C3-F2 (the dirty point, which replaces a1 F3-2) and C3-F4; amendment 4 N7 (what `collided_rows` counts) and
N8 as corrected by amendment 10 F-7 (how `derive` is called); amendment 10 F-2 (re-emit from three days before),
F-3 (0x76 loaded two days each side), F-4 (`undated_windows`), F-5 (the interval guard), N16-1 (never without the
import guard), N16-2 (`intervals.ring_interval`); amendment 14 F-2 (the time-zone clause; the zone data version),
F-6 (re-decode requests are counted), F-7 (`stopped_on_interval`), P-2 (`far_windows`), P-4
(`IMPORT_GUARDS_RING_ROWS`); amendment 15 F-2 parts 1 to 4; amendment 16 F-2 rule (c); amendment 17 F-2 rules
(a) and (b) of the end of the re-emit range, with amendment 19 F-2 (the cap's vector, the one-bin limit).

The steps of one run, as built here:

1. Read the state row (Q = `redecode_from_ms`, N0 = `redecode_requests`), the ring's interval I and B, the greatest
   batch id of the ring. Everything read from the raw store is limited to `batch_pk <= B`, and so are the
   time-zone entries (an entry of a later batch is read by the next run, which sees that batch as new).
2. T_old = the segment table of the anchors of batches `<= last_batch_pk`, T_new = of all anchors up to B;
   `clock.diff` classes the change as same, local or full.
3. "Everything" (dirty_from = the earlier of the cutover and Q, never before the ring's `created_at_ms`) when the
   decoder version differs, Q is set, the
   change is full, a new batch brought a time-zone entry earlier than every entry stored before or dated at or
   before the cutover, or the zone data version changed. Otherwise the examined set (records of new batches;
   insert ranges; the batches an append can reach; every 0x76 record on a local change) is dated under both
   tables, one record at a time, and dirty_from is the smallest time, old or new (for a 0x76 record also its old
   and new bounds, read as below), of a record whose result differs; then the minimum with every time-zone entry
   a new batch brought.
4. Record counters: recounted in a paged pass on "everything", otherwise adjusted by each examined record.
5. Re-emit every chunk from the one holding the UTC date of dirty_from less three days to the one holding the latest
   of (a) the greatest local date of a dated record inside I, plus one day; (b) for each 0x76 record dated inside I
   whose converted window is 20 minutes to 20 hours long, the local date of its window's end, at most its own local
   date plus two days; (c) the newest row of this ring in the reading tables or among its sessions. Each chunk:
   load (one day each side, two for 0x76), decode, derive over the whole widened window with I, keep the rows
   whose local timestamp (sessions: `day`) is in the chunk, then under the data-write lock and in one
   `BEGIN IMMEDIATE` transaction re-read I, delete this ring's rows of the chunk and insert the new ones (and, in
   a run with new batches, request a re-decode from the cutover, as below).
6. One transaction: `last_batch_pk = B`, the counters, the version, the zone data version; Q cleared only when no
   request arrived during the run; the error rows of records not dated inside I deleted.

Readings of the text where it leaves room, and the choice made here (each is one function or constant):

- "Dated records" and the record counters cover the tags `layouts.decode_record` reads (`layouts.DECODED_TAGS`),
  0x72, 0x60 and 0x50 left out of the counters (UNCOUNTED_TAGS); other tags are stored raw and never loaded.
  `approx_dated_records` and `ambiguous_records` count every dated record, inside the interval or not;
  `undated_windows` and `far_windows` count only 0x76 records that are dated inside the interval and decode
  (a10 F-4, X P-2).
- Rule (a) needs the greatest local date, which after a westward zone change of more than a day is not the date of
  the newest record. It is found by locating the newest dated record inside I (windows of two days, walking back
  from the newest seen time plus ten minutes, which bounds every date by rule 1 of the clock) and then taking the
  greatest local date over the two days before it: an older record cannot have a later local date, because two
  zone offsets differ by at most 26 hours.
- The chunk grid starts at G, the local date of `cutover_utc_ms` under the run's zone map. That is how a time-zone
  entry at or before the cutover moves the grid (amendment 15 F-2 part 1), which forces "everything".
- A chunk's widened window is in local dates; records are found through each segment's `ring_ms` range of that
  window taken 14 hours wider on each side, then dated precisely and kept when their local time is inside it.
- When "everything" resets `collided_by_chunk`, the entries of failed chunks that this run skips (their retry is
  not due) are kept: those chunks keep their rows, so their counts stay true and `collided_rows` stays the sum.
- A changed zone data version (amendment 14 F-2) also empties `ZoneInfo`'s cache before the run builds its zone
  map: a process that loaded a zone before the system's zone data was updated would otherwise re-decode everything
  with the old rules and record the new version, and no later run would correct the rows.
- A run that fails outside a chunk records the failure and re-raises; `decode_loop` logs the class name. A run
  stopped by a lock reports the chunks it wrote before the stop.
- A 0x76 record whose result differs (amendment 15 F-2 part 3) adds its old and new date only when the two differ,
  and the bounds only of a window derive keeps (20 minutes to 20 hours). A window derive drops feeds no row; with
  equal dates the same chunks load the record and only its window's rows change, all of them at or after the
  window's start less 21 hours (a 20-hour merge chain and a 60-minute gap), which the three days of step 5 cover.
  Without this, a window above the newest anchor (a corrupt end field, or a start 400 days on), whose bounds move
  by up to a second with each upload of real anchors, re-emitted from its record's date on every run (review r1).
- A run with new batches writes, in its reset's transaction and in each chunk's, `redecode_from_ms = the cutover`
  when it is unset; step 6 clears it unless a request came during the run (amendment 14 F-6). v3:869 says a stopped
  run's successor starts again from the same dirty_from, but a batch stored in between can hide a row the stopped
  run wrote from a record of a batch it never marked decoded (a later anchor leaves that record undated: no result
  before or after), and a full clock change need not stay full once more anchors arrive, while the reset has
  emptied `collided_by_chunk` (review r2). So a run that stops after its reset or a chunk, by a kill, a lock or a
  failure, is followed by "everything". A run without new batches writes none: a version, a request or a zone data
  version that made it "everything" is still there for the next run, and its chunks hold no undecoded batch.
- After a run, `ring_decode_error` holds the corrupt records dated inside I: step 6 deletes the rows of records now
  undated or dated outside it. A chunk also loads records just outside I, and the run after a later cutover starts
  again from the old one, so the rows of every loaded record would depend on the history (review r3). A chunk
  therefore writes error rows only for records dated inside I: an incremental run's sweep dates only the records
  it re-dated, and would keep a row a chunk wrote for an unchanged record outside I (heavy audit server-1).
- Records are read whole, ids first and then a page at a time, never through a cursor left open while they are
  dated: with a rollback journal an open read holds a shared lock and every other writer's COMMIT waits for it.
- a4 N8 point 5's span check (a 0x5d or 0x75 record spanning more than a day) fails the chunk, as v3:863 says for
  an exception in a chunk. It cannot fire on stored data (a10 F-7) and guards a later change of the layouts.

Known limits (amendment 15 "Known limits", G-1 of the generator; amendment 17 section 2; amendment 19 F-2):
records written just before a stalled counter are dated late; a session's heart-rate series can hold fewer pairs
than one decode over everything when a zone change of 6 hours or more lies in or next to a long window; a 5-minute
bin containing a zone change of more than 24 hours, in either direction, can lose its heart_rate row. Labels near a
chunk edge can depend on the grid when `far_windows` is above zero. None of these touches the equality of an
incremental run and a decode from scratch.

Nothing here comes from Oura's models or scoring: the rows are the derivations of `derive.py`.
"""
from __future__ import annotations

import asyncio
import importlib.metadata
import json
import logging
import os
import sqlite3
import time
import zoneinfo
from collections import OrderedDict
from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone
from typing import Callable, Dict, Iterable, Iterator, List, Optional, Sequence, Tuple

from ..datalock import data_write_lock
from ..ingestion import base as ingestion_base
from ..ingestion.timezones import TimezoneMap
from . import clock, db, derive, intervals, layouts, role, store

__all__ = ["DecodeReport", "run_decode", "decode_loop", "zone_data_version", "DECODE_DAYS_PER_TXN"]

logger = logging.getLogger("RingPipeline")

DAY_MS = 86_400_000
HOUR_MS = 3_600_000
DECODE_DAYS_PER_TXN = 7                   # a chunk covers this many local dates (v3 F3 "Size of a transaction")
LOAD_MARGIN_DAYS = 1                      # step 5a: the chunk widened by one day each side ...
BEDTIME_LOAD_MARGIN_DAYS = 2              # ... and by two for 0x76 (amendment 10 F-3)
ZONE_MARGIN_MS = 14 * HOUR_MS             # step 5a: a local window taken this much wider to cover any zone
REEMIT_START_DAYS = 3                     # step 5: from the UTC date of dirty_from less this (amendment 10 F-2)
RANGE_END_PLUS_DAYS = 1                   # rule (a): the greatest local date plus this (amendment 17 F-2)
WINDOW_END_CAP_DAYS = 2                   # rule (b): a window end counts at most as its record's date plus this
SEARCH_WINDOW_MS = 2 * DAY_MS             # rule (a): the newest dated record is looked for in windows this long
LOCAL_DATE_SPAN_MS = 2 * DAY_MS           # no record older than the newest by this has a later local date
PAGE_SIZE = 50_000                        # step 4: the recount pass reads this many records a page
RECORD_PAGE_SIZE = 500                    # steps 3 and 5: records read by id this many at a time
FAILED_CHUNK_RETRY_MS = DAY_MS            # step 5e: a failed chunk is tried again after this
RUN_BACKOFF_BASE_MS = 30_000              # a failed run waits 30 s x 2^(fail_count - 1) ...
RUN_BACKOFF_MAX_MS = HOUR_MS              # ... at most an hour
LOCK_STOPS_BUSY = 20                      # amendment 1 F3-3: this many lock stops in a row show "busy"
BUSY_ERROR = "busy"
GUARD_MISSING_ERROR = "import guard missing"    # amendment 14 P-4
MAX_SPAN_MS = DAY_MS                      # a4 N8 point 5: a batched record spanning more fails its chunk
FAR_WINDOW_MS = 21_600_000                # amendment 14 P-2: a 0x76 record more than 6 h after its window's end
CHUNK_PAUSE_S = 0.2                       # step 5d: sleep between chunks
LOOP_INTERVAL_S = 30                      # the decode loop's tick
BATCH_CACHE_SIZE = 64                     # bound batches kept per run
DATE_CACHE_SIZE = 400_000                 # dated records kept per run

ANCHOR_TAGS = (layouts.TAG_TIME_SYNC, layouts.TAG_RTC_BEACON)
BEDTIME_TAG = layouts.TAG_BEDTIME
DECODED_TAGS = tuple(sorted(layouts.DECODED_TAGS))
OTHER_TAGS = tuple(t for t in DECODED_TAGS if t != BEDTIME_TAG)
_BATCHED = {layouts.HrvWindows: (lambda d: d.pairs, derive.HRV_SAMPLE_INTERVAL_MS),
            layouts.SleepTemperatures: (lambda d: d.celsius, derive.SLEEP_TEMP_SAMPLE_INTERVAL_MS)}

# 0x72 (WP-C) is decoded for the sleep slots but counted in none of the six record counters: about a thousand a
# night would swell the counts `cli ring status` warns about or prints (cli.py:1202-1212, :1254). A malformed
# 0x72 still becomes a ring_decode_error row (failed_records).
# 0x60 (WP-E): ~2000 a night. 0x50 (METRICS-2): so that decoding it leaves the counters as they were.
UNCOUNTED_TAGS = frozenset({layouts.TAG_SLEEP_ACM, layouts.TAG_IBI_AMPLITUDE, layouts.TAG_ACTIVITY_MET})

_EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)
_COUNTERS = ("undated_records", "outside_interval_records", "approx_dated_records", "ambiguous_records",
             "undated_windows", "far_windows")
_SESSION_COLUMNS = (
    "id", "day", "start_time", "end_time", "type", "efficiency", "latency", "total_sleep_duration",
    "deep_sleep_duration", "rem_sleep_duration", "light_sleep_duration", "awake_time", "average_heart_rate",
    "average_hrv", "sleep_phase_5_min", "sleep_phase_30_sec", "movement_30_sec", "hr_data", "hrv_data", "readiness",
    "average_breath", "bedtime_end", "bedtime_start", "lowest_heart_rate", "low_battery_alert", "period",
    "restless_periods", "sleep_algorithm_version", "sleep_score_delta", "readiness_score_delta", "time_in_bed",
)
_UPSERT_SESSION = (
    f"INSERT INTO sleep_session ({', '.join(_SESSION_COLUMNS)}) VALUES ({', '.join('?' for _ in _SESSION_COLUMNS)}) "
    f"ON CONFLICT(id) DO UPDATE SET {', '.join(f'{c} = excluded.{c}' for c in _SESSION_COLUMNS if c != 'id')}"
)
_INSERT_READING = {
    "heart_rate": "INSERT INTO heart_rate (timestamp, bpm, source, ring_id) VALUES (?, ?, ?, ?) "
                  "ON CONFLICT(timestamp) DO NOTHING",
    "temperature": "INSERT INTO temperature (timestamp, skin_temp, ring_id) VALUES (?, ?, ?) "
                   "ON CONFLICT(timestamp) DO NOTHING",
    "ring_battery": "INSERT INTO ring_battery (timestamp, level, charging, in_charger, ring_id) VALUES (?, ?, ?, ?, ?) "
                    "ON CONFLICT(timestamp) DO NOTHING",
    "ring_activity_5min": "INSERT INTO ring_activity_5min (timestamp, worn_min, moving_slots, known_slots, worn_mask, "
                          "known_mask, motion15_mask, ring_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?) "
                          "ON CONFLICT(timestamp) DO NOTHING",
    "ring_met_5min": "INSERT INTO ring_met_5min (timestamp, met0_x10, met1_x10, met2_x10, met3_x10, met4_x10, ring_id) "
                     "VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(timestamp) DO NOTHING",
}
READING_TABLES = tuple(_INSERT_READING)


@dataclass(frozen=True)
class DecodeReport:
    """What one run did (v3 I1 WP3p; amendment 1 F3-2 adds `full`, amendment 14 F-7 `stopped_on_interval`)."""

    dirty_from_ms: Optional[int]
    chunks_written: int
    chunks_failed: int
    stopped_on_lock: bool
    full: bool
    stopped_on_interval: bool = False


@dataclass(frozen=True)
class _Rec:
    """One stored record of a decoded tag: what dating, decoding and the counters need."""

    id: int
    tag: int
    ring_ms: int
    body: bytes
    batch_pk: int


@dataclass(frozen=True)
class _Result:
    """A record's result under one table: its date, and for a 0x76 record that decodes its two converted bounds."""

    dated: Optional[clock.Dated]
    bounds: Optional[Tuple[Optional[int], Optional[int]]]


class _IntervalChanged(Exception):
    """Step 5d: the interval read inside the chunk's transaction differs from the one the run derived with."""


class SpanError(ValueError):
    """a4 N8 point 5: a batched record whose samples span more than a day; its chunk fails."""


# --- small helpers ---------------------------------------------------------------------------------

def _utc(ms: int) -> datetime:
    return _EPOCH + timedelta(milliseconds=ms)


def _utc_date(ms: int) -> date:
    return _utc(ms).date()


def _midnight(d: date) -> datetime:
    return datetime(d.year, d.month, d.day)


def _naive_ms(moment: datetime) -> int:
    """A naive datetime read as if it were UTC, in Unix ms (step 5a's local window before the 14-hour margin)."""
    return (moment.replace(tzinfo=timezone.utc) - _EPOCH) // timedelta(milliseconds=1)


def _inside(interval: Tuple[int, Optional[int]], t: int) -> bool:
    cutover, end = interval
    return cutover <= t and (end is None or t < end)


def _decode(tag: int, body: bytes):
    """(decoded or None, None) or (None, exception class name): a body that fails is never fatal (step 5b)."""
    try:
        return layouts.decode_record(tag, body), None
    except Exception as e:  # LayoutError, or anything else a body could provoke
        return None, e.__class__.__name__


def _anchor_unix_ms(rec: _Rec) -> Optional[int]:
    """The Unix ms of an R anchor (C3-E1: a decoded TimeAnchor at or after 2025-01-01), else None."""
    if rec.tag not in ANCHOR_TAGS:
        return None
    decoded, _ = _decode(rec.tag, rec.body)
    if not isinstance(decoded, layouts.TimeAnchor):
        return None
    unix_ms = decoded.unix_s * 1000
    return unix_ms if unix_ms >= clock.MIN_ANCHOR_UNIX_MS else None


def _bound_ms(table: clock.Table, segment: int, record_id: int, ds: int) -> Optional[int]:
    """
    A 0x76 bound (deciseconds of the record's counter) in UTC ms, by the segment chosen for the record (v3:780;
    a4 N8 point 1 as corrected by a10 F-7). This is derive's `convert_ds` and the bounds of a 0x76 result.
    None when the time is outside `clock.in_date_range` (an absurd anchor, final audit server-decode-2): an undated
    window, which a10 F-4's counter reports.
    """
    t = clock.convert(table.segments[segment], ds * derive.MS_PER_DECISECOND)
    return t if clock.in_date_range(t) else None


def _feeds_a_session(bounds: Optional[Tuple[Optional[int], Optional[int]]]) -> bool:
    """derive keeps a 0x76 window only when it is 20 minutes to 20 hours long (derive._session_windows)."""
    return (bounds is not None and None not in bounds
            and derive.SESSION_MIN_MS <= bounds[1] - bounds[0] <= derive.SESSION_MAX_MS)


# Ruling R1 (WP3p): a15 F-2 part 3 read narrowly; the literal rule breaks the a17 cost bound under anchor jitter.
def _dirty_times(old: Optional["_Result"], new: "_Result") -> List[int]:
    """
    The times a record whose result differs adds to dirty_from (amendment 15 F-2 part 3, read narrowly; see the
    module docstring): its old and new date, unless the two are equal; and the bounds of each window that derive
    keeps. Equal dates mean the same chunks load the record, so only its window's rows can change, and those lie
    no earlier than the window's start less 21 hours (a merge chain), inside the three days step 5 adds.
    """
    out: List[int] = []
    same_date = old is not None and old.dated == new.dated
    for res in (old, new):
        if res is None or res.dated is None:
            continue
        if not same_date:
            out.append(res.dated.unix_ms)
        if _feeds_a_session(res.bounds):
            out += res.bounds
    return out


def _sql_value(value):
    if isinstance(value, datetime):
        return db.sql_datetime(value)
    if isinstance(value, date):
        return value.isoformat()
    if isinstance(value, (dict, list)):
        return json.dumps(value)
    if isinstance(value, bool):
        return int(value)
    return value


def zone_data_version() -> str:
    """
    The version of the zone data in use (amendment 14 F-2, H12): the version line of `tzdata.zi` (or the `+VERSION`
    file) in the first existing directory of `zoneinfo.TZPATH`; when no such directory exists, the installed
    `tzdata` package's version; else "unknown". A first directory without either file gives "unknown": it is
    where `ZoneInfo` reads its zones, so no other version describes them.
    """
    for directory in zoneinfo.TZPATH:
        if not os.path.isdir(directory):
            continue
        try:
            with open(os.path.join(directory, "tzdata.zi"), encoding="utf-8", errors="replace") as f:
                for line in f:
                    if line.startswith("# version"):
                        return line[len("# version"):].strip() or "unknown"
                    if not line.startswith("#"):
                        break
        except OSError:
            pass
        try:
            with open(os.path.join(directory, "+VERSION"), encoding="utf-8", errors="replace") as f:
                return f.read().strip() or "unknown"
        except OSError:
            return "unknown"
    try:
        return importlib.metadata.version("tzdata")
    except importlib.metadata.PackageNotFoundError:
        return "unknown"


def _guard_present() -> bool:
    """Amendment 14 P-4: the import of this tree cannot touch a row that carries a ring id (WP4)."""
    return getattr(ingestion_base, "IMPORT_GUARDS_RING_ROWS", False) is True


# --- one run ---------------------------------------------------------------------------------------

class _Run:
    """The state of one `run_decode`. Its connection is opened and used in one worker thread only."""

    def __init__(self, conn: sqlite3.Connection, ring_id: int, now_ms: Callable[[], int]) -> None:
        self.conn = conn
        self.ring_id = ring_id
        self.now_ms = now_ms
        self._batches: "OrderedDict[int, Dict[int, Optional[frozenset]]]" = OrderedDict()
        self._dates: Dict[int, Optional[clock.Dated]] = {}
        self.dirty_from: Optional[int] = None       # what the report says, also when the run stops early
        self.full = False
        self.written = self.failed = 0

    def report(self, stopped_on_lock: bool = False, stopped_on_interval: bool = False) -> DecodeReport:
        return DecodeReport(self.dirty_from, self.written, self.failed, stopped_on_lock, self.full,
                            stopped_on_interval)

    # -- reads --

    def _read_start(self) -> bool:
        """Step 1. False when there is nothing to decode (no cutover, or no state row: no batch was ever stored)."""
        c = self.conn
        c.execute("BEGIN")
        try:
            ring = c.execute("SELECT serial, created_at_ms FROM ring_device WHERE id = ?", (self.ring_id,)).fetchone()
            self.interval = intervals.ring_interval(c, self.ring_id)
            cur = c.execute("SELECT * FROM ring_decode_state WHERE ring_id = ?", (self.ring_id,))
            row = cur.fetchone()
            if ring is None or self.interval is None or row is None:
                return False
            self.state = dict(zip([d[0] for d in cur.description], row))
            self.serial, self.created = ring
            self.B = c.execute("SELECT COALESCE(MAX(id), 0) FROM ring_upload_batch WHERE ring_id = ?",
                               (self.ring_id,)).fetchone()[0]
            self.received = dict(c.execute("SELECT id, received_at_ms FROM ring_upload_batch WHERE ring_id = ? "
                                           "AND id <= ?", (self.ring_id, self.B)).fetchall())
            self.zones = c.execute(
                "SELECT at_ms, tz_name, utc_offset_s, batch_pk FROM ring_timezone WHERE ring_id = ? "
                "AND (batch_pk IS NULL OR batch_pk <= ?) ORDER BY at_ms", (self.ring_id, self.B)).fetchall()
            anchors = c.execute(
                f"SELECT id, tag, ring_ms, body, batch_pk FROM ring_record WHERE ring_id = ? "
                f"AND tag IN ({', '.join(str(t) for t in ANCHOR_TAGS)}) AND batch_pk <= ?",
                (self.ring_id, self.B)).fetchall()
            phones = c.execute("SELECT id, ring_ms, unix_ms, batch_pk FROM ring_phone_anchor WHERE ring_id = ? "
                               "AND batch_pk <= ?", (self.ring_id, self.B)).fetchall()
        finally:
            c.execute("COMMIT")
        self.Q = self.state["redecode_from_ms"]
        self.N0 = self.state["redecode_requests"]
        self.last = self.state["last_batch_pk"]
        self.prefix = f"{derive.SESSION_ID_PREFIX}{self.serial}-"

        self.zone_version = zone_data_version()
        if self.state["zone_data_version"] not in (None, self.zone_version):
            zoneinfo.ZoneInfo.clear_cache()     # the zone data changed under this process: load the zones again
        changes = [(_utc(at), store.zone_for(name, offset)) for at, name, offset, _ in self.zones]
        self.tzmap = TimezoneMap(changes or [(_EPOCH, timezone.utc)])
        old_anchors, new_anchors = [], []
        for row in anchors:
            rec = _Rec(*row)
            unix_ms = _anchor_unix_ms(rec)
            if unix_ms is None:
                continue
            anchor = clock.Anchor("R", rec.ring_ms, unix_ms, rec.id)
            new_anchors.append(anchor)
            if rec.batch_pk <= self.last:
                old_anchors.append(anchor)
        for anchor_id, ring_ms, unix_ms, batch_pk in phones:
            anchor = clock.Anchor("P", ring_ms, unix_ms, anchor_id)
            new_anchors.append(anchor)
            if batch_pk <= self.last:
                old_anchors.append(anchor)
        self.t_old = clock.build_segments(old_anchors)
        self.t_new = clock.build_segments(new_anchors)
        self.grid_start = self.local(self.interval[0]).date()
        return True

    def local(self, unix_ms: int) -> datetime:
        """Naive local time of a UTC instant under the run's zone map, floored to the second (E2)."""
        return self.tzmap.to_local(_utc(unix_ms)).replace(microsecond=0)

    def chunk_of(self, d: date) -> int:
        return (d - self.grid_start).days // DECODE_DAYS_PER_TXN

    def chunk_start(self, k: int) -> date:
        return self.grid_start + timedelta(days=DECODE_DAYS_PER_TXN * k)

    def _records(self, where: str, args: Sequence) -> List[_Rec]:
        return [_Rec(*row) for row in self.conn.execute(
            f"SELECT id, tag, ring_ms, body, batch_pk FROM ring_record WHERE {where}", tuple(args)).fetchall()]

    def _iter_records(self, where: str, args: Sequence) -> Iterator[_Rec]:
        """The matching records, ids read first and then bodies a page at a time; no read stays open while the caller
        dates them, since an open SELECT holds the rollback journal's shared lock and every other COMMIT waits."""
        ids = [row[0] for row in self.conn.execute(f"SELECT id FROM ring_record WHERE {where}", tuple(args)).fetchall()]
        yield from self._records_by_id(ids)

    def _records_by_id(self, ids: Sequence[int]) -> Iterator[_Rec]:
        for i in range(0, len(ids), RECORD_PAGE_SIZE):
            page = ids[i:i + RECORD_PAGE_SIZE]
            yield from self._records(f"id IN ({', '.join('?' * len(page))})", page)

    def _tag_range(self, tags: Iterable[int], lo: int, hi: int, inclusive: bool = True) -> Iterator[_Rec]:
        """Records of these tags with lo <= ring_ms <= hi (or lo < ring_ms < hi), through the unique index."""
        cmp_lo, cmp_hi = (">=", "<=") if inclusive else (">", "<")
        for tag in tags:
            yield from self._iter_records(f"ring_id = ? AND tag = ? AND ring_ms {cmp_lo} ? AND ring_ms {cmp_hi} ? "
                                          "AND batch_pk <= ?", (self.ring_id, tag, lo, hi, self.B))

    # -- dating --

    def _binding(self, batch_pk: int) -> Dict[int, Optional[frozenset]]:
        """C3-E1 binding over the rows this batch inserted, read once per run through ix_ring_record_batch."""
        cached = self._batches.get(batch_pk)
        if cached is not None:
            self._batches.move_to_end(batch_pk)
            return cached
        rows = self.conn.execute("SELECT seq, ring_ms, tag, id, body FROM ring_record WHERE batch_pk = ? "
                                 "ORDER BY seq", (batch_pk,)).fetchall()
        batch_rows = [clock.BatchRow(seq, ring_ms, record_id,
                                     _anchor_unix_ms(_Rec(record_id, tag, ring_ms, body, batch_pk)) is not None)
                      for seq, ring_ms, tag, record_id, body in rows]
        binding = clock.bind_batch(batch_rows)
        self._batches[batch_pk] = binding
        if len(self._batches) > BATCH_CACHE_SIZE:
            self._batches.popitem(last=False)
        return binding

    def date(self, table: clock.Table, rec: _Rec) -> Optional[clock.Dated]:
        """The record's date under `table` (C3-E1); dates under T_new are cached for the run."""
        if table is self.t_new and rec.id in self._dates:
            return self._dates[rec.id]
        dated = clock.date_record(table, rec.ring_ms, self.received[rec.batch_pk], self._binding(rec.batch_pk)[rec.id])
        if table is self.t_new:
            if len(self._dates) >= DATE_CACHE_SIZE:
                self._dates.clear()
            self._dates[rec.id] = dated
        return dated

    def dated_inside(self, rec: _Rec) -> bool:
        dated = self.date(self.t_new, rec)
        return dated is not None and _inside(self.interval, dated.unix_ms)

    def result(self, table: clock.Table, rec: _Rec) -> _Result:
        """Amendment 15 F-2 part 3: a record's date, and for a 0x76 record that decodes its two converted bounds."""
        dated = self.date(table, rec)
        bounds = None
        if dated is not None and rec.tag == BEDTIME_TAG:
            decoded, _ = _decode(rec.tag, rec.body)
            if isinstance(decoded, layouts.BedtimeWindow):
                bounds = (_bound_ms(table, dated.segment, rec.id, decoded.start_ds),
                          _bound_ms(table, dated.segment, rec.id, decoded.end_ds))
        return _Result(dated, bounds)

    def counts(self, rec: _Rec, res: Optional[_Result]) -> Tuple[int, ...]:
        """This record's contribution to the six record counters, in the order of `_COUNTERS`."""
        if res is None or rec.tag in UNCOUNTED_TAGS:
            return (0,) * len(_COUNTERS)
        dated = res.dated
        if dated is None:
            return (1, 0, 0, 0, 0, 0)
        inside = _inside(self.interval, dated.unix_ms)
        undated_window = far_window = 0
        if inside and res.bounds is not None:
            start, end = res.bounds
            if start is None or end is None:
                undated_window = 1
            elif dated.unix_ms < start or dated.unix_ms > end + FAR_WINDOW_MS:
                far_window = 1
        return (0, 0 if inside else 1, int(dated.approx), int(dated.ambiguous), undated_window, far_window)

    def dated_between(self, lo_ms: int, hi_ms: int, tags: Sequence[int] = DECODED_TAGS
                      ) -> List[Tuple[_Rec, clock.Dated]]:
        """Every record of these tags (batch_pk <= B) dated under T_new into [lo_ms, hi_ms]."""
        found: Dict[int, Tuple[_Rec, clock.Dated]] = {}
        for segment in self.t_new.segments:
            r_lo, r_hi = clock.ring_ms_range(segment, lo_ms, hi_ms)
            if r_lo > r_hi:
                continue
            for rec in self._tag_range(tags, r_lo, r_hi):
                if rec.id in found:
                    continue
                dated = self.date(self.t_new, rec)
                if dated is not None and lo_ms <= dated.unix_ms <= hi_ms:
                    found[rec.id] = (rec, dated)
        return sorted(found.values(), key=lambda x: x[0].id)

    # -- steps 2 and 3 --

    def decide(self) -> None:
        """Steps 2 to 4: whether this is "everything", dirty_from, and the record counters."""
        self.change = clock.diff(self.t_old, self.t_new)
        cutover = self.interval[0]
        new_entries = [at for at, _, _, batch_pk in self.zones if batch_pk is not None and self.last < batch_pk]
        stored_before = [at for at, _, _, batch_pk in self.zones if batch_pk is None or batch_pk <= self.last]
        zone_forces = any((not stored_before or at < min(stored_before)) or at <= cutover for at in new_entries)
        self.version_behind = self.state["decoder_version"] != layouts.DECODER_VERSION
        self.full = (self.version_behind or self.Q is not None or self.change.kind == "full" or zone_forces
                     or self.state["zone_data_version"] != self.zone_version)
        self.counters = {name: self.state[name] for name in _COUNTERS}
        self.redated: Optional[set] = None      # every record may have changed; else the ids whose result changed
        if self.full:
            # No start precedes the authorisation (D2), so no row does; an older Q (an earlier CLI stored one before
            # year 1) would overflow the dates of step 5 and wedge every run (heavy audit server-2).
            self.dirty_from = cutover if self.Q is None else max(min(cutover, self.Q), self.created)
            self._recount()
            return
        self.redated = set()

        sources = [self._iter_records("batch_pk > ? AND batch_pk <= ? AND ring_id = ?",
                                      (self.last, self.B, self.ring_id))]
        sources += [self._tag_range(DECODED_TAGS, n0, n1, inclusive=False) for n0, n1 in self.change.inserts]
        if self.change.appends:
            threshold = min(a.unix_ms - clock.SEEN_SLACK_MS - w for a, w in self.change.appends)
            batches = [pk for pk, received in self.received.items() if received >= threshold]
            sources += [self._iter_records("batch_pk = ?", (pk,)) for pk in sorted(batches)]
        if self.change.kind == "local":
            sources.append(self._iter_records("ring_id = ? AND tag = ? AND batch_pk <= ?",
                                              (self.ring_id, BEDTIME_TAG, self.B)))

        seen = set()            # ids only: one record at a time is held, however long the backlog
        dirty: List[int] = []
        for source in sources:
            for rec in source:
                if rec.id in seen or rec.tag not in layouts.DECODED_TAGS:
                    continue
                seen.add(rec.id)
                old = self.result(self.t_old, rec) if rec.batch_pk <= self.last else None
                new = self.result(self.t_new, rec)
                if old != new:
                    dirty += _dirty_times(old, new)
                    self.redated.add(rec.id)
                for name, before, after in zip(_COUNTERS, self.counts(rec, old), self.counts(rec, new)):
                    self.counters[name] += after - before
        dirty += new_entries
        self.dirty_from = min(dirty) if dirty else None

    def _recount(self) -> None:
        """Step 4 on "everything": one paged pass over the ring's records of decoded tags, id order."""
        totals = [0] * len(_COUNTERS)
        after = 0
        tags = ", ".join(str(t) for t in DECODED_TAGS)
        while True:
            page = self._records(f"ring_id = ? AND id > ? AND batch_pk <= ? AND tag IN ({tags}) ORDER BY id LIMIT ?",
                                 (self.ring_id, after, self.B, PAGE_SIZE))
            if not page:
                break
            for rec in page:
                for i, n in enumerate(self.counts(rec, self.result(self.t_new, rec))):
                    totals[i] += n
            after = page[-1].id
        self.counters = dict(zip(_COUNTERS, totals))

    # -- step 5: the range --

    def _upper_seen_bound(self) -> Optional[int]:
        row = self.conn.execute("SELECT MAX(received_at_ms) FROM ring_upload_batch WHERE ring_id = ? AND id <= ? "
                                "AND new_count > 0", (self.ring_id, self.B)).fetchone()
        return None if row[0] is None else row[0] + clock.SEEN_SLACK_MS

    def greatest_local_date(self) -> Optional[date]:
        """Rule (a)'s date before the day is added: the greatest local date of a dated record inside I."""
        hi = self._upper_seen_bound()
        if hi is None:
            return None
        cutover, end = self.interval
        if end is not None:
            hi = min(hi, end - 1)
        newest = None
        while hi >= cutover and newest is None:
            lo = max(cutover, hi - SEARCH_WINDOW_MS + 1)
            inside = [d.unix_ms for _, d in self.dated_between(lo, hi) if _inside(self.interval, d.unix_ms)]
            if inside:
                newest = max(inside)
            hi = lo - 1
        if newest is None:
            return None
        recent = self.dated_between(max(cutover, newest - LOCAL_DATE_SPAN_MS), newest)
        return max(self.local(d.unix_ms).date() for _, d in recent if _inside(self.interval, d.unix_ms))

    def window_end_date(self) -> Optional[date]:
        """Rule (b) of amendment 17 F-2."""
        best = None
        for rec in self._records("ring_id = ? AND tag = ? AND batch_pk <= ?", (self.ring_id, BEDTIME_TAG, self.B)):
            res = self.result(self.t_new, rec)
            if res.dated is None or res.bounds is None or not _inside(self.interval, res.dated.unix_ms):
                continue
            start, end = res.bounds
            if start is None or end is None or not derive.SESSION_MIN_MS <= end - start <= derive.SESSION_MAX_MS:
                continue
            cap = self.local(res.dated.unix_ms).date() + timedelta(days=WINDOW_END_CAP_DAYS)
            candidate = min(self.local(end).date(), cap)
            best = candidate if best is None else max(best, candidate)
        return best

    def newest_row_date(self) -> Optional[date]:
        """Rule (c): the newest row of this ring in the reading tables, or of its sessions (by `day`)."""
        best = None
        for table in READING_TABLES:
            row = self.conn.execute(f"SELECT timestamp FROM {table} WHERE ring_id = ? ORDER BY timestamp DESC LIMIT 1",
                                    (self.ring_id,)).fetchone()
            if row is not None:
                d = datetime.fromisoformat(row[0]).date()
                best = d if best is None else max(best, d)
        row = self.conn.execute("SELECT MAX(day) FROM sleep_session WHERE substr(id, 1, ?) = ?",
                                (len(self.prefix), self.prefix)).fetchone()
        if row[0] is not None:
            d = date.fromisoformat(str(row[0])[:10])
            best = d if best is None else max(best, d)
        return best

    def chunk_range(self) -> List[int]:
        """Step 5's chunks, oldest first; empty when nothing is dirty or nothing lies at or after the start."""
        if self.dirty_from is None:
            return []
        start = self.chunk_of(_utc_date(self.dirty_from) - timedelta(days=REEMIT_START_DAYS))
        ends = []
        greatest = self.greatest_local_date()
        if greatest is not None:
            ends.append(greatest + timedelta(days=RANGE_END_PLUS_DAYS))
        for candidate in (self.window_end_date(), self.newest_row_date()):
            if candidate is not None:
                ends.append(candidate)
        if not ends:
            return []
        return list(range(start, self.chunk_of(max(ends)) + 1))

    # -- step 5: one chunk --

    def load_chunk(self, k: int):
        """Steps 5a and 5b: (samples inside I, decode errors, record ids that decoded, 0x76 segment by record id)."""
        d0 = self.chunk_start(k)
        d1 = d0 + timedelta(days=DECODE_DAYS_PER_TXN)
        loaded: List[Tuple[_Rec, clock.Dated]] = []
        for tags, margin in ((OTHER_TAGS, LOAD_MARGIN_DAYS), ((BEDTIME_TAG,), BEDTIME_LOAD_MARGIN_DAYS)):
            lo_local = _midnight(d0 - timedelta(days=margin))
            hi_local = _midnight(d1 + timedelta(days=margin))
            lo_ms = _naive_ms(lo_local) - ZONE_MARGIN_MS
            hi_ms = _naive_ms(hi_local) + ZONE_MARGIN_MS
            for rec, dated in self.dated_between(lo_ms, hi_ms, tags):
                if lo_local <= self.local(dated.unix_ms) < hi_local:
                    loaded.append((rec, dated))
        samples: List[derive.Sample] = []
        errors: Dict[int, str] = {}
        decoded_ok: List[int] = []
        segments: Dict[int, int] = {}
        for rec, dated in loaded:
            decoded, error = _decode(rec.tag, rec.body)
            if error is not None:
                if _inside(self.interval, dated.unix_ms):   # only rows step 6 keeps (heavy audit server-1)
                    errors[rec.id] = error
                continue
            decoded_ok.append(rec.id)
            if decoded is None or isinstance(decoded, layouts.TimeAnchor):
                continue
            batched = _BATCHED.get(type(decoded))
            if batched is not None:
                values, step = batched
                if (len(values(decoded)) - 1) * step > MAX_SPAN_MS:
                    raise SpanError("a batched record spans more than a day")
            if not _inside(self.interval, dated.unix_ms):    # the record-level guard (a10 F-5 step 5c)
                continue
            if isinstance(decoded, layouts.BedtimeWindow):
                segments[rec.id] = dated.segment
            samples.append(derive.Sample(dated.unix_ms, rec.id, decoded))
        return samples, errors, decoded_ok, segments

    def derive_chunk(self, k: int):
        """Step 5c: derive over the whole widened window with I; keep the rows whose local date is in the chunk."""
        samples, errors, decoded_ok, segments = self.load_chunk(k)
        table = self.t_new

        def convert_ds(record_id: int, ds: int) -> Optional[int]:
            segment = segments.get(record_id)
            return None if segment is None else _bound_ms(table, segment, record_id, ds)

        rows = derive.derive(samples, self.tzmap, self.serial, convert_ds, interval=self.interval)
        d0 = self.chunk_start(k)
        d1 = d0 + timedelta(days=DECODE_DAYS_PER_TXN)
        lo, hi = _midnight(d0), _midnight(d1)
        kept = derive.ChunkRows(
            heart_rate=[r for r in rows.heart_rate if lo <= r[0] < hi],
            temperature=[r for r in rows.temperature if lo <= r[0] < hi],
            ring_battery=[r for r in rows.ring_battery if lo <= r[0] < hi],
            sessions=[s for s in rows.sessions if d0 <= s["day"] < d1],
            activity=[r for r in rows.activity if lo <= r[0] < hi],
            met=[r for r in rows.met if lo <= r[0] < hi],
        )
        # A failure in _met_rows is an error row of each 0x50 record of this chunk; a neighbouring chunk, which loads
        # some of them too, neither writes nor clears it.
        met_records = {s.record_id: lo <= self.local(s.unix_ms) < hi for s in samples
                       if isinstance(s.decoded, layouts.ActivityMet)}
        if rows.met_error is not None:
            errors.update({i: rows.met_error for i, own in met_records.items() if own})
        decoded_ok = [i for i in decoded_ok if i not in errors and met_records.get(i, True)]
        return kept, errors, decoded_ok

    def write_chunk(self, k: int, rows: derive.ChunkRows, errors: Dict[int, str], decoded_ok: List[int]) -> None:
        """Step 5d, inside the caller's transaction: replace this ring's rows of the chunk."""
        c = self.conn
        if intervals.ring_interval(c, self.ring_id) != self.interval:
            raise _IntervalChanged()
        d0 = self.chunk_start(k)
        d1 = d0 + timedelta(days=DECODE_DAYS_PER_TXN)
        lo, hi = db.sql_datetime(_midnight(d0)), db.sql_datetime(_midnight(d1))
        for table in READING_TABLES:
            c.execute(f"DELETE FROM {table} WHERE ring_id = ? AND timestamp >= ? AND timestamp < ?",
                      (self.ring_id, lo, hi))
        c.execute("DELETE FROM sleep_session WHERE substr(id, 1, ?) = ? AND day >= ? AND day < ?",
                  (len(self.prefix), self.prefix, d0.isoformat(), d1.isoformat()))
        offered = {
            "heart_rate": [(db.sql_datetime(t), bpm, source, self.ring_id) for t, bpm, source in rows.heart_rate],
            "temperature": [(db.sql_datetime(t), value, self.ring_id) for t, value in rows.temperature],
            "ring_battery": [(db.sql_datetime(t), level, int(derive.BATTERY_CHARGING), int(derive.BATTERY_IN_CHARGER),
                              self.ring_id) for t, level in rows.ring_battery],
            "ring_activity_5min": [(db.sql_datetime(t), *values, self.ring_id) for t, *values in rows.activity],
            "ring_met_5min": [(db.sql_datetime(t), *values, self.ring_id) for t, *values in rows.met],
        }
        collided = _insert_readings(c, offered)
        for session in rows.sessions:
            c.execute(_UPSERT_SESSION, tuple(_sql_value(session[column]) for column in _SESSION_COLUMNS))
        for record_id, error in errors.items():
            c.execute("INSERT INTO ring_decode_error (record_id, decoder_version, error) VALUES (?, ?, ?) "
                      "ON CONFLICT(record_id) DO UPDATE SET decoder_version = excluded.decoder_version, "
                      "error = excluded.error", (record_id, layouts.DECODER_VERSION, error))
        stale = self.error_ids.intersection(decoded_ok)
        if stale:
            c.executemany("DELETE FROM ring_decode_error WHERE record_id = ?", [(i,) for i in sorted(stale)])
        self.error_ids = (self.error_ids - stale) | set(errors)

        state = c.execute("SELECT collided_by_chunk, failed_chunks FROM ring_decode_state WHERE ring_id = ?",
                          (self.ring_id,)).fetchone()
        by_chunk = _json_dict(state[0])
        key = d0.isoformat()
        if collided:
            by_chunk[key] = collided
        else:
            by_chunk.pop(key, None)
        failed = {day: v for day, v in _json_dict(state[1]).items() if not _within(day, d0, d1)}
        c.execute("UPDATE ring_decode_state SET collided_by_chunk = ?, collided_rows = ?, failed_chunks = ? "
                  "WHERE ring_id = ?", (json.dumps(by_chunk, sort_keys=True), sum(by_chunk.values()),
                                        json.dumps(failed, sort_keys=True), self.ring_id))
        self.mark_unfinished(c)

    def mark_unfinished(self, c: sqlite3.Connection) -> None:
        """
        Inside the caller's transaction, in a run with new batches: a request from the cutover, so that a stop before
        step 6 is followed by "everything". A chunk holds rows of batches step 6 has not marked decoded, which the
        next run could not see from dirty_from once a batch arrives (v3:869 fails); a reset has emptied the counts
        of chunks, and a full clock change need not stay full. Step 6 clears it when no other came (a14 F-6).
        """
        if self.B > self.last:      # ruling R2 (WP3p): a14 F-6 amended, the pipeline writes this crash marker
            c.execute("UPDATE ring_decode_state SET redecode_from_ms = COALESCE(redecode_from_ms, ?) WHERE ring_id = ?",
                      (self.interval[0], self.ring_id))

    def emit(self, k: int) -> None:
        """One chunk, steps a to d. Raises what the chunk raised; the caller decides (step 5e)."""
        rows, errors, decoded_ok = self.derive_chunk(k)
        with data_write_lock:
            self.conn.execute("BEGIN IMMEDIATE")
            try:
                self.write_chunk(k, rows, errors, decoded_ok)
            except BaseException:
                self.conn.execute("ROLLBACK")
                raise
            self.conn.execute("COMMIT")

    # -- state writes --

    def _write(self, sql: str, args: Sequence) -> None:
        c = self.conn
        c.execute("BEGIN IMMEDIATE")
        try:
            c.execute(sql, tuple(args))
        except BaseException:
            c.execute("ROLLBACK")
            raise
        c.execute("COMMIT")

    def reset_for_everything(self, skipped: Iterable[str]) -> None:
        """Before the first chunk of an "everything" run: `collided_by_chunk` emptied (C3-F2 step 4), keeping the
        entries of failed chunks this run skips; on a version bump the failed chunks are cleared (v3 F1)."""
        c = self.conn
        c.execute("BEGIN IMMEDIATE")
        try:
            row = c.execute("SELECT collided_by_chunk, failed_chunks FROM ring_decode_state WHERE ring_id = ?",
                            (self.ring_id,)).fetchone()
            old = _json_dict(row[0])
            keep = {}
            for day in skipped:
                start = self.chunk_start(self.chunk_of(date.fromisoformat(day))).isoformat()
                if start in old:
                    keep[start] = old[start]
            failed = {} if self.version_behind else _json_dict(row[1])
            c.execute("UPDATE ring_decode_state SET collided_by_chunk = ?, collided_rows = ?, failed_chunks = ? "
                      "WHERE ring_id = ?", (json.dumps(keep, sort_keys=True), sum(keep.values()),
                                            json.dumps(failed, sort_keys=True), self.ring_id))
            self.mark_unfinished(c)
        except BaseException:
            c.execute("ROLLBACK")
            raise
        c.execute("COMMIT")

    def record_chunk_failure(self, key: str, exc: BaseException) -> None:
        c = self.conn
        c.execute("BEGIN IMMEDIATE")
        try:
            row = c.execute("SELECT failed_chunks FROM ring_decode_state WHERE ring_id = ?", (self.ring_id,)).fetchone()
            failed = _json_dict(row[0])
            fails = int(failed.get(key, {}).get("fails", 0)) + 1
            failed[key] = {"fails": fails, "next_try_at_ms": self.now_ms() + FAILED_CHUNK_RETRY_MS,
                           "error": exc.__class__.__name__}
            c.execute("UPDATE ring_decode_state SET failed_chunks = ? WHERE ring_id = ?",
                      (json.dumps(failed, sort_keys=True), self.ring_id))
        except BaseException:
            c.execute("ROLLBACK")
            raise
        c.execute("COMMIT")

    def finish(self, last_error: Optional[str]) -> None:
        """Step 6, one transaction (v3:865 with amendment 14 F-6 and amendment 1 F3-3)."""
        now = self.now_ms()
        counters = ", ".join(f"{name} = ?" for name in _COUNTERS)
        c = self.conn
        # An error row whose record is no longer dated inside the interval is removed. Only a record whose result
        # changed in this run can have left it, so an incremental run dates only those (final audit gap-g2-1).
        if self.redated is None:
            swept = self._iter_records("id IN (SELECT record_id FROM ring_decode_error) AND ring_id = ? "
                                       "AND batch_pk <= ?", (self.ring_id, self.B))
        else:
            swept = self._records_by_id(sorted(self.redated & self.error_ids))
        outside = [(rec.id,) for rec in swept if not self.dated_inside(rec)]
        c.execute("BEGIN IMMEDIATE")
        try:
            c.executemany("DELETE FROM ring_decode_error WHERE record_id = ?", outside)
            c.execute(
                f"UPDATE ring_decode_state SET last_batch_pk = ?, decoder_version = ?, fail_count = 0, "
                f"next_try_at_ms = NULL, last_run_at_ms = ?, last_ok_at_ms = ?, last_error = ?, lock_stops = 0, "
                f"zone_data_version = ?, dropped_anchors = ?, {counters}, "
                f"redecode_from_ms = CASE WHEN redecode_requests = ? THEN NULL ELSE redecode_from_ms END "
                f"WHERE ring_id = ?",
                (self.B, layouts.DECODER_VERSION, now, now, last_error, self.zone_version,
                 sum(state == "dropped" for state, _ in self.t_new.placed.values()),
                 *[self.counters[name] for name in _COUNTERS], self.N0, self.ring_id))
            c.execute("UPDATE ring_decode_state SET pending = (EXISTS (SELECT 1 FROM ring_upload_batch "
                      "WHERE ring_id = ? AND id > ?) OR redecode_from_ms IS NOT NULL) WHERE ring_id = ?",
                      (self.ring_id, self.B, self.ring_id))
        except BaseException:
            c.execute("ROLLBACK")
            raise
        c.execute("COMMIT")

    def due_failed_chunks(self) -> Tuple[List[int], List[str]]:
        """(chunks whose retry is due, keys of failed chunks whose retry is not due)."""
        now = self.now_ms()
        due, waiting = [], []
        for day, entry in _json_dict(self.state["failed_chunks"]).items():
            try:
                k = self.chunk_of(date.fromisoformat(day))
            except ValueError:
                continue
            next_try = entry.get("next_try_at_ms") if isinstance(entry, dict) else None
            if next_try is not None and next_try > now:
                waiting.append(day)
            else:
                due.append(k)
        return due, waiting

    def run(self) -> DecodeReport:
        if not self._read_start():
            return self.report()
        self.decide()
        error_rows = self.conn.execute(
            "SELECT e.record_id FROM ring_decode_error e JOIN ring_record r ON r.id = e.record_id WHERE r.ring_id = ?",
            (self.ring_id,)).fetchall()
        self.error_ids = {row[0] for row in error_rows}
        if self.version_behind:
            due, waiting = [], []
        else:
            due, waiting = self.due_failed_chunks()
        waiting_chunks = {self.chunk_of(date.fromisoformat(day)) for day in waiting}
        chunks = sorted((set(self.chunk_range()) | set(due)) - waiting_chunks)
        if self.full:
            self.reset_for_everything(waiting)

        last_error = None
        for k in chunks:
            try:
                self.emit(k)
            except _IntervalChanged:
                logger.info("Ring decode stopped: the ring's interval changed during the run.")
                return self.report(stopped_on_interval=True)
            except Exception as e:
                if db.is_lock_error(e):
                    raise                               # run_decode records the lock stop
                self.failed += 1
                last_error = e.__class__.__name__
                logger.warning("Ring decode: chunk %s failed (%s).", self.chunk_start(k).isoformat(), last_error)
                self.record_chunk_failure(self.chunk_start(k).isoformat(), e)
                continue
            self.written += 1
            if CHUNK_PAUSE_S:
                time.sleep(CHUNK_PAUSE_S)
        self.finish(last_error)
        return self.report()


def _json_dict(value) -> dict:
    if isinstance(value, dict):
        return dict(value)
    try:
        parsed = json.loads(value or "{}")
    except (TypeError, ValueError):
        return {}
    return parsed if isinstance(parsed, dict) else {}


def _within(day: str, d0: date, d1: date) -> bool:
    try:
        return d0 <= date.fromisoformat(day) < d1
    except ValueError:
        return False


def _insert_readings(conn: sqlite3.Connection, offered: Dict[str, List[tuple]]) -> int:
    """Inserts in UTC order with ON CONFLICT(timestamp) DO NOTHING; returns how many rows were not inserted."""
    collided = 0
    for table, rows in offered.items():
        if not rows:
            continue
        before = conn.total_changes
        conn.executemany(_INSERT_READING[table], rows)
        collided += len(rows) - (conn.total_changes - before)
    return collided


def _state_update(ring_id: int, sql: str, args: Sequence) -> None:
    """A short transaction on its own connection; errors (a lock among them) are swallowed: nothing is recorded."""
    conn = db.connect()
    try:
        conn.execute("BEGIN IMMEDIATE")
        try:
            conn.execute(sql, tuple(args) + (ring_id,))
        except BaseException:
            conn.execute("ROLLBACK")
            raise
        conn.execute("COMMIT")
    except sqlite3.Error:
        pass
    finally:
        conn.close()


def _record_lock_stop(ring_id: int) -> None:
    """Amendment 1 F3-3: one more lock stop; at 20, last_error "busy". Nothing else changes."""
    _state_update(ring_id, f"UPDATE ring_decode_state SET lock_stops = lock_stops + 1, last_error = CASE WHEN "
                  f"lock_stops + 1 >= {LOCK_STOPS_BUSY} THEN '{BUSY_ERROR}' ELSE last_error END WHERE ring_id = ?", ())


def _record_run_failure(ring_id: int, exc: BaseException, now: int) -> None:
    """v3:867: last_error = the class name, fail_count + 1, next try after min(30 s x 2^(fail_count - 1), 1 h)."""
    conn = db.connect()
    try:
        row = conn.execute("SELECT fail_count FROM ring_decode_state WHERE ring_id = ?", (ring_id,)).fetchone()
    finally:
        conn.close()
    if row is None:
        return
    fails = row[0] + 1
    wait = min(RUN_BACKOFF_BASE_MS * (2 ** min(fails - 1, 32)), RUN_BACKOFF_MAX_MS)
    _state_update(ring_id, "UPDATE ring_decode_state SET last_error = ?, fail_count = ?, next_try_at_ms = ?, "
                  "last_run_at_ms = ? WHERE ring_id = ?", (exc.__class__.__name__, fails, now + wait, now))


def run_decode(ring_id: int, now_ms: Callable[[], int] = store.clock_ms) -> DecodeReport:
    """
    One decode run of one ring (v3 F3 steps 1 to 6), in the calling thread, which must not be the event loop. It
    opens its own `db.connect()` connection and takes `data_write_lock` around each chunk's transaction only.

    A stop on SQLite's "database is locked" or "busy" records no failure, only one more lock stop. An interval that
    changes during the run stops it (`stopped_on_interval`); the command that changed it requested a re-decode. Any
    other failure outside a chunk is recorded (fail_count, back-off) and raised.
    """
    if not _guard_present():
        _state_update(ring_id, "UPDATE ring_decode_state SET last_error = ? WHERE ring_id = ?", (GUARD_MISSING_ERROR,))
        logger.error("Ring decode refused: the import of this build does not guard ring rows.")
        return DecodeReport(None, 0, 0, False, False, False)
    conn = db.connect()
    run = _Run(conn, ring_id, now_ms)
    try:
        return run.run()
    except Exception as e:
        if conn.in_transaction:
            try:
                conn.execute("ROLLBACK")
            except sqlite3.Error:
                pass
        if db.is_lock_error(e):
            _record_lock_stop(ring_id)
            logger.info("Ring decode stopped on a database lock; the next tick retries.")
            return run.report(stopped_on_lock=True)
        _record_run_failure(ring_id, e, now_ms())
        raise
    finally:
        conn.close()


# --- the loop --------------------------------------------------------------------------------------

def due_rings(now: int) -> List[int]:
    """v3 F3 "Scheduling": rings with a cutover whose state asks for a run and whose own back-off has passed."""
    conn = db.connect()
    try:
        rows = conn.execute(
            "SELECT s.ring_id, s.pending, s.decoder_version, s.redecode_from_ms, s.failed_chunks, s.next_try_at_ms "
            "FROM ring_decode_state s JOIN ring_device d ON d.id = s.ring_id "
            "WHERE d.cutover_utc_ms IS NOT NULL ORDER BY s.ring_id").fetchall()
    finally:
        conn.close()
    out = []
    for ring_id, pending, version, request, failed, next_try in rows:
        if next_try is not None and next_try > now:
            continue
        failed_due = any(isinstance(e, dict) and (e.get("next_try_at_ms") or 0) <= now
                         for e in _json_dict(failed).values())
        if pending or version != layouts.DECODER_VERSION or request is not None or failed_due:
            out.append(ring_id)
    return out


async def decode_loop(interval_s: float = LOOP_INTERVAL_S, now_ms: Callable[[], int] = store.clock_ms) -> None:
    """
    The decode loop (v3 F3 "Scheduling"), started by main.py. Every `interval_s`: when the data directory has a role
    marker (A5; read on every tick, so `init-role` takes effect without a restart), for each due ring, unless
    `data_write_lock` is held (then the tick is skipped), one `run_decode` in a worker thread; one run at a time. It
    never takes the lock on the event loop. Without the import guard it does not start (X P-4).
    """
    if not _guard_present():
        logger.error("The ring decode loop is not started: the import of this build does not guard ring rows.")
        return
    while True:
        try:
            due = await asyncio.to_thread(due_rings, now_ms()) if await asyncio.to_thread(role.read_role) else []
            for ring_id in due:
                if data_write_lock.locked():
                    break
                report = await asyncio.to_thread(run_decode, ring_id, now_ms)
                if report.chunks_failed or report.stopped_on_lock or report.stopped_on_interval:
                    logger.info("Ring decode of ring %d: %d chunks written, %d failed, stopped on lock %s, "
                                "stopped on interval change %s.", ring_id, report.chunks_written,
                                report.chunks_failed, report.stopped_on_lock, report.stopped_on_interval)
        except asyncio.CancelledError:
            raise
        except Exception as e:
            logger.error("Ring decode run failed (%s).", e.__class__.__name__)
        await asyncio.sleep(interval_s)
