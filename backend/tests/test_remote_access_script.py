"""
deploy/remote-access/oura-access.sh and its nginx template (WP2s, design B1 and B2).

Every run happens in a sandbox under the pytest temporary directory: HOME, TMPDIR, the PKI directory,
the data directory and the nginx directory all point into it, the certificates are throwaway ones made
here, and the script is a copy placed in a throwaway tree. Nothing here reads /etc, the real PKI
directory or the real data directory, and nothing reloads nginx.

Five groups:
- the commands that existed before `add-app`, run with the script as it was (taken from git) and as
  it is now, side by side, and compared;
- `add-app` and the new half of `revoke-device`, against the real `backend.src.cli ring ...` commands
  (WP2k) run on the sandbox data directory. The `backend/venv/bin/python` of the throwaway tree is a
  wrapper that records each call and hands it to the real CLI; only for failures the real CLI cannot
  be made to have on demand (a command that hangs, dies half-way, or fails) it plays the part itself;
- the template: the fingerprint header, and `nginx -t` on the rendered file when nginx is installed;
- what the script does when things go wrong around it: a full disk or a failing command while a state
  file is rewritten (a broken grep, cat, sync or flock on PATH, /dev/full), signals at each stage of
  add-app, a backend without the `ring` commands, and names and paths made of shell, sed, awk or
  regex syntax;
- the state files themselves: owner, group and mode kept by every rewrite (also under a fake root),
  and two commands at once.
"""
import base64
import fcntl
import hashlib
import json
import os
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import time
from pathlib import Path

import pytest

from conftest import without_git_history

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "deploy" / "remote-access" / "oura-access.sh"
TEMPLATE = REPO / "deploy" / "remote-access" / "nginx-site.conf.template"
# The last commit that changed the script or the template before add-app was added.
OLD_COMMIT = "2736ebcbeec1b4625a9af3e296942d2cfc6f58fd"
HEADER_LINE = "proxy_set_header X-Client-Fingerprint $ssl_client_fingerprint;"
HOST = "oura.example.test"
PORT = "47443"

BASH = shutil.which("bash")
GREP = shutil.which("grep")
CAT = shutil.which("cat")
SYNC = shutil.which("sync")
CHOWN = shutil.which("chown")
MKTEMP = shutil.which("mktemp")
OPENSSL = "/usr/bin/openssl" if os.access("/usr/bin/openssl", os.X_OK) else shutil.which("openssl")
NGINX = shutil.which("nginx") or ("/usr/sbin/nginx" if os.access("/usr/sbin/nginx", os.X_OK) else None)

pytestmark = pytest.mark.skipif(not BASH or not OPENSSL, reason="needs bash and openssl")

# What the throwaway tree has as `backend/venv/bin/python`. It refuses any data directory or HOME
# outside the sandbox, records how it was called, and then runs the REAL `backend.src.cli` of this
# repository on the sandbox data directory. The environment can ask it for a failure instead:
#   FAKE_CLI_MODE    fail | no-ring                 every command fails that way
#   FAKE_CLI_ADD     how `ring add-device` goes wrong (see below)
#   FAKE_CLI_LIST    fail | fail-later | garbage | twice    how `ring list-devices` goes wrong
#   FAKE_CLI_REVOKE_RC, _SAYS, _MARK, FAKE_CLI_STDERR      how `ring revoke-device` goes wrong
FAKE_CLI = r'''
import json, os, subprocess, sys, time

SANDBOX = os.path.realpath(os.environ["FAKE_CLI_SANDBOX"]) + os.sep
for inside in (os.environ.get("CRACKED_OURA_DATA_DIR", ""), os.environ.get("HOME", "")):
    if not os.path.realpath(inside).startswith(SANDBOX):
        sys.exit(97)
argv = sys.argv[1:]
with open(os.environ["FAKE_CLI_LOG"], "a") as log:
    log.write(json.dumps({"argv": argv, "cwd": os.getcwd(), "euid": os.geteuid(), "pid": os.getpid()}) + "\n")
REPO = os.environ["FAKE_CLI_REPO"]
REAL_ENV = dict(os.environ, PYTHONPATH=REPO, PYTHONDONTWRITEBYTECODE="1")


def real() -> int:
    return subprocess.call([sys.executable] + argv, env=REAL_ENV)


def real_and_done():
    os.execve(sys.executable, [sys.executable] + argv, REAL_ENV)


def devices():
    sys.path.insert(0, REPO)
    from backend.src.ring import devices
    return devices


def mark(variable):
    open(os.environ[variable], "w").close()


if argv[:3] != ["-m", "backend.src.cli", "ring"] or len(argv) < 4:
    print("wrapper: unexpected command line", file=sys.stderr)
    sys.exit(98)
mode = os.environ.get("FAKE_CLI_MODE", "")
if mode == "fail":
    print("stand-in: deliberate failure", file=sys.stderr)
    sys.exit(1)
if mode == "no-ring":
    # What the backend CLI said while it had no `ring` group (argparse, exit code 2).
    print("usage: python -m backend.src.cli [-h] command ...", file=sys.stderr)
    print("python -m backend.src.cli: error: argument command: invalid choice: 'ring'", file=sys.stderr)
    sys.exit(2)
command = argv[3]

if command == "list-devices":
    how = os.environ.get("FAKE_CLI_LIST", "")
    with open(os.environ["FAKE_CLI_LOG"]) as log:
        earlier = sum(1 for line in log if json.loads(line)["argv"][3:4] == ["list-devices"]) - 1
    if how == "fail" or (how == "fail-later" and earlier):
        print("Error: stand-in: the list cannot be read", file=sys.stderr)
        sys.exit(1)
    if how == "garbage":
        print("something this script has never seen")
        sys.exit(0)
    if how == "twice":
        # Two rows with one name: the real file cannot hold that, and the script must not guess.
        out = subprocess.run([sys.executable] + argv, env=REAL_ENV, capture_output=True, text=True).stdout
        lines = out.splitlines()
        print("\n".join(lines + lines[1:]))
        sys.exit(0)
    real_and_done()

if command == "revoke-device":
    if os.environ.get("FAKE_CLI_REVOKE_MARK"):
        # A revocation that takes a while, so a signal can arrive while it runs.
        mark("FAKE_CLI_REVOKE_MARK")
        time.sleep(1.0)
    if os.environ.get("FAKE_CLI_STDERR"):
        print(os.environ["FAKE_CLI_STDERR"], file=sys.stderr)
    if os.environ.get("FAKE_CLI_REVOKE_RC"):
        if os.environ.get("FAKE_CLI_REVOKE_SAYS", "x"):
            print(os.environ.get("FAKE_CLI_REVOKE_SAYS", "Error: stand-in: revoke refused"), file=sys.stderr)
        sys.exit(int(os.environ["FAKE_CLI_REVOKE_RC"]))
    real_and_done()

how = os.environ.get("FAKE_CLI_ADD", "")
if command != "add-device" or not how:
    real_and_done()
name = argv[4]
cert_sha1 = argv[argv.index("--cert-sha1") + 1]
if how == "fail":
    # Fails before it made anything.
    print("Error: stand-in: deliberate failure. No device was added.", file=sys.stderr)
    sys.exit(1)
if how == "hang":
    # Never gets as far as making the token.
    mark("FAKE_CLI_MARK")
    time.sleep(60)
    sys.exit(1)
if how == "slow":
    # The real command, to its end; then it takes a while to return.
    rc = real()
    mark("FAKE_CLI_MARK")
    time.sleep(1.0)
    sys.exit(rc)
if how == "bundle-then-fail":
    real()
    print("stand-in: failed after the bundle", file=sys.stderr)
    sys.exit(1)
if how in ("foreign-token", "foreign-revoked-token"):
    # Somebody else made a token of this name (for another certificate) since the script looked,
    # and with "foreign-revoked-token" also revoked it again.
    devices().create_device(name, "ab" * 20)
    if how == "foreign-revoked-token":
        devices().revoke_device(name)
    print(f"Error: A device named {name!r} already exists. No device was added.", file=sys.stderr)
    sys.exit(1)
# The rest makes the token of this run, as the real command does, and then goes wrong.
_, token = devices().create_device(name, cert_sha1)
if how == "no-bundle":
    # The worst case for the script: success, no bundle, and the token on standard output.
    print(f"Token: {token}")
    sys.exit(0)
if how == "create-then-hang":
    mark("FAKE_CLI_MARK")
    time.sleep(60)
    sys.exit(1)
if how == "revoked-itself":
    # What the real command does when it cannot write the bundle: it revokes its own token.
    devices().revoke_device(name)
    print(f"Error: The bundle could not be written. The new device {name} was revoked.", file=sys.stderr)
    sys.exit(1)
print("wrapper: unknown FAKE_CLI_ADD", file=sys.stderr)
sys.exit(99)
'''


def _git_show(path: str, commit: str = OLD_COMMIT) -> bytes:
    try:
        return subprocess.run(
            ["git", "-C", str(REPO), "show", f"{commit}:{path}"], check=True, capture_output=True
        ).stdout
    except (OSError, subprocess.CalledProcessError):
        without_git_history(f"{path} at commit {commit[:7]} is not available from git")


def _mode(path: Path) -> int:
    return stat.S_IMODE(path.lstat().st_mode)


def _owner_mode(path: Path) -> tuple:
    st = path.lstat()
    return st.st_uid, st.st_gid, oct(stat.S_IMODE(st.st_mode))


class Sandbox:
    """One throwaway machine: two script trees (old, new), each with its own PKI directory."""

    def __init__(self, root: Path):
        self.root = root
        self.home = root / "home"
        self.tmp = root / "tmp"
        self.data = root / "data"
        self.nginx_dir = root / "nginx-conf"
        self.nginx_etc = root / "nginx-etc"         # sites-available/ and sites-enabled/: never /etc/nginx
        self.stubbin = root / "stubbin"
        self.cli_log = root / "cli.log"
        for d in (self.home, self.tmp, self.data, self.stubbin, self.nginx_etc / "sites-available",
                  self.nginx_etc / "sites-enabled"):
            d.mkdir(parents=True)
        self.data.chmod(0o700)
        (root / "fake_cli.py").write_text(FAKE_CLI)

    def tree(self, which: str) -> Path:
        return self.root / which

    def pki(self, which: str) -> Path:
        return self.root / f"pki-{which}"

    def script(self, which: str) -> Path:
        return self.tree(which) / "deploy" / "remote-access" / "oura-access.sh"

    def add_tree(self, which: str, script: bytes, template: bytes, python_stub: bool = True) -> None:
        deploy = self.tree(which) / "deploy" / "remote-access"
        deploy.mkdir(parents=True)
        (deploy / "oura-access.sh").write_bytes(script)
        (deploy / "oura-access.sh").chmod(0o755)
        (deploy / "nginx-site.conf.template").write_bytes(template)
        if python_stub:
            venv_bin = self.tree(which) / "backend" / "venv" / "bin"
            venv_bin.mkdir(parents=True)
            stub = venv_bin / "python"
            stub.write_text(f'#!/bin/sh\nexec "{sys.executable}" "{self.root / "fake_cli.py"}" "$@"\n')
            stub.chmod(0o755)

    def env(self, which: str, **extra: str) -> dict:
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(self.home),
            "TMPDIR": str(self.tmp),
            "LC_ALL": "C",
            "CRACKED_OURA_PKI_DIR": str(self.pki(which)),
            "CRACKED_OURA_DATA_DIR": str(self.data),
            "CRACKED_OURA_NGINX_DIR": str(self.nginx_dir),
            "CRACKED_OURA_NGINX_ETC": str(self.nginx_etc),
            "FAKE_CLI_SANDBOX": str(self.root),
            "FAKE_CLI_LOG": str(self.cli_log),
            "FAKE_CLI_REPO": str(REPO),
        }
        env.update(extra)
        return env

    def run(self, which: str, *args: str, **extra: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [BASH, str(self.script(which)), *args], env=self.env(which, **extra),
            capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=120, cwd=str(self.root),
        )

    def normalised(self, which: str, text: str) -> str:
        """Output with everything that legitimately differs between two runs replaced."""
        text = text.replace(str(self.pki(which)), "<PKI>").replace(str(self.tree(which)), "<TREE>")
        text = re.sub(r"[A-Z][a-z]{2} [ \d]\d \d\d:\d\d:\d\d \d{4} GMT", "<DATE>", text)
        return text

    def result(self, which: str, *args: str, **extra: str) -> tuple:
        done = self.run(which, *args, **extra)
        return done.returncode, self.normalised(which, done.stdout), self.normalised(which, done.stderr)

    def cli_calls(self) -> list:
        if not self.cli_log.exists():
            return []
        return [json.loads(line) for line in self.cli_log.read_text().splitlines()]

    def pki_listing(self, which: str) -> dict:
        """Relative path -> mode for everything in the PKI directory; revocation stamps replaced."""
        out = {}
        base = self.pki(which)
        for path in sorted(base.rglob("*")):
            if path == base / "state.lock":
                # Only the new script has it; test_the_lock_file_* look at it.
                continue
            rel = re.sub(r"\.\d{14}$", ".<STAMP>", str(path.relative_to(base)))
            out[rel] = oct(_mode(path))
        return out

    def map_lines(self, which: str) -> list:
        return (self.pki(which) / "devices.map").read_text().splitlines()

    def tmp_entries(self) -> list:
        return sorted(p.name for p in self.tmp.iterdir())

    def devices_json(self) -> dict:
        return json.loads((self.data / "ring_devices.json").read_text())["devices"]

    def cli(self, which: str, *args: str, **extra: str) -> subprocess.CompletedProcess:
        """`backend/venv/bin/python -m backend.src.cli ring ...` as the owner would type it in that tree."""
        return subprocess.run(
            [str(self.tree(which) / "backend" / "venv" / "bin" / "python"), "-m", "backend.src.cli", "ring", *args],
            env=self.env(which, **extra), capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=120,
            cwd=str(self.tree(which)),
        )

    def set_role(self, role: str = "live", which: str = "new") -> None:
        done = self.cli(which, "init-role", role)
        assert done.returncode == 0, done.stderr
        assert (self.data / "instance_role").read_text().strip() == role
        self.cli_log.unlink()

    def ring_calls(self) -> list:
        """The ring commands the script ran, in order: ["list-devices"], ["add-device", "<name>"], ..."""
        return [c["argv"][3:5] for c in self.cli_calls()]

    def fake_root(self, copying: bool = False) -> str:
        """
        A PATH on which `id -u` says 0 and the commands `install` uses record their call, and the call that makes
        the log STUB_FAIL_ON lines long fails. With `copying`, install and ln then do their work, in the sandbox
        (install without -o and -g, which only root may give); otherwise they only record.
        """
        log = self.root / "root-commands.log"
        (self.stubbin / "id").write_text(
            '#!/bin/sh\nif [ "$1" = "-u" ]; then echo 0; else exec /usr/bin/id "$@"; fi\n'
        )
        work = {
            "install": ('for a; do shift; if [ -n "$skip" ]; then skip=; elif [ "$a" = -o ] || [ "$a" = -g ]; then '
                        f'skip=1; else set -- "$@" "$a"; fi; done\nexec "{shutil.which("install")}" "$@"\n'),
            "ln": f'exec "{shutil.which("ln")}" "$@"\n',
        }
        for name in ("install", "ln", "nginx", "systemctl", "ufw"):
            (self.stubbin / name).write_text(
                f'#!/bin/sh\necho "{name} $*" >> "{log}"\n'
                'if [ -n "$STUB_FAIL_ON" ] && [ "$(wc -l < "' + str(log) + '")" -ge "$STUB_FAIL_ON" ]; then\n'
                '    exit 1\nfi\n'
                + (work[name] if copying and name in work else 'exit 0\n')
            )
        for stub in self.stubbin.iterdir():
            stub.chmod(0o755)
        path = f"{self.stubbin}:{os.environ.get('PATH', '/usr/bin:/bin')}"
        for name in ("id", "install", "ln", "nginx", "systemctl", "ufw"):
            assert shutil.which(name, path=path) == str(self.stubbin / name)
        return path

    def stub_path(self, name: str, body: str) -> str:
        """A PATH on which `name` is the given /bin/sh script."""
        stub = self.stubbin / name
        stub.write_text("#!/bin/sh\n" + body)
        stub.chmod(0o755)
        path = f"{self.stubbin}:{os.environ.get('PATH', '/usr/bin:/bin')}"
        assert shutil.which(name, path=path) == str(stub)
        return path

    def broken_grep(self) -> str:
        """
        A PATH whose grep misbehaves, as GREP_STUB_MODE says, in the one call that writes the new
        devices.map (the only one with -vxF) and is the real grep everywhere else.
        """
        return self.stub_path("grep", (
            'case " $* " in *" -vxF "*) ;; *) exec "%(grep)s" "$@" ;; esac\n'
            'case "$GREP_STUB_MODE" in\n'
            '    devfull) exec "%(grep)s" "$@" > /dev/full ;;\n'       # the disk is full
            '    error) "%(grep)s" "$@" | head -n 1; exit 2 ;;\n'      # half the output, then an error
            '    lying) "%(grep)s" "$@" | head -n 1; exit 0 ;;\n'      # half the output, "success"
            '    late-error) "%(grep)s" "$@"; exit 2 ;;\n'             # all the output, then an error
            '    empty) exit 1 ;;\n'                                   # nothing, "no lines selected"
            '    *) echo "unknown GREP_STUB_MODE" >&2; exit 99 ;;\n'
            'esac\n'
        ) % {"grep": GREP})

    def token(self, name: str) -> dict:
        entries = [e for e in self.devices_json().values() if e["name"] == name]
        assert len(entries) == 1
        return entries[0]

    def has_tokens(self) -> bool:
        return (self.data / "ring_devices.json").exists() and bool(self.devices_json())


@pytest.fixture(scope="module")
def old_files() -> tuple:
    script = _git_show("deploy/remote-access/oura-access.sh")
    template = _git_show("deploy/remote-access/nginx-site.conf.template")
    # The comparison means something only while the two scripts differ.
    assert script != SCRIPT.read_bytes()
    assert b"add-app" not in script
    return script, template


@pytest.fixture(scope="module")
def initialised(tmp_path_factory) -> Path:
    """A PKI directory after `init`, made once with the new script and copied for each test."""
    box = Sandbox(tmp_path_factory.mktemp("ra-init"))
    box.add_tree("new", SCRIPT.read_bytes(), TEMPLATE.read_bytes())
    done = box.run("new", "init", HOST, PORT)
    assert done.returncode == 0, done.stderr
    return box.pki("new")


@pytest.fixture
def box(tmp_path, initialised) -> Sandbox:
    """A sandbox whose `new` tree is the script under test, already initialised."""
    sandbox = Sandbox(tmp_path)
    sandbox.add_tree("new", SCRIPT.read_bytes(), TEMPLATE.read_bytes())
    shutil.copytree(initialised, sandbox.pki("new"), symlinks=True)
    return sandbox


@pytest.fixture
def both(box, old_files, initialised) -> Sandbox:
    """The same, plus an `old` tree with the script as it was, on its own copy of the same PKI."""
    box.add_tree("old", *old_files)
    shutil.copytree(initialised, box.pki("old"), symlinks=True)
    return box


def _same(both: Sandbox, *args: str, **extra: str) -> tuple:
    """Runs one command with both scripts and requires the same exit code, stdout and stderr."""
    old = both.result("old", *args, **extra)
    new = both.result("new", *args, **extra)
    assert new == old, f"{args}: new {new!r} differs from old {old!r}"
    return new


def _cert_sha1(crt: Path) -> str:
    der = subprocess.run([OPENSSL, "x509", "-in", str(crt), "-outform", "DER"], check=True, capture_output=True).stdout
    return hashlib.sha1(der).hexdigest()


