"""
WP1 follow-up: a client that drops while it sends a body (starlette's ClientDisconnect).

It is a normal event: one INFO line with counts and no traceback, nothing is stored, and only the bytes
received are charged to the device's byte budget (A3; the design does not say to charge the declared
length up front). The declared length is held while the body is read, so the bodies a device has in
flight never pass what is left of its budget, however often it drops.

The tests drive the ASGI app directly with a `receive` that ends in `http.disconnect`, which is what
uvicorn sends when the connection closes. Serials, tokens and bodies are invented.
"""
import asyncio
import json
import logging

import pytest

from backend.src.api import ring_routes
from backend.src.ring import errors

from test_ring_api import BASE, MEDIA, REAL, api, upload
from test_ring_store import ms, snapshot

# A fixture shared with test_ring_api.py, imported so pytest finds it here.
SHARED_FIXTURES = (api,)

MIB = 1024 * 1024


# --- driving the app with a client that goes away --------------------------------------------------

class Client:
    """One request: `chunks` are sent as body messages; then, unless `wait` holds them, a disconnect."""

    def __init__(self, chunks=(), wait: asyncio.Event = None) -> None:
        self.pending, self.wait, self.receives, self.sent = list(chunks), wait, 0, []

    async def receive(self):
        self.receives += 1
        if self.pending:
            return {"type": "http.request", "body": self.pending.pop(0), "more_body": True}
        if self.wait is not None:
            await self.wait.wait()
        return {"type": "http.disconnect"}

    async def send(self, message) -> None:
        self.sent.append(message)

    @property
    def status(self) -> int:
        return next(m["status"] for m in self.sent if m["type"] == "http.response.start")

    @property
    def body(self) -> bytes:
        return b"".join(m.get("body", b"") for m in self.sent if m["type"] == "http.response.body")


def _scope(method: str, path: str, headers: dict, length: int) -> dict:
    sent = {**headers, "content-length": str(length), "host": "testserver"}
    return {
        "type": "http", "asgi": {"version": "3.0"}, "http_version": "1.1", "method": method, "scheme": "http",
        "path": path, "raw_path": path.encode(), "query_string": b"", "root_path": "", "state": {},
        "headers": [(k.lower().encode("latin-1"), v.encode("latin-1")) for k, v in sent.items()],
        "client": ("127.0.0.1", 50000), "server": ("testserver", 80),
    }


async def _call(app, client: Client, method: str, path: str, headers: dict, length: int) -> Client:
    await app(_scope(method, path, headers, length), client.receive, client.send)
    return client


def _device_headers(test_client) -> dict:
    return {"authorization": test_client.headers["Authorization"],
            "x-client-fingerprint": test_client.headers["X-Client-Fingerprint"], "content-type": MEDIA}


def _upload_dropping(app, headers, length, chunks, wait=None):
    return _call(app, Client(chunks, wait), "POST", f"{BASE}/batches", headers, length)


@pytest.fixture
def phone(api, monkeypatch):
    """A registered ring and its device, a fixed wall clock, and a budget with nothing spent yet."""
    device_id, client = api.ready()
    monkeypatch.setattr(ring_routes, "_wall_clock", lambda: ms(2027, 1, 15, 12) / 1000)
    ring_routes.limits.reset()
    return device_id, client


# --- the drop, the log line, the charge -------------------------------------------------------------

def test_a_client_that_drops_mid_upload_is_one_info_line_and_charges_what_arrived(api, phone, caplog):
    device_id, client = phone
    before = snapshot()
    caplog.set_level(logging.DEBUG)
    gone = asyncio.run(_upload_dropping(api.app, _device_headers(client), 2 * MIB, [b"O" * 60, b"R" * 40]))
    # Nobody reads the answer; it is the one for a body shorter than declared.
    assert gone.status == 400 and json.loads(gone.body) == {"detail": errors.ERRORS["bad_container"][1],
                                                            "code": "bad_container"}
    ring_lines = [r for r in caplog.records if r.name == "RingAPI"]
    assert len(ring_lines) == 1
    line = ring_lines[0]
    assert line.levelno == logging.INFO and line.exc_info is None and line.exc_text is None
    assert line.getMessage() == (f"Ring client of device {device_id} disconnected after 100 of 2097152 body "
                                 "bytes; nothing was stored.")
    assert not [r for r in caplog.records if r.levelno >= logging.WARNING]
    assert "Traceback" not in caplog.text and "ClientDisconnect" not in caplog.text
    assert snapshot() == before
    assert ring_routes.limits.bytes_used(device_id) == 100


