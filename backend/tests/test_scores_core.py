# WP-OS1, the own scores' pure core (backend/src/scores: constants, curves, night): knots, band, the baselines,
# the era mask, and the night adapter for both shapes with each era's HR alignment. Synthetic data only.
#
# Every expected value is written out by hand (knot values, band values, medians and MADs, slot lists, windows);
# none is computed by calling the code under test.

import json
import math
import sqlite3
from datetime import date, datetime, timedelta

import pytest

from backend.src import scores
from backend.src.scores import constants as c
from backend.src.scores import curves, night

D = date(2026, 1, 10)
T0 = datetime(2026, 1, 9, 23, 0)


def at(minutes: float) -> datetime:
    return T0 + timedelta(minutes=minutes)


def iso(minutes: float) -> str:
    return at(minutes).isoformat()


# --- knots ---

@pytest.mark.parametrize("x, expected", [
    (3.0, 0), (4, 0), (4.5, 50 / 3), (5, 100 / 3), (6, 200 / 3), (6.5, 250 / 3), (7, 100), (8, 100), (9, 100),
    (9.5, 92.5), (10, 85), (11, 60), (11.5, 50), (12, 40), (13, 40),
])
def test_knots_on_the_total_sleep_curve(x, expected):
    assert curves.knots(x, c.TOTAL_SLEEP_KNOTS) == pytest.approx(expected)


@pytest.mark.parametrize("x, expected", [(29, 100), (30, 100), (45, 200 / 3), (60, 100 / 3), (75, 50 / 3),
                                         (90, 0), (120, 0)])
def test_knots_falling_curve_is_flat_outside(x, expected):
    assert curves.knots(x, c.LATENCY_KNOTS) == pytest.approx(expected)


# --- band ---

@pytest.mark.parametrize("d, expected", [
    (2.0, 100), (0.5, 100), (0.0, 90), (-0.5, 80), (-1.5, 50), (-2.5, 20), (-19 / 6, 0), (-3.1667, 0), (-5, 0),
])
def test_band(d, expected):
    assert curves.band(d) == pytest.approx(expected, abs=1e-9)


def test_band_just_inside_its_knees():
    assert curves.band(0.49) == pytest.approx(99.8)
    assert curves.band(-0.51) == pytest.approx(79.7)
    assert curves.band(-3.16) == pytest.approx(0.2)


# --- half_up ---

@pytest.mark.parametrize("x, expected", [(70.5, 71), (70.49, 70), (95.24, 95), (-0.5, 0), (0.4999, 0)])
def test_half_up(x, expected):
    assert curves.half_up(x) == expected


# --- baselines ---

def test_baseline_needs_7_values():
    assert curves.baseline([1, 2, 3, 4, 5, 6], floor=0.1) is None
    assert curves.baseline([1, 2, 3, 4, 5, 6, None, None], floor=0.1) is None
    # median 4; |x - 4| = 3 2 1 0 1 2 3, MAD 2, spread 1.4826 x 2
    assert curves.baseline([7, 1, 2, 3, 4, 5, 6], floor=0.1) == (4, 2.9652, True)


def test_baseline_calibrates_below_14_values():
    assert curves.baseline(list(range(13)), floor=0.1).calibrating is True   # 0..12: median 6, MAD 3
    assert curves.baseline(list(range(13)), floor=0.1).spread == pytest.approx(4.4478)
    settled = curves.baseline(list(range(14)), floor=0.1)                     # 0..13: median 6.5, MAD 3.5
    assert settled == (6.5, pytest.approx(5.1891), False)


def test_baseline_spread_floor():
    assert curves.baseline([50] * 7, floor=1.0) == (50, 1.0, True)
    assert curves.baseline([50, 50, 50, 50, 51, 51, 52], floor=1.0) == (50, 1.0, True)   # MAD 0
    assert curves.baseline([48, 49, 50, 50, 51, 52, 50], floor=1.0) == (50, 1.4826, True)   # MAD 1


# --- the era mask ---

