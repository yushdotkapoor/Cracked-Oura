import contextlib
import copy
import json
import logging
import os
import threading
import time
import uuid
from pathlib import Path
from typing import Any, Dict

from .paths import get_user_data_dir
from .ring.devices import _Busy, file_lock

CONFIG_FILE = "oura_config.json"
DASHBOARD_FILE = "oura_dashboard.json"
DEFAULT_DASHBOARD_TEMPLATE = Path(__file__).with_name("default_dashboard.json")

DEFAULT_MAX_UPLOAD_MB = 2048

logger = logging.getLogger("ConfigManager")

# A writer waits at most this long with no write of the file by anyone (another process's write holds the lock
# for one small read and an fsync'd write: milliseconds), then fails that one write. Short, because the service
# writes from its event loop: a stopped process holding the lock (Ctrl-Z, a debugger) stalls it 5 s, not for good.
LOCK_WAIT_S = 5.0
LOCK_POLL_S = 0.002  # short: a busy writer frees the lock only for microseconds between its writes


class ConfigLockTimeout(RuntimeError):
    """Another process held a configuration file's write lock past LOCK_WAIT_S; nothing was written."""


def _version(path: str):
    """The file's inode and mtime: a write replaces the file, so either changes."""
    try:
        st = os.stat(path)
    except OSError:
        return None
    return st.st_ino, st.st_mtime_ns


@contextlib.contextmanager
def _write_lock(path: str):
    """
    ring.devices.file_lock on `<path>.lock`, polled instead of waited on. It gives up once LOCK_WAIT_S passes with
    no write of the file by anyone: a stuck holder fails this write, busy writers only delay it.
    """
    deadline, last = time.monotonic() + LOCK_WAIT_S, _version(path)
    while True:
        try:
            with file_lock(Path(path), wait=False):
                yield
            return
        except _Busy:
            if _version(path) != last:  # another write finished: the holder is not stuck
                deadline, last = time.monotonic() + LOCK_WAIT_S, _version(path)
            elif time.monotonic() >= deadline:
                logger.error("Gave up waiting for the write lock %s.lock; that write was not made.", path)
                raise ConfigLockTimeout(f"{os.path.basename(path)} is locked by another process.") from None
            time.sleep(LOCK_POLL_S)


# Sync state machine vocabulary (see the phase-1 contract).
SYNC_STATES = (
    "idle",
    "preparing",
    "logging_in",
    "otp_required",
    "requesting_export",
    "waiting_for_export",
    "downloading",
    "ingesting",
    "completed",
    "error",
)

DEFAULT_CONFIG: Dict[str, Any] = {
    "email": "",
    "schedule_time": "11:00",
    "is_active": True,
    "headless": True,
    # Advisor: a local Ollama model (empty or not installed = the recommended installed model).
    "llm_model": "gemma4:26b",
    "llm_host": "http://127.0.0.1:11434",
    # Sync state (persisted so the UI shows the last outcome after a restart).
    "state": "idle",
    "message": "",
    "pending_action": None,
    "last_run": None,
    "last_error": None,
    # Local date (YYYY-MM-DD) of the last scheduler-triggered sync.
    "last_scheduled_date": None,
    # Set when Oura was still preparing a requested export after the in-browser wait: the
    # scheduler then checks for the finished export periodically (see sync.EXPORT_FOLLOWUP_*).
    "export_pending_since": None,
    "export_last_check": None,
    # Login codes: when the current one was requested; how many in a row went unanswered (the
    # scheduler gives up on a code after sync.OTP_ANSWER_WINDOW and retries with a backoff);
    # when it may ask again; and which flow the next code resumes.
    "otp_requested_at": None,
    "otp_unanswered": 0,
    "login_retry_after": None,
    "login_retry_action": None,
    # Own scores shown in get_day's own_scores ("sleep", "readiness"); none until the owner turns them on with
    # `cli own-scores show`. Read on every request, so a change applies without a restart.
    "own_scores_shown": [],
}


