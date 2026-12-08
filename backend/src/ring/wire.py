"""
ORB1, the body of one ring upload (design v3, sections A1, A2 and A4).

    offset 0   4 bytes   ASCII "ORB1"
    offset 4   u32       header_len, 2..16384
    offset 8   header    UTF-8 JSON object (BatchHeader), header_len bytes
    then       u32       record_count, 0..8192
    then       record_count records, in the order the ring delivered them:
                 u64 ring_ms | u8 tag | u8 ctl | u8 flags | u8 body_len | body_len bytes

All integers are little-endian and a whole body is at most 2,097,152 bytes.

Pure: no database, no web framework, no other module of this project. Each function returns a
complete, fully validated result or raises WireError; nothing partial is ever returned. A WireError
carries one of three codes, a fixed message and a fixed reason, and never any part of the input.

The parser reads bytes from the network, so every length and count it reads is checked against its
limit before anything is sliced, looped over or allocated in proportion to it.
"""
from __future__ import annotations

import json
import re
import struct
import zoneinfo
from dataclasses import dataclass
from functools import lru_cache
from typing import Annotated, Any, Dict, List, Optional, Sequence, Tuple

from pydantic import (
    AfterValidator,
    BaseModel,
    ConfigDict,
    Field,
    StrictBool,
    StrictInt,
    StrictStr,
    ValidationError,
    model_validator,
)

# --- Container limits (A1, A3) ---------------------------------------------------------------------

MAGIC = b"ORB1"
HEADER_LEN_MIN = 2
HEADER_LEN_MAX = 16384
MAX_RECORDS = 8192
MAX_BODY_BYTES = 2_097_152          # the body limit of endpoint 1
MAX_RECORD_BODY = 0xFF              # body_len is a u8
RING_MS_LIMIT = 2 ** 53             # ring_ms must be below this
MIN_TAG = 0x41
ALLOWED_FLAGS = frozenset({0x01, 0x03})
FLAG_CTL = 0x02                     # bit 1: ctl holds the bundle's control byte

_PREFIX = struct.Struct("<4sI")     # magic, header_len
_U32 = struct.Struct("<I")          # record_count
_RECORD = struct.Struct("<QBBBB")   # ring_ms, tag, ctl, flags, body_len
RECORD_HEADER_LEN = _RECORD.size    # 12

# --- Header limits (A2) ----------------------------------------------------------------------------

INT_LIMIT = 2 ** 53                 # integers are 0 <= x < 2^53 unless a range is given
MAX_STRING = 64
MAX_TZ_LOG = 64
UTC_OFFSET_LIMIT_S = 50400
# "[" and "{" bytes allowed in a header. Nesting can be no deeper, which keeps json.loads, a recursive C
# parser, far from the end of a small thread stack (8,191 levels crash CPython 3.12 on a 256 KiB stack).
# The largest valid header holds 520: 7 strings of 64 brackets, 8 objects and the list, 64 tz_log entries.
MAX_HEADER_BRACKETS = 1024
# Host aliases that zoneinfo can list but that are not IANA names: localtime is the server's own zone.
# They are never resolved through zoneinfo and count as unknown (amendment 2 B-E2).
_NOT_ZONES = frozenset({"localtime", "posixrules"})

# --- Errors ----------------------------------------------------------------------------------------

_MESSAGES = {
    "bad_container": "the upload is not a well-formed ORB1 container",
    "bad_header": "the batch header is not valid",
    "bad_record": "a record in the batch is not valid",
}

# Every reason a WireError can carry, with its code. Reasons are fixed identifiers for logs and tests.
_REASONS = {
    "size": "bad_container",              # the body is larger than MAX_BODY_BYTES
    "magic": "bad_container",             # the first four bytes are not "ORB1"
    "header_len": "bad_container",        # header_len missing or outside 2..16384
    "header_truncated": "bad_container",  # fewer than header_len bytes follow it
    "count_missing": "bad_container",     # no room for record_count
    "record_count": "bad_container",      # record_count above 8192
    "record_truncated": "bad_container",  # a record header or body runs past the end
    "ring_ms": "bad_record",              # ring_ms is 2^53 or more (or, encoding, negative or not an int)
    "tag": "bad_record",                  # tag below 0x41
    "flags": "bad_record",                # flags other than 0x01 or 0x03
    "ctl": "bad_record",                  # ctl not 0 while flags bit 1 is 0 (or, encoding, not a byte)
    "body": "bad_record",                 # encoding only: a body that is not bytes or longer than 255
    "trailing": "bad_record",             # bytes after the last record
    "header_size": "bad_header",          # parse_header given a header outside 2..16384 bytes
    "depth": "bad_header",                # more than MAX_HEADER_BRACKETS "[" and "{" bytes
    "utf8": "bad_header",                 # the header is not UTF-8
    "json": "bad_header",                 # not JSON, a NaN or Infinity, or nested too deeply
    "duplicate_key": "bad_header",        # an object names one key twice
    "schema": "bad_header",               # not the object of A2
    "container": "bad_container",         # the defaults when a WireError is made from its code alone
    "header": "bad_header",
    "record": "bad_record",
}
_DEFAULT_REASONS = {"bad_container": "container", "bad_header": "header", "bad_record": "record"}


