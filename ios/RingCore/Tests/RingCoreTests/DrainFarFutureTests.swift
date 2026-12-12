// WP-D: far-future and corrupt records (audit critic-far-future-record-cursor-1 to -4). A record more than 180
// days above every ring_ms its fetch delivered before it is skipped, not damage, after one repeat of its fetch,
// and so is a delta from it; the anchor never comes from the first record of a fetch, nor from a fetch that
// skipped; and `ff_at_top` is learned from a marker only one fetch delivered only after that fetch is made again.
//
// The vector in testTheReferenceRing5TailIsRejected is the tail of a physical Ring 5 drain from the tests of
// open_oura (crates/oura-link/src/history.rs, test rejects_cursor_poison_from_physical_ring_5_vector), used here
// as test data under its licence:
//
//   MIT License
//
//   Copyright (c) 2026 Thomas Marchand
//
//   Permission is hereby granted, free of charge, to any person obtaining a copy
//   of this software and associated documentation files (the "Software"), to deal
//   in the Software without restriction, including without limitation the rights
//   to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//   copies of the Software, and to permit persons to whom the Software is
//   furnished to do so, subject to the following conditions:
//
//   The above copyright notice and this permission notice shall be included in all
//   copies or substantial portions of the Software.
//
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//   IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//   FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//   AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//   LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//   OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//   SOFTWARE.

import XCTest
@testable import RingCore

final class DrainFarFutureTests: XCTestCase {
    private static let hour: UInt64 = 3_600_000
    private static let step: UInt64 = 1_200_000
    private static let top: UInt64 = (1 << 53) - 1

    /// A fetch answer delivering `records` with `result`.
    private static func answer(_ records: [SimRing.Stored], result: UInt8 = 0x00) -> SimRing.FetchMode {
        let n = records.count
        return .notifications(SimRing.chunks(records, size: 240)
            + [[0x2f, 0x0a, 0x42, UInt8(n & 0xff), UInt8(n >> 8 & 0xff), 100] + littleEndianBytes(0, count: 4) + [0x00, result]])
    }

    /// What `ring` would deliver from `start` if `store` were its buffer.
    private static func delivered(_ store: [SimRing.Stored], from start: UInt64, _ ring: SimRing) -> [SimRing.Stored] {
        switch ring.order {
        case .filter: return Array(store.filter { $0.ringMs >= start }.prefix(ring.perFetch))
        case .storageOrder:
            guard let first = store.firstIndex(where: { $0.ringMs >= start }) else { return [] }
            return Array(store[first...].prefix(ring.perFetch))
        case .sorted:
            return Array(store.enumerated().filter { $0.element.ringMs >= start }
                .sorted { ($0.element.ringMs, $0.offset) < ($1.element.ringMs, $1.offset) }.map(\.element).prefix(ring.perFetch))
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
                XCTAssertEqual(w.log.count(containing: "fetch: 1 skipped, more than 180 days above the records before"), 1, label)
                XCTAssertEqual(w.log.count(containing: "fetch summary n"), 0, "n counts the skipped record: \(label)")
                XCTAssertTrue(Self.anchors(w).allSatisfy { $0 < badMs }, label)
                XCTAssertFalse(w.ringState.ownClockMissed, label)
                // Re-pairing (a ring entry from 0) meets it again, and skips it again.
                w.setRing { $0.cursorMs = 0; $0.marker = nil }
                XCTAssertEqual(w.session(), .ok, label)
                XCTAssertEqual(w.log.count(containing: "fetch: 1 skipped, more than 180 days above the records before"), 2, label)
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
        XCTAssertEqual(w.log.count(containing: "fetch: 1 more than 180 days above the records before; fetching again"), 1)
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
    /// session's clock rule set `own_clock_missed` for good. Now the same session reads again: a ring answering
    /// ff gets the accepting fetch made once more, which does not deliver that record, so the drain goes back to
    /// the marker before it; a ring answering 00 rebases as before. Either way the cursor ends on the newest true
    /// record, no flag is set, and a counter restart later is still found by the clock rule.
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
            let reread = emptyIsFF ? "drain: ff at the top: the marker's record was not delivered again" : "drain: rebase: marker lost"
            XCTAssertEqual(w.log.lines[lines...].filter { $0.contains(reread) }.count, 1, label)
            XCTAssertEqual(w.rebases(in: Array(w.log.lines[lines...])), emptyIsFF ? 0 : 1, label)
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
    /// The same on a ring that already learned `ff_at_top` (the review's residual 2). Before, the ff row went
    /// straight to FRESH on the corrupt marker: FINAL's anchor was at its ring_ms, the cursor stayed above the
    /// data, and on a ring logging the clock the next session set `own_clock_missed` for good. Now the accepting
    /// fetch is made again here too, and the drain goes back to the marker before the corrupt record.
    func testOnARingThatLearnedTheTopACorruptLastRecordIsFetchedAgain() {
        for logs in [false, true] {
            let label = "logs \(logs)"
            let w = DrainWorld()
            let ring = w.ring
            ring.emptyIsFF = true
            ring.logsClock = { _ in logs }
            ring.add(6, step: Self.step)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            w.setRing { $0.ffAtTop = true }
            w.pass(Self.hour)
            ring.add(3, step: Self.step)
            Self.corrupt(ring, fetch: ring.fetchStarts.count + 1, index: nil) { $0 + 10_000_000_000 }
            let lines = w.log.lines.count
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            XCTAssertEqual(w.log.lines[lines...].filter { $0.contains("ff at the top: the marker's record was not delivered again") }.count, 1, label)
            XCTAssertEqual(Self.anchors(w).last, ring.store.last!.ringMs, "\(label): the anchor is the true top")
            XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs, label)
            XCTAssertFalse(w.ringState.ownClockMissed, label)
            w.pass(Self.hour)
            ring.add(2, step: Self.step)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            XCTAssertEqual(Self.anchors(w).last, ring.store.last!.ringMs, label)
            XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs, label)
            XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
            XCTAssertFalse(w.ringState.ownClockMissed, label)
            XCTAssertEqual(w.log.count(containing: "rebase"), 0, label)
        }
    }

