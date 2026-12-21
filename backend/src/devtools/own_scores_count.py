"""
WP-OS0: runs own_scores_count.sql on the owner's database, read-only, and prints its five tables
(the fourth: 0x47 intervals counted by their distance from 30 s; the fifth: 0x60 and 0x72 records counted
inside and outside ring nights), then statement 6's tables (decoded_tables below).

    backend/venv/bin/python -m backend.src.devtools.own_scores_count

The database is opened with mode=ro&immutable=1 (as measure_today does): nothing is created or locked, and
rows still in a -wal file are not seen. If the file or its -wal changes during the run, it prints only
DatabaseChanged: run it again. Every printed cell is checked against its column's allow-list first.
On any error only the exception's class name is printed, and the exit code is 1.

Table 5 takes its windows from the stored ring sleep sessions (sleep_session, ring-motion-1 or -2: bedtime_start
<= t < bedtime_end, local time). Its places: "in a night" is inside any such session, naps included; "outside"
is dated and inside none, which also takes in records from before the cutover, after the ring's end and from
nights not yet derived, so in/outside is not the share written during sleep: nights_with out of ring_nights is
the number to decide on. "undated" is a record the server cannot date, so nothing is known about its night.
nights_with and ring_nights count long_sleep sessions only, as statement 3 does. A record has no wall time of
its own, so it is dated as the decode pipeline dates it, from the ring's clock anchors. The pipeline reads record
bodies into memory to find them; no body is decoded or printed, only clock anchors are decoded.

Statement 6 (WP-B) decodes the stored 0x47, 0x5d, 0x60 and 0x72 bodies in Python (0x60 and 0x72 with their own
layouts functions; the pipeline stores 0x60 raw) and dates them as table 5 does. It prints aggregates only: 0x72
body lengths, the p5/p50/p95 of each statistic v0-v5 in a night and outside (table 5's places), the 0x47/0x72
pairs (each 0x72 with the nearest 0x47 of its ring within 15 s, each 0x47 used once), then, with >= 200 pairs,
Cohen's kappa of (v > T) against (0x47 motion_seconds > 0) on those pairs, T the statistic's in-night p10..p90,
and always the in-night value T of each statistic whose upper share matches the Oura-era moving share
(score_agreement V3's moving_share, median over the last 60 Oura nights) with the same kappa at that T. Then one row
per long ring night, numbered 1..N by start and not dated, and a PASS/FAIL line per criterion. No body, time,
serial or date is printed.

Statement 7 (the sleep-stage design, S0) checks the ring's night inputs for staging: per long ring night, the window
from 30 min after the session start to its end, its 5-min HR bins from kept 0x60 beats, the kept-beat share, the
30-s epoch coverage, the 0x72 v1 clamp block, the share of 0x47-only epochs and the HR cycle period. It prints
counts, only quantiles (p10/p50/p90) over >= 5 unlabelled nights in scope ("-" under 5), a verdict and a motion
line. It runs in its own try: any exception there becomes the one tab-separated line "statement7<TAB>error<TAB>
<class name>" and statements 1-6 still print.
"""

from __future__ import annotations

import bisect
import re
import sqlite3
import statistics
import sys
from datetime import datetime
from pathlib import Path

from backend.src import paths
from backend.src.devtools.score_agreement import guarded, main_nights
from backend.src.ring import db, derive, layouts, pipeline, stage_features

