"""
The insights engine against the synthetic export: it must find the planted effects
(KNOWN_EFFECTS in backend/src/devtools/synthetic_export.py) and serve them over the API.
"""
from datetime import date, datetime, timedelta

import pytest

from backend.src import insights
from backend.src.devtools.synthetic_export import KNOWN_EFFECTS, TAG_CODES

ALCOHOL = KNOWN_EFFECTS["alcohol"]["tag_type_code"]
LATE_MEAL = KNOWN_EFFECTS["late_meal"]["tag_type_code"]


def _effect(tag_result, code, metric):
    tag = next(t for t in tag_result["tags"] if t["code"] == code)
    return next(e for e in tag["effects"] if e["id"] == metric)


@pytest.fixture(scope="module")
def full_range(seeded_db):
    return seeded_db["start"], seeded_db["end"]


@pytest.fixture(scope="module")
def tags_full(full_range):
    return insights.tag_impact(*full_range)


# --- Planted effects -----------------------------------------------------------------------------

def test_alcohol_lowers_hrv_with_high_confidence(tags_full):
    hrv = _effect(tags_full, ALCOHOL, "night.average_hrv")
    assert hrv["diff"] < 0 and hrv["ci_high"] < 0
    assert -28 < hrv["pct"] < -10  # planted: -18%
    assert hrv["confidence"] == "high"
    assert hrv["good"] is False
    assert hrv["n_with"] >= 30 and hrv["n_without"] >= 100
    assert hrv["effect_size"] <= -0.5


def test_alcohol_other_planted_effects(tags_full):
    rhr = _effect(tags_full, ALCOHOL, "night.lowest_heart_rate")
    assert 3 <= rhr["diff"] <= 7 and rhr["confidence"] == "high"  # planted: +5 bpm
    deep = _effect(tags_full, ALCOHOL, "night.deep_sleep")
    assert deep["pct"] < -10 and deep["confidence"] == "high"  # planted: -20%
    readiness = _effect(tags_full, ALCOHOL, "readiness.score")
    assert readiness["diff"] < -5  # planted: about -9


def test_late_meal_raises_latency(tags_full):
    latency = _effect(tags_full, LATE_MEAL, "night.latency")
    assert 7 <= latency["diff"] <= 17  # planted: +12 min
    assert latency["ci_low"] > 0 and latency["confidence"] == "high"


def test_tag_impact_shape_and_sorting(tags_full):
    assert tags_full["tags"], "expected tags"
    counts = [t["count"] for t in tags_full["tags"]]
    assert counts == sorted(counts, reverse=True)
    for tag in tags_full["tags"]:
        assert tag["count"] >= 3 and tag["label"]
        sizes = [abs(e["effect_size"]) for e in tag["effects"] if e["effect_size"] is not None]
        assert sizes == sorted(sizes, reverse=True)
        assert set(tag) == {"code", "label", "count", "excluded_days", "effects"}
        for e in tag["effects"]:
            assert set(e) == {"id", "label", "unit", "with_mean", "without_mean", "diff", "raw_diff", "pct",
                              "effect_size", "ci_low", "ci_high", "n_with", "n_without", "confidence", "good"}
            assert e["confidence"] in ("high", "medium", "low")
            assert e["ci_low"] <= e["diff"] <= e["ci_high"] or e["confidence"] == "low"
            assert e["n_with"] >= 3 and e["n_without"] >= 3


def test_weekday_confound_is_removed(tags_full):
    # Sauna is logged on Sunday evenings and Sundays have fewer steps anyway: compared with other
    # Sundays the "effect" on steps mostly vanishes and is no longer trusted.
    for metric in ("activity.steps", "activity.score"):
        effect = _effect(tags_full, TAG_CODES["sauna"], metric)
        assert effect["confidence"] in ("low", "medium")
        assert abs(effect["diff"]) < 0.6 * abs(effect["raw_diff"])


