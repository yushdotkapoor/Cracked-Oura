// Controlled interleavings of the background sync, ported from the independent review of WP6d
// (its findings 1 and 2): each pauses one call at a chosen point,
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

    /// The same for the delayed connect: the wait begins while it is being armed (review F7, M5).
    func testPairingWaitCannotBeginWhileTheDelayedConnectIsArmed() async throws {
        let w = try BackgroundWorld()
        try w.addRing("RINGA", nextAttemptMs: BackgroundWorld.start + BackgroundWorld.hour)
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        w.links.onArm = {
            entered.signal()
            _ = resume.wait(timeout: .now() + 5)
        }
        XCTAssertEqual(w.gate.beginSession(serial: "BUSY", fromPairing: false), .started)
        let arm = Task.detached { [coordinator = w.coordinator!] in coordinator.start() }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        let wizard = Task { await w.gate.enterPairing() }
        await waitUntil("the gate to wait") { w.gate.pairingWaits }
        resume.signal()
        await arm.value
        XCTAssertEqual(w.links.events, ["arm RINGA in 3600 s", "cancel RINGA"])
        XCTAssertEqual(w.counters.armed, 0)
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
        links.arm(serial: "RINGA", peripheralId: id, afterMs: 0)
        await waitUntil("the first start") { driver.starts.count == 1 }
        driver.emit(.ready(peripheralId: id))
        XCTAssertEqual(log.entered.wait(timeout: .now() + 5), .success)
        // The base's connect has completed; the LinkedTransport still says pending. The gate cancels it.
        links.cancel(serial: "RINGA")
        driver.emit(.disconnected)   // the old link drops before the pending connect resumes
        let wizard = Task { try await transport.connect() }
        await waitUntil("the wizard's new attempt") { driver.starts.count == 2 }
        driver.emit(.ready(peripheralId: id))
        try await awaitedValue(of: wizard)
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
        let transport = links.transport(serial: "RINGA", peripheralId: id)
        links.arm(serial: "RINGA", peripheralId: id, afterMs: 0)
        await waitUntil("the first start") { driver.starts.count == 1 }
        driver.emit(.ready(peripheralId: id))
        XCTAssertEqual(log.entered.wait(timeout: .now() + 5), .success)
        links.cancel(serial: "RINGA")
        links.arm(serial: "RINGA", peripheralId: id, afterMs: 0)
        XCTAssertEqual(links.pending, ["RINGA"])
        await waitUntil("the re-arm to wait for the old pending connect to end") {
            transport.waitingForPendingConnects == 1
        }
        XCTAssertEqual(driver.starts.count, 1, "the re-arm has not connected before the old one ended")
        log.resume.signal()
        await waitUntil("the second attempt") { driver.starts.count == 2 }
        XCTAssertEqual(transport.waitingForPendingConnects, 0)
        XCTAssertEqual(driver.cancels, 1, "the old link was ended first, and only it")
        XCTAssertEqual(links.pending, ["RINGA"])
        XCTAssertFalse(log.all.contains { $0.contains("busy") })
    }

    // MARK: The owner's connect and a cancelled pending connect's cleanup (WP6d delta review)

    /// Delta review: a pending connect completes, the gate's observer cancels it before its LinkedTransport
    /// saw the completion, `enterPairing` returns, and the wizard connects at once (as PairingFlow's R13
    /// does, through `RingLink.withConnection`). The old link still holds `BLECentral`; the wizard must
    /// not fail with `busy` (R13's "could not connect … tap Retry"), but get the ring once the old link
    /// is let go. Ported from the WP6d delta review's tests.
    func testWizardDoesNotSurfaceBusyFromCancelledBackgroundArm() async throws {
        let serial = "RINGA", peripheral = BackgroundLinksTests.ringA
        let w = try BackgroundWorld()
        try w.addRing(serial, ok: false)
        try w.store.update { $0.rings[serial]?.peripheralId = peripheral }
        let log = PausingLog(), driver = FakeDriver()
        let links = BLERingLinks(central: BLECentral(driver: driver), log: log)
        let c = BackgroundCoordinator(state: w.store, gate: w.gate, links: links, clock: w.clock,
                                      log: log, sessions: { _ in nil }, wake: w.timers.wake)
        links.report(to: c)
        let transport = links.transport(serial: serial, peripheralId: peripheral)
        c.start()
        await waitUntil("the background driver start") { driver.starts.count == 1 }
        driver.emit(.ready(peripheralId: peripheral))
        XCTAssertEqual(log.entered.wait(timeout: .now() + 5), .success)
        let entry = await w.gate.enterPairing()
        XCTAssertEqual(entry, .entered)
        XCTAssertTrue(links.pending.isEmpty)
        w.gate.setPairingSerial(serial)
        let finished = Flag()
        let wizard = Task {
            // The transport boundary PairingFlow.onLink uses at R13.
            let result = await RingLink.withConnection(transport: transport, clock: w.clock,
                                                       connectTimeoutMs: 60_000, sender: nil) { _ in true }
            finished.set()
            return result
        }
        let responder = Task {
            while !finished.isSet && driver.starts.count < 2 { await Task.yield() }
            if driver.starts.count >= 2 { driver.emit(.ready(peripheralId: peripheral)) }
        }
        await waitUntil("the wizard to wait for the old pending connect to end") {
            transport.waitingForPendingConnects == 1
        }
        XCTAssertEqual(driver.starts.count, 1, "the wizard has not connected before the old one ended")
        log.resume.signal()
        let result = try await awaitedValue(of: wizard, "the wizard's connection")
        try await awaitedValue(of: responder)
        if case .ran(true) = result {} else {
            XCTFail("wizard got \(result); driver starts=\(driver.starts.count); R13 shows this as a tap-Retry error")
        }
        await waitUntil("the old pending connect's cleanup") { log.all.contains("background: stale connect ended") }
        w.gate.setPairingSerial(nil)
        w.gate.leavePairing()
    }

    /// The owner's wait for that cleanup is bounded by the drain's 30 s connect timeout: a cleanup that never
    /// finishes cannot hang the wizard; it then fails as a connect that found the link busy.
    func testAnOwnersWaitForAStaleCleanupIsBoundedAtThirtySeconds() async throws {
        let (log, driver, clock, links, transport) = try await staleLinkStillUp()
        let wizard = Task { try await transport.connect() }
        await waitUntil("the wizard to wait for the cleanup, its bound set") {
            transport.waitingForPendingConnects == 1 && clock.sleeping == 1
        }
        let start = clock.nowMs()
        clock.set(start + 29_999)
        XCTAssertEqual(clock.sleeping, 1, "1 ms before 30 s the bound's timer has not fired")
        XCTAssertEqual(transport.waitingForPendingConnects, 1, "and the wizard still waits")
        clock.set(start + 30_000)
        do {
            try await awaitedValue(of: wizard)
            XCTFail("the wizard connected while the old link held the central")
        } catch BLEError.busy {}
        XCTAssertEqual(transport.waitingForPendingConnects, 0)
        XCTAssertEqual(driver.starts.count, 1, "no second attempt")
        log.resume.signal()
        await waitUntil("the old pending connect's cleanup") { log.all.contains("background: stale connect ended") }
        XCTAssertEqual(links.connected, [])
    }

    /// And by the caller: `withConnection`'s connect timeout cancels the connect, which then stops waiting.
    func testAnOwnersWaitForAStaleCleanupEndsWhenItIsCancelled() async throws {
        let (log, driver, clock, _, transport) = try await staleLinkStillUp()
        let wizard = Task { try await transport.connect() }
        await waitUntil("the wizard to wait for the cleanup, its bound set") {
            transport.waitingForPendingConnects == 1 && clock.sleeping == 1
        }
        wizard.cancel()
        do {
            try await awaitedValue(of: wizard)
            XCTFail("connected")
        } catch is CancellationError {}
        XCTAssertEqual(transport.waitingForPendingConnects, 0)
        XCTAssertEqual(clock.sleeping, 0, "the bound's timer was let go")
        XCTAssertEqual(driver.starts.count, 1)
        log.resume.signal()
        await waitUntil("the old pending connect's cleanup") { log.all.contains("background: stale connect ended") }
    }

    /// Only a cancelled pending connect is waited for: with a live one (not reachable while the gate cancels
    /// every pending connect before the wizard runs) the owner's connect fails at once, as before.
    func testAnOwnersConnectDoesNotWaitForALivePendingConnect() async throws {
        let driver = FakeDriver(), clock = SteppedClock(BackgroundWorld.start)
        let links = BLERingLinks(central: BLECentral(driver: driver), log: RecordingLog(), clock: clock)
        let id = BackgroundLinksTests.ringA
        let transport = links.transport(serial: "RINGA", peripheralId: id)
        links.arm(serial: "RINGA", peripheralId: id, afterMs: 0)
        await waitUntil("the pending connect to start") { driver.starts.count == 1 }
        let owner = Task { try await transport.connect() }
        do {
            try await awaitedValue(of: owner, "the owner's connect")
            XCTFail("connected")
        } catch BLEError.busy {}
        XCTAssertEqual(transport.waitingForPendingConnects, 0)
        XCTAssertEqual(links.pending, ["RINGA"], "the live pending connect is left")
        links.cancel(serial: "RINGA")
    }

    /// A pending connect that completed and was cancelled before its LinkedTransport saw it: the old link is
    /// up, its cleanup is paused (until `log.resume`).
    private func staleLinkStillUp() async throws
        -> (PausingLog, FakeDriver, SteppedClock, BLERingLinks, LinkedTransport) {
        let log = PausingLog(), driver = FakeDriver(), clock = SteppedClock(BackgroundWorld.start)
        let links = BLERingLinks(central: BLECentral(driver: driver), log: log, clock: clock)
        let id = BackgroundLinksTests.ringA
        let transport = links.transport(serial: "RINGA", peripheralId: id)
        links.arm(serial: "RINGA", peripheralId: id, afterMs: 0)
        await waitUntil("the first start") { driver.starts.count == 1 }
        driver.emit(.ready(peripheralId: id))
        XCTAssertEqual(log.entered.wait(timeout: .now() + 5), .success)
        links.cancel(serial: "RINGA")
        return (log, driver, clock, links, transport)
    }
}
