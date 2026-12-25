"""
The ring upload API, /api/ring/v1/ (design v3 A1 and A3).

    1  POST /batches                       upload one batch          device token   2,097,152 bytes
    2  GET  /rings/{serial}                one ring object           any credential
    3  PUT  /rings/{serial}                register at pairing       device token   4,096 bytes
    4  PUT  /rings/{serial}/key            key escrow                device token   4,096 bytes
    5  PUT  /rings/{serial}/key/verified   key proven on the ring    device token   4,096 bytes
    6  GET  /status                        app screen, dashboard     any credential
       PUT  /rings/{serial}/reset          reset report (a29 8.6)    device token   4,096 bytes
       DELETE /rings/{serial}/reset        its withdrawal            device token   no body read
    7  POST /dashboard-token               one-time code for the     device token   4,096 bytes
                                           dashboard token (a30)
    8  POST /diagnostics                   replace the phone's       device token   1,048,576 bytes
                                           sync log (a31)
    9  POST /gesture-recordings            keep labelled motion      device token   1,048,576 bytes
                                           recordings (GEST-1)
    10 POST /health                        replace a window of days  device token   524,288 bytes
                                           of Apple Health's steps
                                           and workouts (HEALTH-1)

Rules for every route here:

- No route declares a body or parameter model: the handler reads the raw body itself and `ring.service`
  validates it, so FastAPI never produces a 422 that echoes input.
- Every error is `ring_error(status, code)`: fixed JSON, no part of the request. An unexpected failure
  answers the fixed 500 `internal` and logs the exception's class and where it was raised, never its
  message. A client that disconnects while sending a body is not a failure: one INFO line, no traceback.
- Checks run in this order: authentication and scope (AuthMiddleware), the role marker, the request
  limits, parsing (which includes the serial in the path), ring authorisation.
- Any other path or method under the prefix answers 404 `not_found` (the catch-all at the end).
- The limits are in memory, per device token, and are checked here and not in a middleware, which would
  run outside AuthMiddleware and could not see the device id.
- Blocking work (the database, file locks) runs in a worker thread.
"""
from __future__ import annotations

import asyncio
import functools
import logging
import re
import shutil
import time
import traceback
from collections import deque
from typing import Any, Awaitable, Callable, Deque, Dict, Optional, Tuple

from fastapi import APIRouter, Request
from fastapi.responses import JSONResponse, Response
from starlette.requests import ClientDisconnect

from backend.src import health
from backend.src.api import auth
from backend.src.ring import recordings, role, service, synclog, wire
from backend.src.ring.errors import RingError, ring_error

logger = logging.getLogger("RingAPI")

PREFIX = "/api/ring/v1"
MAX_BATCH_BYTES = wire.MAX_BODY_BYTES            # endpoint 1
MAX_SMALL_BODY_BYTES = 4096                      # endpoints 3, 4, 5 and 7, and the reset report
RATE_MAX_REQUESTS = 300                          # per device token ...
RATE_WINDOW_S = 600                              # ... in any 10 minutes, then 429 `rate`
SYNC_LOG_MAX_REQUESTS = 6                        # endpoints 8, 9 and 10, each per device token ...
SYNC_LOG_WINDOW_S = 3600                         # ... in any hour, then 429 `rate`
BYTE_BUDGET_PER_DAY = 256 * 1024 * 1024          # per device token and UTC day, then 429 `byte_budget`
MIN_FREE_BYTES = 3 * 1024 ** 3                   # 507 `disk_low` below this on the data directory's volume
DAY_S = 86400

_SERIAL_RE = re.compile(r"[A-Za-z0-9]{1,32}")
# shortcut: a method outside this list (a custom one) still gets FastAPI's bare 405; list it here if one matters.
_ALL_METHODS = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "TRACE"]

router = APIRouter(prefix=PREFIX, include_in_schema=False)


# --- Limits (A3) -----------------------------------------------------------------------------------

