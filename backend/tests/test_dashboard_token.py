"""
The read-only dashboard token (`cod1_`, scope "dashboard"; backend/src/ring/devices.py and the scope rule
in backend/src/api/auth.py). It is bound to the ring device's certificate, may only GET the exact paths of
the /api/app/v1 facade, and is never a ring device token, nor a ring token a dashboard token.

A throwaway route that answers every method on every path under /api/app/v1/ and /api/ring/v1/ is put at
the front of the app's routes for this module, so a request the middleware lets through gets 200 from it
and a refusal can only come from the middleware.
"""
import ast
import asyncio
import hashlib
import json
import re
import subprocess
import threading
import types
from pathlib import Path

import pytest
from fastapi import Request
from fastapi.routing import APIRoute
from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from backend.src import cli
from backend.src.api import auth
from backend.src.ring import devices, service
from backend.src.ring.errors import ERRORS

from conftest import TEST_TOKEN, without_git_history
from test_api import _flatten_routes

PASSWORD = "correct horse battery"
CERT = "0123456789abcdef0123456789abcdef01234567"
OTHER_CERT = "fedcba9876543210fedcba9876543210fedcba98"
FACADE = "/api/app/v1/today"
# Release 2's paths, one per pattern of auth._DASHBOARD_ENDPOINTS after the first.
RELEASE2 = ["/api/app/v1/night/latest", "/api/app/v1/night/2026-12-10", "/api/app/v1/metric/night.average_hrv",
            "/api/app/v1/week", "/api/app/v1/metrics"]
ALL_METHODS = ["GET", "POST", "PUT", "DELETE", "PATCH", "OPTIONS", "HEAD"]
REPO = Path(__file__).resolve().parents[2]
BEFORE = "163ac3a"  # main before dashboard tokens


@pytest.fixture(scope="module")
def probe(app):
    async def answer(request: Request, rest: str):
        info = auth._request_auth(request)
        return {"method": info.method, "device_id": info.device_id, "thread": threading.get_ident()}

    routes = [APIRoute("/api/app/v1/{rest:path}", answer, methods=ALL_METHODS),
              APIRoute("/api/ring/v1/{rest:path}", answer, methods=ALL_METHODS)]
    for route in routes:
        app.router.routes.insert(0, route)
    yield routes
    for route in routes:
        app.router.routes.remove(route)


@pytest.fixture
def env(ring_env, probe):
    auth._reset_state_for_tests()
    yield ring_env
    auth._reset_state_for_tests()


@pytest.fixture
def anon(app):
    return TestClient(app)


def _headers(token: str, cert: str = CERT) -> dict:
    out = {"Authorization": f"Bearer {token}"}
    if cert is not None:
        out["X-Client-Fingerprint"] = cert
    return out


def _assert_ring_error(res, status: int, code: str, *secrets: str):
    assert res.status_code == status, res.text
    if res.request.method != "HEAD":
        assert res.json() == {"detail": ERRORS[code][1], "code": code}
    for secret in secrets:
        assert secret not in res.text


def _phone(env, with_dashboard=True):
    """A ring device "phone" bound to CERT and its dashboard token: (ring id, ring token, dash id, dash token)."""
    if with_dashboard:
        return devices.create_device("phone", CERT, with_dashboard=True)
    device_id, token = devices.create_device("phone", CERT)
    return device_id, token, None, None


def _by_name():
    return {d["name"]: d for d in devices.list_devices()}


def _plant(entries: dict) -> None:
    """Writes ring_devices.json with these entries {id: (name, scope, token, cert)} as given."""
    data = {"version": 1, "devices": {
        device_id: {"name": name, "scope": scope, "token_sha256": hashlib.sha256(token.encode()).hexdigest(),
                    "cert_sha1": cert, "created_at": "2027-01-01T00:00:00+00:00", "first_used_at": None,
                    "revoked_at": None}
        for device_id, (name, scope, token, cert) in entries.items()}}
    devices._path().write_text(json.dumps(data), encoding="utf-8")
    devices._reset_for_tests()


