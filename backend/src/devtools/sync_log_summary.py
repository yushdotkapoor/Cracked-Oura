"""
The phone's stored sync log, summed up night by night: background syncs while locked, the loop sign and the drift of
the phone's two clocks. Read-only; it never needs the service.

    backend/venv/bin/python -m backend.src.devtools.sync_log_summary [--zone <IANA name>]

It reads the newest `<data_dir>/sync_logs/<8 hex>.log` by modification time, opened read-only without following a
link, at most 1 MiB; it reads nothing else (not ring_devices.json) and changes nothing. The phone wrote every line, so
nothing of a line's text is printed: only counts, durations, clock differences and times. On any error only the
exception's class name is printed, and the exit code is 1.

Nights: 00:00-07:00 in `--zone` (default: the server's zone). No line marks the app's coming to the foreground, so a
night counts as opened when a `clocks:` line (written when Today or Status opens or is pulled down) or a dashboard
line of a foreground load falls inside it. `launch: app` is no open: iOS also relaunches the app in the background.
A night is synced when a session that started in it ended ok.

Clocks: drift is measured per pair of consecutive `clocks:` readings that spans a locked night, against
5 s + span/5000 (the 200 ppm PKG-7a tolerates). A stopped monotonic clock shows on every night; a phone restart once.
So REVERT needs at least 2 pairs over the limit, and at least half of the measured pairs; fewer is UNSURE.
"""

from __future__ import annotations

import argparse
import os
import re
import stat
import statistics
import sys
from datetime import date, datetime, time, timedelta, timezone, tzinfo
from typing import Callable, Dict, List, Optional, Tuple

LOCK_START = time(0, 0)
LOCK_END = time(7, 0)
DRIFT_BASE_S = 5.0  # PKG-7a tolerates 5 s + span/5000 (200 ppm); more means the monotonic clock stopped
DRIFT_RATE = 5000
LOOP_LINES = 10  # more than this many within LOOP_WINDOW_S is the loop sign
LOOP_WINDOW_S = 300
AFTER_OK_S = 3 * 3600  # Schedule.swift afterOkMs
TOO_SOON_S = 60
SESSION_MAX_S = 3600  # an end line later than this after a start closes no session
PAST_DAYS = 60  # lines older than this, or more than FUTURE_DAYS ahead of the run, are out of range
FUTURE_DAYS = 1
MAX_NIGHTS = 14
MAX_BYTES = 1_048_576  # ring/synclog.py MAX_BYTES
_ROTATED_BYTES = 524_288 - 1024  # the phone's two files are 512 KiB each (SyncLogFile.swift fileLimit)
_LOG_NAME = re.compile(r"[0-9a-f]{8}\.log")  # ring/synclog.py _LOG_NAME_RE

_LINE = re.compile(r"([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3})Z ([a-z]{1,16}) (.*)")
# (category, pattern, kind), first match wins. Groups hold fixed words or digits only, never the phone's free text.
_KINDS = [
    ("background", r"refresh task: started", "refresh_started"),
    ("background", r"refresh task: (completed|expired) after ([0-9]{1,12}) ms", "refresh_end"),
    ("background", r"refresh task not scheduled", "not_scheduled"),
    ("background", r"armed a connect(?: in [0-9]{1,12} s)?", "armed"),
    ("background", r"connected: session started", "session"),
    ("background", r"connect failed", "failed"),
    ("background", r"connect failed before the next attempt", "failed_early"),
    ("background", r"connected before the next attempt: link cancelled", "cancelled_early"),
    ("background", r"connect not armed: Bluetooth is off", "bt_off"),
    ("background", r"launch: app .*", "launch"),
    ("background", r"clocks: wall ([0-9]{1,16}) ms, monotonic ([0-9]{1,16}) ms, no boot id", "clocks"),
    ("background", r"clocks: wall [0-9]{1,16} ms, no monotonic clock", "no_mono"),
    ("background", r"skipped: .*", "skipped"),
    ("drain", r"skipped: a session of this ring is running|skipped: a session is already running", "skipped_busy"),
    ("drain", r"skipped: .*", "skipped"),
    ("drain", r"latched: .*", "latched"),
    ("drain", r"session ended: (ok|error|latched|skipped)(?: \(.*\))?", "ended"),
    ("drain", r"session cancelled: .*, not saved", "session_cancelled"),
    # Only a foreground load writes these (DashboardClient.fetch for each endpoint, DashboardModel); not the launch's
    # "access: an old token ..." line, which a background launch writes too (AppScreens.launch).
    ("dashboard", r"(?:today|night|metric|week|metrics): .*"
                  r"|access: (?:a token came|refused, status .*|no answer \(.*\))", "dashboard"),
    ("upload", r".*no answer \((tls|closedWithoutResponse|timeout|network|cancelled|tooLarge)\b.*", "no_answer"),
]
_COMPILED = [(c, re.compile(p), k) for c, p, k in _KINDS]
OPEN_KINDS = {"clocks", "no_mono", "dashboard"}
LOOP_KINDS = {"failed", "failed_early", "cancelled_early"}
CLOSERS = {"ended", "skipped", "skipped_busy", "latched"}
TROUBLE = [("failed", "connect failed"), ("failed_early", "failed early"), ("cancelled_early", "connected early"),
           ("session_cancelled", "session cancelled"), ("bt_off", "Bluetooth off"),
           ("not_scheduled", "refresh not scheduled"), ("error", "ended error"), ("latched", "ended latched"),
           ("skipped", "ended skipped")]

