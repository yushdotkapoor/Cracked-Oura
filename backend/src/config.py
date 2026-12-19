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


DEFAULT_CONFIG: Dict[str, Any] = {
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


class ConfigManager:
    """
    Manages application configuration: oura_config.json in the user data dir, written atomically with 0600
    perms. (An oura_dashboard.json left by the removed web dashboard is no longer read or written.)
    """

    def __init__(self):
        self.data_dir = get_user_data_dir()
        self.config_path = os.path.join(self.data_dir, CONFIG_FILE)
        self._lock = threading.RLock()
        self._ensure_config()

    def _ensure_config(self):
        """Creates the default file, migrates legacy keys and tightens the file's permissions."""
        with self._lock, _write_lock(self.config_path):
            if os.path.exists(self.config_path):
                main_conf = self._load_file(self.config_path)
                migrated = self._migrate(main_conf)
                if migrated != main_conf:
                    self._save_file(self.config_path, migrated)
                    logger.info("Migrated legacy configuration keys.")
            else:
                self._save_file(self.config_path, copy.deepcopy(DEFAULT_CONFIG))
            self._restrict_permissions(self.config_path)

    @staticmethod
    def _migrate(conf: Dict[str, Any]) -> Dict[str, Any]:
        """Adds any missing default key. Keys of removed features (the Oura sync, the advisor) stay, unread."""
        conf = dict(conf)
        for key, value in DEFAULT_CONFIG.items():
            conf.setdefault(key, copy.deepcopy(value))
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

    # --- Settings (oura_config.json) ---

    def get_config(self) -> Dict[str, Any]:
        """Returns the main configuration."""
        # No lock: a write replaces the file in one step (_save_file), so a read sees the old or the new file.
        conf = self._load_file(self.config_path)
        merged = copy.deepcopy(DEFAULT_CONFIG)
        merged.update(conf)
        return merged

    def set_fields(self, **fields: Any):
        """Writes fields verbatim (None clears a field)."""
        if fields:
            self._write_main(fields)

    def _write_main(self, updates: Dict[str, Any]):
        # Other processes may write this file too (`cli own-scores` beside the service): the flock on
        # <file>.lock makes each read-modify-write whole, as ring/devices.py does. Only this file's I/O is inside.
        with self._lock, _write_lock(self.config_path):
            conf = self._load_file(self.config_path)
            conf.update(updates)
            self._save_file(self.config_path, conf)


config_manager = ConfigManager()
