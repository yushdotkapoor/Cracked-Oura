"""
deploy/remote-access/oura-access.sh and its nginx template (WP2s, design B1 and B2).

Every run happens in a sandbox under the pytest temporary directory: HOME, TMPDIR, the PKI directory,
the data directory and the nginx directory all point into it, the certificates are throwaway ones made
here, and the script is a copy placed in a throwaway tree. Nothing here reads /etc, the real PKI
directory or the real data directory, and nothing reloads nginx.

Three groups:
- the commands that existed before `add-app`, run with the script as it was (taken from git) and as
  it is now, side by side, and compared;
- `add-app` and the new half of `revoke-device`, against a stand-in for `backend.src.cli ring ...`
  that uses the real `ring.devices` module (the real commands belong to WP2k), and against the real
  CLI as soon as it has them;
- the template: the fingerprint header, and `nginx -t` on the rendered file when nginx is installed.
"""
import base64
import hashlib
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "deploy" / "remote-access" / "oura-access.sh"
TEMPLATE = REPO / "deploy" / "remote-access" / "nginx-site.conf.template"
ICON = REPO / "frontend" / "public" / "apple-touch-icon.png"
# The last commit that changed the script or the template before add-app was added.
OLD_COMMIT = "2736ebcbeec1b4625a9af3e296942d2cfc6f58fd"
HEADER_LINE = "proxy_set_header X-Client-Fingerprint $ssl_client_fingerprint;"
HOST = "oura.example.test"
PORT = "47443"

BASH = shutil.which("bash")
OPENSSL = "/usr/bin/openssl" if os.access("/usr/bin/openssl", os.X_OK) else shutil.which("openssl")
NGINX = shutil.which("nginx") or ("/usr/sbin/nginx" if os.access("/usr/sbin/nginx", os.X_OK) else None)

pytestmark = pytest.mark.skipif(not BASH or not OPENSSL, reason="needs bash and openssl")

# Stand-in for `backend/venv/bin/python -m backend.src.cli ring ...`. It records how it was called,
# refuses any data directory outside the sandbox, and implements the two commands of B1 that the
# script uses with the real ring.devices module, so the token file is the real one.
FAKE_CLI = r'''
import argparse, base64, json, os, subprocess, sys, time

SANDBOX = os.environ["FAKE_CLI_SANDBOX"]
data_dir = os.environ.get("CRACKED_OURA_DATA_DIR", "")
if not os.path.realpath(data_dir).startswith(os.path.realpath(SANDBOX) + os.sep):
    sys.exit(97)
argv = sys.argv[1:]
with open(os.environ["FAKE_CLI_LOG"], "a") as log:
    log.write(json.dumps({"argv": argv, "cwd": os.getcwd(), "euid": os.geteuid()}) + "\n")
mode = os.environ.get("FAKE_CLI_MODE", "standin")
if mode == "real":
    env = dict(os.environ, PYTHONPATH=os.environ["FAKE_CLI_REPO"])
    sys.exit(subprocess.call([sys.executable] + argv, env=env))
if argv[:3] != ["-m", "backend.src.cli", "ring"]:
    print("stand-in: unexpected command line", file=sys.stderr)
    sys.exit(98)
if mode == "fail":
    print("stand-in: deliberate failure", file=sys.stderr)
    sys.exit(1)
if mode == "hang":
    time.sleep(60)
    sys.exit(1)

parser = argparse.ArgumentParser(prog="ring")
sub = parser.add_subparsers(dest="cmd", required=True)
add = sub.add_parser("add-device")
add.add_argument("name")
add.add_argument("--cert-sha1")
add.add_argument("--bundle-out")
add.add_argument("--p12")
add.add_argument("--ca")
add.add_argument("--url")
rev = sub.add_parser("revoke-device")
rev.add_argument("name")
args = parser.parse_args(argv[3:])

sys.path.insert(0, os.environ["FAKE_CLI_REPO"])
from backend.src.ring import devices

if args.cmd == "revoke-device":
    sys.exit(0 if devices.revoke_device(args.name) else 3)

try:
    _, token = devices.create_device(args.name, args.cert_sha1)
except devices.DeviceError as exc:
    print(f"Error: {exc}", file=sys.stderr)
    sys.exit(1)
# The worst case for the script: the command shows the token on standard output.
print(f"Token: {token}")
if mode == "no-bundle" or not args.bundle_out:
    sys.exit(0)
ca_der = subprocess.check_output([os.environ["FAKE_CLI_OPENSSL"], "x509", "-in", args.ca, "-outform", "DER"])
bundle = {
    "v": 1, "name": args.name, "base_url": args.url,
    "ca_der_b64": base64.b64encode(ca_der).decode(),
    "p12_b64": base64.b64encode(open(args.p12, "rb").read()).decode(),
    "token": token,
}
fd = os.open(args.bundle_out, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
with os.fdopen(fd, "w") as out:
    json.dump(bundle, out)
'''


