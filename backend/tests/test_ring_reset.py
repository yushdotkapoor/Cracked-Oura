"""
The controlled reset's server side and the re-pair after it (amendment 29 sections 7.1 and 8.6): the permission
(`cli ring allow-reset`), the report and its withdrawal (`PUT`/`DELETE rings/{serial}/reset`), the record
(`cli ring mark-reset [--to] [--clear]`), the pending key (`PUT key` with `replacement`) and its promotion
(`PUT key/verified`), and the six columns the next start adds to ring_device.

Every value is invented.
"""
import json
import os
import sqlite3
import subprocess
import sys
import threading
import types
from pathlib import Path

import pytest
from sqlalchemy import create_engine, inspect, text

from backend.src.api import ring_routes
from backend.src.ring import db, devices, keys, service, store
from backend.src.ring.errors import RingError

from test_ring_api import (BASE, KEY_FINGERPRINT, KEY_HEX, KEY_SHA256, NOW, OTHER_CERT, OTHER_KEY_HEX, REAL, REAL2,
                           SYNTH, api, assert_error, put_key, put_verified)
from test_ring_cli import run

from conftest import without_git_history

# The fixture shared with test_ring_api.py, imported so pytest finds it here.
SHARED_FIXTURES = (api,)

REPO_ROOT = Path(__file__).resolve().parents[2]
MIN, HOUR, DAY = 60_000, 3_600_000, 86_400_000
THIRD_CERT = "1111111111111111111111111111111111111111"
NEW_KEY_HEX = OTHER_KEY_HEX
NEW_SHA = keys.key_sha256(bytes.fromhex(NEW_KEY_HEX))
THIRD_KEY_HEX = "0f1e2d3c4b5a69788796a5b4c3d2e1f0"
THIRD_SHA = keys.key_sha256(bytes.fromhex(THIRD_KEY_HEX))
SECRETS = (KEY_HEX, KEY_SHA256, NEW_KEY_HEX, NEW_SHA, THIRD_KEY_HEX, THIRD_SHA)
NO_RESET = dict.fromkeys(store.RESET_COLUMNS)


def reset_state(serial=REAL):
    conn = db.connect()
    try:
        state = store.reset_state(conn, serial)
    finally:
        conn.close()
    return None if state is None else {k: state[k] for k in store.RESET_COLUMNS}


def with_conn(fn, *args):
    conn = db.connect()
    try:
        conn.execute("BEGIN IMMEDIATE")
        result = fn(conn, *args)
        conn.execute("COMMIT")
    finally:
        conn.close()
    return result


def put_reset(client, sha=KEY_SHA256, serial=REAL):
    return client.put(f"{BASE}/rings/{serial}/reset", content=json.dumps({"key_sha256": sha}).encode())


def delete_reset(client, serial=REAL):
    return client.delete(f"{BASE}/rings/{serial}/reset")


def put_replacement(client, key_hex=NEW_KEY_HEX, replacement=True, serial=REAL):
    body = {"key_hex": key_hex, "replacement": replacement}
    return client.put(f"{BASE}/rings/{serial}/key", content=json.dumps(body).encode())


def ring(client, serial=REAL):
    res = client.get(f"{BASE}/rings/{serial}")
    assert res.status_code == 200, res.text
    return res.json()


def backup(data_dir, at_ms):
    path = Path(data_dir) / service.BACKUP_STATUS_NAME
    path.write_text(json.dumps({"last_ok_at_ms": at_ms}))


def key_file(data_dir) -> bytes:
    return (Path(data_dir) / keys.FILE_NAME).read_bytes()


@pytest.fixture
def t(api, data_dir, capsys, monkeypatch):
    """
    A live ring registered by phone "old", whose key "old" escrowed and proved with the offline copy confirmed, a
    backup an hour old, and a second phone "new". `t.cli(...)` runs `cli ring ...` and asks no question.
    """
    old_id, old = api.ready(name="old")
    new_id, new = api.device("new", OTHER_CERT)
    assert put_key(old).status_code == 204 and put_verified(old, offline=True).status_code == 204
    backup(data_dir, api.clock.now - HOUR)

    def cli(*argv):
        return run(capsys, monkeypatch, "ring", *argv)

    return types.SimpleNamespace(api=api, clock=api.clock, data_dir=data_dir, old_id=old_id, old=old, new_id=new_id,
                                 new=new, cli=cli)


def allow(t, device="old", to=None):
    r = t.cli("allow-reset", REAL, "--device", device, *(() if to is None else ("--to", to)))
    assert r.code == 0, r.err
    return r


def reported(t):
    """old was allowed a reset with new to set the ring up, and reported it."""
    allow(t, "old", "new")
    assert put_reset(t.old).status_code == 204
    return reset_state()


def pending(t):
    """`reported`, and new escrowed NEW_KEY_HEX as the pending key."""
    reported(t)
    assert put_replacement(t.new).status_code == 204


# --- allow-reset and the report (8.6) ------------------------------------------------------------------

def test_the_permission_is_bound_to_one_device_and_names_the_repair_device(t):
    r = allow(t, "old", "new")
    assert "old may now send ring RING0001 one reset" in r.out and "Start on new" in r.out
    assert "lost" in r.out
    permission = {**NO_RESET, "reset_allowed_until_ms": NOW + 30 * MIN, "reset_allowed_device_id": t.old_id,
                  "reset_allowed_to_device_id": t.new_id}
    assert reset_state() == permission
    shown = ring(t.old)
    assert (shown["reset_allowed_until_ms"], shown["reset_allowed_device"], shown["reset_allowed_to_device"]) == (
        NOW + 30 * MIN, "old", "new")
    assert (shown["reset_at_ms"], shown["reset_device"], shown["repair_device"]) == (None, None, None)

    assert_error(put_reset(t.new), 409, "reset_not_allowed")                 # bound to old
    assert_error(put_reset(t.old, NEW_SHA), 409, "key_mismatch")
    assert reset_state() == permission
    t.clock.now = NOW + 10 * MIN
    assert put_reset(t.old).status_code == 204
    assert reset_state() == {**NO_RESET, "reset_at_ms": NOW + 10 * MIN, "reset_device_id": t.old_id,
                             "repair_device_id": t.new_id}                    # the permission is consumed
    shown = ring(t.new)
    assert (shown["reset_at_ms"], shown["reset_device"], shown["repair_device"]) == (NOW + 10 * MIN, "old", "new")
    assert shown["reset_allowed_until_ms"] is None


