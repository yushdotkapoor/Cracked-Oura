// WP-D: far-future and corrupt records (audit critic-far-future-record-cursor-1 to -4). A record more than 180
// days above the one before it is skipped, not damage, after one repeat of its fetch; the anchor never comes
// from the first record of a fetch; and `ff_at_top` is not learned from a marker that only one fetch delivered.

import XCTest
@testable import RingCore

final class DrainFarFutureTests: XCTestCase {
    private static let hour: UInt64 = 3_600_000
    private static let step: UInt64 = 1_200_000
    private static let top: UInt64 = (1 << 53) - 1

    /// A fetch answer delivering `records` with result 00.
    private static func answer(_ records: [SimRing.Stored]) -> SimRing.FetchMode {
        let n = records.count
        return .notifications(SimRing.chunks(records, size: 240)
            + [[0x2f, 0x0a, 0x42, UInt8(n & 0xff), UInt8(n >> 8 & 0xff), 100] + littleEndianBytes(0, count: 4) + [0x00, 0x00]])
    }

    /// What `ring` would deliver from `start` if `store` were its buffer.
    private static func delivered(_ store: [SimRing.Stored], from start: UInt64, _ ring: SimRing) -> [SimRing.Stored] {
        switch ring.order {
        case .filter: return Array(store.filter { $0.ringMs >= start }.prefix(ring.perFetch))
        case .storageOrder:
            guard let first = store.firstIndex(where: { $0.ringMs >= start }) else { return [] }
            return Array(store[first...].prefix(ring.perFetch))
        }
    }

    /// The `n`th fetch (from 1) delivers its record at `index` (nil: the last) moved to `ringMs(old)`: damage in
    /// transit, the ring's buffer unchanged.
    private static func corrupt(_ ring: SimRing, fetch n: Int, index: Int?, _ ringMs: @escaping (UInt64) -> UInt64) {
        ring.fetchMode = { k, start in
            guard k == n else { return .normal }
            var recs = ring.selected(from: start)
            guard !recs.isEmpty else { return .normal }
            let i = index ?? recs.count - 1
            let r = recs[i]
            recs[i] = SimRing.Stored(ringMs: ringMs(r.ringMs), tag: r.tag, uid: r.uid, body: r.body)
            return answer(recs)
        }
    }

    private static func anchors(_ w: DrainWorld) -> [UInt64] {
        w.batches().compactMap { ($0.anchor?["ring_ms"] as? NSNumber)?.uint64Value }
    }

    // MARK: critic-far-future-record-cursor-1: a far-future record that repeats at one cursor

