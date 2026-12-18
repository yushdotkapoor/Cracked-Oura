"""
backend/src/devtools/sync_log_summary.py on synthetic logs only. Each line format the summary reads is pinned to the
app's source line that writes it, and to OSLogTests (or the app test that pins it) where one names it, so that a
changed app line breaks this file. Times are built in the local time zone, as the summary reads them.
"""

import os
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

import pytest

from backend.src import database
from backend.src.devtools import sync_log_summary as summary

REPO = Path(__file__).resolve().parents[2]
SECRETS = ["2C0F1A2B3C", "evil-mac.local", "QX7HOSTILE"]

# (category, sample text, kind, Swift file that writes it, its log.note literal, app test text or None)
PINS = [
    ("background", "refresh task: started", "refresh_started", "ios/App/Sources/AppDelegate.swift",
     'log.note("background", "refresh task: started")', None),
    ("background", "refresh task: completed after 146435 ms", "refresh_end", "ios/App/Sources/AppDelegate.swift",
     'log.note("background", "refresh task: completed after \\(ms) ms")',
     ("ios/App/Tests/OSLogTests.swift", '"refresh task: completed after 146435 ms"')),
    ("background", "refresh task: expired after 146435 ms", "refresh_end", "ios/App/Sources/AppDelegate.swift",
     'log.note("background", "refresh task: expired after \\(ms) ms")',
     ("ios/App/Tests/OSLogTests.swift", '"refresh task: expired after 146435 ms"')),
    ("background", "armed a connect in 10800 s", "armed", "ios/App/Sources/BackgroundCoordinator.swift",
     'afterMs == 0 ? "armed a connect" : "armed a connect in \\((afterMs + 999) / 1000) s"',
     ("ios/App/Tests/BackgroundCoordinatorTests.swift", '"armed a connect in 10800 s"')),
    ("background", "armed a connect", "armed", "ios/App/Sources/BackgroundCoordinator.swift",
     'afterMs == 0 ? "armed a connect" :', None),
    ("background", "connected: session started", "session", "ios/App/Sources/BackgroundCoordinator.swift",
     'log.note("background", "connected: session started")', None),
    ("drain", "session ended: ok (caught up)", "ended", "ios/RingCore/Sources/RingCore/DrainEngine.swift",
     'deps.log.note("drain", "session ended: \\(Self.describe(outcome, okEnd))")',
     ("ios/App/Tests/OSLogTests.swift", '"session ended: ok (caught up)"')),
    ("drain", "session ended: error (connect failed)", "ended", "ios/RingCore/Sources/RingCore/DrainEngine.swift",
     'case .connectFailed: outcome = .error(reason: "connect failed")', None),
    ("drain", "session ended: latched (the ring refused a command, code 01)", "ended",
     "ios/RingCore/Sources/RingCore/DrainEngine.swift", 'case .latched(let reason): return "latched (\\(reason))"',
     ("ios/App/Tests/OSLogTests.swift", '"session ended: latched (the ring refused a command, code 01)"')),
    ("background", "connect failed", "loop", "ios/App/Sources/BackgroundCoordinator.swift",
     'log.note("background", "connect failed")', None),
    ("background", "connect failed before the next attempt", "loop", "ios/App/Sources/BackgroundCoordinator.swift",
     'log.note("background", "connect failed before the next attempt")', None),
    ("background", "connected before the next attempt: link cancelled", "loop",
     "ios/App/Sources/BackgroundCoordinator.swift",
     'log.note("background", "connected before the next attempt: link cancelled")', None),
    ("drain", "latched: no ring key", "latched", "ios/RingCore/Sources/RingCore/DrainEngine.swift",
     'deps.log.note("drain", "latched: no ring key")', None),
    ("drain", "skipped: a session is already running", "skipped", "ios/RingCore/Sources/RingCore/DrainEngine.swift",
     'deps.log.note("drain", "skipped: a session is already running")', None),
    ("background", "skipped: no drain engine for this ring", "skipped", "ios/App/Sources/BackgroundCoordinator.swift",
     'log.note("background", "skipped: no drain engine for this ring")',
     ("ios/App/Tests/OSLogTests.swift", '"skipped: no drain engine for this ring"')),
    ("background", "launch: app 1.0 (27), iOS 18.7.2, iPhone15,2", "launch", "ios/App/Sources/AppDelegate.swift",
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
    ("upload", "no answer (tls) in 35 ms: retry after 30 s; certificate failures in a row 1", "no_answer",
     "ios/App/Sources/Uploader.swift", 'log.note("upload", "no answer (\\(failure)) in \\(elapsedMs) ms: ', None),
    ("upload", "sync log: no answer (closedWithoutResponse, error -1005, stream 54)", "no_answer",
     "ios/App/Sources/UI/SyncLogSender.swift", 'log.note("upload", "sync log: no answer (\\(failure))")',
     ("ios/App/Tests/SyncLogSenderTests.swift", '"[upload] sync log: no answer (tls)"')),
]
TEXT = {pin[1]: pin for pin in PINS}


@pytest.mark.parametrize("pin", PINS, ids=[p[1][:40] for p in PINS])
def test_each_format_is_pinned_to_the_app(pin):
    category, text, kind, source, literal, app_test = pin
    assert literal in (REPO / source).read_text(), f"{source} no longer writes {text!r}"
    if app_test:
        assert app_test[1] in (REPO / app_test[0]).read_text(), f"{app_test[0]} no longer pins {text!r}"
    events, bad = summary.parse([f"2026-12-20T01:00:00.000Z {category} {text}"])
    assert (bad, [e[1] for e in events]) == (0, [kind])


def test_pairing_connect_failed_and_unknown_lines_are_not_events():
    events, bad = summary.parse(["2026-12-20T01:00:00.000Z pairing r3 connect failed",
                                 "2026-12-20T01:00:00.000Z drain connected: session started",
                                 "2026-12-20T01:00:00.000Z background connect failed: back-off not persisted"])
    assert bad == 0 and [e[1] for e in events] == ["other"] * 3


def at(day: int, hh: int, mm: int = 0, ss: int = 0) -> datetime:
    return datetime(2026, 12, day, hh, mm, ss).astimezone()


def line(t: datetime, text: str) -> str:
    category = TEXT[text][0] if text in TEXT else next(p[0] for p in PINS if text.startswith(p[1].split(" ")[0]))
    return f"{t.astimezone(timezone.utc):%Y-%m-%dT%H:%M:%S.%f}"[:-3] + f"Z {category} {text}"


def clocks(t: datetime, diff_ms: int) -> str:
    mono = 259_200_000 + int((t - at(19, 0)).total_seconds() * 1000)
    return line(t, f"clocks: wall {mono + diff_ms} ms, monotonic {mono} ms, no boot id")


def two_nights(drift_ms: int = 2_000) -> list:
    """Night 20: locked, a refresh task and 2 sessions 3.1 h apart. Night 21: locked, no background sync."""
    d = 1_765_000_000_000
    return [
        clocks(at(19, 22), d),
        line(at(20, 1), "refresh task: started"),
        line(at(20, 1, 0, 30), "refresh task: completed after 30000 ms"),
        line(at(20, 1, 10), "connected: session started"),
        line(at(20, 1, 12), "session ended: ok (caught up)"),
        line(at(20, 1, 12, 1), "armed a connect in 10800 s"),
        line(at(20, 4, 16), "connected: session started"),
        line(at(20, 4, 18), "session ended: ok (caught up)"),
        clocks(at(20, 8), d + drift_ms),
        line(at(21, 2), "refresh task: started"),
        line(at(21, 2, 0, 30), "refresh task: expired after 29000 ms"),
        clocks(at(21, 8), d + drift_ms),
    ]


def run(lines: list, size: int = 0) -> list:
    events, bad = summary.parse(lines)
    return summary.summarize(events, bad, size or sum(len(x) + 1 for x in lines), len(lines))


def test_a_normal_night_and_a_night_without_background_sync():
    out = run(two_nights())
    night = next(x for x in out if x.startswith("Night 2026-12-20"))
    assert night == ("Night 2026-12-20 locked: refresh 1 started, 1 completed, 0 expired "
                     "(median 30000 ms, max 30000 ms); sessions 2, ended ok 2, error 0, latched 0, skipped 0, "
                     "gaps 3.1-3.1 h; latched 0, launch 0, "
                     "too soon 0")
    assert any(x.startswith("Night 2026-12-21 locked: refresh 1 started, 0 completed, 1 expired "
                            "(median 29000 ms, max 29000 ms); sessions 0,") for x in out)
    assert not any(x.startswith("Night 2026-12-19") for x in out)  # the log starts at 22:00 on the 19th
    assert out[-2:] == ["Clock check: PASS (2 nights measured)", "Background syncs while locked: seen on 1 of 2 nights"]
    assert "Loop sign: none." in out and "Rotated: no." in out
    assert len(out) <= 40


@pytest.mark.parametrize("drift_ms, verdict", [
    (15_000, "Clock check: REVERT (night 2026-12-20: drift 15.0 s over 10.0 h, allowed 12.2 s)"),
    (-15_000, "Clock check: REVERT (night 2026-12-20: drift -15.0 s over 10.0 h, allowed 12.2 s)"),
    (2_000, "Clock check: PASS (2 nights measured)"),
])
def test_the_clock_drift_verdict(drift_ms, verdict):
    out = run(two_nights(drift_ms))
    assert verdict in out
    assert any(x.endswith("  FLAG") for x in out) == verdict.startswith("Clock check: REVERT")
    assert "  clocks: difference" in next(x for x in out if "drift" in x and "over 10.0 h (allowed 12.2 s)" in x)


def readings(span_h: float, drift_ms: int) -> list:
    """Two clocks: readings span_h apart around the night of the 20th, and a session in it."""
    d = 1_765_000_000_000
    after = datetime.fromtimestamp(at(19, 18).timestamp() + span_h * 3600).astimezone()
    return [clocks(at(19, 18), d), line(at(20, 2), "connected: session started"), clocks(after, d + drift_ms)]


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
                           f"allowed {allowed:.1f} s)")
    else:
        assert out[-2].startswith("Clock check: PASS")
    row = next(x for x in out if x.startswith("  clocks:"))
    assert row.endswith(f"drift {drift_ms / 1000:.1f} s over {span_h:.1f} h (allowed {allowed:.1f} s)"
                        + ("  FLAG" if reverts else ""))


