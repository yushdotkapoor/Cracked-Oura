"""Device tokens (design B1): backend/src/ring/devices.py."""
import errno
import hashlib
import json
import os
import re
import stat
import subprocess
import sys
import threading
import time
from pathlib import Path

import pytest

from backend.src.ring import devices
from conftest import call_without_blocking, plant_special_file

CERT = "0123456789abcdef0123456789abcdef01234567"
TOKEN_RE = re.compile(r"cor1_([0-9a-f]{8})_([A-Za-z0-9_-]{43})")
REPO_ROOT = Path(__file__).resolve().parents[2]


@pytest.fixture
def env(ring_env):
    return ring_env


@pytest.fixture
def scratch(ring_env):
    ring_env.set_role("scratch")
    return ring_env


def _file(env) -> Path:
    return Path(env.data_dir) / "ring_devices.json"


def _read(env) -> dict:
    return json.loads(_file(env).read_text(encoding="utf-8"))


# --- create_device ---------------------------------------------------------------------------------

def test_token_format_and_what_the_file_keeps(env):
    device_id, token = devices.create_device("iphone", cert_sha1=CERT)
    match = TOKEN_RE.fullmatch(token)
    assert match is not None and match.group(1) == device_id
    assert len(token) == 5 + 8 + 1 + 43

    path = _file(env)
    assert stat.S_IMODE(path.stat().st_mode) == 0o600
    data = _read(env)
    assert data["version"] == 1 and list(data["devices"]) == [device_id]
    entry = data["devices"][device_id]
    assert set(entry) == {"name", "scope", "token_sha256", "cert_sha1", "created_at", "first_used_at", "revoked_at"}
    assert entry["name"] == "iphone" and entry["scope"] == "ring" and entry["cert_sha1"] == CERT
    assert entry["token_sha256"] == hashlib.sha256(token.encode("utf-8")).hexdigest()
    assert entry["first_used_at"] is None and entry["revoked_at"] is None
    assert entry["created_at"].endswith("+00:00")
    # The clear token and its secret are nowhere in the file.
    text = path.read_text(encoding="utf-8")
    assert token not in text and match.group(2) not in text


def test_tokens_and_ids_are_random(scratch):
    made = [devices.create_device(f"d{i}") for i in range(20)]
    assert len({device_id for device_id, _ in made}) == 20
    assert len({token for _, token in made}) == 20


@pytest.mark.parametrize("name", ["a", "0", "a" * 32, "my-phone-2", "0-"])
def test_valid_names(scratch, name):
    device_id, _ = devices.create_device(name)
    assert _read(scratch)["devices"][device_id]["name"] == name


@pytest.mark.parametrize("name", ["", "-a", "A", "iPhone", "a" * 33, "a_b", "a b", "a.b", "abc\n", "é", None, 7])
def test_invalid_names_are_refused_and_nothing_is_written(scratch, name):
    with pytest.raises(devices.DeviceError):
        devices.create_device(name)
    assert not _file(scratch).exists()


def test_the_command_lines_name_is_reserved(env):
    """N1: a device named "cli" would read as the command line in a reset record (`ring status`, reset_device)."""
    from backend.src.ring import keys
    assert devices.RESERVED_NAME == keys.CLI_DEVICE_ID == "cli"
    for role, cert in (("scratch", None), ("live", CERT)):
        env.set_role(role)
        for with_dashboard in (False, True):
            with pytest.raises(devices.DeviceError, match="'cli' is reserved"):
                devices.create_device("cli", cert_sha1=CERT if with_dashboard else cert, with_dashboard=with_dashboard)
            assert not _file(env).exists()
    for name in ("cli2", "cli-phone", "my-cli", "clii"):
        devices.create_device(name, cert_sha1=CERT)


