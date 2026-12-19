"""
WP-B: deploy/backup-data.sh end to end (ring design v3 I1 WP-B and K 10; amendment 14 D-1 item 9).

Each test runs the script on a scratch data directory and a scratch HOME under pytest's tmp_path, with two
throwaway GnuPG homes under /tmp: "owner" holds a made-up key pair (standing in for the owner's Mac) and
"server" holds only its public half (standing in for this server). The script's environment is built here
from scratch, never inherited, and `_env` checks that HOME, GNUPGHOME and the data directory are all scratch
paths, so the real ~/.gnupg, ~/backups and data directory are never used.

The restore check decrypts each archive with the owner's throwaway private key and compares what comes out
with the scratch data directory.

TEST_KEY_HEX (4431967d...) is test data from open_oura, https://github.com/Th0rgal/open_oura at commit e57c43c,
crates/oura-link/src/client.rs:943, used under its licence:

    MIT License

    Copyright (c) 2026 Thomas Marchand

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all
    copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.
"""
import fcntl
import hashlib
import io
import json
import os
import pty
import pwd
import re
import select
import shlex
import shutil
import sqlite3
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional, Tuple

import pytest

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "deploy" / "backup-data.sh"
SERVICE_UNIT = REPO / "deploy" / "systemd" / "cracked-oura-backup.service"
TIMER_UNIT = REPO / "deploy" / "systemd" / "cracked-oura-backup.timer"

DB_NAME = "oura_database.db"
# v3:1411, with the owner's settings and dashboards added by amendment 16 B.
LISTED_FILES = (
    "ring_keys.json", "ring_devices.json", "auth.json", "instance_role", "oura_config.json", "oura_dashboard.json",
)
# The remote-access CA and device files oura-access.sh keeps in <data dir>/pki (audit m-D7): made-up stand-ins.
PKI_DIRS = ("pki", "pki/devices", "pki/devices/revoked")
PKI_FILES = {
    "pki/access.env": b"HOST=home.example.invalid\nPORT=27443\nBACKEND_PORT=27419\n",
    "pki/ca.key": b"-----BEGIN PRIVATE KEY-----\nWPB-TEST-CA-KEY\n-----END PRIVATE KEY-----\n",
    "pki/ca.crt": b"-----BEGIN CERTIFICATE-----\nWPB-TEST-CA\n-----END CERTIFICATE-----\n",
    "pki/ca.srl": b"01\n",
    "pki/devices.map": b"ab" * 20 + b" 1; # iphone\n",
    "pki/state.lock": b"",
    "pki/devices/iphone.p12": b"WPB-TEST-P12",
    "pki/devices/iphone.password": b"ABCD-EFGH-JKLM-NPQR\n",
}
ARCHIVE_RE = re.compile(r"^cracked-oura-\d{8}T\d{6}Z\.tar\.gpg$")
MARKER = "WPB-PLAINTEXT-MARKER-5f3a9c"
# The shared key vector of design v3 C: this key's fingerprint is bdf60c75ce75c838.
TEST_KEY_HEX = "4431967d8bacc2659743142b68391d9a"
TEST_KEY_FINGERPRINT = "bdf60c75ce75c838"
OLD_STATUS = b'{"last_ok_at_ms": 1000, "archive": "cracked-oura-19700101T000001Z.tar.gpg"}\n'
# Files of a data directory that are not in the backup list (v3:1411) and must stay out of the archive.
EXCLUDED_FILES = {
    "import_retry/" + "ab" * 32 + ".zip": b"PK kept export",
    "oura_session.json": b"{}",
    "backend_debug.log": b"log line",
    "server.lock": b"",
    "ring_keys.json.lock": b"",
    "import_state.json": b"{}",
}

pytestmark = pytest.mark.skipif(
    not all(shutil.which(tool) for tool in ("bash", "gpg", "gpgconf", "sqlite3", "tar", "flock")),
    reason="needs bash, gpg, sqlite3, tar and flock",
)


# --- Throwaway keys ------------------------------------------------------------------------------


@dataclass
class Keys:
    base: Path
    owner: Path  # GNUPGHOME with the private keys (the owner's Mac)
    server: Path  # GNUPGHOME with the public keys only (this server)
    fpr: str  # an encryption-capable key
    sign_only: str  # a key that cannot encrypt
    decoy: str  # another encryption-capable key with the same user id as `fpr`


def _scratch_gnupghome(home: Path) -> Path:
    """`home` if it is a GnuPG home under /tmp; RuntimeError otherwise (the real ~/.gnupg is never used)."""
    resolved = Path(os.path.realpath(home))
    if not resolved.is_relative_to(os.path.realpath("/tmp")):
        raise RuntimeError(f"refusing to run gpg with a GnuPG home outside /tmp: {home}")
    return resolved


def _gpg(home: Path, *args: str, stdin: Optional[bytes] = None, check: bool = True) -> subprocess.CompletedProcess:
    _scratch_gnupghome(home)
    return subprocess.run(
        ["gpg", "--homedir", str(home), "--batch", "--no-tty", *args],
        input=stdin,
        capture_output=True,
        check=check,
        timeout=120,
    )


def _primary_fingerprints(home: Path) -> List[str]:
    listing = _gpg(home, "--with-colons", "--list-secret-keys").stdout.decode().splitlines()
    return [listing[i + 1].split(":")[9] for i, line in enumerate(listing) if line.startswith("sec:")]


def _new_key(home: Path, uid: str, algo: str, usage: str) -> str:
    before = set(_primary_fingerprints(home))
    _gpg(home, "--yes", "--pinentry-mode", "loopback", "--passphrase", "", "--quick-generate-key", uid, algo, usage,
         "never")
    (new,) = set(_primary_fingerprints(home)) - before
    return new


@pytest.fixture(scope="module")
def keys():
    base = Path(tempfile.mkdtemp(prefix="wpb-test-gpg-", dir="/tmp"))
    owner, server = base / "owner", base / "server"
    owner.mkdir(mode=0o700)
    server.mkdir(mode=0o700)
    try:
        fpr = _new_key(owner, "WP-B throwaway test key <wpb-test@example.invalid>", "default", "default")
        sign_only = _new_key(owner, "WP-B throwaway sign-only key <wpb-sign@example.invalid>", "ed25519", "sign")
        decoy = _new_key(owner, "WP-B throwaway test key <wpb-test@example.invalid>", "default", "default")
        _gpg(server, "--import", stdin=_gpg(owner, "--export", fpr, sign_only, decoy).stdout)
        assert _gpg(server, "--list-secret-keys", check=False).stdout == b"", "server must hold no secret key"
        yield Keys(base=base, owner=owner, server=server, fpr=fpr, sign_only=sign_only, decoy=decoy)
    finally:
        for home in (owner, server):
            subprocess.run(["gpgconf", "--homedir", str(home), "--kill", "all"], capture_output=True, timeout=60)
        shutil.rmtree(base, ignore_errors=True)


# --- Scratch data directory ----------------------------------------------------------------------


def _write(path: Path, data: bytes, mode: int = 0o600) -> None:
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    path.write_bytes(data)
    path.chmod(mode)


def _make_data_dir(data: Path) -> None:
    data.mkdir(mode=0o700, parents=True)
    con = sqlite3.connect(data / DB_NAME)
    con.execute("CREATE TABLE heart_rate (id INTEGER PRIMARY KEY, timestamp TEXT NOT NULL, bpm INTEGER, note TEXT)")
    con.executemany(
        "INSERT INTO heart_rate (timestamp, bpm, note) VALUES (?, ?, ?)",
        [(f"2026-11-{1 + i % 28:02d}T{i % 24:02d}:00:00", 50 + i % 40, f"{MARKER}-{i}") for i in range(3000)],
    )
    con.commit()
    con.close()
    os.chmod(data / DB_NAME, 0o600)
    ring_keys = {"version": 1, "rings": {"TESTSERIAL1": {
        "key_hex": TEST_KEY_HEX, "set_at": "2026-12-01T00:00:00.000+00:00", "device_id": "cli",
        "verified_at": None, "offline_copy_confirmed_at": None, "previous": []}}}
    _write(data / "ring_keys.json", json.dumps(ring_keys).encode())
    _write(data / "ring_devices.json", b'{"version": 1, "devices": {}}')
    _write(data / "auth.json", b'{"password_hash": "made-up", "sessions": {}}')
    _write(data / "instance_role", b"scratch\n")
    _write(data / "oura_config.json", b'{"schedule_time": "11:00"}')
    _write(data / "oura_dashboard.json", b'{"dashboard": {"dashboards": [{"id": "mine"}]}}')
    for name in PKI_DIRS:
        (data / name).mkdir(mode=0o700)
    for name, content in {**PKI_FILES, **EXCLUDED_FILES}.items():
        _write(data / name, content)


def _tree(root: Path) -> Dict[str, object]:
    """Every path under root with its type, mode and content, to show that a run changed nothing."""
    found: Dict[str, object] = {}
    if not root.exists():
        return found
    for path in sorted(root.rglob("*")):
        info = path.lstat()
        content = path.read_bytes() if stat.S_ISREG(info.st_mode) else None
        found[str(path.relative_to(root))] = (stat.S_IFMT(info.st_mode), stat.S_IMODE(info.st_mode), content)
    return found


class Scratch:
    def __init__(self, root: Path, keys: Keys) -> None:
        self.root = root
        self.keys = keys
        self.home = root / "home"
        self.data = root / "data"
        self.dest = root / "dest"
        self.tmpdir = root / "tmp"
        self.extra_homes: List[Path] = []
        self.home.mkdir(mode=0o700)
        self.tmpdir.mkdir(mode=0o700)
        _make_data_dir(self.data)
        _write(self.data / "backup_status.json", OLD_STATUS)

    def conf(self, text: str, mode: int = 0o600) -> None:
        _write(self.data / "backup.conf", text.encode(), mode)

    def good_conf(self) -> None:
        self.conf(f"RECIPIENT={self.keys.fpr}\nDEST={self.dest}\n")

    def env(self, **changes: Optional[str]) -> Dict[str, str]:
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(self.home),
            "GNUPGHOME": str(self.keys.server),
            "CRACKED_OURA_DATA_DIR": str(self.data),
            "TMPDIR": str(self.tmpdir),
            "LANG": "C",
        }
        for name, value in changes.items():
            if value is None:
                env.pop(name, None)
            else:
                env[name] = value
        self.check_env(env)
        return env

    def check_env(self, env: Dict[str, str]) -> None:
        """
        RuntimeError unless the environment keeps the script and gpg away from the user's own keyring,
        gpg-agent, backups and data. GNUPGHOME must be set: with HOME alone gpg takes HOME/.gnupg for its
        default home and talks to the user's real gpg-agent socket. GNUPGHOME, HOME and the data directory
        must lie under /tmp, inside this test's scratch directory or the throwaway keys' directory.
        """
        for name in ("HOME", "GNUPGHOME"):
            if not env.get(name):
                raise RuntimeError(f"refusing to run without {name} set to a scratch path")
        _scratch_gnupghome(Path(env["GNUPGHOME"]))
        for name in ("HOME", "GNUPGHOME", "CRACKED_OURA_DATA_DIR"):
            if name in env:
                resolved = Path(os.path.realpath(env[name]))
                inside = resolved.is_relative_to(self.root) or resolved.is_relative_to(self.keys.base)
                if not inside or not resolved.is_relative_to(os.path.realpath("/tmp")):
                    raise RuntimeError(f"refusing to run with {name}={env[name]}: not a scratch path under /tmp")

    def run(self, *args: str, env: Optional[Dict[str, str]] = None, script: Path = SCRIPT, timeout: float = 600):
        env = env if env is not None else self.env()
        self.check_env(env)
        return subprocess.run([str(script), *args], env=env, capture_output=True, text=True, timeout=timeout,
                              cwd=self.root)

    def archives(self, dest: Optional[Path] = None) -> List[Path]:
        return sorted((dest or self.dest).iterdir())

    def home_with(self, gpg_conf: str, source: Optional[Path] = None) -> Path:
        """A copy of a throwaway GnuPG home (the server's, public keys only, by default) with this gpg.conf."""
        source = source or self.keys.server
        home = self.root / f"gnupg-{source.name}"
        shutil.copytree(_scratch_gnupghome(source), home, ignore=shutil.ignore_patterns("S.*", "*.lock", ".#*"))
        home.chmod(0o700)
        (home / "gpg.conf").write_text(gpg_conf)
        self.extra_homes.append(_scratch_gnupghome(home))
        return home


