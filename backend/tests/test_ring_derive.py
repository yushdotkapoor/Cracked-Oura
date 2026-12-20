# Tests for backend/src/ring/derive.py: design v3, F2 and I1 WP3d, with amendments 1, 2, 3, 4, 10 and 11
# (amendment 10, SHA-256 c3c5e1f6...18ee, replaces 5 to 9; amendment 11, 12b248ae...1506, replaces
# rule 2 of amendment 10's F-5). The `interval` keyword is amendment 2, B-F3; the guard and its test lines are
# amendment 10, F-5 and amendment 11, plus one decision of the Project Agent (rule 8, labels only from written
# sessions); time_in_bed is amendment 4, N6, and the series amendment 10, F-1. Synthetic data only.
#
# Every expected value is written out by hand (times, bins, slot lists, averages, rounding); none is computed by
# calling the code under test. Times are UTC milliseconds built with calendar.timegm. The injected convert_ds
# reads each 0x76 bound as a millisecond offset from T0: derive treats convert_ds as opaque, so this only lets a
# test place a window to the millisecond.
#
# derive is pure, so this module does not use the ring_env fixture (design v3 amendment 1, I1-1).
from __future__ import annotations

import calendar
import hashlib
import random
from itertools import accumulate
from datetime import date, datetime, timedelta, timezone
from fractions import Fraction
from zoneinfo import ZoneInfo

import pytest

from backend.src.ingestion.timezones import TimezoneMap
from backend.src.models import SleepSession
from backend.src.ring import derive as derive_mod
from backend.src.ring.derive import ChunkRows, Sample, derive, half_up, movement_item
from backend.src.ring.layouts import (
    Battery,
    BedtimeWindow,
    Beats,
    HrvWindows,
    IbiAmplitude,
    Motion,
    SleepAcm,
    SleepTemperatures,
    Temperatures,
    TimeAnchor,
)

SERIAL = "SYNTHETIC0001"
SEC = 1_000
MIN = 60_000
HOUR = 3_600_000


def utc_ms(y, mo, d, h=0, mi=0, s=0, milli=0) -> int:
    return calendar.timegm((y, mo, d, h, mi, s)) * 1000 + milli


def one_zone(name: str) -> TimezoneMap:
    return TimezoneMap([(datetime(2020, 1, 1, tzinfo=timezone.utc), ZoneInfo(name))])


UTC_MAP = one_zone("UTC")
LISBON = one_zone("Europe/Lisbon")
NEW_YORK = one_zone("America/New_York")

T0 = utc_ms(2026, 6, 1)
W0 = utc_ms(2026, 6, 1, 22, 0)  # a window start on the 5-minute grid


def convert(record_id: int, value: int) -> int:
    return T0 + value


def bed(start_ms: int, end_ms: int) -> BedtimeWindow:
    return BedtimeWindow(start_ms - T0, end_ms - T0)


def run(samples, tz=UTC_MAP, interval=None) -> ChunkRows:
    return derive(samples, tz, SERIAL, convert, interval=interval)


def L(y, mo, d, h=0, mi=0, s=0) -> datetime:
    return datetime(y, mo, d, h, mi, s)


def window_sample(start_ms: int, end_ms: int, record_id: int = 900) -> Sample:
    return Sample(end_ms, record_id, bed(start_ms, end_ms))


def bounds(rows: ChunkRows) -> list[tuple[datetime, datetime]]:
    return [(s["bedtime_start"], s["bedtime_end"]) for s in rows.sessions]


def only_session(rows: ChunkRows) -> dict:
    assert len(rows.sessions) == 1
    return rows.sessions[0]


def motion_samples(start_ms: int, by_slot: dict[int, int], first_id: int = 1000) -> list[Sample]:
    """One 0x47 record in the middle of each listed 30-second slot of a window starting at start_ms."""
    return [
        Sample(start_ms + 30 * SEC * slot + 15 * SEC, first_id + n, Motion(seconds))
        for n, (slot, seconds) in enumerate(sorted(by_slot.items()))
    ]


def beats_record(at_ms: int, record_id: int, count: int, ibi: int = 1000, quality: int = 1) -> Sample:
    return Sample(at_ms, record_id, Beats(((ibi, quality),) * count))


def estimate(session: dict) -> tuple:
    return session["latency"], session["awake_time"], session["total_sleep_duration"], session["efficiency"]


# --- degenerate input ---

def test_no_samples_gives_no_rows():
    assert run([]) == ChunkRows([], [], [], [])


def test_samples_derive_does_not_use_give_no_rows():
    # A 0x47 outside a session feeds only its ring_activity_5min bin (own-scores 3.8): one moving, known slot.
    rows = run([Sample(W0, 1, TimeAnchor(1_780_000_000, 0)), Sample(W0 + SEC, 2, Motion(4))])
    assert rows == ChunkRows([], [], [], [], [(L(2026, 6, 1, 22, 0), 0, 1, 1, 0, 0b1, 0)])


def test_a_fixed_offset_zone_map_works():
    # The pipeline maps a zone name the server does not know to its fixed offset (design v3 amendment 2, B-E2).
    plus_5_30 = TimezoneMap([(datetime(2020, 1, 1, tzinfo=timezone.utc), timezone(timedelta(seconds=19_800)))])
    rows = derive([Sample(utc_ms(2026, 6, 1, 10, 0), 1, Battery(95, 4200))], plus_5_30, SERIAL, convert)
    assert rows.ring_battery == [(L(2026, 6, 1, 15, 30), 95)]


def test_an_empty_timezone_map_is_refused():
    with pytest.raises(ValueError):
        derive([], TimezoneMap(), SERIAL, convert)


def test_a_malformed_interval_is_refused():
    with pytest.raises(ValueError):
        run([], interval=(0,))


# --- rounding ---

def test_half_up_rounds_halves_up():
    assert half_up(Fraction(1, 2)) == 1
    assert half_up(Fraction(5, 2)) == 3      # round() gives 2
    assert half_up(Fraction(7, 2)) == 4
    assert half_up(Fraction(249, 100)) == 2
    assert half_up(Fraction(251, 100)) == 3
    assert half_up(0) == 0
    assert half_up(7) == 7


# --- 0x5d: batched stamping, drops, bins ---

def test_hrv_pairs_are_stamped_back_from_the_record_time_and_binned():
    # Record at 12:07:30 with three pairs: 11:57:30, 12:02:30, 12:07:30 -> bins 11:55, 12:00, 12:05.
    at = utc_ms(2026, 6, 1, 12, 7, 30)
    rows = run([Sample(at, 1, HrvWindows(((60, 40), (61, 41), (62, 42))))])
    assert rows.heart_rate == [
        (L(2026, 6, 1, 11, 55), 60, "rest"),
        (L(2026, 6, 1, 12, 0), 61, "rest"),
        (L(2026, 6, 1, 12, 5), 62, "rest"),
    ]


def test_pairs_with_zero_hr_or_zero_rmssd_are_dropped_without_moving_the_others():
    at = utc_ms(2026, 6, 1, 12, 7, 30)
    rows = run([Sample(at, 1, HrvWindows(((0, 40), (61, 0), (62, 42))))])
    assert rows.heart_rate == [(L(2026, 6, 1, 12, 5), 62, "rest")]


def test_a_pair_on_a_bin_edge_belongs_to_the_bin_that_starts_there():
    rows = run([
        Sample(utc_ms(2026, 6, 1, 12, 5), 1, HrvWindows(((70, 40),))),
        Sample(utc_ms(2026, 6, 1, 12, 4, 59, 999), 2, HrvWindows(((50, 40),))),
    ])
    assert rows.heart_rate == [(L(2026, 6, 1, 12, 0), 50, "rest"), (L(2026, 6, 1, 12, 5), 70, "rest")]


def test_two_hrv_samples_in_one_bin_the_later_wins():
    rows = run([
        Sample(utc_ms(2026, 6, 1, 12, 3), 1, HrvWindows(((70, 40),))),   # later, lower record id
        Sample(utc_ms(2026, 6, 1, 12, 1), 2, HrvWindows(((50, 40),))),
    ])
    assert rows.heart_rate == [(L(2026, 6, 1, 12, 0), 70, "rest")]


def test_two_hrv_samples_at_the_same_time_the_higher_record_id_wins():
    at = utc_ms(2026, 6, 1, 12, 2)
    rows = run([Sample(at, 9, HrvWindows(((66, 40),))), Sample(at, 5, HrvWindows(((55, 40),)))])
    assert rows.heart_rate == [(L(2026, 6, 1, 12, 0), 66, "rest")]


def test_hrv_bins_are_rest_also_outside_any_session():
    rows = run([Sample(utc_ms(2026, 6, 1, 15, 2), 1, HrvWindows(((58, 40),)))])
    assert rows.heart_rate == [(L(2026, 6, 1, 15, 0), 58, "rest")]


# --- temperature ---

def test_default_skin_temperature_source_is_0x75():
    assert derive_mod.SKIN_TEMP_SOURCE == "0x75"


def test_0x75_samples_are_stamped_30_s_apart_and_floored_to_the_second():
    at = utc_ms(2026, 6, 1, 3, 0, 30, 750)
    rows = run([
        Sample(at, 1, SleepTemperatures((36.1, 36.2, 36.3))),
        Sample(at, 2, Temperatures((33.0, 34.0))),  # ignored under "0x75"
    ])
    assert rows.temperature == [
        (L(2026, 6, 1, 2, 59, 30), 36.1),
        (L(2026, 6, 1, 3, 0, 0), 36.2),
        (L(2026, 6, 1, 3, 0, 30), 36.3),
    ]


def test_0x46_max_takes_the_largest_value_of_each_0x46_record(monkeypatch):
    monkeypatch.setattr(derive_mod, "SKIN_TEMP_SOURCE", "0x46-max")
    rows = run([
        Sample(utc_ms(2026, 6, 1, 3, 0, 10, 500), 1, Temperatures((33.5, 35.25, 34.0))),
        Sample(utc_ms(2026, 6, 1, 3, 1, 10), 2, Temperatures((30.0,))),
        Sample(utc_ms(2026, 6, 1, 3, 0, 30), 3, SleepTemperatures((36.0,))),  # ignored under "0x46-max"
    ])
    assert rows.temperature == [(L(2026, 6, 1, 3, 0, 10), 35.25), (L(2026, 6, 1, 3, 1, 10), 30.0)]


def test_an_unknown_skin_temperature_source_is_refused(monkeypatch):
    monkeypatch.setattr(derive_mod, "SKIN_TEMP_SOURCE", "0x69")
    with pytest.raises(ValueError):
        run([])


def test_two_temperatures_in_one_second_keep_the_earlier_one():
    rows = run([
        Sample(utc_ms(2026, 6, 1, 3, 0, 0, 700), 1, SleepTemperatures((37.0,))),
        Sample(utc_ms(2026, 6, 1, 3, 0, 0, 200), 2, SleepTemperatures((36.0,))),
    ])
    assert rows.temperature == [(L(2026, 6, 1, 3, 0, 0), 36.0)]


def test_two_temperatures_at_the_same_instant_keep_the_lower_record_id():
    at = utc_ms(2026, 6, 1, 3, 0, 0)
    rows = run([Sample(at, 2, SleepTemperatures((36.0,))), Sample(at, 1, SleepTemperatures((36.5,)))])
    assert rows.temperature == [(L(2026, 6, 1, 3, 0, 0), 36.5)]


