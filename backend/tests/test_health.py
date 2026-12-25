"""
Apple Health's steps and workouts (HEALTH-1): POST /api/ring/v1/health, health.py's tables and rules, what the phone's
screens show of them, `cli health`, and that no score, insight, energy value or check changes when they are there. Every
value here is made up.
"""
import json
import logging
import sqlite3
from datetime import date, datetime, timedelta

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import text

from backend.src import app_view, cli, data_api, database, energy, health, insights, metric_catalog
from backend.src.api import ring_routes
from backend.src.config import config_manager
from backend.src.devtools import energy_check
from backend.src.ring import devices

import test_energy
import test_own_scores
from conftest import _empty_data_tables
from test_backup_data import DB_NAME, _restore, keys, scratch
from test_ring_api import BASE, CERT, OTHER_CERT, api, assert_error, session_client
from test_ring_cli import run
from test_ring_diagnostics import LINE

FIXTURES = (api, keys, scratch)  # pytest finds the fixtures by their names in this module
URL = f"{BASE}/health"
FIRST, LAST = "2026-12-10", "2026-12-12"
MARK = 23117  # a count no other text here holds


@pytest.fixture(autouse=True)
def clean(app):
    _empty_data_tables()
    yield
    _empty_data_tables()
    insights.invalidate_cache()


def uid(n: int) -> str:
    return f"00000000-0000-4000-8000-{n:012x}"


def workout(n=1, start="2026-12-11T18:00:00", seconds=1800, **changes) -> dict:
    return {"id": uid(n), "type": "running", "start": start, "seconds": seconds, **changes}


def steps(*counts, first=FIRST) -> list:
    return [{"day": (date.fromisoformat(first) + timedelta(days=i)).isoformat(), "count": n}
            for i, n in enumerate(counts) if n is not None]


def window(first=FIRST, last=LAST, **sections) -> dict:
    return {"v": 1, "first": first, "last": last, **sections}


def _bytes(payload) -> bytes:
    return payload if isinstance(payload, bytes) else json.dumps(payload).encode()


def put(**kwargs) -> None:
    health.store(_bytes(window(**kwargs)))


def rows() -> tuple:
    conn = sqlite3.connect(database.DB_PATH)
    try:
        return (conn.execute("SELECT * FROM health_steps ORDER BY day").fetchall(),
                conn.execute("SELECT * FROM health_workout ORDER BY id").fetchall())
    finally:
        conn.close()


def sql(statement: str, **params) -> None:
    with database.engine.begin() as conn:
        conn.execute(text(statement), params)


# --- The route -----------------------------------------------------------------------------------------------------

def test_a_good_window_is_stored_and_the_same_one_again_changes_nothing(api):
    _, client = api.device()
    body = _bytes(window(steps=steps(8000, 0, 1200), workouts=[workout(kcal=300, m=5000), workout(2, "2026-12-10T07:00:00")]))
    for _ in range(2):
        res = client.post(URL, content=body)
        assert res.status_code == 204 and res.content == b""
        assert rows() == (
            [("2026-12-10", 8000, None), ("2026-12-11", 0, None), ("2026-12-12", None, 1200)],
            [(uid(1), "2026-12-11", "2026-12-11 18:00:00.000000", "2026-12-11 18:30:00.000000", "running", 300, 5000),
             (uid(2), "2026-12-10", "2026-12-10 07:00:00.000000", "2026-12-10 07:30:00.000000", "running", None, None)])


def test_only_a_ring_token_with_its_certificate_may_send(api):
    _, client = api.device()
    body = _bytes(window(steps=steps(1)))
    for owner in (api.owner(), session_client(api)):
        assert_error(owner.post(URL, content=body), 403, "scope")
    dash = devices.create_dashboard("phone")[1]
    res = api.anon().post(URL, content=body, headers={"Authorization": f"Bearer {dash}", "X-Client-Fingerprint": CERT})
    assert_error(res, 403, "scope")
    assert_error(client.post(URL, content=body, headers={"X-Client-Fingerprint": OTHER_CERT}), 401, "bad_token")
    assert_error(api.anon().post(URL, content=body), 401, "no_credentials")
    for method in ("GET", "PUT", "DELETE"):
        assert_error(client.request(method, URL), 404, "not_found")
    api.role(None)
    assert_error(client.post(URL, content=body), 503, "role_not_set")
    assert_error(api.owner().post(URL, content=body), 403, "scope")  # by the middleware: the route itself would answer 503
    assert rows() == ([], [])


