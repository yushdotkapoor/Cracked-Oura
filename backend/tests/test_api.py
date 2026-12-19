"""API surface tests: routing, status payload, config updates, uploads, dashboard, docs/CORS defaults."""
import io
import json
import os
import zipfile
from collections import Counter

import pytest

from backend.src.config import DEFAULT_DASHBOARD_TEMPLATE, config_manager
from backend.src.sync import UPLOADS_SUBDIR, sync_service

STATUS_KEYS = {
    "state", "message", "busy", "pending_action", "last_run", "next_run", "last_error",
    "email", "schedule_time", "is_active", "headless",
    "otp_requested_at", "login_retry_action", "login_retry_at",
}

EXPECTED_ROUTES = {
    ("GET", "/api/automation/status"),
    ("POST", "/api/automation/config"),
    ("POST", "/api/automation/login"),
    ("POST", "/api/automation/submit-otp"),
    ("POST", "/api/automation/sync"),
    ("POST", "/api/automation/download-latest"),
    ("POST", "/api/automation/send-new-code"),
    ("POST", "/api/automation/clear-session"),
    ("GET", "/api/settings"),
    ("POST", "/api/settings"),
    ("POST", "/api/ingest/zip"),
    ("GET", "/api/days/{date_str}"),
    ("GET", "/api/query"),
    ("GET", "/api/schema"),
    ("GET", "/api/dashboard"),
    ("POST", "/api/dashboard"),
}

# The web dashboard's routes, removed with it: no route may be served under these.
REMOVED_PREFIXES = ("/api/advisor", "/api/insights", "/api/metrics", "/api/day", "/api/nights", "/api/tags",
                    "/api/import/report")

REMOVED_PATHS = {
    "/api/automation/start-login",
    "/api/automation/request-export",
    "/api/automation/check-status",
    "/api/automation/download",
    "/api/automation/run-now",
    "/api/automation/test-login",
}


def _flatten_routes(routes, prefix=""):
    """(METHOD, path) for every route, descending into included routers."""
    for route in routes:
        included = getattr(route, "original_router", None)
        if included is not None:
            # This FastAPI version keeps one `_IncludedRouter` entry per include_router() call.
            include_prefix = getattr(getattr(route, "include_context", None), "prefix", "") or ""
            yield from _flatten_routes(included.routes, prefix + include_prefix)
            continue
        methods = getattr(route, "methods", None)
        path = getattr(route, "path", None)
        if methods and path is not None:
            for method in methods:
                if method != "HEAD":
                    yield method, prefix + path


@pytest.fixture(autouse=True)
def reset_state():
    config_manager.set_state(
        "idle", "", pending_action=None, last_error=None, last_run=None, last_scheduled_date=None
    )
    config_manager.update_config(email="", schedule_time="11:00", is_active=True, headless=True)
    yield
    assert not sync_service.busy, "a test left the sync lock held"


def _uploads_dir(data_dir):
    return os.path.join(data_dir, UPLOADS_SUBDIR)


def _uploads_left(data_dir):
    path = _uploads_dir(data_dir)
    return os.listdir(path) if os.path.isdir(path) else []


# --- Routing ---


def test_every_route_is_registered_exactly_once(app):
    pairs = list(_flatten_routes(app.routes))
    duplicates = sorted(pair for pair, count in Counter(pairs).items() if count > 1)
    assert duplicates == []
    assert EXPECTED_ROUTES <= set(pairs)
    assert not {path for _, path in pairs} & REMOVED_PATHS


def test_no_route_of_the_removed_web_dashboard_is_mounted(app):
    paths = {path for _, path in _flatten_routes(app.routes)}
    assert "/api/ingest/zip" in paths and "/api/app/v1/today" in paths  # the sweep sees the app's routes
    assert sorted(p for p in paths for gone in REMOVED_PREFIXES if p == gone or p.startswith(gone + "/")) == []


