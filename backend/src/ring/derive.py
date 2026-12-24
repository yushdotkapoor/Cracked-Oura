"""
Derivations from decoded ring records (design v3, section F2): the rows of heart_rate, temperature,
ring_battery, sleep_session, ring_activity_5min and ring_met_5min that one decode chunk writes.

Pure: no I/O, no database, no wall clock. `derive` is a function of exactly its arguments (the samples in
any order, the time-zone map, the serial, `convert_ds` and `interval`) and the named constants below. It is
meant to run outside the write transaction; the pipeline (F3) reads the interval once per run, calls derive with
it, and stops the run if the interval it re-reads inside a chunk's transaction differs (amendment 10, F-5 step 5d).

Specification: design v3 with amendments 1, 2, 3, 4, 10 and 11
(amendment 10, SHA-256 c3c5e1f6...18ee, which replaces amendments 5 to 9; amendment 11,
12b248ae...1506, which replaces rule 2 of amendment 10's F-5): F2 as changed by amendment 4 N6 (time in bed) and N7
(repeats removed), and by amendment 10 F-1 (the series) and F-5 (the interval guard, seven rules, rule 2 as
amendment 11 writes it). Amendment 11 is read as corrected by the Project Agent's ruling; see amendment 14: its
test vector places the cutover exactly on a 5-minute bin start. Plus one decision of the Project Agent that F-5
does not yet state: rule 8 below (labels only from written sessions; amendment 10, section P item 1, approved).

These are our own simple rules (binning, plausibility filters, merging bedtime windows, a motion-threshold
sleep estimate). Nothing here comes from Oura's models, scoring or calibration.

Times. Every input instant is UTC milliseconds. A stored local time is `TimezoneMap.to_local` of the exact
instant with the microseconds dropped (E2), so it is floored to the second. Durations are computed in UTC
(D3 item 2). Rounding to an integer is half-up, computed exactly on fractions (`half_up`), never Python's
`round`.

Readings come back in UTC order. Where two rows of one table have the same local timestamp (a clock going
back, a westward zone change, two samples in one second), only the first in UTC order is returned (D3 item
2). So derive removes ring-against-ring repeats before the pipeline sees them: its `ON CONFLICT DO NOTHING`
meets only rows of other sources, and `collided_rows` counts only clashes with export rows or another ring's
rows (amendment 4, N7).

Readings of F2 that the text leaves open, and the choice made here (each is one constant or one function):

- UTC order ties: samples are ordered by (unix_ms, record_id, then sample index in the record).
- time_in_bed = floor(end_ms / 1000) - floor(start_ms / 1000): the difference of the stored, floored bounds
  (`_time_in_bed_s`; amendment 4, N6), so it always equals the stored end minus the stored start. The long_sleep
  test (3 h) and efficiency use it. Whether a session exists stays on milliseconds: the 20-minute and 20-hour
  drops and the merge. So a window 1 ms short of 3 h is long_sleep when its bounds floor 10,800 s apart.
- Session id: `ring-<serial>-<floor(start_ms / 1000)>`.
- The 20-minute and 20-hour drops of rule 2 apply to each window before merging; a dropped window takes no
  part in rule 3. A window whose bound `convert_ds` cannot date (None) is dropped.
- "Overlap or gap under 60 minutes": windows sorted by (start, end) merge while
  `start - end of the merged window so far < 60 min`; windows that touch (gap 0) merge, a gap of exactly
  60 minutes does not.
- Slots (movement and coverage): one per 30 seconds from the start, the partial last slot included
  (`ceil(duration / 30 s)` slots), so every 0x47 record with start <= t < end has a slot. F2 ignores a
  partial last epoch only for epochs.
- Epoch motion sum: the sum of motion_seconds of every 0x47 record with t in the epoch (not per-slot maxima).
- 0x72 (ring-motion-2): a slot with no 0x47 record takes the 0x72 records in it, if any: moving (item 2,
  motion_seconds RING_ACM_MOVING_S) when any has values[RING_ACM_STAT] > RING_ACM_T, else still (item 1, 0 s).
  A 0x47 always wins. Coverage counts slots with either record; a filled slot adds its seconds once to its epoch.
- 0x60 (WP-E, night beats): a 5-minute bin with no 0x5d pair takes one (hr, rmssd) pair from the 0x60 beats in it
  (_ibi_pairs), stamped at the bin's end (scores' RING_HR_STAMP "end"). A beat is stamped as a 0x80 beat (record time
  plus the running sum) and kept when it is in [300, 2000] ms, is not tail noise (one of the record's last two beats,
  under 600 ms, amplitude 0: open_oura tools/sleep_inputs.py), is within 30 % of the median of the record's beats
  that pass those two tests and within 30 % of the median of the bin's beats that pass all three. A bin needs 20 kept
  beats; hr = 60000 / their median, half up; rmssd = the root mean square of the differences of the adjacent beat
  pairs of one record that are both kept, half up; a bin with no such pair or rmssd 0 gives no pair. hr_data and
  hrv_data take the pairs of bins starting in [start, end) with the 0x5d pairs. In heart_rate a 0x60 bin ranks below
  0x5d and 0x80 and its source is decided as a 0x80 bin's.
- 0x5d pairs always give source `rest`, also outside a session (F2 says so for night bins); the
  `[start, end)` session test decides only the source of 0x80 bins, against the sessions this call returns
  (so a session the interval drops makes no bin `rest`).
- hr_data and hrv_data list every pair that passed the guard with start <= t < end, in UTC order, with no
  de-duplication (amendment 10, F-1): two pairs in one 5-minute bin are both in the series though heart_rate keeps
  one. `[]` when there is none; average_heart_rate, average_hrv and lowest_heart_rate are then null.
  movement_30_sec is always written.
- The session dict holds every sleep_session column; the ones F2 does not set (and low_battery_alert) are
  None. Datetimes are naive local datetimes and `day` a date; the stored text format is the writer's.

The `interval` argument (the keyword of amendment 2, B-F3) is `(cutover_utc_ms, end_utc_ms or None)`; None
filters nothing. Its guard is amendment 10, F-5, the one authoritative copy (rules 1 to 7, rule 2 replaced by
amendment 11), plus rule 8, the Project Agent's decision. An instant t passes when `cutover <= t` and (end is None
or `t < end`). The record-level guard (step 5c) runs before derive, in the pipeline. Inside derive, in F-5's order:

1. A 0x5d pair is judged by its stamped instant. A pair that fails feeds nothing: no heart-rate row and no entry
   in a session's hr_data or hrv_data.
2. A 0x80 beat is judged by its own instant: record time plus the running sum of the intervals of all the record's
   beats. A beat that fails is excluded from the bins only (amendment 11): like a beat dropped for
   quality or range it still advances the record's running beat time, and it still counts in the record's median
   m for the 30 % test. Outside beats are not removed before m is computed.
3. A heart-rate row is then judged by the start of its 5-minute bin, whatever it was built from.
4. So a heart-rate row from a pair needs both to pass; a pair that passes stays in its session's series even where
   its bin is dropped.
5. A temperature or battery row is judged by its sample's instant.
6. A 0x47 record has no instant of its own here: it counts in its session whatever its time, and derive never
   drops or splits it.
7. A session is written only when its whole merged window is inside: `cutover <= start` and (end is None or
   `session end <= end`). It is judged after merging (F2 rule 4), so windows that merge across a bound are dropped
   together.
8. The rest and awake labels of 0x80 bins use only the sessions rule 7 keeps (amendment 10, section P item 1,
   approved by the Project Agent; not yet in F-5).

Under rule 7 every 0x47 record and every pair inside a written session's window is inside the interval anyway, so
the pair guard shows only in heart-rate bins, and only at an end off the 5-minute grid. On the cutover side the
beat guard shows only for a beat exactly at the cutover: a beat before the cutover lies in a bin that starts
before it, which rule 3 drops whole.
"""
from __future__ import annotations

