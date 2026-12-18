# WP-OS2, the sleep/wake candidates (backend/src/scores/sleepwake.py): items-motion-1 (A) and own-sw-1 (B) on the
# shared binary slots, and their shared outputs. Synthetic data only.
#
# Every expected value is written out by hand (labels, onsets, durations, counts); none is computed by calling the
# code under test. Slots: M moving, S still, U unknown. Minutes: W wake, Z sleep (asleep), U unknown.

from datetime import datetime, timedelta

import pytest

from backend.src.scores import night, sleepwake as sw

M, S, U = True, False, None
W, Z = True, False
T0 = datetime(2026, 1, 9, 23, 0)


def at(minutes: float) -> datetime:
    return T0 + timedelta(minutes=minutes)


# --- candidate A: items-motion-1 ---

@pytest.mark.parametrize("epoch, expected", [
    ([M] * 3 + [S] * 7, Z),              # m = 3
    ([M] * 4 + [S] * 6, W),              # m = 4
    ([M] * 2 + [S] * 3 + [U] * 5, W),    # known 5, m = 2 x 10 / 5 = 4
    ([M] * 1 + [S] * 4 + [U] * 5, Z),    # known 5, m = 2
    ([M] * 4 + [U] * 6, U),              # known 4: unknown
])
def test_a_epoch_rule(epoch, expected):
    assert sw.minutes_a(epoch, 300) == [expected] * 5


def test_a_ignores_a_partial_last_epoch():
    slots = [S] * 10 + [M] * 9
    assert sw.minutes_a(slots, 570) == [Z] * 5     # 19 slots: one full epoch; the partial one adds no minute
    assert sw.minutes_a(slots + [M], 600) == [Z] * 5 + [W] * 5


# --- candidate B: own-sw-1 ---

def test_b_minute_values_and_one_slot_scaling():
    assert sw.activity([M, S, M, U, U, S, U, U, M, M, M]) == [1, 2, 0, None, 2, 2]


def test_b_threshold_at_s_3():
    assert sw.wake_candidates([1, 1, 0, 0, 0, 0, 0])[4] is False   # S = 2 x 7 / 7 = 2
    assert sw.wake_candidates([1, 1, 1, 0, 0, 0, 0])[4] is True    # S = 3
    assert sw.wake_candidates([U, U, 1, 1, 0, 0, 0])[4] is False   # S = 2 x 7 / 5 = 2.8
    assert sw.wake_candidates([U, U, U, 1, 1, 0, 0])[4] is True    # S = 2 x 7 / 4 = 3.5


def test_b_needs_4_known_minutes():
    assert sw.wake_candidates([U, U, U, 2, 2, 2, U])[4] is None    # known 3
    assert sw.wake_candidates([U, U, 0, 0, 0, 0, U])[4] is False   # known 4


def test_b_window_edges():
    # j = 5 sees j-4 ... j+2 = 1 ... 7: minute 0 (j-5) and minute 8 (j+3) are outside
    a = [2, 0, 0, 0, 0, 0, 0, 0, 2]
    assert sw.wake_candidates(a)[5] is False
    assert sw.wake_candidates([0, 2, 0, 0, 0, 0, 0, 0, 0])[5] is False   # j-4 counts: 2 x 7 / 7 = 2
    assert sw.wake_candidates([0, 2, 0, 0, 0, 0, 0, 1, 0])[5] is True    # and j+2: 3 x 7 / 7 = 3
    # inside the window only: minute 0 has minutes 0 ... 2 (3 known, unknown); minute 1 has 0 ... 3 (4 known)
    assert sw.wake_candidates([2, 2, 2, 0, 0])[:2] == [None, True]      # minute 1: 6 x 7 / 4 = 10.5
    assert sw.wake_candidates([0, 0, 0, 0, 1])[4] is False              # minute 4: 0 ... 4, 1 x 7 / 5 = 1.4


def test_b_window_edge_at_j_minus_4_counts():
    assert sw.wake_candidates([0, 2, 0, 0, 0, 1, 0, 0, 0])[5] is True    # 3 x 7 / 7 = 3


