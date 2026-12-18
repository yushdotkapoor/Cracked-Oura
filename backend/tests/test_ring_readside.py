"""
WP4, the read side: a day on which the ring recorded only heart rate is a day with data; the main night of
a ring day is ranked by time in bed; baselines of metrics whose method changes with the source are split at
every ring cutover and end.

Design v3 D4 items 4 to 6, F2 "Baselines across a cutover"; amendment 1 D4-2; amendment 3 C3-N (N2, N3).
On the synthetic export (240 days ending 2026-11-30) plus planted rows.
"""
from datetime import date, datetime, timedelta

import numpy as np
import pandas as pd
import pytest
from sqlalchemy import event, text

from backend.src import data_api, metric_catalog, raw_metrics
from backend.src.insights import constants as C
from backend.src.insights.data import Snapshot, _db_signature, pct_change
from backend.src.insights.summary import _Week

LAST = date(2026, 11, 30)  # the synthetic export's last day
FIRST = date(2026, 4, 5)


def _ring_exec(statement: str, params=()) -> int:
    from backend.src.ring import db

    conn = db.connect()
    try:
        conn.execute("BEGIN IMMEDIATE")
        cursor = conn.execute(statement, params)
        conn.execute("COMMIT")
        return cursor.lastrowid
    finally:
        conn.close()


def add_ring(serial: str, cutover_at: datetime, end_at: datetime = None) -> int:
    from backend.src.ring.db import sql_datetime

    def ms(dt):
        return int(dt.timestamp() * 1000)

    return _ring_exec(
        "INSERT INTO ring_device (serial, created_at_ms, cutover_utc_ms, cutover_at, end_utc_ms, end_at) "
        "VALUES (?,?,?,?,?,?)",
        (serial, 1, ms(cutover_at), sql_datetime(cutover_at), ms(end_at) if end_at else None,
         sql_datetime(end_at) if end_at else None))


def add_heart_rate(day: date, ring_id, hours=(3, 4)) -> None:
    from backend.src.ring.db import sql_datetime

    for hour in hours:
        _ring_exec("INSERT INTO heart_rate (timestamp, bpm, source, ring_id) VALUES (?,?,?,?)",
                   (sql_datetime(datetime(day.year, day.month, day.day, hour, 30)), 58, "ring", ring_id))


def add_session(session_id: str, day: date, kind: str, in_bed_h, asleep_h, start_hour=1) -> None:
    from backend.src.ring.db import sql_datetime

    start = datetime(day.year, day.month, day.day, start_hour)
    end = start + timedelta(hours=in_bed_h or 1)
    _ring_exec(
        "INSERT INTO sleep_session (id, day, type, bedtime_start, bedtime_end, total_sleep_duration, time_in_bed) "
        "VALUES (?,?,?,?,?,?,?)",
        (session_id, day.isoformat(), kind, sql_datetime(start), sql_datetime(end),
         int(asleep_h * 3600) if asleep_h is not None else None,
         int(in_bed_h * 3600) if in_bed_h is not None else None))


@pytest.fixture
def planted(seeded_db, ring_env):
    """The seeded export with clean ring state; rows a test plants on later days are removed afterwards."""
    from backend.src.database import engine

    yield ring_env
    with engine.begin() as conn:
        conn.execute(text("DELETE FROM heart_rate WHERE timestamp >= '2026-12-01'"))
        conn.execute(text("DELETE FROM sleep_session WHERE day >= '2026-12-01'"))


def _day_answers(client) -> dict:
    latest = client.get("/api/day/latest")
    last = client.get(f"/api/day/{LAST.isoformat()}")
    return {
        "latest": (latest.status_code, latest.json().get("day"), latest.json().get("prev_day"),
                   latest.json().get("next_day")),
        "last": (last.status_code, last.json().get("prev_day"), last.json().get("next_day")),
        "ring_day": client.get("/api/day/2026-12-03").status_code,
        "range": metric_catalog.data_range(),
        "overview": client.get("/api/metrics").json()["data_range"],
    }


# --- (d) days that have data ---

TODAY_ANSWERS = {
    "latest": (200, "2026-11-30", "2026-11-29", None),
    "last": (200, "2026-11-29", None),
    "ring_day": 404,
    "range": (FIRST, LAST),
    "overview": {"first": FIRST.isoformat(), "last": LAST.isoformat()},
}


