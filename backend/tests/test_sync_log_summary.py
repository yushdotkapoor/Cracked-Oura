"""
backend/src/devtools/sync_log_summary.py on synthetic logs only. Each line format the summary reads is pinned to the
app's source line that writes it, and to OSLogTests (or the app test that pins it) where one names it, so that a
changed app line breaks this file. Times are built in a fixed example zone and read with the same zone, and the run's
"now" is fixed (the subprocess runs shift the log to the real date), so nothing depends on the machine's zone or date.
"""

import os
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

import pytest

from backend.src import paths
from backend.src.devtools import sync_log_summary as summary

REPO = Path(__file__).resolve().parents[2]
SECRETS = ["2C0F1A2B3C", "evil-mac.local", "QX7HOSTILE", "ab12cd34", "Phone of"]
ZN = "America/Los_Angeles"  # an example zone: the phone's
Z = ZoneInfo(ZN)
NOW = datetime(2026, 12, 28, tzinfo=timezone.utc)
D = 1_765_000_000_000  # wall - monotonic at the first reading, in ms
LAUNCH = "launch: app 1.0 (27), iOS 18.7.2, iPhone15,2"
STARTED = "connected: session started"
OK = "session ended: ok (caught up)"
ENDPOINTS = '"DashboardClient.swift: endpoint": ["today", "night", "metric", "week", "metrics"]'