def nights_of(eras: dict) -> dict:
    """{back: era} -> nights on D - back with lowest_hr = 40 + back."""
    return {D - timedelta(days=b): {"era": e, "lowest_hr": 40 + b} for b, e in eras.items()}


def test_lookback_keeps_one_era_and_its_day_range():
    nights = nights_of({0: "ring", 1: "ring", 2: "oura", 3: "ring", 60: "ring", 61: "ring"})
    nights[D - timedelta(days=4)] = {"era": "ring", "lowest_hr": None}
    assert night.lookback(nights, D, 60, 1, "lowest_hr", "ring") == [41, 43, 100]
    assert night.lookback(nights, D, 60, 1, "lowest_hr", "oura") == [42]
    assert night.lookback(nights, D, 60, 1, "lowest_hr", None) == [41, 42, 43, 100]
    assert night.lookback(nights, D, 61, 0, "lowest_hr", "ring") == [40, 41, 43, 100, 101]


def test_temperature_readings_are_masked_by_era(tmp_path):
    conn = sqlite3.connect(tmp_path / "t.db")
    conn.execute("CREATE TABLE temperature (timestamp TEXT, skin_temp REAL, ring_id INTEGER)")
    conn.executemany("INSERT INTO temperature VALUES (?, ?, ?)", [
        ("2026-01-09 22:59:59", 31.0, None), ("2026-01-09 23:00:00", 32.0, None), ("2026-01-10 07:00:00", 33.0, 1),
        ("2026-01-10 07:00:00.500000", 34.0, None), ("2026-01-10 07:00:01", 35.0, None),
    ])
    start, end = T0, datetime(2026, 1, 10, 7, 0)
    assert night.temperature_readings(conn, start, end, "oura") == [32.0, 34.0]
    assert night.temperature_readings(conn, start, end, "ring") == [33.0]


def test_skin_plateau_needs_30_warm_readings():
    warm = [33.0 + i / 100 for i in range(29)]            # 33.00 ... 33.28
    assert night.skin_plateau(warm + [29.99, 25.0]) is None
    # 30 values 33.00 ... 33.29: position 0.95 x 29 = 27.55 -> 33.27 + 0.55 x 0.01
    assert night.skin_plateau(warm + [33.29, 29.99]) == pytest.approx(33.2755)
    assert night.skin_plateau(warm + [30.0]) == pytest.approx(33.2655)    # 30.0 counts; sorted first


# --- the HR window of a minute, both eras ---

HR = [{"timestamp": iso(0), "value": 50}, {"timestamp": iso(5), "value": 70}, {"timestamp": iso(10), "value": 0},
      {"timestamp": iso(15), "value": None}]


def test_oura_values_cover_from_their_stamp():
    windows = night.covered(HR, "oura")
    assert windows == [(at(0), 50), (at(5), 70)]
    assert night.window_at(windows, at(4.5)) == (at(0), 50)     # the minute 23:04-23:05, centre 23:04:30
    assert night.window_at(windows, at(5)) == (at(5), 70)
    assert night.window_at(windows, at(9.99)) == (at(5), 70)
    assert night.window_at(windows, at(10)) is None
    assert night.window_at(windows, at(-0.01)) is None


def test_ring_values_cover_up_to_their_stamp():
    windows = night.covered(HR, "ring")
    assert windows == [(at(-5), 50), (at(0), 70)]
    assert night.window_at(windows, at(4.5)) == (at(0), 70)
    assert night.window_at(windows, at(-0.5)) == (at(-5), 50)
    assert night.window_at(windows, at(5)) is None


# --- the adapter, both shapes ---

