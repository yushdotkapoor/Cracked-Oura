"""The `ring` commands of backend/src/cli.py that WP2k owns (design B1, B2, C, A5).

Every key, certificate and PKCS#12 file here is made up.
"""
import base64
import fcntl
import getpass
import json
import os
import stat
import subprocess
import sys
from pathlib import Path

import pytest

from backend.src import cli
from backend.src.ring import devices, keys

REPO_ROOT = Path(__file__).resolve().parents[2]
CERT = "0123456789abcdef0123456789abcdef01234567"
SERIAL = "RING0001"
KEY_A = bytes.fromhex("00112233445566778899aabbccddeeff")
KEY_B = bytes.fromhex("ffeeddccbbaa99887766554433221100")
KEY_C = bytes.fromhex("0f1e2d3c4b5a69788796a5b4c3d2e1f0")

FAKE_CA_DER = b"\x30\x82\x01\x00" + bytes(range(256))
FAKE_P12 = b"\x30\x82\x02\x00" + b"made-up pkcs12 content " * 12
PASSPHRASE = "made-up-p12-passphrase-7781"


def _pem(label: str, der: bytes) -> str:
    body = base64.b64encode(der).decode("ascii")
    lines = [body[i:i + 64] for i in range(0, len(body), 64)]
    return f"-----BEGIN {label}-----\n" + "\n".join(lines) + f"\n-----END {label}-----\n"


def _grouped(key: bytes, sep=" ") -> str:
    h = key.hex()
    return sep.join(h[i:i + 4] for i in range(0, 32, 4))


def _material(*ks):
    out = []
    for k in ks:
        h = k.hex()
        out += [h, h.upper(), _grouped(k), _grouped(k).upper()] + [h[i:i + 8] for i in range(0, 25, 4)]
    return out


def _assert_no_material(text, *ks):
    for piece in _material(*ks):
        assert piece not in text, "key material found"


def _assert_no_lock_held(data_dir):
    """Neither key nor device file is locked, by a thread of this process or by a flock."""
    assert not keys._write_lock.locked(), "the key write lock is held at a prompt"
    assert not devices._write_lock.locked(), "the device write lock is held at a prompt"
    for name in ("ring_keys.json.lock", "ring_devices.json.lock"):
        path = os.path.join(data_dir, name)
        if not os.path.exists(path):
            continue
        fd = os.open(path, os.O_RDWR)  # its own open file: a flock held through another one conflicts
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                pytest.fail(f"{name} is locked at a prompt")
            fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)


class Prompts:
    """
    Stands in for the owner. `secret` answers getpass (no echo), `plain` answers lines read from stdin.
    Every prompt checks that no lock is held and is recorded; an unexpected prompt fails the test.
    """

    def __init__(self, data_dir):
        self.data_dir = data_dir
        self.secret = []
        self.plain = []
        self.asked = []
        self.tty = False  # whether stdin is a terminal
        self.stdout_tty = False  # whether stdout is one (applied by _run while the command runs)

    def isatty(self):
        return self.tty

    def getpass(self, prompt="Password: ", stream=None):
        self.asked.append(("secret", prompt))
        _assert_no_lock_held(self.data_dir)
        assert self.secret, f"unexpected no-echo prompt: {prompt!r}"
        return self.secret.pop(0)

    def readline(self, *args):
        self.asked.append(("plain", None))
        _assert_no_lock_held(self.data_dir)
        assert self.plain, "unexpected prompt on stdin"
        answer = self.plain.pop(0)
        return "" if answer is None else answer + "\n"  # None: end of input


@pytest.fixture
def env(ring_env):
    return ring_env


@pytest.fixture
def prompts(env, monkeypatch):
    p = Prompts(env.data_dir)
    monkeypatch.setattr(getpass, "getpass", p.getpass)
    monkeypatch.setattr(sys, "stdin", p)
    return p


@pytest.fixture
def terminal(prompts):
    """`prompts`, with stdin and stdout both terminals (show-key needs that)."""
    prompts.tty = prompts.stdout_tty = True
    return prompts


def _run(capsys, *argv):
    with pytest.MonkeyPatch.context() as mp:
        if getattr(sys.stdin, "stdout_tty", False):
            # Patched here, during the call: capsys's stdout is not yet in place while fixtures are set up.
            mp.setattr(sys.stdout, "isatty", lambda: True)
        code = cli.main(["ring", *argv])
    out, err = capsys.readouterr()
    return code, out, err


def _keys_file(env) -> Path:
    return Path(env.data_dir) / "ring_keys.json"


def _devices_file(env) -> Path:
    return Path(env.data_dir) / "ring_devices.json"


