"""
WP-OS0: runs own_scores_count.sql on the owner's database, read-only, and prints its four tables
(the fourth: 0x47 intervals counted by their distance from 30 s).

    backend/venv/bin/python -m backend.src.devtools.own_scores_count

The database is opened with mode=ro&immutable=1 (as measure_today does): nothing is created or locked, and
rows still in a -wal file are not seen. If the file or its -wal changes during the run, it prints only
DatabaseChanged: run it again. Every printed cell is checked against its column's allow-list first.
On any error only the exception's class name is printed, and the exit code is 1.
"""

from __future__ import annotations

import re
import sqlite3
import sys
from pathlib import Path

from backend.src import paths
from backend.src.devtools.score_agreement import guarded

SQL_PATH = Path(__file__).with_name("own_scores_count.sql")
_COUNT = re.compile(r"[0-9]+")
_ALLOWED = {
    "tag": re.compile(r"0x[0-9a-f]{2}"),
    "status": re.compile(r"decoded|decoded \(0x24 only\)|stored only"),
    "upload_day": re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}"),
    "interval_s": re.compile(r"<=0|>600|other|0|[1-9]0|[1-5][0-9]0|600"),
    "jitter_ms": re.compile(r"0|1-10|11-100|101-300|301-1000|1001-5000"),
    "records": _COUNT, "pairs": _COUNT, "ring_nights": _COUNT, "null_tst_nights": _COUNT,
}


def statements(sql: str) -> list[str]:
    """The file's statements, comment lines dropped (no statement holds a ';' or '--' in a string)."""
    body = "\n".join(line for line in sql.splitlines() if not line.lstrip().startswith("--"))
    return [s.strip() for s in body.split(";") if s.strip()]


def connect(db_path: Path) -> sqlite3.Connection:
    return sqlite3.connect(db_path.resolve().as_uri() + "?mode=ro&immutable=1", uri=True)


def run(db_path: Path) -> list[str]:
    conn = connect(db_path)
    try:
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