def _git_show(path: str) -> bytes:
    try:
        return subprocess.run(
            ["git", "-C", str(REPO), "show", f"{OLD_COMMIT}:{path}"], check=True, capture_output=True
        ).stdout
    except (OSError, subprocess.CalledProcessError):
        pytest.skip("the script as it was before add-app is not available from git here")


def _mode(path: Path) -> int:
    return stat.S_IMODE(path.lstat().st_mode)


class Sandbox:
    """One throwaway machine: two script trees (old, new), each with its own PKI directory."""

    def __init__(self, root: Path):
        self.root = root
        self.home = root / "home"
        self.tmp = root / "tmp"
        self.data = root / "data"
        self.nginx_dir = root / "nginx-conf"
        self.stubbin = root / "stubbin"
        self.cli_log = root / "cli.log"
        for d in (self.home, self.tmp, self.data, self.stubbin):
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
        public = self.tree(which) / "frontend" / "public"
        public.mkdir(parents=True)
        shutil.copy(ICON, public / "apple-touch-icon.png")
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
            "FAKE_CLI_SANDBOX": str(self.root),
            "FAKE_CLI_LOG": str(self.cli_log),
            "FAKE_CLI_REPO": str(REPO),
            "FAKE_CLI_OPENSSL": OPENSSL,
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
            rel = re.sub(r"\.\d{14}$", ".<STAMP>", str(path.relative_to(base)))
            out[rel] = oct(_mode(path))
        return out

    def map_lines(self, which: str) -> list:
        return (self.pki(which) / "devices.map").read_text().splitlines()

    def tmp_entries(self) -> list:
        return sorted(p.name for p in self.tmp.iterdir())

    def devices_json(self) -> dict:
        return json.loads((self.data / "ring_devices.json").read_text())["devices"]

    def set_role(self, role: str = "live") -> None:
        subprocess.run(
            [sys.executable, "-c", "from backend.src.ring import role; import sys; role.write_role(sys.argv[1])", role],
            check=True, cwd=str(REPO), capture_output=True,
            env={"PATH": os.environ.get("PATH", ""), "HOME": str(self.home), "CRACKED_OURA_DATA_DIR": str(self.data)},
        )

    def fake_root(self) -> str:
        """A PATH on which `id -u` says 0 and the commands `install` uses only record their call."""
        log = self.root / "root-commands.log"
        (self.stubbin / "id").write_text(
            '#!/bin/sh\nif [ "$1" = "-u" ]; then echo 0; else exec /usr/bin/id "$@"; fi\n'
        )
        for name in ("install", "ln", "nginx", "systemctl", "ufw"):
            (self.stubbin / name).write_text(
                f'#!/bin/sh\necho "{name} $*" >> "{log}"\n'
                'if [ -n "$STUB_FAIL_ON" ] && [ "$(wc -l < "' + str(log) + '")" -ge "$STUB_FAIL_ON" ]; then\n'
                '    exit 1\nfi\n'
                'exit 0\n'
            )
        for stub in self.stubbin.iterdir():
            stub.chmod(0o755)
        path = f"{self.stubbin}:{os.environ.get('PATH', '/usr/bin:/bin')}"
        for name in ("id", "install", "ln", "nginx", "systemctl", "ufw"):
            assert shutil.which(name, path=path) == str(self.stubbin / name)
        return path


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

