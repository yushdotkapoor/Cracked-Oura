"""
METRICS-2: may our own calories and detected workouts (energy.py) be shown? The owner runs it on the server and pastes
its output; it only reads, and prints only allow-listed aggregates, never a day, a time, a serial or a profile value.

    backend/venv/bin/python -m backend.src.devtools.energy_check [--db PATH]

The limits below were fixed before anybody saw a result; docs/dev/energy-check.md gives the reason for each and how to
read the output. A limit or formula changed after a run needs a new version of this check, not a second reading.

Oura-era days (the newest ERA_DAYS): our formulas on Oura's own `met` minutes against Oura's active and total calories,
and our bouts in those minutes against Oura's workouts. So they test the formulas alone, not the ring's records.
Ring days: the 0x50 records, dated by the decoder's own code from the raw store. Resting MET, minutes covered per day,
minutes sent twice, and the rank correlation of MET with the 0x47 motion at each shift from -15 to +15 minutes, for the
order the decoder uses (last_is_newest) and the reverse (first_is_newest). A best shift of +L means our minutes are L
minutes too early.

A gate is pass, fail or insufficient (too little data, no profile, or two byte orders that cannot be told apart). The
three verdict lines say which components may be shown: each is the worst of its own gates and the ring's four, and for
the total also covered_for_total. The database is opened read-only (immutable), with score_agreement's guard: if the
file changes during the run, only a DatabaseChanged error is printed; run it again.
"""

from __future__ import annotations

import json
import math
import sqlite3
import sys
from bisect import bisect_right
from collections import Counter
from datetime import date, timedelta
from pathlib import Path
from typing import Iterable, Optional

import numpy as np

from backend.src.devtools import score_agreement as sa

VERSION = "energy-check-1"

# --- The limits (docs/dev/energy-check.md) ---

ERA_DAYS = 365                 # the newest Oura-era days read: the profile holds only today's weight
MIN_ERA_DAYS = 30
ACTIVE_MIN_R = 0.90
ACTIVE_MAX_BIAS_PCT = 15       # |mean(ours) - mean(Oura's)| / mean(Oura's)
ACTIVE_MAX_MEDIAN_ERROR_PCT = 20
TOTAL_MAX_BIAS_PCT = 10
TOTAL_MAX_MEDIAN_ERROR_PCT = 10
MIN_WORKOUTS = 20              # of Oura's, and of ours as the confirmed share counts them
WORKOUT_OVERLAP = 0.5          # found: our bouts cover this share of Oura's workout; confirmed: the reverse
MIN_FOUND_PCT = 70
MIN_CONFIRMED_PCT = 50         # our workouts with at least half of their active minutes in Oura's
MIN_REST_MINUTES = 300
REST_MET = (0.9, 1.1)          # the median MET of resting minutes, inclusive
MIN_RING_DAYS = 5              # whole days: the first and the last are left out
MIN_COVERED = 600              # the median day's minutes; energy.MIN_COVERED_MIN
MIN_FULL_COVERED = 1320        # the same for the total calories' verdict only; energy.FULL_COVERED_MIN
MAX_REPEATED_PCT = 10
TIMING_DAYS = 28               # the newest days the shifts are compared on
MAX_SHIFT = 15
MIN_TIMING_MINUTES = 2000
MIN_TIMING_R = 0.30
MAX_BEST_SHIFT = 1
MIN_ORDER_MARGIN = 0.02        # the used order's best correlation above the reverse order's best

# --- The allow-list ---

SECTIONS = ("meta", "calories", "workouts", "ring", "timing", "verdict")
METRICS = (None, "active_calories", "total_calories", "workouts", "rest_asleep", "rest_awake", "rest",
           "covered_minutes", "covered_for_total", "repeated_minutes", "record_minutes", "last_is_newest",
           "first_is_newest", "order_and_shift")
GATES = ("pass", "fail", "insufficient")
STEP = {"r": 0.01, "bias_pct": 1, "median_error_pct": 1, "found_pct": 5, "confirmed_pct": 5, "median_met": 0.1,
        "median_minutes": 10, "median_length": 1, "share_pct": 1, "best_r": 0.01, "best_shift": 1}
