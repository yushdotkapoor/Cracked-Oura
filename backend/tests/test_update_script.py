"""
deploy/update.sh end to end, on a scratch checkout (WP-UPD).

Each test makes, under pytest's tmp_path: a bare "origin" repository; a clone of it standing in for the
server's checkout, holding a copy of update.sh and a fake deploy/backup-data.sh, with its deployed commit
recorded; a scratch data directory with a small database (the ring_decode_state columns the schema query
checks, and schema_meta); and a bin directory first on PATH with a fake systemctl, journalctl, uv and npm.
The fake systemctl refuses every unit but the scratch one. Its `restart` reads the file `behaviour` of the
commit checked out at that moment, so a commit can stand for code that comes up, comes up slowly, never
answers, logs an ERROR, migrates the schema (at once or after the health wait) and then fails. The fake
journal stamps every line, and the fake journalctl prints only those from its --since on; the old process's
shutdown lines are stamped while `restart` runs, the new process's after it returned.
/api/health is a real HTTP listener of this test on a port in 28100-28999. It answers 200 only while the fake
service is up.
No real unit, data directory, port or backup destination is touched.
"""
import fcntl
import http.server
import json
import os
import random
import shutil
import sqlite3
import subprocess
import sys
import threading
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "deploy" / "update.sh"
UNIT = "wp-ops-test-unit"
DEPLOYED = "refs/cracked-oura/deployed"

pytestmark = pytest.mark.skipif(
    not all(shutil.which(tool) for tool in ("bash", "git", "curl", "sqlite3", "flock")),
    reason="needs bash, git, curl, sqlite3 and flock",
)

RING_DECODE_STATE = (
    "CREATE TABLE ring_decode_state (serial TEXT PRIMARY KEY,"
    " collided_by_chunk TEXT NOT NULL DEFAULT '{}', undated_windows INTEGER NOT NULL DEFAULT 0,"
    " far_windows INTEGER {null} DEFAULT 0, redecode_requests INTEGER NOT NULL DEFAULT 0);")

# Shared by the fake systemctl and journalctl: the journal is "<epoch>\t<line>" lines; the running process's
# lines wait in `pending` until the journal is read or the process is stopped, and are stamped then.
JOURNAL = r'''
def journal(stamp, line):
    with open(state + "/journal", "a") as f:
        f.write("%.6f\t%s\n" % (stamp, line))


def flush():
    path = state + "/pending"
    if os.path.exists(path):
        with open(path) as f:
            lines = f.read().splitlines()
        os.remove(path)
        for line in lines:
            journal(time.time(), line)
'''

