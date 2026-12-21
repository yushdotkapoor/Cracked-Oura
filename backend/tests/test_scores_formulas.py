# WP-OS3, the formulas (backend/src/scores/sleep.py and readiness.py): sleep own-1 and readiness own-1 on
# hand-made nights, the design's worked examples, and the planted alcohol and illness effects of the synthetic
# export (V0). Synthetic data only.
#
# Every expected value is written out by hand (knot values, band values, medians, MADs, debts); none is computed
# by calling the code under test. The V0 margins are fixed numbers, set below what the planted effects give.

import shutil
import sqlite3
import subprocess
from datetime import date, datetime, time, timedelta
from pathlib import Path
from statistics import mean

import pytest

from backend.src import scores
from backend.src.devtools import score_agreement as sa
from backend.src.devtools.synthetic_export import KNOWN_EFFECTS, TAG_CODES
from backend.src.scores import readiness, sleep

D = date(2026, 3, 1)
H = 3600


def day(back: int) -> date:
    return D - timedelta(days=back)


def mid(back: int, hh: int, mm: int) -> datetime:
    """A midpoint at hh:mm on the night that ends on D - back (before 18:00: that morning, else the evening before)."""
    d = day(back) if hh < 18 else day(back + 1)
    return datetime.combine(d, time(hh, mm))


def nights_with(*layers: dict, era: str = "ring") -> dict:
    """Merges {back: {key: value}} layers into {day: night}."""
    out: dict = {}
    for layer in layers:
        for back, values in layer.items():
            out.setdefault(day(back), {"era": era}).update(values)
    return out


# --- sleep own-1: the worked examples ---

def usual(hh=3, mm=30, count=7):
    return {b: {"midpoint": mid(b, hh, mm)} for b in range(1, count + 1)}


def test_worked_example_night_1():
    n = nights_with(usual(), {0: {"tst_s": 7.5 * H, "efficiency": 90, "latency_s": 600, "waso_s": 1500,
                                  "awakenings": 2, "midpoint": mid(0, 3, 30)}})
    # restfulness = (100 - 5/21 x 100 + 66.67) / 2 = 71.43; (2 x 100 + 100 + 100 + 71.43 + 100) / 6 = 95.24
    assert sleep.raw_score(D, n)[0] == pytest.approx(95.238, abs=1e-3)
    assert scores.score("sleep", D, n) == (95, {"total_sleep": 100, "efficiency": 100, "latency": 100,
                                                "restfulness": 71, "timing": 100})


def test_worked_example_night_2():
    n = nights_with(usual(), {0: {"tst_s": 6 * H, "efficiency": 85, "latency_s": 2400, "waso_s": 1800,
                                  "awakenings": 3, "midpoint": mid(0, 4, 30)}})
    # total 66.67, efficiency 100, latency 77.78, restfulness (52.38 + 33.33) / 2 = 42.86,
    # timing (75 + 66.67) / 2 = 70.83; (133.33 + 100 + 77.78 + 42.86 + 70.83) / 6 = 70.80
    assert sleep.raw_score(D, n)[0] == pytest.approx(70.800, abs=1e-3)
    assert scores.score("sleep", D, n) == (71, {"total_sleep": 67, "efficiency": 100, "latency": 78,
                                                "restfulness": 43, "timing": 71})


@pytest.mark.parametrize("hh, mm, window", [(23, 50, 0), (0, 10, 25 / 3), (0, 0, 0), (2, 0, 100), (4, 0, 100),
                                            (5, 0, 50), (6, 0, 0), (17, 59, 0), (18, 0, 0)])
def test_midpoint_window_across_midnight(hh, mm, window):
    # 23:50 is m = 350 (below 360), 00:10 is m = 370: one 20-minute step, no jump at midnight
    n = nights_with({0: {"midpoint": mid(0, hh, mm)}})
    assert sleep.timing(D, n) == pytest.approx(window)


def test_regularity_needs_7_nights():
    tonight = {0: {"midpoint": mid(0, 4, 30)}}                      # window 75; 60 min from usual: 66.67
    assert sleep.timing(D, nights_with(usual(count=6), tonight)) == pytest.approx(75)
    assert sleep.timing(D, nights_with(usual(count=7), tonight)) == pytest.approx(425 / 6)