def _cert_text(crt: Path) -> str:
    return subprocess.run(
        [OPENSSL, "x509", "-in", str(crt), "-noout", "-text"], check=True, capture_output=True, text=True
    ).stdout


# --- The commands that existed before add-app: old and new side by side ---------------------------

def test_usage_gains_only_the_add_app_line_and_three_paragraphs(both):
    for args in ((), ("no-such-command",)):
        old = both.result("old", *args)
        new = both.result("new", *args)
        assert old[0] == new[0] == 1 and old[2] == new[2] == ""
        new_lines, old_lines = new[1].splitlines(), old[1].splitlines()
        added = [line for line in new_lines if line.startswith("  oura-access.sh add-app <name>")]
        assert len(added) == 1 and "new name each time" in added[0]
        # The other additions: one paragraph on add-app names, one on the warning lines of revoke-device and
        # one on root.
        start = new_lines.index(
            "add-app: the name also becomes the name of the app's ring token, and a token name can be used"
        )
        end = new_lines.index("Files live in ~/.local/share/CrackedOura/pki (override with CRACKED_OURA_PKI_DIR).")
        text = " ".join(new_lines[start:end])
        assert new_lines[end - 1] == "" and "After revoke-device the name cannot be given to an app again" in text
        assert "Only install runs with sudo: every command that writes in the PKI directory refuses" in text
        rest = new_lines[:start] + new_lines[end:]
        # The old script also showed its first two lines of code and a blank line (heavy audit ops-2); now the
        # usage ends with the comment.
        assert old_lines[-3:] == ["set -euo pipefail", "umask 077", ""]
        # icon-profile is gone: it put the removed web UI on a home screen.
        assert [line for line in rest if line not in added] == [
            line for line in old_lines[:-3] if not line.startswith("  oura-access.sh icon-profile ")]
        assert new_lines[-1] == new_lines[end]


def test_the_help_text_says_when_revoke_device_warns(box):
    """Each sentence of the help paragraph on revoke-device, held against what the script does."""
    usage = box.run("new").stdout
    paragraph = " ".join(usage[usage.index("revoke-device <name> takes"):usage.index("Files live in")].split())
    for sentence in (
        "It ends in one of these ways:",
        "- a name on the device list: \"Device '<name>' revoked. ...\" and exit code 0;",
        "- a name not on the list whose ring token `ring list-devices` shows as active: this run revokes it, "
        "\"... this run revoked its ring token.\" and 0;",
        "- a name not on the list whose ring token is shown as revoked: nothing is changed, \"... its ring token "
        "was revoked already, so nothing was changed.\" and 0;",
        "- any other name: \"error: no device named '<name>'\" and exit code 1;",
        "- when devices.map cannot be rewritten or locked: an error saying so, exit code 1, nothing revoked.",
        'Exactly two lines starting with "warning:" come first on standard error, saying that a ring token was '
        "not revoked (or could not be looked up) and which command revokes it, when a ring command fails or "
        "cannot be started (no backend interpreter, a backend without the `ring` commands), for a name on the "
        "device list or not.",
        "In every other case there is no warning line: for a name that cannot be a device name (lowercase "
        "letters, digits, '-'; nothing is looked up), and when the ring commands revoke the token, find it "
        "revoked already or find none of that name.",
    ):
        assert sentence in paragraph, sentence

    def outcome(name: str, **extra: str) -> tuple:
        """(exit code, kind of ending, number of warning lines); warnings come first on stderr."""
        done = box.run("new", "revoke-device", name, **extra)
        lines = done.stderr.splitlines()
        warnings = [line for line in lines if line.startswith("warning: ")]
        assert lines[:len(warnings)] == warnings
        rest = lines[len(warnings):]
        if done.returncode == 0:
            assert rest == [] and done.stdout.count("\n") == 1
            kind = {
                f"Device '{name}' had no certificate on the list; this run revoked its ring token.\n": "token now",
                f"Device '{name}' had no certificate on the list; its ring token was revoked already, so nothing "
                "was changed.\n": "token before",
            }.get(done.stdout, "revoked")
            assert kind != "revoked" or done.stdout.startswith(f"Device '{name}' revoked. ")
        else:
            assert done.stdout == "" and rest and all(line.startswith("error: ") for line in rest)
            kind = "no device" if rest == [f"error: no device named '{name}'"] else rest[-1]
        return done.returncode, kind, len(warnings)

    box.set_role("live")
    for name in ("mac", "iphone", "ipad", "watch", "tv"):
        assert box.run("new", "add-device", name).returncode == 0
    assert box.run("new", "add-app", "app1").returncode == 0
    for orphan in ("orphan", "orphan2"):   # a token, no certificate
        assert box.cli("new", "add-device", orphan, "--cert-sha1", "ab" * 20).returncode == 0
    failing = {"FAKE_CLI_MODE": "fail"}
    # The endings without a warning: no token, a token revoked, only a token revoked by this run or
    # before it.
    assert outcome("mac") == (0, "revoked", 0)
    assert outcome("app1") == (0, "revoked", 0) and box.token("app1")["revoked_at"] is not None
    assert outcome("orphan") == (0, "token now", 0) and box.token("orphan")["revoked_at"] is not None
    revoked_at = box.token("orphan")["revoked_at"]
    assert outcome("orphan") == (0, "token before", 0) and box.token("orphan")["revoked_at"] == revoked_at
    assert outcome("nobody") == (1, "no device", 0)
    # A token the list shows as active that cannot be revoked: the error, after two warnings.
    assert outcome("orphan2", FAKE_CLI_REVOKE_RC="1") == (1, "no device", 2)
    assert box.token("orphan2")["revoked_at"] is None
    # devices.map that cannot be locked: an error, nothing revoked, no warning.
    assert outcome("watch", PATH=box.stub_path("flock", "exit 1\n")) == (
        1, "error: nothing was changed and 'watch' is NOT revoked", 0
    )
    (box.stubbin / "flock").unlink()
    # As root: refused before anything is looked at, on the list or not.
    refused = (f"error: revoke-device must not run as root (its files in {box.pki('new')} must stay yours); "
               "run it without sudo")
    for name in ("iphone", "nobody"):
        assert outcome(name, PATH=box.fake_root()) == (1, refused, 0)
    # A ring command that fails or cannot be started: two warnings, on the list or not.
    assert outcome("ipad", **failing) == (0, "revoked", 2)
    assert outcome("nobody", **failing) == (1, "no device", 2)
    assert outcome("nobody", FAKE_CLI_MODE="no-ring") == (1, "no device", 2)
    # A name that cannot be a device name: nothing is looked up, so no warning even then.
    for name in ("Mac", "-x", "a" * 33):
        assert outcome(name, **failing) == (1, "no device", 0)
    (box.tree("new") / "backend" / "venv" / "bin" / "python").unlink()
    assert outcome("watch") == (0, "revoked", 2)
    assert outcome("nobody") == (1, "no device", 2)
    assert [line.split("# ")[1] for line in box.map_lines("new")] == ["iphone", "tv"]


def test_init_is_unchanged(tmp_path, old_files):
    fresh = Sandbox(tmp_path)
    fresh.add_tree("new", SCRIPT.read_bytes(), TEMPLATE.read_bytes())
    fresh.add_tree("old", *old_files)
    for args in (("list",), ("add-device", "mac"), ("revoke-device", "mac"), ("render", "1", "/x")):
        rc, _, err = _same(fresh, *args)
        assert rc == 1 and "run 'oura-access.sh init <hostname>' first" in err
    assert _same(fresh, "init")[0] == 1
    assert _same(fresh, "init", "bad_host!")[0] == 1
    assert _same(fresh, "init", HOST, "70000")[0] == 1
    rc, out, _ = _same(fresh, "init", "Oura.Example.TEST", PORT)
    assert rc == 0 and "Creating the private CA (limited to oura.example.test)" in out
    assert fresh.pki_listing("new") == fresh.pki_listing("old")
    assert (fresh.pki("new") / "access.env").read_text() == (fresh.pki("old") / "access.env").read_text()
    for name in ("access.env", "devices.map"):
        assert _owner_mode(fresh.pki("new") / name) == _owner_mode(fresh.pki("old") / name)
        assert _owner_mode(fresh.pki("new") / name) == (os.geteuid(), os.getegid(), "0o600")
    # Renewal keeps the CA and the port; another hostname is refused.
    rc, out, _ = _same(fresh, "init", HOST)
    assert rc == 0 and "Creating the private CA" not in out
    assert _same(fresh, "init", "other.example.test")[0] == 1
    assert _same(fresh, "list")[0] == 0
    assert fresh.cli_calls() == []


def test_add_device_and_list_are_unchanged(both):
    assert _same(both, "list")[1].endswith("Devices:\n  (none)\n")
    assert _same(both, "add-device")[0] == 1
    assert _same(both, "add-device", "Bad_Name")[0] == 1
    rc, out, err = _same(both, "add-device", "mac")
    assert rc == 0 and err == "" and "<PKI>/devices/mac.mobileconfig" in out
    assert _same(both, "add-device", "iphone")[0] == 0
    rc, _, err = _same(both, "add-device", "mac")
    assert rc == 1 and "already exists" in err
    rc, out, _ = _same(both, "list")
    assert rc == 0 and "  mac (expires <DATE>)" in out and "  iphone (expires <DATE>)" in out
    rc, _, err = _same(both, "install")
    assert rc == 1 and "run with sudo" in err

    assert both.pki_listing("new") == both.pki_listing("old")
    assert both.pki_listing("new")["devices/mac.mobileconfig"] == "0o600"
    for which in ("old", "new"):
        lines = both.map_lines(which)
        assert [re.sub(r"^[0-9a-f]{40}", "<FP>", line) for line in lines] == ["<FP> 1; # mac", "<FP> 1; # iphone"]
        assert lines[0].split()[0] == _cert_sha1(both.pki(which) / "devices" / "mac.crt")

    def profile(which: str, name: str) -> str:
        text = (both.pki(which) / name).read_text()
        text = re.sub(r"[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}", "<UUID>", text)
        return re.sub(r"<data>.*?</data>", "<data/>", text, flags=re.S)

    assert profile("new", "devices/mac.mobileconfig") == profile("old", "devices/mac.mobileconfig")
    assert "<UUID>" in profile("new", "devices/mac.mobileconfig")
    # add-device never calls the ring commands.
    assert both.cli_calls() == []


def test_revoke_device_without_ring_token_is_unchanged(both):
    assert _same(both, "revoke-device")[0] == 1
    assert _same(both, "add-device", "mac")[0] == 0
    assert _same(both, "add-device", "iphone")[0] == 0
    rc, _, err = _same(both, "revoke-device", "nobody")
    assert rc == 1 and err == "error: no device named 'nobody'\n"
    rc, out, err = _same(both, "revoke-device", "mac")
    assert rc == 0 and err == ""
    assert out == "Device 'mac' revoked. Apply it with: sudo <TREE>/deploy/remote-access/oura-access.sh install\n"
    assert both.pki_listing("new") == both.pki_listing("old")
    assert "devices/revoked/mac.crt.<STAMP>" in both.pki_listing("new")
    for which in ("old", "new"):
        assert [line.split("# ")[1] for line in both.map_lines(which)] == ["iphone"]
    assert _same(both, "list")[0] == 0
    # A name can be issued again after its revocation, as before.
    assert _same(both, "add-device", "mac")[0] == 0
    # Only the new script asked the ring CLI (the real one), once per name: the list for the name
    # without a certificate (no token has it), revoke-device for the other (exit code 3, no token).
    assert [c["argv"] for c in both.cli_calls()] == [
        ["-m", "backend.src.cli", "ring", "list-devices"],
        ["-m", "backend.src.cli", "ring", "revoke-device", "mac"],
    ]


def test_render_fills_in_the_template_as_the_old_script_did(both):
    # The template changed (the fingerprint header, PKG-10's closed connections: pinned by
    # test_render_is_byte_for_byte_the_pinned_site); the old script renders the new one the same way.
    old_template = both.tree("old") / "deploy" / "remote-access" / "nginx-site.conf.template"
    old_template.write_bytes(TEMPLATE.read_bytes())
    old = both.result("old", "render", "127.0.0.1:47931", "/tmp/conf")
    new = both.result("new", "render", "127.0.0.1:47931", "/tmp/conf")
    assert old[0] == new[0] == 0 and old[2] == new[2] == "" and HEADER_LINE in new[1]
    assert new == old
    # Without arguments bash itself reports the script line, which moved; nothing else differs.
    old, new = both.result("old", "render"), both.result("new", "render")
    assert old[0] == new[0] == 1 and old[1] == new[1] == ""
    assert re.sub(r"line \d+", "line N", new[2]) == re.sub(r"line \d+", "line N", old[2])


# sha256 of `render 127.0.0.1:27419 /etc/nginx/cracked-oura` for HOST: the site the owner installs from this tree.
# Before PKG-10 it was the render of 588b552; PKG-10 closes the connection for every answer nginx itself would
# have made to a client without a certificate (test_remote_access_nginx_live.py), so the owner re-installs once.
RENDERED_SHA256 = "e8a6749c16cafcb1fa698d25041a5fee0ed54ea57db57b697d9ddcf1d12fe681"


def test_render_is_byte_for_byte_the_pinned_site(box):
    """
    doctor.sh compares the installed nginx site byte for byte with `render`, and render copies the template's
    comments too. So any change to the rendered text, a comment included, sends the owner to a sudo install:
    a change to it must be meant, and then this pin moves with a note to re-install.
    """
    done = box.run("new", "render", "127.0.0.1:27419", "/etc/nginx/cracked-oura")
    assert done.returncode == 0 and done.stderr == "" and HEADER_LINE in done.stdout
    assert hashlib.sha256(done.stdout.encode()).hexdigest() == RENDERED_SHA256


def test_render_takes_its_arguments_as_text(both):
    # Characters that mean something to sed arrive in the file as themselves.
    odd_dir = "/tmp/a|b&c\\d"
    done = both.run("new", "render", "127.0.0.1:47931", odd_dir)
    assert done.returncode == 0 and done.stderr == ""
    plain = both.run("new", "render", "127.0.0.1:47931", "/tmp/PLAIN")
    assert done.stdout == plain.stdout.replace("/tmp/PLAIN", odd_dir) and odd_dir in done.stdout
    # A line break would end the sed command and run the rest as sed commands, `e` (run a shell
    # command) among them. The old script did run it.
    hostile = "/x|\ne touch PWNED\n#"
    done = both.run("new", "render", "127.0.0.1:47931", hostile)
    assert done.returncode == 1 and done.stdout == ""
    assert done.stderr == "error: a line break cannot be part of the site configuration\n"
    assert not (both.root / "PWNED").exists()
    both.run("old", "render", "127.0.0.1:47931", hostile)
    assert (both.root / "PWNED").exists()


# --- The template ---------------------------------------------------------------------------------

def test_template_sets_the_fingerprint_header_in_the_proxied_location():
    text = TEMPLATE.read_text()
    assert text.count(HEADER_LINE) == 1
    location = text[text.index("location / {"):]
    assert HEADER_LINE in location and location.index("proxy_pass") < location.index(HEADER_LINE)
    # The allowlist and the header use the same nginx variable, so they see the same value.
    assert "map $ssl_client_fingerprint $cracked_oura_device_ok" in text


@pytest.mark.skipif(not NGINX, reason="nginx is not installed")
def test_nginx_accepts_the_rendered_template(box):
    assert box.run("new", "add-device", "mac").returncode == 0
    conf_dir = box.root / "ngx" / "cracked-oura"
    conf_dir.mkdir(parents=True)
    for name in ("ca.crt", "server.crt", "server.key", "devices.map"):
        shutil.copy(box.pki("new") / name, conf_dir / name)
    prefix = box.root / "ngx"
    rendered = box.run("new", "render", "127.0.0.1:47931", str(conf_dir))
    assert rendered.returncode == 0 and HEADER_LINE in rendered.stdout
    (prefix / "site.conf").write_text(rendered.stdout)
    temp_paths = "".join(
        f"    {kind}_temp_path {prefix}/tmp-{kind};\n" for kind in ("client_body", "proxy", "fastcgi", "uwsgi", "scgi")
    )
    (prefix / "nginx.conf").write_text(
        f"pid {prefix}/nginx.pid;\nerror_log {prefix}/error.log;\nevents {{}}\n"
        f"http {{\n    access_log off;\n{temp_paths}    include {prefix}/site.conf;\n}}\n"
    )
    assert str(prefix).startswith("/tmp/"), "nginx -t runs only with a throwaway prefix under /tmp"
    done = subprocess.run(
        [NGINX, "-t", "-p", str(prefix), "-c", str(prefix / "nginx.conf"), "-e", str(prefix / "error.log")],
        capture_output=True, text=True, timeout=60, env={"PATH": "/usr/bin:/bin", "HOME": str(box.home)},
    )
    assert done.returncode == 0, done.stderr
    assert "test is successful" in done.stderr


# --- add-app --------------------------------------------------------------------------------------

def _state(box: Sandbox) -> tuple:
    return box.pki_listing("new"), box.map_lines("new"), box.tmp_entries()


