"""
The data API (/api/metrics, /api/metrics/series, /api/day, /api/nights, /api/tags) and the
plain functions behind it, against the synthetic export (no real data) and an empty database.
"""
import json
import re
from datetime import date, timedelta

import pytest
from sqlalchemy import create_engine, text

from backend.src import data_api
from backend.src.metric_catalog import CATALOG, SHARED, load_daily

LOCAL_TS = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$")
DAY = re.compile(r"^\d{4}-\d{2}-\d{2}$")
DAY_METRICS = {
    "night.average_hrv", "night.lowest_heart_rate", "night.total_sleep", "night.deep_sleep", "night.rem_sleep",
    "night.efficiency", "night.latency", "night.bedtime", "readiness.temperature_deviation",
    "night.average_breath", "activity.steps", "activity.active_calories", "stress.stress_high",
}
NIGHT_SUMMARY_KEYS = {
    "total_sleep_s", "deep_s", "rem_s", "light_s", "awake_s", "time_in_bed_s", "efficiency", "latency_s",
    "average_hrv", "average_heart_rate", "lowest_heart_rate", "average_breath", "restless_periods",
}
TAG_KEYS = {"id", "code", "label", "start_time", "end_time"}
NEW_ROUTES = ["/api/metrics", "/api/metrics/series?ids=sleep.score", "/api/day/latest", "/api/nights/latest",
              "/api/tags", "/api/import/report"]


def _ok(client, url):
    res = client.get(url)
    assert res.status_code == 200, res.text
    return res.json()


# --- Empty database (its own engine: the shared test database is left alone) ---


@pytest.fixture
def empty_db(tmp_path, monkeypatch):
    from backend.src.migrations import run_migrations

    engine = create_engine(f"sqlite:///{tmp_path / 'empty.db'}")
    run_migrations(engine)
    monkeypatch.setattr(data_api, "_engine", lambda: engine)
    yield engine
    engine.dispose()


def test_empty_database_gives_empty_results_not_errors(empty_db, client):
    overview = _ok(client, "/api/metrics")
    assert overview["data_range"] is None
    assert len(overview["metrics"]) == len(SHARED)

    series = _ok(client, "/api/metrics/series?ids=sleep.score,activity.steps")
    today = date.today()
    assert series["end"] == today.isoformat()
    assert series["start"] == (today - timedelta(days=89)).isoformat()
    assert all(p["v"] is None for points in series["series"].values() for p in points)
    assert len(series["series"]["sleep.score"]) == 90

    assert _ok(client, "/api/metrics/series?ids=sleep.score&agg=month")["series"]["sleep.score"][0]["v"] is None
    assert _ok(client, "/api/tags") == {"tags": [], "summary": []}
    for url in ("/api/day/latest", "/api/day/2026-01-01", "/api/nights/latest", "/api/nights/2026-01-01"):
        res = client.get(url)
        assert res.status_code == 404, url
        assert res.json()["detail"]


def test_new_routes_require_auth(anon_client):
    for url in NEW_ROUTES:
        assert anon_client.get(url).status_code == 401, url


# --- Input validation ---


@pytest.mark.parametrize("query, fragment", [
    ("", "ids is required"),
    ("ids=", "ids is required"),
    ("ids=sleep.score,nope.metric", "nope.metric"),
    ("ids=" + ",".join(list(CATALOG)[:21]), "at most 20"),
    ("ids=sleep.score&start=2026-13-01", "start"),
    ("ids=sleep.score&end=yesterday", "end"),
    ("ids=sleep.score&start=2026-02-30", "not a real date"),
    ("ids=sleep.score&start=1900-01-01", "between"),
    ("ids=sleep.score&start=2026-11-30&end=2026-11-01", "on or before"),
    ("ids=sleep.score&start=2010-01-01&end=2026-11-30", "at most 3700"),
    ("ids=sleep.score&agg=year", "agg"),
])
def test_series_rejects_bad_input(empty_db, client, query, fragment):
    res = client.get(f"/api/metrics/series?{query}")
    assert res.status_code == 400
    assert fragment in res.json()["detail"]


@pytest.mark.parametrize("url", [
    "/api/day/2026-1-5", "/api/day/20261130", "/api/day/2026-02-30", "/api/day/latestx",
    "/api/nights/not-a-day", "/api/tags?start=2026-99-01", "/api/tags?start=2026-11-30&end=2026-11-01",
])
def test_bad_days_are_400(empty_db, client, url):
    res = client.get(url)
    assert res.status_code == 400
    assert res.json()["detail"]


def test_functions_raise_typed_errors(empty_db):
    with pytest.raises(data_api.InvalidInput):
        data_api.series(["sleep.score"], "2026-01-01", "2025-01-01")
    with pytest.raises(ValueError):  # InvalidInput is a ValueError for direct callers
        data_api.get_day("garbage")
    with pytest.raises(data_api.NotFound):
        data_api.get_night("latest")