Event = Tuple[datetime, str, Tuple[str, ...]]  # UTC time, kind, the matched groups
Night = Tuple[date, datetime, datetime, bool]  # date, start, end, locked
Pair = Tuple[date, str, float, float, float, bool, bool]  # first locked night, times, drift s, span h, allowed s,
# flagged, a launch between


def parse(lines: List[str], now: datetime) -> Tuple[List[Event], int, int]:
    """The events, oldest first (unknown lines as "other"), the lines that do not parse, and those out of range."""
    events: List[Event] = []
    bad = out_of_range = 0
    low, high = now - timedelta(days=PAST_DAYS), now + timedelta(days=FUTURE_DAYS)
    for line in lines:
        m = _LINE.fullmatch(line)
        try:
            at = datetime.strptime(m[1], "%Y-%m-%dT%H:%M:%S.%f").replace(tzinfo=timezone.utc) if m else None
        except ValueError:
            at = None
        if m is None or at is None:
            bad += 1
            continue
        if not low <= at <= high:
            out_of_range += 1
            continue
        for category, pattern, kind in _COMPILED:
            k = pattern.fullmatch(m[3]) if m[2] == category else None
            if k:
                events.append((at, kind, k.groups()))
                break
        else:
            events.append((at, "other", ()))  # counts toward the span only
    events.sort(key=lambda e: e[0])
    return events, bad, out_of_range


def sessions(events: List[Event]) -> List[list]:
    """Each `connected: session started` as [start, end]: ok, error, latched, skipped, or None without an end line.
    An end line closes the oldest open session, a busy skip the newest; a launch ends the process's open sessions."""
    found: List[list] = []
    open_: List[list] = []
    for t, kind, g in events:
        open_ = [s for s in open_ if (t - s[0]).total_seconds() <= SESSION_MAX_S]
        if kind == "launch":
            open_ = []
        elif kind == "session":
            found.append([t, None])
            open_.append(found[-1])
        elif kind in CLOSERS and open_:
            s = open_.pop() if kind == "skipped_busy" else open_.pop(0)
            s[1] = g[0] if kind == "ended" else "latched" if kind == "latched" else "skipped"
    return found


def loop_sign(events: List[Event]) -> Optional[datetime]:
    """The time the loop sign first fired: more than LOOP_LINES loop lines within LOOP_WINDOW_S."""
    times = [t for t, kind, _ in events if kind in LOOP_KINDS]
    for i in range(LOOP_LINES, len(times)):
        if (times[i] - times[i - LOOP_LINES]).total_seconds() <= LOOP_WINDOW_S:
            return times[i]
    return None


def too_soon(events: List[Event]) -> List[datetime]:
    """Session starts less than 3 hours (less a minute) after a `session ended: ok`, the app neither opened nor
    launched between (a relaunch arms a connect at once)."""
    hits = []
    ok_at: Optional[datetime] = None
    for t, kind, groups in events:
        if kind in OPEN_KINDS or kind == "launch":
            ok_at = None
        elif kind == "ended":
            ok_at = t if groups[0] == "ok" else None
        elif kind == "session" and ok_at is not None:
            if (t - ok_at).total_seconds() < AFTER_OK_S - TOO_SOON_S:
                hits.append(t)
            ok_at = None
    return hits


def find_nights(events: List[Event], zone: Optional[tzinfo]) -> List[Night]:
    """The last MAX_NIGHTS nights the log covers whole."""
    if not events:
        return []
    first, last = events[0][0], events[-1][0]
    nights: List[Night] = []
    day = first.astimezone(zone).date()
    while day <= last.astimezone(zone).date():
        start, end = (datetime.combine(day, t, tzinfo=zone) if zone else datetime.combine(day, t).astimezone()
                      for t in (LOCK_START, LOCK_END))
        if first <= start and end <= last:
            opened = any(k in OPEN_KINDS for t, k, _ in events if start <= t < end)
            nights.append((day, start, end, not opened))
        day += timedelta(days=1)
    return nights[-MAX_NIGHTS:]


