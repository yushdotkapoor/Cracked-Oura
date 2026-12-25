// The screens' wiring to AppServices (WP6c brief, app wiring): the background's retry is the wizard's flow,
// a run stopped at the sync wait re-checks the real coordinator's arming once (A28 §7.11), launch finishes
// an interrupted import with the held bundle and runs the pending retries, and nothing here makes a second
// CredentialStore or Uploader.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

/// The scrubbed lines, into a recorded log.
private struct LoggedSink: LogSink {
    let log: Log
    func write(category: String, message: String) { log.note(category, message) }
}

final class UIAppScreensTests: XCTestCase {
    static let start: UInt64 = 1_800_000_000_000
    let serial = "RINGB"

    final class World: @unchecked Sendable {
        let root = NSTemporaryDirectory() + "ouraring-screens-" + UUID().uuidString.lowercased()
        let files: DarwinFileStore
        let clock = SteppedClock(UIAppScreensTests.start)
        let log = RecordingLog()
        let driver = FakeDriver()
        let keychain: KeychainStore
        let services: AppServices
        let screens: AppScreens
        let tokens: OwnedTokens
        /// The app's notification permission requests (`askPermissions`).
        let permissionAsks = Counter()

        /// `backend` and `transport`: a Keychain and a server for a real import (default: none needed). `server`:
        /// the wizard's server in place of the credentials' (AppScreens' `server`). `keyedProbeReply`: the
        /// wizard's, in place of Parts' default (the shipped value). `keepsSyncLog`: the log also goes to the file
        /// the owner can send, as in the app.
        init(holding: BundleHolding? = nil, backend: FailingKeychain? = nil, transport: ScriptedTransport? = nil,
             server: ServerAPI? = nil, keyedProbeReply: KeyedProbeReply? = nil,
             pkcs12: FakePKCS12 = FakePKCS12(passphrase: "unused", identity: FakeIdentity(certificateDER: [0x30])),
             dashboardToken: DashboardToken? = nil, keepsSyncLog: Bool = false, openURL: @escaping @Sendable (URL) -> Void = { _ in },
             health: HealthReading? = nil,
             runTime: @escaping @Sendable (_ onExpiry: @escaping @Sendable () -> Void) async -> @Sendable () async -> Void = { _ in {} }) throws {
            PairingFlow.processEnded()
            files = try DarwinFileStore(root: root + "/Ring")
            keychain = KeychainStore(backend: backend ?? InMemoryKeychain())
            let accounts: KeychainAccountListing = backend ?? InMemoryKeychain()
            var parts = AppServices.Parts(
                files: files, directory: files.root, keychain: keychain, accounts: accounts,
                identities: FakeIdentityKeychain(), connections: FakeConnections(transport), cipher: AESCipher(),
                digest: CryptoKitDigest(), clock: clock, zone: TestZone(), ids: SystemIDSource(),
                notifier: SilentNotifier(), log: log, appInfo: (app: "1.0 (1)", os: "iOS 17.5", model: "iPhone15,2"),
                central: BLECentral(driver: driver), runTime: runTime)
            if let keyedProbeReply { parts.keyedProbeReply = keyedProbeReply }
            if keepsSyncLog {
                let file = SyncLogFile(files: files, clock: clock)
                parts.syncLog = file
                parts.log = SystemLog(sink: BothLogSinks(LoggedSink(log: log), file))
            }
            services = AppServices(parts)
            tokens = OwnedTokens(dashboardToken)
            screens = AppScreens(services: services, dashboard: DashboardModel(services: services, tokens: tokens), pkcs12: pkcs12, holding: holding, cleaner: BundleFileCleaner(inboxDirectories: []),
                                 server: server, askPermissions: { [permissionAsks] in permissionAsks.add() }, openURL: openURL, health: health)
        }

        deinit { try? FileManager.default.removeItem(atPath: root) }

        /// A paired ring, due now, whose key the server has not yet confirmed.
        func addRing(_ serial: String, peripheralId: String) throws {
            try keychain.store(key: Array(0 ..< 16), serial: serial)
            try services.state.update { state in
                state.rings[serial] = RingState(
                    peripheralId: peripheralId, hardwareId: nil, firmware: nil, bootloader: nil, api: nil, cursorMs: 0,
                    marker: nil, fetchBackMs: 0, ffAtTop: false, clockRecordKnown: false, ownClockMissed: false,
                    replaying: false, unreachableSuspected: false, lastEvidenceMs: 0, lastNewDataMs: 0, lastDrainMs: 0,
                    nextAttemptMs: 0, retryStep: 0, damagedStreak: 0, authFailStreak: 0,
                    registrationPending: false, verificationPending: true)
            }
        }

