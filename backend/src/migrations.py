"""
Schema migrations for the SQLite database, run by `database.init_db()` on every start.

SQLAlchemy's `create_all` only creates tables that don't exist yet, so a database made by an
older version keeps its old tables. This module brings such a database up to date without
touching the data:

- creates missing tables (`create_all`),
- adds columns that the models have and the table lacks (`ALTER TABLE ... ADD COLUMN`). A column
  that is NOT NULL and has a literal server default is added as `NOT NULL DEFAULT <literal>`, as
  `create_all` would have made it; every other column is added nullable and without a default
  (SQLite can't add a NOT NULL column without a default),
- creates missing indexes (the models' indexes plus EXTRA_INDEXES),
- rebuilds `ring_decode_state` when an early WP1a branch build left four of its columns nullable
  (`_repair_ring_decode_state`; on any other database it only reads the table's columns),
- runs numbered data steps (STEPS) the database hasn't had yet and records the version in
  `schema_meta`.

Everything is additive and idempotent. A step that fails (e.g. a unique index over duplicate
rows) is logged and skipped: the app must still start on the user's existing database.
"""
from __future__ import annotations

import logging
from datetime import datetime
from typing import Callable, Dict, List, Optional, Tuple

from sqlalchemy import Column, DefaultClause, inspect, text
from sqlalchemy.engine import Connection, Engine

from .models import Base

logger = logging.getLogger("Migrations")

# Bump when adding a STEPS entry. Version 1: tables, columns and indexes match the models.
SCHEMA_VERSION = 1

# Indexes the data API relies on that are not declared in models.py: (name, table, columns).
EXTRA_INDEXES: Tuple[Tuple[str, str, Tuple[str, ...]], ...] = (
    ("ix_tag_start_time", "tag", ("start_time",)),
)

# One-off data migrations: version -> function(connection). They run once, in order, for a
# database whose schema_meta version is lower. Keep them idempotent all the same.
STEPS: Dict[int, Callable[[Connection], None]] = {}

META_TABLE = "schema_meta"


def _engine() -> Engine:
    from .database import engine  # late import: the data dir is resolved at import time

    return engine


def _quote(engine: Engine, name: str) -> str:
    return engine.dialect.identifier_preparer.quote(name)


def get_schema_version(engine: Optional[Engine] = None) -> Optional[int]:
    """The version recorded in schema_meta, or None if it was never recorded."""
    engine = engine or _engine()
    with engine.connect() as conn:
        if not inspect(conn).has_table(META_TABLE):
            return None
        row = conn.execute(text(f"SELECT value FROM {META_TABLE} WHERE key = 'version'")).fetchone()
    try:
        return int(row[0]) if row else None
    except (TypeError, ValueError):
        return None


def _set_meta(engine: Engine, key: str, value: str) -> None:
    with engine.begin() as conn:
        conn.execute(
            text(f"INSERT INTO {META_TABLE} (key, value) VALUES (:k, :v) "
                 "ON CONFLICT(key) DO UPDATE SET value = excluded.value"),
            {"k": key, "v": value},
        )


def _existing_columns(conn: Connection, table: str) -> set:
    return {row[1] for row in conn.execute(text(f"PRAGMA table_info({table})"))}


def _literal_default(col: Column) -> Optional[str]:
    """
    The SQL string literal of the column's server default, or None when the column must be added the
    old way (nullable, no default).

    Only a NOT NULL column whose server default is a plain string (`server_default="0"`) qualifies.
    SQLAlchemy writes such a default into CREATE TABLE as a quoted string literal (DEFAULT '0'), so the
    upgraded table ends up declared like a freshly created one. An SQL expression (`text("...")`,
    `func.now()`), a computed or identity column and a Python-side `default=` are left alone: SQLite
    refuses a non-constant default in ADD COLUMN, and a Python default never reaches the schema.
    """
    if col.nullable:
        return None
    default = col.server_default
    if type(default) is not DefaultClause or type(default.arg) is not str:
        return None
    value = default.arg
    if "\x00" in value:
        return None  # cannot be written inside an SQL string literal
    return "'" + value.replace("'", "''") + "'"


