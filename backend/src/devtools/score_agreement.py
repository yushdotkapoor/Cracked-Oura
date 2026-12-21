"""
WP-OS4: the own scores' agreement script. The owner runs it on the server and pastes its output; it prints only
allow-listed aggregates, as JSON lines that emit() checks: never a day, a night's value or an error text.

    backend/venv/bin/python -m backend.src.devtools.score_agreement oura --part development
    backend/venv/bin/python -m backend.src.devtools.score_agreement oura --part h1 [--ledger PATH]
    backend/venv/bin/python -m backend.src.devtools.score_agreement ring --candidate items-motion-1 [--diary PATH]
    backend/venv/bin/python -m backend.src.devtools.score_agreement activity --part development [--ledger PATH]

`oura` runs V1 (our formulas on Oura's per-night features vs Oura's scores) and V2 (both sleep/wake candidates on
Oura-era slots vs Oura's values; stages are stubbed) on one part of the Oura-era nights: the oldest 60 % are
`development`, then `h1` (20 %) and `h2` (the newest 20 %). h1 and h2 are held out: each opens once, and the
ledger (--ledger, default ~/own-scores-ledger.json, mode 0600, never inside the repository) records the opening
once the run has succeeded and before anything is printed; a failed run (DatabaseChanged included) leaves the
ledger as it was, so it can be run again. h2 opens only after h1. V1 readiness statistics leave out nights from
2026-12-01 on (OURA_READINESS_CHANGED); the split does not. If too few h2 nights are left for the readiness score's
r, rho and kappa, h2 is refused (NoReadinessAnswer) and the ledger keeps it unopened.
`ring` runs V3 (the same quantities in both eras: the last 60 Oura nights vs the first 28·k ring nights) and,
with --diary, V4 (the candidate's TST and latency vs a morning diary). Both report only at 28·k nights. `ring`
neither reads nor writes a ledger and prints no Oura score, contributor or agreement statistic.
`activity` runs V1 for the activity score (3.8) on the same parts of the same days (the Oura-era main nights) as
`oura`, with its own ledger (default ~/own-scores-activity-ledger.json) and ledger_id; `oura` prints no activity
line and an `activity` run never touches the sleep/readiness ledger (amendment 2026-12-18 b).

The database is opened read-only (mode=ro&immutable=1); best on a restored copy (--db). If the file or its -wal
changes during the run, only a DatabaseChanged error is printed: run it again. On any error only
{"section": "meta", "statistic": "error", "value": <exception class name>} is printed, and the exit code is 1.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import math
import os
import re
import secrets
import sqlite3
import subprocess
import sys
import warnings
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from typing import Callable, Optional, Protocol

import numpy as np

# --- The allow-list (design 5.5) ---

KEYS = ("section", "component", "metric", "statistic", "value", "n_bin")
SECTIONS = {"V1", "V2", "V3", "V4", "meta", "anchors"}
CANDIDATES = ("items-motion-1", "own-sw-1")
COMPONENTS = {None, "sleep", "readiness", "activity", "stages", "oura_era", "ring_era", *CANDIDATES}
SLEEP_CONTRIBUTORS = ("total_sleep", "efficiency", "latency", "restfulness", "timing")
READINESS_CONTRIBUTORS = ("resting_heart_rate", "hrv_balance", "body_temperature", "early_hrv", "recovery_index",
                          "sleep_balance", "previous_night")
# Oura redefined its readiness score in December 2026: V1 readiness leaves out nights from this day on. The split and
# the ledger boundaries keep every night.
OURA_READINESS_CHANGED = date(2026, 12, 1)
ACTIVITY_CONTRIBUTORS = ("meet_daily_targets", "move_every_hour", "stay_active")
V2_METRICS = ("tst", "efficiency", "latency", "waso")
V3_SLEEP = ("moving_share", "tst", "efficiency")
V3_READINESS = ("lowest_hr", "ln_rmssd", "early_ln_rmssd", "skin_plateau")
ANCHOR_METRICS = ("sleep_heart_rate", "sleep_hrv", "activity_met")
METRICS = {None, "score", *SLEEP_CONTRIBUTORS, *READINESS_CONTRIBUTORS, *ACTIVITY_CONTRIBUTORS, *V2_METRICS,
           *V3_SLEEP, *V3_READINESS, *ANCHOR_METRICS}
NUMBER_STATISTICS = {"r", "rho", "kappa", "bias", "ba_low", "ba_high", "mae_debiased", "within5", "within10",
                     "accuracy", "sensitivity", "mean", "sd", "q1", "median", "q3", "d", "opening"}
STATISTICS = NUMBER_STATISTICS | {"gate", "match", "package_sha256", "version", "part", "ledger_id",
                                  "ledger_sha256", "lag", "error", "calibration"}
# How derive's 0x72 threshold was set (derive.RING_ACM_CALIBRATION): ring-era moving shares depend on it.
CALIBRATIONS = ("overlap-kappa", "quantile-match", "provisional")
PARTS = ("development", "h1", "h2")
N_BINS = {None, "20-39", "40-79", "80-159", "160+"}
_VERSION = re.compile(r"own-[1-9]")
_ACTIVITY_VERSION = re.compile(r"own-activity-[1-9]")
_HEX64 = re.compile(r"[0-9a-f]{64}")
_HEX32 = re.compile(r"[0-9a-f]{32}")
_IDENTIFIER = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")

_OUT: list[str] = []


def _value_ok(statistic: str, value) -> bool:
    if statistic in NUMBER_STATISTICS:
        return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)
    if statistic == "lag":
        return type(value) is int and -12 <= value <= 12
    if not isinstance(value, str):
        return False
    return bool({
        "gate": lambda v: v in ("pass", "fail"),
        "match": lambda v: v in ("yes", "no", "n/a"),
        "package_sha256": _HEX64.fullmatch, "ledger_sha256": _HEX64.fullmatch, "ledger_id": _HEX32.fullmatch,
        "version": lambda v: _VERSION.fullmatch(v) or _ACTIVITY_VERSION.fullmatch(v) or v in CANDIDATES,
        "part": lambda v: v in PARTS,
        "error": _IDENTIFIER.fullmatch,
        "calibration": lambda v: v in CALIBRATIONS,
    }[statistic](value))


# The rounding grid of each number statistic (5.5); the others take their metric's grid in UNITS.
STAT_GRID = {"r": 0.01, "rho": 0.01, "kappa": 0.01, "d": 0.1, "within5": 5, "within10": 5, "accuracy": 5,
             "sensitivity": 5, "opening": 1}


def _on_grid(statistic: str, section, metric, value) -> bool:
    """A number statistic's value is a multiple of its grid step (defence in depth: the callers round)."""
    if statistic not in NUMBER_STATISTICS:
        return True
    step = STAT_GRID.get(statistic) or unit(section, metric)[1]
    if step is None:
        return False
    q = value / step
    return abs(q - round(q)) <= 1e-6


