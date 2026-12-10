"""
WP4, the import guard: an import of an Oura export never touches a row that carries a ring id, never
leaves a reading deleted, asks for a re-decode when it frees a timestamp a ring wanted, runs inside the
data-write lock, and keeps a retry copy of what it imports until an import completes.

Design v3 D2-D4; amendment 1 D2-1, D2-2, D3-1, D4-1 to D4-3; amendment 3 C3-D4; amendment 14 D-1
(points 3, 4, 5, 9, 11), D-4, F-6, P-4; amendment 15 D-1.
"""
import asyncio
import io
import json
import os
import sqlite3
import stat
import subprocess
import sys
import threading
import time
import zipfile
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

import pytest
from sqlalchemy import create_engine, text
from sqlalchemy.dialects import sqlite as sqlite_dialect
from sqlalchemy.exc import OperationalError

from conftest import TEST_TOKEN, _empty_data_tables

REPO_ROOT = Path(__file__).resolve().parents[2]
READING_TABLES = ("heart_rate", "temperature", "ring_battery")
T0 = datetime(2026, 3, 1, 12, 0, tzinfo=timezone.utc)
DAY_MS = 24 * 3600 * 1000


# --- Tiny exports: a few hundred readings, built here so the expected rows do not come from the import ---

class Export:
    """Readings keyed by UTC instant, and the zone the export's timezone.csv declares (hours east of UTC)."""

    def __init__(self, hr=None, temp=None, batt=None, offset_h=-5):
        self.hr = dict(hr or {})  # utc -> (bpm, source)
        self.temp = dict(temp or {})  # utc -> skin_temp
        self.batt = dict(batt or {})  # utc -> (level, charging, in_charger)
        self.offset_h = offset_h

    def local(self, utc: datetime) -> datetime:
        return (utc + timedelta(hours=self.offset_h)).replace(tzinfo=None)

    def files(self) -> dict:
        def iso(utc):
            return utc.isoformat(timespec="seconds")

        zone = f"Etc/GMT{-self.offset_h:+d}"  # POSIX sign: Etc/GMT+5 is UTC-5
        return {
            "heartrate.csv": "timestamp;bpm;source\n" + "".join(
                f"{iso(t)};{bpm};{src}\n" for t, (bpm, src) in sorted(self.hr.items())),
            "temperature.csv": "timestamp;skin_temp\n" + "".join(
                f"{iso(t)};{v}\n" for t, v in sorted(self.temp.items())),
            "ringbatterylevel.csv": "timestamp;level;charging;in_charger\n" + "".join(
                f"{iso(t)};{lv};{int(ch)};{int(inc)}\n" for t, (lv, ch, inc) in sorted(self.batt.items())),
            "timezone.csv": f"timestamp;identifier;offset\n2026-01-01T00:00:00+00:00;{zone};{self.offset_h * 3600}\n",
        }

    def data(self) -> bytes:
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
            for name, body in self.files().items():
                z.writestr(zipfile.ZipInfo(f"oura_export/{name}", (2026, 1, 1, 0, 0, 0)), body)
        return buf.getvalue()

    def write(self, path) -> str:
        with open(path, "wb") as f:
            f.write(self.data())
        return str(path)

    def expected(self) -> dict:
        """What a fresh import of this export stores: table -> {stored timestamp text: the other columns}."""
        from backend.src.ring.db import sql_datetime

        return {
            "heart_rate": {sql_datetime(self.local(t)): (bpm, src, None) for t, (bpm, src) in self.hr.items()},
            "temperature": {sql_datetime(self.local(t)): (v, None) for t, v in self.temp.items()},
            "ring_battery": {sql_datetime(self.local(t)): (lv, int(ch), int(inc), None)
                             for t, (lv, ch, inc) in self.batt.items()},
        }


def export_1() -> Export:
    """300 heart-rate readings 5 minutes apart, 100 temperatures, 30 battery levels."""
    return Export(
        hr={T0 + timedelta(minutes=5 * i): (60 + i % 30, "awake") for i in range(300)},
        temp={T0 + timedelta(minutes=10 * i): round(34.0 + (i % 20) / 10, 2) for i in range(100)},
        batt={T0 + timedelta(minutes=50 * i): (90 - i, False, False) for i in range(30)},
    )


def export_2(offset_h=-5) -> Export:
    """export_1 with readings removed (in the middle and at the end), added (in between and later), and changed."""
    e = export_1()
    e.offset_h = offset_h
    for table in (e.hr, e.temp, e.batt):
        keys = sorted(table)
        for k in set(keys[7::9] + keys[-3:]):
            del table[k]
    for i in range(0, 290, 13):
        e.hr[T0 + timedelta(minutes=5 * i, seconds=30)] = (100 + i % 7, "workout")
    for i in range(300, 320):
        e.hr[T0 + timedelta(minutes=5 * i)] = (55, "sleep")
    for k in sorted(e.hr)[::4]:
        e.hr[k] = (e.hr[k][0] + 40, "rest")
    for i in range(0, 90, 11):
        e.temp[T0 + timedelta(minutes=10 * i, seconds=20)] = 36.6
    for k in sorted(e.temp)[::3]:
        e.temp[k] = 33.3
    for k in sorted(e.batt)[::2]:
        e.batt[k] = (e.batt[k][0] - 40, True, True)
    e.batt[T0 + timedelta(minutes=7)] = (77, False, True)
    return e


# --- Database helpers ---

def dump(table: str) -> dict:
    """{stored timestamp text: the other columns}, read through a raw connection."""
    from backend.src.ring import db

    conn = db.connect()
    try:
        return {row[0]: tuple(row[1:]) for row in conn.execute(f"SELECT * FROM {table} ORDER BY timestamp")}
    finally:
        conn.close()


def dump_all() -> dict:
    return {table: dump(table) for table in READING_TABLES}


def ring_sql(statement: str, params=()):
    """One ring write transaction, as ring code makes it."""
    from backend.src.ring import db

    conn = db.connect()
    try:
        conn.execute("BEGIN IMMEDIATE")
        cursor = conn.execute(statement, params)
        conn.execute("COMMIT")
        return cursor.lastrowid
    finally:
        conn.close()


def add_ring(serial: str, cutover_ms=None, collided=0, redecode_from=None, pending=0, requests=0) -> int:
    from backend.src.ring.db import sql_datetime

    cutover_at = sql_datetime(datetime(2026, 3, 1, 8, 0)) if cutover_ms is not None else None
    ring_id = ring_sql("INSERT INTO ring_device (serial, created_at_ms, cutover_utc_ms, cutover_at) VALUES (?,?,?,?)",
                       (serial, 1, cutover_ms, cutover_at))
    ring_sql("INSERT INTO ring_decode_state (ring_id, decoder_version, pending, collided_rows, redecode_from_ms, "
             "redecode_requests) VALUES (?,?,?,?,?,?)", (ring_id, 1, pending, collided, redecode_from, requests))
    return ring_id


def decode_state(ring_id: int) -> tuple:
    from backend.src.ring import db

    conn = db.connect()
    try:
        return conn.execute("SELECT pending, redecode_from_ms, redecode_requests FROM ring_decode_state "
                            "WHERE ring_id = ?", (ring_id,)).fetchone()
    finally:
        conn.close()


