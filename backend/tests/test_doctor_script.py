"""
deploy/doctor.sh: every line done and not done, and nothing written (WP-DOCTOR).

A server where every item is done is built once per test process, under pytest's temporary directory:
- a data directory made by the real backend: its database (init_db), the role live, a password (set-password)
  and the two files the sync service writes when it loads;
- backup.conf and backup_status.json;
- a pki/ directory made by the real oura-access.sh (init for oura.example.test, add-device iphone);
- an nginx directory holding what `oura-access.sh render` makes, enabled;
- a throwaway tree with a copy of doctor.sh and oura-access.sh, whose backend/venv/bin/python hands each call
  to the real CLI of this repository. Only for `ring status` it can print a canned status instead, made by the
  CLI's own _status_lines, since a registered ring with a key cannot be made on demand.
A bin directory first on PATH holds a fake systemctl, loginctl, getent and sudo. The fake getent maps
oura.example.test to an address; a listener of this test answers on 127.0.0.1 at a port in 28100-28999.

Each test copies that server, changes one thing, and runs doctor.sh. Every run checks that the copy, the
tree and HOME are byte for byte, mode and mtime as before, that no start, restart, enable or sudo was asked
for, and that no password or certificate content was printed.
"""
import hashlib
import json
import os
import random
import re
import shlex
import shutil
import socket
import subprocess
import sys
import threading
import time
from datetime import datetime, timezone
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "deploy" / "doctor.sh"
ACCESS = REPO / "deploy" / "remote-access" / "oura-access.sh"
TEMPLATE = REPO / "deploy" / "remote-access" / "nginx-site.conf.template"
OPENSSL = "/usr/bin/openssl" if os.access("/usr/bin/openssl", os.X_OK) else shutil.which("openssl")
UNIT = "wp-ops-test-unit"
HOST = "oura.example.test"
SERIAL = "WPOPS0TEST1"  # made up
PASSWORD = "wp-ops doctor test password"
NGINX_CONF_DIR = "/etc/nginx/cracked-oura"  # only a string in the rendered site; nothing reads it
DONE_LABELS = {"service", "password", "access.env", "nginx site", "devices", "role", "backup.conf", "backup timer",
               "linger", "last backup", "backup disk", "remote address", f"ring {SERIAL}", f"last upload {SERIAL}"}

pytestmark = pytest.mark.skipif(not shutil.which("bash") or not OPENSSL, reason="needs bash and openssl")

# backend/venv/bin/python of the throwaway tree: refuses a data directory or HOME outside the sandbox, notes the
# call and the environment doctor.sh gave it, then runs the real CLI (or prints the canned ring status).
PYTHON_WRAPPER = r'''#!/usr/bin/env bash
case ${CRACKED_OURA_DATA_DIR:-$HOME/.local/share/CrackedOura}/ in "$FAKE_SANDBOX"/*) ;; *) exit 97 ;; esac
case $HOME/ in "$FAKE_SANDBOX"/*) ;; *) exit 97 ;; esac
printf 'python PYTHONDONTWRITEBYTECODE=%s TZ=%s %s\n' "${PYTHONDONTWRITEBYTECODE-}" "${TZ-}" "$*" >> "$FAKE_LOG"
if [ "$*" = "-m backend.src.cli ring status" ] && [ -n "${FAKE_RING_FAIL-}" ]; then
    echo "Error: The database stayed busy for 30 seconds; try again." >&2
    exit 1
fi
if [ "$*" = "-m backend.src.cli ring status" ] && [ -n "${FAKE_RING_STATUS-}" ]; then
    cat -- "$FAKE_RING_STATUS"
    exit 0
fi
cd -- "$REAL_REPO" && exec "$REAL_PY" "$@"
'''

FAKE_SYSTEMCTL = r'''#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "$FAKE_LOG"
# The scope probe: the system manager has the unit only when FAKE_SYSTEM_LOAD says so; then the service is
# asked about there and never in the user manager, and the backup timer stays a user unit.
if [ "$*" = "--system show -p LoadState --value UNIT" ]; then
    [ "${FAKE_SYSTEM_LOAD:-}" != fail ] || exit 1
    echo "${FAKE_SYSTEM_LOAD:-not-found}"
    exit 0
fi
if [ "${FAKE_SYSTEM_LOAD:-}" = loaded ]; then
    case "$1 ${!#}" in "--system UNIT" | "--user UNIT-backup.timer") ;; *) exit 97 ;; esac
else
    [ "$1" = --user ] || exit 97
    case ${!#} in UNIT | UNIT-backup.timer) ;; *) exit 97 ;; esac
fi
case $2 in
    show) echo "$FAKE_LOAD" ;;
    is-active) [ "$3" = --quiet ] || echo "$FAKE_ACTIVE"; [ "$FAKE_ACTIVE" = active ] ;;
    is-enabled) echo "$FAKE_TIMER"; [ "$FAKE_TIMER" = enabled ] ;;
    *) echo FORBIDDEN >> "$FAKE_LOG"; exit 99 ;;
esac
'''.replace("UNIT", UNIT)

FAKE_LOGINCTL = r'''#!/usr/bin/env bash
printf 'loginctl %s\n' "$*" >> "$FAKE_LOG"
[ "$1" = show-user ] || { echo FORBIDDEN >> "$FAKE_LOG"; exit 99; }
echo "$FAKE_LINGER"
'''

FAKE_GETENT = r'''#!/usr/bin/env bash
printf 'getent %s\n' "$*" >> "$FAKE_LOG"
[ "$1 $2" = "ahostsv4 HOST" ] && [ -n "$FAKE_ADDR" ] || exit 2
echo "$FAKE_ADDR      STREAM HOST"
echo "$FAKE_ADDR      DGRAM"
'''.replace("HOST", HOST)

