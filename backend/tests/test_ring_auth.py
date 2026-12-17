"""
Device tokens in the auth middleware and the scope rules of design B1 (backend/src/api/auth.py).

The real ring routes come later (WP1). A throwaway route that answers every method on every path under
/api/ring/v1/ is inserted at the front of the test app's routes for this module, so a request the
middleware lets through gets 200 from it and a refusal can only come from the middleware.
"""
import json

import pytest
from fastapi import Request
from fastapi.routing import APIRoute
from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from backend.src.api import auth
from backend.src.ring import devices
from backend.src.ring.errors import ERRORS

from conftest import TEST_TOKEN

PASSWORD = "correct horse battery"
CERT = "0123456789abcdef0123456789abcdef01234567"
OTHER_CERT = "fedcba9876543210fedcba9876543210fedcba98"
EVIL_ORIGIN = "https://evil.example"

DEVICE_ONLY = [
    ("POST", "/api/ring/v1/batches"),
    ("PUT", "/api/ring/v1/rings/ABC123"),
    ("PUT", "/api/ring/v1/rings/ABC123/key"),
    ("PUT", "/api/ring/v1/rings/ABC123/key/verified"),
    # Variants a router might still send to the same handlers, and serials the route would reject.
    ("POST", "/api/ring/v1/batches/"),
    ("PUT", "/api/ring/v1/rings/ABC123/"),
    ("PUT", "/api/ring/v1/rings/ABC123/key/"),
    ("PUT", "/api/ring/v1/rings/ABC123/key/verified/"),
    ("PUT", "/api/ring/v1/rings/not-a-serial!/key"),
    # The reset report and its withdrawal (amendment 29 section 8.6).
    ("PUT", "/api/ring/v1/rings/ABC123/reset"),
    ("DELETE", "/api/ring/v1/rings/ABC123/reset"),
    ("PUT", "/api/ring/v1/rings/ABC123/reset/"),
    ("DELETE", "/api/ring/v1/rings/ABC123/reset/"),
    # The dashboard-token request (amendment 30).
    ("POST", "/api/ring/v1/dashboard-token"),
    ("POST", "/api/ring/v1/dashboard-token/"),
    # The sync log (amendment 31).
    ("POST", "/api/ring/v1/diagnostics"),
    ("POST", "/api/ring/v1/diagnostics/"),
]
SHARED = [("GET", "/api/ring/v1/status"), ("GET", "/api/ring/v1/rings/ABC123")]
NOT_RING = ["/api/day/latest", "/api/schema", "/api/health", "/api/auth/status", "/api/ring/v1", "/api/ring/v2/status",
            "/api/ringx/v1/status", "/docs"]


@pytest.fixture(scope="module")
def probe(app):
    async def ring_probe(request: Request, rest: str):
        info = auth._request_auth(request)
        return {"method": info.method, "device_id": info.device_id, "device": auth.request_device(request)}

    route = APIRoute("/api/ring/v1/{rest:path}", ring_probe, methods=["GET", "POST", "PUT", "DELETE", "PATCH"])
    app.router.routes.insert(0, route)
    yield
    app.router.routes.remove(route)


@pytest.fixture
def env(ring_env, probe):
    auth._reset_state_for_tests()
    yield ring_env
    auth._reset_state_for_tests()


@pytest.fixture
def anon(app):
    return TestClient(app)


def _bearer(token: str) -> dict:
    return {"Authorization": f"Bearer {token}"}


def _scratch_device(env, name="rehearsal"):
    env.set_role("scratch")
    device_id, token = devices.create_device(name)
    return device_id, token


def _session_client(app) -> TestClient:
    auth.set_password(PASSWORD)
    c = TestClient(app)
    assert c.post("/api/auth/login", json={"password": PASSWORD}).status_code == 200
    assert c.cookies.get(auth.SESSION_COOKIE)
    return c


def _assert_ring_error(res, status: int, code: str, *secrets: str):
    assert res.status_code == status, res.text
    assert res.json() == {"detail": ERRORS[code][1], "code": code}
    for secret in secrets:
        assert secret not in res.text


# --- a device token reaches ring paths -------------------------------------------------------------

def test_a_valid_token_reaches_the_route(env, anon):
    device_id, token = _scratch_device(env)
    for method, path in SHARED + DEVICE_ONLY[:4]:
        res = anon.request(method, path, headers=_bearer(token))
        assert res.status_code == 200, (method, path, res.text)
        assert res.json() == {"method": "device", "device_id": device_id, "device": [device_id, "rehearsal"]}