@pytest.fixture
def scratch(tmp_path, keys):
    made = Scratch(tmp_path, keys)
    yield made
    for home in made.extra_homes:
        subprocess.run(["gpgconf", "--homedir", str(home), "--kill", "all"], capture_output=True, timeout=60)


def _restore(keys: Keys, archive: Path, into: Path) -> List[str]:
    """Decrypts with the owner's private key and unpacks into `into`; returns the member names."""
    plain = _gpg(keys.owner, "--pinentry-mode", "loopback", "--passphrase", "", "--quiet", "--decrypt", str(archive))
    into.mkdir(mode=0o700)
    with tarfile.open(fileobj=io.BytesIO(plain.stdout), mode="r:") as tar:
        members = tar.getmembers()
        assert all(member.isfile() or member.isdir() for member in members)
        tar.extractall(into, filter="data")
    return [member.name for member in members]


def _rows(db: Path, where: str = "1") -> list:
    con = sqlite3.connect(db)
    try:
        return con.execute(f"SELECT id, timestamp, bpm, note FROM heart_rate WHERE {where} ORDER BY id").fetchall()
    finally:
        con.close()


def _integrity(db: Path) -> str:
    result = subprocess.run(["sqlite3", str(db), "pragma integrity_check"], capture_output=True, text=True, timeout=60)
    return result.stdout.strip()


def _mode(path: Path) -> int:
    return stat.S_IMODE(path.stat().st_mode)


# --- A successful run ----------------------------------------------------------------------------


def test_round_trip_restores_the_database_and_the_listed_files_only(scratch, keys):
    scratch.good_conf()
    data_before = sorted(p.name for p in scratch.data.iterdir())
    before_ms = int(time.time() * 1000)
    result = scratch.run()
    after_ms = int(time.time() * 1000)
    assert result.returncode == 0, result.stderr

    archives = scratch.archives()
    assert len(archives) == 1 and ARCHIVE_RE.match(archives[0].name), archives
    archive = archives[0]
    assert _mode(scratch.dest) == 0o700
    assert _mode(archive) == 0o600

    status_path = scratch.data / "backup_status.json"
    status = json.loads(status_path.read_text())
    assert set(status) == {"last_ok_at_ms", "archive", "dest_same_filesystem"}
    assert status["archive"] == archive.name
    # DEST and the data directory are both under tmp_path: one filesystem (K 10 asks for another disk).
    assert status["dest_same_filesystem"] is True
    assert "same filesystem as the data directory" in result.stderr
    assert isinstance(status["last_ok_at_ms"], int) and before_ms <= status["last_ok_at_ms"] <= after_ms
    assert _mode(status_path) == 0o600

    # Only ciphertext left the data directory, and the server cannot read it back.
    raw = archive.read_bytes()
    assert MARKER.encode() not in raw and b"SQLite format 3" not in raw and TEST_KEY_HEX.encode() not in raw
    assert b"WPB-TEST-CA-KEY" not in raw
    assert _gpg(keys.server, "--decrypt", str(archive), check=False).returncode != 0

    restored = scratch.root / "restore"
    names = _restore(keys, archive, restored)
    assert sorted(names) == sorted([DB_NAME, *LISTED_FILES, *PKI_DIRS, *PKI_FILES])
    assert _integrity(restored / DB_NAME) == "ok"
    assert _rows(restored / DB_NAME) == _rows(scratch.data / DB_NAME)
    assert len(_rows(restored / DB_NAME)) == 3000
    for name in (*LISTED_FILES, *PKI_FILES):
        assert (restored / name).read_bytes() == (scratch.data / name).read_bytes(), name
    for name in PKI_FILES:
        assert _mode(restored / name) == 0o600, name
    key_hex = json.loads((restored / "ring_keys.json").read_text())["rings"]["TESTSERIAL1"]["key_hex"]
    assert hashlib.sha256(bytes.fromhex(key_hex)).hexdigest()[:16] == TEST_KEY_FINGERPRINT

    # Nothing else was written: the data directory holds the same names (the status file was there
    # before), no private directory is left, DEST holds no partial file, TMPDIR was not used.
    assert sorted(p.name for p in scratch.data.iterdir()) == data_before
    assert [p.name for p in scratch.dest.iterdir()] == [archive.name]
    assert list(scratch.tmpdir.iterdir()) == []
    assert archive.name in result.stdout


def test_snapshot_holds_committed_wal_transactions_and_no_uncommitted_ones(scratch, keys):
    db = scratch.data / DB_NAME
    writer = sqlite3.connect(db, isolation_level=None)
    writer.execute("PRAGMA journal_mode=WAL")
    writer.execute("PRAGMA wal_autocheckpoint=0")
    writer.execute("BEGIN")
    writer.executemany(
        "INSERT INTO heart_rate (timestamp, bpm, note) VALUES (?, ?, ?)",
        [("2026-12-01T00:00:00", 61, "committed-in-wal")] * 50,
    )
    writer.execute("COMMIT")
    # The committed rows are only in the WAL file: a raw copy of the database file would lose them.
    raw_copy = scratch.root / "raw-copy" / DB_NAME
    raw_copy.parent.mkdir(mode=0o700)
    shutil.copyfile(db, raw_copy)
    assert _rows(raw_copy, "note = 'committed-in-wal'") == []

    other = sqlite3.connect(db, isolation_level=None)
    other.execute("BEGIN IMMEDIATE")
    other.execute("INSERT INTO heart_rate (timestamp, bpm, note) VALUES ('2026-12-02T00:00:00', 62, 'uncommitted')")
    scratch.good_conf()
    try:
        result = scratch.run()  # while the server's connections are open, one inside a write transaction
    finally:
        other.execute("ROLLBACK")
        other.close()
        writer.close()
    assert result.returncode == 0, result.stderr

    restored = scratch.root / "restore"
    _restore(keys, scratch.archives()[0], restored)
    assert _integrity(restored / DB_NAME) == "ok"
    assert len(_rows(restored / DB_NAME, "note = 'committed-in-wal'")) == 50
    assert _rows(restored / DB_NAME, "note = 'uncommitted'") == []


def test_snapshot_waits_for_a_write_lock_instead_of_failing(scratch, keys):
    """Rollback-journal mode (the server's mode today): an exclusive lock held at the start is waited out."""
    db = scratch.data / DB_NAME
    locked = threading.Event()
    committed_at: List[float] = []

    def hold_lock() -> None:
        con = sqlite3.connect(db, isolation_level=None)
        con.execute("BEGIN EXCLUSIVE")
        con.execute("INSERT INTO heart_rate (timestamp, bpm, note) VALUES ('2026-12-03T00:00:00', 63, 'held')")
        locked.set()
        time.sleep(3)
        con.execute("COMMIT")
        committed_at.append(time.monotonic())
        con.close()

    holder = threading.Thread(target=hold_lock)
    holder.start()
    assert locked.wait(30)
    scratch.good_conf()
    try:
        result = scratch.run()
        finished = time.monotonic()
    finally:
        holder.join(30)
    assert result.returncode == 0, result.stderr
    assert committed_at and finished >= committed_at[0]
    restored = scratch.root / "restore"
    _restore(keys, scratch.archives()[0], restored)
    assert len(_rows(restored / DB_NAME, "note = 'held'")) == 1


def test_snapshot_finishes_while_a_writer_commits_every_100_ms(scratch, keys):
    """
    Audit server-data-safety-1: `sqlite3 .backup` copies 100 pages per step and starts over whenever another
    connection commits, so under steady ring writes it never ended. 120,000 pages of 512 bytes take about 0.2 s
    to copy, longer than the gap between two commits.
    """
    db = scratch.data / DB_NAME
    con = sqlite3.connect(db, isolation_level=None)
    con.execute("PRAGMA page_size=512")
    con.execute("VACUUM")
    con.execute("CREATE TABLE filler (id INTEGER PRIMARY KEY, pad BLOB)")
    con.execute("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 120000) "
                "INSERT INTO filler (pad) SELECT zeroblob(400) FROM n")
    con.close()
    # (b) by ordering: tar runs after the snapshot (backup-data.sh), and this shim lets it start only once a
    # commit that began after tar was called has ended. A snapshot that kept the writer out makes it give up.
    shims, tar_called, tar_may_go = scratch.root / "bin", scratch.root / "tar-called", scratch.root / "tar-may-go"
    shims.mkdir()
    _write(shims / "tar", (
        "#!/bin/bash\n"
        f": > {shlex.quote(str(tar_called))}\n"
        "for _ in $(seq 3000); do\n"
        f"    [ -e {shlex.quote(str(tar_may_go))} ] && exec {shlex.quote(shutil.which('tar'))} \"$@\"\n"
        "    sleep 0.01\n"
        "done\n"
        "echo 'tar shim: no writer commit began and ended after tar was called, within 30 s' >&2\n"
        "exit 1\n").encode(), 0o700)
    stop, committed = threading.Event(), threading.Event()
    commits: List[Tuple[float, float]] = []  # (began, committed)
    errors: List[BaseException] = []

    def write() -> None:
        try:
            writer = sqlite3.connect(db, isolation_level=None, timeout=30)
            try:
                while not stop.is_set():
                    began, after_tar = time.monotonic(), tar_called.exists()
                    writer.execute(
                        "INSERT INTO heart_rate (timestamp, bpm, note) VALUES ('2026-12-04T00:00:00', 64, 'w')")
                    commits.append((began, time.monotonic()))
                    committed.set()
                    if after_tar:
                        tar_may_go.touch()
                    time.sleep(0.1)
            finally:
                writer.close()
        except BaseException as error:  # a writer that died would make the run look fast for the wrong reason
            errors.append(error)
        committed.set()

    thread = threading.Thread(target=write)
    thread.start()
    scratch.good_conf()
    # Ordering, not a count per second: when the disk is busy a commit takes over a second, about as long as a run.
    committed.wait(60)
    try:
        started = time.monotonic()
        result = scratch.run(env=scratch.env(PATH=f"{shims}:{os.environ.get('PATH', '/usr/bin:/bin')}"), timeout=120)
        finished = time.monotonic()
        deadline = finished + 60
        while thread.is_alive() and not (commits and commits[-1][1] > finished) and time.monotonic() < deadline:
            time.sleep(0.01)
    except subprocess.TimeoutExpired:
        pytest.fail("the snapshot did not finish within 120 s while a writer committed every 100 ms")
    finally:
        stop.set()
        thread.join(30)
    assert not thread.is_alive() and errors == [], errors
    assert result.returncode == 0, result.stderr
    assert tar_may_go.exists()  # the shim ran, so the commit after the snapshot happened inside the run
    # The writer committed before the run and after it, and was committing while it ran.
    assert commits[0][1] < started and commits[-1][1] > finished
    assert any(began <= finished and done >= started for began, done in commits)
    restored = scratch.root / "restore"
    _restore(keys, scratch.archives()[0], restored)
    assert _integrity(restored / DB_NAME) == "ok"
    assert len(_rows(restored / DB_NAME, "note = 'w'")) >= 1
    assert len(_rows(restored / DB_NAME, "note LIKE 'WPB%'")) == 3000


def test_default_destination_is_created_0700_under_home(scratch, keys):
    scratch.conf(f"RECIPIENT={keys.fpr}\n")
    result = scratch.run()
    assert result.returncode == 0, result.stderr
    dest = scratch.home / "backups" / "cracked-oura"
    assert _mode(scratch.home / "backups") == 0o700 and _mode(dest) == 0o700
    archives = scratch.archives(dest)
    assert len(archives) == 1 and ARCHIVE_RE.match(archives[0].name)
    assert json.loads((scratch.data / "backup_status.json").read_text())["archive"] == archives[0].name


def test_default_data_directory_is_the_linux_one_under_home(scratch, keys):
    data = scratch.home / ".local" / "share" / "CrackedOura"
    _make_data_dir(data)
    _write(data / "backup.conf", f"RECIPIENT={keys.fpr}\nDEST=~/elsewhere\n".encode())
    result = scratch.run(env=scratch.env(CRACKED_OURA_DATA_DIR=None))
    assert result.returncode == 0, result.stderr
    assert len(scratch.archives(scratch.home / "elsewhere")) == 1
    assert (data / "backup_status.json").exists()
    assert (scratch.data / "backup_status.json").read_bytes() == OLD_STATUS


