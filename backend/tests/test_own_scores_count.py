"""
WP-OS0 (backend/src/devtools/own_scores_count.py and .sql): on a planted database it prints counts, tags,
upload days, interval and jitter bins and in/out-of-night counts only,
with hand-counted values, and leaves the database file unchanged.
"""

import hashlib
import json
import os
import re
import sqlite3
import subprocess
import sys
from datetime import datetime
from pathlib import Path

import pytest
from sqlalchemy import create_engine
from test_ring_pipeline import Ring, anchors_every, bedtime, ms, wrec
from test_ring_pipeline import env as pipeline_env  # noqa: F401 (a fixture)

from backend.src.devtools import own_scores_count
from backend.src.models import Base
from backend.src.ring import layouts

REPO_ROOT = Path(__file__).resolve().parents[2]
SECRET = b"SNH;PLANTED-SERIAL"  # a hand-made 0x43 body; must never show
DAY1_MS = 1_765_000_000_000  # 2025-12-06 05:46:40 UTC
DAY2_MS = DAY1_MS + 86_400_000


def _batch(conn, pk: int, received_ms: int, records: list) -> None:
    """One batch, records inserted as the store does: seq = index in delivery order (here ring_ms order)."""
    conn.execute(
        "INSERT INTO ring_upload_batch (id, batch_id, device_id, ring_id, session_id, session_seq, final, "
        "captured_at_ms, received_at_ms, record_count, new_count, max_ring_ms, body_sha256, cursor_start_ms, "
        "cursor_end_ms, header) VALUES (?, ?, 'd', 1, 's', ?, 1, 0, ?, ?, ?, NULL, ?, 0, 0, '{}')",
        (pk, f"b{pk}", pk, received_ms, len(records), len(records), "0" * 64))
    for seq, (ring_ms, tag, body) in enumerate(sorted(records)):
        conn.execute("INSERT INTO ring_record (ring_id, tag, ring_ms, body, ctl, flags, batch_pk, seq) "
                     "VALUES (1, ?, ?, ?, 0, 0, ?, ?)", (tag, ring_ms, body, pk, seq))


def _every(tag: int, start: int, step: int, n: int, jitter: bool = False) -> list:
    return [(start + i * step + ((300 if i % 2 else -300) if jitter else 0), tag, bytes([i % 256, 1]))
            for i in range(n)]


@pytest.fixture
def planted(tmp_path):
    data = tmp_path / "data"
    data.mkdir()
    db = data / "oura_database.db"
    engine = create_engine(f"sqlite:///{db}")
    Base.metadata.create_all(engine)
    engine.dispose()
    conn = sqlite3.connect(db)
    # Boot A, part 1: 0x46 every 60 s, 0x47 every 30 s, 0x6c every 20 min, 0x43 at hand-picked intervals.
    t0 = 1_000_000
    part1 = _every(0x46, t0, 60_000, 100) + _every(0x47, t0, 30_000, 200) + _every(0x6c, t0, 1_200_000, 3)
    part1.append((500, 0x41, b"\x01"))
    gaps = (9_600, 20_400, 30_000, 44_900, 45_000, 70_000, 80_000, 84_900)  # bins 10 20 30 40 50 70 80 80
    at = t0
    part1.append((at, 0x43, SECRET))
    for gap in gaps:
        at += gap
        part1.append((at, 0x43, SECRET + bytes([gap % 251])))
    _batch(conn, 1, DAY1_MS, part1)
    # Boot A, part 2, after a 61-minute gap, with +-300 ms jitter.
    t1 = t0 + 99 * 60_000 + 61 * 60_000
    _batch(conn, 2, DAY1_MS + 3_600_000, _every(0x46, t1, 60_000, 50, True) + _every(0x47, t1, 30_000, 100, True))
    # A reboot: boot B, ring_ms restarting near 0, uploaded the next day.
    _batch(conn, 3, DAY2_MS, [(400, 0x41, b"\x02")] + _every(0x46, 10_000, 60_000, 40, True)
           + _every(0x47, 10_000, 30_000, 80, True))

    def hr(*values):
        return json.dumps([{"timestamp": f"2025-12-06T0{i}:00:00", "value": v} for i, v in enumerate(values)])

    # Statement 3's RHR/HRV columns: r1 has 5 non-zero values (a 0 and a null are not values): both null. r3 has 6
    # but no average_hrv: only HRV null. r5 has both. r2 has no series.
    sessions = [("r1", "ring-motion-1", "long_sleep", 25_000, hr(60, 61, 62, 63, 64, 0, None), 50, 40),
                ("r2", "ring-motion-1", "long_sleep", None, None, None, None),
                ("r3", "ring-motion-1", "long_sleep", 24_000, hr(60, 61, 62, 63, 64, 65), 48, None),
                ("r4", "ring-motion-1", "short_sleep", None, None, None, None),
                ("r5", "ring-motion-2", "long_sleep", 26_000, hr(60, 61, 62, 63, 64, 65), 47, 41),
                ("o1", None, "long_sleep", None, None, None, None)]
    conn.executemany("INSERT INTO sleep_session (id, day, sleep_algorithm_version, type, total_sleep_duration, "
                     "hr_data, lowest_heart_rate, average_hrv) VALUES (?, '2025-12-06', ?, ?, ?, ?, ?, ?)", sessions)
    conn.commit()
    conn.close()
    return data


def _run(data_dir: Path) -> subprocess.CompletedProcess:
    env = {**os.environ, "CRACKED_OURA_DATA_DIR": str(data_dir), "TZ": "UTC"}
    return subprocess.run([sys.executable, "-m", "backend.src.devtools.own_scores_count"], cwd=REPO_ROOT,
                          env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=60)


def _tables(stdout: str) -> list:
    """The five printed tables, each a list of tuples, header first."""
    blocks = [b for b in stdout.strip("\n").split("\n\n")]
    return [[tuple(line.split("\t")) for line in block.splitlines()] for block in blocks]