def _role(env):
    path = Path(env.data_dir) / "instance_role"
    return path.read_text() if path.exists() else None


# --- root --------------------------------------------------------------------------------------------

@pytest.mark.parametrize("argv", [
    ("show-key", SERIAL), ("set-key", SERIAL), ("set-key", SERIAL, "--replace"), ("confirm-key", SERIAL),
    ("init-role", "scratch"), ("add-device", "phone", "--cert-sha1", CERT), ("revoke-device", "phone"),
])
def test_commands_that_touch_the_data_directory_refuse_to_run_as_root(env, prompts, capsys, monkeypatch, argv):
    keys.escrow(SERIAL, KEY_A, keys.CLI_DEVICE_ID)
    devices.create_device("phone", cert_sha1=CERT)
    env.set_role(None)
    before = (_keys_file(env).read_bytes(), _devices_file(env).read_bytes())
    monkeypatch.setattr(os, "geteuid", lambda: 0)
    prompts.secret, prompts.plain = [KEY_A.hex()] * 2, [SERIAL]  # answers that would succeed

    code, out, err = _run(capsys, *argv)
    assert code == 1
    assert "root" in err
    assert prompts.asked == []  # refused before asking anything
    assert (_keys_file(env).read_bytes(), _devices_file(env).read_bytes()) == before
    assert _role(env) is None
    _assert_no_material(out + err, KEY_A)


# --- init-role -------------------------------------------------------------------------------------

def test_init_role_writes_the_marker_once(env, capsys):
    env.set_role(None)
    code, out, _ = _run(capsys, "init-role", "scratch")
    assert code == 0 and "scratch" in out
    assert _role(env).strip() == "scratch"
    code, _, err = _run(capsys, "init-role", "live")
    assert code == 1 and "scratch" in err
    assert _role(env).strip() == "scratch"
    assert _run(capsys, "init-role", "scratch")[0] == 0


def test_init_role_accepts_only_live_or_scratch(env, capsys):
    env.set_role(None)
    with pytest.raises(SystemExit) as raised:
        cli.main(["ring", "init-role", "staging"])
    assert raised.value.code == 2
    assert _role(env) is None


# --- set-key ---------------------------------------------------------------------------------------

@pytest.mark.parametrize("typed", [
    KEY_A.hex(), KEY_A.hex().upper(), _grouped(KEY_A), _grouped(KEY_A, "-"), "  " + _grouped(KEY_A).upper() + " ",
])
def test_set_key_stores_a_key_typed_twice_at_a_no_echo_prompt(env, prompts, capsys, typed):
    prompts.secret = [typed, KEY_A.hex()]
    code, out, err = _run(capsys, "set-key", SERIAL)
    assert code == 0
    assert [kind for kind, _ in prompts.asked] == ["secret", "secret"]
    s = keys.summary(SERIAL)
    assert s.escrowed and s.fingerprint == keys.fingerprint(KEY_A)
    assert keys.fingerprint(KEY_A) in out
    assert json.loads(_keys_file(env).read_text())["rings"][SERIAL]["device_id"] == "cli"
    assert stat.S_IMODE(_keys_file(env).stat().st_mode) == 0o600
    _assert_no_material(out + err, KEY_A)


def test_set_key_refuses_a_second_key_without_replace_before_asking(env, prompts, capsys):
    keys.escrow(SERIAL, KEY_A, "abcd1234")
    before = _keys_file(env).read_bytes()
    code, out, err = _run(capsys, "set-key", SERIAL)
    assert code == 1 and "--replace" in err
    assert prompts.asked == []
    assert _keys_file(env).read_bytes() == before
    _assert_no_material(out + err, KEY_A)


def test_set_key_of_the_same_key_without_replace_is_refused_too(env, prompts, capsys):
    keys.escrow(SERIAL, KEY_A, "abcd1234")
    before = _keys_file(env).read_bytes()
    assert _run(capsys, "set-key", SERIAL)[0] == 1
    assert _keys_file(env).read_bytes() == before


def test_set_key_replace_keeps_the_old_key_as_previous(env, prompts, capsys):
    keys.escrow(SERIAL, KEY_A, "abcd1234")
    keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), True)
    prompts.secret = [KEY_B.hex(), _grouped(KEY_B)]
    code, out, err = _run(capsys, "set-key", SERIAL, "--replace")
    assert code == 0
    listed = keys.all_keys(SERIAL)
    assert [(k["current"], k["key_hex"]) for k in listed] == [(True, KEY_B.hex()), (False, KEY_A.hex())]
    s = keys.summary(SERIAL)
    assert s.fingerprint == keys.fingerprint(KEY_B) and not s.verified and not s.offline_copy_confirmed
    assert "previous" in out
    _assert_no_material(out + err, KEY_A, KEY_B)


