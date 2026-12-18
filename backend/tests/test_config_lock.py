"""
oura_config.json has writers in several processes (the service's sync state, `cli own-scores`): each
read-modify-write holds an flock on oura_config.json.lock, so no process loses another's change.
"""

import json
import threading
import os
import stat
import subprocess
import sys
import time
from pathlib import Path

import pytest

from backend.src import config, own_scores

REPO = Path(__file__).resolve().parents[2]


def _read(path: Path) -> dict:
    try:
        return json.loads(path.read_text())
    except (FileNotFoundError, ValueError):
        return {}


WRITER = """
import os, sys
from backend.src.config import config_manager
name, stop, n = sys.argv[1], sys.argv[2], 0
while not os.path.exists(stop) or n < 300:  # keeps writing until after the last CLI command, at least 300 keys
    config_manager.set_fields(**{f"{name}_{n}": n})
    if n % 7 == 0:
        config_manager.set_state("idle", f"{name} {n}")
    n += 1
print(n)
"""


def test_concurrent_writers_and_the_cli_lose_nothing(tmp_path):
    data = tmp_path / "data"
    data.mkdir()
    env = {**os.environ, "CRACKED_OURA_DATA_DIR": str(data)}
    stop = tmp_path / "stop"
    writers = [subprocess.Popen([sys.executable, "-c", WRITER, name, str(stop)], cwd=REPO, env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) for name in ("a", "b")]
    try:
        deadline = time.monotonic() + 60
        while not {"a_0", "b_0"} <= set(_read(data / "oura_config.json")):  # both have written before the CLI
            assert time.monotonic() < deadline and all(w.poll() is None for w in writers)
            time.sleep(0.05)
        for command in (["show", "sleep", "readiness"], ["hide", "readiness"], ["show", "readiness"],
                        ["hide", "sleep"]):
            run = subprocess.run([sys.executable, "-m", "backend.src.cli", "own-scores", *command], cwd=REPO, env=env,
                                 capture_output=True, text=True, timeout=60)
            assert run.returncode == 0, run.stderr
        assert all(w.poll() is None for w in writers)  # both wrote before the first command and after the last
    finally:
        stop.touch()
        outs = [w.communicate(timeout=120) for w in writers]
        assert all(w.returncode == 0 for w in writers), [err[-500:] for _, err in outs]
        counts = [int(out) for out, _ in outs]
    conf = json.loads((data / "oura_config.json").read_text())
    missing = [f"{name}_{i}" for name, n in zip("ab", counts) for i in range(n) if f"{name}_{i}" not in conf]
    assert missing == []
    assert conf["own_scores_shown"] == ["readiness"]  # the last command: hide sleep
    lock = data / "oura_config.json.lock"
    assert stat.S_IMODE(lock.stat().st_mode) == 0o600 and not lock.is_symlink()


PADDER = """
import sys, time
from backend.src.config import config_manager
n = 0
stop = time.monotonic() + 60  # killed by the test long before; bounded in case pytest itself is killed
while time.monotonic() < stop:  # the length changes with every write
    n += 1
    config_manager.set_fields(n=n, pad="x" * (n % 7 * 20000))
"""


def test_a_reader_never_sees_a_half_written_file(tmp_path, monkeypatch):
    monkeypatch.setattr(config, "get_user_data_dir", lambda: tmp_path)
    manager = config.ConfigManager()
    manager.set_fields(n=0, pad="")
    env = {**os.environ, "CRACKED_OURA_DATA_DIR": str(tmp_path)}
    writers = [subprocess.Popen([sys.executable, "-c", PADDER], cwd=REPO, env=env) for _ in range(2)]
    try:
        seen, deadline = set(), time.monotonic() + 30
        began = None
        # 3 s of reads for a fast machine, more than 20 writes seen for a slow disk
        while began is None or time.monotonic() - began < 3.0 or len(seen) <= 20:
            conf = manager.get_config()  # a torn file fails to parse and reads as the defaults, without n or pad
            assert len(conf.get("pad", "?")) == conf.get("n", 0) % 7 * 20000
            seen.add(conf["n"])
            if began is None and conf["n"]:
                began = time.monotonic()  # the writers are up
            assert time.monotonic() < deadline, (
                f"saw only {len(seen)} distinct writes in 30 s, need more than 20 and 3 s of reads")
            assert all(w.poll() is None for w in writers)
    finally:
        for w in writers:
            w.kill()
            w.wait()


