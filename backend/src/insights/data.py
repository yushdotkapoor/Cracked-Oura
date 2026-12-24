"""
Data access for the insights engine: a cached snapshot of every daily metric, plus the
parameter parsing and JSON helpers shared by the analyses.

The snapshot is keyed on the database file's mtime and size (and the WAL file's, if any), so
a sync or import invalidates it automatically; nothing is recomputed between data changes.
The own calories also depend on the owner's profile, so a new profile replaces it too.
Metric columns load lazily, so an endpoint that needs 13 metrics never pays for all 55.
"""
from __future__ import annotations

import math
import os
import threading
from datetime import date, datetime, timedelta
from typing import Dict, Iterable, List, Optional, Sequence, Tuple, Union

import numpy as np
import pandas as pd

from backend.src import metric_catalog as mc
from backend.src.ring.intervals import era_boundaries, era_index

from . import constants as C
from . import stats

DateLike = Union[date, str, None]


class InsightsError(ValueError):
    """Invalid parameters (the API answers 400 with the message)."""


# --- Snapshot cache ------------------------------------------------------------------------------

def _db_signature() -> tuple:
    from backend.src.database import DB_PATH  # late import: the data dir is resolved at import time

    parts = []
    for suffix in ("", "-wal"):
        try:
            st = os.stat(DB_PATH + suffix)
            parts.append((st.st_mtime_ns, st.st_size))
        except OSError:
            parts.append(None)
    return (DB_PATH, tuple(parts))


