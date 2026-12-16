"""
Database access for ring writes (design D2, amendment 1 D2-1).

Ring code writes through a standard-library sqlite3 connection from `connect()`. Every write
transaction starts with `BEGIN IMMEDIATE` and ends with `COMMIT` or `ROLLBACK`; `BEGIN IMMEDIATE`
takes the write reservation first, so the 30 s busy timeout applies to it.

Every value written to or compared with a DateTime column through this connection is produced by
`sql_datetime`. SQLAlchemy stores a DateTime as the text `YYYY-MM-DD HH:MM:SS.ffffff`; any other text
for the same instant (a bound datetime object, or a string without the fraction) is a different
primary key value in SQLite, so two writers would store the same reading twice.
"""
import sqlite3
from datetime import datetime

from sqlalchemy.exc import DBAPIError

BUSY_TIMEOUT_S = 30
DATETIME_FORMAT = "%Y-%m-%d %H:%M:%S.%f"
_SQLITE_BUSY, _SQLITE_LOCKED = 5, 6  # primary result codes; extended codes keep them in the low byte


def connect() -> sqlite3.Connection:
    """
    A connection to the application's database file: timeout=30, autocommit (isolation_level=None).
    Like any sqlite3 connection it may be used only in the thread that opened it, so a worker thread
    (asyncio.to_thread) opens its own.
    """
    from .. import database  # late import: the data dir is resolved when the database module loads

    if database.READ_ONLY_URI is not None:
        return sqlite3.connect(database.READ_ONLY_URI, uri=True, isolation_level=None)
    return sqlite3.connect(database.DB_PATH, timeout=BUSY_TIMEOUT_S, isolation_level=None)


def sql_datetime(dt: datetime) -> str:
    """The stored text of a naive local datetime, exactly as SQLAlchemy writes it."""
    if not isinstance(dt, datetime):
        raise TypeError("sql_datetime takes a datetime")
    if dt.tzinfo is not None:
        raise ValueError("DateTime columns hold naive local time; convert before formatting")
    if dt.year < 1000:
        # strftime does not pad the year to four digits there, but SQLAlchemy does.
        raise ValueError("years before 1000 have no single text form")
    return dt.strftime(DATETIME_FORMAT)


def is_lock_error(exc: BaseException) -> bool:
    """
    True for sqlite3's "database is locked" / busy errors (SQLITE_BUSY, SQLITE_LOCKED), also when
    SQLAlchemy has wrapped one (its `.orig`). The result code decides when the error carries one, so a
    real failure whose text happens to say "busy" (e.g. "no such column: busy") is not a lock error;
    the text is consulted only when there is no code.
    """
    if isinstance(exc, DBAPIError):
        exc = exc.orig
    if not isinstance(exc, sqlite3.OperationalError):
        return False
    code = getattr(exc, "sqlite_errorcode", None)
    if isinstance(code, int):
        return (code & 0xFF) in (_SQLITE_BUSY, _SQLITE_LOCKED)
    message = str(exc).lower()
    return "locked" in message or "busy" in message
