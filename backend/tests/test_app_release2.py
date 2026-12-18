"""
Release 2 of /api/app/v1 (backend/src/app_detail.py, api/app_routes.py): /night, /metric, /week and /metrics,
on the four synthetic databases of test_app_today.py (empty, export-only, ring-only and mixed).

The key sets and the validators below are the contract the app decodes. Every body passes its validator and
the size cap; the bodies are kept in fixtures/app_v1/release2/{night,metric,week,metrics}_*.captured.json for the
phone's decoding tests. After a deliberate change, rewrite them with APP_V1_WRITE_FIXTURES=1.
"""
import json
import random
import re
from datetime import date, datetime, timedelta
from pathlib import Path

import pytest
from fastapi.responses import JSONResponse
from fastapi.testclient import TestClient
from sqlalchemy import text

from backend.src import app_detail, app_view, data_api, insights
from backend.src.api import app_routes
from backend.src.metric_catalog import CATALOG, SHARED

from conftest import _empty_data_tables, _ring_env_context, _seed_test_database
from test_app_today import (ALL_KINDS_DAY, ERROR_KEYS, EVENT_KEYS, ITEM_KEYS, RING_FIRST, RING_LAST,
                            WHERE, WRITE, _assert_error, _check_item, _number, _plant_ring)

FIXTURES = Path(__file__).parent / "fixtures" / "app_v1" / "release2"  # beside Today's, which the app lists by name
REPO = Path(__file__).resolve().parents[2]
V1 = "/api/app/v1"
MAX_BYTES = 40 * 1024
EXPORT_LAST = "2026-11-30"
MIXED_RING_DAY = "2026-12-10"

# --- the contract: key sets ----------------------------------------------------------------------------

USUAL_KEYS = ITEM_KEYS | {"vs_usual", "sentence", "diff", "baseline", "low", "high", "usual", "good", "note"}
DAILY_SERIES_KEYS = {"id", "start", "end", "v", "low", "high"}
NIGHT_SERIES_KEYS = {"start", "t", "v"}
STAGES_KEYS = {"start", "t", "stage"}
STAGES = {"deep", "light", "rem", "awake"}

NIGHT_KEYS = {"contract", "day", "prev_day", "next_day", "sessions", "session", "schedule"}
SESSION_ROW_KEYS = {"index", "type", "label", "is_main", "bedtime_start", "bedtime_end"}
SESSION_KEYS = {"index", "type", "is_main", "source", "bedtime_start", "bedtime_end", "score", "totals",
                "heart_rate", "hrv", "stages"}
SCHEDULE_KEYS = USUAL_KEYS | {"series"}

METRIC_KEYS = {"contract", "id", "label", "category", "description", "higher_is_better", "end", "days", "current",
               "series", "stats", "contributors"}
STATS_KEYS = {"best", "worst", "average", "count"}
DAY_VALUE_KEYS = {"day", "value", "display"}
AVERAGE_KEYS = {"value", "display"}
CONTRIBUTOR_KEYS = {"id", "label", "value", "display"}

WEEK_KEYS = {"contract", "week_start", "week_end", "prev_week_end", "next_week_end", "headline", "sentences",
             "highlights", "events", "anomalies"}
HIGHLIGHT_KEYS = {"kind", "text", "day", "id"}
ANOMALY_KEYS = ITEM_KEYS | {"day", "baseline", "usual", "z", "direction", "good", "reasons"}

METRICS_KEYS = {"contract", "day", "groups"}
GROUP_KEYS = {"category", "label", "metrics"}
CHIP_KEYS = ITEM_KEYS | {"day", "vs_usual", "good"}


# --- the validators ------------------------------------------------------------------------------------

def _day(v, nullable=True):
    assert (v is None and nullable) or date.fromisoformat(v), v


def _local(v):
    assert v is None or datetime.fromisoformat(v), v


def _check_usual(item, keys=USUAL_KEYS):
    _check_item(item, keys)
    assert item["vs_usual"] in WHERE
    for key in ("baseline", "low", "high"):
        assert _number(item[key])
        if item["value_kind"] == "time_of_day" and item[key] is not None:
            assert 0 <= item[key] < 24
    assert (item["low"] is None) == (item["usual"] is None)
    assert item["note"] in (None, "est.")
    assert item["sentence"] is None or isinstance(item["sentence"], str)


def _check_daily(series, mid=None):
    assert set(series) == DAILY_SERIES_KEYS
    assert mid is None or series["id"] == mid
    n = (date.fromisoformat(series["end"]) - date.fromisoformat(series["start"])).days + 1
    assert len(series["v"]) == len(series["low"]) == len(series["high"]) == n <= app_view.MAX_POINTS
    assert all(map(_number, series["v"] + series["low"] + series["high"]))
    if app_view.value_kind(series["id"]) == "time_of_day":
        assert all(0 <= x < 48 for x in series["v"] + series["low"] + series["high"] if x is not None)


