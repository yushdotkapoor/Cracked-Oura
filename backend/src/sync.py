"""
Oura sync service: the single owner of the automation flows, their state machine and the scheduler.

Flows (only one runs at a time; a busy lock makes concurrent requests fail fast with 409):
- sync:     log in -> request a new export -> wait -> download -> ingest
- download: log in -> download the latest existing export -> ingest
- login:    log in only (verifies the account / refreshes the saved session)

When Oura asks for an emailed login code the flow stops in `otp_required` with `pending_action`
set and keeps the browser open; `submit_otp` enters the code and resumes the pending flow.
State and outcome are persisted in the config file; `busy` is in-memory.
"""
import asyncio
import hashlib
import json
import logging
import os
import re
import shutil
import stat
import threading
import time
from contextlib import contextmanager, suppress
from datetime import datetime, time as dtime, timedelta
from pathlib import Path
from typing import Any, Callable, Dict, Iterator, Optional, Tuple

from .config import SYNC_STATES, ConfigManager, config_manager
from .database import SessionLocal
from .datalock import data_write_lock
from .ingestion import OuraParser
from .ingestion.manager import InvalidExportError
from .paths import get_user_data_dir

logger = logging.getLogger("Sync")

ACTIVE_STATES = frozenset(
    {"preparing", "logging_in", "requesting_export", "waiting_for_export", "downloading", "ingesting"}
)
# States the automator may report through its progress callback.
PROGRESS_STATES = frozenset(
    {"preparing", "logging_in", "otp_required", "requesting_export", "waiting_for_export", "downloading"}
)
RESUMABLE_ACTIONS = ("sync", "download")

