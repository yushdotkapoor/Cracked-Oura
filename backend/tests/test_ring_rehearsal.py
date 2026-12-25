"""
WP8, the ring rehearsal (design v3 J; amendment 1 J-1), against real servers: each one is
`python -m backend.src.api.main` in a subprocess, with its own scratch data directory, its own HOME (both under
pytest's tmp dir) and a port in 27500-27599 on 127.0.0.1. Nothing here opens the default data directory: every
subprocess gets CRACKED_OURA_DATA_DIR and HOME set explicitly.

The end-to-end test takes about two minutes: the decode loop ticks every 30 s.
"""
import errno
import fcntl
import hashlib
import http.server
import io
import json
import os
import random
import secrets
import shutil
import socket
import sqlite3
import subprocess
import sys
import threading
import time
from contextlib import closing
from pathlib import Path
from typing import Optional, Tuple

import pytest

from backend.src.devtools import ring_rehearsal as rr

REPO = Path(__file__).resolve().parents[2]
API_TOKEN = "wp8-test-launch-token"
DEVICE_TOKENS = (f"cor1_0a1b2c3d_{secrets.token_urlsafe(32)}", f"cor1_4e5f6a7b_{secrets.token_urlsafe(32)}")
PORTS = range(27500, 27600)


def _env(data_dir: Path, home: Path, **extra) -> dict:
    env = {k: v for k, v in os.environ.items() if not k.startswith("CRACKED_OURA_")}
    env.update(CRACKED_OURA_DATA_DIR=str(data_dir), HOME=str(home), **extra)
    return env


def _python(module: str, args, data_dir: Path, home: Path, **extra) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, "-m", module, *map(str, args)], cwd=REPO, env=_env(data_dir, home, **extra),
                          capture_output=True, text=True, timeout=600)


def cli(data_dir: Path, home: Path, *args) -> subprocess.CompletedProcess:
    return _python("backend.src.cli", args, data_dir, home)


def tool(data_dir: Path, home: Path, *args, api_token: str = API_TOKEN) -> subprocess.CompletedProcess:
    return _python("backend.src.devtools.ring_rehearsal", args, data_dir, home, CRACKED_OURA_API_TOKEN=api_token)


# shortcut: the UDP twin keeps only runs of this file apart; any other process can still take the TCP port before a
# server binds it, which Server.wait_up refuses loudly. Upgrade by handing the server a bound socket if that bites.
def reserve_port() -> Tuple[int, socket.socket]:
    """
    A port whose TCP port is free now, tried in random order, and the socket that reserves it until it is closed:
    the port's UDP twin, bound here. Every run of this file skips a port whose twin is bound, so runs in parallel
    never pick the same port. A process outside these runs can still take the TCP port before a server binds it;
    Server.wait_up then fails loudly.
    """
    for port in random.sample(PORTS, len(PORTS)):
        twin = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            twin.bind(("127.0.0.1", port))
            with socket.socket() as s:
                s.bind(("127.0.0.1", port))
        except OSError:
            twin.close()
            continue
        return port, twin
    raise RuntimeError("no free port in 27500-27599")


def add_device(data_dir: Path, home: Path, name: str) -> str:
    out = cli(data_dir, home, "ring", "add-device", name)
    assert out.returncode == 0, out.stderr
    return next(line for line in out.stdout.splitlines() if line.startswith("cor1_"))


class Server:
    """One real server process on a scratch data directory."""

    def __init__(self, data_dir: Path, home: Path) -> None:
        self.data_dir, self.home = data_dir, home
        self.token = secrets.token_urlsafe(32)  # this server's own launch token: how wait_up knows it is ours
        self.port, self.reservation = reserve_port()  # held across restarts, until the fixture ends
        self.url = f"http://127.0.0.1:{self.port}"
        self.log = data_dir.parent / f"{data_dir.name}-server.log"
        self.proc = None

    def start(self, wait: bool = True, prelude: str = "") -> "Server":
        """The server; `prelude` is code run first in its process (a deliberate break)."""
        command = ["-c", f"{prelude}\nimport runpy\nrunpy.run_module('backend.src.api.main', run_name='__main__')"
                   ] if prelude else ["-m", "backend.src.api.main"]
        with open(self.log, "a") as log:
            self.proc = subprocess.Popen(
                [sys.executable, *command], cwd=REPO, stdout=log, stderr=subprocess.STDOUT,
                env=_env(self.data_dir, self.home, CRACKED_OURA_PORT=str(self.port), CRACKED_OURA_API_TOKEN=self.token))
        if wait:
            self.wait_up()
        return self

    def wait_up(self) -> None:
        """
        Up and ours. The port was free when it was picked, but another process may have bound it before this server
        did; this server then cannot bind it. So the answer must accept this server's own random token and refuse
        another, and the process must still run.
        """
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            assert self.proc.poll() is None, self.log.read_text()[-2000:]
            accepted = self._accepts(self.token)
            if accepted is not None:
                ours = accepted and self._accepts("not-" + self.token) is False and self.proc.poll() is None
                assert ours, f"port {self.port} answers, but not as this server: another process took it"
                return
            time.sleep(0.2)
        raise AssertionError("the server did not start")

    def _accepts(self, token: str) -> Optional[bool]:
        """Whether GET /api/auth/status authenticates this launch token; None while nothing answers."""
        try:
            status, body = rr.Http(self.url).call("GET", "/api/auth/status", token)
        except rr.Refused:  # a redirect, which no server of ours sends
            return False
        if status == 0:
            return None
        return status == 200 and isinstance(body, dict) and body.get("method") == "token" \
            and body.get("authenticated") is True

    def stop(self) -> None:
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            self.proc.wait(30)

    def kill(self) -> None:
        self.proc.kill()
        self.proc.wait(30)


@pytest.fixture
def servers():
    started = []

    def make(data_dir: Path, home: Path) -> Server:
        server = Server(data_dir, home)
        started.append(server)
        return server

    yield make
    for server in started:
        if server.proc and server.proc.poll() is None:
            server.proc.kill()
            server.proc.wait(30)
        server.reservation.close()


