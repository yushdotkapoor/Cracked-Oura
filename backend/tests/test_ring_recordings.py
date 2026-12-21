"""
The gesture recordings (GEST-1): POST /api/ring/v1/gesture-recordings, their storage (ring/recordings.py) and
`cli ring export-gestures` and `delete-gestures`. Every sample here is made up.
"""

import json
import logging
import sqlite3
import stat
from pathlib import Path

import pytest

from backend.src import database
from backend.src.api import ring_routes
from backend.src.ring import devices, recordings

import test_backup_data
from test_backup_data import keys, scratch
from test_ring_api import BASE, CERT, OTHER_CERT, api, assert_error, session_client
from test_ring_cli import run

FIXTURES = (api, keys, scratch)  # pytest finds the fixtures by their names in this module
URL = f"{BASE}/gesture-recordings"
MARK = 23117  # a count no other text here holds
NONE = "No gesture recordings are stored. On the phone: Ring, Motion, Record gestures, then Send.\n"


def step(label="wave", **changes) -> dict:
    return {
        "label": label,
        "rate_hz": 49.2,
        "samples": [[n, -n, MARK] for n in range(500)],
        "gaps": [7, 300],
        "cues": [] if recordings.LABELS.get(label) == 0 else [n * 40 for n in range(10)],
        **changes,
    }


def body(*steps, **changes) -> dict:
    return {"v": 1, "steps": list(steps) or [step()], **changes}


def _dir() -> Path:
    return Path(database.BASE_DIR) / "gesture_recordings"


def _files() -> list:
    return sorted(p.name for p in _dir().iterdir() if p.suffix != ".lock") if _dir().exists() else []


def _send(client, payload=None):
    content = payload if isinstance(payload, bytes) else json.dumps(payload or body()).encode()
    return client.post(URL, content=content)


def _mode(path: Path) -> int:
    return stat.S_IMODE(path.stat().st_mode)


# --- The request ------------------------------------------------------------------------------------


def test_a_good_body_is_kept_beside_the_earlier_ones(api):
    device_id, client = api.device()
    first, second = body(step("wave")), body(step("clap"), step("resting"))
    for payload in (first, second, first):  # the third: a send whose answer was lost, repeated
        res = _send(client, payload)
        assert res.status_code == 204 and res.content == b""
    assert len(_files()) == 2 and all(name.startswith(f"{device_id}-") for name in _files())
    assert sorted((r.steps for r in recordings.stored()), key=len) == [first["steps"], second["steps"]]
    assert _mode(_dir()) == 0o700 and all(_mode(_dir() / name) == 0o600 for name in _files())


def test_only_a_ring_token_with_its_certificate_may_send(api):
    _, client = api.device()
    for owner in (api.owner(), session_client(api)):
        assert_error(_send(owner), 403, "scope")
    dash = devices.create_dashboard("phone")[1]
    res = api.anon().post(
        URL, content=json.dumps(body()), headers={"Authorization": f"Bearer {dash}", "X-Client-Fingerprint": CERT}
    )
    assert_error(res, 403, "scope")
    res = client.post(URL, content=json.dumps(body()), headers={"X-Client-Fingerprint": OTHER_CERT})
    assert_error(res, 401, "bad_token")
    assert_error(_send(api.anon()), 401, "no_credentials")
    api.role("scratch")
    assert_error(_send(api.device("bare", None)[1]), 401, "bad_token")
    api.role(None)
    assert_error(_send(client), 503, "role_not_set")
    assert_error(_send(api.owner()), 403, "scope")  # by the middleware: the route's own checks would answer 503
    assert not _dir().exists()


def test_nothing_reads_the_recordings_back(api):
    _, client = api.device()
    assert _send(client).status_code == 204
    for method in ("GET", "PUT", "DELETE"):
        assert_error(client.request(method, URL), 404, "not_found")
    for who in (client, api.owner()):
        assert str(MARK) not in who.get(f"{BASE}/status").text
    conn = sqlite3.connect(database.DB_PATH)
    try:
        assert not any(str(MARK) in line or "gesture" in line for line in conn.iterdump())
    finally:
        conn.close()


def test_an_oversized_body_is_refused(api):
    _, client = api.device()
    assert_error(_send(client, b" " * (recordings.MAX_BYTES + 1)), 413, "too_large")
    assert not _dir().exists()
    # The largest body the app can make fits (every step, 60 s of samples or fewer, the widest counts).
    widest = [[-32768, -32768, -32768]] * 3000
    full = body(*(step(label, samples=widest) for label in recordings.LABELS))
    content = json.dumps(full, separators=(",", ":")).encode()
    assert len(content) < recordings.MAX_BYTES
    assert _send(client, content).status_code == 204


def _without(key) -> dict:
    return {k: v for k, v in step().items() if k != key}


