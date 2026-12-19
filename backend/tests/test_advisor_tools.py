"""
The advisor's tools: schemas, argument coercion/validation, dispatch and truncation.

Series and list_metrics run on the synthetic data (`seeded_db`). The data API and the insights
engine are replaced with fakes here, so these tests only cover how the tools call them and
shape their results.
"""
import json
import sys
import types
from datetime import date

import pytest

from backend.src.advisor import tools
from backend.src.advisor.tools import MODEL_LIMIT_BYTES, UI_LIMIT_BYTES, execute, fit_json

CONTRACT_TOOLS = {
    "list_metrics", "get_metric_series", "get_day", "get_night", "get_baselines", "find_correlations",
    "tag_impact", "compare_periods", "find_anomalies", "weekly_summary", "run_sql",
}


@pytest.fixture
def fake_module(monkeypatch):
    """Installs a fake backend.src.<name> module with the given functions."""
    import backend.src as package

    def install(name, **functions):
        module = types.ModuleType(f"backend.src.{name}")
        for fn_name, fn in functions.items():
            setattr(module, fn_name, fn)
        monkeypatch.setitem(sys.modules, f"backend.src.{name}", module)
        monkeypatch.setattr(package, name, module, raising=False)
        return module

    return install


def _record(calls, result):
    def fn(*args, **kwargs):
        calls.append((args, kwargs))
        return result(*args, **kwargs) if callable(result) else result

    return fn


# --- Schemas and validation ----------------------------------------------------------------

def test_tool_specs_match_the_contract():
    specs = tools.tool_specs()
    assert {s["function"]["name"] for s in specs} == CONTRACT_TOOLS
    for spec in specs:
        assert spec["type"] == "function"
        params = spec["function"]["parameters"]
        assert params["type"] == "object"
        assert set(params["required"]) <= set(params["properties"])
        assert spec["function"]["description"]
    json.dumps(specs)  # serializable as-is for Ollama


def test_series_arguments_are_coerced():
    tool = tools.TOOLS["get_metric_series"]
    args = tools.validate(tool, {"metric_ids": "hrv, sleep_score", "start": "2026-11-01",
                                 "end": "2026-11-30T00:00:00", "agg": "Weekly"})
    assert args == {"metric_ids": ["night.average_hrv", "sleep.score"], "start": date(2026, 11, 1),
                    "end": date(2026, 11, 30), "agg": "week"}
    # Aliased names, a JSON-encoded list and a JSON string of arguments.
    args = tools.validate(tool, json.dumps({"metric_id": '["night.average_hrv"]'}))
    assert args == {"metric_ids": ["night.average_hrv"]}
    # Empty optional values are dropped instead of failing.
    assert tools.validate(tool, {"metric_ids": ["steps"], "start": None, "end": ""}) == {
        "metric_ids": ["activity.steps"]}


def test_other_argument_kinds():
    assert tools.validate(tools.TOOLS["find_correlations"], {"target": "readiness", "lag": "1"}) == {
        "target": "readiness.score", "lag": 1}
    assert tools.validate(tools.TOOLS["get_day"], {"date": "2026/11/03"}) == {"day": date(2026, 11, 3)}
    assert tools.validate(tools.TOOLS["list_metrics"], {"category": "Night"}) == {"category": "night"}


@pytest.mark.parametrize(
    ("name", "args", "message"),
    [
        ("get_metric_series", {}, "Missing required argument 'metric_ids'"),
        ("get_metric_series", {"metric_ids": ["night.avg_hrv"]}, "Did you mean"),
        ("get_metric_series", {"metric_ids": ["sleep.score"], "agg": "hourly"}, "must be one of"),
        ("get_metric_series", {"metric_ids": [f"m{i}" for i in range(7)]}, "Unknown metric"),
        ("get_metric_series", {"metric_ids": ["sleep.score"], "start": "last tuesday"}, "must be a date"),
        ("get_day", {"day": "2026-02-30"}, "must be a date"),
        ("find_correlations", {"target": "sleep.score", "lag": 2}, "must be one of"),
        ("find_correlations", {"target": "sleep.score", "lag": "soon"}, "whole number"),
        ("compare_periods", {"a_start": "2026-11-01"}, "Missing required argument 'a_end'"),
        ("list_metrics", "not json", "JSON object"),
        ("list_metrics", ["a"], "JSON object"),
    ],
)
def test_invalid_arguments_are_reported_to_the_model(name, args, message):
    result = execute(name, args)
    assert result.ok is False and result.invalid is True
    assert message in result.summary
    assert "Expected:" in json.loads(result.model_text)["error"]