# Health values: down; up; up-after:<epoch>; up-inactive (something answers, but the unit is not active).
FAKE_SYSTEMCTL = r'''#!{python}
import json, os, sqlite3, subprocess, sys, time
state = os.environ["FAKE_STATE"]
args = sys.argv[1:]
with open(state + "/calls.log", "a") as log:
    log.write(json.dumps(["systemctl"] + args) + "\n")
if args[:1] != ["--user"] or args[-1] != "{unit}":
    sys.exit(97)
verb = args[1]
db_path = os.environ["CRACKED_OURA_DATA_DIR"] + "/oura_database.db"
MIGRATOR = """
import os, sqlite3, sys, time
time.sleep(4)
db = sqlite3.connect(sys.argv[1])
db.execute("UPDATE schema_meta SET value = '2' WHERE key = 'version'")
db.commit()
db.close()
os.remove(sys.argv[2] + "/migrator.running")
"""


{journal}

def health(value):
    with open(state + "/health", "w") as f:
        f.write(value)


if verb == "show":
    if args[2:5] != ["-p", "WorkingDirectory", "--value"]:
        sys.exit(98)
    path = state + "/workdir"
    print(open(path).read().strip() if os.path.exists(path) else os.environ["FAKE_CHECKOUT"])
    sys.exit(0)
if verb in ("restart", "stop"):
    flush()
if verb == "restart":
    # The old process's last lines are written while restart runs, before it returns.
    if os.path.exists(state + "/noisy-shutdown"):
        journal(time.time(), "[ERROR] API: Could not finish a request while shutting down")
    time.sleep(0.1)
    with open(os.environ["FAKE_CHECKOUT"] + "/behaviour") as f:
        behaviour = f.read().strip()
    if behaviour == "migrate-down":
        db = sqlite3.connect(db_path)
        db.execute("UPDATE schema_meta SET value = '2' WHERE key = 'version'")
        db.commit()
        db.close()
    if behaviour == "schema-nullable":
        db = sqlite3.connect(db_path)
        db.executescript("DROP TABLE ring_decode_state; " + {table!r}.replace("{null}", ""))
        db.close()
    if behaviour == "corrupt-down":
        with open(db_path, "wb") as f:
            f.write(b"not a database " * 100)
    if behaviour == "migrate-late":
        open(state + "/migrator.running", "w").close()
        subprocess.Popen([sys.executable, "-c", MIGRATOR, db_path, state], stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    # The new process logs after restart returned: its lines are stamped when the journal is next touched.
    with open(state + "/pending", "a") as f:
        f.write("[INFO] API: Schema v1 (was 1): 0 table(s), 0 column(s), 0 index(es) added.\n")
        if behaviour.startswith("journal:"):
            f.write(behaviour[len("journal:"):] + "\n")
    if behaviour == "slow":
        health("up-after:%f" % (time.time() + 2))
    elif behaviour == "inactive":
        health("up-inactive")
    elif behaviour in ("ok", "npm-fails", "journal-unreadable", "schema-nullable") or behaviour.startswith("journal:"):
        health("up")
    else:
        health("down")
    sys.exit(0)
if verb == "stop":
    # Like a real stop, it returns when the process has exited: a migration under way has finished.
    deadline = time.time() + 15
    while os.path.exists(state + "/migrator.running") and time.time() < deadline:
        time.sleep(0.05)
    health("down")
    sys.exit(0)
if verb == "is-active":
    with open(state + "/health") as f:
        sys.exit(3 if f.read() in ("down", "up-inactive") else 0)
sys.exit(98)
'''

FAKE_JOURNALCTL = r'''#!{python}
import json, os, re, sys, time
state = os.environ["FAKE_STATE"]
args = sys.argv[1:]
{journal}
with open(state + "/calls.log", "a") as log:
    log.write(json.dumps(["journalctl"] + args) + "\n")
if "--user" not in args or args[args.index("-u") + 1] != "{unit}":
    sys.exit(97)
with open(os.environ["FAKE_CHECKOUT"] + "/behaviour") as f:
    if f.read().strip() == "journal-unreadable":
        sys.exit("Failed to open the journal")
flush()
since = args[args.index("--since") + 1] if "--since" in args else "@0"
minutes = re.fullmatch(r"-(\d+) ?min", since)
if since.startswith("@"):
    start = float(since[1:])
elif minutes:
    start = time.time() - 60 * int(minutes.group(1))
else:
    sys.exit("unknown --since " + since)
with open(state + "/journal") as f:
    for line in f:
        stamp, text = line.rstrip("\n").split("\t", 1)
        if float(stamp) >= start:
            print(text)
'''

# uv, npm and the venv's python: record the call; `npm ci` fails for a commit whose behaviour is npm-fails (or
# for every commit with state/npm-always-fails); `npm run build:web` writes frontend/dist; the venv's python
# has pip only when its pyvenv.cfg names no uv.
FAKE_TOOL = r'''#!{python}
import json, os, sys
name = os.path.basename(sys.argv[0])
args = sys.argv[1:]
state = os.environ["FAKE_STATE"]
with open(state + "/calls.log", "a") as log:
    log.write(json.dumps([name] + args + ["@" + os.getcwd()]) + "\n")
if name == "python" and args[:2] == ["-m", "pip"]:
    with open(os.path.join(os.path.dirname(sys.argv[0]), "..", "pyvenv.cfg")) as f:
        if "uv = " in f.read():
            sys.exit("No module named pip")
if name == "npm" and args[:1] == ["ci"]:
    with open("../behaviour") as f:
        if f.read().strip() == "npm-fails" or os.path.exists(state + "/npm-always-fails"):
            sys.exit("npm ERR! code ERESOLVE")
if name == "npm" and args == ["run", "build:web"]:
    os.makedirs("dist", exist_ok=True)
    with open("dist/index.html", "w") as f:
        f.write("built")
'''

