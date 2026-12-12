"""Ring key custody (design C; a1 C-1, I1-1 WP2k; C3-A4): backend/src/ring/keys.py.

Every key here is made up, except the shared test vector of design C.

The key of design C's shared vector (4431967d...) is test data from open_oura, https://github.com/Th0rgal/open_oura
at commit e57c43c, crates/oura-link/src/client.rs:943, used under its licence:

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
import dataclasses
import errno
import json
import logging
import os
import stat
import subprocess
import sys
import threading
import time
from pathlib import Path

import pytest

from backend.src.ring import devices, keys
from conftest import call_without_blocking, plant_special_file

REPO_ROOT = Path(__file__).resolve().parents[2]

# Design C, "Key hashes": the vector both teams test.
VECTOR_KEY = bytes.fromhex("4431967d8bacc2659743142b68391d9a")
VECTOR_SHA256 = "bdf60c75ce75c838145176c02d80c213148a23fbea90f47c30a5404497f16a3f"
VECTOR_FINGERPRINT = "bdf60c75ce75c838"

KEY_A = bytes.fromhex("00112233445566778899aabbccddeeff")
KEY_B = bytes.fromhex("ffeeddccbbaa99887766554433221100")
KEY_C = bytes.fromhex("0f1e2d3c4b5a69788796a5b4c3d2e1f0")
SERIAL = "RING0001"
DEVICE = "abcd1234"

T1 = 1_800_000_000_123  # 2027-01-15T08:00:00.123Z
T2 = T1 + 60_000
T3 = T2 + 60_000


@pytest.fixture
def env(ring_env):
    return ring_env


@pytest.fixture
def clock(monkeypatch):
    """Sets the time keys.py sees: clock(ms)."""
    def set_time(ms):
        monkeypatch.setattr(keys, "_now_ms", lambda: ms)
    set_time(T1)
    return set_time


def _file(env) -> Path:
    return Path(env.data_dir) / "ring_keys.json"


def _lock(env) -> Path:
    return Path(env.data_dir) / "ring_keys.json.lock"


def _read(env) -> dict:
    return json.loads(_file(env).read_text(encoding="utf-8"))


def _material(*ks):
    """
    Each key's hex and its 8-character pieces at every 4th character: none of them may appear where a key must not.
    Never a shorter piece: 4 hex digits such as "1100" turn up in the numbers of a stat (inode, mtime_ns).
    """
    out = []
    for k in ks:
        h = k.hex()
        out += [h] + [h[i:i + 8] for i in range(0, 25, 4)]
    return out


def _assert_no_material(text, *ks):
    for piece in _material(*ks):
        assert piece not in text, "key material found"


# --- hashes ----------------------------------------------------------------------------------------

def test_the_shared_vector_of_design_c(env):
    assert keys.key_sha256(VECTOR_KEY) == VECTOR_SHA256
    assert keys.fingerprint(VECTOR_KEY) == VECTOR_FINGERPRINT
    keys.escrow(SERIAL, VECTOR_KEY, DEVICE)
    assert keys.summary(SERIAL).fingerprint == VECTOR_FINGERPRINT
    keys.mark_verified(SERIAL, VECTOR_SHA256, False)
    assert keys.summary(SERIAL).verified is True


@pytest.mark.parametrize("bad", [b"", KEY_A[:15], KEY_A + b"\x00", KEY_A.hex(), None, list(KEY_A)])
def test_key_sha256_takes_16_bytes_only(bad):
    with pytest.raises(keys.KeyStoreError) as raised:
        keys.key_sha256(bad)
    _assert_no_material(str(raised.value), KEY_A)


# --- escrow --------------------------------------------------------------------------------------

def test_escrow_writes_the_documented_file_with_mode_0600(env, clock):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    assert stat.S_IMODE(_file(env).stat().st_mode) == 0o600
    assert _read(env) == {"version": 1, "rings": {SERIAL: {
        "key_hex": KEY_A.hex(), "set_at": "2027-01-15T08:00:00.123+00:00", "device_id": DEVICE,
        "verified_at": None, "offline_copy_confirmed_at": None, "previous": [],
    }}}


def test_the_file_stays_0600_through_every_write(env, clock):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    os.chmod(_file(env), 0o644)  # widened by hand: the next write narrows it again
    keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), True)
    assert stat.S_IMODE(_file(env).stat().st_mode) == 0o600
    keys.replace(SERIAL, KEY_B)
    assert stat.S_IMODE(_file(env).stat().st_mode) == 0o600
    keys.mark_offline_confirmed(SERIAL)
    assert stat.S_IMODE(_file(env).stat().st_mode) == 0o600
    assert not [p for p in Path(env.data_dir).iterdir() if p.name.endswith(".tmp")]


def test_escrow_of_the_same_key_changes_nothing(env, clock):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    before, inode = _file(env).read_bytes(), _file(env).stat().st_ino
    clock(T2)
    keys.escrow(SERIAL, KEY_A, "0000ffff")
    assert _file(env).read_bytes() == before
    assert _file(env).stat().st_ino == inode  # not rewritten


def test_a_second_different_key_raises_key_exists_and_changes_nothing(env, clock):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), True)
    before = _file(env).read_bytes()
    for second in (KEY_B, VECTOR_KEY):
        with pytest.raises(keys.KeyExists) as raised:
            keys.escrow(SERIAL, second, DEVICE)
        _assert_no_material(str(raised.value), KEY_A, second)
    assert _file(env).read_bytes() == before
    assert keys.summary(SERIAL).fingerprint == keys.fingerprint(KEY_A)


def test_escrow_keeps_each_serial_separate(env):
    keys.escrow("RINGA", KEY_A, DEVICE)
    keys.escrow("RINGB", KEY_B, DEVICE)
    keys.escrow("ringa", KEY_C, DEVICE)  # serials are case-sensitive
    assert keys.summary("RINGA").fingerprint == keys.fingerprint(KEY_A)
    assert keys.summary("RINGB").fingerprint == keys.fingerprint(KEY_B)
    assert keys.summary("ringa").fingerprint == keys.fingerprint(KEY_C)


@pytest.mark.parametrize("serial", ["", "A" * 33, "AB-1", "AB_1", "AB 1", "ABC\n", "é", None, 5])
def test_a_bad_serial_is_refused_and_nothing_is_written(env, serial):
    for call in (
        lambda: keys.escrow(serial, KEY_A, DEVICE),
        lambda: keys.replace(serial, KEY_A),
        lambda: keys.mark_verified(serial, keys.key_sha256(KEY_A), True),
        lambda: keys.mark_offline_confirmed(serial),
        lambda: keys.summary(serial),
        lambda: keys.all_keys(serial),
    ):
        with pytest.raises(keys.KeyStoreError):
            call()
    assert not _file(env).exists()


def test_a_serial_of_32_characters_is_accepted(env):
    keys.escrow("Z" * 32, KEY_A, DEVICE)
    assert keys.summary("Z" * 32).escrowed


@pytest.mark.parametrize("bad", [KEY_A[:15], KEY_A + b"\x00", KEY_A.hex(), KEY_A.hex().encode(), None, 7])
def test_a_key_that_is_not_16_bytes_is_refused_and_nothing_is_written(env, bad):
    with pytest.raises(keys.KeyStoreError) as raised:
        keys.escrow(SERIAL, bad, DEVICE)
    _assert_no_material(str(raised.value), KEY_A)
    with pytest.raises(keys.KeyStoreError):
        keys.replace(SERIAL, bad)
    assert not _file(env).exists()


@pytest.mark.parametrize("device_id", ["", "ABCD1234", "abcd123", "abcd12345", "phone", None, 7])
def test_escrow_needs_a_device_id(env, device_id):
    with pytest.raises(keys.KeyStoreError):
        keys.escrow(SERIAL, KEY_A, device_id)
    assert not _file(env).exists()


def test_escrow_accepts_the_cli_device_id(env):
    keys.escrow(SERIAL, KEY_A, keys.CLI_DEVICE_ID)
    assert _read(env)["rings"][SERIAL]["device_id"] == "cli"


# --- replace -------------------------------------------------------------------------------------

def test_replace_moves_the_old_key_to_previous(env, clock):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), True)
    clock(T2)
    keys.replace(SERIAL, KEY_B)
    entry = _read(env)["rings"][SERIAL]
    assert entry == {
        "key_hex": KEY_B.hex(), "set_at": "2027-01-15T08:01:00.123+00:00", "device_id": "cli",
        "verified_at": None, "offline_copy_confirmed_at": None,
        "previous": [{"key_hex": KEY_A.hex(), "set_at": "2027-01-15T08:00:00.123+00:00",
                      "replaced_at": "2027-01-15T08:01:00.123+00:00"}],
    }
    # The new key starts unproven: the old one's verification does not carry over.
    s = keys.summary(SERIAL)
    assert (s.fingerprint, s.verified, s.offline_copy_confirmed, s.verified_at_ms) == (
        keys.fingerprint(KEY_B), False, False, None)

    clock(T3)
    keys.replace(SERIAL, KEY_C)
    previous = _read(env)["rings"][SERIAL]["previous"]
    assert [p["key_hex"] for p in previous] == [KEY_A.hex(), KEY_B.hex()]
    assert previous[1] == {"key_hex": KEY_B.hex(), "set_at": "2027-01-15T08:01:00.123+00:00",
                           "replaced_at": "2027-01-15T08:02:00.123+00:00"}


def test_replace_with_the_same_key_changes_nothing(env, clock):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), True)
    before = _file(env).read_bytes()
    clock(T2)
    keys.replace(SERIAL, KEY_A)
    assert _file(env).read_bytes() == before


def test_replace_with_the_pending_key_drops_the_pending_entry(env, clock):
    """Audit 1 F3: replace with another key keeps a pending key; replace with the pending key itself drops it."""
    keys.escrow(SERIAL, KEY_A, DEVICE)
    keys.escrow_pending(SERIAL, KEY_B, DEVICE)
    clock(T2)
    keys.replace(SERIAL, KEY_C)
    entry = _read(env)["rings"][SERIAL]
    assert (entry["key_hex"], entry["pending"]["key_hex"]) == (KEY_C.hex(), KEY_B.hex())
    clock(T3)
    keys.replace(SERIAL, KEY_B)
    entry = _read(env)["rings"][SERIAL]
    assert entry["key_hex"] == KEY_B.hex() and "pending" not in entry
    assert [p["key_hex"] for p in entry["previous"]] == [KEY_A.hex(), KEY_C.hex()]
    assert keys.summary(SERIAL).pending_fingerprint is None
    assert [(k["key_hex"], k["current"], k["pending"]) for k in keys.all_keys(SERIAL)] == [
        (KEY_B.hex(), True, False), (KEY_C.hex(), False, False), (KEY_A.hex(), False, False)]


def test_replace_with_no_key_stored_stores_it(env, clock):
    keys.replace(SERIAL, KEY_A)
    entry = _read(env)["rings"][SERIAL]
    assert entry["key_hex"] == KEY_A.hex() and entry["previous"] == [] and entry["device_id"] == "cli"


# --- mark_verified -------------------------------------------------------------------------------

@pytest.mark.parametrize("wrong", [
    keys.key_sha256(KEY_B),
    keys.key_sha256(KEY_A).upper(),
    keys.key_sha256(KEY_A)[:-1],
    keys.key_sha256(KEY_A) + "0",
    keys.fingerprint(KEY_A),
    KEY_A.hex(),
    "",
    None,
    7,
])
def test_mark_verified_with_a_wrong_hash_raises_and_changes_nothing(env, wrong):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    before = _file(env).read_bytes()
    for flag in (False, True):
        with pytest.raises(keys.KeyMismatch) as raised:
            keys.mark_verified(SERIAL, wrong, flag)
        _assert_no_material(str(raised.value), KEY_A)
    assert _file(env).read_bytes() == before
    assert keys.summary(SERIAL).verified is False


def test_mark_verified_with_no_key_stored_is_a_mismatch(env):
    with pytest.raises(keys.KeyMismatch) as raised:
        keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), True)
    assert isinstance(raised.value, keys.NoKey)
    assert not _file(env).exists()


def test_mark_verified_matches_the_current_key_only(env):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    keys.replace(SERIAL, KEY_B)
    with pytest.raises(keys.KeyMismatch):
        keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), True)  # a previous key
    keys.mark_verified(SERIAL, keys.key_sha256(KEY_B), False)
    assert keys.summary(SERIAL).verified


def test_mark_verified_needs_a_bool_flag(env):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    before = _file(env).read_bytes()
    for flag in (1, "true", None):
        with pytest.raises(keys.KeyStoreError):
            keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), flag)
    assert _file(env).read_bytes() == before


def test_verified_at_ms_is_set_once_and_survives_a_second_verified_call(env, clock):
    """Amendment 1, WP2k; C3-A4: V is the time the current key was first marked verified."""
    keys.escrow(SERIAL, KEY_A, DEVICE)
    assert keys.summary(SERIAL).verified_at_ms is None
    keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), False)
    s = keys.summary(SERIAL)
    assert (s.verified, s.verified_at_ms, s.offline_copy_confirmed) == (True, T1, False)

    clock(T2)
    keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), True)
    s = keys.summary(SERIAL)
    assert (s.verified, s.verified_at_ms, s.offline_copy_confirmed) == (True, T1, True)
    entry = _read(env)["rings"][SERIAL]
    assert entry["verified_at"] == "2027-01-15T08:00:00.123+00:00"
    assert entry["offline_copy_confirmed_at"] == "2027-01-15T08:01:00.123+00:00"

    clock(T3)
    before = _file(env).read_bytes()
    keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), True)
    keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), False)  # false never clears the confirmation
    assert _file(env).read_bytes() == before
    keys._reset_for_tests()  # read back from the file, not the cache
    assert keys.summary(SERIAL).verified_at_ms == T1


# --- mark_offline_confirmed ----------------------------------------------------------------------

def test_mark_offline_confirmed_sets_the_time_once_and_nothing_else(env, clock):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    keys.mark_offline_confirmed(SERIAL)
    entry = _read(env)["rings"][SERIAL]
    assert entry["offline_copy_confirmed_at"] == "2027-01-15T08:00:00.123+00:00"
    assert entry["verified_at"] is None and entry["key_hex"] == KEY_A.hex()
    clock(T2)
    before = _file(env).read_bytes()
    keys.mark_offline_confirmed(SERIAL, keys.key_sha256(KEY_A))
    assert _file(env).read_bytes() == before


def test_mark_offline_confirmed_compares_the_typed_key_under_the_lock(env):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    before = _file(env).read_bytes()
    with pytest.raises(keys.KeyMismatch) as raised:
        keys.mark_offline_confirmed(SERIAL, keys.key_sha256(KEY_B))
    _assert_no_material(str(raised.value), KEY_A, KEY_B)
    assert _file(env).read_bytes() == before
    keys.mark_offline_confirmed(SERIAL, keys.key_sha256(KEY_A))
    assert keys.summary(SERIAL).offline_copy_confirmed


def test_mark_offline_confirmed_with_no_key_stored(env):
    with pytest.raises(keys.NoKey):
        keys.mark_offline_confirmed(SERIAL)
    assert not _file(env).exists()


# --- summary and all_keys ------------------------------------------------------------------------

def test_summary_with_no_file_and_for_an_unknown_serial(env):
    expected = keys.KeySummary(escrowed=False, fingerprint=None, verified=False, offline_copy_confirmed=False,
                               verified_at_ms=None)
    assert keys.summary(SERIAL) == expected
    keys.escrow("OTHER", KEY_A, DEVICE)
    assert keys.summary(SERIAL) == expected


def test_summary_never_contains_key_material(env):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), True)
    keys.replace(SERIAL, KEY_B)
    s = keys.summary(SERIAL)
    assert {f.name for f in dataclasses.fields(s)} == {
        "escrowed", "fingerprint", "verified", "offline_copy_confirmed", "verified_at_ms", "pending_fingerprint",
        "pending_device_id", "pending_set_at_ms"}
    for text in (repr(s), str(s), json.dumps(dataclasses.asdict(s))):
        _assert_no_material(text, KEY_A, KEY_B)
    # The cache holds summaries only.
    _assert_no_material(repr(keys._cache), KEY_A, KEY_B)


def test_summary_reads_through_the_stat_cache(env, monkeypatch):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    keys._reset_for_tests()
    assert keys.summary(SERIAL).escrowed

    def no_read(path):
        raise AssertionError("the unchanged file was read again")

    monkeypatch.setattr(keys, "_read_bytes", no_read)
    assert keys.summary(SERIAL).escrowed


def test_summary_sees_a_write_by_another_process(env):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    assert keys.summary(SERIAL).verified is False  # cached now
    code = (
        "import sys; from backend.src.ring import keys; "
        f"keys.mark_verified({SERIAL!r}, {keys.key_sha256(KEY_A)!r}, True)"
    )
    subprocess.run([sys.executable, "-c", code], cwd=REPO_ROOT, env=_child_env(env), check=True, timeout=60)
    s = keys.summary(SERIAL)
    assert s.verified and s.offline_copy_confirmed


def test_all_keys_lists_the_current_key_then_the_previous_ones(env, clock):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), False)
    clock(T2)
    keys.replace(SERIAL, KEY_B)
    keys.mark_offline_confirmed(SERIAL)
    clock(T3)
    keys.replace(SERIAL, KEY_C)
    listed = keys.all_keys(SERIAL)
    assert [(k["current"], k["key_hex"], k["fingerprint"]) for k in listed] == [
        (True, KEY_C.hex(), keys.fingerprint(KEY_C)),
        (False, KEY_B.hex(), keys.fingerprint(KEY_B)),
        (False, KEY_A.hex(), keys.fingerprint(KEY_A)),
    ]
    assert listed[0]["set_at"] == "2027-01-15T08:02:00.123+00:00" and listed[0]["replaced_at"] is None
    assert listed[0]["device_id"] == "cli" and listed[0]["verified_at"] is None
    assert listed[1]["set_at"] == "2027-01-15T08:01:00.123+00:00"
    assert listed[1]["replaced_at"] == "2027-01-15T08:02:00.123+00:00"
    assert listed[2]["replaced_at"] == "2027-01-15T08:01:00.123+00:00"
    for k in listed:
        assert set(k) == {"current", "pending", "key_hex", "fingerprint", "set_at", "replaced_at", "device_id",
                          "verified_at", "offline_copy_confirmed_at"}
        assert k["pending"] is False
    assert keys.all_keys("OTHER") == []


def test_reset_for_tests_forgets_the_cache(env):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    assert keys._cache["key"] is not None
    keys._reset_for_tests()
    assert keys._cache == {"key": None, "summaries": None}


# --- a file that cannot be read --------------------------------------------------------------------

def _valid_file(**entry_changes) -> dict:
    entry = {
        "key_hex": KEY_A.hex(), "set_at": "2027-01-15T08:00:00.123+00:00", "device_id": DEVICE,
        "verified_at": None, "offline_copy_confirmed_at": None,
        "previous": [{"key_hex": KEY_B.hex(), "set_at": "2027-01-01T00:00:00.000+00:00",
                      "replaced_at": "2027-01-15T08:00:00.123+00:00"}],
    }
    entry.update(entry_changes)
    return {"version": 1, "rings": {SERIAL: entry}}


def test_the_valid_file_used_below_is_accepted(env):
    _file(env).write_text(json.dumps(_valid_file()), encoding="utf-8")
    assert keys.summary(SERIAL).fingerprint == keys.fingerprint(KEY_A)
    assert [k["key_hex"] for k in keys.all_keys(SERIAL)] == [KEY_A.hex(), KEY_B.hex()]


def _bad_previous(**changes):
    old = {"key_hex": KEY_B.hex(), "set_at": "2027-01-01T00:00:00+00:00", "replaced_at": "2027-01-02T00:00:00+00:00"}
    old.update(changes)
    return [old]


@pytest.mark.parametrize("content", [
    b"", b"{", b"\xff\xfe", b"[]", b"null", b'{"version": 2, "rings": {}}', b'{"version": 1, "rings": []}',
    b'{"version": 1}', b"[" * 100000,
    b'{"version": true, "rings": {}}', b'{"version": 1.0, "rings": {}}', b'{"version": "1", "rings": {}}',
    json.dumps(_valid_file(key_hex=KEY_A.hex().upper())).encode(),
    json.dumps(_valid_file(key_hex=KEY_A.hex()[:-1])).encode(),
    json.dumps(_valid_file(key_hex=7)).encode(),
    json.dumps(_valid_file(set_at="yesterday")).encode(),
    json.dumps(_valid_file(set_at="2027-01-15T08:00:00")).encode(),  # no offset
    json.dumps(_valid_file(set_at=None)).encode(),
    json.dumps(_valid_file(device_id=None)).encode(),
    json.dumps(_valid_file(verified_at="2027-13-01T00:00:00+00:00")).encode(),
    json.dumps(_valid_file(verified_at=1800000000000)).encode(),
    json.dumps(_valid_file(offline_copy_confirmed_at=True)).encode(),
    json.dumps(_valid_file(previous={})).encode(),
    json.dumps(_valid_file(previous=[KEY_B.hex()])).encode(),
    json.dumps(_valid_file(previous=_bad_previous(key_hex=None))).encode(),
    json.dumps(_valid_file(previous=_bad_previous(replaced_at=None))).encode(),
    json.dumps(_valid_file(previous=[{"key_hex": KEY_B.hex(), "set_at": "2027-01-01T00:00:00+00:00"}])).encode(),
    json.dumps({"version": 1, "rings": {"BAD-SERIAL": _valid_file()["rings"][SERIAL]}}).encode(),
    json.dumps({"version": 1, "rings": {SERIAL: {"key_hex": KEY_A.hex()}}}).encode(),
])
def test_an_unreadable_file_fails_closed_and_is_not_overwritten(env, content, caplog):
    caplog.set_level(logging.DEBUG)
    _file(env).write_bytes(content)
    calls = [
        lambda: keys.summary(SERIAL),
        lambda: keys.summary(SERIAL),  # the second time from the cache: still refused
        lambda: keys.all_keys(SERIAL),
        lambda: keys.escrow(SERIAL, KEY_C, DEVICE),
        lambda: keys.escrow("OTHER", KEY_C, DEVICE),
        lambda: keys.replace(SERIAL, KEY_C),
        lambda: keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), True),
        lambda: keys.mark_offline_confirmed(SERIAL),
    ]
    for call in calls:
        with pytest.raises(keys.KeyFileError) as raised:
            call()
        _assert_no_material(str(raised.value), KEY_A, KEY_B, KEY_C)
    assert _file(env).read_bytes() == content
    _assert_no_material(caplog.text, KEY_A, KEY_B, KEY_C)


def test_a_read_error_is_not_remembered(env, monkeypatch):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    keys._reset_for_tests()
    real = keys._read_bytes

    def too_many_files(path):
        raise OSError(errno.EMFILE, "Too many open files")

    monkeypatch.setattr(keys, "_read_bytes", too_many_files)
    with pytest.raises(keys.KeyFileError):
        keys.summary(SERIAL)
    monkeypatch.setattr(keys, "_read_bytes", real)
    assert keys.summary(SERIAL).escrowed


def test_a_failed_write_leaves_the_file_and_the_cache_as_they_were(env, monkeypatch):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    before = _file(env).read_bytes()

    def disk_full(path, text):
        raise OSError(errno.ENOSPC, "No space left on device")

    monkeypatch.setattr(devices, "write_private", disk_full)
    with pytest.raises(OSError):
        keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), True)
    assert _file(env).read_bytes() == before
    assert keys.summary(SERIAL).verified is False


# --- logging -------------------------------------------------------------------------------------

def test_no_key_material_is_logged(env, caplog):
    caplog.set_level(logging.DEBUG)
    keys.escrow(SERIAL, KEY_A, DEVICE)
    keys.escrow(SERIAL, KEY_A, DEVICE)
    with pytest.raises(keys.KeyExists):
        keys.escrow(SERIAL, KEY_B, DEVICE)
    keys.mark_verified(SERIAL, keys.key_sha256(KEY_A), True)
    with pytest.raises(keys.KeyMismatch):
        keys.mark_verified(SERIAL, keys.key_sha256(KEY_B), True)
    keys.replace(SERIAL, KEY_B)
    keys.mark_offline_confirmed(SERIAL, keys.key_sha256(KEY_B))
    keys.summary(SERIAL)
    keys.all_keys(SERIAL)
    assert "RingKeys" in caplog.text  # something was logged, so the check below means something
    _assert_no_material(caplog.text, KEY_A, KEY_B)


# --- locking -------------------------------------------------------------------------------------

def test_writes_use_the_lock_and_write_helpers_of_devices(env, monkeypatch):
    used = []
    real_lock, real_write = devices.file_lock, devices.write_private

    def lock(path, wait=True):
        used.append(("lock", Path(path).name))
        return real_lock(path, wait)

    def write(path, text):
        used.append(("write", Path(path).name))
        return real_write(path, text)

    monkeypatch.setattr(devices, "file_lock", lock)
    monkeypatch.setattr(devices, "write_private", write)
    keys.escrow(SERIAL, KEY_A, DEVICE)
    assert used == [("lock", "ring_keys.json"), ("write", "ring_keys.json")]


def _escrow_in_thread(serial, key):
    errors = []

    def run():
        try:
            keys.escrow(serial, key, DEVICE)
        except BaseException as e:  # reported to the test below
            errors.append(e)

    thread = threading.Thread(target=run, daemon=True)
    thread.start()
    return thread, errors


def test_a_write_waits_for_the_flock_on_ring_keys_json_lock(env):
    import fcntl

    keys.escrow("FIRST", KEY_A, DEVICE)  # creates the lock file
    fd = os.open(str(_lock(env)), os.O_RDWR)  # its own open file: flock treats it as another holder
    fcntl.flock(fd, fcntl.LOCK_EX)
    try:
        thread, errors = _escrow_in_thread(SERIAL, KEY_B)
        thread.join(0.5)
        assert thread.is_alive(), "the write did not wait for the lock"
        assert not keys.summary(SERIAL).escrowed
    finally:
        os.close(fd)
    thread.join(10)
    assert not thread.is_alive() and errors == []
    assert keys.summary(SERIAL).escrowed


def test_the_device_file_lock_does_not_block_the_key_file(env):
    import fcntl

    lock_path = Path(env.data_dir) / "ring_devices.json.lock"
    fd = os.open(str(lock_path), os.O_RDWR | os.O_CREAT, 0o600)
    fcntl.flock(fd, fcntl.LOCK_EX)
    try:
        thread, errors = _escrow_in_thread(SERIAL, KEY_A)
        thread.join(10)
        assert not thread.is_alive() and errors == []
    finally:
        os.close(fd)
    assert keys.summary(SERIAL).escrowed


def test_a_symlink_in_place_of_the_lock_file_is_not_followed(env, tmp_path):
    target = tmp_path / "elsewhere" / "planted"
    target.parent.mkdir()
    lock = _lock(env)
    if lock.exists() or lock.is_symlink():
        lock.unlink()
    lock.symlink_to(target)
    try:
        with pytest.raises(OSError) as raised:
            keys.escrow(SERIAL, KEY_A, DEVICE)
        assert raised.value.errno == errno.ELOOP
        assert not target.exists() and list(target.parent.iterdir()) == []
        assert not _file(env).exists()
    finally:
        lock.unlink()  # the ring_env fixture removes the data files, not the lock files


def _child_env(env) -> dict:
    child = dict(os.environ)
    child["CRACKED_OURA_DATA_DIR"] = env.data_dir
    child["PYTHONPATH"] = str(REPO_ROOT)
    return child


_WORKER = r"""
import os, sys, time
from pathlib import Path
from backend.src import database
from backend.src.ring import keys