class WireError(Exception):
    """
    A rejected batch. `code` is "bad_container", "bad_header" or "bad_record" (A3) and `reason` is one
    of a fixed set of identifiers; the message is the fixed text of the code. None of them contains any
    part of the input, and the error is never chained to an exception that could.
    """

    def __init__(self, code: str, reason: Optional[str] = None) -> None:
        if reason is None:
            reason = _DEFAULT_REASONS.get(code, "")
        if _REASONS.get(reason) != code:
            raise ValueError("unknown wire error code or reason")
        super().__init__(_MESSAGES[code])
        self.code = code
        self.reason = reason

    def __reduce__(self):
        return (type(self), (self.code, self.reason))


# --- Records and batches ---------------------------------------------------------------------------

@dataclass(frozen=True, slots=True)
class WireRecord:
    """One raw ring record as uploaded. Identity is (tag, ring_ms, body); ctl and flags are kept as sent."""

    ring_ms: int
    tag: int
    ctl: int
    flags: int
    body: bytes


# --- Header model (A2) -----------------------------------------------------------------------------

_UUID4 = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
_SERIAL = re.compile(r"[A-Za-z0-9]{1,32}")


@lru_cache(maxsize=1)
def _known_zones() -> frozenset:
    """
    The IANA names this server can load, without host aliases (with the system's zone path
    available_timezones() lists localtime; Anaconda's lists build/etc/localtime). A set lookup: a name
    from a client never touches the disk.
    """
    return frozenset(name for name in zoneinfo.available_timezones() if name.rsplit("/", 1)[-1] not in _NOT_ZONES)


def known_zone(name: str) -> bool:
    """
    Whether the server knows this zone name: it is in zoneinfo.available_timezones() and its last path
    component is not localtime or posixrules (amendment 2 B-E2).

    The header parser does NOT ask this: a zone name on the wire is an ordinary string, and an unknown one
    rejects nothing. It is for the code that turns a stored name into a zone (`store`, `pipeline`), which
    calls ZoneInfo(name) only when this is true and otherwise uses the entry's utc_offset_s (amendment 3
    C3-A2). The set is read once per process, so a zone file that vanishes later can still fail to load.
    """
    return isinstance(name, str) and name in _known_zones()


def _utf8_text(value: str) -> str:
    # A JSON escape can produce a lone surrogate, which could not be stored as UTF-8 text later.
    try:
        value.encode("utf-8")
    except UnicodeEncodeError:
        raise ValueError("not encodable as UTF-8") from None
    return value


def _uuid4(value: str) -> str:
    if not _UUID4.fullmatch(value):
        raise ValueError("not a lowercase UUIDv4")
    return value


def _serial(value: str) -> str:
    if not _SERIAL.fullmatch(value):
        raise ValueError("not a serial")
    return value


Text = Annotated[StrictStr, Field(max_length=MAX_STRING), AfterValidator(_utf8_text)]
Uuid4 = Annotated[StrictStr, Field(max_length=MAX_STRING), AfterValidator(_uuid4)]
Serial = Annotated[StrictStr, Field(max_length=MAX_STRING), AfterValidator(_serial)]
# A zone name is a string under the same rule as any other and nothing more: the zone database is not
# consulted, because a header the server refuses is refused for ever (amendment 2 B-A2, B-E2). known_zone()
# tells the decoder whether to resolve it by name or by its offset.
ZoneName = Text
Int53 = Annotated[StrictInt, Field(ge=0, lt=INT_LIMIT)]
Byte = Annotated[StrictInt, Field(ge=0, le=0xFF)]
Percent = Annotated[StrictInt, Field(ge=0, le=100)]
UtcOffset = Annotated[StrictInt, Field(ge=-UTC_OFFSET_LIMIT_S, le=UTC_OFFSET_LIMIT_S)]
Version = Annotated[StrictInt, Field(ge=1, le=1)]    # not Literal[1], which accepts true and 1.0


