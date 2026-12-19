"""The numpy statistics behind the insights engine, against known values."""
import math

import numpy as np
import pandas as pd
import pytest

from backend.src.insights import stats


def test_t_distribution_p_values():
    assert stats.t_two_sided_p(2.086, 20) == pytest.approx(0.05, abs=5e-4)
    assert stats.t_two_sided_p(2.228, 10) == pytest.approx(0.05, abs=5e-4)
    assert stats.t_two_sided_p(0.0, 15) == pytest.approx(1.0)
    assert stats.t_two_sided_p(1.96, 100000) == pytest.approx(0.05, abs=1e-3)  # -> normal
    assert stats.t_two_sided_p(2.449, 18) == pytest.approx(0.0248, abs=2e-4)


def test_betainc_symmetry():
    for a, b, x in ((2.0, 3.0, 0.3), (0.5, 9.0, 0.8), (10.0, 0.5, 0.99)):
        assert stats.betainc(a, b, x) == pytest.approx(1 - stats.betainc(b, a, 1 - x), abs=1e-12)
    assert stats.betainc(1.0, 1.0, 0.37) == pytest.approx(0.37)


def _weekly(n_days, rng, sunday_shift=-3000.0, tag_effect=0.0, tag_weekdays=(6,)):
    """Steps-like data: Sundays lower; a tag mostly on Sundays with an optional true effect."""
    weekday = np.arange(n_days) % 7
    values = rng.normal(9000, 800, n_days) + np.where(weekday == 6, sunday_shift, 0.0)
    tagged = np.isin(weekday, tag_weekdays) & (rng.random(n_days) < 0.5)
    values = values + np.where(tagged, tag_effect, 0.0)
    return values[:, None], weekday, tagged


def test_stratified_effect_removes_weekday_confounding():
    values, weekday, tagged = _weekly(364, np.random.default_rng(2))
    est = stats.stratified_effect(values[tagged], weekday[tagged], values[~tagged], weekday[~tagged],
                                  np.random.default_rng(9))
    raw = values[tagged].mean() - values[~tagged].mean()
    assert raw < -2000  # the naive comparison blames the tag for Sundays
    assert abs(est["diff"][0]) < 400
    assert est["ci_low"][0] < 0 < est["ci_high"][0]
    assert est["n_with"][0] == tagged.sum()
    assert est["n_without"][0] == ((weekday == 6) & ~tagged).sum()  # only Sundays take part


def test_stratified_effect_recovers_a_real_effect():
    values, weekday, tagged = _weekly(364, np.random.default_rng(4), tag_effect=-1500.0, tag_weekdays=(5, 6))
    est = stats.stratified_effect(values[tagged], weekday[tagged], values[~tagged], weekday[~tagged],
                                  np.random.default_rng(9))
    assert est["diff"][0] == pytest.approx(-1500, abs=400)
    assert est["ci_low"][0] < est["diff"][0] < est["ci_high"][0] < 0
    again = stats.stratified_effect(values[tagged], weekday[tagged], values[~tagged], weekday[~tagged],
                                    np.random.default_rng(9))
    assert again["ci_low"][0] == est["ci_low"][0]  # deterministic for a given seed


def test_stratified_effect_single_stratum_is_plain_difference():
    rng = np.random.default_rng(1)
    with_vals = rng.normal(10, 2, size=(40, 2))
    without_vals = rng.normal(12, 2, size=(200, 2))
    without_vals[::7, 0] = np.nan  # missing days are skipped
    est = stats.stratified_effect(with_vals, np.zeros(40, int), without_vals, np.zeros(200, int),
                                  np.random.default_rng(5))
    observed = with_vals.mean(axis=0) - np.nanmean(without_vals, axis=0)
    np.testing.assert_allclose(est["diff"], observed)
    assert est["n_without"].tolist() == [171, 200]
    assert est["ci_low"][0] < observed[0] < est["ci_high"][0] < 0
    width = est["ci_high"][0] - est["ci_low"][0]
    assert width == pytest.approx(2 * 2.02 * math.sqrt(4 / 40 + 4 / 171), rel=0.25)


def test_stratified_effect_needs_comparison_days_in_the_stratum():
    with_vals = np.array([[1.0], [2.0], [3.0]])
    without_vals = np.array([[5.0], [6.0], [7.0]])
    est = stats.stratified_effect(with_vals, np.array([0, 0, 1]), without_vals, np.array([0, 0, 1]),
                                  np.random.default_rng(0))
    assert est["n_with"][0] == 2 and est["n_without"][0] == 2  # stratum 1 has a single comparison day
    assert est["diff"][0] == pytest.approx(1.5 - 5.5)


def test_expanded_percentiles():
    assert stats.t_quantile(0.975, 10) == pytest.approx(2.228, abs=1e-3)
    assert stats.t_quantile(0.975, 1e6) == pytest.approx(1.96, abs=1e-3)
    lo, hi = stats.expanded_percentiles(30)
    assert lo == pytest.approx(1.88, abs=0.02) and hi == pytest.approx(100 - lo)
    assert stats.expanded_percentiles(1) == (0.0, 100.0)
    assert stats.expanded_percentiles(10)[0] < stats.expanded_percentiles(100)[0] < 2.5


def test_window_stats_match_pandas():
    rng = np.random.default_rng(3)
    values = rng.normal(50, 5, 200)
    values[rng.random(200) < 0.2] = np.nan
    positions = np.arange(200)
    st = stats.window_stats(stats.trailing_windows(values, positions, 28))
    shifted = pd.Series(values).shift(1).rolling(28, min_periods=1)
    np.testing.assert_allclose(st["median"][1:], shifted.median().to_numpy()[1:], equal_nan=True)
    np.testing.assert_allclose(st["q25"][1:], shifted.quantile(0.25).to_numpy()[1:], equal_nan=True)
    np.testing.assert_allclose(st["q75"][1:], shifted.quantile(0.75).to_numpy()[1:], equal_nan=True)
    assert st["n"][0] == 0 and np.isnan(st["median"][0])
    assert st["n"][100] == (~np.isnan(values[72:100])).sum()


def test_robust_scale_fallbacks():
    mostly_same = np.array([[5.0] * 20 + [6.0] * 8])  # MAD 0 -> IQR (5..6) / 1.349
    st = stats.window_stats(mostly_same)
    assert st["scale"][0] == pytest.approx(1 / 1.349)
    rare = np.array([[5.0] * 27 + [6.0]])  # MAD 0, IQR 0 -> standard deviation
    assert stats.window_stats(rare)["scale"][0] == pytest.approx(np.std(rare, ddof=1))
    constant = np.array([[7.0] * 28])
    st = stats.window_stats(constant)
    assert st["scale"][0] == 0
    z = stats.robust_z(np.array([9.0]), st)
    assert z[0] == 0  # no spread at all: z = 0
    floored = stats.window_stats(constant, min_scale=2.0)
    assert stats.robust_z(np.array([9.0]), floored)[0] == pytest.approx(1.0)
    few = stats.window_stats(np.array([[1.0, 2.0, np.nan, np.nan]]))
    assert np.isnan(stats.robust_z(np.array([3.0]), few)[0])  # fewer than 7 values


def test_robust_z_uses_mad():
    window = np.array([[10.0, 11, 12, 13, 14, 15, 16, 17, 18]])  # median 14, MAD 2
    st = stats.window_stats(window)
    assert st["median"][0] == 14 and st["scale"][0] == pytest.approx(1.4826 * 2)
    assert stats.robust_z(np.array([20.0]), st)[0] == pytest.approx(6 / (1.4826 * 2))
