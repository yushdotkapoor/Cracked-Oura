"""
The owner-run check of our own calories and workouts (devtools/energy_check.py) on a made-up Oura-plus-ring database:
40 Oura days whose calories follow the formula within a few percent, then 7 ring days through the real ingest. It
passes on that, fails for each fault planted alone, prints only allow-listed aggregates, and writes nothing.
"""
import json
import os
import random
import re
from datetime import date, datetime, timedelta
from pathlib import Path

import pytest
from sqlalchemy import text

from conftest import _clear_ring_state, _empty_data_tables
from test_ring_pipeline import DAY as DAY_MS
from test_ring_pipeline import HOUR, MIN, Ring, anchors_every, bedtime, ms, ordered, wrec

from backend.src import energy, paths
from backend.src.devtools import energy_check as ec
from backend.src.devtools import score_agreement as sa
from backend.src.ring import derive, layouts

SERIAL = "CHECK7Q9"
PROFILE = {"weight_kg": 71.5, "height_cm": 183, "birth_year": 1987, "sex": "male"}
ERA_START = date(2026, 1, 5)
CUT = ms(2026, 3, 1)
RING_DAYS = 7
N = 13                                                   # minutes a 0x50 record holds
P = energy.make_profile(PROFILE, date(2026, 12, 24))


def _plant_oura(conn, factor: float = 1.0) -> None:
    rng = random.Random(3)
    for i in range(40):
        day = ERA_START + timedelta(days=i)
        length = rng.randint(15, 60)
        mets = [round(rng.uniform(1.0, 2.2), 1) for _ in range(1440)]
        mets[1020:1020 + length] = [round(rng.uniform(4, 7), 1) for _ in range(length)]
        noise = rng.uniform(0.96, 1.04) * factor
        start = datetime(day.year, day.month, day.day)
        conn.execute(text("INSERT INTO activity (id, day, met, active_calories, total_calories) "
                          "VALUES (:i, :d, :m, :a, :t)"), {
            "i": f"a{i}", "d": day.isoformat(), "a": round(energy.active_kcal(mets, P) * noise),
            "t": round(energy.total_kcal(mets, P, day) * noise),
            "m": json.dumps({"interval": 60, "timestamp": start.isoformat(), "items": mets})})
        conn.execute(text("INSERT INTO workout (id, day, start_time, end_time, activity) VALUES (:i, :d, :a, :b, 'x')"),
                     {"i": f"w{i}", "d": day.isoformat(), "a": start + timedelta(minutes=1021),
                      "b": start + timedelta(minutes=1020 + length)})


def _met_by_minute(rest: int) -> list:
    """MET x 10 a minute over the ring days: `rest` from 00:00 to 07:00, a random walk by day."""
    rng, out, level = random.Random(5), [], 15.0
    for m in range(RING_DAYS * 1440):
        level = min(max(level + rng.uniform(-6, 6), 10), 60)
        out.append(rest if m % 1440 < 420 else round(level))
    return out


def _plant_ring(rest: int = 10, reverse: bool = False, shift: int = 0, skip: tuple = (0, 0)) -> Ring:
    """The 0x50 records of `_met_by_minute`, last byte = the minute ending at the record, unless the ring is made to
    write them the other way round or `shift` minutes late, or to leave out the minutes of the day from
    skip[0] to skip[1]; and two 0x47 a minute that follow the MET."""
    ring = Ring(CUT, serial=SERIAL)
    origin, rng = CUT - HOUR, random.Random(9)
    met = _met_by_minute(rest)
    for day in range(RING_DAYS):
        at = CUT + day * DAY_MS
        records = anchors_every(origin, at, at + DAY_MS - 10 * MIN)
        for m in range(day * 1440, (day + 1) * 1440):
            for slot in (15_000, 45_000):
                seconds = min(max(round((met[m] - 10) * 0.6 + rng.uniform(-4, 4)), 0), 31)
                records.append(wrec(CUT + m * MIN + slot - origin, layouts.TAG_MOTION, layouts.encode_motion(seconds)))
        for end in range(N, len(met) + 1, N):
            if day * 1440 < end <= (day + 1) * 1440:
                values = [None if skip[0] <= m % 1440 < skip[1] else met[m] for m in range(end - N, end)]
                records.append(wrec(CUT + (end + shift) * MIN - origin, layouts.TAG_ACTIVITY_MET,
                                    layouts.encode_activity_met(values[::-1] if reverse else values)))
        records.append(bedtime(origin, at + 7 * HOUR + MIN, at, at + 7 * HOUR))
        ring.upload(ordered(records), received_ms=at + DAY_MS + (shift + 1) * MIN)
    assert not ring.run().chunks_failed
    return ring