def oura_session(**over) -> dict:
    """An Oura-era row as the importer stores it, read back from SQLite (JSON as text)."""
    row = {
        "id": "syn-1", "day": "2026-01-10", "type": "long_sleep", "bedtime_start": "2026-01-09 23:00:00.000000",
        "bedtime_end": "2026-01-10 00:00:00.000000", "time_in_bed": 3600, "total_sleep_duration": 3000,
        "efficiency": 83, "latency": 600, "lowest_heart_rate": 48, "average_hrv": 40,
        # 120 slots; 1 still, 2-4 moving, slot 3 has no class
        "movement_30_sec": json.dumps([{"timestamp": iso(k / 2), "value": v}
                                       for k, v in enumerate([1, 2, 4] + [None] + [1] * 116)]),
        # 12 phases: awake, then 4 asleep, 2 awake (one run of 2 epochs), asleep, 3 awake at the end
        "sleep_phase_5_min": json.dumps([{"timestamp": iso(5 * k), "value": v}
                                         for k, v in enumerate([4, 2, 2, 1, 3, 4, 4, 2, 4, 4, 4, 4])]),
        "hr_data": json.dumps(HR), "hrv_data": json.dumps([]),
        "readiness": json.dumps({"temperature_deviation": 0.3}),
    }
    row.update(over)
    return row


def ring_session(**over) -> dict:
    """A ring-era row as derive writes it."""
    row = {
        "id": "ring-X-1", "day": "2026-01-10", "type": "long_sleep", "bedtime_start": "2026-01-09 23:00:00",
        "bedtime_end": "2026-01-09 23:02:10", "time_in_bed": 130, "total_sleep_duration": None, "efficiency": None,
        "latency": None, "lowest_heart_rate": 51, "average_hrv": 30,
        "movement_30_sec": json.dumps({"interval": 30, "timestamp": "2026-01-09T23:00:00",
                                       "items": [1, None, 3, 2, 1, 4]}),
        "hr_data": json.dumps(HR), "hrv_data": json.dumps([]), "sleep_phase_5_min": None, "readiness": None,
        "sleep_algorithm_version": "ring-motion-1",
    }
    row.update(over)
    return row


def test_oura_adapter_reads_oura_values_and_the_hypnogram():
    f = night.features(None, oura_session(), "oura")
    assert f["era"] == "oura" and f["day"] == D and f["start"] == T0 and f["time_in_bed_s"] == 3600
    assert f["slots"] == [False, True, True, None] + [False] * 116
    assert (f["tst_s"], f["efficiency"], f["latency_s"]) == (3000, 83, 600)
    # first non-awake phase 1, last 7: awake phases 5, 6 inside -> WASO 600 s, one awakening of 2 epochs
    assert (f["waso_s"], f["awakenings"]) == (600, 1)
    assert f["onset"] == at(10) and f["final_wake"] == at(40) and f["midpoint"] == at(25)
    assert f["hr"] == [(at(0), 50), (at(5), 70)]
    assert f["lowest_hr"] is None and f["ln_rmssd"] is None   # 2 HR values (< 6): B1, see the test below
    assert f["temperature_deviation"] == 0.3 and f["skin_plateau"] is None and f["early_ln_rmssd"] is None


def test_oura_hypnogram_30s_wins_and_counts_11_slot_awakenings():
    phases = [4] + [2] * 3 + [4] * 10 + [2] + [4] * 11 + [1] + [4] * 5
    f = night.features(None, oura_session(sleep_phase_30_sec=json.dumps(
        [{"timestamp": iso(k / 2), "value": v} for k, v in enumerate(phases)])), "oura")
    # first asleep 1, last asleep 26: 21 awake slots inside, a run of 10 (no awakening) and of 11 (one)
    assert (f["waso_s"], f["awakenings"], f["final_wake"]) == (630, 1, at(13.5))


def test_oura_adapter_without_a_hypnogram_or_latency():
    f = night.features(None, oura_session(sleep_phase_5_min=None, latency=None, readiness=None), "oura")
    assert (f["waso_s"], f["awakenings"], f["onset"], f["final_wake"], f["midpoint"]) == (None,) * 5
    assert f["temperature_deviation"] is None


def test_ring_adapter_reads_items_by_slot_and_shifts_hr():
    f = night.features(None, ring_session(), "ring")
    # 130 s -> 5 slots (the partial last slot counts); the sixth item lies outside the window
    assert f["slots"] == [False, None, True, True, False]
    assert f["hr"] == [(at(-5), 50), (at(0), 70)]
    assert f["temperature_deviation"] is None and f["lowest_hr"] is None   # 2 HR values