FAKE_BACKUP = r'''#!/usr/bin/env bash
set -eu
case $CRACKED_OURA_DATA_DIR in "$FAKE_SANDBOX"/*) ;; *) exit 97 ;; esac
printf '["backup-data.sh", "%s"]\n' "${1-}" >> "$FAKE_STATE/calls.log"
if [ "${1-}" = --check ]; then
    [ ! -e "$FAKE_STATE/check-fails" ] || { echo "backup-data: refused: no backup.conf" >&2; exit 2; }
    echo "backup-data: ok: data directory $CRACKED_OURA_DATA_DIR"
    exit 0
fi
n=$(find "$FAKE_SANDBOX/backups" -type f | wc -l)
archive=$FAKE_SANDBOX/backups/cracked-oura-2026121${n}T000000Z.tar.gpg
echo cipher > "$archive"
echo "backup-data: wrote $archive (7 bytes: oura_database.db)"
'''

# A git whose pull fast-forwards, then fails with a changed file: a pull cut off half way.
HALF_PULL_GIT = r'''#!/bin/sh
case " $* " in
*" pull "*) "{git}" "$@"; echo half >> "$FAKE_CHECKOUT/behaviour"; exit 1 ;;
esac
exec "{git}" "$@"
'''


class _Health(http.server.BaseHTTPRequestHandler):
    state: Path

    def do_GET(self):  # noqa: N802 - the name http.server calls
        health = self.state / "health"
        value = health.read_text() if health.exists() else "down"
        up = value in ("up", "up-inactive") or (value.startswith("up-after:") and time.time() >= float(value[9:]))
        up = up and self.path == "/api/health"
        body = b'{"ok":true}' if up else b"{}"
        self.send_response(200 if up else 503)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def _listen_in_range() -> http.server.HTTPServer:
    """A health listener of this test on a free port in 28100-28999 (the range this work package may use)."""
    for port in random.sample(range(28100, 29000), 900):
        try:
            return http.server.HTTPServer(("127.0.0.1", port), _Health)
        except OSError:
            continue
    pytest.skip("no free port in 28100-28999")


def _git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", *args], cwd=cwd,
                          check=True, capture_output=True, text=True).stdout.strip()


