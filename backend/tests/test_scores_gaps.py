"""
WP-OS1-OS3, the own scores: tests for behaviour that a mutation pass over backend/src/scores showed the tests in
test_scores_core.py, test_scores_sleepwake.py and test_scores_formulas.py left open. Synthetic data only; every
expected value is written out by hand.

- constants: the efficiency knots, the 28-day temperature baseline, and the readiness weights of body temperature
  and early HRV;
- night: to_datetime(None), the stored time_in_bed over the bounds, a night with onset but no final wake, the first
  asleep hypnogram phase, ln RMSSD of 0 / 1, the day as a datetime string, sequences with a missing start, interval
  or item timestamp, no slots without a length;
- sleepwake: the run count after an unknown minute, the HR median's window end, slot 0 in the HR rule, own-sw-1's
  HR rule inside candidate();
- sleep: seconds on the midpoint scale;
- readiness: D-60 / D-61 for the temperature spread.
"""

import json
import math
from datetime import date, datetime, timedelta

import pytest

from backend.src import scores
from backend.src.scores import constants as c
from backend.src.scores import curves, night, readiness, sleep, sleepwake as sw

D = date(2026, 3, 1)
T0 = datetime(2026, 1, 9, 23, 0)
W, Z, U = True, False, None


def at(minutes: float) -> datetime:
    return T0 + timedelta(minutes=minutes)


def by_back(layer: dict, era: str = "ring") -> dict:
    return {D - timedelta(days=b): {"era": era, **values} for b, values in layer.items()}


# --- constants ---

@pytest.mark.parametrize("x, expected", [(50, 0), (55, 0), (60, 50 / 3), (65, 100 / 3), (70, 50), (75, 200 / 3),
                                         (80, 250 / 3), (85, 100), (95, 100)])
def test_efficiency_knots(x, expected):
    assert curves.knots(x, c.EFFICIENCY_KNOTS) == pytest.approx(expected)


def test_temperature_baseline_is_28_days():
    six = {b: {"skin_plateau": 34.0} for b in range(1, 7)}
    tonight = {0: {"skin_plateau": 34.5}}
    assert readiness.deviation(D, by_back({**six, 28: {"skin_plateau": 34.0}, **tonight})) == pytest.approx(0.5)
    assert readiness.deviation(D, by_back({**six, 29: {"skin_plateau": 34.0}, **tonight})) is None


def test_readiness_weights_all_contributors():
    n = by_back({b: {"lowest_hr": v, "skin_plateau": 34.0, "early_ln_rmssd": 3.0}
                 for b, v in zip(range(1, 8), (48, 49, 50, 50, 50, 51, 52))})
    for b in range(8, 15):
        n[D - timedelta(days=b)] = {"era": "ring", "skin_plateau": 34.0}
    for b in range(7, 14):
        n[D - timedelta(days=b)]["ln_rmssd"] = 3.0
    for b in range(10):
        n.setdefault(D - timedelta(days=b), {"era": "ring"}).update({"tst_s": 6.5 * 3600})
        if b < 5:
            n[D - timedelta(days=b)]["ln_rmssd"] = 2.95
    n[D].update({"lowest_hr": 50, "skin_plateau": 34.15, "early_ln_rmssd": 2.9, "efficiency": 85, "latency_s": 600,
                 "hr": [(at(5 * k), 50.0) for k in range(6)], "final_wake": at(144)})
    # early HRV (35) is reported but weighs 0: 90, 65, 50, 60, 92 and recovery 2.4 h -> 40: 397 / 6 = 66.2
    assert scores.score("readiness", D, n) == (66, {"resting_heart_rate": 90, "hrv_balance": 65,
                                                    "body_temperature": 50, "early_hrv": 35, "recovery_index": 40,
                                                    "sleep_balance": 60, "previous_night": 92})


# --- night ---

def oura_row(**over):
    row = {"day": "2026-01-10", "bedtime_start": "2026-01-09 23:00:00", "bedtime_end": "2026-01-10 00:00:00",
           "time_in_bed": 3600, "latency": 600, "average_hrv": 40}
    row.update(over)
    return row


def test_to_datetime_of_none():
    assert night.to_datetime(None) is None