def test_a_restart_or_missing_readings_give_no_pass():
    lines = two_nights()
    lines[8] = line(at(20, 8), "clocks: wall 1765000000000 ms, monotonic 5 ms, no boot id")
    lines[-1] = line(at(21, 8), "clocks: wall 1765000000000 ms, monotonic 9 ms, no boot id")
    out = run(lines)
    assert any("the phone restarted" in x for x in out)
    assert "Clock check: PASS (1 night measured)" in out  # the 21st: 5 ms to 9 ms, same boot
    out = run([x for x in two_nights() if "clocks:" not in x] + [line(at(22, 8), "refresh task: started")])
    assert out[-2] == "Clock check: NO DATA (no night has a clocks: line before and after it)"


@pytest.mark.parametrize("extra, locked", [
    (line(at(20, 3), "launch: app 1.0 (27), iOS 18.7.2, iPhone15,2"), False),
    (clocks(at(20, 6, 59), 1_765_000_000_000), False),
    (clocks(at(20, 0, 0), 1_765_000_000_000), False),
    (clocks(at(20, 7, 0), 1_765_000_000_000), True),  # 07:00 is after the night
    (clocks(at(19, 23, 59), 1_765_000_000_000), True),
])
def test_the_locked_hours_rule(extra, locked):
    out = run(sorted(two_nights() + [extra]))
    night = next(x for x in out if x.startswith("Night 2026-12-20"))
    assert night.startswith(f"Night 2026-12-20 {'locked' if locked else 'opened'}:")
    assert out[-1] == f"Background syncs while locked: seen on {1 if locked else 0} of {2 if locked else 1} nights"