def test_a_device_already_named_cli_keeps_working(scratch):
    """A file written before N1 may hold a device named "cli": it still loads, lists and revokes."""
    device_id, token = devices.create_device("clx")
    data = _read(scratch)
    data["devices"][device_id]["name"] = "cli"
    _file(scratch).write_text(json.dumps(data), encoding="utf-8")
    assert [d["name"] for d in devices.list_devices()] == ["cli"]
    assert devices.verify(token, None) == device_id
    assert devices.revoke_device("cli") is True and devices.list_devices()[0]["revoked"]
    assert devices.verify(token, None) is None


def test_name_is_unique_among_all_devices_revoked_included(scratch):
    devices.create_device("phone")
    before = _file(scratch).read_bytes()
    with pytest.raises(devices.DeviceError):
        devices.create_device("phone")
    assert _file(scratch).read_bytes() == before
    assert devices.revoke_device("phone") is True
    before = _file(scratch).read_bytes()
    with pytest.raises(devices.DeviceError):
        devices.create_device("phone")
    assert _file(scratch).read_bytes() == before


@pytest.mark.parametrize("cert", [
    CERT[:-1], CERT + "0", ":".join(CERT[i:i + 2] for i in range(0, 40, 2)), "g" * 40, " " + CERT, CERT + "\n", 5,
])
def test_malformed_cert_sha1_is_refused(env, cert):
    with pytest.raises(devices.DeviceError):
        devices.create_device("phone", cert_sha1=cert)
    assert not _file(env).exists()


def test_cert_sha1_is_stored_lowercase(env):
    device_id, _ = devices.create_device("phone", cert_sha1=CERT.upper())
    assert _read(env)["devices"][device_id]["cert_sha1"] == CERT


def test_role_rules_for_creating_a_device(env):
    env.set_role(None)
    with pytest.raises(devices.DeviceError):
        devices.create_device("a", cert_sha1=CERT)
    env.set_role("garbage")
    with pytest.raises(devices.DeviceError):
        devices.create_device("a", cert_sha1=CERT)
    env.set_role("live")
    with pytest.raises(devices.DeviceError):
        devices.create_device("a")
    assert not _file(env).exists()
    devices.create_device("a", cert_sha1=CERT)
    env.set_role("scratch")
    devices.create_device("b")
    assert [d["name"] for d in devices.list_devices()] == ["a", "b"]


# --- verify --------------------------------------------------------------------------------------

def test_verify_accepts_the_token_and_nothing_near_it(scratch):
    device_id, token = devices.create_device("phone")
    other_id, other_token = devices.create_device("other")
    assert devices.verify(token, None) == device_id
    assert devices.verify(other_token, None) == other_id

    secret = token[14:]
    flipped = secret[:-1] + ("A" if secret[-1] != "A" else "B")
    for bad in [
        f"cor1_{device_id}_{flipped}",          # wrong secret
        f"cor1_{other_id}_{secret}",            # this secret under another device's id
        f"cor1_{'0' * 8}_{secret}",             # unknown id
        f"cor1_{device_id.upper()}_{secret}" if device_id.upper() != device_id else "cor1_x",
        token[:-1],                            # too short
        token + "A",                           # too long
        "cor2" + token[4:],                    # wrong prefix
        f"cor1_{device_id}-{secret}",           # no separator after the id
        " " + token,
        "",
        None,
        token.encode(),
    ]:
        assert devices.verify(bad, None) is None, bad


def test_a_revoked_token_is_refused(scratch):
    device_id, token = devices.create_device("phone")
    assert devices.verify(token, None) == device_id
    assert devices.revoke_device("phone") is True
    assert devices.verify(token, None) is None


def test_fingerprint_binding(env):
    device_id, token = devices.create_device("phone", cert_sha1=CERT)
    assert devices.verify(token, CERT) == device_id
    assert devices.verify(token, CERT.upper()) == device_id   # case-insensitive
    assert devices.verify(token, None) is None                # header missing
    assert devices.verify(token, "") is None
    assert devices.verify(token, CERT[:-1] + "8") is None      # another certificate
    assert devices.verify(token, f"{CERT}, {CERT}") is None    # two headers joined


def test_a_device_without_cert_sha1_skips_the_fingerprint_check(scratch):
    device_id, token = devices.create_device("rehearsal")
    for header in (None, "", CERT, "anything"):
        assert devices.verify(token, header) == device_id