def emit(line: dict) -> None:
    """Checks one output line against the allow-list and queues it; raises ValueError (no text) otherwise."""
    ok = (isinstance(line, dict) and tuple(sorted(line)) == tuple(sorted(KEYS))
          and line["section"] in SECTIONS and line["component"] in COMPONENTS and line["metric"] in METRICS
          and line["statistic"] in STATISTICS and line["n_bin"] in N_BINS
          and _value_ok(line["statistic"], line["value"])
          and _on_grid(line["statistic"], line["section"], line["metric"], line["value"]))
    if not ok:
        raise ValueError
    _OUT.append(json.dumps({k: line[k] for k in KEYS}))


def _line(section, component, metric, statistic, value, n_bin=None) -> None:
    emit({"section": section, "component": component, "metric": metric, "statistic": statistic,
          "value": value, "n_bin": n_bin})


def flush() -> None:
    """The only writer to stdout."""
    if _OUT:
        sys.stdout.write("\n".join(_OUT) + "\n")
    _OUT.clear()


class ArgumentError(Exception):
    """A bad command line; argparse's own message (which can hold the argument) is never shown."""


class _Parser(argparse.ArgumentParser):
    def error(self, message):
        raise ArgumentError

    def exit(self, status=0, message=None):  # --help and friends print usage; nothing but emit() writes
        raise ArgumentError


