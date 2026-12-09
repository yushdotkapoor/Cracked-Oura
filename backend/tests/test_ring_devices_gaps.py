"""
Gaps in the tests of ring_devices.json writes (design B1: "temporary file, fsync, chmod 0600, os.replace,
directory fsync"; backend/src/ring/devices.py). Readers take no lock "because a write replaces the file in
one step": every write gives the path a new inode, and a reader sees the old file or the new one, whole.
"""
import json
import stat
import subprocess
import sys
import time
from pathlib import Path

import pytest

from backend.src.ring import devices


@pytest.fixture
def scratch(ring_env):
    ring_env.set_role("scratch")
    return ring_env


def _file(env) -> Path:
    return Path(env.data_dir) / "ring_devices.json"


def _leftovers(env) -> list:
    return [p.name for p in Path(env.data_dir).iterdir() if p.name.startswith(".ring_devices.json.")]


def test_every_write_replaces_the_file_and_an_open_reader_keeps_the_old_one_whole(scratch):
    devices.create_device("first")
    path = _file(scratch)
    writes = [
        lambda: devices.create_device("second"),
        lambda: devices.revoke_device("first"),
        lambda: devices.verify(devices.create_device("third")[1], None),  # two writes: create, first use
    ]
    for write in writes:
        before_bytes, before_inode = path.read_bytes(), path.stat().st_ino
        with open(path, "rb") as reader:  # opened before the write, read after it
            write()
            assert reader.read() == before_bytes  # the old file, unchanged and whole
        assert path.stat().st_ino != before_inode
        assert json.loads(path.read_bytes())["version"] == 1
        assert stat.S_IMODE(path.stat().st_mode) == 0o600
    assert [d["name"] for d in devices.list_devices()] == ["first", "second", "third"]
    assert devices.list_devices()[2]["first_used_at"] is not None
    assert _leftovers(scratch) == []


def test_a_write_that_fails_before_the_replace_leaves_the_file_as_it_was(scratch, monkeypatch):
    devices.create_device("first")
    path = _file(scratch)
    before = (path.read_bytes(), path.stat().st_ino, path.stat().st_mtime_ns)

    def failing_fsync(fd):
        raise OSError(28, "No space left on device")

    monkeypatch.setattr(devices.os, "fsync", failing_fsync)
    with pytest.raises(OSError):
        devices.create_device("second")
    monkeypatch.undo()
    assert (path.read_bytes(), path.stat().st_ino, path.stat().st_mtime_ns) == before
    assert _leftovers(scratch) == []  # the temporary file is removed
    devices._reset_for_tests()
    assert [d["name"] for d in devices.list_devices()] == ["first"]


_READER = r"""
import json, os, sys, time
path, ready, stop, out = sys.argv[1:5]
reads = bad = 0
open(ready, "w").close()
deadline = time.monotonic() + 120
while not os.path.exists(stop) and time.monotonic() < deadline:
    try:
        with open(path, "rb") as f:
            raw = f.read()
        reads += 1
        if json.loads(raw)["version"] != 1:
            bad += 1
    except (OSError, ValueError, KeyError, TypeError):
        bad += 1
with open(out, "w") as f:
    json.dump({"reads": reads, "bad": bad}, f)
"""


def test_a_reader_in_another_process_never_sees_a_partial_file(scratch, tmp_path):
    """
    A second process reads and parses the file in a loop while this one writes it 150 times. The file is
    made large (about 40 KB) so a write that rewrote it in place would be visible half done.
    """
    for i in range(120):
        devices.create_device(f"pad-{i}")
    path = _file(scratch)
    assert path.stat().st_size > 30_000
    ready, stop, out = tmp_path / "ready", tmp_path / "stop", tmp_path / "out.json"
    reader = subprocess.Popen([sys.executable, "-c", _READER, str(path), str(ready), str(stop), str(out)])
    try:
        deadline = time.monotonic() + 60
        while not ready.exists():
            assert reader.poll() is None and time.monotonic() < deadline, "the reader did not start"
            time.sleep(0.01)
        for i in range(75):
            devices.create_device(f"busy-{i}")
            devices.revoke_device(f"busy-{i}")
        stop.touch()
        assert reader.wait(timeout=120) == 0
    finally:
        if reader.poll() is None:
            reader.kill()
    seen = json.loads(out.read_text())
    assert seen["reads"] > 0
    assert seen["bad"] == 0, seen
    assert len(devices.list_devices()) == 195