class Snapshot:
    """Every day from the first to the last data day; values as float arrays indexed by day offset."""

    def __init__(self, signature: tuple):
        self.signature = signature
        rng = mc.data_range()
        self.first: Optional[date] = rng[0] if rng else None
        self.last: Optional[date] = rng[1] if rng else None
        self.n = (self.last - self.first).days + 1 if rng else 0
        # Era boundary dates (every ring's cutover and end, local), loaded once per snapshot.
        with mc._engine().connect() as conn:
            self.boundaries: List[date] = era_boundaries(conn)
        self._values: Dict[str, np.ndarray] = {}
        self._tags: Optional[pd.DataFrame] = None
        self._memo: Dict[tuple, object] = {}
        self._lock = threading.RLock()

    @property
    def empty(self) -> bool:
        return self.first is None

    def pos(self, day: date) -> int:
        return (day - self.first).days

    def era(self, day: date) -> int:
        """
        The number of boundary dates strictly before `day`: days with the same number have the same data
        source. A boundary day itself belongs to the era before it.
        """
        return era_index(self.boundaries, day)

    def era_mask(self, metric_id: str, start: date, end: date, of: date) -> Optional[np.ndarray]:
        """
        For a metric whose method changes with the source: True for each day in [start, end] whose era
        differs from that of `of` (its value must not enter a statistic about `of`). None when nothing is
        masked: another metric, or no boundary at all.
        """
        if metric_id not in C.METHOD_CHANGE_METRICS or not self.boundaries:
            return None
        own = self.era(of)
        return np.array([self.era(start + timedelta(days=i)) != own for i in range((end - start).days + 1)],
                        dtype=bool)

    def ensure(self, ids: Iterable[str]) -> None:
        """Loads every listed metric that isn't cached yet, in one query per table."""
        missing = [i for i in dict.fromkeys(ids) if i not in self._values]
        if not missing:
            return
        with self._lock:
            missing = [i for i in missing if i not in self._values]
            if not missing:
                return
            if self.empty:
                for i in missing:
                    self._values[i] = np.empty(0)
                return
            df = mc.load_daily(missing, self.first, self.last)
            for i in missing:
                self._values[i] = df[i].to_numpy(dtype=float, na_value=np.nan)

    def values(self, metric_id: str) -> np.ndarray:
        """The whole history of one metric (length n, NaN where missing)."""
        self.ensure([metric_id])
        return self._values[metric_id]

    def series(self, metric_id: str, start: date, end: date) -> np.ndarray:
        """One value per day in [start, end]; NaN outside the data or where missing."""
        length = (end - start).days + 1
        out = np.full(max(length, 0), np.nan)
        if self.empty or length <= 0:
            return out
        vals = self.values(metric_id)
        a, b = self.pos(start), self.pos(end)
        lo, hi = max(a, 0), min(b, self.n - 1)
        if lo <= hi:
            out[lo - a:hi - a + 1] = vals[lo:hi + 1]
        return out

    def baseline(self, metric_id: str, start: date, end: date) -> Dict[str, np.ndarray]:
        """
        Rolling personal baseline for each day in [start, end]: window stats of the
        BASELINE_WINDOW_DAYS before that day, plus the day's value and robust z.
        """
        length = (end - start).days + 1
        if self.empty:
            nan = np.full(length, np.nan)
            return {"n": np.zeros(length, dtype=int), "median": nan, "q25": nan, "q75": nan,
                    "scale": np.zeros(length), "value": nan, "z": nan}
        vals = self.values(metric_id)
        positions = np.arange(self.pos(start), self.pos(end) + 1)
        windows = stats.trailing_windows(vals, positions)
        if metric_id in C.METHOD_CHANGE_METRICS and self.boundaries:
            # Row k is the window of evaluated day positions[k]; cell j is the day `width - j` days before
            # it. A cell from another era than its own row's day is not part of that day's "usual". The
            # mask is per row, because the evaluated days can span eras.
            width = windows.shape[1]
            lo = int(positions[0]) - width if positions.size else 0
            eras = np.array([self.era(self.first + timedelta(days=int(p)))
                             for p in range(lo, int(positions[-1]) + 1)]) if positions.size else np.empty(0)
            cell_eras = eras[(positions[:, None] + np.arange(-width, 0)[None, :]) - lo]
            row_eras = eras[positions - lo]
            windows = np.where(cell_eras != row_eras[:, None], np.nan, windows)
        if metric_id == "own.active_calories" and positions.size:
            # A partly covered day is neither part of a usual range nor compared with one: missing hours aren't quiet.
            partly = self._partly_covered()
            near = positions[:, None] + np.arange(-windows.shape[1], 1)[None, :]  # the window, then the day
            hidden = np.isin(near, partly)
            windows = np.where(hidden[:, :-1] | hidden[:, -1:], np.nan, windows)
        st = stats.window_stats(windows, C.MIN_SCALE.get(metric_id, 0.0))
        st["value"] = self.series(metric_id, start, end)
        st["z"] = stats.robust_z(st["value"], st)
        return st

    def _partly_covered(self) -> np.ndarray:
        """The positions of the days whose active calories come from less than energy.FULL_COVERED_MIN minutes."""
        from backend.src import energy

        def compute():
            with mc._engine().connect() as conn:
                covered = energy.load(conn, [energy.COVERED], self.first, self.last).get(energy.COVERED, {})
            return np.array([self.pos(d) for d, n in covered.items() if n < energy.FULL_COVERED_MIN], dtype=int)

        return self.memo(("partly covered",), compute)

    def tags(self) -> pd.DataFrame:
        """All tag events (columns of metric_catalog.load_tag_events)."""
        if self._tags is None:
            with self._lock:
                if self._tags is None:
                    if self.empty:
                        self._tags = pd.DataFrame(columns=["id", "code", "label", "start_time", "end_time", "day",
                                                           "night_day"])
                    else:
                        self._tags = mc.load_tag_events(self.first - timedelta(days=2), self.last + timedelta(days=2))
        return self._tags

    def tags_by_day(self, field: str, start: date, end: date) -> Dict[date, List[Tuple[str, str]]]:
        """(code, label) of the tags per `field` day ('day' logged or 'night_day' affected) in [start, end]."""
        tags = self.tags()
        out: Dict[date, List[Tuple[str, str]]] = {}
        if tags.empty:
            return out
        sel = tags[(tags[field] >= start) & (tags[field] <= end)]
        for d, code, label in zip(sel[field], sel["code"], sel["label"]):
            if (code, label) not in out.setdefault(d, []):
                out[d].append((code, label))
        return out

    def night_tags(self, start: date, end: date) -> Dict[date, List[str]]:
        """Tag labels per night_day in [start, end] (the nights a tag can affect)."""
        return {d: [label for _, label in items] for d, items in self.tags_by_day("night_day", start, end).items()}

    def memo(self, key: tuple, compute):
        """Caches a derived result for the life of this snapshot (i.e. until the data changes)."""
        if key in self._memo:
            return self._memo[key]
        value = compute()
        with self._lock:
            if len(self._memo) > 64:
                self._memo.clear()
            self._memo[key] = value
        return value


