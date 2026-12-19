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
# 1.0 today (systemd 255). All of it is what the service needs or what does nothing for it: the host's network
# 0.5 and AF_INET 0.3 (it listens on loopback), AF_UNIX 0.1 (asyncio), the host's root, a fake empty home, the
# rtc device, a localhost-only IP list and RemoveIPC (no effect for a lingering user), 0.1 each. Losing any
# sandbox line goes over this.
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


# --- install, without root: the script is sourced and root's commands are shell functions ------------------

DRIVER = r'''
source "$REPO/deploy/systemd/system-unit.sh"
UNIT_FILE=$T/etc/cracked-oura.service RULES_DIR=$T/rules HEALTH_WAIT_S=1
RULE_FILE=$RULES_DIR/50-cracked-oura.rules
SUDO_USER=$(command id -un)
log() { printf '%s\n' "$*" >>"$T/log"; }
id() {
    case "$*" in
        -u) echo 0 ;;
        "-gn -- $SUDO_USER") echo "${FAKE_GROUP:-$(command id -gn)}" ;;
        *) command id "$@" ;;
    esac
}
getent() { echo "$SUDO_USER:x:1000:1000::$T/home:/bin/bash"; }
# One listener when FAKE_LISTEN names a pid; with FAKE_OURS it is in the unit's control group.
ss() {
    [ -z "${FAKE_LISTEN:-}" ] ||
        printf 'LISTEN 0 2048 127.0.0.1:27419 0.0.0.0:* users:(("python",pid=%s,fd=6))\n' "$FAKE_LISTEN"
}
systemctl() {
    log "systemctl $*"
    if [ "$*" = "show -p ControlGroup --value cracked-oura" ]; then
        if [ -n "${FAKE_OURS:-}" ]; then
            sed -n 's/^0:://p' "/proc/$FAKE_LISTEN/cgroup"
        else
            echo /system.slice/other.service
        fi
    fi
}
install() { log "install $*"; command cp -- "${@: -2:1}" "${@: -1}"; }
runuser() { log "runuser $*"; shift 3; "$@"; }
curl() { [ -z "${FAKE_DOWN:-}" ]; }
install_unit
'''


def _install(repo: Path, tmp_path: Path, **fake: str) -> subprocess.CompletedProcess:
    (tmp_path / "etc").mkdir(exist_ok=True)
    (tmp_path / "home").mkdir(exist_ok=True)
    env = dict(os.environ, REPO=str(repo), T=str(tmp_path), CRACKED_OURA_DATA_DIR=str(tmp_path / "data"), **fake)
    env.pop("CRACKED_OURA_PKI_DIR", None)
    return subprocess.run(["bash", "-c", DRIVER], env=env, capture_output=True, text=True, timeout=60)


def _log(tmp_path: Path) -> list:
    path = tmp_path / "log"
    return path.read_text().splitlines() if path.exists() else []


@pytest.fixture
def rules(tmp_path):
    (tmp_path / "rules").mkdir()
    return tmp_path / "rules"


def test_install_writes_both_files_and_restarts_the_unit(repo, tmp_path, rules):
    result = _install(repo, tmp_path)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "/api/health answers" in result.stdout
    assert (tmp_path / "etc" / "cracked-oura.service").read_text().count(f"User={_user()}\n") == 1
    assert f'subject.user == "{_user()}"' in (rules / "50-cracked-oura.rules").read_text()
    calls = [c for c in _log(tmp_path) if c.startswith("systemctl ")]
    assert calls[-3:] == ["systemctl daemon-reload", "systemctl enable cracked-oura", "systemctl restart cracked-oura"]
    assert (tmp_path / "data").is_dir()


def test_install_runs_again_over_its_own_running_unit(repo, tmp_path, rules):
    """Review 17189700 item 1: the port holder is this unit (same control group): re-render and restart."""
    result = _install(repo, tmp_path, FAKE_LISTEN=str(os.getpid()), FAKE_OURS="1")
    assert result.returncode == 0, result.stdout + result.stderr
    assert "systemctl restart cracked-oura" in _log(tmp_path)


def test_install_refuses_when_something_else_holds_the_port_and_writes_nothing(repo, tmp_path, rules):
    result = _install(repo, tmp_path, FAKE_LISTEN=str(os.getpid()))
    assert result.returncode == 2, result.stdout + result.stderr
    assert "something other than the system unit cracked-oura listens on port 27419" in result.stderr
    assert "systemctl --user disable --now cracked-oura" in result.stderr and "ss -ltnp" in result.stderr
    assert not (tmp_path / "etc" / "cracked-oura.service").exists() and not list(rules.iterdir())
    assert not (tmp_path / "data").exists()
    assert [c for c in _log(tmp_path) if not c.startswith("systemctl show -p ControlGroup")] == []


def test_install_refuses_without_a_polkit_rules_directory_and_writes_nothing(repo, tmp_path):
    """Review 17189700 item 3: no half-install (no unit file, no data directory) when polkit is missing."""
    result = _install(repo, tmp_path)
    assert result.returncode == 2, result.stdout + result.stderr
    assert f"there is no {tmp_path / 'rules'}" in result.stderr and "nothing was changed" in result.stderr
    assert not (tmp_path / "etc" / "cracked-oura.service").exists() and not (tmp_path / "data").exists()
    assert _log(tmp_path) == []


def test_install_refuses_a_group_name_systemd_would_read(repo, tmp_path, rules):
    result = _install(repo, tmp_path, FAKE_GROUP="domain users")
    assert result.returncode == 2 and "the group name domain users has a character" in result.stderr
    assert _log(tmp_path) == []


def test_a_health_wait_that_times_out_says_what_to_run_next(repo, tmp_path, rules):
    result = _install(repo, tmp_path, FAKE_DOWN="1")
    assert result.returncode == 1, result.stdout + result.stderr
    out = result.stdout
    assert "did not answer within 1s" in out
    assert "systemctl status cracked-oura --no-pager" in out and "journalctl -u cracked-oura -n 50 --no-pager" in out
    assert "sudo deploy/systemd/system-unit.sh remove" in out