def test_the_repair_device_is_the_sending_phone_by_default(t):
    r = allow(t, "old")
    assert "Start on old" in r.out
    assert reset_state()["reset_allowed_to_device_id"] == t.old_id
    assert put_reset(t.old).status_code == 204
    assert reset_state()["repair_device_id"] == t.old_id


def test_a_repeat_after_the_permission_was_consumed_answers_204(t):
    first = reported(t)
    t.clock.now = NOW + 3 * DAY
    assert put_reset(t.old).status_code == 204
    assert put_reset(t.old, NEW_SHA).status_code == 204                       # checked first (data:D3-7)
    assert reset_state() == first


@pytest.mark.parametrize("after, accepted", [(29 * MIN, True), (30 * MIN, True), (DAY - 1, True), (DAY, False),
                                             (3 * DAY, False)])
def test_a_report_is_accepted_up_to_24_hours_after_the_permission_was_issued(t, after, accepted):
    allow(t, "old", "new")
    t.clock.now = NOW + after
    if accepted:
        assert put_reset(t.old).status_code == 204
        assert reset_state()["reset_at_ms"] == NOW + after
    else:
        before = reset_state()
        assert_error(put_reset(t.old), 409, "reset_not_allowed")
        assert reset_state() == before


def test_delete_closes_the_permission_of_its_own_device_only(t):
    allow(t, "old", "new")
    before = reset_state()
    assert delete_reset(t.new).status_code == 204
    assert reset_state() == before
    assert delete_reset(t.old).status_code == 204
    assert reset_state() == NO_RESET
    assert_error(put_reset(t.old), 409, "reset_not_allowed")
    assert delete_reset(t.old).status_code == 204                             # nothing to do: still 204


def test_delete_withdraws_only_its_own_report(t):
    first = reported(t)
    assert delete_reset(t.new).status_code == 204
    assert reset_state() == first
    assert delete_reset(t.old).status_code == 204
    assert reset_state() == NO_RESET


def test_a_new_permission_replaces_the_earlier_one(t):
    allow(t, "old", "new")
    t.clock.now = NOW + MIN
    r = allow(t, "new", "old")
    assert "earlier permission is replaced" in r.out
    assert reset_state() == {**NO_RESET, "reset_allowed_until_ms": NOW + 31 * MIN, "reset_allowed_device_id": t.new_id,
                             "reset_allowed_to_device_id": t.old_id}
    assert_error(put_reset(t.old), 409, "reset_not_allowed")
    assert put_reset(t.new).status_code == 204
    assert reset_state()["repair_device_id"] == t.old_id


def test_a_report_never_overwrites_the_clis_record(t):
    assert t.cli("mark-reset", REAL, "--to", "new").code == 0
    with_conn(store.allow_reset, REAL, t.old_id, t.old_id, NOW)              # the CLI refuses this; the API holds
    before = reset_state()
    assert before["reset_device_id"] == "cli" and before["reset_allowed_device_id"] == t.old_id
    assert_error(put_reset(t.old), 409, "reset_not_allowed")
    assert reset_state() == before


def test_mark_reset_consumes_an_open_permission(t):
    """The reviewer's probe: a report after mark-reset and --clear must not bring back the cleared record."""
    allow(t, "old", "new")
    r = t.cli("mark-reset", REAL, "--to", "new")
    assert r.code == 0 and "The open reset permission is withdrawn." in r.out
    assert reset_state() == {**NO_RESET, "reset_at_ms": NOW, "reset_device_id": "cli", "repair_device_id": t.new_id}
    assert t.cli("mark-reset", REAL, "--clear").code == 0
    t.clock.now = NOW + 40 * MIN
    assert_error(put_reset(t.old), 409, "reset_not_allowed")
    assert reset_state() == NO_RESET
    assert "withdrawn" not in t.cli("mark-reset", REAL, "--to", "new").out    # no permission: nothing to say


def test_a_report_never_overwrites_another_devices_record(t):
    with_conn(store.allow_reset, REAL, t.new_id, t.new_id, NOW)
    assert put_reset(t.new).status_code == 204
    with_conn(store.allow_reset, REAL, t.old_id, t.old_id, NOW)              # the CLI refuses this; the API holds
    before = reset_state()
    assert_error(put_reset(t.old), 409, "reset_not_allowed")
    assert reset_state() == before and before["reset_device_id"] == t.new_id


# Design 8.6's order: the permission (step 2) and another record (step 3) are checked before the hash (step 4), so a
# token without a usable permission never learns whether a hash is the current key's. Each refusal below is for a
# WRONG hash and must still be reset_not_allowed, never key_mismatch.

def test_no_permission_and_a_wrong_hash_is_reset_not_allowed(t):
    assert_error(put_reset(t.old, NEW_SHA), 409, "reset_not_allowed")
    allow(t, "old", "new")                                                     # bound to old, not to new
    assert_error(put_reset(t.new, NEW_SHA), 409, "reset_not_allowed")
    assert reset_state()["reset_at_ms"] is None


def test_a_standing_cli_record_with_an_unused_permission_and_a_wrong_hash_is_reset_not_allowed(t):
    assert t.cli("mark-reset", REAL, "--to", "new").code == 0
    with_conn(store.allow_reset, REAL, t.old_id, t.new_id, NOW)              # the CLI refuses this; the API holds
    before = reset_state()
    assert_error(put_reset(t.old, NEW_SHA), 409, "reset_not_allowed")
    assert reset_state() == before


def test_a_permission_past_its_24_hours_with_a_wrong_hash_is_reset_not_allowed(t):
    allow(t, "old", "new")
    before = reset_state()
    t.clock.now = NOW + DAY
    assert_error(put_reset(t.old, NEW_SHA), 409, "reset_not_allowed")
    assert reset_state() == before


