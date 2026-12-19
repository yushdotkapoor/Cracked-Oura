"""
The ring clock: cases the tests of test_ring_clock.py leave open (design v3 E1 rule 4 and the dating rules, as
restated by amendment 3 C3-E1; C3-F2 step 2 b). Every number here is invented.
"""
import pytest

from backend.src.ring import clock
from backend.src.ring.clock import Anchor, Change, Dated

U0 = 1_770_076_800_000          # 2026-02-03T00:00:00Z
MIN = 60_000
HOUR = 3_600_000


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


# --- Segment order (v3 E1 rule 4: by the unix_ms of the first anchor; ties: R before P, then first anchor id) -----

def test_segments_with_the_same_first_unix_and_kind_are_ordered_by_first_anchor_id(no_check):
    # Two boots with one anchor at the same instant: rule 1 sorts by (unix_ms, ring_ms, id), so the anchor with the
    # lower ring_ms (id 2) opens the first segment it creates. Rule 4 orders by first anchor id: id 1 comes first.
    table = clock.build_segments([R(0, U0, 2), R(5 * HOUR, U0, 1)])
    assert [s.first_unix for s in table.segments] == [U0, U0]
    assert shape(table) == [("R", [1]), ("R", [2])]
    assert dict(table.placed) == {("R", 1): ("kept", 0), ("R", 2): ("kept", 1)}
    # the same for two phone segments
    phone = clock.build_segments([P(0, U0 + 9 * HOUR, 8), P(5 * HOUR, U0 + 9 * HOUR, 4)])
    assert shape(phone) == [("P", [4]), ("P", [8])]
    assert dict(phone.placed) == {("P", 4): ("kept", 0), ("P", 8): ("kept", 1)}


def test_segments_with_the_same_first_unix_are_ordered_by_their_first_anchors_id_not_their_last():
    # Two boots of two anchors each, both starting at U0. By the first anchor's id [2, 9] comes first; the ids of
    # the last anchors (9 and 6) order them the other way, so a tie-break on the last anchor shows.
    table = clock.build_segments([R(0, U0, 2), R(1, U0, 9), R(5 * HOUR, U0, 5), R(6 * HOUR, U0 + HOUR, 6)])
    assert [s.first_unix for s in table.segments] == [U0, U0]
    assert shape(table) == [("R", [2, 9]), ("R", [5, 6])]
    assert dict(table.placed) == {("R", 2): ("kept", 0), ("R", 9): ("kept", 0), ("R", 5): ("kept", 1),
                                  ("R", 6): ("kept", 1)}


def test_segments_are_ordered_by_their_first_anchor_not_their_last(no_check):
    # A ring segment from U0 to U0 + 10 h, and a phone anchor 4 h late against it (not absorbed) at U0 + 5 h: the
    # ring segment starts first and ends last. Ordered by the first anchor it comes first.
    table = clock.build_segments([R(0, U0, 1), R(10 * HOUR, U0 + 10 * HOUR, 2), P(HOUR, U0 + 5 * HOUR, 7)])
    ring, phone = table.segments
    assert (ring.first_unix, ring.last_unix, phone.first_unix, phone.last_unix) == (
        U0, U0 + 10 * HOUR, U0 + 5 * HOUR, U0 + 5 * HOUR)
    assert shape(table) == [("R", [1, 2]), ("P", [7])]
    assert table.placed[("P", 7)] == ("kept", 1) and table.placed[("R", 2)] == ("kept", 0)


# --- Rules 2 and 3 at a segment's own edges, with segments that overlap in time ------------------------------------

def test_rule_2_does_not_apply_at_the_segments_own_hi(no_check):
    """Rule 2 applies only when r > S.hi. A record at the ring_ms of S's last anchor is dated by S even when S's
    last anchor lies more than 30 minutes after the next segment's first anchor."""
    table = clock.build_segments([R(0, U0, 1), R(10 * HOUR, U0 + 10 * HOUR, 2), P(HOUR, U0 + 5 * HOUR, 7)])
    ring, phone = table.segments
    assert ring.kind == "R" and phone.kind == "P"
    assert ring.last_unix >= phone.first_unix + clock.TOLERANCE_MS          # they overlap in time
    run = frozenset({1, 2})
    hi = ring.hi
    # seen at once: dated at its own anchor's time
    assert clock.date_record(table, hi, U0 + 10 * HOUR, run) == Dated(U0 + 10 * HOUR, 0, False, False)
    # seen much later, when the phone segment is a candidate too: the bound record keeps its own segment
    assert clock.date_record(table, hi, U0 + 20 * HOUR, run) == Dated(U0 + 10 * HOUR, 0, False, False)
    # one ms above hi rule 2 applies, S is no candidate, and the record falls back to the unbound rules
    assert clock.date_record(table, hi + 1, U0 + 10 * HOUR, run) is None
    assert clock.date_record(table, hi + 1, U0 + 20 * HOUR, run) == Dated(U0 + 14 * HOUR + 1, 1, True, False)