def test_request_device_is_none_for_other_credentials(env, app, client):
    assert client.get("/api/ring/v1/status").json() == {"method": "token", "device_id": None, "device": None}
    session = _session_client(app)
    assert session.get("/api/ring/v1/status").json()["device"] is None


def test_a_revoked_token_gets_bad_token(env, anon):
    _, token = _scratch_device(env)
    assert anon.get("/api/ring/v1/status", headers=_bearer(token)).status_code == 200
    assert devices.revoke_device("rehearsal") is True
    _assert_ring_error(anon.get("/api/ring/v1/status", headers=_bearer(token)), 401, "bad_token", token)
    _assert_ring_error(anon.post("/api/ring/v1/batches", headers=_bearer(token)), 401, "bad_token", token)


@pytest.mark.parametrize("make_bad", [
    lambda t: "cor1_",
    lambda t: "cor1_garbage",
    lambda t: t[:-1],
    lambda t: t + "x",
    lambda t: t[:-1] + ("A" if t[-1] != "A" else "B"),     # wrong secret
    lambda t: "cor1_00000000_" + t[14:],                   # unknown id
])
def test_a_malformed_or_wrong_token_gets_bad_token(env, anon, make_bad):
    _, token = _scratch_device(env)
    bad = make_bad(token)
    for method, path in [("GET", "/api/ring/v1/status"), ("POST", "/api/ring/v1/batches")]:
        _assert_ring_error(anon.request(method, path, headers=_bearer(bad)), 401, "bad_token", bad)


def test_bearer_scheme_is_case_insensitive_like_the_launch_token(env, anon):
    device_id, token = _scratch_device(env)
    res = anon.get("/api/ring/v1/status", headers={"Authorization": f"bearer  {token} "})
    assert res.json()["device_id"] == device_id


# --- no credentials --------------------------------------------------------------------------------

@pytest.mark.parametrize("headers", [
    {}, {"Authorization": "Bearer not-a-device-token"}, {"Authorization": "Basic eA=="},
])
def test_no_credentials_on_a_ring_path(env, anon, headers):
    for method, path in SHARED + DEVICE_ONLY[:4] + [("GET", "/api/ring/v1/anything")]:
        _assert_ring_error(anon.request(method, path, headers=headers), 401, "no_credentials")


def test_other_paths_keep_their_old_answer_without_credentials(env, anon):
    res = anon.get("/api/schema")
    assert res.status_code == 401 and res.json() == {"detail": "Not authenticated"}
    assert anon.get("/api/health").status_code == 200


def test_a_cors_preflight_on_a_ring_path_is_not_answered_by_auth(env, anon):
    preflight = {"Origin": "http://localhost:5173", "Access-Control-Request-Method": "POST"}
    res = anon.options("/api/ring/v1/batches", headers=preflight)
    assert res.status_code != 401


# --- a failing device token never falls through to the cookie --------------------------------------

def test_a_failing_device_token_does_not_fall_through_to_a_session(env, app):
    _, token = _scratch_device(env)
    devices.revoke_device("rehearsal")
    session = _session_client(app)
    assert session.get("/api/ring/v1/status").status_code == 200
    assert session.get("/api/schema").status_code == 200
    for bad in (token, "cor1_garbage"):
        for method, path in [("GET", "/api/ring/v1/status"), ("GET", "/api/schema"), ("GET", "/api/auth/status")]:
            res = session.request(method, path, headers=_bearer(bad))
            _assert_ring_error(res, 401, "bad_token", bad)


def test_the_launch_token_is_tried_first(env, anon, monkeypatch):
    """Order: launch token, device token, session. A launch token that looks like a device token is still one."""
    assert anon.get("/api/ring/v1/status", headers=_bearer(TEST_TOKEN)).json()["method"] == "token"
    _, token = _scratch_device(env)
    devices.revoke_device("rehearsal")
    monkeypatch.setenv(auth.TOKEN_ENV, token)
    assert anon.get("/api/ring/v1/status", headers=_bearer(token)).json()["method"] == "token"


# --- the certificate binding -----------------------------------------------------------------------