class FakeServer:
    """An HTTP server in this process on 127.0.0.1 that records every request and answers with answer(handler)."""

    def __init__(self, answer, port: Optional[int] = None) -> None:
        self.requests = []
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def _any(self) -> None:
                outer.requests.append((self.command, self.path, self.headers.get("Authorization")))
                self.rfile.read(int(self.headers.get("Content-Length") or 0))
                status, headers, body = answer(self)
                data = json.dumps(body).encode()
                self.send_response(status)
                for name, value in {**headers, "Content-Type": "application/json",
                                    "Content-Length": str(len(data))}.items():
                    self.send_header(name, value)
                self.end_headers()
                self.wfile.write(data)

            do_GET = do_POST = do_PUT = _any

            def log_message(self, *args) -> None:
                pass

        while True:  # `port`: bind exactly that one, as a foreign server does
            candidate, reservation = (port, None) if port else reserve_port()
            try:  # bound here, directly: no other process can take the port after it was picked
                self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", candidate), Handler)
                break
            except OSError as e:
                if port or e.errno != errno.EADDRINUSE:
                    raise
            finally:
                if reservation:
                    reservation.close()
        self.url = f"http://127.0.0.1:{self.httpd.server_port}"
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()


@pytest.fixture
def fakes():
    started = []

    def make(answer, port: Optional[int] = None) -> FakeServer:
        started.append(FakeServer(answer, port))
        return started[-1]

    yield make
    for fake in started:
        fake.close()


def test_a_server_whose_port_another_process_took_fails_to_start(tmp_path, servers, fakes):
    """
    A server's port is free when it is picked, not when the server binds it. A foreign server that takes it in
    between and answers 200 to anything, as a FakeServer does, makes start() fail; it is never taken for ours.
    """
    home, d = tmp_path / "home", tmp_path / "scratch"
    assert cli(d, home, "ring", "init-role", "scratch").returncode == 0
    server = servers(d, home)
    foreign = fakes(lambda h: (200, {}, {"ok": True, "authenticated": True, "method": "token", "role": "scratch"}),
                    port=server.port)
    with pytest.raises(AssertionError, match="not as this server: another process took it"):
        server.start()
    assert {request[:2] for request in foreign.requests} == {("GET", "/api/auth/status")}  # only the probe


@pytest.fixture(scope="module")
def prepared(tmp_path_factory):
    """(HOME, a prepared scratch directory, its two device tokens)."""
    root = tmp_path_factory.mktemp("prepared")
    home, d = root / "home", root / "scratch"
    assert cli(d, home, "ring", "init-role", "scratch").returncode == 0
    tokens = (add_device(d, home, "rehearsal"), add_device(d, home, "rehearsal-second"))
    out = tool(d, home, "prepare", "--data-dir", d)
    assert out.returncode == 0, out.stdout + out.stderr
    return home, d, tokens


def tree(directory: Path) -> dict:
    """Every entry under the directory: a file's sha256, a link's target, or "dir"."""
    out = {}
    for root, dirs, files in os.walk(directory):
        for name in dirs + files:
            path = Path(root, name)
            rel = str(path.relative_to(directory))
            if path.is_symlink():
                out[rel] = "-> " + os.readlink(path)
            elif path.is_file():
                out[rel] = hashlib.sha256(path.read_bytes()).hexdigest()
            else:
                out[rel] = "dir"
    return out


def fake_live(home: Path) -> Path:
    """The default data directory of this fake HOME, marked live, with a database that has a row."""
    live = home / ".local" / "share" / "CrackedOura"
    assert cli(live, home, "ring", "init-role", "live").returncode == 0
    with closing(sqlite3.connect(live / "oura_database.db")) as conn, conn:
        conn.execute("CREATE TABLE owner_data (x TEXT)")
        conn.execute("INSERT INTO owner_data VALUES ('health data')")
    return live


def ring_rows(data_dir: Path) -> dict:
    with closing(sqlite3.connect(f"file:{data_dir / 'oura_database.db'}?mode=ro", uri=True)) as conn:
        return rr.ring_rows(conn)


def all_rows(data_dir: Path) -> dict:
    with closing(sqlite3.connect(f"file:{data_dir / 'oura_database.db'}?mode=ro", uri=True)) as conn:
        return rr.all_rows(conn)


def mid_decode(data_dir: Path) -> bool:
    """A decode run has committed a chunk and not finished: ring readings exist, the last batch is not decoded."""
    with closing(sqlite3.connect(f"file:{data_dir / 'oura_database.db'}?mode=ro", uri=True, timeout=1)) as conn:
        try:
            rows = conn.execute("SELECT COUNT(*) FROM heart_rate WHERE ring_id IS NOT NULL").fetchone()[0]
            done = conn.execute("SELECT s.last_batch_pk >= (SELECT MAX(id) FROM ring_upload_batch) "
                                "FROM ring_decode_state s").fetchone()
        except sqlite3.OperationalError:  # locked for a moment by the server's commit
            return False
    return rows > 0 and done is not None and not done[0]


def upload(server: Server, synthetic, plan, tokens) -> int:
    """The plan's batches over HTTP, each 200; the newest server time."""
    http, newest = rr.Http(server.url), 0
    for planned in plan:
        token = tokens[1] if rr.is_second_device(synthetic, planned) else tokens[0]
        status, body = http.post_batch(token, planned.body)
        assert status == 200, body
        newest = max(newest, body["server_time_ms"])
    return newest


# --- small checks ------------------------------------------------------------------------------------

def test_live_dirs_are_the_backends_default(monkeypatch, tmp_path):
    from backend.src import paths

    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("CRACKED_OURA_DATA_DIR")
    assert rr.live_dirs()[0] == paths.get_user_data_dir().resolve()
    assert rr.live_dirs()[0] == (tmp_path / ".local" / "share" / "CrackedOura").resolve()


@pytest.mark.parametrize("content", [b"scratch", b"scratch\n", b" \tscratch\r\n", b"live\n", b"Scratch", b"",
                                     b"scratch" + b" " * 58, b"scratch" + b" " * 57, b"\xff\xfe", None])
def test_marker_reads_as_role_does(monkeypatch, tmp_path, content):
    from backend.src.ring import role

    if content is not None:
        (tmp_path / rr.MARKER_NAME).write_bytes(content)
    monkeypatch.setattr(role, "_marker_path", lambda: tmp_path / rr.MARKER_NAME)
    assert rr._marker(tmp_path) == role.read_role()


