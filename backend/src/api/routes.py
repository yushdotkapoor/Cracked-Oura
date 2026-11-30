import asyncio
import logging
import os
import tempfile
from typing import List, Optional, Any
from datetime import date, datetime

from fastapi import APIRouter, Depends, HTTPException, Request
from pydantic import BaseModel
from python_multipart.exceptions import FormParserError
from python_multipart.multipart import MultipartParser, parse_options_header
from sqlalchemy.orm import Session
from sqlalchemy import select, func

# Constants and Configuration
from ..config import config_manager, max_upload_bytes
from ..database import get_db
from ..models import (
    Sleep, Activity, Readiness, Resilience, SleepSession, Workout, Meditation, 
    RingBattery, HeartRate, Temperature, RingConfiguration, Tag, CardiovascularAge
)
from .schemas import DayDataResponse, SettingsRequest
from ..ingestion.manager import InvalidExportError
from ..llm import DataAnalyst
from ..sync import BUSY_DETAIL, UPLOADS_SUBDIR, SyncBusyError, private_dir, sync_service

# Logging
logger = logging.getLogger("API")

# Router Initialization
router = APIRouter()

# -----------------------------------------------------------------------------
# Data Models and request/response schemas
# -----------------------------------------------------------------------------

class ChatRequest(BaseModel):
    message: str
    history: List[dict] = []

class Dashboard(BaseModel):
    id: str
    name: str
    widgets: List[Any]
    layout: List[Any]

class DashboardConfigRequest(BaseModel):
    dashboards: Optional[List[Dashboard]] = None
    activeDashboardId: Optional[str] = None
    layout: Optional[List[Any]] = None
    widgets: Optional[List[Any]] = None

# -----------------------------------------------------------------------------
# Chat / Advisor Endpoints
# -----------------------------------------------------------------------------

@router.post("/api/advisor/chat")
def chat(request: ChatRequest):
    """
    Interacts with the AI Advisor (LangChain SQL Agent).
    Sync def: FastAPI runs it in the threadpool so the slow LLM call doesn't block the event loop.
    """
    try:
        logger.info("Incoming Chat Request.")
        advisor = DataAnalyst()
            
        # Append latest user message to history references
        full_history = request.history + [{"role": "user", "content": request.message}]
        
        response = advisor.chat(full_history)
        return response
    except Exception as e:
        logger.exception("Advisor chat failed")
        raise HTTPException(status_code=500, detail=str(e))

# -----------------------------------------------------------------------------
# Settings Endpoints (compatibility aliases of /api/automation/config)
# -----------------------------------------------------------------------------

@router.post("/api/settings")
async def save_settings(request: SettingsRequest):
    """Updates the daily sync time and (optionally) the Oura account email."""
    sync_service.update_settings(schedule_time=request.daily_sync_time, email=request.email)
    return {"message": "Settings saved"}

@router.get("/api/settings")
async def get_settings():
    """Retrieves the daily sync time and Oura account email."""
    config = config_manager.get_config()
    return {
        "daily_sync_time": config.get("schedule_time") or "11:00",
        "email": config.get("email") or "",
    }

# -----------------------------------------------------------------------------
# Dashboard Configuration Endpoints
# -----------------------------------------------------------------------------

@router.get("/api/dashboard")
async def get_dashboard_config():
    """Retrieves the saved dashboards, or the default layout when none are saved yet."""
    return config_manager.get_dashboard()

@router.post("/api/dashboard")
async def save_dashboard_config(request: DashboardConfigRequest):
    """Saves the dashboard configuration."""
    update_data = {}
    if request.dashboards is not None:
        update_data["dashboards"] = [d.model_dump() for d in request.dashboards]
    if request.activeDashboardId is not None:
        update_data["activeDashboardId"] = request.activeDashboardId

    # Legacy fallback
    if request.layout is not None:
        update_data["layout"] = request.layout
    if request.widgets is not None:
        update_data["widgets"] = request.widgets

    config_manager.save_dashboard(update_data)
    return {"message": "Dashboard saved"}

# -----------------------------------------------------------------------------
# Data Access Endpoints
# -----------------------------------------------------------------------------

