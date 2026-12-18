"""
Authentication for the Cracked Oura API.

Three ways to authenticate, tried in this order:
- Desktop: Electron generates a random launch token on every start and passes it to the
  backend as CRACKED_OURA_API_TOKEN. Its requests carry `Authorization: Bearer <token>`.
- Ring upload app: a device token `Authorization: Bearer cor1_...` (backend/src/ring/devices.py,
  design B1). It is valid only under /api/ring/v1/. A `cor1_` bearer that does not verify is
  refused with 401 `bad_token` and never falls through to the session cookie.
- Browser/phone: a password (scrypt) is set once, either with the one-time setup code printed
  at startup or with `python -m backend.src.cli set-password`. Logging in issues an HttpOnly
  `co_session` cookie; the server keeps only a SHA-256 of each session token.

Public interface:
- install_auth(app) registers the auth middleware, the /api/auth/* router and the
  security-header middleware. main.py calls it once, after including the other routers and
  before mounting static files.
- is_password_set() reports whether a web/remote password has been configured.

State lives in <data_dir>/auth.json (mode 0600, written atomically). Login rate-limit counters
are kept in memory only.
"""
from __future__ import annotations

import asyncio
import base64
import contextlib
import copy
import hashlib
import hmac
import json
import logging
import math
import os
import re
import secrets
import sys
import tempfile
import threading
import time
from collections import deque
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Optional, TypeVar
from urllib.parse import urlsplit

from fastapi import APIRouter, FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse
from pydantic import BaseModel
from starlette.datastructures import Headers, MutableHeaders
from starlette.middleware import Middleware
from starlette.requests import HTTPConnection
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from backend.src.paths import get_user_data_dir
from backend.src.ring import devices as ring_devices
from backend.src.ring.errors import ring_error

logger = logging.getLogger("Auth")

# The setup code goes to the console only, not to backend_debug.log.
_console = logging.getLogger("Auth.setup")
_console.propagate = False
_console.setLevel(logging.WARNING)
if not _console.handlers:
    _handler = logging.StreamHandler(sys.stderr)
    _handler.setFormatter(logging.Formatter("%(asctime)s [%(levelname)s] %(name)s: %(message)s"))
    _console.addHandler(_handler)

# --- Settings ------------------------------------------------------------------------------

TOKEN_ENV = "CRACKED_OURA_API_TOKEN"
SESSION_COOKIE = "co_session"
SESSION_TTL_SECONDS = 30 * 24 * 60 * 60
MAX_SESSIONS = 50
MIN_PASSWORD_LENGTH = 10
MAX_PASSWORD_LENGTH = 1024
RATE_LIMIT_MAX_FAILURES = 5
RATE_LIMIT_WINDOW_SECONDS = 15 * 60

# Stored with every hash so they can be raised later; older hashes are upgraded on login.
SCRYPT_PARAMS = {"n": 2**15, "r": 8, "p": 1, "dklen": 32}
SCRYPT_MAXMEM = 64 * 1024 * 1024

AUTH_FILE_NAME = "auth.json"
SETUP_CODE_FILE_NAME = "setup_code.txt"
_SETUP_CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"  # no 0/O or 1/I

PUBLIC_API_PATHS = frozenset({"/api/health", "/api/auth/status", "/api/auth/login", "/api/auth/setup"})
DEFAULT_DOCS_PATHS = ("/docs", "/redoc", "/openapi.json")
_SAFE_METHODS = frozenset({"GET", "HEAD", "OPTIONS"})
_SCOPE_KEY = "cracked_oura.auth"

CONTENT_SECURITY_POLICY = (
    "default-src 'self'; img-src 'self' data: blob:; style-src 'self' 'unsafe-inline'; "
    "script-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'"
)
# Swagger UI / ReDoc (debug mode only, behind auth) load their bundles from a CDN and use inline scripts.
_DOCS_CONTENT_SECURITY_POLICY = (
    "default-src 'self'; img-src 'self' data: https://fastapi.tiangolo.com; "
    "style-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net https://fonts.googleapis.com; "
    "font-src 'self' https://fonts.gstatic.com; "
    "script-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net; worker-src 'self' blob:; "
    "connect-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'"
)


# --- auth.json storage ---------------------------------------------------------------------

_lock = threading.RLock()
_cache: dict[str, Any] = {"key": None, "data": None}
_T = TypeVar("_T")


def _auth_path() -> Path:
    return get_user_data_dir() / AUTH_FILE_NAME


def _setup_code_path() -> Path:
    return get_user_data_dir() / SETUP_CODE_FILE_NAME


