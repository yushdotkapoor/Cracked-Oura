"""Tests for API authentication (backend/src/api/auth.py) and the admin CLI."""
import base64
import hashlib
import io
import json
import os
import re
import stat
import sys
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from backend.src.api import auth
from backend.src import cli

PASSWORD = "correct horse battery"
PROTECTED = "/api/schema"


@pytest.fixture(autouse=True)
def clean_auth_state(app):
    """Each test starts with no password, no sessions and fresh rate limits, and leaves it that way
    so other test modules (which use the bearer token) are unaffected."""
    assert getattr(app.state, "cracked_oura_auth_installed", False), "main.py must call install_auth(app)"
    auth._reset_state_for_tests()
    yield
    auth._reset_state_for_tests()


def _setup_code(data_dir: str) -> str:
    return (Path(data_dir) / "setup_code.txt").read_text().strip()


def _mode(path: Path) -> int:
    return stat.S_IMODE(path.stat().st_mode)


def _login(c: TestClient, password: str = PASSWORD, **kwargs):
    return c.post("/api/auth/login", json={"password": password}, **kwargs)


# --- Bearer token / public routes ---------------------------------------------------------------

def test_protected_route_without_credentials_is_401(anon_client):
    res = anon_client.get(PROTECTED)
    assert res.status_code == 401
    assert res.json() == {"detail": "Not authenticated"}


def test_correct_bearer_token_is_accepted(client):
    assert client.get(PROTECTED).status_code == 200


@pytest.mark.parametrize("header", ["Bearer wrong-token", "Bearer ", "Basic dGVzdC10b2tlbg==", "test-token"])
def test_wrong_bearer_token_is_401(anon_client, header):
    assert anon_client.get(PROTECTED, headers={"Authorization": header}).status_code == 401


def test_token_is_read_at_request_time(client, monkeypatch):
    monkeypatch.setenv("CRACKED_OURA_API_TOKEN", "rotated-token")
    assert client.get(PROTECTED).status_code == 401
    assert client.get(PROTECTED, headers={"Authorization": "Bearer rotated-token"}).status_code == 200
    monkeypatch.delenv("CRACKED_OURA_API_TOKEN")
    assert client.get(PROTECTED, headers={"Authorization": "Bearer "}).status_code == 401
    assert client.get(PROTECTED).status_code == 401


def test_health_and_auth_status_are_public(anon_client, client):
    res = anon_client.get("/api/health")
    assert res.status_code == 200
    assert res.json() == {"ok": True}

    res = anon_client.get("/api/auth/status")
    assert res.status_code == 200
    assert res.json() == {"authenticated": False, "method": None, "password_set": False, "setup_required": True}

    assert client.get("/api/auth/status").json()["method"] == "token"


@pytest.mark.parametrize("path", ["/docs", "/redoc", "/openapi.json", "/docs/oauth2-redirect"])
def test_api_docs_are_not_public(anon_client, path):
    assert anon_client.get(path).status_code == 401


def test_no_web_ui_is_served_even_with_a_stale_build(tmp_path):
    # A copy of backend/ beside a stale web UI build, as a checkout that once built it has, and the old
    # CRACKED_OURA_STATIC_DIR pointing at it: neither may be served any more.
    import shutil
    import subprocess

    backend = Path(__file__).resolve().parents[1]
    repo = tmp_path / "repo"
    shutil.copytree(backend, repo / "backend", ignore=shutil.ignore_patterns("__pycache__", "venv", "tests", "dist"))
    dist = repo / "frontend" / "dist"
    (dist / "assets").mkdir(parents=True)
    (dist / "index.html").write_text("<html>stale web UI</html>")
    (dist / "assets" / "app.js").write_text("// stale")
    (tmp_path / "data").mkdir(mode=0o700)
    probe = (
        "from fastapi.testclient import TestClient\n"
        "from backend.src.api.main import app\n"
        f"assert __import__('backend').__file__.startswith({str(repo)!r})\n"
        "from starlette.routing import Mount\n"
        "assert not [r for r in app.routes if isinstance(r, Mount)]\n"
        "c = TestClient(app)\n"
        "for path in ('/', '/index.html', '/assets/app.js'):\n"
        "    r = c.get(path)\n"
        "    assert r.status_code == 404 and 'stale' not in r.text, (path, r.status_code)\n"
        "print('ok')\n"
    )
    env = {**os.environ, "CRACKED_OURA_DATA_DIR": str(tmp_path / "data"), "CRACKED_OURA_STATIC_DIR": str(dist)}
    env.pop("PYTHONPATH", None)
    res = subprocess.run([sys.executable, "-c", probe], cwd=repo, env=env, capture_output=True, text=True,
                         timeout=120)
    assert res.returncode == 0 and res.stdout.strip() == "ok", res.stderr[-2000:]