def test_the_limits_answer_as_the_sync_log_s_do_and_count_on_their_own(api, monkeypatch):
    _, client = api.device()
    assert_error(client.post(URL, content=b" " * (health.MAX_BYTES + 1)), 413, "too_large")
    body = _bytes(window(steps=steps(1)))
    for _ in range(ring_routes.SYNC_LOG_MAX_REQUESTS):
        assert client.post(URL, content=body).status_code == 204
    res = client.post(URL, content=body)
    assert_error(res, 429, "rate")
    assert int(res.headers["Retry-After"]) > 0
    assert client.post(f"{BASE}/diagnostics", content=LINE).status_code == 204  # the sync log has six of its own
    assert client.get(f"{BASE}/status").status_code == 200  # the ring's own requests are not held up
    ring_routes.limits.reset()
    monkeypatch.setattr(ring_routes, "_free_bytes", lambda: 0)
    assert_error(client.post(URL, content=body), 507, "disk_low")


def test_a_full_window_fits_the_size_limit():
    first = date(2026, 1, 1)
    last = first + timedelta(days=health.MAX_DAYS - 1)
    body = _bytes(window(first.isoformat(), last.isoformat(),
                         steps=steps(*[health.MAX_STEPS] * health.MAX_DAYS, first="2026-01-01"),
                         workouts=[workout(n, "2026-01-02T18:00:00", type="high_intensity_interval_training",
                                           kcal=health.MAX_AMOUNT, m=health.MAX_AMOUNT)
                                   for n in range(health.MAX_WORKOUTS)]))
    assert len(body) < health.MAX_BYTES
    assert len(health.parse(body, last).workouts) == health.MAX_WORKOUTS


def _without(item: dict, key: str) -> dict:
    return {k: v for k, v in item.items() if k != key}


BAD = {
    "empty": b"", "not JSON": b"{", "not UTF-8": b"\xff\xfe", "deep": b"[" * 100_000, "a list": [],
    "a huge number": b'{"v":1,"first":"2026-12-10","last":"2026-12-12","steps":[{"day":"2026-12-10","count":'
                     + b"9" * 5000 + b"}]}",
    "no section": window(), "another version": {**window(steps=[]), "v": 2}, "a true version": {**window(steps=[]), "v": True},
    "an extra key": window(steps=[], name="x"), "no last": _without(window(steps=[]), "last"),
    "a null section": window(steps=None), "steps as an object": window(steps={}),
    "a day as a number": window(first=20261210, steps=[]), "a short day": window(first="2026-1-10", steps=[]),
    "a basic day": window(first="2026W501", steps=[]), "a week day": window(first="2026-W50-1", steps=[]),
    "no such day": window(first="2026-02-30", last="2026-03-02", steps=[]),
    "a year before 1000": window("0999-12-10", "0999-12-12", workouts=[workout(start="0999-12-11T18:00:00")]),
    "last before first": window(LAST, FIRST, steps=[]),
    "too many days": window("2026-09-10", steps=[]),
    "a day in the future": window("2026-12-24", (date.today() + timedelta(days=2)).isoformat(), steps=[]),
    "a day outside": window(steps=steps(1, first="2026-12-13")), "a day twice": window(steps=steps(1) * 2),
    "a count below 0": window(steps=steps(-1)), "a count too high": window(steps=steps(health.MAX_STEPS + 1)),
    "a true count": window(steps=steps(True)), "a fraction": window(steps=steps(1.0)),
    "an extra key in a day": window(steps=[{**steps(1)[0], "x": 1}]),
    "a workout as text": window(workouts=["x"]), "a workout twice": window(workouts=[workout(), workout()]),
    "a workout outside": window(workouts=[workout(start="2026-12-09T23:59:59")]),
    "an id that is none": window(workouts=[workout(id="x")]), "an id in capitals": window(workouts=[workout(id="A" * 36)]),
    "a type with markup": window(workouts=[workout(type="<b>")]), "an empty type": window(workouts=[workout(type="")]),
    "a long type": window(workouts=[workout(type="a" * 41)]), "a type as a list": window(workouts=[workout(type=["a"])]),
    "a start with a zone": window(workouts=[workout(start="2026-12-11T18:00:00Z")]),
    "a start that is none": window(workouts=[workout(start="2026-12-11T25:00:00")]),
    "no length": window(workouts=[workout(seconds=0)]), "too long": window(workouts=[workout(seconds=172_801)]),
    "no seconds": window(workouts=[_without(workout(), "seconds")]),
    "a null energy": window(workouts=[workout(kcal=None)]), "a distance below 0": window(workouts=[workout(m=-1)]),
    "an extra key in a workout": window(workouts=[workout(heart_rate=100)]),
    "too many workouts": window(workouts=[workout(n) for n in range(health.MAX_WORKOUTS + 1)]),
}