_cache_lock = threading.Lock()
_snapshot: Optional[Snapshot] = None


def snapshot() -> Snapshot:
    """The current snapshot; rebuilt when the database file or the energy profile changed."""
    from backend.src import energy  # late import, as in _db_signature

    global _snapshot
    signature = (_db_signature(), energy.profile())
    with _cache_lock:
        if _snapshot is None or _snapshot.signature != signature:
            _snapshot = Snapshot(signature)
        return _snapshot


def invalidate_cache() -> None:
    """Drops the cached snapshot (the next call reloads). Not needed after normal writes."""
    global _snapshot
    with _cache_lock:
        _snapshot = None


# --- Parameters ----------------------------------------------------------------------------------

def as_date(value: DateLike, name: str) -> Optional[date]:
    if value is None:
        return None
    if isinstance(value, datetime):
        return value.date()
    if isinstance(value, date):
        return value
    if isinstance(value, str):
        text = value.strip()
        if text == "" or text.lower() == "latest":
            return None
        try:
            return date.fromisoformat(text)
        except ValueError:
            pass
    raise InsightsError(f"Invalid {name} '{value}': expected a date as YYYY-MM-DD")


def _known(mid: str, allow_own: bool) -> bool:
    """An id the caller may name: an own score only where it passes allow_own (the own baselines and history)."""
    return mid in mc.SHARED or (allow_own and mid in mc.CATALOG)


def metric_id(value, name: str = "id", allow_own: bool = False) -> str:
    if not isinstance(value, str) or not value.strip():
        raise InsightsError(f"Missing {name}: give a metric id such as 'sleep.score'")
    value = value.strip()
    if not _known(value, allow_own):
        raise InsightsError(f"Unknown metric '{value}' for {name}")
    return value


def metric_ids(value, name: str = "ids", default: Sequence[str] = C.KEY_METRICS,
               allow_own: bool = False) -> List[str]:
    if value is None or (isinstance(value, str) and not value.strip()):
        return list(default)
    if isinstance(value, str):
        items = [v for v in (p.strip() for p in value.split(",")) if v]
    elif isinstance(value, (list, tuple, set)):
        items = [str(v).strip() for v in value if str(v).strip()]
    else:
        raise InsightsError(f"Invalid {name}: expected a comma-separated list of metric ids")
    if not items:
        return list(default)
    unknown = [i for i in items if not _known(i, allow_own)]
    if unknown:
        raise InsightsError(f"Unknown metric '{unknown[0]}' in {name}")
    return list(dict.fromkeys(items))


def as_lag(value) -> int:
    if value is None or (isinstance(value, str) and not value.strip()):
        return 0
    try:
        lag = int(str(value).strip()) if not isinstance(value, bool) else None
    except ValueError:
        lag = None
    if lag not in (0, 1):
        raise InsightsError(f"Invalid lag '{value}': use 0 (same day) or 1 (next day)")
    return lag