@router.get("/api/days/{date_str}", response_model=DayDataResponse)
def get_day_data(
    date_str: str, 
    include_details: bool = False,
    db: Session = Depends(get_db)
):
    """
    Retrieves comprehensive data for a specific day (YYYY-MM-DD).
    Includes summary metrics and optional time-series details.
    """
    try:
        target_date = datetime.strptime(date_str, "%Y-%m-%d").date()
        
        # Fetch daily summaries
        sleep = db.query(Sleep).filter(Sleep.day == target_date).first()
        activity = db.query(Activity).filter(Activity.day == target_date).first()
        readiness = db.query(Readiness).filter(Readiness.day == target_date).first()
        resilience = db.query(Resilience).filter(Resilience.day == target_date).first()
        cv_age = db.query(CardiovascularAge).filter(CardiovascularAge.day == target_date).first()
        
        # Fetch detailed components
        sleep_sessions = db.query(SleepSession).filter(SleepSession.day == target_date).all()
        workouts = db.query(Workout).filter(Workout.day == target_date).all()
        sessions = db.query(Meditation).filter(Meditation.day == target_date).all()
        
        # Fetch Ring Battery
        start_of_day = datetime.combine(target_date, datetime.min.time())
        end_of_day = datetime.combine(target_date, datetime.max.time())
        battery = db.query(RingBattery).filter(
            RingBattery.timestamp >= start_of_day,
            RingBattery.timestamp <= end_of_day
        ).order_by(RingBattery.timestamp).all()

        response_data = {
            "date": target_date,
            "sleep": sleep,
            "activity": activity,
            "readiness": readiness,
            "resilience": resilience,
            "cardiovascular_age": cv_age,
            "ring_battery": battery,
            "sleep_sessions": sleep_sessions,
            "workouts": workouts,
            "meditation": sessions
        }

        if include_details:
            def fetch_timeseries(model):
                return db.scalars(
                    select(model)
                    .where(model.timestamp >= start_of_day)
                    .where(model.timestamp <= end_of_day)
                    .order_by(model.timestamp)
                ).all()

            response_data["heart_rate"] = fetch_timeseries(HeartRate)
            response_data["temperature"] = fetch_timeseries(Temperature)
            
        # Pydantic will validate and serialize
        return response_data

    except ValueError:
        raise HTTPException(status_code=400, detail="Invalid date format. Use YYYY-MM-DD")
    except Exception as e:
        logger.error(f"Error fetching day data: {e}")
        raise HTTPException(status_code=500, detail=str(e))

@router.get("/api/query")
def query_data(
    path: str,
    start_date: Optional[date] = None,
    end_date: Optional[date] = None,
    db: Session = Depends(get_db)
):
    """
    Dynamic query endpoint for fetching specific metric trends over time.
    
    Path format: 
    - 'domain.field' (e.g., 'sleep.score')
    - 'domain.json_col.key' (e.g., 'sleep.contributors.deep_training')
    
    Returns: List of {date: ..., value: ...}
    """
    try:
        parts = path.split('.')
        if len(parts) < 2:
            raise HTTPException(status_code=400, detail="Invalid path format. Use 'domain.field' or 'domain.field.key'")
        
        domain = parts[0].lower()
        field = parts[1].lower()
        json_key = ".".join(parts[2:]) if len(parts) > 2 else None
        
        # Map domain name to SQLAlchemy Model
        model_map = {
            "sleep": Sleep,
            "activity": Activity,
            "readiness": Readiness,
            "resilience": Resilience,
            "cardiovascular_age": CardiovascularAge,
            "sleep_session": SleepSession,
            "workout": Workout,
            "meditation": Meditation,
            "ring_battery": RingBattery,
            "heart_rate": HeartRate,
            "temperature": Temperature,
            "ring_configuration": RingConfiguration,
            "tag": Tag
        }
        
        model = model_map.get(domain)
        if not model:
            raise HTTPException(status_code=400, detail=f"Unknown domain: {domain}")
            
        if not hasattr(model, field):
             raise HTTPException(status_code=400, detail=f"Unknown field: {field} in {domain}")
             
        column = getattr(model, field)
        
        # Construct Value Expression
        if json_key:
            # Extract value from JSON column
            value_expr = func.json_extract(column, f'$.{json_key}')
        else:
            value_expr = column

        # Determine Date Column (Day vs Timestamp)
        if domain in ['heart_rate', 'temperature', 'ring_battery']:
            date_col = model.timestamp
        else:
            date_col = model.day if hasattr(model, 'day') else model.timestamp
        
        query = select(date_col, value_expr).order_by(date_col)
        
        # Special filtering for Sleep Sessions
        if domain == 'sleep_session':
            query = query.where(SleepSession.type.in_(['long_sleep', 'sleep']))
            query = query.order_by(date_col, SleepSession.type.desc())
        
        # Apply Date Filters
        if start_date:
            if hasattr(date_col.type, 'python_type') and date_col.type.python_type == datetime:
                 query = query.where(date_col >= datetime.combine(start_date, datetime.min.time()))
            else:
                 query = query.where(date_col >= start_date)

        if end_date:
            if hasattr(date_col.type, 'python_type') and date_col.type.python_type == datetime:
                 query = query.where(date_col <= datetime.combine(end_date, datetime.max.time()))
            else:
                 query = query.where(date_col <= end_date)
            
        results = db.execute(query).all()
        
        # Format Results
        data = []
        for row in results:
            day_val = row[0]
            val = row[1]
            
            if isinstance(day_val, datetime):
                day_val = day_val.isoformat()
            
            data.append({"date": day_val, "value": val})
            
        return data

    except HTTPException as he:
        raise he
    except Exception as e:
        logger.error(f"Query Error: {e}")
        raise HTTPException(status_code=500, detail=str(e))


