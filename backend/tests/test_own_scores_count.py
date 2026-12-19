"""
WP-OS0 (backend/src/devtools/own_scores_count.py and .sql): on a planted database it prints counts, tags,
upload days, interval and jitter bins and in/out-of-night counts only,
with hand-counted values, and leaves the database file unchanged.
"""

import hashlib
import os
import re
import sqlite3
import subprocess
import sys
from pathlib import Path

import pytest
from sqlalchemy import create_engine
from test_ring_pipeline import Ring, anchors_every, bedtime, ms, wrec
from test_ring_pipeline import env as pipeline_env  # noqa: F401 (a fixture)

from backend.src.devtools import own_scores_count
from backend.src.models import Base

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
    sessions = [("r1", "ring-motion-1", "long_sleep", 25_000), ("r2", "ring-motion-1", "long_sleep", None),
                ("r3", "ring-motion-1", "long_sleep", 24_000), ("r4", "ring-motion-1", "short_sleep", None),
                ("o1", None, "long_sleep", None)]
    conn.executemany("INSERT INTO sleep_session (id, day, sleep_algorithm_version, type, total_sleep_duration) "
                     "VALUES (?, '2025-12-06', ?, ?, ?)", sessions)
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
    presence, cadence, nights, jitter, places = _tables(done.stdout)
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
    assert nights == [("ring_nights", "null_tst_nights"), ("3", "1")]
    # 199 exact pairs in part 1; 99 + 79 pairs that alternate 30 s +-600 ms in the jittered parts.
    assert jitter == [("tag", "jitter_ms", "pairs"), ("0x47", "0", "199"), ("0x47", "1-10", "0"),
                      ("0x47", "11-100", "0"), ("0x47", "101-300", "0"), ("0x47", "301-1000", "178"),
                      ("0x47", "1001-5000", "0")]


def test_output_holds_only_counts_bins_tags_and_days(planted):
    out = _run(planted).stdout
    assert "SNH" not in out and "PLANTED" not in out
    cell = re.compile(r"0x[0-9a-f]{2}|decoded|decoded \(0x24 only\)|stored only|[0-9]{4}-[0-9]{2}-[0-9]{2}|[0-9]+"
                      r"|<=0|>600|other|tag|status|upload_day|records|interval_s|pairs|ring_nights|null_tst_nights"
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
    assert lines[at:] == [
        "tag\tplace\trecords\tnights_with\tring_nights",
        "0x60\tin a night\t5\t2\t3",
        "0x60\toutside\t3\t2\t3",
        "0x60\tundated\t1\t2\t3",
        "0x72\tin a night\t2\t1\t3",
        "0x72\toutside\t2\t1\t3",
        "0x72\tundated\t0\t1\t3",
        "",
    ]
    out = "\n".join(lines[at:])
    assert "SNH" not in out and "PLANTED" not in out and "2025" not in out
