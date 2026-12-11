// WP-D2 (the WP-D2 ruling): the live tail's end condition (rule T), a clean end on the
// background task's expiry, and the audit's drain-3, drain-5 and drain-6.
//
// R16 on the owner's ring (2026-12-11): after a first fetch of 555 records, every fetch brought 4 to 10 new
// records written during the session, about 4 per pass, so the session ran to the 200-pass cap with no FRESH, no
// anchor and `replaying` never cleared. `SimRing.tailPerFlush` writes such a tail at every flush.

import XCTest
@testable import RingCore

final class DrainTailTests: XCTestCase {
    private let hour: UInt64 = 3_600_000
    private let day: UInt64 = 86_400_000

    private func fetchLines(_ w: DrainWorld) -> [String] { w.log.lines.filter { $0.hasPrefix("drain: fetch: back ") } }
    private func finalLines(_ w: DrainWorld) -> [String] { w.log.lines.filter { $0.hasPrefix("drain: final: ") } }

    // MARK: Rule T

    /// R16's pattern: the backlog, two tail fetches accepted, and the third leaves its records on the ring. FRESH
    /// runs and FINAL anchors on the record the closing fetch delivered again, at its first fetch's summary time.
    /// What the closing fetch brought, and what the ring wrote after it, comes in the next session.
    func testTheLiveTailOfR16EndsAtTheThirdTailFetch() {
        let w = DrainWorld()
        let ring = w.ring
        ring.add(554)
        ring.tailPerFlush = 4
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(ring.fetchStarts.count, 4, "the backlog, two tail fetches, the closing one")
        XCTAssertEqual(w.log.count(containing: "drain: tail: 4 new left for the next session"), 1)
        let fetches = fetchLines(w)
        XCTAssertEqual(fetches.count, 4)
        XCTAssertTrue(fetches[1].contains("back 0, result 00, n 5, left 0, envelopes 1, records 5, new 4,"), fetches[1])
        XCTAssertTrue(fetches[3].contains("records 5, new 0,"), fetches[3])
        XCTAssertTrue(fetches.allSatisfy { $0.contains(", left 0,") })
        let b = w.batches()
        XCTAssertEqual(b.map(\.records.count), [554 + 1 + 4, 4, 4, 0], "the own 0x42 and the first flush's tail in the backlog")
        XCTAssertTrue(b[3].isFinal)
        XCTAssertEqual(b[3].anchor?["ring_ms"] as? UInt64, b[2].records.last!.ringMs)
        XCTAssertEqual(b[3].anchor?["unix_ms"] as? Int, b[2].session["captured_at_ms"] as? Int)
        XCTAssertEqual(w.ringState.cursorMs, b[2].records.last!.ringMs)
        XCTAssertEqual(w.ringState.marker, w.marker(of: ring.store.first { $0.ringMs == w.ringState.cursorMs }!))
        XCTAssertEqual(finalLines(w), ["drain: final: replay no, replaying off, confirmation none, anchor sent"])
        XCTAssertEqual(w.log.count(containing: "drain: flush: 4 sent, 8 released, 0 also fetched"), 1, "two live frames a flush")
        XCTAssertEqual(w.lastEnd, .caughtUp, "the Project Agent's CR4: caught up in 4 passes")
        XCTAssertEqual(w.log.lines.last, "drain: session ended: ok (caught up)")
        w.upload()
        let left = w.neverUploaded
        XCTAssertEqual(left.count, 4)
        XCTAssertTrue(left.allSatisfy { $0.ringMs > w.ringState.cursorMs })
        w.pass(hour)
        ring.add(3)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(ring.fetchStarts.count, 7, "the next session's first fetch is a tail fetch too")
        w.upload()
        XCTAssertEqual(w.neverUploaded.count, 4, "only the second closing fetch's records wait")
        XCTAssertTrue(Set(left.map(\.uid)).isDisjoint(with: w.neverUploaded.map(\.uid)))
    }