def test_too_many_metrics():
    result = execute("get_metric_series", {"metric_ids": [
        "sleep.score", "readiness.score", "activity.score", "activity.steps", "night.average_hrv",
        "night.total_sleep", "night.deep_sleep"]})
    assert result.invalid and "at most 6" in result.summary


def test_unknown_tool():
    result = execute("drop_tables", {})
    assert result.invalid and not result.ok
    assert "Available tools" in result.summary


# --- Tools on the synthetic data -------------------------------------------------------------

def test_list_metrics(seeded_db):
    result = execute("list_metrics", {})
    assert result.ok
    payload = json.loads(result.model_text)
    assert payload["data_range"] == {"first": seeded_db["start"].isoformat(), "last": seeded_db["end"].isoformat()}
    assert "night.average_hrv: HRV (night average) [ms]" in payload["metrics"]["night"]
    only_night = json.loads(execute("list_metrics", {"category": "night"}).model_text)
    assert list(only_night["metrics"]) == ["night"]


def test_metric_series_values_and_stats(seeded_db):
    from backend.src.metric_catalog import load_daily

    end = seeded_db["end"]
    start = date.fromordinal(end.toordinal() - 29)
    result = execute("get_metric_series", {"metric_ids": ["hrv"], "start": start.isoformat(), "end": end.isoformat()})
    assert result.ok and not result.truncated
    block = json.loads(result.model_text)["metrics"]["night.average_hrv"]
    expected = load_daily(["night.average_hrv"], start, end)["night.average_hrv"].dropna()
    assert block["n"] == len(expected)
    assert block["values"][end.isoformat()] == round(expected.iloc[-1])
    assert block["max"]["v"] == round(expected.max())
    assert block["mean"] == round(expected.mean(), 1)
    assert "trend_per_week" in block and block["unit"] == "ms"
    assert result.data["kind"] == "series"
    assert len(result.data["series"][0]["points"]) == 30


def test_metric_series_defaults_to_the_last_30_days(seeded_db):
    payload = json.loads(execute("get_metric_series", {"metric_ids": ["sleep.score"]}).model_text)
    assert payload["end"] == seeded_db["end"].isoformat()
    assert (date.fromisoformat(payload["end"]) - date.fromisoformat(payload["start"])).days == 29


def test_long_series_fall_back_to_coarser_values_within_limits(seeded_db):
    args = {"metric_ids": ["night.average_hrv", "sleep.score", "night.bedtime", "activity.steps",
                           "readiness.score", "night.total_sleep"],
            "start": seeded_db["start"].isoformat(), "end": seeded_db["end"].isoformat()}
    result = execute("get_metric_series", args)
    assert result.ok
    assert len(result.model_text.encode()) <= MODEL_LIMIT_BYTES
    payload = json.loads(result.model_text)
    assert payload["agg"] in ("week", "month") or "statistics only" in payload["note"]
    assert "note" in payload
    # Bedtime is shown as a clock time, not as hours after 18:00.
    assert ":" in payload["metrics"]["night.bedtime"]["mean"]
    assert result.data is not None and len(json.dumps(result.data).encode()) <= UI_LIMIT_BYTES


def test_weekly_values_stay_inside_the_range(seeded_db):
    result = execute("get_metric_series", {"metric_ids": ["hrv"], "start": "2026-10-01", "end": "2026-10-31",
                                           "agg": "week"})
    keys = list(json.loads(result.model_text)["metrics"]["night.average_hrv"]["values"])
    assert keys[0] == "2026-10-01"  # a Thursday: the partial week is labelled with the range start
    assert all(date.fromisoformat(k).weekday() == 0 for k in keys[1:])


