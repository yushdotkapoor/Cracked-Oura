// Amendment 29 WP-R6: the App's take-over. The offer rules of §5.2 (plainly with no entry or a latched one,
// behind a confirmation for a healthy entry, only while no pairing is open); Retry takes over again; RA3 calls
// `readyPage` (the app's `central.prepare()`); RA5 records the ring's identifier; RA9's closing page; the
// status line of an open take-over; the status refresh notes the cutovers. UIAdoptLinkTests: §5.10's App
// tests 1-3 (Rule LINK in AppScreens.flow).

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

private func adoptWizard(_ serial: String, peripheralId: String?, scan: Bool = false, past ra6: Bool = false) -> WizardState {
    var w = WizardState(serial: serial, part: "adopt", keySha256: nil, escrowConfirmed: ra6, offlineCopyConfirmed: false,
                        ownerResetConfirmed: false, peripheralId: peripheralId, hardwareId: nil, firmware: nil,
                        bootloader: nil, api: nil, promptSeen: false, probeClass: ra6 ? "keyed" : nil, bondProven: false,
                        resetEvidence: nil, installState: .none, installAttempts: 0, installAckInferred: false,
                        authOk: ra6, verifiedReported: ra6, reconnectOk: ra6, bundlingApproved: false)
    w.scan = scan
    return w
}

private func entry(_ peripheralId: String) -> RingState {
    RingState(peripheralId: peripheralId, hardwareId: nil, firmware: nil, bootloader: nil, api: nil, cursorMs: 0,
              marker: nil, fetchBackMs: 0, ffAtTop: false, clockRecordKnown: false, ownClockMissed: false,
              replaying: false, unreachableSuspected: false, lastEvidenceMs: 0, lastNewDataMs: 0, lastDrainMs: 0,
              nextAttemptMs: 0, retryStep: 0, damagedStreak: 0, authFailStreak: 0, registrationPending: false,
              verificationPending: false)
}

private struct SilentOwner: OwnerPrompt {
    func ask(_ question: OwnerQuestion) async -> OwnerAnswer { .cancelled }
    func show(step: PairingStep, message: String) async {}
}

final class UIAdoptStatusTests: XCTestCase {
    static let now: UInt64 = 1_800_000_000_000
    let serial = "RING0001"

    func testTheOpenTakeOverLineShowsUntilRA6sCommit() {
        var s = AppState(v: 1, rings: [serial: entry("p")], outbox: [], tzLog: [], lastTz: nil, rejectionsInARow: 0,
                         syncLatch: nil, uploadPause: nil, drainPause: nil, wizard: adoptWizard(serial, peripheralId: nil))
        func shown() -> Bool {
            StatusLines.lines(state: s, rejected: 0, server: nil, nowMs: Self.now, time: { "t\($0)" })
                .contains(StatusLine(.warning, StatusLines.takeOverOpenText))
        }
        XCTAssertTrue(shown())
        s.wizard = adoptWizard(serial, peripheralId: "p", past: true)
        XCTAssertFalse(shown(), "after RA6's commit the ring syncs")
        s.wizard?.part = "reset"
        s.wizard?.reconnectOk = false
        XCTAssertFalse(shown())
        s.wizard = nil
        XCTAssertFalse(shown())
    }

    func testTheStatusRefreshNotesTheCutovers() async throws {
        let root = NSTemporaryDirectory() + "ouraring-adopt-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let files = try DarwinFileStore(root: root + "/Ring")
        let store = StateStore(files: files, directory: files.root, notifier: SilentNotifier())
        try store.update { $0.rings[serial] = entry("p") }
        let ring = RingInfo(serial: serial, state: "registered", cutoverUtcMs: Self.now - 1000, resumeCursorMs: 0,
                            recordsTotal: 0, keyEscrowed: true, keyFingerprint: nil, keyVerified: true, confirmedCopies: 1)
        let m = StatusModel(state: store, files: files, clock: SteppedClock(Self.now), log: RecordingLog(),
                            server: { .status(ServerStatus(role: "live", serverTimeMs: Self.now, rings: [ring], backupLastOkMs: nil)) },
                            wake: {})
        XCTAssertNil(try store.read().rings[serial]?.cutoverUtcMs)
        await m.refresh()
        XCTAssertEqual(try store.read().rings[serial]?.cutoverUtcMs, Self.now - 1000)
    }
}

#if DEBUG   // WizardWorld runs on the DEBUG-only scripted fakes
final class UIAdoptTests: XCTestCase {
    static let key = [UInt8](0x40 ..< 0x50)