def _add_missing_columns(engine: Engine, result: dict) -> None:
    with engine.connect() as conn:
        tables = set(inspect(conn).get_table_names())
        missing: List[tuple] = []
        for table in Base.metadata.sorted_tables:
            if table.name not in tables:
                continue
            have = _existing_columns(conn, _quote(engine, table.name))
            missing += [(table, col) for col in table.columns if col.name not in have]

    for table, col in missing:
        name = f"{table.name}.{col.name}"
        if col.primary_key:
            # SQLite can't add a primary key column; the table would have to be rebuilt.
            logger.warning("Cannot add primary key column %s to an existing table; skipped.", name)
            result["errors"].append(f"{name}: primary key column can't be added")
            continue
        col_type = col.type.compile(dialect=engine.dialect)
        ddl = f"ALTER TABLE {_quote(engine, table.name)} ADD COLUMN {_quote(engine, col.name)} {col_type}"
        default = _literal_default(col)
        try:
            with engine.begin() as conn:
                if default is None:
                    conn.execute(text(ddl))
                else:
                    # Existing rows take the default. Sent as written: text() would read a colon inside
                    # the literal as a bind parameter.
                    conn.exec_driver_sql(f"{ddl} NOT NULL DEFAULT {default}")
            result["added_columns"].append(name)
            if not col.nullable and default is None:
                logger.info("Added %s as nullable (rows from older versions have no value).", name)
        except Exception as e:  # noqa: BLE001 - keep starting up; logged
            logger.warning("Could not add column %s: %s", name, e.__class__.__name__)
            result["errors"].append(f"{name}: {e.__class__.__name__}")


# Final audit critic-live-db-intermediate-schema-1: builds of an early WP1a branch (before 9e96423) added these
# columns nullable and without a default. A NULL there keeps a ring's decode pending for ever.
REPAIRED_TABLE = "ring_decode_state"
REPAIRED_COLUMNS = ("collided_by_chunk", "undated_windows", "far_windows", "redecode_requests")


def _repair_ring_decode_state(engine: Engine, result: dict) -> None:
    """
    When ring_decode_state declares one of REPAIRED_COLUMNS nullable, rebuilds it as the models declare it (the
    same CREATE TABLE as a new database), copying every row: a NULL in those columns takes the column's default,
    every other value is copied as it is. One transaction: a crash leaves the old table untouched, and the next
    start repairs it then. A table with a column the models lack is left alone and reported.

    A table that declares all four NOT NULL, as every database made by main does, is only read (PRAGMA
    table_info) and nothing is written.
    """
    table = Base.metadata.tables.get(REPAIRED_TABLE)
    if table is None:  # a test's own models
        return
    with engine.connect() as conn:
        notnull = {row[1]: row[3] for row in conn.execute(text(f"PRAGMA table_info({REPAIRED_TABLE})"))}
    if all(notnull.get(name, 1) for name in REPAIRED_COLUMNS):
        return
    columns = [c.name for c in table.columns]
    if set(notnull) != set(columns):
        logger.error("%s has nullable columns from an early build and columns other than this version's; it is "
                     "not repaired, and its rings may stay pending.", REPAIRED_TABLE)
        result["errors"].append(f"{REPAIRED_TABLE}: not repaired")
        return
    old = f"{REPAIRED_TABLE}_nullable"
    values = ", ".join(f"COALESCE({c}, {_literal_default(table.c[c])})" if c in REPAIRED_COLUMNS else c
                       for c in columns)
    with engine.begin() as conn:
        conn.exec_driver_sql("BEGIN IMMEDIATE")  # pysqlite opens no transaction before DDL; this makes it one
        conn.exec_driver_sql(f"ALTER TABLE {REPAIRED_TABLE} RENAME TO {old}")
        table.create(bind=conn)
        conn.exec_driver_sql(f"INSERT INTO {REPAIRED_TABLE} ({', '.join(columns)}) SELECT {values} FROM {old}")
        conn.exec_driver_sql(f"DROP TABLE {old}")
    logger.warning("Rebuilt %s: columns an early build had made nullable are NOT NULL again.", REPAIRED_TABLE)
    result["repaired_tables"].append(REPAIRED_TABLE)


def _wanted_indexes(engine: Engine) -> List[Tuple[str, str, Tuple[str, ...], Callable[[Connection], None]]]:
    """(name, table, columns, create) for the models' indexes and EXTRA_INDEXES."""
    wanted = []
    for table in Base.metadata.sorted_tables:
        for ix in table.indexes:
            wanted.append((ix.name, table.name, tuple(c.name for c in ix.columns),
                           lambda conn, ix=ix: ix.create(bind=conn, checkfirst=True)))
    for name, table, columns in EXTRA_INDEXES:
        cols = ", ".join(_quote(engine, c) for c in columns)
        ddl = f"CREATE INDEX IF NOT EXISTS {_quote(engine, name)} ON {_quote(engine, table)} ({cols})"
        wanted.append((name, table, columns, lambda conn, ddl=ddl: conn.execute(text(ddl))))
    return wanted


