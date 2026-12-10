"""Insights edge cases: an empty database, constant series, too little data."""
from datetime import date, datetime, timedelta

import pytest
from sqlalchemy import text

from backend.src import insights

_TABLES = ("sleep", "readiness", "activity", "sleep_session", "tag")
END = date(2026, 3, 30)
EMPTY_ANOMALIES = {"anomalies": [], "events": [], "counts": {"total": 0, "explained": 0, "unexplained": 0}}
DAYS = 30
START = END - timedelta(days=DAYS - 1)


def _clear():
    from backend.src.database import engine

    with engine.begin() as conn:
        for table in _TABLES:
            conn.execute(text(f"DELETE FROM {table}"))


@pytest.fixture
def empty_db(app):
    _clear()
    yield
    _clear()


@pytest.fixture
def tiny_db(app):
    """
    30 days: a constant sleep score, steps and activity score rising together (rho = 1),
    readiness cycling weekly; Sauna logged on 3 evenings, Caffeine on 2. Made for each test, as `empty_db`
    empties these tables and under xdist an empty-database test may run between two of these.
    """
    from backend.src.database import SessionLocal
    from backend.src.models import Activity, Readiness, Sleep, Tag

    _clear()
    with SessionLocal() as db:
        for i in range(DAYS):
            d = START + timedelta(days=i)
            db.add(Sleep(id=f"s{i}", day=d, score=80))
            db.add(Readiness(id=f"r{i}", day=d, score=70 + i % 7, temperature_deviation=0.0))
            db.add(Activity(id=f"a{i}", day=d, score=60 + i, steps=5000 + 100 * i))
        for k, offset in enumerate((3, 10, 17)):
            evening = datetime.combine(START + timedelta(days=offset), datetime.min.time()) + timedelta(hours=20)
            db.add(Tag(id=f"sauna{k}", start_time=evening, end_time=evening + timedelta(hours=1),
                       tag_type_code="tag_generic_sauna"))
        for k, offset in enumerate((5, 12)):
            evening = datetime.combine(START + timedelta(days=offset), datetime.min.time()) + timedelta(hours=19)
            db.add(Tag(id=f"coffee{k}", start_time=evening, end_time=evening, tag_type_code="tag_generic_caffeine"))
        db.commit()
    yield
    _clear()


# --- Empty database ------------------------------------------------------------------------------

def test_empty_database_gives_empty_results(empty_db):
    assert insights.baselines() == {"day": None, "window_days": 28, "metrics": []}
    assert insights.baseline_series("sleep.score")["points"] == []
    assert insights.anomalies() == EMPTY_ANOMALIES
    assert insights.correlations("sleep.score") == {"target": "sleep.score", "lag": 0, "n_days": 0, "results": []}
    pair = insights.correlation("activity.steps", "activity.score")
    assert pair["rho"] is None and pair["points"] == [] and pair["bins"] == []
    assert insights.tag_impact() == {"tags": []}
    compare = insights.compare()
    assert compare["metrics"] == [] and compare["series"] == {} and compare["a"]["days"] == 7
    summary = insights.weekly_summary()
    assert summary["week_end"] is None and summary["sentences"] == [] and summary["headline"]


@pytest.mark.parametrize("url", [
    "/api/insights/baselines", "/api/insights/baseline-series?id=sleep.score", "/api/insights/anomalies",
    "/api/insights/correlations?target=sleep.score", "/api/insights/correlation?x=sleep.score&y=activity.score",
    "/api/insights/tags", "/api/insights/compare", "/api/insights/summary",
    "/api/insights/summary?week_end=2026-01-07", "/api/insights/baselines?day=2026-01-07",
])
def test_empty_database_endpoints(client, empty_db, url):
    response = client.get(url)
    assert response.status_code == 200, response.text


def test_invalid_params_on_empty_database(client, empty_db):
    assert client.get("/api/insights/correlations?target=nope").status_code == 400
    assert client.get("/api/insights/baselines?day=2026-02-30").status_code == 400


# --- Constant series and too little data ---------------------------------------------------------

def test_constant_series_has_zero_z(tiny_db):
    result = insights.baselines(END, ids=["sleep.score", "readiness.temperature_deviation"])
    for m in result["metrics"]:
        assert m["n"] == 28 and m["value"] == m["baseline"]
        assert m["z"] == 0 and m["status"] == "normal" and m["good"] is None