import bisect
import math
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from fractions import Fraction
from typing import Any, Callable, Iterable, Optional, Sequence, Union

from backend.src.ingestion.timezones import TimezoneMap
from backend.src.ring.layouts import (
    ActivityMet,
    Battery,
    BedtimeWindow,
    Beats,
    Decoded,
    HrvWindows,
    IbiAmplitude,
    Motion,
    SleepAcm,
    SleepTemperatures,
    Temperatures,
)

__all__ = [
    "Sample",
    "ChunkRows",
    "derive",
    "half_up",
    "movement_item",
    "ibi_keep",
    "met_minutes",
    "SKIN_TEMP_SOURCE",
]

# --- Batched records (F2 "Batched records"; stamping is [M 12]) ---
HRV_SAMPLE_INTERVAL_MS = 300_000          # 0x5d: one (hr, rmssd) pair per 5 minutes
SLEEP_TEMP_SAMPLE_INTERVAL_MS = 30_000    # 0x75: one temperature per 30 seconds

# --- Skin temperature [M 11]: to be settled on the device ---
SKIN_TEMP_SOURCE_0X75 = "0x75"            # every sample of every 0x75 record
SKIN_TEMP_SOURCE_0X46_MAX = "0x46-max"    # the largest value of each 0x46 record
SKIN_TEMP_SOURCES = (SKIN_TEMP_SOURCE_0X75, SKIN_TEMP_SOURCE_0X46_MAX)
SKIN_TEMP_SOURCE = SKIN_TEMP_SOURCE_0X75

# --- Sessions from 0x76 ---
MS_PER_DECISECOND = 100                   # applied by convert_ds: a 0x76 bound is deciseconds of the ring counter
SESSION_MIN_MS = 20 * 60_000              # shorter windows are dropped
SESSION_MAX_MS = 20 * 3_600_000           # longer windows, and longer merged windows, are dropped [M 15]
SESSION_MERGE_GAP_MS = 60 * 60_000        # windows with a gap under this merge [M 15]
SESSION_ID_PREFIX = "ring-"
LONG_SLEEP_MIN_S = 10_800                 # time_in_bed >= this is long_sleep
SESSION_TYPE_LONG = "long_sleep"
SESSION_TYPE_SHORT = "sleep"
SLEEP_ALGORITHM_VERSION = "ring-motion-2"  # 2: 0x72 fills the slots 0x47 leaves empty
AVERAGE_HR_DECIMALS = 1

# --- movement_30_sec ---
MOVEMENT_SLOT_MS = 30_000
MOVEMENT_INTERVAL_S = 30
MOVEMENT_ITEM_STILL = 1                   # motion_seconds 0
MOVEMENT_ITEM_LOW = 2                     # 1 to MOVEMENT_LOW_MAX_S
MOVEMENT_ITEM_MID = 3                     # up to MOVEMENT_MID_MAX_S
MOVEMENT_ITEM_HIGH = 4                    # above
MOVEMENT_LOW_MAX_S = 5
MOVEMENT_MID_MAX_S = 15