class Limits:
    """
    The in-memory limits of A3 and of the sync log (a31), per device id. Used on the event loop only. A refused
    request is not counted, so a client that waits `Retry-After` gets through. The byte budget is charged with
    the bytes of body received (`_read_body`). A restart forgets them all; `records_24h` in the ring object is
    the figure that survives one.
    """

    def __init__(self) -> None:
        self._requests: Dict[str, Deque[float]] = {}
        self._sync_logs: Dict[str, Deque[float]] = {}
        self._bytes: Dict[str, Tuple[int, int]] = {}   # device id -> (UTC day number, bytes accepted that day)

    def reset(self) -> None:
        self._requests.clear()
        self._sync_logs.clear()
        self._bytes.clear()

    def request(self, device_id: str) -> Optional[int]:
        """Counts one request; or returns the seconds to wait when 300 were made in the last 10 minutes."""
        now = _monotonic()
        stamps = self._requests.setdefault(device_id, deque())
        retry_after = self._wait(stamps, now, RATE_MAX_REQUESTS, RATE_WINDOW_S)
        if retry_after is None:
            stamps.append(now)
        return retry_after

    @staticmethod
    def _wait(stamps: Deque[float], now: float, maximum: int, window_s: int) -> Optional[int]:
        while stamps and stamps[0] <= now - window_s:
            stamps.popleft()
        if len(stamps) >= maximum:
            return max(1, int(stamps[0] + window_s - now) + 1)
        return None

    def sync_log_refusal(self, device_id: str) -> Optional[int]:
        """The seconds to wait when 6 sync logs were sent in the last hour, else None. Counts nothing. The gesture
        recordings and Apple Health have a count of their own, under `_recordings_key` and `_health_key`."""
        return self._wait(self._sync_logs.setdefault(device_id, deque()), _monotonic(),
                          SYNC_LOG_MAX_REQUESTS, SYNC_LOG_WINDOW_S)

    def count_sync_log(self, device_id: str) -> None:
        self._sync_logs.setdefault(device_id, deque()).append(_monotonic())

    def _used(self, device_id: str, day: int) -> int:
        stored_day, used = self._bytes.get(device_id, (day, 0))
        return used if stored_day == day else 0

    def bytes_refusal(self, device_id: str, size: int) -> Optional[int]:
        """The seconds until the next UTC day when `size` more bytes would pass today's budget, else None."""
        now = _wall_clock()
        if self._used(device_id, int(now // DAY_S)) + size > BYTE_BUDGET_PER_DAY:
            return max(1, int(DAY_S - now % DAY_S) + 1)
        return None

    def add_bytes(self, device_id: str, size: int) -> int:
        """Charges `size` bytes to today's budget; returns the UTC day number charged."""
        day = int(_wall_clock() // DAY_S)
        self._bytes[device_id] = (day, self._used(device_id, day) + size)
        return day

    def refund_bytes(self, device_id: str, day: int, size: int) -> None:
        """Gives back `size` bytes charged on UTC day `day`; nothing once that day's budget is gone."""
        stored_day, used = self._bytes.get(device_id, (None, 0))
        if stored_day == day:
            self._bytes[device_id] = (day, max(0, used - size))

    def bytes_used(self, device_id: str) -> int:
        """Bytes charged to today's budget, including the declared length of bodies still being read."""
        return self._used(device_id, int(_wall_clock() // DAY_S))


limits = Limits()


def _monotonic() -> float:
    return time.monotonic()


def _wall_clock() -> float:
    return time.time()


def _free_bytes() -> int:
    """Free space on the data directory's volume."""
    from backend.src import database

    return shutil.disk_usage(database.BASE_DIR).free


# --- Shared steps ----------------------------------------------------------------------------------

Handler = Callable[[Request], Awaitable[Response]]


def _guarded(handler: Handler) -> Handler:
    """Turns RingError into the fixed JSON error, and anything else into a fixed 500."""

    @functools.wraps(handler)
    async def wrapper(request: Request) -> Response:
        try:
            return await handler(request)
        except RingError as e:
            return ring_error(e.status, e.code, e.retry_after)
        except Exception as e:
            # The class and the frames only: an exception message could repeat input.
            where = "".join(traceback.format_tb(e.__traceback__)[-3:])
            logger.error("Ring request failed (%s).\n%s", e.__class__.__name__, where)
            return ring_error(500, "internal")

    return wrapper


def _gate(request: Request) -> Optional[str]:
    """
    The checks every ring request passes after authentication: the role marker (503 `role_not_set`),
    then, for a device token, the request rate (429 `rate`). Returns the device id, None for a session
    or launch-token caller.
    """
    if role.read_role() is None:
        raise RingError(503, "role_not_set")
    if auth._request_auth(request).method != "device":
        return None
    device = auth.request_device(request)
    if device is None:  # the device file became unreadable after the middleware accepted the token
        raise RingError(401, "bad_token")
    retry_after = limits.request(device[0])
    if retry_after is not None:
        raise RingError(429, "rate", retry_after)
    return device[0]


def _device_only(request: Request) -> str:
    device_id = _gate(request)
    if device_id is None:  # AuthMiddleware already refuses this; kept so the handler never runs without a device
        raise RingError(403, "scope")
    return device_id


def _declared_length(request: Request, limit: int) -> int:
    """`Content-Length`: 411 when missing or not a number, 413 when above the endpoint's limit (before reading)."""
    raw = request.headers.get("content-length", "").strip()
    if not raw.isascii() or not raw.isdigit():
        raise RingError(411, "length_required")
    length = int(raw)
    if length > limit:
        raise RingError(413, "too_large")
    return length


async def _read_body(request: Request, device_id: str, length: int, bad_code: str) -> bytes:
    """
    Exactly `length` bytes of body, charged to the device's byte budget (A3). A body that is shorter or
    longer than declared is refused with `bad_code`.

    The declared length is charged before the first byte is read, so the bodies a device has in flight
    together never pass what is left of its budget. When the body ends short (the client went away), the
    part that never arrived is given back: only the bytes received are charged. A client that disconnects
    is a normal event, logged on one INFO line with counts only, and nothing is stored.
    """
    day = limits.add_bytes(device_id, length)
    chunks, size = [], 0
    try:
        async for chunk in request.stream():
            size += len(chunk)
            if size > length:
                raise RingError(400, bad_code)
            chunks.append(chunk)
    except ClientDisconnect:
        logger.info("Ring client of device %s disconnected after %d of %d body bytes; nothing was stored.",
                    device_id, size, length)
        raise RingError(400, bad_code) from None
    finally:
        if size < length:
            limits.refund_bytes(device_id, day, length - size)
    if size != length:
        raise RingError(400, bad_code)
    return b"".join(chunks)


def _serial(request: Request) -> str:
    serial = request.path_params.get("serial", "")
    if not _SERIAL_RE.fullmatch(serial):
        raise RingError(404, "not_found")
    return serial


async def _small_body(request: Request, device_id: str) -> bytes:
    """The body of endpoints 3 to 5 and 7: capped at 4,096 bytes by its declared length, counted in the byte budget."""
    length = _declared_length(request, MAX_SMALL_BODY_BYTES)
    retry_after = limits.bytes_refusal(device_id, length)
    if retry_after is not None:
        raise RingError(429, "byte_budget", retry_after)
    return await _read_body(request, device_id, length, "bad_body")


def _json(payload: Any) -> JSONResponse:
    return JSONResponse(payload)


# --- Endpoints -------------------------------------------------------------------------------------

@router.post("/batches")
@_guarded
async def upload_batch(request: Request) -> Response:
    device_id = _device_only(request)
    length = _declared_length(request, MAX_BATCH_BYTES)
    retry_after = limits.bytes_refusal(device_id, length)
    if retry_after is not None:
        raise RingError(429, "byte_budget", retry_after)
    if _free_bytes() < MIN_FREE_BYTES:
        raise RingError(507, "disk_low")
    headers = {key.lower(): value for key, value in request.headers.items()}
    service.check_upload_headers(headers)
    body = await _read_body(request, device_id, length, "bad_container")
    return _json(await asyncio.to_thread(service.upload, device_id, headers, body))


@router.get("/rings/{serial}")
@_guarded
async def get_ring(request: Request) -> Response:
    _gate(request)
    serial = _serial(request)
    return _json(await asyncio.to_thread(service.get_ring, serial))


@router.put("/rings/{serial}")
@_guarded
async def register_ring(request: Request) -> Response:
    device_id = _device_only(request)
    body = await _small_body(request, device_id)
    serial = _serial(request)
    return _json(await asyncio.to_thread(service.register, device_id, serial, body))


@router.put("/rings/{serial}/key")
@_guarded
async def escrow_key(request: Request) -> Response:
    device_id = _device_only(request)
    body = await _small_body(request, device_id)
    serial = _serial(request)
    await asyncio.to_thread(service.escrow_key, device_id, serial, body)
    return Response(status_code=204)


@router.put("/rings/{serial}/key/verified")
@_guarded
async def mark_key_verified(request: Request) -> Response:
    device_id = _device_only(request)
    body = await _small_body(request, device_id)
    serial = _serial(request)
    await asyncio.to_thread(service.mark_key_verified, device_id, serial, body)
    return Response(status_code=204)


@router.put("/rings/{serial}/reset")
@_guarded
async def report_reset(request: Request) -> Response:
    device_id = _device_only(request)
    body = await _small_body(request, device_id)
    serial = _serial(request)
    await asyncio.to_thread(service.report_reset, device_id, serial, body)
    return Response(status_code=204)


@router.delete("/rings/{serial}/reset")
@_guarded
async def withdraw_reset(request: Request) -> Response:
    device_id = _device_only(request)
    serial = _serial(request)
    await asyncio.to_thread(service.withdraw_reset, device_id, serial)
    return Response(status_code=204)


@router.post("/dashboard-token")
@_guarded
async def dashboard_token(request: Request) -> Response:
    device_id = _device_only(request)
    body = await _small_body(request, device_id)
    return _json(await asyncio.to_thread(service.dashboard_token, device_id, body))


@router.post("/diagnostics")
@_guarded
async def store_sync_log(request: Request) -> Response:
    device_id = _device_only(request)
    if not synclog.may_store(device_id):  # the token check lets a device without a certificate pass
        raise RingError(401, "bad_token")
    length = _declared_length(request, synclog.MAX_BYTES)
    retry_after = limits.sync_log_refusal(device_id)
    if retry_after is not None:
        raise RingError(429, "rate", retry_after)
    retry_after = limits.bytes_refusal(device_id, length)
    if retry_after is not None:
        raise RingError(429, "byte_budget", retry_after)
    # Counted after both looks, so a refusal uses up none of the 6; nothing is awaited until _read_body charges.
    limits.count_sync_log(device_id)
    body = await _read_body(request, device_id, length, "bad_body")
    await asyncio.to_thread(synclog.store, device_id, body)
    return Response(status_code=204)


def _recordings_key(device_id: str) -> str:
    return device_id + " recordings"


@router.post("/gesture-recordings")
@_guarded
async def store_gesture_recordings(request: Request) -> Response:
    device_id = _device_only(request)
    if not synclog.may_store(device_id):  # as for the sync log
        raise RingError(401, "bad_token")
    length = _declared_length(request, recordings.MAX_BYTES)
    retry_after = limits.sync_log_refusal(_recordings_key(device_id))
    if retry_after is not None:
        raise RingError(429, "rate", retry_after)
    retry_after = limits.bytes_refusal(device_id, length)
    if retry_after is not None:
        raise RingError(429, "byte_budget", retry_after)
    if _free_bytes() < MIN_FREE_BYTES:
        raise RingError(507, "disk_low")
    limits.count_sync_log(_recordings_key(device_id))
    body = await _read_body(request, device_id, length, "bad_body")
    await asyncio.to_thread(recordings.store, device_id, body)
    return Response(status_code=204)


def _health_key(device_id: str) -> str:
    return device_id + " health"


@router.post("/health")
@_guarded
async def store_health(request: Request) -> Response:
    device_id = _device_only(request)
    if not synclog.may_store(device_id):  # as for the sync log
        raise RingError(401, "bad_token")
    length = _declared_length(request, health.MAX_BYTES)
    retry_after = limits.sync_log_refusal(_health_key(device_id))
    if retry_after is not None:
        raise RingError(429, "rate", retry_after)
    retry_after = limits.bytes_refusal(device_id, length)
    if retry_after is not None:
        raise RingError(429, "byte_budget", retry_after)
    if _free_bytes() < MIN_FREE_BYTES:
        raise RingError(507, "disk_low")
    limits.count_sync_log(_health_key(device_id))
    body = await _read_body(request, device_id, length, "bad_body")
    await asyncio.to_thread(health.store, body)
    return Response(status_code=204)


@router.get("/status")
@_guarded
async def get_status(request: Request) -> Response:
    device_id = _gate(request)
    # `devices` and `sync_log` are for the owner (session or launch token), not for a device token (A4).
    return _json(await asyncio.to_thread(service.status, device_id is None))


@router.api_route("/{rest:path}", methods=_ALL_METHODS)
@_guarded
async def not_found(request: Request) -> Response:
    _gate(request)
    raise RingError(404, "not_found")
