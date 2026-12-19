"""
Own scores on read (own_scores.py): the loader, get_day's own_scores block and its show switch, and every
catalogue-wide loop and id check that must keep the own ids out (design 6.1, 6.2, 6.6).

The database holds hand-made nights: 30 export-era nights (2026-11-02 ... 12-01) and, after a ring cutover on the
evening of 12-01, ring nights 12-02 ... 12-22. Every night is 8 h, 23:00-07:00, all still, lowest HR 50 and HRV 40,
except 12-22: 6 h, 00:00-06:00, lowest HR 52. The export nights carry lowest HR 70, so a baseline that mixed the
eras would move. Expected scores are worked out by hand in each test.
"""

import json
from datetime import date, datetime, timedelta

import numpy as np
import pytest
from sqlalchemy import text

from conftest import _empty_data_tables

from backend.src import app_view, cli, data_api, insights, own_scores
from backend.src.advisor import tools
from backend.src.advisor.tools import ToolArgError, execute, resolve_metric
from backend.src.config import config_manager
from backend.src.insights import InsightsError, constants, stats
from backend.src.insights.baseline import status_of
from backend.src.insights import data as insights_data
from backend.src.metric_catalog import CATALOG, SHARED, load_daily

OWN_IDS = ("own.sleep_score", "own.readiness_score", "own.activity_score")
CUTOVER = datetime(2026, 12, 1, 20, 0)
LAST = date(2026, 12, 22)


def _night(day: date, start: datetime, hours: float, lowest: int, era: str, hr_values: int = 96) -> dict:
    slots = int(hours * 120)
    if era == "ring":
        movement = {"interval": 30, "timestamp": start.isoformat(), "items": [1] * slots}
        hr = {"interval": 300, "timestamp": start.isoformat(), "items": [lowest] * hr_values}
    else:
        movement, hr = None, None  # an export night with no HR series keeps Oura's values
    return {
        "id": f"{era}-{day.isoformat()}", "day": day.isoformat(), "type": "long_sleep",
        "bedtime_start": start.strftime("%Y-%m-%d %H:%M:%S"),
        "bedtime_end": (start + timedelta(hours=hours)).strftime("%Y-%m-%d %H:%M:%S"),
        "time_in_bed": int(hours * 3600), "total_sleep_duration": int(hours * 3600), "efficiency": 100,
        "latency": 0, "lowest_heart_rate": lowest, "average_hrv": 40,
        "movement_30_sec": json.dumps(movement), "hr_data": json.dumps(hr),
        "sleep_algorithm_version": "ring-motion-1" if era == "ring" else None,
    }


def _insert(conn, night: dict) -> None:
    cols = ", ".join(night)
    conn.execute(text(f"INSERT INTO sleep_session ({cols}) VALUES ({', '.join(':' + k for k in night)})"), night)


def _usual(day: date, era: str) -> dict:
    return _night(day, datetime.combine(day - timedelta(days=1), datetime.min.time()).replace(hour=23), 8,
                  50 if era == "ring" else 70, era)