def plant_ring_rows(ring_id: int, export: Export, hr_at, temp_at, batt_at) -> dict:
    """Ring-owned rows at the given UTC instants (local time as `export` maps them); returns what was planted."""
    from backend.src.ring.db import sql_datetime

    planted = {table: {} for table in READING_TABLES}
    for t in hr_at:
        stamp = sql_datetime(export.local(t))
        ring_sql("INSERT INTO heart_rate (timestamp, bpm, source, ring_id) VALUES (?,?,?,?)",
                 (stamp, 41, "ring", ring_id))
        planted["heart_rate"][stamp] = (41, "ring", ring_id)
    for t in temp_at:
        stamp = sql_datetime(export.local(t))
        ring_sql("INSERT INTO temperature (timestamp, skin_temp, ring_id) VALUES (?,?,?)", (stamp, 31.25, ring_id))
        planted["temperature"][stamp] = (31.25, ring_id)
    for t in batt_at:
        stamp = sql_datetime(export.local(t))
        ring_sql("INSERT INTO ring_battery (timestamp, level, charging, in_charger, ring_id) VALUES (?,?,?,?,?)",
                 (stamp, 12, 0, 0, ring_id))
        planted["ring_battery"][stamp] = (12, 0, 0, ring_id)
    return planted


def merged(expected: dict, planted: dict) -> dict:
    """The export's rows with the ring's rows on top: a ring row holds its timestamp whatever the export has."""
    return {table: {**expected[table], **planted[table]} for table in READING_TABLES}


def _retry_dir(data_dir) -> Path:
    return Path(data_dir) / "import_retry"


def _clear_retry_state(data_dir) -> None:
    directory = _retry_dir(data_dir)
    if directory.exists():
        for entry in directory.iterdir():
            entry.unlink()
    state = Path(data_dir) / "import_state.json"
    if state.exists():
        state.unlink()


@pytest.fixture
def guard_env(ring_env, tmp_path):
    """Empty data tables, clean ring state and no retry copies, before and after; the real import, the test database."""
    _empty_data_tables()
    _clear_retry_state(ring_env.data_dir)
    yield ring_env
    _empty_data_tables()
    _clear_retry_state(ring_env.data_dir)


def run_import(tmp_path, export: Export, name="export.zip", **kwargs) -> str:
    from backend.src.sync import ingest_export

    path = export.write(tmp_path / name)
    ingest_export(path, **kwargs)
    return path


def locked_error() -> OperationalError:
    return OperationalError("INSERT", {}, sqlite3.OperationalError("database is locked"))


# --- (a) No ring: the import does what it did ---

# Row counts of the synthetic export (40 days ending 2026-11-30, seed 7) imported by the code before this
# package (main at d91f769), per table.
COUNTS_BEFORE_WP4 = {
    "sleep": 40, "readiness": 40, "activity": 40, "resilience": 40, "sleep_session": 40, "workout": 14,
    "meditation": 2, "heart_rate": 8382, "temperature": 1406, "ring_battery": 360, "ring_configuration": 1,
    "tag": 22, "cardiovascular_age": 2,
}


def test_a_import_without_a_ring_gives_the_same_row_counts(guard_env, tmp_path):
    from backend.src.database import engine
    from backend.src.devtools.synthetic_export import write_zip
    from backend.src.sync import ingest_export

    path = write_zip(str(tmp_path / "synthetic.zip"), days=40, end=date(2026, 11, 30), seed=7)
    for _ in range(2):  # a re-import of the same export changes no count either
        ingest_export(path)
        with engine.connect() as conn:
            counts = {t: conn.execute(text(f"SELECT COUNT(*) FROM {t}")).scalar() for t in COUNTS_BEFORE_WP4}
            ring_ids = sum(conn.execute(text(f"SELECT COUNT(ring_id) FROM {t}")).scalar() for t in READING_TABLES)
        assert counts == COUNTS_BEFORE_WP4
        assert ring_ids == 0


def test_a_fresh_import_stores_exactly_the_exports_readings(guard_env, tmp_path):
    for export in (export_1(), export_2()):
        _empty_data_tables()
        run_import(tmp_path, export)
        assert dump_all() == export.expected()


def test_reimport_replaces_export_rows_and_removes_stale_ones(guard_env, tmp_path):
    run_import(tmp_path, export_1())
    run_import(tmp_path, export_2())
    assert dump_all() == export_2().expected()


def test_import_guard_constant_is_exported():
    from backend.src.ingestion import base

    assert base.IMPORT_GUARDS_RING_ROWS is True


# --- (b), (h), (i): ring rows are never written, changed or deleted ---

def _ring_instants(export: Export):
    """Per table: one instant the export also has, one it does not (inside its range)."""
    hr, temp, batt = sorted(export.hr), sorted(export.temp), sorted(export.batt)
    return ([hr[10], hr[150], hr[20] + timedelta(seconds=7)],
            [temp[5], temp[40] + timedelta(seconds=7)],
            [batt[3], batt[12] + timedelta(seconds=7)])


def test_b_ring_rows_planted_before_the_import_survive_it(guard_env, tmp_path):
    export = export_1()
    ring_id = add_ring("AAA1", cutover_ms=1000)
    planted = plant_ring_rows(ring_id, export, *_ring_instants(export))
    want = merged(export.expected(), planted)

    run_import(tmp_path, export)
    assert dump_all() == want  # one row per timestamp; ring values and ring_id unchanged; the rest imported
    for table in READING_TABLES:  # the export's own reading at a ring timestamp was not written
        assert len(dump(table)) == len(export.expected()[table]) + 1

    run_import(tmp_path, export)  # and a re-import
    assert dump_all() == want


def test_b_ring_rows_planted_after_the_import_survive_a_reimport(guard_env, tmp_path):
    """The other order: the export rows exist first; the ring holds timestamps the export does not have then."""
    first, second = export_1(), export_2()
    run_import(tmp_path, first)
    ring_id = add_ring("AAA1", cutover_ms=1000)
    # Instants export_2 adds: free now, wanted by the next import.
    hr_new = sorted(set(second.hr) - set(first.hr))
    temp_new = sorted(set(second.temp) - set(first.temp))
    batt_new = sorted(set(second.batt) - set(first.batt))
    planted = plant_ring_rows(ring_id, second, [hr_new[0], hr_new[-1], hr_new[5] + timedelta(seconds=3)],
                              [temp_new[0], temp_new[1] + timedelta(seconds=3)], [batt_new[0]])
    assert dump_all() == merged(first.expected(), planted)

    run_import(tmp_path, second)
    assert dump_all() == merged(second.expected(), planted)
    run_import(tmp_path, first)  # back again: the ring rows are still the same rows
    assert dump_all() == merged(first.expected(), planted)


def test_b_ring_and_sqlalchemy_write_one_text_form(guard_env, tmp_path):
    """A ring row written through ring.db conflicts with the import's row for the same instant (one row, not two)."""
    export = Export(hr={T0: (70, "awake")})
    ring_id = add_ring("AAA1", cutover_ms=1000)
    planted = plant_ring_rows(ring_id, export, [T0], [], [])
    run_import(tmp_path, export)
    assert dump("heart_rate") == planted["heart_rate"]