def test_docs_are_disabled_by_default(client):
    for path in ("/docs", "/redoc", "/openapi.json"):
        assert client.get(path).status_code == 404, path


def test_no_cors_headers_without_allowed_origins(client):
    res = client.get("/api/automation/status", headers={"Origin": "https://evil.example"})
    assert "access-control-allow-origin" not in res.headers
    preflight = client.options(
        "/api/automation/status",
        headers={"Origin": "https://evil.example", "Access-Control-Request-Method": "GET"},
    )
    assert "access-control-allow-origin" not in preflight.headers


# --- Status / config ---


def test_status_payload_has_exactly_the_contract_fields(client):
    res = client.get("/api/automation/status")
    assert res.status_code == 200
    body = res.json()
    assert set(body) == STATUS_KEYS
    assert body["state"] == "idle"
    assert body["busy"] is False
    assert body["pending_action"] is None
    # No dashboard blob or other config (LLM host etc.) leaks into the payload.
    assert "dashboard" not in body and "llm_host" not in body


def test_config_update_is_partial(client):
    res = client.post(
        "/api/automation/config",
        json={"email": "jane@example.com", "schedule_time": "07:30", "is_active": True, "headless": True},
    )
    assert res.status_code == 200

    body = client.post("/api/automation/config", json={"schedule_time": "06:15"}).json()
    assert set(body) == STATUS_KEYS
    assert body["schedule_time"] == "06:15"
    assert body["email"] == "jane@example.com"
    assert body["headless"] is True and body["is_active"] is True

    body = client.post("/api/automation/config", json={"headless": False}).json()
    assert body["headless"] is False
    assert body["schedule_time"] == "06:15" and body["email"] == "jane@example.com"

    assert body["next_run"] is not None  # active + email set

    # Other settings (used by the advisor) are untouched.
    assert config_manager.get_config()["llm_host"]


@pytest.mark.parametrize(
    "payload",
    [{"schedule_time": "25:00"}, {"schedule_time": "7pm"}, {"email": "not-an-email"}, {"unknown": 1}],
)
def test_config_update_rejects_invalid_values(client, payload):
    assert client.post("/api/automation/config", json=payload).status_code == 422


def test_settings_alias_round_trip(client):
    assert client.post("/api/settings", json={"daily_sync_time": "08:45", "email": "a@b.co"}).status_code == 200
    assert client.get("/api/settings").json() == {"daily_sync_time": "08:45", "email": "a@b.co"}
    assert client.get("/api/automation/status").json()["schedule_time"] == "08:45"


def test_config_files_are_private(data_dir):
    for name in ("oura_config.json", "oura_dashboard.json", "oura_database.db"):
        mode = os.stat(os.path.join(data_dir, name)).st_mode & 0o777
        assert mode == 0o600, (name, oct(mode))


# --- Busy handling ---


def test_endpoints_return_409_while_a_sync_runs(client):
    with sync_service.exclusive():
        for path in (
            "/api/automation/sync",
            "/api/automation/download-latest",
            "/api/automation/login",
            "/api/automation/clear-session",
        ):
            res = client.post(path, json={})
            assert res.status_code == 409, path
            assert res.json() == {"detail": "A sync is already running"}

        assert client.get("/api/automation/status").json()["busy"] is True

        upload = client.post("/api/ingest/zip", files={"file": ("export.zip", b"PK", "application/zip")})
        assert upload.status_code == 409

    assert client.get("/api/automation/status").json()["busy"] is False


def test_submit_otp_without_a_pending_login_is_409(client):
    res = client.post("/api/automation/submit-otp", json={"otp": "123456"})
    assert res.status_code == 409


# --- Uploads ---


def test_upload_of_a_non_zip_is_400(client, data_dir):
    res = client.post("/api/ingest/zip", files={"file": ("export.zip", b"definitely not a zip", "application/zip")})
    assert res.status_code == 400
    assert "ZIP" in res.json()["detail"]
    assert _uploads_left(data_dir) == []


