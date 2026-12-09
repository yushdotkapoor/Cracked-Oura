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

        func runSession(serial: String, fromPairing: Bool) async -> SessionOutcome {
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

    private func setUp(rings: [String: String], due: Bool = true) throws -> Setup {
        let w = try W()
        for (serial, peripheral) in rings {
            try w.addRing(serial, nextAttemptMs: due ? 0 : W.start + W.hour)
            try w.store.update { $0.rings[serial]?.peripheralId = peripheral }
        }
        let driver = FakeDriver()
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

    func testCancellingAPendingConnectEndsThatAttemptAndIsNoFailure() async throws {
        let s = try setUp(rings: ["RINGA": Self.ringA])
        s.coordinator.start()
        await waitUntil("the driver to start") { s.driver.starts.count == 1 }
        s.links.cancel(serial: "RINGA")
        XCTAssertEqual(s.links.pending, [], "at once")
        await waitUntil("the driver to let go") { s.driver.cancels == 1 }
        try await Task.sleep(nanoseconds: 20_000_000)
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
        try s.world.setNextAttempt("RINGA", s.world.now)
        s.driver.emit(.poweredOn, attempt: 0)
        XCTAssertEqual(s.links.pending, ["RINGA"])
        await waitUntil("the driver to start") { s.driver.starts.count == 1 }
    }

    func testASecondRingIsNotArmedWhileTheFirstHoldsTheLinkAndThatIsNoFailure() async throws {
        let s = try setUp(rings: ["RINGA": Self.ringA, "RINGB": Self.ringB])
        s.coordinator.start()
        await waitUntil("one ring to keep the link") { s.links.pending.count == 1 }
        XCTAssertEqual(s.driver.starts.count, 1)
        XCTAssertEqual(s.coordinator.debugCounters.failedConnects, 0)
        XCTAssertTrue(s.world.log.lines.contains { $0.contains("the link is busy") })
    }

    /// The release step's cancel of a connection nobody took: the link is dropped, and a new pending
    /// connect waits for that drop instead of finding the link busy.
    func testCancellingAnUntakenConnectionDropsItAndARearmFollows() async throws {
        let w = try W()
        let driver = FakeDriver()
        let links = BLERingLinks(central: BLECentral(driver: driver), log: w.log)   // nobody to report to
        links.arm(serial: "RINGA", peripheralId: Self.ringA)
        await waitUntil("the driver to start") { driver.starts.count == 1 }
        driver.emit(.ready(peripheralId: Self.ringA))
        await waitUntil("the link to be up") { links.connected == ["RINGA"] }
        links.cancel(serial: "RINGA")
        XCTAssertEqual(links.connected, [])
        links.arm(serial: "RINGA", peripheralId: Self.ringA)
        await waitUntil("a second attempt") { driver.starts.count == 2 }
        XCTAssertEqual(driver.cancels, 1, "the first link was dropped before the second attempt")
        XCTAssertEqual(links.pending, ["RINGA"])
    }

    /// A link that is lost while its owner does not call `disconnect()` (the wizard after a lost link)
    /// stops counting as connected, so it does not block the next arming.
    func testALostLinkStopsCountingAsConnected() async throws {
        let w = try W()
        let driver = FakeDriver()
        let links = BLERingLinks(central: BLECentral(driver: driver), log: w.log)
        let transport = links.transport(serial: "RINGA", peripheralId: Self.ringA)
        let connect = Task { try await transport.connect() }
        await waitUntil("the driver to start") { driver.starts.count == 1 }
        driver.emit(.ready(peripheralId: Self.ringA))
        try await value(of: connect)
        XCTAssertEqual(links.connected, ["RINGA"])
        let reader = Task { for await _ in transport.notifications() {} }
        driver.emit(.value([1]))
        driver.emit(.disconnected)
        await waitUntil("the link to count as gone") { links.connected.isEmpty }
        _ = try await value(of: reader)
    }

    // MARK: AppServices: one CredentialStore, one Uploader

    private func parts(_ w: W) -> AppServices.Parts {
        AppServices.Parts(
            files: w.files, directory: w.files.root, keychain: KeychainStore(backend: InMemoryKeychain()),
            accounts: InMemoryKeychain(), identities: FakeIdentityKeychain(), connections: FakeConnections(nil),
            cipher: AESCipher(), digest: CryptoKitDigest(), clock: w.clock, zone: TestZone(), ids: SystemIDSource(),
            notifier: SilentNotifier(), log: w.log, appInfo: (app: "1.0 (1)", os: "iOS 17.5", model: "iPhone15,2"),
            central: BLECentral(driver: FakeDriver()), runTime: { {} })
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
        let outbox = StateOutbox(state: services.state, files: w.files)
        let entry = try XCTUnwrap(outbox.uploadable(nowMs: 0).first)
        XCTAssertEqual(try outbox.batchBody(entry), [1, 2, 3])
        try w.files.remove(services.state.path(of: entry))
        XCTAssertNil(try outbox.batchBody(entry), "a missing file is nil, not an error")
    }
}