        var retries: Int { log.lines.filter { $0.hasPrefix("[pairing] verification still pending") }.count }
    }

    /// The background's `retryPending` after a session (not skipped) is the wizard's flow's: R11's retry runs.
    func testTheBackgroundsRetryIsTheWizardsFlow() async throws {
        let w = try World()
        try w.addRing(serial, peripheralId: BackgroundLinksTests.ringB)
        w.services.coordinator.didConnect(serial: serial)
        await waitUntil("the session connects") { w.driver.starts.count == 1 }
        w.driver.emit(.failed(.bluetoothUnavailable))
        await waitUntil("the retry ran after the session") { w.retries == 1 }
        await w.services.coordinator.idle()
        XCTAssertEqual(w.services.coordinator.debugCounters.sessionsFailed, 1)
        XCTAssertEqual(w.retries, 1)
        XCTAssertEqual(w.screens.wizard.runsStarted, 0, "a retry is not a run")
    }

    /// ios-app-flow-3, m-D10: P5's page makes the Bluetooth central (iOS asks for Bluetooth then, before the
    /// reset) and asks for the notification permission; an earlier page does neither.
    func testP5PreparesTheCentralAndAsksForTheNotificationPermission() async throws {
        let w = try World()
        await w.screens.prompt.show(step: .p4, message: "")
        XCTAssertEqual(w.driver.prepares, 0)
        XCTAssertEqual(w.permissionAsks.value, 0)
        let p5 = Task { await w.screens.prompt.show(step: .p5, message: "") }   // P5 waits for the owner
        await waitUntil("P5 is up") { w.screens.prompt.lastShown?.step == .p5 }
        XCTAssertEqual(w.driver.prepares, 1)
        XCTAssertEqual(w.permissionAsks.value, 1)
        p5.cancel()
        await p5.value
    }

    /// A28 §7.11 through the real coordinator: leaving the waiting page re-checks the arming once, which
    /// arms the due ring the wait held back.
    func testLeavingTheSyncWaitRechecksTheCoordinatorsArming() async throws {
        let w = try World()
        try w.addRing(serial, peripheralId: BackgroundLinksTests.ringB)
        XCTAssertEqual(w.services.gate.beginSession(serial: "OTHER", fromPairing: false), .started)
        let run = Task { await w.screens.wizard.start(serial: "RING0001") }
        await waitUntil("the wizard waits for the gate") { w.services.gate.pairingWaits }
        XCTAssertEqual(w.services.coordinator.debugCounters.armed, 0)
        w.screens.wizard.leave()
        await run.value
        XCTAssertEqual(w.screens.wizard.page.kind, .stopped)
        XCTAssertEqual(w.screens.wizard.page.step, .syncWait)
        XCTAssertEqual(w.services.coordinator.debugCounters.armed, 1, "the re-check armed the due ring")
        await waitUntil("the armed connect starts") { !w.driver.starts.isEmpty }   // arm's connect runs in its Task
        XCTAssertEqual(w.driver.starts.map(\.peripheralId), [BackgroundLinksTests.ringB])
        w.services.gate.endSession(serial: "OTHER")
        w.services.links.cancel(serial: serial)
    }