def _executable(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(0o755)


def _make_db(db: Path) -> None:
    conn = sqlite3.connect(db)
    conn.executescript(RING_DECODE_STATE.replace("{null}", "NOT NULL") +
                       "CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT);"
                       "INSERT INTO schema_meta VALUES ('version', '1');")
    conn.commit()
    conn.close()
    db.chmod(0o600)


class Server:
    """The scratch origin, the server's checkout (`srv`), its data directory and the fakes."""

    def __init__(self, base: Path, uv: bool):
        self.base = base
        self.origin, self.dev, self.srv = base / "origin.git", base / "dev", base / "srv"
        self.data, self.state, self.bin = base / "data", base / "state", base / "bin"
        for d in (self.data, self.state, self.bin, base / "home", base / "backups"):
            d.mkdir(mode=0o700)
        _make_db(self.data / "oura_database.db")
        (self.state / "health").write_text("up")
        # A line of an earlier day: only lines since the restart are scanned.
        (self.state / "journal").write_text(f"{time.time() - 3600:.6f}\t[ERROR] Sync: Could not reach the ring\n")
        python = sys.executable
        _executable(self.bin / "systemctl", FAKE_SYSTEMCTL.replace("{python}", python).replace("{unit}", UNIT)
                    .replace("{table!r}", repr(RING_DECODE_STATE)).replace("{journal}", JOURNAL))
        _executable(self.bin / "journalctl", FAKE_JOURNALCTL.replace("{python}", python).replace("{unit}", UNIT)
                    .replace("{journal}", JOURNAL))
        for tool in ("uv", "npm"):
            _executable(self.bin / tool, FAKE_TOOL.replace("{python}", python))

        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(self.origin)], check=True)
        subprocess.run(["git", "clone", "-q", str(self.origin), str(self.dev)], check=True, capture_output=True)
        _executable(self.dev / "deploy" / "update.sh", SCRIPT.read_text())
        _executable(self.dev / "deploy" / "backup-data.sh", FAKE_BACKUP)
        (self.dev / "backend").mkdir()
        (self.dev / "backend" / "requirements.txt").write_text("fastapi\n")
        (self.dev / "frontend").mkdir()
        (self.dev / "frontend" / "package.json").write_text('{"name": "f"}\n')
        (self.dev / ".gitignore").write_text("venv/\nnode_modules/\ndist/\n")
        self.old = self.commit("ok", "first")
        subprocess.run(["git", "clone", "-q", str(self.origin), str(self.srv)], check=True, capture_output=True)
        _git(self.srv, "update-ref", DEPLOYED, self.old)  # what an earlier update.sh deployed
        venv = self.srv / "backend" / "venv"
        _executable(venv / "bin" / "python", FAKE_TOOL.replace("{python}", python))
        (venv / "pyvenv.cfg").write_text("home = /usr/bin\n" + ("uv = 0.5.0\n" if uv else "") + "version_info = 3.12\n")
        self.marker = self.srv / ".git" / "cracked-oura-update.stopped"

        self.health = _listen_in_range()
        self.health.RequestHandlerClass = type("H", (_Health,), {"state": self.state})
        threading.Thread(target=self.health.serve_forever, daemon=True).start()

    def commit(self, behaviour: str, message: str) -> str:
        """A commit on origin's main whose service does `behaviour` when started."""
        (self.dev / "behaviour").write_text(behaviour + "\n")
        (self.dev / "message").write_text(message + "\n")
        _git(self.dev, "add", "-A")
        _git(self.dev, "commit", "-q", "-m", message)
        _git(self.dev, "push", "-q", "origin", "HEAD:main")
        return _git(self.dev, "rev-parse", "HEAD")

    def run(self, *args: str, wait_s: int = 5) -> subprocess.CompletedProcess:
        (self.state / "calls.log").write_text("")
        env = {
            "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "HOME": str(self.base / "home"),
            "TMPDIR": str(self.base),
            "LANG": "C.UTF-8",
            # A real systemctl --user could not reach a user manager with these, should one ever run.
            "XDG_RUNTIME_DIR": str(self.base / "no-runtime"),
            "DBUS_SESSION_BUS_ADDRESS": f"unix:path={self.base}/no-bus",
            "GIT_CONFIG_NOSYSTEM": "1",
            "CRACKED_OURA_DATA_DIR": str(self.data),
            "CRACKED_OURA_UNIT": UNIT,
            "CRACKED_OURA_PORT": str(self.health.server_address[1]),
            "UPDATE_HEALTH_WAIT_S": str(wait_s),
            "FAKE_STATE": str(self.state),
            "FAKE_SANDBOX": str(self.base),
            "FAKE_CHECKOUT": str(self.srv),
        }
        return subprocess.run(["bash", str(self.srv / "deploy" / "update.sh"), *args], env=env, capture_output=True,
                              text=True, timeout=120)

    def calls(self) -> list:
        return [json.loads(line) for line in (self.state / "calls.log").read_text().splitlines()]

    def head(self) -> str:
        return _git(self.srv, "rev-parse", "HEAD")

    def deployed(self) -> str:
        return _git(self.srv, "rev-parse", "-q", "--verify", DEPLOYED)

    def branch(self) -> str:
        """The branch checked out, or "" when HEAD is detached."""
        result = subprocess.run(["git", "symbolic-ref", "-q", "--short", "HEAD"], cwd=self.srv, capture_output=True,
                                text=True)
        return result.stdout.strip()

    def schema_version(self) -> str:
        conn = sqlite3.connect(self.data / "oura_database.db")
        try:
            return conn.execute("SELECT value FROM schema_meta WHERE key = 'version'").fetchone()[0]
        finally:
            conn.close()

    def archives(self) -> list:
        return sorted((self.base / "backups").iterdir())

    def close(self):
        self.health.shutdown()
        self.health.server_close()


@pytest.fixture
def server(tmp_path):
    s = Server(tmp_path, uv=False)
    yield s
    s.close()


@pytest.fixture
def uv_server(tmp_path):
    s = Server(tmp_path, uv=True)
    yield s
    s.close()


def _names(calls: list) -> list:
    """Each call as one line: the tool and its arguments, without the working directory."""
    return [" ".join(a for a in c if not a.startswith("@")) for c in calls]