def test_first_used_at_is_set_once(scratch, monkeypatch):
    device_id, token = devices.create_device("phone")
    monkeypatch.setattr(devices, "_utc_now_iso", lambda: "2027-01-01T00:00:00+00:00")
    assert devices.verify(token, None) == device_id
    assert _read(scratch)["devices"][device_id]["first_used_at"] == "2027-01-01T00:00:00+00:00"
    written = _file(scratch).stat().st_ino

    monkeypatch.setattr(devices, "_utc_now_iso", lambda: "2027-06-01T00:00:00+00:00")
    assert devices.verify(token, None) == device_id
    assert _read(scratch)["devices"][device_id]["first_used_at"] == "2027-01-01T00:00:00+00:00"
    assert _file(scratch).stat().st_ino == written  # not rewritten


def test_first_used_at_is_not_overwritten_when_the_cache_is_behind(scratch, monkeypatch):
    """Another process recorded the first use after this one cached "never used": the time is kept."""
    device_id, token = devices.create_device("phone")
    stale = json.loads(json.dumps(devices._load()))
    monkeypatch.setattr(devices, "_utc_now_iso", lambda: "2027-01-01T00:00:00+00:00")
    assert devices.verify(token, None) == device_id
    monkeypatch.setattr(devices, "_load", lambda: stale)
    monkeypatch.setattr(devices, "_utc_now_iso", lambda: "2027-06-01T00:00:00+00:00")
    assert devices.verify(token, None) == device_id
    assert _read(scratch)["devices"][device_id]["first_used_at"] == "2027-01-01T00:00:00+00:00"


def test_a_used_token_verifies_without_taking_the_write_lock(scratch, monkeypatch):
    device_id, token = devices.create_device("phone")
    assert devices.verify(token, None) == device_id

    def no_write(fn, wait=True):
        raise AssertionError("verify wrote although first_used_at is set")

    monkeypatch.setattr(devices, "_mutate", no_write)
    assert devices.verify(token, None) == device_id


def _verify_in_thread(token, seconds=5.0):
    """(finished, result) of devices.verify run in a thread that is given `seconds` to finish."""
    result = {}
    thread = threading.Thread(target=lambda: result.setdefault("id", devices.verify(token, None)), daemon=True)
    thread.start()
    thread.join(seconds)
    return not thread.is_alive(), result.get("id"), thread


def test_first_use_does_not_wait_while_another_process_holds_the_file_lock(scratch):
    """verify runs on the event loop: waiting for the flock would stall every request of the server."""
    import fcntl

    device_id, token = devices.create_device("phone")
    fd = os.open(str(_file(scratch)) + ".lock", os.O_RDWR)  # its own open file: flock treats it as another holder
    fcntl.flock(fd, fcntl.LOCK_EX)
    try:
        finished, result, thread = _verify_in_thread(token)
        assert finished, "verify waited for the file lock"
        assert result == device_id
        assert _read(scratch)["devices"][device_id]["first_used_at"] is None  # recorded later
    finally:
        os.close(fd)
        thread.join(10)
    assert devices.verify(token, None) == device_id
    assert _read(scratch)["devices"][device_id]["first_used_at"] is not None


def test_first_use_does_not_wait_while_another_thread_writes(scratch):
    device_id, token = devices.create_device("phone")
    devices._reset_for_tests()  # verify must read the file, not only the cache
    with devices._write_lock:
        finished, result, thread = _verify_in_thread(token)
    thread.join(10)
    assert finished, "verify waited for a writer thread"
    assert result == device_id
    assert _read(scratch)["devices"][device_id]["first_used_at"] is None


def test_a_read_error_refuses_that_request_only(scratch, monkeypatch):
    device_id, token = devices.create_device("phone")
    devices._reset_for_tests()
    real = devices._read_bytes

    def too_many_files(path):
        raise OSError(errno.EMFILE, "Too many open files")

    monkeypatch.setattr(devices, "_read_bytes", too_many_files)
    assert devices.verify(token, None) is None
    monkeypatch.setattr(devices, "_read_bytes", real)
    assert devices.verify(token, None) == device_id