def test_the_hash_is_compared_with_the_current_key_only(t):
    keys.escrow_pending(REAL, bytes.fromhex(NEW_KEY_HEX), t.new_id)
    allow(t, "old", "new")
    before = reset_state()
    assert_error(put_reset(t.old, NEW_SHA), 409, "key_mismatch")
    assert_error(put_reset(t.old, KEY_SHA256[:16] + NEW_SHA[16:]), 409, "key_mismatch")
    assert reset_state() == before
    assert put_reset(t.old).status_code == 204


def test_the_report_needs_a_registered_ring_and_the_rules_of_endpoints_4_and_5(t):
    allow(t, "old", "new")
    assert_error(put_reset(t.old, serial=REAL2), 403, "ring_not_authorised")
    assert_error(delete_reset(t.old, serial=REAL2), 403, "ring_not_authorised")
    t.api.authorise(REAL2)
    assert_error(put_reset(t.old, serial=REAL2), 403, "ring_not_registered")
    assert delete_reset(t.old, serial=REAL2).status_code == 204
    assert_error(put_reset(t.old, serial=SYNTH), 403, "synthetic_serial")
    assert_error(delete_reset(t.old, serial=SYNTH), 403, "synthetic_serial")
    assert_error(put_reset(t.old, serial="has-dash"), 404, "not_found")
    assert_error(put_reset(t.api.owner()), 403, "scope")
    assert_error(delete_reset(t.api.owner()), 403, "scope")
    assert_error(put_reset(t.api.anon()), 401, "no_credentials")
    with db.connect() as conn:
        conn.execute("UPDATE ring_device SET end_utc_ms = ?, end_at = '2027-01-15 12:00:00.000000' WHERE serial = ?",
                     (NOW, REAL))
        conn.commit()
    assert_error(put_reset(t.old), 403, "ring_not_registered")
    t.api.role("scratch")
    assert_error(put_reset(t.old), 403, "role_mismatch")
    assert_error(delete_reset(t.old), 403, "role_mismatch")
    t.api.role("live")
    assert reset_state()["reset_allowed_device_id"] == t.old_id               # nothing above used it


@pytest.mark.parametrize("body", [
    b"{}", b"not json", b"[]", json.dumps([KEY_SHA256]).encode(), json.dumps({"key_sha256": None}).encode(),
    json.dumps({"key_sha256": KEY_SHA256.upper()}).encode(), json.dumps({"key_sha256": KEY_SHA256[:63]}).encode(),
    json.dumps({"key_sha256": KEY_SHA256, "repair_device": "old"}).encode(),
    json.dumps({"key_sha256": KEY_SHA256, "reset_at_ms": 0}).encode(),
])
def test_a_bad_report_body_is_400(t, body):
    allow(t, "old", "new")
    before = reset_state()
    assert_error(t.old.put(f"{BASE}/rings/{REAL}/reset", content=body), 400, "bad_body", KEY_SHA256)
    assert reset_state() == before


def test_the_reset_path_has_the_limits_of_endpoints_4_and_5(t, monkeypatch):
    allow(t, "old", "new")
    before = reset_state()

    def chunks(data):
        yield data

    assert_error(t.old.put(f"{BASE}/rings/{REAL}/reset", content=chunks(b"{}")), 411, "length_required")
    padded = json.dumps({"key_sha256": KEY_SHA256}).encode().ljust(ring_routes.MAX_SMALL_BODY_BYTES + 1)
    assert_error(t.old.put(f"{BASE}/rings/{REAL}/reset", content=padded), 413, "too_large")
    with monkeypatch.context() as m:
        m.setattr(ring_routes, "BYTE_BUDGET_PER_DAY", 10)
        assert_error(put_reset(t.old), 429, "byte_budget")
    ring_routes.limits.reset()
    with monkeypatch.context() as m:
        m.setattr(ring_routes, "RATE_MAX_REQUESTS", 1)
        assert delete_reset(t.new).status_code == 204
        assert_error(delete_reset(t.new), 429, "rate")
        assert_error(put_reset(t.new), 429, "rate")
    assert reset_state() == before


def test_a_device_token_cannot_set_rebind_or_clear_the_clis_record(t):
    assert t.cli("mark-reset", REAL, "--to", "new").code == 0
    before = reset_state()
    for client in (t.old, t.new):
        assert_error(put_reset(client), 409, "reset_not_allowed")
        assert delete_reset(client).status_code == 204
        assert t.api.register(client, firmware="9.9").status_code == 200    # an attribute update never clears it
        for method in ("GET", "POST", "PATCH"):
            assert_error(client.request(method, f"{BASE}/rings/{REAL}/reset", content=b"{}"), 404, "not_found")
    assert reset_state() == before


def test_no_response_and_no_log_line_holds_key_material(t, caplog):
    caplog.set_level("DEBUG")
    texts = []
    allow(t, "old", "new")
    texts += [put_reset(t.old, NEW_SHA).text, put_reset(t.new).text, put_reset(t.old).text, put_reset(t.old).text]
    texts += [put_replacement(t.new).text, put_replacement(t.old, THIRD_KEY_HEX).text]
    texts += [ring(t.old), ring(t.new), t.old.get(f"{BASE}/status").json(), t.api.owner().get(f"{BASE}/status").json()]
    texts += [put_verified(t.old, THIRD_SHA).text, put_verified(t.new, NEW_SHA, offline=True).text,
              delete_reset(t.old).text]
    texts += [t.cli("status").out]
    for item in texts:
        shown = item if isinstance(item, str) else json.dumps(item)
        for secret in SECRETS:
            assert secret not in shown
    for secret in SECRETS:
        assert secret not in caplog.text
    assert keys.summary(REAL).fingerprint == NEW_SHA[:16]


# --- allow-reset's refusals -----------------------------------------------------------------------------

def _revoke(name):
    return lambda t: devices.revoke_device(name)


def _key_file_gone(t):
    os.remove(Path(t.data_dir) / keys.FILE_NAME)
    keys._reset_for_tests()


def _unverified_key(t):
    keys.replace(REAL, bytes.fromhex(NEW_KEY_HEX))


def _unconfirmed_key(t):
    keys.replace(REAL, bytes.fromhex(NEW_KEY_HEX))
    keys.mark_verified(REAL, NEW_SHA, False)


def _authorised_only(t):
    with db.connect() as conn:
        conn.execute("UPDATE ring_device SET cutover_utc_ms = NULL, cutover_at = NULL, registered_at_ms = NULL")
        conn.commit()


