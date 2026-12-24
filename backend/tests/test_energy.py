"""
Our own calories and detected workouts (energy.py): the formulas and the bouts against examples worked by hand, the
profile and the show switch through the CLI, and what get_day, Today and the metric screen show of them. The database
holds a made-up ring with one full day of MET minutes. The profile is made up too: 70 kg, 175 cm, born 1990, male.
"""
import json
import os
from datetime import date, datetime, timedelta

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import text

from conftest import _empty_data_tables
from test_app_today import _shown as own_scores_shown

from backend.src import app_detail, app_view, cli, data_api, energy, insights
from backend.src.config import config_manager
from backend.src.energy import MINUTE, Profile
from backend.src.metric_catalog import load_daily
from backend.src.ring.db import sql_datetime

P = Profile(70, 175, 1990, "male")
ARGS = ("--weight-kg", "70", "--height-cm", "175", "--birth-year", "1990", "--sex", "male")
CUTOVER = datetime(2026, 12, 1, 20, 0)
DAY = date(2026, 12, 3)
T = datetime(2026, 12, 3, 10, 0)


# --- The formulas, by hand -----------------------------------------------------------------------------------------

def test_resting_energy_is_mifflin_st_jeor():
    # 10 x 70 + 6.25 x 175 - 5 x 36 + 5 = 700 + 1093.75 - 180 + 5
    assert energy.resting_kcal(P, DAY) == 1618.75
    # 10 x 60 + 6.25 x 165 - 5 x 36 - 161 = 600 + 1031.25 - 180 - 161
    assert energy.resting_kcal(Profile(60, 165, 1990, "female"), DAY) == 1290.25


def test_active_and_total_calories_by_hand():
    # One MET above rest costs 70 / 60 kcal a minute. 60 min at 4.0 MET: 60 x 3 x 70 / 60 = 210. 30 min at 1.5 count
    # (30 x 0.5 x 70 / 60 = 17.5); 30 min at 1.4 are not active but add to the total (30 x 0.4 x 70 / 60 = 14);
    # 0.9 is below rest and takes nothing off.
    mets = [4.0] * 60 + [1.5] * 30 + [1.4] * 30 + [0.9] * 500
    assert energy.active_kcal(mets, P) == pytest.approx(227.5)
    assert energy.total_kcal(mets, P, DAY) == pytest.approx(1618.75 + 227.5 + 14)
    assert energy.active_kcal([], P) == 0


def _minutes(*mets, start=T):
    return {start + i * MINUTE: m for i, m in enumerate(mets) if m is not None}


@pytest.mark.parametrize("mets, expected", [
    ([1.0] + [4.0] * 10 + [1.0], [(1, 11, 4.0)]),                               # ten minutes are enough
    ([4.0] * 9, []),                                                            # nine are not
    ([3.0] * 10, [(0, 10, 3.0)]), ([2.9] * 60, []),                             # the threshold is inclusive
    ([5.0] * 5 + [1.0] * 2 + [5.0] * 5, [(0, 12, (50 + 2) / 12)]),              # two easy minutes do not end a bout
    ([5.0] * 5 + [None] * 2 + [5.0] * 5, [(0, 12, 5.0)]),                       # nor two without a value
    ([5.0] * 6 + [1.0] * 3 + [5.0] * 6, []),                                    # three do: two bouts of six minutes
    ([3.0, 1.0, 1.0] * 5, []),                                                  # the mean must reach 3 MET as well
    ([4.0] * 10 + [1.0] * 5 + [6.0] * 12, [(0, 10, 4.0), (15, 27, 6.0)]),
])
def test_bouts_by_hand(mets, expected):
    assert energy.bouts(_minutes(*mets)) == [
        (T + a * MINUTE, T + b * MINUTE, pytest.approx(m)) for a, b, m in expected]


@pytest.mark.parametrize("change", [{"weight_kg": 29}, {"weight_kg": float("nan")}, {"height_cm": 1.75}, {"sex": "x"},
                                    {"birth_year": 2010}, {"birth_year": 1900}, {"birth_year": None}])
def test_a_profile_out_of_range_is_none(change):
    good = {"weight_kg": 70, "height_cm": 175, "birth_year": 1990, "sex": "male"}
    assert energy.make_profile(good, DAY) == P
    assert energy.make_profile({**good, **change}, DAY) is None
    assert energy.make_profile(None, DAY) is None and energy.make_profile({}, DAY) is None
    assert "male" not in repr(energy.make_profile(good, DAY))


# --- The database, the CLI and the screens ---------------------------------------------------------------------------

def _plant(conn, day: date, mets: list) -> None:
    """Bins of `mets` (MET or None a minute) from local midnight."""
    for at in range(0, len(mets), 5):
        values = {f"m{i}": None if m is None else round(m * 10) for i, m in enumerate(mets[at:at + 5])}
        stamp = datetime(day.year, day.month, day.day) + at * MINUTE
        conn.execute(text("INSERT INTO ring_met_5min VALUES (:t, :m0, :m1, :m2, :m3, :m4, 1)"),
                     {"t": sql_datetime(stamp), **values})