SQL_PATH = Path(__file__).with_name("own_scores_count.sql")
_COUNT = re.compile(r"[0-9]+")
_ALLOWED = {
    "tag": re.compile(r"0x[0-9a-f]{2}"),
    "status": re.compile(r"decoded|decoded \(0x24 only\)|stored only"),
    "upload_day": re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}"),
    "interval_s": re.compile(r"<=0|>600|other|0|[1-9]0|[1-5][0-9]0|600"),
    "jitter_ms": re.compile(r"0|1-10|11-100|101-300|301-1000|1001-5000"),
    "place": re.compile(r"in a night|outside|undated"),
    "nights_with": _COUNT,
    "records": _COUNT, "pairs": _COUNT, "ring_nights": _COUNT, "null_tst_nights": _COUNT,
    "null_rhr_nights": _COUNT, "null_hrv_nights": _COUNT,
}
CHECK_LABELS = (
    "0x72 decode errors = 0", "0x72 accepted lengths = 1", "0x72 best statistic p50 in a night < outside",
    "0x72 best kappa >= 0.4", "0x72 merged coverage >= 80% on >= 8/9 of nights", "0x60 decode errors",
    "0x60 ibi in 300-2000 ms >= 85%", "0x60 night median hr in 35-80", "0x60 hr > 100 share <= 15%",
    "0x60 ibi sum / window in 0.6-1.1", "0x60 vs 0x5d median hr within 5 bpm on >= 80% of nights",
)
# Statement 6: every cell is one of these labels, a count, a decimal, k/N, or "-" (not computable).
_LABELS6 = frozenset({
    "tag", "length", "records", "statistic", "place", "values", "p5", "p50", "p95", "pairs_0x47_and_0x72",
    "quantile", "threshold", "kappa", "oura_moving_share", "night", "slots", "coverage_0x47", "coverage_merged",
    "hr_0x60", "ibi_sum_ratio", "hr_diff_0x5d", "check", "value", "result", "in a night", "outside", "0x72",
    "PASS", "FAIL", "n/a", "-", *(f"v{k}" for k in range(6)), *(f"p{p}" for p in range(10, 100, 10)), *CHECK_LABELS,
})
# Only a decimal may be signed: kappa (and its best value) lies in [-1, 1] and rounds to "-0.000" just below 0.
_NUMBER6 = re.compile(r"[0-9]+|-?[0-9]+\.[0-9]+|[0-9]+/[0-9]+")


def _cell6_ok(cell: str) -> bool:
    return cell in _LABELS6 or bool(_NUMBER6.fullmatch(cell))


SLOT_MS = 30_000
STATISTICS = tuple(f"v{k}" for k in range(6))
KAPPA_GRID = tuple(range(10, 100, 10))
OVERLAP_MIN = 200
MATCH_MS = 15_000                    # a 0x72 pairs with the nearest unused 0x47 of its ring within +-15 s
OURA_NIGHTS = 60                     # score_agreement V3 reads the last 60 Oura nights
COVERAGE_MIN = 0.8
COVERAGE_NIGHTS_SHARE = 8 / 9        # "at least 8 of 9 nights"
KAPPA_MIN = 0.4
IBI_MIN_MS, IBI_MAX_MS = 300, 2000
IBI_IN_RANGE_MIN = 0.85
HR_NIGHT_RANGE = (35, 80)
HR_FAST_BPM, HR_FAST_MAX = 100, 0.15
IBI_SUM_RANGE = (0.6, 1.1)
HRV_PAIRS_MIN = 6
HR_AGREE_BPM, HR_AGREE_SHARE = 5, 0.8
_TAGS6 = (layouts.TAG_MOTION, layouts.TAG_HRV, layouts.TAG_IBI_AMPLITUDE, layouts.TAG_SLEEP_ACM)
# 0x60 is not a decode_record tag (stored raw) and 0x72 is decode_sleep_acm itself: both read by their functions.
_DECODE6 = {layouts.TAG_SLEEP_ACM: layouts.decode_sleep_acm, layouts.TAG_IBI_AMPLITUDE: layouts.decode_ibi_amplitude}


def statements(sql: str) -> list[str]:
    """The file's statements, comment lines dropped (no statement holds a ';' or '--' in a string)."""
    body = "\n".join(line for line in sql.splitlines() if not line.lstrip().startswith("--"))
    return [s.strip() for s in body.split(";") if s.strip()]


def connect(db_path: Path) -> sqlite3.Connection:
    return sqlite3.connect(db_path.resolve().as_uri() + "?mode=ro&immutable=1", uri=True)