    /// The server's registered ring with this app's key escrowed and verified; the key on this phone and on
    /// the ring. `entry`: this phone's entry (the world's identifier); `latched`: a sync latch.
    private func world(entry hasEntry: Bool, latched: Bool = false) throws -> WizardWorld {
        let w = try WizardWorld()
        try w.keys.store(key: Self.key, serial: w.serial)
        w.ring.key = Self.key
        w.server.rings[w.serial] = RingInfo(serial: w.serial, state: "registered", cutoverUtcMs: WizardWorld.start - 86_400_000,
                                            resumeCursorMs: 0, recordsTotal: 0, keyEscrowed: false, keyFingerprint: nil,
                                            keyVerified: true, confirmedCopies: 1)
        w.server.holdKey(Self.key, serial: w.serial)
        try w.store.update { s in
            if hasEntry { s.rings[w.serial] = entry(w.peripheralId) }
            if latched { s.syncLatch = Pause(reason: "authentication failed twice without a result", atMs: WizardWorld.start) }
        }
        return w
    }

    /// Taps Take over with the serial typed and drives the run to its end.
    private func takeOver(_ w: WizardWorld, file: StaticString = #filePath, line: UInt = #line) -> WizardPage {
        let done = w.tap(.takeOver, text: w.serial)
        XCTAssertTrue(w.drive(until: { done.isSet }), "the run never ended", file: file, line: line)
        return w.model.page
    }

    /// The take-over steps the run's pages showed.
    private func takeOverSteps(_ w: WizardWorld) -> [PairingStep] { w.steps.filter(PairingFlow.isTakeOver) }

    func testTakeOverIsOfferedWhileNoPairingIsOpen() throws {
        let w = try world(entry: false)
        XCTAssertEqual(w.look().actions, [.start, .takeOver])
        try w.store.update { $0.wizard = adoptWizard(w.serial, peripheralId: nil) }
        XCTAssertEqual(w.look().actions, [.start], "Continue only")
        try w.store.update { $0.wizard?.part = "reset" }
        XCTAssertEqual(w.look().actions, [.start])
    }

    /// §5.2: a healthy entry asks first; Cancel goes back with nothing opened; confirming takes over to RA9.
    func testAHealthyEntryAsksBeforeItTakesOver() throws {
        let w = try world(entry: true)
        w.tap(.takeOver, text: w.serial)
        var page = w.look()
        XCTAssertEqual(page.kind, .question)
        XCTAssertEqual(page.text, WizardModel.confirmTakeOverText)
        XCTAssertEqual(page.actions, [.confirmTakeOver, .done])
        XCTAssertEqual(page.serial, w.serial)
        XCTAssertTrue(w.flows.isEmpty, "nothing ran")
        w.tap(.done)
        page = w.look()
        XCTAssertEqual(page.kind, .start)
        XCTAssertNil(w.wizard)
        XCTAssertTrue(w.flows.isEmpty)

        w.tap(.takeOver, text: w.serial)
        page = w.run(.confirmTakeOver)
        XCTAssertEqual(page.kind, .finished)
        XCTAssertEqual(page.step, .ra9, "RA9's closing page")
        XCTAssertEqual(page.text, PairingFlow.takeOverDoneText + " " + PairingFlow.neverListText)
        XCTAssertEqual(takeOverSteps(w), [.ra1, .ra2, .ra3, .ra4, .ra5, .ra6, .ra7, .ra8, .ra9])
        XCTAssertEqual(w.readyPages, 1, "RA3 calls readyPage (the app's central.prepare())")
        XCTAssertNil(w.wizard)
        XCTAssertEqual(w.state.rings[w.serial]?.peripheralId, w.peripheralId)
        XCTAssertEqual(w.ring.installs, 0, "a take-over never installs a key")
    }

    /// §5.2: with no entry, or a latched one, Take over runs at once. RA5's hook records the identifier the
    /// new entry gets; the latch stops the connect until the owner clears it.
    func testNoEntryOrALatchedEntryTakesOverAtOnce() throws {
        let w = try world(entry: false)
        let page = takeOver(w)
        XCTAssertFalse(w.pages.contains { $0.text == WizardModel.confirmTakeOverText })
        XCTAssertEqual(page.step, .ra9)
        XCTAssertEqual(w.state.rings[w.serial]?.peripheralId, w.peripheralId, "RA5 recorded it")
        XCTAssertEqual(w.readyPages, 1)

        let latched = try world(entry: true, latched: true)
        let stopped = takeOver(latched)
        XCTAssertFalse(latched.pages.contains { $0.text == WizardModel.confirmTakeOverText })
        XCTAssertEqual(latched.flows.count, 1)
        XCTAssertTrue(stopped.actions.contains(.clearStop), "\(stopped)")
        XCTAssertEqual(latched.ring.auths, 0)
    }

    /// RA5 stops when the app did not record the ring's identifier, before any key-derived frame.
    func testRA5NeedsTheRecordedIdentifier() throws {
        let w = try world(entry: false)
        w.reportsPeripheral = false
        let page = takeOver(w)
        XCTAssertEqual(page.step, .ra5)
        XCTAssertTrue(page.text.contains("This app did not record which Bluetooth device the ring is."), page.text)
        XCTAssertEqual(w.ring.nonceRequests, 0)
        XCTAssertEqual(w.ring.auths, 0)
    }