# --- ring_battery ---

def test_battery_rows_are_floored_to_the_second_and_carry_the_percent():
    rows = run([
        Sample(utc_ms(2026, 6, 1, 10, 0, 0, 999), 1, Battery(95, 4200)),
        Sample(utc_ms(2026, 6, 1, 10, 0, 0, 100), 2, Battery(96, 4210)),  # same second, earlier: kept
        Sample(utc_ms(2026, 6, 1, 11, 0, 0), 3, Battery(90, 4100)),
    ])
    assert rows.ring_battery == [(L(2026, 6, 1, 10, 0, 0), 96), (L(2026, 6, 1, 11, 0, 0), 90)]
    assert derive_mod.BATTERY_CHARGING is False and derive_mod.BATTERY_IN_CHARGER is False


def test_two_battery_levels_at_the_same_instant_keep_the_lower_record_id():
    at = utc_ms(2026, 6, 1, 10, 0, 0)
    rows = run([Sample(at, 2, Battery(50, 3800)), Sample(at, 1, Battery(51, 3810))])
    assert rows.ring_battery == [(L(2026, 6, 1, 10, 0, 0), 51)]


# --- sessions: fields ---

def test_session_fields_for_a_window_without_other_data():
    end = utc_ms(2026, 6, 2, 6, 30)
    session = only_session(run([window_sample(W0, end)]))
    assert session["id"] == f"ring-{SERIAL}-{calendar.timegm((2026, 6, 1, 22, 0, 0))}"
    assert session["day"] == date(2026, 6, 2)
    assert session["bedtime_start"] == session["start_time"] == L(2026, 6, 1, 22, 0)
    assert session["bedtime_end"] == session["end_time"] == L(2026, 6, 2, 6, 30)
    assert session["time_in_bed"] == 30_600
    assert session["type"] == "long_sleep"
    assert session["sleep_algorithm_version"] == "ring-motion-2"
    assert session["hr_data"] == [] and session["hrv_data"] == []
    assert session["average_heart_rate"] is None and session["average_hrv"] is None
    assert session["lowest_heart_rate"] is None
    # 30,600 s = 1,020 slots, none with a 0x47 record: no estimate.
    assert session["movement_30_sec"] == {"interval": 30, "timestamp": "2026-06-01T22:00:00", "items": [None] * 1020}
    assert estimate(session) == (None, None, None, None)


def test_session_dict_has_every_sleep_session_column_and_the_always_null_ones_are_null():
    session = only_session(run([window_sample(W0, W0 + 8 * HOUR)]))
    assert set(session) == set(SleepSession.__table__.columns.keys())
    for name in ("deep_sleep_duration", "rem_sleep_duration", "light_sleep_duration", "sleep_phase_5_min",
                 "sleep_phase_30_sec", "average_breath", "restless_periods", "readiness", "period",
                 "sleep_score_delta", "readiness_score_delta", "low_battery_alert"):
        assert session[name] is None, name


def test_convert_ds_gets_the_record_id_and_the_raw_deciseconds():
    calls = []

    def recording(record_id, deciseconds):
        calls.append((record_id, deciseconds))
        return T0 + deciseconds * 100

    rows = derive([Sample(W0, 7, BedtimeWindow(1_000, 37_000))], UTC_MAP, SERIAL, recording)
    assert sorted(calls) == [(7, 1_000), (7, 37_000)]
    # 1,000 ds = 100 s after T0 (00:01:40); 36,000 ds = 1 h later.
    assert bounds(rows) == [(L(2026, 6, 1, 0, 1, 40), L(2026, 6, 1, 1, 1, 40))]


def test_a_window_with_an_undatable_bound_is_dropped():
    def half_dated(record_id, deciseconds):
        return None if deciseconds == 50_000 else T0 + deciseconds * 100

    rows = derive([Sample(W0, 7, BedtimeWindow(1_000, 50_000))], UTC_MAP, SERIAL, half_dated)
    assert rows.sessions == []


def test_sub_second_bounds_floor_the_id_the_local_times_and_time_in_bed():
    start = W0 + 999
    end = W0 + 3 * HOUR + 998  # 10,799,999 ms: 3 h less 1 ms
    session = only_session(run([window_sample(start, end)]))
    assert session["id"] == f"ring-{SERIAL}-{calendar.timegm((2026, 6, 1, 22, 0, 0))}"
    assert session["bedtime_start"] == L(2026, 6, 1, 22, 0, 0)
    assert session["bedtime_end"] == L(2026, 6, 2, 1, 0, 0)
    # time_in_bed is the stored end minus the stored start (amendment 4, N6): 01:00:00 - 22:00:00 = 10,800 s, so
    # the session is long_sleep although the window is 1 ms short of 3 h. floor(duration / 1000) would give 10,799.
    assert session["time_in_bed"] == 10_800
    assert session["type"] == "long_sleep"
    # Amendment 4, N6's example: 10,799,600 ms (22:00:00.400 to 01:00:00.000) floors to bounds 10,800 s apart.
    short = only_session(run([window_sample(W0 + 400, W0 + 3 * HOUR)]))
    assert (short["time_in_bed"], short["type"]) == (10_800, "long_sleep")


def test_efficiency_divides_by_the_floored_bounds_difference():
    # 22:00:00.999 to 22:20:07.000: 1,206,001 ms, 4 full epochs (all still), 41 slots of which 40 are covered.
    # time_in_bed = 1,207 - 0 = 1,207 s: efficiency 100 x 1200 / 1207 = 99.42 -> 99.
    # floor(duration / 1000) would give 1,206 s and 100 x 1200 / 1206 = 99.50 -> 100.
    start = W0 + 999
    end = W0 + 1_207 * SEC
    session = only_session(run([window_sample(start, end)] + motion_samples(start, {k: 0 for k in range(40)})))
    assert session["time_in_bed"] == 1_207
    assert estimate(session) == (0, 0, 1_200, 99)


def test_long_sleep_threshold_is_three_hours_inclusive():
    assert only_session(run([window_sample(W0, W0 + 3 * HOUR - 1)]))["type"] == "sleep"
    long = only_session(run([window_sample(W0, W0 + 3 * HOUR)]))
    assert (long["time_in_bed"], long["type"]) == (10_800, "long_sleep")
    floored = only_session(run([window_sample(W0, W0 + 3 * HOUR + 999)]))
    assert floored["time_in_bed"] == 10_800


def test_a_window_across_local_midnight_belongs_to_the_local_date_of_its_end():
    # Lisbon in June is UTC+1: 21:30-05:30 UTC is 22:30-06:30 local.
    session = only_session(run([window_sample(utc_ms(2026, 6, 1, 21, 30), utc_ms(2026, 6, 2, 5, 30))], tz=LISBON))
    assert (session["bedtime_start"], session["bedtime_end"]) == (L(2026, 6, 1, 22, 30), L(2026, 6, 2, 6, 30))
    assert session["day"] == date(2026, 6, 2)


def test_the_day_is_the_local_date_not_the_utc_date():
    # New York in June is UTC-4: the end 2026-06-02 02:00 UTC is 2026-06-01 22:00 local.
    session = only_session(run([window_sample(utc_ms(2026, 6, 1, 18), utc_ms(2026, 6, 2, 2))], tz=NEW_YORK))
    assert (session["bedtime_start"], session["bedtime_end"]) == (L(2026, 6, 1, 14), L(2026, 6, 1, 22))
    assert session["day"] == date(2026, 6, 1)


def test_a_window_ending_exactly_at_local_midnight_belongs_to_the_new_date():
    # Lisbon in June is UTC+1: 19:00-23:00 UTC is 20:00 to 00:00 local, and 00:00 is on 2026-06-02 (the UTC end
    # is still 2026-06-01).
    session = only_session(run([window_sample(utc_ms(2026, 6, 1, 19), utc_ms(2026, 6, 1, 23))], tz=LISBON))
    assert session["bedtime_end"] == L(2026, 6, 2, 0, 0, 0)
    assert session["day"] == date(2026, 6, 2)


def test_a_clock_change_inside_a_window_keeps_durations_in_utc():
    # Lisbon leaves summer time at 2026-10-25 01:00 UTC (02:00 WEST -> 01:00 WET).
    start, end = utc_ms(2026, 10, 24, 22), utc_ms(2026, 10, 25, 6)
    session = only_session(run([
        window_sample(start, end),
        Sample(utc_ms(2026, 10, 25, 0, 30), 1, HrvWindows(((50, 30),))),  # 01:30 WEST
        Sample(utc_ms(2026, 10, 25, 1, 30), 2, HrvWindows(((70, 50),))),  # 01:30 WET
    ], tz=LISBON))
    assert session["bedtime_start"] == L(2026, 10, 24, 23, 0)
    assert session["bedtime_end"] == L(2026, 10, 25, 6, 0)
    assert session["time_in_bed"] == 28_800  # 8 h, although the local clock moved 7 h
    assert session["day"] == date(2026, 10, 25)
    assert session["movement_30_sec"]["timestamp"] == "2026-10-24T23:00:00"
    assert session["hr_data"] == [
        {"timestamp": "2026-10-25T01:30:00", "value": 50},
        {"timestamp": "2026-10-25T01:30:00", "value": 70},
    ]


def test_repeated_local_timestamps_keep_the_first_row_in_utc_order():
    rows = run([
        Sample(utc_ms(2026, 10, 25, 1, 30), 1, HrvWindows(((70, 50),))),   # 01:30 WET, second
        Sample(utc_ms(2026, 10, 25, 0, 30), 2, HrvWindows(((50, 30),))),   # 01:30 WEST, first
        Sample(utc_ms(2026, 10, 25, 1, 30), 3, SleepTemperatures((35.0,))),
        Sample(utc_ms(2026, 10, 25, 0, 30), 4, SleepTemperatures((36.0,))),
        Sample(utc_ms(2026, 10, 25, 1, 30), 5, Battery(80, 4000)),
        Sample(utc_ms(2026, 10, 25, 0, 30), 6, Battery(81, 4010)),
    ], tz=LISBON)
    assert rows.heart_rate == [(L(2026, 10, 25, 1, 30), 50, "rest")]
    assert rows.temperature == [(L(2026, 10, 25, 1, 30), 36.0)]
    assert rows.ring_battery == [(L(2026, 10, 25, 1, 30), 81)]


# --- sessions: drops and merges ---

def test_twenty_minute_drop_boundary():
    assert run([window_sample(W0, W0 + 20 * MIN - 1)]).sessions == []
    assert only_session(run([window_sample(W0, W0 + 20 * MIN)]))["time_in_bed"] == 1_200


def test_twenty_hour_drop_boundary():
    assert only_session(run([window_sample(W0, W0 + 20 * HOUR)]))["time_in_bed"] == 72_000
    assert run([window_sample(W0, W0 + 20 * HOUR + 1)]).sessions == []


def test_the_twenty_minute_drop_is_on_milliseconds_not_floored_seconds():
    # From 22:00:00.999, 1,199,999 ms: the bounds floor 1,200 s apart (22:00:00 to 22:20:00), but the window is 1 ms
    # short of 20 min, so it is dropped. 1 ms longer it is kept, with time_in_bed 1,200.
    assert run([window_sample(W0 + 999, W0 + 999 + 20 * MIN - 1)]).sessions == []
    assert only_session(run([window_sample(W0 + 999, W0 + 999 + 20 * MIN)]))["time_in_bed"] == 1_200