@pytest.fixture
def check(ring_env, monkeypatch, capsys, tmp_path):
    """run(profile=...) on what the test planted: the gates by (section, metric), after the checks every run must
    pass. The data directory the check sees holds only the settings file."""
    from backend.src.database import DB_PATH, engine

    monkeypatch.setattr(paths, "READ_ONLY", paths.READ_ONLY)
    _empty_data_tables()
    own_dir = tmp_path / "data"
    own_dir.mkdir()

    def run(profile=PROFILE):
        (own_dir / "oura_config.json").write_text(json.dumps({energy.PROFILE_KEY: profile}))
        before = (sorted((p.name, p.stat().st_mtime_ns) for p in own_dir.iterdir()), sa.db_signature(Path(DB_PATH)))
        with monkeypatch.context() as m:
            m.setenv("CRACKED_OURA_DATA_DIR", str(own_dir))
            code = ec.main(["--db", DB_PATH])
        out, err = capsys.readouterr()
        assert (code, err) == (0, ""), out
        if os.environ.get("ENERGY_CHECK_PRINT"):
            with capsys.disabled():
                print("\n" + out)
        after = (sorted((p.name, p.stat().st_mtime_ns) for p in own_dir.iterdir()), sa.db_signature(Path(DB_PATH)))
        assert after == before                                                     # nothing written, nothing created
        assert not re.search(r"\d{4}-\d\d|\d\d:\d\d|20[12]\d", out) and SERIAL not in out
        for value in (71.5, 183, 1987):
            assert not re.search(rf"(?<![\d.]){value}(?![\d.])", out)
        lines = [json.loads(line) for line in out.splitlines()]
        run.lines = {(x["section"], x["metric"], x["statistic"]): x["value"] for x in lines}
        return {k[:2]: v for k, v in run.lines.items() if k[2] == "gate"}

    run.engine = engine
    yield run
    _clear_ring_state()
    _empty_data_tables()


@pytest.fixture
def clean_out():
    yield
    sa._OUT.clear()


VERDICTS = [("verdict", c) for c in energy.COMPONENTS]


def test_everything_passes_on_a_ring_that_works_as_assumed(check):
    with check.engine.begin() as conn:
        _plant_oura(conn)
    _plant_ring()
    gates = check()
    assert set(gates.values()) == {"pass"} and [k for k in gates if k[0] == "verdict"] == VERDICTS
    found = check.lines
    assert found[("ring", "rest_asleep", "median_met")] == 1.0
    assert found[("ring", "covered_minutes", "median_minutes")] == 1440
    assert found[("ring", "record_minutes", "median_length")] == N
    assert found[("timing", "last_is_newest", "best_shift")] == 0
    assert found[("workouts", "workouts", "found_pct")] == 100
    # Without a profile the calories cannot be judged; the workouts still can.
    gates = check(profile=None)
    assert [gates[v] for v in VERDICTS] == ["insufficient", "insufficient", "pass"]


