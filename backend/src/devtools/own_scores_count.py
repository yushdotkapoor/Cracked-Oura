"""
WP-OS0: runs own_scores_count.sql on the owner's database, read-only, and prints its five tables
(the fourth: 0x47 intervals counted by their distance from 30 s; the fifth: 0x60 and 0x72 records counted
inside and outside ring nights).

    backend/venv/bin/python -m backend.src.devtools.own_scores_count

The database is opened with mode=ro&immutable=1 (as measure_today does): nothing is created or locked, and
rows still in a -wal file are not seen. If the file or its -wal changes during the run, it prints only
DatabaseChanged: run it again. Every printed cell is checked against its column's allow-list first.
On any error only the exception's class name is printed, and the exit code is 1.

Table 5 takes its windows from the stored ring sleep sessions (sleep_session, ring-motion-1: bedtime_start
<= t < bedtime_end, local time). Its places: "in a night" is inside any such session, naps included; "outside"
is dated and inside none, which also takes in records from before the cutover, after the ring's end and from
nights not yet derived, so in/outside is not the share written during sleep: nights_with out of ring_nights is
the number to decide on. "undated" is a record the server cannot date, so nothing is known about its night.
nights_with and ring_nights count long_sleep sessions only, as statement 3 does. A record has no wall time of
its own, so it is dated as the decode pipeline dates it, from the ring's clock anchors. The pipeline reads record
bodies into memory to find them; no body is decoded or printed, only clock anchors are decoded.
"""

from __future__ import annotations

import re
import sqlite3
import sys
from pathlib import Path

from backend.src import paths
from backend.src.devtools.score_agreement import guarded
from backend.src.ring import db, pipeline

SQL_PATH = Path(__file__).with_name("own_scores_count.sql")
_COUNT = re.compile(r"[0-9]+")
_ALLOWED = {
    "tag": re.compile(r"0x[0-9a-f]{2}"),
    "status": re.compile(r"decoded|decoded \(0x24 only\)|stored only"),
    "upload_day": re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}"),
    "interval_s": re.compile(r"<=0|>600|other|0|[1-9]0|[1-5][0-9]0|600"),
    "jitter_ms": re.compile(r"0|1-10|11-100|101-300|301-1000|1001-5000"),
    "place": re.compile(r"in a night|outside|undated"),
    "nights_with": _COUNT,
    "records": _COUNT, "pairs": _COUNT, "ring_nights": _COUNT, "null_tst_nights": _COUNT,
}


def statements(sql: str) -> list[str]:
    """The file's statements, comment lines dropped (no statement holds a ';' or '--' in a string)."""
    body = "\n".join(line for line in sql.splitlines() if not line.lstrip().startswith("--"))
    return [s.strip() for s in body.split(";") if s.strip()]


def connect(db_path: Path) -> sqlite3.Connection:
    return sqlite3.connect(db_path.resolve().as_uri() + "?mode=ro&immutable=1", uri=True)


def record_times(conn: sqlite3.Connection) -> dict[int, str]:
    """ring_record.id -> local time as stored in sleep_session, for the 0x60 and 0x72 records that can be dated."""
    times = {}
    for (ring_id,) in conn.execute("SELECT DISTINCT ring_id FROM ring_record WHERE tag IN (96, 114)").fetchall():
        # The pipeline's own dating, so a record and a session bound are placed by the same clock and zones.
        decode = pipeline._Run(conn, ring_id, lambda: 0)
        if not decode._read_start():
            continue
        for record_id, tag, ring_ms, batch_pk in conn.execute(
                "SELECT id, tag, ring_ms, batch_pk FROM ring_record WHERE ring_id = ? AND tag IN (96, 114) "
                "ORDER BY batch_pk", (ring_id,)).fetchall():
            dated = decode.date(decode.t_new, pipeline._Rec(record_id, tag, ring_ms, b"", batch_pk))
            if dated is not None:
                times[record_id] = db.sql_datetime(decode.local(dated.unix_ms))
    return times


def run(db_path: Path) -> list[str]:
    conn = connect(db_path)
    try:
        conn.create_function("ring_local", 1, record_times(conn).get)
        lines = []
        for sql in statements(SQL_PATH.read_text()):
            cur = conn.execute(sql)
            columns = [c[0] for c in cur.description]
            lines.append("\t".join(columns))
            for row in cur:
                for column, cell in zip(columns, row):
                    if not _ALLOWED[column].fullmatch(str(cell)):
                        raise ValueError  # no cell text in the message
                lines.append("\t".join(str(cell) for cell in row))
            lines.append("")
        return lines
    finally:
        conn.close()


def main() -> int:
    try:
        paths.READ_ONLY = True  # get_user_data_dir creates and chmods nothing
        db_path = paths.get_user_data_dir() / "oura_database.db"
        if not db_path.is_file():
            raise FileNotFoundError
        print("\n".join(guarded(db_path, lambda: run(db_path))))
        return 0
    except BaseException as exc:
        print(type(exc).__name__)
        return 1


if __name__ == "__main__":
    sys.exit(main())
