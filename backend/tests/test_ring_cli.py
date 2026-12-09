"""
`GET` and `POST /api/ingest/retry` (ring design amendment 15 D-1 point 6; amendment 18 W D-1 point 6), through the
real app and its AuthMiddleware. `cli import-retry` calls them.

For the retry copies the import itself is a stub (OuraParser.parse_zip) and the files live in a scratch data
directory (sync.py reads CRACKED_OURA_DATA_DIR on every call). Exports are invented.
"""
import hashlib
import json
import types

import pytest
from fastapi.testclient import TestClient

from backend.src.api import auth
from backend.src.api import routes as api_routes
from backend.src.ring import devices

from test_ring_store import DAY, HOUR

PASSWORD = "made-up dashboard passphrase 5521"
EVIL_ORIGIN = "https://evil.example"
CERT = "0123456789abcdef0123456789abcdef01234567"
RETRY = "/api/ingest/retry"


class Clock:
    def __init__(self, now: int) -> None:
        self.now = now

    def __call__(self) -> int:
        return self.now


# --- retry copies: a scratch data directory, a clock and a stub import ---------------------------------

EXPORT_A, EXPORT_B, EXPORT_C = b"export A" * 700, b"export B" * 700, b"export C" * 700
SHA_A, SHA_B, SHA_C = (hashlib.sha256(x).hexdigest() for x in (EXPORT_A, EXPORT_B, EXPORT_C))


@pytest.fixture
def kept(app, tmp_path, monkeypatch):
    """
    WP4's retry files in a scratch directory, on a settable clock, with a stub import (`fail` makes the next
    import raise). The auth state follows the data directory too, so it is reset before and after.
    """
    from backend.src import sync
    from backend.src.ingestion import OuraParser

    data = tmp_path / "retry-data"
    data.mkdir(mode=0o700)
    monkeypatch.setenv("CRACKED_OURA_DATA_DIR", str(data))
    clock = Clock(1_800_000_000_000)
    monkeypatch.setattr(sync, "_now_ms", clock)
    state = types.SimpleNamespace(error=None, imported=[])

    def parse_zip(parser, zip_path, work_dir=None):
        state.imported.append(zip_path)
        if state.error is not None:
            raise state.error

    monkeypatch.setattr(OuraParser, "parse_zip", parse_zip)

    def keep(content: bytes) -> str:
        """An import of `content` that fails, so its copy is kept; returns its hash."""
        sha = hashlib.sha256(content).hexdigest()
        path = tmp_path / f"{sha[:12]}.zip"
        path.write_bytes(content)
        state.error = RuntimeError("the import failed")
        with pytest.raises(RuntimeError):
            sync.ingest_export(str(path))
        state.error, state.imported[:] = None, []
        return sha

    def files() -> dict:
        """name -> (bytes, mtime_ns) of every file in import_retry/."""
        directory = data / "import_retry"
        if not directory.exists():
            return {}
        return {p.name: (p.read_bytes(), p.stat().st_mtime_ns) for p in sorted(directory.iterdir())}

    auth._reset_state_for_tests()
    yield types.SimpleNamespace(data=data, dir=data / "import_retry", clock=clock, state=state, keep=keep,
                                files=files, sync=sync)
    auth._reset_state_for_tests()
    sync.sync_service._release()


def owner_session(app) -> TestClient:
    auth.set_password(PASSWORD)
    c = TestClient(app)
    assert c.post("/api/auth/login", json={"password": PASSWORD}).status_code == 200
    return c


def device_client(app, ring_env) -> TestClient:
    _, token = devices.create_device("phone", CERT)
    return TestClient(app, headers={"Authorization": f"Bearer {token}", "X-Client-Fingerprint": CERT})


# --- GET and POST /api/ingest/retry (a15 D-1 point 6) ----------------------------------------------------

