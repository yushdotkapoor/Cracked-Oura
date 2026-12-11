"""
Cracked Oura API server.

Environment:
- CRACKED_OURA_HOST / CRACKED_OURA_PORT   bind address for `python -m backend.src.api.main` (127.0.0.1:8000)
- CRACKED_OURA_STATIC_DIR                 built web UI served at / (default: <repo>/frontend/dist)
- CRACKED_OURA_ALLOWED_ORIGINS            comma-separated CORS origins; unset = no CORS at all
- CRACKED_OURA_DEBUG=1                    enables /docs, /redoc and /openapi.json
- CRACKED_OURA_RELOAD=1 (or --reload)     auto-reload on code changes, for development only
"""
import asyncio
import ipaddress
import logging
import logging.handlers
import os
import sys
from contextlib import asynccontextmanager, suppress
from pathlib import Path
from typing import List, Optional

from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware
from fastapi.staticfiles import StaticFiles

from backend.src.paths import get_user_data_dir

LOG_FILE = os.path.join(get_user_data_dir(), "backend_debug.log")


def _configure_logging() -> None:
    """Console + a private rotating log file in the data dir. Never log codes, tokens or passwords."""
    handlers: List[logging.Handler] = [logging.StreamHandler()]
    try:
        if not os.path.exists(LOG_FILE):
            os.close(os.open(LOG_FILE, os.O_WRONLY | os.O_CREAT, 0o600))
        elif os.name == "posix":
            os.chmod(LOG_FILE, 0o600)  # older versions created it world-readable
        handlers.append(
            logging.handlers.RotatingFileHandler(LOG_FILE, maxBytes=5 * 1024 * 1024, backupCount=2, encoding="utf-8")
        )
    except OSError as e:
        print(f"Could not open log file {LOG_FILE}: {e}", file=sys.stderr)
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
        handlers=handlers,
        force=True,  # other modules may already have called basicConfig at import time
    )


_configure_logging()
logger = logging.getLogger("API")

# Imported after logging is configured.
from backend.src.api.auth import install_auth, is_password_set  # noqa: E402
from backend.src.api.automation_routes import router as automation_router  # noqa: E402
from backend.src.api.routes import router  # noqa: E402
from backend.src.api.data_routes import router as data_router  # noqa: E402
from backend.src.api.insights_routes import router as insights_router  # noqa: E402
from backend.src.api.advisor_routes import router as advisor_router  # noqa: E402
from backend.src.api.ring_routes import router as ring_router  # noqa: E402
from backend.src.api.app_routes import router as app_router  # noqa: E402
from backend.src.database import init_db  # noqa: E402
from backend.src.ring import role as ring_role  # noqa: E402
from backend.src.sync import sync_service  # noqa: E402


def _default_static_dir() -> Optional[Path]:
    """<repo>/frontend/dist when running from source (this file is backend/src/api/main.py)."""
    parents = Path(__file__).resolve().parents
    return parents[3] / "frontend" / "dist" if len(parents) > 3 else None


def _env_flag(name: str) -> bool:
    return os.getenv(name, "").strip().lower() in {"1", "true", "yes", "on"}


def _allowed_origins() -> List[str]:
    origins = [o.strip().rstrip("/") for o in os.getenv("CRACKED_OURA_ALLOWED_ORIGINS", "").split(",") if o.strip()]
    if "*" in origins:
        logger.warning("Ignoring '*' in CRACKED_OURA_ALLOWED_ORIGINS: list explicit origins instead.")
        origins = [o for o in origins if o != "*"]
    return origins


def _static_dir() -> Optional[Path]:
    configured = os.getenv("CRACKED_OURA_STATIC_DIR", "").strip()
    path = Path(configured).expanduser() if configured else _default_static_dir()
    if path is not None and (path / "index.html").is_file():
        return path
    if configured:
        logger.warning("CRACKED_OURA_STATIC_DIR=%s has no index.html; the web UI is not served.", path)
    return None


DEBUG = _env_flag("CRACKED_OURA_DEBUG")


RING_PIPELINE_MODULE = "backend.src.ring.pipeline"


def _start_ring_decoder() -> Optional[asyncio.Task]:
    """
    Starts the ring decode loop when the decoder is part of this build. The loop itself reads the role marker on
    every tick and decodes nothing without one (design A5), so a role written while the server runs takes effect
    without a restart. The pipeline is a later package and is known here
    only by name; without it the server stores uploads and decodes nothing. A pipeline that exists but
    fails to import is logged as an error (class name only) and not started: uploads are still stored.
    """
    try:
        from backend.src.ring.pipeline import decode_loop
    except ModuleNotFoundError as e:
        if e.name != RING_PIPELINE_MODULE:
            logger.error("The ring decoder could not be loaded (%s); uploads are stored, nothing is decoded.",
                         e.__class__.__name__)
        return None
    except ImportError as e:
        logger.error("The ring decoder could not be loaded (%s); uploads are stored, nothing is decoded.",
                     e.__class__.__name__)
        return None
    return asyncio.create_task(decode_loop(), name="ring-decode-loop")


