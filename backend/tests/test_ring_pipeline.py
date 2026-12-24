"""
The decode pipeline (backend/src/ring/pipeline.py): raw ring records to heart_rate, temperature, ring_battery and
sleep_session rows, incrementally, so that the rows always equal a decode from scratch.

Design v3 F3 and I1 WP3p; amendment 1 F3-1, F3-3, F3-4 (as reworded by amendment 15 G-2), E2-1; amendment 2 B-E2,
B-F3, B-I1 WP3p; amendment 3 C3-A2, C3-F2, C3-F4; amendment 4 N7, N8 (with amendment 10 F-7); amendment 10 F-2 to
F-5, F-8, N16-1, N16-2; amendment 14 F-2, F-6, F-7, P-1, P-2, P-4; amendment 15 F-2 (parts 1 to 4) and G-1 of the
generator (stalls are compared only with a decode from scratch, never with the truth); amendment 16 F-2 (vectors 1b
and 1c); amendment 17 F-2 (the "west 25 h" and cost vectors).

"The reference" is C3-F4's comparison decode: this ring's decoded rows deleted, its state row reset to what an
upload creates, then one `run_decode`. "One derive" is a single `derive` call over every record of the ring, dated
by `clock` with every anchor, built here from clock, layouts and derive only (not from the pipeline).

Every value here is invented: no reading comes from a real ring or person.
"""
import argparse
import asyncio
import contextlib
import json
import os
import random
import sqlite3
import threading
import uuid
from datetime import date, datetime, timedelta, timezone

import pytest

from conftest import _clear_ring_state, _empty_data_tables

from backend.src import cli
from backend.src.devtools import synthetic_ring as sr
from backend.src.ingestion.timezones import TimezoneMap
from backend.src.ring import clock, db, derive, intervals, layouts, pipeline, store, wire

SERIAL = "PIPE0001"
DEVICE = "test-phone"
MIN = 60_000
HOUR = 3_600_000
DAY = 86_400_000
READINGS = ("heart_rate", "temperature", "ring_battery", "ring_activity_5min", "ring_met_5min")
COUNTERS = ("undated_records", "outside_interval_records", "approx_dated_records", "ambiguous_records",
            "undated_windows", "far_windows")
_EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)


def ms(*args) -> int:
    return int(datetime(*args, tzinfo=timezone.utc).timestamp() * 1000)


def utc(value_ms: int) -> datetime:
    return _EPOCH + timedelta(milliseconds=value_ms)


@contextlib.contextmanager
def tx():
    conn = db.connect()
    try:
        conn.execute("BEGIN IMMEDIATE")
        try:
            yield conn
        except BaseException:
            conn.execute("ROLLBACK")
            raise
        conn.execute("COMMIT")
    finally:
        conn.close()


def rows(sql, args=()):
    conn = db.connect()
    try:
        return conn.execute(sql, tuple(args)).fetchall()
    finally:
        conn.close()


def state(ring_id: int) -> dict:
    conn = db.connect()
    try:
        cur = conn.execute("SELECT * FROM ring_decode_state WHERE ring_id = ?", (ring_id,))
        return dict(zip([d[0] for d in cur.description], cur.fetchone()))
    finally:
        conn.close()


@pytest.fixture
def env(ring_env, monkeypatch):
    """Clean ring state, empty data tables (export rows included), no pause between chunks."""
    monkeypatch.setattr(pipeline, "CHUNK_PAUSE_S", 0)
    _empty_data_tables()
    yield ring_env
    _empty_data_tables()


# --- records -----------------------------------------------------------------------------------------

def wrec(ring_ms: int, tag: int, body: bytes, ctl: int = 0x11) -> wire.WireRecord:
    return wire.WireRecord(ring_ms, tag, ctl, 0x03, body)


