// The screens' wiring to the process's one AppServices (WP6d): no CredentialStore or Uploader is made
// here. The wizard's flows run over the ring's one transport (`BLERingLinks.transport`), or the central's
// scanning transport before the ring has been seen; the background's `retryPending` is the wizard's
// (A23:28: the same one PairingFlow), and `.stopped(at: .syncWait)` calls the coordinator's rule-3 re-check
// (A28 §7.11). Platform independent: OuraRingApp makes one of these and launches it.
//
// Two engines of one ring (a14 G-4; PA ruling on 2a): a fresh pairing's R16 drains through an engine of its
// own, and once R12 has made the ring's entry the background makes another (`AppServices.engine`). Both
// use `services.gate` and `services.state`, and an engine keeps nothing of a ring between sessions, so they
// never run at once and end exactly as one engine does (WizardEngineTests: testTheTwoEnginesNeverRunAtOnce,
// testAlternatingEnginesEndAsOneEngineDoes).
//
// A fresh pairing's transport (PA ruling on 2b): the flow is kept for Retry, so its transport must not stay
// the raw scanning BLETransport once the scan has found the ring: that one is then the base of the
// background's LinkedTransport, and a connect on the raw base skips LinkedTransport's wait for a cleanup
// (the WP6d reviewer's R13 failure). `RoutedTransport` connects through the LinkedTransport from then on.
//
// A ring R5 refused (review item 5): no ring or wizard records it, so `WizardFlow.reusable` is false and the
// next run gets a new flow that scans again. Accepted limit (PA ruling): that scan may find the same wrong ring,
// which then stops at R5 again; keeping it out of the scan would need a BLEDriver change.

import Foundation
import RingCore

public final class AppScreens: @unchecked Sendable {
    public let services: AppServices
    public let prompt: OwnerPromptAdapter
    public let wizard: WizardModel
    public let status: StatusModel
    /// METRICS-1: the Ring tab's sensors, over the same state.
    public let sensors: SensorsModel
    public let server: ServerModel
    /// The Ring tab's "Send sync log" (its ⋯ menu).
    public let syncLog: SyncLogSender
    /// The Today tab, over the process's one dashboard.
    public let today: TodayScreen
    /// LIVE-1: the Ring tab's "Live heart rate" and "Motion" (its ⋯ menu).
    public let live: LiveModel
    /// GEST-1: "Record gestures", from the Motion screen.
    public let recorder: GestureRecorder
    /// HEALTH-1: the Ring tab's "Apple Health".
    public let health: HealthModel
    private let importer: BundleImporter
    private let holding: BundleHolding?
    /// Deletes a dashboard token kept for another connection than the one in force.
    private let deleteOldToken: @Sendable () -> Void