def test_d_no_ring_registered_every_answer_is_todays(planted, client):
    from backend.src.database import engine

    before = _day_answers(client)
    assert {k: before[k] for k in TODAY_ANSWERS} == TODAY_ANSWERS

    # Rows with a ring id and later sessions change nothing while no ring has a cutover: an authorised ring
    # (no cutover) is not a registered one.
    ring_id = _ring_exec("INSERT INTO ring_device (serial, created_at_ms) VALUES ('AAA1', 1)")
    add_heart_rate(date(2026, 12, 3), ring_id)
    assert {k: v for k, v in _day_answers(client).items() if k != "range"} == {
        k: v for k, v in before.items() if k != "range"}
    assert metric_catalog.data_range() == (FIRST, LAST)
    add_session("ring-AAA1-1", date(2026, 12, 4), "long_sleep", 7, 6)
    assert metric_catalog.data_range() == (FIRST, LAST)  # sleep_session joins the range only with a ring

    # And no heart_rate lookup is made at all.
    statements = []

    def record(conn, cursor, statement, parameters, context, executemany):
        statements.append(statement)

    event.listen(engine, "before_cursor_execute", record)
    try:
        with engine.connect() as conn:
            assert data_api._last_day(conn, data_api.DAY_TABLES) == date(2026, 12, 4)  # the session's day, as today
            assert not data_api._has_day(conn, date(2026, 12, 3), data_api.DAY_TABLES)
            data_api._neighbours(conn, LAST, data_api.DAY_TABLES)
        metric_catalog.data_range()
    finally:
        event.remove(engine, "before_cursor_execute", record)
    assert statements and not [s for s in statements if "heart_rate" in s]


def test_d_ring_day_with_only_heart_rate_is_a_day(planted, client):
    ring_id = add_ring("AAA1", datetime(2026, 12, 1, 9, 0))
    assert client.get("/api/day/latest").json()["day"] == "2026-11-30"  # registered, no ring row yet
    assert metric_catalog.data_range() == (FIRST, LAST)

    add_heart_rate(date(2026, 12, 3), ring_id)
    latest = client.get("/api/day/latest")
    assert latest.status_code == 200 and latest.json()["day"] == "2026-12-03"
    assert latest.json()["prev_day"] == "2026-11-30" and latest.json()["next_day"] is None
    assert latest.json()["night"] is None  # no bedtime window was detected
    day = client.get("/api/day/2026-12-03")
    assert day.status_code == 200 and day.json()["day"] == "2026-12-03"
    assert client.get("/api/day/2026-11-30").json()["next_day"] == "2026-12-03"  # prev/next include it
    assert client.get("/api/day/2026-12-02").status_code == 404  # a day without any row is still no day
    assert client.get("/api/day/2026-12-04").status_code == 404
    assert metric_catalog.data_range() == (FIRST, date(2026, 12, 3))
    assert client.get("/api/metrics").json()["data_range"]["last"] == "2026-12-03"

    add_heart_rate(date(2026, 12, 6), ring_id, hours=(0,))
    add_heart_rate(date(2026, 12, 8), ring_id, hours=(23,))
    middle = client.get("/api/day/2026-12-06").json()
    assert (middle["prev_day"], middle["next_day"]) == ("2026-12-03", "2026-12-08")
    assert client.get("/api/day/2026-12-03").json()["next_day"] == "2026-12-06"
    assert client.get("/api/day/latest").json()["day"] == "2026-12-08"
    assert client.get("/api/day/2026-12-08").json()["prev_day"] == "2026-12-06"
    assert metric_catalog.data_range()[1] == date(2026, 12, 8)


def test_d_export_heart_rate_after_the_cutover_does_not_make_a_day(planted, client):
    add_ring("AAA1", datetime(2026, 12, 1, 9, 0))
    add_heart_rate(date(2026, 12, 3), None)  # ring_id null: an export row
    assert client.get("/api/day/latest").json()["day"] == "2026-11-30"
    assert client.get("/api/day/2026-12-03").status_code == 404
    assert client.get("/api/day/2026-11-30").json()["next_day"] is None
    assert metric_catalog.data_range() == (FIRST, LAST)


