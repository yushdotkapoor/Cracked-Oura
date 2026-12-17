"""
Device tokens for the ring upload API (design B1).

A token is `cor1_` + id + `_` + secret: the id is 8 random lowercase hex characters, the secret is
`secrets.token_urlsafe(32)` (43 base64url characters, which may themselves contain `_` and `-`). The
clear token exists only in the return value of `create_device`; the file keeps its SHA-256.

`<data_dir>/ring_devices.json`, mode 0600, separate from auth.json:

    {"version": 1, "devices": {"<id>": {"name", "scope": "ring", "token_sha256", "cert_sha1",
                                        "created_at", "first_used_at", "revoked_at"}}}

Every write is a read-modify-write under an exclusive `flock` on `<file>.lock` (and a module lock for
threads of this process): temporary file, fsync, chmod 0600, `os.replace`, directory fsync. Reads are
cached by the file's stat and need no lock, because a write replaces the file in one step.

`verify` never waits for a lock: recording a first use gives up when another thread or process is
writing, and is tried again on the next request. That write still ends in an fsync, so the server does
not run it on the event loop: the auth middleware asks `first_use_pending` (a cached read, no write)
and, when it says yes, calls `verify` in a worker thread.

A file that has an unexpected shape fails closed: no token verifies, and no write replaces it (the
owner repairs or removes it by hand). A read that fails (for example too many open files) refuses
that request only; it is not remembered.

The data directory is the one holding the database this process opened (`database.BASE_DIR`), like
the role marker (ring/role.py).

A dashboard token (`cod1_`, same format) is a second entry named `<ring device>-dash` with "scope":
"dashboard" and the ring device's cert_sha1. It is read-only (the auth middleware lets it GET the
/api/app/v1 facade only), it always needs its certificate, and `verify` never accepts it: only
`verify_dashboard` does. A server from before dashboard tokens loads such a file and refuses `cod1_`.

The phone gets its dashboard token with a grant (amendment 30): `grant_dashboard` makes a one-time code and
keeps its SHA-256 in the ring device's own entry, as the optional key "dashboard_grant": {"code_sha256",
"expires_at" (Unix seconds)}; `redeem_dashboard_grant` uses it up. A damaged grant counts as no grant and
never as a malformed file, because that would refuse every ring token and stop the uploads.
"""
from __future__ import annotations

import contextlib
import errno
import hashlib
import hmac
import json
import logging
import os
import re
import secrets
import stat
import threading
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Dict, Iterator, List, Optional, Tuple, TypeVar

from . import role

logger = logging.getLogger("RingDevices")

FILE_NAME = "ring_devices.json"
TOKEN_PREFIX = "cor1_"
SCOPE = "ring"
VERSION = 1

_NAME_RE = re.compile(r"[a-z0-9][a-z0-9-]{0,31}")
_ID_RE = re.compile(r"[0-9a-f]{8}")
_SECRET_RE = re.compile(r"[A-Za-z0-9_-]{43}")
_CERT_SHA1_RE = re.compile(r"[0-9A-Fa-f]{40}")
_TOKEN_LENGTH = len(TOKEN_PREFIX) + 8 + 1 + 43
_ENTRY_KEYS = frozenset({"name", "scope", "token_sha256", "cert_sha1", "created_at", "first_used_at", "revoked_at"})

DASHBOARD_PREFIX = "cod1_"
DASHBOARD_SCOPE = "dashboard"
DASHBOARD_SUFFIX = "-dash"
_DASHBOARD_BASE_MAX = 32 - len(DASHBOARD_SUFFIX)  # names are capped at 32 (_NAME_RE)
GRANT_KEY = "dashboard_grant"
GRANT_TTL_S = 600
_GRANT_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"  # the setup code's (api/auth.py): no 0/O or 1/I
GRANT_CODE_RE = re.compile(r"[A-HJ-NP-Z2-9]{8}")
_SHA256_RE = re.compile(r"[0-9a-f]{64}")
# What the command line records in a device's place (keys.CLI_DEVICE_ID, the reset record of `ring mark-reset`).
RESERVED_NAME = "cli"

