"""
GET /api/app/v1/metric for our own scores (N9): own.sleep_score and own.readiness_score have a metric screen while the
owner shows them (`cli own-scores show`), with their own usual range, history and contributors; otherwise, and for
own.activity_score always, the fixed not_found. The ring-only database is test_app_today's, with the ring motion on.

The page is captured in fixtures/app_v1/release2/metric_own_ring_only.captured.json for the phone's decoding tests;
rewrite it with APP_V1_WRITE_FIXTURES=1.
"""
import json
import random
from datetime import timedelta

import pytest
from fastapi.testclient import TestClient

from backend.src import insights
from backend.src.metric_catalog import CATALOG

from conftest import _empty_data_tables, _ring_env_context
from test_app_release2 import FIXTURES, V1, validate_metric
from test_app_today import (CALIBRATING_DAY, NO_NIGHT_DAY, RING_LAST, WRITE, _assert_error, _plant_daytime_heart_rate,
                            _plant_ring, _ring_motion, _shown)

PAGE = f"/metric/own.readiness_score?end={RING_LAST}"
CAPTURED = FIXTURES / "metric_own_ring_only.captured.json"
QUERIES = (PAGE, f"/metric/own.sleep_score?end={RING_LAST}", f"/metric/own.readiness_score?end={CALIBRATING_DAY}",
           f"/metric/own.sleep_score?end={NO_NIGHT_DAY}", f"/metric/own.activity_score?end={RING_LAST}")


@pytest.fixture(scope="module")
def bodies(app):
    """{(shown, query): (status, body)} on the ring-only database, with each show switch."""
    client = TestClient(app, headers={"Authorization": "Bearer test-token"})
    out = {}
    try:
        with _ring_env_context():
            _empty_data_tables()
            _plant_ring(random.Random(5))
            _plant_daytime_heart_rate(NO_NIGHT_DAY)
            _ring_motion(True)
            for shown in ((), ("sleep",), ("sleep", "readiness"), ("activity",), ("sleep", "readiness", "activity")):
                with _shown(*shown):
                    insights.invalidate_cache()
                    for q in QUERIES:
                        res = client.get(V1 + q, follow_redirects=False)
                        out[(shown, q)] = (res, res.json())
    finally:
        _empty_data_tables()
        insights.invalidate_cache()
    return out


BOTH = ("sleep", "readiness")


def test_an_own_score_has_a_screen_only_while_shown(bodies):
    for shown, q in bodies:
        res, body = bodies[(shown, q)]
        kind = q.split("own.")[1].split("_score")[0]
        if kind in shown and kind != "activity":
            assert res.status_code == 200, (shown, q, body)
            validate_metric(body)
        else:  # hidden, and activity always (shown or not): exactly the old answer
            _assert_error(res, "not_found")


def test_the_captured_fixture_is_the_body(bodies):
    body = bodies[(BOTH, PAGE)][1]
    if WRITE:
        CAPTURED.write_text(json.dumps(body, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")
    assert json.loads(CAPTURED.read_text(encoding="utf-8")) == body, f"{CAPTURED.name} is out of date"


def test_the_page_is_ours_with_our_usual_range(bodies):
    page = bodies[(BOTH, PAGE)][1]
    m = CATALOG["own.readiness_score"]
    assert (page["id"], page["label"], page["description"], page["category"], page["higher_is_better"]) == (
        m.id, m.label, m.description, "own", True)
    assert "not Oura's" in page["description"]
    # The own usual range Today's verdict pins (test_app_today: 98 against 94, 88.5-97, above).
    cur = page["current"]
    assert (cur["value"], cur["baseline"], cur["low"], cur["high"], cur["vs_usual"]) == (98, 94, 88.5, 97, "above")
    sleep = bodies[(BOTH, f"/metric/own.sleep_score?end={RING_LAST}")][1]["current"]
    assert (sleep["value"], sleep["baseline"], sleep["low"], sleep["high"], sleep["vs_usual"]) == (
        100, 100, 100, 100, "within")


def test_best_average_worst_come_from_the_own_history(bodies):
    page = bodies[(BOTH, PAGE)][1]
    v = page["series"]["v"]
    found = [x for x in v if x is not None]
    # 30 ring nights to the 40th; readiness first scores on the 14th night (SETTLING_DAY), so 3 are null.
    assert len(v) == 30 and v[:3] == [None] * 3 and len(found) == 27 and page["stats"]["count"] == 27
    assert page["stats"]["best"]["value"] == max(found) and page["stats"]["worst"]["value"] == min(found)
    assert page["stats"]["average"]["value"] == pytest.approx(sum(found) / len(found))


def test_the_contributors_are_the_own_score_s_with_not_counted_marked(bodies):
    page = bodies[(BOTH, PAGE)][1]
    by_id = {c["id"]: c for c in page["contributors"]}
    assert list(by_id) == ["resting_heart_rate", "hrv_balance", "body_temperature", "early_hrv", "recovery_index",
                           "sleep_balance", "previous_night"]
    assert [c["id"] for c in page["contributors"] if c["label"].endswith(" (not counted)")] == ["early_hrv"]
    for c in page["contributors"]:
        assert c["display"] == ("–" if c["value"] is None else str(round(c["value"])))
    sleep = bodies[(BOTH, f"/metric/own.sleep_score?end={RING_LAST}")][1]["contributors"]
    assert [c["id"] for c in sleep] == ["total_sleep", "efficiency", "latency", "restfulness", "timing"]


def test_a_day_without_an_own_score_is_the_null_shape(bodies):
    calibrating = bodies[(BOTH, f"/metric/own.readiness_score?end={CALIBRATING_DAY}")][1]
    assert calibrating["current"]["value"] is None and calibrating["current"]["display"] == "–"
    assert calibrating["current"]["vs_usual"] == "unknown" and calibrating["contributors"] == []
    bare = bodies[(BOTH, f"/metric/own.sleep_score?end={NO_NIGHT_DAY}")][1]
    assert bare["end"] == str(NO_NIGHT_DAY) and bare["current"]["value"] is None and bare["contributors"] == []
    assert bare["series"]["v"] == [None] * 30 and bare["stats"] == {
        "best": None, "worst": None, "average": None, "count": 0}
    assert RING_LAST < NO_NIGHT_DAY - timedelta(days=29)  # the 30 days hold no ring night
