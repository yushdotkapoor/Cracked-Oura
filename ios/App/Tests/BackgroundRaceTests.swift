// Controlled interleavings of the background sync, ported from the independent review of WP6d
// (/tmp/rev-wp6d-tools/ReviewerTests.swift, findings 1 and 2): each pauses one call at a chosen point,
// lets the other side move, then resumes it.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

/// A clock whose next `nowMs()` can be made to stop until `resume` is signalled: the coordinator reads the
/// time after it has read the gate, so this pauses an arming between its check and its action.
private final class PausingClock: RingClock, @unchecked Sendable {
    let clock: SteppedClock
    let entered = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var stop = false
    init(_ clock: SteppedClock) { self.clock = clock }
    func stopNext() { lock.withLock { stop = true } }
    func nowMs() -> UInt64 {
        let hold = lock.withLock { () -> Bool in
            defer { stop = false }
            return stop
        }
        if hold {
            entered.signal()
            _ = resume.wait(timeout: .now() + 5)
        }
        return clock.nowMs()
    }
    func sleep(ms: UInt64) async { await clock.sleep(ms: ms) }
}

/// A log that stops the first "ble ready" note until `resume` is signalled: `BLETransport.connect()` makes
/// it after its attempt is ready and before it returns, so this pauses a pending connect that has completed
/// but not yet been seen by its `LinkedTransport`.
final class PausingLog: Log, @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var first = true
    private var lines: [String] = []
    var all: [String] { lock.withLock { lines } }
    func note(_ category: String, _ text: String) {
        let block: Bool = lock.withLock {
            lines.append("\(category): \(text)")
            guard category == "ble", text == "ready", first else { return false }
            first = false
            return true
        }
        if block {
            entered.signal()
            _ = resume.wait(timeout: .now() + 5)
        }
    }
}

/// Polls until the condition holds or `seconds` pass, without failing: for "this does not happen".
private func soon(within seconds: TimeInterval, _ condition: @Sendable () -> Bool) async -> Bool {
    let deadline = Date() + seconds
    while !condition() {
        guard Date() < deadline else { return false }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return true
}

final class BackgroundRaceTests: XCTestCase {
    /// Review finding 1: `enterPairing()` begins to wait after the arming read the gate and before it armed.
    /// The connect may be armed, but it must not stay armed: it never counts as newly armed while waiting.
    func testPairingWaitCannotBeginBetweenCheckAndArm() async throws {
        let w = try BackgroundWorld()
        let clock = PausingClock(w.clock)
        let c = BackgroundCoordinator(state: w.store, gate: w.gate, links: w.links, clock: clock,
                                      log: w.log, sessions: { _ in nil }, wake: w.timers.wake)
        c.start()   // the real gate observer, before any ring is due
        try w.addRing("RINGA")
        XCTAssertEqual(w.gate.beginSession(serial: "BUSY", fromPairing: false), .started)
        clock.stopNext()
        let arm = Task.detached { c.recheckArming() }
        XCTAssertEqual(clock.entered.wait(timeout: .now() + 5), .success)
        let wizard = Task { await w.gate.enterPairing() }
        await waitUntil("the real gate to wait") { w.gate.pairingWaits }
        clock.resume.signal()
        await arm.value
        XCTAssertTrue(w.links.pending.isEmpty, "a connect stayed armed after pairingWaits became true: \(w.links.events)")
        XCTAssertEqual(c.debugCounters.armed, 0, "and it is not counted as armed")
        wizard.cancel()
        _ = await wizard.value
        w.gate.endSession(serial: "BUSY")
    }

    /// The same, when the wizard enters (the gate is free) in that window: its observer's cancel runs after
    /// the arming, and nothing stays pending once `enterPairing()` has returned.
    func testPairingEntryBetweenCheckAndArmLeavesNothingPending() async throws {
        let w = try BackgroundWorld()
        let clock = PausingClock(w.clock)
        let c = BackgroundCoordinator(state: w.store, gate: w.gate, links: w.links, clock: clock,
                                      log: w.log, sessions: { _ in nil }, wake: w.timers.wake)
        c.start()
        try w.addRing("RINGA")
        clock.stopNext()
        let arm = Task.detached { c.recheckArming() }
        XCTAssertEqual(clock.entered.wait(timeout: .now() + 5), .success)
        let wizard = Task { await w.gate.enterPairing() }
        await waitUntil("the gate to be set") { w.gate.pairingActive }
        clock.resume.signal()
        await arm.value
        let entry = await wizard.value
        XCTAssertEqual(entry, .entered)
        XCTAssertTrue(w.links.pending.isEmpty, "\(w.links.events)")
        w.gate.leavePairing()
    }

    /// Review finding 2: a pending connect that completed, was cancelled before its `LinkedTransport` saw it,
    /// and whose link then dropped, must not end the link the wizard made afterwards on the same transport.
    func testStaleArmCompletionCannotDisconnectNewWizardLink() async throws {
        let log = PausingLog()
        let driver = FakeDriver()
        let links = BLERingLinks(central: BLECentral(driver: driver), log: log)
        let id = BackgroundLinksTests.ringA
        let transport = links.transport(serial: "RINGA", peripheralId: id)
        links.arm(serial: "RINGA", peripheralId: id)
        await waitUntil("the first start") { driver.starts.count == 1 }
        driver.emit(.ready(peripheralId: id))
        XCTAssertEqual(log.entered.wait(timeout: .now() + 5), .success)
        // The base's connect has completed; the LinkedTransport still says pending. The gate cancels it.
        links.cancel(serial: "RINGA")
        driver.emit(.disconnected)   // the old link drops before the pending connect resumes
        let wizard = Task { try await transport.connect() }
        await waitUntil("the wizard's new attempt") { driver.starts.count == 2 }
        driver.emit(.ready(peripheralId: id))
        try await value(of: wizard)
        XCTAssertEqual(transport.current, .taken)
        let before = driver.cancels
        log.resume.signal()
        await waitUntil("the old pending connect to finish") { log.all.contains("background: stale connect ended") }
        XCTAssertEqual(driver.cancels, before, "the stale completion ended the wizard's new link")
        XCTAssertEqual(transport.current, .taken)
        XCTAssertEqual(links.connected, ["RINGA"])
        await transport.disconnect()
    }

    /// The other half of finding 2: while the stale completion still holds its old link, a new pending
    /// connect waits for it to let go instead of finding the link busy (and silently not arming).
    func testARearmWaitsForAStaleCompletionToLetGo() async throws {
        let log = PausingLog()
        let driver = FakeDriver()
        let links = BLERingLinks(central: BLECentral(driver: driver), log: log)
        let id = BackgroundLinksTests.ringA
        links.arm(serial: "RINGA", peripheralId: id)
        await waitUntil("the first start") { driver.starts.count == 1 }
        driver.emit(.ready(peripheralId: id))
        XCTAssertEqual(log.entered.wait(timeout: .now() + 5), .success)
        links.cancel(serial: "RINGA")
        links.arm(serial: "RINGA", peripheralId: id)
        XCTAssertEqual(links.pending, ["RINGA"])
        // Give a re-arm that does not wait the time to find the link busy.
        _ = await soon(within: 0.2) { log.all.contains { $0.contains("busy") } }
        log.resume.signal()
        await waitUntil("the second attempt") { driver.starts.count == 2 }
        XCTAssertEqual(driver.cancels, 1, "the old link was ended first, and only it")
        XCTAssertEqual(links.pending, ["RINGA"])
        XCTAssertFalse(log.all.contains { $0.contains("busy") })
    }
}