def test_fingerprint_binding(env, anon):
    device_id, token = devices.create_device("iphone", cert_sha1=CERT)  # role "live"
    ok = anon.get("/api/ring/v1/status", headers={**_bearer(token), "X-Client-Fingerprint": CERT.upper()})
    assert ok.status_code == 200 and ok.json()["device_id"] == device_id
    for headers in ({}, {"X-Client-Fingerprint": OTHER_CERT}, {"X-Client-Fingerprint": ""}):
        res = anon.get("/api/ring/v1/status", headers={**_bearer(token), **headers})
        _assert_ring_error(res, 401, "bad_token", token)
    # The same header twice (a client's and a proxy's) never matches.
    res = anon.get("/api/ring/v1/status", headers=[("Authorization", f"Bearer {token}"),
                                                   ("X-Client-Fingerprint", CERT), ("X-Client-Fingerprint", CERT)])
    _assert_ring_error(res, 401, "bad_token", token)


def test_a_token_without_cert_sha1_skips_the_fingerprint_check(env, anon):
    device_id, token = _scratch_device(env)
    for headers in ({}, {"X-Client-Fingerprint": OTHER_CERT}, {"X-Client-Fingerprint": "junk"}):
        res = anon.get("/api/ring/v1/status", headers={**_bearer(token), **headers})
        assert res.status_code == 200 and res.json()["device_id"] == device_id


# --- scope -----------------------------------------------------------------------------------------

@pytest.mark.parametrize("path", NOT_RING)
def test_a_device_token_outside_the_ring_api_gets_scope(env, anon, path):
    _, token = _scratch_device(env)
    for method in ("GET", "POST"):
        _assert_ring_error(anon.request(method, path, headers=_bearer(token)), 403, "scope", token)


def test_a_device_token_on_a_websocket_outside_the_ring_api_is_closed(env, anon):
    _, token = _scratch_device(env)
    with pytest.raises(WebSocketDisconnect) as closed:
        with anon.websocket_connect("/api/anything", headers=_bearer(token)):
            pass
    assert closed.value.code == 1008


@pytest.mark.parametrize("method,path", DEVICE_ONLY)
def test_a_session_or_launch_token_on_a_device_only_path_gets_scope(env, app, client, method, path):
    session = _session_client(app)
    _assert_ring_error(session.request(method, path), 403, "scope")
    _assert_ring_error(client.request(method, path), 403, "scope")


@pytest.mark.parametrize("method,path", SHARED + [("POST", "/api/ring/v1/status"), ("GET", "/api/ring/v1/batches"),
                                                  ("DELETE", "/api/ring/v1/rings/ABC123/key")])
def test_a_session_or_launch_token_elsewhere_under_the_ring_api_passes(env, app, client, method, path):
    """Endpoints 2 and 6 take any credential; other paths reach the router (WP1 answers 404 there)."""
    session = _session_client(app)
    assert session.request(method, path).json()["method"] == "session"
    assert client.request(method, path).json()["method"] == "token"


# --- CSRF ------------------------------------------------------------------------------------------

def test_csrf_is_skipped_for_a_device_token(env, app):
    device_id, token = _scratch_device(env)
    c = TestClient(app)
    for method, path in [("POST", "/api/ring/v1/batches"), ("PUT", "/api/ring/v1/rings/ABC123/key")]:
        res = c.request(method, path, headers={**_bearer(token), "Origin": EVIL_ORIGIN})
        assert res.status_code == 200 and res.json()["device_id"] == device_id
    # The check still applies to a session on a ring path.
    session = _session_client(app)
    res = session.post("/api/ring/v1/status", headers={"Origin": EVIL_ORIGIN})
    _assert_ring_error(res, 403, "scope")                    # under the ring API every error has a code (A3)


# --- first use -------------------------------------------------------------------------------------

def test_first_used_at_is_set_once(env, anon, monkeypatch):
    _scratch_device(env)
    token = _scratch_device(env, "phone")[1]
    assert [d["first_used_at"] for d in devices.list_devices()] == [None, None]
    monkeypatch.setattr(devices, "_utc_now_iso", lambda: "2027-01-01T00:00:00+00:00")
    assert anon.get("/api/ring/v1/status", headers=_bearer(token)).status_code == 200
    monkeypatch.setattr(devices, "_utc_now_iso", lambda: "2027-06-01T00:00:00+00:00")
    assert anon.post("/api/ring/v1/batches", headers=_bearer(token)).status_code == 200
    assert anon.get("/api/ring/v1/status", headers=_bearer(token)).status_code == 200
    by_name = {d["name"]: d["first_used_at"] for d in devices.list_devices()}
    assert by_name == {"phone": "2027-01-01T00:00:00+00:00", "rehearsal": None}