@pytest.mark.parametrize("kind", ["dangling", "fifo"])
def test_a_dangling_link_or_fifo_device_file_is_refused_at_once_and_left(scratch, kind):
    """Final audit gap-g1-1/-2: ring_devices.json is read like ring_keys.json. A dangling symbolic link or a FIFO
    is refused without waiting (a FIFO froze the event loop), no token verifies, and no write replaces it."""
    _, token = devices.create_device("phone")
    plant_special_file(_file(scratch), kind)
    devices._reset_for_tests()
    path = str(_file(scratch))
    assert call_without_blocking(lambda: devices.verify(token, None), path) == ("returned", None)
    assert call_without_blocking(devices.list_devices, path) == ("raised", devices.DeviceFileError)
    assert call_without_blocking(lambda: devices.create_device("other"), path) == ("raised", devices.DeviceFileError)
    st = os.lstat(_file(scratch))
    assert stat.S_ISLNK(st.st_mode) if kind == "dangling" else stat.S_ISFIFO(st.st_mode)
    os.remove(_file(scratch))


def test_a_deeply_nested_device_file_is_malformed(scratch):
    _file(scratch).write_text("[" * 100_000 + "]" * 100_000)
    devices._reset_for_tests()
    with pytest.raises(devices.DeviceFileError):
        devices.list_devices()


def test_list_devices_reads_through_the_stat_cache(scratch, monkeypatch):
    devices.create_device("phone")
    assert [d["name"] for d in devices.list_devices()] == ["phone"]

    def no_read(path):
        raise AssertionError("the unchanged file was read again")

    monkeypatch.setattr(devices, "_read_bytes", no_read)
    assert [d["name"] for d in devices.list_devices()] == ["phone"]


def test_a_failed_verify_does_not_set_first_used_at(env):
    device_id, token = devices.create_device("phone", cert_sha1=CERT)
    assert devices.verify(token, None) is None
    assert devices.verify(token[:-1] + "-", CERT) is None
    assert _read(env)["devices"][device_id]["first_used_at"] is None


def test_first_use_rechecks_the_file_under_the_lock(scratch, monkeypatch):
    """A cached read says "valid, never used" but the file says revoked: the write re-checks and refuses."""
    device_id, token = devices.create_device("phone")
    stale = json.loads(json.dumps(devices._load()))
    assert devices.revoke_device("phone") is True
    monkeypatch.setattr(devices, "_load", lambda: stale)
    assert devices.verify(token, None) is None
    assert _read(scratch)["devices"][device_id]["first_used_at"] is None


def test_verify_sees_a_revocation_written_by_another_process(scratch):
    device_id, token = devices.create_device("phone")
    assert devices.verify(token, None) == device_id  # cached now
    code = (
        "import sys; from backend.src.ring import devices; "
        "sys.exit(0 if devices.revoke_device('phone') else 1)"
    )
    subprocess.run([sys.executable, "-c", code], cwd=REPO_ROOT, env=_child_env(scratch), check=True, timeout=60)
    assert devices.verify(token, None) is None


# --- a file that cannot be read --------------------------------------------------------------------

@pytest.mark.parametrize("content", [
    b"", b"{", b"\xff\xfe", b"[]", b'{"version": 2, "devices": {}}', b'{"version": 1, "devices": []}',
    b'{"version": 1, "devices": {"abcd1234": {"name": "x"}}}',
    b'{"version": true, "devices": {}}', b'{"version": 1.0, "devices": {}}', b'{"version": "1", "devices": {}}',
])
def test_an_unreadable_file_fails_closed_and_is_not_overwritten(scratch, content):
    device_id, token = devices.create_device("phone")
    assert devices.verify(token, None) == device_id
    _file(scratch).write_bytes(content)
    assert devices.verify(token, None) is None
    with pytest.raises(devices.DeviceFileError):
        devices.create_device("other")
    with pytest.raises(devices.DeviceFileError):
        devices.revoke_device("phone")
    with pytest.raises(devices.DeviceFileError):
        devices.list_devices()
    assert _file(scratch).read_bytes() == content