def test_regularity_reads_14_days_of_the_same_era():
    tonight = {0: {"midpoint": mid(0, 4, 30)}}
    far = {15: {"midpoint": mid(15, 3, 30)}}                        # D-15: outside the 14 days
    assert sleep.timing(D, nights_with(usual(count=6), far, tonight)) == pytest.approx(75)
    n = nights_with(usual(count=6), tonight)
    n[day(14)] = {"era": "oura", "midpoint": mid(14, 3, 30)}        # another era
    assert sleep.timing(D, n) == pytest.approx(75)
    n[day(14)]["era"] = "ring"
    assert sleep.timing(D, n) == pytest.approx(425 / 6)


def test_regularity_from_the_median_and_its_knots():
    # usual midpoints 03:00 x4, 03:30, 05:00 x2: median 03:00; tonight 05:00 is 120 min off -> regularity 0
    previous = {b: {"midpoint": mid(b, 3, 0)} for b in range(1, 5)}
    previous.update({5: {"midpoint": mid(5, 3, 30)}, 6: {"midpoint": mid(6, 5, 0)}, 7: {"midpoint": mid(7, 5, 0)}})
    assert sleep.timing(D, nights_with(previous, {0: {"midpoint": mid(0, 5, 0)}})) == pytest.approx(25)
    assert sleep.timing(D, nights_with(previous, {0: {"midpoint": mid(0, 3, 30)}})) == pytest.approx(100)


def test_sleep_needs_total_sleep_and_two_others():
    base = {"efficiency": 85, "latency_s": 600}
    assert scores.score("sleep", D, nights_with({0: {**base, "tst_s": None}}))[0] is None
    assert scores.score("sleep", D, nights_with({0: {"efficiency": 85, "tst_s": 7 * H}}))[0] is None
    # (2 x 100 + 100 + 100) / 4
    assert scores.score("sleep", D, nights_with({0: {**base, "tst_s": 7 * H}}))[0] == 100
    # total 5 h: 33.33; (66.67 + 100 + 100) / 4 = 66.67
    assert scores.score("sleep", D, nights_with({0: {**base, "tst_s": 5 * H}}))[0] == 67


def test_restfulness_needs_both_parts():
    assert sleep.restfulness(None, 1) is None and sleep.restfulness(1200, None) is None
    assert sleep.restfulness(1200, 1) == 100 and sleep.restfulness(41 * 60, 4) == 0


def test_no_night_no_score():
    assert scores.score("sleep", D, {}) == (None, {})
    assert scores.score("readiness", D, {}) == (None, {})


# --- readiness own-1 ---

def rhr_history(values=(48, 49, 50, 50, 50, 51, 52)):
    return {b: {"lowest_hr": v} for b, v in enumerate(values, start=1)}


def test_resting_heart_rate():
    # median 50, MAD 1: spread 1.4826
    assert readiness.resting_heart_rate(D, nights_with(rhr_history(), {0: {"lowest_hr": 50}})) == 90
    assert readiness.resting_heart_rate(D, nights_with(rhr_history(), {0: {"lowest_hr": 48}})) == 100
    # 53: d = -3 / 1.4826 = -2.0235 -> 80 - 30 x 1.5235 = 34.29
    assert readiness.resting_heart_rate(D, nights_with(rhr_history(), {0: {"lowest_hr": 53}})) == pytest.approx(
        34.29, abs=0.01)
    six = {b: v for b, v in rhr_history().items() if b < 7}
    assert readiness.resting_heart_rate(D, nights_with(six, {0: {"lowest_hr": 50}})) is None


def test_resting_heart_rate_floor_and_era_mask():
    flat = {b: {"lowest_hr": 50} for b in range(1, 8)}
    assert readiness.resting_heart_rate(D, nights_with(flat, {0: {"lowest_hr": 51}})) == pytest.approx(65)  # d -1
    n = nights_with(flat, {0: {"lowest_hr": 51}})
    n[day(3)]["era"] = "oura"
    assert readiness.resting_heart_rate(D, n) is None
    far = nights_with({b: {"lowest_hr": 50} for b in range(54, 61)}, {0: {"lowest_hr": 51}})
    assert readiness.resting_heart_rate(D, far) == pytest.approx(65)      # D-60 counts
    farther = nights_with({b: {"lowest_hr": 50} for b in range(55, 62)}, {0: {"lowest_hr": 51}})
    assert readiness.resting_heart_rate(D, farther) is None               # D-61 does not