_T = TypeVar("_T")

# Serialises the read-modify-writes of this process; the flock serialises them across processes.
_write_lock = threading.Lock()
# Guards _cache only, so a reader never waits for a write in progress.
_cache_lock = threading.Lock()
_cache: Dict[str, Any] = {"key": None, "data": None}


class DeviceError(ValueError):
    """A device cannot be created or changed. The message is safe to show and holds no secret."""


class DeviceFileError(DeviceError):
    """ring_devices.json cannot be read or has an unexpected shape; it is left as it is."""


class _Busy(Exception):
    """Another thread or process holds the write lock, and the caller chose not to wait."""


# --- Paths and time ------------------------------------------------------------------------------

def _data_dir() -> Path:
    from .. import database  # late import: the data dir is resolved when the database module loads

    return Path(database.BASE_DIR)


def _path() -> Path:
    return _data_dir() / FILE_NAME


def _utc_now_iso() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat()


def _sha256_hex(token: str) -> str:
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


# --- Reading -------------------------------------------------------------------------------------

def _empty_state() -> Dict[str, Any]:
    return {"version": VERSION, "devices": {}}


_STRING_FIELDS = ("name", "scope", "token_sha256", "created_at")
_NULLABLE_STRING_FIELDS = ("cert_sha1", "first_used_at", "revoked_at")


def _valid_state(data: Any) -> bool:
    """
    True when `data` has the shape of the file and every field of every entry has its type: a string,
    or for cert_sha1, first_used_at and revoked_at a string or null. Anything else is a malformed file
    (fail closed), so no reader ever meets, say, a name that is a number.
    """
    if not isinstance(data, dict) or not isinstance(data.get("devices"), dict):
        return False
    if type(data.get("version")) is not int or data["version"] != VERSION:  # not true, not 1.0
        return False
    for device_id, entry in data["devices"].items():
        if not isinstance(device_id, str) or not isinstance(entry, dict) or not _ENTRY_KEYS <= entry.keys():
            return False
        if not all(isinstance(entry[field], str) for field in _STRING_FIELDS):
            return False
        if not all(entry[field] is None or isinstance(entry[field], str) for field in _NULLABLE_STRING_FIELDS):
            return False
    return True


def _stat_key(path: Path, st: os.stat_result) -> tuple:
    return (str(path), st.st_ino, st.st_mtime_ns, st.st_ctime_ns, st.st_size)


def read_private(path: Path) -> bytes:
    """
    The bytes of a private file (ring_devices.json, ring_keys.json), opened without following a symbolic
    link (a link raises OSError) and without waiting on a FIFO; anything but a regular file raises OSError.
    A file whose mode allows more than 0600 (group or other bits, execute, set-id) is narrowed to 0600 through
    the open descriptor before it is read, and that is logged with the old mode only. Used by ring/keys.py too.
    """
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_CLOEXEC", 0)
    fd = os.open(path, flags)
    try:
        st = os.fstat(fd)
        if stat.S_ISDIR(st.st_mode):
            raise IsADirectoryError(errno.EISDIR, "a directory")
        if not stat.S_ISREG(st.st_mode):
            raise OSError(errno.EINVAL, "not a regular file")
        mode = stat.S_IMODE(st.st_mode)
        if mode & ~0o600:
            try:
                os.fchmod(fd, 0o600)
                logger.warning("%s had mode %o, open to more than its owner; it is now 0600.", path, mode)
            except OSError as e:
                logger.warning("%s has mode %o, open to more than its owner, and could not be made 0600 (%s).",
                               path, mode, e.__class__.__name__)
        chunks = []
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                return b"".join(chunks)
            chunks.append(chunk)
    finally:
        os.close(fd)


_read_bytes = read_private


def _parse_bytes(raw: bytes, path: Path) -> Dict[str, Any]:
    """The state in `raw`; DeviceFileError when it is not UTF-8 JSON of the expected shape."""
    try:
        data = json.loads(raw.decode("utf-8"))
    except (ValueError, RecursionError) as e:  # UnicodeDecodeError and JSONDecodeError are ValueErrors
        raise DeviceFileError(f"{path} cannot be read ({e.__class__.__name__}).") from None
    if not _valid_state(data):
        raise DeviceFileError(f"{path} does not have the expected structure.")
    return data