def _night_rows(night: Night, events: List[Event], starts: List[list], hits: List[datetime]) -> Tuple[List[str], bool]:
    """The night's row (and its trouble row), and whether it was locked and synced."""
    day, start, end, locked = night
    inside = [e for e in events if start <= e[0] < end]
    kinds = [k for _, k, _ in inside]
    mine = [s for s in starts if start <= s[0] < end]
    ends = {w: sum(1 for s in mine if s[1] == w) for w in ("ok", "error", "latched", "skipped", None)}
    ms = [int(g[1]) for _, k, g in inside if k == "refresh_end"]
    done = sum(1 for _, k, g in inside if k == "refresh_end" and g[0] == "completed")
    gaps = [(b[0] - a[0]).total_seconds() / 3600 for a, b in zip(mine, mine[1:])]
    row = (f"{day:%m-%d} {'locked' if locked else 'opened'}: "
           f"refresh {kinds.count('refresh_started')}/{done}/{len(ms) - done}")
    if ms:
        row += f" ({statistics.median(ms):.0f}/{max(ms)} ms)"
    row += f"; sessions {len(mine)}: " + ", ".join(
        f"{n} {w or 'without an end line'}" for w, n in ends.items() if n or w == "ok")
    if gaps:
        row += f"; gaps {min(gaps):.1f}-{max(gaps):.1f} h"
    row += f"; launches {kinds.count('launch')}"
    soon = sum(1 for h in hits if start <= h < end)
    if soon:
        row += f"; too soon {soon}"
    trouble = {k: kinds.count(k) for k, _ in TROUBLE[:6]}
    for w in ("error", "latched", "skipped"):
        trouble[w] = sum(1 for _, k, g in inside if k == "ended" and g[0] == w)
    rows = [row]
    if any(trouble.values()):
        counts = ", ".join(f"{label} {trouble[k]}" for k, label in TROUBLE if trouble[k])
        rows.append(f"  trouble {day:%m-%d}: {counts}")
    return rows, locked and ends["ok"] > 0


def clock_pairs(events: List[Event], nights: List[Night], hm: Callable[[datetime], str],
                out: List[str]) -> List[Pair]:
    """One row per pair of consecutive readings that spans a locked night; returns the measured pairs."""
    readings = [(t, int(g[0]) - int(g[1]), int(g[1])) for t, k, g in events if k == "clocks"]
    launches = [t for t, k, _ in events if k == "launch"]
    pairs: List[Pair] = []
    for a, b in zip(readings, readings[1:]):
        spanned = [n for n in nights if n[3] and a[0] <= n[1] and n[2] <= b[0]]
        if not spanned:
            continue
        when = f"{hm(a[0])} to {hm(b[0])}"
        if b[2] < a[2]:
            out.append(f"  clocks {when}: the phone restarted (monotonic went back), not measured")
            continue
        drift = (b[1] - a[1]) / 1000
        span_s = (b[0] - a[0]).total_seconds()
        allowed = DRIFT_BASE_S + span_s / DRIFT_RATE
        flag = abs(drift) > allowed
        restart = any(a[0] < t < b[0] for t in launches)
        out.append(f"  clocks {when}: drift {drift:.1f} s over {span_s / 3600:.1f} h (allowed {allowed:.1f} s)"
                   + ("  FLAG" if flag else "") + (" restart?" if flag and restart else ""))
        pairs.append((spanned[0][0], when, drift, span_s / 3600, allowed, flag, restart))
    return pairs


def clock_verdict(pairs: List[Pair]) -> str:
    flagged = [p for p in pairs if p[5]]
    if not pairs:
        return "Clock check: NO DATA (no locked night has a clocks: reading before and after it)"
    if not flagged:
        return f"Clock check: PASS ({len(pairs)} pair{'' if len(pairs) == 1 else 's'} measured)"
    night, when, drift, span_h, allowed, _, restart = flagged[0]
    numbers = f"drift {drift:.1f} s over {span_h:.1f} h, allowed {allowed:.1f} s"
    if len(flagged) == 1:
        return (f"Clock check: UNSURE (one pair over the limit: {when}, {numbers}, "
                + ("likely a phone restart)" if restart else "cause unknown)"))
    if 2 * len(flagged) >= len(pairs):
        return f"Clock check: REVERT (night {night:%Y-%m-%d}: {numbers}; {len(flagged)} of {len(pairs)} pairs over)"
    # A stopped clock shows on most nights; a few flagged pairs among many are restarts, but no PASS either.
    return f"Clock check: UNSURE ({len(flagged)} of {len(pairs)} pairs over the limit, fewer than half)"