# --- Synthetic data ---


def test_metrics_overview(seeded_db, client):
    overview = _ok(client, "/api/metrics")
    assert overview["categories"] == ["sleep", "readiness", "activity", "night", "body", "stress"]
    assert overview["data_range"] == {"first": seeded_db["start"].isoformat(), "last": seeded_db["end"].isoformat()}
    keys = {"id", "label", "unit", "category", "higher_is_better", "decimals", "description", "kind"}
    assert [m["id"] for m in overview["metrics"]] == list(SHARED)
    for m in overview["metrics"]:
        assert set(m) == keys
        assert m["category"] in overview["categories"]


def test_series_defaults_to_the_last_90_days_with_data(seeded_db, client):
    end = seeded_db["end"]
    res = _ok(client, "/api/metrics/series?ids=sleep.score,night.average_hrv")
    assert res["end"] == end.isoformat()
    assert res["start"] == (end - timedelta(days=89)).isoformat()
    assert res["agg"] == "day"
    assert list(res["series"]) == ["sleep.score", "night.average_hrv"]
    expected = load_daily(["sleep.score", "night.average_hrv"], end - timedelta(days=89), end)
    for metric_id, points in res["series"].items():
        assert [p["t"] for p in points] == [d.isoformat() for d in expected.index]
        assert [p["v"] for p in points] == pytest.approx(list(expected[metric_id]))
        assert all(isinstance(p["v"], float) for p in points)


def test_series_beyond_the_data_has_nulls(seeded_db, client):
    end = seeded_db["end"]
    res = _ok(client, f"/api/metrics/series?ids=sleep.score&start={end - timedelta(days=1)}"
                      f"&end={end + timedelta(days=2)}")
    assert [p["v"] is None for p in res["series"]["sleep.score"]] == [False, False, True, True]


def test_series_weekly_and_monthly_means(seeded_db):
    start, end = seeded_db["start"], seeded_db["end"]
    daily = load_daily(["activity.steps"], start, end)["activity.steps"]

    weekly = data_api.series("activity.steps", start, end, "week")
    points = weekly["series"]["activity.steps"]
    assert all(date.fromisoformat(p["t"]).weekday() == 0 for p in points)
    assert points[0]["t"] <= start.isoformat()
    monday = date.fromisoformat(points[3]["t"])
    week = [daily[monday + timedelta(days=i)] for i in range(7)]
    assert points[3]["v"] == pytest.approx(sum(week) / 7, abs=1e-3)

    monthly = data_api.series(["activity.steps"], start, end, agg="month")
    months = [p["t"] for p in monthly["series"]["activity.steps"]]
    assert all(t.endswith("-01") for t in months)
    assert months[-1] == end.replace(day=1).isoformat()
    assert len(months) == len({(d.year, d.month) for d in daily.index})
    # A partial first month is the mean of the days that exist.
    first_days = daily[[d for d in daily.index if (d.year, d.month) == (start.year, start.month)]]
    assert monthly["series"]["activity.steps"][0]["v"] == pytest.approx(first_days.mean(), abs=1e-3)


def test_latest_day(seeded_db, client):
    end = seeded_db["end"]
    day = _ok(client, "/api/day/latest")
    assert set(day) == {"day", "prev_day", "next_day", "scores", "own_scores", "metrics", "night", "tags",
                        "night_tags", "workouts", "resilience"}
    assert day["own_scores"] is None  # no ring interval: the export era has no own scores
    assert day["day"] == end.isoformat()
    assert day["prev_day"] == (end - timedelta(days=1)).isoformat()
    assert day["next_day"] is None

    scores = day["scores"]
    assert set(scores) == {"sleep", "readiness", "activity"}
    for kind in ("sleep", "readiness", "activity"):
        assert isinstance(scores[kind]["score"], int)
        contributors = scores[kind]["contributors"]
        assert contributors and all({"key", "label", "value"} <= set(c) for c in contributors)
        assert all(c["id"] == f"{kind}.{c['key']}" and "(contributor)" not in c["label"] for c in contributors)
    assert isinstance(scores["readiness"]["temperature_deviation"], float)
    assert len(scores["sleep"]["contributors"]) == 7

    assert DAY_METRICS <= set(day["metrics"])
    assert set(day["metrics"]) == set(SHARED)  # never an own id
    assert all(day["metrics"][m] is not None for m in DAY_METRICS)
    assert day["metrics"]["sleep.score"] == scores["sleep"]["score"]

    night = day["night"]
    assert set(night) == {"session_id", "bedtime_start", "bedtime_end", "total_sleep_s", "deep_s", "rem_s",
                          "light_s", "awake_s", "efficiency", "latency_s"}
    assert LOCAL_TS.match(night["bedtime_start"]) and LOCAL_TS.match(night["bedtime_end"])
    assert night["bedtime_end"][:10] == end.isoformat()
    assert night["total_sleep_s"] / 3600 == pytest.approx(day["metrics"]["night.total_sleep"], abs=0.01)
    assert day["resilience"] in {"limited", "adequate", "solid", "strong", "exceptional"}
    assert data_api.get_day(end) == day  # the function returns what the endpoint returns


