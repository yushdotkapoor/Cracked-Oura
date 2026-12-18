"""
oura_config.json has writers in several processes (the service's sync state, `cli own-scores`): each
read-modify-write holds an flock on oura_config.json.lock, so no process loses another's change.
"""

import json
import os
import stat
import subprocess
import sys
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]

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
                                stdout=subprocess.PIPE, text=True) for name in ("a", "b")]
    try:
        time.sleep(0.5)
        for command in (["show", "sleep", "readiness"], ["hide", "readiness"], ["show", "readiness"],
                        ["hide", "sleep"]):
            run = subprocess.run([sys.executable, "-m", "backend.src.cli", "own-scores", *command], cwd=REPO, env=env,
                                 capture_output=True, text=True, timeout=60)
            assert run.returncode == 0, run.stderr
        assert all(w.poll() is None for w in writers)  # the CLI ran while both were writing
    finally:
        stop.touch()
        counts = [int(w.communicate(timeout=120)[0]) for w in writers]
    conf = json.loads((data / "oura_config.json").read_text())
    missing = [f"{name}_{i}" for name, n in zip("ab", counts) for i in range(n) if f"{name}_{i}" not in conf]
    assert missing == []
    assert conf["own_scores_shown"] == ["readiness"]  # the last command: hide sleep
    lock = data / "oura_config.json.lock"
    assert stat.S_IMODE(lock.stat().st_mode) == 0o600 and not lock.is_symlink()
