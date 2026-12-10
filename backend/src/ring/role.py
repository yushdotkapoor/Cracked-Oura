"""
The instance role of a data directory, and the server lock (design A5).

`<data_dir>/instance_role` holds the single word `live` or `scratch`. It is written once and never
changed by code. A missing file means "no marker"; so does a malformed one, which is logged once
until the marker changes (the decode loop reads it every tick).

The data directory is the one holding the database this process opened (`database.BASE_DIR`), so
the role, the lock and the database can never refer to different directories.
"""
import errno
import logging
import os
import stat
import tempfile
import threading
from pathlib import Path
from typing import List, Optional

logger = logging.getLogger("RingRole")

ROLES = ("live", "scratch")
MARKER_NAME = "instance_role"
LOCK_NAME = "server.lock"
_MAX_MARKER_BYTES = 64

# Lock files taken by this process, kept referenced so the lock lasts as long as the process even
# if a caller drops the returned object.
_held: List[object] = []

# The marker problem last logged, so a marker that stays bad is logged once, not on every read.
_problem_lock = threading.Lock()
_logged_problem: Optional[str] = None


class RoleError(RuntimeError):
    """The marker cannot be written: a different or unreadable role is already there."""


def _data_dir() -> Path:
    from .. import database  # late import: the data dir is resolved when the database module loads

    return Path(database.BASE_DIR)


def _marker_path() -> Path:
    return _data_dir() / MARKER_NAME


def read_role() -> Optional[str]:
    """
    "live", "scratch", or None when there is no valid marker. Reads the file on every call.

    The marker is valid when, after stripping ASCII whitespace, it is exactly one of the two words (case
    included). A file of more than 64 bytes is malformed even when stripping would leave a valid word.
    It is opened like devices.read_private opens ring_keys.json (no symbolic link, no waiting on a FIFO, only a
    regular file; final audit gap-g1-1: a FIFO froze the event loop), but with its own open, which reads at most
    65 bytes and leaves the mode alone. A problem is logged when it starts or changes, and a recovery once.
    """
    path = _marker_path()
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_CLOEXEC", 0)
    try:
        fd = os.open(path, flags)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise OSError(errno.EINVAL, "not a regular file")
            raw = os.read(fd, _MAX_MARKER_BYTES + 1)
        finally:
            os.close(fd)
    except FileNotFoundError:
        _note(None, None)
        return None
    except OSError as e:
        _note(f"could not be read ({e.__class__.__name__})", None)
        return None
    if len(raw) <= _MAX_MARKER_BYTES:
        word = raw.strip()  # ASCII whitespace only; the word itself is matched exactly, case included
        for role in ROLES:
            if word == role.encode("ascii"):
                _note(None, role)
                return role
    _note("is malformed", None)
    return None


def _note(problem: Optional[str], role: Optional[str]) -> None:
    """Logs the marker's problem only when it differs from the one last logged; a recovery is logged once."""
    global _logged_problem
    with _problem_lock:
        if problem == _logged_problem:
            return
        _logged_problem = problem
    if problem is not None:
        logger.warning("The instance role marker %s; treated as no marker.", problem)
    else:
        logger.info("The instance role marker is now %s.", role or "missing")


def _reset_for_tests() -> None:
    """Forgets the problem last logged (the conftest removes the marker itself)."""
    global _logged_problem
    with _problem_lock:
        _logged_problem = None


def write_role(role: str) -> None:
    """
    Writes the marker. Writing the role that is already set does nothing; any other existing marker,
    including a malformed one, raises RoleError and is left as it is.
    """
    if role not in ROLES:
        raise ValueError("role must be 'live' or 'scratch'")
    path = _marker_path()
    data = (role + "\n").encode("ascii")
    # A temp file of its own (unique name, O_EXCL), so concurrent writers never share one.
    fd, tmp_name = tempfile.mkstemp(dir=path.parent, prefix=f".{MARKER_NAME}.", suffix=".tmp")
    tmp = Path(tmp_name)
    try:
        try:
            if hasattr(os, "fchmod"):
                os.fchmod(fd, 0o600)
            os.write(fd, data)
            os.fsync(fd)
        finally:
            os.close(fd)
        try:
            os.link(tmp, path)  # atomic, and fails when the marker exists
        except FileExistsError:
            _refuse_unless_same(role)
            return
        except OSError:
            _create_exclusive(path, data, role)  # a file system without hard links
    finally:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass
    _fsync_dir(path.parent)


def _create_exclusive(path: Path, data: bytes, role: str) -> None:
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        _refuse_unless_same(role)
        return
    try:
        os.write(fd, data)
        os.fsync(fd)
    finally:
        os.close(fd)


def _refuse_unless_same(role: str) -> None:
    current = read_role()
    if current != role:
        shown = current if current is not None else "an unreadable marker"
        raise RoleError(f"This data directory already has the role {shown}; it is not changed.")


def _fsync_dir(path: Path) -> None:
    if os.name != "posix":
        return
    try:
        fd = os.open(path, os.O_RDONLY)
    except OSError:
        return
    try:
        os.fsync(fd)
    except OSError:
        pass
    finally:
        os.close(fd)


def take_server_lock() -> object:
    """
    Takes an exclusive lock on `<data_dir>/server.lock` for the life of the process and returns its
    handle. Raises SystemExit with a message when another process holds it, or when the lock cannot be
    taken at all.
    """
    directory = _data_dir()
    path = directory / LOCK_NAME
    try:
        fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    except OSError as e:
        raise SystemExit(f"Cannot open the server lock {path} ({e.__class__.__name__}).")
    handle = os.fdopen(fd, "r+b")
    try:
        _lock_exclusive(handle)
    except OSError as e:
        handle.close()
        if isinstance(e, BlockingIOError) or e.errno in (errno.EAGAIN, errno.EWOULDBLOCK, errno.EACCES):
            raise SystemExit(f"Another Cracked Oura server or tool is using the data directory {directory}. "
                             "Stop it first.")
        raise SystemExit(f"Cannot lock {path} ({e.__class__.__name__}).")
    _held.append(handle)
    return handle


def _lock_exclusive(handle) -> None:
    """Non-blocking exclusive lock; OSError when it is taken."""
    if os.name == "nt":
        import msvcrt

        msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
    else:
        import fcntl

        fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