def test_d_data_range_ends_on_a_day_get_day_can_resolve(planted, client):
    """With a ring, a later sleep session counts for the range too (it already counts for /api/day)."""
    ring_id = add_ring("AAA1", datetime(2026, 12, 1, 9, 0))
    add_heart_rate(date(2026, 12, 3), ring_id)
    add_session("ring-AAA1-1", date(2026, 12, 5), "long_sleep", 7, None)
    last = metric_catalog.data_range()[1]
    assert last == date(2026, 12, 5)
    assert client.get(f"/api/day/{last.isoformat()}").status_code == 200
    assert client.get("/api/day/latest").json()["day"] == last.isoformat()
    assert client.get("/api/day/2026-12-05").json()["prev_day"] == "2026-12-03"


def test_d_night_tables_are_not_widened(planted, client):
    """Only the day tables gain the heart-rate term: a heart-rate-only day has no night page."""
    ring_id = add_ring("AAA1", datetime(2026, 12, 1, 9, 0))
    add_heart_rate(date(2026, 12, 3), ring_id)
    assert client.get("/api/nights/2026-12-03").status_code == 404
    assert client.get("/api/nights/latest").json()["day"] == "2026-11-30"


# --- (e) main-night ranking ---

def _picked(client, day: date) -> dict:
    """The main session each of the three pickers chooses for `day`."""
    from backend.src.database import engine

    api = client.get(f"/api/day/{day.isoformat()}").json()["night"]["session_id"]
    night = [s["id"] for s in client.get(f"/api/nights/{day.isoformat()}").json()["sessions"] if s["is_main"]]
    with engine.connect() as conn:
        by_id = {r.id: r for r in conn.execute(text(
            "SELECT id, time_in_bed, bedtime_start FROM sleep_session WHERE day = :d"), {"d": day.isoformat()})}
        raw = conn.execute(text(raw_metrics._MAIN_NIGHTS),
                           {"start": day.isoformat(), "end": day.isoformat()}).fetchall()
    catalog_hours = float(metric_catalog.load_daily(["night.time_in_bed"], day, day)["night.time_in_bed"].iloc[0])
    catalog = [i for i, r in by_id.items()
               if r.time_in_bed is not None and abs(r.time_in_bed / 3600 - catalog_hours) < 1e-6]
    raw_ids = [i for i, r in by_id.items() if str(r.bedtime_start) == str(raw[0][1])]
    return {"day": api, "nights": night[0], "catalog": catalog[0], "raw": raw_ids[0]}


def _all(session_id: str) -> dict:
    return {"day": session_id, "nights": session_id, "catalog": session_id, "raw": session_id}


def test_e_ring_night_outranks_a_ring_nap(planted, client):
    add_ring("AAA1", datetime(2026, 12, 1, 9, 0))
    # The design's vector: 5 h in bed with 3 h asleep against a nap of 3.5 h in bed with no estimate.
    add_session("ring-AAA1-10", date(2026, 12, 3), "long_sleep", 5, 3, start_hour=1)
    add_session("ring-AAA1-11", date(2026, 12, 3), "long_sleep", 3.5, None, start_hour=14)
    assert _picked(client, date(2026, 12, 3)) == _all("ring-AAA1-10")
    # ... "whether or not either has a motion estimate": the night has none, the nap has 3.2 h asleep.
    add_session("ring-AAA1-20", date(2026, 12, 4), "long_sleep", 5, None, start_hour=1)
    add_session("ring-AAA1-21", date(2026, 12, 4), "long_sleep", 3.5, 3.2, start_hour=14)
    assert _picked(client, date(2026, 12, 4)) == _all("ring-AAA1-20")
    # long_sleep still comes first, whatever the amounts.
    add_session("ring-AAA1-30", date(2026, 12, 5), "sleep", 9, 8, start_hour=1)
    add_session("ring-AAA1-31", date(2026, 12, 5), "long_sleep", 4, 1, start_hour=14)
    assert _picked(client, date(2026, 12, 5)) == _all("ring-AAA1-31")


def test_e_oura_sessions_rank_as_today(planted, client):
    """By total sleep, not by time in bed; and the prefix test is exact and case-sensitive."""
    add_session("oura-a", date(2026, 12, 3), "long_sleep", 9, 4, start_hour=1)
    add_session("oura-b", date(2026, 12, 3), "long_sleep", 6, 5, start_hour=14)
    assert _picked(client, date(2026, 12, 3)) == _all("oura-b")
    add_session("RING-x", date(2026, 12, 4), "long_sleep", 9, 4, start_hour=1)
    add_session("Ring-y", date(2026, 12, 4), "long_sleep", 6, 5, start_hour=14)
    assert _picked(client, date(2026, 12, 4)) == _all("Ring-y")
    add_session("oura-c", date(2026, 12, 5), "long_sleep", 9, None, start_hour=1)  # no total: counts as 0, as today
    add_session("oura-d", date(2026, 12, 5), "long_sleep", 2, 1, start_hour=14)
    assert _picked(client, date(2026, 12, 5)) == _all("oura-d")