def test_hand_counted_output_and_unchanged_file(planted):
    db = planted / "oura_database.db"
    before = hashlib.sha256(db.read_bytes()).hexdigest()
    done = _run(planted)
    assert (done.returncode, done.stderr) == (0, "")
    assert hashlib.sha256(db.read_bytes()).hexdigest() == before
    assert sorted(os.listdir(planted)) == ["oura_database.db"]
    presence, cadence, nights, jitter, places = _tables(done.stdout)[:5]
    assert places == [("tag", "place", "records", "nights_with", "ring_nights")] + [
        (tag, place, "0", "0", "0") for tag in ("0x60", "0x72") for place in ("in a night", "outside", "undated")]
    assert presence == [
        ("tag", "status", "upload_day", "records"),
        ("0x41", "stored only", "2025-12-06", "1"), ("0x41", "stored only", "2025-12-07", "1"),
        ("0x43", "stored only", "2025-12-06", "9"),
        ("0x6c", "stored only", "2025-12-06", "3"),
        ("0x46", "decoded", "2025-12-06", "150"), ("0x46", "decoded", "2025-12-07", "40"),
        ("0x47", "decoded", "2025-12-06", "300"), ("0x47", "decoded", "2025-12-07", "80"),
    ]
    # Delivery order keeps the boots apart: one '<=0' pair for the reboot, one '>600' for the gap.
    assert cadence == [
        ("tag", "interval_s", "pairs"),
        ("0x41", "<=0", "1"),
        ("0x43", "80", "2"), ("0x43", "10", "1"), ("0x43", "20", "1"), ("0x43", "30", "1"),
        ("0x43", "40", "1"), ("0x43", "50", "1"), ("0x43", "other", "1"),
        ("0x46", "60", "187"), ("0x46", "<=0", "1"), ("0x46", ">600", "1"),
        ("0x47", "30", "377"), ("0x47", "<=0", "1"), ("0x47", ">600", "1"),
        ("0x6c", ">600", "2"),
    ]
    assert nights == [("ring_nights", "null_tst_nights", "null_rhr_nights", "null_hrv_nights"), ("4", "1", "2", "3")]
    # 199 exact pairs in part 1; 99 + 79 pairs that alternate 30 s +-600 ms in the jittered parts.
    assert jitter == [("tag", "jitter_ms", "pairs"), ("0x47", "0", "199"), ("0x47", "1-10", "0"),
                      ("0x47", "11-100", "0"), ("0x47", "101-300", "0"), ("0x47", "301-1000", "178"),
                      ("0x47", "1001-5000", "0")]


def test_output_holds_only_counts_bins_tags_and_days(planted):
    out = "\n\n".join(_run(planted).stdout.split("\n\n")[:5])  # statement 6 has its own test below
    assert "SNH" not in out and "PLANTED" not in out
    cell = re.compile(r"0x[0-9a-f]{2}|decoded|decoded \(0x24 only\)|stored only|[0-9]{4}-[0-9]{2}-[0-9]{2}|[0-9]+"
                      r"|<=0|>600|other|tag|status|upload_day|records|interval_s|pairs|ring_nights|null_tst_nights"
                      r"|null_rhr_nights|null_hrv_nights"
                      r"|jitter_ms|1-10|11-100|101-300|301-1000|1001-5000|place|in a night|outside|undated|nights_with")
    for line in out.splitlines():
        for value in filter(None, line.split("\t")):
            assert cell.fullmatch(value), value
    # No planted ring_ms (all >= 400) or interval over 600 s shows as a count by accident.
    assert max(int(v) for v in re.findall(r"(?<![0-9-])[0-9]+(?![0-9-])", out)) <= 600


def test_sql_is_select_only():
    words = (r"\b(INSERT|UPDATE|DELETE|CREATE|DROP|ALTER|ATTACH|DETACH|PRAGMA|REPLACE|VACUUM|REINDEX|BEGIN|COMMIT"
             r"|TEMP|body)\b")
    for sql in own_scores_count.statements(own_scores_count.SQL_PATH.read_text()):
        assert re.match(r"(SELECT|WITH)\b", sql)
        assert not re.search(words, sql, re.IGNORECASE), sql


def test_a_cell_outside_the_allow_list_prints_only_the_class_name(planted, tmp_path, monkeypatch):
    sql = tmp_path / "leak.sql"
    sql.write_text("SELECT body AS tag FROM ring_record WHERE tag = 0x43;\n")
    monkeypatch.setattr(own_scores_count, "SQL_PATH", sql)
    with pytest.raises(ValueError) as caught:
        own_scores_count.run(planted / "oura_database.db")
    assert str(caught.value) == ""


def test_a_missing_database_prints_only_the_class_name(tmp_path):
    done = _run(tmp_path)
    assert (done.returncode, done.stdout, done.stderr) == (1, "FileNotFoundError\n", "")
    assert os.listdir(tmp_path) == []


# --- Gaps that mutants and review 52f026ab (B-2) left open ---

@pytest.mark.parametrize("column, good, bad", [
    ("status", ["decoded", "decoded (0x24 only)", "stored only"], ["decodedX", "stored", "decoded (0x24)", ""]),
    ("upload_day", ["2025-12-06"], ["2025-1-06", "2025-12-6", "25-12-06", "2025-12-06 01"]),
    ("interval_s", ["<=0", ">600", "other", "0", "10", "90", "100", "590", "600"],
     ["5", "05", "605", "610", "700", "1000", "-10", "<0", ">60"]),
    ("tag", ["0x00", "0xff"], ["0xFF", "0x1", "43"]),
    ("place", ["in a night", "outside", "undated"], ["Undated", "", "inside", "in a night ", "Outside",
                                                     "2025-12-06 23:00:00"]),
    ("nights_with", ["0", "12"], ["", "-1", "1.5"]),
    ("jitter_ms", ["0", "1-10", "11-100", "101-300", "301-1000", "1001-5000"],
     ["", "1", "10", "0-10", "1001-5001", ">5000", "-5"]),
])
def test_cell_allow_lists(column, good, bad):
    pattern = own_scores_count._ALLOWED[column]
    assert all(pattern.fullmatch(v) for v in good)
    assert not any(pattern.fullmatch(v) for v in bad)


def _edge_db(tmp_path) -> Path:
    db = tmp_path / "edge.db"
    engine = create_engine(f"sqlite:///{db}")
    Base.metadata.create_all(engine)
    engine.dispose()
    conn = sqlite3.connect(db)
    # Delivery order: ring 1 [0, 600000], ring 2 [5000000, 5060000], ring 1 [600000 again, another body]
    for pk, ring, records in ((1, 1, [0, 600_000]), (2, 2, [5_000_000, 5_060_000]), (3, 1, [600_000])):
        conn.execute(
            "INSERT INTO ring_upload_batch (id, batch_id, device_id, ring_id, session_id, session_seq, final, "
            "captured_at_ms, received_at_ms, record_count, new_count, max_ring_ms, body_sha256, cursor_start_ms, "
            "cursor_end_ms, header) VALUES (?, ?, 'd', ?, 's', ?, 1, 0, ?, 1, 1, NULL, ?, 0, 0, '{}')",
            (pk, f"b{pk}", ring, pk, DAY1_MS, "0" * 64))
        for seq, ring_ms in enumerate(records):
            conn.execute("INSERT INTO ring_record (ring_id, tag, ring_ms, body, ctl, flags, batch_pk, seq) "
                         "VALUES (?, 70, ?, ?, 0, 0, ?, ?)", (ring, ring_ms, bytes([pk]), pk, seq))
    conn.commit()
    conn.close()
    return db