def test_too_little_history_is_unknown(tiny_db):
    result = insights.baselines(START + timedelta(days=4), ids=["readiness.score", "night.average_hrv"])
    readiness, hrv = result["metrics"]
    assert readiness["value"] is not None and readiness["n"] == 4
    assert readiness["status"] == "unknown" and readiness["z"] is None and readiness["baseline"] is None
    assert hrv["value"] is None and hrv["n"] == 0 and hrv["status"] == "unknown"


def test_constant_metric_left_out_of_correlations(tiny_db):
    result = insights.correlations("activity.score", START, END)
    ids = {r["id"]: r for r in result["results"]}
    assert ids["activity.steps"]["rho"] == 1.0 and ids["activity.steps"]["n"] == DAYS
    assert "sleep.score" not in ids  # constant: no correlation can be computed
    assert "readiness.temperature_deviation" not in ids
    assert "night.average_hrv" not in ids  # no data at all


def test_too_few_pairs_for_a_correlation(tiny_db):
    short_end = START + timedelta(days=18)  # 19 days < 20
    assert insights.correlations("activity.score", START, short_end)["results"] == []
    pair = insights.correlation("activity.steps", "activity.score", START, short_end)
    assert pair["n"] == 19 and len(pair["points"]) == 19
    assert pair["rho"] is None and pair["slope"] is None and pair["p"] is None
    assert len(pair["bins"]) == 5  # descriptive quintiles still shown


def test_tags_need_three_occurrences(tiny_db):
    result = insights.tag_impact(START, END)
    codes = [t["code"] for t in result["tags"]]
    assert codes == ["tag_generic_sauna"]  # caffeine was logged only twice
    sauna = result["tags"][0]
    assert sauna["count"] == 3 and sauna["label"] == "Sauna" and sauna["excluded_days"] == 0
    # All three sauna days fall on the same weekday, which occurs only once more in the window:
    # too few same-weekday days to compare against, so no effect is claimed.
    assert sauna["effects"] == []


def test_tags_without_weekday_matching(tiny_db, monkeypatch):
    from backend.src.insights import constants

    monkeypatch.setattr(constants, "TAG_STRATIFY_BY_WEEKDAY", False)
    insights.invalidate_cache()
    try:
        sauna = insights.tag_impact(START, END)["tags"][0]
        steps = next(e for e in sauna["effects"] if e["id"] == "activity.steps")
        assert steps["n_with"] == 3 and steps["n_without"] == DAYS - 3
        assert steps["diff"] == steps["raw_diff"]
        constant = next(e for e in sauna["effects"] if e["id"] == "sleep.score")
        assert constant["diff"] == 0 and constant["effect_size"] is None and constant["confidence"] == "low"
    finally:
        insights.invalidate_cache()


def test_summary_without_baselines(tiny_db):
    summary = insights.weekly_summary(START + timedelta(days=6))
    assert summary["headline"].startswith("Here's your week")
    assert "Your sleep score averaged 80." in summary["sentences"]
    later = insights.weekly_summary(END)
    assert "Your sleep score averaged 80, close to your usual 80." in later["sentences"]


def test_window_outside_data(tiny_db):
    future = insights.anomalies(END + timedelta(days=100), END + timedelta(days=130))
    assert future == EMPTY_ANOMALIES
    series = insights.baseline_series("sleep.score", END + timedelta(days=1), END + timedelta(days=3))
    assert [p["v"] for p in series["points"]] == [None, None, None]
    assert series["points"][0]["baseline"] == 80  # the 28 days before still exist
    assert insights.weekly_summary(END + timedelta(days=60))["headline"] == "No data for this week."


def test_python_api_accepts_strings_and_lists(tiny_db):
    a = insights.compare(START.isoformat(), (START + timedelta(days=9)).isoformat(), ids="activity.steps")
    b = insights.compare(START, START + timedelta(days=9), ids=["activity.steps"])
    assert a == b and a["b"]["end"] == (START - timedelta(days=1)).isoformat()
    with pytest.raises(insights.InsightsError):
        insights.correlations("sleep.score", lag=3)
    with pytest.raises(ValueError):
        insights.baselines(ids=["unknown.metric"])
