"""
The two sleep/wake candidates (3.3) on the shared binary slots (3.2) and their shared outputs. A minute list holds
True (wake), False (sleep) or None (unknown); minute j covers slots 2j and 2j+1 from the window start.
"""

from __future__ import annotations

import math
from datetime import timedelta
from fractions import Fraction
from statistics import median
from typing import Optional

from . import constants as c
from . import night as _night

_NULL = {"tst_s": None, "efficiency": None, "latency_s": None, "waso_s": None, "awake_time_s": None,
         "awakenings": None, "onset": None, "final_wake": None}


def coverage_ok(slots: list) -> bool:
    """Known slots / window slots >= COVERAGE_MIN.
    shortcut: a plain share; if the WP-OS0 count leaves check 6's 0x47 flag open, the coverage rule goes here."""
    return bool(slots) and sum(s is not None for s in slots) >= c.COVERAGE_MIN * len(slots)


def minutes_a(slots: list, time_in_bed_s: float) -> list:
    """items-motion-1: 5-min epochs from the start (a partial last one ignored); >= 5 known slots, else unknown;
    awake when moving x 10 / known >= 4. Each epoch's five minutes take its state."""
    out = []
    for e in range(int(time_in_bed_s) // (c.EPOCH_SLOTS * c.SLOT_S)):
        epoch = slots[e * c.EPOCH_SLOTS:(e + 1) * c.EPOCH_SLOTS]
        known = [s for s in epoch if s is not None]
        state = None if len(known) < c.EPOCH_MIN_KNOWN else sum(known) * c.EPOCH_SLOTS >= c.EPOCH_AWAKE_M * len(known)
        out += [state] * (c.EPOCH_SLOTS // c.MINUTE_SLOTS)
    return out


def activity(slots: list) -> list:
    """a_j: moving slots of minute j; one known slot counts double; None with no known slot."""
    out = []
    for j in range(math.ceil(len(slots) / c.MINUTE_SLOTS)):
        known = [s for s in slots[j * c.MINUTE_SLOTS:(j + 1) * c.MINUTE_SLOTS] if s is not None]
        out.append(None if not known else sum(known) * c.MINUTE_SLOTS // len(known))
    return out


def wake_candidates(a: list) -> list:
    """S_j = sum(a) x 7 / known over the known minutes j-4 ... j+2 inside the window; wake at S_j >= 3; unknown
    below 4 known minutes."""
    out = []
    for j in range(len(a)):
        known = [v for v in a[max(0, j - c.B_BEFORE):j + c.B_AFTER + 1] if v is not None]
        out.append(None if len(known) < c.B_MIN_KNOWN else sum(known) * c.B_WINDOW >= c.B_WAKE_S * len(known))
    return out


def rescore(labels: list) -> list:
    """Webster-style, one left-to-right pass on the candidate labels: after >= 10 wake minutes the next 3 minutes,
    after >= 4 the next 1, become wake while they are sleep. Unknown minutes break the runs."""
    out = list(labels)
    run = pending = 0
    for j, label in enumerate(labels):
        if label is None:
            run = pending = 0
        elif label:
            run += 1
            pending = 0
        else:
            if run:
                pending = next((n for least, n in c.RESCORE_RULES if run >= least), 0)
                run = 0
            if pending:
                out[j] = True
                pending -= 1
    return out


def hr_rule(labels: list, slots: list, hr: list, start, time_in_bed_s: float) -> list:
    """A sleep minute becomes wake when its HR window has HR >= the night median + 10 bpm and holds a moving slot.
    The median is over the values whose covered interval starts inside the window; off below 6 values."""
    end = start + timedelta(seconds=time_in_bed_s)
    values = [v for t, v in hr if start <= t < end]
    if len(values) < c.HR_RULE_MIN_VALUES:
        return list(labels)
    limit = median(values) + c.HR_RULE_BPM
    out = list(labels)
    for j, label in enumerate(labels):
        if label is not False:
            continue
        window = _night.window_at(hr, start + timedelta(seconds=(2 * j + 1) * c.SLOT_S))
        if window is None or window[1] < limit:
            continue
        first = math.ceil((window[0] - start) / timedelta(seconds=c.SLOT_S))
        last = math.ceil((window[0] + c.HR_WINDOW - start) / timedelta(seconds=c.SLOT_S))
        if any(slots[max(0, first):max(0, last)]):
            out[j] = True
    return out


def minutes_b(slots: list, hr: list, start, time_in_bed_s: float) -> list:
    """own-sw-1: minute activity, the moving window, the rescoring, then the HR rule."""
    return hr_rule(rescore(wake_candidates(activity(slots))), slots, hr, start, time_in_bed_s)


def outputs(minutes: list, start, time_in_bed_s: float) -> dict:
    """Onset, final wake, TST, awake_time, latency, efficiency, WASO and awakenings > 5 min from a minute list."""
    run = 0
    onset: Optional[int] = None
    for j, label in enumerate(minutes):
        run = run + 1 if label is False else 0
        if run == c.ONSET_SLEEP_MINUTES:
            onset = j - run + 1
            break
    if onset is None:
        return dict(_NULL)
    final = max(j for j, label in enumerate(minutes) if label is False) + 1
    inside = minutes[onset:final]
    tst = 60 * inside.count(False)
    awakenings = wake = 0
    for label in inside + [None]:
        if label is True:
            wake += 1
        else:
            awakenings += wake >= c.AWAKENING_MIN_MINUTES
            wake = 0
    known = sum(label is not None for label in minutes)
    return {"tst_s": tst, "efficiency": math.floor(Fraction(100 * tst, int(time_in_bed_s)) + Fraction(1, 2)),
            "latency_s": 60 * onset, "waso_s": 60 * inside.count(True), "awake_time_s": 60 * known - tst,
            "awakenings": awakenings, "onset": start + timedelta(minutes=onset),
            "final_wake": start + timedelta(minutes=final)}


def candidate(name: str, night: dict) -> dict:
    """One candidate on one night's features: the shared outputs plus moving_share; all None below the coverage."""
    if name not in c.CANDIDATES:
        raise ValueError
    slots, tib, start = night.get("slots") or [], night.get("time_in_bed_s"), night.get("start")
    if not tib or start is None or not coverage_ok(slots):
        return {**_NULL, "moving_share": None}
    if name == "items-motion-1":
        minutes = minutes_a(slots, tib)
    else:
        minutes = minutes_b(slots, night.get("hr") or [], start, tib)
    known = [s for s in slots if s is not None]
    return {**outputs(minutes, start, tib), "moving_share": sum(known) / len(known)}
