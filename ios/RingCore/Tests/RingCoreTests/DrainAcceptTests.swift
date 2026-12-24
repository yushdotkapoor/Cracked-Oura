// The ACCEPT, FRESH, FINAL and `any` rows of the drain table (C3-G2 with amendment 14 G-2, the evidence
// rules of C3-G1 with amendment 14 G-1 and amendment 15 G-1, the split of amendment 1 G2-4), and the WP5b
// tests of C3-G4: a commit that throws, an upload result between two ACCEPT commits.

import XCTest
@testable import RingCore

final class DrainAcceptTests: XCTestCase {
    private let hour: UInt64 = 3_600_000

    // MARK: ACCEPT

    func testAcceptPersistsWithTheBatchesInOneCommit() throws {
        let w = DrainWorld()
        w.ring.add(5)
        w.setRing { $0.damagedStreak = 1 }
        w.files.clearOperations()
        XCTAssertEqual(w.session(), .ok)
        let ops = w.files.operations
        let first = w.sealOrder[0]
        let renamed = try XCTUnwrap(ops.firstIndex(of: "rename /app/Outbox/\(first).orb.tmp /app/Outbox/\(first).orb"))
        XCTAssertEqual(Array(ops[(renamed + 1)...].prefix(3)),
                       ["sync /app/Outbox", "write /app/state.json.tmp", "rename /app/state.json.tmp /app/state.json"])
        let entry = w.state.outbox.first { $0.batchId == first }!
        XCTAssertEqual(entry.ownClockRecords, 1)
        XCTAssertEqual(entry.fetchedAtMs, w.batches()[0].session["captured_at_ms"] as! UInt64)
        XCTAssertEqual(w.ringState.damagedStreak, 0)
        XCTAssertEqual(w.sink.ids, w.sealOrder, "the sink is told after each commit, in order")
    }

    func testAFetchIsSplitIntoBatches() throws {
        let w = DrainWorld()
        w.ring.perFetch = 9000
        w.ring.add(8500)
        XCTAssertEqual(w.session(), .ok)
        let b = w.batches()
        XCTAssertEqual(b.map(\.records.count), [8000, 501, 0])
        XCTAssertEqual(b.map { $0.session["seq"] as! Int }, [0, 1, 2])
        XCTAssertEqual(b[0].session["cursor_start_ms"] as! Int, 0)
        XCTAssertEqual(b[1].session["cursor_start_ms"] as! Int, 0, "the start of the fetch in every part")
        XCTAssertEqual(b[0].session["cursor_end_ms"] as! UInt64, b[0].records.last!.ringMs)
        XCTAssertEqual(b[1].session["cursor_end_ms"] as! UInt64, b[1].records.last!.ringMs)
        XCTAssertEqual(b[0].session["captured_at_ms"] as! Int, b[1].session["captured_at_ms"] as! Int)
        XCTAssertTrue(b[0].header["anchor"] is NSNull)
        XCTAssertNotNil(b[2].anchor)
        XCTAssertEqual(w.ringState.marker, w.marker(of: w.ring.store.last!), "the marker is the fetch's last record")
        // One commit: both parts are renamed before state.json is written.
        let ops = w.files.operations
        let first = try XCTUnwrap(ops.firstIndex(of: "rename /app/Outbox/\(w.sealOrder[0]).orb.tmp /app/Outbox/\(w.sealOrder[0]).orb"))
        let second = try XCTUnwrap(ops.firstIndex(of: "rename /app/Outbox/\(w.sealOrder[1]).orb.tmp /app/Outbox/\(w.sealOrder[1]).orb"))
        XCTAssertLessThan(second, try XCTUnwrap(ops[first...].firstIndex(of: "write /app/state.json.tmp")))
        XCTAssertEqual(w.state.outbox.filter { $0.ownClockRecords == 1 }.count, 1)
    }