def _valid_entry(**changes) -> dict:
    entry = {
        "name": "phone", "scope": "ring", "token_sha256": "0" * 64, "cert_sha1": None,
        "created_at": "2027-01-01T00:00:00+00:00", "first_used_at": None, "revoked_at": None,
    }
    entry.update(changes)
    return entry


@pytest.mark.parametrize("field, value", [
    ("name", 7), ("name", None), ("name", ["phone"]),
    ("scope", None), ("token_sha256", 0), ("created_at", None),
    ("cert_sha1", 5), ("first_used_at", 1), ("revoked_at", False), ("revoked_at", {}),
])
def test_a_wrongly_typed_entry_is_a_malformed_file(scratch, field, value):
    """A hand-edited file: every reader and writer refuses it with DeviceFileError, never another error."""
    device_id, token = devices.create_device("phone")
    data = _read(scratch)
    data["devices"]["abcd1234"] = _valid_entry(**{"name": "other", field: value})
    content = json.dumps(data).encode()
    _file(scratch).write_bytes(content)
    with pytest.raises(devices.DeviceFileError):
        devices.list_devices()
    assert devices.verify(token, None) is None
    with pytest.raises(devices.DeviceFileError):
        devices.create_device("third")
    with pytest.raises(devices.DeviceFileError):
        devices.revoke_device("phone")
    assert _file(scratch).read_bytes() == content


def test_a_name_that_is_a_number_does_not_break_list_devices(scratch):
    """
    Two entries, one with an integer name: sorting by name used to raise TypeError, which
    auth.request_device (it catches DeviceFileError only) would have let through.
    """
    devices.create_device("phone")
    data = _read(scratch)
    data["devices"]["abcd1234"] = _valid_entry(name=7)
    _file(scratch).write_text(json.dumps(data), encoding="utf-8")
    with pytest.raises(devices.DeviceFileError):
        devices.list_devices()


def test_the_valid_entry_used_above_is_accepted(scratch):
    """The entry the malformed-file tests start from is itself valid, so each of them tests one field."""
    _file(scratch).write_text(json.dumps({"version": 1, "devices": {"abcd1234": _valid_entry()}}), encoding="utf-8")
    assert [d["name"] for d in devices.list_devices()] == ["phone"]


# --- the lock file ---------------------------------------------------------------------------------

def test_a_symlink_in_place_of_the_lock_file_is_not_followed(scratch, tmp_path):
    device_id, token = devices.create_device("phone")
    lock = Path(str(_file(scratch)) + ".lock")
    assert lock.is_file() and not lock.is_symlink()
    target = tmp_path / "elsewhere" / "planted"
    target.parent.mkdir()
    lock.unlink()
    lock.symlink_to(target)
    try:
        before = _file(scratch).read_bytes()
        with pytest.raises(OSError) as raised:
            devices.revoke_device("phone")
        assert raised.value.errno == errno.ELOOP
        with pytest.raises(OSError):
            devices.create_device("other")
        # The first use cannot be recorded, but the token is valid: it verifies, and nothing is created.
        assert devices.verify(token, None) == device_id
        assert not target.exists() and list(target.parent.iterdir()) == []
        assert lock.is_symlink()
        assert _file(scratch).read_bytes() == before
    finally:
        lock.unlink()  # the ring_env fixture removes the data files, not the lock files


def test_the_old_private_names_still_work(scratch):
    assert devices._file_lock is devices.file_lock
    assert devices._write_private is devices.write_private
    path = Path(scratch.data_dir) / "scratch-file.json"
    with devices._file_lock(path):
        devices._write_private(path, "{}\n")
    assert path.read_text() == "{}\n" and stat.S_IMODE(path.stat().st_mode) == 0o600
    path.unlink()
    Path(str(path) + ".lock").unlink()