def test_a_token_refused_for_scope_still_counts_as_used(env, anon):
    """The token verified; only the path was wrong. The owner sees that the token has been used."""
    _, token = _scratch_device(env)
    _assert_ring_error(anon.get("/api/schema", headers=_bearer(token)), 403, "scope", token)
    assert devices.list_devices()[0]["first_used_at"] is not None


def test_a_bad_token_does_not_set_first_used_at(env, anon):
    _, token = devices.create_device("iphone", cert_sha1=CERT)
    anon.get("/api/ring/v1/status", headers={**_bearer(token), "X-Client-Fingerprint": OTHER_CERT})
    anon.get("/api/ring/v1/status", headers=_bearer(token[:-1] + "-"))
    assert devices.list_devices()[0]["first_used_at"] is None


def test_an_unreadable_devices_file_refuses_every_device_token(env, anon):
    _, token = _scratch_device(env)
    path = devices._path()
    path.write_text(json.dumps({"version": 1, "devices": "broken"}), encoding="utf-8")
    _assert_ring_error(anon.get("/api/ring/v1/status", headers=_bearer(token)), 401, "bad_token", token)


# --- the advisor cannot read the ring tables --------------------------------------------------------

def _ring_tables():
    from conftest import RING_TABLES

    return RING_TABLES


def test_the_advisor_list_is_the_seven_ring_tables():
    from backend.src.advisor import sql as advisor_sql

    assert advisor_sql.RING_RAW_TABLES == frozenset(_ring_tables())
    assert len(advisor_sql.RING_RAW_TABLES) == 7
    assert not advisor_sql.RING_RAW_TABLES & set(advisor_sql.HINT_TABLES)


@pytest.mark.parametrize("table", _ring_tables())
@pytest.mark.parametrize("template", [
    "SELECT * FROM {t}",
    "SELECT count(*) FROM {t}",
    "SELECT COUNT(1) FROM {T}",
    "SELECT 1 FROM main.{t} LIMIT 1",
    "SELECT rowid FROM {t}",
    "SELECT EXISTS (SELECT 1 FROM {t})",
    "SELECT (SELECT count(*) FROM {t}) AS n",
    "WITH x AS (SELECT * FROM {t}) SELECT count(*) FROM x",
    "SELECT * FROM heart_rate WHERE 0 < (SELECT count(*) FROM \"{T}\")",
    "SELECT max(rowid) FROM {t}",
])
def test_the_advisor_cannot_select_from_a_ring_table(ring_env, table, template):
    from backend.src.advisor.sql import SqlError, run_select

    with pytest.raises(SqlError):
        run_select(template.format(t=table, T=table.upper()))


@pytest.mark.parametrize("query", [
    "SELECT name, sum(ncell) FROM dbstat WHERE name = 'ring_record' GROUP BY name",
    "SELECT * FROM sqlite_sequence",
    "SELECT seq FROM SQLITE_SEQUENCE WHERE name = 'ring_record'",
    "SELECT count(*) FROM sqlite_sequence",
])
def test_the_advisor_cannot_count_ring_rows_another_way(ring_env, query):
    """AUTOINCREMENT keeps each ring table's highest id in sqlite_sequence: in effect its row count."""
    from sqlalchemy import text

    from backend.src.advisor.sql import SqlError, run_select
    from backend.src.database import engine

    with engine.begin() as conn:
        conn.execute(text("INSERT INTO ring_device (serial, created_at_ms) VALUES ('SYNTHETIC1', 1)"))
        assert conn.execute(text("SELECT count(*) FROM sqlite_sequence WHERE name = 'ring_device'")).scalar() == 1
    with pytest.raises(SqlError):
        run_select(query)


def test_the_advisor_still_reads_the_decoded_tables(ring_env):
    from backend.src.advisor.sql import run_select

    for table in ("heart_rate", "temperature", "ring_battery", "sleep_session", "sleep"):
        assert run_select(f"SELECT count(*) FROM {table}")["row_count"] == 1
    names = run_select("SELECT name FROM sqlite_master WHERE type = 'table'")["rows"]
    assert ["ring_record"] in names  # the schema stays visible; only the rows are hidden