def test_refusals_without_a_scratch_marker_or_on_the_live_path(tmp_path):
    home, plain = tmp_path / "home", tmp_path / "plain"
    plain.mkdir()
    run_args = ("--url", "http://127.0.0.1:1", "--token", "cor1_a", "--second-token", "cor1_b")

    out = tool(plain, home, "prepare", "--data-dir", plain)
    assert out.returncode == 2 and 'the rehearsal needs "scratch"' in out.stderr
    out = tool(plain, home, "run", "--data-dir", plain, *run_args)
    assert out.returncode == 2 and 'the rehearsal needs "scratch"' in out.stderr
    assert list(plain.iterdir()) == []  # refused before any backend import: no database file

    live = cli(tmp_path / "live-role", home, "ring", "init-role", "live")
    assert live.returncode == 0, live.stderr
    out = tool(tmp_path / "live-role", home, "prepare", "--data-dir", tmp_path / "live-role")
    assert out.returncode == 2 and 'says "live"' in out.stderr

    # The default data directory of this HOME, even with a scratch marker, by any spelling.
    default = home / ".local" / "share" / "CrackedOura"
    assert cli(default, home, "ring", "init-role", "scratch").returncode == 0
    (tmp_path / "alias").symlink_to(default)
    before = sorted(p.name for p in default.iterdir())
    for spelling in (default, tmp_path / "alias", "~/.local/share/CrackedOura"):
        out = tool(tmp_path / "unused", home, "prepare", "--data-dir", spelling)
        assert out.returncode == 2 and "is the default data directory" in out.stderr, out.stderr
        out = tool(tmp_path / "unused", home, "run", "--data-dir", spelling, *run_args)
        assert out.returncode == 2 and "is the default data directory" in out.stderr, out.stderr
    assert sorted(p.name for p in default.iterdir()) == before

    scratch = tmp_path / "scratch"
    assert cli(scratch, home, "ring", "init-role", "scratch").returncode == 0
    out = tool(scratch, home, "run", "--data-dir", scratch, *run_args, api_token="")
    assert out.returncode == 2 and "CRACKED_OURA_API_TOKEN" in out.stderr


def test_run_names_a_database_it_cannot_read_instead_of_asking_for_prepare(tmp_path):
    """
    Audit gap-g2-4: a server killed while it wrote leaves a hot journal, which `run`'s read-only connection cannot
    roll back. `run` said "run `prepare` first", which on a prepared copy would import the export again.
    """
    home, scratch = tmp_path / "home", tmp_path / "scratch"
    assert cli(scratch, home, "ring", "init-role", "scratch").returncode == 0
    db = scratch / "oura_database.db"
    killed = ("import os, sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.execute('PRAGMA cache_size=1'); "
              "c.execute('CREATE TABLE ring_device(id)'); c.commit(); c.execute('BEGIN'); "
              "c.executemany('INSERT INTO ring_device VALUES (?)', [(b'x' * 4000,)] * 200); os.kill(os.getpid(), 9)")
    assert subprocess.run([sys.executable, "-I", "-c", killed, str(db)]).returncode == -9
    journal = scratch / "oura_database.db-journal"
    before = journal.read_bytes()
    run_args = ("--url", "http://127.0.0.1:1", "--token", "cor1_a", "--second-token", "cor1_b")
    out = tool(scratch, home, "run", "--data-dir", scratch, *run_args)
    assert out.returncode == 2 and f"the database of {scratch} cannot be read" in out.stderr, out.stderr
    assert "prepare" not in out.stderr
    assert journal.read_bytes() == before  # read-only: the interrupted write is left to the server

    db.unlink()
    journal.unlink()
    out = tool(scratch, home, "run", "--data-dir", scratch, *run_args)
    assert out.returncode == 2 and "run `prepare` first" in out.stderr, out.stderr  # no database: not prepared


def test_a_database_that_turns_unreadable_during_the_run_fails_one_check_and_the_run_still_reports(
        prepared, fakes, monkeypatch, capsys):
    """Audit gap-g2-4: the kill between batches can leave a hot journal; the killed run must still print RESULT."""
    home, d, tokens = prepared
    local = rr.local_view(d)
    ring = {"serial": rr.SERIAL, "registered_at_ms": local["registered_at_ms"], "records_total": 0,
            "cutover_utc_ms": local["cutover_utc_ms"], "last_upload": None}
    server = fakes(lambda h: (200, {}, {"role": "scratch", "rings": []} if h.path.endswith("/status") else ring))
    views = iter([local])  # the precondition reads D; the read after the uploads finds the hot journal

    def view(directory):
        for v in views:
            return v
        raise sqlite3.OperationalError("attempt to write a readonly database")

    monkeypatch.setattr(rr, "local_view", view)
    monkeypatch.setattr(rr, "wait_for_decode", lambda *a: (None, 0.0))
    monkeypatch.setattr(rr, "_check_pages", lambda *a: None)
    monkeypatch.setenv(rr.API_TOKEN_ENV, API_TOKEN)
    code = rr.main(["run", "--data-dir", str(d), "--url", server.url, "--token", tokens[0],
                    "--second-token", tokens[1]])
    out = capsys.readouterr().out
    assert code == 1 and "FAIL  the uploads are in" in out, out
    assert "its database cannot be read: attempt to write a readonly database" in out and "RESULT:" in out, out


def test_the_kill_step_reads_23_batches_with_the_15_phone_batches_first(prepared):
    """Audit gap-g2-1/2: ring-rehearsal.md's k-of-23 rule rests on this order at the default --nights 5."""
    synthetic, plan = rr.series(rr.local_view(prepared[1])["cutover_utc_ms"], 5)
    assert "".join("2" if rr.is_second_device(synthetic, p) else "P" for p in plan) == "P" * 15 + "2" * 8
    doc = (REPO / "docs" / "dev" / "ring-rehearsal.md").read_text()
    for text in ("(k of 23)", "the first 15 are the phone's", "**k is 15 or more:**",
                 "cp -a /tmp/ring-scratch /tmp/ring-scratch-clean",
                 "rm -rf /tmp/ring-scratch-b && cp -a /tmp/ring-scratch-clean /tmp/ring-scratch-b"):
        assert text in doc, text