# --- list and revoke -------------------------------------------------------------------------------

def test_list_devices_never_shows_the_token_hash(env):
    first, token = devices.create_device("a", cert_sha1=CERT)
    env.set_role("scratch")
    second, _ = devices.create_device("b")
    devices.revoke_device("b")
    listed = devices.list_devices()
    assert [d["id"] for d in listed] == [first, second]
    for d in listed:
        assert set(d) == {"id", "name", "scope", "cert_sha1", "created_at", "first_used_at", "revoked_at", "revoked"}
    assert listed[0]["revoked"] is False and listed[0]["cert_sha1"] == CERT
    assert listed[1]["revoked"] is True and listed[1]["revoked_at"] is not None
    text = json.dumps(listed)
    assert hashlib.sha256(token.encode()).hexdigest() not in text and token[14:] not in text


def test_list_devices_with_no_file_is_empty(env):
    assert devices.list_devices() == []
    assert devices.verify("cor1_" + "0" * 8 + "_" + "A" * 43, None) is None


def test_revoke_device(scratch, monkeypatch):
    devices.create_device("phone")
    assert devices.revoke_device("nobody") is False
    assert devices.revoke_device("PHONE") is False
    assert devices.revoke_device("") is False
    monkeypatch.setattr(devices, "_utc_now_iso", lambda: "2027-01-01T00:00:00+00:00")
    assert devices.revoke_device("phone") is True
    monkeypatch.setattr(devices, "_utc_now_iso", lambda: "2027-06-01T00:00:00+00:00")
    assert devices.revoke_device("phone") is True  # already revoked: still True, time kept
    assert devices.list_devices()[0]["revoked_at"] == "2027-01-01T00:00:00+00:00"


def test_reset_for_tests_forgets_the_cache(scratch):
    devices.create_device("phone")
    assert devices._cache["key"] is not None
    devices._reset_for_tests()
    assert devices._cache == {"key": None, "data": None}


# --- two processes ---------------------------------------------------------------------------------

def _child_env(env) -> dict:
    child = dict(os.environ)
    child["CRACKED_OURA_DATA_DIR"] = env.data_dir
    child["PYTHONPATH"] = str(REPO_ROOT)
    return child


_WORKER = r"""
import os, sys, time
from pathlib import Path
from backend.src import database
from backend.src.ring import devices

expected, prefix, ready, go = sys.argv[1:5]
assert os.path.realpath(str(database.BASE_DIR)) == os.path.realpath(expected), "wrong data dir"
Path(ready).touch()
deadline = time.monotonic() + 60
while not os.path.exists(go):
    if time.monotonic() > deadline:
        sys.exit("no go signal")
    time.sleep(0.001)
for i in range(50):
    devices.create_device(f"{prefix}-{i}")
"""


def test_two_processes_lose_no_update(scratch, tmp_path):
    """
    Each process does 50 read-modify-writes (create_device) at the same time. Threads of one process
    would be serialised by the module lock; only separate processes show that the flock holds.
    """
    go = tmp_path / "go"
    procs, readies = [], []
    for prefix in ("p", "q"):
        ready = tmp_path / f"ready-{prefix}"
        readies.append(ready)
        procs.append(subprocess.Popen(
            [sys.executable, "-c", _WORKER, scratch.data_dir, prefix, str(ready), str(go)],
            cwd=REPO_ROOT, env=_child_env(scratch), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        ))
    try:
        deadline = time.monotonic() + 60
        while not all(r.exists() for r in readies):
            assert all(p.poll() is None for p in procs), [p.communicate() for p in procs]
            assert time.monotonic() < deadline, "workers did not start"
            time.sleep(0.01)
        go.touch()
        for p in procs:
            out, err = p.communicate(timeout=120)
            assert p.returncode == 0, err.decode(errors="replace")
    finally:
        for p in procs:
            if p.poll() is None:
                p.kill()
    names = sorted(d["name"] for d in devices.list_devices())
    assert names == sorted([f"p-{i}" for i in range(50)] + [f"q-{i}" for i in range(50)])
    assert stat.S_IMODE(_file(scratch).stat().st_mode) == 0o600
    assert not [p for p in Path(scratch.data_dir).iterdir() if p.name.endswith(".tmp")]