# --- 0x72 in the empty slots (WP-C). The three values come from the owner's own_scores_count statement 6. ---
# Source of all three: owner's statement 6, option B: Oura-era moving share 0.110 → v1's in-night 0.89 quantile;
# option A failed (best kappa 0.343 < 0.4).
RING_ACM_STAT = 1                         # v1 of SleepAcm.values: it drops most in a night against outside
RING_ACM_T = 4.4684                       # values[RING_ACM_STAT] > this is moving
RING_ACM_CALIBRATION = "quantile-match"   # option B of statement 6
RING_ACM_MOVING_S = MOVEMENT_LOW_MAX_S    # the top of item 2: >= 20 s per epoch is 4 of 10 slots moving

# --- Our sleep/wake estimate ---
MOTION_COVERAGE_MIN = Fraction(80, 100)   # share of the window's slots that need a 0x47 or 0x72 record
EPOCH_MS = 300_000
EPOCH_S = 300
EPOCH_AWAKE_MOTION_S = 20                 # an epoch whose motion_seconds sum is >= this is awake
LATENCY_ASLEEP_EPOCHS = 2                 # latency ends at the first run of this many non-awake epochs
EFFICIENCY_PERCENT = 100

# --- heart_rate ---
HR_BIN_MS = 300_000                       # bin = floor(UTC seconds / 300)
SOURCE_REST = "rest"
SOURCE_AWAKE = "awake"
BEAT_QUALITY_OK = 1
BEAT_IBI_MIN_MS = 300
BEAT_IBI_MAX_MS = 2_000
BEAT_MEDIAN_TOLERANCE = Fraction(3, 10)   # |ibi - m| <= 0.3 x m, inclusive
HR_BIN_MIN_BEATS = 20
IBI_TAIL_BEATS = 2                        # 0x60 tail noise: one of the last two beats,
IBI_TAIL_MAX_MS = 600                     # under 600 ms, with amplitude 0 (open_oura tools/sleep_inputs.py)
MS_PER_MINUTE = 60_000                    # bpm = 60000 / median ibi

# --- ring_activity_5min (own-scores design 3.8, WP-OS10) ---
ACTIVITY_BIN_MS = HR_BIN_MS               # the heart_rate grid, so a bin joins its heart_rate row
ACTIVITY_MINUTE_MS = 60_000
ACTIVITY_BIN_MINUTES = ACTIVITY_BIN_MS // ACTIVITY_MINUTE_MS
ACTIVITY_SLOT_MS = MOVEMENT_SLOT_MS       # one 0x47 per 30-s slot (the owner's measured mode: 30 s)
ACTIVITY_BIN_SLOTS = ACTIVITY_BIN_MS // ACTIVITY_SLOT_MS
MOTION15_SLOT_MIN_S = 15                  # motion15_mask: slots with >= 15 s (the active rule is applied on read)
MOVING_SLOT_MIN_S = 1                     # moving_slots: slots with motion >= 1 s
WEAR_46_INTERVAL_MS = 60_000              # the measured 0x46 interval mode (60 s, owner's count of 2026-12-18)
WEAR_JOIN_GAP_MS = WEAR_46_INTERVAL_MS // 2  # worn spans this close join: interpolated record times jitter
WEAR_MIN_SKIN_C = 30.0                    # as raw_metrics.MIN_SKIN_TEMP: a 0x46 record at or above marks wear

# --- ring_met_5min (METRICS-2) ---
MET_BIN_MS = HR_BIN_MS                    # five one-minute values a row, on the heart_rate grid
MET_MINUTE_MS = 60_000                    # a 0x50 byte is one minute
MET_BIN_MINUTES = MET_BIN_MS // MET_MINUTE_MS

# --- ring_battery: the pipeline writes these with each level (the columns are NOT NULL; the ring does not say) ---
BATTERY_CHARGING = False
BATTERY_IN_CHARGER = False

LOCAL_TIMESTAMP_FORMAT = "%Y-%m-%dT%H:%M:%S"

_UNIX_EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)
_HALF = Fraction(1, 2)

# Every sleep_session column F2 leaves null on a ring session, plus low_battery_alert, which F2 does not name.
_NULL_SESSION_FIELDS = (
    "deep_sleep_duration",
    "rem_sleep_duration",
    "light_sleep_duration",
    "sleep_phase_5_min",
    "sleep_phase_30_sec",
    "average_breath",
    "restless_periods",
    "readiness",
    "period",
    "sleep_score_delta",
    "readiness_score_delta",
    "low_battery_alert",
)

# (cutover_utc_ms, end_utc_ms or None); not ring.intervals.Interval, which is a dataclass
IntervalBounds = tuple[int, Optional[int]]


@dataclass(frozen=True)
class Sample:
    """One decoded record and the UTC time it was dated to (E1); a batched record is dated at its last sample."""

    unix_ms: int
    record_id: int
    decoded: Decoded


@dataclass
class ChunkRows:
    """
    What one call of `derive` produces. Readings are in UTC order with unique local timestamps per table.

    heart_rate: (local timestamp, bpm, source); temperature: (local timestamp, skin_temp in degrees C);
    ring_battery: (local timestamp, level); sessions: one dict per sleep_session row, in order of start.
    activity: (local timestamp, worn_min, moving_slots, known_slots, worn_mask, known_mask, motion15_mask), one per
    5-minute bin holding a 0x46 or 0x47 record; worn_mask bit i is minute i of the bin, known_mask and
    motion15_mask bit k are 30-s slot k.
    met: (local timestamp, MET x 10 of minutes 0 to 4 or None), one per 5-minute bin with at least one value.
    met_error: the class name of what _met_rows raised (met is then empty), else None.
    """

    heart_rate: list[tuple[datetime, int, str]] = field(default_factory=list)
    temperature: list[tuple[datetime, float]] = field(default_factory=list)
    ring_battery: list[tuple[datetime, int]] = field(default_factory=list)
    sessions: list[dict] = field(default_factory=list)
    activity: list[tuple[datetime, int, int, int, int, int, int]] = field(default_factory=list)
    met: list[tuple[datetime, Optional[int], Optional[int], Optional[int], Optional[int], Optional[int]]] = field(
        default_factory=list)
    met_error: Optional[str] = None