def _check_night_series(series, keys=NIGHT_SERIES_KEYS, field="v"):
    if series is None:
        return
    assert set(series) == keys
    _local(series["start"])
    assert len(series["t"]) == len(series[field]) <= app_view.MAX_POINTS
    assert series["t"] == sorted(series["t"]) and all(isinstance(t, int) and t >= 0 for t in series["t"])
    if field == "v":
        assert all(map(_number, series["v"])) and any(v is not None for v in series["v"])
    else:
        assert set(series["stage"]) <= STAGES


def validate_night(body):
    assert set(body) == NIGHT_KEYS and body["contract"] == 1
    for key in ("day", "prev_day", "next_day"):
        _day(body[key], key != "day")
    assert 1 <= len(body["sessions"]) <= app_detail.MAX_SESSIONS
    for i, row in enumerate(body["sessions"]):
        assert set(row) == SESSION_ROW_KEYS and row["index"] == i and isinstance(row["label"], str)
        _local(row["bedtime_start"])
        _local(row["bedtime_end"])
    s = body["session"]
    assert set(s) == SESSION_KEYS and s["source"] in ("ring", "export")
    assert body["sessions"][s["index"]]["is_main"] == s["is_main"]
    assert s["score"] is None or (_check_usual(s["score"]) or s["score"]["id"] == "sleep.score")
    ids = [mid for mid, _, _ in app_detail.SLEEP_TOTALS]
    assert [t["id"] for t in s["totals"]] == [mid for mid in ids if mid in {t["id"] for t in s["totals"]}]
    for t in s["totals"]:
        _check_usual(t)
        assert t["value"] is not None
        if not s["is_main"]:
            assert t["vs_usual"] == "unknown" and t["baseline"] is None
    _check_night_series(s["heart_rate"])
    _check_night_series(s["hrv"])
    _check_night_series(s["stages"], STAGES_KEYS, "stage")
    if s["is_main"]:
        assert [x["id"] for x in body["schedule"]] == ["night.bedtime", "night.wake_time"]
    else:
        assert body["schedule"] == []
    for x in body["schedule"]:
        _check_usual(x, SCHEDULE_KEYS)
        _check_daily(x["series"], x["id"])
        assert len(x["series"]["v"]) == app_detail.SCHEDULE_DAYS and x["series"]["end"] == body["day"]
    assert "movement" not in json.dumps(body)


def validate_metric(body):
    assert set(body) == METRIC_KEYS and body["contract"] == 1
    assert body["id"] in CATALOG and body["days"] in (30, 90, 365)
    _day(body["end"], False)
    _check_usual(body["current"])
    assert body["current"]["id"] == body["id"]
    _check_daily(body["series"], body["id"])
    assert len(body["series"]["v"]) == body["days"] and body["series"]["end"] == body["end"]
    stats = body["stats"]
    assert set(stats) == STATS_KEYS and stats["count"] == sum(v is not None for v in body["series"]["v"])
    for key in ("best", "worst"):
        assert stats[key] is None or set(stats[key]) == DAY_VALUE_KEYS
        if body["higher_is_better"] is None or stats["count"] == 0:
            assert stats[key] is None
    assert stats["average"] is None or set(stats["average"]) == AVERAGE_KEYS
    assert (stats["average"] is None) == (stats["count"] == 0)
    assert len(body["contributors"]) <= 20
    for c in body["contributors"]:
        assert set(c) == CONTRIBUTOR_KEYS and _number(c["value"])


def validate_week(body):
    assert set(body) == WEEK_KEYS and body["contract"] == 1
    _day(body["week_start"], False)
    _day(body["week_end"], False)
    for key in ("prev_week_end", "next_week_end"):
        _day(body[key])
    assert isinstance(body["headline"], str) and body["headline"]
    assert len(body["sentences"]) <= app_detail.WEEK_SENTENCES and all(isinstance(s, str) for s in body["sentences"])
    assert len(body["highlights"]) <= app_detail.WEEK_HIGHLIGHTS
    for h in body["highlights"]:
        assert set(h) == HIGHLIGHT_KEYS and isinstance(h["text"], str) and (h["id"] is None or h["id"] in CATALOG)
    assert len(body["events"]) <= app_detail.WEEK_EVENTS
    for e in body["events"]:
        assert set(e) == EVENT_KEYS
    assert len(body["anomalies"]) <= 20
    for a in body["anomalies"]:
        _check_item(a, ANOMALY_KEYS)
        assert a["id"] in CATALOG and len(a["reasons"]) <= app_detail.WEEK_REASONS
        assert (a["baseline"] is None) == (a["usual"] is None)