def _empty_state() -> dict[str, Any]:
    return {"version": 1, "password": None, "sessions": {}}


def _file_key(path: Path, st: os.stat_result) -> tuple:
    return (str(path), st.st_ino, st.st_mtime_ns, st.st_size)


def _load_state() -> dict[str, Any]:
    """Return the auth state, re-reading auth.json only when it changed. Do not mutate the result."""
    path = _auth_path()
    try:
        st = path.stat()
    except FileNotFoundError:
        return _empty_state()
    key = _file_key(path, st)
    with _lock:
        if _cache["key"] == key:
            return _cache["data"]
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            if not isinstance(data, dict) or not isinstance(data.get("sessions", {}), dict):
                raise ValueError("unexpected structure")
        except (OSError, ValueError) as e:
            # Fail closed: treat the password as set (no setup code, no logins) until it is reset.
            logger.error(
                "Could not read %s (%s). Logins are disabled until you run "
                "`python -m backend.src.cli set-password`.", path, e,
            )
            data = {"version": 1, "password": {"unreadable": True}, "sessions": {}}
        data.setdefault("password", None)
        data.setdefault("sessions", {})
        _cache["key"], _cache["data"] = key, data
        return data


def _write_private_file(path: Path, text: str) -> None:
    """Atomically replace `path` with `text`, readable by the owner only (0600)."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp)
        raise
    if hasattr(os, "O_DIRECTORY"):
        with contextlib.suppress(OSError):
            dir_fd = os.open(str(path.parent), os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(dir_fd)
            finally:
                os.close(dir_fd)


def _save_state(data: dict[str, Any]) -> None:
    path = _auth_path()
    _write_private_file(path, json.dumps(data, indent=2, sort_keys=True) + "\n")
    _cache["key"], _cache["data"] = _file_key(path, path.stat()), data


def _mutate(fn: Callable[[dict[str, Any]], _T]) -> _T:
    """Apply `fn` to a copy of the state, prune expired sessions and save it atomically."""
    with _lock:
        data = copy.deepcopy(_load_state())
        result = fn(data)
        _prune_sessions(data)
        _save_state(data)
        return result


# --- Passwords -----------------------------------------------------------------------------

def _b64encode(raw: bytes) -> str:
    return base64.b64encode(raw).decode("ascii")


def _utc_now_iso() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat()


def password_problem(password: Any) -> Optional[str]:
    """Return why `password` is not acceptable as a new password, or None if it is fine."""
    if not isinstance(password, str) or len(password) < MIN_PASSWORD_LENGTH or not password.strip():
        return f"Password must be at least {MIN_PASSWORD_LENGTH} characters."
    if len(password) > MAX_PASSWORD_LENGTH:
        return f"Password must be at most {MAX_PASSWORD_LENGTH} characters."
    return None


def _hash_password(password: str) -> dict[str, Any]:
    salt = secrets.token_bytes(16)
    digest = hashlib.scrypt(password.encode("utf-8"), salt=salt, maxmem=SCRYPT_MAXMEM, **SCRYPT_PARAMS)
    return {
        "algorithm": "scrypt",
        **SCRYPT_PARAMS,
        "salt": _b64encode(salt),
        "hash": _b64encode(digest),
        "updated_at": _utc_now_iso(),
    }


def _verify_password(password: str, record: Any) -> bool:
    if not isinstance(record, dict) or record.get("algorithm") != "scrypt" or not isinstance(password, str):
        return False
    try:
        salt = base64.b64decode(record["salt"], validate=True)
        expected = base64.b64decode(record["hash"], validate=True)
        n, r, p = int(record["n"]), int(record["r"]), int(record["p"])
        maxmem = max(SCRYPT_MAXMEM, 2 * 128 * r * (n + p))
        digest = hashlib.scrypt(
            password.encode("utf-8"), salt=salt, n=n, r=r, p=p, dklen=len(expected), maxmem=maxmem
        )
    except (KeyError, TypeError, ValueError) as e:
        logger.error("Stored password hash is invalid: %s", type(e).__name__)
        return False
    return hmac.compare_digest(digest, expected)


def _needs_rehash(record: Any) -> bool:
    if not isinstance(record, dict) or record.get("algorithm") != "scrypt":
        return False
    try:
        return any(int(record.get(k, 0)) < v for k, v in SCRYPT_PARAMS.items())
    except (TypeError, ValueError):
        return False


# --- Sessions ------------------------------------------------------------------------------

def _hash_token(token: str) -> str:
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


def _session_active(session: Any, now: float) -> bool:
    return isinstance(session, dict) and isinstance(session.get("expires"), (int, float)) and session["expires"] > now


def _prune_sessions(data: dict[str, Any], now: Optional[float] = None) -> None:
    now = time.time() if now is None else now
    sessions = data.get("sessions") or {}
    data["sessions"] = {h: s for h, s in sessions.items() if _session_active(s, now)}


def _create_session(data: dict[str, Any]) -> str:
    """Add a new session to `data` and return its (unhashed) token."""
    token = secrets.token_urlsafe(32)
    now = int(time.time())
    sessions = data.setdefault("sessions", {})
    sessions[_hash_token(token)] = {"created": now, "expires": now + SESSION_TTL_SECONDS}
    if len(sessions) > MAX_SESSIONS:
        newest = sorted(sessions.items(), key=lambda item: item[1].get("created", 0))[-MAX_SESSIONS:]
        data["sessions"] = dict(newest)
    return token


def _valid_session_hash(token: Optional[str]) -> Optional[str]:
    if not token or len(token) > 256:
        return None
    token_hash = _hash_token(token)
    session = _load_state()["sessions"].get(token_hash)
    return token_hash if _session_active(session, time.time()) else None


# --- Setup code ----------------------------------------------------------------------------

_setup_code: Optional[str] = None


def _normalize_code(code: str) -> str:
    return "".join(ch for ch in code.upper() if ch.isalnum())


def _issue_setup_code(announce: bool = True) -> None:
    """Generate a fresh one-time setup code, save it to <data_dir>/setup_code.txt and print it."""
    global _setup_code
    raw = "".join(secrets.choice(_SETUP_CODE_ALPHABET) for _ in range(12))
    code = f"{raw[:4]}-{raw[4:8]}-{raw[8:]}"
    path = _setup_code_path()
    with _lock:
        _setup_code = code
        try:
            _write_private_file(path, code + "\n")
        except OSError as e:
            logger.error("Could not write the setup code file %s: %s", path, e)
    if announce:
        _announce_setup_code(code, path)


def _announce_setup_code(code: str, path: Path) -> None:
    _console.warning(
        "No password is set for browser/phone access. Setup code: %s (also saved to %s). "
        "Enter it on the setup screen, or run `python -m backend.src.cli set-password`.",
        code, path,
    )


def _reuse_or_issue_setup_code() -> None:
    """Keep a still-unused code from setup_code.txt, otherwise issue a new one.

    Dev auto-reload imports the app in more than one process. Without this each process would
    print a different code and only the last one written to the file would work.
    """
    global _setup_code
    path = _setup_code_path()
    try:
        existing = path.read_text(encoding="utf-8").strip()
    except OSError:
        existing = ""
    normalized = _normalize_code(existing)
    if len(normalized) == 12 and all(ch in _SETUP_CODE_ALPHABET for ch in normalized):
        with _lock:
            _setup_code = existing
        with contextlib.suppress(OSError):
            os.chmod(path, 0o600)
        _announce_setup_code(existing, path)
        return
    _issue_setup_code()


def _clear_setup_code() -> None:
    global _setup_code
    with _lock:
        _setup_code = None
        with contextlib.suppress(OSError):
            _setup_code_path().unlink(missing_ok=True)


# --- Rate limiting -------------------------------------------------------------------------

class _RateLimiter:
    """At most `max_failures` failed attempts per window, per client and globally.

    An attempt reserves a slot before the password is checked (so concurrent guesses cannot
    slip past the limit) and gives it back when the attempt turns out not to be a failure.
    """

    def __init__(self, max_failures: int, window_seconds: float) -> None:
        self.max_failures = max_failures
        self.window = window_seconds
        self._lock = threading.Lock()
        self._global: deque[float] = deque()
        self._per_client: dict[str, deque[float]] = {}

    def _prune(self, now: float) -> None:
        cutoff = now - self.window
        while self._global and self._global[0] <= cutoff:
            self._global.popleft()
        for client in list(self._per_client):
            attempts = self._per_client[client]
            while attempts and attempts[0] <= cutoff:
                attempts.popleft()
            if not attempts:
                del self._per_client[client]

    def acquire(self, client: str) -> float:
        """Reserve an attempt, or raise 429 with Retry-After if the limit is reached."""
        now = time.monotonic()
        with self._lock:
            self._prune(now)
            attempts = self._per_client.get(client, deque())
            blocking = [q for q in (attempts, self._global) if len(q) >= self.max_failures]
            if blocking:
                retry_after = max(math.ceil(min(q[0] for q in blocking) + self.window - now), 1)
                raise HTTPException(
                    status_code=429,
                    detail="Too many failed attempts. Try again later.",
                    headers={"Retry-After": str(retry_after)},
                )
            attempts.append(now)
            self._per_client[client] = attempts
            self._global.append(now)
            return now

    def release(self, client: str, stamp: float) -> None:
        """Give back a reserved attempt that did not fail."""
        with self._lock:
            for q in (self._per_client.get(client), self._global):
                if q is not None:
                    with contextlib.suppress(ValueError):
                        q.remove(stamp)
            if client in self._per_client and not self._per_client[client]:
                del self._per_client[client]

    def reset(self) -> None:
        with self._lock:
            self._global.clear()
            self._per_client.clear()


_limiter = _RateLimiter(RATE_LIMIT_MAX_FAILURES, RATE_LIMIT_WINDOW_SECONDS)


# --- Request authentication ----------------------------------------------------------------

@dataclass(frozen=True)
class AuthInfo:
    method: Optional[str] = None  # "token" | "device" | "dashboard" | "session" | None
    session_hash: Optional[str] = None
    device_id: Optional[str] = None  # set when method is "device" or "dashboard"

    @property
    def authenticated(self) -> bool:
        return self.method is not None


def _bearer_matches(headers: Headers) -> bool:
    expected = os.environ.get(TOKEN_ENV, "")  # read per request so it can change (tests, restarts)
    if not expected:
        return False
    scheme, _, value = headers.get("authorization", "").partition(" ")
    if scheme.lower() != "bearer" or not value.strip():
        return False
    return hmac.compare_digest(value.strip().encode("utf-8"), expected.encode("utf-8"))


# --- Ring device tokens (design B1) ---

RING_PREFIX = "/api/ring/v1/"
FINGERPRINT_HEADER = "x-client-fingerprint"  # set by nginx from $ssl_client_fingerprint
# Endpoints 1, 3, 4 and 5 of design A1, the reset report and its withdrawal (amendment 29 section 8.6), the
# dashboard-token request (amendment 30) and the sync log (amendment 31), which accept a device token only.
# `{serial}` is matched as any one path segment, so no serial (valid or not) lets another credential reach these
# handlers.
_DEVICE_ONLY_ENDPOINTS = (
    ("POST", re.compile(r"/api/ring/v1/batches/?")),
    ("PUT", re.compile(r"/api/ring/v1/rings/[^/]+/?")),
    ("PUT", re.compile(r"/api/ring/v1/rings/[^/]+/key/?")),
    ("PUT", re.compile(r"/api/ring/v1/rings/[^/]+/key/verified/?")),
    ("PUT", re.compile(r"/api/ring/v1/rings/[^/]+/reset/?")),
    ("DELETE", re.compile(r"/api/ring/v1/rings/[^/]+/reset/?")),
    ("POST", re.compile(r"/api/ring/v1/dashboard-token/?")),
    ("POST", re.compile(r"/api/ring/v1/diagnostics/?")),
)


# The only requests a dashboard token (`cod1_`) may make: GET on these exact paths of the read-only facade
# (api/app_routes.py). No trailing slash, no other path under /api/app/v1, nothing else on the server.
_DASHBOARD_ENDPOINTS = (
    re.compile(r"/api/app/v1/today"),
    re.compile(r"/api/app/v1/night/(?:latest|[0-9]{4}-[0-9]{2}-[0-9]{2})"),
    re.compile(r"/api/app/v1/metric/[a-z_]+\.[a-z0-9_]+"),
    re.compile(r"/api/app/v1/week"),
    re.compile(r"/api/app/v1/metrics"),
)


def _is_dashboard_endpoint(method: str, path: str) -> bool:
    return method == "GET" and any(pattern.fullmatch(path) for pattern in _DASHBOARD_ENDPOINTS)


def _is_dashboard_request(conn: HTTPConnection) -> bool:
    """True for the requests a dashboard token may make, the only ones that record its first use."""
    return conn.scope["type"] == "http" and _is_dashboard_endpoint(conn.scope["method"], conn.scope["path"])


def _is_ring_path(path: str) -> bool:
    return path.startswith(RING_PREFIX)


def _is_device_only(method: str, path: str) -> bool:
    return any(method == m and pattern.fullmatch(path) for m, pattern in _DEVICE_ONLY_ENDPOINTS)


def _device_bearer(headers: Headers, prefix: str = ring_devices.TOKEN_PREFIX) -> Optional[str]:
    """The Bearer value when it starts with `prefix` (default `cor1_`: a device token, valid or not), else None."""
    scheme, _, value = headers.get("authorization", "").partition(" ")
    value = value.strip()
    if scheme.lower() == "bearer" and value.startswith(prefix):
        return value
    return None


def _client_fingerprint(headers: Headers) -> Optional[str]:
    # Repeated headers are joined, so they can never equal one fingerprint.
    fingerprints = headers.getlist(FINGERPRINT_HEADER)
    return ", ".join(fingerprints) if fingerprints else None


def _device_from_bearer(headers: Headers) -> Optional[str]:
    """The device id when the Bearer is a valid device token for this request's certificate, else None."""
    token = _device_bearer(headers)
    if token is None:
        return None
    try:
        return ring_devices.verify(token, _client_fingerprint(headers))
    except Exception as e:  # fail closed; never log the token
        logger.error("Device token check failed (%s); the request is refused.", type(e).__name__)
        return None


