"""
WP1 follow-up: the status survives damaged credential files (a ruling of the project lead; the design
has no shape for it).

- ring_keys.json unreadable: owner status and GET /rings/{serial} answer 200, and every key block keeps
  its keys with the copies unknown (the block below).
- ring_devices.json unreadable: owner status answers 200 with "devices": null; when the devices were not
  asked for, the key stays absent.
- One WARNING line per affected call names the file, never its content.

Each file is damaged three ways ('{not json', a truncated copy of a valid file, wrong types), and
ring_keys.json also as a directory (a read error). Keys, serials and tokens are invented.
"""
import json
import logging
import os

import pytest

from backend.src.ring import devices, keys, service

from test_ring_api import (BASE, KEY_HEX, KEY_SHA256, REAL, api, assert_error, batch, session_client,
                           upload)
from test_ring_store import rec, rows

# Fixtures shared with test_ring_api.py and test_ring_store.py, imported so pytest finds them here.
SHARED_FIXTURES = (api,)

MARK = "CONTENT-MARK-7f3a"
UNKNOWN_KEY = {
    "escrowed": None, "fingerprint": None, "verified": None, "offline_copy_confirmed": None, "confirmed_copies": 0,
    "warning": "The ring-key file cannot be read, so the key's copies are unknown. Check ring_keys.json in the "
               "data folder; uploads still work.",
    "pending": None,
}
GOOD_KEY = {"escrowed": True, "fingerprint": "bdf60c75ce75c838", "verified": True, "offline_copy_confirmed": True,
            "confirmed_copies": 2, "warning": None, "pending": None}