# --- devices.py: minting ---------------------------------------------------------------------------

def test_create_device_with_dashboard_writes_both_entries_in_one_write(env, monkeypatch):
    writes = []
    real = devices.write_private
    monkeypatch.setattr(devices, "write_private", lambda path, text: (writes.append(text), real(path, text)))
    ring_id, ring_token, dash_id, dash_token = devices.create_device("phone", CERT.upper(), with_dashboard=True)
    assert len(writes) == 1
    assert ring_token.startswith("cor1_") and dash_token.startswith("cod1_") and len(dash_token) == len(ring_token)
    assert devices._parse_token(dash_token, devices.DASHBOARD_PREFIX) == dash_id
    listed = _by_name()
    assert listed["phone"]["scope"] == "ring" and listed["phone-dash"]["scope"] == "dashboard"
    assert listed["phone"]["cert_sha1"] == listed["phone-dash"]["cert_sha1"] == CERT
    assert devices.verify(ring_token, CERT) == ring_id
    assert devices.verify_dashboard(dash_token, CERT) == dash_id


def test_create_device_without_dashboard_is_unchanged(env):
    result = devices.create_device("phone", CERT)
    assert len(result) == 2 and [d["name"] for d in devices.list_devices()] == ["phone"]


@pytest.mark.parametrize("name", ["phone-dash", "a-dash"])
def test_a_ring_name_ending_in_dash_is_refused(env, name):
    for kwargs in ({}, {"with_dashboard": True}):
        with pytest.raises(devices.DeviceError):
            devices.create_device(name, CERT, **kwargs)
    assert devices.list_devices() == []


def test_with_dashboard_needs_a_certificate_and_a_short_name(env):
    env.set_role("scratch")  # a scratch ring device needs no certificate; its dashboard token still does
    with pytest.raises(devices.DeviceError):
        devices.create_device("phone", None, with_dashboard=True)
    with pytest.raises(devices.DeviceError):
        devices.create_device("p" * 28, CERT, with_dashboard=True)
    assert devices.list_devices() == []
    assert len(devices.create_device("p" * 27, CERT, with_dashboard=True)) == 4
    assert sorted(_by_name()) == ["p" * 27, "p" * 27 + "-dash"]


def test_with_dashboard_changes_nothing_when_the_dashboard_name_is_taken(env):
    _plant({"abcd1234": ("phone-dash", "ring", "cor1_x", CERT)})
    with pytest.raises(devices.DeviceError):
        devices.create_device("phone", CERT, with_dashboard=True)
    assert sorted(_by_name()) == ["phone-dash"]


def test_a_dashboard_token_revoked_alone_can_be_minted_again(env):
    """The design's "run add-dash again": a revoked dashboard token gives way to a new one."""
    _, ring_token, old_id, old_token = _phone(env)
    assert devices.revoke_device("phone-dash") is True
    new_id, new_token = devices.create_dashboard("phone")
    assert new_token != old_token and new_id != old_id
    assert devices.verify_dashboard(new_token, CERT) == new_id
    assert devices.verify_dashboard(old_token, CERT) is None
    listed = [d for d in devices.list_devices() if d["name"] == "phone-dash"]
    assert len(listed) == 1 and listed[0]["id"] == new_id and not listed[0]["revoked"]  # never two of one name
    assert devices.verify(ring_token, CERT) is not None  # the ring device is untouched
    with pytest.raises(devices.DeviceError):
        devices.create_dashboard("phone")  # a live dashboard token still refuses a second one


def test_a_revoked_entry_of_another_scope_is_not_replaced(env):
    _plant({"11111111": ("phone", "ring", "cor1_a", CERT), "22222222": ("phone-dash", "ring", "cor1_b", CERT)})
    devices.revoke_device("phone-dash")
    before = devices._path().read_bytes()
    with pytest.raises(devices.DeviceError):
        devices.create_dashboard("phone")
    assert devices._path().read_bytes() == before