@pytest.mark.parametrize("fault, gate, line", [
    ({"rest": 14}, ("ring", "rest"), None),                                          # a wrong scale: 1.4 MET asleep
    ({"reverse": True}, ("timing", "order_and_shift"), ("first_is_newest", 0)),      # the bytes run backwards
    ({"shift": 5}, ("timing", "order_and_shift"), ("last_is_newest", -5)),           # the ring writes 5 min late
    ({"shift": -N}, ("timing", "order_and_shift"), ("last_is_newest", N)),           # dated at the first minute's start
])
def test_a_wrong_scale_order_or_shift_fails_its_gate_and_every_verdict(check, fault, gate, line):
    with check.engine.begin() as conn:
        _plant_oura(conn)
    _plant_ring(**fault)
    gates = check()
    assert [k for k, v in gates.items() if v != "pass"] == [gate, *VERDICTS]
    if line:
        assert check.lines[("timing", line[0], "best_shift")] == line[1]


def test_wrong_calories_and_missing_workouts_fail_only_their_own_verdict(check):
    with check.engine.begin() as conn:
        _plant_oura(conn, factor=1.4)
        conn.execute(text("UPDATE workout SET start_time = datetime(start_time, '-9 hours'), "
                          "end_time = datetime(end_time, '-9 hours') WHERE CAST(substr(id, 2) AS INTEGER) % 2"))
    gates = check()
    assert (gates[("calories", "active_calories")], gates[("calories", "total_calories")]) == ("fail", "fail")
    assert gates[("workouts", "workouts")] == "fail"                                  # half of them are found
    assert all(v == "insufficient" for k, v in gates.items() if k[0] in ("ring", "timing"))   # no ring at all


def test_an_empty_database_is_insufficient(check):
    assert set(check().values()) == {"insufficient"}


def _days_of(spread: float) -> dict:
    """40 Oura days of 1440 minutes with 60 to 99 at 4 MET, whose active calories are ours, high and low by `spread`."""
    out = {}
    for i in range(40):
        start = datetime(2026, 1, 5) + timedelta(days=i)
        mets = {start + m * energy.MINUTE: 4.0 if m < 60 + i else 1.0 for m in range(1440)}
        factor = 1 + spread * (1 if i % 2 else -1)
        out[start.date()] = (mets, energy.active_kcal(mets.values(), P) * factor,
                             energy.total_kcal(mets.values(), P, start.date()))
    return out


def test_active_calories_need_the_correlation_too(clean_out):
    assert ec.calories(_days_of(0.05), P)["active_calories"] == "pass"
    sa._OUT.clear()
    assert ec.calories(_days_of(0.18), P) == {"active_calories": "fail", "total_calories": "pass"}
    found = {(x["metric"], x["statistic"]): x["value"] for x in map(json.loads, sa._OUT)}
    assert found[("active_calories", "r")] < ec.ACTIVE_MIN_R                      # and only that is outside its limit
    assert abs(found[("active_calories", "bias_pct")]) <= ec.ACTIVE_MAX_BIAS_PCT
    assert found[("active_calories", "median_error_pct")] <= ec.ACTIVE_MAX_MEDIAN_ERROR_PCT


def test_a_partly_covered_oura_day_is_not_compared_as_a_total(clean_out):
    days = {d: ({t: m for t, m in mets.items() if t.hour < 21}, a, b) for d, (mets, a, b) in _days_of(0).items()}
    assert ec.calories(days, P) == {"active_calories": "pass", "total_calories": "insufficient"}


@pytest.mark.parametrize("listed, expected", [(25, "pass"), (24, "fail")])
def test_half_of_our_bouts_must_be_workouts_of_oura_s(clean_out, listed, expected):
    import sqlite3

    conn = sqlite3.connect(":memory:")
    conn.execute("CREATE TABLE workout (start_time, end_time)")
    days = {}
    for i in range(50):
        start = datetime(2026, 1, 5) + timedelta(days=i)
        days[start.date()] = ({start + m * energy.MINUTE: 4.0 for m in range(30)}, None, None)
        if i < listed:
            conn.execute("INSERT INTO workout VALUES (?, ?)", (str(start), str(start + timedelta(minutes=30))))
    assert ec.workouts(conn, days) == expected
    assert '"found_pct", "value": 100' in "".join(sa._OUT)


