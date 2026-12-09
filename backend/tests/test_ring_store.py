"""
The raw store and the ring tables (backend/src/ring/store.py): design v3 A3, A4, D1, D2 and the WP1 lines
of amendments 1, 2, 3, 10, 14 and 15.

Every test runs the store inside its own `BEGIN IMMEDIATE` on a `ring.db` connection, as the service does,
against the test database. Readings and records here are invented.
"""
import contextlib
import json
import os
import re
import sqlite3
import subprocess
import sys
import textwrap
import uuid
from datetime import datetime, timezone

import pytest

from backend.src.ring import db, store, wire
from backend.src.ring.errors import RingError

SERIAL = "RING0001"
OTHER = "RING0002"
DEVICE = "0a0b0c0d"
SECOND = "1a1b1c1d"
LISBON = "Europe/Lisbon"
NEW_YORK = "America/New_York"
UNKNOWN_ZONE = "Mars/Olympus_Mons"
HOUR = 3_600_000
DAY = 86_400_000
TEXT_FORM = re.compile(r"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{6}")
RING_TABLES = ("ring_device", "ring_upload_batch", "ring_record", "ring_phone_anchor", "ring_timezone",
               "ring_decode_state", "ring_decode_error")


def ms(year, month, day, hour=0, minute=0, second=0) -> int:
    return int(datetime(year, month, day, hour, minute, second, tzinfo=timezone.utc).timestamp() * 1000)


CREATED = ms(2027, 1, 1)
NOW = ms(2027, 1, 15, 12)


@contextlib.contextmanager
def tx():
    """One `BEGIN IMMEDIATE` transaction on a ring.db connection: commit, or roll back when the block raises."""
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
        return conn.execute(sql, args).fetchall()
    finally:
        conn.close()


def one(sql, args=()):
    return rows(sql, args)[0]


def snapshot() -> dict:
    """Every row of the seven ring tables, to prove that something changed nothing."""
    return {table: rows(f"SELECT * FROM {table} ORDER BY rowid") for table in RING_TABLES}


def new_uuid() -> str:
    return str(uuid.uuid4())


def make_header(serial=SERIAL, batch_id=None, session_id=None, seq=0, final=False, anchor=None, battery=None,
                tz_log=(), phone_tz=LISBON, cursor_start=0, cursor_end=0, captured=NOW) -> dict:
    return {
        "v": 1,
        "batch_id": batch_id or new_uuid(),
        "ring": {"serial": serial, "hardware_id": "HW1", "firmware": "1.2.3", "bootloader": None, "api": "2.0"},
        "session": {"id": session_id or new_uuid(), "seq": seq, "final": final, "cursor_start_ms": cursor_start,
                    "cursor_end_ms": cursor_end, "captured_at_ms": captured},
        "phone": {"time_ms": captured, "tz": phone_tz, "utc_offset_s": 0, "app": "test 1.0", "os": "iOS 17.5",
                  "model": "iPhone15,2"},
        "battery": battery,
        "clock_set": None,
        "anchor": anchor,
        "tz_log": list(tz_log),
    }


def rec(ring_ms, tag=0x46, body=b"\x01\x02\x03", ctl=0x11, flags=0x03) -> wire.WireRecord:
    return wire.WireRecord(ring_ms, tag, ctl, flags, body)


def make_body(header: dict, records=()) -> bytes:
    return wire.encode_batch(json.dumps(header, separators=(",", ":")).encode("utf-8"), list(records))


def ingest(records=(), device=DEVICE, now=NOW, sha=None, **header_args):
    """Parses a body as the service does and stores it in one transaction; returns (result, header)."""
    header = make_header(**header_args)
    body = make_body(header, records)
    batch = wire.parse_batch(body)
    with tx() as conn:
        result = store.ingest(conn, device, sha or "s" * 64, batch, now)
    return result, header


def authorise(serial=SERIAL, created=CREATED) -> int:
    with tx() as conn:
        return store.authorise_ring(conn, serial, created)


def register(serial=SERIAL, tz=LISBON, now=CREATED + HOUR, verified=None, attrs=None, offset=0, created=CREATED):
    authorise(serial, created)
    with tx() as conn:
        store.register_ring(conn, serial, attrs or {}, tz, now, verified, utc_offset_s=offset, device_id=DEVICE)
    return one("SELECT id FROM ring_device WHERE serial = ?", (serial,))[0]


def ring_object(serial=SERIAL, now=NOW):
    conn = db.connect()
    try:
        return store.ring_object(conn, serial, now_ms=now)
    finally:
        conn.close()


def add_reading(table, local: datetime, ring_id=None) -> None:
    """One invented heart_rate or temperature row at a local time, in the stored text form."""
    stamp = db.sql_datetime(local)
    with tx() as conn:
        if table == "heart_rate":
            conn.execute("INSERT INTO heart_rate (timestamp, bpm, source, ring_id) VALUES (?, 60, 'test', ?)",
                         (stamp, ring_id))
        else:
            conn.execute("INSERT INTO temperature (timestamp, skin_temp, ring_id) VALUES (?, 33.0, ?)",
                         (stamp, ring_id))


@pytest.fixture
def env(ring_env):
    """Clean ring state, and no reading row of any origin before or after the test."""
    from conftest import _test_data_dir_in_use

    def clear():
        _test_data_dir_in_use()
        with tx() as conn:
            for table in ("heart_rate", "temperature", "ring_battery"):
                conn.execute(f"DELETE FROM {table}")

    clear()
    yield ring_env
    clear()


def refused(code: str):
    return pytest.raises(RingError, match=code)


# --- authorise --------------------------------------------------------------------------------------

def test_authorise_creates_once_and_is_idempotent(env):
    first = authorise(SERIAL, CREATED)
    again = authorise(SERIAL, CREATED + DAY)
    assert first == again
    assert rows("SELECT serial, created_at_ms, cutover_utc_ms FROM ring_device") == [(SERIAL, CREATED, None)]
    assert authorise(OTHER) != first


@pytest.mark.parametrize("serial", ["", "has-dash", "x" * 33, "spa ce", None, 7])
def test_authorise_refuses_a_bad_serial(env, serial):
    with pytest.raises(ValueError):
        authorise(serial)
    assert rows("SELECT * FROM ring_device") == []


# --- ingest: ring state -----------------------------------------------------------------------------

def test_ingest_refuses_an_unauthorised_ring_and_writes_nothing(env):
    with refused("ring_not_authorised") as e:
        ingest([rec(1000)])
    assert e.value.status == 403
    assert all(not table_rows for table_rows in snapshot().values())


def test_ingest_refuses_an_unregistered_ring_and_writes_nothing(env):
    authorise()
    before = snapshot()
    with refused("ring_not_registered") as e:
        ingest([rec(1000)])
    assert e.value.status == 403
    assert snapshot() == before


def test_an_ended_ring_still_stores(env):
    register()
    with tx() as conn:
        store.end_ownership(conn, SERIAL, CREATED + 2 * HOUR, NOW, force=False)
    result, _ = ingest([rec(1000), rec(2000)])
    assert (result.status, result.received, result.new) == ("stored", 2, 2)
    assert one("SELECT COUNT(*) FROM ring_record")[0] == 2


# --- ingest: what one batch writes ------------------------------------------------------------------

def test_ingest_writes_the_batch_the_records_and_the_state_row(env):
    ring_id = register()
    session_id, batch_id = new_uuid(), new_uuid()
    records = [rec(5000, 0x46, b"\xaa", 0x11, 0x03), rec(3000, 0x47, b"", 0x00, 0x01), rec(9000, 0x80, b"\x00" * 255)]
    result, header = ingest(records, sha="ab" * 32, batch_id=batch_id, session_id=session_id, seq=4, final=True,
                            cursor_start=7, cursor_end=9000, captured=NOW - 5)
    assert result == store.IngestResult("stored", 3, 3, SERIAL, 0, 3)

    batch = rows("SELECT id, batch_id, device_id, ring_id, session_id, session_seq, final, captured_at_ms, "
                 "received_at_ms, record_count, new_count, max_ring_ms, body_sha256, cursor_start_ms, cursor_end_ms "
                 "FROM ring_upload_batch")
    assert batch == [(1, batch_id, DEVICE, ring_id, session_id, 4, 1, NOW - 5, NOW, 3, 3, 9000, "ab" * 32, 7, 9000)]
    # The header is stored whole.
    assert json.loads(one("SELECT header FROM ring_upload_batch")[0]) == header
    # The records, in delivery order, with ctl and flags as sent.
    assert rows("SELECT ring_id, tag, ring_ms, body, ctl, flags, batch_pk, seq FROM ring_record ORDER BY id") == [
        (ring_id, 0x46, 5000, b"\xaa", 0x11, 0x03, 1, 0),
        (ring_id, 0x47, 3000, b"", 0x00, 0x01, 1, 1),
        (ring_id, 0x80, 9000, b"\x00" * 255, 0x11, 0x03, 1, 2),
    ]
    # D1: the decode-state row is created with version 0 and pending.
    assert rows("SELECT ring_id, decoder_version, pending, last_batch_pk, redecode_from_ms, redecode_requests "
                "FROM ring_decode_state") == [(ring_id, 0, 1, 0, None, 0)]