@pytest.mark.parametrize("labels, expected", [
    ([W] * 3 + [Z] * 3, [W] * 3 + [Z] * 3),
    ([W] * 4 + [Z] * 3, [W] * 5 + [Z] * 2),
    ([W] * 9 + [Z] * 4, [W] * 10 + [Z] * 3),
    ([W] * 10 + [Z] * 4, [W] * 13 + [Z] * 1),
    ([W] * 10 + [Z, W, Z, Z], [W] * 10 + [W, W, Z, Z]),     # a wake minute ends the conversion
    ([W] * 4 + [U, Z, Z], [W] * 4 + [U, Z, Z]),             # unknown breaks the run
    ([W] * 2 + [U] + [W] * 2 + [Z], [W] * 2 + [U] + [W] * 2 + [Z]),
])
def test_rescoring(labels, expected):
    assert sw.rescore(labels) == expected


# HR windows (Oura alignment: [t, t + 5 min)); 30 minutes of sleep, one moving slot in minute 26
def hr_case(last_bpm=60, values=6, moving_slot=52):
    hr = [(at(5 * k), 50) for k in range(values - 1)] + [(at(25), last_bpm)]
    slots = [S] * 60
    if moving_slot is not None:
        slots[moving_slot] = M
    return sw.hr_rule([Z] * 30, slots, hr, T0, 1800)


def test_hr_rule_at_plus_10_with_motion():
    assert hr_case() == [Z] * 25 + [W] * 5          # median 50, the window 25-30 at 60 with slot 52 moving
    assert hr_case(last_bpm=59) == [Z] * 30


def test_hr_rule_needs_motion_in_the_window():
    assert hr_case(moving_slot=None) == [Z] * 30
    assert hr_case(moving_slot=49) == [Z] * 30       # slot 49 is in minute 24, the window before
    assert hr_case(moving_slot=50) == [Z] * 25 + [W] * 5
    assert hr_case(moving_slot=59) == [Z] * 25 + [W] * 5


def test_hr_rule_needs_6_values():
    assert hr_case(values=5) == [Z] * 30             # [50 50 50 50 60]
    assert hr_case(values=6) == [Z] * 25 + [W] * 5


def test_hr_rule_median_counts_windows_starting_inside_the_night_only():
    hr = [(at(-5), 50)] + [(at(5 * k), 50) for k in range(4)] + [(at(25), 60)]
    assert sw.hr_rule([Z] * 30, [S] * 52 + [M] + [S] * 7, hr, T0, 1800) == [Z] * 30    # 5 values inside


def test_hr_rule_ring_alignment_picks_the_window_ending_at_its_stamp():
    raw = [{"timestamp": at(5 * k).isoformat(), "value": 50} for k in range(1, 7)]
    raw[-1]["value"] = 60                            # ring: stamped 23:30, covers 23:25-23:30
    labels = sw.hr_rule([Z] * 30, [S] * 52 + [M] + [S] * 7, night.covered(raw, "ring"), T0, 1800)
    assert labels == [Z] * 25 + [W] * 5


def test_hr_rule_leaves_wake_and_unknown_minutes():
    hr = [(at(5 * k), 50) for k in range(5)] + [(at(25), 70)]
    labels = [Z] * 25 + [W, U, Z, Z, Z]
    assert sw.hr_rule(labels, [M] * 60, hr, T0, 1800) == [Z] * 25 + [W, U, W, W, W]


# --- shared outputs ---

def test_onset_needs_10_sleep_minutes():
    assert sw.outputs([W] + [Z] * 9 + [W], T0, 660) == sw._NULL
    assert sw.outputs([W] + [Z] * 9 + [U] + [Z] * 9, T0, 1200) == sw._NULL
    out = sw.outputs([W] + [Z] * 9 + [W] + [Z] * 10 + [W], T0, 1320)
    assert (out["onset"], out["latency_s"], out["tst_s"], out["final_wake"]) == (at(11), 660, 600, at(21))


def test_outputs_by_hand():
    minutes = [W, W, U] + [Z] * 10 + [W] * 6 + [Z] * 2 + [W] * 5 + [Z] + [W, U]
    out = sw.outputs(minutes, T0, 1800)
    # onset 3, final wake 27; inside: 13 sleep, 11 wake (runs of 6 and 5); known 27 minutes
    assert out == {"tst_s": 780, "efficiency": 43, "latency_s": 180, "waso_s": 660, "awake_time_s": 840,
                   "awakenings": 1, "onset": at(3), "final_wake": at(27)}
    assert out["awake_time_s"] + out["tst_s"] == 27 * 60


