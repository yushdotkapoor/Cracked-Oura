"""
The phone's stored sync log, summed up night by night: background syncs while locked, the loop sign and the drift of
the phone's two clocks. Read-only; it never needs the service.

    backend/venv/bin/python -m backend.src.devtools.sync_log_summary

It reads the log `cli ring diag` shows (ring/synclog.py's stored()[0]). The phone wrote every line, so nothing of a
line's text is printed: only counts, durations, clock differences and times. On any error only the exception's class
name is printed, and the exit code is 1.

Locked hours: no line marks the app's coming to the foreground, so a night is 00:00-07:00 server local time, and it
counts as locked when no `launch: app` and no `clocks:` line falls inside (`clocks:` is written each time Today or
Status opens or is pulled down, so it marks the app open). The clock drift of a night compares wall - monotonic at the
last `clocks:` line before the night and the first one after it. It reverts when the drift is more than
5 s + span/5000 (the 200 ppm PKG-7a tolerates), span being the wall time between the two readings: a stopped clock
shows minutes or hours.
"""

from __future__ import annotations

import re
import statistics
import sys
from datetime import date, datetime, time, timedelta, timezone
from typing import Dict, List, Optional, Tuple

LOCK_START = time(0, 0)
LOCK_END = time(7, 0)
DRIFT_BASE_S = 5.0  # PKG-7a tolerates 5 s + span/5000 (200 ppm); more means the monotonic clock stopped
DRIFT_RATE = 5000
LOOP_LINES = 10  # more than this many within LOOP_WINDOW_S is the loop sign
LOOP_WINDOW_S = 300
AFTER_OK_S = 3 * 3600  # Schedule.swift afterOkMs
TOO_SOON_S = 60
_ROTATED_BYTES = 524_288 - 1024  # the phone's two files are 512 KiB each (SyncLogFile.swift fileLimit)

_LINE = re.compile(r"([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3})Z ([a-z]{1,16}) (.*)")
# (category, pattern) -> kind. Each pattern is fullmatched; the formats are pinned in the tests.
_KINDS = [
    ("background", re.compile(r"refresh task: started"), "refresh_started"),
    ("background", re.compile(r"refresh task: (completed|expired) after ([0-9]{1,12}) ms"), "refresh_end"),
    ("background", re.compile(r"armed a connect(?: in [0-9]{1,12} s)?"), "armed"),
    ("background", re.compile(r"connected: session started"), "session"),
    ("background", re.compile(r"connect failed|connect failed before the next attempt"
                              r"|connected before the next attempt: link cancelled"), "loop"),
    ("background", re.compile(r"launch: app .*"), "launch"),
    ("background", re.compile(r"clocks: wall ([0-9]{1,16}) ms, monotonic ([0-9]{1,16}) ms, no boot id"), "clocks"),
    ("background", re.compile(r"clocks: wall [0-9]{1,16} ms, no monotonic clock"), "no_mono"),
    ("background", re.compile(r"skipped: .*"), "skipped"),
    ("drain", re.compile(r"skipped: .*"), "skipped"),
    ("drain", re.compile(r"latched: .*"), "latched"),
    ("drain", re.compile(r"session ended: (ok|error|latched|skipped)(?: \(.*\))?"), "ended"),
    ("upload", re.compile(r".*no answer \((tls|closedWithoutResponse|timeout|network|cancelled|tooLarge)\b.*"),
     "no_answer"),
]

Event = Tuple[datetime, str, Tuple[str, ...]]  # local time, kind, the matched groups (fixed words or digits only)


def parse(lines: List[str]) -> Tuple[List[Event], int]:
    """The known lines as events, oldest first, and the count of lines that do not parse."""
    events: List[Event] = []
    bad = 0
    for line in lines:
        m = _LINE.fullmatch(line)
        if not m:
            bad += 1
            continue
        try:
            at = datetime.strptime(m[1], "%Y-%m-%dT%H:%M:%S.%f").replace(tzinfo=timezone.utc).astimezone()
        except ValueError:
            bad += 1
            continue
        for category, pattern, kind in _KINDS:
            k = pattern.fullmatch(m[3]) if m[2] == category else None
            if k:
                events.append((at, kind, k.groups()))
                break
        else:
            events.append((at, "other", ()))  # counts toward the span only
    events.sort(key=lambda e: e[0])
    return events, bad


def _hm(t: datetime) -> str:
    return t.strftime("%m-%d %H:%M")


def loop_sign(events: List[Event]) -> Optional[datetime]:
    """The time the loop sign first fired: more than LOOP_LINES loop lines within LOOP_WINDOW_S."""
    times = [t for t, kind, _ in events if kind == "loop"]
    for i in range(LOOP_LINES, len(times)):
        if (times[i] - times[i - LOOP_LINES]).total_seconds() <= LOOP_WINDOW_S:
            return times[i]
    return None


def too_soon(events: List[Event]) -> List[datetime]:
    """Session starts less than 3 hours (less a minute) after a `session ended: ok`, the app not opened between."""
    hits = []
    ok_at: Optional[datetime] = None
    for t, kind, groups in events:
        if kind in ("launch", "clocks", "no_mono"):
            ok_at = None
        elif kind == "ended":
            ok_at = t if groups[0] == "ok" else None
        elif kind == "session" and ok_at is not None:
            if (t - ok_at).total_seconds() < AFTER_OK_S - TOO_SOON_S:
                hits.append(t)
            ok_at = None
    return hits