def test_add_app_writes_certificate_token_and_bundle(box):
    box.set_role("live")
    assert box.run("new", "add-device", "mac").returncode == 0
    done = box.run("new", "add-app", "test1")
    assert done.returncode == 0, done.stderr
    devices = box.pki("new") / "devices"

    # The certificate files of add-device, without a configuration profile.
    for ext in ("key", "crt", "p12", "password"):
        assert _mode(devices / f"test1.{ext}") == 0o600
    assert not (devices / "test1.mobileconfig").exists()
    assert not (devices / "test1.csr").exists() and not (devices / "test1.ext").exists()
    text = _cert_text(devices / "test1.crt")
    assert "Subject: CN = device-test1" in text and "Public-Key: (2048 bit)" in text
    assert "TLS Web Client Authentication" in text and "CA:FALSE" in text
    days = subprocess.run(
        [OPENSSL, "x509", "-in", str(devices / "test1.crt"), "-noout", "-checkend", str(729 * 86400)],
        capture_output=True,
    )
    assert days.returncode == 0
    too_long = subprocess.run(
        [OPENSSL, "x509", "-in", str(devices / "test1.crt"), "-noout", "-checkend", str(731 * 86400)],
        capture_output=True,
    )
    assert too_long.returncode == 1
    verify = subprocess.run(
        [OPENSSL, "verify", "-CAfile", str(box.pki("new") / "ca.crt"), "-purpose", "sslclient",
         str(devices / "test1.crt")],
        capture_output=True, text=True,
    )
    assert verify.returncode == 0, verify.stderr
    password = (devices / "test1.password").read_text().strip()
    assert re.fullmatch(r"([A-HJKMNP-Z2-9]{4}-){3}[A-HJKMNP-Z2-9]{4}", password)
    p12 = subprocess.run(
        [OPENSSL, "pkcs12", "-in", str(devices / "test1.p12"), "-passin", f"file:{devices / 'test1.password'}",
         "-nokeys", "-info", "-noout"],
        capture_output=True, text=True,
    )
    assert p12.returncode == 0, p12.stderr
    assert "pbeWithSHA1And3-KeyTripleDES-CBC" in p12.stderr and "MAC: sha1" in p12.stderr

    # One devices.map line, in the form of add-device, holding the certificate's SHA-1.
    fingerprint = _cert_sha1(devices / "test1.crt")
    assert box.map_lines("new")[1:] == [f"{fingerprint} 1; # test1"]
    assert box.map_lines("new")[0].endswith(" 1; # mac")

    # The token entry is bound to that fingerprint.
    entries = [e for e in box.devices_json().values() if e["name"] == "test1"]
    assert len(entries) == 1
    assert entries[0]["cert_sha1"] == fingerprint and entries[0]["revoked_at"] is None

    # The bundle: a fresh 0700 directory under TMPDIR, a 0600 file with the six fields of B2.
    assert len(box.tmp_entries()) == 1
    bundle_dir = box.tmp / box.tmp_entries()[0]
    assert _mode(bundle_dir) == 0o700
    assert [p.name for p in bundle_dir.iterdir()] == ["test1.ouraring"]
    bundle_path = bundle_dir / "test1.ouraring"
    assert _mode(bundle_path) == 0o600
    bundle = json.loads(bundle_path.read_text())
    assert sorted(bundle) == ["base_url", "ca_der_b64", "name", "p12_b64", "token", "v"]
    assert bundle["name"] == "test1" and bundle["base_url"] == f"https://{HOST}:{PORT}"
    assert base64.b64decode(bundle["p12_b64"]) == (devices / "test1.p12").read_bytes()
    assert hashlib.sha1(base64.b64decode(bundle["ca_der_b64"])).hexdigest() == _cert_sha1(box.pki("new") / "ca.crt")
    assert hashlib.sha256(bundle["token"].encode()).hexdigest() == entries[0]["token_sha256"]

    # The real file has only what B1 names for a device, bound to the certificate.
    assert entries[0]["scope"] == "ring" and entries[0]["first_used_at"] is None
    assert _mode(box.data / "ring_devices.json") == 0o600

    # First the question whether the name is free, then the command of B2; both from the repository
    # root, not as root; no secret in the arguments.
    calls = box.cli_calls()
    assert [c["argv"][3] for c in calls] == ["list-devices", "add-device"]
    assert all(c["cwd"] == str(box.tree("new")) and c["euid"] == os.geteuid() for c in calls)
    assert calls[0]["argv"] == ["-m", "backend.src.cli", "ring", "list-devices"]
    calls = calls[1:]
    assert all(os.path.isabs(calls[0]["argv"][calls[0]["argv"].index(flag) + 1]) for flag in ("--p12", "--ca"))
    assert calls[0]["argv"] == [
        "-m", "backend.src.cli", "ring", "add-device", "test1",
        "--p12", str(devices / "test1.p12"), "--ca", str(box.pki("new") / "ca.crt"),
        "--url", f"https://{HOST}:{PORT}", "--cert-sha1", fingerprint, "--bundle-out", str(bundle_path),
    ]

    # What the owner is told; neither the token nor the password is shown.
    out = done.stdout
    assert str(bundle_path) in out and str(devices / "test1.password") in out
    assert f"sudo {box.script('new')} install" in out
    assert f"rm -r {bundle_dir}" in out and "iCloud" in out
    # The secret half of the token is base64url and may itself hold "_": split off the two known parts only.
    token_secret = bundle["token"].split("_", 2)[2]
    assert len(token_secret) == 43
    for secret in (bundle["token"], token_secret, password):
        assert secret not in done.stdout + done.stderr
        assert all(secret not in arg for arg in calls[0]["argv"])
    assert "cor1_" not in done.stdout + done.stderr

    # The real `ring list-devices` shows the token, bound to the certificate, and no secret.
    shown = box.cli("new", "list-devices")
    row = [line.split() for line in shown.stdout.splitlines() if line.startswith("test1 ")]
    assert shown.returncode == 0 and len(row) == 1 and row[0][2] == "active" and row[0][-1] == fingerprint
    assert token_secret not in shown.stdout

    # list shows it like any device, and a second add-app of the name is refused before any change.
    listed = box.run("new", "list")
    assert listed.returncode == 0 and "  test1 (expires " in listed.stdout
    before = _state(box)
    box.cli_log.unlink()
    again = box.run("new", "add-app", "test1")
    assert (again.returncode, again.stdout) == (1, "")
    assert again.stderr == (
        "error: 'test1' is the name of a ring token already. Names cannot be reused: a new name is needed\n"
    )
    assert _state(box) == before and box.ring_calls() == [["list-devices"]]
    assert box.token("test1")["revoked_at"] is None


def test_add_app_says_that_the_name_of_a_revoked_app_cannot_be_reused(box):
    box.set_role("live")
    assert box.run("new", "add-app", "test1").returncode == 0
    shutil.rmtree(box.tmp / box.tmp_entries()[0])
    assert box.run("new", "revoke-device", "test1").returncode == 0
    before = _state(box)
    revoked_at = box.token("test1")["revoked_at"]
    box.cli_log.unlink()
    again = box.run("new", "add-app", "test1")
    assert (again.returncode, again.stdout) == (1, "")
    # The sentence of design amendment 16 (Z K point 4), then the rule in plain words.
    assert again.stderr == (
        "error: This name was used before, by a device that is now revoked. Pick a new name.\n"
        "Names cannot be reused: 'test1' stays taken for good, also after revoke-device.\n"
    )
    assert "revoke it first" not in again.stderr
    # Nothing was made and nothing was touched, the ring command included.
    assert _state(box) == before and box.ring_calls() == [["list-devices"]]
    assert box.token("test1")["revoked_at"] == revoked_at and len(box.devices_json()) == 1
    # A new name works, and so does the old name for a device without a ring token.
    assert box.run("new", "add-app", "test2").returncode == 0
    assert box.run("new", "add-device", "test1").returncode == 0
    assert [line.split("# ")[1] for line in box.map_lines("new")] == ["test2", "test1"]


def test_add_app_refuses_the_name_of_a_device_that_has_a_certificate(box):
    box.set_role("live")
    assert box.run("new", "add-device", "mac").returncode == 0
    before = _state(box)
    done = box.run("new", "add-app", "mac")
    assert (done.returncode, done.stdout) == (1, "")
    assert done.stderr == "error: device 'mac' already exists (revoke it first, or use a new name)\n"
    assert _state(box) == before and not box.has_tokens()
    # What the message says is true: after revoke-device the name is free for an app (it never had a token).
    assert box.run("new", "revoke-device", "mac").returncode == 0
    assert box.run("new", "add-app", "mac").returncode == 0
    assert box.token("mac")["revoked_at"] is None


@pytest.mark.parametrize("how", ["fail", "garbage", "twice"])
def test_add_app_makes_nothing_when_it_cannot_learn_whether_the_name_is_free(box, how):
    box.set_role("live")
    if how == "twice":
        assert box.cli("new", "add-device", "test1", "--cert-sha1", "ab" * 20).returncode == 0
        box.cli_log.unlink()
    before = _state(box)
    done = box.run("new", "add-app", "test1", FAKE_CLI_LIST=how)
    assert (done.returncode, done.stdout) == (1, "")
    assert done.stderr.splitlines()[-1] == (
        "error: could not get the list of ring tokens ('ring list-devices' failed), so nothing was made"
    )
    assert "add-app did not finish" not in done.stderr
    assert _state(box) == before and box.ring_calls() == [["list-devices"]]


def test_add_app_without_an_instance_role_is_refused_by_the_real_command_and_rolled_back(box):
    # No `ring init-role` yet: the real add-device refuses, in its own words, and nothing stays.
    before = _state(box)
    done = box.run("new", "add-app", "test1")
    assert done.returncode == 1 and done.stdout == ""
    assert done.stderr.splitlines() == [
        "Error: The instance role is not set; run `cli ring init-role` first. No device was added.",
        "error: 'ring add-device test1' failed (see its own message above), so no bundle was made.",
        "add-app did not finish: the certificate of 'test1' was removed again.",
    ]
    assert _state(box) == before and not box.has_tokens()
    assert box.ring_calls() == [["list-devices"], ["add-device", "test1"], ["list-devices"]]
    box.set_role("scratch")
    assert box.run("new", "add-app", "test1").returncode == 0


@pytest.mark.parametrize("args", [(), ("Bad_Name",), ("-x",), ("a" * 33,)])
def test_add_app_refuses_a_bad_name(box, args):
    before = _state(box)
    done = box.run("new", "add-app", *args)
    assert done.returncode == 1 and "usage: oura-access.sh add-app <name>" in done.stderr
    assert _state(box) == before and box.cli_calls() == []


def test_add_app_refuses_to_run_as_root(box):
    before = _state(box)
    box.set_role("live")
    done = box.run("new", "add-app", "test1", PATH=box.fake_root())
    assert done.returncode == 1 and "must not run as root" in done.stderr
    assert _state(box) == before and box.cli_calls() == []


def test_add_app_without_the_backend_interpreter_changes_nothing(box):
    (box.tree("new") / "backend" / "venv" / "bin" / "python").unlink()
    before = _state(box)
    done = box.run("new", "add-app", "test1")
    assert done.returncode == 1 and "backend interpreter not found" in done.stderr
    assert _state(box) == before


LIST = ["list-devices"]
ADD = ["add-device", "test1"]
REVOKE = ["revoke-device", "test1"]


@pytest.mark.parametrize("how", ["fail", "no-bundle"])
def test_add_app_rolls_back_when_the_ring_command_fails(box, how):
    box.set_role("live")
    assert box.run("new", "add-device", "mac").returncode == 0
    before = _state(box)
    done = box.run("new", "add-app", "test1", FAKE_CLI_ADD=how)
    assert done.returncode == 1
    assert "add-app did not finish" in done.stderr
    assert "App device" not in done.stdout and "cor1_" not in done.stdout + done.stderr
    # No certificate files, no devices.map line, no bundle directory: as before the command.
    assert _state(box) == before
    if how == "fail":
        # The command made no token: the list says so, there is none to revoke and the name is free.
        assert box.ring_calls() == [LIST, ADD, LIST]
        assert not box.has_tokens()
        assert "ring token" not in done.stderr and "warning" not in done.stderr
        retry = box.run("new", "add-app", "test1")
        assert retry.returncode == 0, retry.stderr
    else:
        # The command made the token and then no bundle: the token this run made is revoked.
        assert "error: 'ring add-device' reported success but wrote no bundle" in done.stderr.splitlines()
        assert box.ring_calls() == [LIST, ADD, LIST, REVOKE]
        assert box.token("test1")["revoked_at"] is not None
        assert "The ring token made for 'test1' was revoked again." in done.stderr
        assert "warning" not in done.stderr


def test_add_app_revokes_the_token_when_the_ring_command_fails_after_writing_the_bundle(box):
    # The real command ran to its end (token and bundle exist) and then reports a failure.
    box.set_role("live")
    before = _state(box)
    done = box.run("new", "add-app", "test1", FAKE_CLI_ADD="bundle-then-fail")
    assert done.returncode == 1 and _state(box) == before
    assert "stand-in: failed after the bundle" in done.stderr
    assert "The ring token made for 'test1' was revoked again." in done.stderr
    assert box.token("test1")["revoked_at"] is not None
    assert "cor1_" not in done.stdout + done.stderr
    assert box.ring_calls() == [LIST, ADD, LIST, REVOKE]


def test_add_app_says_so_when_it_cannot_revoke_the_token_it_made(box):
    box.set_role("live")
    before = _state(box)
    done = box.run("new", "add-app", "test1", FAKE_CLI_ADD="no-bundle", FAKE_CLI_REVOKE_RC="1")
    assert done.returncode == 1 and _state(box) == before
    assert box.token("test1")["revoked_at"] is None
    warnings = [line for line in done.stderr.splitlines() if line.startswith("warning: ")]
    # The reason is the real command's kind of line ("Error: ..."), without that prefix.
    assert warnings == [
        "warning: the ring token made for 'test1' could NOT be revoked: stand-in: revoke refused",
        f"warning: revoke it yourself: (cd {box.tree('new')} && backend/venv/bin/python -m backend.src.cli "
        "ring revoke-device test1)",
    ]
    assert "was revoked again" not in done.stderr


def test_add_app_does_not_revoke_again_a_token_the_ring_command_revoked_itself(box):
    box.set_role("live")
    before = _state(box)
    done = box.run("new", "add-app", "test1", FAKE_CLI_ADD="revoked-itself")
    assert done.returncode == 1 and _state(box) == before
    assert box.ring_calls() == [LIST, ADD, LIST]
    assert "The ring token made for 'test1' is revoked. That name stays taken: use another one." in done.stderr
    assert "warning" not in done.stderr and "was revoked again" not in done.stderr


@pytest.mark.parametrize("how", ["foreign-token", "foreign-revoked-token"])
def test_add_app_keeps_a_token_of_that_name_that_another_run_made_meanwhile(box, how):
    # The name was free when add-app looked; then somebody else made a token of that name, for another
    # certificate, and `ring add-device` of this run failed on it. That token is not this run's: the
    # rollback neither revokes it nor speaks of it as its own, active or revoked.
    box.set_role("live")
    before = _state(box)
    done = box.run("new", "add-app", "test1", FAKE_CLI_ADD=how)
    assert done.returncode == 1 and "already exists" in done.stderr
    assert _state(box) == before
    entries = list(box.devices_json().values())
    assert len(entries) == 1 and entries[0]["cert_sha1"] == "ab" * 20
    assert (entries[0]["revoked_at"] is None) == (how == "foreign-token")
    assert box.ring_calls() == [LIST, ADD, LIST]
    assert "ring token made for" not in done.stderr and "warning" not in done.stderr


def test_add_app_warns_when_it_cannot_learn_whether_a_token_was_made(box):
    # The second `ring list-devices`, the one of the rollback, fails: the token made by this run
    # stays, and the owner is told what to look for and what to run.
    box.set_role("live")
    before = _state(box)
    done = box.run("new", "add-app", "test1", FAKE_CLI_ADD="no-bundle", FAKE_CLI_LIST="fail-later")
    assert done.returncode == 1 and _state(box) == before
    assert box.ring_calls() == [LIST, ADD, LIST]
    assert box.token("test1")["revoked_at"] is None
    warnings = [line for line in done.stderr.splitlines() if line.startswith("warning: ")]
    assert warnings == [
        "warning: could not find out whether 'ring add-device test1' made a ring token ('ring list-devices' failed).",
        f"warning: if 'ring list-devices' shows a device 'test1', revoke it: (cd {box.tree('new')} && "
        "backend/venv/bin/python -m backend.src.cli ring revoke-device test1)",
    ]


SIGNALS = [(signal.SIGINT, 130), (signal.SIGTERM, 143), (signal.SIGHUP, 129)]


def _default_signals() -> None:
    # A shell cannot trap a signal that was ignored when it started, and a test runner started in
    # the background ignores SIGINT: give the script the dispositions of a terminal.
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, signal.SIG_DFL)


def _interrupt_add_app(box: Sandbox, sig: int, whole_group: bool, in_rollback: bool = False, listed: bool = True,
                       **extra: str) -> tuple:
    """Starts `add-app test1`, waits for the mark file (the script is where the test wants it), sends the signal."""
    mark = box.root / "cli.mark"
    proc = subprocess.Popen(
        [BASH, str(box.script("new")), "add-app", "test1"],
        env=box.env("new", FAKE_CLI_MARK=str(mark), FAKE_CLI_REVOKE_MARK=str(mark), **extra),
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL, text=True,
        start_new_session=True, preexec_fn=_default_signals,
    )
    try:
        deadline = time.monotonic() + 60
        while not mark.exists():
            assert proc.poll() is None and time.monotonic() < deadline
            time.sleep(0.05)
        if in_rollback:
            # The rollback is at its last step: certificate and line are gone, the token is not yet revoked.
            assert not (box.pki("new") / "devices" / "test1.crt").exists() and box.map_lines("new") == []
            assert box.token("test1")["revoked_at"] is None
        else:
            # Mid-way: the certificate exists and its line is on the list (or, with `listed` false, not yet).
            assert (box.pki("new") / "devices" / "test1.crt").exists()
            assert len(box.map_lines("new")) == (1 if listed else 0)
        if whole_group:
            os.killpg(proc.pid, sig)
        else:
            os.kill(proc.pid, sig)
        out, err = proc.communicate(timeout=60)
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
    return proc.returncode, out, err


@pytest.mark.parametrize("sig,code", SIGNALS)
def test_add_app_killed_before_the_ring_command_leaves_nothing_behind(box, sig, code):
    # `mktemp -d` is the step between the devices.map line and the ring command: here it never returns.
    box.set_role("live")
    before = _state(box)
    path = box.stub_path(
        "mktemp", 'case "$1" in -d) ;; *) exec "%s" "$@" ;; esac\ntouch "$FAKE_CLI_MARK"\nexec sleep 60\n' % MKTEMP
    )
    rc, out, err = _interrupt_add_app(box, sig, whole_group=True, PATH=path)
    assert rc == code
    assert "add-app did not finish" in err and "warning" not in err and out == ""
    assert _state(box) == before
    # The ring command was never started, so nothing is asked about a token either.
    assert box.ring_calls() == [LIST] and not box.has_tokens()


@pytest.mark.parametrize("sig,code", SIGNALS)
def test_add_app_rollback_is_not_stopped_by_a_second_signal(box, sig, code):
    # The ring command made a token and no bundle; while the rollback revokes it, the signal arrives
    # at the whole process group. The rollback still ends its work and the exit code stays.
    box.set_role("live")
    before = _state(box)
    rc, out, err = _interrupt_add_app(box, sig, whole_group=True, in_rollback=True, FAKE_CLI_ADD="no-bundle")
    assert rc == 1
    assert "The ring token made for 'test1' was revoked again." in err
    assert _state(box) == before
    assert box.token("test1")["revoked_at"] is not None


@pytest.mark.parametrize("sig,code", SIGNALS)
def test_add_app_killed_midway_leaves_nothing_behind(box, sig, code):
    # The signal reaches the script and the ring command (Ctrl-C, a closed terminal), and the ring
    # command dies of it before it made a token.
    box.set_role("live")
    before = _state(box)
    rc, out, err = _interrupt_add_app(box, sig, whole_group=True, FAKE_CLI_ADD="hang")
    assert rc == code
    assert "add-app did not finish" in err and "App device" not in out
    assert "warning" not in err and "ring token" not in err
    assert _state(box) == before
    assert not box.has_tokens()
    assert box.ring_calls() == [LIST, ADD, LIST]


@pytest.mark.parametrize("sig,code", SIGNALS)
def test_add_app_signalled_while_the_ring_command_finishes_revokes_its_token(box, sig, code):
    # The signal reaches only the script; the ring command runs to its end and reports success, so
    # the token and the bundle exist when the script gets to act on the signal.
    box.set_role("live")
    before = _state(box)
    rc, out, err = _interrupt_add_app(box, sig, whole_group=False, FAKE_CLI_ADD="slow")
    assert rc == code
    assert "add-app did not finish" in err and "App device" not in out
    assert "The ring token made for 'test1' was revoked again." in err
    assert "cor1_" not in out + err
    assert _state(box) == before
    assert box.token("test1")["revoked_at"] is not None
    assert box.ring_calls() == [LIST, ADD, LIST, REVOKE]


@pytest.mark.parametrize("sig,code", SIGNALS)
def test_add_app_killed_after_the_token_was_made_revokes_it(box, sig, code):
    # The signal goes to the whole process group (Ctrl-C, a closed terminal): the ring command dies
    # of it after it made the token and before any bundle, so its exit code says nothing. The
    # rollback asks `ring list-devices`, finds the token of this run and revokes it.
    box.set_role("live")
    before = _state(box)
    rc, out, err = _interrupt_add_app(box, sig, whole_group=True, FAKE_CLI_ADD="create-then-hang")
    assert rc == code and _state(box) == before
    assert box.ring_calls() == [LIST, ADD, LIST, REVOKE]
    assert box.token("test1")["revoked_at"] is not None
    assert "The ring token made for 'test1' was revoked again." in err
    assert "warning" not in err and "cor1_" not in out + err


@pytest.mark.parametrize("sig,code", SIGNALS)
def test_add_app_killed_after_the_token_was_made_warns_when_it_cannot_ask(box, sig, code):
    box.set_role("live")
    before = _state(box)
    rc, out, err = _interrupt_add_app(
        box, sig, whole_group=True, FAKE_CLI_ADD="create-then-hang", FAKE_CLI_LIST="fail-later"
    )
    assert rc == code and _state(box) == before
    assert box.ring_calls() == [LIST, ADD, LIST]
    assert box.token("test1")["revoked_at"] is None
    assert [line.split(" 'ring", 1)[0] for line in err.splitlines() if line.startswith("warning: ")] == [
        "warning: could not find out whether", "warning: if",
    ]


