"""
Gaps in the tests of device tokens in the auth middleware (design B1; backend/src/api/auth.py and
backend/src/ring/devices.py): the scope rules hold for an OPTIONS request too, and an entry whose "scope"
is not "ring" accepts no token.

A throwaway route that answers every method, OPTIONS included, is mounted under /api/ring/v1/ and under
a path outside it for this module, so a request the middleware lets through gets 200 and a refusal can
only come from the middleware.
"""
import hashlib
import json

import pytest
from fastapi import Request
from fastapi.routing import APIRoute
from fastapi.testclient import TestClient

from backend.src.api import auth
from backend.src.ring import devices
from backend.src.ring.errors import ERRORS

from conftest import TEST_TOKEN

PASSWORD = "correct horse battery"
ALL_METHODS = ["GET", "POST", "PUT", "DELETE", "PATCH", "OPTIONS"]
OUTSIDE = "/api/gaps-probe/thing"  # not under /api/ring/v1/


@pytest.fixture(scope="module")
def probe(app):
    async def answer(request: Request, rest: str):
        info = auth._request_auth(request)
        return {"method": info.method, "device_id": info.device_id}

    routes = [APIRoute("/api/ring/v1/{rest:path}", answer, methods=ALL_METHODS),
              APIRoute("/api/gaps-probe/{rest:path}", answer, methods=ALL_METHODS)]
    for route in routes:
        app.router.routes.insert(0, route)
    yield
    for route in routes:
        app.router.routes.remove(route)


@pytest.fixture
def env(ring_env, probe):
    auth._reset_state_for_tests()
    ring_env.set_role("scratch")
    yield ring_env
    auth._reset_state_for_tests()


@pytest.fixture
def anon(app):
    return TestClient(app)


def _bearer(token: str) -> dict:
    return {"Authorization": f"Bearer {token}"}


def _assert_ring_error(res, status: int, code: str, *secrets: str):
    assert res.status_code == status, res.text
    assert res.json() == {"detail": ERRORS[code][1], "code": code}
    for secret in secrets:
        assert secret not in res.text


# --- item 11: OPTIONS is no way around the scope rules ----------------------------------------------

def test_the_probe_answers_options_when_nothing_refuses_it(env, anon, client):
    """The control: an OPTIONS request the middleware lets through reaches the probe and gets 200."""
    device_id, token = devices.create_device("phone")
    assert anon.options("/api/ring/v1/status", headers=_bearer(token)).json() == {
        "method": "device", "device_id": device_id}
    assert client.options(OUTSIDE).json() == {"method": "token", "device_id": None}
    assert anon.options("/api/ring/v1/status").status_code == 200  # a preflight carries no credentials


@pytest.mark.parametrize("path", [OUTSIDE, "/api/ingest/retry", "/api/auth/status", "/api/ring/v2/status", "/docs"])
def test_a_device_token_outside_the_ring_api_gets_scope_for_options_too(env, anon, path):
    """B1: method "device" on a path not under /api/ring/v1/ is 403 scope, whatever the HTTP method."""
    _, token = devices.create_device("phone")
    for method in ALL_METHODS:
        _assert_ring_error(anon.request(method, path, headers=_bearer(token)), 403, "scope", token)


@pytest.mark.parametrize("path", ["/api/ring/v1/status", "/api/ring/v1/batches", OUTSIDE])
def test_a_device_token_that_does_not_verify_gets_bad_token_for_options_too(env, anon, path):
    """B1: a `cor1_` Bearer that does not verify is 401 bad_token on every path and for every method."""
    _, token = devices.create_device("phone")
    devices.revoke_device("phone")
    for bad in (token, "cor1_garbage"):
        _assert_ring_error(anon.options(path, headers=_bearer(bad)), 401, "bad_token", bad)


def test_options_is_not_one_of_the_device_only_endpoints(env, app, client):
    """Endpoints 1, 3, 4, 5 are (method, path) pairs: OPTIONS on their paths is not refused for scope."""
    auth.set_password(PASSWORD)
    session = TestClient(app)
    assert session.post("/api/auth/login", json={"password": PASSWORD}).status_code == 200
    for path in ("/api/ring/v1/batches", "/api/ring/v1/rings/ABC123/key"):
        assert client.options(path).json()["method"] == "token"
        assert session.options(path).json()["method"] == "session"


# --- item 12: the entry's "scope" field --------------------------------------------------------------

DEVICE_ID = "abcd1234"
TOKEN = f"cor1_{DEVICE_ID}_" + "A" * 21 + "-_" + "b" * 20


def _plant(env, scope: str) -> None:
    entry = {
        "name": "phone", "scope": scope, "token_sha256": hashlib.sha256(TOKEN.encode()).hexdigest(),
        "cert_sha1": None, "created_at": "2027-01-01T00:00:00+00:00", "first_used_at": None, "revoked_at": None,
    }
    path = devices._path()
    path.write_text(json.dumps({"version": 1, "devices": {DEVICE_ID: entry}}), encoding="utf-8")
    devices._reset_for_tests()


def test_the_planted_entry_verifies_with_the_ring_scope(env, anon):
    """The control for the test below: the same entry with "scope": "ring" accepts the token."""
    assert devices._parse_token(TOKEN) == DEVICE_ID
    _plant(env, "ring")
    assert devices.verify(TOKEN, None) == DEVICE_ID
    assert anon.get("/api/ring/v1/status", headers=_bearer(TOKEN)).json() == {
        "method": "device", "device_id": DEVICE_ID}


@pytest.mark.parametrize("scope", ["admin", "RING", "ring ", "", "rings"])
def test_an_entry_with_another_scope_accepts_no_token(env, anon, scope):
    """B1 stores "scope": "ring"; an entry with any other scope is not a ring device token."""
    _plant(env, scope)
    assert devices.list_devices()[0]["scope"] == scope  # a well-formed file: only the scope differs
    assert devices.verify(TOKEN, None) is None
    _assert_ring_error(anon.get("/api/ring/v1/status", headers=_bearer(TOKEN)), 401, "bad_token", TOKEN)
    _assert_ring_error(anon.post("/api/ring/v1/batches", headers=_bearer(TOKEN)), 401, "bad_token", TOKEN)
    assert devices.list_devices()[0]["first_used_at"] is None  # a refused token is never recorded as used
    # ... and the launch token still works beside it.
    assert anon.get("/api/ring/v1/status", headers=_bearer(TEST_TOKEN)).json()["method"] == "token"