def test_series_range_checks(seeded_db):
    result = execute("get_metric_series", {"metric_ids": ["sleep.score"], "start": "2026-11-30", "end": "2026-11-01"})
    assert result.invalid and "on or before" in result.summary
    empty = execute("get_metric_series", {"metric_ids": ["sleep.score"], "start": "2001-01-01", "end": "2001-01-31"})
    assert empty.ok and "No data" in json.loads(empty.model_text)["note"]


def test_run_sql_tool(seeded_db):
    result = execute("run_sql", {"query": "SELECT day, score FROM sleep ORDER BY day DESC LIMIT 2"})
    assert result.ok
    payload = json.loads(result.model_text)
    assert payload["columns"] == ["day", "score"] and payload["row_count"] == 2
    assert result.data["kind"] == "table"
    blocked = execute("run_sql", {"query": "DELETE FROM sleep"})
    assert blocked.invalid and "read-only" in blocked.summary
    # 200 rows of sessions are cut to fit ~4 KB for the model.
    big = execute("run_sql", {"query": "SELECT id, day, start_time, end_time, type FROM sleep_session"})
    assert big.ok and big.truncated
    assert len(big.model_text.encode()) <= MODEL_LIMIT_BYTES
    assert json.loads(big.model_text)["truncated"]


# --- Tools backed by the data API and insights (faked) -----------------------------------

def test_get_day_calls_the_data_api(fake_module, seeded_db):
    calls = []
    day_result = {
        "day": "2026-11-29", "prev_day": "2026-11-28", "next_day": "2026-11-30",
        "scores": {"sleep": {"score": 73, "contributors": [{"key": "deep_sleep", "label": "Deep", "value": 82}]},
                   "readiness": {"score": 70, "contributors": [], "temperature_deviation": -0.1},
                   "activity": {"score": None, "contributors": []}},
        "metrics": {"night.average_hrv": 47.0, "night.bedtime": 5.25, "sleep.deep_sleep": 82,
                    "sleep.score": 73, "activity.steps": None},
        "night": {"session_id": "s1", "bedtime_start": "2026-11-28T23:15:00", "total_sleep_s": 25800,
                  "latency_s": 900, "efficiency": 95},
        "tags": [], "night_tags": [{"id": "t", "code": "tag_generic_alcohol", "label": "Alcohol",
                                    "start_time": "2026-11-28T19:30:00", "end_time": None}],
        "workouts": [], "resilience": "solid",
    }
    fake_module("data_api", get_day=_record(calls, day_result))
    result = execute("get_day", {"day": "latest"})
    assert result.ok
    assert calls == [((seeded_db["end"].isoformat(),), {})]  # 'latest' -> the last data day
    payload = json.loads(result.model_text)
    assert payload["scores"]["sleep"]["contributors"] == {"deep_sleep": 82}
    assert payload["metrics"] == {"HRV (night average) [ms]": 47, "Bedtime [clock time]": "23:15"}
    assert payload["night"] == {"bedtime_start": "23:15", "total_sleep_h": 7.17, "latency_min": 15,
                                "efficiency": 95}
    assert payload["tags_affecting_last_night"][0]["label"] == "Alcohol"
    assert result.data == {"kind": "day", "day": "2026-11-29",
                           "scores": {"sleep": 73, "readiness": 70, "activity": None}}


def test_get_day_marks_own_contributors_that_are_not_counted(fake_module, seeded_db):
    contributors = [{"key": "resting_hr", "label": "Resting heart rate", "score": 80},
                    {"key": "early_hrv", "label": "Early-night HRV (not counted)", "score": 60}]
    day_result = {"day": "2026-11-29", "own_scores": {"version": "v", "readiness": {
        "id": "own.readiness_score", "score": 80, "contributors": contributors}}}
    fake_module("data_api", get_day=_record([], day_result))
    payload = json.loads(execute("get_day", {"day": "latest"}).model_text)
    assert payload["own_scores"]["readiness"]["contributors"] == {"resting_hr": 80, "early_hrv (not counted)": 60}