def half_up(value: Union[int, Fraction]) -> int:
    """Round to the nearest integer, halves up: floor(value + 1/2), exactly (F2: `int(x + 0.5)` for x >= 0)."""
    return math.floor(Fraction(value) + _HALF)


def movement_item(motion_seconds: int) -> int:
    """The movement_30_sec item of one slot: 1 for 0 s, 2 for 1-5 s, 3 for 6-15 s, 4 above."""
    if motion_seconds <= 0:
        return MOVEMENT_ITEM_STILL
    if motion_seconds <= MOVEMENT_LOW_MAX_S:
        return MOVEMENT_ITEM_LOW
    if motion_seconds <= MOVEMENT_MID_MAX_S:
        return MOVEMENT_ITEM_MID
    return MOVEMENT_ITEM_HIGH


def _local(tz: TimezoneMap, unix_ms: int) -> datetime:
    """Naive local time of a UTC instant, floored to the second (E2: microseconds zero)."""
    return tz.to_local(_UNIX_EPOCH + timedelta(milliseconds=unix_ms)).replace(microsecond=0)


def _text(moment: datetime) -> str:
    return moment.strftime(LOCAL_TIMESTAMP_FORMAT)


def _admits(interval: Optional[IntervalBounds], unix_ms: int) -> bool:
    """The interval guard on a row's own instant: cutover <= t and (no end or t < end)."""
    if interval is None:
        return True
    cutover_ms, end_ms = interval
    return cutover_ms <= unix_ms and (end_ms is None or unix_ms < end_ms)


def _admits_session(interval: Optional[IntervalBounds], start_ms: int, end_ms: int) -> bool:
    """The whole merged window inside the interval: cutover <= start and (no end or session end <= end) (F-5 rule 7)."""
    if interval is None:
        return True
    cutover_ms, interval_end_ms = interval
    return cutover_ms <= start_ms and (interval_end_ms is None or end_ms <= interval_end_ms)


def _median(values: Sequence[int]) -> Fraction:
    """The median; for an even count, the mean of the two middle values. `values` must not be empty."""
    ordered = sorted(values)
    mid = len(ordered) // 2
    if len(ordered) % 2:
        return Fraction(ordered[mid])
    return Fraction(ordered[mid - 1] + ordered[mid], 2)


def _sample_key(sample: Sample) -> tuple:
    # (unix_ms, record_id) orders distinct records; the repr only makes malformed input (one id twice) deterministic.
    return sample.unix_ms, sample.record_id, repr(sample.decoded)


def _batched_ms(record_ms: int, count: int, index: int, interval_ms: int) -> int:
    """Sample `index` of a record of `count` samples stamped at its last sample."""
    return record_ms - (count - 1 - index) * interval_ms


def _keep_first_local(rows: Iterable[tuple]) -> list:
    """Rows in UTC order; of rows with the same local timestamp (element 0) only the first stays (D3 item 2)."""
    seen: set[datetime] = set()
    out = []
    for row in rows:
        if row[0] not in seen:
            seen.add(row[0])
            out.append(row)
    return out


# --- 0x5d ---

@dataclass(frozen=True)
class _Pair:
    unix_ms: int
    record_id: int
    index: int
    hr_bpm: int
    rmssd_ms: int


def _hrv_pairs(samples: Sequence[Sample]) -> list[_Pair]:
    """Every 0x5d pair with HR and RMSSD both non-zero, stamped as a batched record, in UTC order."""
    pairs = []
    for sample in samples:
        if not isinstance(sample.decoded, HrvWindows):
            continue
        count = len(sample.decoded.pairs)
        for index, (hr_bpm, rmssd_ms) in enumerate(sample.decoded.pairs):
            if hr_bpm == 0 or rmssd_ms == 0:
                continue
            at = _batched_ms(sample.unix_ms, count, index, HRV_SAMPLE_INTERVAL_MS)
            pairs.append(_Pair(at, sample.record_id, index, hr_bpm, rmssd_ms))
    pairs.sort(key=lambda p: (p.unix_ms, p.record_id, p.index))
    return pairs


# --- 0x76 sessions ---

def _session_windows(samples: Sequence[Sample],
                     convert_ds: Callable[[int, int], Optional[int]]) -> list[tuple[int, int]]:
    """F2 "Sessions from 0x76" rules 1 to 3: dated windows, the length drops, the merge, the merged drop."""
    windows = set()  # a set: exact duplicates collapse
    for sample in samples:
        if not isinstance(sample.decoded, BedtimeWindow):
            continue
        start_ms = convert_ds(sample.record_id, sample.decoded.start_ds)
        end_ms = convert_ds(sample.record_id, sample.decoded.end_ds)
        if start_ms is None or end_ms is None:
            continue
        if SESSION_MIN_MS <= end_ms - start_ms <= SESSION_MAX_MS:
            windows.add((start_ms, end_ms))
    return _merge_windows(windows)