def test_the_header_is_readable_through_sqlalchemy(env, app):
    from backend.src.database import SessionLocal
    from backend.src.models import RingUploadBatch

    register()
    _, header = ingest([rec(1)])
    with SessionLocal() as session:
        assert session.query(RingUploadBatch).one().header == header


def test_an_existing_state_row_is_only_marked_pending(env):
    ring_id = register()
    ingest([rec(1)])
    with tx() as conn:
        conn.execute("UPDATE ring_decode_state SET decoder_version = 3, pending = 0, last_batch_pk = 1, "
                     "redecode_from_ms = 55, redecode_requests = 2, collided_rows = 9 WHERE ring_id = ?", (ring_id,))
    ingest([rec(2)])
    assert rows("SELECT decoder_version, pending, last_batch_pk, redecode_from_ms, redecode_requests, collided_rows "
                "FROM ring_decode_state") == [(3, 1, 1, 55, 2, 9)]


def test_a_batch_without_records_is_stored(env):
    register()
    result, _ = ingest([], final=True)
    assert (result.status, result.received, result.new, result.records_total) == ("stored", 0, 0, 0)
    assert rows("SELECT record_count, new_count, max_ring_ms FROM ring_upload_batch") == [(0, 0, None)]
    assert one("SELECT pending FROM ring_decode_state")[0] == 1


def test_8192_records_insert_without_a_parameter_limit_error(env):
    register()
    result, _ = ingest([rec(i, body=i.to_bytes(4, "little")) for i in range(wire.MAX_RECORDS)])
    assert (result.received, result.new, result.records_total) == (8192, 8192, 8192)
    assert one("SELECT COUNT(*), MIN(seq), MAX(seq) FROM ring_record") == (8192, 0, 8191)


# --- ingest: nothing is lost, nothing is replaced ---------------------------------------------------

def test_a_duplicate_batch_writes_nothing(env):
    register()
    batch_id = new_uuid()
    first, _ = ingest([rec(1000), rec(2000)], batch_id=batch_id, sha="a" * 64, now=NOW,
                      tz_log=[{"at_ms": NOW, "tz": LISBON, "utc_offset_s": 0}])
    before = snapshot()
    # The same batch id and body hash again, later, from another device, with other header content.
    again, _ = ingest([rec(1000), rec(2000), rec(3000)], batch_id=batch_id, sha="a" * 64, now=NOW + HOUR,
                      device=SECOND, final=True, anchor={"ring_ms": 1, "unix_ms": 2},
                      battery={"percent": 1, "charging_progress": 0, "charging_recommended": 0, "at_ms": NOW + HOUR},
                      tz_log=[{"at_ms": NOW + 1, "tz": NEW_YORK, "utc_offset_s": -18000}])
    assert first.status == "stored"
    assert again == store.IngestResult("duplicate", 2, 0, SERIAL, first.resume_cursor_ms, 2)
    assert snapshot() == before


def test_a_duplicate_does_not_set_pending_again(env):
    ring_id = register()
    batch_id = new_uuid()
    ingest([rec(1)], batch_id=batch_id, sha="a" * 64)
    with tx() as conn:
        conn.execute("UPDATE ring_decode_state SET pending = 0 WHERE ring_id = ?", (ring_id,))
    ingest([rec(1)], batch_id=batch_id, sha="a" * 64)
    assert one("SELECT pending FROM ring_decode_state")[0] == 0


def test_the_same_batch_id_with_other_content_is_a_conflict_and_changes_nothing(env):
    register()
    batch_id = new_uuid()
    ingest([rec(1000)], batch_id=batch_id, sha="a" * 64)
    before = snapshot()
    with refused("batch_conflict") as e:
        ingest([rec(1000), rec(2000)], batch_id=batch_id, sha="b" * 64)
    assert e.value.status == 409
    assert snapshot() == before


def test_a_batch_id_stored_for_another_ring_is_a_conflict(env):
    register()
    with tx() as conn:
        store.end_ownership(conn, SERIAL, CREATED + 2 * HOUR, NOW, force=False)
    register(OTHER, now=CREATED + 3 * HOUR)
    batch_id = new_uuid()
    ingest([rec(1000)], batch_id=batch_id, sha="a" * 64)
    before = snapshot()
    with refused("batch_conflict"):
        ingest([rec(1000)], serial=OTHER, batch_id=batch_id, sha="a" * 64)
    assert snapshot() == before


def test_a_unique_index_conflict_during_the_insert_is_handled_like_the_check(env, monkeypatch):
    """A3: the conflict is answered from the stored row. The first lookup is made blind to force the insert."""
    register()
    batch_id = new_uuid()
    ingest([rec(1000)], batch_id=batch_id, sha="a" * 64)
    before = snapshot()
    real, calls = store._stored_batch, []

    def blind_once(conn, wanted):
        calls.append(wanted)
        return None if len(calls) == 1 else real(conn, wanted)

    monkeypatch.setattr(store, "_stored_batch", blind_once)
    result, _ = ingest([rec(1000)], batch_id=batch_id, sha="a" * 64)
    assert result.status == "duplicate" and len(calls) == 2
    calls.clear()
    with refused("batch_conflict"):
        ingest([rec(1000)], batch_id=batch_id, sha="c" * 64)
    assert snapshot() == before


def test_a_reupload_by_a_second_device_inserts_nothing_and_changes_no_row(env):
    register()
    first = [rec(1000, ctl=0x11, flags=0x03), rec(2000, ctl=0x22, flags=0x03), rec(3000, 0x47, b"zz", 0x33)]
    ingest(first, device=DEVICE, now=NOW)
    records_before = rows("SELECT * FROM ring_record ORDER BY id")
    first_batch = rows("SELECT * FROM ring_upload_batch")
    # The same records from another device, later, with another ctl and flags (not part of identity).
    again = [rec(1000, ctl=0x00, flags=0x01), rec(2000, ctl=0x99, flags=0x03), rec(3000, 0x47, b"zz", 0x00, 0x01)]
    result, _ = ingest(again, device=SECOND, now=NOW + DAY)
    assert (result.status, result.received, result.new, result.records_total) == ("stored", 3, 0, 3)
    assert rows("SELECT * FROM ring_record ORDER BY id") == records_before
    # The first batch row is untouched; the second is recorded with nothing new.
    assert rows("SELECT * FROM ring_upload_batch WHERE id = 1") == first_batch
    assert rows("SELECT device_id, received_at_ms, record_count, new_count FROM ring_upload_batch WHERE id = 2") == [
        (SECOND, NOW + DAY, 3, 0)]
    # Seen time: every record still belongs to the batch that inserted it.
    assert rows("SELECT DISTINCT batch_pk FROM ring_record") == [(1,)]


def test_overlapping_batches_store_each_record_once(env):
    register()
    first, _ = ingest([rec(1000), rec(2000), rec(3000)])
    second, _ = ingest([rec(2000), rec(3000), rec(4000), rec(5000)], now=NOW + 1)
    assert (first.new, second.new, second.received, second.records_total) == (3, 2, 4, 5)
    assert rows("SELECT ring_ms, batch_pk, seq FROM ring_record ORDER BY id") == [
        (1000, 1, 0), (2000, 1, 1), (3000, 1, 2), (4000, 2, 2), (5000, 2, 3)]
    assert rows("SELECT new_count FROM ring_upload_batch ORDER BY id") == [(3,), (2,)]


def test_a_record_repeated_inside_one_batch_is_stored_once(env):
    register()
    result, _ = ingest([rec(1000), rec(1000), rec(2000), rec(1000)])
    assert (result.received, result.new) == (4, 2)
    assert rows("SELECT ring_ms, seq FROM ring_record ORDER BY id") == [(1000, 0), (2000, 2)]


def test_identity_is_ring_tag_ms_and_body(env):
    ring_id = register()
    with tx() as conn:
        store.end_ownership(conn, SERIAL, CREATED + 2 * HOUR, NOW, force=False)
    other_id = register(OTHER, now=CREATED + 3 * HOUR)
    base = rec(1000, 0x46, b"\x01")
    ingest([base, rec(1000, 0x47, b"\x01"), rec(1001, 0x46, b"\x01"), rec(1000, 0x46, b"\x02"),
            rec(1000, 0x46, b"\x01\x00")])
    result, _ = ingest([base], serial=OTHER)
    assert result.new == 1
    assert one("SELECT COUNT(*) FROM ring_record WHERE ring_id = ?", (ring_id,))[0] == 5
    assert one("SELECT COUNT(*) FROM ring_record WHERE ring_id = ?", (other_id,))[0] == 1