def test_create_dashboard_binds_the_base_certificate(env):
    ring_id, _, _, _ = _phone(env, with_dashboard=False)
    dash_id, dash_token = devices.create_dashboard("phone")
    assert dash_token.startswith("cod1_") and dash_id != ring_id
    entry = _by_name()["phone-dash"]
    assert (entry["scope"], entry["cert_sha1"], entry["revoked"]) == ("dashboard", CERT, False)
    with pytest.raises(devices.DeviceError):
        devices.create_dashboard("phone")  # one per device: the name is taken


def test_create_dashboard_refuses_a_base_that_is_not_a_live_ring_device_with_a_certificate(env):
    _plant({"11111111": ("nocert", "ring", "cor1_a", None), "22222222": ("gone", "ring", "cor1_b", CERT),
            "33333333": ("other", "admin", "x", CERT), "44444444": ("pad-dash", "dashboard", "cod1_c", CERT)})
    devices.revoke_device("gone")
    before = devices._path().read_bytes()
    for base in ("nocert", "gone", "other", "pad-dash", "missing", "x" * 28, "Bad Name", 7):
        with pytest.raises(devices.DeviceError):
            devices.create_dashboard(base)
    assert devices._path().read_bytes() == before


# --- devices.py: verifying -------------------------------------------------------------------------

def test_verify_dashboard_always_needs_the_certificate(env):
    _, _, dash_id, dash_token = _phone(env)
    for header in (None, "", OTHER_CERT, "junk", f"{CERT}, {CERT}"):
        assert devices.verify_dashboard(dash_token, header) is None
    assert _by_name()["phone-dash"]["first_used_at"] is None
    assert devices.verify_dashboard(dash_token, f" {CERT.upper()} ") == dash_id
    assert _by_name()["phone-dash"]["first_used_at"] is not None


def test_a_dashboard_entry_without_a_certificate_accepts_nothing(env):
    token = "cod1_abcd1234_" + "A" * 43
    for cert in (None, "not-a-fingerprint"):
        _plant({"abcd1234": ("phone-dash", "dashboard", token, cert)})
        for header in (None, CERT, "not-a-fingerprint"):
            assert devices.verify_dashboard(token, header) is None
            assert devices.dashboard_first_use_pending(token, header) is False


def test_a_revoked_dashboard_token_is_refused(env):
    _, _, _, dash_token = _phone(env)
    assert devices.revoke_device("phone-dash") is True
    assert devices.verify_dashboard(dash_token, CERT) is None
    assert _by_name()["phone"]["revoked"] is False  # the ring device is left as it is


def test_a_cod1_id_pointing_at_a_ring_entry_is_refused_and_the_reverse(env):
    """The id picks the entry; the entry's scope must match the prefix, even when the hash matches the token."""
    cod = "cod1_abcd1234_" + "A" * 43
    cor = "cor1_dcba4321_" + "B" * 43
    _plant({"abcd1234": ("phone", "ring", cod, CERT), "dcba4321": ("phone-dash", "dashboard", cor, CERT)})
    assert devices.verify_dashboard(cod, CERT) is None
    assert devices.verify(cor, CERT) is None
    assert devices.verify(cod, CERT) is None and devices.verify_dashboard(cor, CERT) is None  # wrong prefix
    # The control: with matching scopes the same tokens verify.
    _plant({"abcd1234": ("phone-dash", "dashboard", cod, CERT), "dcba4321": ("phone", "ring", cor, CERT)})
    assert devices.verify_dashboard(cod, CERT) == "abcd1234"
    assert devices.verify(cor, CERT) == "dcba4321"