N_BINS = (None, "0", "1-4", "5-19", "20-29", "30-99", "100-299", "300-1999", "2000+")
KEYS = ("section", "metric", "statistic", "value", "n")


def _on_grid(statistic: str, value) -> bool:
    return (isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)
            and abs(value / STEP[statistic] - round(value / STEP[statistic])) <= 1e-6)


def _value_ok(statistic: str, value) -> bool:
    if statistic in STEP:
        return _on_grid(statistic, value)
    if statistic == "gate":
        return value in GATES
    if statistic == "profile":
        return value in ("set", "not set")
    if statistic == "version":
        return value == VERSION
    return (statistic == "r_by_shift" and isinstance(value, list) and len(value) == 2 * MAX_SHIFT + 1
            and all(v is None or _on_grid("r", v) for v in value))


def emit(section, metric, statistic, value, n: Optional[int] = None) -> None:
    """Checks one line against the allow-list and queues it for sa.wrapped to print; ValueError (no text) otherwise.
    A count is shown as its bin only."""
    if n is not None:
        n = "0" if n == 0 else N_BINS[2 + bisect_right((5, 20, 30, 100, 300, 2000), n)]
    if not (section in SECTIONS and metric in METRICS and n in N_BINS and _value_ok(statistic, value)):
        raise ValueError
    sa._OUT.append(json.dumps(dict(zip(KEYS, (section, metric, statistic, value, n)))))


def _number(section, metric, statistic, value: float, n: int) -> None:
    emit(section, metric, statistic, sa.grid(value, STEP[statistic]), n)


def _gate(section, metric, enough: bool, ok: bool, n: Optional[int] = None) -> str:
    result = "insufficient" if not enough else "pass" if ok else "fail"  # decided on the unrounded values
    emit(section, metric, "gate", result, n)
    return result


def worst(gates: Iterable[str]) -> str:
    gates = list(gates)
    return "fail" if "fail" in gates else "insufficient" if "insufficient" in gates else "pass"


# --- Oura-era days ---

def oura_days(conn) -> dict:
    """{day: ({minute: MET}, active calories, total calories)} of the newest ERA_DAYS rows with a met series."""
    from backend.src.scores.night import _number as number
    from backend.src.scores.night import series

    out = {}
    for day, met, active, total in conn.execute(
            "SELECT day, met, active_calories, total_calories FROM activity WHERE met IS NOT NULL "
            "ORDER BY day DESC LIMIT ?", (ERA_DAYS,)):
        minutes = {t: number(v) for t, v in series(met) if t is not None and number(v) is not None}
        if minutes:
            out[date.fromisoformat(str(day)[:10])] = (minutes, active, total)
    return out


def calories(days: dict, profile) -> dict:
    """The two calories' gates; both insufficient without a profile."""
    from backend.src import energy

    limits = {"active_calories": (ACTIVE_MIN_R, ACTIVE_MAX_BIAS_PCT, ACTIVE_MAX_MEDIAN_ERROR_PCT),
              "total_calories": (None, TOTAL_MAX_BIAS_PCT, TOTAL_MAX_MEDIAN_ERROR_PCT)}
    needed = (energy.MIN_COVERED_MIN, energy.FULL_COVERED_MIN)
    out = {}
    for at, (metric, (min_r, max_bias, max_error)) in enumerate(limits.items()):
        pairs = []
        for day, (minutes, *theirs) in days.items() if profile else ():
            if len(minutes) >= needed[at] and theirs[at]:  # a 0 is no calories, not a small number
                mets = minutes.values()
                ours = energy.active_kcal(mets, profile) if at == 0 else energy.total_kcal(mets, profile, day)
                pairs.append((ours, theirs[at]))
        n = len(pairs)
        if n < MIN_ERA_DAYS:
            out[metric] = _gate("calories", metric, False, False, n)
            continue
        x, y = np.array(pairs, dtype=float).T
        r, bias = sa._r(x, y), 100 * float((x - y).mean() / y.mean())
        error = 100 * float(np.median(np.abs(x - y) / y))
        if math.isfinite(r):
            _number("calories", metric, "r", r, n)
        _number("calories", metric, "bias_pct", bias, n)
        _number("calories", metric, "median_error_pct", error, n)
        out[metric] = _gate("calories", metric, True, abs(bias) <= max_bias and error <= max_error
                            and (min_r is None or r >= min_r), n)
    return out