SHOW = f"systemctl --user show -p WorkingDirectory --value {UNIT}"
RESTART = f"systemctl --user restart {UNIT}"
STOP = f"systemctl --user stop {UNIT}"


def test_happy_path_updates_backs_up_restarts_and_prints_the_summary(server):
    new = server.commit("ok", "second")
    result = server.run()
    assert result.returncode == 0, result.stdout + result.stderr
    assert server.head() == new and server.branch() == "main"
    assert server.deployed() == new
    out = result.stdout
    assert f"done: {server.old[:7]}" in out and f"→ {new[:7]}" in out
    archive = server.archives()
    assert len(archive) == 1 and f"backup: {archive[0]}" in out
    assert "health: OK" in out
    calls = server.calls()
    names = _names(calls)
    # Steps in the order of docs/setup.md section 7.1, once each.
    req = server.srv / "backend" / "requirements.txt"
    order = [SHOW, "python -m pip --version", "backup-data.sh --check", f"python -m pip install -r {req}",
             "npm ci --legacy-peer-deps", "npm run build:web", "backup-data.sh ", RESTART,
             f"systemctl --user is-active --quiet {UNIT}"]
    assert [n for n in names if n in order] == order, names
    assert names.index(order[-1]) < max(i for i, n in enumerate(names) if n.startswith("journalctl --user -u"))
    assert STOP not in names
    assert not [c for c in calls if c[0] == "uv"]
    npm = [c for c in calls if c[0] == "npm"]
    assert npm == [["npm", "ci", "--legacy-peer-deps", "@" + str(server.srv / "frontend")],
                   ["npm", "run", "build:web", "@" + str(server.srv / "frontend")]]
    journal = next(c for c in calls if c[0] == "journalctl")
    assert journal[journal.index("--since") + 1].startswith("@")
    assert not list(server.base.glob("cracked-oura-update.*")), "the log of a successful update is removed"


def test_a_venv_made_by_uv_is_updated_with_uv_pip(uv_server):
    uv_server.commit("ok", "second")
    result = uv_server.run()
    assert result.returncode == 0, result.stdout + result.stderr
    calls = uv_server.calls()
    uv = [c for c in calls if c[0] == "uv"]
    venv_python = str(uv_server.srv / "backend" / "venv" / "bin" / "python")
    assert [c[:7] for c in uv] == [["uv", "pip", "install", "--python", venv_python, "-r",
                                    str(uv_server.srv / "backend" / "requirements.txt")]]
    assert not [c for c in calls if c[0] == "python" and c[1:3] == ["-m", "pip"]]


def test_nothing_new_means_no_rebuild_and_no_restart(server):
    result = server.run()
    assert result.returncode == 0, result.stdout + result.stderr
    assert f"{server.old[:7]} is deployed and nothing is new; nothing to do." in result.stdout
    assert _names(server.calls()) == [SHOW, "python -m pip --version", "backup-data.sh --check"]


def test_the_first_run_rebuilds_and_restarts_even_when_nothing_is_new(server):
    _git(server.srv, "update-ref", "-d", DEPLOYED)
    result = server.run()
    assert result.returncode == 0, result.stdout + result.stderr
    assert "no deployed commit is recorded yet" in result.stdout
    names = _names(server.calls())
    assert names.count(RESTART) == 1 and names.count("npm run build:web") == 1
    assert server.deployed() == server.old


def test_a_first_run_that_rolls_back_records_the_way_back(server):
    """Else the next run would refuse the detached HEAD the rollback left, as not the deployed commit."""
    _git(server.srv, "update-ref", "-d", DEPLOYED)
    server.commit("down", "broken")
    result = server.run(wait_s=1)
    assert result.returncode == 1 and "ROLLED BACK" in result.stderr, result.stdout + result.stderr
    assert server.deployed() == server.old


def test_a_checkout_fast_forwarded_by_hand_is_deployed(server):
    """HEAD moved without update.sh: the pull brings nothing, but the code checked out never ran."""
    new = server.commit("ok", "second")
    _git(server.srv, "pull", "-q", "--ff-only")
    result = server.run()
    assert result.returncode == 0, result.stdout + result.stderr
    assert f"done: {server.old[:7]} → {new[:7]}" in result.stdout
    assert _names(server.calls()).count(RESTART) == 1
    assert server.deployed() == new