def test_cors_preflight_is_not_blocked(anon_client):
    res = anon_client.options(
        PROTECTED,
        headers={"Origin": "http://localhost:5173", "Access-Control-Request-Method": "GET"},
    )
    assert res.status_code != 401


# --- Setup --------------------------------------------------------------------------------------

def test_setup_flow(anon_client, data_dir):
    code_file = Path(data_dir) / "setup_code.txt"
    assert code_file.exists()
    if os.name == "posix":
        assert _mode(code_file) == 0o600
    code = _setup_code(data_dir)
    assert re.fullmatch(r"[A-Z2-9]{4}-[A-Z2-9]{4}-[A-Z2-9]{4}", code)

    res = anon_client.post("/api/auth/setup", json={"setup_code": "AAAA-BBBB-CCCC", "password": PASSWORD})
    assert res.status_code == 403
    res = anon_client.post("/api/auth/setup", json={"setup_code": code, "password": "short"})
    assert res.status_code == 400
    assert not auth.is_password_set()

    # Codes are case- and dash-insensitive.
    res = anon_client.post("/api/auth/setup", json={"setup_code": code.lower().replace("-", ""), "password": PASSWORD})
    assert res.status_code == 200
    assert res.json() == {"ok": True}
    assert "co_session=" in res.headers["set-cookie"]
    assert auth.is_password_set()
    assert not code_file.exists()

    # The setup cookie signs the browser in.
    assert anon_client.get(PROTECTED).status_code == 200
    status = anon_client.get("/api/auth/status").json()
    assert status == {"authenticated": True, "method": "session", "password_set": True, "setup_required": False}

    res = anon_client.post("/api/auth/setup", json={"setup_code": code, "password": "another password 123"})
    assert res.status_code == 409


def test_auth_file_stores_only_hashes(anon_client, data_dir):
    auth.set_password(PASSWORD)
    res = _login(anon_client)
    assert res.status_code == 200
    token = anon_client.cookies.get("co_session")

    auth_file = Path(data_dir) / "auth.json"
    if os.name == "posix":
        assert _mode(auth_file) == 0o600
    raw = auth_file.read_text()
    assert PASSWORD not in raw and token not in raw
    data = json.loads(raw)
    record = data["password"]
    assert (record["algorithm"], record["n"], record["r"], record["p"], record["dklen"]) == ("scrypt", 2**15, 8, 1, 32)
    assert len(base64.b64decode(record["salt"])) == 16
    assert list(data["sessions"]) == [hashlib.sha256(token.encode()).hexdigest()]


def test_is_password_set():
    assert auth.is_password_set() is False
    auth.set_password(PASSWORD)
    assert auth.is_password_set() is True
    with pytest.raises(ValueError):
        auth.set_password("too short")


# --- Login / logout / sessions ------------------------------------------------------------------

def test_login_before_password_is_set_is_409(anon_client):
    assert _login(anon_client).status_code == 409


