"""
The ring clock (design v3, section E1): ring milliseconds to UTC milliseconds.

Pure: no I/O, no database, no wall clock, no record bodies. Every function is a function of exactly its
arguments and the named constants below. The pipeline (F3) decodes the 0x42 and 0x85 records, reads the phone
anchors and the batch rows, and passes plain values in.

Specification: design v3 E1, as replaced by amendment 3 C3-E1 (segments in
exact form, counter runs, binding, dating, the `Table` with `placed`), as stated more exactly by amendment 14
E-1 (the ambiguous flag, run ids that are not in the table, floor division in W) and amendment 15 E-1 (wording
only); and the clock diff of amendment 3 C3-F2 step 2, as changed by amendment 14 F-2 (an append to a last
phone segment) and amendment 15 F-2 part 2 (`Change.appends` carries one entry per segment that gained
anchors).

What a date depends on (C3-E1): the record's `ring_ms`; its seen time (the server's receive time of the batch
that first delivered it); the ring's anchors; and the `seq` and `ring_ms` of the rows its batch inserted. No
time supplied by a client is used.

Readings of the text where it leaves room, and the choice made here:

- An anchor before 2025-01-01 (v3 E1: "is ignored") is left out of the table and gets no `placed` entry. The
  pipeline never passes such an R anchor (C3-E1); this covers a phone anchor stored with an unset clock. A run id
  with no `placed` entry is ignored by `date_record` (amendment 14 E-1), so nothing downstream needs the entry.
- The split test `|origin(a) - origin(b)| > max(1,800,000, |d ring_ms| / 50)` is computed with floor division.
  For integers that is the same test: x > d / 50 exactly when x > d // 50.
- A skipped R anchor (same `ring_ms` as the last kept one) still names its segment: a run that holds it has that
  segment in its set.
- `ring_ms_range` returns inclusive bounds. For an R segment they are exact; for a P segment, whose conversion
  can step back at an anchor, they are the hull of every `ring_ms` that converts into the window. An empty
  result has lo > hi.
- `Change.inserts` is sorted and holds each range once; `Change.appends` is in segment order.
- `bind_batch` refuses rows that are not in strictly rising `seq` order or that repeat a record id.
- A phone anchor that no R segment absorbs and that implies the counter ran faster than wall time against its
  neighbours is left out of the table and placed ("dropped", -1) (PKG-8, ruling Q1 on audit finding drain-7; the
  rule is `_inconsistent`'s).
- A date outside [DATE_MIN_MS, DATE_MAX_MS] is left undated (final audit server-decode-2): an absurd anchor
  `ring_ms` (or phone anchor) can convert a record to before year 1, which no date type holds. Such a date
  cannot be a real reading, and E1 has nothing to say about it.

Known limits of these rules are listed in C3-E1, amendment 14 E-1 and amendment 15 ("Known limits"): a boot
with no anchor; an unbound record uploaded late across a reboot; a ring clock wrong by less than the tolerance
or set behind by 40 minutes or more; sorted delivery of two boots; a short boot; a stalled counter.

A further known limit (final audit server-decode-1, ruled to stay as E1 states it): a counter running fast between
two split R anchors is extrapolated, not left undated; at 1.5x wall time the worst record is about 1.2 h off. The
references leave such records undated, but two anchors cannot tell a fast counter from a jump, and E1 dates every
jump of 2 h or more correctly. If the device tests (M 10) ever show a fast or erratic counter, revisit this with a
design amendment.
"""
from __future__ import annotations

from bisect import bisect_left
from heapq import heapify, heappop, heappush
from dataclasses import dataclass
from types import MappingProxyType
from typing import Iterable, Mapping, Optional, Sequence

__all__ = [
    "Anchor", "Segment", "Table", "BatchRow", "Dated", "Change",
    "build_segments", "convert", "bind_batch", "date_record", "ring_ms_range", "diff",
    "MIN_ANCHOR_UNIX_MS", "TOLERANCE_MS", "TOLERANCE_DIVISOR", "ABSORB_EARLY_MS", "ABSORB_LATE_MS",
    "SEEN_SLACK_MS", "RUN_MAX_STEP_MS", "RUN_SLACK_MS", "DATE_MIN_MS", "DATE_MAX_MS", "in_date_range",
    "CHECK_NEIGHBOURS",
]