def test_e_main_session_python_picker_directly():
    rows = [
        {"id": "ring-A-1", "type": "long_sleep", "time_in_bed": 18000, "total_sleep_duration": None},
        {"id": "ring-A-2", "type": "long_sleep", "time_in_bed": 12600, "total_sleep_duration": 11000},
        {"id": "oura", "type": "long_sleep", "time_in_bed": 30000, "total_sleep_duration": 15000},
    ]
    assert data_api._main_session(rows[:2]) == 0
    assert data_api._main_session(rows) == 0  # 18000 in bed (ring) against 15000 asleep (Oura)
    assert data_api._main_session(rows[1:]) == 1
    assert data_api._main_session([]) is None


# --- (f) baselines split at the cutover ---

CUTOVER_DAY = date(2026, 11, 10)  # the boundary day itself still belongs to the old era
RING_NIGHTS = [CUTOVER_DAY + timedelta(days=i) for i in range(1, 9)]  # the first eight nights of the new era


def _snapshot() -> Snapshot:
    return Snapshot(_db_signature())


def test_constants_of_c3_n():
    assert C.METHOD_CHANGE_METRICS == frozenset({
        "body.skin_temp_deviation", "body.skin_temp", "night.lowest_hr_raw", "night.lowest_heart_rate",
        "night.total_sleep", "night.efficiency", "night.latency", "night.awake_time", "night.time_in_bed",
        "own.sleep_score", "own.readiness_score", "own.activity_score"})
    assert "night.average_hrv" not in C.METHOD_CHANGE_METRICS
    assert all(mid in metric_catalog.CATALOG for mid in C.METHOD_CHANGE_METRICS)
    assert "body.skin_temp_deviation" in C.NO_PERCENT_METRICS
    assert "body.skin_temp_deviation" not in C.KEY_METRICS
    assert pct_change("body.skin_temp_deviation", 0.4, 0.2) is None
    assert pct_change("night.average_hrv", 44, 40) is not None


def test_f_era_follows_the_boundary_dates(planted):
    assert _snapshot().boundaries == []
    assert _snapshot().era(LAST) == 0
    add_ring("AAA1", datetime(2026, 11, 10, 14, 0), end_at=datetime(2026, 11, 20, 8, 0))
    add_ring("BBB2", datetime(2026, 11, 25, 7, 0))
    snap = _snapshot()
    assert snap.boundaries == [date(2026, 11, 10), date(2026, 11, 20), date(2026, 11, 25)]
    assert [snap.era(date(2026, 11, d)) for d in (9, 10, 11, 20, 21, 25, 26)] == [0, 0, 1, 1, 2, 2, 3]


# The own scores (ring nights only, none in this export) are covered by test_own_scores.py.
@pytest.mark.parametrize("metric", sorted(m for m in C.METHOD_CHANGE_METRICS - {"body.skin_temp_deviation"}
                                          if not metric_catalog.CATALOG[m].own))
def test_f_snapshot_baseline_starts_again_after_the_cutover(planted, metric):
    plain = _snapshot()
    start, end = date(2026, 11, 1), date(2026, 11, 22)
    before = plain.baseline(metric, start, end)
    add_ring("AAA1", datetime(CUTOVER_DAY.year, CUTOVER_DAY.month, CUTOVER_DAY.day, 14, 0))
    snap = _snapshot()
    after = snap.baseline(metric, start, end)
    values = snap.values(metric)
    days = [start + timedelta(days=i) for i in range((end - start).days + 1)]

    for k, day in enumerate(days):
        # Independent reference: the values of the 28 days before `day` that lie in its own era.
        window = [day - timedelta(days=j) for j in range(1, C.BASELINE_WINDOW_DAYS + 1)]
        own = [values[snap.pos(d)] for d in window if (d > CUTOVER_DAY) == (day > CUTOVER_DAY)]
        own = [v for v in own if not np.isnan(v)]
        assert after["n"][k] == len(own), day
        if own:
            assert after["median"][k] == pytest.approx(float(np.median(own)))
        if day <= CUTOVER_DAY:  # each row is masked by its own era: the old era's rows are untouched
            for key in ("n", "median", "q25", "q75", "scale", "value", "z"):
                assert after[key][k] == pytest.approx(before[key][k], nan_ok=True), (day, key)
    assert list(after["value"]) == pytest.approx(list(before["value"]), nan_ok=True)  # values are never masked

    by_day = dict(zip(days, after["n"]))
    assert [by_day[d] for d in RING_NIGHTS] == [0, 1, 2, 3, 4, 5, 6, 7]  # the synthetic export has every night
    assert all(by_day[d] < C.BASELINE_MIN_VALUES for d in RING_NIGHTS[:7])  # no "usual" for seven ring nights
    assert by_day[RING_NIGHTS[7]] >= C.BASELINE_MIN_VALUES  # and one on the eighth
    assert before["n"][days.index(RING_NIGHTS[0])] == 28  # without the split it had a full window