@pytest.mark.parametrize(
    "recipient",
    ["spaced lower case", "quoted with 0x"],
)
def test_fingerprint_may_be_written_as_gpg_prints_it(scratch, keys, recipient):
    spaced = " ".join(keys.fpr[i:i + 4] for i in range(0, 40, 4))
    value = spaced.lower() if recipient == "spaced lower case" else f'"0x{keys.fpr}"'
    scratch.conf(f"# the owner's backup key\nRECIPIENT = {value}\n\nDEST='{scratch.dest}'\n")
    result = scratch.run()
    assert result.returncode == 0, result.stderr
    assert len(scratch.archives()) == 1


def test_a_dest_on_another_filesystem_gets_no_warning(scratch, keys):
    if not os.path.isdir("/dev/shm"):
        pytest.skip("needs /dev/shm")
    dest = Path(tempfile.mkdtemp(prefix="wpb-test-dest-", dir="/dev/shm"))
    try:
        if os.stat(dest).st_dev == os.stat(scratch.data).st_dev:
            pytest.skip("/dev/shm is on the same filesystem as /tmp here")
        scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={dest}\n")
        check = scratch.run("--check")
        result = scratch.run()
        status = json.loads((scratch.data / "backup_status.json").read_text())
    finally:
        shutil.rmtree(dest, ignore_errors=True)
    assert check.returncode == 0 and "same filesystem" not in check.stderr, check
    assert result.returncode == 0 and "same filesystem" not in result.stderr, result.stderr
    assert status["dest_same_filesystem"] is False


def test_check_warns_when_dest_is_on_the_data_filesystem(scratch, keys):
    scratch.good_conf()  # DEST does not exist yet: its nearest existing parent is judged
    result = scratch.run("--check")
    assert result.returncode == 0, result.stderr
    assert f"DEST ({scratch.dest}) is on the same filesystem as the data directory" in result.stderr


def test_check_warns_when_dest_is_in_a_btrfs_subvolume_of_the_data_filesystem(scratch, keys):
    """Audit: a btrfs subvolume has a device number of its own, so comparing device numbers alone missed it."""
    btrfs = shutil.which("btrfs") or shutil.which("btrfs", path="/usr/sbin:/sbin")
    if not btrfs:
        pytest.skip("needs btrfs-progs")
    subvolume = scratch.root / "subvolume"
    if subprocess.run([btrfs, "subvolume", "create", str(subvolume)], capture_output=True).returncode != 0:
        pytest.skip("the scratch directory is not on btrfs")
    try:
        assert os.stat(subvolume).st_dev != os.stat(scratch.data).st_dev
        scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={subvolume / 'dest'}\n")
        result = scratch.run("--check")
    finally:
        os.rmdir(subvolume)  # an empty subvolume goes like a directory
    assert result.returncode == 0, result.stderr
    assert f"DEST ({subvolume / 'dest'}) is on the same filesystem as the data directory" in result.stderr


def test_missing_listed_files_are_skipped(scratch, keys):
    shutil.rmtree(scratch.data / "pki")
    for name in LISTED_FILES:
        (scratch.data / name).unlink()
    scratch.good_conf()
    result = scratch.run()
    assert result.returncode == 0, result.stderr
    assert _restore(keys, scratch.archives()[0], scratch.root / "restore") == [DB_NAME]


def test_two_runs_in_a_row_keep_both_archives(scratch, keys):
    scratch.good_conf()
    first = scratch.run()
    second = scratch.run()
    assert first.returncode == 0 and second.returncode == 0, (first.stderr, second.stderr)
    archives = scratch.archives()
    assert len(archives) == 2
    assert json.loads((scratch.data / "backup_status.json").read_text())["archive"] == archives[-1].name
    for index, archive in enumerate(archives):
        assert _integrity(_restore_db(keys, archive, scratch.root / f"restore-{index}")) == "ok"


def _restore_db(keys: Keys, archive: Path, into: Path) -> Path:
    _restore(keys, archive, into)
    return into / DB_NAME


def test_files_left_by_a_killed_run_are_removed_by_exact_name(scratch, keys):
    """A run killed by SIGKILL leaves its private directory, its status temp file and its partial archive."""
    scratch.dest.mkdir(mode=0o700)
    stale = [scratch.data / ".backup-tmp.AbC123", scratch.data / ".backup_status.json.XyZ789",
             scratch.dest / ".cracked-oura-20261201T000000Z.tar.gpg.partial.Qw3rTy"]
    _write(stale[0] / DB_NAME, b"plaintext left by a killed run")
    _write(stale[1], b'{"last_ok_at_ms": 5')
    _write(stale[2], b"half an archive")
    kept = [scratch.data / ".backup-tmp.not-ours" / "file", scratch.data / ".backup-tmp.AbC1234" / "file",
            scratch.data / ".backup_status.json.keep",
            scratch.data / ".backup_status.json.AbC1234", scratch.dest / ".cracked-oura-notes.partial.AbC123",
            scratch.dest / ".cracked-oura-20261201T000000Z.tar.gpg.partial.AbC1234",
            scratch.dest / "cracked-oura-20261201T000000Z.tar.gpg.partial.AbC123"]
    for path in kept:
        _write(path, b"not left by this script")
    # Symbolic links named exactly like what a killed run leaves: the script never makes one, so each stays,
    # and so does what it points to.
    target_dir, target_file = scratch.root / "link-target-dir", scratch.root / "link-target-file"
    _write(target_dir / "file", b"not left by this script")
    _write(target_file, b"not left by this script")
    links = {scratch.data / ".backup-tmp.Sym123": target_dir, scratch.data / ".backup_status.json.Sym456": target_file,
             scratch.dest / ".cracked-oura-20261201T000000Z.tar.gpg.partial.Sym789": target_file}
    for link, target in links.items():
        link.symlink_to(target)
    scratch.good_conf()
    result = scratch.run()
    assert result.returncode == 0, result.stderr
    for path in stale:
        assert not os.path.lexists(path), path
    for path in kept + [target_dir / "file", target_file]:
        assert path.read_bytes() == b"not left by this script", path
    for link, target in links.items():
        assert link.is_symlink() and link.readlink() == target, link


# A `date` stub body: the archive name's stamp is always 20261208T120000Z; every other use of date is real.
FROZEN_ARCHIVE_STAMP = 'if [ "$1" = -u ] && [ "$2" = +%Y%m%dT%H%M%SZ ]; then echo 20261208T120000Z; exit 0; fi\n'


def _second_data_dir(s: Scratch) -> Path:
    """Another data directory backing up to the same DEST, told apart by one row."""
    data2 = s.root / "data2"
    _make_data_dir(data2)
    con = sqlite3.connect(data2 / DB_NAME)
    con.execute("INSERT INTO heart_rate (timestamp, bpm, note) VALUES ('2026-12-05T00:00:00', 65, 'DATA-DIR-2')")
    con.commit()
    con.close()
    _write(data2 / "backup_status.json", OLD_STATUS)
    _write(data2 / "backup.conf", f"RECIPIENT={s.keys.fpr}\nDEST={s.dest}\n".encode())
    return data2


def _is_second(keys: Keys, archive: Path, into: Path) -> bool:
    _restore(keys, archive, into)
    return len(_rows(into / DB_NAME, "note = 'DATA-DIR-2'")) == 1


def _run_both(s: Scratch, data2: Path, **changes: str):
    env1 = s.env(**changes)
    env2 = s.env(CRACKED_OURA_DATA_DIR=str(data2), **changes)
    procs = [subprocess.Popen([str(SCRIPT)], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                              cwd=s.root) for env in (env1, env2)]
    outputs = [proc.communicate(timeout=600) for proc in procs]
    return [(proc.returncode, out, err) for proc, (out, err) in zip(procs, outputs)]


def test_two_data_directories_sharing_dest_in_the_same_second_never_overwrite(scratch, keys):
    """
    The clock is frozen, so both runs name their archive alike, and encryption is slowed, so both would
    check the name before either renames. One run stores its archive; the other must fail, not replace it.
    """
    data2 = _second_data_dir(scratch)
    scratch.good_conf()
    _stub(scratch, "date", FROZEN_ARCHIVE_STAMP)
    slow = _stub(scratch, "gpg", 'for arg in "$@"; do if [ "$arg" = --encrypt ]; then sleep 1.5; fi; done\n')
    results = _run_both(scratch, data2, **slow)
    assert sorted(code for code, _, _ in results) == [0, 1], results
    archives = scratch.archives()
    assert [p.name for p in archives] == ["cracked-oura-20261208T120000Z.tar.gpg"]
    winner = 0 if results[0][0] == 0 else 1
    assert "already exists" in results[1 - winner][2]
    statuses = [json.loads((d / "backup_status.json").read_text()) for d in (scratch.data, data2)]
    assert statuses[winner]["archive"] == archives[0].name
    assert (scratch.data, data2)[1 - winner].joinpath("backup_status.json").read_bytes() == OLD_STATUS
    assert _is_second(keys, archives[0], scratch.root / "restore") == (winner == 1)
    assert [p for p in scratch.dest.iterdir() if p.name.startswith(".")] == []


def test_an_archive_name_taken_while_encrypting_is_not_replaced(scratch, keys):
    """Something outside the DEST lock creates the archive's name while gpg runs: it is left as it is."""
    scratch.good_conf()
    taken = scratch.dest / "cracked-oura-20261208T120000Z.tar.gpg"
    _stub(scratch, "date", FROZEN_ARCHIVE_STAMP)
    env = _stub(scratch, "gpg", f'for a in "$@"; do if [ "$a" = --encrypt ]; then echo theirs > "{taken}"; fi; done\n')
    result = scratch.run(env=scratch.env(**env))
    assert result.returncode == 1, result.stderr
    assert "nothing was overwritten" in result.stderr
    assert taken.read_text() == "theirs\n"
    assert [p.name for p in scratch.dest.iterdir()] == [taken.name]  # no partial file left
    assert (scratch.data / "backup_status.json").read_bytes() == OLD_STATUS


def test_two_data_directories_sharing_dest_both_store_their_own_archive(scratch, keys):
    data2 = _second_data_dir(scratch)
    scratch.good_conf()
    results = _run_both(scratch, data2)
    assert [code for code, _, _ in results] == [0, 0], results
    assert len(scratch.archives()) == 2
    for index, data in enumerate((scratch.data, data2)):
        archive = scratch.dest / json.loads((data / "backup_status.json").read_text())["archive"]
        assert _is_second(keys, archive, scratch.root / f"restore-{index}") == (data == data2)


