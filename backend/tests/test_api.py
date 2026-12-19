"""API surface tests: routing, uploads, the config file, docs/CORS defaults."""
import io
import os
import zipfile
from collections import Counter

import pytest

from backend.src.sync import UPLOADS_SUBDIR, sync_service

EXPECTED_ROUTES = {
    ("POST", "/api/ingest/zip"),
    ("GET", "/api/ingest/retry"),
    ("POST", "/api/ingest/retry"),
}

# The web dashboard's routes and the Oura export automation, removed with it: no route may be served under these.
REMOVED_PREFIXES = ("/api/advisor", "/api/insights", "/api/metrics", "/api/day", "/api/nights", "/api/tags",
                    "/api/import/report", "/api/settings", "/api/dashboard", "/api/days", "/api/query", "/api/schema",
                    "/api/auth/setup", "/api/auth/change-password", "/api/automation")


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
def lock_released():
    yield
    assert not sync_service.busy, "a test left the import lock held"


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


def test_no_route_of_the_removed_web_dashboard_is_mounted(app):
    paths = {path for _, path in _flatten_routes(app.routes)}
    assert "/api/ingest/zip" in paths and "/api/app/v1/today" in paths  # the sweep sees the app's routes
    assert sorted(p for p in paths for gone in REMOVED_PREFIXES if p == gone or p.startswith(gone + "/")) == []


def test_docs_are_disabled_by_default(client):
    for path in ("/docs", "/redoc", "/openapi.json"):
        assert client.get(path).status_code == 404, path


def test_no_cors_headers_without_allowed_origins(client):
    res = client.get("/api/ingest/retry", headers={"Origin": "https://evil.example"})
    assert "access-control-allow-origin" not in res.headers
    preflight = client.options(
        "/api/ingest/retry",
        headers={"Origin": "https://evil.example", "Access-Control-Request-Method": "GET"},
    )
    assert "access-control-allow-origin" not in preflight.headers


# --- Busy handling ---


def test_an_upload_is_409_while_an_import_runs(client):
    with sync_service.exclusive():
        upload = client.post("/api/ingest/zip", files={"file": ("export.zip", b"PK", "application/zip")})
        assert upload.status_code == 409
        assert upload.json() == {"detail": "An import is already running"}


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


# --- Configuration files ---


def test_config_files_are_private(data_dir):
    for name in ("oura_config.json", "oura_database.db"):
        mode = os.stat(os.path.join(data_dir, name)).st_mode & 0o777
        assert mode == 0o600, (name, oct(mode))


def test_a_new_install_writes_only_the_config_file(tmp_path, monkeypatch):
    from backend.src.config import ConfigManager

    monkeypatch.setenv("CRACKED_OURA_DATA_DIR", str(tmp_path))
    ConfigManager()
    assert (tmp_path / "oura_config.json").stat().st_mode & 0o777 == 0o600
    assert not (tmp_path / "oura_dashboard.json").exists()