def _hr(count: int) -> str:
    return json.dumps([{"timestamp": iso(5 * k), "value": 50 + k} for k in range(count)] + HR[2:])


@pytest.mark.parametrize("session, era", [(oura_session, "oura"), (ring_session, "ring")])
def test_resting_hr_and_hrv_need_6_hr_values(session, era):
    """Review c823757e B1 (design 6.6): below 6 HR values (zeros and nulls not counted) RHR and HRV are null."""
    hrv = json.dumps([{"timestamp": iso(30 + 5 * k), "value": 40} for k in range(36)])
    five = night.features(None, session(hr_data=_hr(5), hrv_data=hrv, time_in_bed=4 * 3600), era)
    six = night.features(None, session(hr_data=_hr(6), hrv_data=hrv, time_in_bed=4 * 3600), era)
    assert (five["lowest_hr"], five["ln_rmssd"], five["early_ln_rmssd"]) == (None, None, None)
    assert six["lowest_hr"] == (48 if era == "oura" else 51) and six["ln_rmssd"] is not None
    assert six["early_ln_rmssd"] == pytest.approx(math.log(40))


def _stored(tmp_path, era: str, hr_data) -> dict:
    """The night as the database returns it: inserted through the ORM, read back as score_agreement reads it."""
    from sqlalchemy import create_engine
    from sqlalchemy.orm import Session

    from backend.src.devtools.score_agreement import main_nights
    from backend.src.models import Base, SleepSession

    engine = create_engine(f"sqlite:///{tmp_path / 'db.sqlite'}")
    Base.metadata.create_all(engine)
    with Session(engine) as orm:
        orm.add(SleepSession(id="ring-X-1" if era == "ring" else "syn-1", day=D, type="long_sleep",
                             bedtime_start=T0, bedtime_end=T0 + timedelta(hours=1), time_in_bed=3600,
                             lowest_heart_rate=48, average_hrv=40, hr_data=hr_data))
        orm.commit()
    engine.dispose()
    conn = sqlite3.connect(tmp_path / "db.sqlite")
    conn.row_factory = sqlite3.Row
    row = main_nights(conn)[era][D]
    conn.close()
    return night.features(None, row, era)


@pytest.mark.parametrize("era, hr_data, kept", [
    ("oura", None, True),                                            # (a) no series: stored as 'null'
    ("oura", [{"timestamp": iso(5 * k), "value": 50} for k in range(5)], False),   # (b) 5 values
    ("oura", [], False),                                             # (c) an empty series
    ("ring", None, False),                                           # (d) the ring era: no series is 0 values
])
def test_stored_hr_series_and_the_6_value_rule(tmp_path, era, hr_data, kept):
    """Review a9b89389 (B1 follow-up): through the database's stored form, not Python None."""
    f = _stored(tmp_path, era, hr_data)
    if kept:
        assert f["lowest_hr"] == 48 and f["ln_rmssd"] == pytest.approx(math.log(40))
    else:
        assert (f["lowest_hr"], f["ln_rmssd"]) == (None, None)


def test_a_night_below_6_hr_values_has_its_readiness_contributors_missing():
    """Resting HR and early HRV are missing (None, not 0), so readiness (RHR required) is None. HRV balance, a mean
    of >= 5 of the last 7 nights, still stands on the other six."""
    def history(f):
        return {D - timedelta(days=b): {**f, "day": D - timedelta(days=b), "lowest_hr": 50 + b % 3,
                                        "ln_rmssd": 3.0 + b % 3 / 100, "early_ln_rmssd": 3.0 + b % 2 / 100}
                for b in range(1, 20)}

    hrv = json.dumps([{"timestamp": iso(30 + 5 * k), "value": 40} for k in range(36)])
    for count, missing in ((5, True), (6, False)):
        f = night.features(None, oura_session(hr_data=_hr(count), hrv_data=hrv, time_in_bed=4 * 3600), "oura")
        nights = {**history(f), D: f}
        total, parts = scores.score("readiness", D, nights)
        values = [parts[k] for k in ("resting_heart_rate", "early_hrv")]
        assert parts["hrv_balance"] is not None
        if missing:
            assert total is None and values == [None, None]
        else:
            assert total is not None and None not in values


