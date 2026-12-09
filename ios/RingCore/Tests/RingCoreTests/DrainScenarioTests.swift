// End-to-end scenarios of v3 I1 (WP5b), amendment 1 I1-1 and amendment 3 C3-G4 not covered row by row.

import XCTest
@testable import RingCore

final class DrainScenarioTests: XCTestCase {
    private let hour: UInt64 = 3_600_000

    func testANormalTwoPassSync() {
        let w = DrainWorld()
        w.ring.add(40)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ring.fetchStarts.count, 2)
        let b = w.batches()
        XCTAssertEqual(b.count, 2)
        XCTAssertEqual(b[0].records.count, 41)
        XCTAssertNotNil(b[1].anchor)
        w.upload()
        XCTAssertEqual(w.neverUploaded, [])
        XCTAssertEqual(w.state.outbox.count, 0)
        XCTAssertEqual(w.files.paths.filter { $0.contains("Outbox") }, [])
    }

    func testACounterRestartDeliveredAfterTheMarkerIsAccepted() {
        let w = DrainWorld()
        w.ring.order = .storageOrder
        w.ring.add(10)
        w.session()
        w.upload()
        w.pass(3 * hour)
        w.ring.reboot()
        w.ring.add(5)
        let sealed = w.sealOrder.count
        XCTAssertEqual(w.session(), .ok)
        let records = w.sealedRecords(since: sealed)
        XCTAssertEqual(records.map(\.ringMs), [1000, 2000, 3000, 4000, 5000, 5010], "lower ring_ms, accepted")
        XCTAssertEqual(w.log.count(containing: "rebase"), 0)
        XCTAssertNotNil(w.batches().last!.anchor)
        w.upload()
        XCTAssertEqual(w.neverUploaded, [])
    }

    func testACounterRestartNotDeliveredWithAKnownClockRecordRebases() {
        let w = DrainWorld()
        w.ring.add(10)
        w.session()
        w.upload()
        XCTAssertTrue(w.ringState.clockRecordKnown)
        w.pass(3 * hour)
        w.ring.reboot()
        w.ring.add(5)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "rebase: own clock record missing"), 1)
        XCTAssertTrue(w.ringState.ownClockMissed)
        w.upload()
        XCTAssertEqual(w.neverUploaded, [], "the re-read from 0 holds the new boot's records")
        XCTAssertFalse(w.ringState.unreachableSuspected, "its own 0x42 arrived in the re-read")
    }

    func testARingThatLogsTheClockOnlyOnceRebasesOnce() {
        let w = DrainWorld()
        w.ring.logsClock = { $0 == 1 }
        w.ring.add(10)
        for _ in 0 ..< 10 {
            let start = w.now
            XCTAssertEqual(w.session(), .ok)
            w.upload()
            w.pass(start + 3 * hour - w.now)
        }
        XCTAssertEqual(w.log.count(containing: "rebase"), 1)
        XCTAssertTrue(w.ringState.ownClockMissed)
        XCTAssertTrue(w.ringState.unreachableSuspected)
    }

    func testARebasedSessionThatLosesTheLink() {
        let w = DrainWorld()
        w.ring.logsClock = { _ in false }
        w.ring.add(20)
        w.session()
        w.upload()
        let evidence = w.ringState.lastNewDataMs
        w.pass(7 * hour)
        var dropReRead = true
        w.ring.fetchMode = { _, start in
            if start == 0 && dropReRead {
                dropReRead = false
                return .dropAfterChunks(1)
            }
            return .normal
        }
        XCTAssertEqual(w.session(), .error(reason: "link lost"))
        XCTAssertEqual(w.log.count(containing: "rebase: nothing for 6 hours"), 1)
        XCTAssertTrue(w.ringState.replaying, "replaying survives a lost link")
        XCTAssertEqual(w.batches().filter(\.isFinal).count, 1, "no final batch in the session that lost its link")
        w.pass(hour)
        let sealed = w.sealOrder.count
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.sealedRecords(since: sealed).count, 20, "the re-read continues")
        XCTAssertNil(w.batches().last!.anchor, "no anchor")
        XCTAssertEqual(w.ringState.lastNewDataMs, evidence, "no local evidence")
        XCTAssertFalse(w.ringState.replaying, "cleared at FINAL after an empty fetch")
        w.upload()
        XCTAssertEqual(w.ringState.lastNewDataMs, evidence, "the server had them all")
    }
}
