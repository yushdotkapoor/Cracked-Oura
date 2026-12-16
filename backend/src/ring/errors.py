"""
Errors of the ring API (design A3): every error is JSON {"detail": <fixed text>, "code": <code>}.

The tables below are the only place the texts live: `ERRORS` holds the codes of A3's table, and
`UNLISTED_ERRORS` the one code the server also sends that A3's table has no row for (`internal`, the
fixed 500 of an unexpected failure). No response built here contains any part of the request. A code
that is in neither table, a status that does not match the code, a Retry-After on a code that takes
none, or a missing one on `rate` or `byte_budget` is a programming error and raises ValueError, so
tests catch it. `busy` always carries Retry-After: 30 (A3), so it is filled in.
"""
from typing import Dict, FrozenSet, Optional, Tuple

from fastapi.responses import JSONResponse

# code -> (status, fixed text)
ERRORS: Dict[str, Tuple[int, str]] = {
    "bad_container": (400, "The batch is not a valid container."),
    "bad_header": (400, "The batch header is not valid."),
    "bad_record": (400, "A record in the batch is not valid."),
    "bad_body": (400, "The request body is not valid."),
    "no_credentials": (401, "Not authenticated."),
    "bad_token": (401, "The device token is not valid."),
    "scope": (403, "This credential may not use this endpoint."),
    "ring_not_authorised": (403, "This ring is not authorised on this server."),
    "ring_not_registered": (403, "This ring is not registered on this server."),
    "synthetic_serial": (403, "A synthetic ring serial is not accepted by this server."),
    "role_mismatch": (403, "This request does not match the server's instance role."),
    "unknown_ring": (404, "This ring is not known to this server."),
    "not_found": (404, "Not found."),
    "batch_conflict": (409, "A batch with this id is already stored with different content."),
    "key_exists": (409, "The server already holds a different key for this ring."),
    "key_mismatch": (409, "The key does not match the key the server holds for this ring."),
    "another_ring_active": (409, "Another ring is registered on this server."),
    "not_repair_device": (409, "This phone may not set the ring up now."),
    "reset_not_allowed": (409, "No reset of this ring is allowed for this phone now."),
    "dashboard_not_granted": (409, "Dashboard access is not granted to this phone now."),
    "length_required": (411, "A Content-Length header is required."),
    "too_large": (413, "The request body is too large."),
    "bad_media_type": (415, "The request body has the wrong media type."),
    "rate": (429, "Too many requests."),
    "byte_budget": (429, "The daily upload budget is used up."),
    "busy": (503, "The server is busy."),
    "role_not_set": (503, "The server's instance role is not set."),
    "disk_low": (507, "The server's disk is low."),
}

# Codes the server sends that A3's table does not list: the 500 of an unexpected failure. Its body is
# the one the routes have always sent.
UNLISTED_ERRORS: Dict[str, Tuple[int, str]] = {
    "internal": (500, "Internal error."),
}

# Codes that always carry a Retry-After header (A3), and only these.
RETRY_AFTER_CODES: FrozenSet[str] = frozenset({"rate", "byte_budget", "busy"})
# Codes whose Retry-After is fixed by A3 and used when the caller gives none.
DEFAULT_RETRY_AFTER: Dict[str, int] = {"busy": 30}


def _check(status: int, code: str, retry_after: Optional[int]) -> Tuple[str, Optional[int]]:
    """The fixed text for `code` and the Retry-After to send, after checking the arguments against the tables."""
    entry = ERRORS.get(code) or UNLISTED_ERRORS.get(code)
    if entry is None:
        raise ValueError(f"unknown ring error code {code!r}")
    expected, text = entry
    if status != expected:
        raise ValueError(f"ring error code {code!r} has status {expected}, not {status}")
    if retry_after is None:
        retry_after = DEFAULT_RETRY_AFTER.get(code)
        if retry_after is None and code in RETRY_AFTER_CODES:
            raise ValueError(f"ring error code {code!r} needs retry_after")
    else:
        if code not in RETRY_AFTER_CODES:
            raise ValueError(f"ring error code {code!r} takes no retry_after")
        if isinstance(retry_after, bool) or not isinstance(retry_after, int) or retry_after < 0:
            raise ValueError("retry_after must be a non-negative int of seconds")
    return text, retry_after


class RingError(Exception):
    """A domain error the router turns into `ring_error(status, code, retry_after)`."""

    def __init__(self, status: int, code: str, retry_after: Optional[int] = None) -> None:
        _, retry_after = _check(status, code, retry_after)
        super().__init__(f"{status} {code}")
        self.status = status
        self.code = code
        self.retry_after = retry_after


def ring_error(status: int, code: str, retry_after: Optional[int] = None) -> JSONResponse:
    """The JSON error response for `code`, with Retry-After when the code carries one."""
    text, retry_after = _check(status, code, retry_after)
    headers = {"Retry-After": str(retry_after)} if retry_after is not None else None
    return JSONResponse({"detail": text, "code": code}, status_code=status, headers=headers)