def wrapped(work: Callable[[list], None], argv: Optional[list] = None) -> int:
    """The main() rule shared with export_anchor_check: warnings are errors, any exception prints its name only."""
    _OUT.clear()
    with warnings.catch_warnings():
        warnings.simplefilter("error")
        try:
            work(sys.argv[1:] if argv is None else argv)
        except BaseException as exc:
            _OUT.clear()
            _line("meta", None, None, "error", type(exc).__name__)
            flush()
            return 1
    flush()
    return 0


# --- Rounding and statistics ---

# metric -> (factor from the stored unit, grid step). Durations go from seconds to minutes (10 min), shares to
# percent (5 points), HR 1 bpm, ln RMSSD 0.05, temperature 0.1 °C, scores and contributors 1.
UNITS = {"score": (1, 1), "tst": (1 / 60, 10), "latency": (1 / 60, 10), "waso": (1 / 60, 10),
         "efficiency": (1, 5), "moving_share": (100, 5), "lowest_hr": (1, 1), "ln_rmssd": (1, 0.05),
         "early_ln_rmssd": (1, 0.05), "skin_plateau": (1, 0.1)}


def unit(section, metric) -> tuple:
    """(factor, step) of a metric; V1's metrics are all scores or contributors (1), and "latency" and
    "efficiency" name a contributor there but the measure (10 min, 5 points) in V2-V4."""
    return (1, 1) if section == "V1" else UNITS.get(metric, (None, None))


def grid(x: float, step: float):
    """x rounded half up to a multiple of step (an int for whole steps)."""
    q = math.floor(x / step + 0.5) * step
    return int(q) if step >= 1 else round(q, 2)


def n_bin(n: int) -> str:
    if n < 20:
        raise ValueError  # each statistic needs >= 20 nights; callers skip below that
    return "20-39" if n < 40 else "40-79" if n < 80 else "80-159" if n < 160 else "160+"


def _ranks(a: np.ndarray) -> np.ndarray:
    order = np.argsort(a, kind="mergesort")
    ranks = np.empty(len(a))
    ranks[order] = np.arange(1, len(a) + 1)
    for value in np.unique(a):  # ties share their mean rank
        tied = a == value
        ranks[tied] = ranks[tied].mean()
    return ranks


def _r(x, y) -> float:
    if np.std(x) == 0 or np.std(y) == 0:
        return math.nan
    return float(np.corrcoef(x, y)[0, 1])


def _kappa(a: list, b: list) -> float:
    cats = ("low", "usual", "high")
    n = len(a)
    observed = sum(p == q for p, q in zip(a, b)) / n
    expected = sum((a.count(c) / n) * (b.count(c) / n) for c in cats)
    return math.nan if expected == 1 else (observed - expected) / (1 - expected)


def _category(series: dict, day: date) -> Optional[str]:
    """low / usual / high vs the series' own previous 60 days (>= 14 values), scale floor 2.0 (5.4)."""
    base = [v for d, v in series.items() if day - timedelta(days=60) <= d < day and v is not None]
    if len(base) < 14 or series.get(day) is None:
        return None
    median = float(np.median(base))
    scale = max(1.4826 * float(np.median(np.abs(np.array(base) - median))), 2.0)
    d = (series[day] - median) / scale
    return "low" if d <= -0.5 else "high" if d >= 0.5 else "usual"


def _agreement(section, component, metric, ours: dict, theirs: dict, stats, gates=None, days=None) -> dict:
    """Agreement statistics of ours vs theirs over `days` (default: every day both have a value); returns those
    printed, {statistic: rounded value}."""
    days = sorted(d for d in (days if days is not None else ours) if ours.get(d) is not None
                  and theirs.get(d) is not None)
    if len(days) < 20:
        return {}
    factor, step = unit(section, metric)
    x = np.array([ours[d] for d in days], dtype=float) * factor
    y = np.array([theirs[d] for d in days], dtype=float) * factor
    diff = x - y
    bias = float(diff.mean())
    sd = float(diff.std(ddof=1))
    values = {"r": _r(x, y), "rho": _r(_ranks(x), _ranks(y)), "bias": bias, "ba_low": bias - 1.96 * sd,
              "ba_high": bias + 1.96 * sd, "mae_debiased": float(np.abs(diff - bias).mean()),
              "within5": 100 * float((np.abs(diff) <= 5).mean()), "within10": 100 * float((np.abs(diff) <= 10).mean())}
    kappa_n = 0
    if "kappa" in stats:
        pairs = [(_category(ours, d), _category(theirs, d)) for d in days]
        pairs = [p for p in pairs if None not in p]
        kappa_n = len(pairs)
        values["kappa"] = _kappa([p[0] for p in pairs], [p[1] for p in pairs]) if kappa_n >= 20 else math.nan
    rounding = {"r": 0.01, "rho": 0.01, "kappa": 0.01, "within5": 5, "within10": 5}
    shown = {}
    for stat in stats:
        if math.isfinite(values[stat]):
            shown[stat] = grid(values[stat], rounding.get(stat, step))
            _line(section, component, metric, stat, shown[stat], n_bin(kappa_n if stat == "kappa" else len(days)))
    if gates:  # decided on the unrounded values; the rounded ones are printed
        passed = all(math.isfinite(values[stat]) and test(values[stat]) for stat, test in gates.items())
        _line(section, component, metric, "gate", "pass" if passed else "fail", n_bin(len(days)))
    return shown


