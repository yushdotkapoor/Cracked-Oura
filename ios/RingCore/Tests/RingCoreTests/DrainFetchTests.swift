// The FETCH, COLLECT and EVAL rows of the drain table (C3-G2 with amendment 14 G-2).

import XCTest
@testable import RingCore

final class DrainFetchTests: XCTestCase {
    private let day: UInt64 = 86_400_000

    private func fetchWriteTime(_ w: DrainWorld, _ n: Int = 0) -> UInt64 {
        let indices = w.ring.writes.indices.filter { w.ring.writes[$0].starts(with: [0x2f, 0x0c, 0x41]) }
        return w.ring.writeTimes[indices[n]]
    }

    // MARK: FETCH

    func testWithoutAMarkerTheFetchStartsAtTheCursor() {
        let w = DrainWorld()
        w.ring.add(10)
        w.markerlessCursorAllowed = true   // unreachable today (WP-D choice (a)); the row stays for WP-R
        w.setRing { $0.cursorMs = 5000; $0.fetchBackMs = 100 }
        w.session()
        XCTAssertEqual(w.ring.fetchStarts.first, 5000)
    }

    func testWithAMarkerTheFetchStartsFetchBackBeforeTheCursor() {
        let w = DrainWorld()
        w.ring.add(10)
        let m = w.marker(of: w.ring.store[4])
        w.setRing { $0.cursorMs = 5000; $0.marker = m; $0.fetchBackMs = 100 }
        w.session()
        XCTAssertEqual(w.ring.fetchStarts.first, 4900)
        let v = DrainWorld()
        v.ring.add(10, step: 100)
        let n = v.marker(of: v.ring.store[4])
        v.setRing { $0.cursorMs = 500; $0.marker = n; $0.fetchBackMs = 1000 }
        v.session()
        XCTAssertEqual(v.ring.fetchStarts.first, 0, "not below 0")
    }