# Two steps of add-app that run with their output sent elsewhere, each held for a second by a
# stand-in that first touches the mark file: the copy of devices.map into its new file (`cat`, inside
# `{ cat ...; printf ...; } > new-file 2>/dev/null`) and the copy of its owner onto the new file
# (`chown --reference`, inside `{ ...; } 2>/dev/null`).
REDIRECTED_STEPS = {
    "copy": ("cat", 'case "$*" in *devices.map) touch "$FAKE_CLI_MARK"; sleep 1 ;; esac\nexec "%s" "$@"\n' % CAT),
    "owner": ("chown", 'case "$1" in --reference=*) touch "$FAKE_CLI_MARK"; sleep 1 ;; esac\nexec "%s" "$@"\n' % CHOWN),
}


@pytest.mark.parametrize("step", sorted(REDIRECTED_STEPS))
@pytest.mark.parametrize("sig,code", SIGNALS)
def test_add_app_stopped_inside_a_redirected_step_says_so_and_leaves_no_new_file(box, sig, code, step):
    # The signal reaches the script while such a step runs, so its trap, and the rollback after it,
    # start with those redirections in force. The rollback still writes to the standard error the
    # command was started with, and removes the new devices.map it had begun.
    box.set_role("live")
    before = _state(box)
    stub, body = REDIRECTED_STEPS[step]
    rc, out, err = _interrupt_add_app(box, sig, whole_group=False, listed=False, PATH=box.stub_path(stub, body))
    assert rc == code and out == ""
    assert err.splitlines() == ["add-app did not finish: the certificate of 'test1' was removed again."]
    assert _state(box) == before and not _leftovers(box)
    assert box.ring_calls() == [LIST] and not box.has_tokens()


def _add_app_into_a_pipe(box: Sandbox, sig: int, reader: str, **extra: str) -> int:
    """
    Runs `add-app test1` with its standard output and error in a pipe, as in `oura-access.sh add-app
    test1 2>&1 | tee log`. When the mark file appears, the pipe's reader is gone and the signal goes to
    the whole process group. Returns the script's exit code.

    reader "tee": the owner's pipeline. tee is in the process group and dies of the same signal. The
    shell around the pipeline traps the signals only to outlive it and note the script's exit code (a
    trapped signal is the default again in the commands it starts, so the script gets it as usual).
    reader "closed": the test reads the pipe and closes its end before it sends the signal, so not one
    write of the script can come before the reader is gone.
    """
    mark = box.root / "cli.mark"
    env = box.env("new", FAKE_CLI_MARK=str(mark), **extra)
    script = str(box.script("new"))
    rc_file = box.root / "add-app.rc"
    read_end = None
    if reader == "tee":
        command = (
            f"trap : INT TERM HUP; {shlex.quote(BASH)} {shlex.quote(script)} add-app test1 2>&1 "
            f"| tee {shlex.quote(str(box.root / 'tee.log'))} > /dev/null; "
            f'echo "${{PIPESTATUS[0]}}" > {shlex.quote(str(rc_file))}'
        )
        proc = subprocess.Popen(
            [BASH, "-c", command], env=env, cwd=str(box.root), stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True, preexec_fn=_default_signals,
        )
    else:
        read_end, write_end = os.pipe()
        proc = subprocess.Popen(
            [BASH, script, "add-app", "test1"], env=env, cwd=str(box.root), stdin=subprocess.DEVNULL,
            stdout=write_end, stderr=write_end, start_new_session=True, preexec_fn=_default_signals,
        )
        os.close(write_end)
    try:
        deadline = time.monotonic() + 60
        while not mark.exists():
            assert proc.poll() is None and time.monotonic() < deadline
            time.sleep(0.05)
        if read_end is not None:
            os.close(read_end)
            read_end = None
        os.killpg(proc.pid, sig)
        proc.wait(timeout=60)
    finally:
        if read_end is not None:
            os.close(read_end)
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
    return int(rc_file.read_text()) if reader == "tee" else proc.returncode


@pytest.mark.parametrize("reader", ["closed", "tee"])
@pytest.mark.parametrize("sig,code", SIGNALS)
def test_add_app_rollback_finishes_when_the_reader_of_its_output_is_gone(box, sig, code, reader):
    # The ring command has made the token and the bundle when Ctrl-C (or a closed terminal) reaches
    # the whole pipeline. Every write of the rollback goes into a pipe that nobody reads any more: the
    # write fails, and the rollback goes on to its end and to its exit code.
    box.set_role("live")
    before = _state(box)
    rc = _add_app_into_a_pipe(box, sig, reader, FAKE_CLI_ADD="slow")
    assert rc == code
    assert _state(box) == before and not _leftovers(box)
    assert box.token("test1")["revoked_at"] is not None
    assert box.ring_calls() == [LIST, ADD, LIST, REVOKE]


# --- revoke-device and the ring token -------------------------------------------------------------

def test_revoke_device_revokes_the_ring_token_of_an_app(box):
    box.set_role("live")
    assert box.run("new", "add-app", "test1").returncode == 0
    assert box.run("new", "add-device", "mac").returncode == 0
    done = box.run("new", "revoke-device", "test1")
    assert done.returncode == 0 and done.stderr == ""
    assert done.stdout == f"Device 'test1' revoked. Apply it with: sudo {box.script('new')} install\n"
    assert [line.split("# ")[1] for line in box.map_lines("new")] == ["mac"]
    assert not (box.pki("new") / "devices" / "test1.crt").exists()
    assert "devices/revoked/test1.p12.<STAMP>" in box.pki_listing("new")
    entry = next(e for e in box.devices_json().values() if e["name"] == "test1")
    assert entry["revoked_at"] is not None
    assert box.cli_calls()[-1]["argv"] == ["-m", "backend.src.cli", "ring", "revoke-device", "test1"]
    assert box.cli_calls()[-1]["cwd"] == str(box.tree("new"))


def _revoke_warnings(box: Sandbox, name: str, reason: str) -> str:
    return (
        f"warning: a ring token of '{name}' (if it has one) was NOT revoked: {reason}\n"
        f"warning: if it has one, revoke it as your own user: (cd {box.tree('new')} && "
        f"backend/venv/bin/python -m backend.src.cli ring revoke-device {name})\n"
    )


@pytest.mark.parametrize("case,reason", [
    ("fail", "stand-in: deliberate failure"),
    ("real-error", "stand-in: revoke refused"),
    ("no-ring", "python -m backend.src.cli: error: argument command: invalid choice: 'ring'"),
    ("silent", "the ring command ended with exit code 7"),
    ("no-interpreter", "backend interpreter not found: <TREE>/backend/venv/bin/python"),
])
def test_revoke_device_is_as_before_when_the_ring_command_cannot_run(both, case, reason):
    # The backend has no `ring` group yet, or no interpreter, or the command fails: the certificate
    # side is exactly the old script (stdout, exit code 0), plus two warning lines on stderr.
    extra = {"fail": {"FAKE_CLI_MODE": "fail"}, "no-ring": {"FAKE_CLI_MODE": "no-ring"},
             "real-error": {"FAKE_CLI_REVOKE_RC": "1"},   # "Error: ...", exit code 1: how the real command fails
             "silent": {"FAKE_CLI_REVOKE_RC": "7", "FAKE_CLI_REVOKE_SAYS": ""}, "no-interpreter": {}}[case]
    if case == "no-interpreter":
        (both.tree("new") / "backend" / "venv" / "bin" / "python").unlink()
    for name in ("mac", "iphone"):
        assert _same(both, "add-device", name)[0] == 0
    old = both.result("old", "revoke-device", "mac", **extra)
    new = both.run("new", "revoke-device", "mac", **extra)
    assert old[0] == 0 and old[2] == ""
    assert (new.returncode, both.normalised("new", new.stdout)) == old[:2]
    assert new.stdout == f"Device 'mac' revoked. Apply it with: sudo {both.script('new')} install\n"
    assert new.stderr == _revoke_warnings(both, "mac", reason.replace("<TREE>", str(both.tree("new"))))
    assert both.pki_listing("new") == both.pki_listing("old")
    assert both.map_lines("new") == [line for line in both.map_lines("new") if line.endswith("# iphone")]
    assert len(both.map_lines("new")) == 1 and not (both.pki("new") / "devices" / "mac.crt").exists()
    # An unknown name is the old error. When the list of tokens cannot be had either, the same kind of
    # warning comes first; when only revoke-device fails, the list shows no such token and that is all.
    old = both.result("old", "revoke-device", "nobody", **extra)
    new = both.run("new", "revoke-device", "nobody", **extra)
    assert old == (1, "", "error: no device named 'nobody'\n")
    assert new.returncode == 1 and new.stdout == ""
    if case in ("real-error", "silent"):
        assert new.stderr == "error: no device named 'nobody'\n"
        return
    assert new.stderr.splitlines() == [
        "warning: could not check whether 'nobody' has a ring token: "
        + reason.replace("<TREE>", str(both.tree("new"))),
        f"warning: if it has one, revoke it as your own user: (cd {both.tree('new')} && "
        "backend/venv/bin/python -m backend.src.cli ring revoke-device nobody)",
        "error: no device named 'nobody'",
    ]


def test_revoke_device_is_silent_when_the_ring_command_talks_on_exit_0_or_3(box):
    box.set_role("live")
    assert box.run("new", "add-device", "mac").returncode == 0
    assert box.run("new", "add-app", "test1").returncode == 0
    for name in ("mac", "test1"):   # mac: exit code 3 (no token); test1: exit code 0
        done = box.run("new", "revoke-device", name, FAKE_CLI_STDERR="No device named like that.\nTraceback: noise")
        assert done.returncode == 0 and done.stderr == ""
        assert done.stdout == f"Device '{name}' revoked. Apply it with: sudo {box.script('new')} install\n"
    assert box.token("test1")["revoked_at"] is not None
    # Without a certificate on the list and without a token: the plain old error, nothing else.
    done = box.run("new", "revoke-device", "nobody", FAKE_CLI_STDERR="No device named like that.")
    assert (done.returncode, done.stdout, done.stderr) == (1, "", "error: no device named 'nobody'\n")
    assert [c["argv"][3:] for c in box.cli_calls()][-3:] == [
        ["revoke-device", "mac"], ["revoke-device", "test1"], ["list-devices"],
    ]


def test_revoke_device_finishes_a_revocation_that_was_cut_short(box):
    box.set_role("live")
    assert box.run("new", "add-app", "test1").returncode == 0
    cut_short = box.run("new", "revoke-device", "test1", FAKE_CLI_MODE="fail")
    assert cut_short.returncode == 0
    assert cut_short.stderr == _revoke_warnings(box, "test1", "stand-in: deliberate failure")
    entry = next(e for e in box.devices_json().values() if e["name"] == "test1")
    assert entry["revoked_at"] is None and box.map_lines("new") == []
    box.cli_log.unlink()
    done = box.run("new", "revoke-device", "test1")
    assert done.returncode == 0 and done.stderr == ""
    assert done.stdout == "Device 'test1' had no certificate on the list; this run revoked its ring token.\n"
    entry = next(e for e in box.devices_json().values() if e["name"] == "test1")
    assert entry["revoked_at"] is not None
    assert box.ring_calls() == [LIST, REVOKE]
    # Once more: the list shows the token revoked, so nothing is revoked and the message says so.
    box.cli_log.unlink()
    again = box.run("new", "revoke-device", "test1")
    assert (again.returncode, again.stderr) == (0, "")
    assert again.stdout == (
        "Device 'test1' had no certificate on the list; its ring token was revoked already, so nothing was changed.\n"
    )
    assert box.ring_calls() == [LIST] and box.token("test1")["revoked_at"] == entry["revoked_at"]
    # With neither a certificate nor a failing check, an unknown name is still an error.
    failing = box.run("new", "revoke-device", "nobody", FAKE_CLI_MODE="fail")
    assert failing.returncode == 1 and "no device named 'nobody'" in failing.stderr


def _pki_files(box: Sandbox) -> dict:
    """Relative path -> (owner, mode, modification time, bytes) for the PKI directory and everything in it."""
    base = box.pki("new")
    return {str(path.relative_to(base)): (st.st_uid, st.st_mode, st.st_mtime_ns,
                                          path.read_bytes() if path.is_file() else None)
            for path in [base, *sorted(base.rglob("*"))] for st in [path.lstat()]}


@pytest.mark.parametrize("args", [("init", HOST, PORT), ("add-device", "ipad"), ("revoke-device", "mac")],
                         ids=lambda args: args[0])
def test_the_commands_that_write_in_the_pki_directory_refuse_to_run_as_root(box, args):
    """
    WP-O review: whatever they made as root was root's, and a chown back as root in a directory the owner can
    write would hand the owner any root-owned file hard-linked there. So nothing in pki/ is made as root at all:
    each of these commands stops before it reads or writes anything (add-app: its own test).
    WP-O item 20: from a pki/ without state.lock, so a lock taken before the refusal would show (a new file, and a
    new modification time of pki/ itself).
    """
    assert box.run("new", "add-device", "mac").returncode == 0
    box.set_role("live")
    (box.pki("new") / "state.lock").unlink()
    before = _pki_files(box), box.tmp_entries()
    done = box.run("new", *args, PATH=box.fake_root())
    assert (done.returncode, done.stdout) == (1, "")
    assert done.stderr == (f"error: {args[0]} must not run as root (its files in {box.pki('new')} must stay "
                           "yours); run it without sudo\n")
    assert (_pki_files(box), box.tmp_entries()) == before and box.cli_calls() == []


def test_revoke_device_never_passes_an_odd_name_to_the_ring_command(box):
    for name in ("--help", "Mac", "a b", "-x"):
        done = box.run("new", "revoke-device", name)
        assert done.returncode == 1 and "no device named" in done.stderr
    assert box.cli_calls() == []


def test_the_real_ring_commands_say_what_the_script_relies_on(box):
    """The exit codes and the list format the script reads, taken from the real CLI itself."""
    assert box.cli("new", "list-devices").stdout == "No device tokens.\n"
    box.set_role("live")
    assert box.cli("new", "revoke-device", "nobody").returncode == 3
    assert box.cli("new", "add-device", "test1", "--cert-sha1", "AB" * 20).returncode == 0
    assert box.cli("new", "add-device", "test2", "--cert-sha1", "cd" * 20).returncode == 0
    again = box.cli("new", "add-device", "test1", "--cert-sha1", "ef" * 20)
    assert again.returncode == 1 and again.stderr.startswith("Error: A device named 'test1' already exists.")
    assert box.cli("new", "revoke-device", "test2").returncode == 0
    assert box.cli("new", "revoke-device", "test2").returncode == 0   # already revoked: still 0
    listed = box.cli("new", "list-devices")
    assert listed.returncode == 0 and listed.stderr == ""
    rows = [line.split() for line in listed.stdout.splitlines()]
    assert rows[0][:3] == ["NAME", "ID", "STATE"] and rows[0][-2:] == ["CERT", "SHA-1"]
    assert [(r[0], r[2], r[-1]) for r in rows[1:]] == [("test1", "active", "ab" * 20), ("test2", "revoked", "cd" * 20)]
    # A revoked name stays taken.
    taken = box.cli("new", "add-device", "test2", "--cert-sha1", "cd" * 20)
    assert taken.returncode == 1 and "already exists" in taken.stderr
    # The --url check that the script's own address checks follow (see ADDRESSES): the real command
    # refuses such an address before it makes anything.
    (box.root / "unread.p12").write_bytes(b"0")
    bundle_args = ["--cert-sha1", "ef" * 20, "--p12", str(box.root / "unread.p12"),
                   "--ca", str(box.pki("new") / "ca.crt"), "--bundle-out", str(box.tmp / "x.ouraring")]
    for url in ("https://a..b:47443", f"https://{HOST}:047443", "https://a_b.example:47443"):
        refused = box.cli("new", "add-device", "test3", "--url", url, *bundle_args)
        assert refused.returncode == 1 and refused.stderr == (
            "Error: --url is the address the app connects to, https://host:port, with no path, query or user name.\n"
        )
    assert "test3" not in box.cli("new", "list-devices").stdout and box.tmp_entries() == []


def test_add_app_on_a_scratch_instance_and_next_to_other_tokens(box):
    # `ring init-role scratch`: the same flow; and the script finds its own row among several.
    box.set_role("scratch")
    assert box.cli("new", "add-device", "test", "--cert-sha1", "ab" * 20).returncode == 0
    assert box.cli("new", "add-device", "test10").returncode == 0     # no certificate: "-" in the list
    assert box.cli("new", "revoke-device", "test10").returncode == 0
    done = box.run("new", "add-app", "test1")
    assert done.returncode == 0, done.stderr
    fingerprint = _cert_sha1(box.pki("new") / "devices" / "test1.crt")
    assert box.token("test1")["cert_sha1"] == fingerprint
    bundle = json.loads((box.tmp / box.tmp_entries()[0] / "test1.ouraring").read_text())
    assert hashlib.sha256(bundle["token"].encode()).hexdigest() == box.token("test1")["token_sha256"]
    # Names that only begin like a listed one are free; the listed ones are told apart by state.
    assert "is the name of a ring token already" in box.run("new", "add-app", "test").stderr
    assert "used before, by a device that is now revoked" in box.run("new", "add-app", "test10").stderr
    assert box.run("new", "add-app", "tes").returncode == 0
    # A failing add next to them revokes nothing of theirs.
    failed = box.run("new", "add-app", "test2", FAKE_CLI_ADD="no-bundle")
    assert failed.returncode == 1 and "The ring token made for 'test2' was revoked again." in failed.stderr
    assert {e["name"]: e["revoked_at"] is None for e in box.devices_json().values()} == {
        "test": True, "test10": False, "test1": True, "tes": True, "test2": False,
    }
    assert box.run("new", "revoke-device", "test1").returncode == 0
    assert box.token("test1")["revoked_at"] is not None and box.token("test")["revoked_at"] is None


def test_revoke_device_takes_the_name_as_plain_text_never_as_a_pattern(both):
    for name in ("mac", "my-mac", "iphone"):
        assert _same(both, "add-device", name)[0] == 0
    before = {which: (both.pki(which) / "devices.map").read_bytes() for which in ("old", "new")}
    listing = both.pki_listing("new")
    # Each of these is a regular expression that matches one or all of the lines.
    for name in (".*", "ma.", "m.c", "[a-z]*", "mac$", ".", "iphon[e]", "mac\\|iphone", "# mac", "1; # mac"):
        done = both.run("new", "revoke-device", name)
        assert (done.returncode, done.stdout, done.stderr) == (1, "", f"error: no device named '{name}'\n")
        assert (both.pki("new") / "devices.map").read_bytes() == before["new"]
        assert both.pki_listing("new") == listing
    assert both.cli_calls() == []
    # The old script did take them as patterns: this one emptied its list.
    assert both.run("old", "revoke-device", ".*").returncode == 0 and both.map_lines("old") == []
    # A name that is the end of another name removes only its own line.
    done = both.run("new", "revoke-device", "mac")
    assert done.returncode == 0
    assert [line.split("# ")[1] for line in both.map_lines("new")] == ["my-mac", "iphone"]
    assert (both.pki("new") / "devices" / "my-mac.crt").exists()
    assert not (both.pki("new") / "devices" / "mac.crt").exists()