def test_a_small_endpoint_body_that_drops_is_charged_what_arrived(api, phone, caplog):
    device_id, client = phone
    before = snapshot()
    caplog.set_level(logging.DEBUG)
    for path in (f"/rings/{REAL}", f"/rings/{REAL}/key", f"/rings/{REAL}/key/verified"):
        gone = asyncio.run(_call(api.app, Client([b"{"]), "PUT", BASE + path, _device_headers(client), 4096))
        assert gone.status == 400 and json.loads(gone.body)["code"] == "bad_body"
    assert ring_routes.limits.bytes_used(device_id) == 3
    assert [r.levelno for r in caplog.records if r.name == "RingAPI"] == [logging.INFO] * 3
    assert snapshot() == before


def test_repeated_disconnects_cannot_pass_the_budget(api, phone, monkeypatch):
    """Charged bytes plus the bodies in flight never pass the budget, and a refusal reads nothing."""
    device_id, client = phone
    monkeypatch.setattr(ring_routes, "BYTE_BUDGET_PER_DAY", 1000)
    headers = _device_headers(client)
    before = snapshot()

    def drop(length, sent):
        gone = asyncio.run(_upload_dropping(api.app, headers, length, [b"x" * sent] if sent else []))
        assert ring_routes.limits.bytes_used(device_id) <= 1000
        return gone

    assert drop(600, 300).status == 400 and ring_routes.limits.bytes_used(device_id) == 300
    assert drop(600, 300).status == 400 and ring_routes.limits.bytes_used(device_id) == 600
    refused = drop(600, 300)                                    # 600 + 600 would pass 1000: refused unread
    assert refused.status == 429 and json.loads(refused.body)["code"] == "byte_budget" and refused.receives == 0
    assert drop(400, 399).status == 400 and ring_routes.limits.bytes_used(device_id) == 999
    assert drop(2, 0).status == 429
    assert drop(1, 0).status == 400 and ring_routes.limits.bytes_used(device_id) == 999
    # A whole body is charged whole (and refused as a container); then the day's budget is gone.
    assert upload(client, b"x").status_code == 400 and ring_routes.limits.bytes_used(device_id) == 1000
    for length in (1, 600):
        assert drop(length, 0).status == 429
    assert snapshot() == before


def test_bodies_in_flight_hold_their_declared_length(api, phone, monkeypatch):
    """While one body is read its declared length is held: a second request that would pass the budget is
    refused before anything is read. When the first client drops, only what it sent stays charged."""
    device_id, client = phone
    monkeypatch.setattr(ring_routes, "BYTE_BUDGET_PER_DAY", 1000)
    headers = _device_headers(client)

    async def scenario():
        release = asyncio.Event()
        first = asyncio.create_task(_upload_dropping(api.app, headers, 600, [b"y" * 100], wait=release))
        while ring_routes.limits.bytes_used(device_id) == 0:
            await asyncio.sleep(0.01)
        held = ring_routes.limits.bytes_used(device_id)
        second = await _upload_dropping(api.app, headers, 600, [b"z" * 600])
        release.set()
        await first
        third = await _upload_dropping(api.app, headers, 600, [b"z" * 10])
        return held, second, (await first), third

    held, second, first, third = asyncio.run(scenario())
    assert held == 600
    assert second.status == 429 and second.receives == 0
    assert first.status == 400
    assert third.status == 400                                   # read, then dropped: 100 + 10 charged
    assert ring_routes.limits.bytes_used(device_id) == 110


def test_a_refund_never_reaches_into_another_day(api, phone, monkeypatch):
    device_id, _ = phone
    limits = ring_routes.Limits()
    wall = [ms(2027, 1, 15, 23, 59, 59) / 1000]
    monkeypatch.setattr(ring_routes, "_wall_clock", lambda: wall[0])
    day = limits.add_bytes(device_id, 500)
    wall[0] += 2                                                 # the read ran past midnight UTC
    limits.add_bytes(device_id, 50)
    limits.refund_bytes(device_id, day, 400)
    assert limits.bytes_used(device_id) == 50                    # the new day keeps what it was charged
    limits.refund_bytes(device_id, day + 1, 80)
    assert limits.bytes_used(device_id) == 0                     # never below nothing
