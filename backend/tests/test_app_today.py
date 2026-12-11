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
from datetime import date, datetime, timedelta
from pathlib import Path

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import text

from backend.src import app_view, insights
from backend.src.api import app_routes, auth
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


def _get(client, query=""):
    res = client.get(FACADE + query, follow_redirects=False)
    body = res.json()
    if res.status_code == 200:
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

    try:
        with _ring_env_context():
            _empty_data_tables()
            capture("empty", "", "?day=2026-11-30")
            _plant_ring(random.Random(5))
            capture("ring_only", "", f"?day={RING_FIRST}", f"?day={RING_FIRST + timedelta(days=9)}")
            _seed_test_database(tmp_path_factory.mktemp("export"))
            capture("mixed", "", "?day=2026-12-10", f"?day={RING_FIRST}", "?day=2026-11-30")
        # Leaving the ring context removed the ring rows: the export alone is left.
        capture("export_only", "", "?day=2026-11-30", f"?day={ALL_KINDS_DAY}", "?day=2026-04-05")
    finally:
        _empty_data_tables()
        insights.invalidate_cache()
    return out


CAPTURED = {"empty": ("empty", ""), "export_only": ("export_only", ""), "ring_only": ("ring_only", ""),
            "mixed": ("mixed", "?day=2026-12-10"), "all_kinds": ("export_only", f"?day={ALL_KINDS_DAY}")}


# --- the validator ------------------------------------------------------------------------------------

def _number(v):
    return v is None or (isinstance(v, (int, float)) and not isinstance(v, bool))


def _check_item(item, keys):
    assert set(item) == keys, set(item) ^ keys
    assert item["value_kind"] in VALUE_KINDS
    assert _number(item.get("value"))
    assert isinstance(item.get("display", ""), str) and item.get("display", "x")


def validate(body):
    assert set(body) == TOP_KEYS
    assert body["contract"] == 1
    for key in ("day", "prev_day", "next_day"):
        assert body[key] is None or date.fromisoformat(body[key])
    assert set(body["freshness"]) == FRESHNESS_KEYS and isinstance(body["freshness"]["text"], str)
    kinds = [s["kind"] for s in body["sections"]]
    assert kinds == sorted(kinds, key=ORDER.index) and len(set(kinds)) == len(kinds)
    assert {"verdict", "night", "tiles", "week"} <= set(kinds)
    for s in body["sections"]:
        assert set(s) == SECTION_KEYS[s["kind"]], s["kind"]
        assert isinstance(s["fallback"], str) and s["fallback"]
        if s["kind"] == "verdict":
            assert [x["kind"] for x in s["scores"]] == ["sleep", "readiness", "activity"]
            for x in s["scores"]:
                _check_item(x, SCORE_KEYS)
                assert x["vs_usual"] in WHERE
            assert s["resilience"] is None or set(s["resilience"]) == {"level", "label"}
        elif s["kind"] == "night":
            for x in s["items"]:
                _check_item(x, ITEM_KEYS)
        elif s["kind"] == "tiles":
            assert 1 <= len(s["items"]) <= 10
            for x in s["items"]:
                _check_item(x, TILE_KEYS)
                assert x["id"] in app_view.TODAY_TILES and x["source"] in CATALOG and x["vs_usual"] in WHERE
                spark = x["spark"]
                assert set(spark) == {"start", "end", "v", "low", "high"}
                assert len(spark["v"]) == len(spark["low"]) == len(spark["high"]) <= app_view.MAX_POINTS
                assert any(v is not None for v in spark["v"]) and all(map(_number, spark["v"] + spark["low"]))
        elif s["kind"] == "alerts":
            assert len(s["items"]) <= app_view.ALERTS <= 20
            for x in s["items"]:
                _check_item(x, ALERT_KEYS)
                assert x["id"] in CATALOG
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
    assert seen == {"export_only", "ring_only", "mixed"}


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
    assert body["freshness"]["text"].startswith("Data up to ")
    first = bodies[("ring_only", f"?day={RING_FIRST}")][1]
    assert _section(first, "verdict")["sentence"] == "No scores for this day yet. They appear after your ring syncs."
    assert first["prev_day"] is None


def test_mixed(bodies):
    _, latest, _ = bodies[("mixed", "")]
    assert latest["day"] == RING_LAST.isoformat()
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


@pytest.mark.parametrize("query", [
    "?day=bad", "?day=2026-02-30", "?day=2026-2-01", "?day=LATEST", "?day=latest%20", "?day=",
    "?day=%EF%BC%92%EF%BC%90%EF%BC%92%EF%BC%96-01-01", "?day=2026-01-01&day=2026-01-02", "?day=" + "9" * 5000,
    "?day=<script>",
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


def test_the_status_it_reads_has_no_device_list(owner, ring_env, monkeypatch):
    seen = {}
    monkeypatch.setattr(app_view, "today", lambda day, ring_status: seen.update(s=ring_status) or {"contract": 1})
    owner.get(FACADE)
    assert seen["s"] is not None and "devices" not in seen["s"]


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