def test_usage_gains_only_the_add_app_line(both):
    for args in ((), ("no-such-command",)):
        old = both.result("old", *args)
        new = both.result("new", *args)
        assert old[0] == new[0] == 1 and old[2] == new[2] == ""
        new_lines = new[1].splitlines()
        added = [line for line in new_lines if "add-app" in line]
        assert len(added) == 1 and added[0].startswith("  oura-access.sh add-app <name>")
        assert [line for line in new_lines if "add-app" not in line] == old[1].splitlines()


def test_init_is_unchanged(tmp_path, old_files):
    fresh = Sandbox(tmp_path)
    fresh.add_tree("new", SCRIPT.read_bytes(), TEMPLATE.read_bytes())
    fresh.add_tree("old", *old_files)
    for args in (("list",), ("add-device", "mac"), ("revoke-device", "mac"), ("icon-profile",), ("render", "1", "/x")):
        rc, _, err = _same(fresh, *args)
        assert rc == 1 and "run 'oura-access.sh init <hostname>' first" in err
    assert _same(fresh, "init")[0] == 1
    assert _same(fresh, "init", "bad_host!")[0] == 1
    assert _same(fresh, "init", HOST, "70000")[0] == 1
    rc, out, _ = _same(fresh, "init", "Oura.Example.TEST", PORT)
    assert rc == 0 and "Creating the private CA (limited to oura.example.test)" in out
    assert fresh.pki_listing("new") == fresh.pki_listing("old")
    assert (fresh.pki("new") / "access.env").read_text() == (fresh.pki("old") / "access.env").read_text()
    # Renewal keeps the CA and the port; another hostname is refused.
    rc, out, _ = _same(fresh, "init", HOST)
    assert rc == 0 and "Creating the private CA" not in out
    assert _same(fresh, "init", "other.example.test")[0] == 1
    assert _same(fresh, "list")[0] == 0
    assert fresh.cli_calls() == []


def test_add_device_list_and_icon_profile_are_unchanged(both):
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
    rc, out, _ = _same(both, "icon-profile")
    assert rc == 0 and "Wrote <PKI>/home-screen-icon.mobileconfig" in out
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

    for name in ("devices/mac.mobileconfig", "home-screen-icon.mobileconfig"):
        assert profile("new", name) == profile("old", name)
        assert "<UUID>" in profile("new", name)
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
    # Only the new script asked the ring CLI, once per name, and exit code 3 counted as success.
    assert [c["argv"] for c in both.cli_calls()] == [
        ["-m", "backend.src.cli", "ring", "revoke-device", "nobody"],
        ["-m", "backend.src.cli", "ring", "revoke-device", "mac"],
    ]


def test_render_gains_only_the_fingerprint_header(both):
    old = both.result("old", "render", "127.0.0.1:47931", "/tmp/conf")
    new = both.result("new", "render", "127.0.0.1:47931", "/tmp/conf")
    assert old[0] == new[0] == 0 and old[2] == new[2] == ""
    old_lines, new_lines = old[1].splitlines(), new[1].splitlines()
    added = [line for line in new_lines if line not in old_lines]
    assert [line.strip() for line in added if not line.strip().startswith("#")] == [HEADER_LINE]
    assert [line for line in new_lines if line not in added] == old_lines
    # Without arguments bash itself reports the script line, which moved; nothing else differs.
    old, new = both.result("old", "render"), both.result("new", "render")
    assert old[0] == new[0] == 1 and old[1] == new[1] == ""
    assert re.sub(r"line \d+", "line N", new[2]) == re.sub(r"line \d+", "line N", old[2])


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

    # The command of B2, from the repository root, not as root; no secret in its arguments.
    calls = box.cli_calls()
    assert len(calls) == 1
    assert calls[0]["cwd"] == str(box.tree("new")) and calls[0]["euid"] == os.geteuid()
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

    # list shows it like any device, and a second add-app of the name is refused before any change.
    listed = box.run("new", "list")
    assert listed.returncode == 0 and "  test1 (expires " in listed.stdout
    before = _state(box)
    again = box.run("new", "add-app", "test1")
    assert again.returncode == 1 and "already exists" in again.stderr
    assert _state(box) == before and len(box.cli_calls()) == 1