def test_the_merge_gap_is_on_milliseconds_not_floored_seconds():
    # 22:00:00.000-00:00:00.999 and 01:00:00.500-03:00:00.000: the gap is 59 min 59.501 s, so they merge. On floored
    # seconds (00:00:00 to 01:00:00) the gap would be exactly 60 min and they would not.
    rows = run([window_sample(W0, W0 + 2 * HOUR + 999, 1), window_sample(W0 + 3 * HOUR + 500, W0 + 5 * HOUR, 2)])
    assert bounds(rows) == [(L(2026, 6, 1, 22, 0), L(2026, 6, 2, 3, 0))]


def test_gap_just_under_sixty_minutes_merges():
    rows = run([window_sample(W0, W0 + 2 * HOUR, 1), window_sample(W0 + 3 * HOUR - 1, W0 + 4 * HOUR, 2)])
    assert bounds(rows) == [(L(2026, 6, 1, 22), L(2026, 6, 2, 2))]


def test_gap_of_exactly_sixty_minutes_does_not_merge():
    rows = run([window_sample(W0, W0 + 2 * HOUR, 1), window_sample(W0 + 3 * HOUR, W0 + 4 * HOUR, 2)])
    assert bounds(rows) == [(L(2026, 6, 1, 22), L(2026, 6, 2, 0)), (L(2026, 6, 2, 1), L(2026, 6, 2, 2))]


def test_touching_windows_merge():
    rows = run([window_sample(W0, W0 + 2 * HOUR, 1), window_sample(W0 + 2 * HOUR, W0 + 4 * HOUR, 2)])
    assert bounds(rows) == [(L(2026, 6, 1, 22), L(2026, 6, 2, 2))]


def test_overlapping_windows_merge_from_earliest_start_to_latest_end():
    rows = run([window_sample(W0 + HOUR, W0 + 5 * HOUR, 1), window_sample(W0, W0 + 2 * HOUR, 2)])
    assert bounds(rows) == [(L(2026, 6, 1, 22), L(2026, 6, 2, 3))]


def test_exact_duplicates_collapse_into_one_session():
    rows = run([window_sample(W0, W0 + 7 * HOUR, 1), window_sample(W0, W0 + 7 * HOUR, 2)])
    assert bounds(rows) == [(L(2026, 6, 1, 22), L(2026, 6, 2, 5))]


def test_merge_measures_the_gap_from_the_latest_end_so_far():
    # B lies inside A; C starts 30 min after A's end (3.5 h after B's end): all three merge.
    rows = run([
        window_sample(W0, W0 + 5 * HOUR, 1),
        window_sample(W0 + HOUR, W0 + 2 * HOUR, 2),
        window_sample(W0 + 5 * HOUR + 30 * MIN, W0 + 7 * HOUR, 3),
    ])
    assert bounds(rows) == [(L(2026, 6, 1, 22), L(2026, 6, 2, 5))]


def test_merging_chains_across_several_windows():
    rows = run([
        window_sample(W0, W0 + HOUR, 1),
        window_sample(W0 + HOUR + 50 * MIN, W0 + 3 * HOUR, 2),
        window_sample(W0 + 3 * HOUR + 50 * MIN, W0 + 5 * HOUR, 3),
    ])
    assert bounds(rows) == [(L(2026, 6, 1, 22), L(2026, 6, 2, 3))]


def test_a_window_dropped_as_too_short_does_not_bridge_two_others():
    # A ends 22:00+2h; B (10 min) would be 30 min after A and 40 min before C; A to C is 80 min.
    rows = run([
        window_sample(W0, W0 + 2 * HOUR, 1),
        window_sample(W0 + 2 * HOUR + 30 * MIN, W0 + 2 * HOUR + 40 * MIN, 2),
        window_sample(W0 + 3 * HOUR + 20 * MIN, W0 + 6 * HOUR, 3),
    ])
    assert bounds(rows) == [(L(2026, 6, 1, 22), L(2026, 6, 2, 0)), (L(2026, 6, 2, 1, 20), L(2026, 6, 2, 4))]


def test_a_window_dropped_as_too_long_does_not_absorb_others():
    rows = run([window_sample(W0, W0 + 21 * HOUR, 1), window_sample(W0 + HOUR, W0 + 3 * HOUR, 2)])
    assert bounds(rows) == [(L(2026, 6, 1, 23), L(2026, 6, 2, 1))]


def test_a_merged_window_longer_than_twenty_hours_is_dropped():
    rows = run([
        window_sample(W0, W0 + 12 * HOUR, 1),
        window_sample(W0 + 12 * HOUR + 30 * MIN, W0 + 20 * HOUR + 1, 2),
    ])
    assert rows.sessions == []


def test_a_merged_window_of_exactly_twenty_hours_is_kept():
    rows = run([
        window_sample(W0, W0 + 12 * HOUR, 1),
        window_sample(W0 + 12 * HOUR + 30 * MIN, W0 + 20 * HOUR, 2),
    ])
    assert only_session(rows)["time_in_bed"] == 72_000


def test_sessions_come_back_in_order_of_start():
    rows = run([window_sample(W0 + 24 * HOUR, W0 + 30 * HOUR, 1), window_sample(W0, W0 + 6 * HOUR, 2)])
    assert bounds(rows) == [(L(2026, 6, 1, 22), L(2026, 6, 2, 4)), (L(2026, 6, 2, 22), L(2026, 6, 3, 4))]


# --- sessions: heart rate and HRV ---

def test_session_pairs_are_those_with_start_le_time_lt_end():
    end = W0 + 2 * HOUR
    session = only_session(run([
        window_sample(W0, end),
        Sample(W0 - 1, 1, HrvWindows(((70, 30),))),
        Sample(W0, 2, HrvWindows(((60, 40),))),
        Sample(end - 1, 3, HrvWindows(((61, 41),))),
        Sample(end, 4, HrvWindows(((80, 90),))),
    ]))
    assert session["hr_data"] == [
        {"timestamp": "2026-06-01T22:00:00", "value": 60},
        {"timestamp": "2026-06-01T23:59:59", "value": 61},
    ]
    assert session["hrv_data"] == [
        {"timestamp": "2026-06-01T22:00:00", "value": 40},
        {"timestamp": "2026-06-01T23:59:59", "value": 41},
    ]
    assert session["average_heart_rate"] == 60.5
    assert session["average_hrv"] == 41      # 40.5 rounds up; round() gives 40
    assert session["lowest_heart_rate"] == 60


def test_session_averages_round_half_up():
    # One record of four pairs stamped 22:05, 22:10, 22:15, 22:20. HR mean 241/4 = 60.25 -> 60.3 (round() gives
    # 60.2); RMSSD mean 161/4 = 40.25 -> 40.
    session = only_session(run([
        window_sample(W0, W0 + 2 * HOUR),
        Sample(W0 + 20 * MIN, 1, HrvWindows(((60, 40), (60, 40), (60, 40), (61, 41)))),
    ]))
    assert [p["timestamp"] for p in session["hr_data"]] == [
        "2026-06-01T22:05:00", "2026-06-01T22:10:00", "2026-06-01T22:15:00", "2026-06-01T22:20:00"]
    assert session["average_heart_rate"] == 60.3
    assert session["average_hrv"] == 40
    assert session["lowest_heart_rate"] == 60


def test_two_pairs_in_one_bin_are_both_in_the_series_and_one_in_heart_rate():
    # Amendment 10, F-1 (its WP3d test line): the series has no de-duplication. Pairs at 22:01 (55, 35) and
    # 22:03 (65, 45), one record each, share bin 22:00; heart_rate keeps the later one.
    rows = run([
        window_sample(W0, W0 + 2 * HOUR),
        Sample(W0 + MIN, 1, HrvWindows(((55, 35),))),
        Sample(W0 + 3 * MIN, 2, HrvWindows(((65, 45),))),
    ])
    session = only_session(rows)
    assert session["hr_data"] == [
        {"timestamp": "2026-06-01T22:01:00", "value": 55},
        {"timestamp": "2026-06-01T22:03:00", "value": 65},
    ]
    assert [p["value"] for p in session["hrv_data"]] == [35, 45]
    assert (session["average_heart_rate"], session["average_hrv"], session["lowest_heart_rate"]) == (60.0, 40, 55)
    assert rows.heart_rate == [(L(2026, 6, 1, 22, 0), 65, "rest")]


def test_two_pairs_in_one_second_are_both_in_the_series():
    # Amendment 10, F-1: no de-duplication, also within one second. Pairs at 22:30:00.100 (58, 38) and 22:30:00.600
    # (62, 42), one record each: both are in hr_data and hrv_data, in UTC order, with the same local timestamp;
    # heart_rate keeps the later one for bin 22:30, and its local timestamp once.
    rows = run([
        window_sample(W0, W0 + 2 * HOUR),
        Sample(W0 + 30 * MIN + 600, 1, HrvWindows(((62, 42),))),
        Sample(W0 + 30 * MIN + 100, 2, HrvWindows(((58, 38),))),
    ])
    session = only_session(rows)
    assert session["hr_data"] == [
        {"timestamp": "2026-06-01T22:30:00", "value": 58},
        {"timestamp": "2026-06-01T22:30:00", "value": 62},
    ]
    assert session["hrv_data"] == [
        {"timestamp": "2026-06-01T22:30:00", "value": 38},
        {"timestamp": "2026-06-01T22:30:00", "value": 42},
    ]
    assert (session["average_heart_rate"], session["average_hrv"], session["lowest_heart_rate"]) == (60.0, 40, 58)
    assert rows.heart_rate == [(L(2026, 6, 1, 22, 30), 62, "rest")]


def test_session_pairs_skip_zero_values():
    session = only_session(run([
        window_sample(W0, W0 + 2 * HOUR),
        Sample(W0 + 20 * MIN, 1, HrvWindows(((0, 40), (58, 0), (62, 44)))),
    ]))
    assert session["hr_data"] == [{"timestamp": "2026-06-01T22:20:00", "value": 62}]
    assert (session["average_heart_rate"], session["average_hrv"], session["lowest_heart_rate"]) == (62.0, 44, 62)


# --- movement_30_sec ---

def test_movement_item_mapping():
    assert [movement_item(s) for s in (0, 1, 5, 6, 15, 16, 31)] == [1, 2, 2, 3, 3, 4, 4]


def test_movement_items_with_gaps_two_records_in_a_slot_and_a_partial_last_slot():
    end = W0 + 20 * MIN + 15 * SEC  # 1,215 s: 41 slots, the last one partial
    samples = [window_sample(W0, end)]
    samples += [
        Sample(W0 + 29_999, 1, Motion(0)),       # slot 0 (its last millisecond)
        Sample(W0 + 30_000, 2, Motion(1)),       # slot 1 (its first millisecond)
        Sample(W0 + 75 * SEC, 3, Motion(5)),     # slot 2
        Sample(W0 + 105 * SEC, 4, Motion(6)),    # slot 3
        Sample(W0 + 135 * SEC, 5, Motion(15)),   # slot 4
        Sample(W0 + 165 * SEC, 6, Motion(16)),   # slot 5
        # slot 6: nothing
        Sample(W0 + 215 * SEC, 7, Motion(3)),    # slot 7, smaller
        Sample(W0 + 220 * SEC, 8, Motion(20)),   # slot 7, larger
        Sample(W0 + 255 * SEC, 9, Motion(31)),   # slot 8
        Sample(W0 + 1_210 * SEC, 10, Motion(0)),  # slot 40, the partial one
        Sample(W0 - 1, 11, Motion(31)),          # before the window
        Sample(end, 12, Motion(31)),             # at the end: outside
    ]
    movement = only_session(run(samples))["movement_30_sec"]
    assert movement["interval"] == 30
    assert movement["timestamp"] == "2026-06-01T22:00:00"
    assert movement["items"] == [1, 2, 2, 3, 3, 4, None, 4, 4] + [None] * 31 + [1]