def summarize(events: List[Event], bad: int, out_of_range: int, size: int, count: int,
              zone: Optional[tzinfo], zone_name: str) -> List[str]:
    def hm(t: datetime) -> str:
        return f"{t.astimezone(zone):%m-%d %H:%M}"

    out = []
    if events:
        out.append(f"Sync log of phone 1: {count} lines, {size} bytes, {hm(events[0][0])} to {hm(events[-1][0])}.")
    else:
        out.append(f"Sync log of phone 1: {count} lines, {size} bytes, no line in range.")
    rotated = size >= _ROTATED_BYTES
    out.append("Rotated: " + ("yes, older days may be gone; the summary starts at the first line." if rotated
                              else "no."))
    if bad:
        out.append(f"Lines that do not parse: {bad} (not shown).")
    if out_of_range:
        out.append(f"Lines dated over {PAST_DAYS} days back or {FUTURE_DAYS} day ahead: {out_of_range} (not read).")
    out.append(f"Locked hours: {LOCK_START:%H:%M}-{LOCK_END:%H:%M} {zone_name}; a night with a clocks: or dashboard "
               "line counts as opened.")
    out.append("Per night: refresh tasks started/completed/expired (median/max ms); the sessions that started in it, "
               "by their end.")
    hits = too_soon(events)
    starts = sessions(events)
    nights = find_nights(events, zone)
    synced = 0
    for night in nights:
        rows, ok = _night_rows(night, events, starts, hits)
        out += rows
        synced += ok
    pairs = clock_pairs(events, nights, hm, out)
    no_mono = sum(1 for _, k, _ in events if k == "no_mono")
    if no_mono:
        out.append(f"No monotonic clock: {no_mono} clocks: lines.")
    if hits:
        out.append(f"Syncs too often: {len(hits)} in the whole log, first at {hm(hits[0])}.")
    fired = loop_sign(events)
    out.append("Loop sign: " + (f"first at {hm(fired)}." if fired else "none."))
    upload: Dict[str, int] = {}
    for _, k, g in events:
        if k == "no_answer":
            upload[g[0]] = upload.get(g[0], 0) + 1
    if upload:
        out.append("Uploads without an answer: " + ", ".join(f"{n} {w}" for w, n in sorted(upload.items())) + ".")
    out.append(clock_verdict(pairs))
    out.append(f"Background syncs while locked: seen on {synced} of {sum(1 for n in nights if n[3])} nights")
    return out


def newest_log(data_dir: str) -> Optional[bytes]:
    """The newest log's bytes, at most MAX_BYTES; None without one. Opens nothing but that file, read-only."""
    folder = os.path.join(data_dir, "sync_logs")
    try:
        names = os.listdir(folder)
    except FileNotFoundError:
        return None
    best: Optional[Tuple[int, str]] = None
    for name in names:
        if not _LOG_NAME.fullmatch(name):
            continue
        try:
            st = os.lstat(os.path.join(folder, name))
        except FileNotFoundError:
            continue
        if stat.S_ISREG(st.st_mode) and (best is None or st.st_mtime_ns > best[0]):
            best = (st.st_mtime_ns, name)
    if best is None:
        return None
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_CLOEXEC", 0)
    with os.fdopen(os.open(os.path.join(folder, best[1]), flags), "rb") as f:
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
            raise OSError
        return f.read(MAX_BYTES)


def _now() -> datetime:
    return datetime.now(timezone.utc)


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(prog="sync_log_summary", description="Sum up the phone's sync log by night.")
    parser.add_argument("--zone", help="the phone owner's IANA time zone (default: the server's)")
    args = parser.parse_args(argv)
    try:
        from zoneinfo import ZoneInfo

        from backend.src import paths

        zone = ZoneInfo(args.zone) if args.zone else None
        zone_name = args.zone or f"server zone {datetime.now().astimezone().tzname()}"
        paths.READ_ONLY = True  # the data directory is resolved, never created or chmodded
        data = newest_log(str(paths.get_user_data_dir()))
        if data is None:
            print("No sync log is stored. On the phone: Status, then Send sync log. Then run this again.")
            return 1
        lines = data.decode("ascii", errors="replace").split("\n")
        lines = lines[:-1] if lines[-1] == "" else lines
        events, bad, out_of_range = parse(lines, _now())
        print("\n".join(summarize(events, bad, out_of_range, len(data), len(lines), zone, zone_name)))
        return 0
    except BaseException as exc:
        print(type(exc).__name__)
        return 1


if __name__ == "__main__":
    sys.exit(main())