def test_sessions_outside_the_night_are_not_counted():
    late = [line(at(20, 7, 30), "connected: session started"), line(at(20, 23, 59), "connected: session started")]
    out = run(sorted(two_nights() + late))
    assert out[-1] == "Background syncs while locked: seen on 1 of 2 nights"


def test_syncs_too_often():
    lines = sorted(two_nights() + [line(at(20, 2), "connected: session started")])
    out = run(lines)
    assert "too soon 1" in next(x for x in out if x.startswith("Night 2026-12-20"))
    assert any(x.startswith("Syncs too often: 1 in the whole log, first at 12-20 02:00") for x in out)

    # 3 h less a minute after the ok is not too soon; the app opened between clears it.
    def hits(*t):
        return summary.too_soon(summary.parse(sorted(two_nights() + [line(at(*t), "connected: session started")]))[0])

    assert not hits(20, 4, 11) and hits(20, 4, 10, 59)
    opened = sorted(two_nights() + [line(at(20, 1, 30), "launch: app 1.0 (27), iOS 18.7.2, iPhone15,2"),
                                    line(at(20, 2), "connected: session started")])
    assert not summary.too_soon(summary.parse(opened)[0])


def _failures(n: int, every_s: float) -> list:
    base = at(20, 3)
    return [line(datetime.fromtimestamp(base.timestamp() + i * every_s).astimezone(), "connect failed")
            for i in range(n)]