    /// A take-over's stop before its wizard opened (RA1, no server): Retry takes over again; it never runs the
    /// reset part.
    func testRetryOfATakeOverStopTakesOverAgain() throws {
        let w = try world(entry: false)
        w.server.unreachable = ["status"]
        var page = takeOver(w)
        XCTAssertEqual(page.step, .ra1)
        XCTAssertNil(w.wizard)
        XCTAssertTrue(page.actions.contains(.retry), "\(page)")
        w.server.unreachable = []
        page = w.run(.retry)
        XCTAssertEqual(page.step, .ra9)
        XCTAssertTrue(w.steps.allSatisfy(PairingFlow.isTakeOver), "\(w.steps)")
    }
}
#endif

/// §5.10's App tests 1-3: Rule LINK in AppScreens.flow, over the real links and a FakeDriver.
final class UIAdoptLinkTests: XCTestCase {
    static let i1 = BackgroundLinksTests.ringA
    static let i2 = BackgroundLinksTests.ringB
    let serial = UIRoutedTransportTests.serial

    private func world(wizard: WizardState) throws -> UIRoutedTransportTests.World {
        let w = try UIRoutedTransportTests.World(answersStart: false)
        try w.keychain.store(key: Array(0 ..< 16), serial: serial)
        try w.services.state.update { s in
            s.rings[serial] = entry(Self.i1)
            s.wizard = wizard
        }
        return w
    }

    /// App test 1, and test 3's cases on the entry's identifier and on a scan.
    func testATakeOverOnI1UsesTheBackgroundsEngineThenScans() async throws {
        let w = try world(wizard: adoptWizard(serial, peripheralId: nil))
        var first: WizardFlow? = AppScreens.flow(serial: serial, services: w.services, owner: SilentOwner())
        XCTAssertTrue(first?.transport === w.services.links.transport(serial: serial, peripheralId: Self.i1), "over I1's link")
        XCTAssertTrue(first?.drain === w.services.engine(serial: serial), "the background's engine")
        XCTAssertEqual(first?.reusable(), true)

        // RA4's connect failed: `scan` (PairingAdoptTests case B).
        try w.services.state.update { $0.wizard?.scan = true }
        XCTAssertEqual(first?.reusable(), false, "a flow on the entry's identifier once scan is set")
        w.services.links.arm(serial: serial, peripheralId: Self.i1)   // the background's pending connect
        XCTAssertEqual(w.services.links.pending, [serial])
        first = nil   // Start replaces the model's flow
        let second = AppScreens.flow(serial: serial, services: w.services, owner: SilentOwner())
        XCTAssertEqual(w.services.links.pending, [], "releaseRing cancelled it")
        let routed = try XCTUnwrap(second.transport as? RoutedTransport, "a scan")
        XCTAssertTrue(second.drain?.deps.transport === routed, "an engine of the flow's own")
        XCTAssertEqual(second.reusable(), false, "it reached nothing while scan is true")

        let starts = w.driver.starts.count
        let connect = Task { try await routed.connect() }
        await waitUntil("the scan starts") { w.driver.starts.count > starts }
        XCTAssertNil(w.driver.starts.last?.peripheralId, "a scan")
        w.driver.emit(.ready(peripheralId: Self.i1))
        try await connect.value
        XCTAssertEqual(second.peripheralId(), Self.i1, "the scan adopted I1")
        XCTAssertTrue(w.services.links.transport(serial: serial, peripheralId: Self.i1).base === routed.scanning,
                      "one transport for the ring")
        try w.services.state.update { $0.wizard?.peripheralId = Self.i1 }   // RA5
        XCTAssertEqual(second.reusable(), true, "a run that scanned, on the wizard's identifier")
        await routed.disconnect()
    }

    /// App test 2 (a kill after RA6's commit on I2, entry I1) and test 3's case on the wizard's identifier.
    func testAfterRA6sCommitOnI2TheFlowUsesI2WithItsOwnEngine() throws {
        let w = try world(wizard: adoptWizard(serial, peripheralId: Self.i2, scan: true, past: true))
        let made = AppScreens.flow(serial: serial, services: w.services, owner: SilentOwner())
        let i2 = w.services.links.transport(serial: serial, peripheralId: Self.i2)
        XCTAssertTrue(made.transport === i2, "over I2's link")
        XCTAssertTrue(made.drain?.deps.transport === i2, "RA8 drains on I2, with an engine of the flow's own")
        XCTAssertFalse(made.drain === w.services.engine(serial: serial), "not the background's (I1)")
        XCTAssertEqual(made.peripheralId(), Self.i2)
        XCTAssertTrue(made.reusable(), "after RA8 fails on the wizard's identifier")
    }
}
