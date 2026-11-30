"""
The statistics the engine needs, on numpy alone (scipy isn't a dependency).

Everything here is pure and vectorised where it matters: rolling windows are processed as a
(days x window) matrix, bootstrap resamples as a (resamples x days) count matrix.
"""
from __future__ import annotations

import functools
import math
from typing import Dict, List, Optional, Sequence, Tuple

import numpy as np

from . import constants as C


# --- Ranks and correlation -----------------------------------------------------------------------

def rankdata(a: np.ndarray) -> np.ndarray:
    """Ranks 1..n, ties get their average rank (like scipy.stats.rankdata(method='average'))."""
    a = np.asarray(a, dtype=float)
    sorter = np.argsort(a, kind="mergesort")
    inv = np.empty(sorter.size, dtype=np.intp)
    inv[sorter] = np.arange(sorter.size, dtype=np.intp)
    s = a[sorter]
    obs = np.r_[True, s[1:] != s[:-1]]
    dense = obs.cumsum()[inv]
    count = np.r_[np.nonzero(obs)[0], len(obs)]
    return 0.5 * (count[dense] + count[dense - 1] + 1)


def pearson(x: np.ndarray, y: np.ndarray) -> Optional[float]:
    """Pearson's r, or None when either side is constant or there are fewer than 3 pairs."""
    if x.size < 3 or x.size != y.size:
        return None
    xm = x - x.mean()
    ym = y - y.mean()
    sxx = float(xm @ xm)
    syy = float(ym @ ym)
    if not (sxx > 1e-12 and syy > 1e-12):
        return None
    r = float(xm @ ym) / math.sqrt(sxx * syy)
    return max(-1.0, min(1.0, r))


def spearman(x: np.ndarray, y: np.ndarray) -> Optional[float]:
    """Spearman's rho: Pearson on average ranks."""
    if x.size < 3:
        return None
    return pearson(rankdata(x), rankdata(y))


def fisher_ci(r: float, n: float, se_factor: float = 1.0) -> Tuple[Optional[float], Optional[float]]:
    """95% interval of a correlation through Fisher's z transform."""
    if r is None or n <= 3:
        return None, None
    rr = min(max(r, -0.9999999), 0.9999999)
    z = math.atanh(rr)
    se = math.sqrt(se_factor / (n - 3))
    return math.tanh(z - C.CI_Z * se), math.tanh(z + C.CI_Z * se)


def _betacf(a: float, b: float, x: float) -> float:
    """Continued fraction of the incomplete beta function (modified Lentz)."""
    tiny = 1e-300
    qab, qap, qam = a + b, a + 1.0, a - 1.0
    c = 1.0
    d = 1.0 - qab * x / qap
    d = 1.0 / (d if abs(d) > tiny else tiny)
    h = d
    for m in range(1, 300):
        m2 = 2 * m
        aa = m * (b - m) * x / ((qam + m2) * (a + m2))
        d = 1.0 + aa * d
        d = 1.0 / (d if abs(d) > tiny else tiny)
        c = 1.0 + aa / c
        c = c if abs(c) > tiny else tiny
        h *= d * c
        aa = -(a + m) * (qab + m) * x / ((a + m2) * (qap + m2))
        d = 1.0 + aa * d
        d = 1.0 / (d if abs(d) > tiny else tiny)
        c = 1.0 + aa / c
        c = c if abs(c) > tiny else tiny
        delta = d * c
        h *= delta
        if abs(delta - 1.0) < 3e-16:
            break
    return h


def betainc(a: float, b: float, x: float) -> float:
    """Regularised incomplete beta function I_x(a, b)."""
    if x <= 0.0:
        return 0.0
    if x >= 1.0:
        return 1.0
    log_bt = math.lgamma(a + b) - math.lgamma(a) - math.lgamma(b) + a * math.log(x) + b * math.log1p(-x)
    bt = math.exp(log_bt)
    if x < (a + 1.0) / (a + b + 2.0):
        return bt * _betacf(a, b, x) / a
    return 1.0 - bt * _betacf(b, a, 1.0 - x) / b


def t_two_sided_p(t: float, df: float) -> Optional[float]:
    """P(|T| >= |t|) for Student's t with df degrees of freedom."""
    if df <= 0 or t is None or math.isnan(t):
        return None
    if math.isinf(t):
        return 0.0
    return min(1.0, max(0.0, betainc(0.5 * df, 0.5, df / (df + t * t))))


