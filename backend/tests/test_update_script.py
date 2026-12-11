"""
deploy/update.sh end to end, on a scratch checkout (WP-UPD).

Each test makes, under pytest's tmp_path: a bare "origin" repository; a clone of it standing in for the
server's checkout, holding a copy of update.sh and a fake deploy/backup-data.sh; a scratch data directory with
a small database (the ring_decode_state columns of step 0 and schema_meta); and a bin directory first on PATH
with a fake systemctl, journalctl, uv and npm. The fake systemctl refuses every unit but the scratch one. Its
`restart` reads the file `behaviour` of the commit checked out at that moment, so a commit can stand for code
that comes up, never answers, logs an ERROR or migrates the schema and then fails. /api/health is a real HTTP
listener of this test on a port in 28100-28999. It answers 200 only while the fake service is up.
No real unit, data directory, port or backup destination is touched.
"""
import http.server
import json
import os
import random
import shutil
import sqlite3
import subprocess
import sys
import threading
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "deploy" / "update.sh"
UNIT = "wp-ops-test-unit"

pytestmark = pytest.mark.skipif(
    not all(shutil.which(tool) for tool in ("bash", "git", "curl", "sqlite3")),
    reason="needs bash, git, curl and sqlite3",
)

FAKE_SYSTEMCTL = r'''#!{python}
import json, os, sqlite3, sys
state = os.environ["FAKE_STATE"]
args = sys.argv[1:]
with open(state + "/calls.log", "a") as log:
    log.write(json.dumps(["systemctl"] + args) + "\n")
if args[:1] != ["--user"] or args[-1] != "{unit}":
    sys.exit(97)
verb = args[1]
if verb == "restart":
    with open(os.environ["FAKE_CHECKOUT"] + "/behaviour") as f:
        behaviour = f.read().strip()
    db = sqlite3.connect(os.environ["CRACKED_OURA_DATA_DIR"] + "/oura_database.db")
    if behaviour == "migrate-down":
        db.execute("UPDATE schema_meta SET value = '2' WHERE key = 'version'")
    db.commit()
    db.close()
    with open(state + "/health", "w") as f:
        f.write("up" if behaviour in ("ok", "journal-error") else "down")
    with open(state + "/journal", "w") as f:
        f.write("2026-12-11 [INFO] API: Schema v1 (was 1): 0 table(s), 0 column(s), 0 index(es) added.\n")
        if behaviour == "journal-error":
            f.write("2026-12-11 [ERROR] Sync: Could not start the sync loop\n")
    sys.exit(0)
if verb == "is-active":
    with open(state + "/health") as f:
        sys.exit(0 if f.read() == "up" else 3)
sys.exit(98)
'''

FAKE_JOURNALCTL = r'''#!{python}
import json, os, sys
state = os.environ["FAKE_STATE"]
args = sys.argv[1:]
with open(state + "/calls.log", "a") as log:
    log.write(json.dumps(["journalctl"] + args) + "\n")
if "--user" not in args or args[args.index("-u") + 1] != "{unit}":
    sys.exit(97)
with open(state + "/journal") as f:
    sys.stdout.write(f.read())
'''