def _dated(conn: sqlite3.Connection, tags: tuple) -> dict[int, tuple[int, int, datetime]]:
    """ring_record.id -> (ring_id, unix_ms, local time as sleep_session stores it), for the records of `tags`
    that can be dated."""
    out = {}
    marks = ", ".join("?" * len(tags))
    for (ring_id,) in conn.execute(f"SELECT DISTINCT ring_id FROM ring_record WHERE tag IN ({marks})",
                                   tags).fetchall():
        # The pipeline's own dating, so a record and a session bound are placed by the same clock and zones.
        decode = pipeline._Run(conn, ring_id, lambda: 0)
        if not decode._read_start():
            continue
        for record_id, tag, ring_ms, batch_pk in conn.execute(
                f"SELECT id, tag, ring_ms, batch_pk FROM ring_record WHERE ring_id = ? AND tag IN ({marks}) "
                "ORDER BY batch_pk", (ring_id, *tags)).fetchall():
            dated = decode.date(decode.t_new, pipeline._Rec(record_id, tag, ring_ms, b"", batch_pk))
            if dated is not None:
                out[record_id] = (ring_id, dated.unix_ms, decode.local(dated.unix_ms))
    return out


def record_times(conn: sqlite3.Connection) -> dict[int, str]:
    """ring_record.id -> local time as stored in sleep_session, for the 0x60 and 0x72 records that can be dated."""
    return {rid: db.sql_datetime(local) for rid, (_, _, local) in _dated(conn, (96, 114)).items()}


def _quantile(values: list, q: float):
    """Linear interpolation between order statistics (q in [0, 1]); None for no values."""
    if not values:
        return None
    values = sorted(values)
    at = q * (len(values) - 1)
    lo = int(at)
    hi = min(lo + 1, len(values) - 1)
    return values[lo] + (values[hi] - values[lo]) * (at - lo)


def _kappa(pairs: list) -> object:
    """Cohen's kappa of two booleans over (a, b) pairs; None when chance agreement is 1."""
    n = len(pairs)
    pa, pb = sum(a for a, _ in pairs) / n, sum(b for _, b in pairs) / n
    observed = sum(a == b for a, b in pairs) / n
    chance = pa * pb + (1 - pa) * (1 - pb)
    return None if chance == 1 else (observed - chance) / (1 - chance)


def _fmt(value, places: int = 4) -> str:
    return "-" if value is None else f"{value:.{places}f}"


def _ring_nights(conn: sqlite3.Connection) -> list[tuple[int, str, datetime, datetime]]:
    """(ring_id, type, start, end) of every ring-motion-N session, ordered by start: table 5's windows."""
    rows = conn.execute(
        "SELECT d.id, s.type, s.bedtime_start, s.bedtime_end FROM sleep_session AS s "
        "JOIN ring_device AS d ON substr(s.id, 1, length(d.serial) + 6) = 'ring-' || d.serial || '-' "
        "WHERE s.sleep_algorithm_version LIKE 'ring-motion-%' AND s.bedtime_start IS NOT NULL "
        "AND s.bedtime_end IS NOT NULL ORDER BY s.bedtime_start, d.id").fetchall()
    return [(ring, kind, datetime.fromisoformat(a), datetime.fromisoformat(b)) for ring, kind, a, b in rows]


def _oura_moving_share(conn: sqlite3.Connection):
    """The median moving_share over the last 60 Oura nights, as score_agreement V3 reads it; None if none."""
    from backend.src import scores

    factory = conn.row_factory
    conn.row_factory = sqlite3.Row
    try:
        oura = main_nights(conn)["oura"]
    finally:
        conn.row_factory = factory
    shares = [scores.candidate("items-motion-1", scores.features(None, oura[d], "oura"))["moving_share"]
              for d in sorted(oura)[-OURA_NIGHTS:]]
    shares = [v for v in shares if v is not None]
    return statistics.median(shares) if shares else None


def _pairs(motions: list, acms: list) -> list[tuple[tuple, int]]:
    """(0x72 values, 0x47 motion_seconds): each 0x72, in time order, takes the nearest 0x47 of its ring within
    +-15 s that no earlier 0x72 took (ties: the earlier 0x47). Phase-free, unlike a shared 30-s grid."""
    times: dict = {}
    for ring_id, unix_ms, _, value in motions:
        times.setdefault(ring_id, []).append((unix_ms, value.motion_seconds))
    for rows in times.values():
        rows.sort()
    used, out = set(), []
    for ring_id, unix_ms, _, value in sorted(acms, key=lambda row: (row[0], row[1])):
        rows = times.get(ring_id, [])
        lo = bisect.bisect_left(rows, (unix_ms - MATCH_MS,))
        hi = bisect.bisect_right(rows, (unix_ms + MATCH_MS, 99))
        free = [i for i in range(lo, hi) if (ring_id, i) not in used]
        if free:
            best = min(free, key=lambda i: (abs(rows[i][0] - unix_ms), i))
            used.add((ring_id, best))
            out.append((value.values, rows[best][1]))
    return out