@pytest.mark.parametrize("name", BAD)
def test_a_body_that_does_not_fit_changes_nothing_and_is_never_repeated(api, caplog, name):
    caplog.set_level(logging.DEBUG)
    put(steps=steps(MARK))
    before = rows()
    _, client = api.device()
    assert_error(client.post(URL, content=_bytes(BAD[name])), 400, "bad_body")
    assert rows() == before
    assert str(MARK) not in caplog.text and "2026-12-1" not in caplog.text


def test_a_locked_database_answers_busy_and_a_failed_write_keeps_the_old_rows(api, monkeypatch):
    put(steps=steps(MARK))
    before = rows()
    monkeypatch.setattr("backend.src.ring.db.BUSY_TIMEOUT_S", 0.05)
    other = sqlite3.connect(database.DB_PATH, isolation_level=None)
    other.execute("BEGIN IMMEDIATE")
    try:
        _, client = api.device()
        assert_error(client.post(URL, content=_bytes(window(steps=[]))), 503, "busy")
    finally:
        other.close()
    monkeypatch.setattr(health.db, "sql_datetime", lambda dt: 1 / 0)  # after the deletes, before the commit
    with pytest.raises(ZeroDivisionError):
        put(steps=[], workouts=[workout()])
    assert rows() == before


def test_the_values_reach_no_log(api, caplog):
    caplog.set_level(logging.DEBUG)
    _, client = api.device()
    assert client.post(URL, content=_bytes(window(steps=steps(MARK), workouts=[workout(kcal=MARK, type="fencing")]))
                       ).status_code == 204
    assert str(MARK) not in caplog.text and "fencing" not in caplog.text


# --- A window replaces its own days --------------------------------------------------------------------------------

def test_a_later_window_corrects_and_deletes_inside_itself_only():
    put(steps=steps(100, 200, 300), workouts=[workout(1, "2026-12-10T08:00:00"), workout(2), workout(3)])
    # 12-10 lies before the new window; 12-11 is corrected, 12-12 now whole, workout 2 deleted, 3 longer.
    put(first="2026-12-11", last="2026-12-13", steps=steps(250, 350, 5, first="2026-12-11"),
        workouts=[workout(3, seconds=3600)])
    days, found = rows()
    assert days == [("2026-12-10", 100, None), ("2026-12-11", 250, None), ("2026-12-12", 350, None),
                    ("2026-12-13", None, 5)]
    assert [(w[0], w[3]) for w in found] == [(uid(1), "2026-12-10 08:30:00.000000"),
                                             (uid(3), "2026-12-11 19:00:00.000000")]
    # A day without steps any more is gone; a section left out keeps its rows.
    put(first="2026-12-11", last="2026-12-13", steps=steps(250, first="2026-12-11"))
    assert [d for d, _, _ in rows()[0]] == ["2026-12-10", "2026-12-11"] and rows()[1] == found
    put(first="2026-12-11", last="2026-12-13", workouts=[])
    assert [w[0] for w in rows()[1]] == [uid(1)]