SCHEDULER_INTERVAL_SECONDS = 30
# Oura says an export can take up to 10 days to prepare. When the in-browser wait runs out, the
# scheduler checks for the finished export this often, and gives up (so the next sync requests a
# new one) after 11 days. Oura signs you out after about 30 idle minutes (a 1-hour gap needed a
# new emailed code), so checks must stay well under that to keep the saved login alive.
EXPORT_FOLLOWUP_INTERVAL = timedelta(minutes=20)
EXPORT_FOLLOWUP_MAX_AGE = timedelta(days=11)
# An emailed login code nobody enters must not stall syncing for days: after this long the
# scheduler closes the waiting login and asks for a new code later, backing off so an
# unattended server sends at most a few code emails a day.
OTP_ANSWER_WINDOW = timedelta(minutes=30)
LOGIN_RETRY_BACKOFF = (timedelta(hours=3), timedelta(hours=6), timedelta(hours=12))
_FOLLOWUP_MINUTES = int(EXPORT_FOLLOWUP_INTERVAL.total_seconds() // 60)
DOWNLOADS_SUBDIR = "downloads"
UPLOADS_SUBDIR = "uploads"

BUSY_DETAIL = "A sync is already running"
NO_PENDING_LOGIN_DETAIL = "No Oura login is waiting for a code"

_START_MESSAGES = {
    "sync": "Starting the sync...",
    "download": "Starting the download of your latest export...",
}
_NO_FILE_MESSAGES = {
    "sync": "Oura did not provide an export to download (timed out or the download button was missing).",
    "download": "No existing export was found to download. Run a full sync to request a new one.",
}
_PROGRESS_DEFAULT_MESSAGES = {
    "preparing": "Starting the browser...",
    "logging_in": "Logging in to Oura...",
    "otp_required": "Oura sent a login code. Enter it to continue.",
    "requesting_export": "Requesting a new data export from Oura...",
    "waiting_for_export": "Waiting for Oura to prepare the export (this can take a while)...",
    "downloading": "Downloading the export...",
}

_EMAIL_RE = re.compile(r"([A-Za-z0-9._%+-])[A-Za-z0-9._%+-]*@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)")
_SCHEDULE_RE = re.compile(r"([01]?\d|2[0-3]):([0-5]\d)")


class SyncBusyError(RuntimeError):
    """Another sync, login or import is already running."""


class SyncConflictError(RuntimeError):
    """The request does not fit the current state (e.g. a code was sent but no login is waiting)."""


class SyncError(RuntimeError):
    """A flow failed with a user-facing reason."""


# --- Helpers ---


def mask_email(email: Optional[str]) -> str:
    """j***@example.com"""
    if not email or "@" not in email:
        return email or ""
    local, _, domain = email.partition("@")
    return f"{local[:1]}***@{domain}"


def redact(text: str) -> str:
    """Masks any email addresses in a message before it is stored or logged."""
    return _EMAIL_RE.sub(lambda m: f"{m.group(1)}***@{m.group(2)}", text or "")


def describe_error(exc: BaseException, limit: int = 300) -> str:
    """First line of an exception message (Playwright appends long call logs), redacted and truncated."""
    text = str(exc).strip()
    first_line = text.splitlines()[0].strip() if text else ""
    message = redact(first_line or exc.__class__.__name__)
    return message if len(message) <= limit else message[: limit - 3] + "..."


def now_iso() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


def _local_now() -> datetime:
    return datetime.now()


def _parse_local(value: Any) -> Optional[datetime]:
    """A stored timestamp as a naive local datetime (stored values may carry an offset)."""
    if not value:
        return None
    try:
        dt = datetime.fromisoformat(str(value))
    except ValueError:
        return None
    return dt.astimezone().replace(tzinfo=None) if dt.tzinfo else dt


def _aware_iso(value: Any) -> Optional[str]:
    """A stored local timestamp as ISO-8601 with this machine's UTC offset (for the UI)."""
    dt = _parse_local(value)
    return dt.astimezone().isoformat(timespec="seconds") if dt else None


def _clock(when: datetime, now: datetime) -> str:
    """'14:30', or 'tomorrow 09:30' / 'Tue 09:30' when it isn't today."""
    if when.date() == now.date():
        return f"{when:%H:%M}"
    if when.date() == now.date() + timedelta(days=1):
        return f"tomorrow {when:%H:%M}"
    return f"{when:%a %H:%M}"


def parse_schedule_time(value: Any) -> Optional[dtime]:
    match = _SCHEDULE_RE.fullmatch(str(value or "").strip())
    if not match:
        return None
    return dtime(int(match.group(1)), int(match.group(2)))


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
# These functions are the only code that reads the directory.

IMPORT_RETRY_SUBDIR = "import_retry"
IMPORT_STATE_FILE = "import_state.json"
IMPORT_RETRY_MAX_AGE_MS = 30 * 24 * 3600 * 1000
_RETRY_COPY_RE = re.compile(r"^([0-9a-f]{64})\.zip$")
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


def _import_retry_dir() -> Path:
    return Path(get_user_data_dir()) / IMPORT_RETRY_SUBDIR


def _import_state_path() -> Path:
    return Path(get_user_data_dir()) / IMPORT_STATE_FILE


def _sha256_file(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def _retry_copies() -> list:
    """(made_at_ms, sha256, path, size) of every kept copy, oldest first. A copy's age is its mtime, nothing else."""
    out = []
    try:
        entries = list(_import_retry_dir().iterdir())
    except OSError:
        return out
    for entry in entries:
        match = _RETRY_COPY_RE.match(entry.name)
        if not match:
            continue
        try:
            st = entry.lstat()
        except OSError:
            continue
        if not stat.S_ISREG(st.st_mode):
            continue
        out.append((st.st_mtime_ns // 1_000_000, match.group(1), entry, st.st_size))
    return sorted(out, key=lambda c: (c[0], c[1]))


def _import_state() -> Tuple[Optional[int], bool]:
    """
    (last_completed_ms, removal_pending) of import_state.json: (None, False) when the file is absent or
    unreadable. A missing or non-boolean "removal_pending" reads as false (amendment 17 D-1 point 2).
    """
    try:
        with open(_import_state_path(), "r", encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError, RecursionError):  # RecursionError: a hand-written, deeply nested file
        return None, False
    if not isinstance(data, dict):
        return None, False
    value = data.get("last_completed_ms")
    last = value if isinstance(value, int) and not isinstance(value, bool) else None
    return last, last is not None and data.get("removal_pending") is True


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


def import_retry_last_completed_ms() -> Optional[int]:
    """When the last import completed, or None when none is recorded (the file is absent or unreadable)."""
    return _import_state()[0]


def _verdict(sha256: str, now_ms: int, copies: list, last_completed_ms: Optional[int]) -> Optional[str]:
    made_at = next((c[0] for c in copies if c[1] == sha256), None)
    if made_at is None:
        return "unknown"
    if now_ms - made_at > IMPORT_RETRY_MAX_AGE_MS:
        return "expired"
    if last_completed_ms is not None and made_at < last_completed_ms:
        return "older_than_last_import"
    if copies[-1][1] != sha256:  # sorted by (made at, hash): exactly one copy is the newest
        return "superseded"
    return None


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


def import_retry_copies(now_ms: int) -> list:
    """Every kept copy, oldest first: {"sha256", "size", "made_at_ms", "verdict": str or None}."""
    copies, last = _retry_copies(), import_retry_last_completed_ms()
    return [
        {"sha256": sha, "size": size, "made_at_ms": made_at, "verdict": _verdict(sha, now_ms, copies, last)}
        for made_at, sha, _path, size in copies
    ]


def import_retry_path(sha256: str) -> Optional[Path]:
    """The kept copy with this hash, or None."""
    return next((c[2] for c in _retry_copies() if c[1] == sha256), None)


def import_retry_status(now_ms: int) -> dict:
    """
    The "import_retry" object of the server status: how many copies are kept, the age of the oldest, the
    hash of the one copy that may be retried (None when no copy may be), and the age of the newest copy
    (None when none is kept; amendment 16 Z S): the age of the retryable copy whenever there is one.
    """
    copies = import_retry_copies(now_ms)
    return {
        "count": len(copies),
        "oldest_age_s": max(0, (now_ms - copies[0]["made_at_ms"]) // 1000) if copies else None,
        "retryable_sha256": next((c["sha256"] for c in copies if c["verdict"] is None), None),
        "retryable_age_s": max(0, (now_ms - copies[-1]["made_at_ms"]) // 1000) if copies else None,
    }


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
    def __init__(
        self,
        automator: Any,
        config: ConfigManager = config_manager,
        ingest: Callable[[str, Optional[str]], None] = ingest_export,
    ):
        self.automator = automator
        self.config = config
        self.ingest = ingest
        # A threading.Lock (not asyncio.Lock): we never wait for it, it is only try-acquired,
        # and it may be released from whichever event loop / thread finishes the flow.
        self._busy = threading.Lock()
        self._task: Optional[asyncio.Task] = None
        self._attach_progress_callback()

    # --- State ---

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
        """Holds the busy lock for work that must not overlap a sync (e.g. a manual ZIP import)."""
        self._acquire()
        try:
            yield
        finally:
            self._release()

    def _set_state(self, state: str, message: str, **fields: Any) -> None:
        self.config.set_state(state, redact(message), **fields)

    def status(self) -> Dict[str, Any]:
        """The status payload shared by every automation endpoint (never includes secrets)."""
        cfg = self.config.get_config()
        state = cfg.get("state") if cfg.get("state") in SYNC_STATES else "idle"
        return {
            "state": state,
            "message": cfg.get("message") or "",
            "busy": self.busy,
            "pending_action": cfg.get("pending_action"),
            "last_run": cfg.get("last_run"),
            "next_run": self.next_run(cfg),
            "last_error": cfg.get("last_error"),
            "email": cfg.get("email") or "",
            "schedule_time": cfg.get("schedule_time") or "11:00",
            "is_active": bool(cfg.get("is_active", True)),
            "headless": bool(cfg.get("headless", True)),
            "otp_requested_at": _aware_iso(cfg.get("otp_requested_at")) if state == "otp_required" else None,
            # Set after a code went unanswered: "Send a new code" resumes this flow, and the
            # scheduler asks again by itself at login_retry_at (if the flow is an automatic one).
            "login_retry_action": cfg.get("login_retry_action") if state != "otp_required" else None,
            "login_retry_at": _aware_iso(cfg.get("login_retry_after")),
        }

    @staticmethod
    def next_run(cfg: Dict[str, Any], now: Optional[datetime] = None) -> Optional[str]:
        """When the scheduler will next start a sync (None if scheduling is off or no email is set)."""
        scheduled = parse_schedule_time(cfg.get("schedule_time"))
        if not cfg.get("is_active", True) or not cfg.get("email") or scheduled is None:
            return None
        now = now or datetime.now()
        today_run = datetime.combine(now.date(), scheduled)
        if cfg.get("last_scheduled_date") == now.date().isoformat():
            next_dt = today_run + timedelta(days=1)
        elif today_run >= now:
            next_dt = today_run
        else:
            # Due today but not started yet: the scheduler picks it up on its next check.
            next_dt = now.replace(second=0, microsecond=0)
        return next_dt.astimezone().isoformat(timespec="seconds")

    def update_settings(self, **settings: Any) -> Dict[str, Any]:
        """Partial update of email / schedule_time / is_active / headless (None = unchanged)."""
        self.config.update_config(**settings)
        return self.status()

    def recover_after_restart(self) -> None:
        """A process restart loses the browser and any running flow; don't report them as live."""
        cfg = self.config.get_config()
        state = cfg.get("state")
        if state in ACTIVE_STATES:
            self._set_state("idle", "The previous sync was interrupted because the app stopped.", pending_action=None)
        elif state == "otp_required":
            self._set_state(
                "idle",
                "The pending Oura login expired when the app restarted.",
                pending_action=None,
                otp_requested_at=None,
                login_retry_action=cfg.get("pending_action"),
            )
        elif state not in SYNC_STATES:
            self._set_state("idle", "", pending_action=None)
        # Service start: unfinished and expired retry copies of failed imports go.
        expire_import_retry(_now_ms())

    # --- Automator plumbing ---

    def _attach_progress_callback(self) -> None:
        with suppress(AttributeError):
            self.automator.progress_callback = self._on_progress

    def _on_progress(self, state: str, message: str) -> None:
        """automator.progress_callback: mirrors automation progress into the persisted state."""
        if not self.busy:
            return  # Not inside one of our flows; don't let stray updates fake activity.
        if state not in PROGRESS_STATES:
            logger.debug("Ignoring unknown progress state %r", state)
            return
        self._set_state(state, message or _PROGRESS_DEFAULT_MESSAGES[state])

    def _automator_ready(self) -> bool:
        return bool(getattr(self.automator, "_is_initialized", False))

    async def _close_browser(self) -> None:
        try:
            await self.automator.cleanup()
        except Exception as e:
            logger.warning("Closing the automation browser failed: %s", describe_error(e))

    def _enter_otp_required(self, action: str) -> None:
        email = mask_email(self.config.get_config().get("email"))
        self._set_state(
            "otp_required",
            f"Oura emailed a login code to {email}. Enter it to continue.",
            pending_action=action,
            otp_requested_at=_local_now().isoformat(timespec="seconds"),
            login_retry_action=None,
        )

    def _login_succeeded(self) -> None:
        """Clears the unanswered-code backoff once Oura has accepted a login."""
        cfg = self.config.get_config()
        if cfg.get("otp_unanswered") or cfg.get("login_retry_after") or cfg.get("login_retry_action"):
            self.config.set_fields(
                otp_unanswered=0, login_retry_after=None, login_retry_action=None, otp_requested_at=None
            )

    async def _ensure_logged_in(self, action: str) -> bool:
        """Logs in (reusing the saved session). False means we stopped in otp_required."""
        cfg = self.config.get_config()
        email = (cfg.get("email") or "").strip()
        if not email:
            raise SyncError("Add your Oura account email in Settings first.")

        self._attach_progress_callback()
        if not self._automator_ready():
            self._set_state("preparing", "Starting the browser...")
            await self.automator.initialize(headless=bool(cfg.get("headless", True)))
        self.automator.email = email

        self._set_state("logging_in", f"Checking the Oura login for {mask_email(email)}...")
        result = await self.automator.login()
        if isinstance(result, dict):
            status = result.get("status")
            if status == "otp_required":
                self._enter_otp_required(action)
                return False
            if status not in (None, "success"):
                raise SyncError(result.get("message") or "Oura login failed.")
        self._login_succeeded()
        return True

    # --- Flows ---

    def _spawn(self, flow) -> None:
        """Runs `flow` in the background; the busy lock (already held) is released when it ends."""

        async def runner():
            try:
                await flow
            finally:
                self._release()

        self._task = asyncio.get_running_loop().create_task(runner(), name="oura-sync")

    async def wait(self) -> None:
        """Waits for the current background flow, if any (used by tests and shutdown)."""
        task = self._task
        if task is not None and not task.done():
            with suppress(asyncio.CancelledError):
                await task

    async def start_sync(self) -> Dict[str, Any]:
        """Starts the full flow in the background. Raises SyncBusyError if something is running."""
        return await self._start("sync")

    async def start_download(self) -> Dict[str, Any]:
        """Downloads + ingests the latest existing export in the background."""
        return await self._start("download")

    async def _start(self, action: str, followup: bool = False) -> Dict[str, Any]:
        self._acquire()
        try:
            self._begin(action, followup)
        except BaseException:
            self._release()
            raise
        return self.status()

    def _begin(self, action: str, followup: bool = False) -> None:
        """Starts `action` in the background; the caller holds the busy lock."""
        fields: Dict[str, Any] = {"pending_action": None, "login_retry_action": None}
        if action == "sync":
            # A new export request supersedes one we were still waiting for, and any sync
            # (manual or scheduled) counts as today's: the scheduler won't start another.
            fields.update(
                export_pending_since=None,
                export_last_check=None,
                last_scheduled_date=_local_now().date().isoformat(),
            )
        message = "Checking whether Oura has finished your export..." if followup else _START_MESSAGES[action]
        self._set_state("preparing", message, **fields)
        self._spawn(self._run_flow(action, followup=followup))

    async def send_new_code(self) -> Dict[str, Any]:
        """
        Asks Oura for a fresh login code (closing any login still waiting on an old one) and
        resumes the flow the code is for: the pending one, or the one whose code went unanswered.
        Raises SyncBusyError, or SyncConflictError when no login is waiting.
        """
        self._acquire()
        try:
            cfg = self.config.get_config()
            if cfg.get("state") == "otp_required":
                action = cfg.get("pending_action") or "login"
            elif cfg.get("login_retry_action"):
                action = cfg["login_retry_action"]
            else:
                raise SyncConflictError(NO_PENDING_LOGIN_DETAIL)
            await self._close_browser()  # a fresh browser makes Oura email a fresh code
            if action in RESUMABLE_ACTIONS:
                followup = action == "download" and bool(cfg.get("export_pending_since"))
                self._begin(action, followup)
            else:
                self._set_state(
                    "preparing", "Asking Oura for a new login code...", pending_action=None, login_retry_action=None
                )
                self._spawn(self._run_login())
        except BaseException:
            self._release()
            raise
        return self.status()

    async def _run_login(self) -> None:
        """Background login: ends in completed, otp_required (pending 'login') or error."""
        try:
            if await self._ensure_logged_in("login"):
                email_now = mask_email(self.config.get_config().get("email"))
                self._set_state("completed", f"Logged in to Oura as {email_now}.", last_error=None, pending_action=None)
                await self._close_browser()
        except Exception as e:
            reason = describe_error(e)
            logger.error("Oura login failed: %s", reason)
            self._set_state("error", f"Login failed: {reason}", last_error=reason, pending_action=None)
            await self._close_browser()

    async def _run_flow(self, action: str, followup: bool = False) -> None:
        # A browser left open in otp_required is reused: the automator keeps waiting for the
        # code it already requested instead of sending (and invalidating it with) a new one.
        try:
            downloads = private_dir(DOWNLOADS_SUBDIR)
            _clear_dir(downloads)

            if not await self._ensure_logged_in(action):
                return  # keep the browser open for submit_otp

            if action == "sync":
                self._set_state("requesting_export", _PROGRESS_DEFAULT_MESSAGES["requesting_export"])
                result = await self.automator.request_new_export_and_download(str(downloads))
            else:
                self._set_state("downloading", "Downloading your latest Oura export...")
                result = await self.automator.download_existing_export(str(downloads))

            if isinstance(result, dict):
                if result.get("status") == "otp_required":
                    self._enter_otp_required(action)
                    return
                raise SyncError(result.get("message") or "The Oura automation reported an error.")
            if not result:
                if action == "sync" and getattr(self.automator, "export_wait_timed_out", False):
                    stamp = _local_now().isoformat(timespec="seconds")
                    self._set_state(
                        "idle",
                        "Oura is still preparing your export (this can take days). "
                        f"Cracked Oura will check for it every {_FOLLOWUP_MINUTES} minutes and import it "
                        "when it's ready.",
                        export_pending_since=stamp,
                        export_last_check=stamp,
                        last_error=None,
                        pending_action=None,
                    )
                    logger.info("Export not ready yet; the scheduler will check back for it.")
                    await self._close_browser()
                    return
                if followup:
                    self._set_state(
                        "idle",
                        f"Oura is still preparing your export (last checked {_local_now():%H:%M}). "
                        f"Cracked Oura will keep checking every {_FOLLOWUP_MINUTES} minutes.",
                        pending_action=None,
                    )
                    await self._close_browser()
                    return
                raise SyncError(_NO_FILE_MESSAGES[action])

            self._set_state("ingesting", "Importing the export into your local database...")
            await asyncio.to_thread(self.ingest, str(result), str(downloads))
            _clear_dir(downloads)

            fields: Dict[str, Any] = {}
            if followup:
                # Fresh data just arrived: don't let today's scheduled sync request another export.
                fields["last_scheduled_date"] = _local_now().date().isoformat()
            self._set_state(
                "completed",
                "Sync complete. Your data is up to date.",
                last_run=now_iso(),
                last_error=None,
                pending_action=None,
                export_pending_since=None,
                export_last_check=None,
                **fields,
            )
            await self._close_browser()
        except asyncio.CancelledError:
            self._set_state("idle", "The sync was stopped.", pending_action=None)
            await self._close_browser()
            raise
        except Exception as e:
            reason = describe_error(e)
            logger.error("Sync flow '%s' failed: %s", action, reason)
            if followup:
                # Keep waiting for the pending export; the next check may well succeed.
                self._set_state(
                    "idle",
                    f"Couldn't check for your Oura export ({reason}). Trying again in {_FOLLOWUP_MINUTES} minutes.",
                    pending_action=None,
                )
            else:
                self._set_state("error", f"Sync failed: {reason}", last_error=reason, pending_action=None)
            await self._close_browser()

    async def login(self, email: Optional[str] = None) -> Dict[str, Any]:
        """Runs the login in the request; ends in completed, otp_required (pending 'login') or error."""
        self._acquire()
        try:
            if email is not None:
                self.config.update_config(email=email)
            self._set_state("preparing", "Starting the Oura login...", pending_action=None)
            if await self._ensure_logged_in("login"):
                email_now = mask_email(self.config.get_config().get("email"))
                self._set_state(
                    "completed", f"Logged in to Oura as {email_now}.", last_error=None, pending_action=None
                )
                await self._close_browser()
        except Exception as e:
            reason = describe_error(e)
            logger.error("Oura login failed: %s", reason)
            self._set_state("error", f"Login failed: {reason}", last_error=reason, pending_action=None)
            await self._close_browser()
        finally:
            self._release()
        return self.status()

    async def submit_otp(self, otp: str, resume: Optional[str] = None) -> Dict[str, Any]:
        """
        Enters the emailed code into the waiting login. `resume` is "sync", "download" or "none";
        by default the flow that asked for the code (`pending_action`) resumes in the background.
        Raises SyncBusyError / SyncConflictError (no login waiting).
        """
        self._acquire()
        handed_off = False
        try:
            cfg = self.config.get_config()
            if cfg.get("state") != "otp_required":
                raise SyncConflictError(NO_PENDING_LOGIN_DETAIL)
            action = resume if resume is not None else cfg.get("pending_action")
            handed_off = await self._submit_otp_locked(otp, action if action in RESUMABLE_ACTIONS else None)
        finally:
            if not handed_off:
                self._release()
        return self.status()

    async def _submit_otp_locked(self, otp: str, resume_action: Optional[str]) -> bool:
        """Returns True if a resumed flow now owns the busy lock."""
        if not self._automator_ready():
            reason = "The Oura login session expired. Start again to get a new code."
            self._set_state("error", reason, last_error=reason, pending_action=None)
            return False

        self._set_state("logging_in", "Checking the login code...")
        try:
            result = await self.automator.submit_otp(otp)
        except Exception as e:
            result = {"status": "error", "message": describe_error(e)}

        if not isinstance(result, dict) or result.get("status") != "success":
            reason = (result or {}).get("message") if isinstance(result, dict) else None
            reason = redact(str(reason or "The code was not accepted."))
            if self._automator_ready():
                # Keep waiting so the user can retry; pending_action is unchanged.
                self._set_state("otp_required", f"{reason} Check the code and try again.")
            else:
                self._set_state("error", f"Login failed: {reason}", last_error=reason, pending_action=None)
            return False

        self._login_succeeded()
        if resume_action:
            self._set_state(
                "preparing", f"Code accepted. Resuming the {resume_action}...", pending_action=None
            )
            pending_export = bool(self.config.get_config().get("export_pending_since"))
            followup = resume_action == "download" and pending_export
            self._spawn(self._run_flow(resume_action, followup=followup))
            return True

        self._set_state("completed", "Logged in to Oura.", last_error=None, pending_action=None)
        await self._close_browser()
        return False

    async def clear_session(self) -> Dict[str, Any]:
        """Deletes the saved Oura browser session. Raises SyncBusyError while a flow runs."""
        self._acquire()
        try:
            removed = await self.automator.clear_session()
            message = (
                "Oura session cleared. You will need to log in again."
                if removed
                else "There was no saved Oura session to clear."
            )
            self._set_state("idle", message, pending_action=None)
        except Exception as e:
            reason = describe_error(e)
            self._set_state(
                "error", f"Could not clear the Oura session: {reason}", last_error=reason, pending_action=None
            )
        finally:
            self._release()
        return self.status()

    # --- Scheduler ---

    async def scheduler_tick(self, now: Optional[datetime] = None) -> bool:
        """
        Starts the daily sync once per calendar day, at the first check at/after `schedule_time`
        (so a missed minute or an app that was closed at that time still syncs that day).
        Never starts a flow while a login code is pending (a new login would invalidate the
        emailed code), but gives up on a code left unanswered too long; after that it waits
        until `login_retry_after` before asking for another. Returns True if a flow was started.
        """
        now = now or datetime.now()
        cfg = self.config.get_config()
        if cfg.get("state") == "otp_required":
            if not self.busy:
                await self._expire_unanswered_code(cfg, now)
            return False
        if not cfg.get("is_active", True) or not cfg.get("email"):
            return False
        if self.busy:
            return False
        retry_after = _parse_local(cfg.get("login_retry_after"))
        if retry_after is not None and now < retry_after:
            return False  # backing off after an unanswered code
        if cfg.get("export_pending_since"):
            # Waiting for an export Oura is still preparing: check for it instead of requesting
            # a new one (which would restart Oura's processing).
            return await self._export_followup_tick(now, cfg)
        scheduled = parse_schedule_time(cfg.get("schedule_time"))
        today = now.date().isoformat()
        if scheduled is None or cfg.get("last_scheduled_date") == today:
            return False
        if now < datetime.combine(now.date(), scheduled):
            return False
        try:
            await self.start_sync()
        except SyncBusyError:
            return False
        self.config.update_config(last_scheduled_date=today)
        logger.info("Scheduler: started the daily sync.")
        return True

    async def _expire_unanswered_code(self, cfg: Dict[str, Any], now: datetime) -> None:
        """
        Gives up on a login code nobody entered within OTP_ANSWER_WINDOW: closes the waiting
        login and, for an automatic flow (a sync, or a check for a pending export), lets the
        scheduler ask for a new code after a backoff (3 h, 6 h, then every 12 h).
        """
        requested = _parse_local(cfg.get("otp_requested_at"))
        if requested is not None and now - requested < OTP_ANSWER_WINDOW:
            return
        try:
            self._acquire()
        except SyncBusyError:
            return
        try:
            action = cfg.get("pending_action")
            count = int(cfg.get("otp_unanswered") or 0) + 1
            fields: Dict[str, Any] = {
                "pending_action": None,
                "otp_requested_at": None,
                "otp_unanswered": count,
                "login_retry_action": action,
                "login_retry_after": None,
            }
            automatic = action == "sync" or (action == "download" and cfg.get("export_pending_since"))
            if automatic:
                retry_at = now + LOGIN_RETRY_BACKOFF[min(count, len(LOGIN_RETRY_BACKOFF)) - 1]
                fields["login_retry_after"] = retry_at.isoformat(timespec="seconds")
                if action == "sync":
                    fields["last_scheduled_date"] = None  # so the scheduler retries the sync
                message = (
                    "Oura's login code wasn't entered in time. Cracked Oura will ask for a new one "
                    f"at {_clock(retry_at, now)}, or tap Send a new code."
                )
            else:
                message = "Oura's login code wasn't entered in time. Tap Send a new code to try again."
            logger.info("Login code went unanswered (%d in a row); closing the waiting login.", count)
            await self._close_browser()
            self._set_state("idle", message, **fields)
        finally:
            self._release()

    async def _export_followup_tick(self, now: datetime, cfg: Dict[str, Any]) -> bool:
        pending = _parse_local(cfg.get("export_pending_since"))
        if pending is None or now - pending > EXPORT_FOLLOWUP_MAX_AGE:
            reason = (
                f"Oura didn't finish the export within {EXPORT_FOLLOWUP_MAX_AGE.days} days. "
                "Run the sync again to request a new one."
            )
            self.config.set_state(
                "error", reason, last_error=reason, export_pending_since=None, export_last_check=None
            )
            return False
        last_check = _parse_local(cfg.get("export_last_check"))
        if last_check is not None and now - last_check < EXPORT_FOLLOWUP_INTERVAL:
            return False
        self.config.update_config(export_last_check=now.isoformat(timespec="seconds"))
        try:
            await self._start("download", followup=True)
        except SyncBusyError:
            return False
        logger.info("Scheduler: checking whether the pending Oura export is ready.")
        return True

    async def run_scheduler(self, interval: float = SCHEDULER_INTERVAL_SECONDS) -> None:
        logger.info("Sync scheduler started.")
        while True:
            try:
                await self.scheduler_tick()
            except asyncio.CancelledError:
                raise
            except Exception as e:
                logger.error("Scheduler check failed: %s", describe_error(e))
            await asyncio.sleep(interval)

    async def shutdown(self) -> None:
        """Stops a running flow and closes the browser (app shutdown)."""
        task = self._task
        if task is not None and not task.done():
            task.cancel()
            with suppress(asyncio.CancelledError, Exception):
                await task
        await self._close_browser()


def _create_service() -> SyncService:
    from .automation import automator

    return SyncService(automator)


sync_service = _create_service()