    /// `server`: the wizard's and the status screen's server in place of the one the credentials name (the
    /// debug build's scripted one, `ScriptedFakes`). `askPermissions` asks iOS for what the app needs besides
    /// Bluetooth (the notifications), at the wizard's P5 (m-D10). `keepScreenOn` turns auto-lock off and on as
    /// the wizard says (`WizardModel.keepsScreenOn`). `dashboard` is made from the same services. `openURL`: a
    /// gesture's Shortcut (GEST-3). `health`: HealthKit; nil shows no Apple Health card.
    public init(services: AppServices, dashboard: DashboardModel, pkcs12: PKCS12Importing, holding: BundleHolding?, cleaner: BundleFileCleaner,
                server scripted: ServerAPI? = nil, askPermissions: @escaping @Sendable () -> Void = {},
                keepScreenOn: @escaping @Sendable (Bool) -> Void = { _ in }, haptic: @escaping @Sendable () -> Void = {},
                openURL: @escaping @Sendable (URL) -> Void = { _ in }, health reader: HealthReading? = nil) {
        let parts = services.parts
        self.services = services
        self.holding = holding
        prompt = OwnerPromptAdapter(clock: parts.clock)
        let prompt = prompt
        wizard = WizardModel(prompt: prompt, state: services.state, clock: parts.clock, log: parts.log,
                             makeFlow: { serial in Self.flow(serial: serial, services: services, owner: prompt, server: scripted) },
                             recheckArming: { services.coordinator.recheckArming() },
                             readyPage: {
                                 parts.central.prepare()   // iOS asks for Bluetooth here, before the reset (ios-app-flow-3)
                                 askPermissions()
                             },
                             duringRun: { await parts.runTime({}) }, screenOn: keepScreenOn)
        let expiry = CertificateExpiry(), credentials = services.credentials
        let server = CurrentServerAPI(credentials: credentials, connections: parts.connections, expiry: expiry)
        let report: @Sendable () async -> ServerReport
        if let scripted {
            report = {
                expiry.set((try? credentials.current())?.certificateNotAfterMs)
                return (try? await scripted.status()).map { .status($0) } ?? .unreachable
            }
        } else {
            report = { await server.report() }
        }
        let uploader = services.uploader
        status = StatusModel(state: services.state, files: parts.files, clock: parts.clock, log: parts.log,
                             server: report,
                             extras: {
                                 StatusExtras(certificateProblem: uploader.certificateProblem, lastStop: uploader.lastStop,
                                              certificateNotAfterMs: expiry.notAfterMs,
                                              serverCertificateNotAfterMs: ServerCertificateExpiry.shared.notAfterMs,
                                              counters: services.coordinator.debugCounters)
                             },
                             wake: { _ = services.wake() }, clearHolds: { uploader.clearHolds() })
        sensors = SensorsModel(state: services.state, change: { sensor, on in await services.switchSensor(sensor, on: on) })
        let deleteOldToken: @Sendable () -> Void = {
            do { try dashboard.bundleChanged() } catch {
                parts.log.note("dashboard", "access: an old token could not be looked for or deleted")
            }
        }
        self.deleteOldToken = deleteOldToken
        let hosts = HostQuestion()
        importer = BundleImporter(pkcs12: pkcs12, confirmer: hosts, connections: parts.connections,
                                  credentials: services.credentials, uploads: services.state, cleaner: cleaner, log: parts.log,
                                  confirmed: deleteOldToken)
        self.server = ServerModel(importer: importer, holding: holding, hosts: hosts, imported: { await dashboard.refresh() })
        syncLog = SyncLogSender(file: parts.syncLog, credentials: credentials, connections: parts.connections, log: parts.log)
        today = TodayScreen(dashboard: dashboard, status: status, state: services.state, clock: parts.clock,
                            progress: services.progress)
        live = LiveModel(make: { services.liveStream() }, store: GestureStore(files: parts.files), onDetect: haptic, log: parts.log,
                         openURL: openURL, unlocked: { LiveCardFace.unlocked(dashboard.state) })
        let live = live
        recorder = GestureRecorder(live: live, files: parts.files,
                                   upload: GestureRecorder.uploading(credentials: credentials, connections: parts.connections, log: parts.log),
                                   onCue: haptic, keepScreenOn: keepScreenOn, log: parts.log)
        health = HealthModel(reader: reader, files: parts.files, clock: parts.clock, log: parts.log,
                             send: HealthModel.sending(credentials: credentials, connections: parts.connections, log: parts.log))
        services.setDrainEnded { _ in live.ringFreed() }   // LIVE-5 review F6
        let wizard = wizard
        services.setRetryPending { serial in await wizard.retryPending(serial: serial) }
    }

    /// A URL the app was opened with (OuraRingApp's onOpenURL). A file is a pairing bundle, for the Server screen: true.
    /// Anything else is GEST-3's return from Shortcuts, which any app or web page can open too: it only brought the app
    /// to the front, and changes nothing.
    public func open(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        server.receive(url)
        return true
    }

    /// At launch (OuraRingApp's init, before AppDelegate's `services.launch()`): completes or undoes an
    /// import a crash interrupted, deleting the held bundle once its import is complete; deletes a dashboard
    /// token an import left behind; then the R11 and R15 retries of every ring, which
    /// `PairingFlow.retryPending` asks for at launch too (the background runs them only after its sessions).
    /// Returns the retries' task.
    @discardableResult
    public func launch() -> Task<Void, Never> {
        do {
            try importer.finishInterruptedImport(bundleAt: holding?.waiting)
        } catch {
            services.parts.log.note("upload", "bundle: the interrupted import could not be finished at launch")
        }
        // At every launch: the import may have ended without it (a Keychain that refused, a crash).
        deleteOldToken()
        let serials = ((try? services.state.read())?.rings.keys).map { $0.sorted() } ?? []
        let wizard = wizard
        return Task { for serial in serials { await wizard.retryPending(serial: serial) } }
    }