def correlation_p(r: Optional[float], n: float) -> Optional[float]:
    """
    Two-sided p-value of a correlation via t = r * sqrt((n - 2) / (1 - r^2)) on n - 2 degrees of
    freedom. n may be an effective sample size (a float, see effective_n).
    """
    if r is None or n is None or n <= 2:
        return None
    if abs(r) >= 1.0:
        return 0.0
    df = n - 2
    return t_two_sided_p(abs(r) * math.sqrt(df / (1.0 - r * r)), df)


def lag1_autocorr(values: np.ndarray) -> Optional[float]:
    """Lag-1 autocorrelation of a daily series with NaN gaps: Pearson r of consecutive-day pairs."""
    if values.size < 4:
        return None
    a, b = values[:-1], values[1:]
    ok = ~np.isnan(a) & ~np.isnan(b)
    if ok.sum() < 3:
        return None
    return pearson(a[ok], b[ok])


def effective_n(n: int, r1x: Optional[float], r1y: Optional[float]) -> float:
    """
    Sample size corrected for autocorrelation in both series (Bartlett; Dawdy & Matalas):
    n_eff = n * (1 - r1x * r1y) / (1 + r1x * r1y), clipped to [3, n].
    Day-to-day health data is autocorrelated, so n days carry less independent evidence than n.
    """
    prod = (r1x or 0.0) * (r1y or 0.0)
    n_eff = n * (1.0 - prod) / (1.0 + prod) if prod < 1.0 else 3.0
    return float(min(max(n_eff, 3.0), n))


def benjamini_hochberg(p_values: Sequence[float]) -> List[float]:
    """Benjamini-Hochberg adjusted p-values (q-values), same order as the input."""
    p = np.asarray(p_values, dtype=float)
    m = p.size
    if m == 0:
        return []
    order = np.argsort(p)
    ranked = p[order] * m / np.arange(1, m + 1)
    q = np.minimum.accumulate(ranked[::-1])[::-1]
    out = np.empty(m)
    out[order] = np.minimum(q, 1.0)
    return out.tolist()


def strength(rho: Optional[float]) -> str:
    if rho is None:
        return "none"
    for threshold, label in C.STRENGTH_LEVELS:
        if abs(rho) >= threshold:
            return label
    return "none"


def linear_fit(x: np.ndarray, y: np.ndarray) -> Tuple[Optional[float], Optional[float]]:
    """Least-squares slope and intercept of y on x."""
    if x.size < 3:
        return None, None
    xm = x - x.mean()
    sxx = float(xm @ xm)
    if sxx <= 1e-12:
        return None, None
    slope = float(xm @ (y - y.mean())) / sxx
    return slope, float(y.mean() - slope * x.mean())


# --- Group comparisons ---------------------------------------------------------------------------

def standardised_difference(diff: float, a: np.ndarray, b: np.ndarray) -> Optional[float]:
    """A mean difference in units of the pooled SD of a and b, with Hedges' small-sample correction."""
    n1, n2 = a.size, b.size
    if n1 < 2 or n2 < 2 or diff is None or not np.isfinite(diff):
        return None
    pooled = ((n1 - 1) * a.var(ddof=1) + (n2 - 1) * b.var(ddof=1)) / (n1 + n2 - 2)
    if not pooled > 1e-12:
        return None
    return float(diff / math.sqrt(pooled) * (1.0 - 3.0 / (4.0 * (n1 + n2) - 9.0)))


def hedges_g(a: np.ndarray, b: np.ndarray) -> Optional[float]:
    """Standardised mean difference (a - b) with Hedges' small-sample correction."""
    if a.size < 2 or b.size < 2:
        return None
    return standardised_difference(float(a.mean() - b.mean()), a, b)


def resample_counts(rng: np.random.Generator, n: int, resamples: int) -> np.ndarray:
    """(resamples x n) matrix: how often each of n items is drawn in each bootstrap resample."""
    idx = rng.integers(0, n, size=(resamples, n))
    flat = (np.arange(resamples)[:, None] * n + idx).ravel()
    return np.bincount(flat, minlength=resamples * n).reshape(resamples, n).astype(float)


def _resampled_means(counts: np.ndarray, values: np.ndarray) -> np.ndarray:
    """Means of every resample (rows of counts) for every column of values (NaN = missing)."""
    valid = ~np.isnan(values)
    num = counts @ np.where(valid, values, 0.0)
    den = counts @ valid.astype(float)
    with np.errstate(invalid="ignore", divide="ignore"):
        return num / den


