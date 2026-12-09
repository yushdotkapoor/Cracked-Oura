// The fetch bound (amendment 14 G-2; the Project Agent's ruling on the WP5a review: EnvelopeParser has no
// size bound, so the drain enforces it). A fetch whose chunk payloads exceed 16,777,216 bytes is discarded
// and the session ends END(error: fetch too large); the engine stops reading it there.

import XCTest
@testable import RingCore

final class DrainFetchBoundTests: XCTestCase {
    private let bound = 16_777_216

    func testAFetchThatNeverEndsStopsAtTheBound() {
        let w = DrainWorld()
        w.ring.add(5)
        w.ring.fetchMode = { _, _ in .endless }
        XCTAssertEqual(w.session(), .error(reason: "fetch too large"))
        XCTAssertGreaterThan(w.ring.endlessBytes, bound)
        XCTAssertLessThanOrEqual(w.ring.endlessBytes, bound + 64 * 253, "no more than one delivery past the bound")
        XCTAssertFalse(w.ring.connected)
        XCTAssertEqual(w.state.outbox.count, 0)
        XCTAssertEqual(w.ringState.cursorMs, 0)
        XCTAssertEqual(w.ringState.damagedStreak, 0, "not a damaged fetch")
        XCTAssertEqual(w.ringState.retryStep, 1)
    }

    func testAFetchOfExactlyTheBoundIsAcceptedAndOneByteMoreIsNot() {
        let w = DrainWorld()
        w.ring.add(5)
        w.ring.fetchMode = { n, _ in n == 1 ? .padded(total: 16_777_216) : .normal }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.sealedRecords().count, 6)
        let v = DrainWorld()
        v.ring.add(5)
        v.ring.fetchMode = { n, _ in n == 1 ? .padded(total: 16_777_217) : .normal }
        XCTAssertEqual(v.session(), .error(reason: "fetch too large"))
        XCTAssertEqual(v.state.outbox.count, 0)
    }
}