def test_h_upsert_leaves_a_ring_row_and_never_names_ring_id(guard_env):
    from backend.src.database import SessionLocal
    from backend.src.ingestion.base import IngestionBase
    from backend.src.models import HeartRate, RingBattery, Temperature

    export = Export()
    ring_id = add_ring("AAA1", cutover_ms=1000)
    planted = plant_ring_rows(ring_id, export, [T0], [T0], [T0])
    stamp, free = export.local(T0), export.local(T0 + timedelta(minutes=1))

    statements = []
    session = SessionLocal()
    real_execute = session.execute

    def recording_execute(statement, *args, **kwargs):
        statements.append(str(statement.compile(dialect=sqlite_dialect.dialect())))
        return real_execute(statement, *args, **kwargs)

    session.execute = recording_execute
    try:
        base = IngestionBase(session)
        base._upsert(HeartRate, [{"timestamp": stamp, "bpm": 99, "source": "awake"},
                                 {"timestamp": free, "bpm": 98, "source": "awake"}], ["timestamp"])
        # A caller that passes ring_id (none does) still cannot set it.
        base._upsert(Temperature, [{"timestamp": stamp, "skin_temp": 39.9, "ring_id": 77},
                                   {"timestamp": free, "skin_temp": 39.8, "ring_id": 77}], ["timestamp"])
        base._upsert(RingBattery, [RingBattery(timestamp=stamp, level=1, charging=True, in_charger=True),
                                   RingBattery(timestamp=free, level=2, charging=True, in_charger=True, ring_id=77)],
                     ["timestamp"])
    finally:
        session.close()

    from backend.src.ring.db import sql_datetime

    assert dump("heart_rate") == {**planted["heart_rate"], sql_datetime(free): (98, "awake", None)}
    assert dump("temperature") == {**planted["temperature"], sql_datetime(free): (39.8, None)}
    assert dump("ring_battery") == {**planted["ring_battery"], sql_datetime(free): (2, 1, 1, None)}
    assert len(statements) == 3
    for sql in statements:
        head, _, tail = sql.partition("ON CONFLICT")
        assert "ring_id" not in head  # not among the inserted columns
        set_list, _, where = tail.partition("WHERE")
        assert "DO UPDATE SET" in set_list and "ring_id" not in set_list
        assert "ring_id IS NULL" in where


def test_h_upsert_of_other_models_is_unchanged(guard_env):
    """A model without ring_id keeps the plain whole-row upsert (no WHERE)."""
    from backend.src.database import SessionLocal
    from backend.src.ingestion.base import IngestionBase
    from backend.src.models import Tag

    session = SessionLocal()
    statements = []
    real_execute = session.execute
    session.execute = lambda s, *a, **k: (statements.append(str(s.compile(dialect=sqlite_dialect.dialect()))),
                                          real_execute(s, *a, **k))[1]
    try:
        base = IngestionBase(session)
        base._upsert(Tag, [{"id": "t1", "tag_type_code": "a", "comment": "x"}], ["id"])
        base._upsert(Tag, [{"id": "t1", "tag_type_code": "b", "comment": "y"}], ["id"])
        assert session.execute(text("SELECT tag_type_code, comment FROM tag")).fetchall() == [("b", "y")]
    finally:
        session.close()
    assert "WHERE" not in statements[0]


def test_i_stale_export_row_goes_and_ring_row_stays(guard_env, tmp_path):
    from backend.src.ring.db import sql_datetime

    full = export_1()
    run_import(tmp_path, full)
    newer = export_1()
    stale = sorted(newer.hr)[100]
    del newer.hr[stale]
    ring_id = add_ring("AAA1", cutover_ms=1000)
    lone = sorted(newer.hr)[50] + timedelta(seconds=9)  # a timestamp no export has
    planted = plant_ring_rows(ring_id, newer, [lone], [], [])

    run_import(tmp_path, newer)
    rows = dump("heart_rate")
    assert sql_datetime(full.local(stale)) not in rows
    assert rows[sql_datetime(newer.local(lone))] == (41, "ring", ring_id)
    assert dump_all() == merged(newer.expected(), planted)


def test_i_rows_outside_the_exports_range_are_kept_and_the_margin_is_14_hours(guard_env, tmp_path):
    """Export rows more than 14 h outside the new export's range stay; those within 14 h of it go (as before)."""
    from backend.src.ring.db import sql_datetime

    old = Export(hr={T0 - timedelta(hours=14, seconds=1): (50, "a"), T0 - timedelta(hours=14): (51, "a"),
                     T0 - timedelta(hours=1): (52, "a"), T0 + timedelta(hours=14): (53, "a"),
                     T0 + timedelta(hours=14, seconds=1): (54, "a")})
    new = Export(hr={T0: (60, "b")})
    run_import(tmp_path, old)
    run_import(tmp_path, new)
    assert dump("heart_rate") == {
        sql_datetime(old.local(T0 - timedelta(hours=14, seconds=1))): (50, "a", None),
        sql_datetime(new.local(T0)): (60, "b", None),
        sql_datetime(old.local(T0 + timedelta(hours=14, seconds=1))): (54, "a", None),
    }


def test_i_stale_rows_at_every_slice_edge_are_removed(guard_env, tmp_path, monkeypatch):
    """
    Phase 2 works in slices of consecutive stamps. With slices of three, a stale row lies before the first
    stamp, between every two stamps (so also between the last stamp of one slice and the first of the next)
    and after the last: all go, every kept row and a ring row at a slice edge stay.
    """
    from backend.src.ingestion.base import IngestionBase

    monkeypatch.setattr(IngestionBase, "_DELETE_SLICE", 3)
    kept = {T0 + timedelta(minutes=10 * i): (60 + i, "kept") for i in range(10)}
    stale = {T0 + timedelta(minutes=10 * i + 5): (99, "stale") for i in range(-1, 10)}
    run_import(tmp_path, Export(hr={**kept, **stale}))
    assert len(dump("heart_rate")) == 21
    ring_id = add_ring("AAA1", cutover_ms=1000, collided=1)
    newer = Export(hr=kept)
    edges = [T0 + timedelta(minutes=10 * i + 7) for i in (2, 5, 8)]  # after the last stamp of each slice
    planted = plant_ring_rows(ring_id, newer, edges, [], [])

    run_import(tmp_path, newer)
    assert dump("heart_rate") == {**newer.expected()["heart_rate"], **planted["heart_rate"]}
    assert decode_state(ring_id) == (1, 1000, 4)  # four slices, each removed a row: four requests


# --- (g1), (g2): a failed import ---

class FailAt:
    """Wraps a method of IngestionBase: its n-th call raises "database is locked" instead of running."""

    def __init__(self, monkeypatch, name: str, n=None):
        from backend.src.ingestion.base import IngestionBase

        self.calls, self.n = 0, n
        real = getattr(IngestionBase, name)
        counter = self

        def wrapper(self, *args, **kwargs):
            counter.calls += 1
            if counter.calls == counter.n:
                raise locked_error()
            return real(self, *args, **kwargs)

        monkeypatch.setattr(IngestionBase, name, wrapper)


@pytest.fixture
def small_batches(monkeypatch):
    """Batches of 50 rows and delete slices of 40 stamps: many more commits, so many more kill points."""
    from backend.src.ingestion.base import IngestionBase

    real = IngestionBase._batch_upsert
    monkeypatch.setattr(IngestionBase, "_batch_upsert",
                        lambda self, model, data, index_elements, batch_size=50: real(
                            self, model, data, index_elements, batch_size=50))
    monkeypatch.setattr(IngestionBase, "_DELETE_SLICE", 40)


def _prepare_g1(tmp_path, second: Export):
    """export_1 imported, then ring rows planted at one instant `second` adds and one nobody has, per table."""
    first = export_1()
    _empty_data_tables()
    run_import(tmp_path, first, name="e1.zip")
    ring_id = add_ring(f"R{len(os.listdir(tmp_path))}x{time.monotonic_ns() % 100000}", cutover_ms=1000)
    hr_new, temp_new = sorted(set(second.hr) - set(first.hr)), sorted(set(second.temp) - set(first.temp))
    planted = plant_ring_rows(ring_id, second, [hr_new[3], sorted(second.hr)[30] + timedelta(seconds=11)],
                              [temp_new[2], sorted(second.temp)[30] + timedelta(seconds=11)],
                              [sorted(second.batt)[4] + timedelta(seconds=11)])
    return first, planted