def _parse_file(path: Path) -> Dict[str, Any]:
    """The state in `path` (empty when it does not exist); DeviceFileError when it cannot be read or is malformed."""
    try:
        raw = _read_bytes(path)
    except FileNotFoundError:
        return _empty_state()
    except OSError as e:
        raise DeviceFileError(f"{path} cannot be read ({e.__class__.__name__}).") from None
    return _parse_bytes(raw, path)


def _load() -> Optional[Dict[str, Any]]:
    """
    The state, re-read only when the file's stat changed; None when the file is unreadable or
    malformed (nothing verifies then). A missing file is an empty state. Do not mutate the result.

    A malformed file is remembered under its stat (its content cannot change without the stat
    changing). A failed read is not: the next call tries again.
    """
    path = _path()
    try:
        st = os.lstat(path)  # a symbolic link, even a dangling one, is refused by the read below
    except FileNotFoundError:
        return _empty_state()
    except OSError as e:
        logger.error("%s cannot be read (%s); this request is refused.", path, e.__class__.__name__)
        return None
    key = _stat_key(path, st)
    with _cache_lock:
        if _cache["key"] == key:
            return _cache["data"]
    try:
        raw = _read_bytes(path)
    except OSError as e:
        logger.error("%s cannot be read (%s); this request is refused.", path, e.__class__.__name__)
        return None
    try:
        data: Optional[Dict[str, Any]] = _parse_bytes(raw, path)
    except DeviceFileError as e:
        logger.error("%s No device token is accepted until it is repaired.", e)
        data = None
    with _cache_lock:
        _cache["key"], _cache["data"] = key, data
    return data


# --- Writing -------------------------------------------------------------------------------------

@contextlib.contextmanager
def file_lock(path: Path, wait: bool = True) -> Iterator[None]:
    """
    An exclusive lock on `<path>.lock`, held until the block ends. With `wait` it blocks while another
    holds it; without, it raises _Busy at once. Each file has its own lock file; ring/keys.py uses this
    for ring_keys.json.

    The lock file is opened with O_NOFOLLOW: a symbolic link in its place raises OSError (ELOOP), and
    whatever it points to is neither created nor opened.
    """
    lock_path = path.with_name(path.name + ".lock")
    fd = os.open(lock_path, os.O_RDWR | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0), 0o600)
    try:
        try:
            if os.name == "nt":
                import msvcrt

                msvcrt.locking(fd, msvcrt.LK_LOCK if wait else msvcrt.LK_NBLCK, 1)
            else:
                import fcntl

                fcntl.flock(fd, fcntl.LOCK_EX if wait else fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            if wait:
                raise
            raise _Busy() from None
        yield
    finally:
        os.close(fd)  # closing the descriptor releases the lock


_TEMP_SUFFIX = ".tmp"


def _temp_name_re(path: Path) -> "re.Pattern[str]":
    """
    The names of `path`'s temporary files: `.<name>.<16 hex>.tmp` as write_private makes them, and
    `.<name>.<8 of a-z, 0-9, _>.tmp` as it made them with tempfile.mkstemp before.
    """
    return re.compile(re.escape(f".{path.name}.") + r"(?:[0-9a-f]{16}|[a-z0-9_]{8})" + re.escape(_TEMP_SUFFIX))


def remove_stale_temp_files(path: Path) -> int:
    """
    Removes the temporary files of `path` that a writer killed mid-write left in its directory (they
    may hold every secret of the file). Only regular files whose name is `path`'s own temporary-file
    pattern are removed; symbolic links (never followed), directories and every other name are left
    as they are. The caller holds `file_lock(path)`, so no live writer's file is among them. Returns
    the number removed. Never raises for a file it cannot remove; that is logged by class name.
    """
    pattern = _temp_name_re(path)
    try:
        entries = list(os.scandir(path.parent))
    except OSError as e:
        logger.warning("The directory of %s cannot be listed (%s); stale temporary files are not removed.",
                       path.name, e.__class__.__name__)
        return 0
    removed = 0
    for entry in entries:
        if not pattern.fullmatch(entry.name):
            continue
        try:
            if not entry.is_file(follow_symlinks=False):
                continue
            os.unlink(entry.path)  # unlink never follows a symbolic link
        except FileNotFoundError:
            continue
        except OSError as e:
            logger.warning("A stale temporary file of %s could not be removed (%s).", path.name, e.__class__.__name__)
            continue
        removed += 1
    if removed:
        logger.warning("Removed %d temporary file(s) of %s left by an interrupted write.", removed, path.name)
    return removed


def write_private(path: Path, text: str) -> None:
    """
    Replaces `path` with `text`: first removes the temporary files an interrupted write left
    (remove_stale_temp_files), then a new temporary file `.<name>.<16 hex>.tmp` (created exclusively,
    never through a symbolic link, mode 0600), fsync, os.replace, directory fsync. A write that fails
    removes its temporary file. The caller holds `file_lock(path)`. Used by ring/keys.py as well.
    """
    remove_stale_temp_files(path)
    tmp = path.with_name(f".{path.name}.{secrets.token_hex(8)}{_TEMP_SUFFIX}")
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0)
    fd = os.open(tmp, flags, 0o600)
    try:
        try:
            if hasattr(os, "fchmod"):
                os.fchmod(fd, 0o600)  # exactly 0600, whatever the umask
            f = os.fdopen(fd, "w", encoding="utf-8")
        except BaseException:
            os.close(fd)
            raise
        with f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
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