def test_stored_time_in_bed_wins_over_the_bounds():
    f = night.features(None, oura_row(bedtime_end="2026-01-10 01:00:00"), "oura")   # a DST night: 2 h on the wall
    assert f["time_in_bed_s"] == 3600 and len(f["slots"]) == 120


def test_onset_without_a_final_wake_has_no_midpoint():
    f = night.features(None, oura_row(), "oura")
    assert (f["onset"], f["final_wake"], f["midpoint"]) == (at(10), None, None)


def test_waso_starts_at_the_first_asleep_phase():
    phases = json.dumps([{"timestamp": at(5 * k).isoformat(), "value": v} for k, v in enumerate([2, 4, 4, 2, 2])])
    f = night.features(None, oura_row(sleep_phase_5_min=phases), "oura")
    assert (f["waso_s"], f["awakenings"]) == (600, 1)


@pytest.mark.parametrize("hrv, expected", [(0, None), (None, None), (-1, None), (1, 0.0), (math.e, 1.0)])
def test_ln_rmssd(hrv, expected):
    assert night.features(None, oura_row(average_hrv=hrv), "oura")["ln_rmssd"] == expected


def test_day_stored_with_a_time():
    assert night.features(None, oura_row(day="2026-01-10 00:00:00"), "oura")["day"] == date(2026, 1, 10)


def test_sequences_without_a_start_interval_or_timestamp():
    assert night.series({"items": [1], "timestamp": None, "interval": 30}) == []
    assert night.series({"items": [1], "timestamp": "2026-01-09T23:00:00", "interval": 0}) == []
    assert night.series([{"timestamp": "2026-01-09T23:00:00", "value": 1}, {"value": 2}, 5, "x"]) == [(T0, 1)]


def test_no_slots_without_a_length():
    row = oura_row(time_in_bed=None, bedtime_end=None, movement_30_sec=json.dumps(
        {"interval": 30, "timestamp": "2026-01-09T23:00:00", "items": [1]}))
    assert night.features(None, row, "oura")["slots"] == []


# --- sleepwake ---

@pytest.mark.parametrize("labels, expected", [
    ([W] * 4 + [U] + [W] * 3 + [Z], [W] * 4 + [U] + [W] * 3 + [Z]),     # the run restarts at 0 after unknown
    ([W] * 10 + [Z, U, Z], [W] * 11 + [U, Z]),                         # and the pending conversions end
])
def test_rescoring_after_an_unknown_minute(labels, expected):
    assert sw.rescore(labels) == expected


def test_hr_median_leaves_out_a_window_starting_at_the_end():
    hr = [(at(5 * k), 50) for k in range(1, 5)] + [(at(25), 60), (at(30), 50)]
    assert sw.hr_rule([Z] * 30, [Z] * 52 + [W] + [Z] * 7, hr, T0, 1800) == [Z] * 30     # 5 values inside


def test_hr_rule_sees_slot_0():
    hr = [(at(0), 60)] + [(at(5 * k), 50) for k in range(1, 6)]
    assert sw.hr_rule([Z] * 30, [W] + [Z] * 59, hr, T0, 1800) == [W] * 5 + [Z] * 25


def test_own_sw_1_applies_the_hr_rule():
    hr = [(at(5 * k), 50) for k in range(5)] + [(at(25), 60)]
    out = sw.candidate("own-sw-1", {"slots": [Z] * 52 + [W] + [Z] * 7, "time_in_bed_s": 1800, "start": T0,
                                    "hr": hr})
    # minute 0 unknown (3 known minutes), 1-24 asleep, 25-29 woken by the HR rule
    assert (out["onset"], out["tst_s"], out["final_wake"], out["awake_time_s"]) == (at(1), 1440, at(25), 300)


# --- sleep ---

def test_midpoint_scale_counts_seconds():
    assert sleep.midpoint_m(datetime(2026, 1, 10, 4, 0, 30)) == 600.5
    n = {D: {"era": "ring", "midpoint": datetime(2026, 3, 1, 4, 0, 30)}}
    assert sleep.timing(D, n) == pytest.approx(100 - 0.5 / 120 * 100)


# --- readiness ---