    /// The acceptance test of WP-D: a far-future record stored on the ring right after the marker comes back in
    /// every fetch from that cursor, and in a re-read from 0. Before WP-D each such fetch was damaged: the drain
    /// paused, Resume failed again, and re-pairing hit it again. Now the records after it seal in the very
    /// session that meets it (N = 1), with no drain pause, and the record itself is never sealed.
    func testAStoredFarFutureRecordIsSkippedAndTheLaterRecordsSeal() {
        for order in [SimRing.Order.filter, .storageOrder] {
            for jump: UInt64 in [15_552_000_001, 1_000_000_000_000, 0] {   // 0: the record at 2^53 - 1
                let label = "\(order), jump \(jump)"
                let w = DrainWorld()
                let ring = w.ring
                ring.order = order
                ring.add(6, step: Self.step)
                XCTAssertEqual(w.session(), .ok, label)
                w.upload()
                let at = ring.store.count
                let badUid: UInt32 = 0x7fff_0000
                let badMs = jump == 0 ? Self.top : ring.store.last!.ringMs + jump
                let bad = SimRing.Stored(ringMs: badMs, tag: 0x60, uid: badUid, body: [0xbb] + littleEndianBytes(UInt64(badUid), count: 4))
                ring.fetchMode = { _, start in
                    var store = ring.store
                    store.insert(bad, at: at)
                    return Self.answer(Self.delivered(store, from: start, ring))
                }
                for n in 1 ... 3 {
                    w.pass(Self.hour)
                    ring.add(3, step: Self.step)
                    XCTAssertEqual(w.session(), .ok, "\(label), session \(n)")
                    w.upload()
                    XCTAssertEqual(w.neverUploaded.map(\.uid), [], "\(label): the records after it seal in session \(n)")
                }
                XCTAssertNil(w.state.drainPause, label)
                XCTAssertEqual(w.ringState.damagedStreak, 0, label)
                XCTAssertFalse(w.sealedRecords().contains { SimRing.uid(ofBody: $0.body) == badUid }, label)
                XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs, label)
                XCTAssertEqual(w.log.count(containing: "fetch: 1 skipped, more than 180 days above the record before"), 1, label)
                XCTAssertEqual(w.log.count(containing: "fetch summary n"), 0, "n counts the skipped record: \(label)")
                XCTAssertTrue(Self.anchors(w).allSatisfy { $0 < badMs }, label)
                XCTAssertFalse(w.ringState.ownClockMissed, label)
                // Re-pairing (a ring entry from 0) meets it again, and skips it again.
                w.setRing { $0.cursorMs = 0; $0.marker = nil }
                XCTAssertEqual(w.session(), .ok, label)
                XCTAssertEqual(w.log.count(containing: "fetch: 1 skipped, more than 180 days above the record before"), 2, label)
                XCTAssertFalse(w.sealedRecords().contains { SimRing.uid(ofBody: $0.body) == badUid }, label)
                XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs, label)
            }
        }
    }

    /// A jump in transit is read again: the repeat delivers the true record, nothing is skipped or lost.
    func testAJumpInTransitIsReadAgainAndNothingIsLost() {
        let w = DrainWorld()
        let ring = w.ring
        ring.add(5)
        Self.corrupt(ring, fetch: 1, index: 2) { $0 + 200 * 86_400_000 }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(Array(ring.fetchStarts.prefix(2)), [0, 0])
        XCTAssertEqual(w.log.count(containing: "fetch: 1 more than 180 days above the record before; fetching again"), 1)
        XCTAssertEqual(w.log.count(containing: "skipped"), 0)
        XCTAssertEqual(w.sealedRecords().map(\.ringMs), ring.store.map(\.ringMs))
    }

    // MARK: critic-far-future-record-cursor-2 and -4: a lone or first far-future record, the FINAL anchor

    /// The acceptance test of WP-D's anchor half: a lone first record at 2^53 - 1 (here stored, so every
    /// fetch delivers it) yields no FINAL anchor.
    func testALoneFirstRecordAt2Pow53Minus1YieldsNoAnchor() {
        let w = DrainWorld()
        w.ring.logsClock = { _ in false }   // the ring holds that record and nothing else
        w.ring.add(1, step: Self.top)
        XCTAssertEqual(w.ring.store.map(\.ringMs), [Self.top])
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.sealedRecords().map(\.ringMs), [Self.top])
        let final = w.batches().last!
        XCTAssertTrue(final.isFinal)
        XCTAssertNil(final.anchor)
    }

    /// The first record of a fetch from 0 corrupted in transit, alone (the ring's own 0x42) or followed by
    /// others: no anchor at it, no flag learned from it, the cursor on the newest true record, and the next
    /// session an ordinary one.
    func testAFirstFarFutureRecordInTransitTeachesNothing() {
        let shifts: [(UInt64) -> UInt64] = [{ _ in Self.top }, { $0 + 10_000_000_000 }]
        for emptyIsFF in [true, false] {
            for earlier in [0, 3] {
                for corrupt in shifts {
                    let w = DrainWorld()
                    let ring = w.ring
                    ring.emptyIsFF = emptyIsFF
                    ring.add(earlier)
                    Self.corrupt(ring, fetch: 1, index: 0, corrupt)
                    let label = "emptyIsFF \(emptyIsFF), \(earlier) before the own 0x42, to \(corrupt(1000))"
                    XCTAssertEqual(w.session(), .ok, label)
                    let s = w.ringState
                    XCTAssertFalse(s.ffAtTop, label)
                    XCTAssertFalse(s.ownClockMissed, label)
                    XCTAssertEqual(s.cursorMs, ring.store.last!.ringMs, label)
                    let real = Set(ring.store.map(\.ringMs))
                    XCTAssertTrue(Self.anchors(w).allSatisfy(real.contains), "\(label): \(Self.anchors(w))")
                    w.upload()
                    w.pass(Self.hour)
                    ring.add(3)
                    let lines = w.log.lines.count
                    XCTAssertEqual(w.session(), .ok, label)
                    XCTAssertEqual(w.rebases(in: Array(w.log.lines[lines...])), 0, label)
                    XCTAssertEqual(Self.anchors(w).last, ring.store.last!.ringMs, label)
                    w.upload()
                    XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
                }
            }
        }
    }

    /// The last record of a session's first fetch from 0 corrupted in transit under 180 days ahead (the
    /// verifier's VERIFY-3): every anchor sent is at a ring_ms the ring wrote.
    func testAFarFutureFinalAnchorIsNeverSent() {
        for emptyIsFF in [true, false] {
            let w = DrainWorld()
            let ring = w.ring
            ring.emptyIsFF = emptyIsFF
            ring.add(6, step: Self.step)
            Self.corrupt(ring, fetch: 1, index: nil) { $0 + 10_000_000_000 }
            for _ in 0 ..< 4 {
                XCTAssertEqual(w.session(), .ok)
                w.upload()
                w.pass(Self.hour)
                ring.add(3, step: Self.step)
            }
            let real = Set(ring.store.map(\.ringMs))
            XCTAssertFalse(Self.anchors(w).isEmpty)
            XCTAssertTrue(Self.anchors(w).allSatisfy(real.contains), "emptyIsFF \(emptyIsFF): \(Self.anchors(w))")
            XCTAssertFalse(w.ringState.ffAtTop)
            XCTAssertFalse(w.ringState.ownClockMissed)
        }
    }

    // MARK: critic-far-future-record-cursor-3: a corrupt last record under 180 days ahead

    /// A session with a marker whose last record arrives 1e10 ms (about 116 days) ahead, in transit. Before
    /// WP-D the cursor stayed there: on a ring answering ff, `ff_at_top` was learned from it and the next
    /// session's clock rule set `own_clock_missed` for good. Now the same session re-reads: the cursor ends on
    /// the newest true record, no flag is set, and a counter restart later is still found by the clock rule.
    func testACorruptLastRecordUnder180DaysAheadSetsNoFlag() {
        for emptyIsFF in [true, false] {
            let label = "emptyIsFF \(emptyIsFF)"
            let w = DrainWorld()
            let ring = w.ring
            ring.emptyIsFF = emptyIsFF
            ring.add(6, step: Self.step)
            for _ in 0 ..< 3 {
                w.session()
                w.upload()
                w.pass(Self.hour)
                ring.add(3, step: Self.step)
            }
            XCTAssertNotNil(w.ringState.marker, label)
            XCTAssertTrue(w.ringState.clockRecordKnown, label)
            Self.corrupt(ring, fetch: ring.fetchStarts.count + 1, index: nil) { $0 + 10_000_000_000 }
            let lines = w.log.lines.count
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(w.log.lines[lines...].filter { $0.contains("drain: rebase: marker lost") }.count, 1, label)
            XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs, "\(label): the cursor is not past the data")
            XCTAssertFalse(w.ringState.ffAtTop, label)
            XCTAssertFalse(w.ringState.ownClockMissed, label)
            for _ in 0 ..< 4 {
                w.upload()
                w.pass(Self.hour)
                ring.add(3, step: Self.step)
                XCTAssertEqual(w.session(), .ok, label)
            }
            w.upload()
            XCTAssertEqual(w.log.count(containing: "rebase: own clock record missing"), 0, label)
            XCTAssertFalse(w.ringState.ownClockMissed, label)
            let real = Set(ring.store.map(\.ringMs))
            XCTAssertTrue(Self.anchors(w).allSatisfy(real.contains), "\(label): \(Self.anchors(w))")
            XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
            // The clock signal is still there for a counter restart (the best case: nothing new before it).
            w.pass(Self.hour)
            ring.reboot()
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(w.log.count(containing: "rebase: own clock record missing"), 1, label)
        }
    }
}