def _ended(t):
    with db.connect() as conn:
        conn.execute("UPDATE ring_device SET end_utc_ms = ?, end_at = '2027-01-15 12:00:00.000000'", (NOW,))
        conn.commit()


def _recorded(t):
    assert t.cli("mark-reset", REAL, "--to", "new").code == 0


def _dashboard(t):
    devices.create_device("third", THIRD_CERT, with_dashboard=True)


ALLOW_REFUSED = {
    "scratch role": (lambda t: t.api.role("scratch"), ()),
    "no role": (lambda t: t.api.role(None), ()),
    "unknown device": (lambda t: None, ("--device", "nobody")),
    "revoked device": (_revoke("old"), ()),
    "unknown --to": (lambda t: None, ("--to", "nobody")),
    "revoked --to": (_revoke("new"), ("--to", "new")),
    "a dashboard token": (_dashboard, ("--device", "third-dash")),
    "no key": (_key_file_gone, ()),
    "an unreadable key file": (lambda t: (Path(t.data_dir) / keys.FILE_NAME).write_text("{"), ()),
    "an unverified key": (_unverified_key, ()),
    "an unconfirmed offline copy": (_unconfirmed_key, ()),
    "no backup": (lambda t: os.remove(Path(t.data_dir) / service.BACKUP_STATUS_NAME), ()),
    "a backup exactly 48 hours old": (lambda t: backup(t.data_dir, NOW - 48 * HOUR), ()),
    "a backup over 48 hours old": (lambda t: backup(t.data_dir, NOW - 48 * HOUR - 1), ()),
    "an authorised ring": (_authorised_only, ()),
    "an ended ring": (_ended, ()),
    "a recorded reset": (_recorded, ()),
}


@pytest.mark.parametrize("case", ALLOW_REFUSED)
def test_allow_reset_refuses(t, case):
    prepare, argv = ALLOW_REFUSED[case]
    prepare(t)
    before = reset_state()
    options = dict(zip(argv[::2], argv[1::2]))
    r = t.cli("allow-reset", REAL, "--device", options.get("--device", "old"),
              *(("--to", options["--to"]) if "--to" in options else ()))
    assert r.code == 1 and "Nothing was changed." in r.err, (r.out, r.err)
    assert reset_state() == before
    assert r.out == ""


def test_allow_reset_takes_a_backup_just_under_48_hours_old(t):
    backup(t.data_dir, NOW - 48 * HOUR + 1)
    allow(t)


def test_allow_reset_and_mark_reset_refuse_an_unknown_serial(t):
    for argv in (("allow-reset", REAL2, "--device", "old"), ("mark-reset", REAL2, "--to", "old"),
                 ("mark-reset", REAL2, "--clear"), ("allow-reset", "has-dash", "--device", "old")):
        r = t.cli(*argv)
        assert r.code != 0 and r.out == "", argv
    assert reset_state(REAL2) is None


# --- mark-reset (8.6) -------------------------------------------------------------------------------------

@pytest.mark.parametrize("role, says", [("scratch", "This is a scratch instance: a controlled reset and its record "
                                                    "exist on a live instance only."),
                                        (None, "no instance role, so the ring endpoints are off. Run `ring init-role "
                                               "live` first.")])
@pytest.mark.parametrize("argv", [("mark-reset", REAL, "--to", "new"), ("mark-reset", REAL, "--clear"),
                                  ("mark-reset", REAL), ("allow-reset", REAL, "--device", "old")])
def test_the_reset_commands_refuse_a_role_other_than_live(t, role, says, argv):
    assert t.cli("mark-reset", REAL, "--to", "new").code == 0                 # a record --clear could take back
    before = reset_state()
    t.api.role(role)
    r = t.cli(*argv)
    assert r.code == 1 and r.out == "" and r.err.strip().endswith(f"{says} Nothing was changed."), r.err
    assert reset_state() == before


def test_mark_reset_needs_to_when_more_than_one_phone_is_active(t):
    r = t.cli("mark-reset", REAL)
    assert r.code == 1 and "new, old" in r.err and "Nothing was changed." in r.err
    assert reset_state() == NO_RESET


def test_mark_reset_to_and_its_default_and_a_rerun_rebinds(t):
    r = t.cli("mark-reset", REAL, "--to", "new")
    assert r.code == 0 and "Only new may set it up again" in r.out
    assert reset_state() == {**NO_RESET, "reset_at_ms": NOW, "reset_device_id": "cli", "repair_device_id": t.new_id}
    shown = ring(t.old)
    assert (shown["reset_at_ms"], shown["reset_device"], shown["repair_device"]) == (NOW, "cli", "new")

    devices.revoke_device("new")
    t.clock.now = NOW + HOUR
    assert t.cli("mark-reset", REAL).code == 0                                 # the only unrevoked phone: old
    assert reset_state() == {**NO_RESET, "reset_at_ms": NOW + HOUR, "reset_device_id": "cli",
                             "repair_device_id": t.old_id}
    devices.revoke_device("old")
    r = t.cli("mark-reset", REAL)
    assert r.code == 1 and "unrevoked devices: none" in r.err
    for name in ("new", "nobody"):
        r = t.cli("mark-reset", REAL, "--to", name)
        assert r.code == 1 and "Nothing was changed." in r.err
    assert reset_state()["repair_device_id"] == t.old_id


def test_mark_reset_rebinds_a_devices_report(t):
    reported(t)
    assert t.cli("mark-reset", REAL, "--to", "old").code == 0
    assert reset_state() == {**NO_RESET, "reset_at_ms": NOW, "reset_device_id": "cli", "repair_device_id": t.old_id}


@pytest.mark.parametrize("prepare", [_key_file_gone, _ended])
def test_mark_reset_refuses_with_no_key_or_an_ended_ring(t, prepare):
    prepare(t)
    before = reset_state()
    r = t.cli("mark-reset", REAL, "--to", "new")
    assert r.code == 1 and "Nothing was changed." in r.err
    assert reset_state() == before