def _overlap(a: tuple, b: tuple) -> float:
    return max(0.0, (min(a[1], b[1]) - max(a[0], b[0])).total_seconds())


def workouts(conn, days: dict) -> str:
    """Our workouts in Oura's met minutes against Oura's of 10 minutes or more in the same minutes. One of ours counts
    once, however many bouts it has. It is confirmed when Oura's cover WORKOUT_OVERLAP of its bouts' minutes, and all
    confirmed ones that share a workout of Oura's count as one."""
    from backend.src import energy
    from backend.src.scores.night import to_datetime

    minutes: dict = {}
    for found, _, _ in days.values():
        minutes.update(found)
    ours = energy.workout_bouts(minutes)
    listed = [(to_datetime(a), to_datetime(b)) for a, b in conn.execute(
        "SELECT start_time, end_time FROM workout WHERE start_time IS NOT NULL AND end_time IS NOT NULL")]
    covered = [w for w in listed if w[0].replace(second=0, microsecond=0) in minutes]
    theirs = [w for w in covered if w[1] - w[0] >= energy.WORKOUT_MIN * energy.MINUTE]
    found = sum(sum(_overlap(w, b) for bouts in ours for b in bouts) >= WORKOUT_OVERLAP * (w[1] - w[0]).total_seconds()
                for w in theirs)
    listed_time: list = []  # Oura's workouts joined where they overlap, so that no minute counts twice
    for start, end in sorted(covered):
        if listed_time and start <= listed_time[-1][1]:
            listed_time[-1] = (listed_time[-1][0], max(listed_time[-1][1], end))
        else:
            listed_time.append((start, end))
    unmatched, confirmed = 0, []  # confirmed: sets of Oura's workouts, no two of which share one
    for bouts in ours:
        active = sum((end - start).total_seconds() for start, end, _ in bouts)
        if sum(_overlap(w, b) for w in listed_time for b in bouts) >= WORKOUT_OVERLAP * active:
            touched = {i for i, w in enumerate(covered) if any(_overlap(w, b) for b in bouts)}
            joined = [g for g in confirmed if g & touched]
            confirmed = [g for g in confirmed if not g & touched] + [touched.union(*joined)]
        else:
            unmatched += 1
    counted = len(confirmed) + unmatched
    if theirs:
        _number("workouts", "workouts", "found_pct", 100 * found / len(theirs), len(theirs))
    if counted:
        _number("workouts", "workouts", "confirmed_pct", 100 * len(confirmed) / counted, counted)
    enough = min(len(theirs), counted) >= MIN_WORKOUTS
    return _gate("workouts", "workouts", enough, enough and 100 * found / len(theirs) >= MIN_FOUND_PCT
                 and 100 * len(confirmed) / counted >= MIN_CONFIRMED_PCT, min(len(theirs), counted))


# --- Ring days ---