def test_day_navigation_at_the_edges(seeded_db, client):
    start = seeded_db["start"]
    first = _ok(client, f"/api/day/{start}")
    assert first["prev_day"] is None
    assert first["next_day"] == (start + timedelta(days=1)).isoformat()
    assert client.get(f"/api/day/{start - timedelta(days=1)}").status_code == 404
    assert client.get(f"/api/day/{seeded_db['end'] + timedelta(days=1)}").status_code == 404


def test_day_tags_follow_the_night_convention(seeded_db, client):
    tags = _ok(client, "/api/tags")["tags"]
    alcohol = next(t for t in tags if t["code"] == "tag_generic_alcohol" and t["day"] > seeded_db["start"].isoformat())
    logged = _ok(client, f"/api/day/{alcohol['day']}")
    assert alcohol["id"] in {t["id"] for t in logged["tags"]}
    assert alcohol["id"] not in {t["id"] for t in logged["night_tags"]}
    night = _ok(client, f"/api/day/{alcohol['night_day']}")
    matching = [t for t in night["night_tags"] if t["id"] == alcohol["id"]]
    assert len(matching) == 1
    assert set(matching[0]) == TAG_KEYS
    assert matching[0]["label"] == "Alcohol"
    assert LOCAL_TS.match(matching[0]["start_time"]) and LOCAL_TS.match(matching[0]["end_time"])


def test_day_workouts(seeded_db, client):
    from backend.src.database import engine

    with engine.connect() as conn:
        workout_day = conn.execute(text("SELECT day FROM workout ORDER BY day DESC LIMIT 1")).scalar()
    day = _ok(client, f"/api/day/{workout_day}")
    assert len(day["workouts"]) == 1
    workout = day["workouts"][0]
    assert set(workout) == {"id", "activity", "intensity", "start_time", "end_time", "calories", "distance"}
    assert workout["start_time"] == f"{workout_day}T17:30:00"
    assert workout["intensity"] in {"easy", "moderate", "hard"}
    assert isinstance(workout["calories"], float)


def test_night(seeded_db, client):
    end = seeded_db["end"]
    night = _ok(client, f"/api/nights/{end}")
    assert night["day"] == end.isoformat()
    assert night["next_day"] is None and night["prev_day"] == (end - timedelta(days=1)).isoformat()
    assert _ok(client, "/api/nights/latest") == night
    assert len(night["sessions"]) == 1
    session = night["sessions"][0]
    assert set(session) == {"id", "type", "is_main", "bedtime_start", "bedtime_end", "summary", "hypnogram",
                            "heart_rate", "hrv", "movement"}
    assert session["is_main"] is True and session["type"] == "long_sleep"
    assert set(session["summary"]) == NIGHT_SUMMARY_KEYS

    hypnogram = session["hypnogram"]
    assert {p["stage"] for p in hypnogram} <= {"deep", "light", "rem", "awake"}
    assert hypnogram[0]["t"] == session["bedtime_start"]
    assert len(hypnogram) * 300 == session["summary"]["time_in_bed_s"]
    stage_seconds = {s: 300 * sum(p["stage"] == s for p in hypnogram) for s in ("deep", "rem", "light", "awake")}
    assert stage_seconds["deep"] == session["summary"]["deep_s"]
    assert stage_seconds["rem"] == session["summary"]["rem_s"]

    for key in ("heart_rate", "hrv"):
        points = session[key]
        assert len(points) == len(hypnogram)
        assert all(LOCAL_TS.match(p["t"]) for p in points)
        times = [p["t"] for p in points]
        assert times == sorted(times)
    movement = session["movement"]
    assert len(movement) == 10 * len(hypnogram)
    assert {p["v"] for p in movement} <= {1, 2, 3, 4}
    assert all(LOCAL_TS.match(p["t"]) for p in movement)
    times = [p["t"] for p in movement]
    assert times == sorted(times)


def test_heart_rate_gaps_are_null(seeded_db):
    nulls = 0
    for i in range(10):
        session = data_api.get_night(seeded_db["end"] - timedelta(days=i))["sessions"][0]
        nulls += sum(p["v"] is None for p in session["heart_rate"])
        assert all(p["v"] is None or 30 < p["v"] < 120 for p in session["heart_rate"])
    assert nulls > 0