    #if DEBUG   // UIServer and WizardWorld's owner are the debug build's scripted fakes
    /// WP-P B through the app's wiring: with Parts as AppDelegate builds them, but `.unknown` (a build before
    /// J3's `.refused`), and AppScreens' flow, a fresh serial passes P1-P5 (phone and server) and stops before
    /// R1, with no Bluetooth connect and no write.
    func testAKeyedProbeReplyOtherThanRefusedStopsAFreshWizardBeforeTheReset() async throws {
        XCTAssertEqual(try World().services.parts.keyedProbeReply, KEYED_PROBE_REPLY, "Parts carry the shipped value")
        let fresh = "RING0009"
        let server = UIServer(clock: SystemClock())
        server.rings[fresh] = RingInfo(serial: fresh, state: "authorised", cutoverUtcMs: nil, resumeCursorMs: 0, recordsTotal: 0,
                                       keyEscrowed: false, keyFingerprint: nil, keyVerified: false, confirmedCopies: 0)
        server.backupLastOkMs = UIAppScreensTests.start
        let w = try World(server: server, keyedProbeReply: .unknown)
        XCTAssertEqual(w.services.parts.keyedProbeReply, .unknown)
        let model = w.screens.wizard
        let run = Task { await model.start(serial: fresh) }
        var groups: [String] = [], answered: Int?
        while true {
            let last = answered
            await waitUntil("a new question or the run's end") {
                // The wizard may look at the gate again after `gateLookMs`, on this clock.
                if w.clock.sleeping > 0 { w.clock.set(w.clock.nowMs() + PairingFlow.gateLookMs) }
                let page = model.page
                return page.kind == .question ? page.questionId != last : [.stopped, .latched, .finished].contains(page.kind)
            }
            let page = model.page
            guard page.kind == .question, let step = page.step, [.p1, .p2, .p3, .p4, .p5].contains(step) else { break }
            if case .keyGroups(let shown) = page.entry { groups = shown }
            let (action, text) = WizardWorld.defaultAnswer(page, groups: groups) ?? (.yes, "")
            answered = page.questionId
            await model.perform(try XCTUnwrap(page.button(action)), text: text)
        }
        run.cancel()
        await run.value
        XCTAssertEqual(model.page.kind, .stopped)
        XCTAssertEqual(model.page.step, .r1)
        XCTAssertEqual(model.page.text, PairingFlow.keyedProbeNotRefusedText)
        XCTAssertEqual(w.driver.prepares, 1, "P5's page was up")
        XCTAssertEqual(w.driver.starts.count, 0, "no connect")
        XCTAssertEqual(w.driver.writes.count, 0, "no write")
    }
    #endif

    /// The launch finishes an interrupted import with the held bundle; with none interrupted the bundle stays.
    /// A real interrupted import's completion deletes the bundle it holds (review item 13, M21).
    func testLaunchFinishesTheInterruptedImportWithTheHeldBundle() async throws {
        let folder = NSTemporaryDirectory() + "ouraring-holding-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let holding = BundleHolding(directory: URL(fileURLWithPath: folder, isDirectory: true), backup: FakeBackupExclusion())
        let w = try World(holding: holding)
        // While an import runs, the launch's finish throws `importRunning`: proof the launch calls it.
        XCTAssertTrue(w.services.credentials.beginImport())
        w.screens.launch()
        w.services.credentials.endImport()
        XCTAssertEqual(w.log.lines.filter { $0 == "[upload] bundle: the interrupted import could not be finished at launch" }.count, 1)
        // With none interrupted, a held bundle stays for its passphrase.
        let received = URL(fileURLWithPath: NSTemporaryDirectory() + "ouraring-received-" + UUID().uuidString.lowercased() + ".ouraring")
        try Data("{}".utf8).write(to: received)
        defer { try? FileManager.default.removeItem(at: received) }
        w.screens.server.receive(received)
        XCTAssertTrue(w.screens.server.bundleWaiting)
        w.screens.launch()
        XCTAssertTrue(w.screens.server.bundleWaiting)
        try await launchCompletesARealInterruptedImportAndDeletesItsHeldBundle()
    }

    /// The launch runs the pending retries of every ring, not only the first (review item 13, M23).
    func testLaunchRunsThePendingRetries() async throws {
        let w = try World()
        try w.addRing(serial, peripheralId: BackgroundLinksTests.ringB)
        try w.addRing("RINGC", peripheralId: BackgroundLinksTests.ringA)
        try w.addRing("RINGD", peripheralId: "9a3c1e7f-2b4d-4c6e-8f10-a1b2c3d4e5f6")
        await w.screens.launch().value
        XCTAssertEqual(w.retries, 3)
    }