@pytest.fixture(scope="module")
def ring_days(app):
    """12-03 is whole: 1.0 MET, but 45 minutes at 5.0 from 18:00. 12-04 ends at 11:00, 12-05 has 9 h 55 min, and 12-01
    is the cutover's day. Heart rate: 60, but 140 from 18:00 to 18:45."""
    from backend.src.database import engine

    _empty_data_tables()
    with engine.begin() as conn:
        conn.execute(text("INSERT INTO ring_device (serial, created_at_ms, cutover_utc_ms, cutover_at) "
                          "VALUES ('MET00001', 1, 1764619200000, :c)"), {"c": sql_datetime(CUTOVER)})
        conn.execute(text("INSERT INTO sleep (id, day, score) VALUES ('s', '2026-11-20', 80)"))   # the first data day
        _plant(conn, date(2026, 12, 1), [1.0] * 1440)
        _plant(conn, DAY, [1.0] * 1080 + [5.0] * 45 + [1.0] * 315)
        _plant(conn, date(2026, 12, 4), [1.0] * 640 + [2.0] * 20)
        for i in range(288 * 4):
            t = datetime(2026, 12, 2) + i * timedelta(minutes=5)
            bpm = 140 if datetime(2026, 12, 3, 18) <= t < datetime(2026, 12, 3, 18, 45) else 60
            conn.execute(text("INSERT INTO heart_rate VALUES (:t, :b, 'awake', 1)"), {"t": sql_datetime(t), "b": bpm})
        _plant(conn, date(2026, 12, 5), [1.0] * 595)
    insights.invalidate_cache()
    yield TestClient(app, headers={"Authorization": "Bearer test-token"})
    _empty_data_tables()
    insights.invalidate_cache()


@pytest.fixture(autouse=True)
def clean_config(app):
    yield
    with config_manager._lock:
        conf = config_manager._load_file(config_manager.config_path)
        for key in (energy.CONFIG_KEY, energy.PROFILE_KEY):
            conf.pop(key, None)
        config_manager._save_file(config_manager.config_path, conf)


def _own(day=DAY):
    return data_api.get_day(day.isoformat())["own_energy"]


BOUT = {"start_time": "2026-12-03T18:00:00", "end_time": "2026-12-03T18:45:00", "minutes": 45, "average_met": 5.0,
        "average_heart_rate": 140}


def test_everything_is_hidden_until_shown(ring_days):
    assert cli.main(["energy", "set-profile", *ARGS]) == 0
    assert _own() is None
    page = app_view.today(DAY.isoformat(), None)
    assert "own.active_calories" not in json.dumps(page) and "workouts" not in [s["kind"] for s in page["sections"]]
    for mid in ("own.active_calories", "own.total_calories"):
        assert ring_days.get(f"/api/app/v1/metric/{mid}?end={DAY}").status_code == 404
    assert "own." not in json.dumps(app_detail.metrics())


def test_without_a_profile_calories_are_absent_and_workouts_are_not(ring_days):
    assert cli.main(["energy", "show", *energy.COMPONENTS]) == 0
    assert _own() == {"active_calories": None, "total_calories": None, "workouts": [BOUT]}
    assert load_daily(["own.active_calories", "own.total_calories"], DAY, DAY).isna().all().all()
    page = app_view.today(DAY.isoformat(), None)
    assert not [t for s in page["sections"] if s["kind"] == "tiles" for t in s["items"] if t["id"].startswith("own.")]
    body = ring_days.get(f"/api/app/v1/metric/own.active_calories?end={DAY}").json()
    assert body["current"]["value"] is None and body["stats"]["count"] == 0


def test_the_calories_of_a_whole_a_short_and_an_unfinished_day(ring_days):
    cli.main(["energy", "set-profile", *ARGS])
    cli.main(["energy", "show", "active_calories", "total_calories"])
    # 45 x 4 x 70 / 60 = 210; 1618.75 + 210 = 1828.75
    assert _own() == {"active_calories": 210, "total_calories": 1829, "workouts": None}
    # 12-04: 20 x 1 x 70 / 60 = 23.3, and it is over, because 12-05 has minutes.
    assert _own(date(2026, 12, 4)) == {"active_calories": 23, "total_calories": 1642, "workouts": None}
    # 12-05: 595 minutes are under the 600 a day needs. 12-01 is the cutover's day, 12-02 has no minutes.
    assert _own(date(2026, 12, 5)) == dict.fromkeys(energy.COMPONENTS)
    assert _own(date(2026, 12, 2)) == dict.fromkeys(energy.COMPONENTS)
    found = load_daily(["own.active_calories", "own.total_calories"], date(2026, 12, 1), date(2026, 12, 5))
    assert found["own.active_calories"].dropna().to_dict() == {DAY: 210, date(2026, 12, 4): 23}