def _dashboard_from_bearer(conn: HTTPConnection) -> Optional[str]:
    """The device id when the Bearer is a valid dashboard token for this request's certificate, else None."""
    token = _device_bearer(conn.headers, ring_devices.DASHBOARD_PREFIX)
    if token is None:
        return None
    try:
        return ring_devices.verify_dashboard(token, _client_fingerprint(conn.headers),
                                             record_use=_is_dashboard_request(conn))
    except Exception as e:  # fail closed; never log the token
        logger.error("Dashboard token check failed (%s); the request is refused.", type(e).__name__)
        return None


def _device_check_writes(conn: HTTPConnection) -> bool:
    """True when checking this request's device or dashboard token will record its first use, which writes a file."""
    headers = conn.headers
    if _bearer_matches(headers):
        return False
    try:
        token = _device_bearer(headers)
        if token is not None:
            return ring_devices.first_use_pending(token, _client_fingerprint(headers))
        token = _device_bearer(headers, ring_devices.DASHBOARD_PREFIX)
        return (token is not None and _is_dashboard_request(conn)
                and ring_devices.dashboard_first_use_pending(token, _client_fingerprint(headers)))
    except Exception:
        return False  # `_authenticate` meets the same failure and refuses the request


def _authenticate(conn: HTTPConnection) -> AuthInfo:
    if _bearer_matches(conn.headers):
        return AuthInfo("token")
    if _device_bearer(conn.headers) is not None:
        device_id = _device_from_bearer(conn.headers)
        # A failing device token never falls through to the session cookie.
        return AuthInfo("device", device_id=device_id) if device_id else AuthInfo()
    if _device_bearer(conn.headers, ring_devices.DASHBOARD_PREFIX) is not None:
        device_id = _dashboard_from_bearer(conn)
        # Nor does a failing dashboard token.
        return AuthInfo("dashboard", device_id=device_id) if device_id else AuthInfo()
    session_hash = _valid_session_hash(conn.cookies.get(SESSION_COOKIE))
    if session_hash:
        return AuthInfo("session", session_hash)
    return AuthInfo()