def test_a_real_ring_token_is_not_a_dashboard_token_and_the_reverse(env):
    ring_id, ring_token, dash_id, dash_token = _phone(env)
    swapped_ring = "cod1_" + ring_token[5:]
    swapped_dash = "cor1_" + dash_token[5:]
    assert devices.verify_dashboard(swapped_ring, CERT) is None and devices.verify_dashboard(ring_token, CERT) is None
    assert devices.verify(swapped_dash, CERT) is None and devices.verify(dash_token, CERT) is None


# --- devices.py: revoking --------------------------------------------------------------------------

def test_revoking_a_device_revokes_its_dashboard_token(env):
    _, ring_token, _, dash_token = _phone(env)
    assert devices.revoke_device("phone") is True
    listed = _by_name()
    assert listed["phone"]["revoked"] and listed["phone-dash"]["revoked"]
    assert devices.verify(ring_token, CERT) is None and devices.verify_dashboard(dash_token, CERT) is None


def test_the_cli_says_when_the_dashboard_token_is_revoked_too(env, capsys):
    _phone(env)
    devices.create_device("tablet", CERT)
    said = "Its dashboard token phone-dash is revoked too."
    assert cli.main(["ring", "revoke-device", "phone"]) == 0
    assert said in capsys.readouterr().out
    assert cli.main(["ring", "revoke-device", "phone"]) == 0  # already revoked: nothing cascades now
    assert "dashboard" not in capsys.readouterr().out
    assert cli.main(["ring", "revoke-device", "tablet"]) == 0  # it has no dashboard token
    assert "dashboard" not in capsys.readouterr().out


def test_the_status_lists_the_phone_once_and_the_cli_lists_both(env, capsys):
    """A dashboard token is not an upload device, but the owner sees in the CLI what can read the dashboard."""
    ring_id, _, _, _ = _phone(env)
    assert [(d["id"], d["name"]) for d in service.status(include_devices=True)["devices"]] == [(ring_id, "phone")]
    assert cli.main(["ring", "status"]) == 0
    out = capsys.readouterr().out
    assert "  phone: active" in out and "  phone-dash: active" in out
    assert cli.main(["ring", "list-devices"]) == 0
    assert "phone-dash" in capsys.readouterr().out


def test_the_cascade_reaches_dashboard_entries_only(env):
    _plant({"abcd1234": ("phone", "ring", "cor1_a", CERT), "dcba4321": ("phone-dash", "ring", "cor1_b", CERT),
            "11112222": ("tab", "ring", "cor1_c", CERT), "33334444": ("tab-dash", "admin", "x", CERT),
            "55556666": ("pad-dash", "dashboard", "cod1_d", CERT)})
    assert devices.revoke_device("phone") is True
    assert devices.revoke_device("tab") is True
    listed = _by_name()
    assert listed["phone"]["revoked"] and not listed["phone-dash"]["revoked"]
    assert listed["tab"]["revoked"] and not listed["tab-dash"]["revoked"]
    assert devices.revoke_device("pad") is False  # no device "pad": nothing cascades
    assert not _by_name()["pad-dash"]["revoked"]


def test_revoking_again_reaches_a_dashboard_token_an_older_server_left(env):
    """An older server revoked the ring device alone; revoking it again now revokes its dashboard token."""
    _phone(env)
    data = json.loads(devices._path().read_text())
    for entry in data["devices"].values():
        if entry["name"] == "phone":
            entry["revoked_at"] = "2027-01-01T00:00:00+00:00"
    devices._path().write_text(json.dumps(data))
    devices._reset_for_tests()
    assert devices.revoke_device("phone") is True
    listed = _by_name()
    assert listed["phone"]["revoked_at"] == "2027-01-01T00:00:00+00:00" and listed["phone-dash"]["revoked"]


# --- the file stays readable by an older server ----------------------------------------------------