def test_data_api_errors_map_to_failures_or_invalid_args(fake_module):
    class NotFound(LookupError):
        status_code = 404

    def missing(day):
        raise NotFound(f"No data for {day}.")

    def bad(day):
        raise ValueError("Invalid day")

    fake_module("data_api", get_day=missing, get_night=bad)
    result = execute("get_day", {"day": "2020-01-01"})
    assert not result.ok and not result.invalid and result.summary == "No data for 2020-01-01."
    result = execute("get_night", {"day": "2020-01-01"})
    assert result.invalid and "Invalid day" in result.summary


def test_missing_module_is_a_failure_not_a_crash(monkeypatch):
    import backend.src as package

    monkeypatch.setitem(sys.modules, "backend.src.insights", None)  # import raises ImportError
    monkeypatch.delattr(package, "insights", raising=False)
    result = execute("weekly_summary", {})
    assert not result.ok and not result.invalid
    assert "isn't available" in result.summary


def test_unexpected_errors_stay_private(fake_module):
    def boom(*args, **kwargs):
        raise RuntimeError("secret value 72 bpm")

    fake_module("insights", weekly_summary=boom)
    result = execute("weekly_summary", {})
    assert not result.ok
    assert "72" not in result.model_text and "RuntimeError" in result.summary


def test_get_night_condenses_the_hypnogram(fake_module):
    hypnogram = ([{"t": f"2026-11-29T23:{m:02d}:00", "stage": "awake"} for m in (0, 5)]
                 + [{"t": f"2026-11-29T23:{m:02d}:00", "stage": "light"} for m in (10, 15, 20)]
                 + [{"t": "2026-11-29T23:25:00", "stage": "deep"}])
    night = {"day": "2026-11-30", "prev_day": None, "next_day": None, "sessions": [{
        "id": "s", "type": "long_sleep", "is_main": True, "bedtime_start": "2026-11-29T23:00:00",
        "bedtime_end": "2026-11-29T23:30:00",
        "summary": {"total_sleep_s": 1200, "deep_s": 300, "awake_s": 600, "average_hrv": 50},
        "hypnogram": hypnogram,
        "heart_rate": [{"t": "2026-11-29T23:00:00", "v": 60}, {"t": "2026-11-29T23:30:00", "v": 56},
                       {"t": "2026-11-30T00:05:00", "v": None}],
        "hrv": [], "movement": [{"t": "2026-11-29T23:00:00", "v": 1}] * 500}]}
    fake_module("data_api", get_night=lambda day: night)
    result = execute("get_night", {"day": "2026-11-30"})
    assert result.ok
    session = json.loads(result.model_text)["sessions"][0]
    assert session["stages"] == [["23:00", "awake", 10], ["23:10", "light", 15], ["23:25", "deep", 5]]
    assert session["heart_rate_hourly_bpm"] == {"23:00": 58}
    assert session["summary"] == {"total_sleep_h": 0.33, "deep_h": 0.08, "awake_min": 10, "average_hrv": 50}
    assert "movement" not in result.model_text
    assert result.data["stages"] == session["stages"]