def _merge_windows(windows: Iterable[tuple[int, int]]) -> list[tuple[int, int]]:
    """Merge windows that overlap or whose gap is under SESSION_MERGE_GAP_MS; drop merged ones over SESSION_MAX_MS."""
    merged: list[list[int]] = []
    for start_ms, end_ms in sorted(windows):
        if merged and start_ms - merged[-1][1] < SESSION_MERGE_GAP_MS:
            merged[-1][1] = max(merged[-1][1], end_ms)
        else:
            merged.append([start_ms, end_ms])
    return [(start_ms, end_ms) for start_ms, end_ms in merged if end_ms - start_ms <= SESSION_MAX_MS]


def _time_in_bed_s(start_ms: int, end_ms: int) -> int:
    """The stored end minus the stored start, both floored to the second (amendment 4, N6)."""
    return end_ms // 1000 - start_ms // 1000


def _in_window(times: Sequence[int], start_ms: int, end_ms: int) -> slice:
    """The index range of sorted `times` with start_ms <= t < end_ms."""
    return slice(bisect.bisect_left(times, start_ms), bisect.bisect_left(times, end_ms))


def _sleep_estimate(start_ms: int, end_ms: int, time_in_bed: int, motions: Sequence[tuple[int, int]],
                    slot_count: int, covered_slots: int) -> dict[str, Optional[int]]:
    """latency, awake_time, total_sleep_duration and efficiency, or all four None below the coverage."""
    if Fraction(covered_slots, slot_count) < MOTION_COVERAGE_MIN:
        return {"latency": None, "awake_time": None, "total_sleep_duration": None, "efficiency": None}
    epochs = (end_ms - start_ms) // EPOCH_MS  # a partial last epoch is ignored
    sums = [0] * epochs
    for at, motion_seconds in motions:
        epoch = (at - start_ms) // EPOCH_MS
        if epoch < epochs:
            sums[epoch] += motion_seconds
    awake = [total >= EPOCH_AWAKE_MOTION_S for total in sums]
    latency = None
    for first in range(epochs - LATENCY_ASLEEP_EPOCHS + 1):
        if not any(awake[first:first + LATENCY_ASLEEP_EPOCHS]):
            latency = EPOCH_S * first
            break
    awake_time = EPOCH_S * sum(awake)
    total_sleep = EPOCH_S * epochs - awake_time
    return {
        "latency": latency,
        "awake_time": awake_time,
        "total_sleep_duration": total_sleep,
        "efficiency": half_up(Fraction(EFFICIENCY_PERCENT * total_sleep, time_in_bed)),
    }