@pytest.mark.parametrize("pattern", [[4.0] * 4, [4.0, 4.0, 4.0, 1.0]], ids=["solid", "3 on, 1 off"])
def test_a_broken_up_workout_is_confirmed_once(clean_out, pattern):
    """20 workouts of Oura's, 112 minutes each, and 60 times 16 minutes that Oura does not list: 20 of 80, in both
    patterns. Counted by bouts, 3 on and 1 off would make 7 confirmed ones of each workout: 140 of 200, 70 %."""
    import sqlite3

    conn = sqlite3.connect(":memory:")
    conn.execute("CREATE TABLE workout (start_time, end_time)")
    days = {}
    for i in range(80):
        start = datetime(2026, 1, 5) + timedelta(days=i)
        length = 112 if i < 20 else 16
        days[start.date()] = ({start + m * energy.MINUTE: pattern[m % 4] for m in range(length)}, None, None)
        if i < 20:
            conn.execute("INSERT INTO workout VALUES (?, ?)", (str(start), str(start + timedelta(minutes=length))))
    assert ec.workouts(conn, days) == "fail"
    found = {x["statistic"]: x["value"] for x in map(json.loads, sa._OUT)}
    assert (found["found_pct"], found["confirmed_pct"]) == (100, 25)


def _ours_and_theirs(ours, theirs) -> dict:
    """The check's workout lines for our (start, end) at 4 MET against Oura's, in minutes from one midnight."""
    import sqlite3

    base = datetime(2026, 1, 5)
    conn = sqlite3.connect(":memory:")
    conn.execute("CREATE TABLE workout (start_time, end_time)")
    conn.executemany("INSERT INTO workout VALUES (?, ?)",
                     [[str(base + t * energy.MINUTE) for t in span] for span in theirs])
    mets = {base + m * energy.MINUTE: 1.0 for m in range(max(end for _, end in [*ours, *theirs]))}
    mets.update({base + m * energy.MINUTE: 4.0 for a, b in ours for m in range(a, b)})
    sa._OUT.clear()
    ec.workouts(conn, {base.date(): (mets, None, None)})
    return {x["statistic"]: (x["value"], x["n"]) for x in map(json.loads, sa._OUT)}


def test_ours_in_one_workout_of_oura_s_count_as_one(clean_out):
    """20 workouts of Oura's, each three of ours with 3 minutes between, and 60 of ours that Oura lacks: 20 of 80.
    Counted one by one it was 60 of 120, 50 %, a pass."""
    theirs = [(i * 100, i * 100 + 51) for i in range(20)]
    split = [(a + k * 18, a + k * 18 + 15) for a, _ in theirs for k in range(3)]
    lone = [(i * 100, i * 100 + 15) for i in range(20, 80)]
    found = _ours_and_theirs(split + lone, theirs)
    assert (found["found_pct"][0], found["confirmed_pct"][0], found["gate"][0]) == (100, 25, "fail")
    # The least number counts them the same way: 19 of Oura's and 57 of ours are 19.
    assert _ours_and_theirs(split[:57], theirs[:19])["gate"] == ("insufficient", "5-19")
    # Also with enough of Oura's: 15 split ones and 5 that we miss leave 15 of ours.
    assert _ours_and_theirs(split[:45], theirs)["gate"] == ("insufficient", "5-19")


@pytest.mark.parametrize("length, listed, expected", [
    (300, [(100, 115)], (0, "fail")), (60, [(10, 35)], (0, "fail")), (60, [(10, 50)], (100, "pass")),
    (60, [(10, 39)], (0, "fail")), (60, [(10, 40)], (100, "pass")),                # exactly half is enough
    (60, [(10, 25), (35, 50)], (100, "pass")),                                     # two of Oura's together
    (60, [(10, 35), (15, 35)], (0, "fail")),                                       # 25 minutes, listed twice
    (60, [(-3, 58)], (100, "pass"))])                                              # an honest good case