def as_float(value, name: str, default: float, lo: float, hi: float) -> float:
    if value is None or (isinstance(value, str) and not value.strip()):
        return default
    try:
        f = float(str(value).strip()) if not isinstance(value, bool) else math.nan
    except ValueError:
        f = math.nan
    if not (lo <= f <= hi):
        raise InsightsError(f"Invalid {name} '{value}': expected a number from {lo:g} to {hi:g}")
    return f


def as_int(value, name: str, default: int, lo: int, hi: int) -> int:
    if value is None or (isinstance(value, str) and not value.strip()):
        return default
    try:
        i = int(str(value).strip()) if not isinstance(value, bool) else None
    except ValueError:
        i = None
    if i is None or not (lo <= i <= hi):
        raise InsightsError(f"Invalid {name} '{value}': expected a whole number from {lo} to {hi}")
    return i


def default_end(snap: Snapshot) -> date:
    return snap.last or date.today()


def resolve_range(snap: Snapshot, start: DateLike, end: DateLike, default_days: int,
                  names: Tuple[str, str] = ("start", "end")) -> Tuple[date, date]:
    """Parses and validates a date window; defaults to the default_days ending on the last data day."""
    s, e = as_date(start, names[0]), as_date(end, names[1])
    if e is None:
        e = default_end(snap)
        if s is not None and s > e:
            e = s + timedelta(days=default_days - 1)
    if s is None:
        s = e - timedelta(days=default_days - 1)
    check_range(s, e, names)
    return s, e


def check_range(start: date, end: date, names: Tuple[str, str] = ("start", "end")) -> None:
    if start > end:
        raise InsightsError(f"{names[0]} ({start.isoformat()}) is after {names[1]} ({end.isoformat()})")
    if (end - start).days + 1 > C.MAX_RANGE_DAYS:
        raise InsightsError(f"Date range too long: at most {C.MAX_RANGE_DAYS} days")


def days(start: date, end: date) -> List[date]:
    return [start + timedelta(days=i) for i in range((end - start).days + 1)]


# --- JSON helpers --------------------------------------------------------------------------------

def num(value, digits: int) -> Optional[float]:
    """A JSON-safe rounded float (None for missing / NaN / inf)."""
    if value is None:
        return None
    try:
        f = float(value)
    except (TypeError, ValueError):
        return None
    if math.isnan(f) or math.isinf(f):
        return None
    return round(f, digits) + 0.0  # + 0.0 turns -0.0 into 0.0


def sig(value, digits: int = 3) -> Optional[float]:
    """Rounded to significant digits (for p-values, which can be tiny)."""
    f = num(value, 300)
    if f is None:
        return None
    return float(f"{f:.{digits}g}")


def mval(mid: str, value) -> Optional[float]:
    """A metric value / mean / baseline, rounded one decimal finer than the metric displays."""
    return num(value, mc.CATALOG[mid].decimals + 1)


def pct_change(mid: str, new, ref) -> Optional[float]:
    """Percent change of new vs ref, or None where a percentage would be meaningless."""
    if mid in C.NO_PERCENT_METRICS or new is None or ref is None:
        return None
    if not (np.isfinite(new) and np.isfinite(ref)) or ref <= 0:
        return None
    return num((new - ref) / ref * 100.0, 1)


def good_direction(mid: str, direction: float) -> Optional[bool]:
    """True if a change in this direction (>0 up, <0 down) is good for the metric, None if neutral."""
    hib = mc.CATALOG[mid].higher_is_better
    if hib is None or direction is None or not np.isfinite(direction) or direction == 0:
        return None
    return (direction > 0) == hib


def meta(mid: str) -> dict:
    m = mc.CATALOG[mid]
    return {"id": mid, "label": m.label, "unit": m.unit}


def nanmean(a: np.ndarray) -> Optional[float]:
    a = a[~np.isnan(a)]
    return float(a.mean()) if a.size else None


def nanmedian(a: np.ndarray) -> Optional[float]:
    a = a[~np.isnan(a)]
    return float(np.median(a)) if a.size else None