def test_f_baselines_endpoint_reports_unknown_for_the_first_seven_ring_nights(planted, client):
    add_ring("AAA1", datetime(CUTOVER_DAY.year, CUTOVER_DAY.month, CUTOVER_DAY.day, 14, 0))
    ids = "night.total_sleep,night.average_hrv"
    for i, day in enumerate(RING_NIGHTS):
        body = client.get(f"/api/insights/baselines?day={day.isoformat()}&ids={ids}").json()
        by_id = {m["id"]: m for m in body["metrics"]}
        assert (by_id["night.total_sleep"]["status"] == "unknown") == (i < 7), day
        assert (by_id["night.total_sleep"]["baseline"] is None) == (i < 7), day
        assert by_id["night.average_hrv"]["status"] != "unknown"  # outside the set: its history continues


def test_f_metric_outside_the_set_is_unchanged(planted):
    plain = _snapshot()
    start, end = date(2026, 11, 1), date(2026, 11, 22)
    outside = ["night.average_hrv", "sleep.score", "activity.steps", "night.deep_sleep"]
    before = {m: plain.baseline(m, start, end) for m in outside}
    weeks_before = {m: _Week(plain, m, date(2026, 11, 11), date(2026, 11, 17)) for m in outside}
    add_ring("AAA1", datetime(CUTOVER_DAY.year, CUTOVER_DAY.month, CUTOVER_DAY.day, 14, 0))
    snap = _snapshot()
    for m in outside:
        after = snap.baseline(m, start, end)
        for key in before[m]:
            assert list(after[key]) == pytest.approx(list(before[m][key]), nan_ok=True), (m, key)
        week = _Week(snap, m, date(2026, 11, 11), date(2026, 11, 17))
        assert (week.n, week.mean, week.prev_mean, week.baseline, week.z) == (
            weeks_before[m].n, weeks_before[m].mean, weeks_before[m].prev_mean, weeks_before[m].baseline,
            weeks_before[m].z)


@pytest.mark.parametrize("metric", ["night.total_sleep", "night.awake_time", "night.time_in_bed"])
def test_f_weekly_summary_baseline_is_split(planted, metric):
    plain = _snapshot()
    add_ring("AAA1", datetime(CUTOVER_DAY.year, CUTOVER_DAY.month, CUTOVER_DAY.day, 14, 0))
    snap = _snapshot()
    values = snap.values(metric)

    def mean(first: date, last: date) -> float:
        return float(np.mean([values[snap.pos(first + timedelta(days=i))] for i in range((last - first).days + 1)]))

    # The first whole ring week (nights 1 to 7): nothing before it is of its era.
    first_week = _Week(snap, metric, RING_NIGHTS[0], RING_NIGHTS[6])
    assert first_week.n == 7 and first_week.mean == pytest.approx(mean(RING_NIGHTS[0], RING_NIGHTS[6]))
    assert first_week.baseline is None and first_week.prev_mean is None and first_week.z is None
    assert _Week(plain, metric, RING_NIGHTS[0], RING_NIGHTS[6]).baseline is not None  # it had one without the split

    # A week ending on the seventh..: the week starting on the eighth night has seven ring nights before it.
    eighth = _Week(snap, metric, RING_NIGHTS[7], RING_NIGHTS[7] + timedelta(days=6))
    assert eighth.baseline == pytest.approx(float(np.median(
        [values[snap.pos(d)] for d in RING_NIGHTS[:7]])))
    assert eighth.prev_mean == pytest.approx(mean(RING_NIGHTS[0], RING_NIGHTS[6]))
    # One day earlier only six ring nights precede the week: no baseline yet.
    seventh = _Week(snap, metric, RING_NIGHTS[6], RING_NIGHTS[6] + timedelta(days=6))
    assert seventh.baseline is None
    assert seventh.prev_mean == pytest.approx(mean(RING_NIGHTS[0], RING_NIGHTS[5]))  # the old-era day is left out

    # A week that spans the cutover is the week of its last day's era: its old-era days are left out.
    spanning = _Week(snap, metric, CUTOVER_DAY - timedelta(days=3), CUTOVER_DAY + timedelta(days=3))
    assert spanning.n == 3 and spanning.mean == pytest.approx(mean(RING_NIGHTS[0], RING_NIGHTS[2]))
    assert spanning.baseline is None
    # A week wholly before the cutover is unchanged.
    old, old_plain = (_Week(s, metric, CUTOVER_DAY - timedelta(days=6), CUTOVER_DAY) for s in (snap, plain))
    assert (old.n, old.mean, old.prev_mean, old.baseline, old.z) == (
        old_plain.n, old_plain.mean, old_plain.prev_mean, old_plain.baseline, old_plain.z)


