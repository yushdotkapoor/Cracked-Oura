"""
Read-only SQL for the advisor's `run_sql` escape hatch.

The connection is opened with `mode=ro` *and* a SQLite authorizer that denies everything except
plain reads: `mode=ro` alone is not enough, because ATTACH can re-open the same file read-write
(and VACUUM INTO / ATTACH can create files anywhere). On top of that only one SELECT/WITH
statement is accepted, results are capped at MAX_ROWS rows and queries are interrupted after
QUERY_TIMEOUT_S seconds.

The raw ring store (the seven ring_* tables of the upload path) is never readable here, not even its
row counts; the decoded readings (heart_rate, temperature, ring_battery, sleep_session, ring_activity_5min) are.
"""
from __future__ import annotations

import os
import re
import sqlite3
import time
from pathlib import Path
from typing import Any, Dict, List, Optional

MAX_ROWS = 200
QUERY_TIMEOUT_S = 5.0
MAX_QUERY_CHARS = 4000
MAX_CELL_CHARS = 200

# Statements the advisor's connection may run.
_ALLOWED_ACTIONS = {
    sqlite3.SQLITE_SELECT,
    sqlite3.SQLITE_READ,
    sqlite3.SQLITE_FUNCTION,
    getattr(sqlite3, "SQLITE_RECURSIVE", 33),
    sqlite3.SQLITE_TRANSACTION,
    getattr(sqlite3, "SQLITE_SAVEPOINT", 32),
}
# Schema introspection pragmas (used for the column hints below).
_INTROSPECTION_PRAGMAS = {
    "table_info",
    "table_xinfo",
    "table_list",
    "index_list",
    "index_info",
    "index_xinfo",
    "foreign_key_list",
    "database_list",
}
# Settings that may be read (`PRAGMA name`) but never assigned (`PRAGMA name = x`).
_READABLE_PRAGMAS = {"read_uncommitted", "encoding", "user_version", "schema_version"}

# The raw ring store (design D1). Reads of these are denied. SQLite reports a query that reads no
# column of a table (`SELECT count(*) FROM t`) as one SQLITE_READ of `t` with an empty column name, and
# then passes the table name as the query spelled it, so the match is case-insensitive.
RING_RAW_TABLES = frozenset({
    "ring_device", "ring_upload_batch", "ring_record", "ring_phone_anchor", "ring_timezone",
    "ring_decode_state", "ring_decode_error",
})
# Tables that would give the ring tables' row counts or contents another way: dbstat (pages and cells
# of every table); sqlite_sequence (the highest id of each AUTOINCREMENT table, and only ring tables
# use AUTOINCREMENT); sqlite_stat1/3/4 (row estimates, should ANALYZE ever run); sqlite_dbpage (raw
# pages, where a build has it).
_DENIED_READ_TABLES = RING_RAW_TABLES | {
    "dbstat", "sqlite_sequence", "sqlite_stat1", "sqlite_stat3", "sqlite_stat4", "sqlite_dbpage",
}

# Tables worth showing the model when it guesses a wrong name (the rest are internal).
HINT_TABLES = (
    "sleep", "readiness", "activity", "sleep_session", "tag", "workout", "resilience",
    "cardiovascular_age", "meditation",
)

_LEADING_COMMENTS = re.compile(r"^(?:\s+|--[^\n]*(?:\n|$)|/\*.*?\*/)*", re.S)


class SqlError(ValueError):
    """A query the advisor may not run, or one SQLite rejected."""


def read_only_authorizer(action, arg1, arg2, db_name, trigger_name):
    if action == sqlite3.SQLITE_READ and (arg1 or "").lower() in _DENIED_READ_TABLES:
        return sqlite3.SQLITE_DENY
    if action in _ALLOWED_ACTIONS:
        return sqlite3.SQLITE_OK
    if action == sqlite3.SQLITE_PRAGMA:
        pragma = (arg1 or "").lower()
        if pragma in _INTROSPECTION_PRAGMAS:
            return sqlite3.SQLITE_OK
        if pragma in _READABLE_PRAGMAS and arg2 is None:
            return sqlite3.SQLITE_OK
    return sqlite3.SQLITE_DENY


