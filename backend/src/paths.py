import os
import sys
import logging
from pathlib import Path

logger = logging.getLogger("Paths")

# Set to True by a read-only tool (devtools/measure_today.py) before the database module is loaded. Then nothing
# is created or chmodded in the data directory, and every database connection is read-only (database.py).
READ_ONLY = False


def get_user_data_dir() -> Path:
    """
    Returns the platform-specific user data directory for the application.
    Set CRACKED_OURA_DATA_DIR to override it (Docker, tests, portable installs).
    - Windows: %APPDATA%/CrackedOura
    - macOS: ~/Library/Application Support/CrackedOura
    - Linux: ~/.local/share/CrackedOura
    """
    app_name = "CrackedOura"

    override = os.getenv("CRACKED_OURA_DATA_DIR")
    if override:
        path = Path(override).expanduser()
    elif sys.platform == "win32":
        path = Path(os.getenv("APPDATA")) / app_name
    elif sys.platform == "darwin":
        path = Path.home() / "Library" / "Application Support" / app_name
    else:
        # Linux / Fallback
        path = Path.home() / ".local" / "share" / app_name

    if READ_ONLY:
        return path

    # Ensure the directory exists and only this user can read it (it holds health data and the Oura session)
    try:
        if not path.exists():
            path.mkdir(parents=True, exist_ok=True)
        _make_private(path)
    except Exception as e:
        # Fallback to home/cracked_oura just in case
        fallback = Path.home() / ".cracked_oura"
        logger.warning(f"Failed to create user data dir at {path}. Falling back to {fallback}. Error: {e}")
        path = fallback
        try:
             path.mkdir(parents=True, exist_ok=True)
        except:
             pass # Last resort
        
    return path


def _make_private(path: Path) -> None:
    """Best effort: 0700 on POSIX for a directory we own (older versions created it 0775)."""
    if os.name != "posix":
        return
    try:
        if path.stat().st_uid == os.getuid() and path.stat().st_mode & 0o077:
            path.chmod(0o700)
    except OSError as e:
        logger.warning(f"Could not restrict permissions on {path}: {e}")