def max_upload_bytes() -> int:
    """Upload size limit from CRACKED_OURA_MAX_UPLOAD_MB (default 2048 MB)."""
    raw = os.getenv("CRACKED_OURA_MAX_UPLOAD_MB", "").strip()
    megabytes: float = DEFAULT_MAX_UPLOAD_MB
    if raw:
        try:
            megabytes = float(raw)
            if megabytes <= 0:
                raise ValueError
        except ValueError:
            logger.warning("Ignoring invalid CRACKED_OURA_MAX_UPLOAD_MB=%r", raw)
            megabytes = DEFAULT_MAX_UPLOAD_MB
    return int(megabytes * 1024 * 1024)


def load_default_dashboard() -> Dict[str, Any]:
    """The bundled default dashboard layout, shaped like GET /api/dashboard."""
    try:
        with open(DEFAULT_DASHBOARD_TEMPLATE, "r", encoding="utf-8") as f:
            data = json.load(f)
        dashboard = data.get("dashboard", data)
        if isinstance(dashboard, dict) and isinstance(dashboard.get("dashboards"), list):
            return dashboard
        logger.error("Default dashboard template has an unexpected shape.")
    except Exception as e:
        logger.error(f"Could not load default dashboard template: {e}")
    return {"dashboards": [], "activeDashboardId": None}


def _legacy_status_to_state(status: str) -> str:
    """Maps the old free-text `status` values ("Idle", "Waiting for OTP...", ...) to a state."""
    text = (status or "").strip().lower()
    if not text or text.startswith("idle") or "cleared" in text or "session saved" in text:
        return "idle"
    if "otp" in text and "waiting" in text:
        return "otp_required"
    if "error" in text or "fail" in text:
        return "error"
    if "complete" in text:
        return "completed"
    # Anything else was an in-progress step; startup recovery resets it.
    return "preparing"


def _legacy_timestamp_to_iso(value: Any) -> Any:
    """Converts the old "YYYY-MM-DD HH:MM:SS" local timestamps to ISO-8601 with offset."""
    if not isinstance(value, str) or "T" in value:
        return value
    from datetime import datetime

    try:
        return datetime.strptime(value, "%Y-%m-%d %H:%M:%S").astimezone().isoformat(timespec="seconds")
    except ValueError:
        return value