def test_mark_reset_accepts_an_authorised_ring(t):
    t.api.authorise(REAL2)
    keys.escrow(REAL2, bytes.fromhex(THIRD_KEY_HEX), keys.CLI_DEVICE_ID)
    assert t.cli("mark-reset", REAL2, "--to", "new").code == 0
    assert reset_state(REAL2) == {**NO_RESET, "reset_at_ms": NOW, "reset_device_id": "cli",
                                  "repair_device_id": t.new_id}


def test_mark_reset_clear_clears_the_record_and_never_the_permission(t):
    allow(t, "old", "new")
    r = t.cli("mark-reset", REAL, "--clear")
    assert r.code == 0 and "nothing changed" in r.out
    permission = {**NO_RESET, "reset_allowed_until_ms": NOW + 30 * MIN, "reset_allowed_device_id": t.old_id,
                  "reset_allowed_to_device_id": t.new_id}
    assert reset_state() == permission
    # A record and a permission together (another device's report, then a permission the API is given directly):
    # --clear takes the record and leaves the permission, which stays usable.
    with_conn(store.record_reset, REAL, t.new_id, t.new_id, NOW)
    with_conn(store.allow_reset, REAL, t.old_id, t.new_id, NOW)
    r = t.cli("mark-reset", REAL, "--clear")
    assert r.code == 0 and "cleared" in r.out
    assert reset_state() == permission
    t.clock.now = NOW + 40 * MIN
    assert put_reset(t.old).status_code == 204
    assert reset_state() == {**NO_RESET, "reset_at_ms": NOW + 40 * MIN, "reset_device_id": t.old_id,
                             "repair_device_id": t.new_id}


def test_mark_reset_options_exclude_each_other(t):
    with pytest.raises(SystemExit):
        t.cli("mark-reset", REAL, "--to", "new", "--clear")
    assert reset_state() == NO_RESET


# --- the pending key (7.1) --------------------------------------------------------------------------------

def test_a_replacement_without_a_record_or_from_another_phone_is_409_and_stores_nothing(t):
    before = key_file(t.data_dir)
    assert_error(put_replacement(t.new), 409, "not_repair_device")
    assert_error(put_replacement(t.old), 409, "not_repair_device")
    allow(t, "old", "new")                                                     # a permission is not a record
    assert_error(put_replacement(t.new), 409, "not_repair_device")
    assert put_reset(t.old).status_code == 204
    assert_error(put_replacement(t.old), 409, "not_repair_device")             # the reporter, not the repair device
    assert t.cli("mark-reset", REAL, "--to", "old").code == 0
    assert_error(put_replacement(t.new), 409, "not_repair_device")             # rebound
    assert key_file(t.data_dir) == before
    assert_error(put_replacement(t.new, serial=REAL2), 403, "ring_not_authorised")


def test_the_repair_device_escrows_a_pending_key_and_the_current_key_stays(t, monkeypatch):
    reported(t)
    keys_now = NOW + 2 * MIN
    with monkeypatch.context() as m:
        m.setattr(keys, "_now_ms", lambda: keys_now)
        assert put_replacement(t.new).status_code == 204
    summary = keys.summary(REAL)
    assert (summary.fingerprint, summary.verified, summary.offline_copy_confirmed) == (KEY_FINGERPRINT, True, True)
    assert (summary.pending_fingerprint, summary.pending_device_id, summary.pending_set_at_ms) == (
        NEW_SHA[:16], t.new_id, keys_now)
    assert ring(t.old)["key"]["pending"] == {"fingerprint": NEW_SHA[:16], "device": "new", "set_at_ms": keys_now}
    assert ring(t.old)["key"]["fingerprint"] == KEY_FINGERPRINT

    before = key_file(t.data_dir)
    assert put_replacement(t.new).status_code == 204                          # the same key again
    assert key_file(t.data_dir) == before
    assert put_replacement(t.new, THIRD_KEY_HEX).status_code == 204           # the next one replaces it
    assert keys.summary(REAL).pending_fingerprint == THIRD_SHA[:16]
    assert keys.summary(REAL).fingerprint == KEY_FINGERPRINT


@pytest.mark.parametrize("flag", ["true", 1, [], {}])
def test_replacement_must_be_a_bool(t, flag):
    reported(t)
    before = key_file(t.data_dir)
    assert_error(put_replacement(t.new, replacement=flag), 400, "bad_body")
    assert key_file(t.data_dir) == before


@pytest.mark.parametrize("flag", [False, None])
def test_replacement_false_or_null_is_the_plain_escrow(t, flag):
    reported(t)
    assert_error(put_replacement(t.new, replacement=flag), 409, "key_exists")
    assert put_replacement(t.new, KEY_HEX, replacement=flag).status_code == 204
    assert keys.summary(REAL).pending_fingerprint is None


@pytest.mark.parametrize("offline", [True, False])
def test_the_pending_keys_hash_promotes_it_and_clears_the_record(t, offline):
    pending(t)
    t.clock.now = NOW + HOUR
    assert put_verified(t.old, NEW_SHA, offline=offline).status_code == 204   # from any device (A7)
    assert reset_state() == NO_RESET
    summary = keys.summary(REAL)
    assert (summary.fingerprint, summary.verified, summary.offline_copy_confirmed, summary.pending_fingerprint) == (
        NEW_SHA[:16], True, offline, None)
    entries = keys.all_keys(REAL)
    assert [(e["key_hex"], e["current"], e["pending"]) for e in entries] == [
        (NEW_KEY_HEX, True, False), (KEY_HEX, False, False)]
    assert entries[0]["device_id"] == t.new_id and entries[1]["replaced_at"] is not None
    shown = ring(t.new)
    assert shown["key"]["pending"] is None and shown["reset_at_ms"] is None and shown["repair_device"] is None
    # The new key is the current one now: a retry of the same call is the plain verification.
    assert put_verified(t.new, NEW_SHA, offline=True).status_code == 204
    assert_error(put_verified(t.new, KEY_SHA256), 409, "key_mismatch")


