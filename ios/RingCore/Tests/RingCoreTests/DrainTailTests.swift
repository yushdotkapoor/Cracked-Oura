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
            // WP-D2 ruling R2: the second fetch, from the marker, brings nothing but says bytes are left: no top.
            XCTAssertEqual(w.lastEnd, capped == 2 ? .stoppedShort : .caughtUp, label)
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

    /// An answer delivering `records`, with `bytes_left` 0.
    private func answer(_ ring: SimRing, _ records: [SimRing.Stored]) -> SimRing.FetchMode {
        let n = records.count
        return .notifications(SimRing.chunks(records, size: ring.chunkBytes)
                              + [[0x2f, 0x0a, 0x42, UInt8(n & 0xff), UInt8(n >> 8), 100, 0, 0, 0, 0, 0x00, 0x00]])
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
    /// replay, and is not skipped: one fetch, no repeat.
    func testTheReferenceStartsAtTheMarkersRecordByTag() {
        let w = DrainWorld()
        let ring = w.ring
        ring.order = .storageOrder
        ring.logsClock = { _ in false }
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
        XCTAssertEqual(ring.fetchStarts.count - before, 1, "no repeat")
        let fetch = fetchLines(w).last!
        XCTAssertTrue(fetch.contains("records 3, new 0, far ahead 0,"), fetch)
        XCTAssertEqual(w.lastEnd, .stoppedShort, "R7: the ring logs no clock")
        w.upload()
        XCTAssertEqual(w.neverUploaded.map(\.uid), [s.uid])
    }

    // MARK: Review round 2: rulings R2b, R5b and R7, and R4a's left-out set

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

    /// Ruling R2b (the review's A4): on the [M 7] row an ff whose `bytes_left` is above 0 is no top, as R2 rules for
    /// 00: stopped short and `replaying` kept (R7 alone would end it stopped short; `replaying` shows R2b). The next
    /// session reads on.
    func testAnFFThatSaysBytesAreLeftIsNoTop() {
        let w = ffAtTopRing(replaying: true)
        let first = w.ring.fetchStarts.count
        let ff: [UInt8] = [0x2f, 0x0a, 0x42, 0, 0, 100, 0x00, 0x10, 0, 0, 0x00, 0xff]   // ff, n 0, bytes_left 4096
        w.ring.fetchMode = { k, _ in k == first + 1 ? .notifications([ff]) : .normal }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ring.fetchStarts.count - first, 1)
        XCTAssertTrue(fetchLines(w).last!.contains("back 1000, result ff, n 0, left 4096,"), fetchLines(w).last!)
        XCTAssertEqual(w.lastEnd, .stoppedShort)
        XCTAssertTrue(w.ringState.replaying)
        w.upload()
        w.pass(hour)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
    }

    /// Ruling R7 (the review's A3): one spurious ff at the session's first fetch, on a ring that learned ff at the
    /// top. The [M 7] row takes it for the top; with no own 0x42 delivered the session is not caught up with 30
    /// records unread. The next session reads them.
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

    /// Ruling R5b (the review's A1): an empty 00 at cursor 0 with no marker, the ring holding records, is no top, as
    /// R5 rules for ff: stopped short, and a pending re-read from 0 keeps `replaying`. The next session reads it all.
    func testAnEmpty00AtCursor0WithNoMarkerIsNoTop() {
        let w = DrainWorld()
        w.ring.add(50)
        w.setRing { $0.replaying = true }
        w.ring.fetchMode = { k, _ in k == 1 ? .result(0x00) : .normal }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ring.fetchStarts, [0])
        XCTAssertEqual(w.lastEnd, .stoppedShort)
        XCTAssertTrue(w.ringState.replaying)
        w.upload()
        w.pass(hour)
        XCTAssertEqual(w.session(), .ok)
        w.upload()
        XCTAssertEqual(w.neverUploaded.map(\.uid), [])
    }

    /// Ruling R5b (the review's A2): the marker lost, and the rebase's re-read from 0 answered by an empty 00 on a
    /// ring that logs no clock: stopped short with `replaying` kept, not caught up with 30 records unread.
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
}