class ConfigManager:
    """
    Manages application configuration, sync state and dashboard state.

    Two JSON files live in the user data dir (both written atomically with 0600 perms):
    - oura_config.json: settings + persisted sync state
    - oura_dashboard.json: {"dashboard": {"dashboards": [...], "activeDashboardId": ...}}
    """

    def __init__(self):
        self.data_dir = get_user_data_dir()
        self.config_path = os.path.join(self.data_dir, CONFIG_FILE)
        self.dashboard_path = os.path.join(self.data_dir, DASHBOARD_FILE)
        self._lock = threading.RLock()
        self._ensure_config()

    def _ensure_config(self):
        """Creates default files, migrates legacy keys and tightens file permissions."""
        with self._lock, _write_lock(self.config_path):
            if os.path.exists(self.config_path):
                main_conf = self._load_file(self.config_path)
                migrated = self._migrate(main_conf)
                if migrated != main_conf:
                    self._save_file(self.config_path, migrated)
                    logger.info("Migrated legacy configuration keys.")
            else:
                self._save_file(self.config_path, copy.deepcopy(DEFAULT_CONFIG))
        with self._lock, _write_lock(self.dashboard_path):
            if not os.path.exists(self.dashboard_path):
                self._save_file(self.dashboard_path, {"dashboard": load_default_dashboard()})

            for path in (self.config_path, self.dashboard_path):
                self._restrict_permissions(path)

    @staticmethod
    def _migrate(conf: Dict[str, Any]) -> Dict[str, Any]:
        """Replaces the legacy free-text `status` with the state/message model."""
        conf = dict(conf)
        if "status" in conf:
            legacy = conf.pop("status")
            legacy_text = legacy if isinstance(legacy, str) else ""
            if conf.get("state") not in SYNC_STATES:
                state = _legacy_status_to_state(legacy_text)
                conf["state"] = state
                if not conf.get("message"):
                    conf["message"] = legacy_text
                if state == "error" and not conf.get("last_error"):
                    conf["last_error"] = conf.get("message") or legacy_text
        # next_run is computed on demand; the scheduler no longer persists it.
        conf.pop("next_run", None)
        if "last_run" in conf:
            conf["last_run"] = _legacy_timestamp_to_iso(conf["last_run"])
            if "last_scheduled_date" not in conf and isinstance(conf["last_run"], str):
                # Count a sync that already happened today as today's scheduled run.
                conf["last_scheduled_date"] = conf["last_run"][:10]
        for key, value in DEFAULT_CONFIG.items():
            conf.setdefault(key, copy.deepcopy(value))
        if conf.get("state") not in SYNC_STATES:
            conf["state"] = "idle"
        return conf

    @staticmethod
    def _restrict_permissions(path: str):
        try:
            if os.path.exists(path):
                os.chmod(path, 0o600)
        except OSError as e:
            logger.warning(f"Could not restrict permissions on {path}: {e}")

    def _load_file(self, path: str) -> Dict[str, Any]:
        """Loads JSON content from a file safely."""
        try:
            if not os.path.exists(path):
                return {}
            with open(path, "r", encoding="utf-8") as f:
                content = f.read().strip()
                if not content:
                    return {}
                data = json.loads(content)
                return data if isinstance(data, dict) else {}
        except Exception as e:
            logger.error(f"Error loading config from {path}: {e}")
            return {}

    def _save_file(self, path: str, data: Dict[str, Any]):
        """Saves data to a JSON file atomically, readable only by the current user."""
        tmp_path = f"{path}.{uuid.uuid4().hex}.tmp"
        try:
            fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(data, f, indent=4)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp_path, path)
        except Exception as e:
            logger.error(f"Error saving config to {path}: {e}")
            if os.path.exists(tmp_path):
                os.remove(tmp_path)

    # --- Settings / sync state (oura_config.json) ---

    def get_config(self) -> Dict[str, Any]:
        """Returns the main configuration (settings + sync state). Never includes the dashboard."""
        # No lock: a write replaces the file in one step (_save_file), so a read sees the old or the new file.
        conf = self._load_file(self.config_path)
        merged = copy.deepcopy(DEFAULT_CONFIG)
        merged.update(conf)
        return merged

    def update_config(self, **kwargs):
        """
        Partially updates the main configuration. Keys whose value is None are skipped;
        use set_state() to clear sync fields. `dashboard=` is routed to the dashboard file.
        """
        dashboard = kwargs.pop("dashboard", None)
        if dashboard is not None:
            self.save_dashboard(dashboard)
        updates = {k: v for k, v in kwargs.items() if v is not None}
        if updates:
            self._write_main(updates)

    def set_fields(self, **fields: Any):
        """Writes fields verbatim (None clears a field), leaving the sync state as it is."""
        if fields:
            self._write_main(fields)

    def set_state(self, state: str, message: str, **fields: Any):
        """Sets the sync state + message and any extra fields verbatim (None clears a field)."""
        if state not in SYNC_STATES:
            raise ValueError(f"Unknown sync state: {state}")
        self._write_main({"state": state, "message": message, **fields})

    def _write_main(self, updates: Dict[str, Any]):
        # Other processes write this file too (the service's sync state, `cli own-scores`): the flock on
        # <file>.lock makes each read-modify-write whole, as ring/devices.py does. Only this file's I/O is inside.
        with self._lock, _write_lock(self.config_path):
            conf = self._load_file(self.config_path)
            conf.update(updates)
            self._save_file(self.config_path, conf)

    # --- Dashboard (oura_dashboard.json) ---

    def get_dashboard(self) -> Dict[str, Any]:
        """The saved dashboard config, or the default template when there are no dashboards."""
        dash_conf = self._load_file(self.dashboard_path)  # no lock, as get_config
        dashboard = dash_conf.get("dashboard")
        if isinstance(dashboard, dict) and (dashboard.get("dashboards") or dashboard.get("widgets")):
            return dashboard
        return load_default_dashboard()

    def save_dashboard(self, dashboard: Dict[str, Any]):
        with self._lock, _write_lock(self.dashboard_path):
            dash_conf = self._load_file(self.dashboard_path)
            dash_conf["dashboard"] = dashboard
            self._save_file(self.dashboard_path, dash_conf)


config_manager = ConfigManager()