def test_a_key_file_failure_after_the_database_clear_is_finished_by_the_retry(t, monkeypatch):
    pending(t)

    def fail(*args, **kwargs):
        raise OSError("disk full")

    with monkeypatch.context() as m:
        m.setattr(keys.devices, "write_private", fail)
        res = put_verified(t.new, NEW_SHA)
        assert res.status_code == 500 and res.json()["code"] == "internal"
    assert reset_state() == NO_RESET                                           # the record went first ...
    summary = keys.summary(REAL)
    assert (summary.fingerprint, summary.pending_fingerprint) == (KEY_FINGERPRINT, NEW_SHA[:16])  # ... the key stayed
    assert put_verified(t.new, NEW_SHA).status_code == 204
    assert reset_state() == NO_RESET
    assert (keys.summary(REAL).fingerprint, keys.summary(REAL).pending_fingerprint) == (NEW_SHA[:16], None)


def test_a_replacement_between_the_promotions_check_and_its_clear_keeps_the_record(t, monkeypatch):
    """
    Audit 1 F2, interleaving A: the repair phone stores another pending key right after the promotion's first check.
    The promotion must not clear the record for a key that is no longer pending, so the key the ring holds can be
    escrowed again and its proof still promotes it.
    """
    pending(t)
    real_matches, landed = keys.matches, []

    def matches(serial, sha, pending=False):
        result = real_matches(serial, sha, pending=pending)
        if pending and not landed:
            landed.append(True)
            service.escrow_key(t.new_id, REAL, json.dumps({"key_hex": THIRD_KEY_HEX, "replacement": True}).encode())
        return result

    with monkeypatch.context() as m:
        m.setattr(keys, "matches", matches)
        assert_error(put_verified(t.old, NEW_SHA), 409, "key_mismatch")
    assert landed and keys.summary(REAL).pending_fingerprint == THIRD_SHA[:16]
    record = reset_state()
    assert record["reset_at_ms"] is not None and record["repair_device_id"] == t.new_id
    # The record still stands, so the key the ring holds can be stored again and its proof promotes it.
    assert put_replacement(t.new).status_code == 204
    assert put_verified(t.old, NEW_SHA).status_code == 204
    assert reset_state() == NO_RESET
    assert (keys.summary(REAL).fingerprint, keys.summary(REAL).pending_fingerprint) == (NEW_SHA[:16], None)


@pytest.mark.parametrize("where", ["after the first check", "between the clear and the key file"])
def test_two_identical_promotions_in_flight_both_answer_204(t, monkeypatch, where):
    """Audit 1 F2, interleaving B: a duplicate of the promotion finishes first; the later one finds its key current."""
    pending(t)
    real_matches, real_promote, twin = keys.matches, keys.promote, []
    body = json.dumps({"key_sha256": NEW_SHA, "offline_copy_confirmed": True}).encode()

    def run_twin():
        if not twin:
            twin.append("started")
            try:
                service.mark_key_verified(t.new_id, REAL, body)
                twin.append(204)  # the route answers 204 when the service returns
            except RingError as e:
                twin.append((e.status, e.code))

    def matches(serial, sha, pending=False):
        result = real_matches(serial, sha, pending=pending)
        if pending:
            run_twin()
        return result

    def promote(*args):
        run_twin()
        return real_promote(*args)

    with monkeypatch.context() as m:
        m.setattr(keys, *(("matches", matches) if where == "after the first check" else ("promote", promote)))
        assert put_verified(t.old, NEW_SHA, offline=True).status_code == 204
    assert twin == ["started", 204]
    assert reset_state() == NO_RESET
    summary = keys.summary(REAL)
    assert (summary.fingerprint, summary.verified, summary.offline_copy_confirmed, summary.pending_fingerprint) == (
        NEW_SHA[:16], True, True, None)
    assert [e["key_hex"] for e in keys.all_keys(REAL)] == [NEW_KEY_HEX, KEY_HEX]


def test_a_replacement_sent_after_the_check_under_the_lock_waits_and_finds_no_record(t, monkeypatch):
    """
    Audit 1 F2: the promotion checks the pending key again while it holds the database write lock. A replacement
    escrow sent right after that check waits for the lock, so the promotion clears the record and promotes the key
    it checked; the escrow then finds no record and is refused (409 not_repair_device).
    """
    pending(t)
    real_matches, checks, escrow = keys.matches, [], {}
    body = json.dumps({"key_hex": THIRD_KEY_HEX, "replacement": True}).encode()

    def send_escrow():
        try:
            service.escrow_key(t.new_id, REAL, body)
            escrow["answer"] = 204
        except RingError as e:
            escrow["answer"] = (e.status, e.code)

    def matches(serial, sha, pending=False):
        result = real_matches(serial, sha, pending=pending)
        if pending:
            checks.append(result)
            if len(checks) == 2:  # the check made just before the record is cleared
                escrow["thread"] = threading.Thread(target=send_escrow)
                escrow["thread"].start()
                escrow["thread"].join(timeout=3)  # done by now, unless the promotion holds the write lock
        return result

    with monkeypatch.context() as m:
        m.setattr(keys, "matches", matches)
        assert put_verified(t.old, NEW_SHA).status_code == 204
    escrow["thread"].join()
    assert checks == [True, True] and escrow["answer"] == (409, "not_repair_device")
    assert reset_state() == NO_RESET
    assert (keys.summary(REAL).fingerprint, keys.summary(REAL).pending_fingerprint) == (NEW_SHA[:16], None)


@pytest.mark.parametrize("check_only", [False, True])
def test_the_pending_keys_public_fingerprint_with_a_wrong_tail_changes_nothing(t, check_only):
    """Only the full hash promotes: the 16 public characters plus a wrong tail never clear the record (R2-2)."""
    pending(t)
    before, record = key_file(t.data_dir), reset_state()
    tail = "0" * 48 if NEW_SHA[16:] != "0" * 48 else "1" * 48
    body = {"key_sha256": NEW_SHA[:16] + tail, "offline_copy_confirmed": True, "check_only": check_only}
    res = t.new.put(f"{BASE}/rings/{REAL}/key/verified", content=json.dumps(body).encode())
    assert_error(res, 409, "key_mismatch", NEW_SHA)
    assert reset_state() == record and record["reset_at_ms"] is not None
    assert key_file(t.data_dir) == before


def test_the_current_keys_hash_changes_nothing_while_a_key_is_pending(t):
    pending(t)
    before, record = key_file(t.data_dir), reset_state()
    assert put_verified(t.new, KEY_SHA256, offline=True).status_code == 204
    assert key_file(t.data_dir) == before and reset_state() == record
    assert_error(put_verified(t.new, THIRD_SHA), 409, "key_mismatch")
    assert key_file(t.data_dir) == before and reset_state() == record