@pytest.fixture(scope="module")
def ring_days(app):
    from backend.src.database import engine

    _empty_data_tables()
    with engine.begin() as conn:
        conn.execute(text("INSERT INTO ring_device (serial, created_at_ms, cutover_utc_ms, cutover_at) "
                          "VALUES ('OWN00001', 1, 1764619200000, :c)"), {"c": CUTOVER.strftime("%Y-%m-%d %H:%M:%S")})
        for back in range(30):
            _insert(conn, _usual(date(2026, 12, 1) - timedelta(days=back), "oura"))
        for day in (date(2026, 12, 2) + timedelta(days=i) for i in range(20)):
            _insert(conn, _usual(day, "ring"))
        _insert(conn, _night(LAST, datetime(2026, 12, 22, 0, 0), 6, 52, "ring"))
        nap = {**_night(date(2026, 12, 24), datetime(2026, 12, 24, 14, 0), 1, 50, "ring"), "type": "sleep"}
        _insert(conn, nap)
        _insert(conn, _night(date(2026, 12, 25), datetime(2026, 12, 24, 23, 0), 8, 50, "ring", hr_values=5))
        # 12-26: motion known for 3 h of 8 (coverage < 80 %).
        patchy = _night(date(2026, 12, 26), datetime(2026, 12, 25, 23, 0), 8, 50, "ring")
        patchy["movement_30_sec"] = json.dumps({"interval": 30, "timestamp": "2026-12-25T23:00:00",
                                                "items": [1] * 360 + [None] * 600})
        _insert(conn, patchy)
        # An export night older than the lookback before the cutover: never featurized.
        _insert(conn, _usual(date(2026, 8, 1), "oura"))
        # 88 and 89 days before 12-22: the edge of the lookback for a range starting after the cutover.
        _insert(conn, _usual(date(2026, 9, 25), "oura"))
        _insert(conn, _usual(date(2026, 9, 24), "oura"))
        # 12-23: ring heart rate but no night (a day with data, so get_day answers).
        conn.execute(text("INSERT INTO heart_rate (timestamp, bpm, source, ring_id) "
                          "VALUES ('2026-12-23 12:00:00.000000', 60, 'awake', 1)"))
        # Oura's own score for the last day: get_day's `scores` must keep it as it is.
        conn.execute(text("INSERT INTO sleep (id, day, score, contributors) VALUES ('s1', :d, 70, '{}')"),
                     {"d": LAST.isoformat()})
    insights_data.invalidate_cache()
    yield
    _empty_data_tables()
    insights_data.invalidate_cache()


@pytest.fixture
def switch():
    """Sets the show switch; afterwards the key is removed again (the default)."""
    def set_to(value):
        config_manager.set_fields(own_scores_shown=value)

    yield set_to
    with config_manager._lock:
        conf = config_manager._load_file(config_manager.config_path)
        conf.pop(own_scores.CONFIG_KEY, None)
        config_manager._save_file(config_manager.config_path, conf)


def _block(day: date) -> dict:
    return data_api.get_day(day.isoformat())["own_scores"]


@pytest.mark.parametrize("score, label", [(100, "within"), (99, "below"), (97, "below"), (95, "below"),
                                          (93, "below"), (92, "well-below"), (90, "well-below")])
def test_a_small_dip_from_a_flat_100_own_sleep_range_is_not_well_below(score, label):
    st = stats.window_stats(np.full((1, 28), 100.0), constants.MIN_SCALE["own.sleep_score"])
    z = float(stats.robust_z(np.array([float(score)]), st)[0])
    assert app_view.vs_usual({"value": score, "low": float(st["q25"][0]), "high": float(st["q75"][0]),
                              "status": status_of(z, 28)}) == label
    assert [constants.MIN_SCALE[i] for i in OWN_IDS[1:] + ("sleep.score",)] == [2.0, 2.0, 2.0]


# --- The loader and the block (6.2, 6.6) -----------------------------------------------------------------------

def test_the_last_ring_day_scores_by_hand(ring_days, switch):
    switch(["sleep", "readiness"])
    day = data_api.get_day(LAST.isoformat())
    assert day["scores"]["sleep"]["score"] == 70  # Oura's, untouched
    own = day["own_scores"]
    assert set(own) == {"version", "sleep", "readiness", "activity"}
    assert own["version"] == "own-2" and own["activity"] is None
    # Sleep: total sleep 6 h -> 66 2/3; efficiency 100 %, latency 0, WASO 0 with no awakening, midpoint 03:00 at
    # the usual 03:00: each 100. (2 x 66.67 + 4 x 100) / 6 = 88.9 -> 89.
    sleep = own["sleep"]
    assert (sleep["id"], sleep["score"], sleep["calibrating"], sleep["reason"]) == ("own.sleep_score", 89, False, None)
    assert sleep["contributors"] == [
        {"key": "total_sleep", "label": "Total sleep", "score": 67, "input": 21600, "unit": "s"},
        {"key": "efficiency", "label": "Efficiency", "score": 100, "input": 100, "unit": "%"},
        {"key": "latency", "label": "Latency", "score": 100, "input": 0, "unit": "s"},
        {"key": "restfulness", "label": "Restfulness", "score": 100, "input": 0, "unit": "s"},
        {"key": "timing", "label": "Timing", "score": 100, "input": "03:00", "unit": "clock"},
    ]
    # Readiness: resting HR 52 against 20 ring nights of 50 (spread floor 1): d = -2 -> 80 - 1.5 x 30 = 35 (the
    # export nights' 70 would make it 100). HRV 40 against 40: d = 0 -> 90. Sleep balance: debt 1 h -> 100.
    # Previous night 89. No temperature, no early HRV. (35 + 90 + 100 + 89) / 4 = 78.5 -> 79.
    ready = own["readiness"]
    assert (ready["id"], ready["score"], ready["calibrating"], ready["reason"]) == \
        ("own.readiness_score", 79, False, None)
    assert {c["key"]: (c["score"], c["input"], c["unit"]) for c in ready["contributors"]} == {
        "resting_heart_rate": (35, 52, "bpm"), "hrv_balance": (90, 40, "ms"), "body_temperature": (None, None, "°C"),
        "early_hrv": (None, None, "ms"), "sleep_balance": (100, None, None), "previous_night": (89, None, None)}
    # own-2: early HRV weighs 0, so it is shown as not counted; the others keep their plain labels
    assert {c["key"]: c["label"] for c in ready["contributors"]}["early_hrv"] == "Early-night HRV (not counted)"
    assert [c["label"] for c in ready["contributors"] if "not counted" in c["label"]] == \
        ["Early-night HRV (not counted)"]


