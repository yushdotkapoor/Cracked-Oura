"""
Metrics computed from the ring's raw readings (raw_metrics.py), time zone handling of the raw
files (ingestion/timezones.py) and the insights' fallbacks to them when Oura's own numbers are
missing. Synthetic data only (see backend/src/devtools/synthetic_export.py).
"""
from datetime import date, datetime, timedelta, timezone

import numpy as np
import pandas as pd
import pytest
from sqlalchemy import text

from backend.src.ingestion.timezones import TimezoneMap
from backend.src.metric_catalog import load_daily

RAW = ["body.skin_temp", "body.skin_temp_deviation", "night.lowest_hr_raw"]


# --- Time zones ----------------------------------------------------------------------------------

def test_timezone_history_converts_utc_readings_to_local_time():
    tz = TimezoneMap.from_frame(pd.DataFrame({
        "timestamp": ["2026-01-01T00:00:00-05:00", "2026-03-01T12:00:00+00:00", "2026-04-01T00:00:00+00:00"],
        "identifier": ["America/New_York", "Europe/Berlin", ""],
        "offset": [None, None, "+09:00"],  # an identifier wins; the offset is the fallback
    }))
    values = pd.Series([
        "2026-02-01T05:00:00.000+00:00",  # New York (winter): 00:00
        "2026-03-15T23:30:00Z",           # Berlin (before its DST switch): 00:30 next day
        "2026-04-02T00:00:00+00:00",      # +09:00: 09:00
        "2026-02-01T05:00:00",            # no offset: already local
        "not a time",
    ])
    out = tz.to_local_series(values)
    assert list(out[:4]) == [pd.Timestamp("2026-02-01 00:00"), pd.Timestamp("2026-03-16 00:30"),
                             pd.Timestamp("2026-04-02 09:00"), pd.Timestamp("2026-02-01 05:00")]
    assert pd.isna(out[4])
    # Same result one value at a time, daylight saving included.
    assert tz.to_local(datetime(2026, 2, 1, 5, tzinfo=timezone.utc)) == datetime(2026, 2, 1, 0, 0)
    assert tz.to_local(datetime(2026, 7, 1, 10, tzinfo=timezone.utc)) == datetime(2026, 7, 1, 19, 0)


def test_offsets_in_seconds_minutes_or_hours():
    tz = TimezoneMap.from_frame(pd.DataFrame({
        "timestamp": ["2026-01-01T00:00:00Z", "2026-02-01T00:00:00Z", "2026-03-01T00:00:00Z"],
        "identifier": [None, None, None],
        "offset": [-18000, 120, "-3"],
    }))
    convert = [tz.to_local(datetime(2026, m, 10, 12, tzinfo=timezone.utc)).hour for m in (1, 2, 3)]
    assert convert == [7, 14, 9]


def test_without_a_timezone_file_offsets_use_this_machines_zone():
    out = TimezoneMap().to_local_series(pd.Series(["2026-06-01T12:00:00+00:00"]))
    expected = datetime(2026, 6, 1, 12, tzinfo=timezone.utc).astimezone().replace(tzinfo=None)
    assert out[0] == pd.Timestamp(expected)


# --- Raw-reading metrics on the synthetic export ---------------------------------------------------

def test_raw_readings_land_inside_the_nights(seeded_db):
    """The synthetic raw files are in UTC like real exports; stored, they line up with local nights."""
    end = seeded_db["end"]
    df = load_daily(RAW + ["readiness.temperature_deviation", "night.lowest_heart_rate"], end - timedelta(days=40), end)
    have = df.dropna(subset=["body.skin_temp", "night.lowest_hr_raw"])
    assert len(have) >= 35
    # Lowest heart rate from the raw readings: the sleep model's for these nights (the synthetic
    # sleep model rounds where the heart-rate file truncates, hence 1 bpm).
    assert np.allclose(have["night.lowest_hr_raw"], have["night.lowest_heart_rate"], atol=1.0)
    # Our skin temperature deviation follows the planted one.
    both = df[["body.skin_temp_deviation", "readiness.temperature_deviation"]].dropna()
    assert len(both) >= 25
    assert both.corr().iloc[0, 1] > 0.8