class _HeaderPart(BaseModel):
    model_config = ConfigDict(extra="forbid", frozen=True)


class HeaderRing(_HeaderPart):
    serial: Serial
    hardware_id: Optional[Text]
    firmware: Optional[Text]
    bootloader: Optional[Text]
    api: Optional[Text]


class HeaderSession(_HeaderPart):
    id: Uuid4
    seq: Int53
    final: StrictBool
    cursor_start_ms: Int53
    cursor_end_ms: Int53
    captured_at_ms: Int53


class HeaderPhone(_HeaderPart):
    time_ms: Int53
    tz: ZoneName
    utc_offset_s: UtcOffset
    app: Text
    os: Text
    model: Text


class HeaderBattery(_HeaderPart):
    percent: Percent
    charging_progress: Byte
    charging_recommended: Byte
    at_ms: Int53


class HeaderClockSet(_HeaderPart):
    unix_s: Int53
    tz_byte: Byte
    at_ms: Int53


class HeaderAnchor(_HeaderPart):
    ring_ms: Int53
    unix_ms: Int53


class HeaderTzEntry(_HeaderPart):
    at_ms: Int53
    tz: ZoneName
    utc_offset_s: UtcOffset


class BatchHeader(_HeaderPart):
    """
    The header of A2. Every key is required (nullable ones may be null) and unknown keys are rejected at
    every level. Integers are JSON integers, never booleans or floats; strings are at most 64 characters.
    """

    v: Version
    batch_id: Uuid4
    ring: HeaderRing
    session: HeaderSession
    phone: HeaderPhone
    battery: Optional[HeaderBattery]
    clock_set: Optional[HeaderClockSet]
    anchor: Optional[HeaderAnchor]
    tz_log: Annotated[List[HeaderTzEntry], Field(max_length=MAX_TZ_LOG)]

    @model_validator(mode="after")
    def _anchor_only_in_final_batch(self) -> "BatchHeader":
        if self.anchor is not None and not self.session.final:
            raise ValueError("an anchor is allowed only when final is true")
        return self


@dataclass(frozen=True)
class Batch:
    header: BatchHeader
    header_json: bytes
    records: List[WireRecord]


# --- Parsing ---------------------------------------------------------------------------------------

def _require_bytes(value: Any, name: str) -> None:
    if not isinstance(value, (bytes, bytearray)):
        raise TypeError(f"{name} must be bytes")


def _record_fault(ring_ms: int, tag: int, ctl: int, flags: int) -> Optional[str]:
    """The record rules of A1, in order; None when the record satisfies all of them."""
    if ring_ms >= RING_MS_LIMIT:
        return "ring_ms"
    if tag < MIN_TAG:
        return "tag"
    if flags not in ALLOWED_FLAGS:
        return "flags"
    if not flags & FLAG_CTL and ctl != 0:
        return "ctl"
    return None


def parse_container(data: bytes) -> Tuple[bytes, List[WireRecord]]:
    """
    Check the framing and the record rules of A1 and split a body into its header bytes and records.
    The header bytes are returned as they are; parse_header validates them.
    """
    _require_bytes(data, "data")
    size = len(data)
    if size > MAX_BODY_BYTES:
        raise WireError("bad_container", "size")
    with memoryview(data) as view:
        if view[:4] != MAGIC:
            raise WireError("bad_container", "magic")
        if size < _PREFIX.size:
            raise WireError("bad_container", "header_len")
        _, header_len = _PREFIX.unpack_from(view, 0)
        if not HEADER_LEN_MIN <= header_len <= HEADER_LEN_MAX:
            raise WireError("bad_container", "header_len")
        offset = _PREFIX.size + header_len
        if offset > size:
            raise WireError("bad_container", "header_truncated")
        header_json = bytes(view[_PREFIX.size:offset])
        if offset + _U32.size > size:
            raise WireError("bad_container", "count_missing")
        (count,) = _U32.unpack_from(view, offset)
        offset += _U32.size
        if count > MAX_RECORDS:
            raise WireError("bad_container", "record_count")
        if count * RECORD_HEADER_LEN > size - offset:
            raise WireError("bad_container", "record_truncated")
        records = []
        for _ in range(count):
            if offset + RECORD_HEADER_LEN > size:
                raise WireError("bad_container", "record_truncated")
            ring_ms, tag, ctl, flags, body_len = _RECORD.unpack_from(view, offset)
            fault = _record_fault(ring_ms, tag, ctl, flags)
            if fault is not None:
                raise WireError("bad_record", fault)
            offset += RECORD_HEADER_LEN
            end = offset + body_len
            if end > size:
                raise WireError("bad_container", "record_truncated")
            records.append(WireRecord(ring_ms, tag, ctl, flags, bytes(view[offset:end])))
            offset = end
        if offset != size:
            raise WireError("bad_record", "trailing")
    return header_json, records