def test_revoke_device_tells_names_apart_that_are_equal_as_numbers(box):
    names = ["7", "007", "7e0", "1000", "1e3", "0x10", "16"]
    for name in names:
        assert box.run("new", "add-device", name).returncode == 0
    for name in ("7", "1e3", "16"):
        assert box.run("new", "revoke-device", name).returncode == 0
        names.remove(name)
        assert [line.split("# ")[1] for line in box.map_lines("new")] == names
        assert not (box.pki("new") / "devices" / f"{name}.crt").exists()
    assert sorted(p.name for p in (box.pki("new") / "devices").glob("*.crt")) == sorted(f"{n}.crt" for n in names)


# --- State files are replaced only by a complete new file -----------------------------------------

GREP_FAILURES = ["devfull", "error", "lying", "empty", "late-error"]


def _leftovers(box: Sandbox, which: str = "new") -> list:
    """Files in the PKI directory other than the ones a finished command leaves there."""
    known = {"access.env", "ca.crt", "ca.key", "ca.srl", "devices", "devices.map", "server.crt", "server.key",
             "state.lock"}
    return sorted(p.name for p in box.pki(which).iterdir() if p.name not in known)


def _three_devices(box: Sandbox) -> bytes:
    for name in ("mac", "iphone", "ipad"):
        assert box.run("new", "add-device", name).returncode == 0
    return (box.pki("new") / "devices.map").read_bytes()


def test_dev_full_really_fails_a_write():
    with open("/dev/full", "w") as full:
        done = subprocess.run([GREP, "-c", ""], stdin=subprocess.DEVNULL, stdout=full, stderr=subprocess.PIPE)
    assert done.returncode == 2 and b"No space left on device" in done.stderr


@pytest.mark.parametrize("failure", GREP_FAILURES)
def test_revoke_device_keeps_the_list_when_the_new_one_is_not_written_completely(box, failure):
    original = _three_devices(box)
    listing = box.pki_listing("new")
    done = box.run("new", "revoke-device", "iphone", PATH=box.broken_grep(), GREP_STUB_MODE=failure)
    assert done.returncode == 1 and done.stdout == ""
    assert done.stderr == (
        f"error: could not rewrite {box.pki('new')}/devices.map; it was left as it was and 'iphone' is NOT revoked\n"
    )
    # Not one byte of the list changed, nothing was moved away, no temporary file stayed.
    assert (box.pki("new") / "devices.map").read_bytes() == original
    assert box.pki_listing("new") == listing and not _leftovers(box)
    assert box.cli_calls() == []
    # With a working grep the same command then does its work.
    assert box.run("new", "revoke-device", "iphone").returncode == 0
    assert [line.split("# ")[1] for line in box.map_lines("new")] == ["mac", "ipad"]


@pytest.mark.parametrize("failure", GREP_FAILURES)
def test_add_app_rollback_keeps_the_list_when_the_new_one_is_not_written_completely(box, failure):
    original = _three_devices(box)
    box.set_role("live")
    done = box.run("new", "add-app", "test1", FAKE_CLI_ADD="fail", PATH=box.broken_grep(), GREP_STUB_MODE=failure)
    assert done.returncode == 1 and "add-app did not finish" in done.stderr
    # Every other device is still on the list, byte for byte; only the line of test1 is extra.
    now = (box.pki("new") / "devices.map").read_bytes()
    assert now.startswith(original) and now[len(original):].endswith(b" 1; # test1\n")
    assert len(now.splitlines()) == 4
    assert not _leftovers(box)
    # The key behind that line is gone, and the owner is told what is left and how to remove it.
    assert not list((box.pki("new") / "devices").glob("test1.*"))
    warnings = [line for line in done.stderr.splitlines() if line.startswith("warning: ")]
    assert warnings == [
        f"warning: could not rewrite {box.pki('new')}/devices.map, so it was left as it was, "
        "with the line of 'test1' still in it.",
        "warning: its key is deleted, so the line lets nobody in; remove it later with 'revoke-device test1'.",
    ]
    assert box.run("new", "revoke-device", "test1").returncode == 0
    assert (box.pki("new") / "devices.map").read_bytes() == original


def test_the_one_writing_grep_is_the_one_the_stub_breaks(box):
    # The four failure tests mean something only if the stub leaves every other grep call alone.
    _three_devices(box)
    path = box.broken_grep()
    assert box.run("new", "list", PATH=path, GREP_STUB_MODE="devfull").returncode == 0
    done = box.run("new", "revoke-device", "nobody", PATH=path, GREP_STUB_MODE="devfull")
    assert done.stderr == "error: no device named 'nobody'\n"


@pytest.mark.parametrize("command", ["add-device", "add-app"])
@pytest.mark.parametrize("failure", ["devfull", "truncated", "late-error", "junk-tail", "swapped-line"])
def test_adding_a_device_keeps_the_list_when_the_new_one_is_not_written_completely(box, command, failure):
    box.set_role("live")
    original = _three_devices(box)
    # cat is used once in these commands with the list as its argument: to copy it into the new file.
    body = 'case "$*" in *devices.map) ;; *) exec "%(cat)s" "$@" ;; esac\n' % {"cat": CAT}
    body += {
        "devfull": 'exec "%(cat)s" "$@" > /dev/full\n',
        "truncated": '"%(cat)s" "$@" | head -n 1\nexit 0\n',
        "late-error": '"%(cat)s" "$@"\nexit 1\n',
        # The right number of lines, but the last one is not the new line: bytes without a line end
        # came after the copy, and the new line was glued to them.
        "junk-tail": '"%(cat)s" "$@"\nprintf junk\nexit 0\n',
        # The same, with a line of the copy missing as well.
        "swapped-line": '"%(cat)s" "$@" | head -n 2\nprintf "junk\\njunk"\nexit 0\n',
    }[failure] % {"cat": CAT}
    done = box.run("new", command, "test1", PATH=box.stub_path("cat", body))
    assert done.returncode == 1 and "could not add 'test1' to" in done.stderr and "left as it was" in done.stderr
    assert (box.pki("new") / "devices.map").read_bytes() == original
    assert not _leftovers(box)
    assert box.ring_calls() == ([LIST] if command == "add-app" else [])
    if command == "add-app":
        assert not list((box.pki("new") / "devices").glob("test1.*")) and box.tmp_entries() == []
        assert "warning" not in done.stderr


def test_a_failing_flush_to_disk_keeps_every_state_file(box):
    original = _three_devices(box)
    settings = (box.pki("new") / "access.env").read_bytes()
    path = box.stub_path("sync", "exit 1\n")
    for args in (("revoke-device", "mac"), ("add-device", "watch"), ("init", HOST, "47444")):
        done = box.run("new", *args, PATH=path)
        assert done.returncode == 1 and "left as it was" in done.stderr, args
        assert (box.pki("new") / "devices.map").read_bytes() == original
        assert (box.pki("new") / "access.env").read_bytes() == settings
        assert not _leftovers(box)
    assert box.run("new", "init", HOST, "47444").returncode == 0
    assert (box.pki("new") / "access.env").read_text() == f"HOST={HOST}\nPORT=47444\nBACKEND_PORT=27419\n"


@pytest.mark.parametrize("value", ["1; touch PWNED", "$(touch PWNED)", "27419\nBASH_ENV=x", "0", "65536", "abc"])
def test_init_refuses_a_backend_port_that_is_not_a_port(tmp_path, value):
    # The first init takes BACKEND_PORT from the environment and writes it into access.env, which
    # every later command sources, install (as root) among them.
    fresh = Sandbox(tmp_path)
    fresh.add_tree("new", SCRIPT.read_bytes(), TEMPLATE.read_bytes())
    done = fresh.run("new", "init", HOST, PORT, BACKEND_PORT=value)
    assert done.returncode == 1 and done.stderr.startswith("error: invalid BACKEND_PORT: ")
    assert not (fresh.pki("new") / "access.env").exists()
    listed = fresh.run("new", "list")
    assert listed.returncode == 1 and "run 'oura-access.sh init <hostname>' first" in listed.stderr
    assert not (fresh.root / "PWNED").exists()
    ok = fresh.run("new", "init", HOST, PORT, BACKEND_PORT="47419")
    assert ok.returncode == 0
    assert (fresh.pki("new") / "access.env").read_text() == f"HOST={HOST}\nPORT={PORT}\nBACKEND_PORT=47419\n"


# --- The address: init takes only what the ring command takes ------------------------------------

LABEL63 = "a" * 63
ADDRESSES = [
    # Accepted by both.
    ("oura.example.test", "47443"), ("Oura.Example.TEST", "47443"), ("x", "1"), ("a-b.c-d", "65535"),
    ("1e3", "443"), ("7.example", "443"), ("xn--bcher-kva.example", "443"), (LABEL63 + ".test", "443"),
    (".".join([LABEL63] * 3 + ["b" * 61]), "443"),                      # 253 characters
    ("1.2.3.4", "443"), ("0.0.0.0", "443"), ("255.255.255.255", "443"), ("10.0.0.1", "8"),
    # What `ring add-device --url` was made to refuse (WP2k review 6), and neighbours.
    ("a..b", "443"), (".a.b", "443"), ("a.b.", "443"), ("-a.b", "443"), ("a-.b", "443"), ("a.-b", "443"),
    ("a.b-", "443"), ("a_b.example", "443"), ("a\\b.example", "443"), ("a b", "443"), ("a/b", "443"),
    ("a@b", "443"), ("a:1", "443"), ("ä.example", "443"), ("a" * 64 + ".test", "443"),
    (".".join([LABEL63] * 3 + ["b" * 62]), "443"),                      # 254 characters
    ("1.2.3", "443"), ("1.2.3.4.5", "443"), ("01.2.3.4", "443"), ("1.2.3.04", "443"), ("256.1.1.1", "443"),
    ("1.2.3.4.", "443"), ("...", "443"), ("123", "443"), ("::1", "443"), ("[::1]", "443"),
    ("fe80::1%eth0", "443"), ("[fe80::1%25eth0]", "443"),
    ("oura.example.test", "0"), ("oura.example.test", "08443"), ("oura.example.test", "00443"),
    ("oura.example.test", "65536"), ("oura.example.test", "99999"), ("oura.example.test", "123456"),
    ("oura.example.test", "+443"), ("oura.example.test", "443 "), ("oura.example.test", "4e3"),
    ("oura.example.test", "٤٤٣"),
]

# Asks the backend's own --url check (the function `ring add-device` calls first, before it makes
# anything) about every address at once.
URL_CHECK = r"""
import json, sys
from backend.src.cli import _BundleError, _base_url
verdicts = []
for url in json.load(sys.stdin):
    try:
        _base_url(url)
        verdicts.append(True)
    except _BundleError:
        verdicts.append(False)
print(json.dumps(verdicts))
"""


def _cli_accepts(box: Sandbox, urls: list) -> list:
    done = subprocess.run(
        [sys.executable, "-c", URL_CHECK], input=json.dumps(urls), capture_output=True, text=True, timeout=120,
        env={"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(box.home), "LC_ALL": "C",
             "CRACKED_OURA_DATA_DIR": str(box.data), "PYTHONPATH": str(REPO), "PYTHONDONTWRITEBYTECODE": "1"},
        cwd=str(REPO),
    )
    assert done.returncode == 0, done.stderr
    return json.loads(done.stdout)


@pytest.mark.parametrize("locale", ["C", "C.UTF-8"])
def test_init_never_takes_an_address_the_ring_command_refuses(tmp_path, locale):
    fresh = Sandbox(tmp_path)
    fresh.add_tree("new", SCRIPT.read_bytes(), TEMPLATE.read_bytes())
    cli = _cli_accepts(fresh, [f"https://{host}:{port}" for host, port in ADDRESSES])
    # An openssl that makes nothing: only init's checks and the two state files matter here.
    no_openssl = fresh.stubbin / "openssl-that-makes-nothing"
    no_openssl.write_text("#!/bin/sh\nexit 0\n")
    no_openssl.chmod(0o755)
    script = []
    for i, (host, port) in enumerate(ADDRESSES):
        pki = tmp_path / f"pki-{i}"
        done = fresh.run("new", "init", host, port, OPENSSL=str(no_openssl), CRACKED_OURA_PKI_DIR=str(pki),
                         LC_ALL=locale)
        if done.returncode == 0:
            assert (pki / "access.env").read_text() == f"HOST={host.lower()}\nPORT={port}\nBACKEND_PORT=27419\n"
        else:
            assert done.returncode == 1 and not (pki / "access.env").exists()
            assert done.stderr in (f"error: invalid hostname: {host}\n", f"error: invalid port: {port}\n",
                                   _ip_refused(host))
        script.append(done.returncode == 0)
    # Nothing init takes is refused by the ring command.
    assert [a for a, mine, theirs in zip(ADDRESSES, script, cli) if mine and not theirs] == []
    # Nor does init refuse more than it has to: only the IP addresses, which this site cannot serve
    # (test_init_refuses_an_ip_address).
    assert [a for a, mine, theirs in zip(ADDRESSES, script, cli) if theirs and not mine] == [
        ("1.2.3.4", "443"), ("0.0.0.0", "443"), ("255.255.255.255", "443"), ("10.0.0.1", "8"), ("[::1]", "443")]
    assert sum(script) == 9


_IP_WHY = ("which the app can never reach: nginx serves this site only by its name, and the certificates name only "
           "DNS names")


def _ip_refused(host: str) -> str:
    return f"error: {host} is an IP address, {_IP_WHY}; use a DNS name (see docs/setup.md step 2.1)\n"


@pytest.mark.parametrize("host", ["1.2.3.4", "192.168.1.20", "0.0.0.0", "::1", "[::1]", "2001:db8::7",
                                  "[fe80::1%25eth0]", "::ffff:1.2.3.4"])
def test_init_refuses_an_ip_address(tmp_path, host):
    """
    Heavy audit critic-fu-nginx-e2e-and-ipv4-host-1: nginx picks the site by the name the client sends (SNI), which
    no client sends for an address, so the default server rejects the handshake; and the CA's name constraint and
    the server certificate name only DNS:<host>. init says so before it makes anything.
    """
    fresh = Sandbox(tmp_path)
    fresh.add_tree("new", SCRIPT.read_bytes(), TEMPLATE.read_bytes())
    done = fresh.run("new", "init", host, PORT)
    assert (done.returncode, done.stdout, done.stderr) == (1, "", _ip_refused(host))
    assert not fresh.pki("new").exists()


@pytest.mark.parametrize("host", ["1.2.3.4", "10.0.0.1"])
def test_every_command_refuses_an_ip_address_an_older_init_wrote(box, host):
    """
    The init of the script as it was took a dotted IPv4 address. Every command that reads access.env refuses it,
    install (as root) and add-app among them, and nothing is made; init with a DNS name in the same directory too,
    since the CA is limited to the address.
    """
    box.set_role("live")
    assert box.run("new", "add-device", "mac").returncode == 0
    env = box.pki("new") / "access.env"
    env.write_text(f"HOST={host}\n{_REST}")
    before = _state(box)
    refused = (f"error: {env} line 1: HOST {host} is an IP address, {_IP_WHY}; run init with a DNS name and a new "
               "CRACKED_OURA_PKI_DIR (see docs/setup.md step 2.1); refusing to use it\n")
    for args, extra in ((("add-app", "test1"), {}), (("init", HOST), {}), (("add-device", "ipad"), {}),
                        (("revoke-device", "mac"), {}), (("list",), {}),
                        (("render", "1", "/x"), {}), (("install",), {"PATH": box.fake_root()})):
        done = box.run("new", *args, **extra)
        assert (done.returncode, done.stdout, done.stderr) == (1, "", refused), args
    assert box.run("new", "init", host).stderr == _ip_refused(host)
    assert _state(box) == before and box.cli_calls() == [] and not box.has_tokens()
    assert not (box.root / "root-commands.log").exists()


@pytest.mark.parametrize("host,port", [("a..b", PORT), ("a" * 64 + ".example", PORT)])
def test_add_app_refuses_an_address_an_older_init_wrote(box, host, port):
    # The init of the script as it was took these; the ring command refuses them. add-app says so
    # before it makes anything, instead of after the certificate. (A port with leading zeros is read as
    # decimal since WP-O item 20: test_a_port_with_leading_zeros_is_read_as_decimal.)
    box.set_role("live")
    (box.pki("new") / "access.env").write_text(f"HOST={host}\nPORT={port}\nBACKEND_PORT=27419\n")
    before = _state(box)
    done = box.run("new", "add-app", "test1")
    assert (done.returncode, done.stdout) == (1, "")
    assert done.stderr == (
        f"error: the address in {box.pki('new')}/access.env (https://{host}:{port}) is not one the app can use; "
        "run 'oura-access.sh init <hostname> [port]' again with a valid one\n"
    )
    assert _state(box) == before and box.cli_calls() == [] and not box.has_tokens()


# --- Paths with shell characters ------------------------------------------------------------------

ODD = "it's a; touch PWNED; 'dir"


def test_add_app_and_revoke_hints_quote_their_paths(tmp_path, initialised):
    odd = Sandbox(tmp_path)
    odd.add_tree(ODD, SCRIPT.read_bytes(), TEMPLATE.read_bytes())
    shutil.copytree(initialised, odd.pki(ODD), symlinks=True)
    odd.set_role("live", ODD)
    tmpdir = odd.root / f"{ODD} tmp"
    tmpdir.mkdir()
    done = odd.run(ODD, "add-app", "test1", TMPDIR=str(tmpdir))
    assert done.returncode == 0, done.stderr
    bundle_dir = next(tmpdir.iterdir())
    hint = next(line for line in done.stdout.splitlines() if line.startswith("Delete the bundle"))
    command = hint.split(": ", 1)[1]
    # Pasted into a shell, the hint is `rm -r` with the one directory as its one argument.
    assert shlex.split(command) == ["rm", "-r", str(bundle_dir)]
    echoed = subprocess.run(
        [BASH, "-c", f"rm() {{ printf '%s\\n' \"$@\"; }}; {command}"],
        capture_output=True, text=True, cwd=str(odd.root),
    )
    assert echoed.stdout.splitlines() == ["-r", str(bundle_dir)] and echoed.stderr == ""

    assert odd.run(ODD, "add-device", "mac").returncode == 0
    done = odd.run(ODD, "revoke-device", "mac", FAKE_CLI_MODE="fail")
    assert done.returncode == 0
    line = done.stderr.splitlines()[1]
    hint = line[line.index("(cd "):]
    assert hint.startswith("(cd ") and hint.endswith(")")
    assert shlex.split(hint[1:-1]) == [
        "cd", str(odd.tree(ODD)), "&&", "backend/venv/bin/python", "-m", "backend.src.cli", "ring", "revoke-device",
        "mac",
    ]
    assert not (odd.root / "PWNED").exists() and not (odd.tree(ODD) / "PWNED").exists()


@pytest.mark.parametrize("relative", ["CRACKED_OURA_PKI_DIR", "TMPDIR"])
def test_add_app_works_with_a_relative_pki_directory_or_tmpdir(box, relative):
    # The ring command runs from the repository root, so every path it is given has to be absolute
    # however the owner wrote it.
    box.set_role("live")
    done = box.run("new", "add-app", "test1", **{relative: os.path.relpath(box.env("new")[relative], box.root)})
    assert done.returncode == 0, done.stderr
    devices = box.pki("new") / "devices"
    bundle = box.tmp / box.tmp_entries()[0] / "test1.ouraring"
    add = box.cli_calls()[-1]["argv"]
    assert add[3:5] == ["add-device", "test1"]
    for flag, path in (("--p12", devices / "test1.p12"), ("--ca", box.pki("new") / "ca.crt"), ("--bundle-out", bundle)):
        assert add[add.index(flag) + 1] == str(path)
    assert json.loads(bundle.read_text())["name"] == "test1"
    assert str(bundle) in done.stdout and str(devices / "test1.password") in done.stdout


# --- install: only its temporary file, with every system command replaced by a recorder -----------

