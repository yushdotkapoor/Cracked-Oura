// PA ruling 2b: a fresh pairing's flow is made before the scan has found the ring, and kept for Retry. Once
// the scan has found it, every connect goes through the ring's LinkedTransport (whose base is the scanning
// transport), so a connect after the background armed the ring waits for its cleanup as WP6d's does.
//
// The firmware reply's head (09 12 02 00 00 03 04 03 01 00 01, version 3.4.3) follows a test vector of open_oura,
// https://github.com/Th0rgal/open_oura at commit e57c43c (crates/oura-protocol/src/device.rs:114), used here as test
// data under its licence:
//
//   MIT License
//
//   Copyright (c) 2026 Thomas Marchand
//
//   Permission is hereby granted, free of charge, to any person obtaining a copy
//   of this software and associated documentation files (the "Software"), to deal
//   in the Software without restriction, including without limitation the rights
//   to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//   copies of the Software, and to permit persons to whom the Software is
//   furnished to do so, subject to the following conditions:
//
//   The above copyright notice and this permission notice shall be included in all
//   copies or substantial portions of the Software.
//
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//   IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//   FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//   AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//   LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//   OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//   SOFTWARE.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

/// As PausingLog, once `hold()` was called: stops the next "ble ready" note made outside a wizard run until
/// `resume` is signalled. `BLETransport.connect()` makes that note after its attempt is ready and before it
/// returns, so this holds the background's pending connect that has completed but not yet been seen by its
/// LinkedTransport. A run's own connects follow its "reset part from" note and precede its "ended:" note,
/// which comes before the run leaves the gate, so they pass. Not keyed on "armed a connect": the coordinator
/// notes that after `links.arm` has started the connect, so under load the "ready" can come first.
final class HoldingLog: Log, @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var holding = false
    private var inRun = false
    private var lines: [String] = []
    var all: [String] { lock.withLock { lines } }
    func hold() { lock.withLock { holding = true } }
    func note(_ category: String, _ text: String) {
        let block: Bool = lock.withLock {
            lines.append("\(category): \(text)")
            if category == "pairing", text.hasPrefix("reset part from") { inRun = true }
            if category == "pairing", text.hasPrefix("ended:") { inRun = false }
            guard holding, !inRun, category == "ble", text == "ready" else { return false }
            holding = false
            return true
        }
        if block {
            entered.signal()
            _ = resume.wait(timeout: .now() + 5)
        }
    }
}

private struct SilentOwner: OwnerPrompt {
    func ask(_ question: OwnerQuestion) async -> OwnerAnswer { .cancelled }
    func show(step: PairingStep, message: String) async {}
}

final class UIRoutedTransportTests: XCTestCase {
    static let id = BackgroundLinksTests.ringA
    static let serial = "RINGA"

    final class World: @unchecked Sendable {
        let root = NSTemporaryDirectory() + "ouraring-routed-" + UUID().uuidString.lowercased()
        let driver: FakeDriver
        /// The driver answers every start with "ready" by itself.
        let driverAnswers: Bool
        let log = HoldingLog()
        let keychain = KeychainStore(backend: InMemoryKeychain())
        let services: AppServices

        init(answersStart: Bool) throws {
            PairingFlow.processEnded()
            driver = FakeDriver(answersStart: answersStart)
            driverAnswers = answersStart
            let files = try DarwinFileStore(root: root + "/Ring")
            services = AppServices(AppServices.Parts(
                files: files, directory: files.root, keychain: keychain, accounts: InMemoryKeychain(),
                identities: FakeIdentityKeychain(), connections: FakeConnections(nil), cipher: AESCipher(),
                digest: CryptoKitDigest(), clock: SystemClock(), zone: TestZone(), ids: SystemIDSource(),
                notifier: SilentNotifier(), log: log, appInfo: (app: "1.0 (1)", os: "iOS 17.5", model: "iPhone15,2"),
                central: BLECentral(driver: driver), runTime: { _ in {} }))
        }

        deinit { try? FileManager.default.removeItem(atPath: root) }