expected, prefix, ready, go = sys.argv[1:5]
assert os.path.realpath(str(database.BASE_DIR)) == os.path.realpath(expected), "wrong data dir"
Path(ready).touch()
deadline = time.monotonic() + 60
while not os.path.exists(go):
    if time.monotonic() > deadline:
        sys.exit("no go signal")
    time.sleep(0.001)
for i in range(50):
    keys.escrow(f"{prefix}{i}", bytes([i]) * 16, "abcd1234")
"""


def test_two_processes_lose_no_update(env, tmp_path):
    """Each process escrows 50 keys at the same time; only separate processes show that the flock holds."""
    go = tmp_path / "go"
    procs, readies = [], []
    for prefix in ("P", "Q"):
        ready = tmp_path / f"ready-{prefix}"
        readies.append(ready)
        procs.append(subprocess.Popen(
            [sys.executable, "-c", _WORKER, env.data_dir, prefix, str(ready), str(go)],
            cwd=REPO_ROOT, env=_child_env(env), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        ))
    try:
        deadline = time.monotonic() + 60
        while not all(r.exists() for r in readies):
            assert all(p.poll() is None for p in procs), [p.communicate() for p in procs]
            assert time.monotonic() < deadline, "workers did not start"
            time.sleep(0.01)
        go.touch()
        for p in procs:
            out, err = p.communicate(timeout=120)
            assert p.returncode == 0, err.decode(errors="replace")
    finally:
        for p in procs:
            if p.poll() is None:
                p.kill()
    rings = _read(env)["rings"]
    assert sorted(rings) == sorted([f"P{i}" for i in range(50)] + [f"Q{i}" for i in range(50)])
    assert rings["Q7"]["key_hex"] == (bytes([7]) * 16).hex()
    assert stat.S_IMODE(_file(env).stat().st_mode) == 0o600
    assert not [p for p in Path(env.data_dir).iterdir() if p.name.endswith(".tmp")]


# --- a writer killed in the middle of a write ----------------------------------------------------

# Escrows a key, but stops between writing the temporary file and replacing ring_keys.json, and says
# where the temporary file is; the test then kills it with SIGKILL.
_STALLED_WRITER = r"""
import os, sys, time
from pathlib import Path
from backend.src.ring import keys