def _create_missing_indexes(engine: Engine, result: dict) -> None:
    with engine.connect() as conn:
        insp = inspect(conn)
        tables = set(insp.get_table_names())
        existing = {ix["name"] for table in tables for ix in insp.get_indexes(table) if ix.get("name")}
        columns = {table: _existing_columns(conn, _quote(engine, table)) for table in tables}

    for name, table, cols, create in _wanted_indexes(engine):
        if name in existing or table not in tables:
            continue
        if any(c not in columns[table] for c in cols):
            continue  # its column could not be added; already reported
        try:
            with engine.begin() as conn:
                create(conn)
            result["created_indexes"].append(name)
        except Exception as e:  # noqa: BLE001 - e.g. a unique index over duplicate rows
            logger.warning("Could not create index %s on %s: %s", name, table, e.__class__.__name__)
            result["errors"].append(f"{name}: {e.__class__.__name__}")


# Columns without which every ring upload fails (ring/store.py): the server must not start, and so report itself
# healthy, while one is missing.
REQUIRED_COLUMNS = (("ring_device", "clean_before_ms"),)


def require_columns(engine: Engine) -> None:
    """RuntimeError, worded for the operator, when run_migrations could not add one of REQUIRED_COLUMNS."""
    with engine.connect() as conn:
        missing = [f"{table}.{column}" for table, column in REQUIRED_COLUMNS
                   if column not in _existing_columns(conn, _quote(engine, table))]
    if missing:
        raise RuntimeError(
            f"the database update did not finish: {', '.join(missing)} is missing (a \"Could not add column\" line "
            "above has the reason), and without it no ring upload can be stored, so the server does not start. No data "
            "was lost, and the phone keeps its records. Check that there is free disk space and that no other program "
            "is using the database, then restart the server: it tries the update again on every start.")


def run_migrations(engine: Optional[Engine] = None) -> dict:
    """
    Brings the database schema up to date. Safe to run on every start, on an empty file and on
    a populated database. Returns what changed:
    {"version", "previous_version", "created_tables", "added_columns", "created_indexes", "repaired_tables",
    "steps", "errors"}.
    """
    engine = engine or _engine()
    result = {
        "version": None, "previous_version": None, "created_tables": [], "added_columns": [],
        "created_indexes": [], "repaired_tables": [], "steps": [], "errors": [],
    }

    with engine.connect() as conn:
        before = set(inspect(conn).get_table_names())
    with engine.begin() as conn:
        Base.metadata.create_all(bind=conn)
        conn.execute(text(f"CREATE TABLE IF NOT EXISTS {META_TABLE} (key TEXT PRIMARY KEY, value TEXT NOT NULL)"))
    result["created_tables"] = sorted(t.name for t in Base.metadata.sorted_tables if t.name not in before)

    _add_missing_columns(engine, result)
    try:
        _repair_ring_decode_state(engine, result)
    except Exception as e:  # noqa: BLE001 - rolled back; keep starting up, logged
        logger.error("Could not repair %s: %s", REPAIRED_TABLE, e.__class__.__name__)
        result["errors"].append(f"{REPAIRED_TABLE}: {e.__class__.__name__}")
    _create_missing_indexes(engine, result)

    previous = get_schema_version(engine)
    result["previous_version"] = previous
    version = previous or 0
    for step_version in sorted(v for v in STEPS if v > version):
        try:
            with engine.begin() as conn:
                STEPS[step_version](conn)
        except Exception as e:  # noqa: BLE001
            logger.error("Migration step %d failed: %s", step_version, e.__class__.__name__)
            result["errors"].append(f"step {step_version}: {e.__class__.__name__}")
            break
        version = step_version
        result["steps"].append(step_version)
    else:
        version = max(version, SCHEMA_VERSION)

    if version != previous:
        _set_meta(engine, "version", str(version))
        _set_meta(engine, "migrated_at", datetime.now().strftime("%Y-%m-%dT%H:%M:%S"))
    result["version"] = version

    changes = (result["created_tables"] or result["added_columns"] or result["created_indexes"]
               or result["repaired_tables"] or result["steps"])
    if changes or version != previous:
        logger.info(
            "Schema v%s (was %s): %d table(s), %d column(s), %d index(es) added.",
            version, previous, len(result["created_tables"]), len(result["added_columns"]),
            len(result["created_indexes"]),
        )
    return result
