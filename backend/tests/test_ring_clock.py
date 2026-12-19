"""
The ring clock (design v3 E1; amendment 3 C3-E1 and C3-F2 step 2; amendment 14 E-1 and F-2; amendment 15 F-2
part 2). Every number here is invented: no ring, phone or export was read.
"""
import random

import pytest

from backend.src.ring import clock
from backend.src.ring.clock import Anchor, BatchRow, Change, Dated

U0 = 1_770_076_800_000          # 2026-02-03T00:00:00Z, the instant amendment 15's vector uses
SEC = 1_000
MIN = 60_000
HOUR = 3_600_000
DAY = 86_400_000


def R(ring_ms, unix_ms, id):
    return Anchor("R", ring_ms, unix_ms, id)


def P(ring_ms, unix_ms, id):
    return Anchor("P", ring_ms, unix_ms, id)


def shape(table):
    """Each segment as (kind, the ids of its kept anchors)."""
    return [(s.kind, [a.id for a in s.anchors]) for s in table.segments]


@pytest.fixture
def no_check(monkeypatch):
    """The anchors of a test that uses this are inconsistent on purpose, to reach a rule that the PKG-8 check
    (clock._inconsistent) would otherwise pre-empt by leaving a phone anchor out."""
    monkeypatch.setattr(clock, "_inconsistent", lambda anchors: set())


# --- Segments: rule 1 --------------------------------------------------------------------------------

def test_constants_are_the_designs():
    assert clock.MIN_ANCHOR_UNIX_MS == 1_735_689_600_000          # 2025-01-01T00:00:00Z
    assert (clock.TOLERANCE_MS, clock.TOLERANCE_DIVISOR) == (1_800_000, 50)
    assert (clock.ABSORB_EARLY_MS, clock.ABSORB_LATE_MS) == (60_000, 7_200_000)
    assert (clock.SEEN_SLACK_MS, clock.RUN_MAX_STEP_MS, clock.RUN_SLACK_MS) == (600_000, 3_600_000, 60_000)


def test_a_date_outside_the_date_range_is_undated():
    """Final audit server-decode-2: an anchor at an absurd ring_ms converts a low counter to before 1970 (here
    before year 1); that record is undated, while the same table dates a record near the anchor."""
    table = clock.build_segments([R(10 ** 15, U0, 1)])
    assert clock.date_record(table, 5 * HOUR, U0, None) is None
    assert clock.date_record(table, 10 ** 15 - HOUR, U0, None) == Dated(U0 - HOUR, 0, False, False)
    low = clock.build_segments([R(U0, U0, 1)])                    # origin 0: ring_ms equals unix_ms
    assert clock.date_record(low, 0, U0, None) == Dated(0, 0, False, False)
    assert clock.date_record(low, -1, U0, None) is None
    assert clock.in_date_range(clock.DATE_MAX_MS) and not clock.in_date_range(clock.DATE_MAX_MS + 1)


def _dated_between_two_anchors(ring_of_real):
    """The final audit's model (server-decode-1): two R anchors 3 h apart, a record every 30 s between them, all in
    one batch, received a minute after the second anchor. Returns (true unix_ms, date) for each record."""
    u1, r1 = U0, 50_000_000
    u2 = u1 + 3 * HOUR
    r2 = ring_of_real(u1, r1, u2)
    table = clock.build_segments([R(r1, u1, 1), R(r2, u2, 2)])
    truth = {100 + k: (ring_of_real(u1, r1, u1 + k * 30 * SEC), u1 + k * 30 * SEC) for k in range(1, 360)}
    rows = [BatchRow(k, r, rid, False) for k, (rid, (r, _)) in enumerate(truth.items())]
    binding = clock.bind_batch(rows + [BatchRow(len(rows), r2, 2, True)])
    assert len(table.segments) == 2
    return [(real, clock.date_record(table, r, u2 + MIN, binding[rid])) for rid, (r, real) in truth.items()]