def test_two_records_in_one_slot_the_larger_counts_even_when_it_comes_first():
    samples = [
        window_sample(W0, W0 + 20 * MIN),
        Sample(W0 + 215 * SEC, 7, Motion(20)),   # slot 7, larger and earlier
        Sample(W0 + 220 * SEC, 8, Motion(3)),    # slot 7, smaller and later
    ]
    assert only_session(run(samples))["movement_30_sec"]["items"][6:9] == [None, 4, None]


# --- our sleep/wake estimate ---

def test_coverage_of_79_percent_gives_no_estimate():
    end = W0 + 50 * MIN  # 100 slots
    session = only_session(run([window_sample(W0, end)] + motion_samples(W0, {k: 0 for k in range(79)})))
    assert estimate(session) == (None, None, None, None)


def test_coverage_of_80_percent_gives_an_estimate():
    end = W0 + 50 * MIN  # 100 slots, 10 epochs, all still
    session = only_session(run([window_sample(W0, end)] + motion_samples(W0, {k: 0 for k in range(80)})))
    assert estimate(session) == (0, 0, 3_000, 100)


def test_coverage_counts_distinct_slots_not_records():
    # 100 slots, 79 covered, slot 0 holding a second record: 80 records but 79 slots, so still no estimate.
    end = W0 + 50 * MIN
    samples = [window_sample(W0, end)] + motion_samples(W0, {k: 0 for k in range(79)})
    samples.append(Sample(W0 + 5 * SEC, 5000, Motion(0)))
    assert estimate(only_session(run(samples))) == (None, None, None, None)


def test_coverage_counts_the_partial_last_slot():
    # 1,215 s: 41 slots (the last partial) and 4 full epochs. 32/41 is under 80 % (32/40 would not be).
    end = W0 + 1_215 * SEC
    low = only_session(run([window_sample(W0, end)] + motion_samples(W0, {k: 0 for k in range(32)})))
    assert estimate(low) == (None, None, None, None)
    # 33/41 is over 80 %. 4 still epochs: total 1,200 s; efficiency 100 x 1200 / 1215 = 98.77 -> 99.
    high = only_session(run([window_sample(W0, end)] + motion_samples(W0, {k: 0 for k in range(33)})))
    assert estimate(high) == (0, 0, 1_200, 99)


def full_coverage(slots: int, overrides: dict[int, int]) -> dict[int, int]:
    return {k: overrides.get(k, 0) for k in range(slots)}


def test_epoch_awake_threshold_at_19_and_20():
    # 40 min = 8 epochs, every slot covered. Epoch 0 sums 19 (still), epoch 1 sums 10 + 10 = 20 (awake).
    # Latency: epochs 2 and 3 are the first two still in a row -> 600 s. Awake 300 s, total 2,100 s,
    # efficiency 100 x 2100 / 2400 = 87.5 -> 88.
    session = only_session(run(
        [window_sample(W0, W0 + 40 * MIN)] + motion_samples(W0, full_coverage(80, {0: 19, 10: 10, 11: 10}))
    ))
    assert estimate(session) == (600, 300, 2_100, 88)
    assert session["movement_30_sec"]["items"][:12] == [4, 1, 1, 1, 1, 1, 1, 1, 1, 1, 3, 3]


def test_efficiency_rounds_half_up():
    # Epochs 0-2 awake: awake 900 s, total 1,500 s, efficiency 100 x 1500 / 2400 = 62.5 -> 63 (round() gives 62).
    session = only_session(run(
        [window_sample(W0, W0 + 40 * MIN)] + motion_samples(W0, full_coverage(80, {0: 20, 10: 20, 20: 20}))
    ))
    assert estimate(session) == (900, 900, 1_500, 63)


def test_latency_is_null_when_no_two_still_epochs_follow_each_other():
    # Epochs 0, 2, 4, 6 awake.
    session = only_session(run(
        [window_sample(W0, W0 + 40 * MIN)] + motion_samples(W0, full_coverage(80, {0: 20, 20: 20, 40: 20, 60: 20}))
    ))
    assert estimate(session) == (None, 1_200, 1_200, 50)


def test_latency_found_in_the_last_two_epochs():
    # Epochs 0-5 awake, 6 and 7 still.
    session = only_session(run(
        [window_sample(W0, W0 + 40 * MIN)] + motion_samples(W0, full_coverage(80, {10 * e: 20 for e in range(6)}))
    ))
    assert estimate(session) == (1_800, 1_800, 600, 25)


def test_latency_is_null_when_only_the_last_epoch_is_still():
    # Epochs 0-6 awake: awake 2,100 s, total 300 s, efficiency 12.5 -> 13.
    session = only_session(run(
        [window_sample(W0, W0 + 40 * MIN)] + motion_samples(W0, full_coverage(80, {10 * e: 20 for e in range(7)}))
    ))
    assert estimate(session) == (None, 2_100, 300, 13)


def test_epoch_sum_counts_every_record_in_the_epoch():
    # Two records of 10 s in slot 0: the movement item takes the larger (10 -> 3), the epoch sum takes both (20).
    samples = [window_sample(W0, W0 + 40 * MIN)] + motion_samples(W0, full_coverage(80, {}))
    samples.append(Sample(W0 + 5 * SEC, 1, Motion(10)))
    samples.append(Sample(W0 + 25 * SEC, 2, Motion(10)))
    session = only_session(run(samples))
    assert estimate(session) == (300, 300, 2_100, 88)
    assert session["movement_30_sec"]["items"][0] == 3


def test_a_partial_last_epoch_is_ignored():
    # 2,550 s: 8 full epochs and 150 s more (slots 80-84), where all the motion is. Total 2,400 s;
    # efficiency 100 x 2400 / 2550 = 94.1 -> 94.
    session = only_session(run(
        [window_sample(W0, W0 + 2_550 * SEC)] + motion_samples(W0, full_coverage(85, {k: 31 for k in range(80, 85)}))
    ))
    assert estimate(session) == (0, 0, 2_400, 94)
    assert session["movement_30_sec"]["items"][78:] == [1, 1, 4, 4, 4, 4, 4]


# --- heart_rate from 0x80 beats ---

BIN = utc_ms(2026, 6, 1, 14, 0)        # a bin start outside any session
NEXT_BIN = BIN + 5 * MIN


def day_rows(samples) -> list[tuple[datetime, int, str]]:
    return run(samples).heart_rate


def test_a_bin_needs_twenty_kept_beats():
    assert day_rows([beats_record(BIN, 1, 19)]) == []
    assert day_rows([beats_record(BIN, 1, 20)]) == [(L(2026, 6, 1, 14, 0), 60, "awake")]


def test_beats_of_several_records_count_together_in_a_bin():
    rows = day_rows([beats_record(BIN, 1, 10), beats_record(BIN + MIN, 2, 10)])
    assert rows == [(L(2026, 6, 1, 14, 0), 60, "awake")]


def candidate(base_ibi: int, ibi: int, quality: int = 1) -> list[Sample]:
    """19 good beats of base_ibi and one candidate: the bin has a row exactly when the candidate is kept."""
    return [Sample(BIN, 1, Beats(((base_ibi, 1),) * 19 + ((ibi, quality),)))]


@pytest.mark.parametrize("ibi, kept", [(1300, True), (1301, False), (700, True), (699, False)])
def test_thirty_percent_of_the_median_is_inclusive(ibi, kept):
    # m = 1000 (19 of the 20 plausible beats are 1000).
    assert (day_rows(candidate(1000, ibi)) != []) is kept


@pytest.mark.parametrize("quality", [0, 2, 3])
def test_beats_of_quality_other_than_1_are_dropped(quality):
    assert day_rows(candidate(1000, 1000, quality)) == []


def test_interval_bounds_300_and_2000_are_inclusive():
    # m = 310: 300 is within 30 %; median of [300, 310 x 19] = 310 -> 60000 / 310 = 193.5 -> 194.
    assert day_rows(candidate(310, 300)) == [(L(2026, 6, 1, 14, 0), 194, "awake")]
    assert day_rows(candidate(310, 299)) == []
    # m = 1990: 2000 is within 30 %; median 1990 -> 60000 / 1990 = 30.2 -> 30.
    assert day_rows(candidate(1990, 2000)) == [(L(2026, 6, 1, 14, 0), 30, "awake")]
    assert day_rows(candidate(1990, 2001)) == []


def test_the_median_for_the_30_percent_test_uses_only_plausible_beats():
    # 25 beats of quality 0 at 400 ms would pull a median of all beats to 400 and reject every 1000-ms beat.
    # The kept beats land at BIN + 11 s .. + 30 s.
    rows = day_rows([Sample(BIN, 1, Beats(((400, 0),) * 25 + ((1000, 1),) * 20))])
    assert rows == [(L(2026, 6, 1, 14, 0), 60, "awake")]


def test_dropped_beats_count_in_the_running_time():
    # One dropped beat of 2000 ms, then 40 kept beats of 1000 ms, from 20.5 s before the next bin. Counting the
    # dropped beat, kept beat k is at NEXT_BIN - 18.5 s + (k + 1) s: 18 in this bin, 22 in the next. Not counting
    # it would put 20 in each.
    rows = day_rows([Sample(NEXT_BIN - 20_500, 1, Beats(((2000, 0),) + ((1000, 1),) * 40))])
    assert rows == [(L(2026, 6, 1, 14, 5), 60, "awake")]


def test_beat_k_is_at_the_record_time_plus_the_intervals_up_to_and_including_k():
    # From 1 s before the next bin, 20 beats of 1000 ms land at NEXT_BIN + 0 s .. + 19 s.
    assert day_rows([beats_record(NEXT_BIN - 1_000, 1, 20)]) == [(L(2026, 6, 1, 14, 5), 60, "awake")]


def test_bin_bpm_is_the_rounded_60000_over_the_median_of_an_even_count():
    # 10 x 950 and 10 x 970: median 960, 60000 / 960 = 62.5 -> 63 (round() gives 62).
    rows = day_rows([Sample(BIN, 1, Beats(((950, 1),) * 10 + ((970, 1),) * 10))])
    assert rows == [(L(2026, 6, 1, 14, 0), 63, "awake")]


def test_an_even_count_median_is_the_mean_of_the_two_middle_values():
    # 10 x 950 and 10 x 1010: median (950 + 1010) / 2 = 980, 60000 / 980 = 61.2 -> 61. The lower middle value
    # alone would give 60000 / 950 = 63.2 -> 63, the upper 60000 / 1010 = 59.4 -> 59.
    rows = day_rows([Sample(BIN, 1, Beats(((950, 1),) * 10 + ((1010, 1),) * 10))])
    assert rows == [(L(2026, 6, 1, 14, 0), 61, "awake")]


def test_hrv_wins_over_beats_in_the_same_bin():
    rows = day_rows([beats_record(BIN, 1, 20), Sample(BIN + 2 * MIN, 2, HrvWindows(((55, 40),)))])
    assert rows == [(L(2026, 6, 1, 14, 0), 55, "rest")]