def test_a_failure_after_the_writes_rolls_everything_back(env, monkeypatch):
    register()
    ingest([rec(1)])
    before = snapshot()
    monkeypatch.setattr(store, "_records_total", lambda conn, ring_id: 1 / 0)
    with pytest.raises(ZeroDivisionError):
        ingest([rec(2), rec(3)], final=True, anchor={"ring_ms": 3, "unix_ms": NOW},
               tz_log=[{"at_ms": NOW, "tz": LISBON, "utc_offset_s": 0}])
    assert snapshot() == before


def test_a_process_killed_before_the_commit_leaves_nothing(env, data_dir):
    """The crash case: a child stores a batch inside BEGIN IMMEDIATE and dies without committing."""
    register()
    header = make_header(final=True, anchor={"ring_ms": 2000, "unix_ms": NOW})
    body = make_body(header, [rec(1000), rec(2000)])
    before = snapshot()
    child = textwrap.dedent("""
        import os, sys
        from backend.src.ring import db, store, wire
        batch = wire.parse_batch(bytes.fromhex(sys.argv[1]))
        conn = db.connect()
        conn.execute("BEGIN IMMEDIATE")
        result = store.ingest(conn, "0a0b0c0d", "a" * 64, batch, int(sys.argv[2]))
        assert result.new == 2 and conn.execute("SELECT COUNT(*) FROM ring_record").fetchone()[0] == 2
        sys.stdout.write("written")
        sys.stdout.flush()
        os._exit(9)
    """)
    done = subprocess.run([sys.executable, "-c", child, body.hex(), str(NOW)], capture_output=True, text=True,
                          env=dict(os.environ, CRACKED_OURA_DATA_DIR=data_dir), timeout=120)
    assert (done.returncode, done.stdout) == (9, "written"), done.stderr
    assert snapshot() == before
    # The retry of the same bytes stores the batch completely.
    with tx() as conn:
        result = store.ingest(conn, DEVICE, "a" * 64, wire.parse_batch(body), NOW)
    assert (result.status, result.new) == ("stored", 2)
    assert one("SELECT COUNT(*) FROM ring_phone_anchor")[0] == 1


# --- ingest: time-zone entries, anchor, battery -----------------------------------------------------

def test_tz_entries_in_the_future_or_long_before_the_ring_are_dropped(env):
    ring_id = register()
    entries = [
        {"at_ms": NOW + 600_001, "tz": LISBON, "utc_offset_s": 0},          # more than 10 minutes ahead: dropped
        {"at_ms": NOW + 600_000, "tz": NEW_YORK, "utc_offset_s": -18000},   # exactly 10 minutes ahead: kept
        {"at_ms": CREATED - DAY - 1, "tz": LISBON, "utc_offset_s": 0},      # before created_at less a day: dropped
        {"at_ms": CREATED - DAY, "tz": "Asia/Tokyo", "utc_offset_s": 32400},  # exactly at the bound: kept
        {"at_ms": NOW - HOUR, "tz": UNKNOWN_ZONE, "utc_offset_s": 19800},   # an unknown name is stored as sent
    ]
    result, _ = ingest([], tz_log=entries)
    assert result.status == "stored"  # the batch is still accepted
    stored = rows("SELECT ring_id, at_ms, tz_name, utc_offset_s, device_id, batch_pk FROM ring_timezone "
                  "WHERE batch_pk IS NOT NULL ORDER BY at_ms")
    assert stored == [
        (ring_id, CREATED - DAY, "Asia/Tokyo", 32400, DEVICE, 1),
        (ring_id, NOW - HOUR, UNKNOWN_ZONE, 19800, DEVICE, 1),
        (ring_id, NOW + 600_000, NEW_YORK, -18000, DEVICE, 1),
    ]


def test_a_tz_entry_is_never_replaced(env):
    register()
    ingest([], tz_log=[{"at_ms": NOW, "tz": LISBON, "utc_offset_s": 0}])
    ingest([], device=SECOND, tz_log=[{"at_ms": NOW, "tz": NEW_YORK, "utc_offset_s": -18000},
                                      {"at_ms": NOW + 1, "tz": NEW_YORK, "utc_offset_s": -18000}])
    assert rows("SELECT at_ms, tz_name, device_id, batch_pk FROM ring_timezone WHERE at_ms >= ? ORDER BY at_ms",
                (NOW,)) == [(NOW, LISBON, DEVICE, 1), (NOW + 1, NEW_YORK, SECOND, 2)]


def test_the_anchor_is_stored_once(env):
    ring_id = register()
    anchor = {"ring_ms": 123_456, "unix_ms": NOW - 9}
    ingest([rec(123_456)], final=True, anchor=anchor)
    ingest([], final=True, anchor=anchor, device=SECOND)
    ingest([], final=True, anchor={"ring_ms": 123_456, "unix_ms": NOW - 8})
    assert rows("SELECT ring_id, batch_pk, ring_ms, unix_ms FROM ring_phone_anchor ORDER BY id") == [
        (ring_id, 1, 123_456, NOW - 9), (ring_id, 3, 123_456, NOW - 8)]


def test_a_batch_without_an_anchor_stores_none(env):
    register()
    ingest([rec(1)], final=True, anchor=None)
    assert rows("SELECT * FROM ring_phone_anchor") == []


def test_the_battery_is_updated_only_by_a_newer_reading(env):
    register()

    def battery(percent, at_ms):
        return {"percent": percent, "charging_progress": 0, "charging_recommended": 0, "at_ms": at_ms}

    stored = "SELECT battery_percent, battery_at_ms FROM ring_device"
    ingest([])
    assert rows(stored) == [(None, None)]
    ingest([], battery=battery(80, 5000))
    assert rows(stored) == [(80, 5000)]
    ingest([], battery=battery(10, 4999))   # older: ignored
    ingest([], battery=battery(20, 5000))   # not newer: ignored
    assert rows(stored) == [(80, 5000)]
    ingest([], battery=battery(79, 5001))
    assert rows(stored) == [(79, 5001)]


# --- resume cursor ----------------------------------------------------------------------------------

def test_the_resume_cursor_comes_from_the_newest_batch_that_has_records(env):
    register()
    assert ring_object()["resume_cursor_ms"] == 0
    first, _ = ingest([rec(DAY + 500_000), rec(DAY + 100)])
    assert first.resume_cursor_ms == 500_000
    # A later batch decides even when its records are older (a counter that restarted), floored at 0.
    second, _ = ingest([rec(DAY - 1), rec(7)])
    assert second.resume_cursor_ms == 0
    third, _ = ingest([rec(DAY + 42)])
    assert third.resume_cursor_ms == 42
    # A batch without records does not move it.
    fourth, _ = ingest([], final=True)
    assert fourth.resume_cursor_ms == 42 == ring_object()["resume_cursor_ms"]


# --- registration -----------------------------------------------------------------------------------

def test_register_refuses_an_unauthorised_serial(env):
    with tx() as conn, refused("ring_not_authorised"):
        store.register_ring(conn, SERIAL, {}, LISBON, NOW)
    assert rows("SELECT * FROM ring_device") == []


def test_register_sets_the_cutover_to_the_server_clock(env):
    now = ms(2027, 7, 1, 12)
    ring_id = register(tz=LISBON, now=now, offset=3600,
                       attrs={"hardware_id": "HW9", "firmware": "9.9", "bootloader": "b1", "api": "3"})
    assert rows("SELECT hardware_id, firmware_version, bootloader_version, api_version, registered_at_ms, "
                "cutover_utc_ms, cutover_clamped_from_ms, end_utc_ms FROM ring_device") == [
        ("HW9", "9.9", "b1", "3", now, now, None, None)]
    # cutover_at: that instant as local time in the given zone (Lisbon is UTC+1 in July), in the text form of D2-1.
    text = one("SELECT cutover_at FROM ring_device")[0]
    assert TEXT_FORM.fullmatch(text) and text == "2027-07-01 13:00:00.000000"
    # A ring_timezone entry for the zone is stored at the cutover instant.
    assert rows("SELECT ring_id, at_ms, tz_name, utc_offset_s, device_id, batch_pk FROM ring_timezone") == [
        (ring_id, now, LISBON, 3600, DEVICE, None)]
    assert ring_object()["state"] == "registered"


def test_every_datetime_the_store_writes_has_the_sqlalchemy_text_form(env, app):
    from backend.src.database import SessionLocal
    from backend.src.models import RingDevice

    register(tz=NEW_YORK, now=ms(2027, 2, 1, 17, 30, 5), offset=-18000)
    now = ms(2027, 2, 20)
    ingest([], tz_log=[{"at_ms": ms(2027, 2, 2), "tz": "Asia/Tokyo", "utc_offset_s": 32400}], now=now)
    with tx() as conn:
        store.set_cutover(conn, SERIAL, ms(2027, 2, 1, 18), now)
        store.end_ownership(conn, SERIAL, ms(2027, 2, 3, 0, 0, 7), now, force=False)
    cutover_text, end_text = one("SELECT cutover_at, end_at FROM ring_device")
    assert TEXT_FORM.fullmatch(cutover_text) and TEXT_FORM.fullmatch(end_text)
    with SessionLocal() as session:
        ring = session.query(RingDevice).one()
        assert ring.cutover_at == datetime(2027, 2, 1, 13, 0, 0)      # New York
        assert ring.end_at == datetime(2027, 2, 3, 9, 0, 7)           # Tokyo, from the ring's zone history