# The names these helpers had before ring/keys.py shared them.
_file_lock = file_lock
_write_private = write_private


def _mutate(fn: Callable[[Dict[str, Any]], Tuple[_T, bool]], wait: bool = True) -> _T:
    """
    Read-modify-write under both locks. `fn` changes the state it is given in place and returns
    (result, changed); the file is written only when it changed. A missing file starts empty; an
    unreadable or malformed one raises DeviceFileError and is not touched. Without `wait`, raises
    _Busy instead of waiting for either lock.
    """
    path = _path()
    if not _write_lock.acquire(blocking=wait):
        raise _Busy()
    try:
        with file_lock(path, wait):
            data = _parse_file(path)  # not path.exists(): a dangling link must not read as a missing file
            result, changed = fn(data)
            if changed:
                write_private(path, json.dumps(data, indent=2, sort_keys=True) + "\n")
                key = _stat_key(path, path.stat())
                with _cache_lock:
                    _cache["key"], _cache["data"] = key, data
            return result
    finally:
        _write_lock.release()


# --- Public helpers ------------------------------------------------------------------------------

def _check_name(name: Any) -> str:
    if not isinstance(name, str) or not _NAME_RE.fullmatch(name):
        raise DeviceError("A device name is 1 to 32 characters: a-z, 0-9 and '-', not starting with '-'.")
    return name


def _check_cert_sha1(cert_sha1: Any) -> Optional[str]:
    if cert_sha1 is None:
        return None
    if not isinstance(cert_sha1, str) or not _CERT_SHA1_RE.fullmatch(cert_sha1):
        raise DeviceError("cert_sha1 is the certificate's SHA-1 fingerprint: 40 hex characters, no colons.")
    return cert_sha1.lower()


def _add_entry(data: Dict[str, Any], name: str, scope: str, cert: Optional[str], prefix: str) -> Tuple[str, str]:
    """Adds an entry to `data` and returns (id, token); DeviceError when the name is taken (revoked ones too)."""
    devices = data["devices"]
    if any(entry.get("name") == name for entry in devices.values()):
        raise DeviceError(f"A device named {name!r} already exists.")
    device_id = secrets.token_hex(4)
    while device_id in devices:
        device_id = secrets.token_hex(4)
    token = f"{prefix}{device_id}_{secrets.token_urlsafe(32)}"
    devices[device_id] = {
        "name": name,
        "scope": scope,
        "token_sha256": _sha256_hex(token),
        "cert_sha1": cert,
        "created_at": _utc_now_iso(),
        "first_used_at": None,
        "revoked_at": None,
    }
    return device_id, token