        /// R12 has passed: the ring's entry and key, the wizard where a Retry resumes at R13.
        func pastR12(_ serial: String) throws {
            try keychain.store(key: Array(0 ..< 16), serial: serial)
            try services.state.update { s in
                s.rings[serial] = RingState(
                    peripheralId: UIRoutedTransportTests.id, hardwareId: nil, firmware: nil, bootloader: nil, api: nil,
                    cursorMs: 0, marker: nil, fetchBackMs: 0, ffAtTop: false, clockRecordKnown: false,
                    ownClockMissed: false, replaying: false, unreachableSuspected: false, lastEvidenceMs: 0,
                    lastNewDataMs: 0, lastDrainMs: 0, nextAttemptMs: 0, retryStep: 0, damagedStreak: 0,
                    authFailStreak: 0, registrationPending: false, verificationPending: false)
                s.wizard = WizardState(serial: serial, part: "reset", keySha256: nil, escrowConfirmed: true,
                                       offlineCopyConfirmed: true, ownerResetConfirmed: true,
                                       peripheralId: UIRoutedTransportTests.id, hardwareId: nil, firmware: nil,
                                       bootloader: nil, api: nil, promptSeen: true, probeClass: nil, bondProven: true,
                                       resetEvidence: nil, installState: .acked, installAttempts: 1,
                                       installAckInferred: false, authOk: true, verifiedReported: true,
                                       reconnectOk: true, bundlingApproved: false)
            }
        }
    }

    /// A fresh pairing's flow (made before the scan), its routed transport, and R5's scan done on it.
    private func scanned(_ w: World) async throws -> (WizardFlow, RoutedTransport) {
        let made = AppScreens.flow(serial: Self.serial, services: w.services, owner: SilentOwner())
        let routed = try XCTUnwrap(made.transport as? RoutedTransport, "a fresh pairing's flow is routed")
        XCTAssertNil(made.peripheralId())
        let starts = w.driver.starts.count
        let scan = Task { try await routed.connect() }
        await waitUntil("the scan starts") { w.driver.starts.count == starts + 1 }
        XCTAssertNil(w.driver.starts.last?.peripheralId, "a scan")
        if !w.driverAnswers { w.driver.emit(.ready(peripheralId: Self.id)) }
        try await scan.value
        XCTAssertTrue(routed.current === routed.scanning, "the scan's connection is the scanning transport's")
        await routed.disconnect()
        XCTAssertEqual(made.peripheralId(), Self.id, "adopted: the ring's identifier")
        return (made, routed)
    }

    /// The lines of one run of the flow: from its "reset part" note to its end.
    private func runLines(_ log: HoldingLog, _ n: Int) -> [String] {
        let all = log.all
        let starts = all.indices.filter { all[$0].hasPrefix("pairing: reset part from") }
        let ends = all.indices.filter { all[$0].hasPrefix("pairing: ended:") }
        guard starts.count >= n, ends.count >= n else { return [] }
        return Array(all[starts[n - 1] ... ends[n - 1]])
    }