MIN_ANCHOR_UNIX_MS = 1_735_689_600_000   # 2025-01-01T00:00:00Z: an earlier anchor means the clock was never set
TOLERANCE_MS = 1_800_000                 # 30 minutes: segment split, rules 2 and 3, the least W of an append
TOLERANCE_DIVISOR = 50                   # 2 % of the ring_ms distance, when that is more than 30 minutes
ABSORB_EARLY_MS = 60_000                 # a phone anchor at most this early against the ring's own clock ...
ABSORB_LATE_MS = 7_200_000               # ... or at most this late is absorbed by that R segment
SEEN_SLACK_MS = 600_000                  # rule 1: a record is dated at most this long after it was received
RUN_MAX_STEP_MS = 3_600_000              # continuity: at most one hour of counter between two rows
RUN_SLACK_MS = 60_000                    # continuity: rows in between stay within this of the two ends
DATE_MIN_MS = 0                          # 1970-01-01: a date or 0x76 bound outside these two is undated ...
DATE_MAX_MS = 32_503_680_000_000         # ... 3000-01-01; both far from the ends of Python's datetime
CHECK_NEIGHBOURS = 8                     # PKG-8: a phone anchor is checked against this many anchors each side


@dataclass(frozen=True)
class Anchor:
    """One known (ring_ms, unix_ms) pair. kind "R": id = ring_record.id; kind "P": id = ring_phone_anchor.id."""
    kind: str
    ring_ms: int
    unix_ms: int
    id: int


@dataclass(frozen=True)
class Segment:
    """One stretch during which the counter ran steadily. Anchors in kept order: ring_ms strictly rising."""
    kind: str
    anchors: tuple[Anchor, ...]
    lo: int
    hi: int
    first_unix: int
    last_unix: int


@dataclass(frozen=True)
class Table:
    """
    The segments in order, and for every anchor given (and not before 2025) where it went:
    placed[(kind, id)] = ("kept", i) | ("skipped", i) | ("absorbed", -1) | ("dropped", -1), i the segment index.
    "dropped": a phone anchor the consistency check (`_inconsistent`) left out.
    """
    segments: tuple[Segment, ...]
    placed: Mapping[tuple[str, int], tuple[str, int]]


@dataclass(frozen=True)
class BatchRow:
    """One row a batch inserted. `r_anchor`: the pipeline decoded it as a TimeAnchor at or after 2025."""
    seq: int
    ring_ms: int
    record_id: int
    r_anchor: bool


@dataclass(frozen=True)
class Dated:
    """A record's UTC time, the index of the segment that dated it, and the two counted flags."""
    unix_ms: int
    segment: int
    approx: bool
    ambiguous: bool


@dataclass(frozen=True)
class Change:
    """
    How a new table differs from an old one (C3-F2 step 2). kind "same" | "local" | "full".
    inserts: open ring_ms ranges (n0, n1). appends: one (A, W) for each segment that gained anchors after its last
    old anchor A, in segment order; at most two (the last R segment, and the table's last segment when that is a
    phone segment).
    """
    kind: str
    inserts: tuple[tuple[int, int], ...]
    appends: tuple[tuple[Anchor, int], ...]


def _key(a: Anchor) -> tuple[str, int]:
    return (a.kind, a.id)