def test_reimporting_replaces_readings_stored_at_the_wrong_time(seeded_db):
    """Readings an older version stored at UTC are removed when the export is imported again."""
    from backend.src.database import SessionLocal
    from backend.src.ingestion.processors.common import CommonProcessor
    from backend.src.models import Temperature

    end = seeded_db["end"]
    stale = datetime.combine(end, datetime.min.time()) - timedelta(days=3) + timedelta(hours=7, seconds=17)
    session = SessionLocal()
    try:
        session.add(Temperature(timestamp=stale, skin_temp=12.5))
        session.commit()
        local = datetime.combine(end - timedelta(days=3), datetime.min.time()) + timedelta(hours=2)
        utc = local.replace(tzinfo=timezone(timedelta(hours=-5))).astimezone(timezone.utc)
        frame = pd.DataFrame({"timestamp": [utc.isoformat()], "skin_temp": [34.5]})
        processor = CommonProcessor(session)
        processor.tz = TimezoneMap.from_frame(pd.DataFrame(
            {"timestamp": ["2020-01-01T00:00:00Z"], "identifier": ["Etc/GMT+5"], "offset": [None]}))
        processor._read_parts = lambda paths: frame
        processor.process_temperature("temperature.csv")
        assert session.query(Temperature).filter(Temperature.timestamp == stale).count() == 0
        stored = session.query(Temperature).filter(Temperature.timestamp == local).one()
        assert stored.skin_temp == 34.5
    finally:
        session.close()


# --- Insights without Oura's numbers -----------------------------------------------------------------

@pytest.fixture
def without_oura_numbers(seeded_db):
    """
    The seeded data with Oura's temperature deviation, readiness and lowest heart rate removed for one test,
    then put back: the module's other tests read them, and under xdist they may run after this one.
    """
    from backend.src.database import engine

    with engine.begin() as conn:
        readiness = conn.execute(text("SELECT rowid, temperature_deviation, score FROM readiness")).all()
        sessions = conn.execute(text("SELECT rowid, lowest_heart_rate FROM sleep_session")).all()
        conn.execute(text("UPDATE readiness SET temperature_deviation = NULL, score = NULL"))
        conn.execute(text("UPDATE sleep_session SET lowest_heart_rate = NULL"))
    yield seeded_db
    with engine.begin() as conn:
        conn.execute(text("UPDATE readiness SET temperature_deviation = :t, score = :s WHERE rowid = :r"),
                     [{"r": r, "t": t, "s": s} for r, t, s in readiness])
        conn.execute(text("UPDATE sleep_session SET lowest_heart_rate = :h WHERE rowid = :r"),
                     [{"r": r, "h": h} for r, h in sessions])


def test_illness_is_still_found_from_raw_readings(without_oura_numbers):
    from backend.src.insights.anomaly import find_events
    from backend.src.insights.data import snapshot

    start = without_oura_numbers["start"]
    second_illness = start + timedelta(days=int(240 * 0.75))  # planted: 4 days (see KNOWN_EFFECTS)
    events = find_events(snapshot(), second_illness - timedelta(days=7), second_illness + timedelta(days=10))
    illness = [e for e in events if e["kind"] == "possible_illness"]
    assert illness, events
    event = illness[-1]  # most recent first: the earliest run
    # Same tolerance as with Oura's numbers (test_insights.test_two_illness_episodes_found).
    assert abs((date.fromisoformat(event["start"]) - second_illness).days) <= 2
    assert event["days"] >= 2
    assert event["metrics"][0] == "body.skin_temp_deviation"
    assert "readiness.temperature_deviation" not in event["metrics"]
    assert event["summary"].startswith("Possible illness") and "body temperature up to +" in event["summary"]


def test_recovery_events_without_readiness_use_hrv_and_heart_rate(without_oura_numbers):
    from backend.src.insights import constants as C
    from backend.src.insights.anomaly import _measured_recovery_summary, _recovery_z, _event_stats, HRV, READINESS, RHR
    from backend.src.insights.data import snapshot

    snap = snapshot()
    start, end = without_oura_numbers["end"] - timedelta(days=40), without_oura_numbers["end"]
    stats = _event_stats(snap, C.KEY_METRICS, start, end)
    assert np.isnan(stats[READINESS]["z"]).all()
    z, used = _recovery_z(stats)
    hrv, rhr = stats[HRV]["z"], stats[RHR]["z"]
    both = ~np.isnan(hrv) & ~np.isnan(rhr)
    assert both.sum() >= 25 and used[both].all()
    assert np.allclose(z[both], (hrv[both] - rhr[both]) / 2)
    summary, metrics = _measured_recovery_summary(stats, "poor_recovery", 30, 31, end - timedelta(days=10),
                                                  end - timedelta(days=9))
    assert summary.startswith("Recovery stayed well below your usual on ")
    assert "HRV" in summary and "resting heart rate" in summary and "nan" not in summary
    assert metrics[:2] == [HRV, "night.lowest_hr_raw"]
