"""
deploy/systemd/system-unit.sh and the sandboxed system unit it installs (Q5), without root: `render` on a scratch
copy of the scripts, then `systemd-analyze verify` and the offline exposure score of what it rendered. install,
check and remove need root and are only checked to refuse without it; the owner's `check` run is the real proof.
"""
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

DEPLOY = Path(__file__).resolve().parents[2] / "deploy" / "systemd"
FILES = ("system-unit.sh", "cracked-oura.system.service", "cracked-oura.polkit.rules")
# 0.9 today. The rest is what the service needs (it listens on loopback: AF_INET, AF_UNIX for asyncio, the
# host's network and root, a fake empty home). Losing any one sandbox line worth more than 0.1 goes over this.
MAX_EXPOSURE = 1.0


@pytest.fixture
def repo(tmp_path):
    """A scratch checkout with the three files and a venv whose base interpreter lives under a home."""
    systemd = tmp_path / "repo" / "deploy" / "systemd"
    systemd.mkdir(parents=True)
    for name in FILES:
        shutil.copy2(DEPLOY / name, systemd / name)
    venv = tmp_path / "repo" / "backend" / "venv"
    (venv / "bin").mkdir(parents=True)
    (venv / "bin" / "python").symlink_to(sys.executable)
    (venv / "pyvenv.cfg").write_text("home = /home/someone/anaconda3/bin\nversion_info = 3.12\n")
    return tmp_path / "repo"


def _script(repo: Path, *args: str, data_dir: str) -> subprocess.CompletedProcess:
    env = dict(os.environ, CRACKED_OURA_DATA_DIR=data_dir)
    env.pop("CRACKED_OURA_PKI_DIR", None)
    return subprocess.run(["bash", str(repo / "deploy" / "systemd" / "system-unit.sh"), *args], env=env,
                          capture_output=True, text=True, timeout=60)


def test_render_fills_every_placeholder_with_the_real_paths(repo, tmp_path):
    result = _script(repo, "render", data_dir=str(tmp_path / "data"))
    assert result.returncode == 0, result.stderr
    unit = result.stdout
    assert not re.search(r"@[A-Z_]+@", unit), unit
    assert f"\nUser={_user()}\n" in unit
    assert f"\nWorkingDirectory={repo}\n" in unit
    assert f"\nExecStart={repo}/backend/venv/bin/python -m backend.src.api.main\n" in unit
    assert f"\nEnvironment=CRACKED_OURA_DATA_DIR={tmp_path / 'data'}\n" in unit
    # The prefix of the base interpreter (pyvenv.cfg's home without its bin), read-only with the checkout.
    assert f"\nBindReadOnlyPaths={repo} /home/someone/anaconda3\n" in unit
    assert f"\nBindPaths={tmp_path / 'data'}\n" in unit
    assert f"\nInaccessiblePaths=-{tmp_path / 'data' / 'pki'} /run/user\n" in unit
    # Same program, port and environment as the user unit.
    user = (DEPLOY / "cracked-oura.service").read_text()
    for line in user.splitlines():
        if line.startswith(("ExecStart=", "Environment=", "Restart", "UMask=")):
            assert line.replace("@REPO@", str(repo)) in unit.splitlines(), line


def _user() -> str:
    return subprocess.run(["id", "-un"], capture_output=True, text=True, check=True).stdout.strip()


def test_a_python_outside_any_home_is_not_bound(repo, tmp_path):
    (repo / "backend" / "venv" / "pyvenv.cfg").write_text("home = /usr/bin\n")
    result = _script(repo, "render", data_dir=str(tmp_path / "data"))
    assert result.returncode == 0, result.stderr
    assert f"\nBindReadOnlyPaths={repo} \n" in result.stdout


@pytest.mark.skipif(shutil.which("systemd-analyze") is None, reason="systemd-analyze is not installed")
def test_the_rendered_unit_verifies_and_its_exposure_stays_low(repo, tmp_path):
    rendered = tmp_path / "out" / "cracked-oura.service"
    rendered.parent.mkdir()
    rendered.write_text(_script(repo, "render", data_dir=str(tmp_path / "data")).stdout)
    verify = subprocess.run(["systemd-analyze", "verify", str(rendered)], capture_output=True, text=True,
                            timeout=60)
    assert verify.returncode == 0 and verify.stderr.strip() == "", verify.stderr
    security = subprocess.run(["systemd-analyze", "security", "--offline=true", f"--threshold={MAX_EXPOSURE * 10:.0f}",
                               "--no-pager", str(rendered)], capture_output=True, text=True, timeout=60)
    score = re.search(r"Overall exposure level for cracked-oura\.service: (\d+\.\d)", security.stdout)
    assert security.returncode == 0 and score and float(score.group(1)) <= MAX_EXPOSURE, security.stdout


@pytest.mark.parametrize("command", ["install", "check", "remove"])
def test_install_check_and_remove_refuse_without_root(repo, tmp_path, command):
    if os.getuid() == 0:
        pytest.skip("runs as root")
    result = _script(repo, command, data_dir=str(tmp_path / "data"))
    assert result.returncode == 2
    assert f"refused: run it with sudo: sudo deploy/systemd/system-unit.sh {command}" in result.stderr


@pytest.mark.parametrize("data_dir", ["/tmp/a b", "/tmp/50%", "/tmp/x'y", "/tmp/a|b"])
def test_a_path_systemd_would_read_is_refused(repo, data_dir):
    result = _script(repo, "render", data_dir=data_dir)
    assert result.returncode == 2 and "has a character systemd would read" in result.stderr
    assert result.stdout == ""


def test_an_unknown_command_is_refused(repo, tmp_path):
    result = _script(repo, data_dir=str(tmp_path / "data"))
    assert result.returncode == 2 and "usage:" in result.stderr


def test_the_polkit_rule_allows_only_start_stop_and_restart_of_this_unit():
    rule = (DEPLOY / "cracked-oura.polkit.rules").read_text()
    assert 'action.id == "org.freedesktop.systemd1.manage-units"' in rule
    assert 'action.lookup("unit") == "cracked-oura.service"' in rule
    assert 'subject.user == "@USER@"' in rule
    assert re.findall(r'verb == "([a-z-]+)"', rule) == ["start", "stop", "restart"]
    assert rule.count("polkit.Result.YES") == 1 and "Result.NO" not in rule