def test_beat_bins_are_rest_inside_a_session_and_awake_outside():
    start, end = W0, W0 + HOUR  # [22:00, 23:00)
    rows = run([
        window_sample(start, end),
        beats_record(start - 5 * MIN, 1, 20),   # bin 21:55
        beats_record(start, 2, 20),             # bin 22:00 = start
        beats_record(end - 5 * MIN, 3, 20),     # bin 22:55
        beats_record(end, 4, 20),               # bin 23:00 = end
    ]).heart_rate
    assert rows == [
        (L(2026, 6, 1, 21, 55), 60, "awake"),
        (L(2026, 6, 1, 22, 0), 60, "rest"),
        (L(2026, 6, 1, 22, 55), 60, "rest"),
        (L(2026, 6, 1, 23, 0), 60, "awake"),
    ]


def test_the_source_follows_the_bin_start_not_the_beats():
    # The session starts at 22:02; the 22:00 bin starts before it although its beats are inside.
    rows = run([window_sample(W0 + 2 * MIN, W0 + HOUR), beats_record(W0 + 2 * MIN, 1, 20)]).heart_rate
    assert rows == [(L(2026, 6, 1, 22, 0), 60, "awake")]


def test_heart_rate_rows_are_in_utc_order_across_both_sources():
    rows = day_rows([
        beats_record(BIN + 10 * MIN, 1, 20),
        Sample(BIN + 6 * MIN, 2, HrvWindows(((52, 40),))),
        beats_record(BIN, 3, 20, ibi=800),
    ])
    assert rows == [
        (L(2026, 6, 1, 14, 0), 75, "awake"),
        (L(2026, 6, 1, 14, 5), 52, "rest"),
        (L(2026, 6, 1, 14, 10), 60, "awake"),
    ]


# --- interval (amendment 10, F-5, the one authoritative guard; the `interval` keyword is amendment 2, B-F3) ---
#
# F-5's five WP3d test lines and the tests that carry them:
# 1. A 0x5d record dated after the cutover loses exactly the pairs stamped before it, from heart_rate and from the
#    series; a pair stamped at or after end_utc_ms appears nowhere:
#    test_interval_drops_exactly_the_pairs_stamped_before_the_cutover,
#    test_interval_drops_a_session_that_runs_past_the_end_and_a_pair_at_the_end_appears_nowhere and
#    test_an_end_off_the_bin_grid_judges_each_pair_by_its_own_instant (pairs exactly at and after an off-grid end).
#    Under rule 7 no written session's window reaches before the cutover or past the end, so the "series" half of
#    this line holds for every input; only the heart_rate half can be made to fail.
# 2. Cutover 12:02:00, pair 12:03:00: in the series, no heart_rate row:
#    test_a_pair_after_the_cutover_in_a_bin_starting_before_it_stays_in_the_session_series.
# 3. A 0x80 beat before the cutover counts in no bin, and the bin's value comes from the remaining beats:
#    test_interval_cutover_beats_before_it_count_in_no_bin_and_one_exactly_at_it_counts and
#    test_a_record_straddling_the_cutover_counts_its_outside_beats_in_time_and_median. A beat before the cutover
#    lies in a bin that starts before it, which rule 3 drops whole, so "the bin" is the first one at or after the
#    cutover.
# 4. A session starting before the end and ending after it is not written; one ending exactly at the end is; one
#    starting before the cutover is not: test_interval_writes_a_session_only_when_its_whole_window_is_inside and
#    test_interval_drops_a_session_starting_1_s_before_the_cutover_and_keeps_one_starting_at_it.
# 5. A 0x47 record is never dropped or split: test_interval_never_drops_or_splits_a_0x47_record.
# The Project Agent's rule 8 (an awake bin inside an unwritten session): both tests of line 4.
# Rule 2 as amendment 11 writes it: test_beats_after_the_end_still_set_the_median_and_change_the_bpm, the straddling
# test and test_the_beat_filter_median_is_the_whole_records_even_across_the_end.
# Amendment 11's test line, as corrected by the Project Agent's ruling (see amendment 14; the cutover exactly on a
# 5-minute bin start, one row of 86 bpm):
#    test_a_record_straddling_the_cutover_counts_its_outside_beats_in_time_and_median.
# The same record with the cutover 1 s after the bin start writes no row (rule 3):
# test_the_amendment_11_record_with_the_cutover_1_s_after_a_bin_start_writes_no_row.

CUT = utc_ms(2026, 6, 1, 12, 0)      # on the 5-minute grid
END = utc_ms(2026, 6, 3, 12, 0)      # on the 5-minute grid


def test_interval_keeps_a_row_at_the_cutover_and_drops_the_one_before():
    rows = run([
        Sample(CUT - 1, 1, Battery(10, 3700)),
        Sample(CUT, 2, Battery(11, 3710)),
        Sample(CUT - 1, 3, SleepTemperatures((35.0,))),
        Sample(CUT, 4, SleepTemperatures((35.5,))),
    ], interval=(CUT, END))
    assert rows.ring_battery == [(L(2026, 6, 1, 12, 0), 11)]
    assert rows.temperature == [(L(2026, 6, 1, 12, 0), 35.5)]


def test_interval_with_no_end_keeps_everything_after_the_cutover():
    rows = run([Sample(CUT - 1, 1, Battery(10, 3700)), Sample(END + HOUR, 2, Battery(11, 3710))],
               interval=(CUT, None))
    assert rows.ring_battery == [(L(2026, 6, 3, 13, 0), 11)]


def test_interval_drops_a_session_starting_1_s_before_the_cutover_and_keeps_one_starting_at_it():
    early = run([window_sample(CUT - SEC, CUT + 2 * HOUR), beats_record(CUT + 30 * MIN, 1, 20)],
                interval=(CUT, None))
    assert early.sessions == []
    # With its session not written, the bin inside it is awake.
    assert early.heart_rate == [(L(2026, 6, 1, 12, 30), 60, "awake")]
    on_time = run([window_sample(CUT, CUT + 2 * HOUR), beats_record(CUT + 30 * MIN, 1, 20)], interval=(CUT, None))
    assert bounds(on_time) == [(L(2026, 6, 1, 12, 0), L(2026, 6, 1, 14, 0))]
    assert on_time.heart_rate == [(L(2026, 6, 1, 12, 30), 60, "rest")]


def test_interval_drops_exactly_the_pairs_stamped_before_the_cutover():
    # The 0x5d record is dated 12:10, after the cutover; its four pairs are stamped 11:55, 12:00, 12:05, 12:10.
    samples = [
        window_sample(CUT, CUT + 2 * HOUR),
        Sample(CUT + 10 * MIN, 1, HrvWindows(((70, 40), (61, 41), (62, 42), (63, 43)))),
    ]
    rows = run(samples, interval=(CUT, None))
    assert rows.heart_rate == [
        (L(2026, 6, 1, 12, 0), 61, "rest"),
        (L(2026, 6, 1, 12, 5), 62, "rest"),
        (L(2026, 6, 1, 12, 10), 63, "rest"),
    ]
    session = only_session(rows)
    assert session["hr_data"] == [
        {"timestamp": "2026-06-01T12:00:00", "value": 61},
        {"timestamp": "2026-06-01T12:05:00", "value": 62},
        {"timestamp": "2026-06-01T12:10:00", "value": 63},
    ]
    assert [p["value"] for p in session["hrv_data"]] == [41, 42, 43]
    assert (session["average_heart_rate"], session["average_hrv"], session["lowest_heart_rate"]) == (62.0, 42, 61)
    # Without the interval the 11:55 pair is a heart-rate row too (it lies before the session either way).
    assert run(samples).heart_rate[0] == (L(2026, 6, 1, 11, 55), 70, "rest")


def test_interval_drops_a_beat_bin_whose_start_is_before_the_cutover():
    # Cutover at 12:00:30; the beats (12:01:01-12:01:20) are after it but their bin starts at 12:00.
    rows = run([beats_record(CUT + MIN, 1, 20)], interval=(CUT + 30 * SEC, None))
    assert rows.heart_rate == []
    assert run([beats_record(CUT + MIN, 1, 20)], interval=(CUT, None)).heart_rate == [
        (L(2026, 6, 1, 12, 0), 60, "awake")]


def test_a_pair_after_the_cutover_in_a_bin_starting_before_it_stays_in_the_session_series():
    # F-5's line: cutover 12:02:00; session 12:02:00-14:02:00; one pair stamped 12:03:00. The pair passes, its bin
    # (12:00) fails: no heart_rate row, and the pair is in hr_data and hrv_data.
    cut = CUT + 2 * MIN
    rows = run([window_sample(cut, cut + 2 * HOUR), Sample(CUT + 3 * MIN, 1, HrvWindows(((58, 38),)))],
               interval=(cut, None))
    assert rows.heart_rate == []
    session = only_session(rows)
    assert session["hr_data"] == [{"timestamp": "2026-06-01T12:03:00", "value": 58}]
    assert session["hrv_data"] == [{"timestamp": "2026-06-01T12:03:00", "value": 38}]
    assert (session["average_heart_rate"], session["average_hrv"], session["lowest_heart_rate"]) == (58.0, 38, 58)


def test_a_session_merged_across_the_cutover_is_dropped_whole():
    # 10:00-11:50 and 12:20-15:00 are 30 min apart and merge into 10:00-15:00, which starts before the cutover:
    # no session at all, not the part after the cutover.
    samples = [window_sample(CUT - 2 * HOUR, CUT - 10 * MIN, 1), window_sample(CUT + 20 * MIN, CUT + 3 * HOUR, 2)]
    assert run(samples, interval=(CUT, None)).sessions == []
    assert bounds(run(samples)) == [(L(2026, 6, 1, 10, 0), L(2026, 6, 1, 15, 0))]


def test_an_end_off_the_bin_grid_judges_each_pair_by_its_own_instant():
    # End 12:02. Pairs 12:01 (60) and 12:03 (90) share the 12:00 bin, which starts before the end. The 12:03 pair
    # is after the end and feeds nothing, so the bin is 60 (unfiltered the later pair, 90, would win). The session
    # 11:00-13:00 runs past 12:02 and is not written (F-5 rule 7).
    samples = [
        window_sample(END - HOUR, END + HOUR),
        Sample(END + MIN, 1, HrvWindows(((60, 40),))),
        Sample(END + 3 * MIN, 2, HrvWindows(((90, 50),))),
    ]
    rows = run(samples, interval=(CUT, END + 2 * MIN))
    assert rows.heart_rate == [(L(2026, 6, 3, 12, 0), 60, "rest")]
    assert rows.sessions == []
    unfiltered = run(samples)
    assert unfiltered.heart_rate == [(L(2026, 6, 3, 12, 0), 90, "rest")]
    assert [p["value"] for p in only_session(unfiltered)["hr_data"]] == [60, 90]
    # A session ending exactly at the end, 11:02-12:02, is written and its series holds the 12:01 pair only.
    at_end = run([window_sample(END + 2 * MIN - HOUR, END + 2 * MIN)] + samples[1:], interval=(CUT, END + 2 * MIN))
    assert only_session(at_end)["hr_data"] == [{"timestamp": "2026-06-03T12:01:00", "value": 60}]
    assert at_end.heart_rate == [(L(2026, 6, 3, 12, 0), 60, "rest")]
    # A pair stamped exactly at the end (12:02:00, 75) also feeds nothing: the bin stays 60 (75 would win if it
    # passed, being later than 12:01).
    exactly = run(samples[1:] + [Sample(END + 2 * MIN, 3, HrvWindows(((75, 45),)))], interval=(CUT, END + 2 * MIN))
    assert exactly.heart_rate == [(L(2026, 6, 3, 12, 0), 60, "rest")]