def _count_calls(monkeypatch, tmp_path, name: str) -> int:
    from backend.src.sync import ingest_export

    _prepare_g1(tmp_path, export_2())
    with monkeypatch.context() as patch:
        counter = FailAt(patch, name)
        ingest_export(export_2().write(tmp_path / "count.zip"), keep_on_failure=False)
    return counter.calls


def _assert_nothing_lost(first: Export, second: Export, planted: dict) -> None:
    """After a failure: every row that was there before and is in the new export is there; no ring row changed."""
    before, new, now = first.expected(), second.expected(), dump_all()
    for table in READING_TABLES:
        for stamp, ring_row in planted[table].items():
            assert now[table][stamp] == ring_row
        for stamp in set(before[table]) & set(new[table]):
            assert now[table][stamp] in (before[table][stamp], new[table][stamp])
        # and nothing appeared that neither export nor the ring has
        assert set(now[table]) <= set(before[table]) | set(new[table]) | set(planted[table])


@pytest.mark.parametrize("method", ["_upsert", "_delete_stale"])
def test_g1_no_reading_is_lost_at_any_kill_point(guard_env, tmp_path, monkeypatch, small_batches, method):
    """
    Unchanged zone map. export_1 is imported; the import of export_2 fails at its n-th write (or at its n-th
    phase-2 delete), for every n. A failure in one file leaves the other files imported, as the parser does.
    """
    from backend.src.ingestion.manager import ExportImportError
    from backend.src.sync import ingest_export

    second = export_2()
    calls = _count_calls(monkeypatch, tmp_path, method)
    assert calls >= 10  # several kill points per table
    sha = None
    for n in range(1, calls + 1):
        first, planted = _prepare_g1(tmp_path, second)
        _clear_retry_state(guard_env.data_dir)
        path = second.write(tmp_path / "e2.zip")
        with monkeypatch.context() as patch:
            FailAt(patch, method, n)
            with pytest.raises(ExportImportError):
                ingest_export(path)
        _assert_nothing_lost(first, second, planted)
        kept = [p.name for p in _retry_dir(guard_env.data_dir).iterdir()]
        assert len(kept) == 1 and kept[0].endswith(".zip")  # the zip is kept for a retry
        sha = kept[0][:-4]
        with open(_retry_dir(guard_env.data_dir) / kept[0], "rb") as f:
            assert f.read() == second.data()

        ingest_export(path)  # a clean re-import
        assert dump_all() == merged(second.expected(), planted)
        assert list(_retry_dir(guard_env.data_dir).iterdir()) == []
    assert sha is not None and len(sha) == 64


def test_g1_a_delete_that_fails_before_its_commit_removes_nothing(guard_env, tmp_path, monkeypatch, small_batches):
    """The failure is inside the delete's transaction (after the DELETE ran): the whole transaction is undone."""
    from backend.src.ingestion import base
    from backend.src.ingestion.manager import ExportImportError
    from backend.src.sync import ingest_export

    second = export_2()
    first, planted = _prepare_g1(tmp_path, second)
    ring_sql("UPDATE ring_decode_state SET collided_rows = 1")
    monkeypatch.setattr(base, "_REDECODE_REQUEST", "UPDATE no_such_table SET x = 1")
    with pytest.raises(ExportImportError):
        ingest_export(second.write(tmp_path / "e2.zip"))
    # Phase 1 of every table ran; no phase-2 delete was committed: every old row is still there.
    now, before, new = dump_all(), first.expected(), second.expected()
    for table in READING_TABLES:
        assert set(now[table]) == set(before[table]) | set(new[table]) | set(planted[table])
    assert [decode_state(r)[2] for r in (1,)] == [0]
    monkeypatch.undo()
    ingest_export(second.write(tmp_path / "e2.zip"))
    assert dump_all() == merged(second.expected(), planted)