def test_ours_is_confirmed_when_oura_s_cover_half_of_it(clean_out, length, listed, expected):
    """20 of ours of `length` minutes, and Oura's at `listed` minutes from the start of each."""
    starts = [10 + i * 400 for i in range(20)]
    found = _ours_and_theirs([(a, a + length) for a in starts], [(a + x, a + y) for a in starts for x, y in listed])
    assert (found["found_pct"][0], found["confirmed_pct"][0], found["gate"][0]) == (100, *expected)


def test_half_is_of_the_bouts_minutes_and_each_of_ours_is_judged_alone(clean_out):
    # Of two of ours in one workout of Oura's, the second has 15 of 40 minutes in it: 1 of 2, not joined to the first.
    assert _ours_and_theirs([(0, 30), (35, 75)], [(0, 50)])["confirmed_pct"] == (50, "1-4")
    # 3 minutes on, 1 off: bouts 0-15, 16-31 and 32-47, 45 minutes of a span of 47. Until 24, 23 of them are covered,
    # more than half of 45 but not of 47; until 23 it is 22.
    broken = [(k * 4, k * 4 + 3) for k in range(12)]
    assert _ours_and_theirs(broken, [(0, 24)])["confirmed_pct"] == (100, "1-4")
    assert _ours_and_theirs(broken, [(0, 23)])["confirmed_pct"] == (0, "1-4")


def test_ours_that_share_oura_s_workouts_in_a_chain_count_as_one(clean_out):
    # Ours 0-15 touches A only and 40-55 B only; 20-35 touches both, so the three are one. Of 4 of ours, 1 of 2.
    found = _ours_and_theirs([(0, 15), (20, 35), (40, 55), (100, 115)], [(0, 28), (28, 55)])
    assert found["confirmed_pct"] == (50, "1-4")


@pytest.mark.parametrize("minutes, expected", [
    (590, ("fail", "fail")), (600, ("pass", "fail")), (1319, ("pass", "fail")), (1320, ("pass", "pass"))])
def test_the_coverage_gates(clean_out, minutes, expected):
    class Fake:
        def local(self, at):
            return datetime(2026, 1, 1) + timedelta(milliseconds=at)

    def met(days):
        return {d * 1440 + m: 10 for d in range(days) for m in range(minutes)}

    assert ec.coverage([(Fake(), met(7))]) == expected                             # five whole days
    assert ec.coverage([(Fake(), met(6))]) == ("insufficient", "insufficient")


def test_too_few_full_days_fail_the_total_only(check):
    from backend.src.database import engine

    with engine.begin() as conn:
        _plant_oura(conn)
    _plant_ring(skip=(1080, 1260))                                                 # three hours a day off the finger
    gates = check()
    assert [k for k, v in gates.items() if v != "pass"] == [("ring", "covered_for_total"),
                                                            ("verdict", "total_calories")]


@pytest.mark.parametrize("ours, reverse, expected", [
    (0.50, 0.48, "pass"), (0.50, 0.49, "insufficient"), (0.49, 0.50, "insufficient"), (0.48, 0.50, "fail"),
    (0.29, 0.10, "fail"), (0.25, 0.24, "insufficient")])
def test_the_order_gate_when_the_orders_are_close(clean_out, monkeypatch, ours, reverse, expected):
    class Fake:
        records, motion = [(0, (10, 20))], {}

        def met(self, backwards):
            return backwards

    monkeypatch.setattr(ec, "shifts", lambda met, motion: (
        [0.0] * ec.MAX_SHIFT + [reverse if met else ours] + [0.0] * ec.MAX_SHIFT, 5000))
    assert ec.timing([Fake()]) == expected


