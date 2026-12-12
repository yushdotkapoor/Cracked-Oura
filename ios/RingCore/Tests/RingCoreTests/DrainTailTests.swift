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

    /// `bytes_left` above 0, or 32 records past the marker, is no tail: such a ring runs to the pass cap as before.
    func testATailNeedsBytesLeft0AndFewerThan32Records() {
        for (per, mode) in [(4, SimRing.FetchMode.bytesLeft(16)), (32, .normal)] {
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
            let expired = ResultBox<Bool>()
            let outcome = ResultBox<(outcome: SessionOutcome, end: SessionEnd)>()
            w.sim.spawn { outcome.set(await engine.runSessionEnded(serial: serial, finishSoon: { expired.value == true })) }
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
            expired.set(true)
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
        w.sim.spawn { outcome.set(await engine.runSession(serial: serial, fromPairing: true, finishSoon: { true })) }
        w.sim.runUntil(ms: w.now + 3_600_000)
        XCTAssertEqual(outcome.value, .ok)
        XCTAssertEqual(w.log.count(containing: "yield"), 0)
        w.noteSealed()
        XCTAssertEqual(w.sealedRecords().count, 41, "drained to the top")
    }

    /// WP-D2 review round 2: an expiry before the session starts is not lost (the engine used to clear an earlier ask
    /// at its start): the session yields at its first yield point, before any fetch.
    func testAnExpiryBeforeTheStartEndsTheSessionBeforeAnyFetch() {
        let w = DrainWorld()
        w.ring.add(10)
        let engine = w.engine, serial = w.serial
        let outcome = ResultBox<(outcome: SessionOutcome, end: SessionEnd)>()
        w.sim.spawn { outcome.set(await engine.runSessionEnded(serial: serial, finishSoon: { true })) }
        w.sim.runUntil(ms: w.now + 3_600_000)
        XCTAssertEqual(outcome.value?.outcome, .ok)
        XCTAssertEqual(outcome.value?.end, .expiry)
        XCTAssertEqual(w.ring.fetchStarts, [])
        XCTAssertEqual(w.log.count(containing: "drain: yield: the background time ran out"), 1)
    }

    /// An expiry reaches its own call's session only: a second caller's, refused while a session runs, does not end
    /// the running one (the shared engine's old flag did).
    func testAnExpiryReachesOnlyItsOwnCallsSession() {
        let w = DrainWorld()
        w.ring.add(40)
        w.ring.perFetch = 8
        w.ring.fetchMode = { _, _ in .slow(ms: 200) }
        let engine = w.engine, serial = w.serial
        let first = ResultBox<(outcome: SessionOutcome, end: SessionEnd)>()
        let second = ResultBox<SessionOutcome>()
        w.sim.spawn { first.set(await engine.runSessionEnded(serial: serial)) }
        w.sim.runUntil(ms: w.now + 2_000)
        w.sim.spawn { second.set(await engine.runSession(serial: serial, finishSoon: { true })) }
        w.sim.runUntil(ms: w.now + 3_600_000)
        XCTAssertEqual(second.value, .skipped(.alreadyRunning))
        XCTAssertEqual(first.value?.outcome, .ok)
        XCTAssertEqual(first.value?.end, .caughtUp)
        XCTAssertEqual(w.log.count(containing: "yield"), 0)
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
            // WP-D2 ruling R2: the second fetch, from the marker, brings nothing but says bytes are left: no top. Ruling
            // R8' (c): after the first said bytes were left, a second that brings nothing new contradicts it: no top
            // either, at the cost of one more session, which reads to the top.
            XCTAssertEqual(w.lastEnd, .stoppedShort, label)
            w.upload()
            w.pass(hour)
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(w.lastEnd, .caughtUp, label)
            w.upload()
            XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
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

    // MARK: Review round 1: rulings R1 to R4, and the rule T conditions no test held

    /// An answer delivering `records`, with `bytes_left` 0 and result 00 unless given.
    private func answer(_ ring: SimRing, _ records: [SimRing.Stored], left: UInt32 = 0, result: UInt8 = 0x00) -> SimRing.FetchMode {
        let n = records.count
        return .notifications(SimRing.chunks(records, size: ring.chunkBytes)
                              + [[0x2f, 0x0a, 0x42, UInt8(n & 0xff), UInt8(n >> 8), 100] + littleEndianBytes(UInt64(left), count: 4)
                                 + [0x00, result]])
    }

    /// Ruling R1 (seeds 484 and 1922): with `fetch_back_ms` at 1000 every fetch also brings a second of ring time
    /// below the marker. Counted, those replays took every tail fetch to 32 records or more and the session to the
    /// pass limit; only the records past the marker count.
    func testATailClosesWithFetchBackAt1000() {
        let w = DrainWorld()
        w.ring.add(30, step: 10)   // all within a second below the marker
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        w.setRing { $0.fetchBackMs = 1000 }
        w.pass(hour)
        w.ring.tailPerFlush = 9
        let before = w.ring.fetchStarts.count
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ring.fetchStarts.count - before, 3, "two tail fetches, the closing one")
        let fetches = Array(fetchLines(w).suffix(3))
        XCTAssertTrue(fetches.allSatisfy { $0.contains("back 1000,") }, "\(fetches)")
        XCTAssertTrue(fetches[0].contains("records 41, new 10,"), "the second below the marker: \(fetches)")
        XCTAssertTrue(fetches[2].contains("records 59, new 0,"), "every tail record so far is in the window: \(fetches)")
        XCTAssertEqual(w.log.count(containing: "drain: tail: 9 new left for the next session"), 1)
        XCTAssertEqual(w.lastEnd, .caughtUp)
        w.upload()
        XCTAssertEqual(w.neverUploaded.count, 9)
    }

    /// Ruling R2: a fetch the ring capped (`bytes_left` above 0) whose window ends at the marker brings nothing new
    /// but is no top: stopped short, `replaying` kept, no anchor. The 6-hour rule reads on.
    func testACappedFetchEndingAtTheMarkerIsNoTop() {
        let w = DrainWorld()
        let ring = w.ring
        ring.logsClock = { _ in false }
        ring.add(20, step: 10)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        w.setRing { $0.fetchBackMs = 1000; $0.replaying = true }
        ring.perFetch = 20
        ring.add(5, step: 10)
        w.pass(hour)
        XCTAssertEqual(w.session(), .ok)
        let fetch = fetchLines(w).last!
        XCTAssertTrue(fetch.contains("back 1000, result 00, n 20, left 80, envelopes 1, records 20, new 0,"), fetch)
        XCTAssertEqual(w.lastEnd, .stoppedShort)
        XCTAssertTrue(w.ringState.replaying)
        XCTAssertEqual(finalLines(w).last, "drain: final: replay yes, replaying kept, confirmation none, anchor none (nothing accepted)")
        w.pass(6 * hour)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "rebase: nothing for 6 hours"), 1)
        w.upload()
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
    }

    /// Rulings R3 and R3b' (the review's P7): rule T leaves records above the marker. After a counter restart the
    /// next session accepts them first, which keeps FRESH's own-clock rebase from running. It then anchored an old
    /// boot's ring_ms ahead of the counter and ended caught up with the new boot unread. Now it ends stopped short
    /// with no anchor, and so does every session whose own 0x42 is not delivered while `own_clock_missed` is set:
    /// the one an hour later reads nothing new either. The 6-hour rule's rebase reads the new boot and its own 0x42.
    func testACounterRestartAfterARuleTSessionIsNotCaughtUp() {
        let w = DrainWorld()
        let ring = w.ring   // filter order, logs every clock command
        ring.add(20)
        ring.tailPerFlush = 4
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.lastEnd, .caughtUp)
        XCTAssertTrue(w.ringState.clockRecordKnown)
        w.upload()
        ring.tailPerFlush = 0
        w.pass(hour)
        ring.reboot()
        ring.add(3)
        let anchors = w.batches().compactMap(\.anchor).count
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(Array(fetchLines(w).suffix(2).map { $0.contains("records 5, new 4,") || $0.contains("records 1, new 0,") }), [true, true],
                       "the rule T leftovers, then nothing: \(fetchLines(w).suffix(2))")
        XCTAssertEqual(w.lastEnd, .stoppedShort)
        XCTAssertEqual(w.batches().compactMap(\.anchor).count, anchors, "no anchor on an old boot's ring_ms")
        XCTAssertTrue(w.ringState.ownClockMissed)
        XCTAssertEqual(w.log.count(containing: "own clock record missed: no anchor, stopped below the top"), 1)
        w.upload()
        let newBoot = ring.store.filter { $0.ringMs < 10_000 && w.serverUids[$0.uid] == nil }
        XCTAssertEqual(newBoot.count, 4, "three records and the own 0x42, below the cursor")
        w.pass(hour)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.lastEnd, .stoppedShort, "its own 0x42 lies below the cursor too")
        XCTAssertEqual(w.log.count(containing: "own clock record missed: no anchor, stopped below the top"), 2,
                       "R3b' with nothing accepted (the review's mutant G1; R7 alone gives the end)")
        XCTAssertEqual(w.batches().compactMap(\.anchor).count, anchors)
        w.upload()
        XCTAssertEqual(newBoot.filter { w.serverUids[$0.uid] == nil }.count, 4, "not read an hour later")
        w.pass(6 * hour)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "rebase: nothing for 6 hours"), 1)
        XCTAssertEqual(w.lastEnd, .caughtUp, "the re-read delivers the own 0x42")
        XCTAssertEqual(w.batches().compactMap(\.anchor).count, anchors, "none from a replay")
        w.upload()
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
        w.pass(hour)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.lastEnd, .caughtUp)
        XCTAssertEqual(w.batches().compactMap(\.anchor).count, anchors + 1)
    }

    /// Ruling R4 (the review's F4): a record stored 200 days ahead. In sorted order every fetch from the marker
    /// skipped it: each was repeated and none was a tail fetch, so every session ran 400 fetches to the pass limit.
    /// Now what both reads of a repeat skipped is left out for the rest of the session: no repeat for it again, and
    /// rule T ignores it. Filter and storage order deliver it before the marker, a replay.
    func testAStoredFarFutureRecordDoesNotHoldOffRuleT() {
        for order in [SimRing.Order.sorted, .filter, .storageOrder] {
            let label = "\(order)"
            let w = DrainWorld()
            let ring = w.ring
            ring.order = order
            ring.add(20)
            let far = ring.addStored(ringMs: ring.store.last!.ringMs + 200 * day)
            ring.tailPerFlush = 4
            var fetches: [Int] = []
            for _ in 0 ..< 2 {
                let before = ring.fetchStarts.count
                XCTAssertEqual(w.session(), .ok, label)
                XCTAssertEqual(w.lastEnd, .caughtUp, label)
                fetches.append(ring.fetchStarts.count - before)
                w.upload()
                w.pass(hour)
            }
            XCTAssertEqual(fetches, order == .sorted ? [5, 5] : [5, 3], label)
            XCTAssertEqual(w.log.count(containing: "drain: tail: 4 new left"), 2, label)
            XCTAssertEqual(w.neverUploaded.filter { $0.uid != far.uid }.count, 4, "the closing fetch's tail; " + label)
        }
    }

    /// Rule T counts tail fetches in a row (the review's mutant T6): a fetch that is none, here one that says bytes
    /// are left, ends the row, and three more are needed.
    func testAFetchThatIsNoTailFetchEndsTheRow() {
        let w = DrainWorld()
        w.ring.add(10)
        w.ring.tailPerFlush = 4
        w.ring.fetchMode = { k, _ in k == 4 ? .bytesLeft(16) : .normal }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ring.fetchStarts.count, 7, "the backlog, two tail fetches, one that says bytes are left, three tail fetches")
        XCTAssertEqual(w.lastEnd, .caughtUp)
    }

    /// Rule T and a skip (the review's mutant T3): a record stored 200 days ahead appears past the marker at the
    /// third tail fetch, which is repeated and so ends the row. The repeat skips it too and leaves it out, but is no
    /// tail fetch: rule T ignores only what an earlier fetch left out.
    func testARepeatThatSkipsIsNoTailFetch() {
        let w = DrainWorld()
        let ring = w.ring
        ring.add(10)
        ring.tailPerFlush = 4
        let day = self.day
        var far: SimRing.Stored?
        ring.fetchMode = { k, _ in
            if k == 4 { far = ring.addStored(ringMs: ring.store.last!.ringMs + 200 * day) }
            return .normal
        }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(ring.fetchStarts.count, 8, "the backlog, two tail fetches, the skip and its repeat, three tail fetches")
        XCTAssertEqual(w.log.count(containing: "fetching again"), 1)
        XCTAssertEqual(w.lastEnd, .caughtUp)
        w.upload()
        XCTAssertEqual(w.neverUploaded.filter { $0.uid != far?.uid }.count, 4)
    }

    /// Rule T needs the fetch's last record to be new (the review's mutants T4 and T5): here the third tail fetch
    /// ends with the marker's record delivered again, so it is no tail fetch and the row starts again.
    func testATailFetchsLastRecordMustBeNew() {
        let w = DrainWorld()
        let ring = w.ring
        ring.add(10)
        ring.tailPerFlush = 4
        ring.fetchMode = { [self] k, start in
            guard k == 4 else { return .normal }
            let records = ring.selected(from: start)
            return answer(ring, records + [records[0]])
        }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(ring.fetchStarts.count, 7)
        XCTAssertEqual(w.lastEnd, .caughtUp)
        w.upload()
        XCTAssertEqual(w.neverUploaded.count, 4)
    }

    /// The closing tail fetch goes through FRESH (the review's mutant T11): on a ring known to log the clock whose
    /// own 0x42 never came, FRESH sets `own_clock_missed`, and the session ends stopped short with no anchor (R3).
    func testTheClosingTailFetchGoesThroughFresh() {
        let w = DrainWorld()
        w.ring.add(10)
        w.ring.tailPerFlush = 4
        w.ring.logsClock = { _ in false }
        w.setRing { $0.clockRecordKnown = true }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "drain: tail: 4 new left for the next session"), 1)
        XCTAssertTrue(w.ringState.ownClockMissed)
        XCTAssertEqual(w.log.count(containing: "own clock record missed: no anchor, stopped below the top"), 1)
        XCTAssertNil(w.batches().last!.anchor)
        XCTAssertEqual(w.lastEnd, .stoppedShort)
    }

    /// drain-6 by tag (the review's mutant D6e): the reference starts at the marker's own record, not at an earlier
    /// one with its ring_ms. In storage order the re-read from the marker B brings A (another tag, B's ring_ms), a
    /// record S stored 200 days ahead, then B, its last record and accepted before. S lies before the marker, a
    /// replay, and is not skipped: no repeat. The ring logs the clock from the second session on (R7), so B stays
    /// the marker after the first, and the second reads its own 0x42 at the end and is caught up.
    func testTheReferenceStartsAtTheMarkersRecordByTag() {
        let w = DrainWorld()
        let ring = w.ring
        ring.order = .storageOrder
        ring.logsClock = { $0 > 1 }
        ring.add(5)
        ring.add(1, tag: 0x61)
        let s = ring.addStored(ringMs: ring.store.last!.ringMs + 200 * day)
        ring.add(1, step: 0)
        let b = ring.store.last!
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ringState.marker, w.marker(of: b))
        w.pass(hour)
        let before = ring.fetchStarts.count
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "fetching again"), 1, "session 1's only")
        XCTAssertEqual(ring.fetchStarts.count - before, 2, "the re-read and the fetch at the top, no repeat")
        let fetch = fetchLines(w).suffix(2).first!
        XCTAssertTrue(fetch.contains("records 4, new 1, far ahead 0,"), fetch)
        XCTAssertEqual(w.lastEnd, .caughtUp)
        w.upload()
        XCTAssertEqual(w.neverUploaded.map(\.uid), [s.uid])
    }

    // MARK: Review round 2: rulings R2b, R5b and R7, and R4a's left-out set

    /// R4a's left-out set holds only what BOTH reads of a repeat skipped (the review's mutant K1; its probe
    /// ReviewK1Tests.testK1, copied and adapted). On a ring that logs no clock, fetch 1 delivers record 15 damaged
    /// (D, 200 days ahead) and is repeated; the repeat delivers record 13 damaged (E) and 15 clean, and stops before
    /// 13. Fetch 3, from 12, delivers the same damaged 15 again: only one read skipped D, so it is not left out and
    /// fetch 3 is repeated. Left out after either read, fetch 3 went unrepeated and its ACCEPT passed record 15.
    func testARecordOnlyOneReadOfARepeatSkippedIsNotLeftOut() {
        let w = DrainWorld()
        let ring = w.ring
        ring.logsClock = { _ in false }
        ring.add(10)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        ring.add(10)
        let r13 = ring.store[12].uid, r15 = ring.store[14].uid
        let day = self.day
        let first = ring.fetchStarts.count
        ring.fetchMode = { [self] k, start in
            let damaged = [1: r15, 2: r13, 3: r15][k - first]
            guard let damaged else { return .normal }
            return answer(ring, ring.selected(from: start).map {
                $0.uid == damaged ? SimRing.Stored(ringMs: $0.ringMs + 200 * day, tag: $0.tag, uid: $0.uid, body: $0.body) : $0
            })
        }
        w.pass(hour)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(Array(ring.fetchStarts[first...].prefix(5)), [10_000, 10_000, 12_000, 12_000, 20_000], "fetch 3 is repeated")
        XCTAssertEqual(w.log.count(containing: "stopping before a record only the repeat skipped"), 1)
        w.upload()
        ring.fetchMode = { _, _ in .normal }
        for _ in 0 ..< 3 {
            w.pass(hour)
            XCTAssertEqual(w.session(), .ok)
            w.upload()
        }
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
    }

    /// R4a's left-out set holds records, not ring_ms values (the review's mutant K2). In sorted order every fetch ends
    /// with a record stored 200 days ahead, left out after the first repeat. The fourth and fifth fetches deliver in
    /// its place a twin with its tag and ring_ms and another body: a skip of something new, so repeated.
    func testASkipAtALeftOutRingMsWithAnotherBodyIsRepeated() {
        let w = DrainWorld()
        let ring = w.ring
        ring.order = .sorted
        ring.add(10)
        ring.tailPerFlush = 4
        let far = ring.addStored(ringMs: ring.store.last!.ringMs + 200 * day)
        let twin = SimRing.Stored(ringMs: far.ringMs, tag: far.tag, uid: 0x7fff_0000,
                                  body: [0xdd] + littleEndianBytes(UInt64(0x7fff_0000), count: 4))
        ring.fetchMode = { [self] k, start in
            guard k == 4 || k == 5 else { return .normal }
            return answer(ring, ring.selected(from: start).map { $0.uid == far.uid ? twin : $0 })
        }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "fetching again"), 2, "the far record at the first fetch, its twin at the fourth")
        XCTAssertEqual(ring.fetchStarts.count, 8, "the read and its repeat, a tail fetch, the twin and its repeat, three tail fetches")
        XCTAssertEqual(w.lastEnd, .caughtUp)
    }

    /// A ring that logs no clock and answers ff when empty, read once, then `ff_at_top` and `fetch_back_ms` 1000
    /// (and `replaying` if asked) set and 30 records written an hour later: the review's A3 and A4.
    private func ffAtTopRing(replaying: Bool) -> DrainWorld {
        let w = DrainWorld()
        w.ring.logsClock = { _ in false }
        w.ring.emptyIsFF = true
        w.ring.add(50)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        w.setRing { $0.fetchBackMs = 1000; $0.ffAtTop = true; $0.replaying = replaying }
        w.ring.add(30)
        w.pass(hour)
        return w
    }

    /// Ruling R2b, the review's probe A4 (ReviewProbeTests.testFFAtTheTopWithBytesLeft, copied and adapted): on the
    /// [M 7] row an ff whose `bytes_left` is above 0 is no top, as R2 rules for 00: stopped short. The second row
    /// adds a pending re-read, kept (R7 alone ends this clock-less ring stopped short; `replaying` shows R2b). The
    /// next session reads on.
    func testAnFFThatSaysBytesAreLeftIsNoTop() {
        for replaying in [false, true] {
            let w = ffAtTopRing(replaying: replaying)
            let first = w.ring.fetchStarts.count
            let ff: [UInt8] = [0x2f, 0x0a, 0x42, 0, 0, 100, 0x00, 0x10, 0, 0, 0x00, 0xff]   // ff, n 0, bytes_left 4096
            w.ring.fetchMode = { k, _ in k == first + 1 ? .notifications([ff]) : .normal }
            XCTAssertEqual(w.session(), .ok)
            XCTAssertEqual(w.ring.fetchStarts.count - first, 1)
            XCTAssertTrue(fetchLines(w).last!.contains("back 1000, result ff, n 0, left 4096,"), fetchLines(w).last!)
            XCTAssertEqual(w.lastEnd, .stoppedShort, "A4: caught up after bytes_left > 0")
            XCTAssertEqual(w.ringState.replaying, replaying)
            w.upload()
            XCTAssertEqual(w.neverUploaded.count, 30)
            w.pass(hour)
            XCTAssertEqual(w.session(), .ok)
            w.upload()
            XCTAssertEqual(w.neverUploaded.map(\.uid), [])
        }
    }

    /// Ruling R7, the review's probe A3 (ReviewProbeTests.testSpuriousFFOnAnFFAtTopRingAtBack1000, copied and
    /// adapted): one spurious ff at the session's first fetch, on a ring that learned ff at the top. The [M 7] row
    /// takes it for the top; with no own 0x42 delivered the session is not caught up with 30 records unread. The next
    /// session reads them.
    func testASpuriousFFAtTheFirstFetchIsNotCaughtUp() {
        let w = ffAtTopRing(replaying: false)
        let first = w.ring.fetchStarts.count
        w.ring.fetchMode = { k, _ in k == first + 1 ? .ff : .normal }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ring.fetchStarts.count - first, 1)
        XCTAssertEqual(w.lastEnd, .stoppedShort)
        w.upload()
        XCTAssertEqual(w.neverUploaded.count, 30)
        w.pass(hour)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
    }

    /// Ruling R5b, the review's probe A1 (ReviewProbeTests.testEmpty00AtCursor0NoMarker, copied and adapted): an
    /// empty 00 at cursor 0 with no marker, the ring holding records, is no top, as R5 rules for ff: stopped short.
    /// The second row adds a pending re-read from 0, kept (R7 alone ends the first session stopped short). The next
    /// session reads it all.
    func testAnEmpty00AtCursor0WithNoMarkerIsNoTop() {
        for replaying in [false, true] {
            let w = DrainWorld()
            w.ring.add(50)
            w.setRing { $0.replaying = replaying }
            w.ring.fetchMode = { k, _ in k == 1 ? .result(0x00) : .normal }
            XCTAssertEqual(w.session(), .ok)
            XCTAssertEqual(w.ring.fetchStarts, [0])
            XCTAssertEqual(w.lastEnd, .stoppedShort, "A1: caught up with 50 unread")
            XCTAssertEqual(w.ringState.replaying, replaying)
            w.upload()
            XCTAssertEqual(w.neverUploaded.count, w.ring.store.count, "nothing read")
            w.pass(hour)
            XCTAssertEqual(w.session(), .ok)
            w.upload()
            XCTAssertEqual(w.neverUploaded.map(\.uid), [])
        }
    }

    /// Ruling R5b, the review's probe A2 (ReviewProbeTests.testRebaseThenEmpty00, copied and adapted): the marker
    /// lost, and the rebase's re-read from 0 answered by an empty 00 on a ring that logs no clock: stopped short with
    /// `replaying` kept, not caught up with 30 records unread.
    func testARebaseReReadAnsweredByAnEmpty00IsNoTop() {
        let w = DrainWorld()
        let ring = w.ring
        ring.logsClock = { _ in false }
        ring.add(50)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        ring.add(30)
        w.pass(hour)
        let first = ring.fetchStarts.count
        ring.fetchMode = { k, _ in (first + 1 ... first + 4).contains(k) ? .result(0x00) : .normal }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "rebase: marker lost"), 1)
        XCTAssertEqual(ring.fetchStarts.count - first, 4, "back 0, 100 and 1000, then the re-read from 0")
        XCTAssertEqual(ring.fetchStarts.last, 0)
        XCTAssertEqual(w.lastEnd, .stoppedShort)
        XCTAssertTrue(w.ringState.replaying)
        w.upload()
        XCTAssertEqual(w.neverUploaded.count, 30)
        w.pass(hour)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
    }

    /// Ruling R7 (the review's P7 on a ring that logs no clock): a counter restart after a rule T session, then
    /// sessions an hour apart. Nothing shows such a ring the restart, so no session ends caught up, the new boot
    /// unread or not.
    func testARingThatLogsNoClockNeverEndsCaughtUp() {
        for order in [SimRing.Order.filter, .sorted, .storageOrder] {
            let w = DrainWorld()
            let ring = w.ring
            ring.order = order
            ring.logsClock = { _ in false }
            ring.add(20)
            ring.tailPerFlush = 4
            XCTAssertEqual(w.session(), .ok, "\(order)")
            var ends = [w.lastEnd]
            w.upload()
            ring.tailPerFlush = 0
            w.pass(hour)
            ring.reboot()
            ring.add(3)
            for k in 0 ..< 9 {
                if k > 0 {
                    w.pass(hour)
                    ring.add(2)
                }
                XCTAssertEqual(w.session(), .ok, "\(order) s\(k)")
                ends.append(w.lastEnd)
                w.upload()
            }
            XCTAssertEqual(ends, Array(repeating: .stoppedShort, count: 10), "\(order)")
        }
    }

    /// Ruling R7a' (WP-D2 review round 2): the own 0x42 came only in a fetch that is then rolled back. An ff sends the
    /// confirming fetch, which ends at the marker the session started from: the rolled-back fetch's records, the own
    /// 0x42 among them, are not delivered again. The rollback takes back `ownClockKept`, and the fetch that rolled
    /// back is no top (ruling R8' (a)): stopped short, for either reason (testAFetchAfterARollbackMayReachTheTop's P5
    /// pins the restore alone). FRESH still counts the delivery (`ownClockSeen`): no `own_clock_missed`. The next session
    /// reads it all again, as a replay, and is caught up.
    func testAnOwnClockRecordOnlyARolledBackFetchDeliveredIsNotSeen() {
        let w = DrainWorld()
        let ring = w.ring
        ring.add(20)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.lastEnd, .caughtUp)
        w.upload()
        w.setRing { $0.fetchBackMs = 1000 }
        let top = w.ringState.cursorMs
        w.pass(hour)
        ring.add(5)
        let first = ring.fetchStarts.count
        ring.fetchMode = { [self] k, start in
            k == first + 2 ? .ff : k == first + 3 ? answer(ring, ring.selected(from: start).filter { $0.ringMs <= top }) : .normal
        }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(ring.fetchStarts.count - first, 3, "the read, the ff, the confirming fetch")
        XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1)
        XCTAssertEqual(w.ringState.cursorMs, top)
        XCTAssertEqual(w.lastEnd, .stoppedShort)
        XCTAssertFalse(w.ringState.ownClockMissed, "FRESH: it was delivered, so no restart (round 4 item 14)")
        XCTAssertTrue(w.ringState.replaying)
        w.upload()
        ring.fetchMode = { _, _ in .normal }
        w.pass(hour)
        ring.add(3)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.lastEnd, .caughtUp)
        XCTAssertFalse(w.ringState.ownClockMissed)
        XCTAssertFalse(w.ringState.replaying)
        w.upload()
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
    }

    /// Ruling R7a', the review's probe B: the confirming fetch delivers the own 0x42 again but not the tail record that
    /// was the marker. The re-delivery counts (`ownClockKept`), and no `own_clock_missed`. The session still ends
    /// stopped short, by ACCEPT's rule that a fetch whose records past the marker were all accepted earlier in this
    /// session is no top, and by ruling R8' (a) (that fetch rolled back): the marker moves to the fetch's last record, the
    /// own 0x42, and the next session reads on.
    func testAnOwnClockRecordDeliveredAgainBelowAMissingMarkerIsNoTop() {
        let w = DrainWorld()
        let ring = w.ring
        ring.add(20)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        w.setRing { $0.fetchBackMs = 1000 }
        w.pass(hour)
        ring.add(5)
        ring.tailPerFlush = 2
        let first = ring.fetchStarts.count
        var own: UInt64 = 0
        ring.fetchMode = { [self] k, start in
            guard k - first == 2 || k - first == 3 else { return .normal }
            if k - first == 2 { return .ff }
            own = ring.store.last { $0.tag == 0x42 }!.ringMs
            return answer(ring, ring.selected(from: start).filter { $0.ringMs <= own })
        }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(ring.fetchStarts.count - first, 3)
        XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1)
        XCTAssertTrue(fetchLines(w).last!.contains("records 8, new 0,"), fetchLines(w).last!)
        XCTAssertEqual(w.ringState.cursorMs, own, "the marker on the fetch's last record")
        XCTAssertEqual(w.lastEnd, .stoppedShort)
        XCTAssertEqual(w.log.count(containing: "own clock record missed"), 0)
        XCTAssertFalse(w.ringState.ownClockMissed)
        w.upload()
        ring.fetchMode = { _, _ in .normal }
        ring.tailPerFlush = 0
        w.pass(hour)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.lastEnd, .caughtUp)
        w.upload()
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
    }

    /// Ruling R7a', the other side: after the rollback the confirming fetch delivers the own 0x42 again with new tail
    /// records past the marker, and the session reads on to rule T's end. A fetch that stood kept it: caught up.
    func testAnOwnClockRecordDeliveredAgainAfterARollbackCounts() {
        let w = DrainWorld()
        let ring = w.ring
        ring.add(20)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        w.setRing { $0.fetchBackMs = 1000 }
        w.pass(hour)
        ring.add(5)
        ring.tailPerFlush = 2
        let first = ring.fetchStarts.count
        var lastOfFirst: UInt32?
        ring.fetchMode = { [self] k, start in
            switch k - first {
            case 1: lastOfFirst = ring.store.last!.uid; return .normal
            case 2: return .ff
            case 3: return answer(ring, ring.selected(from: start).filter { $0.uid != lastOfFirst })
            default: return .normal
            }
        }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1)
        XCTAssertEqual(w.log.count(containing: "drain: tail:"), 1)
        XCTAssertEqual(w.lastEnd, .caughtUp)
        XCTAssertFalse(w.ringState.ownClockMissed)
    }

    /// Rulings R2b and R7 on a ring that logs the clock, so the end pins R2b: the session's first fetch accepts the new
    /// records and its own 0x42, and the next answers ff while delivering the marker's record again (so no fetch is
    /// made again) and reaches the [M 7] row. With `bytes_left` 0 that is the top: caught up. With 4096 it is not.
    func testAnFFAtTheTopIsTheTopOnlyWithNoBytesLeft() {
        for (left, end) in [(UInt32(0), SessionEnd.caughtUp), (4096, .stoppedShort)] {
            let w = DrainWorld()
            let ring = w.ring
            ring.add(10)
            XCTAssertEqual(w.session(), .ok)
            w.upload()
            w.setRing { $0.fetchBackMs = 1000 }
            w.pass(hour)
            ring.add(5)
            let first = ring.fetchStarts.count
            ring.fetchMode = { [self] k, start in k == first + 2 ? answer(ring, ring.selected(from: start), left: left, result: 0xff) : .normal }
            XCTAssertEqual(w.session(), .ok)
            XCTAssertEqual(ring.fetchStarts.count - first, 2, "left \(left)")
            XCTAssertEqual(w.log.count(containing: "fetching the marker's record again"), 0, "left \(left)")
            XCTAssertTrue(fetchLines(w).last!.contains("result ff, n 2, left \(left),"), fetchLines(w).last!)
            XCTAssertEqual(w.lastEnd, end, "left \(left)")
        }
    }

    /// Rulings R5, R5b and R7 on a ring that logs the clock, so the end pins R5 and R5b: the session's first fetch
    /// accepts its own 0x42, the marker is then lost (three empty 00s), and the rebase's re-read from 0 is answered ff
    /// (R5) or an empty 00 (R5b): no top, stopped short, as on a ring that learned ff at the top (the review's mutant
    /// F1). Answered in full, the same session reads to the top and is caught up.
    func testAnEmptyReReadFrom0IsNoTopOnARingThatLogsTheClock() {
        for (reRead, end) in [(SimRing.FetchMode.ff, SessionEnd.stoppedShort), (.result(0x00), .stoppedShort), (.normal, .caughtUp)] {
            let label = "\(reRead)"
            let w = DrainWorld()
            let ring = w.ring
            ring.add(10)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            w.setRing { $0.ffAtTop = true }
            w.pass(hour)
            ring.add(5)
            let first = ring.fetchStarts.count
            ring.fetchMode = { k, _ in
                switch k - first {
                case 2 ... 4: return .result(0x00)
                case 5: return reRead
                default: return .normal
                }
            }
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(w.log.count(containing: "rebase: marker lost"), 1, label)
            XCTAssertEqual(ring.fetchStarts[first + 4], 0, "the re-read; " + label)
            XCTAssertEqual(w.lastEnd, end, label)
            w.upload()
            ring.fetchMode = { _, _ in .normal }
            w.pass(hour)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
        }
    }

    /// Ruling R7's other side: a ring that logs the clock ends caught up at the top, its own 0x42 delivered, also when
    /// that is the only new record.
    func testARingThatLogsTheClockEndsCaughtUpAtTheTop() {
        let w = DrainWorld()
        w.ring.add(10)
        var ends: [SessionEnd?] = []
        for n in 0 ..< 3 {
            if n > 0 { w.pass(hour) }
            if n == 1 { w.ring.add(3) }
            XCTAssertEqual(w.session(), .ok)
            ends.append(w.lastEnd)
            w.upload()
        }
        XCTAssertEqual(ends, [.caughtUp, .caughtUp, .caughtUp])
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
    }

    // MARK: Review rounds 3 and 4: rulings R8' and R9

    /// A ring that logs the clock, in `order`, read once, then `fetch_back_ms` 1000, `add` records written an hour
    /// later, and `tail` records at every flush: the review's probes start here.
    private func readOnceRing(_ order: SimRing.Order, add: Int = 2, tail: Int = 3) -> DrainWorld {
        let w = DrainWorld()
        w.ring.order = order
        w.ring.add(20)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        w.setRing { $0.fetchBackMs = 1000 }
        w.pass(hour)
        w.ring.add(add)
        w.ring.tailPerFlush = tail
        return w
    }

    /// After a session that stopped short: one more, an hour later, with the ring answering as usual, reads to the top.
    private func nextSessionReadsEverything(_ w: DrainWorld, _ label: String, end: SessionEnd = .caughtUp) {
        w.upload()
        w.ring.fetchMode = { _, _ in .normal }
        w.ring.tailPerFlush = 0
        w.pass(hour)
        XCTAssertEqual(w.session(), .ok, label)
        XCTAssertEqual(w.lastEnd, end, label)
        w.upload()
        XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
    }

    /// Ruling R8' (a), the review's probe P4 (ReviewFixTests.testP4AFetchThatRollsBackIsNoTop, copied and adapted):
    /// the fetch that rolls back an ACCEPT is never the top. Fetch 1 keeps the own 0x42; fetch 2 confirms it and is
    /// accepted. Fetch 3 answers a spurious ff, after `burst` more records were written. The confirming fetch, from
    /// fetch 2's start, ends at fetch 1's last record, so it omits all of fetch 2's records. The rollback puts the
    /// marker back on that record, where the confirming fetch ends: stopped short, not caught up with the records
    /// above unread. The confirming fetch answers 00 (the main ACCEPT) or ff with its records (the [M 7] row, which
    /// learns no `ff_at_top` from it). The next session reads it all.
    func testAFetchThatRollsBackIsNeverTheTop() {
        for order in [SimRing.Order.filter, .storageOrder, .sorted] {
            for burst in [0, 40] {
                for result: UInt8 in [0x00, 0xff] {
                    let label = "\(order), burst \(burst), result \(result)"
                    let w = readOnceRing(order)
                    let ring = w.ring
                    let first = ring.fetchStarts.count
                    var m1: UInt64 = 0
                    var ownInFirst = false
                    ring.fetchMode = { [self] k, start in
                        switch k - first {
                        case 1:
                            m1 = ring.store.last!.ringMs
                            ownInFirst = ring.selected(from: start).contains { $0.tag == 0x42 }
                            return .normal
                        case 3:
                            ring.add(burst)
                            return .ff
                        case 4: return answer(ring, ring.selected(from: start).filter { $0.ringMs <= m1 }, result: result)
                        default: return .normal
                        }
                    }
                    XCTAssertEqual(w.session(), .ok, label)
                    XCTAssertTrue(ownInFirst, label)
                    XCTAssertEqual(ring.fetchStarts.count - first, 4, label)
                    XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1, label)
                    XCTAssertEqual(w.ringState.cursorMs, m1, label)
                    XCTAssertEqual(w.lastEnd, .stoppedShort, label)
                    XCTAssertTrue(w.ringState.replaying, label)
                    XCTAssertFalse(w.ringState.ffAtTop, "nothing learned from it; " + label)
                    w.upload()
                    XCTAssertEqual(w.neverUploaded.count, burst + 3, "the burst and fetch 2's tail; " + label)
                    nextSessionReadsEverything(w, label)
                }
            }
        }
    }

    /// Ruling R8''s other side, the review's probes P2, P2b and P5 (ReviewR7aTests's
    /// testP2ARollbackOfALaterFetchKeepsAnEarlierConfirmedOwnClock, ReviewR7a2Tests's testP2bOnlyTheRestoreVouches,
    /// ReviewFixTests's testP5AnOwnClockRecordOnlyARolledBackFetchKeptIsNoVoucherAtALaterTop, copied and adapted): the
    /// confirming fetch after a spurious ff omits the rolled-back fetch's last record and the own 0x42 but brings new
    /// tail records, so the session reads on and later fetches reach the top as usual, by rule T. Rows:
    /// - P2: fetch 2 rolled back; only the confirming fetch omits the own 0x42, later fetches deliver it again.
    /// - P2b: fetch 2 rolled back; no answer after the ff delivers the own 0x42: only the rollback's restore vouches
    ///   (fetch 1 kept it, fetch 2 confirmed fetch 1), so caught up. A restore to false ends it stopped short.
    /// - P5: fetch 1, which kept the own 0x42, rolled back, and no later answer delivers it: the restore takes it
    ///   back, so stopped short (with no restore it would stand). FRESH still counts it: no `own_clock_missed`.
    /// - P2r: P2 with `replaying` set when the session starts. The rollback leaves `replaying_by_rollback` unset (it
    ///   did not set `replaying`), so FINAL clears `replaying` at the top: every record this session sealed is then at
    ///   or below the cursor.
    func testAFetchAfterARollbackMayReachTheTop() {
        for (row, rolled, everyAnswer, end) in [("P2", 2, false, SessionEnd.caughtUp), ("P2b", 2, true, .caughtUp),
                                                ("P5", 1, true, .stoppedShort), ("P2r", 2, false, .caughtUp)] {
            let w = readOnceRing(.filter)
            let ring = w.ring
            if row == "P2r" { w.setRing { $0.replaying = true } }
            let first = ring.fetchStarts.count
            let sealedBefore = w.sealOrder.count
            var marker: UInt32?
            var ownInFirst = false
            ring.fetchMode = { [self] k, start in
                let i = k - first
                if i == 1 { ownInFirst = ring.selected(from: start).contains { $0.tag == 0x42 } }
                if i == rolled { marker = ring.store.last!.uid }
                if i == rolled + 1 { return .ff }
                if i == rolled + 2 { return answer(ring, ring.selected(from: start).filter { $0.uid != marker && $0.tag != 0x42 }) }
                if i > rolled + 2, everyAnswer { return answer(ring, ring.selected(from: start).filter { $0.tag != 0x42 }) }
                return .normal
            }
            XCTAssertEqual(w.session(), .ok, row)
            XCTAssertTrue(ownInFirst, row)
            XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1, row)
            XCTAssertEqual(w.log.count(containing: "drain: tail:"), 1, row)
            XCTAssertEqual(w.lastEnd, end, row)
            XCTAssertFalse(w.ringState.ownClockMissed, row)
            if row == "P2r" {
                XCTAssertFalse(w.ringState.replaying, row)
                let above = w.sealedRecords(since: sealedBefore).filter { $0.ringMs > w.ringState.cursorMs }
                XCTAssertEqual(above.count, 0, "sealed this session above the cursor; " + row)
            }
            nextSessionReadsEverything(w, row)
        }
    }

    /// Ruling R8' (b), the review's probe P6 (ReviewFixTests.testP6ASkipRepeatThatEndsAtTheMarkerIsTheTop, copied and
    /// adapted): fetch 1 keeps the own 0x42; fetch 2 brings `burst` more records and a record 200 days ahead, skipped,
    /// so it is made again; the repeat, from the same start, ends at fetch 1's last record: it lacks records the first
    /// read delivered, so it is no top, answered 00 (the main ACCEPT) or ff (the [M 7] row). Stopped short; the next
    /// session reads it all. With `confirming`, the read with the far record is the confirming fetch after a spurious
    /// ff, and the repeat delivers the marker's record again: it teaches no `ff_at_top` either (the addendum).
    func testASkipRepeatThatLacksARecordTheFirstReadDeliveredIsNeverTheTop() {
        for order in [SimRing.Order.filter, .storageOrder, .sorted] {
            for burst in [0, 40] {
                for result: UInt8 in [0x00, 0xff] {
                    for confirming in [false, true] {
                        let label = "\(order), burst \(burst), result \(result), confirming \(confirming)"
                        let w = readOnceRing(order)
                        let ring = w.ring
                        let first = ring.fetchStarts.count
                        let skipAt = confirming ? 4 : 2
                        var end: UInt64 = 0
                        let day = self.day
                        ring.fetchMode = { [self] k, start in
                            switch k - first {
                            case 1 where !confirming, 2 where confirming: end = ring.store.last!.ringMs; return .normal
                            case 3 where confirming: return .ff
                            case skipAt:
                                ring.add(burst)
                                let recs = ring.selected(from: start)
                                let far = SimRing.Stored(ringMs: recs.last!.ringMs + 200 * day, tag: 0x60, uid: 0x7fff_0001,
                                                         body: [0xdd] + littleEndianBytes(UInt64(0x7fff_0001), count: 4))
                                return answer(ring, recs + [far])
                            case skipAt + 1: return answer(ring, ring.selected(from: start).filter { $0.ringMs <= end }, result: result)
                            default: return .normal
                            }
                        }
                        XCTAssertEqual(w.session(), .ok, label)
                        XCTAssertEqual(ring.fetchStarts.count - first, skipAt + 1, label)
                        XCTAssertEqual(ring.fetchStarts[first + skipAt - 1], ring.fetchStarts[first + skipAt], "the repeat; " + label)
                        XCTAssertEqual(w.log.count(containing: "more than 180 days above the records before; fetching again"), 1, label)
                        XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was delivered again"), confirming ? 1 : 0, label)
                        XCTAssertEqual(w.lastEnd, .stoppedShort, label)
                        XCTAssertFalse(w.ringState.ffAtTop, "nothing learned from it; " + label)
                        nextSessionReadsEverything(w, label)
                    }
                }
            }
        }
    }

    /// Ruling R8' (c), the review's probe P7 (ReviewFix2Tests.testP7AShortAnswerAfterACappedAcceptIsTheTop, copied and
    /// adapted): fetch 2 is cut at the ring's cap, 20 records with bytes left; a later fetch, from its last record,
    /// brings nothing new. It contradicts the cap: no top, stopped short with 31 records unread; the next session
    /// reads them. Rows: that fetch right after the cap; or after a spurious ff, as the confirming fetch, which
    /// delivers the marker again and answers 00 (the main ACCEPT) or ff (the [M 7] row). The ff between brings
    /// nothing new, so it does not answer the cap: (c) holds until a fetch brings new records. No row learns
    /// `ff_at_top` (the addendum), neither at the [M 7] row nor where the marker's record is delivered again.
    func testANothingAnswerAfterACappedFetchIsNeverTheTop() {
        for order in [SimRing.Order.filter, .storageOrder, .sorted] {
            for (row, ff, result) in [("P7", false, UInt8(0x00)), ("P7 after an ff, 00", true, 0x00), ("P7 after an ff, ff", true, 0xff)] {
                let label = "\(order), \(row)"
                let w = readOnceRing(order)
                let ring = w.ring
                let first = ring.fetchStarts.count
                var m2: UInt64 = 0
                let linesBefore = fetchLines(w).count
                ring.fetchMode = { [self] k, start in
                    switch k - first {
                    case 1: ring.perFetch = 20; return .normal
                    case 2: ring.add(40); m2 = ring.selected(from: start).last!.ringMs; return .normal
                    case 3 where ff: return .ff
                    case 3, 4: return answer(ring, ring.selected(from: start).filter { $0.ringMs <= m2 }, result: result)
                    default: return .normal
                    }
                }
                XCTAssertEqual(w.session(), .ok, label)
                XCTAssertEqual(ring.fetchStarts.count - first, ff ? 4 : 3, label)
                XCTAssertFalse(fetchLines(w)[linesBefore + 1].contains("left 0,"), "the capped fetch; " + label)
                XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was delivered again"), ff ? 1 : 0, label)
                XCTAssertFalse(w.ringState.ffAtTop, "nothing learned from it; " + label)
                XCTAssertEqual(w.ringState.cursorMs, m2, label)
                XCTAssertEqual(w.lastEnd, .stoppedShort, label)
                ring.perFetch = 4096
                nextSessionReadsEverything(w, label)
            }
        }
    }

    // MARK: Rulings R8' addenda 3 and 4: a fetch that contradicts by (b) or (c) teaches nothing

    /// A record 200 days above `last`: skipped, so its fetch is made again.
    private func farRecord(above last: SimRing.Stored) -> SimRing.Stored {
        SimRing.Stored(ringMs: last.ringMs + 200 * day, tag: 0x60, uid: 0x7fff_0001,
                       body: [0xdd] + littleEndianBytes(UInt64(0x7fff_0001), count: 4))
    }

    /// No `fetch_back_ms` widening is persisted by the ACCEPT of a contradicting fetch. (c): the cap, a spurious ff
    /// at `fetch_back_ms` 0 (widened to 100 in memory), then nothing new (the ACCEPT with nothing new). (b): a
    /// spurious ff at 0, the read with a far record at 100, and a repeat that ends at the second new record (the
    /// ACCEPT with new records), then the link is lost: no evidence from that repeat either. "(b) nothing new": the
    /// same, but the repeat ends at the marker (the ACCEPT with nothing new), and the session ends stopped short.
    func testAContradictingFetchLearnsNoFetchBackOrEvidence() {
        for row in ["(c)", "(b)", "(b) nothing new"] {
            let w = readOnceRing(.filter, add: 5, tail: 0)
            let ring = w.ring
            w.setRing { $0.fetchBackMs = 0 }
            let evidence = w.ringState.lastNewDataMs
            let first = ring.fetchStarts.count
            var m2 = w.ringState.cursorMs   // "(b) nothing new": the repeat ends at the marker
            ring.fetchMode = { [self] k, start in
                switch (row, k - first) {
                case ("(c)", 1): ring.perFetch = 20; return .normal
                case ("(c)", 2): ring.add(40); m2 = ring.selected(from: start).last!.ringMs; return .normal
                case ("(c)", 3), ("(b)", 1), ("(b) nothing new", 1): return .ff
                case ("(c)", 4), ("(b) nothing new", 3): return answer(ring, ring.selected(from: start).filter { $0.ringMs <= m2 })
                case ("(b)", 2), ("(b) nothing new", 2):
                    let recs = ring.selected(from: start)
                    return answer(ring, recs + [farRecord(above: recs.last!)])
                case ("(b)", 3): return answer(ring, Array(ring.selected(from: start).prefix(3)))   // the marker and two new
                case ("(b)", 4): return .dropAfterChunks(1)
                default: return .normal
                }
            }
            let outcome = w.session()
            XCTAssertEqual(ring.fetchStarts.count - first, row == "(b) nothing new" ? 3 : 4, row)
            let ff = row == "(c)" ? 2 : 0
            XCTAssertEqual(ring.fetchStarts[first + ff + 1] + 100, ring.fetchStarts[first + ff], "widened; " + row)
            XCTAssertEqual(w.ringState.fetchBackMs, 0, "no widening learned; " + row)
            if row == "(b)" {
                guard case .error = outcome else { return XCTFail("the link was lost") }
                XCTAssertEqual(w.log.count(containing: "fetching again"), 1, row)
                XCTAssertFalse(fetchLines(w)[fetchLines(w).count - 2].contains(", new 0,"), "the repeat brought new records")
                XCTAssertEqual(w.ringState.lastNewDataMs, evidence, "no evidence from the repeat; " + row)
            } else {
                XCTAssertEqual(w.lastEnd, .stoppedShort, row)
                if row != "(c)" { XCTAssertEqual(w.log.count(containing: "fetching again"), 1, row) }
            }
            ring.perFetch = 4096
            nextSessionReadsEverything(w, row)
        }
    }

    /// No clock record is learned from a contradicting fetch: on a ring whose clock record is not known yet, a skip
    /// repeat delivers this session's own 0x42 as new but not the tail records the first read delivered after it
    /// (R8' (b)). The fetches after it are clean, but the 0x42 is not new to them: the next session learns it.
    func testAShortRepeatLearnsNoClockRecord() {
        let w = readOnceRing(.filter)
        let ring = w.ring
        w.setRing { $0.clockRecordKnown = false }
        let first = ring.fetchStarts.count
        ring.fetchMode = { [self] k, start in
            switch k - first {
            case 1: let recs = ring.selected(from: start); return answer(ring, recs + [farRecord(above: recs.last!)])
            case 2:
                let recs = ring.selected(from: start)
                return answer(ring, Array(recs[...recs.lastIndex { $0.tag == 0x42 }!]))   // this session's own 0x42
            default: return .normal
            }
        }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "fetching again"), 1)
        XCTAssertFalse(fetchLines(w)[fetchLines(w).count - 2].contains(", new 0,"), "the repeat brought the 0x42 as new")
        XCTAssertFalse(w.ringState.clockRecordKnown, "not learned from the repeat")
        nextSessionReadsEverything(w, "next")
        XCTAssertTrue(w.ringState.clockRecordKnown, "a clean fetch teaches it")
    }

    /// No anchor from a contradicting fetch. "repeat": a skip repeat that ends at the second new record (R8' (b)) is
    /// accepted, and the fetch after it answers the same window; the repeat's anchor would be stale, as records the
    /// first read delivered above it were written before its summary. "earlier fetch": fetch 1 is clean, then a far
    /// record and a repeat that ends at the marker: the session ends on a contradicting fetch, so it sends no anchor
    /// at all (FRESH would drop one on a ring whose own 0x42 went missing). On a ring whose clock record is not
    /// known, so that FRESH itself keeps the anchor.
    func testAShortRepeatGivesNoAnchor() {
        for row in ["repeat", "earlier fetch"] {
            let w = readOnceRing(.filter, add: 5, tail: 0)
            let ring = w.ring
            w.setRing { $0.clockRecordKnown = false }
            ring.logsClock = { _ in false }
            let first = ring.fetchStarts.count
            var end: UInt64 = 0
            let skipAt = row == "repeat" ? 1 : 2
            ring.fetchMode = { [self] k, start in
                switch k - first {
                case skipAt:
                    if row == "earlier fetch" { ring.add(3); end = w.ringState.cursorMs }
                    let recs = ring.selected(from: start)
                    return answer(ring, recs + [farRecord(above: recs.last!)])
                case skipAt + 1 where row == "repeat":
                    let recs = Array(ring.selected(from: start).prefix(3))
                    end = recs.last!.ringMs
                    return answer(ring, recs)
                case skipAt + 1, 3: return answer(ring, ring.selected(from: start).filter { $0.ringMs <= end })
                default: return .normal
                }
            }
            XCTAssertEqual(w.session(), .ok, row)
            XCTAssertEqual(ring.fetchStarts.count - first, 3, row)
            if row == "earlier fetch" { XCTAssertTrue(fetchLines(w)[fetchLines(w).count - 3].contains("left 0,"), "an anchor fetch") }
            XCTAssertNil(w.batches().last!.anchor, row)
            nextSessionReadsEverything(w, row, end: .stoppedShort)   // R7: a ring that logs no clock is never caught up
        }
    }

    /// No evidence from a contradicting fetch through a later rollback: a skip repeat that ends at the second new
    /// record (R8' (b)) is accepted, then a spurious ff, and the confirming fetch omits that record, so the repeat's
    /// ACCEPT is rolled back to the evidence it held without its last record. The repeat learned none, so none comes
    /// back. On a ring whose clock record is not known.
    func testARollbackOfAShortRepeatBringsBackNoEvidence() {
        let w = readOnceRing(.filter, add: 5, tail: 0)
        let ring = w.ring
        w.setRing { $0.clockRecordKnown = false }
        ring.logsClock = { _ in false }
        let evidence = w.ringState.lastNewDataMs
        let top = w.ringState.cursorMs
        let first = ring.fetchStarts.count
        var kept: [SimRing.Stored] = []
        ring.fetchMode = { [self] k, start in
            switch k - first {
            case 1: let recs = ring.selected(from: start); return answer(ring, recs + [farRecord(above: recs.last!)])
            case 2:
                let recs = ring.selected(from: start)
                kept = Array(recs[...(recs.firstIndex { $0.ringMs > top }! + 1)])   // up to the second new record
                return answer(ring, kept)
            case 3: return .ff
            case 4: return answer(ring, Array(kept.dropLast()))
            default: return .normal
            }
        }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(ring.fetchStarts.count - first, 4)
        XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1)
        XCTAssertEqual(w.ringState.lastNewDataMs, evidence, "no evidence from the repeat")
        nextSessionReadsEverything(w, "next", end: .stoppedShort)   // R7: a ring that logs no clock is never caught up
    }

    /// None of FRESH's rules after a contradicting fetch: it is no top, so this session's own 0x42 may lie above it.
    /// (c): fetch 1 is cut at the cap below the own 0x42, and fetch 2 brings nothing new: no `own_clock_missed`.
    /// (b): fetch 1 has a far record, and its repeat ends at the marker, so nothing was accepted: no restart rebase
    /// ("own clock record missing"), no `own_clock_missed`, no `unreachable_suspected`. The next session reads it all.
    func testFreshLearnsNothingAfterAContradictingFetch() {
        for row in ["(c)", "(b)"] {
            let w = readOnceRing(.filter, add: 40, tail: 0)
            let ring = w.ring
            XCTAssertTrue(w.ringState.clockRecordKnown, row)
            let first = ring.fetchStarts.count
            var m1 = w.ringState.cursorMs   // (b): the repeat ends at the marker
            if row == "(c)" { ring.perFetch = 20 }
            ring.fetchMode = { [self] k, start in
                switch (row, k - first) {
                case ("(c)", 1): m1 = ring.selected(from: start).last!.ringMs; return .normal
                case ("(c)", 2): return answer(ring, ring.selected(from: start).filter { $0.ringMs <= m1 })
                case ("(b)", 1): let recs = ring.selected(from: start); return answer(ring, recs + [farRecord(above: recs.last!)])
                case ("(b)", 2): return answer(ring, ring.selected(from: start).filter { $0.ringMs <= m1 })
                default: return .normal
                }
            }
            XCTAssertEqual(w.session(), .ok, row)
            XCTAssertEqual(ring.fetchStarts.count - first, 2, row)
            XCTAssertEqual(w.log.count(containing: "rebase:"), 0, row)
            XCTAssertEqual(w.lastEnd, .stoppedShort, row)
            XCTAssertFalse(w.ringState.ownClockMissed, row)
            XCTAssertFalse(w.ringState.unreachableSuspected, row)
            ring.perFetch = 4096
            nextSessionReadsEverything(w, row)
            XCTAssertFalse(w.ringState.ownClockMissed, row)
        }
    }

    /// Ruling R9 (the implementer's probe ZZProbeReplay): one ff at a session's first fetch is never the top, also on
    /// a ring that learned `ff_at_top`. Session 2 rolls back (`replaying` set, round 3 item 10); session 3's first
    /// fetch gets a spurious ff: stopped short, sealing nothing, and `replaying` kept, so session 4 reads the
    /// rolled-back records as a replay, with no evidence and no anchor from them and none sealed twice in it, and
    /// session 5 seals none of them again. On a ring that logs no clock, and on one that does, with
    /// `own_clock_missed` set (model seed 683).
    func testAFirstFetchFFKeepsTheReplayARollbackLeft() {
        for clock in [false, true] {
            let label = "clock \(clock)"
            let w = DrainWorld()
            let ring = w.ring
            if !clock { ring.logsClock = { _ in false } }
            ring.add(20)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            w.setRing { $0.fetchBackMs = 1000; $0.ffAtTop = true; $0.ownClockMissed = clock }
            let top = w.ringState.cursorMs
            w.pass(hour)
            ring.add(5)
            var first = ring.fetchStarts.count
            ring.fetchMode = { [self] k, start in
                k == first + 2 ? .ff : k == first + 3 ? answer(ring, ring.selected(from: start).filter { $0.ringMs <= top }) : .normal
            }
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1, label)
            XCTAssertTrue(w.ringState.replaying, label)
            w.upload()
            w.pass(hour)
            first = ring.fetchStarts.count
            let before3 = w.sealOrder.count
            ring.fetchMode = { k, _ in k == first + 1 ? .ff : .normal }
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(ring.fetchStarts.count - first, 1, label)
            XCTAssertEqual(w.lastEnd, .stoppedShort, label)
            XCTAssertTrue(w.ringState.replaying, "a first-fetch ff is no top; " + label)
            XCTAssertEqual(w.sealedRecords(since: before3).count, 0, label)
            w.upload()
            w.pass(hour)
            let before4 = w.sealOrder.count
            let earlier = Set(w.sealedRecords().map { SimRing.uid(ofBody: $0.body) })
            let evidence = w.ringState.lastNewDataMs
            ring.fetchMode = { _, _ in .normal }
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertTrue(finalLines(w).last!.hasPrefix("drain: final: replay yes, replaying cleared"), finalLines(w).last!)
            XCTAssertNil(w.batches().last!.anchor, label)
            let replayed = w.sealedRecords(since: before4).map { SimRing.uid(ofBody: $0.body) }
            XCTAssertEqual(Set(replayed).count, replayed.count, "sealed twice in the replay; " + label)
            XCTAssertTrue(replayed.contains(where: earlier.contains), "the replay reads the rolled-back records; " + label)
            XCTAssertEqual(w.ringState.lastNewDataMs, evidence, "no evidence from a replay; " + label)
            w.upload()
            XCTAssertEqual(w.neverUploaded.map(\.uid), [], label)
            w.pass(hour)
            let before5 = w.sealOrder.count
            let sealed = Set(w.sealedRecords().map { SimRing.uid(ofBody: $0.body) })
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(w.sealedRecords(since: before5).map { SimRing.uid(ofBody: $0.body) }.filter(sealed.contains), [],
                           "sealed again outside a replay; " + label)
        }
    }

    // MARK: Ruling R10: a skip repeat that lacks a record past the marker

    /// Ruling R10 (amended), the review's probe P8 (ReviewR5Tests.testP8AShortRepeatThatLacksARecordAboveTheMarker,
    /// copied and adapted): the first read from S delivers the new records and a record 200 days ahead, skipped, so it
    /// is made again. The repeat from S lacks one record X past the marker, with the far record again or not:
    /// - "middle": X is the second new record; the repeat delivers the records after it.
    /// - "last": X is the first read's last record, written just before it; three more are written between the reads,
    ///   and the repeat delivers those, which the first read never had.
    /// - "first": X is the first new record, so the cut keeps nothing new: FINAL, stopped short, and the next session
    ///   reads X (no third fetch, so no repeat from S again).
    /// The ACCEPT stops before the repeat's first record the first read did not deliver before X, so the cursor never
    /// passes X and the session never ends caught up with X unread. Before R10, X was never read.
    func testASkipRepeatThatLacksARecordPastTheMarkerStopsBeforeIt() {
        for order in [SimRing.Order.filter, .storageOrder, .sorted] {
            for variant in ["middle", "last", "first"] {
                for farAgain in [true, false] {
                    let label = "\(order), \(variant), far again \(farAgain)"
                    let w = readOnceRing(order, add: 6, tail: 0)
                    let ring = w.ring
                    let top = w.ringState.cursorMs
                    let first = ring.fetchStarts.count
                    var lack: SimRing.Stored?
                    ring.fetchMode = { [self] k, start in
                        switch k - first {
                        case 1:
                            if variant == "last" { ring.add(1) }
                            let recs = ring.selected(from: start)
                            let new = recs.filter { $0.ringMs > top && $0.tag != 0x42 }
                            lack = variant == "middle" ? new[1] : variant == "first" ? new[0] : recs.last!
                            return answer(ring, recs + [farRecord(above: recs.last!)])
                        case 2:
                            if variant == "last" { ring.add(3) }
                            let recs = ring.selected(from: start)
                            let rest = recs.filter { $0.uid != lack!.uid }
                            return answer(ring, farAgain ? rest + [farRecord(above: recs.last!)] : rest)
                        default: return .normal
                        }
                    }
                    XCTAssertEqual(w.session(), .ok, label)
                    let x = lack!
                    XCTAssertEqual(ring.fetchStarts[first], ring.fetchStarts[first + 1], "the repeat; " + label)
                    XCTAssertEqual(w.log.count(containing: "fetch: stopping before a record the first read did not deliver before one the repeat lacks"),
                                   1, label)
                    w.upload()
                    let xRead = !w.neverUploaded.contains { $0.uid == x.uid }
                    XCTAssertFalse(w.lastEnd == .caughtUp && !xRead, "caught up with X unread; " + label)
                    if variant == "first" {
                        XCTAssertEqual(ring.fetchStarts.count - first, 2, "FINAL after the cut; " + label)
                        XCTAssertEqual(w.lastEnd, .stoppedShort, label)
                        XCTAssertEqual(w.ringState.cursorMs, top, label)
                        XCTAssertFalse(xRead, label)
                    } else {
                        XCTAssertLessThanOrEqual(ring.fetchStarts[first + 2], x.ringMs, "the next fetch reads X; " + label)
                        XCTAssertEqual(w.lastEnd, .caughtUp, label)
                        XCTAssertTrue(xRead, label)
                    }
                    nextSessionReadsEverything(w, label)
                }
            }
        }
    }

    // MARK: Review round 5: probes P9 and P10, guards no test pinned

    /// The review's probe P9 (ReviewR5bTests.testP9ARepeatThatContradictsTheFirstReadsCapIsNoTop, copied and adapted):
    /// R8' (c) is set at EVAL, also by a skip first read, which returns at once. Session 2's first read brings the
    /// records up to the marker and a record 200 days ahead, and says bytes are left, though 30 records lie above the
    /// marker. The repeat brings the same records (so it is not `short`) and says none are left. Nothing new after a
    /// cap no fetch answered is no top, so none of FRESH's rules run, and the own 0x42 lies above. No restart rebase, no
    /// `own_clock_missed`, and stopped short; the next session reads it all.
    func testARepeatThatContradictsTheFirstReadsCapIsNoTop() {
        for order in [SimRing.Order.filter, .storageOrder, .sorted] {
            let label = "\(order)"
            let w = DrainWorld()
            let ring = w.ring
            ring.order = order
            ring.add(20)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            w.setRing { $0.fetchBackMs = 1000 }
            w.pass(hour)
            let m = w.ringState.marker!
            let first = ring.fetchStarts.count
            ring.fetchMode = { [self] k, start in
                guard k - first <= 2 else { return .normal }
                if k - first == 1 { ring.add(30) }
                let upTo = ring.selected(from: start).filter { $0.ringMs <= m.ringMs }
                return answer(ring, upTo + [farRecord(above: upTo.last!)], left: k - first == 1 ? 448 : 0)
            }
            XCTAssertEqual(w.session(), .ok, label)
            XCTAssertEqual(ring.fetchStarts.count - first, 2, label)
            XCTAssertEqual(w.log.count(containing: "fetching again"), 1, label)
            XCTAssertEqual(w.log.count(containing: "rebase"), 0, label)
            XCTAssertFalse(w.ringState.ownClockMissed, label)
            XCTAssertEqual(w.lastEnd, .stoppedShort, label)
            nextSessionReadsEverything(w, label)
        }
    }

    /// The review's probe P10 (ReviewR5bTests.testP10ARollbackOfAShortRepeatKeepsUnreachableSuspected, adapted to R10):
    /// on a ring with `unreachable_suspected` set, session 2's first read brings the new records (the own 0x42 among
    /// them, two records written after it) and a record 200 days ahead. The repeat lacks the first read's last record,
    /// so it is `short`; no record follows it, so R10 does not cut. It is accepted with the own 0x42 before its last
    /// record. A spurious ff follows, and the confirming fetch omits the repeat's last record, so the repeat's ACCEPT is
    /// rolled back to the state it held without that record. The repeat learned nothing (R8' addendum 3), so the
    /// rollback does not clear `unreachable_suspected` on the strength of its own 0x42.
    func testARollbackOfAShortRepeatKeepsUnreachableSuspected() {
        let w = DrainWorld()
        let ring = w.ring
        ring.add(20)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        w.setRing { $0.fetchBackMs = 1000; $0.unreachableSuspected = true }
        w.pass(hour)
        ring.add(4)
        let first = ring.fetchStarts.count
        var lack: UInt32 = 0
        var lastOfRepeat: UInt32 = 0
        var ownBeforeLast = false
        ring.fetchMode = { [self] k, start in
            switch k - first {
            case 1:
                ring.add(2)
                let recs = ring.selected(from: start)
                lack = recs.last!.uid
                return answer(ring, recs + [farRecord(above: recs.last!)])
            case 2:
                let recs = ring.selected(from: start).filter { $0.uid != lack }
                lastOfRepeat = recs.last!.uid
                ownBeforeLast = recs.dropLast().contains { $0.tag == 0x42 }
                return answer(ring, recs)
            case 3: return .ff
            case 4:
                XCTAssertEqual(start, ring.fetchStarts[first + 1], "the confirming fetch, from the repeat's start")
                return answer(ring, ring.selected(from: start).filter { $0.uid != lastOfRepeat })
            default: return .normal
            }
        }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertTrue(ownBeforeLast)
        XCTAssertEqual(w.log.count(containing: "fetching again"), 1)
        XCTAssertEqual(w.log.count(containing: "stopping before a record the first read did not deliver"), 0, "no R10 cut")
        XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was not delivered again"), 1)
        XCTAssertTrue(w.ringState.unreachableSuspected, "the rollback learned unreachable_suspected = false from a short repeat")
    }
}