    /// A flow for `serial` by Rule LINK (amendment 29 §5.10): over the ring's one transport for the wizard's
    /// recorded identifier, else the entry's unless the wizard scans; else the scanning one, after
    /// `releaseRing`. The first drain runs on the background's engine only when the flow's identifier is the
    /// entry's, else on one of the flow's own on its transport.
    static func flow(serial: String, services: AppServices, owner: OwnerPrompt, server: ServerAPI? = nil) -> WizardFlow {
        let parts = services.parts
        let state = try? services.state.read()
        let wizard = state?.wizard.flatMap { $0.serial == serial ? $0 : nil }
        let entryId = state?.rings[serial]?.peripheralId
        let known = wizard?.peripheralId ?? (wizard?.scan == true ? nil : entryId)
        let transport: RingTransport
        let ble: BLETransport
        if let known {
            let linked = services.links.transport(serial: serial, peripheralId: known)
            (transport, ble) = (linked, linked.base)
        } else {
            // A cleared identifier (R5's "no", Abandon, a take-over's scan): the old link would keep the scan
            // from adopting the same ring again (WP-P review).
            services.releaseRing(serial: serial)
            let scanning = parts.central.transport(peripheralId: nil, log: parts.log)
            (transport, ble) = (RoutedTransport(serial: serial, scanning: scanning, links: services.links, log: parts.log), scanning)
        }
        let drain = (known != nil && known == entryId ? services.engine(serial: serial) : nil) ?? DrainEngine(DrainDependencies(
            transport: transport, cipher: parts.cipher, digest: parts.digest, clock: parts.clock, zone: parts.zone,
            ids: parts.ids, state: services.state, keys: parts.keychain, sink: services.uploader,
            notifier: parts.notifier, log: parts.log, appInfo: parts.appInfo, gate: services.gate))
        let flow = PairingFlow(transport: transport, cipher: parts.cipher, digest: parts.digest, clock: parts.clock,
                               zone: parts.zone,
                               server: server ?? CurrentServerAPI(credentials: services.credentials, connections: parts.connections),
                               keys: parts.keychain, owner: owner, state: services.state, drain: drain,
                               notifier: parts.notifier, log: parts.log, gate: services.gate,
                               keyedProbeReply: parts.keyedProbeReply)
        // Kept for the next run only while its transport has reached no ring, or the one the state records
        // (item 7: the wizard's, else the entry's while it does not scan): a ring R5 refused (another serial)
        // is never recorded, and a new flow scans again. A flow that reached nothing while the wizard scans is
        // not kept, so that Retry releases the ring again (protocol:P4-3).
        let store = services.state
        var made = WizardFlow(flow: flow, peripheralId: { ble.peripheralId }, reusable: {
            let now = try? store.read()
            let w = now?.wizard.flatMap { $0.serial == serial ? $0 : nil }
            guard let reached = ble.peripheralId?.lowercased() else { return w?.scan != true }
            let recorded = w?.peripheralId ?? (w?.scan == true ? nil : now?.rings[serial]?.peripheralId)
            return recorded?.lowercased() == reached
        })
        made.transport = transport
        made.drain = drain
        return made
    }
}

/// A fresh pairing's transport: each `connect()` goes through the ring's LinkedTransport once the scan has
/// found the ring (whose base is then this same scanning transport), and through the scanning transport
/// before that. The transport that made the current connection also gets its `disconnect()`; writes and
/// notifications go to the base, as LinkedTransport sends them there too.
final class RoutedTransport: RingTransport, @unchecked Sendable {
    let scanning: BLETransport
    /// The ring's linked transport for an identifier.
    private let link: @Sendable (String) -> LinkedRing
    private let log: Log
    private let lock = NSLock()
    private var side: RingTransport

    convenience init(serial: String, scanning: BLETransport, links: BLERingLinks, log: Log) {
        self.init(scanning: scanning, log: log) { id in links.transport(serial: serial, peripheralId: id) }
    }

    /// `link` is `BLERingLinks.transport(serial:peripheralId:)` (tests: a transport that records its calls).
    init(scanning: BLETransport, log: Log, link: @escaping @Sendable (String) -> LinkedRing) {
        self.scanning = scanning
        self.link = link
        self.log = log
        side = scanning
    }

    /// The transport of the current (or last) connection.
    var current: RingTransport { lock.withLock { side } }

    func connect() async throws {
        let next = route()
        lock.withLock { side = next }
        try await next.connect()
    }