# (category, sample text, kind, Swift file that writes it, its log.note literal, app test pinning it or None)
PINS = [
    ("background", "refresh task: started", "refresh_started", "ios/App/Sources/AppDelegate.swift",
     'log.note("background", "refresh task: started")', None),
    ("background", "refresh task: completed after 146435 ms", "refresh_end", "ios/App/Sources/AppDelegate.swift",
     'log.note("background", "refresh task: completed after \\(ms) ms")',
     ("ios/App/Tests/OSLogTests.swift", '"refresh task: completed after 146435 ms"')),
    ("background", "refresh task: expired after 146435 ms", "refresh_end", "ios/App/Sources/AppDelegate.swift",
     'log.note("background", "refresh task: expired after \\(ms) ms")',
     ("ios/App/Tests/OSLogTests.swift", '"refresh task: expired after 146435 ms"')),
    ("background", "refresh task not scheduled", "not_scheduled", "ios/App/Sources/AppDelegate.swift",
     'log.note("background", "refresh task not scheduled")', None),
    ("background", "armed a connect in 10800 s", "armed", "ios/App/Sources/BackgroundCoordinator.swift",
     'afterMs == 0 ? "armed a connect" : "armed a connect in \\((afterMs + 999) / 1000) s"',
     ("ios/App/Tests/BackgroundCoordinatorTests.swift", '"armed a connect in 10800 s"')),
    ("background", "armed a connect", "armed", "ios/App/Sources/BackgroundCoordinator.swift",
     'afterMs == 0 ? "armed a connect" :', None),
    ("background", STARTED, "session", "ios/App/Sources/BackgroundCoordinator.swift",
     'log.note("background", "connected: session started")', None),
    ("drain", OK, "ended", "ios/RingCore/Sources/RingCore/DrainEngine.swift",
     'deps.log.note("drain", "session ended: \\(Self.describe(outcome, okEnd))")',
     ("ios/App/Tests/OSLogTests.swift", '"session ended: ok (caught up)"')),
    ("drain", "session ended: error (connect failed)", "ended", "ios/RingCore/Sources/RingCore/DrainEngine.swift",
     'case .connectFailed: outcome = .error(reason: "connect failed")', None),
    ("drain", "session ended: latched (the ring refused a command, code 01)", "ended",
     "ios/RingCore/Sources/RingCore/DrainEngine.swift", 'case .latched(let reason): return "latched (\\(reason))"',
     ("ios/App/Tests/OSLogTests.swift", '"session ended: latched (the ring refused a command, code 01)"')),
    ("drain", "session ended: skipped (gateHeld)", "ended", "ios/RingCore/Sources/RingCore/DrainEngine.swift",
     'case .skipped(let reason): return "skipped (\\(reason))"', None),
    ("drain", "session cancelled: ok (caught up), not saved", "session_cancelled",
     "ios/RingCore/Sources/RingCore/DrainEngine.swift",
     'deps.log.note("drain", "session cancelled: \\(Self.describe(outcome)), not saved")', None),
    ("background", "connect failed", "failed", "ios/App/Sources/BackgroundCoordinator.swift",
     'log.note("background", "connect failed")', None),
    ("background", "connect failed before the next attempt", "failed_early",
     "ios/App/Sources/BackgroundCoordinator.swift", 'log.note("background", "connect failed before the next attempt")',
     None),
    ("background", "connected before the next attempt: link cancelled", "cancelled_early",
     "ios/App/Sources/BackgroundCoordinator.swift",
     'log.note("background", "connected before the next attempt: link cancelled")', None),
    ("background", "connect not armed: Bluetooth is off", "bt_off", "ios/App/Sources/BackgroundCoordinator.swift",
     'log.note("background", "connect not armed: Bluetooth is off")', None),
    ("drain", "latched: no ring key", "latched", "ios/RingCore/Sources/RingCore/DrainEngine.swift",
     'deps.log.note("drain", "latched: no ring key")', None),
    ("drain", "skipped: a session is already running", "skipped_busy",
     "ios/RingCore/Sources/RingCore/DrainEngine.swift",
     'deps.log.note("drain", "skipped: a session is already running")', None),
    ("drain", "skipped: a session of this ring is running", "skipped_busy",
     "ios/RingCore/Sources/RingCore/DrainEngine.swift",
     'deps.log.note("drain", "skipped: a session of this ring is running")', None),
    ("drain", "skipped: the wizard holds the gate", "skipped", "ios/RingCore/Sources/RingCore/DrainEngine.swift",
     'deps.log.note("drain", "skipped: the wizard holds the gate")', None),
    ("background", "skipped: no drain engine for this ring", "skipped", "ios/App/Sources/BackgroundCoordinator.swift",
     'log.note("background", "skipped: no drain engine for this ring")',
     ("ios/App/Tests/OSLogTests.swift", '"skipped: no drain engine for this ring"')),
    ("background", LAUNCH, "launch", "ios/App/Sources/AppDelegate.swift",
     'log.note("background", "launch: app \\(version), \\(os), \\(model)")',
     ("ios/App/Tests/SyncLogSenderTests.swift", 'launch: app \\\\(version), \\\\(os), \\\\(model)')),
    ("background", "clocks: wall 1800000000000 ms, monotonic 259200000 ms, no boot id", "clocks",
     "ios/App/Sources/UI/StatusModel.swift",
     'log.note("background", "clocks: wall \\(clock.nowMs()) ms, monotonic \\(mono.ms) ms, no boot id")',
     ("ios/App/Tests/UIAdoptTests.swift",
      '"[background] clocks: wall 1800000000000 ms, monotonic 259200000 ms, no boot id"')),
    ("background", "clocks: wall 1800000000000 ms, no monotonic clock", "no_mono",
     "ios/App/Sources/UI/StatusModel.swift",
     'log.note("background", "clocks: wall \\(clock.nowMs()) ms, no monotonic clock")',
     ("ios/App/Tests/UIAdoptTests.swift", '"[background] clocks: wall 1800000000000 ms, no monotonic clock"')),
    ("dashboard", "today: status 200, 24047 bytes", "dashboard", "ios/App/Sources/UI/DashboardClient.swift",
     'log.note("dashboard", "\\(endpoint): status \\(response.status), \\(response.body.count) bytes")',
     ("ios/App/Tests/DashboardClientTests.swift", '"[dashboard] today: status 404, 19 bytes"')),
    ("dashboard", "today: no answer (timeout)", "dashboard", "ios/App/Sources/UI/DashboardClient.swift",
     'log.note("dashboard", "\\(endpoint): no answer (\\(failure))")',
     ("ios/App/Tests/DashboardClientTests.swift", '"[dashboard] today: no answer (timeout)"')),
    ("dashboard", "today: the answer is larger than 524288 bytes", "dashboard",
     "ios/App/Sources/UI/DashboardClient.swift",
     'log.note("dashboard", "\\(endpoint): the answer is larger than \\(Self.maxBytes) bytes")', None),
    *[("dashboard", f"{endpoint}: status 200, 512 bytes", "dashboard", "ios/App/Sources/UI/DashboardClient.swift",
       f'case .{endpoint}: return "{endpoint}"', ("ios/App/Tests/OSLogTests.swift", ENDPOINTS))
      for endpoint in ("night", "metric", "week", "metrics")],
    ("dashboard", "access: a token came", "dashboard", "ios/App/Sources/UI/DashboardClient.swift",
     'log.note("dashboard", "access: a token came")',
     ("ios/App/Tests/DashboardAccessTests.swift", '"[dashboard] access: a token came"')),
    ("dashboard", "access: refused, status 409", "dashboard", "ios/App/Sources/UI/DashboardClient.swift",
     'log.note("dashboard", "access: refused, status \\(error.status.map(String.init) ?? "-")")',
     ("ios/App/Tests/DashboardAccessTests.swift", '"[dashboard] access: refused, status 409"')),
    ("dashboard", "access: no answer (timeout)", "dashboard", "ios/App/Sources/UI/DashboardClient.swift",
     'log.note("dashboard", "access: no answer (\\(failure))")',
     ("ios/App/Tests/DashboardAccessTests.swift", '"[dashboard] access: no answer (timeout)"')),
    # Written by AppScreens.launch() at every process launch, background relaunches included: not an open.
    ("dashboard", "access: an old token could not be looked for or deleted", "other",
     "ios/App/Sources/UI/AppScreens.swift",
     'parts.log.note("dashboard", "access: an old token could not be looked for or deleted")', None),
    ("upload", "no answer (tls) in 35 ms: retry after 30 s; certificate failures in a row 1", "no_answer",
     "ios/App/Sources/Uploader.swift", 'log.note("upload", "no answer (\\(failure)) in \\(elapsedMs) ms: ', None),
    ("upload", "sync log: no answer (closedWithoutResponse, error -1005, stream 54)", "no_answer",
     "ios/App/Sources/UI/SyncLogSender.swift", 'log.note("upload", "sync log: no answer (\\(failure))")',
     ("ios/App/Tests/SyncLogSenderTests.swift", '"[upload] sync log: no answer (tls)"')),
]
CATEGORY = {pin[1]: pin[0] for pin in PINS}