    /// The flow's transport: the ring's one LinkedTransport when its identifier is known, the scanning one
    /// before; the identifier the wizard records is the transport's.
    func testTheFlowRunsOverTheRingsOneTransport() throws {
        let w = try World()
        try w.addRing(serial, peripheralId: BackgroundLinksTests.ringB)
        let known = AppScreens.flow(serial: serial, services: w.services, owner: w.screens.prompt)
        XCTAssertEqual(known.peripheralId(), BackgroundLinksTests.ringB)
        let fresh = AppScreens.flow(serial: "RING0001", services: w.services, owner: w.screens.prompt)
        XCTAssertNil(fresh.peripheralId(), "not seen yet: the scanning transport")
        try w.services.state.update { state in
            state.wizard = WizardState(serial: "RING0001", part: "pair", keySha256: nil, escrowConfirmed: false,
                                       offlineCopyConfirmed: false, ownerResetConfirmed: false,
                                       peripheralId: BackgroundLinksTests.ringA, hardwareId: nil, firmware: nil,
                                       bootloader: nil, api: nil, promptSeen: false, probeClass: nil, bondProven: false,
                                       resetEvidence: nil, installState: .none, installAttempts: 0,
                                       installAckInferred: false, authOk: false, verifiedReported: false,
                                       reconnectOk: false, bundlingApproved: false)
        }
        let recorded = AppScreens.flow(serial: "RING0001", services: w.services, owner: w.screens.prompt)
        XCTAssertEqual(recorded.peripheralId(), BackgroundLinksTests.ringA, "the wizard's record")
    }

    /// WP-P review, fix 1: R5's "no" clears the wizard's identifier. The next flow scans, and when the scan
    /// finds the same ring its transport becomes the ring's (before: `ringHasTransport` on every Retry, as the
    /// earlier flow's idle link kept the old transport). Amendment 29 §5.10: a pending connect is cancelled too.
    func testAfterTheIdentifierIsClearedTheScanFindsTheSameRingAgain() async throws {
        let w = try World()
        let ring = BackgroundLinksTests.ringA
        func record(_ id: String?) throws {
            try w.services.state.update { state in
                state.wizard = WizardState(serial: "RING0001", part: "reset", keySha256: nil, escrowConfirmed: true,
                                           offlineCopyConfirmed: true, ownerResetConfirmed: true, peripheralId: id,
                                           hardwareId: nil, firmware: nil, bootloader: nil, api: nil, promptSeen: false,
                                           probeClass: nil, bondProven: false, resetEvidence: nil, installState: .none,
                                           installAttempts: 0, installAckInferred: false, authOk: false,
                                           verifiedReported: false, reconnectOk: false, bundlingApproved: false)
            }
        }
        try record(ring)
        var first: WizardFlow? = AppScreens.flow(serial: "RING0001", services: w.services, owner: w.screens.prompt)
        XCTAssertEqual(first?.peripheralId(), ring, "over the ring's link")
        try record(nil)   // R5's "no" (ios-protocol-safety-4)
        first = nil
        let fresh = AppScreens.flow(serial: "RING0001", services: w.services, owner: w.screens.prompt)
        let transport = try XCTUnwrap(fresh.transport)
        let connect = Task { try await transport.connect() }
        await waitUntil("the scan starts") { w.driver.starts.count == 1 }
        XCTAssertNil(w.driver.starts.first?.peripheralId, "a scan")
        w.driver.emit(.ready(peripheralId: ring))
        try await connect.value
        XCTAssertEqual(fresh.peripheralId(), ring)
        XCTAssertTrue(w.services.links.transport(serial: "RING0001", peripheralId: ring).base === (transport as? RoutedTransport)?.scanning,
                      "one transport for the ring")
        await transport.disconnect()

        // Amendment 29 §5.10 item 3: a flow with no identifier releases the ring first, so its scan can adopt the
        // ring: `releaseRing` cancels a pending connect (before: `dropIdle` alone kept it).
        w.services.links.arm(serial: "RING0002", peripheralId: BackgroundLinksTests.ringB, afterMs: 0)
        XCTAssertEqual(w.services.links.pending, ["RING0002"])
        _ = AppScreens.flow(serial: "RING0002", services: w.services, owner: w.screens.prompt)
        XCTAssertEqual(w.services.links.pending, [])
    }

    /// With no credentials, a server call fails as one with no answer; the status screen says so.
    func testNoCredentialsIsNoAnswerAndNoServer() async throws {
        let w = try World()
        let api = CurrentServerAPI(credentials: w.services.credentials, connections: FakeConnections(nil))
        do {
            _ = try await api.status()
            XCTFail("no credentials")
        } catch let error as ServerError {
            XCTAssertNil(error.status)
            XCTAssertEqual(error.code, ServerError.noServer, "the wizard says no server is set up (ios-app-flow-10)")
        }
        let report = await api.report()
        XCTAssertEqual(report, ServerReport.none)
    }

