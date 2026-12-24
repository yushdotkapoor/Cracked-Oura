"""
WP1a: the ring tables, the shared ring plumbing (datalock, ring.errors, ring.role, ring.db,
ring.intervals) and the `ring_env` fixture. Design v3 D1-D3, A3, A5, I1 WP1a; amendment 1 D1-1,
D2-1, I1-1 WP1a.
"""
import dataclasses
import errno
import logging
import os
import stat
import subprocess
import sys
import threading
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

import pytest
from sqlalchemy import create_engine, insert, inspect, text
from sqlalchemy.dialects import sqlite as sqlite_dialect
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from backend.src.migrations import SCHEMA_VERSION, run_migrations
from backend.src.models import (
    Base, HeartRate, RingDecodeState, RingDevice, RingUploadBatch,
)

REPO_ROOT = Path(__file__).resolve().parents[2]

RING_TABLES = {
    "ring_device", "ring_upload_batch", "ring_record", "ring_phone_anchor", "ring_timezone",
    "ring_decode_state", "ring_decode_error",
}
# Derived readings, and what the phone sends from Apple Health: created by create_all.
DECODED_TABLES = {"ring_activity_5min", "ring_met_5min", "health_steps", "health_workout"}
PROVENANCE_COLUMNS = {"heart_rate.ring_id", "temperature.ring_id", "ring_battery.ring_id"}

