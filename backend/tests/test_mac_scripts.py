"""
WP-MACB and WP-PHONEUP on Linux: deploy/backup-setup.sh (the server), deploy/mac/backup-key.sh,
deploy/mac/pull-backups.sh and deploy/mac/restore-test.sh (the Mac), and ios/scripts/update-phone.sh.

Every run gets a scratch HOME and throwaway GnuPG homes under /tmp, with GNUPGHOME never inside HOME (gpg would
otherwise reach the real gpg-agent), and an environment built here from scratch; `_env` refuses anything else.
Stubs first on PATH stand in for what only macOS has (launchctl, osascript, xcrun, xcodebuild, codesign) and for
what must not touch this machine (systemctl, loginctl, ssh, sleep). The ssh stub plays sshd: it finds the
authorized_keys line of the key given with -i and runs that line's forced command with SSH_ORIGINAL_COMMAND set,
so rrsync's read-only restriction is the real one. The Mac scripts run with this machine's bash, not macOS's 3.2.
"""
import hashlib
import io
import json
import os
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
from pathlib import Path
from typing import Dict, List

import pytest

import test_backup_data
from test_backup_data import (
    DB_NAME,
    TEST_KEY_FINGERPRINT,
    TEST_KEY_HEX,
    _gpg,
    _make_data_dir,
    _new_key,
    _scratch_gnupghome,
)

# WP-B's throwaway key pair: "owner" holds the private keys, "server" only the public ones.
keys = test_backup_data.keys

REPO = Path(__file__).resolve().parents[2]
SETUP = REPO / "deploy" / "backup-setup.sh"
BACKUP = REPO / "deploy" / "backup-data.sh"
BACKUP_KEY = REPO / "deploy" / "mac" / "backup-key.sh"
PULL = REPO / "deploy" / "mac" / "pull-backups.sh"
RESTORE = REPO / "deploy" / "mac" / "restore-test.sh"
UPDATE_PHONE = REPO / "ios" / "scripts" / "update-phone.sh"
ALL_SCRIPTS = (SETUP, BACKUP_KEY, PULL, RESTORE, UPDATE_PHONE, REPO / "ios" / "scripts" / "mac-check.sh")
MAC_SCRIPTS = (BACKUP_KEY, PULL, RESTORE, UPDATE_PHONE)

pytestmark = pytest.mark.skipif(
    not all(shutil.which(t) for t in ("bash", "gpg", "gpgconf", "sqlite3", "tar", "flock", "git", "shasum")),
    reason="needs bash, gpg, sqlite3, tar, flock, git and shasum",
)


def _write(path: Path, text: str, mode: int = 0o755) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(mode)
    return path


def _mode(path: Path) -> int:
    return stat.S_IMODE(path.lstat().st_mode)


def _env(root: Path, home: Path, gnupghome: Path, bins: Path, **extra: str) -> Dict[str, str]:
    """The scripts' whole environment. RuntimeError unless HOME and GNUPGHOME are scratch paths, apart."""
    _scratch_gnupghome(gnupghome)
    if not Path(os.path.realpath(home)).is_relative_to(os.path.realpath("/tmp")):
        raise RuntimeError(f"refusing to run with HOME={home}: not a scratch path under /tmp")
    if Path(os.path.realpath(gnupghome)).is_relative_to(os.path.realpath(home)):
        raise RuntimeError("refusing to run with GNUPGHOME inside HOME: gpg could reach the real gpg-agent")
    tmpdir = root / "tmp"
    tmpdir.mkdir(mode=0o700, exist_ok=True)
    return {
        "PATH": f"{bins}{os.pathsep}{os.environ.get('PATH', '/usr/bin:/bin')}",
        "HOME": str(home),
        "GNUPGHOME": str(gnupghome),
        "TMPDIR": str(tmpdir),
        "LANG": "C",
        **extra,
    }


def _gnupghome(path: Path, mac: bool = False) -> Path:
    """A new throwaway GnuPG home. mac=True: as gpg behaves for the owner, minus the passphrase prompt."""
    path.mkdir(mode=0o700)
    if mac:
        (path / "gpg.conf").write_text("batch\nno-tty\npinentry-mode loopback\npassphrase wpmac-test\n")
    return _scratch_gnupghome(path)


def _kill_agents(*homes: Path) -> None:
    for home in homes:
        subprocess.run(["gpgconf", "--homedir", str(home), "--kill", "all"], capture_output=True, timeout=60)


def _run(cmd: List[str], env: Dict[str, str], stdin: str = "", cwd: Path = None, timeout: float = 300):
    return subprocess.run([str(c) for c in cmd], env=env, input=stdin, capture_output=True, text=True,
                          timeout=timeout, cwd=cwd)


def test_scripts_parse_and_mac_scripts_avoid_bash4():
    for script in ALL_SCRIPTS:
        assert subprocess.run(["bash", "-n", str(script)], capture_output=True).returncode == 0, script
        assert os.access(script, os.X_OK), script
    # macOS's /bin/bash is 3.2: none of what came with bash 4.
    bash4 = re.compile(r"\bmapfile\b|\breadarray\b|declare -A|local -A|\$\{\w+(,,|\^\^)\}|\|&|&>>|\bcoproc\b")
    for script in MAC_SCRIPTS:
        code = [ln for ln in script.read_text().splitlines() if not ln.lstrip().startswith("#")]
        assert [ln for ln in code if bash4.search(ln)] == [], script


# What each Mac script would run first, logged if it ever runs.
FIRST_ACTIONS = ("git", "gpg", "launchctl", "ssh", "ssh-keygen", "mktemp", "rsync", "xcodebuild", "xcrun")


@pytest.mark.parametrize("script, args", [(BACKUP_KEY, []), (PULL, ["--uninstall"]), (RESTORE, ["newest"]),
                                          (UPDATE_PHONE, [])], ids=lambda v: getattr(v, "name", ""))
def test_mac_scripts_parse_the_whole_file_before_they_do_anything(tmp_path, script, args):
    """bash reads a script one command at a time: without the guard, a line macOS's bash 3.2 cannot parse
    stops the run only once it is reached, after what came before it has run."""
    lines = script.read_text().splitlines()
    first = next(ln for ln in lines[1:] if ln.strip() and not ln.lstrip().startswith("#"))
    assert first.startswith('"$BASH" -n "$0" || {'), first
    broken = _write(tmp_path / "copy" / script.name, script.read_text() + "\nif then fi\n")
    bins = tmp_path / "bin"
    for name in FIRST_ACTIONS:
        _write(bins / name, '#!/bin/sh\necho "$0 $*" >>"$STUB_LOG"\n')
    home = tmp_path / "home"
    home.mkdir(mode=0o700)
    (home / "CrackedOuraBackups").mkdir()
    (home / "CrackedOuraBackups" / "cracked-oura-20261201T043000Z.tar.gpg").write_bytes(b"x")
    log = tmp_path / "stub.log"
    result = _run([broken, *args], _env(tmp_path, home, _gnupghome(tmp_path / "gnupg"), bins, STUB_LOG=str(log)))
    assert result.returncode == 2, result.stdout + result.stderr
    assert "cannot parse" in result.stderr and "nothing was changed" in result.stderr
    assert result.stdout == "" and not log.exists()


