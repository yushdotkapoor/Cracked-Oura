"""
Activity (design 3.8; amendment 2026-12-18 b): the two adapters, the day measures and the three contributors.
Every expected value is worked out by hand in the comments.
"""

from datetime import date, datetime, timedelta

import pytest

from backend.src import scores
from backend.src.scores import activity as a

D = date(2026, 6, 2)
MIN = timedelta(minutes=1)


def at(h, m=0, day=D) -> datetime:
    return datetime.combine(day, datetime.min.time()) + timedelta(hours=h, minutes=m)


def span(first: datetime, count: int, active=False) -> dict:
    return {first + i * MIN: (True, active, True) for i in range(count)}


# --- The adapters ---

def test_oura_adapter_worn_is_class_not_0_and_active_is_met_above_1_5():
    start = "2026-06-02T00:00:00.000-05:00"
    row = {"met": [{"timestamp": f"2026-06-02T00:{m:02d}:00-05:00", "value": v}
                   for m, v in enumerate([1.6, 1.5, 3.0, 1.6, 1.6, 2.0, 0.9])],
           "class_5_min": {"interval": 300, "timestamp": start, "items": [0, 2]}}
    # Minutes 0-4 sit in class bin 0 (non-wear), 5-6 in bin 1 (class 2, worn).
    assert a.oura_minutes([row]) == {
        at(0, 0): (False, True, True), at(0, 1): (False, False, True), at(0, 2): (False, True, True),
        at(0, 3): (False, True, True), at(0, 4): (False, True, True), at(0, 5): (True, True, True),
        at(0, 6): (True, False, True)}


def test_oura_adapter_reads_the_importers_stored_lists():
    row = {"met": [{"timestamp": "2026-06-02T00:00:00", "value": 2.0}],
           "class_5_min": [{"timestamp": "2026-06-02T00:00:00", "value": 3}]}
    assert a.oura_minutes([row]) == {at(0): (True, True, True)}


def test_ring_adapter_worn_bit_i_is_minute_i_and_slot_bits_2i_2i1_are_its_slots():
    # Minute 0: slots 0, 1 known, 15/14 s; minute 1: slots 2, 3 known, both >= 15; minute 2: no slot known;
    # minute 3: only slot 6 known, >= 15; minute 4: only slot 9 known, < 15.
    rows = [{"timestamp": "2026-06-02 10:05:00.000000", "worn_mask": 0b10011,
             "known_mask": 0b10_0100_1111, "motion15_mask": 0b00_0100_1101}]
    assert a.ring_minutes(rows) == {at(10, 5): (True, False, True), at(10, 6): (True, True, True),
                                    at(10, 7): (False, False, False), at(10, 8): (False, True, True),
                                    at(10, 9): (True, False, True)}


@pytest.mark.parametrize("known, motion15, active, motion_known", [
    (0b11, 0b11, True, True),     # both slots known, 15 / 15 s
    (0b01, 0b01, True, True),     # one known, 15 s
    (0b10, 0b10, True, True),     # the other one known, 15 s
    (0b01, 0b00, False, True),    # one known, 14 s
    (0b00, 0b00, False, False),   # none known: motion unknown, not active
    (0b11, 0b01, False, True),    # both known, 15 / 14 s
    (0b11, 0b10, False, True),    # both known, 14 / 15 s
])
def test_the_v1_active_rule_on_read(known, motion15, active, motion_known):
    """D-2 (b): active when at least one slot is known and every known slot has >= 15 s."""
    assert a.ring_active(known, motion15) == (active, motion_known)


# --- The measures ---