@pytest.fixture(autouse=True)
def _restore_read_only(monkeypatch):
    """main() sets paths.READ_ONLY for the owner's run; put it back for the other tests of this worker."""
    monkeypatch.setattr(paths, "READ_ONLY", paths.READ_ONLY)
    monkeypatch.setattr(summary, "_now", lambda: NOW)


@pytest.mark.parametrize("pin", PINS, ids=[p[1][:40] for p in PINS])
def test_each_format_is_pinned_to_the_app(pin):
    category, text, kind, source, literal, app_test = pin
    assert literal in (REPO / source).read_text(), f"{source} no longer writes {text!r}"
    if app_test:
        assert app_test[1] in (REPO / app_test[0]).read_text(), f"{app_test[0]} no longer pins {text!r}"
    events, bad, out = summary.parse([f"2026-12-20T01:00:00.000Z {category} {text}"], NOW)
    assert (bad, out, [e[1] for e in events]) == (0, 0, [kind])


def test_other_categories_and_near_misses_are_not_events():
    events, bad, _ = summary.parse(["2026-12-20T01:00:00.000Z pairing r3 connect failed",
                                    "2026-12-20T01:00:00.000Z drain connected: session started",
                                    "2026-12-20T01:00:00.000Z background connect failed: back-off not persisted",
                                    "2026-12-20T01:00:00.000Z background today: status 200, 1 bytes"], NOW)
    assert bad == 0 and [e[1] for e in events] == ["other"] * 4


def at(day: int, hh: int, mm: int = 0, ss: int = 0, zone=Z) -> datetime:
    return datetime(2026, 12, day, hh, mm, ss, tzinfo=zone)


def line(t: datetime, text: str) -> str:
    category = CATEGORY.get(text) or next(p[0] for p in PINS if text.split(" ")[0] == p[1].split(" ")[0])
    return f"{t.astimezone(timezone.utc):%Y-%m-%dT%H:%M:%S.%f}"[:-3] + f"Z {category} {text}"


def clocks(t: datetime, diff_ms: int, mono: int = 0) -> str:
    mono = mono or 259_200_000 + int((t - at(10, 0)).total_seconds() * 1000)
    return line(t, f"clocks: wall {mono + diff_ms} ms, monotonic {mono} ms, no boot id")


def session(t: datetime, end: str = OK, after_s: int = 120) -> list:
    return [line(t, STARTED), line(t + timedelta(seconds=after_s), end)]


def two_nights(drift1: int = 2_000, drift2: int = 0) -> list:
    """Night 20: locked, a refresh task and 2 sessions 3.1 h apart. Night 21: locked, no background sync."""
    return sorted([
        clocks(at(19, 22), D),
        line(at(20, 1), "refresh task: started"),
        line(at(20, 1, 0, 30), "refresh task: completed after 30000 ms"),
        *session(at(20, 1, 10)),
        line(at(20, 1, 12, 1), "armed a connect in 10800 s"),
        *session(at(20, 4, 16)),
        clocks(at(20, 8), D + drift1),
        line(at(21, 2), "refresh task: started"),
        line(at(21, 2, 0, 30), "refresh task: expired after 29000 ms"),
        clocks(at(21, 8), D + drift1 + drift2),
    ])


def run(lines: list, size: int = 0, zone=Z, zone_name: str = ZN) -> list:
    events, bad, out_of_range = summary.parse(lines, NOW)
    return summary.summarize(events, bad, out_of_range, size or sum(len(x) + 1 for x in lines), len(lines), zone,
                             zone_name)


def row(out: list, day: str) -> str:
    return next(x for x in out if x.startswith(day))


def test_a_normal_night_and_a_night_without_background_sync():
    out = run(two_nights())
    assert row(out, "12-20") == ("12-20 locked: refresh 1/1/0 (30000/30000 ms); sessions 2: 2 ok; gaps 3.1-3.1 h; "
                                 "launches 0")
    assert row(out, "12-21") == "12-21 locked: refresh 1/0/1 (29000/29000 ms); sessions 0: 0 ok; launches 0"
    assert not any(x.startswith("12-19") for x in out)  # the log starts at 22:00 on the 19th
    assert "  clocks 12-19 22:00 to 12-20 08:00: drift 2.0 s over 10.0 h (allowed 12.2 s)" in out
    assert out[-2:] == ["Clock check: PASS (2 pairs measured)", "Background syncs while locked: seen on 1 of 2 nights"]
    assert "Loop sign: none." in out and "Rotated: no." in out
    assert f"Locked hours: 00:00-07:00 {ZN}; a night with a clocks: or dashboard line counts as opened." in out
    assert len(out) <= 40 and all(len(x) <= 110 for x in out if x[:2] in ("12", "  "))