@pytest.mark.parametrize("ours, reverse, expected", [
    ((0.50, 5), (0.49, -5), "fail"), ((0.49, 2), (0.50, 2), "fail"),       # whichever it is, the time is wrong
    ((0.50, 5), (0.49, 0), "insufficient"), ((0.50, 1), (0.49, 5), "insufficient"),
    ((0.30, 5), (0.29, 5), "insufficient"),                                # one of them says nothing
    ((0.50, 5), (0.40, 0), "fail"), ((0.50, 1), (0.40, 5), "pass")])
def test_the_order_gate_when_the_best_shifts_are_off(clean_out, monkeypatch, ours, reverse, expected):
    class Fake:
        records, motion = [(0, (10, 20))], {}

        def met(self, backwards):
            return backwards

    def shifts(met, motion):
        r, shift = reverse if met else ours
        return [r if i == ec.MAX_SHIFT + shift else 0.0 for i in range(2 * ec.MAX_SHIFT + 1)], 5000

    monkeypatch.setattr(ec, "shifts", shifts)
    assert ec.timing([Fake()]) == expected


def test_records_that_overlap_fail_the_repeated_gate():
    class Fake:
        records = [(k * MIN, (10,) * 5) for k in range(5, 205)]                       # five minutes, sent every minute

        def met(self):
            return ec.Ring.met(self)

    try:
        assert ec.repeated([(Fake(), Fake().met())]) == "fail"
    finally:
        sa._OUT.clear()


def test_still_minutes_stand_in_when_the_ring_sends_nothing_asleep():
    class Fake:
        worn = set(range(400))
        motion = {m: {2 * m: 0, 2 * m + 1: 0 if m < 350 else 4} for m in range(400)}

        def local(self, at):
            return datetime(2026, 1, 1) + timedelta(milliseconds=at)

    try:
        assert ec.resting([(Fake(), {m: 10 if m < 350 else 40 for m in range(400)})], []) == "pass"
        assert ec.resting([(Fake(), {m: 13 for m in range(400)})], []) == "fail"
        assert ec.resting([(Fake(), {m: 10 for m in range(200)})], []) == "insufficient"
    finally:
        sa._OUT.clear()


@pytest.mark.parametrize("line", [
    ("calories", "2026-01-05", "r", 0.9), ("calories", "active_calories", "r", 0.912),
    ("calories", "active_calories", "gate", "yes"), ("meta", None, "version", "71.5 kg"),
    ("timing", "last_is_newest", "r_by_shift", [0.1] * 30), ("ring", None, "day", 1),
    ("ring", "covered_minutes", "median_minutes", float("nan")),
])
def test_emit_refuses_anything_not_on_the_list(line):
    with pytest.raises(ValueError):
        ec.emit(*line)
    assert sa._OUT == []


def test_an_error_prints_its_class_name_only(capsys, tmp_path, monkeypatch):
    monkeypatch.setattr(paths, "READ_ONLY", paths.READ_ONLY)
    assert ec.main(["--db", str(tmp_path / "secret-name.db")]) == 1
    out = capsys.readouterr().out
    assert json.loads(out)["value"] == "FileNotFoundError" and "secret" not in out


def test_the_document_states_the_limits_the_code_has():
    doc = (Path(__file__).resolve().parents[2] / "docs/dev/energy-check.md").read_text(encoding="utf-8")
    prefixes = r"(MIN|MAX|ACTIVE|TOTAL|ERA|TIMING|REST|WORKOUT)_\w+"
    limits = {k: v for k, v in vars(ec).items() if re.fullmatch(prefixes, k)}
    assert len(limits) == 23
    for name, value in limits.items():
        shown = " to ".join(str(v) for v in value) if isinstance(value, tuple) else str(value)
        assert f"| `{name}` | {shown} |" in doc, name
    assert ec.VERSION in doc and ec.MIN_COVERED == energy.MIN_COVERED_MIN
    assert ec.MIN_FULL_COVERED == energy.FULL_COVERED_MIN and f"{energy.BOUT_SHARE_PCT} %" in doc
    assert derive.MET_MINUTE_MS == 60_000