def test_the_cutover_is_the_verified_time_when_that_is_earlier(env):
    verified = CREATED + 2 * HOUR
    register(now=NOW, verified=verified)
    assert one("SELECT cutover_utc_ms, registered_at_ms, cutover_clamped_from_ms FROM ring_device") == (
        verified, NOW, None)
    assert one("SELECT at_ms FROM ring_timezone")[0] == verified


def test_a_verified_time_in_the_future_does_not_move_the_cutover_past_now(env):
    register(now=NOW, verified=NOW + DAY)
    assert one("SELECT cutover_utc_ms FROM ring_device")[0] == NOW


def test_the_cutover_is_never_before_another_rings_end(env):
    register(SERIAL, now=CREATED + HOUR)
    end = CREATED + 10 * DAY
    with tx() as conn:
        store.end_ownership(conn, SERIAL, end, NOW, force=False)
    # The new ring's key was verified long before the old ring ended.
    register(OTHER, now=NOW, verified=CREATED + 2 * HOUR)
    assert one("SELECT cutover_utc_ms FROM ring_device WHERE serial = ?", (OTHER,))[0] == end


def test_the_cutover_is_never_before_the_ring_was_authorised(env):
    register(now=NOW, verified=CREATED - 30 * DAY)
    assert one("SELECT cutover_utc_ms FROM ring_device")[0] == CREATED


def test_register_answers_409_while_another_ring_is_registered(env):
    register(SERIAL)
    authorise(OTHER)
    before = snapshot()
    with tx() as conn, refused("another_ring_active") as e:
        store.register_ring(conn, OTHER, {"firmware": "x"}, LISBON, NOW)
    assert e.value.status == 409
    assert snapshot() == before
    # Once the first ring has ended, the second registers.
    with tx() as conn:
        store.end_ownership(conn, SERIAL, CREATED + 2 * HOUR, NOW, force=False)
        store.register_ring(conn, OTHER, {}, LISBON, NOW)
    assert ring_object(OTHER)["state"] == "registered"


def test_registering_again_cannot_move_the_cutover(env):
    register(now=CREATED + HOUR, attrs={"hardware_id": "HW1", "firmware": "1.0", "bootloader": None, "api": "2"})
    fixed = one("SELECT cutover_utc_ms, cutover_at, registered_at_ms, cutover_clamped_from_ms FROM ring_device")
    zones = rows("SELECT * FROM ring_timezone")
    with tx() as conn:
        store.register_ring(conn, SERIAL, {"hardware_id": None, "firmware": "2.0", "bootloader": "b7"}, NEW_YORK,
                            NOW, CREATED + 5, utc_offset_s=-18000, device_id=SECOND)
    assert one("SELECT cutover_utc_ms, cutover_at, registered_at_ms, cutover_clamped_from_ms FROM ring_device") == fixed
    assert rows("SELECT * FROM ring_timezone") == zones
    # Only the device attributes are updated, and a null never erases a stored value.
    assert one("SELECT hardware_id, firmware_version, bootloader_version, api_version FROM ring_device") == (
        "HW1", "2.0", "b7", "2")


def test_registering_an_ended_ring_again_does_not_reopen_it(env):
    register()
    with tx() as conn:
        store.end_ownership(conn, SERIAL, CREATED + 2 * HOUR, NOW, force=False)
        store.register_ring(conn, SERIAL, {"firmware": "3.0"}, LISBON, NOW)
    assert one("SELECT cutover_utc_ms, end_utc_ms, firmware_version FROM ring_device") == (
        CREATED + HOUR, CREATED + 2 * HOUR, "3.0")


def test_registration_with_an_unknown_zone_uses_the_offset(env):
    now = ms(2027, 3, 1, 10)
    ring_id = register(tz=UNKNOWN_ZONE, now=now, offset=19800)
    assert one("SELECT cutover_at FROM ring_device")[0] == "2027-03-01 15:30:00.000000"
    assert rows("SELECT ring_id, at_ms, tz_name, utc_offset_s FROM ring_timezone") == [
        (ring_id, now, UNKNOWN_ZONE, 19800)]
    assert ring_object()["cutover_at"] == "2027-03-01T15:30:00"


@pytest.mark.parametrize("alias", ["localtime", "posixrules"])
def test_a_host_alias_is_not_resolved_as_a_zone(env, alias):
    register(tz=alias, now=ms(2027, 3, 1, 10), offset=-7200)
    assert one("SELECT cutover_at FROM ring_device")[0] == "2027-03-01 08:00:00.000000"


def test_a_zone_that_fails_to_load_falls_back_to_the_offset(env, monkeypatch):
    def gone(name):
        raise OSError("zone file vanished")

    monkeypatch.setattr(store, "ZoneInfo", gone)
    register(tz=LISBON, now=ms(2027, 3, 1, 10), offset=3600)
    assert one("SELECT cutover_at FROM ring_device")[0] == "2027-03-01 11:00:00.000000"


# --- registration: the bound of the newest export reading (C3-A4, a14 A-4, a15 A-4) -----------------

def test_registration_never_sets_a_cutover_before_the_newest_export_reading(env):
    created, verified, now = ms(2027, 1, 1), ms(2027, 1, 2), ms(2027, 1, 20, 12)
    add_reading("heart_rate", datetime(2027, 1, 10, 8, 0, 0))
    add_reading("temperature", datetime(2027, 1, 12, 7, 30, 0))       # the newest, in temperature
    add_reading("heart_rate", datetime(2027, 1, 19, 0, 0, 0), ring_id=77)   # a ring's row does not count
    register(tz=LISBON, now=now, verified=verified, created=created)
    bound = ms(2027, 1, 12, 7, 30, 1)   # Lisbon is UTC in January; one second after the reading
    assert one("SELECT cutover_utc_ms, cutover_clamped_from_ms, registered_at_ms FROM ring_device") == (
        bound, verified, now)
    assert one("SELECT cutover_at FROM ring_device")[0] == "2027-01-12 07:30:01.000000"
    assert one("SELECT at_ms FROM ring_timezone")[0] == bound
    obj = ring_object()
    assert obj["cutover_clamped_from_ms"] == verified
    # a15 A-4: 0 after a clamped registration in one zone, outside a repeated hour.
    assert obj["export_rows_after_cutover"] == 0


def test_the_bound_is_capped_at_now(env):
    now = ms(2027, 1, 20, 12)
    add_reading("heart_rate", datetime(2027, 1, 25, 8, 0, 0))   # written "in the future" (another zone, a wrong clock)
    register(tz=LISBON, now=now, verified=ms(2027, 1, 2))
    assert one("SELECT cutover_utc_ms, cutover_clamped_from_ms FROM ring_device") == (now, ms(2027, 1, 2))


def test_no_clamp_when_the_export_readings_are_older(env):
    add_reading("heart_rate", datetime(2026, 12, 31, 23, 0, 0))
    register(now=NOW, verified=CREATED + HOUR)
    assert one("SELECT cutover_utc_ms, cutover_clamped_from_ms FROM ring_device") == (CREATED + HOUR, None)


def test_a_local_time_that_does_not_exist_gives_the_instant_after_the_gap(env):
    """a14 A-4: 2026-03-08 02:30 does not exist in New York; the cutover is never before L."""
    newest = datetime(2026, 3, 8, 2, 30, 0)
    add_reading("heart_rate", newest)
    register(tz=NEW_YORK, now=ms(2026, 3, 20), verified=ms(2026, 3, 2), created=ms(2026, 3, 1), offset=-14400)
    cutover, cutover_at = one("SELECT cutover_utc_ms, cutover_at FROM ring_device")
    assert cutover == ms(2026, 3, 8, 7, 30, 1)                 # 03:30:01 EDT, the instant after the gap
    assert datetime.fromisoformat(cutover_at) == datetime(2026, 3, 8, 3, 30, 1) >= newest


def test_a_local_time_that_occurs_twice_gives_the_later_occurrence(env):
    add_reading("heart_rate", datetime(2026, 11, 1, 1, 40, 0))
    register(tz=NEW_YORK, now=ms(2026, 11, 20), verified=ms(2026, 10, 2), created=ms(2026, 10, 1), offset=-18000)
    assert one("SELECT cutover_utc_ms FROM ring_device")[0] == ms(2026, 11, 1, 6, 40, 1)   # 01:40:01 EST


