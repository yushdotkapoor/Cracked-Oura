import Foundation
import XCTest
@testable import RingCore

/// The WP5b review minor at `enterPairing()`'s `guard !active` (resume order 0ce424e8 item 3), from the
/// reviewer's probe (RevProbeTests.testRevSecondEnterWhileTheGateIsSet): a second `enterPairing()` while
/// another call holds the gate waits like it waits for a running session, and the holder's `leavePairing()`
/// wakes it. Before the fix the second call returned `.entered` at once with the gate still the first one's,
/// so its `leavePairing()` cleared the first wizard's gate.
final class GateSecondEnterTests: XCTestCase {
    func testASecondEnterWaitsWhileTheGateIsSetAndTheHoldersLeaveWakesIt() {
        let w = DrainWorld()
        let gate = w.gate
        let seen = Trace()
        gate.addObserver { seen.add("\($0)") }
        XCTAssertEqual(w.sim.run { await gate.enterPairing() }, .entered)
        let second = ResultBox<SessionGate.Entry>()
        w.sim.spawn { second.set(await gate.enterPairing()) }
        w.sim.executor.runUntilIdle()
        XCTAssertNil(second.value, "waits while the gate is set")
        XCTAssertTrue(gate.pairingWaits)
        XCTAssertEqual(gate.beginSession(serial: "RING0001", fromPairing: false), .gateHeld)
        XCTAssertEqual(seen.lines, ["true"])

        gate.leavePairing()   // the first call's exit
        w.sim.executor.runUntilIdle()
        XCTAssertEqual(second.value, .entered)
        XCTAssertTrue(gate.pairingActive, "the gate the second call set")
        XCTAssertFalse(gate.pairingWaits)
        XCTAssertEqual(seen.lines, ["true", "false", "true"])

        gate.leavePairing()   // the second call's exit
        XCTAssertFalse(gate.pairingActive)
        XCTAssertEqual(seen.lines, ["true", "false", "true", "false"])
    }

    /// A second call cancelled while it waits for the gate is withdrawn (rule 8): no observer call, the first
    /// call's gate stays set, and the first call's `leavePairing()` wakes nobody.
    func testASecondEnterCancelledWhileTheGateIsSetIsWithdrawn() {
        let w = DrainWorld()
        let gate = w.gate
        let seen = Trace()
        gate.addObserver { seen.add("\($0)") }
        XCTAssertEqual(w.sim.run { await gate.enterPairing() }, .entered)
        let second = ResultBox<SessionGate.Entry>()
        let task = Task(executorPreference: w.sim.executor) { second.set(await gate.enterPairing()) }
        w.sim.executor.runUntilIdle()
        XCTAssertNil(second.value)
        task.cancel()
        w.sim.executor.runUntilIdle()
        XCTAssertEqual(second.value, .withdrawn)
        XCTAssertFalse(gate.pairingWaits)
        XCTAssertTrue(gate.pairingActive, "the first call's gate")
        gate.leavePairing()
        w.sim.executor.runUntilIdle()
        XCTAssertFalse(gate.pairingActive)
        XCTAssertEqual(seen.lines, ["true", "false"])
    }
}