def test_a_workout_moved_into_the_window_is_not_there_twice():
    put(workouts=[workout(1, "2026-12-10T08:00:00")])
    put(first="2026-12-11", workouts=[workout(1, "2026-12-11T08:00:00")])
    assert [(w[0], w[1]) for w in rows()[1]] == [(uid(1), "2026-12-11")]


def test_a_phone_a_day_ahead_of_the_server_is_accepted():
    today = date.today()
    ahead = (today + timedelta(days=1)).isoformat()
    put(first=today.isoformat(), last=ahead, steps=steps(7, 3, first=today.isoformat()))
    assert rows()[0] == [(today.isoformat(), 7, None), (ahead, None, 3)]


# --- The overlap rule ----------------------------------------------------------------------------------------------

AT = datetime(2026, 12, 11, 18)


@pytest.mark.parametrize("start, minutes, same", [
    (0, 60, True), (30, 60, True), (31, 60, False), (45, 30, True), (46, 30, False), (60, 60, False), (-20, 40, True),
    (-21, 40, False), (10, 5, True), (200, 60, False),
])
def test_two_workouts_are_one_from_half_of_the_shorter_one(start, minutes, same):
    a = (AT, AT + timedelta(minutes=60))
    b = (AT + timedelta(minutes=start), AT + timedelta(minutes=start + minutes))
    assert health.same_workout(a, b) is health.same_workout(b, a) is same


def _oura(n: int, start: str, end: str) -> None:
    sql("INSERT INTO workout (id, day, activity, intensity, start_time, end_time) VALUES (:i, :d, 'cycling', 'easy', :a, :b)",
        i=f"w{n}", d=start[:10], a=start, b=end)


def _labels(day="2026-12-11") -> list:
    section = app_view._workouts(data_api.get_day(day))
    return [(i["time"], i["label"], i.get("source")) for i in section["items"]] if section else []


@pytest.fixture
def own_bouts(monkeypatch):
    """Our own detected workouts of 12-11 as given, on a database whose energy block is shown."""
    def give(*spans):
        found = [{"start_time": a, "end_time": b, "minutes": 30, "average_met": 5.0, "average_heart_rate": None}
                 for a, b in spans]
        monkeypatch.setattr(energy, "block", lambda conn, day: {
            "active_calories": None, "total_calories": None, "covered_minutes": None, "workouts": list(found)})
    return give


def test_one_workout_from_several_sources_is_one_line(own_bouts):
    sql("INSERT INTO activity (id, day) VALUES ('a', '2026-12-11')")
    own_bouts(("2026-12-11T07:10:00", "2026-12-11T07:40:00"), ("2026-12-11T12:00:00", "2026-12-11T12:30:00"))
    put(workouts=[workout(1, "2026-12-11T07:00:00", 2700, kcal=300, m=5010),
                  workout(2, "2026-12-11T18:20:00", 3600, type="traditional_strength_training")])
    # Without one of Oura's: Health's before ours, and ours where Health has none.
    assert _labels() == [("07:00", "Running (Apple Health)", "health"), ("12:00", "Active bout (our own estimate)", "own"),
                         ("18:20", "Traditional strength training (Apple Health)", "health")]
    item = app_view._workouts(data_api.get_day("2026-12-11"))["items"][0]
    assert (item["display"], item["calories"], item["distance_m"]) == ("45m · 300 kcal · 5.0 km", 300, 5010)
    # Oura's wins over Health's, and any of Oura's leaves ours out, as before.
    _oura(1, "2026-12-11 18:00:00.000000", "2026-12-11 19:00:00.000000")
    assert _labels() == [("07:00", "Running (Apple Health)", "health"), ("18:00", "Cycling", None)]


def test_a_workout_across_midnight_meets_the_other_source_s_on_the_day_before():
    sql("INSERT INTO activity (id, day) VALUES ('a', '2026-12-11'), ('b', '2026-12-10')")
    _oura(1, "2026-12-10 23:50:00.000000", "2026-12-11 00:50:00.000000")
    put(workouts=[workout(1, "2026-12-11T00:01:00", 2700)])
    assert _labels() == [] and _labels("2026-12-10") == [("23:50", "Cycling", None)]