def hrv_nights(short: int, long_backs=range(7, 14), short_value=2.95):
    """Long nights at ln 3.0 (MAD 0: spread 0.05), short nights D, D-1, ... at short_value."""
    return nights_with({b: {"ln_rmssd": 3.0} for b in long_backs},
                       {b: {"ln_rmssd": short_value} for b in range(short)})


def test_hrv_balance_needs_5_of_7_short_nights():
    assert readiness.hrv_balance(D, hrv_nights(4)) is None
    assert readiness.hrv_balance(D, hrv_nights(5)) == pytest.approx(65)      # d = -0.05 / 0.05 = -1
    assert readiness.hrv_balance(D, hrv_nights(7, short_value=3.0)) == pytest.approx(90)


def test_hrv_balance_d_minus_7_is_long_not_short():
    # long D-8 ... D-13 (6) + D-7: 7 long values
    assert readiness.hrv_balance(D, hrv_nights(5, long_backs=range(7, 14))) == pytest.approx(65)
    assert readiness.hrv_balance(D, hrv_nights(5, long_backs=range(8, 14))) is None
    # a night at D-6 is short: with long D-8 ... D-14 it does not count as long, and it lifts the short mean
    n = hrv_nights(5, long_backs=range(8, 15))
    n[day(6)] = {"era": "ring", "ln_rmssd": 3.0}                     # short = (5 x 2.95 + 3.0) / 6
    assert readiness.hrv_balance(D, n) == pytest.approx(70)          # d = -0.8333: 80 - 30 x 0.3333
    # D-66 counts, D-67 does not
    assert readiness.hrv_balance(D, hrv_nights(5, long_backs=range(60, 67))) == pytest.approx(65)
    assert readiness.hrv_balance(D, hrv_nights(5, long_backs=range(61, 68))) is None


def test_hrv_balance_ignores_the_era_until_m14():
    n = hrv_nights(5)
    for b in range(7, 14):
        n[day(b)]["era"] = "oura"
    assert readiness.hrv_balance(D, n) == pytest.approx(65)


def balance(nights_at: dict) -> dict:
    return {b: {"tst_s": t} for b, t in nights_at.items()}


def test_sleep_balance_needs_10_nights():
    assert readiness.sleep_balance(D, nights_with(balance({b: 6.5 * H for b in range(9)}))) is None
    # 10 nights 30 min short: 5 h x 14 / 10 = 7 h -> 60
    assert readiness.sleep_balance(D, nights_with(balance({b: 6.5 * H for b in range(10)}))) == pytest.approx(60)
    # 14 nights, 10 at 6.5 h and 4 at 8 h (no credit): 5 h -> 100 - 1.5 / 3.5 x 40 = 82.86
    nights = balance({**{b: 6.5 * H for b in range(10)}, **{b: 8 * H for b in range(10, 14)}})
    assert readiness.sleep_balance(D, nights_with(nights)) == pytest.approx(82.857, abs=1e-3)
    # D-14 is outside: 9 nights inside (D-5 ... D-13)
    assert readiness.sleep_balance(D, nights_with(balance({b: 6.5 * H for b in range(5, 15)}), {0: {}})) is None


def test_sleep_balance_knots():
    for hours_short, expected in ((0.25, 100), (1.0, 0), (0.75, 30)):   # debts 3.5, 14, 10.5 h over 14 nights
        n = nights_with(balance({b: (7 - hours_short) * H for b in range(14)}))
        assert readiness.sleep_balance(D, n) == pytest.approx(expected)


def early(values: dict) -> dict:
    return {b: {"early_ln_rmssd": v} for b, v in values.items()}


def test_early_hrv():
    history = {b: 3.0 for b in range(1, 8)}
    assert readiness.early_hrv(D, nights_with(early({**history, 0: 3.0}))) == pytest.approx(90)
    assert readiness.early_hrv(D, nights_with(early({**history, 0: 2.9}))) == pytest.approx(35)   # d = -2
    assert readiness.early_hrv(D, nights_with(early({**history, 0: None}))) is None
    six = {b: 3.0 for b in range(1, 7)}
    assert readiness.early_hrv(D, nights_with(early({**six, 0: 3.0}))) is None


def plateaus(count: int, tonight: float) -> dict:
    """count earlier nights at 34.0 C (D-count ... D-1) and D at tonight."""
    return {**{b: {"skin_plateau": 34.0} for b in range(1, count + 1)}, 0: {"skin_plateau": tonight}}