async def _authenticate_off_loop(conn: HTTPConnection) -> AuthInfo:
    """
    `_authenticate` for the middleware. The first use of a device or dashboard token is written to ring_devices.json
    with an fsync, which must not run on the event loop: that one check runs in a worker thread. Every
    other check only reads cached state and runs in place.
    """
    if _device_check_writes(conn):
        return await asyncio.to_thread(_authenticate, conn)
    return _authenticate(conn)


def _request_auth(request: Request) -> AuthInfo:
    info = request.scope.get(_SCOPE_KEY)
    return info if isinstance(info, AuthInfo) else _authenticate(request)


def _scope_refusal(info: AuthInfo, headers: Headers, path: str, method: str) -> Optional[tuple[int, str]]:
    """
    (status, ring error code) when the credential may not be used on this path (design B1), else None.
    Paths outside /api/ring/v1/ keep the existing rules unless a device token is involved. A dashboard
    token may only GET the facade's exact paths (_DASHBOARD_ENDPOINTS); everything else is 403 scope.
    """
    if not info.authenticated:
        if _device_bearer(headers) is not None or _device_bearer(headers, ring_devices.DASHBOARD_PREFIX) is not None:
            return 401, "bad_token"
        if _is_ring_path(path) and method != "OPTIONS":  # preflights carry no credentials
            return 401, "no_credentials"
        return None
    if info.method == "device":
        return None if _is_ring_path(path) else (403, "scope")
    if info.method == "dashboard":
        return None if _is_dashboard_endpoint(method, path) else (403, "scope")
    if _is_device_only(method, path):
        return 403, "scope"
    return None