def test_the_last_day_has_no_total_until_it_is_over(ring_days):
    from backend.src.database import engine

    cli.main(["energy", "set-profile", *ARGS])
    cli.main(["energy", "show", "active_calories", "total_calories"])
    with engine.begin() as conn:
        kept = conn.execute(text("SELECT * FROM ring_met_5min WHERE timestamp >= '2026-12-05'")).fetchall()
        conn.execute(text("DELETE FROM ring_met_5min WHERE timestamp >= '2026-12-05'"))
    try:
        assert _own(date(2026, 12, 4)) == {"active_calories": 23, "total_calories": None, "workouts": None}
    finally:
        with engine.begin() as conn:
            for r in kept:
                conn.exec_driver_sql("INSERT INTO ring_met_5min VALUES (?, ?, ?, ?, ?, ?, ?)", tuple(r))


def test_today_and_the_metric_screen_mark_them_as_ours(ring_days):
    cli.main(["energy", "set-profile", *ARGS])
    cli.main(["energy", "show", *energy.COMPONENTS])
    res = ring_days.get(f"/api/app/v1/today?day={DAY}")
    sections = {s["kind"]: s for s in res.json()["sections"]}
    tiles = {t["id"]: t for t in sections["tiles"]["items"]}
    assert (tiles["own.active_calories"]["display"], tiles["own.active_calories"]["note"]) == (
        "210 kcal", "Our own estimate")
    assert (tiles["own.total_calories"]["display"], tiles["own.total_calories"]["note"]) == (
        "1,829 kcal", "Our own estimate")
    workout, = sections["workouts"]["items"]
    assert (workout["label"], workout["time"], workout["display"], workout["source"]) == (
        "Active bout (our own estimate)", "18:00", "45m · 5.0 MET · 140 bpm", "own")
    body = ring_days.get(f"/api/app/v1/metric/own.active_calories?end={DAY}").json()
    assert body["current"]["value"] == 210 and "not Oura's number" in body["description"]
    assert body["contributors"] == []
    # A workout of Oura's on the day wins.
    detail = data_api.get_day(DAY.isoformat())
    detail["workouts"] = [{"id": "w", "activity": "running", "intensity": None, "start_time": "2026-12-03T18:00:00",
                           "end_time": "2026-12-03T18:30:00", "calories": None, "distance": None}]
    assert [w["label"] for w in app_view._workouts(detail)["items"]] == ["Running"]


def test_the_own_scores_answer_is_the_same_with_everything_shown(ring_days):
    with own_scores_shown("sleep", "readiness", "activity"):
        before = data_api.get_day(DAY.isoformat())
        cli.main(["energy", "set-profile", *ARGS])
        cli.main(["energy", "show", *energy.COMPONENTS])
        after = data_api.get_day(DAY.isoformat())
    assert before.pop("own_energy") is None and after.pop("own_energy")
    assert after == before


def test_a_new_profile_reaches_the_cached_snapshot(ring_days):
    cli.main(["energy", "show", "active_calories"])
    cli.main(["energy", "set-profile", *ARGS])
    ids = ["own.active_calories"]
    assert insights.baselines(DAY, ids, allow_own=True)["metrics"][0]["value"] == 210
    cli.main(["energy", "set-profile", "--weight-kg", "140", *ARGS[2:]])
    assert insights.baselines(DAY, ids, allow_own=True)["metrics"][0]["value"] == 420


def test_a_bout_across_midnight_is_whole_and_belongs_to_its_first_day(ring_days):
    from backend.src.database import engine

    with engine.connect() as conn:
        minutes = _minutes(*[4.0] * 20, start=datetime(2026, 12, 6, 23, 50))
        for t, m in minutes.items():
            conn.execute(text("INSERT INTO ring_met_5min VALUES (:t, :m, NULL, NULL, NULL, NULL, 1)"),
                         {"t": sql_datetime(t), "m": round(m * 10)})
        assert energy.workouts(conn, date(2026, 12, 6)) == [{
            "start_time": "2026-12-06T23:50:00", "end_time": "2026-12-07T00:10:00", "minutes": 20, "average_met": 4.0,
            "average_heart_rate": None}]
        assert energy.workouts(conn, date(2026, 12, 7)) == []
        conn.rollback()


def test_the_cli_never_repeats_the_profile(ring_days, capsys, caplog):
    assert cli.main(["energy", "set-profile", "--weight-kg", "71.25", *ARGS[2:]]) == 0
    assert cli.main(["energy", "status"]) == 0
    assert cli.main(["energy", "set-profile", "--weight-kg", "712.5", *ARGS[2:]]) == 1   # refused: the old one stays
    out = capsys.readouterr()
    for value in ("71.25", "712.5", "175", "1990"):
        assert value not in out.out + out.err + caplog.text
    assert ("Profile:         set\nActive calories: hidden\nTotal calories:  hidden\n"
            "Workouts:        hidden\n") in out.out
    assert os.stat(config_manager.config_path).st_mode & 0o777 == 0o600
    assert energy.profile().weight_kg == 71.25
    cli.main(["energy", "show", "workouts"])
    cli.main(["energy", "hide", "workouts"])
    cli.main(["energy", "clear-profile"])
    assert energy.profile() is None and energy.shown() == set()
    with pytest.raises(SystemExit):
        cli.main(["energy", "show", "steps"])