@pytest.mark.parametrize("args", [(), ("Bad_Name",), ("-x",), ("a" * 33,)])
def test_add_app_refuses_a_bad_name(box, args):
    before = _state(box)
    done = box.run("new", "add-app", *args)
    assert done.returncode == 1 and "usage: oura-access.sh add-app <name>" in done.stderr
    assert _state(box) == before and box.cli_calls() == []


def test_add_app_refuses_to_run_as_root(box):
    before = _state(box)
    done = box.run("new", "add-app", "test1", PATH=box.fake_root())
    assert done.returncode == 1 and "must not run as root" in done.stderr
    assert _state(box) == before and box.cli_calls() == []


def test_add_app_without_the_backend_interpreter_changes_nothing(box):
    (box.tree("new") / "backend" / "venv" / "bin" / "python").unlink()
    before = _state(box)
    done = box.run("new", "add-app", "test1")
    assert done.returncode == 1 and "backend interpreter not found" in done.stderr
    assert _state(box) == before


@pytest.mark.parametrize("mode", ["fail", "no-bundle"])
def test_add_app_rolls_back_when_the_ring_command_fails(box, mode):
    box.set_role("live")
    assert box.run("new", "add-device", "mac").returncode == 0
    before = _state(box)
    done = box.run("new", "add-app", "test1", FAKE_CLI_MODE=mode)
    assert done.returncode == 1
    assert "add-app did not finish" in done.stderr
    assert "App device" not in done.stdout and "cor1_" not in done.stdout + done.stderr
    # No certificate files, no devices.map line, no bundle directory: as before the command.
    assert _state(box) == before
    assert len(box.cli_calls()) == 1
    # The name is free again on the certificate side.
    if mode == "fail":
        retry = box.run("new", "add-app", "test1")
        assert retry.returncode == 0, retry.stderr


def test_add_app_with_a_taken_token_name_rolls_back_and_keeps_that_token(box):
    box.set_role("live")
    stub = box.tree("new") / "backend" / "venv" / "bin" / "python"
    made = subprocess.run(
        [str(stub), "-m", "backend.src.cli", "ring", "add-device", "test1", "--cert-sha1", "ab" * 20],
        env=box.env("new"), capture_output=True, text=True,
    )
    assert made.returncode == 0, made.stderr
    before = _state(box)
    done = box.run("new", "add-app", "test1")
    assert done.returncode == 1 and "already exists" in done.stderr and "name is taken" in done.stderr
    assert _state(box) == before
    entries = list(box.devices_json().values())
    assert len(entries) == 1 and entries[0]["cert_sha1"] == "ab" * 20 and entries[0]["revoked_at"] is None


def test_add_app_killed_midway_leaves_nothing_behind(box):
    before = _state(box)
    proc = subprocess.Popen(
        [BASH, str(box.script("new")), "add-app", "test1"], env=box.env("new", FAKE_CLI_MODE="hang"),
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL, text=True, start_new_session=True,
    )
    try:
        deadline = time.monotonic() + 60
        while not box.cli_calls():
            assert proc.poll() is None and time.monotonic() < deadline
            time.sleep(0.05)
        # The ring command is running: certificate, devices.map line and bundle directory exist.
        assert (box.pki("new") / "devices" / "test1.crt").exists()
        assert len(box.map_lines("new")) == 1 and len(box.tmp_entries()) == 1
        os.killpg(proc.pid, signal.SIGTERM)
        _, err = proc.communicate(timeout=60)
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
    assert proc.returncode == 143
    assert "add-app did not finish" in err
    assert _state(box) == before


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