@router.get("/api/schema")
def get_schema():
    """
    Introspects the database models to return a schema definition.
    Useful for the frontend to build dynamic selectors.
    """

    
    model_map = {
        "sleep": Sleep,
        "activity": Activity,
        "readiness": Readiness,
        "resilience": Resilience,
        "cardiovascular_age": CardiovascularAge,
        "sleep_session": SleepSession,
        "workout": Workout,
        "meditation": Meditation,
        "ring_battery": RingBattery,
        "heart_rate": HeartRate,
        "temperature": Temperature,
        "ring_configuration": RingConfiguration,
        "tag": Tag
    }
    
    schema = {}
    
    try:
        for name, model in model_map.items():
            fields = []
            try:
                for col in model.__table__.columns:
                    if col.name == "id":
                        continue
                    
                    # Naive check for JSON columns
                    is_json = False
                    try:
                        type_str = str(col.type).upper()
                        is_json = 'JSON' in type_str
                    except Exception:
                        pass
                    
                    fields.append({
                        "name": col.name,
                        "type": "json" if is_json else str(col.type),
                        "is_json": is_json
                    })
            except Exception as e:
                logger.error(f"Error inspecting model {name}: {e}")
                continue # Skip model if error
                
            schema[name] = fields
        

        return schema
    except Exception as e:
        logger.exception("Schema Critical Error")
        raise HTTPException(status_code=500, detail=str(e))

# -----------------------------------------------------------------------------
# Data Ingestion Endpoints (Uploads)
# -----------------------------------------------------------------------------

# Multipart framing (boundaries + part headers) on top of the file bytes.
_MULTIPART_OVERHEAD_BYTES = 64 * 1024
_UPLOAD_WRITE_BUFFER_BYTES = 1024 * 1024
_UPLOAD_FIELD = "file"


class UploadTooLargeError(Exception):
    pass


def _too_large(limit: int) -> HTTPException:
    return HTTPException(
        status_code=413,
        detail=f"The file is larger than the {limit / (1024 * 1024):g} MB upload limit.",
    )