def test_interval_writes_a_session_only_when_its_whole_window_is_inside():
    # F-5 rule 7: cutover <= start and session end <= end_utc_ms.
    assert bounds(run([window_sample(END - HOUR, END)], interval=(CUT, END))) == [
        (L(2026, 6, 3, 11, 0), L(2026, 6, 3, 12, 0))]
    assert run([window_sample(END - HOUR, END + 1)], interval=(CUT, END)).sessions == []
    assert run([window_sample(END - 1, END + HOUR)], interval=(CUT, END)).sessions == []
    # 09:00-11:20 and 11:50-13:00 are 30 min apart and merge into 09:00-13:00, which runs past the end: neither
    # part is written, although the first ends before the end.
    samples = [window_sample(END - 3 * HOUR, END - 40 * MIN, 1), window_sample(END - 10 * MIN, END + HOUR, 2)]
    assert run(samples, interval=(CUT, END)).sessions == []
    assert bounds(run(samples)) == [(L(2026, 6, 3, 9, 0), L(2026, 6, 3, 13, 0))]
    # With its session not written, a beat bin inside it is awake.
    beats = run([window_sample(END - HOUR, END + 1), beats_record(END - 30 * MIN, 1, 20)], interval=(CUT, END))
    assert beats.heart_rate == [(L(2026, 6, 3, 11, 30), 60, "awake")]


def test_interval_end_drops_each_beat_after_it_from_a_bin_that_starts_before_it():
    # F-5 rule 2. End 12:02; a 0x80 record dated 12:01 with 50 beats of 1000 ms (12:01:01 to 12:01:50) and 50 of 800 ms
    # (12:01:50.8 to 12:02:30). Inside: the 50 of 1000 ms and the first 12 of 800 ms (up to 12:01:59.6); median of
    # those 62 is 1000 -> 60 bpm. Unfiltered, 50 and 50 give median 900 -> 66.7 -> 67.
    samples = [Sample(END + MIN, 1, Beats(((1000, 1),) * 50 + ((800, 1),) * 50))]
    assert run(samples, interval=(CUT, END + 2 * MIN)).heart_rate == [(L(2026, 6, 3, 12, 0), 60, "awake")]
    assert run(samples).heart_rate == [(L(2026, 6, 3, 12, 0), 67, "awake")]


def test_interval_cutover_beats_before_it_count_in_no_bin_and_one_exactly_at_it_counts():
    # F-5 rule 2, the cutover side. Cutover 12:05 (on the grid); a record dated 12:04:10 with 50 beats of 1000 ms,
    # the last exactly at 12:05:00, then 19 of 800 ms. The 49 beats before the cutover count in no bin (they lie in
    # bin 12:00, which starts before the cutover). Bin 12:05's value comes from the remaining beats: the one at the
    # cutover and the 19, so 20 beats, median 800 -> 75 bpm. The 49 earlier beats still advance the running time:
    # without them the 50th beat would not land on the cutover.
    cut = CUT + 5 * MIN
    samples = [Sample(cut - 50 * SEC, 1, Beats(((1000, 1),) * 50 + ((800, 1),) * 19))]
    assert run(samples, interval=(cut, None)).heart_rate == [(L(2026, 6, 1, 12, 5), 75, "awake")]
    assert run(samples).heart_rate == [(L(2026, 6, 1, 12, 0), 60, "awake"), (L(2026, 6, 1, 12, 5), 75, "awake")]


def test_a_record_straddling_the_cutover_counts_its_outside_beats_in_time_and_median():
    # F-5 rule 2 as amendment 11 writes it. Cutover 12:05:00 (on the grid). One record dated 12:04:41.5, quality 1:
    # 30 x 600 ms (12:04:42.1 to 12:04:59.5, before the cutover), 20 x 700 ms (12:05:00.2 to 12:05:13.5) and
    # 21 x 1000 ms (12:05:14.5 to 12:05:34.5), all in bin 12:05.
    # As built: m over all 71 plausible beats is 700 (the 36th); 1000 is 300 > 210 away and dropped; bin 12:05
    # holds the 20 beats of 700 ms: 60000 / 700 = 85.7 -> 86 bpm.
    # Outside beats left out of the median: m of the 41 inside beats is 1000; 700 is 300 <= 300 away and kept; 41
    # beats, median 1000 -> 60 bpm. Outside beats not advancing the running time: every beat is placed from the
    # record time, before the cutover, and nothing is kept.
    # This is amendment 11's test line as corrected by the Project Agent's ruling (see amendment 14): the cutover
    # exactly on a 5-minute bin start, the record dated cutover - 18,500 ms, interval (cutover, None).
    cut = CUT + 5 * MIN
    beats = ((600, 1),) * 30 + ((700, 1),) * 20 + ((1000, 1),) * 21
    # The vector's own placement (input arithmetic only): last outside beat at cutover - 500 ms, first inside at
    # cutover + 200 ms.
    times = list(accumulate((ibi for ibi, _ in beats), initial=cut - 18_500))[1:]
    assert (times[29] - cut, times[30] - cut) == (-500, 200)
    samples = [Sample(cut - 18_500, 1, Beats(beats))]
    assert run(samples, interval=(cut, None)).heart_rate == [(L(2026, 6, 1, 12, 5), 86, "awake")]
    # Unfiltered, the 30 beats of 600 ms (within 210 of 700) make bin 12:00: 60000 / 600 = 100.
    assert run(samples).heart_rate == [(L(2026, 6, 1, 12, 0), 100, "awake"), (L(2026, 6, 1, 12, 5), 86, "awake")]


def test_the_amendment_11_record_with_the_cutover_1_s_after_a_bin_start_writes_no_row():
    # The same record with the cutover at 12:05:01, 1 s after the bin start (amendment 11's original placement). The
    # beats inside the interval (12:05:01.2 to 12:05:35.5) all fall in bin 12:05, which starts before the cutover, so
    # F-5 rule 3 (amendment 10) drops it: no heart_rate row.
    cut = CUT + 5 * MIN + SEC
    samples = [Sample(cut - 18_500, 1, Beats(((600, 1),) * 30 + ((700, 1),) * 20 + ((1000, 1),) * 21))]
    assert run(samples, interval=(cut, None)).heart_rate == []


def test_interval_never_drops_or_splits_a_0x47_record():
    # F-5 rule 6. The interval is exactly the session, 11:40-12:00 on 2026-06-03: 40 slots, 4 epochs. One 0x47
    # record exactly at the cutover (slot 0, 16 s) and one 1 ms before the end (slot 39, 31 s); slots 1-38 still.
    # Both count whole: items 4 and 4. Epoch 0 sums 16 (still), epoch 3 sums 31 (awake): latency 0, awake 300 s,
    # total 900 s, efficiency 100 x 900 / 1200 = 75. The guard changes nothing in the session.
    start = END - 20 * MIN
    samples = [window_sample(start, END), Sample(start, 1, Motion(16)), Sample(END - 1, 2, Motion(31))]
    samples += motion_samples(start, {k: 0 for k in range(1, 39)})
    rows = run(samples, interval=(start, END))
    session = only_session(rows)
    assert session["movement_30_sec"]["items"] == [4] + [1] * 38 + [4]
    assert estimate(session) == (0, 300, 900, 75)
    assert rows.sessions == run(samples).sessions


def test_the_beat_filter_median_is_the_whole_records_even_across_the_end():
    # A record dated 11:59:39 with 20 beats of 1000 ms (11:59:40 to 11:59:59, inside) and 30 of 1500 ms (from
    # 12:00:00.5, after the end). m is the median of all 50 plausible beats, 1500; |1000 - 1500| = 500 > 450, so
    # the 1000-ms beats fail the 30 % test and bin 11:55 gets nothing. (A median of the inside beats alone, 1000,
    # would keep them and give 60.) Unfiltered, the 30 beats of 1500 ms make bin 12:00: 60000 / 1500 = 40.
    samples = [Sample(END - 21 * SEC, 1, Beats(((1000, 1),) * 20 + ((1500, 1),) * 30))]
    assert run(samples, interval=(CUT, END)).heart_rate == []
    assert run(samples).heart_rate == [(L(2026, 6, 3, 12, 0), 40, "awake")]


def test_beats_after_the_end_still_set_the_median_and_change_the_bpm():
    # A record dated 11:59:23 with 20 beats of 1000 ms (11:59:24 to 11:59:43), 20 of 800 ms (11:59:43.8 to
    # 11:59:59), both inside, then 60 of 1200 ms (from 12:00:00.2, after the end).
    # As built: m over all 100 plausible beats is 1200 (the 50th and 51st). 1000 is within 360 of it and kept;
    # 800 is 400 away and dropped. Bin 11:55 holds the 20 beats of 1000 ms: 60 bpm.
    # Had the after-end beats been removed first: m of the 40 inside beats = (800 + 1000) / 2 = 900, both kept
    # (100 <= 270), the bin median is 900 and 60000 / 900 = 66.7 -> 67 bpm.
    samples = [Sample(END - 37 * SEC, 1, Beats(((1000, 1),) * 20 + ((800, 1),) * 20 + ((1200, 1),) * 60))]
    assert run(samples, interval=(CUT, END)).heart_rate == [(L(2026, 6, 3, 11, 55), 60, "awake")]
    # Unfiltered, the 60 beats of 1200 ms (12:00:00.2 to 12:01:12) make bin 12:00: 60000 / 1200 = 50.
    assert run(samples).heart_rate == [(L(2026, 6, 3, 11, 55), 60, "awake"), (L(2026, 6, 3, 12, 0), 50, "awake")]


def test_interval_judges_batched_temperatures_and_sub_second_instants_exactly():
    # A 0x75 record dated END + 30 s holds samples stamped END - 30 s, END and END + 30 s: only the first is kept.
    rows = run([Sample(END + 30 * SEC, 1, SleepTemperatures((36.0, 36.1, 36.2)))], interval=(CUT, END))
    assert rows.temperature == [(L(2026, 6, 3, 11, 59, 30), 36.0)]
    # Cutover at CUT + 500 ms: a reading at CUT + 300 ms is dropped and one at CUT + 700 ms is kept, though both
    # are stored as 12:00:00.
    rows = run([
        Sample(CUT + 300, 1, SleepTemperatures((35.0,))),
        Sample(CUT + 700, 2, SleepTemperatures((35.5,))),
        Sample(CUT + 300, 3, Battery(20, 3600)),
        Sample(CUT + 700, 4, Battery(21, 3610)),
    ], interval=(CUT + 500, None))
    assert rows.temperature == [(L(2026, 6, 1, 12, 0, 0), 35.5)]
    assert rows.ring_battery == [(L(2026, 6, 1, 12, 0, 0), 21)]