FAKE_SUDO = '#!/bin/sh\necho FORBIDDEN sudo "$@" >> "$FAKE_LOG"\nexit 99\n'


def _executable(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(0o755)


def _accepting_listener() -> socket.socket:
    """A TCP listener on 127.0.0.1 at a free port in 28100-28999 that accepts and closes every connection."""
    for port in random.sample(range(28100, 29000), 900):
        sock = socket.socket()
        try:
            sock.bind(("127.0.0.1", port))
        except OSError:
            sock.close()
            continue
        sock.listen(16)

        def serve():
            while True:
                try:
                    conn, _ = sock.accept()
                except OSError:
                    return
                conn.close()

        threading.Thread(target=serve, daemon=True).start()
        return sock
    pytest.skip("no free port in 28100-28999")


class Golden:
    """The all-done server every test copies (see the module docstring)."""

    def __init__(self, base: Path, sandbox: Path):
        self.base, self.sandbox = base, sandbox
        self.data, self.nginx, self.tree, self.bin = base / "data", base / "nginx", base / "tree", base / "bin"
        self.home = base / "home"
        for d in (self.home, base / "tmp"):
            d.mkdir(mode=0o700)
        self.data.mkdir(mode=0o700)
        self.listener = _accepting_listener()
        self.port = self.listener.getsockname()[1]

        env = {"PATH": os.environ["PATH"], "HOME": str(self.home), "TMPDIR": str(base / "tmp"),
               "CRACKED_OURA_DATA_DIR": str(self.data), "CRACKED_OURA_PKI_DIR": str(self.data / "pki"),
               "PYTHONDONTWRITEBYTECODE": "1", "OPENSSL": OPENSSL, "LANG": "C.UTF-8"}

        def real(*args, stdin=None):
            subprocess.run(args, cwd=REPO, env=env, input=stdin, check=True, capture_output=True, text=True,
                           timeout=120)

        real(sys.executable, "-c", "from backend.src import database; database.init_db()")
        real(sys.executable, "-m", "backend.src.cli", "ring", "init-role", "live")
        real(sys.executable, "-m", "backend.src.cli", "set-password", "--stdin", stdin=PASSWORD + "\n")
        # oura_config.json, as the service writes it when it loads the configuration.
        real(sys.executable, "-c", "from backend.src.config import config_manager")
        (self.data / "backup.conf").write_text("RECIPIENT=" + "0" * 40 + "\n")
        (self.data / "backup.conf").chmod(0o600)
        real("bash", str(ACCESS), "init", HOST, str(self.port))
        real("bash", str(ACCESS), "add-device", "iphone")
        self.device_password = (self.data / "pki" / "devices" / "iphone.password").read_text().strip()

        site = subprocess.run(["bash", str(ACCESS), "render", str(self.port), NGINX_CONF_DIR], env=env, check=True,
                              capture_output=True, text=True).stdout
        (self.nginx / "sites-available").mkdir(parents=True)
        (self.nginx / "sites-enabled").mkdir()
        (self.nginx / "sites-available" / "cracked-oura").write_text(site)
        (self.nginx / "sites-enabled" / "cracked-oura").symlink_to("../sites-available/cracked-oura")

        _executable(self.tree / "deploy" / "doctor.sh", SCRIPT.read_text())
        _executable(self.tree / "deploy" / "remote-access" / "oura-access.sh", ACCESS.read_text())
        shutil.copy2(TEMPLATE, self.tree / "deploy" / "remote-access" / TEMPLATE.name)
        _executable(self.tree / "backend" / "venv" / "bin" / "python", PYTHON_WRAPPER)
        _executable(self.bin / "systemctl", FAKE_SYSTEMCTL)
        _executable(self.bin / "loginctl", FAKE_LOGINCTL)
        _executable(self.bin / "getent", FAKE_GETENT)
        _executable(self.bin / "sudo", FAKE_SUDO)


@pytest.fixture(scope="module")
def golden(tmp_path_factory):
    g = Golden(tmp_path_factory.mktemp("doctor-golden"), tmp_path_factory.getbasetemp())
    yield g
    g.listener.close()


def _when_utc(ms):
    """cli._when as the CLI prints it under TZ=UTC, which is how doctor.sh runs it."""
    return "never" if ms is None else datetime.fromtimestamp(ms / 1000, tz=timezone.utc).strftime("%Y-%m-%d %H:%M %Z")


def _ring_status(monkeypatch, state="registered", escrowed=True, offline=True, verified=True, upload_age_s=3600,
                 reset=None, pending=None):
    """
    What `cli ring status` prints for one ring, made by the CLI's own _status_lines. escrowed=None: ring_keys.json
    could not be read (service.UNKNOWN_KEY_BLOCK). reset: (reporting device, repair device) of a reset record,
    "cli" for `cli ring mark-reset`; pending: the device that escrowed a pending key (amendment 29 section 7.1).
    """
    from backend.src import cli

    monkeypatch.setattr(cli, "_when", _when_utc)
    now_ms = int(time.time() * 1000)
    ring = {
        "serial": SERIAL, "state": state, "hardware_id": None, "firmware": None, "cutover_at": "2026-12-01T00:00:00",
        "end_at": None, "records_total": 10, "records_24h": 5, "last_record_local": None, "decode": {},
        "last_upload": None if upload_age_s is None else
        {"at_ms": now_ms - upload_age_s * 1000, "device": "iphone", "records": 3},
        "key": {"escrowed": escrowed, "fingerprint": "0123456789abcdef", "verified": verified,
                "offline_copy_confirmed": offline, "confirmed_copies": int(bool(escrowed)) + int(offline),
                "warning": None,
                "pending": pending and {"fingerprint": "fedcba9876543210", "device": pending,
                                        "set_at_ms": now_ms - 600_000}},
    }
    if reset:
        ring.update(reset_at_ms=now_ms - 3_600_000, reset_device=reset[0], repair_device=reset[1])
    status = {"role": "live", "server_time_ms": now_ms, "backup": {"last_ok_at_ms": now_ms}, "rings": [ring],
              "import_retry": None}
    return "\n".join(cli._status_lines(status) + ["", "Device tokens:   none"]) + "\n"


class Box:
    """One test's copy of the golden server."""

    def __init__(self, golden: Golden, base: Path):
        self.golden, self.base = golden, base
        self.data, self.nginx, self.home = base / "data", base / "nginx", base / "home"
        shutil.copytree(golden.data, self.data, symlinks=True)
        shutil.copytree(golden.nginx, self.nginx, symlinks=True)
        self.home.mkdir(mode=0o700)
        self.log = base / "calls.log"
        self.ring_file = base / "ring-status.txt"
        self.site = self.nginx / "sites-available" / "cracked-oura"
        self.backup_status()

    def backup_status(self, age_s=3600, same_fs=False):
        now_ms = int(time.time() * 1000)
        (self.data / "backup_status.json").write_text(json.dumps(
            {"last_ok_at_ms": now_ms - age_s * 1000, "archive": "cracked-oura-20261211T043000Z.tar.gpg",
             "dest_same_filesystem": same_fs}) + "\n")

    def snapshot(self):
        """Every path under the copy, the tree and HOME: type, mode, size, mtime and content or link target."""
        seen = {}
        for root in (self.data, self.nginx, self.home, self.golden.tree, self.golden.bin):
            for path in [root, *sorted(root.rglob("*"))]:
                st = path.lstat()
                if path.is_symlink():
                    content = os.readlink(path)
                elif path.is_file():
                    try:
                        content = hashlib.sha256(path.read_bytes()).hexdigest()
                    except PermissionError:
                        content = "unreadable"
                else:
                    content = None
                seen[str(path)] = (st.st_mode, st.st_size, st.st_mtime_ns, content)
        return seen

    def run(self, ring, **fake):
        """
        Runs doctor.sh with `ring` as what `ring status` prints (None: the real CLI runs). Returns (exit code,
        {label: (done, reason, next)}, output).
        """
        self.log.write_text("")
        if ring:
            self.ring_file.write_text(ring)
        env = {
            "PATH": f"{self.golden.bin}{os.pathsep}{os.environ['PATH']}",
            "HOME": str(self.home), "LANG": "C.UTF-8", "OPENSSL": OPENSSL,
            "XDG_RUNTIME_DIR": str(self.base / "no-runtime"),
            "DBUS_SESSION_BUS_ADDRESS": f"unix:path={self.base}/no-bus",
            "CRACKED_OURA_DATA_DIR": str(self.data), "CRACKED_OURA_UNIT": UNIT,
            "CRACKED_OURA_NGINX_ETC": str(self.nginx),
            "FAKE_SANDBOX": str(self.golden.sandbox), "FAKE_LOG": str(self.log),
            "REAL_REPO": str(REPO), "REAL_PY": sys.executable,
            "FAKE_RING_STATUS": str(self.ring_file) if ring else "",
            "FAKE_LOAD": "loaded", "FAKE_ACTIVE": "active", "FAKE_TIMER": "enabled", "FAKE_LINGER": "yes",
            "FAKE_ADDR": "127.0.0.1",
        }
        env.update(fake)
        env = {k: v for k, v in env.items() if v is not None}  # None: not set at all
        before = self.snapshot()
        result = subprocess.run(["bash", str(self.golden.tree / "deploy" / "doctor.sh")], env=env,
                                capture_output=True, text=True, timeout=120)
        assert self.snapshot() == before, "doctor.sh changed a file"
        log = self.log.read_text()
        assert "FORBIDDEN" not in log and " exit 97" not in log, log
        output = result.stdout + result.stderr
        for secret in (PASSWORD, self.golden.device_password, "BEGIN", "PRIVATE KEY"):
            assert secret not in output
        lines = {}
        for line in result.stdout.splitlines():
            match = re.fullmatch(r"\[(done|not done)\] ([^:]+): (.*)", line)
            assert match, f"not a checklist line: {line!r}"
            reason, _, next_step = match.group(3).partition(" → next: ")
            assert (match.group(1) == "done") == (next_step == ""), line
            assert match.group(2) not in lines, f"printed twice: {line!r}"
            lines[match.group(2)] = (match.group(1) == "done", reason, next_step)
        return result.returncode, lines, output


@pytest.fixture
def box(golden, tmp_path):
    return Box(golden, tmp_path)


def test_everything_done_exits_0_and_runs_the_real_cli_without_bytecode(box, monkeypatch):
    rc, lines, output = box.run(_ring_status(monkeypatch))
    assert rc == 0, output
    assert set(lines) == DONE_LABELS
    assert all(done for done, _, _ in lines.values()), output
    assert lines["remote address"][1] == f"{HOST} resolves and port {box.golden.port} answers"
    assert lines[f"last upload {SERIAL}"][1] == "1 hour ago"
    assert "python PYTHONDONTWRITEBYTECODE=1 TZ=UTC -m backend.src.cli status" in box.log.read_text()


def _rm(rel):
    return lambda b: (b.data / rel).unlink()


def _write(rel, text):
    return lambda b: (b.data / rel).write_text(text)


def _chmod(rel, mode):
    return lambda b: (b.data / rel).chmod(mode)


RING_LINES_GONE = {f"ring {SERIAL}", f"last upload {SERIAL}"}

# (id, change to the copy, fake settings, canned ring status (None: the real CLI), the items now not done,
#  the item to look at, what its next step says)
CASES = [
    ("service-inactive", None, {"FAKE_ACTIVE": "inactive"}, {}, {"service"}, "service",
     f"systemctl --user start {UNIT}"),
    ("service-not-installed", None, {"FAKE_LOAD": "not-found"}, {}, {"service"}, "service",
     "sudo deploy/systemd/system-unit.sh install"),
    ("scope-probe-fails", None, {"FAKE_SYSTEM_LOAD": "fail"}, {}, {"service"}, "service",
     f"systemctl --system show -p LoadState --value {UNIT}"),
    ("system-unit-inactive", None, {"FAKE_SYSTEM_LOAD": "loaded", "FAKE_ACTIVE": "inactive"}, {}, {"service"},
     "service", f"systemctl --system start {UNIT}"),
    ("password-not-set", _rm("auth.json"), {}, {}, {"password"}, "password", "-m backend.src.cli set-password"),
    ("access-env-missing", _rm("pki/access.env"), {}, {}, {"access.env", "nginx site", "devices", "remote address"},
     "access.env", "oura-access.sh init <hostname> 27443"),
    ("nginx-site-differs", lambda b: b.site.write_text(b.site.read_text() + "# edited\n"), {}, {}, {"nginx site"},
     "nginx site", "sudo "),
    ("nginx-site-missing", lambda b: b.site.unlink(), {}, {}, {"nginx site"}, "nginx site", "oura-access.sh install"),
    ("nginx-site-not-enabled", lambda b: (b.nginx / "sites-enabled" / "cracked-oura").unlink(), {}, {},
     {"nginx site"}, "nginx site", "oura-access.sh install"),
    ("nginx-site-unreadable", lambda b: b.site.chmod(0), {}, {}, {"nginx site"}, "nginx site", "| sudo diff - "),
    ("no-devices", _write("pki/devices.map", ""), {}, {}, {"devices"}, "devices", "oura-access.sh add-device <name>"),
    ("role-scratch", _write("instance_role", "scratch\n"), {}, {}, {"role", "ring", "last upload"}, "role",
     "unset CRACKED_OURA_DATA_DIR and run deploy/doctor.sh again; if this is the live data directory, see "
     "docs/setup.md section 5.1"),
    ("role-unreadable", _chmod("instance_role", 0), {}, {}, {"role", "ring", "last upload"}, "role",
     "docs/setup.md section 5.1"),
    ("role-missing", _rm("instance_role"), {}, {}, {"role", "ring", "last upload"}, "role", "ring init-role live"),
    ("backup-conf-missing", _rm("backup.conf"), {}, {}, {"backup.conf"}, "backup.conf", "docs/setup.md step 3"),
    ("timer-disabled", None, {"FAKE_TIMER": "disabled"}, {}, {"backup timer"}, "backup timer",
     f"systemctl --user enable --now {UNIT}-backup.timer"),
    ("timer-not-installed", None, {"FAKE_TIMER": "not-found"}, {}, {"backup timer"}, "backup timer",
     "deploy/systemd/$u"),
    ("linger-off", None, {"FAKE_LINGER": "no"}, {}, {"linger"}, "linger", "sudo loginctl enable-linger "),
    ("backup-3-days-old", lambda b: b.backup_status(age_s=3 * 86400), {}, {}, {"last backup"}, "last backup",
     "deploy/backup-data.sh"),
    ("backup-never", _rm("backup_status.json"), {}, {}, {"last backup", "backup disk"}, "last backup",
     "deploy/backup-data.sh"),
    ("backup-same-disk-no-mac-pull", lambda b: b.backup_status(same_fs=True), {}, {}, {"backup disk"}, "backup disk",
     "on the Mac, run deploy/mac/pull-backups.sh --install <server>, then add the line it prints to "
     "~/.ssh/authorized_keys"),
    ("dns-does-not-resolve", None, {"FAKE_ADDR": ""}, {}, {"remote address"}, "remote address",
     f"getent ahostsv4 {HOST}"),
    ("port-does-not-answer", None, {"FAKE_ADDR": "127.0.0.2"}, {}, {"remote address"}, "remote address",
     "forward TCP"),
    ("ring-authorised-only", None, {}, {"state": "authorised"}, {f"ring {SERIAL}"}, f"ring {SERIAL}",
     "wizard on the app's Ring tab"),
    ("key-offline-copy-unconfirmed", None, {}, {"offline": False}, {f"ring {SERIAL}"}, f"ring {SERIAL}",
     f"-m backend.src.cli ring confirm-key {SERIAL}"),
    ("key-not-proven", None, {}, {"verified": False}, {f"ring {SERIAL}"}, f"ring {SERIAL}", "sync the ring"),
    ("key-not-stored", None, {}, {"escrowed": False, "offline": False}, {f"ring {SERIAL}"}, f"ring {SERIAL}",
     "finish the wizard"),
    ("upload-3-days-old", None, {}, {"upload_age_s": 3 * 86400}, {f"last upload {SERIAL}"}, f"last upload {SERIAL}",
     "sync the ring"),
    ("upload-37-hours-old", None, {}, {"upload_age_s": 37 * 3600}, {f"last upload {SERIAL}"},
     f"last upload {SERIAL}", "sync the ring"),
    ("backup-49-hours-old", lambda b: b.backup_status(age_s=49 * 3600), {}, {}, {"last backup"}, "last backup",
     "deploy/backup-data.sh"),
    ("key-file-unreadable", None, {}, {"escrowed": None, "offline": False}, {f"ring {SERIAL}"}, f"ring {SERIAL}",
     "docs/disaster-restore.md"),
    ("ring-status-fails", None, {"FAKE_RING_FAIL": "1"}, {}, {"ring", "last upload"}, "ring",
     "-m backend.src.cli ring status"),
    ("upload-none", None, {}, {"upload_age_s": None}, {f"last upload {SERIAL}"}, f"last upload {SERIAL}",
     "sync the ring"),
    ("ring-reset-reported", None, {}, {"reset": ("old-phone", "new-phone")}, {f"ring {SERIAL}"}, f"ring {SERIAL}",
     "finish setting it up on new-phone (Ring tab)"),
    ("ring-reset-marked-by-cli", None, {}, {"reset": ("cli", "new-phone")}, {f"ring {SERIAL}"}, f"ring {SERIAL}",
     f"-m backend.src.cli ring mark-reset {SERIAL} --clear"),
    ("ring-key-pending-left-over", None, {}, {"pending": "new-phone", "offline": False}, {f"ring {SERIAL}"},
     f"ring {SERIAL}", f"-m backend.src.cli ring confirm-key {SERIAL}"),  # the key decides; the left-over is a note
    ("ring-authorised-with-a-reset", None, {}, {"state": "authorised", "reset": ("cli", "new-phone")},
     {f"ring {SERIAL}"}, f"ring {SERIAL}", "finish setting it up on new-phone (Ring tab)"),
    ("no-ring-real-cli", None, {}, None, {"ring", "last upload"}, "ring", "-m backend.src.cli ring authorise <serial>"),
    ("data-dir-not-private", lambda b: b.data.chmod(0o750), {}, {}, {"password", "ring", "last upload"}, "password",
     "chmod 700 "),
    ("database-not-private", _chmod("oura_database.db", 0o644), {}, {}, {"ring", "last upload"}, "ring",
     "chmod 600 "),
]


@pytest.mark.parametrize("change, fake, ring, not_done, item, next_step",
                         [case[1:] for case in CASES], ids=[case[0] for case in CASES])
def test_each_item_not_done_says_why_and_what_comes_next(box, monkeypatch, change, fake, ring, not_done, item,
                                                         next_step):
    if change:
        change(box)
    canned = None if ring is None else _ring_status(monkeypatch, **ring)
    rc, lines, output = box.run(ring=canned, **fake)
    assert rc == 1, output
    assert {label for label, (done, _, _) in lines.items() if not done} == not_done, output
    # Every other item is still there and done (the ring's lines become one "ring" line without the role).
    expected_done = DONE_LABELS - not_done
    if "ring" in not_done:
        expected_done -= RING_LINES_GONE
    if ring and ring.get("state") == "authorised":
        expected_done -= {f"last upload {SERIAL}"}
    assert {label for label, (done, _, _) in lines.items() if done} == expected_done, output
    assert next_step in lines[item][2], output
    if item == "role" and "init-role" not in next_step:  # a marker exists: init-role would not change it
        assert "init-role" not in lines[item][2], output
    if item == "nginx site" and next_step.startswith("| sudo"):
        assert "can't check without sudo" in lines[item][1]


@pytest.mark.parametrize("reset, pending, reason, next_step", [
    (None, None, "registered; key: 2 of 2 copies confirmed, proven on the ring", ""),
    (("old-phone", "new-phone"), None, "registered; in a re-pair: a reset is recorded, to be set up again on new-phone",
     "finish setting it up on new-phone (Ring tab); only if the record is wrong: (cd {repo} && "
     "backend/venv/bin/python -m backend.src.cli ring mark-reset " + SERIAL + " --clear)"),
    (None, "new-phone", "registered; key: 2 of 2 copies confirmed, proven on the ring; a left-over pending key "
     "(fingerprint fedcba9876543210) stays until the next re-pair replaces it", ""),
    (("cli", "new-phone"), "other-phone", "registered; in a re-pair: a reset is recorded, to be set up again on "
     "new-phone; a new key escrowed by other-phone is not proven on the ring yet",
     "finish setting it up on new-phone (Ring tab); only if the record is wrong: (cd {repo} && "
     "backend/venv/bin/python -m backend.src.cli ring mark-reset " + SERIAL + " --clear)"),
])
def test_a_reset_record_is_never_a_done_key(box, monkeypatch, reset, pending, reason, next_step):
    """
    Amendment 29 section 7.1: while a reset record stands the ring is in a re-pair; the key is not reported as fine.
    A pending key without one is a left-over (audit 1 F3): the key is judged as usual, with a note.
    """
    rc, lines, output = box.run(_ring_status(monkeypatch, reset=reset, pending=pending))
    done, got_reason, got_next = lines[f"ring {SERIAL}"]
    assert (done, got_reason) == (next_step == "", reason), output
    assert got_next == next_step.replace("{repo}", shlex.quote(os.path.realpath(box.golden.tree))), output
    assert rc == (0 if done else 1) and lines[f"last upload {SERIAL}"][0], output


CLEAR = "; only if the record is wrong: (cd {repo} && backend/venv/bin/python -m backend.src.cli ring mark-reset " \
    + SERIAL + " --clear)"
SOMEWHERE = "finish setting it up on the phone that `cli ring status` names (Ring tab)"


@pytest.mark.parametrize("reset, pending, edit, reason, next_step", [
    (("old-phone", "New.Phone"), None, None, "registered; in a re-pair: a reset is recorded", SOMEWHERE + CLEAR),
    (("old-phone", "new-phone"), None, ("Ring reset reported by", "Reset noted from"),
     "registered; in a re-pair: a reset is recorded, to be set up again on new-phone",
     "finish setting it up on new-phone (Ring tab)" + CLEAR),
    (("old-phone", "new-phone"), None, ("to be set up again on", "next phone:"),
     "registered; in a re-pair: a reset is recorded", SOMEWHERE + CLEAR),
    (("old-phone", "new-phone"), "new-phone", ("A new key escrowed by", "Escrowed by"),
     "registered; in a re-pair: a reset is recorded, to be set up again on new-phone; a new key is not proven on the "
     "ring yet", "finish setting it up on new-phone (Ring tab)" + CLEAR),
    (("old-phone", "New.Phone"), "new-phone", None, "registered; in a re-pair: a reset is recorded; a new key escrowed "
     "by new-phone is not proven on the ring yet", "finish setting it up on new-phone (Ring tab)" + CLEAR),
], ids=["odd-repair-name", "reworded-start", "reworded-phone", "reworded-pending", "odd-repair-name-pending-parses"])
def test_a_re_pair_line_that_does_not_parse_is_still_a_re_pair(
        box, monkeypatch, reset, pending, edit, reason, next_step):
    """N2: only the line's label decides; a sentence that drifts, or a name outside [a-z0-9-], never fails open."""
    status = _ring_status(monkeypatch, reset=reset, pending=pending)
    if edit:
        assert edit[0] in status
        status = status.replace(*edit)
    rc, lines, output = box.run(status)
    assert lines[f"ring {SERIAL}"] == (False, reason, next_step.replace(
        "{repo}", shlex.quote(os.path.realpath(box.golden.tree)))), output
    assert rc == 1


LEFT_OVER = "; a left-over pending key{} stays until the next re-pair replaces it"
FP = " (fingerprint fedcba9876543210)"


@pytest.mark.parametrize("offline, edit, reason, next_step", [
    (True, None, "registered; key: 2 of 2 copies confirmed, proven on the ring" + LEFT_OVER.format(FP), ""),
    (False, None, "registered; the key's offline copy is not confirmed" + LEFT_OVER.format(FP),
     "(cd {repo} && backend/venv/bin/python -m backend.src.cli ring confirm-key " + SERIAL + ")"),
    (True, ("(fingerprint ", "(fp "), "registered; key: 2 of 2 copies confirmed, proven on the ring"
     + LEFT_OVER.format(""), ""),
    (True, ("A new key escrowed by New Phone", "Escrowed by someone"), "registered; key: 2 of 2 copies confirmed, "
     "proven on the ring" + LEFT_OVER.format(FP), ""),
], ids=["done-key", "offline-copy-not-confirmed", "reworded-fingerprint", "reworded-sentence"])
def test_a_pending_key_without_a_reset_record_is_a_note(box, monkeypatch, offline, edit, reason, next_step):
    """Audit 1 F3: no re-pair stands, so the key line decides as usual; the left-over pending key is only noted."""
    status = _ring_status(monkeypatch, pending="New Phone", offline=offline)
    if edit:
        assert edit[0] in status
        status = status.replace(*edit)
    rc, lines, output = box.run(status)
    assert lines[f"ring {SERIAL}"] == (next_step == "", reason, next_step.replace(
        "{repo}", shlex.quote(os.path.realpath(box.golden.tree)))), output


# Builds a real ring state in a box's data directory with the backend itself (audit 1 F3), for the real CLI.
RING_STATE = r"""
import json, sys, time
from pathlib import Path
from backend.src.ring import db, devices, keys, store
serial, state = sys.argv[1:3]
k0, k1 = bytes.fromhex("00112233445566778899aabbccddeeff"), bytes.fromhex("ffeeddccbbaa99887766554433221100")
phone, _ = devices.create_device("phone", cert_sha1="ab" * 20)
now = int(time.time() * 1000)


def tx(fn, *args):
    conn = db.connect()
    try:
        conn.execute("BEGIN IMMEDIATE")
        fn(conn, *args)
        conn.execute("COMMIT")
    finally:
        conn.close()


tx(store.authorise_ring, serial, now - 7_200_000)
tx(store.register_ring, serial, {}, "UTC", now - 3_600_000)
keys.escrow(serial, k0, phone)
keys.mark_verified(serial, keys.key_sha256(k0), state != "left_over_offline_unconfirmed")
tx(store.record_reset, serial, phone, phone, now)              # a reset reported, phone to set it up again
keys.escrow_pending(serial, k1, phone)                         # its re-pair escrowed k1
tx(store.clear_reset, serial)                                  # then `mark-reset --clear`: k1 is left over
if state.startswith("set_key") or state.startswith("pending_equals"):
    keys.replace(serial, k1)                                   # disaster-restore step 2 with k1, the newest key
if state == "pending_equals_current_file":                     # a file written before the fix
    path = Path(keys._path())
    data = json.loads(path.read_text())
    entry = data["rings"][serial]
    entry["pending"] = {"key_hex": k1.hex(), "set_at": entry["set_at"], "device_id": phone}
    path.write_text(json.dumps(data))
"""
K1_FP = "811407f10d6c0f49"


@pytest.mark.parametrize("state, reason, next_step", [
    ("pending_left_over", "registered; key: 2 of 2 copies confirmed, proven on the ring; a left-over pending key "
     f"(fingerprint {K1_FP}) stays until the next re-pair replaces it", ""),
    ("left_over_offline_unconfirmed", "registered; the key's offline copy is not confirmed; a left-over pending key "
     f"(fingerprint {K1_FP}) stays until the next re-pair replaces it",
     f"(cd {{repo}} && backend/venv/bin/python -m backend.src.cli ring confirm-key {SERIAL})"),
    ("set_key_same_as_pending", "registered; the key's offline copy is not confirmed",
     f"(cd {{repo}} && backend/venv/bin/python -m backend.src.cli ring confirm-key {SERIAL})"),
    ("pending_equals_current_file", "registered; the key's offline copy is not confirmed",
     f"(cd {{repo}} && backend/venv/bin/python -m backend.src.cli ring confirm-key {SERIAL})"),
])
def test_a_left_over_pending_key_with_the_real_cli(box, state, reason, next_step):
    """
    Audit 1 F3, with the real `cli ring status`: a pending key left over after `mark-reset --clear` is a note; set-key
    --replace with that key drops it, and a file that still has it as the current key shows no pending key at all.
    """
    env = dict(os.environ, HOME=str(box.home), CRACKED_OURA_DATA_DIR=str(box.data), PYTHONDONTWRITEBYTECODE="1")
    made = subprocess.run([sys.executable, "-c", RING_STATE, SERIAL, state], cwd=REPO, env=env, capture_output=True,
                          text=True, timeout=120)
    assert made.returncode == 0, made.stderr
    status = subprocess.run([sys.executable, "-m", "backend.src.cli", "ring", "status"], cwd=REPO, env=env,
                            check=True, capture_output=True, text=True, timeout=120).stdout
    left_over = state in ("pending_left_over", "left_over_offline_unconfirmed")
    assert ("  pending key " in status) == left_over, status
    if not left_over:
        assert f"  key             fingerprint {K1_FP};" in status, status
    rc, lines, output = box.run(None)
    assert lines[f"ring {SERIAL}"] == (next_step == "", reason, next_step.replace(
        "{repo}", shlex.quote(os.path.realpath(box.golden.tree)))), output


def test_a_reset_permission_alone_is_not_a_re_pair(box, monkeypatch):
    """The "reset allowed" line shares the "reset" prefix; a permission is not a reset, so the key stays done."""
    status = _ring_status(monkeypatch)
    permission = "  reset allowed   for old-phone until 2026-12-12 10:00 UTC, then set up again on new-phone"
    status = status.replace("\n\nDevice tokens:", f"\n{permission}\n\nDevice tokens:")
    assert "  reset allowed   for old-phone" in status
    rc, lines, output = box.run(status)
    assert lines[f"ring {SERIAL}"] == (True, "registered; key: 2 of 2 copies confirmed, proven on the ring", ""), output
    assert rc == 0, output


# A made-up public key: never a real one, and never to be printed.
FAKE_KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIWPOPSFAKEKEYNOTREAL0123456789abcdefghij wp-ops-test"
MAC_PULL = 'restrict,command="rrsync -ro ~/backups/cracked-oura" ' + FAKE_KEY


@pytest.mark.parametrize("keys_line, dest, found", [
    (MAC_PULL, None, True),
    ('command="/usr/bin/rrsync -ro ~/backups/cracked-oura/",restrict ' + FAKE_KEY, None, True),
    ('restrict,command="rrsync -ro {home}/b2" ' + FAKE_KEY, '"~/b2"', True),
    ('command="rrsync -ro ~/backups/cracked-oura" ' + FAKE_KEY, None, False),  # no restrict
    ('restrict,command="rrsync ~/backups/cracked-oura" ' + FAKE_KEY, None, False),  # not read-only
    ('restrict,command="rrsync -ro ~/elsewhere" ' + FAKE_KEY, None, False),  # another directory than DEST
    ("# " + MAC_PULL, None, False),
    (MAC_PULL, "~/b2", False),  # DEST moved, the line did not
], ids=["plan-line", "full-path-and-slash", "absolute-vs-tilde", "no-restrict", "not-read-only", "other-dir",
        "commented-out", "dest-moved"])
def test_same_disk_is_done_when_the_mac_pulls_the_archives(box, monkeypatch, keys_line, dest, found):
    box.backup_status(same_fs=True)
    ssh = box.home / ".ssh"
    ssh.mkdir(mode=0o700)
    (ssh / "authorized_keys").write_text("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOTHER other\n"
                                         + keys_line.format(home=box.home) + "\n")
    (ssh / "authorized_keys").chmod(0o600)
    if dest:
        with open(box.data / "backup.conf", "a") as conf:
            conf.write(f"DEST={dest}\n")
    rc, lines, output = box.run(_ring_status(monkeypatch))
    done, reason, next_step = lines["backup disk"]
    assert "AAAAC3" not in output and "WPOPSFAKEKEY" not in output
    if found:
        assert rc == 0 and done, output
        assert "found" in reason and "check its last run on the Mac" in reason
    else:
        assert rc == 1 and not done, output
        assert "not found" in reason
        # pull-backups.sh --install <server> [<backup dir on the server>]: the dir only when DEST is not its default
        assert ("pull-backups.sh --install <server> \\~/b2, then" if dest == "~/b2"
                else "pull-backups.sh --install <server>, then") in next_step, next_step


@pytest.mark.parametrize("ring, backup_age_h, item, done", [
    ({"upload_age_s": 35 * 3600}, 1, f"last upload {SERIAL}", True),
    ({"upload_age_s": 37 * 3600}, 1, f"last upload {SERIAL}", False),
    ({}, 47, "last backup", True),
    ({}, 49, "last backup", False),
    ({"state": "ended"}, 1, f"ring {SERIAL}", True),
], ids=["upload-35h", "upload-37h", "backup-47h", "backup-49h", "ring-ended"])
def test_thresholds_and_an_ended_ring(box, monkeypatch, ring, backup_age_h, item, done):
    box.backup_status(age_s=backup_age_h * 3600)
    rc, lines, output = box.run(_ring_status(monkeypatch, **ring))
    assert lines[item][0] is done, output
    assert rc == (0 if done else 1), output
    if ring.get("state") == "ended":
        assert f"last upload {SERIAL}" not in lines  # an ended ring takes no uploads


@pytest.mark.parametrize("marker", ["scratch\n", None], ids=["scratch", "unreadable"])
def test_a_role_marker_that_is_not_live_never_suggests_init_role(box, monkeypatch, marker):
    """With CRACKED_OURA_DATA_DIR unset (the data in HOME's default place) there is nothing to unset."""
    default = box.home / ".local" / "share" / "CrackedOura"
    default.parent.mkdir(parents=True)
    box.data.rename(default)
    box.data = default
    if marker is None:
        (default / "instance_role").chmod(0)
    else:
        (default / "instance_role").write_text(marker)
    rc, lines, output = box.run(_ring_status(monkeypatch), CRACKED_OURA_DATA_DIR=None)
    done, reason, next_step = lines["role"]
    assert rc == 1 and not done, output
    assert ("holds 'scratch'" if marker else "cannot be read") in reason
    assert next_step == "see docs/setup.md section 5.1; do not run init-role"
    assert "init-role live" not in output and "unset" not in output


@pytest.mark.parametrize("dest", ['"/srv/my backups"', "~/../elsewhere", "~"], ids=["space", "dot-dot", "tilde-alone"])
def test_a_dest_pull_backups_sh_would_refuse_gets_no_install_line(box, monkeypatch, dest):
    """pull-backups.sh takes only letters, digits, . _ / ~ -, no '..', and / or ~/ first for the backup dir."""
    box.backup_status(same_fs=True)
    with open(box.data / "backup.conf", "a") as conf:
        conf.write(f"DEST={dest}\n")
    rc, lines, output = box.run(_ring_status(monkeypatch))
    done, _, next_step = lines["backup disk"]
    assert rc == 1 and not done, output
    assert "plain path characters" in next_step and "--install" not in next_step, next_step


@pytest.mark.parametrize("kind", ["symlink", "fifo", "65-bytes", "nul"])
def test_a_role_marker_role_py_would_not_read_is_not_live(box, monkeypatch, kind):
    """
    As ring/role.py: a link to a file saying live, a FIFO (reading it would block: Box.run times out), 'live' and
    61 newlines (65 bytes), and 'live' with a NUL are not live.
    """
    marker = box.data / "instance_role"
    marker.unlink()
    if kind == "symlink":
        (box.data / "role-target").write_text("live\n")
        marker.symlink_to("role-target")
    elif kind == "fifo":
        os.mkfifo(marker, 0o600)
    else:
        marker.write_bytes(b"live" + (b"\n" * 61 if kind == "65-bytes" else b"\0"))
    rc, lines, output = box.run(_ring_status(monkeypatch))
    done, reason, _ = lines["role"]
    assert rc == 1 and not done, output
    assert ("cannot be read" if kind in ("symlink", "fifo") else "is malformed") in reason, reason
    read = subprocess.run([sys.executable, "-c", "from backend.src.ring.role import read_role; print(read_role())"],
                          cwd=REPO, env=dict(os.environ, CRACKED_OURA_DATA_DIR=str(box.data), HOME=str(box.home),
                                             PYTHONDONTWRITEBYTECODE="1"),
                          capture_output=True, text=True, timeout=60)
    assert read.stdout == "None\n", read.stdout + read.stderr


def test_a_data_directory_and_database_behind_links_are_judged_by_their_targets(box, monkeypatch):
    """A link's own mode is 0777; the directory and the database it points at are 0700 and 0600."""
    (box.data / "oura_database.db").rename(box.data / "store.db")
    (box.data / "oura_database.db").symlink_to("store.db")
    link = box.base / "data-link"
    link.symlink_to(box.data)
    rc, lines, output = box.run(_ring_status(monkeypatch), CRACKED_OURA_DATA_DIR=str(link))
    assert rc == 0 and set(lines) == DONE_LABELS, output


@pytest.mark.parametrize("config", ["missing", "partial-0644"])
def test_the_real_cli_changes_no_config_file(box, config):
    """
    `cli ring status` and `cli status` themselves, on a data directory whose oura_config.json is missing, or
    lacks a DEFAULT_CONFIG key with the file 0644 (ConfigManager would add the key and chmod it). The
    snapshot of Box.run compares content and mode.
    """
    if config == "missing":
        (box.data / "oura_config.json").unlink()
    else:
        from backend.src.config import DEFAULT_CONFIG

        saved = json.loads((box.data / "oura_config.json").read_text())
        dropped = next(key for key in DEFAULT_CONFIG if key in saved)
        del saved[dropped]
        (box.data / "oura_config.json").write_text(json.dumps(saved))
        (box.data / "oura_config.json").chmod(0o644)
    rc, lines, output = box.run(None)
    assert lines["password"][0], output
    assert lines["ring"][1] == "no ring is authorised", output
    assert "python PYTHONDONTWRITEBYTECODE=1 TZ=UTC -m backend.src.cli ring status" in box.log.read_text()


def test_the_cli_reads_kept_imports_without_loading_sync(tmp_path):
    """The CLI's fallback for a status without retryable_age_s reads the copies through import_retry, not sync."""
    code = ("import sys; from backend.src import cli; "
            "cli._retryable_age_s({'retryable_sha256': 'x', 'retryable_age_s': None}, 0); "
            "assert 'backend.src.sync' not in sys.modules, 'sync was loaded'")
    env = dict(os.environ, CRACKED_OURA_DATA_DIR=str(tmp_path), HOME=str(tmp_path), PYTHONDONTWRITEBYTECODE="1")
    subprocess.run([sys.executable, "-c", code], cwd=REPO, env=env, check=True, timeout=60)


def test_the_system_unit_is_checked_in_the_system_scope(box, monkeypatch):
    """Q5: with the system unit installed every service question goes to the system manager; all is done."""
    rc, lines, output = box.run(_ring_status(monkeypatch), FAKE_SYSTEM_LOAD="loaded")
    assert rc == 0, output
    assert lines["service"][:2] == (True, f"{UNIT} is active (sandboxed system unit)")
    calls = [c for c in box.log.read_text().splitlines() if c.startswith("systemctl ")]
    assert f"systemctl --system is-active --quiet {UNIT}" in calls
    assert not [c for c in calls if c.startswith("systemctl --user") and not c.endswith("-backup.timer")], calls
