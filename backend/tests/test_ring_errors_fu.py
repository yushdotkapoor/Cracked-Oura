"""
WP1 follow-up: the fixed 500 of an unexpected failure is built by `ring.errors.ring_error`, the one helper
that holds the fixed texts (A3), and its body is the one the routes sent before. A3's code table has no
row for `internal`; the code lives in `errors.UNLISTED_ERRORS`, and `ERRORS` stays A3's table.
"""
import pytest

from backend.src.api import ring_routes
from backend.src.ring import errors

from test_ring_api import BASE, api

# A fixture shared with test_ring_api.py, imported so pytest finds it here.
SHARED_FIXTURES = (api,)


def test_the_fixed_500_is_built_by_ring_error_with_the_same_body(api, monkeypatch, caplog):
    _, client = api.ready()
    calls, marker = [], "SECRET-IN-" + "EXCEPTION"                # not on the raising line of the traceback
    real = ring_routes.ring_error

    def spy(status, code, retry_after=None):
        calls.append((status, code, retry_after))
        return real(status, code, retry_after)

    def boom(*args, **kwargs):
        raise RuntimeError(marker)

    monkeypatch.setattr(ring_routes, "ring_error", spy)
    monkeypatch.setattr(ring_routes.service, "status", boom)
    res = client.get(f"{BASE}/status")
    assert res.status_code == 500
    assert res.content == b'{"detail":"Internal error.","code":"internal"}'     # the body sent before
    assert res.headers["content-type"] == "application/json" and "retry-after" not in res.headers
    assert calls == [(500, "internal", None)]
    assert marker not in caplog.text and marker not in res.text and "RuntimeError" in caplog.text
    # A3's own table is unchanged; `internal` is the one code the server sends that it does not list.
    assert "internal" not in errors.ERRORS and errors.UNLISTED_ERRORS == {"internal": (500, "Internal error.")}
    with pytest.raises(ValueError):
        errors.ring_error(400, "internal")
