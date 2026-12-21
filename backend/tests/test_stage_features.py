"""The sleep-stage input features S0 needs (backend/src/ring/stage_features.py; the sleep-stage design, S0)."""

from fractions import Fraction

import numpy as np
import pytest

from backend.src.ring import derive, stage_features as sf
from backend.src.ring.derive import Sample, half_up
from backend.src.ring.layouts import IbiAmplitude

T0 = 1_780_000_200_000                      # on the 300-s UTC grid
MIN = 60_000


def test_a_90_minute_hr_cycle_peaks_at_90_minutes():
    t = np.arange(96) * 5.0                 # 8 h of 5-min bins
    hr = 60 + 4 * np.sin(2 * np.pi * t / 90) + np.random.default_rng(7).normal(0, 0.5, t.size)
    assert 85 <= sf.cycle_peak_minutes(list(hr)) <= 95


def test_white_noise_gives_a_deterministic_peak_in_the_band():
    noise = list(np.random.default_rng(11).normal(60, 2, 96))
    peak = sf.cycle_peak_minutes(noise)
    assert 40 <= peak <= 180 and peak == sf.cycle_peak_minutes(noise)


def test_cycle_peak_skips_missing_bins_and_needs_four():
    hr = [60 + 4 * np.sin(2 * np.pi * k * 5 / 90) for k in range(96)]
    assert 85 <= sf.cycle_peak_minutes([None if k % 7 == 3 else v for k, v in enumerate(hr)]) <= 95
    assert sf.cycle_peak_minutes([60.0, None, 61.0, 62.0]) is None


def test_mid_rank_scaling_and_clamp():
    assert list(sf.mid_rank([1, 1, 2])) == [0.25, 0.25, 1.0]
    assert list(sf.mid_rank([3.0])) == [0.5]
    ranks = sf.mid_rank(list(range(100)), clamp_q=0.75)
    assert len(set(ranks[:75])) == 1 and ranks[0] == (38 - 1) / 99   # one block: mid-rank (1 + 75) / 2 = 38
    assert len(set(ranks[75:])) == 25 and ranks[75] > ranks[0] and ranks[99] == 1.0


def test_clamp_block_is_exact_without_ties_and_larger_with_them():
    assert sf.clamp_block(list(range(100))) == 0.75
    assert sf.clamp_block([0.0] * 80 + list(range(1, 21))) == 0.8   # ties at the quantile join the block
    assert sf.clamp_block([]) is None


def _beats(start_ms: int, ibis: list, run: int = 1) -> list:
    """Kept beats (t, ibi, run) placed back to back from start_ms."""
    out, at = [], start_ms
    for ibi in ibis:
        at += ibi
        out.append((at, ibi, run))
    return out


def test_hr_bins_apply_the_bin_test_and_need_20_beats():
    beats = _beats(T0, [1000] * 25 + [1400])             # 26 beats in bin 0; 1400 is > 30 % from 1000
    beats += _beats(T0 + 5 * MIN, [800] * 19)            # bin 1: 19 beats
    assert sf.hr_bins(beats, T0, T0 + 15 * MIN + 1) == [60.0, None, None]
    # The 30 % edge is exact: 1300 is kept, so the median of 20 x 1000 and 1 x 1300 is still 1000.
    assert sf.hr_bins(_beats(T0, [1000] * 19 + [1300]), T0, T0 + 5 * MIN) == [60.0]
    assert sf.hr_bins(_beats(T0, [1000] * 19 + [1301]), T0, T0 + 5 * MIN) == [None]


def test_kept_share_and_epoch_coverage_on_a_hand_made_night():
    # Two bins: bin 0 has 300 beats of 1000 ms (60 bpm), bin 1 none. Expected = 5 min x 60 + 5 min x 60 (bin 1
    # takes the median of the defined bins) = 600; kept 300.
    beats = _beats(T0 - 1000, [1000] * 300)               # t = T0 .. T0 + 299 s
    bins = sf.hr_bins(beats, T0, T0 + 10 * MIN)
    assert bins == [60.0, None]
    assert sf.kept_share(beats, bins, T0) == 0.5
    assert sf.kept_share([], [None, None], T0) is None
    # 20 epochs of 30 s; beats at T0 + 0 .. 299 s. Epoch k counts the beats in [30k - 135, 30k + 165) s: at least 20
    # while 300 - (30k - 135) >= 20, i.e. k <= 13: 14 of 20 epochs.
    times = [t for t, _, _ in beats]
    expected = sum(sum(m - 150_000 <= t < m + 150_000 for t in times) >= 20
                   for m in (T0 + 30_000 * k + 15_000 for k in range(20))) / 20
    assert sf.epoch_coverage(beats, T0, T0 + 10 * MIN) == expected == 14 / 20
    assert sf.epoch_coverage(beats, T0, T0 + 29_999) is None