def test_the_new_york_repeated_hour_counts_one_row__the_stated_limit(env):
    """
    a15 A-4's vector, and its stated limit: registration at 2026-11-01 01:00 EST (the second 01:00); the
    last Oura reading is stamped 01:40 (EDT, 20 minutes earlier). `cutover_at` is 01:00 and the count is
    1 although the reading is earlier than the start: stored local times cannot tell the two hours apart.
    """
    add_reading("heart_rate", datetime(2026, 11, 1, 1, 40, 0))
    now = ms(2026, 11, 1, 6, 0, 0)
    register(tz=NEW_YORK, now=now, created=ms(2026, 10, 1), offset=-18000)
    obj = ring_object(now=now)
    assert (obj["cutover_utc_ms"], obj["cutover_at"], obj["cutover_clamped_from_ms"]) == (
        now, "2026-11-01T01:00:00", None)
    assert obj["export_rows_after_cutover"] == 1


def test_export_rows_after_cutover_is_counted_inside_the_interval(env):
    """a15 A-4's first vector, with the ring's zone UTC."""
    register(tz="Etc/UTC", now=ms(2026, 6, 1), created=ms(2026, 5, 1))
    assert ring_object()["export_rows_after_cutover"] == 0
    add_reading("heart_rate", datetime(2026, 5, 31, 23, 59, 59))     # before the start
    add_reading("temperature", datetime(2026, 6, 1, 0, 0, 0))        # exactly at the start: not after it
    add_reading("heart_rate", datetime(2026, 6, 15, 8, 0, 0))        # inside
    add_reading("heart_rate", datetime(2026, 6, 16, 8, 0, 0), ring_id=1)   # the ring's own row
    assert ring_object()["export_rows_after_cutover"] == 1
    add_reading("temperature", datetime(2026, 6, 15, 8, 0, 0))       # the same instant in the other table
    assert ring_object()["export_rows_after_cutover"] == 2           # above 0 after an import of later rows

    with tx() as conn:
        store.end_ownership(conn, SERIAL, ms(2026, 6, 20, 12), NOW, force=False)
    for day in range(21, 30):                                        # 216 Oura rows after the end
        for hour in range(24):
            add_reading("heart_rate", datetime(2026, 6, day, hour, 0, 0))
    add_reading("temperature", datetime(2026, 6, 20, 12, 0, 0))      # exactly at end_at: not counted
    assert one("SELECT COUNT(*) FROM heart_rate WHERE timestamp > '2026-06-21'")[0] == 216
    assert ring_object()["export_rows_after_cutover"] == 2
    assert ring_object(OTHER) is None


def test_an_unregistered_ring_counts_no_export_rows(env):
    authorise()
    add_reading("heart_rate", datetime(2027, 6, 15, 8, 0, 0))
    assert ring_object()["export_rows_after_cutover"] == 0


# --- request_redecode (a14 F-6) ---------------------------------------------------------------------

def decode_state():
    return one("SELECT pending, redecode_from_ms, redecode_requests, failed_chunks FROM ring_decode_state")


def test_request_redecode_lowers_never_raises_and_counts(env):
    ring_id = register()
    ingest([rec(1)])
    with tx() as conn:
        conn.execute("UPDATE ring_decode_state SET pending = 0 WHERE ring_id = ?", (ring_id,))
        store.request_redecode(conn, ring_id, 5000)
    assert decode_state()[:3] == (1, 5000, 1)
    with tx() as conn:
        conn.execute("UPDATE ring_decode_state SET pending = 0 WHERE ring_id = ?", (ring_id,))
        store.request_redecode(conn, ring_id, 9000)       # later: the request is counted, the value kept
    assert decode_state()[:3] == (1, 5000, 2)
    with tx() as conn:
        store.request_redecode(conn, ring_id, 5000)       # the value already being served: still counted
    assert decode_state()[:3] == (1, 5000, 3)
    with tx() as conn:
        store.request_redecode(conn, ring_id, 100)
    assert decode_state()[:3] == (1, 100, 4)


def test_request_redecode_touches_only_its_ring(env):
    ring_id = register()
    ingest([rec(1)])
    with tx() as conn:
        store.end_ownership(conn, SERIAL, CREATED + 2 * HOUR, NOW, force=False)
    other_id = register(OTHER, now=CREATED + 3 * HOUR)
    ingest([rec(1)], serial=OTHER)
    before = one("SELECT * FROM ring_decode_state WHERE ring_id = ?", (ring_id,))
    with tx() as conn:
        store.request_redecode(conn, other_id, 77)
    assert one("SELECT * FROM ring_decode_state WHERE ring_id = ?", (ring_id,)) == before
    assert one("SELECT redecode_from_ms, redecode_requests FROM ring_decode_state WHERE ring_id = ?",
               (other_id,)) == (77, 1)


def test_request_redecode_without_a_state_row_creates_nothing(env):
    ring_id = register()
    with tx() as conn:
        store.request_redecode(conn, ring_id, 5)
    assert rows("SELECT * FROM ring_decode_state") == []
    # The first upload then creates the row as "never decoded", which decodes everything.
    ingest([rec(1)])
    assert one("SELECT decoder_version, pending FROM ring_decode_state") == (0, 1)


# --- set_cutover (D2, a1 D2-3, C3-D2, a14 F-6) ------------------------------------------------------

def prepared_ring(cutover=CREATED + 5 * DAY, tz=LISBON):
    """A registered ring with a stored batch, failed chunks and a served state."""
    ring_id = register(now=cutover, tz=tz)
    ingest([rec(1)])
    with tx() as conn:
        conn.execute("UPDATE ring_decode_state SET pending = 0, failed_chunks = ? WHERE ring_id = ?",
                     (json.dumps({"2027-01-08": {"fails": 2, "next_try_at_ms": 1, "error": "ValueError"}}), ring_id))
    return ring_id


def interval_refused(reason: str):
    return pytest.raises(store.IntervalError, match=re.escape(store.INTERVAL_REFUSALS[reason]))


def set_cutover_refused(reason, new, serial=SERIAL, now=NOW, **kwargs):
    before = snapshot()
    with interval_refused(reason) as e, tx() as conn:
        store.set_cutover(conn, serial, new, now, **kwargs)
    assert e.value.reason == reason
    assert snapshot() == before


def test_set_cutover_moves_the_start_and_requests_a_redecode(env):
    cutover = CREATED + 5 * DAY
    prepared_ring(cutover)
    with tx() as conn:
        conn.execute("UPDATE ring_device SET cutover_clamped_from_ms = 123")
    earlier = cutover - DAY
    with tx() as conn:
        store.set_cutover(conn, SERIAL, earlier, NOW)
    assert one("SELECT cutover_utc_ms, cutover_at, cutover_clamped_from_ms FROM ring_device") == (
        earlier, "2027-01-05 00:00:00.000000", None)
    # One request, from the earlier of the old and the new start; failed_chunks emptied.
    assert decode_state() == (1, earlier, 1, "{}")

    later = cutover + DAY
    with tx() as conn:
        conn.execute("UPDATE ring_decode_state SET pending = 0")
        store.set_cutover(conn, SERIAL, later, NOW)
    assert one("SELECT cutover_utc_ms FROM ring_device")[0] == later
    # x = the old start (earlier than the new one); the standing lower request is never raised.
    assert decode_state() == (1, earlier, 2, "{}")


def test_set_cutover_to_a_later_start_requests_from_the_old_start(env):
    cutover = CREATED + 5 * DAY
    prepared_ring(cutover)
    with tx() as conn:
        store.set_cutover(conn, SERIAL, cutover + DAY, NOW)
    assert decode_state() == (1, cutover, 1, "{}")


def test_set_cutover_validation(env):
    cutover = CREATED + 5 * DAY
    prepared_ring(cutover)
    set_cutover_refused("unknown_ring", cutover, serial="NOPE")
    set_cutover_refused("before_created", CREATED - 1)
    set_cutover_refused("in_future", NOW + 1)
    authorise(OTHER)
    set_cutover_refused("not_registered", cutover, serial=OTHER)
    # The bounds themselves are allowed.
    with tx() as conn:
        store.set_cutover(conn, SERIAL, CREATED, NOW)
        store.set_cutover(conn, SERIAL, NOW, NOW)


def test_set_cutover_refuses_inversion(env):
    cutover = CREATED + 5 * DAY
    prepared_ring(cutover)
    end = cutover + DAY
    with tx() as conn:
        store.end_ownership(conn, SERIAL, end, NOW, force=False)
    set_cutover_refused("not_before_end", end)
    set_cutover_refused("not_before_end", end + HOUR)
    with tx() as conn:
        store.set_cutover(conn, SERIAL, end - 1, NOW)
    assert one("SELECT cutover_utc_ms FROM ring_device")[0] == end - 1