def test_illness_confound_is_removed(tags_full):
    # Caffeine is (by chance) logged on some illness nights; with illness days left out its
    # apparent effect on body temperature goes away.
    effect = _effect(tags_full, TAG_CODES["caffeine"], "readiness.temperature_deviation")
    assert effect["confidence"] == "low"
    assert effect["diff"] < 0.5 * effect["raw_diff"]


def test_real_effects_survive_adjustment(tags_full):
    caffeine_latency = _effect(tags_full, TAG_CODES["caffeine"], "night.latency")
    assert caffeine_latency["confidence"] == "high" and caffeine_latency["diff"] > 2  # planted: +6 min
    assert _effect(tags_full, TAG_CODES["caffeine"], "night.efficiency")["confidence"] == "high"
    alcohol = _effect(tags_full, ALCOHOL, "night.average_hrv")
    assert alcohol["raw_diff"] < 0 and alcohol["diff"] == pytest.approx(alcohol["raw_diff"], rel=0.25)


def test_illness_days_excluded_except_for_sick_tags(full_range, tags_full):
    start, end = full_range
    ill = set()
    for e in insights.anomalies(start, end)["events"]:
        if e["kind"] == "possible_illness":
            d0, d1 = date.fromisoformat(e["start"]), date.fromisoformat(e["end"])
            ill |= {d0 + timedelta(days=k) for k in range((d1 - d0).days + 1) if start <= d0 + timedelta(days=k) <= end}
    assert len(ill) >= 6
    assert all(t["excluded_days"] == len(ill) for t in tags_full["tags"])

    # A "Sick" tag logged on the evenings before the illness nights keeps those days.
    from backend.src.database import SessionLocal
    from backend.src.models import Tag

    with SessionLocal() as db:
        for d in sorted(ill):
            evening = datetime.combine(d - timedelta(days=1), datetime.min.time()) + timedelta(hours=21)
            db.add(Tag(id=f"test-sick-{d}", start_time=evening, end_time=evening, tag_type_code="tag_generic_sick"))
        db.commit()
    try:
        sick = next(t for t in insights.tag_impact(start, end)["tags"] if t["code"] == "tag_generic_sick")
        assert sick["label"] == "Sick" and sick["excluded_days"] == 0
        hrv = next(e for e in sick["effects"] if e["id"] == "night.average_hrv")
        assert hrv["diff"] < 0 and hrv["ci_high"] < 0
        assert hrv["confidence"] == "medium"  # clear, but fewer than 10 tagged nights
        temp = next(e for e in sick["effects"] if e["id"] == "readiness.temperature_deviation")
        assert temp["diff"] > 0.4
    finally:
        with SessionLocal() as db:
            db.query(Tag).filter(Tag.id.like("test-sick-%")).delete(synchronize_session=False)
            db.commit()
    assert all(t["code"] != "tag_generic_sick" for t in insights.tag_impact(start, end)["tags"])


def test_tag_impact_is_deterministic(full_range, tags_full):
    insights.invalidate_cache()
    assert insights.tag_impact(*full_range) == tags_full


def test_tag_impact_respects_ids(full_range):
    result = insights.tag_impact(*full_range, ids=["night.average_hrv"])
    for tag in result["tags"]:
        assert [e["id"] for e in tag["effects"]] in ([], ["night.average_hrv"])


def test_two_illness_episodes_found(full_range):
    start, end = full_range
    days = (end - start).days + 1
    events = insights.anomalies(start, end)["events"]
    illness = sorted((e for e in events if e["kind"] == "possible_illness"), key=lambda e: e["start"])
    assert len(illness) == 2
    for event, frac in zip(illness, (0.35, 0.75)):
        expected = start + timedelta(days=int(days * frac))
        assert abs((date.fromisoformat(event["start"]) - expected).days) <= 2
        assert event["days"] >= 2
        assert "readiness.temperature_deviation" in event["metrics"]
        assert event["summary"].startswith("Possible illness") and event["summary"].endswith(".")


