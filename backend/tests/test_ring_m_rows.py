"""
docs/dev/ring-m-rows.sql, run as the owner runs it (the sqlite3 shell, read-only) against the test database with
invented rows: every section prints, Q25 counts the tail fetches' tags and Q10c lists the 0x42 records that match
no clock_set with the nearest one, and no record body is printed.
"""
import json
import shutil
import subprocess
from pathlib import Path

import pytest

from backend.src.ring import db

SQL = Path(__file__).resolve().parents[2] / "docs" / "dev" / "ring-m-rows.sql"
U_A, U_B = 1_800_000_000, 1_800_010_000  # A's and B's clock_set.unix_s
SECRET = bytes.fromhex("deadbeef")


def _batch(conn, session, seq, start, recs, records=(), final=False, unix_s=None):
    header = json.dumps({"clock_set": {"unix_s": unix_s, "at_ms": 0}} if unix_s else {})
    end = records[-1][1] if records else start
    pk = conn.execute(
        "INSERT INTO ring_upload_batch (batch_id, device_id, ring_id, session_id, session_seq, final, captured_at_ms,"
        " received_at_ms, record_count, new_count, max_ring_ms, body_sha256, cursor_start_ms, cursor_end_ms, header)"
        " VALUES (?, 'd', 1, ?, ?, ?, 0, 0, ?, ?, ?, ?, ?, ?, ?)",
        (f"{session}-{seq}", session, seq, int(final), recs, len(records), end if records else None, "0" * 64, start,
         end, header)).lastrowid
    for i, (tag, ring_ms, body) in enumerate(records):
        conn.execute("INSERT INTO ring_record (ring_id, tag, ring_ms, body, ctl, flags, batch_pk, seq)"
                     " VALUES (1, ?, ?, ?, 0, 0, ?, ?)", (tag, ring_ms, body, pk, i))


def _sections(out: str) -> dict:
    sections, rows = {}, None
    for line in out.splitlines():
        if line.startswith("== "):
            rows = sections.setdefault(line.split()[1], [])
        elif rows is not None:
            rows.append(line)
    return sections


@pytest.mark.skipif(shutil.which("sqlite3") is None, reason="needs the sqlite3 shell")
def test_the_m_rows_file_prints_every_section_and_the_tail_and_clock_queries(ring_env):
    from backend.src import database

    a, b = "00000000-0000-4000-8000-00000000aaaa", "00000000-0000-4000-8000-00000000bbbb"
    le = lambda s: s.to_bytes(4, "little")
    conn = db.connect()
    try:
        conn.execute("BEGIN IMMEDIATE")
        _batch(conn, a, 0, 1000, 5, [(0x46, 1001 + i, b"\x01") for i in range(3)], unix_s=U_A)  # first fetch
        _batch(conn, a, 1, 2000, 7, [(0x48, 2001 + i, b"\x01") for i in range(4)]
               + [(0x42, 2005, le(U_A) + bytes(5)), (0x6a, 2006, b"\x01"), (0x6a, 2007, b"\x02")], unix_s=U_A)
        _batch(conn, a, 2, 3000, 20, [(0x60, 3001, b"\x01"), (0x60, 3002, b"\x01"),  # 17 or more
                                      (0x42, 3003, le(U_A + 5000) + bytes(5))], unix_s=U_A)  # a tie: A
        _batch(conn, a, 3, 4000, 10, [(0x61, 4001, b"\x01")], unix_s=U_A)  # one fetch in two parts: 20
        _batch(conn, a, 4, 4000, 10, [(0x61, 4002, b"\x01")], unix_s=U_A)
        _batch(conn, a, 5, 5000, 16, [(0x48, 5001, b"\x01"), (0x43, 5002, SECRET)], unix_s=U_A)  # 16: a tail
        _batch(conn, a, 6, 1000, 0, final=True, unix_s=U_A)
        _batch(conn, b, 0, 6000, 3, [(0x42, 6001, le(U_A + 7) + bytes(5))], unix_s=U_B)  # first fetch
        _batch(conn, b, 1, 7000, 3, [(0x5d, 7001, b"\x01"), (0x5d, 7002, b"\x02"),
                                     (0x42, 7003, le(U_B - 3) + bytes(5))], unix_s=U_B)
        _batch(conn, b, 2, 7500, 1, [(0x42, 7501, b"\x01\x02")], unix_s=U_B)  # a short 0x42 body
        _batch(conn, b, 3, 6000, 0, final=True, unix_s=U_B)
        conn.execute("COMMIT")
    finally:
        conn.close()

    sql = SQL.read_text()
    run = subprocess.run(["sqlite3", "-readonly", "-header", database.DB_PATH], input=sql, capture_output=True,
                         text=True, timeout=60)
    assert (run.returncode, run.stderr) == (0, "")
    printed = [line.split()[1] for line in run.stdout.splitlines() if line.startswith("== ")]
    assert printed == [line.split()[2] for line in sql.splitlines() if line.startswith(".print '== ")]
    sections = _sections(run.stdout)
    assert sections["Q25"] == ["sess|tag|n", "aaaa|42|1", "aaaa|43|1", "aaaa|48|5", "aaaa|6a|2",
                               "bbbb|42|2", "bbbb|5d|2"]
    assert sections["Q10c"] == ["batch|ring_ms|unix_s|nearest_clock_set_s|diff_s|near_sess",
                                f"3|3003|{U_A + 5000}|{U_A}|5000|aaaa", f"8|6001|{U_A + 7}|{U_A}|7|aaaa",
                                f"9|7003|{U_B - 3}|{U_B}|-3|bbbb", "10|7501||||"]
    assert SECRET.hex() not in run.stdout.lower()