@asynccontextmanager
async def lifespan(app: FastAPI):
    init_db()
    sync_service.recover_after_restart()
    scheduler = asyncio.create_task(sync_service.run_scheduler(), name="sync-scheduler")
    decoder = _start_ring_decoder()
    logger.info("API started. Logging to %s", LOG_FILE)
    try:
        yield
    finally:
        if decoder is not None:
            decoder.cancel()
            try:
                await decoder
            except asyncio.CancelledError:
                pass
            except Exception as e:  # a loop that had already failed must not stop the shutdown
                logger.error("The ring decode loop had stopped (%s).", e.__class__.__name__)
        scheduler.cancel()
        with suppress(asyncio.CancelledError):
            await scheduler
        await sync_service.shutdown()


app = FastAPI(
    title="Cracked Oura API",
    description="API for accessing Oura Ring data stored in local SQLite database.",
    version="0.1.0",
    lifespan=lifespan,
    docs_url="/docs" if DEBUG else None,
    redoc_url="/redoc" if DEBUG else None,
    openapi_url="/openapi.json" if DEBUG else None,
)

app.include_router(router)
app.include_router(automation_router)
app.include_router(data_router)
app.include_router(insights_router)
app.include_router(advisor_router)
app.include_router(ring_router)
app.include_router(app_router)

# Auth must wrap every API route (and /docs) but not the static UI mounted below.
install_auth(app)

# Added after auth so CORS is the outermost middleware: preflights are answered before auth
# and 401s still carry CORS headers. Without CRACKED_OURA_ALLOWED_ORIGINS there is no CORS.
_origins = _allowed_origins()
if _origins:
    app.add_middleware(
        CORSMiddleware,
        allow_origins=_origins,
        allow_credentials=True,
        allow_methods=["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"],
        allow_headers=["Authorization", "Content-Type"],
    )

# Static UI last, so it never shadows an API route.
_dist = _static_dir()
if _dist is not None:
    app.mount("/", StaticFiles(directory=str(_dist), html=True), name="static")


def _is_loopback(host: str) -> bool:
    if host.lower() == "localhost":
        return True
    try:
        return ipaddress.ip_address(host.strip("[]")).is_loopback
    except ValueError:
        return False


def _port() -> int:
    raw = os.getenv("CRACKED_OURA_PORT", "8000").strip() or "8000"
    try:
        port = int(raw)
        if not 0 < port < 65536:
            raise ValueError
        return port
    except ValueError:
        print(f"Invalid CRACKED_OURA_PORT={raw!r}: expected a number between 1 and 65535.", file=sys.stderr)
        sys.exit(2)


def main() -> None:
    import uvicorn

    if os.name == "posix":
        os.umask(0o077)  # every file the server creates (logs, downloads, rotated logs) is private

    host = os.getenv("CRACKED_OURA_HOST", "127.0.0.1").strip() or "127.0.0.1"
    port = _port()

    if not _is_loopback(host) and not is_password_set():
        print(
            f"Refusing to listen on {host}: this would expose your health data to the network "
            "without a password.\nSet one first with:  python -m backend.src.cli set-password\n"
            "(or use CRACKED_OURA_HOST=127.0.0.1).",
            file=sys.stderr,
        )
        sys.exit(1)

    # One server per data directory (design A5). Taken here, before uvicorn starts, and not in `lifespan`,
    # which tests run more than once in one process. Exits with a message when another server holds it.
    ring_role.take_server_lock()

    if getattr(sys, "frozen", False):
        # PyInstaller bundle (desktop app)
        try:
            uvicorn.run(app, host=host, port=port, reload=False)
        except Exception as e:
            import traceback

            try:
                log_path = os.path.join(get_user_data_dir(), "startup_crash.log")
                with open(log_path, "w", encoding="utf-8") as f:
                    f.write(f"Startup Crash: {e}\n")
                    f.write(traceback.format_exc())
            except OSError:
                pass
            raise
    elif _wants_reload(sys.argv[1:]):
        # Development: auto-reload (run from the repo root)
        uvicorn.run("backend.src.api.main:app", host=host, port=port, reload=True, reload_dirs=["backend"])
    else:
        # Self-hosted server (e.g. a systemd service): one process, no file watcher
        uvicorn.run(app, host=host, port=port, reload=False)


def _wants_reload(args: List[str]) -> bool:
    return "--reload" in args or os.getenv("CRACKED_OURA_RELOAD", "").strip().lower() in ("1", "true", "yes")


if __name__ == "__main__":
    main()