def validate_metrics(body):
    assert set(body) == METRICS_KEYS and body["contract"] == 1
    _day(body["day"], False)
    assert [g["category"] for g in body["groups"]] == [c for c in data_api.CATEGORIES
                                                       if c in {g["category"] for g in body["groups"]}]
    seen = []
    for g in body["groups"]:
        assert set(g) == GROUP_KEYS and g["metrics"]
        for m in g["metrics"]:
            _check_item(m, CHIP_KEYS)
            assert m["vs_usual"] in WHERE and CATALOG[m["id"]].category == g["category"]
            assert m["day"] <= body["day"]
            seen.append(m["id"])
    assert len(seen) == len(set(seen))


VALIDATORS = {"night": validate_night, "metric": validate_metric, "week": validate_week,
              "metrics": validate_metrics}


# --- the four databases --------------------------------------------------------------------------------

QUERIES = {
    "empty": ["/night/latest", "/metric/night.average_hrv", "/week", "/metrics"],
    "ring_only": ["/night/latest", f"/night/{RING_FIRST}", "/metric/night.average_hrv?days=90",
                  "/metric/night.bedtime", "/metric/sleep.score", "/week", f"/week?week_end={RING_FIRST}",
                  "/metrics"],
    "mixed": ["/night/latest", f"/night/{MIXED_RING_DAY}", f"/night/{EXPORT_LAST}",
              f"/metric/night.average_hrv?end={MIXED_RING_DAY}&days=90", "/metric/sleep.score?days=365",
              "/week", f"/week?week_end={MIXED_RING_DAY}", "/metrics"],
    "export_only": ["/night/latest", f"/night/{ALL_KINDS_DAY}", f"/night/{ALL_KINDS_DAY}?session=0",
                    f"/metric/sleep.score?end={EXPORT_LAST}", "/metric/readiness.score?days=365",
                    "/metric/night.bedtime?days=90", "/metric/readiness.temperature_deviation",
                    f"/week?week_end={ALL_KINDS_DAY}", "/week", "/metrics"],
}
CAPTURED = {
    "night": {"empty": "/night/latest", "export_only": f"/night/{ALL_KINDS_DAY}", "ring_only": "/night/latest",
              "mixed": f"/night/{MIXED_RING_DAY}"},
    "metric": {"empty": "/metric/night.average_hrv", "export_only": f"/metric/sleep.score?end={EXPORT_LAST}",
               "ring_only": "/metric/night.average_hrv?days=90",
               "mixed": f"/metric/night.average_hrv?end={MIXED_RING_DAY}&days=90"},
    "week": {"empty": "/week", "export_only": f"/week?week_end={ALL_KINDS_DAY}", "ring_only": "/week",
             "mixed": f"/week?week_end={MIXED_RING_DAY}"},
    "metrics": {db: "/metrics" for db in ("empty", "export_only", "ring_only", "mixed")},
}


def _plant_ring_detail():
    """Per-minute heart rate and HRV on every ring night, the way ring/derive.py stores them, with a 40-minute gap."""
    from backend.src.database import engine

    with engine.begin() as conn:
        rows = conn.execute(text("SELECT id, start_time, end_time FROM sleep_session WHERE id LIKE 'ring-%'")).all()
        for sid, start, end in rows:
            t, last, hr, hrv = datetime.fromisoformat(str(start)), datetime.fromisoformat(str(end)), [], []
            while t < last:
                if not (t - datetime.fromisoformat(str(start))).total_seconds() // 60 in range(120, 160):
                    stamp = t.strftime("%Y-%m-%dT%H:%M:%S")
                    hr.append({"timestamp": stamp, "value": 50 + t.minute % 9})
                    hrv.append({"timestamp": stamp, "value": 40 + t.minute % 23})
                t += timedelta(minutes=1)
            conn.execute(text("UPDATE sleep_session SET hr_data = :hr, hrv_data = :hrv WHERE id = :id"),
                         {"hr": json.dumps(hr), "hrv": json.dumps(hrv), "id": sid})


def _endpoint(query):
    return query.split("?")[0].split("/")[1]


@pytest.fixture(scope="module")
def bodies(app, tmp_path_factory):
    """{(database, query): (status, body, bytes)} on the four databases in turn."""
    client = TestClient(app, headers={"Authorization": "Bearer test-token"})
    out = {}

    def capture(name):
        insights.invalidate_cache()
        for q in QUERIES[name]:
            res = client.get(V1 + q, follow_redirects=False)
            out[(name, q)] = (res.status_code, res.json(), len(res.content))

    try:
        with _ring_env_context():
            _empty_data_tables()
            capture("empty")
            _plant_ring(random.Random(5))
            _plant_ring_detail()
            capture("ring_only")
            _seed_test_database(tmp_path_factory.mktemp("export"))
            capture("mixed")
        capture("export_only")  # leaving the ring context removed the ring rows
    finally:
        _empty_data_tables()
        insights.invalidate_cache()
    return out