def test_interval_drops_rows_at_and_after_the_end_and_keeps_the_one_1_ms_before():
    rows = run([
        Sample(END - 1, 1, Battery(12, 3720)),
        Sample(END, 2, Battery(13, 3730)),
        Sample(END + 1, 3, Battery(14, 3740)),
        Sample(END - 1, 4, SleepTemperatures((36.0,))),
        Sample(END, 5, SleepTemperatures((36.1,))),
        Sample(END + 1, 6, SleepTemperatures((36.2,))),
        beats_record(END - 5 * MIN, 7, 20),          # bin 11:55
        beats_record(END, 8, 20),                    # bin 12:00 = end
        beats_record(END + 5 * MIN, 9, 20),          # bin 12:05
    ], interval=(CUT, END))
    assert rows.ring_battery == [(L(2026, 6, 3, 11, 59, 59), 12)]
    assert rows.temperature == [(L(2026, 6, 3, 11, 59, 59), 36.0)]
    assert rows.heart_rate == [(L(2026, 6, 3, 11, 55), 60, "awake")]
    # A bin starting 1 ms before the end is kept (a pair stamped at its start, so the pair is inside too). Beats
    # cannot show this: at most one beat fits in that 1 ms, and a bin needs 20.
    assert run([Sample(END, 8, HrvWindows(((64, 40),)))], interval=(CUT, END + 1)).heart_rate == [
        (L(2026, 6, 3, 12, 0), 64, "rest")]
    # Beats inside a bin that starts before the end: record 8's 20 beats land at 12:00:01 .. 12:00:20. With the end
    # 1 ms after the last beat all 20 count; with the end at the last beat it is outside, 19 remain, and no row.
    assert run([beats_record(END, 8, 20)], interval=(CUT, END + 20 * SEC + 1)).heart_rate == [
        (L(2026, 6, 3, 12, 0), 60, "awake")]
    assert run([beats_record(END, 8, 20)], interval=(CUT, END + 20 * SEC)).heart_rate == []
    # Sessions starting at or after the end are not written (rule 7 drops them by their end as well).
    assert run([window_sample(END, END + HOUR)], interval=(CUT, END)).sessions == []
    assert run([window_sample(END + 1, END + HOUR)], interval=(CUT, END)).sessions == []


def test_interval_drops_a_session_that_runs_past_the_end_and_a_pair_at_the_end_appears_nowhere():
    # Session 11:00-13:00 starts inside the interval but ends after it, so it is not written (F-5 rule 7).
    # Pairs: 11:55 (50) and 12:00 (52) from a record dated 12:00, 11:59:59.999 (51) from a record dated then. The
    # 12:00 pair is at the end: no heart_rate row and no session series has it.
    samples = [
        window_sample(END - HOUR, END + HOUR),
        Sample(END, 1, HrvWindows(((50, 30), (52, 32)))),
        Sample(END - 1, 2, HrvWindows(((51, 31),))),
    ]
    rows = run(samples, interval=(CUT, END))
    assert rows.sessions == []
    assert rows.heart_rate == [(L(2026, 6, 3, 11, 55), 51, "rest")]
    unfiltered = run(samples)
    assert [p["value"] for p in only_session(unfiltered)["hr_data"]] == [50, 51, 52]
    assert unfiltered.heart_rate == [(L(2026, 6, 3, 11, 55), 51, "rest"), (L(2026, 6, 3, 12, 0), 52, "rest")]


def test_interval_judges_a_temperature_sample_by_its_own_time():
    rows = run([Sample(CUT + 30 * SEC, 1, SleepTemperatures((36.0, 36.1, 36.2)))], interval=(CUT, None))
    assert rows.temperature == [(L(2026, 6, 1, 12, 0, 0), 36.1), (L(2026, 6, 1, 12, 0, 30), 36.2)]


# --- one mixed set: interval None, and determinism under shuffling ---

def mixed_samples() -> list[Sample]:
    night = W0
    samples = [
        window_sample(night, night + 7 * HOUR, 900),
        window_sample(night + 7 * HOUR + 20 * MIN, night + 8 * HOUR, 901),
        window_sample(night - 30 * HOUR, night - 29 * HOUR - 50 * MIN, 902),  # too short
        Sample(night + 30 * MIN, 1, HrvWindows(((58, 40), (57, 42), (0, 30), (56, 44), (59, 41), (60, 39)))),
        Sample(night + 30 * MIN, 2, HrvWindows(((61, 38),))),  # same time as record 1, higher id
        Sample(night + 3 * HOUR, 3, HrvWindows(((52, 50), (51, 52)))),
        Sample(night - 2 * HOUR, 4, Beats(((1000, 1),) * 25 + ((500, 0),) * 3)),
        Sample(night - 2 * HOUR, 5, Beats(((990, 1),) * 25)),
        Sample(night + 2 * HOUR, 6, Beats(((1100, 1),) * 30)),
        Sample(night + HOUR, 7, SleepTemperatures((35.5, 35.6, 35.7, 35.8))),
        Sample(night + HOUR, 8, SleepTemperatures((34.0,))),
        Sample(night + HOUR + 500, 9, Temperatures((33.0, 34.0))),
        Sample(night + 5 * HOUR, 10, Battery(70, 3900)),
        Sample(night + 5 * HOUR, 11, Battery(71, 3910)),
        Sample(night, 12, TimeAnchor(1_780_000_000, 0)),
    ]
    # The two windows merge into 22:00-06:00 (960 slots); 853 of them get a 0x47 record (89 %).
    samples += motion_samples(night, {k: (k * 7) % 23 for k in range(960) if k % 9}, first_id=2000)
    return samples


def test_interval_none_gives_the_same_output_as_without_the_argument():
    samples = mixed_samples()
    unfiltered = derive(samples, UTC_MAP, SERIAL, convert)  # no interval argument
    assert unfiltered.sessions and unfiltered.heart_rate and unfiltered.temperature and unfiltered.ring_battery
    assert unfiltered.sessions[0]["efficiency"] is not None
    assert derive(samples, UTC_MAP, SERIAL, convert, interval=None) == unfiltered
    assert run(samples, interval=(0, None)) == unfiltered


def test_the_same_samples_in_any_order_give_the_same_rows():
    samples = mixed_samples()
    expected = run(samples, tz=LISBON)
    rng = random.Random(20261208)
    for _ in range(25):
        shuffled = samples[:]
        rng.shuffle(shuffled)
        assert run(shuffled, tz=LISBON) == expected


def test_one_window_sample_alone_gives_one_session_and_no_readings():
    rows = run([window_sample(W0, W0 + HOUR)])
    assert len(rows.sessions) == 1
    assert (rows.heart_rate, rows.temperature, rows.ring_battery) == ([], [], [])


# --- 0x72 in the slots 0x47 leaves empty (WP-C, ring-motion-2) ---

T_TEST = 1.5   # tests inject their own statistic and threshold; derive's own are set from the owner's data


@pytest.fixture
def acm_rule(monkeypatch):
    monkeypatch.setattr(derive_mod, "RING_ACM_STAT", 2)
    monkeypatch.setattr(derive_mod, "RING_ACM_T", T_TEST)


def acm_samples(start_ms: int, by_slot: dict[int, float], first_id: int = 5000) -> list[Sample]:
    """One 0x72 record 1 s into each listed slot, statistic 2 = the given value and the others far above T."""
    return [Sample(start_ms + 30 * SEC * slot + SEC, first_id + n, SleepAcm((9.0, 9.0, value, 9.0, 9.0, 9.0)))
            for n, (slot, value) in enumerate(sorted(by_slot.items()))]


def test_0x72_fills_a_night_the_ring_wrote_no_0x47_for(acm_rule):
    # 2 h window (240 slots, 24 epochs): 0x47 only in the first 20 slots (still), 0x72 in the other 220.
    # Epoch e >= 2 has 4 moving slots (sum 20 s: awake) when e % 4 == 0, 3 (15 s: asleep) when e % 4 == 1.
    end = W0 + 2 * HOUR
    moving = {}
    for epoch in range(2, 24):
        count = 4 if epoch % 4 == 0 else 3 if epoch % 4 == 1 else 0
        moving.update({10 * epoch + k: True for k in range(count)})
    acm = {slot: (2.0 if moving.get(slot) else 1.0) for slot in range(20, 240)}
    session = only_session(run([window_sample(W0, end)] + motion_samples(W0, {k: 0 for k in range(20)})
                               + acm_samples(W0, acm)))
    items = session["movement_30_sec"]["items"]
    assert items == [1] * 20 + [2 if moving.get(slot) else 1 for slot in range(20, 240)]
    awake_epochs = [e for e in range(2, 24) if e % 4 == 0]          # 4, 8, ..., 20: 5 epochs
    assert estimate(session) == (0, 300 * len(awake_epochs), 7_200 - 300 * len(awake_epochs),
                                 half_up(Fraction(100 * (7_200 - 1_500), 7_200)))
    assert session["total_sleep_duration"] is not None
    assert session["sleep_algorithm_version"] == "ring-motion-2"


def test_without_0x72_the_same_night_has_no_sleep_time(acm_rule):
    session = only_session(run([window_sample(W0, W0 + 2 * HOUR)] + motion_samples(W0, {k: 0 for k in range(20)})))
    assert session["total_sleep_duration"] is None
    assert session["movement_30_sec"]["items"] == [1] * 20 + [None] * 220


def test_a_slot_with_both_records_takes_the_0x47(acm_rule):
    # 40 min, every slot a 0x47 still; slots 0-3 also hold a moving 0x72: the 0x47s win, nothing is awake.
    samples = [window_sample(W0, W0 + 40 * MIN)] + motion_samples(W0, {k: 0 for k in range(80)})
    samples += acm_samples(W0, {k: 9.0 for k in range(4)})
    session = only_session(run(samples))
    assert session["movement_30_sec"]["items"] == [1] * 80
    assert estimate(session) == (0, 0, 2_400, 100)
    # And a moving 0x47 is not overridden by a still 0x72.
    samples = [window_sample(W0, W0 + 40 * MIN)] + motion_samples(W0, full_coverage(80, {0: 31}))
    samples += acm_samples(W0, {0: 0.0})
    assert only_session(run(samples))["movement_30_sec"]["items"][0] == 4


@pytest.mark.parametrize("value, item", [(T_TEST, 1), (T_TEST + 1e-9, 2), (T_TEST - 1e-9, 1), (0.0, 1)])
def test_moving_is_strictly_above_the_threshold(acm_rule, value, item):
    session = only_session(run([window_sample(W0, W0 + 40 * MIN)] + acm_samples(W0, {k: value for k in range(80)})))
    assert session["movement_30_sec"]["items"] == [item] * 80
    # 10 moving slots of 5 s are 50 s per epoch: every epoch awake; still: none.
    assert session["awake_time"] == (2_400 if item == 2 else 0)


def test_two_0x72_in_one_empty_slot_moving_wins(acm_rule):
    samples = [window_sample(W0, W0 + 40 * MIN)] + acm_samples(W0, {k: 0.0 for k in range(80)})
    samples.append(Sample(W0 + 20 * SEC, 9000, SleepAcm((0.0, 0.0, 2.0, 0.0, 0.0, 0.0))))
    assert only_session(run(samples))["movement_30_sec"]["items"][:2] == [2, 1]


def test_four_of_ten_moving_slots_is_an_awake_epoch_three_is_not(acm_rule):
    for count, awake in ((3, 0), (4, 300)):
        acm = {k: (2.0 if k % 10 < count and k < 10 else 0.0) for k in range(80)}
        session = only_session(run([window_sample(W0, W0 + 40 * MIN)] + acm_samples(W0, acm)))
        assert session["awake_time"] == awake


