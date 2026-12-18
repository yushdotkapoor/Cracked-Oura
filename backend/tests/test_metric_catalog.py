"""The shared metric catalogue and loader, against the synthetic export."""
from datetime import timedelta

import pandas as pd

from backend.src.metric_catalog import CATALOG, SHARED, data_range, load_daily, load_tag_events


def test_every_metric_loads_with_values(seeded_db):
    start, end = seeded_db["start"], seeded_db["end"]
    assert data_range() == (start, end)
    df = load_daily(CATALOG.keys(), start, end)
    assert len(df) == (end - start).days + 1
    assert list(df.columns) == list(CATALOG)
    empty = [c for c in df.columns if df[c].isna().all()]
    assert empty == [mid for mid in CATALOG if mid not in SHARED]  # own scores: ring nights only, none here


def test_units_and_transforms(seeded_db):
    end = seeded_db["end"]
    df = load_daily(["night.total_sleep", "night.bedtime", "night.latency", "stress.resilience_level"],
                    end - timedelta(days=60), end)
    assert df["night.total_sleep"].between(4, 11).all()  # hours
    assert df["night.bedtime"].between(3, 9).all()  # hours after 18:00 -> 21:00..03:00
    assert df["night.latency"].between(0, 60).all()  # minutes
    assert set(df["stress.resilience_level"].dropna().unique()) <= {1, 2, 3, 4, 5}


def test_missing_days_are_nan_not_absent(seeded_db):
    end = seeded_db["end"]
    df = load_daily(["sleep.score"], end - timedelta(days=2), end + timedelta(days=3))
    assert len(df) == 6
    assert df["sleep.score"].iloc[-3:].isna().all()


def test_planted_alcohol_effect_is_visible(seeded_db):
    start, end = seeded_db["start"], seeded_db["end"]
    tags = load_tag_events(start, end)
    alcohol_nights = set(tags.loc[tags["label"] == "Alcohol", "night_day"])
    assert len(alcohol_nights) > 30
    hrv = load_daily(["night.average_hrv"], start, end)["night.average_hrv"]
    with_alcohol = hrv[hrv.index.isin(alcohol_nights)].mean()
    without = hrv[~hrv.index.isin(alcohol_nights)].mean()
    assert with_alcohol < without * 0.9
    assert isinstance(tags, pd.DataFrame)


def test_own_scores_featurize_nothing_without_a_ring(seeded_db, monkeypatch):
    from backend.src import data_api, scores

    calls = []
    monkeypatch.setattr(scores, "features", lambda *a, **k: calls.append(1))
    start, end = seeded_db["start"], seeded_db["end"]
    df = load_daily(["own.sleep_score", "own.readiness_score"], start, end)  # 240 export nights
    assert df.isna().all().all() and data_api.get_day(end.isoformat())["own_scores"] is None
    assert calls == []
