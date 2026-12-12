"""
The start hint and registering again, and `key/verified`'s `check_only` (amendment 29 sections 5.6 and 6).

Every value is invented. Times are January 2027; America/New_York is UTC-5.
"""
import json
from datetime import datetime, timezone

import pytest

from backend.src.ring import db, keys, pipeline

from test_ring_api import (BASE, KEY_SHA256, OTHER_CERT, OTHER_KEY_HEX, REAL, REAL2, SYNTH, api, assert_error,
                           put_key, put_verified, upload)
from test_ring_pipeline import anchors_every, bedtime, beats_record, ordered, sleep_temp
from test_ring_store import make_body, make_header

from conftest import _clear_ring_state

# The fixture shared with test_ring_api.py, imported so pytest finds it here.
SHARED_FIXTURES = (api,)

MIN, HOUR, DAY = 60_000, 3_600_000, 86_400_000
NY, NY_OFF = "America/New_York", -18000


def ms(*a) -> int:
    return int(datetime(*a, tzinfo=timezone.utc).timestamp() * 1000)


AUTH = ms(2027, 1, 4, 12)           # cli ring authorise; the restored archive is from after this
C = ms(2027, 1, 6, 12)              # the original start (never in the restored database)
O1 = C - HOUR                        # the ring's counter origin
L = ms(2027, 1, 9, 12)              # the last upload before the disk was lost
R2 = ms(2027, 1, 12, 8)             # the phone registers again
NIGHT = (ms(2027, 1, 12, 4), ms(2027, 1, 12, 11, 30))
POST = ms(2027, 1, 12, 12)


