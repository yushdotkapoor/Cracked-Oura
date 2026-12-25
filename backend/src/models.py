from typing import Optional
from datetime import date, datetime
from sqlalchemy import (
    BigInteger, Boolean, Date, DateTime, Float, Index, Integer, JSON, LargeBinary, String, Text, UniqueConstraint,
)
from sqlalchemy.orm import DeclarativeBase, Mapped, mapped_column


class Base(DeclarativeBase):
    pass


# --- Daily Summaries ---

class Sleep(Base):
    __tablename__ = "sleep"

    id: Mapped[str] = mapped_column(String, primary_key=True)
    day: Mapped[date] = mapped_column(Date, unique=True, index=True)
    score: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    contributors: Mapped[Optional[dict]] = mapped_column(JSON, nullable=True)

    # Additional Metrics
    optimal_bedtime: Mapped[Optional[dict]] = mapped_column(JSON, nullable=True)
    recommendation: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    status: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    average_spo2: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    breathing_disturbance_index: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)


class Activity(Base):
    __tablename__ = "activity"

    id: Mapped[str] = mapped_column(String, primary_key=True)
    day: Mapped[date] = mapped_column(Date, unique=True, index=True)
    score: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    steps: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    total_calories: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    active_calories: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    average_met: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    equivalent_walking_distance: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    contributors: Mapped[Optional[dict]] = mapped_column(JSON, nullable=True)

    # Detailed Data Sequences
    class_5_min: Mapped[Optional[dict]] = mapped_column(JSON, nullable=True)
    met: Mapped[Optional[dict]] = mapped_column(JSON, nullable=True)
    stress: Mapped[Optional[dict]] = mapped_column(JSON, nullable=True)

    # Activity Stats
    high_activity_met_minutes: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    high_activity_time: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    inactivity_alerts: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    low_activity_met_minutes: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    low_activity_time: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    medium_activity_met_minutes: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    medium_activity_time: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    meters_to_target: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    non_wear_time: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    resting_time: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    sedentary_met_minutes: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    sedentary_time: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    target_calories: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    target_meters: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)


class Readiness(Base):
    __tablename__ = "readiness"

    id: Mapped[str] = mapped_column(String, primary_key=True)
    day: Mapped[date] = mapped_column(Date, unique=True, index=True)
    score: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    temperature_deviation: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    temperature_trend_deviation: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    contributors: Mapped[Optional[dict]] = mapped_column(JSON, nullable=True)

    # Additional Metrics
    stress_high: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    recovery_high: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    day_summary: Mapped[Optional[str]] = mapped_column(Text, nullable=True)


class Resilience(Base):
    __tablename__ = "resilience"

    id: Mapped[str] = mapped_column(String, primary_key=True)
    day: Mapped[date] = mapped_column(Date, unique=True, index=True)
    level: Mapped[Optional[str]] = mapped_column(String, nullable=True)

    # Flattened contributors
    sleep_recovery: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    daytime_recovery: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    stress: Mapped[Optional[float]] = mapped_column(Float, nullable=True)


# --- Sessions & Detailed Data ---

class SleepSession(Base):
    __tablename__ = "sleep_session"

    id: Mapped[str] = mapped_column(String, primary_key=True)
    day: Mapped[date] = mapped_column(Date, index=True)
    start_time: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)
    end_time: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)
    type: Mapped[Optional[str]] = mapped_column(String, nullable=True)  # e.g., 'sleep', 'nap'
    efficiency: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    latency: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    total_sleep_duration: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    deep_sleep_duration: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    rem_sleep_duration: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    light_sleep_duration: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    awake_time: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    average_heart_rate: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    average_hrv: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)

    # Sequence fields (JSON)
    sleep_phase_5_min: Mapped[Optional[dict]] = mapped_column(JSON, nullable=True)
    sleep_phase_30_sec: Mapped[Optional[dict]] = mapped_column(JSON, nullable=True)
    movement_30_sec: Mapped[Optional[dict]] = mapped_column(JSON, nullable=True)
    hr_data: Mapped[Optional[dict]] = mapped_column(JSON, nullable=True)
    hrv_data: Mapped[Optional[dict]] = mapped_column(JSON, nullable=True)
    readiness: Mapped[Optional[dict]] = mapped_column(JSON, nullable=True)

    # Detailed Metrics
    average_breath: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    bedtime_end: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)
    bedtime_start: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)
    lowest_heart_rate: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    low_battery_alert: Mapped[Optional[bool]] = mapped_column(Boolean, nullable=True)
    period: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    restless_periods: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    sleep_algorithm_version: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    sleep_score_delta: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    readiness_score_delta: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    time_in_bed: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)