@pytest.mark.parametrize("fail_on", ["", "1", "4", "5"])
def test_install_removes_its_temporary_file_on_every_exit(box, fail_on):
    assert box.run("new", "add-device", "mac").returncode == 0
    path = box.fake_root()
    done = box.run("new", "install", PATH=path, STUB_FAIL_ON=fail_on)
    log = (box.root / "root-commands.log").read_text().splitlines()
    if fail_on:
        assert done.returncode != 0 and len(log) == int(fail_on)
    else:
        assert done.returncode == 0, done.stderr
        assert [line.split()[0] for line in log] == ["install"] * 4 + ["ln", "nginx", "systemctl", "ufw"]
        assert log[5] == "nginx -t" and log[6] == "systemctl reload nginx"
    # The first three calls copy into the sandbox nginx directory; none of them was the real command.
    assert str(box.nginx_dir) in log[0]
    assert box.tmp_entries() == []


def test_install_does_not_run_text_from_the_temporary_directory_name(box):
    # install runs as root: a quote in TMPDIR must stay part of a file name.
    assert box.run("new", "add-device", "mac").returncode == 0
    tmpdir = box.root / ODD
    tmpdir.mkdir()
    path = box.fake_root()
    for fail_on in ("", "4", "5"):
        (box.root / "root-commands.log").unlink(missing_ok=True)
        done = box.run("new", "install", PATH=path, TMPDIR=str(tmpdir), STUB_FAIL_ON=fail_on)
        assert (done.returncode == 0) == (fail_on == ""), done.stderr
        assert "unexpected EOF" not in done.stderr and "syntax error" not in done.stderr
        # The temporary file was made in that directory (the fourth call installs it) and is gone.
        log = (box.root / "root-commands.log").read_text().splitlines()
        assert f"{tmpdir}/tmp." in log[3]
        assert list(tmpdir.iterdir()) == []
        assert not (box.root / "PWNED").exists() and not (box.tree("new") / "PWNED").exists()


_REST = f"PORT={PORT}\nBACKEND_PORT=27419\n"
_NOT_A_HOST = "line 1: HOST is not a hostname (letters, digits, '.' and '-')"
_NOT_A_LINE = "line 4 is not KEY=VALUE"


def _not_a_setting(key: str) -> str:
    return f"line 4 sets {key}, which is not HOST, PORT or BACKEND_PORT"


@pytest.mark.parametrize("settings, message", [
    (f"HOST=$(touch PWNED)\n{_REST}", _NOT_A_HOST),
    (f"HOST=`touch PWNED`\n{_REST}", _NOT_A_HOST),
    (f"HOST={HOST};access_log PWNED\n{_REST}", _NOT_A_HOST),
    (f'HOST="{HOST}"\n{_REST}', _NOT_A_HOST),
    (f"HOST={HOST}\n{_REST}}} server {{ access_log PWNED; }}\n", _NOT_A_LINE),
    (f"HOST={HOST}\n{_REST}EVIL=1\n", _not_a_setting("EVIL")),
    *[(f"HOST={HOST}\n{_REST}{key}=/tmp/PWNED\n", _not_a_setting(key))
      for key in ("NGINX_CONF_DIR", "NGINX_SITE", "TEMPLATE", "OPENSSL", "PKI_DIR")],
    (f"HOST={HOST}\nPORT={PORT}x\nBACKEND_PORT=27419\n", "line 2: PORT is not a port number from 1 to 65535"),
    (f"HOST={HOST}\nPORT=70000\nBACKEND_PORT=27419\n", "line 2: PORT is not a port number from 1 to 65535"),
    (f"HOST={HOST}\nPORT={PORT}\nBACKEND_PORT=\n", "line 3: BACKEND_PORT is not a port number from 1 to 65535"),
    (f"HOST={HOST}\nPORT={PORT}\n", "has no BACKEND_PORT line"),
    (f"HOST={HOST}\nHOST=other.example.test\n{_REST}", "has HOST twice"),
], ids=["command-substitution", "backticks", "semicolon-directive", "quotes", "newline-directive", "unknown-key",
        "nginx-conf-dir", "nginx-site", "template", "openssl", "pki-dir", "port-not-a-number", "port-too-big",
        "empty-backend-port", "missing-key", "key-twice"])
def test_install_refuses_an_access_env_it_would_not_have_written(box, settings, message):
    """
    WP-O item 16: access.env was sourced, by `sudo … install` too, and pki/ can be written by the uid that runs
    the backend. It is read as data now: only HOST, PORT and BACKEND_PORT, once each, with values that can hold
    neither shell code nor nginx syntax; any other key (a path or tool of the script's) is refused by name. Every
    command reads it so (render here, and `sudo list` as well); the original file installs as before.
    """
    assert box.run("new", "add-device", "mac").returncode == 0
    env = box.pki("new") / "access.env"
    good = env.read_text()
    env.write_text(settings)
    root = box.fake_root()
    for done in (box.run("new", "install", PATH=root), box.run("new", "list", PATH=root),
                 box.run("new", "render", "1", "/x")):
        assert (done.returncode, done.stdout) == (1, "")
        assert done.stderr == f"error: {env} {message}; refusing to use it\n"
    # Nothing was installed, nothing was left in TMPDIR, and nothing in the file ran.
    assert not (box.root / "root-commands.log").exists() and box.tmp_entries() == []
    assert not (box.root / "PWNED").exists() and not (box.tree("new") / "PWNED").exists()
    env.write_text(good)
    assert box.run("new", "install", PATH=root).returncode == 0


_FP = "0123456789abcdef0123456789abcdef01234567"


@pytest.mark.parametrize("line", ["include /etc/passwd;", "}", f"{_FP} 1; access_log PWNED; # mac",
                                  "} server { listen 1; access_log PWNED; }", f"{_FP.upper()} 1; # mac",
                                  "# a note\twith a tab"],
                         ids=["include", "stray-brace", "semicolon", "server-block", "uppercase", "control-character"])
def test_install_refuses_a_device_list_with_a_line_it_would_not_have_written(box, line):
    """
    WP-O item 16: nginx includes devices.map inside its `map` block, read as root, so a line in it could be any
    directive. install takes only the lines add-device and add-app write, comments and blank lines, names the
    first other line, and installs the copy it checked.
    """
    assert box.run("new", "add-device", "mac").returncode == 0
    devices = box.pki("new") / "devices.map"
    good = devices.read_text()
    devices.write_text(good + line + "\n")
    root = box.fake_root()
    done = box.run("new", "install", PATH=root)
    assert (done.returncode, done.stdout) == (1, "")
    assert done.stderr == (f"error: {devices} line 2 is not '<fingerprint> 1; # <name>', a comment or blank; "
                           "refusing to install it\n")
    assert not (box.root / "root-commands.log").exists() and box.tmp_entries() == []


def test_install_takes_the_lines_add_device_writes_with_comments_and_blank_lines(box):
    for name in ("mac", "iphone-2"):
        assert box.run("new", "add-device", name).returncode == 0
    devices = box.pki("new") / "devices.map"
    devices.write_text("# devices\n\n" + devices.read_text() + "   \n\t# revoked: ipad\n")
    done = box.run("new", "install", PATH=box.fake_root())
    assert done.returncode == 0, done.stderr
    # Every file root takes from pki/ is installed from the copy it read once into its own directory.
    log = (box.root / "root-commands.log").read_text().splitlines()
    copies = log[1].split()[-4:-1] + log[2].split()[-2:-1]
    for copy, name in zip(copies, ("ca.crt", "server.crt", "devices.map", "server.key")):
        assert re.fullmatch(re.escape(f"{box.tmp}/tmp.") + r"\w+/" + re.escape(name), copy), copy


@pytest.mark.parametrize("name", ["ca.crt", "server.crt", "server.key", "devices.map"])
def test_install_refuses_a_pki_file_that_is_a_symbolic_link(box, name):
    # WP-O item 16: root reads these four files at install; a link could point them anywhere.
    assert box.run("new", "add-device", "mac").returncode == 0
    path = box.pki("new") / name
    real = box.root / f"real-{name}"
    path.rename(real)
    path.symlink_to(real)
    root = box.fake_root()
    done = box.run("new", "install", PATH=root)
    assert (done.returncode, done.stdout) == (1, "")
    assert done.stderr == f"error: {path} is a symbolic link or not a regular file; refusing to install it\n"
    assert not (box.root / "root-commands.log").exists() and box.tmp_entries() == []
    path.unlink()
    real.rename(path)
    assert box.run("new", "install", PATH=root).returncode == 0


READ_MAX = 1 << 20   # the script's READ_MAX


def _bounded(box: Sandbox, *args: str, **extra: str) -> subprocess.CompletedProcess:
    """box.run, failing instead of hanging: after 20 seconds the script and everything it started are killed."""
    proc = subprocess.Popen([BASH, str(box.script("new")), *args], env=box.env("new", **extra), cwd=str(box.root),
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                            start_new_session=True)
    try:
        out, err = proc.communicate(timeout=20)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.communicate()
        pytest.fail(f"oura-access.sh {' '.join(args)} hung")
    return subprocess.CompletedProcess(proc.args, proc.returncode, out, err)


def _make(path: Path, kind: str, good: bytes) -> None:
    path.unlink()
    if kind == "link-to-dev-zero":
        path.symlink_to("/dev/zero")
    elif kind == "link-to-a-good-copy":
        (path.parent / "good-copy").write_bytes(good)
        path.symlink_to(path.parent / "good-copy")
    elif kind == "fifo":
        os.mkfifo(path)
    else:  # over READ_MAX, though it would be read
        path.write_bytes(good + b"#" * (READ_MAX + 1 - len(good)) + b"\n")


@pytest.mark.parametrize("name", ["ca.crt", "server.crt", "server.key", "devices.map"])
@pytest.mark.parametrize("kind", ["link-to-dev-zero", "fifo", "over-1-MiB"])
def test_install_reads_no_pki_file_without_bound(box, name, kind):
    """
    WP-O item 19: a pki/ file swapped for a link to /dev/zero or a FIFO must not make root's install write without
    end or wait for ever. Each one is checked, then read once, capped and not through a link (read_capped); more
    than READ_MAX bytes is refused.
    """
    assert box.run("new", "add-device", "mac").returncode == 0
    path = box.pki("new") / name
    _make(path, kind, path.read_bytes())
    done = _bounded(box, "install", PATH=box.fake_root())
    why = "is over 1 MiB" if kind == "over-1-MiB" else "is a symbolic link or not a regular file"
    assert (done.returncode, done.stdout) == (1, "")
    assert done.stderr.splitlines()[-1] == f"error: {path} {why}; refusing to install it"
    assert not (box.root / "root-commands.log").exists() and box.tmp_entries() == []


@pytest.mark.parametrize("kind", ["link-to-dev-zero", "link-to-a-good-copy", "fifo", "over-1-MiB"])
def test_no_command_reads_access_env_without_bound(box, kind):
    """
    WP-O item 19: every command reads access.env once, capped, not through a link and without waiting for a FIFO's
    writer (read_capped): a link is refused, even to a good copy; a FIFO with no writer reads as empty.
    """
    assert box.run("new", "add-device", "mac").returncode == 0
    env = box.pki("new") / "access.env"
    _make(env, kind, env.read_bytes())
    why = {"fifo": "has no HOST line",
           "over-1-MiB": "is over 1 MiB"}.get(kind, "could not be read, or is a symbolic link")
    root = box.fake_root()
    for args, extra in ((("install",), {"PATH": root}), (("list",), {"PATH": root}), (("render", "1", "/x"), {})):
        done = _bounded(box, *args, **extra)
        assert (done.returncode, done.stdout, done.stderr) == (1, "", f"error: {env} {why}; refusing to use it\n")
    assert not (box.root / "root-commands.log").exists() and box.tmp_entries() == []


def test_access_env_is_checked_in_the_c_locale(box):
    """
    WP-O item 19: in en_US.UTF-8, bash's [A-Za-z] matches ä, so without read_settings' LC_ALL=C a HOST no hostname
    has would pass.
    """
    probe = subprocess.run([BASH, "-c", "[[ ä =~ ^[A-Za-z]$ ]]"], env={"LC_ALL": "en_US.UTF-8"}, capture_output=True)
    if probe.returncode != 0:
        pytest.skip("this test needs a locale in which bash's [A-Za-z] matches ä, and en_US.UTF-8 is not one here")
    env = box.pki("new") / "access.env"
    assert box.run("new", "add-device", "mac").returncode == 0
    env.write_text(f"HOST=exämple.com\n{_REST}", encoding="utf-8")
    for args, extra in ((("install",), {"PATH": box.fake_root()}), (("list",), {}), (("render", "1", "/x"), {})):
        done = box.run("new", *args, LC_ALL="en_US.UTF-8", **extra)
        assert (done.returncode, done.stdout) == (1, "")
        assert done.stderr == f"error: {env} {_NOT_A_HOST}; refusing to use it\n"


def test_access_env_takes_a_host_of_at_most_253_characters(box):
    env = box.pki("new") / "access.env"
    for host in (".".join([LABEL63] * 3 + ["b" * 61]), ".".join([LABEL63] * 3 + ["b" * 62])):
        env.write_text(f"HOST={host}\n{_REST}")
        done = box.run("new", "list")
        if len(host) == 253:
            assert done.returncode == 0 and done.stdout.startswith(f"Address: https://{host}:{PORT} "), done.stderr
        else:
            assert (done.returncode, done.stdout) == (1, "")
            assert done.stderr == f"error: {env} line 1: HOST is longer than 253 characters; refusing to use it\n"


@pytest.mark.parametrize("port, backend, decimal, backend_decimal", [("012470", "027419", "12470", "27419"),
                                                                     ("08", "09", "8", "9")])
def test_a_port_with_leading_zeros_is_read_as_decimal(box, tmp_path, port, backend, decimal, backend_decimal):
    """
    WP-O item 20: read_settings took PORT=012470 as written, and ufw hands that to iptables, which reads it as
    octal: 5432 was opened. Read as decimal once (08 and 09 too, which are no octal number), nginx, ufw, add-app,
    every printed line and the access.env init writes back get the decimal port; so does a first init's
    BACKEND_PORT from the environment.
    """
    assert box.run("new", "add-device", "mac").returncode == 0
    box.set_role("live")
    env = box.pki("new") / "access.env"
    env.write_text(f"HOST={HOST}\nPORT={port}\nBACKEND_PORT={backend}\n")
    log = box.root / "root-commands.log"
    box.fake_root(copying=True)
    root = box.stub_path("ufw", f'echo "ufw $*" >> "{log}"\nif [ "$1" = status ]; then echo "Status: active"; fi\n')
    done = box.run("new", "install", PATH=root)
    assert done.returncode == 0, done.stderr
    assert f"ufw allow {decimal}/tcp comment Cracked Oura (client certificate required)" in log.read_text().splitlines()
    site = (box.nginx_etc / "sites-available" / "cracked-oura").read_text()
    assert site.count(f"listen {decimal} ssl") == 2 and f"proxy_pass http://127.0.0.1:{backend_decimal};" in site
    assert f"Writing {box.nginx_etc}/sites-available/cracked-oura (port {decimal})...\n" in done.stdout
    assert f"Allowing TCP {decimal} through ufw...\n" in done.stdout
    assert f"open https://{HOST}:{decimal} on a device" in done.stdout
    listed = box.run("new", "list")
    assert listed.stdout.startswith(f"Address: https://{HOST}:{decimal}  (backend 127.0.0.1:{backend_decimal})\n")
    assert box.run("new", "add-app", "test1").returncode == 0
    urls = [c["argv"][c["argv"].index("--url") + 1] for c in box.cli_calls() if "--url" in c["argv"]]
    assert urls == [f"https://{HOST}:{decimal}"]
    assert box.run("new", "init", HOST).returncode == 0
    assert env.read_text() == f"HOST={HOST}\nPORT={decimal}\nBACKEND_PORT={backend_decimal}\n"
    box.stub_path("openssl-that-makes-nothing", "exit 0\n")
    fresh = tmp_path / "fresh-pki"
    first = box.run("new", "init", HOST, PORT, BACKEND_PORT=backend, CRACKED_OURA_PKI_DIR=str(fresh),
                    OPENSSL=str(box.stubbin / "openssl-that-makes-nothing"))
    assert first.returncode == 0, first.stderr
    assert (fresh / "access.env").read_text() == f"HOST={HOST}\nPORT={PORT}\nBACKEND_PORT={backend_decimal}\n"


def test_install_refuses_a_pki_directory_root_owns(box):
    # WP-O item 20: init runs only as the owner, so a pki/ that root owns (here /, also through a link) is not one
    # it made; root reads nothing from it.
    assert os.stat("/").st_uid == 0
    (box.root / "to-root").symlink_to("/")
    root = box.fake_root()
    for pki in ("/", str(box.root / "to-root")):
        done = box.run("new", "install", PATH=root, CRACKED_OURA_PKI_DIR=pki)
        assert (done.returncode, done.stdout) == (1, "")
        assert done.stderr == f"error: {pki} is owned by root; refusing to install from it\n"
    assert not (box.root / "root-commands.log").exists() and box.tmp_entries() == []


def test_install_reads_every_pki_file_in_the_directory_it_entered(box):
    """
    WP-O item 20: nofollow guards only a file's own name. install enters pki/ once and reads every file by its name
    there, so pki/ swapped for a link to another directory after that (here right after the owner check) changes
    nothing it reads: not the four files it installs, and not access.env.
    """
    assert box.run("new", "add-device", "mac").returncode == 0
    pki, other, mark = box.pki("new"), box.root / "other", box.root / "swapped"
    names = ("ca.crt", "server.crt", "server.key", "devices.map")
    good = {name: (pki / name).read_bytes() for name in names}
    shutil.copytree(pki, other)
    for name in names:
        (other / name).write_text(f"# not the {name} install entered pki/ for\n")
    (other / "access.env").write_text(f"HOST={HOST}\nPORT=1\nBACKEND_PORT=27419\n")
    box.fake_root(copying=True)
    root = box.stub_path("stat", f'if [ "$2" = %u ] && [ ! -e "{mark}" ]; then : > "{mark}"; '
                                 f'mv "{pki}" "{pki}.entered" && ln -s "{other}" "{pki}"; fi\n'
                                 f'exec "{shutil.which("stat")}" "$@"\n')
    done = box.run("new", "install", PATH=root)
    assert done.returncode == 0, done.stderr
    assert mark.exists() and pki.resolve() == other
    assert {name: (box.nginx_dir / name).read_bytes() for name in names} == good
    assert f"listen {PORT} ssl;" in (box.nginx_etc / "sites-available" / "cracked-oura").read_text()


def test_install_checks_the_device_list_it_copied_not_the_one_in_pki(box):
    """
    WP-O item 20: the line check reads root's copy. Here devices.map has a bad line when it is copied and the good
    list again right after (a dd that rewrites it): install refuses. A check of the file in pki/ would pass, and
    the copy with the bad line would be installed.
    """
    assert box.run("new", "add-device", "mac").returncode == 0
    devices, good = box.pki("new") / "devices.map", box.root / "good-devices.map"
    good.write_bytes(devices.read_bytes())
    devices.write_text(good.read_text() + "} server { listen 1; access_log PWNED; }\n")
    box.fake_root()
    root = box.stub_path("dd", f'"{shutil.which("dd")}" "$@"; rc=$?\n'
                               f'if [ "$1" = if=devices.map ]; then cp "{good}" "{devices}"; fi\nexit $rc\n')
    done = box.run("new", "install", PATH=root)
    assert (done.returncode, done.stdout) == (1, "")
    assert done.stderr == (f"error: {devices} line 2 is not '<fingerprint> 1; # <name>', a comment or blank; "
                           "refusing to install it\n")
    assert devices.read_bytes() == good.read_bytes()                        # the dd did rewrite it
    assert not (box.root / "root-commands.log").exists() and box.tmp_entries() == []