def _check_dashboard_base(name: str) -> None:
    if len(name) > _DASHBOARD_BASE_MAX:
        raise DeviceError(f"A device with a dashboard token has a name of at most {_DASHBOARD_BASE_MAX} characters.")


def create_device(name: str, cert_sha1: Optional[str] = None, with_dashboard: bool = False) -> Tuple[str, ...]:
    """
    Adds a device and returns (id, token). This is the only time the token exists in clear.

    The name must be unique among all devices, revoked ones included, so `revoke_device(name)` is
    never ambiguous, must not end in '-dash' (the names of dashboard tokens) and is not RESERVED_NAME. The instance role
    decides (A5): no marker refuses, "live" requires `cert_sha1`.
    Raises DeviceError (DeviceFileError when the file is unreadable) and then changes nothing.

    With `with_dashboard`, its dashboard token `<name>-dash` is written in the same step (see
    `create_dashboard`) and the result is (id, token, dashboard id, dashboard token).
    """
    name = _check_name(name)
    if name.endswith(DASHBOARD_SUFFIX):
        raise DeviceError(f"A device name may not end in {DASHBOARD_SUFFIX!r}: that is a dashboard token's name.")
    if name == RESERVED_NAME:
        raise DeviceError(f"The name {RESERVED_NAME!r} is reserved: it marks what the command line does, so a "
                          "device by that name would read as the command line in `cli ring status`.")
    cert = _check_cert_sha1(cert_sha1)
    if with_dashboard:
        _check_dashboard_base(name)
        if cert is None:
            raise DeviceError("A dashboard token needs the device's certificate's SHA-1 fingerprint.")
    current_role = role.read_role()
    if current_role is None:
        raise DeviceError("The instance role is not set; run `cli ring init-role` first.")
    if current_role == "live" and cert is None:
        raise DeviceError("On a live instance a device needs its certificate's SHA-1 fingerprint.")

    def apply(data: Dict[str, Any]) -> Tuple[Tuple[str, ...], bool]:
        result = _add_entry(data, name, SCOPE, cert, TOKEN_PREFIX)
        if with_dashboard:
            result += _add_entry(data, name + DASHBOARD_SUFFIX, DASHBOARD_SCOPE, cert, DASHBOARD_PREFIX)
        return result, True

    return _mutate(apply)


def create_dashboard(base: str) -> Tuple[str, str]:
    """
    Adds the dashboard token of the device named `base` and returns (id, token), the only time that token
    exists in clear. `base` must be a live (unrevoked) ring device with a certificate; the new entry is
    `<base>-dash`, bound to the same certificate. A revoked dashboard token of that name is removed first,
    so a token revoked on its own can be minted again; a live one, or another entry with the name, refuses.
    Raises DeviceError and then changes nothing.
    """
    base = _check_name(base)
    _check_dashboard_base(base)

    def apply(data: Dict[str, Any]) -> Tuple[Tuple[str, str], bool]:
        entry = next((e for e in data["devices"].values() if e.get("name") == base), None)
        if entry is None or entry["scope"] != SCOPE or entry["revoked_at"] is not None or entry["cert_sha1"] is None:
            raise DeviceError(f"{base!r} is not an unrevoked ring device with a certificate.")
        cert = _check_cert_sha1(entry["cert_sha1"])
        name = base + DASHBOARD_SUFFIX
        for device_id, old in list(data["devices"].items()):
            if old.get("name") == name and old["scope"] == DASHBOARD_SCOPE and old["revoked_at"] is not None:
                del data["devices"][device_id]
        return _add_entry(data, name, DASHBOARD_SCOPE, cert, DASHBOARD_PREFIX), True

    return _mutate(apply)


def _clock_s() -> int:
    return int(time.time())