def test_the_statistic_index_is_the_constant(monkeypatch):
    monkeypatch.setattr(derive_mod, "RING_ACM_T", 1.0)
    samples = [window_sample(W0, W0 + 40 * MIN)] + [
        Sample(W0 + 30 * SEC * k + SEC, 100 + k, SleepAcm((0.0, 0.0, 0.0, 0.0, 0.0, 2.0))) for k in range(80)]
    monkeypatch.setattr(derive_mod, "RING_ACM_STAT", 4)
    assert set(only_session(run(samples))["movement_30_sec"]["items"]) == {1}
    monkeypatch.setattr(derive_mod, "RING_ACM_STAT", 5)
    assert set(only_session(run(samples))["movement_30_sec"]["items"]) == {2}


def test_the_ring_acm_values_are_set_from_the_owners_data():
    """Fails if the three constants go back to the values they held before the owner's statement 6."""
    assert derive_mod.RING_ACM_CALIBRATION in ("overlap-kappa", "quantile-match")
    assert derive_mod.RING_ACM_STAT in range(6)   # 0 may be the real choice, so only the range is checked
    assert derive_mod.RING_ACM_T != 1.0           # statement 6 option B gave 4.4684, never exactly 1.0


# The rows of mixed_samples() (0x47 only, no 0x72), sleep_algorithm_version left out, as derived at ff826df (before
# WP-C): a night with no 0x72 derives byte-identically under ring-motion-2.
NO_0X72_ROWS_SHA256 = "9a0765dc571bed7bb742ae78ffd372654bbcc74877489b59194996db214e85e5"


def _rows_digest(rows: ChunkRows) -> str:
    sessions = [{k: v for k, v in s.items() if k != "sleep_algorithm_version"} for s in rows.sessions]
    return hashlib.sha256(repr((sessions, rows.heart_rate, rows.temperature, rows.ring_battery,
                                rows.activity)).encode()).hexdigest()


def test_a_night_without_0x72_derives_as_before(acm_rule):
    samples = mixed_samples()
    assert not any(isinstance(s.decoded, SleepAcm) for s in samples)
    assert _rows_digest(run(samples)) == NO_0X72_ROWS_SHA256


# --- 0x60 night beats in the 5-minute bins 0x5d leaves empty (WP-E) ---

NIGHT_END = W0 + 40 * MIN


def ibi(at_ms: int, record_id: int, ibis, amplitude: int = 100) -> Sample:
    """A 0x60 record; an item of `ibis` is an interval (amplitude `amplitude`) or an (interval, amplitude) pair."""
    return Sample(at_ms, record_id, IbiAmplitude(tuple(b if isinstance(b, tuple) else (b, amplitude) for b in ibis)))


def alt(n: int, low: int = 990, high: int = 1010) -> list[int]:
    """n beats alternating low, high: the RMSSD of a run is high - low."""
    return [(low, high)[k % 2] for k in range(n)]


def night(*records, extra=()) -> tuple[list, dict]:
    """heart_rate and the one session of a 40-minute window from W0, the 0x60 `records` (lists of beats) 30 s apart
    from W0 (all in its first bin)."""
    samples = [window_sample(W0, NIGHT_END)] + [ibi(W0 + 30 * SEC * k, 7000 + k, r) for k, r in enumerate(records)]
    rows = run(samples + list(extra))
    return rows.heart_rate, only_session(rows)


def test_a_bin_without_a_0x5d_pair_takes_its_0x60_beats():
    heart_rate, session = night(alt(12), alt(12))
    # 24 beats, median 1000: 60 bpm; every adjacent pair differs by 20 ms: RMSSD 20. Stamped at the bin's end.
    assert heart_rate == [(L(2026, 6, 1, 22, 0), 60, "rest")]
    assert session["hr_data"] == [{"timestamp": "2026-06-01T22:05:00", "value": 60}]
    assert session["hrv_data"] == [{"timestamp": "2026-06-01T22:05:00", "value": 20}]
    assert (session["average_heart_rate"], session["lowest_heart_rate"], session["average_hrv"]) == (60.0, 60, 20)


def test_a_bin_with_a_0x5d_pair_ignores_its_0x60_beats():
    heart_rate, session = night(alt(12), alt(12), extra=[Sample(W0 + 2 * MIN, 1, HrvWindows(((55, 40),)))])
    assert heart_rate == [(L(2026, 6, 1, 22, 0), 55, "rest")]
    assert [v["value"] for v in session["hr_data"]] == [55]
    assert [v["value"] for v in session["hrv_data"]] == [40]


def test_0x60_fills_the_next_bin_beside_a_0x5d_pair_and_both_are_in_the_session():
    records = [ibi(W0 + 5 * MIN + 30 * SEC * k, 7000 + k, alt(12)) for k in range(2)]
    rows = run([window_sample(W0, NIGHT_END), Sample(W0 + 2 * MIN, 1, HrvWindows(((55, 40),)))] + records)
    assert rows.heart_rate == [(L(2026, 6, 1, 22, 0), 55, "rest"), (L(2026, 6, 1, 22, 5), 60, "rest")]
    assert [v["value"] for v in only_session(rows)["hr_data"]] == [55, 60]


def test_a_0x80_bin_wins_over_0x60_and_0x60_alone_is_labelled_as_0x80_would_be():
    samples = [ibi(BIN + 30 * SEC * k, 7000 + k, alt(12, 790, 810)) for k in range(2)]   # 75 bpm
    assert day_rows(samples) == [(L(2026, 6, 1, 14, 0), 75, "awake")]
    assert day_rows(samples + [beats_record(BIN + 2 * MIN, 1, 20)]) == [(L(2026, 6, 1, 14, 0), 60, "awake")]


def test_a_bin_needs_twenty_kept_0x60_beats():
    assert night(alt(20))[0] == [(L(2026, 6, 1, 22, 0), 60, "rest")]
    heart_rate, session = night(alt(19))
    assert heart_rate == [] and session["hr_data"] == [] and session["hrv_data"] == []


def candidate_kept(beats) -> bool:
    """One record of 19 other beats and the candidate: the bin has a row exactly when the candidate is kept."""
    return night(beats)[0] != []


@pytest.mark.parametrize("ibi_ms, kept", [(1300, True), (1301, False)])
def test_0x60_thirty_percent_of_the_record_median(ibi_ms, kept):
    # [c] + alt(19): ten 990 and nine 1010 with c above them: median (990 + 1010) / 2 = 1000.
    assert candidate_kept([ibi_ms] + alt(19)) is kept


@pytest.mark.parametrize("ibi_ms, kept", [(2000, True), (2001, False)])
def test_0x60_intervals_above_2000_are_dropped(ibi_ms, kept):
    # Median 1600: 2000 and 2001 are both within 30 %; only the range drops 2001.
    assert candidate_kept([ibi_ms] + alt(19, 1590, 1610)) is kept


@pytest.mark.parametrize("position, amplitude, ibi_ms, kept", [
    (19, 0, 550, False),     # the last beat, under 600 ms, amplitude 0: tail noise
    (18, 0, 550, False),     # the second-to-last too
    (17, 0, 550, True),      # the third-to-last is not in the tail
    (19, 5, 550, True),      # amplitude above 0
    (19, 0, 600, True),      # 600 ms is not under 600
])
def test_0x60_tail_noise(position, amplitude, ibi_ms, kept):
    # Base 560/580 (median 570): 550 and 600 are within 30 % of every median here.
    beats = alt(19, 560, 580)
    beats.insert(position, (ibi_ms, amplitude))
    assert candidate_kept(beats) is kept


def test_0x60_the_record_median_drops_a_beat_the_bin_would_keep():
    # Record B's own median is 600, so its 1000-ms beat is dropped (|1000 - 600| > 180), though it is the bin's
    # median: 19 kept beats, no row. Its 600-ms beats are more than 30 % from the bin's median 1000.
    assert night(alt(19), [600, 600, 600, 600, 600, 1000])[0] == []


@pytest.mark.parametrize("other, kept", [(1300, True), (1400, False)])
def test_0x60_beats_more_than_30_percent_from_the_bin_median_are_dropped(other, kept):
    # Record B's beats pass its own median; the bin's 25 beats have median 1010 (thirteenth of ten 990, nine 1010
    # and six of B): 1300 is within 303 ms of it, 1400 is not, leaving 19 beats.
    assert (night(alt(19), [other] * 6)[0] != []) is kept


def test_0x60_rmssd_takes_only_adjacent_kept_pairs_of_one_record():
    # Record 1: 1000/1040 x 6: 11 pairs of 40. Record 2: 1200, a dropped 2500, then 1000/1040 x 5: 9 pairs of 40.
    # Bridging the dropped beat (1200 -> 1000) or the records (1040 -> 1200) would add a 200 or 160 difference.
    _, session = night(alt(12, 1000, 1040), [1200, 2500] + alt(10, 1000, 1040))
    assert session["hrv_data"] == [{"timestamp": "2026-06-01T22:05:00", "value": 40}]


def test_0x60_rmssd_rounds_half_up_exactly():
    # Differences 1 and 2 alternate: mean square 2.5, sqrt 1.58 -> 2; 1 and 1: 1. Run 999,1000,1002,1003,1005...
    beats = list(accumulate([1000] + [1, 2] * 11))[:23]
    _, session = night(beats)
    assert session["hrv_data"][0]["value"] == 2
    assert derive_mod.half_up(Fraction(3, 2)) == 2   # the same rule as a 0x5d average


def test_a_0x60_bin_with_rmssd_0_gives_no_pair():
    assert night([1000] * 24)[0] == []


# Review a6d7ff8e F2/F3: the edges three mutations and the session selection left untested.

@pytest.mark.parametrize("ibi_ms, kept", [(300, True), (299, False)])
def test_0x60_intervals_below_300_are_dropped(ibi_ms, kept):
    # Base 300/320: 299 is within 30 % of the median 300; only the range drops it.
    assert candidate_kept([ibi_ms] + alt(19, 300, 320)) is kept


def test_0x60_beats_at_or_after_the_interval_end_count_in_no_bin():
    # Interval end 30 s into BIN: the bin starts inside the interval, but the second record's 12 beats lie after
    # the end, leaving 12 beats. Without the interval both records make the bin.
    samples = [ibi(BIN + 30 * SEC * k, 7000 + k, alt(12)) for k in range(2)]
    assert run(samples, interval=(T0, BIN + 30 * SEC)).heart_rate == []
    assert run(samples).heart_rate == [(L(2026, 6, 1, 14, 0), 60, "awake")]


def test_0x60_bpm_rounds_half_up():
    # Ten 950 and ten 970: median 960, 60000 / 960 = 62.5 -> 63 (int() gives 62).
    assert night(alt(20, 950, 970))[0] == [(L(2026, 6, 1, 22, 0), 63, "rest")]


def test_a_session_takes_the_0x60_bins_that_start_inside_it():
    # Window 22:01-22:41. The bin starting 22:00 (stamped 22:05, inside the window) starts before it: out. The bin
    # starting 22:40 (stamped 22:45, after the window) starts inside it: in.
    samples = [window_sample(W0 + MIN, W0 + 41 * MIN)]
    samples += [ibi(W0 + 30 * SEC * k, 7000 + k, alt(12)) for k in range(2)]
    samples += [ibi(W0 + 40 * MIN + 30 * SEC * k, 7100 + k, alt(12, 790, 810)) for k in range(2)]
    session = only_session(run(samples))
    assert session["hr_data"] == [{"timestamp": "2026-06-01T22:45:00", "value": 75}]