def test_body_temperature_needs_about_14_nights():
    # 14 earlier: deviations exist for D-7 ... D-1 (7 earlier plateaus each), all 0 -> spread floor 0.1
    assert readiness.body_temperature(D, nights_with(plateaus(14, 34.15))) == pytest.approx(50)   # d = -1.5
    assert readiness.body_temperature(D, nights_with(plateaus(13, 34.15))) is None               # 6 deviations
    assert readiness.body_temperature(D, nights_with(plateaus(14, 33.7))) == 100                 # lower: no cost


def test_temperature_deviation_from_the_plateaus_of_28_days():
    n = nights_with(plateaus(14, 34.5))
    n[day(3)]["skin_plateau"] = 35.0                                  # median of D-28 ... D-1 stays 34.0
    assert readiness.deviation(D, n) == pytest.approx(0.5)
    assert readiness.deviation(day(7), n) == 0 and readiness.deviation(day(8), n) is None
    assert readiness.deviation(day(40), n) is None


def test_body_temperature_falls_back_to_ouras_deviation():
    n = nights_with({b: {"temperature_deviation": 0.0} for b in range(1, 8)}, {0: {"temperature_deviation": 0.2}},
                    era="oura")
    assert readiness.body_temperature(D, n) == pytest.approx(35)          # d = -2
    n[day(0)]["temperature_deviation"] = None
    assert readiness.body_temperature(D, n) is None


def test_a_plateau_without_7_earlier_falls_back_to_ouras_deviation():
    """Review c823757e B2 (5.2): tonight's plateau, 3 earlier plateaus, Oura's deviation 0.3 -> 0.3, not None."""
    n = nights_with(plateaus(3, 34.5), era="oura")
    n[day(0)]["temperature_deviation"] = 0.3
    assert readiness.deviation(D, n) == 0.3
    ring = nights_with(plateaus(3, 34.5))                    # the ring era stores no deviation of Oura's
    assert readiness.deviation(D, ring) is None
    n7 = nights_with(plateaus(7, 34.5), era="oura")
    n7[day(0)]["temperature_deviation"] = 0.3
    assert readiness.deviation(D, n7) == pytest.approx(0.5)  # 7 earlier: the plateau's own deviation wins


def test_readiness_needs_resting_hr_and_hrv_balance():
    tonight_tst = balance({b: 6.5 * H for b in range(10)})
    n = nights_with(rhr_history(), {0: {"lowest_hr": 50}}, hrv_nights_layers(), tonight_tst)
    # resting HR 90, HRV balance 65, sleep balance 60; the sleep score needs two contributors besides TST: none
    assert scores.score("readiness", D, n) == (72, {"resting_heart_rate": 90, "hrv_balance": 65,
                                                    "body_temperature": None, "early_hrv": None, "recovery_index": None,
                                                    "sleep_balance": 60, "previous_night": None})
    del n[day(0)]["lowest_hr"]
    assert scores.score("readiness", D, n)[0] is None


def test_previous_night_is_the_own_sleep_score():
    n = nights_with(rhr_history(), {0: {"lowest_hr": 50, "efficiency": 85, "latency_s": 600}}, hrv_nights_layers(),
                    balance({b: 6.5 * H for b in range(10)}))
    # sleep: (2 x 83.33 + 100 + 100) / 4 = 91.67 -> 92; readiness (90 + 65 + 60 + 92) / 4 = 76.75
    assert scores.score("sleep", D, n)[0] == 92
    assert scores.score("readiness", D, n) == (77, {"resting_heart_rate": 90, "hrv_balance": 65,
                                                    "body_temperature": None, "early_hrv": None, "recovery_index": None,
                                                    "sleep_balance": 60, "previous_night": 92})


def hrv_nights_layers() -> dict:
    return {**{b: {"ln_rmssd": 3.0} for b in range(7, 14)}, **{b: {"ln_rmssd": 2.95} for b in range(5)}}


# --- V0: the synthetic export's planted effects ---