def test_set_cutover_refuses_overlap_with_another_ring(env):
    first_start, first_end = CREATED + DAY, CREATED + 5 * DAY
    register(SERIAL, now=first_start)
    with tx() as conn:
        store.end_ownership(conn, SERIAL, first_end, NOW, force=False)
    register(OTHER, now=first_end + DAY)
    ingest([rec(1)], serial=OTHER)
    # The second ring may start exactly at the first one's end, not before it.
    set_cutover_refused("overlap", first_end - 1, serial=OTHER)
    set_cutover_refused("overlap", first_start, serial=OTHER)
    set_cutover_refused("overlap", CREATED, serial=OTHER)
    with tx() as conn:
        store.set_cutover(conn, OTHER, first_end, NOW)
    assert one("SELECT cutover_utc_ms FROM ring_device WHERE serial = ?", (OTHER,))[0] == first_end
    # The first (ended) ring may move inside its own bounds, which never reach the second ring.
    with tx() as conn:
        store.set_cutover(conn, SERIAL, CREATED, NOW)


def test_set_cutover_refuses_a_start_before_the_newest_export_reading(env):
    cutover = CREATED + 5 * DAY                                      # 2027-01-06 00:00 Lisbon
    prepared_ring(cutover)
    add_reading("heart_rate", datetime(2027, 1, 4, 9, 0, 0))
    add_reading("temperature", datetime(2027, 1, 5, 9, 0, 0))        # the newest export row
    add_reading("heart_rate", datetime(2027, 1, 5, 23, 0, 0), ring_id=5)   # a ring's row does not count
    set_cutover_refused("before_export_rows", ms(2027, 1, 5, 8, 59, 59))
    set_cutover_refused("before_export_rows", ms(2027, 1, 4, 12))
    # Not before it: the reading's own time is allowed.
    with tx() as conn:
        store.set_cutover(conn, SERIAL, ms(2027, 1, 5, 9), NOW)
    # --allow-overlap is the only way earlier (C3-D2).
    with tx() as conn:
        store.set_cutover(conn, SERIAL, ms(2027, 1, 4, 12), NOW, allow_overlap=True)
    assert one("SELECT cutover_utc_ms FROM ring_device")[0] == ms(2027, 1, 4, 12)
    assert ring_object()["export_rows_after_cutover"] == 1


def test_set_cutover_compares_export_readings_in_the_rings_zone(env):
    cutover = ms(2027, 1, 6, 12)
    prepared_ring(cutover, tz="Asia/Tokyo")                          # UTC+9
    add_reading("heart_rate", datetime(2027, 1, 6, 15, 0, 0))        # 06:00 UTC
    set_cutover_refused("before_export_rows", ms(2027, 1, 6, 5, 59))   # 14:59 in Tokyo
    with tx() as conn:
        store.set_cutover(conn, SERIAL, ms(2027, 1, 6, 6), NOW)      # 15:00 in Tokyo
    assert one("SELECT cutover_at FROM ring_device")[0] == "2027-01-06 15:00:00.000000"


# --- end_ownership ----------------------------------------------------------------------------------

def end_refused(reason, end, serial=SERIAL, now=NOW, force=False):
    before = snapshot()
    with interval_refused(reason) as e, tx() as conn:
        store.end_ownership(conn, serial, end, now, force)
    assert e.value.reason == reason
    assert snapshot() == before


def test_end_ownership_sets_the_end_and_requests_a_redecode(env):
    cutover = CREATED + 5 * DAY
    prepared_ring(cutover)
    end = cutover + 3 * DAY + 5 * HOUR
    with tx() as conn:
        store.end_ownership(conn, SERIAL, end, NOW, force=False)
    assert one("SELECT end_utc_ms, end_at, cutover_utc_ms FROM ring_device") == (
        end, "2027-01-09 05:00:00.000000", cutover)
    # x = the earlier of "no end" (the cutover) and the new end.
    assert decode_state() == (1, cutover, 1, "{}")
    obj = ring_object()
    assert (obj["state"], obj["end_at"], obj["end_utc_ms"]) == ("ended", "2027-01-09T05:00:00", end)


def test_end_ownership_validation(env):
    cutover = CREATED + 5 * DAY
    prepared_ring(cutover)
    end_refused("unknown_ring", NOW, serial="NOPE")
    authorise(OTHER)
    end_refused("not_registered", NOW, serial=OTHER)
    end_refused("not_after_cutover", cutover)
    end_refused("not_after_cutover", cutover - HOUR)
    end_refused("in_future", NOW + 1)
    with tx() as conn:
        store.end_ownership(conn, SERIAL, NOW, NOW, force=False)       # now itself is allowed
    # There is no way to reopen or move an end.
    end_refused("already_ended", NOW - HOUR)
    end_refused("already_ended", NOW - HOUR, force=True)


@pytest.mark.parametrize("table", ["heart_rate", "temperature", "ring_battery", "sleep_session"])
def test_end_ownership_needs_force_when_decoded_rows_lie_after_the_end(env, table):
    cutover = CREATED + 5 * DAY
    ring_id = prepared_ring(cutover)
    end = ms(2027, 1, 10, 12)
    at = db.sql_datetime(datetime(2027, 1, 10, 12, 0, 0))             # exactly at the end: outside the interval
    with tx() as conn:
        if table == "heart_rate":
            conn.execute("INSERT INTO heart_rate (timestamp, bpm, source, ring_id) VALUES (?, 60, 'ring', ?)",
                         (at, ring_id))
        elif table == "temperature":
            conn.execute("INSERT INTO temperature (timestamp, skin_temp, ring_id) VALUES (?, 33.0, ?)", (at, ring_id))
        elif table == "ring_battery":
            conn.execute("INSERT INTO ring_battery (timestamp, level, charging, in_charger, ring_id) "
                         "VALUES (?, 50, 0, 0, ?)", (at, ring_id))
        else:
            conn.execute("INSERT INTO sleep_session (id, day, bedtime_start) VALUES (?, '2027-01-10', ?)",
                         (f"ring-{SERIAL}-1799582400", at))
    try:
        end_refused("decoded_rows_after_end", end)
        with tx() as conn:
            store.end_ownership(conn, SERIAL, end, NOW, force=True)
        assert one("SELECT end_utc_ms FROM ring_device")[0] == end
    finally:
        with tx() as conn:
            conn.execute("DELETE FROM sleep_session WHERE substr(id, 1, 5) = 'ring-'")


@pytest.mark.parametrize("session_end, needs_force", [
    (datetime(2027, 1, 10, 12, 0, 1), True),       # starts before the end and reaches past it
    (datetime(2027, 1, 10, 12, 0, 0), False),      # ends exactly at the end: inside (a10 F-5 rule 7)
])
def test_end_ownership_counts_a_session_that_straddles_the_end(env, session_end, needs_force):
    """A session that reaches past the new end is not written again after it, so it is a decoded row after the end."""
    cutover = CREATED + 5 * DAY
    prepared_ring(cutover)
    end = ms(2027, 1, 10, 12)
    with tx() as conn:
        conn.execute("INSERT INTO sleep_session (id, day, bedtime_start, bedtime_end) VALUES (?, '2027-01-10', ?, ?)",
                     (f"ring-{SERIAL}-1799560800", db.sql_datetime(datetime(2027, 1, 10, 6)),
                      db.sql_datetime(session_end)))
    try:
        if needs_force:
            end_refused("decoded_rows_after_end", end)
            with tx() as conn:
                store.end_ownership(conn, SERIAL, end, NOW, force=True)
        else:
            with tx() as conn:
                store.end_ownership(conn, SERIAL, end, NOW, force=False)
        assert one("SELECT end_utc_ms FROM ring_device")[0] == end
    finally:
        with tx() as conn:
            conn.execute("DELETE FROM sleep_session WHERE substr(id, 1, 5) = 'ring-'")


def test_end_ownership_ignores_rows_before_the_end_and_rows_of_others(env):
    cutover = CREATED + 5 * DAY
    ring_id = prepared_ring(cutover)
    add_reading("heart_rate", datetime(2027, 1, 10, 11, 59, 59), ring_id=ring_id)   # one second before the end
    add_reading("heart_rate", datetime(2027, 1, 11, 0, 0, 0))                       # an export row
    add_reading("temperature", datetime(2027, 1, 11, 0, 0, 0), ring_id=ring_id + 50)   # another ring's row
    with tx() as conn:
        # A session id that differs only in case is not this ring's (the prefix test is exact).
        conn.execute("INSERT INTO sleep_session (id, day, bedtime_start) VALUES (?, '2027-01-11', ?)",
                     (f"ring-{SERIAL.lower()}-1799625600", db.sql_datetime(datetime(2027, 1, 11))))
    try:
        with tx() as conn:
            store.end_ownership(conn, SERIAL, ms(2027, 1, 10, 12), NOW, force=False)
    finally:
        with tx() as conn:
            conn.execute("DELETE FROM sleep_session WHERE substr(id, 1, 5) = 'ring-'")
    assert one("SELECT end_utc_ms FROM ring_device")[0] == ms(2027, 1, 10, 12)