@pytest.mark.parametrize("drifts, verdict", [
    ((15_000, 30_000), "Clock check: REVERT (night 2026-12-20: drift 15.0 s over 10.0 h, allowed 12.2 s; "
                       "2 of 2 pairs over)"),
    ((-15_000, -30_000), "Clock check: REVERT (night 2026-12-20: drift -15.0 s over 10.0 h, allowed 12.2 s; "
                         "2 of 2 pairs over)"),
    ((15_000, 0), "Clock check: UNSURE (one pair over the limit: 12-19 22:00 to 12-20 08:00, drift 15.0 s over "
                  "10.0 h, allowed 12.2 s, cause unknown)"),  # no launch between the two readings
    ((2_000, 2_000), "Clock check: PASS (2 pairs measured)"),
])
def test_the_clock_verdict(drifts, verdict):
    out = run(two_nights(*drifts))
    assert out[-2] == verdict
    assert sum(x.endswith("  FLAG") for x in out) == {"REVERT": 2, "UNSURE": 1, "PASS": 0}[verdict.split()[2]]


def readings(span_h: float, drift_ms: int) -> list:
    """Readings A, B = A + span, C = A + 4 days, D = C + span: A-B and C-D drift by drift_ms, B-C not."""
    a = at(19, 18)
    b = a + timedelta(hours=span_h)
    c = a + timedelta(days=4)
    d = c + timedelta(hours=span_h)
    return [clocks(a, D), clocks(b, D + drift_ms), clocks(c, D + drift_ms), clocks(d, D + 2 * drift_ms)]


# The limit is 5 s + span/5000: 13 h allows 5 + 46800/5000 = 14.36 s, 72 h allows 56.84 s.
@pytest.mark.parametrize("span_h, drift_ms, reverts", [
    (13, 15_000, True),
    (13, 14_460, True),    # the limit + 0.1 s
    (13, -14_460, True),
    (13, 14_360, False),   # the limit itself passes
    (13, 14_260, False),   # the limit - 0.1 s
    (13, -14_260, False),
    (72, 40_000, False),   # three days between app opens: quartz drift, not a stopped clock
    (72, 56_940, True),
    (13, 3_600_000, True),  # the monotonic clock stopped for an hour
])
def test_the_drift_limit_grows_with_the_span(span_h, drift_ms, reverts):
    out = run(readings(span_h, drift_ms))
    allowed = 5 + span_h * 3600 / 5000
    if reverts:
        assert out[-2] == (f"Clock check: REVERT (night 2026-12-20: drift {drift_ms / 1000:.1f} s over {span_h:.1f} h, "
                           f"allowed {allowed:.1f} s; 2 of 3 pairs over)")
    else:
        assert out[-2] == "Clock check: PASS (3 pairs measured)"
    first = next(x for x in out if x.startswith("  clocks"))
    assert first.endswith(f"drift {drift_ms / 1000:.1f} s over {span_h:.1f} h (allowed {allowed:.1f} s)"
                          + ("  FLAG" if reverts else ""))


def test_a_reboot_gives_unsure_not_revert():
    """The reviewer's reboot probe: the difference jumps once, with a launch between the two readings."""
    # Up 1 h at 22:00; rebooted at 03:00, so up 5 h at 08:00: monotonic grew, by 4 h over 10 h of wall time.
    lines = [x for x in two_nights() if "clocks:" not in x]
    lines += [clocks(at(19, 22), D, mono=3_600_000), line(at(20, 3), LAUNCH),
              clocks(at(20, 8), D + 21_600_000, mono=18_000_000),
              clocks(at(21, 8), D + 21_600_000, mono=18_000_000 + 86_400_000)]
    out = run(sorted(lines))
    assert "  clocks 12-19 22:00 to 12-20 08:00: drift 21600.0 s over 10.0 h (allowed 12.2 s)  FLAG restart?" in out
    assert out[-2].startswith("Clock check: UNSURE (one pair over the limit: 12-19 22:00 to 12-20 08:00,")
    assert out[-2].endswith("likely a phone restart)")
    # A launch is no open: the night stays locked and its launch is counted.
    assert row(out, "12-20").startswith("12-20 locked:") and row(out, "12-20").endswith("launches 1")