@pytest.fixture(scope="module")
def synthetic(seeded_db):
    from backend.src.database import DB_PATH

    conn = sqlite3.connect(f"file:{DB_PATH}?mode=ro", uri=True)
    conn.row_factory = sqlite3.Row
    rows = sa.main_nights(conn)["oura"]
    nights = {d: scores.features(conn, row, "oura") for d, row in rows.items()}
    alcohol = {datetime.fromisoformat(str(t)[:19]).date() + timedelta(days=1) for (t,) in conn.execute(
        "SELECT start_time FROM tag WHERE tag_type_code = ?", (TAG_CODES["alcohol"],))}
    conn.close()
    days = sorted(nights)
    first = seeded_db["start"]
    total = (seeded_db["end"] - first).days + 1
    ill = {first + timedelta(days=int(total * f) + k) for f in (0.35, 0.75)
           for k in range(KNOWN_EFFECTS["illness"]["days"])}
    return nights, days, alcohol, ill


def test_v0_illness_lowers_own_readiness(synthetic):
    nights, days, _, ill = synthetic
    own = {d: scores.score("readiness", d, nights)[0] for d in days}
    sick = [own[d] for d in days if d in ill and own[d] is not None]
    well = [own[d] for d in days if d not in ill and own[d] is not None]
    assert len(sick) >= 6 and len(well) >= 150
    assert mean(sick) < mean(well) - 20


def test_v0_alcohol_lowers_own_readiness_and_sleep(synthetic):
    nights, days, alcohol, ill = synthetic
    ready = {d: scores.score("readiness", d, nights)[0] for d in days}
    drank = [ready[d] for d in days if d in alcohol and d not in ill and ready[d] is not None]
    sober = [ready[d] for d in days if d not in alcohol and d not in ill and ready[d] is not None]
    assert len(drank) >= 20 and mean(drank) < mean(sober) - 5
    slept = {d: scores.score("sleep", d, nights)[0] for d in days}
    assert mean(slept[d] for d in days if d in alcohol and slept[d] is not None) < mean(
        slept[d] for d in days if d not in alcohol and slept[d] is not None)


def test_plateau_and_deviation_equal_raw_metrics_on_single_era_data(synthetic):
    """Choice 8 (review c823757e item 4): re-implemented, not called; on one era both give the same numbers."""
    from backend.src import raw_metrics
    from backend.src.database import engine

    nights, days, _, _ = synthetic
    with engine.connect() as conn:
        raw = raw_metrics.load(conn, ["skin_temp", "skin_temp_deviation"], days[0], days[-1])
    theirs = {k: {pd_day: v for pd_day, v in raw[k].dropna().items()} for k in ("skin_temp", "skin_temp_deviation")}
    own = {d: {**n, "temperature_deviation": None} for d, n in nights.items()}   # the plateau rule only, no fallback
    plateau = {d: n["skin_plateau"] for d, n in own.items() if n["skin_plateau"] is not None}
    deviation = {d: v for d in days if (v := readiness.deviation(d, own)) is not None}
    assert len(plateau) >= 70 and len(deviation) >= 60        # 74 and 67 nights on the seeded export
    assert plateau.keys() == theirs["skin_temp"].keys() and deviation.keys() == theirs["skin_temp_deviation"].keys()
    assert all(plateau[d] == pytest.approx(theirs["skin_temp"][d], abs=1e-9) for d in plateau)
    assert all(deviation[d] == pytest.approx(theirs["skin_temp_deviation"][d], abs=1e-9) for d in deviation)


# --- own-3: recovery_index in the readiness mean, early HRV out of it (weight 0, since own-2) ---

def low_night(start_h, wake_h=8.0, count=6):
    """`count` HR windows from 01:00, all 50 but the first at `start_h` hours after 23:00 (48); wake at wake_h."""
    t0 = datetime.combine(D - timedelta(days=1), time(23, 0))
    others = [(t0 + timedelta(minutes=-60 + 5 * k), 50.0) for k in range(count - 1)]
    return {0: {"hr": others + [(t0 + timedelta(hours=start_h), 48.0)], "final_wake": t0 + timedelta(hours=wake_h)}}


@pytest.mark.parametrize("hours, expected", [(-0.5, 0), (0, 0), (1.5, 25), (3, 50), (5.7, 95), (6, 100), (6.5, 100),
                                             (8, 100)])
def test_recovery_index_curve(hours, expected):
    assert readiness.recovery_index(D, nights_with(low_night(8 - hours))) == pytest.approx(expected)


def test_recovery_index_tied_minimum_takes_the_first_window():
    n = nights_with(low_night(5))                                    # 48 at 3 h before the wake
    t0 = datetime.combine(D - timedelta(days=1), time(23, 0))
    n[D]["hr"] += [(t0 + timedelta(hours=7), 48.0), (t0 + timedelta(hours=7.5), 49.0)]
    assert readiness.recovery_index(D, n) == pytest.approx(50)