def test_worked_example_of_the_day_measures():
    """
    Worn 07:00-18:59 (720 min); a sleep session 01 Jun 23:00 - 02 Jun 07:30 removes 07:00-07:29: 690 worn waking.
    Active (worn): 09:10, 09:11 (a run of 2: hour 9 moved); 10:10, 10:12, 10:59 and 11:00 (no run of 2 inside one
    hour: hours 10 and 11 not moved); 12:00-12:04 (hour 12 moved). 07:10 is active but asleep, 20:30 active but
    not worn: neither counts. Active = 2 + 3 + 1 + 5 = 11.
    Hour 7 has 30 worn waking minutes (< 45): not eligible. Hours 8-18 are eligible: 11. Moved 2, sedentary 9.
    """
    minutes = span(at(7), 12 * 60)
    for t in (at(9, 10), at(9, 11), at(10, 10), at(10, 12), at(10, 59), at(11, 0), at(7, 10),
              *(at(12, i) for i in range(5))):
        minutes[t] = (True, True, True)
    minutes[at(20, 30)] = (False, True, True)
    for t in (at(13, i) for i in range(10)):
        minutes[t] = (True, False, False)                  # worn, motion unknown: worn but not motion-known
    sleeps = [(at(23, 0, D - timedelta(days=1)), at(7, 30))]
    assert a.measures(D, minutes, sleeps) == {"worn_min": 690, "active_min": 11, "motion_known_min": 680,
                                              "eligible_hours": 11, "moved_hours": 2, "sedentary_hours": 9,
                                              "valid": True}


@pytest.mark.parametrize("worn, valid", [(599, False), (600, True)])
def test_a_valid_day_needs_600_worn_waking_minutes(worn, valid):
    assert a.measures(D, span(at(6), worn), [])["valid"] is valid


@pytest.mark.parametrize("worn, eligible", [(44, 0), (45, 1)])
def test_an_eligible_hour_needs_45_worn_minutes(worn, eligible):
    assert a.measures(D, span(at(9), worn), [])["eligible_hours"] == eligible


def test_a_moved_hour_needs_two_consecutive_active_minutes():
    alternate = {at(9, i): (True, i % 2 == 0, True) for i in range(60)}
    assert a.measures(D, alternate, [])["moved_hours"] == 0
    alternate[at(9, 1)] = (True, True, True)                     # 09:00, 09:01, 09:02 now a run
    assert a.measures(D, alternate, [])["moved_hours"] == 1


def test_the_day_is_local_midnight_to_midnight_and_a_minute_at_a_session_end_is_waking():
    minutes = {at(23, 59, D - timedelta(days=1)): (True, True, True), at(0): (True, True, True),
               at(7): (True, True, True)}
    m = a.measures(D, minutes, [(at(0), at(7))])
    assert (m["worn_min"], m["active_min"]) == (1, 1)      # only 07:00: 23:59 is the day before, 00:00 asleep


# --- The score ---

def history(day=D, era="ring", **today):
    """D-1 ... D-7 valid; active 100, 120, 80, 110, 90, 130, 100 (median 100); sedentary 8, 10, 9, 7, 9, 11, 8
    (median 9, |dev| 1, 1, 0, 2, 0, 2, 1: MAD 1, spread 1.4826)."""
    days = {}
    for back, (act, sed) in enumerate(zip((100, 120, 80, 110, 90, 130, 100), (8, 10, 9, 7, 9, 11, 8)), 1):
        days[day - timedelta(days=back)] = {"worn_min": 800, "active_min": act, "eligible_hours": 14,
                                            "moved_hours": 14 - sed, "sedentary_hours": sed, "valid": True,
                                            "era": era}
    days[day] = {"worn_min": 800, "valid": True, "era": era, **today}
    return days


def test_worked_example_of_the_score():
    """
    D: active 80, eligible 22, moved 12, sedentary 10.
    meet_daily_targets: q = 80 / 100 = 0.8 -> (0.8 - 0.5) / 0.5 x 100 = 60.
    move_every_hour: s = 12 / 22 = 0.54545 -> 9.0909 -> 9.
    stay_active: d = (9 - 10) / 1.4826 = -0.67449 -> 80 + 30 x (-0.67449 + 0.5) = 74.765 -> 75.
    Score: (60 + 9.0909 + 74.765) / 3 = 47.952 -> 48.
    """
    days = history(active_min=80, eligible_hours=22, moved_hours=12, sedentary_hours=10)
    assert scores.score("activity", D, days) == (48, {"stay_active": 75, "move_every_hour": 9,
                                                      "meet_daily_targets": 60})