def test_a_monotonic_clock_that_went_back_is_not_measured():
    lines = [x for x in two_nights() if x != clocks(at(20, 8), D + 2_000)] + [clocks(at(20, 8), D, mono=5)]
    out = run(sorted(lines))
    assert "  clocks 12-19 22:00 to 12-20 08:00: the phone restarted (monotonic went back), not measured" in out
    assert out[-2] == "Clock check: PASS (1 pair measured)"
    assert run([x for x in two_nights() if "clocks:" not in x] + [line(at(22, 8), "refresh task: started")])[-2] == (
        "Clock check: NO DATA (no locked night has a clocks: reading before and after it)")


def test_a_clock_stopped_every_night_reverts_and_few_flags_among_many_are_unsure():
    every = [clocks(at(19 + i, 8), D + i * 7_200_000) for i in range(4)]  # 2 h a night: stopped while asleep
    assert run(every)[-2].startswith("Clock check: REVERT (night 2026-12-20: drift 7200.0 s over 24.0 h")
    assert run(every)[-2].endswith("; 3 of 3 pairs over)")
    some = [clocks(at(19 + i, 8), D + 60_000 * sum(1 for j in (2, 4) if i >= j)) for i in range(7)]
    assert run(some)[-2] == "Clock check: UNSURE (2 of 6 pairs over the limit, fewer than half)"
    half = [clocks(at(19 + i, 8), D + min(i, 2) * 60_000) for i in range(5)]
    assert run(half)[-2].endswith("; 2 of 4 pairs over)")


@pytest.mark.parametrize("extra, locked", [
    (clocks(at(20, 6, 59), D), False),
    (clocks(at(20, 0, 0), D), False),
    (line(at(20, 3), "clocks: wall 1800000000000 ms, no monotonic clock"), False),
    (line(at(20, 3), "today: status 200, 24047 bytes"), False),
    (line(at(20, 3), "night: status 200, 512 bytes"), False),  # the Sleep tab
    (line(at(20, 3), "metric: no answer (timeout)"), False),   # a metric screen
    (line(at(20, 3), "access: a token came"), False),
    (line(at(20, 3), LAUNCH), True),  # iOS relaunches the app in the background
    (line(at(20, 3), "access: an old token could not be looked for or deleted"), True),
    (clocks(at(20, 7, 0), D), True),  # 07:00 is after the night
    (clocks(at(19, 23, 59), D), True),
])
def test_the_locked_hours_rule(extra, locked):
    out = run(sorted(two_nights() + [extra]))
    assert row(out, "12-20").startswith(f"12-20 {'locked' if locked else 'opened'}:")
    assert out[-1] == f"Background syncs while locked: seen on {1 if locked else 0} of {2 if locked else 1} nights"


def test_sessions_belong_to_the_night_they_started_in():
    base = [x for x in two_nights() if "session" not in x]
    # Straddles: 06:58 -> 07:03 counts for the 20th; 23:58 on the 19th -> 00:03 counts for no night.
    out = run(sorted(base + session(at(20, 6, 58), after_s=300) + session(at(19, 23, 58), after_s=300)))
    assert "sessions 1: 1 ok" in row(out, "12-20") and out[-1].endswith("seen on 1 of 2 nights")
    # errors_only: sessions that start but never end ok make no synced night.
    out = run(sorted(base + session(at(20, 1), "session ended: error (connect failed)")
                     + session(at(20, 2), "latched: no ring key")
                     + session(at(20, 3), "skipped: no drain engine for this ring")))
    assert "sessions 3: 0 ok, 1 error, 1 latched, 1 skipped" in row(out, "12-20")
    assert out[-1] == "Background syncs while locked: seen on 0 of 2 nights"
    # No end line: one ended by a launch, one whose end comes more than an hour later.
    out = run(sorted(base + [line(at(20, 1), STARTED), line(at(20, 1, 30), LAUNCH), line(at(20, 1, 31), OK),
                             line(at(20, 3), STARTED), line(at(20, 4, 1), OK)]))
    assert "sessions 2: 0 ok, 2 without an end line" in row(out, "12-20")
    # A session that starts at 07:05 belongs to no night, whenever it ends.
    out = run(sorted(base + session(at(21, 7, 5))))
    assert "sessions 0: 0 ok" in row(out, "12-21") and out[-1].endswith("seen on 0 of 2 nights")
    # A busy skip closes the session that started last; the drain's end, the oldest open one. The first session
    # starts in the night, the second just after it.
    skip = "skipped: a session of this ring is running"
    for closers in ([(at(20, 7, 0, 1), skip), (at(20, 7, 1), OK)], [(at(20, 7, 0, 30), OK), (at(20, 7, 0, 31), skip)]):
        out = run(sorted(base + [line(at(20, 6, 59), STARTED), line(at(20, 7), STARTED)]
                         + [line(t, text) for t, text in closers]))
        assert "sessions 1: 1 ok" in row(out, "12-20")


def test_only_pairs_around_a_locked_night_are_measured():
    # The night of the 21st opened (a dashboard load at 03:00): the pair around it is not measured.
    out = run(sorted(two_nights() + [line(at(21, 3), "today: status 200, 24047 bytes")]))
    assert out[-2] == "Clock check: PASS (1 pair measured)"
    # A pair that starts as a night ends (07:00) spans no night.
    out = run([clocks(at(19, 22), D), clocks(at(20, 7), D), clocks(at(20, 12), D)])
    assert out[-2] == "Clock check: PASS (1 pair measured)"