def _nginx_files(box: Sandbox) -> dict:
    """Path -> (mode, bytes or link target, modification time) for what install writes in nginx, and its directory."""
    paths = [box.nginx_dir, *sorted(box.nginx_dir.glob("*")), box.nginx_etc / "sites-available" / "cracked-oura",
             box.nginx_etc / "sites-enabled" / "cracked-oura"]
    return {str(path): (stat.S_IMODE(st.st_mode),
                        os.readlink(path) if path.is_symlink() else path.read_bytes() if path.is_file() else None,
                        st.st_mtime_ns if stat.S_ISREG(st.st_mode) else None)
            for path in paths if os.path.lexists(path) for st in [path.lstat()]}


_PUT_BACK = "The nginx files are back as they were before this install; nginx was not reloaded.\n"
_PUT_BACK_IN_RELOAD = ("The nginx files are back as they were before this install, but nginx may already have loaded "
                       "the new ones: run 'sudo nginx -t && sudo systemctl reload nginx' to load these.\n")
# The call that fails (STUB_FAIL_ON): the first write, the link, nginx -t, the reload.
_FAILURES = {"1": ("install", _PUT_BACK), "5": ("ln", _PUT_BACK),
             "6": ("nginx", "error: nginx -t refused the new configuration\n" + _PUT_BACK),
             "7": ("systemctl", _PUT_BACK_IN_RELOAD)}
_CALLS = ["install"] * 4 + ["ln", "nginx", "systemctl"]


@pytest.mark.parametrize("fail_on", list(_FAILURES), ids=[call for call, _ in _FAILURES.values()])
def test_install_puts_the_nginx_files_back_when_it_fails(box, fail_on):
    """
    WP-O item 20: install writes the live files before `nginx -t` can test them. On any failure from the first
    write until nginx has reloaded, they are put back exactly: a configuration nginx refuses would stop every site at
    its next start.
    """
    assert box.run("new", "add-device", "mac").returncode == 0
    root = box.fake_root(copying=True)
    assert box.run("new", "install", PATH=root).returncode == 0
    before = _nginx_files(box)
    assert len(before) == 7                                   # the directory, four files, the site and its link
    assert box.run("new", "add-device", "ipad").returncode == 0      # so the second install changes devices.map
    log = box.root / "root-commands.log"
    log.unlink()
    done = box.run("new", "install", PATH=root, STUB_FAIL_ON=fail_on)
    assert (done.returncode, done.stderr) == (1, _FAILURES[fail_on][1])
    assert [line.split()[0] for line in log.read_text().splitlines()] == _CALLS[:int(fail_on)]
    assert _nginx_files(box) == before and box.tmp_entries() == []


@pytest.mark.parametrize("fail_on", list(_FAILURES), ids=[call for call, _ in _FAILURES.values()])
def test_a_first_install_that_fails_leaves_nothing_in_nginx(box, fail_on):
    assert box.run("new", "add-device", "mac").returncode == 0
    done = box.run("new", "install", PATH=box.fake_root(copying=True), STUB_FAIL_ON=fail_on)
    assert (done.returncode, done.stderr) == (1, _FAILURES[fail_on][1])
    assert len((box.root / "root-commands.log").read_text().splitlines()) == int(fail_on)
    assert _nginx_files(box) == {} and box.tmp_entries() == []


def _second_install_stopped(box: Sandbox, sig: int, during: str, **extra: str) -> tuple:
    """
    After a good install and a new device, a second install with `during` (nginx or systemctl) waiting, and `sig`
    sent to its process group once that call has begun. Returns (the files before, exit status, stderr).
    """
    assert box.run("new", "add-device", "mac").returncode == 0
    root = box.fake_root(copying=True)
    assert box.run("new", "install", PATH=root).returncode == 0
    before = _nginx_files(box)
    assert box.run("new", "add-device", "ipad").returncode == 0      # so the second install changes devices.map
    log = box.root / "root-commands.log"
    log.unlink()
    box.stub_path(during, f'echo "{during} $*" >> "{log}"\nexec sleep 30\n')
    proc = subprocess.Popen([BASH, str(box.script("new")), "install"], env=box.env("new", PATH=root, **extra),
                            cwd=str(box.root), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True, start_new_session=True, preexec_fn=_default_signals)
    try:
        deadline = time.monotonic() + 30
        while not (log.exists() and any(line.startswith(during) for line in log.read_text().splitlines())):
            assert proc.poll() is None and time.monotonic() < deadline, proc.communicate()
            time.sleep(0.05)
        os.killpg(proc.pid, sig)
        _, err = proc.communicate(timeout=30)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.communicate()
        pytest.fail("install did not end after the signal")
    return before, proc.returncode, err


@pytest.mark.parametrize("sig", [signal.SIGINT, signal.SIGTERM, signal.SIGHUP], ids=["INT", "TERM", "HUP"])
@pytest.mark.parametrize("during", ["nginx", "systemctl"])
def test_install_puts_the_nginx_files_back_when_a_signal_stops_it(box, sig, during):
    """
    WP-O item 21: a signal to the process group while nginx -t or the reload ran (Ctrl-C, a dropped SSH session)
    gave the EXIT trap the 0 of `ln`, so the new, untested files stayed live and nothing was said. Now any exit
    between the first change and a finished reload puts them back, says so, and the status is not 0. In the
    reload, nginx may have loaded the new files already, and the message says that.
    """
    before, status, err = _second_install_stopped(box, sig, during)
    assert status != 0
    assert err.splitlines()[-1] + "\n" == (_PUT_BACK if during == "nginx" else _PUT_BACK_IN_RELOAD), err
    assert _nginx_files(box) == before and box.tmp_entries() == []


@pytest.mark.parametrize("second", ["INT", "TERM", "HUP"])
def test_a_second_signal_does_not_stop_the_put_back(box, second):
    # WP-O item 21: Ctrl-C pressed again, or the session dropped, while the files are put back. Here the first copy
    # back sends the signal to the whole process group once it has copied; it survives only as the script does,
    # by the ignore it inherits.
    mark = box.root / "second-signal-sent"
    box.stub_path("cp", f'"{shutil.which("cp")}" "$@" || exit\n'
                        f'case "$3" in */live/*) if [ ! -e "{mark}" ]; then : > "{mark}"; kill -{second} 0; fi ;; '
                        'esac\n')
    before, status, err = _second_install_stopped(box, signal.SIGINT, "nginx")
    assert mark.exists() and status != 0
    assert err.splitlines()[-1] + "\n" == _PUT_BACK, err
    assert _nginx_files(box) == before and box.tmp_entries() == []


# --- State files keep their owner, group and mode -------------------------------------------------

# A group this user is in besides the primary one: a state file given to it shows whether a rewrite
# keeps the group (changing the owner itself needs the real root, which no test has).
OTHER_GROUPS = sorted(g for g in os.getgroups() if g != os.getegid())
STATE_FILES = ("devices.map", "access.env")
REWRITES = [("add-device", "iphone"), ("revoke-device", "mac"), ("init", HOST, "47444")]


def _logging_chown(box: Sandbox) -> tuple:
    """A PATH whose chown writes its arguments, one call per line, to a log and then is the real chown."""
    log = box.root / "chown.log"
    return log, box.stub_path("chown", f'echo "$*" >> "{log}"\nexec "{CHOWN}" "$@"\n')


@pytest.mark.parametrize("mode", [0o600, 0o640, 0o644, 0o444])
def test_every_rewrite_of_a_state_file_keeps_owner_group_and_mode(both, mode):
    """
    `oura-access.sh add-device` must leave devices.map as readable for its owner as it found
    it. The old script appended to the file (add-device) or wrote into it (init), which keeps owner,
    group and mode; the new one replaces the file, so it has to copy them. Old and new side by side,
    for every command that rewrites a state file.
    """
    group = OTHER_GROUPS[0] if OTHER_GROUPS else os.getegid()
    for which in ("old", "new"):
        assert both.run(which, "add-device", "mac").returncode == 0
    log, path = _logging_chown(both)
    seen, codes = {}, {}
    for which in ("old", "new"):
        for name in STATE_FILES:
            os.chown(both.pki(which) / name, -1, group)
            (both.pki(which) / name).chmod(mode)
        seen[which] = [{name: _owner_mode(both.pki(which) / name) for name in STATE_FILES}]
        codes[which] = []
        for args in REWRITES:
            done = both.run(which, *args, PATH=path)
            codes[which].append(done.returncode)
            seen[which].append({name: _owner_mode(both.pki(which) / name) for name in STATE_FILES})
    before = {name: (os.geteuid(), group, oct(mode)) for name in STATE_FILES}
    # New: every command worked, and owner, group and mode are the same after each of them.
    assert codes["new"] == [0, 0, 0]
    assert seen["new"] == [before] * (len(REWRITES) + 1)
    # Old: add-device appended and init wrote into the file, which keeps owner, group and mode but
    # fails on a read-only file; revoke-device made a new list with the caller's primary group and
    # mode 0600, which init then left as it was.
    assert codes["old"] == ([1, 0, 1] if mode == 0o444 else [0, 0, 0])
    replaced = dict(before, **{"devices.map": (os.geteuid(), os.getegid(), "0o600")})
    assert seen["old"] == [before, before, replaced, replaced]
    # The content is what the old script wrote (the fingerprints differ: each run issues its own).
    assert [line.split("# ")[1] for line in both.map_lines("new")] == ["iphone"]
    if mode != 0o444:
        assert [line.split("# ")[1] for line in both.map_lines("old")] == ["iphone"]
        assert (both.pki("new") / "access.env").read_bytes() == (both.pki("old") / "access.env").read_bytes()
    assert (both.pki("new") / "access.env").read_text() == f"HOST={HOST}\nPORT=47444\nBACKEND_PORT=27419\n"
    assert not _leftovers(both, "new")

    # Owner and group were copied from the file being replaced to the new file, once per rewrite,
    # and every new file had a name of its own next to the original.
    calls = log.read_text().splitlines()
    expected = ["devices.map", "devices.map", "access.env"]
    assert len(calls) == len(expected)
    new_names = []
    for call, name in zip(calls, expected):
        target = both.pki("new") / name
        reference, dashes, new_file = call.split(" ")
        assert reference == f"--reference={target}" and dashes == "--"
        assert re.fullmatch(re.escape(str(target)) + r"\.tmp\.[A-Za-z0-9]{10}", new_file)
        new_names.append(new_file)
    assert len(set(new_names)) == len(new_names)


def test_a_state_file_that_did_not_exist_gets_what_the_old_script_gave_it(tmp_path, old_files):
    fresh = Sandbox(tmp_path)
    fresh.add_tree("new", SCRIPT.read_bytes(), TEMPLATE.read_bytes())
    fresh.add_tree("old", *old_files)
    log, path = _logging_chown(fresh)
    for which in ("old", "new"):
        assert fresh.run(which, "init", HOST, PORT, PATH=path).returncode == 0
    for name in STATE_FILES:
        assert _owner_mode(fresh.pki("new") / name) == _owner_mode(fresh.pki("old") / name)
        assert _owner_mode(fresh.pki("new") / name) == (os.geteuid(), os.getegid(), "0o600")
    # Nothing to copy an owner from, so no chown at all.
    assert not log.exists()
    assert _owner_mode(fresh.pki("new") / "state.lock") == (os.geteuid(), os.getegid(), "0o600")
    assert (fresh.pki("new") / "state.lock").read_bytes() == b""
    assert not (fresh.pki("old") / "state.lock").exists()


def test_a_missing_device_list_is_made_again_as_init_makes_it(both):
    # The old script appended to devices.map, which made a missing one. The new one rewrites the
    # list, so it makes a missing one first (under the lock), with init's owner and mode.
    for which in ("old", "new"):
        (both.pki(which) / "devices.map").unlink()
    rc, out, err = _same(both, "add-device", "mac")
    assert rc == 0 and err == "" and "Device 'mac' added." in out
    for which in ("old", "new"):
        assert _owner_mode(both.pki(which) / "devices.map") == (os.geteuid(), os.getegid(), "0o600")
        assert both.map_lines(which) == [f"{_cert_sha1(both.pki(which) / 'devices' / 'mac.crt')} 1; # mac"]
    assert not _leftovers(both)
    # add-app too, and its rollback leaves the list as init would have made it.
    both.set_role("live")
    for how, rc, lines in (("no-bundle", 1, 0), ("", 0, 1)):
        (both.pki("new") / "devices.map").unlink()
        done = both.run("new", "add-app", f"test-{rc}", FAKE_CLI_ADD=how)
        assert done.returncode == rc, done.stderr
        assert _owner_mode(both.pki("new") / "devices.map") == (os.geteuid(), os.getegid(), "0o600")
        assert len(both.map_lines("new")) == lines and not _leftovers(both)


def test_add_app_and_its_rollback_keep_owner_group_and_mode(box):
    box.set_role("live")
    group = OTHER_GROUPS[0] if OTHER_GROUPS else os.getegid()
    target = box.pki("new") / "devices.map"
    os.chown(target, -1, group)
    target.chmod(0o644)
    before = _owner_mode(target)
    assert before == (os.geteuid(), group, "0o644")
    assert box.run("new", "add-app", "test1").returncode == 0
    assert _owner_mode(target) == before and len(box.map_lines("new")) == 1
    assert box.run("new", "add-app", "test2", FAKE_CLI_ADD="no-bundle").returncode == 1
    assert _owner_mode(target) == before and len(box.map_lines("new")) == 1
    assert box.run("new", "revoke-device", "test1").returncode == 0
    assert _owner_mode(target) == before and box.map_lines("new") == []


@pytest.mark.parametrize("broken", ["chown", "chmod"])
def test_a_state_file_stays_as_it_was_when_its_owner_or_mode_cannot_be_kept(box, broken):
    original = _three_devices(box)
    settings = (box.pki("new") / "access.env").read_bytes()
    (box.pki("new") / "devices.map").chmod(0o644)
    # Only the copy of owner or mode onto a new state file fails (init also runs `chmod 700`).
    real = shutil.which(broken)
    path = box.stub_path(broken, f'case "$1" in --reference=*) exit 1 ;; esac\nexec "{real}" "$@"\n')
    for args in (("revoke-device", "mac"), ("add-device", "watch"), ("init", HOST, "47444")):
        done = box.run("new", *args, PATH=path)
        assert done.returncode == 1 and "left as it was" in done.stderr, args
        assert (box.pki("new") / "devices.map").read_bytes() == original
        assert (box.pki("new") / "access.env").read_bytes() == settings
        assert _mode(box.pki("new") / "devices.map") == 0o644 and not _leftovers(box)


# --- One lock around every change of a state file -------------------------------------------------

def test_the_lock_file_is_made_when_an_older_pki_directory_has_none(box):
    lock = box.pki("new") / "state.lock"
    lock.unlink()
    assert box.run("new", "list").returncode == 0 and not lock.exists()   # reading takes no lock
    assert box.run("new", "add-device", "mac").returncode == 0
    assert _owner_mode(lock) == (os.geteuid(), os.getegid(), "0o600") and lock.read_bytes() == b""
    assert box.run("new", "revoke-device", "mac").returncode == 0
    assert lock.read_bytes() == b"" and box.map_lines("new") == []


def _slow_sync(box: Sandbox, seconds: float = 1.0) -> str:
    """
    A PATH whose sync takes a while. The script calls sync on the new file just before it puts it in
    place, so this keeps a command inside its read-change-replace long enough for another to arrive.
    """
    return box.stub_path("sync", f'sleep {seconds}\nexec "{SYNC}" "$@"\n')


def _start(box: Sandbox, *args: str, **extra: str) -> subprocess.Popen:
    return subprocess.Popen(
        [BASH, str(box.script("new")), *args], env=box.env("new", **extra), cwd=str(box.root),
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL, text=True,
    )


def _finish(procs: list) -> list:
    try:
        return [(p.returncode, out, err) for p in procs for out, err in [p.communicate(timeout=120)]]
    finally:
        for p in procs:
            if p.poll() is None:
                p.kill()
                p.wait()


def test_add_device_runs_at_the_same_time_lose_no_line(box):
    path = _slow_sync(box)
    names = ["mac", "iphone", "ipad"]
    started = time.monotonic()
    results = _finish([_start(box, "add-device", name, PATH=path) for name in names])
    for name, (rc, out, err) in zip(names, results):
        assert rc == 0 and err == "" and f"Device '{name}' added." in out, (name, err)
    # They took turns: each waited inside the lock for the slow sync of the ones before it.
    assert time.monotonic() - started >= 3.0
    lines = box.map_lines("new")
    assert sorted(lines) == sorted(
        f"{_cert_sha1(box.pki('new') / 'devices' / f'{name}.crt')} 1; # {name}" for name in names
    )
    assert not _leftovers(box)
    assert box.run("new", "list").stdout.count("(expires ") == 3


@pytest.mark.parametrize("first", ["add-device", "revoke-device"])
def test_add_device_racing_revoke_device_loses_neither_change(box, first):
    for name in ("mac", "iphone"):
        assert box.run("new", "add-device", name).returncode == 0
    path = _slow_sync(box)
    commands = [("add-device", "ipad"), ("revoke-device", "mac")]
    if first == "revoke-device":
        commands.reverse()
    procs = [_start(box, *commands[0], PATH=path)]
    # The first is inside its read-change-replace (its new file exists) when the second starts.
    deadline = time.monotonic() + 60
    while not list(box.pki("new").glob("devices.map.tmp.*")):
        assert procs[0].poll() is None and time.monotonic() < deadline
        time.sleep(0.01)
    procs.append(_start(box, *commands[1], PATH=path))
    for args, (rc, out, err) in zip(commands, _finish(procs)):
        assert rc == 0 and err == "", (args, err)
    assert sorted(line.split("# ")[1] for line in box.map_lines("new")) == ["ipad", "iphone"]
    assert not _leftovers(box)
    assert not (box.pki("new") / "devices" / "mac.crt").exists()


def test_add_app_racing_add_device_and_revoke_device_loses_no_line(box):
    box.set_role("live")
    assert box.run("new", "add-device", "mac").returncode == 0
    path = _slow_sync(box, 0.5)
    commands = [("add-app", "test1"), ("add-device", "ipad"), ("revoke-device", "mac"), ("add-app", "test2")]
    for args, (rc, out, err) in zip(commands, _finish([_start(box, *args, PATH=path) for args in commands])):
        assert rc == 0 and err == "", (args, err)
    assert sorted(line.split("# ")[1] for line in box.map_lines("new")) == ["ipad", "test1", "test2"]
    assert not _leftovers(box)
    assert box.token("test1")["revoked_at"] is None and box.token("test2")["revoked_at"] is None


def test_add_app_runs_of_one_name_at_the_same_time_leave_the_winner_whole(box):
    # Two `add-app same` at once. Both find the name free in the list of tokens and then wait for the
    # lock (held here until both wait). The second to get it must find the first one's certificate
    # and stop before it makes anything: a run that went on would overwrite those files, fail at
    # `ring add-device`, and its rollback would delete the certificate files of the first.
    box.set_role("live")
    log = box.root / "flock.log"
    path = box.stub_path("flock", f'echo "$*" >> "{log}"\nexec "{shutil.which("flock")}" "$@"\n')
    with open(box.pki("new") / "state.lock") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        procs = [_start(box, "add-app", "same", PATH=path) for _ in range(2)]
        try:
            deadline = time.monotonic() + 60
            while not log.exists() or len(log.read_text().splitlines()) < 2:
                assert all(p.poll() is None for p in procs) and time.monotonic() < deadline
                time.sleep(0.05)
            assert [p.poll() for p in procs] == [None, None]
        finally:
            fcntl.flock(held, fcntl.LOCK_UN)
            results = _finish(procs)
    assert sorted(rc for rc, _, _ in results) == [0, 1], results
    out = next(out for rc, out, _ in results if rc == 0)
    err = next(err for rc, _, err in results if rc == 1)
    assert "App device 'same' added." in out
    assert err == "error: device 'same' already exists (revoke it first, or use a new name)\n"
    # The winner is whole: its certificate files, its one line, its token and its bundle belong together.
    devices = box.pki("new") / "devices"
    assert sorted(p.name for p in devices.glob("same.*")) == ["same.crt", "same.key", "same.p12", "same.password"]
    fingerprint = _cert_sha1(devices / "same.crt")
    assert box.map_lines("new") == [f"{fingerprint} 1; # same"]
    assert box.token("same")["cert_sha1"] == fingerprint and box.token("same")["revoked_at"] is None
    bundle = json.loads((box.tmp / box.tmp_entries()[0] / "same.ouraring").read_text())
    assert base64.b64decode(bundle["p12_b64"]) == (devices / "same.p12").read_bytes()
    assert box.ring_calls() == [LIST, LIST, ["add-device", "same"]] and not _leftovers(box)