def test_g2_shifted_zone_map_is_correct_again_after_a_clean_import(guard_env, tmp_path, monkeypatch, small_batches):
    """
    export_2 built under a zone map one hour east of export_1's: phase 1 moves readings in place, so after a
    failure readings can be missing until an import of the same export completes. The test documents the
    count and asserts only the state after the clean re-import.
    """
    from backend.src.ingestion.manager import ExportImportError
    from backend.src.sync import ingest_export

    second = export_2(offset_h=-4)
    calls = _count_calls(monkeypatch, tmp_path, "_upsert")
    missing_counts = []
    for n in sorted({1, 2, calls // 2, calls}):
        first, planted = _prepare_g1(tmp_path, second)
        _clear_retry_state(guard_env.data_dir)
        path = second.write(tmp_path / "e2.zip")
        with monkeypatch.context() as patch:
            FailAt(patch, "_upsert", n)
            with pytest.raises(ExportImportError):
                ingest_export(path)
        now = dump_all()
        for table in READING_TABLES:
            for stamp, ring_row in planted[table].items():
                assert now[table][stamp] == ring_row  # ring rows are safe even here
        # A reading of export_2 (by instant) is missing when neither its old nor its new local time holds a row
        # with its old or new value... documented as a count only.
        old_local, new_local = first.expected()["heart_rate"], second.expected()["heart_rate"]
        missing_counts.append(sum(
            1 for stamp, row in new_local.items()
            if now["heart_rate"].get(stamp) not in (row, old_local.get(stamp))))
        assert len(list(_retry_dir(guard_env.data_dir).iterdir())) == 1

        ingest_export(path)
        assert dump_all() == merged(second.expected(), planted)
    print("g2: export_2 heart-rate readings not in place after each failed import:", missing_counts)
    assert all(isinstance(c, int) and c >= 0 for c in missing_counts)


# --- (j), (m): the re-decode request ---

def test_j_request_is_written_only_when_a_delete_removed_a_row(guard_env, tmp_path):
    full = export_1()
    collided = add_ring("AAA1", cutover_ms=5000, collided=2)
    clean = add_ring("BBB2", cutover_ms=7000, collided=0)
    lower = add_ring("CCC3", cutover_ms=9000, collided=1, redecode_from=4000, pending=1, requests=3)
    higher = add_ring("DDD4", cutover_ms=11000, collided=4, redecode_from=20000, pending=0, requests=1)
    no_cutover = add_ring("EEE5", cutover_ms=None, collided=6)
    untouched = {collided: (0, None, 0), clean: (0, None, 0), lower: (1, 4000, 3), higher: (0, 20000, 1),
                 no_cutover: (0, None, 0)}

    run_import(tmp_path, full)  # nothing stored before: phase 2 removes nothing
    assert {r: decode_state(r) for r in untouched} == untouched
    run_import(tmp_path, full)  # an import that changes nothing requests nothing
    assert {r: decode_state(r) for r in untouched} == untouched
    changed = export_1()
    changed.hr[sorted(changed.hr)[5]] = (199, "changed")
    run_import(tmp_path, changed)  # values changed, no row removed: nothing requested
    assert {r: decode_state(r) for r in untouched} == untouched

    newer = export_1()
    del newer.hr[sorted(newer.hr)[100]]  # one stale heart-rate row: one delete removes a row
    run_import(tmp_path, newer)
    assert decode_state(collided) == (1, 5000, 1)  # pending, from its cutover, counted
    assert decode_state(clean) == (0, None, 0)  # no collisions: untouched
    assert decode_state(lower) == (1, 4000, 4)  # an existing lower request is kept, and counted
    assert decode_state(higher) == (1, 11000, 2)  # a higher one is lowered to the cutover
    assert decode_state(no_cutover) == (0, None, 0)  # no interval: nothing to decode


def test_j_one_request_per_delete_that_removed_a_row(guard_env, tmp_path):
    ring = add_ring("AAA1", cutover_ms=5000, collided=1)
    run_import(tmp_path, export_1())
    newer = export_1()
    del newer.hr[sorted(newer.hr)[100]]
    del newer.temp[sorted(newer.temp)[10]]
    del newer.batt[sorted(newer.batt)[10]]
    run_import(tmp_path, newer)
    assert decode_state(ring) == (1, 5000, 3)  # one transaction per table removed a row


def test_j_request_survives_a_failure_in_a_later_file(guard_env, tmp_path, monkeypatch):
    """Heart rate is imported before temperature; the request written by its delete is committed with it."""
    from backend.src.ingestion.base import IngestionBase
    from backend.src.ingestion.manager import ExportImportError
    from backend.src.models import Temperature

    ring = add_ring("AAA1", cutover_ms=5000, collided=1)
    run_import(tmp_path, export_1())
    newer = export_1()
    del newer.hr[sorted(newer.hr)[100]]
    real = IngestionBase._upsert

    def failing(self, model, data, index_elements):
        if model is Temperature:
            raise locked_error()
        return real(self, model, data, index_elements)

    monkeypatch.setattr(IngestionBase, "_upsert", failing)
    with pytest.raises(ExportImportError):
        run_import(tmp_path, newer)
    assert decode_state(ring) == (1, 5000, 1)


def test_m_request_with_the_value_already_served_is_still_counted(guard_env, tmp_path):
    """
    The import's half of scenario A (amendment 14 F-6, D-4 test m): a run is serving a request from the cutover
    (pending 1, redecode_from_ms = cutover, counter N0). An import that removes an export row writes the same
    value again; only the counter tells the run that a new request arrived.
    """
    ring = add_ring("AAA1", cutover_ms=5000, collided=1, redecode_from=5000, pending=1, requests=7)
    run_import(tmp_path, export_1())
    newer = export_1()
    del newer.hr[sorted(newer.hr)[100]]
    run_import(tmp_path, newer)
    assert decode_state(ring) == (1, 5000, 8)


# --- (c): the lock ---

def test_c_import_waits_for_the_data_write_lock_off_the_event_loop(guard_env, tmp_path):
    import httpx

    from backend.src.api.main import app
    from backend.src.database import engine
    from backend.src.datalock import data_write_lock
    from backend.src.sync import sync_service

    export = export_1()

    def stored() -> int:
        with engine.connect() as conn:
            return conn.execute(text("SELECT COUNT(*) FROM heart_rate")).scalar()

    async def scenario():
        transport = httpx.ASGITransport(app=app)
        headers = {"Authorization": f"Bearer {TEST_TOKEN}"}
        async with httpx.AsyncClient(transport=transport, base_url="http://testserver", headers=headers) as client:
            upload = asyncio.create_task(client.post(
                "/api/ingest/zip", files={"file": ("export.zip", export.data(), "application/zip")}))
            for _ in range(500):  # until the import is in its worker thread
                if sync_service.busy:
                    break
                await asyncio.sleep(0.01)
            assert sync_service.busy
            await asyncio.sleep(0.5)
            # The same event loop answers another request while the import waits for the lock.
            health = await asyncio.wait_for(client.get("/api/health"), timeout=5)
            assert health.status_code == 200
            assert not upload.done()
            assert stored() == 0  # and nothing was written meanwhile
            data_write_lock.release()
            response = await asyncio.wait_for(upload, timeout=60)
            assert response.status_code == 200, response.text

    assert data_write_lock.acquire(blocking=False)  # held by "the decoder"
    try:
        asyncio.run(scenario())
    finally:
        if data_write_lock.locked():
            data_write_lock.release()
    assert stored() == len(export.hr)
    assert not data_write_lock.locked()


def test_c_lock_is_released_after_a_failed_import(guard_env, tmp_path):
    from backend.src.datalock import data_write_lock
    from backend.src.ingestion.manager import InvalidExportError
    from backend.src.sync import ingest_export

    bad = tmp_path / "bad.zip"
    bad.write_bytes(b"not a zip")
    with pytest.raises(InvalidExportError):
        ingest_export(str(bad))
    assert not data_write_lock.locked()
    with pytest.raises(OSError):
        ingest_export(str(tmp_path / "missing.zip"))
    assert not data_write_lock.locked()


# --- (k): the schema endpoint ---

def test_k_schema_does_not_list_ring_id(client):
    schema = client.get("/api/schema").json()
    for table, columns in (("heart_rate", {"timestamp", "bpm", "source"}), ("temperature", {"timestamp", "skin_temp"}),
                           ("ring_battery", {"timestamp", "level", "charging", "in_charger"})):
        assert {field["name"] for field in schema[table]} == columns
    assert all(field["name"] != "ring_id" for fields in schema.values() for field in fields)


# --- (l): the engine waits ---

def test_l_engine_waits_30_seconds_for_a_writer(guard_env):
    """
    A second connection holds BEGIN EXCLUSIVE for 8 s (longer than pysqlite's default of 5 s). A read through
    SessionLocal waits and succeeds. Negative control: the same read through an engine with a 1 s timeout
    fails. (A held BEGIN IMMEDIATE does not block readers, so it would prove nothing.)
    """
    from backend.src import database
    from backend.src.database import SessionLocal

    assert database.engine.dialect.create_connect_args(database.engine.url)[1].get("timeout", 30) == 30
    held, release = threading.Event(), threading.Event()

    def writer():
        conn = sqlite3.connect(database.DB_PATH, timeout=30, isolation_level=None)
        try:
            conn.execute("BEGIN EXCLUSIVE")
            held.set()
            release.wait(8)
            conn.execute("COMMIT")
        finally:
            conn.close()

    thread = threading.Thread(target=writer)
    thread.start()
    try:
        assert held.wait(10)
        started = time.monotonic()
        impatient = create_engine(database.DATABASE_URL, connect_args={"timeout": 1})
        with pytest.raises(OperationalError, match="database is locked"):
            with impatient.connect() as conn:
                conn.execute(text("SELECT COUNT(*) FROM heart_rate")).scalar()
        impatient.dispose()

        session = SessionLocal()
        try:
            assert session.execute(text("SELECT COUNT(*) FROM heart_rate")).scalar() == 0
        finally:
            session.close()
        waited = time.monotonic() - started
        assert waited >= 6  # it waited past the old 5 s default, for the writer's whole 8 s
    finally:
        release.set()
        thread.join()


def test_l_engine_timeout_is_30_seconds():
    """The engine's connections carry timeout=30 (read from a live connection, not from the constant)."""
    from backend.src import database

    assert database.ENGINE_TIMEOUT_S == 30
    with database.engine.connect() as conn:
        assert conn.exec_driver_sql("PRAGMA busy_timeout").scalar() == 30000


# --- Retry copies (amendment 15 D-1). The import itself is a stub here; the files are real. ---

class Clock:
    def __init__(self, ms: int):
        self.ms = ms

    def __call__(self) -> int:
        return self.ms

    def advance(self, **delta) -> None:
        self.ms += int(timedelta(**delta).total_seconds() * 1000)


class StubImport:
    """Replaces OuraParser.parse_zip: records the path, optionally raises."""

    def __init__(self):
        self.error, self.paths = None, []

    def __call__(self, zip_path, work_dir=None):  # an instance on the class is not bound: no parser argument
        self.paths.append(zip_path)
        if self.error is not None:
            raise self.error


@pytest.fixture
def retry(app, tmp_path, monkeypatch):
    """A scratch data directory for the retry files, a settable clock and a stub import."""
    from types import SimpleNamespace

    from backend.src import sync
    from backend.src.ingestion import OuraParser

    data = tmp_path / "data"
    data.mkdir(mode=0o700)
    monkeypatch.setenv("CRACKED_OURA_DATA_DIR", str(data))
    clock = Clock(1_800_000_000_000)
    monkeypatch.setattr(sync, "_now_ms", clock)
    stub = StubImport()
    monkeypatch.setattr(OuraParser, "parse_zip", stub)

    def make(name: str, content: bytes) -> str:
        path = tmp_path / name
        path.write_bytes(content)
        return str(path)

    def fail(path: str, error=None, **kwargs):
        stub.error = error or RuntimeError("the import failed")
        with pytest.raises(type(stub.error)):
            sync.ingest_export(path, **kwargs)
        stub.error = None

    def names() -> list:
        return sorted(p.name for p in (data / "import_retry").iterdir()) if (data / "import_retry").exists() else []

    return SimpleNamespace(data=data, dir=data / "import_retry", clock=clock, stub=stub, make=make, fail=fail,
                           names=names, sync=sync)


def sha_of(content: bytes) -> str:
    import hashlib

    return hashlib.sha256(content).hexdigest()


A, B, C = b"export A" * 1000, b"export B" * 1000, b"export C" * 1000
SHA_A, SHA_B, SHA_C = sha_of(A), sha_of(B), sha_of(C)
ADVICE_NONE = {"count": 0, "oldest_age_s": None, "retryable_sha256": None, "retryable_age_s": None}


def test_retry_copy_modes_and_the_callers_file(retry):
    source = retry.make("a.zip", A)
    os.chmod(source, 0o644)
    old_umask = os.umask(0)  # the modes are set explicitly, not left to the umask
    try:
        retry.fail(source)
    finally:
        os.umask(old_umask)
    copy = retry.dir / f"{SHA_A}.zip"
    assert retry.names() == [f"{SHA_A}.zip"]
    assert stat.S_IMODE(retry.dir.stat().st_mode) == 0o700
    assert stat.S_IMODE(copy.stat().st_mode) == 0o600
    assert copy.read_bytes() == A
    # Always a copy, never a hard link: the caller's file keeps its mode, its link count and its own inode.
    assert stat.S_IMODE(os.stat(source).st_mode) == 0o644
    assert os.stat(source).st_nlink == 1 and copy.stat().st_nlink == 1
    assert os.stat(source).st_ino != copy.stat().st_ino
    assert retry.stub.paths == [source]  # the import read the caller's file


def test_retry_copy_is_placed_before_parsing(retry):
    source = retry.make("a.zip", A)
    seen = []
    retry.stub.error = None
    from backend.src.ingestion import OuraParser

    def parse(parser, zip_path, work_dir=None):
        seen.append(retry.names())

    OuraParser.parse_zip = parse  # the fixture's monkeypatch restores it
    retry.sync.ingest_export(source)
    assert seen == [[f"{SHA_A}.zip"]]
    assert retry.names() == []


def test_vector_n3_completed_import_of_another_export_removes_a_waiting_copy(retry):
    """Export A fails at t; export B completes at t + 1 h."""
    t = retry.clock.ms
    retry.fail(retry.make("a.zip", A))
    assert retry.sync.import_retry_status(retry.clock()) == {
        "count": 1, "oldest_age_s": 0, "retryable_sha256": SHA_A, "retryable_age_s": 0}
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) is None
    assert retry.sync.import_retry_last_completed_ms() is None

    retry.clock.advance(hours=1)
    retry.sync.ingest_export(retry.make("b.zip", B))
    assert retry.names() == []  # the directory is empty
    state = retry.data / "import_state.json"
    assert json.loads(state.read_text()) == {"last_completed_ms": t + 3_600_000, "removal_pending": False}
    assert stat.S_IMODE(state.stat().st_mode) == 0o600
    assert sorted(p.name for p in retry.data.iterdir() if p.name.startswith("import_state")) == ["import_state.json"]
    assert retry.sync.import_retry_last_completed_ms() == t + 3_600_000
    assert retry.sync.import_retry_status(retry.clock()) == ADVICE_NONE  # the status shows nothing
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "unknown"  # the route's 404


def test_copy_older_than_the_last_completed_import_is_refused_and_kept(retry):
    retry.sync.ingest_export(retry.make("b.zip", B))  # completes at t
    completed = retry.clock.ms
    # A copy put back (its removal failed, or it was restored): made one second before the completed import.
    retry.dir.mkdir(mode=0o700, exist_ok=True)
    copy = retry.dir / f"{SHA_A}.zip"
    copy.write_bytes(A)
    os.utime(copy, ns=((completed - 1000) * 1_000_000,) * 2)
    before = (copy.read_bytes(), copy.stat().st_mtime_ns, copy.stat().st_mode)
    retry.clock.advance(minutes=5)

    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "older_than_last_import"
    assert (copy.read_bytes(), copy.stat().st_mtime_ns, copy.stat().st_mode) == before  # it stays, unchanged
    assert retry.sync.import_retry_status(retry.clock()) == {
        "count": 1, "oldest_age_s": 301, "retryable_sha256": None, "retryable_age_s": 301}
    assert retry.sync.import_retry_copies(retry.clock()) == [
        {"sha256": SHA_A, "size": len(A), "made_at_ms": completed - 1000, "verdict": "older_than_last_import"}]
    message = retry.sync.import_retry_message("older_than_last_import")
    assert message.startswith("This copy was made before the last completed import (")
    assert datetime.fromtimestamp(completed / 1000).strftime("%Y-%m-%d %H:%M") in message
    # Made at the very millisecond of the completed import: not "before" it.
    os.utime(copy, ns=(completed * 1_000_000,) * 2)
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) is None