def _source_at(commit: str) -> str:
    try:
        shown = subprocess.run(["git", "show", f"{commit}:backend/src/ring/devices.py"], cwd=REPO,
                               capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        without_git_history("git is not available")
    if shown.returncode != 0:
        without_git_history(f"commit {commit} is not in this checkout")
    return shown.stdout


def _protected(source: str) -> dict:
    out = {}
    for node in ast.parse(source).body:
        if isinstance(node, ast.FunctionDef) and node.name in ("verify", "_entry_accepts"):
            out[node.name] = ast.get_source_segment(source, node)
        if isinstance(node, ast.Assign) and getattr(node.targets[0], "id", None) in ("_ENTRY_KEYS", "VERSION"):
            out[node.targets[0].id] = ast.get_source_segment(source, node)
    return out


def test_verify_entry_accepts_entry_keys_and_version_are_byte_identical():
    old = _protected(_source_at(BEFORE))
    assert sorted(old) == ["VERSION", "_ENTRY_KEYS", "_entry_accepts", "verify"]
    assert _protected(Path(devices.__file__).read_text(encoding="utf-8")) == old


def test_an_older_server_loads_a_file_with_dashboard_entries_and_refuses_cod1(env):
    ring_id, ring_token, _, dash_token = _phone(env)
    module = types.ModuleType("backend.src.ring._devices_before_dashboard")
    module.__package__ = "backend.src.ring"  # for its `from . import role`
    exec(compile(_source_at(BEFORE), f"{BEFORE}:devices.py", "exec"), module.__dict__)
    assert sorted(d["name"] for d in module.list_devices()) == ["phone", "phone-dash"]
    assert module.verify(ring_token, CERT) == ring_id
    assert module.verify(dash_token, CERT) is None
    assert module.verify("cor1_" + dash_token[5:], CERT) is None


# --- auth.py: the middleware -----------------------------------------------------------------------

def test_a_dashboard_token_gets_the_facade(env, anon):
    _, _, dash_id, dash_token = _phone(env)
    res = anon.get(FACADE, headers=_headers(dash_token))
    assert res.status_code == 200 and res.json()["method"] == "dashboard" and res.json()["device_id"] == dash_id
    assert anon.get(FACADE + "?day=latest", headers=_headers(dash_token)).json()["method"] == "dashboard"


@pytest.mark.parametrize("cert", [None, OTHER_CERT, "junk"])
def test_a_dashboard_token_without_its_certificate_gets_bad_token(env, anon, cert):
    _, _, _, dash_token = _phone(env)
    for method in ALL_METHODS:
        _assert_ring_error(anon.request(method, FACADE, headers=_headers(dash_token, cert)), 401, "bad_token",
                           dash_token)
    assert _by_name()["phone-dash"]["first_used_at"] is None


def test_an_invalid_cod1_bearer_gets_bad_token_and_never_falls_through(env, app):
    _, _, _, dash_token = _phone(env)
    devices.revoke_device("phone-dash")
    auth.set_password(PASSWORD)
    session = TestClient(app)
    assert session.post("/api/auth/login", json={"password": PASSWORD}).status_code == 200
    for bad in (dash_token, "cod1_garbage", "cod1_abcd1234_" + "A" * 43):
        for path in (FACADE, "/api/day/latest", "/api/ring/v1/status", "/api/app/v1/other"):
            # A session cookie beside it does not rescue the request.
            _assert_ring_error(session.get(path, headers=_headers(bad)), 401, "bad_token", bad)


@pytest.mark.parametrize("method", [m for m in ALL_METHODS if m != "GET"])
def test_a_dashboard_token_may_only_get(env, anon, method):
    _, _, _, dash_token = _phone(env)
    _assert_ring_error(anon.request(method, FACADE, headers=_headers(dash_token)), 403, "scope", dash_token)


@pytest.mark.parametrize("path", [
    FACADE + "/", "/api/app/v1", "/api/app/v1/", "/api/app/v1//today", "/api/app/v1/TODAY", "/api/app/v1/todayx",
    "/api/app/v1/today/x", "/api/app/v2/today",
    "/api/app/v1/night", "/api/app/v1/night/", "/api/app/v1/night/latest/", "/api/app/v1/night/Latest",
    "/api/app/v1/night/2026-1-01", "/api/app/v1/night/x2026-12-10", "/api/app/v1/night/latest/x",
    "/api/app/v1/metric", "/api/app/v1/metric/", "/api/app/v1/metric/sleep", "/api/app/v1/metric/Sleep.score",
    "/api/app/v1/metric/sleep.score/", "/api/app/v1/metric/sleep.score.x", "/api/app/v1/metric/sleep..score",
    "/api/app/v1/week/", "/api/app/v1/weeks", "/api/app/v1/metrics/", "/api/app/v1/metricsx",
    "/api/app/v2/night/latest", "/api/app/v1/nights/latest",
    "/api/ring/v1/status", "/api/ring/v1/batches", "/api/ring/v1/rings/ABC123", "/api/auth/status", "/api/health",
    "/api/advisor/status", "/api/automation/status", "/api/settings", "/api/day/latest", "/api/days",
    "/api/query", "/api/schema", "/api/insights/baselines", "/api/nights/latest", "/api/metrics", "/docs",
])
def test_a_dashboard_token_elsewhere_gets_scope(env, anon, path):
    _, _, _, dash_token = _phone(env)
    for method in ALL_METHODS:
        _assert_ring_error(anon.request(method, path, headers=_headers(dash_token)), 403, "scope", dash_token)


def test_only_an_allowed_get_records_the_first_use(env, anon):
    """The timestamp says that the token reached its endpoint; a refused request changes no file."""
    _, _, _, dash_token = _phone(env)
    before = devices._path().read_bytes()
    for method in ALL_METHODS:
        for path in (FACADE, FACADE + "/", "/api/ring/v1/status", "/api/health"):
            if (method, path) != ("GET", FACADE):
                _assert_ring_error(anon.request(method, path, headers=_headers(dash_token)), 403, "scope", dash_token)
    with pytest.raises(WebSocketDisconnect):
        with anon.websocket_connect(FACADE, headers=_headers(dash_token)):
            pass
    assert devices._path().read_bytes() == before
    assert anon.get(FACADE, headers=_headers(dash_token)).status_code == 200
    assert _by_name()["phone-dash"]["first_used_at"] is not None


def test_every_route_but_the_facade_refuses_a_dashboard_token(env, app, anon):
    """The route table, swept: every path the app serves under /api, with every method, but GET on the facade."""
    _, _, _, dash_token = _phone(env)
    headers = _headers(dash_token)
    paths = {re.sub(r"\{[^}]+\}", "x", re.sub(r"\{[^}:]+:path\}", "x/y", path))
             for _, path in _flatten_routes(app.routes) if path == "/api" or path.startswith("/api/")}
    assert len(paths) > 40 and {"/api/ring/v1/batches", "/api/advisor/chat", "/api/query"} <= paths
    allowed = []
    for path in sorted(paths):
        for method in ALL_METHODS:
            res = anon.request(method, path, headers=headers)
            if res.status_code != 403:
                allowed.append((method, path, res.status_code))
            else:
                _assert_ring_error(res, 403, "scope", dash_token)
    # The route table's "x" fills no Release 2 pattern for /night and /metric: those are swept just below.
    open_paths = [p for p in [FACADE] + RELEASE2 if p in paths]
    assert allowed == [("GET", p, 200) for p in sorted(open_paths)]
    assert {"/api/app/v1/week", "/api/app/v1/metrics", "/api/app/v1/night/x", "/api/app/v1/metric/x"} <= paths


@pytest.mark.parametrize("path", RELEASE2)
def test_a_dashboard_token_gets_each_release2_path_and_nothing_else_there(env, anon, path):
    _, ring_token, dash_id, dash_token = _phone(env)
    res = anon.get(path, headers=_headers(dash_token))
    assert res.status_code == 200 and res.json()["method"] == "dashboard" and res.json()["device_id"] == dash_id
    assert anon.get(path + "?days=90&end=2026-12-10&session=1", headers=_headers(dash_token)).status_code == 200
    for method in ALL_METHODS:
        if method != "GET":  # no write method, nor HEAD or OPTIONS
            _assert_ring_error(anon.request(method, path, headers=_headers(dash_token)), 403, "scope", dash_token)
        # The ring token: refused with every method.
        _assert_ring_error(anon.request(method, path, headers=_headers(ring_token)), 403, "scope", ring_token)
        # A forged or missing fingerprint: the token is not accepted at all.
        for cert in (None, OTHER_CERT, CERT[:-1] + "0", "junk"):
            _assert_ring_error(anon.request(method, path, headers=_headers(dash_token, cert)), 401, "bad_token",
                               dash_token)


def test_a_dashboard_token_on_a_websocket_elsewhere_is_closed(env, anon):
    _, _, _, dash_token = _phone(env)
    with pytest.raises(WebSocketDisconnect) as closed:
        with anon.websocket_connect("/api/anything", headers=_headers(dash_token)):
            pass
    assert closed.value.code == 1008


def test_a_dashboard_token_on_a_websocket_to_the_facade_is_closed(env, anon):
    """Only an HTTP GET passes: a websocket upgrade on the facade's exact path is refused before routing."""
    _, _, _, dash_token = _phone(env)
    with pytest.raises(WebSocketDisconnect) as closed:
        with anon.websocket_connect(FACADE, headers=_headers(dash_token)):
            pass
    assert closed.value.code == 1008


def test_a_ring_token_on_the_facade_gets_scope_and_is_unchanged_elsewhere(env, anon):
    ring_id, ring_token, _, _ = _phone(env)
    for method in ALL_METHODS:
        _assert_ring_error(anon.request(method, FACADE, headers=_headers(ring_token)), 403, "scope", ring_token)
    assert anon.get("/api/ring/v1/status", headers=_headers(ring_token)).json()["method"] == "device"
    _assert_ring_error(anon.get("/api/day/latest", headers=_headers(ring_token)), 403, "scope")
    _assert_ring_error(anon.get("/api/ring/v1/status", headers=_headers(ring_token, OTHER_CERT)), 401, "bad_token")


def test_the_session_and_the_launch_token_reach_the_facade(env, app, client):
    auth.set_password(PASSWORD)
    session = TestClient(app)
    assert session.post("/api/auth/login", json={"password": PASSWORD}).status_code == 200
    assert session.get(FACADE).json()["method"] == "session"
    assert client.get(FACADE).json()["method"] == "token"
    assert TestClient(app, headers={"Authorization": f"Bearer {TEST_TOKEN}"}).get(FACADE).status_code == 200


def test_the_dashboard_first_use_write_runs_off_the_event_loop(env, anon, monkeypatch):
    _, _, _, dash_token = _phone(env)
    assert devices.dashboard_first_use_pending(dash_token, CERT) is True
    assert devices.dashboard_first_use_pending(dash_token, OTHER_CERT) is False
    calls, writes = [], []
    real_to_thread, real_write = asyncio.to_thread, devices.write_private

    async def counting_to_thread(func, *args, **kwargs):
        calls.append(func.__name__)
        return await real_to_thread(func, *args, **kwargs)

    monkeypatch.setattr(auth.asyncio, "to_thread", counting_to_thread)
    monkeypatch.setattr(devices, "write_private",
                        lambda path, text: (writes.append(threading.get_ident()), real_write(path, text)))
    loop_thread = anon.get(FACADE, headers=_headers(dash_token)).json()["thread"]
    assert calls == ["_authenticate"] and len(writes) == 1 and writes[0] != loop_thread
    assert devices.dashboard_first_use_pending(dash_token, CERT) is False
    assert anon.get(FACADE, headers=_headers(dash_token)).status_code == 200
    assert calls == ["_authenticate"] and len(writes) == 1