def test_the_switch_is_off_by_default_and_each_component_shows_alone(ring_days, switch):
    assert own_scores.shown() == set()
    assert _block(LAST) == {"version": "own-2", "sleep": None, "readiness": None, "activity": None}
    switch(["sleep"])
    own = _block(LAST)
    assert own["sleep"]["score"] == 89 and own["readiness"] is None
    switch(["readiness", "steps", 7])  # unknown entries are ignored
    own = _block(LAST)
    assert own["sleep"] is None and own["readiness"]["score"] == 79
    switch("sleep")  # not a list: nothing shown
    assert _block(LAST)["sleep"] is None


def test_the_activity_block_is_measurements_not_a_score(ring_days, switch):
    """LAST's night is 00:00-06:00. Bins (worn_mask, known_mask, motion15_mask): 05:55 worn and active but asleep (not
    counted); 09:00-09:55 worn, all slots known except 09:05's, with slots 2-5 (minutes 09:01-09:02) at >= 15 s: a
    run of 2, so hour 9 is eligible and moved; 10:00 worn, only slots 0 and 2 known, both >= 15 s: minutes 10:00 and
    10:01 active by the one-known-slot rule, 10:02-10:04 motion unknown (hour 10 has 5 worn minutes: not eligible).
    Worn 60 + 5 = 65, active 2 + 2 = 4, motion known 55 + 2 = 57, 1 eligible hour, moved, 0 sedentary; not valid."""
    from backend.src.database import engine

    nine = [(f"09:{m:02d}", 31, 0 if m == 5 else 1023, 0b111100 if m == 0 else 0) for m in range(0, 60, 5)]
    bins = [("05:55", 31, 1023, 1023), *nine, ("10:00", 31, 0b101, 0b101)]
    with engine.begin() as conn:
        for hhmm, worn, known, m15 in bins:
            conn.execute(text("INSERT INTO ring_activity_5min VALUES (:t, 5, 10, 10, :w, :k, :m, 1)"),
                         {"t": f"2026-12-22 {hhmm}:00.000000", "w": worn, "k": known, "m": m15})
    assert "activity_measures" not in _block(LAST)       # hidden: the block's shape is as before
    switch(["activity"])
    own = _block(LAST)
    assert (own["sleep"], own["readiness"], own["activity"], own["version"]) == (None, None, None, "own-2")
    assert own["activity_measures"] == {
        "id": "own.activity", "version": "own-activity-1", "valid": False, "measurements": {
            "worn_min": 65, "active_min": 4, "motion_known_min": 57, "eligible_hours": 1, "moved_hours": 1,
            "sedentary_hours": 0}}
    assert _block(date(2026, 12, 23))["activity_measures"] == {
        "id": "own.activity", "version": "own-activity-1", "valid": False,
        "measurements": dict.fromkeys(own_scores.ACTIVITY_MEASURES)}
    switch(["sleep"])
    assert "activity_measures" not in _block(LAST)