def test_night_with_nulls_and_several_sessions(seeded_db, client):
    from backend.src.database import engine

    day = seeded_db["end"] - timedelta(days=5)
    with engine.begin() as conn:
        conn.execute(text(
            "INSERT INTO sleep_session (id, day, type, start_time, bedtime_start, movement_30_sec, hr_data) "
            "VALUES ('test-nap', :d, 'late_nap', :t, :t, 'null', :hr)"
        ), {"d": day.isoformat(), "t": f"{day} 14:05:00.000000",
            "hr": json.dumps({"interval": 300.0, "items": [61.5, None], "timestamp": f"{day}T14:05:00-05:00"})})
        conn.execute(text("INSERT INTO sleep_session (id, day, type) VALUES ('test-empty', :d, NULL)"),
                     {"d": day.isoformat()})
    try:
        night = _ok(client, f"/api/nights/{day}")
        ids = [s["id"] for s in night["sessions"]]
        assert ids == [f"syn-sleep-{day}", "test-nap", "test-empty"]  # by start, unknown start last
        assert [s["is_main"] for s in night["sessions"]] == [True, False, False]

        nap, empty = night["sessions"][1], night["sessions"][2]
        assert nap["bedtime_start"] == f"{day}T14:05:00" and nap["bedtime_end"] is None
        assert nap["heart_rate"] == [{"t": f"{day}T14:05:00", "v": 61.5}, {"t": f"{day}T14:10:00", "v": None}]
        assert empty["bedtime_start"] is None and empty["type"] is None
        assert set(empty["summary"]) == NIGHT_SUMMARY_KEYS
        assert all(v is None for v in empty["summary"].values())
        for key in ("hypnogram", "heart_rate", "hrv", "movement"):
            assert empty[key] == []

        # The day view still picks the long sleep as its night.
        assert _ok(client, f"/api/day/{day}")["night"]["session_id"] == f"syn-sleep-{day}"
    finally:
        with engine.begin() as conn:
            conn.execute(text("DELETE FROM sleep_session WHERE id IN ('test-nap', 'test-empty')"))


def test_sequences_tolerate_odd_storage():
    assert data_api._sequence(None) == []
    assert data_api._sequence("not json") == []
    assert data_api._sequence('{"items": [1, 2]}') == []  # no start time
    assert data_api._sequence([{"timestamp": "2026-01-01T23:00:00.000+01:00", "value": 3}, {"value": 1}, 5]) == [
        ("2026-01-01T23:00:00", 3)]
    assert data_api._hypnogram([{"timestamp": "2026-01-01T23:00:00", "value": v} for v in (1, "2", 3.0, 4, 9)],
                               None) == [{"t": "2026-01-01T23:00:00", "stage": s} for s in ("deep", "light", "rem",
                                                                                            "awake")]
    thirty = [{"timestamp": f"2026-01-01T23:{m:02d}:{s:02d}", "value": 2} for m in range(10) for s in (0, 30)]
    assert [p["t"] for p in data_api._hypnogram(None, thirty)] == ["2026-01-01T23:00:00", "2026-01-01T23:05:00"]


def test_tags(seeded_db, client):
    res = _ok(client, "/api/tags")
    tags, summary = res["tags"], res["summary"]
    assert len(tags) > 50
    for t in tags:
        assert set(t) == TAG_KEYS | {"day", "night_day"}
        assert LOCAL_TS.match(t["start_time"]) and DAY.match(t["day"])
        assert t["start_time"][:10] == t["day"]
        # Logged in the evening -> the night (and readiness) of the next day.
        assert date.fromisoformat(t["night_day"]) == date.fromisoformat(t["day"]) + timedelta(days=1)
    assert [t["start_time"] for t in tags] == sorted(t["start_time"] for t in tags)

    assert sum(s["count"] for s in summary) == len(tags)
    assert [s["count"] for s in summary] == sorted((s["count"] for s in summary), reverse=True)
    alcohol = next(s for s in summary if s["code"] == "tag_generic_alcohol")
    assert set(alcohol) == {"code", "label", "count", "first", "last"}
    assert alcohol["label"] == "Alcohol"
    days = sorted(t["day"] for t in tags if t["code"] == "tag_generic_alcohol")
    assert (alcohol["first"], alcohol["last"], alcohol["count"]) == (days[0], days[-1], len(days))

    end = seeded_db["end"]
    window = _ok(client, f"/api/tags?start={end - timedelta(days=13)}&end={end}")["tags"]
    assert window and all(t["day"] >= (end - timedelta(days=13)).isoformat() for t in window)
    assert len(window) < len(tags)
    assert _ok(client, "/api/tags?start=2030-01-01") == {"tags": [], "summary": []}
