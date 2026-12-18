"""Personal baselines: where a day sits against the 28 days before it."""
from __future__ import annotations

from typing import Optional

from . import constants as C
from .data import DateLike, as_date, check_range, days, good_direction, meta, metric_ids, mval, num, \
    resolve_range, snapshot
from .data import metric_id as parse_metric_id


def status_of(z: Optional[float], n: int) -> str:
    if n < C.BASELINE_MIN_VALUES or z is None:
        return "unknown"
    if z >= C.STATUS_Z:
        return "above"
    if z <= -C.STATUS_Z:
        return "below"
    return "normal"


def baselines(day: DateLike = None, ids=None, allow_own: bool = False) -> dict:
    """
    Each metric's value on `day` (default: the last data day) against its personal baseline:
    median and 25th-75th percentile of the 28 days before, robust z and a status.
    Own score ids are accepted only with allow_own (the web's two routes; the advisor never passes it).
    """
    snap = snapshot()
    ids = metric_ids(ids, allow_own=allow_own)
    d = as_date(day, "day")
    if d is None:
        d = snap.last
    if d is None:  # empty database
        return {"day": None, "window_days": C.BASELINE_WINDOW_DAYS, "metrics": []}
    check_range(d, d, ("day", "day"))
    snap.ensure(ids)
    out = []
    for mid in ids:
        st = snap.baseline(mid, d, d)
        n = int(st["n"][0])
        enough = n >= C.BASELINE_MIN_VALUES
        z = num(st["z"][0], 2)
        status = status_of(z, n)
        out.append({
            **meta(mid),
            "value": mval(mid, st["value"][0]),
            "baseline": mval(mid, st["median"][0]) if enough else None,
            "low": mval(mid, st["q25"][0]) if enough else None,
            "high": mval(mid, st["q75"][0]) if enough else None,
            "z": z if status != "unknown" else None,
            "status": status,
            "good": good_direction(mid, z) if status in ("above", "below") else None,
            "n": n,
        })
    return {"day": d.isoformat(), "window_days": C.BASELINE_WINDOW_DAYS, "metrics": out}


def baseline_series(metric_id: str, start: DateLike = None, end: DateLike = None, allow_own: bool = False) -> dict:
    """Daily values with the rolling baseline band (median, 25th-75th percentile) for charts; allow_own as above."""
    mid = parse_metric_id(metric_id, "id", allow_own=allow_own)
    snap = snapshot()
    s, e = resolve_range(snap, start, end, C.DEFAULT_WINDOW_DAYS)
    result = {**meta(mid), "points": []}
    if snap.empty:
        return result
    st = snap.baseline(mid, s, e)
    enough = st["n"] >= C.BASELINE_MIN_VALUES
    for i, d in enumerate(days(s, e)):
        ok = bool(enough[i])
        result["points"].append({
            "t": d.isoformat(),
            "v": mval(mid, st["value"][i]),
            "baseline": mval(mid, st["median"][i]) if ok else None,
            "low": mval(mid, st["q25"][i]) if ok else None,
            "high": mval(mid, st["q75"][i]) if ok else None,
        })
    return result