def test_events_do_not_double_count_illness(full_range):
    events = insights.anomalies(*full_range)["events"]
    ill_days = set()
    for e in events:
        if e["kind"] == "possible_illness":
            ill_days |= {e["start"], e["end"]}
    for e in events:
        assert set(e) == {"kind", "start", "end", "days", "metrics", "summary"}
        assert e["kind"] in ("possible_illness", "poor_recovery", "great_recovery")
        if e["kind"] != "possible_illness":
            assert e["start"] not in ill_days and e["end"] not in ill_days


def test_anomalies_default_window_and_shape(seeded_db):
    result = insights.anomalies()
    end = seeded_db["end"]
    assert set(result) == {"anomalies", "events", "counts"}
    for a in result["anomalies"]:
        assert set(a) == {"day", "id", "label", "unit", "value", "baseline", "z", "direction", "good",
                          "tags", "event", "explained"}
        assert abs(a["z"]) >= 2.5
        assert (end - timedelta(days=59)).isoformat() <= a["day"] <= end.isoformat()
        assert a["direction"] == ("up" if a["z"] > 0 else "down")
        assert a["id"] in insights.KEY_METRICS
        assert a["explained"] == (bool(a["tags"]) or a["event"] is not None)
    counts = result["counts"]
    assert counts["total"] == counts["explained"] + counts["unexplained"] == len(result["anomalies"])
    assert counts["explained"] == sum(a["explained"] for a in result["anomalies"])


def test_anomalies_ranked_unexplained_first(full_range):
    result = insights.anomalies(*full_range, limit=1000)
    ranked = [(a["explained"], -abs(a["z"])) for a in result["anomalies"]]
    assert ranked == sorted(ranked)
    assert result["counts"]["unexplained"] > 0 and result["counts"]["explained"] > 0
    explained = [a for a in result["anomalies"] if a["explained"]]
    # Planted causes are recognised: alcohol / late meal nights and the illness episodes.
    assert any("Alcohol" in a["tags"] and a["id"] == "night.average_hrv" and a["direction"] == "down"
               for a in explained)
    assert any("Late meal" in a["tags"] and a["id"] == "night.latency" for a in explained)
    assert any(a["event"] == "possible_illness" and a["id"] == "readiness.temperature_deviation" for a in explained)
    for a in explained:
        if a["tags"] and a["event"] is None:
            assert a["good"] is not True or a["id"] in ("night.latency", "night.efficiency")


def test_anomalies_min_z_and_limit(full_range):
    everything = insights.anomalies(*full_range, limit=1000)
    strict = insights.anomalies(*full_range, min_z=3.5, limit=5)
    assert len(strict["anomalies"]) <= 5
    assert all(abs(a["z"]) >= 3.5 for a in strict["anomalies"])
    assert strict["counts"]["total"] < everything["counts"]["total"]
    assert strict["counts"]["total"] == sum(abs(a["z"]) >= 3.5 for a in everything["anomalies"])
    assert len(insights.anomalies(*full_range)["anomalies"]) == min(50, everything["counts"]["total"])


def test_baselines_latest_day(seeded_db):
    result = insights.baselines()
    assert result["day"] == seeded_db["end"].isoformat() and result["window_days"] == 28
    assert [m["id"] for m in result["metrics"]] == list(insights.KEY_METRICS)
    for m in result["metrics"]:
        assert m["n"] >= 7 and m["status"] in ("above", "below", "normal")
        assert m["low"] <= m["baseline"] <= m["high"]
        if m["status"] == "normal":
            assert m["good"] is None and abs(m["z"]) < 1.5
    hrv = next(m for m in result["metrics"] if m["id"] == "night.average_hrv")
    assert 45 < hrv["baseline"] < 65