BAD_BODIES = {
    "empty": b"",
    "not JSON": b"{",
    "not UTF-8": b"\xff\xfe\xfd",
    "deep": b"[" * 100_000,
    "a list": [body()],
    "another version": body(v=2),
    "a true version": body(v=True),
    "an extra key": body(serial="ABC"),
    "no steps": body(steps=[]),
    "steps as an object": body(steps={}),
    "a label twice": body(step(), step()),
    "a step as text": body("wave"),
    "an unknown label": body(step("nod", cues=[])),
    "a label as a list": body({**step(), "label": ["wave"]}),
    "an extra key in a step": body(step(heart_rate=60)),
    **{f"no {key}": body(_without(key)) for key in step()},
    **{f"a rate of {r!r}": body(step(rate_hz=r)) for r in (24.9, 100.1, True, "49", None, float("nan"), 10**400)},
    "no samples": body(step("resting", samples=[], gaps=[])),
    "too many samples": body(step(samples=[[0, 0, 0]] * 6001)),
    **{
        f"a sample of {s!r}": body(step(samples=[[0, 0, 0]] * 499 + [s]))
        for s in ([0, 0], [0, 0, 0, 0], [0, 0, 32768], [0, 0, -32769], [0, 0, 1.5], [0, 0, True], [0, 0, None], "abc", 7)
    },
    **{f"gaps {g!r}": body(step(gaps=g)) for g in ([0], [500], [9, 9], [9, 8], [1.0], None, {})},
    **{
        f"cues {c!r}": body(step(cues=c))
        for c in ([*range(9)], [*range(11)], [*range(9), 500], [-1, *range(1, 10)], [0, *range(9)], None)
    },
    "cues in a movement": body(step("walking", cues=[*range(10)])),
}


@pytest.mark.parametrize("payload", BAD_BODIES.values(), ids=BAD_BODIES)
def test_a_malformed_body_is_refused_whole(api, payload):
    _, client = api.device()
    content = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
    assert_error(client.post(URL, content=content), 400, "bad_body")
    assert not _dir().exists()


def test_a_repeated_key_leaves_nothing_unchecked_behind(api):
    _, client = api.device()
    content = json.dumps(body()).replace('{"v": 1', '{"v": "SMUGGLED", "v": 1').encode()
    assert _send(client, content).status_code == 204
    assert "SMUGGLED" not in (_dir() / _files()[0]).read_text()


def test_six_an_hour_apart_from_the_sync_logs(api):
    _, client = api.device()
    for _ in range(6):
        assert _send(client).status_code == 204
    assert_error(_send(client), 429, "rate")
    log = b"2026-12-16T18:25:48.364Z app message\n"
    assert client.post(f"{BASE}/diagnostics", content=log).status_code == 204


def test_a_low_disk_or_a_spent_budget_refuses(api, monkeypatch):
    _, client = api.device()
    with monkeypatch.context() as patch:
        patch.setattr(ring_routes, "_free_bytes", lambda: 1)
        assert_error(_send(client), 507, "disk_low")
    monkeypatch.setattr(ring_routes, "BYTE_BUDGET_PER_DAY", 10)
    assert_error(_send(client), 429, "byte_budget")
    assert not _dir().exists()


def test_a_phone_revoked_while_its_body_arrives_stores_nothing(api, monkeypatch):
    _, client = api.device()
    parse = recordings.parse

    def revoke_meanwhile(content):
        devices.revoke_device("phone")
        return parse(content)

    monkeypatch.setattr(recordings, "parse", revoke_meanwhile)
    assert_error(_send(client), 401, "bad_token")
    assert _files() == []


def test_no_answer_and_no_server_log_holds_a_sample_or_a_label(api, monkeypatch, caplog):
    caplog.set_level(logging.DEBUG)
    _, client = api.device()
    answers = [_send(client, body(step("double_snap"))), _send(client, body(step("double_snap", gaps=[MARK])))]

    def fail(_path, text):
        raise OSError(f"cannot write {text}")

    monkeypatch.setattr(devices, "write_private", fail)
    answers.append(_send(client, body(step("double_snap"))))
    assert [a.status_code for a in answers] == [204, 400, 500]
    seen = caplog.text + "".join(a.text + str(a.headers) for a in answers)
    assert "Ring request failed (OSError)" in seen
    assert str(MARK) not in seen and "double_snap" not in seen


@test_backup_data.pytestmark
def test_a_backup_leaves_them_out(scratch, keys):
    scratch.good_conf()
    (scratch.data / "gesture_recordings").mkdir(mode=0o700)
    (scratch.data / "gesture_recordings" / "0123abcd-0123456789abcdef.json").write_text(json.dumps(body()))
    result = scratch.run()
    assert result.returncode == 0, result.stderr
    (archive,) = scratch.archives()
    restored = scratch.root / "restore"
    names = test_backup_data._restore(keys, archive, restored)
    assert test_backup_data.DB_NAME in names
    assert not any("gesture" in name for name in names)