def test_temperature_spread_reads_d_minus_60_not_61():
    tonight = {0: {"temperature_deviation": 0.15}}
    inside = by_back({**{b: {"temperature_deviation": 0.0} for b in range(54, 61)}, **tonight}, era="oura")
    assert readiness.body_temperature(D, inside) == pytest.approx(50)
    outside = by_back({**{b: {"temperature_deviation": 0.0} for b in range(55, 62)}, **tonight}, era="oura")
    assert readiness.body_temperature(D, outside) is None


# --- The night adapter on what the importer stores (review e3ac142b item 1: the series-start invariant) ---

def _importer_night(series_anchor: str, time_in_bed=9 * 3600):
    """A night across the 2026-11-01 fall-back, stamped by the importer's own helpers under a New York zone map."""
    import pandas as pd

    from backend.src.ingestion.base import IngestionBase
    from backend.src.ingestion.timezones import TimezoneMap

    base = IngestionBase(None)
    base.tz = TimezoneMap.from_frame(pd.DataFrame({"timestamp": ["2025-01-01T00:00:00+00:00"],
                                                   "identifier": ["America/New_York"], "offset": [0]}))
    start = base._parse_datetime("2026-10-31T23:00:00-04:00")  # what SleepProcessor stores as bedtime_start

    def stamped(values, interval):
        return base._parse_sequence_to_timestamped_list(
            json.dumps({"timestamp": series_anchor, "interval": interval, "items": values}), start, interval)

    return night.features(None, {
        "day": "2026-11-01", "bedtime_start": start.isoformat(),
        "bedtime_end": base._parse_datetime("2026-11-01T07:00:00-05:00").isoformat(), "time_in_bed": time_in_bed,
        "movement_30_sec": stamped([1] * 1080, 30), "hr_data": stamped([55] * 108, 300),
        "hrv_data": stamped([40] * 108, 300)}, "oura")


def test_a_dst_night_lines_up_when_the_series_start_is_the_bedtime_start():
    """Stored times are naive wall clock, series stamps are start + elapsed: slots, HR windows and the early-HRV
    window agree all night, the fall-back hour included, when item 1's invariant holds."""
    n = _importer_night("2026-10-31T23:00:00-04:00")
    assert n["start"] == datetime(2026, 10, 31, 23) and len(n["slots"]) == 1080 and None not in n["slots"]
    assert all(night.window_at(n["hr"], n["start"] + timedelta(seconds=30 * k)) for k in range(1080))
    assert n["early_ln_rmssd"] == pytest.approx(math.log(40))


def test_a_dst_night_without_the_stored_time_in_bed_is_an_hour_short():
    """Design choice 12: end - start in wall clock loses the repeated hour, so the stored time_in_bed comes first."""
    assert _importer_night("2026-10-31T23:00:00-04:00", time_in_bed=None)["time_in_bed_s"] == 8 * 3600


def test_a_series_start_off_the_bedtime_start_misaligns_the_night():
    """An item-1 "no" for sleep: the series is stamped from its own start, an hour after bedtime_start."""
    n = _importer_night("2026-11-01T00:00:00-04:00")
    assert n["slots"][:120] == [None] * 120 and None not in n["slots"][120:]


# --- Review c823757e item 5: the surviving mutants ---

def _days(layers: dict, era="ring") -> dict:
    """{back: values} -> {D - back: {"era": era, **values}}; a value "era" in a layer overrides it."""
    return {D - timedelta(days=b): {"era": era, **v} for b, v in layers.items()}


def test_body_temperature_spread_reads_its_own_era_only():
    """S46: the D-1 ... D-60 deviations of the other era do not count (6.6)."""
    n = _days({0: {"temperature_deviation": 0.2, "era": "oura"},
               **{b: {"temperature_deviation": 0.0} for b in range(1, 8)}})
    assert readiness.body_temperature(D, n) is None
    for b in range(1, 8):
        n[D - timedelta(days=b)]["era"] = "oura"
    assert readiness.body_temperature(D, n) == pytest.approx(35)        # d = -2


def test_sleep_balance_reads_its_own_era_only():
    """S60: 9 ring nights and 1 Oura night in D-13 ... D are 9, below 10."""
    n = _days({**{b: {"tst_s": 6.5 * 3600} for b in range(9)}, 9: {"tst_s": 6.5 * 3600, "era": "oura"}})
    assert readiness.sleep_balance(D, n) is None
    n[D - timedelta(days=9)]["era"] = "ring"
    assert readiness.sleep_balance(D, n) is not None