def test_set_key_replace_with_no_key_stored_stores_it(env, prompts, capsys):
    prompts.secret = [KEY_A.hex()] * 2
    assert _run(capsys, "set-key", SERIAL, "--replace")[0] == 0
    assert keys.summary(SERIAL).fingerprint == keys.fingerprint(KEY_A)


@pytest.mark.parametrize("first, second", [
    (KEY_A.hex(), KEY_B.hex()),                 # the two entries differ
    (KEY_A.hex()[:-1], KEY_A.hex()[:-1]),       # 31 characters
    (KEY_A.hex() + "0", KEY_A.hex() + "0"),     # 33 characters
    ("g" * 32, "g" * 32),                       # not hex
    (KEY_A.hex()[:30] + "é1", KEY_A.hex()[:30] + "é1"),
    ("", ""),
])
def test_set_key_stores_nothing_for_a_bad_entry_and_does_not_echo_it(env, prompts, capsys, first, second):
    prompts.secret = [first, second]
    code, out, err = _run(capsys, "set-key", SERIAL)
    assert code == 1
    assert not _keys_file(env).exists()
    _assert_no_material(out + err, KEY_A, KEY_B)
    if len(first) >= 8:
        assert first[:8] not in out + err


@pytest.mark.parametrize("command", ["set-key", "show-key", "confirm-key"])
@pytest.mark.parametrize("serial", ["AB-1", "A" * 33, "ring_1"])
def test_key_commands_refuse_a_bad_serial_before_asking(env, terminal, capsys, command, serial):
    prompts = terminal
    code, _, err = _run(capsys, command, serial)
    assert code == 1 and "serial" in err
    assert prompts.asked == []
    assert not _keys_file(env).exists()


def test_set_key_reports_a_malformed_key_file_and_leaves_it(env, prompts, capsys):
    _keys_file(env).write_text('{"version": 1, "rings": []}')
    code, _, err = _run(capsys, "set-key", SERIAL, "--replace")
    assert code == 1 and "ring_keys.json" in err
    assert prompts.asked == []
    assert _keys_file(env).read_text() == '{"version": 1, "rings": []}'


# --- show-key --------------------------------------------------------------------------------------

def test_show_key_prints_every_key_after_the_serial_is_typed(env, terminal, capsys):
    prompts = terminal
    keys.escrow(SERIAL, KEY_A, "abcd1234")
    keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), True)
    keys.replace(SERIAL, KEY_B)
    keys.replace(SERIAL, KEY_C)
    prompts.plain = [SERIAL]
    code, out, err = _run(capsys, "show-key", SERIAL)
    assert code == 0
    assert [kind for kind, _ in prompts.asked] == ["plain"]  # a typed confirmation, not a no-echo prompt
    assert SERIAL in err  # the prompt names the serial to type
    lines = out.splitlines()
    shown = [line for line in lines if line.startswith(("current key", "previous key"))]
    assert shown == [
        f"current key   {_grouped(KEY_C)}", f"previous key  {_grouped(KEY_B)}", f"previous key  {_grouped(KEY_A)}",
    ]
    for k in (KEY_A, KEY_B, KEY_C):
        assert keys.fingerprint(k) in out
    assert "replaced" in out
    _assert_no_material(err, KEY_A, KEY_B, KEY_C)  # keys go to stdout only


def test_show_key_prints_a_pending_key_labelled_not_proven(env, terminal, capsys):
    """Amendment 29 section 7.1: a re-pair's key not yet proven on the ring, after the current one."""
    prompts = terminal
    keys.escrow(SERIAL, KEY_A, "abcd1234")
    keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), True)
    keys.replace(SERIAL, KEY_B)
    keys.escrow_pending(SERIAL, KEY_C, "bcde2345")
    prompts.plain = [SERIAL]
    code, out, err = _run(capsys, "show-key", SERIAL)
    assert code == 0
    lines = out.splitlines()
    shown = [line for line in lines if line.startswith(("current key", "pending key", "previous key"))]
    assert shown == [
        f"current key   {_grouped(KEY_B)}", f"pending key   {_grouped(KEY_C)}", f"previous key  {_grouped(KEY_A)}",
    ]
    at = lines.index(f"pending key   {_grouped(KEY_C)}")
    assert lines[at + 1] == f"  fingerprint {keys.fingerprint(KEY_C)}"
    assert lines[at + 2].startswith("  set         ") and lines[at + 2].endswith(" by device bcde2345")
    assert lines[at + 3] == "  pending, not proven on the ring"
    _assert_no_material(err, KEY_A, KEY_B, KEY_C)