def test_zero_interval_600_s_boundary_and_one_partition_per_ring(tmp_path):
    lines = own_scores_count.run(_edge_db(tmp_path))
    cadence = lines[lines.index("tag\tinterval_s\tpairs") + 1:]
    cadence = cadence[:cadence.index("")]
    # ring 1: 600 s exactly is bin 600 (not '>600'), then a repeat at the same ring_ms is '<=0'; ring 2: 60
    assert cadence == ["0x46\t60\t1", "0x46\t600\t1", "0x46\t<=0\t1"]


def test_the_connection_is_read_only(tmp_path, monkeypatch):
    db = _edge_db(tmp_path)
    conn = own_scores_count.connect(db)
    with pytest.raises(sqlite3.OperationalError):
        conn.execute("CREATE TABLE x (a)")
    conn.close()
    seen = []
    monkeypatch.setattr(own_scores_count.sqlite3, "connect", lambda target, **kw: seen.append((target, kw)))
    own_scores_count.connect(db)
    uri, kw = seen[0]
    assert kw == {"uri": True} and uri.startswith("file:")
    assert set(uri.split("?", 1)[1].split("&")) == {"mode=ro", "immutable=1"}


def test_a_database_changed_during_the_run_prints_only_the_class_name(planted, monkeypatch, capsys):
    from backend.src import paths

    db = planted / "oura_database.db"
    monkeypatch.setattr(paths, "READ_ONLY", paths.READ_ONLY)
    monkeypatch.setattr(paths, "get_user_data_dir", lambda: planted)
    real = own_scores_count.run

    def run_then_write(path):
        out = real(path)
        st = os.stat(db)
        os.utime(db, ns=(st.st_atime_ns, st.st_mtime_ns + 1_000_000_000))
        return out

    monkeypatch.setattr(own_scores_count, "run", run_then_write)
    assert own_scores_count.main() == 1
    assert capsys.readouterr() == ("DatabaseChanged\n", "")


def test_a_fresh_data_dir_is_not_created(tmp_path):
    fresh = tmp_path / "fresh"
    done = _run(fresh)
    assert (done.returncode, done.stdout, done.stderr) == (1, "FileNotFoundError\n", "")
    assert not fresh.exists()


# --- Statement 4: 0x47 per-record jitter ---

def _jitter_db(tmp_path, deliveries: list) -> Path:
    """One batch per (ring_id, tag, ring_ms list), delivered in list order."""
    data = tmp_path / "jitter"
    data.mkdir()
    db = data / "oura_database.db"
    engine = create_engine(f"sqlite:///{db}")
    Base.metadata.create_all(engine)
    engine.dispose()
    conn = sqlite3.connect(db)
    for pk, (ring, tag, times) in enumerate(deliveries, 1):
        conn.execute(
            "INSERT INTO ring_upload_batch (id, batch_id, device_id, ring_id, session_id, session_seq, final, "
            "captured_at_ms, received_at_ms, record_count, new_count, max_ring_ms, body_sha256, cursor_start_ms, "
            "cursor_end_ms, header) VALUES (?, ?, 'd', ?, 's', ?, 1, 0, ?, 1, 1, NULL, ?, 0, 0, '{}')",
            (pk, f"b{pk}", ring, pk, DAY1_MS, "0" * 64))
        for seq, ring_ms in enumerate(times):
            conn.execute("INSERT INTO ring_record (ring_id, tag, ring_ms, body, ctl, flags, batch_pk, seq) "
                         "VALUES (?, ?, ?, ?, 0, 0, ?, ?)", (ring, tag, ring_ms, bytes([pk]), pk, seq))
    conn.commit()
    conn.close()
    return db


def _times(intervals: list, start: int = 1_000_000) -> list:
    out = [start]
    for gap in intervals:
        out.append(out[-1] + gap)
    return out


def _bins(db: Path) -> list:
    """Statement 4's counts, in printed order."""
    lines = own_scores_count.run(db)
    start = lines.index("tag\tjitter_ms\tpairs") + 1
    rows = [line.split("\t") for line in lines[start:lines.index("", start)]]
    assert [r[:2] for r in rows] == [["0x47", b] for b in
                                     ("0", "1-10", "11-100", "101-300", "301-1000", "1001-5000")]
    return [int(r[2]) for r in rows]


def test_jitter_bins_of_known_intervals_and_unchanged_file(tmp_path):
    gaps = [30_000] + [30_000 + sign * d for d in (5, 50, 200, 700, 3000) for sign in (1, -1)]
    db = _jitter_db(tmp_path, [(1, 0x47, _times(gaps + [31_000, 60_000])),
                               (1, 0x46, _times([30_000] * 5))])  # another tag never counts
    before = hashlib.sha256(db.read_bytes()).hexdigest()
    done = _run(db.parent)
    assert (done.returncode, done.stderr) == (0, "")
    assert hashlib.sha256(db.read_bytes()).hexdigest() == before
    assert os.listdir(db.parent) == ["oura_database.db"]
    assert _bins(db) == [1, 2, 2, 2, 3, 2]  # 31 s is in 301-1000; 60 s is outside the window


@pytest.mark.parametrize("sign", [1, -1])
def test_jitter_bin_edges(tmp_path, sign):
    distances = (1, 10, 11, 100, 101, 300, 301, 1000, 1001, 5000, 5001)
    db = _jitter_db(tmp_path, [(1, 0x47, _times([30_000 + sign * d for d in distances]))])
    assert _bins(db) == [0, 2, 2, 2, 2, 2]  # 5001 is outside


def test_a_reboot_or_a_second_ring_makes_no_jitter_pair(tmp_path):
    # Ring 1 reboots after 130 s. In ring_ms order 70 000 -> 100 000 would be a false 30-s pair, and so would
    # ring 1's last record (70 000) -> ring 2's first (100 000).
    db = _jitter_db(tmp_path, [(1, 0x47, [100_000, 130_000]), (1, 0x47, [400, 70_000]), (2, 0x47, [100_000])])
    assert _bins(db) == [1, 0, 0, 0, 0, 0]