class Workout(Base):
    __tablename__ = "workout"

    id: Mapped[str] = mapped_column(String, primary_key=True)
    day: Mapped[date] = mapped_column(Date, index=True)
    start_time: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)
    end_time: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)
    activity: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    calories: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    distance: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    intensity: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    label: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    source: Mapped[Optional[str]] = mapped_column(String, nullable=True)


class Meditation(Base):
    __tablename__ = "meditation"

    id: Mapped[str] = mapped_column(String, primary_key=True)
    day: Mapped[date] = mapped_column(Date, index=True)
    start_time: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)
    end_time: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)
    type: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    mood: Mapped[Optional[str]] = mapped_column(String, nullable=True)


# --- High Frequency Data ---

class HeartRate(Base):
    __tablename__ = "heart_rate"

    timestamp: Mapped[datetime] = mapped_column(DateTime, primary_key=True)
    bpm: Mapped[int] = mapped_column(Integer)
    source: Mapped[str] = mapped_column(String)
    # The ring_device.id whose decoder wrote the row; null for rows from an Oura export.
    ring_id: Mapped[Optional[int]] = mapped_column(Integer, nullable=True, default=None)


class Temperature(Base):
    __tablename__ = "temperature"

    timestamp: Mapped[datetime] = mapped_column(DateTime, primary_key=True)
    skin_temp: Mapped[float] = mapped_column(Float)
    ring_id: Mapped[Optional[int]] = mapped_column(Integer, nullable=True, default=None)  # as heart_rate


class RingActivity5Min(Base):
    """One UTC-aligned 5-min bin of ring wear and motion (own-scores design 3.8); written by the ring decoder only."""
    __tablename__ = "ring_activity_5min"

    timestamp: Mapped[datetime] = mapped_column(DateTime, primary_key=True)  # local start of the bin
    worn_min: Mapped[int] = mapped_column(Integer)       # 0-5 worn minutes
    moving_slots: Mapped[int] = mapped_column(Integer)   # 0-10 0x47 slots with motion >= 1 s
    known_slots: Mapped[int] = mapped_column(Integer)    # 0-10 0x47 slots with a record
    worn_mask: Mapped[int] = mapped_column(Integer)      # bit i: minute i of the bin is worn
    # Bit k: 30-s slot k of the bin has a 0x47 record / one with >= 15 s. Active minutes are decided on read.
    known_mask: Mapped[int] = mapped_column(Integer)
    motion15_mask: Mapped[int] = mapped_column(Integer)
    ring_id: Mapped[int] = mapped_column(Integer, nullable=False)


class RingMet5Min(Base):
    """One UTC-aligned 5-min bin of the ring's per-minute MET (0x50, METRICS-2); written by the ring decoder only."""
    __tablename__ = "ring_met_5min"

    timestamp: Mapped[datetime] = mapped_column(DateTime, primary_key=True)  # local start of the bin
    # MET x 10 of minutes 0 to 4 of the bin; null = the ring sent no value for that minute.
    met0_x10: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    met1_x10: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    met2_x10: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    met3_x10: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    met4_x10: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    ring_id: Mapped[int] = mapped_column(Integer, nullable=False)


class RingBattery(Base):
    __tablename__ = "ring_battery"

    timestamp: Mapped[datetime] = mapped_column(DateTime, primary_key=True)
    level: Mapped[int] = mapped_column(Integer)
    charging: Mapped[bool] = mapped_column(Boolean)
    in_charger: Mapped[bool] = mapped_column(Boolean)
    ring_id: Mapped[Optional[int]] = mapped_column(Integer, nullable=True, default=None)  # as heart_rate


# --- Apple Health (HEALTH-1) ---
#
# What the owner's phone read from Apple Health (health.py writes them, nothing else does). Tables of their own: no score,
# insight or check reads them, and Oura's own steps and workouts are never overwritten.

