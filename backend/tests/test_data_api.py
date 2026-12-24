"""
The data API's plain functions (metrics_overview, get_day, get_night; the phone's /api/app/v1 screens build on
them), against the synthetic export (no real data) and an empty database.
"""
import json
import re
from datetime import timedelta

import pytest
from sqlalchemy import create_engine, text

from backend.src import data_api
from backend.src.metric_catalog import SHARED, load_tag_events

LOCAL_TS = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$")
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


# --- Empty database (its own engine: the shared test database is left alone) ---


@pytest.fixture
def empty_db(tmp_path, monkeypatch):
    from backend.src.migrations import run_migrations

    engine = create_engine(f"sqlite:///{tmp_path / 'empty.db'}")
    run_migrations(engine)
    monkeypatch.setattr(data_api, "_engine", lambda: engine)
    yield engine
    engine.dispose()


def test_empty_database_gives_empty_results_not_errors(empty_db):
    overview = data_api.metrics_overview()
    assert overview["data_range"] is None
    assert len(overview["metrics"]) == len(SHARED)

    for fn, day in ((data_api.get_day, "latest"), (data_api.get_day, "2026-01-01"),
                    (data_api.get_night, "latest"), (data_api.get_night, "2026-01-01")):
        with pytest.raises(data_api.NotFound) as raised:
            fn(day)
        assert str(raised.value), (fn, day)


# --- Input validation ---


@pytest.mark.parametrize("fn, day", [
    (data_api.get_day, "2026-1-5"), (data_api.get_day, "20261130"), (data_api.get_day, "2026-02-30"),
    (data_api.get_day, "latestx"), (data_api.get_night, "not-a-day"),
])
def test_bad_days_are_invalid_input(empty_db, fn, day):
    with pytest.raises(data_api.InvalidInput) as raised:
        fn(day)
    assert raised.value.status_code == 400 and str(raised.value)


def test_functions_raise_typed_errors(empty_db):
    with pytest.raises(ValueError):  # InvalidInput is a ValueError for direct callers
        data_api.get_day("garbage")
    with pytest.raises(data_api.NotFound):
        data_api.get_night("latest")


# --- Synthetic data ---


def test_metrics_overview(seeded_db):
    overview = data_api.metrics_overview()
    assert overview["categories"] == ["sleep", "readiness", "activity", "night", "body", "stress"]
    assert overview["data_range"] == {"first": seeded_db["start"].isoformat(), "last": seeded_db["end"].isoformat()}
    keys = {"id", "label", "unit", "category", "higher_is_better", "decimals", "description", "kind"}
    assert [m["id"] for m in overview["metrics"]] == list(SHARED)
    for m in overview["metrics"]:
        assert set(m) == keys
        assert m["category"] in overview["categories"]


def test_latest_day(seeded_db):
    end = seeded_db["end"]
    day = data_api.get_day("latest")
    assert set(day) == {"day", "prev_day", "next_day", "scores", "own_scores", "own_energy", "health", "metrics", "night",
                        "tags", "night_tags", "workouts", "resilience"}
    assert day["health"] is None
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
    assert data_api.get_day(end) == day  # a date and "latest" give the same answer


def test_day_navigation_at_the_edges(seeded_db):
    start = seeded_db["start"]
    first = data_api.get_day(start.isoformat())
    assert first["prev_day"] is None
    assert first["next_day"] == (start + timedelta(days=1)).isoformat()
    for day in (start - timedelta(days=1), seeded_db["end"] + timedelta(days=1)):
        with pytest.raises(data_api.NotFound):
            data_api.get_day(day.isoformat())


def test_day_tags_follow_the_night_convention(seeded_db):
    tags = load_tag_events(seeded_db["start"] + timedelta(days=1), seeded_db["end"])
    alcohol = next(t for t in tags.itertuples() if t.code == "tag_generic_alcohol")
    # Logged in the evening -> the night (and readiness) of the next day.
    assert alcohol.night_day == alcohol.day + timedelta(days=1)
    logged = data_api.get_day(alcohol.day.isoformat())
    assert alcohol.id in {t["id"] for t in logged["tags"]}
    assert alcohol.id not in {t["id"] for t in logged["night_tags"]}
    night = data_api.get_day(alcohol.night_day.isoformat())
    matching = [t for t in night["night_tags"] if t["id"] == alcohol.id]
    assert len(matching) == 1
    assert set(matching[0]) == TAG_KEYS
    assert matching[0]["label"] == "Alcohol"
    assert LOCAL_TS.match(matching[0]["start_time"]) and LOCAL_TS.match(matching[0]["end_time"])


def test_day_workouts(seeded_db):
    from backend.src.database import engine

    with engine.connect() as conn:
        workout_day = conn.execute(text("SELECT day FROM workout ORDER BY day DESC LIMIT 1")).scalar()
    day = data_api.get_day(str(workout_day))
    assert len(day["workouts"]) == 1
    workout = day["workouts"][0]
    assert set(workout) == {"id", "activity", "intensity", "start_time", "end_time", "calories", "distance"}
    assert workout["start_time"] == f"{workout_day}T17:30:00"
    assert workout["intensity"] in {"easy", "moderate", "hard"}
    assert isinstance(workout["calories"], float)


def test_night(seeded_db):
    end = seeded_db["end"]
    night = data_api.get_night(end.isoformat())
    assert night["day"] == end.isoformat()
    assert night["next_day"] is None and night["prev_day"] == (end - timedelta(days=1)).isoformat()
    assert data_api.get_night("latest") == night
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


def test_night_with_nulls_and_several_sessions(seeded_db):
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
        night = data_api.get_night(day.isoformat())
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
        assert data_api.get_day(day.isoformat())["night"]["session_id"] == f"syn-sleep-{day}"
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