# --- backup-setup.sh (server) --------------------------------------------------------------------------------


SERVER_STUBS = {
    "systemctl": '#!/bin/sh\necho "$*" >>"$STUB_LOG"\n',
    "loginctl": "#!/bin/sh\necho no\n",
}


class Server:
    def __init__(self, root: Path) -> None:
        self.root = root
        self.home = root / "home"
        self.home.mkdir(mode=0o700)
        self.gnupg = _gnupghome(root / "gnupg-server")
        self.data = root / "data"
        _make_data_dir(self.data)
        self.bins = root / "bin"
        for name, text in SERVER_STUBS.items():
            _write(self.bins / name, text)
        self.log = root / "stub.log"
        self.env = _env(root, self.home, self.gnupg, self.bins, CRACKED_OURA_DATA_DIR=str(self.data),
                        STUB_LOG=str(self.log))

    def setup(self, key: str):
        return _run([SETUP], self.env, stdin=key)

    def calls(self) -> str:
        return self.log.read_text() if self.log.exists() else ""

    def public_keys(self) -> List[str]:
        return self._listed("--list-keys", "pub:")

    def secret_keys(self) -> List[str]:
        return self._listed("--list-secret-keys", "sec:")

    def _listed(self, command: str, record: str) -> List[str]:
        listing = _gpg(self.gnupg, "--with-colons", command, check=False).stdout.decode().splitlines()
        return [listing[i + 1].split(":")[9] for i, line in enumerate(listing) if line.startswith(record)]


@pytest.fixture
def server(tmp_path):
    made = Server(tmp_path)
    yield made
    _kill_agents(made.gnupg)


def _armor(keys, *args: str) -> str:
    return _gpg(keys.owner, "--armor", "--pinentry-mode", "loopback", "--passphrase", "", *args).stdout.decode()


def test_backup_setup_imports_one_public_key_writes_the_conf_backs_up_and_enables_the_timer(server, keys):
    # An existing backup.conf keeps its other lines; only RECIPIENT is replaced. Without DEST: ~/backups/cracked-oura.
    conf = server.data / "backup.conf"
    _write(conf, "# mine\nRECIPIENT=0000000000000000000000000000000000000000\nKEEP=5\n", 0o600)
    result = server.setup(_armor(keys, "--export", keys.fpr))
    assert result.returncode == 0, result.stdout + result.stderr

    assert conf.read_text() == f"# mine\nKEEP=5\nRECIPIENT={keys.fpr}\n"
    assert _mode(conf) == 0o600
    assert keys.fpr in result.stdout
    assert server.public_keys() == [keys.fpr] and server.secret_keys() == []
    archives = list((server.home / "backups" / "cracked-oura").iterdir())
    assert len(archives) == 1 and archives[0].name.endswith(".tar.gpg")
    assert "backup-data: ok: recipient " + keys.fpr in result.stdout

    units = server.home / ".config" / "systemd" / "user"
    for unit in ("cracked-oura-backup.service", "cracked-oura-backup.timer"):
        text = (units / unit).read_text()
        assert "@REPO@" not in text
    assert f"ExecStart={REPO}/deploy/backup-data.sh\n" in (units / "cracked-oura-backup.service").read_text()
    assert server.calls().splitlines() == [
        "--user daemon-reload",
        "--user enable --now cracked-oura-backup.timer",
        "--user list-timers --no-pager cracked-oura-backup.timer",
    ]
    assert "sudo loginctl enable-linger" in result.stdout  # the loginctl stub says no


def test_backup_setup_warns_and_goes_on_when_only_the_s3_copy_fails(server, keys):
    _write(server.data / "backup.conf", "S3=s3://scratch-bucket/\n", 0o600)
    _write(server.bins / "aws", "#!/bin/sh\nexit 1\n")
    result = server.setup(_armor(keys, "--export", keys.fpr))
    assert result.returncode == 0, result.stdout + result.stderr
    assert "backup-setup: warning: the S3 copy of the backup failed" in result.stderr
    assert "the first backup failed" not in result.stderr
    assert len(list((server.home / "backups" / "cracked-oura").iterdir())) == 1
    assert "--user enable --now cracked-oura-backup.timer" in server.calls()


def test_backup_setup_dies_when_the_first_backup_fails_otherwise(server, keys):
    # A checkout copy whose backup-data.sh passes --check and then exits 1.
    repo = server.root / "repo"
    setup = _write(repo / "deploy" / "backup-setup.sh", SETUP.read_text())
    _write(repo / "deploy" / "backup-data.sh", '#!/bin/sh\n[ "$1" = --check ] || exit 1\n')
    result = _run([setup], server.env, stdin=_armor(keys, "--export", keys.fpr))
    assert result.returncode == 1, result.stdout + result.stderr
    assert "the first backup failed" in result.stderr
    assert server.calls() == ""


def _relabelled(secret: str) -> str:
    return secret.replace("PRIVATE KEY BLOCK", "PUBLIC KEY BLOCK")


@pytest.mark.parametrize("variant", ["secret", "secret-labelled-public", "public-then-secret"])
def test_backup_setup_refuses_secret_key_material(server, keys, variant):
    public, secret = _armor(keys, "--export", keys.fpr), _armor(keys, "--export-secret-keys", keys.fpr)
    pasted = {
        "secret": secret,
        "secret-labelled-public": _relabelled(secret),
        "public-then-secret": public + _relabelled(secret),
    }[variant]
    result = server.setup(pasted)
    assert result.returncode == 2, result.stdout + result.stderr
    assert "SECRET" in result.stderr and "Nothing was imported or written" in result.stderr
    assert server.public_keys() == [] and server.secret_keys() == []
    assert not (server.data / "backup.conf").exists()
    assert server.calls() == ""
    # The pasted secret is not echoed back.
    body = [ln for ln in secret.splitlines() if len(ln) == 64][0]
    assert body not in result.stdout + result.stderr


@pytest.mark.parametrize("variant", ["two-blocks", "one-block-two-keys", "no-key"])
def test_backup_setup_refuses_anything_but_exactly_one_key(server, keys, variant):
    pasted = {
        "two-blocks": _armor(keys, "--export", keys.fpr) + _armor(keys, "--export", keys.decoy),
        "one-block-two-keys": _armor(keys, "--export", keys.fpr, keys.decoy),
        "no-key": "-----BEGIN PGP PUBLIC KEY BLOCK-----\n\nnot a key\n-----END PGP PUBLIC KEY BLOCK-----\n",
    }[variant]
    result = server.setup(pasted)
    assert result.returncode == 2, result.stdout + result.stderr
    assert server.public_keys() == []
    assert not (server.data / "backup.conf").exists()
    assert server.calls() == ""