def _session_row(start_ms: int, end_ms: int, serial: str, tz: TimezoneMap, pairs: Sequence[_Pair],
                 pair_times: Sequence[int], motions: Sequence[tuple[int, int]],
                 motion_times: Sequence[int], acms: Sequence[tuple[int, bool]] = (),
                 acm_times: Sequence[int] = (), ibi: Sequence[_Pair] = (),
                 ibi_starts: Sequence[int] = ()) -> dict[str, Any]:
    time_in_bed = _time_in_bed_s(start_ms, end_ms)
    start_local = _local(tz, start_ms)
    end_local = _local(tz, end_ms)

    # A bin holding both 0x80 and 0x60 beats shows 0x80 in heart_rate but 0x60 here: acceptable, as 0x80 is rare at
    # night and a session's series is otherwise only 0x5d and 0x60.
    inside = sorted([*pairs[_in_window(pair_times, start_ms, end_ms)], *ibi[_in_window(ibi_starts, start_ms, end_ms)]],
                    key=lambda p: (p.unix_ms, p.record_id, p.index))
    hr_data = [{"timestamp": _text(_local(tz, p.unix_ms)), "value": p.hr_bpm} for p in inside]
    hrv_data = [{"timestamp": _text(_local(tz, p.unix_ms)), "value": p.rmssd_ms} for p in inside]
    if inside:
        hr_values = [p.hr_bpm for p in inside]
        average_heart_rate = half_up(Fraction(sum(hr_values) * 10 ** AVERAGE_HR_DECIMALS, len(hr_values))) / (
            10 ** AVERAGE_HR_DECIMALS)
        average_hrv: Optional[int] = half_up(Fraction(sum(p.rmssd_ms for p in inside), len(inside)))
        lowest_heart_rate: Optional[int] = min(hr_values)
    else:
        average_heart_rate = average_hrv = lowest_heart_rate = None

    window_motions = motions[_in_window(motion_times, start_ms, end_ms)]
    slot_count = -(-(end_ms - start_ms) // MOVEMENT_SLOT_MS)  # ceil: the partial last slot counts
    slot_motion: dict[int, int] = {}
    for at, motion_seconds in window_motions:
        slot = (at - start_ms) // MOVEMENT_SLOT_MS
        slot_motion[slot] = max(slot_motion.get(slot, motion_seconds), motion_seconds)
    filled: dict[int, int] = {}
    for at, moving in acms[_in_window(acm_times, start_ms, end_ms)]:
        slot = (at - start_ms) // MOVEMENT_SLOT_MS
        if slot not in slot_motion:
            filled[slot] = max(filled.get(slot, 0), RING_ACM_MOVING_S if moving else 0)
    window_motions = [*window_motions, *((start_ms + slot * MOVEMENT_SLOT_MS, sec) for slot, sec in filled.items())]
    slot_motion.update(filled)
    items = [movement_item(slot_motion[slot]) if slot in slot_motion else None for slot in range(slot_count)]

    row: dict[str, Any] = {
        "id": f"{SESSION_ID_PREFIX}{serial}-{start_ms // 1000}",
        "day": end_local.date(),
        "bedtime_start": start_local,
        "start_time": start_local,
        "bedtime_end": end_local,
        "end_time": end_local,
        "time_in_bed": time_in_bed,
        "type": SESSION_TYPE_LONG if time_in_bed >= LONG_SLEEP_MIN_S else SESSION_TYPE_SHORT,
        "hr_data": hr_data,
        "hrv_data": hrv_data,
        "average_heart_rate": average_heart_rate,
        "average_hrv": average_hrv,
        "lowest_heart_rate": lowest_heart_rate,
        "movement_30_sec": {"interval": MOVEMENT_INTERVAL_S, "timestamp": _text(start_local), "items": items},
        "sleep_algorithm_version": SLEEP_ALGORITHM_VERSION,
    }
    row.update(_sleep_estimate(start_ms, end_ms, time_in_bed, window_motions, slot_count, len(slot_motion)))
    row.update({name: None for name in _NULL_SESSION_FIELDS})
    return row


# --- heart_rate ---

def _beat_bins(samples: Sequence[Sample], interval: Optional[IntervalBounds]) -> dict[int, list[int]]:
    """Kept 0x80 beat intervals by 5-minute bin; a beat outside the interval counts in no bin (F-5 rule 2)."""
    bins: dict[int, list[int]] = {}
    for sample in samples:
        if not isinstance(sample.decoded, Beats):
            continue
        beats = sample.decoded.beats
        # The whole record's plausible beats, inside the interval or not: the interval excludes beats from bins only.
        plausible = [ibi for ibi, quality in beats if _plausible_beat(ibi, quality)]
        if not plausible:
            continue
        median = _median(plausible)
        at = sample.unix_ms
        for ibi, quality in beats:
            at += ibi  # every beat of the record counts in the running sum, kept or not
            if (_plausible_beat(ibi, quality) and abs(ibi - median) <= BEAT_MEDIAN_TOLERANCE * median
                    and _admits(interval, at)):
                bins.setdefault(at // HR_BIN_MS, []).append(ibi)
    return bins


def _plausible_beat(ibi_ms: int, quality: int) -> bool:
    """The first two tests: quality 1 and an interval in [300, 2000] ms."""
    return quality == BEAT_QUALITY_OK and BEAT_IBI_MIN_MS <= ibi_ms <= BEAT_IBI_MAX_MS


def ibi_keep(beats: Sequence[tuple[int, int]]) -> list[bool]:
    """The record tests of one 0x60 record's (ibi_ms, amplitude) beats (module docstring): [300, 2000] ms, not tail
    noise, and within 30 % of the median of the record's beats that pass those two. The bin test is _ibi_pairs'."""
    ok = [BEAT_IBI_MIN_MS <= ibi <= BEAT_IBI_MAX_MS
          and not (k >= len(beats) - IBI_TAIL_BEATS and ibi < IBI_TAIL_MAX_MS and amplitude == 0)
          for k, (ibi, amplitude) in enumerate(beats)]
    plausible = [ibi for (ibi, _), keep in zip(beats, ok) if keep]
    if not plausible:
        return [False] * len(beats)
    median = _median(plausible)
    return [keep and abs(ibi - median) <= BEAT_MEDIAN_TOLERANCE * median for (ibi, _), keep in zip(beats, ok)]


def _ibi_pairs(samples: Sequence[Sample], interval: Optional[IntervalBounds], taken: set[int]) -> list[_Pair]:
    """One (hr, rmssd) pair per 5-minute bin not in `taken`, from its 0x60 beats (module docstring), in UTC order."""
    bins: dict[int, list[tuple[int, int, int]]] = {}  # bin -> (record_id, position, ibi) past the record's tests
    for sample in samples:
        if not isinstance(sample.decoded, IbiAmplitude):
            continue
        beats = sample.decoded.beats
        at = sample.unix_ms
        for position, ((ibi, _), keep) in enumerate(zip(beats, ibi_keep(beats))):
            at += ibi  # every beat of the record counts in the running sum, kept or not
            if keep and at // HR_BIN_MS not in taken and _admits(interval, at):
                bins.setdefault(at // HR_BIN_MS, []).append((sample.record_id, position, ibi))
    out = []
    for bin_index, found in sorted(bins.items()):
        median = _median([ibi for _, _, ibi in found])
        kept = {(rid, pos): ibi for rid, pos, ibi in found if abs(ibi - median) <= BEAT_MEDIAN_TOLERANCE * median}
        squares = [(kept[rid, pos + 1] - ibi) ** 2 for (rid, pos), ibi in kept.items() if (rid, pos + 1) in kept]
        if len(kept) < HR_BIN_MIN_BEATS or not squares:
            continue
        rmssd = (math.isqrt(4 * sum(squares) // len(squares)) + 1) // 2  # sqrt(mean), half up, exactly
        if rmssd:
            out.append(_Pair((bin_index + 1) * HR_BIN_MS, found[0][0], 0,
                             half_up(MS_PER_MINUTE / _median(list(kept.values()))), rmssd))
    return out


def _heart_rate_rows(samples: Sequence[Sample], pairs: Sequence[_Pair], sessions: Sequence[tuple[int, int]],
                     tz: TimezoneMap, interval: Optional[IntervalBounds],
                     ibi: Sequence[_Pair] = ()) -> list[tuple[datetime, int, str]]:
    night: dict[int, int] = {}
    for pair in pairs:  # UTC order, ties by record id: the last one written to a bin is the later sample
        night[pair.unix_ms // HR_BIN_MS] = pair.hr_bpm
    day = {
        bin_index: half_up(MS_PER_MINUTE / _median(ibis))
        for bin_index, ibis in _beat_bins(samples, interval).items()
        if len(ibis) >= HR_BIN_MIN_BEATS
    }
    for pair in ibi:  # 0x60 ranks below 0x80 (its bins exclude the 0x5d ones); the session may still use it (:434)
        day.setdefault(pair.unix_ms // HR_BIN_MS - 1, pair.hr_bpm)
    rows = []
    for bin_index in sorted(night.keys() | day.keys()):
        bin_ms = bin_index * HR_BIN_MS
        if not _admits(interval, bin_ms):
            continue
        if bin_index in night:
            rows.append((_local(tz, bin_ms), night[bin_index], SOURCE_REST))
        else:
            resting = any(start_ms <= bin_ms < end_ms for start_ms, end_ms in sessions)
            rows.append((_local(tz, bin_ms), day[bin_index], SOURCE_REST if resting else SOURCE_AWAKE))
    return _keep_first_local(rows)


# --- temperature and ring_battery ---

def _temperature_rows(samples: Sequence[Sample], tz: TimezoneMap,
                      interval: Optional[IntervalBounds]) -> list[tuple[datetime, float]]:
    source = SKIN_TEMP_SOURCE
    if source not in SKIN_TEMP_SOURCES:
        raise ValueError(f"SKIN_TEMP_SOURCE must be one of {SKIN_TEMP_SOURCES}")
    points: list[tuple[int, int, int, float]] = []
    for sample in samples:
        decoded = sample.decoded
        if source == SKIN_TEMP_SOURCE_0X75 and isinstance(decoded, SleepTemperatures):
            count = len(decoded.celsius)
            for index, celsius in enumerate(decoded.celsius):
                at = _batched_ms(sample.unix_ms, count, index, SLEEP_TEMP_SAMPLE_INTERVAL_MS)
                points.append((at, sample.record_id, index, celsius))
        elif source == SKIN_TEMP_SOURCE_0X46_MAX and isinstance(decoded, Temperatures) and decoded.celsius:
            points.append((sample.unix_ms, sample.record_id, 0, max(decoded.celsius)))
    points.sort()
    return _keep_first_local((_local(tz, at), celsius) for at, _, _, celsius in points if _admits(interval, at))


def _battery_rows(samples: Sequence[Sample], tz: TimezoneMap,
                  interval: Optional[IntervalBounds]) -> list[tuple[datetime, int]]:
    return _keep_first_local(
        (_local(tz, sample.unix_ms), sample.decoded.percent)
        for sample in samples
        if isinstance(sample.decoded, Battery) and _admits(interval, sample.unix_ms)
    )


def _activity_rows(samples: Sequence[Sample], tz: TimezoneMap,
                   interval: Optional[IntervalBounds]) -> list[tuple[datetime, int, int, int, int, int, int]]:
    """
    ring_activity_5min (design 3.8; the Project Agent's rulings D-1 and D-2 of 2026-12-18). Every record outside the
    interval counts in no bin.

    - Motion: a 0x47 record stamped t fills slot t // 30 s (two in one slot: the larger). Per bin, known_mask has a
      bit per slot with a record and motion15_mask one per slot with >= 15 s. Which minutes are active is decided on
      read (scores/activity.py), because the 0x47 coverage is not settled (design 3.8's flag did not close).
    - Wear: a 0x46 record stamped t whose largest value is >= 30.0 C marks [t - 60 s, t) worn. Spans whose gap is at
      most 30 s join (D-1): record times are interpolated between anchors (clock.convert), so the 60-s cadence
      arrives as 60 s +- jitter, and an exact-touch rule would drop minutes. A longer gap (a missing record) stays
      unworn. A minute is worn when the joined spans cover it whole.
    - Sleep is not removed here: sessions can be re-merged, so waking is decided on read.
    """
    slot_motion: dict[int, int] = {}
    spans: list[tuple[int, int]] = []
    bins: set[int] = set()
    for sample in samples:
        decoded, at = sample.decoded, sample.unix_ms
        if not isinstance(decoded, (Motion, Temperatures)) or not _admits(interval, at):
            continue
        bins.add(at // ACTIVITY_BIN_MS)
        if isinstance(decoded, Motion):
            slot = at // ACTIVITY_SLOT_MS
            slot_motion[slot] = max(slot_motion.get(slot, 0), decoded.motion_seconds)
        elif decoded.celsius and max(decoded.celsius) >= WEAR_MIN_SKIN_C:
            spans.append((at - WEAR_46_INTERVAL_MS, at))
    worn = _merge_spans(spans, WEAR_JOIN_GAP_MS)
    worn_starts = [start for start, _ in worn]
    rows = []
    for bin_index in sorted(bins):
        bin_ms = bin_index * ACTIVITY_BIN_MS
        if not _admits(interval, bin_ms):
            continue
        worn_mask = known_mask = motion15_mask = moving = 0
        for minute in range(ACTIVITY_BIN_MINUTES):
            start = bin_ms + minute * ACTIVITY_MINUTE_MS
            i = bisect.bisect_right(worn_starts, start) - 1
            if i >= 0 and worn[i][1] >= start + ACTIVITY_MINUTE_MS:
                worn_mask |= 1 << minute
        first = bin_ms // ACTIVITY_SLOT_MS
        for k in range(ACTIVITY_BIN_SLOTS):
            motion = slot_motion.get(first + k)
            if motion is not None:
                known_mask |= 1 << k
                motion15_mask |= (motion >= MOTION15_SLOT_MIN_S) << k
                moving += motion >= MOVING_SLOT_MIN_S
        rows.append((_local(tz, bin_ms), worn_mask.bit_count(), moving, known_mask.bit_count(), worn_mask,
                     known_mask, motion15_mask))
    return _keep_first_local(rows)


def _merge_spans(spans: Iterable[tuple[int, int]], join_gap_ms: int) -> list[tuple[int, int]]:
    """Sorted, disjoint spans covering the union of `spans`, the gaps of at most `join_gap_ms` filled."""
    merged: list[list[int]] = []
    for start, end in sorted(spans):
        if merged and start - merged[-1][1] <= join_gap_ms:
            merged[-1][1] = max(merged[-1][1], end)
        else:
            merged.append([start, end])
    return [(start, end) for start, end in merged]


def met_minutes(record_ms: int, met_x10: Sequence[Optional[int]]) -> list[tuple[int, int]]:
    """
    (UTC minute = unix_ms // 60000, MET x 10) of each value of a 0x50 record dated record_ms.

    The one place that knows a 0x50 record's order and time: the last byte is the minute that ends at the record's
    time and each byte before it is one minute earlier, as a batched record is stamped at its last sample here. No
    source proves it on a Ring 5; devtools/energy_check.py compares it with the 0x47 motion at other shifts and in
    the other order. A minute is rounded to the nearest whole one, because record times are interpolated.
    """
    out = []
    for index, value in enumerate(met_x10):
        if value is not None:
            end = _batched_ms(record_ms, len(met_x10), index, MET_MINUTE_MS)
            out.append(((end - MET_MINUTE_MS // 2) // MET_MINUTE_MS, value))
    return out


def _met_rows(samples: Sequence[Sample], tz: TimezoneMap, interval: Optional[IntervalBounds]) -> list[tuple]:
    """ring_met_5min: every minute whose start is inside the interval; of two values for one minute the first stays."""
    minutes: dict[int, int] = {}
    for sample in samples:
        if isinstance(sample.decoded, ActivityMet):
            for minute, value in met_minutes(sample.unix_ms, sample.decoded.met_x10):
                if _admits(interval, minute * MET_MINUTE_MS):
                    minutes.setdefault(minute, value)
    bins = sorted({minute // MET_BIN_MINUTES for minute in minutes})
    return _keep_first_local(
        (_local(tz, b * MET_BIN_MS), *(minutes.get(b * MET_BIN_MINUTES + i) for i in range(MET_BIN_MINUTES)))
        for b in bins if _admits(interval, b * MET_BIN_MS))


def derive(samples: Sequence[Sample], tz: TimezoneMap, serial: str,
           convert_ds: Callable[[int, int], Optional[int]], *,
           interval: Optional[IntervalBounds] = None) -> ChunkRows:
    """
    The rows that the given samples produce (F2).

    `samples` may come in any order and may include tags derive does not use (they are ignored).
    `convert_ds(record_id, deciseconds)` dates a 0x76 bound (deciseconds of that record's counter, which it
    multiplies by MS_PER_DECISECOND) with the segment chosen for that record, in UTC ms, or None.
    `interval` is (cutover_utc_ms, end_utc_ms or None); see the module docstring. `tz` must not be empty: an
    empty TimezoneMap would fall back to this machine's zone.

    Deterministic, and touches no database, file or clock.
    """
    if not tz:
        raise ValueError("derive needs a non-empty TimezoneMap")
    if interval is not None and len(interval) != 2:
        raise ValueError("interval must be (cutover_utc_ms, end_utc_ms or None)")
    ordered = sorted(samples, key=_sample_key)

    windows = [(start_ms, end_ms) for start_ms, end_ms in _session_windows(ordered, convert_ds)
               if _admits_session(interval, start_ms, end_ms)]
    # A 0x5d pair is judged by its stamped instant; one outside the interval feeds neither a heart-rate bin nor a
    # session's hr_data and hrv_data (amendment 10, F-5 rule 1).
    pairs = [pair for pair in _hrv_pairs(ordered) if _admits(interval, pair.unix_ms)]
    pair_times = [p.unix_ms for p in pairs]
    motions = sorted(
        (s.unix_ms, s.decoded.motion_seconds) for s in ordered if isinstance(s.decoded, Motion)
    )
    motion_times = [at for at, _ in motions]
    acms = sorted((s.unix_ms, s.decoded.values[RING_ACM_STAT] > RING_ACM_T) for s in ordered
                  if isinstance(s.decoded, SleepAcm))
    acm_times = [at for at, _ in acms]
    ibi = _ibi_pairs(ordered, interval, {p.unix_ms // HR_BIN_MS for p in pairs})
    ibi_starts = [p.unix_ms - HR_BIN_MS for p in ibi]
    sessions = [
        _session_row(start_ms, end_ms, serial, tz, pairs, pair_times, motions, motion_times, acms, acm_times,
                     ibi, ibi_starts)
        for start_ms, end_ms in windows
    ]
    met, met_error = [], None
    try:
        met = _met_rows(ordered, tz, interval)
    except Exception as e:  # these rows feed estimates only: their failure must not hold back the others
        met_error = e.__class__.__name__
    return ChunkRows(
        heart_rate=_heart_rate_rows(ordered, pairs, windows, tz, interval, ibi),
        temperature=_temperature_rows(ordered, tz, interval),
        ring_battery=_battery_rows(ordered, tz, interval),
        sessions=sessions,
        activity=_activity_rows(ordered, tz, interval),
        met=met,
        met_error=met_error,
    )