def _host_port(host: str, scheme: str) -> Optional[tuple[str, int]]:
    try:
        parts = urlsplit(f"//{host.strip()}")
        hostname, port = parts.hostname, parts.port
    except ValueError:
        return None
    if not hostname:
        return None
    return hostname.lower(), port or (443 if scheme == "https" else 80)


def _origin_matches_host(headers: Headers) -> bool:
    """CSRF check: an `Origin` header, when present, must name the host the request was sent to."""
    origin = headers.get("origin")
    if origin is None:
        return True
    try:
        parts = urlsplit(origin)
    except ValueError:
        return False
    if parts.scheme not in ("http", "https"):
        return False  # includes the opaque "null" origin
    expected = _host_port(parts.netloc, parts.scheme)
    if expected is None:
        return False
    candidates = [headers.get("host", "")]
    forwarded_host = headers.get("x-forwarded-host")
    if forwarded_host:
        candidates.append(forwarded_host.split(",")[0])
    return any(c and _host_port(c, parts.scheme) == expected for c in candidates)


def _is_https(request: Request) -> bool:
    if request.url.scheme in ("https", "wss"):
        return True
    forwarded = request.headers.get("x-forwarded-proto", "")
    return forwarded.split(",")[0].strip().lower() == "https"


def _client_key(request: Request) -> str:
    return request.client.host if request.client else "unknown"