def test_a_fast_counter_between_split_anchors_is_extrapolated_a_known_limit():
    """Pins the known limit in the module docstring: at 1.5x wall time every record is dated and the worst is
    about 1.2 h off (E1's latest candidate; the references would leave them undated)."""
    dated = _dated_between_two_anchors(lambda u1, r1, real: r1 + (real - u1) * 3 // 2)
    errors = [abs(d.unix_ms - real) for real, d in dated]
    assert len(errors) == 359 and sum(e > 5 * MIN for e in errors) == 319
    assert 1.1 * HOUR < max(errors) < 1.2 * HOUR


@pytest.mark.parametrize("jump", [2 * HOUR, 28 * HOUR])
def test_a_counter_jump_between_split_anchors_is_dated_exactly(jump):
    """What leaving the gap undated would lose: a counter that jumps by 2 h or 28 h half-way between two anchors
    has every record at its true time."""
    dated = _dated_between_two_anchors(
        lambda u1, r1, real: r1 + (real - u1) + (jump if real - u1 >= 90 * MIN else 0))
    assert [d.unix_ms for _, d in dated] == [real for real, _ in dated]


@pytest.mark.parametrize("origin_shift, segments", [
    (1_800_000, 1), (1_800_001, 2), (-1_800_000, 1), (-1_800_001, 2),
])
def test_split_threshold_of_thirty_minutes(origin_shift, segments):
    # one hour of counter: 2 % of it is 72 s, so the 30 minutes decide
    table = clock.build_segments([R(HOUR, U0 + HOUR, 1), R(2 * HOUR, U0 + 2 * HOUR + origin_shift, 2)])
    assert len(table.segments) == segments
    assert table.placed[("R", 2)] == ("kept", segments - 1)


@pytest.mark.parametrize("origin_shift, segments", [
    (14_400_000, 1), (14_400_001, 2), (-14_400_000, 1), (-14_400_001, 2),
])
def test_split_threshold_of_two_percent_of_a_long_distance(origin_shift, segments):
    distance = 200 * HOUR + 49                       # 720,000,049 // 50 = 14,400,000
    a = R(HOUR, U0 + 300 * HOUR, 1)
    b = R(HOUR + distance, a.unix_ms + distance + origin_shift, 2)
    assert len(clock.build_segments([a, b]).segments) == segments


def test_a_decreasing_ring_ms_opens_a_segment():
    # same origin to the millisecond apart from the step back of the counter
    table = clock.build_segments([R(5 * HOUR, U0, 1), R(5 * HOUR - 1, U0 + 1, 2)])
    assert shape(table) == [("R", [1]), ("R", [2])]


def test_split_skip_join_in_that_order_and_placed_for_each():
    anchors = [
        R(0, U0, 10),                                     # opens segment 0
        R(10 * MIN, U0 + 10 * MIN, 11),                   # joins
        R(10 * MIN, U0 + 10 * MIN + 5 * SEC, 12),         # same ring_ms, origin within tolerance: skipped
        R(20 * MIN, U0 + 20 * MIN, 13),                   # joins (compared with 11, the last kept)
        R(20 * MIN, U0 + 20 * MIN + 31 * MIN, 14),        # same ring_ms but origin 31 min off: (i) before (ii)
        R(20 * MIN, U0 + 20 * MIN + 32 * MIN, 15),        # same ring_ms as 14, origin 1 min off: skipped
        R(30 * MIN, U0 + 30 * MIN + 31 * MIN, 16),        # joins segment 1
    ]
    table = clock.build_segments(anchors)
    assert shape(table) == [("R", [10, 11, 13]), ("R", [14, 16])]
    assert dict(table.placed) == {
        ("R", 10): ("kept", 0), ("R", 11): ("kept", 0), ("R", 12): ("skipped", 0), ("R", 13): ("kept", 0),
        ("R", 14): ("kept", 1), ("R", 15): ("skipped", 1), ("R", 16): ("kept", 1),
    }
    s0, s1 = table.segments
    assert (s0.lo, s0.hi, s0.first_unix, s0.last_unix) == (0, 20 * MIN, U0, U0 + 20 * MIN)
    assert (s1.lo, s1.hi, s1.first_unix, s1.last_unix) == (20 * MIN, 30 * MIN, U0 + 51 * MIN, U0 + 61 * MIN)


def test_sort_ties_by_unix_then_ring_ms_then_id_whatever_the_input_order():
    # three anchors at one unix_ms: ring_ms decides, then the id; the id decides which of two twins is kept
    anchors = [R(2 * MIN, U0, 5), R(1 * MIN, U0, 9), R(2 * MIN, U0, 3), R(3 * MIN, U0 + MIN, 1)]
    expected = {("R", 9): ("kept", 0), ("R", 3): ("kept", 0), ("R", 5): ("skipped", 0), ("R", 1): ("kept", 0)}
    rng = random.Random(1)
    for _ in range(10):
        rng.shuffle(anchors)
        table = clock.build_segments(anchors)
        assert shape(table) == [("R", [9, 3, 1])]
        assert dict(table.placed) == expected


def test_segments_are_ordered_by_first_unix_then_ring_before_phone_then_id(no_check):
    anchors = [
        P(50 * HOUR, U0 + 5 * HOUR, 1),                   # phone segment starting at the same instant as R 7
        R(0, U0 + 5 * HOUR, 7),
        R(9 * HOUR, U0, 8),                               # the earliest
    ]
    table = clock.build_segments(anchors)
    assert shape(table) == [("R", [8]), ("R", [7]), ("P", [1])]
    assert table.placed[("P", 1)] == ("kept", 2)


def test_anchors_before_2025_are_left_out():
    limit = clock.MIN_ANCHOR_UNIX_MS
    table = clock.build_segments([R(0, limit - 1, 1), R(5, limit, 2), P(0, limit - 1, 3), P(HOUR, 1_000, 4)])
    assert shape(table) == [("R", [2])]
    assert dict(table.placed) == {("R", 2): ("kept", 0)}


def test_build_segments_refuses_a_bad_kind_and_a_repeated_key():
    with pytest.raises(ValueError, match="kind"):
        clock.build_segments([Anchor("X", 0, U0, 1)])
    with pytest.raises(ValueError, match="twice"):
        clock.build_segments([R(0, U0, 1), R(5, U0 + 5, 1)])
    clock.build_segments([R(0, U0, 1), P(0, U0 + 9 * HOUR, 1)])     # the key is (kind, id)
    assert clock.build_segments([]) == clock.Table((), {})


# --- Segments: phone anchors -------------------------------------------------------------------------

@pytest.mark.parametrize("ring_ms, offset, absorbed", [
    (30 * MIN, -60_000, True), (30 * MIN, -60_001, False),          # between the anchors
    (30 * MIN, 7_200_000, True), (30 * MIN, 7_200_001, False),
    (3 * HOUR, -60_000, True), (3 * HOUR, 7_200_001, False),        # above the segment: its extension is used
    (30 * MIN, 0, True),
])
def test_absorption_of_a_phone_anchor(ring_ms, offset, absorbed):
    ring = [R(0, U0, 1), R(HOUR, U0 + HOUR, 2)]
    table = clock.build_segments(ring + [P(ring_ms, U0 + ring_ms + offset, 7)])
    if absorbed:
        assert table.placed[("P", 7)] == ("absorbed", -1)
        assert shape(table) == [("R", [1, 2])]
    else:
        assert table.placed[("P", 7)][0] == "kept"
        assert ("P", [7]) in shape(table)


def test_a_phone_anchor_is_tested_against_every_ring_segment():
    ring = [R(0, U0, 1), R(HOUR, U0 + HOUR, 2), R(0, U0 + 50 * HOUR, 3)]
    # 49 h late against the first boot, on time against the second
    table = clock.build_segments(ring + [P(2 * HOUR, U0 + 52 * HOUR, 7)])
    assert table.placed[("P", 7)] == ("absorbed", -1)
    assert shape(table) == [("R", [1, 2]), ("R", [3])]


def test_phone_anchors_group_by_rule_1_into_phone_segments():
    phone = [P(HOUR, U0 + HOUR, 1), P(2 * HOUR, U0 + 2 * HOUR + 20 * MIN, 2), P(2 * HOUR, U0 + 2 * HOUR + 21 * MIN, 3),
             P(3 * HOUR, U0 + 3 * HOUR + 51 * MIN, 4), P(30 * MIN, U0 + 80 * HOUR, 5)]
    table = clock.build_segments(phone)
    assert shape(table) == [("P", [1, 2]), ("P", [4]), ("P", [5])]
    assert table.placed[("P", 3)] == ("skipped", 0)


def test_a_phone_only_segment_and_its_conversion():
    table = clock.build_segments([P(HOUR, U0 + HOUR, 1), P(3 * HOUR, U0 + 3 * HOUR + 10 * MIN, 2)])
    (seg,) = table.segments
    assert (seg.kind, seg.lo, seg.hi, seg.first_unix, seg.last_unix) == (
        "P", HOUR, 3 * HOUR, U0 + HOUR, U0 + 3 * HOUR + 10 * MIN)
    assert clock.convert(seg, 20 * MIN) == U0 + 20 * MIN                     # before: back from the first
    assert clock.convert(seg, HOUR) == U0 + HOUR                             # on an anchor
    assert clock.convert(seg, HOUR + 1) == U0 + HOUR + 10 * MIN + 1          # between: back from the next, no
    assert clock.convert(seg, 2 * HOUR) == U0 + 2 * HOUR + 10 * MIN          # interpolation
    assert clock.convert(seg, 3 * HOUR) == U0 + 3 * HOUR + 10 * MIN
    assert clock.convert(seg, 4 * HOUR) == U0 + 4 * HOUR + 10 * MIN          # after: on from the last
    dated = clock.date_record(table, 2 * HOUR, U0 + 9 * HOUR, None)
    assert dated == Dated(U0 + 2 * HOUR + 10 * MIN, 0, True, False)          # approximate


# --- Conversion --------------------------------------------------------------------------------------

def test_ring_segment_interpolation_and_both_extensions_use_floor_division():
    table = clock.build_segments([R(1_000, U0, 1), R(1_007, U0 + 10, 2), R(2_007, U0 + 1_010, 3)])
    (seg,) = table.segments
    assert clock.convert(seg, 1_000) == U0
    assert clock.convert(seg, 1_001) == U0 + 1          # 10 / 7 = 1.43
    assert clock.convert(seg, 1_002) == U0 + 2          # 20 / 7 = 2.86: floor, not the nearest
    assert clock.convert(seg, 1_006) == U0 + 8          # 60 / 7 = 8.57
    assert clock.convert(seg, 1_007) == U0 + 10
    assert clock.convert(seg, 1_507) == U0 + 510        # the second pair runs at one ms per ms
    assert clock.convert(seg, 2_007) == U0 + 1_010
    assert clock.convert(seg, 0) == U0 - 1_000          # below lo: one ms per ms from the first anchor
    assert clock.convert(seg, 999) == U0 - 1
    assert clock.convert(seg, 2_008) == U0 + 1_011      # above hi: from the last anchor
    assert clock.convert(seg, 9_007) == U0 + 8_010


def test_interpolation_absorbs_drift():
    table = clock.build_segments([R(0, U0, 1), R(10 * HOUR, U0 + 10 * HOUR + 36 * SEC, 2)])
    (seg,) = table.segments
    assert clock.convert(seg, 5 * HOUR) == U0 + 5 * HOUR + 18 * SEC
    assert clock.convert(seg, 1) == U0 + 1              # 1.001 floored
    assert clock.convert(seg, 999) == U0 + 999          # 999.999 floored
    assert clock.convert(seg, 1_000) == U0 + 1_001


def test_a_single_anchor_segment_converts_at_one_ms_per_ms():
    (seg,) = clock.build_segments([R(500, U0, 1)]).segments
    assert [clock.convert(seg, r) for r in (0, 500, 900)] == [U0 - 500, U0, U0 + 400]


# --- Dating: the three rules ---------------------------------------------------------------------------

def two_boots():
    """S0: counter 0..1 h from U0. S1: counter 10 min..2 h, ten hours later."""
    return clock.build_segments([R(0, U0, 1), R(HOUR, U0 + HOUR, 2),
                                 R(10 * MIN, U0 + 10 * HOUR, 3), R(2 * HOUR, U0 + 11 * HOUR + 50 * MIN, 4)])


def test_rule_1_a_record_is_dated_at_most_ten_minutes_after_it_was_seen():
    table = two_boots()
    t = U0 + 30 * MIN
    assert clock.date_record(table, 30 * MIN, t - 600_000, None) == Dated(t, 0, False, False)
    assert clock.date_record(table, 30 * MIN, t - 600_001, None) is None
    # the later boot at its own bound
    t1 = U0 + 10 * HOUR + 20 * MIN
    assert clock.date_record(table, 30 * MIN, t1 - 600_000, None) == Dated(t1, 1, False, True)
    assert clock.date_record(table, 30 * MIN, t1 - 600_001, None) == Dated(t, 0, False, False)


def test_rule_2_above_hi_a_segment_reaches_thirty_minutes_into_the_next():
    table = two_boots()
    edge = 10 * HOUR + 30 * MIN                    # S0 converts it to N.first_unix + 1,800,000
    seen = U0 + edge                                # S1 would date it 9 h 50 min later: rule 1 excludes S1
    assert clock.date_record(table, edge - 1, seen, None) == Dated(U0 + edge - 1, 0, False, False)
    assert clock.date_record(table, edge, seen, None) is None
    # the last segment has no next: no upper bound
    assert clock.date_record(table, 500 * HOUR, U0 + 600 * HOUR, None) == Dated(
        U0 + 9 * HOUR + 50 * MIN + 500 * HOUR, 1, False, False)


def test_rule_3_below_lo_a_segment_reaches_thirty_minutes_into_the_previous():
    # S1's counter is far above S0's: lo = 20 h at U0 + 10 h
    table = clock.build_segments([R(0, U0, 1), R(HOUR, U0 + HOUR, 2),
                                  R(20 * HOUR, U0 + 10 * HOUR, 3), R(21 * HOUR, U0 + 11 * HOUR, 4)])
    assert shape(table) == [("R", [1, 2]), ("R", [3, 4])]
    edge = 10 * HOUR + 30 * MIN                    # S1 converts it to V.last_unix - 1,800,000
    seen = U0 + 100 * HOUR
    run = frozenset({3, 4})
    assert clock.date_record(table, edge + 1, seen, run) == Dated(U0 + 30 * MIN + 1, 1, False, False)
    # at the bound S1 is out; S0 is out by rule 2 at its own bound (U0 + 10 h 30 min): undated
    assert clock.date_record(table, edge, seen, run) is None
    assert clock.date_record(table, edge - 1, seen, run) == Dated(U0 + edge - 1, 0, False, False)
    # the first segment has no previous: no lower bound
    (only,) = clock.build_segments([R(20 * HOUR, U0 + 100 * HOUR, 3)]).segments
    assert clock.date_record(clock.Table((only,), {}), 0, seen + DAY, None).unix_ms == U0 + 80 * HOUR


def test_latest_candidate_wins_and_the_ambiguous_flag():
    table = two_boots()
    late = U0 + 50 * HOUR
    # both boots cover ring_ms 30 min: the later one wins and the record is counted
    assert clock.date_record(table, 30 * MIN, late, None) == Dated(U0 + 10 * HOUR + 20 * MIN, 1, False, True)
    # seen before the second boot: one candidate, not counted
    assert clock.date_record(table, 30 * MIN, U0 + 2 * HOUR, None) == Dated(U0 + 30 * MIN, 0, False, False)
    # an empty run is no binding
    assert clock.date_record(table, 30 * MIN, late, frozenset()) == Dated(U0 + 10 * HOUR + 20 * MIN, 1, False, True)


def test_a_phone_candidate_does_not_make_a_record_ambiguous():
    table = clock.build_segments([R(0, U0, 1), R(HOUR, U0 + HOUR, 2), P(HOUR, U0 + 40 * HOUR, 9)])
    assert shape(table) == [("R", [1, 2]), ("P", [9])]
    dated = clock.date_record(table, 30 * MIN, U0 + 90 * HOUR, None)
    assert dated == Dated(U0 + 39 * HOUR + 30 * MIN, 1, True, False)


def test_undated():
    assert clock.date_record(clock.build_segments([]), 5, U0, None) is None
    assert clock.date_record(clock.build_segments([]), 5, U0, frozenset({1})) is None
    table = two_boots()
    assert clock.date_record(table, 30 * MIN, U0, None) is None                 # seen before it happened
    assert clock.date_record(table, 30 * MIN, U0, frozenset({1, 2})) is None    # bound, and the fallback fails too


def test_a_phone_dated_record_is_redated_when_a_ring_anchor_arrives():
    phone = [P(HOUR, U0 + HOUR + 5 * MIN, 1)]
    before = clock.date_record(clock.build_segments(phone), 30 * MIN, U0 + 2 * HOUR, None)
    assert before == Dated(U0 + 35 * MIN, 0, True, False)
    table = clock.build_segments(phone + [R(50 * MIN, U0 + 50 * MIN, 7)])
    assert table.placed[("P", 1)] == ("absorbed", -1)
    assert clock.date_record(table, 30 * MIN, U0 + 2 * HOUR, None) == Dated(U0 + 30 * MIN, 0, False, False)


# --- Runs and binding ----------------------------------------------------------------------------------

def rows(*items):
    """(ring_ms, is R anchor) in seq order; record ids are 100 + position."""
    return [BatchRow(seq, ring_ms, 100 + seq, anchor) for seq, (ring_ms, anchor) in enumerate(items)]


def test_continuity_at_exactly_one_hour_and_just_over():
    assert clock.bind_batch(rows((0, True), (HOUR, True))) == {100: frozenset({100, 101}), 101: frozenset({100, 101})}
    assert clock.bind_batch(rows((0, True), (HOUR + 1, True))) == {100: frozenset({100}), 101: frozenset({101})}
    # a plain row and an anchor
    assert clock.bind_batch(rows((0, False), (HOUR, True))) == {100: frozenset({101}), 101: frozenset({101})}
    assert clock.bind_batch(rows((0, False), (HOUR + 1, True))) == {100: None, 101: frozenset({101})}
    assert clock.bind_batch(rows((0, True), (HOUR, False))) == {100: frozenset({100}), 101: frozenset({100})}
    assert clock.bind_batch(rows((0, True), (HOUR + 1, False))) == {100: frozenset({100}), 101: None}


@pytest.mark.parametrize("between, one_run", [
    (10 * MIN - 60_000, True),         # exactly 60 s below the earlier anchor: allowed
    (10 * MIN - 60_001, False),        # a low row breaks the run
    (20 * MIN + 60_000, True),         # exactly 60 s above the later anchor: allowed
    (20 * MIN + 60_001, False),        # a high row breaks it
])
def test_a_run_is_broken_by_a_row_outside_the_two_ends(between, one_run):
    bound = clock.bind_batch(rows((10 * MIN, True), (15 * MIN, False), (between, False), (20 * MIN, True)))
    both = frozenset({100, 103})
    if one_run:
        assert bound[100] == bound[103] == both
    else:
        assert (bound[100], bound[103]) == (frozenset({100}), frozenset({103}))


def test_a_run_is_broken_by_a_restart():
    # the counter starts again: the second boot's anchor is below the first boot's
    batch = rows((5 * HOUR, True), (5 * HOUR + MIN, False), (2 * SEC, False), (10 * MIN, True), (11 * MIN, False))
    assert clock.bind_batch(batch) == {
        100: frozenset({100}), 101: frozenset({100}),
        102: frozenset({103}), 103: frozenset({103}), 104: frozenset({103}),
    }


def test_two_runs_inside_one_boot():
    # more than an hour without an anchor: the same boot delivers two runs, and a row in the middle is unbound
    batch = rows((0, True), (10 * MIN, True), (20 * MIN, False), (71 * MIN, False), (125 * MIN, False),
                 (132 * MIN, True), (142 * MIN, True))
    first, second = frozenset({100, 101}), frozenset({105, 106})
    assert clock.bind_batch(batch) == {100: first, 101: first, 102: first, 103: None, 104: second,
                                       105: second, 106: second}


def test_binding_to_the_nearer_anchor_and_forward_on_a_tie():
    def middle(ring_ms):
        # anchors 61 minutes apart are two runs, so the choice shows
        return clock.bind_batch(rows((0, True), (ring_ms, False), (61 * MIN, True)))[101]
    back, forward = frozenset({100}), frozenset({102})
    assert middle(30 * MIN) == back
    assert middle(30 * MIN + 30 * SEC) == forward          # the tie
    assert middle(30 * MIN + 30 * SEC - 1) == back
    assert middle(31 * MIN) == forward


def test_binding_only_to_an_anchor_the_row_is_continuous_with():
    # the nearer anchor does not qualify (a row in between is far below the record): the other one is taken
    batch = rows((0, True), (40 * MIN, False), (38 * MIN, False), (65 * MIN, True))
    bound = clock.bind_batch(batch)
    assert bound[100] == frozenset({100}) and bound[103] == frozenset({103})       # 65 minutes apart: two runs
    assert bound[101] == frozenset({100})      # forward is nearer, but the row at 38 min is over 60 s below it
    assert bound[102] == frozenset({103})      # back is out: the row at 40 min is over 60 s above it


def test_rows_before_the_first_and_after_the_last_anchor():
    batch = rows((0, False), (59 * MIN, False), (60 * MIN, True), (61 * MIN, False), (121 * MIN, False))
    run = frozenset({102})
    assert clock.bind_batch(batch) == {100: run, 101: run, 102: run, 103: run, 104: None}
    assert clock.bind_batch(rows((0, False), (5, False))) == {100: None, 101: None}
    assert clock.bind_batch([]) == {}


def test_binding_uses_only_the_rows_the_batch_inserted():
    """A batch that lacks rows another batch already stored: the anchor that bound a row is not among its rows."""
    stream = [(0, True), (5 * MIN, False), (10 * MIN, True), (15 * MIN, False), (20 * MIN, True), (25 * MIN, False)]
    full = clock.bind_batch(rows(*stream))
    assert full[105] == full[103] == frozenset({100, 102, 104})
    # another device stored the anchors first: this batch inserted only the plain rows, so they are unbound
    lacking = [r for r in rows(*stream) if not r.r_anchor]
    assert clock.bind_batch(lacking) == {101: None, 103: None, 105: None}
    # it inserted the first anchor only: the run is that anchor, and it reaches the rows continuous with it
    partial = [r for r in rows(*stream) if r.record_id not in (102, 104)]
    assert clock.bind_batch(partial) == {100: frozenset({100}), 101: frozenset({100}), 103: frozenset({100}),
                                         105: frozenset({100})}


def test_bind_batch_refuses_rows_out_of_seq_order_or_a_repeated_id():
    with pytest.raises(ValueError, match="seq"):
        clock.bind_batch([BatchRow(2, 0, 1, False), BatchRow(1, 5, 2, False)])
    with pytest.raises(ValueError, match="seq"):
        clock.bind_batch([BatchRow(1, 0, 1, False), BatchRow(1, 5, 2, False)])
    with pytest.raises(ValueError, match="twice"):
        clock.bind_batch([BatchRow(1, 0, 1, False), BatchRow(2, 5, 1, False)])


def test_bind_batch_is_linear():
    """8,192 rows is a batch's limit; a quadratic walk over a batch with one anchor would take minutes."""
    n = 200_000
    batch = [BatchRow(k, k, k, k == 0) for k in range(n)]
    bound = clock.bind_batch(batch)
    assert bound[n - 1] == frozenset({0}) and len(bound) == n


def naive_bind(batch):
    """The definitions of C3-E1 read literally, quadratic: the oracle for `bind_batch`."""
    def continuous(p, q):
        if not 0 <= batch[q].ring_ms - batch[p].ring_ms <= 3_600_000:
            return False
        return all(batch[p].ring_ms - 60_000 <= batch[k].ring_ms <= batch[q].ring_ms + 60_000
                   for k in range(p + 1, q))
    anchors = [k for k, row in enumerate(batch) if row.r_anchor]
    run_of, runs = {}, []
    for n, k in enumerate(anchors):
        if n and continuous(anchors[n - 1], k):
            runs[-1].add(batch[k].record_id)
        else:
            runs.append({batch[k].record_id})
        run_of[k] = runs[-1]
    out = {}
    for k, row in enumerate(batch):
        if row.r_anchor:
            out[row.record_id] = frozenset(run_of[k])
            continue
        after = next((a for a in anchors if a > k), None)
        before = next((a for a in reversed(anchors) if a < k), None)
        f_ok = after is not None and continuous(k, after)
        b_ok = before is not None and continuous(before, k)
        if f_ok and b_ok:
            pick = after if batch[after].ring_ms - row.ring_ms <= row.ring_ms - batch[before].ring_ms else before
        else:
            pick = after if f_ok else before if b_ok else None
        out[row.record_id] = None if pick is None else frozenset(run_of[pick])
    return out


def test_bind_batch_equals_the_literal_definition_on_random_batches():
    rng = random.Random(42)
    bound_rows = unbound_rows = multi_runs = 0
    for _ in range(1_500):
        batch, r = [], rng.randint(0, HOUR)
        for seq in range(rng.randint(0, 30)):
            r = rng.choice([
                r + rng.choice([0, 1_000, 59_999, 60_000, 60_001, 5 * MIN, HOUR - 1, HOUR, HOUR + 1]),
                r - rng.choice([1, 60_000, 60_001, 2 * HOUR]),
                rng.randint(0, 100_000),
            ])
            batch.append(BatchRow(seq, r, 100 + seq, rng.random() < 0.3))
        got = clock.bind_batch(batch)
        assert got == naive_bind(batch), batch
        bound_rows += sum(v is not None for v in got.values())
        unbound_rows += sum(v is None for v in got.values())
        multi_runs += len({v for v in got.values() if v is not None}) > 1
    assert bound_rows > 5_000 and unbound_rows > 5_000 and multi_runs > 500


# --- Bound records -------------------------------------------------------------------------------------

def test_bound_ambiguity_missing_ids_and_the_fallback():
    """Amendment 14 E-1, the rules stated for H15."""
    table = clock.build_segments([R(0, U0, 1), R(10 * HOUR, U0 + 10 * HOUR, 2),
                                  R(5 * HOUR, U0 + 35 * HOUR, 3), R(12 * HOUR, U0 + 42 * HOUR, 4)])
    assert shape(table) == [("R", [1, 2]), ("R", [3, 4])]
    late = U0 + 60 * HOUR
    in_first, in_second = U0 + 7 * HOUR, U0 + 37 * HOUR
    # two candidates inside its run: the later one, and not counted
    assert clock.date_record(table, 7 * HOUR, late, frozenset({2, 3})) == Dated(in_second, 1, False, False)
    # unbound with the same two candidates: counted
    assert clock.date_record(table, 7 * HOUR, late, None) == Dated(in_second, 1, False, True)
    # bound to the first boot only: it keeps its boot although the later segment would win
    assert clock.date_record(table, 7 * HOUR, late, frozenset({1})) == Dated(in_first, 0, False, False)
    # bound to the second boot, which is ahead of the seen time: falls back to all segments (one candidate)
    assert clock.date_record(table, 7 * HOUR, U0 + 8 * HOUR, frozenset({3})) == Dated(in_first, 0, False, False)
    # an id with no entry in placed is ignored; when none remains the record is dated as unbound
    assert clock.date_record(table, 7 * HOUR, late, frozenset({99})) == Dated(in_second, 1, False, True)
    assert clock.date_record(table, 7 * HOUR, late, frozenset({99, 2})) == Dated(in_first, 0, False, False)
    # a phone anchor's id is not a run id: ("P", id) is never looked up
    with_phone = clock.build_segments([R(0, U0, 1), P(0, U0 + 90 * HOUR, 5)])
    assert clock.date_record(with_phone, HOUR, U0 + 200 * HOUR, frozenset({5})) == Dated(
        U0 + 91 * HOUR, 1, True, False)


def test_a_bound_record_that_falls_back_can_be_ambiguous():
    # three boots; the record is bound to the third, whose clock is ahead of the seen time
    table = clock.build_segments([R(0, U0, 1), R(0, U0 + 20 * HOUR, 2), R(0, U0 + 40 * HOUR, 3)])
    dated = clock.date_record(table, 2 * HOUR, U0 + 30 * HOUR, frozenset({3}))
    assert dated == Dated(U0 + 22 * HOUR, 1, False, True)


def test_a_skipped_anchor_names_its_segment():
    table = clock.build_segments([R(0, U0, 1), R(0, U0 + 5 * SEC, 2), R(0, U0 + 40 * HOUR, 3)])
    assert table.placed[("R", 2)] == ("skipped", 0)
    assert clock.date_record(table, HOUR, U0 + 90 * HOUR, frozenset({2})) == Dated(U0 + HOUR, 0, False, False)


# --- Scenarios: one boot after another, and a ring clock that was wrong ----------------------------------

def stream(length, base, first_id=0, error=lambda r: 0):
    """One boot: a 0x85-like anchor every 10 minutes carrying base + ring_ms + error(ring_ms), and a plain record
    90 s after every 5-minute step. Rows are (record id, ring_ms, anchor unix or None, true unix)."""
    out, rid = [], first_id
    for r in range(0, length + 1, 5 * MIN):
        if r % (10 * MIN) == 0:
            out.append((rid, r, base + r + error(r), base + r))
            rid += 1
        out.append((rid, r + 90 * SEC, None, base + r + 90 * SEC))
        rid += 1
    return out


def cut(rows_, lo, hi):
    return [x for x in rows_ if lo <= x[1] < hi]


def decode(batches, bind=True):
    """batches: [(rows, seen)] -> ({record id: Dated or None}, {record id: true unix}, the table)."""
    table = clock.build_segments(R(ring, au, rid) for batch, _ in batches for rid, ring, au, _ in batch
                                 if au is not None)
    dates, truth = {}, {}
    for batch, seen in batches:
        bound = clock.bind_batch([BatchRow(seq, ring, rid, au is not None)
                                  for seq, (rid, ring, au, _) in enumerate(batch)])
        for rid, ring, au, true in batch:
            dates[rid] = clock.date_record(table, ring, seen, bound[rid] if bind else None)
            truth[rid] = true
    return dates, truth, table


def errors(dates, truth):
    """{signed error in ms: how many records}, None for undated."""
    out = {}
    for rid, d in dates.items():
        e = None if d is None else d.unix_ms - truth[rid]
        out[e] = out.get(e, 0) + 1
    return out


def test_a_late_upload_across_a_reboot_keeps_each_bound_record_in_its_boot():
    """Boot A runs two days, boot B three; everything is uploaded on day six in three-hour batches. Unbound, A's
    records are candidates in B and dated there; bound to A's anchors they keep A's clock."""
    a = stream(2 * DAY, U0)
    b = stream(3 * DAY, U0 + 2 * DAY + 2 * HOUR, first_id=10_000)
    late = U0 + 6 * DAY
    batches = [(cut(a, lo, lo + 3 * HOUR), late) for lo in range(0, 2 * DAY + HOUR, 3 * HOUR)]
    batches += [(cut(b, lo, lo + 3 * HOUR), late) for lo in range(0, 3 * DAY + HOUR, 3 * HOUR)]
    dates, truth, table = decode(batches)
    assert len(table.segments) == 2
    assert errors(dates, truth) == {0: len(a) + len(b)}
    assert not any(d.ambiguous for d in dates.values())
    # control: the same records without binding
    unbound, _, _ = decode(batches, bind=False)
    wrong = errors(unbound, truth)
    assert wrong == {0: len(b), 2 * DAY + 2 * HOUR: len(a)}
    assert all(unbound[rid].ambiguous for rid, _, _, _ in a)


def wrong_clock_batches(error, second_batch_hours):
    """Two days of one boot. The ring's clock is off by `error` from 24 h to 27 h. Three prompt batches; the
    second starts at 24 h and holds `second_batch_hours` hours."""
    s = stream(2 * DAY, U0, error=lambda r: error if DAY <= r < DAY + 3 * HOUR else 0)
    split = DAY + second_batch_hours * HOUR
    return s, [(cut(s, 0, DAY), U0 + DAY + 2 * MIN), (cut(s, DAY, split), U0 + split + 2 * MIN),
               (cut(s, split, 3 * DAY), U0 + 2 * DAY + 2 * MIN)]


def test_ring_clock_one_day_behind_in_a_batch_that_also_carries_right_anchors():
    """Amendment 14 E-1, first test line: one run touching two segments chooses among them."""
    s, batches = wrong_clock_batches(-DAY, 4)
    dates, truth, table = decode(batches)
    assert len(s) == 866
    assert errors(dates, truth) == {0: 866}
    # the run of the second batch holds anchors of the wrong segment and of the right one after it
    bound = clock.bind_batch([BatchRow(q, ring, rid, au is not None)
                              for q, (rid, ring, au, _) in enumerate(batches[1][0])])
    runs = {v for v in bound.values()}
    assert len(runs) == 1
    touched = {table.placed[("R", a)][1] for a in next(iter(runs))}
    last_anchor = [rid for rid, _, au, _ in batches[1][0] if au is not None][-1]
    right = table.placed[("R", last_anchor)][1]                   # written after the correction
    assert len(touched) > 1 and max(touched) == right


def test_ring_clock_one_day_behind_in_a_batch_of_wrong_anchors_only_is_the_known_limit():
    """KNOWN LIMIT (amendment 14 E-1, second test line): the wrong segment passes rule 1, nothing falls back, and
    the batch's bound records are dated one day early for good. This test pins the limit; it is not a wish."""
    s, batches = wrong_clock_batches(-DAY, 3)
    dates, truth, _ = decode(batches)
    in_batch = {rid for rid, _, _, _ in batches[1][0]}
    assert len(in_batch) == 54
    early = {rid for rid, d in dates.items() if d is not None and d.unix_ms - truth[rid] == -DAY}
    assert early == in_batch
    assert errors(dates, truth) == {0: 866 - 54, -DAY: 54}
    assert not any(d.ambiguous for d in dates.values())


@pytest.mark.parametrize("second_batch_hours", [3, 4])
def test_ring_clock_one_day_ahead_for_three_hours(second_batch_hours):
    """A run whose segment is ahead of the seen time falls back to all segments: every record at its true time."""
    _, batches = wrong_clock_batches(DAY, second_batch_hours)
    dates, truth, table = decode(batches)
    assert len(table.segments) > 1
    assert errors(dates, truth) == {0: 866}


@pytest.mark.parametrize("minutes, wrong, undated", [
    (11, 59, 0), (20, 59, 0), (29, 61, 1), (40, 47, 0), (60, 41, 5), (180, 5, 0), (1440, 0, 0),
])
def test_ring_clock_ahead_by_minutes_is_a_known_limit(minutes, wrong, undated):
    """KNOWN LIMIT (amendment 15 E-1): ahead by a day is caught; ahead by 11 minutes to 3 hours is not. The
    counts are the amendment's, of 866 records; "wrong" is more than a minute from the truth."""
    _, batches = wrong_clock_batches(minutes * MIN, 3)
    dates, truth, _ = decode(batches)
    assert len(dates) == 866
    assert sum(1 for rid, d in dates.items() if d is not None and abs(d.unix_ms - truth[rid]) > MIN) == wrong
    assert sum(1 for d in dates.values() if d is None) == undated


# --- ring_ms_range ---------------------------------------------------------------------------------------

def test_ring_ms_range_of_a_ring_segment_is_exact():
    (seg,) = clock.build_segments([R(1_000, U0, 1), R(1_007, U0 + 10, 2), R(2_007, U0 + 1_010, 3)]).segments
    # conversions of 1000..1007: +0 +1 +2 +4 +5 +7 +8 +10
    assert clock.ring_ms_range(seg, U0 + 2, U0 + 5) == (1_002, 1_004)
    assert clock.ring_ms_range(seg, U0 + 3, U0 + 3) == (1_003, 1_002)        # no ring_ms converts to +3: empty
    assert clock.ring_ms_range(seg, U0 + 3, U0 + 4) == (1_003, 1_003)
    assert clock.ring_ms_range(seg, U0 - 500, U0) == (500, 1_000)            # below lo
    assert clock.ring_ms_range(seg, U0 + 1_010, U0 + 3_010) == (2_007, 4_007)  # above hi
    assert clock.ring_ms_range(seg, U0 - 5, U0 + 2_000) == (995, 2_997)
    assert clock.ring_ms_range(seg, U0 + 10, U0 + 9) == (1_007, 1_006)       # an empty window


def test_ring_ms_range_where_the_ring_clock_stood_still():
    # two anchors with the same unix_ms: every ring_ms between them converts to that instant
    (seg,) = clock.build_segments([R(0, U0, 1), R(500, U0, 2), R(1_500, U0 + 1_000, 3)]).segments
    assert clock.ring_ms_range(seg, U0, U0) == (0, 500)
    assert clock.ring_ms_range(seg, U0 - 1, U0 - 1) == (-1, -1)
    assert clock.ring_ms_range(seg, U0 + 1, U0 + 1) == (501, 501)


def test_ring_ms_range_of_a_phone_segment_is_the_hull():
    # the second anchor's origin is 10 minutes later, so the conversion steps up by 10 minutes after ring 1 h
    (seg,) = clock.build_segments([P(HOUR, U0 + HOUR, 1), P(3 * HOUR, U0 + 3 * HOUR + 10 * MIN, 2)]).segments
    assert clock.ring_ms_range(seg, U0, U0 + HOUR) == (0, HOUR)
    assert clock.ring_ms_range(seg, U0 + HOUR + 1, U0 + HOUR + 10 * MIN) == (0, -1)      # the step: nothing
    assert clock.ring_ms_range(seg, U0 + HOUR + 10 * MIN + 1, U0 + 5 * HOUR) == (HOUR + 1, 5 * HOUR - 10 * MIN)
    # a step back: the second anchor's origin is 10 minutes earlier, so some instants have two ring_ms
    (back,) = clock.build_segments([P(HOUR, U0 + HOUR, 1), P(3 * HOUR, U0 + 3 * HOUR - 10 * MIN, 2)]).segments
    lo, hi = clock.ring_ms_range(back, U0 + HOUR - MIN, U0 + HOUR - MIN)
    assert (lo, hi) == (HOUR - MIN, HOUR + 9 * MIN)
    assert clock.convert(back, lo) == clock.convert(back, hi) == U0 + HOUR - MIN


def test_ring_ms_range_holds_every_ring_ms_that_converts_into_the_window():
    rng = random.Random(7)
    checked = empty = 0
    for _ in range(300):
        kind = rng.choice("RP")
        anchors, r, origin = [], rng.randint(0, 50), U0
        for k in range(rng.randint(1, 5)):
            r += rng.randint(1, 40)
            origin += rng.randint(-20, 20) if kind == "P" else 0
            unix = origin + r if kind == "P" else (anchors[-1].unix_ms + rng.randint(0, 60) if anchors else U0 + r)
            anchors.append(Anchor(kind, r, unix, k))
        seg = clock.Segment(kind, tuple(anchors), anchors[0].ring_ms, anchors[-1].ring_ms,
                            anchors[0].unix_ms, anchors[-1].unix_ms)
        span = range(anchors[0].ring_ms - 200, anchors[-1].ring_ms + 200)
        for _ in range(20):
            lo_u = rng.randint(seg.first_unix - 100, seg.last_unix + 100)
            hi_u = lo_u + rng.randint(0, 40)
            inside = [x for x in span if lo_u <= clock.convert(seg, x) <= hi_u]
            lo, hi = clock.ring_ms_range(seg, lo_u, hi_u)
            checked += 1
            if not inside:
                empty += 1
                if kind == "R":
                    assert lo > hi
                continue
            if kind == "R":
                assert (lo, hi) == (inside[0], inside[-1])
            else:
                assert (lo, hi) == (inside[0], inside[-1])      # the hull is tight
    assert checked == 6_000 and 20 < empty < 3_000


# --- diff ------------------------------------------------------------------------------------------------

BOOT_A = [R(0, U0, 1), R(HOUR, U0 + HOUR, 2), R(2 * HOUR, U0 + 2 * HOUR, 3)]
BOOT_B = [R(0, U0 + 50 * HOUR, 11), R(HOUR, U0 + 51 * HOUR, 12)]


def diff_of(old, new):
    return clock.diff(clock.build_segments(old), clock.build_segments(new))


def test_diff_same():
    assert diff_of([], []) == Change("same", (), ())
    assert diff_of(BOOT_A + BOOT_B, BOOT_B + BOOT_A) == Change("same", (), ())


def test_diff_added_skipped_and_absorbed_anchors_change_nothing():
    skipped = R(2 * HOUR, U0 + 2 * HOUR + SEC, 4)             # same ring_ms as the last kept anchor, sorts after it
    absorbed = P(90 * MIN, U0 + 91 * MIN, 5)
    new = clock.build_segments(BOOT_A + [skipped, absorbed])
    assert new.placed[("R", 4)] == ("skipped", 0) and new.placed[("P", 5)] == ("absorbed", -1)
    assert clock.diff(clock.build_segments(BOOT_A), new) == Change("same", (), ())


def test_diff_full_when_an_old_anchor_is_gone():
    assert diff_of(BOOT_A, BOOT_A[:2]) == Change("full", (), ())
    assert diff_of(BOOT_A, []) == Change("full", (), ())


def test_diff_full_when_the_number_of_segments_differs():
    assert diff_of([], BOOT_A) == Change("full", (), ())
    assert diff_of(BOOT_A, BOOT_A + BOOT_B) == Change("full", (), ())


def test_diff_full_when_a_segment_has_another_first_anchor_or_kind():
    # an earlier anchor of the same boot arrives: the segment's first anchor changes
    assert diff_of(BOOT_A[1:], BOOT_A) == Change("full", (), ())
    # a new boot sorts before the old one: every index shifts and the count differs
    assert diff_of(BOOT_B, BOOT_A + BOOT_B) == Change("full", (), ())
    # same count, but the kinds at index 0 and 1 swap: a phone segment replaced by a ring segment before it
    phone = P(0, U0 + 20 * HOUR, 7)
    old = clock.build_segments([phone, R(0, U0 + 50 * HOUR, 11)])
    new = clock.build_segments([R(0, U0 + 20 * HOUR - 30 * SEC, 8), phone, R(0, U0 + 50 * HOUR, 11)])
    assert shape(old) == [("P", [7]), ("R", [11])] and shape(new) == [("R", [8]), ("R", [11])]
    assert clock.diff(old, new) == Change("full", (), ())


def test_diff_full_when_an_old_anchor_is_placed_differently():
    # kept before; the new anchor sorts first with the same ring_ms, so the old one is now skipped
    old = BOOT_A + [R(3 * HOUR, U0 + 3 * HOUR + SEC, 4)]
    new = old + [R(3 * HOUR, U0 + 3 * HOUR, 5)]
    table = clock.build_segments(new)
    assert table.placed[("R", 4)] == ("skipped", 0) and table.placed[("R", 5)] == ("kept", 0)
    assert diff_of(old, new) == Change("full", (), ())
    # a phone anchor that was a segment of its own is absorbed by a ring anchor that arrives. The segment count
    # stays the same here (a new ring segment appears), so only the placed test can see it
    phone = P(HOUR, U0 + 30 * HOUR, 7)
    old_t = clock.build_segments([R(0, U0, 1), phone])
    new_t = clock.build_segments([R(0, U0, 1), phone, R(2 * HOUR, U0 + 31 * HOUR - 5 * MIN, 9)])
    assert shape(old_t) == [("R", [1]), ("P", [7])] and shape(new_t) == [("R", [1]), ("R", [9])]
    assert old_t.placed[("P", 7)] == ("kept", 1) and new_t.placed[("P", 7)] == ("absorbed", -1)
    assert clock.diff(old_t, new_t) == Change("full", (), ())


def test_diff_full_when_only_the_state_of_an_old_anchor_changes():
    # built by hand: the same segments, and anchor 11 goes from "kept" to "skipped" in the same segment (index 1).
    # An old anchor whose index alone moves: test_ring_clock_gaps.py
    a, b = BOOT_A[0], BOOT_B[0]
    seg_a = clock.Segment("R", (a,), a.ring_ms, a.ring_ms, a.unix_ms, a.unix_ms)
    seg_b = clock.Segment("R", (b,), b.ring_ms, b.ring_ms, b.unix_ms, b.unix_ms)
    old = clock.Table((seg_a, seg_b), {("R", 1): ("kept", 0), ("R", 11): ("kept", 1)})
    assert clock.diff(old, old) == Change("same", (), ())
    changed = clock.Table((seg_a, seg_b), {("R", 1): ("kept", 0), ("R", 11): ("skipped", 1)})
    assert clock.diff(old, changed) == Change("full", (), ())


def test_diff_insert_between_two_old_anchors():
    old = [BOOT_A[0], BOOT_A[2]] + BOOT_B
    assert diff_of(old, BOOT_A + BOOT_B) == Change("local", ((0, 2 * HOUR),), ())
    # two new anchors in one gap: one range, between the nearest OLD neighbours
    extra = R(30 * MIN, U0 + 30 * MIN, 4)
    assert diff_of(old, BOOT_A + BOOT_B + [extra]) == Change("local", ((0, 2 * HOUR),), ())
    # an insert in a segment that is not the last is still an insert; ranges are sorted
    old2 = [BOOT_A[0], BOOT_A[2], BOOT_B[0], R(3 * HOUR, U0 + 53 * HOUR, 13)]
    assert diff_of(old2, old2 + [BOOT_A[1], BOOT_B[1]]) == Change("local", ((0, 2 * HOUR), (0, 3 * HOUR)), ())


def test_diff_append_to_the_last_ring_segment_and_w():
    z1 = R(HOUR + 10 * MIN, U0 + 51 * HOUR + 10 * MIN, 13)
    assert diff_of(BOOT_A + BOOT_B, BOOT_A + BOOT_B + [z1]) == Change("local", (), ((BOOT_B[1], 1_800_000),))
    # W is the sum over the consecutive pairs (A, z1), (z1, z2), (z2, z3), each max(1,800,000, d // 50)
    z2 = R(z1.ring_ms + 30 * HOUR + 49, z1.unix_ms + 30 * HOUR + 49, 14)       # 108,000,049 // 50 = 2,160,000
    z3 = R(z2.ring_ms + 25 * HOUR, z2.unix_ms + 25 * HOUR, 15)                 # 90,000,000 // 50 = 1,800,000
    change = diff_of(BOOT_A + BOOT_B, BOOT_A + BOOT_B + [z3, z1, z2])
    assert change == Change("local", (), ((BOOT_B[1], 1_800_000 + 2_160_000 + 1_800_000),))
    assert isinstance(change.appends[0][1], int)


def test_diff_append_to_a_ring_segment_that_is_not_the_last_is_full():
    late = R(3 * HOUR, U0 + 3 * HOUR, 4)
    assert diff_of(BOOT_A + BOOT_B, BOOT_A + BOOT_B + [late]) == Change("full", (), ())
    # also when an insert and a proper append come with it
    old = [BOOT_A[0], BOOT_A[2]] + BOOT_B
    more = [BOOT_A[1], late, R(2 * HOUR, U0 + 52 * HOUR, 13)]
    assert diff_of(old, old + more) == Change("full", (), ())
    assert diff_of(old, old + [more[0], more[2]]) == Change("local", ((0, 2 * HOUR),), ((BOOT_B[1], 1_800_000),))


def test_diff_phone_segments_after_the_last_ring_segment_do_not_stop_an_append_to_it():
    phone = P(0, U0 + 90 * HOUR, 21)
    old = BOOT_A + BOOT_B + [phone]
    z = R(2 * HOUR, U0 + 52 * HOUR, 13)
    assert shape(clock.build_segments(old + [z]))[-1] == ("P", [21])
    assert diff_of(old, old + [z]) == Change("local", (), ((BOOT_B[1], 1_800_000),))


def test_diff_append_to_the_last_segment_when_it_is_a_phone_segment():
    """Amendment 14 F-2 (H3)."""
    p1, p2 = P(HOUR, U0 + 90 * HOUR, 21), P(4 * HOUR, U0 + 93 * HOUR, 22)
    assert diff_of(BOOT_A + [p1], BOOT_A + [p1, p2]) == Change("local", (), ((p1, 1_800_000),))
    # a ring with phone anchors only
    assert diff_of([p1], [p1, p2]) == Change("local", (), ((p1, 1_800_000),))
    p3 = P(204 * HOUR + 7, U0 + 293 * HOUR + 7, 23)                     # 720,000,007 // 50 = 14,400,000
    assert diff_of([p1], [p1, p3, p2]) == Change("local", (), ((p1, 1_800_000 + 14_400_000),))


def test_diff_append_to_a_phone_segment_that_is_not_the_last_is_full():
    p1, p2 = P(HOUR, U0 + 90 * HOUR, 21), P(4 * HOUR, U0 + 93 * HOUR, 22)
    after = R(0, U0 + 200 * HOUR, 31)                                    # a ring segment after the phone one
    assert shape(clock.build_segments(BOOT_A + [p1, p2, after])) == [("R", [1, 2, 3]), ("P", [21, 22]), ("R", [31])]
    assert diff_of(BOOT_A + [p1, after], BOOT_A + [p1, p2, after]) == Change("full", (), ())
    # two phone segments: only the table's last may be appended to
    q1, q2 = P(0, U0 + 300 * HOUR, 41), P(HOUR, U0 + 301 * HOUR, 42)
    assert diff_of([p1, q1], [p1, p2, q1]) == Change("full", (), ())
    assert diff_of([p1, q1], [p1, q1, q2]) == Change("local", (), ((q1, 1_800_000),))


def test_diff_the_vector_of_amendment_15_two_appends_in_one_diff():
    old = [R(0, U0, 1), R(HOUR, U0 + HOUR, 2), P(2 * HOUR, U0 + 7 * HOUR, 3)]
    new = old + [R(3 * HOUR, U0 + 3 * HOUR + 4 * SEC, 4), P(4 * HOUR, U0 + 9 * HOUR, 5)]
    t_old, t_new = clock.build_segments(old), clock.build_segments(new)
    assert shape(t_old) == [("R", [1, 2]), ("P", [3])] and shape(t_new) == [("R", [1, 2, 4]), ("P", [3, 5])]
    change = clock.diff(t_old, t_new)
    assert change == Change("local", (), ((old[1], 1_800_000), (old[2], 1_800_000)))
    thresholds = [a.unix_ms - 600_000 - w for a, w in change.appends]
    assert thresholds == [U0 + 1_200_000, U0 + 22_800_000]
    # the unbound record of the vector: dated 3 s later by the new table
    ring_ms, received = 9_000_000, U0 + 18_000_000
    assert clock.date_record(t_old, ring_ms, received, None) == Dated(U0 + 9_000_000, 0, False, False)
    assert clock.date_record(t_new, ring_ms, received, None) == Dated(U0 + 9_003_000, 0, False, False)
    # in the examined set by the first append; outside it with the phone append alone
    assert received >= thresholds[0] and received < thresholds[1]
    assert examined(change, ring_ms, received)
    assert not examined(Change("local", (), change.appends[1:]), ring_ms, received)


# --- The property of C3-F2: a date that differs is in the examined set -------------------------------------

def examined(change, ring_ms, received_at_ms):
    """C3-F2 step 3 for a stored record (the records of new batches are examined anyway)."""
    if any(n0 < ring_ms < n1 for n0, n1 in change.inserts):
        return True
    return any(received_at_ms >= a.unix_ms - 600_000 - w for a, w in change.appends)


def history(rng, phone_only=False):
    """
    A ring's batches in arrival order: [{"rows": [(record id, ring_ms, anchor unix or None)], "phone": (ring_ms,
    unix) or None, "received": ms}]. One to three boots; each writes an anchor every 10 minutes to 3 hours or none
    (then only the phone anchors date it); the clock is sometimes wrong for a while; a sync every few hours
    uploads what was written since the last, promptly, late, or after the next ones.
    """
    batches, rid, base, received_floor = [], 1, U0, 0
    for boot in range(rng.randint(1, 3)):
        writes_anchors = not phone_only and rng.random() < 0.7
        every = rng.choice([10 * MIN, 30 * MIN, HOUR, 3 * HOUR])
        length = rng.choice([2 * HOUR, 9 * HOUR, 30 * HOUR])
        drift = rng.choice([0, 0, 40, -40])                       # ppm
        bad_from = rng.choice([None, None, length // 3])
        bad_by = rng.choice([-DAY, -3 * HOUR, -40 * MIN, 20 * MIN, 3 * HOUR, DAY])
        bias = rng.choice([0, 20 * SEC, 5 * MIN, 3 * HOUR])        # how late the phone anchor is
        counter0 = rng.randint(0, 60 * SEC)
        stream_, sync_every, pending = [], rng.choice([HOUR, 3 * HOUR, 8 * HOUR]), []
        for step in range(0, length + 1, 5 * MIN):
            r = counter0 + step
            true = base + step + step * drift // 1_000_000
            if writes_anchors and step % every == 0:
                wrong = bad_by if bad_from is not None and bad_from <= step < bad_from + 3 * HOUR else 0
                pending.append((rid, r, true + wrong))
                rid += 1
            pending.append((rid, r + 90 * SEC, None))
            rid += 1
            if step and step % sync_every == 0 or step + 5 * MIN > length:
                stream_.append((pending, (r + 90 * SEC, true + 90 * SEC + bias), true + 2 * MIN))
                pending = []
        for rows_, phone, at in stream_:
            for part in range(0, len(rows_), 40) if rng.random() < 0.3 else [None]:
                chunk = rows_ if part is None else rows_[part:part + 40]
                last = part is None or part + 40 >= len(rows_)
                batches.append({"rows": chunk, "phone": phone if last and rng.random() < 0.9 else None,
                                "captured": at})
        base += length + rng.choice([20 * MIN, 5 * HOUR, 40 * HOUR])
    # arrival: mostly in order; sometimes a stretch is held back
    order = list(range(len(batches)))
    if len(order) > 3 and rng.random() < 0.5:
        k = rng.randrange(len(order) - 2)
        held = order.pop(k)
        order.insert(rng.randint(k + 1, len(order)), held)
    out = []
    for j in order:
        b = batches[j]
        received_floor = max(received_floor + 1, b["captured"] + rng.choice([0, 0, 0, 4 * HOUR]))
        out.append({"rows": b["rows"], "phone": b["phone"], "received": received_floor})
    return out


def anchors_of(batches):
    out = []
    for n, b in enumerate(batches):
        out += [R(ring, au, rid) for rid, ring, au in b["rows"] if au is not None]
        if b["phone"] is not None:
            out.append(P(b["phone"][0], b["phone"][1], n))
    return out


def run_property(seed, cases, phone_only=False):
    """Counts over `cases` histories: every stored record whose date differs between the two tables of a local
    change must be in the examined set, at its real seen time and at seen times just under each threshold."""
    rng = random.Random(seed)
    n = dict(local=0, same=0, full=0, inserts=0, appends=0, phone_appends=0, two_appends=0, pairs=0, differ=0,
             bound=0, unbound=0, differ_bound=0, differ_unbound=0, differ_approx=0, outside=0, outside_first=0,
             outside_last=0)
    for _ in range(cases):
        batches = history(rng, phone_only)
        if len(batches) < 2:
            continue
        for b in batches:
            b["bound"] = clock.bind_batch([BatchRow(q, ring, rid, au is not None)
                                           for q, (rid, ring, au) in enumerate(b["rows"])])
        for last in sorted({rng.randrange(1, len(batches)) for _ in range(3)}):
            old = clock.build_segments(anchors_of(batches[:last]))
            new = clock.build_segments(anchors_of(batches[:last + rng.randint(1, 2)]))
            change = clock.diff(old, new)
            n[change.kind] += 1
            if change.kind != "local":
                continue
            n["inserts"] += bool(change.inserts)
            n["appends"] += bool(change.appends)
            n["phone_appends"] += any(a.kind == "P" for a, _ in change.appends)
            n["two_appends"] += len(change.appends) == 2
            assert len(change.appends) <= 2
            under = [a.unix_ms - 600_000 - w - 1 for a, w in change.appends]
            for b in batches[:last]:
                for rid, ring, _ in b["rows"]:
                    run = b["bound"][rid]
                    n["bound" if run else "unbound"] += 1
                    for seen in [b["received"]] + under:
                        d0 = clock.date_record(old, ring, seen, run)
                        d1 = clock.date_record(new, ring, seen, run)
                        n["pairs"] += 1
                        if d0 == d1:
                            continue
                        n["differ"] += 1
                        n["differ_bound" if run else "differ_unbound"] += 1
                        n["differ_approx"] += any(d is not None and d.approx for d in (d0, d1))
                        n["outside"] += not examined(change, ring, seen)
                        n["outside_first"] += not examined(Change("local", change.inserts, change.appends[:1]),
                                                           ring, seen)
                        n["outside_last"] += not examined(Change("local", change.inserts, change.appends[-1:]),
                                                          ring, seen)
    return n


def test_property_a_date_that_differs_under_a_local_change_is_in_the_examined_set():
    """Ring segments and phone segments together, bound and unbound records, inserts and appends, and diffs with
    two appends, for which the examined set is the union (amendment 15 F-2 part 2)."""
    n = run_property(seed=20_261_208, cases=700)
    assert n["outside"] == 0, n
    # the test is not vacuous: each kind of change and of record took part and dates did differ
    assert n["local"] > 300 and n["full"] > 100 and n["same"] > 50, n
    assert n["inserts"] > 20 and n["appends"] > 250 and n["phone_appends"] > 50 and n["two_appends"] > 20, n
    assert n["differ_bound"] > 100 and n["differ_unbound"] > 100 and n["differ_approx"] > 100, n
    # with one append kept instead of the union, dates change outside the examined set
    assert n["outside_last"] > 0, n


def test_property_for_a_ring_with_phone_anchors_only():
    """No R anchor at all: every segment is a phone segment and every record is unbound and approximate."""
    n = run_property(seed=77, cases=400, phone_only=True)
    assert n["outside"] == 0, n
    assert n["local"] > 200 and n["phone_appends"] == n["appends"] > 200, n
    assert n["bound"] == 0 and n["differ"] == n["differ_approx"] > 100, n


# --- PKG-8: the consistency check ("counter faster than wall", audit drain-7, ruling Q1) ------------------------

def phone_night(n=25, step=30 * MIN):
    """Correct phone anchors every `step` on a counter that reads 0 at U0, each 0 to 24 s late (an upper bound)."""
    return [P(k * step, U0 + k * step + (k * 7919) % 25 * SEC, k + 1) for k in range(n)]


def moved(anchors, id, ring_shift):
    return [P(a.ring_ms + ring_shift, a.unix_ms, a.id) if a.id == id else a for a in anchors]


def dropped(table):
    return sorted(k for k, (state, _) in table.placed.items() if state == "dropped")


@pytest.mark.parametrize("shift", [2 * HOUR, -2 * HOUR, 32 * MIN, -32 * MIN, 10**10, -6 * HOUR])
@pytest.mark.parametrize("bad", [2, 12, 24])
def test_one_wrong_phone_anchor_among_right_ones_is_the_only_one_dropped(shift, bad):
    """The audit's probe: a counter value 2 h ahead (dates records 2 h early) or 2 h behind (a stale anchor: dates
    them 2 h late) next to either end and in the middle; just over the limit, 30 min + 60 s; and far off."""
    good = phone_night()
    table = clock.build_segments(moved(good, bad, shift))
    assert dropped(table) == [("P", bad)]
    assert table.segments == clock.build_segments([a for a in good if a.id != bad]).segments


def test_a_wrong_anchor_with_no_neighbour_on_its_wrong_side_is_kept():
    """The limit of any such rule: a counter value ahead at the first anchor looks like a reboot after it, and a
    stale one at the newest anchor like a reboot before it. The newest one is dropped once later anchors arrive
    (test_diff_an_old_anchor_dropped_later_is_full_...)."""
    assert dropped(clock.build_segments(moved(phone_night(), 1, 2 * HOUR))) == []
    assert dropped(clock.build_segments(moved(phone_night(), 25, -2 * HOUR))) == []


def test_two_wrong_anchors_far_apart_are_both_dropped():
    table = clock.build_segments(moved(moved(phone_night(), 6, 2 * HOUR), 18, -2 * HOUR))
    assert dropped(table) == [("P", 6), ("P", 18)]


@pytest.mark.parametrize("anchors", [
    # the ring's counter 2 % slow, and 20 ppm fast, over three days of anchors every 30 minutes
    [P(k * 30 * MIN * 98 // 100, U0 + k * 30 * MIN, k + 1) for k in range(144)],
    [P(k * 30 * MIN * 1_000_020 // 1_000_000, U0 + k * 30 * MIN, k + 1) for k in range(144)],
    # a stall: the counter stops for 3 h after anchor 10, then runs on
    [P(k * 30 * MIN - (3 * HOUR if k > 10 else 0), U0 + k * 30 * MIN, k + 1) for k in range(25)],
    # a reboot after anchor 10: the counter starts again from 0
    [P(k * 30 * MIN if k <= 10 else (k - 11) * 30 * MIN, U0 + k * 30 * MIN, k + 1) for k in range(25)],
    # a phone clock 60 s early at one anchor, and another anchor 30 minutes late (both within the limit)
    moved(moved(phone_night(), 5, 60 * SEC), 15, -30 * MIN),
    # ring anchors every 10 minutes with phone anchors between them, a second phone 20 minutes behind the first
    [R(k * 10 * MIN, U0 + k * 10 * MIN, k + 1) for k in range(60)]
    + [P(k * 37 * MIN, U0 + k * 37 * MIN + (20 * MIN if k % 2 else 5 * SEC), 100 + k) for k in range(16)],
])
def test_normal_drift_stalls_reboots_and_late_anchors_drop_nothing(anchors):
    assert dropped(clock.build_segments(anchors)) == []


def test_a_phone_anchor_ahead_of_the_rings_own_clock_is_dropped_and_ring_anchors_never_are():
    ring = [R(k * 10 * MIN, U0 + k * 10 * MIN, k + 1) for k in range(30)]
    table = clock.build_segments(ring + [P(2 * HOUR + 2 * HOUR, U0 + 2 * HOUR, 50)])
    assert dropped(table) == [("P", 50)]
    assert shape(table) == [("R", list(range(1, 31)))]
    # a ring anchor that disagrees with every phone anchor around it stays: the phone anchors go instead
    table = clock.build_segments(phone_night(5) + [R(HOUR + 2 * HOUR, U0 + HOUR + 1, 99)])
    assert ("R", 99) not in dropped(table) and table.placed[("R", 99)][0] == "kept"


def test_which_anchor_of_a_conflict_is_dropped():
    # the most conflicts first: a stale anchor conflicts with each of the two before it; they only with it
    assert dropped(clock.build_segments([P(0, U0, 3), P(HOUR, U0 + HOUR, 2),
                                         P(4 * HOUR, U0 + 2 * HOUR, 1)])) == [("P", 1)]
    # equal conflicts: the anchor agreeing with fewer neighbours. Anchor 1 is 2 h late (its counter value is 2 h
    # behind); it conflicts only with anchor 3 after it, and anchor 3 agrees with anchor 2 while 1 agrees with none.
    assert dropped(clock.build_segments([P(0, U0, 2), P(HOUR, U0 + 3 * HOUR, 1),
                                         P(4 * HOUR, U0 + 4 * HOUR, 3)])) == [("P", 1)]
    # nothing else tells them apart: the newer (higher id)
    assert dropped(clock.build_segments([P(0, U0, 4), P(3 * HOUR, U0 + HOUR, 5)])) == [("P", 5)]
    assert dropped(clock.build_segments([P(0, U0, 5), P(3 * HOUR, U0 + HOUR, 4)])) == [("P", 5)]


def test_the_check_does_not_depend_on_the_order_of_the_anchors():
    anchors = (moved(moved(phone_night(40), 7, 2 * HOUR), 30, -2 * HOUR)
               + [R(k * 25 * MIN, U0 + k * 25 * MIN + 3 * SEC, 200 + k) for k in range(20)]
               + [P(0, U0 + 9 * HOUR, 90), P(3 * HOUR, U0 + 9 * HOUR, 91)])  # a tie on unix_ms, decided by id
    want = clock.build_segments(anchors)
    assert dropped(want)
    rng = random.Random(8)
    for _ in range(30):
        rng.shuffle(anchors)
        assert clock.build_segments(anchors) == want


def test_diff_an_old_anchor_dropped_later_is_full_and_a_new_dropped_anchor_changes_nothing():
    late = P(10 * HOUR, U0 + 12 * HOUR, 30)                      # 2 h late: conflicts only with anchors after it
    old = clock.build_segments(phone_night(21) + [late])
    assert dropped(old) == []                                     # the last anchor: nothing after it yet
    new = clock.build_segments(phone_night(25) + [late])
    assert dropped(new) == [("P", 30)]
    assert clock.diff(old, new).kind == "full"
    newer = clock.build_segments(phone_night(25) + [late, P(6 * HOUR + 2 * HOUR, U0 + 6 * HOUR, 31)])
    assert dropped(newer) == [("P", 30), ("P", 31)]
    assert clock.diff(new, newer) == Change("same", (), ())


@pytest.mark.parametrize("late", [20 * MIN, 32 * MIN, 45 * MIN, 90 * MIN, 119 * MIN])
def test_an_absorbed_late_phone_anchor_stays_absorbed_when_later_ring_anchors_arrive(late):
    """Review b88bb150 defect 1: a phone anchor up to 2 h late is absorbed by the R segment and dates nothing. The
    check runs after absorption, so later ring anchors neither drop it nor make the diff full."""
    ring = [R(k * 10 * MIN, U0 + k * 10 * MIN, k + 1) for k in range(37)]           # 0 to 6 h
    phone = P(6 * HOUR, U0 + 6 * HOUR + late, 100)
    old = clock.build_segments(ring + [phone])
    new = clock.build_segments(ring + [phone] + [R(k * 10 * MIN, U0 + k * 10 * MIN, k + 1) for k in range(37, 49)])
    assert old.placed[("P", 100)] == new.placed[("P", 100)] == ("absorbed", -1)
    assert dropped(new) == []
    assert clock.diff(old, new).kind == "local"


@pytest.mark.parametrize("shift", [2 * HOUR, -2 * HOUR])
def test_a_run_of_nine_same_shifted_phone_anchors_outvotes_its_neighbours(shift):
    """The documented limit of the local vote (_inconsistent's shortcut, review b88bb150 finding 2), pinned: on a
    phone-only ring, 9 consecutive anchors wrong by the same shift (one more than CHECK_NEIGHBOURS). Counter ahead:
    8 of the 9 go and no right anchor. Stale: all 9 stay, and the 8 right anchors after the run go instead."""
    assert clock.CHECK_NEIGHBOURS == 8
    bad = set(range(16, 25))
    anchors = phone_night(40)
    for id in bad:
        anchors = moved(anchors, id, shift)
    gone = {id for _, id in dropped(clock.build_segments(anchors))}
    if shift > 0:
        assert len(gone & bad) == 8 and not gone - bad
    else:
        assert gone == set(range(25, 33))