def test_cutover_at_and_end_at_use_the_rings_zone_history(env):
    """a1 A4-1: the zone in effect at that instant, from ring_timezone; before the first entry, the first."""
    registered = ms(2027, 2, 10, 12)
    register(tz=NEW_YORK, now=registered, offset=-18000, created=ms(2027, 2, 1))
    ingest([], tz_log=[{"at_ms": ms(2027, 2, 12), "tz": "Asia/Tokyo", "utc_offset_s": 32400},
                       {"at_ms": ms(2027, 2, 14), "tz": UNKNOWN_ZONE, "utc_offset_s": 19800}], now=ms(2027, 2, 20))
    now = ms(2027, 2, 20)
    with tx() as conn:
        store.set_cutover(conn, SERIAL, ms(2027, 2, 5, 12), now)       # before the first entry: New York
    assert one("SELECT cutover_at FROM ring_device")[0] == "2027-02-05 07:00:00.000000"
    with tx() as conn:
        store.set_cutover(conn, SERIAL, ms(2027, 2, 13, 12), now)      # Tokyo is in effect
    assert one("SELECT cutover_at FROM ring_device")[0] == "2027-02-13 21:00:00.000000"
    with tx() as conn:
        store.end_ownership(conn, SERIAL, ms(2027, 2, 15, 12), now, force=False)   # the unknown zone: its offset
    assert one("SELECT end_at FROM ring_device")[0] == "2027-02-15 17:30:00.000000"
    obj = ring_object()
    assert (obj["cutover_at"], obj["end_at"]) == ("2027-02-13T21:00:00", "2027-02-15T17:30:00")


def test_each_writer_raises_redecode_requests_by_exactly_one(env):
    """a14 F-6: request_redecode, set-cutover and end-ownership; none ever raises redecode_from_ms."""
    cutover = CREATED + 5 * DAY
    ring_id = prepared_ring(cutover)
    with tx() as conn:
        store.request_redecode(conn, ring_id, CREATED + DAY)          # the standing, lowest request
    counts = [decode_state()[2]]
    with tx() as conn:
        store.set_cutover(conn, SERIAL, cutover + DAY, NOW)
    counts.append(decode_state()[2])
    with tx() as conn:
        store.set_cutover(conn, SERIAL, cutover - DAY, NOW)
    counts.append(decode_state()[2])
    with tx() as conn:
        store.end_ownership(conn, SERIAL, cutover + 2 * DAY, NOW, force=False)
    counts.append(decode_state()[2])
    assert counts == [1, 2, 3, 4]
    assert decode_state()[:2] == (1, CREATED + DAY)


# --- the ring object --------------------------------------------------------------------------------

RING_OBJECT_KEYS = {
    "serial", "hardware_id", "firmware", "state", "registered_at_ms", "cutover_at", "cutover_utc_ms",
    "cutover_clamped_from_ms", "end_at", "end_utc_ms", "battery", "records_total", "resume_cursor_ms",
    "last_upload", "last_new_records_received_ms", "last_record_local", "last_record_utc_ms", "records_24h",
    "volume_warning",
    "export_rows_after_cutover", "decode",
}
DECODE_KEYS = {
    "version", "pending", "last_ok_at_ms", "last_error", "undated_records", "outside_interval_records",
    "approx_dated_records", "ambiguous_records", "collided_rows", "failed_records", "failed_chunks",
    "undated_windows", "far_windows",
}


def test_ring_object_of_an_unknown_serial_is_none(env):
    assert ring_object() is None


def test_ring_object_of_an_authorised_ring(env):
    authorise()
    assert ring_object() == {
        "serial": SERIAL, "hardware_id": None, "firmware": None, "state": "authorised", "registered_at_ms": None,
        "cutover_at": None, "cutover_utc_ms": None, "cutover_clamped_from_ms": None, "end_at": None,
        "end_utc_ms": None, "battery": None, "records_total": 0, "resume_cursor_ms": 0, "last_upload": None,
        "last_new_records_received_ms": None, "last_record_local": None, "last_record_utc_ms": None,
        "records_24h": 0, "volume_warning": False,
        "export_rows_after_cutover": 0,
        "decode": {"version": 0, "pending": False, "last_ok_at_ms": None, "last_error": None, "undated_records": 0,
                   "outside_interval_records": 0, "approx_dated_records": 0, "ambiguous_records": 0,
                   "collided_rows": 0, "failed_records": 0, "failed_chunks": [], "undated_windows": 0,
                   "far_windows": 0},
    }


def test_ring_object_after_uploads(env, ring_env):
    from backend.src.ring import devices

    ring_env.set_role("scratch")
    device_id, _ = devices.create_device("my-phone")
    ring_env.set_role("live")
    registered = CREATED + HOUR
    register(now=registered, attrs={"hardware_id": "HW1", "firmware": "1.2.3"})
    ingest([rec(DAY + 1000), rec(DAY + 2000)], device=device_id, now=NOW - HOUR,
           battery={"percent": 64, "charging_progress": 1, "charging_recommended": 2, "at_ms": NOW - 2 * HOUR})
    ingest([rec(DAY + 2000), rec(DAY + 3000), rec(DAY + 4000)], device=device_id, now=NOW)
    obj = ring_object()
    assert set(obj) == RING_OBJECT_KEYS and set(obj["decode"]) == DECODE_KEYS
    assert "lock_stops" not in obj["decode"]
    assert obj["hardware_id"] == "HW1" and obj["firmware"] == "1.2.3"
    assert obj["state"] == "registered" and obj["registered_at_ms"] == registered
    assert obj["cutover_utc_ms"] == registered and obj["cutover_at"] == "2027-01-01T01:00:00"
    assert obj["battery"] == {"percent": 64, "at_ms": NOW - 2 * HOUR}
    assert obj["records_total"] == 4                                   # SUM(new_count), not the 5 received
    assert obj["resume_cursor_ms"] == 4000
    assert obj["last_upload"] == {"at_ms": NOW, "device": "my-phone", "records": 3}   # that batch's record_count
    assert obj["decode"]["pending"] is True and obj["decode"]["version"] == 0


def test_last_upload_names_an_unlisted_device_by_its_id(env):
    register()
    ingest([rec(1)], device="deadbeef")
    assert ring_object()["last_upload"]["device"] == "deadbeef"


def test_records_24h_and_volume_warning(env):
    register()
    ingest([rec(i) for i in range(5)], now=NOW - DAY - 1)             # older than 24 hours
    ingest([rec(i) for i in range(3)], now=NOW - DAY)                 # exactly 24 hours: inside
    ingest([rec(i) for i in range(10, 14)], now=NOW - HOUR)
    obj = ring_object(now=NOW)
    # Received records are summed (the 3 re-sent ones too), not new ones.
    assert (obj["records_24h"], obj["volume_warning"], obj["records_total"]) == (7, False, 9)
    # The walk stops at the first batch that is older, so an older batch is never added.
    assert ring_object(now=NOW + DAY)["records_24h"] == 0
    with tx() as conn:
        conn.execute("UPDATE ring_upload_batch SET record_count = 399993 WHERE id = 3")
    assert ring_object(now=NOW)["records_24h"] == 399_996 + 0 and not ring_object(now=NOW)["volume_warning"]
    ingest([rec(i) for i in range(20, 24)], now=NOW)
    assert ring_object(now=NOW)["records_24h"] == 400_000 and not ring_object(now=NOW)["volume_warning"]
    ingest([rec(99)], now=NOW)
    assert ring_object(now=NOW)["records_24h"] == 400_001 and ring_object(now=NOW)["volume_warning"] is True


def test_records_24h_uses_the_server_clock_by_default(env, monkeypatch):
    register()
    ingest([rec(1), rec(2)], now=NOW)
    conn = db.connect()
    try:
        monkeypatch.setattr(store, "clock_ms", lambda: NOW + HOUR)
        assert store.ring_object(conn, SERIAL)["records_24h"] == 2
        monkeypatch.setattr(store, "clock_ms", lambda: NOW + DAY + 1)
        assert store.ring_object(conn, SERIAL)["records_24h"] == 0
    finally:
        conn.close()