def test_insights_tools_pass_dates(fake_module, seeded_db):
    calls = {}

    def recorder(name, result):
        def fn(*args, **kwargs):
            calls[name] = (args, kwargs)
            return result

        return fn

    fake_module(
        "insights",
        baselines=recorder("baselines", {"day": "2026-11-30", "window_days": 28, "metrics": [
            {"id": "night.average_hrv", "label": "HRV", "unit": "ms", "value": 40.0, "baseline": 55.0,
             "low": 50.0, "high": 60.0, "z": -2.1, "status": "below", "good": False, "n": 28}]}),
        correlations=recorder("correlations", {"target": "sleep.score", "lag": 1, "n_days": 200, "results": [
            {"id": f"m{i}", "label": f"M{i}", "rho": 0.5 - i / 100, "n": 200, "ci_low": 0.1, "ci_high": 0.6,
             "p": 0.01, "strength": "moderate", "derived": False} for i in range(30)]}),
        tag_impact=recorder("tag_impact", {"tags": [{"code": "tag_generic_alcohol", "label": "Alcohol",
                                                     "count": 12, "effects": []}]}),
        compare=recorder("compare", {"a": {"start": "2026-11-24", "end": "2026-11-30", "days": 7},
                                     "b": {"start": "2026-11-17", "end": "2026-11-23", "days": 7},
                                     "metrics": [{"id": "sleep.score", "a_mean": 80.0, "b_mean": 82.0,
                                                  "diff": -2.0}],
                                     "series": {"sleep.score": {"a": [{"offset": 0, "v": 1}] * 50}}}),
        anomalies=recorder("anomalies", {
            "anomalies": [{"day": "2026-11-01", "z": 2.6}, {"day": "2026-11-02", "z": -4.0}],
            "events": [{"kind": "possible_illness", "summary": "Possible illness."}]}),
        weekly_summary=recorder("weekly_summary", {"week_start": "2026-11-24", "week_end": "2026-11-30",
                                                   "headline": "A steady week.", "sentences": ["S1"],
                                                   "highlights": [{"kind": "x", "text": "S1"}], "metrics": []}),
    )
    end = seeded_db["end"]

    base = execute("get_baselines", {"day": "2026-11-30", "metric_ids": ["hrv"]})
    assert base.ok and "HRV" in base.summary
    assert calls["baselines"] == ((date(2026, 11, 30),), {"ids": ["night.average_hrv"]})

    corr = execute("find_correlations", {"target": "sleep.score", "lag": 1})
    args, kwargs = calls["correlations"]
    assert args == ("sleep.score", seeded_db["start"], end) and kwargs == {"lag": 1}
    assert len(json.loads(corr.model_text)["results"]) == tools.MAX_LIST_ROWS

    assert execute("tag_impact", {}).ok
    assert calls["tag_impact"][0] == (seeded_db["start"], end)  # the last 365 days, clipped to the data
    comp = execute("compare_periods", {"a_start": "2026-11-24", "a_end": "2026-11-30",
                                       "b_start": "2026-11-17", "b_end": "2026-11-23"})
    assert calls["compare"][0] == (date(2026, 11, 24), date(2026, 11, 30), date(2026, 11, 17), date(2026, 11, 23))
    assert "series" not in json.loads(comp.model_text)

    anomalies = json.loads(execute("find_anomalies", {}).model_text)
    assert [a["day"] for a in anomalies["anomalies"]] == ["2026-11-02", "2026-11-01"]  # by |z|
    assert calls["anomalies"][0] == (date.fromordinal(end.toordinal() - 59), end)

    weekly = execute("weekly_summary", {"week_end": "2026-11-30"})
    assert weekly.summary == "A steady week."
    assert "highlights" not in json.loads(weekly.model_text)
    assert calls["weekly_summary"][0] == (date(2026, 11, 30),)


def test_compare_rejects_reversed_periods():
    result = execute("compare_periods", {"a_start": "2026-11-30", "a_end": "2026-11-24",
                                         "b_start": "2026-11-17", "b_end": "2026-11-23"})
    assert result.invalid and "a_start" in result.summary


# --- Truncation ------------------------------------------------------------------------------

def test_fit_json_shortens_lists_first():
    obj = {"title": "x", "groups": [{"name": f"g{i}", "rows": list(range(400))} for i in range(3)]}
    text, truncated = fit_json(obj, 1000)
    assert truncated and len(text.encode()) <= 1000
    parsed = json.loads(text)
    assert parsed["title"] == "x" and len(parsed["groups"]) == 3  # rows were cut, not the groups
    assert parsed["truncated"]


def test_fit_json_hard_cut_for_unsplittable_text():
    text, truncated = fit_json({"blob": "é" * 5000}, 300)
    assert truncated and len(text.encode()) <= 300 and text.endswith("[truncated]")


def test_small_results_are_untouched():
    assert fit_json({"a": [1, 2]}, 100) == ('{"a":[1,2]}', False)