def _revocation(rev_file: Path) -> bytes:
    """A revocation certificate as gpg stores it has its armor line commented out with a colon."""
    return rev_file.read_bytes().replace(b":-----BEGIN PGP PUBLIC", b"-----BEGIN PGP PUBLIC")


@pytest.fixture(scope="module")
def unusable_keys(keys):
    """Public keys that cannot receive backups: an expired one, a revoked one, and one that only signs."""
    home = _gnupghome(Path(tempfile.mkdtemp(prefix="wpmac-test-gpg-", dir="/tmp")) / "gnupg")
    try:
        # Made in 2020 to last one day.
        _gpg(home, "--faked-system-time", "20200101T000000!", "--pinentry-mode", "loopback", "--passphrase", "",
             "--quick-generate-key", "Cracked Oura backup (expired)", "default", "default", "1d")
        listing = _gpg(home, "--with-colons", "--list-keys", "Cracked Oura backup (expired)").stdout.decode()
        expired = re.search(r"^fpr:+([0-9A-F]{40}):", listing, re.M).group(1)
        revoked = _new_key(home, "Cracked Oura backup (revoked)", "default", "default")
        _gpg(home, "--import", stdin=_revocation(home / "openpgp-revocs.d" / f"{revoked}.rev"))

        def public(gnupg: Path, fpr: str) -> str:
            return _gpg(gnupg, "--armor", "--export", fpr).stdout.decode()

        yield {"expired": public(home, expired), "revoked": public(home, revoked),
               "sign-only": public(keys.owner, keys.sign_only)}
    finally:
        _kill_agents(home)
        shutil.rmtree(home.parent, ignore_errors=True)


@pytest.mark.parametrize("variant, says", [("expired", "expired or revoked"), ("revoked", "expired or revoked"),
                                           ("sign-only", "cannot encrypt")])
def test_backup_setup_refuses_a_key_that_cannot_receive_backups_and_keeps_the_conf(
        server, unusable_keys, variant, says):
    conf = server.data / "backup.conf"
    working = b"RECIPIENT=0123456789ABCDEF0123456789ABCDEF01234567\nKEEP=7\n"
    conf.write_bytes(working)
    conf.chmod(0o600)
    result = server.setup(unusable_keys[variant])
    assert result.returncode == 2, result.stdout + result.stderr
    assert says in result.stderr and "Nothing was imported or written" in result.stderr
    assert conf.read_bytes() == working
    assert server.public_keys() == [] and server.calls() == ""


# --- backup-key.sh (Mac) --------------------------------------------------------------------------------------


def test_backup_key_exports_the_secret_to_one_private_folder_and_prints_only_the_public_key(tmp_path):
    home = tmp_path / "mac-home"
    home.mkdir(mode=0o700)
    gnupg = _gnupghome(tmp_path / "gnupg-mac", mac=True)
    env = _env(tmp_path, home, gnupg, tmp_path / "bin")
    try:
        result = _run([BACKUP_KEY], env)
        assert result.returncode == 0, result.stdout + result.stderr
        (folder,) = home.iterdir()
        assert folder.name.startswith("cracked-oura-backup-key-") and _mode(folder) == 0o700
        assert sorted(p.name for p in folder.iterdir()) == ["revocation-certificate.rev", "secret-key.asc"]
        secret = (folder / "secret-key.asc").read_text()
        assert "BEGIN PGP PRIVATE KEY BLOCK" in secret
        assert _mode(folder / "secret-key.asc") == 0o600
        assert "This is a revocation certificate" in (folder / "revocation-certificate.rev").read_text()

        printed = result.stdout + result.stderr
        assert "PRIVATE KEY" not in printed
        assert not [ln for ln in secret.splitlines() if len(ln) > 20 and ln in printed]
        (fpr,) = re.findall(r"^  ([0-9A-F]{40})$", result.stdout, re.M)
        block = re.search(r"-----BEGIN PGP PUBLIC KEY BLOCK-----.*?-----END PGP PUBLIC KEY BLOCK-----\n",
                          result.stdout, re.S).group(0)
        shown = _gpg(gnupg, "--with-colons", "--import-options", "show-only", "--import", stdin=block.encode())
        assert shown.stdout.decode().count("\npub:") + shown.stdout.decode().startswith("pub:") == 1
        assert f"fpr:::::::::{fpr}:" in shown.stdout.decode()

        # Run again: the same key, a second new folder; never a second key.
        again = _run([BACKUP_KEY], env)
        assert again.returncode == 0, again.stderr
        assert "Using the existing key" in again.stdout and fpr in again.stdout
        assert len(list(home.iterdir())) == 2
        listing = _gpg(gnupg, "--with-colons", "--list-secret-keys").stdout.decode()
        assert listing.count("\nsec:") + listing.startswith("sec:") == 1

        # Revoked with its own certificate, the key no longer counts: the next run makes a new one.
        _gpg(gnupg, "--import", stdin=_revocation(folder / "revocation-certificate.rev"))
        rotated = _run([BACKUP_KEY], env)
        assert rotated.returncode == 0, rotated.stdout + rotated.stderr
        assert "Creating the GPG key" in rotated.stdout
        (new_fpr,) = re.findall(r"^  ([0-9A-F]{40})$", rotated.stdout, re.M)
        assert new_fpr != fpr
    finally:
        _kill_agents(gnupg)


def test_backup_key_output_is_what_backup_setup_accepts(tmp_path, keys):
    mac = tmp_path / "mac"
    mac.mkdir()
    home = mac / "home"
    home.mkdir(mode=0o700)
    gnupg = _gnupghome(mac / "gnupg", mac=True)
    (tmp_path / "server-root").mkdir()
    server = Server(tmp_path / "server-root")
    try:
        made = _run([BACKUP_KEY], _env(tmp_path, home, gnupg, mac / "bin"))
        assert made.returncode == 0, made.stderr
        (fpr,) = re.findall(r"^  ([0-9A-F]{40})$", made.stdout, re.M)
        result = server.setup(made.stdout)  # the whole output, as a hasty paste would be
        assert result.returncode == 0, result.stdout + result.stderr
        assert (server.data / "backup.conf").read_text() == f"RECIPIENT={fpr}\n"
        assert server.secret_keys() == []
    finally:
        _kill_agents(gnupg, server.gnupg)


# --- restore-test.sh (Mac) -------------------------------------------------------------------------------------


@pytest.fixture
def archive(tmp_path, keys):
    """A real archive from backup-data.sh, made on a scratch 'server' with only the public key."""
    root = tmp_path / "made"
    root.mkdir()
    home = root / "home"
    home.mkdir(mode=0o700)
    data = root / "data"
    _make_data_dir(data)
    dest = root / "dest"
    _write(data / "backup.conf", f"RECIPIENT={keys.fpr}\nDEST={dest}\n", 0o600)
    env = _env(root, home, keys.server, root / "bin", CRACKED_OURA_DATA_DIR=str(data))
    result = _run([BACKUP], env)
    assert result.returncode == 0, result.stderr
    (made,) = dest.iterdir()
    return made