def test_every_body_passes_its_validator_and_the_size_cap(bodies):
    seen = set()
    for (name, query), (status, body, size) in bodies.items():
        assert size <= MAX_BYTES, (name, query, size)
        if name == "empty":
            assert (status, body) == (404, {"detail": "No data for this day.", "code": "no_data"}), query
            continue
        assert status == 200, (name, query, body)
        VALIDATORS[_endpoint(query)](body)
        seen.add((name, _endpoint(query)))
    assert seen == {(db, e) for db in ("export_only", "ring_only", "mixed") for e in VALIDATORS}


def test_the_captured_fixtures_are_the_bodies(bodies):
    for endpoint, by_db in CAPTURED.items():
        for db, query in by_db.items():
            path = FIXTURES / f"{endpoint}_{db}.captured.json"
            status, body, _ = bodies[(db, query)]
            if WRITE:
                path.write_text(json.dumps(body, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")
            assert json.loads(path.read_text(encoding="utf-8")) == body, f"{path.name} is out of date"
            if status == 200:
                VALIDATORS[endpoint](body)
            else:
                assert set(body) == ERROR_KEYS


# --- what each screen shows, per database ---------------------------------------------------------------

def test_an_export_night_has_stages_and_heart_rate_and_no_estimates(bodies):
    body = bodies[("export_only", f"/night/{ALL_KINDS_DAY}")][1]
    s = body["session"]
    assert s["source"] == "export" and s["stages"] and s["heart_rate"] and s["is_main"]
    assert all(t["note"] is None for t in s["totals"])
    assert {t["id"] for t in s["totals"]} >= {"night.deep_sleep", "night.rem_sleep", "night.average_breath"}
    assert s["score"]["id"] == "sleep.score" and s["score"]["value"] is not None
    assert bodies[("export_only", f"/night/{ALL_KINDS_DAY}?session=0")][0] == 200


def test_a_ring_night_has_no_stages_and_labels_its_estimates(bodies):
    body = bodies[("ring_only", "/night/latest")][1]
    s = body["session"]
    assert body["day"] == RING_LAST.isoformat() and s["source"] == "ring" and s["stages"] is None
    assert s["score"] is None
    hr = s["heart_rate"]
    assert len(hr["t"]) <= 201 and hr["v"].count(None) == 1  # ~460 per-minute points bucketed; the gap kept
    notes = {t["id"]: t["note"] for t in s["totals"]}
    assert notes["night.total_sleep"] == "est." and notes["night.average_hrv"] is None
    assert "night.deep_sleep" not in notes
    bedtime = body["schedule"][0]
    assert bedtime["value_kind"] == "time_of_day" and 0 <= bedtime["value"] < 24
    assert all(v is None or 18 <= v < 42 for v in bedtime["series"]["v"])  # continuous across midnight


def test_a_mixed_night_and_the_boundary(bodies):
    ring = bodies[("mixed", f"/night/{MIXED_RING_DAY}")][1]
    assert ring["session"]["source"] == "ring"
    export = bodies[("mixed", f"/night/{EXPORT_LAST}")][1]
    assert export["session"]["source"] == "export" and export["next_day"] == RING_FIRST.isoformat()


def test_metric_detail(bodies):
    score = bodies[("export_only", f"/metric/sleep.score?end={EXPORT_LAST}")][1]
    assert score["end"] == EXPORT_LAST and score["contributors"] and score["stats"]["best"]["value"] >= \
        score["stats"]["worst"]["value"]
    assert score["current"]["sentence"]
    year = bodies[("export_only", "/metric/readiness.score?days=365")][1]
    assert len(year["series"]["v"]) == 365
    bedtime = bodies[("export_only", "/metric/night.bedtime?days=90")][1]
    assert bedtime["stats"]["best"] is None and bedtime["stats"]["average"] is not None
    assert 0 <= bedtime["stats"]["average"]["value"] < 24
    ring = bodies[("ring_only", "/metric/sleep.score")][1]
    assert ring["stats"]["count"] == 0 and ring["contributors"] == []  # no Oura scores on ring days


def test_week(bodies):
    week = bodies[("export_only", f"/week?week_end={ALL_KINDS_DAY}")][1]
    assert week["week_end"] == ALL_KINDS_DAY and week["prev_week_end"] and week["next_week_end"]
    latest = bodies[("export_only", "/week")][1]
    assert latest["week_end"] == EXPORT_LAST and latest["next_week_end"] is None
    first = bodies[("ring_only", f"/week?week_end={RING_FIRST}")][1]
    assert first["prev_week_end"] is None


def test_metrics_lists_only_what_has_data(bodies):
    ring = bodies[("ring_only", "/metrics")][1]
    ids = {m["id"] for g in ring["groups"] for m in g["metrics"]}
    assert "night.average_hrv" in ids and "sleep.score" not in ids and "activity.steps" not in ids
    export = bodies[("export_only", "/metrics")][1]
    assert {g["category"] for g in export["groups"]} >= {"sleep", "readiness", "activity", "night"}


def test_the_sleep_ids_match_the_web_apps():
    """app_detail.SLEEP_TOTALS and SLEEP_BASELINE_IDS were ported from frontend sleep/ids.ts."""
    source = (REPO / "frontend/src/components/sleep/ids.ts").read_text(encoding="utf-8")
    tiles = source[source.index("SLEEP_TILES"):source.index("SLEEP_BASELINE_IDS")]
    assert re.findall(r"id: '([a-z_.]+)'", tiles) == [mid for mid, _, _ in app_detail.SLEEP_TOTALS]
    head = re.search(r"SLEEP_BASELINE_IDS = \[([^\]]*)\]", source).group(1)
    assert re.findall(r"'([a-z_.]+)'", head) == list(app_detail.SLEEP_BASELINE_IDS[:3])


# --- the routes: fixed errors that echo nothing --------------------------------------------------------

@pytest.fixture
def owner(app):
    return TestClient(app, headers={"Authorization": "Bearer test-token"})


def test_the_error_table():
    assert {code: status for code, (status, _) in app_routes.ERRORS.items()} == {
        "bad_day": 400, "bad_query": 400, "no_data": 404, "not_found": 404, "internal": 500}


@pytest.mark.parametrize("path,code", [
    ("/night/bad", "bad_day"), ("/night/2026-02-30", "bad_day"), ("/night/LATEST", "bad_day"),
    ("/night/2101-01-01", "bad_day"), ("/night/<script>", "bad_day"),
    ("/night/latest?session=x", "bad_query"), ("/night/latest?session=-1", "bad_query"),
    ("/night/latest?session=01", "bad_query"), ("/night/latest?session=100", "bad_query"),
    ("/night/latest?session=", "bad_query"), ("/night/latest?session=0&session=1", "bad_query"),
    ("/metric/night.average_hrv?days=7", "bad_query"), ("/metric/night.average_hrv?days=", "bad_query"),
    ("/metric/night.average_hrv?days=30&days=90", "bad_query"), ("/metric/night.average_hrv?days=366", "bad_query"),
    ("/metric/night.average_hrv?days=400", "bad_query"), ("/metric/night.average_hrv?days=0", "bad_query"),
    ("/metric/night.average_hrv?end=<script>", "bad_day"), ("/metric/night.average_hrv?end=", "bad_day"),
    ("/week?week_end=2026-13-01", "bad_day"), ("/week?week_end=x&week_end=y", "bad_day"),
    ("/metric/not.a.metric", "not_found"), ("/metric/<b>x</b>", "not_found"),
    ("/night/latest/", "not_found"), ("/metric/night.average_hrv/", "not_found"), ("/week/", "not_found"),
    ("/metrics/", "not_found"), ("/night", "not_found"), ("/metric", "not_found"),
])
def test_a_bad_request_is_a_fixed_error_that_echoes_nothing(owner, path, code):
    _assert_error(owner.get(V1 + path, follow_redirects=False), code, "script", "<b>", "not.a.metric", "LATEST")


@pytest.mark.parametrize("method", ["POST", "PUT", "DELETE", "PATCH", "HEAD"])
@pytest.mark.parametrize("path", ["/night/latest", "/metric/sleep.score", "/week", "/metrics"])
def test_only_get_is_served(owner, method, path):
    _assert_error(owner.request(method, V1 + path), "not_found")


def test_no_session_on_a_night_is_no_data(owner, ring_env, tmp_path):
    try:
        _seed_test_database(tmp_path)
        insights.invalidate_cache()
        _assert_error(owner.get(V1 + "/night/latest?session=19"), "no_data")
        _assert_error(owner.get(V1 + "/night/2026-12-25"), "no_data")
    finally:
        _empty_data_tables()
        insights.invalidate_cache()


@pytest.mark.parametrize("path,target", [("/night/latest", "night"), ("/metric/sleep.score", "metric"),
                                         ("/week", "week"), ("/metrics", "metrics")])
def test_an_unexpected_failure_is_a_fixed_500(owner, monkeypatch, path, target):
    def boom(*args):
        raise ValueError("secret-" + "input")

    monkeypatch.setattr(app_detail, target, boom)
    _assert_error(owner.get(V1 + path), "internal", "secret-input")


def test_every_catalogue_id_passes_the_dashboard_scope():
    from backend.src.api import auth

    for mid in CATALOG:
        assert auth._is_dashboard_endpoint("GET", f"{V1}/metric/{mid}"), mid


# --- caps, on planted inputs (pinned with literals) ------------------------------------------------------

def _points(n, step=60, start=datetime(2026, 12, 9, 22), gap_at=None, gap=3600):
    out, t = [], start
    for i in range(n):
        if i == gap_at:
            t += timedelta(seconds=gap)
        out.append({"t": t.strftime("%Y-%m-%dT%H:%M:%S"), "v": 50.0 + i % 7})
        t += timedelta(seconds=step)
    return out


@pytest.mark.parametrize("n", [1, 199, 200, 201, 400, 401, 5000, 86_400])
def test_a_night_series_has_at_most_400_points(n):
    series = app_detail.night_series(_points(n, step=1))
    assert len(series["t"]) == len(series["v"]) <= 400
    assert series["t"] == sorted(series["t"]) and series["t"][0] == 0
    if n <= 200:
        assert len(series["t"]) == n


def test_a_night_series_breaks_at_a_gap_and_keeps_nulls():
    series = app_detail.night_series(_points(100, step=300, gap_at=50))
    assert series["v"].count(None) == 1 and series["v"][50] is None and len(series["t"]) == 101
    bucketed = app_detail.night_series(_points(3000, step=10, gap_at=1500, gap=7200))
    assert len(bucketed["v"]) <= 400 and None in bucketed["v"]
    assert app_detail.night_series([{"t": "2026-12-10T01:00:00", "v": None}]) is None
    assert app_detail.night_series([]) is None
    # Many gaps: one null each, still under the cap.
    many = [p for i in range(400) for p in _points(1, start=datetime(2026, 12, 9) + timedelta(hours=i))]
    assert len(app_detail.night_series(many)["t"]) <= 400


def test_stages_have_at_most_400_points():
    hyp = [{"t": p["t"], "stage": "light"} for p in _points(5000, step=30)]
    assert len(app_detail.night_stages(hyp)["t"]) <= 400 and app_detail.night_stages([]) is None


LONG = "\U0001F3C3" * 100_000
NUMBER = -1.2345678901234567e-300


def _session(i):
    pts = [{"t": p["t"], "v": NUMBER} for p in _points(20_000, step=3)]
    return {"id": f"ring-{i}", "type": "long_sleep", "is_main": i == 0, "bedtime_start": "2026-12-09T22:00:00",
            "bedtime_end": "2026-12-10T07:00:00",
            "summary": {key: 12345.678901234567 for _, key, _ in app_detail.SLEEP_TOTALS},
            "hypnogram": [{"t": p["t"], "stage": "light"} for p in pts], "heart_rate": pts, "hrv": pts}


def test_the_largest_night_fits(owner, monkeypatch):
    monkeypatch.setattr(data_api, "get_night", lambda day: {
        "day": MIXED_RING_DAY, "prev_day": MIXED_RING_DAY, "next_day": MIXED_RING_DAY,
        "sessions": [_session(i) for i in range(30)]})
    base = {"id": "x", "value": NUMBER, "baseline": NUMBER, "low": NUMBER, "high": NUMBER, "status": "above",
            "good": True}
    monkeypatch.setattr(app_detail, "_baselines", lambda day, ids: {mid: {**base, "id": mid} for mid in ids})
    monkeypatch.setattr(insights, "baseline_series", lambda mid, s, e: {"points": [
        {"t": s, "v": NUMBER, "baseline": NUMBER, "low": NUMBER, "high": NUMBER}] * 30})
    res = owner.get(V1 + "/night/latest")
    assert res.status_code == 200 and len(res.content) <= MAX_BYTES, len(res.content)
    assert len(res.json()["sessions"]) == 20


def test_the_largest_week_fits(monkeypatch):
    d = MIXED_RING_DAY
    event = {"kind": "great_recovery", "start": d, "end": d, "days": 1, "summary": LONG}
    anomaly = {"day": d, "id": "night.average_hrv", "value": NUMBER, "baseline": NUMBER, "z": NUMBER,
               "direction": "up", "good": True, "tags": [LONG] * 50, "event": "possible_illness"}
    monkeypatch.setattr(insights, "weekly_summary", lambda end: {
        "week_start": d, "week_end": d, "headline": LONG, "sentences": [LONG] * 50,
        "highlights": [{"kind": "tag", "text": LONG, "day": d, "id": "night.average_hrv"}] * 50})
    monkeypatch.setattr(insights, "anomalies", lambda s, e, z, limit: {
        "anomalies": [anomaly] * 50, "events": [event] * 50})
    monkeypatch.setattr(data_api, "metrics_overview", lambda: {"data_range": {"first": "2026-01-01", "last": d}})
    body = app_detail.week(d)
    validate_week(body)
    assert len(JSONResponse(body).body) <= MAX_BYTES
    assert (len(body["anomalies"]), len(body["events"]), len(body["sentences"])) == (20, 5, 10)


def test_the_largest_metric_fits(monkeypatch):
    big = {"id": None, "label": LONG, "value": NUMBER}
    monkeypatch.setattr(data_api, "get_day", lambda day: {"scores": {"sleep": {"contributors": [big] * 50}}})
    base = {"id": "sleep.score", "value": NUMBER, "baseline": NUMBER, "low": NUMBER, "high": NUMBER,
            "status": "above", "good": True}
    monkeypatch.setattr(insights, "baselines", lambda day, ids: {"day": MIXED_RING_DAY, "metrics": [base]})
    monkeypatch.setattr(insights, "baseline_series", lambda mid, s, e: {"points": [
        {"t": s, "v": NUMBER, "baseline": NUMBER, "low": NUMBER, "high": NUMBER}] * 365})
    body = app_detail.metric("sleep.score", "latest", 365)
    validate_metric(body)
    assert len(JSONResponse(body).body) <= MAX_BYTES and len(body["contributors"]) == 20


def test_the_largest_metrics_list_fits(monkeypatch):
    monkeypatch.setattr(data_api, "metrics_overview", lambda: {
        "categories": data_api.CATEGORIES, "data_range": {"first": "2026-01-01", "last": MIXED_RING_DAY}})
    monkeypatch.setattr(insights, "baseline_series", lambda mid, s, e: {"points": [{"t": s, "v": NUMBER}]})
    monkeypatch.setattr(app_detail, "_baselines", lambda day, ids: {mid: {
        "id": mid, "value": NUMBER, "baseline": NUMBER, "low": NUMBER, "high": NUMBER, "status": "above",
        "good": True} for mid in ids})
    body = app_detail.metrics()
    assert sum(len(g["metrics"]) for g in body["groups"]) == len(SHARED)  # the own scores are not listed
    assert len(JSONResponse(body).body) <= MAX_BYTES


def test_best_and_worst_follow_the_metrics_direction_and_ties_take_the_latest_day():
    start = date(2026, 12, 1)
    hrv = app_detail._stats("night.average_hrv", start, [50.0, None, 70.0, 40.0, 70.0, 40.0])
    assert (hrv["best"]["day"], hrv["worst"]["day"], hrv["count"]) == ("2026-12-05", "2026-12-06", 5)
    assert hrv["average"]["value"] == 54.0
    rhr = app_detail._stats("night.lowest_heart_rate", start, [50.0, 45.0])
    assert (rhr["best"]["value"], rhr["worst"]["value"]) == (45.0, 50.0)
    assert app_detail._stats("night.bedtime", start, [5.0])["best"] is None
    assert app_detail._stats("night.average_hrv", start, [None]) == {
        "best": None, "worst": None, "average": None, "count": 0}


# --- follow-up of the server review: DST, clock averages, rounding, naps, buckets, session bounds --------

def _stamped(times, values):
    return [{"t": t, "v": v} for t, v in zip(times, values)]


def test_a_dst_fall_back_night_keeps_its_stored_order():
    """Ring points are stored in UTC order (ring/derive.py) with local stamps: the repeated hour must not interleave."""
    clock = ["01:35", "01:40", "01:45", "01:50", "01:55", "01:00", "01:05", "01:10", "01:15", "01:20", "01:25"]
    times = [f"2026-10-25T{c}:00" for c in clock]
    values = [float(50 + i) for i in range(len(times))]
    series = app_detail.night_series(_stamped(times, values))
    assert series["v"] == values, "in the order stored, not by wall time"
    assert series["t"] == [300 * i for i in range(len(times))], "the repeated hour runs on after the first"
    stages = app_detail.night_stages([{"t": t, "stage": s} for t, s in zip(times, ["light", "deep"] * 6)])
    assert stages["stage"] == (["light", "deep"] * 6)[:len(times)]
    assert stages["t"] == sorted(stages["t"]) and len(set(stages["t"])) == len(times)
    # A spring-forward night only jumps ahead: a gap, never a step back.
    spring = app_detail.night_series(_stamped(["2026-03-29T01:45:00", "2026-03-29T03:00:00"], [50.0, 51.0]))
    assert spring["t"] == [0, 2250, 4500] and spring["v"] == [50.0, None, 51.0]


def test_a_wake_time_average_goes_round_midnight_and_bedtime_stays_plain():
    start = date(2026, 12, 1)
    wake = app_detail._stats("night.wake_time", start, [23.9, 0.1])["average"]
    assert min(wake["value"], 24 - wake["value"]) < 0.01 and wake["display"] == "00:00"
    assert app_detail._stats("night.wake_time", start, [6.0, 8.0])["average"]["value"] == pytest.approx(7.0)
    # Bedtime is hours after 18:00 (continuous across midnight): 23:00 and 01:00 average to 00:00 ...
    assert app_detail._stats("night.bedtime", start, [5.0, 7.0])["average"]["value"] == pytest.approx(0.0)
    # ... and 19:00 with 17:00 the next day to 06:00 by the plain average, which the clock face would put at 18:00.
    bed = app_detail._stats("night.bedtime", start, [1.0, 23.0])["average"]
    assert bed["value"] == pytest.approx(6.0) and bed["display"] == "06:00"


def test_a_value_rounded_up_to_the_day_stays_inside_its_range():
    for wrap in (True, False):
        assert app_detail._clock("night.wake_time", 24.0, wrap) == 0.0
        assert app_detail._clock("night.bedtime", 24.0, wrap) == 18.0
        assert app_detail._clock("night.wake_time", 23.999, wrap) == pytest.approx(23.999)
    assert app_detail._clock("night.bedtime", 23.999, False) == pytest.approx(41.999)
    assert app_detail._clock("night.bedtime", 6.5, False) == 24.5
    points = [{"t": "2026-12-01", "v": 24.0, "low": 23.999, "high": 24.0}]
    for mid, top in (("night.bedtime", 42), ("night.wake_time", 24)):
        series = app_detail.daily_series(mid, date(2026, 12, 1), date(2026, 12, 1), points)
        assert all(top - 24 <= x < top for x in series["v"] + series["low"] + series["high"]), (mid, series)


def _nap_night(monkeypatch):
    """A night whose first session is a nap and second the main sleep, with baselines for everything."""
    def session(i, main):
        return {**_session(i), "is_main": main, "summary": {key: 3600.0 for _, key, _ in app_detail.SLEEP_TOTALS},
                "hypnogram": [], "heart_rate": _points(3), "hrv": _points(3)}

    monkeypatch.setattr(data_api, "get_night", lambda day: {
        "day": MIXED_RING_DAY, "prev_day": None, "next_day": None, "sessions": [session(0, False), session(1, True)]})
    base = {"value": 1.0, "baseline": 1.0, "low": 0.5, "high": 1.5, "status": "within", "good": None}
    monkeypatch.setattr(app_detail, "_baselines", lambda day, ids: {mid: {**base, "id": mid} for mid in ids})
    monkeypatch.setattr(insights, "baseline_series", lambda mid, s, e: {"points": [
        {"t": s, "v": 1.0, "baseline": 1.0, "low": 0.5, "high": 1.5}] * 30})


def test_a_nap_is_not_compared_and_has_no_schedule(monkeypatch):
    _nap_night(monkeypatch)
    main = app_detail.night(MIXED_RING_DAY, None)
    validate_night(main)
    assert main["session"]["index"] == 1 and main["session"]["is_main"], "the main sleep by default, not the first"
    assert len(main["schedule"]) == 2 and main["session"]["score"] is not None
    assert all(t["baseline"] is not None and t["vs_usual"] != "unknown" for t in main["session"]["totals"])
    nap = app_detail.night(MIXED_RING_DAY, 0)
    validate_night(nap)
    assert nap["schedule"] == [] and nap["session"]["score"] is None
    assert all(t["vs_usual"] == "unknown" and t["baseline"] is None and t["usual"] is None
               for t in nap["session"]["totals"])


def test_a_session_one_past_the_last_is_no_data(owner, monkeypatch):
    _nap_night(monkeypatch)
    assert owner.get(V1 + "/night/latest?session=1").status_code == 200
    _assert_error(owner.get(V1 + "/night/latest?session=2"), "no_data")
    with pytest.raises(data_api.NotFound):
        app_detail.night(MIXED_RING_DAY, 2)


def test_a_bucket_without_a_value_is_null():
    """Over 200 points, a bucket whose values are all null is null itself, not a number, and not a time gap."""
    points = _points(400)
    for p in points[100:120]:
        p["v"] = None
    series = app_detail.night_series(points)
    nulls = [i for i, v in enumerate(series["v"]) if v is None]
    assert len(series["t"]) <= 200 and len(nulls) == 10
    assert all(series["t"][i + 1] - series["t"][i] == 120 for i in range(len(series["t"]) - 1)), "no gap put in"
    assert all(50 <= v <= 56 for v in series["v"] if v is not None)


def test_the_sleep_totals_divisors_match_the_web_apps():
    source = (REPO / "frontend/src/components/sleep/ids.ts").read_text(encoding="utf-8")
    tiles = source[source.index("SLEEP_TILES"):source.index("SLEEP_BASELINE_IDS")]
    found = []
    for line in tiles.splitlines():
        match = re.search(r"id: '([a-z_.]+)', value: s => (.*)\},", line)
        if match:
            divided = re.search(r"s\.([a-z_]+) / (\d+)", match.group(2))
            plain = re.fullmatch(r"s\.([a-z_]+) ", match.group(2))
            found.append((match.group(1), divided.group(1), int(divided.group(2))) if divided
                         else (match.group(1), plain.group(1), 1))
    assert found == list(app_detail.SLEEP_TOTALS)