def test_prepare_is_idempotent_and_refuses_a_ring_it_did_not_register(tmp_path):
    home, first = tmp_path / "home", tmp_path / "first"
    assert cli(first, home, "ring", "init-role", "scratch").returncode == 0
    out = tool(first, home, "prepare", "--data-dir", first)
    assert out.returncode == 0 and "is now authorised and registered with server clock C =" in out.stdout, out.stderr
    assert not list(first.glob("*.zip")) and not list(first.glob(".rehearsal-export-*"))  # the export's zip is gone
    (tmp_path / "first-link").symlink_to(first)
    out = tool(first, home, "prepare", "--data-dir", tmp_path / "first-link")
    assert out.returncode == 2 and "is a symbolic link; give the data directory itself" in out.stderr, out.stderr
    ring = ring_rows(first)["ring_device"]
    with closing(sqlite3.connect(f"file:{first / 'oura_database.db'}?mode=ro", uri=True)) as conn:
        columns = {t: [c[1] for c in conn.execute(f"PRAGMA table_info({t})")]
                   for (t,) in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    # ring_configuration is the export's table (Oura's ring settings); sleep_session's ring rows have no ring_id.
    owned = {t for t, c in columns.items() if t.startswith("ring_") and t != "ring_configuration" or "ring_id" in c}
    assert owned | {"sleep_session"} == set(rr.RING_TABLES)
    assert all(column in columns[table] for table, column in rr.DIGEST_EXCLUDED)
    out = tool(first, home, "prepare", "--data-dir", first)
    assert out.returncode == 0 and "was already authorised and registered" in out.stdout, out.stderr
    assert ring_rows(first)["ring_device"] == ring

    for n, change in enumerate(("UPDATE ring_device SET created_at_ms = created_at_ms + 1",  # e.g. `cli ring authorise`
                                "UPDATE ring_device SET cutover_utc_ms = cutover_utc_ms + 3600000, registered_at_ms"
                                " = registered_at_ms + 3600000, created_at_ms = created_at_ms + 3600000",
                                "UPDATE ring_timezone SET tz_name = 'Europe/Paris'")):
        other = tmp_path / f"other{n}"
        shutil.copytree(first, other)
        with closing(sqlite3.connect(other / "oura_database.db")) as conn, conn:
            conn.execute(change)
        before = ring_rows(other)
        out = tool(other, home, "prepare", "--data-dir", other)
        assert out.returncode == 2 and "not as `prepare` registers it" in out.stderr, out.stdout + out.stderr
        assert ring_rows(other) == before


def test_prepare_refuses_with_exit_2_while_the_lock_is_held(tmp_path):
    """Exit 1 is a FAIL of the re-import check; a server (or tool) holding the lock is a refusal, exit 2."""
    home, d = tmp_path / "home", tmp_path / "scratch"
    assert cli(d, home, "ring", "init-role", "scratch").returncode == 0
    with open(d / "server.lock", "a+b") as held:
        fcntl.flock(held.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)  # as a running server holds it (role.py)
        out = tool(d, home, "prepare", "--data-dir", d)
    assert out.returncode == 2 and "REFUSED: Another Cracked Oura server or tool is using" in out.stderr, out.stderr
    assert "imported" not in out.stdout


# --- the rehearsal, the re-import check and crash safety ---------------------------------------------

NO_TEMPERATURE = "from backend.src.ring import layouts\nfor tag in (0x46, 0x75):\n    del layouts._DECODERS[tag]"

TAMPERED_IMPORT = """
import sqlite3
import sys
from backend.src import sync
from backend.src.devtools import ring_rehearsal as rr

ingest = sync.ingest_export


def tampered(*args, **kwargs):
    result = ingest(*args, **kwargs)
    with sqlite3.connect(f"{sys.argv[1]}/oura_database.db") as conn:  # during the import, one ring row changes
        conn.execute(sys.argv[2])
    return result


sync.ingest_export = tampered
sys.exit(rr.main(["prepare", "--data-dir", sys.argv[1]]))
"""


def test_rehearsal_reimport_and_kills_match_an_uninterrupted_run(tmp_path, servers):
    home = tmp_path / "home"
    base = tmp_path / "base"
    assert cli(base, home, "ring", "init-role", "scratch").returncode == 0
    tokens = (add_device(base, home, "rehearsal"), add_device(base, home, "rehearsal-second"))
    out = tool(base, home, "prepare", "--data-dir", base)
    assert out.returncode == 0, out.stdout + out.stderr
    copies = {}
    for name in ("between", "during", "copy", "no-temperature"):  # before any server: same start, export, tokens
        copies[name] = tmp_path / name
        shutil.copytree(base, copies[name])
    separate = tmp_path / "separate"  # prepared on its own the same day: the same C and start, other tokens
    assert cli(separate, home, "ring", "init-role", "scratch").returncode == 0
    add_device(separate, home, "rehearsal")
    assert tool(separate, home, "prepare", "--data-dir", separate).returncode == 0
    run_args = ("--token", tokens[0], "--second-token", tokens[1], "--nights", 5)

    a = servers(base, home).start()
    out = tool(base, home, "prepare", "--data-dir", base)
    assert out.returncode == 2 and "REFUSED: Another Cracked Oura server or tool is using" in out.stderr
    out = tool(base, home, "run", "--data-dir", base, "--url", a.url, *run_args, api_token="wrong")
    assert out.returncode == 2 and "did not report its role (HTTP 401" in out.stderr

    # Bound to --data-dir: a server on a directory prepared on its own reports the same ring values, but does not
    # accept base's device token, so it gets no batch.
    sep = servers(separate, home).start()
    out = tool(base, home, "run", "--data-dir", base, "--url", sep.url, *run_args, api_token=sep.token)
    assert out.returncode == 2 and "does not accept --token (HTTP 401" in out.stderr, out.stdout + out.stderr
    sep.stop()
    assert ring_rows(separate)["ring_upload_batch"] == [] and "/batches" not in sep.log.read_text()

    # A byte copy of base passes the binding (it is still scratch), and the run says where the batches went.
    c = servers(copies["copy"], home).start()
    out = tool(base, home, "run", "--data-dir", base, "--url", c.url, *run_args, api_token=c.token)
    assert out.returncode == 1 and "RESULT: 12 PASS, 1 FAIL" in out.stdout, out.stdout + out.stderr
    assert f"serves the ring of {base}" in out.stdout and f"FAIL  the uploads are in {base}" in out.stdout
    assert ring_rows(base)["ring_upload_batch"] == []  # base itself is untouched

    # The uninterrupted run: the tool itself, every check of step b.
    out = tool(base, home, "run", "--data-dir", base, "--url", a.url, *run_args, api_token=a.token)
    assert out.returncode == 0, out.stdout + out.stderr
    assert "RESULT: 13 PASS, 0 FAIL" in out.stdout and "FAIL  " not in out.stdout, out.stdout
    assert "registered by prepare with server clock C = " in out.stdout and "series of 5 nights" in out.stdout
    assert f"serves the ring of {base}" in out.stdout and f"PASS  the uploads are in {base}" in out.stdout

    # The copy has diverged now (its own upload times): refused before anything is sent.
    batches = ring_rows(copies["copy"])["ring_upload_batch"]
    out = tool(base, home, "run", "--data-dir", base, "--url", c.url, *run_args, api_token=c.token)
    assert out.returncode == 2 and f"does not serve the ring of {base}" in out.stderr, out.stdout + out.stderr
    c.stop()
    assert ring_rows(copies["copy"])["ring_upload_batch"] == batches

    # A server whose role is not scratch gets the one role request and nothing else.
    live_dir = tmp_path / "live-role"
    assert cli(live_dir, home, "ring", "init-role", "live").returncode == 0
    live = servers(live_dir, home).start()
    out = tool(base, home, "run", "--data-dir", base, "--url", live.url, *run_args, api_token=live.token)
    assert out.returncode == 2 and 'reports role "live", not "scratch"' in out.stderr
    live.stop()
    ring_lines = [line for line in live.log.read_text().splitlines() if "/api/ring/" in line]
    assert len(ring_lines) == 1 and '"GET /api/ring/v1/status HTTP/1.1" 200' in ring_lines[0], ring_lines
    a.stop()

    # A server that decodes no temperature (0x46, 0x75): at 5 nights the Today tile is empty anyway, so only the
    # temperature check can see it, and it does.
    nt = copies["no-temperature"]
    n = servers(nt, home).start(prelude=NO_TEMPERATURE)
    out = tool(nt, home, "run", "--data-dir", nt, "--url", n.url, *run_args, api_token=n.token)
    n.stop()
    assert out.returncode == 1 and "RESULT: 12 PASS, 1 FAIL" in out.stdout, out.stdout + out.stderr
    assert "FAIL  the ring's temperature readings give a skin temperature for every ring night" in out.stdout
    uninterrupted, everything = ring_rows(base), all_rows(base)  # the crash tests compare every table
    assert len(uninterrupted["heart_rate"]) > 0 and len(uninterrupted["sleep_session"]) == 5

    # The digest: every table but SKIPPED_TABLES, every column but the three wall-clock ones.
    probe = tmp_path / "probe"
    shutil.copytree(base, probe)
    with closing(sqlite3.connect(probe / "oura_database.db")) as conn:
        def changes(sql: str) -> tuple:
            """Whether the statement changes (the digest of all rows, the digest of the ring's rows)."""
            before = rr.digest(rr.all_rows(conn)), rr.digest(rr.ring_rows(conn))
            assert conn.execute(sql).rowcount >= 1, sql
            after = rr.digest(rr.all_rows(conn)), rr.digest(rr.ring_rows(conn))
            conn.rollback()
            return after[0] != before[0], after[1] != before[1]

        other_ring = conn.execute("INSERT INTO ring_device (serial, created_at_ms) VALUES ('OTHER0001', 0)").lastrowid
        conn.commit()
        assert changes(f"UPDATE ring_record SET ring_id = {other_ring} WHERE id = (SELECT MIN(id) FROM ring_record)"
                       ) == (True, True)
        assert changes(f"UPDATE heart_rate SET ring_id = {other_ring} WHERE rowid = "
                       "(SELECT MIN(rowid) FROM heart_rate WHERE ring_id IS NOT NULL)") == (True, True)
        assert changes("UPDATE ring_decode_state SET fail_count = fail_count + 1") == (True, True)
        assert changes("UPDATE activity SET steps = steps + 1 WHERE rowid = (SELECT MIN(rowid) FROM activity)"
                       ) == (True, False)  # an export value: not a ring row
        for table, column in rr.DIGEST_EXCLUDED:
            assert changes(f"UPDATE {table} SET {column} = {column} + 1") == (False, False), (table, column)

        # Each column of each table: one value of one row changed changes that table's rows, which the digest
        # hashes (all_rows has every table but SKIPPED_TABLES; the three that a run leaves empty get a row first).
        conn.execute("INSERT INTO ring_decode_error VALUES ((SELECT MIN(id) FROM ring_record), 1, 'probe')")
        conn.execute("INSERT INTO health_steps VALUES ('2026-01-01', 1, 1)")
        conn.execute("INSERT INTO health_workout VALUES ('w', '2026-01-01', '2026-01-01 08:00:00.000000', "
                     "'2026-01-01 09:00:00.000000', 'running', 1, 1)")
        conn.commit()
        tables = [t for (t,) in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'")]
        parts = [(t, c) for t in tables if t not in rr.SKIPPED_TABLES
                 for c in ([rr.RING_TABLES[t], f"NOT ({rr.RING_TABLES[t]})"] if rr.RING_TABLES.get(t) else [None])]
        assert len(rr.all_rows(conn)) == len(parts) and set(rr.SKIPPED_TABLES) <= set(tables)
        for table, condition in parts:
            where = f"WHERE {condition}" if condition else ""
            for (column,) in conn.execute(f"SELECT name FROM pragma_table_info('{table}')").fetchall():
                before = rr.table_rows(conn, table, condition)
                changed = conn.execute(
                    f"UPDATE {table} SET {column} = CASE typeof({column}) WHEN 'integer' THEN {column} + 1000000 "
                    f"WHEN 'real' THEN {column} + 1000.5 WHEN 'text' THEN {column} || 'x' "
                    f"WHEN 'blob' THEN CAST({column} || x'00' AS BLOB) ELSE 1 END "
                    f"WHERE rowid = (SELECT MIN(rowid) FROM {table} {where})").rowcount
                same = rr.table_rows(conn, table, condition) == before
                conn.rollback()
                assert changed == 1 and same == ((table, column) in rr.DIGEST_EXCLUDED), (table, condition, column)

    # The re-import check (B, the ring's rows) fails when the import changes one ring row: a record moved to another
    # ring, a ring heart-rate value, a ring reading's provenance.
    first_record = "(SELECT MIN(id) FROM ring_record)"
    first_ring_hr = "(SELECT MIN(timestamp) FROM heart_rate WHERE ring_id IS NOT NULL)"
    for n, change in enumerate((f"UPDATE ring_record SET ring_id = ring_id + 1000 WHERE id = {first_record}",
                                f"UPDATE heart_rate SET bpm = bpm + 1 WHERE timestamp = {first_ring_hr}",
                                f"UPDATE heart_rate SET ring_id = NULL WHERE timestamp = {first_ring_hr}")):
        tampered = tmp_path / f"tampered{n}"
        shutil.copytree(base, tampered)
        out = subprocess.run([sys.executable, "-c", TAMPERED_IMPORT, str(tampered), change], cwd=REPO,
                             env=_env(tampered, home), capture_output=True, text=True, timeout=600)
        assert out.returncode == 1 and "FAIL  the re-import left every ring row unchanged" in out.stdout, out.stdout

    # The re-import check: stop the server, prepare again, start the server; B (every ring row) unchanged, while A
    # (all rows) changed: the import added the export's rows on the ring's days, as it should.
    out = tool(base, home, "prepare", "--data-dir", base)
    assert out.returncode == 0 and "PASS  the re-import left every ring row unchanged" in out.stdout, out.stdout
    assert ring_rows(base) == uninterrupted and all_rows(base) != everything
    with closing(sqlite3.connect(f"file:{base / 'oura_database.db'}?mode=ro", uri=True)) as conn:
        overlap = conn.execute("SELECT COUNT(*) FROM heart_rate WHERE ring_id IS NULL AND timestamp > "
                               "(SELECT cutover_at FROM ring_device)").fetchone()[0]
    assert overlap > 0  # the re-import put export readings among the ring's: the guard was exercised
    a = servers(base, home).start()
    decode, _ = rr.wait_for_decode(rr.Http(a.url), tokens[0], 0)  # a decode the import asked for would show here
    assert decode is not None
    ring = rr._ring_of(rr.Http(a.url).ring_status(tokens[0])[1])
    assert ring["export_rows_after_cutover"] > 0  # the status warns of the export's rows on the ring's days
    a.stop()
    assert ring_rows(base) == uninterrupted

    # Killed between batches: the tables match the uninterrupted run.
    synthetic, plan = rr.series(rr.local_view(base)["cutover_utc_ms"], 5)
    half = len(plan) // 2
    b = servers(copies["between"], home).start()
    assert rr.register(rr.Http(b.url), tokens[0])[0] == 200
    upload(b, synthetic, plan[:half], tokens)
    b.kill()
    b.start()
    newest = upload(b, synthetic, plan[half:], tokens)
    assert rr.wait_for_decode(rr.Http(b.url), tokens[0], newest)[0] is not None
    b.stop()
    assert all_rows(copies["between"]) == everything
    with closing(sqlite3.connect(copies["between"] / "oura_database.db")) as conn:  # A sees a corrupted export value
        conn.execute("UPDATE activity SET steps = steps + 1 WHERE rowid = (SELECT MIN(rowid) FROM activity)")
        assert rr.digest(rr.all_rows(conn)) != rr.digest(everything)
        assert rr.ring_rows(conn) == uninterrupted  # and B does not: not a ring row
        conn.rollback()

    # Killed during a decode: after a chunk is committed and before the run's last transaction.
    c = servers(copies["during"], home).start()
    assert rr.register(rr.Http(c.url), tokens[0])[0] == 200
    upload(c, synthetic, plan, tokens)
    ring = rr._ring_of(rr.Http(c.url).ring_status(tokens[0])[1])
    assert ring["decode"]["pending"] and ring["decode"]["last_ok_at_ms"] is None  # nothing decoded yet
    c.stop()
    c.start(wait=False)  # the decode loop's first tick runs at start-up
    deadline = time.monotonic() + 60
    while not mid_decode(copies["during"]):
        assert time.monotonic() < deadline and c.proc.poll() is None, "no decode run was caught in progress"
        time.sleep(0.01)
    c.kill()
    assert mid_decode(copies["during"])  # killed inside the run
    assert all_rows(copies["during"]) != everything
    c.start()
    assert rr.wait_for_decode(rr.Http(c.url), tokens[0], 1)[0] is not None  # 1: a run must have finished
    c.stop()
    assert all_rows(copies["during"]) == everything


# --- links in the data directory, the lock race, redirects and credentials (review of WP8) ---------------

def _replace(path: Path) -> Path:
    if path.exists() or path.is_symlink():
        path.unlink()
    return path


LINKS = {
    "database symlink": lambda d, live, tmp: _replace(d / "oura_database.db").symlink_to(live / "oura_database.db"),
    "journal symlink": lambda d, live, tmp: (d / "oura_database.db-journal").symlink_to(
        live / "oura_database.db-journal"),  # dangling: a write would create it in the live directory
    "marker symlink": lambda d, live, tmp: _replace(d / "instance_role").symlink_to(tmp / "elsewhere-marker"),
    "symlinked subdirectory": lambda d, live, tmp: (d / "import_retry").symlink_to(live),
    "export zip symlink": lambda d, live, tmp: (d / "synthetic_export.zip").symlink_to(tmp / "sentinel"),
    "database hard link": lambda d, live, tmp: os.link(live / "oura_database.db", _replace(d / "oura_database.db")),
}


@pytest.mark.parametrize("case", LINKS)
def test_a_link_in_the_data_directory_is_refused_before_anything_is_written(tmp_path, case):
    home, d = tmp_path / "home", tmp_path / "scratch"
    live = fake_live(home)
    assert cli(d, home, "ring", "init-role", "scratch").returncode == 0
    (tmp_path / "elsewhere-marker").write_text("scratch\n")
    (tmp_path / "sentinel").write_bytes(b"a file outside the data directory")
    LINKS[case](d, live, tmp_path)
    before = (tree(live), tree(d), (tmp_path / "sentinel").read_bytes())
    for args in (("prepare",), ("run", "--url", "http://127.0.0.1:1", "--token", DEVICE_TOKENS[0],
                                "--second-token", DEVICE_TOKENS[1])):
        out = tool(d, home, args[0], "--data-dir", d, *args[1:])
        assert out.returncode == 2 and ("is a symbolic link" in out.stderr or "hard links" in out.stderr), out.stderr
        assert (tree(live), tree(d), (tmp_path / "sentinel").read_bytes()) == before  # live database's sha256 too


def test_a_data_directory_in_the_live_one_is_refused_by_any_path(tmp_path):
    home = tmp_path / "home"
    live = fake_live(home)
    inside = live / "rehearsal"
    assert cli(inside, home, "ring", "init-role", "scratch").returncode == 0
    (tmp_path / "share").symlink_to(live.parent)  # a symlinked parent directory
    before = tree(live)
    for spelling, said in ((inside, "is inside the default data directory"),
                           (tmp_path / "share" / "CrackedOura" / "rehearsal", "is inside the default data directory"),
                           (tmp_path / "share" / "CrackedOura", "is the default data directory")):
        out = tool(tmp_path / "unused", home, "prepare", "--data-dir", spelling)
        assert out.returncode == 2 and said in out.stderr, out.stderr
    assert tree(live) == before


WATCHED = """
import runpy, sys
try:
    runpy.run_module("backend.src.devtools.ring_rehearsal", run_name="__main__")
finally:
    import backend.src.devtools.synthetic_ring  # all `run` imports after the point where it stops here
    print("database module imported:", "backend.src.database" in sys.modules, file=sys.stderr)
"""


@pytest.mark.parametrize("variable", ["unset", "another directory"])
def test_the_database_file_is_created_in_the_data_directory_never_under_home(tmp_path, variable):
    """
    Importing database.py creates oura_database.db, before prepare can take the lock. It is created in --data-dir,
    whatever CRACKED_OURA_DATA_DIR said, and never in the default directory of HOME. `run` never imports it.
    """
    home, d, other = tmp_path / "home", tmp_path / "scratch", tmp_path / "other"
    for directory in (home, d, other):
        directory.mkdir()
    (d / rr.MARKER_NAME).write_bytes(b"scratch\n")
    env = {k: v for k, v in os.environ.items() if not k.startswith("CRACKED_OURA_")}
    env.update(HOME=str(home), CRACKED_OURA_API_TOKEN=API_TOKEN)  # HOME is fake: its default directory is in tmp
    if variable == "another directory":
        env["CRACKED_OURA_DATA_DIR"] = str(other)

    def watched(*args) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, "-c", WATCHED, *map(str, args)], cwd=REPO, env=env,
                              capture_output=True, text=True, timeout=600)

    out = watched("prepare", "--data-dir", d)
    assert out.returncode == 0 and "database module imported: True" in out.stderr, out.stdout + out.stderr
    assert (d / "oura_database.db").is_file()
    out = watched("run", "--data-dir", d, "--url", "http://127.0.0.1:1", "--token", DEVICE_TOKENS[0],
                  "--second-token", DEVICE_TOKENS[1])
    assert out.returncode == 2 and "database module imported: False" in out.stderr, out.stdout + out.stderr
    assert tree(home) == {} and tree(other) == {}  # nothing under $HOME/.local/share/CrackedOura or ~/.cracked_oura