# --- cli ring export-gestures and delete-gestures ----------------------------------------------------


def _cli(capsys, monkeypatch, *argv, **kwargs):
    return run(capsys, monkeypatch, "ring", *map(str, argv), **kwargs)


def test_the_export_is_private_and_whole(api, capsys, monkeypatch, tmp_path):
    _, client = api.device()
    sent = [body(step("wave"), step("typing")), body(step("snap"))]
    for payload in sent:
        assert _send(client, payload).status_code == 204
    out = tmp_path / "recordings.json"
    r = _cli(capsys, monkeypatch, "export-gestures", out)
    assert r.code == 0 and str(MARK) not in r.out + r.err
    assert _mode(out) == 0o600
    written = json.loads(out.read_text())
    assert written["v"] == 1 and all(set(x) == {"received_at_ms", "steps"} for x in written["recordings"])
    assert sorted((x["steps"] for x in written["recordings"]), key=len) == [sent[1]["steps"], sent[0]["steps"]]
    before = out.read_bytes()
    r = _cli(capsys, monkeypatch, "export-gestures", out)
    assert r.code == 1 and "already exists" in r.err and out.read_bytes() == before


@pytest.mark.parametrize("git", ["directory", "file"])  # a worktree's .git is a file
def test_the_export_refuses_a_path_inside_a_git_repository(api, capsys, monkeypatch, tmp_path, git):
    _, client = api.device()
    assert _send(client).status_code == 204
    repo = tmp_path / "repo"
    (repo / "sub").mkdir(parents=True)
    (repo / ".git").mkdir() if git == "directory" else (repo / ".git").write_text("gitdir: elsewhere")
    (tmp_path / "link").symlink_to(repo / "sub")
    monkeypatch.chdir(repo / "sub")
    for out in (repo / "a.json", repo / "sub/a.json", tmp_path / "link/a.json", Path("a.json"), repo / "sub/../a.json"):
        r = _cli(capsys, monkeypatch, "export-gestures", out)
        assert r.code == 1 and "inside a git repository" in r.err, out
    assert not list(tmp_path.rglob("a.json"))


def test_the_export_refuses_a_link_that_leads_to_itself(api, capsys, monkeypatch, tmp_path):
    _, client = api.device()
    assert _send(client).status_code == 204
    loop = tmp_path / "loop"
    loop.symlink_to(loop)
    for out in (loop, loop / "a.json"):
        r = _cli(capsys, monkeypatch, "export-gestures", out)
        assert r.code == 1 and r.err.startswith("Error: ") and str(MARK) not in r.err, out


def test_the_delete_shows_asks_and_deletes(api, capsys, monkeypatch):
    device_id, client = api.device()
    assert _send(client, body(step("wave"), step("typing"))).status_code == 204
    left = _dir() / f".{device_id}-0123456789abcdef.json.{'0a' * 8}.tmp"  # of a write that was killed
    left.write_text("half")
    for answer in ("", "yes", "DELETE"):
        r = _cli(capsys, monkeypatch, "delete-gestures", lines=[answer])
        assert r.code == 1 and "nothing was deleted" in r.err and len(_files()) == 2
    assert _cli(capsys, monkeypatch, "delete-gestures", lines=[None]).code == 130 and len(_files()) == 2

    late = body(step("clap"))
    r = _cli(capsys, monkeypatch, "delete-gestures", lines=["delete"], on_prompt=lambda: _send(client, late))
    assert r.code == 0 and "wave, typing" in r.before_prompt[0] and "Deleted 2 files" in r.out
    assert [x.steps for x in recordings.stored()] == [late["steps"]], "one that came after the list stays"


def test_a_damaged_recording_is_not_exported_and_can_be_deleted(api, capsys, monkeypatch, tmp_path):
    _, client = api.device()
    assert _send(client).status_code == 204
    (_dir() / _files()[0]).write_text("{")
    r = _cli(capsys, monkeypatch, "export-gestures", tmp_path / "a.json")
    assert r.code == 1 and "damaged" in r.err and not (tmp_path / "a.json").exists()
    assert _cli(capsys, monkeypatch, "delete-gestures", lines=["delete"]).code == 0 and _files() == []


def test_without_recordings_both_say_so(api, capsys, monkeypatch, tmp_path):
    for argv in (("export-gestures", tmp_path / "a.json"), ("delete-gestures",)):
        r = _cli(capsys, monkeypatch, *argv)
        assert (r.code, r.out, r.err) == (3, "", NONE)
    assert not _dir().exists() and not (tmp_path / "a.json").exists()