ready = Path(sys.argv[1])

def stall(src, dst):
    ready.write_text(str(src))
    time.sleep(600)

os.replace = stall
keys.escrow("KILLED", bytes.fromhex(sys.argv[2]), "abcd1234")
"""


def _kill_a_writer_mid_write(env, tmp_path, script, *args) -> Path:
    """Runs `script` in a child, kills it with SIGKILL once its temporary file exists; returns that file."""
    import signal

    ready = tmp_path / "ready"
    child = subprocess.Popen([sys.executable, "-c", script, str(ready), *args], cwd=REPO_ROOT,
                             env=_child_env(env), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        deadline = time.monotonic() + 60
        while not ready.exists() or not ready.read_text():
            assert child.poll() is None, child.communicate()
            assert time.monotonic() < deadline, "the writer did not reach os.replace"
            time.sleep(0.01)
        temp = Path(ready.read_text())
        os.kill(child.pid, signal.SIGKILL)
        child.wait(30)
    finally:
        if child.poll() is None:
            child.kill()
    assert child.returncode == -signal.SIGKILL
    return temp


def test_a_temporary_file_left_by_a_killed_writer_is_removed_by_the_next_write(env, tmp_path):
    temp = _kill_a_writer_mid_write(env, tmp_path, _STALLED_WRITER, KEY_C.hex())
    assert temp.parent == Path(env.data_dir) and temp.exists()
    assert KEY_C.hex() in temp.read_text()  # the leftover holds the key
    assert stat.S_IMODE(temp.stat().st_mode) == 0o600
    assert not _file(env).exists()

    keys.escrow(SERIAL, KEY_A, DEVICE)  # the next write, under the lock the dead writer no longer holds
    assert not temp.exists()
    leftovers = [p.name for p in Path(env.data_dir).iterdir() if p.name.startswith(".ring_keys.json.")]
    assert leftovers == []
    for p in Path(env.data_dir).iterdir():
        if p.is_file():
            assert KEY_C.hex() not in p.read_text(errors="replace")


# --- a key file that exists but cannot be read (review mutant K17) ----------------------------------

def _permission_denied(path):
    raise PermissionError(errno.EACCES, "Permission denied")


def test_a_key_file_that_cannot_be_read_is_never_treated_as_empty(env, monkeypatch):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    keys._reset_for_tests()
    before = _file(env).read_bytes()
    monkeypatch.setattr(keys, "_read_bytes", _permission_denied)
    for call in (
        lambda: keys.escrow("OTHER", KEY_B, DEVICE),     # would write a file holding OTHER only
        lambda: keys.replace(SERIAL, KEY_B),
        lambda: keys.mark_offline_confirmed(SERIAL),
        lambda: keys.all_keys(SERIAL),
        lambda: keys.summary(SERIAL),
    ):
        with pytest.raises(keys.KeyFileError):
            call()
    monkeypatch.undo()
    assert _file(env).read_bytes() == before
    assert keys.summary(SERIAL).fingerprint == keys.fingerprint(KEY_A)


@pytest.mark.skipif(hasattr(os, "geteuid") and os.geteuid() == 0, reason="root reads a file of mode 000")
def test_a_key_file_of_mode_000_is_refused_and_kept(env):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    keys._reset_for_tests()
    os.chmod(_file(env), 0)
    try:
        with pytest.raises(keys.KeyFileError):
            keys.escrow("OTHER", KEY_B, DEVICE)
        with pytest.raises(keys.KeyFileError):
            keys.summary(SERIAL)
    finally:
        os.chmod(_file(env), 0o600)
    assert list(_read(env)["rings"]) == [SERIAL]


def test_a_directory_in_place_of_the_key_file_is_refused(env):
    _file(env).mkdir()
    try:
        with pytest.raises(keys.KeyFileError):
            keys.escrow(SERIAL, KEY_A, DEVICE)
        with pytest.raises(keys.KeyFileError):
            keys.all_keys(SERIAL)
        assert _file(env).is_dir()
    finally:
        _file(env).rmdir()


# --- a key file with a loose mode (review 5) -----------------------------------------------------

@pytest.mark.parametrize("mode", [0o644, 0o640, 0o604, 0o700, 0o666, 0o4600])
@pytest.mark.parametrize("reader", ["summary", "all_keys", "write"])
def test_a_key_file_open_to_others_is_narrowed_to_0600_when_read(env, caplog, mode, reader):
    caplog.set_level(logging.DEBUG)
    keys.escrow(SERIAL, KEY_A, DEVICE)
    keys._reset_for_tests()
    before = _file(env).read_bytes()
    os.chmod(_file(env), mode)
    if reader == "summary":
        assert keys.summary(SERIAL).fingerprint == keys.fingerprint(KEY_A)
    elif reader == "all_keys":
        assert keys.all_keys(SERIAL)[0]["key_hex"] == KEY_A.hex()
    else:
        keys.escrow(SERIAL, KEY_A, DEVICE)  # reads under the lock; the same key writes nothing
    assert stat.S_IMODE(_file(env).stat().st_mode) == 0o600
    assert _file(env).read_bytes() == before
    assert "0600" in caplog.text and f"{mode:o}" in caplog.text
    _assert_no_material(caplog.text, KEY_A)


@pytest.mark.parametrize("mode", [0o600, 0o400])
def test_a_key_file_of_0600_or_stricter_is_left_as_it_is(env, caplog, mode):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    keys._reset_for_tests()
    os.chmod(_file(env), mode)
    caplog.set_level(logging.DEBUG)
    assert keys.summary(SERIAL).escrowed
    assert stat.S_IMODE(_file(env).stat().st_mode) == mode
    assert "0600" not in caplog.text
    os.chmod(_file(env), 0o600)


def test_a_symlinked_key_file_is_refused_and_its_target_not_changed(env, tmp_path):
    target = tmp_path / "elsewhere.json"
    target.write_text(json.dumps(_valid_file()))
    os.chmod(target, 0o644)
    _file(env).symlink_to(target)
    for call in (lambda: keys.summary(SERIAL), lambda: keys.all_keys(SERIAL),
                 lambda: keys.escrow("OTHER", KEY_C, DEVICE)):
        with pytest.raises(keys.KeyFileError):
            call()
    assert _file(env).is_symlink()
    assert stat.S_IMODE(target.stat().st_mode) == 0o644
    assert json.loads(target.read_text()) == _valid_file()


@pytest.mark.parametrize("kind", ["dangling", "fifo"])
def test_a_dangling_link_or_fifo_key_file_is_refused_at_once_and_left(env, kind):
    """Final audit gap-g1-2: a dangling symbolic link or a FIFO at ring_keys.json is refused without waiting, and
    an escrow does not replace it with a new file."""
    plant_special_file(_file(env), kind)
    keys._reset_for_tests()
    path = str(_file(env))
    for call in (lambda: keys.summary(SERIAL), lambda: keys.escrow(SERIAL, KEY_A, DEVICE)):
        assert call_without_blocking(call, path) == ("raised", keys.KeyFileError)
    st = os.lstat(_file(env))
    assert stat.S_ISLNK(st.st_mode) if kind == "dangling" else stat.S_ISFIFO(st.st_mode)
    os.remove(_file(env))


def test_replace_returns_the_fingerprint_of_the_key_it_moved(env):
    assert keys.replace(SERIAL, KEY_A) is None          # nothing was stored
    assert keys.replace(SERIAL, KEY_A) is None          # the same key: nothing moved
    assert keys.replace(SERIAL, KEY_B) == keys.fingerprint(KEY_A)
    assert [k["key_hex"] for k in keys.all_keys(SERIAL)] == [KEY_B.hex(), KEY_A.hex()]


# --- The pending key (amendment 29 section 7.1) -------------------------------------------------------------

def test_escrow_pending_needs_a_current_key_and_keeps_it(env):
    with pytest.raises(keys.NoKey):
        keys.escrow_pending(SERIAL, KEY_B, DEVICE)
    assert not _file(env).exists()
    keys.escrow(SERIAL, KEY_A, DEVICE)
    keys.escrow_pending(SERIAL, KEY_B, "bcde2345")
    entry = json.loads(_file(env).read_text())["rings"][SERIAL]
    assert entry["key_hex"] == KEY_A.hex() and set(entry["pending"]) == {"key_hex", "set_at", "device_id"}
    assert (entry["pending"]["key_hex"], entry["pending"]["device_id"]) == (KEY_B.hex(), "bcde2345")
    summary = keys.summary(SERIAL)
    assert (summary.fingerprint, summary.pending_fingerprint, summary.pending_device_id) == (
        keys.fingerprint(KEY_A), keys.fingerprint(KEY_B), "bcde2345")
    before = _file(env).read_bytes()
    keys.escrow_pending(SERIAL, KEY_B, DEVICE)                                # the same key: nothing changes
    assert _file(env).read_bytes() == before
    keys.escrow_pending(SERIAL, KEY_C, DEVICE)
    assert keys.summary(SERIAL).pending_fingerprint == keys.fingerprint(KEY_C)


def test_promote_needs_the_pending_keys_hash(env):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    with pytest.raises(keys.KeyMismatch):
        keys.promote(SERIAL, keys.key_sha256(KEY_B), True)                    # nothing pending
    keys.escrow_pending(SERIAL, KEY_B, "bcde2345")
    before = _file(env).read_bytes()
    for sha in (keys.key_sha256(KEY_A), keys.key_sha256(KEY_C), keys.key_sha256(KEY_B).upper(), None):
        with pytest.raises(keys.KeyMismatch):
            keys.promote(SERIAL, sha, True)
    assert _file(env).read_bytes() == before
    keys.promote(SERIAL, keys.key_sha256(KEY_B), False)
    summary = keys.summary(SERIAL)
    assert (summary.fingerprint, summary.verified, summary.offline_copy_confirmed, summary.pending_fingerprint) == (
        keys.fingerprint(KEY_B), True, False, None)
    entry = json.loads(_file(env).read_text())["rings"][SERIAL]
    assert "pending" not in entry and entry["device_id"] == "bcde2345"
    assert [p["key_hex"] for p in entry["previous"]] == [KEY_A.hex()]
    with pytest.raises(keys.NoKey):
        keys.promote("RING0002", keys.key_sha256(KEY_B), False)


def test_matches_compares_the_current_or_the_pending_key_in_constant_time(env, monkeypatch):
    sha_a, sha_b = keys.key_sha256(KEY_A), keys.key_sha256(KEY_B)
    assert keys.matches(SERIAL, sha_a) is False and keys.matches(SERIAL, sha_a, pending=True) is False
    keys.escrow(SERIAL, KEY_A, DEVICE)
    assert keys.matches(SERIAL, sha_b, pending=True) is False
    keys.escrow_pending(SERIAL, KEY_B, DEVICE)
    calls = []
    real = keys.hmac.compare_digest
    monkeypatch.setattr(keys.hmac, "compare_digest", lambda a, b: calls.append((a, b)) or real(a, b))
    assert [keys.matches(SERIAL, sha_a), keys.matches(SERIAL, sha_b), keys.matches(SERIAL, sha_b, pending=True),
            keys.matches(SERIAL, sha_a, pending=True)] == [True, False, True, False]
    assert calls == [(sha_a.encode(), sha_a.encode()), (sha_a.encode(), sha_b.encode()),
                     (sha_b.encode(), sha_b.encode()), (sha_b.encode(), sha_a.encode())]
    for bad in (sha_a.upper(), sha_a[:63], None, 1, bytes.fromhex(sha_a)):
        assert keys.matches(SERIAL, bad) is False
    keys.promote(SERIAL, sha_b, False)
    assert calls[-1] == (sha_b.encode(), sha_b.encode())
    _file(env).write_text("{")
    with pytest.raises(keys.KeyFileError):
        keys.matches(SERIAL, sha_a)


def test_a_malformed_pending_entry_is_a_malformed_file(env):
    keys.escrow(SERIAL, KEY_A, DEVICE)
    good = json.loads(_file(env).read_text())
    for bad in ({"key_hex": KEY_B.hex(), "set_at": "2027-01-01T00:00:00.000Z"}, "x", [],
                {"key_hex": "zz", "set_at": "2027-01-01T00:00:00.000Z", "device_id": DEVICE},
                {"key_hex": KEY_B.hex(), "set_at": "yesterday", "device_id": DEVICE},
                {"key_hex": KEY_B.hex(), "set_at": "2027-01-01T00:00:00.000Z", "device_id": 7}):
        data = json.loads(json.dumps(good))
        data["rings"][SERIAL]["pending"] = bad
        _file(env).write_text(json.dumps(data))
        with pytest.raises(keys.KeyFileError):
            keys.summary(SERIAL)
    data = json.loads(json.dumps(good))
    data["rings"][SERIAL]["pending"] = None                                    # null is absent
    _file(env).write_text(json.dumps(data))
    assert keys.summary(SERIAL).pending_fingerprint is None
