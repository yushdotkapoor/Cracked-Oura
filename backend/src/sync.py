"""
The import pipeline: an Oura export ZIP into the database (ingest_export), the kept copies of a failed import,
and the busy lock that lets one import run at a time (a second one fails fast with 409).

/api/ingest/zip and /api/ingest/retry (api/routes.py) are its callers; `cli import` and `cli import-retry` reach
it through them. (The Oura sign-in and export download that used to live here went with the web dashboard.)
"""
import hashlib
import json
import logging
import os
import re
import shutil
import threading
import time
from contextlib import contextmanager, suppress
from datetime import datetime
from pathlib import Path
from typing import Callable, Iterator, Optional

from .database import SessionLocal
from .datalock import data_write_lock
from .import_retry import (  # noqa: F401 - re-exported: the import-retry names stay reachable as sync.*
    IMPORT_RETRY_MAX_AGE_MS,
    IMPORT_RETRY_SUBDIR,
    IMPORT_STATE_FILE,
    _RETRY_COPY_RE,
    _import_retry_dir,
    _import_state,
    _import_state_path,
    _retry_copies,
    _verdict,
    import_retry_copies,
    import_retry_last_completed_ms,
    import_retry_status,
)
from .ingestion import OuraParser
from .ingestion.manager import InvalidExportError
from .paths import get_user_data_dir

logger = logging.getLogger("Sync")

UPLOADS_SUBDIR = "uploads"

BUSY_DETAIL = "An import is already running"


class SyncBusyError(RuntimeError):
    """Another import is already running."""


# --- Helpers ---


def private_dir(name: str) -> Path:
    """A subfolder of the data dir that only the current user can read (downloads, uploads)."""
    path = Path(get_user_data_dir()) / name
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    with suppress(OSError):
        os.chmod(path, 0o700)
    return path


def _clear_dir(path: Path) -> bool:
    """
    Deletes everything inside `path` (left-over downloads hold health data), logging and skipping what it
    cannot remove. True when nothing failed. Raises OSError only when `path` exists and cannot be listed.
    """
    if not path.exists():
        return True
    removed_all = True
    for entry in path.iterdir():
        try:
            if entry.is_dir() and not entry.is_symlink():
                shutil.rmtree(entry)
            else:
                entry.unlink()
        except OSError as e:
            logger.warning("Could not remove %s: %s", entry, e)
            removed_all = False
    return removed_all


# --- Retry copies of a failed import ---
#
# An import writes first and deletes last, so a failure never loses a reading that did not move. When
# the time-zone map changed between two imports a failed import can still leave readings missing until
# the same export is imported again, and after the membership ends that export cannot be fetched again.
# So `ingest_export` keeps a private copy of what it imports until an import completes.
#
# These functions, and those of import_retry.py (re-exported above), are the only code that reads the
# directory.

_PART_SUFFIX = ".part"

IMPORT_RETRY_MESSAGES = {
    "unknown": "No kept import has this hash.",
    "expired": "This copy was made more than 30 days ago and is not imported. Request a new export from Oura.",
    "older_than_last_import": "This copy was made before the last completed import ({time}). Importing it "
                              "would put older readings over newer ones. It is not imported.",
    "superseded": "A newer failed import is kept ({newest}). Retry that one.",
}


def _now_ms() -> int:
    """The server's clock in Unix milliseconds."""
    return time.time_ns() // 1_000_000


def _sha256_file(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def _write_import_state(last_completed_ms: int, removal_pending: bool) -> bool:
    """
    Writes import_state.json in one step (temporary file, fsync, replace, directory fsync; 0600). False, logged,
    on an error. A directory fsync that fails is ignored: the file is in place, only its durability is weaker.
    """
    path = _import_state_path()
    tmp = path.with_name(path.name + ".tmp")
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            os.fchmod(f.fileno(), 0o600)
            json.dump({"last_completed_ms": last_completed_ms, "removal_pending": removal_pending}, f)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    except OSError as e:
        logger.error("Could not write %s: %s", path.name, e)
        return False
    with suppress(OSError):  # final audit gap-g2-4: the rename itself survives a power cut
        dir_fd = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)
    return True


def import_retry_verdict(sha256: str, now_ms: int) -> Optional[str]:
    """
    Why the kept copy with this hash may not be imported again, or None when it may (it is the newest
    copy): "unknown", "expired", "older_than_last_import" or "superseded", the first that applies.
    Never deletes or changes a file.
    """
    if not isinstance(sha256, str) or not re.fullmatch(r"[0-9a-f]{64}", sha256):
        return "unknown"
    return _verdict(sha256, now_ms, _retry_copies(), import_retry_last_completed_ms())


