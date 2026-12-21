// The coordinator's links over Bluetooth (`BLERingLinks`, `LinkedTransport`) with WP6a's scripted driver,
// and the app's one set of services (`AppServices`: one CredentialStore, one Uploader per process).
// CoreBluetooth itself is not involved.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class BackgroundLinksTests: XCTestCase {
    typealias W = BackgroundWorld
    static let ringA = "0f1e2d3c-4b5a-4978-8695-a4b3c2d1e0f1"
    static let ringB = "1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d"

    /// A session that takes the ring's link and ends with a disconnect, as the engine does.
    final class TakingSession: RingSession, @unchecked Sendable {
        let links: BLERingLinks
        init(links: BLERingLinks) { self.links = links }

        func runSession(serial: String, fromPairing: Bool, finishSoon: @escaping @Sendable () -> Bool) async -> SessionOutcome {
            let peripheral = serial == "RINGA" ? BackgroundLinksTests.ringA : BackgroundLinksTests.ringB
            let transport = links.transport(serial: serial, peripheralId: peripheral)
            do { try await transport.connect() } catch { return .error(reason: "connect") }
            await transport.disconnect()
            return .ok
        }
    }

    private struct Setup {
        let world: W
        let driver: FakeDriver
        let links: BLERingLinks
        let coordinator: BackgroundCoordinator
    }

    private func setUp(rings: [String: String], due: Bool = true, driver: FakeDriver = FakeDriver()) throws -> Setup {
        let w = try W()
        for (serial, peripheral) in rings {
            try w.addRing(serial, nextAttemptMs: due ? 0 : W.start + W.hour)
            try w.store.update { $0.rings[serial]?.peripheralId = peripheral }
        }
        let links = BLERingLinks(central: BLECentral(driver: driver), log: w.log)
        let session = TakingSession(links: links)
        let coordinator = BackgroundCoordinator(state: w.store, gate: w.gate, links: links, clock: w.clock, log: w.log,
                                                sessions: { _ in session }, wake: w.timers.wake)
        links.report(to: coordinator)
        return Setup(world: w, driver: driver, links: links, coordinator: coordinator)
    }

    func testAPendingConnectIsTheTransportsConnectAndTheSessionTakesItsLink() async throws {
        let s = try setUp(rings: ["RINGA": Self.ringA])
        s.coordinator.start()
        XCTAssertEqual(s.links.pending, ["RINGA"])
        await waitUntil("the driver to start") { s.driver.starts.count == 1 }
        XCTAssertEqual(s.driver.starts[0].peripheralId, Self.ringA, "the ring's own peripheral")

        s.driver.emit(.ready(peripheralId: Self.ringA))
        await waitUntil("the session to end") { s.coordinator.debugCounters.sessionsOk == 1 }
        await s.coordinator.idle()
        XCTAssertEqual(s.driver.starts.count, 1, "the session took the armed link; no second connect")
        XCTAssertEqual(s.links.pending, [])
        XCTAssertEqual(s.links.connected, [])
        XCTAssertGreaterThanOrEqual(s.driver.cancels, 1, "the session's disconnect reached the driver")
    }

    /// The next sync's connect reaches the driver with its delay, once the session's own disconnect is done.
    func testAfterASessionTheDriverHoldsADelayedConnect() async throws {
        let s = try setUp(rings: ["RINGA": Self.ringA], due: false)
        s.coordinator.start()
        await waitUntil("the delayed connect to start") { s.driver.starts.count == 1 }
        XCTAssertEqual(s.driver.starts[0].afterMs, W.hour)
        XCTAssertEqual(s.links.delayed, ["RINGA"])
        s.world.clock.set(W.start + W.hour)
        s.driver.emit(.ready(peripheralId: Self.ringA))
        await waitUntil("the session to end") { s.coordinator.debugCounters.sessionsOk == 1 }
        XCTAssertEqual(s.links.delayed, [])
        await s.coordinator.idle()
    }

    /// Review F1 (P1): iOS does not know the stored identifier, so every connect fails at once, its delay not waited
    /// for. The failed one steps the back-off and arms the next; that one is
    /// tried once more, and then nothing is armed.
    func testAnUnknownIdentifierDoesNotArmInALoop() async throws {
        let s = try setUp(rings: ["RINGA": Self.ringA], driver: FakeDriver(failsStart: .unknownPeripheral))
        s.coordinator.start()
        await waitUntil("three failures") { s.coordinator.debugCounters.failedConnects >= 3 }
        let more = await soon(within: 0.3) { s.driver.starts.count > 3 }
        XCTAssertFalse(more, "\(s.driver.starts.count) starts")
        XCTAssertEqual(try s.world.ring("RINGA").retryStep, 1)
        // One timer per ring (delta review N2): each failure's timer replaced the one before, all for its next attempt.
        XCTAssertEqual(s.world.timers.count, 1, "the app's timer tries again, if it still runs")
    }

    /// Review F5 (P6): Bluetooth goes off and comes on while the coordinator still counts the old connect as pending, so
    /// the arming moment finds nothing to arm. The connect is armed again once its end is seen.
    func testBluetoothOffAndOnAtOnceLeavesTheNextConnectArmed() async throws {
        for onFirst in [true, false] {
            for n in 1 ... 100 {
                let s = try setUp(rings: ["RINGA": Self.ringA], due: false)
                s.coordinator.start()
                await waitUntil("the delayed connect to start") { s.driver.starts.count == 1 }
                // "On" seen before the end of the old connect is how a lost race looks: made certain here.
                if onFirst { s.driver.emit(.poweredOn, attempt: 0) }
                s.driver.emit(.failed(.bluetoothUnavailable))
                if !onFirst { s.driver.emit(.poweredOn, attempt: 0) }
                let again = await soon(within: 5) { s.driver.starts.count == 2 }
                XCTAssertTrue(again, "on first: \(onFirst), try \(n): nothing armed")
                XCTAssertEqual(s.links.delayed, ["RINGA"])
                guard again else { return }
            }
        }
    }

    /// While Bluetooth stays off nothing is armed, however the connect ended.
    func testBluetoothOffArmsNothing() async throws {
        let s = try setUp(rings: ["RINGA": Self.ringA], due: false)
        s.coordinator.start()
        await waitUntil("the delayed connect to start") { s.driver.starts.count == 1 }
        s.driver.emit(.failed(.bluetoothUnavailable))
        await waitUntil("its end") { s.links.delayed.isEmpty }
        var more = await soon(within: 0.1) { s.driver.starts.count > 1 }
        XCTAssertFalse(more)

        // Off again after an "on" that was passed over: armed once for that "on", not again and again.
        s.coordinator.recheckArming()
        await waitUntil("the second") { s.driver.starts.count == 2 }
        s.driver.emit(.poweredOn, attempt: 0)
        s.driver.emit(.failed(.bluetoothUnavailable))
        await waitUntil("the third") { s.driver.starts.count == 3 }
        s.driver.emit(.failed(.bluetoothUnavailable))
        await waitUntil("its end") { s.links.delayed.isEmpty }
        more = await soon(within: 0.1) { s.driver.starts.count > 3 }
        XCTAssertFalse(more)
    }

    func testCancellingAPendingConnectEndsThatAttemptAndIsNoFailure() async throws {
        let s = try setUp(rings: ["RINGA": Self.ringA])
        s.coordinator.start()
        await waitUntil("the driver to start") { s.driver.starts.count == 1 }
        s.links.cancel(serial: "RINGA")
        XCTAssertEqual(s.links.pending, [], "at once")
        await waitUntil("the driver to let go") { s.driver.cancels == 1 }
        let transport = s.links.transport(serial: "RINGA", peripheralId: Self.ringA)
        await waitUntil("the cancelled pending connect to end") { transport.pendingConnectsRunning == 0 }
        XCTAssertEqual(s.coordinator.debugCounters.failedConnects, 0)
        XCTAssertEqual(try s.world.ring("RINGA").retryStep, 0)
    }

    func testAFailedPendingConnectIsReportedAndStepsTheBackOff() async throws {
        let s = try setUp(rings: ["RINGA": Self.ringA])
        s.coordinator.start()
        await waitUntil("the driver to start") { s.driver.starts.count == 1 }
        s.driver.emit(.failed(.connectFailed))
        await waitUntil("the failure to be reported") { s.coordinator.debugCounters.failedConnects == 1 }
        XCTAssertEqual(try s.world.ring("RINGA").retryStep, 1)
        XCTAssertEqual(s.links.pending, [])
    }

    /// The seam added to WP6a's central: Bluetooth reaching poweredOn is an arming moment (a1 G5-1).
    func testBluetoothPoweredOnIsAnArmingMoment() async throws {
        let s = try setUp(rings: ["RINGA": Self.ringA], due: false)
        s.coordinator.start()
        XCTAssertEqual(s.links.pending, [])
        // The ring is not due, so its delayed connect comes first. Waited for: it reaches the driver from a task, and
        // would else be counted or not as the tasks happen to run.
        await waitUntil("the delayed connect to start") { s.driver.starts.count == 1 }
        try s.world.setNextAttempt("RINGA", s.world.now)
        s.driver.emit(.poweredOn, attempt: 0)
        XCTAssertEqual(s.links.pending, ["RINGA"])
        await waitUntil("the connect for now to start") { s.driver.starts.count == 2 }
        XCTAssertEqual(s.driver.starts.map(\.afterMs), [W.hour, 0])
    }

    func testASecondRingIsNotArmedWhileTheFirstHoldsTheLinkAndThatIsNoFailure() async throws {
        let s = try setUp(rings: ["RINGA": Self.ringA, "RINGB": Self.ringB])
        s.coordinator.start()
        await waitUntil("one ring to keep the link") { s.links.pending.count == 1 }
        XCTAssertEqual(s.driver.starts.count, 1)
        XCTAssertEqual(s.coordinator.debugCounters.failedConnects, 0)
        XCTAssertTrue(s.world.log.lines.contains { $0.contains("the link is busy") })
    }

    /// The release step's cancel of a connection nobody took: the link is dropped before `cancel` returns,
    /// so a new pending connect finds it free instead of busy.
    func testCancellingAnUntakenConnectionDropsItAndARearmFollows() async throws {
        let w = try W()
        let driver = FakeDriver()
        let links = BLERingLinks(central: BLECentral(driver: driver), log: w.log)   // nobody to report to
        links.arm(serial: "RINGA", peripheralId: Self.ringA, afterMs: 0)
        await waitUntil("the driver to start") { driver.starts.count == 1 }
        driver.emit(.ready(peripheralId: Self.ringA))
        await waitUntil("the link to be up") { links.connected == ["RINGA"] }
        links.cancel(serial: "RINGA")
        XCTAssertEqual(links.connected, [])
        XCTAssertEqual(driver.cancels, 1, "dropped before cancel returned")
        links.arm(serial: "RINGA", peripheralId: Self.ringA, afterMs: 0)
        await waitUntil("a second attempt") { driver.starts.count == 2 }
        XCTAssertEqual(driver.cancels, 1)
        XCTAssertEqual(links.pending, ["RINGA"])
        XCTAssertFalse(w.log.lines.contains { $0.contains("busy") })
    }

    /// Rule 4 and the release step leave a link a session or the wizard took: `cancel` does not end it.
    func testCancellingATakenLinkLeavesIt() async throws {
        let w = try W()
        let driver = FakeDriver()
        let links = BLERingLinks(central: BLECentral(driver: driver), log: w.log)
        let transport = links.transport(serial: "RINGA", peripheralId: Self.ringA)
        links.arm(serial: "RINGA", peripheralId: Self.ringA, afterMs: 0)
        await waitUntil("the driver to start") { driver.starts.count == 1 }
        driver.emit(.ready(peripheralId: Self.ringA))
        await waitUntil("the link to be up") { links.connected == ["RINGA"] }
        try await transport.connect()   // the session takes the armed link
        XCTAssertEqual(transport.current, .taken)
        links.cancel(serial: "RINGA")   // synchronous: nothing of it runs later
        XCTAssertEqual(transport.current, .taken)
        XCTAssertEqual(links.connected, ["RINGA"])
        XCTAssertEqual(driver.cancels, 0, "the taken link was not ended")
        await transport.disconnect()
        XCTAssertEqual(driver.cancels, 1)
    }

    /// A link that is lost while its owner does not call `disconnect()` (the wizard after a lost link)
    /// stops counting as connected at once, so it does not block the next arming; and the end of that old
    /// link does not touch the next one.
    func testALostLinkStopsCountingAsConnected() async throws {
        let w = try W()
        let driver = FakeDriver()
        let links = BLERingLinks(central: BLECentral(driver: driver), log: w.log)
        let transport = links.transport(serial: "RINGA", peripheralId: Self.ringA)
        let connect = Task { try await transport.connect() }
        await waitUntil("the driver to start") { driver.starts.count == 1 }
        driver.emit(.ready(peripheralId: Self.ringA))
        try await awaitedValue(of: connect)
        XCTAssertEqual(links.connected, ["RINGA"])
        let reader = Task { for await _ in transport.notifications() {} }
        driver.emit(.value([1]))
        driver.emit(.disconnected)
        XCTAssertEqual(links.connected, [], "gone at once")
        _ = try await awaitedValue(of: reader)

        links.arm(serial: "RINGA", peripheralId: Self.ringA, afterMs: 0)
        await waitUntil("the next attempt") { driver.starts.count == 2 }
        driver.emit(.ready(peripheralId: Self.ringA))
        await waitUntil("the next link to be up") { links.connected == ["RINGA"] }
        driver.emit(.disconnected, attempt: driver.starts[0].attempt)   // a late event of the old link, routed at once
        XCTAssertEqual(links.connected, ["RINGA"], "the old link's end left the new one")
        XCTAssertEqual(transport.current, .armed)
    }

    // MARK: AppServices: one CredentialStore, one Uploader

    private func parts(_ w: W, keychain: InMemoryKeychain = InMemoryKeychain()) -> AppServices.Parts {
        AppServices.Parts(
            files: w.files, directory: w.files.root, keychain: KeychainStore(backend: keychain),
            accounts: InMemoryKeychain(), identities: FakeIdentityKeychain(), connections: FakeConnections(nil),
            cipher: AESCipher(), digest: CryptoKitDigest(), clock: w.clock, zone: TestZone(), ids: SystemIDSource(),
            notifier: SilentNotifier(), log: w.log, appInfo: (app: "1.0 (1)", os: "iOS 17.5", model: "iPhone15,2"),
            central: BLECentral(driver: FakeDriver()), runTime: { _ in {} })
    }

    func testTheProcessHasOneSetOfServices() throws {
        let w = try W()
        let made = CallList()
        let first = AppServices.shared { made.add("made"); return parts(w) }
        let second = AppServices.shared { made.add("made"); return parts(w) }
        XCTAssertTrue(first === second)
        XCTAssertTrue(first.credentials === second.credentials)
        XCTAssertTrue(first.uploader === second.uploader)
        XCTAssertLessThanOrEqual(made.all.count, 1, "the parts are made once per process")
    }

    /// Structural: no file of the app makes a CredentialStore or an Uploader except AppServices, once each.
    func testOnlyAppServicesMakesACredentialStoreOrAnUploader() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        guard let files = FileManager.default.enumerator(atPath: sources.path) else {
            throw XCTSkip("the app's sources are not readable here: \(sources.path)")
        }
        let making = try NSRegularExpression(pattern: #"\b(CredentialStore|Uploader)(\s*\.\s*init)?\s*\("#)
        var found: [String] = []
        for case let name as String in files where name.hasSuffix(".swift") {
            let text = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            for line in text.split(separator: "\n") {
                let code = line.trimmingCharacters(in: .whitespaces)
                if code.hasPrefix("//") { continue }
                let range = NSRange(code.startIndex..., in: code)
                for match in making.matches(in: code, range: range) {
                    found.append("\(name): \(code[Range(match.range(at: 1), in: code)!])")
                }
            }
        }
        XCTAssertEqual(found.sorted(), ["BackgroundCoordinator.swift: CredentialStore",
                                        "BackgroundCoordinator.swift: Uploader"])
    }

    /// The launch ends with an upload pass for what the outbox still holds: the pass asks the Keychain for
    /// the server's credentials (none here, so nothing is sent).
    func testLaunchStartsAnUploadPassForWhatTheOutboxHolds() async throws {
        let w = try W()
        let keychain = InMemoryKeychain()
        let services = AppServices(parts(w, keychain: keychain))
        try services.state.update(sealing: [(id: "b1", body: [1])]) { state in
            state.outbox.append(OutboxEntry(batchId: "b1", serial: "RINGA", file: "b1.orb", attempts: 0, nextTryMs: 0,
                                            fetchedAtMs: 0, ownClockRecords: 0, tzAtMs: []))
        }
        let asked = keychain.calls.count
        services.launch()
        await waitUntil("the launch's upload pass") { keychain.calls.count > asked }
        XCTAssertEqual(try services.state.read().outbox.map(\.batchId), ["b1"], "the launch rules kept the batch")
    }

    func testServicesWireOneStoreOneUploaderAndOneEnginePerRing() async throws {
        let w = try W()
        let services = AppServices(parts(w))
        XCTAssertNil(services.engine(serial: "RINGA"), "no engine for a ring without an entry")
        try w.addRing("RINGA")
        try services.state.update { $0.rings["RINGA"]?.peripheralId = Self.ringA }
        let engine = try XCTUnwrap(services.engine(serial: "RINGA"))
        XCTAssertTrue(engine === services.engine(serial: "RINGA"), "one engine per ring")
        XCTAssertTrue(services.links.transport(serial: "RINGA", peripheralId: Self.ringA)
            === services.links.transport(serial: "RINGA", peripheralId: Self.ringA), "one transport per ring")

        // The outbox the uploader reads is the store's own files.
        let id = "b1"
        try services.state.update(sealing: [(id: id, body: [1, 2, 3])]) { state in
            state.outbox.append(OutboxEntry(batchId: id, serial: "RINGA", file: id + ".orb", attempts: 0, nextTryMs: 0,
                                            fetchedAtMs: 0, ownClockRecords: 0, tzAtMs: []))
        }
        let outbox = services.uploader.outbox
        let entry = try XCTUnwrap(outbox.uploadable(nowMs: 0).first)
        XCTAssertEqual(try outbox.batchBody(entry), [1, 2, 3])
        try w.files.remove(services.state.path(of: entry))
        XCTAssertNil(try outbox.batchBody(entry), "a missing file is nil, not an error")

        // Review F6: an upload that makes room in a full outbox is an arming moment, whoever started it.
        try services.state.update {
            $0.rings["RINGA"]?.nextAttemptMs = W.start + W.hour
            $0.drainPause = Pause(reason: StateStore.pauseOutboxFull, atMs: 1)
        }
        services.coordinator.start()
        XCTAssertEqual(services.links.delayed, [])
        _ = try outbox.recordUploadResult(batchId: id, action: .done, newCount: nil, nowMs: w.now)
        XCTAssertEqual(services.links.delayed, ["RINGA"])
    }
}