HOOKED_PREPARE = """
import sys
from pathlib import Path
from backend.src.devtools import ring_rehearsal as rr
from backend.src.ring import role

data_dir, action, live_db = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
take = role.take_server_lock


def hooked():
    handle = take()  # the lock is taken; now D changes under it
    if action == "delete marker":
        (data_dir / "instance_role").unlink()
    elif action == "marker says live":
        (data_dir / "instance_role").write_text("live\\n")
    else:
        (data_dir / "oura_database.db").unlink()
        (data_dir / "oura_database.db").symlink_to(live_db)
    return handle


role.take_server_lock = hooked
sys.exit(rr.main(["prepare", "--data-dir", str(data_dir)]))
"""


@pytest.mark.parametrize("action, said", [("delete marker", "is missing or not valid"),
                                          ("marker says live", 'says "live"'),
                                          ("database becomes a symlink", "is a symbolic link")])
def test_prepare_checks_again_after_taking_the_lock(tmp_path, action, said):
    home, d = tmp_path / "home", tmp_path / "scratch"
    live = fake_live(home)
    assert cli(d, home, "ring", "init-role", "scratch").returncode == 0
    before, live_before = tree(d), tree(live)
    out = subprocess.run([sys.executable, "-c", HOOKED_PREPARE, str(d), action, str(live / "oura_database.db")],
                         cwd=REPO, env=_env(d, home), capture_output=True, text=True, timeout=600)
    assert out.returncode == 2 and "REFUSED" in out.stderr and said in out.stderr, out.stdout + out.stderr
    assert "the server lock is taken" not in out.stdout
    after = tree(d)
    assert after.pop("server.lock")  # the hook ran: the lock was taken
    after.pop("instance_role", None)  # changed by the hook
    before.pop("instance_role")
    if action == "database becomes a symlink":
        assert after.pop("oura_database.db") == "-> " + str(live / "oura_database.db")
        before.pop("oura_database.db")
    assert after == before  # the database untouched: no table, no import, no export zip
    assert tree(live) == live_before