    private func route() -> RingTransport {
        guard let id = scanning.peripheralId else { return scanning }
        let linked = link(id)
        if linked.base === scanning { return linked }
        log.note("ble", "wizard: the ring's link has another transport; connecting directly")
        return scanning
    }

    func disconnect() async { await current.disconnect() }
    func write(_ bytes: [UInt8]) async throws { try await scanning.write(bytes) }
    func notifications() -> AsyncStream<[UInt8]> { scanning.notifications() }
    var lastAttErrorWasInsufficientSecurity: Bool { scanning.lastAttErrorWasInsufficientSecurity }
}

/// Which parts the app runs on (review item 12): the live ones, unless a debug build was started with
/// `-scriptedFakes` (ScriptedParts.swift). A release build has no other case, and ignores the argument.
enum AppPartsChoice: Equatable {
    case live
    #if DEBUG
    case scripted
    #endif

    static func from(_ arguments: [String]) -> AppPartsChoice {
        #if DEBUG
        if arguments.contains(ScriptedFakes.argument) { return .scripted }
        #endif
        return .live
    }
}

/// A ring's transport over a base BLETransport: `LinkedTransport` (tests: one that records its calls).
protocol LinkedRing: RingTransport {
    var base: BLETransport { get }
}

extension LinkedTransport: LinkedRing {}

/// The expiry of the credentials in force, read with them by each status refresh (the screen shown or
/// pulled, so after an import too): drawing the lines every 30 s reads no Keychain on the main thread.
final class CertificateExpiry: @unchecked Sendable {
    private let lock = NSLock()
    private var ms: UInt64?
    var notAfterMs: UInt64? { lock.withLock { ms } }
    func set(_ value: UInt64?) { lock.withLock { ms = value } }
}

/// RingCore's `ServerAPI` with the credentials in force at each call. With none, a call fails as one
/// with no answer (R11 and R15 retry later) whose code is `ServerError.noServer`, so that the wizard says so.
struct CurrentServerAPI: ServerAPI {
    let credentials: CredentialStore
    let connections: ConnectionFactory
    var expiry: CertificateExpiry?

    private func client() throws -> ServerClient {
        let noAnswer = ServerError(status: nil, code: nil, retryAfter: nil)
        let current: ServerCredentials?
        do { current = try credentials.current() } catch { throw noAnswer }
        guard let current else { throw ServerError(status: nil, code: ServerError.noServer, retryAfter: nil) }
        guard let client = current.client(connections: connections) else { throw noAnswer }
        return client
    }

    /// `GET status` for the status screen, with the reason when it fails; a Keychain that cannot be read now,
    /// or credentials that cannot be used, count as unreachable.
    func report() async -> ServerReport {
        let current: ServerCredentials?
        do { current = try credentials.current() } catch { return .unreachable }
        expiry?.set(current?.certificateNotAfterMs)
        guard let current else { return .none }
        guard let client = current.client(connections: connections) else { return .unreachable }
        switch await client.statusCall() {
        case .ok(let status): return .status(status)
        case .refused(let error): return .refused(error)
        case .noAnswer(let failure): return .noAnswer(failure)
        }
    }

    func status() async throws -> ServerStatus { try await client().status() }
    func ring(serial: String) async throws -> RingInfo? { try await client().ring(serial: serial) }
    func escrowKey(serial: String, keyHex: String) async throws { try await client().escrowKey(serial: serial, keyHex: keyHex) }
    func markKeyVerified(serial: String, keySha256: String, offlineCopyConfirmed: Bool, checkOnly: Bool) async throws {
        try await client().markKeyVerified(serial: serial, keySha256: keySha256, offlineCopyConfirmed: offlineCopyConfirmed,
                                           checkOnly: checkOnly)
    }
    func register(serial: String, hardwareId: String?, firmware: String?, bootloader: String?, api: String?,
                  tz: String, utcOffsetSeconds: Int, startHintMs: UInt64?, cleanBeforeMs: UInt64?, phoneNowMs: UInt64) async throws -> RingInfo {
        try await client().register(serial: serial, hardwareId: hardwareId, firmware: firmware, bootloader: bootloader,
                                    api: api, tz: tz, utcOffsetSeconds: utcOffsetSeconds, startHintMs: startHintMs,
                                    cleanBeforeMs: cleanBeforeMs, phoneNowMs: phoneNowMs)
    }
}