def test_login_logout_and_cookie(anon_client):
    auth.set_password(PASSWORD)
    assert _login(anon_client, "wrong password!").status_code == 401
    assert anon_client.get(PROTECTED).status_code == 401

    res = _login(anon_client)
    assert res.status_code == 200
    assert res.json() == {"ok": True}
    token = anon_client.cookies.get("co_session")
    assert token
    assert anon_client.get(PROTECTED).status_code == 200

    res = anon_client.post("/api/auth/logout")
    assert res.status_code == 200
    assert "co_session=" in res.headers["set-cookie"]
    assert "max-age=0" in res.headers["set-cookie"].lower()
    assert anon_client.get(PROTECTED).status_code == 401

    # The old token is revoked server-side, not just dropped by the browser.
    anon_client.cookies.set("co_session", token)
    assert anon_client.get(PROTECTED).status_code == 401
    assert anon_client.post("/api/auth/logout").status_code == 401


def test_session_cookie_flags(anon_client):
    auth.set_password(PASSWORD)
    cookie = _login(anon_client).headers["set-cookie"]
    assert cookie.startswith("co_session=")
    assert "HttpOnly" in cookie
    assert "SameSite=Strict" in cookie
    assert "Path=/" in cookie
    assert "Max-Age=2592000" in cookie
    assert "Secure" not in cookie

    cookie = _login(anon_client, headers={"X-Forwarded-Proto": "https"}).headers["set-cookie"]
    assert "Secure" in cookie


def test_expired_session_is_rejected(anon_client):
    auth.set_password(PASSWORD)
    _login(anon_client)
    assert anon_client.get(PROTECTED).status_code == 200

    def expire_all(data):
        for session in data["sessions"].values():
            session["expires"] = 0

    auth._mutate(expire_all)
    assert anon_client.get(PROTECTED).status_code == 401


def test_sixth_bad_login_is_rate_limited(anon_client):
    auth.set_password(PASSWORD)
    for _ in range(5):
        assert _login(anon_client, "wrong password!").status_code == 401
    res = _login(anon_client, "wrong password!")
    assert res.status_code == 429
    assert int(res.headers["Retry-After"]) > 0
    # Even the right password is refused until the window passes.
    assert _login(anon_client).status_code == 429


def test_bad_setup_codes_are_rate_limited(anon_client):
    for _ in range(5):
        res = anon_client.post("/api/auth/setup", json={"setup_code": "AAAA-BBBB-CCCC", "password": PASSWORD})
        assert res.status_code == 403
    res = anon_client.post("/api/auth/setup", json={"setup_code": "AAAA-BBBB-CCCC", "password": PASSWORD})
    assert res.status_code == 429


def test_successful_logins_do_not_count_towards_the_limit(anon_client):
    auth.set_password(PASSWORD)
    for _ in range(7):
        assert _login(anon_client).status_code == 200


# --- CSRF ---------------------------------------------------------------------------------------

def test_cross_origin_post_with_session_cookie_is_403(anon_client, client):
    auth.set_password(PASSWORD)
    _login(anon_client)

    res = anon_client.post("/api/auth/logout", headers={"Origin": "https://evil.example"})
    assert res.status_code == 403
    res = anon_client.post("/api/auth/logout", headers={"Origin": "null"})
    assert res.status_code == 403
    assert anon_client.get(PROTECTED).status_code == 200  # still signed in

    # Same-origin requests (and requests without Origin) are fine.
    res = anon_client.post("/api/auth/logout", headers={"Origin": "http://testserver"})
    assert res.status_code == 200

    # The bearer token is never sent automatically by a browser, so it is exempt.
    res = client.post("/api/auth/logout", headers={"Origin": "https://evil.example"})
    assert res.status_code == 200


def test_cross_origin_login_is_403(anon_client):
    auth.set_password(PASSWORD)
    res = _login(anon_client, headers={"Origin": "https://evil.example"})
    assert res.status_code == 403


def test_origin_matching_behind_proxy(anon_client):
    auth.set_password(PASSWORD)
    _login(anon_client)
    res = anon_client.post(
        "/api/auth/logout",
        headers={"Origin": "https://oura.tailnet.ts.net", "X-Forwarded-Host": "oura.tailnet.ts.net"},
    )
    assert res.status_code == 200