def test_trouble_counts():
    trouble = ["connect failed", "connect failed", "connect failed before the next attempt",
               "connected before the next attempt: link cancelled", "session cancelled: ok (caught up), not saved",
               "connect not armed: Bluetooth is off", "refresh task not scheduled",
               "session ended: error (connect failed)", "session ended: latched (the ring refused a command, code 01)",
               "session ended: skipped (gateHeld)"]
    out = run(sorted(two_nights() + [line(at(20, 5, i), text) for i, text in enumerate(trouble)]))
    assert row(out, "  trouble 12-20: ") == (
        "  trouble 12-20: connect failed 2, failed early 1, connected early 1, session cancelled 1, Bluetooth off 1, "
        "refresh not scheduled 1, ended error 1, ended latched 1, ended skipped 1")
    assert not any(x.startswith("  trouble 12-21") for x in out)


def test_syncs_too_often():
    out = run(sorted(two_nights() + [line(at(20, 2), STARTED)]))
    assert "too soon 1" in row(out, "12-20")
    assert "Syncs too often: 1 in the whole log, first at 12-20 02:00." in out

    def hits(extra):
        return summary.too_soon(summary.parse(sorted(two_nights() + extra), NOW)[0])

    assert not hits([line(at(20, 4, 11), STARTED)]) and hits([line(at(20, 4, 10, 59), STARTED)])
    # The app opened or launched between clears it (a relaunch arms at once); an error after the ok clears it too.
    no_mono = "clocks: wall 1800000000000 ms, no monotonic clock"
    assert not hits([line(at(20, 1, 30), no_mono), line(at(20, 2), STARTED)])
    assert not hits([line(at(20, 1, 30), "today: status 200, 24047 bytes"), line(at(20, 2), STARTED)])
    assert not hits([line(at(20, 1, 30), LAUNCH), line(at(20, 2), STARTED)])
    # The reviewer's relaunch probe: an ok at 00:40, a launch at 03:10, a session at 03:11.
    base = [x for x in two_nights() if "session" not in x]
    out = run(sorted(base + session(at(20, 0, 38)) + [line(at(20, 3, 10), LAUNCH)] + session(at(20, 3, 11))))
    assert "too soon" not in row(out, "12-20") and "Syncs too often" not in "\n".join(out)
    assert not hits([line(at(20, 1, 30), "session ended: error (connect failed)"), line(at(20, 2), STARTED)])


def _failures(n: int, every_s: float, text: str = "connect failed") -> list:
    return [line(at(20, 3) + timedelta(seconds=i * every_s), text) for i in range(n)]


@pytest.mark.parametrize("lines, fires", [
    (_failures(11, 30), True),     # 11 lines in 300 s
    (_failures(10, 1), False),     # 10 lines are not more than 10
    (_failures(11, 30.1), False),  # 11 lines over 301 s
    (_failures(40, 60), False),    # many, but slow
    (_failures(6, 50) + _failures(5, 60, "connected before the next attempt: link cancelled"), True),
])
def test_the_loop_sign(lines, fires):
    out = run(sorted(two_nights() + lines))
    assert ("Loop sign: first at 12-20 03:0" in "\n".join(out)) == fires
    assert ("Loop sign: none." in out) == (not fires)
    if lines == _failures(11, 30):
        assert "Loop sign: first at 12-20 03:05." in out


def test_a_rotated_log():
    lines = sorted([line(at(19, 23), "armed a connect")] * 20_000 + two_nights())
    size = sum(len(x) + 1 for x in lines)
    out = run(lines, size)
    assert size < 1_048_576 and out[1] == "Rotated: yes, older days may be gone; the summary starts at the first line."
    assert out[0] == f"Sync log of phone 1: {len(lines)} lines, {size} bytes, 12-19 22:00 to 12-21 08:00."


def test_the_zone():
    """The reviewer's pacific-on-eastern probe: the phone's nights read in another zone are three hours off."""
    eastern = run(two_nights(), zone=ZoneInfo("America/New_York"), zone_name="America/New_York")
    # Read as Eastern the log starts at 01:00 on the 20th, and the night of the 21st holds no session.
    assert not any(x.startswith("12-20") for x in eastern)
    assert eastern[-1] == "Background syncs while locked: seen on 0 of 1 nights"
    assert "Locked hours: 00:00-07:00 America/New_York;" in eastern[2]
    assert "sessions 2: 2 ok" in row(run(two_nights()), "12-20")