@pytest.mark.parametrize("code", [301, 302, 303, 307, 308])
def test_a_redirect_is_refused_and_never_followed(fakes, capsys, code):
    target = fakes(lambda h: (200, {}, {"role": "scratch", "rings": []}))
    origin = fakes(lambda h: (code, {"Location": target.url + h.path}, {}))
    with pytest.raises(SystemExit) as refused:
        rr.Http(origin.url).ring_status(API_TOKEN)
    assert refused.value.code == 2 and f"with a redirect (HTTP {code})" in capsys.readouterr().err
    assert len(origin.requests) == 1 and target.requests == []


def test_the_tool_sends_no_token_after_a_redirect(prepared, fakes):
    """A redirect of any request (role, ring, registration, upload) stops the tool; its target gets nothing."""
    home, d, tokens = prepared
    target = fakes(lambda h: (200, {}, {"role": "scratch", "rings": []}))
    local = rr.local_view(d)  # a ring view that passes the binding to D, so that the run gets to PUT and POST
    ring = {"serial": rr.SERIAL, "registered_at_ms": local["registered_at_ms"], "records_total": 0,
            "cutover_utc_ms": local["cutover_utc_ms"], "last_upload": None}
    run_args = ("--token", tokens[0], "--second-token", tokens[1])

    def redirecting(request, code):
        def answer(h):
            if (h.command, h.path) == request:
                return code, {"Location": target.url + h.path}, {}
            return 200, {}, {"role": "scratch", "rings": []} if h.path.endswith("/status") else ring
        return answer

    ring_path = f"/api/ring/v1/rings/{rr.SERIAL}"
    for request, code in ((("GET", "/api/ring/v1/status"), 302), (("GET", ring_path), 301),
                          (("PUT", ring_path), 307), (("POST", "/api/ring/v1/batches"), 308)):
        origin = fakes(redirecting(request, code))
        out = tool(d, home, "run", "--data-dir", d, "--url", origin.url, *run_args)
        assert out.returncode == 2 and f"with a redirect (HTTP {code})" in out.stderr, out.stdout + out.stderr
        method, path, authorization = origin.requests[-1]
        assert (method, path) == request and authorization.startswith("Bearer ")  # a credential was redirected
        assert target.requests == []  # and never followed