def test_copy_expires_after_30_days(retry):
    retry.fail(retry.make("a.zip", A))
    copy = retry.dir / f"{SHA_A}.zip"
    retry.clock.advance(days=30)
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) is None  # exactly 30 days: not "more than"
    retry.sync.expire_import_retry(retry.clock())
    assert copy.exists()

    retry.clock.advance(days=1)
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "expired"
    assert copy.exists() and copy.read_bytes() == A  # a refusal deletes nothing
    assert retry.sync.import_retry_status(retry.clock()) == {
        "count": 1, "oldest_age_s": 31 * 86400, "retryable_sha256": None, "retryable_age_s": 31 * 86400}
    assert "more than 30 days ago" in retry.sync.import_retry_message("expired")

    retry.fail(retry.make("b.zip", B))  # the next import's expiry pass removes it, whatever that import does
    assert retry.names() == [f"{SHA_B}.zip"]


def test_copy_age_is_when_it_was_made_not_the_sources_age(retry):
    source = retry.make("a.zip", A)
    forty_days_ago = (retry.clock.ms - 40 * DAY_MS) * 1_000_000
    os.utime(source, ns=(forty_days_ago, forty_days_ago))
    retry.fail(source)
    copy = retry.dir / f"{SHA_A}.zip"
    assert copy.stat().st_mtime_ns == retry.clock.ms * 1_000_000
    assert retry.sync.import_retry_copies(retry.clock())[0]["made_at_ms"] == retry.clock.ms  # age 0
    assert os.stat(source).st_mtime_ns == forty_days_ago  # the caller's file is not touched
    retry.sync.expire_import_retry(retry.clock())
    retry.fail(retry.make("b.zip", B))  # and an import's expiry pass
    assert f"{SHA_A}.zip" in retry.names()
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) != "expired"