# --- temporary files left by a killed writer -------------------------------------------------------

_STALLED_WRITER = r"""
import os, sys, time
from pathlib import Path
from backend.src.ring import devices

ready = Path(sys.argv[1])

def stall(src, dst):
    ready.write_text(str(src))
    time.sleep(600)

os.replace = stall
devices.create_device("killed")
"""


def test_a_temporary_file_left_by_a_killed_writer_is_removed_by_the_next_write(scratch, tmp_path):
    import signal

    ready = tmp_path / "ready"
    child = subprocess.Popen([sys.executable, "-c", _STALLED_WRITER, str(ready)], cwd=REPO_ROOT,
                             env=_child_env(scratch), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        deadline = time.monotonic() + 60
        while not ready.exists() or not ready.read_text():
            assert child.poll() is None, child.communicate()
            assert time.monotonic() < deadline, "the writer did not reach os.replace"
            time.sleep(0.01)
        temp = Path(ready.read_text())
        os.kill(child.pid, signal.SIGKILL)
        child.wait(30)
    finally:
        if child.poll() is None:
            child.kill()
    assert child.returncode == -signal.SIGKILL
    assert temp.parent == Path(scratch.data_dir) and temp.exists() and "killed" in temp.read_text()

    devices.create_device("phone")
    assert not temp.exists()
    assert [p.name for p in Path(scratch.data_dir).iterdir() if p.name.startswith(".ring_devices.json.")] == []
    assert [d["name"] for d in devices.list_devices()] == ["phone"]


def test_the_sweep_removes_only_regular_files_named_like_that_files_temporary_files(scratch, tmp_path):
    data = Path(scratch.data_dir)
    outside = tmp_path / "outside.txt"
    outside.write_text("not ours")
    swept = [".ring_devices.json.abcd_123.tmp", ".ring_devices.json.0123456789abcdef.tmp"]
    kept_files = [
        ".ring_keys.json.abcd_123.tmp",            # another file's temporary file
        ".ring_devices.json.abc.tmp",               # not the pattern
        ".ring_devices.json.ABCD1234.tmp",
        ".ring_devices.json.abcd1234.tmp.bak",
        "ring_devices.json.abcd1234.tmp",
        ".ring_devices.json.abcd1234",
    ]
    for name in swept + kept_files:
        (data / name).write_text("x")
    link = data / ".ring_devices.json.link0000.tmp"
    link.symlink_to(outside)
    directory = data / ".ring_devices.json.dir00000.tmp"
    directory.mkdir()
    try:
        with devices.file_lock(data / "ring_devices.json"):
            removed = devices.remove_stale_temp_files(data / "ring_devices.json")
        assert removed == 2
        assert [n for n in swept if (data / n).exists()] == []
        assert [n for n in kept_files if not (data / n).exists()] == []
        assert link.is_symlink() and outside.read_text() == "not ours"   # neither removed nor followed
        assert directory.is_dir()
    finally:
        for name in kept_files:
            (data / name).unlink(missing_ok=True)
        link.unlink(missing_ok=True)
        directory.rmdir()


# --- a failed write (review mutant D03) -------------------------------------------------------------

@pytest.mark.parametrize("failing", ["fsync", "replace"])
def test_a_failed_write_removes_its_temporary_file_and_keeps_the_file(scratch, monkeypatch, failing):
    devices.create_device("phone")
    before = _file(scratch).read_bytes()

    def broken(*args, **kwargs):
        raise OSError(errno.EIO, "Input/output error")

    monkeypatch.setattr(os, failing, broken)
    with pytest.raises(OSError):
        devices.create_device("other")
    monkeypatch.undo()
    assert [p.name for p in Path(scratch.data_dir).iterdir() if p.name.startswith(".ring_devices.json.")] == []
    assert _file(scratch).read_bytes() == before