@functools.lru_cache(maxsize=512)
def t_quantile(q: float, df: float) -> float:
    """The q-quantile (q > 0.5) of Student's t with df degrees of freedom, by bisection."""
    target = 2.0 * (1.0 - q)  # two-sided tail probability
    lo, hi = 0.0, 1e4
    for _ in range(200):
        mid = 0.5 * (lo + hi)
        if t_two_sided_p(mid, df) > target:
            lo = mid
        else:
            hi = mid
        if hi - lo < 1e-10:
            break
    return 0.5 * (lo + hi)


def expanded_percentiles(n: int) -> Tuple[float, float]:
    """
    Percentile levels for a 95% "expanded percentile" bootstrap interval (Hesterberg 2015): plain
    2.5/97.5 percentiles are too narrow for small samples, so the levels move out to match
    sqrt(n / (n - 1)) * t(0.975, n - 1). n = 30 -> 1.9/98.1, n = 10 -> 0.8/99.2, n = 3 -> min/max.
    """
    if not C.BOOTSTRAP_EXPANDED:
        return 2.5, 97.5
    if n < 2:
        return 0.0, 100.0
    z = math.sqrt(n / (n - 1.0)) * t_quantile(0.975, n - 1.0)
    tail = 0.5 * math.erfc(z / math.sqrt(2.0)) * 100.0
    return tail, 100.0 - tail


def _percentile_ci(draws: np.ndarray, resamples: int, n_small: np.ndarray) -> Tuple[np.ndarray, np.ndarray]:
    """Per-column expanded-percentile 95% interval of bootstrap draws, NaN draws ignored (needs half valid)."""
    low = np.full(draws.shape[1], np.nan)
    high = np.full(draws.shape[1], np.nan)
    for j in range(draws.shape[1]):
        col = draws[:, j]
        col = col[~np.isnan(col)]
        if col.size >= resamples // 2:
            low[j], high[j] = np.percentile(col, expanded_percentiles(int(n_small[j])))
    return low, high


def stratified_effect(with_values: np.ndarray, with_strata: np.ndarray, without_values: np.ndarray,
                      without_strata: np.ndarray, rng: np.random.Generator,
                      resamples: int = C.BOOTSTRAP_RESAMPLES,
                      min_without: int = C.TAG_STRATUM_MIN_WITHOUT) -> Dict[str, np.ndarray]:
    """
    Mean difference between tag days ("with") and other days ("without"), standardised to the tag
    days' stratum mix (post-stratification, strata = weekdays):

        diff = mean(with) - sum_k share_k * mean(without in stratum k)

    where share_k is the fraction of tag days in stratum k. Tag days in a stratum with fewer than
    `min_without` comparison days are left out (nothing to match them with); comparison days in
    strata without tag days don't take part. Inputs are (days x metrics), NaN = missing.

    The 95% interval is a bootstrap that resamples tag days as a whole (so their own spread counts,
    and the stratum mix varies as it would) and comparison days within each stratum, read off at
    expanded percentiles for the smaller group's size (see expanded_percentiles).

    Returns per-metric arrays with_mean, without_mean, diff, n_with, n_without, ci_low, ci_high, and
    the masks with_used (n1 x m) and without_used (n2 x m) of the values that took part.
    """
    m = with_values.shape[1]
    w_used = ~np.isnan(with_values)
    o_valid = ~np.isnan(without_values)
    o_used = np.zeros_like(o_valid)
    strata = np.unique(with_strata)
    for k in strata:
        rows_w, rows_o = with_strata == k, without_strata == k
        enough = o_valid[rows_o].sum(axis=0) >= min_without
        w_used[rows_w] &= enough
        o_used[rows_o] = o_valid[rows_o] & (w_used[rows_w].sum(axis=0) > 0)
    w_vals = np.where(w_used, with_values, 0.0)
    o_vals = np.where(o_used, without_values, 0.0)
    w_mask, o_mask = w_used.astype(float), o_used.astype(float)
    n_with, n_without = w_used.sum(axis=0), o_used.sum(axis=0)

    def estimate(w_counts: np.ndarray, o_counts: Dict[int, np.ndarray]) -> Tuple[np.ndarray, ...]:
        """(diff, with mean, matched without mean) per row of resample counts (ones = the point estimate)."""
        den = w_counts @ w_mask
        with np.errstate(invalid="ignore", divide="ignore"):
            mean_w = (w_counts @ w_vals) / den
            counterfactual = np.zeros_like(den)
            for k in strata:
                rows_w, rows_o = with_strata == k, without_strata == k
                den_k = w_counts[:, rows_w] @ w_mask[rows_w]
                if not rows_o.any():
                    continue
                c = o_counts[k]
                mean_o = (c @ o_vals[rows_o]) / (c @ o_mask[rows_o])
                counterfactual += np.where(den_k > 0, den_k * mean_o, 0.0)
            return mean_w - counterfactual / den, mean_w, counterfactual / den

    ones_o = {k: np.ones((1, int((without_strata == k).sum()))) for k in strata}
    diff, with_mean, without_mean = (a[0] for a in estimate(np.ones((1, with_values.shape[0])), ones_o))

    low = np.full(m, np.nan)
    high = np.full(m, np.nan)
    if with_values.shape[0] and (n_with > 0).any():
        w_counts = resample_counts(rng, with_values.shape[0], resamples)
        o_counts = {k: resample_counts(rng, int((without_strata == k).sum()), resamples) for k in strata}
        low, high = _percentile_ci(estimate(w_counts, o_counts)[0], resamples, np.minimum(n_with, n_without))
    return {"with_mean": with_mean, "without_mean": without_mean, "diff": diff, "n_with": n_with,
            "n_without": n_without, "ci_low": low, "ci_high": high, "with_used": w_used, "without_used": o_used}