def _required(monkeypatch, rhr, hrv):
    for name, value in (("resting_heart_rate", rhr), ("hrv_balance", hrv), ("body_temperature", 80),
                        ("early_hrv", 80), ("recovery_index", 80), ("sleep_balance", 80)):
        monkeypatch.setattr(readiness, name, lambda day, nights, v=value: v)
    monkeypatch.setattr(sleep, "raw_score", lambda day, nights: (None, {}))


def test_readiness_needs_hrv_balance_too(monkeypatch):
    """S48: HRV balance is required (3.7), not only resting HR."""
    _required(monkeypatch, 80, None)
    assert readiness.score(D, {D: {"era": "ring"}})[0] is None
    _required(monkeypatch, None, 80)
    assert readiness.score(D, {D: {"era": "ring"}})[0] is None
    _required(monkeypatch, 80, 80)
    assert readiness.score(D, {D: {"era": "ring"}})[0] == 80


def test_hrv_long_mean_ends_at_d_minus_7():
    """S43: D-6 is short only. Long D-8 ... D-13 (6) plus D-6 are not 7 long values."""
    n = _days({**{b: {"ln_rmssd": 3.0} for b in range(8, 14)}, **{b: {"ln_rmssd": 2.95} for b in range(5)},
               6: {"ln_rmssd": 3.0}})
    assert readiness.hrv_balance(D, n) is None
    n[D - timedelta(days=7)] = {"era": "ring", "ln_rmssd": 3.0}
    assert readiness.hrv_balance(D, n) is not None


def test_early_hrv_reads_both_eras_until_m14():
    """S50: early HRV, like HRV balance, ignores the era while HRV_ERA_SPLIT is False (3.7's exception)."""
    assert c.HRV_ERA_SPLIT is False
    n = _days({0: {"early_ln_rmssd": 3.0}, **{b: {"early_ln_rmssd": 3.0, "era": "oura"} for b in range(1, 8)}})
    assert readiness.early_hrv(D, n) == pytest.approx(90)


def test_previous_night_is_rounded_before_the_unrounded_contributors_are_weighted(monkeypatch):
    """S49 (choice 7: the rounded own sleep score) and S57 (weights act on unrounded contributors):
    (70.4 + 70.4 + 71) / 3 = 70.6 -> 71; with the sleep score unrounded 70.47 -> 70; all rounded 70.33 -> 70."""
    for name, value in (("resting_heart_rate", 70.4), ("hrv_balance", 70.4), ("body_temperature", None),
                        ("early_hrv", None), ("recovery_index", None), ("sleep_balance", None)):
        monkeypatch.setattr(readiness, name, lambda day, nights, v=value: v)
    monkeypatch.setattr(sleep, "raw_score", lambda day, nights: (70.6, {}))
    assert readiness.score(D, {D: {"era": "ring"}}) == (71, {"resting_heart_rate": 70, "hrv_balance": 70,
                                                             "body_temperature": None, "early_hrv": None,
                                                             "recovery_index": None,
                                                             "sleep_balance": None, "previous_night": 71})


def test_hr_rule_looks_up_each_minute_at_its_centre():
    """S30: minute j's HR window is the one holding start + 60 j + 30 s. A window [1:00, 6:00) flips minutes 1-5,
    a window [30:30, 35:30) minutes 30-34; a lookup at the minute's start or end shifts one of them."""
    hr = [(at(1), 100), (at(30.5), 100)] + [(at(60 + 5 * k), 50) for k in range(6)]
    out = sw.hr_rule([False] * 90, [True] * 180, hr, T0, 90 * 60)
    assert [j for j, v in enumerate(out) if v] == [1, 2, 3, 4, 5, 30, 31, 32, 33, 34]


@pytest.mark.parametrize("seconds, slot", [(0, 0), (29, 0), (30, 1), (59, 1), (60, 2)])
def test_a_stamp_lands_in_the_slot_it_falls_in(seconds, slot):
    """S58: slot k holds [start + 30k s, start + 30(k+1) s): floored, not rounded or shifted."""
    raw = [{"timestamp": (T0 + timedelta(seconds=seconds)).isoformat(), "value": 2}]
    assert night.slots(raw, T0, 3) == [True if k == slot else None for k in range(3)]