    /// M4: the status screen's `GET status` keeps why it failed: no answer with its reason (a TLS failure is
    /// how nginx refuses a certificate), or the answer that was not the status object (a redirect, a page).
    func testTheReportKeepsWhyTheStatusFailed() async throws {
        let backend = InMemoryKeychain(), transport = ScriptedTransport()
        let credentials = CredentialStore(keychain: KeychainStore(backend: backend), accounts: backend,
                                          identities: FakeIdentityKeychain(), ids: SequenceIDs(), digest: CryptoKitDigest())
        let generation = try credentials.install(
            try PairingBundleParser.parse(BundleParts().bytes),
            identity: FakeIdentity(certificateDER: madeUpCertificate(notAfter: "300101000000Z", seed: 1)), certificateNotAfterMs: nil)
        XCTAssertEqual(try credentials.confirmCandidate(generation: generation), .complete)
        let api = CurrentServerAPI(credentials: credentials, connections: FakeConnections(transport))
        transport.then(.failure(.tls))
        transport.then(plain(302, "<html>moved</html>", headers: ["Location": "https://elsewhere.example.test/"]))
        transport.then(plain(200, "<html>Welcome to nginx!</html>"))
        transport.then(json(200, "{\"contract\": 1, \"role\": \"live\", \"server_time_ms\": 5, \"rings\": [], "
            + "\"backup\": {\"last_ok_at_ms\": null}}"))
        let first = await api.report(), second = await api.report(), third = await api.report(), fourth = await api.report()
        XCTAssertEqual(first, .noAnswer(.tls))
        XCTAssertEqual(second, .refused(ServerError(status: 302, code: nil, retryAfter: nil)))
        XCTAssertEqual(third, .refused(ServerError(status: 200, code: ServerClient.badResponse, retryAfter: nil)))
        XCTAssertEqual(fourth, .status(ServerStatus(role: "live", serverTimeMs: 5, rings: [], backupLastOkMs: nil)))
    }