# uv, npm and the venv's python: record the call; `npm run build:web` writes frontend/dist; the venv's python
# has pip only when its pyvenv.cfg names no uv.
FAKE_TOOL = r'''#!{python}
import json, os, sys
name = os.path.basename(sys.argv[0])
args = sys.argv[1:]
with open(os.environ["FAKE_STATE"] + "/calls.log", "a") as log:
    log.write(json.dumps([name] + args + ["@" + os.getcwd()]) + "\n")
if name == "python" and args[:2] == ["-m", "pip"]:
    with open(os.path.join(os.path.dirname(sys.argv[0]), "..", "pyvenv.cfg")) as f:
        if "uv = " in f.read():
            sys.exit("No module named pip")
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


class _Health(http.server.BaseHTTPRequestHandler):
    state: Path

    def do_GET(self):  # noqa: N802 - the name http.server calls
        health = self.state / "health"
        up = self.path == "/api/health" and health.exists() and health.read_text() == "up"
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
    conn.executescript(
        "CREATE TABLE ring_decode_state (serial TEXT PRIMARY KEY,"
        " collided_by_chunk TEXT NOT NULL DEFAULT '{}', undated_windows INTEGER NOT NULL DEFAULT 0,"
        " far_windows INTEGER NOT NULL DEFAULT 0, redecode_requests INTEGER NOT NULL DEFAULT 0);"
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
        (self.state / "journal").write_text("")
        python = sys.executable
        _executable(self.bin / "systemctl", FAKE_SYSTEMCTL.replace("{python}", python).replace("{unit}", UNIT))
        _executable(self.bin / "journalctl", FAKE_JOURNALCTL.replace("{python}", python).replace("{unit}", UNIT))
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
        venv = self.srv / "backend" / "venv"
        _executable(venv / "bin" / "python", FAKE_TOOL.replace("{python}", python))
        (venv / "pyvenv.cfg").write_text("home = /usr/bin\n" + ("uv = 0.5.0\n" if uv else "") + "version_info = 3.12\n")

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

    def run(self, wait_s: int = 5) -> subprocess.CompletedProcess:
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
        return subprocess.run(["bash", str(self.srv / "deploy" / "update.sh")], env=env, capture_output=True,
                              text=True, timeout=120)

    def calls(self) -> list:
        return [json.loads(line) for line in (self.state / "calls.log").read_text().splitlines()]

    def head(self) -> str:
        return _git(self.srv, "rev-parse", "HEAD")

    def schema_version(self) -> str:
        conn = sqlite3.connect(self.data / "oura_database.db")
        try:
            return conn.execute("SELECT value FROM schema_meta WHERE key = 'version'").fetchone()[0]
        finally:
            conn.close()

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


def test_happy_path_updates_backs_up_restarts_and_prints_the_summary(server):
    new = server.commit("ok", "second")
    result = server.run()
    assert result.returncode == 0, result.stdout + result.stderr
    assert server.head() == new
    out = result.stdout
    assert f"done: {server.old[:7]}" in out and f"→ {new[:7]}" in out
    archive = sorted((server.base / "backups").iterdir())
    assert len(archive) == 1 and f"backup: {archive[0]}" in out
    assert "health: OK" in out
    calls = server.calls()
    names = _names(calls)
    # Steps in the order of docs/ring-live-setup.md 1 to 3, once each.
    req = server.srv / "backend" / "requirements.txt"
    order = ["python -m pip --version", "backup-data.sh --check", f"python -m pip install -r {req}",
             "npm ci --legacy-peer-deps", "npm run build:web", "backup-data.sh ", f"systemctl --user restart {UNIT}",
             f"systemctl --user is-active --quiet {UNIT}"]
    assert [n for n in names if n in order] == order, names
    assert names.index(order[-1]) < max(i for i, n in enumerate(names) if n.startswith("journalctl --user -u"))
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


def test_health_that_never_answers_rolls_back_to_the_noted_commit(server):
    new = server.commit("down", "broken")
    result = server.run(wait_s=2)
    assert result.returncode == 1, result.stdout + result.stderr
    assert server.head() == server.old
    assert subprocess.run(["git", "symbolic-ref", "-q", "HEAD"], cwd=server.srv).returncode == 1  # detached
    assert "did not answer within 2s" in result.stderr
    assert "ROLLED BACK" in result.stderr and server.old[:7] in result.stderr
    assert "git -C" in result.stderr and "checkout main" in result.stderr
    names = _names(server.calls())
    assert names.count(f"systemctl --user restart {UNIT}") == 2  # the new commit, then the noted one
    assert names.count("npm ci --legacy-peer-deps") == 2 and names.count("npm run build:web") == 2
    assert (server.state / "health").read_text() == "up"
    assert new != server.old
    # Detached on the old commit: the next update.sh refuses until the owner goes back to the branch.
    again = server.run()
    assert again.returncode == 2 and "not on a branch" in again.stderr


def test_an_error_in_the_journal_rolls_back(server):
    server.commit("journal-error", "logs an error")
    result = server.run()
    assert result.returncode == 1, result.stdout + result.stderr
    assert "Could not start the sync loop" in result.stderr
    assert "ROLLED BACK" in result.stderr
    assert server.head() == server.old


def test_a_migration_that_ran_stops_without_a_rollback(server):
    new = server.commit("migrate-down", "migrates and breaks")
    result = server.run(wait_s=2)
    assert result.returncode == 3, result.stdout + result.stderr
    assert server.head() == new
    assert server.schema_version() == "2"
    err = result.stderr
    assert "STOPPED WITHOUT A ROLLBACK" in err and "from 1 to 2" in err
    archive = sorted((server.base / "backups").iterdir())
    assert len(archive) == 1 and str(archive[0]) in err
    assert "docs/backup.md" in err and "Restore onto the server" in err
    assert "ROLLED BACK" not in err
    assert _names(server.calls()).count(f"systemctl --user restart {UNIT}") == 1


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
    assert server.calls() == []


def test_nothing_new_means_no_rebuild_and_no_restart(server):
    result = server.run()
    assert result.returncode == 0, result.stdout + result.stderr
    assert "already up to date" in result.stdout
    assert _names(server.calls()) == ["python -m pip --version", "backup-data.sh --check"]


def test_a_failing_backup_check_refuses_before_the_pull(server):
    server.commit("ok", "second")
    (server.state / "check-fails").write_text("")
    result = server.run()
    assert result.returncode == 2, result.stdout + result.stderr
    assert "backup-data.sh --check failed" in result.stderr
    assert server.head() == server.old
    assert not [c for c in server.calls() if c[0] in ("systemctl", "npm", "journalctl")]