@pytest.mark.parametrize("answer", ["", "ring0001", "RING0002", "yes", "y", None])
def test_show_key_without_the_typed_serial_shows_nothing(env, terminal, capsys, answer):
    prompts = terminal
    keys.escrow(SERIAL, KEY_A, "abcd1234")
    prompts.plain = [answer]
    code, out, err = _run(capsys, "show-key", SERIAL)
    assert code == (130 if answer is None else 1)
    _assert_no_material(out + err, KEY_A)


def test_show_key_with_no_key_stored_asks_nothing(env, terminal, capsys):
    prompts = terminal
    keys.escrow("OTHER", KEY_A, "abcd1234")
    code, out, err = _run(capsys, "show-key", SERIAL)
    assert code == 1 and "No key" in err
    assert prompts.asked == []
    _assert_no_material(out + err, KEY_A)


def test_show_key_with_a_malformed_key_file_shows_nothing(env, terminal, capsys):
    content = json.dumps({"version": 1, "rings": {SERIAL: {"key_hex": KEY_A.hex()}}})
    _keys_file(env).write_text(content)
    code, out, err = _run(capsys, "show-key", SERIAL)
    assert code == 1 and "ring_keys.json" in err
    _assert_no_material(out + err, KEY_A)
    assert _keys_file(env).read_text() == content


@pytest.mark.parametrize("stdin_tty, stdout_tty", [(False, True), (True, False), (False, False)])
def test_show_key_refuses_unless_input_and_output_are_a_terminal(env, prompts, capsys, stdin_tty, stdout_tty):
    """A confirmation from a pipe proves nobody is watching, and keys must not land in a file by accident."""
    keys.escrow(SERIAL, KEY_A, "abcd1234")
    prompts.tty, prompts.stdout_tty = stdin_tty, stdout_tty
    prompts.plain = [SERIAL]
    code, out, err = _run(capsys, "show-key", SERIAL)
    assert code == 1 and "terminal" in err
    assert prompts.asked == []
    _assert_no_material(out + err, KEY_A)


def test_set_key_and_confirm_key_accept_piped_input(env, prompts, capsys):
    assert not sys.stdin.isatty()
    prompts.secret = [KEY_A.hex(), KEY_A.hex(), KEY_A.hex()]
    assert _run(capsys, "set-key", SERIAL)[0] == 0
    assert _run(capsys, "confirm-key", SERIAL)[0] == 0
    assert keys.summary(SERIAL).offline_copy_confirmed


# --- confirm-key -----------------------------------------------------------------------------------

def test_confirm_key_marks_the_offline_copy_when_the_typed_key_matches(env, prompts, capsys):
    keys.escrow(SERIAL, KEY_A, "abcd1234")
    prompts.secret = [_grouped(KEY_A).upper()]
    code, out, err = _run(capsys, "confirm-key", SERIAL)
    assert code == 0
    assert [kind for kind, _ in prompts.asked] == ["secret"]
    s = keys.summary(SERIAL)
    assert s.offline_copy_confirmed and not s.verified
    assert keys.fingerprint(KEY_A) in out
    _assert_no_material(out + err, KEY_A)


@pytest.mark.parametrize("typed", [KEY_B.hex(), KEY_A.hex()[:-1] + "0", KEY_A.hex()[:-1], "", "x" * 32])
def test_confirm_key_with_another_key_confirms_nothing(env, prompts, capsys, typed):
    keys.escrow(SERIAL, KEY_A, "abcd1234")
    before = _keys_file(env).read_bytes()
    prompts.secret = [typed]
    code, out, err = _run(capsys, "confirm-key", SERIAL)
    assert code == 1 and "not confirmed" in err
    assert _keys_file(env).read_bytes() == before
    _assert_no_material(out + err, KEY_A, KEY_B)


def test_confirm_key_compares_with_the_current_key_only(env, prompts, capsys):
    keys.escrow(SERIAL, KEY_A, "abcd1234")
    keys.replace(SERIAL, KEY_B)
    prompts.secret = [KEY_A.hex()]
    assert _run(capsys, "confirm-key", SERIAL)[0] == 1
    assert not keys.summary(SERIAL).offline_copy_confirmed


def test_confirm_key_with_no_key_stored_asks_nothing(env, prompts, capsys):
    code, _, err = _run(capsys, "confirm-key", SERIAL)
    assert code == 1 and "No key" in err
    assert prompts.asked == []