    /// PKG-7: the wizard's register call hands the clean time and the phone's clock on to the server.
    func testRegisterSendsTheCleanTime() async throws {
        let backend = InMemoryKeychain(), transport = ScriptedTransport()
        let credentials = CredentialStore(keychain: KeychainStore(backend: backend), accounts: backend,
                                          identities: FakeIdentityKeychain(), ids: SequenceIDs(), digest: CryptoKitDigest())
        let generation = try credentials.install(
            try PairingBundleParser.parse(BundleParts().bytes),
            identity: FakeIdentity(certificateDER: madeUpCertificate(notAfter: "300101000000Z", seed: 1)), certificateNotAfterMs: nil)
        XCTAssertEqual(try credentials.confirmCandidate(generation: generation), .complete)
        let api = CurrentServerAPI(credentials: credentials, connections: FakeConnections(transport))
        transport.then(json(200, ServerClientTests.ringObject))
        _ = try await api.register(serial: "SYNTHETIC0001", hardwareId: nil, firmware: nil, bootloader: nil, api: nil, tz: "UTC",
                                   utcOffsetSeconds: 0, startHintMs: nil, cleanBeforeMs: 1_800_000_000_000,
                                   phoneNowMs: 1_800_000_060_000)
        let body = try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(transport.requests.first?.body))) as? [String: Any]
        XCTAssertEqual((body?["clean_before_ms"] as? NSNumber)?.uint64Value, 1_800_000_000_000)
        XCTAssertEqual((body?["phone_now_ms"] as? NSNumber)?.uint64Value, 1_800_000_060_000)
    }

    /// The certificate's expiry is read with the credentials by each status refresh and kept, so drawing the
    /// lines reads no Keychain; a refresh with no credentials forgets it.
    func testTheStatusRefreshKeepsTheCertificatesExpiry() async throws {
        let backend = InMemoryKeychain(), transport = ScriptedTransport()
        let credentials = CredentialStore(keychain: KeychainStore(backend: backend), accounts: backend,
                                          identities: FakeIdentityKeychain(), ids: SequenceIDs(), digest: CryptoKitDigest())
        let expiry = CertificateExpiry()
        let api = CurrentServerAPI(credentials: credentials, connections: FakeConnections(transport), expiry: expiry)
        expiry.set(1)
        _ = await api.report()
        XCTAssertNil(expiry.notAfterMs, "no server")
        let generation = try credentials.install(
            try PairingBundleParser.parse(BundleParts().bytes),
            identity: FakeIdentity(certificateDER: madeUpCertificate(notAfter: "300101000000Z", seed: 1)),
            certificateNotAfterMs: 1_893_456_000_000)
        XCTAssertEqual(try credentials.confirmCandidate(generation: generation), .complete)
        XCTAssertNil(expiry.notAfterMs, "not read until the next refresh")
        transport.then(.failure(.tls))
        _ = await api.report()
        XCTAssertEqual(expiry.notAfterMs, 1_893_456_000_000)
    }

    /// The status screen reads the facts held in memory from the process's one uploader, credentials and
    /// background (M4, design-app-7): here the background's debug counters.
    func testTheStatusScreenShowsTheBackgroundsCounters() throws {
        let w = try World()
        let line = try XCTUnwrap(w.screens.status.lines.first { $0.text.hasPrefix("Background since launch:") })
        XCTAssertEqual(line.text, "Background since launch: 0 connects armed, 0 connections, 0 failed connects; sessions 0 ok, 0 skipped, 0 failed. Now: 0 pending, 0 connected, 0 running.")
    }

    // MARK: Review item 13: M21 and M22

    /// M21: a real import interrupted after it recorded its decision keeps its bundle in the holding folder;
    /// the launch completes it and deletes that held bundle (it is handed `holding.waiting`).
    private func launchCompletesARealInterruptedImportAndDeletesItsHeldBundle() async throws {
        let folder = NSTemporaryDirectory() + "ouraring-holding-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let holding = BundleHolding(directory: URL(fileURLWithPath: folder, isDirectory: true), backup: FakeBackupExclusion())
        let backend = FailingKeychain(), transport = ScriptedTransport()
        let identity = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: 9))
        let w = try World(holding: holding, backend: backend, transport: transport,
                          pkcs12: FakePKCS12(passphrase: "correct horse", identity: identity))
        let received = URL(fileURLWithPath: NSTemporaryDirectory() + "ouraring-received-" + UUID().uuidString.lowercased() + ".ouraring")
        try Data(BundleParts().bytes).write(to: received)
        defer { try? FileManager.default.removeItem(at: received) }
        w.screens.server.receive(received)
        XCTAssertTrue(w.screens.server.bundleWaiting)
        let status = "{\"contract\": 1, \"role\": \"live\", \"server_time_ms\": 5, \"rings\": [], \"backup\": {\"last_ok_at_ms\": null}}"
        transport.then(json(200, status))
        transport.then(json(200, status))
        // Every Keychain change after the decision fails, as a crash right after it would.
        let decided = Flag()
        backend.failWhen = { operation, service, account in
            if decided.isSet { return true }
            if operation == "update", service == "server-config", account == "pending" { decided.set() }
            return false
        }
        let imported = Task { await w.screens.server.importBundle(passphrase: "correct horse") }
        await waitUntil("the host question") { w.screens.server.hosts.host != nil }
        XCTAssertTrue(w.screens.server.hosts.answer(true))
        await imported.value
        backend.failWhen = nil
        XCTAssertTrue(decided.isSet)
        XCTAssertEqual(w.screens.server.message, ServerModel.text(.importedNotFinished(host: "ring.example.test:27443")))
        XCTAssertTrue(w.screens.server.bundleWaiting, "kept until the swap completes")

        w.screens.launch()
        XCTAssertFalse(w.screens.server.bundleWaiting, "the launch deleted the held bundle")
        XCTAssertTrue(w.log.lines.contains("[upload] interrupted import completed; bundle removed"), "\(w.log.lines)")
    }

    /// M22: a fresh pairing's R16 engine, made by the production factory (`AppScreens.flow`, no ring entry
    /// yet), uses the services' one SessionGate.
    func testAFreshPairingsR16EngineSharesTheServicesGate() throws {
        let w = try World()
        XCTAssertNil(w.services.engine(serial: "RING0001"), "no ring entry: the factory makes the engine")
        let made = AppScreens.flow(serial: "RING0001", services: w.services, owner: w.screens.prompt)
        let drain = try XCTUnwrap(Mirror(reflecting: made.flow).children.first { $0.label == "drain" }?.value as? DrainEngine)
        XCTAssertTrue(drain.deps.gate === w.services.gate)
        XCTAssertTrue(drain.deps.state === w.services.state)
    }
}