def test_revoke_device_removes_the_certificate_even_when_the_ring_command_fails(box):
    assert box.run("new", "add-device", "mac").returncode == 0
    done = box.run("new", "revoke-device", "mac", FAKE_CLI_MODE="fail")
    assert done.returncode == 1
    assert "stand-in: deliberate failure" in done.stderr
    assert "the certificate of 'mac' is revoked, but revoking its ring token failed" in done.stderr
    assert "Device 'mac' revoked." not in done.stdout
    assert box.map_lines("new") == []
    assert not (box.pki("new") / "devices" / "mac.crt").exists()


def test_revoke_device_finishes_a_revocation_that_was_cut_short(box):
    box.set_role("live")
    assert box.run("new", "add-app", "test1").returncode == 0
    assert box.run("new", "revoke-device", "test1", FAKE_CLI_MODE="fail").returncode == 1
    entry = next(e for e in box.devices_json().values() if e["name"] == "test1")
    assert entry["revoked_at"] is None and box.map_lines("new") == []
    done = box.run("new", "revoke-device", "test1")
    assert done.returncode == 0, done.stderr
    assert "its ring token is revoked" in done.stdout
    entry = next(e for e in box.devices_json().values() if e["name"] == "test1")
    assert entry["revoked_at"] is not None
    # With neither a certificate nor a failing check, an unknown name is still an error.
    failing = box.run("new", "revoke-device", "nobody", FAKE_CLI_MODE="fail")
    assert failing.returncode == 1 and "no device named 'nobody'" in failing.stderr


def test_revoke_device_as_root_skips_the_ring_command_and_says_so(box):
    assert box.run("new", "add-device", "mac").returncode == 0
    path = box.fake_root()
    done = box.run("new", "revoke-device", "mac", PATH=path)
    assert done.returncode == 0
    assert done.stdout == f"Device 'mac' revoked. Apply it with: sudo {box.script('new')} install\n"
    assert "was NOT revoked" in done.stderr and "ring revoke-device mac" in done.stderr
    assert box.map_lines("new") == []
    unknown = box.run("new", "revoke-device", "nobody", PATH=path)
    assert unknown.returncode == 1 and unknown.stderr == "error: no device named 'nobody'\n"
    assert box.cli_calls() == []


def test_revoke_device_never_passes_an_odd_name_to_the_ring_command(box):
    for name in ("--help", "Mac", "a b", "-x"):
        done = box.run("new", "revoke-device", name)
        assert done.returncode == 1 and "no device named" in done.stderr
    assert box.cli_calls() == []


@pytest.mark.skipif(
    "add-device" not in (REPO / "backend" / "src" / "cli.py").read_text(),
    reason="the real `cli ring add-device` (WP2k) is not in this tree yet",
)
def test_add_app_and_revoke_with_the_real_cli(box):
    box.set_role("live")
    done = box.run("new", "add-app", "test1", FAKE_CLI_MODE="real")
    assert done.returncode == 0, done.stderr
    fingerprint = _cert_sha1(box.pki("new") / "devices" / "test1.crt")
    assert box.map_lines("new") == [f"{fingerprint} 1; # test1"]
    entry = next(e for e in box.devices_json().values() if e["name"] == "test1")
    assert entry["cert_sha1"] == fingerprint
    bundle_dir = box.tmp / box.tmp_entries()[0]
    assert _mode(bundle_dir) == 0o700
    bundle = json.loads((bundle_dir / "test1.ouraring").read_text())
    assert sorted(bundle) == ["base_url", "ca_der_b64", "name", "p12_b64", "token", "v"]
    assert bundle["token"] not in done.stdout + done.stderr
    assert box.run("new", "add-device", "mac", FAKE_CLI_MODE="real").returncode == 0
    assert box.run("new", "revoke-device", "mac", FAKE_CLI_MODE="real").returncode == 0
    assert box.run("new", "revoke-device", "test1", FAKE_CLI_MODE="real").returncode == 0
    entry = next(e for e in box.devices_json().values() if e["name"] == "test1")
    assert entry["revoked_at"] is not None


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