class Ring:
    """One ring's 0x50, 0x47 and 0x46 records inside its interval, dated as the decoder dates them. Minutes are UTC
    (unix_ms // 60000)."""

    def __init__(self, conn: sqlite3.Connection, ring_id: int):
        from backend.src.ring import derive, layouts, pipeline

        self.records, self.motion, self.worn, self.local = [], {}, set(), None
        run = pipeline._Run(conn, ring_id, lambda: 0)  # its start step and its dating only read
        if not run._read_start() or (last := run._upper_seen_bound()) is None:
            return
        self.local = run.local
        for rec, dated in run.dated_between(run.interval[0], last, (layouts.TAG_ACTIVITY_MET, layouts.TAG_MOTION,
                                                                    layouts.TAG_TEMPERATURE)):
            decoded, _ = pipeline._decode(rec.tag, rec.body)
            at = dated.unix_ms
            if not pipeline._inside(run.interval, at):
                continue
            if isinstance(decoded, layouts.ActivityMet):
                self.records.append((at, decoded.met_x10))
            elif isinstance(decoded, layouts.Motion):
                slots = self.motion.setdefault(at // derive.MET_MINUTE_MS, {})
                slot = at // derive.ACTIVITY_SLOT_MS
                slots[slot] = max(slots.get(slot, 0), decoded.motion_seconds)
            elif isinstance(decoded, layouts.Temperatures) and max(decoded.celsius) >= derive.WEAR_MIN_SKIN_C:
                self.worn.add((at - derive.MET_MINUTE_MS // 2) // derive.MET_MINUTE_MS)
        self.records.sort(key=lambda r: r[0])

    def met(self, reverse: bool = False) -> dict:
        """{minute: MET x 10}, by derive's own rule, or with every record's values in the other order."""
        from backend.src.ring import derive

        out: dict = {}
        for at, values in self.records:
            for minute, value in derive.met_minutes(at, values[::-1] if reverse else values):
                out.setdefault(minute, value)
        return out


def resting(ring_met: list, sleeps: list) -> str:
    """The median MET asleep, and awake but worn with both 30-s motion slots at 0 s. The gate takes the sleep minutes
    when there are enough of them (sitting still is above 1 MET), else the still ones."""
    asleep, still = [], []
    starts = [s for s, _ in sleeps]
    for ring, met in ring_met:
        for minute, value in met.items():
            local = ring.local(minute * 60_000)
            i = bisect_right(starts, local) - 1
            if i >= 0 and local < sleeps[i][1]:
                asleep.append(value / 10)
            elif minute in ring.worn and list(ring.motion.get(minute, {}).values()) == [0, 0]:
                still.append(value / 10)
    for metric, values in (("rest_asleep", asleep), ("rest_awake", still)):
        if values:
            _number("ring", metric, "median_met", float(np.median(values)), len(values))
    values = asleep if len(asleep) >= MIN_REST_MINUTES else still
    enough = len(values) >= MIN_REST_MINUTES
    return _gate("ring", "rest", enough, enough and REST_MET[0] <= float(np.median(values)) <= REST_MET[1], len(values))


def coverage(ring_met: list) -> tuple:
    """The gates (of every component, of the total alone)."""
    counts = Counter(ring.local(minute * 60_000).date() for ring, met in ring_met for minute in met)
    whole = [counts.get(min(counts) + timedelta(days=i), 0)
             for i in range(1, (max(counts) - min(counts)).days)] if counts else []
    if whole:
        _number("ring", "covered_minutes", "median_minutes", float(np.median(whole)), len(whole))
    enough = len(whole) >= MIN_RING_DAYS
    return tuple(_gate("ring", metric, enough, enough and float(np.median(whole)) >= limit, len(whole))
                 for metric, limit in (("covered_minutes", MIN_COVERED), ("covered_for_total", MIN_FULL_COVERED)))


def repeated(ring_met: list) -> str:
    """Values for a minute that has one already: many mean that a byte is not a minute long, or that records overlap."""
    sent = sum(v is not None for ring, _ in ring_met for _, values in ring.records for v in values)
    kept = sum(len(met) for _, met in ring_met)
    lengths = [len(values) for ring, _ in ring_met for _, values in ring.records]
    if sent:
        _number("ring", "record_minutes", "median_length", float(np.median(lengths)), len(lengths))
        _number("ring", "repeated_minutes", "share_pct", 100 * (sent - kept) / sent, sent)
    enough = sent >= MIN_REST_MINUTES
    return _gate("ring", "repeated_minutes", enough, enough and 100 * (sent - kept) / sent <= MAX_REPEATED_PCT, sent)


def shifts(met: dict, motion: dict) -> tuple:
    """([rank correlation of MET at minute m with motion at minute m + L, for L = -15 ... 15; None when too few
    minutes or no spread], the fewest minutes compared)."""
    out, fewest = [], None
    for shift in range(-MAX_SHIFT, MAX_SHIFT + 1):
        pairs = [(value, motion[m + shift]) for m, value in met.items() if m + shift in motion]
        fewest = len(pairs) if fewest is None else min(fewest, len(pairs))
        if len(pairs) < MIN_TIMING_MINUTES:
            out.append(None)
            continue
        x, y = np.array(pairs, dtype=float).T
        r = sa._r(sa._ranks(x), sa._ranks(y))
        out.append(r if math.isfinite(r) else None)
    return out, fewest


def timing(rings: list) -> str:
    """Whether the used order with no shift fits the motion best (of the ring with the most 0x50 records)."""
    ring = max(rings, key=lambda r: len(r.records), default=None)
    records = ring.records if ring else []
    if records:
        since = records[-1][0] - TIMING_DAYS * 86_400_000
        ring.records = [r for r in records if r[0] >= since]
        motion = {m: sum(slots.values()) for m, slots in ring.motion.items()}
        found = {name: shifts(ring.met(reverse), motion)
                 for name, reverse in (("last_is_newest", False), ("first_is_newest", True))}
        several = any(sum(v is not None for v in values) > 1 for _, values in ring.records)
        ring.records = records
        fewest = min(n for _, n in found.values())
        if fewest >= MIN_TIMING_MINUTES:
            best = {}
            for name, (values, n) in found.items():
                known = [v for v in values if v is not None]
                emit("timing", name, "r_by_shift", [None if v is None else sa.grid(v, 0.01) for v in values], n)
                best[name] = max(known, default=-1.0)
                if known:
                    _number("timing", name, "best_r", best[name], n)
                    _number("timing", name, "best_shift", values.index(best[name]) - MAX_SHIFT, n)
            top = best["last_is_newest"]
            margin = top - best["first_is_newest"]
            # Per order: a correlation that says something, and whether its best shift is no shift.
            strong = {name: r >= MIN_TIMING_R for name, r in best.items()}
            near = {name: strong[name] and abs(found[name][0].index(r) - MAX_SHIFT) <= MAX_BEST_SHIFT
                    for name, r in best.items()}
            # Too close to tell the orders apart, unless both say that the time is wrong. One-value records
            # have no order.
            told = not several or abs(margin) >= MIN_ORDER_MARGIN or (all(strong.values()) and not any(near.values()))
            ok = (not several or margin > 0) and near["last_is_newest"]
            return _gate("timing", "order_and_shift", told, ok, fewest)
    return _gate("timing", "order_and_shift", False, False, 0)


# --- The run ---

def _check(conn, profile) -> None:
    from backend.src import energy
    from backend.src.scores.activity import sessions

    emit("meta", None, "version", VERSION)
    emit("meta", None, "profile", "set" if profile else "not set")
    days = oura_days(conn)
    gates = {**calories(days, profile), "workouts": workouts(conn, days)}
    rings = [Ring(conn, ring_id) for ring_id, in conn.execute(
        "SELECT id FROM ring_device WHERE cutover_utc_ms IS NOT NULL ORDER BY id").fetchall()]
    ring_met = [(ring, ring.met()) for ring in rings if ring.records]
    sleeps = sorted(sessions({"bedtime_start": a, "bedtime_end": b} for a, b in conn.execute(
        "SELECT bedtime_start, bedtime_end FROM sleep_session WHERE substr(id, 1, 5) = 'ring-'")))
    rest = resting(ring_met, sleeps)
    covered, covered_for_total = coverage(ring_met)
    shared = [rest, covered, repeated(ring_met), timing(rings)]
    gates["total_calories"] = worst([gates["total_calories"], covered_for_total])
    for component in energy.COMPONENTS:
        emit("verdict", component, "gate", worst([gates[component], *shared]))


def _work(argv: list) -> None:
    parser = sa._Parser(add_help=False)
    parser.add_argument("--db", type=Path)
    args = parser.parse_args(argv)
    from backend.src import paths

    paths.READ_ONLY = True  # before anything loads: get_user_data_dir creates and chmods nothing
    from backend.src import energy

    db = args.db or sa.default_db()
    profile = energy.profile()
    if not db.is_file():
        raise FileNotFoundError
    conn = sqlite3.connect(db.resolve().as_uri() + "?mode=ro&immutable=1", uri=True, isolation_level=None)
    try:
        sa.guarded(db, lambda: _check(conn, profile))
    finally:
        conn.close()


def main(argv: Optional[list] = None) -> int:
    return sa.wrapped(_work, argv)


if __name__ == "__main__":
    sys.exit(main())