def test_confirm_key_when_the_key_was_replaced_while_the_owner_typed(env, prompts, capsys, monkeypatch):
    """The comparison is made under the lock against the key stored then, not the one seen before asking."""
    keys.escrow(SERIAL, KEY_A, "abcd1234")

    def replace_then_answer(prompt="", stream=None):
        _assert_no_lock_held(env.data_dir)
        keys.replace(SERIAL, KEY_B)
        return KEY_A.hex()

    monkeypatch.setattr(getpass, "getpass", replace_then_answer)
    code, _, err = _run(capsys, "confirm-key", SERIAL)
    assert code == 1
    assert not keys.summary(SERIAL).offline_copy_confirmed


def test_confirm_key_leaves_the_comparison_to_keys(env, prompts, capsys, monkeypatch):
    """The typed key's hash goes to keys.mark_offline_confirmed, which compares it under the file lock."""
    keys.escrow(SERIAL, KEY_A, "abcd1234")
    calls = []
    real = keys.mark_offline_confirmed

    def spy(serial, key_sha256=None):
        calls.append((serial, key_sha256))
        return real(serial, key_sha256)

    monkeypatch.setattr(keys, "mark_offline_confirmed", spy)
    prompts.secret = [KEY_A.hex()]
    assert _run(capsys, "confirm-key", SERIAL)[0] == 0
    assert calls == [(SERIAL, keys.key_sha256(KEY_A))]


# --- add-device ------------------------------------------------------------------------------------

def test_add_device_on_a_live_instance_needs_cert_sha1(env, capsys):
    code, out, err = _run(capsys, "add-device", "phone")
    assert code == 1 and "live" in err
    assert not _devices_file(env).exists()
    assert "cor1_" not in out + err


def test_add_device_prints_the_token_once(env, capsys):
    code, out, _ = _run(capsys, "add-device", "phone", "--cert-sha1", CERT.upper())
    assert code == 0
    tokens = [word for word in out.split() if word.startswith("cor1_")]
    assert len(tokens) == 1
    device_id = devices.verify(tokens[0], CERT)
    assert device_id is not None and device_id in out
    assert devices.list_devices()[0]["cert_sha1"] == CERT


def test_add_device_on_scratch_needs_no_cert_and_with_no_role_is_refused(env, capsys):
    env.set_role("scratch")
    code, out, _ = _run(capsys, "add-device", "rehearsal")
    assert code == 0 and "cor1_" in out
    env.set_role(None)
    code, _, err = _run(capsys, "add-device", "other", "--cert-sha1", CERT)
    assert code == 1 and "init-role" in err
    assert [d["name"] for d in devices.list_devices()] == ["rehearsal"]


def test_add_device_refuses_a_bad_name_or_fingerprint(env, capsys):
    assert _run(capsys, "add-device", "Phone", "--cert-sha1", CERT)[0] == 1
    assert _run(capsys, "add-device", "phone", "--cert-sha1", CERT[:-1])[0] == 1
    assert not _devices_file(env).exists()


@pytest.fixture
def pki(tmp_path):
    """A made-up PKI directory: ca.crt, ca.key, devices/phone.p12 and devices/phone.password."""
    (tmp_path / "devices").mkdir()
    (tmp_path / "ca.crt").write_text(_pem("CERTIFICATE", FAKE_CA_DER))
    (tmp_path / "ca.key").write_text(_pem("PRIVATE KEY", b"\x30\x82\x04\xbe" + b"made-up private key" * 8))
    (tmp_path / "devices" / "phone.p12").write_bytes(FAKE_P12)
    (tmp_path / "devices" / "phone.password").write_text(PASSPHRASE + "\n")
    out_dir = tmp_path / "out"
    out_dir.mkdir(mode=0o700)
    return tmp_path


def _bundle_args(pki, **changes):
    options = {
        "--p12": str(pki / "devices" / "phone.p12"), "--ca": str(pki / "ca.crt"),
        "--url": "https://oura.example.net:8443", "--bundle-out": str(pki / "out" / "phone.ouraring"),
    }
    options.update(changes)
    args = ["add-device", "phone", "--cert-sha1", CERT]
    for option, value in options.items():
        if value is not None:
            args += [option, value]
    return args


def test_the_bundle_has_exactly_the_six_fields_and_no_passphrase(env, capsys, pki):
    code, out, err = _run(capsys, *_bundle_args(pki))
    assert code == 0
    path = pki / "out" / "phone.ouraring"
    assert stat.S_IMODE(path.stat().st_mode) == 0o600
    text = path.read_text(encoding="utf-8")
    bundle = json.loads(text)
    assert set(bundle) == {"v", "name", "base_url", "ca_der_b64", "p12_b64", "token"}
    assert bundle["v"] == 1 and bundle["name"] == "phone"
    assert bundle["base_url"] == "https://oura.example.net:8443"
    assert base64.b64decode(bundle["ca_der_b64"], validate=True) == FAKE_CA_DER
    assert base64.b64decode(bundle["p12_b64"], validate=True) == FAKE_P12
    assert devices.verify(bundle["token"], CERT) is not None
    assert PASSPHRASE not in text and not any("pass" in field.lower() for field in bundle)
    # The token is in the bundle only, not on the terminal.
    assert bundle["token"] not in out + err and "cor1_" not in out + err
    assert str(path) in out