class HealthSteps(Base):
    __tablename__ = "health_steps"

    day: Mapped[date] = mapped_column(Date, primary_key=True)
    # The whole day's count; null while only a part of the day was sent, whose count is so_far then.
    steps: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    so_far: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)


class HealthWorkout(Base):
    __tablename__ = "health_workout"

    id: Mapped[str] = mapped_column(String, primary_key=True)  # Apple Health's own id of the workout
    day: Mapped[date] = mapped_column(Date, index=True)  # the local day it started on
    start_time: Mapped[datetime] = mapped_column(DateTime)
    end_time: Mapped[datetime] = mapped_column(DateTime)
    activity: Mapped[str] = mapped_column(String)
    calories: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    distance: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)  # metres


# --- Metadata ---

class RingConfiguration(Base):
    __tablename__ = "ring_configuration"

    id: Mapped[str] = mapped_column(String, primary_key=True)
    firmware_version: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    size: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    color: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    hardware_type: Mapped[Optional[str]] = mapped_column(String, nullable=True)


class Tag(Base):
    __tablename__ = "tag"

    id: Mapped[str] = mapped_column(String, primary_key=True)
    start_time: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)
    end_time: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)
    tag_type_code: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    comment: Mapped[Optional[str]] = mapped_column(String, nullable=True)


class CardiovascularAge(Base):
    __tablename__ = "cardiovascular_age"

    id: Mapped[str] = mapped_column(String, primary_key=True)
    day: Mapped[date] = mapped_column(Date, unique=True, index=True)
    vascular_age: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)


# --- Ring upload (raw store and decoder bookkeeping) ---
#
# Instants are BigInteger Unix milliseconds named *_ms; DateTime columns hold naive local time in
# SQLAlchemy's text form, which raw sqlite3 writers produce with ring.db.sql_datetime. No foreign
# keys are declared, as in the rest of this file. Columns with a default also carry a server
# default, because ring code writes these tables through raw sqlite3 (ring.db), which never applies
# SQLAlchemy's Python-side defaults. ring_device, ring_upload_batch and ring_record use SQLite's
# AUTOINCREMENT, so an id is never handed out twice: ring_id on the reading tables, batch_pk and
# last_batch_pk all refer to these ids.


class RingDevice(Base):
    __tablename__ = "ring_device"
    __table_args__ = {"sqlite_autoincrement": True}

    id: Mapped[int] = mapped_column(Integer, primary_key=True, autoincrement=True)
    serial: Mapped[str] = mapped_column(String, nullable=False, unique=True, index=True)  # ^[A-Za-z0-9]{1,32}$
    hardware_id: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    firmware_version: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    bootloader_version: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    api_version: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    created_at_ms: Mapped[int] = mapped_column(BigInteger, nullable=False)  # server clock at authorisation
    registered_at_ms: Mapped[Optional[int]] = mapped_column(BigInteger, nullable=True)
    cutover_utc_ms: Mapped[Optional[int]] = mapped_column(BigInteger, nullable=True)  # start of the interval
    cutover_at: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)  # same instant, local
    # The cutover registration computed before the bound of the newest export reading moved it later
    # (amendment 3 C3-A4); null when the bound did not move it.
    cutover_clamped_from_ms: Mapped[Optional[int]] = mapped_column(BigInteger, nullable=True)
    end_utc_ms: Mapped[Optional[int]] = mapped_column(BigInteger, nullable=True)  # null = open interval
    end_at: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)  # same instant, local
    battery_percent: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    battery_at_ms: Mapped[Optional[int]] = mapped_column(BigInteger, nullable=True)
    # Amendment 29 section 7.1: the owner's permission for one controlled reset (`cli ring allow-reset`), the
    # reset record and the one device that may set the ring up again. Nullable without a default, so
    # run_migrations adds them to an existing table as they are. Device ids are those of ring_devices.json;
    # reset_device_id is "cli" for `cli ring mark-reset`.
    reset_allowed_until_ms: Mapped[Optional[int]] = mapped_column(BigInteger, nullable=True)
    reset_allowed_device_id: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    reset_allowed_to_device_id: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    reset_at_ms: Mapped[Optional[int]] = mapped_column(BigInteger, nullable=True)
    reset_device_id: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    repair_device_id: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    # PKG-7a, rule CLEAN: a time no later than the reset that last emptied the ring's buffer, in the reporting
    # phone's clock. Written by registration and `cli ring set-clean-before` only; never the cutover.
    clean_before_ms: Mapped[Optional[int]] = mapped_column(BigInteger, nullable=True)