def test_second_failure_does_not_refresh_the_copy(retry):
    made = retry.clock.ms
    source = retry.make("a.zip", A)
    retry.fail(source)
    copy = retry.dir / f"{SHA_A}.zip"
    inode = copy.stat().st_ino
    retry.clock.advance(days=29)
    retry.fail(source)  # the same export fails again
    assert retry.names() == [f"{SHA_A}.zip"]  # one copy
    assert copy.stat().st_mtime_ns == made * 1_000_000 and copy.stat().st_ino == inode
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) is None

    retry.clock.advance(days=1)  # 30 days after it was made
    retry.sync.expire_import_retry(retry.clock())
    assert copy.exists()
    retry.clock.advance(milliseconds=1)  # more than 30 days after it was made, 1 day after the second failure
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "expired"
    retry.sync.expire_import_retry(retry.clock())
    assert retry.names() == []


def test_failed_retry_leaves_the_copy_and_a_completed_one_empties_the_directory(retry):
    retry.fail(retry.make("a.zip", A))
    retry.clock.advance(minutes=1)
    retry.fail(retry.make("b.zip", B))
    copy = retry.dir / f"{SHA_B}.zip"
    before = (copy.read_bytes(), copy.stat().st_mtime_ns, copy.stat().st_mode, copy.stat().st_ino)
    retry.clock.advance(days=2)

    retry.fail(str(copy))  # the retry imports the kept copy itself, and fails
    assert retry.stub.paths[-1] == str(copy)
    assert (copy.read_bytes(), copy.stat().st_mtime_ns, copy.stat().st_mode, copy.stat().st_ino) == before
    assert retry.names() == sorted([f"{SHA_A}.zip", f"{SHA_B}.zip"])

    retry.sync.ingest_export(str(copy))  # the retry completes
    assert retry.names() == []
    assert retry.sync.import_retry_last_completed_ms() == retry.clock.ms


def test_expiry_spares_the_file_the_call_was_asked_to_import(retry):
    retry.fail(retry.make("a.zip", A))
    retry.fail(retry.make("b.zip", B))
    retry.clock.advance(days=31)
    copy = retry.dir / f"{SHA_A}.zip"
    retry.fail(str(copy))
    assert retry.names() == [f"{SHA_A}.zip"]  # B expired and went; the file being imported stayed


def test_with_two_kept_copies_the_older_is_superseded(retry):
    retry.fail(retry.make("a.zip", A))
    retry.clock.advance(seconds=90)
    retry.fail(retry.make("b.zip", B))
    now = retry.clock()
    assert retry.sync.import_retry_verdict(SHA_A, now) == "superseded"
    assert retry.sync.import_retry_verdict(SHA_B, now) is None
    assert retry.sync.import_retry_status(now) == {
        "count": 2, "oldest_age_s": 90, "retryable_sha256": SHA_B, "retryable_age_s": 0}
    assert [(c["sha256"], c["verdict"]) for c in retry.sync.import_retry_copies(now)] == [
        (SHA_A, "superseded"), (SHA_B, None)]
    assert retry.sync.import_retry_message("superseded") == (
        f"A newer failed import is kept ({SHA_B[:12]}). Retry that one.")
    assert retry.sync.import_retry_path(SHA_B) == retry.dir / f"{SHA_B}.zip"
    assert retry.sync.import_retry_path(SHA_C) is None
    assert retry.names() == sorted([f"{SHA_A}.zip", f"{SHA_B}.zip"])  # a refusal removes nothing


def test_two_copies_made_in_the_same_millisecond_have_exactly_one_retryable(retry):
    retry.fail(retry.make("a.zip", A))
    retry.fail(retry.make("b.zip", B))
    verdicts = {sha: retry.sync.import_retry_verdict(sha, retry.clock()) for sha in (SHA_A, SHA_B)}
    assert sorted(verdicts.values(), key=str) == [None, "superseded"]
    assert retry.sync.import_retry_status(retry.clock())["retryable_sha256"] == max(SHA_A, SHA_B)


def test_verdict_unknown_for_anything_that_is_not_a_kept_hash(retry):
    retry.fail(retry.make("a.zip", A))
    (retry.data / "outside.zip").write_bytes(B)
    for name in (SHA_B, "", "x", SHA_A.upper(), SHA_A + "0", f"../{SHA_A}", "../outside", None, 5,
                 SHA_A[:-1] + "\n"):
        assert retry.sync.import_retry_verdict(name, retry.clock()) == "unknown", name
    assert retry.sync.import_retry_message("unknown") == "No kept import has this hash."
    assert retry.names() == [f"{SHA_A}.zip"]


def test_status_with_no_directory_and_no_state(retry):
    assert not retry.dir.exists()
    assert retry.sync.import_retry_status(retry.clock()) == ADVICE_NONE
    assert retry.sync.import_retry_copies(retry.clock()) == []
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "unknown"
    assert not retry.dir.exists()  # reading creates nothing
    (retry.data / "import_state.json").write_text("not json")
    assert retry.sync.import_retry_last_completed_ms() is None


@pytest.mark.parametrize("raw, expected", [
    ("[]", (None, False)), ("123", (None, False)), ("null", (None, False)),
    ('[{"last_completed_ms": 1}]', (None, False)),
    ('{"last_completed_ms": true, "removal_pending": true}', (None, False)),
    ('{"last_completed_ms": 1.8e12, "removal_pending": true}', (None, False)),
    ('{"last_completed_ms": "1800000000000", "removal_pending": true}', (None, False)),
    ('{"last_completed_ms": 5, "removal_pending": 1}', (5, False)),
    ('{"last_completed_ms": 5, "removal_pending": "true"}', (5, False)),
    ('{"last_completed_ms": 5}', (5, False)),
    ('{"last_completed_ms": 5, "removal_pending": true}', (5, True)),
    ("[" * 100_000 + "]" * 100_000, (None, False)),
])
def test_a_hand_edited_import_state_is_read_through_its_guards(retry, raw, expected):
    """Final audit gap-g2-2 (amendment 17 D-1 point 2): only an int last_completed_ms (not a bool) counts, and
    removal_pending only when it is exactly true; a deeply nested file reads as unreadable instead of raising."""
    (retry.data / "import_state.json").write_text(raw)
    assert retry.sync._import_state() == expected
    retry.sync.import_retry_status(retry.clock())                   # never raises


def test_files_that_are_not_copies_are_not_counted(retry):
    retry.fail(retry.make("a.zip", A))
    (retry.dir / "notes.txt").write_text("x")
    (retry.dir / f"{SHA_B}.zip.part").write_bytes(b"half")
    assert retry.sync.import_retry_status(retry.clock())["count"] == 1
    assert retry.sync.import_retry_verdict(SHA_B, retry.clock()) == "unknown"


def test_invalid_export_leaves_no_copy_and_removes_only_its_own(retry):
    from backend.src.ingestion.manager import InvalidExportError

    retry.fail(retry.make("a.zip", A))
    retry.clock.advance(minutes=1)
    retry.fail(retry.make("b.zip", B), error=InvalidExportError("not an export"))
    assert retry.names() == [f"{SHA_A}.zip"]
    assert retry.sync.import_retry_last_completed_ms() is None  # nothing completed
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) is None


