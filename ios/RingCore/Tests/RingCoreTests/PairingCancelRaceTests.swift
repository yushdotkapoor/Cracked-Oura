// A cancel of `run`'s task that lands right after a ring reply the wizard must still act on: an unusable nonce
// reply counts (A26 §1, A28 §6.2), and a result other than 00 latches (A28 §4). The cancel is fired from the log
// note the wizard writes on that reply: after the reply arrived, before the wizard acted on it, which is the
// owner's tap landing in that window on a device. Ported from the WP5c reviewer's ReviewM1RaceTests.

import Foundation
import XCTest
@testable import RingCore

final class PairingCancelRaceTests: XCTestCase {
    private func runCancelling(_ w: PairingWorld, on trigger: String) -> PairingOutcome? {
        let task = Box<Task<Void, Never>?>(nil)
        let fired = Box(false)
        w.log.onNote = { message in
            if !fired.value, message.contains(trigger) {
                fired.value = true
                task.value?.cancel()
            }
        }
        let flow = w.flow, serial = w.serial
        let ended = ResultBox<PairingOutcome>()
        task.value = Task(executorPreference: w.sim.executor) { ended.set(await flow.run(serial: serial)) }
        XCTAssertTrue(w.advance(until: { ended.value != nil }))
        w.settle()
        w.log.onNote = nil
        XCTAssertTrue(fired.value, "the trigger \(trigger) was noted")
        return ended.value
    }

    /// Count 1 (one block, silence). The Retry's nonce request is answered `2f 02 2f 00` and the cancel lands
    /// right after that reply. §6.2: "An unusable reply to the nonce request adds 1 when it arrives" → 2 → latch,
    /// count 0. The next Retry writes nothing more to the ring.
    func testAnUnusableNonceReplyThenACancelStillCountsAndLatches() {
        let w = PairingWorld()
        w.ring.authMode = { _ in .silence }
        guard case .stopped(.r10, _) = w.run() else { return XCTFail("setup") }
        XCTAssertEqual(w.wizard?.authNoResult, 1)
        XCTAssertEqual(w.ring.writes.auths, 1)
        w.ring.nonceAnswer = { $0 == 2 ? .status(0x00) : nil }
        _ = runCancelling(w, on: "nonce request: a reply of")
        XCTAssertEqual(w.state.syncLatch?.reason, PairingFlow.noResultLatchReason, "the unusable reply makes the count 2 and latches")
        XCTAssertEqual(w.wizard?.authNoResult, 0)
        let nonces = w.ring.nonceRequests
        XCTAssertEqual(w.run(), .latched(reason: PairingFlow.noResultLatchReason))
        XCTAssertEqual(w.ring.nonceRequests - nonces, 0, "latched: nothing more is written")
        XCTAssertEqual(w.ring.writes.auths, 1, "one block in all, as without the cancel")
    }

    /// The same at count 0: the unusable reply is counted (1) although the cancel lands right after it; the run
    /// stops with the interrupted text. The next Retry's one block, silent, makes the count 2 and latches.
    func testAnUnusableNonceReplyThenACancelAtCount0StillCounts() {
        let w = PairingWorld()
        w.ring.nonceAnswer = { $0 == 1 ? .status(0x00) : nil }
        XCTAssertEqual(runCancelling(w, on: "nonce request: a reply of"), .stopped(at: .r10, reason: PairingFlow.interruptedText))
        XCTAssertEqual(w.wizard?.authNoResult, 1, "the reply counts")
        XCTAssertNil(w.state.syncLatch)
        w.ring.authMode = { _ in .silence }
        XCTAssertEqual(w.run(), .latched(reason: PairingFlow.noResultLatchReason))
        XCTAssertEqual(w.ring.writes.auths, 1)
    }

    /// A result 01 at R10 (the flag true) with the cancel landing right after it arrived: §4 and §7 point 1
    /// still latch, set "refused", take the 1 off and clear the flag, and the latch is notified. A latch from a
    /// real ring reply is never dropped for a cancel (the reviewer's mutant MC6).
    func testAResult01ThenACancelStillLatches() {
        let w = PairingWorld()
        w.ring.authMode = { _ in .result(0x01) }
        _ = runCancelling(w, on: "authentication refused (result 01)")
        XCTAssertEqual(w.state.syncLatch?.reason, "authentication refused (result 01)")
        XCTAssertEqual(w.wizard?.installState, .refused)
        XCTAssertEqual(w.wizard?.authNoResult, 0)
        XCTAssertEqual(w.wizard?.installSentBefore, false)
        XCTAssertEqual(w.notifier.kinds, ["sync_latch"])
        XCTAssertEqual(w.ring.writes.auths, 1)
    }

    /// The control without a cancel: the same schedule latches at the unusable reply.
    func testAnUnusableNonceReplyWithoutACancelLatches() {
        let w = PairingWorld()
        w.ring.authMode = { _ in .silence }
        guard case .stopped(.r10, _) = w.run() else { return XCTFail("setup") }
        w.ring.nonceAnswer = { $0 == 2 ? .status(0x00) : nil }
        XCTAssertEqual(w.run(), .latched(reason: PairingFlow.noResultLatchReason))
        XCTAssertEqual(w.wizard?.authNoResult, 0)
        XCTAssertEqual(w.ring.writes.auths, 1)
    }
}