def import_retry_message(verdict: str) -> str:
    """The owner-facing sentence for a refusal verdict."""
    last = import_retry_last_completed_ms()
    when = datetime.fromtimestamp(last / 1000).strftime("%Y-%m-%d %H:%M") if last is not None else "unknown"
    copies = _retry_copies()
    newest = copies[-1][1][:12] if copies else ""
    return IMPORT_RETRY_MESSAGES[verdict].format(time=when, newest=newest)


def import_retry_path(sha256: str) -> Optional[Path]:
    """The kept copy with this hash, or None."""
    return next((c[2] for c in _retry_copies() if c[1] == sha256), None)


def expire_import_retry(now_ms: int, keep: Optional[str] = None) -> None:
    """
    The expiry pass (amendment 17 D-1 points 3 and 4, amendment 19 D-1 rule 2). Removes every unfinished
    `.part` file and every copy made more than 30 days ago. While the last completed import's removal is
    pending it also tries once to remove every copy made before that import, and then records that removal
    is no longer pending, whatever the result: a copy it could not remove stays refused (older than the last
    import) and leaves after 30 days. `keep` (the file an import was asked to read) is never removed. When
    the directory cannot be listed nothing was tried, and nothing is recorded.

    Runs at service start and at the start of every import (with the data-write lock held, or before any
    import can run), and never raises: each error is logged and ignored.
    """
    try:
        _expire_import_retry(now_ms, keep)
    except Exception:  # noqa: BLE001 - the pass must never fail a service start or an import
        logger.exception("The expiry pass of the kept import copies failed")


def _expire_import_retry(now_ms: int, keep: Optional[str]) -> None:
    directory = _import_retry_dir()
    try:
        entries = list(directory.iterdir())
    except FileNotFoundError:
        entries = []
    except OSError as e:
        logger.warning("Could not list %s: %s", directory.name, e)
        return
    keep_real = os.path.realpath(keep) if keep else None
    last, pending = _import_state()
    old = {
        c[2].name for c in _retry_copies()
        if now_ms - c[0] > IMPORT_RETRY_MAX_AGE_MS or (pending and c[0] < last)
    }
    for entry in entries:
        if not (entry.name.endswith(_PART_SUFFIX) or entry.name in old):
            continue
        if keep_real is not None and os.path.realpath(entry) == keep_real:
            continue
        try:
            entry.unlink()
        except OSError as e:
            logger.warning("Could not remove %s: %s", entry.name, e)
    if pending:  # each such copy was tried once
        _write_import_state(last, False)