class Mac:
    def __init__(self, root: Path, keys) -> None:
        self.root = root
        self.home = root / "mac-home"
        self.home.mkdir(mode=0o700)
        self.backups = self.home / "CrackedOuraBackups"
        self.backups.mkdir(mode=0o700)
        self.env = _env(root, self.home, keys.owner, root / "bin")

    def restore_test(self, *args: str):
        return _run([RESTORE, *args], self.env)


def test_restore_test_passes_on_the_newest_good_archive(tmp_path, keys, archive):
    mac = Mac(tmp_path, keys)
    shutil.copy(archive, mac.backups / archive.name)
    # An older, broken archive must not be the one tested.
    (mac.backups / "cracked-oura-20000101T000000Z.tar.gpg").write_bytes(b"not an archive")
    result = mac.restore_test()
    assert result.returncode == 0, result.stdout + result.stderr
    out = result.stdout
    assert out.startswith("==== restore test: PASS ====\n") and out.endswith("====\n")
    assert f"archive      {archive.name}\n" in out
    assert re.search(r"integrity\s+ok\n", out)
    assert re.search(rf"ring keys\s+TESTSERIAL1 fingerprint {TEST_KEY_FINGERPRINT}\n", out)
    assert DB_NAME in out and TEST_KEY_HEX not in out
    assert result.stderr == ""
    # The plaintext is gone.
    assert list((tmp_path / "tmp").iterdir()) == []

    named = mac.restore_test(str(mac.backups / archive.name))
    assert named.returncode == 0 and named.stdout == out


def _encrypted_tar(keys, members: Dict[str, bytes]) -> bytes:
    """A tar of these files, encrypted to the owner's key, as an archive whose content is wrong."""
    tar = io.BytesIO()
    with tarfile.open(fileobj=tar, mode="w") as made:
        for name, data in members.items():
            member = tarfile.TarInfo(name)
            member.size = len(data)
            made.addfile(member, io.BytesIO(data))
    return _gpg(keys.owner, "--trust-model", "always", "--encrypt", "--recipient", keys.fpr,
                stdin=tar.getvalue()).stdout