    func testOwnClockRecordIsKnownAndClearsTheSuspicionButNotTheStickyFlag() {
        let w = DrainWorld()
        w.ring.add(2)
        w.setRing { $0.unreachableSuspected = true; $0.ownClockMissed = true }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertTrue(w.ringState.clockRecordKnown)
        XCTAssertFalse(w.ringState.unreachableSuspected)
        XCTAssertTrue(w.ringState.ownClockMissed, "sticky (amendment 14 G-1)")
    }

    func testAnOlderClockRecordIsNotTheSessionsOwn() {
        let w = DrainWorld()
        w.ring.logsClock = { n in n == 1 }
        w.ring.add(2)
        w.session()
        let first = w.sealOrder.count
        let m = w.marker(of: w.ring.store[0])   // the previous session's 0x42 is re-delivered after this marker
        w.setRing { $0.marker = m; $0.cursorMs = 1000 }
        w.pass(hour)
        w.session()
        let batch = w.batches(since: first)[0]
        XCTAssertTrue(batch.records.contains { $0.tag == 0x42 })
        XCTAssertEqual(w.state.outbox.first { $0.batchId == w.sealOrder[first] }?.ownClockRecords, 0)
    }

    func testEvidenceNeedsAFoundMarkerOutsideAReplay() {
        let w = DrainWorld(lastEvidenceMs: 5)
        w.ring.add(3)
        w.session()
        XCTAssertEqual(w.ringState.lastNewDataMs, 0, "no marker was held")
        XCTAssertEqual(w.ringState.lastEvidenceMs, 5)
        w.pass(hour)
        w.ring.add(3)
        w.setRing { $0.unreachableSuspected = true }
        let before = w.now
        w.session()
        XCTAssertGreaterThan(w.ringState.lastNewDataMs, before)
        XCTAssertEqual(w.ringState.lastEvidenceMs, w.ringState.lastNewDataMs)
        XCTAssertFalse(w.ringState.unreachableSuspected)
        // While replaying, records found after the marker are not evidence.
        w.pass(hour)
        w.ring.add(3)
        let kept = w.ringState.lastNewDataMs
        w.setRing { $0.replaying = true }
        w.session()
        XCTAssertEqual(w.ringState.lastNewDataMs, kept)
    }

    func testTheOwnClockRecordAloneMovesNeitherTime() {
        let w = DrainWorld(lastEvidenceMs: 5)
        w.ring.add(3)
        w.session()
        w.pass(hour)
        w.setRing { $0.unreachableSuspected = true }
        w.session()   // only the session's own 0x42 is new
        XCTAssertEqual(w.ringState.lastNewDataMs, 0)
        XCTAssertEqual(w.ringState.lastEvidenceMs, 5, "amendment 15 G-1")
        XCTAssertFalse(w.ringState.unreachableSuspected, "rule 1 still clears the suspicion")
    }