def test_recovery_index_needs_6_hr_values_and_a_final_wake():
    assert readiness.recovery_index(D, nights_with(low_night(5, count=5))) is None
    assert readiness.recovery_index(D, nights_with(low_night(5, count=6))) == pytest.approx(50)
    assert readiness.recovery_index(D, nights_with(low_night(5), {0: {"final_wake": None}})) is None
    assert readiness.recovery_index(D, nights_with({0: {}})) is None


def test_own3_recovery_index_counts_and_is_not_required():
    # resting HR 90, HRV balance 65, sleep balance 60, previous night 92 (307) and recovery 0 or 100: / 5; none: / 4
    layers = (rhr_history(), {0: {"lowest_hr": 50, "efficiency": 85, "latency_s": 600}}, hrv_nights_layers(),
              balance({b: 6.5 * H for b in range(10)}))
    for low, total, value in ((low_night(8), 61, 0), (low_night(0), 81, 100), ({}, 77, None)):
        score, parts = scores.score("readiness", D, nights_with(*layers, low))
        assert (score, parts["recovery_index"]) == (total, value)
    assert "recovery_index" not in readiness.c.READINESS_REQUIRED


def test_own3_version_and_early_hrv_weight():
    assert scores.version() == "own-3" and sa._value_ok("version", scores.version())
    assert readiness.c.READINESS_WEIGHTS["early_hrv"] == 0
    assert {k for k, w in readiness.c.READINESS_WEIGHTS.items() if w == 1} == {
        "resting_heart_rate", "hrv_balance", "body_temperature", "recovery_index", "sleep_balance", "previous_night"}
    assert set(readiness.c.READINESS_WEIGHTS.values()) == {0, 1}


@pytest.mark.parametrize("tonight", [3.0, None, 2.0, 4.5])  # 90, missing, 0 (d = -20), 100 (d = +30)
def test_early_hrv_never_moves_readiness(tonight):
    # resting HR 90, HRV balance 65, sleep balance 60, previous night 92: (90 + 65 + 60 + 92) / 4 = 76.75 -> 77
    n = nights_with(rhr_history(), {0: {"lowest_hr": 50, "efficiency": 85, "latency_s": 600}}, hrv_nights_layers(),
                    balance({b: 6.5 * H for b in range(10)}), early({**{b: 3.0 for b in range(1, 8)}, 0: tonight}))
    total, parts = scores.score("readiness", D, n)
    assert total == 77
    assert "early_hrv" in parts and parts["early_hrv"] == {3.0: 90, None: None, 2.0: 0, 4.5: 100}[tonight]


def test_sleep_golden_vector_unchanged():
    # the sleep worked example of test_previous_night_is_the_own_sleep_score, by hand: (2 x 83.33 + 100 + 100) / 4
    n = nights_with(rhr_history(), {0: {"lowest_hr": 50, "efficiency": 85, "latency_s": 600}}, hrv_nights_layers(),
                    balance({b: 6.5 * H for b in range(10)}))
    assert sleep.raw_score(D, n)[0] == pytest.approx(275 / 3)
    assert scores.score("sleep", D, n)[0] == 92


def test_own3_changes_the_package_hash(tmp_path):
    """A temporary repo of the real scores package and script: own-3 and the same files at own-2 hash apart."""
    real = Path(sa.__file__).resolve().parents[3]
    root = tmp_path / "repo"
    shutil.copytree(real / "backend/src/scores", root / "backend/src/scores",
                    ignore=shutil.ignore_patterns("__pycache__"))
    (root / sa.SCRIPT).parent.mkdir(parents=True)
    shutil.copy(real / sa.SCRIPT, root / sa.SCRIPT)
    subprocess.run(["git", "init", "-q"], cwd=root, check=True)
    subprocess.run(["git", "add", "backend"], cwd=root, check=True)
    own3 = sa.package_sha256(root)
    consts = root / "backend/src/scores/constants.py"
    text = consts.read_text()
    assert '"own-3"' in text and '"recovery_index": 1,' in text
    consts.write_text(text.replace('"own-3"', '"own-2"').replace('"recovery_index": 1,', '"recovery_index": 0,'))
    assert sa.package_sha256(root) != own3
