"""
Local wall-clock time for export timestamps.

Oura's exports mix time zones: sleep sessions carry the local offset of the night, but the
high-frequency files (heart rate, skin temperature, ...) are in UTC. The database stores plain
local wall-clock times, so every timestamp with an offset is converted to the local time in
effect at that moment. Which zone that was comes from the export's timezone.csv (one row per
time zone change); without it, this machine's own zone is used.
"""
from __future__ import annotations

import bisect
import logging
import re
from datetime import datetime, timedelta, timezone, tzinfo
from typing import List, Optional, Tuple
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

import pandas as pd

logger = logging.getLogger("Timezones")

_OFFSET_TEXT = re.compile(r"^(?:UTC|GMT)?\s*([+-])(\d{1,2}):?(\d{2})?$", re.IGNORECASE)


def _zone_from_identifier(value) -> Optional[tzinfo]:
    name = str(value or "").strip()
    if not name or name.lower() in ("nan", "none", "null"):
        return None
    try:
        return ZoneInfo(name)
    except (ZoneInfoNotFoundError, ValueError):
        return None


def _zone_from_offset(value) -> Optional[tzinfo]:
    """A fixed offset from '+02:00' / '-0500', or a number of hours, minutes or seconds east of UTC."""
    if value is None or (isinstance(value, float) and pd.isna(value)):
        return None
    raw = str(value).strip()
    match = _OFFSET_TEXT.match(raw)
    if match:
        sign = -1 if match.group(1) == "-" else 1
        minutes = int(match.group(2)) * 60 + int(match.group(3) or 0)
        return timezone(sign * timedelta(minutes=minutes))
    try:
        number = float(raw)
    except ValueError:
        return None
    magnitude = abs(number)
    if magnitude <= 14:
        delta = timedelta(hours=number)
    elif magnitude <= 14 * 60:
        delta = timedelta(minutes=number)
    elif magnitude <= 14 * 3600:
        delta = timedelta(seconds=number)
    else:
        return None
    return timezone(delta)


def _utc(value) -> Optional[datetime]:
    try:
        dt = pd.to_datetime(str(value).replace('"', ""), format="ISO8601").to_pydatetime()
    except (ValueError, TypeError):
        return None
    if dt.tzinfo is None:
        return None  # a change without an offset can't be placed in time reliably
    return dt.astimezone(timezone.utc)


class TimezoneMap:
    """Which time zone was in effect when (sorted changes; before the first one, the first zone applies)."""

    def __init__(self, changes: Optional[List[Tuple[datetime, tzinfo]]] = None):
        self._changes = sorted(changes or [], key=lambda c: c[0])
        self._starts = [c[0] for c in self._changes]

    @classmethod
    def from_frame(cls, frame: Optional[pd.DataFrame]) -> "TimezoneMap":
        """From timezone.csv (timestamp; identifier; offset). Rows that can't be read are skipped."""
        if frame is None or frame.empty or "timestamp" not in frame.columns:
            return cls()
        changes = []
        for _, row in frame.iterrows():
            when = _utc(row.get("timestamp"))
            zone = _zone_from_identifier(row.get("identifier")) or _zone_from_offset(row.get("offset"))
            if when is not None and zone is not None:
                changes.append((when, zone))
        if len(changes) < len(frame):
            logger.info("timezone.csv: used %d of %d rows", len(changes), len(frame))
        return cls(changes)

    def __bool__(self) -> bool:
        return bool(self._changes)

    def zone_at(self, moment_utc: datetime) -> Optional[tzinfo]:
        if not self._changes:
            return None
        i = bisect.bisect_right(self._starts, moment_utc) - 1
        return self._changes[max(i, 0)][1]

    def to_local_series(self, values: pd.Series) -> pd.Series:
        """
        A column of ISO-8601 strings as naive local wall-clock times (NaT where unreadable).
        Values without an offset are taken as local already. Vectorised: for files with ~10^5 rows.
        """
        text = values.astype(str).str.replace('"', "", regex=False).str.strip()
        has_offset = text.str.contains(r"(?:Z|[+-]\d{2}:?\d{2})$", regex=True)
        out = pd.Series(pd.NaT, index=values.index, dtype="datetime64[ns]")
        naive = ~has_offset
        if naive.any():
            out[naive] = pd.to_datetime(text[naive], format="ISO8601", errors="coerce")
        if has_offset.any():
            utc = pd.to_datetime(text[has_offset], format="ISO8601", utc=True, errors="coerce")
            if not self._changes:
                from dateutil.tz import tzlocal  # this machine's zone, daylight saving included

                out[has_offset] = utc.dt.tz_convert(tzlocal()).dt.tz_localize(None)
            else:
                bounds = [pd.Timestamp(s) for s in self._starts[1:]] + [None]
                for i, (_, zone) in enumerate(self._changes):
                    mask = pd.Series(True, index=utc.index)
                    if i > 0:
                        mask &= utc >= pd.Timestamp(self._starts[i])
                    if bounds[i] is not None:
                        mask &= utc < bounds[i]
                    if mask.any():
                        out[mask[mask].index] = utc[mask].dt.tz_convert(zone).dt.tz_localize(None)
        return out

    def to_local(self, dt: datetime) -> datetime:
        """A timezone-aware datetime as the naive local wall-clock time of that moment."""
        if dt.tzinfo is None:
            return dt
        utc = dt.astimezone(timezone.utc)
        zone = self.zone_at(utc)
        local = utc.astimezone(zone) if zone is not None else utc.astimezone()  # this machine's zone
        return local.replace(tzinfo=None)