def _verdict(ok) -> str:
    return "n/a" if ok is None else ("PASS" if ok else "FAIL")


def decoded_tables(conn: sqlite3.Connection) -> list[list[tuple]]:
    """Statement 6: the 0x72 and 0x60 tables. Each table is a header tuple and its row tuples."""
    dated = _dated(conn, _TAGS6)
    nights = _ring_nights(conn)
    long_nights = [n for n in nights if n[1] == "long_sleep"]
    decoded, errors, lengths = {t: [] for t in _TAGS6}, {t: 0 for t in _TAGS6}, {}
    accepted_lengths = set()
    for record_id, tag, body in conn.execute(
            f"SELECT id, tag, body FROM ring_record WHERE tag IN ({', '.join('?' * len(_TAGS6))})", _TAGS6):
        if tag == layouts.TAG_SLEEP_ACM:
            lengths[len(body)] = lengths.get(len(body), 0) + 1
        try:
            value = _DECODE6[tag](body) if tag in _DECODE6 else layouts.decode_record(tag, body)
        except layouts.LayoutError:
            errors[tag] += 1
            continue
        if tag == layouts.TAG_SLEEP_ACM:
            accepted_lengths.add(len(body))
        if record_id in dated:
            decoded[tag].append((*dated[record_id], value))

    def place(ring_id, local):
        return "in a night" if any(r == ring_id and a <= local < b for r, _, a, b in nights) else "outside"

    def in_window(rows, night):
        ring, _, a, b = night
        return [row for row in rows if row[0] == ring and a <= row[2] < b]

    acm = decoded[layouts.TAG_SLEEP_ACM]
    by_place = {"in a night": [], "outside": []}
    for ring_id, _, local, value in acm:
        by_place[place(ring_id, local)].append(value.values)
    column = {(p, k): [v[k] for v in rows] for p, rows in by_place.items() for k in range(6)}

    tables = [[("tag", "length", "records")] + [("0x72", str(n), str(c)) for n, c in sorted(lengths.items())]]
    tables.append([("statistic", "place", "values", "p5", "p50", "p95")] + [
        (STATISTICS[k], p, str(len(column[p, k])), *(_fmt(_quantile(column[p, k], q)) for q in (0.05, 0.5, 0.95)))
        for k in range(6) for p in ("in a night", "outside")])

    shared = _pairs(decoded[layouts.TAG_MOTION], acm)
    tables.append([("pairs_0x47_and_0x72",), (str(len(shared)),)])

    best_stat = best_kappa = None
    if len(shared) >= OVERLAP_MIN:
        rows = [("statistic", "quantile", "threshold", "kappa")]
        for k in range(6):
            for pct in KAPPA_GRID:
                threshold = _quantile(column["in a night", k], pct / 100)
                kappa = None if threshold is None else _kappa(
                    [(values[k] > threshold, motion > 0) for values, motion in shared])
                rows.append((STATISTICS[k], f"p{pct}", _fmt(threshold), _fmt(kappa, 3)))
                if kappa is not None and (best_kappa is None or kappa > best_kappa):
                    best_stat, best_kappa = k, kappa
        tables.append(rows)
    share = _oura_moving_share(conn)
    rows = [("statistic", "oura_moving_share", "threshold", "kappa")]
    for k in range(6):
        threshold = None if share is None else _quantile(column["in a night", k], 1 - share)
        kappa = None if threshold is None or len(shared) < OVERLAP_MIN else _kappa(
            [(values[k] > threshold, motion > 0) for values, motion in shared])
        rows.append((STATISTICS[k], _fmt(share, 3), _fmt(threshold), _fmt(kappa, 3)))
    tables.append(rows)
    if best_stat is None:
        # No kappa: the statistic that drops most in a night against outside.
        ratios = {}
        for k in range(6):
            inside, outside = _quantile(column["in a night", k], 0.5), _quantile(column["outside", k], 0.5)
            if inside is not None and outside:
                ratios[k] = inside / outside
        best_stat = min(ratios, key=ratios.get) if ratios else None

    beats, pairs = decoded[layouts.TAG_IBI_AMPLITUDE], decoded[layouts.TAG_HRV]
    night_rows = [("night", "slots", "coverage_0x47", "coverage_merged", "hr_0x60", "ibi_sum_ratio",
                   "hr_diff_0x5d")]
    covered = hr_ok = ibi_ok = agree = comparable = 0
    all_ibis = []
    for number, night in enumerate(long_nights, 1):
        start, end = night[2], night[3]
        window_ms = (end - start).total_seconds() * 1000
        slot_count = max(1, -(-int(window_ms) // SLOT_MS))

        def slots(rows):
            return {int((row[2] - start).total_seconds() * 1000) // SLOT_MS for row in in_window(rows, night)}

        s47, s72 = slots(decoded[layouts.TAG_MOTION]), slots(acm)
        merged = len(s47 | s72) / slot_count
        covered += merged >= COVERAGE_MIN
        ibis = [ibi for row in in_window(beats, night) for ibi, _ in row[3].beats]
        all_ibis += ibis
        kept = [ibi for ibi in ibis if IBI_MIN_MS <= ibi <= IBI_MAX_MS]
        hr = statistics.median(60_000 / ibi for ibi in kept) if kept else None
        ratio = sum(kept) / window_ms if window_ms else None
        hr_ok += hr is not None and HR_NIGHT_RANGE[0] <= hr <= HR_NIGHT_RANGE[1]
        ibi_ok += ratio is not None and IBI_SUM_RANGE[0] <= ratio <= IBI_SUM_RANGE[1]
        hrv = [h for row in in_window(pairs, night) for h, _ in row[3].pairs if h > 0]
        diff = abs(hr - statistics.median(hrv)) if hr is not None and len(hrv) >= HRV_PAIRS_MIN else None
        if diff is not None:
            comparable += 1
            agree += diff <= HR_AGREE_BPM
        night_rows.append((str(number), str(slot_count), _fmt(len(s47) / slot_count, 3), _fmt(merged, 3),
                           _fmt(hr, 1), _fmt(ratio, 3), _fmt(diff, 1)))
    tables.append(night_rows)

    n = len(long_nights)
    kept_all = [ibi for ibi in all_ibis if IBI_MIN_MS <= ibi <= IBI_MAX_MS]
    in_range = len(kept_all) / len(all_ibis) if all_ibis else None
    fast = sum(60_000 / ibi > HR_FAST_BPM for ibi in kept_all) / len(kept_all) if kept_all else None
    medians_drop = None
    if best_stat is not None:
        inside = _quantile(column["in a night", best_stat], 0.5)
        outside = _quantile(column["outside", best_stat], 0.5)
        medians_drop = inside is not None and outside is not None and inside < outside
    results = [
        (str(errors[layouts.TAG_SLEEP_ACM]), _verdict(errors[layouts.TAG_SLEEP_ACM] == 0)),
        (str(len(accepted_lengths)), _verdict(len(accepted_lengths) == 1)),
        ("-" if best_stat is None else STATISTICS[best_stat], _verdict(bool(medians_drop))),
        (_fmt(best_kappa, 3),
         _verdict(None if len(shared) < OVERLAP_MIN else (best_kappa is not None and best_kappa >= KAPPA_MIN))),
        (f"{covered}/{n}", _verdict(n > 0 and covered >= COVERAGE_NIGHTS_SHARE * n)),
        (str(errors[layouts.TAG_IBI_AMPLITUDE]), "-"),
        (_fmt(in_range, 3), _verdict(in_range is not None and in_range >= IBI_IN_RANGE_MIN)),
        (f"{hr_ok}/{n}", _verdict(n > 0 and hr_ok == n)),
        (_fmt(fast, 3), _verdict(fast is not None and fast <= HR_FAST_MAX)),
        (f"{ibi_ok}/{n}", _verdict(n > 0 and ibi_ok == n)),
        (f"{agree}/{comparable}",
         _verdict(None if not comparable else agree >= HR_AGREE_SHARE * comparable)),
    ]
    tables.append([("check", "value", "result")] + [(label, *r) for label, r in zip(CHECK_LABELS, results)])
    return tables


S7_SKIP_MS = 30 * 60_000          # the window starts 30 min after the session start (S2 fits the real onset)
S7_MIN_BINS = 60                  # a window under 5 h is excluded_short
S7_BINS_DEFINED = 0.8             # ... and one with under 80 % of its HR bins defined excluded_coverage
S7_NIGHTS_MIN, S7_KEPT_MIN, S7_COVERAGE_MIN = 10, 0.70, 0.80   # the S0 stop bars (verdict)
S7_MOTION_MAX = 0.80              # motion KEEP when v1_clamp_block p50 <= this
S7_CLAMP_Q = 0.75
S7_CYCLE_BAND = (70, 120)         # minutes; report-only, never in the verdict
S7_QUANTILE_NIGHTS = 5            # fewer nights in scope print "-" for p10/p50/p90
_S7_TAGS = (layouts.TAG_IBI_AMPLITUDE, layouts.TAG_SLEEP_ACM, layouts.TAG_MOTION)
_S7_LABELS = frozenset({
    "statement7", "nights_in_scope", "excluded_short", "excluded_coverage", "metric", "p10", "p50", "p90",
    "kept_beat_share", "epoch_coverage", "v1_clamp_block", "only_0x47_epochs", "cycle_in_band", "verdict", "PASS",
    "FAIL", "motion", "KEEP", "DROP",
})
_S7_CELL = re.compile(r"[0-9]+|[0-9]+\.[0-9]{4}|-|none|(?:nights|kept|coverage)(?:,(?:nights|kept|coverage))*")


def _cell7_ok(cell: str) -> bool:
    return cell in _S7_LABELS or bool(_S7_CELL.fullmatch(cell))


def _f4(value) -> str:
    return "-" if value is None or value != value else f"{value:.4f}"


def _q3(values: list) -> tuple:
    """p10, p50, p90 of the defined values, or three None under S7_QUANTILE_NIGHTS values."""
    values = [v for v in values if v is not None]
    return tuple(_quantile(values, q) if len(values) >= S7_QUANTILE_NIGHTS else None for q in (0.1, 0.5, 0.9))


def statement7_lines(conn: sqlite3.Connection) -> list[tuple[str, ...]]:
    """Statement 7's rows (module docstring)."""
    # Dates the records again (statement 6 did too): about twice the dating time, accepted for a one-off run.
    dated = _dated(conn, _S7_TAGS)
    samples: dict = {}
    for record_id, tag, body in conn.execute(
            f"SELECT id, tag, body FROM ring_record WHERE tag IN ({', '.join('?' * len(_S7_TAGS))})", _S7_TAGS):
        if record_id not in dated:
            continue
        try:
            decoded = layouts.decode_record(tag, body)
        except layouts.LayoutError:
            continue
        ring_id, unix_ms, _ = dated[record_id]
        samples.setdefault(ring_id, []).append(derive.Sample(unix_ms, record_id, decoded))
    beats = {ring: stage_features.kept_beats(sorted(rows, key=lambda r: (r.unix_ms, r.record_id)))
             for ring, rows in samples.items()}

    short = poor = 0
    metrics: dict = {"kept_beat_share": [], "epoch_coverage": [], "v1_clamp_block": [], "only_0x47_epochs": []}
    cycles = []
    for ring_id, session_id, time_in_bed in conn.execute(
            "SELECT d.id, s.id, s.time_in_bed FROM sleep_session AS s "
            "JOIN ring_device AS d ON substr(s.id, 1, length(d.serial) + 6) = 'ring-' || d.serial || '-' "
            "WHERE s.sleep_algorithm_version LIKE 'ring-motion-%' AND s.type = 'long_sleep' "
            "ORDER BY s.id").fetchall():
        start_ms = int(session_id.rsplit("-", 1)[1]) * 1000   # derive's id: ring-<serial>-<start_ms // 1000>
        end_ms = start_ms + int(time_in_bed or 0) * 1000   # no time_in_bed: an empty window, excluded_short
        window = start_ms + S7_SKIP_MS
        kept = beats.get(ring_id, [])
        bins = stage_features.hr_bins(kept, window, end_ms)
        if len(bins) < S7_MIN_BINS:
            short += 1
            continue
        if sum(v is not None for v in bins) < S7_BINS_DEFINED * len(bins):
            poor += 1
            continue
        epochs = (end_ms - window) // stage_features.EPOCH_MS
        v1: dict = {}
        has_0x47 = set()
        for sample in samples.get(ring_id, []):
            epoch = (sample.unix_ms - window) // stage_features.EPOCH_MS
            if not 0 <= epoch < epochs:
                continue
            if isinstance(sample.decoded, layouts.SleepAcm):   # two in one epoch: the larger v1
                v1[epoch] = max(v1.get(epoch, sample.decoded.values[1]), sample.decoded.values[1])
            elif isinstance(sample.decoded, layouts.Motion):
                has_0x47.add(epoch)
        metrics["kept_beat_share"].append(stage_features.kept_share(kept, bins, window))
        metrics["epoch_coverage"].append(stage_features.epoch_coverage(kept, window, end_ms))
        metrics["v1_clamp_block"].append(stage_features.clamp_block(list(v1.values()), S7_CLAMP_Q))
        metrics["only_0x47_epochs"].append(len(has_0x47 - v1.keys()) / epochs)   # denominator: every window epoch
        cycles.append(stage_features.cycle_peak_minutes(bins))

    n = len(cycles)
    q = {name: _q3(values) for name, values in metrics.items()}
    shown = {name: float(_f4(values[1])) if values[1] is not None else 0 for name, values in q.items()}
    # The bars and the motion line compare the p50 as printed (4 decimals): what is shown and decided agree.
    fails = [name for name, ok in (("nights", n >= S7_NIGHTS_MIN),
                                   ("kept", shown["kept_beat_share"] >= S7_KEPT_MIN),
                                   ("coverage", shown["epoch_coverage"] >= S7_COVERAGE_MIN)) if not ok]
    in_band = sum(c is not None and S7_CYCLE_BAND[0] <= c <= S7_CYCLE_BAND[1] for c in cycles)
    clamp = q["v1_clamp_block"][1]
    return [("statement7", "nights_in_scope", "excluded_short", "excluded_coverage"),
            ("statement7", str(n), str(short), str(poor)),
            ("metric", "p10", "p50", "p90"),
            *((name, *(_f4(v) for v in values)) for name, values in q.items()),
            ("cycle_in_band", str(in_band), str(n), _f4(in_band / n if n else None)),
            ("verdict", "FAIL" if fails else "PASS", ",".join(fails) or "none"),
            ("motion", "KEEP" if clamp is not None and float(_f4(clamp)) <= S7_MOTION_MAX else "DROP")]


def run(db_path: Path) -> list[str]:
    conn = connect(db_path)
    try:
        conn.create_function("ring_local", 1, record_times(conn).get)
        lines = []
        for sql in statements(SQL_PATH.read_text()):
            cur = conn.execute(sql)
            columns = [c[0] for c in cur.description]
            lines.append("\t".join(columns))
            for row in cur:
                for column, cell in zip(columns, row):
                    if not _ALLOWED[column].fullmatch(str(cell)):
                        raise ValueError  # no cell text in the message
                lines.append("\t".join(str(cell) for cell in row))
            lines.append("")
        for table in decoded_tables(conn):
            for row in table:
                if not all(_cell6_ok(cell) for cell in row):
                    raise ValueError  # no cell text in the message
                lines.append("\t".join(row))
            lines.append("")
        try:   # a statement-7 fault must never lose statements 1-6: it becomes one line
            block = []
            for row in statement7_lines(conn):
                if not all(_cell7_ok(cell) for cell in row):
                    raise ValueError  # no cell text in the message
                block.append("\t".join(row))
        except Exception as exc:
            block = [f"statement7\terror\t{type(exc).__name__}"]
        lines += block + [""]
        return lines
    finally:
        conn.close()


def main() -> int:
    try:
        paths.READ_ONLY = True  # get_user_data_dir creates and chmods nothing
        db_path = paths.get_user_data_dir() / "oura_database.db"
        if not db_path.is_file():
            raise FileNotFoundError
        print("\n".join(guarded(db_path, lambda: run(db_path))))
        return 0
    except BaseException as exc:
        print(type(exc).__name__)
        return 1


if __name__ == "__main__":
    sys.exit(main())