def test_a_run_waits_for_the_lock_on_dest(scratch, keys):
    scratch.dest.mkdir(mode=0o700)
    scratch.good_conf()
    fd = os.open(scratch.dest, os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        proc = subprocess.Popen([str(SCRIPT)], env=scratch.env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True, cwd=scratch.root)
        time.sleep(2)
        waiting = proc.poll() is None
        written = list(scratch.dest.iterdir())
    finally:
        os.close(fd)
    out, err = proc.communicate(timeout=600)
    assert waiting and written == [], (out, err)
    assert proc.returncode == 0, err
    assert len(scratch.archives()) == 1


def test_the_pki_check_and_copy_wait_while_oura_access_holds_its_lock(scratch, keys):
    """
    Audit: oura-access.sh changes pki/ under an exclusive flock on pki/state.lock (never as root). The check of
    pki/ and its copy take the same lock, shared, so neither sees a change halfway, and nothing is written while
    they wait.
    """
    scratch.good_conf()
    data_before = _tree(scratch.data)
    fd = os.open(scratch.data / "pki" / "state.lock", os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        proc = subprocess.Popen([str(SCRIPT)], env=scratch.env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True, cwd=scratch.root)
        time.sleep(3)
        waiting = proc.poll() is None
        written = scratch.dest.exists() or _tree(scratch.data) != data_before
    finally:
        os.close(fd)
    out, err = proc.communicate(timeout=600)
    assert waiting and not written, (out, err)
    assert proc.returncode == 0, err
    assert len(scratch.archives()) == 1


# --- Retention (amendment 16 B) -------------------------------------------------------------------


def _old_archive(dest: Path, stamp: str) -> Path:
    """A stand-in for an older archive: pruning goes by name only, never by content."""
    path = dest / f"cracked-oura-{stamp}.tar.gpg"
    _write(path, f"old archive {stamp}".encode())
    return path


OLD_STAMPS = ("20260101T000000Z", "20260102T000000Z", "20260103T000000Z", "20260104T000000Z")


def test_keep_3_with_five_archives_removes_the_two_oldest(scratch, keys):
    scratch.dest.mkdir(mode=0o700)
    old = [_old_archive(scratch.dest, stamp) for stamp in OLD_STAMPS]
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nKEEP=3\n")
    result = scratch.run()
    assert result.returncode == 0, result.stderr
    names = [p.name for p in scratch.archives()]
    new = json.loads((scratch.data / "backup_status.json").read_text())["archive"]
    assert names == sorted([old[2].name, old[3].name, new])
    assert "pruned 2 old archives" in result.stdout


def test_keep_3_with_two_archives_removes_nothing(scratch, keys):
    scratch.dest.mkdir(mode=0o700)
    old = _old_archive(scratch.dest, OLD_STAMPS[0])
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nKEEP=3\n")
    result = scratch.run()
    assert result.returncode == 0, result.stderr
    assert old.exists() and len(scratch.archives()) == 2
    assert "pruned" not in result.stdout


def test_keep_defaults_to_30(scratch, keys):
    scratch.dest.mkdir(mode=0o700)
    old = [_old_archive(scratch.dest, f"202601{day:02d}T000000Z") for day in range(1, 31)]
    scratch.good_conf()
    result = scratch.run()
    assert result.returncode == 0, result.stderr
    assert not old[0].exists() and all(p.exists() for p in old[1:])
    assert len(scratch.archives()) == 30


@pytest.mark.parametrize("line, kept", [("", 30), ("KEEP=\n", 30), ("KEEP=''\n", 30), ("KEEP=007\n", 7),
                                        ("KEEP=999999\n", 999999), ("KEEP=0999999\n", 999999)])
def test_keep_values_that_are_accepted(scratch, keys, line, kept):
    """An empty KEEP means the default; 999999 is the largest accepted (1000000 is refused, see the refusals)."""
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\n{line}")
    result = scratch.run("--check")
    assert result.returncode == 0, result.stderr
    assert f"keeps the newest {kept} archives" in result.stdout


def test_pruning_touches_only_regular_files_with_the_exact_archive_name(scratch, keys):
    scratch.dest.mkdir(mode=0o700)
    outside = scratch.root / "outside-target"
    _write(outside, b"must survive")
    others = {
        "cracked-oura-notes.txt": "file",
        "cracked-oura-20200101T000000Z.tar.gpg.partial": "file",
        "cracked-oura-2020010T000000Z.tar.gpg": "file",  # 7 digits
        "cracked-oura-20200101T000000Z.tar.gpg.bak": "file",
        "cracked-oura-20200101T000000Z.tar.gpg.copy.tar.gpg": "file",  # the archive name, then more
        "Cracked-Oura-20200101T000000Z.tar.gpg": "file",
        "x-cracked-oura-20200101T000000Z.tar.gpg": "file",
        "cracked-oura-19990101T000000Z.tar.gpg": "symlink",  # the oldest name, but a symlink
        "cracked-oura-19990102T000000Z.tar.gpg": "directory",
    }
    for name, kind in others.items():
        if kind == "file":
            _write(scratch.dest / name, b"not an archive")
        elif kind == "symlink":
            (scratch.dest / name).symlink_to(outside)
        else:
            (scratch.dest / name).mkdir(mode=0o700)
    old = _old_archive(scratch.dest, OLD_STAMPS[0])
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nKEEP=1\n")
    result = scratch.run()
    assert result.returncode == 0, result.stderr
    assert not old.exists()
    for name in others:
        assert os.path.lexists(scratch.dest / name), name
    assert outside.read_bytes() == b"must survive"


def test_a_failed_run_prunes_nothing(scratch, keys):
    scratch.dest.mkdir(mode=0o700)
    old = [_old_archive(scratch.dest, stamp) for stamp in OLD_STAMPS]
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nKEEP=1\n")
    result = scratch.run(env=scratch.env(**_failing_gpg(scratch)))
    assert result.returncode == 1, result.stderr
    assert scratch.archives() == old


def test_never_prunes_the_new_archive_or_a_later_named_one(scratch, keys):
    """A clock that was once ahead left a later-named archive: both it and the new one stay."""
    scratch.dest.mkdir(mode=0o700)
    future = _old_archive(scratch.dest, "20991231T000000Z")
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nKEEP=1\n")
    result = scratch.run()
    assert result.returncode == 0, result.stderr
    new = json.loads((scratch.data / "backup_status.json").read_text())["archive"]
    assert [p.name for p in scratch.archives()] == sorted([new, future.name])


def test_later_named_archives_are_neither_pruned_nor_counted(scratch, keys):
    """
    Amendment 19 B: a clock that was once ahead left three later-named archives. Ten daily runs with KEEP=3
    leave the three newest correctly named archives and the three later-named ones. (Counting the
    later-named ones toward KEEP would leave only the newest correctly named archive.)
    """
    scratch.dest.mkdir(mode=0o700)
    later = [_old_archive(scratch.dest, f"202701{day:02d}T000000Z") for day in (1, 2, 3)]
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nKEEP=3\n")
    daily = _stub(scratch, "date",
                  'if [ "$1" = -u ] && [ "$2" = +%Y%m%dT%H%M%SZ ]; then echo "$WPB_TEST_STAMP"; exit 0; fi\n')
    written = []
    for day in range(1, 11):
        stamp = f"202612{day:02d}T043000Z"
        result = scratch.run(env=scratch.env(WPB_TEST_STAMP=stamp, **daily))
        assert result.returncode == 0, (day, result.stderr)
        written.append(f"cracked-oura-{stamp}.tar.gpg")
    assert [p.name for p in scratch.archives()] == sorted(written[-3:] + [p.name for p in later])
    assert "pruned 1 old archive; 3 kept, plus 3 named later than the new one (not counted)" in result.stdout
    assert json.loads((scratch.data / "backup_status.json").read_text())["archive"] == written[-1]


@pytest.mark.parametrize("failing", [0, 1])
def test_a_pruning_error_stops_pruning_and_the_run_still_succeeds(scratch, keys, failing):
    """
    Three old archives and KEEP=1, so all three are due; deleting old archive number `failing` fails.
    Those before it are deleted, it and every later one stay, and the count deleted is still printed.
    """
    scratch.dest.mkdir(mode=0o700)
    old = [_old_archive(scratch.dest, stamp) for stamp in OLD_STAMPS[:3]]
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nKEEP=1\n")
    failing_rm = _stub(scratch, "rm", f'case "$*" in *{old[failing].name}) exit 1 ;; esac\n')
    result = scratch.run(env=scratch.env(**failing_rm))
    assert result.returncode == 0, result.stderr
    assert f"could not delete the old archive {old[failing]}; pruning stopped" in result.stderr
    assert [path.exists() for path in old] == [index >= failing for index in range(3)]
    if failing == 1:
        assert "pruned 1 old archive; 3 kept" in result.stdout
    else:
        assert "pruned" not in result.stdout
    status = json.loads((scratch.data / "backup_status.json").read_text())
    assert (scratch.dest / status["archive"]).exists()
    assert status["archive"] not in [path.name for path in old]

# --- Refusals: nothing is written anywhere -------------------------------------------------------


def _refusal_cases():
    return {
        "no backup.conf": (lambda s: None, "backup.conf"),
        "RECIPIENT empty": (lambda s: s.conf(f"RECIPIENT=\nDEST={s.dest}\n"), "RECIPIENT is not set"),
        "RECIPIENT missing": (lambda s: s.conf(f"DEST={s.dest}\n"), "RECIPIENT is not set"),
        "short key id": (lambda s: s.conf(f"RECIPIENT={s.keys.fpr[-16:]}\n"), "full fingerprint"),
        "e-mail": (lambda s: s.conf("RECIPIENT=wpb-test@example.invalid\n"), "full fingerprint"),
        "key not in keyring": (lambda s: s.conf(f"RECIPIENT={'A1' * 20}\nDEST={s.dest}\n"), "not in the GnuPG keyring"),
        "key cannot encrypt": (
            lambda s: s.conf(f"RECIPIENT={s.keys.sign_only}\nDEST={s.dest}\n"), "no usable encryption"),
        "unknown setting": (lambda s: s.conf(f"RECIPIENT={s.keys.fpr}\nRETAIN=7\n"), "unknown setting RETAIN"),
        "KEEP zero": (lambda s: s.conf(f"RECIPIENT={s.keys.fpr}\nKEEP=0\n"), "KEEP"),
        "KEEP negative": (lambda s: s.conf(f"RECIPIENT={s.keys.fpr}\nKEEP=-1\n"), "KEEP"),
        "KEEP not a number": (lambda s: s.conf(f"RECIPIENT={s.keys.fpr}\nKEEP=ten\n"), "KEEP"),
        "KEEP fraction": (lambda s: s.conf(f"RECIPIENT={s.keys.fpr}\nKEEP=1.5\n"), "KEEP"),
        "KEEP too large": (lambda s: s.conf(f"RECIPIENT={s.keys.fpr}\nKEEP=1000000\n"), "KEEP"),
        "KEEP zeros": (lambda s: s.conf(f"RECIPIENT={s.keys.fpr}\nKEEP=0000000\n"), "KEEP"),
        "setting twice": (lambda s: s.conf(f"RECIPIENT={s.keys.fpr}\nRECIPIENT={s.keys.fpr}\n"), "set twice"),
        "not NAME=value": (lambda s: s.conf(f"RECIPIENT {s.keys.fpr}\n"), "expected NAME=value"),
        "conf writable by others": (lambda s: s.conf(f"RECIPIENT={s.keys.fpr}\n", 0o620), "writable by other users"),
        "DEST inside the data directory": (
            lambda s: s.conf(f"RECIPIENT={s.keys.fpr}\nDEST={s.data}/backups\n"), "inside the data directory"),
        "DEST is the data directory": (
            lambda s: s.conf(f"RECIPIENT={s.keys.fpr}\nDEST={s.data}\n"), "inside the data directory"),
        "DEST relative": (lambda s: s.conf(f"RECIPIENT={s.keys.fpr}\nDEST=backups\n"), "absolute path"),
        "DEST is a file": (
            lambda s: (s.conf(f"RECIPIENT={s.keys.fpr}\nDEST={s.root}/afile\n"), _write(s.root / "afile", b"x")),
            "not a directory"),
        "DEST not writable": (
            lambda s: (s.conf(f"RECIPIENT={s.keys.fpr}\nDEST={s.dest}\n"), s.dest.mkdir(mode=0o700),
                       s.dest.chmod(0o500)),
            "is not writable"),
        "DEST cannot be created": (
            lambda s: (s.conf(f"RECIPIENT={s.keys.fpr}\nDEST={s.root}/read-only/dest\n"),
                       (s.root / "read-only").mkdir(mode=0o500)),
            "cannot create DEST"),
        "DEST writable by others": (
            lambda s: (s.conf(f"RECIPIENT={s.keys.fpr}\nDEST={s.dest}\n"), s.dest.mkdir(mode=0o700),
                       s.dest.chmod(0o777)),
            "writable by other users"),
        "pki is a symlink": (lambda s: (s.good_conf(), _symlinked_pki(s)), "symbolic link"),
        "a symlink in pki": (lambda s: (s.good_conf(), _symlink_in_pki(s)), "not a regular file or directory"),
        "a FIFO in pki": (lambda s: (s.good_conf(), _fifo_in_pki(s)), "not a regular file or directory"),
    }


@pytest.mark.parametrize("case", sorted(_refusal_cases()))
def test_refusal_writes_nothing_and_keeps_the_old_status(scratch, case):
    setup, message = _refusal_cases()[case]
    setup(scratch)
    before = _tree(scratch.root)
    result = scratch.run()
    assert result.returncode == 2, (result.returncode, result.stderr)
    assert message in result.stderr
    assert "refused" in result.stderr and result.stdout == ""
    assert _tree(scratch.root) == before
    assert (scratch.data / "backup_status.json").read_bytes() == OLD_STATUS


def _shell_quoted(text: str) -> str:
    """`text` as bash's `printf %q` writes it: the quoting of the script's hints."""
    return subprocess.run(["bash", "-c", 'printf %q "$1"', "_", text], capture_output=True, text=True,
                          check=True).stdout


@pytest.mark.parametrize("entry, mode, root_name", [("pki/ca.key", 0o000, "plain"), ("pki/devices", 0o600, "plain"),
                                                    ("pki/ca.key", 0o000, "it's a dir")],
                         ids=["file", "directory", "quote-in-path"])
def test_a_pki_entry_it_cannot_read_is_refused_with_the_fix(tmp_path, keys, entry, mode, root_name):
    """
    Audit: root-owned files that oura-access.sh left in pki/ under sudo made every backup fail at the copy. An
    entry not owned by the user gets the same refusal; making one needs root, so only unreadable ones run here.
    The fix it prints is not `chown -R`: as root in a directory the user can write, a hard link there would hand
    the user any root-owned file. It skips every file with more than one link and says to stop if one is left.
    WP-O item 18: find starts in pki/ itself, entered by its real path and checked with `pwd -P`, and runs chown
    with -execdir, so no link on the way leads it out of pki/; the paths are quoted as the hints of
    oura-access.sh are. It narrows the fix; it does not stop someone with the owner's uid from racing it.
    """
    root = tmp_path / root_name
    root.mkdir()
    scratch = Scratch(root, keys)
    scratch.good_conf()
    before = _tree(scratch.root)
    path = scratch.data / entry
    original = stat.S_IMODE(path.stat().st_mode)
    path.chmod(mode)
    try:
        results = [scratch.run(*args) for args in (("--check",), ())]
    finally:
        path.chmod(original)
    user = pwd.getpwuid(os.getuid()).pw_name
    pki = _shell_quoted(os.path.realpath(scratch.data / "pki"))
    assert (pki == os.path.realpath(scratch.data / "pki")) == (root_name == "plain")
    fix = (f'cd -- {pki} && [ "$(pwd -P)" = {pki} ] && sudo find . -xdev -user 0 \\( -type d -o -links 1 \\) '
           f"-execdir chown -h -- {user}: {{}} +")
    # Item 19: the command is a line of its own, so the owner can copy exactly that line.
    lines = [f"backup-data: refused: {_shell_quoted(str(path))} is not owned by or not readable for {user}, so pki/ "
             "cannot be backed up."
             " If root owns it (an older oura-access.sh run with sudo), run this line:",
             fix,
             "If anything root owns with more than one link is left after that, stop and look at it; do not chown it."]
    for result in results:
        assert result.returncode == 2 and result.stderr.splitlines()[-3:] == lines, (result.returncode, result.stderr)
    assert _tree(scratch.root) == before

    # Pasted into bash from /, the one line runs find in pki/ itself. No test can be root, so this sudo runs it
    # as this user, with `-user 0` read as this user's uid, an absolute PATH (-execdir refuses a relative entry,
    # and plain sudo's secure_path has none) and a chown that only logs where it ran and on what.
    assert "\n" not in fix
    pki = Path(os.path.realpath(scratch.data / "pki"))
    stub, log, outside = scratch.root / "stub", scratch.root / "chown.log", scratch.root / "outside"
    stub.mkdir()
    (stub / "chown").write_text(f"#!/bin/sh\nprintf '%s\\t%s\\n' \"$PWD\" \"$*\" >> {shlex.quote(str(log))}\n")
    (stub / "chown").chmod(0o755)
    outside.write_text("not pki's\n")
    os.link(outside, pki / "linked")                       # a second link: skipped
    sudo = ('sudo() { local a=() p= x; for x in "$@"; do [ "$p" = -user ] && x=$(id -u); a+=("$x"); p=$x; done; '
            f'PATH={shlex.quote(str(stub))}:/usr/bin:/bin "${{a[@]}}"; }}; ')
    try:
        ran = subprocess.run(["bash", "-c", sudo + fix], capture_output=True, text=True, cwd="/",
                             env={"PATH": "/usr/bin:/bin"})
        assert ran.returncode == 0, ran
        calls = [line.split("\t") for line in log.read_text().splitlines()]
        # pki/ itself is changed, as ./. from pki/; every other name from its own directory.
        assert [str(pki), f"-h -- {user}: ./."] in calls
        changed = set()
        for where, args in calls:
            assert args.startswith(f"-h -- {user}: ./"), args
            changed |= {os.path.normpath(os.path.join(where, name)) for name in args.split(" ")[3:]}
        expected = {str(pki)} | {os.path.join(d, n) for d, dirs, files in os.walk(pki)
                                 for n in dirs + [f for f in files if os.lstat(os.path.join(d, f)).st_nlink == 1]}
        assert changed == expected and str(pki / "linked") not in changed
    finally:
        (pki / "linked").unlink()
    # ... and nowhere else: with a parent of pki/ swapped for a link to a copy, cd lands outside the printed
    # path, `pwd -P` says so, and sudo never runs.
    moved = scratch.root / "data-moved"
    scratch.data.rename(moved)
    scratch.data.symlink_to(moved)
    try:
        ran = subprocess.run(["bash", "-c", sudo + fix], capture_output=True, text=True, cwd="/",
                             env={"PATH": "/usr/bin:/bin"})
    finally:
        scratch.data.unlink()
        moved.rename(scratch.data)
    assert (ran.returncode, ran.stdout) == (1, "") and len(log.read_text().splitlines()) == len(calls), ran


def test_refuses_a_destination_inside_the_repository(scratch, keys):
    inside = REPO / "wpb-test-destination-must-not-be-created"
    assert not inside.exists()
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={inside}\n")
    before = _tree(scratch.root)
    try:
        result = scratch.run()
        created = inside.exists()
    finally:
        shutil.rmtree(inside, ignore_errors=True)
    assert result.returncode == 2 and "inside the repository" in result.stderr, result.stderr
    assert not created
    assert _tree(scratch.root) == before


def test_running_through_a_symlink_finds_the_real_repository(scratch, keys):
    """A link in ~/bin used to make ~ the repository, so the default DEST (~/backups/...) was refused."""
    link = scratch.home / "bin" / "backup-data.sh"
    link.parent.mkdir(mode=0o700)
    link.symlink_to(SCRIPT)
    scratch.conf(f"RECIPIENT={keys.fpr}\n")
    result = scratch.run(script=link)
    assert result.returncode == 0, result.stderr
    assert len(scratch.archives(scratch.home / "backups" / "cracked-oura")) == 1

    inside = REPO / "wpb-test-destination-must-not-be-created"
    assert not inside.exists()
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={inside}\n")
    try:
        result = scratch.run(script=link)
        created = inside.exists()
    finally:
        shutil.rmtree(inside, ignore_errors=True)
    assert result.returncode == 2 and "inside the repository" in result.stderr and not created, result.stderr


@pytest.mark.parametrize("name, via_link", [("data\nwith-a-newline", False), ("data\n", False), ("data\n", True)])
def test_refuses_a_data_directory_path_with_a_newline(scratch, keys, name, via_link):
    """
    A newline at the end is the dangerous one: command substitution drops it, and the path without it is
    another data directory (here the scratch one, set up to back up), which would be backed up instead.
    It is refused when it is in the path given and when it is in the path a symbolic link resolves to.
    """
    data = scratch.root / name
    _make_data_dir(data)
    _write(data / "backup.conf", f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\n".encode())
    given = data
    if via_link:
        given = scratch.root / "link-to-data"
        given.symlink_to(data)
    scratch.good_conf()
    before = _tree(scratch.root)
    result = scratch.run(env=scratch.env(CRACKED_OURA_DATA_DIR=str(given)))
    assert result.returncode == 2 and "newline" in result.stderr, (result.returncode, result.stderr)
    assert _tree(scratch.root) == before


@pytest.mark.parametrize("case", ["HOME ends in a newline, DEST=~", "HOME ends in a newline, DEST=~/bk",
                                  "DEST links to a name ending in a newline"])
def test_refuses_a_home_or_dest_with_a_newline(scratch, keys, case):
    """
    Audit gap-g5-3: command substitution dropped the newline, so the archive went to another directory. With
    DEST=~ only the HOME check stops it: "~" became the scratch HOME's twin without the newline, which exists.
    """
    env = scratch.env()
    if case.startswith("HOME ends in a newline"):
        home = scratch.root / "home\n"
        home.mkdir(mode=0o700)
        env = scratch.env(HOME=str(home))
        scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={case.rsplit('=', 1)[1]}\n")
    else:
        (scratch.root / "target\n").mkdir(mode=0o700)
        (scratch.root / "target").mkdir(mode=0o700)
        (scratch.root / "link").symlink_to(scratch.root / "target\n")
        scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.root / 'link'}\n")
    before = _tree(scratch.root)
    for args in (("--check",), ()):
        result = scratch.run(*args, env=env)
        assert result.returncode == 2 and "newline" in result.stderr, (result.returncode, result.stderr)
    assert _tree(scratch.root) == before


@pytest.mark.parametrize("case", ["read-only DEST", "DEST under a read-only directory"])
def test_check_refuses_a_dest_it_cannot_write(scratch, keys, case):
    if case == "read-only DEST":
        dest = scratch.dest
        dest.mkdir(mode=0o700)
        dest.chmod(0o500)
    else:
        (scratch.root / "read-only").mkdir(mode=0o500)
        dest = scratch.root / "read-only" / "dest"
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={dest}\n")
    before = _tree(scratch.root)
    result = scratch.run("--check")
    assert result.returncode == 2 and "writable" in result.stderr, (result.returncode, result.stderr)
    assert _tree(scratch.root) == before


def test_refuses_a_dest_it_cannot_read(scratch, keys):
    """
    Mode 0300 can be written and entered but not listed, and the run lists DEST (its lock, the files of a
    killed run, pruning). Both --check and the run refuse it before writing anything.
    """
    scratch.dest.mkdir(mode=0o700)
    stale = scratch.data / ".backup-tmp.AbC123"  # what a killed run left: a refused run leaves it too
    _write(stale / DB_NAME, b"plaintext left by a killed run")
    scratch.good_conf()
    scratch.dest.chmod(0o300)
    try:
        before = _tree(scratch.root)
        results = [scratch.run("--check"), scratch.run()]
        after = _tree(scratch.root)
    finally:
        scratch.dest.chmod(0o700)
    for result in results:
        assert result.returncode == 2, (result.returncode, result.stderr)
        assert f"DEST ({scratch.dest}) is not readable" in result.stderr and result.stdout == ""
    assert after == before
    assert list(scratch.dest.iterdir()) == []
    assert (scratch.data / "backup_status.json").read_bytes() == OLD_STATUS


def test_an_existing_dest_readable_by_others_is_tightened_to_0700(scratch, keys):
    scratch.dest.mkdir(mode=0o700)
    scratch.dest.chmod(0o755)
    scratch.good_conf()
    check = scratch.run("--check")
    assert check.returncode == 0 and "tightened to 0700" in check.stdout, check
    assert _mode(scratch.dest) == 0o755  # --check changes nothing
    result = scratch.run()
    assert result.returncode == 0, result.stderr
    assert _mode(scratch.dest) == 0o700


def test_the_environment_helper_refuses_anything_that_could_reach_a_real_keyring(scratch):
    """
    Checked without running gpg or the script: each call must raise before anything runs. The real keyring
    is found from the password database, not from HOME, which may itself be a scratch path under /tmp.
    """
    real_keyring = Path(pwd.getpwuid(os.getuid()).pw_dir) / ".gnupg"
    with pytest.raises(RuntimeError):
        scratch.env(GNUPGHOME=None)
    with pytest.raises(RuntimeError):
        scratch.env(GNUPGHOME=str(real_keyring))
    with pytest.raises(RuntimeError):
        scratch.env(HOME=None)
    with pytest.raises(RuntimeError):
        scratch.check_env({"PATH": "/usr/bin:/bin", "HOME": str(scratch.home)})
    for outside_tmp in (real_keyring, Path("/var/lib/wpb-test-not-a-keyring/.gnupg")):
        with pytest.raises(RuntimeError):
            _scratch_gnupghome(outside_tmp)


def test_check_writes_nothing_and_warns_when_the_private_key_is_here(scratch, keys):
    scratch.good_conf()
    before = _tree(scratch.root)
    result = scratch.run("--check")
    assert result.returncode == 0, result.stderr
    assert keys.fpr in result.stdout and "will be created with mode 0700" in result.stdout
    assert "private key" not in result.stderr
    assert _tree(scratch.root) == before

    result = scratch.run("--check", env=scratch.env(GNUPGHOME=str(keys.owner)))
    assert result.returncode == 0, result.stderr
    assert "private key" in result.stderr
    assert _tree(scratch.root) == before

    # gpg.conf is not read by either listing: one that gpg rejects changes neither result.
    home = scratch.home_with(UNREADABLE_GPG_CONF, source=keys.owner)
    before = _tree(scratch.root)
    result = scratch.run("--check", env=scratch.env(GNUPGHOME=str(home)))
    assert result.returncode == 0, result.stderr
    assert "private key" in result.stderr
    assert _tree(scratch.root) == before


# --- Failures after the checks: exit non-zero, status untouched, nothing plaintext left ----------


def _hold_lock(s: Scratch) -> int:
    """Another backup holds the lock on the data directory."""
    fd = os.open(s.data, os.O_RDONLY)
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    return fd


def _stub(s: Scratch, tool: str, body: str) -> Dict[str, str]:
    """
    Puts a shell script named `tool` first on PATH: it runs `body` (which may exit; $REAL is the real
    tool), then the real tool with the same arguments. Returns the environment change.
    """
    stub_dir = s.root / "stub-bin"
    stub_dir.mkdir(mode=0o700, exist_ok=True)
    real = shutil.which(tool)
    assert real and not real.startswith(str(stub_dir))
    (stub_dir / tool).write_text(f"#!/bin/sh\nREAL=\"{real}\"\n{body}exec \"$REAL\" \"$@\"\n")
    (stub_dir / tool).chmod(0o700)
    return {"PATH": f"{stub_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}"}


def _failing_gpg(s: Scratch) -> Dict[str, str]:
    """A gpg that behaves normally except that encryption writes half an archive and fails."""
    return _stub(
        s, "gpg", 'for arg in "$@"; do if [ "$arg" = --encrypt ]; then printf "half an archive"; exit 2; fi; done\n'
    )


def _corrupt_database(s: Scratch) -> None:
    _write(s.data / DB_NAME, b"not a database " * 1000)


def _symlinked_listed_file(s: Scratch) -> None:
    (s.data / "auth.json").unlink()
    (s.data / "auth.json").symlink_to(s.data / "oura_config.json")


def _symlinked_pki(s: Scratch) -> None:
    shutil.move(s.data / "pki", s.root / "pki-elsewhere")
    (s.data / "pki").symlink_to(s.root / "pki-elsewhere")


def _symlink_in_pki(s: Scratch) -> None:
    (s.data / "pki" / "devices" / "stray.p12").symlink_to(s.data / "auth.json")


def _fifo_in_pki(s: Scratch) -> None:
    os.mkfifo(s.data / "pki" / "devices" / "stray", 0o600)


def _corrupt_last_page(s: Scratch) -> None:
    """Zeroes the page-type byte of the database's last page: VACUUM INTO and quick_check both reject it."""
    db = s.data / DB_NAME
    data = bytearray(db.read_bytes())
    page_size = int.from_bytes(data[16:18], "big") or 65536
    data[len(data) - page_size] = 0
    db.write_bytes(bytes(data))


def _failing_tar(s: Scratch) -> Dict[str, str]:
    """A tar that writes some bytes and fails: gpg still succeeds, so only pipefail catches it."""
    return _stub(s, "tar", 'case " $* " in *" --create "*) printf "a few bytes"; exit 2 ;; esac\n')


def _failing_sync_of_partial(s: Scratch) -> Dict[str, str]:
    return _stub(s, "sync", 'case "$*" in *.partial.*) exit 1 ;; esac\n')


def _failing_status_write(s: Scratch) -> Dict[str, str]:
    return _stub(s, "mktemp", 'case "$*" in *.backup_status.json.*) exit 1 ;; esac\n')


def _add_index(s: Scratch) -> None:
    """An index built after the rows ends the file, so its last page is an index page."""
    con = sqlite3.connect(s.data / DB_NAME)
    con.execute("CREATE INDEX heart_rate_note ON heart_rate (note)")
    con.commit()
    con.close()


def _corrupt_index_page(s: Scratch) -> None:
    _add_index(s)
    _corrupt_last_page(s)


def _damaged_snapshot(s: Scratch) -> Dict[str, str]:
    """
    VACUUM INTO succeeds and its output's last page is then damaged as in _corrupt_last_page: only the
    quick_check of the snapshot can catch that (VACUUM INTO itself refuses a damaged source).
    """
    return _stub(s, "sqlite3", 'case "$*" in *"VACUUM INTO"*) "$REAL" "$@" || exit $?\n'
                 '  ps=$(od -An -tu1 -j16 -N2 oura_database.db | awk \'{ print $1 * 256 + $2 }\')\n'
                 '  printf "\\000" | dd of=oura_database.db bs=1 conv=notrunc 2>/dev/null \\\n'
                 '    seek=$(( $(stat -c %s oura_database.db) - ps ))\n'
                 '  exit 0 ;; esac\n')


def _damaged_snapshot_index_page(s: Scratch) -> Dict[str, str]:
    """The damaged page is an index page: sqlite3 exits 0 and lists the problem instead of failing."""
    _add_index(s)
    return _damaged_snapshot(s)


def _pki_lock_never_given_back(s: Scratch, from_call: int = 1) -> Dict[str, str]:
    """
    oura-access.sh keeps pki/state.lock past the 60 s wait: the shared flock with that bound fails, from its
    `from_call`-th call on (the check of pki/ takes it first, the copy second).
    """
    count = s.root / "stub-bin" / "pki-lock-calls"
    return _stub(s, "flock", f'case " $* " in *" -s -w 60 6 "*)\n'
                             f'  n=$(( $(cat "{count}" 2>/dev/null || echo 0) + 1 )); echo "$n" > "{count}"\n'
                             f'  [ "$n" -lt {from_call} ] || exit 1 ;;\nesac\n')


FAILURE_CASES = {
    "oura-access.sh keeps the pki lock": (_pki_lock_never_given_back, "oura-access.sh has held"),
    "oura-access.sh takes the pki lock before the copy": (
        lambda s: _pki_lock_never_given_back(s, from_call=2), "oura-access.sh has held"),
    "damaged database (table page)": (_corrupt_last_page, "SQLite snapshot"),
    "damaged database (index page)": (_corrupt_index_page, "SQLite snapshot"),
    "snapshot fails quick_check (table page)": (_damaged_snapshot, "failed SQLite's quick_check"),
    "snapshot fails quick_check (index page)": (_damaged_snapshot_index_page, "failed SQLite's quick_check"),
    "tar fails, gpg succeeds": (_failing_tar, "tar or gpg failed"),
    "archive cannot be flushed": (_failing_sync_of_partial, "cannot flush"),
    "database is not SQLite": (_corrupt_database, "SQLite snapshot"),
    "encryption fails": (_failing_gpg, "tar or gpg failed"),
    "listed file is a symlink": (_symlinked_listed_file, "symbolic link"),
    "another backup is running": (_hold_lock, "another backup"),
}


@pytest.mark.parametrize("case", sorted(FAILURE_CASES))
def test_failure_exits_non_zero_and_leaves_the_status_untouched(scratch, case):
    scratch.good_conf()
    setup, message = FAILURE_CASES[case]
    extra = setup(scratch)
    env = scratch.env(**extra) if isinstance(extra, dict) else scratch.env()
    data_before = _tree(scratch.data)
    try:
        result = scratch.run(env=env)
    finally:
        if isinstance(extra, int):
            os.close(extra)
        if scratch.dest.exists():
            scratch.dest.chmod(0o700)
    assert result.returncode == 1, (result.returncode, result.stderr)
    assert message in result.stderr
    assert (scratch.data / "backup_status.json").read_bytes() == OLD_STATUS
    assert _tree(scratch.data) == data_before  # no private directory, no status temp file
    assert not scratch.dest.exists() or list(scratch.dest.iterdir()) == []  # no archive, no partial file
    assert list(scratch.tmpdir.iterdir()) == []


def test_after_the_archive_is_stored_a_failure_still_leaves_the_status_untouched(scratch, keys):
    """The archive is in DEST, then flushing DEST or writing the status fails: exit 1, old status kept."""
    scratch.good_conf()
    failing_sync = _stub(scratch, "sync", f'if [ "$2" = "{scratch.dest}" ]; then exit 1; fi\n')
    result = scratch.run(env=scratch.env(**failing_sync))
    assert result.returncode == 1 and "cannot flush" in result.stderr, result.stderr
    assert (scratch.data / "backup_status.json").read_bytes() == OLD_STATUS
    assert len(scratch.archives()) == 1 and not any(p.name.startswith(".") for p in scratch.dest.iterdir())

    shutil.rmtree(scratch.root / "stub-bin")
    result = scratch.run(env=scratch.env(**_failing_status_write(scratch)))
    assert result.returncode == 1 and "status file" in result.stderr, result.stderr
    assert (scratch.data / "backup_status.json").read_bytes() == OLD_STATUS
    assert not any(p.name.startswith(".backup_status") for p in scratch.data.iterdir())


# --- Which key the archive is encrypted to -------------------------------------------------------------


def _recipient_key_ids(keys: Keys, archive: Path) -> List[str]:
    """
    The key id of each of the archive's public-key packets, read without decrypting (a hidden recipient's
    is 0000000000000000), with the server's own gpg.conf-free home.
    """
    listing = _gpg(keys.server, "--list-only", "--list-packets", str(archive)).stdout.decode()
    packets = [line for line in listing.splitlines() if line.startswith(":pubkey enc packet:")]
    return [re.search(r"keyid ([0-9A-F]{16})", line).group(1) for line in packets]


def _encryption_subkey_id(keys: Keys, fpr: str) -> str:
    listing = _gpg(keys.server, "--with-colons", "--list-keys", fpr).stdout.decode()
    rows = [row.split(":") for row in listing.splitlines()]
    (key_id,) = [row[4] for row in rows if row[0] == "sub" and "e" in row[11]]
    return key_id


@pytest.mark.parametrize("pinned", ["fpr", "decoy"])
def test_encrypts_to_the_pinned_fingerprint_when_two_keys_share_the_user_id(scratch, keys, pinned):
    """gpg given the shared user id picks one of the two; only the fingerprint names the right one."""
    fpr = getattr(keys, pinned)
    scratch.conf(f"RECIPIENT={fpr}\nDEST={scratch.dest}\n")
    result = scratch.run()
    assert result.returncode == 0, result.stderr
    assert _recipient_key_ids(keys, scratch.archives()[0]) == [_encryption_subkey_id(keys, fpr)]


# A gpg.conf line that gpg rejects: any gpg that reads the file exits 2.
UNREADABLE_GPG_CONF = "wpb-test-no-such-option\n"


@pytest.mark.parametrize("gpg_conf", [
    "encrypt-to {decoy}\n", "hidden-encrypt-to {decoy}\n", "group {fpr}={decoy}\n",
    "recipient {decoy}\n", "hidden-recipient {decoy}\n", "recipient-file {decoy_file}\n",
    "hidden-recipient-file {decoy_file}\n", UNREADABLE_GPG_CONF,
])
def test_gpg_conf_cannot_add_or_swap_a_recipient(scratch, keys, gpg_conf):
    """The archive has exactly one public-key packet, for the pinned key, whatever gpg.conf says."""
    decoy_file = scratch.root / "decoy.pub.asc"
    decoy_file.write_bytes(_gpg(keys.server, "--armor", "--export", keys.decoy).stdout)
    home = scratch.home_with(gpg_conf.format(fpr=keys.fpr, decoy=keys.decoy, decoy_file=decoy_file))
    scratch.good_conf()
    result = scratch.run(env=scratch.env(GNUPGHOME=str(home)))
    assert result.returncode == 0, result.stderr
    assert _recipient_key_ids(keys, scratch.archives()[0]) == [_encryption_subkey_id(keys, keys.fpr)]


def test_refuses_when_gpg_lists_more_than_one_key_for_the_fingerprint(scratch, keys):
    scratch.good_conf()
    env = _stub(scratch, "gpg", 'for a in "$@"; do if [ "$a" = --list-keys ]; then out=$("$REAL" "$@") || exit $?; '
                                'printf "%s\\n%s\\n" "$out" "$out"; exit 0; fi; done\n')
    before = _tree(scratch.data)
    result = scratch.run(env=scratch.env(**env))
    assert result.returncode == 2 and "expected exactly one" in result.stderr, result.stderr
    assert _tree(scratch.data) == before and not scratch.dest.exists()


def test_the_archive_name_is_utc_whatever_the_local_zone(scratch, keys):
    scratch.good_conf()
    before = time.time()
    result = scratch.run(env=scratch.env(TZ="Pacific/Kiritimati"))  # UTC+14
    after = time.time()
    assert result.returncode == 0, result.stderr
    stamp = re.fullmatch(r"cracked-oura-(\d{8}T\d{6})Z\.tar\.gpg", scratch.archives()[0].name).group(1)
    named = time.mktime(time.strptime(stamp, "%Y%m%dT%H%M%S")) - time.mktime(time.gmtime(0))
    assert before - 2 <= named <= after + 1, (stamp, before, after)


def _run_in_a_terminal(args: List[str], typed: str, env: Dict[str, str], cwd: Path, timeout: float = 120):
    """
    Runs `args` with stdin, stdout and stderr on a new pseudo-terminal, as the owner would at a shell, types
    `typed` into it, and returns the exit code and everything the terminal showed (with the echo of `typed`).
    The child gets its own session, so it can never reach the terminal pytest itself runs in.
    """
    master, slave = pty.openpty()
    try:
        proc = subprocess.Popen(args, stdin=slave, stdout=slave, stderr=slave, env=env, cwd=cwd,
                                start_new_session=True)
    finally:
        os.close(slave)
    shown = b""
    deadline = time.monotonic() + timeout
    try:
        os.write(master, typed.encode())
        while time.monotonic() < deadline:
            ready, _, _ = select.select([master], [], [], max(0.0, deadline - time.monotonic()))
            if not ready:
                continue
            try:
                chunk = os.read(master, 4096)
            except OSError:  # EIO: every copy of the terminal's other end is closed, the child has exited
                break
            if not chunk:
                break
            shown += chunk
    finally:
        os.close(master)
        if proc.poll() is None and time.monotonic() >= deadline:
            proc.kill()
    return proc.wait(timeout=timeout), shown.decode(errors="replace")


def test_the_restored_key_is_what_cli_ring_show_key_prints(scratch, keys):
    """
    The design's acceptance: on the restored directory, `cli ring show-key` prints the live fingerprint.
    show-key runs only in a terminal (its input and output both), so it runs on a pseudo-terminal here.
    """
    scratch.good_conf()
    result = scratch.run()
    assert result.returncode == 0, result.stderr
    restored = scratch.root / "restore"
    _restore(keys, scratch.archives()[0], restored)
    env = scratch.env(CRACKED_OURA_DATA_DIR=str(restored))
    code, shown = _run_in_a_terminal([sys.executable, "-m", "backend.src.cli", "ring", "show-key", "TESTSERIAL1"],
                                     "TESTSERIAL1\n", env=env, cwd=REPO)
    assert code == 0, shown
    assert "Type the serial TESTSERIAL1" in shown
    assert f"fingerprint {TEST_KEY_FINGERPRINT}" in shown
    assert " ".join(TEST_KEY_HEX[i:i + 4] for i in range(0, 32, 4)) in shown


# --- Unit files (written to the repository, never installed by tests) ---------------------------


def _unit(path: Path) -> Dict[str, List[str]]:
    entries: Dict[str, List[str]] = {}
    for line in path.read_text().splitlines():
        if "=" in line and not line.lstrip().startswith(("#", ";")):
            key, _, value = line.partition("=")
            entries.setdefault(key.strip(), []).append(value.strip())
    return entries


def test_unit_files_run_the_script_daily():
    service = _unit(SERVICE_UNIT)
    assert service["Type"] == ["oneshot"]
    assert service["ExecStart"] == ["@REPO@/deploy/backup-data.sh"]
    assert service["UMask"] == ["0077"]
    # Above the 5-minute SQLite wait plus the 20-minute DEST wait, with room for a large database.
    assert service["TimeoutStartSec"] == ["2h"]
    assert "CRACKED_OURA_DATA_DIR" not in " ".join(service.get("Environment", []))  # same default as the server
    timer = _unit(TIMER_UNIT)
    assert timer["OnCalendar"] and timer["Persistent"] == ["true"]
    assert timer["Unit"] == ["cracked-oura-backup.service"]
    assert timer["WantedBy"] == ["timers.target"]
    assert os.access(SCRIPT, os.X_OK)


# --- docs/backup.md -------------------------------------------------------------------------------

DOCS = REPO / "docs" / "backup.md"
DISASTER = REPO / "docs" / "disaster-restore.md"  # backup.md's "Restore onto the server", moved


def test_docs_list_the_settings_files_and_describe_keep_instead_of_an_age_based_prune():
    text = DOCS.read_text()
    table = text[text.index("## What goes into an archive"):text.index("Nothing else from the data directory")]
    for name in (DB_NAME, *LISTED_FILES, "pki/"):
        assert f"| `{name}` |" in table, name
    assert "-mtime" not in text and "-delete" not in text  # no command that deletes archives by age
    assert "`KEEP` is optional and defaults to 30" in text
    assert "An empty `KEEP=` also means 30" in text


def test_no_doc_or_deploy_file_names_the_dropped_live_checkout():
    """
    The service runs from the main checkout. The plan of a separate live checkout (WP0: ~/Oura-live, installed by
    deploy/update-live.sh, which moved the unit and restarted with no backup) was dropped (audit gap-g1-1).
    """
    paths = [REPO / "README.md", *(REPO / "docs").rglob("*"), *(REPO / "deploy").rglob("*")]
    for path in (p for p in paths if p.is_file()):
        text = path.read_text(errors="replace")
        assert "update-live" not in text and "Oura-live" not in text, path


def test_the_restore_test_keeps_its_guards_and_shows_the_key_last():
    """
    Audit critic-key-1..3, ops-3: without pipefail, `test -s` and "both succeeded", a gpg that cannot decrypt (or
    bsdtar on the Mac) still ends in "ok"; show-key prints the key in clear, so it comes after everything the owner
    may send, and before `rm -rf`.
    """
    mac = _section(DOCS.read_text(), "## Test a restore (Mac)")
    for line in ("set -o pipefail\n", 'tar -x -f - -C "$R" && echo "both succeeded"\n',
                 'test -s "$R/oura_database.db" && sqlite3 "$R/oura_database.db" "pragma integrity_check"\n'):
        assert line in mac, line
    assert mac.index("**Pass:**") < mac.index("ring show-key <serial>\n") < mac.index('rm -rf "$R"\n')
    server = _section(DISASTER.read_text(), "## Restore onto the server")
    assert 'mv "$DATA" "$DATA.failed-$(date +%Y%m%d-%H%M%S)" && mkdir -m 700 "$DATA"' in server


MAC_BLOCKS = {  # the first line of every code block the owner runs on the Mac
    "backup.md": ("brew install gnupg", "FPR=$(gpg --with-colons", "( umask 077; gpg --armor --export-secret-keys",
                  "rm cracked-oura-backup-SECRET", "ls ~/.gnupg/openpgp-revocs.d/", 'gpg --armor --export "${FPR:?}"',
                  "rsync -a --ignore-existing", "set -o pipefail\nR=$(mktemp -d)", 'CRACKED_OURA_DATA_DIR="$R"',
                  'rm -rf "$R"'),
    "disaster-restore.md": ("SERVER_DATA=",),
}


def test_no_block_run_on_the_mac_has_a_hash():
    """zsh, the Mac's shell, takes `#` as a command where the owner pastes (INTERACTIVE_COMMENTS is off)."""
    for name, firsts in MAC_BLOCKS.items():
        blocks = [b.split("\n", 1)[1] for b in (REPO / "docs" / name).read_text().split("```")[1::2]]
        for first in firsts:
            found = [b for b in blocks if b.startswith(first)]
            assert len(found) == 1 and "#" not in found[0], (name, first, found)


def _setup_blocks_on_the_mac() -> list:
    """Every code block of setup.md under a step whose place label names the Mac ("### 3.4 Mac and Server: ...")."""
    found, mac, block = [], False, None
    for line in (REPO / "docs" / "setup.md").read_text().splitlines():
        if block is None and line.startswith("### "):
            mac = re.match(r"### [\d.]+ [^:]*\bMac\b[^:]*:", line) is not None
        elif line.strip().startswith("```"):
            if block is not None and mac:
                found.append("\n".join(block))
            block = [] if block is None else None
        elif block is not None:
            block.append(line)
    return found


def test_no_block_run_on_the_mac_in_setup_md_has_a_hash():
    """As above, for setup.md: its steps say where they run, so every block of a Mac step is pasted into zsh."""
    blocks = _setup_blocks_on_the_mac()
    for first in ("brew install gnupg", "read -r SERVER", "ios/scripts/update-phone.sh", "tail -3 ~/Library"):
        assert any(b.lstrip().startswith(first) for b in blocks), first
    assert not any("deploy/update.sh" in b for b in blocks)  # 7.1 is a Server step
    assert not [b for b in blocks if "#" in b]


def test_docs_say_which_files_in_dest_the_script_ever_deletes():
    old = _section(DOCS.read_text(), "## Old archives")
    # The partial file of a killed run is deleted by the next run, so it is not in the "left alone" list.
    assert "partial files) is left" not in old
    assert ".cracked-oura-<time>.tar.gpg.partial.<6 letters or digits>" in old
    # Amendment 19 B.
    assert "Later-named\n  archives are neither deleted nor counted toward `KEEP`" in old


def _section(text: str, heading: str) -> str:
    start = text.index(heading)
    ends = [i for i in (text.find("\n## ", start + 1), text.find("\n### ", start + 1)) if i != -1]
    return text[start:min(ends) if ends else len(text)]


@pytest.mark.parametrize("kind", ["unreadable", "fifo"])
def test_a_pki_name_with_a_newline_adds_no_line_to_the_refusal(tmp_path, keys, kind):
    """
    WP-O item 20: the refusal printed the entry's name raw, so one named `x<newline>sudo id #` put `sudo id # ...` on
    a line of its own above the fix, and pasting the whole message ran it. Printed with %q, as the fix line is, the
    message keeps its lines (three for an unreadable entry, one for a FIFO), and pasted line by line (as an
    interactive shell runs a paste) only the fix line calls sudo.
    """
    (tmp_path / "root").mkdir()
    scratch = Scratch(tmp_path / "root", keys)
    scratch.good_conf()
    entry = scratch.data / "pki" / "x\nsudo id #"
    if kind == "fifo":
        os.mkfifo(entry)
    else:
        entry.write_text("not readable\n")
        entry.chmod(0)
    try:
        done = scratch.run()
    finally:
        entry.chmod(0o600)
    assert done.returncode == 2, done.stderr
    lines = done.stderr.splitlines()
    why = "is not a regular file or directory" if kind == "fifo" else "is not owned by or not readable"
    assert len(lines) == (1 if kind == "fifo" else 3), lines
    assert lines[0].startswith(f"backup-data: refused: {_shell_quoted(str(entry))} {why}")
    log = tmp_path / "sudo.log"
    sudo = f'sudo() {{ printf "%s\\n" "$*" >> {shlex.quote(str(log))}; }}; '
    for line in lines:
        subprocess.run(["bash", "-c", sudo + line], capture_output=True, cwd="/", env={"PATH": "/usr/bin:/bin"})
    calls = log.read_text().splitlines() if log.exists() else []
    assert [call.split()[:4] for call in calls] == ([] if kind == "fifo" else [["find", ".", "-xdev", "-user"]])


def test_no_doc_or_hint_suggests_sudo_e():
    # GNU find's -execdir refuses a PATH with a relative entry; plain sudo's secure_path has none. `sudo -E`
    # would keep the owner's PATH (and TMPDIR) for root.
    for path in (DOCS, DISASTER, REPO / "docs" / "setup.md", REPO / "README.md", SCRIPT,
                 REPO / "deploy" / "remote-access" / "oura-access.sh"):
        text = path.read_text()
        assert "sudo -E" not in text and "--preserve-env" not in text, path


def test_docs_say_gpg_conf_is_not_read():
    setup = _section(DOCS.read_text(), "### 3. Copy the public key to the server and import it")
    assert "`--no-options`" in setup and "`gpg.conf` is not read at all" in setup


def test_docs_setup_and_restore_commands_are_safe_to_follow():
    text = DOCS.read_text()
    # The restore onto the server names the data directory as $DATA does, not a hard-coded default.
    assert "~/.local/share/CrackedOura" not in _section(DISASTER.read_text(), "## Restore onto the server")
    # The private-key export is written under umask 077.
    export = next(line for line in text.splitlines() if "--export-secret-keys" in line)
    assert "umask 077" in export
    # A user timer runs while logged out only with lingering.
    assert "loginctl enable-linger" in _section(text, "### 5. First backup, then the timer")
    # Testing never reaches the real keyring: GNUPGHOME is set explicitly.
    assert "must set `GNUPGHOME`" in text
    assert "can be read and written" in _section(text, "### 4. Set the fingerprint")


# --- S3: the optional off-machine copy (a fake aws only; no real AWS call is ever made) ------------

S3_URL = "s3://test-bucket.example/nightly/server-1/"


def _fake_aws(s: Scratch, exit_code: int = 0) -> Tuple[Path, Path, Path]:
    """
    A fake `aws` in its own directory: it appends its arguments (one per line, then a `--end--` line) to a
    log, copies the file it is given to an `uploaded` directory under the S3 key's base name, and exits
    with exit_code. Returns (its directory, the log, the uploaded directory).
    """
    bin_dir = s.root / "fake-aws-bin"
    log, uploaded = s.root / "aws-calls.log", s.root / "uploaded"
    bin_dir.mkdir(mode=0o700, exist_ok=True)
    uploaded.mkdir(mode=0o700, exist_ok=True)
    (bin_dir / "aws").write_text(
        "#!/bin/sh\n"
        f"printf '%s\\n' \"$@\" --end-- >>'{log}'\n"
        f'[ "$#" = 6 ] && cp -- "$5" \'{uploaded}\'/"${{6##*/}}"\n'
        f"exit {exit_code}\n"
    )
    (bin_dir / "aws").chmod(0o700)
    return bin_dir, log, uploaded


def _aws_calls(log: Path) -> List[List[str]]:
    if not log.exists():
        return []
    calls, current = [], []
    for line in log.read_text().splitlines():
        if line == "--end--":
            calls.append(current)
            current = []
        else:
            current.append(line)
    return calls


def _path_without_aws() -> str:
    """A PATH with every tool the script needs and no aws (the real one is at /snap/bin/aws on the server)."""
    dirs: List[str] = []
    for tool in ("sqlite3", "gpg", "tar", "realpath", "stat", "flock", "mktemp", "timeout", "findmnt", "git",
                 "sync", "date", "cp", "mv", "rm", "find", "sort", "awk", "grep", "cut", "df", "id", "dirname"):
        found = shutil.which(tool)
        if found and os.path.dirname(found) not in dirs:
            dirs.append(os.path.dirname(found))
    path = ":".join(dirs)
    assert shutil.which("aws", path=path) is None, path
    return path


def test_without_s3_aws_is_never_called(scratch, keys):
    scratch.good_conf()
    bin_dir, log, _ = _fake_aws(scratch)
    result = scratch.run(env=scratch.env(PATH=f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}"))
    assert result.returncode == 0, result.stderr
    assert not log.exists()
    assert len(scratch.archives()) == 1
    # Output as before: the one "wrote" line, and on stderr only the same-filesystem warning (scratch DEST).
    assert [line.split(" ", 2)[:2] for line in result.stdout.splitlines()] == [["backup-data:", "wrote"]]
    assert all("same filesystem" in line for line in result.stderr.splitlines()), result.stderr


def test_with_s3_the_new_archive_alone_is_uploaded_once(scratch, keys):
    # An older archive in DEST must not be uploaded again.
    _write(scratch.dest / "cracked-oura-20200101T000000Z.tar.gpg", b"old")
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nS3={S3_URL}\n")
    bin_dir, log, uploaded = _fake_aws(scratch)
    result = scratch.run(env=scratch.env(PATH=f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}"))
    assert result.returncode == 0, result.stderr
    archive = scratch.archives()[-1]
    assert archive.name != "cracked-oura-20200101T000000Z.tar.gpg"
    assert _aws_calls(log) == [["s3", "cp", "--only-show-errors", "--", str(archive), S3_URL + archive.name]]
    assert sorted(p.name for p in uploaded.iterdir()) == [archive.name]
    assert (uploaded / archive.name).read_bytes() == archive.read_bytes()
    assert f"copied {archive.name} to {S3_URL}" in result.stdout


def test_check_names_the_s3_destination_and_calls_no_aws(scratch, keys):
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nS3={S3_URL}\n")
    bin_dir, log, _ = _fake_aws(scratch)
    result = scratch.run("--check", env=scratch.env(PATH=f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}"))
    assert result.returncode == 0, result.stderr
    assert f"ok: copies each new archive to {S3_URL}" in result.stdout
    assert not log.exists() and not scratch.dest.exists()


def _assert_s3_failure(scratch: Scratch, keys: Keys, result, rc: int) -> None:
    assert result.returncode == 3, (result.returncode, result.stderr)
    archives = scratch.archives()
    assert len(archives) == 1
    archive = archives[0]
    line = f"backup-data: error: the archive is kept at {archive}; the S3 copy failed with exit {rc}."
    assert line in result.stderr.splitlines(), result.stderr
    # The local archive is whole: it decrypts, and the status names it.
    assert _integrity(_restore_db(keys, archive, scratch.root / "restore")) == "ok"
    assert json.loads((scratch.data / "backup_status.json").read_text())["archive"] == archive.name


def test_a_failed_upload_keeps_the_archive_and_exits_3(scratch, keys):
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nS3={S3_URL}\n")
    bin_dir, log, _ = _fake_aws(scratch, exit_code=1)
    result = scratch.run(env=scratch.env(PATH=f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}"))
    assert len(_aws_calls(log)) == 1
    _assert_s3_failure(scratch, keys, result, 1)


def test_no_aws_anywhere_keeps_the_archive_and_exits_3(scratch, keys):
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nS3={S3_URL}\n")
    result = scratch.run(env=scratch.env(PATH=_path_without_aws(), CRACKED_OURA_BACKUP_AWS_FALLBACKS=""))
    assert "the aws CLI is not installed" in result.stderr
    _assert_s3_failure(scratch, keys, result, 127)


def test_aws_off_path_is_found_in_the_fallback_list(scratch, keys):
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nS3={S3_URL}\n")
    bin_dir, log, uploaded = _fake_aws(scratch)
    result = scratch.run(env=scratch.env(
        PATH=_path_without_aws(), CRACKED_OURA_BACKUP_AWS_FALLBACKS=f"{scratch.root}/missing/aws {bin_dir}/aws"))
    assert result.returncode == 0, result.stderr
    archive = scratch.archives()[0]
    assert len(_aws_calls(log)) == 1 and (uploaded / archive.name).read_bytes() == archive.read_bytes()


def test_the_upload_runs_under_timeout_in_the_foreground_with_a_kill_after(scratch, keys):
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nS3={S3_URL}\n")
    bin_dir, _, _ = _fake_aws(scratch)
    argv = scratch.root / "timeout-argv"
    stub_path = _stub(scratch, "timeout", f"printf '%s\\n' \"$@\" >>'{argv}'\n")["PATH"]
    result = scratch.run(env=scratch.env(PATH=f"{bin_dir}:{stub_path}"))
    assert result.returncode == 0, result.stderr
    archive = scratch.archives()[0]
    assert argv.read_text().splitlines() == [
        "--foreground", "-k", "30", "900", f"{bin_dir}/aws",
        "s3", "cp", "--only-show-errors", "--", str(archive), S3_URL + archive.name]


def test_aws_off_path_is_found_in_home_local_bin(scratch, keys):
    # The default fallback list. If the script lost its HOME entry it would go on to this one, so never with a real aws.
    if os.path.exists("/usr/local/bin/aws"):
        pytest.skip("a real aws is at /usr/local/bin/aws")
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nS3={S3_URL}\n")
    bin_dir, log, uploaded = _fake_aws(scratch)
    (scratch.home / ".local" / "bin").mkdir(parents=True)
    (bin_dir / "aws").rename(scratch.home / ".local" / "bin" / "aws")
    result = scratch.run(env=scratch.env(PATH=_path_without_aws()))
    assert result.returncode == 0, result.stderr
    archive = scratch.archives()[0]
    assert len(_aws_calls(log)) == 1 and (uploaded / archive.name).read_bytes() == archive.read_bytes()


def test_a_snap_aws_on_path_is_refused_and_keeps_the_archive(scratch, keys):
    # The real snap layout: /snap/bin/aws is a link to /usr/bin/snap. Here: <dir>/aws -> <dir>/snap.
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nS3={S3_URL}\n")
    bin_dir, log, _ = _fake_aws(scratch)
    (bin_dir / "aws").rename(bin_dir / "snap")
    (bin_dir / "aws").symlink_to("snap")
    result = scratch.run(env=scratch.env(PATH=f"{bin_dir}:{_path_without_aws()}", CRACKED_OURA_BACKUP_AWS_FALLBACKS=""))
    assert f"the aws found ({bin_dir}/aws) is a snap, which cannot run under the backup timer" in result.stderr
    assert not log.exists()
    _assert_s3_failure(scratch, keys, result, 126)


def test_an_aws_under_the_snap_root_is_refused_and_a_fallback_is_used(scratch, keys):
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nS3={S3_URL}\n")
    bin_dir, log, uploaded = _fake_aws(scratch)
    snap_bin = scratch.root / "fake-snap" / "bin"
    snap_bin.mkdir(parents=True, mode=0o700)
    (snap_bin / "aws").write_text("#!/bin/sh\nexit 99\n")
    (snap_bin / "aws").chmod(0o700)
    result = scratch.run(env=scratch.env(
        PATH=f"{snap_bin}:{_path_without_aws()}", CRACKED_OURA_BACKUP_SNAP_ROOT=str(scratch.root / "fake-snap"),
        CRACKED_OURA_BACKUP_AWS_FALLBACKS=f"{bin_dir}/aws"))
    assert result.returncode == 0, result.stderr
    archive = scratch.archives()[0]
    assert len(_aws_calls(log)) == 1 and (uploaded / archive.name).read_bytes() == archive.read_bytes()
    # Without the fallback, the same snap is refused.
    result = scratch.run(env=scratch.env(
        PATH=f"{snap_bin}:{_path_without_aws()}", CRACKED_OURA_BACKUP_SNAP_ROOT=str(scratch.root / "fake-snap"),
        CRACKED_OURA_BACKUP_AWS_FALLBACKS=""))
    assert result.returncode == 3 and f"the aws found ({snap_bin}/aws) is a snap" in result.stderr, result.stderr
    assert len(_aws_calls(log)) == 1 and len(scratch.archives()) == 2


def test_the_upload_runs_without_the_data_directory_lock_but_with_the_dest_lock(scratch, keys):
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nS3={S3_URL}\n")
    bin_dir, log, _ = _fake_aws(scratch)
    # The fake aws tries both locks without waiting and records what it got.
    probe = scratch.root / "locks"
    (bin_dir / "aws").write_text(
        "#!/bin/sh\n"
        f"flock -n '{scratch.data}' true && echo data-free >>'{probe}' || echo data-held >>'{probe}'\n"
        f"flock -n '{scratch.dest}' true && echo dest-free >>'{probe}' || echo dest-held >>'{probe}'\n"
    )
    result = scratch.run(env=scratch.env(PATH=f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}"))
    assert result.returncode == 0, result.stderr
    assert probe.read_text().split() == ["data-free", "dest-held"]


@pytest.mark.parametrize("value", [
    "s3://test-bucket/nightly",            # no trailing /
    "s3://test-bucket",                    # no / at all
    "http://test-bucket/nightly/",
    "s3://test-bucket/night ly/",
    "s3://Test-Bucket/nightly/",
    "s3://test-bucket/../nightly/",
    "s3://test..bucket/nightly/",
    "s3://test-bucket/./",
    "s3://test-bucket//",
    "s3://test-bucket/a\"b/",
    "s3://test-bucket/$(id)/",
    "s3://tb/",                            # bucket names are 3 to 63 characters
    "s3://-test-bucket/",
])
def test_bad_s3_values_are_refused_before_any_work(scratch, keys, value):
    scratch.conf(f"RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nS3={value}\n")
    bin_dir, log, _ = _fake_aws(scratch)
    data_before = _tree(scratch.data)
    result = scratch.run(env=scratch.env(PATH=f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}"))
    assert result.returncode == 2, result.stderr
    assert "refused: S3 in" in result.stderr
    assert not scratch.dest.exists() and not log.exists()
    assert _tree(scratch.data) == data_before


def test_s3_may_be_quoted_and_have_no_prefix(scratch, keys):
    scratch.conf(f'RECIPIENT={keys.fpr}\nDEST={scratch.dest}\nS3="s3://test-bucket/"\n')
    bin_dir, log, _ = _fake_aws(scratch)
    result = scratch.run(env=scratch.env(PATH=f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}"))
    assert result.returncode == 0, result.stderr
    assert _aws_calls(log)[0][-1] == "s3://test-bucket/" + scratch.archives()[0].name