    /// The review's P10: one fetch delivers an extra record that is not on the ring, 1e10 ms above its last one.
    /// The fetch made again does not deliver it, so the drain goes back to the marker before it, and the anchor
    /// that ACCEPT took from it goes back too. Before, FINAL anchored at the extra record's ring_ms.
    func testARollbackAlsoTakesBackTheAnchor() {
        for steady in [false, true] {
            for learned in [false, true] {
                let label = "steady \(steady), learned \(learned)"
                let w = DrainWorld()
                let ring = w.ring
                ring.emptyIsFF = true
                ring.logsClock = { _ in false }
                ring.add(6, step: Self.step)
                if steady {
                    XCTAssertEqual(w.session(), .ok, label)
                    w.upload()
                    w.pass(Self.hour)
                    ring.add(3, step: Self.step)
                }
                if learned { w.setRing { $0.ffAtTop = true } }
                let extraMs = ring.store.last!.ringMs + 10_000_000_000
                let extra = SimRing.Stored(ringMs: extraMs, tag: 0x60, uid: 0x7ff0_0001,
                                           body: [0xcc] + littleEndianBytes(0x7ff0_0001, count: 4))
                let k = ring.fetchStarts.count + 1
                ring.fetchMode = { i, start in i == k ? Self.answer(ring.selected(from: start) + [extra]) : .normal }
                let anchorsBefore = Self.anchors(w)
                let newDataBefore = w.ringState.lastNewDataMs
                XCTAssertEqual(w.session(), .ok, label)
                // The true records of that ACCEPT keep their evidence (a found marker only: steady).
                XCTAssertEqual(w.ringState.lastNewDataMs > newDataBefore, steady, label)
                w.upload()
                XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1, label)
                XCTAssertEqual(Self.anchors(w), anchorsBefore, "\(label): no anchor from the ACCEPT that was taken back")
                XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs, label)
                w.pass(Self.hour)
                ring.add(2, step: Self.step)
                XCTAssertEqual(w.session(), .ok, label)
                w.upload()
                XCTAssertEqual(Self.anchors(w).last, ring.store.last!.ringMs, label)
                XCTAssertFalse(Self.anchors(w).contains(extraMs), label)
                XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
            }
        }
    }

    /// Round 3 item 8 (the review's P17): a session of several fetches, 4 records a fetch, whose last accepting
    /// fetch skips a stored far-future record. That fetch gives no anchor, and the first fetch's pair is not sent
    /// either: its last record lay 40 minutes below the top at its summary time.
    func testAnAnchorComesOnlyFromTheLastAcceptingFetch() {
        for storage in [false, true] {
            let label = "storage order \(storage)"
            let w = DrainWorld()
            let ring = w.ring
            ring.logsClock = { _ in false }
            ring.order = storage ? .storageOrder : .filter
            ring.perFetch = 4
            ring.add(6, step: Self.step)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            w.pass(Self.hour)
            ring.add(3, step: Self.step)
            let at = ring.store.count
            ring.add(2, step: Self.step)
            let bad = SimRing.Stored(ringMs: ring.store.last!.ringMs + 1_000_000_000_000, tag: 0x60, uid: 0x7fff_0000,
                                     body: [0xbb] + littleEndianBytes(UInt64(0x7fff_0000), count: 4))
            ring.fetchMode = { _, start in
                var store = ring.store
                store.insert(bad, at: at)
                return Self.answer(Self.delivered(store, from: start, ring))
            }
            let before = Self.anchors(w)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            XCTAssertEqual(Self.anchors(w), before, "\(label): no anchor from this session")
            XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs, label)
            XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
        }
    }

    /// Round 4 item 18: the first fetch stops at the event cap (4 records here) right below the first envelope after
    /// an idle gap of more than 180 days. The next fetch skips that envelope and has nothing new. Before, FINAL sent
    /// the capped fetch's pair, whose summary time lies the whole gap above its record; now no anchor.
    func testAnEmptyFetchThatSkippedClearsAnEarlierFetchsAnchor() {
        let w = DrainWorld()
        let ring = w.ring
        ring.logsClock = { _ in false }
        ring.add(6, step: Self.step)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        ring.perFetch = 4
        ring.add(3, step: Self.step)
        let below = ring.store.last!.ringMs
        ring.add(1, step: 200 * 86_400_000)
        ring.add(2, step: 300_000)
        w.pass(Self.hour)
        let before = Self.anchors(w)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        XCTAssertEqual(w.log.count(containing: "skipped, more than 180 days above"), 1)
        XCTAssertEqual(w.log.count(containing: "stopping before"), 0)
        XCTAssertEqual(w.ringState.cursorMs, below)
        XCTAssertEqual(Self.anchors(w), before, "no anchor from the capped fetch")
    }

    /// Round 3 item 1 addendum: when the record taken back was its ACCEPT's only new record, that ACCEPT's
    /// evidence goes back too. `accepted_any` and `last_evidence_ms` back, so the 6-hour rule still rebases a
    /// ring quiet for 7 hours; `unreachable_suspected` and `last_new_data_ms` back as they were.
    func testARollbackOfTheOnlyNewRecordTakesBackItsEvidence() {
        for quiet in [true, false] {
            let label = "quiet \(quiet)"
            let w = DrainWorld()
            let ring = w.ring
            ring.emptyIsFF = true
            ring.logsClock = { _ in false }
            ring.add(6, step: Self.step)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            if !quiet { w.setRing { $0.unreachableSuspected = true } }
            w.pass(quiet ? 7 * Self.hour : Self.hour)
            let before = w.ringState
            let extra = SimRing.Stored(ringMs: ring.store.last!.ringMs + 10_000_000_000, tag: 0x60, uid: 0x7ff0_0001,
                                       body: [0xcc] + littleEndianBytes(0x7ff0_0001, count: 4))
            let k = ring.fetchStarts.count + 1
            ring.fetchMode = { i, start in i == k ? Self.answer(ring.selected(from: start) + [extra]) : .normal }
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1, label)
            XCTAssertEqual(w.log.count(containing: "rebase: nothing for 6 hours"), quiet ? 1 : 0, label)
            XCTAssertEqual(w.ringState.lastNewDataMs, before.lastNewDataMs, label)
            if !quiet {
                XCTAssertEqual(w.ringState.lastEvidenceMs, before.lastEvidenceMs, label)
                XCTAssertTrue(w.ringState.unreachableSuspected, label)
            }
        }
    }

    /// Round 4 item 16 (the review's R20): the ACCEPT taken back also took the session's own 0x42, which shows the
    /// ring reachable, so `unreachable_suspected` stays cleared after the rollback. This matters where nothing else
    /// clears it: the rest is only own 0x42 records, or a replay, or no marker was found. Neither time moves.
    func testARollbackKeepsUnreachableClearedByItsOwnClockRecord() {
        for shape in ["own only", "replay", "no marker"] {
            let label = shape
            let w = DrainWorld()
            let ring = w.ring
            ring.emptyIsFF = true
            ring.add(6, step: Self.step)
            if shape != "no marker" {
                XCTAssertEqual(w.session(), .ok, label)
                w.upload()
                w.pass(Self.hour)
                if shape == "replay" { ring.add(3, step: Self.step) }
            }
            w.setRing {
                $0.unreachableSuspected = true
                if shape == "replay" { $0.replaying = true }
            }
            let before = w.ringState
            let extra = SimRing.Stored(ringMs: ring.store.last!.ringMs + 10_000_000_000, tag: 0x60, uid: 0x7ff0_0001,
                                       body: [0xcc] + littleEndianBytes(0x7ff0_0001, count: 4))
            let k = ring.fetchStarts.count + 1
            ring.fetchMode = { i, start in i == k ? Self.answer(ring.selected(from: start) + [extra]) : .normal }
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1, label)
            XCTAssertFalse(w.ringState.unreachableSuspected, label)
            XCTAssertEqual(w.ringState.lastNewDataMs, before.lastNewDataMs, label)
            XCTAssertEqual(w.ringState.lastEvidenceMs, before.lastEvidenceMs, label)
        }
    }

    /// Round 3 item 1 addendum: the ACCEPT taken back also took true records, so `accepted_any` stays. On a ring
    /// whose clock record is known but missing in this session, FRESH takes the row for a session that accepted
    /// records (`own_clock_missed`), not the clock rule's rebase.
    func testARollbackKeepsAcceptedAnyForTheTrueRecordsOfItsAccept() {
        let w = DrainWorld()
        let ring = w.ring
        ring.emptyIsFF = true
        ring.add(6, step: Self.step)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        XCTAssertTrue(w.ringState.clockRecordKnown)
        ring.logsClock = { _ in false }
        w.pass(Self.hour)
        ring.add(3, step: Self.step)
        let extra = SimRing.Stored(ringMs: ring.store.last!.ringMs + 10_000_000_000, tag: 0x60, uid: 0x7ff0_0001,
                                   body: [0xcc] + littleEndianBytes(0x7ff0_0001, count: 4))
        let k = ring.fetchStarts.count + 1
        ring.fetchMode = { i, start in i == k ? Self.answer(ring.selected(from: start) + [extra]) : .normal }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1)
        XCTAssertEqual(w.log.count(containing: "rebase"), 0)
        XCTAssertTrue(w.ringState.ownClockMissed)
    }

    /// Round 3 item 10: the rollback persists the marker before the spurious record, below records the
    /// rolled-back ACCEPT sealed, and sets `replaying` until a marker past it is committed. Either the commit
    /// after it fails, or the session ends with no marker past it (the back-off answered ff and the ff row
    /// learned the top). Then the next session reads those records again as a replay, with no evidence and no
    /// anchor on them, though the ring was idle. Before, it took them as new data and anchored on an old record.
    func testARollbackKeepsReplayingUntilAMarkerPastItIsCommitted() {
        for commitFails in [true, false] {
            let label = "commit fails \(commitFails)"
            let w = DrainWorld()
            let ring = w.ring
            ring.emptyIsFF = true
            ring.logsClock = { _ in false }
            ring.add(6, step: Self.step)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            w.pass(Self.hour)
            ring.add(3, step: Self.step)
            let extra = SimRing.Stored(ringMs: ring.store.last!.ringMs + 10_000_000_000, tag: 0x60, uid: 0x7ff0_0001,
                                       body: [0xcc] + littleEndianBytes(0x7ff0_0001, count: 4))
            let k = ring.fetchStarts.count + 1
            ring.fetchMode = { i, start in
                switch i - k {
                case 0: return Self.answer(ring.selected(from: start) + [extra])
                case 4 where !commitFails: return Self.answer(Array(ring.selected(from: start).dropFirst()))
                case 5, 6: return commitFails ? .normal : .ff
                default: return .normal
                }
            }
            if commitFails {
                w.log.onNote = { if $0.contains("was not delivered again") { w.files.failNextMutation = true } }
            }
            XCTAssertEqual(w.session(), commitFails ? .error(reason: "state commit failed") : .ok, label)
            w.log.onNote = nil
            XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1, label)
            XCTAssertTrue(w.ringState.replaying, label)
            w.upload()
            ring.fetchMode = { _, _ in .normal }
            w.pass(Self.hour)
            let anchorsBefore = Self.anchors(w)
            let newDataBefore = w.ringState.lastNewDataMs
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(w.ringState.lastNewDataMs, newDataBefore, "\(label): a replay moves no evidence")
            w.upload()
            XCTAssertEqual(Self.anchors(w), anchorsBefore, "\(label): no anchor on an old record")
            XCTAssertFalse(w.ringState.replaying, "\(label): the replay ended at the top")
            w.pass(Self.hour)
            ring.add(2, step: Self.step)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            XCTAssertEqual(Self.anchors(w).last, ring.store.last!.ringMs, label)
            XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
        }
    }

    /// Round 3 item 10: the fetch made again also delivers a record written since, so the ACCEPT after the
    /// rollback commits a marker past it, and with it clears the `replaying` the rollback set: that record is
    /// new data, with its evidence (the spurious one was the only other new record).
    func testTheAcceptAfterARollbackClearsItsReplaying() {
        let w = DrainWorld()
        let ring = w.ring
        ring.emptyIsFF = true
        ring.logsClock = { _ in false }
        ring.add(6, step: Self.step)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        w.pass(Self.hour)
        let newDataBefore = w.ringState.lastNewDataMs
        let extra = SimRing.Stored(ringMs: ring.store.last!.ringMs + 10_000_000_000, tag: 0x60, uid: 0x7ff0_0001,
                                   body: [0xcc] + littleEndianBytes(0x7ff0_0001, count: 4))
        let k = ring.fetchStarts.count + 1
        ring.fetchMode = { i, start in
            if i - k == 4 { ring.add(1, step: Self.step) }   // written before the fetch made again
            return i == k ? Self.answer(ring.selected(from: start) + [extra]) : .normal
        }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1)
        XCTAssertGreaterThan(w.ringState.lastNewDataMs, newDataBefore)
        XCTAssertFalse(w.ringState.replaying)
        w.upload()
        XCTAssertEqual(Self.anchors(w).last, ring.store.last!.ringMs)
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
    }

    /// Round 3 item 10: a rebase after a rollback starts a replay, whose `replaying` is the rebase's: the
    /// replay's ACCEPT leaves it set. Here the replay does not reach the top (the marker is lost again).
    func testARebaseAfterARollbackKeepsItsReplay() {
        let w = DrainWorld()
        let ring = w.ring
        ring.emptyIsFF = true
        ring.logsClock = { _ in false }
        ring.add(6, step: Self.step)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        w.pass(Self.hour)
        ring.add(3, step: Self.step)
        let extra = SimRing.Stored(ringMs: ring.store.last!.ringMs + 10_000_000_000, tag: 0x60, uid: 0x7ff0_0001,
                                   body: [0xcc] + littleEndianBytes(0x7ff0_0001, count: 4))
        let k = ring.fetchStarts.count + 1
        ring.fetchMode = { i, start in
            switch i - k {
            case 0: return Self.answer(ring.selected(from: start) + [extra])
            case 4: return Self.answer(Array(ring.selected(from: start).dropFirst()))   // the old marker dropped too
            case 5, 6, 8...: return .result(0x00)   // the marker lost: a rebase, and after the replay again
            default: return .normal
            }
        }
        XCTAssertEqual(w.session(), .error(reason: "marker lost"))
        XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1)
        XCTAssertEqual(w.log.count(containing: "rebase: marker lost"), 1)
        XCTAssertTrue(w.ringState.replaying)
    }

    /// Item 20 (the review's P21): read 1 skips a transit copy; the repeat accepts a spurious last record; the fetch
    /// made again goes back to the marker, and there either a record right after it jumps in transit (the ACCEPT is
    /// cut at the marker) or it delivers the marker alone (its later envelopes lost in transit). Nothing is new and
    /// the marker did not move past the rollback, so `replaying` stays, at the commit and at FINAL: the next session
    /// reads the records the rolled-back ACCEPT sealed as a replay. Before, it took them as new data and anchored on
    /// the last of them, an old record.
    func testARollbackThenNothingPastTheOldMarkerKeepsReplaying() {
        for cut in [true, false] {
            let label = cut ? "cut" : "the marker alone"
            let w = DrainWorld()
            let ring = w.ring
            ring.emptyIsFF = true
            ring.logsClock = { _ in false }
            ring.add(6, step: Self.step)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            w.pass(Self.hour)
            ring.add(3, step: Self.step)
            let markerMs = w.ringState.cursorMs
            let k = ring.fetchStarts.count + 1
            let far = { (r: SimRing.Stored) in SimRing.Stored(ringMs: r.ringMs + 1_000_000_000_000, tag: r.tag, uid: r.uid, body: r.body) }
            let extra = SimRing.Stored(ringMs: ring.store.last!.ringMs + 10_000_000_000, tag: 0x60, uid: 0x7ff0_0001,
                                       body: [0xcc] + littleEndianBytes(0x7ff0_0001, count: 4))
            ring.fetchMode = { i, start in
                var recs = ring.selected(from: start)
                switch i - k {
                case 0: recs[recs.count - 1] = far(recs[recs.count - 1])   // read 1: the last record jumps in transit
                case 1: recs.append(extra)                                  // the repeat: a spurious last record
                case 5 where cut: recs[1] = far(recs[1])                    // the fetch made again
                case 5: recs = Array(recs.prefix(1))
                default: return .normal
                }
                return Self.answer(recs)
            }
            let anchors = Self.anchors(w)
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(w.log.count(containing: "the marker's record was not delivered again"), 1, label)
            XCTAssertEqual(w.log.count(containing: "stopping before a record only the repeat skipped"), cut ? 1 : 0, label)
            XCTAssertEqual(w.ringState.cursorMs, markerMs, label)
            XCTAssertTrue(w.ringState.replaying, "\(label): the marker never moved past the rollback")
            w.upload()
            ring.fetchMode = { _, _ in .normal }
            w.pass(Self.hour)
            let newDataBefore = w.ringState.lastNewDataMs
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(w.ringState.lastNewDataMs, newDataBefore, "\(label): a replay moves no evidence")
            XCTAssertFalse(w.ringState.replaying, "\(label): the replay ended at the top")
            w.upload()
            XCTAssertEqual(Self.anchors(w), anchors, "\(label): no anchor on an old record")
            w.pass(Self.hour)
            ring.add(2, step: Self.step)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            XCTAssertEqual(Self.anchors(w).last, ring.store.last!.ringMs, label)
            XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
        }
    }

    /// Round 4 item 15 (the review's R18): a rollback during a replay an earlier session left unfinished (it read
    /// up to the top, then the link was lost before FINAL). The `replaying` is that replay's, so the ACCEPT after
    /// the rollback, which commits a marker past it, does not end it: no evidence from it, and when the session
    /// dies right after, the next session still reads as a replay.
    func testARollbackDuringAReplayLeavesItsReplaying() {
        let w = DrainWorld()
        let ring = w.ring
        ring.emptyIsFF = true
        ring.logsClock = { _ in false }
        ring.add(6, step: Self.step)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        w.setRing { $0.replaying = true }
        w.pass(Self.hour)
        ring.add(3, step: Self.step)
        let newDataBefore = w.ringState.lastNewDataMs
        let extra = SimRing.Stored(ringMs: ring.store.last!.ringMs + 10_000_000_000, tag: 0x60, uid: 0x7ff0_0001,
                                   body: [0xcc] + littleEndianBytes(0x7ff0_0001, count: 4))
        let k = ring.fetchStarts.count + 1
        ring.fetchMode = { i, start in
            switch i - k {
            case 0: return Self.answer(ring.selected(from: start) + [extra])
            case 4: ring.add(1, step: Self.step); return .normal   // the fetch made again, with a record written since
            case 5: return .silence
            default: return .normal
            }
        }
        XCTAssertEqual(w.session(), .error(reason: "fetch timed out"))
        XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1)
        XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs, "the ACCEPT after the rollback committed")
        XCTAssertTrue(w.ringState.replaying)
        XCTAssertEqual(w.ringState.lastNewDataMs, newDataBefore, "a replay moves no evidence")
        w.upload()
        ring.fetchMode = { _, _ in .normal }
        w.pass(Self.hour)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        XCTAssertFalse(w.ringState.replaying)
        w.pass(Self.hour)
        ring.add(2, step: Self.step)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        XCTAssertEqual(Self.anchors(w).last, ring.store.last!.ringMs)
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
    }

    /// Round 3 item 5 (N3): the rollback takes the cursor back too. The fetch made again drops the old marker's
    /// record as well, so the drain backs off from the cursor: from the old marker, not from the record taken back.
    func testARollbackTakesTheCursorBack() {
        let w = DrainWorld()
        let ring = w.ring
        ring.emptyIsFF = true
        ring.logsClock = { _ in false }
        ring.add(6, step: Self.step)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        w.pass(Self.hour)
        ring.add(3, step: Self.step)
        let markerMs = w.ringState.cursorMs
        let extra = SimRing.Stored(ringMs: ring.store.last!.ringMs + 10_000_000_000, tag: 0x60, uid: 0x7ff0_0001,
                                   body: [0xcc] + littleEndianBytes(0x7ff0_0001, count: 4))
        let k = ring.fetchStarts.count + 1
        ring.fetchMode = { i, start in
            switch i - k {
            case 0: return Self.answer(ring.selected(from: start) + [extra])
            case 4: return Self.answer(Array(ring.selected(from: start).dropFirst()))   // the fetch made again
            default: return .normal
            }
        }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1)
        XCTAssertEqual(Array(ring.fetchStarts[(k + 3)...]), [markerMs, markerMs - 100], "the back-off starts from the old marker")
        XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs)
        w.upload()
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
    }

    /// Round 3 item 9 (replacing item 5's N2), as round 4 item 14 and WP-D2 (audit drain-8) changed it: the fetch
    /// made again answers with no record. 00 and ff alike prove nothing about the top: the ring delivered records
    /// from that start before, so one of the two answers was a fault. No `ff_at_top`, no anchor from the unconfirmed
    /// record, no more back-off, and back to the marker before it as a replay, so the next session reads those
    /// records again.
    func testAnEmptyAnswerToTheFetchMadeAgainGoesBack() {
        for result: UInt8 in [0xff, 0x00] {
            let label = "result \(result)"
            let w = DrainWorld()
            let ring = w.ring
            ring.logsClock = { _ in false }
            ring.add(6, step: Self.step)
            let c = ring.store.last!.ringMs
            ring.fetchMode = { n, _ in n == 1 ? .normal : n == 5 ? .result(result) : .ff }
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            XCTAssertEqual(ring.fetchStarts, [0, c, c - 100, c - 1000, 0], label)
            XCTAssertFalse(w.ringState.ffAtTop, label)
            XCTAssertEqual(w.ringState.cursorMs, 0, label)
            XCTAssertNil(w.ringState.marker, label)
            XCTAssertTrue(w.ringState.replaying, label)
            XCTAssertEqual(w.log.count(containing: "not delivered again"), 1, label)
            XCTAssertEqual(Self.anchors(w), [], label)
            XCTAssertEqual(w.lastEnd, .stoppedShort, label)
            ring.fetchMode = { _, _ in .normal }
            w.pass(Self.hour)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            XCTAssertEqual(w.ringState.cursorMs, c, label)
            XCTAssertFalse(w.ringState.replaying, label)
            XCTAssertEqual(w.log.count(containing: "rebase"), 0, label)
            XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
        }
    }

    /// Round 4 item 14 (the review's P18c): on a ring that learned the top, the accepting fetch ends on a record
    /// that is not on the ring, 1e10 ms ahead, and the fetch made again is answered 00 with nothing. Before, the
    /// cursor stayed on that record: 15 records held until the 6-hour rebase, or, logging the clock, a rebase and
    /// `own_clock_missed` for good. Now the drain goes back to the marker before it, and the next session reads
    /// on from there.
    func testARefusedFetchMadeAgainOnALearnedRingGoesBack() {
        for logs in [false, true] {
            let label = "logs \(logs)"
            let w = DrainWorld()
            let ring = w.ring
            ring.emptyIsFF = true
            ring.logsClock = { _ in logs }
            ring.add(6, step: Self.step)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            w.setRing { $0.ffAtTop = true }
            let markerMs = w.ringState.cursorMs
            w.pass(Self.hour)
            ring.add(3, step: Self.step)
            let extraMs = ring.store.last!.ringMs + 10_000_000_000
            let extra = SimRing.Stored(ringMs: extraMs, tag: 0x60, uid: 0x7ff0_0001,
                                       body: [0xcc] + littleEndianBytes(0x7ff0_0001, count: 4))
            let k = ring.fetchStarts.count + 1
            ring.fetchMode = { i, start in
                switch i - k {
                case 0: return Self.answer(ring.selected(from: start) + [extra])
                case 4: return Self.answer([])   // the fetch made again, refused
                default: return .normal
                }
            }
            let anchorsBefore = Self.anchors(w)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            XCTAssertEqual(ring.fetchStarts[k + 3], ring.fetchStarts[k - 1], "\(label): the fetch made again")
            XCTAssertEqual(w.log.count(containing: "the marker's record was not delivered again"), 1, label)
            XCTAssertEqual(w.ringState.cursorMs, markerMs, label)
            XCTAssertTrue(w.ringState.replaying, label)
            XCTAssertEqual(Self.anchors(w), anchorsBefore, label)
            for _ in 0 ..< 2 {
                w.pass(Self.hour)
                ring.add(3, step: Self.step)
                XCTAssertEqual(w.session(), .ok, label)
                w.upload()
                XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs, label)
                XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
            }
            XCTAssertEqual(Self.anchors(w).last, ring.store.last!.ringMs, label)
            XCTAssertFalse(Self.anchors(w).contains(extraMs), label)
            XCTAssertEqual(w.log.count(containing: "rebase"), 0, label)
            XCTAssertFalse(w.ringState.ownClockMissed, label)
        }
    }

    /// Round 3 item 5 (N1): a ring answering ff while still delivering the marker's record. That record came
    /// twice, so the ff row learns the top with no fetch made again.
    func testFFDeliveringTheMarkersRecordAgainNeedsNoFetchMadeAgain() {
        let w = DrainWorld()
        let ring = w.ring
        ring.logsClock = { _ in false }
        ring.add(6, step: Self.step)
        ring.fetchMode = { n, start in n == 1 ? .normal : Self.answer(ring.selected(from: start), result: 0xff) }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(ring.fetchStarts.count, 4)
        XCTAssertTrue(w.ringState.ffAtTop)
        XCTAssertEqual(w.log.count(containing: "fetching the marker's record again"), 0)
    }

    /// Round 3 item 5 (N5): after a rebase, the re-read from 0 ends on a record this session accepted before. It
    /// came twice, so the ff row at the top learns the top with no fetch made again.
    func testAReReadEndingOnARecordAcceptedEarlierNeedsNoFetchMadeAgain() {
        let w = DrainWorld()
        let ring = w.ring
        ring.logsClock = { _ in false }
        ring.add(5, step: Self.step)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        w.pass(Self.hour)
        ring.add(5, step: Self.step)
        let k = ring.fetchStarts.count
        ring.fetchMode = { n, _ in
            switch n - k {
            case 1, 5: return .normal
            case 2 ... 4: return .result(0x00)   // the marker lost: a rebase
            default: return .ff
            }
        }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "rebase: marker lost"), 1)
        XCTAssertEqual(ring.fetchStarts.count - k, 8)
        XCTAssertEqual(w.log.count(containing: "fetching the marker's record again"), 0)
        XCTAssertTrue(w.ringState.ffAtTop)
    }

    // MARK: the WP-D review: delta chains, far-past records, the repeat, and an [M 7] ring

    /// The reference's physical Ring 5 tail (deciseconds there, ms here): one good record, then six from
    /// misaligned envelopes. All six are left out: two jumps, then four deltas from the second. This holds for
    /// one reading of the reference's u32 deciseconds (no wrap), with these values re-encoded as records; it
    /// does not show that the real misaligned bytes parse so.
    func testTheReferenceRing5TailIsRejected() {
        let ds: [(UInt8, UInt64)] = [(0x7e, 6_906_620), (0xd1, 2_390_248_269), (0x8c, 3_970_646_416), (0x46, 3_970_646_462),
                                     (0x60, 3_970_646_516), (0x45, 3_970_646_537), (0x61, 3_970_646_538)]
        let records = ds.enumerated().map { i, r in
            SimRing.Stored(ringMs: r.1 * 100, tag: r.0, uid: UInt32(i + 1), body: [UInt8(i + 1), 0, 0, 0])
        }
        var parser = EnvelopeParser()
        for chunk in SimRing.chunks(records, size: 240) { parser.push(chunkPayload: Array(chunk[2...])) }
        let parse = parser.finish()
        XCTAssertFalse(parse.damaged)
        XCTAssertEqual(parse.records.map(\.tag), [0x7e])
        XCTAssertEqual(parse.skipped.map(\.tag), [0xd1, 0x8c, 0x46, 0x60, 0x45, 0x61])
    }

    /// The other reading of the same tail: the reference keeps deciseconds as u32, so 0xd1 may lie 2^32 ds above
    /// its value, which puts 0x8c below it. Then 0xd1 alone is a jump; 0x8c is no jump from the highest so far
    /// (0xd1, skipped) and is kept with its four deltas, about 12.6 years ahead of 0x7e. Accepted as residual 4: one
    /// far-future record turns the jump check off for what follows it.
    func testTheReferenceRing5TailWithAWrapBefore0x8cKeepsItsChain() {
        let ds: [(UInt8, UInt64)] = [(0x7e, 6_906_620), (0xd1, 2_390_248_269 + (1 << 32)), (0x8c, 3_970_646_416),
                                     (0x46, 3_970_646_462), (0x60, 3_970_646_516), (0x45, 3_970_646_537), (0x61, 3_970_646_538)]
        let records = ds.enumerated().map { i, r in
            SimRing.Stored(ringMs: r.1 * 100, tag: r.0, uid: UInt32(i + 1), body: [UInt8(i + 1), 0, 0, 0])
        }
        var parser = EnvelopeParser()
        for chunk in SimRing.chunks(records, size: 240) { parser.push(chunkPayload: Array(chunk[2...])) }
        let parse = parser.finish()
        XCTAssertFalse(parse.damaged)
        XCTAssertEqual(parse.records.map(\.tag), [0x7e, 0x8c, 0x46, 0x60, 0x45, 0x61])
        XCTAssertEqual(parse.records.last?.ringMs, 397_064_653_800)
        XCTAssertEqual(parse.skipped.map(\.tag), [0xd1])
    }

    /// The review's P6: a far-future delta chain stored at the tail comes back in every fetch. No record of it is
    /// sealed, and neither the cursor nor an anchor moves to it.
    func testAStoredFarFutureChainAtTheTailIsNeverSealed() {
        for logs in [false, true] {
            let w = DrainWorld()
            let ring = w.ring
            ring.logsClock = { _ in logs }
            ring.add(6, step: Self.step)
            XCTAssertEqual(w.session(), .ok)
            w.upload()
            let base = ring.store.last!.ringMs + 1_000_000_000_000
            let chain = (0 ..< 3).map { i in
                SimRing.Stored(ringMs: base + UInt64(i) * 60_000, tag: 0x60, uid: 0x7fff_0000 + UInt32(i),
                               body: [0xbb] + littleEndianBytes(UInt64(0x7fff_0000 + i), count: 4))
            }
            let at = ring.store.count
            ring.fetchMode = { _, start in
                var store = ring.store
                store.insert(contentsOf: chain, at: at)
                return Self.answer(Self.delivered(store, from: start, ring))
            }
            for n in 1 ... 3 {
                w.pass(Self.hour)
                ring.add(2, step: Self.step)
                XCTAssertEqual(w.session(), .ok, "logs \(logs), session \(n)")
                w.upload()
            }
            let label = "logs \(logs)"
            XCTAssertEqual(w.sealedRecords().filter { $0.ringMs >= base }.count, 0, label)
            XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs, label)
            XCTAssertTrue(Self.anchors(w).allSatisfy { $0 < base }, "\(label): \(Self.anchors(w))")
            XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
            XCTAssertNil(w.state.drainPause, label)
        }
    }

    /// The review's P2: a far-past record (ring_ms 5, the same in every fetch) before a genuine one, on a counter
    /// past 180 days. Before, the genuine record was checked against 5 alone and skipped for good.
    func testAFarPastRecordHidesNothingAfterIt() {
        let w = DrainWorld()
        let ring = w.ring
        ring.add(1, step: 200 * 86_400_000)
        ring.add(4, step: Self.step)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        ring.add(3, step: Self.step)
        let pastUid = ring.store[ring.store.count - 2].uid
        ring.fetchMode = { _, start in
            Self.answer(ring.selected(from: start).map { r in
                r.uid == pastUid ? SimRing.Stored(ringMs: 5, tag: r.tag, uid: r.uid, body: r.body) : r
            })
        }
        for _ in 1 ... 2 {
            w.pass(Self.hour)
            XCTAssertEqual(w.session(), .ok)
            w.upload()
        }
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
        XCTAssertEqual(w.log.count(containing: "180 days"), 0)
        XCTAssertNil(w.state.drainPause)
    }

    /// A genuine idle gap of more than 180 days, through the drain: the first envelope after it is lost (an
    /// accepted cost), and only that.
    func testAGenuineIdleGapLosesOnlyItsFirstEnvelope() {
        let w = DrainWorld()
        let ring = w.ring
        ring.logsClock = { _ in false }
        ring.add(3, step: Self.step)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        ring.add(1, step: 181 * 86_400_000)
        let lost = ring.store.last!.uid
        ring.add(3, step: 200_000_000)   // each in an envelope of its own
        w.pass(Self.hour)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        XCTAssertEqual(w.neverUploaded.map(\.uid), [lost])
        XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs)
        XCTAssertNil(w.batches().last!.anchor, "no anchor from a fetch that skipped")
    }

    /// The repeat skips a record the first read delivered intact: that record jumped in transit. The ACCEPT stops
    /// before it, with no damage row, so the cursor never passes it and the next fetch seals it. Accepting the
    /// whole repeat would lose it for good.
    func testARecordOnlyTheRepeatSkipsIsNotLost() {
        let w = DrainWorld()
        let ring = w.ring
        ring.logsClock = { _ in false }
        ring.add(6, step: Self.step)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        ring.add(3, step: Self.step)
        let bad = SimRing.Stored(ringMs: ring.store.last!.ringMs + 1_000_000_000_000, tag: 0x60, uid: 0x7fff_0000,
                                 body: [0xbb] + littleEndianBytes(UInt64(0x7fff_0000), count: 4))
        let at = ring.store.count
        let victim = ring.store[ring.store.count - 2].uid
        let repeatFetch = ring.fetchStarts.count + 2
        ring.fetchMode = { k, start in
            var store = ring.store
            store.insert(bad, at: at)
            return Self.answer(Self.delivered(store, from: start, ring).map { r in
                k == repeatFetch && r.uid == victim ? SimRing.Stored(ringMs: r.ringMs + 200 * 86_400_000, tag: r.tag, uid: r.uid, body: r.body) : r
            })
        }
        w.pass(Self.hour)
        let lines = w.log.lines.count
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.lines[lines...].filter { $0.contains("stopping before a record only the repeat skipped") }.count, 1)
        XCTAssertEqual(w.ringState.damagedStreak, 0)
        XCTAssertNil(w.state.drainPause)
        w.upload()
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
        XCTAssertFalse(w.sealedRecords().contains { SimRing.uid(ofBody: $0.body) == bad.uid })
        XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs)
    }

    /// Round 3 item 2: a record written between the first read and its repeat, so beyond the first read's
    /// records, jumps in transit in the repeat. The ACCEPT stops before it: the record after it, kept by the
    /// repeat, does not take the cursor past it. The next fetch seals both.
    func testARecordWrittenBetweenTheReadsAndCorruptInTheRepeatIsNotLost() {
        let w = DrainWorld()
        let ring = w.ring
        ring.logsClock = { _ in false }
        ring.add(6, step: Self.step)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        ring.add(3, step: Self.step)
        let bad = SimRing.Stored(ringMs: ring.store.last!.ringMs + 1_000_000_000_000, tag: 0x60, uid: 0x7fff_0000,
                                 body: [0xbb] + littleEndianBytes(UInt64(0x7fff_0000), count: 4))
        let at = ring.store.count
        let repeatFetch = ring.fetchStarts.count + 2
        var victim: UInt32?
        ring.fetchMode = { k, start in
            if k == repeatFetch {
                ring.add(2, step: Self.step)   // written between the reads, after the stored far-future record
                victim = ring.store[ring.store.count - 2].uid
            }
            var store = ring.store
            store.insert(bad, at: at)
            return Self.answer(Self.delivered(store, from: start, ring).map { r in
                k == repeatFetch && r.uid == victim ? SimRing.Stored(ringMs: r.ringMs + 2_000_000_000_000, tag: r.tag, uid: r.uid, body: r.body) : r
            })
        }
        w.pass(Self.hour)
        let lines = w.log.lines.count
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.lines[lines...].filter { $0.contains("stopping before a record only the repeat skipped") }.count, 1)
        XCTAssertEqual(w.ringState.damagedStreak, 0)
        XCTAssertNil(w.state.drainPause)
        w.upload()
        XCTAssertNotNil(victim)
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
        XCTAssertFalse(w.sealedRecords().contains { SimRing.uid(ofBody: $0.body) == bad.uid })
        XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs)
    }

    /// Round 3 item 2: the repeat moves a record before the marker that the first read delivered intact. Until
    /// WP-D2 its jump raised the bar for what followed, so the stored far-future record the first read skipped was
    /// kept by the repeat and the ACCEPT stopped at the marker. Since WP-D2 (audit drain-6) a record before the
    /// marker is a replay and no reference: both reads skip the far-future record, it is left out for good, the
    /// records after the marker are accepted, and no FRESH rule fires wrongly.
    func testAJumpInTheRepeatBeforeTheMarkerIsAReplay() {
        for logs in [false, true] {
            let label = "logs \(logs)"
            let w = DrainWorld()
            let ring = w.ring
            ring.logsClock = { _ in logs }
            ring.add(6, step: 300)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            w.setRing { $0.fetchBackMs = 1000 }
            ring.add(3, step: Self.step)
            let bad = SimRing.Stored(ringMs: ring.store.last!.ringMs + 1_000_000_000_000, tag: 0x60, uid: 0x7fff_0000,
                                     body: [0xbb] + littleEndianBytes(UInt64(0x7fff_0000), count: 4))
            let at = ring.store.count
            let markerMs = w.ringState.cursorMs
            let victim = ring.store.last { $0.ringMs < markerMs }!.uid   // the record before the marker
            let repeatFetch = ring.fetchStarts.count + 2
            ring.fetchMode = { k, start in
                var store = ring.store
                store.insert(bad, at: at)
                return Self.answer(Self.delivered(store, from: start, ring).map { r in
                    k == repeatFetch && r.uid == victim ? SimRing.Stored(ringMs: r.ringMs + 2_000_000_000_000, tag: r.tag, uid: r.uid, body: r.body) : r
                })
            }
            w.pass(Self.hour)
            let anchors = Self.anchors(w)
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(w.log.count(containing: "stopping before a record only the repeat skipped"), 0, label)
            XCTAssertEqual(w.ringState.damagedStreak, 0, label)
            XCTAssertGreaterThan(w.ringState.cursorMs, markerMs, label)
            XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs, label)
            XCTAssertFalse(w.sealedRecords().contains { $0.ringMs > 1_000_000_000_000 }, "\(label): no shifted copy")
            XCTAssertFalse(w.ringState.ownClockMissed, label)
            XCTAssertEqual(w.log.count(containing: "rebase"), 0, label)
            w.upload()
            XCTAssertEqual(Self.anchors(w), anchors, label)
            XCTAssertFalse(w.sealedRecords().contains { SimRing.uid(ofBody: $0.body) == bad.uid }, label)
            w.pass(Self.hour)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
            XCTAssertFalse(w.sealedRecords().contains { SimRing.uid(ofBody: $0.body) == bad.uid }, label)
            XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs, label)
            XCTAssertFalse(w.ringState.ownClockMissed, label)
            XCTAssertEqual(w.log.count(containing: "rebase"), 0, label)
        }
    }

    /// Round 4 item 19 (the review's P20): the first fetch stops at the event cap (4 records here); the next one's
    /// first read skips a late record that jumped in transit, and its repeat a different one, either the record
    /// right after the marker (nothing new: the cut ends the session) or the one after that (one new record, the
    /// usual ACCEPT). Before, the first ended at FRESH as if at the top: FINAL anchored on the capped fetch's last
    /// record, 100 minutes below the top, and on a ring logging the clock `own_clock_missed` was set for good. Now
    /// no anchor and no flag, and the next session reads on and anchors at the top.
    func testACutRightAfterTheMarkerEndsTheSessionWithNoAnchor() {
        for logs in [false, true] {
            for cutRight in [true, false] {
                let label = "logs \(logs), cut right \(cutRight)"
                let w = DrainWorld()
                let ring = w.ring
                ring.logsClock = { _ in logs }
                ring.add(6, step: Self.step)
                XCTAssertEqual(w.session(), .ok, label)
                w.upload()
                w.pass(Self.hour)
                ring.perFetch = 4
                ring.add(8, step: Self.step)
                let k = ring.fetchStarts.count + 1
                let far = { (r: SimRing.Stored) in SimRing.Stored(ringMs: r.ringMs + 1_000_000_000_000, tag: r.tag, uid: r.uid, body: r.body) }
                ring.fetchMode = { i, start in
                    var recs = ring.selected(from: start)
                    guard i == k + 1 || i == k + 2, recs.count == 4 else { return .normal }
                    let j = i == k + 1 ? 3 : cutRight ? 1 : 2
                    recs[j] = far(recs[j])
                    return Self.answer(recs)
                }
                let before = Self.anchors(w)
                XCTAssertEqual(w.session(), .ok, label)
                w.upload()
                XCTAssertEqual(w.log.count(containing: "stopping before a record only the repeat skipped"), 1, label)
                let fresh = Array(Self.anchors(w).dropFirst(before.count))
                XCTAssertEqual(fresh, cutRight ? [] : [ring.store.last!.ringMs], label)
                XCTAssertEqual(w.ringState.cursorMs == ring.store.last!.ringMs, !cutRight, label)
                XCTAssertFalse(w.ringState.ownClockMissed, label)
                XCTAssertEqual(w.log.count(containing: "rebase"), 0, label)
                ring.fetchMode = { _, _ in .normal }
                w.pass(Self.hour)
                ring.add(3, step: Self.step)
                XCTAssertEqual(w.session(), .ok, label)
                w.upload()
                XCTAssertEqual(Self.anchors(w).last, ring.store.last!.ringMs, label)
                XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs, label)
                XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
                XCTAssertFalse(w.ringState.ownClockMissed, label)
                XCTAssertEqual(w.log.count(containing: "rebase"), 0, label)
            }
        }
    }

    /// Round 4 item 19: a cut record that is the last one the fetch delivered is not the top. Here a replay an
    /// earlier session left unfinished meets it, and keeps `replaying` (FINAL clears it only at the top); the next
    /// session reads that record as part of the replay.
    func testACutAtTheLastRecordDeliveredIsNotTheTop() {
        let w = DrainWorld()
        let ring = w.ring
        ring.logsClock = { _ in false }
        ring.add(6, step: Self.step)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        w.setRing { $0.replaying = true }
        w.pass(Self.hour)
        ring.add(1, step: Self.step)
        let markerMs = w.ringState.cursorMs
        let k = ring.fetchStarts.count + 1
        ring.fetchMode = { i, start in
            var recs = ring.selected(from: start)
            guard i == k || i == k + 1 else { return .normal }
            let r = recs[recs.count - 1]   // jumps in transit, differently in each read
            recs[recs.count - 1] = SimRing.Stored(ringMs: r.ringMs + UInt64(i - k + 1) * 1_000_000_000_000, tag: r.tag, uid: r.uid, body: r.body)
            return Self.answer(recs)
        }
        let newDataBefore = w.ringState.lastNewDataMs
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "stopping before a record only the repeat skipped"), 1)
        XCTAssertEqual(w.ringState.cursorMs, markerMs)
        XCTAssertTrue(w.ringState.replaying, "not at the top")
        XCTAssertEqual(w.lastEnd, .stoppedShort)
        w.upload()
        ring.fetchMode = { _, _ in .normal }
        w.pass(Self.hour)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ringState.lastNewDataMs, newDataBefore, "read as a replay")
        XCTAssertFalse(w.ringState.replaying)
        w.upload()
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
    }

    /// The review's P13: a genuine idle gap of more than 180 days (its first envelope skipped, an accepted cost),
    /// and the ring writing a record between the first read and its repeat, a delta in that envelope. The fix 4
    /// subset rule took that for damage and paused the drain; now nothing reaches the damage row and only the
    /// gap's first envelope is lost.
    func testARecordWrittenIntoTheGapEnvelopeBetweenTheReadsIsNoDamage() {
        for writeBetween in [false, true] {
            let label = "writeBetween \(writeBetween)"
            let w = DrainWorld()
            let ring = w.ring
            ring.logsClock = { _ in false }
            ring.add(6, step: Self.step)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            ring.add(1, step: 200 * 86_400_000)   // the ring idle for 200 days
            let gap = ring.store.count - 1
            ring.add(2, step: 60_000)             // deltas in the same envelope
            for n in 1 ... 3 {
                w.pass(Self.hour)
                let repeatFetch = ring.fetchStarts.count + 2
                ring.fetchMode = { k, _ in
                    if writeBetween && k == repeatFetch { ring.add(1, step: 30_000) }
                    return .normal
                }
                XCTAssertEqual(w.session(), .ok, "\(label) s\(n)")
                XCTAssertEqual(w.ringState.damagedStreak, 0, "\(label) s\(n)")
                XCTAssertNil(w.state.drainPause, "\(label) s\(n)")
                w.upload()
            }
            XCTAssertEqual(w.neverUploaded.map(\.uid), ring.store[gap...].map(\.uid), label)
        }
    }

    /// Runs `count` sessions an hour apart, adding `adding` records before each (before the first too when
    /// `addFirst`): per session the outcome, the fetch count, `ff_at_top` after it, and the FINAL anchor.
    private static func sessions(_ w: DrainWorld, _ count: Int, adding: Int, addFirst: Bool = false)
        -> [(outcome: SessionOutcome, fetches: Int, ffAtTop: Bool, anchor: UInt64?, end: SessionEnd?)] {
        (1 ... count).map { n in
            if n > 1 || addFirst {
                w.pass(Self.hour)
                w.ring.add(adding, step: Self.step)
            }
            let before = w.ring.fetchStarts.count
            let outcome = w.session()
            w.upload()
            let anchor = (w.batches().last?.anchor?["ring_ms"] as? NSNumber)?.uint64Value
            return (outcome, w.ring.fetchStarts.count - before, w.ringState.ffAtTop, anchor, w.lastEnd)
        }
    }

    /// The review's P3: an [M 7] ring (ff when no record lies more than 1 s above the start) whose buffer takes
    /// several fetches. Round 1 of WP-D rebased every session here and never learned the ff. Now: learned in
    /// session 1, every session ends at FINAL with an anchor, a flat fetch count, and nothing lost. Caught up only
    /// where the ring logs the clock (WP-D2 ruling R7).
    func testAnM7RingWithABufferOfSeveralFetchesLearnsTheTop() {
        for per in [4096, 4] {
            for logs in [true, false] {
                let label = "per \(per), logs \(logs)"
                let w = DrainWorld()
                let ring = w.ring
                ring.perFetch = per
                ring.logsClock = { _ in logs }
                ring.add(20, step: Self.step)
                ring.fetchMode = { _, start in ring.store.contains { $0.ringMs > start + 1000 } ? .normal : .ff }
                let runs = Self.sessions(w, 6, adding: 3)
                XCTAssertEqual(runs.map(\.outcome), Array(repeating: .ok, count: 6), label)
                XCTAssertTrue(runs[0].ffAtTop, label)
                XCTAssertTrue(runs.allSatisfy { $0.anchor != nil }, "\(label): \(runs.map(\.anchor))")
                XCTAssertEqual(runs.map(\.end), Array(repeating: logs ? .caughtUp : .stoppedShort, count: 6), label)
                // Flat: never more than the session before after the first, and equal from the third (the second
                // also reads the own 0x42 records the first left within 1 s of its top; base WP-D does the same).
                let fetches = runs.map(\.fetches)
                XCTAssertTrue(zip(fetches.dropFirst(), fetches.dropFirst(2)).allSatisfy { $1 <= $0 }, "\(label): \(fetches)")
                XCTAssertEqual(Set(fetches.dropFirst(2)).count, 1, "\(label): \(fetches)")
                XCTAssertEqual(w.log.count(containing: "rebase"), 0, label)
                XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
                XCTAssertFalse(w.ringState.replaying, label)
                XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs, label)
            }
        }
    }

    /// The review's P4: ff to every fetch after the first, from 0 too. WP-D learned that ff as the top. WP-D2 (audit
    /// drain-8) takes the ff to the fetch made again as a fault, since that start delivered records before, and
    /// goes back: the same answer is a shifted marker and a spurious ff. A ring like P4's is refuted for Ring 5 by
    /// R16, whose 199 fetches after the first all answered 00. On it nothing is lost and no anchor comes from the
    /// unconfirmed record; it keeps replaying.
    func testARingAnsweringFFEvenFrom0GoesBackAndLosesNothing() {
        let w = DrainWorld()
        w.ring.add(5)
        w.ring.logsClock = { _ in false }
        w.ring.fetchMode = { n, _ in n >= 2 ? .ff : .normal }
        let runs = Self.sessions(w, 3, adding: 0)
        XCTAssertEqual(runs.map(\.outcome), [.ok, .ok, .ok])
        XCTAssertFalse(runs[0].ffAtTop)
        XCTAssertEqual(runs.map(\.anchor), [nil, nil, nil])
        XCTAssertTrue(w.ringState.replaying)
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
    }

    /// The review's P8: an [M 7] ring whose session 1 ends after its accepts reached the top (the next fetch is
    /// never answered). Round 1 of WP-D ended every later session with "marker lost". Now session 2 learns the
    /// ff, every later session ends at FINAL, the fetch count is flat, and nothing is lost.
    func testAnM7RingStartingAtTheTopLearnsItNextSession() {
        for newData in [false, true] {
            for per in [4096, 4] {
                let label = "new data \(newData), per \(per)"
                let w = DrainWorld()
                let ring = w.ring
                ring.perFetch = per
                ring.logsClock = { _ in false }
                ring.add(10, step: 1_200_000)
                let m7: (UInt64) -> SimRing.FetchMode = { start in ring.store.contains { $0.ringMs > start + 1000 } ? .normal : .ff }
                ring.fetchMode = { n, start in n == (per == 4 ? 4 : 2) ? .silence : m7(start) }
                XCTAssertEqual(w.session(), .error(reason: "fetch timed out"), label)
                ring.fetchMode = { _, start in m7(start) }
                w.upload()
                let runs = Self.sessions(w, 5, adding: newData ? 3 : 0, addFirst: true)   // sessions 2 to 6
                XCTAssertEqual(runs.map(\.outcome), Array(repeating: .ok, count: 5), label)
                XCTAssertTrue(runs.first!.ffAtTop, label)
                if !newData {
                    // As at base: the re-read after the rebase ends on the session-start marker, which an earlier
                    // session delivered, so it is confirmed and no fetch is made again.
                    XCTAssertEqual(runs.first!.fetches, per == 4 ? 9 : 7, label)
                }
                XCTAssertEqual(Set(runs.dropFirst().map(\.fetches)).count, 1, "\(label): \(runs.map(\.fetches))")
                if newData { XCTAssertTrue(runs.dropFirst().allSatisfy { $0.anchor != nil }, "\(label): \(runs.map(\.anchor))") }
                XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
                XCTAssertFalse(w.ringState.replaying, label)
                XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs, label)
            }
        }
    }

    // MARK: Audit mutation-1: the cut rule's two guards

    /// A record more than 200 days ahead of the ring's other records, stored in the buffer.
    private static func far(_ ring: SimRing) -> SimRing.Stored {
        SimRing.Stored(ringMs: ring.store.last!.ringMs + 1_000_000_000_000, tag: 0x60, uid: 0x7fff_0000,
                       body: [0xbb] + littleEndianBytes(UInt64(0x7fff_0000), count: 4))
    }

    /// The fetch `k` answers from `start`: the buffer with `bad` stored at `at`, with `shift` applied to the
    /// records it names when `k` is the repeat.
    private static func storedFar(_ ring: SimRing, _ bad: SimRing.Stored, at: Int, repeatFetch: Int,
                                  _ shift: [UInt32: UInt64]) -> (Int, UInt64) -> SimRing.FetchMode {
        { k, start in
            var store = ring.store
            store.insert(bad, at: at)
            return Self.answer(Self.delivered(store, from: start, ring).map { r in
                guard k == repeatFetch, let by = shift[r.uid] else { return r }
                return SimRing.Stored(ringMs: r.ringMs + by, tag: r.tag, uid: r.uid, body: r.body)
            })
        }
    }

    /// D04: the no-marker row (R16's first read, every re-read from 0). A stored far-future record at the tail is
    /// skipped by both reads; the repeat also skips a record that jumped in transit. The ACCEPT must stop before
    /// it, as the marker-found row does, or the cursor passes it for good.
    func testTheNoMarkerRowStopsBeforeARecordOnlyTheRepeatSkipped() {
        for order in [SimRing.Order.filter, .storageOrder, .sorted] {
            let w = DrainWorld()
            let ring = w.ring
            ring.order = order
            ring.logsClock = { _ in false }
            ring.add(9, step: Self.step)
            let bad = Self.far(ring)
            let victim = ring.store[ring.store.count - 2].uid
            ring.fetchMode = Self.storedFar(ring, bad, at: ring.store.count, repeatFetch: 2, [victim: 200 * 86_400_000])
            XCTAssertEqual(w.session(), .ok, "\(order)")
            XCTAssertEqual(w.log.count(containing: "stopping before a record only the repeat skipped"), 1, "\(order)")
            XCTAssertEqual(w.lastEnd, .stoppedShort, "R7: a ring that logs no clock never ends caught up; \(order)")
            w.upload()
            for _ in 0 ..< 3 {
                w.pass(Self.hour)
                ring.add(2, step: Self.step)
                w.session()
                w.upload()
            }
            XCTAssertEqual(w.neverUploaded.map(\.uid).filter { $0 != bad.uid }, [], "\(order)")
        }
    }

    /// D03: two records jump in transit in the same repeat (marker found). The ACCEPT must stop before the first
    /// of them, not the last.
    func testTwoRecordsOnlyTheRepeatSkippedCutAtTheFirst() {
        for order in [SimRing.Order.filter, .storageOrder, .sorted] {
            let w = DrainWorld()
            let ring = w.ring
            ring.order = order
            ring.logsClock = { _ in false }
            ring.add(6, step: Self.step)
            XCTAssertEqual(w.session(), .ok, "\(order)")
            w.upload()
            ring.add(3, step: Self.step)
            let bad = Self.far(ring)
            let v1 = ring.store[ring.store.count - 3].uid
            let v3 = ring.store[ring.store.count - 1].uid
            ring.fetchMode = Self.storedFar(ring, bad, at: ring.store.count, repeatFetch: ring.fetchStarts.count + 2,
                                            [v1: 200 * 86_400_000, v3: 400 * 86_400_000])
            w.pass(Self.hour)
            XCTAssertEqual(w.session(), .ok, "\(order)")
            XCTAssertEqual(w.log.count(containing: "stopping before a record only the repeat skipped"), 1, "\(order)")
            XCTAssertEqual(w.lastEnd, .stoppedShort, "\(order)")
            w.upload()
            for _ in 0 ..< 3 {
                w.pass(Self.hour)
                ring.add(2, step: Self.step)
                w.session()
                w.upload()
            }
            XCTAssertEqual(w.neverUploaded.map(\.uid).filter { $0 != bad.uid }, [], "\(order)")
        }
    }
}