def test_withdrawal_and_clear_never_touch_a_pending_key(t):
    pending(t)
    before = key_file(t.data_dir)
    assert delete_reset(t.old).status_code == 204
    assert reset_state() == NO_RESET and key_file(t.data_dir) == before
    assert t.cli("mark-reset", REAL, "--to", "new").code == 0
    assert t.cli("mark-reset", REAL, "--clear").code == 0
    assert reset_state() == NO_RESET and key_file(t.data_dir) == before
    assert keys.summary(REAL).pending_fingerprint == NEW_SHA[:16]


def test_set_key_replace_keeps_the_pending_key(t):
    pending(t)
    keys.replace(REAL, bytes.fromhex(THIRD_KEY_HEX))
    summary = keys.summary(REAL)
    assert (summary.fingerprint, summary.verified, summary.pending_fingerprint) == (
        THIRD_SHA[:16], False, NEW_SHA[:16])


def test_set_key_replace_with_the_pending_key_drops_it(t):
    """Audit 1 F3: a pending key that becomes the current key has no purpose left; nothing then reads as pending."""
    pending(t)
    keys.replace(REAL, bytes.fromhex(NEW_KEY_HEX))
    entry = json.loads(key_file(t.data_dir))["rings"][REAL]
    assert entry["key_hex"] == NEW_KEY_HEX and "pending" not in entry
    assert keys.summary(REAL).pending_fingerprint is None
    assert "pending key" not in t.cli("status").out


def test_a_file_whose_pending_key_is_its_current_key_shows_no_pending_key(t):
    """Audit 1 F3: a file written before the fix may hold the current key as pending too; `ring status` must not say
    the key is proven and, of the same fingerprint, that it is not."""
    pending(t)
    path = Path(t.data_dir) / keys.FILE_NAME
    data = json.loads(path.read_text())
    entry = data["rings"][REAL]
    entry["pending"] = {"key_hex": entry["key_hex"], "set_at": entry["set_at"], "device_id": t.new_id}
    path.write_text(json.dumps(data))
    assert keys.summary(REAL).pending_fingerprint is None
    assert ring(t.new)["key"]["pending"] is None
    assert [e["pending"] for e in keys.all_keys(REAL)] == [False]
    out = t.cli("status").out
    assert "pending key" not in out and f"fingerprint {KEY_FINGERPRINT};" in out and "proven on the ring" in out
    assert put_verified(t.new, KEY_SHA256).status_code == 204  # the plain verification, never a promotion
    assert reset_state()["reset_at_ms"] is not None


@pytest.mark.parametrize("error, hint", [
    (sqlite3.OperationalError("no such column: reset_at_ms"), True),
    (sqlite3.DatabaseError("file is not a database"), False),
])
def test_a_database_the_server_has_not_upgraded_yet_names_the_restart(t, monkeypatch, error, hint):
    """Audit 1 F1: before the restart that adds the new columns, the CLI says how to get there; only for that kind."""
    def fail(*args, **kwargs):
        raise error

    monkeypatch.setattr(service, "status", fail)
    r = t.cli("status")
    assert r.code == 1 and r.err.startswith(f"Error: The database could not be used ({type(error).__name__}).")
    assert ("\nIf the server's code was just updated, restart it with deploy/update.sh.\n" in r.err) == hint


def test_the_restart_hint_on_a_database_without_the_new_columns(t, monkeypatch, tmp_path):
    """
    The state audit 1 F1 found: new code on a database the running (old) server has not upgraded yet. A copy of the
    database without one of the new columns stands in for it; the session's database keeps its schema.
    """
    old = tmp_path / "old.db"
    src, dst = db.connect(), sqlite3.connect(old)
    try:
        src.backup(dst)
        dst.execute("ALTER TABLE ring_device DROP COLUMN reset_at_ms")
        dst.commit()
    finally:
        src.close()
        dst.close()
    monkeypatch.setattr(db, "connect", lambda: sqlite3.connect(old, timeout=db.BUSY_TIMEOUT_S, isolation_level=None))
    for argv in (("status",), ("mark-reset", REAL, "--clear")):
        r = t.cli(*argv)
        assert r.code == 1 and "could not be used (OperationalError)" in r.err, r.err
        assert "If the server's code was just updated, restart it with deploy/update.sh." in r.err


def test_status_shows_the_permission_the_record_and_a_pending_key(t):
    allow(t, "old", "new")
    out = t.cli("status").out
    assert "  reset allowed   for old until 2027-01-15" in out and "then set up again on new" in out
    t.clock.now = NOW + MIN
    assert put_reset(t.old).status_code == 204
    assert put_replacement(t.new).status_code == 204
    out = t.cli("status").out
    assert "  reset           Ring reset reported by old at 2027-01-15" in out
    assert "to be set up again on new; not yet confirmed by a new pairing." in out
    assert "  pending key     A new key escrowed by new at" in out
    assert f"not proven on the ring (fingerprint {NEW_SHA[:16]})." in out
    assert "reset allowed" not in out
    assert t.cli("mark-reset", REAL, "--to", "new").code == 0
    assert "Ring reset reported by `cli ring mark-reset` at" in t.cli("status").out


def test_status_says_when_the_permission_has_passed_and_when_it_has_expired(t):
    """N3: past its 30 minutes the permission still takes a report for 24 h from issue; after that it has expired."""
    from backend.src import cli
    allow(t, "old", "new")
    what = f"for old until {cli._when(NOW + 30 * MIN)}, then set up again on new"
    for at, line in ((NOW + 30 * MIN - 1, what),
                     (NOW + 30 * MIN, f"{what}; that time has passed, but a reset made by then can be reported until "
                                      f"{cli._when(NOW + DAY)}"),
                     (NOW + DAY - 1, f"{what}; that time has passed, but a reset made by then can be reported until "
                                     f"{cli._when(NOW + DAY)}"),
                     (NOW + DAY, f"expired, unused (it was {what})")):
        t.clock.now = at
        lines = [x for x in t.cli("status").out.splitlines() if x.startswith("  reset allowed ")]
        assert lines == [f"  reset allowed   {line}"], at - NOW
    assert_error(put_reset(t.old), 409, "reset_not_allowed")  # what the status calls expired, the server refuses
    t.clock.now = NOW + DAY - 1
    assert put_reset(t.old).status_code == 204  # and a moment earlier it took the report


