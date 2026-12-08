"""
Ring intervals, read-only (design D2 "Ring intervals", D4 item 4, F2 "Era").

A ring's interval is [cutover_utc_ms, end_utc_ms), end null = open. The local columns `cutover_at`
and `end_at` hold the same instants as naive local time; they serve display and era dates only.
Every function takes a SQLAlchemy Connection (a Session works too) and writes nothing, except
`ring_interval`, which takes the raw sqlite3 connection of ring.db for use inside a ring write
transaction.
"""
import sqlite3
from dataclasses import dataclass
from datetime import date, datetime
from typing import List, Optional, Sequence

from sqlalchemy import Connection, select

from ..models import RingDevice


@dataclass(frozen=True)
class Interval:
    ring_id: int
    serial: str
    start_utc_ms: int
    end_utc_ms: Optional[int]  # None: the interval is open
    start_local: Optional[datetime]  # ring_device.cutover_at
    end_local: Optional[datetime]  # ring_device.end_at


def intervals(conn: Connection) -> List[Interval]:
    """Every ring that has a cutover (ended rings included), by start, then by ring id."""
    rows = conn.execute(
        select(RingDevice.id, RingDevice.serial, RingDevice.cutover_utc_ms, RingDevice.end_utc_ms,
               RingDevice.cutover_at, RingDevice.end_at)
        .where(RingDevice.cutover_utc_ms.is_not(None))
        .order_by(RingDevice.cutover_utc_ms, RingDevice.id)
    ).all()
    return [Interval(ring_id=r[0], serial=r[1], start_utc_ms=r[2], end_utc_ms=r[3], start_local=r[4],
                     end_local=r[5]) for r in rows]


def ring_interval(conn: sqlite3.Connection, ring_id: int) -> Optional[tuple[int, Optional[int]]]:
    """
    (cutover_utc_ms, end_utc_ms or None) of one ring, or None when the ring is unknown or has no cutover:
    the shape `derive` takes as `interval`. One SELECT on the caller's connection; it never begins,
    commits or rolls back, so inside an open transaction it reads that transaction's view.
    """
    row = conn.execute("SELECT cutover_utc_ms, end_utc_ms FROM ring_device WHERE id = ?", (ring_id,)).fetchone()
    if row is None or row[0] is None:
        return None
    return (row[0], row[1])


def first_cutover_local(conn: Connection) -> Optional[datetime]:
    """The earliest `cutover_at` of any ring, or None when no ring has one."""
    values = conn.execute(select(RingDevice.cutover_at).where(RingDevice.cutover_at.is_not(None))).scalars()
    return min(values, default=None)


def era_boundaries(conn: Connection) -> List[date]:
    """The local dates of every ring's `cutover_at` and `end_at`, sorted (repeats kept)."""
    rows = conn.execute(select(RingDevice.cutover_at, RingDevice.end_at)).all()
    return sorted(value.date() for row in rows for value in row if value is not None)


def era_index(boundaries: Sequence[date], day: date) -> int:
    """
    The number of boundary dates strictly before `day`. A boundary day belongs to the era before it
    (the night that ended that morning is the old source's); the day after starts a new era.
    """
    return sum(1 for boundary in boundaries if boundary < day)