# --- Rolling personal baselines ------------------------------------------------------------------

def _quantile_sorted(s: np.ndarray, n: np.ndarray, q: float) -> np.ndarray:
    """Row-wise linear-interpolation quantile of rows sorted with NaN last; n = valid count per row."""
    rows = np.arange(s.shape[0])
    pos = np.where(n > 0, q * (n - 1), 0.0)
    lo = np.floor(pos).astype(np.intp)
    hi = np.minimum(lo + 1, np.maximum(n - 1, 0))
    v_lo = s[rows, lo]
    v_hi = s[rows, hi]
    out = v_lo + (v_hi - v_lo) * (pos - lo)
    out[n == 0] = np.nan
    return out


def window_stats(windows: np.ndarray, min_scale: float = 0.0) -> Dict[str, np.ndarray]:
    """
    Per row of a (k x w) matrix of values (NaN = missing): n, median, q25, q75 and a robust
    scale (1.4826 * MAD, else IQR / 1.349, else the standard deviation, else 0), never below
    min_scale when that is given.
    """
    valid = ~np.isnan(windows)
    n = valid.sum(axis=1)
    s = np.sort(windows, axis=1)
    median = _quantile_sorted(s, n, 0.5)
    q25 = _quantile_sorted(s, n, 0.25)
    q75 = _quantile_sorted(s, n, 0.75)
    mad = _quantile_sorted(np.sort(np.abs(windows - median[:, None]), axis=1), n, 0.5)

    safe_n = np.maximum(n, 1)
    mean = np.where(valid, windows, 0.0).sum(axis=1) / safe_n
    sq = np.where(valid, (windows - mean[:, None]) ** 2, 0.0).sum(axis=1)
    std = np.sqrt(np.where(n > 1, sq / np.maximum(n - 1, 1), 0.0))

    scale = C.MAD_TO_SD * mad
    scale = np.where(scale > 1e-12, scale, (q75 - q25) / C.IQR_TO_SD)
    scale = np.where(scale > 1e-12, scale, std)
    scale = np.where(scale > 1e-12, scale, 0.0)
    if min_scale > 0:
        scale = np.maximum(scale, min_scale)
    return {"n": n, "median": median, "q25": q25, "q75": q75, "scale": scale}


def robust_z(values: np.ndarray, stats: Dict[str, np.ndarray], min_n: int = C.BASELINE_MIN_VALUES) -> np.ndarray:
    """Robust z of each value against its own window stats; NaN without a value or enough history."""
    scale = stats["scale"]
    with np.errstate(invalid="ignore", divide="ignore"):
        z = np.where(scale > 0, (values - stats["median"]) / np.where(scale > 0, scale, 1.0), 0.0)
    return np.where((stats["n"] >= min_n) & ~np.isnan(values), z, np.nan)


def trailing_windows(values: np.ndarray, positions: np.ndarray, width: int = C.BASELINE_WINDOW_DAYS) -> np.ndarray:
    """
    (len(positions) x width) matrix; row k holds values[p - width : p] for p = positions[k],
    i.e. the `width` days before day p (p itself excluded). Out-of-range days are NaN.
    """
    idx = positions[:, None] + np.arange(-width, 0)[None, :]
    inside = (idx >= 0) & (idx < values.size)
    if values.size == 0:
        return np.full(idx.shape, np.nan)
    return np.where(inside, values[np.clip(idx, 0, values.size - 1)], np.nan)