class _DuplicateKey(Exception):
    pass


def _object_without_duplicates(pairs: List[Tuple[str, Any]]) -> Dict[str, Any]:
    result = dict(pairs)
    if len(result) != len(pairs):
        raise _DuplicateKey()
    return result


def _reject_constant(name: str) -> Any:
    raise ValueError("NaN and Infinity are not JSON")


def _load_json(raw: bytes) -> Tuple[Any, Optional[str]]:
    """The decoded JSON value, or a reason. Nothing raised here carries over into the WireError."""
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        return None, "utf8"
    try:
        value = json.loads(text, object_pairs_hook=_object_without_duplicates, parse_constant=_reject_constant)
    except _DuplicateKey:
        return None, "duplicate_key"
    except (ValueError, RecursionError):
        return None, "json"
    return value, None


def _validate_header(value: Any) -> Tuple[Optional[BatchHeader], Optional[str]]:
    try:
        return BatchHeader.model_validate(value), None
    except ValidationError:
        return None, "schema"


def parse_header(header_json: bytes) -> BatchHeader:
    """Validate header bytes against A2."""
    _require_bytes(header_json, "header_json")
    if not HEADER_LEN_MIN <= len(header_json) <= HEADER_LEN_MAX:
        raise WireError("bad_header", "header_size")
    if header_json.count(b"[") + header_json.count(b"{") > MAX_HEADER_BRACKETS:
        raise WireError("bad_header", "depth")
    value, reason = _load_json(bytes(header_json))
    if reason is None:
        header, reason = _validate_header(value)
    if reason is not None:
        raise WireError("bad_header", reason)
    return header


def parse_batch(data: bytes) -> Batch:
    """A whole upload body: the container and its records first, then the header."""
    header_json, records = parse_container(data)
    return Batch(header=parse_header(header_json), header_json=header_json, records=records)


# --- Encoding --------------------------------------------------------------------------------------

def _is_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _encoding_fault(record: WireRecord) -> Optional[str]:
    """Why a record cannot be encoded so that parse_container accepts it; None when it can."""
    # First what the layout can hold at all, then the record rules exactly as the parser applies them.
    for name, high in (("ring_ms", 2 ** 64 - 1), ("tag", 0xFF), ("ctl", 0xFF), ("flags", 0xFF)):
        value = getattr(record, name)
        if not _is_int(value) or not 0 <= value <= high:
            return name
    if not isinstance(record.body, (bytes, bytearray)) or len(record.body) > MAX_RECORD_BODY:
        return "body"
    return _record_fault(record.ring_ms, record.tag, record.ctl, record.flags)


def encode_batch(header_json: bytes, records: Sequence[WireRecord]) -> bytes:
    """
    An ORB1 body from header bytes, sent exactly as given and not validated, and records in delivery
    order. It refuses, with the WireError that parse_container would raise, to build a body that
    parse_container would reject, or one the layout cannot hold.
    """
    _require_bytes(header_json, "header_json")
    if not HEADER_LEN_MIN <= len(header_json) <= HEADER_LEN_MAX:
        raise WireError("bad_container", "header_len")
    if len(records) > MAX_RECORDS:
        raise WireError("bad_container", "record_count")
    parts = [_PREFIX.pack(MAGIC, len(header_json)), bytes(header_json), _U32.pack(len(records))]
    size = _PREFIX.size + len(header_json) + _U32.size
    for record in records:
        if not isinstance(record, WireRecord):
            raise TypeError("records must be WireRecord instances")
        fault = _encoding_fault(record)
        if fault is not None:
            raise WireError("bad_record", fault)
        body = bytes(record.body)
        parts.append(_RECORD.pack(record.ring_ms, record.tag, record.ctl, record.flags, len(body)))
        parts.append(body)
        size += RECORD_HEADER_LEN + len(body)
    if size > MAX_BODY_BYTES:
        raise WireError("bad_container", "size")
    return b"".join(parts)