def test_restore_test_fails_on_a_bad_or_empty_decrypt(tmp_path, keys, archive):
    mac = Mac(tmp_path, keys)
    stranger = _gnupghome(tmp_path / "gnupg-stranger")
    try:
        other = _new_key(stranger, "Someone else <wpmac-stranger@example.invalid>", "default", "default")
        broken = mac.backups / "cracked-oura-20260101T000000Z.tar.gpg"
        broken.write_bytes(archive.read_bytes()[: archive.stat().st_size // 2])
        foreign = mac.backups / "cracked-oura-20260102T000000Z.tar.gpg"
        foreign.write_bytes(_gpg(stranger, "--trust-model", "always", "--encrypt", "--recipient", other,
                                 stdin=b"a tar the owner cannot open").stdout)
        empty = mac.backups / "cracked-oura-20260103T000000Z.tar.gpg"
        empty.write_bytes(_gpg(keys.owner, "--trust-model", "always", "--encrypt", "--recipient", keys.fpr,
                               stdin=b"").stdout)
        tar = io.BytesIO()
        with tarfile.open(fileobj=tar, mode="w") as made:
            member = tarfile.TarInfo(DB_NAME)
            member.size = 4096
            made.addfile(member, io.BytesIO(b"SQLite format 3\x00" + b"\xff" * 4080))
        damaged = mac.backups / "cracked-oura-20260104T000000Z.tar.gpg"
        damaged.write_bytes(_gpg(keys.owner, "--trust-model", "always", "--encrypt", "--recipient", keys.fpr,
                                 stdin=tar.getvalue()).stdout)
        good_db = tmp_path / "good.db"
        subprocess.run(["sqlite3", str(good_db), "CREATE TABLE t (x); INSERT INTO t VALUES (1);"], check=True)
        empty_db = mac.backups / "cracked-oura-20260105T000000Z.tar.gpg"
        empty_db.write_bytes(_encrypted_tar(keys, {DB_NAME: b""}))
        bad_ring_keys = mac.backups / "cracked-oura-20260106T000000Z.tar.gpg"
        bad_ring_keys.write_bytes(_encrypted_tar(keys, {DB_NAME: good_db.read_bytes(), "ring_keys.json": b"{"}))
        for path, reason in ((broken, "gpg could not decrypt the archive"),
                             (foreign, "gpg could not decrypt the archive"),
                             (empty, "the archive decrypted to an empty file"),
                             (damaged, "integrity_check did not say ok"),
                             (empty_db, "oura_database.db is empty"),
                             (bad_ring_keys, "ring_keys.json cannot be read")):
            result = mac.restore_test(str(path))
            assert result.returncode == 1, (path.name, result.stdout)
            assert result.stdout.startswith("==== restore test: FAIL ====\n"), result.stdout
            assert re.search(r"reason\s+" + re.escape(reason), result.stdout), result.stdout
            assert "does not count as restored" in result.stdout
            assert list((tmp_path / "tmp").iterdir()) == []
        # The newest (here the one with the broken ring_keys.json) by default.
        assert mac.restore_test().returncode == 1
    finally:
        _kill_agents(stranger)


# --- pull-backups.sh (Mac) -------------------------------------------------------------------------------------


# sshd in miniature: the -i key's authorized_keys line decides; its command="..." runs with SSH_ORIGINAL_COMMAND,
# as the server's user (HOME and the directory are the fake server's home). With FAKE_OTHER_KEY set, a key the
# server does not know is let in anyway, unrestricted, as when ssh falls back to an IdentityFile of ~/.ssh/config.
SSH_STUB = r'''#!{python} -I
import os, re, sys
args, key, i = sys.argv[1:], None, 0
with_arg = set("bcDEeFIiJLlmOopQRSWw")
while i < len(args) and args[i].startswith("-"):
    flags = args[i][1:]
    if flags[-1] in with_arg:
        if flags[-1] == "i":
            key = args[i + 1]
        i += 2
    else:
        i += 1
host, command = args[i], " ".join(args[i + 1:])
with open(os.environ["STUB_LOG"], "a") as log:
    log.write("ssh " + " ".join(args) + "\n")
down = os.environ["STUB_LOG"] + ".down"  # STUB_SSH_DOWN=n: the first n connections fail, as with no network
failed = int(open(down).read()) if os.path.exists(down) else 0
if failed < int(os.environ.get("STUB_SSH_DOWN", "0")):
    open(down, "w").write(str(failed + 1))
    sys.stderr.write("ssh: connect to host server.invalid port 22: Network is unreachable\n")
    sys.exit(255)
blob = open(key + ".pub").read().split()[1]
server_home = os.environ["FAKE_SERVER_HOME"]
for line in open(os.path.join(server_home, ".ssh", "authorized_keys")):
    words = line.split()
    if blob not in words:
        continue
    options = line[: line.index(" ssh-ed25519 ")] if " ssh-ed25519 " in line else ""
    env = dict(os.environ, HOME=server_home)
    os.chdir(server_home)
    forced = re.search(r'command="((?:[^"\\]|\\.)*)"', options)
    if forced:
        env["SSH_ORIGINAL_COMMAND"] = command
        os.execvpe("sh", ["sh", "-c", forced.group(1)], env)
    os.execvpe("sh", ["sh", "-c", command], env)
if os.environ.get("FAKE_OTHER_KEY"):
    os.chdir(server_home)
    os.execvpe("sh", ["sh", "-c", command], dict(os.environ, HOME=server_home))
sys.stderr.write("Permission denied (publickey).\n")
sys.exit(255)
'''.replace("{python}", sys.executable)

MAC_STUBS = {
    "launchctl": '#!/bin/sh\necho "launchctl $*" >>"$STUB_LOG"\n',
    "osascript": '#!/bin/sh\necho "osascript $*" >>"$STUB_LOG"\n',
    "sleep": '#!/bin/sh\necho "sleep $*" >>"$STUB_LOG"\n',
    "ssh": SSH_STUB,
}
LINE_RE = re.compile(r'^restrict,command="rrsync -ro ~/backups/cracked-oura" ssh-ed25519 [A-Za-z0-9+/]+=* '
                     r"cracked-oura-backups$")


class Pull:
    def __init__(self, root: Path) -> None:
        self.root = root
        self.home = root / "mac-home"
        self.home.mkdir(mode=0o700)
        self.server_home = root / "server-home"
        self.server_dir = self.server_home / "backups" / "cracked-oura"
        self.server_dir.mkdir(parents=True, mode=0o700)
        (self.server_home / ".ssh").mkdir(mode=0o700)
        self.authorized_keys = self.server_home / ".ssh" / "authorized_keys"
        self.authorized_keys.write_text("")
        self.archives = {}
        for name in ("cracked-oura-20261201T043000Z.tar.gpg", "cracked-oura-20261202T043000Z.tar.gpg"):
            self.archives[name] = os.urandom(3000)
            (self.server_dir / name).write_bytes(self.archives[name])
        # A backup still being written, and what is not an archive.
        (self.server_dir / ".cracked-oura-20261203T043000Z.tar.gpg.partial.Ab12Cd").write_bytes(b"partial")
        (self.server_dir / "notes.txt").write_text("not an archive")
        (self.server_dir / "cracked-oura-sub").mkdir()
        (self.server_dir / "cracked-oura-sub" / "cracked-oura-20261204T043000Z.tar.gpg").write_bytes(b"nested")
        self.bins = root / "bin"
        for name, text in MAC_STUBS.items():
            _write(self.bins / name, text)
        self.log = root / "stub.log"
        self.env = _env(root, self.home, _gnupghome(root / "gnupg-unused"), self.bins,
                        STUB_LOG=str(self.log), FAKE_SERVER_HOME=str(self.server_home))
        self.key = self.home / ".ssh" / "cracked-oura-backups"
        self.local = self.home / "CrackedOuraBackups"
        self.plist = self.home / "Library" / "LaunchAgents" / "org.crackedoura.pull-backups.plist"
        self.job = self.home / "Library" / "Application Support" / "CrackedOura" / "pull-backups.sh"

    def install(self, authorize=lambda line: line):
        """--install, adding what `authorize` makes of the printed line to the server's authorized_keys."""
        proc = subprocess.Popen([str(PULL), "--install", "owner@server.invalid"], env=self.env, text=True,
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        # The read loop below has no timeout of its own: a script that never prints the line would hang it.
        killer = threading.Timer(60, proc.kill)
        killer.start()
        try:
            lines = []
            for line in proc.stdout:
                lines.append(line)
                if line.startswith("restrict,"):
                    break
            printed = [ln for ln in lines if ln.startswith("restrict,")]
            if printed:
                self.authorized_keys.write_text(authorize(printed[0].rstrip("\n")) + "\n")
            out, err = proc.communicate("\n", timeout=300)
        finally:
            killer.cancel()
        return proc.returncode, "".join(lines) + out, err, printed

    def calls(self) -> str:
        return self.log.read_text() if self.log.exists() else ""

    def local_files(self) -> Dict[str, bytes]:
        return {p.name: p.read_bytes() for p in self.local.iterdir()}


@pytest.fixture
def pull(tmp_path):
    if not shutil.which("rrsync") or not shutil.which("rsync"):
        pytest.skip("needs rsync and rrsync")
    return Pull(tmp_path)


def test_pull_backups_install_prints_one_restricted_read_only_line_pulls_and_installs_the_agent(pull):
    rc, out, err, printed = pull.install()
    assert rc == 0, out + err
    (line,) = [p.rstrip("\n") for p in printed]
    assert LINE_RE.match(line), line
    assert line.endswith(" " + " ".join(pull.key.with_suffix(".pub").read_text().split()[:2]) + " cracked-oura-backups")
    # sshd's own parser takes the line.
    assert subprocess.run(["ssh-keygen", "-l", "-f", str(pull.authorized_keys)], capture_output=True).returncode == 0
    assert _mode(pull.key) == 0o600 and _mode(pull.home / ".ssh") == 0o700

    assert pull.local_files() == pull.archives  # archives only: no partial file, notes or subdirectory
    assert _mode(pull.local) == 0o700
    agent = plistlib.loads(pull.plist.read_bytes())
    assert agent["Label"] == "org.crackedoura.pull-backups"
    assert agent["ProgramArguments"] == ["/bin/bash", str(pull.job), "--run", shutil.which("rsync"),
                                         "owner@server.invalid"]
    assert agent["StartCalendarInterval"] == {"Hour": 9, "Minute": 0}
    assert pull.job.read_bytes() == PULL.read_bytes()
    assert f"launchctl bootstrap gui/{os.getuid()} {pull.plist}\n" in pull.calls()

    # The daily job: a new archive comes over; one already here is never replaced.
    (pull.server_dir / "cracked-oura-20261203T043000Z.tar.gpg").write_bytes(b"new")
    (pull.local / "cracked-oura-20261201T043000Z.tar.gpg").write_bytes(b"kept as it is")
    job = _run(["/bin/bash", pull.job, "--run", shutil.which("rsync"), "owner@server.invalid"], pull.env)
    assert job.returncode == 0, job.stdout + job.stderr
    assert "-o BatchMode=yes owner@server.invalid printf cracked-oura-%s unrestricted\n" in pull.calls()
    # Unattended: never a prompt, and this key only.
    assert re.search(r"^ssh -i \S+/\.ssh/cracked-oura-backups -o IdentitiesOnly=yes "
                     r"-o PreferredAuthentications=publickey -o ControlPath=none -o BatchMode=yes "
                     r"(-l owner server\.invalid|owner@server\.invalid) rsync --server --sender ",
                     pull.calls().splitlines()[-1]), pull.calls()
    # Never a connection ~/.ssh/config shares: the probe and the pull, at --install and daily.
    ours = [c for c in pull.calls().splitlines() if "-o PreferredAuthentications=publickey" in c]
    assert sum("unrestricted" in c for c in ours) == 2 and sum("rsync --server" in c for c in ours) == 2, ours
    assert all(" -o ControlPath=none " in c for c in ours), ours
    assert pull.local_files()["cracked-oura-20261203T043000Z.tar.gpg"] == b"new"
    assert pull.local_files()["cracked-oura-20261201T043000Z.tar.gpg"] == b"kept as it is"
    assert "osascript" not in pull.calls()

    # The key reads, and nothing else: no upload, no command, nothing outside the backup directory.
    ssh = f"ssh -i '{pull.key}' -o IdentitiesOnly=yes"
    upload = pull.root / "upload.txt"
    upload.write_text("x")
    pushed = _run(["rsync", "-a", "-e", ssh, upload, "owner@server.invalid:./"], pull.env)
    assert pushed.returncode != 0 and "read-only" in pushed.stderr
    assert not (pull.server_dir / "upload.txt").exists()
    (pull.server_home / "outside.txt").write_text("not a backup")
    escaped = pull.root / "escaped"
    _run(["rsync", "-a", "-e", ssh, "owner@server.invalid:../../outside.txt", escaped], pull.env)
    assert not escaped.exists()
    command = _run(["ssh", "-i", pull.key, "owner@server.invalid", "cat", "../../outside.txt"], pull.env)
    assert command.returncode != 0 and "not a backup" not in command.stdout

    # A failing daily pull: three tries, a minute apart, then a notification.
    pull.authorized_keys.write_text("")
    failed = _run(["/bin/bash", pull.job, "--run", shutil.which("rsync"), "owner@server.invalid"], pull.env)
    assert failed.returncode == 1
    assert pull.calls().count("sleep 60\n") == 2
    assert "osascript -e display notification" in pull.calls()

    gone = _run([PULL, "--uninstall"], pull.env)
    assert gone.returncode == 0, gone.stderr
    assert not pull.plist.exists() and not pull.job.exists()
    assert f"launchctl bootout gui/{os.getuid()}/org.crackedoura.pull-backups\n" in pull.calls()


def test_pull_backups_daily_job_stops_when_ssh_gets_in_with_another_key(pull):
    rc, out, err, _ = pull.install()
    assert rc == 0, out + err
    before = pull.local_files()
    # The restricted line is gone, and ssh gets in with another key that may do anything.
    pull.authorized_keys.write_text("")
    (pull.server_home / "outside.txt").write_text("not a backup")
    env = {**pull.env, "FAKE_OTHER_KEY": "1"}
    job = _run(["/bin/bash", pull.job, "--run", shutil.which("rsync"), "owner@server.invalid"], env)
    assert job.returncode == 1, job.stdout + job.stderr
    assert "STOPPED: the server ran a command for this key" in job.stdout
    assert "osascript -e display notification" in pull.calls()
    assert pull.local_files() == before  # nothing came over, not even archives
    assert "rsync --server" not in pull.calls().rsplit("printf cracked-oura-%s unrestricted", 1)[-1]


@pytest.mark.parametrize("other_key", [False, True], ids=["healthy", "another-key"])
def test_pull_backups_daily_job_checks_the_key_before_every_try(pull, other_key):
    rc, out, err, _ = pull.install()
    assert rc == 0, out + err
    pull.log.unlink()
    (pull.server_dir / "cracked-oura-20261203T043000Z.tar.gpg").write_bytes(b"new")
    env = {**pull.env, "STUB_SSH_DOWN": "1"}  # no network yet when the Mac wakes
    if other_key:
        pull.authorized_keys.write_text("")
        env["FAKE_OTHER_KEY"] = "1"
    job = _run(["/bin/bash", pull.job, "--run", shutil.which("rsync"), "owner@server.invalid"], env)
    steps = ["probe" if "unrestricted" in c else "pull" if "rsync --server" in c else c
             for c in pull.calls().splitlines() if not c.startswith("osascript")]
    assert "could not reach the server: ssh: connect to host" in job.stdout
    if other_key:
        assert job.returncode == 1 and "STOPPED" in job.stdout
        assert steps == ["probe", "sleep 60", "probe"]
        assert "cracked-oura-20261203T043000Z.tar.gpg" not in pull.local_files()
    else:
        assert job.returncode == 0, job.stdout + job.stderr
        assert steps == ["probe", "sleep 60", "probe", "pull"]
        assert pull.local_files()["cracked-oura-20261203T043000Z.tar.gpg"] == b"new"


def test_pull_backups_daily_job_pulls_when_an_older_rrsync_refuses_the_check_with_255(pull):
    rc, out, err, _ = pull.install()
    assert rc == 0, out + err
    # An older (perl) rrsync refuses with its name in the message and may exit 255, as ssh does when it fails.
    pub = " ".join(pull.key.with_suffix(".pub").read_text().split()[:2])
    pull.authorized_keys.write_text(
        'restrict,command="case $SSH_ORIGINAL_COMMAND in rsync*) exec rrsync -ro ~/backups/cracked-oura ;; '
        '*) echo rrsync: not rsync >&2; exit 255 ;; esac" ' + pub + "\n")
    (pull.server_dir / "cracked-oura-20261203T043000Z.tar.gpg").write_bytes(b"new")
    job = _run(["/bin/bash", pull.job, "--run", shutil.which("rsync"), "owner@server.invalid"], pull.env)
    assert job.returncode == 0, job.stdout + job.stderr
    assert pull.local_files()["cracked-oura-20261203T043000Z.tar.gpg"] == b"new"


def test_pull_backups_install_stops_when_the_server_lets_the_key_run_commands(pull):
    # The key added without its restriction: the server would run anything for it.
    rc, out, err, printed = pull.install(authorize=lambda line: line.split(" ", 1)[1])
    assert rc == 1
    assert "the server ran a command for this key" in err
    assert not pull.plist.exists() and not pull.job.exists()
    assert "launchctl" not in pull.calls()


# --- update-phone.sh (Mac) -------------------------------------------------------------------------------------


TEAM = "WPMACT3AM1"
BUNDLE = "com.wpmacfake.secretring"
PHONE_STUBS = {
    "mac-check.sh": '#!/bin/sh\necho "mac-check $*" >>"$STUB_LOG"\nexit "${STUB_MACCHECK_RC:-0}"\n',
    "xcodebuild": r"""#!/bin/bash
echo "xcodebuild $*" >>"$STUB_LOG"
case "$*" in
*-showBuildSettings*)
    # The test bundle's section, first with STUB_TESTS_FIRST: another team and bundle id.
    tests=("Build settings for action build and target OuraRingTests:" "    DEVELOPMENT_TEAM = OTHERTEAM9" \
        "    PRODUCT_BUNDLE_IDENTIFIER = $FAKE_BUNDLE.tests")
    [ -z "${STUB_TESTS_FIRST:-}" ] || printf '%s\n' "${tests[@]}"
    printf '%s\n' "Build settings for action build and target OuraRing:" "    DEVELOPMENT_TEAM = $FAKE_TEAM" \
        "    PRODUCT_BUNDLE_IDENTIFIER = $FAKE_BUNDLE"
    [ -n "${STUB_TESTS_FIRST:-}" ] || printf '%s\n' "${tests[@]}" ;;
*" build")
    echo "Signing Identity: Apple Development ($FAKE_TEAM) for $FAKE_BUNDLE"
    if [ -n "${STUB_BUILD_FAILS:-}" ]; then
        project=$2
        echo "error: No profiles for '$FAKE_BUNDLE' were found (team $FAKE_TEAM)"
        echo "error: $FAKE_BUNDLE and $FAKE_BUNDLE.tests need a provisioning profile"
        echo "error: $HOME/Library/MobileDevice/Provisioning Profiles/x.mobileprovision is missing"
        echo "${project%/ios/OuraRing.xcodeproj}/ios/App/Sources/Sync.swift:3:4: error: e"
        exit 65
    fi
    while [ "$1" != -derivedDataPath ]; do shift; done
    app=$2/Build/Products/Debug-iphoneos/OuraRing.app
    mkdir -p "$app"
    python3 -I -c 'import plistlib, sys; plistlib.dump({"CFBundleIdentifier": sys.argv[2]}, open(sys.argv[1], "wb"))' \
        "$app/Info.plist" "${FAKE_BUILT_BUNDLE:-$FAKE_BUNDLE}" ;;
esac
""",
    "codesign": '#!/bin/sh\necho "Identifier=$FAKE_BUNDLE" >&2\n'
                'echo "TeamIdentifier=${FAKE_BUILT_TEAM:-$FAKE_TEAM}" >&2\n',
    "xcrun": r"""#!/bin/bash
echo "xcrun $*" >>"$STUB_LOG"
case "$1 $2 $3" in
"devicectl list devices")
    phone='{"identifier": "FAKE-PHONE-ID", "hardwareProperties": {"platform": "iOS", "deviceType": "iPhone"},
            "connectionProperties": {"pairingState": "paired"}}'
    [ -z "${STUB_NO_PHONE:-}" ] || phone=
    phone=${FAKE_DEVICES:-$phone}
    echo "{\"result\": {\"devices\": [$phone]}}" >"$5" ;;
"devicectl device install")
    if [ -n "${STUB_UNREACHABLE:-}" ]; then
        echo "ERROR: Unable to install $FAKE_BUNDLE: the device is not reachable (team $FAKE_TEAM)" >&2
        exit 1
    fi
    echo "App installed: bundleID: $FAKE_BUNDLE" ;;
esac
""",
}


class Phone:
    def __init__(self, root: Path) -> None:
        self.root = root
        self.home = root / "home"
        self.home.mkdir(mode=0o700)
        self.bins = root / "bin"
        for name in ("xcodebuild", "codesign", "xcrun"):
            _write(self.bins / name, PHONE_STUBS[name])
        self.log = root / "stub.log"
        self.env = _env(root, self.home, _gnupghome(root / "gnupg-unused"), self.bins, STUB_LOG=str(self.log),
                        FAKE_TEAM=TEAM, FAKE_BUNDLE=BUNDLE, GIT_CONFIG_NOSYSTEM="1", GIT_AUTHOR_NAME="t",
                        GIT_AUTHOR_EMAIL="t@example.invalid", GIT_COMMITTER_NAME="t",
                        GIT_COMMITTER_EMAIL="t@example.invalid")
        self.origin = root / "origin.git"
        self.clone = root / "clone"
        self.git("init", "-q", "--bare", "-b", "main", str(self.origin), cwd=root)
        self.git("clone", "-q", str(self.origin), str(self.clone), cwd=root)
        _write(self.clone / "ios" / "scripts" / "update-phone.sh", UPDATE_PHONE.read_text())
        _write(self.clone / "ios" / "scripts" / "mac-check.sh", PHONE_STUBS["mac-check.sh"])
        _write(self.clone / "ios" / ".gitignore", (REPO / "ios" / ".gitignore").read_text(), 0o644)
        self.git("add", "-A")
        self.git("commit", "-qm", "first")
        self.git("push", "-q", "origin", "HEAD:main")
        self.git("branch", "-q", "--set-upstream-to=origin/main")
        # A newer commit on origin, for git pull --ff-only to bring.
        other = root / "other"
        self.git("clone", "-q", str(self.origin), str(other), cwd=root)
        _write(other / "NEWER", "x", 0o644)
        self.git("add", "NEWER", cwd=other)
        self.git("commit", "-qm", "newer", cwd=other)
        self.git("push", "-q", "origin", "HEAD:main", cwd=other)
        self.stamp = self.clone / "ios" / "Local.phone-stamp"

    def git(self, *args: str, cwd: Path = None) -> str:
        return subprocess.run(["git", *args], cwd=cwd or self.clone, env=self.env, check=True, capture_output=True,
                              text=True, timeout=60).stdout

    def write_stamp(self, team: str = TEAM, bundle: str = BUNDLE) -> None:
        """The stamp of an install with this team and bundle id."""
        def sha(value: str) -> str:
            return hashlib.sha256(value.encode()).hexdigest()

        self.stamp.write_text(f"team {sha(team)}\nbundle {sha(bundle)}\n")

    def run(self, stdin: str = "", **env: str):
        return _run([self.clone / "ios" / "scripts" / "update-phone.sh"], {**self.env, **env}, stdin=stdin)

    def calls(self) -> str:
        return self.log.read_text() if self.log.exists() else ""

    def installed(self) -> bool:
        return "devicectl device install app --device FAKE-PHONE-ID " in self.calls()


@pytest.fixture
def phone(tmp_path):
    return Phone(tmp_path)


def _no_ids(result, bundle: str = BUNDLE) -> None:
    printed = result.stdout + result.stderr
    assert TEAM not in printed and bundle not in printed, printed


def test_update_phone_pulls_checks_builds_and_installs_when_the_stamp_matches(phone):
    phone.write_stamp()
    stamp = phone.stamp.read_text()
    result = phone.run()
    assert result.returncode == 0, result.stdout + result.stderr
    _no_ids(result)
    assert (phone.clone / "NEWER").exists()  # git pull --ff-only
    calls = phone.calls()
    assert "mac-check --quick\n" in calls
    assert ("-scheme OuraRing -configuration Debug -destination generic/platform=iOS -derivedDataPath "
            f"{phone.clone}/ios/mac-results/DerivedData -allowProvisioningUpdates build\n") in calls
    assert phone.installed()
    assert phone.stamp.read_text() == stamp
    # The stamp is gitignored and holds hashes only.
    assert phone.git("status", "--porcelain", "--", "ios") == ""
    assert TEAM not in stamp and BUNDLE not in stamp


@pytest.mark.parametrize("which", ["team", "bundle id"])
def test_update_phone_refuses_another_team_or_bundle_id_and_never_prints_them(phone, which):
    phone.write_stamp(**({"team": "OTHERTEAM9"} if which == "team" else {"bundle": "com.wpmacfake.other"}))
    stamp = phone.stamp.read_text()
    result = phone.run()
    assert result.returncode == 3, result.stdout + result.stderr
    assert f"REFUSED: the {which} that Xcode would sign with" in result.stderr
    assert result.stderr.endswith("If ios/Local.xcconfig is right and the stamp is wrong, do not delete the stamp: "
                                  "send this output and ask.\n")
    _no_ids(result)
    assert " build\n" not in phone.calls() and not phone.installed()
    assert phone.stamp.read_text() == stamp


@pytest.mark.parametrize("built", [{"FAKE_BUILT_BUNDLE": "com.wpmacfake.secretring.second"},
                                   {"FAKE_BUILT_TEAM": "OTHERTEAM9"}], ids=["bundle id", "team"])
def test_update_phone_refuses_a_built_app_with_another_bundle_id_or_team(phone, built):
    phone.write_stamp()
    result = phone.run(**built)
    assert result.returncode == 1
    assert "built app's bundle id or signing team" in result.stderr
    _no_ids(result)
    assert not phone.installed()


def test_update_phone_refuses_the_placeholder_bundle_id(phone):
    result = phone.run(stdin="yes\n", FAKE_BUNDLE="org.crackedoura.ring")
    assert result.returncode == 1
    assert "docs/setup.md step 4.2" in result.stderr
    assert " build\n" not in phone.calls() and not phone.installed() and not phone.stamp.exists()


def test_update_phone_reads_the_app_target_whatever_the_order_of_the_sections(phone):
    phone.write_stamp()
    result = phone.run(STUB_TESTS_FIRST="1")
    assert result.returncode == 0, result.stdout + result.stderr
    assert phone.installed()


def test_update_phone_stops_when_shasum_fails(phone):
    _write(phone.bins / "shasum", "#!/bin/sh\nexit 127\n")
    first = phone.run(stdin="yes\n")
    assert first.returncode == 1 and "cannot compute SHA-256" in first.stderr
    assert not phone.installed() and not phone.stamp.exists()
    # A stamp of empty hashes must not match empty hashes either.
    phone.stamp.write_text("team \nbundle \n")
    again = phone.run(stdin="yes\n")
    assert again.returncode == 1 and not phone.installed()


def test_update_phone_first_install_asks_then_records_the_stamp(phone):
    no = phone.run(stdin="no\n")
    assert no.returncode == 1 and not phone.installed() and not phone.stamp.exists()
    _no_ids(no)
    yes = phone.run(stdin="yes\n")
    assert yes.returncode == 0, yes.stdout + yes.stderr
    assert ("Only type yes if this is the same Mac and the same ios/Local.xcconfig you used to install Cracked Oura,\n"
            "and you have not changed the team or bundle id since. If unsure, type no and use Xcode Run once.\n"
            ) in yes.stdout
    _no_ids(yes)
    assert phone.installed()
    team_sha, bundle_sha = (hashlib.sha256(v.encode()).hexdigest() for v in (TEAM, BUNDLE))
    assert phone.stamp.read_text() == f"team {team_sha}\nbundle {bundle_sha}\n"


@pytest.mark.parametrize("trouble", ["STUB_UNREACHABLE", "STUB_NO_PHONE"])
def test_update_phone_falls_back_to_xcode_run_when_devicectl_cannot_install(phone, trouble):
    result = phone.run(stdin="yes\n", **{trouble: "1"})
    assert result.returncode == 4, result.stdout + result.stderr
    assert "Open ios/OuraRing.xcodeproj in Xcode" in result.stdout
    assert "DO NOT accept" in result.stdout
    _no_ids(result)
    if trouble == "STUB_UNREACHABLE":
        assert "Unable to install <bundle id>: the device is not reachable (team <team>)" in result.stderr
    assert not phone.stamp.exists()  # nothing was installed, so nothing is recorded


def _device(identifier: str, kind: str = "iPhone", **conn: str) -> Dict:
    return {"identifier": identifier, "hardwareProperties": {"platform": "iOS", "deviceType": kind},
            "connectionProperties": {"pairingState": "paired", **conn}}


SIMULATORS = [_device(f"FAKE-SIM-{n}", transportType="sameMachine") for n in range(6)]
WIRED = _device("FAKE-PHONE-ID", transportType="wired")
DEVICE_LISTS = {
    "the owner's list": SIMULATORS + [_device("FAKE-IPAD-SIM", "iPad", transportType="sameMachine"),
                                      _device("FAKE-IPAD", "iPad", transportType="localNetwork"), WIRED],
    "over the network": SIMULATORS + [_device("FAKE-PHONE-ID", transportType="localNetwork")],
    "no transportType": SIMULATORS + [_device("FAKE-PHONE-ID")],
    "null transportType": SIMULATORS + [_device("FAKE-PHONE-ID", transportType=None)],
    "only simulators": SIMULATORS,
    "one simulator": SIMULATORS[:1],
    "two real iPhones": SIMULATORS + [WIRED, _device("FAKE-PHONE-2", transportType="localNetwork")],
}


@pytest.mark.parametrize("name", DEVICE_LISTS)
def test_update_phone_picks_the_one_real_iphone_and_never_a_simulator(phone, name):
    devices = ",".join(json.dumps(d) for d in DEVICE_LISTS[name])
    result = phone.run(stdin="yes\n", FAKE_DEVICES=devices)
    if name in ("only simulators", "one simulator", "two real iPhones"):
        assert result.returncode == 4, result.stdout + result.stderr
        assert "devicectl device install" not in phone.calls()
    else:
        assert result.returncode == 0, result.stdout + result.stderr
        assert phone.installed()


def test_update_phone_stops_on_a_failed_check_without_printing_the_ids(phone):
    phone.write_stamp()
    checks = phone.run(STUB_MACCHECK_RC="1")
    assert checks.returncode == 1 and "mac-check.sh --quick failed" in checks.stderr
    assert "-showBuildSettings" not in phone.calls()
    _no_ids(checks)
    assert not phone.installed()


# The second bundle id holds the team: replacing the team first would leave the rest of the bundle id shown.
@pytest.mark.parametrize("bundle", [BUNDLE, f"com.{TEAM}.secretring"])
def test_update_phone_shows_build_errors_with_the_ids_and_paths_replaced(phone, bundle):
    phone.write_stamp(bundle=bundle)
    build = phone.run(STUB_BUILD_FAILS="1", FAKE_BUNDLE=bundle)
    assert build.returncode == 1 and "the build failed" in build.stderr
    for line in ("   error: No profiles for '<bundle id>' were found (team <team>)\n",
                 "   error: <bundle id> and <bundle id>.tests need a provisioning profile\n",
                 "   error: ~/Library/MobileDevice/Provisioning Profiles/x.mobileprovision is missing\n",
                 "   ios/App/Sources/Sync.swift:3:4: error: e\n"):
        assert line in build.stdout, build.stdout
    assert str(phone.home) not in build.stdout and str(phone.clone) not in build.stdout
    _no_ids(build, bundle)
    assert "secretring" not in build.stdout
    assert not phone.installed()