def test_the_cli_sets_the_switch_and_the_next_request_sees_it(ring_days, switch, capsys):
    assert cli.main(["own-scores", "status"]) == 0
    assert capsys.readouterr().out == "Sleep:      hidden\nReadiness:  hidden\nActivity:   hidden\n"
    assert cli.main(["own-scores", "show", "sleep", "readiness"]) == 0
    assert _block(LAST)["readiness"]["score"] == 79  # no restart: the setting is read per request
    assert cli.main(["own-scores", "hide", "sleep"]) == 0
    assert capsys.readouterr().out.endswith("Sleep:      hidden\nReadiness:  shown\nActivity:   hidden\n")
    assert config_manager.get_config()["own_scores_shown"] == ["readiness"]
    assert _block(LAST)["sleep"] is None
    assert cli.main(["own-scores", "show"]) == 1
    assert cli.main(["own-scores", "status", "sleep"]) == 1
    with pytest.raises(SystemExit):
        cli.main(["own-scores", "show", "steps"])


def test_export_era_days_have_no_block_and_no_score(ring_days, switch):
    switch(["sleep", "readiness"])
    assert _block(date(2026, 11, 20)) is None
    assert _block(date(2026, 12, 1)) is None  # the cutover day belongs to the era before
    df = load_daily(["own.sleep_score", "own.readiness_score", "own.activity_score"],
                    date(2026, 11, 2), date(2026, 12, 25))
    assert df.loc[date(2026, 11, 30)].isna().all() and df.loc[date(2026, 12, 1)].isna().all()
    assert df.loc[LAST].tolist()[:2] == [89, 79] and df["own.activity_score"].isna().all()
    assert df["own.sleep_score"].notna().sum() == 22  # 12-02 ... 12-22 and 12-25


def test_calibrating_with_four_ring_nights(ring_days, switch):
    switch(["sleep", "readiness"])
    own = _block(date(2026, 12, 6))
    # Sleep shows from the first night; regularity needs 7 ring nights, so timing is the window score: 100.
    assert (own["sleep"]["score"], own["sleep"]["calibrating"]) == (100, False)
    assert own["readiness"] == {"id": "own.readiness_score", "score": None, "calibrating": True,
                                "reason": "Calibrating: 4 of 7 nights", "contributors": []}
    assert _block(date(2026, 12, 8))["readiness"]["reason"] == "Calibrating: 6 of 7 nights"
    ready = _block(date(2026, 12, 9))["readiness"]  # 7 nights: it scores, still calibrating
    assert ready["score"] is not None and (ready["calibrating"], ready["reason"]) == (True, None)


def test_seven_to_thirteen_nights_score_but_still_calibrate(ring_days, switch):
    switch(["readiness"])
    # 12-13: 11 ring nights before. Resting HR and HRV at usual (90 each; HRV's long baseline reaches into the
    # export nights, which share HRV 40), sleep balance and previous night 100: (90 + 90 + 100 + 100) / 4 = 95.
    ready = _block(date(2026, 12, 13))["readiness"]
    assert (ready["score"], ready["calibrating"], ready["reason"]) == (95, True, None)
    assert _block(date(2026, 12, 16))["readiness"]["calibrating"] is False  # 14 nights


def test_no_night_a_nap_and_too_few_heart_rate_values(ring_days, switch):
    switch(["sleep", "readiness"])
    for day in (date(2026, 12, 23), date(2026, 12, 24)):  # no session; a nap only
        own = _block(day)
        assert own["sleep"] == {"id": "own.sleep_score", "score": None, "calibrating": False,
                                "reason": "No night recorded", "contributors": []}
        assert own["readiness"]["reason"] == "No night recorded" and own["readiness"]["score"] is None
    # 12-25: 5 HR values, so resting HR and HRV are missing; short HRV has 4 of 7 nights. Sleep still scores.
    own = _block(date(2026, 12, 25))
    assert own["sleep"]["score"] is not None
    assert (own["readiness"]["score"], own["readiness"]["reason"]) == \
        (None, "Not enough data: resting heart rate, hrv balance")


# --- The loops and checks of 6.1 -------------------------------------------------------------------------------