def test_a_jitter_label_outside_the_allow_list_prints_only_the_class_name(tmp_path, monkeypatch, capsys):
    from backend.src import paths

    db = _jitter_db(tmp_path, [(1, 0x47, [0, 30_000])])
    sql = tmp_path / "leak.sql"
    sql.write_text("SELECT '0x47' AS tag, '30000' AS jitter_ms, 1 AS pairs;\n")
    monkeypatch.setattr(own_scores_count, "SQL_PATH", sql)
    monkeypatch.setattr(paths, "READ_ONLY", paths.READ_ONLY)
    monkeypatch.setattr(paths, "get_user_data_dir", lambda: db.parent)
    assert own_scores_count.main() == 1
    assert capsys.readouterr() == ("ValueError\n", "")


# --- Statement 5: 0x60 and 0x72 inside and outside ring nights ---

def test_records_are_counted_inside_and_outside_ring_nights(pipeline_env):  # noqa: F811
    """
    Three nights of 23:00-07:00 New York time (04:00-12:00 UTC), dated and written by the real pipeline, plus a
    1-hour nap. The third night has neither tag; the second has 0x60 only.
    """
    origin = ms(2025, 12, 1)
    ring = Ring(ms(2025, 12, 1), tz="America/New_York")
    hour = 3_600_000
    starts = [ms(2025, 12, d, 4) for d in (3, 4, 5)]
    records = anchors_every(origin, ms(2025, 12, 3), ms(2025, 12, 5, 14), step_ms=hour)
    records += [bedtime(origin, start + 8 * hour + 60_000, start, start + 8 * hour) for start in starts]
    nap = ms(2025, 12, 3, 18)
    records.append(bedtime(origin, nap + hour + 60_000, nap, nap + hour))

    def put(tag, *times):
        records.extend(wrec(t - origin, tag, SECRET + bytes([i])) for i, t in enumerate(times))

    first, second = starts[0], starts[1]
    put(0x60, first, first + hour, first + 8 * hour - 1000, second + hour,  # in: both bounds' inner edges
        first - 1000, first + 8 * hour, nap + 60_000, ms(2025, 12, 4, 2))   # out, out, the nap (in), out
    put(0x72, first + 2 * hour, first + 7 * hour,  # 06:00 local, in; read as UTC it would be outside
        ms(2025, 12, 3, 15), ms(2025, 12, 4, 16))
    put(0x60, ms(2026, 1, 20))  # its clock puts it weeks after the batch arrived: the server cannot date it
    ring.upload(records, received_ms=ms(2025, 12, 5, 15))
    ring.run()
    assert len(ring.sessions()) == 4

    lines = own_scores_count.run(Path(own_scores_count.paths.get_user_data_dir()) / "oura_database.db")
    at = lines.index("tag\tplace\trecords\tnights_with\tring_nights")
    assert lines[at:at + 8] == [
        "tag\tplace\trecords\tnights_with\tring_nights",
        "0x60\tin a night\t5\t2\t3",
        "0x60\toutside\t3\t2\t3",
        "0x60\tundated\t1\t2\t3",
        "0x72\tin a night\t2\t1\t3",
        "0x72\toutside\t2\t1\t3",
        "0x72\tundated\t0\t1\t3",
        "",
    ]
    out = "\n".join(lines[at:at + 8])
    assert "SNH" not in out and "PLANTED" not in out and "2025" not in out


# --- Statement 6: the decoded 0x72 and 0x60 records (WP-B) ---

HOUR = 3_600_000
NIGHT_MS = 7 * HOUR // 2   # 3.5 h: long_sleep, 420 slots
STILL, MOVING, OUTSIDE = 0.6, 2.0, 3.0   # v0 values that encode exactly (153/255, 2, 3)


def _acm(v0: float) -> bytes:
    return layouts.encode_sleep_acm([v0, 0.2, 0.2, 0.0, 0.0, 0.0])