def test_the_ring_object_is_the_same_for_every_caller(t):
    pending(t)
    allow_conn = (REAL, t.old_id, t.new_id, NOW)
    with_conn(store.allow_reset, *allow_conn)
    seen = [ring(t.old), ring(t.new), ring(t.api.owner())]
    seen += [client.get(f"{BASE}/status").json()["rings"][0] for client in (t.old, t.new, t.api.owner())]
    assert all(item == seen[0] for item in seen)
    assert seen[0]["reset_device"] == "old" and seen[0]["key"]["pending"]["device"] == "new"


# --- an old key file, and the schema upgrade -----------------------------------------------------------------

def _source_at(commit, path):
    try:
        shown = subprocess.run(["git", "show", f"{commit}:{path}"], cwd=REPO_ROOT, capture_output=True, text=True,
                               timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        without_git_history("git is not available")
    if shown.returncode != 0:
        without_git_history(f"commit {commit} is not in this checkout")
    return shown.stdout


def _keys_at(commit, monkeypatch):
    module = types.ModuleType(f"backend.src.ring.keys_at_{commit}")
    module.__package__ = "backend.src.ring"  # for its `from . import devices`
    monkeypatch.setitem(sys.modules, module.__name__, module)  # its dataclass looks itself up there
    exec(compile(_source_at(commit, "backend/src/ring/keys.py"), f"{commit}:keys.py", "exec"), module.__dict__)
    return module


def test_a_key_file_of_163ac3a_loads_with_no_pending_key_and_reads_ours(t, monkeypatch):
    old_keys = _keys_at("163ac3a", monkeypatch)
    os.remove(Path(t.data_dir) / keys.FILE_NAME)
    old_keys.escrow(REAL, bytes.fromhex(KEY_HEX), t.old_id)
    old_keys.mark_verified(REAL, KEY_SHA256, True)
    keys._reset_for_tests()
    summary = keys.summary(REAL)
    assert (summary.fingerprint, summary.verified, summary.offline_copy_confirmed) == (KEY_FINGERPRINT, True, True)
    assert (summary.pending_fingerprint, summary.pending_device_id, summary.pending_set_at_ms) == (None, None, None)
    assert [e["pending"] for e in keys.all_keys(REAL)] == [False]
    assert ring(t.old)["key"]["pending"] is None
    # After a rollback, the older keys.py reads a file that holds a pending key.
    pending(t)
    assert old_keys.summary(REAL).fingerprint == KEY_FINGERPRINT
    assert [e["key_hex"] for e in old_keys.all_keys(REAL)] == [KEY_HEX]


MAIN = "13629ac"  # main before these columns


def test_the_next_start_adds_the_six_columns_to_a_database_of_main(tmp_path):
    """Fact 24: the app's init path (database.init_db, as api/main.py runs it) adds the columns; the row stays."""
    source = _source_at(MAIN, "backend/src/models.py")
    old_models = types.ModuleType(f"models_at_{MAIN}")
    exec(compile(source, f"{MAIN}:models.py", "exec"), old_models.__dict__)
    engine = create_engine(f"sqlite:///{tmp_path / 'oura_database.db'}")
    old_models.Base.metadata.create_all(engine)
    with engine.begin() as conn:
        conn.execute(text("CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)"))
        conn.execute(text("INSERT INTO schema_meta VALUES ('version', '1')"))
        conn.execute(text("INSERT INTO ring_device (serial, created_at_ms, cutover_utc_ms, cutover_at, "
                          "registered_at_ms, firmware_version) "
                          "VALUES ('RING0001', 1, 2, '2027-01-01 00:00:00.000000', 3, '1.2.3')"))
        before = [tuple(r) for r in conn.execute(text("SELECT * FROM ring_device"))]
        old_columns = [c["name"] for c in inspect(conn).get_columns("ring_device")]
    engine.dispose()
    assert not set(store.RESET_COLUMNS) & set(old_columns)

    script = ("import json\n"
              "from backend.src import database, migrations\n"
              "seen = {}\n"
              "run = migrations.run_migrations\n"
              "migrations.run_migrations = lambda engine=None: seen.update(run(engine)) or seen\n"
              "database.init_db()\n"
              "print(json.dumps(seen))\n")
    child = dict(os.environ, CRACKED_OURA_DATA_DIR=str(tmp_path), PYTHONPATH=str(REPO_ROOT))
    done = subprocess.run([sys.executable, "-c", script], cwd=REPO_ROOT, env=child, capture_output=True, text=True,
                          timeout=120)
    assert done.returncode == 0, done.stderr
    result = json.loads(done.stdout.strip().splitlines()[-1])
    assert result["errors"] == [] and result["created_tables"] == [] and result["steps"] == []
    assert sorted(result["added_columns"]) == sorted(
        [f"ring_device.{c}" for c in (*store.RESET_COLUMNS, "clean_before_ms")] + ["ring_decode_state.dropped_anchors"])
    assert (result["previous_version"], result["version"]) == (1, 1)             # SCHEMA_VERSION does not move

    engine = create_engine(f"sqlite:///{tmp_path / 'oura_database.db'}")
    with engine.connect() as conn:
        info = {c[1]: c for c in conn.execute(text("PRAGMA table_info(ring_device)"))}
        after = [tuple(r) for r in conn.execute(text(f"SELECT {', '.join(old_columns)} FROM ring_device"))]
        added = conn.execute(text(f"SELECT {', '.join(store.RESET_COLUMNS)} FROM ring_device")).fetchall()
        version = conn.execute(text("SELECT value FROM schema_meta WHERE key = 'version'")).scalar()
    engine.dispose()
    assert after == before and added == [(None,) * 6] and version == "1"
    assert [(info[c][2], info[c][3], info[c][4]) for c in store.RESET_COLUMNS] == [
        ("BIGINT", 0, None), ("VARCHAR", 0, None), ("VARCHAR", 0, None), ("BIGINT", 0, None), ("VARCHAR", 0, None),
        ("VARCHAR", 0, None)]
