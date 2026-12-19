from typing import Literal, Optional
from pydantic import BaseModel, ConfigDict, Field, field_validator

# --- Automation / sync ---

SyncState = Literal[
    "idle", "preparing", "logging_in", "otp_required", "requesting_export",
    "waiting_for_export", "downloading", "ingesting", "completed", "error",
]
PendingAction = Literal["sync", "download", "login"]

SCHEDULE_TIME_PATTERN = r"^([01]\d|2[0-3]):[0-5]\d$"


def _normalize_email(value: Optional[str]) -> Optional[str]:
    """Allows "" (clears the email); otherwise requires something shaped like an address."""
    if value is None:
        return None
    value = value.strip()
    if value and ("@" not in value or value.startswith("@") or value.endswith("@") or " " in value):
        raise ValueError("Enter a valid email address")
    return value


class AutomationStatus(BaseModel):
    """Payload returned by every /api/automation endpoint."""
    state: SyncState
    message: str
    busy: bool
    pending_action: Optional[PendingAction] = None
    last_run: Optional[str] = None
    next_run: Optional[str] = None
    last_error: Optional[str] = None
    email: str
    schedule_time: str
    is_active: bool
    headless: bool
    # While otp_required: when the code was emailed.
    otp_requested_at: Optional[str] = None
    # After a code went unanswered: the flow "Send a new code" resumes, and when the
    # scheduler will ask for a new code by itself (only for automatic flows).
    login_retry_action: Optional[PendingAction] = None
    login_retry_at: Optional[str] = None


class AutomationConfigUpdate(BaseModel):
    """Partial update: omitted fields keep their current value."""
    model_config = ConfigDict(extra="forbid")

    email: Optional[str] = Field(default=None, max_length=254)
    schedule_time: Optional[str] = Field(default=None, pattern=SCHEDULE_TIME_PATTERN)
    is_active: Optional[bool] = None
    headless: Optional[bool] = None

    _check_email = field_validator("email")(_normalize_email)


class AutomationLoginRequest(BaseModel):
    email: Optional[str] = Field(default=None, max_length=254)

    _check_email = field_validator("email")(_normalize_email)


class OTPSubmitRequest(BaseModel):
    otp: str = Field(min_length=1, max_length=32)
    resume: Optional[Literal["sync", "download", "none"]] = None

    @field_validator("otp")
    @classmethod
    def _clean_otp(cls, value: str) -> str:
        cleaned = "".join(value.split())
        if not cleaned.isalnum():
            raise ValueError("The code may only contain letters and digits")
        return cleaned