def test_invalid_export_through_the_real_parser_leaves_no_copy(retry, monkeypatch):
    from backend.src.ingestion import OuraParser
    from backend.src.ingestion.manager import InvalidExportError

    monkeypatch.undo()  # the real parse_zip; the file is not a zip, so nothing reaches the database
    monkeypatch.setenv("CRACKED_OURA_DATA_DIR", str(retry.data))
    assert not isinstance(OuraParser.parse_zip, StubImport)
    with pytest.raises(InvalidExportError):
        retry.sync.ingest_export(retry.make("bad.zip", b"this is not a zip"), work_dir=str(retry.data))
    assert retry.names() == []


def test_keep_on_failure_false_leaves_no_copy(retry):
    retry.fail(retry.make("a.zip", A), keep_on_failure=False)
    assert retry.names() == [] and not retry.dir.exists()
    # ... and a completed one still clears the directory and records the time (every caller).
    retry.fail(retry.make("b.zip", B))
    retry.sync.ingest_export(retry.make("a.zip", A), keep_on_failure=False)
    assert retry.names() == []
    assert retry.sync.import_retry_last_completed_ms() == retry.clock.ms


def test_seed_tool_never_keeps_its_synthetic_export():
    """devtools.synthetic_export.seed_data_dir passes keep_on_failure=False (amendment 14 D-1 point 4)."""
    import inspect

    from backend.src.devtools import synthetic_export

    assert "ingest_export(zip_path, keep_on_failure=False)" in inspect.getsource(synthetic_export.seed_data_dir)


def test_nothing_is_imported_when_the_copy_cannot_be_made(retry):
    retry.dir.write_text("a file where the directory should be")
    with pytest.raises(RuntimeError, match="nothing was imported"):
        retry.sync.ingest_export(retry.make("a.zip", A))
    assert retry.stub.paths == []
    from backend.src.datalock import data_write_lock

    assert not data_write_lock.locked()


def test_other_failures_and_interrupts_remove_nothing(retry):
    retry.fail(retry.make("a.zip", A))
    retry.clock.advance(minutes=1)
    retry.fail(retry.make("b.zip", B), error=KeyboardInterrupt())
    assert retry.names() == sorted([f"{SHA_A}.zip", f"{SHA_B}.zip"])
    from backend.src.datalock import data_write_lock

    assert not data_write_lock.locked()


def test_service_start_removes_parts_and_expired_copies(retry):
    from backend.src.sync import SyncService

    retry.fail(retry.make("a.zip", A))
    retry.clock.advance(days=31)
    retry.fail(retry.make("b.zip", B))
    retry.fail(retry.make("c.zip", C))
    (retry.dir / f"{SHA_C}.zip.part").write_bytes(b"half")
    assert retry.names() == sorted([f"{SHA_B}.zip", f"{SHA_C}.zip", f"{SHA_C}.zip.part"])  # A went at B's import
    retry.clock.advance(days=30, milliseconds=1)

    class Config:
        def get_config(self):
            return {"state": "idle"}

    SyncService(automator=object(), config=Config()).recover_after_restart()
    assert retry.names() == []


_CHILD = """
import os, sys
from backend.src import sync
from backend.src.ingestion import OuraParser

def die(*args, **kwargs):
    os._exit(9)

if sys.argv[2] == "import":
    OuraParser.parse_zip = die  # killed during the import
else:
    def half(src, dst, length=0):  # killed while the copy is written
        dst.write(src.read(100)); dst.flush(); os._exit(9)
    sync.shutil.copyfileobj = half
sync.ingest_export(sys.argv[1])
os._exit(0)
"""


def _killed_import(retry, source: str, where: str) -> None:
    env = {**os.environ, "CRACKED_OURA_DATA_DIR": str(retry.data), "PYTHONPATH": str(REPO_ROOT)}
    result = subprocess.run([sys.executable, "-c", _CHILD, source, where], env=env, cwd=str(REPO_ROOT),
                            capture_output=True, timeout=120)
    assert result.returncode == 9, result.stderr.decode()[-2000:]


def test_process_killed_during_the_import_leaves_a_retryable_copy(retry):
    source = retry.make("a.zip", A)
    _killed_import(retry, source, "import")
    assert retry.names() == [f"{SHA_A}.zip"]
    copy = retry.dir / f"{SHA_A}.zip"
    assert copy.read_bytes() == A and stat.S_IMODE(copy.stat().st_mode) == 0o600
    now = copy.stat().st_mtime_ns // 1_000_000 + 1000  # the child used the real clock
    assert retry.sync.import_retry_verdict(SHA_A, now) is None
    assert retry.sync.import_retry_status(now)["retryable_sha256"] == SHA_A


def test_process_killed_while_the_copy_is_written_leaves_only_a_part(retry):
    source = retry.make("a.zip", A)
    _killed_import(retry, source, "copy")
    assert retry.names() == [f"{SHA_A}.zip.part"]
    assert (retry.dir / f"{SHA_A}.zip.part").stat().st_size == 100
    assert retry.sync.import_retry_status(retry.clock()) == ADVICE_NONE  # a part is not a copy
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "unknown"

    retry.fail(retry.make("b.zip", B))  # the next import removes it
    assert retry.names() == [f"{SHA_B}.zip"]
    retry.fail(source)  # and the same export can be kept again, whole
    assert (retry.dir / f"{SHA_A}.zip").read_bytes() == A


# --- (n) and the real import: copies through a whole import ---

def test_n_real_import_of_a_different_export_removes_a_waiting_copy(guard_env, tmp_path, monkeypatch):
    from backend.src import sync
    from backend.src.ingestion.manager import ExportImportError

    first, second = export_1(), export_2()
    with monkeypatch.context() as patch:
        FailAt(patch, "_upsert", 1)
        with pytest.raises(ExportImportError):
            run_import(tmp_path, first, name="first.zip")
    directory = _retry_dir(guard_env.data_dir)
    assert [p.name for p in directory.iterdir()] == [f"{sha_of(first.data())}.zip"]
    now = sync._now_ms()
    assert sync.import_retry_status(now)["retryable_sha256"] == sha_of(first.data())

    run_import(tmp_path, second, name="second.zip")  # a different export completes
    assert list(directory.iterdir()) == []
    assert sync.import_retry_status(sync._now_ms()) == ADVICE_NONE
    assert sync.import_retry_verdict(sha_of(first.data()), sync._now_ms()) == "unknown"
    assert now <= sync.import_retry_last_completed_ms() <= sync._now_ms()
    assert dump_all() == second.expected()


def test_upload_route_failure_keeps_a_copy_although_the_route_deletes_its_file(guard_env, client, monkeypatch):
    export = export_1()
    with monkeypatch.context() as patch:
        FailAt(patch, "_upsert", 1)
        response = client.post("/api/ingest/zip", files={"file": ("export.zip", export.data(), "application/zip")})
    assert response.status_code == 500
    directory = _retry_dir(guard_env.data_dir)
    assert [p.name for p in directory.iterdir()] == [f"{sha_of(export.data())}.zip"]
    assert list((Path(guard_env.data_dir) / "uploads").iterdir()) == []  # the route's own file is gone

    from backend.src.sync import ingest_export

    ingest_export(str(directory / f"{sha_of(export.data())}.zip"))  # the retry, from the kept copy
    assert dump_all() == export.expected()
    assert list(directory.iterdir()) == []
