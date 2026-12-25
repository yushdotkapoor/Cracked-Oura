"""
The ring upload API over the real ASGI app (backend/src/api/ring_routes.py, ring/service.py, api/main.py):
design v3 A1 to A5, B1 and C, and the WP1 lines of amendments 1, 2, 3, 14 and 15.

Requests go through AuthMiddleware and the real routes with a TestClient; the server clock is patched, the
data directory is the test session's. Uploads for the end-to-end tests come from the synthetic generator.
All keys, serials and readings here are invented.

The key of design C's shared vector (4431967d...) and the golden vector's two record bodies (cf0bb80bdd0c and
3ab8054f1002, from a real Ring 5 bundle) are test data from open_oura, https://github.com/Th0rgal/open_oura at
commit e57c43c, crates/oura-link/src/client.rs:943 and crates/oura-protocol/src/events.rs:1256-1257, used under
its licence:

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
import asyncio
import hashlib
import json
import random
import re
import struct
import sys
import threading
import types
from datetime import datetime, timezone

import pytest
from fastapi.routing import APIRoute
from fastapi.testclient import TestClient
from starlette.requests import Request

from backend.src.api import auth, ring_routes
from backend.src.api import main as api_main
from backend.src.devtools import synthetic_ring
from backend.src.ring import db, devices, keys, service, store, wire
from backend.src.ring.errors import ERRORS, RingError

from conftest import TEST_TOKEN
from test_ring_store import (DAY, HOUR, LISBON, NEW_YORK, NOW, UNKNOWN_ZONE, make_body, make_header, ms, one, rec,
                             rows, snapshot, tx)

MEDIA = service.BATCH_MEDIA_TYPE
CERT = "0123456789abcdef0123456789abcdef01234567"
OTHER_CERT = "fedcba9876543210fedcba9876543210fedcba98"
REAL = "RING0001"
REAL2 = "RING0002"
SYNTH = "SYNTHETIC0001"
PASSWORD = "correct horse battery"
BASE = "/api/ring/v1"
# The shared key vector of design C (not a real key).
KEY_HEX = "4431967d8bacc2659743142b68391d9a"
KEY_SHA256 = "bdf60c75ce75c838145176c02d80c213148a23fbea90f47c30a5404497f16a3f"
KEY_FINGERPRINT = "bdf60c75ce75c838"
OTHER_KEY_HEX = "00112233445566778899aabbccddeeff"
GOLDEN = bytes.fromhex(
    "4f524231390000007b2276223a312c2262617463685f6964223a2230303030303030302d303030302d343030302d383030302d30"
    "3030303030303030303031227d020000005714ce480000000046110306cf0bb80bdd0c386cce480000000047d703063ab8054f1002")
GOLDEN_SHA256 = "1bb804ddc47e76c569116cfb9fe397bd5c9836509ca29b3b637d4b9a80f885fb"


class Clock:
    def __init__(self, now: int) -> None:
        self.now = now

    def __call__(self) -> int:
        return self.now


class Api:
    """The pieces a test needs: role, devices with their clients, the patched clock, direct store calls."""

    def __init__(self, app, ring_env, clock) -> None:
        self.app, self.ring_env, self.clock = app, ring_env, clock

    def role(self, value) -> None:
        self.ring_env.set_role(value)

    def device(self, name="phone", cert=CERT):
        """A device and a client that sends its token (and its certificate's fingerprint when it has one)."""
        device_id, token = devices.create_device(name, cert)
        headers = {"Authorization": f"Bearer {token}"}
        if cert is not None:
            headers["X-Client-Fingerprint"] = cert
        return device_id, TestClient(self.app, headers=headers)

    def owner(self) -> TestClient:
        return TestClient(self.app, headers={"Authorization": f"Bearer {TEST_TOKEN}"})

    def anon(self) -> TestClient:
        return TestClient(self.app)

    def authorise(self, serial=REAL, created=None) -> None:
        with tx() as conn:
            store.authorise_ring(conn, serial, self.clock.now if created is None else created)

    def register(self, client, serial=REAL, tz=LISBON, offset=0, **extra):
        body = {"hardware_id": "HW1", "firmware": "1.2.3", "bootloader": None, "api": "2.0", "tz": tz,
                "utc_offset_s": offset}
        body.update(extra)
        return client.put(f"{BASE}/rings/{serial}", content=json.dumps(body).encode())

    def ready(self, serial=REAL, name="phone"):
        """Live role, one device, the serial authorised and registered at the clock; returns (id, client)."""
        device_id, client = self.device(name)
        self.authorise(serial)
        assert self.register(client, serial).status_code == 200
        return device_id, client


def upload(client, body: bytes, **headers):
    return client.post(f"{BASE}/batches", content=body, headers={"Content-Type": MEDIA, **headers})


def batch(serial=REAL, records=(), **header_args) -> bytes:
    return make_body(make_header(serial=serial, **header_args), records)


def assert_error(res, status: int, code: str, *secrets: str) -> None:
    assert res.status_code == status, res.text
    assert ERRORS[code][0] == status
    assert res.json() == {"detail": ERRORS[code][1], "code": code}
    for secret in secrets:
        assert secret not in res.text


@pytest.fixture
def api(app, ring_env, monkeypatch):
    from conftest import _test_data_dir_in_use

    def clear_readings():
        _test_data_dir_in_use()
        with tx() as conn:
            for table in ("heart_rate", "temperature", "ring_battery"):
                conn.execute(f"DELETE FROM {table}")

    clear_readings()
    auth._reset_state_for_tests()
    ring_routes.limits.reset()
    monkeypatch.setattr(ring_routes, "_free_bytes", lambda: 100 * 1024 ** 3)
    clock = Clock(NOW)
    monkeypatch.setattr(store, "clock_ms", clock)
    yield Api(app, ring_env, clock)
    ring_routes.limits.reset()
    auth._reset_state_for_tests()
    clear_readings()


# --- the golden vector, end to end ------------------------------------------------------------------

def test_the_golden_vector_end_to_end(api):
    assert len(GOLDEN) == 105 and hashlib.sha256(GOLDEN).hexdigest() == GOLDEN_SHA256
    header_json, records = wire.parse_container(GOLDEN)
    assert records == [wire.WireRecord(1221465175, 0x46, 0x11, 0x03, bytes.fromhex("cf0bb80bdd0c")),
                       wire.WireRecord(1221487672, 0x47, 0xd7, 0x03, bytes.fromhex("3ab8054f1002"))]
    device_id, client = api.ready()

    # The vector's own header is deliberately incomplete: its framing is good, its header is refused.
    assert_error(upload(client, GOLDEN), 400, "bad_header")
    assert rows("SELECT * FROM ring_record") == []

    # Its two records wrapped in a valid header are stored exactly as sent.
    batch_id = "00000000-0000-4000-8000-000000000001"
    body = batch(records=records, batch_id=batch_id)
    res = upload(client, body)
    assert res.status_code == 200
    assert res.json() == {"status": "stored", "batch_id": batch_id, "received": 2, "new": 2, "server_time_ms": NOW,
                          "ring": {"serial": REAL, "resume_cursor_ms": 1221487672 - DAY, "records_total": 2}}
    assert rows("SELECT tag, ring_ms, ctl, flags, body, seq FROM ring_record ORDER BY id") == [
        (0x46, 1221465175, 0x11, 0x03, bytes.fromhex("cf0bb80bdd0c"), 0),
        (0x47, 1221487672, 0xd7, 0x03, bytes.fromhex("3ab8054f1002"), 1)]
    assert rows("SELECT device_id, received_at_ms, body_sha256 FROM ring_upload_batch") == [
        (device_id, NOW, hashlib.sha256(body).hexdigest())]
    # D1: the decode-state row is created with version 0 and pending.
    assert rows("SELECT decoder_version, pending FROM ring_decode_state") == [(0, 1)]


# --- duplicates and conflicts over HTTP -------------------------------------------------------------

def test_duplicate_and_batch_conflict(api):
    _, client = api.ready()
    batch_id = "11111111-1111-4111-8111-111111111111"
    body = batch(records=[rec(1000), rec(2000)], batch_id=batch_id)
    first = upload(client, body).json()
    before = snapshot()
    api.clock.now = NOW + HOUR
    again = upload(client, body)
    assert again.status_code == 200
    assert again.json() == {"status": "duplicate", "batch_id": batch_id, "received": 2, "new": 2,   # the stored new
                            "server_time_ms": NOW + HOUR, "ring": first["ring"]}
    assert snapshot() == before
    # The same id with any other bytes is a conflict and changes nothing.
    assert_error(upload(client, batch(records=[rec(1000), rec(2000), rec(3000)], batch_id=batch_id)), 409,
                 "batch_conflict")
    assert snapshot() == before


def test_a_reupload_by_a_second_device_inserts_nothing(api):
    first_id, phone = api.ready()
    second_id, second = api.device("home-server", OTHER_CERT)
    records = [rec(1000, ctl=0x11), rec(2000, ctl=0x22)]
    assert upload(phone, batch(records=records)).json()["new"] == 2
    stored = rows("SELECT * FROM ring_record ORDER BY id")
    api.clock.now = NOW + DAY
    res = upload(second, batch(records=[rec(1000, ctl=0x77), rec(2000, ctl=0x00, flags=0x01)]))
    assert res.status_code == 200 and (res.json()["status"], res.json()["new"]) == ("stored", 0)
    assert res.json()["ring"]["records_total"] == 2
    assert rows("SELECT * FROM ring_record ORDER BY id") == stored
    assert rows("SELECT device_id, new_count FROM ring_upload_batch ORDER BY id") == [(first_id, 2), (second_id, 0)]


def test_concurrent_uploads_of_one_batch_store_it_once(api):
    _, client = api.ready()
    token_headers = dict(client.headers)
    body = batch(records=[rec(i) for i in range(500)])
    results, gate = [], threading.Barrier(8)

    def work():
        mine = TestClient(api.app, headers=token_headers)
        gate.wait()
        results.append(upload(mine, body))

    threads = [threading.Thread(target=work) for _ in range(8)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join(120)
    assert sorted(r.status_code for r in results) == [200] * 8
    assert sorted(r.json()["status"] for r in results) == ["duplicate"] * 7 + ["stored"]
    assert [r.json()["new"] for r in results] == [500] * 8         # a duplicate answers the stored new
    assert one("SELECT COUNT(*) FROM ring_upload_batch")[0] == 1
    assert one("SELECT COUNT(*) FROM ring_record")[0] == 500


# --- A3: every code the server produces, with its fixed text -----------------------------------------

def test_no_credentials_and_bad_token(api):
    _, client = api.ready()
    for method, path in [("POST", "/batches"), ("GET", f"/rings/{REAL}"), ("PUT", f"/rings/{REAL}"),
                         ("PUT", f"/rings/{REAL}/key"), ("PUT", f"/rings/{REAL}/key/verified"), ("GET", "/status"),
                         ("GET", "/nothing")]:
        assert_error(api.anon().request(method, BASE + path), 401, "no_credentials")
        bad = TestClient(api.app, headers={"Authorization": "Bearer cor1_00000000_" + "A" * 43})
        assert_error(bad.request(method, BASE + path), 401, "bad_token")
    # A bound token without its certificate's fingerprint is no token at all.
    no_cert = TestClient(api.app, headers={"Authorization": client.headers["Authorization"]})
    assert_error(upload(no_cert, batch()), 401, "bad_token")


def test_scope_the_device_only_endpoints_refuse_the_owner(api):
    api.ready()
    owner = api.owner()
    body = batch(records=[rec(1)])
    assert_error(upload(owner, body), 403, "scope")
    assert_error(api.register(owner), 403, "scope")
    assert_error(owner.put(f"{BASE}/rings/{REAL}/key", content=b"{}"), 403, "scope")
    assert_error(owner.put(f"{BASE}/rings/{REAL}/key/verified", content=b"{}"), 403, "scope")
    assert rows("SELECT * FROM ring_upload_batch") == []


def test_a_device_token_is_refused_outside_the_ring_prefix(api):
    _, client = api.ready()
    assert_error(client.get("/api/ingest/retry"), 403, "scope")


def test_role_not_set_comes_after_authentication_and_before_everything_else(api):
    _, client = api.ready()
    api.role(None)
    assert_error(api.anon().get(f"{BASE}/status"), 401, "no_credentials")
    assert_error(upload(client, b"garbage"), 503, "role_not_set")
    assert_error(client.post(f"{BASE}/batches", content=b"x" * 10, headers={"Content-Type": "text/plain"}), 503,
                 "role_not_set")
    assert_error(client.get(f"{BASE}/rings/{REAL}"), 503, "role_not_set")
    assert_error(client.get(f"{BASE}/rings/UNKNOWN"), 503, "role_not_set")
    assert_error(client.put(f"{BASE}/rings/{REAL}", content=b"not json"), 503, "role_not_set")
    assert_error(client.put(f"{BASE}/rings/{REAL}/key", content=b"not json"), 503, "role_not_set")
    assert_error(client.put(f"{BASE}/rings/{REAL}/key/verified", content=b"not json"), 503, "role_not_set")
    assert_error(client.get(f"{BASE}/status"), 503, "role_not_set")
    assert_error(api.owner().get(f"{BASE}/status"), 503, "role_not_set")
    assert_error(client.get(f"{BASE}/nothing"), 503, "role_not_set")
    assert "Retry-After" not in client.get(f"{BASE}/status").headers
    # A malformed marker is no marker.
    api.role("LIVE")
    assert_error(client.get(f"{BASE}/status"), 503, "role_not_set")


@pytest.mark.parametrize("method, path", [
    ("GET", "/nothing"), ("GET", "/"), ("GET", "/batches"), ("PUT", "/batches"), ("DELETE", "/batches"),
    ("POST", "/batches/"), ("POST", "/batches/extra"), ("POST", "/status"), ("GET", "/status/"),
    ("DELETE", f"/rings/{REAL}"), ("POST", f"/rings/{REAL}"), ("PATCH", f"/rings/{REAL}"),
    ("GET", f"/rings/{REAL}/key"), ("POST", f"/rings/{REAL}/key"), ("DELETE", f"/rings/{REAL}/key"),
    ("GET", f"/rings/{REAL}/key/verified"), ("PUT", f"/rings/{REAL}/key/verified/x"), ("GET", "/rings"),
    ("GET", "/rings/"), ("HEAD", "/status"), ("GET", f"/rings/{REAL}/"),
    ("GET", f"/rings/{REAL}/reset"), ("POST", f"/rings/{REAL}/reset"), ("PUT", f"/rings/{REAL}/reset/x"),
    ("TRACE", "/status"), ("TRACE", "/nothing"),                       # final audit design-server-2
])
def test_any_other_path_or_method_is_not_found(api, method, path):
    _, client = api.ready()
    res = client.request(method, BASE + path, content=b"{}")
    if method == "HEAD":
        assert res.status_code == 404
    else:
        assert_error(res, 404, "not_found")
    assert rows("SELECT COUNT(*) FROM ring_upload_batch") == [(0,)]


@pytest.mark.parametrize("serial", ["has-dash", "x" * 33, "white%20space", "dot.dot", "%C3%A9"])
def test_a_bad_serial_is_not_found(api, serial):
    _, client = api.ready()
    assert_error(client.get(f"{BASE}/rings/{serial}"), 404, "not_found")
    assert_error(api.register(client, serial), 404, "not_found")
    assert_error(client.put(f"{BASE}/rings/{serial}/key", content=json.dumps({"key_hex": KEY_HEX}).encode()), 404,
                 "not_found")
    assert_error(client.put(f"{BASE}/rings/{serial}/key/verified", content=b"{}"), 404, "not_found")
    assert keys.summary(REAL).escrowed is False


def test_unknown_ring_on_endpoint_2(api):
    _, client = api.ready()
    assert_error(client.get(f"{BASE}/rings/NOSUCHRING"), 404, "unknown_ring")
    assert_error(api.owner().get(f"{BASE}/rings/NOSUCHRING"), 404, "unknown_ring")


def hand_packed(header: bytes, count: int, records: bytes = b"", magic=b"ORB1") -> bytes:
    return magic + struct.pack("<I", len(header)) + header + struct.pack("<I", count) + records


def packed_record(ring_ms=1000, tag=0x46, ctl=0x11, flags=0x03, body=b"\x01") -> bytes:
    return struct.pack("<QBBBB", ring_ms, tag, ctl, flags, len(body)) + body


def test_bad_container_bad_record_and_bad_header(api):
    _, client = api.ready()
    good = json.dumps(make_header(), separators=(",", ":")).encode()
    cases = {
        "bad_container": [
            b"",
            b"ORB",
            hand_packed(good, 0, magic=b"ORB2"),
            hand_packed(good, 1),                                         # a record that is not there
            hand_packed(good, 1, packed_record()[:-1]),                   # a record body that runs past the end
            b"ORB1" + struct.pack("<I", 1) + b"{",                        # header_len below 2
            b"ORB1" + struct.pack("<I", 50_000) + good,                   # header_len above 16384
            hand_packed(good, wire.MAX_RECORDS + 1),                      # a2 B-I1: 8193 records is 400, not 413
        ],
        "bad_record": [
            hand_packed(good, 1, packed_record(ring_ms=2 ** 53)),
            hand_packed(good, 1, packed_record(tag=0x40)),
            hand_packed(good, 1, packed_record(flags=0x00)),
            hand_packed(good, 1, packed_record(flags=0x02)),
            hand_packed(good, 1, packed_record(flags=0x01, ctl=0x05)),    # a2 B-A1
            hand_packed(good, 1, packed_record() + b"\x00"),              # a byte after the last record
        ],
        "bad_header": [
            hand_packed(b"{}", 0),
            hand_packed(b"[]", 0),
            hand_packed(good[:-1] + b',"extra":1}', 0),
            hand_packed(good.replace(b'"v":1', b'"v":2'), 0),
            hand_packed(good.replace(b'"v":1', b'"v":1.0'), 0),
            hand_packed(b"\xef\xbb\xbf" + good, 0),
            hand_packed(json.dumps(make_header(anchor={"ring_ms": 1, "unix_ms": 2}, final=False)).encode(), 0),
        ],
    }
    for code, bodies in cases.items():
        for body in bodies:
            res = upload(client, body)
            assert_error(res, 400, code)
    assert all(not table for name, table in snapshot().items() if name not in ("ring_device", "ring_timezone"))


def test_more_than_8192_records_is_bad_container_not_413(api):
    """a2 B-A1: 8193 real records fit in 2 MiB; the count is a container fault (400), never 413."""
    _, client = api.ready()
    good = json.dumps(make_header(), separators=(",", ":")).encode()
    records = b"".join(packed_record(ring_ms=i, body=b"") for i in range(wire.MAX_RECORDS + 1))
    body = hand_packed(good, wire.MAX_RECORDS + 1, records)
    assert len(body) < ring_routes.MAX_BATCH_BYTES
    assert_error(upload(client, body), 400, "bad_container")
    assert rows("SELECT COUNT(*) FROM ring_record") == [(0,)]


def test_no_response_echoes_the_request(api):
    _, client = api.ready()
    marker = "ZZ-ECHO-MARKER-ZZ"
    header = make_header()
    header["phone"]["model"] = marker
    header["unexpected"] = marker
    res = upload(client, hand_packed(json.dumps(header).encode(), 0))
    assert_error(res, 400, "bad_header", marker)
    res = api.register(client, REAL, tz=marker * 10)
    assert_error(res, 400, "bad_body", marker)
    res = client.put(f"{BASE}/rings/{REAL}/key", content=json.dumps({"key_hex": marker}).encode())
    assert_error(res, 400, "bad_body", marker)
    res = client.get(f"{BASE}/{marker}")
    assert_error(res, 404, "not_found", marker)


def test_length_required_too_large_and_bad_media_type(api):
    _, client = api.ready()
    body = batch(records=[rec(1)])

    def chunks(data):
        yield data

    # No Content-Length (a chunked body): 411, on the upload and on endpoints 3 to 5.
    assert_error(client.post(f"{BASE}/batches", content=chunks(body), headers={"Content-Type": MEDIA}), 411,
                 "length_required")
    for path in (f"/rings/{REAL}", f"/rings/{REAL}/key", f"/rings/{REAL}/key/verified"):
        assert_error(client.put(BASE + path, content=chunks(b"{}")), 411, "length_required")
    # A declared length above the limit is refused before the body is read.
    assert_error(upload(client, b"\x00" * (2_097_152 + 1)), 413, "too_large")
    # Media type and encoding.
    assert_error(client.post(f"{BASE}/batches", content=body), 415, "bad_media_type")
    assert_error(client.post(f"{BASE}/batches", content=body, headers={"Content-Type": "application/json"}), 415,
                 "bad_media_type")
    assert_error(upload(client, body, **{"Content-Encoding": "gzip"}), 415, "bad_media_type")
    assert rows("SELECT COUNT(*) FROM ring_upload_batch") == [(0,)]
    # The exact limit is accepted as a length (and then fails as a container); a parameter is allowed.
    assert_error(upload(client, b"\x00" * 2_097_152), 400, "bad_container")
    res = client.post(f"{BASE}/batches", content=body, headers={"Content-Type": MEDIA.upper() + "; v=1"})
    assert res.status_code == 200


def test_body_caps_on_endpoints_3_to_5(api):
    _, client = api.ready()
    padded = json.dumps({"key_hex": KEY_HEX, "pad": "x" * 5000}).encode()
    assert len(padded) > ring_routes.MAX_SMALL_BODY_BYTES
    for path in (f"/rings/{REAL}", f"/rings/{REAL}/key", f"/rings/{REAL}/key/verified"):
        assert_error(client.put(BASE + path, content=padded), 413, "too_large")
        assert_error(client.put(BASE + path, content=b" " * 4097), 413, "too_large")
        # 4,096 bytes pass the cap and are then judged as a body.
        assert_error(client.put(BASE + path, content=b" " * 4096), 400, "bad_body")
    assert keys.summary(REAL).escrowed is False


def test_a_body_that_does_not_match_its_declared_length_is_refused(monkeypatch):
    monkeypatch.setattr(ring_routes, "limits", ring_routes.Limits())

    def request_with(chunks):
        pending = list(chunks)

        async def receive():
            body = pending.pop(0)
            return {"type": "http.request", "body": body, "more_body": bool(pending)}

        return Request({"type": "http", "method": "POST", "headers": [], "path": "/"}, receive)

    assert asyncio.run(ring_routes._read_body(request_with([b"abc", b"de"]), "dev", 5, "bad_body")) == b"abcde"
    assert ring_routes.limits.bytes_used("dev") == 5
    # Too long is charged the declared length (reading stops there); too short only what arrived.
    for chunks, length, charged in (([b"abc", b"def"], 5, 5), ([b"abc"], 5, 3), ([b""], 1, 0)):
        ring_routes.limits.reset()
        with pytest.raises(RingError, match="bad_container"):
            asyncio.run(ring_routes._read_body(request_with(chunks), "dev", length, "bad_container"))
        assert ring_routes.limits.bytes_used("dev") == charged


@pytest.mark.parametrize("body", [
    b"", b"not json", b"[]", b"null", b'"text"', b"\xff\xfe", b'{"tz":"Europe/Lisbon"}', b'{"utc_offset_s":0}',
    b'{"tz":5,"utc_offset_s":0}', b'{"tz":"Europe/Lisbon","utc_offset_s":"0"}',
    b'{"tz":"Europe/Lisbon","utc_offset_s":true}', b'{"tz":"Europe/Lisbon","utc_offset_s":1.0}',
    b'{"tz":"Europe/Lisbon","utc_offset_s":50401}', b'{"tz":"Europe/Lisbon","utc_offset_s":-50401}',
    b'{"tz":"' + b"z" * 65 + b'","utc_offset_s":0}', b'{"tz":"Europe/Lisbon","utc_offset_s":0,"firmware":7}',
    b'{"tz":"Europe/Lisbon","utc_offset_s":0,"hardware_id":"' + b"h" * 65 + b'"}',
    b'{"tz":"Europe/Lisbon","tz":"Europe/Lisbon","utc_offset_s":0}', b'{"tz":"Europe/Lisbon","utc_offset_s":NaN}',
    b'{"tz":"\\ud800","utc_offset_s":0}', b"[" * 3000,
])
def test_bad_body_on_registration(api, body):
    _, client = api.device()
    api.authorise()
    assert_error(client.put(f"{BASE}/rings/{REAL}", content=body), 400, "bad_body")
    assert one("SELECT cutover_utc_ms FROM ring_device")[0] is None


@pytest.mark.parametrize("body", [
    b"{}", b"[]", b'{"key_hex":"' + KEY_HEX.upper().encode() + b'"}', b'{"key_hex":"abc"}', b'{"key_hex":5}',
    b'{"key_hex":"' + KEY_HEX.encode() + b'0"}', b'{"key_hex":"' + KEY_HEX.encode() + b'","extra":1}',
    b'{"key_hex":null}',
])
def test_bad_body_on_escrow(api, body):
    _, client = api.ready()
    assert_error(client.put(f"{BASE}/rings/{REAL}/key", content=body), 400, "bad_body", KEY_HEX, KEY_HEX.upper())
    assert keys.summary(REAL).escrowed is False


@pytest.mark.parametrize("body", [
    {}, {"key_sha256": KEY_SHA256}, {"offline_copy_confirmed": True},
    {"key_sha256": KEY_SHA256.upper(), "offline_copy_confirmed": True},
    {"key_sha256": KEY_SHA256[:-1], "offline_copy_confirmed": True},
    {"key_sha256": KEY_SHA256, "offline_copy_confirmed": 1},
    {"key_sha256": KEY_SHA256, "offline_copy_confirmed": "true"},
    {"key_sha256": KEY_SHA256, "offline_copy_confirmed": True, "key_hex": KEY_HEX},
])
def test_bad_body_on_verified(api, body):
    _, client = api.ready()
    assert client.put(f"{BASE}/rings/{REAL}/key", content=json.dumps({"key_hex": KEY_HEX}).encode()).status_code == 204
    res = client.put(f"{BASE}/rings/{REAL}/key/verified", content=json.dumps(body).encode())
    assert_error(res, 400, "bad_body", KEY_HEX)
    assert keys.summary(REAL).verified is False and keys.summary(REAL).offline_copy_confirmed is False


# --- ring state and role ----------------------------------------------------------------------------

def test_unauthorised_unregistered_and_ended_rings(api):
    _, client = api.device()
    body = batch(records=[rec(1000)])
    # Not authorised: upload and endpoints 3, 4 and 5.
    assert_error(upload(client, body), 403, "ring_not_authorised")
    assert_error(api.register(client), 403, "ring_not_authorised")
    assert_error(client.put(f"{BASE}/rings/{REAL}/key", content=json.dumps({"key_hex": KEY_HEX}).encode()), 403,
                 "ring_not_authorised", KEY_HEX)
    assert_error(client.put(f"{BASE}/rings/{REAL}/key/verified",
                            content=json.dumps({"key_sha256": KEY_SHA256, "offline_copy_confirmed": False}).encode()),
                 403, "ring_not_authorised")
    assert keys.summary(REAL).escrowed is False
    assert rows("SELECT * FROM ring_device") == []
    # Authorised but not registered: the upload is refused and nothing is stored.
    api.authorise()
    assert client.get(f"{BASE}/rings/{REAL}").json()["state"] == "authorised"
    assert_error(upload(client, body), 403, "ring_not_registered")
    assert rows("SELECT COUNT(*) FROM ring_upload_batch") == [(0,)]
    # Registered: stored.
    assert api.register(client).json()["state"] == "registered"
    assert upload(client, body).json()["status"] == "stored"
    # Ended: stored and answered 200 like any other.
    api.clock.now = NOW + DAY
    with tx() as conn:
        store.end_ownership(conn, REAL, NOW + HOUR, api.clock.now, force=False)
    assert client.get(f"{BASE}/rings/{REAL}").json()["state"] == "ended"
    res = upload(client, batch(records=[rec(2000)]))
    assert res.status_code == 200 and res.json()["status"] == "stored" and res.json()["ring"]["records_total"] == 2


def test_role_checks_come_before_authorisation_checks(api):
    """Neither serial is authorised: the answer is the role's, not ring_not_authorised."""
    _, client = api.device()
    key_body = json.dumps({"key_hex": KEY_HEX}).encode()
    verified_body = json.dumps({"key_sha256": KEY_SHA256, "offline_copy_confirmed": False}).encode()
    # Live: a synthetic serial is refused.
    assert_error(upload(client, batch(serial=SYNTH, records=[rec(1)])), 403, "synthetic_serial")
    assert_error(api.register(client, SYNTH), 403, "synthetic_serial")
    assert_error(client.put(f"{BASE}/rings/{SYNTH}/key", content=key_body), 403, "synthetic_serial", KEY_HEX)
    assert_error(client.put(f"{BASE}/rings/{SYNTH}/key/verified", content=verified_body), 403, "synthetic_serial")
    # Scratch: a real serial is refused, and key escrow does not exist at all.
    api.role("scratch")
    assert_error(upload(client, batch(serial=REAL, records=[rec(1)])), 403, "role_mismatch")
    assert_error(api.register(client, REAL), 403, "role_mismatch")
    for serial in (REAL, SYNTH):
        assert_error(client.put(f"{BASE}/rings/{serial}/key", content=key_body), 403, "role_mismatch", KEY_HEX)
        assert_error(client.put(f"{BASE}/rings/{serial}/key/verified", content=verified_body), 403, "role_mismatch")
    assert rows("SELECT * FROM ring_device") == []
    assert not keys.summary(REAL).escrowed and not keys.summary(SYNTH).escrowed


def test_role_rules_hold_for_authorised_rings_too(api):
    _, client = api.device()
    api.authorise(SYNTH)
    api.authorise(REAL)
    assert_error(api.register(client, SYNTH), 403, "synthetic_serial")
    assert_error(upload(client, batch(serial=SYNTH)), 403, "synthetic_serial")
    api.role("scratch")
    assert_error(api.register(client, REAL), 403, "role_mismatch")
    assert_error(upload(client, batch(serial=REAL)), 403, "role_mismatch")
    # Escrow is refused on scratch even for the synthetic ring a scratch instance requires.
    assert api.register(client, SYNTH).status_code == 200
    assert_error(client.put(f"{BASE}/rings/{SYNTH}/key", content=json.dumps({"key_hex": KEY_HEX}).encode()), 403,
                 "role_mismatch", KEY_HEX)
    assert not keys.summary(SYNTH).escrowed
    assert upload(client, batch(serial=SYNTH, records=[rec(1)])).json()["new"] == 1


# --- registration over HTTP -------------------------------------------------------------------------

def test_registration_answers_the_ring_object_and_ignores_extra_fields(api):
    device_id, client = api.device()
    api.authorise(created=NOW - DAY)
    res = api.register(client, REAL, tz=LISBON, offset=0, cutover_utc_ms=1, time_ms=2, state="ended", junk=[1, {}])
    assert res.status_code == 200
    ring = res.json()
    assert (ring["serial"], ring["state"], ring["cutover_utc_ms"], ring["registered_at_ms"]) == (
        REAL, "registered", NOW, NOW)   # the server's clock; the client's "cutover_utc_ms" is ignored
    assert (ring["hardware_id"], ring["firmware"], ring["end_utc_ms"]) == ("HW1", "1.2.3", None)
    assert ring["key"] == {"escrowed": False, "fingerprint": None, "verified": False,
                           "offline_copy_confirmed": False, "confirmed_copies": 0, "warning": service.KEY_WARNING,
                           "pending": None}
    assert rows("SELECT at_ms, tz_name, utc_offset_s, device_id FROM ring_timezone") == [(NOW, LISBON, 0, device_id)]
    assert client.get(f"{BASE}/rings/{REAL}").json() == ring


def test_registration_cannot_move_an_existing_cutover(api):
    _, client = api.ready()
    api.clock.now = NOW + 5 * DAY
    res = api.register(client, REAL, tz=NEW_YORK, offset=-18000, firmware="2.0.0", hardware_id=None)
    assert res.status_code == 200
    ring = res.json()
    assert (ring["cutover_utc_ms"], ring["registered_at_ms"], ring["firmware"], ring["hardware_id"]) == (
        NOW, NOW, "2.0.0", "HW1")
    assert rows("SELECT at_ms, tz_name FROM ring_timezone") == [(NOW, LISBON)]


def test_registration_answers_409_while_another_ring_is_registered(api):
    _, client = api.ready(REAL)
    api.authorise(REAL2)
    before = snapshot()
    assert_error(api.register(client, REAL2), 409, "another_ring_active")
    assert snapshot() == before
    assert client.get(f"{BASE}/rings/{REAL2}").json()["state"] == "authorised"


def test_registration_with_an_unknown_zone_computes_cutover_at_from_the_offset(api):
    _, client = api.device()
    api.authorise()
    api.clock.now = ms(2027, 3, 1, 10)
    ring = api.register(client, REAL, tz=UNKNOWN_ZONE, offset=19800).json()
    assert ring["cutover_at"] == "2027-03-01T15:30:00"
    assert rows("SELECT tz_name, utc_offset_s FROM ring_timezone") == [(UNKNOWN_ZONE, 19800)]


def test_a_batch_naming_an_unknown_zone_is_stored_with_its_entries_as_sent(api):
    _, client = api.ready()
    entries = [{"at_ms": NOW - 5, "tz": UNKNOWN_ZONE, "utc_offset_s": 19800},
               {"at_ms": NOW - 4, "tz": "localtime", "utc_offset_s": -3600}]
    res = upload(client, batch(records=[rec(1)], phone_tz=UNKNOWN_ZONE, tz_log=entries))
    assert res.status_code == 200 and res.json()["status"] == "stored"
    assert rows("SELECT at_ms, tz_name, utc_offset_s FROM ring_timezone WHERE batch_pk = 1 ORDER BY at_ms") == [
        (NOW - 5, UNKNOWN_ZONE, 19800), (NOW - 4, "localtime", -3600)]
    assert json.loads(one("SELECT header FROM ring_upload_batch")[0])["phone"]["tz"] == UNKNOWN_ZONE


def test_tz_entries_out_of_range_are_dropped_and_the_anchor_is_stored(api):
    _, client = api.device()
    api.authorise(created=NOW - 10 * DAY)
    api.register(client)
    entries = [{"at_ms": NOW + 600_001, "tz": NEW_YORK, "utc_offset_s": -18000},       # future
               {"at_ms": NOW - 11 * DAY - 1, "tz": NEW_YORK, "utc_offset_s": -18000},  # before created less a day
               {"at_ms": NOW - 11 * DAY, "tz": "Asia/Tokyo", "utc_offset_s": 32400}]
    res = upload(client, batch(records=[rec(4242)], final=True, tz_log=entries,
                               anchor={"ring_ms": 4242, "unix_ms": NOW - 1}))
    assert res.status_code == 200
    assert rows("SELECT at_ms, tz_name FROM ring_timezone WHERE batch_pk IS NOT NULL") == [
        (NOW - 11 * DAY, "Asia/Tokyo")]
    assert rows("SELECT ring_ms, unix_ms, batch_pk FROM ring_phone_anchor") == [(4242, NOW - 1, 1)]


def test_the_resume_cursor_comes_from_stored_rows(api):
    _, client = api.ready()
    assert client.get(f"{BASE}/rings/{REAL}").json()["resume_cursor_ms"] == 0
    res = upload(client, batch(records=[rec(3 * DAY), rec(2 * DAY)]))
    assert res.json()["ring"]["resume_cursor_ms"] == 2 * DAY
    assert upload(client, batch(final=True)).json()["ring"]["resume_cursor_ms"] == 2 * DAY
    assert upload(client, batch(records=[rec(500)])).json()["ring"]["resume_cursor_ms"] == 0
    assert client.get(f"{BASE}/rings/{REAL}").json()["resume_cursor_ms"] == 0


# --- keys over HTTP ---------------------------------------------------------------------------------

def put_key(client, key_hex=KEY_HEX, serial=REAL):
    return client.put(f"{BASE}/rings/{serial}/key", content=json.dumps({"key_hex": key_hex}).encode())


def put_verified(client, sha=KEY_SHA256, offline=False, serial=REAL):
    body = {"key_sha256": sha, "offline_copy_confirmed": offline}
    return client.put(f"{BASE}/rings/{serial}/key/verified", content=json.dumps(body).encode())


def test_escrow_then_a_second_different_key_gives_409_and_changes_nothing(api, data_dir):
    import os

    device_id, client = api.ready()
    res = put_key(client)
    assert (res.status_code, res.content) == (204, b"")
    assert put_key(client).status_code == 204                           # the same key again
    key_file = os.path.join(data_dir, keys.FILE_NAME)
    with open(key_file, "rb") as f:
        stored = f.read()
    assert_error(put_key(client, OTHER_KEY_HEX), 409, "key_exists", KEY_HEX, OTHER_KEY_HEX)
    with open(key_file, "rb") as f:
        assert f.read() == stored
    current = keys.all_keys(REAL)
    assert [k["key_hex"] for k in current] == [KEY_HEX] and current[0]["device_id"] == device_id
    assert client.get(f"{BASE}/rings/{REAL}").json()["key"]["fingerprint"] == KEY_FINGERPRINT


def test_confirmed_copies_and_the_verified_endpoint(api):
    _, client = api.ready()

    def key_block():
        return client.get(f"{BASE}/rings/{REAL}").json()["key"]

    assert key_block()["confirmed_copies"] == 0 and key_block()["warning"] == service.KEY_WARNING
    # No key stored: the verified call cannot match.
    assert_error(put_verified(client), 409, "key_mismatch")
    assert put_key(client).status_code == 204
    # a1 C-1: 1 after escrow alone; `verified` is separate and does not count.
    assert key_block() == {"escrowed": True, "fingerprint": KEY_FINGERPRINT, "verified": False,
                           "offline_copy_confirmed": False, "confirmed_copies": 1, "warning": service.KEY_WARNING,
                           "pending": None}
    wrong = hashlib.sha256(bytes.fromhex(OTHER_KEY_HEX)).hexdigest()
    assert_error(put_verified(client, wrong, offline=True), 409, "key_mismatch", KEY_HEX)
    assert key_block()["verified"] is False and key_block()["confirmed_copies"] == 1
    res = put_verified(client, offline=False)
    assert (res.status_code, res.content) == (204, b"")
    assert key_block()["verified"] is True and key_block()["confirmed_copies"] == 1
    # 2 with the offline copy, and the warning goes.
    assert put_verified(client, offline=True).status_code == 204
    assert key_block() == {"escrowed": True, "fingerprint": KEY_FINGERPRINT, "verified": True,
                           "offline_copy_confirmed": True, "confirmed_copies": 2, "warning": None, "pending": None}
    assert keys.all_keys(REAL)[0]["key_hex"] == KEY_HEX                  # key material never changed


def test_no_response_and_no_log_line_contains_key_material(api, caplog):
    import logging

    caplog.set_level(logging.DEBUG)
    _, client = api.ready()
    owner = api.owner()
    responses = [
        put_key(client),
        put_key(client),
        put_key(client, OTHER_KEY_HEX),
        put_verified(client, offline=True),
        put_verified(client, hashlib.sha256(bytes.fromhex(OTHER_KEY_HEX)).hexdigest()),
        client.put(f"{BASE}/rings/{REAL}/key", content=json.dumps({"key_hex": KEY_HEX, "x": 1}).encode()),
        client.get(f"{BASE}/rings/{REAL}"),
        client.get(f"{BASE}/rings/{REAL}/key"),
        client.get(f"{BASE}/status"),
        owner.get(f"{BASE}/status"),
        owner.get(f"{BASE}/rings/{REAL}"),
        api.register(client),
        upload(client, batch(records=[rec(1)])),
    ]
    assert [r.status_code for r in responses] == [204, 204, 409, 204, 409, 400, 200, 404, 200, 200, 200, 200, 200]
    secrets = (KEY_HEX, KEY_HEX.upper(), OTHER_KEY_HEX, KEY_SHA256, bytes.fromhex(KEY_HEX).decode("latin-1"))
    for res in responses:
        for secret in secrets:
            assert secret not in res.text
            assert secret not in json.dumps(dict(res.headers))
    assert KEY_FINGERPRINT in responses[6].text                          # the fingerprint is the only trace
    for secret in secrets:
        assert secret not in caplog.text


def test_the_cutover_is_the_verified_time_on_live_and_now_on_scratch(api, monkeypatch):
    """a1 I1-1 / C3-A4: V comes from ring_keys.json on a live instance; a scratch instance uses its clock."""
    _, client = api.device()
    api.authorise(created=NOW - DAY)
    verified_at = NOW + 2 * HOUR
    monkeypatch.setattr(keys, "_now_ms", lambda: verified_at)
    assert put_key(client).status_code == 204 and put_verified(client).status_code == 204
    api.clock.now = NOW + 3 * DAY                                        # an outage before registration
    ring = api.register(client).json()
    assert (ring["cutover_utc_ms"], ring["registered_at_ms"]) == (verified_at, NOW + 3 * DAY)

    api.role("scratch")
    api.authorise(SYNTH, created=NOW - DAY)
    with tx() as conn:
        conn.execute("UPDATE ring_device SET end_utc_ms = ?, end_at = '2027-01-17 14:00:00.000000' WHERE serial = ?",
                     (NOW + 2 * DAY, REAL))
    # Even with a verified key on file for the serial, a scratch instance does not read it.
    keys.replace(SYNTH, bytes.fromhex(KEY_HEX))
    keys.mark_verified(SYNTH, KEY_SHA256, False)
    ring = api.register(client, SYNTH).json()
    assert ring["cutover_utc_ms"] == NOW + 3 * DAY


# --- limits (A3) ------------------------------------------------------------------------------------

def test_rate_limit_per_device_token(api, monkeypatch):
    tick = [1000.0]
    monkeypatch.setattr(ring_routes, "_monotonic", lambda: tick[0])
    _, phone = api.ready()
    _, other = api.device("second", OTHER_CERT)
    ring_routes.limits.reset()                                 # the registration above was a request too
    monkeypatch.setattr(ring_routes, "RATE_MAX_REQUESTS", 3)
    for _ in range(3):
        assert phone.get(f"{BASE}/status").status_code == 200
        tick[0] += 10
    res = phone.get(f"{BASE}/status")
    assert_error(res, 429, "rate")
    assert res.headers["Retry-After"] == "571"                 # the oldest request leaves the window in 570 s
    assert_error(upload(phone, batch(records=[rec(1)])), 429, "rate")
    assert_error(phone.get(f"{BASE}/nothing"), 429, "rate")
    assert rows("SELECT COUNT(*) FROM ring_upload_batch") == [(0,)]
    # Per device token: another device and the owner are not held back.
    assert other.get(f"{BASE}/status").status_code == 200
    for _ in range(5):
        assert api.owner().get(f"{BASE}/status").status_code == 200
    # A refused request is not counted, so waiting Retry-After is enough.
    tick[0] = 1000.0 + 600.5
    assert phone.get(f"{BASE}/status").status_code == 200
    assert_error(phone.get(f"{BASE}/status"), 429, "rate")


def test_the_real_rate_limit_is_300_per_10_minutes(api):
    assert (ring_routes.RATE_MAX_REQUESTS, ring_routes.RATE_WINDOW_S) == (300, 600)
    assert ring_routes.BYTE_BUDGET_PER_DAY == 256 * 1024 * 1024 and ring_routes.MIN_FREE_BYTES == 3 * 1024 ** 3
    limits = ring_routes.Limits()
    assert [limits.request("a") for _ in range(300)] == [None] * 300
    assert limits.request("a") is not None and limits.request("b") is None


def test_byte_budget_per_device_and_utc_day(api, monkeypatch):
    _, phone = api.ready()
    _, other = api.device("second", OTHER_CERT)
    body = batch(records=[rec(i) for i in range(50)])
    monkeypatch.setattr(ring_routes, "BYTE_BUDGET_PER_DAY", 2 * len(body) + 10)
    wall = [ms(2027, 1, 15, 23, 0, 0) / 1000]
    monkeypatch.setattr(ring_routes, "_wall_clock", lambda: wall[0])
    assert upload(phone, body).status_code == 200
    assert upload(phone, body).json()["status"] == "duplicate"         # a duplicate still spends its bytes
    res = upload(phone, batch(records=[rec(i) for i in range(50, 100)]))
    assert_error(res, 429, "byte_budget")
    assert res.headers["Retry-After"] == "3601"                        # until the next UTC day
    assert one("SELECT COUNT(*) FROM ring_upload_batch")[0] == 1
    # The small endpoints draw on the same budget.
    assert_error(api.register(phone), 429, "byte_budget")
    # Another device has its own budget; the next UTC day starts a new one.
    assert upload(other, batch(records=[rec(i) for i in range(100, 150)])).status_code == 200
    wall[0] += 3601
    assert upload(phone, batch(records=[rec(i) for i in range(50, 100)])).status_code == 200


def test_a_refused_upload_does_not_spend_the_byte_budget(api, monkeypatch):
    _, phone = api.ready()
    ring_routes.limits.reset()                                          # the registration spent some bytes
    body = batch(records=[rec(1)])
    monkeypatch.setattr(ring_routes, "BYTE_BUDGET_PER_DAY", len(body))
    assert_error(phone.post(f"{BASE}/batches", content=body), 415, "bad_media_type")
    monkeypatch.setattr(ring_routes, "_free_bytes", lambda: 0)
    assert_error(upload(phone, body), 507, "disk_low")
    monkeypatch.setattr(ring_routes, "_free_bytes", lambda: ring_routes.MIN_FREE_BYTES)
    assert upload(phone, body).status_code == 200


def test_the_small_endpoints_spend_the_byte_budget(api, monkeypatch):
    """Endpoints 3 to 5 draw on the same per-device budget as the upload (A3: all device-token calls)."""
    _, phone = api.ready()
    body = batch(records=[rec(1)])
    monkeypatch.setattr(ring_routes, "BYTE_BUDGET_PER_DAY", len(body) + 10)
    monkeypatch.setattr(ring_routes, "_wall_clock", lambda: ms(2027, 1, 15, 12) / 1000)
    ring_routes.limits.reset()
    assert api.register(phone).status_code == 200                       # a body of well over 10 bytes
    assert_error(upload(phone, body), 429, "byte_budget")
    # Control: without the registration's bytes the same upload fits the budget.
    ring_routes.limits.reset()
    assert upload(phone, body).status_code == 200


def test_disk_low(api, monkeypatch):
    _, client = api.ready()
    body = batch(records=[rec(1)])
    monkeypatch.setattr(ring_routes, "_free_bytes", lambda: ring_routes.MIN_FREE_BYTES - 1)
    res = upload(client, body)
    assert_error(res, 507, "disk_low")
    assert "Retry-After" not in res.headers
    assert rows("SELECT COUNT(*) FROM ring_upload_batch") == [(0,)]
    # Only the upload is held back.
    assert client.get(f"{BASE}/status").status_code == 200
    monkeypatch.setattr(ring_routes, "_free_bytes", lambda: ring_routes.MIN_FREE_BYTES)
    assert upload(client, body).status_code == 200


def test_free_bytes_reads_the_data_directory_volume(api, monkeypatch, data_dir):
    import shutil

    monkeypatch.undo()
    assert ring_routes._free_bytes() == pytest.approx(shutil.disk_usage(data_dir).free, rel=0.05)


# --- busy -------------------------------------------------------------------------------------------

def test_busy_when_another_connection_holds_the_write_lock(api, monkeypatch):
    _, client = api.ready()
    body = batch(records=[rec(1000), rec(2000)], final=True, anchor={"ring_ms": 2000, "unix_ms": NOW})
    before = snapshot()
    monkeypatch.setattr(db, "BUSY_TIMEOUT_S", 0.3)
    holder = db.connect()
    holder.execute("BEGIN IMMEDIATE")
    try:
        res = upload(client, body)
        assert_error(res, 503, "busy")
        assert res.headers["Retry-After"] == "30"
        res = api.register(client, REAL, firmware="9.9.9")
        assert_error(res, 503, "busy")
        assert res.headers["Retry-After"] == "30"
    finally:
        holder.execute("ROLLBACK")
        holder.close()
    assert snapshot() == before
    # The app retries the same bytes and the batch is stored whole.
    res = upload(client, body)
    assert res.status_code == 200 and (res.json()["status"], res.json()["new"]) == ("stored", 2)


def test_busy_at_commit_time_stores_nothing(api, monkeypatch):
    """A reader that holds its snapshot blocks the commit, not the writes: the whole batch is rolled back."""
    _, client = api.ready()
    body = batch(records=[rec(1000), rec(2000)], final=True, anchor={"ring_ms": 2000, "unix_ms": NOW},
                 tz_log=[{"at_ms": NOW - 1, "tz": NEW_YORK, "utc_offset_s": -18000}])
    before = snapshot()
    monkeypatch.setattr(db, "BUSY_TIMEOUT_S", 0.3)
    reader = db.connect()
    reader.execute("BEGIN")
    reader.execute("SELECT COUNT(*) FROM ring_device").fetchall()       # takes and keeps the shared lock
    try:
        res = upload(client, body)
        assert_error(res, 503, "busy")
        assert res.headers["Retry-After"] == "30"
    finally:
        reader.execute("ROLLBACK")
        reader.close()
    assert snapshot() == before
    assert upload(client, body).json()["new"] == 2
    assert one("SELECT COUNT(*) FROM ring_phone_anchor")[0] == 1


def test_busy_on_a_read(api, monkeypatch):
    _, client = api.ready()
    monkeypatch.setattr(db, "BUSY_TIMEOUT_S", 0.3)
    holder = db.connect()
    holder.execute("BEGIN EXCLUSIVE")
    try:
        for path in ("/status", f"/rings/{REAL}"):
            res = client.get(BASE + path)
            assert_error(res, 503, "busy")
            assert res.headers["Retry-After"] == "30"
    finally:
        holder.execute("ROLLBACK")
        holder.close()
    assert client.get(f"{BASE}/status").status_code == 200


def test_an_unexpected_failure_answers_a_fixed_500_and_stores_nothing(api, monkeypatch, caplog):
    _, client = api.ready()
    before = snapshot()
    marker = "SECRET-IN-EXCEPTION"

    def boom(conn, ring_id):
        raise RuntimeError(marker)

    monkeypatch.setattr(store, "_records_total", boom)
    res = upload(client, batch(records=[rec(1), rec(2)]))
    assert res.status_code == 500 and res.json() == {"detail": "Internal error.", "code": "internal"}
    assert marker not in caplog.text and "RuntimeError" in caplog.text
    monkeypatch.undo()
    assert snapshot() == before


# --- status -----------------------------------------------------------------------------------------

STATUS_KEYS = {"contract", "role", "server_time_ms", "rings", "backup", "import_retry"}


def session_client(api) -> TestClient:
    auth.set_password(PASSWORD)
    client = TestClient(api.app)
    assert client.post("/api/auth/login", json={"password": PASSWORD}).status_code == 200
    return client


def test_status_for_each_kind_of_caller(api):
    device_id, client = api.ready()
    upload(client, batch(records=[rec(1)]))
    for_device = client.get(f"{BASE}/status")
    assert for_device.status_code == 200
    body = for_device.json()
    assert set(body) == STATUS_KEYS                                     # no `devices` for a device token
    assert (body["contract"], body["role"], body["server_time_ms"]) == (1, "live", NOW)
    assert [ring["serial"] for ring in body["rings"]] == [REAL]
    assert body["rings"][0] == client.get(f"{BASE}/rings/{REAL}").json()
    assert body["backup"] == {"last_ok_at_ms": None}

    for owner in (api.owner(), session_client(api)):
        full = owner.get(f"{BASE}/status").json()
        assert set(full) == STATUS_KEYS | {"devices", "sync_log"}
        assert len(full["devices"]) == 1
        listed = full["devices"][0]
        assert set(listed) == {"id", "name", "created_at", "first_used_at", "revoked"}
        assert (listed["id"], listed["name"], listed["revoked"]) == (device_id, "phone", False)
        assert listed["first_used_at"] is not None
        assert full["rings"] == body["rings"]
        assert owner.get(f"{BASE}/rings/{REAL}").json() == body["rings"][0]


def test_status_lists_every_ring_and_the_scratch_role(api):
    api.role("scratch")
    _, client = api.device(cert=None)
    assert client.get(f"{BASE}/status").json()["rings"] == []
    for serial in ("SYNTHETICB", "SYNTHETICA"):
        api.authorise(serial)
    body = client.get(f"{BASE}/status").json()
    assert body["role"] == "scratch"
    assert [(ring["serial"], ring["state"]) for ring in body["rings"]] == [
        ("SYNTHETICB", "authorised"), ("SYNTHETICA", "authorised")]


def test_status_shows_the_backup_time(api, data_dir):
    import os

    _, client = api.ready()
    path = os.path.join(data_dir, service.BACKUP_STATUS_NAME)

    def backup(content=None):
        if content is not None:
            with open(path, "w", encoding="utf-8") as f:
                f.write(content)
        return client.get(f"{BASE}/status").json()["backup"]

    assert backup() == {"last_ok_at_ms": None}                           # the file is absent
    assert backup(json.dumps({"last_ok_at_ms": 1_800_000_000_123, "archive": "backup-1.tar.gpg"})) == {
        "last_ok_at_ms": 1_800_000_000_123}
    for malformed in ("", "not json", "[]", '{"last_ok_at_ms": "soon"}', '{"last_ok_at_ms": true}',
                      '{"last_ok_at_ms": -5}', '{"archive": "x"}'):
        assert backup(malformed) == {"last_ok_at_ms": None}


# Values planted as readings by the no-reading-values test, as they would show in a response. None of them
# can occur by chance in what a status holds that changes from run to run: a device id is 8 hex digits and
# a stored time ("2026-12-08T21:44:56+00:00") has runs of at most 4 digits, so neither can hold a number of
# 9 digits or more, a '.', a '+', a 'q' or a word. The record body is looked for by its first 4 bytes, in
# hex and in base64 (of 4 or 5 bytes), so a dump of only its start is caught too; a random 8-hex id is
# "deadbeef" with a chance of 2**-32. (The earlier 3-digit values were found in a random id in about 0.3%
# of runs.)
RING_BPM, EXPORT_BPM, SKIN_TEMP = 173173173, 181181181, 36.66
RECORD_BODY = b"\xde\xad\xbe\xef\x17"
READING_TEXTS = ("173173173", "181181181", "36.66", "deadbeef", "3q2+7", "bpm", "skin_temp")


def reading_values_in(text: str) -> list:
    return [value for value in READING_TEXTS if value in text]


def plant_readings(api):
    """The ring, one upload whose record body is RECORD_BODY, and readings in every table the decoder writes."""
    _, client = api.ready()
    upload(client, batch(records=[rec(1, body=RECORD_BODY)]))
    ring_id = one("SELECT id FROM ring_device")[0]
    with tx() as conn:
        conn.execute("INSERT INTO heart_rate (timestamp, bpm, source, ring_id) VALUES (?, ?, 'ring', ?)",
                     (db.sql_datetime(datetime(2027, 1, 16, 3, 4, 5)), RING_BPM, ring_id))
        conn.execute("INSERT INTO temperature (timestamp, skin_temp, ring_id) VALUES (?, ?, ?)",
                     (db.sql_datetime(datetime(2027, 1, 16, 3, 4, 5)), SKIN_TEMP, ring_id))
        conn.execute("INSERT INTO heart_rate (timestamp, bpm, source) VALUES (?, ?, 'export')",
                     (db.sql_datetime(datetime(2027, 1, 16, 4, 4, 5)), EXPORT_BPM))
    return client


def test_status_has_no_reading_values(api):
    """Readings are planted in every table the decoder writes; none of their values reaches a response."""
    client = plant_readings(api)
    texts = [api.owner().get(f"{BASE}/status").text, client.get(f"{BASE}/status").text,
             client.get(f"{BASE}/rings/{REAL}").text]
    for text in texts:
        assert reading_values_in(text) == []
    # What it does say about them: when the newest one was, and how many export rows lie after the start.
    ring = json.loads(texts[0])["rings"][0]
    assert ring["last_record_local"] == "2027-01-16T03:04:05" and ring["export_rows_after_cutover"] == 1
    assert "last_record_utc_ms" not in ring                       # withdrawn (amendment 17 section S)


def test_the_reading_check_cannot_meet_a_planted_value_by_chance(api):
    """
    The check above over 10,000 generated device ids and stored times, each put in place of the real ones
    in the real responses: no planted value ever occurs. The 3-digit values used before occur in some ids.
    """
    client = plant_readings(api)
    texts = [api.owner().get(f"{BASE}/status").text, client.get(f"{BASE}/status").text,
             client.get(f"{BASE}/rings/{REAL}").text]
    device_id = devices.list_devices()[0]["id"]
    stored_time = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\+00:00")      # devices._utc_now_iso's form
    assert device_id in texts[0] and len(stored_time.findall(texts[0])) == 2   # created_at, first_used_at
    rng = random.Random(20261208)
    start = datetime(2020, 1, 1, tzinfo=timezone.utc).timestamp()
    old_hits = 0
    for _ in range(10_000):
        new_id = f"{rng.getrandbits(32):08x}"                                  # secrets.token_hex(4)'s form
        when = datetime.fromtimestamp(start + rng.randrange(20 * 365 * 86400), timezone.utc).isoformat()
        for text in texts:
            assert reading_values_in(stored_time.sub(when, text.replace(device_id, new_id))) == [], (new_id, when)
        old_hits += any(old in new_id or old in when for old in ("173", "181"))
    assert 0 < old_hits < 100                                                  # about 0.3% of ids


def test_status_decode_object_keys(api):
    _, client = api.ready()
    decode = client.get(f"{BASE}/status").json()["rings"][0]["decode"]
    assert set(decode) == {"version", "pending", "last_ok_at_ms", "last_error", "undated_records",
                           "outside_interval_records", "approx_dated_records", "ambiguous_records", "collided_rows",
                           "failed_records", "failed_met_records", "failed_chunks", "undated_windows",
                           "far_windows", "dropped_anchors"}


# --- import_retry: WP4's helpers, called directly (a15 D-1 point 7, a16 S) ----------------------------

EXPORT_A, EXPORT_B, EXPORT_C = b"export A" * 500, b"export B" * 500, b"export C" * 500
NOTHING_KEPT = {"count": 0, "oldest_age_s": None, "retryable_sha256": None, "retryable_age_s": None}


@pytest.fixture
def kept(api, tmp_path, monkeypatch):
    """
    WP4's retry files in a scratch directory, on the API's clock, with a stub import that fails or
    completes. sync.py reads CRACKED_OURA_DATA_DIR on every call; the database and the ring files stay
    where they are (database.BASE_DIR).
    """
    from backend.src import sync
    from backend.src.ingestion import OuraParser

    data = tmp_path / "retry-data"
    data.mkdir(mode=0o700)
    monkeypatch.setenv("CRACKED_OURA_DATA_DIR", str(data))
    monkeypatch.setattr(sync, "_now_ms", api.clock)
    outcome = {"error": None}

    def parse_zip(parser, zip_path, work_dir=None):
        if outcome["error"] is not None:
            raise outcome["error"]

    monkeypatch.setattr(OuraParser, "parse_zip", parse_zip)

    def run(content: bytes, fail: bool) -> str:
        sha = hashlib.sha256(content).hexdigest()
        path = tmp_path / f"{sha[:12]}.zip"
        path.write_bytes(content)
        outcome["error"] = RuntimeError("the import failed") if fail else None
        if fail:
            with pytest.raises(RuntimeError):
                sync.ingest_export(str(path))
        else:
            sync.ingest_export(str(path))
        outcome["error"] = None
        return sha

    return types.SimpleNamespace(data=data, copies=data / "import_retry", run=run, sync=sync)


def retry_status(api, client):
    """The import_retry object for a device and for the owner, which must agree, after checking that its
    four documented keys are WP4's own answer, unchanged."""
    body = client.get(f"{BASE}/status").json()["import_retry"]
    assert api.owner().get(f"{BASE}/status").json()["import_retry"] == body
    from backend.src import sync

    assert body == sync.import_retry_status(api.clock.now)
    return body


def test_import_retry_is_wp4s_status_plus_the_age_of_the_newest_kept_copy(api, kept):
    _, client = api.ready()
    # Nothing kept: every key is there, the additions too, and null (a16 S).
    assert retry_status(api, client) == NOTHING_KEPT
    t = api.clock.now
    sha_a = kept.run(EXPORT_A, fail=True)                               # A fails at t: kept and advised
    assert retry_status(api, client) == {"count": 1, "oldest_age_s": 0, "retryable_sha256": sha_a,
                                         "retryable_age_s": 0}
    api.clock.now = t + 2 * DAY
    sha_b = kept.run(EXPORT_B, fail=True)                               # B fails two days later
    api.clock.now = t + 3 * DAY + 5_999                                 # ages are whole seconds, rounded down
    assert retry_status(api, client) == {"count": 2, "oldest_age_s": 3 * 86_400 + 5, "retryable_sha256": sha_b,
                                         "retryable_age_s": 86_400 + 5}  # the newest copy's age, not the oldest's
    # An import that completes removes every kept copy (a15 D-1 point 3): nothing is shown any more.
    kept.run(EXPORT_C, fail=False)
    assert retry_status(api, client) == NOTHING_KEPT


def test_import_retry_vector_of_a16_d1_advises_nothing(api, kept):
    """
    a16 D-1 vector: export A fails at t; export B completes at t + 1 h and the process is killed after B's
    copy is gone and before A's is removed. A's copy is older than the last completed import: the status
    advises nothing, though it still counts the copy and gives its age.
    """
    import os

    _, client = api.ready()
    t = api.clock.now
    sha_a = kept.run(EXPORT_A, fail=True)
    copy = kept.copies / f"{sha_a}.zip"
    saved = copy.read_bytes()
    api.clock.now = t + HOUR
    kept.run(EXPORT_B, fail=False)
    assert not copy.exists()
    copy.write_bytes(saved)                                             # the removal the kill prevented
    os.chmod(copy, 0o600)
    os.utime(copy, ns=(t * 1_000_000, t * 1_000_000))                   # made at t, as before
    api.clock.now = t + 2 * HOUR
    assert kept.sync.import_retry_verdict(sha_a, api.clock.now) == "older_than_last_import"
    assert retry_status(api, client) == {"count": 1, "oldest_age_s": 7_200, "retryable_sha256": None,
                                         "retryable_age_s": 7_200}


# --- end to end with the generator ------------------------------------------------------------------

START = datetime(2026, 1, 5, 12, 0, 0, tzinfo=timezone.utc)
SERIES = {
    "plain": dict(nights=2),
    "sync_only": dict(nights=2, clock_records="sync_only"),
    "second_device": dict(nights=2, second_device=True),
    "out_of_order": dict(nights=3, out_of_order=0),
    "late_session": dict(nights=3, late_session=0),
    "unfinished_session": dict(nights=2, unfinished_session=0),
    "reboot_and_zone_change": dict(nights=3, reboots=[1], tz_changes=[(1, "Asia/Tokyo")]),
    "upload_delay": dict(nights=3, upload_delay=(0, 2)),
    "everything_late": dict(nights=3, second_device=True, late_session=1, unfinished_session=2,
                            clock_records="sync_only"),
}


class Model:
    """What the raw store must hold after a list of uploads, computed from the bodies alone."""

    def __init__(self, registered_at: int, registered_by: str) -> None:
        self.records = {}      # (tag, ring_ms, body) -> (ctl, flags, received_at_ms, device)
        self.anchors = set()
        self.zones = {registered_at: (LISBON, 0, registered_by)}
        self.battery = None
        self.cursor = 0
        self.batches = 0

    def add(self, body: bytes, received_at: int, device: str) -> int:
        parsed = wire.parse_batch(body)
        new = 0
        for record in parsed.records:
            identity = (record.tag, record.ring_ms, record.body)
            if identity not in self.records:
                self.records[identity] = (record.ctl, record.flags, received_at, device)
                new += 1
        header = parsed.header
        if header.anchor is not None:
            self.anchors.add((header.anchor.ring_ms, header.anchor.unix_ms))
        for entry in header.tz_log:
            self.zones.setdefault(entry.at_ms, (entry.tz, entry.utc_offset_s, device))
        if header.battery is not None and (self.battery is None or header.battery.at_ms > self.battery[1]):
            self.battery = (header.battery.percent, header.battery.at_ms)
        if parsed.records:
            self.cursor = max(0, max(r.ring_ms for r in parsed.records) - DAY)
        self.batches += 1
        return new


def stored_records():
    return {(tag, ring_ms, body): (ctl, flags, received, device) for tag, ring_ms, body, ctl, flags, received, device
            in rows("SELECT r.tag, r.ring_ms, r.body, r.ctl, r.flags, b.received_at_ms, b.device_id "
                    "FROM ring_record r JOIN ring_upload_batch b ON b.id = r.batch_pk")}


def start_scratch(api, registered_at):
    """A scratch instance with the generator's two clients and its ring registered at `registered_at`."""
    api.role("scratch")
    ids, clients = {}, {}
    for name in (synthetic_ring.PHONE_DEVICE, synthetic_ring.SECOND_DEVICE):
        ids[name], clients[name] = api.device(name, cert=None)
    api.clock.now = registered_at
    api.authorise(SYNTH)
    assert api.register(clients[synthetic_ring.PHONE_DEVICE], SYNTH).status_code == 200
    return ids, clients


@pytest.mark.parametrize("name", sorted(SERIES))
def test_generated_series_end_to_end(api, name):
    from conftest import _clear_ring_state

    synthetic = synthetic_ring.generate(11, START, serial=SYNTH, **SERIES[name])
    plan = synthetic_ring.upload_plan(synthetic)
    truth = set(synthetic.truth.true_unix_ms)
    registered_at = int(START.timestamp() * 1000) - 1000
    assert len(plan) == sum(len(s.batches) for s in synthetic.sessions)
    if SERIES[name].get("unfinished_session") is not None:
        finals = [wire.parse_batch(b).header.session.final for b in synthetic.sessions[
            SERIES[name]["unfinished_session"]].batches]
        assert finals and not any(finals)

    # 1. The plan, in its order, each batch at its own server time.
    ids, clients = start_scratch(api, registered_at)
    model = Model(registered_at, ids[synthetic_ring.PHONE_DEVICE])
    for planned in plan:
        device = synthetic.sessions[planned.session].device
        api.clock.now = planned.received_at_ms
        res = upload(clients[device], planned.body)
        assert res.status_code == 200, res.text
        expected_new = model.add(planned.body, planned.received_at_ms, ids[device])
        body = res.json()
        assert (body["status"], body["new"], body["server_time_ms"]) == ("stored", expected_new,
                                                                         planned.received_at_ms)
        assert body["received"] == len(wire.parse_batch(planned.body).records)
        assert body["ring"] == {"serial": SYNTH, "resume_cursor_ms": model.cursor,
                                "records_total": len(model.records)}

    # Nothing lost, nothing invented: exactly the generator's records, each stored once, each with the
    # ctl, flags, server time and device of the first upload that carried it.
    stored = stored_records()
    assert set(stored) == truth and len(truth) > 5000
    assert stored == model.records
    assert one("SELECT COUNT(*) FROM ring_record")[0] == len(truth)
    assert one("SELECT SUM(new_count), COUNT(*) FROM ring_upload_batch") == (len(truth), len(plan))
    assert set(rows("SELECT ring_ms, unix_ms FROM ring_phone_anchor")) == model.anchors
    assert {at: (tz, offset, device) for at, tz, offset, device in
            rows("SELECT at_ms, tz_name, utc_offset_s, device_id FROM ring_timezone")} == model.zones
    assert one("SELECT battery_percent, battery_at_ms FROM ring_device") == model.battery
    assert rows("SELECT decoder_version, pending FROM ring_decode_state") == [(0, 1)]
    tags = {tag for (tag,) in rows("SELECT DISTINCT tag FROM ring_record")}
    if SERIES[name].get("clock_records") == "sync_only":
        assert 0x85 not in tags and 0x42 in tags
    else:
        assert {0x85, 0x42} <= tags
    if name == "second_device":
        # The second device re-sent everything from cursor 0, after the phone, and added nothing.
        assert one("SELECT SUM(record_count), SUM(new_count) FROM ring_upload_batch WHERE device_id = ?",
                   (ids[synthetic_ring.SECOND_DEVICE],)) == (len(truth), 0)
    final_state = snapshot()
    ring = clients[synthetic_ring.PHONE_DEVICE].get(f"{BASE}/rings/{SYNTH}").json()
    assert (ring["records_total"], ring["resume_cursor_ms"]) == (len(truth), model.cursor)
    assert ring["last_upload"]["at_ms"] == plan[-1].received_at_ms

    # 2. Every batch again, backwards, a day later: all duplicates, not one row changed.
    api.clock.now = plan[-1].received_at_ms + DAY
    for planned in reversed(plan):
        res = upload(clients[synthetic.sessions[planned.session].device], planned.body)
        stored_new = one("SELECT new_count FROM ring_upload_batch WHERE batch_id = ?", (res.json()["batch_id"],))
        assert res.status_code == 200 and (res.json()["status"], res.json()["new"]) == ("duplicate", stored_new[0])
    assert snapshot() == final_state

    # 3. A fresh server, the same batches in a shuffled order: the same records, anchors and zones.
    _clear_ring_state()
    ring_routes.limits.reset()
    ids, clients = start_scratch(api, registered_at)
    shuffled = list(plan)
    random.Random(name).shuffle(shuffled)
    assert [p.body for p in shuffled] != [p.body for p in plan]
    api.clock.now = plan[-1].received_at_ms
    shuffled_model = Model(registered_at, ids[synthetic_ring.PHONE_DEVICE])
    for planned in shuffled:
        device = synthetic.sessions[planned.session].device
        res = upload(clients[device], planned.body)
        assert res.status_code == 200
        assert res.json()["new"] == shuffled_model.add(planned.body, api.clock.now, ids[device])
    assert set(stored_records()) == truth
    assert one("SELECT COUNT(*), SUM(new_count) FROM ring_upload_batch") == (len(plan), len(truth))
    assert set(rows("SELECT ring_ms, unix_ms FROM ring_phone_anchor")) == model.anchors
    assert {r[0] for r in rows("SELECT at_ms FROM ring_timezone")} == set(model.zones)
    assert one("SELECT battery_percent, battery_at_ms FROM ring_device") == model.battery


def test_a_killed_upload_loses_nothing_when_the_series_is_resent(api, monkeypatch):
    """Every third upload fails after its writes (a fixed 500); the app resends each file until a 200."""
    synthetic = synthetic_ring.generate(5, START, serial=SYNTH, nights=2, second_device=True)
    plan = synthetic_ring.upload_plan(synthetic)
    ids, clients = start_scratch(api, int(START.timestamp() * 1000) - 1000)
    real, calls = store._records_total, [0]

    def sometimes(conn, ring_id):
        calls[0] += 1
        if calls[0] % 3 == 0:
            raise RuntimeError("killed")
        return real(conn, ring_id)

    monkeypatch.setattr(store, "_records_total", sometimes)
    failures = 0
    for planned in plan:
        api.clock.now = planned.received_at_ms
        client = clients[synthetic.sessions[planned.session].device]
        res = upload(client, planned.body)
        while res.status_code != 200:
            assert res.status_code == 500
            failures += 1
            res = upload(client, planned.body)
        assert res.json()["status"] == "stored"                          # never "duplicate": nothing was half-stored
    assert failures >= 3
    assert set(stored_records()) == set(synthetic.truth.true_unix_ms)
    assert one("SELECT COUNT(*) FROM ring_upload_batch")[0] == len(plan)


# --- device token first use: the write runs off the event loop (auth.py, ring/devices.py) -----------

def test_the_first_use_write_runs_off_the_event_loop(api, monkeypatch):
    _, client = api.device()
    token = client.headers["Authorization"].split(" ", 1)[1]
    assert devices.first_use_pending(token, CERT) is True
    assert devices.first_use_pending(token, OTHER_CERT) is False        # not a token `verify` would accept
    assert devices.first_use_pending("cor1_00000000_" + "A" * 43, CERT) is False
    assert devices.first_use_pending("nonsense", None) is False

    seen = {"writes": []}
    real_write = devices.write_private

    def recording_write(path, text):
        seen["writes"].append(threading.get_ident())
        return real_write(path, text)

    async def loop_thread(request: Request):
        return {"thread": threading.get_ident()}

    monkeypatch.setattr(devices, "write_private", recording_write)
    api.app.router.routes.insert(0, APIRoute(f"{BASE}/whoami", loop_thread))
    try:
        res = client.get(f"{BASE}/whoami")
        assert res.status_code == 200
        loop_ident = res.json()["thread"]
        # The first request wrote first_used_at, with its fsync, in a worker thread.
        assert len(seen["writes"]) == 1 and seen["writes"][0] != loop_ident
        assert devices.list_devices()[0]["first_used_at"] is not None
        assert devices.first_use_pending(token, CERT) is False
        # Later requests write nothing and are checked in place.
        assert client.get(f"{BASE}/whoami").status_code == 200
        assert len(seen["writes"]) == 1
    finally:
        api.app.router.routes.pop(0)


def test_only_a_first_use_goes_to_a_worker_thread(api, monkeypatch):
    _, client = api.device()
    calls = []
    real_to_thread = asyncio.to_thread

    async def counting_to_thread(func, *args, **kwargs):
        calls.append(getattr(func, "__name__", str(func)))
        return await real_to_thread(func, *args, **kwargs)

    monkeypatch.setattr(auth.asyncio, "to_thread", counting_to_thread)
    assert_error(client.get(f"{BASE}/nothing"), 404, "not_found")
    assert calls == ["_authenticate"]
    assert_error(client.get(f"{BASE}/nothing"), 404, "not_found")
    assert_error(api.owner().get(f"{BASE}/nothing"), 404, "not_found")
    assert_error(api.anon().get(f"{BASE}/nothing"), 401, "no_credentials")
    bad = TestClient(api.app, headers={"Authorization": "Bearer cor1_00000000_" + "A" * 43})
    assert_error(bad.get(f"{BASE}/nothing"), 401, "bad_token")
    assert calls == ["_authenticate"]


def test_a_token_revoked_before_its_first_use_is_still_refused(api):
    _, client = api.device()
    assert devices.revoke_device("phone") is True
    assert_error(client.get(f"{BASE}/status"), 401, "bad_token")
    assert devices.list_devices()[0]["first_used_at"] is None


# --- main.py: the decode-loop stub and the server lock ----------------------------------------------

PIPELINE = "backend.src.ring.pipeline"


def test_without_the_pipeline_no_decode_loop_is_started(api, monkeypatch):
    monkeypatch.setitem(sys.modules, PIPELINE, None)                    # importing it raises ImportError

    async def run():
        return api_main._start_ring_decoder()

    assert asyncio.run(run()) is None


@pytest.mark.parametrize("failure", ["missing_dependency", "missing_name"])
def test_a_pipeline_that_fails_to_import_is_logged_and_not_started(api, monkeypatch, caplog, failure):
    """Only the absent module is silent: a pipeline that is there but broken is an error in the log."""
    import logging

    broken = types.ModuleType(PIPELINE)
    if failure == "missing_dependency":
        def missing(name):
            raise ModuleNotFoundError("No module named 'not_installed_dep'", name="not_installed_dep")

        broken.__getattr__ = missing                                    # importing decode_loop fails inside
    monkeypatch.setitem(sys.modules, PIPELINE, broken)                  # "missing_name": no decode_loop at all
    caplog.set_level(logging.INFO)

    async def run():
        return api_main._start_ring_decoder()

    assert asyncio.run(run()) is None
    errors = [r for r in caplog.records if r.levelno >= logging.ERROR and "ring decoder" in r.getMessage()]
    assert len(errors) == 1 and "not_installed_dep" not in errors[0].getMessage()

    caplog.clear()
    monkeypatch.setitem(sys.modules, PIPELINE, None)                    # the package is simply not built
    assert asyncio.run(run()) is None
    assert not [r for r in caplog.records if r.levelno >= logging.ERROR]


def test_the_decode_loop_starts_with_or_without_a_role_marker(api, monkeypatch):
    """Final audit M2: the loop itself reads the marker on every tick, so it starts in every case."""
    started = []

    async def decode_loop():
        started.append("started")
        await asyncio.sleep(3600)

    fake = types.ModuleType(PIPELINE)
    fake.decode_loop = decode_loop
    monkeypatch.setitem(sys.modules, PIPELINE, fake)

    async def run():
        task = api_main._start_ring_decoder()
        if task is None:
            return None
        await asyncio.sleep(0)
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        return task.get_name()

    assert asyncio.run(run()) == "ring-decode-loop" and started == ["started"]
    api.role(None)
    assert asyncio.run(run()) == "ring-decode-loop" and started == ["started"] * 2
    api.role("scratch")
    assert asyncio.run(run()) == "ring-decode-loop" and started == ["started"] * 3


def test_lifespan_runs_and_cancels_the_decode_loop(api, monkeypatch):
    events = []

    async def decode_loop():
        events.append("started")
        try:
            await asyncio.sleep(3600)
        except asyncio.CancelledError:
            events.append("cancelled")
            raise

    fake = types.ModuleType(PIPELINE)
    fake.decode_loop = decode_loop
    monkeypatch.setitem(sys.modules, PIPELINE, fake)
    with TestClient(api.app, headers={"Authorization": f"Bearer {TEST_TOKEN}"}) as client:
        assert client.get(f"{BASE}/status").status_code == 200
        assert events == ["started"]
    assert events == ["started", "cancelled"]


def test_main_takes_the_server_lock_before_uvicorn_starts(api, monkeypatch):
    import uvicorn

    order = []
    monkeypatch.setattr(api_main.ring_role, "take_server_lock", lambda: order.append("lock"))
    monkeypatch.setattr(uvicorn, "run", lambda *args, **kwargs: order.append("run"))
    monkeypatch.setattr(sys, "argv", ["main"])
    monkeypatch.setenv("CRACKED_OURA_HOST", "127.0.0.1")
    monkeypatch.setenv("CRACKED_OURA_PORT", "27431")
    monkeypatch.delenv("CRACKED_OURA_RELOAD", raising=False)
    monkeypatch.setattr(api_main.os, "umask", lambda mask: 0)
    api_main.main()
    assert order == ["lock", "run"]

    def held():
        raise SystemExit("Another Cracked Oura server or tool is using the data directory.")

    order.clear()
    monkeypatch.setattr(api_main.ring_role, "take_server_lock", held)
    with pytest.raises(SystemExit):
        api_main.main()
    assert order == []                                                  # uvicorn never started


def test_the_ring_routes_declare_no_model(api):
    """No ring route takes a body or parameter model, so FastAPI cannot answer 422 with the input in it."""
    ring_paths = list(ring_routes.router.routes)
    assert len(ring_paths) == 13 and all(route.path.startswith(BASE) for route in ring_paths)
    for route in ring_paths:
        assert route.body_field is None
        assert not route.dependant.query_params and not route.dependant.path_params
        assert route.response_model is None
    _, client = api.ready()
    for res in (client.put(f"{BASE}/rings/{REAL}?x=1", content=b"\x00\x01"),
                client.post(f"{BASE}/batches?serial=1", content=b"{", headers={"Content-Type": "application/json"})):
        assert res.status_code != 422 and set(res.json()) == {"detail", "code"}