    func testNotificationsBeforeTheFetchAreDropped() {
        let w = DrainWorld()
        w.ring.add(3)
        // A summary with result 05 that arrives with 0x29, before the fetch is written.
        w.ring.flushMode = .replyWith([[0x2f, 0x0a, 0x42, 0, 0, 100, 0, 0, 0, 0, 0, 0x05]])
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.sealedRecords().count, 4)
    }

    // MARK: COLLECT

    func testExtendedFetchRefused() {
        let w = DrainWorld()
        w.ring.add(3)
        w.ring.fetchMode = { _, _ in .notifications([[0x2f, 0x02, 0x00, 0x41]]) }
        XCTAssertEqual(w.session(), .error(reason: "extended fetch refused"))
        XCTAssertEqual(w.state.outbox.count, 0)
    }

    func testARefusalDuringCollectLatches() {
        let w = DrainWorld()
        w.ring.fetchMode = { _, _ in .notifications([[0x2f, 0x02, 0x2f, 0x01]]) }
        XCTAssertEqual(w.session(), .latched(reason: "the ring refused a command, code 01"))
        XCTAssertEqual(w.state.syncLatch?.reason, "the ring refused a command, code 01")
        XCTAssertEqual(w.notifier.kinds, ["sync_latch"])
    }

    func testResult2f022f00EndsInError() {
        let w = DrainWorld()
        w.ring.fetchMode = { _, _ in .notifications([[0x2f, 0x02, 0x2f, 0x00]]) }
        XCTAssertEqual(w.session(), .error(reason: "the ring answered 0x2f, code 00"))
        XCTAssertNil(w.state.syncLatch)
    }

    func testSixSecondsWithoutAFrame() {
        let w = DrainWorld()
        w.ring.add(3)
        w.ring.fetchMode = { _, _ in .silence }
        XCTAssertEqual(w.session(), .error(reason: "fetch timed out"))
        XCTAssertEqual(w.now - fetchWriteTime(w), 6000)
        XCTAssertEqual(w.ringState.cursorMs, 0)
    }

    func testSixtySecondsWithoutAChunkOrSummary() {
        let w = DrainWorld()
        w.ring.fetchMode = { _, _ in .chatter }
        XCTAssertEqual(w.session(), .error(reason: "fetch timed out"))
        XCTAssertEqual(w.now - fetchWriteTime(w), 60_000)
        XCTAssertEqual(w.log.lines.filter { $0.hasSuffix(" frames ignored") }.count, 1, "unnamed frames are counted in the log")
    }

    /// The 60-second bound restarts with every chunk: two chunks, then other frames every second for 90 s,
    /// end COLLECT 60 s after the chunks (the other frames keep the 6-second quiet from firing).
    func testTheSixtySecondBoundRestartsWithEveryChunk() {
        let w = DrainWorld()
        w.ring.add(100)
        w.ring.fetchMode = { _, _ in .chunksThenChatter(chunks: 2, forMs: 90_000) }
        XCTAssertEqual(w.session(), .error(reason: "fetch timed out"))
        XCTAssertEqual(w.now - fetchWriteTime(w), 20 + 60_000, "the chunks arrived at 20 ms")
        XCTAssertEqual(w.state.outbox.count, 0)
    }

    func testChunksEveryFiveSecondsKeepTheFetchAlive() {
        let w = DrainWorld()
        w.ring.add(400)
        w.ring.fetchMode = { n, _ in n == 1 ? .slow(ms: 5000) : .normal }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertGreaterThan(fetchWriteTime(w, 1) - fetchWriteTime(w), 60_000, "the fetch took longer than the bound")
        XCTAssertEqual(w.sealedRecords().count, 401)
    }

    func testStallMidFetchDiscardsIt() {
        let w = DrainWorld()
        w.ring.add(100)
        w.ring.fetchMode = { _, _ in .stall(afterChunks: 2) }
        XCTAssertEqual(w.session(), .error(reason: "fetch timed out"))
        XCTAssertEqual(w.now - fetchWriteTime(w), 20 + 6000, "6 s after the last chunk, at 20 ms")
        XCTAssertEqual(w.state.outbox.count, 0)
        XCTAssertEqual(w.ringState.cursorMs, 0)
        XCTAssertNil(w.ringState.marker)
    }

    func testLinkLostMidFetchDiscardsItAndSealsNoFinalBatch() {
        let w = DrainWorld()
        w.ring.add(100)
        w.ring.fetchMode = { _, _ in .dropAfterChunks(2) }
        XCTAssertEqual(w.session(), .error(reason: "link lost"))
        XCTAssertEqual(w.state.outbox.count, 0)
        XCTAssertEqual(w.ringState.cursorMs, 0)
    }

    // MARK: EVAL

    func testDamagedFetchTwiceSetsTheDrainPause() {
        let w = DrainWorld()
        w.ring.add(10)
        w.ring.fetchMode = { _, _ in .damaged }
        XCTAssertEqual(w.session(), .error(reason: "damaged fetch"))
        XCTAssertEqual(w.ringState.damagedStreak, 1)
        XCTAssertEqual(w.state.outbox.count, 0, "a damaged fetch is discarded whole")
        XCTAssertEqual(w.ringState.cursorMs, 0)
        XCTAssertNil(w.state.drainPause)
        XCTAssertEqual(w.session(), .error(reason: "damaged fetch"))
        XCTAssertEqual(w.ringState.damagedStreak, 2)
        XCTAssertEqual(w.state.drainPause?.reason, "damaged")
        XCTAssertEqual(w.notifier.kinds, ["drain_pause"])
        XCTAssertEqual(w.notifier.texts, ["Ring sync is paused: the ring sent data this app cannot read."])
        let calls = w.ring.totalCalls
        XCTAssertEqual(w.session(), .skipped(.other))
        XCTAssertEqual(w.ring.totalCalls, calls + 1, "skipped: one disconnect and nothing else (ruling S1)")
        XCTAssertEqual(w.ring.events.last, "disconnect")
    }

    /// A bad envelope is damage. A jump of more than 180 days is not (WP-D): the fetch is repeated once at the
    /// same start, and what the repeat skips too is left out (DrainFarFutureTests has the rest). A later start that
    /// skips only what was left out is not repeated (WP-D2 ruling R4).
    func testABadEnvelopeIsDamageAndA180DayJumpIsSkipped() {
        let w = DrainWorld()
        w.ring.add(3)
        w.ring.fetchMode = { _, _ in .badEnvelope }
        XCTAssertEqual(w.session(), .error(reason: "damaged fetch"))
        let v = DrainWorld()
        v.ring.add(1)
        v.ring.add(1, step: 181 * day)
        XCTAssertEqual(v.session(), .ok)
        XCTAssertEqual(v.ringState.damagedStreak, 0)
        let c = v.ringState.cursorMs
        // The second start skips only what both reads at 0 skipped, left out for good: a third read learns nothing.
        XCTAssertEqual(v.ring.fetchStarts, [0, 0, c], "the first start's fetch is repeated once, not the second")
        // A genuine idle gap of more than 180 days loses the first envelope after it (an accepted cost of the WP-D
        // review): here the record that jumped and the own 0x42, a delta from it in the same envelope.
        XCTAssertEqual(v.log.count(containing: "fetch: 2 skipped, more than 180 days above the records before"), 2)
        XCTAssertEqual(v.log.count(containing: "fetching again"), 1)
        XCTAssertEqual(v.sealedRecords().map { SimRing.uid(ofBody: $0.body) }, [1])
    }

    func testAnAcceptedFetchEndsTheRowOfDamagedFetches() {
        let w = DrainWorld()
        w.ring.add(3)
        var damaged = true
        w.ring.fetchMode = { _, _ in damaged ? .damaged : .normal }
        w.session()
        damaged = false
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ringState.damagedStreak, 0)
        damaged = true
        w.session()
        XCTAssertNil(w.state.drainPause, "two damaged fetches, not in a row")
    }

    /// C3-G2 (ruling m4, amendment 18 G-5 (d)): only a non-empty ACCEPT zeroes `damaged_streak`. Clean fetches
    /// that accept nothing, an empty ACCEPT or a result ff on an empty buffer, leave the row standing, so a
    /// ring that sends damaged and such fetches in turn is paused at the second damaged one.
    func testCleanFetchesThatAcceptNothingDoNotEndTheRow() {
        for emptyIsFF in [false, true] {
            let w = DrainWorld()
            w.ring.add(3)
            w.ring.logsClock = { _ in false }
            w.ring.emptyIsFF = emptyIsFF
            var damaged = false
            w.ring.fetchMode = { _, _ in damaged ? .damaged : .normal }
            XCTAssertEqual(w.session(), .ok)
            damaged = true
            XCTAssertEqual(w.session(), .error(reason: "damaged fetch"))
            XCTAssertEqual(w.ringState.damagedStreak, 1)
            damaged = false
            let sealed = w.state.outbox.count
            XCTAssertEqual(w.session(), .ok)
            XCTAssertEqual(w.state.outbox.count, sealed + 1, "only the FINAL batch")
            XCTAssertEqual(w.ringState.damagedStreak, 1, "nothing accepted")
            XCTAssertNil(w.state.drainPause)
            damaged = true
            XCTAssertEqual(w.session(), .error(reason: "damaged fetch"))
            XCTAssertEqual(w.ringState.damagedStreak, 2)
            XCTAssertEqual(w.state.drainPause?.reason, "damaged", emptyIsFF ? "ff on an empty buffer" : "empty ACCEPT")
        }
    }

    /// v3 G1 "Summary" [M 9], ruling m7: the summary's `n` is logged against the parsed count, one line for
    /// each fetch where they differ, with the two numbers only; the mismatch changes nothing else.
    func testASummaryCountMismatchIsLoggedAndHasNoEffect() {
        let clean = DrainWorld()
        clean.ring.add(20)
        clean.ring.perFetch = 8
        XCTAssertEqual(clean.session(), .ok)
        XCTAssertEqual(clean.log.count(containing: "fetch summary"), 0)
        for delta in [1, 300] {
            let w = DrainWorld()
            w.ring.add(20)
            w.ring.perFetch = 8
            w.ring.summaryCountDelta = delta
            XCTAssertEqual(w.session(), .ok)
            XCTAssertEqual(w.ring.writes, clean.ring.writes, "delta \(delta)")
            XCTAssertEqual(w.sealedRecords(), clean.sealedRecords(), "delta \(delta)")
            XCTAssertEqual(w.ringState, clean.ringState, "delta \(delta)")
            let lines = w.log.lines.filter { $0.contains("fetch summary") }
            XCTAssertEqual(lines.count, w.ring.fetchStarts.count, "one line a fetch, delta \(delta)")
            var parsed = 0
            for line in lines {
                let words = line.split(separator: " ")
                guard words.count == 9, let n = Int(words[5].dropLast()), let count = Int(words[6]),
                      line == "drain: fetch summary n = \(n), \(count) records parsed" else {
                    XCTFail("not the two numbers alone: \(line)")
                    continue
                }
                XCTAssertEqual(n, count + delta, line)
                parsed += count
            }
            XCTAssertGreaterThanOrEqual(parsed, 20, "the records of every fetch, delta \(delta)")
        }
    }

    func testResult00WithoutAMarkerAcceptsEveryRecord() {
        let w = DrainWorld()
        w.ring.add(5)
        XCTAssertEqual(w.session(), .ok)
        let uids = w.sealedRecords().map { SimRing.uid(ofBody: $0.body) }
        XCTAssertEqual(uids, w.ring.store.map(\.uid))
        XCTAssertEqual(w.ringState.marker, w.marker(of: w.ring.store.last!))
        XCTAssertEqual(w.ringState.cursorMs, w.ring.store.last!.ringMs)
    }

    func testAFoundMarkerAcceptsOnlyTheRecordsAfterIt() {
        let w = DrainWorld()
        w.ring.add(10)
        let m = w.marker(of: w.ring.store[4])
        w.setRing { $0.cursorMs = 5000; $0.marker = m }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.sealedRecords().map { SimRing.uid(ofBody: $0.body) }, Array(6 ... 11))
    }

    func testMarkerMissingAt0FoundAt100IsPersistedAndReused() {
        let w = DrainWorld()
        w.ring.add(10)
        let m = w.marker(of: w.ring.store[4])   // ring_ms 5000; the cursor says 5050
        w.setRing { $0.cursorMs = 5050; $0.marker = m }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(Array(w.ring.fetchStarts.prefix(2)), [5050, 4950])
        XCTAssertEqual(w.sealedRecords().map { SimRing.uid(ofBody: $0.body) }, Array(6 ... 11))
        XCTAssertEqual(w.ringState.fetchBackMs, 100)
        let cursor = w.ringState.cursorMs
        let before = w.ring.fetchStarts.count
        w.ring.add(2)
        w.session()
        XCTAssertEqual(w.ring.fetchStarts[before], cursor - 100, "the next session starts 100 ms back")
    }

    /// WP-D (critic-far-future-record-cursor-3): the marker came from one fetch, so that fetch is made once again
    /// (start 0 here), with no rebase; it delivers the marker's record again, so the ff is learned as designed. A
    /// corrupt last record is not delivered again, and an ff to the fetch made again goes back too (WP-D2, audit
    /// drain-8): DrainFarFutureTests.
    func testFFAtEveryBackOffAfterAnAcceptedFetchIsTheTopOfTheBuffer() {
        let w = DrainWorld()
        w.ring.add(5)
        w.ring.logsClock = { _ in false }   // so that FRESH's clock rows do not apply
        w.ring.fetchMode = { n, start in n >= 2 && start > 0 ? .ff : .normal }
        XCTAssertEqual(w.session(), .ok)
        let c = w.ringState.cursorMs
        guard c >= 1000 else { return XCTFail("cursor \(c)") }
        XCTAssertEqual(w.ring.fetchStarts, [0, c, c - 100, c - 1000, 0])
        XCTAssertTrue(w.ringState.ffAtTop)
        XCTAssertEqual(w.ringState.fetchBackMs, 0, "the previous back-off is restored")
        XCTAssertEqual(w.log.count(containing: "rebase"), 0)
        XCTAssertEqual(w.log.count(containing: "ff at the top: fetching the marker's record again"), 1)
        // Learned: the next session takes ff at 1000 as the top too, without an accepted fetch first.
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(Array(w.ring.fetchStarts.suffix(3)), [c, c - 100, c - 1000])
        XCTAssertEqual(w.log.count(containing: "rebase"), 0)
    }

    /// The same on an [M 7] ring that answers ff only at its top: the fetch made again delivers the marker's
    /// record, and ff is learned from that (WP-D).
    func testFFAtTheTopIsLearnedWhenTheFetchMadeAgainDeliversTheMarker() {
        let w = DrainWorld()
        w.ring.add(5)
        w.ring.logsClock = { _ in false }
        w.ring.fetchMode = { n, start in n >= 2 && start > 0 ? .ff : .normal }
        XCTAssertEqual(w.session(), .ok)
        let c = w.ringState.cursorMs
        guard c >= 1000 else { return XCTFail("cursor \(c)") }
        XCTAssertEqual(w.ring.fetchStarts, [0, c, c - 100, c - 1000, 0])
        XCTAssertTrue(w.ringState.ffAtTop)
        XCTAssertEqual(w.ringState.cursorMs, c)
        XCTAssertEqual(w.ringState.fetchBackMs, 0, "the previous back-off is restored")
        XCTAssertEqual(w.log.count(containing: "rebase"), 0)
        XCTAssertEqual(w.log.count(containing: "ff at the top: the marker's record was delivered again"), 1)
        XCTAssertEqual(w.sealedRecords().count, 5, "nothing sealed twice")
        XCTAssertFalse(w.ringState.replaying)
    }

    /// ff at the top of the buffer is an empty fetch at the top: FINAL ends a replay (C3-G2: "fresh_after_empty
    /// = true"), but only after an ok fetch in the session (WP-D2 ruling R9): here every start gets ff, so the replay
    /// is kept, and the next session that reads to the top ends it.
    func testFFAtTheTopEndsAReplayOnlyAfterAnOkFetch() {
        let w = DrainWorld()
        w.ring.add(5)
        w.ring.logsClock = { _ in false }
        w.ring.fetchMode = { n, start in n >= 2 && start > 0 ? .ff : .normal }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertTrue(w.ringState.ffAtTop)
        let c = w.ringState.cursorMs
        guard c >= 1000 else { return XCTFail("cursor \(c)") }
        w.setRing { $0.replaying = true }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(Array(w.ring.fetchStarts.suffix(3)), [c, c - 100, c - 1000])
        XCTAssertTrue(w.ringState.replaying, "R9: no ok fetch, so no top")
        XCTAssertNil(w.batches().last!.anchor)
        w.ring.fetchMode = { _, _ in .normal }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertFalse(w.ringState.replaying, "ended at FINAL")
    }

    func testFFAt1000WithNothingLearnedRebases() {
        let w = DrainWorld()
        w.ring.add(5)
        let m = w.marker(of: w.ring.store[4])
        w.setRing { $0.cursorMs = 5000; $0.marker = m }
        w.ring.fetchMode = { n, _ in n <= 3 ? .ff : .normal }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(Array(w.ring.fetchStarts.prefix(4)), [5000, 4900, 4000, 0])
        XCTAssertEqual(w.log.count(containing: "rebase: marker lost"), 1)
        XCTAssertFalse(w.ringState.ffAtTop)
    }

    func testMarkerAbsentAt1000RebasesAndReReadsEverything() {
        let w = DrainWorld()
        w.ring.add(5)
        let m = Marker(tag: 0x60, ringMs: 5000, bodySha256: String(repeating: "0", count: 64))
        w.setRing { $0.cursorMs = 5000; $0.marker = m; $0.lastEvidenceMs = DrainWorld.start }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(Array(w.ring.fetchStarts.prefix(4)), [5000, 4900, 4000, 0])
        XCTAssertEqual(w.sealedRecords().count, 6, "the full re-read")
        XCTAssertNil(w.batches().last!.anchor, "a replayed session sends no anchor")
        XCTAssertFalse(w.ringState.replaying, "cleared at FINAL after an empty fetch")
        XCTAssertFalse(w.ringState.unreachableSuspected, "a marker rebase is not a restart signal")
        XCTAssertEqual(w.ringState.lastNewDataMs, 0, "replayed records are not evidence")
    }

    func testASecondMarkerLossInOneSessionEndsIt() {
        let w = DrainWorld()
        w.ring.add(5)
        let m = Marker(tag: 0x60, ringMs: 5000, bodySha256: String(repeating: "0", count: 64))
        w.setRing { $0.cursorMs = 5000; $0.marker = m }
        w.ring.fetchMode = { n, _ in n >= 5 ? .result(0x00) : .normal }   // 00 without the marker
        XCTAssertEqual(w.session(), .error(reason: "marker lost"))
        XCTAssertEqual(w.ring.fetchStarts.count, 7)
        XCTAssertTrue(w.ringState.replaying, "replaying survives the error")
    }

    func testFFWithoutAMarkerResetsTheCursor() {
        let w = DrainWorld()
        w.ring.add(5)
        w.markerlessCursorAllowed = true   // unreachable today (WP-D choice (a)); the row stays for WP-R
        w.setRing { $0.cursorMs = 4000 }
        w.ring.fetchMode = { n, _ in n == 1 ? .ff : .normal }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(Array(w.ring.fetchStarts.prefix(2)), [4000, 0])
        XCTAssertEqual(w.sealedRecords().count, 6)
        XCTAssertNil(w.batches().last!.anchor, "replayed")
        XCTAssertEqual(w.log.count(containing: "rebase"), 0, "not a rebase")
        XCTAssertFalse(w.ringState.replaying)
    }

    func testFFOnAnEmptyRingAtCursor0() {
        // The second row (the review's mutant F1): a ring that learned ff at the top, with a re-read from 0 pending.
        for (ffAtTop, replaying) in [(false, false), (true, true)] {
            let w = DrainWorld()
            w.ring.emptyIsFF = true
            w.ring.logsClock = { _ in false }
            w.setRing { $0.ffAtTop = ffAtTop; $0.replaying = replaying }
            XCTAssertEqual(w.session(), .ok)
            XCTAssertEqual(w.ring.fetchStarts, [0])
            XCTAssertEqual(w.lastEnd, .stoppedShort, "WP-D2 ruling R5: one ff from a ring with no marker is no top")
            XCTAssertEqual(w.ringState.replaying, replaying, "kept: R7 alone ends this clock-less ring stopped short")
            XCTAssertEqual(w.batches().count, 1)
            XCTAssertTrue(w.batches()[0].isFinal)
            XCTAssertNil(w.batches()[0].anchor)
        }
    }

    /// Found by the model test: a re-read after a rebase whose fetch at 0 is refused once (ff). C3-G2's
    /// "empty buffer" row would clear `replaying` at FINAL with the cursor at 0, and the next session would take
    /// the whole buffer as new data. The engine keeps `replaying` while a replay is in progress.
    func testFFAt0DuringAReplayDoesNotEndIt() {
        let w = DrainWorld()
        w.ring.logsClock = { _ in false }
        w.ring.add(5)
        w.session()
        w.upload()
        w.pass(7 * 3_600_000)
        var refuse = true
        w.ring.fetchMode = { _, start in
            if start == 0 && refuse {
                refuse = false
                return .ff
            }
            return .normal
        }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "rebase: nothing for 6 hours"), 1)
        XCTAssertEqual(w.ringState.cursorMs, 0)
        XCTAssertTrue(w.ringState.replaying, "kept (deviation)")
        w.pass(3_600_000)
        let evidence = w.ringState.lastNewDataMs
        let sealed = w.sealOrder.count
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.sealedRecords(since: sealed).count, 5, "the re-read, as a replay")
        XCTAssertNil(w.batches().last!.anchor)
        XCTAssertEqual(w.ringState.lastNewDataMs, evidence, "no local evidence")
        XCTAssertFalse(w.ringState.replaying, "cleared at the top")
    }

    func testAnyOtherResultEndsInError() {
        let w = DrainWorld()
        w.ring.fetchMode = { _, _ in .result(0x05) }
        XCTAssertEqual(w.session(), .error(reason: "fetch result 05"))
        let v = DrainWorld()
        v.ring.add(2)
        let m = v.marker(of: v.ring.store[1])
        v.setRing { $0.cursorMs = 2000; $0.marker = m }
        v.ring.fetchMode = { _, _ in .result(0x01) }
        XCTAssertEqual(v.session(), .error(reason: "fetch result 01"), "also with a marker held")
    }
}