    /// The run's outcome, or nil (and the run cancelled) when it has not ended within 10 s: a run that never
    /// ends fails the test instead of hanging it.
    private func bounded(_ run: Task<PairingOutcome, Never>) async -> PairingOutcome? {
        await withTaskGroup(of: PairingOutcome?.self) { group in
            group.addTask { await run.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            if first == nil { run.cancel() }
            group.cancelAll()
            return first
        }
    }

    /// One run of the kept flow while the background's pending connect, armed before it, has completed but
    /// is held: the run's gate cancels it, and the run's connect must wait for its cleanup.
    private func runAgainstACleanup(_ w: World, _ made: WizardFlow, run n: Int,
                                    file: StaticString = #filePath, line: UInt = #line) async -> PairingOutcome {
        XCTAssertEqual(w.log.entered.wait(timeout: .now() + 5), .success, "run \(n): the pending connect is held", file: file, line: line)
        // `serial` captured: Swift 6.3's region checker warns on dynamic `Self` inside a Task's closure.
        let run = Task { [flow = made.flow, serial = Self.serial] in await flow.run(serial: serial) }
        try? await Task.sleep(nanoseconds: 300_000_000)
        w.log.hold()   // for the next run: the connect the background arms when this run ends
        w.log.resume.signal()
        guard let result = await bounded(run) else {
            XCTFail("run \(n) did not end within 10 s: \(w.log.all.suffix(15))", file: file, line: line)
            return .stopped(at: .r13, reason: "did not end")
        }
        if case .stopped(at: .r13, reason: let reason) = result, reason.contains("could not connect") {
            XCTFail("REAL PAIRING OUTCOME (run \(n)): \(reason); driver starts=\(w.driver.starts.count)", file: file, line: line)
        }
        let lines = runLines(w.log, n)
        XCTAssertTrue(lines.contains("background: stale connect ended"), "run \(n) waited for the cleanup: \(lines)", file: file, line: line)
        XCTAssertEqual(lines.filter { $0 == "ble: ready" }.count, 1, "run \(n): one connection of its own: \(lines)", file: file, line: line)
        return result
    }

    /// (a) The WP6d reviewer's R13 scenario through AppScreens.flow, with the flow made before the scan: the
    /// background's pending connect completes as the wizard's run begins; the run's connect waits for its
    /// cleanup and does not stop with "could not connect".
    func testAfterTheScanTheFlowWaitsForTheBackgroundsCleanup() async throws {
        let w = try World(answersStart: true)
        let (made, routed) = try await scanned(w)
        try w.pastR12(Self.serial)
        w.log.hold()
        w.services.coordinator.start()
        _ = await runAgainstACleanup(w, made, run: 1)
        let linked = w.services.links.transport(serial: Self.serial, peripheralId: Self.id)
        XCTAssertTrue(routed.current === linked, "the run connected through the LinkedTransport")
        w.log.resume.signal()
        w.services.links.cancel(serial: Self.serial)
    }

    /// (d) A Retry after a stop past R12, on the same kept flow, also goes through the LinkedTransport: the
    /// same race on the Retry (the background re-arms the ring when the first run releases the gate).
    func testARetryAfterAStopPastR12GoesThroughTheLinkedTransport() async throws {
        let w = try World(answersStart: true)
        let (made, routed) = try await scanned(w)
        try w.pastR12(Self.serial)
        w.log.hold()
        w.services.coordinator.start()
        let first = await runAgainstACleanup(w, made, run: 1)
        guard case .stopped(let step, _) = first, [.r13, .r14, .r15, .r16].contains(step) else {
            return XCTFail("the first run stops past R12: \(first)")
        }
        _ = await runAgainstACleanup(w, made, run: 2)
        XCTAssertTrue(routed.current === w.services.links.transport(serial: Self.serial, peripheralId: Self.id))
        w.log.resume.signal()
        w.services.links.cancel(serial: Self.serial)
    }

    // MARK: (c) a connect around the adopt

    private func routedOnly(_ w: World) -> (BLERingLinks, RoutedTransport) {
        let links = BLERingLinks(central: w.services.parts.central, log: w.log)   // reports to no coordinator
        let scanning = w.services.parts.central.transport(peripheralId: nil, log: w.log)
        return (links, RoutedTransport(serial: Self.serial, scanning: scanning, links: links, log: w.log))
    }

    private func scan(_ w: World, _ routed: RoutedTransport) async throws {
        let scan = Task { try await routed.connect() }
        await waitUntil("the scan starts") { w.driver.starts.count == 1 }
        // The adopt happens while this connect is in flight: it stays the scanning transport's connection.
        XCTAssertNil(routed.scanning.peripheralId)
        w.driver.emit(.ready(peripheralId: Self.id))
        try await scan.value
        XCTAssertEqual(routed.scanning.peripheralId, Self.id)
        XCTAssertTrue(routed.current === routed.scanning, "the connect that saw the adopt keeps its side")
        await routed.disconnect()
    }

    /// The background's connect is up first: the wizard's connect takes it, making no second connection.
    func testAConnectAfterTheBackgroundsConnectTakesIt() async throws {
        let w = try World(answersStart: false)
        let (links, routed) = routedOnly(w)
        try await scan(w, routed)
        links.arm(serial: Self.serial, peripheralId: Self.id, afterMs: 0)
        await waitUntil("the background's connect starts") { w.driver.starts.count == 2 }
        w.driver.emit(.ready(peripheralId: Self.id))
        await waitUntil("the background's connect is up") { links.connected.contains(Self.serial) }
        try await routed.connect()
        XCTAssertEqual(w.driver.starts.count, 2, "taken, not a second connection")
        let linked = links.transport(serial: Self.serial, peripheralId: Self.id)
        XCTAssertTrue(routed.current === linked)
        XCTAssertEqual(linked.current, .taken)
        await routed.disconnect()
        XCTAssertEqual(linked.current, .idle)
        XCTAssertTrue(links.connected.isEmpty)
    }

    /// The wizard's connect is up first: the background's arm makes no second connection and leaves it.
    func testTheBackgroundsArmAfterTheWizardsConnectLeavesIt() async throws {
        let w = try World(answersStart: false)
        let (links, routed) = routedOnly(w)
        try await scan(w, routed)
        let connect = Task { try await routed.connect() }
        await waitUntil("the wizard's connect starts") { w.driver.starts.count == 2 }
        w.driver.emit(.ready(peripheralId: Self.id))
        try await connect.value
        let linked = links.transport(serial: Self.serial, peripheralId: Self.id)
        XCTAssertEqual(linked.current, .taken)
        links.arm(serial: Self.serial, peripheralId: Self.id, afterMs: 0)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(w.driver.starts.count, 2, "no second connection")
        XCTAssertTrue(links.pending.isEmpty)
        XCTAssertEqual(linked.current, .taken, "the wizard's connection is left")
        await routed.disconnect()
        XCTAssertEqual(linked.current, .idle)
    }

    // MARK: Condition 2: the mismatch fall-back

    /// When the ring's LinkedTransport is not over this scanning transport, the connect goes to the scanning
    /// transport and says so in one line that the scrubber leaves as it is.
    func testAMismatchedLinkIsLoggedNotSilent() async throws {
        let w = try World(answersStart: true)
        let log = RecordingLog()
        // Links over another central: their LinkedTransport's base is never this scanning transport.
        let other = BLERingLinks(central: BLECentral(driver: FakeDriver(answersStart: true)), log: log)
        let scanning = w.services.parts.central.transport(peripheralId: nil, log: log)
        let routed = RoutedTransport(serial: Self.serial, scanning: scanning, links: other, log: log)
        try await routed.connect()
        await routed.disconnect()
        XCTAssertEqual(log.lines.filter { $0.contains("another transport") }, [], "no mismatch before the scan")
        try await routed.connect()
        XCTAssertTrue(routed.current === scanning)
        await routed.disconnect()
        let note = "wizard: the ring's link has another transport; connecting directly"
        XCTAssertEqual(log.lines.filter { $0 == "[ble] " + note }.count, 1)
        XCTAssertEqual(LogScrubber.scrub(note), note)
        XCTAssertEqual(LogScrubber.category("ble"), "ble")
    }

    // MARK: Review item 13, M10: the disconnect goes to the connection's transport

    /// A ring's linked transport that records the calls it gets.
    final class SpyTransport: LinkedRing, @unchecked Sendable {
        let base: BLETransport
        private let lock = NSLock()
        private var calls: [String] = []
        var seen: [String] { lock.withLock { calls } }
        init(base: BLETransport) { self.base = base }
        func connect() async throws { lock.withLock { calls.append("connect") } }
        func disconnect() async { lock.withLock { calls.append("disconnect") } }
        func write(_ bytes: [UInt8]) async throws { lock.withLock { calls.append("write") } }
        func notifications() -> AsyncStream<[UInt8]> { AsyncStream { $0.finish() } }
        var lastAttErrorWasInsufficientSecurity: Bool { false }
    }

    /// Once the scan has found the ring, a connect goes through the ring's linked transport, and so does the
    /// disconnect after it (its phase and link change there), not straight to the scanning transport.
    func testTheDisconnectAfterALinkedConnectGoesToTheLinkedTransport() async throws {
        let w = try World(answersStart: true)
        let scanning = w.services.parts.central.transport(peripheralId: nil, log: w.log)
        let spy = SpyTransport(base: scanning)
        let routed = RoutedTransport(scanning: scanning, log: w.log) { _ in spy }
        try await routed.connect()
        await routed.disconnect()
        XCTAssertNotNil(scanning.peripheralId, "the scan found the ring")
        XCTAssertEqual(spy.seen, [], "the scan's connection was the scanning transport's")
        try await routed.connect()
        XCTAssertTrue(routed.current === spy)
        await routed.disconnect()
        XCTAssertEqual(spy.seen, ["connect", "disconnect"])
    }

    #if DEBUG   // the scripted fakes (Sources/UI/Debug) exist in debug builds only (review item 18)
    // MARK: Review item 5: a ring whose serial differs

    /// R5's firmware and serial reads, answered by a ring whose serial is another one.
    private func answerAnotherSerial(_ w: World, round: Int) async {
        await waitUntil("R5's firmware read") { w.driver.writes.count >= round * 2 + 1 }
        w.driver.emit(.wrote(nil))
        w.driver.emit(.value([0x09, 0x12, 2, 0, 0, 3, 4, 3, 1, 0, 1, 1, 2, 3, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66]))
        await waitUntil("R5's serial read") { w.driver.writes.count >= round * 2 + 2 }
        w.driver.emit(.wrote(nil))
        let other = [UInt8(0)] + Array("RINGOTHER".utf8)
        w.driver.emit(.value([0x19, UInt8(other.count)] + other))
    }

    /// Item 5: the ring R5 reached says another serial, so R5 stops. Retry scans again: it does not connect
    /// to the rejected peripheral, and the routed transport that reached it is not kept.
    func testARetryAfterAnotherSerialScansAgain() async throws {
        let seed = try WizardWorld()
        seed.ring.connectFails = { _ in true }
        XCTAssertEqual(seed.run().step, .r5)
        let w = try World(answersStart: true)
        try w.services.state.update { $0.wizard = seed.wizard }
        let screens = AppScreens(services: w.services, dashboard: DashboardModel(services: w.services, tokens: OwnedTokens(nil)),
                                 pkcs12: FakePKCS12(passphrase: "unused", identity: FakeIdentity(certificateDER: [0x30])),
                                 holding: nil, cleaner: BundleFileCleaner(inboxDirectories: []))
        let start = try XCTUnwrap(screens.wizard.page.button(.start))
        let first = Task { await screens.wizard.perform(start, text: seed.serial) }
        await answerAnotherSerial(w, round: 0)
        await first.value
        XCTAssertEqual(screens.wizard.page.step, .r5)
        XCTAssertTrue(screens.wizard.page.text.contains("serial differs"), screens.wizard.page.text)
        XCTAssertTrue(screens.wizard.page.text.contains("If another Oura ring is near the phone, take it to another room, then tap Retry."),
                      screens.wizard.page.text)
        XCTAssertEqual(screens.wizard.page.buttons.map(\.action), [.retry, .startOver, .abandon])
        XCTAssertNil(try w.services.state.read().wizard?.peripheralId, "the rejected ring is not recorded")
        let again = try XCTUnwrap(screens.wizard.page.button(.retry))
        let retry = Task { await screens.wizard.perform(again) }
        await answerAnotherSerial(w, round: 1)
        await retry.value
        XCTAssertEqual(w.driver.starts.count, 2)
        XCTAssertNil(w.driver.starts[0].peripheralId, "the first connect scans")
        XCTAssertNil(w.driver.starts[1].peripheralId, "Retry scans again, it does not connect to the rejected peripheral")
    }
    #endif
}