def test_health_up_after_two_seconds_is_waited_for(server):
    new = server.commit("slow", "starts slowly")
    result = server.run(wait_s=10)
    assert result.returncode == 0, result.stdout + result.stderr
    assert server.deployed() == new


def test_health_that_never_answers_rolls_back_to_the_deployed_commit(server):
    new = server.commit("down", "broken")
    result = server.run(wait_s=2)
    assert result.returncode == 1, result.stdout + result.stderr
    err = result.stderr
    assert server.head() == server.old and server.branch() == ""  # detached on the deployed commit
    assert _git(server.srv, "rev-parse", "refs/heads/main") == new, "the branch stays where the pull put it"
    assert server.deployed() == server.old
    assert "did not answer within 2s" in err
    assert "ROLLED BACK" in err and server.old[:7] in err
    assert "Once a fix is pushed, run deploy/update.sh again." in err
    assert "checkout main" not in err
    names = _names(server.calls())
    assert names.count(RESTART) == 2  # the new commit, then the deployed one
    first, second = (i for i, n in enumerate(names) if n == RESTART)
    stops = [i for i, n in enumerate(names) if n == STOP]
    assert len(stops) == 1 and first < stops[0] < second  # the failing new code is stopped before going back
    assert names.count("npm ci --legacy-peer-deps") == 2 and names.count("npm run build:web") == 2
    assert (server.state / "health").read_text() == "up"
    assert not server.marker.exists()

    # The next run, once a fix is pushed, goes back to the branch itself and deploys the fix.
    fix = server.commit("ok", "fix")
    again = server.run()
    assert again.returncode == 0, again.stdout + again.stderr
    assert "back to main" in again.stdout
    assert server.head() == fix and server.branch() == "main"
    assert server.deployed() == fix
    assert f"done: {server.old[:7]} → {fix[:7]}" in again.stdout


@pytest.mark.parametrize("line", [
    "[ERROR] Sync: the sync loop stopped",
    "Traceback (most recent call last):",
    "[WARNING] Ring: Could not open the key file",
    "[WARNING] API: Cannot add a NOT NULL column with default value NULL",
])
def test_each_journal_pattern_rolls_back(server, line):
    server.commit("journal:" + line, "logs it")
    result = server.run()
    assert result.returncode == 1, result.stdout + result.stderr
    assert line in result.stderr
    assert "ROLLED BACK" in result.stderr
    assert server.head() == server.old and server.deployed() == server.old


def test_the_old_process_shutdown_lines_are_not_scanned(server):
    """The journal is read from the moment the restart returned: the old process's last lines come before."""
    (server.state / "noisy-shutdown").write_text("")
    new = server.commit("ok", "second")
    result = server.run()
    assert result.returncode == 0, result.stdout + result.stderr
    assert "while shutting down" in (server.state / "journal").read_text()
    assert server.deployed() == new


def test_a_journal_that_cannot_be_read_rolls_back(server):
    server.commit("journal-unreadable", "journal unreadable")
    result = server.run()
    assert result.returncode == 1, result.stdout + result.stderr
    assert "its journal could not be read" in result.stderr and "ROLLED BACK" in result.stderr


def test_a_unit_that_is_not_active_rolls_back(server):
    server.commit("inactive", "something else answers")
    result = server.run()
    assert result.returncode == 1, result.stdout + result.stderr
    assert f"{UNIT} is not active after the restart" in result.stderr and "ROLLED BACK" in result.stderr


def test_an_npm_ci_failure_rolls_back(server):
    new = server.commit("npm-fails", "breaks npm ci")
    result = server.run()
    assert result.returncode == 1, result.stdout + result.stderr
    assert f"the rebuild of {new[:7]} failed (npm ci)" in result.stderr
    assert "ROLLED BACK" in result.stderr
    assert server.head() == server.old and server.deployed() == server.old
    names = _names(server.calls())
    assert "npm run build:web" in names and names.count(RESTART) == 1  # the deployed commit's, only
    assert STOP not in names


