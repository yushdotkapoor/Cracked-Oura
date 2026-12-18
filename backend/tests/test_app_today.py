"""
GET /api/app/v1/today (backend/src/api/app_routes.py, backend/src/app_view.py) on four synthetic databases:
empty, export-only (the synthetic export, 240 days ending 2026-11-30), ring-only (40 planted ring nights
from 2026-12-01, the way WP4's tests plant ring rows) and mixed (both, the ring's cutover after the export).

Every body passes one validator (the contract's key sets, value kinds, caps and the 40 KB target). The
bodies are kept in fixtures/app_v1/*.captured.json for the phone's decoding tests; after a deliberate
change to the facade, rewrite them with APP_V1_WRITE_FIXTURES=1 on the pytest command line.
"""
import json
import logging
import os
import random
from contextlib import contextmanager
from datetime import date, datetime, timedelta
from pathlib import Path

import pytest
from fastapi.responses import JSONResponse
from fastapi.testclient import TestClient
from sqlalchemy import text

from backend.src import app_view, insights, own_scores
from backend.src.api import app_routes, auth
from backend.src.config import config_manager
from backend.src.metric_catalog import CATALOG
from backend.src.ring import devices

from conftest import _empty_data_tables, _ring_env_context, _seed_test_database

FIXTURES = Path(__file__).parent / "fixtures" / "app_v1"
WRITE = os.environ.get("APP_V1_WRITE_FIXTURES") == "1"
FACADE = "/api/app/v1/today"
CERT = "0123456789abcdef0123456789abcdef01234567"
RING_FIRST = date(2026, 12, 1)
RING_NIGHTS = 40
RING_LAST = RING_FIRST + timedelta(days=RING_NIGHTS - 1)
NO_NIGHT_DAY = RING_LAST + timedelta(days=40)  # daytime heart rate only, no night in its 30 days: no tile at all
UPLOAD_AT_MS = 1_798_100_000_000
SERVER_TIME_MS = 1_798_000_000_000  # the captured bodies' fixed server time
MAX_BYTES = 40 * 1024
ALL_KINDS_DAY = "2026-08-09"  # an export day with every section kind: a poor-recovery event, tags and a workout

TOP_KEYS = {"contract", "day", "prev_day", "next_day", "freshness", "sections"}
FRESHNESS_KEYS = {"server_time_ms", "last_upload_at_ms", "last_record_local", "data_last_day", "text"}
SECTION_KEYS = {
    "verdict": {"kind", "fallback", "sentence", "scores", "resilience"},
    "night": {"kind", "fallback", "bedtime_start", "bedtime_end", "stages", "items"},
    "tiles": {"kind", "fallback", "items"},
    "alerts": {"kind", "fallback", "event", "items"},
    "week": {"kind", "fallback", "week_start", "week_end", "headline", "sentences"},
    "tags": {"kind", "fallback", "night_tags", "tags"},
    "workouts": {"kind", "fallback", "items"},
}
ORDER = list(SECTION_KEYS)
ITEM_KEYS = {"id", "label", "display", "value", "unit", "value_kind"}
SCORE_KEYS = {"kind", "id", "label", "value", "display", "baseline", "low", "high", "vs_usual", "good", "value_kind"}
OWN_SCORE_KEYS = SCORE_KEYS | {"source", "note"}  # an own score in Oura's place (app_view._verdict)
TILE_KEYS = ITEM_KEYS | {"source", "vs_usual", "sentence", "diff", "baseline", "low", "high", "usual", "good", "note",
                         "spark"}
ALERT_KEYS = ITEM_KEYS | {"baseline", "usual", "z", "direction", "good", "reasons"}
EVENT_KEYS = {"kind", "title", "start", "end", "days", "summary", "note"}
WORKOUT_KEYS = {"label", "intensity", "start_time", "end_time", "time", "minutes", "calories", "distance_m",
                "display", "value_kind"}
TAG_KEYS = {"label", "code", "time"}
VALUE_KINDS = {"duration", "time_of_day", "number"}
WHERE = {"well-above", "above", "within", "below", "well-below", "unknown"}
ERROR_KEYS = {"detail", "code"}


# --- the four databases ------------------------------------------------------------------------------

def _plant_ring(rng: random.Random) -> None:
    """A ring with its cutover on RING_FIRST and RING_NIGHTS nights of ring rows (no stages, breath or steps)."""
    from backend.src.database import engine
    from backend.src.ring.db import sql_datetime

    cutover = datetime(RING_FIRST.year, RING_FIRST.month, RING_FIRST.day)
    with engine.begin() as conn:
        ring_id = conn.execute(text(
            "INSERT INTO ring_device (serial, created_at_ms, cutover_utc_ms, cutover_at) "
            "VALUES ('SYNTH01', 1, :ms, :at)"
        ), {"ms": int(cutover.timestamp() * 1000), "at": sql_datetime(cutover)}).lastrowid
        for n in range(RING_NIGHTS):
            day = RING_FIRST + timedelta(days=n)
            start = datetime(day.year, day.month, day.day) - timedelta(minutes=60 + rng.randint(0, 50))
            end = datetime(day.year, day.month, day.day, 7) + timedelta(minutes=rng.randint(-20, 40))
            in_bed = int((end - start).total_seconds())
            asleep = in_bed - rng.randint(1500, 3600)
            conn.execute(text(
                "INSERT INTO sleep_session (id, day, type, bedtime_start, bedtime_end, start_time, end_time, "
                "total_sleep_duration, time_in_bed, awake_time, efficiency, latency, average_hrv, average_heart_rate, "
                "lowest_heart_rate) VALUES (:id, :day, 'long_sleep', :s, :e, :s, :e, :asleep, :in_bed, :awake, :eff, "
                ":lat, :hrv, :ahr, :lhr)"
            ), {"id": f"ring-SYNTH01-{n}", "day": day.isoformat(), "s": sql_datetime(start), "e": sql_datetime(end),
                "asleep": asleep, "in_bed": in_bed, "awake": in_bed - asleep, "eff": round(100 * asleep / in_bed),
                "lat": rng.randint(300, 1200), "hrv": rng.randint(42, 68), "ahr": rng.randint(54, 61),
                "lhr": rng.randint(45, 53)})
            offset = rng.uniform(-0.3, 0.3)
            t = start
            while t < end:
                stamp = sql_datetime(t)
                conn.execute(text("INSERT INTO heart_rate (timestamp, bpm, source, ring_id) "
                                  "VALUES (:t, :bpm, 'ring', :r)"),
                             {"t": stamp, "bpm": rng.randint(46, 62), "r": ring_id})
                conn.execute(text("INSERT INTO temperature (timestamp, skin_temp, ring_id) VALUES (:t, :v, :r)"),
                             {"t": stamp, "v": round(33.4 + offset + rng.uniform(-0.1, 0.1), 2), "r": ring_id})
                t += timedelta(minutes=10)  # raw_metrics needs 30 temperature readings a night
        conn.execute(text(
            "INSERT INTO ring_upload_batch (batch_id, device_id, ring_id, session_id, session_seq, final, "
            "captured_at_ms, received_at_ms, record_count, new_count, body_sha256, cursor_start_ms, cursor_end_ms, "
            "header) VALUES ('00000000-0000-4000-8000-000000000001', 'abcd1234', :r, "
            "'00000000-0000-4000-8000-000000000002', 0, 1, :at, :at, 10, 10, :sha, 0, 0, '{}')"
        ), {"r": ring_id, "at": UPLOAD_AT_MS, "sha": "0" * 64})


