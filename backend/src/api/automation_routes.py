"""
/api/automation/*: thin HTTP layer over the sync service (backend/src/sync.py).
Every endpoint returns the status payload (schemas.AutomationStatus).
"""
from typing import Optional

from fastapi import APIRouter, HTTPException

from ..sync import BUSY_DETAIL, SyncBusyError, SyncConflictError, sync_service
from .schemas import AutomationConfigUpdate, AutomationLoginRequest, AutomationStatus, OTPSubmitRequest

router = APIRouter(prefix="/api/automation", tags=["automation"])


def _busy() -> HTTPException:
    return HTTPException(status_code=409, detail=BUSY_DETAIL)


@router.get("/status", response_model=AutomationStatus)
async def get_status():
    """Current sync state, schedule and settings (no secrets)."""
    return sync_service.status()


@router.post("/config", response_model=AutomationStatus)
async def update_config(update: AutomationConfigUpdate):
    """Partially updates email / schedule_time / is_active / headless."""
    return sync_service.update_settings(**update.model_dump(exclude_none=True))


@router.post("/login", response_model=AutomationStatus)
async def login(request: Optional[AutomationLoginRequest] = None):
    """Logs in to Oura now (body optional). Ends in `completed`, `otp_required` or `error`."""
    try:
        return await sync_service.login(email=request.email if request else None)
    except SyncBusyError:
        raise _busy()


@router.post("/submit-otp", response_model=AutomationStatus)
async def submit_otp(request: OTPSubmitRequest):
    """Enters the emailed login code; resumes `pending_action` (or `resume`) in the background."""
    try:
        return await sync_service.submit_otp(request.otp, resume=request.resume)
    except SyncBusyError:
        raise _busy()
    except SyncConflictError as e:
        raise HTTPException(status_code=409, detail=str(e))


@router.post("/send-new-code", response_model=AutomationStatus, status_code=202)
async def send_new_code():
    """Asks Oura for a fresh login code and resumes the flow that was waiting for one."""
    try:
        return await sync_service.send_new_code()
    except SyncBusyError:
        raise _busy()
    except SyncConflictError as e:
        raise HTTPException(status_code=409, detail=str(e))


@router.post("/sync", response_model=AutomationStatus, status_code=202)
async def start_sync():
    """Starts the full sync (request export, wait, download, ingest) in the background."""
    try:
        return await sync_service.start_sync()
    except SyncBusyError:
        raise _busy()


@router.post("/download-latest", response_model=AutomationStatus, status_code=202)
async def download_latest():
    """Downloads the latest existing export and ingests it, in the background."""
    try:
        return await sync_service.start_download()
    except SyncBusyError:
        raise _busy()


@router.post("/clear-session", response_model=AutomationStatus)
async def clear_session():
    """Deletes the saved Oura browser session."""
    try:
        return await sync_service.clear_session()
    except SyncBusyError:
        raise _busy()