def test_upload_of_a_zip_without_oura_csvs_is_400(client, data_dir):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as archive:
        archive.writestr("notes/readme.txt", "hello")
        archive.writestr("other.csv", "a;b\n1;2\n")
    res = client.post("/api/ingest/zip", files={"file": ("export.zip", buf.getvalue(), "application/zip")})
    assert res.status_code == 400
    assert "Oura" in res.json()["detail"]
    assert _uploads_left(data_dir) == []


@pytest.mark.parametrize("size", [50_000, 400_000])
def test_upload_over_the_limit_is_413(client, monkeypatch, data_dir, size):
    # 0.01 MB ~ 10 KB. 50 KB is caught while streaming, 400 KB by the Content-Length check.
    monkeypatch.setenv("CRACKED_OURA_MAX_UPLOAD_MB", "0.01")
    called = []
    monkeypatch.setattr(sync_service, "ingest", lambda *args: called.append(args))
    res = client.post("/api/ingest/zip", files={"file": ("export.zip", b"0" * size, "application/zip")})
    assert res.status_code == 413
    assert called == []
    assert _uploads_left(data_dir) == []


def test_upload_is_streamed_to_a_temp_file_that_is_removed(client, monkeypatch, data_dir):
    payload = os.urandom(3 * 1024 * 1024 + 123)  # spans several write-buffer flushes
    seen = {}

    def fake_ingest(path, work_dir=None):
        with open(path, "rb") as f:
            seen["bytes"] = f.read()
        seen["path"] = path
        seen["mode"] = os.stat(path).st_mode & 0o777

    monkeypatch.setattr(sync_service, "ingest", fake_ingest)
    res = client.post(
        "/api/ingest/zip",
        data={"comment": "ignored field"},
        files={"file": ("export.zip", payload, "application/zip")},
    )
    assert res.status_code == 200, res.text
    assert res.json() == {"message": "Ingestion successful"}
    assert seen["bytes"] == payload
    assert seen["mode"] == 0o600
    assert os.path.dirname(seen["path"]) == _uploads_dir(data_dir)
    assert not os.path.exists(seen["path"])


def test_upload_without_a_file_field_is_400(client):
    res = client.post("/api/ingest/zip", data={"something": "else"}, files={"other": ("x.zip", b"PK", "application/zip")})
    assert res.status_code == 400


# --- Dashboard ---


def test_dashboard_falls_back_to_the_default_template(client):
    with open(DEFAULT_DASHBOARD_TEMPLATE, encoding="utf-8") as f:
        template = json.load(f)["dashboard"]

    # Existing installs were seeded with an empty list.
    config_manager.save_dashboard({"dashboards": [], "activeDashboardId": None})
    body = client.get("/api/dashboard").json()
    assert body == template
    assert body["activeDashboardId"] in {d["id"] for d in body["dashboards"]}
    for dashboard in body["dashboards"]:
        assert {"id", "name", "widgets", "layout"} <= set(dashboard)

    saved = {"dashboards": [{"id": "mine", "name": "Mine", "widgets": [], "layout": []}], "activeDashboardId": "mine"}
    assert client.post("/api/dashboard", json=saved).status_code == 200
    assert client.get("/api/dashboard").json() == saved

    config_manager.save_dashboard(template)


def test_new_install_is_seeded_with_the_default_dashboard(tmp_path, monkeypatch):
    from backend.src.config import ConfigManager, load_default_dashboard

    monkeypatch.setenv("CRACKED_OURA_DATA_DIR", str(tmp_path))
    manager = ConfigManager()
    with open(tmp_path / "oura_dashboard.json", encoding="utf-8") as f:
        assert json.load(f) == {"dashboard": load_default_dashboard()}
    assert manager.get_dashboard()["dashboards"]
    for name in ("oura_config.json", "oura_dashboard.json"):
        assert (tmp_path / name).stat().st_mode & 0o777 == 0o600