def _may_have_dashboard(entry: Any) -> bool:
    """True for an unrevoked ring device with a well-formed certificate fingerprint."""
    return (entry is not None and entry["scope"] == SCOPE and entry["revoked_at"] is None
            and entry["cert_sha1"] is not None and _CERT_SHA1_RE.fullmatch(entry["cert_sha1"]) is not None)


def grant_dashboard(base: str) -> Tuple[str, bool]:
    """
    Allows the ring device named `base` one dashboard token within GRANT_TTL_S, and returns (one-time code,
    whether it has a live dashboard token now). That token keeps working until the code is used. A new grant
    replaces an earlier one. Raises DeviceError and then changes nothing.
    """
    base = _check_name(base)
    _check_dashboard_base(base)
    code = "".join(secrets.choice(_GRANT_ALPHABET) for _ in range(8))

    def apply(data: Dict[str, Any]) -> Tuple[Tuple[str, bool], bool]:
        by_name = {entry["name"]: entry for entry in data["devices"].values()}
        entry, dash = by_name.get(base), by_name.get(base + DASHBOARD_SUFFIX)
        if not _may_have_dashboard(entry):
            raise DeviceError(f"{base!r} is not an unrevoked ring device with a certificate.")
        if dash is not None and dash["scope"] != DASHBOARD_SCOPE:
            raise DeviceError(f"The name {base + DASHBOARD_SUFFIX!r} is taken by another device.")
        entry[GRANT_KEY] = {"code_sha256": _sha256_hex(code), "expires_at": _clock_s() + GRANT_TTL_S}
        return (code, dash is not None and dash["revoked_at"] is None), True

    return _mutate(apply)


def _grant_accepts(grant: Any, code: str) -> bool:
    if not isinstance(grant, dict):
        return False
    expected, expires_at = grant.get("code_sha256"), grant.get("expires_at")
    if not isinstance(expected, str) or not _SHA256_RE.fullmatch(expected) or type(expires_at) is not int:
        return False
    if not 0 < expires_at - _clock_s() <= GRANT_TTL_S:  # the upper bound: the clock was set back since
        return False
    return hmac.compare_digest(_sha256_hex(code), expected)


def redeem_dashboard_grant(device_id: str, code: str) -> Optional[str]:
    """
    Uses up the grant of the device with this id and returns its new dashboard token, the only time that token
    exists in clear; any earlier one, live or revoked, is removed. None, with nothing changed, when the device
    has no open grant with this code. The checks and the swap are one write, so a code gives one token.
    """
    def apply(data: Dict[str, Any]) -> Tuple[Optional[str], bool]:
        entry = data["devices"].get(device_id)
        if not _may_have_dashboard(entry) or not _grant_accepts(entry.get(GRANT_KEY), code):
            return None, False
        name = entry["name"] + DASHBOARD_SUFFIX
        if any(old["name"] == name and old["scope"] != DASHBOARD_SCOPE for old in data["devices"].values()):
            return None, False  # an older server added a ring device with that name since the grant
        del entry[GRANT_KEY]
        for old_id, old in list(data["devices"].items()):
            if old["name"] == name and old["scope"] == DASHBOARD_SCOPE:
                del data["devices"][old_id]
        cert = _check_cert_sha1(entry["cert_sha1"])
        return _add_entry(data, name, DASHBOARD_SCOPE, cert, DASHBOARD_PREFIX)[1], True

    return _mutate(apply)


def list_devices() -> List[Dict[str, Any]]:
    """
    Every device, sorted by name: id, name, scope, cert_sha1, created_at, first_used_at, revoked_at and
    revoked (bool). Never the token hash. Read through the stat cache. Raises DeviceFileError when the
    file cannot be read or is malformed.
    """
    data = _load()
    if data is None:
        raise DeviceFileError(f"{_path()} cannot be read or does not have the expected structure.")
    out = []
    for device_id, entry in data["devices"].items():
        out.append({
            "id": device_id,
            "name": entry["name"],
            "scope": entry["scope"],
            "cert_sha1": entry["cert_sha1"],
            "created_at": entry["created_at"],
            "first_used_at": entry["first_used_at"],
            "revoked_at": entry["revoked_at"],
            "revoked": entry["revoked_at"] is not None,
        })
    out.sort(key=lambda d: d["name"])
    return out