def test_a_day_with_very_many_workouts_is_cut_after_sorting():
    sql("INSERT INTO activity (id, day) VALUES ('a', '2026-12-11')")
    put(workouts=[workout(n, f"2026-12-11T{23 - n // 2:02d}:{n % 2 * 30:02d}:00", 60) for n in range(40)])
    assert [t for t, _, _ in _labels()] == sorted(t for t, _, _ in _labels()) and len(_labels()) == app_view.MAX_ITEMS


# --- The steps on the screens --------------------------------------------------------------------------------------

@pytest.fixture
def month(app):
    """Data on every day from 11-20 to 12-22; Oura steps up to 12-10; Health's steps from 11-25, 12-22 unfinished."""
    with database.engine.begin() as conn:
        for i in range(33):
            day = date(2026, 11, 20) + timedelta(days=i)
            conn.execute(text("INSERT INTO activity (id, day, steps) VALUES (:i, :d, :s)"),
                         {"i": f"a{i}", "d": day.isoformat(), "s": 5000 + i if day <= date(2026, 12, 10) else None})
    put(first="2026-11-25", last="2026-12-22", steps=steps(*(9000 + 10 * i for i in range(27)), 1200, first="2026-11-25"))
    insights.invalidate_cache()
    return TestClient(app, headers={"Authorization": "Bearer test-token"})


def _tile(client, day) -> dict:
    res = client.get(f"/api/app/v1/today?day={day}")
    assert res.status_code == 200, res.text
    found = [t for s in res.json()["sections"] if s["kind"] == "tiles" for t in s["items"] if t["label"] == "Steps"]
    assert len(found) == 1
    return found[0]


def test_oura_s_own_steps_stay_as_they_are(month):
    before = _tile(month, "2026-12-10")
    assert (before["id"], before["source"], before["value"], before["note"]) == ("activity.steps", "activity.steps", 5020, None)
    screen = month.get("/api/app/v1/metric/activity.steps?end=2026-12-22").json()
    health.delete()
    insights.invalidate_cache()
    assert _tile(month, "2026-12-10") == before
    assert month.get("/api/app/v1/metric/activity.steps?end=2026-12-22").json() == screen


def test_a_day_without_them_shows_health_s_with_a_history_of_their_own(month):
    tile = _tile(month, "2026-12-21")
    assert (tile["id"], tile["source"], tile["display"], tile["note"]) == (
        "health.steps", "health.steps", "9,260", "From Apple Health")
    assert tile["low"] > 9000 and tile["vs_usual"] != "unknown" and tile["usual"]
    assert all(v is None or v >= 9000 for v in tile["spark"]["v"]) and tile["spark"]["v"][-1] == 9260
    screen = month.get("/api/app/v1/metric/health.steps?end=2026-12-21").json()
    assert (screen["label"], screen["category"], screen["current"]["display"], screen["current"]["note"]) == (
        "Steps (Apple Health)", "activity", "9,260", "From Apple Health")
    assert screen["contributors"] == [] and "Apple Health" in screen["description"]
    assert min(v for v in screen["series"]["v"] if v is not None) == 9000


def test_the_unfinished_day_says_so_far_and_is_not_compared(month):
    tile = _tile(month, "2026-12-22")
    current = month.get("/api/app/v1/metric/health.steps?end=2026-12-22").json()
    for item in (tile, current["current"]):
        assert (item["display"], item["value"], item["note"]) == ("1,200", 1200, "From Apple Health, so far")
        assert item["sentence"] == app_view.SO_FAR_SENTENCE and item["vs_usual"] == "unknown"
        assert item["usual"] is item["low"] is item["high"] is item["baseline"] is item["diff"] is item["good"] is None
    assert tile["spark"]["v"][-1] is current["series"]["v"][-1] is None
    assert current["stats"]["worst"]["value"] >= 9000
    # The next window makes the day whole.
    put(first="2026-12-22", last="2026-12-23", steps=steps(9999, 1, first="2026-12-22"))
    insights.invalidate_cache()
    assert (_tile(month, "2026-12-22")["value"], _tile(month, "2026-12-22")["note"]) == (9999, "From Apple Health")


