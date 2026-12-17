import logging
import os
import sqlite3
from pathlib import Path

from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker

from . import paths
from .models import Base
from .paths import get_user_data_dir

logger = logging.getLogger("Database")

# --- Configuration ---

BASE_DIR = get_user_data_dir()
DB_PATH = os.path.join(BASE_DIR, "oura_database.db")
DATABASE_URL = f"sqlite:///{DB_PATH}"
# Only in a read-only tool (paths.READ_ONLY). immutable=1: SQLite takes no lock, so it can never hold up the
# service's writes, and leaves -wal and -shm alone (rows still in a -wal file are not seen).
READ_ONLY_URI = Path(os.path.abspath(DB_PATH)).as_uri() + "?mode=ro&immutable=1" if paths.READ_ONLY else None


def _prepare_db_file(path: str) -> None:
    """
    Makes sure the data dir is writable and the database file is private (0600).
    SQLite creates its journal/WAL files with the database file's permissions.
    """
    try:
        if not os.path.exists(path):
            fd = os.open(path, os.O_WRONLY | os.O_CREAT, 0o600)
            os.close(fd)
        os.chmod(path, 0o600)
    except OSError as e:
        logger.critical(
            "Cannot create the database at %s: %s. Check that the data directory is writable "
            "(set CRACKED_OURA_DATA_DIR to use a different location).",
            path,
            e,
        )
        raise RuntimeError(f"Database location is not writable: {path}") from e


if READ_ONLY_URI is None:
    _prepare_db_file(DB_PATH)

# --- SQLAlchemy Setup ---

# echo=False disables raw SQL logging to keep console output clean.
# timeout=30: the ring upload and decoder are a second writer, and in rollback-journal mode a writer
# waiting to commit blocks every new reader. pysqlite's default of 5 s would turn a slow dashboard read
# plus a ring write into "database is locked"; ring.db waits the same 30 s.
ENGINE_TIMEOUT_S = 30
if READ_ONLY_URI is None:
    engine = create_engine(DATABASE_URL, echo=False, connect_args={"timeout": ENGINE_TIMEOUT_S})
else:
    engine = create_engine(DATABASE_URL, creator=lambda: sqlite3.connect(READ_ONLY_URI, uri=True,
                                                                         check_same_thread=False))

# Session factory for creating new database sessions
SessionLocal = sessionmaker(autocommit=False, autoflush=False, bind=engine)

# --- Utilities ---


def init_db():
    """
    Initializes the database schema.
    Creates all tables defined in `models.py` if they do not already exist, then brings an
    existing database up to date (missing columns and indexes, see migrations.py). Raises when a
    column the server cannot run without is still missing, so the server does not start.
    """
    from .migrations import require_columns, run_migrations

    try:
        Base.metadata.create_all(bind=engine)
        run_migrations(engine)
        require_columns(engine)
        logger.info(f"Database initialized at {DB_PATH}")
    except Exception as e:
        logger.error(f"Failed to initialize database: {e}")
        raise


def get_db():
    """
    FastAPI Dependency for database sessions.
    Ensures that a session is created for each request and closed afterwards.

    Yields:
        Session: The SQLAlchemy database session.
    """
    db = SessionLocal()
    try:
        yield db
    finally:
        db.close()