def _distribution(section, component, metric, values: list) -> Optional[tuple]:
    """mean, sd, q1, median, q3 of one era's values; (mean, sd) for d, or None below 20 values."""
    values = [v for v in values if v is not None]
    if len(values) < 20:
        return None
    factor, step = unit(section, metric)
    a = np.array(values, dtype=float) * factor
    mean, sd = float(a.mean()), float(a.std(ddof=1))
    q1, median, q3 = (float(q) for q in np.percentile(a, [25, 50, 75]))
    for stat, value in (("mean", mean), ("sd", sd), ("q1", q1), ("median", median), ("q3", q3)):
        _line(section, component, metric, stat, grid(value, step), n_bin(len(a)))
    return mean, sd, len(a)


# --- The scores package (WP-OS1-OS3), behind one small interface ---

class Scores(Protocol):
    """
    Everything the script needs from backend/src/scores (WP-OS1-OS3), in this one place: wiring the real package
    is load_scores() returning an object with these methods. Tests pass a fake. A night is a plain dict.
    """

    def version(self) -> str:
        """SCORE_VERSION (design 3.1)."""

    def features(self, conn: sqlite3.Connection, session: dict, era: str) -> dict:
        """
        The night adapter (3.4) for one main-night sleep_session row (all columns), era "oura" or "ring". Keys the
        script reads, None when missing: tst_s, efficiency (%), latency_s, waso_s (Oura era: Oura's TST,
        efficiency, latency and hypnogram WASO, 5.2), lowest_hr (bpm), ln_rmssd, early_ln_rmssd (3.7),
        skin_plateau (°C). It also carries whatever score() and candidate() need: the 30-s binary slots (3.2),
        the 5-min HR series with its era's alignment (3.3), onset, final wake, midpoint, awakenings, temperature
        deviation. conn is read-only.
        """

    def score(self, kind: str, day: date, nights: dict) -> tuple:
        """
        kind "sleep" (3.5) or "readiness" (3.7) for `day`; nights is {day: features(...)} of the same era, so the
        baselines can look back. Returns (score or None, {contributor key: value}), keys as in 3.5 / 3.7.
        """

    def candidate(self, name: str, night: dict) -> dict:
        """
        Sleep/wake candidate "items-motion-1" or "own-sw-1" (3.3) on one night's features. Returns tst_s,
        efficiency (%), latency_s, waso_s and moving_share (moving / known slots, 0-1), None when coverage < 80 %.
        """

    def activity_days(self, conn: sqlite3.Connection, era: str) -> dict:
        """{day: activity measures} of one era (3.8), what score("activity", day, ...) reads. conn is read-only."""

    def activity_version(self) -> str:
        """ACTIVITY_VERSION, e.g. "own-activity-1": activity's own, so it never relabels sleep and readiness."""


def load_scores() -> Scores:
    """The scores package itself: its module-level functions are the methods."""
    from backend.src import scores

    return scores


SCORES_FACTORY: Callable[[], Scores] = load_scores


# --- Data ---