class RingUploadBatch(Base):
    __tablename__ = "ring_upload_batch"
    __table_args__ = (
        Index("ix_ring_batch_ring", "ring_id", "id"),
        Index("ix_ring_batch_session", "session_id", "session_seq"),
        {"sqlite_autoincrement": True},
    )

    id: Mapped[int] = mapped_column(Integer, primary_key=True, autoincrement=True)  # server order of arrival
    batch_id: Mapped[str] = mapped_column(String(36), nullable=False, unique=True, index=True)
    device_id: Mapped[str] = mapped_column(String, nullable=False)  # the id in ring_devices.json
    ring_id: Mapped[int] = mapped_column(Integer, nullable=False)
    session_id: Mapped[str] = mapped_column(String(36), nullable=False)
    session_seq: Mapped[int] = mapped_column(Integer, nullable=False)
    final: Mapped[bool] = mapped_column(Boolean, nullable=False)
    captured_at_ms: Mapped[int] = mapped_column(BigInteger, nullable=False)  # client's clock; diagnosis only
    received_at_ms: Mapped[int] = mapped_column(BigInteger, nullable=False)  # server clock: the records' seen time
    record_count: Mapped[int] = mapped_column(Integer, nullable=False)
    new_count: Mapped[int] = mapped_column(Integer, nullable=False)
    max_ring_ms: Mapped[Optional[int]] = mapped_column(BigInteger, nullable=True)  # null when no records
    body_sha256: Mapped[str] = mapped_column(String(64), nullable=False)
    cursor_start_ms: Mapped[int] = mapped_column(BigInteger, nullable=False)  # diagnosis only
    cursor_end_ms: Mapped[int] = mapped_column(BigInteger, nullable=False)  # diagnosis only
    # The whole header. No default: a missing header fails, and none_as_null makes an explicit None fail
    # too (plain JSON would store the text 'null', which NOT NULL accepts).
    header: Mapped[dict] = mapped_column(JSON(none_as_null=True), nullable=False)


class RingRecord(Base):
    """The raw store. Rows are never updated and never deleted."""

    __tablename__ = "ring_record"
    __table_args__ = (
        UniqueConstraint("ring_id", "tag", "ring_ms", "body", name="uq_ring_record_identity"),
        Index("ix_ring_record_batch", "batch_pk", "seq"),
        {"sqlite_autoincrement": True},
    )

    id: Mapped[int] = mapped_column(Integer, primary_key=True, autoincrement=True)
    ring_id: Mapped[int] = mapped_column(Integer, nullable=False)
    tag: Mapped[int] = mapped_column(Integer, nullable=False)
    ring_ms: Mapped[int] = mapped_column(BigInteger, nullable=False)
    body: Mapped[bytes] = mapped_column(LargeBinary, nullable=False)
    ctl: Mapped[int] = mapped_column(Integer, nullable=False)
    flags: Mapped[int] = mapped_column(Integer, nullable=False)
    batch_pk: Mapped[int] = mapped_column(Integer, nullable=False)  # the batch that inserted it
    seq: Mapped[int] = mapped_column(Integer, nullable=False)  # index in that batch


class RingPhoneAnchor(Base):
    __tablename__ = "ring_phone_anchor"
    __table_args__ = (UniqueConstraint("ring_id", "ring_ms", "unix_ms", name="uq_ring_phone_anchor_identity"),)

    id: Mapped[int] = mapped_column(Integer, primary_key=True)
    ring_id: Mapped[int] = mapped_column(Integer, nullable=False)
    batch_pk: Mapped[int] = mapped_column(Integer, nullable=False)
    ring_ms: Mapped[int] = mapped_column(BigInteger, nullable=False)
    unix_ms: Mapped[int] = mapped_column(BigInteger, nullable=False)