def test_baseline_series_band(full_range):
    start, end = full_range
    series = insights.baseline_series("night.average_hrv", start, end)
    points = series["points"]
    assert len(points) == (end - start).days + 1 and series["unit"] == "ms"
    assert all(p["baseline"] is None for p in points[:7])  # fewer than 7 earlier days
    assert all(p["baseline"] is not None for p in points[7:])
    assert all(p["low"] <= p["baseline"] <= p["high"] for p in points[7:])


def test_weekly_summary_default(seeded_db):
    summary = insights.weekly_summary()
    end = seeded_db["end"]
    assert summary["week_end"] == end.isoformat()
    assert summary["week_start"] == (end - timedelta(days=6)).isoformat()
    assert summary["headline"] and summary["sentences"]
    assert all(isinstance(s, str) and s.endswith(".") for s in summary["sentences"])
    assert any(s.startswith("Your HRV averaged") for s in summary["sentences"])
    for h in summary["highlights"]:
        assert h["kind"] in ("metric", "event", "best_night", "worst_night", "tag", "anomaly") and h["text"]
    metric = next(m for m in summary["metrics"] if m["id"] == "night.average_hrv")
    assert set(metric) == {"id", "label", "unit", "mean", "prev_mean", "baseline", "pct_vs_baseline"}
    assert insights.weekly_summary() == summary  # deterministic


def test_weekly_summary_flags_illness_week(full_range):
    start, end = full_range
    days = (end - start).days + 1
    week_end = start + timedelta(days=int(days * 0.75) + 3)
    summary = insights.weekly_summary(week_end)
    assert summary["headline"] == "Your body may have been fighting something this week."
    assert any(h["kind"] == "event" for h in summary["highlights"])
    assert any(s.startswith("Possible illness") for s in summary["sentences"])


# --- String parameters (as the phone's screens pass them) ----------------------------------------

@pytest.mark.parametrize("call, keys", [
    (lambda: insights.baselines(), {"day", "window_days", "metrics"}),
    (lambda: insights.baselines("2026-11-01", "sleep.score,night.average_hrv"), {"day", "window_days", "metrics"}),
    (lambda: insights.baseline_series("sleep.score"), {"id", "label", "unit", "points"}),
    (lambda: insights.anomalies(), {"anomalies", "events", "counts"}),
    (lambda: insights.anomalies(None, None, "3", "5"), {"anomalies", "events", "counts"}),
    (lambda: insights.tag_impact(None, None, "night.average_hrv"), {"tags"}),
    (lambda: insights.weekly_summary(), {"week_start", "week_end", "headline", "sentences", "highlights", "metrics"}),
    (lambda: insights.weekly_summary("2026-10-15"), {"week_start", "week_end", "headline", "sentences"}),
])
def test_string_parameters(seeded_db, call, keys):
    assert keys <= set(call())


def test_anomaly_params_as_strings(seeded_db):
    body = insights.anomalies(None, None, "3", "5")
    assert len(body["anomalies"]) <= 5 and all(abs(a["z"]) >= 3 for a in body["anomalies"])


@pytest.mark.parametrize("call", [
    lambda: insights.baselines("yesterday"),
    lambda: insights.baselines(None, "sleep.score,nope"),
    lambda: insights.baseline_series(None),
    lambda: insights.baseline_series("nope"),
    lambda: insights.baseline_series("sleep.score", "2026-11-30", "2026-01-01"),
    lambda: insights.anomalies("2026-13-01"),
    lambda: insights.anomalies("1990-01-01", "2026-01-01"),
    lambda: insights.anomalies(None, None, "abc"),
    lambda: insights.anomalies(None, None, "0.5"),
    lambda: insights.anomalies(None, None, None, "0"),
    lambda: insights.anomalies(None, None, None, "2.5"),
    lambda: insights.tag_impact(None, "30-11-2026"),
    lambda: insights.tag_impact(None, None, ",bad.metric"),
    lambda: insights.weekly_summary("soon"),
])
def test_invalid_params_raise_insights_error(seeded_db, call):
    with pytest.raises(insights.InsightsError) as raised:
        call()
    assert str(raised.value)