def _path_in(path: str, prefixes: tuple[str, ...]) -> bool:
    return any(path == p or path.startswith(p.rstrip("/") + "/") for p in prefixes)


def _is_api_path(path: str) -> bool:
    return path == "/api" or path.startswith("/api/")


# --- Middleware ----------------------------------------------------------------------------

def _json_response(status_code: int, detail: str) -> JSONResponse:
    return JSONResponse({"detail": detail}, status_code=status_code)


class AuthMiddleware:
    """Require credentials for /api/* (except the public auth endpoints) and the API docs."""

    def __init__(self, app: ASGIApp, docs_paths: tuple[str, ...] = DEFAULT_DOCS_PATHS) -> None:
        self.app = app
        self.docs_paths = docs_paths

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] not in ("http", "websocket"):
            await self.app(scope, receive, send)
            return
        path = scope.get("path", "")
        if not (_is_api_path(path) or _path_in(path, self.docs_paths)):
            await self.app(scope, receive, send)  # static UI is public so the login screen can load
            return

        conn = HTTPConnection(scope)
        info = await _authenticate_off_loop(conn)
        scope[_SCOPE_KEY] = info
        method = scope.get("method", "GET")

        refusal = _scope_refusal(info, conn.headers, path, method)
        if refusal is None and info.method == "dashboard" and scope["type"] != "http":
            refusal = (403, "scope")  # a dashboard token is for HTTP GET only: never a websocket, before routing
        if refusal is not None:
            if scope["type"] == "websocket":
                await send({"type": "websocket.close", "code": 1008})
                return
            await ring_error(*refusal)(scope, receive, send)
            return

        # CORS preflights carry no credentials; let them reach CORSMiddleware (or a 405).
        if method == "OPTIONS":
            await self.app(scope, receive, send)
            return

        if not info.authenticated and path not in PUBLIC_API_PATHS:
            if scope["type"] == "websocket":
                await send({"type": "websocket.close", "code": 1008})
                return
            await _json_response(401, "Not authenticated")(scope, receive, send)
            return

        # Browsers attach cookies automatically, so anything not using a bearer token must
        # come from our own origin when it changes state. Under the ring API every error carries a
        # code (design A3): there, and on every other path under /api/ring, the refusal is 403
        # `scope`, the session may not be used from another origin. Every other path keeps its response.
        bearer = info.method in ("token", "device")
        if method not in _SAFE_METHODS and not bearer and not _origin_matches_host(conn.headers):
            if _path_in(path, ("/api/ring",)):
                await ring_error(403, "scope")(scope, receive, send)
            else:
                await _json_response(403, "Cross-origin request rejected")(scope, receive, send)
            return

        await self.app(scope, receive, send)