def test_worked_example_at_the_top():
    """active 150 (q 1.5 -> 100), 10 of 10 hours moved (100), 0 sedentary (d = 6.07 -> 100): 100."""
    days = history(active_min=150, eligible_hours=10, moved_hours=10, sedentary_hours=0)
    assert scores.score("activity", D, days) == (100, {"stay_active": 100, "move_every_hour": 100,
                                                       "meet_daily_targets": 100})


def test_an_invalid_day_has_no_score():
    days = history(active_min=80, eligible_hours=22, moved_hours=12, sedentary_hours=10)
    days[D]["valid"] = False
    assert scores.score("activity", D, days) == (None, dict.fromkeys(a.CONTRIBUTORS))


def test_six_valid_days_are_not_a_baseline_and_other_eras_and_invalid_days_do_not_count():
    days = history(active_min=80, eligible_hours=22, moved_hours=12, sedentary_hours=10)
    days[D - timedelta(days=7)]["valid"] = False
    assert scores.score("activity", D, days) == (None, {"stay_active": None, "move_every_hour": 9,
                                                        "meet_daily_targets": None})
    days[D - timedelta(days=7)].update(valid=True, era="oura")
    assert scores.score("activity", D, days)[0] is None
    days[D - timedelta(days=7)]["era"] = "ring"
    assert scores.score("activity", D, days)[0] == 48


def test_stay_active_spread_floor_is_1_hour():
    """Seven identical days (sedentary 9, MAD 0): spread = the 1 h floor. D sedentary 10: d = -1 -> 80 - 15 = 65
    (a 0.5 h floor would give d = -2 -> 35)."""
    days = history(active_min=100, eligible_hours=14, moved_hours=4, sedentary_hours=10)
    for back in range(1, 8):
        days[D - timedelta(days=back)].update(sedentary_hours=9, moved_hours=5)
    assert a.stay_active(D, days) == pytest.approx(65)


def test_the_baselines_reach_back_60_days_and_no_further():
    """The seven valid days at D-54 ... D-60 are the baseline (a 30-day window would have none); a day at D-61
    with active 1000 and sedentary 0 is outside it."""
    days = {D - timedelta(days=54 + k): m for k, m in enumerate(history().values()) if k < 7}
    for m in days.values():
        m["era"] = "ring"
    days[D - timedelta(days=61)] = {"worn_min": 800, "active_min": 1000, "eligible_hours": 14, "moved_hours": 14,
                                    "sedentary_hours": 0, "valid": True, "era": "ring"}
    days[D] = {"worn_min": 800, "valid": True, "era": "ring", "active_min": 80, "eligible_hours": 22,
               "moved_hours": 12, "sedentary_hours": 10}
    assert scores.score("activity", D, days) == (48, {"stay_active": 75, "move_every_hour": 9,
                                                      "meet_daily_targets": 60})


def test_no_eligible_hour_leaves_move_every_hour_out_of_the_mean():
    """meet 60 and stay_active: sedentary 0 -> d = 9 / 1.4826 -> 100. (60 + 100) / 2 = 80."""
    days = history(active_min=80, eligible_hours=0, moved_hours=0, sedentary_hours=0)
    assert scores.score("activity", D, days) == (80, {"stay_active": 100, "move_every_hour": None,
                                                      "meet_daily_targets": 60})


def test_activity_has_its_own_version_and_sleep_readiness_keep_own_2():
    from backend.src.devtools import score_agreement as sa

    assert scores.activity_version() == "own-activity-1" and sa._value_ok("version", scores.activity_version())
    assert scores.version() == "own-3"
    assert not sa._value_ok("version", "own-activity-x") and not sa._value_ok("version", "activity-1")
