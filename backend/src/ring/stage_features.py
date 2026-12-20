"""
Sleep-stage input features (the sleep-stage design, sections 2.1 and 2.3), numpy only: the part S0 needs.

Beats come as (t_ms, ibi_ms, run_id) with the WP-E record tests already applied (derive.ibi_keep); a 5-minute bin
then applies derive's bin test. Everything here is pure and touches no database, file or clock.
"""

from __future__ import annotations

import bisect
from fractions import Fraction
from typing import Optional, Sequence

import numpy as np

from backend.src.ring.derive import BEAT_MEDIAN_TOLERANCE, Sample, ibi_keep
from backend.src.ring.layouts import IbiAmplitude

BIN_MS = 300_000
EPOCH_MS = 30_000
MIN_BEATS = 20
COVERAGE_HALF_MS = 150_000            # epoch_coverage: kept beats within +-2.5 min of the epoch midpoint
CYCLE_BAND = (1 / 180, 1 / 40)        # cycles per minute searched by cycle_peak_minutes
CYCLE_FREQS = 200


def kept_beats(samples: Sequence[Sample]) -> list[tuple[int, int, int]]:
    """(t_ms, ibi_ms, record_id) of every 0x60 beat that passes the record tests, stamped as derive stamps them (the
    record time plus the running sum of every beat, kept or not), in time order."""
    out = []
    for sample in samples:
        if not isinstance(sample.decoded, IbiAmplitude):
            continue
        at = sample.unix_ms
        for (ibi, _), keep in zip(sample.decoded.beats, ibi_keep(sample.decoded.beats)):
            at += ibi
            if keep:
                out.append((at, ibi, sample.record_id))
    return sorted(out)


def hr_bins(beats: Sequence[tuple[int, int, int]], start_ms: int, end_ms: int, bin_ms: int = BIN_MS,
            min_beats: int = MIN_BEATS) -> list[Optional[float]]:
    """Per whole bin from start_ms (a partial last bin is dropped): derive's bin test (within BEAT_MEDIAN_TOLERANCE
    of the bin's median), then 60000 / the median of the beats kept, or None below min_beats."""
    times = [t for t, _, _ in beats]
    out: list[Optional[float]] = []
    for k in range((end_ms - start_ms) // bin_ms):
        lo = bisect.bisect_left(times, start_ms + k * bin_ms)
        ibis = [ibi for _, ibi, _ in beats[lo:bisect.bisect_left(times, start_ms + (k + 1) * bin_ms)]]
        if ibis:
            median = Fraction(float(np.median(ibis)))  # exact: a median of integers is an integer or a half
            ibis = [ibi for ibi in ibis if abs(ibi - median) <= BEAT_MEDIAN_TOLERANCE * median]
        out.append(60_000 / float(np.median(ibis)) if len(ibis) >= min_beats else None)
    return out


def mid_rank(values: Sequence[float], clamp_q: Optional[float] = None) -> np.ndarray:
    """Mid-ranks scaled to 0..1 as (rank - 1) / (n - 1), rank 1-based, ties sharing their mean rank: [1, 1, 2] gives
    [0.25, 0.25, 1.0]; one value gives 0.5. With clamp_q, every value at or below the clamp_q quantile (linear) is
    first raised to it, so those values form one tied block."""
    x = np.asarray(values, dtype=float)
    if clamp_q is not None and x.size:
        x = np.maximum(x, np.quantile(x, clamp_q))
    if x.size <= 1:
        return np.full(x.size, 0.5)
    order = np.sort(x)
    rank = (np.searchsorted(order, x, "left") + np.searchsorted(order, x, "right") + 1) / 2
    return (rank - 1) / (x.size - 1)


def lomb_scargle(t_min: Sequence[float], x: Sequence[float], freqs: Sequence[float]) -> np.ndarray:
    """Scargle (1982) normalised periodogram of x at times t_min, freqs in cycles per minute."""
    t, y = np.asarray(t_min, dtype=float), np.asarray(x, dtype=float)
    y = y - y.mean()
    var = y.var()
    if var == 0:
        return np.zeros(len(freqs))
    w = 2 * np.pi * np.asarray(freqs, dtype=float)[:, None]
    tau = np.arctan2(np.sin(2 * w * t).sum(axis=1), np.cos(2 * w * t).sum(axis=1))[:, None] / (2 * w)
    c, s = np.cos(w * (t - tau)), np.sin(w * (t - tau))
    return ((c @ y) ** 2 / (c ** 2).sum(axis=1) + (s @ y) ** 2 / (s ** 2).sum(axis=1)) / (2 * var)


def cycle_peak_minutes(bins: Sequence[Optional[float]], bin_min: float = BIN_MS / 60_000) -> Optional[float]:
    """The period (minutes) of the largest Lomb-Scargle power on 200 frequencies evenly spaced in [1/180, 1/40] per
    minute, after a quadratic detrend over the defined bins; None with fewer than 4 defined bins."""
    points = [(k * bin_min, v) for k, v in enumerate(bins) if v is not None]
    if len(points) < 4:
        return None
    t, x = np.array(points).T
    x = x - np.polyval(np.polyfit(t, x, 2), t)
    freqs = np.linspace(*CYCLE_BAND, CYCLE_FREQS)
    return float(1 / freqs[int(np.argmax(lomb_scargle(t, x, freqs)))])


def kept_share(beats: Sequence[tuple[int, int, int]], bins: Sequence[Optional[float]], start_ms: int,
               bin_ms: int = BIN_MS) -> Optional[float]:
    """Kept beats in the bins' span / expected beats, expected = the sum over bins of bin minutes x HR, a bin with no
    HR taking the median HR of the defined bins; None when no bin is defined."""
    defined = [v for v in bins if v is not None]
    if not defined:
        return None
    fill = float(np.median(defined))
    expected = sum(bin_ms / 60_000 * (fill if v is None else v) for v in bins)
    times = [t for t, _, _ in beats]
    kept = bisect.bisect_left(times, start_ms + len(bins) * bin_ms) - bisect.bisect_left(times, start_ms)
    return kept / expected


def epoch_coverage(beats: Sequence[tuple[int, int, int]], start_ms: int, end_ms: int,
                   epoch_ms: int = EPOCH_MS) -> Optional[float]:
    """The share of the whole 30-s epochs from start_ms with >= 20 kept beats in [midpoint - 2.5 min, midpoint
    + 2.5 min); None for no epoch."""
    n = (end_ms - start_ms) // epoch_ms
    if n <= 0:
        return None
    times = [t for t, _, _ in beats]
    mids = [start_ms + k * epoch_ms + epoch_ms // 2 for k in range(n)]
    return sum(bisect.bisect_left(times, m + COVERAGE_HALF_MS) - bisect.bisect_left(times, m - COVERAGE_HALF_MS)
               >= MIN_BEATS for m in mids) / n


def clamp_block(values: Sequence[float], q: float = 0.75) -> Optional[float]:
    """The share of values at or below their q quantile (linear): >= q, above it when values tie at the quantile.
    None for no values."""
    x = np.asarray(values, dtype=float)
    return float((x <= np.quantile(x, q)).mean()) if x.size else None