def test_out_of_range_lines_and_the_last_14_nights():
    stray = ["2026-10-28T00:00:00.000Z background connected: session started",   # 61 days back
             "2026-10-30T00:00:00.000Z background refresh task: started",        # 59 days back: kept
             "2026-12-29T01:00:00.000Z background connected: session started",   # 1 day and an hour ahead
             "2200-01-01T00:00:00.000Z background connected: session started",
             "9999-12-31T23:59:59.999Z background connected: session started",
             "0000-01-01T00:00:00.000Z background connected: session started"]    # no such date: does not parse
    out = run(two_nights() + stray)
    assert "Lines dated over 60 days back or 1 day ahead: 4 (not read)." in out
    assert "Lines that do not parse: 1 (not shown)." in out
    assert out[0].endswith("10-29 17:00 to 12-21 08:00.")
    assert out[-2] == "Clock check: PASS (2 pairs measured)"
    many = [clocks(at(1, 8) + timedelta(days=i), D) for i in range(25)]
    nights = [x for x in run(many) if x[:3] == "12-"]
    assert len(nights) == 14 and nights[0].startswith("12-12") and nights[-1].startswith("12-25")


def realistic_week() -> list:
    """Seven nights, the 19th to the 25th: the app opened each evening, iOS relaunching it at night, a session every
    3 hours, a failed connect and its retry on the 21st, the app opened at 03:00 on the 23rd, drift 0.2 s a day."""
    lines = []
    for i, day in enumerate(range(18, 26)):
        lines += [clocks(at(day, 21, 30), D + i * 200), line(at(day, 21, 30, 2), "today: status 200, 24047 bytes"),
                  line(at(day, 22), "refresh task: asked for in 900 s or later")]
        night = day + 1
        if night > 25:
            break
        lines += [line(at(night, 0, 40), LAUNCH), line(at(night, 0, 41), "refresh task: started"),
                  line(at(night, 0, 41, 40), f"refresh task: completed after {30000 + i * 1000} ms")]
        if night == 21:
            lines += session(at(night, 1, 5), "session ended: error (connect failed)", after_s=30)
            lines += [line(at(night, 1, 6), "connect failed"), *session(at(night, 1, 7 + i))]
        else:
            lines += session(at(night, 1, 5 + i), after_s=90 + i)
        lines += [line(at(night, 1, 9 + i), "armed a connect in 10800 s"), *session(at(night, 4, 9 + i), after_s=95)]
        if night == 23:
            lines += [clocks(at(night, 3), D + i * 200 + 100),
                      line(at(night, 3, 0, 2), "today: status 200, 24047 bytes")]
    return sorted(lines)


def test_a_realistic_week():
    out = run(realistic_week())
    assert out[-2:] == ["Clock check: PASS (6 pairs measured)", "Background syncs while locked: seen on 6 of 6 nights"]
    assert row(out, "12-23").startswith("12-23 opened:")
    assert row(out, "12-21").endswith("launches 1")
    assert row(out, "  trouble 12-21") == "  trouble 12-21: connect failed 1, ended error 1"
    assert "Syncs too often" not in "\n".join(out)
    assert len(out) <= 40 and all(len(x) <= 110 for x in out if x[:2] in ("12", "  "))


def _store(tmp_path, monkeypatch, lines, name="ab12cd34") -> Path:
    monkeypatch.setenv("CRACKED_OURA_DATA_DIR", str(tmp_path))
    (tmp_path / "sync_logs").mkdir(mode=0o700, exist_ok=True)
    path = tmp_path / "sync_logs" / f"{name}.log"
    path.write_text("".join(x + "\n" for x in lines))
    path.chmod(0o600)
    return path


def test_hostile_and_unparseable_lines_never_show(tmp_path, monkeypatch, capsys):
    t = f"{at(20, 2).astimezone(timezone.utc):%Y-%m-%dT%H:%M:%S}.000Z"
    lines = sorted(two_nights() + [
        line(at(20, 2), "no answer (tls) in 35 ms: done; serial 2C0F1A2B3C host evil-mac.local QX7HOSTILE"),
        f"{t} background connected: session started 2C0F1A2B3C evil-mac.local",
        f"{t} drain latched: QX7HOSTILE 2C0F1A2B3C evil-mac.local",
        f"{t} drain skipped: QX7HOSTILE evil-mac.local",
        f"{t} dashboard today: QX7HOSTILE 2C0F1A2B3C",
    ]) + ["SN 2C0F1A2B3C on evil-mac.local QX7HOSTILE", "\ufffd\ufffd QX7HOSTILE",
          "9999-12-31T23:59:59.999Z drain latched: QX7HOSTILE evil-mac.local"]
    _store(tmp_path, monkeypatch, lines)
    (tmp_path / "ring_devices.json").write_text('[{"id": "ab12cd34", "name": "Phone of QX7HOSTILE"}]')
    assert summary.main(["--zone", ZN]) == 0
    captured = capsys.readouterr()
    assert "Lines that do not parse: 2 (not shown)." in captured.out and captured.err == ""
    assert "Lines dated over 60 days back or 1 day ahead: 1 (not read)." in captured.out
    assert "Uploads without an answer: 1 tls." in captured.out
    for secret in SECRETS + [str(tmp_path)]:
        assert secret not in captured.out