@pytest.mark.parametrize("n, every_s, fires", [
    (11, 30, True),     # 11 lines in 300 s
    (10, 1, False),     # 10 lines are not more than 10
    (11, 30.1, False),  # 11 lines over 301 s
    (40, 60, False),    # many, but slow
])
def test_the_loop_sign(n, every_s, fires):
    out = run(sorted(two_nights() + _failures(n, every_s)))
    assert ("Loop sign: first at 12-20 03:05." in out) == fires
    assert ("Loop sign: none." in out) == (not fires)


def test_a_rotated_log():
    filler = [line(at(19, 23), "armed a connect")] * 20_000
    lines = sorted(filler + two_nights())
    size = sum(len(x) + 1 for x in lines)
    assert size < 1_048_576
    out = run(lines, size)
    assert out[1] == "Rotated: yes, older days may be gone; the summary starts at the first line."
    assert out[0].startswith(f"Sync log of phone 1: {len(lines)} lines, {size} bytes, 12-19 22:00 to 12-21 08:00")


def test_hostile_and_unparseable_lines_never_show(tmp_path, monkeypatch, capsys):
    lines = sorted(two_nights() + [
        line(at(20, 2), "no answer (tls) in 35 ms: done; serial 2C0F1A2B3C host evil-mac.local QX7HOSTILE"),
        f"{at(20, 2):%Y-%m-%dT%H:%M:%S}.000Z background connected: session started 2C0F1A2B3C evil-mac.local",
        f"{at(20, 2):%Y-%m-%dT%H:%M:%S}.000Z drain latched: QX7HOSTILE 2C0F1A2B3C evil-mac.local",
    ]) + ["SN 2C0F1A2B3C on evil-mac.local QX7HOSTILE", "\ufffd\ufffd QX7HOSTILE"]
    _store(tmp_path, monkeypatch, lines)
    assert summary.main() == 0
    text = capsys.readouterr().out
    assert "Lines that do not parse: 2 (not shown)." in text
    assert "Uploads without an answer: 1 tls." in text
    for secret in SECRETS + ["ab12cd34", "Phone of"]:
        assert secret not in text


def _store(tmp_path, monkeypatch, lines) -> None:
    monkeypatch.setattr(database, "BASE_DIR", str(tmp_path))
    (tmp_path / "sync_logs").mkdir(mode=0o700)
    path = tmp_path / "sync_logs" / "ab12cd34.log"
    path.write_text("".join(x + "\n" for x in lines))
    path.chmod(0o600)


def test_main_prints_the_summary(tmp_path, monkeypatch, capsys):
    _store(tmp_path, monkeypatch, two_nights(15_000))
    assert summary.main() == 0
    out = capsys.readouterr().out.splitlines()
    assert out[-2:] == ["Clock check: REVERT (night 2026-12-20: drift 15.0 s over 10.0 h, allowed 12.2 s)",
                        "Background syncs while locked: seen on 1 of 2 nights"]


def test_an_error_prints_only_its_class(tmp_path, monkeypatch, capsys):
    from backend.src.ring import synclog

    _store(tmp_path, monkeypatch, two_nights())

    def boom(_log):
        raise OSError("evil-mac.local QX7HOSTILE")

    monkeypatch.setattr(synclog, "read", boom)
    assert summary.main() == 1
    assert capsys.readouterr().out == "OSError\n"


def test_no_log_stored(tmp_path):
    """The command as the owner runs it, on an empty data directory: one line, exit 1, nothing created."""
    data = tmp_path / "data"
    data.mkdir()
    env = {**os.environ, "CRACKED_OURA_DATA_DIR": str(data)}
    done = subprocess.run([sys.executable, "-m", "backend.src.devtools.sync_log_summary"], cwd=REPO, env=env,
                          capture_output=True, text=True, timeout=60)
    assert (done.returncode, done.stdout, done.stderr) == (
        1, "No sync log is stored. On the phone: Status, then Send sync log. Then run this again.\n", "")
    assert list(data.iterdir()) == []