class SecurityHeadersMiddleware:
    """Add security headers to every response and `Cache-Control: no-store` to API responses."""

    def __init__(self, app: ASGIApp, docs_paths: tuple[str, ...] = DEFAULT_DOCS_PATHS) -> None:
        self.app = app
        self.docs_paths = docs_paths

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        path = scope.get("path", "")
        is_api = _is_api_path(path)
        csp = _DOCS_CONTENT_SECURITY_POLICY if _path_in(path, self.docs_paths) else CONTENT_SECURITY_POLICY

        async def send_with_headers(message: Message) -> None:
            if message["type"] == "http.response.start":
                headers = MutableHeaders(scope=message)
                headers["X-Content-Type-Options"] = "nosniff"
                headers["X-Frame-Options"] = "DENY"
                headers["Referrer-Policy"] = "no-referrer"
                headers["Content-Security-Policy"] = csp
                if is_api:
                    headers["Cache-Control"] = "no-store"
            await send(message)

        await self.app(scope, receive, send_with_headers)


# --- Routes --------------------------------------------------------------------------------

router = APIRouter(tags=["auth"])


class SetupRequest(BaseModel):
    setup_code: str
    password: str


class LoginRequest(BaseModel):
    password: str


class ChangePasswordRequest(BaseModel):
    current_password: str
    new_password: str


def _set_session_cookie(response: JSONResponse, request: Request, token: str) -> None:
    response.set_cookie(
        SESSION_COOKIE,
        token,
        max_age=SESSION_TTL_SECONDS,
        path="/",
        secure=_is_https(request),
        httponly=True,
        samesite="Strict",  # type: ignore[arg-type]  # Starlette accepts any case
    )


@router.get("/api/health")
def health() -> dict[str, bool]:
    return {"ok": True}


@router.get("/api/auth/status")
def auth_status(request: Request) -> dict[str, Any]:
    info = _request_auth(request)
    password_set = is_password_set()
    return {
        "authenticated": info.authenticated,
        "method": info.method,
        "password_set": password_set,
        "setup_required": not password_set,
    }


# Plain `def` endpoints: FastAPI runs them in a worker thread, so scrypt doesn't block the event loop.
@router.post("/api/auth/setup")
def auth_setup(body: SetupRequest, request: Request) -> JSONResponse:
    client = _client_key(request)
    attempt = _limiter.acquire(client)
    with _lock:
        if is_password_set():
            _limiter.release(client, attempt)
            raise HTTPException(status_code=409, detail="A password is already set. Sign in instead.")
        if _setup_code is None:
            _issue_setup_code()  # e.g. auth.json was removed while the server was running
        expected = _normalize_code(_setup_code or "")
        if not expected or not hmac.compare_digest(_normalize_code(body.setup_code).encode(), expected.encode()):
            raise HTTPException(status_code=403, detail="Invalid setup code")
        _limiter.release(client, attempt)
        problem = password_problem(body.password)
        if problem:
            raise HTTPException(status_code=400, detail=problem)
        record = _hash_password(body.password)

        def apply(data: dict[str, Any]) -> str:
            data["password"] = record
            data["sessions"] = {}
            return _create_session(data)

        token = _mutate(apply)
        _clear_setup_code()
    logger.info("Web access password configured via setup code.")
    response = JSONResponse({"ok": True})
    _set_session_cookie(response, request, token)
    return response


@router.post("/api/auth/login")
def auth_login(body: LoginRequest, request: Request) -> JSONResponse:
    client = _client_key(request)
    attempt = _limiter.acquire(client)
    record = _load_state().get("password")
    if record is None:
        _limiter.release(client, attempt)
        raise HTTPException(status_code=409, detail="No password has been set up yet.")
    if not _verify_password(body.password, record):
        logger.warning("Failed login attempt from %s.", client)
        raise HTTPException(status_code=401, detail="Incorrect password")
    _limiter.release(client, attempt)

    def apply(data: dict[str, Any]) -> str:
        if _needs_rehash(data.get("password")):
            data["password"] = _hash_password(body.password)
        return _create_session(data)

    token = _mutate(apply)
    response = JSONResponse({"ok": True})
    _set_session_cookie(response, request, token)
    return response


@router.post("/api/auth/logout")
def auth_logout(request: Request) -> JSONResponse:
    session_hash = _valid_session_hash(request.cookies.get(SESSION_COOKIE))
    if session_hash:
        _mutate(lambda data: data["sessions"].pop(session_hash, None))
    response = JSONResponse({"ok": True})
    response.delete_cookie(
        SESSION_COOKIE, path="/", secure=_is_https(request), httponly=True,
        samesite="Strict",  # type: ignore[arg-type]
    )
    return response