def connect_read_only(db_path: str) -> sqlite3.Connection:
    """Opens the health database so that no statement can change any file."""
    if not os.path.exists(db_path):
        raise SqlError("No health data found yet. Sync or import your Oura data first.")
    uri = Path(db_path).resolve().as_uri() + "?mode=ro"
    conn = sqlite3.connect(uri, uri=True, check_same_thread=False)
    conn.set_authorizer(read_only_authorizer)
    return conn


def _default_db_path() -> str:
    from backend.src.database import DB_PATH  # late import: the data dir is resolved at import time

    return DB_PATH


def check_select(query: Any) -> str:
    """The query without trailing semicolons, if it is a single SELECT/WITH statement."""
    if not isinstance(query, str) or not query.strip():
        raise SqlError("The query is empty.")
    if len(query) > MAX_QUERY_CHARS:
        raise SqlError(f"The query is too long (max {MAX_QUERY_CHARS} characters).")
    body = query.strip().rstrip(";").strip()
    head = _LEADING_COMMENTS.sub("", body, count=1)
    keyword = re.match(r"[A-Za-z]+", head)
    if not keyword or keyword.group(0).upper() not in ("SELECT", "WITH"):
        raise SqlError("Only read-only SELECT queries are allowed.")
    return body


def _cell(value: Any) -> Any:
    if isinstance(value, bytes):
        return "<binary>"
    if isinstance(value, str) and len(value) > MAX_CELL_CHARS:
        return value[:MAX_CELL_CHARS] + "…"
    if isinstance(value, float):
        return round(value, 4)
    return value


def table_columns(conn: sqlite3.Connection, tables) -> Dict[str, List[str]]:
    out: Dict[str, List[str]] = {}
    for table in tables:
        try:
            rows = conn.execute(f"PRAGMA table_info({table})").fetchall()
        except sqlite3.Error:
            continue
        if rows:
            out[table] = [r[1] for r in rows]
    return out


def _schema_hint(conn: sqlite3.Connection, query: str) -> Dict[str, Any]:
    mentioned = [t for t in HINT_TABLES if re.search(rf"\b{t}\b", query, re.I)]
    if mentioned:
        return {"columns": table_columns(conn, mentioned)}
    return {"tables": list(HINT_TABLES)}


def run_select(
    query: str,
    db_path: Optional[str] = None,
    max_rows: int = MAX_ROWS,
    timeout_s: float = QUERY_TIMEOUT_S,
) -> Dict[str, Any]:
    """
    Runs one read-only query. Returns {"columns", "rows", "row_count", "truncated"}.
    Raises SqlError (with a schema hint in `.hint` when a name was wrong).
    """
    sql = check_select(query)
    conn = connect_read_only(db_path or _default_db_path())
    deadline = time.monotonic() + timeout_s
    conn.set_progress_handler(lambda: 1 if time.monotonic() > deadline else 0, 10_000)
    try:
        try:
            cur = conn.execute(sql)
            rows = cur.fetchmany(max_rows + 1)
        except sqlite3.Error as e:
            message = str(e)
            if message == "interrupted":
                message = f"The query took longer than {timeout_s:g} s and was stopped."
            elif "not authorized" in message:
                message = "Only read-only SELECT queries are allowed."
            err = SqlError(message)
            if "no such" in message:
                err.hint = _schema_hint(conn, sql)  # type: ignore[attr-defined]
            raise err from None
        columns = [d[0] for d in (cur.description or [])]
        truncated = len(rows) > max_rows
        rows = rows[:max_rows]
        return {
            "columns": columns,
            "rows": [[_cell(v) for v in row] for row in rows],
            "row_count": len(rows),
            "truncated": truncated,
        }
    finally:
        conn.close()