def test_main_reads_the_newest_log_by_its_time(tmp_path, monkeypatch, capsys):
    newer = _store(tmp_path, monkeypatch, two_nights(15_000, 30_000), name="00000001")
    older = _store(tmp_path, monkeypatch, two_nights(), name="ffffffff")
    os.utime(older, (1, 1))
    os.symlink(older, tmp_path / "sync_logs" / "0000000f.log")  # a link is never read
    os.utime(tmp_path / "sync_logs" / "0000000f.log", (2**31, 2**31), follow_symlinks=False)
    assert newer.stat().st_mtime > older.stat().st_mtime
    assert summary.main(["--zone", ZN]) == 0
    out = capsys.readouterr().out.splitlines()
    assert out[-2].startswith("Clock check: REVERT (night 2026-12-20: drift 15.0 s over 10.0 h")


def test_an_error_prints_only_its_class(monkeypatch, capsys):
    def boom(_data_dir):
        raise OSError("evil-mac.local QX7HOSTILE")

    monkeypatch.setattr(summary, "newest_log", boom)
    assert summary.main(["--zone", ZN]) == 1
    assert capsys.readouterr().out == "OSError\n"
    assert summary.main(["--zone", "Not/AZone"]) == 1
    assert capsys.readouterr().out == "ZoneInfoNotFoundError\n"


def _command(data: Path, *args: str, tz: str) -> subprocess.CompletedProcess:
    env = {**os.environ, "CRACKED_OURA_DATA_DIR": str(data), "TZ": tz}
    return subprocess.run([sys.executable, "-m", "backend.src.devtools.sync_log_summary", *args], cwd=REPO, env=env,
                          capture_output=True, text=True, timeout=60)


def _to_today(lines: list) -> list:
    """two_nights() moved by whole days to end on the day before the real date, the subprocess's "now"."""
    shift = datetime.now(timezone.utc).date() - datetime(2026, 12, 22).date()
    moved = (datetime.strptime(x[:23], "%Y-%m-%dT%H:%M:%S.%f") + shift for x in lines)
    return [f"{t:%Y-%m-%dT%H:%M:%S.%f}"[:-3] + x[23:] for t, x in zip(moved, lines)]


def test_no_log_stored(tmp_path):
    """The command as the owner runs it, on an empty data directory: one line, exit 1, nothing created."""
    data = tmp_path / "data"
    data.mkdir()
    done = _command(data, tz="UTC")
    assert (done.returncode, done.stdout, done.stderr) == (
        1, "No sync log is stored. On the phone: Status, then Send sync log. Then run this again.\n", "")
    assert list(data.iterdir()) == []


def test_the_command_changes_no_mode_and_writes_nothing_to_stderr(tmp_path):
    """Files of mode 0644 (devices.read_private would narrow them, and log their path) stay as they are."""
    data = tmp_path / "data"
    data.mkdir()
    (data / "sync_logs").mkdir(mode=0o755)
    log = data / "sync_logs" / "ab12cd34.log"
    log.write_text("".join(x + "\n" for x in _to_today(two_nights())))
    devices = data / "ring_devices.json"
    devices.write_text('[{"id": "ab12cd34", "name": "Phone of QX7HOSTILE"}]')
    for path in (log, devices):
        path.chmod(0o644)
    before = {p: (p.stat().st_mode, p.stat().st_mtime_ns) for p in (data, data / "sync_logs", log, devices)}
    done = _command(data, "--zone", ZN, tz="UTC")
    assert done.returncode == 0 and done.stderr == ""
    assert {p: (p.stat().st_mode, p.stat().st_mtime_ns) for p in before} == before
    assert sorted(p.name for p in data.rglob("*")) == ["ab12cd34.log", "ring_devices.json", "sync_logs"]
    assert done.stdout.splitlines()[-2:] == ["Clock check: PASS (2 pairs measured)",
                                             "Background syncs while locked: seen on 1 of 2 nights"]
    for secret in SECRETS + [str(data)]:
        assert secret not in done.stdout
    # Without --zone the server's zone is used: here the phone's, so the same nights.
    default = _command(data, tz=ZN)
    assert default.stdout.splitlines()[3:] == done.stdout.splitlines()[3:]
    assert default.stdout.splitlines()[2].startswith("Locked hours: 00:00-07:00 server zone P")


def test_the_boundaries_are_inclusive():
    # An end line exactly SESSION_MAX_S after the start still closes the session.
    base = [x for x in two_nights() if "session" not in x]
    assert "sessions 1: 1 ok" in row(run(sorted(base + session(at(20, 1), after_s=3600))), "12-20")
    # A line exactly 60 days back, or exactly 1 day ahead, is read.
    edges = ["2026-10-29T00:00:00.000Z background refresh task: started",
             "2026-12-29T00:00:00.000Z background refresh task: started"]
    assert summary.parse(edges, NOW)[1:] == (0, 0) and len(summary.parse(edges, NOW)[0]) == 2