class RingTimezone(Base):
    __tablename__ = "ring_timezone"
    __table_args__ = (UniqueConstraint("ring_id", "at_ms", name="uq_ring_timezone_at"),)

    id: Mapped[int] = mapped_column(Integer, primary_key=True)
    ring_id: Mapped[int] = mapped_column(Integer, nullable=False)
    at_ms: Mapped[int] = mapped_column(BigInteger, nullable=False)
    tz_name: Mapped[str] = mapped_column(String, nullable=False)  # as sent; may be unknown to the server
    utc_offset_s: Mapped[int] = mapped_column(Integer, nullable=False)
    device_id: Mapped[str] = mapped_column(String, nullable=False)
    batch_pk: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)


class RingDecodeState(Base):
    __tablename__ = "ring_decode_state"

    ring_id: Mapped[int] = mapped_column(Integer, primary_key=True, autoincrement=False)
    decoder_version: Mapped[int] = mapped_column(Integer, nullable=False)  # 0 = never decoded
    pending: Mapped[bool] = mapped_column(Boolean, nullable=False)
    last_batch_pk: Mapped[int] = mapped_column(Integer, nullable=False, default=0, server_default="0")
    redecode_from_ms: Mapped[Optional[int]] = mapped_column(BigInteger, nullable=True)
    fail_count: Mapped[int] = mapped_column(Integer, nullable=False, default=0, server_default="0")
    next_try_at_ms: Mapped[Optional[int]] = mapped_column(BigInteger, nullable=True)
    # chunk start date -> {"fails": int, "next_try_at_ms": int, "error": class name}
    failed_chunks: Mapped[dict] = mapped_column(JSON, nullable=False, default=dict, server_default="{}")
    last_run_at_ms: Mapped[Optional[int]] = mapped_column(BigInteger, nullable=True)
    last_ok_at_ms: Mapped[Optional[int]] = mapped_column(BigInteger, nullable=True)
    last_error: Mapped[Optional[str]] = mapped_column(Text, nullable=True)  # class name only, or "busy"
    undated_records: Mapped[int] = mapped_column(Integer, nullable=False, default=0, server_default="0")
    outside_interval_records: Mapped[int] = mapped_column(Integer, nullable=False, default=0, server_default="0")
    approx_dated_records: Mapped[int] = mapped_column(Integer, nullable=False, default=0, server_default="0")
    collided_rows: Mapped[int] = mapped_column(Integer, nullable=False, default=0, server_default="0")
    # chunk start date -> rows that chunk's last emission did not insert; collided_rows is always the sum of
    # its values, both written in the chunk's transaction (amendment 3 C3-D1, C3-F2)
    collided_by_chunk: Mapped[dict] = mapped_column(JSON, nullable=False, default=dict, server_default="{}")
    zone_data_version: Mapped[Optional[str]] = mapped_column(String, nullable=True)  # amendment 3 C3-F2
    # 0x76 bedtime records whose window bounds could not be dated (amendment 10 F-4) / that lie far from their
    # window (amendment 10 section P item 2, approved by the Project Agent): record counters like undated_records
    undated_windows: Mapped[int] = mapped_column(Integer, nullable=False, default=0, server_default="0")
    far_windows: Mapped[int] = mapped_column(Integer, nullable=False, default=0, server_default="0")
    # Re-decode requests made for this ring; it only grows, so a request that writes the value already being
    # served is not lost (decided by the Project Agent from the amendment 3 check, finding H1; amendment 14).
    # WP1a adds the column only: WP1, WP4 and WP3p write it.
    redecode_requests: Mapped[int] = mapped_column(Integer, nullable=False, default=0, server_default="0")
    ambiguous_records: Mapped[int] = mapped_column(Integer, nullable=False, default=0, server_default="0")
    lock_stops: Mapped[int] = mapped_column(Integer, nullable=False, default=0, server_default="0")
    # PKG-8: phone anchors the last run's clock table left out as inconsistent (clock._inconsistent)
    dropped_anchors: Mapped[int] = mapped_column(Integer, nullable=False, default=0, server_default="0")


class RingDecodeError(Base):
    __tablename__ = "ring_decode_error"

    record_id: Mapped[int] = mapped_column(Integer, primary_key=True, autoincrement=False)
    decoder_version: Mapped[int] = mapped_column(Integer, nullable=False)
    error: Mapped[str] = mapped_column(String, nullable=False)  # exception class name only