MAIN_NIGHTS = """
SELECT * FROM (
  SELECT ss.*, ROW_NUMBER() OVER (PARTITION BY day ORDER BY
      CASE WHEN type = 'long_sleep' THEN 0 ELSE 1 END,
      CASE WHEN substr(id, 1, 5) = 'ring-' THEN COALESCE(time_in_bed, 0)
           ELSE COALESCE(total_sleep_duration, 0) END DESC) AS rn
  FROM sleep_session AS ss WHERE day IS NOT NULL
) WHERE rn = 1 AND type = 'long_sleep' ORDER BY day
"""  # metric_catalog.MAIN_NIGHT_ORDER; naps never score (design 3.1)


def default_db() -> Path:
    from backend.src import paths

    paths.READ_ONLY = True  # get_user_data_dir creates and chmods nothing
    return paths.get_user_data_dir() / "oura_database.db"


class DatabaseChanged(Exception):
    """The database file or its -wal changed during the run: an immutable=1 read may be torn. Run it again."""


def db_signature(db: Path) -> tuple:
    """(mtime_ns, size) of the database and its -wal, as insights.data._db_signature (measure_today's guard)."""
    parts = []
    for suffix in ("", "-wal"):
        try:
            st = os.stat(str(db) + suffix)
            parts.append((st.st_mtime_ns, st.st_size))
        except OSError:
            parts.append(None)
    return tuple(parts)


def guarded(db: Path, work: Callable[[], object]):
    """work() with the signature checked before and after; a change, even under an error, is DatabaseChanged."""
    before = db_signature(db)
    try:
        result = work()
    except Exception:
        if db_signature(db) != before:
            raise DatabaseChanged from None
        raise
    if db_signature(db) != before:
        raise DatabaseChanged
    return result


def connect(db: Path) -> sqlite3.Connection:
    if not db.is_file():
        raise FileNotFoundError
    conn = sqlite3.connect(db.resolve().as_uri() + "?mode=ro&immutable=1", uri=True)
    conn.row_factory = sqlite3.Row
    return conn


def main_nights(conn) -> dict:
    """{era: {day: session row}} for the main long nights; the ring era is the ring- ids (derive.py)."""
    eras: dict = {"oura": {}, "ring": {}}
    for row in conn.execute(MAIN_NIGHTS):
        eras["ring" if row["id"].startswith("ring-") else "oura"][date.fromisoformat(row["day"])] = dict(row)
    return eras


def _number(value) -> Optional[float]:
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value) else None


def oura_scores(conn, table: str) -> dict:
    """{day: (score or None, {contributor: number or None})} from Oura's daily table (sleep or readiness). A stored
    contributors of NULL, JSON 'null' (a sleeptime day without dailysleep) or anything but an object reads as {}."""
    out = {}
    for day, score, contributors in conn.execute(f"SELECT day, score, contributors FROM {table}"):
        parsed = json.loads(contributors) if contributors else None
        parsed = parsed if isinstance(parsed, dict) else {}
        out[date.fromisoformat(day)] = (_number(score), {k: _number(v) for k, v in parsed.items()})
    return out


def split(days: list) -> dict:
    """The parts, by day order: development the oldest 60 %, h1 the next 20 %, h2 the newest 20 % (5.3)."""
    days = sorted(days)
    a, b = int(len(days) * 0.6), int(len(days) * 0.8)
    return {"development": days[:a], "h1": days[a:b], "h2": days[b:]}


# --- The hash and the ledger ---

SCRIPT = "backend/src/devtools/score_agreement.py"


def package_sha256(root: Path) -> str:
    """SHA-256 over the git-tracked *.py under backend/src/scores plus this script: path, NUL, bytes on disk."""
    listed = subprocess.run(["git", "ls-files", "-z", "--", "backend/src/scores"], cwd=root, capture_output=True,
                            check=True).stdout.decode()
    files = sorted({p for p in listed.split("\0") if p.endswith(".py")} | {SCRIPT})
    h = hashlib.sha256()
    for rel in files:
        h.update(rel.encode() + b"\0" + (root / rel).read_bytes())
    return h.hexdigest()


def repo_root() -> Path:
    return Path(__file__).resolve().parents[3]


class LedgerRefused(Exception):
    """The ledger shows this part opened already."""


class LedgerMismatch(Exception):
    """The ledger's part boundaries differ from this database's: the split moved."""


class LedgerInRepo(Exception):
    """The ledger (or its .tmp) would lie inside the git work tree, untracked and not ignored."""