def test_the_first_unfinished_day_shows_before_there_is_any_history(month):
    health.delete()
    put(first="2026-12-22", last="2026-12-22", steps=steps(1200, first="2026-12-22"))
    insights.invalidate_cache()
    assert _tile(month, "2026-12-22")["display"] == "1,200"


def test_a_missing_day_keeps_the_tile_with_a_dash(month):
    put(first="2026-12-21", last="2026-12-22", steps=[])
    insights.invalidate_cache()
    tile = _tile(month, "2026-12-21")
    assert (tile["value"], tile["display"]) == (None, app_view.DASH)
    screen = month.get("/api/app/v1/metric/health.steps?end=2026-12-21").json()
    assert screen["current"]["value"] is None and screen["current"]["note"] is None


def test_trends_lists_them_beside_oura_s(month):
    groups = {g["category"]: g["metrics"] for g in month.get("/api/app/v1/metrics").json()["groups"]}
    found = {m["id"]: (m["label"], m["day"]) for m in groups["activity"]}
    assert found["health.steps"] == ("Steps (Apple Health)", "2026-12-21")
    assert found["activity.steps"] == ("Steps", "2026-12-10")
    health.delete()
    insights.invalidate_cache()
    assert "health.steps" not in month.get("/api/app/v1/metrics").text


# --- Nothing else changes ------------------------------------------------------------------------------------------

@pytest.fixture
def world(app):
    """Oura nights and scores up to 12-01, then a ring's nights and MET minutes, with everything of ours shown."""
    with database.engine.begin() as conn:
        conn.execute(text("INSERT INTO ring_device (serial, created_at_ms, cutover_utc_ms, cutover_at) "
                          "VALUES ('HEALTH01', 1, 1764619200000, '2026-12-01 20:00:00.000000')"))
        for back in range(40):
            day = date(2026, 12, 1) - timedelta(days=back)
            test_own_scores._insert(conn, test_own_scores._usual(day, "oura"))
            for table in ("sleep", "readiness", "activity"):
                conn.execute(text(f"INSERT INTO {table} (id, day, score) VALUES (:i, :d, :s)"),
                             {"i": f"{table}{back}", "d": day.isoformat(), "s": 70 + back * 7 % 20})
            conn.execute(text("UPDATE activity SET steps = :s WHERE day = :d"), {"s": 6000 + back * 37 % 900, "d": day.isoformat()})
        for i in range(20):
            day = date(2026, 12, 2) + timedelta(days=i)
            test_own_scores._insert(conn, test_own_scores._usual(day, "ring"))
            test_energy._plant(conn, day, [1.0] * 1080 + [5.0] * 45 + [1.0] * 315)
    cli.main(["energy", "set-profile", *test_energy.ARGS])
    cli.main(["energy", "show", *energy.COMPONENTS])
    cli.main(["own-scores", "show", "sleep", "readiness", "activity"])
    insights.invalidate_cache()
    yield
    with config_manager._lock:
        conf = config_manager._load_file(config_manager.config_path)
        for key in (energy.CONFIG_KEY, energy.PROFILE_KEY, "own_scores_shown"):
            conf.pop(key, None)
        config_manager._save_file(config_manager.config_path, conf)