def test_a_failed_rollback_stops_with_the_marker_and_says_why(server):
    new = server.commit("ok", "second")
    (server.state / "npm-always-fails").write_text("")
    result = server.run()
    assert result.returncode == 3, result.stdout + result.stderr
    err = result.stderr
    old = server.old[:7]
    assert f"FAILED: the rebuild of {new[:7]} failed (npm ci)" in err
    assert f"THE ROLLBACK FAILED TOO: the rebuild of {old} failed (npm ci)" in err
    assert f"the service was not restarted and still runs {old}." in err and "may be down" not in err
    assert err.index("Do nothing else: send this output and ask.") < err.index("docs/setup.md section 7.1")
    assert RESTART not in _names(server.calls())
    text = server.marker.read_text()
    assert "the rollback failed" in text and server.old in text and new in text


def test_a_rollback_whose_checks_fail_says_the_service_may_be_down(server):
    """The new code makes a column nullable: the schema query fails, after the rollback's restart as well."""
    server.commit("schema-nullable", "makes a column nullable")
    result = server.run()
    assert result.returncode == 3, result.stdout + result.stderr
    err = result.stderr
    assert "did not print four lines with |1|" in err and "far_windows|0|0" in err
    assert "THE ROLLBACK FAILED TOO: the ring_decode_state schema query did not print" in err
    assert f"the service may be down: it was restarted on {server.old[:7]}" in err
    assert err.index("Do nothing else: send this output and ask.") < err.index("docs/setup.md section 7.1")
    assert server.marker.exists()


def test_a_migration_that_ran_stops_without_a_rollback_and_later_runs_refuse(server):
    new = server.commit("migrate-down", "migrates and breaks")
    result = server.run(wait_s=2)
    assert result.returncode == 3, result.stdout + result.stderr
    assert server.head() == new
    assert server.schema_version() == "2"
    err = result.stderr
    assert "STOPPED WITHOUT A ROLLBACK" in err and "from 1 to 2" in err
    assert f"The service is stopped (systemctl --user stop {UNIT})" in err
    archive = server.archives()
    assert len(archive) == 1 and str(archive[0]) in err
    assert "Do nothing else: send this output and ask." in err
    steps = ["stop the service", f"check out {server.old[:7]} and rebuild it (docs/setup.md section 7.1",
             "restore that backup (docs/disaster-restore.md)", "start the service (systemctl --user start"]
    assert [err.index(s) for s in steps] == sorted(err.index(s) for s in steps)
    assert "Restoring first would start the NEW code on the restored database." in err
    assert "ROLLED BACK" not in err
    names = _names(server.calls())
    assert names.count(RESTART) == 1 and names.index(RESTART) < names.index(STOP)
    assert server.deployed() == server.old
    text = server.marker.read_text()
    assert server.old in text and new in text and str(archive[0]) in text

    again = server.run()
    assert again.returncode == 2, again.stdout + again.stderr
    assert text in again.stderr
    assert f"Send this output and ask. Remove it only when asked: rm {server.marker}" in again.stderr
    assert server.calls() == []


def test_a_migration_that_finishes_after_the_health_wait_is_seen(server):
    """The version is read once the service is stopped: a migration still running then has finished."""
    new = server.commit("migrate-late", "migrates slowly and never answers")
    result = server.run(wait_s=1)
    assert result.returncode == 3, result.stdout + result.stderr
    assert "from 1 to 2" in result.stderr
    assert server.head() == new and server.schema_version() == "2"


@pytest.mark.parametrize("when", ["after", "before-and-after"])
def test_an_unreadable_schema_version_stops_without_a_rollback(server, when):
    new = server.commit("corrupt-down" if when == "after" else "down", "the database cannot be read")
    if when == "before-and-after":
        (server.data / "oura_database.db").chmod(0)
    result = server.run(wait_s=1)
    assert result.returncode == 3, result.stdout + result.stderr
    assert "STOPPED WITHOUT A ROLLBACK: the schema version cannot be read now" in result.stderr
    assert "ROLLED BACK" not in result.stderr and "ROLLBACK FAILED" not in result.stderr
    assert server.head() == new and server.marker.exists()


