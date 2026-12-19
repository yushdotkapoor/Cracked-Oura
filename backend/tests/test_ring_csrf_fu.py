"""
WP1 follow-up: a session's cross-origin unsafe request under /api/ring/v1/ answers 403 `scope`, because
every error on a ring path carries a code (A3), and so does one to any other path under /api/ring (the
server-minors ruling on WP1 item 4). Every other path keeps its old response byte for byte, and bearer
callers and safe methods are not checked, as before.
"""
import pytest
from fastapi.testclient import TestClient

from test_ring_api import BASE, REAL, api, assert_error, session_client

# A fixture shared with test_ring_api.py, imported so pytest finds it here.
SHARED_FIXTURES = (api,)

EVIL = "https://evil.example"


RING_UNSAFE = [("POST", f"{BASE}/status"), ("DELETE", f"{BASE}/status"), ("PATCH", f"{BASE}/rings/{REAL}"),
               ("DELETE", f"{BASE}/rings/{REAL}/key"), ("POST", f"{BASE}/nothing"), ("PUT", f"{BASE}/status")]
# Under /api/ring but outside the ring API's prefix: the same coded refusal.
RING_OTHER_UNSAFE = [("POST", "/api/ring/v2/status"), ("POST", "/api/ring/v1"), ("POST", "/api/ring"),
                     ("DELETE", "/api/ring/"), ("PUT", "/api/ring/x/y")]
OTHER_UNSAFE = [("POST", "/api/auth/logout"), ("POST", "/api/ringv1/status"), ("POST", "/api/ring-x"),
                ("POST", "/api/rings"), ("DELETE", "/api/ingest/retry"), ("POST", "/api/ingest/zip")]


@pytest.mark.parametrize("method, path", RING_UNSAFE)
def test_a_cross_origin_session_request_under_the_ring_api_is_scope(api, method, path):
    api.ready()
    session = session_client(api)
    res = session.request(method, path, headers={"Origin": EVIL})
    assert res.status_code == 403
    assert res.content == b'{"detail":"This credential may not use this endpoint.","code":"scope"}'
    # From its own origin, the same request reaches the router (which has no such route).
    assert_error(session.request(method, path, headers={"Origin": "http://testserver"}), 404, "not_found")


@pytest.mark.parametrize("method, path", RING_OTHER_UNSAFE)
def test_a_cross_origin_session_request_anywhere_under_api_ring_is_scope(api, method, path):
    session = session_client(api)
    res = session.request(method, path, headers={"Origin": EVIL})
    assert res.status_code == 403
    assert res.content == b'{"detail":"This credential may not use this endpoint.","code":"scope"}'


@pytest.mark.parametrize("method, path", OTHER_UNSAFE)
def test_a_cross_origin_session_request_elsewhere_keeps_its_old_body(api, method, path):
    session = session_client(api)
    res = session.request(method, path, headers={"Origin": EVIL})
    assert res.status_code == 403
    assert res.content == b'{"detail":"Cross-origin request rejected"}'
    assert res.headers["content-length"] == str(len(res.content)) == "42"


def test_bearer_callers_and_safe_methods_are_not_checked(api):
    _, client = api.ready()
    owner = api.owner()
    assert_error(owner.post(f"{BASE}/status", headers={"Origin": EVIL}), 404, "not_found")
    assert_error(client.post(f"{BASE}/status", headers={"Origin": EVIL}), 404, "not_found")
    session = session_client(api)
    assert session.get(f"{BASE}/status", headers={"Origin": EVIL}).status_code == 200
    anon = TestClient(api.app)
    assert_error(anon.post(f"{BASE}/status", headers={"Origin": EVIL}), 401, "no_credentials")