@pytest.mark.parametrize("content", [b'{"own_scores_shown": ["sleep", "readiness"', b"not json", b"\xff\xfe",
                                     b'["sleep", "readiness"]', b""])
def test_a_corrupt_config_shows_no_own_score(tmp_path, monkeypatch, content):
    monkeypatch.setattr(config, "get_user_data_dir", lambda: tmp_path)
    manager = config.ConfigManager()
    manager.set_fields(own_scores_shown=["sleep", "readiness"])
    monkeypatch.setattr(config, "config_manager", manager)  # own_scores.shown reads it
    assert own_scores.shown() == {"sleep", "readiness"}
    Path(manager.config_path).write_bytes(content)
    assert own_scores.shown() == set()


HOLDER = """
import fcntl, os, sys, time
fds = [os.open(p, os.O_RDWR | os.O_CREAT, 0o600) for p in sys.argv[1:]]
for fd in fds:
    fcntl.flock(fd, fcntl.LOCK_EX)
print("held", flush=True)
time.sleep(120)
"""


def test_a_stopped_lock_holder_blocks_no_reader_and_fails_a_writer_in_time(tmp_path, monkeypatch):
    monkeypatch.setattr(config, "get_user_data_dir", lambda: tmp_path)
    manager = config.ConfigManager()
    manager.set_fields(own_scores_shown=["sleep"])
    monkeypatch.setattr(config, "config_manager", manager)  # own_scores.shown reads it
    monkeypatch.setattr(config, "LOCK_WAIT_S", 2.0)
    holder = subprocess.Popen([sys.executable, "-c", HOLDER, manager.config_path + ".lock",
                               manager.dashboard_path + ".lock"], stdout=subprocess.PIPE, text=True)
    try:
        assert holder.stdout.readline() == "held\n"
        failed = []

        def write():
            try:
                manager.set_state("idle", "x")
            except config.ConfigLockTimeout as e:
                failed.append(e)

        writer = threading.Thread(target=write, daemon=True)
        began = time.monotonic()
        writer.start()
        time.sleep(0.2)  # the writer now holds the in-process lock and polls the file lock
        assert writer.is_alive()
        assert manager.get_config()["own_scores_shown"] == ["sleep"] and own_scores.shown() == {"sleep"}
        assert isinstance(manager.get_dashboard(), dict)
        assert time.monotonic() - began < 1.0  # no reader waited on the writer
        writer.join(timeout=10)  # a guard: a writer without a deadline fails here instead of hanging
        assert not writer.is_alive() and len(failed) == 1
        assert 2.0 <= time.monotonic() - began < 4.0
        assert manager.get_config()["message"] != "x"  # that write was not made
    finally:
        holder.kill()
        holder.wait()


def test_a_writer_keeps_waiting_while_other_writes_progress(tmp_path, monkeypatch):
    monkeypatch.setattr(config, "get_user_data_dir", lambda: tmp_path)
    manager = config.ConfigManager()
    monkeypatch.setattr(config, "LOCK_WAIT_S", 1.0)
    holder = subprocess.Popen([sys.executable, "-c", HOLDER, manager.config_path + ".lock"],
                              stdout=subprocess.PIPE, text=True)
    try:
        assert holder.stdout.readline() == "held\n"
        began = time.monotonic()
        stop = began + 2.5

        def progress():  # the file is replaced every 0.3 s for 2.5 s, as a busy holder's writes would
            while time.monotonic() < stop:
                tmp = manager.config_path + ".progress"
                Path(tmp).write_text(Path(manager.config_path).read_text())
                os.replace(tmp, manager.config_path)
                time.sleep(0.3)

        writes = threading.Thread(target=progress, daemon=True)
        writes.start()
        try:
            manager.set_fields(x=1)
            raise AssertionError("the write went through while the lock was held")
        except config.ConfigLockTimeout:
            pass
        assert time.monotonic() - began >= 2.5  # 1 s after the last progress, not 1 s after the start
        writes.join()
    finally:
        holder.kill()
        holder.wait()