def _damaged_keys(valid: bytes):
    return {
        "not_json": ("{not json " + MARK).encode(),
        "truncated": valid[: len(valid) // 2],
        "wrong_types": json.dumps({"version": 1, "rings": {REAL: {
            "key_hex": 12345, "set_at": True, "device_id": [MARK], "verified_at": None,
            "offline_copy_confirmed_at": None, "previous": []}}}).encode(),
    }


def _damaged_devices(valid: bytes):
    return {
        "not_json": ("{not json " + MARK).encode(),
        "truncated": valid[: len(valid) // 2],
        "wrong_types": json.dumps({"version": 1, "devices": {"0a0b0c0d": {
            "name": 7, "scope": MARK, "token_sha256": None, "created_at": 1, "cert_sha1": None,
            "first_used_at": None, "revoked_at": None}}}).encode(),
    }


def _write(path: str, content: bytes) -> None:
    with open(path, "wb") as f:
        f.write(content)
    os.chmod(path, 0o600)


def _warnings(caplog):
    return [r for r in caplog.records if r.levelno == logging.WARNING and r.name == "RingService"]


def _no_content_anywhere(caplog, texts, secrets):
    for secret in secrets:
        assert secret not in caplog.text
        for record in caplog.records:
            assert secret not in record.getMessage()
        for text in texts:
            assert secret not in text


@pytest.fixture
def keyed(api, data_dir):
    """A live ring with an escrowed, verified key and its offline copy confirmed, and one upload."""
    device_id, client = api.ready()
    assert client.put(f"{BASE}/rings/{REAL}/key", content=json.dumps({"key_hex": KEY_HEX}).encode()).status_code == 204
    res = client.put(f"{BASE}/rings/{REAL}/key/verified",
                     content=json.dumps({"key_sha256": KEY_SHA256, "offline_copy_confirmed": True}).encode())
    assert res.status_code == 204
    assert upload(client, batch(records=[rec(1000, tag=0x5d)])).status_code == 200
    assert client.get(f"{BASE}/rings/{REAL}").json()["key"] == GOOD_KEY
    return device_id, client


# --- ring_keys.json -------------------------------------------------------------------------------

@pytest.mark.parametrize("damage", ["not_json", "truncated", "wrong_types", "directory"])
def test_status_and_the_ring_survive_an_unreadable_key_file(api, keyed, data_dir, caplog, damage):
    device_id, client = keyed
    path = os.path.join(data_dir, keys.FILE_NAME)
    with open(path, "rb") as f:
        valid = f.read()
    if damage == "directory":
        os.remove(path)
        os.mkdir(path)
    else:
        _write(path, _damaged_keys(valid)[damage])
    caplog.set_level(logging.DEBUG)
    try:
        owner, session = api.owner(), session_client(api)
        texts = []
        calls = [lambda: owner.get(f"{BASE}/status"), lambda: session.get(f"{BASE}/status"),
                 lambda: client.get(f"{BASE}/status"), lambda: client.get(f"{BASE}/rings/{REAL}"),
                 lambda: owner.get(f"{BASE}/rings/{REAL}")]
        for call in calls:
            caplog.clear()
            res = call()
            assert res.status_code == 200, res.text
            body = res.json()
            ring = body["rings"][0] if "rings" in body else body
            assert ring["key"] == UNKNOWN_KEY
            assert list(ring["key"]) == list(GOOD_KEY)                     # the same keys, in the same order
            warned = _warnings(caplog)
            assert len(warned) == 1, [r.getMessage() for r in warned]
            assert keys.FILE_NAME in warned[0].getMessage() and devices.FILE_NAME not in warned[0].getMessage()
            assert warned[0].exc_info is None
            texts.append(res.text)
        # The rest of the owner's status is whole: the device list is there.
        assert [d["id"] for d in owner.get(f"{BASE}/status").json()["devices"]] == [device_id]

        # An upload still stores, and does not read the file (no warning).
        caplog.clear()
        before = rows("SELECT COUNT(*) FROM ring_record")[0][0]
        res = upload(client, batch(records=[rec(2000, tag=0x5d)]))
        assert res.status_code == 200 and res.json()["status"] == "stored" and res.json()["new"] == 1
        assert rows("SELECT COUNT(*) FROM ring_record")[0][0] == before + 1
        assert _warnings(caplog) == []
        _no_content_anywhere(caplog, texts, [MARK, KEY_HEX, KEY_HEX[:16], KEY_HEX[16:]])
    finally:
        if os.path.isdir(path):
            os.rmdir(path)
        _write(path, valid)
    # Repaired, the block is the real one again and nothing is logged.
    caplog.clear()
    assert client.get(f"{BASE}/rings/{REAL}").json()["key"] == GOOD_KEY
    assert _warnings(caplog) == []


def test_registration_on_scratch_survives_an_unreadable_key_file(api, data_dir, caplog):
    """A scratch instance reads no key for the cutover; its answer's ring object gets the unknown block."""
    api.role("scratch")
    _, client = api.device(cert=None)
    api.authorise("SYNTHETIC0001")
    _write(os.path.join(data_dir, keys.FILE_NAME), b"{not json")
    caplog.set_level(logging.DEBUG)
    res = api.register(client, "SYNTHETIC0001")
    assert res.status_code == 200 and res.json()["key"] == UNKNOWN_KEY
    assert len(_warnings(caplog)) == 1


def test_one_warning_per_call_however_many_rings(api, keyed, data_dir, caplog):
    for serial in ("RING0002", "RING0003"):
        api.authorise(serial)
    _write(os.path.join(data_dir, keys.FILE_NAME), b"{not json")
    caplog.set_level(logging.DEBUG)
    for _ in range(3):
        caplog.clear()
        body = api.owner().get(f"{BASE}/status").json()
        assert [r["key"] for r in body["rings"]] == [UNKNOWN_KEY] * 3
        assert len(_warnings(caplog)) == 1


# --- ring_devices.json ----------------------------------------------------------------------------

@pytest.mark.parametrize("damage", ["not_json", "truncated", "wrong_types"])
def test_owner_status_survives_an_unreadable_device_file(api, keyed, data_dir, caplog, damage):
    device_id, client = keyed
    path = os.path.join(data_dir, devices.FILE_NAME)
    with open(path, "rb") as f:
        valid = f.read()
    _write(path, _damaged_devices(valid)[damage])
    caplog.set_level(logging.DEBUG)
    try:
        owner, session = api.owner(), session_client(api)
        texts = []
        for who in (owner, session):
            caplog.clear()
            res = who.get(f"{BASE}/status")
            assert res.status_code == 200, res.text
            body = res.json()
            assert "devices" in body and body["devices"] is None
            assert body["rings"][0]["key"] == GOOD_KEY and body["rings"][0]["serial"] == REAL
            warned = _warnings(caplog)
            assert len(warned) == 1
            assert devices.FILE_NAME in warned[0].getMessage() and keys.FILE_NAME not in warned[0].getMessage()
            texts.append(res.text)
            # The ring route reads no device list: 200, and the last upload names the device by its id.
            caplog.clear()
            res = who.get(f"{BASE}/rings/{REAL}")
            assert res.status_code == 200 and res.json()["last_upload"]["device"] == device_id
            texts.append(res.text)

        # A device token cannot be checked against an unreadable file, so it is refused (WP2a: fail
        # closed) and nothing is stored; the upload stores again once the file is repaired.
        stored = rows("SELECT COUNT(*) FROM ring_upload_batch")[0][0]
        assert_error(upload(client, batch(records=[rec(3000, tag=0x5d)])), 401, "bad_token")
        assert_error(client.get(f"{BASE}/rings/{REAL}"), 401, "bad_token")
        assert rows("SELECT COUNT(*) FROM ring_upload_batch")[0][0] == stored
        token_hashes = [d["token_sha256"] for d in json.loads(valid)["devices"].values()]
        _no_content_anywhere(caplog, texts, [MARK] + token_hashes + [h[:16] for h in token_hashes])
    finally:
        _write(path, valid)
    res = upload(client, batch(records=[rec(3000, tag=0x5d)]))
    assert res.status_code == 200 and res.json()["status"] == "stored"
    caplog.clear()
    assert [d["id"] for d in api.owner().get(f"{BASE}/status").json()["devices"]] == [device_id]
    assert _warnings(caplog) == []


def test_without_the_device_list_asked_for_the_key_stays_absent(api, keyed, data_dir, caplog):
    _write(os.path.join(data_dir, devices.FILE_NAME), b"{not json")
    caplog.set_level(logging.DEBUG)
    body = service.status(include_devices=False)
    assert "devices" not in body and body["rings"][0]["key"] == GOOD_KEY
    assert _warnings(caplog) == []                   # the file was not read, so nothing was affected
    assert service.status(include_devices=True)["devices"] is None
    assert len(_warnings(caplog)) == 1


def test_both_files_unreadable_one_line_names_both(api, keyed, data_dir, caplog):
    for name in (keys.FILE_NAME, devices.FILE_NAME):
        _write(os.path.join(data_dir, name), ("{not json " + MARK).encode())
    caplog.set_level(logging.DEBUG)
    res = api.owner().get(f"{BASE}/status")
    assert res.status_code == 200
    body = res.json()
    assert body["devices"] is None and body["rings"][0]["key"] == UNKNOWN_KEY
    warned = _warnings(caplog)
    assert len(warned) == 1
    assert keys.FILE_NAME in warned[0].getMessage() and devices.FILE_NAME in warned[0].getMessage()
    _no_content_anywhere(caplog, [res.text], [MARK])