def _decoded_ring(overlap: int, extra: list = (), invert: bool = False) -> list:
    """
    Two long nights of 23:00-02:30 New York time through the real pipeline, and statement 6's tables.
    Night 1: a 0x72 every 30 s (v0 MOVING on odd slots, else STILL), a 0x47 in the first `overlap` of those slots
    (5 s on odd slots; on even slots if `invert`), a 0x60 every 6 s of six 1000-ms beats except one (250, 2047,
    4 x 500), six 0x5d pairs at 62 bpm. Night 2: a 0x72 (STILL) in 336 of its 420 slots (80 %), ten 0x60 of
    1500-ms beats, three 0x5d pairs. Outside: twenty 0x72 at OUTSIDE and a 13-byte 0x60.
    """
    origin = ms(2025, 12, 1)
    ring = Ring(origin, tz="America/New_York")
    first, second = ms(2025, 12, 3, 4), ms(2025, 12, 4, 4)
    records = anchors_every(origin, ms(2025, 12, 3), ms(2025, 12, 4, 14), step_ms=HOUR)
    records += [bedtime(origin, s + NIGHT_MS + 60_000, s, s + NIGHT_MS) for s in (first, second)]

    def put(at, tag, body):
        records.append(wrec(at - origin, tag, body))

    for i in range(420):
        t = first + i * 30_000
        put(t + 1000, 0x72, _acm(MOVING if i % 2 else STILL))
        if i < overlap:
            put(t, 0x47, layouts.encode_motion(5 if bool(i % 2) != invert else 0))
    for i in range(2100):
        beats = [(250, 0), (2047, 0)] + [(500, 0)] * 4 if i == 0 else [(1000, 0)] * 6
        put(first + i * 6000 + 500, 0x60, layouts.encode_ibi_amplitude(beats))
    put(first + HOUR + 10_000, 0x5d, layouts.encode_hrv([(62, 30)] * 6))
    for i in range(336):
        put(second + i * 30_000 + 1000, 0x72, _acm(STILL))
    for i in range(10):
        put(second + i * 60_000 + 3000, 0x60, layouts.encode_ibi_amplitude([(1500, 0)] * 6))
    put(second + HOUR + 10_000, 0x5d, layouts.encode_hrv([(45, 30)] * 3))
    for i in range(20):
        put(ms(2025, 12, 3, 15) + i * 30_000 + 1000, 0x72, _acm(OUTSIDE))
    put(ms(2025, 12, 3, 16), 0x60, SECRET[:13])
    for at, tag, body in extra:
        put(at, tag, body)
    ring.upload(records, received_ms=ms(2025, 12, 4, 15))
    ring.run()
    assert [s[2] for s in ring.sessions()] == [NIGHT_MS // 1000] * 2
    lines = own_scores_count.run(Path(own_scores_count.paths.get_user_data_dir()) / "oura_database.db")
    at = lines.index("tag\tlength\trecords")
    lines = _without7(lines)   # statement 7 has its own tests
    tables = [[tuple(line.split("\t")) for line in block.split("\n")]
              for block in "\n".join(lines[at:]).strip("\n").split("\n\n")]
    out = "\n".join(lines[at:])
    assert "SNH" not in out and "PLANTED" not in out and "2025" not in out and "ring-" not in out
    return tables


NIGHTS = [("night", "slots", "coverage_0x47", "coverage_merged", "hr_0x60", "ibi_sum_ratio", "hr_diff_0x5d"),
          ("1", "420", None, "1.000", "60.0", "1.000", "2.0"),
          ("2", "420", "0.000", "0.800", "40.0", "0.007", "-")]


def _nights(overlap: int) -> list:
    return [NIGHTS[0], NIGHTS[1][:2] + (f"{overlap / 420:.3f}",) + NIGHTS[1][3:], NIGHTS[2]]


def _stats(v0_in: tuple, v0_out: tuple, n_in: int, n_out: int) -> list:
    rows = [("statistic", "place", "values", "p5", "p50", "p95")]
    for k in range(6):
        for place, n, v0 in (("in a night", n_in, v0_in), ("outside", n_out, v0_out)):
            rest = "0.2000" if k < 3 else "0.0000"
            rows.append((f"v{k}", place, str(n), *(v0 if k == 0 else (rest,) * 3)))
    return rows


def _oura_night(items: tuple = (1, 1, 1, 2)) -> None:
    """One Oura night whose movement_30_sec repeats `items`: by default moving in 1 of 4 slots."""
    from backend.src.ring import db as ring_db

    conn = sqlite3.connect(Path(own_scores_count.paths.get_user_data_dir()) / "oura_database.db")
    conn.execute("INSERT INTO sleep_session (id, day, type, bedtime_start, bedtime_end, time_in_bed, "
                 "movement_30_sec) VALUES ('oura-a', '2025-11-20', 'long_sleep', ?, ?, 3600, ?)",
                 (ring_db.sql_datetime(datetime(2025, 11, 19, 23)), ring_db.sql_datetime(datetime(2025, 11, 20)),
                  json.dumps({"timestamp": "2025-11-19T23:00:00", "interval": 30, "items": list(items) * 30})))
    conn.commit()
    conn.close()


def test_statement_6_with_200_or_more_shared_slots(pipeline_env):  # noqa: F811
    _oura_night((1, 2, 1, 2))   # moving_share 0.5: v0 in-night p50 is STILL, so (v0 > T) is exactly (motion > 0)
    lengths, stats, shared, kappa, option_b, nights, checks = _decoded_ring(overlap=420)
    assert lengths == [("tag", "length", "records"), ("0x72", "12", str(420 + 336 + 20))]
    # in a night: 546 STILL then 210 MOVING; p95 sits at index 718.
    assert stats == _stats(("0.6000", "0.6000", "2.0000"), ("3.0000",) * 3, 756, 20)
    assert shared == [("pairs_0x47_and_0x72",), ("420",)]
    # v0: thresholds p10-p70 are STILL, so (v0 > T) is exactly (motion > 0); p80/p90 are MOVING: nothing is above.
    assert kappa[0] == ("statistic", "quantile", "threshold", "kappa")
    assert kappa[1:10] == [("v0", f"p{p}", "0.6000" if p <= 70 else "2.0000", "1.000" if p <= 70 else "0.000")
                           for p in range(10, 100, 10)]
    assert all(row[3] == "0.000" for row in kappa[10:]) and len(kappa) == 1 + 54
    # The quantile-match table prints too, with the kappa at its own threshold.
    header = ("statistic", "oura_moving_share", "threshold", "kappa")
    assert option_b == [header, ("v0", "0.500", "0.6000", "1.000")] + [
        (f"v{k}", "0.500", "0.2000" if k < 3 else "0.0000", "0.000") for k in range(1, 6)]
    assert nights == _nights(420)
    assert checks == [
        ("check", "value", "result"),
        ("0x72 decode errors = 0", "0", "PASS"),
        ("0x72 accepted lengths = 1", "1", "PASS"),
        ("0x72 best statistic p50 in a night < outside", "v0", "PASS"),
        ("0x72 best kappa >= 0.4", "1.000", "PASS"),
        ("0x72 merged coverage >= 80% on >= 8/9 of nights", "2/2", "PASS"),
        ("0x60 decode errors", "1", "-"),
        ("0x60 ibi in 300-2000 ms >= 85%", "1.000", "PASS"),
        ("0x60 night median hr in 35-80", "2/2", "PASS"),
        ("0x60 hr > 100 share <= 15%", "0.000", "PASS"),
        ("0x60 ibi sum / window in 0.6-1.1", "1/2", "FAIL"),
        ("0x60 vs 0x5d median hr within 5 bpm on >= 80% of nights", "1/1", "PASS"),
    ]


def test_statement_6_prints_a_negative_kappa(pipeline_env):  # noqa: F811
    # 0x47 moves exactly where 0x72 is still: v0 at p10-p70 disagrees on every pair.
    kappa, checks = (t for i, t in enumerate(_decoded_ring(overlap=420, invert=True)) if i in (3, 6))
    assert kappa[1:10] == [("v0", f"p{p}", "0.6000" if p <= 70 else "2.0000", "-1.000" if p <= 70 else "0.000")
                           for p in range(10, 100, 10)]
    assert checks[4] == ("0x72 best kappa >= 0.4", "0.000", "FAIL")


def test_statement_6_under_200_shared_slots_reads_the_oura_moving_share(pipeline_env):  # noqa: F811
    extra = [(ms(2025, 12, 3, 17), 0x72, _acm(OUTSIDE) + b"\x00\x00"),   # a second accepted length
             (ms(2025, 12, 3, 17, 1), 0x72, _acm(OUTSIDE)[:11])]           # a decode error
    _oura_night()
    lengths, stats, shared, option_b, nights, checks = _decoded_ring(overlap=100, extra=extra)
    assert lengths == [("tag", "length", "records"), ("0x72", "11", "1"), ("0x72", "12", str(420 + 336 + 20)),
                       ("0x72", "14", "1")]
    assert stats == _stats(("0.6000", "0.6000", "2.0000"), ("3.0000",) * 3, 756, 21)
    assert shared == [("pairs_0x47_and_0x72",), ("100",)]
    # The in-night p75 of each statistic: index 566.25 of 546 STILL then 210 MOVING is MOVING.
    assert option_b == [("statistic", "oura_moving_share", "threshold", "kappa"), ("v0", "0.250", "2.0000", "-"),
                        ("v1", "0.250", "0.2000", "-"), ("v2", "0.250", "0.2000", "-"),
                        ("v3", "0.250", "0.0000", "-"), ("v4", "0.250", "0.0000", "-"),
                        ("v5", "0.250", "0.0000", "-")]
    assert nights == _nights(100)
    assert checks[1:6] == [
        ("0x72 decode errors = 0", "1", "FAIL"),
        ("0x72 accepted lengths = 1", "2", "FAIL"),
        ("0x72 best statistic p50 in a night < outside", "v0", "PASS"),   # the largest drop: no kappa
        ("0x72 best kappa >= 0.4", "-", "n/a"),
        ("0x72 merged coverage >= 80% on >= 8/9 of nights", "2/2", "PASS"),
    ]


def test_statement_6_without_oura_nights_or_records_prints_dashes(planted):
    lines = own_scores_count.run(planted / "oura_database.db")
    at = lines.index("statistic\toura_moving_share\tthreshold\tkappa")
    assert lines[at + 1] == "v0\t-\t-\t-"
    assert "0x72 merged coverage >= 80% on >= 8/9 of nights\t0/0\tFAIL" in lines
    assert "0x60 vs 0x5d median hr within 5 bpm on >= 80% of nights\t0/0\tn/a" in lines


def test_statement_6_cells_outside_the_allow_list_raise(planted, monkeypatch):
    monkeypatch.setattr(own_scores_count, "decoded_tables", lambda conn: [[("check",), ("2025-12-06 23:00",)]])
    with pytest.raises(ValueError) as caught:
        own_scores_count.run(planted / "oura_database.db")
    assert str(caught.value) == ""


@pytest.mark.parametrize("cell", ["deadbeef", "0a1b2c3d", "b1004601f0001e003e000200", "snh", "ring_abc",
                                  "2025-12-06", "0x47", "v6", "p95x", "1.2.3", "-1"])
def test_statement_6_allow_list_refuses_hex_serials_and_dates(cell):
    assert not own_scores_count._cell6_ok(cell)


def test_statement_6_allow_list_takes_its_labels_and_numbers():
    for cell in ("v0", "p10", "p90", "in a night", "0x72", "PASS", "n/a", "-", "12", "0.6941", "8/9",
                 "-0.500", "-0.000", *own_scores_count.CHECK_LABELS):
        assert own_scores_count._cell6_ok(cell), cell


def _m(ring, at, seconds=0):
    return (ring, at, None, layouts.Motion(seconds))


def _a(ring, at, v0=0.0):
    return (ring, at, None, layouts.SleepAcm((v0, 0.0, 0.0, 0.0, 0.0, 0.0)))


def test_pairs_ignore_the_30_s_grid_phase():
    # Jitter of +-100 ms around each slot edge, opposite for the two tags: a shared 30-s grid pairs none of them.
    motions = [_m(1, 30_000 * i + (-100 if i % 2 else 100), i % 2 * 5) for i in range(1, 301)]
    acms = [_a(1, 30_000 * i + (100 if i % 2 else -100), float(i % 2)) for i in range(1, 301)]
    grid = {(r, t // 30_000) for r, t, _, _ in motions} & {(r, t // 30_000) for r, t, _, _ in acms}
    assert len(grid) == 0
    pairs = own_scores_count._pairs(motions, acms)
    assert len(pairs) == 300 and all((values[0] > 0.5) == (motion > 0) for values, motion in pairs)


def test_pairs_take_the_nearest_unused_0x47_within_15_s_of_the_same_ring():
    pairs = own_scores_count._pairs([_m(1, 100_000, 1), _m(1, 110_000, 2), _m(2, 200_000, 3), _m(1, 300_000, 4)],
                                    [_a(1, 104_000), _a(1, 103_000),     # both nearest 100 000: one takes 110 000
                                     _a(1, 125_000),                    # 110 000 is used: no other within 15 s
                                     _a(1, 200_000),                    # ring 2's 0x47 does not pair
                                     _a(1, 315_000), _a(1, 285_001)])   # 285 001 (earlier) takes 300 000
    assert [motion for _, motion in pairs] == [1, 2, 4]
    assert len(own_scores_count._pairs([_m(1, 300_000, 4)], [_a(1, 315_000)])) == 1   # 15 s is in
    assert own_scores_count._pairs([_m(1, 300_000, 4)], [_a(1, 315_001)]) == []


def test_kappa_and_quantile():
    assert own_scores_count._kappa([(True, True), (False, False)] * 5) == 1.0
    assert own_scores_count._kappa([(True, False), (False, True)] * 5) == -1.0
    assert own_scores_count._kappa([(True, True)] * 4) is None
    assert own_scores_count._quantile([], 0.5) is None
    assert own_scores_count._quantile([4, 1, 3, 2], 0.5) == 2.5
    assert own_scores_count._quantile([1, 2, 3], 1.0) == 3


# --- Statement 7: the sleep-stage input check (the sleep-stage design, S0) ---

NIGHT7_MS = 340 * 60_000          # 5 h 40 min: a 5 h 10 min window after the first 30 min, 62 HR bins


def _stage_ring(nights: int, beats: bool = True, acm: bool = True, nap: bool = False, gap_min: int = 0,
                other_ring: bool = False) -> Path:
    """
    `nights` long nights from 04:00 UTC on consecutive days through the real pipeline, and the database path.
    Each night: a 0x60 record every 6 s (six beats at 60 + 4 sin(2 pi t / 90 min) bpm, +-10 ms alternating), except
    a gap of `gap_min` x k minutes on night k; 0x47 every 30 s in the first 40 min; 0x72 every 30 s after them, v1 =
    0.05 + (slot % 40) / 100 (no ties). `nap`: a 2-hour nap after night 0 with the same 0x60. `other_ring`: a second
    ring with no session but 0x60 at 120 bpm every 6 s and 0x72 with v1 = 5 every 30 s through the same nights.
    """
    import math

    origin = ms(2025, 12, 1)
    ring = Ring(origin, tz="America/New_York")
    starts = [ms(2025, 12, 3 + k, 4) for k in range(nights)]
    records = anchors_every(origin, ms(2025, 12, 3), ms(2025, 12, 3 + nights, 12), step_ms=HOUR)
    windows = [(s, s + NIGHT7_MS) for s in starts] + ([(starts[0] + 8 * HOUR, starts[0] + 10 * HOUR)] if nap else [])
    for k, (s, e) in enumerate(windows):
        records.append(bedtime(origin, e + 60_000, s, e))
        if beats:
            for i in range((e - s) // 6000):
                if 60 * 60_000 <= i * 6000 < (60 + gap_min * k) * 60_000:
                    continue
                hr = 60 + 4 * math.sin(2 * math.pi * i * 6000 / (90 * 60_000))
                base = round(60_000 / hr)
                body = layouts.encode_ibi_amplitude([(base + (10 if j % 2 else -10), 8) for j in range(6)])
                records.append(wrec(s + i * 6000 + 500 - origin, 0x60, body))
        for slot in range((e - s) // 30_000):
            if slot < 80:
                records.append(wrec(s + slot * 30_000 + 2000 - origin, 0x47, layouts.encode_motion(0)))
            elif acm:
                v1 = 0.05 + (slot % 40) / 100
                records.append(wrec(s + slot * 30_000 + 1000 - origin, 0x72,
                                    layouts.encode_sleep_acm([0.2, v1, 0.2, 0.0, 0.0, 0.0])))
    records.sort(key=lambda r: r.ring_ms)
    for n, at in enumerate(range(0, len(records), 8000)):   # wire.MAX_RECORDS per batch
        ring.upload(records[at:at + 8000], received_ms=ms(2025, 12, 3 + nights, 13) + n * 1000)
    ring.run()
    if other_ring:   # one active ring at a time: A ends, then B's records are dated back into A's nights
        from backend.src.ring import store
        from test_ring_pipeline import tx

        end = ms(2025, 12, 3 + nights, 12, 30)
        with tx() as c:
            store.end_ownership(c, ring.serial, end, ring.now, force=True)
        other = Ring(end, tz="America/New_York", serial="PIPE0002")
        records = anchors_every(origin, ms(2025, 12, 3), ms(2025, 12, 3 + nights, 12), step_ms=HOUR)
        for s, e in windows:
            fast, still = layouts.encode_ibi_amplitude([(490, 8), (510, 8)] * 3), [0.2, 5.0, 0.2, 0, 0, 0]
            records += [wrec(s + i * 6000 + 3500 - origin, 0x60, fast) for i in range((e - s) // 6000)]
            records += [wrec(s + slot * 30_000 + 1500 - origin, 0x72, layouts.encode_sleep_acm(still))
                        for slot in range((e - s) // 30_000)]
        records.sort(key=lambda r: r.ring_ms)
        for n, at in enumerate(range(0, len(records), 8000)):
            other.upload(records[at:at + 8000], received_ms=ms(2025, 12, 3 + nights, 14) + n * 1000)
        other.run()
    return Path(own_scores_count.paths.get_user_data_dir()) / "oura_database.db"


def _block7(lines: list) -> list:
    at = next(i for i, line in enumerate(lines) if line.startswith("statement7"))
    return lines[at:]


def _without7(lines: list) -> list:
    """Statements 1-6: every line before statement 7's block."""
    return lines[:next(i for i, line in enumerate(lines) if line.startswith("statement7"))]


EMPTY7 = ["statement7\tnights_in_scope\texcluded_short\texcluded_coverage", "metric\tp10\tp50\tp90",
          "kept_beat_share\t-\t-\t-", "epoch_coverage\t-\t-\t-", "v1_clamp_block\t-\t-\t-",
          "only_0x47_epochs\t-\t-\t-", "cycle_in_band\t0\t0\t-", "verdict\tFAIL\tnights,kept,coverage",
          "motion\tDROP", ""]


def _empty7(counts: str) -> list:
    return EMPTY7[:1] + [f"statement7\t{counts}"] + EMPTY7[1:]


def test_statement_7_exact_output(pipeline_env):  # noqa: F811
    # Ten nights with a gap of 3k minutes in night k's beats (kept share and coverage fall with k), and a nap after
    # night 0 that is counted nowhere. only_0x47_epochs: 20 of the window's 620 epochs (the 0x47-only first 40 min
    # less the 30 min before the window) over all 620 window epochs = 0.0323. v1 has no ties: clamp block 0.75.
    assert _block7(own_scores_count.run(_stage_ring(10, nap=True, gap_min=3))) == [
        "statement7\tnights_in_scope\texcluded_short\texcluded_coverage",
        "statement7\t10\t0\t0",
        "metric\tp10\tp50\tp90",
        "kept_beat_share\t0.9190\t0.9556\t0.9933",
        "epoch_coverage\t0.9345\t0.9694\t1.0000",
        "v1_clamp_block\t0.7500\t0.7500\t0.7500",
        "only_0x47_epochs\t0.0323\t0.0323\t0.0323",
        "cycle_in_band\t10\t10\t1.0000",
        "verdict\tPASS\tnone",
        "motion\tKEEP",
        "",
    ]


def test_statement_7_reads_the_start_after_the_last_dash_of_the_session_id(pipeline_env):  # noqa: F811
    # The store refuses a serial with "-", so the ring is renamed in the database after the run: the ids become
    # ring-SYN-12-34-<start_s>, whose third "-" field is the serial's. The block is the same as before the rename.
    db = _stage_ring(5)
    before = _block7(own_scores_count.run(db))
    conn = sqlite3.connect(db)
    conn.execute("UPDATE ring_device SET serial = 'SYN-12-34'")
    conn.execute("UPDATE sleep_session SET id = replace(id, 'ring-PIPE0001-', 'ring-SYN-12-34-')")
    conn.commit()
    conn.close()
    assert before[1] == "statement7\t5\t0\t0"
    assert _block7(own_scores_count.run(db)) == before


def test_statement_7_counts_a_nap_nowhere(pipeline_env):  # noqa: F811
    # The 2-hour nap would be excluded_short if it were counted.
    assert _block7(own_scores_count.run(_stage_ring(1, nap=True)))[1] == "statement7\t1\t0\t0"


def test_statement_7_without_0x72_drops_motion(pipeline_env):  # noqa: F811
    block = _block7(own_scores_count.run(_stage_ring(5, acm=False)))
    assert block[1] == "statement7\t5\t0\t0"
    assert re.fullmatch(r"kept_beat_share(\t[0-9]\.[0-9]{4}){3}", block[3]) and block[5] == "v1_clamp_block\t-\t-\t-"
    assert block[9] == "motion\tDROP"


def test_statement_7_under_5_nights_prints_no_quantile(pipeline_env):  # noqa: F811
    # cycle_in_band is a count of nights, not a quantile: it still prints.
    expected = _empty7("4\t0\t0")
    expected[expected.index("cycle_in_band\t0\t0\t-")] = "cycle_in_band\t4\t4\t1.0000"
    assert _block7(own_scores_count.run(_stage_ring(4))) == expected


def test_statement_7_cycle_in_band_never_moves_the_verdict(pipeline_env, monkeypatch):  # noqa: F811
    from backend.src.ring import stage_features

    db = _stage_ring(10)
    blocks = []
    for period in (90.0, 300.0, None):
        monkeypatch.setattr(stage_features, "cycle_peak_minutes", lambda bins, p=period: p)
        blocks.append(_block7(own_scores_count.run(db)))
    assert [b[7] for b in blocks] == ["cycle_in_band\t10\t10\t1.0000", "cycle_in_band\t0\t10\t0.0000",
                                      "cycle_in_band\t0\t10\t0.0000"]
    assert {b[8] for b in blocks} == {"verdict\tPASS\tnone"}
    assert [b[:7] + b[8:] for b in blocks[1:]] == [blocks[0][:7] + blocks[0][8:]] * 2


def _empty_db(tmp_path) -> Path:
    db = tmp_path / "oura_database.db"
    engine = create_engine(f"sqlite:///{db}")
    Base.metadata.create_all(engine)
    engine.dispose()
    return db


def test_statement_7_on_an_empty_database(tmp_path, monkeypatch):
    db = _empty_db(tmp_path)
    lines = own_scores_count.run(db)
    assert _block7(lines) == _empty7("0\t0\t0")
    monkeypatch.setattr(own_scores_count, "statement7_lines", lambda conn: [])
    assert own_scores_count.run(db) == _without7(lines) + [""]


def test_statement_7_without_0x60_leaves_statements_1_to_6(pipeline_env, monkeypatch):  # noqa: F811
    db = _stage_ring(3, beats=False)
    lines = own_scores_count.run(db)
    assert _block7(lines) == _empty7("0\t0\t3")   # no HR bin is defined: excluded_coverage
    monkeypatch.setattr(own_scores_count, "statement7_lines", lambda conn: [])
    assert own_scores_count.run(db) == _without7(lines) + [""]


@pytest.mark.parametrize("fault, error", [
    (lambda conn: (_ for _ in ()).throw(RuntimeError("2025-12-06 PLANTED")), "RuntimeError"),
    (lambda conn: [("statement7", "1"), ("kept_beat_share", "2025-12-06", "-", "-")], "ValueError"),
    (lambda conn: [("metric", "0.91904")], "ValueError"),   # a value with more than 4 decimals
])
def test_a_statement_7_fault_is_one_line_and_statements_1_to_6_still_print(planted, monkeypatch, capsys, fault,
                                                                           error):
    from backend.src import paths

    db = planted / "oura_database.db"
    good = own_scores_count.run(db)
    monkeypatch.setattr(own_scores_count, "statement7_lines", fault)
    assert own_scores_count.run(db) == _without7(good) + [f"statement7\terror\t{error}", ""]
    monkeypatch.setattr(paths, "READ_ONLY", paths.READ_ONLY)
    monkeypatch.setattr(paths, "get_user_data_dir", lambda: planted)
    assert own_scores_count.main() == 0
    out = capsys.readouterr().out
    assert out == "\n".join(_without7(good) + [f"statement7\terror\t{error}", ""]) + "\n"
    assert "PLANTED" not in out and "2025-12-06 " not in out   # the exception's text never prints


# --- S0 review ffa76b3e follow-up ---

def test_statement_7_uses_only_each_nights_own_ring(pipeline_env):  # noqa: F811
    # Ring B has no session but 0x60 at 120 bpm and 0x72 with v1 = 5 through ring A's nights: mixing B's beats into
    # A's nights would raise the kept share, mixing B's 0x72 would make every epoch's v1 5 (clamp block 1).
    block = _block7(own_scores_count.run(_stage_ring(5, other_ring=True)))
    assert block[1] == "statement7\t5\t0\t0"
    assert re.fullmatch(r"kept_beat_share\t1\.00[0-9]{2}\t1\.00[0-9]{2}\t1\.00[0-9]{2}", block[3])
    assert block[5] == "v1_clamp_block\t0.7500\t0.7500\t0.7500"


def test_statement_7_counts_a_night_without_time_in_bed_as_excluded_short(pipeline_env):  # noqa: F811
    db = _stage_ring(5)
    conn = sqlite3.connect(db)
    conn.execute("UPDATE sleep_session SET time_in_bed = NULL WHERE id = (SELECT MIN(id) FROM sleep_session)")
    conn.commit()
    conn.close()
    assert _block7(own_scores_count.run(db))[1] == "statement7\t4\t1\t0"


@pytest.mark.parametrize("share, shown, kept_fails", [(0.69996, "0.7000", False), (0.69994, "0.6999", True)])
def test_statement_7_verdict_reads_the_printed_p50(pipeline_env, monkeypatch, share, shown,  # noqa: F811
                                                   kept_fails):
    from backend.src.ring import stage_features

    db = _stage_ring(10)
    monkeypatch.setattr(stage_features, "kept_share", lambda *a: share)
    block = _block7(own_scores_count.run(db))
    assert block[3] == f"kept_beat_share\t{shown}\t{shown}\t{shown}"
    assert block[8] == ("verdict\tFAIL\tkept" if kept_fails else "verdict\tPASS\tnone")


def test_statement_1_labels_0x60_and_0x72_decoded(pipeline_env):  # noqa: F811
    lines = own_scores_count.run(_stage_ring(1))
    status = {line.split("\t")[0]: line.split("\t")[1] for line in lines[1:lines.index("")]}
    assert status["0x60"] == status["0x72"] == status["0x47"] == "decoded"


def test_statement_1_decoded_list_is_decode_records_tags():
    from backend.src.ring import layouts as ring_layouts

    sql = own_scores_count.statements(own_scores_count.SQL_PATH.read_text())[0]
    listed = re.search(r"WHEN r\.tag IN \(([^)]*)\) THEN 'decoded'", sql).group(1)
    assert {int(t, 16) for t in listed.split(", ")} | {0x61} == set(ring_layouts.DECODED_TAGS)


@pytest.mark.parametrize("block, shown, motion", [(0.80004, "0.8000", "KEEP"), (0.80006, "0.8001", "DROP")])
def test_statement_7_motion_reads_the_printed_p50(pipeline_env, monkeypatch, block, shown, motion):  # noqa: F811
    from backend.src.ring import stage_features

    db = _stage_ring(5)
    monkeypatch.setattr(stage_features, "clamp_block", lambda *a: block)
    lines = _block7(own_scores_count.run(db))
    assert lines[5] == f"v1_clamp_block\t{shown}\t{shown}\t{shown}" and lines[9] == f"motion\t{motion}"