def test_a_failed_pull_changes_nothing(server):
    # origin's main is rewritten: the checkout cannot fast-forward.
    _git(server.dev, "commit", "--amend", "-q", "-m", "rewritten")
    _git(server.dev, "push", "-q", "-f", "origin", "HEAD:main")
    result = server.run()
    assert result.returncode == 1, result.stdout + result.stderr
    assert "git pull --ff-only failed (see the log). Nothing was rebuilt or restarted" in result.stderr
    assert "half-updated" not in result.stderr
    assert server.head() == server.old
    assert RESTART not in _names(server.calls())


def test_a_pull_that_fails_half_way_says_how_to_put_the_checkout_back(server):
    server.commit("ok", "second")
    _executable(server.bin / "git", HALF_PULL_GIT.replace("{git}", shutil.which("git")))
    result = server.run()
    assert result.returncode == 1, result.stdout + result.stderr
    assert "half-updated" in result.stderr and "Nothing changed" not in result.stderr
    assert f"git -C {server.srv} reset --hard {server.old}" in result.stderr
    assert RESTART not in _names(server.calls())


@pytest.mark.parametrize("change", ["modified", "untracked"])
def test_a_dirty_checkout_is_refused_before_anything_changes(server, change):
    server.commit("ok", "second")
    if change == "modified":
        (server.srv / "behaviour").write_text("edited by hand\n")
    else:
        (server.srv / "notes.txt").write_text("x\n")
    result = server.run()
    assert result.returncode == 2, result.stdout + result.stderr
    assert "has changes" in result.stderr
    assert server.head() == server.old
    assert _names(server.calls()) == [SHOW]


@pytest.mark.parametrize("where", ["elsewhere", "no-branch"])
def test_a_detached_head_is_refused_unless_a_rollback_left_it(server, where):
    if where == "elsewhere":
        at = server.commit("ok", "second")
        _git(server.srv, "fetch", "-q")
        _git(server.srv, "checkout", "-q", "--detach", "origin/main")
        expected = "which is not the deployed commit"
    else:  # at the deployed commit, but no rollback recorded a branch
        at = server.old
        _git(server.srv, "checkout", "-q", "--detach", "HEAD")
        expected = "no branch is recorded to go back to"
    result = server.run()
    assert result.returncode == 2, result.stdout + result.stderr
    assert expected in result.stderr and "Send this output and ask." in result.stderr
    assert server.head() == at
    assert _names(server.calls()) == [SHOW]


def test_a_failing_backup_check_refuses_before_the_pull(server):
    server.commit("ok", "second")
    (server.state / "check-fails").write_text("")
    result = server.run()
    assert result.returncode == 2, result.stdout + result.stderr
    assert "backup-data.sh --check failed" in result.stderr
    assert server.head() == server.old
    assert not [c for c in server.calls() if c[0] in ("npm", "journalctl")]
    assert RESTART not in _names(server.calls())


def test_arguments_are_refused(server):
    result = server.run("--help")
    assert result.returncode == 2, result.stdout + result.stderr
    assert "update.sh takes no arguments; see its header." in result.stderr
    assert server.calls() == []


def test_root_is_refused(server):
    _executable(server.bin / "id", "#!/bin/sh\necho 0\n")
    result = server.run()
    assert result.returncode == 2, result.stdout + result.stderr
    assert "without sudo" in result.stderr
    assert server.calls() == []


def test_a_second_update_is_refused_while_one_runs(server):
    server.commit("ok", "second")
    with open(server.srv / ".git" / "cracked-oura-update.lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        result = server.run()
    assert result.returncode == 2, result.stdout + result.stderr
    assert "another update.sh is running." in result.stderr
    assert server.head() == server.old and server.calls() == []


@pytest.mark.parametrize("workdir", ["elsewhere", "a link to the checkout"])
def test_the_units_working_directory_must_be_this_checkout(server, workdir):
    if workdir == "elsewhere":
        (server.state / "workdir").write_text(str(server.dev))
    else:
        (server.base / "link").symlink_to(server.srv)
        (server.state / "workdir").write_text(str(server.base / "link"))
    result = server.run()
    if workdir == "elsewhere":
        assert result.returncode == 2, result.stdout + result.stderr
        assert f"its WorkingDirectory is '{server.dev}'" in result.stderr
        assert _names(server.calls()) == [SHOW]
    else:
        assert result.returncode == 0, result.stdout + result.stderr
        assert "nothing to do" in result.stdout