# The schema a database had when made by main at 3bfbbf8 (before this package): Base.metadata.create_all
# with main's models.py, plus what main's run_migrations adds (schema_meta, ix_tag_start_time).
# Generated from `git show 3bfbbf8:backend/src/models.py`.
MAIN_SCHEMA = (
    'CREATE TABLE activity ( id VARCHAR NOT NULL, day DATE NOT NULL, score INTEGER, steps INTEGER, '
    'total_calories INTEGER, active_calories INTEGER, average_met FLOAT, equivalent_walking_distance INTEGER,'
    ' contributors JSON, class_5_min JSON, met JSON, stress JSON, high_activity_met_minutes INTEGER, '
    'high_activity_time INTEGER, inactivity_alerts INTEGER, low_activity_met_minutes INTEGER, '
    'low_activity_time INTEGER, medium_activity_met_minutes INTEGER, medium_activity_time INTEGER, '
    'meters_to_target INTEGER, non_wear_time INTEGER, resting_time INTEGER, sedentary_met_minutes INTEGER, '
    'sedentary_time INTEGER, target_calories INTEGER, target_meters INTEGER, PRIMARY KEY (id) )',
    'CREATE TABLE cardiovascular_age ( id VARCHAR NOT NULL, day DATE NOT NULL, vascular_age INTEGER, PRIMARY '
    'KEY (id) )',
    'CREATE TABLE heart_rate ( timestamp DATETIME NOT NULL, bpm INTEGER NOT NULL, source VARCHAR NOT NULL, '
    'PRIMARY KEY (timestamp) )',
    'CREATE TABLE meditation ( id VARCHAR NOT NULL, day DATE NOT NULL, start_time DATETIME, end_time '
    'DATETIME, type VARCHAR, mood VARCHAR, PRIMARY KEY (id) )',
    'CREATE TABLE readiness ( id VARCHAR NOT NULL, day DATE NOT NULL, score INTEGER, temperature_deviation '
    'FLOAT, temperature_trend_deviation FLOAT, contributors JSON, stress_high INTEGER, recovery_high INTEGER,'
    ' day_summary TEXT, PRIMARY KEY (id) )',
    'CREATE TABLE resilience ( id VARCHAR NOT NULL, day DATE NOT NULL, level VARCHAR, sleep_recovery FLOAT, '
    'daytime_recovery FLOAT, stress FLOAT, PRIMARY KEY (id) )',
    'CREATE TABLE ring_battery ( timestamp DATETIME NOT NULL, level INTEGER NOT NULL, charging BOOLEAN NOT '
    'NULL, in_charger BOOLEAN NOT NULL, PRIMARY KEY (timestamp) )',
    'CREATE TABLE ring_configuration ( id VARCHAR NOT NULL, firmware_version VARCHAR, size INTEGER, color '
    'VARCHAR, hardware_type VARCHAR, PRIMARY KEY (id) )',
    'CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    'CREATE TABLE sleep ( id VARCHAR NOT NULL, day DATE NOT NULL, score INTEGER, contributors JSON, '
    'optimal_bedtime JSON, recommendation VARCHAR, status VARCHAR, average_spo2 FLOAT, '
    'breathing_disturbance_index INTEGER, PRIMARY KEY (id) )',
    'CREATE TABLE sleep_session ( id VARCHAR NOT NULL, day DATE NOT NULL, start_time DATETIME, end_time '
    'DATETIME, type VARCHAR, efficiency INTEGER, latency INTEGER, total_sleep_duration INTEGER, '
    'deep_sleep_duration INTEGER, rem_sleep_duration INTEGER, light_sleep_duration INTEGER, awake_time '
    'INTEGER, average_heart_rate FLOAT, average_hrv INTEGER, sleep_phase_5_min JSON, sleep_phase_30_sec JSON,'
    ' movement_30_sec JSON, hr_data JSON, hrv_data JSON, readiness JSON, average_breath FLOAT, bedtime_end '
    'DATETIME, bedtime_start DATETIME, lowest_heart_rate INTEGER, low_battery_alert BOOLEAN, period INTEGER, '
    'restless_periods INTEGER, sleep_algorithm_version VARCHAR, sleep_score_delta INTEGER, '
    'readiness_score_delta FLOAT, time_in_bed INTEGER, PRIMARY KEY (id) )',
    'CREATE TABLE tag ( id VARCHAR NOT NULL, start_time DATETIME, end_time DATETIME, tag_type_code VARCHAR, '
    'comment VARCHAR, PRIMARY KEY (id) )',
    'CREATE TABLE temperature ( timestamp DATETIME NOT NULL, skin_temp FLOAT NOT NULL, PRIMARY KEY '
    '(timestamp) )',
    'CREATE TABLE workout ( id VARCHAR NOT NULL, day DATE NOT NULL, start_time DATETIME, end_time DATETIME, '
    'activity VARCHAR, calories FLOAT, distance FLOAT, intensity VARCHAR, label VARCHAR, source VARCHAR, '
    'PRIMARY KEY (id) )',
    'CREATE UNIQUE INDEX ix_activity_day ON activity (day)',
    'CREATE UNIQUE INDEX ix_cardiovascular_age_day ON cardiovascular_age (day)',
    'CREATE INDEX ix_meditation_day ON meditation (day)',
    'CREATE UNIQUE INDEX ix_readiness_day ON readiness (day)',
    'CREATE UNIQUE INDEX ix_resilience_day ON resilience (day)',
    'CREATE UNIQUE INDEX ix_sleep_day ON sleep (day)',
    'CREATE INDEX ix_sleep_session_day ON sleep_session (day)',
    'CREATE INDEX ix_tag_start_time ON tag (start_time)',
    'CREATE INDEX ix_workout_day ON workout (day)',
)


# --- Upgrading a database made by main ---------------------------------------------------------

# Rows as main stores them: DateTime as SQLAlchemy's text 'YYYY-MM-DD HH:MM:SS.ffffff', naive local.
_MAIN_ROWS = (
    "INSERT INTO schema_meta VALUES ('version', '1'), ('migrated_at', '2026-11-01T10:00:00')",
    "INSERT INTO heart_rate VALUES ('2026-03-01 23:00:00.000000', 58, 'rest'), "
    "('2026-03-01 23:05:00.250000', 57, 'rest'), ('2026-03-02 12:00:00.000000', 80, 'awake')",
    "INSERT INTO temperature VALUES ('2026-03-01 23:00:00.000000', 34.25), ('2026-03-01 23:01:00.000000', 34.5)",
    "INSERT INTO ring_battery VALUES ('2026-03-01 22:00:00.000000', 81, 0, 0), "
    "('2026-03-02 08:00:00.000000', 64, 1, 1)",
    "INSERT INTO sleep_session (id, day, start_time, end_time, type, total_sleep_duration, hr_data) VALUES "
    "('oura-1', '2026-03-02', '2026-03-01 23:00:00.000000', '2026-03-02 07:00:00.000000', 'long_sleep', 27000, "
    "'{\"items\": [58, 57]}')",
    "INSERT INTO sleep (id, day, score, contributors) VALUES ('s1', '2026-03-02', 81, '{\"deep_sleep\": 70}')",
    "INSERT INTO tag (id, start_time, tag_type_code) VALUES "
    "('t1', '2026-03-01 20:00:00.000000', 'tag_generic_alcohol')",
)


# D1 and the columns added since (a1 D1-1, C3-D1, amendment 10 F-4 and section P item 2, the Project
# Agent's redecode_requests from finding H1, and amendment 29 section 7.1's six reset columns), written out
# from the design (not from models.py):
# column -> (type, NOT NULL, default, pk),
# and every index as (unique, columns in order).
_N, _NN = 0, 1
D1_COLUMNS = {
    "ring_device": {
        "id": ("INTEGER", _NN, None, 1), "serial": ("VARCHAR", _NN, None, 0),
        "hardware_id": ("VARCHAR", _N, None, 0), "firmware_version": ("VARCHAR", _N, None, 0),
        "bootloader_version": ("VARCHAR", _N, None, 0), "api_version": ("VARCHAR", _N, None, 0),
        "created_at_ms": ("BIGINT", _NN, None, 0), "registered_at_ms": ("BIGINT", _N, None, 0),
        "cutover_utc_ms": ("BIGINT", _N, None, 0), "cutover_at": ("DATETIME", _N, None, 0),
        "cutover_clamped_from_ms": ("BIGINT", _N, None, 0),
        "end_utc_ms": ("BIGINT", _N, None, 0), "end_at": ("DATETIME", _N, None, 0),
        "battery_percent": ("INTEGER", _N, None, 0), "battery_at_ms": ("BIGINT", _N, None, 0),
        "reset_allowed_until_ms": ("BIGINT", _N, None, 0), "reset_allowed_device_id": ("VARCHAR", _N, None, 0),
        "reset_allowed_to_device_id": ("VARCHAR", _N, None, 0), "reset_at_ms": ("BIGINT", _N, None, 0),
        "reset_device_id": ("VARCHAR", _N, None, 0), "repair_device_id": ("VARCHAR", _N, None, 0),
        "clean_before_ms": ("BIGINT", _N, None, 0),
    },
    "ring_upload_batch": {
        "id": ("INTEGER", _NN, None, 1), "batch_id": ("VARCHAR(36)", _NN, None, 0),
        "device_id": ("VARCHAR", _NN, None, 0), "ring_id": ("INTEGER", _NN, None, 0),
        "session_id": ("VARCHAR(36)", _NN, None, 0), "session_seq": ("INTEGER", _NN, None, 0),
        "final": ("BOOLEAN", _NN, None, 0), "captured_at_ms": ("BIGINT", _NN, None, 0),
        "received_at_ms": ("BIGINT", _NN, None, 0), "record_count": ("INTEGER", _NN, None, 0),
        "new_count": ("INTEGER", _NN, None, 0), "max_ring_ms": ("BIGINT", _N, None, 0),
        "body_sha256": ("VARCHAR(64)", _NN, None, 0), "cursor_start_ms": ("BIGINT", _NN, None, 0),
        "cursor_end_ms": ("BIGINT", _NN, None, 0), "header": ("JSON", _NN, None, 0),
    },
    "ring_record": {
        "id": ("INTEGER", _NN, None, 1), "ring_id": ("INTEGER", _NN, None, 0), "tag": ("INTEGER", _NN, None, 0),
        "ring_ms": ("BIGINT", _NN, None, 0), "body": ("BLOB", _NN, None, 0), "ctl": ("INTEGER", _NN, None, 0),
        "flags": ("INTEGER", _NN, None, 0), "batch_pk": ("INTEGER", _NN, None, 0), "seq": ("INTEGER", _NN, None, 0),
    },
    "ring_phone_anchor": {
        "id": ("INTEGER", _NN, None, 1), "ring_id": ("INTEGER", _NN, None, 0), "batch_pk": ("INTEGER", _NN, None, 0),
        "ring_ms": ("BIGINT", _NN, None, 0), "unix_ms": ("BIGINT", _NN, None, 0),
    },
    "ring_timezone": {
        "id": ("INTEGER", _NN, None, 1), "ring_id": ("INTEGER", _NN, None, 0), "at_ms": ("BIGINT", _NN, None, 0),
        "tz_name": ("VARCHAR", _NN, None, 0), "utc_offset_s": ("INTEGER", _NN, None, 0),
        "device_id": ("VARCHAR", _NN, None, 0), "batch_pk": ("INTEGER", _N, None, 0),
    },
    "ring_decode_state": {
        "ring_id": ("INTEGER", _NN, None, 1), "decoder_version": ("INTEGER", _NN, None, 0),
        "pending": ("BOOLEAN", _NN, None, 0), "last_batch_pk": ("INTEGER", _NN, "'0'", 0),
        "redecode_from_ms": ("BIGINT", _N, None, 0), "fail_count": ("INTEGER", _NN, "'0'", 0),
        "next_try_at_ms": ("BIGINT", _N, None, 0), "failed_chunks": ("JSON", _NN, "'{}'", 0),
        "last_run_at_ms": ("BIGINT", _N, None, 0), "last_ok_at_ms": ("BIGINT", _N, None, 0),
        "last_error": ("TEXT", _N, None, 0), "undated_records": ("INTEGER", _NN, "'0'", 0),
        "outside_interval_records": ("INTEGER", _NN, "'0'", 0), "approx_dated_records": ("INTEGER", _NN, "'0'", 0),
        "collided_rows": ("INTEGER", _NN, "'0'", 0), "ambiguous_records": ("INTEGER", _NN, "'0'", 0),
        "lock_stops": ("INTEGER", _NN, "'0'", 0), "collided_by_chunk": ("JSON", _NN, "'{}'", 0),
        "zone_data_version": ("VARCHAR", _N, None, 0), "undated_windows": ("INTEGER", _NN, "'0'", 0),
        "far_windows": ("INTEGER", _NN, "'0'", 0), "redecode_requests": ("INTEGER", _NN, "'0'", 0),
        "dropped_anchors": ("INTEGER", _NN, "'0'", 0),
    },
    "ring_decode_error": {
        "record_id": ("INTEGER", _NN, None, 1), "decoder_version": ("INTEGER", _NN, None, 0),
        "error": ("VARCHAR", _NN, None, 0),
    },
}
D1_INDEXES = {
    "ring_device": {(1, ("serial",))},
    "ring_upload_batch": {(1, ("batch_id",)), (0, ("ring_id", "id")), (0, ("session_id", "session_seq"))},
    "ring_record": {(1, ("ring_id", "tag", "ring_ms", "body")), (0, ("batch_pk", "seq"))},
    "ring_phone_anchor": {(1, ("ring_id", "ring_ms", "unix_ms"))},
    "ring_timezone": {(1, ("ring_id", "at_ms"))},
    "ring_decode_state": set(),
    "ring_decode_error": set(),
}
D1_INDEX_NAMES = {"ix_ring_batch_ring", "ix_ring_batch_session", "ix_ring_record_batch"}
NEVER_REUSE_IDS = {"ring_device", "ring_upload_batch", "ring_record"}  # SQLite AUTOINCREMENT


def _assert_d1_schema(engine):
    with engine.connect() as conn:
        names = set()
        for table, columns in D1_COLUMNS.items():
            info = {r[1]: (r[2], r[3], r[4], r[5]) for r in conn.execute(text(f"PRAGMA table_info({table})"))}
            assert info == columns, table
            indexes = set()
            for ix in conn.execute(text(f"PRAGMA index_list({table})")).all():
                names.add(ix[1])
                cols = tuple(r[2] for r in conn.execute(text(f"PRAGMA index_info({ix[1]})")))
                indexes.add((ix[2], cols))
            assert indexes == D1_INDEXES[table], table
            ddl = conn.execute(text("SELECT sql FROM sqlite_master WHERE name = :t"), {"t": table}).scalar()
            assert ("AUTOINCREMENT" in ddl) == (table in NEVER_REUSE_IDS), table
        assert D1_INDEX_NAMES <= names
        ddl = conn.execute(text("SELECT sql FROM sqlite_master WHERE name = 'ring_record'")).scalar()
        assert "CONSTRAINT uq_ring_record_identity UNIQUE (ring_id, tag, ring_ms, body)" in ddl


def test_ring_tables_are_as_d1_says(tmp_path):
    engine = create_engine(f"sqlite:///{tmp_path / 'fresh.db'}")
    Base.metadata.create_all(bind=engine)
    run_migrations(engine)
    _assert_d1_schema(engine)
    for table in ("heart_rate", "temperature", "ring_battery"):
        info = {c[1]: (c[2], c[3], c[4], c[5]) for c in _table_info(engine, table)}
        assert info["ring_id"] == ("INTEGER", 0, None, 0)


def _main_database(path):
    engine = create_engine(f"sqlite:///{path}")
    with engine.begin() as conn:
        for ddl in MAIN_SCHEMA:
            conn.execute(text(ddl))
        for sql in _MAIN_ROWS:
            conn.execute(text(sql))
    return engine


def _table_info(engine, table):
    with engine.connect() as conn:
        return [tuple(r) for r in conn.execute(text(f"PRAGMA table_info({table})"))]


def _dump(engine, tables):
    """Every row of every table, every column, with SQLite's storage class of each value."""
    out = {}
    with engine.connect() as conn:
        for table in tables:
            cols = [r[1] for r in conn.execute(text(f"PRAGMA table_info({table})"))]
            select_list = ", ".join(f"{c}, typeof({c})" for c in cols)
            out[table] = sorted(tuple(r) for r in conn.execute(text(f"SELECT {select_list} FROM {table}")))
    return out


def test_main_database_gains_the_ring_tables_and_columns_without_loss(tmp_path):
    engine = _main_database(tmp_path / "main.db")
    old_tables = set(inspect(engine).get_table_names())
    old_info = {t: _table_info(engine, t) for t in old_tables}
    old_rows = _dump(engine, old_tables)
    old_indexes = {t: {ix["name"] for ix in inspect(engine).get_indexes(t)} for t in old_tables}

    # Exactly what database.init_db() does on start.
    Base.metadata.create_all(bind=engine)
    result = run_migrations(engine)

    assert result["errors"] == []
    assert set(result["added_columns"]) == PROVENANCE_COLUMNS
    assert result["previous_version"] == result["version"] == SCHEMA_VERSION
    new_tables = set(inspect(engine).get_table_names())
    assert new_tables - old_tables == RING_TABLES | DECODED_TABLES  # the inspector does not list sqlite_sequence
    assert old_tables <= new_tables

    for table in old_tables:
        info = _table_info(engine, table)
        # Existing columns keep their position, name, type, NOT NULL, default and key.
        assert info[:len(old_info[table])] == old_info[table], table
        added = info[len(old_info[table]):]
        if f"{table}.ring_id" in PROVENANCE_COLUMNS:
            assert [(c[1], c[2], c[3], c[4], c[5]) for c in added] == [("ring_id", "INTEGER", 0, None, 0)]
        else:
            assert added == [], table
        assert {ix["name"] for ix in inspect(engine).get_indexes(table)} >= old_indexes[table]

    # Every existing row is unchanged, value and storage class; the timestamps keep their text form.
    new_rows = _dump(engine, old_tables)
    for table in old_tables:
        if f"{table}.ring_id" in PROVENANCE_COLUMNS:
            assert [r[:-2] for r in new_rows[table]] == old_rows[table], table
            assert {r[-2:] for r in new_rows[table]} == {(None, "null")}, table
        else:
            assert new_rows[table] == old_rows[table], table
    assert ("2026-03-01 23:05:00.250000", "text", 57, "integer", "rest", "text") in old_rows["heart_rate"]

    # The new tables are as D1 says, and as the models declare them.
    _assert_d1_schema(engine)
    with engine.begin() as conn:  # a raw insert on the upgraded database gets the defaults
        conn.execute(text("INSERT INTO ring_decode_state (ring_id, decoder_version, pending) VALUES (1, 0, 1)"))
        row = conn.execute(text("SELECT undated_windows, far_windows, redecode_requests, collided_by_chunk "
                                "FROM ring_decode_state")).one()
    assert tuple(row) == (0, 0, 0, "{}")
    for table in RING_TABLES:
        assert [c[1] for c in _table_info(engine, table)] == [c.name for c in Base.metadata.tables[table].columns]
    indexes = {ix["name"] for t in RING_TABLES for ix in inspect(engine).get_indexes(t)}
    assert {"ix_ring_device_serial", "ix_ring_upload_batch_batch_id", "ix_ring_batch_ring", "ix_ring_batch_session",
            "ix_ring_record_batch"} <= indexes

    # The app reads the old rows through the ORM as before.
    with Session(engine) as session:
        rows = session.query(HeartRate).order_by(HeartRate.timestamp).all()
        assert [(r.timestamp, r.bpm, r.ring_id) for r in rows][:2] == [
            (datetime(2026, 3, 1, 23, 0), 58, None), (datetime(2026, 3, 1, 23, 5, 0, 250000), 57, None)]

    # A second start changes nothing.
    again = run_migrations(engine)
    for key in ("created_tables", "added_columns", "created_indexes", "steps", "errors"):
        assert again[key] == [], key
    assert _dump(engine, old_tables) == new_rows


# The ring tables as the first WP1a build (401bfc8) made them, before amendment 3 C3-D1 and amendment 10 added
# columns. Generated from `git show 401bfc8:backend/src/models.py`. WP1a was never merged, so only scratch and test
# databases of its builds have them.
OLDER_WP1A_RING_SCHEMA = (
    'CREATE TABLE ring_device ( id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, serial VARCHAR NOT NULL, '
    'hardware_id VARCHAR, firmware_version VARCHAR, bootloader_version VARCHAR, api_version VARCHAR, '
    'created_at_ms BIGINT NOT NULL, registered_at_ms BIGINT, cutover_utc_ms BIGINT, cutover_at DATETIME, '
    'end_utc_ms BIGINT, end_at DATETIME, battery_percent INTEGER, battery_at_ms BIGINT )',
    'CREATE UNIQUE INDEX ix_ring_device_serial ON ring_device (serial)',
    'CREATE TABLE ring_upload_batch ( id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, batch_id VARCHAR(36) NOT'
    ' NULL, device_id VARCHAR NOT NULL, ring_id INTEGER NOT NULL, session_id VARCHAR(36) NOT NULL, '
    'session_seq INTEGER NOT NULL, final BOOLEAN NOT NULL, captured_at_ms BIGINT NOT NULL, received_at_ms '
    'BIGINT NOT NULL, record_count INTEGER NOT NULL, new_count INTEGER NOT NULL, max_ring_ms BIGINT, '
    'body_sha256 VARCHAR(64) NOT NULL, cursor_start_ms BIGINT NOT NULL, cursor_end_ms BIGINT NOT NULL, header'
    ' JSON NOT NULL )',
    'CREATE INDEX ix_ring_batch_ring ON ring_upload_batch (ring_id, id)',
    'CREATE INDEX ix_ring_batch_session ON ring_upload_batch (session_id, session_seq)',
    'CREATE UNIQUE INDEX ix_ring_upload_batch_batch_id ON ring_upload_batch (batch_id)',
    'CREATE TABLE ring_record ( id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, ring_id INTEGER NOT NULL, tag '
    'INTEGER NOT NULL, ring_ms BIGINT NOT NULL, body BLOB NOT NULL, ctl INTEGER NOT NULL, flags INTEGER NOT '
    'NULL, batch_pk INTEGER NOT NULL, seq INTEGER NOT NULL, CONSTRAINT uq_ring_record_identity UNIQUE '
    '(ring_id, tag, ring_ms, body) )',
    'CREATE INDEX ix_ring_record_batch ON ring_record (batch_pk, seq)',
    'CREATE TABLE ring_phone_anchor ( id INTEGER NOT NULL, ring_id INTEGER NOT NULL, batch_pk INTEGER NOT '
    'NULL, ring_ms BIGINT NOT NULL, unix_ms BIGINT NOT NULL, PRIMARY KEY (id), CONSTRAINT '
    'uq_ring_phone_anchor_identity UNIQUE (ring_id, ring_ms, unix_ms) )',
    'CREATE TABLE ring_timezone ( id INTEGER NOT NULL, ring_id INTEGER NOT NULL, at_ms BIGINT NOT NULL, '
    'tz_name VARCHAR NOT NULL, utc_offset_s INTEGER NOT NULL, device_id VARCHAR NOT NULL, batch_pk INTEGER, '
    'PRIMARY KEY (id), CONSTRAINT uq_ring_timezone_at UNIQUE (ring_id, at_ms) )',
    'CREATE TABLE ring_decode_state ( ring_id INTEGER NOT NULL, decoder_version INTEGER NOT NULL, pending '
    "BOOLEAN NOT NULL, last_batch_pk INTEGER DEFAULT '0' NOT NULL, redecode_from_ms BIGINT, fail_count "
    "INTEGER DEFAULT '0' NOT NULL, next_try_at_ms BIGINT, failed_chunks JSON DEFAULT '{}' NOT NULL, "
    "last_run_at_ms BIGINT, last_ok_at_ms BIGINT, last_error TEXT, undated_records INTEGER DEFAULT '0' NOT "
    "NULL, outside_interval_records INTEGER DEFAULT '0' NOT NULL, approx_dated_records INTEGER DEFAULT '0' "
    "NOT NULL, collided_rows INTEGER DEFAULT '0' NOT NULL, ambiguous_records INTEGER DEFAULT '0' NOT NULL, "
    "lock_stops INTEGER DEFAULT '0' NOT NULL, PRIMARY KEY (ring_id) )",
    'CREATE TABLE ring_decode_error ( record_id INTEGER NOT NULL, decoder_version INTEGER NOT NULL, error '
    'VARCHAR NOT NULL, PRIMARY KEY (record_id) )',
)
OLDER_WP1A_ROWS = (
    "INSERT INTO ring_device (serial, created_at_ms, cutover_utc_ms, cutover_at) "
    "VALUES ('AAA1', 1, 1000, '2027-01-15 21:30:00.000000')",
    "INSERT INTO ring_upload_batch (batch_id, device_id, ring_id, session_id, session_seq, final, captured_at_ms, "
    "received_at_ms, record_count, new_count, body_sha256, cursor_start_ms, cursor_end_ms, header) VALUES "
    "('b1', 'd1', 1, 's1', 0, 1, 1, 2, 2, 2, 'h', 0, 0, '{\"v\": 1}')",
    "INSERT INTO ring_record (ring_id, tag, ring_ms, body, ctl, flags, batch_pk, seq) VALUES "
    "(1, 128, 10, x'01', 0, 0, 1, 0), (1, 128, 20, x'02', 0, 0, 1, 1)",
    "DELETE FROM ring_record WHERE id = 2",  # sqlite_sequence stays at 2
    "INSERT INTO ring_decode_state (ring_id, decoder_version, pending, collided_rows, ambiguous_records, lock_stops) "
    "VALUES (1, 3, 0, 2, 1, 4)",
    "INSERT INTO ring_decode_error VALUES (1, 3, 'ValueError')",
    "UPDATE heart_rate SET ring_id = 1 WHERE timestamp = '2026-03-02 12:00:00.000000'",
)


# The eight columns added to WP1a's tables since v3 (amendment 14 section 2), and amendment 29 section 7.1's
# six reset columns, as the design declares them: column -> (type, NOT NULL, default as PRAGMA table_info shows it).
LATER_COLUMNS = {
    "ring_decode_state.ambiguous_records": ("INTEGER", 1, "'0'"),
    "ring_decode_state.lock_stops": ("INTEGER", 1, "'0'"),
    "ring_decode_state.collided_by_chunk": ("JSON", 1, "'{}'"),
    "ring_decode_state.zone_data_version": ("VARCHAR", 0, None),
    "ring_decode_state.undated_windows": ("INTEGER", 1, "'0'"),
    "ring_decode_state.far_windows": ("INTEGER", 1, "'0'"),
    "ring_decode_state.redecode_requests": ("INTEGER", 1, "'0'"),
    "ring_device.cutover_clamped_from_ms": ("BIGINT", 0, None),
    "ring_device.reset_allowed_until_ms": ("BIGINT", 0, None),
    "ring_device.reset_allowed_device_id": ("VARCHAR", 0, None),
    "ring_device.reset_allowed_to_device_id": ("VARCHAR", 0, None),
    "ring_device.reset_at_ms": ("BIGINT", 0, None),
    "ring_device.reset_device_id": ("VARCHAR", 0, None),
    "ring_device.repair_device_id": ("VARCHAR", 0, None),
    "ring_device.clean_before_ms": ("BIGINT", 0, None),
    "ring_decode_state.dropped_anchors": ("INTEGER", 1, "'0'"),
}
# 401bfc8 already had the two counters of amendment 1 D1-1; a build to v3 alone had none of the later columns.
_A1_COUNTERS = {"ring_decode_state.ambiguous_records", "ring_decode_state.lock_stops"}
OLDER_BUILDS = {"401bfc8": set(LATER_COLUMNS) - _A1_COUNTERS, "v3": set(LATER_COLUMNS)}


def _older_wp1a_database(path, build="401bfc8"):
    """A database as an older WP1a build left it: main's tables and rows, the ring_id columns its
    run_migrations added, its ring tables, and ring rows. "401bfc8" is that build; "v3" is the same without the
    two counters of amendment 1, so it lacks all eight later columns."""
    schema, rows = OLDER_WP1A_RING_SCHEMA, OLDER_WP1A_ROWS
    if build == "v3":
        counters = ", ambiguous_records INTEGER DEFAULT '0' NOT NULL, lock_stops INTEGER DEFAULT '0' NOT NULL"
        assert sum(counters in ddl for ddl in schema) == 1
        schema = tuple(ddl.replace(counters, "") for ddl in schema)
        state_row = ("INSERT INTO ring_decode_state (ring_id, decoder_version, pending, collided_rows, "
                     "ambiguous_records, lock_stops) VALUES (1, 3, 0, 2, 1, 4)")
        assert state_row in rows
        rows = tuple("INSERT INTO ring_decode_state (ring_id, decoder_version, pending, collided_rows) "
                     "VALUES (1, 3, 0, 2)" if sql == state_row else sql for sql in rows)
    engine = _main_database(path)
    with engine.begin() as conn:
        for table in ("heart_rate", "temperature", "ring_battery"):
            conn.execute(text(f"ALTER TABLE {table} ADD COLUMN ring_id INTEGER"))
        for sql in schema + rows:
            conn.execute(text(sql))
    return engine


@pytest.mark.parametrize("build", sorted(OLDER_BUILDS))
def test_database_from_an_older_wp1a_build_upgrades_without_loss(build, tmp_path):
    """
    WP1a adds no migration of its own: its tables are made whole by create_all, which is what happens to every
    database made by main (the test above). A database from an older WP1a build already has the ring tables, so
    run_migrations adds the columns they lack. A NOT NULL column with a literal server default arrives as
    NOT NULL DEFAULT <literal> and its existing rows read the default (amendment 14 section 2, FIX1); a nullable
    column arrives nullable and reads NULL. The upgraded tables are declared as D1 says, like fresh ones.
    """
    engine = _older_wp1a_database(tmp_path / "older.db", build)
    missing = OLDER_BUILDS[build]
    tables = set(inspect(engine).get_table_names())
    old_info = {t: _table_info(engine, t) for t in tables}
    for name in LATER_COLUMNS:
        table, column = name.split(".")
        assert (column not in {c[1] for c in old_info[table]}) == (name in missing), name
    old_rows = _dump(engine, tables)
    with engine.connect() as conn:
        old_sequence = sorted(tuple(r) for r in conn.execute(text("SELECT name, seq FROM sqlite_sequence")))
    assert ("ring_record", 2) in old_sequence

    # Exactly what database.init_db() does on start.
    Base.metadata.create_all(bind=engine)
    result = run_migrations(engine)

    assert result["errors"] == [] and result["created_tables"] == []
    assert set(result["added_columns"]) == missing
    assert set(inspect(engine).get_table_names()) == tables | DECODED_TABLES
    new_rows = _dump(engine, tables)
    for table in tables:
        width = len(old_info[table])
        assert _table_info(engine, table)[:width] == old_info[table], table  # existing columns unchanged
        # every row kept, every old column's value and storage class (the dump has two entries per column)
        assert [r[:2 * width] for r in new_rows[table]] == old_rows[table], table
    with engine.connect() as conn:
        assert sorted(tuple(r) for r in conn.execute(text("SELECT name, seq FROM sqlite_sequence"))) == old_sequence

    # Each added column is declared as the design says: type, NOT NULL and default.
    for table in ("ring_decode_state", "ring_device"):
        added = {f"{table}.{c[1]}": (c[2], c[3], c[4]) for c in _table_info(engine, table)[len(old_info[table]):]}
        assert added == {name: spec for name, spec in LATER_COLUMNS.items()
                         if name in missing and name.startswith(table + ".")}
    _assert_d1_schema(engine)  # so the upgraded ring tables equal freshly created ones, column for column

    # The existing row took the defaults, as an integer 0 and the text '{}'; its own values are kept.
    columns = ("collided_rows", "ambiguous_records", "lock_stops", "collided_by_chunk", "zone_data_version",
               "undated_windows", "far_windows", "redecode_requests")
    select_list = ", ".join(f"{c}, typeof({c})" for c in columns)
    with engine.connect() as conn:
        row = tuple(conn.execute(text(f"SELECT {select_list} FROM ring_decode_state WHERE ring_id = 1")).one())
        clamped = conn.execute(text("SELECT cutover_clamped_from_ms FROM ring_device")).scalars().all()
    counters = (0, "integer", 0, "integer") if build == "v3" else (1, "integer", 4, "integer")
    assert row == (2, "integer") + counters + ("{}", "text", None, "null", 0, "integer", 0, "integer", 0, "integer")
    assert clamped == [None]
    with Session(engine) as session:  # and the ORM reads them as the models' types
        state = session.get(RingDecodeState, 1)
        assert (state.collided_by_chunk, state.undated_windows, state.far_windows, state.redecode_requests,
                state.zone_data_version) == ({}, 0, 0, 0, None)
        assert (state.ambiguous_records, state.lock_stops) == ((0, 0) if build == "v3" else (1, 4))

    # NOT NULL holds on the upgraded table, and a row written without the columns gets the defaults.
    for name in sorted(missing):
        table, column = name.split(".")
        if not LATER_COLUMNS[name][1]:
            continue
        with engine.connect() as conn:
            with pytest.raises(IntegrityError, match="NOT NULL"):
                conn.execute(text(f"UPDATE {table} SET {column} = NULL"))
            conn.rollback()
    with engine.begin() as conn:
        conn.execute(text("INSERT INTO ring_decode_state (ring_id, decoder_version, pending) VALUES (2, 0, 1)"))
        row = conn.execute(text(f"SELECT {', '.join(columns)} FROM ring_decode_state WHERE ring_id = 2")).one()
        assert tuple(row) == (0, 0, 0, "{}", None, 0, 0, 0)
        conn.execute(text("DELETE FROM ring_decode_state WHERE ring_id = 2"))

    # A second start changes nothing.
    again = run_migrations(engine)
    for key in ("created_tables", "added_columns", "created_indexes", "steps", "errors"):
        assert again[key] == [], key
    assert _dump(engine, tables) == new_rows


def test_ring_decode_state_columns(tmp_path):
    engine = create_engine(f"sqlite:///{tmp_path / 'fresh.db'}")
    run_migrations(engine)
    info = {c[1]: c for c in _table_info(engine, "ring_decode_state")}
    for name in ("ambiguous_records", "lock_stops", "last_batch_pk", "fail_count", "undated_records",
                 "outside_interval_records", "approx_dated_records", "collided_rows", "undated_windows",
                 "far_windows", "redecode_requests"):
        assert info[name][2:5] == ("INTEGER", 1, "'0'"), name  # Integer NOT NULL, server default 0
    assert info["failed_chunks"][2:5] == ("JSON", 1, "'{}'")
    assert info["collided_by_chunk"][2:5] == ("JSON", 1, "'{}'")  # amendment 3 C3-D1
    assert info["zone_data_version"][2:5] == ("VARCHAR", 0, None)
    assert info["ring_id"][5] == 1


# --- Ring tables in the test database -----------------------------------------------------------

def test_raw_insert_gets_the_defaults(ring_env):
    from backend.src.database import engine
    from backend.src.ring import db

    conn = db.connect()
    try:
        conn.execute("BEGIN IMMEDIATE")
        conn.execute("INSERT INTO ring_decode_state (ring_id, decoder_version, pending) VALUES (7, 0, 1)")
        conn.execute("COMMIT")
        row = conn.execute("SELECT lock_stops, typeof(lock_stops), ambiguous_records, collided_rows, last_batch_pk, "
                           "fail_count, failed_chunks, collided_by_chunk, zone_data_version, undated_windows, "
                           "far_windows, redecode_requests FROM ring_decode_state WHERE ring_id = 7").fetchone()
    finally:
        conn.close()
    assert row == (0, "integer", 0, 0, 0, 0, "{}", "{}", None, 0, 0, 0)
    with Session(engine) as session:
        state = session.get(RingDecodeState, 7)
        assert state.failed_chunks == {} and state.lock_stops == 0 and state.pending is True
        # collided_rows is the sum of collided_by_chunk's values (C3-D1), from the first row on
        assert state.collided_by_chunk == {} and state.collided_rows == sum(state.collided_by_chunk.values())
        session.add(RingDecodeState(ring_id=8, decoder_version=0, pending=True))
        session.commit()
        other = session.get(RingDecodeState, 8)
        assert (other.failed_chunks, other.ambiguous_records, other.lock_stops) == ({}, 0, 0)
        assert (other.collided_by_chunk, other.collided_rows, other.zone_data_version) == ({}, 0, None)
        assert (other.undated_windows, other.far_windows, other.redecode_requests) == (0, 0, 0)


def _batch(**header):
    return RingUploadBatch(batch_id="b" * 36, device_id="d1", ring_id=1, session_id="s" * 36, session_seq=0,
                           final=True, captured_at_ms=1, received_at_ms=2, record_count=0, new_count=0,
                           body_sha256="0" * 64, cursor_start_ms=0, cursor_end_ms=0, **header)


def test_batch_header_has_no_default(ring_env):
    from backend.src.database import engine
    from backend.src.ring import db

    for kwargs in ({}, {"header": None}):  # unset, and None (plain JSON would store the text 'null')
        with Session(engine) as session:
            session.add(_batch(**kwargs))
            with pytest.raises(IntegrityError, match="NOT NULL"):
                session.commit()
    conn = db.connect()
    try:
        import sqlite3

        with pytest.raises(sqlite3.IntegrityError, match="NOT NULL"):
            conn.execute("INSERT INTO ring_upload_batch (batch_id, device_id, ring_id, session_id, session_seq, final, "
                         "captured_at_ms, received_at_ms, record_count, new_count, body_sha256, cursor_start_ms, "
                         "cursor_end_ms) VALUES ('b', 'd', 1, 's', 0, 1, 0, 0, 0, 0, 'h', 0, 0)")
    finally:
        conn.close()
    with Session(engine) as session:
        session.add(_batch(header={"v": 1}))
        session.commit()
        assert session.query(RingUploadBatch).one().header == {"v": 1}


def test_raw_store_identity_and_insert_or_ignore(ring_env):
    from backend.src.ring import db

    conn = db.connect()
    try:
        rows = [(1, 0x46, 1000, b"\x01\x02", 0, 3, 1, 0), (1, 0x46, 1000, b"\x01\x02", 0, 3, 2, 5),
                (1, 0x46, 1000, b"\x01\x03", 0, 3, 1, 1), (2, 0x46, 1000, b"\x01\x02", 0, 3, 1, 2)]
        conn.execute("BEGIN IMMEDIATE")
        cur = conn.executemany(
            "INSERT INTO ring_record (ring_id, tag, ring_ms, body, ctl, flags, batch_pk, seq) VALUES (?,?,?,?,?,?,?,?) "
            "ON CONFLICT(ring_id, tag, ring_ms, body) DO NOTHING", rows)
        assert cur.rowcount == 3
        conn.executemany("INSERT INTO ring_timezone (ring_id, at_ms, tz_name, utc_offset_s, device_id) "
                         "VALUES (?,?,?,?,?) ON CONFLICT(ring_id, at_ms) DO NOTHING",
                         [(1, 5, "Europe/Lisbon", 0, "d"), (1, 5, "Not/AZone", 19800, "d")])
        conn.executemany("INSERT INTO ring_phone_anchor (ring_id, batch_pk, ring_ms, unix_ms) VALUES (?,?,?,?) "
                         "ON CONFLICT(ring_id, ring_ms, unix_ms) DO NOTHING", [(1, 1, 10, 20), (1, 2, 10, 20)])
        conn.execute("COMMIT")
        assert conn.execute("SELECT batch_pk, seq FROM ring_record WHERE body = x'0102' AND ring_id = 1").fetchall() \
            == [(1, 0)]
        assert conn.execute("SELECT tz_name FROM ring_timezone").fetchall() == [("Europe/Lisbon",)]
        assert conn.execute("SELECT COUNT(*) FROM ring_phone_anchor").fetchone() == (1,)
    finally:
        conn.close()


def test_ring_ids_are_never_reused(ring_env):
    from backend.src.ring import db

    conn = db.connect()
    try:
        for serial in ("AAA1", "BBB2"):
            conn.execute("INSERT INTO ring_device (serial, created_at_ms) VALUES (?, 1)", (serial,))
        conn.execute("DELETE FROM ring_device WHERE serial = 'BBB2'")
        conn.execute("INSERT INTO ring_device (serial, created_at_ms) VALUES ('CCC3', 1)")
        assert conn.execute("SELECT serial, id FROM ring_device ORDER BY id").fetchall() == [("AAA1", 1), ("CCC3", 3)]
    finally:
        conn.close()


# --- ring.db -------------------------------------------------------------------------------------

def test_connect(ring_env):
    from backend.src import database
    from backend.src.ring import db

    conn = db.connect()
    try:
        assert conn.isolation_level is None
        assert conn.execute("PRAGMA busy_timeout").fetchone() == (30000,)
        assert os.path.realpath(conn.execute("PRAGMA database_list").fetchone()[2]) == \
            os.path.realpath(database.DB_PATH)
    finally:
        conn.close()


@pytest.mark.parametrize("value", [
    datetime(2027, 1, 15, 21, 30), datetime(2027, 1, 15, 21, 30, 5, 7), datetime(2027, 12, 31, 23, 59, 59, 999999),
    datetime(1999, 2, 3, 4, 5, 6, 123456),
])
def test_sql_datetime_is_sqlalchemys_text(value):
    from backend.src.ring.db import sql_datetime

    dialect = sqlite_dialect.dialect()
    process = HeartRate.__table__.c.timestamp.type.dialect_impl(dialect).bind_processor(dialect)
    assert sql_datetime(value) == process(value)


def test_sql_datetime_refuses_what_is_not_naive_local():
    from backend.src.ring.db import sql_datetime

    assert sql_datetime(datetime(2027, 1, 15, 21, 30)) == "2027-01-15 21:30:00.000000"
    with pytest.raises(ValueError):
        sql_datetime(datetime(2027, 1, 15, 21, 30, tzinfo=timezone.utc))
    for year in (999, 1):  # strftime gives '999-…', SQLAlchemy stores '0999-…'
        with pytest.raises(ValueError):
            sql_datetime(datetime(year, 1, 2, 3, 4, 5))
    assert sql_datetime(datetime(1000, 1, 2, 3, 4, 5)) == "1000-01-02 03:04:05.000000"
    with pytest.raises(TypeError):
        sql_datetime(date(2027, 1, 15))
    with pytest.raises(TypeError):
        sql_datetime("2027-01-15 21:30:00")


_T = datetime(2031, 5, 6, 7, 8, 9)  # far from any synthetic data


def _raw_heart_rate(stamp_text, ring_id=1):
    from backend.src.ring import db

    conn = db.connect()
    try:
        conn.execute("BEGIN IMMEDIATE")
        try:
            conn.execute("INSERT INTO heart_rate (timestamp, bpm, source, ring_id) VALUES (?, 61, 'ring', ?)",
                         (stamp_text, ring_id))
        except BaseException:
            conn.execute("ROLLBACK")
            raise
        conn.execute("COMMIT")
    finally:
        conn.close()


def _sqlalchemy_heart_rate(stamp):
    from backend.src.database import engine

    with engine.begin() as conn:
        conn.execute(insert(HeartRate).values(timestamp=stamp, bpm=70, source="export"))


def _heart_rate_rows_2031():
    from backend.src.database import engine

    with engine.begin() as conn:
        rows = conn.execute(text("SELECT timestamp, ring_id FROM heart_rate WHERE timestamp >= '2031' "
                                 "ORDER BY timestamp")).all()
        conn.execute(text("DELETE FROM heart_rate WHERE timestamp >= '2031'"))
    return [tuple(r) for r in rows]


def test_sql_datetime_rows_conflict_with_sqlalchemy_rows_in_both_orders(ring_env):
    from backend.src.ring.db import sql_datetime

    try:
        # ring.db first, then SQLAlchemy at the same naive time: the primary key refuses the second.
        _raw_heart_rate(sql_datetime(_T))
        with pytest.raises(IntegrityError):
            _sqlalchemy_heart_rate(_T)
        assert _heart_rate_rows_2031() == [("2031-05-06 07:08:09.000000", 1)]

        # SQLAlchemy first, then ring.db.
        _sqlalchemy_heart_rate(_T)
        import sqlite3

        with pytest.raises(sqlite3.IntegrityError):
            _raw_heart_rate(sql_datetime(_T))
        assert _heart_rate_rows_2031() == [("2031-05-06 07:08:09.000000", None)]
    finally:
        _heart_rate_rows_2031()


def test_bare_text_does_not_conflict_which_is_why_sql_datetime_exists(ring_env):
    try:
        _sqlalchemy_heart_rate(_T)
        _raw_heart_rate(_T.strftime("%Y-%m-%d %H:%M:%S"))  # no fraction: a different key for the same time
        assert _heart_rate_rows_2031() == [("2031-05-06 07:08:09", 1), ("2031-05-06 07:08:09.000000", None)]
    finally:
        _heart_rate_rows_2031()


def test_is_lock_error(ring_env):
    import sqlite3

    from backend.src import database
    from backend.src.ring import db

    holder = db.connect()
    other = sqlite3.connect(database.DB_PATH, timeout=0, isolation_level=None)
    try:
        holder.execute("BEGIN IMMEDIATE")
        with pytest.raises(sqlite3.OperationalError) as locked:
            other.execute("BEGIN IMMEDIATE")
        holder.execute("ROLLBACK")
        with pytest.raises(sqlite3.OperationalError) as missing:
            other.execute("SELECT * FROM no_such_table")
    finally:
        holder.close()
        other.close()
    assert db.is_lock_error(locked.value)
    assert not db.is_lock_error(missing.value)

    busy = sqlite3.OperationalError("database is busy")
    assert db.is_lock_error(busy)
    snapshot = sqlite3.OperationalError("unrelated text")
    snapshot.sqlite_errorcode = 517  # SQLITE_BUSY_SNAPSHOT, an extended code of SQLITE_BUSY
    assert db.is_lock_error(snapshot)
    assert not db.is_lock_error(sqlite3.IntegrityError("database is locked"))
    assert not db.is_lock_error(ValueError("database is locked"))
    assert not db.is_lock_error(sqlite3.OperationalError("disk I/O error"))
    # A real error carries its result code, and the code decides, not words in the message.
    conn = db.connect()
    try:
        with pytest.raises(sqlite3.OperationalError) as no_column:
            conn.execute("SELECT busy FROM ring_device")
    finally:
        conn.close()
    assert "busy" in str(no_column.value) and no_column.value.sqlite_errorcode == 1
    assert not db.is_lock_error(no_column.value)
    coded = sqlite3.OperationalError("database is locked")
    coded.sqlite_errorcode = 1  # SQLITE_ERROR
    assert not db.is_lock_error(coded)
    assert locked.value.sqlite_errorcode == 5  # the real lock error above was decided by its code

    import sqlalchemy.exc

    assert db.is_lock_error(sqlalchemy.exc.OperationalError("BEGIN", {}, locked.value))
    assert not db.is_lock_error(sqlalchemy.exc.OperationalError("SELECT", {}, missing.value))
    assert not db.is_lock_error(sqlalchemy.exc.IntegrityError("INSERT", {}, sqlite3.IntegrityError("x")))


# --- ring.role -----------------------------------------------------------------------------------

def _marker(ring_env):
    return Path(ring_env.data_dir) / "instance_role"


def test_ring_env_sets_live_and_set_role_changes_it(ring_env):
    from backend.src.ring.role import read_role

    assert read_role() == "live"
    ring_env.set_role("scratch")
    assert read_role() == "scratch"  # read on every call, no cache
    ring_env.set_role(None)
    assert read_role() is None
    assert not _marker(ring_env).exists()


@pytest.mark.parametrize("content, expected", [
    (b"live", "live"), (b"scratch", "scratch"), (b"live\n", "live"), (b"  scratch \n\t", "scratch"),
    (b"\r\nlive\r\n\r\n", "live"),
])
def test_read_role_valid_and_padded(ring_env, content, expected):
    from backend.src.ring.role import read_role

    _marker(ring_env).write_bytes(content)
    assert read_role() == expected


@pytest.mark.parametrize("content", [
    b"", b"\n", b"LIVE", b"Live", b"liv", b"lives", b"live scratch", b"live\nscratch", b"\x00live", b"l\xc3\xafve",
    b"\xef\xbb\xbflive", b" " * 70 + b"live", b"live" + b" " * 70,  # over 64 bytes: malformed, even if it strips
])
def test_read_role_malformed_is_no_marker_and_logged(ring_env, caplog, content):
    from backend.src.ring.role import read_role

    _marker(ring_env).write_bytes(content)
    with caplog.at_level(logging.WARNING, logger="RingRole"):
        assert read_role() is None
    assert "malformed" in caplog.text


def test_read_role_unreadable_marker(ring_env, caplog):
    from backend.src.ring.role import read_role

    ring_env.set_role(None)
    _marker(ring_env).mkdir()
    try:
        with caplog.at_level(logging.WARNING, logger="RingRole"):
            assert read_role() is None
        assert "could not be read" in caplog.text
    finally:
        _marker(ring_env).rmdir()


@pytest.mark.parametrize("kind", ["dangling", "fifo"])
def test_read_role_of_a_dangling_link_or_fifo_is_no_marker_at_once(ring_env, caplog, kind):
    """Final audit gap-g1-1: a FIFO at the marker froze every ring request; now it reads as no marker at once."""
    from conftest import call_without_blocking, plant_special_file

    from backend.src.ring.role import read_role

    plant_special_file(_marker(ring_env), kind)
    try:
        with caplog.at_level(logging.WARNING, logger="RingRole"):
            assert call_without_blocking(read_role, str(_marker(ring_env))) == ("returned", None)
        assert "could not be read" in caplog.text
    finally:
        os.remove(_marker(ring_env))


def test_read_role_missing(ring_env, caplog):
    from backend.src.ring.role import read_role

    ring_env.set_role(None)
    with caplog.at_level(logging.WARNING, logger="RingRole"):
        assert read_role() is None
    assert caplog.text == ""


def test_write_role_writes_once_and_refuses_a_change(ring_env):
    from backend.src.ring.role import RoleError, read_role, write_role

    ring_env.set_role(None)
    write_role("scratch")
    assert read_role() == "scratch"
    assert _marker(ring_env).read_bytes() == b"scratch\n"
    if os.name == "posix":
        assert stat.S_IMODE(_marker(ring_env).stat().st_mode) == 0o600
    write_role("scratch")  # the same role again: nothing to do
    with pytest.raises(RoleError):
        write_role("live")
    assert _marker(ring_env).read_bytes() == b"scratch\n"
    assert [p.name for p in Path(ring_env.data_dir).iterdir() if p.name.endswith(".tmp")] == []


def test_write_role_keeps_a_padded_marker_of_the_same_role(ring_env):
    from backend.src.ring.role import RoleError, write_role

    _marker(ring_env).write_bytes(b"  live \n")
    write_role("live")
    assert _marker(ring_env).read_bytes() == b"  live \n"
    with pytest.raises(RoleError):
        write_role("scratch")


def test_write_role_refuses_over_a_malformed_marker(ring_env):
    from backend.src.ring.role import RoleError, write_role

    _marker(ring_env).write_bytes(b"LIVE")
    for role in ("live", "scratch"):
        with pytest.raises(RoleError):
            write_role(role)
    assert _marker(ring_env).read_bytes() == b"LIVE"


def test_write_role_two_threads_exactly_one_wins(ring_env):
    from backend.src.ring.role import RoleError, read_role, write_role

    for attempt in range(100):
        ring_env.set_role(None)
        barrier = threading.Barrier(2)
        outcomes = {}

        def write(role):
            barrier.wait()
            try:
                write_role(role)
                outcomes[role] = "ok"
            except RoleError:
                outcomes[role] = "refused"

        threads = [threading.Thread(target=write, args=(role,)) for role in ("live", "scratch")]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(timeout=30)
        winners = [role for role, outcome in outcomes.items() if outcome == "ok"]
        assert len(outcomes) == 2 and len(winners) == 1, (attempt, outcomes)
        assert read_role() == winners[0], (attempt, outcomes)
        assert _marker(ring_env).read_bytes() == f"{winners[0]}\n".encode(), attempt
    assert [p.name for p in Path(ring_env.data_dir).iterdir() if p.name.endswith(".tmp")] == []


@pytest.mark.parametrize("role", ["LIVE", "", "live\n", "test", None])
def test_write_role_refuses_an_unknown_role(ring_env, role):
    from backend.src.ring.role import write_role

    ring_env.set_role(None)
    with pytest.raises(ValueError):
        write_role(role)
    assert not _marker(ring_env).exists()


_LOCK_SCRIPT = (
    "import sys\n"
    "from backend.src.ring import role\n"
    "role.take_server_lock()\n"
    "print('locked', flush=True)\n"
    "sys.stdin.readline()\n"
)


def _lock_process(data_dir, stdin):
    env = dict(os.environ, CRACKED_OURA_DATA_DIR=str(data_dir))
    return subprocess.Popen([sys.executable, "-c", _LOCK_SCRIPT], cwd=str(REPO_ROOT), env=env, stdin=stdin,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


@pytest.mark.skipif(os.name != "posix", reason="flock")
def test_take_server_lock_second_process_exits(tmp_path):
    first = _lock_process(tmp_path, subprocess.PIPE)
    try:
        assert first.stdout.readline() == "locked\n"
        second = _lock_process(tmp_path, subprocess.DEVNULL)
        out, err = second.communicate(timeout=60)
        assert second.returncode == 1
        assert out == ""
        assert "Another Cracked Oura server" in err and str(tmp_path) in err
    finally:
        first.communicate(input="\n", timeout=60)
    assert first.returncode == 0
    assert stat.S_IMODE((tmp_path / "server.lock").stat().st_mode) == 0o600
    # Released when the holder exits.
    third = _lock_process(tmp_path, subprocess.PIPE)
    out, _ = third.communicate(input="\n", timeout=60)
    assert third.returncode == 0 and out == "locked\n"


@pytest.mark.parametrize("error, message", [
    (BlockingIOError(errno.EWOULDBLOCK, "held"), "Another Cracked Oura server"),
    (OSError(errno.ENOLCK, "no locks"), "Cannot lock"),
])
def test_take_server_lock_failure_messages(ring_env, monkeypatch, tmp_path, error, message):
    from backend.src import database
    from backend.src.ring import role

    def fail(handle):
        raise error

    monkeypatch.setattr(database, "BASE_DIR", tmp_path)
    monkeypatch.setattr(role, "_lock_exclusive", fail)
    held = list(role._held)
    with pytest.raises(SystemExit) as exit_info:
        role.take_server_lock()
    assert message in str(exit_info.value.code)
    assert role._held == held


def test_take_server_lock_cannot_open(ring_env, monkeypatch, tmp_path):
    from backend.src import database
    from backend.src.ring import role

    (tmp_path / "server.lock").mkdir()
    monkeypatch.setattr(database, "BASE_DIR", tmp_path)
    with pytest.raises(SystemExit) as exit_info:
        role.take_server_lock()
    assert "Cannot open the server lock" in str(exit_info.value.code)


# --- ring.intervals ------------------------------------------------------------------------------

def _add_rings(ring_env):
    """B registered first; A ended; C only authorised. cutover_at and end_at written as ring code writes them."""
    from backend.src.ring import db
    from backend.src.ring.db import sql_datetime

    conn = db.connect()
    try:
        conn.execute("BEGIN IMMEDIATE")
        conn.execute("INSERT INTO ring_device (serial, created_at_ms, cutover_utc_ms, cutover_at) VALUES (?, ?, ?, ?)",
                     ("BBB2", 5, 6000, sql_datetime(datetime(2027, 3, 2, 9, 0))))
        conn.execute("INSERT INTO ring_device (serial, created_at_ms, cutover_utc_ms, cutover_at, end_utc_ms, end_at) "
                     "VALUES (?, ?, ?, ?, ?, ?)", ("AAA1", 1, 1000, sql_datetime(datetime(2027, 1, 15, 21, 30)), 5000,
                                                   sql_datetime(datetime(2027, 3, 1, 8, 0, 0, 500))))
        conn.execute("INSERT INTO ring_device (serial, created_at_ms) VALUES ('CCC3', 7)")
        conn.execute("COMMIT")
    finally:
        conn.close()


def test_intervals_with_no_rings(ring_env):
    from backend.src.database import engine
    from backend.src.ring import intervals

    with engine.connect() as conn:
        assert intervals.intervals(conn) == []
        assert intervals.first_cutover_local(conn) is None
        assert intervals.era_boundaries(conn) == []


def test_intervals(ring_env):
    from backend.src.database import engine
    from backend.src.ring import intervals
    from backend.src.ring.intervals import Interval

    _add_rings(ring_env)
    with engine.connect() as conn:
        found = intervals.intervals(conn)
        first = intervals.first_cutover_local(conn)
        boundaries = intervals.era_boundaries(conn)
    assert found == [
        Interval(ring_id=2, serial="AAA1", start_utc_ms=1000, end_utc_ms=5000,
                 start_local=datetime(2027, 1, 15, 21, 30), end_local=datetime(2027, 3, 1, 8, 0, 0, 500)),
        Interval(ring_id=1, serial="BBB2", start_utc_ms=6000, end_utc_ms=None,
                 start_local=datetime(2027, 3, 2, 9, 0), end_local=None),
    ]
    assert type(first) is datetime and first == datetime(2027, 1, 15, 21, 30)
    assert boundaries == [date(2027, 1, 15), date(2027, 3, 1), date(2027, 3, 2)]
    with pytest.raises(dataclasses.FrozenInstanceError):
        found[0].end_utc_ms = None
    with Session(engine) as session:  # a Session works as well as a Connection
        assert intervals.intervals(session) == found
        assert session.query(RingDevice).count() == 3


def test_ring_interval(ring_env):
    from backend.src.database import engine
    from backend.src.ring import db, intervals

    _add_rings(ring_env)  # ring 1 BBB2 open, ring 2 AAA1 closed, ring 3 CCC3 without a cutover
    conn = db.connect()
    try:
        assert intervals.ring_interval(conn, 99) is None  # no row
        assert intervals.ring_interval(conn, 3) is None  # no cutover
        assert intervals.ring_interval(conn, 1) == (6000, None)  # open
        assert intervals.ring_interval(conn, 2) == (1000, 5000)  # closed
        assert not conn.in_transaction
        # The same definition as intervals(), through the other kind of connection.
        with engine.connect() as sa_conn:
            for found in intervals.intervals(sa_conn):
                assert intervals.ring_interval(conn, found.ring_id) == (found.start_utc_ms, found.end_utc_ms)
    finally:
        conn.close()


def test_ring_interval_inside_begin_immediate(ring_env):
    import sqlite3

    from backend.src import database
    from backend.src.ring import db, intervals

    _add_rings(ring_env)
    conn = db.connect()
    try:
        conn.execute("BEGIN IMMEDIATE")
        conn.execute("UPDATE ring_device SET end_utc_ms = 7000 WHERE id = 1")
        assert intervals.ring_interval(conn, 1) == (6000, 7000)  # the transaction's own view
        assert conn.in_transaction  # not committed or rolled back by the call
        conn.execute("ROLLBACK")
        assert intervals.ring_interval(conn, 1) == (6000, None)
    finally:
        conn.close()
    # Also on a connection with Python's default transaction handling: the call opens no transaction.
    plain = sqlite3.connect(database.DB_PATH)
    try:
        assert intervals.ring_interval(plain, 2) == (1000, 5000)
        assert not plain.in_transaction
    finally:
        plain.close()


def test_era_boundaries_keep_every_date(ring_env):
    from backend.src.database import engine
    from backend.src.ring import intervals

    with Session(engine) as session:
        session.add(RingDevice(serial="AAA1", created_at_ms=1, cutover_utc_ms=1, cutover_at=datetime(2027, 1, 1, 9),
                               end_utc_ms=2, end_at=datetime(2027, 2, 1, 7)))
        session.add(RingDevice(serial="BBB2", created_at_ms=1, cutover_utc_ms=3, cutover_at=datetime(2027, 2, 1, 22)))
        session.commit()
    with engine.connect() as conn:
        assert intervals.era_boundaries(conn) == [date(2027, 1, 1), date(2027, 2, 1), date(2027, 2, 1)]
        assert intervals.first_cutover_local(conn) == datetime(2027, 1, 1, 9)


def test_era_index():
    from backend.src.ring.intervals import era_index

    cutover = date(2027, 1, 15)
    assert era_index([], cutover) == 0
    assert era_index([cutover], date(2027, 1, 14)) == 0
    assert era_index([cutover], cutover) == 0  # the boundary day is the old source's
    assert era_index([cutover], cutover + timedelta(days=1)) == 1  # the day after starts the new era
    end = date(2027, 3, 1)
    assert era_index([cutover, end], end) == 1
    assert era_index([cutover, end], end + timedelta(days=1)) == 2  # back to Oura: another era
    assert era_index([end, cutover], date(2027, 2, 1)) == 1  # order of the input does not matter


# --- ring.errors ---------------------------------------------------------------------------------

def test_ring_error_every_code():
    import json

    from backend.src.ring.errors import ERRORS, RETRY_AFTER_CODES, ring_error

    assert RETRY_AFTER_CODES == {"rate", "byte_budget", "busy"}
    for code, (status, detail) in ERRORS.items():
        retry_after = 30 if code in RETRY_AFTER_CODES else None
        response = ring_error(status, code, retry_after)
        assert response.status_code == status
        assert json.loads(response.body) == {"detail": detail, "code": code}
        assert response.headers.get("retry-after") == (None if retry_after is None else "30")
        assert response.headers["content-type"] == "application/json"
    assert {code: s for code, (s, _) in ERRORS.items()} == {
        "bad_container": 400, "bad_header": 400, "bad_record": 400, "bad_body": 400, "no_credentials": 401,
        "bad_token": 401, "scope": 403, "ring_not_authorised": 403, "ring_not_registered": 403,
        "synthetic_serial": 403, "role_mismatch": 403, "unknown_ring": 404, "not_found": 404, "batch_conflict": 409,
        "key_exists": 409, "key_mismatch": 409, "another_ring_active": 409, "not_repair_device": 409,
        "reset_not_allowed": 409, "dashboard_not_granted": 409, "length_required": 411,
        "too_large": 413, "bad_media_type": 415, "rate": 429, "byte_budget": 429, "busy": 503, "role_not_set": 503,
        "disk_low": 507,
    }


@pytest.mark.parametrize("args", [
    (400, "no_such_code", None), (500, "bad_header", None), (429, "rate", None), (429, "byte_budget", None),
    (400, "bad_header", 30), (503, "role_not_set", 30),
    (429, "rate", -1), (429, "rate", True), (429, "rate", 1.5), (429, "rate", "30"),
])
def test_ring_error_refuses_what_is_not_in_the_table(args):
    from backend.src.ring.errors import RingError, ring_error

    with pytest.raises(ValueError):
        ring_error(*args)
    with pytest.raises(ValueError):
        RingError(*args)


def test_ring_error_exception():
    from backend.src.ring.errors import RingError

    err = RingError(503, "busy", 30)
    assert (err.status, err.code, err.retry_after) == (503, "busy", 30)
    plain = RingError(409, "another_ring_active")
    assert plain.retry_after is None and isinstance(plain, Exception)


def test_busy_always_carries_retry_after_30():
    from backend.src.ring.errors import RingError, ring_error

    assert RingError(503, "busy").retry_after == 30
    assert ring_error(503, "busy").headers["retry-after"] == "30"
    assert ring_error(503, "busy", 5).headers["retry-after"] == "5"


# --- datalock ------------------------------------------------------------------------------------

def test_data_write_lock():
    from backend.src import datalock
    from backend.src.datalock import data_write_lock

    assert isinstance(data_write_lock, type(threading.Lock()))
    assert datalock.data_write_lock is data_write_lock
    assert not data_write_lock.locked()


# --- the ring_env fixture ------------------------------------------------------------------------

def test_ring_env_clears_ring_state_and_keeps_export_rows(ring_env, monkeypatch):
    import conftest

    from backend.src.database import engine

    ring_files = ("ring_keys.json", "ring_devices.json", "backup_status.json", "instance_role")
    cached_modules = ("backend.src.ring.devices", "backend.src.ring.keys")
    resets = []
    for name in cached_modules:
        module = type(sys)(name)
        module._reset_for_tests = lambda name=name: resets.append(name)
        monkeypatch.setitem(sys.modules, name, module)
    with engine.begin() as conn:
        for table, columns in (
            ("ring_device", "(serial, created_at_ms) VALUES ('AAA1', 1)"),
            ("ring_upload_batch", "(batch_id, device_id, ring_id, session_id, session_seq, final, captured_at_ms, "
                                  "received_at_ms, record_count, new_count, body_sha256, cursor_start_ms, "
                                  "cursor_end_ms, header) "
                                  "VALUES ('b', 'd', 1, 's', 0, 1, 0, 0, 0, 0, 'h', 0, 0, '{}')"),
            ("ring_record", "(ring_id, tag, ring_ms, body, ctl, flags, batch_pk, seq) "
                            "VALUES (1, 1, 1, x'00', 0, 3, 1, 0)"),
            ("ring_phone_anchor", "(ring_id, batch_pk, ring_ms, unix_ms) VALUES (1, 1, 1, 1)"),
            ("ring_timezone", "(ring_id, at_ms, tz_name, utc_offset_s, device_id) VALUES (1, 1, 'UTC', 0, 'd')"),
            ("ring_decode_state", "(ring_id, decoder_version, pending) VALUES (1, 0, 1)"),
            ("ring_decode_error", "(record_id, decoder_version, error) VALUES (1, 1, 'LayoutError')"),
        ):
            conn.execute(text(f"INSERT INTO {table} {columns}"))
        conn.execute(text("INSERT INTO heart_rate VALUES ('2031-01-01 00:00:00.000000', 60, 'ring', 1), "
                          "('2031-01-01 00:00:01.000000', 61, 'export', NULL)"))
        conn.execute(text("INSERT INTO temperature VALUES ('2031-01-01 00:00:00.000000', 34.0, 1), "
                          "('2031-01-01 00:00:01.000000', 34.1, NULL)"))
        conn.execute(text("INSERT INTO ring_battery VALUES ('2031-01-01 00:00:00.000000', 50, 0, 0, 1), "
                          "('2031-01-01 00:00:01.000000', 51, 0, 0, NULL)"))
        for session_id in ("ring-AAA1-1924992000", "ring-", "RING-AAA1-1", "Ring-AAA1-1", "ringAAA1", "xring-1"):
            conn.execute(text("INSERT INTO sleep_session (id, day) VALUES (:id, '2031-01-01')"), {"id": session_id})
    for name in ring_files:
        Path(ring_env.data_dir, name).write_text("{}")
    try:
        conftest._clear_ring_state()

        with engine.connect() as conn:
            for table in RING_TABLES:
                assert conn.execute(text(f"SELECT COUNT(*) FROM {table}")).scalar() == 0, table
            for table in ("heart_rate", "temperature", "ring_battery"):
                assert conn.execute(text(f"SELECT timestamp, ring_id FROM {table} WHERE timestamp >= '2031'")).all() \
                    == [("2031-01-01 00:00:01.000000", None)], table
            kept = conn.execute(text("SELECT id FROM sleep_session WHERE day = '2031-01-01' ORDER BY id")).scalars()
            assert list(kept) == ["RING-AAA1-1", "Ring-AAA1-1", "ringAAA1", "xring-1"]
            conn.execute(text("INSERT INTO ring_device (serial, created_at_ms) VALUES ('BBB2', 1)"))
            assert conn.execute(text("SELECT id FROM ring_device")).scalar() == 1  # ids restart
            conn.rollback()
        assert [name for name in ring_files if Path(ring_env.data_dir, name).exists()] == []
        assert sorted(resets) == sorted(cached_modules)
    finally:
        with engine.begin() as conn:
            for table in ("heart_rate", "temperature", "ring_battery"):
                conn.execute(text(f"DELETE FROM {table} WHERE timestamp >= '2031'"))
            conn.execute(text("DELETE FROM sleep_session WHERE day = '2031-01-01'"))


def test_ring_env_cleans_up_on_leaving_and_after_an_error(ring_env):
    import conftest

    from backend.src.database import engine
    from backend.src.ring.role import read_role

    def plant(env):
        with engine.begin() as conn:
            conn.execute(text("INSERT INTO ring_device (serial, created_at_ms) VALUES ('AAA1', 1)"))
        Path(env.data_dir, "ring_keys.json").write_text("{}")
        env.set_role("scratch")

    def is_clean():
        with engine.connect() as conn:
            rows = conn.execute(text("SELECT COUNT(*) FROM ring_device")).scalar()
        return rows == 0 and not Path(ring_env.data_dir, "ring_keys.json").exists() and read_role() is None

    with conftest._ring_env_context() as env:
        assert read_role() == "live"
        plant(env)
    assert is_clean()
    with pytest.raises(ZeroDivisionError):
        with conftest._ring_env_context() as env:
            plant(env)
            1 / 0
    assert is_clean()


def _stand_in_database(monkeypatch, directory):
    """Points the database module at a populated database in `directory` (a temporary stand-in)."""
    from backend.src import database

    directory.mkdir()
    path = directory / "oura_database.db"
    engine = create_engine(f"sqlite:///{path}")
    run_migrations(engine)
    with engine.begin() as conn:
        conn.execute(text("INSERT INTO heart_rate VALUES ('2026-01-01 00:00:00.000000', 60, 'awake', NULL)"))
        conn.execute(text("INSERT INTO sleep (id, day) VALUES ('s1', '2026-01-01')"))
        conn.execute(text("INSERT INTO ring_device (serial, created_at_ms) VALUES ('AAA1', 1)"))
    monkeypatch.setattr(database, "BASE_DIR", directory)
    monkeypatch.setattr(database, "DB_PATH", str(path))
    monkeypatch.setattr(database, "engine", engine)
    return engine


def _counts(engine):
    with engine.connect() as conn:
        return [conn.execute(text(f"SELECT COUNT(*) FROM {table}")).scalar()
                for table in ("heart_rate", "sleep", "ring_device")]


def test_fixtures_refuse_a_database_outside_the_test_directory(ring_env, monkeypatch, tmp_path):
    import conftest

    engine = _stand_in_database(monkeypatch, tmp_path / "stand-in")
    with pytest.raises(RuntimeError):
        conftest._seed_test_database(tmp_path)  # seeded_db's set-up, before the import writes anything
    assert not (tmp_path / "export.zip").exists()
    with pytest.raises(RuntimeError):
        conftest._empty_data_tables()  # seeded_db's teardown
    with pytest.raises(RuntimeError):
        conftest._clear_ring_state()  # ring_env
    assert _counts(engine) == [1, 1, 1]

    # app: no schema work on another database (init_db would create and migrate tables).
    from backend.src import database

    empty = tmp_path / "empty"
    empty.mkdir()
    empty_engine = create_engine(f"sqlite:///{empty / 'oura_database.db'}")
    monkeypatch.setattr(database, "BASE_DIR", empty)
    monkeypatch.setattr(database, "DB_PATH", str(empty / "oura_database.db"))
    monkeypatch.setattr(database, "engine", empty_engine)
    with pytest.raises(RuntimeError):
        conftest._init_test_database()
    assert inspect(empty_engine).get_table_names() == []


def test_ring_env_refuses_a_database_outside_the_test_directory(ring_env, monkeypatch, tmp_path):
    import conftest

    from backend.src import database

    with database.engine.begin() as conn:
        conn.execute(text("INSERT INTO ring_device (serial, created_at_ms) VALUES ('AAA1', 1)"))
    ring_env.set_role("scratch")
    # A database in another directory, consistently configured (as a live one would be).
    monkeypatch.setattr(database, "BASE_DIR", tmp_path)
    monkeypatch.setattr(database, "DB_PATH", str(tmp_path / "oura_database.db"))
    with pytest.raises(RuntimeError):
        conftest._clear_ring_state()
    monkeypatch.undo()
    # The directory is right but the database file is elsewhere.
    monkeypatch.setattr(database, "DB_PATH", str(tmp_path / "oura_database.db"))
    with pytest.raises(RuntimeError):
        conftest._clear_ring_state()
    monkeypatch.undo()
    # Nothing was cleared.
    with database.engine.connect() as conn:
        assert conn.execute(text("SELECT serial FROM ring_device")).scalars().all() == ["AAA1"]
    assert Path(ring_env.data_dir, "instance_role").read_text() == "scratch\n"