def test_a_state_change_waits_while_another_process_holds_the_lock(box):
    original = (box.pki("new") / "devices.map").read_bytes()
    serial = (box.pki("new") / "ca.srl").read_bytes()
    with open(box.pki("new") / "state.lock") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        proc = _start(box, "add-device", "mac")
        try:
            time.sleep(2.0)
            # The command is still waiting, and it has made nothing yet: no certificate (and so no
            # serial number taken from ca.srl), no line on the list.
            assert proc.poll() is None
            assert not list((box.pki("new") / "devices").glob("mac.*"))
            assert (box.pki("new") / "ca.srl").read_bytes() == serial
            assert (box.pki("new") / "devices.map").read_bytes() == original and not _leftovers(box)
        finally:
            fcntl.flock(held, fcntl.LOCK_UN)
            (rc, out, err), = _finish([proc])
    assert rc == 0 and err == "" and len(box.map_lines("new")) == 1


@pytest.mark.parametrize("command", ["add-device", "add-app", "revoke-device", "init"])
def test_nothing_is_changed_when_the_lock_cannot_be_had(box, command):
    box.set_role("live")
    original = _three_devices(box)
    settings = (box.pki("new") / "access.env").read_bytes()
    listing = box.pki_listing("new")
    args = {"add-device": ("watch",), "add-app": ("test1",), "revoke-device": ("mac",), "init": (HOST, "47444")}
    # flock ends with 1 when the wait is over and the lock is still somebody else's.
    done = box.run("new", command, *args[command], PATH=box.stub_path("flock", "exit 1\n"))
    assert (done.returncode, done.stdout) == (1, "")
    said = {"add-device": "nothing was changed", "add-app": "nothing was made", "init": "nothing was changed",
            "revoke-device": "nothing was changed and 'mac' is NOT revoked"}[command]
    assert done.stderr == (
        f"error: could not lock {box.pki('new')}/state.lock (waited 30 seconds; is another oura-access.sh running?)\n"
        f"error: {said}\n"
    )
    assert (box.pki("new") / "devices.map").read_bytes() == original
    assert (box.pki("new") / "access.env").read_bytes() == settings
    assert box.pki_listing("new") == listing and not _leftovers(box)
    assert box.tmp_entries() == [] and not box.has_tokens()
    assert box.ring_calls() == ([LIST] if command == "add-app" else [])


def test_the_lock_is_asked_for_with_a_time_limit_on_the_lock_file(box):
    box.set_role("live")
    log = box.root / "flock.log"
    path = box.stub_path(
        "flock", f'echo "$* $(readlink /proc/self/fd/9)" >> "{log}"\nexec "{shutil.which("flock")}" "$@"\n'
    )
    lock = box.pki("new") / "state.lock"
    # Once per command, also by init, which rewrites two state files and ca.srl under the one lock.
    for args in (("add-device", "mac"), ("revoke-device", "mac"), ("init", HOST), ("add-app", "test1"),
                 ("revoke-device", "test1")):
        assert box.run("new", *args, PATH=path).returncode == 0, args
        assert log.read_text().splitlines() == [f"-w 30 9 {lock}"]
        log.unlink()
    # list reads the list as it is, between two changes: no lock.
    assert box.run("new", "list", PATH=path).returncode == 0
    assert not log.exists()
    # An add-app whose ring command fails takes the lock a second time, to take its line off again.
    assert box.run("new", "add-app", "test2", PATH=path, FAKE_CLI_ADD="fail").returncode == 1
    assert log.read_text().splitlines() == [f"-w 30 9 {lock}"] * 2


def test_the_ring_command_does_not_inherit_the_lock(box):
    # The ring command runs after the lock was given back, and without its descriptor: a ring
    # command that hangs must not keep the owner's other commands waiting.
    box.set_role("live")
    mark = box.root / "cli.mark"
    proc = _start(box, "add-app", "test1", FAKE_CLI_ADD="hang", FAKE_CLI_MARK=str(mark))
    try:
        deadline = time.monotonic() + 60
        while not mark.exists():
            assert proc.poll() is None and time.monotonic() < deadline
            time.sleep(0.05)
        hung = [c["pid"] for c in box.cli_calls() if c["argv"][3:4] == ["add-device"]]
        assert len(hung) == 1
        assert "9" not in os.listdir(f"/proc/{hung[0]}/fd")
        with open(box.pki("new") / "state.lock") as probe:
            fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)   # free: this would raise otherwise
            fcntl.flock(probe, fcntl.LOCK_UN)
        assert box.run("new", "add-device", "mac").returncode == 0
    finally:
        for c in box.cli_calls():
            if c["argv"][3:4] == ["add-device"]:
                try:
                    os.kill(c["pid"], signal.SIGKILL)
                except ProcessLookupError:
                    pass
        (rc, _, err), = _finish([proc])
    # The ring command died before it made a token: the rollback took the line off again.
    assert rc == 1 and "add-app did not finish" in err
    assert [line.split("# ")[1] for line in box.map_lines("new")] == ["mac"]


# Read by bash at its start (BASH_ENV) and run before every command of the script (`set -T` takes
# the DEBUG trap into functions). In the first call of state_unlock it lets the first of its two
# steps (close the lock's descriptor, clear STATE_LOCKED) run, in whichever order the script has
# them, and sends the script SIGTERM just before the second; it notes which step that was.
SIGNAL_INSIDE_UNLOCK = r'''
set -T
__unlock_seen=""
__unlock_done=""
__unlock_step() {
    [ "$BASHPID" = "$$" ] && [ -z "$__unlock_done" ] && [ "${FUNCNAME[1]:-}" = state_unlock ] || return 0
    case $BASH_COMMAND in
        "exec 9>&-" | "exec 9<&-" | 'STATE_LOCKED=""')
            if [ -z "$__unlock_seen" ]; then
                __unlock_seen=1
            else
                __unlock_done=1
                printf '%s\n' "$BASH_COMMAND" > "$UNLOCK_STEP_LOG"
                kill -TERM "$$"
            fi
            ;;
    esac
}
trap __unlock_step DEBUG
'''


def test_add_app_stopped_while_it_gives_the_lock_back_takes_it_again_to_roll_back(box):
    # add-app gives the lock back once its line is in devices.map. A signal between the two steps of
    # giving it back starts the rollback, which takes the line out again: it must do that under the
    # lock, never believing it still holds one it has given back. sync runs on each new devices.map
    # just before it takes the old one's place; here it also notes whether the lock was held then.
    box.set_role("live")
    before = _state(box)
    (box.root / "unlock-step.sh").write_text(SIGNAL_INSIDE_UNLOCK)
    step_log, sync_log = box.root / "unlock-step.log", box.root / "sync.log"
    lock = box.pki("new") / "state.lock"
    path = box.stub_path(
        "sync", f'if flock -n "{lock}" true; then echo free; else echo held; fi >> "{sync_log}"\nexec "{SYNC}" "$@"\n'
    )
    done = box.run("new", "add-app", "test1", PATH=path, BASH_ENV=str(box.root / "unlock-step.sh"),
                   UNLOCK_STEP_LOG=str(step_log))
    # The signal came between the two steps.
    assert step_log.read_text().strip() in ("exec 9>&-", 'STATE_LOCKED=""')
    assert done.returncode == 143 and "add-app did not finish" in done.stderr
    # Two rewrites, the line in and the line out again, both while the lock was held.
    assert sync_log.read_text().splitlines() == ["held", "held"]
    assert _state(box) == before and not _leftovers(box)
    # The ring command had not been started, so nothing is asked about a token.
    assert box.ring_calls() == [LIST] and not box.has_tokens()


# Read by bash at its start (BASH_ENV): sends add-app SIGTERM just before it calls state_unlock, when
# its line is in devices.map and it still holds the lock (STATE_LOCKED is set).
SIGNAL_BEFORE_UNLOCK = r'''
set -T
__before_unlock_done=""
__before_unlock() {
    [ "$BASHPID" = "$$" ] && [ -z "$__before_unlock_done" ] && [ "${FUNCNAME[1]:-}" = cmd_add_app ] \
        && [ "$BASH_COMMAND" = state_unlock ] || return 0
    __before_unlock_done=1
    kill -TERM "$$"
}
trap __before_unlock DEBUG
'''


def test_add_app_stopped_before_it_gives_the_lock_back_rolls_back_without_a_false_warning(box):
    # The rollback, run from the EXIT trap, still holds the lock, so with_state_lock runs the rewrite
    # that takes the line out directly. A bare `return` there hands back the status the trap was
    # entered with (143), not the rewrite's, and the rollback warned that the line was left in
    # devices.map although it was removed.
    box.set_role("live")
    before = _state(box)
    (box.root / "before-unlock.sh").write_text(SIGNAL_BEFORE_UNLOCK)
    done = box.run("new", "add-app", "test1", BASH_ENV=str(box.root / "before-unlock.sh"))
    assert done.returncode == 143
    assert done.stderr == "add-app did not finish: the certificate of 'test1' was removed again.\n"
    assert _state(box) == before and not _leftovers(box)
    assert box.ring_calls() == [LIST] and not box.has_tokens()


def _wait_for(check, procs: list, what: str) -> None:
    deadline = time.monotonic() + 60
    while not check():
        assert time.monotonic() < deadline, f"timed out waiting for {what}"
        assert all(p.poll() is None for p in procs), f"a command ended while waiting for {what}"
        time.sleep(0.02)


def test_add_app_rollback_after_the_lock_was_given_back_leaves_another_runs_new_file(box):
    # add-app gives the lock back once its line is in devices.map. A rollback after that holds no
    # lock, so a devices.map.tmp.* it finds may be another run's file in the making: it must not
    # remove it. Here add-device holds the lock with its new devices.map written and not yet in
    # place (its sync waits) while add-app fails at the chmod of its bundle directory.
    box.set_role("live")
    flags = box.root / "flags"
    flags.mkdir()
    box.stub_path("chmod", (
        f'if [ -n "$PAUSE_CHMOD" ] && [ "$1" = 700 ] && case $2 in */oura-app-bundle.*) true;; *) false;; esac; then\n'
        f'    : > "{flags}/app-paused"\n'
        f'    while [ ! -e "{flags}/app-go" ]; do sleep 0.02; done\n'
        '    exit 1\n'
        'fi\n'
        f'exec "{shutil.which("chmod")}" "$@"\n'))
    path = box.stub_path("sync", (
        f'if [ -n "$PAUSE_SYNC" ] && case "$*" in *devices.map.tmp.*) true;; *) false;; esac; then\n'
        f'    : > "{flags}/device-syncing"\n'
        f'    while [ ! -e "{flags}/device-go" ]; do sleep 0.02; done\n'
        'fi\n'
        f'exec "{SYNC}" "$@"\n'))
    app = _start(box, "add-app", "test1", PATH=path, PAUSE_CHMOD="1")
    procs = [app]
    try:
        _wait_for((flags / "app-paused").exists, procs, "add-app to give the lock back")
        device = _start(box, "add-device", "dev1", PATH=path, PAUSE_SYNC="1")
        procs.append(device)
        _wait_for((flags / "device-syncing").exists, procs, "add-device to write its new devices.map")
        (flags / "app-go").touch()
        # The rollback has passed the point where it could remove the file once the bundle directory
        # and the certificate are gone. It then waits for the lock that add-device holds.
        _wait_for(lambda: not any(box.tmp.glob("oura-app-bundle.*"))
                  and not (box.pki("new") / "devices" / "test1.crt").exists(), procs, "add-app's rollback")
    finally:
        (flags / "app-go").touch()
        (flags / "device-go").touch()
        results = _finish(procs)
    app_done, device_done = results
    assert device_done[0] == 0 and device_done[2] == "", device_done[2]
    assert app_done[0] == 1 and "add-app did not finish" in app_done[2]
    assert [line.split("# ")[1] for line in box.map_lines("new")] == ["dev1"]
    assert not _leftovers(box)


def test_add_device_runs_at_the_same_time_never_sign_together(box):
    """
    openssl reads ca.srl, takes the next serial number and writes it back, for each certificate. Two
    add-device runs that did that at the same time could issue two certificates with one serial
    number, or read a ca.srl the other has just emptied. Under the lock they take turns.
    """
    log = box.root / "openssl.log"
    wrapper = box.stubbin / "openssl"
    wrapper.write_text(
        "#!/bin/sh\n"
        'case " $* " in *" -CAserial "*) ;; *) exec "%(openssl)s" "$@" ;; esac\n'
        'echo "start $$ $(date +%%s.%%N)" >> "%(log)s"\n'
        "sleep 0.5\n"
        '"%(openssl)s" "$@"; rc=$?\n'
        'echo "end $$ $(date +%%s.%%N)" >> "%(log)s"\n'
        "exit $rc\n" % {"openssl": OPENSSL, "log": log}
    )
    wrapper.chmod(0o755)
    names = ["mac", "iphone", "ipad", "watch"]
    results = _finish([_start(box, "add-device", name, OPENSSL=str(wrapper)) for name in names])
    assert [rc for rc, _, _ in results] == [0] * 4, [err for _, _, err in results]
    events = [line.split() for line in log.read_text().splitlines()]
    assert len(events) == 8
    # Each signing ended before the next one began.
    assert [kind for kind, _, _ in events] == ["start", "end"] * 4
    assert all(events[i][1] == events[i + 1][1] for i in range(0, 8, 2))
    serials = [
        subprocess.run([OPENSSL, "x509", "-in", str(box.pki("new") / "devices" / f"{name}.crt"), "-noout", "-serial"],
                       check=True, capture_output=True, text=True).stdout
        for name in names
    ]
    assert len(set(serials)) == 4
    assert sorted(line.split("# ")[1] for line in box.map_lines("new")) == sorted(names)


def test_a_new_file_left_by_a_killed_run_is_removed_by_the_next_rewrite(box):
    pki = box.pki("new")
    stale = [pki / "devices.map.tmp.AAAAAAAAAA", pki / "devices.map.tmp.bbbbbbbbbb", pki / "access.env.tmp.CCCCCCCCCC"]
    kept = [pki / "devices.map.tmp.short", pki / "devices.map.bak", pki / "devices.map.tmp.AAAAAAAAAAA"]
    for path in stale + kept:
        path.write_text("left behind\n")
    assert box.run("new", "add-device", "mac").returncode == 0
    assert [p.exists() for p in stale] == [False, False, True]
    assert box.run("new", "init", HOST).returncode == 0
    assert [p.exists() for p in stale] == [False, False, False]
    # Only names of exactly the form the script makes are taken for its own.
    assert all(p.read_text() == "left behind\n" for p in kept)
    assert len(box.map_lines("new")) == 1


# --- The checks on a new state file, one failing at a time ----------------------------------------

@pytest.mark.parametrize("command", ["revoke-device", "add-device"])
@pytest.mark.parametrize("which_grep", ["count", "count-removed"])
def test_a_line_count_from_a_failing_grep_is_not_believed(box, command, which_grep):
    # grep prints a number and ends with 2 (an error while reading): the number may be too small, so
    # nothing may be decided on it. `-c ''` counts the lines of a file; `-cxF` the lines that go.
    original = _three_devices(box)
    match = {"count": '[ "$1" = -c ] && [ "$2" = "" ]', "count-removed": '[ "$1" = -cxF ]'}[which_grep]
    path = box.stub_path("grep", f'if {match}; then "{GREP}" "$@"; exit 2; fi\nexec "{GREP}" "$@"\n')
    args = {"revoke-device": ("mac",), "add-device": ("watch",)}[command]
    done = box.run("new", command, *args, PATH=path)
    if command == "add-device" and which_grep == "count-removed":
        # add-device removes no line, so it never asks that question.
        assert done.returncode == 0
        return
    assert done.returncode == 1 and "left as it was" in done.stderr
    assert (box.pki("new") / "devices.map").read_bytes() == original and not _leftovers(box)
    # The stub is the real grep for everything else: with exit code 0 or 1 the command works. (The
    # failed add-device left the files of 'watch' behind, as it says; another name is used.)
    path = box.stub_path("grep", f'exec "{GREP}" "$@"\n')
    retry = {"revoke-device": ("mac",), "add-device": ("watch2",)}[command]
    assert box.run("new", command, *retry, PATH=path).returncode == 0
    assert len(box.map_lines("new")) == (2 if command == "revoke-device" else 4)


def test_an_empty_list_counts_as_no_lines_not_as_an_error(box):
    # grep -c ends with 1 for a file without lines; that is an answer. First device, last device.
    assert box.map_lines("new") == []
    assert box.run("new", "add-device", "mac").returncode == 0
    assert len(box.map_lines("new")) == 1
    assert box.run("new", "revoke-device", "mac").returncode == 0
    assert (box.pki("new") / "devices.map").read_bytes() == b""


@pytest.mark.parametrize("failure", ["other-content", "nothing", "one-line-short"])
def test_init_keeps_the_settings_when_the_new_file_does_not_read_back_right(box, failure):
    settings = (box.pki("new") / "access.env").read_bytes()
    # cat is what reads the new access.env back before it takes the place of the old one.
    body = 'case "$*" in *access.env.tmp.*) ;; *) exec "%(cat)s" "$@" ;; esac\n' % {"cat": CAT}
    body += {
        "other-content": 'echo "HOST=elsewhere.example.test"\nexit 0\n',
        "nothing": "exit 0\n",
        "one-line-short": '"%(cat)s" "$@" | head -n 2\nexit 0\n' % {"cat": CAT},
    }[failure]
    done = box.run("new", "init", HOST, "47444", PATH=box.stub_path("cat", body))
    assert done.returncode == 1
    assert done.stderr == f"error: could not write {box.pki('new')}/access.env (it was left as it was)\n"
    assert (box.pki("new") / "access.env").read_bytes() == settings and not _leftovers(box)
    assert box.run("new", "init", HOST, "47444").returncode == 0
    assert (box.pki("new") / "access.env").read_text() == f"HOST={HOST}\nPORT=47444\nBACKEND_PORT=27419\n"


def test_add_app_tells_token_names_apart_that_are_equal_as_numbers(box):
    # Left to itself awk compares two fields that look like numbers as numbers, but "7", "007" and
    # "7e0" are three names: only a token of exactly the name asked for makes add-app refuse.
    box.set_role("live")
    for name in ("007", "7e0", "1e3"):
        assert box.cli("new", "add-device", name, "--cert-sha1", "ab" * 20).returncode == 0
    assert box.cli("new", "revoke-device", "1e3").returncode == 0
    for name in ("7", "1000"):
        done = box.run("new", "add-app", name)
        assert done.returncode == 0, done.stderr
        shutil.rmtree(box.tmp / box.tmp_entries()[0])
    assert "is the name of a ring token already" in box.run("new", "add-app", "007").stderr
    assert "used before, by a device that is now revoked" in box.run("new", "add-app", "1e3").stderr
    assert {e["name"]: e["revoked_at"] is None for e in box.devices_json().values()} == {
        "007": True, "7e0": True, "1e3": False, "7": True, "1000": True,
    }