@pytest.mark.parametrize("url, base_url", [
    ("https://10.0.0.5:27443/", "https://10.0.0.5:27443"),
    ("https://oura.example.net", "https://oura.example.net"),
    ("HTTPS://Oura.Example.NET:8443", "https://Oura.Example.NET:8443"),
    ("https://[::1]:8443", "https://[::1]:8443"),
    ("https://[2001:db8::7]", "https://[2001:db8::7]"),
    ("https://a-b.c0.example:65535", "https://a-b.c0.example:65535"),
])
def test_the_bundle_base_url(env, capsys, pki, url, base_url):
    assert _run(capsys, *_bundle_args(pki, **{"--url": url}))[0] == 0
    bundle = json.loads((pki / "out" / "phone.ouraring").read_text())
    assert bundle["base_url"] == base_url


@pytest.mark.parametrize("changes", [
    {"--p12": None}, {"--ca": None}, {"--url": None}, {"--bundle-out": None},
    {"--url": "http://oura.example.net:8443"},
    {"--url": "https://oura.example.net:8443/api"},
    {"--url": "https://user@oura.example.net:8443"},
    {"--url": "https://oura.example.net:8443?x=1"},
    {"--url": "https://oura.example.net:99999"},
    {"--url": "https://"},
    {"--url": "oura.example.net:8443"},
    {"--url": "https://oura.exa mple.net"},
    {"--url": "https://oura.example.net\n:8443"},
    {"--url": "https://oura.example.net:"},          # an empty port
    {"--url": "https://oura.example.net:08443"},     # a leading zero
    {"--url": "https://oura.example.net:0"},
    {"--url": "https://oura.example.net:65536"},
    {"--url": "https://oura.example.net:84a3"},
    {"--url": "https://-oura.example.net:8443"},     # a label starting with '-'
    {"--url": "https://oura.-example.net:8443"},
    {"--url": "https://oura-.example.net:8443"},
    {"--url": "https://oura\\x.example.net:8443"},  # a backslash
    {"--url": "https://oura.example.net\\:8443"},
    {"--url": "https://oura_x.example.net:8443"},
    {"--url": "https://oura..example.net:8443"},
    {"--url": "https://oura.example.net.:8443"},
    {"--url": "https://:8443"},
    {"--url": "https://010.0.0.5:8443"},
    {"--url": "https://256.0.0.1:8443"},
    {"--url": "https://::1:8443"},
    {"--url": "https://[::1:8443"},
    {"--url": "https://[::1]8443"},
    {"--url": "https://[fe80::1%eth0]:8443"},
    {"--url": "https://[oura.example.net]:8443"},
    {"--ca": "CA_KEY"},          # the CA's private key instead of its certificate
    {"--ca": "CA_AND_KEY"},      # a certificate followed by a key
    {"--ca": "TWO_CERTS"},
    {"--ca": "DER"},             # not PEM
    {"--ca": "MISSING"},
    {"--p12": "PEM_P12"},
    {"--p12": "EMPTY"},
])
def test_a_bad_bundle_option_adds_no_device(env, capsys, pki, changes):
    files = {
        "CA_KEY": pki / "ca.key",
        "CA_AND_KEY": pki / "ca-and-key.pem",
        "TWO_CERTS": pki / "two.pem",
        "DER": pki / "ca.der",
        "MISSING": pki / "missing.crt",
        "PEM_P12": pki / "p12.pem",
        "EMPTY": pki / "empty.p12",
    }
    files["CA_AND_KEY"].write_text((pki / "ca.crt").read_text() + (pki / "ca.key").read_text())
    files["TWO_CERTS"].write_text((pki / "ca.crt").read_text() * 2)
    files["DER"].write_bytes(FAKE_CA_DER)
    files["PEM_P12"].write_text(_pem("PKCS12", FAKE_P12))
    files["EMPTY"].write_bytes(b"")
    changes = {k: (str(files[v]) if v in files else v) for k, v in changes.items()}
    code, out, err = _run(capsys, *_bundle_args(pki, **changes))
    assert code == 1
    assert not _devices_file(env).exists()
    assert not (pki / "out" / "phone.ouraring").exists()
    assert "made-up private key" not in out + err