def test_get_lists_the_kept_copies_with_their_verdicts(app, client, kept):
    assert client.get(RETRY).json() == {"copies": [], "last_completed_ms": None}
    t = kept.clock.now
    kept.keep(EXPORT_A)
    kept.clock.now += HOUR
    kept.keep(EXPORT_B)
    body = client.get(RETRY).json()
    assert body == {"copies": [
        {"sha256": SHA_A, "size": len(EXPORT_A), "made_at_ms": t, "verdict": "superseded"},
        {"sha256": SHA_B, "size": len(EXPORT_B), "made_at_ms": t + HOUR, "verdict": None},
    ], "last_completed_ms": None}
    assert body == {"copies": kept.sync.import_retry_copies(kept.clock()),
                    "last_completed_ms": kept.sync.import_retry_last_completed_ms()}
    # The owner's session gets the same answer.
    assert owner_session(app).get(RETRY).json() == body


def test_get_shows_when_the_last_import_completed(app, client, kept):
    kept.keep(EXPORT_A)
    assert client.post(RETRY, json={"sha256": SHA_A}).status_code == 200
    completed = kept.clock.now
    kept.clock.now += HOUR
    kept.keep(EXPORT_B)
    assert client.get(RETRY).json() == {
        "copies": [{"sha256": SHA_B, "size": len(EXPORT_B), "made_at_ms": completed + HOUR, "verdict": None}],
        "last_completed_ms": completed}


def test_post_imports_the_copy_and_a_completed_import_empties_the_directory(app, client, kept):
    kept.keep(EXPORT_A)
    kept.clock.now += HOUR
    res = client.post(RETRY, json={"sha256": SHA_A})
    assert res.status_code == 200 and res.json() == {"sha256": SHA_A, "result": "imported"}
    assert kept.state.imported == [str(kept.dir / f"{SHA_A}.zip")]        # the kept copy itself, by the service
    assert kept.files() == {}
    assert kept.sync.import_retry_last_completed_ms() == kept.clock.now


def test_post_with_the_owners_session_and_the_origin_check(app, kept):
    kept.keep(EXPORT_A)
    session = owner_session(app)
    res = session.post(RETRY, json={"sha256": SHA_A}, headers={"Origin": EVIL_ORIGIN})
    assert res.status_code == 403 and res.json() == {"detail": "Cross-origin request rejected"}
    assert kept.state.imported == [] and f"{SHA_A}.zip" in kept.files()
    res = session.post(RETRY, json={"sha256": SHA_A})
    assert res.status_code == 200 and res.json()["result"] == "imported"


def test_a_device_token_gets_scope_on_both_routes(app, ring_env, kept):
    kept.keep(EXPORT_A)
    before = kept.files()
    phone = device_client(app, ring_env)
    for res in (phone.get(RETRY), phone.post(RETRY, json={"sha256": SHA_A})):
        assert res.status_code == 403 and res.json()["code"] == "scope"
    assert kept.state.imported == [] and kept.files() == before


def test_no_credentials_get_401(app, anon_client, kept):
    kept.keep(EXPORT_A)
    assert anon_client.get(RETRY).status_code == 401
    assert anon_client.post(RETRY, json={"sha256": SHA_A}).status_code == 401
    assert kept.state.imported == []


def _refused(client, kept, sha, status, reason):
    before = kept.files()
    res = client.post(RETRY, json={"sha256": sha})
    assert res.status_code == status
    assert res.json() == {"detail": kept.sync.import_retry_message(reason), "reason": reason}
    assert kept.state.imported == [] and kept.files() == before                # a refusal changes no file


def test_post_refuses_each_verdict_and_changes_no_file(app, client, kept):
    _refused(client, kept, SHA_C, 404, "unknown")
    kept.keep(EXPORT_A)
    kept.clock.now += HOUR
    kept.keep(EXPORT_B)
    _refused(client, kept, SHA_A, 409, "superseded")
    (kept.data / "import_state.json").write_text(json.dumps({"last_completed_ms": kept.clock.now + 1}))
    kept.clock.now += 2
    _refused(client, kept, SHA_B, 409, "older_than_last_import")
    (kept.data / "import_state.json").unlink()
    kept.clock.now += 31 * DAY
    _refused(client, kept, SHA_B, 409, "expired")