    /// A backlog of many capped fetches (`bytes_left` > 0) is no tail, however few records each holds: the drain
    /// reaches the top first, so the own 0x42 is seen and FRESH learns nothing wrong.
    func testABacklogOfSeveralFetchesIsNoTail() {
        let w = DrainWorld()
        w.ring.perFetch = 8
        w.ring.add(100)
        w.ring.tailPerFlush = 4
        XCTAssertEqual(w.session(), .ok)
        XCTAssertGreaterThan(w.ring.fetchStarts.count, 20)
        XCTAssertEqual(w.log.count(containing: "drain: tail: "), 1)
        XCTAssertEqual(w.sealedRecords().count, w.ring.store.count - 4, "all but what the closing fetch brought")
        XCTAssertTrue(w.ringState.clockRecordKnown)
        XCTAssertFalse(w.ringState.ownClockMissed)
        XCTAssertNotNil(w.batches().last!.anchor)
    }

    /// `bytes_left` above 0, or 32 records in a fetch, is no tail: such a ring runs to the pass cap as before.
    func testATailNeedsBytesLeft0AndFewerThan32Records() {
        for (per, mode) in [(4, SimRing.FetchMode.bytesLeft(16)), (31, .normal)] {
            let label = "per \(per), \(mode)"
            let w = DrainWorld()
            w.ring.add(10)
            w.ring.tailPerFlush = per
            w.ring.fetchMode = { _, _ in mode }
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(w.ring.fetchStarts.count, 200, label)
            XCTAssertEqual(w.log.count(containing: "drain: tail: "), 0, label)
            XCTAssertEqual(w.log.count(containing: "anchor none (the pass limit)"), 1, label)
            XCTAssertEqual(w.lastEnd, .passLimit, label)
            XCTAssertEqual(w.log.lines.last, "drain: session ended: ok (the pass limit)", label)
        }
    }

    /// The closing tail fetch reached the top: FINAL clears `replaying` (no anchor: the session began replaying),
    /// and the next session anchors.
    func testATailEndClearsReplaying() {
        let w = DrainWorld()
        w.ring.add(20)
        w.ring.tailPerFlush = 4
        w.setRing { $0.replaying = true }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertFalse(w.ringState.replaying)
        XCTAssertEqual(finalLines(w), ["drain: final: replay yes, replaying cleared, confirmation none, anchor none (a replay)"])
        w.pass(hour)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertNotNil(w.batches().last!.anchor)
    }

    // MARK: Background expiry

    /// WP-D2 ruling 2: the expiry asks the running session to finish; the fetch in flight is sealed, no fetch is
    /// written after it, and FINAL ends the session ok with no anchor. The next session is not asked.
    func testAnExpiryEndsTheSessionAtTheNextSafePoint() {
        for askInFlush in [false, true] {
            let label = askInFlush ? "asked in a FLUSH" : "asked in a fetch"
            let w = DrainWorld()
            w.ring.add(400)
            w.ring.perFetch = 8
            w.ring.logsClock = { _ in false }
            w.ring.fetchMode = { _, _ in .slow(ms: 200) }
            let engine = w.engine, serial = w.serial
            XCTAssertFalse(engine.finishSoon(), "no session runs; " + label)
            let outcome = ResultBox<(outcome: SessionOutcome, end: SessionEnd)>()
            w.sim.spawn { outcome.set(await engine.runSessionEnded(serial: serial)) }
            let flush = "write " + hexString([0x28, 0x01, 0x00])
            func flushes() -> Int { w.ring.events.filter { $0 == flush }.count }
            w.sim.runUntil(ms: w.now + 5_000)
            var steps = 0
            while (flushes() > w.ring.fetchStarts.count) != askInFlush, steps < 5_000 {
                w.sim.runUntil(ms: w.now + 1)
                steps += 1
            }
            let fetchesAtAsk = w.ring.fetchStarts.count
            XCTAssertGreaterThan(fetchesAtAsk, 1, label)
            XCTAssertTrue(engine.finishSoon(), label)
            w.sim.runUntil(ms: w.now + 3_600_000)
            XCTAssertEqual(outcome.value?.outcome, .ok, label)
            XCTAssertEqual(outcome.value?.end, .expiry, label)
            XCTAssertEqual(w.ring.fetchStarts.count, fetchesAtAsk, "no fetch after the expiry; " + label)
            XCTAssertEqual(w.log.count(containing: "drain: yield: the background time ran out"), 1, label)
            XCTAssertEqual(finalLines(w), ["drain: final: replay no, replaying off, confirmation none, anchor none (the background time ran out)"],
                           label)
            w.noteSealed()
            XCTAssertEqual(w.sealedRecords().last?.ringMs, w.ring.selected(from: w.ring.fetchStarts.last!).last?.ringMs,
                           "the last fetch's records are sealed; " + label)
            XCTAssertEqual(w.ringState.cursorMs, w.sealedRecords().last!.ringMs, label)
            XCTAssertEqual(w.ring.events.last, "disconnect", label)
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(w.log.count(containing: "yield"), 1, "the next session is not asked; " + label)
            XCTAssertEqual(w.sealedRecords().count, w.ring.store.count, label)
        }
    }