def test_a_bundle_is_never_written_over_a_file(env, capsys, pki):
    target = pki / "out" / "phone.ouraring"
    target.write_text("keep me")
    code, _, err = _run(capsys, *_bundle_args(pki))
    assert code == 1 and "exists" in err
    assert target.read_text() == "keep me"
    assert not _devices_file(env).exists()


def test_a_bundle_is_never_written_through_a_symlink(env, capsys, pki):
    elsewhere = pki / "elsewhere"
    (pki / "out" / "phone.ouraring").symlink_to(elsewhere)
    assert _run(capsys, *_bundle_args(pki))[0] == 1
    assert not elsewhere.exists()
    assert not _devices_file(env).exists()


def test_when_the_bundle_cannot_be_written_the_new_device_is_revoked(env, capsys, pki, monkeypatch):
    def disk_full(path, text):
        raise OSError(28, "No space left on device")

    monkeypatch.setattr(cli, "_write_new_private_file", disk_full)
    code, out, err = _run(capsys, *_bundle_args(pki))
    assert code == 1 and "revoked" in err
    assert "cor1_" not in out + err
    listed = devices.list_devices()
    assert [(d["name"], d["revoked"]) for d in listed] == [("phone", True)]


# --- list-devices and revoke-device ----------------------------------------------------------------

def test_revoke_device_exit_codes(env, capsys):
    env.set_role("scratch")
    _, token = devices.create_device("phone")
    code, out, _ = _run(capsys, "revoke-device", "phone")
    assert code == 0 and "revoked" in out
    assert devices.verify(token, None) is None
    assert _run(capsys, "revoke-device", "phone")[0] == 0  # already revoked: still revoked
    assert _run(capsys, "revoke-device", "nobody")[0] == 3
    assert _run(capsys, "revoke-device", "Not-A-Name")[0] == 3


def test_revoke_device_with_a_malformed_device_file_is_an_error_not_3(env, capsys):
    _devices_file(env).write_text("{")
    code, _, err = _run(capsys, "revoke-device", "phone")
    assert code == 1 and "ring_devices.json" in err
    assert _devices_file(env).read_text() == "{"


def test_list_devices_never_shows_a_token_or_its_hash(env, capsys):
    _, token = devices.create_device("phone", cert_sha1=CERT)
    env.set_role("scratch")
    devices.create_device("rehearsal")
    devices.revoke_device("rehearsal")
    code, out, _ = _run(capsys, "list-devices")
    assert code == 0
    assert "phone" in out and "rehearsal" in out and CERT in out and "revoked" in out
    stored = json.loads(_devices_file(env).read_text())
    for entry in stored["devices"].values():
        assert entry["token_sha256"] not in out
    assert token not in out and "cor1_" not in out


def test_list_devices_with_none_and_with_a_malformed_file(env, capsys):
    assert _run(capsys, "list-devices")[:2] == (0, "No device tokens.\n")
    _devices_file(env).write_text("[]")
    assert _run(capsys, "list-devices")[0] == 1


# --- as a separate process --------------------------------------------------------------------------

def test_the_commands_run_as_a_module_against_the_given_data_directory(tmp_path):
    """The entry point B2's script calls, with its exit codes, on a data directory of its own."""
    data_dir = tmp_path / "scratch-data"
    child = dict(os.environ, CRACKED_OURA_DATA_DIR=str(data_dir), PYTHONPATH=str(REPO_ROOT))

    def run(*argv):
        return subprocess.run([sys.executable, "-m", "backend.src.cli", "ring", *argv], cwd=REPO_ROOT, env=child,
                              stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120)

    assert run("add-device", "rehearsal").returncode == 1  # no role yet
    assert run("init-role", "scratch").returncode == 0
    made = run("add-device", "rehearsal")
    assert made.returncode == 0 and "cor1_" in made.stdout
    assert run("revoke-device", "nobody").returncode == 3
    assert run("revoke-device", "rehearsal").returncode == 0
    assert (data_dir / "instance_role").read_text().strip() == "scratch"
    assert stat.S_IMODE((data_dir / "ring_devices.json").stat().st_mode) == 0o600


def _child_env(data_dir) -> dict:
    return dict(os.environ, CRACKED_OURA_DATA_DIR=str(data_dir), PYTHONPATH=str(REPO_ROOT))


# Runs the CLI as root would: geteuid is 0 before any backend module is imported. Exit 99 means the
# database module was imported (it creates oura_database.db when it loads).
_AS_ROOT = r"""
import os, sys
os.geteuid = lambda: 0
from backend.src import cli
code = cli.main(sys.argv[1:])
sys.exit(99 if "backend.src.database" in sys.modules else code)
"""