def session_records(first, last, night=None):
    """0x85 every 10 min, a 0x75 at hh:00:30, a 0x80 at hh:20 and, if asked, a 0x76 for `night`."""
    recs = anchors_every(O1, first, last)
    for h in range(-(-(first - 30_000) // HOUR), (last - 30_000) // HOUR + 1):
        recs.append(sleep_temp(O1, h * HOUR + 30_000, (34.0 + (h % 50) / 100,)))
        if h * HOUR + 20 * MIN <= last:
            recs.append(beats_record(O1, h * HOUR + 20 * MIN))
    if night is not None and night[1] + MIN <= last:
        recs.append(bedtime(O1, night[1] + MIN, *night))
    return ordered(recs)


def batch_body(records, end_ms):
    header = make_header(serial=REAL, final=True, captured=end_ms, phone_tz=NY,
                         anchor={"ring_ms": end_ms - O1, "unix_ms": end_ms})
    return make_body(header, records)


def held_sessions():
    """The sessions after L, which the phone still holds after the server lost them."""
    out, prev = [], L
    for end in (L + 6 * HOUR, L + DAY, L + 2 * DAY, R2):
        out.append((end, batch_body(session_records(prev + 10 * MIN, end), end)))
        prev = end
    return out + [(POST, batch_body(session_records(R2 + 10 * MIN, POST, night=NIGHT), POST))]


def q(sql, args=()):
    conn = db.connect()
    try:
        return conn.execute(sql, tuple(args)).fetchall()
    finally:
        conn.close()


def decode(now):
    ring_id = q("SELECT id FROM ring_device WHERE serial = ?", (REAL,))[0][0]
    report = pipeline.run_decode(ring_id, lambda: now)
    assert not report.chunks_failed and not report.stopped_on_lock and not report.stopped_on_interval


def readings():
    cols = {"heart_rate": "timestamp, bpm, source", "temperature": "timestamp, skin_temp",
            "ring_battery": "timestamp, level"}
    out = {t: q(f"SELECT {c} FROM {t} WHERE ring_id IS NOT NULL ORDER BY timestamp") for t, c in cols.items()}
    out["sessions"] = q("SELECT id, day, bedtime_start, bedtime_end, time_in_bed, hr_data FROM sleep_session "
                        "WHERE id LIKE 'ring-%' ORDER BY id")
    out["outside"] = q("SELECT outside_interval_records FROM ring_decode_state")
    return out


def cutover():
    return q("SELECT cutover_utc_ms, cutover_clamped_from_ms FROM ring_device WHERE serial = ?", (REAL,))[0]


@pytest.fixture
def nopause(monkeypatch):
    monkeypatch.setattr(pipeline, "CHUNK_PAUSE_S", 0)


# --- 6.5 test 1: the audit's restore, over HTTP ------------------------------------------------------

def test_the_hint_gives_back_the_start_a_restore_lost(api, nopause):
    # The control: a ring that was never restored, registered at C, every held session uploaded.
    _, client = api.device()
    api.clock.now = C
    api.authorise(created=AUTH)
    assert put_key(client).status_code == 204
    assert api.register(client, tz=NY, offset=NY_OFF).json()["cutover_utc_ms"] == C
    for end, body in held_sessions():
        api.clock.now = end + 5 * MIN
        assert upload(client, body).status_code == 200
    decode(api.clock.now + 1000)
    want = readings()
    assert want["sessions"] and want["outside"] == [(0,)]

    # The archive's state: authorised at AUTH, the key escrowed and not verified, no start.
    _clear_ring_state()
    api.role("live")
    _, client = api.device()
    api.clock.now = L + 6 * HOUR + 5 * MIN
    api.authorise(created=AUTH)
    assert put_key(client).status_code == 204
    assert cutover() == (None, None)
    held = held_sessions()
    assert_error(upload(client, held[0][1]), 403, "ring_not_registered")
    assert q("SELECT COUNT(*) FROM ring_upload_batch") == [(0,)]

    # The phone's retry registers again with the start it kept: the start is C, with no set-cutover.
    api.clock.now = R2
    ring = api.register(client, tz=NY, offset=NY_OFF, start_hint_ms=C).json()
    assert (ring["state"], ring["cutover_utc_ms"], ring["cutover_clamped_from_ms"]) == ("registered", C, None)
    assert ring["cutover_at"] == "2027-01-06T07:00:00"
    for end, body in held:
        api.clock.now = max(api.clock.now, end + 5 * MIN)
        assert upload(client, body).json()["status"] == "stored"
    decode(api.clock.now + 1000)
    assert readings() == want


# --- 6.5 test 2: each condition of 6.1 made false in turn ---------------------------------------------

HINT = AUTH + DAY


def test_every_condition_holds_so_the_hint_is_the_start(api):
    _, client = api.device()
    api.authorise(created=AUTH)
    assert put_key(client).status_code == 204
    api.clock.now = R2
    assert api.register(client, start_hint_ms=HINT).json()["cutover_utc_ms"] == HINT


def test_no_key_on_file_is_a_key_never_verified(api):
    _, client = api.device()
    api.authorise(created=AUTH)
    api.clock.now = R2
    assert api.register(client, start_hint_ms=HINT).json()["cutover_utc_ms"] == HINT


def test_a_ring_with_a_cutover_keeps_it(api):
    _, client = api.device()
    api.authorise(created=AUTH)
    api.clock.now = R2
    first = api.register(client, firmware="1.0").json()
    api.clock.now = R2 + DAY
    again = api.register(client, firmware="2.0", start_hint_ms=HINT).json()
    assert again["cutover_utc_ms"] == first["cutover_utc_ms"] == R2 and again["firmware"] == "2.0"
    assert again["registered_at_ms"] == R2


def test_another_registered_ring_still_gets_409(api):
    _, client = api.device()
    api.authorise(REAL2, created=AUTH)
    api.clock.now = R2 - DAY
    assert api.register(client, REAL2).status_code == 200
    api.authorise(created=AUTH)
    api.clock.now = R2
    assert_error(api.register(client, start_hint_ms=HINT), 409, "another_ring_active")
    assert cutover() == (None, None)


def test_a_scratch_instance_ignores_the_hint(api):
    api.role("scratch")
    _, client = api.device()
    api.authorise(SYNTH, created=AUTH)
    api.clock.now = R2
    assert api.register(client, SYNTH, start_hint_ms=HINT).json()["cutover_utc_ms"] == R2


def test_a_verified_key_ignores_the_hint(api, monkeypatch):
    _, client = api.device()
    api.authorise(created=AUTH)
    monkeypatch.setattr(keys, "_now_ms", lambda: AUTH + HOUR)
    assert put_key(client).status_code == 204 and put_verified(client).status_code == 204
    api.clock.now = R2
    assert api.register(client, start_hint_ms=HINT).json()["cutover_utc_ms"] == AUTH + HOUR


@pytest.mark.parametrize("hint", [AUTH - 1, 0, R2 + 1])
def test_a_hint_outside_created_at_and_now_is_ignored(api, hint):
    """Below created_at (case A0) or after now, the start is now, as with no hint."""
    _, client = api.device()
    api.authorise(created=AUTH)
    api.clock.now = R2
    assert api.register(client, start_hint_ms=hint).json()["cutover_utc_ms"] == R2


def test_the_bounds_are_inclusive(api):
    _, client = api.device()
    api.authorise(created=AUTH)
    api.clock.now = R2
    assert api.register(client, start_hint_ms=AUTH).json()["cutover_utc_ms"] == AUTH
    _clear_ring_state()
    api.role("live")
    _, client = api.device()
    api.authorise(created=AUTH)
    assert api.register(client, start_hint_ms=R2).json()["cutover_utc_ms"] == R2


# --- 6.5 tests 4 and 5: the field, and the export bound -------------------------------------------------

def test_a_null_hint_is_absent(api):
    _, client = api.device()
    api.authorise(created=AUTH)
    api.clock.now = R2
    assert api.register(client, start_hint_ms=None).json()["cutover_utc_ms"] == R2


@pytest.mark.parametrize("hint", ["1700000000000", -1, True, False, 1.5, float(HINT), [HINT], {"ms": HINT}])
def test_a_hint_that_is_not_a_non_negative_integer_is_400(api, hint):
    _, client = api.device()
    api.authorise(created=AUTH)
    api.clock.now = R2
    assert_error(api.register(client, start_hint_ms=hint), 400, "bad_body")
    assert cutover() == (None, None)


def test_a_hint_before_the_newest_export_reading_gives_c1(api):
    _, client = api.device()
    api.authorise(created=AUTH)
    with db.connect() as conn:
        conn.execute("INSERT INTO temperature (timestamp, skin_temp, ring_id) VALUES (?, 1.0, NULL)",
                     (db.sql_datetime(datetime(2027, 1, 6, 6, 59, 30)),))      # local time in New York
        conn.commit()
    try:
        api.clock.now = R2
        ring = api.register(client, tz=NY, offset=NY_OFF, start_hint_ms=HINT).json()
        assert (ring["cutover_utc_ms"], ring["cutover_clamped_from_ms"]) == (ms(2027, 1, 6, 11, 59, 31), HINT)
    finally:
        with db.connect() as conn:
            conn.execute("DELETE FROM temperature WHERE ring_id IS NULL")
            conn.commit()


# --- 6.5 test 6: key/verified with check_only ----------------------------------------------------------

def check(client, sha=KEY_SHA256, offline=False, check_only=True, serial=REAL):
    body = {"key_sha256": sha, "offline_copy_confirmed": offline, "check_only": check_only}
    return client.put(f"{BASE}/rings/{serial}/key/verified", content=json.dumps(body).encode())


def test_check_only_answers_204_on_the_full_hash_and_changes_nothing(api, data_dir):
    import os

    _, client = api.ready()
    assert put_key(client).status_code == 204
    path = os.path.join(data_dir, keys.FILE_NAME)
    before = open(path, "rb").read()
    assert check(client, offline=True).status_code == 204
    assert open(path, "rb").read() == before
    summary = keys.summary(REAL)
    assert (summary.verified, summary.verified_at_ms, summary.offline_copy_confirmed) == (False, None, False)

    assert put_verified(client).status_code == 204
    before = open(path, "rb").read()
    assert check(client, offline=True).status_code == 204
    assert open(path, "rb").read() == before
    assert keys.summary(REAL).offline_copy_confirmed is False


def test_check_only_refuses_anything_but_the_current_key(api, monkeypatch):
    phone_id, client = api.ready()
    assert_error(check(client), 409, "key_mismatch")                    # no key on file
    assert put_key(client).status_code == 204
    assert_error(check(client, sha=keys.key_sha256(bytes.fromhex(OTHER_KEY_HEX))), 409, "key_mismatch")
    assert_error(check(client, sha=KEY_SHA256[:16] + "0" * 48), 409, "key_mismatch")
    # A pending key's hash is not the current key's.
    keys.escrow_pending(REAL, bytes.fromhex(OTHER_KEY_HEX), phone_id)
    before = keys.all_keys(REAL)
    assert_error(check(client, sha=keys.key_sha256(bytes.fromhex(OTHER_KEY_HEX))), 409, "key_mismatch")
    assert keys.all_keys(REAL) == before


@pytest.mark.parametrize("flag", ["true", 1, 0, [], {}])
def test_check_only_must_be_a_bool(api, flag):
    _, client = api.ready()
    assert put_key(client).status_code == 204
    assert_error(check(client, check_only=flag), 400, "bad_body")
    assert keys.summary(REAL).verified is False


def test_check_only_null_or_false_is_absent(api):
    _, client = api.ready()
    assert put_key(client).status_code == 204
    assert check(client, check_only=None).status_code == 204
    assert keys.summary(REAL).verified is True
    _clear_ring_state()
    api.role("live")
    _, client = api.ready(name="second")
    assert put_key(client).status_code == 204
    assert check(client, check_only=False, offline=True).status_code == 204
    assert keys.summary(REAL).offline_copy_confirmed is True


def test_check_only_still_needs_offline_copy_confirmed(api):
    _, client = api.ready()
    assert put_key(client).status_code == 204
    body = {"key_sha256": KEY_SHA256, "check_only": True}
    res = client.put(f"{BASE}/rings/{REAL}/key/verified", content=json.dumps(body).encode())
    assert_error(res, 400, "bad_body")


def test_check_only_from_another_phone_and_its_errors(api):
    _, client = api.ready()
    assert put_key(client).status_code == 204
    _, other = api.device("second", OTHER_CERT)
    assert check(other).status_code == 204
    assert_error(check(other, serial=REAL2), 403, "ring_not_authorised")
    assert_error(check(other, serial=SYNTH), 403, "synthetic_serial")