def test_f_weekly_summary_endpoint_works_across_a_cutover(planted, client):
    add_ring("AAA1", datetime(CUTOVER_DAY.year, CUTOVER_DAY.month, CUTOVER_DAY.day, 14, 0))
    for week_end in (RING_NIGHTS[2], RING_NIGHTS[6], LAST):
        response = client.get(f"/api/insights/summary?week_end={week_end.isoformat()}")
        assert response.status_code == 200, response.text


def test_f_deviation_within_each_era():
    start = date(2026, 1, 1)
    days = [start + timedelta(days=i) for i in range(40)]
    nightly = pd.Series([34.0 + (i % 5) * 0.1 for i in range(40)], index=days)
    plain = raw_metrics._deviation(nightly, start, days[-1])
    assert list(raw_metrics._deviation(nightly, start, days[-1], ())) == list(plain)
    assert list(plain.index) == days[7:]  # as today: a value from the eighth night on

    boundary = days[19]  # the boundary day is the old era's last day
    split = raw_metrics._deviation(nightly, start, days[-1], [boundary])
    assert list(split.index) == days[7:20] + days[27:]  # none for the first seven nights of the new era
    for d in days[7:20]:
        assert split[d] == pytest.approx(plain[d])  # the old era is unchanged
    assert split[days[27]] == pytest.approx(nightly[days[27]] - float(np.median(nightly[days[20:27]])))
    assert split[days[30]] == pytest.approx(nightly[days[30]] - float(np.median(nightly[days[20:30]])))
    assert plain[days[27]] != pytest.approx(split[days[27]])

    # A return to Oura starts a third era.
    twice = raw_metrics._deviation(nightly, start, days[-1], [days[9], days[19]])
    assert list(twice.index) == days[7:10] + days[17:20] + days[27:]
    # `start` still limits the answer.
    assert list(raw_metrics._deviation(nightly, days[30], days[-1], [boundary]).index) == days[30:]


def test_f_skin_temp_deviation_metric_is_split_at_the_cutover(planted):
    start, end = date(2026, 11, 1), date(2026, 11, 22)
    before = metric_catalog.load_daily(["body.skin_temp", "body.skin_temp_deviation"], start, end)
    add_ring("AAA1", datetime(CUTOVER_DAY.year, CUTOVER_DAY.month, CUTOVER_DAY.day, 14, 0))
    after = metric_catalog.load_daily(["body.skin_temp", "body.skin_temp_deviation"], start, end)
    days = [start + timedelta(days=i) for i in range((end - start).days + 1)]
    before, after = (frame.set_axis(days) for frame in (before, after))

    assert list(after["body.skin_temp"]) == pytest.approx(list(before["body.skin_temp"]), nan_ok=True)
    assert before["body.skin_temp_deviation"].notna().all()
    for day in days:
        if day <= CUTOVER_DAY:
            assert after["body.skin_temp_deviation"][day] == pytest.approx(before["body.skin_temp_deviation"][day])
    assert after["body.skin_temp_deviation"][RING_NIGHTS[:7]].isna().all()  # the first seven ring nights
    eighth = RING_NIGHTS[7]
    expected = after["body.skin_temp"][eighth] - float(np.median(after["body.skin_temp"][RING_NIGHTS[:7]]))
    assert after["body.skin_temp_deviation"][eighth] == pytest.approx(expected, abs=1e-9)