def _echo(h):
    """A 401 whose detail is the Authorization header it received, and whose code is the bare credential."""
    auth = h.headers.get("Authorization", "")
    return 401, {}, {"detail": auth, "code": auth.split(" ", 1)[-1]}


ECHOES = {
    "role request fails": (_echo, "did not report its role (HTTP 401, ?)"),
    "role is the credential": (lambda h: (200, {}, {"role": h.headers.get("Authorization")}), 'reports role "?"'),
    "ring request fails": (lambda h: (200, {}, {"role": "scratch"}) if h.path.endswith("/status") else _echo(h),
                           "does not accept --token (HTTP 401"),
    "ring view is the credential": (
        lambda h: (200, {}, {"role": "scratch"} if h.path.endswith("/status") else {
            "serial": rr.SERIAL, "cutover_utc_ms": 1, "registered_at_ms": h.headers.get("Authorization"),
            "records_total": h.headers.get("Authorization").split(" ")[-1], "last_upload": {"at_ms": 2}}),
        "does not serve the ring of"),
}


@pytest.mark.parametrize("case", ECHOES)
def test_no_credential_is_printed_when_the_server_echoes_it(prepared, fakes, case):
    home, d, tokens = prepared
    answer, said = ECHOES[case]
    server = fakes(answer)
    out = tool(d, home, "run", "--data-dir", d, "--url", server.url, "--token", tokens[0], "--second-token", tokens[1])
    printed = out.stdout + out.stderr
    assert out.returncode == 2 and said in printed, printed
    assert all(r[2] for r in server.requests)  # the credentials were sent, so the server could echo them
    for secret in (API_TOKEN, *tokens, *(t.split("_", 2)[2] for t in tokens)):
        assert secret not in printed