# --- Change password ----------------------------------------------------------------------------

def test_change_password_revokes_other_sessions(app, anon_client):
    auth.set_password(PASSWORD)
    other = TestClient(app)
    assert _login(anon_client).status_code == 200
    assert _login(other).status_code == 200
    assert other.get(PROTECTED).status_code == 200

    body = {"current_password": "wrong password!", "new_password": "a brand new password"}
    assert anon_client.post("/api/auth/change-password", json=body).status_code == 403
    body = {"current_password": PASSWORD, "new_password": "short"}
    assert anon_client.post("/api/auth/change-password", json=body).status_code == 400

    body = {"current_password": PASSWORD, "new_password": "a brand new password"}
    res = anon_client.post("/api/auth/change-password", json=body)
    assert res.status_code == 200
    assert res.json() == {"ok": True}

    assert anon_client.get(PROTECTED).status_code == 200  # the caller stays signed in
    assert other.get(PROTECTED).status_code == 401
    assert _login(other).status_code == 401
    assert _login(other, "a brand new password").status_code == 200


def test_change_password_requires_auth(anon_client):
    auth.set_password(PASSWORD)
    body = {"current_password": PASSWORD, "new_password": "a brand new password"}
    assert anon_client.post("/api/auth/change-password", json=body).status_code == 401


# --- Headers ------------------------------------------------------------------------------------

def _assert_security_headers(res):
    assert res.headers["X-Content-Type-Options"] == "nosniff"
    assert res.headers["X-Frame-Options"] == "DENY"
    assert res.headers["Referrer-Policy"] == "no-referrer"
    csp = res.headers["Content-Security-Policy"]
    assert "default-src 'self'" in csp and "frame-ancestors 'none'" in csp and "script-src 'self';" in csp


def test_security_headers_on_responses(anon_client, client):
    for res in (anon_client.get("/api/health"), anon_client.get(PROTECTED), client.get(PROTECTED), anon_client.get("/")):
        _assert_security_headers(res)


def test_api_responses_are_not_cacheable(anon_client, client):
    for res in (anon_client.get("/api/health"), anon_client.get(PROTECTED), client.get(PROTECTED),
                anon_client.get("/api/auth/status")):
        assert res.headers["Cache-Control"] == "no-store"


# --- CLI ----------------------------------------------------------------------------------------

def test_cli_set_password_status_and_revoke(anon_client, monkeypatch, capsys, data_dir):
    monkeypatch.setattr(sys, "stdin", io.StringIO(PASSWORD + "\n"))
    assert cli.main(["set-password", "--stdin"]) == 0
    assert auth.is_password_set()
    assert not (Path(data_dir) / "setup_code.txt").exists()

    assert _login(anon_client).status_code == 200
    capsys.readouterr()
    assert cli.main(["status"]) == 0
    out = capsys.readouterr().out
    assert "Password:         set" in out and "Active sessions:  1" in out

    assert cli.main(["revoke-sessions"]) == 0
    assert "Signed out 1 session." in capsys.readouterr().out
    assert anon_client.get(PROTECTED).status_code == 401


def test_cli_set_password_prompts_twice(monkeypatch, capsys):
    answers = iter(["first password!!", "second password!"])
    monkeypatch.setattr("getpass.getpass", lambda prompt="": next(answers))
    assert cli.main(["set-password"]) == 1
    assert "do not match" in capsys.readouterr().err
    assert not auth.is_password_set()

    answers = iter([PASSWORD, PASSWORD])
    assert cli.main(["set-password"]) == 0
    assert auth.is_password_set()


def test_cli_rejects_weak_password(monkeypatch, capsys):
    monkeypatch.setattr(sys, "stdin", io.StringIO("short\n"))
    assert cli.main(["set-password", "--stdin"]) == 1
    assert "at least 10 characters" in capsys.readouterr().err
    assert not auth.is_password_set()