def anchor(ring_ms: int, unix_ms: int, tag: int = layouts.TAG_RTC_BEACON) -> wire.WireRecord:
    body = layouts.encode_time_anchor(unix_ms // 1000, 0, tag=tag)
    return wrec(ring_ms, tag, body)


def anchors_every(origin_ms: int, first_ms: int, last_ms: int, step_ms: int = 10 * MIN) -> list:
    """0x85 records on a counter that reads 0 at `origin_ms`, every `step_ms` from first to last (inclusive)."""
    return [anchor(t - origin_ms, t) for t in range(first_ms, last_ms + 1, step_ms)]


def bedtime(origin_ms: int, record_ms: int, start_ms: int, end_ms: int, end_ds=None) -> wire.WireRecord:
    """A 0x76 record written at `record_ms` with window bounds as deciseconds of the counter."""
    start_ds = (start_ms - origin_ms) // 100
    end_ds = (end_ms - origin_ms) // 100 if end_ds is None else end_ds
    return wrec(record_ms - origin_ms, layouts.TAG_BEDTIME, layouts.encode_bedtime(start_ds, end_ds))


def sleep_temp(origin_ms: int, record_ms: int, values=(35.5,)) -> wire.WireRecord:
    return wrec(record_ms - origin_ms, layouts.TAG_SLEEP_TEMPERATURE,
                layouts.encode_temperatures(values, tag=layouts.TAG_SLEEP_TEMPERATURE))


def ordered(records) -> list:
    """Storage order: by ring_ms, an anchor before another record at the same counter value."""
    return sorted(records, key=lambda r: (r.ring_ms, 0 if r.tag in pipeline.ANCHOR_TAGS else 1, r.tag, r.body))


def tz_entry(at_ms: int, name: str, offset_s: int = 0) -> dict:
    return {"at_ms": at_ms, "tz": name, "utc_offset_s": offset_s}


# --- one ring under test -----------------------------------------------------------------------------

class Ring:
    """An authorised and registered ring, uploads through `store.ingest`, runs with an injected clock."""

    def __init__(self, cutover_ms: int, tz: str = "Etc/UTC", serial: str = SERIAL, utc_offset_s=None,
                 created_ms=None):
        self.serial = serial
        self.cutover = cutover_ms
        self.now = cutover_ms
        with tx() as c:
            self.id = store.authorise_ring(c, serial, created_ms if created_ms is not None else cutover_ms - DAY)
            store.register_ring(c, serial, {}, tz, cutover_ms, utc_offset_s=utc_offset_s)
        self.prefix = f"ring-{serial}-"
        self.reports = []

    def upload(self, records=(), received_ms=None, tz_log=(), phone_anchor=None, device=DEVICE) -> int:
        received_ms = self.now + 1000 if received_ms is None else received_ms
        header = {
            "v": 1, "batch_id": str(uuid.uuid4()),
            "ring": {"serial": self.serial, "hardware_id": None, "firmware": None, "bootloader": None, "api": None},
            "session": {"id": str(uuid.uuid4()), "seq": 0, "final": phone_anchor is not None,
                        "cursor_start_ms": 0, "cursor_end_ms": 0, "captured_at_ms": received_ms},
            "phone": {"time_ms": received_ms, "tz": "Etc/UTC", "utc_offset_s": 0, "app": "t", "os": "t",
                      "model": "t"},
            "battery": None, "clock_set": None,
            "anchor": None if phone_anchor is None else {"ring_ms": phone_anchor[0], "unix_ms": phone_anchor[1]},
            "tz_log": list(tz_log),
        }
        body = wire.encode_batch(json.dumps(header, separators=(",", ":")).encode(), list(records))
        return self.upload_body(body, received_ms, device)

    def upload_body(self, body: bytes, received_ms: int, device: str = DEVICE) -> int:
        with tx() as c:
            store.ingest(c, device, "0" * 64, wire.parse_batch(body), received_ms)
            pk = c.execute("SELECT MAX(id) FROM ring_upload_batch").fetchone()[0]
        self.now = max(self.now, received_ms)
        return pk

    def run(self, now=None) -> pipeline.DecodeReport:
        at = self.now + 1000 if now is None else now
        report = pipeline.run_decode(self.id, lambda: at)
        self.reports.append(report)
        return report

    def snapshot(self) -> dict:
        out = {t: rows(f"SELECT * FROM {t} WHERE ring_id = ? ORDER BY timestamp", (self.id,)) for t in READINGS}
        out["sessions"] = rows("SELECT * FROM sleep_session WHERE substr(id, 1, ?) = ? ORDER BY id",
                               (len(self.prefix), self.prefix))
        s = state(self.id)
        out["counters"] = {name: s[name] for name in COUNTERS + ("collided_rows", "dropped_anchors")}
        out["collided_by_chunk"] = json.loads(s["collided_by_chunk"])
        out["errors"] = rows("SELECT e.* FROM ring_decode_error e JOIN ring_record r ON r.id = e.record_id "
                             "WHERE r.ring_id = ? ORDER BY e.record_id", (self.id,))
        return out

    def reset_to_upload_state(self) -> None:
        with tx() as c:
            for t in READINGS:
                c.execute(f"DELETE FROM {t} WHERE ring_id = ?", (self.id,))
            c.execute("DELETE FROM sleep_session WHERE substr(id, 1, ?) = ?", (len(self.prefix), self.prefix))
            c.execute("DELETE FROM ring_decode_error WHERE record_id IN (SELECT id FROM ring_record WHERE ring_id = ?)",
                      (self.id,))
            c.execute(
                "UPDATE ring_decode_state SET decoder_version = 0, pending = 1, last_batch_pk = 0, "
                "redecode_from_ms = NULL, fail_count = 0, next_try_at_ms = NULL, failed_chunks = '{}', "
                "last_error = NULL, undated_records = 0, outside_interval_records = 0, approx_dated_records = 0, "
                "ambiguous_records = 0, undated_windows = 0, far_windows = 0, collided_rows = 0, "
                "collided_by_chunk = '{}', zone_data_version = NULL, redecode_requests = 0, lock_stops = 0, "
                "dropped_anchors = 0 "
                "WHERE ring_id = ?", (self.id,))

    def reference(self, now=None) -> pipeline.DecodeReport:
        """C3-F4: delete this ring's rows, reset its state row to what an upload creates, run once."""
        self.reset_to_upload_state()
        at = self.now + 1000 if now is None else now
        return pipeline.run_decode(self.id, lambda: at)

    def check(self, now=None) -> tuple:
        """The incremental state, compared with the reference built from it. Returns (snapshot, reference report)."""
        incremental = self.snapshot()
        report = self.reference(now)
        assert not report.chunks_failed and not report.stopped_on_lock and not report.stopped_on_interval
        again = self.snapshot()
        for key in incremental:
            assert incremental[key] == again[key], f"incremental != reference in {key}"
        return incremental, report

    def temperature(self) -> list:
        return rows("SELECT timestamp, skin_temp FROM temperature WHERE ring_id = ? ORDER BY timestamp", (self.id,))

    def sessions(self) -> list:
        return rows("SELECT id, day, time_in_bed FROM sleep_session WHERE substr(id, 1, ?) = ? ORDER BY id",
                    (len(self.prefix), self.prefix))


def session_bounds(ring: Ring) -> list:
    """(start Unix s, end Unix s, day) of each session: the start from its id, the end from time_in_bed (N6)."""
    return [(int(sid.rsplit("-", 1)[1]), int(sid.rsplit("-", 1)[1]) + tib, day) for sid, day, tib in ring.sessions()]


# --- one derive over everything (independent of the pipeline) ---------------------------------------

def one_derive(ring: Ring) -> derive.ChunkRows:
    """F3's "one derive over everything": every record dated by clock with every anchor, guarded, derived once."""
    conn = db.connect()
    try:
        recs = conn.execute("SELECT id, tag, ring_ms, body, batch_pk, seq FROM ring_record WHERE ring_id = ? "
                            "ORDER BY id", (ring.id,)).fetchall()
        received = dict(conn.execute("SELECT id, received_at_ms FROM ring_upload_batch WHERE ring_id = ?",
                                     (ring.id,)).fetchall())
        phones = conn.execute("SELECT id, ring_ms, unix_ms FROM ring_phone_anchor WHERE ring_id = ?",
                              (ring.id,)).fetchall()
        zones = conn.execute("SELECT at_ms, tz_name, utc_offset_s FROM ring_timezone WHERE ring_id = ?",
                             (ring.id,)).fetchall()
        interval = intervals.ring_interval(conn, ring.id)
    finally:
        conn.close()

    def r_anchor(tag, body):
        if tag not in (0x42, 0x85):
            return None
        try:
            d = layouts.decode_record(tag, body)
        except layouts.LayoutError:
            return None
        return d.unix_s * 1000 if d.unix_s * 1000 >= clock.MIN_ANCHOR_UNIX_MS else None

    anchors = [clock.Anchor("R", r[2], r_anchor(r[1], r[3]), r[0]) for r in recs if r_anchor(r[1], r[3])]
    anchors += [clock.Anchor("P", p[1], p[2], p[0]) for p in phones]
    table = clock.build_segments(anchors)
    by_batch = {}
    for r in recs:
        by_batch.setdefault(r[4], []).append(r)
    runs = {}
    for pk, batch in by_batch.items():
        batch.sort(key=lambda r: r[5])
        runs.update(clock.bind_batch([clock.BatchRow(r[5], r[2], r[0], r_anchor(r[1], r[3]) is not None)
                                      for r in batch]))
    samples, segment_of = [], {}
    for rid, tag, ring_ms, body, pk, _ in recs:
        if tag not in layouts.DECODED_TAGS:
            continue
        dated = clock.date_record(table, ring_ms, received[pk], runs[rid])
        if dated is None or not (interval[0] <= dated.unix_ms and (interval[1] is None or dated.unix_ms < interval[1])):
            continue
        try:
            decoded = layouts.decode_record(tag, body)
        except layouts.LayoutError:
            continue
        if decoded is None or isinstance(decoded, layouts.TimeAnchor):
            continue
        segment_of[rid] = dated.segment
        samples.append(derive.Sample(dated.unix_ms, rid, decoded))
    tzmap = TimezoneMap([(utc(at), store.zone_for(name, off)) for at, name, off in zones])

    def convert_ds(rid, ds):
        return clock.convert(table.segments[segment_of[rid]], ds * 100)

    return derive.derive(samples, tzmap, ring.serial, convert_ds, interval=interval)


def _stored_session(row: dict) -> dict:
    out = {}
    for key, value in row.items():
        if key in ("hr_data", "hrv_data", "movement_30_sec", "sleep_phase_5_min", "sleep_phase_30_sec", "readiness"):
            value = None if value is None else json.loads(value)
        elif key == "day":
            value = date.fromisoformat(value)
        elif key in ("start_time", "end_time", "bedtime_start", "bedtime_end"):
            value = datetime.fromisoformat(value)
        elif key == "low_battery_alert" and value is not None:
            value = bool(value)
        out[key] = value
    return out


def stored_rows(ring: Ring) -> derive.ChunkRows:
    """The ring's rows in the database, in derive's shapes."""
    conn = db.connect()
    try:
        hr = [(datetime.fromisoformat(t), bpm, src) for t, bpm, src in conn.execute(
            "SELECT timestamp, bpm, source FROM heart_rate WHERE ring_id = ? ORDER BY timestamp", (ring.id,))]
        temp = [(datetime.fromisoformat(t), v) for t, v in conn.execute(
            "SELECT timestamp, skin_temp FROM temperature WHERE ring_id = ? ORDER BY timestamp", (ring.id,))]
        batt = [(datetime.fromisoformat(t), lv) for t, lv in conn.execute(
            "SELECT timestamp, level FROM ring_battery WHERE ring_id = ? ORDER BY timestamp", (ring.id,))]
        cur = conn.execute("SELECT * FROM sleep_session WHERE substr(id, 1, ?) = ? ORDER BY id",
                           (len(ring.prefix), ring.prefix))
        names = [d[0] for d in cur.description]
        sessions = [_stored_session(dict(zip(names, r))) for r in cur.fetchall()]
        activity = [(datetime.fromisoformat(r[0]), *r[1:]) for r in conn.execute(
            "SELECT timestamp, worn_min, moving_slots, known_slots, worn_mask, known_mask, motion15_mask "
            "FROM ring_activity_5min WHERE ring_id = ? ORDER BY timestamp", (ring.id,))]
        met = [(datetime.fromisoformat(r[0]), *r[1:]) for r in conn.execute(
            "SELECT timestamp, met0_x10, met1_x10, met2_x10, met3_x10, met4_x10 "
            "FROM ring_met_5min WHERE ring_id = ? ORDER BY timestamp", (ring.id,))]
    finally:
        conn.close()
    return derive.ChunkRows(hr, temp, batt, sessions, activity, met)


SERIES_FIELDS = ("hr_data", "hrv_data", "average_heart_rate", "average_hrv", "lowest_heart_rate")


def assert_equals_one_derive(ring: Ring, skip_series: bool = False, one_bin: bool = False) -> derive.ChunkRows:
    """The stored rows equal one derive over everything (sorted by local timestamp, sessions by id). The known
    limits of amendment 17 section 2 (amendment 19 F-2) are not tested: `skip_series` leaves out each session's
    heart-rate series (a zone change of 6 h or more), `one_bin` lets one heart_rate row be missing (a change
    of more than 24 h)."""
    want = one_derive(ring)
    got = stored_rows(ring)
    if one_bin:
        assert set(got.heart_rate) <= set(want.heart_rate) and len(want.heart_rate) - len(got.heart_rate) <= 1
    else:
        assert got.heart_rate == sorted(want.heart_rate)
    assert got.temperature == sorted(want.temperature)
    assert got.ring_battery == sorted(want.ring_battery)
    assert got.activity == sorted(want.activity)
    assert got.met == sorted(want.met, key=lambda r: r[0])
    expected = sorted(want.sessions, key=lambda s: s["id"])
    if skip_series:
        expected = [{k: v for k, v in s.items() if k not in SERIES_FIELDS} for s in expected]
        actual = [{k: v for k, v in s.items() if k not in SERIES_FIELDS} for s in got.sessions]
    else:
        actual = got.sessions
    assert actual == expected
    return got


# --- The design's vectors ----------------------------------------------------------------------------
#
# Each vector's ring counter reads 0 at its origin (the cutover unless stated); anchors are 0x85 records.

def test_vector_1b_new_york_to_paris(env):
    """Amendment 16 F-2, 1b: the zone entry arrives alone; run 2 is "same", 2 chunks, and the day moves."""
    cut = ms(2026, 2, 2, 5)
    ring = Ring(cut, tz="America/New_York")
    records = anchors_every(cut, cut + 10 * MIN, ms(2026, 2, 8, 4, 30))
    records.append(bedtime(cut, ms(2026, 2, 8, 4, 30, 1), ms(2026, 2, 8, 4), ms(2026, 2, 8, 23, 30)))
    ring.upload(ordered(records), received_ms=ms(2026, 2, 8, 4, 40))
    first = ring.run()
    assert first.full and first.chunks_written == 2
    assert session_bounds(ring) == [(1770523200, 1770593400, "2026-02-08")]
    ring.check()

    ring.upload([], received_ms=ms(2026, 2, 8, 22, 5), tz_log=[tz_entry(ms(2026, 2, 8, 22), "Europe/Paris", 3600)])
    second = ring.run()
    assert not second.full and second.chunks_written == 2
    assert session_bounds(ring) == [(1770523200, 1770593400, "2026-02-09")]
    ring.check()


def test_vector_1c_honolulu_to_auckland(env):
    """Amendment 16 F-2, 1c: one batch; 3 chunks; the session's day is 2026-02-09."""
    cut = ms(2026, 2, 2, 10)
    ring = Ring(cut, tz="Pacific/Honolulu")
    records = anchors_every(cut, cut + 10 * MIN, ms(2026, 2, 8, 6))
    records.append(bedtime(cut, ms(2026, 2, 8, 6, 0, 1), ms(2026, 2, 8, 5), ms(2026, 2, 8, 14)))
    ring.upload(ordered(records), received_ms=ms(2026, 2, 8, 8, 5),
                tz_log=[tz_entry(ms(2026, 2, 8, 8), "Pacific/Auckland", 46800)])
    report = ring.run()
    assert report.chunks_written == 3
    assert session_bounds(ring) == [(1770526800, 1770559200, "2026-02-09")]
    ring.check()
    assert_equals_one_derive(ring)


def _west_25h(env, two_batches: bool):
    cut = ms(2026, 2, 1, 10)
    ring = Ring(cut, tz="Pacific/Kiritimati")
    records = anchors_every(cut, cut + 10 * MIN, ms(2026, 2, 8, 10, 50))
    records.append(sleep_temp(cut, ms(2026, 2, 8, 10, 10, 1)))
    entry = [tz_entry(ms(2026, 2, 8, 10, 20), "Pacific/Pago_Pago", -39600)]
    ring.upload(ordered(records), received_ms=ms(2026, 2, 8, 11, 5), tz_log=[] if two_batches else entry)
    return ring, entry


def test_vector_west_25h_one_batch(env):
    """Amendment 17 F-2: rule (a) takes the greatest local date, not the newest record's: 3 chunks, 1 row."""
    ring, _ = _west_25h(env, two_batches=False)
    report = ring.run()
    assert report.chunks_written == 3
    assert ring.temperature() == [("2026-02-09 00:10:01.000000", 35.5)]
    assert_equals_one_derive(ring)
    ring.check()


def test_vector_west_25h_entry_in_a_second_empty_batch(env):
    ring, entry = _west_25h(env, two_batches=True)
    assert ring.run().chunks_written == 3
    ring.check()
    ring.upload([], received_ms=ms(2026, 2, 8, 11, 6), tz_log=entry)
    report = ring.run()
    assert not report.full and report.chunks_written == 2
    assert ring.temperature() == [("2026-02-09 00:10:01.000000", 35.5)]
    ring.check()
    assert_equals_one_derive(ring)


@pytest.mark.parametrize("start, end, end_ds, far", [
    (ms(2026, 2, 2, 23), None, 0xFFFFFFFF, 0),
    # amendment 19 F-2 (amendment 23 section 4 point 7): the start 400 days later and an 8-hour window, which
    # rule (b) counts; only its cap keeps the range short (without the cap: 59, 59, 58, 58)
    (ms(2026, 2, 2, 23) + 400 * DAY, ms(2026, 2, 2, 23) + 400 * DAY + 8 * HOUR, None, 1),
])
def test_vector_cost_a_corrupt_window_does_not_stretch_the_range(env, start, end, end_ds, far):
    """Amendment 17 F-2, cost: a 0x76 end field of 0xFFFFFFFF; chunks per run 2, 2, 1, 1 (a16 gave 712, ...)."""
    cut = ms(2026, 2, 2)
    ring = Ring(cut)
    records = anchors_every(cut, cut + 10 * MIN, ms(2026, 2, 4))
    records.append(bedtime(cut, ms(2026, 2, 3, 7, 0, 1), start, end, end_ds=end_ds))
    ring.upload(ordered(records), received_ms=ms(2026, 2, 4, 0, 5))
    chunks = [ring.run().chunks_written]
    for day in (5, 6, 7):
        ring.upload(anchors_every(cut, ms(2026, 2, day - 1, 0, 10), ms(2026, 2, day)),
                    received_ms=ms(2026, 2, day, 0, 5))
        chunks.append(ring.run().chunks_written)
    assert chunks == [2, 2, 1, 1]
    snap, _ = ring.check()
    assert snap["sessions"] == [] and snap["counters"]["undated_windows"] == 0
    assert snap["counters"]["far_windows"] == far


def jittered_anchors(origin_ms: int, first_ms: int, last_ms: int, rnd: random.Random) -> list:
    """Like `anchors_every`, but each anchor (whole Unix seconds) written 0 to 999 ms after its second."""
    return [anchor(t - origin_ms + rnd.randrange(1000), t) for t in range(first_ms, last_ms + 1, 10 * MIN)]


@pytest.mark.parametrize("start, end, end_ds", [
    (ms(2026, 2, 2, 23), None, 0xFFFFFFFF),
    (ms(2026, 2, 2, 23) + 400 * DAY, ms(2026, 2, 2, 23) + 400 * DAY + 8 * HOUR, None),
])
def test_the_cost_vectors_stay_bounded_when_anchors_carry_sub_second_jitter(env, start, end, end_ds):
    """The cost and cap vectors over five weeks with real anchors: the corrupt window's bounds lie above the newest
    anchor, so every upload moves them by up to a second. They feed no row (the window is longer than 20 hours, or
    lies beyond every chunk that loads its record), so they must not re-emit from the record's date on every run
    (the review measured 2, 2, 2, 2, 3, ... 7 chunks a run)."""
    cut = ms(2026, 2, 2)
    ring = Ring(cut)
    rnd = random.Random(1)
    records = jittered_anchors(cut, cut + 10 * MIN, ms(2026, 2, 4), rnd)
    records.append(bedtime(cut, ms(2026, 2, 3, 7, 0, 1), start, end, end_ds=end_ds))
    ring.upload(ordered(records), received_ms=ms(2026, 2, 4, 0, 5))
    chunks = [ring.run().chunks_written]
    for day in range(3, 38):
        ring.upload(jittered_anchors(cut, cut + (day - 1) * DAY + 10 * MIN, cut + day * DAY, rnd),
                    received_ms=cut + day * DAY + 5 * MIN)
        chunks.append(ring.run().chunks_written)
    assert max(chunks[1:]) <= 2, chunks
    ring.check()


def test_vector_session_in_the_chunk_after_the_newest_record(env):
    """Amendment 15 F-2 part 4: the window ends in the next chunk; that chunk is emitted and holds the session."""
    cut = ms(2026, 2, 2)
    ring = Ring(cut)
    records = anchors_every(cut, cut + 10 * MIN, ms(2026, 2, 8, 23, 50))
    records.append(bedtime(cut, ms(2026, 2, 8, 23), ms(2026, 2, 8, 22, 30), ms(2026, 2, 9, 6)))
    ring.upload(ordered(records), received_ms=ms(2026, 2, 8, 23, 55))
    report = ring.run()
    assert report.chunks_written == 3                 # chunks -1, 0 and 1
    assert session_bounds(ring) == [(1770589800, 1770616800, "2026-02-09")]
    ring.check()
    assert_equals_one_derive(ring)


def test_rule_a_reaches_the_next_date_for_beats_after_midnight(env):
    """Amendment 17 F-2 rule (a), "plus one day": 0x80 beats run forward from their record, so the newest record,
    written at 23:59:59 on the last day of chunk 0, gives a heart-rate bin at 00:00 on the first day of chunk 1."""
    cut = ms(2026, 2, 2)
    ring = Ring(cut)
    records = anchors_every(cut, cut + 10 * MIN, ms(2026, 2, 8, 23, 50))
    records.append(beats_record(cut, ms(2026, 2, 8, 23, 59, 59), count=30))
    ring.upload(ordered(records), received_ms=ms(2026, 2, 9, 0, 5))
    assert ring.run().chunks_written == 3                 # chunks -1, 0 and 1
    got = assert_equals_one_derive(ring)
    assert [(t, bpm) for t, bpm, _ in got.heart_rate] == [(datetime(2026, 2, 9), 75)]
    ring.check()


def test_rule_a_walks_back_over_empty_windows_to_the_newest_record(env):
    """Rule (a)'s search: the batch arrives two and a half days after its newest record, so the first two-day window
    below the newest seen time is empty and the newest record (23:59:59 on the last day of chunk 0, its beats
    reaching 00:00 of chunk 1) is in the second."""
    cut = ms(2026, 2, 2)
    ring = Ring(cut)
    records = anchors_every(cut, cut + 10 * MIN, ms(2026, 2, 8, 23, 50))
    records.append(beats_record(cut, ms(2026, 2, 8, 23, 59, 59), count=30))
    ring.upload(ordered(records), received_ms=ms(2026, 2, 11, 12))
    assert ring.run().chunks_written == 3                 # chunks -1, 0 and 1
    got = assert_equals_one_derive(ring)
    assert [(t, bpm) for t, bpm, _ in got.heart_rate] == [(datetime(2026, 2, 9), 75)]
    ring.check()


def test_rule_a_finds_records_dated_up_to_ten_minutes_after_their_batch_arrived(env):
    """Rule (a)'s search ends at the newest seen time plus ten minutes (rule 1 of the clock): a ring clock a few
    minutes ahead of the server dates every record of this batch after the batch arrived; they are decoded."""
    cut = ms(2026, 2, 2)
    ring = Ring(cut)
    records = [anchor(HOUR + MIN, cut + HOUR + MIN), anchor(HOUR + 5 * MIN, cut + HOUR + 5 * MIN),
               sleep_temp(cut, cut + HOUR + 3 * MIN)]
    ring.upload(ordered(records), received_ms=cut + HOUR)
    assert ring.run().chunks_written == 2                 # chunks -1 and 0
    assert ring.temperature() == [("2026-02-02 01:03:00.000000", 35.5)]
    assert_equals_one_derive(ring)
    ring.check()


@pytest.mark.parametrize("record, start, end, chunks, far", [
    # 25.5 hours: no session can come from it (v3:781), so rule (b) does not count it
    (ms(2026, 2, 7, 23, 59), ms(2026, 2, 7, 23), ms(2026, 2, 9, 0, 30), 2, 0),
    # 10 minutes ending two local dates after its record: too short for a session, so not counted either
    (ms(2026, 2, 7, 23, 59), ms(2026, 2, 9, 4, 50), ms(2026, 2, 9, 5), 2, 1),
    # 18 hours ending six days after its record: counted as the record's local date plus two days
    (ms(2026, 2, 3, 7, 0, 1), ms(2026, 2, 8, 10), ms(2026, 2, 9, 4), 2, 1),
    # 19 hours ending two local dates after its record: rule (b) reaches the next chunk
    (ms(2026, 2, 7, 23, 59), ms(2026, 2, 8, 10), ms(2026, 2, 9, 5), 3, 1),
])
def test_rule_b_counts_windows_of_20_minutes_to_20_hours_and_caps_their_end(env, record, start, end, chunks, far):
    """Amendment 17 F-2 rule (b): chunks -1 and 0 come from rules (a) and the start; chunk 1 only from (b)."""
    cut = ms(2026, 2, 2)
    ring = Ring(cut)
    records = anchors_every(cut, cut + 10 * MIN, min(record, ms(2026, 2, 7, 23, 50)))
    records.append(bedtime(cut, record, start, end))
    ring.upload(ordered(records), received_ms=record + 6 * MIN)
    assert ring.run().chunks_written == chunks
    assert state(ring.id)["far_windows"] == far
    ring.check()


def test_rule_c_empties_a_session_only_chunk_after_an_end(env):
    """Amendment 16 F-2 rule (c), its sessions part (review r3): an end before the 0x76 record drops rule (b), and
    rule (a) stops at chunk 0, so only the session's own day (02-09, chunk 1) brings chunk 1 into the range."""
    cut = ms(2026, 2, 2)
    ring = Ring(cut)
    records = anchors_every(cut, cut + 10 * MIN, ms(2026, 2, 7, 12))
    records.append(bedtime(cut, ms(2026, 2, 7, 12, 0, 1), ms(2026, 2, 8, 10), ms(2026, 2, 9, 4)))
    ring.upload(ordered(records), received_ms=ms(2026, 2, 7, 12, 5))
    ring.run()
    assert session_bounds(ring) == [(ms(2026, 2, 8, 10) // 1000, ms(2026, 2, 9, 4) // 1000, "2026-02-09")]
    with tx() as c:
        store.end_ownership(c, ring.serial, ms(2026, 2, 7, 6), ms(2026, 2, 7, 12, 10), True)
    ring.now = ms(2026, 2, 7, 12, 10)
    assert ring.run().full
    assert session_bounds(ring) == []
    ring.check()


def test_a_chunk_loads_a_record_at_the_start_of_its_widened_window_in_a_plus_14_zone(env):
    """Step 5a: a chunk finds its records through UTC times 14 hours wider than its local window. At UTC+14 a 0x76
    record at 00:30 local on the first day of chunk 1's widened window was written 13.5 hours before that local
    midnight read as UTC; its window ends in chunk 1, so only chunk 1 keeps the session."""
    cut = ms(2026, 2, 2)                                            # 14:00 local: chunks start 02-02, 02-09
    ring = Ring(cut, tz="Pacific/Kiritimati")
    records = anchors_every(cut, cut + 10 * MIN, ms(2026, 2, 8, 18))
    records.append(bedtime(cut, ms(2026, 2, 6, 10, 30), ms(2026, 2, 8, 8), ms(2026, 2, 8, 16)))   # 02-07 00:30 local
    ring.upload(ordered(records), received_ms=ms(2026, 2, 8, 18, 5))
    assert ring.run().chunks_written == 3                            # chunks -1, 0 and 1
    assert session_bounds(ring) == [(ms(2026, 2, 8, 8) // 1000, ms(2026, 2, 8, 16) // 1000, "2026-02-09")]
    assert_equals_one_derive(ring)
    ring.check()


T0 = 1_770_076_800_000      # 2026-02-03 00:00 UTC, the counter's 0 in amendment 15's vectors A and B


def test_vector_a_stale_session_row(env):
    """Amendment 15 F-2 part 3, A: an inserted phone anchor moves a stored 0x76's bounds; the session follows."""
    ring = Ring(T0 - DAY)
    ring.upload([], received_ms=T0 + 2000, phone_anchor=(1000, T0 + 1000))
    ring.run()
    ring.check()
    window = wrec(10 * HOUR, layouts.TAG_BEDTIME, layouts.encode_bedtime(36_000, 324_000))
    ring.upload([window], received_ms=T0 + 10 * HOUR + 5000, phone_anchor=(10 * HOUR, T0 + 10 * HOUR + 3000))
    ring.run()
    assert [(s, e) for s, e, _ in session_bounds(ring)] == [(1770080403, 1770109203)]
    ring.check()
    ring.upload([], received_ms=T0 + 10 * HOUR + 60_000, phone_anchor=(5 * HOUR, T0 + 5 * HOUR))
    report = ring.run()
    assert not report.full and report.dirty_from_ms == T0 + 3_600_000
    assert [(s, e) for s, e, _ in session_bounds(ring)] == [(1770080400, 1770109203)]
    ring.check()


def test_a_window_after_its_record_follows_an_inserted_anchor(env):
    """Vector A with the record dated before its window: an inserted phone anchor moves the window's bounds and not
    the record's date. The record then adds only its bounds to dirty_from (review r1), and the session follows."""
    ring = Ring(T0 - DAY)
    ring.upload([], received_ms=T0 + 2000, phone_anchor=(1000, T0 + 1000))
    ring.upload([], received_ms=T0 + 3 * HOUR + 5000, phone_anchor=(3 * HOUR, T0 + 3 * HOUR + 3000))
    window = wrec(2 * HOUR, layouts.TAG_BEDTIME, layouts.encode_bedtime(144_000, 324_000))   # ring 4 h to 9 h
    ring.upload([window], received_ms=T0 + 10 * HOUR + 5000, phone_anchor=(10 * HOUR, T0 + 10 * HOUR + 3000))
    ring.run()
    assert session_bounds(ring) == [(1770091203, 1770109203, "2026-02-03")]
    assert state(ring.id)["far_windows"] == 1
    ring.check()
    ring.upload([], received_ms=T0 + 10 * HOUR + 60_000, phone_anchor=(9 * HOUR + 30 * MIN, T0 + 9 * HOUR + 30 * MIN))
    report = ring.run()
    assert not report.full and report.dirty_from_ms == T0 + 4 * HOUR
    assert session_bounds(ring) == [(1770091200, 1770109200, "2026-02-03")]
    ring.check()


def test_vector_b_stale_far_windows_counter(env):
    """Amendment 15 F-2 part 3, B: an inserted ring anchor moves the window's end; far_windows becomes 1."""
    ring = Ring(T0 - DAY)
    window = wrec(11 * HOUR - 3000, layouts.TAG_BEDTIME, layouts.encode_bedtime(36_000, 180_000))
    ring.upload([anchor(0, T0), anchor(10 * HOUR, T0 + 10 * HOUR + 4000), window],
                received_ms=T0 + 11 * HOUR + 60_000)
    ring.run()
    assert [(s, e) for s, e, _ in session_bounds(ring)] == [(1770080400, 1770094802)]
    assert state(ring.id)["far_windows"] == 0
    ring.check()
    ring.upload([anchor(6 * HOUR, T0 + 6 * HOUR)], received_ms=T0 + 12 * HOUR)
    report = ring.run()
    assert not report.full and report.dirty_from_ms == T0 + 3_600_000
    assert [(s, e) for s, e, _ in session_bounds(ring)] == [(1770080400, 1770094800)]
    assert state(ring.id)["far_windows"] == 1
    ring.check()


def _zone_clause_ring(stored_first: bool) -> Ring:
    """Amendment 15 F-2 part 1: cutover 2026-03-10 12:00Z after a move, records and one export collision."""
    cut = ms(2026, 3, 10, 12)
    if stored_first:            # entries 03-01 (registration) and 03-20; the start moved later to 03-10
        ring = Ring(ms(2026, 3, 1, 12), created_ms=ms(2026, 2, 1))
    else:                       # entry 03-20 (registration); the start moved earlier to 03-10
        ring = Ring(ms(2026, 3, 20, 12), created_ms=ms(2026, 2, 1))
    records = anchors_every(cut, cut + 10 * MIN, ms(2026, 3, 22))
    records += [sleep_temp(cut, cut + i * HOUR + 30_000, (34.0 + i / 100,)) for i in range(1, 280)]
    tz_log = [tz_entry(ms(2026, 3, 20, 12), "Etc/UTC")] if stored_first else []
    with tx() as c:             # an export reading at a timestamp the ring also produces
        c.execute("INSERT INTO temperature (timestamp, skin_temp, ring_id) VALUES (?, 20.0, NULL)",
                  (db.sql_datetime(datetime(2026, 3, 20, 12, 0, 30)),))
    ring.upload(ordered(records), received_ms=ms(2026, 3, 22, 0, 5), tz_log=tz_log)
    ring.run()
    with tx() as c:
        store.set_cutover(c, ring.serial, cut, ring.now, allow_overlap=True)
    ring.run()
    return ring


@pytest.mark.parametrize("stored_first, new_at, full, grid", [
    (False, ms(2026, 3, 18, 12), True, "2026-03-11"),      # earlier than every stored entry
    (True, ms(2026, 3, 5, 12), True, "2026-03-11"),        # at or before the cutover
    (True, ms(2026, 3, 10, 12), True, "2026-03-11"),       # exactly at the moved cutover (review r3)
    (True, ms(2026, 3, 12, 12), False, "2026-03-10"),      # neither: not "everything"
])
def test_vector_zone_entries_that_force_everything(env, stored_first, new_at, full, grid):
    """Amendment 15 F-2 part 1: a new entry earlier than every stored one, or at or before the cutover, forces
    "everything" (the grid of a +14 zone starts a day later); after the run the counts sit on the new grid."""
    ring = _zone_clause_ring(stored_first)
    assert state(ring.id)["collided_rows"] == 1
    before = state(ring.id)["collided_by_chunk"]
    ring.upload([], received_ms=ring.now + 60_000, tz_log=[tz_entry(new_at, "Pacific/Kiritimati", 50400)])
    report = ring.run()
    assert report.full is full
    snap, _ = ring.check()
    keys = sorted(snap["collided_by_chunk"]) or sorted(json.loads(before))
    assert all((date.fromisoformat(k) - date.fromisoformat(grid)).days % 7 == 0 for k in keys)


# --- The core property: incremental equals the reference, after every batch, over the generator ------
#
# a1 F3-4 as reworded by C3-F4 and amendment 15 G-2. Every series of the generator, in the plan's order and in a
# shuffled batch order, once with phone anchors only, once with two batches per run; seeds from
# RING_PIPELINE_SEEDS ("1-40" or "3,7,9"), by default two. A series with `stalls` is compared only with the
# reference, never with the generator's truth (amendment 15, G-1 of the generator).

START = datetime(2026, 1, 5, 12, 0, 0, tzinfo=timezone.utc)
SYNTH = "SYNTHETIC0001"
SERIES = {
    "plain": dict(nights=2),
    "sync_only": dict(nights=2, clock_records="sync_only"),
    "second_device": dict(nights=2, second_device=True),
    "out_of_order": dict(nights=3, out_of_order=0),
    "late_session": dict(nights=3, late_session=0),
    "unfinished_session": dict(nights=2, unfinished_session=0),
    "reboot_and_zone_change": dict(nights=3, reboots=[1], tz_changes=[(1, "Asia/Tokyo")]),
    "upload_delay": dict(nights=3, upload_delay=(0, 2)),
    "everything_late": dict(nights=3, second_device=True, late_session=1, unfinished_session=2,
                            clock_records="sync_only"),
    "stall": dict(nights=3, stalls=(1,)),
    "west_over_the_date_line": dict(nights=3, tz="Pacific/Kiritimati", tz_changes=[(1, "Pacific/Pago_Pago")]),
    "east_26_hours": dict(nights=3, tz="Etc/GMT+12", tz_changes=[(1, "Pacific/Kiritimati")], split_night=2),
    "dst_fallback": dict(nights=3, tz="America/New_York", dst_fallback=True),
}
SERIES_START = {"dst_fallback": datetime(2026, 10, 31, 12, 0, 0, tzinfo=timezone.utc)}


def _seeds() -> list:
    spec = os.environ.get("RING_PIPELINE_SEEDS", "1,2")
    out = []
    for part in spec.split(","):
        if "-" in part:
            lo, hi = part.split("-")
            out += range(int(lo), int(hi) + 1)
        elif part.strip():
            out.append(int(part))
    return out


SEEDS = _seeds()


def synthetic(name: str, seed: int, **extra) -> sr.Synthetic:
    options = dict(SERIES[name], **extra)
    return sr.generate(seed, SERIES_START.get(name, START), serial=SYNTH, **options)


def synthetic_ring(name: str) -> Ring:
    start = SERIES_START.get(name, START)
    return Ring(int(start.timestamp() * 1000) - 1000, tz=SERIES[name].get("tz", "Europe/Lisbon"), serial=SYNTH)


def planned(syn: sr.Synthetic, order: str, seed: int) -> list:
    """(session, body, received_at_ms) in the plan's order, or every batch shuffled with a server clock that
    never goes back and never precedes a batch's capture."""
    plan = sr.upload_plan(syn)
    if order == "plan":
        return [(p.session, p.body, p.received_at_ms) for p in plan]
    batches = [(p.session, p.body) for p in plan]
    random.Random(seed * 7919 + 1).shuffle(batches)
    out, now = [], None
    for session, body in batches:
        captured = wire.parse_batch(body).header.session.captured_at_ms
        now = captured + 500 if now is None else max(now + 1, captured + 500)
        out.append((session, body, now))
    return out


def replay(syn: sr.Synthetic, ring: Ring, uploads: list, group: int = 1, check: bool = True) -> list:
    """Uploads `group` batches, runs once, compares with the reference; returns every report."""
    reports = []
    for i in range(0, len(uploads), group):
        for session, body, received in uploads[i:i + group]:
            ring.upload_body(body, received, syn.sessions[session].device)
        report = ring.run()
        assert not report.chunks_failed and not report.stopped_on_lock and not report.stopped_on_interval
        reports.append(report)
        if check:
            ring.check()
    return reports


@pytest.mark.parametrize("seed", SEEDS)
@pytest.mark.parametrize("order", ["plan", "shuffled"])
@pytest.mark.parametrize("name", sorted(SERIES))
def test_incremental_equals_the_reference_after_every_batch(env, name, order, seed):
    syn = synthetic(name, seed)
    ring = synthetic_ring(name)
    replay(syn, ring, planned(syn, order, seed))
    assert ring.snapshot()["heart_rate"], "the series decoded to nothing"
    assert state(ring.id)["dropped_anchors"] == 0       # PKG-8: drift, stalls, reboots, late uploads drop nothing


def jittered(body: bytes) -> bytes:
    """The batch with each ring anchor (whole Unix seconds) written 0 to 999 ms after its second; the same record
    always gets the same jitter, so a re-uploaded record stays a duplicate."""
    batch = wire.parse_batch(body)
    records = [wire.WireRecord(r.ring_ms + (r.ring_ms * 7919 + sum(r.body)) % 1000, r.tag, r.ctl, r.flags, r.body)
               if r.tag in pipeline.ANCHOR_TAGS else r for r in batch.records]
    return wire.encode_batch(batch.header_json, records)


@pytest.mark.parametrize("seed", SEEDS)
@pytest.mark.parametrize("name", ["everything_late", "late_session", "reboot_and_zone_change", "second_device",
                                  "unfinished_session", "upload_delay"])
def test_incremental_equals_the_reference_with_sub_second_anchor_jitter(env, name, seed):
    """With real anchors an upload moves the bounds of a window above the newest anchor by up to a second while its
    record's date stays: the case in which a 0x76 record adds only its bounds to dirty_from (review r1)."""
    syn = synthetic(name, seed)
    ring = synthetic_ring(name)
    replay(syn, ring, [(s, jittered(body), received) for s, body, received in planned(syn, "shuffled", seed)])
    assert ring.snapshot()["sessions"], "the series decoded to no session"


@pytest.mark.parametrize("seed", SEEDS[:1])
@pytest.mark.parametrize("name", sorted(n for n in SERIES if "clock_records" not in SERIES[n]))
def test_incremental_equals_the_reference_with_phone_anchors_only(env, name, seed):
    syn = synthetic(name, seed, write_clock_records=False)
    ring = synthetic_ring(name)
    replay(syn, ring, planned(syn, "plan", seed))
    assert state(ring.id)["approx_dated_records"] > 0
    assert state(ring.id)["dropped_anchors"] == 0


@pytest.mark.parametrize("seed", SEEDS[:1])
@pytest.mark.parametrize("name", ["plain", "reboot_and_zone_change", "everything_late", "upload_delay"])
def test_two_batches_before_one_decode(env, name, seed):
    syn = synthetic(name, seed)
    ring = synthetic_ring(name)
    replay(syn, ring, planned(syn, "plan", seed), group=2)


def test_the_insert_case_is_not_full_and_equals_the_reference(env):
    """a1 F3-4: a batch of one boot uploaded after a later batch of the same boot is an insert, not "full"."""
    syn = synthetic("plain", 5, nights=3)
    ring = synthetic_ring("plain")
    uploads = planned(syn, "plan", 5)
    by_session = {s: [u for u in uploads if u[0] == s] for s in range(3)}
    now = None
    order = []
    for s in (0, 2, 1):
        for session, body, received in by_session[s]:
            now = received if now is None else max(now + 1, received)
            order.append((session, body, now))
    reports = replay(syn, ring, order)
    session_one = [r for (s, _, _), r in zip(order, reports) if s == 1]
    assert any(r.dirty_from_ms is not None for r in session_one)
    assert not any(r.full for r in session_one)


def test_an_inserted_anchor_re_dates_stored_records_far_from_it(env):
    """C3-F2 step 3, the insert range: an anchor inserted between two stored ones changes the date of a stored record
    16 days before it. Only the insert range finds that record; the anchor's own date alone would start the range
    in a later chunk and leave the old row."""
    cut = ms(2026, 2, 2)
    ring = Ring(cut)
    probe = sleep_temp(cut, ms(2026, 2, 4, 3, 0, 30))
    ring.upload([anchor(0, cut), probe, anchor(20 * DAY, cut + 20 * DAY + 20_000)],
                received_ms=cut + 20 * DAY + 60_000)
    ring.run()
    assert ring.temperature() == [("2026-02-04 03:00:32.000000", 35.5)]      # 2 days of 20 s over 20 days
    ring.check()
    ring.upload([anchor(18 * DAY, cut + 18 * DAY)], received_ms=cut + 20 * DAY + 120_000)
    report = ring.run()
    assert not report.full and report.dirty_from_ms == ms(2026, 2, 4, 3, 0, 30)
    assert ring.temperature() == [("2026-02-04 03:00:30.000000", 35.5)]
    ring.check()


def test_appends_to_a_ring_segment_and_a_phone_segment_are_both_examined(env):
    """Amendment 15 F-2 part 2: an unbound record reachable only through the ring append is re-dated."""
    u0 = 1_770_076_800_000
    ring = Ring(u0 - DAY)
    ring.upload([anchor(0, u0), anchor(HOUR, u0 + HOUR)], received_ms=u0 + HOUR + 60_000)
    ring.upload([], received_ms=u0 + 7 * HOUR + 1000, phone_anchor=(2 * HOUR, u0 + 7 * HOUR))
    lone = wrec(9_000_000, layouts.TAG_SLEEP_TEMPERATURE, layouts.encode_temperatures([35.0], tag=0x75))
    ring.upload([lone], received_ms=u0 + 18_000_000)
    ring.run()
    assert ring.temperature() == [(db.sql_datetime(utc(u0 + 9_000_000).replace(tzinfo=None)), 35.0)]
    ring.check()
    ring.upload([anchor(3 * HOUR, u0 + 3 * HOUR + 4000)], received_ms=u0 + 9 * HOUR + 60_000,
                phone_anchor=(4 * HOUR, u0 + 9 * HOUR))
    report = ring.run()
    assert not report.full and report.dirty_from_ms == u0 + 9_000_000
    assert ring.temperature() == [(db.sql_datetime(utc(u0 + 9_003_000).replace(tzinfo=None)), 35.0)]
    ring.check()


def test_a_phone_append_reaches_batches_received_up_to_w_before_its_anchor(env):
    """a3 C3-F2 step 3 with amendment 15 F-2 part 2 (review r3): a phone clock 20 minutes fast at one anchor, a
    record above it in an unfinished session received more than ten minutes before that anchor's time, then an
    accurate phone anchor appended in an empty final batch. Only the threshold's `- w` reaches that batch."""
    u0 = ms(2026, 2, 3)
    ring = Ring(u0 - DAY)
    ring.upload([sleep_temp(u0, u0 + 9 * HOUR)], received_ms=u0 + 9 * HOUR + MIN,
                phone_anchor=(9 * HOUR, u0 + 9 * HOUR))
    ring.run()
    ring.upload([sleep_temp(u0, u0 + 10 * HOUR)], received_ms=u0 + 10 * HOUR + 30_000,
                phone_anchor=(10 * HOUR, u0 + 10 * HOUR + 20 * MIN))
    ring.run()
    ring.upload([sleep_temp(u0, u0 + 10 * HOUR + 5 * MIN)], received_ms=u0 + 10 * HOUR + 6 * MIN)    # no anchor
    ring.run()
    ring.upload([], received_ms=u0 + 11 * HOUR + 30_000, phone_anchor=(11 * HOUR, u0 + 11 * HOUR))
    report = ring.run()
    assert not report.full and report.dirty_from_ms == u0 + 10 * HOUR + 5 * MIN
    assert ring.temperature() == [("2026-02-03 09:00:00.000000", 35.5), ("2026-02-03 10:05:00.000000", 35.5)]
    ring.check()


def test_a_late_phone_anchor_segment_does_not_make_ring_appends_full(env, monkeypatch):
    """C3-F4: a phone anchor three hours late forms its own segment; later ring-anchor appends stay local. The
    PKG-8 check is off: it leaves this anchor out once later ring anchors arrive (test_a_newly_dropped_anchor_...)."""
    monkeypatch.setattr(clock, "_inconsistent", lambda anchors: set())
    cut = ms(2026, 2, 2)
    ring = Ring(cut)
    ring.upload(anchors_every(cut, cut + 10 * MIN, cut + 6 * HOUR), received_ms=cut + 6 * HOUR + 60_000,
                phone_anchor=(6 * HOUR, cut + 9 * HOUR))
    ring.run()
    ring.check()
    for day in range(1, 4):
        start = cut + 6 * HOUR + (day - 1) * DAY
        ring.upload(anchors_every(cut, start + 10 * MIN, start + DAY) + [sleep_temp(cut, start + HOUR + 1)],
                    received_ms=start + DAY + 60_000)
        report = ring.run()
        assert not report.full and report.dirty_from_ms is not None
        ring.check()
    assert len(ring.temperature()) == 3


# --- PKG-8: the anchor probe of audit finding drain-7 ------------------------------------------------------------

def with_bad_anchor(uploads: list, shift_ms: int) -> tuple:
    """The uploads with the phone anchor of the middle final batch moved by `shift_ms` of counter, and that
    anchor's new ring_ms. +2 h: a counter value ahead (dates records 2 h early); -2 h: a stale anchor (2 h late)."""
    finals = [i for i, (_, body, _) in enumerate(uploads) if json.loads(wire.parse_batch(body).header_json)["anchor"]]
    i = finals[len(finals) // 2]
    session, body, received = uploads[i]
    batch = wire.parse_batch(body)
    header = json.loads(batch.header_json)
    header["anchor"]["ring_ms"] += shift_ms
    out = list(uploads)
    out[i] = (session, wire.encode_batch(json.dumps(header, separators=(",", ":")).encode(), list(batch.records)),
              received)
    return out, header["anchor"]["ring_ms"]


def decoded(ring: Ring) -> dict:
    snap = ring.snapshot()
    return {key: snap[key] for key in READINGS + ("sessions",)}


def misdated(got: dict, want: dict) -> int:
    return sum(len(set(got[key]) - set(want[key])) for key in want)


def without_anchor(ring: Ring, ring_ms: int) -> dict:
    """What the ring decodes to from scratch with that phone anchor never sent."""
    with tx() as c:
        assert c.execute("DELETE FROM ring_phone_anchor WHERE ring_id = ? AND ring_ms = ?", (ring.id, ring_ms)).rowcount
    ring.reference()
    assert state(ring.id)["dropped_anchors"] == 0
    return decoded(ring)


@pytest.mark.parametrize("records", [dict(clock_records="sync_only"), dict(write_clock_records=False)])
@pytest.mark.parametrize("shift", [2 * HOUR, -2 * HOUR])
def test_one_wrong_phone_anchor_misdates_nothing_and_is_counted(env, monkeypatch, shift, records):
    """The audit's anchor_probe: one wrong phone anchor among right ones, on a ring that writes its clock only at
    syncs and on one that never does (with a 0x85 every 10 minutes no record depends on a phone anchor). Checked:
    incremental equals from scratch after every batch with it present; the decoded rows equal those without it;
    the count is 1. Without the check (the revert) the same upload misdates about a thousand rows."""
    syn = synthetic("plain", 3, nights=3, **records)
    uploads, bad = with_bad_anchor(planned(syn, "plan", 3), shift)
    ring = synthetic_ring("plain")
    replay(syn, ring, uploads)
    got = decoded(ring)
    assert state(ring.id)["dropped_anchors"] == 1
    assert misdated(got, without_anchor(ring, bad)) == 0

    _clear_ring_state()
    _empty_data_tables()
    monkeypatch.setattr(clock, "_inconsistent", lambda anchors: set())
    ring = synthetic_ring("plain")
    replay(syn, ring, uploads, check=False)
    assert misdated(decoded(ring), without_anchor(ring, bad)) > 0


def test_redecode_applies_the_check_to_rows_decoded_before_it(env, monkeypatch):
    """Rows a build without the check decoded keep their wrong times through incremental runs (both tables leave
    the anchor out, so nothing changed); `ring redecode` dates them again with the check."""
    syn = synthetic("plain", 4, nights=3, write_clock_records=False)
    uploads, bad = with_bad_anchor(planned(syn, "plan", 4), 2 * HOUR)
    ring = synthetic_ring("plain")
    monkeypatch.setattr(clock, "_inconsistent", lambda anchors: set())
    replay(syn, ring, uploads, check=False)
    before = decoded(ring)
    monkeypatch.undo()
    report = ring.run()
    assert not report.full and decoded(ring) == before
    assert state(ring.id)["dropped_anchors"] == 1
    with contextlib.redirect_stdout(None):
        assert cli._cmd_ring_redecode(argparse.Namespace(serial=None, from_date=None)) == 0
    assert ring.run().full
    after = decoded(ring)
    want = without_anchor(ring, bad)
    assert misdated(before, want) > 0 and misdated(after, want) == 0 and after == want


@pytest.mark.parametrize("late", [32 * MIN, 45 * MIN, 90 * MIN, 119 * MIN])
def test_an_absorbed_late_phone_anchor_is_not_dropped_by_later_ring_anchors(env, late):
    """Review b88bb150 defect 1, with the check on: a phone anchor 31 minutes to 2 hours late is absorbed by the
    ring segment; ring anchors after it keep the run local, and nothing is counted as dropped."""
    cut = ms(2026, 2, 2)
    ring = Ring(cut)
    ring.upload(anchors_every(cut, cut + 10 * MIN, cut + 6 * HOUR), received_ms=cut + 6 * HOUR + late + 60_000,
                phone_anchor=(6 * HOUR, cut + 6 * HOUR + late))
    ring.run()
    ring.check()
    ring.upload(anchors_every(cut, cut + 6 * HOUR + 10 * MIN, cut + 8 * HOUR) + [sleep_temp(cut, cut + 7 * HOUR)],
                received_ms=cut + 8 * HOUR + 60_000)
    report = ring.run()
    assert not report.full and report.dirty_from_ms is not None
    assert state(ring.id)["dropped_anchors"] == 0
    ring.check()


def test_upload_delay_across_a_reboot_dates_records_in_their_own_boot(env):
    """a1 F3-4 as reworded by amendment 15 G-2: rows equal the truth with clock records; the ambiguous counter is
    zero with them, zero with phone anchors only and above zero with sync-only clock records."""
    options = dict(nights=4, reboots=(2,), upload_delay=(1, 3))
    expected = {"all": 0, "phone_only": 0, "sync_only": None}
    for mode, extra in (("all", {}), ("phone_only", dict(write_clock_records=False)),
                        ("sync_only", dict(clock_records="sync_only"))):
        syn = sr.generate(7, START, serial=SYNTH, **options, **extra)
        ring = Ring(int(START.timestamp() * 1000) - 1000, tz="Europe/Lisbon", serial=SYNTH)
        replay(syn, ring, planned(syn, "plan", 7), check=mode == "all")
        ambiguous = state(ring.id)["ambiguous_records"]
        if expected[mode] is None:
            assert ambiguous > 0
        else:
            assert ambiguous == expected[mode]
        if mode == "all":
            stored = {datetime.fromisoformat(t): bpm for t, bpm in
                      rows("SELECT timestamp, bpm FROM heart_rate WHERE ring_id = ?", (ring.id,))}
            truth = {k.astimezone(timezone.utc).replace(tzinfo=None): v for k, v in syn.truth.hr_bins.items()}
            assert stored == truth                          # Lisbon is UTC in January
        _empty_data_tables()
        _clear_ring_state()


# --- a10 F-3: 0x76 windows that merge across a chunk edge ---------------------------------------------

def beats_record(origin_ms: int, record_ms: int, count: int = 25, ibi: int = 800) -> wire.WireRecord:
    return wrec(record_ms - origin_ms, layouts.TAG_BEATS, layouts.encode_beats([(ibi, 1)] * count))


def _edge_ring(c_delay_ms: int = 0, c_later: bool = False) -> Ring:
    """UTC, cutover 2026-02-02 (a Monday). S 02-08 23:00 to 02-09 06:00; C from 30 minutes after S for 19.5 hours,
    its record dated `c_delay_ms` after its end; a 0x80 bin at 23:30 on 02-08, the last day of chunk 0."""
    cut = ms(2026, 2, 2)
    ring = Ring(cut)
    s_start, s_end = ms(2026, 2, 8, 23), ms(2026, 2, 9, 6)
    c_start = s_end + 30 * MIN
    c_end = c_start + 19 * HOUR + 30 * MIN
    c_record = c_end + c_delay_ms
    first = anchors_every(cut, cut + 10 * MIN, s_end + HOUR)
    first += [bedtime(cut, s_end + 5 * MIN, s_start, s_end), beats_record(cut, ms(2026, 2, 8, 23, 30, 30))]
    second = anchors_every(cut, s_end + HOUR + 10 * MIN, c_record + 20 * MIN)
    second.append(bedtime(cut, c_record, c_start, c_end))
    if c_later:
        ring.upload(ordered(first), received_ms=s_end + HOUR + 60_000)
        ring.run()
        assert ring.snapshot()["heart_rate"][-1][2] == "rest"          # S alone: the bin is inside a session
        ring.check()
        ring.upload(ordered(second), received_ms=c_record + 30 * MIN)
    else:
        ring.upload(ordered(first + second), received_ms=c_record + 30 * MIN)
    return ring


@pytest.mark.parametrize("c_delay_ms, c_later", [(0, False), (6 * HOUR, False), (0, True)])
def test_a_merge_chain_across_a_chunk_edge_labels_the_bin_awake(env, c_delay_ms, c_later):
    ring = _edge_ring(c_delay_ms, c_later)
    ring.run()
    got = assert_equals_one_derive(ring)
    assert got.sessions == []
    assert [(t, src) for t, _, src in got.heart_rate] == [(datetime(2026, 2, 8, 23, 30), "awake")]
    assert state(ring.id)["far_windows"] == 0
    ring.check()


def test_random_merge_chains_across_a_chunk_edge(env):
    """a10 F-3 item 4, with amendment 15 F-2 part 4: random chains of windows around the edge of chunks 0 and 1
    (records dated from their window's start to 6 hours after its end, so far_windows = 0), uploaded in random
    batches: after every run the rows equal the reference and one derive (labels and session rows)."""
    cut = ms(2026, 2, 2)
    edge = ms(2026, 2, 9)
    for case in range(16):
        rng = random.Random(9000 + case)
        ring = Ring(cut)
        t = edge - rng.randint(4, 30) * HOUR
        windows = []
        for _ in range(rng.randint(1, 4)):
            length = rng.choice([rng.randint(10, 19) * MIN, rng.randint(1, 21 * 60) * MIN])
            windows.append((t, t + length))
            t += length + rng.choice([rng.randint(1, 59), rng.randint(60, 300)]) * MIN
        last = max(e for _, e in windows) + 7 * HOUR
        records = anchors_every(cut, cut + 10 * MIN, last)
        for s, e in windows:
            records.append(bedtime(cut, rng.randint(s // 1000 + 1, e // 1000 + 6 * 3600) * 1000, s, e))
        for _ in range(8):
            records.append(beats_record(cut, rng.randint((edge - 30 * HOUR) // 300_000, last // 300_000) * 300_000
                                        + 30_000))
        records = ordered(records)
        cuts = sorted(rng.sample(range(1, len(records)), 2))
        received = last + 10 * MIN
        for part in (records[:cuts[0]], records[cuts[0]:cuts[1]], records[cuts[1]:]):
            ring.upload(part, received_ms=received)
            received += 60_000
            ring.run()
            ring.check()
            assert state(ring.id)["far_windows"] == 0
            assert_equals_one_derive(ring)                  # intermediate states too (Y F-2 part 4)
        _empty_data_tables()
        _clear_ring_state()


# --- Counters: undated and far windows, collisions ------------------------------------------------------

def test_a_window_that_cannot_be_dated_is_counted_once(env, monkeypatch):
    """a10 F-4: convert_ds yields no time for one 0x76 record: one count however many chunks load it, the same
    count from an "everything" run, and no session from it."""
    cut = ms(2026, 2, 2)
    ring = Ring(cut)
    records = anchors_every(cut, cut + 10 * MIN, ms(2026, 2, 12))
    records.append(bedtime(cut, ms(2026, 2, 9, 7), ms(2026, 2, 8, 23), ms(2026, 2, 9, 6, 30)))
    records.append(bedtime(cut, ms(2026, 2, 5, 7), ms(2026, 2, 4, 23), ms(2026, 2, 5, 6, 30)))
    ring.upload(ordered(records), received_ms=ms(2026, 2, 12, 0, 5))
    bad = rows("SELECT id FROM ring_record WHERE tag = ? AND ring_ms = ?",
               (layouts.TAG_BEDTIME, ms(2026, 2, 9, 7) - cut))[0][0]
    real = pipeline._bound_ms
    calls = []

    def bound(table, segment, record_id, ds):
        if record_id == bad:
            calls.append(ds)
            return None
        return real(table, segment, record_id, ds)

    monkeypatch.setattr(pipeline, "_bound_ms", bound)
    report = ring.run()
    assert report.chunks_written >= 3 and len(calls) >= 4       # it was loaded by more than one chunk
    assert state(ring.id)["undated_windows"] == 1
    assert [d for _, _, d in session_bounds(ring)] == ["2026-02-05"]
    ring.upload(anchors_every(cut, ms(2026, 2, 12, 0, 10), ms(2026, 2, 13)), received_ms=ms(2026, 2, 13, 0, 5))
    ring.run()
    assert state(ring.id)["undated_windows"] == 1
    ring.check()


def test_far_windows_counts_a_record_more_than_six_hours_after_its_window(env):
    """X P-2: dated exactly 6 hours after its window's end is not counted; 1 ms later is."""
    cut = ms(2026, 2, 2)
    ring = Ring(cut)
    records = anchors_every(cut, cut + 10 * MIN, ms(2026, 2, 8))
    records.append(bedtime(cut, ms(2026, 2, 4, 12), ms(2026, 2, 3, 23), ms(2026, 2, 4, 6)))
    ring.upload(ordered(records), received_ms=ms(2026, 2, 8, 0, 5))
    ring.run()
    assert state(ring.id)["far_windows"] == 0
    ring.check()
    ring.upload(ordered(anchors_every(cut, ms(2026, 2, 8, 0, 10), ms(2026, 2, 9))
                        + [bedtime(cut, ms(2026, 2, 6, 12) + 1, ms(2026, 2, 5, 23), ms(2026, 2, 6, 6))]),
                received_ms=ms(2026, 2, 9, 0, 5))
    ring.run()
    assert state(ring.id)["far_windows"] == 1
    ring.check()


# --- Run mechanics: what a run reads, stops, failures, locks, interval changes ---------------------------

WEEKS_CUT = ms(2026, 2, 2)                      # a Monday: chunks start 02-02, 02-09, 02-16 while the cutover stays


def weeks_records(first_ms: int, last_ms: int, origin_ms: int = WEEKS_CUT) -> list:
    """Anchors every 10 minutes and one temperature at 30 s past each hour, from `first_ms` to `last_ms`."""
    records = anchors_every(origin_ms, first_ms, last_ms)
    first_hour = -(-(first_ms - 30_000) // HOUR)
    records += [sleep_temp(origin_ms, h * HOUR + 30_000, (34.0 + (h % 50) / 100,))
                for h in range(first_hour, (last_ms - 30_000) // HOUR + 1)]
    return ordered(records)


def weeks_ring(days: int = 18, serial: str = SERIAL) -> Ring:
    """UTC, cutover 2026-02-02, one batch of `days` days of data received 5 minutes after its last anchor."""
    ring = Ring(WEEKS_CUT, serial=serial)
    end = WEEKS_CUT + days * DAY
    ring.upload(weeks_records(WEEKS_CUT + 10 * MIN, end), received_ms=end + 5 * MIN)
    return ring


def temps_between(ring: Ring, lo: str, hi: str) -> list:
    return rows("SELECT timestamp, skin_temp FROM temperature WHERE ring_id = ? AND timestamp >= ? AND timestamp < ? "
                "ORDER BY timestamp", (ring.id, lo, hi))


class Killed(BaseException):
    """A process killed mid-run: not an Exception, so nothing in the run catches it."""


def test_a_batch_stored_during_a_run_is_left_to_the_next_run(env, monkeypatch):
    """C3-F2 step 1: B is read once; a batch stored between step 1 and step 5, or during a chunk, is not read."""
    ring = weeks_ring(10)
    first_pk = rows("SELECT MAX(id) FROM ring_upload_batch")[0][0]
    late = [sleep_temp(WEEKS_CUT, ms(2026, 2, 5, 12, 15, 1), (30.0,)),
            sleep_temp(WEEKS_CUT, ms(2026, 2, 10, 12, 15, 1), (30.5,))]
    real_decide, real_emit = pipeline._Run.decide, pipeline._Run.emit
    stored = []

    def decide(self):
        real_decide(self)
        if not stored:
            stored.append(ring.upload([late[0]], received_ms=ring.now + 1000))

    def emit(self, k):
        if len(stored) == 1:
            stored.append(ring.upload([late[1]], received_ms=ring.now + 1000))
        return real_emit(self, k)

    monkeypatch.setattr(pipeline._Run, "decide", decide)
    monkeypatch.setattr(pipeline._Run, "emit", emit)
    report = ring.run()
    assert report.full and report.chunks_written == 3 and len(stored) == 2        # chunks -1, 0 and 1
    temps = dict(ring.temperature())
    assert "2026-02-05 12:15:01.000000" not in temps and "2026-02-10 12:15:01.000000" not in temps
    s = state(ring.id)
    assert (s["last_batch_pk"], s["pending"]) == (first_pk, 1)
    assert pipeline.due_rings(ring.now + 2000) == [ring.id]

    monkeypatch.setattr(pipeline._Run, "decide", real_decide)
    monkeypatch.setattr(pipeline._Run, "emit", real_emit)
    report = ring.run()
    assert not report.full and report.dirty_from_ms == ms(2026, 2, 5, 12, 15, 1)
    temps = dict(ring.temperature())
    assert temps["2026-02-05 12:15:01.000000"] == 30.0 and temps["2026-02-10 12:15:01.000000"] == 30.5
    s = state(ring.id)
    assert (s["last_batch_pk"], s["pending"]) == (stored[1], 0)
    ring.check()


@pytest.mark.parametrize("first_run", [True, False])
def test_a_run_killed_between_chunks_is_finished_by_the_next(env, monkeypatch, first_run):
    """v3 F3: a run killed inside its second chunk's transaction leaves that chunk as it was (the transaction rolls
    back) and step 6 undone; the next run re-does the run and equals the reference. The first chunk also left a
    request from the cutover, so the next run decodes everything (review r1; see
    test_a_run_stopped_after_a_chunk_then_a_new_batch_equals_the_reference)."""
    ring = weeks_ring(18)
    if not first_run:
        ring.run()
        old_chunk1 = temps_between(ring, "2026-02-09", "2026-02-16")
        ring.upload([], received_ms=ring.now + 1000, tz_log=[tz_entry(ms(2026, 2, 3), "Europe/Paris", 3600)])
    real = pipeline._insert_readings
    calls = []

    def insert(conn, offered):
        calls.append(1)
        if len(calls) == 3:                     # chunk 1 (chunks -1 and 0 are written)
            raise Killed()
        return real(conn, offered)

    monkeypatch.setattr(pipeline, "_insert_readings", insert)
    before = state(ring.id)
    with pytest.raises(Killed):
        ring.run()
    after = state(ring.id)
    for key in ("last_batch_pk", "decoder_version", "pending", "fail_count", "lock_stops", "last_error") + COUNTERS:
        assert after[key] == before[key], key
    assert (before["redecode_from_ms"], after["redecode_from_ms"]) == (None, WEEKS_CUT)
    if first_run:
        assert temps_between(ring, "2026-02-09", "2026-02-16") == []
        assert len(temps_between(ring, "2026-02-02", "2026-02-09")) == 7 * 24 - 1
    else:
        assert temps_between(ring, "2026-02-09", "2026-02-16") == old_chunk1        # rolled back
        paris = 34.0 + (ms(2026, 2, 3) // HOUR % 50) / 100                       # chunk 0 is in Paris time
        assert temps_between(ring, "2026-02-03 01:00", "2026-02-03 02:00") == [("2026-02-03 01:00:30.000000", paris)]

    monkeypatch.setattr(pipeline, "_insert_readings", real)
    report = ring.run()
    assert report.full and report.chunks_written == 4
    assert state(ring.id)["redecode_from_ms"] is None
    snap, _ = ring.check()
    assert len(snap["temperature"]) == 18 * 24 - 1


def test_a_failed_chunk_is_listed_and_tried_again_a_day_later(env, monkeypatch):
    """C3-F2 step 5e: an exception in a chunk is recorded in failed_chunks, later chunks are written, the run
    finishes; the chunk is tried again once its retry is due, and a success clears its entry."""
    ring = weeks_ring(18)
    real = pipeline._Run.derive_chunk

    def failing(self, k):
        if self.chunk_start(k) == date(2026, 2, 9):
            raise RuntimeError("injected")
        return real(self, k)

    monkeypatch.setattr(pipeline._Run, "derive_chunk", failing)
    t1 = ring.now + 1000
    report = ring.run(t1)
    assert (report.chunks_written, report.chunks_failed, report.stopped_on_lock) == (3, 1, False)
    s = state(ring.id)
    assert json.loads(s["failed_chunks"]) == {"2026-02-09": {"error": "RuntimeError", "fails": 1,
                                                             "next_try_at_ms": t1 + DAY}}
    assert (s["last_error"], s["fail_count"], s["pending"], s["lock_stops"]) == ("RuntimeError", 0, 0, 0)
    assert temps_between(ring, "2026-02-09", "2026-02-16") == []
    assert len(temps_between(ring, "2026-02-16", "2026-02-23")) == 4 * 24               # a later chunk is written
    assert pipeline.due_rings(t1 + DAY - 1) == [] and pipeline.due_rings(t1 + DAY) == [ring.id]

    report = ring.run(t1 + HOUR)                                    # not due: nothing is tried
    assert (report.chunks_written, report.chunks_failed) == (0, 0)
    report = ring.run(t1 + DAY)                                     # due, fails again
    assert (report.chunks_written, report.chunks_failed) == (0, 1)
    assert json.loads(state(ring.id)["failed_chunks"])["2026-02-09"] == {
        "error": "RuntimeError", "fails": 2, "next_try_at_ms": t1 + 2 * DAY}

    monkeypatch.setattr(pipeline._Run, "derive_chunk", real)
    report = ring.run(t1 + 2 * DAY)
    assert (report.chunks_written, report.chunks_failed) == (1, 0)
    s = state(ring.id)
    assert (s["failed_chunks"], s["last_error"]) == ("{}", None)
    ring.check(t1 + 2 * DAY)


def test_a_lock_stops_the_run_and_records_no_failure(env, monkeypatch):
    """Amendment 1 F3-3: "database is locked" stops the run; no failed chunk, no fail_count, one more lock stop;
    at 20, last_error "busy"; a run that completes clears both."""
    ring = weeks_ring(10)                                           # chunks -1, 0 and 1
    real = pipeline._Run.emit

    def locked(self, k):
        if self.chunk_start(k) == date(2026, 2, 9):
            raise sqlite3.OperationalError("database is locked")
        return real(self, k)

    monkeypatch.setattr(pipeline._Run, "emit", locked)
    report = ring.run()
    assert (report.stopped_on_lock, report.chunks_written, report.chunks_failed) == (True, 2, 0)
    s = state(ring.id)
    assert (s["lock_stops"], s["last_error"], s["failed_chunks"], s["fail_count"]) == (1, None, "{}", 0)
    assert (s["last_batch_pk"], s["pending"], s["next_try_at_ms"]) == (0, 1, None)
    for n in range(2, 21):
        assert ring.run().stopped_on_lock
        assert state(ring.id)["last_error"] == (pipeline.BUSY_ERROR if n >= 20 else None), n
    assert state(ring.id)["lock_stops"] == 20

    monkeypatch.setattr(pipeline._Run, "_read_start", lambda self: (_ for _ in ()).throw(
        sqlite3.OperationalError("database is locked")))
    report = ring.run()                                             # a lock outside a chunk: the same
    assert report.stopped_on_lock and (state(ring.id)["lock_stops"], state(ring.id)["fail_count"]) == (21, 0)
    monkeypatch.undo()
    monkeypatch.setattr(pipeline, "CHUNK_PAUSE_S", 0)
    report = ring.run()
    assert not report.stopped_on_lock and report.chunks_written == 3
    s = state(ring.id)
    assert (s["lock_stops"], s["last_error"], s["pending"]) == (0, None, 0)
    ring.check()


def test_a_failure_outside_a_chunk_backs_off(env, monkeypatch):
    """v3:867: fail_count + 1, last_error the class name, next try after min(30 s x 2^(fail_count - 1), 1 h)."""
    ring = weeks_ring(2)

    def broken(self):
        raise ZeroDivisionError("injected")

    monkeypatch.setattr(pipeline._Run, "decide", broken)
    waits = []
    for n in range(1, 10):
        now = ring.now + n * 10 * HOUR
        with pytest.raises(ZeroDivisionError):
            pipeline.run_decode(ring.id, lambda: now)
        s = state(ring.id)
        assert (s["fail_count"], s["last_error"], s["last_batch_pk"]) == (n, "ZeroDivisionError", 0)
        waits.append(s["next_try_at_ms"] - now)
        assert pipeline.due_rings(s["next_try_at_ms"] - 1) == []
        assert pipeline.due_rings(s["next_try_at_ms"]) == [ring.id]
    assert waits == [30_000, 60_000, 120_000, 240_000, 480_000, 960_000, 1_920_000, HOUR, HOUR]
    monkeypatch.undo()
    monkeypatch.setattr(pipeline, "CHUNK_PAUSE_S", 0)
    ring.run(ring.now + 100 * HOUR)
    s = state(ring.id)
    assert (s["fail_count"], s["last_error"], s["next_try_at_ms"]) == (0, None, None)


def test_an_interval_change_during_a_run_stops_it(env, monkeypatch):
    """a2 B-F3 with C3-F2 step 5d: the interval re-read inside a chunk's transaction differs: the chunk rolls back,
    the run stops with no failure and no lock stop; the next run decodes with the new interval."""
    ring = weeks_ring(18)
    ring.run()
    ring.upload([sleep_temp(WEEKS_CUT, ms(2026, 2, 19, 12, 15, 1))], received_ms=ring.now + 1000)
    before = ring.snapshot()
    real = pipeline._Run.derive_chunk
    new_cut = ms(2026, 2, 10)

    def moving(self, k):
        out = real(self, k)
        if self.chunk_start(k) == date(2026, 2, 16):
            with tx() as c:
                store.set_cutover(c, ring.serial, new_cut, ring.now)
        return out

    monkeypatch.setattr(pipeline._Run, "derive_chunk", moving)
    report = ring.run()
    assert report.stopped_on_interval and not report.stopped_on_lock
    assert (report.chunks_written, report.chunks_failed) == (0, 0)
    assert ring.snapshot() == before
    s = state(ring.id)
    assert (s["failed_chunks"], s["lock_stops"], s["fail_count"], s["last_error"]) == ("{}", 0, 0, None)
    assert (s["redecode_from_ms"], s["pending"]) == (WEEKS_CUT, 1)

    monkeypatch.setattr(pipeline._Run, "derive_chunk", real)
    report = ring.run()
    assert report.full and not report.stopped_on_interval
    temps = ring.temperature()
    assert temps[0][0] == "2026-02-10 00:00:30.000000" and "2026-02-19 12:15:01.000000" in dict(temps)
    assert state(ring.id)["redecode_from_ms"] is None
    ring.check()


def test_a_request_written_after_the_last_chunk_survives_the_run(env, monkeypatch):
    """Amendment 14 F-6, scenario B: set-cutover to a later start, not earlier than Q, after the last chunk and
    before step 6. The request survives (pending 1); the next run leaves no ring row before the new start."""
    ring = weeks_ring(18)
    ring.run()
    with tx() as c:
        store.request_redecode(c, ring.id, WEEKS_CUT)
    real = pipeline._Run.finish
    new_cut = ms(2026, 2, 10, 6)

    def finish(self, last_error):
        with tx() as c:
            store.set_cutover(c, ring.serial, new_cut, ring.now)
        return real(self, last_error)

    monkeypatch.setattr(pipeline._Run, "finish", finish)
    report = ring.run()
    assert report.full and report.chunks_written == 4
    s = state(ring.id)
    assert (s["pending"], s["redecode_from_ms"]) == (1, WEEKS_CUT)
    assert ring.temperature()[0][0] == "2026-02-02 01:00:30.000000"
    assert pipeline.due_rings(ring.now + 2000) == [ring.id]

    monkeypatch.setattr(pipeline._Run, "finish", real)
    ring.run()
    s = state(ring.id)
    assert (s["pending"], s["redecode_from_ms"]) == (0, None)
    assert ring.temperature()[0][0] == "2026-02-10 06:00:30.000000"
    assert rows("SELECT COUNT(*) FROM heart_rate WHERE ring_id = ? AND timestamp < ?",
                (ring.id, "2026-02-10 06:00:00"))[0][0] == 0
    ring.check()


@pytest.mark.parametrize("how", ["cli", "stored"])
def test_a_request_from_year_one_neither_wedges_decoding_nor_reaches_before_the_ring(env, capsys, how):
    """Heavy audit server-2: `ring redecode --from 0001-01-01` stored a request before year 1; every run then raised
    OverflowError before step 6 could clear it, and the CLI raised after its commit. The CLI now asks from no
    earlier than the ring's authorisation, and a run reads an older request (one an earlier CLI stored) as that."""
    ring = Ring(WEEKS_CUT)                                              # authorised a day before the cutover
    ring.upload(weeks_records(WEEKS_CUT + 10 * MIN, WEEKS_CUT + 6 * HOUR), received_ms=WEEKS_CUT + 6 * HOUR + MIN)
    ring.run()
    if how == "cli":
        assert cli._cmd_ring_redecode(argparse.Namespace(serial=None, from_date="0001-01-01")) == 0
        assert state(ring.id)["redecode_from_ms"] == WEEKS_CUT - DAY
    else:
        with tx() as c:
            store.request_redecode(c, ring.id, -62_135_647_200_000)   # what the CLI stored for 0001-01-01
    ring.upload(weeks_records(WEEKS_CUT + 6 * HOUR + 10 * MIN, WEEKS_CUT + 12 * HOUR),
                received_ms=WEEKS_CUT + 12 * HOUR + MIN)
    report = ring.run()
    assert report.full and report.dirty_from_ms == WEEKS_CUT - DAY and not report.chunks_failed
    s = state(ring.id)
    assert (s["last_error"], s["fail_count"], s["redecode_from_ms"], s["pending"]) == (None, 0, None, 0)
    assert len(ring.temperature()) == 10
    ring.check()


def _lock_error(*_args):
    raise sqlite3.OperationalError("database is locked")


@pytest.mark.parametrize("stop", ["killed", "locked"])
def test_a_run_stopped_after_a_chunk_then_a_new_batch_equals_the_reference(env, monkeypatch, stop):
    """A run that commits a chunk and stops before step 6 has written rows of records whose batch it did not mark
    decoded (v3:869 assumes the next run starts from the same dirty_from). A batch then arrives whose anchor leaves
    such a record undated; the next run sees it as new with no result before or after. Its row must still go: the
    stopped run left a re-decode request, so the next run decodes everything (review r1)."""
    cut = ms(2026, 2, 2)
    ring = Ring(cut)
    ring.upload(ordered([anchor(10 * MIN, cut + 10 * MIN), anchor(HOUR, cut + HOUR), sleep_temp(cut, cut + 30 * MIN)]),
                received_ms=cut + HOUR + MIN)
    ring.run()
    ring.upload([sleep_temp(cut, cut + 3 * DAY)], received_ms=ms(2026, 2, 5, 0, 1))
    real = pipeline._Run.finish

    def killed(self, last_error):
        raise Killed()

    monkeypatch.setattr(pipeline._Run, "finish", killed if stop == "killed" else _lock_error)
    if stop == "killed":
        with pytest.raises(Killed):
            ring.run()
    else:
        assert ring.run().stopped_on_lock
    assert [t for t, _ in ring.temperature()] == ["2026-02-02 00:30:00.000000", "2026-02-05 00:00:00.000000"]
    monkeypatch.setattr(pipeline._Run, "finish", real)
    ring.upload([anchor(17 * DAY, cut + 17 * DAY + 6 * HOUR)], received_ms=ms(2026, 2, 19, 6, 1))
    report = ring.run()
    assert [t for t, _ in ring.temperature()] == ["2026-02-02 00:30:00.000000"]
    assert report.full and state(ring.id)["redecode_from_ms"] is None
    ring.check()


@pytest.mark.parametrize("stop", ["killed", "locked"])
def test_an_everything_run_stopped_after_its_reset_is_followed_by_everything(env, monkeypatch, stop):
    """C3-F2 step 4: the reset of an "everything" run empties collided_by_chunk. A run that is "everything" only by a
    full clock change and stops between that reset and its first chunk may be followed by a batch that makes the
    change local; the next run must still decode everything, or a chunk outside its range keeps its rows and loses
    its count, and an import that deletes those export rows requests nothing (review r2)."""
    end = ms(2026, 2, 15)
    ring = Ring(WEEKS_CUT)
    stamps = [ms(2026, 2, 3, h, 0, 30) for h in range(1, 7)]
    with tx() as c:                                 # export rows on the same instants: the ring's rows collide
        c.executemany("INSERT INTO temperature (timestamp, skin_temp, ring_id) VALUES (?, 36.6, NULL)",
                      [(db.sql_datetime(utc(t).replace(tzinfo=None)),) for t in stamps])
    records = anchors_every(WEEKS_CUT, WEEKS_CUT + 10 * MIN, end) + [sleep_temp(WEEKS_CUT, t) for t in stamps]
    ring.upload(ordered(records), received_ms=end + 5 * MIN)
    ring.run()
    assert state(ring.id)["collided_rows"] == 6
    # a phone anchor 2 minutes early against the ring's clock: a segment of its own, a full change
    ring.upload([], received_ms=end + 2 * HOUR + MIN,
                phone_anchor=(end - WEEKS_CUT + 2 * HOUR, end + 2 * HOUR - 2 * MIN))

    def killed(self, k):
        raise Killed()

    monkeypatch.setattr(pipeline._Run, "emit", killed if stop == "killed" else _lock_error)
    if stop == "killed":
        with pytest.raises(Killed):
            ring.run()
    else:
        assert ring.run().stopped_on_lock
    s = state(ring.id)
    assert (s["collided_rows"], s["redecode_from_ms"]) == (0, WEEKS_CUT)
    monkeypatch.undo()
    monkeypatch.setattr(pipeline, "CHUNK_PAUSE_S", 0)
    # the ring's next anchor, 3 minutes behind: the phone anchor joins the ring's segment and the change is local
    ring.upload([anchor(end - WEEKS_CUT + 3 * HOUR, end + 3 * HOUR - 3 * MIN)], received_ms=end + 3 * HOUR + MIN)
    assert ring.run().full
    snap, _ = ring.check()
    assert (snap["counters"]["collided_rows"], snap["collided_by_chunk"]) == (6, {"2026-02-02": 6})


def test_a_lock_at_step_6_reports_the_chunks_the_run_wrote(env, monkeypatch):
    """Amendment 1 F3-3: a lock at the final update stops the run; its report still says what it wrote."""
    ring = weeks_ring(10)
    monkeypatch.setattr(pipeline._Run, "finish", _lock_error)
    assert ring.run() == pipeline.DecodeReport(WEEKS_CUT, 3, 0, True, True, False)
    assert state(ring.id)["lock_stops"] == 1


def test_a_row_at_a_chunks_first_instant_is_replaced_when_the_chunk_is_emitted_again(env):
    """Step 5d deletes the chunk's rows from its first instant on, and step 5c keeps a row only in the chunk whose
    range holds it: a reading and a heart-rate bin at 00:00:00 of chunk 1 are replaced, not counted as collisions
    when chunk 0 is emitted again."""
    ring = Ring(WEEKS_CUT)
    end = WEEKS_CUT + 10 * DAY
    edge = [sleep_temp(WEEKS_CUT, ms(2026, 2, 9)), beats_record(WEEKS_CUT, ms(2026, 2, 8, 23, 59, 59), count=30)]
    ring.upload(ordered(weeks_records(WEEKS_CUT + 10 * MIN, end) + edge), received_ms=end + 5 * MIN)
    ring.run()
    assert ("2026-02-09 00:00:00.000000", 35.5) in ring.temperature()
    assert rows("SELECT timestamp FROM heart_rate WHERE ring_id = ?", (ring.id,)) == [("2026-02-09 00:00:00.000000",)]
    ring.upload([sleep_temp(WEEKS_CUT, ms(2026, 2, 10, 12, 15, 1))], received_ms=ring.now + 1000)
    report = ring.run()
    assert not report.full and report.chunks_written == 2               # chunks 0 and 1
    snap, _ = ring.check()
    assert snap["collided_by_chunk"] == {} and snap["counters"]["collided_rows"] == 0


def test_a_chunk_waits_for_the_data_write_lock(env):
    """Step 5d: a chunk is written only under the data-write lock (an import holds it for its whole body)."""
    from backend.src.datalock import data_write_lock
    ring = weeks_ring(3)
    reports = []
    with data_write_lock:
        worker = threading.Thread(target=lambda: reports.append(ring.run()))
        worker.start()
        worker.join(1.0)
        assert worker.is_alive() and ring.temperature() == []
    worker.join(30)
    assert reports[0].chunks_written == 2 and len(ring.temperature()) == 3 * 24 - 1


def _fail_chunk_1(monkeypatch):
    real = pipeline._Run.derive_chunk

    def failing(self, k):
        if self.chunk_start(k) == date(2026, 2, 9):
            raise RuntimeError("injected")
        return real(self, k)

    monkeypatch.setattr(pipeline._Run, "derive_chunk", failing)


def test_a_failed_chunk_not_yet_due_is_skipped_inside_the_range(env, monkeypatch):
    """v3 step 5: a failed chunk whose retry is not due is skipped even when the run's range holds it."""
    ring = weeks_ring(18)
    _fail_chunk_1(monkeypatch)
    t1 = ring.now + 1000
    ring.run(t1)
    monkeypatch.undo()
    monkeypatch.setattr(pipeline, "CHUNK_PAUSE_S", 0)
    ring.upload([sleep_temp(WEEKS_CUT, ms(2026, 2, 10, 12, 15, 1))], received_ms=t1 + 1000)
    report = ring.run(t1 + HOUR)
    assert (report.chunks_written, report.chunks_failed) == (2, 0)      # chunks 0 and 2; chunk 1 waits
    assert temps_between(ring, "2026-02-09", "2026-02-16") == []
    assert list(json.loads(state(ring.id)["failed_chunks"])) == ["2026-02-09"]


def test_an_everything_run_keeps_the_collided_count_of_a_waiting_failed_chunk(env, monkeypatch):
    """C3-F2 step 4: an "everything" run empties collided_by_chunk but keeps the entry of a failed chunk it skips;
    that chunk keeps its rows, so its count stays true and collided_rows stays the sum."""
    ring = weeks_ring(18)
    with tx() as c:
        c.execute("INSERT INTO temperature (timestamp, skin_temp, ring_id) VALUES (?, 1.0, NULL)",
                  ("2026-02-10 12:00:30.000000",))
    ring.run()
    assert json.loads(state(ring.id)["collided_by_chunk"]) == {"2026-02-09": 1}
    _fail_chunk_1(monkeypatch)
    ring.upload([sleep_temp(WEEKS_CUT, ms(2026, 2, 10, 12, 15, 1))], received_ms=ring.now + 1000)
    t1 = ring.now + 1000
    assert ring.run(t1).chunks_failed == 1
    with tx() as c:
        store.request_redecode(c, ring.id, WEEKS_CUT)
    report = ring.run(t1 + HOUR)
    assert report.full and (report.chunks_written, report.chunks_failed) == (3, 0)
    s = state(ring.id)
    assert (json.loads(s["collided_by_chunk"]), s["collided_rows"]) == ({"2026-02-09": 1}, 1)


def test_the_examined_records_are_not_all_held_at_once(env, monkeypatch):
    """Step 3 after a backlog: an append reaches every batch received since the old last anchor less W; the run
    examines them a page at a time (keeping ids), so its memory does not grow with the backlog (review r1)."""
    ring = weeks_ring(2)
    ring.run()
    for day in range(3, 13):
        ring.upload(weeks_records(WEEKS_CUT + (day - 1) * DAY + 10 * MIN, WEEKS_CUT + day * DAY),
                    received_ms=WEEKS_CUT + day * DAY + 5 * MIN)
    live, peak = [0], [0]

    class Counted(pipeline._Rec):
        def __init__(self, *args):
            super().__init__(*args)
            live[0] += 1
            peak[0] = max(peak[0], live[0])

        def __del__(self):
            live[0] -= 1

    real = pipeline._Run.decide

    def decide(self):
        peak[0] = live[0]
        real(self)
        decide.peak = peak[0]

    monkeypatch.setattr(pipeline, "_Rec", Counted)
    monkeypatch.setattr(pipeline, "RECORD_PAGE_SIZE", 20)               # one page of records is held
    monkeypatch.setattr(pipeline._Run, "decide", decide)
    assert not ring.run().full
    examined = rows("SELECT COUNT(*) FROM ring_record WHERE ring_id = ?", (ring.id,))[0][0]
    assert examined > 2000 and decide.peak < 50, decide.peak
    ring.check()


def test_another_writer_commits_while_the_run_dates_records(env, monkeypatch):
    """No read stays open while the run dates records (steps 3 and 5): with a rollback journal an open SELECT holds a
    shared lock, and every other writer's COMMIT (an upload, an import) waits until the run's cursor is done; over a
    long backlog that is seconds (review r2). Here another connection commits without waiting at every 100th date."""
    from backend.src import database
    ring = weeks_ring(2)
    ring.run()
    for day in range(3, 8):
        ring.upload(weeks_records(WEEKS_CUT + (day - 1) * DAY + 10 * MIN, WEEKS_CUT + day * DAY),
                    received_ms=WEEKS_CUT + day * DAY + 5 * MIN)
    with tx() as c:
        c.execute("CREATE TABLE probe_writer (x INTEGER)")
    real = pipeline._Run.date
    calls, refused = [0], []

    def date_(self, table, rec):
        calls[0] += 1
        if calls[0] % 100 == 1:
            other = sqlite3.connect(database.DB_PATH, timeout=0, isolation_level=None)
            try:
                other.execute("BEGIN IMMEDIATE")
                other.execute("INSERT INTO probe_writer VALUES (1)")
                other.execute("COMMIT")
            except sqlite3.OperationalError as e:
                refused.append(str(e))
                if other.in_transaction:
                    other.execute("ROLLBACK")
            finally:
                other.close()
        return real(self, table, rec)

    monkeypatch.setattr(pipeline._Run, "date", date_)
    try:
        report = ring.run()
    finally:
        with tx() as c:
            c.execute("DROP TABLE probe_writer")
    assert not report.full and report.chunks_written == 3 and calls[0] > 1000      # chunks -1, 0 and 1
    assert refused == [], f"{len(refused)} of {calls[0] // 100 + 1} commits refused"
    ring.check()


# --- Intervals: what the pipeline deletes and writes ---------------------------------------------------

def plant_export_rows(days, minute: int = 45) -> list:
    """Export rows (ring_id NULL) at mm:45 of every hour of the given dates: no ring timestamp is there."""
    planted = []
    with tx() as c:
        for d in days:
            for h in range(24):
                stamp = db.sql_datetime(datetime(d.year, d.month, d.day, h, minute))
                c.execute("INSERT INTO temperature (timestamp, skin_temp, ring_id) VALUES (?, 1.0, NULL)", (stamp,))
                planted.append(stamp)
    return planted


def export_temps() -> list:
    return [r[0] for r in rows("SELECT timestamp FROM temperature WHERE ring_id IS NULL ORDER BY timestamp")]


def test_a_later_cutover_and_an_end_remove_only_the_rings_rows(env):
    """v3 D2 with C3-F2: a cutover moved later removes the ring's rows before it (chunks before the new grid's
    chunk 0 included), an end removes those after it; export rows are never touched; counters equal the reference."""
    ring = weeks_ring(18)
    with tx() as c:
        c.execute("UPDATE ring_device SET created_at_ms = ? WHERE id = ?", (ms(2026, 1, 1), ring.id))
    planted = plant_export_rows([date(2026, 2, 2) + timedelta(days=i) for i in range(18)])
    ring.run()
    assert export_temps() == sorted(planted)
    with tx() as c:
        store.set_cutover(c, ring.serial, ms(2026, 2, 12, 9), ring.now, allow_overlap=True)
    report = ring.run()
    assert report.full and report.dirty_from_ms == WEEKS_CUT
    assert ring.temperature()[0][0] == "2026-02-12 09:00:30.000000"
    assert rows("SELECT MIN(timestamp) FROM heart_rate WHERE ring_id = ?", (ring.id,))[0][0] is None \
        or rows("SELECT MIN(timestamp) FROM heart_rate WHERE ring_id = ?", (ring.id,))[0][0] >= "2026-02-12 09"
    assert export_temps() == sorted(planted)
    snap, _ = ring.check()
    assert snap["counters"]["outside_interval_records"] > 0

    with tx() as c:
        store.end_ownership(c, ring.serial, ms(2026, 2, 17, 15), ring.now, force=True)
    report = ring.run()
    assert report.full
    assert ring.temperature()[-1][0] == "2026-02-17 14:00:30.000000"
    assert export_temps() == sorted(planted)
    ring.upload(weeks_records(ms(2026, 2, 20, 0, 10), ms(2026, 2, 22)), received_ms=ms(2026, 2, 22, 0, 5))
    report = ring.run()
    assert not report.full and report.chunks_written >= 1
    assert ring.temperature()[-1][0] == "2026-02-17 14:00:30.000000"     # an ended interval writes nothing after
    assert export_temps() == sorted(planted)
    ring.check()


@pytest.mark.parametrize("serials", [("PIPEA0001", "PIPEB0001"), ("PIPECASE1", "pipecase1")])
def test_two_rings_never_touch_each_others_rows(env, serials):
    """Two rings with adjacent intervals (the second starts at the first's end), also with serials that differ
    only in case: decoding either leaves every row of the other as it was (sessions by an exact id prefix)."""
    end = ms(2026, 2, 9, 12)
    a = Ring(WEEKS_CUT, serial=serials[0])
    night = (ms(2026, 2, 8, 23), ms(2026, 2, 9, 6, 30))
    a.upload(weeks_records(WEEKS_CUT + 10 * MIN, ms(2026, 2, 10)) + [bedtime(WEEKS_CUT, night[1] + MIN, *night)],
             received_ms=ms(2026, 2, 10, 0, 5))
    a.run()
    with tx() as c:
        store.end_ownership(c, a.serial, end, a.now, force=True)
    b = Ring(end, serial=serials[1])
    assert b.cutover == end and intervals_of(b) == (end, None) and intervals_of(a) == (WEEKS_CUT, end)
    origin = ms(2026, 2, 9)
    night_b = (ms(2026, 2, 13, 23), ms(2026, 2, 14, 6, 30))
    night_a = (ms(2026, 2, 12, 23), ms(2026, 2, 13, 6, 30))
    b.upload(weeks_records(end + 10 * MIN, ms(2026, 2, 16), origin) + [bedtime(origin, night_b[1] + MIN, *night_b)],
             received_ms=ms(2026, 2, 16, 0, 5))
    b.run()
    a.now = b.now
    a.upload([bedtime(WEEKS_CUT, night_a[1] + MIN, *night_a)], received_ms=b.now + 1000)  # outside A's interval
    a.run()
    snap_a, snap_b = a.snapshot(), b.snapshot()
    assert len(snap_a["sessions"]) == 1 and len(snap_b["sessions"]) == 1
    assert max(r[0] for r in snap_a["temperature"]) < "2026-02-09 12" <= min(r[0] for r in snap_b["temperature"])
    for ring, other, other_snap in ((a, b, snap_b), (b, a, snap_a)):
        with tx() as c:
            store.request_redecode(c, ring.id, ring.cutover)
        ring.run()
        assert other.snapshot() == other_snap
        ring.check()
        assert other.snapshot() == other_snap


def intervals_of(ring: Ring):
    conn = db.connect()
    try:
        return intervals.ring_interval(conn, ring.id)
    finally:
        conn.close()


def test_an_unknown_zone_name_uses_the_offset_sent_with_it(env):
    """a2 B-E2 and C3-A2: a zone name this machine does not know is a fixed offset (19800 s: UTC + 5:30)."""
    cut = ms(2026, 2, 2)
    ring = Ring(cut, tz="Mars/Olympus_Mons", utc_offset_s=19800)
    records = anchors_every(cut, cut + 10 * MIN, ms(2026, 2, 3)) + [sleep_temp(cut, ms(2026, 2, 2, 20, 0, 30))]
    ring.upload(ordered(records), received_ms=ms(2026, 2, 3, 0, 5))
    ring.run()
    assert ring.temperature() == [("2026-02-03 01:30:30.000000", 35.5)]
    ring.upload(ordered(anchors_every(cut, ms(2026, 2, 3, 0, 10), ms(2026, 2, 4))
                        + [sleep_temp(cut, ms(2026, 2, 3, 20))]),
                received_ms=ms(2026, 2, 4, 0, 5), tz_log=[tz_entry(ms(2026, 2, 3, 12), "Venus/Base", -3600)])
    ring.run()
    assert ring.temperature()[-1] == ("2026-02-03 19:00:00.000000", 35.5)
    ring.check()


def test_a_record_dated_outside_the_interval_changes_no_row(env):
    """a10 F-5 step 5c: records dated before the cutover or at or after the end (a 0x80 record in the same bin as an
    inside one, a 0x75, a 0x76 dated 7 hours after its window, which lies inside) change no row and no counter but
    outside_interval_records."""
    cut = ms(2026, 2, 2, 12, 2)
    end = ms(2026, 2, 3, 12, 2)
    origin = ms(2026, 2, 2)
    ring = Ring(cut, created_ms=origin - DAY)
    inside = anchors_every(origin, ms(2026, 2, 2, 11), ms(2026, 2, 3, 14))
    inside += [beats_record(origin, ms(2026, 2, 2, 12, 3)), beats_record(origin, ms(2026, 2, 3, 12, 1), ibi=900),
               sleep_temp(origin, ms(2026, 2, 3, 3))]
    ring.upload(ordered(inside), received_ms=ms(2026, 2, 3, 14, 5))
    with tx() as c:
        store.end_ownership(c, ring.serial, end, ring.now, force=False)
    ring.run()
    before = ring.snapshot()
    assert before["heart_rate"] and before["temperature"] and before["sessions"] == []
    outside = [beats_record(origin, ms(2026, 2, 2, 12, 1), ibi=500),
               beats_record(origin, ms(2026, 2, 3, 12, 3), ibi=400),
               sleep_temp(origin, ms(2026, 2, 2, 11, 30), (30.0,)), sleep_temp(origin, ms(2026, 2, 3, 12, 30), (30.0,)),
               bedtime(origin, ms(2026, 2, 3, 12, 30), ms(2026, 2, 3, 1), ms(2026, 2, 3, 5, 30))]   # 7 h late
    ring.upload(ordered(outside), received_ms=ms(2026, 2, 3, 14, 10))
    report = ring.run()
    assert report.chunks_written >= 1
    after = ring.snapshot()
    for key in READINGS + ("sessions",):
        assert after[key] == before[key], key
    expected = dict(before["counters"], outside_interval_records=before["counters"]["outside_interval_records"] + 5)
    assert after["counters"] == expected                    # far_windows counts only records inside I (X P-2)
    ring.check()


def test_after_a_restore_from_before_registration_set_cutover_brings_the_held_records_back(env):
    """
    docs/disaster-restore.md, "Made before the app registered the ring". The restored ring is authorised and has no
    start. The app registers it again at R' with no verified time in the archive, so its start is R'. It then uploads
    what it held, all dated before R': stored, counted outside the interval, nothing decoded. set_cutover back to the
    old start decodes them and deletes no stored record. A start before the authorisation is refused (case A0).
    """
    authorised = WEEKS_CUT - DAY
    again = WEEKS_CUT + 3 * DAY                                  # R': the app registers the ring again
    with tx() as c:
        ring_id = store.authorise_ring(c, SERIAL, authorised)   # what the restored archive holds
    assert rows("SELECT cutover_utc_ms FROM ring_device WHERE id = ?", (ring_id,)) == [(None,)]
    ring = Ring(again, created_ms=authorised)                    # register_ring at R', no verified time
    assert ring.id == ring_id
    assert rows("SELECT cutover_utc_ms FROM ring_device WHERE id = ?", (ring.id,)) == [(again,)]
    held = weeks_records(WEEKS_CUT + 10 * MIN, again - HOUR)     # recorded since the old start, before R'
    ring.upload(held, received_ms=again + 5 * MIN)
    ring.run()
    stored = rows("SELECT * FROM ring_record WHERE ring_id = ? ORDER BY id", (ring.id,))
    assert len(stored) == len(held)
    assert ring.temperature() == [] and state(ring.id)["outside_interval_records"] == len(held)

    with tx() as c, pytest.raises(store.IntervalError) as refused:
        store.set_cutover(c, SERIAL, authorised - MIN, ring.now)
    assert refused.value.reason == "before_created"
    with tx() as c:
        store.set_cutover(c, SERIAL, WEEKS_CUT, ring.now)
    ring.run()
    temps = [r for r in held if r.tag == layouts.TAG_SLEEP_TEMPERATURE]
    assert len(ring.temperature()) == len(temps)
    assert ring.temperature()[0][0] == "2026-02-02 01:00:30.000000"
    assert state(ring.id)["outside_interval_records"] == 0
    assert rows("SELECT * FROM ring_record WHERE ring_id = ? ORDER BY id", (ring.id,)) == stored
    ring.check()


TRUTH_SERIES = sorted(n for n in SERIES if n != "stall" and "tz" not in SERIES[n] and "tz_changes" not in SERIES[n]
                      and n != "dst_fallback")


@pytest.mark.parametrize("seed", SEEDS[:1])
@pytest.mark.parametrize("name", sorted(n for n in SERIES if n != "stall"))
def test_the_final_rows_equal_one_derive_and_the_truth(env, name, seed):
    """F3: the chunked rows equal one derive over everything, except the known limits of a zone change (9, 25 and
    26 hours in these series); for the series in UTC (Lisbon in January) without a stall, they also equal the
    generator's truth: every heart-rate bin, and each night's bounds."""
    syn = synthetic(name, seed)
    ring = synthetic_ring(name)
    replay(syn, ring, planned(syn, "plan", seed), check=False)
    got = assert_equals_one_derive(ring, skip_series="tz_changes" in SERIES[name],
                                   one_bin=name in ("west_over_the_date_line", "east_26_hours"))
    if name not in TRUTH_SERIES:
        return
    truth = {k.astimezone(timezone.utc).replace(tzinfo=None): v for k, v in syn.truth.hr_bins.items()}
    assert {t: bpm for t, bpm, _ in got.heart_rate} == truth
    nights = [(int(n.start_utc.timestamp()), int(n.end_utc.timestamp()), n.day.isoformat())
              for n in syn.truth.nights]
    assert session_bounds(ring) == nights
    assert [s["lowest_heart_rate"] for s in sorted(got.sessions, key=lambda s: s["id"])] == \
        [n.lowest_hr for n in syn.truth.nights]


# --- The import: collisions (N7) and freed timestamps ----------------------------------------------------

def _import(tmp_path, data_dir, temps: dict, name: str) -> None:
    """A real import (WP4's `ingest_export`) of a tiny export: temperatures keyed by UTC instant, zone UTC-4."""
    from test_ring_guards import Export, _clear_retry_state, run_import
    run_import(tmp_path, Export(temp=temps, offset_h=-4), name=name, keep_on_failure=False)
    _clear_retry_state(data_dir)


@pytest.mark.parametrize("export_row", [False, True])
def test_a_clocks_back_night_collides_only_with_export_rows(env, tmp_path, export_row):
    """a4 N7 and C3-D4: a chunk holding both copies of the repeated hour, no export row at a ring timestamp:
    collided_rows 0, and an import that removes an export row writes no request. One export row at a ring
    timestamp (imported before the decode: an import never writes over a ring row): collided_rows 1; the import
    that removes it requests a re-decode, after which the ring's reading is there."""
    cut = ms(2026, 10, 31, 12)
    ring = Ring(cut, tz="America/New_York")
    bracket = {datetime(2026, 10, 20, 12, tzinfo=timezone.utc): 33.0,
               datetime(2026, 11, 10, 12, tzinfo=timezone.utc): 33.0}
    first = dict(bracket)
    if export_row:
        first[datetime(2026, 11, 1, 5, 20, 30, tzinfo=timezone.utc)] = 20.0      # local 01:20:30 (EDT)
    else:
        first[datetime(2026, 10, 25, 12, tzinfo=timezone.utc)] = 33.5
    _import(tmp_path, env.data_dir, first, "first.zip")
    records = anchors_every(cut, cut + 10 * MIN, ms(2026, 11, 1, 12))
    records += [sleep_temp(cut, t + 30_000, (35.0 + (t - ms(2026, 11, 1, 4)) / HOUR / 10,))
                for t in range(ms(2026, 11, 1, 4), ms(2026, 11, 1, 7, 1), 10 * MIN)]
    ring.upload(ordered(records), received_ms=ms(2026, 11, 1, 12, 5))
    ring.run()
    repeated = temps_between(ring, "2026-11-01 01:00", "2026-11-01 02:00")
    s = state(ring.id)
    if export_row:
        assert len(repeated) == 5 and "2026-11-01 01:20:30.000000" not in dict(repeated)
        assert s["collided_rows"] == 1 and sum(json.loads(s["collided_by_chunk"]).values()) == 1
        assert rows("SELECT skin_temp, ring_id FROM temperature WHERE timestamp = ?",
                    ("2026-11-01 01:20:30.000000",)) == [(20.0, None)]
    else:
        assert len(repeated) == 6                                   # one of each pair of copies of the hour
        assert (s["collided_rows"], s["collided_by_chunk"]) == (0, "{}")
    ring.check()
    requests = state(ring.id)["redecode_requests"]
    _import(tmp_path, env.data_dir, bracket, "second.zip")          # removes the third export row
    assert rows("SELECT COUNT(*) FROM temperature WHERE ring_id IS NULL")[0][0] == 2
    s = state(ring.id)
    if not export_row:
        assert (s["redecode_requests"], s["redecode_from_ms"], s["pending"]) == (requests, None, 0)
        return
    assert (s["redecode_requests"], s["redecode_from_ms"], s["pending"]) == (requests + 1, cut, 1)
    assert pipeline.due_rings(ring.now + 2000) == [ring.id]
    ring.run()
    s = state(ring.id)
    assert (s["collided_rows"], s["redecode_from_ms"], s["pending"]) == (0, None, 0)
    repeated = temps_between(ring, "2026-11-01 01:00", "2026-11-01 02:00")
    assert len(repeated) == 6 and "2026-11-01 01:20:30.000000" in dict(repeated)
    ring.check()
    assert_equals_one_derive(ring)


def test_a_requested_redecode_with_nothing_new_changes_nothing(env):
    """C3-F4: an "everything" run over unchanged records gives the same rows and the same counters."""
    syn = sr.generate(7, START, serial=SYNTH, nights=4, reboots=(2,), upload_delay=(1, 3), clock_records="sync_only")
    ring = synthetic_ring("plain")
    with tx() as c:                                                  # one export row at a ring timestamp
        c.execute("INSERT INTO heart_rate (timestamp, bpm, source, ring_id) VALUES (?, 50, 'awake', NULL)",
                  (db.sql_datetime(min(syn.truth.hr_bins).astimezone(timezone.utc).replace(tzinfo=None)),))
    replay(syn, ring, planned(syn, "plan", 7), check=False)
    before = ring.snapshot()
    assert before["counters"]["collided_rows"] == 1 and before["counters"]["ambiguous_records"] > 0
    with tx() as c:
        store.request_redecode(c, ring.id, ring.cutover)
    report = ring.run()
    assert report.full and report.chunks_written > 0
    assert ring.snapshot() == before


# --- Guard, version, corrupt records, the nights route ---------------------------------------------------

def test_without_the_import_guard_nothing_is_written(env, monkeypatch):
    """Amendment 14 P-4: without `IMPORT_GUARDS_RING_ROWS` no row is written, last_error says so, and the decode
    loop does not start."""
    from backend.src.ingestion import base
    ring = weeks_ring(3)
    for patch in (lambda: monkeypatch.delattr(base, "IMPORT_GUARDS_RING_ROWS"),
                  lambda: monkeypatch.setattr(base, "IMPORT_GUARDS_RING_ROWS", False, raising=False)):
        patch()
        assert ring.run() == pipeline.DecodeReport(None, 0, 0, False, False, False)
        snap = ring.snapshot()
        assert all(snap[t] == [] for t in READINGS) and snap["sessions"] == []
        s = state(ring.id)
        assert (s["last_error"], s["last_batch_pk"], s["pending"], s["decoder_version"]) == (
            pipeline.GUARD_MISSING_ERROR, 0, 1, 0)
        asyncio.run(asyncio.wait_for(pipeline.decode_loop(interval_s=0.01), 5))     # returns at once
    monkeypatch.setattr(base, "IMPORT_GUARDS_RING_ROWS", True)
    ring.run()
    assert state(ring.id)["last_error"] is None and ring.temperature()


def test_a_decoder_version_bump_decodes_everything_again(env, monkeypatch):
    """v3 F1: a new DECODER_VERSION makes the ring due, re-decodes everything and clears failed_chunks first, also
    an entry whose retry is not due: a chunk that fails again starts a new entry (fails 1)."""
    ring = weeks_ring(18)
    real = pipeline._Run.derive_chunk
    monkeypatch.setattr(pipeline._Run, "derive_chunk", lambda self, k: (_ for _ in ()).throw(RuntimeError())
                        if self.chunk_start(k) == date(2026, 2, 9) else real(self, k))
    t1 = ring.now + 1000
    ring.run(t1)
    ring.run(t1 + DAY)
    assert json.loads(state(ring.id)["failed_chunks"])["2026-02-09"]["fails"] == 2
    assert pipeline.due_rings(t1 + DAY + HOUR) == []
    version = layouts.DECODER_VERSION
    monkeypatch.setattr(layouts, "DECODER_VERSION", version + 1)
    assert pipeline.due_rings(t1 + DAY + HOUR) == [ring.id]
    report = ring.run(t1 + DAY + HOUR)                              # the entry is not due; it is cleared anyway
    assert report.full and (report.chunks_written, report.chunks_failed) == (3, 1)
    assert json.loads(state(ring.id)["failed_chunks"]) == {
        "2026-02-09": {"error": "RuntimeError", "fails": 1, "next_try_at_ms": t1 + 2 * DAY + HOUR}}

    monkeypatch.setattr(pipeline._Run, "derive_chunk", real)
    monkeypatch.setattr(layouts, "DECODER_VERSION", version + 2)
    report = ring.run(t1 + DAY + 2 * HOUR)
    assert report.full and report.chunks_written == 4
    s = state(ring.id)
    assert (s["failed_chunks"], s["decoder_version"], s["last_error"]) == ("{}", version + 2, None)
    assert len(ring.temperature()) == 18 * 24 - 1
    ring.check(t1 + DAY + 2 * HOUR)


def test_a_new_zone_data_version_decodes_everything_with_the_zones_loaded_again(env, monkeypatch):
    """Amendment 14 F-2 (H12): the zone data version is stored by each run; a different one forces "everything",
    and the zones are loaded again (a fresh `ZoneInfo`), so the rows follow the new rules."""
    import zoneinfo
    ring = weeks_ring(3)
    version = ["test-2026a"]
    monkeypatch.setattr(pipeline, "zone_data_version", lambda: version[0])
    ring.run()
    assert state(ring.id)["zone_data_version"] == "test-2026a"
    ring.upload([sleep_temp(WEEKS_CUT, ms(2026, 2, 4, 12, 15, 1))], received_ms=ring.now + 1000)
    paris = zoneinfo.ZoneInfo("Europe/Paris")
    assert not ring.run().full
    assert zoneinfo.ZoneInfo("Europe/Paris") is paris                  # same version: the cache is kept
    version[0] = "test-2026b"
    report = ring.run()
    assert report.full and report.chunks_written == 2 and report.dirty_from_ms == WEEKS_CUT
    assert zoneinfo.ZoneInfo("Europe/Paris") is not paris
    assert state(ring.id)["zone_data_version"] == "test-2026b"
    assert not ring.run().full and pipeline.due_rings(ring.now + 2000) == []
    ring.check()


def test_a_corrupt_record_is_logged_and_the_rest_decodes(env):
    """C3-F2 step 5b: a record whose body fails to decode is one ring_decode_error row; nothing else changes."""
    ring = Ring(WEEKS_CUT)
    records = weeks_records(WEEKS_CUT + 10 * MIN, ms(2026, 2, 4))
    bad = wrec(ms(2026, 2, 3, 3, 15) - WEEKS_CUT, layouts.TAG_SLEEP_TEMPERATURE, b"\x01\x02\x03")
    ring.upload(ordered(records + [bad]), received_ms=ms(2026, 2, 4, 0, 5))
    report = ring.run()
    assert (report.chunks_written, report.chunks_failed) == (2, 0)
    bad_id = rows("SELECT id FROM ring_record WHERE body = ?", (b"\x01\x02\x03",))[0][0]
    assert rows("SELECT record_id, decoder_version, error FROM ring_decode_error") == [
        (bad_id, layouts.DECODER_VERSION, "LayoutError")]
    assert len(ring.temperature()) == 2 * 24 - 1
    ring.check()
    assert rows("SELECT record_id FROM ring_decode_error") == [(bad_id,)]


def test_a_record_that_decodes_again_loses_its_error_row(env, monkeypatch):
    """v3 F3 step 5b: "A record that now decodes has its error row deleted" (here after a decoder version bump)."""
    ring = Ring(WEEKS_CUT)
    probe = sleep_temp(WEEKS_CUT, ms(2026, 2, 3, 3, 15), (36.6,))
    ring.upload(ordered(weeks_records(WEEKS_CUT + 10 * MIN, ms(2026, 2, 4)) + [probe]),
                received_ms=ms(2026, 2, 4, 0, 5))
    real = layouts.decode_record

    def old_decoder(tag, body):
        if body == probe.body:
            raise layouts.LayoutError("injected")
        return real(tag, body)

    monkeypatch.setattr(layouts, "decode_record", old_decoder)
    ring.run()
    probe_id = rows("SELECT id FROM ring_record WHERE body = ?", (probe.body,))[0][0]
    assert rows("SELECT record_id, error FROM ring_decode_error") == [(probe_id, "LayoutError")]
    assert "2026-02-03 03:15:00.000000" not in dict(ring.temperature())

    monkeypatch.setattr(layouts, "decode_record", real)
    monkeypatch.setattr(layouts, "DECODER_VERSION", layouts.DECODER_VERSION + 1)
    assert ring.run().full
    assert rows("SELECT record_id FROM ring_decode_error") == []
    assert dict(ring.temperature())["2026-02-03 03:15:00.000000"] == 36.6
    ring.check()


def test_an_incremental_run_dates_only_the_error_rows_it_changed(env, monkeypatch):
    """Final audit gap-g2-1: step 6's sweep of error rows dated every one of them on every run. An incremental run
    now dates only records whose result it changed; a full run still dates them all."""
    ring = Ring(WEEKS_CUT)
    bad = wrec(ms(2026, 2, 3, 3, 15) - WEEKS_CUT, layouts.TAG_SLEEP_TEMPERATURE, b"\x01\x02\x03")
    ring.upload(ordered(weeks_records(WEEKS_CUT + 10 * MIN, ms(2026, 2, 4)) + [bad]), received_ms=ms(2026, 2, 4, 0, 5))
    ring.run()
    bad_id = rows("SELECT id FROM ring_record WHERE body = ?", (bad.body,))[0][0]
    swept = []
    real = pipeline._Run.dated_inside
    monkeypatch.setattr(pipeline._Run, "dated_inside", lambda self, rec: swept.append(rec.id) or real(self, rec))
    ring.upload(ordered(weeks_records(ms(2026, 2, 4) + 10 * MIN, ms(2026, 2, 5))), received_ms=ms(2026, 2, 5, 0, 5))
    assert not ring.run().full and swept == []
    with tx() as c:
        store.request_redecode(c, ring.id, WEEKS_CUT)
    assert ring.run().full and swept == [bad_id]
    assert rows("SELECT record_id FROM ring_decode_error") == [(bad_id,)]
    ring.check()


def test_an_incremental_run_writes_no_error_row_for_a_record_dated_before_the_cutover(env):
    """Heavy audit server-1: chunks -1 and 0 load records up to two days before the cutover. A full run's sweep
    removed a corrupt one's error row, but an incremental run re-wrote it and its bounded sweep (gap-g2-1) never
    dated it, so status showed a failed record a decode from scratch does not have."""
    origin = WEEKS_CUT - 10 * DAY
    ring = Ring(WEEKS_CUT)
    records = anchors_every(origin, WEEKS_CUT - 2 * DAY, WEEKS_CUT + DAY)
    records += [sleep_temp(origin, WEEKS_CUT + h * HOUR + 30_000) for h in range(24)]
    bad = wrec(WEEKS_CUT - 2 * HOUR - origin, layouts.TAG_SLEEP_TEMPERATURE, b"\x01\x02\x03")
    ring.upload(ordered(records + [bad]), received_ms=WEEKS_CUT + DAY + 5 * MIN)
    assert ring.run().full
    assert rows("SELECT record_id FROM ring_decode_error") == []
    more = anchors_every(origin, WEEKS_CUT + DAY + 10 * MIN, WEEKS_CUT + 2 * DAY)
    more += [sleep_temp(origin, WEEKS_CUT + DAY + h * HOUR + 30_000) for h in range(1, 24)]
    ring.upload(ordered(more), received_ms=WEEKS_CUT + 2 * DAY + 5 * MIN)
    assert not ring.run().full
    assert rows("SELECT record_id FROM ring_decode_error") == []
    with contextlib.closing(db.connect()) as c:
        assert store.ring_object(c, ring.serial)["decode"]["failed_records"] == 0
    ring.check()


def test_an_incremental_run_drops_the_error_row_of_a_record_it_re_dates_before_the_cutover(env):
    """WP-S1 review minor 1: the incremental sweep is the only step that removes this row, since no chunk records an
    error for a record dated before the cutover. An inserted anchor moves a corrupt record from cutover+1 min to
    cutover-3.8 min."""
    cut = ms(2026, 2, 2)
    ring = Ring(cut)
    bad = wrec(116 * MIN + 12_000, layouts.TAG_TEMPERATURE, b"\x01")     # ring 1 h 56.2 min
    ring.upload([anchor(0, cut - 2 * HOUR), bad, anchor(4 * HOUR, cut + 2 * HOUR + 10 * MIN)],
                received_ms=cut + 2 * HOUR + 11 * MIN)
    ring.run()                                                         # 25/24 of the counter: cut + 1.04 min
    bad_id = rows("SELECT id FROM ring_record WHERE body = ?", (bad.body,))[0][0]
    assert rows("SELECT record_id FROM ring_decode_error") == [(bad_id,)]
    assert state(ring.id)["outside_interval_records"] == 1          # the anchor at ring 0
    ring.check()
    ring.upload([anchor(2 * HOUR, cut)], received_ms=cut + 2 * HOUR + 12 * MIN)
    report = ring.run()                                                # 1:1 up to the new anchor: cut - 3.8 min
    assert not report.full and state(ring.id)["outside_interval_records"] == 2
    assert rows("SELECT record_id FROM ring_decode_error") == []
    ring.check()


@pytest.mark.parametrize("start, chunks", [
    (ms(2026, 2, 9, 4, 40), 3),                     # exactly 20 minutes: a session, and rule (b) reaches chunk 1
    (ms(2026, 2, 9, 4, 40, 0, 100_000), 2),         # 19 min 59.9 s: no session, and rule (b) does not count it
])
def test_rule_b_counts_a_window_of_exactly_twenty_minutes(env, start, chunks):
    """Final audit gap-g2-5: amendment 17 F-2 rule (b)'s lower bound, at 20 minutes and 0.1 s under it."""
    ring = Ring(WEEKS_CUT)
    record = ms(2026, 2, 7, 23, 59)
    records = anchors_every(WEEKS_CUT, WEEKS_CUT + 10 * MIN, ms(2026, 2, 7, 23, 50))
    records.append(bedtime(WEEKS_CUT, record, start, ms(2026, 2, 9, 5)))
    ring.upload(ordered(records), received_ms=record + 6 * MIN)
    assert ring.run().chunks_written == chunks
    ring.check()
    assert len(ring.sessions()) == (1 if chunks == 3 else 0)


@pytest.mark.parametrize("change", ["later_cutover", "end"])
def test_an_error_row_goes_when_its_record_leaves_the_interval(env, change):
    """Review r3 minor 4: the error rows are those of corrupt records dated inside the interval, as a decode from
    scratch writes them. A later cutover (whose run starts again from the old one and loads the early record) or an
    end (no chunk of the next run loads the late record) removes that record's row; status counts the other."""
    ring = Ring(WEEKS_CUT)
    early = wrec(ms(2026, 2, 3, 12, 0, 30) - WEEKS_CUT, layouts.TAG_TEMPERATURE, b"\x01")
    late = wrec(ms(2026, 2, 19, 12, 0, 30) - WEEKS_CUT, layouts.TAG_TEMPERATURE, b"\x02")
    ring.upload(ordered(anchors_every(WEEKS_CUT, WEEKS_CUT + 10 * MIN, ms(2026, 2, 20)) + [early, late]),
                received_ms=ms(2026, 2, 20, 0, 5))
    ring.run()
    ids = dict(rows("SELECT body, id FROM ring_record WHERE body IN (?, ?)", (early.body, late.body)))
    assert rows("SELECT record_id, error FROM ring_decode_error ORDER BY 1") == [
        (ids[early.body], "LayoutError"), (ids[late.body], "LayoutError")]
    with tx() as c:
        if change == "later_cutover":
            store.set_cutover(c, ring.serial, ms(2026, 2, 13), ring.now)
        else:
            store.end_ownership(c, ring.serial, ms(2026, 2, 10), ring.now, force=True)
    assert ring.run().full
    kept = late if change == "later_cutover" else early
    assert rows("SELECT record_id FROM ring_decode_error") == [(ids[kept.body],)]
    with contextlib.closing(db.connect()) as c:
        assert store.ring_object(c, ring.serial)["decode"]["failed_records"] == 1
    ring.check()


def test_a_batched_record_longer_than_the_load_margin_fails_its_chunk(env, monkeypatch):
    """a4 N8 point 5: a 0x5d or 0x75 record whose samples span more than the margin fails its chunk (v3:863). No
    record of today's layouts can span a day (a10 F-7), so the limit is lowered here to 4 minutes."""
    monkeypatch.setattr(pipeline, "MAX_SPAN_MS", 4 * MIN)
    ring = Ring(WEEKS_CUT)
    records = weeks_records(WEEKS_CUT + 10 * MIN, ms(2026, 2, 12))
    records.append(sleep_temp(WEEKS_CUT, ms(2026, 2, 10, 3, 5, 10), tuple(35.0 + i / 10 for i in range(10))))  # 270 s
    ring.upload(ordered(records), received_ms=ms(2026, 2, 12, 0, 5))
    report = ring.run()
    assert (report.chunks_written, report.chunks_failed) == (2, 1)
    failed = json.loads(state(ring.id)["failed_chunks"])
    assert list(failed) == ["2026-02-09"] and failed["2026-02-09"]["error"] == "SpanError"
    assert temps_between(ring, "2026-02-09", "2026-02-16") == []
    monkeypatch.setattr(pipeline, "MAX_SPAN_MS", 5 * MIN)
    report = ring.run(ring.now + DAY + 2000)
    assert (report.chunks_written, report.chunks_failed) == (1, 0)
    assert len(temps_between(ring, "2026-02-09", "2026-02-16")) == 3 * 24 + 10


def test_a_decoded_night_is_served_by_the_nights_route(env):
    """The data API reads the ring's sessions like an export's: get_night returns each synthetic night with its
    heart-rate and HRV series."""
    from backend.src import data_api
    syn = synthetic("plain", 3, nights=3)
    ring = synthetic_ring("plain")
    replay(syn, ring, planned(syn, "plan", 3), check=False)
    for night in syn.truth.nights:
        out = data_api.get_night(night.day.isoformat())
        assert [s["id"] for s in out["sessions"]] == [f"ring-{SYNTH}-{int(night.start_utc.timestamp())}"]
        s = out["sessions"][0]
        assert s["is_main"] and s["heart_rate"] and s["hrv"]
        assert s["summary"]["time_in_bed_s"] == int((night.end_utc - night.start_utc).total_seconds())
        assert s["summary"]["lowest_heart_rate"] == night.lowest_hr


# --- The loop --------------------------------------------------------------------------------------------

def test_due_rings_lists_the_rings_a_run_has_work_for(env):
    """v3 F3 "Scheduling": pending, an old decoder version, a request or a due failed chunk; never a ring without a
    cutover; never before next_try_at_ms."""
    with tx() as c:
        store.authorise_ring(c, "NOCUTOVER1", WEEKS_CUT)
    ring = weeks_ring(2)
    now = ring.now + 1000
    assert pipeline.due_rings(now) == [ring.id]
    ring.run(now)
    assert pipeline.due_rings(now) == []
    for sql, args in (("redecode_from_ms = ?", (WEEKS_CUT,)), ("decoder_version = 0", ()),
                      ("failed_chunks = ?", (json.dumps({"2026-02-02": {"fails": 1, "next_try_at_ms": now}}),))):
        with tx() as c:
            c.execute(f"UPDATE ring_decode_state SET {sql} WHERE ring_id = ?", args + (ring.id,))
        assert pipeline.due_rings(now) == [ring.id], sql
        with tx() as c:
            c.execute("UPDATE ring_decode_state SET next_try_at_ms = ? WHERE ring_id = ?", (now + 1, ring.id))
        assert pipeline.due_rings(now) == [], sql
        ring.run(now + 1)
        assert pipeline.due_rings(now + 1) == [], sql
    with tx() as c:
        c.execute("UPDATE ring_decode_state SET failed_chunks = ? WHERE ring_id = ?",
                  (json.dumps({"2026-02-02": {"fails": 1, "next_try_at_ms": now + 10}}), ring.id))
    assert pipeline.due_rings(now + 9) == [] and pipeline.due_rings(now + 10) == [ring.id]


def test_the_decode_loop_decodes_skips_a_tick_under_the_lock_and_stops_when_cancelled(env, monkeypatch):
    """v3 F3 "Scheduling": while the data-write lock is held no run starts; once it is free the due ring is
    decoded; cancelling the task stops the loop."""
    from backend.src.datalock import data_write_lock
    ring = weeks_ring(3)
    held, release = threading.Event(), threading.Event()
    calls = []
    real_run = pipeline.run_decode

    def counted(ring_id, now_ms):
        calls.append((ring_id, threading.current_thread()))
        return real_run(ring_id, now_ms)

    monkeypatch.setattr(pipeline, "run_decode", counted)

    def hold():
        with data_write_lock:
            held.set()
            release.wait(10)

    holder = threading.Thread(target=hold)
    holder.start()
    held.wait(5)

    async def main():
        task = asyncio.create_task(pipeline.decode_loop(interval_s=0.02, now_ms=lambda: ring.now + 1000))
        try:
            await asyncio.sleep(0.3)
            assert calls == [] and state(ring.id)["last_batch_pk"] == 0      # every tick so far was skipped
            release.set()
            for _ in range(500):
                if state(ring.id)["pending"] == 0:
                    break
                await asyncio.sleep(0.02)
            assert not task.done()
        finally:
            release.set()
            task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task

    try:
        asyncio.run(main())
    finally:
        release.set()
        holder.join(10)
    s = state(ring.id)
    assert (s["pending"], s["last_error"]) == (0, None) and len(ring.temperature()) == 3 * 24 - 1
    assert calls and {ring_id for ring_id, _ in calls} == {ring.id}
    assert threading.main_thread() not in {thread for _, thread in calls}     # never on the event loop
    ring.check()


def test_a_role_written_while_the_loop_runs_is_decoded_within_two_ticks(env, monkeypatch):
    """Final audit M2: a server started without a marker decodes nothing; `init-role` written while it runs takes
    effect by the second tick after it, with no restart."""
    import functools

    from backend.src.api import main as api_main
    ring = weeks_ring(3)
    env.set_role(None)
    monkeypatch.setattr(pipeline, "decode_loop", functools.partial(pipeline.decode_loop, interval_s=0.02,
                                                                   now_ms=lambda: ring.now + 1000))
    ticks = []
    read_role = pipeline.role.read_role
    monkeypatch.setattr(pipeline.role, "read_role", lambda: ticks.append(1) or read_role())

    async def until(condition):
        for _ in range(1000):
            if condition():
                return
            await asyncio.sleep(0.01)
        raise AssertionError("timed out")

    async def main():
        async with api_main.lifespan(api_main.app):
            await until(lambda: len(ticks) >= 3)
            assert (state(ring.id)["pending"], state(ring.id)["last_batch_pk"]) == (1, 0)
            env.set_role("live")
            written = len(ticks)
            await until(lambda: len(ticks) >= written + 2)    # the second tick starts after the first one's run
            assert state(ring.id)["pending"] == 0

    asyncio.run(main())
    assert len(ring.temperature()) == 3 * 24 - 1


def test_a_bad_marker_is_logged_once_per_change_not_on_every_tick(env, monkeypatch, caplog):
    """WP-S1 review nit 2: the loop reads the marker on every tick (2,880 a day). A marker that stays malformed warns
    once in 10 ticks; a different problem warns once more, and the recovery is logged once."""
    import logging

    from conftest import plant_special_file
    ticks = []
    read_role = pipeline.role.read_role
    monkeypatch.setattr(pipeline.role, "read_role", lambda: ticks.append(1) or read_role())

    async def ten_ticks():
        ticks.clear()
        loop = asyncio.create_task(pipeline.decode_loop(interval_s=0.001))
        while len(ticks) < 10:
            await asyncio.sleep(0.001)
        loop.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await loop

    def logged():
        return [(r.levelname, r.getMessage()) for r in caplog.records if r.name == "RingRole"]

    env.set_role("LIVE")
    with caplog.at_level(logging.INFO, logger="RingRole"):
        asyncio.run(ten_ticks())
        assert logged() == [("WARNING", "The instance role marker is malformed; treated as no marker.")]
        env.set_role(None)
        plant_special_file(os.path.join(env.data_dir, pipeline.role.MARKER_NAME), "dangling")
        asyncio.run(ten_ticks())
        env.set_role(None)
        env.set_role("live")
        asyncio.run(ten_ticks())
        asyncio.run(ten_ticks())
    assert logged() == [
        ("WARNING", "The instance role marker is malformed; treated as no marker."),
        ("WARNING", "The instance role marker could not be read (OSError); treated as no marker."),
        ("INFO", "The instance role marker is now live."),
    ]


def test_an_anchor_at_an_absurd_ring_ms_leaves_its_window_undated(env):
    """Final audit server-decode-2: an R anchor at ring_ms 10^15 dates a 0x76 next to it, but the window's bounds
    convert to before year 1. The window is undated (counted), no run raises, and later data and a re-decode are
    decoded as usual."""
    cut = ms(2026, 9, 1, 12)
    origin = cut - 10 * DAY
    ring = Ring(cut)
    ring.upload(ordered(anchors_every(origin, cut, cut + 2 * HOUR) + [sleep_temp(origin, cut + 30 * MIN)]),
                received_ms=cut + 2 * HOUR + MIN)
    ring.run()
    big, t = 10 ** 15, cut + 3 * HOUR
    ring.upload([anchor(big, t), wrec(big + 1000, layouts.TAG_BEDTIME,
                                      layouts.encode_bedtime(1_000_000, 1_000_000 + 7 * 36_000))], received_ms=t + MIN)
    ring.run()
    s = state(ring.id)
    assert (s["last_error"], s["fail_count"], s["pending"], s["undated_windows"]) == (None, 0, 0, 1)
    ring.upload(ordered(anchors_every(origin, cut + 4 * HOUR, cut + 6 * HOUR) + [sleep_temp(origin, cut + 5 * HOUR)]),
                received_ms=cut + 6 * HOUR + MIN)
    ring.run()
    assert len(ring.temperature()) == 2
    with tx() as c:
        store.request_redecode(c, ring.id, cut)
    ring.run()
    assert (state(ring.id)["last_error"], len(ring.temperature())) == (None, 2)
    ring.check()


@pytest.mark.parametrize("far", ["ring_ms", "unix_ms"])
def test_a_far_future_phone_anchor_leaves_records_undated(env, far):
    """Final audit critic-far-future-record-cursor-2, server half: a FINAL phone anchor taken from a corrupt record
    (ring_ms 2^53 - 1) dates the true records of a later replay to before year 1; one with a far-future unix_ms dates
    nothing. Those records stay undated, no run raises, and a true anchor afterwards decodes as usual."""
    top = 2 ** 53 - 1
    cut = ms(2026, 9, 1, 12)
    origin = cut - 10 * DAY
    ring = Ring(cut)
    t1 = cut + 2 * HOUR
    w = t1 - 40 * MIN - origin
    c = top if far == "ring_ms" else w
    ring.upload([sleep_temp(origin, origin + c, (36.4,))], received_ms=t1)
    ring.upload([], received_ms=t1 + 1000, phone_anchor=(c, t1) if far == "ring_ms" else (c, top))
    ring.run(t1 + MIN)
    t2 = cut + 8 * HOUR + 30 * MIN
    ring.upload([sleep_temp(origin, origin + w, (36.4,))]
                + [sleep_temp(origin, t1 + k * 30 * MIN, (36.0 + k / 100,)) for k in range(13)], received_ms=t2)
    ring.run(t2 + MIN)
    s = state(ring.id)
    assert (s["last_error"], s["fail_count"], s["pending"]) == (None, 0, 0)
    assert (s["undated_records"], len(ring.temperature())) == (14, 1 if far == "ring_ms" else 0)
    t3 = cut + 10 * HOUR
    ring.upload([sleep_temp(origin, t3 - 10 * MIN, (36.9,))], received_ms=t3)
    ring.upload([], received_ms=t3 + 1000, phone_anchor=(t3 - 10 * MIN - origin, t3 - 10 * MIN))
    ring.run(t3 + MIN)
    s = state(ring.id)
    # ring_ms: the replay's oldest record stays undated, as a10's rule 3 leaves it to the poisoned segment alone
    assert (s["last_error"], s["undated_records"], len(ring.temperature())) == (
        (None, 1, 14) if far == "ring_ms" else (None, 0, 15))
    ring.check(t3 + MIN)


@pytest.mark.parametrize("zones", [("Etc/GMT+12", -43200, "Pacific/Kiritimati", 50400),
                                   ("Europe/Lisbon", 0, "America/Los_Angeles", -28800)])
def test_a_zone_entry_that_arrives_after_the_records_it_covers(env, zones):
    """C3-F2 step 4 (the tz clause): an entry stored after its records were decoded moves them to the new local time
    (-12 to +14 is 26 hours east) and leaves no row at the old local time; equal to the reference and one derive."""
    old_zone, old_offset, new_zone, new_offset = zones
    cut = ms(2026, 2, 2)
    ring = Ring(cut, tz=old_zone, utc_offset_s=old_offset)
    night = (ms(2026, 2, 4, 9), ms(2026, 2, 4, 16, 30))
    records = weeks_records(cut + 10 * MIN, ms(2026, 2, 6)) + [bedtime(cut, night[1] + 5 * MIN, *night)]
    ring.upload(ordered(records), received_ms=ms(2026, 2, 6, 0, 5))
    ring.run()
    probe = ms(2026, 2, 4, 13, 0, 30)
    old_local = db.sql_datetime(utc(probe + old_offset * 1000).replace(tzinfo=None))
    new_local = db.sql_datetime(utc(probe + new_offset * 1000).replace(tzinfo=None))
    value = 34.0 + (probe // HOUR % 50) / 100
    assert dict(ring.temperature())[old_local] == value
    ring.upload([], received_ms=ring.now + 1000, tz_log=[tz_entry(ms(2026, 2, 3, 12), new_zone, new_offset)])
    report = ring.run()
    assert not report.full and report.dirty_from_ms == ms(2026, 2, 3, 12)
    temps = dict(ring.temperature())
    assert temps[new_local] == value and temps.get(old_local) != value
    assert len(temps) == 4 * 24 - 1 - max(0, old_offset - new_offset) // 3600     # westward: repeated hours (N7)
    sessions = ring.sessions()
    assert [s[0] for s in sessions] == [f"ring-{SERIAL}-{night[0] // 1000}"]
    assert sessions[0][1] == utc(night[1] + new_offset * 1000).date().isoformat()
    ring.check()
    assert_equals_one_derive(ring)


@pytest.mark.parametrize("tag, body", [(layouts.TAG_SLEEP_ACM, layouts.encode_sleep_acm([1.0] * 6)),
                                       (layouts.TAG_IBI_AMPLITUDE, layouts.encode_ibi_amplitude([(1000, 8)] * 6)),
                                       (layouts.TAG_ACTIVITY_MET, layouts.encode_activity_met([10] * 13))])
def test_0x72_0x60_and_0x50_count_in_no_record_counter_but_a_malformed_one_is_a_decode_error(env, tag, body):
    """WP-C, WP-E and METRICS-2: 0x72, 0x60 and 0x50 are decoded but left out of the six record counters
    (pipeline.UNCOUNTED_TAGS), so they cannot move a `cli ring status` warning. Records before, inside and long after
    the interval (the last one undated) leave every counter as it was; the one malformed record inside the interval
    is a decode error."""
    short = 1 if tag == layouts.TAG_ACTIVITY_MET else 11
    cut = ms(2026, 2, 2)
    origin = cut - HOUR
    ring = Ring(cut)
    ring.upload(anchors_every(origin, cut - HOUR, cut + 2 * HOUR), received_ms=cut + 2 * HOUR + MIN)
    ring.run()
    before = {k: state(ring.id)[k] for k in COUNTERS}
    assert before["outside_interval_records"] > 0                    # the anchors before the cutover
    times = [cut - 30 * MIN + 30_000 * i for i in range(5)] + [cut + 30 * MIN + 30_000 * i for i in range(5)]
    extra = [wrec(t - origin, tag, body) for t in times + [cut + 40 * DAY]]
    bad = wrec(cut + HOUR - origin, tag, body[:short])
    ring.upload(ordered(extra + [bad]), received_ms=cut + 2 * HOUR + 2 * MIN)
    ring.run()
    assert {k: state(ring.id)[k] for k in COUNTERS} == before
    bad_id = rows("SELECT id FROM ring_record WHERE ring_id = ? AND tag = ? AND length(body) = ?",
                  (ring.id, tag, short))[0][0]
    assert rows("SELECT record_id, error FROM ring_decode_error") == [(bad_id, "LayoutError")]
    ring.check()