def test_the_decode_counters_appear_and_failed_records_counts_only_this_ring(env):
    ring_id = register()
    ingest([rec(1), rec(2), rec(3)])
    with tx() as conn:
        store.end_ownership(conn, SERIAL, CREATED + 2 * HOUR, NOW, force=False)
    other_id = register(OTHER, now=CREATED + 3 * HOUR)
    ingest([rec(1), rec(2)], serial=OTHER)
    with tx() as conn:
        conn.execute(
            "UPDATE ring_decode_state SET decoder_version = 4, pending = 0, last_ok_at_ms = 111, last_error = 'busy', "
            "undated_records = 1, outside_interval_records = 2, approx_dated_records = 3, ambiguous_records = 4, "
            "collided_rows = 5, undated_windows = 6, far_windows = 7, lock_stops = 8, failed_chunks = ? "
            "WHERE ring_id = ?",
            (json.dumps({"2027-01-09": {"fails": 1}, "2027-01-02": {"fails": 3}}), ring_id))
        mine = [r[0] for r in conn.execute("SELECT id FROM ring_record WHERE ring_id = ? ORDER BY id", (ring_id,))]
        theirs = [r[0] for r in conn.execute("SELECT id FROM ring_record WHERE ring_id = ?", (other_id,))]
        for record_id in mine[:2] + theirs:
            conn.execute("INSERT INTO ring_decode_error (record_id, decoder_version, error) VALUES (?, 4, 'KeyError')",
                         (record_id,))
    assert ring_object()["decode"] == {
        "version": 4, "pending": False, "last_ok_at_ms": 111, "last_error": "busy", "undated_records": 1,
        "outside_interval_records": 2, "approx_dated_records": 3, "ambiguous_records": 4, "collided_rows": 5,
        "failed_records": 2, "failed_chunks": ["2027-01-02", "2027-01-09"], "undated_windows": 6, "far_windows": 7,
    }
    assert ring_object(OTHER)["decode"]["failed_records"] == 2
    assert ring_object(OTHER)["decode"]["collided_rows"] == 0


def test_last_record_is_the_newest_heart_rate_row_of_this_ring(env):
    ring_id = register(tz=NEW_YORK, now=ms(2027, 2, 10, 12), offset=-18000, created=ms(2027, 2, 1))
    assert (ring_object()["last_record_local"], ring_object()["last_record_utc_ms"]) == (None, None)
    add_reading("heart_rate", datetime(2027, 2, 11, 8, 0, 0), ring_id=ring_id)
    add_reading("heart_rate", datetime(2027, 2, 11, 9, 5, 0), ring_id=ring_id)
    add_reading("heart_rate", datetime(2027, 2, 12, 9, 5, 0))                 # an export row
    add_reading("heart_rate", datetime(2027, 2, 13, 9, 5, 0), ring_id=ring_id + 1)   # another ring's row
    add_reading("temperature", datetime(2027, 2, 14, 9, 5, 0), ring_id=ring_id)      # not heart_rate
    obj = ring_object()
    assert obj["last_record_local"] == "2027-02-11T09:05:00"
    assert obj["last_record_utc_ms"] == ms(2027, 2, 11, 14, 5, 0)             # New York is UTC-5 in February


def test_last_record_utc_follows_the_zone_history(env):
    ring_id = register(tz=NEW_YORK, now=ms(2027, 2, 10, 12), offset=-18000, created=ms(2027, 2, 1))
    ingest([], tz_log=[{"at_ms": ms(2027, 2, 12), "tz": "Asia/Tokyo", "utc_offset_s": 32400}], now=ms(2027, 2, 20))
    add_reading("heart_rate", datetime(2027, 2, 13, 21, 0, 0), ring_id=ring_id)   # written in Tokyo
    assert ring_object()["last_record_utc_ms"] == ms(2027, 2, 13, 12)
    # A local time that the history skips (the flight east at 14:30Z jumps from 09:30 New York time to
    # 23:30 Tokyo time) still has an instant (a16 S: null only when there is no row): the first one after
    # the gap, the switch to Tokyo.
    add_reading("heart_rate", datetime(2027, 2, 13, 23, 0, 0), ring_id=ring_id)
    with tx() as conn:
        conn.execute("UPDATE ring_timezone SET at_ms = ? WHERE tz_name = 'Asia/Tokyo'", (ms(2027, 2, 13, 14, 30),))
    obj = ring_object()
    assert obj["last_record_local"] == "2027-02-13T23:00:00"
    assert obj["last_record_utc_ms"] == ms(2027, 2, 13, 14, 30)


def test_a_local_time_skipped_by_daylight_saving_maps_to_the_instant_after_the_gap(env):
    """2027-03-14 02:30 does not exist in New York: like the cutover rule (a14 A-4), 03:30 EDT."""
    ring_id = register(tz=NEW_YORK, now=ms(2027, 3, 1, 12), offset=-18000, created=ms(2027, 2, 20))
    add_reading("heart_rate", datetime(2027, 3, 14, 2, 30, 0), ring_id=ring_id)
    obj = ring_object()
    assert obj["last_record_local"] == "2027-03-14T02:30:00"
    assert obj["last_record_utc_ms"] == ms(2027, 3, 14, 7, 30)
    # 03:00 exists again (03:00 EDT, the first instant after the gap) and is newer, so it is the last record.
    add_reading("heart_rate", datetime(2027, 3, 14, 3, 0, 0), ring_id=ring_id)
    assert ring_object()["last_record_utc_ms"] == ms(2027, 3, 14, 7, 0)


def test_a_repeated_local_time_maps_to_its_later_occurrence(env):
    ring_id = register(tz=NEW_YORK, now=ms(2026, 10, 20), offset=-14400, created=ms(2026, 10, 1))
    add_reading("heart_rate", datetime(2026, 11, 1, 1, 30, 0), ring_id=ring_id)
    assert ring_object()["last_record_utc_ms"] == ms(2026, 11, 1, 6, 30)       # 01:30 EST


def test_the_ring_object_holds_no_reading_value(env):
    ring_id = register()
    ingest([rec(1, body=b"\xde\xad\xbe\xef")])
    with tx() as conn:
        conn.execute("INSERT INTO heart_rate (timestamp, bpm, source, ring_id) VALUES (?, 173, 'ring', ?)",
                     (db.sql_datetime(datetime(2027, 1, 2, 3, 4, 5)), ring_id))
        conn.execute("INSERT INTO temperature (timestamp, skin_temp, ring_id) VALUES (?, 36.66, ?)",
                     (db.sql_datetime(datetime(2027, 1, 2, 3, 4, 5)), ring_id))
    text = json.dumps(ring_object())
    for value in ("173", "36.66", "deadbeef", "3q2+7w"):
        assert value not in text


# --- concurrency ------------------------------------------------------------------------------------

def test_concurrent_writers_are_serialised_by_begin_immediate(env):
    """Sixteen threads store overlapping batches at once: every record exactly once, counts add up."""
    import threading

    register()
    groups = [[rec(i) for i in range(start, start + 400)] for start in range(0, 1600, 100)]
    bodies = [make_body(make_header(), group) for group in groups]
    results, errors = [], []
    start = threading.Barrier(len(bodies))

    def work(body):
        try:
            batch = wire.parse_batch(body)
            start.wait()
            conn = db.connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                result = store.ingest(conn, DEVICE, "f" * 64, batch, NOW)
                conn.execute("COMMIT")
            finally:
                conn.close()
            results.append(result)
        except Exception as e:  # pragma: no cover - reported below
            errors.append(e)

    threads = [threading.Thread(target=work, args=(body,)) for body in bodies]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join(120)
    assert errors == []
    assert sum(r.new for r in results) == 1900
    assert one("SELECT COUNT(*), COUNT(DISTINCT ring_ms), MIN(ring_ms), MAX(ring_ms) FROM ring_record") == (
        1900, 1900, 0, 1899)
    assert one("SELECT SUM(new_count), SUM(record_count), COUNT(*) FROM ring_upload_batch") == (1900, 6400, 16)
    # Each record belongs to exactly the batch that counted it.
    assert rows("SELECT b.id FROM ring_upload_batch b WHERE b.new_count != "
                "(SELECT COUNT(*) FROM ring_record r WHERE r.batch_pk = b.id)") == []


def test_store_functions_never_end_the_callers_transaction(env):
    conn = db.connect()
    try:
        conn.execute("BEGIN IMMEDIATE")
        store.authorise_ring(conn, SERIAL, CREATED)
        store.register_ring(conn, SERIAL, {}, LISBON, CREATED + HOUR)
        store.ingest(conn, DEVICE, "a" * 64, wire.parse_batch(make_body(make_header(), [rec(1)])), NOW)
        ring_id = store.ring_id_of(conn, SERIAL)
        store.request_redecode(conn, ring_id, 5)
        store.set_cutover(conn, SERIAL, CREATED + 2 * HOUR, NOW)
        store.end_ownership(conn, SERIAL, CREATED + 3 * HOUR, NOW, force=False)
        assert store.ring_object(conn, SERIAL, now_ms=NOW)["state"] == "ended"
        assert conn.in_transaction
        conn.execute("ROLLBACK")
    finally:
        conn.close()
    assert all(not table_rows for table_rows in snapshot().values())


def test_a_lock_error_is_an_operational_error_the_caller_can_map(env, monkeypatch):
    monkeypatch.setattr(db, "BUSY_TIMEOUT_S", 0.2)
    holder = db.connect()
    holder.execute("BEGIN IMMEDIATE")
    try:
        conn = db.connect()
        try:
            with pytest.raises(sqlite3.OperationalError) as e:
                conn.execute("BEGIN IMMEDIATE")
            assert db.is_lock_error(e.value)
        finally:
            conn.close()
    finally:
        holder.execute("ROLLBACK")
        holder.close()