def summarize(events: List[Event], bad: int, size: int, count: int) -> List[str]:
    out = []
    if events:
        first, last = events[0][0], events[-1][0]
        out.append(f"Sync log of phone 1: {count} lines, {size} bytes, {_hm(first)} to {_hm(last)} server local time.")
    else:
        first = last = None
        out.append(f"Sync log of phone 1: {count} lines, {size} bytes, no line parses.")
    rotated = size >= _ROTATED_BYTES
    out.append("Rotated: " + ("yes, older days may be gone; the summary starts at the first line." if rotated
                              else "no."))
    if bad:
        out.append(f"Lines that do not parse: {bad} (not shown).")
    out.append(f"Locked hours: {LOCK_START:%H:%M}-{LOCK_END:%H:%M} server local time, a proxy: no line marks the "
               "foreground; a night with a launch: app or clocks: line inside counts as opened.")
    hits = too_soon(events)
    clocks = [(t, int(g[0]) - int(g[1]), int(g[1])) for t, kind, g in events if kind == "clocks"]
    nights = 0
    synced = 0
    revert: Optional[Tuple[date, float, float, float]] = None
    clock_nights = 0
    if first is not None and last is not None:
        day = first.date()
        while day <= last.date():
            start = datetime.combine(day, LOCK_START).astimezone()
            end = datetime.combine(day, LOCK_END).astimezone()
            day += timedelta(days=1)
            if start < first or end > last:
                continue  # the log does not cover the whole night
            inside = [e for e in events if start <= e[0] < end]
            kinds = [k for _, k, _ in inside]
            locked = not any(k in ("launch", "clocks", "no_mono") for k in kinds)
            sessions = [t for t, k, _ in inside if k == "session"]
            ends = {w: sum(1 for _, k, g in inside if k == "ended" and g[0] == w)
                    for w in ("ok", "error", "latched", "skipped")}
            ms = [int(g[1]) for _, k, g in inside if k == "refresh_end"]
            done = sum(1 for _, k, g in inside if k == "refresh_end" and g[0] == "completed")
            gaps = [(b - a).total_seconds() / 3600 for a, b in zip(sessions, sessions[1:])]
            row = (f"Night {start:%Y-%m-%d} {'locked' if locked else 'opened'}: refresh "
                   f"{kinds.count('refresh_started')} started, {done} completed, {len(ms) - done} expired")
            if ms:
                row += f" (median {statistics.median(ms):.0f} ms, max {max(ms)} ms)"
            row += (f"; sessions {len(sessions)}, ended ok {ends['ok']}, error {ends['error']}, latched "
                    f"{ends['latched']}, skipped {ends['skipped'] + kinds.count('skipped')}")
            if gaps:
                row += f", gaps {min(gaps):.1f}-{max(gaps):.1f} h"
            row += (f"; latched {kinds.count('latched')}, launch {kinds.count('launch')}, too soon "
                    f"{sum(1 for h in hits if start <= h < end)}")
            out.append(row)
            if locked:
                nights += 1
                synced += bool(sessions)
            before = [c for c in clocks if c[0] < start]
            after = [c for c in clocks if c[0] >= end]
            if not before or not after:
                out.append("  clocks: no reading before and after this night")
                continue
            a, b = before[-1], after[0]
            if b[2] < a[2]:
                out.append(f"  clocks: the phone restarted between {_hm(a[0])} and {_hm(b[0])}, not counted")
                continue
            drift = (b[1] - a[1]) / 1000
            clock_nights += 1
            span_s = (b[0] - a[0]).total_seconds()
            allowed = DRIFT_BASE_S + span_s / DRIFT_RATE
            flag = abs(drift) > allowed
            out.append(f"  clocks: difference {a[1]} ms at {_hm(a[0])}, {b[1]} ms at {_hm(b[0])}, "
                       f"min {min(a[1], b[1])}, max {max(a[1], b[1])}, "
                       f"drift {drift:.1f} s over {span_s / 3600:.1f} h (allowed {allowed:.1f} s)"
                       + ("  FLAG" if flag else ""))
            if flag and revert is None:
                revert = (start.date(), drift, span_s / 3600, allowed)
    no_mono = sum(1 for _, k, _ in events if k == "no_mono")
    if no_mono:
        out.append(f"No monotonic clock: {no_mono} clocks: lines.")
    if hits:
        out.append(f"Syncs too often: {len(hits)} in the whole log, first at {_hm(hits[0])}.")
    fired = loop_sign(events)
    out.append("Loop sign: " + (f"first at {_hm(fired)}." if fired else "none."))
    trouble: Dict[str, int] = {}
    for _, k, g in events:
        if k == "no_answer":
            trouble[g[0]] = trouble.get(g[0], 0) + 1
    if trouble:
        out.append("Uploads without an answer: " + ", ".join(f"{n} {w}" for w, n in sorted(trouble.items())) + ".")
    if revert:
        out.append(f"Clock check: REVERT (night {revert[0]:%Y-%m-%d}: drift {revert[1]:.1f} s over {revert[2]:.1f} h, "
                   f"allowed {revert[3]:.1f} s)")
    elif clock_nights:
        out.append(f"Clock check: PASS ({clock_nights} night{'' if clock_nights == 1 else 's'} measured)")
    else:
        out.append("Clock check: NO DATA (no night has a clocks: line before and after it)")
    out.append(f"Background syncs while locked: seen on {synced} of {nights} nights")
    return out


def main() -> int:
    try:
        from backend.src import paths

        paths.READ_ONLY = True  # the data directory is resolved but nothing in it is created
        from backend.src.ring import synclog

        logs = synclog.stored()
        if not logs:
            print("No sync log is stored. On the phone: Status, then Send sync log. Then run this again.")
            return 1
        size, lines = synclog.read(logs[0])
        events, bad = parse(lines)
        print("\n".join(summarize(events, bad, size, len(lines))))
        return 0
    except BaseException as exc:
        print(type(exc).__name__)
        return 1


if __name__ == "__main__":
    sys.exit(main())