def answers(capsys) -> dict:
    """Every score, score input, insight, own value and the energy check's output, as text."""
    insights.invalidate_cache()
    first, last = date(2026, 10, 23), date(2026, 12, 21)
    days = [first + timedelta(days=i) for i in range((last - first).days + 1)]
    ids = [m for m in metric_catalog.CATALOG if m != "health.steps"]
    out = {"range": metric_catalog.data_range(), "overview": data_api.metrics_overview(),
           "daily": metric_catalog.load_daily(ids, first, last).to_json(),
           "anomalies": insights.anomalies(first, last), "tags": insights.tag_impact(start=first, end=last)}
    for day in days:
        page = data_api.get_day(day.isoformat())
        page.pop("health")
        page["own_energy"] = page["own_energy"] and {**page["own_energy"], "workouts": None}  # those are shown once
        with database.engine.connect() as conn:
            out[f"bouts {day}"] = energy.workouts(conn, day)
        out[f"day {day}"] = page
        out[f"baselines {day}"] = insights.baselines(day, ids, allow_own=True)
        out[f"week {day}"] = insights.weekly_summary(day)
    capsys.readouterr()
    assert energy_check.main(["--db", database.DB_PATH]) == 0
    out["energy check"] = capsys.readouterr().out
    return {k: json.dumps(v, default=str, sort_keys=True) for k, v in out.items()}


def test_no_score_insight_energy_value_or_check_changes(world, capsys, monkeypatch):
    monkeypatch.setattr("backend.src.paths.READ_ONLY", False)  # energy_check sets it; put back afterwards
    before = answers(capsys)
    assert '"own_scores": {' in before["day 2026-12-20"] and "energy-check-1" in before["energy check"]
    put(first="2026-10-23", last="2026-12-21",
        steps=steps(*(9000 + i * 13 for i in range(60)), first="2026-10-23"),
        workouts=[workout(i, f"{date(2026, 10, 23) + timedelta(days=i)}T18:00:00", 2700) for i in range(60)])
    monkeypatch.setattr("backend.src.paths.READ_ONLY", False)
    assert answers(capsys) == before


def test_only_the_screens_read_the_tables():
    """No score, insight, energy or check module names the tables, their module or the metric."""
    from pathlib import Path

    src = Path(health.__file__).parent
    allowed = {"health.py", "models.py", "metric_catalog.py", "data_api.py", "app_view.py", "app_detail.py", "cli.py",
               "api/app_routes.py", "api/ring_routes.py"}
    needles = ("health_steps", "health_workout", "HEALTH_STEPS", "health.steps", "import health")
    found = {str(p.relative_to(src)) for p in src.rglob("*.py") if any(n in p.read_text() for n in needles)}
    assert found <= allowed


# --- Backup, and deletion ------------------------------------------------------------------------------------------

def test_a_backup_holds_the_tables_and_a_restore_brings_them_back(scratch, keys):
    put(steps=steps(MARK, 2, 3), workouts=[workout()])
    source, target = sqlite3.connect(database.DB_PATH), sqlite3.connect(scratch.data / DB_NAME)
    tables = ("health_steps", "health_workout")
    for table in tables:
        target.execute(source.execute("SELECT sql FROM sqlite_master WHERE name = ?", (table,)).fetchone()[0])
        for row in source.execute(f"SELECT * FROM {table}"):
            target.execute(f"INSERT INTO {table} VALUES ({', '.join('?' * len(row))})", row)
    target.commit()
    source.close()
    target.close()
    scratch.good_conf()
    result = scratch.run()
    assert result.returncode == 0, result.stderr
    restored = scratch.root / "restore"
    _restore(keys, scratch.archives()[0], restored)
    conn = sqlite3.connect(restored / DB_NAME)
    assert tuple(conn.execute(f"SELECT * FROM {t} ORDER BY 1").fetchall() for t in tables) == rows()
    conn.close()


def test_the_owner_can_delete_it_all(capsys, monkeypatch):
    r = run(capsys, monkeypatch, "health", "delete")
    assert r.code == 0 and "Nothing from Apple Health is stored." in r.out and r.prompts == 0
    put(steps=steps(MARK, 2, 3), workouts=[workout()])
    r = run(capsys, monkeypatch, "health", "status")
    assert r.out == "Days of steps: 3\nWorkouts:      1\n"
    before = rows()
    for answer in ("", "yes", "Delete"):
        r = run(capsys, monkeypatch, "health", "delete", lines=[answer])
        assert r.code == 1 and "nothing was deleted" in r.err and rows() == before
    r = run(capsys, monkeypatch, "health", "delete", lines=["delete"])
    assert r.code == 0 and "Backups made before now still hold them" in r.out and str(MARK) not in r.out
    assert rows() == ([], [])