def revoke_device(name: str) -> bool:
    """`revoke_with_dashboard` for a caller that does not need to tell of the dashboard token."""
    return revoke_with_dashboard(name)[0]


def revoke_with_dashboard(name: str) -> Tuple[bool, bool]:
    """
    Revokes the device with this name: (revoked, its dashboard token was live and is revoked now).

    `revoked` is True when it is revoked (also when it already was; the first revocation time is kept),
    False when no device has that name. The entry stays in the file. Its dashboard token `<name>-dash` is
    revoked with it, but only an entry whose scope is "dashboard".

    An open dashboard grant is withdrawn too, whether the device or its `-dash` name is given; True then also
    when there is no `-dash` entry yet.
    """
    if not isinstance(name, str) or not _NAME_RE.fullmatch(name):
        return False, False

    def apply(data: Dict[str, Any]) -> Tuple[Tuple[bool, bool], bool]:
        entries = list(data["devices"].values())
        holders = [e for e in entries if GRANT_KEY in e and name in (e["name"], e["name"] + DASHBOARD_SUFFIX)]
        for holder in holders:
            del holder[GRANT_KEY]
        entry = next((e for e in entries if e.get("name") == name), None)
        if entry is None:
            return (bool(holders), False), bool(holders)
        dash = [e for e in entries if e.get("name") == name + DASHBOARD_SUFFIX and e.get("scope") == DASHBOARD_SCOPE]
        dash_live = any(e.get("revoked_at") is None for e in dash)
        now, changed = _utc_now_iso(), bool(holders)
        for target in [entry] + dash:
            if target.get("revoked_at") is None:
                target["revoked_at"] = now
                changed = True
        return (True, dash_live), changed

    return _mutate(apply)


def _parse_token(token: Any, prefix: str = TOKEN_PREFIX) -> Optional[str]:
    """The device id of a well-formed token with this prefix (both prefixes are 5 characters), else None."""
    if not isinstance(token, str) or len(token) != _TOKEN_LENGTH or not token.startswith(prefix):
        return None
    device_id, sep, secret = token[len(prefix):].partition("_")
    if sep != "_" or not _ID_RE.fullmatch(device_id) or not _SECRET_RE.fullmatch(secret):
        return None
    return device_id


def _entry_accepts(entry: Any, token: str, fingerprint_header: Optional[str]) -> bool:
    if not isinstance(entry, dict) or entry.get("scope") != SCOPE or entry.get("revoked_at") is not None:
        return False
    expected = entry.get("token_sha256")
    if not isinstance(expected, str):
        return False
    if not hmac.compare_digest(_sha256_hex(token).encode("ascii"), expected.encode("utf-8")):
        return False
    cert = entry.get("cert_sha1")
    if cert is None:
        return True
    if not isinstance(cert, str) or not _CERT_SHA1_RE.fullmatch(cert) or not isinstance(fingerprint_header, str):
        return False  # a malformed stored fingerprint binds the token to nothing, so nothing matches
    return hmac.compare_digest(fingerprint_header.strip().lower().encode("utf-8"), cert.lower().encode("utf-8"))


def verify(token: str, fingerprint_header: Optional[str]) -> Optional[str]:
    """
    The device id when `token` is a valid, unrevoked device token and, if the device is bound to a
    certificate, `fingerprint_header` (X-Client-Fingerprint) names that certificate (case-insensitive).
    None otherwise. The first success records `first_used_at`.
    """
    device_id = _parse_token(token)
    if device_id is None:
        return None
    data = _load()
    if data is None:
        return None
    entry = data["devices"].get(device_id)
    if not _entry_accepts(entry, token, fingerprint_header):
        return None
    if entry.get("first_used_at") is None:
        return _record_first_use(device_id, token, fingerprint_header)
    return device_id