@router.post("/api/auth/change-password")
def auth_change_password(body: ChangePasswordRequest, request: Request) -> dict[str, bool]:
    info = _request_auth(request)
    if not info.authenticated:
        raise HTTPException(status_code=401, detail="Not authenticated")
    client = _client_key(request)
    attempt = _limiter.acquire(client)
    record = _load_state().get("password")
    if record is None:
        _limiter.release(client, attempt)
        raise HTTPException(status_code=409, detail="No password has been set up yet.")
    # 403 rather than 401: the caller is signed in, only the confirmation is wrong.
    if not _verify_password(body.current_password, record):
        raise HTTPException(status_code=403, detail="Current password is incorrect")
    _limiter.release(client, attempt)
    problem = password_problem(body.new_password)
    if problem:
        raise HTTPException(status_code=400, detail=problem)
    new_record = _hash_password(body.new_password)
    keep = info.session_hash if info.method == "session" else None

    def apply(data: dict[str, Any]) -> None:
        data["password"] = new_record
        sessions = data.get("sessions", {})
        data["sessions"] = {keep: sessions[keep]} if keep and keep in sessions else {}

    _mutate(apply)
    logger.info("Web access password changed; other sessions revoked.")
    return {"ok": True}


# --- Public API ----------------------------------------------------------------------------

def install_auth(app: FastAPI) -> None:
    """Register auth middleware, auth routes and security headers on the app."""
    if getattr(app.state, "cracked_oura_auth_installed", False):
        return
    if app.middleware_stack is not None:
        raise RuntimeError("install_auth() must be called before the application starts")
    app.state.cracked_oura_auth_installed = True

    configured = (app.docs_url, app.redoc_url, app.openapi_url)
    docs_paths = tuple(dict.fromkeys([*DEFAULT_DOCS_PATHS, *(p for p in configured if p)]))

    app.include_router(router)
    # Innermost user middleware, so a CORSMiddleware added in any order still answers
    # preflights and decorates 401/403 responses.
    app.user_middleware.append(Middleware(AuthMiddleware, docs_paths=docs_paths))
    # Outermost, so every response (including auth errors) gets the security headers.
    app.add_middleware(SecurityHeadersMiddleware, docs_paths=docs_paths)

    if not is_password_set():
        _reuse_or_issue_setup_code()


def is_password_set() -> bool:
    """True if a web/remote access password has been configured."""
    return _load_state().get("password") is not None


def request_device(request: Request) -> Optional[tuple[str, str]]:
    """(id, name) of the device whose token authenticated this request; None for any other credential."""
    info = _request_auth(request)
    if info.method != "device" or not info.device_id:
        return None
    try:
        listed = ring_devices.list_devices()
    except ring_devices.DeviceFileError:
        return None
    for device in listed:
        if device["id"] == info.device_id:
            return device["id"], device["name"]
    return None


# --- Administration (used by backend.src.cli) ----------------------------------------------

def set_password(password: str) -> None:
    """Set or replace the password and sign out every session. Raises ValueError if too weak."""
    problem = password_problem(password)
    if problem:
        raise ValueError(problem)
    record = _hash_password(password)

    def apply(data: dict[str, Any]) -> None:
        data["password"] = record
        data["sessions"] = {}

    _mutate(apply)
    _clear_setup_code()


def revoke_all_sessions() -> int:
    """Sign out every browser/phone session. Returns how many were active."""
    def apply(data: dict[str, Any]) -> int:
        _prune_sessions(data)
        count = len(data["sessions"])
        data["sessions"] = {}
        return count

    return _mutate(apply)


def auth_summary() -> dict[str, Any]:
    """Non-secret facts about the auth state, for `cli status`."""
    state = _load_state()
    record = state.get("password")
    now = time.time()
    active = [s for s in state["sessions"].values() if _session_active(s, now)]
    return {
        "data_dir": str(get_user_data_dir()),
        "auth_file": str(_auth_path()),
        "password_set": record is not None,
        "password_readable": not (isinstance(record, dict) and record.get("unreadable")),
        "password_updated_at": record.get("updated_at") if isinstance(record, dict) else None,
        "scrypt_params": {k: record.get(k) for k in ("n", "r", "p")} if isinstance(record, dict) else None,
        "active_sessions": len(active),
        "setup_code_file": str(_setup_code_path()) if _setup_code_path().exists() else None,
    }


def _reset_state_for_tests() -> None:
    """Forget the password, sessions and rate-limit counters, and issue a fresh setup code."""
    with _lock:
        with contextlib.suppress(OSError):
            _auth_path().unlink(missing_ok=True)
        _cache["key"], _cache["data"] = None, None
        _limiter.reset()
        _issue_setup_code(announce=False)