def test_awakenings_count_runs_over_5_minutes():
    base = [Z] * 10
    assert sw.outputs(base + [W] * 5 + [Z], T0, 960)["awakenings"] == 0
    assert sw.outputs(base + [W] * 6 + [Z], T0, 1020)["awakenings"] == 1
    assert sw.outputs(base + [W] * 3 + [U] + [W] * 3 + [Z], T0, 1080)["awakenings"] == 0


def test_efficiency_rounds_half_up():
    assert sw.outputs([Z] * 10, T0, 1200)["efficiency"] == 50       # 600 / 1200
    assert sw.outputs([Z] * 10, T0, 1600)["efficiency"] == 38       # 37.5
    assert sw.outputs([Z] * 10, T0, 1601)["efficiency"] == 37       # 37.48


# --- candidate(): coverage and the whole chain ---

def night_of(slots, hr=()):
    return {"slots": slots, "time_in_bed_s": 30 * len(slots), "start": T0, "hr": list(hr)}


def test_coverage_80_percent():
    slots = [S] * 80 + [U] * 20
    assert sw.candidate("items-motion-1", night_of(slots))["tst_s"] == 2400           # 10 epochs: 8 still, 2 unknown
    assert sw.candidate("items-motion-1", night_of(slots))["moving_share"] == 0
    low = [S] * 79 + [U] * 21
    assert sw.candidate("items-motion-1", night_of(low)) == {**sw._NULL, "moving_share": None}
    assert sw.candidate("own-sw-1", night_of(low)) == {**sw._NULL, "moving_share": None}


def test_candidate_a_on_a_night():
    # epochs: awake (5 moving), 6 still, awake (4 moving of 8 known), still
    slots = [M] * 5 + [S] * 5 + [S] * 60 + [M] * 4 + [S] * 4 + [U] * 2 + [S] * 10
    out = sw.candidate("items-motion-1", night_of(slots))
    assert out == {"tst_s": 2100, "efficiency": 78, "latency_s": 300, "waso_s": 300, "awake_time_s": 600,
                   "awakenings": 0, "onset": at(5), "final_wake": at(45), "moving_share": 9 / 88}


def test_candidate_b_on_a_night():
    # 20 minutes: minutes 0-1 both slots moving, then still
    slots = [M] * 4 + [S] * 36
    out = sw.candidate("own-sw-1", night_of(slots))
    # a = 2 2 0 ...; S_0 unknown (3 known), S_1 = 4 x 7 / 4 = 7, S_2 = 4 x 7 / 5 = 5.6, S_3 = 28 / 6 = 4.67,
    # S_4 = 28 / 7 = 4, S_5 = 2 x 7 / 7 = 2: wake 1-4, then rescoring after 4 wake turns minute 5 to wake
    assert (out["onset"], out["latency_s"], out["tst_s"], out["awake_time_s"]) == (at(6), 360, 840, 300)
    assert out["moving_share"] == 0.1


def test_candidate_rejects_unknown_names_and_empty_nights():
    with pytest.raises(ValueError):
        sw.candidate("ring-motion-1", night_of([S] * 20))
    assert sw.candidate("own-sw-1", {"slots": [], "time_in_bed_s": None, "start": None})["tst_s"] is None


# --- the ring-era adapter runs the stored session's candidate ---

def ring_row(version):
    return {"day": "2026-01-10", "bedtime_start": "2026-01-09 23:00:00", "bedtime_end": "2026-01-09 23:15:00",
            "time_in_bed": 900, "movement_30_sec": {"interval": 30, "timestamp": "2026-01-09T23:00:00",
                                                    "items": [1] * 30},
            "hr_data": [], "hrv_data": [], "sleep_algorithm_version": version,
            "total_sleep_duration": 1, "efficiency": 1, "latency": 1}


def test_ring_features_come_from_the_candidate_not_the_stored_columns():
    a = night.features(None, ring_row("ring-motion-1"), "ring")   # not a candidate: the default, A
    assert (a["tst_s"], a["efficiency"], a["latency_s"], a["waso_s"], a["awakenings"]) == (900, 100, 0, 0, 0)
    assert (a["onset"], a["final_wake"], a["midpoint"]) == (at(0), at(15), at(7.5))
    b = night.features(None, ring_row("own-sw-1"), "ring")        # B: minute 0 has 3 known minutes, unknown
    assert (b["tst_s"], b["latency_s"], b["onset"], b["midpoint"]) == (840, 60, at(1), at(8))