def _keep_retry_copy(zip_path: str, sha256: str, now_ms: int) -> bool:
    """
    Copies the zip to import_retry/<sha256>.zip (0600) unless that copy exists; True when it made the copy.
    Always a copy, never a hard link: a link would share the source's modification time and mode. The copy's
    modification time is the server's clock now; it is what "when the copy was made" means. An existing copy
    is not touched.
    """
    directory = private_dir(IMPORT_RETRY_SUBDIR)
    target = directory / f"{sha256}.zip"
    if os.path.lexists(target):
        return False
    part = directory / f"{sha256}.zip{_PART_SUFFIX}"
    fd = os.open(part, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as out:
        os.fchmod(out.fileno(), 0o600)
        with open(zip_path, "rb") as src:
            shutil.copyfileobj(src, out, 1 << 20)
        out.flush()
        os.fsync(out.fileno())
    os.utime(part, ns=(now_ms * 1_000_000, now_ms * 1_000_000))
    os.rename(part, target)
    logger.info("Kept a retry copy of %s as %s", os.path.basename(str(zip_path)), target)
    return True


def _import_completed(now_ms: int) -> None:
    """
    A completed import holds the full history (amendment 17 D-1 point 2): the time is recorded with
    "removal_pending" true, every kept copy goes (each error logged and ignored), and when all went the time
    is recorded again with "removal_pending" false. A copy left behind by an error or a killed process is
    older than the recorded time: it is refused, and the next expiry pass tries once to remove it.

    When the first write fails no copy is removed: without the recorded time an older copy left behind by a
    failed removal would be the one advised. The import's own copy stays the newest, the one advised, and
    retrying it repeats what was just imported.

    Known limits of that rule (accepted, as amendment 17's known limit 3): the import's own copy is the
    newest only when the import read the newest kept copy or made a copy. (a) An import that read an older
    kept copy while a newer one is kept, and (b) an import with keep_on_failure=False while an older copy is
    kept, leave that other copy advised when the first write fails: retrying it imports that export over
    this one.

    Known limit (amendment 15): any completed import removes every kept copy, also an import of an older export
    the owner uploads by hand after a newer one failed. The newer readings then come back only with the next sync
    from Oura, so only while the membership lasts; without it the owner must import the newer export again.
    """
    if not _write_import_state(now_ms, True):
        return
    try:
        removed_all = _clear_dir(_import_retry_dir())  # logs and skips an entry it cannot remove
    except OSError as e:  # the directory itself cannot be listed: the import is still complete
        logger.warning("Could not remove the kept import copies: %s", e)
        removed_all = False
    if removed_all:
        _write_import_state(now_ms, False)


def _inside_retry_dir(zip_path: str) -> bool:
    """True when the file lies in import_retry/: a kept copy being imported again."""
    directory = os.path.realpath(_import_retry_dir())
    real = os.path.realpath(zip_path)
    return real != directory and os.path.commonpath([directory, real]) == directory


def ingest_export(zip_path: str, work_dir: Optional[str] = None, keep_on_failure: bool = True) -> None:
    """
    Parses an Oura export ZIP into the database using its own session.
    Blocking (pandas + SQLite): call it via asyncio.to_thread / run_in_threadpool, never on the event
    loop: its whole body holds the data-write lock, so a ring decode chunk never runs inside an import.
    Raises ingestion.InvalidExportError for files that are not an Oura export.

    With `keep_on_failure` a private copy of the zip is placed in import_retry/ before anything is parsed,
    so a failure, or a killed process, leaves the export available for another try; a file that lies in
    import_retry/ (a kept copy) gets no copy (amendment 19 D-1 rule 1). A completed import removes every kept
    copy; a file that is not an export removes the copy only when this call made it; any other failure removes
    nothing.
    """
    with data_write_lock:
        expire_import_retry(_now_ms(), keep=str(zip_path))
        sha256 = _sha256_file(str(zip_path))
        made_copy = False
        if keep_on_failure and not _inside_retry_dir(str(zip_path)):
            try:
                made_copy = _keep_retry_copy(str(zip_path), sha256, _now_ms())
            except OSError as e:
                # Without the copy a failed import could not be repeated: import nothing instead.
                raise RuntimeError(f"Could not keep a retry copy of the export; nothing was imported: {e}") from e
        db = SessionLocal()
        try:
            OuraParser(db).parse_zip(str(zip_path), work_dir=work_dir)
        except InvalidExportError:
            # Only a copy this call made goes (amendment 17 D-1 rule 1, amendment 19 D-1): an upload that is not
            # an export leaves no copy, and a copy kept before (a kept copy retried, or the same bytes uploaded
            # again) stays. Removing that one could leave an older copy advised, one that would put older
            # readings over those of an import whose state was never written.
            if made_copy:
                with suppress(OSError):
                    (_import_retry_dir() / f"{sha256}.zip").unlink()
            raise
        finally:
            db.close()
        _import_completed(_now_ms())


# --- Service ---


class SyncService:
    """The busy lock that keeps imports one at a time, and the import it runs (`ingest`, replaceable in tests)."""

    def __init__(self, ingest: Callable[[str, Optional[str]], None] = ingest_export):
        self.ingest = ingest
        # A threading.Lock (not asyncio.Lock): we never wait for it, it is only try-acquired,
        # and it may be released from whichever event loop / thread finishes the work.
        self._busy = threading.Lock()

    @property
    def busy(self) -> bool:
        return self._busy.locked()

    def _acquire(self) -> None:
        if not self._busy.acquire(blocking=False):
            raise SyncBusyError(BUSY_DETAIL)

    def _release(self) -> None:
        with suppress(RuntimeError):
            self._busy.release()

    @contextmanager
    def exclusive(self) -> Iterator[None]:
        """Holds the busy lock for an import (an upload or a retry)."""
        self._acquire()
        try:
            yield
        finally:
            self._release()

    def recover_after_restart(self) -> None:
        """Service start: unfinished and expired retry copies of failed imports go."""
        expire_import_retry(_now_ms())


sync_service = SyncService()