    /// The wizard's own session (R16) does not yield to an expiry: the wizard's run time is not the coordinator's.
    func testTheWizardsSessionIgnoresAnExpiry() {
        let w = DrainWorld()
        w.ring.add(40)
        w.ring.perFetch = 8
        w.ring.fetchMode = { _, _ in .slow(ms: 200) }
        w.enterPairing()
        let engine = w.engine, serial = w.serial
        let outcome = ResultBox<SessionOutcome>()
        w.sim.spawn { outcome.set(await engine.runSession(serial: serial, fromPairing: true)) }
        w.sim.runUntil(ms: w.now + 2_000)
        XCTAssertTrue(engine.finishSoon())
        w.sim.runUntil(ms: w.now + 3_600_000)
        XCTAssertEqual(outcome.value, .ok)
        XCTAssertEqual(w.log.count(containing: "yield"), 0)
        w.noteSealed()
        XCTAssertEqual(w.sealedRecords().count, 41, "drained to the top")
    }

    // MARK: Audit drain-3, drain-5, drain-6

    /// drain-3 (the audit's probe H): a capped ACCEPT, one spurious ff, and the fetch made again delivers the same
    /// capped window. That proves the marker's record, not the top: no `ff_at_top`, no `own_clock_missed`, no
    /// anchor from a capped fetch, `replaying` as it was; the next session drains the rest.
    func testACappedReReadIsNoTop() {
        for replaying in [false, true] {
            for logs in [true, false] {
                let label = "replaying \(replaying), logs \(logs)"
                let w = DrainWorld()
                let ring = w.ring
                ring.emptyIsFF = true
                ring.perFetch = 8
                ring.logsClock = { _ in logs }
                ring.add(6, step: 1_200_000)
                XCTAssertEqual(w.session(), .ok, label)
                w.upload()
                w.setRing { $0.fetchBackMs = 1000; if replaying { $0.replaying = true } }
                w.pass(hour)
                ring.add(20, step: 60_000)   // a backlog of more than one fetch
                let k0 = ring.fetchStarts.count
                ring.fetchMode = { k, _ in k == k0 + 2 ? .ff : .normal }   // one ff answer, nothing else
                let anchors = w.batches().compactMap(\.anchor).count
                XCTAssertEqual(w.session(), .ok, label)
                XCTAssertEqual(ring.fetchStarts.count - k0, 3, label)
                XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was delivered again, below the cap"), 1, label)
                XCTAssertFalse(w.ringState.ffAtTop, label)
                XCTAssertFalse(w.ringState.ownClockMissed, label)
                XCTAssertEqual(w.ringState.replaying, replaying, label)
                XCTAssertEqual(w.batches().compactMap(\.anchor).count, anchors, "no anchor from a capped fetch; " + label)
                XCTAssertEqual(w.lastEnd, .stoppedShort, label)
                ring.fetchMode = { _, _ in .normal }
                w.pass(hour)
                XCTAssertEqual(w.session(), .ok, label)
                w.upload()
                XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
                XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs, label)
            }
        }
    }

    /// drain-3, each guard alone: the anchor comes only from a fetch that says it reached the top. A fetch with
    /// `bytes_left` above 0 gives none, even when the next finds nothing more; and a fetch with nothing new that
    /// says bytes are left clears an earlier fetch's.
    func testAFetchThatSaysBytesAreLeftGivesNoAnchor() {
        for capped in [1, 2] {
            let label = "fetch \(capped) says bytes are left"
            let w = DrainWorld()
            w.ring.add(6)
            w.ring.fetchMode = { k, _ in k == capped ? .bytesLeft(16) : .normal }
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(w.ring.fetchStarts.count, 2, label)
            XCTAssertNil(w.batches().last!.anchor, label)
            XCTAssertEqual(finalLines(w), ["drain: final: replay no, replaying off, confirmation none, anchor none (the last fetch gives none)"],
                           label)
        }
    }

    /// drain-5: a rebase ("nothing for 6 hours"), then the re-read's last record shifted 1e10 ms in transit
    /// (under 180 days, so kept) becomes the marker; the ring answers 00 with nothing from it, and the session
    /// ends "marker lost". The marker it took is taken back first, so the cursor is not left above the data.
    func testMarkerLostTakesBackTheMarkerThisSessionTook() {
        let w = DrainWorld(lastEvidenceMs: DrainWorld.start - 6 * hour)
        let ring = w.ring
        ring.logsClock = { _ in false }
        ring.add(3)
        w.setRing { $0.cursorMs = 3000; $0.marker = w.marker(of: ring.store[2]) }
        ring.fetchMode = { k, start in
            guard k == 2 else { return .normal }
            var recs = ring.selected(from: start)
            let r = recs.removeLast()
            recs.append(SimRing.Stored(ringMs: r.ringMs + 10_000_000_000, tag: r.tag, uid: r.uid, body: r.body))
            let n = UInt8(recs.count)
            return .notifications(SimRing.chunks(recs, size: ring.chunkBytes) + [[0x2f, 0x0a, 0x42, n, 0, 100, 0, 0, 0, 0, 0x00, 0x00]])
        }
        XCTAssertEqual(w.session(), .error(reason: "marker lost"))
        XCTAssertEqual(w.log.count(containing: "rebase: nothing for 6 hours"), 1)
        XCTAssertEqual(w.log.count(containing: "marker lost: the marker this session took is taken back"), 1)
        XCTAssertEqual(w.ringState.cursorMs, 0, "not 1e10 ms above the data")
        XCTAssertNil(w.ringState.marker)
        XCTAssertTrue(w.ringState.replaying)
        ring.fetchMode = { _, _ in .normal }
        w.pass(hour)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        XCTAssertEqual(w.ringState.cursorMs, ring.store.last!.ringMs)
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
    }

    /// drain-6 (residual 4): a stored far-future record S delivered before the marker set the 180-day reference,
    /// so a second one, X2 (S + 1 day), after the marker was kept: marker, cursor and anchor 200 days ahead. Now the
    /// reference starts at the marker's record: X2 is skipped by both reads and left out, the cursor stays on the
    /// data. In sorted order S comes after the marker and was skipped before too.
    func testAStoredFarFutureRecordBeforeTheMarkerIsNoReference() {
        for order in [SimRing.Order.filter, .storageOrder, .sorted] {
            let label = "\(order)"
            let w = DrainWorld()
            let ring = w.ring
            ring.order = order
            ring.logsClock = { _ in false }
            ring.add(6)
            let s = ring.addStored(ringMs: ring.store.last!.ringMs + 200 * day)
            ring.add(1)
            XCTAssertEqual(w.session(), .ok, label)
            w.pass(hour)
            ring.add(2)
            let data = ring.store.last!
            let x2 = ring.addStored(ringMs: s.ringMs + day)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            let sealed = Set(w.sealedRecords().map { SimRing.uid(ofBody: $0.body) })
            XCTAssertFalse(sealed.contains(x2.uid), label)
            XCTAssertFalse(sealed.contains(s.uid), label)
            XCTAssertEqual(w.ringState.cursorMs, data.ringMs, label)
            XCTAssertTrue(w.batches().compactMap { ($0.anchor?["ring_ms"] as? NSNumber)?.uint64Value }.allSatisfy { $0 <= data.ringMs },
                          label)
            XCTAssertEqual(Set(w.neverUploaded.map(\.uid)), [s.uid, x2.uid], label)
        }
    }
}