@pytest.mark.parametrize("hours, expected", [(0, 0), (3, 50), (6, 100), (7.5, 100)])
@pytest.mark.parametrize("era", ["oura", "ring"])
def test_recovery_index_through_both_adapters(era, hours, expected):
    """The lowest window starts `hours` before the final wake at 8 h; a ring value is stamped at its window's end.
    Every later window ties with it, so the first one counts."""
    low = 480 - 60 * hours
    stamp = 5 if era == "ring" else 0
    hr = json.dumps([{"timestamp": iso(5 * k + stamp), "value": 50 if 5 * k >= low else 60} for k in range(97)])
    end = {"bedtime_end": iso(480), "time_in_bed": 8 * 3600, "hr_data": hr}
    if era == "oura":
        phases = json.dumps([{"timestamp": iso(5 * k), "value": 2} for k in range(96)])
        f = night.features(None, oura_session(**end, sleep_phase_5_min=phases, sleep_phase_30_sec=None), era)
    else:
        still = json.dumps({"interval": 30, "timestamp": iso(0), "items": [1] * 960})
        f = night.features(None, ring_session(**end, movement_30_sec=still), era)
    assert f["final_wake"] == at(480)
    assert scores.score("readiness", D, {D: f})[1]["recovery_index"] == expected


def test_adapter_reads_the_night_skin_plateau_of_its_era(tmp_path):
    conn = sqlite3.connect(tmp_path / "t.db")
    conn.execute("CREATE TABLE temperature (timestamp TEXT, skin_temp REAL, ring_id INTEGER)")
    rows = [((T0 + timedelta(minutes=m)).strftime("%Y-%m-%d %H:%M:%S"), 34.0 + m / 100, None) for m in range(30)]
    conn.executemany("INSERT INTO temperature VALUES (?, ?, ?)", rows + [("2026-01-09 23:31:00", 40.0, 7)])
    # 34.00 ... 34.29: position 27.55 -> 34.2755
    assert night.features(conn, oura_session(), "oura")["skin_plateau"] == pytest.approx(34.2755)
    assert night.features(conn, oura_session(), "ring")["skin_plateau"] is None


def test_adapter_time_in_bed_falls_back_to_the_bounds_and_rejects_an_unknown_era():
    f = night.features(None, ring_session(time_in_bed=None), "ring")
    assert f["time_in_bed_s"] == 130 and len(f["slots"]) == 5
    with pytest.raises(ValueError):
        night.features(None, ring_session(), "other")


def test_stored_times_in_every_spelling():
    for raw in ("2026-01-09 23:00:00", "2026-01-09 23:00:00.000000", "2026-01-09T23:00:00+02:00",
                "2026-01-09T23:00:00Z", datetime(2026, 1, 9, 23, 0)):
        assert night.to_datetime(raw) == T0


def test_early_ln_rmssd_window():
    # windows covering from 23:30 (bedtime + 30 min) up to but not including 02:30 (+ 210 min), 36 of them
    inside = [(at(30 + 5 * k), math.e) for k in range(24)]
    assert night.early_ln_rmssd(inside, T0) == pytest.approx(1.0)
    assert night.early_ln_rmssd(inside[:23], T0) is None
    outside = [(at(29.99), 1.0), (at(210), 1.0)]
    assert night.early_ln_rmssd(inside[:23] + outside, T0) is None
    assert night.early_ln_rmssd(inside[:23] + [(at(205), math.exp(3.4))], T0) == pytest.approx(1.1)


def test_the_package_interface():
    assert scores.version() == "own-3"
    assert scores.features is night.features
