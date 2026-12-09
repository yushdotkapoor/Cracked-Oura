"""
WP8, the ring rehearsal (design v3 J; amendment 1 J-1), against real servers: each one is
`python -m backend.src.api.main` in a subprocess, with its own scratch data directory, its own HOME (both under
pytest's tmp dir) and a port in 27500-27599 on 127.0.0.1. Nothing here opens the default data directory: every
subprocess gets CRACKED_OURA_DATA_DIR and HOME set explicitly.

The end-to-end test takes about two minutes: the decode loop ticks every 30 s.
"""
import os
import shutil
import socket
import sqlite3
import subprocess
import sys
import time
from contextlib import closing
from pathlib import Path

import pytest

from backend.src.devtools import ring_rehearsal as rr

REPO = Path(__file__).resolve().parents[2]
API_TOKEN = "wp8-test-launch-token"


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


def free_port() -> int:
    for port in range(27500, 27600):
        with socket.socket() as s:
            try:
                s.bind(("127.0.0.1", port))
            except OSError:
                continue
            return port
    raise RuntimeError("no free port in 27500-27599")


def add_device(data_dir: Path, home: Path, name: str) -> str:
    out = cli(data_dir, home, "ring", "add-device", name)
    assert out.returncode == 0, out.stderr
    return next(line for line in out.stdout.splitlines() if line.startswith("cor1_"))


class Server:
    """One real server process on a scratch data directory."""

    def __init__(self, data_dir: Path, home: Path) -> None:
        self.data_dir, self.home = data_dir, home
        self.port = free_port()
        self.url = f"http://127.0.0.1:{self.port}"
        self.log = data_dir.parent / f"{data_dir.name}-server.log"
        self.proc = None

    def start(self, wait: bool = True) -> "Server":
        with open(self.log, "a") as log:
            self.proc = subprocess.Popen(
                [sys.executable, "-m", "backend.src.api.main"], cwd=REPO, stdout=log, stderr=subprocess.STDOUT,
                env=_env(self.data_dir, self.home, CRACKED_OURA_PORT=str(self.port), CRACKED_OURA_API_TOKEN=API_TOKEN))
        if wait:
            self.wait_up()
        return self

    def wait_up(self) -> None:
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            assert self.proc.poll() is None, self.log.read_text()[-2000:]
            try:
                if rr.Http(self.url).call("GET", "/api/health", API_TOKEN)[0] == 200:
                    return
            except OSError:
                pass
            time.sleep(0.2)
        raise AssertionError("the server did not start")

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


def ring_rows(data_dir: Path) -> dict:
    with closing(sqlite3.connect(f"file:{data_dir / 'oura_database.db'}?mode=ro", uri=True)) as conn:
        return rr.ring_rows(conn)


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


def test_prepare_is_idempotent_and_refuses_a_ring_it_did_not_register(tmp_path):
    home, first = tmp_path / "home", tmp_path / "first"
    assert cli(first, home, "ring", "init-role", "scratch").returncode == 0
    out = tool(first, home, "prepare", "--data-dir", first)
    assert out.returncode == 0 and "is now authorised and registered with server clock C =" in out.stdout, out.stderr
    ring = ring_rows(first)["ring_device"]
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


# --- the rehearsal, the re-import check and crash safety ---------------------------------------------

def test_rehearsal_reimport_and_kills_match_an_uninterrupted_run(tmp_path, servers):
    home = tmp_path / "home"
    base = tmp_path / "base"
    assert cli(base, home, "ring", "init-role", "scratch").returncode == 0
    tokens = (add_device(base, home, "rehearsal"), add_device(base, home, "rehearsal-second"))
    out = tool(base, home, "prepare", "--data-dir", base)
    assert out.returncode == 0, out.stdout + out.stderr
    copies = {}
    for name in ("between", "during"):  # before any server: the same start, export and tokens
        copies[name] = tmp_path / name
        shutil.copytree(base, copies[name])
    run_args = ("--token", tokens[0], "--second-token", tokens[1], "--nights", 5)

    # The uninterrupted run: the tool itself, every check of step b.
    a = servers(base, home).start()
    out = tool(base, home, "prepare", "--data-dir", base)
    assert out.returncode != 0 and "Another Cracked Oura server or tool is using" in out.stderr
    out = tool(base, home, "run", "--data-dir", base, "--url", a.url, *run_args, api_token="wrong")
    assert out.returncode == 2 and "did not report its role (HTTP 401" in out.stderr
    out = tool(base, home, "run", "--data-dir", base, "--url", a.url, *run_args)
    assert out.returncode == 0, out.stdout + out.stderr
    assert "RESULT: 11 PASS, 0 FAIL" in out.stdout and "FAIL  " not in out.stdout, out.stdout
    assert "registered by prepare with server clock C = " in out.stdout and "series of 5 nights" in out.stdout
    a.stop()
    uninterrupted = ring_rows(base)
    assert len(uninterrupted["heart_rate"]) > 0 and len(uninterrupted["sleep_session"]) == 5

    # A server whose role is not scratch gets the one role request and nothing else.
    other = tmp_path / "live-role"
    assert cli(other, home, "ring", "init-role", "live").returncode == 0
    live = servers(other, home).start()
    out = tool(base, home, "run", "--data-dir", base, "--url", live.url, *run_args)
    assert out.returncode == 2 and 'reports role "live", not "scratch"' in out.stderr
    live.stop()
    ring_lines = [line for line in live.log.read_text().splitlines() if "/api/ring/" in line]
    assert len(ring_lines) == 1 and '"GET /api/ring/v1/status HTTP/1.1" 200' in ring_lines[0], ring_lines

    # The re-import check: stop the server, prepare again, start the server; every ring row unchanged.
    out = tool(base, home, "prepare", "--data-dir", base)
    assert out.returncode == 0 and "PASS  the re-import left every ring row unchanged" in out.stdout, out.stdout
    assert ring_rows(base) == uninterrupted
    cutover_at = uninterrupted["ring_device"][0][8]
    with closing(sqlite3.connect(f"file:{base / 'oura_database.db'}?mode=ro", uri=True)) as conn:
        overlap = conn.execute("SELECT COUNT(*) FROM heart_rate WHERE ring_id IS NULL AND timestamp > ?",
                               (cutover_at,)).fetchone()[0]
    assert overlap > 0  # the re-import put export readings among the ring's: the guard was exercised
    a = servers(base, home).start()
    decode, _ = rr.wait_for_decode(rr.Http(a.url), tokens[0], 0)  # a decode the import asked for would show here
    assert decode is not None
    a.stop()
    assert ring_rows(base) == uninterrupted

    # Killed between batches: the tables match the uninterrupted run.
    synthetic, plan = rr.series(uninterrupted["ring_device"][0][7], 5)
    half = len(plan) // 2
    b = servers(copies["between"], home).start()
    assert rr.register(rr.Http(b.url), tokens[0])[0] == 200
    upload(b, synthetic, plan[:half], tokens)
    b.kill()
    b.start()
    newest = upload(b, synthetic, plan[half:], tokens)
    assert rr.wait_for_decode(rr.Http(b.url), tokens[0], newest)[0] is not None
    b.stop()
    assert ring_rows(copies["between"]) == uninterrupted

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
    assert ring_rows(copies["during"]) != uninterrupted
    c.start()
    assert rr.wait_for_decode(rr.Http(c.url), tokens[0], 1)[0] is not None  # 1: a run must have finished
    c.stop()
    assert ring_rows(copies["during"]) == uninterrupted