    func testAnEmptyAcceptMovesTheMarkerToTheFetchsLastRecord() {
        let w = DrainWorld()
        w.ring.logsClock = { _ in false }
        w.ring.add(6)
        // Pass 1 accepts everything; pass 2 misses the marker at 0, 100, 1000 and rebases; the re-read from 0
        // holds only records accepted in pass 1.
        w.ring.fetchMode = { n, _ in (2 ... 4).contains(n) ? .result(0x00) : .normal }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ring.fetchStarts, [0, 6000, 5900, 5000, 0])
        XCTAssertEqual(w.sealedRecords().count, 6, "nothing sealed twice in one session")
        XCTAssertEqual(w.ringState.cursorMs, 6000)
        XCTAssertEqual(w.ringState.marker, w.marker(of: w.ring.store.last!))
        XCTAssertTrue(w.ringState.replaying, "the re-read's empty fetch held no marker: not known to be the top (deviation)")
        let sealed = w.sealOrder.count
        w.ring.fetchMode = { _, _ in .normal }
        w.ring.add(2)
        w.session()
        XCTAssertEqual(w.ring.fetchStarts[5], 6000)
        XCTAssertEqual(w.sealedRecords(since: sealed).map { SimRing.uid(ofBody: $0.body) }, [7, 8], "no re-delivery")
        XCTAssertFalse(w.ringState.replaying, "cleared by the empty fetch at the top")
    }

    /// Found by the model test. A ring that delivers in storage order after a counter restart: the session
    /// accepts the old boot's records, then the new boot's, loses the marker and rebases; the re-read's first
    /// fetch holds only records it accepted already. By C3-G2 as written FINAL would clear `replaying` with
    /// the marker on that fetch's last record, and the next session would deliver the old records after it
    /// again as new data, with local evidence and an anchor on an old record. The engine keeps `replaying`.
    func testAReReadThatHasNotReachedTheTopKeepsReplaying() {
        let w = DrainWorld()
        w.ring.order = .storageOrder
        w.ring.perFetch = 4
        w.ring.logsClock = { _ in false }
        w.ring.add(10)          // ids 1...10 at 1000...10000
        w.ring.reboot()
        w.ring.add(3)           // ids 11...13 at 1000...3000
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ring.fetchStarts, [0, 4000, 7000, 10000, 3000, 2900, 2000, 0])
        XCTAssertEqual(w.log.count(containing: "rebase: marker lost"), 1)
        XCTAssertEqual(w.ringState.cursorMs, 4000)
        XCTAssertTrue(w.ringState.replaying)
        w.upload()
        w.pass(hour)
        let sealed = w.sealOrder.count
        let evidence = w.ringState.lastNewDataMs   // from the 200s for session 1's records (rule 3)
        w.session()
        XCTAssertEqual(Array(w.sealedRecords(since: sealed).prefix(3)).map { SimRing.uid(ofBody: $0.body) }, [5, 6, 7],
                       "delivered again, as a replay")
        XCTAssertNil(w.batches().last!.anchor, "no anchor on an old record")
        XCTAssertEqual(w.ringState.lastNewDataMs, evidence, "no local evidence")
    }

    /// The same with the marker found: the re-read's last fetch holds the marker and one record after it,
    /// and that record was accepted earlier in the session. The fetch has not reached the top either.
    func testAReReadEndingOneAcceptedRecordAfterTheMarkerKeepsReplaying() {
        let w = DrainWorld()
        w.ring.order = .storageOrder
        w.ring.perFetch = 2
        w.ring.logsClock = { _ in false }
        w.ring.add(2)           // ids 1, 2 at 1000, 2000
        w.ring.reboot()
        w.ring.add(1)           // id 3 at 1000
        XCTAssertEqual(w.session(), .ok)
        XCTAssertTrue(w.ringState.replaying)
        w.upload()
        w.pass(hour)
        let fetches = w.ring.fetchStarts.count
        XCTAssertEqual(w.session(), .ok)
        // From 2000: 2 and 3, so 3 is new; then the marker (3 at 1000) is lost and the session rebases; the
        // re-read accepts 1 and 2, and its fetch from 2000 holds the marker (2) and 3, accepted already.
        XCTAssertEqual(Array(w.ring.fetchStarts[fetches...]), [2000, 1000, 900, 0, 0, 2000])
        XCTAssertEqual(w.log.count(containing: "rebase: marker lost"), 2)
        XCTAssertEqual(w.ringState.marker?.ringMs, 1000, "on the fetch's last record")
        XCTAssertTrue(w.ringState.replaying, "the fetch did not reach the top")
        XCTAssertFalse(w.batches().contains { $0.anchor != nil })
    }

    func testBytesLeftWithNothingNewIsLogged() {
        let w = DrainWorld()
        w.ring.add(2)
        w.ring.fetchMode = { n, _ in n == 2 ? .bytesLeft(100) : .normal }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "bytes left with nothing delivered"), 1)
    }

    func testTwoHundredPassesEndAtFinalWithoutAnAnchor() {
        let w = DrainWorld()
        w.ring.logsClock = { _ in false }
        w.ring.perFetch = 2   // the marker and one new record per fetch
        w.ring.add(250)
        XCTAssertEqual(w.session(), .ok)
        let b = w.batches()
        XCTAssertEqual(b.count, 201)
        XCTAssertTrue(b.last!.isFinal)
        XCTAssertNil(b.last!.anchor)
        XCTAssertEqual(w.ringState.cursorMs, 201_000)
        w.session()
        XCTAssertEqual(w.sealedRecords().count, 250, "the rest in the next session")
        XCTAssertNotNil(w.batches().last!.anchor)
    }

    // MARK: FRESH

    func testFreshRow2RebasesOnAMissingOwnClockRecord() {
        let w = DrainWorld()
        w.ring.add(3)
        w.session()
        XCTAssertTrue(w.ringState.clockRecordKnown)
        w.pass(hour)
        w.ring.logsClock = { _ in false }
        let before = w.ring.fetchStarts.count
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "rebase: own clock record missing"), 1)
        XCTAssertEqual(Array(w.ring.fetchStarts[before...]).last, 3010, "re-read to the top")
        XCTAssertEqual(w.ring.fetchStarts[before + 1], 0)
        XCTAssertTrue(w.ringState.ownClockMissed)
        XCTAssertTrue(w.ringState.unreachableSuspected)
        XCTAssertGreaterThanOrEqual(w.ringState.lastEvidenceMs, w.ring.writeTimes[w.ring.writeTimes.count - 6])   // the last three are METRICS-1's reads
    }

    func testFreshRow2NeedsNoAcceptedRecords() {
        let w = DrainWorld()
        w.ring.add(3)
        w.session()
        w.ring.logsClock = { _ in false }
        w.ring.add(3)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "rebase"), 0, "amendment 14 G-2: not after accepting records")
        XCTAssertTrue(w.ringState.ownClockMissed, "row 3")
        XCTAssertFalse(w.ringState.unreachableSuspected)
    }

    func testFreshRow2NotWhileSuspected() {
        let w = DrainWorld()
        w.ring.add(3)
        w.session()
        w.ring.logsClock = { _ in false }
        w.setRing { $0.unreachableSuspected = true }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "rebase"), 0)
        XCTAssertTrue(w.ringState.ownClockMissed)
    }

    func testOnceTheClockRecordWasMissedTheSixHourRuleApplies() {
        let w = DrainWorld()
        w.ring.add(3)
        w.session()
        w.ring.logsClock = { _ in false }
        w.setRing { $0.ownClockMissed = true; $0.lastEvidenceMs = w.now }
        w.pass(5 * hour)
        w.session()
        XCTAssertEqual(w.log.count(containing: "rebase"), 0)
        w.pass(hour)
        w.session()
        XCTAssertEqual(w.log.count(containing: "rebase: nothing for 6 hours"), 1)
    }

    func testSixHourRule() {
        let w = DrainWorld(lastEvidenceMs: DrainWorld.start - 6 * 3_600_000)
        w.ring.logsClock = { _ in false }
        w.ring.add(3)
        w.setRing { $0.cursorMs = 3000; $0.marker = w.marker(of: w.ring.store[2]) }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "rebase: nothing for 6 hours"), 1)
        XCTAssertTrue(w.ringState.unreachableSuspected)
        XCTAssertGreaterThan(w.ringState.lastEvidenceMs, DrainWorld.start)
        w.pass(7 * hour)
        w.session()
        XCTAssertEqual(w.log.count(containing: "rebase"), 1, "no second rebase while suspected")
        let v = DrainWorld(lastEvidenceMs: DrainWorld.start + 1000)
        v.ring.logsClock = { _ in false }
        v.ring.add(3)
        v.setRing { $0.cursorMs = 3000; $0.marker = v.marker(of: v.ring.store[2]) }
        v.pass(6 * hour - 2000)
        v.session()
        XCTAssertEqual(v.log.count(containing: "rebase"), 0, "under 6 h")
    }

    // MARK: FINAL

    func testTheAnchorIsTheLastAcceptedRecordAtItsSummaryTime() {
        let w = DrainWorld()
        w.ring.add(4)
        XCTAssertEqual(w.session(), .ok)
        let data = w.batches()[0], final = w.batches()[1]
        XCTAssertTrue(final.isFinal)
        XCTAssertEqual(final.records.count, 0)
        XCTAssertEqual(final.anchor?["ring_ms"] as? UInt64, data.records.last!.ringMs)
        XCTAssertEqual(final.anchor?["unix_ms"] as? Int, data.session["captured_at_ms"] as? Int)
        XCTAssertEqual(final.session["seq"] as? Int, 1)
        XCTAssertEqual(final.session["cursor_start_ms"] as? Int, 0)
        XCTAssertEqual(final.session["cursor_end_ms"] as? UInt64, w.ringState.cursorMs)
        XCTAssertEqual(w.ringState.lastDrainMs, w.now)
        XCTAssertEqual(w.lastEnd, .caughtUp)
        w.pass(3_600_000)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.lastEnd, .caughtUp, "an idle session at the top")
    }

    func testReplayingClearsOnlyAtAFinalAfterAnEmptyFetch() {
        let w = DrainWorld()
        w.ring.logsClock = { _ in false }
        w.ring.perFetch = 2
        w.ring.add(205)
        w.setRing { $0.replaying = true }
        XCTAssertEqual(w.session(), .ok)   // FINAL at 200 passes
        XCTAssertTrue(w.ringState.replaying)
        XCTAssertNil(w.batches().last!.anchor)
        XCTAssertEqual(w.session(), .ok)   // FINAL after an empty fetch
        XCTAssertFalse(w.ringState.replaying)
        XCTAssertNil(w.batches().last!.anchor, "the session began replaying")
    }

    // MARK: any

    /// The write times of a normal two-pass session, to cut the link inside every wait.
    private func referenceTimes() -> [UInt64] {
        let w = DrainWorld()
        w.ring.add(5)
        w.session()
        return w.ring.writeTimes.map { $0 - DrainWorld.start }
    }

    func testLinkLossInEveryState() {
        let times = referenceTimes()
        // LIVE-1: the restore after the authentication is the third. METRICS-1: the last three, after FINAL, read the
        // sensors; a link lost there does not fail the session (SensorReadTests).
        XCTAssertEqual(times.count, 12)
        var cuts: [(String, (DrainWorld) -> Void)] = []
        for k in 1 ... 9 { cuts.append(("after write \(k)", { $0.ring.dropAfterWrite = k })) }
        for k in 0 ..< 9 {
            let at = k < 8 ? (times[k] + times[k + 1]) / 2 : times[k] + 10
            cuts.append(("at \(at) ms", { w in w.sim.clock.schedule(afterMs: at) { w.ring.dropLink() } }))
        }
        for (label, cut) in cuts {
            let w = DrainWorld()
            w.ring.add(5)
            cut(w)
            let outcome = w.session()
            XCTAssertEqual(outcome, .error(reason: "link lost"), label)
            XCTAssertFalse(w.batches().contains(where: \.isFinal), "no final batch: \(label)")
            XCTAssertTrue(w.batches().count <= 1, label)
            if w.batches().count == 1 {
                XCTAssertEqual(w.ringState.cursorMs, w.batches()[0].records.last!.ringMs, "cursor at the last persisted fetch")
            } else {
                XCTAssertEqual(w.ringState.cursorMs, 0, label)
            }
            XCTAssertEqual(w.ringState.retryStep, 1, label)
        }
    }

    /// "A frame no row names is ignored and counted in the log" (C3-G2), in every state that reads: the nonce
    /// and result waits of AUTH, the clock settle and battery wait of PREP, FLUSH, and COLLECT.
    func testAFrameNoRowNamesIsIgnoredAndCountedInEveryState() {
        let clean = DrainWorld()
        clean.ring.add(5)
        XCTAssertEqual(clean.session(), .ok)
        XCTAssertEqual(clean.log.count(containing: "frames ignored"), 0)

        let w = DrainWorld()
        w.ring.add(5)
        w.ring.stray = [0x0e, 0x02, 0xaa, 0xbb]   // after each write, before its answer; METRICS-1's three reads count none
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ring.writes, clean.ring.writes, "the same session")
        XCTAssertEqual(w.ring.writes.count, 12)
        XCTAssertEqual(w.sealedRecords(), clean.sealedRecords())
        XCTAssertEqual(w.ringState, clean.ringState)
        XCTAssertEqual(w.log.count(containing: "drain: 9 frames ignored"), 1)
    }

    func testAWriteThatThrowsInEveryState() {
        for k in 1 ... 9 {
            let w = DrainWorld()
            w.ring.add(5)
            w.ring.failWrite = k
            XCTAssertEqual(w.session(), .error(reason: "link lost"), "write \(k)")
            XCTAssertEqual(w.ringState.authFailStreak, k == 2 ? 2 : 0, "write \(k)")
            XCTAssertFalse(w.batches().contains(where: \.isFinal))
        }
    }

    func testAGuardRefusalLatchesAndNothingIsWritten() {
        for refused in ["flush", "authenticate"] {
            let w = DrainWorld()
            w.engine.sender.encode = { command in
                switch command {
                case .flush where refused == "flush", .authenticate where refused == "authenticate":
                    return [0x24, 0x10] + [UInt8](repeating: 0x33, count: 16)
                default:
                    return command.encoded()
                }
            }
            XCTAssertEqual(w.session(), .latched(reason: "guard refused a frame"), refused)
            XCTAssertFalse(w.ring.writes.contains { $0.first == 0x24 }, refused)
            XCTAssertEqual(w.state.syncLatch?.reason, "guard refused a frame")
            XCTAssertEqual(w.notifier.kinds, ["sync_latch"])
            XCTAssertEqual(w.ringState.authFailStreak, 0, refused)
        }
    }

    // MARK: Commits

    func testAStateCommitThatThrowsSealsNothing() {
        let w = DrainWorld()
        w.ring.add(5)
        w.faulty.refuse = { $0.hasSuffix(".orb.tmp") }
        XCTAssertEqual(w.session(), .error(reason: "state commit failed"))
        w.faulty.refuse = nil
        XCTAssertEqual(w.state.outbox.count, 0)
        XCTAssertEqual(w.files.paths.filter { $0.contains("/Outbox/") }, [])
        XCTAssertEqual(w.sink.ids, [])
        XCTAssertEqual(w.ringState.cursorMs, 0)
        XCTAssertNil(w.ringState.marker)
    }

    func testAStateJsonThatCannotBeWrittenLeavesOnlyFilesTheLaunchAdopts() {
        let w = DrainWorld()
        w.ring.add(5)
        let files = w.files
        w.faulty.refuse = { path in path.hasSuffix("state.json.tmp") && files.paths.contains { $0.hasSuffix(".orb") } }
        XCTAssertEqual(w.session(), .error(reason: "state commit failed"))
        w.faulty.refuse = nil
        XCTAssertEqual(w.state.outbox.count, 0)
        XCTAssertEqual(w.sink.ids, [])
        XCTAssertEqual(w.ringState.cursorMs, 0, "the cursor did not move")
        let state = try! w.store.recoverAtLaunch(nowMs: w.now)
        XCTAssertEqual(state.outbox.count, 1, "the sealed file is adopted at launch")
        w.assertOutboxConsistent()
    }

    func testAnUploadResultBetweenTwoAcceptCommitsIsNotUndone() {
        let w = DrainWorld()
        w.ring.perFetch = 3
        w.ring.add(8)
        var uploaded: String?
        w.sink.onSealed = { id in
            if uploaded == nil {
                uploaded = id
                w.upload()
            }
        }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertNotNil(uploaded)
        XCTAssertEqual(w.serverBatches[uploaded!], 1)
        XCTAssertFalse(w.state.outbox.contains { $0.batchId == uploaded }, "the 200 stays applied")
        XCTAssertGreaterThan(w.state.outbox.count, 2)
        w.assertOutboxConsistent()
        w.upload()
        XCTAssertEqual(w.state.outbox.count, 0)
        XCTAssertEqual(w.neverUploaded, [])
        XCTAssertTrue(w.serverUids.values.allSatisfy { $0 == 1 }, "no record twice")
    }
}

extension DrainWorld {
    func pass(_ ms: UInt64) { sim.clock.pass(ms) }
}