def test_shared_is_the_catalogue_without_the_own_ids():
    assert [m for m in CATALOG if m not in SHARED] == list(OWN_IDS)
    assert all(CATALOG[m].own and CATALOG[m].category == "own" and CATALOG[m].json_key is None for m in OWN_IDS)
    with pytest.raises(TypeError):
        SHARED["x"] = CATALOG["sleep.score"]


def test_api_metrics_lists_no_own_id(ring_days, client):
    ids = {m["id"] for m in client.get("/api/metrics").json()["metrics"]}
    assert ids and not ids & set(OWN_IDS)


def test_get_day_metrics_hold_no_own_id(ring_days, switch):
    switch(["sleep", "readiness"])
    day = data_api.get_day(LAST.isoformat())
    assert not set(day["metrics"]) & set(OWN_IDS) and day["own_scores"]["sleep"] is not None


def test_t_get_day_carries_own_scores_with_their_note(ring_days, switch):
    switch(["sleep", "readiness"])
    out = tools.t_get_day(LAST)
    assert not any("(own)" in label for label in out.payload["metrics"])
    own = out.payload["own_scores"]
    assert own["note"] == "computed by this app from ring data; not Oura's score and not on Oura's scale"
    assert own["sleep"]["score"] == 89 and own["sleep"]["contributors"]["total_sleep"] == 67
    assert own["readiness"]["score"] == 79
    assert "own sleep 89" in out.summary and "own readiness 79" in out.summary
    assert out.data["own_scores"] == {"sleep": 89, "readiness": 79}


def test_t_get_day_without_shown_components_has_no_own_scores(ring_days, switch):
    out = tools.t_get_day(LAST)
    assert "own_scores" not in out.payload and "own" not in out.summary and "own_scores" not in out.data


def test_list_metrics_names_no_own_id(ring_days):
    assert "own." not in execute("list_metrics", {}).model_text


def test_correlations_never_pair_an_own_id(ring_days):
    found = insights.correlations("night.lowest_heart_rate", "2026-12-02", "2026-12-22")
    assert not {r["id"] for r in found["results"]} & set(OWN_IDS)
    for mid in OWN_IDS:
        with pytest.raises(InsightsError):
            insights.correlations(mid)


def test_series_and_the_app_metric_screen_refuse_an_own_id(ring_days, client):
    with pytest.raises(data_api.InvalidInput, match="Unknown metric"):
        data_api.series(["own.sleep_score"])
    assert client.get("/api/metrics/series?ids=own.readiness_score").status_code == 400
    assert client.get("/api/app/v1/metric/own.sleep_score").status_code == 404


SPELLINGS = ("own.sleep_score", "own.readiness_score", "Own.Sleep Score", "own.sleep", "own_scores.sleep",
             "own_scores.readiness", "own_scores.sleep_score", "own .sleep_score")


@pytest.mark.parametrize("spelling", SPELLINGS)
def test_resolve_metric_refuses_every_own_spelling(spelling):
    with pytest.raises(ToolArgError, match="Own scores are not metric ids"):
        resolve_metric(spelling)


@pytest.mark.parametrize("spelling", SPELLINGS)
@pytest.mark.parametrize("name, args", [
    ("get_metric_series", lambda m: {"metric_ids": [m]}),
    ("get_baselines", lambda m: {"day": "2026-12-22", "metric_ids": [m]}),
    ("find_correlations", lambda m: {"target": m}),
    ("compare_periods", lambda m: {"a_start": "2026-12-01", "a_end": "2026-12-07", "b_start": "2026-12-08",
                                   "b_end": "2026-12-14", "metric_ids": [m]}),
])
def test_every_advisor_metric_argument_refuses_own_ids(name, args, spelling):
    result = execute(name, args(spelling))
    assert result.ok is False and result.invalid is True and "Own scores are not metric ids" in result.summary


@pytest.mark.parametrize("near", ["own.sleep_scor", "sleep_scor", "readines_score", "own_sleep_score"])
def test_no_suggestion_names_an_own_id(near):
    with pytest.raises(ToolArgError) as e:
        resolve_metric(near)
    assert "own." not in str(e.value)