class H1NotOpened(Exception):
    """h2 opens only after h1 (5.3)."""


class NoReadinessAnswer(Exception):
    """h2 has too few readiness nights for the score's r, rho or kappa: it would be spent without an answer."""


def default_ledger() -> Path:
    return Path.home() / "own-scores-ledger.json"


def default_activity_ledger() -> Path:
    return Path.home() / "own-scores-activity-ledger.json"


def check_ledger_path(ledger: Path) -> None:
    root = repo_root().resolve()
    for path in (ledger, ledger.with_name(ledger.name + ".tmp")):
        if path.resolve().is_relative_to(root):
            raise LedgerInRepo


def _write_private(path: Path, body: bytes) -> None:
    tmp = path.with_name(path.name + ".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(body)
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def open_part(ledger: Path, part: str, parts: dict, version: str, package: str) -> tuple:
    """Checks one held-out opening; returns (ledger_id, opening, ledger_sha256, record). Refuses a part opened before.
    Nothing is written here: record() writes the opening once the run has succeeded (5.3: before anything is
    printed), so a run that fails, DatabaseChanged included, leaves the ledger byte-identical and can be re-run."""
    boundaries = {name: [days[0].isoformat(), days[-1].isoformat()] if days else None for name, days in parts.items()}
    before = ledger.read_bytes() if ledger.exists() else None
    if before is not None:
        data = json.loads(before)
        if data["boundaries"] != boundaries:
            raise LedgerMismatch
    else:
        data = {"ledger_id": secrets.token_hex(16), "boundaries": boundaries, "openings": []}
    if any(o["part"] == part for o in data["openings"]):
        raise LedgerRefused
    if part == "h2" and not any(o["part"] == "h1" for o in data["openings"]):
        raise H1NotOpened
    from backend.src.ring import derive

    data["openings"].append({"part": part, "version": version, "package_sha256": package,
                             "ring_acm_calibration": derive.RING_ACM_CALIBRATION,
                             "utc": datetime.now(timezone.utc).isoformat(timespec="seconds")})
    body = (json.dumps(data, sort_keys=True, indent=1) + "\n").encode()

    def record() -> None:
        if (ledger.read_bytes() if ledger.exists() else None) != before:
            raise LedgerRefused  # another run recorded an opening meanwhile
        _write_private(ledger, body)

    return data["ledger_id"], len(data["openings"]), hashlib.sha256(body).hexdigest(), record


# --- The sections ---

def _v1_v2(conn, scores: Scores, part: str, ledger: Optional[Path]) -> Optional[Callable[[], None]]:
    """V1 and V2; returns the held-out part's ledger record() for the caller to run after the database guard."""
    version = scores.version()
    package = package_sha256(repo_root())
    nights = main_nights(conn)["oura"]
    parts = split(list(nights))
    if part != "development":
        ledger = ledger or default_ledger()
        check_ledger_path(ledger)
        ledger_id, opening, ledger_sha, record = open_part(ledger, part, parts, version, package)
    _line("meta", None, None, "package_sha256", package)
    _line("meta", None, None, "version", version)
    _line("meta", None, None, "part", part)
    if part != "development":
        _line("meta", None, None, "ledger_id", ledger_id)
        _line("meta", None, None, "opening", opening)
        _line("meta", None, None, "ledger_sha256", ledger_sha)
    days = parts[part]
    features = {d: scores.features(conn, row, "oura") for d, row in nights.items()}

    # V1: every Oura-era night is scored (baselines reach back), statistics only over this part.
    gates = {"sleep": {"r": lambda v: v >= 0.7, "rho": lambda v: v >= 0.7, "kappa": lambda v: v >= 0.4},
             "readiness": {"r": lambda v: v >= 0.6, "rho": lambda v: v >= 0.6, "kappa": lambda v: v >= 0.4}}
    for kind, table, keys in (("sleep", "sleep", SLEEP_CONTRIBUTORS),
                              ("readiness", "readiness", READINESS_CONTRIBUTORS)):
        counted = days if kind == "sleep" else [d for d in days if d < OURA_READINESS_CHANGED]
        theirs = oura_scores(conn, table)
        ours = {d: scores.score(kind, d, features) for d in features}
        shown = _agreement("V1", kind, "score", {d: s for d, (s, _) in ours.items()},
                           {d: s for d, (s, _) in theirs.items()},
                           ("r", "rho", "kappa", "bias", "ba_low", "ba_high", "mae_debiased", "within5", "within10"),
                           gates[kind], counted)
        if part == "h2" and kind == "readiness" and not gates[kind].keys() <= shown.keys():
            raise NoReadinessAnswer  # before record(): the ledger keeps h2 unopened
        for key in keys:
            _agreement("V1", kind, key, {d: c.get(key) for d, (_, c) in ours.items()},
                       {d: c.get(key) for d, (_, c) in theirs.items()}, ("r", "rho", "bias", "mae_debiased"),
                       days=counted)

    # V2 (approximate): both candidates on Oura-era slots vs Oura's own values. Stages: stubbed (WP-OS8).
    for name in CANDIDATES:
        out = {d: scores.candidate(name, features[d]) for d in days}
        for metric in V2_METRICS:
            gate = {"rho": lambda v: v >= 0.7, "mae_debiased": lambda v: v <= 30} if metric == "tst" else None
            _agreement("V2", name, metric, {d: o.get(f"{metric}_s", o.get(metric)) for d, o in out.items()},
                       {d: features[d].get(f"{metric}_s", features[d].get(metric)) for d in days},
                       ("r", "rho", "bias", "ba_low", "ba_high", "mae_debiased"), gate, days)
    return None if part == "development" else record


def _activity(conn, scores: Scores, part: str, ledger: Optional[Path]) -> Optional[Callable[[], None]]:
    """V1 of the activity score on one part of the Oura-era main nights' days, with the activity ledger; returns
    its record() as _v1_v2 does. Every day's measures are computed so the baselines can look back."""
    version = scores.activity_version()
    package = package_sha256(repo_root())
    parts = split(list(main_nights(conn)["oura"]))
    if part != "development":
        ledger = ledger or default_activity_ledger()
        check_ledger_path(ledger)
        ledger_id, opening, ledger_sha, record = open_part(ledger, part, parts, version, package)
    _line("meta", None, None, "package_sha256", package)
    _line("meta", None, None, "version", version)
    _line("meta", None, None, "part", part)
    if part != "development":
        _line("meta", None, None, "ledger_id", ledger_id)
        _line("meta", None, None, "opening", opening)
        _line("meta", None, None, "ledger_sha256", ledger_sha)
    days = scores.activity_days(conn, "oura")
    ours = {d: scores.score("activity", d, days) for d in days}
    theirs = oura_scores(conn, "activity")
    gates = {"r": lambda v: v >= 0.6, "rho": lambda v: v >= 0.6, "kappa": lambda v: v >= 0.4}
    _agreement("V1", "activity", "score", {d: s for d, (s, _) in ours.items()},
               {d: s for d, (s, _) in theirs.items()},
               ("r", "rho", "kappa", "bias", "ba_low", "ba_high", "mae_debiased", "within5", "within10"),
               gates, parts[part])
    for key in ACTIVITY_CONTRIBUTORS:
        _agreement("V1", "activity", key, {d: c.get(key) for d, (_, c) in ours.items()},
                   {d: c.get(key) for d, (_, c) in theirs.items()}, ("r", "rho", "bias", "mae_debiased"),
                   days=parts[part])
    return None if part == "development" else record


def v3_gate(d: float) -> str:
    """|d| <= 0.5 on the unrounded d (5.4)."""
    return "pass" if abs(d) <= 0.5 else "fail"


def _steps(days: list) -> list:
    """The first 28·k of `days` (k = n // 28), so the output only changes at each 28-night step (5.5)."""
    return sorted(days)[: len(days) // 28 * 28]


def read_diary(path: Path) -> dict:
    """{wake day: (tst minutes, latency minutes)} from a CSV with day,bedtime,wake_time,latency_min (HH:MM)."""
    out = {}
    with open(path, newline="") as f:
        for row in csv.DictReader(f):
            bed = datetime.strptime(row["bedtime"], "%H:%M")
            wake = datetime.strptime(row["wake_time"], "%H:%M")
            in_bed = (wake - bed).seconds / 60  # across midnight: the difference modulo a day
            latency = float(row["latency_min"])
            out[date.fromisoformat(row["day"])] = (in_bed - latency, latency)
    return out


def _v3_v4(conn, scores: Scores, candidate: str, diary: Optional[Path]) -> None:
    if candidate not in CANDIDATES:
        raise ArgumentError
    from backend.src.ring import derive

    _line("meta", None, None, "version", candidate)
    _line("meta", None, None, "calibration", derive.RING_ACM_CALIBRATION)
    eras = main_nights(conn)
    ring_days = _steps(list(eras["ring"]))
    oura_days = sorted(eras["oura"])[-60:]
    ring = {d: scores.features(conn, eras["ring"][d], "ring") for d in ring_days}
    oura = {d: scores.features(conn, eras["oura"][d], "oura") for d in oura_days}
    if ring_days:
        # V3: input distributions only; our candidate's outputs on each era's slots and the stored night inputs.
        runs = {"oura_era": {d: scores.candidate(candidate, f) for d, f in oura.items()},
                "ring_era": {d: scores.candidate(candidate, f) for d, f in ring.items()}}
        stored = {"oura_era": oura, "ring_era": ring}
        for component, metrics, source in (("sleep", V3_SLEEP, runs), ("readiness", V3_READINESS, stored)):
            for metric in metrics:
                found = {}
                for era in ("oura_era", "ring_era"):
                    values = [v.get(f"{metric}_s", v.get(metric)) for v in source[era].values()]
                    found[era] = _distribution("V3", era, metric, values)
                if None in found.values():
                    continue
                (m1, s1, n1), (m2, s2, n2) = found["oura_era"], found["ring_era"]
                pooled = math.sqrt((s1 ** 2 + s2 ** 2) / 2)
                if pooled == 0:
                    continue
                d = (m2 - m1) / pooled
                _line("V3", component, metric, "d", grid(d, 0.1), n_bin(min(n1, n2)))
                _line("V3", component, metric, "gate", v3_gate(d), n_bin(min(n1, n2)))
    if diary is not None:
        # V4: the candidate on ring nights vs the morning diary, at 28·k matched nights.
        entries = read_diary(diary)
        matched = _steps([d for d in entries if d in eras["ring"]])
        runs = {d: scores.candidate(candidate, ring.get(d) or scores.features(conn, eras["ring"][d], "ring"))
                for d in matched}
        ours_tst = {d: runs[d].get("tst_s") for d in matched}
        diary_tst = {d: entries[d][0] * 60 for d in matched}
        _agreement("V4", candidate, "tst", ours_tst, diary_tst, ("rho", "bias", "mae_debiased"), days=matched)
        _agreement("V4", candidate, "latency", {d: runs[d].get("latency_s") for d in matched},
                   {d: entries[d][1] * 60 for d in matched}, ("rho",), days=matched)


def _work(argv: list) -> None:
    parser = _Parser(add_help=False)
    parser.add_argument("--db", type=Path)
    sub = parser.add_subparsers(dest="command", required=True, parser_class=_Parser)
    oura = sub.add_parser("oura", add_help=False)
    oura.add_argument("--part", choices=PARTS, required=True)
    oura.add_argument("--ledger", type=Path)
    activity = sub.add_parser("activity", add_help=False)
    activity.add_argument("--part", choices=PARTS, required=True)
    activity.add_argument("--ledger", type=Path)
    ring = sub.add_parser("ring", add_help=False)
    ring.add_argument("--candidate", required=True)
    ring.add_argument("--diary", type=Path)
    args = parser.parse_args(argv)
    from backend.src import paths

    paths.READ_ONLY = True  # before anything loads: get_user_data_dir creates and chmods nothing
    scores = SCORES_FACTORY()
    db = args.db or default_db()
    conn = connect(db)
    try:
        if args.command in ("oura", "activity"):
            section = _v1_v2 if args.command == "oura" else _activity
            record = guarded(db, lambda: section(conn, scores, args.part, args.ledger))
            if record:
                record()  # only now: a failed or torn run leaves the ledger as it was
        else:
            guarded(db, lambda: _v3_v4(conn, scores, args.candidate, args.diary))
    finally:
        conn.close()


def main(argv: Optional[list] = None) -> int:
    return wrapped(_work, argv)


if __name__ == "__main__":
    sys.exit(main())