async def _receive_upload(request: Request, dest_path: str, limit: int) -> bool:
    """
    Streams the multipart field `file` straight to `dest_path` while it arrives, aborting with
    UploadTooLargeError once it exceeds `limit` bytes. Other fields are ignored.
    Returns False if the request had no `file` field.
    """
    content_type, params = parse_options_header(request.headers.get("content-type", ""))
    boundary = params.get(b"boundary")
    if content_type != b"multipart/form-data" or not boundary:
        raise HTTPException(status_code=400, detail="Upload the ZIP as multipart/form-data in a 'file' field.")

    part = {"headers": [], "name": b"", "value": b"", "is_file": False}
    found = {"file": False}
    pending: List[bytes] = []  # file bytes parsed but not yet written
    counters = {"total": 0, "pending": 0}

    def on_part_begin():
        part.update(headers=[], name=b"", value=b"", is_file=False)

    def on_header_field(data, start, end):
        part["name"] += data[start:end]

    def on_header_value(data, start, end):
        part["value"] += data[start:end]

    def on_header_end():
        part["headers"].append((part["name"].lower(), part["value"]))
        part["name"], part["value"] = b"", b""

    def on_headers_finished():
        disposition = dict(part["headers"]).get(b"content-disposition", b"")
        _, options = parse_options_header(disposition)
        # Only the first `file` field is kept.
        part["is_file"] = (
            not found["file"] and options.get(b"name") == _UPLOAD_FIELD.encode() and b"filename" in options
        )
        if part["is_file"]:
            found["file"] = True

    def on_part_data(data, start, end):
        if not part["is_file"]:
            return
        counters["total"] += end - start
        if counters["total"] > limit:
            raise UploadTooLargeError()
        pending.append(bytes(data[start:end]))
        counters["pending"] += end - start

    parser = MultipartParser(boundary, {
        "on_part_begin": on_part_begin,
        "on_header_field": on_header_field,
        "on_header_value": on_header_value,
        "on_header_end": on_header_end,
        "on_headers_finished": on_headers_finished,
        "on_part_data": on_part_data,
    })

    async def flush(out):
        if pending:
            data = b"".join(pending)
            pending.clear()
            counters["pending"] = 0
            await asyncio.to_thread(out.write, data)

    with open(dest_path, "wb") as out:
        try:
            async for chunk in request.stream():
                parser.write(chunk)
                if counters["pending"] >= _UPLOAD_WRITE_BUFFER_BYTES:
                    await flush(out)
            parser.finalize()
        except FormParserError as e:
            raise HTTPException(status_code=400, detail=f"Malformed upload: {e}")
        await flush(out)
    return found["file"]


@router.post(
    "/api/ingest/zip",
    openapi_extra={
        "requestBody": {
            "required": True,
            "content": {
                "multipart/form-data": {
                    "schema": {
                        "type": "object",
                        "required": [_UPLOAD_FIELD],
                        "properties": {_UPLOAD_FIELD: {"type": "string", "format": "binary"}},
                    }
                }
            },
        }
    },
)
async def ingest_zip(request: Request):
    """
    Uploads an Oura export ZIP (multipart field `file`) and ingests it.
    400: not a ZIP / not an Oura export. 409: a sync is running. 413: over CRACKED_OURA_MAX_UPLOAD_MB.
    """
    limit = max_upload_bytes()
    content_length = request.headers.get("content-length")
    if content_length and content_length.isdigit() and int(content_length) > limit + _MULTIPART_OVERHEAD_BYTES:
        raise _too_large(limit)
    if sync_service.busy:
        raise HTTPException(status_code=409, detail=BUSY_DETAIL)

    upload_dir = private_dir(UPLOADS_SUBDIR)
    fd, tmp_path = tempfile.mkstemp(prefix="upload-", suffix=".zip", dir=upload_dir)
    os.close(fd)
    try:
        try:
            has_file = await _receive_upload(request, tmp_path, limit)
        except UploadTooLargeError:
            raise _too_large(limit)
        if not has_file:
            raise HTTPException(status_code=400, detail="No file was uploaded (expected a 'file' field).")

        logger.info("Received ZIP upload (%d bytes). Ingesting...", os.path.getsize(tmp_path))
        try:
            with sync_service.exclusive():
                await asyncio.to_thread(sync_service.ingest, tmp_path, str(upload_dir))
        except SyncBusyError:
            raise HTTPException(status_code=409, detail=BUSY_DETAIL)
        except InvalidExportError as e:
            raise HTTPException(status_code=400, detail=str(e))
        except Exception as e:
            logger.exception("Ingestion of uploaded ZIP failed")
            raise HTTPException(status_code=500, detail=f"Ingestion failed: {e}")

        return {"message": "Ingestion successful"}
    finally:
        try:
            os.remove(tmp_path)
        except OSError:
            pass