def test_rule_3_does_not_apply_at_the_segments_own_lo(no_check):
    """Rule 3 applies only when r < S.lo. A record at the ring_ms of S's first anchor is dated by S even when S's
    first anchor lies more than 30 minutes before the previous segment's last anchor."""
    table = clock.build_segments([P(0, U0, 21), P(10 * HOUR, U0 + 10 * HOUR, 22),
                                  R(50 * HOUR, U0 + 5 * HOUR, 1), R(51 * HOUR, U0 + 6 * HOUR, 2)])
    phone, ring = table.segments
    assert shape(table) == [("P", [21, 22]), ("R", [1, 2])]
    assert ring.first_unix <= phone.last_unix - clock.TOLERANCE_MS          # they overlap in time
    lo, seen = ring.lo, U0 + 5 * HOUR
    assert clock.date_record(table, lo, seen, frozenset({1, 2})) == Dated(U0 + 5 * HOUR, 1, False, False)
    assert clock.date_record(table, lo, seen, None) == Dated(U0 + 5 * HOUR, 1, False, False)
    assert clock.date_record(table, lo, U0 + 60 * HOUR, None) == Dated(U0 + 5 * HOUR, 1, False, False)
    # one ms below lo rule 3 applies: the ring segment is no candidate, and the phone segment fails rule 1 or 2
    assert clock.date_record(table, lo - 1, seen, frozenset({1, 2})) is None
    assert clock.date_record(table, lo - 1, seen, None) is None


# --- ring_ms_range where the clock stood still at the last anchor ------------------------------------------------

def test_ring_ms_range_of_a_window_at_the_last_anchors_unix_ms_where_the_clock_stood_still():
    # the last two anchors share a unix_ms: every ring_ms from 500 to 1,500 converts to U0 + 500
    (seg,) = clock.build_segments([R(0, U0, 1), R(500, U0 + 500, 2), R(1_500, U0 + 500, 3)]).segments
    assert [a.id for a in seg.anchors] == [1, 2, 3]
    inside = [r for r in range(-100, 1_700) if clock.convert(seg, r) == U0 + 500]
    assert (inside[0], inside[-1]) == (500, 1_500)
    assert clock.ring_ms_range(seg, U0 + 500, U0 + 500) == (500, 1_500)
    assert clock.ring_ms_range(seg, U0 + 400, U0 + 500) == (400, 1_500)
    assert clock.ring_ms_range(seg, U0 + 500, U0 + 501) == (500, 1_501)


# --- diff, step b: an old anchor whose segment index alone moves ------------------------------------------------

def test_diff_full_when_only_the_segment_index_of_an_old_anchor_moves():
    # Same segment count, same kind and first anchor at every index, every old anchor still "kept": only the index
    # of anchor 2 moves, from segment 0 to segment 1. No anchor set reaches this, so the tables are built by hand.
    a, x, b = R(0, U0, 1), R(HOUR, U0 + HOUR, 2), R(0, U0 + 50 * HOUR, 11)

    def seg(*anchors):
        return clock.Segment("R", anchors, anchors[0].ring_ms, anchors[-1].ring_ms, anchors[0].unix_ms,
                             anchors[-1].unix_ms)

    old = clock.Table((seg(a, x), seg(b)), {("R", 1): ("kept", 0), ("R", 2): ("kept", 0), ("R", 11): ("kept", 1)})
    moved = clock.Table((seg(a), seg(b, x)), {("R", 1): ("kept", 0), ("R", 2): ("kept", 1), ("R", 11): ("kept", 1)})
    assert [(s.kind, s.anchors[0]) for s in old.segments] == [(s.kind, s.anchors[0]) for s in moved.segments]
    assert old.placed[("R", 2)][0] == moved.placed[("R", 2)][0] == "kept"
    assert clock.diff(old, old) == Change("same", (), ())
    assert clock.diff(old, moved) == Change("full", (), ())