@pytest.mark.parametrize("argv", [
    ("show-key", SERIAL), ("set-key", SERIAL), ("set-key", SERIAL, "--replace"), ("confirm-key", SERIAL),
    ("init-role", "scratch"), ("add-device", "phone", "--cert-sha1", CERT), ("revoke-device", "phone"),
    ("grant-dashboard", "phone"),
])
def test_a_command_refused_to_root_leaves_the_data_directory_empty(tmp_path, argv):
    data_dir = tmp_path / "data"
    data_dir.mkdir(mode=0o700)
    done = subprocess.run([sys.executable, "-c", _AS_ROOT, "ring", *argv], cwd=REPO_ROOT, env=_child_env(data_dir),
                          stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120)
    assert done.returncode == 1, done.stderr
    assert "root" in done.stderr
    assert list(data_dir.iterdir()) == []


@pytest.mark.parametrize("argv, stdin, files", [
    (("status",), "", set()),
    (("revoke-sessions",), "", {"auth.json"}),
    (("set-password", "--stdin"), "made-up-Passphrase-for-tests-4471\n", {"auth.json"}),
    (("-h",), "", None),           # None: the data directory is not even created
    (("ring", "-h"), "", None),
    (("ring", "init-role"), "", None),   # an argument error
])
def test_the_older_commands_leave_the_files_they_left_before_wp2k(tmp_path, argv, stdin, files):
    """At b034830 these created no database file; importing cli must not create one either."""
    data_dir = tmp_path / "fresh"
    subprocess.run([sys.executable, "-m", "backend.src.cli", *argv], cwd=REPO_ROOT, env=_child_env(data_dir),
                   input=stdin, capture_output=True, text=True, timeout=120)
    if files is None:
        assert not data_dir.exists()
    else:
        assert {p.name for p in data_dir.iterdir()} == files


def test_show_key_with_piped_input_and_output_prints_no_key(tmp_path):
    """The real streams of a separate process: the serial is piped in and stdout is a pipe."""
    data_dir = tmp_path / "data"
    store = (f"from backend.src.ring import keys; keys.escrow({SERIAL!r}, bytes.fromhex({KEY_A.hex()!r}), 'cli')")
    subprocess.run([sys.executable, "-c", store], cwd=REPO_ROOT, env=_child_env(data_dir), check=True, timeout=120)
    done = subprocess.run([sys.executable, "-m", "backend.src.cli", "ring", "show-key", SERIAL], cwd=REPO_ROOT,
                          env=_child_env(data_dir), input=SERIAL + "\n", capture_output=True, text=True, timeout=120)
    assert done.returncode == 1 and "terminal" in done.stderr
    _assert_no_material(done.stdout + done.stderr, KEY_A)


def test_set_key_when_another_key_was_stored_while_the_owner_typed(env, prompts, capsys, monkeypatch):
    """Review mutant C12: the check before asking saw no key; the escrow after it raises KeyExists."""
    answers = [KEY_A.hex(), KEY_A.hex()]

    def escrowed_meanwhile(prompt="", stream=None):
        _assert_no_lock_held(env.data_dir)
        if not keys.summary(SERIAL).escrowed:
            keys.escrow(SERIAL, KEY_B, "abcd1234")  # the app escrows its key while the owner types
        return answers.pop(0)

    monkeypatch.setattr(getpass, "getpass", escrowed_meanwhile)
    code, out, err = _run(capsys, "set-key", SERIAL)
    assert code == 1 and "meantime" in err and "--replace" in err
    assert [k["key_hex"] for k in keys.all_keys(SERIAL)] == [KEY_B.hex()]
    _assert_no_material(out + err, KEY_A, KEY_B)


def test_set_key_replace_with_the_stored_key_replaces_nothing_and_says_so(env, prompts, capsys):
    keys.escrow(SERIAL, KEY_A, "abcd1234")
    before = _keys_file(env).read_bytes()
    prompts.secret = [KEY_A.hex(), KEY_A.hex()]
    code, out, err = _run(capsys, "set-key", SERIAL, "--replace")
    assert code == 0
    assert "previous" not in out and "replaced" not in out
    assert _keys_file(env).read_bytes() == before
    _assert_no_material(out + err, KEY_A)


def test_set_key_replace_names_the_key_it_moved(env, prompts, capsys):
    keys.escrow(SERIAL, KEY_A, "abcd1234")
    prompts.secret = [KEY_B.hex(), KEY_B.hex()]
    code, out, _ = _run(capsys, "set-key", SERIAL, "--replace")
    assert code == 0
    assert f"replaced (fingerprint {keys.fingerprint(KEY_A)})" in out