def test_post_answers_409_while_a_sync_runs(app, client, kept):
    from backend.src.sync import BUSY_DETAIL, sync_service

    kept.keep(EXPORT_A)
    before = kept.files()
    sync_service._acquire()
    try:
        res = client.post(RETRY, json={"sha256": SHA_A})
    finally:
        sync_service._release()
    assert res.status_code == 409 and res.json() == {"detail": BUSY_DETAIL}
    assert kept.state.imported == [] and kept.files() == before


def test_a_failed_retry_keeps_the_copy(app, client, kept):
    kept.keep(EXPORT_A)
    before = kept.files()
    kept.state.error = RuntimeError("database is locked")
    res = client.post(RETRY, json={"sha256": SHA_A})
    assert res.status_code == 500 and res.json() == {"detail": "Ingestion failed: database is locked"}
    assert kept.state.imported == [str(kept.dir / f"{SHA_A}.zip")]
    assert kept.files() == before                                       # unchanged: not deleted, not refreshed
    assert kept.sync.import_retry_verdict(SHA_A, kept.clock()) is None   # and it may be retried again
    kept.state.error = None
    assert client.post(RETRY, json={"sha256": SHA_A}).status_code == 200
    assert kept.files() == {}


def test_a_copy_that_is_not_an_export_answers_400(app, client, kept):
    from backend.src.ingestion.manager import InvalidExportError

    kept.keep(EXPORT_A)
    kept.state.error = InvalidExportError("This ZIP does not look like an Oura export.")
    res = client.post(RETRY, json={"sha256": SHA_A})
    assert res.status_code == 400 and res.json() == {"detail": "This ZIP does not look like an Oura export."}
    # Whether the copy then stays is WP4's rule (amendment 17 D-1 rule 1), not this route's.


def test_the_verdict_is_taken_again_inside_the_busy_lock(app, client, kept, monkeypatch):
    """An import that completes between the first check and the retry makes the copy older than it: refused."""
    kept.keep(EXPORT_A)
    before = kept.files()
    answers = iter([None, "older_than_last_import"])
    monkeypatch.setattr(kept.sync, "import_retry_verdict", lambda sha, now: next(answers))
    res = client.post(RETRY, json={"sha256": SHA_A})
    assert res.status_code == 409 and res.json()["reason"] == "older_than_last_import"
    assert kept.state.imported == [] and kept.files() == before


@pytest.mark.parametrize("body", [
    b"", b"not json", b"[]", b'"%s"' % SHA_A.encode(), json.dumps({"sha": SHA_A}).encode(),
    json.dumps({"sha256": SHA_A, "extra": 1}).encode(), json.dumps({"sha256": SHA_A.upper()}).encode(),
    json.dumps({"sha256": SHA_A[:63]}).encode(), json.dumps({"sha256": 5}).encode(),
    json.dumps({"sha256": None}).encode(), b"[" * 3000 + b"]" * 3000, b"\xff\xfe\x00",
])
def test_post_refuses_a_malformed_body_without_echoing_it(app, client, kept, body):
    kept.keep(EXPORT_A)
    res = client.post(RETRY, content=body, headers={"Content-Type": "application/json"})
    assert res.status_code in (400, 413)
    assert res.status_code == 400 or len(body) > 4096
    assert "extra" not in res.text and SHA_A.upper() not in res.text and "not json" not in res.text
    assert kept.state.imported == []


def test_post_refuses_a_large_body(app, client, kept):
    res = client.post(RETRY, content=json.dumps({"sha256": "a" * 5000}).encode(),
                      headers={"Content-Type": "application/json"})
    assert res.status_code == 413
    assert kept.state.imported == []


def test_the_retry_routes_declare_no_body_model():
    """No body model, so FastAPI cannot answer 422 with the request in it."""
    found = {(m, r.path): r for r in api_routes.router.routes if getattr(r, "path", None) == RETRY for m in r.methods}
    assert set(found) == {("GET", RETRY), ("POST", RETRY)}
    for route in found.values():
        assert route.body_field is None