def _tolerance(ring_distance: int) -> int:
    return max(TOLERANCE_MS, abs(ring_distance) // TOLERANCE_DIVISOR)


def _segment(kind: str, anchors: list[Anchor]) -> Segment:
    return Segment(kind, tuple(anchors), anchors[0].ring_ms, anchors[-1].ring_ms,
                   anchors[0].unix_ms, anchors[-1].unix_ms)


def _group(anchors: list[Anchor], kind: str) -> tuple[list[Segment], list[tuple[Anchor, str, int]]]:
    """Rule 1 of C3-E1. Returns the segments in creation order and (anchor, "kept" | "skipped", that order)."""
    groups: list[list[Anchor]] = []
    where: list[tuple[Anchor, str, int]] = []
    for a in sorted(anchors, key=lambda x: (x.unix_ms, x.ring_ms, x.id)):
        state = "kept"
        if not groups:
            groups.append([a])
        else:
            b = groups[-1][-1]
            origin_gap = abs((a.unix_ms - a.ring_ms) - (b.unix_ms - b.ring_ms))
            if a.ring_ms < b.ring_ms or origin_gap > _tolerance(a.ring_ms - b.ring_ms):
                groups.append([a])                      # (i) a new segment
            elif a.ring_ms == b.ring_ms:
                state = "skipped"                       # (ii)
            else:
                groups[-1].append(a)                    # (iii) joins
        where.append((a, state, len(groups) - 1))
    return [_segment(kind, g) for g in groups], where


def _inconsistent(anchors: list[Anchor]) -> set[tuple[str, int]]:
    """
    The phone anchors to leave out (audit finding drain-7, ruling Q1 of PKG-8): those implying that the ring's
    counter ran faster than wall time. A counter can fall behind wall time (a stall, a reboot) but never run ahead
    of it, and the ring's own anchors are its clock, so R anchors are never left out. `build_segments` passes the
    R anchors and only the phone anchors no R segment absorbed: an absorbed one dates nothing.

    Taken in wall-time order (unix_ms, then ring_ms, kind, id), an anchor `second` after `first` conflicts with it
    when the counter gained more than wall time between them: origin(first) - origin(second) > the segment
    split's tolerance, max(30 min, wall distance / 50), plus ABSORB_EARLY_MS, the most a correct phone anchor may
    be early against the ring's clock (a phone anchor is otherwise an upper bound, late, never early). Within that
    limit either way the two agree. Each phone anchor is compared with the CHECK_NEIGHBOURS anchors on each side
    in that order.

    One conflict does not say which of the two is wrong, so the phone anchor with the most conflicts is left out
    first; on a tie the one that agrees with fewer neighbours, then the newer (the higher id: drain-3's stale
    anchors are the newer ones). Its conflicts and agreements stop counting, and so on until no conflict is left.
    A single wrong anchor among right ones conflicts with each of its right neighbours, and each of them only with
    it, so only it goes. Every step depends on the set of anchors only, never on the order they are given in.

    shortcut: the vote is local, so a run of more than CHECK_NEIGHBOURS phone anchors wrong by the same shift
    outvotes the right ones next to it. On a phone-only ring a run of 9 stale anchors keeps all 9 and drops the 8
    right anchors after it; a run of 9 counter-ahead anchors keeps 1 of them (test_a_run_of_nine_...). Runs of 1 or
    2 never drop a right anchor, and in runs of 1 to 8 with R anchors every 10 minutes no record was misdated
    except before a stale newest anchor (the end-of-history limit) (review b88bb150). A bad anchor with no right
    one among its neighbours is kept. Upgrade (a wider or global vote, needing a design ruling: the literal "any
    earlier anchor" rule is worse for stale anchors) if `dropped anchors` is ever seen with runs of wrong phone
    anchors in the sync log.
    """
    order = sorted(anchors, key=lambda a: (a.unix_ms, a.ring_ms, a.kind, a.id))
    conflicts: dict[tuple[str, int], list[tuple[str, int]]] = {}
    agrees: dict[tuple[str, int], list[tuple[str, int]]] = {}
    for i, a in enumerate(order):
        if a.kind != "P":
            continue
        fast = conflicts[_key(a)] = []
        same = agrees[_key(a)] = []
        for j in range(max(0, i - CHECK_NEIGHBOURS), min(len(order), i + CHECK_NEIGHBOURS + 1)):
            if j == i:
                continue
            first, second = (order[j], a) if j < i else (a, order[j])
            ahead = (first.unix_ms - first.ring_ms) - (second.unix_ms - second.ring_ms)
            limit = _tolerance(second.unix_ms - first.unix_ms) + ABSORB_EARLY_MS
            if ahead > limit:
                fast.append(_key(order[j]))
            elif ahead >= -limit:
                same.append(_key(order[j]))
    n_fast = {k: len(v) for k, v in conflicts.items()}
    n_same = {k: len(v) for k, v in agrees.items()}
    heap = [(-n_fast[k], n_same[k], -k[1], k) for k in n_fast if n_fast[k]]
    heapify(heap)
    dropped: set[tuple[str, int]] = set()
    while heap:
        f, s, _, k = heappop(heap)
        if k in dropped or (-f, s) != (n_fast[k], n_same[k]):
            continue                                    # left out already, or an outdated entry
        dropped.add(k)
        for counts, neighbours in ((n_fast, conflicts[k]), (n_same, agrees[k])):
            for other in neighbours:
                if other in counts and other not in dropped:
                    counts[other] -= 1
                    if n_fast[other]:
                        heappush(heap, (-n_fast[other], n_same[other], -other[1], other))
    return dropped


def build_segments(anchors: Iterable[Anchor]) -> Table:
    """The segment table of a ring's anchors. The result does not depend on the order they are given in."""
    ring: list[Anchor] = []
    phone: list[Anchor] = []
    seen: set[tuple[str, int]] = set()
    for a in anchors:
        if a.kind not in ("R", "P"):
            raise ValueError(f"anchor kind must be 'R' or 'P', not {a.kind!r}")
        if _key(a) in seen:
            raise ValueError(f"anchor {_key(a)} given twice")
        seen.add(_key(a))
        if a.unix_ms < MIN_ANCHOR_UNIX_MS:
            continue
        (ring if a.kind == "R" else phone).append(a)

    r_segments, r_where = _group(ring, "R")
    placed: dict[tuple[str, int], tuple[str, int]] = {}
    free: list[Anchor] = []
    for p in phone:
        if any(-ABSORB_EARLY_MS <= p.unix_ms - convert(s, p.ring_ms) <= ABSORB_LATE_MS for s in r_segments):
            placed[_key(p)] = ("absorbed", -1)
        else:
            free.append(p)
    # After absorption: an absorbed anchor dates nothing, so the check never turns one into a dropped one.
    dropped = _inconsistent(ring + free)
    placed.update(dict.fromkeys(dropped, ("dropped", -1)))
    free = [p for p in free if _key(p) not in dropped]
    p_segments, p_where = _group(free, "P")

    tagged = [("R", n, s) for n, s in enumerate(r_segments)] + [("P", n, s) for n, s in enumerate(p_segments)]
    tagged.sort(key=lambda x: (x[2].first_unix, 0 if x[0] == "R" else 1, x[2].anchors[0].id))
    index = {(kind, n): i for i, (kind, n, _) in enumerate(tagged)}
    for kind, where in (("R", r_where), ("P", p_where)):
        for a, state, n in where:
            placed[_key(a)] = (state, index[(kind, n)])
    return Table(tuple(s for _, _, s in tagged), MappingProxyType(placed))


def _ring_of(a: Anchor) -> int:
    return a.ring_ms


def convert(segment: Segment, ring_ms: int) -> int:
    """
    The UTC ms of `ring_ms` by this segment's clock (integer arithmetic, floor division).
    R: interpolated between the two neighbouring anchors; one ms per ms outside them.
    P: counted back from the first anchor at or above `ring_ms`, else from the last (never interpolated).
    """
    anchors = segment.anchors
    i = bisect_left(anchors, ring_ms, key=_ring_of)       # the first anchor with ring_ms >= the argument
    if segment.kind == "P":
        a = anchors[i] if i < len(anchors) else anchors[-1]
        return a.unix_ms - (a.ring_ms - ring_ms)
    if i == len(anchors):                                 # above hi
        return anchors[-1].unix_ms + (ring_ms - anchors[-1].ring_ms)
    a1 = anchors[i]
    if i == 0 or a1.ring_ms == ring_ms:                   # below lo, or on an anchor
        return a1.unix_ms - (a1.ring_ms - ring_ms)
    a0 = anchors[i - 1]
    return a0.unix_ms + (ring_ms - a0.ring_ms) * (a1.unix_ms - a0.unix_ms) // (a1.ring_ms - a0.ring_ms)


def bind_batch(rows: Sequence[BatchRow]) -> dict[int, Optional[frozenset[int]]]:
    """
    Counter runs and binding (C3-E1) over the rows one batch inserted, in seq order.
    Returns record id -> the record ids of the R anchors of the run it is bound to, or None. O(n).

    p before q are continuous when 0 <= q.ring_ms - p.ring_ms <= one hour and no row between them is below
    p.ring_ms - 60 s or above q.ring_ms + 60 s. The R anchors, walked in seq order, form runs of continuous
    neighbours. Another row is bound to the run of the nearer (in ring_ms; forward on a tie) of the R anchor
    before it and the one after it, among those it is continuous with.
    """
    n = len(rows)
    ids: set[int] = set()
    for k, row in enumerate(rows):
        if k and row.seq <= rows[k - 1].seq:
            raise ValueError("rows must be in strictly rising seq order")
        if row.record_id in ids:
            raise ValueError(f"record id {row.record_id} given twice")
        ids.add(row.record_id)

    # For row k: the smallest and largest ring_ms among the rows strictly between the last R anchor before k and
    # k (before_*), and strictly between k and the next R anchor after k (after_*). None when there is no such row.
    before_lo: list[Optional[int]] = [None] * n
    before_hi: list[Optional[int]] = [None] * n
    after_lo: list[Optional[int]] = [None] * n
    after_hi: list[Optional[int]] = [None] * n
    prev_anchor: list[int] = [-1] * n
    next_anchor: list[int] = [-1] * n
    lo = hi = None
    last = -1
    for k in range(n):
        before_lo[k], before_hi[k], prev_anchor[k] = lo, hi, last
        r = rows[k].ring_ms
        if rows[k].r_anchor:
            lo = hi = None
            last = k
        else:
            lo = r if lo is None else min(lo, r)
            hi = r if hi is None else max(hi, r)
    lo = hi = None
    last = -1
    for k in range(n - 1, -1, -1):
        after_lo[k], after_hi[k], next_anchor[k] = lo, hi, last
        r = rows[k].ring_ms
        if rows[k].r_anchor:
            lo = hi = None
            last = k
        else:
            lo = r if lo is None else min(lo, r)
            hi = r if hi is None else max(hi, r)

    def continuous(p: int, q: int, between_lo: Optional[int], between_hi: Optional[int]) -> bool:
        step = rows[q].ring_ms - rows[p].ring_ms
        if not 0 <= step <= RUN_MAX_STEP_MS:
            return False
        if between_lo is None:
            return True
        return between_lo >= rows[p].ring_ms - RUN_SLACK_MS and between_hi <= rows[q].ring_ms + RUN_SLACK_MS

    run_of: dict[int, int] = {}                           # row index of an R anchor -> its run
    runs: list[list[int]] = []
    for k in range(n):
        if not rows[k].r_anchor:
            continue
        p = prev_anchor[k]
        if p >= 0 and continuous(p, k, before_lo[k], before_hi[k]):
            runs[-1].append(rows[k].record_id)
        else:
            runs.append([rows[k].record_id])
        run_of[k] = len(runs) - 1
    frozen = [frozenset(run) for run in runs]

    out: dict[int, Optional[frozenset[int]]] = {}
    for k in range(n):
        if rows[k].r_anchor:
            out[rows[k].record_id] = frozen[run_of[k]]
            continue
        b, f = prev_anchor[k], next_anchor[k]
        b_ok = b >= 0 and continuous(b, k, before_lo[k], before_hi[k])
        f_ok = f >= 0 and continuous(k, f, after_lo[k], after_hi[k])
        if f_ok and b_ok:
            pick = f if rows[f].ring_ms - rows[k].ring_ms <= rows[k].ring_ms - rows[b].ring_ms else b
        elif f_ok:
            pick = f
        elif b_ok:
            pick = b
        else:
            out[rows[k].record_id] = None
            continue
        out[rows[k].record_id] = frozen[run_of[pick]]
    return out


def _candidate(segments: tuple[Segment, ...], i: int, ring_ms: int, seen_ms: int) -> Optional[int]:
    """convert(segments[i], ring_ms) when that segment is a candidate under rules 1 to 3, else None."""
    s = segments[i]
    t = convert(s, ring_ms)
    if t > seen_ms + SEEN_SLACK_MS:                                                           # rule 1
        return None
    if ring_ms > s.hi and i + 1 < len(segments) and t >= segments[i + 1].first_unix + TOLERANCE_MS:   # rule 2
        return None
    if ring_ms < s.lo and i > 0 and t <= segments[i - 1].last_unix - TOLERANCE_MS:            # rule 3
        return None
    return t


def in_date_range(unix_ms: int) -> bool:
    return DATE_MIN_MS <= unix_ms <= DATE_MAX_MS


def date_record(table: Table, ring_ms: int, seen_ms: int, run: Optional[frozenset[int]]) -> Optional[Dated]:
    """
    The UTC time of a record (C3-E1), or None when it is undated. `run` is its entry in `bind_batch`'s result.
    A date outside `in_date_range` is undated.
    """
    dated = _date_record(table, ring_ms, seen_ms, run)
    return dated if dated is None or in_date_range(dated.unix_ms) else None


def _date_record(table: Table, ring_ms: int, seen_ms: int, run: Optional[frozenset[int]]) -> Optional[Dated]:
    """
    C3-E1 itself.

    Bound: the latest candidate among the segments of its run's anchors (ids not in the table are ignored). When
    the run has no segment in the table, or none of them is a candidate, the record is dated as unbound.
    Unbound: the latest candidate among all segments; `ambiguous` when two or more R segments were candidates.
    `approx`: dated by a phone segment.
    """
    segments = table.segments
    if run:
        own = {table.placed[("R", a)][1] for a in run if ("R", a) in table.placed}
        for i in sorted(own, reverse=True):
            t = _candidate(segments, i, ring_ms, seen_ms)
            if t is not None:
                return Dated(t, i, segments[i].kind == "P", False)
    best: Optional[tuple[int, int]] = None
    r_candidates = 0
    for i in range(len(segments)):
        t = _candidate(segments, i, ring_ms, seen_ms)
        if t is None:
            continue
        best = (i, t)
        if segments[i].kind == "R":
            r_candidates += 1
    if best is None:
        return None
    return Dated(best[1], best[0], segments[best[0]].kind == "P", r_candidates >= 2)


def _first_at_or_above(segment: Segment, unix_ms: int) -> int:
    """R segment: the smallest ring_ms whose conversion is >= unix_ms (the conversion never decreases)."""
    first, last = segment.anchors[0], segment.anchors[-1]
    if unix_ms <= first.unix_ms:
        return first.ring_ms - (first.unix_ms - unix_ms)
    if unix_ms > last.unix_ms:
        return last.ring_ms + (unix_ms - last.unix_ms)
    lo, hi = first.ring_ms, last.ring_ms                  # convert(lo) < unix_ms <= convert(hi)
    while hi - lo > 1:
        mid = (lo + hi) // 2
        if convert(segment, mid) >= unix_ms:
            hi = mid
        else:
            lo = mid
    return hi


def ring_ms_range(segment: Segment, lo_unix_ms: int, hi_unix_ms: int) -> tuple[int, int]:
    """
    Inclusive ring_ms bounds (lo, hi) such that every ring_ms with lo_unix_ms <= convert(segment, ring_ms) <=
    hi_unix_ms lies in them; lo > hi when there is none. Exact for an R segment. For a P segment the bounds are
    the hull of those values (its conversion can step back at an anchor, so values inside the bounds can convert
    outside the window); the caller dates each record precisely afterwards (F3 step 5a).
    """
    if segment.kind == "R":
        # the largest ring_ms converting to <= hi is one below the smallest converting to >= hi + 1
        return _first_at_or_above(segment, lo_unix_ms), _first_at_or_above(segment, hi_unix_ms + 1) - 1
    best_lo: Optional[int] = None
    best_hi: Optional[int] = None
    anchors = segment.anchors
    for k, a in enumerate(anchors):                       # anchor k dates (previous anchor, a]; the last, all above
        origin = a.unix_ms - a.ring_ms
        piece_lo = lo_unix_ms - origin
        piece_hi = hi_unix_ms - origin
        if k > 0:
            piece_lo = max(piece_lo, anchors[k - 1].ring_ms + 1)
        if k < len(anchors) - 1:
            piece_hi = min(piece_hi, a.ring_ms)
        if piece_lo > piece_hi:
            continue
        best_lo = piece_lo if best_lo is None else min(best_lo, piece_lo)
        best_hi = piece_hi if best_hi is None else max(best_hi, piece_hi)
    if best_lo is None:
        return 0, -1
    return best_lo, best_hi


_FULL = Change("full", (), ())
_SAME = Change("same", (), ())


def diff(old: Table, new: Table) -> Change:
    """
    C3-F2 step 2 (with amendment 14 F-2 and amendment 15 F-2 part 2), decided in this order:
    a. every anchor of `old` is in `new`; the same number of segments; each index has the same kind and first
       anchor: otherwise full.
    b. every anchor of `old` has the same `placed` value in `new`: otherwise full.
    c. each anchor kept in `new` and absent from `old`: strictly between two old anchors of its segment, an
       insert (the open range between its nearest old neighbours); after the last old anchor A of its segment, an
       append when that segment is the last R segment, or the table's last segment and a phone segment; anything
       else, full.
    d. no insert and no append: same; otherwise local.
    W of an append, for its anchors z1..zk after A: the sum over (A, z1), (z1, z2), ... of
    max(1,800,000, ring_ms distance // 50).
    """
    if len(old.segments) != len(new.segments):
        return _FULL
    for key, value in old.placed.items():
        if new.placed.get(key) != value:                  # absent (a) or placed differently (b)
            return _FULL
    for so, sn in zip(old.segments, new.segments):
        if so.kind != sn.kind or _key(so.anchors[0]) != _key(sn.anchors[0]):
            return _FULL

    may_append: set[int] = set()
    r_indexes = [i for i, s in enumerate(new.segments) if s.kind == "R"]
    if r_indexes:
        may_append.add(r_indexes[-1])
    if new.segments and new.segments[-1].kind == "P":
        may_append.add(len(new.segments) - 1)

    inserts: set[tuple[int, int]] = set()
    appends: list[tuple[Anchor, int]] = []
    for i, segment in enumerate(new.segments):
        anchors = segment.anchors
        was_old = [_key(a) in old.placed for a in anchors]
        old_positions = [j for j, o in enumerate(was_old) if o]
        if len(old_positions) == len(anchors):
            continue
        last_old = old_positions[-1]                      # exists: the first anchor is old (step a)
        previous_old = 0
        for j, a in enumerate(anchors):
            if was_old[j]:
                previous_old = j
            elif j < last_old:
                following_old = old_positions[bisect_left(old_positions, j)]
                inserts.add((anchors[previous_old].ring_ms, anchors[following_old].ring_ms))
            elif i not in may_append:
                return _FULL
        if last_old < len(anchors) - 1:
            w = sum(_tolerance(z.ring_ms - a.ring_ms) for a, z in zip(anchors[last_old:], anchors[last_old + 1:]))
            appends.append((anchors[last_old], w))
    if not inserts and not appends:
        return _SAME
    return Change("local", tuple(sorted(inserts)), tuple(appends))