def test_kept_beats_stamp_as_derive_and_apply_the_record_tests():
    # A dropped 2500-ms beat still advances the time; the 550-ms tail beat with amplitude 0 is tail noise.
    sample = Sample(T0, 9, IbiAmplitude(((1000, 5), (2500, 5), (1000, 5), (1000, 5), (1000, 5), (550, 0))))
    assert sf.kept_beats([sample]) == [(T0 + 1000, 1000, 9), (T0 + 4500, 1000, 9), (T0 + 5500, 1000, 9),
                                       (T0 + 6500, 1000, 9)]
    assert derive.ibi_keep(sample.decoded.beats) == [True, False, True, True, True, False]


def test_hr_bins_match_derive_on_every_bin_it_emits():
    rng = np.random.default_rng(3)
    samples = []
    for k in range(400):                                  # 40 min of 0x60 records, 6 s apart, some junk beats
        beats = [(int(rng.normal(900 + 100 * np.sin(k / 30), 40)), int(rng.integers(0, 3))) for _ in range(6)]
        if k % 17 == 0:
            beats[2] = (int(rng.integers(150, 2600)), 0)
        samples.append(Sample(T0 + 6000 * k + int(rng.integers(0, 900)), k, IbiAmplitude(tuple(beats))))
    derived = {p.unix_ms: p.hr_bpm for p in derive._ibi_pairs(samples, None, set())}
    bins = sf.hr_bins(sf.kept_beats(samples), T0, T0 + 45 * MIN)
    assert len(derived) >= 7
    for stamp, hr in derived.items():
        assert half_up(Fraction(bins[(stamp - derive.HR_BIN_MS - T0) // derive.HR_BIN_MS])) == hr


@pytest.mark.parametrize("ibi, kept", [(1300, True), (1301, False)])
def test_hr_bins_and_derive_agree_at_the_30_percent_edge(ibi, kept):
    # Nineteen beats alternating 990/1010 and one candidate: median 1000, so the bin has 20 beats exactly when the
    # candidate is within 30 %.
    sample = Sample(T0, 1, IbiAmplitude(tuple((b, 5) for b in [ibi] + [990, 1010] * 9 + [990])))
    derived = derive._ibi_pairs([sample], None, set())
    bins = sf.hr_bins(sf.kept_beats([sample]), T0, T0 + 5 * MIN)
    assert (bins != [None]) is bool(derived) is kept
    if kept:
        assert half_up(Fraction(bins[0])) == derived[0].hr_bpm


# The WP-E fixtures of the derive tests (test_ring_derive.py), each a list of 0x60 records 30 s apart from W0.
def _wpe_fixtures() -> list:
    from test_ring_derive import alt

    tail = []
    for position, amplitude, ibi_ms in ((19, 0, 550), (18, 0, 550), (17, 0, 550), (19, 5, 550), (19, 0, 600)):
        beats = alt(19, 560, 580)
        beats.insert(position, (ibi_ms, amplitude))
        tail.append([beats])
    return [[alt(12), alt(12)], [alt(20)], [alt(19)], [[1300] + alt(19)], [[1301] + alt(19)],
            [[2000] + alt(19, 1590, 1610)], [[2001] + alt(19, 1590, 1610)], [[300] + alt(19, 300, 320)],
            [[299] + alt(19, 300, 320)], *tail, [alt(19), [600, 600, 600, 600, 600, 1000]],
            [alt(19), [1300] * 6], [alt(19), [1400] * 6], [alt(12, 1000, 1040), [1200, 2500] + alt(10, 1000, 1040)],
            [alt(20, 950, 970)], [[1000] * 24]]


@pytest.mark.parametrize("records", _wpe_fixtures())
def test_hr_bins_match_derive_on_the_wpe_fixtures(records):
    from test_ring_derive import W0, ibi

    samples = [ibi(W0 + 30_000 * k, 7000 + k, r) for k, r in enumerate(records)]
    derived = derive._ibi_pairs(samples, None, set())
    bins = sf.hr_bins(sf.kept_beats(samples), W0, W0 + 10 * MIN)
    for pair in derived:
        assert half_up(Fraction(bins[(pair.unix_ms - derive.HR_BIN_MS - W0) // derive.HR_BIN_MS])) == pair.hr_bpm
    # A bin derive emits is defined here; a bin derive drops for rmssd reasons only may still be defined here.
    assert len([b for b in bins if b is not None]) >= len(derived)