def _plant_daytime_heart_rate(day: date) -> None:
    """A ring day with heart rate from 10:00 to 16:00 and no sleep session."""
    from backend.src.database import engine
    from backend.src.ring.db import sql_datetime

    with engine.begin() as conn:
        ring_id = conn.execute(text("SELECT id FROM ring_device WHERE serial = 'SYNTH01'")).scalar_one()
        for minute in range(0, 360, 10):
            at = datetime(day.year, day.month, day.day, 10) + timedelta(minutes=minute)
            conn.execute(text("INSERT INTO heart_rate (timestamp, bpm, source, ring_id) VALUES (:t, 72, 'ring', :r)"),
                         {"t": sql_datetime(at), "r": ring_id})


def _ring_motion(on: bool) -> None:
    """
    Gives the planted ring nights the series our own scores read (WP-OS7): 30-s movement, all still, and 5-min
    heart rate at the night's lowest. Off, the rows are again exactly as _plant_ring left them, so the bodies
    captured with the switch off are on the very databases main's fixtures were captured on.
    """
    from backend.src.database import engine

    with engine.begin() as conn:
        rows = conn.execute(text("SELECT id, bedtime_start, time_in_bed, lowest_heart_rate FROM sleep_session "
                                 "WHERE id LIKE 'ring-%'")).all()
        for sid, start, in_bed, lowest in rows:
            at = datetime.fromisoformat(str(start)).isoformat()
            movement = json.dumps({"interval": 30, "timestamp": at, "items": [1] * (in_bed // 30)}) if on else None
            hr = json.dumps({"interval": 300, "timestamp": at, "items": [lowest] * (in_bed // 300)}) if on else None
            conn.execute(text("UPDATE sleep_session SET movement_30_sec = :m, hr_data = :h, "
                              "sleep_algorithm_version = :v WHERE id = :id"),
                         {"m": movement, "h": hr, "v": "ring-motion-1" if on else None, "id": sid})


NULL_ROWS = (
    "INSERT INTO workout (id, day, start_time, end_time, activity, intensity, calories, distance) VALUES "
    "('w-nulls', '2026-12-10', '2026-12-10 12:00:00.000000', '2026-12-10 12:30:00.000000', 'walking', NULL, "
    "NULL, NULL)",
    "INSERT INTO tag (id, start_time, end_time, tag_type_code, comment) VALUES "
    "('tag-daytime', '2026-12-10 14:00:00.000000', NULL, 'tag_generic_caffeine', NULL)",
)


def _null_alert(real):
    """insights.anomalies with one more anomaly on 2026-12-10 that has no baseline (a shape the data rarely gives)."""
    def anomalies(start, end, *args):
        found = real(start, end, *args)
        found["anomalies"].append({
            "day": "2026-12-10", "id": "night.average_hrv", "label": "HRV (night average)", "unit": "ms",
            "value": 80.0, "baseline": None, "z": 9.0, "direction": "up", "good": True, "tags": [], "event": None,
            "explained": False})
        return found
    return anomalies


@contextmanager
def _shown(*kinds):
    """The owner's show switch (`cli own-scores show`) on for `kinds`; afterwards the key is gone again (off)."""
    config_manager.set_fields(own_scores_shown=list(kinds))
    try:
        yield
    finally:
        with config_manager._lock:
            conf = config_manager._load_file(config_manager.config_path)
            conf.pop(own_scores.CONFIG_KEY, None)
            config_manager._save_file(config_manager.config_path, conf)


CALIBRATING_DAY = RING_FIRST + timedelta(days=4)  # 4 earlier ring nights: readiness "Calibrating: 4 of 7 nights"
SETTLING_DAY = RING_FIRST + timedelta(days=13)  # 13: readiness scores (HRV balance has 7 long nights), calibrating


def _get(client, query=""):
    res = client.get(FACADE + query, follow_redirects=False)
    body = res.json()
    if res.status_code == 200 and body["freshness"]["server_time_ms"] is not None:
        body["freshness"]["server_time_ms"] = SERVER_TIME_MS  # the only value that changes from run to run
    return res.status_code, body, len(res.content)


@pytest.fixture(scope="module")
def bodies(app, tmp_path_factory):
    """Every body the tests look at, built on the four databases in turn: {(database, query): (status, body, bytes)}."""
    client = TestClient(app, headers={"Authorization": "Bearer test-token"})
    out = {}

    def capture(name, *queries):
        insights.invalidate_cache()
        for q in queries:
            out[(name, q)] = _get(client, q)

    from backend.src.database import engine

    try:
        with _ring_env_context():
            _empty_data_tables()
            capture("empty", "", "?day=2026-11-30")
            _plant_ring(random.Random(5))
            capture("ring_only", "", f"?day={RING_FIRST}", f"?day={RING_FIRST + timedelta(days=9)}")
            _plant_daytime_heart_rate(NO_NIGHT_DAY)
            capture("ring_only", f"?day={NO_NIGHT_DAY}")
            _ring_motion(True)
            with _shown("sleep", "readiness"):
                capture("ring_only_own", f"?day={RING_LAST}", f"?day={RING_FIRST}", f"?day={CALIBRATING_DAY}",
                        f"?day={SETTLING_DAY}", f"?day={NO_NIGHT_DAY}")
            capture("ring_only_scored_off", f"?day={RING_LAST}", f"?day={RING_FIRST}")
            _ring_motion(False)
            _seed_test_database(tmp_path_factory.mktemp("export"))
            with engine.begin() as conn:
                for statement in NULL_ROWS:
                    conn.execute(text(statement))
            capture("mixed", "", "?day=2026-12-10", f"?day={RING_FIRST}", "?day=2026-11-30")
            _ring_motion(True)
            with _shown("sleep", "readiness"):
                capture("mixed_own", "?day=2026-12-10", f"?day={RING_FIRST}", "?day=2026-11-30")
            capture("mixed_scored_off", "?day=2026-12-10")
            _ring_motion(False)
            with pytest.MonkeyPatch.context() as patch:
                patch.setattr(insights, "anomalies", _null_alert(insights.anomalies))
                capture("mixed_null_alert", "?day=2026-12-10")
            with engine.begin() as conn:
                conn.execute(text("DELETE FROM workout WHERE id = 'w-nulls'"))
                conn.execute(text("DELETE FROM tag WHERE id = 'tag-daytime'"))
        # Leaving the ring context removed the ring rows: the export alone is left.
        capture("export_only", "", "?day=2026-11-30", f"?day={ALL_KINDS_DAY}", "?day=2026-04-05")
        with _shown("sleep", "readiness"):
            capture("export_only_own", "", f"?day={ALL_KINDS_DAY}")
    finally:
        _empty_data_tables()
        insights.invalidate_cache()
    return out


CAPTURED = {"empty": ("empty", ""), "export_only": ("export_only", ""), "ring_only": ("ring_only", ""),
            "mixed": ("mixed", "?day=2026-12-10"), "all_kinds": ("export_only", f"?day={ALL_KINDS_DAY}"),
            "ring_no_night": ("ring_only", f"?day={NO_NIGHT_DAY}"),
            "null_alert": ("mixed_null_alert", "?day=2026-12-10"),
            # The show switch on (WP-OS7): the old app decodes these too, the new one also shows the notes.
            "own_ring_only": ("ring_only_own", f"?day={RING_LAST}"),
            "own_calibrating": ("ring_only_own", f"?day={CALIBRATING_DAY}"),
            "own_mixed": ("mixed_own", "?day=2026-12-10")}


# --- the validator ------------------------------------------------------------------------------------

def _number(v):
    return v is None or (isinstance(v, (int, float)) and not isinstance(v, bool))


def _check_item(item, keys):
    assert set(item) == keys, set(item) ^ keys
    assert item["value_kind"] in VALUE_KINDS
    assert _number(item.get("value"))
    assert isinstance(item.get("display", ""), str) and item.get("display", "x")
    if item["value_kind"] == "time_of_day" and item.get("value") is not None:
        assert 0 <= item["value"] < 24 and app_view.format_clock(item["value"]) == item["display"], item


def validate(body):
    assert set(body) == TOP_KEYS
    assert body["contract"] == 1
    for key in ("day", "prev_day", "next_day"):
        assert body[key] is None or date.fromisoformat(body[key])
    assert set(body["freshness"]) == FRESHNESS_KEYS and isinstance(body["freshness"]["text"], str)
    kinds = [s["kind"] for s in body["sections"]]
    assert kinds == sorted(kinds, key=ORDER.index) and len(set(kinds)) == len(kinds)
    assert kinds[0] == "verdict"  # the contract: only verdict is always sent ...
    assert {"night", "tiles", "week"} <= set(kinds)  # ... these the server sends today, the app must not rely on it
    for s in body["sections"]:
        assert set(s) == SECTION_KEYS[s["kind"]], s["kind"]
        assert isinstance(s["fallback"], str) and s["fallback"]
        if s["kind"] == "verdict":
            assert [x["kind"] for x in s["scores"]] == ["sleep", "readiness", "activity"]
            for x in s["scores"]:
                own = x.get("source") == "own"
                _check_item(x, OWN_SCORE_KEYS if own else SCORE_KEYS)
                assert x["vs_usual"] in WHERE
                if own:
                    assert x["id"] == f"own.{x['kind']}_score" and x["label"].endswith(" (own)"), x
                    assert x["note"] is None or (isinstance(x["note"], str) and x["note"])
            assert s["resilience"] is None or set(s["resilience"]) == {"level", "label"}
        elif s["kind"] == "night":
            for x in s["items"]:
                _check_item(x, ITEM_KEYS)
        elif s["kind"] == "tiles":
            assert 0 <= len(s["items"]) <= 10
            for x in s["items"]:
                _check_item(x, TILE_KEYS)
                assert x["id"] in app_view.TODAY_TILES and x["source"] in CATALOG and x["vs_usual"] in WHERE
                spark = x["spark"]
                assert set(spark) == {"start", "end", "v", "low", "high"}
                assert len(spark["v"]) == len(spark["low"]) == len(spark["high"]) <= app_view.MAX_POINTS
                assert any(v is not None for v in spark["v"]) and all(map(_number, spark["v"] + spark["low"]))
        elif s["kind"] == "alerts":
            assert len(s["items"]) <= 5
            for x in s["items"]:
                _check_item(x, ALERT_KEYS)
                assert x["id"] in CATALOG
                assert (x["baseline"] is None) == (x["usual"] is None)
            assert s["event"] is None or set(s["event"]) == EVENT_KEYS
            assert s["event"] or s["items"]
        elif s["kind"] == "week":
            assert isinstance(s["headline"], str) and len(s["sentences"]) <= 2
        elif s["kind"] == "tags":
            assert s["night_tags"] or s["tags"]
            for x in s["night_tags"] + s["tags"]:
                assert set(x) == TAG_KEYS
            assert len(s["night_tags"]) <= 20 and len(s["tags"]) <= 20
        elif s["kind"] == "workouts":
            assert 1 <= len(s["items"]) <= 20
            for x in s["items"]:
                assert set(x) == WORKOUT_KEYS and x["value_kind"] == "duration"
    json.dumps(body, allow_nan=False)


def _tiles(body):
    return {t["id"]: t for s in body["sections"] if s["kind"] == "tiles" for t in s["items"]}


def _section(body, kind):
    return next((s for s in body["sections"] if s["kind"] == kind), None)


# --- the bodies ----------------------------------------------------------------------------------------

def test_every_200_body_passes_the_validator_and_the_size_target(bodies):
    seen = set()
    for (name, query), (status, body, size) in bodies.items():
        if status == 200:
            validate(body)
            seen.add(name)
        assert size <= MAX_BYTES, (name, query, size)
    assert seen == {"export_only", "ring_only", "mixed", "mixed_null_alert", "ring_only_own", "mixed_own",
                    "export_only_own", "ring_only_scored_off", "mixed_scored_off"}


def test_every_section_kind_is_validated(bodies):
    status, body, _ = bodies[("export_only", f"?day={ALL_KINDS_DAY}")]
    assert status == 200 and [s["kind"] for s in body["sections"]] == ORDER
    alerts = _section(body, "alerts")
    assert alerts["event"]["kind"] == "poor_recovery" and alerts["items"]
    assert alerts["fallback"].startswith("Recovery has been low: Readiness stayed")
    assert ". Stood out: Readiness score 62 (usual 78); " in alerts["fallback"]


def test_an_empty_database_has_no_today(bodies):
    for query in ("", "?day=2026-11-30"):
        status, body, _ = bodies[("empty", query)]
        assert (status, body) == (404, {"detail": "No data for this day.", "code": "no_data"})


def test_export_only(bodies):
    status, body, _ = bodies[("export_only", "")]
    assert status == 200 and (body["day"], body["prev_day"], body["next_day"]) == ("2026-11-30", "2026-11-29", None)
    assert list(_tiles(body)) == list(app_view.TODAY_TILES)
    assert all(s["value"] is not None for s in _section(body, "verdict")["scores"])
    assert body["freshness"]["last_record_local"] is None and body["freshness"]["text"] == "Data up to Mon, Nov 30"
    assert bodies[("export_only", "?day=2026-04-05")][1]["prev_day"] is None


def test_ring_only_days_show_no_empty_tiles(bodies):
    status, body, _ = bodies[("ring_only", "")]
    assert status == 200 and body["day"] == RING_LAST.isoformat() and body["next_day"] is None
    tiles = _tiles(body)
    for missing in ("night.deep_sleep", "night.rem_sleep", "night.average_breath", "activity.steps"):
        assert missing not in tiles
    assert {"night.average_hrv", "night.lowest_heart_rate", "night.total_sleep"} <= set(tiles)
    temperature = tiles["readiness.temperature_deviation"]
    assert (temperature["source"], temperature["note"]) == ("body.skin_temp_deviation", "From raw readings")
    verdict = _section(body, "verdict")
    assert all(s["value"] is None for s in verdict["scores"])
    assert verdict["sentence"].startswith("Oura's scores aren't in your data for this day. From your measurements: ")
    assert body["freshness"]["last_record_local"].startswith(RING_LAST.isoformat())
    assert body["freshness"]["last_upload_at_ms"] == UPLOAD_AT_MS
    assert body["freshness"]["text"].startswith("Data up to ")
    first = bodies[("ring_only", f"?day={RING_FIRST}")][1]
    assert _section(first, "verdict")["sentence"] == "No scores for this day yet. They appear after your ring syncs."
    assert first["prev_day"] is None


def test_a_ring_day_without_a_night_has_an_empty_tiles_section(bodies):
    status, body, _ = bodies[("ring_only", f"?day={NO_NIGHT_DAY}")]
    assert status == 200
    night = _section(body, "night")
    assert (night["bedtime_start"], night["bedtime_end"], night["stages"], night["items"]) == (None, None, None, [])
    tiles = _section(body, "tiles")
    assert tiles["items"] == [] and tiles["fallback"] == "No key metrics for this day."


def test_the_null_shapes_are_captured(bodies):
    _, body, _ = bodies[("mixed", "?day=2026-12-10")]
    workout = _section(body, "workouts")["items"][0]
    assert (workout["intensity"], workout["calories"], workout["distance_m"]) == (None, None, None)
    assert workout["display"] == "30m"
    assert [t["label"] for t in _section(body, "tags")["tags"]] == ["Caffeine"]
    _, patched, _ = bodies[("mixed_null_alert", "?day=2026-12-10")]
    alert = next(a for a in _section(patched, "alerts")["items"] if a["value"] == 80.0)
    assert (alert["baseline"], alert["usual"]) == (None, None)
    assert bodies[("ring_only", "")][1]["freshness"]["last_upload_at_ms"] == UPLOAD_AT_MS


def test_mixed(bodies):
    _, latest, _ = bodies[("mixed", "")]
    assert latest["day"] == NO_NIGHT_DAY.isoformat()
    _, across, _ = bodies[("mixed", "?day=2026-12-10")]
    # The 30 days before a ring day reach back into the export: its tiles stay, with no value today.
    assert _tiles(across)["night.deep_sleep"]["value"] is None
    assert _tiles(across)["night.deep_sleep"]["display"] == "–"
    _, boundary, _ = bodies[("mixed", "?day=2026-11-30")]
    assert boundary["next_day"] == RING_FIRST.isoformat()
    assert _section(boundary, "verdict")["scores"][0]["value"] is not None


def test_night_items_carry_raw_numbers_and_their_kind(bodies):
    night = _section(bodies[("export_only", "")][1], "night")
    by_id = {i["id"]: i for i in night["items"]}
    assert by_id["night.total_sleep"]["unit"] == "s" and by_id["night.total_sleep"]["value_kind"] == "duration"
    assert by_id["night.bedtime"]["value_kind"] == "time_of_day" and 0 <= by_id["night.bedtime"]["value"] < 24
    assert by_id["night.average_hrv"]["value_kind"] == "number"


def test_the_captured_fixtures_are_the_bodies(bodies):
    FIXTURES.mkdir(parents=True, exist_ok=True)
    for name, key in CAPTURED.items():
        path = FIXTURES / f"{name}.captured.json"
        body = bodies[key][1]
        if WRITE:
            path.write_text(json.dumps(body, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")
        assert json.loads(path.read_text(encoding="utf-8")) == body, f"{path.name} is out of date"
        if bodies[key][0] == 200:
            validate(body)
        else:
            assert set(body) == ERROR_KEYS


# --- our own scores (WP-OS7) -------------------------------------------------------------------------

OWN_FIXTURES = {"own_ring_only", "own_calibrating", "own_mixed"}


def _bytes(body):
    """The answer as the route sends it (JSONResponse), in the body's own key order."""
    return JSONResponse(body).body


def _scores(body):
    return {s["kind"]: s for s in _section(body, "verdict")["scores"]}


def test_with_the_switch_off_every_body_is_main_s_byte_for_byte(bodies):
    """
    The switch-off fixtures were captured by main before own scores existed and are not rewritten by this change
    (git shows them unchanged): every database's body, switch off, is still those bytes.
    """
    for name, key in CAPTURED.items():
        if name not in OWN_FIXTURES:
            fixture = json.loads((FIXTURES / f"{name}.captured.json").read_text(encoding="utf-8"))
            assert _bytes(bodies[key][1]) == _bytes(fixture), name


def test_the_switch_changes_only_the_verdict_and_only_on_ring_days(bodies):
    for on, off in ((("export_only_own", ""), ("export_only", "")),
                    (("export_only_own", f"?day={ALL_KINDS_DAY}"), ("export_only", f"?day={ALL_KINDS_DAY}")),
                    (("mixed_own", "?day=2026-11-30"), ("mixed", "?day=2026-11-30")),  # Oura's era
                    (("mixed_own", f"?day={RING_FIRST}"), ("mixed", f"?day={RING_FIRST}")),  # the cutover day
                    (("ring_only_own", f"?day={RING_FIRST}"), ("ring_only_scored_off", f"?day={RING_FIRST}"))):
        assert _bytes(bodies[on][1]) == _bytes(bodies[off][1]), on
    for on, off in ((("ring_only_own", f"?day={RING_LAST}"), ("ring_only_scored_off", f"?day={RING_LAST}")),
                    (("mixed_own", "?day=2026-12-10"), ("mixed_scored_off", "?day=2026-12-10"))):
        a, b = bodies[on][1], bodies[off][1]
        assert a["sections"][1:] == b["sections"][1:] and {**a, "sections": []} == {**b, "sections": []}
        assert _scores(a)["activity"] == _scores(b)["activity"]
        assert {s["source"] for s in _scores(b).values() if "source" in s} == set()  # off: Oura's shape only


def test_own_scores_fill_oura_s_gap_marked_with_their_own_usual_range(bodies):
    scores = _scores(bodies[("ring_only_own", f"?day={RING_LAST}")][1])
    sleep, readiness = scores["sleep"], scores["readiness"]
    assert (sleep["id"], sleep["label"], sleep["source"], sleep["note"]) == (
        "own.sleep_score", "Sleep (own)", "own", None)
    assert (readiness["id"], readiness["label"], readiness["source"]) == (
        "own.readiness_score", "Readiness (own)", "own")
    # Every ring night is all still at 100 % efficiency: sleep 100 against an own usual of 100.
    assert (sleep["value"], sleep["display"], sleep["baseline"], sleep["low"], sleep["high"], sleep["vs_usual"]) == (
        100, "100", 100, 100, 100, "within")
    assert (readiness["value"], readiness["baseline"], readiness["low"], readiness["high"], readiness["vs_usual"]) == (
        97, 93, 85.8, 96, "above")
    assert "source" not in scores["activity"] and scores["activity"]["label"] == "Activity"
    assert _section(bodies[("ring_only_own", f"?day={RING_LAST}")][1], "verdict")["sentence"] == (
        "Readiness (own) is above your usual; sleep (own) is in its usual range.")


def test_the_own_chip_is_the_own_usual_range_not_oura_s(bodies):
    """On 12-10 of the mixed database Oura's sleep usual is 83 (79.5-86.5); our own is 100."""
    oura = _scores(bodies[("mixed_scored_off", "?day=2026-12-10")][1])["sleep"]
    own = _scores(bodies[("mixed_own", "?day=2026-12-10")][1])["sleep"]
    assert (oura["baseline"], oura["low"], oura["high"]) == (83, 79.5, 86.5)
    assert (own["value"], own["baseline"], own["low"], own["high"], own["vs_usual"]) == (100, 100, 100, 100, "within")


def test_calibrating_and_missing_own_scores_carry_their_reason(bodies):
    early = _scores(bodies[("ring_only_own", f"?day={CALIBRATING_DAY}")][1])
    assert (early["readiness"]["value"], early["readiness"]["display"], early["readiness"]["note"]) == (
        None, "–", "Calibrating: 4 of 7 nights")
    assert (early["sleep"]["value"], early["sleep"]["note"]) == (100, None)  # sleep shows from the first night
    settling = _scores(bodies[("ring_only_own", f"?day={SETTLING_DAY}")][1])["readiness"]
    assert settling["value"] is not None and settling["note"] == "Calibrating", settling["note"]
    bare = _scores(bodies[("ring_only_own", f"?day={NO_NIGHT_DAY}")][1])
    assert [(bare[k]["value"], bare[k]["note"]) for k in ("sleep", "readiness")] == [(None, "No night recorded")] * 2


def _own_block(sleep=None, readiness=None):
    def entry(kind, score):
        return {"id": f"own.{kind}_score", "score": score, "calibrating": False, "reason": None, "contributors": []}
    return {"version": "own-1", "sleep": entry("sleep", sleep), "readiness": entry("readiness", readiness),
            "activity": None}


def test_oura_s_score_always_wins_over_ours():
    detail = {**_detail(sleep=80), "own_scores": _own_block(sleep=50, readiness=60)}
    scores = {s["kind"]: s for s in app_view._verdict(detail, BASE)["scores"]}
    assert (scores["sleep"]["id"], scores["sleep"]["label"], scores["sleep"]["value"]) == ("sleep.score", "Sleep", 80)
    assert "source" not in scores["sleep"] and scores["sleep"]["baseline"] == 80
    assert (scores["readiness"]["label"], scores["readiness"]["value"], scores["readiness"]["source"]) == (
        "Readiness (own)", 60, "own")


# --- the route ---------------------------------------------------------------------------------------

@pytest.fixture
def owner(app):
    return TestClient(app, headers={"Authorization": "Bearer test-token"})


def _assert_error(res, code, *secrets):
    status, detail = app_routes.ERRORS[code]
    assert res.status_code == status, res.text
    if res.request.method != "HEAD":
        assert res.json() == {"detail": detail, "code": code}
    for secret in secrets:
        assert secret not in res.text


def test_the_error_statuses_are_the_contracts():
    """_assert_error compares with the table itself, so the statuses the app acts on are written out here."""
    assert {code: status for code, (status, _) in app_routes.ERRORS.items()} == {
        "bad_day": 400, "bad_query": 400, "no_data": 404, "not_found": 404, "internal": 500}


@pytest.mark.parametrize("query", [
    "?day=bad", "?day=2026-02-30", "?day=2026-2-01", "?day=LATEST", "?day=latest%20", "?day=",
    "?day=%EF%BC%92%EF%BC%90%EF%BC%92%EF%BC%96-01-01", "?day=2026-01-01&day=2026-01-02", "?day=" + "9" * 5000,
    "?day=<script>", "?day=1969-12-31", "?day=2101-01-01", "?day=9999-12-31", "?day=0000-01-01",
])
def test_a_bad_day_is_a_fixed_400_that_echoes_nothing(owner, query):
    _assert_error(owner.get(FACADE + query), "bad_day", "script", "999999", "LATEST")


@pytest.mark.parametrize("method,path", [
    ("GET", FACADE + "/"), ("GET", "/api/app/v1"), ("GET", "/api/app/v1/"), ("GET", "/api/app/v1/nothing"),
    ("GET", "/api/app/v1/today/x"), ("POST", FACADE), ("PUT", FACADE), ("DELETE", FACADE), ("PATCH", FACADE),
    ("HEAD", FACADE), ("GET", "/api/app/v1/<b>x</b>"),
])
def test_anything_else_under_the_prefix_is_a_fixed_404_never_a_redirect(owner, method, path):
    res = owner.request(method, path, follow_redirects=False)
    _assert_error(res, "not_found", "<b>")


def test_an_unexpected_failure_is_a_fixed_500_that_logs_no_message(owner, monkeypatch, caplog):
    def boom(day, ring_status):
        raise ValueError("secret-" + "input")  # the traceback shows source lines, never the message

    monkeypatch.setattr(app_view, "today", boom)
    with caplog.at_level(logging.ERROR, logger="AppAPI"):
        _assert_error(owner.get(FACADE), "internal", "secret-input")
    assert "ValueError" in caplog.text and "secret-input" not in caplog.text


def test_no_role_means_no_ring_freshness(owner, ring_env, monkeypatch):
    ring_env.set_role(None)
    seen = {}

    def capture(day, ring_status):
        seen["ring_status"] = ring_status
        return {"contract": 1}

    monkeypatch.setattr(app_view, "today", capture)
    assert owner.get(FACADE).json() == {"contract": 1} and seen["ring_status"] is None


def test_the_ring_read_has_times_only(owner, ring_env, monkeypatch):
    seen = {}
    monkeypatch.setattr(app_view, "today", lambda day, ring: seen.update(s=ring) or {"contract": 1})
    owner.get(FACADE)
    assert set(seen["s"]) == {"server_time_ms", "rings"} and seen["s"]["rings"] == []


# --- freshness: one source with status(), and no key or device file ----------------------------------

def _two_rings():
    """Ring 1 with an upload batch and heart rate, ring 2 with neither."""
    from backend.src.database import engine
    from backend.src.ring.db import sql_datetime

    _plant_ring(random.Random(1))
    with engine.begin() as conn:
        conn.execute(text("INSERT INTO ring_device (serial, created_at_ms) VALUES ('SYNTH02', 2)"))
    return sql_datetime


def test_freshness_matches_status_ring_by_ring(app, ring_env):
    from backend.src.ring import service

    _two_rings()
    status, fresh = service.status(include_devices=False), service.freshness()
    assert len(status["rings"]) == len(fresh["rings"]) == 2
    for ring, entry in zip(status["rings"], fresh["rings"]):
        assert set(entry) == {"last_upload_at_ms", "last_record_local"}
        at = ring["last_upload"]["at_ms"] if ring["last_upload"] else None
        assert (at, ring["last_record_local"]) == (entry["last_upload_at_ms"], entry["last_record_local"])
    assert fresh["rings"][0]["last_upload_at_ms"] == UPLOAD_AT_MS and fresh["rings"][1] == {
        "last_upload_at_ms": None, "last_record_local": None}
    ring_env.set_role(None)
    assert service.freshness() is None


@pytest.mark.parametrize("keys_file", ["absent", "directory", "unreadable"])
def test_the_facade_reads_no_key_or_device_file(app, owner, ring_env, monkeypatch, keys_file):
    import builtins

    _two_rings()
    path = os.path.join(ring_env.data_dir, "ring_keys.json")
    if keys_file == "directory":
        os.mkdir(path)
    elif keys_file == "unreadable":
        with open(path, "w") as f:
            f.write("{}")
        os.chmod(path, 0)

    opened = []
    real_os_open, real_open = os.open, builtins.open

    def guard(real):
        def checked(file, *args, **kwargs):
            if os.path.basename(str(file)) in ("ring_keys.json", "ring_devices.json"):
                opened.append(os.path.basename(str(file)))
            return real(file, *args, **kwargs)
        return checked

    try:
        monkeypatch.setattr(os, "open", guard(real_os_open))
        monkeypatch.setattr(builtins, "open", guard(real_open))
        insights.invalidate_cache()
        res = owner.get(FACADE)
        assert res.status_code == 200, res.text
        assert res.json()["freshness"]["last_upload_at_ms"] == UPLOAD_AT_MS
        assert opened == []
        monkeypatch.undo()
        if keys_file == "unreadable":  # the control: status() does try to open ring_keys.json
            from backend.src.ring import service

            monkeypatch.setattr(os, "open", guard(real_os_open))
            service.status(include_devices=False)
            assert "ring_keys.json" in opened
    finally:
        if keys_file == "unreadable":
            os.chmod(path, 0o600)
        elif keys_file == "directory":
            os.rmdir(path)
        _empty_data_tables()
        insights.invalidate_cache()


def test_a_dashboard_token_and_a_session_read_the_real_facade(app, ring_env, monkeypatch):
    monkeypatch.setattr(app_view, "today", lambda day, ring_status: {"contract": 1, "day": day})
    _, _, _, dash_token = devices.create_device("phone", CERT, with_dashboard=True)
    phone = TestClient(app, headers={"Authorization": f"Bearer {dash_token}", "X-Client-Fingerprint": CERT})
    assert phone.get(FACADE + "?day=2026-11-30").json() == {"contract": 1, "day": "2026-11-30"}
    assert phone.get(FACADE + "/").status_code == 403  # not even the facade's 404 for a dashboard token
    auth._reset_state_for_tests()
    try:
        auth.set_password("correct horse battery")
        browser = TestClient(app)
        assert browser.post("/api/auth/login", json={"password": "correct horse battery"}).status_code == 200
        assert browser.get(FACADE).json() == {"contract": 1, "day": "latest"}
    finally:
        auth._reset_state_for_tests()


ONLY_ROWS = {
    "workout": "INSERT INTO workout (id, day, start_time, end_time, activity) VALUES ('w-only', '2026-12-10', "
               "'2026-12-10 12:00:00.000000', '2026-12-10 12:30:00.000000', 'walking')",
    "resilience": "INSERT INTO resilience (id, day, level) VALUES ('r-only', '2026-12-10', 'solid')",
    "sleep_session": "INSERT INTO sleep_session (id, day, type) VALUES ('s-only', '2026-12-10', 'long_sleep')",
}


@pytest.mark.parametrize("table", list(ONLY_ROWS))
def test_a_day_only_a_table_outside_the_data_range_has_is_a_today(owner, ring_env, table):
    """get_day finds the day through every day table; metric_catalog.data_range has none (no ring cutover)."""
    from backend.src import data_api
    from backend.src.database import engine

    try:
        with engine.begin() as conn:
            conn.execute(text(ONLY_ROWS[table]))
        insights.invalidate_cache()
        assert data_api.metrics_overview()["data_range"] is None
        for query in ("", "?day=2026-12-10"):
            res = owner.get(FACADE + query)
            assert res.status_code == 200, (query, res.text)
            body = res.json()
            validate(body)
            assert (body["day"], body["freshness"]["data_last_day"], body["freshness"]["text"]) == (
                "2026-12-10", "2026-12-10", "Data up to Thu, Dec 10")
    finally:
        _empty_data_tables()
        insights.invalidate_cache()


def test_the_first_and_last_days_data_api_accepts_are_not_bad_days(owner, ring_env):
    for day in ("1970-01-01", "2100-12-31"):
        _assert_error(owner.get(f"{FACADE}?day={day}"), "no_data")


# --- the section builders, on planted inputs (caps pinned with literals) -----------------------------

DAY = date(2026, 12, 10)


def _anomaly(z, day=DAY.isoformat(), mid="night.average_hrv"):
    return {"day": day, "id": mid, "label": "x", "unit": "ms", "value": float(z), "baseline": 50.0, "z": float(z),
            "direction": "up" if z > 0 else "down", "good": None, "tags": [], "event": None, "explained": False}


def test_alerts_keep_the_top_five_of_the_day_by_absolute_z(monkeypatch):
    other_day, not_in_catalogue = _anomaly(99, day="2026-12-09"), _anomaly(98, mid="not.a.metric")
    found = [_anomaly(z) for z in (1, -9, 3, -4, 8, 2, -5)] + [other_day, not_in_catalogue]
    monkeypatch.setattr(insights, "anomalies", lambda start, end: {"anomalies": found, "events": []})
    alerts = app_view._alerts(DAY)
    assert [a["z"] for a in alerts["items"]] == [-9.0, 8.0, -5.0, -4.0, 3.0]
    assert len(alerts["items"]) == 5 and alerts["event"] is None


def test_no_alert_and_no_event_is_no_section(monkeypatch):
    monkeypatch.setattr(insights, "anomalies", lambda start, end: {"anomalies": [], "events": []})
    assert app_view._alerts(DAY) is None


def _tag(i):
    return {"label": f"Tag {i}", "code": f"tag_{i}", "start_time": "2026-12-10T08:00:00"}


def _workout(i):
    return {"activity": "walking", "intensity": None, "start_time": None, "end_time": None, "calories": None,
            "distance": None}


def test_tags_and_workouts_are_capped_at_twenty():
    tags = app_view._tags({"night_tags": [_tag(i) for i in range(25)], "tags": [_tag(i) for i in range(25)]})
    assert len(tags["night_tags"]) == 20 and len(tags["tags"]) == 20
    assert [t["label"] for t in tags["tags"]] == [f"Tag {i}" for i in range(20)]
    workouts = app_view._workouts({"workouts": [_workout(i) for i in range(25)]})
    assert len(workouts["items"]) == 20
    assert app_view._tags({"night_tags": [], "tags": []}) is None
    assert app_view._workouts({"workouts": []}) is None


# --- imported text is bounded, and so is the whole answer --------------------------------------------

LONG_TEXTS = {"ascii": "x" * 300_000, "utf8": "\U0001F3C3" * 100_000, "escaped": "\x01\"\\" * 100_000}


def _json_size(value):
    """The bytes JSONResponse sends for `value`."""
    return len(JSONResponse(value).body)


def _strings(value):
    if isinstance(value, dict):
        return [s for v in value.values() for s in _strings(v)]
    if isinstance(value, list):
        return [s for v in value for s in _strings(v)]
    return [value] if isinstance(value, str) else []


@pytest.mark.parametrize("long", list(LONG_TEXTS))
def test_long_imported_text_never_takes_the_answer_over_its_limit(owner, ring_env, tmp_path, monkeypatch, long):
    """A full day (every section, 20 workouts and 40 tags) where each imported text is far too long."""
    from backend.src.database import engine

    try:
        _seed_test_database(tmp_path)
        with engine.begin() as conn:
            for i in range(25):
                at = {"w": f"w-long-{i}", "day": ALL_KINDS_DAY, "t": f"{ALL_KINDS_DAY} 12:{i:02d}:00.000000",
                      "night": f"2026-08-08 20:{i:02d}:00.000000", "s": f"{i}{LONG_TEXTS[long]}"}
                conn.execute(text("INSERT INTO workout (id, day, start_time, end_time, activity, intensity, calories) "
                                  "VALUES (:w, :day, :t, NULL, :s, :s, 100)"), at)
                for key in ("t", "night"):
                    conn.execute(text("INSERT INTO tag (id, start_time, tag_type_code) VALUES (:id, :at, :s)"),
                                 {"id": f"{key}-long-{i}", "at": at[key], "s": at["s"]})
        insights.invalidate_cache()
        res = owner.get(f"{FACADE}?day={ALL_KINDS_DAY}")
        assert res.status_code == 200
        assert len(res.content) <= app_view.MAX_ANSWER_BYTES == MAX_BYTES
        body = res.json()
        validate(body)  # the fields' own limits are enough here: no section lost its items
        assert [s["kind"] for s in body["sections"]] == ORDER
        assert len(_section(body, "tags")["tags"]) == 20 and len(_section(body, "workouts")["items"]) == 20
        assert _section(body, "workouts")["items"][0]["label"].endswith("\u2026")

        # The limit of the whole answer holds by itself too, if a text ever gets past the fields' limits.
        monkeypatch.setattr(app_view, "MAX_LABEL", 10_000_000)
        res = owner.get(f"{FACADE}?day={ALL_KINDS_DAY}")
        assert res.status_code == 200 and len(res.content) <= MAX_BYTES
        sections = res.json()["sections"]
        assert [s["kind"] for s in sections] == ORDER
        assert sections[-1] == {"kind": "workouts", "fallback": "Workouts: too much text to show for this day."}
    finally:
        _empty_data_tables()
        insights.invalidate_cache()


@pytest.mark.parametrize("long", list(LONG_TEXTS))
def test_clip_bounds_the_encoded_bytes_and_leaves_what_fits(long):
    clipped = app_view._clip(LONG_TEXTS[long], 80)
    assert clipped.endswith("\u2026") and 80 - 8 < _json_size(clipped) - 2 <= 80 + 3
    assert LONG_TEXTS[long].startswith(clipped[:-1])
    for fits in ("", "Alcohol", "x" * 80, "\U0001F3C3" * 20, '"' * 40, None):
        assert app_view._clip(fits, 80) == fits
    assert app_view._clip("x" * 81, 80) == "x" * 80 + "\u2026"


@pytest.mark.parametrize("long", list(LONG_TEXTS))
def test_text_passed_through_from_insights_is_bounded(monkeypatch, long):
    """Tag labels come back inside an anomaly's reasons, an event's summary and the week's sentences."""
    s, d = LONG_TEXTS[long], DAY.isoformat()
    event = {"kind": "great_recovery", "start": d, "end": d, "days": 1, "metrics": [], "summary": s}
    found = [{**_anomaly(z), "tags": [s] * 25} for z in range(1, 8)]
    monkeypatch.setattr(insights, "anomalies", lambda start, end: {"anomalies": found, "events": [event]})
    monkeypatch.setattr(insights, "weekly_summary", lambda day: {
        "week_start": d, "week_end": d, "headline": s, "sentences": [s] * 5})
    alerts, week = app_view._alerts(DAY), app_view._week(DAY)
    for text_sent in _strings(alerts) + _strings(week):
        assert _json_size(text_sent) < 1_200
    assert _json_size(alerts) < 16_000 and _json_size(week) < 2_500
    assert len(alerts["items"]) == 5 and len(alerts["items"][0]["reasons"]) == 20


def test_an_answer_still_over_the_limit_keeps_every_section_as_a_line_of_text():
    """The phone shows a known kind without its fields as its fallback text (ios DashboardSectionsTests)."""
    def big(kind, size):
        return {"kind": kind, "fallback": "f", "items": ["x" * size]}

    small = [{"kind": kind, "fallback": "f", "items": []} for kind in ("verdict", "night", "tiles")]
    page = {"contract": 1, "sections": small + [big("alerts", 9_000), big("week", 10), big("tags", 30_000),
                                                big("workouts", 15_000)]}
    out = app_view._within_limit(page)
    assert _json_size(out) <= MAX_BYTES and [s["kind"] for s in out["sections"]] == ORDER
    # The largest goes first, and nothing more than is needed.
    assert out["sections"][5] == {"kind": "tags", "fallback": "Tags: too much text to show for this day."}
    assert out["sections"][:5] == page["sections"][:5] and out["sections"][6] == page["sections"][6]
    # At the limit exactly nothing is replaced, one byte over it something is.
    for over in (0, 1):
        page = {"contract": 1, "sections": small + [big("workouts", 0)]}
        page["sections"][3]["items"] = ["x" * (MAX_BYTES - _json_size(page) + over)]
        assert _json_size(page) == MAX_BYTES + over
        assert (app_view._within_limit(page) == page) is (over == 0)


def test_the_sections_no_imported_text_reaches_always_fit():
    """Every number as long as JSON writes one: what _within_limit never replaces is under the limit by itself."""
    long = -1.2345678901234567e-300
    spark = {"start": "2026-12-10", "end": "2026-12-10", "v": [long] * 30, "low": [long] * 30, "high": [long] * 30}
    tile = {**{key: long for key in TILE_KEYS}, "sentence": "x" * 200, "spark": spark}
    item = {key: "x" * 40 for key in ITEM_KEYS}
    score = {key: "x" * 30 for key in SCORE_KEYS}
    page = {"contract": 1, "day": "2026-12-10", "prev_day": "2026-12-10", "next_day": "2026-12-10",
            "freshness": {key: "x" * 40 for key in FRESHNESS_KEYS}, "sections": [
                {"kind": "verdict", "fallback": "x" * 300, "sentence": "x" * 300, "scores": [score] * 3},
                {"kind": "night", "fallback": "x" * 200, "items": [item] * 7},
                {"kind": "tiles", "fallback": "x" * 400, "items": [tile] * 10}]}
    assert _json_size(page) < MAX_BYTES


def _detail(sleep=None, readiness=None, activity=None):
    return {"scores": {"sleep": {"score": sleep}, "readiness": {"score": readiness}, "activity": {"score": activity}},
            "resilience": None}


BASE = {
    "sleep.score": {"id": "sleep.score", "value": 80, "baseline": 80, "low": 70, "high": 90, "status": "normal",
                    "good": None},
    "night.average_hrv": {"id": "night.average_hrv", "value": 70, "baseline": 55, "low": 50, "high": 60,
                          "status": "normal", "good": None},
}


def test_one_score_is_enough_for_the_score_sentence():
    assert app_view._verdict(_detail(sleep=80), BASE)["sentence"] == "Sleep is in its usual range."


def test_without_scores_the_verdict_is_measured():
    assert app_view._verdict(_detail(), BASE)["sentence"] == (
        "Oura's scores aren't in your data for this day. From your measurements: HRV is above your usual.")
    assert app_view._verdict(_detail(), {})["sentence"] == (
        "No scores for this day yet. They appear after your ring syncs.")


def _fake_spark(with_values):
    def spark(mid, day):
        v = [None] * 29 + [1.0] if mid in with_values else [None] * 30  # one value in 30 days is history
        return {"start": "2026-11-11", "end": day.isoformat(), "v": v, "low": [None] * 30, "high": [None] * 30}
    return spark


def test_a_tile_with_no_history_of_its_own_takes_its_stand_in(monkeypatch):
    """The tile and its stand-in are both missing today; only the stand-in has values in 30 days."""
    monkeypatch.setattr(app_view, "_spark", _fake_spark({"body.skin_temp_deviation", "night.average_hrv"}))
    metrics = {tid: None for tid in app_view.TODAY_TILES} | {"body.skin_temp_deviation": None}
    tiles = {t["id"]: t for t in app_view._tiles({"metrics": metrics}, {}, DAY)["items"]}
    assert list(tiles) == ["night.average_hrv", "readiness.temperature_deviation"]
    temperature = tiles["readiness.temperature_deviation"]
    assert (temperature["source"], temperature["note"], temperature["value"]) == (
        "body.skin_temp_deviation", "From raw readings", None)
    assert tiles["night.average_hrv"]["source"] == "night.average_hrv"


def test_a_tile_with_history_of_its_own_keeps_it(monkeypatch):
    own_and_stand_in = {"readiness.temperature_deviation", "body.skin_temp_deviation"}
    monkeypatch.setattr(app_view, "_spark", _fake_spark(own_and_stand_in))
    metrics = {tid: None for tid in app_view.TODAY_TILES} | {"body.skin_temp_deviation": None}
    tiles = app_view._tiles({"metrics": metrics}, {}, DAY)["items"]
    assert [(t["id"], t["source"], t["note"]) for t in tiles] == [
        ("readiness.temperature_deviation", "readiness.temperature_deviation", None)]


def test_a_bedtime_alert_is_hours_after_midnight():
    item = app_view._item("night.bedtime", "Bedtime", 5.25)  # the catalogue's 18-based 23:15
    assert (item["value"], item["display"], item["value_kind"]) == (23.25, "23:15", "time_of_day")
    late = app_view._item("night.bedtime", "Bedtime", 7.5)
    assert (late["value"], late["display"]) == (1.5, "01:30")