def test_a_token_that_is_not_a_device_of_the_data_directory_is_refused_before_any_request(prepared, fakes):
    home, d, tokens = prepared
    server = fakes(lambda h: (200, {}, {"role": "scratch"}))
    for pair, option in (((DEVICE_TOKENS[0], tokens[1]), "--token"), ((tokens[0], DEVICE_TOKENS[1]), "--second-token")):
        out = tool(d, home, "run", "--data-dir", d, "--url", server.url, "--token", pair[0], "--second-token", pair[1])
        assert out.returncode == 2 and f"{option} is not a device of {d}" in out.stderr, out.stdout + out.stderr
    assert server.requests == []


def test_device_file_has_follows_the_backends_token_check(prepared, tmp_path):
    """device_file_has calls devices.py's private _parse_token, _parse_bytes and _entry_accepts: pin their behaviour."""
    home, d, tokens = prepared
    assert rr.device_file_has(d, tokens[0]) and rr.device_file_has(d, tokens[1])
    wrong_secret = tokens[0][:14] + DEVICE_TOKENS[0][14:]  # cor1_ + the device id + _, then another secret
    for token in (DEVICE_TOKENS[0], wrong_secret, tokens[0][:-1], tokens[0] + "A", "", "cor1_"):
        assert not rr.device_file_has(d, token)
    copy = tmp_path / "copy"
    shutil.copytree(d, copy)
    assert cli(copy, home, "ring", "revoke-device", "rehearsal").returncode == 0
    assert not rr.device_file_has(copy, tokens[0]) and rr.device_file_has(copy, tokens[1])
    (copy / "ring_devices.json").write_text("{")
    assert not rr.device_file_has(copy, tokens[1])


def test_a_piece_of_a_secret_is_never_shown(monkeypatch):
    """A value holding 8 or more consecutive characters of a credential the tool was given prints as "?"."""
    launch, device = secrets.token_urlsafe(32), DEVICE_TOKENS[0]
    monkeypatch.setattr(rr, "_SECRETS", [launch, device])
    for secret in (launch, device, device.split("_", 2)[2]):
        for length in (8, 13, 21, 40):
            for start in (0, 3, len(secret) - length):
                piece = secret[start:start + length]
                assert rr._shown(piece) == "?" and rr._shown(f"x{piece[:38]}") == "?", (start, length)
        assert rr._shown(secret[5:12]) == secret[5:12]  # 7 characters: below the threshold
    assert rr._shown("scratch") == "scratch" and rr._shown(1764000000000) == "1764000000000"


TRUNCATED_ECHOES = {  # (the credential echoed, the slice of it, what the tool prints instead)
    "launch token [:40] as the role": ("launch", slice(0, 40), 'reports role "?"'),
    "launch token [3:] as the role": ("launch", slice(3, 43), 'reports role "?"'),
    "launch token [20:28] as the role": ("launch", slice(20, 28), 'reports role "?"'),
    "device secret [:40] as the code": ("device", slice(14, 54), "does not accept --token (HTTP 401, ?)"),
    "device secret [35:] as the code": ("device", slice(49, 57), "does not accept --token (HTTP 401, ?)"),
}


@pytest.mark.parametrize("case", TRUNCATED_ECHOES)
def test_a_server_echoing_part_of_a_credential_gets_question_marks(prepared, fakes, case):
    home, d, tokens = prepared
    which, part, said = TRUNCATED_ECHOES[case]
    launch = secrets.token_urlsafe(32)
    if which == "launch":
        server = fakes(lambda h: (200, {}, {"role": h.headers["Authorization"].split(" ")[-1][part]}))
    else:
        server = fakes(lambda h: (200, {}, {"role": "scratch"}) if h.path.endswith("/status") else
                       (401, {}, {"code": h.headers["Authorization"].split(" ")[-1][part]}))
    out = tool(d, home, "run", "--data-dir", d, "--url", server.url, "--token", tokens[0], "--second-token", tokens[1],
               api_token=launch)
    printed = out.stdout + out.stderr
    assert out.returncode == 2 and said in printed, printed
    assert (launch if which == "launch" else tokens[0])[part] not in printed


def test_an_argument_error_does_not_print_the_launch_token(tmp_path):
    """argparse prints its errors before the arguments are known; the launch token comes from the environment."""
    home, d = tmp_path / "home", tmp_path / "scratch"
    launch = "fake-launch-token-" + secrets.token_hex(8)
    for args in (("run", "--data-dir", d, "--url", "http://127.0.0.1:1", "--token", DEVICE_TOKENS[0],
                  "--second-token", DEVICE_TOKENS[1], "--api-token", launch), ("prepare", "--data-dir", d, launch)):
        out = tool(d, home, *args, api_token=launch)
        assert out.returncode == 2 and "unrecognized arguments: " in out.stderr, out.stderr
        assert launch not in out.stdout + out.stderr and "***" in out.stderr


def test_mask_hides_every_credential(monkeypatch):
    monkeypatch.setattr(rr, "_SECRETS", ["the-launch-token"])
    out = io.StringIO()
    rr._Masked(out).write("a cor1_0a1b2c3d_x-Y_z b Bearer abc.def c the-launch-token d authorization: bearer q\n")
    assert out.getvalue() == "a cor1_*** b Bearer *** c *** d authorization: Bearer ***\n"


def test_a_url_with_credentials_is_refused_and_not_printed(tmp_path):
    home, d = tmp_path / "home", tmp_path / "scratch"
    assert cli(d, home, "ring", "init-role", "scratch").returncode == 0
    for url in ("http://user:url-secret@127.0.0.1:1", "http://127.0.0.1:1/x?url-secret", "ftp://127.0.0.1:1"):
        out = tool(d, home, "run", "--data-dir", d, "--url", url, "--token", DEVICE_TOKENS[0],
                   "--second-token", DEVICE_TOKENS[1])
        assert out.returncode == 2 and "--url must be http://HOST:PORT" in out.stderr, out.stderr
        assert "url-secret" not in out.stdout + out.stderr