def first_use_pending(token: str, fingerprint_header: Optional[str]) -> bool:
    """
    True when `verify` with these arguments would accept the token and then write `first_used_at`: the
    one case in which `verify` writes the file. Reads through the stat cache and writes nothing, so the
    caller can decide where to run `verify`. It decides nothing about the token: `verify` checks it again.
    """
    device_id = _parse_token(token)
    if device_id is None:
        return False
    data = _load()
    if data is None:
        return False
    entry = data["devices"].get(device_id)
    return _entry_accepts(entry, token, fingerprint_header) and entry.get("first_used_at") is None


def _dashboard_accepts(entry: Any, token: str, fingerprint_header: Optional[str]) -> bool:
    """_entry_accepts for scope "dashboard", except that the certificate is always required."""
    if not isinstance(entry, dict) or entry.get("scope") != DASHBOARD_SCOPE or entry.get("revoked_at") is not None:
        return False
    expected, cert = entry.get("token_sha256"), entry.get("cert_sha1")
    if not isinstance(expected, str) or not isinstance(cert, str) or not _CERT_SHA1_RE.fullmatch(cert):
        return False  # no certificate, or a malformed one, binds the token to nothing
    if not isinstance(fingerprint_header, str):
        return False
    if not hmac.compare_digest(_sha256_hex(token).encode("ascii"), expected.encode("utf-8")):
        return False
    return hmac.compare_digest(fingerprint_header.strip().lower().encode("utf-8"), cert.lower().encode("utf-8"))


def _dashboard_entry(token: Any, fingerprint_header: Optional[str]) -> Optional[Tuple[str, Dict[str, Any]]]:
    """(id, entry) when `token` is a valid dashboard token for this certificate (cached read), else None."""
    device_id = _parse_token(token, DASHBOARD_PREFIX)
    data = _load() if device_id is not None else None
    entry = data["devices"].get(device_id) if data is not None else None
    return (device_id, entry) if _dashboard_accepts(entry, token, fingerprint_header) else None


def verify_dashboard(token: str, fingerprint_header: Optional[str], record_use: bool = True) -> Optional[str]:
    """
    `verify` for a dashboard token (`cod1_`): the device id when the entry has scope "dashboard", is not
    revoked and is bound to the certificate `fingerprint_header` names; None otherwise, also for an entry
    without a certificate. The first success records `first_used_at`, unless `record_use` is False (a request
    that will be refused).
    """
    found = _dashboard_entry(token, fingerprint_header)
    if found is None:
        return None
    device_id, entry = found
    if record_use and entry.get("first_used_at") is None:
        return _record_first_use(device_id, token, fingerprint_header, _dashboard_accepts)
    return device_id


def dashboard_first_use_pending(token: str, fingerprint_header: Optional[str]) -> bool:
    """`first_use_pending` for `verify_dashboard`."""
    found = _dashboard_entry(token, fingerprint_header)
    return found is not None and found[1].get("first_used_at") is None


def _record_first_use(device_id: str, token: str, fingerprint_header: Optional[str],
                      accepts: Callable[[Any, str, Optional[str]], bool] = _entry_accepts) -> Optional[str]:
    """Sets first_used_at under the locks, after checking the token again against the file as it is now."""
    def apply(data: Dict[str, Any]) -> Tuple[bool, bool]:
        entry = data["devices"].get(device_id)
        if not accepts(entry, token, fingerprint_header):
            return False, False  # revoked (or changed) since the cached read
        if entry.get("first_used_at") is not None:
            return True, False
        entry["first_used_at"] = _utc_now_iso()
        return True, True

    try:
        accepted = _mutate(apply, wait=False)
    except _Busy:
        # Someone is writing the file. The cached read accepted the token, as it would have a moment
        # earlier; the first use is recorded on a later request.
        return device_id
    except DeviceFileError:
        return None
    except OSError as e:
        # The token is valid; only the bookkeeping failed. It is tried again on the next request.
        logger.error("Could not record the first use of device %s (%s).", device_id, e.__class__.__name__)
        return device_id
    return device_id if accepted else None


def _reset_for_tests() -> None:
    """Forgets the cached state (the conftest removes the file itself)."""
    with _cache_lock:
        _cache["key"], _cache["data"] = None, None