def test_metric_ids_take_own_ids_only_with_allow_own(ring_days):
    for mid in OWN_IDS:
        with pytest.raises(InsightsError):
            insights_data.metric_id(mid)
        with pytest.raises(InsightsError):
            insights_data.metric_ids([mid, "sleep.score"])
        assert insights_data.metric_id(mid, allow_own=True) == mid
        assert insights_data.metric_ids(f"sleep.score,{mid}", allow_own=True) == ["sleep.score", mid]
    with pytest.raises(InsightsError):
        insights.baselines("2026-12-22", ["own.sleep_score"])
    with pytest.raises(InsightsError):
        insights.baseline_series("own.sleep_score")


def test_the_two_web_routes_take_own_ids_and_the_advisor_does_not(ring_days, client):
    found = client.get("/api/insights/baselines?day=2026-12-22&ids=own.sleep_score,own.readiness_score").json()
    assert [(m["id"], m["value"]) for m in found["metrics"]] == [("own.sleep_score", 89), ("own.readiness_score", 79)]
    # 28 days before 12-22 hold 20 ring days, all 100 for sleep: the usual is 100.
    assert found["metrics"][0]["baseline"] == 100 and found["metrics"][0]["n"] == 20
    series = client.get("/api/insights/baseline-series?id=own.sleep_score&start=2026-12-20&end=2026-12-23").json()
    assert [p["v"] for p in series["points"]] == [100, 100, 89, None]
    assert execute("get_baselines", {"day": "2026-12-22", "metric_ids": ["own.sleep_score"]}).invalid is True


def test_no_advisor_tool_passes_allow_own(ring_days, monkeypatch):
    calls = []

    def recording(name, fn):
        def wrapper(*args, **kwargs):
            calls.append((name, kwargs))
            return fn(*args, **kwargs)
        return wrapper

    for name in ("baselines", "correlations", "tag_impact", "compare", "anomalies", "weekly_summary"):
        monkeypatch.setattr(insights, name, recording(name, getattr(insights, name)))
    for name, args in [
        ("get_baselines", {"day": "2026-12-22", "metric_ids": ["night.lowest_heart_rate"]}),
        ("get_baselines", {"day": "2026-12-22"}),
        ("find_correlations", {"target": "night.lowest_heart_rate"}),
        ("tag_impact", {}),
        ("compare_periods", {"a_start": "2026-12-01", "a_end": "2026-12-07", "b_start": "2026-12-08",
                             "b_end": "2026-12-14"}),
        ("find_anomalies", {}),
        ("weekly_summary", {}),
    ]:
        assert execute(name, args).ok, name
    assert {name for name, _ in calls} == {"baselines", "correlations", "tag_impact", "compare", "anomalies",
                                           "weekly_summary"}
    assert [name for name, kwargs in calls if "allow_own" in kwargs] == []


def test_the_app_metric_list_names_no_own_id(ring_days, switch, client):
    switch(["sleep", "readiness"])
    response = client.get("/api/app/v1/metrics")
    assert response.status_code == 200
    ids = [m["id"] for g in response.json()["groups"] for m in g["metrics"]]
    assert "night.lowest_heart_rate" in ids and not set(ids) & set(OWN_IDS)


def test_low_slot_coverage_nulls_sleep_and_the_previous_night(ring_days, switch):
    switch(["sleep", "readiness"])
    own = _block(date(2026, 12, 26))
    assert own["sleep"]["score"] is None and own["sleep"]["reason"] == "Not enough data: total sleep"
    assert {c["key"]: c["score"] for c in own["sleep"]["contributors"]}["total_sleep"] is None
    previous = {c["key"]: c["score"] for c in own["readiness"]["contributors"]}["previous_night"]
    assert previous is None and own["readiness"]["contributors"]  # readiness itself still has its inputs


def test_nights_reach_back_no_further_than_the_lookback_before_the_cutover(ring_days):
    from backend.src.database import engine

    with engine.connect() as conn:
        found = own_scores.nights(conn, date(2026, 1, 1), LAST)
        assert date(2026, 8, 1) not in found and date(2026, 11, 2) in found  # 8-01 is 122 days before
        assert own_scores.nights(conn, date(2026, 11, 1), date(2026, 12, 1)) == {}  # nothing after the cutover
        found = own_scores.nights(conn, LAST, LAST)  # start after the cutover: start - 88 days = 09-25
        assert date(2026, 9, 25) in found and date(2026, 9, 24) not in found
