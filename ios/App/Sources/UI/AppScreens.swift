// The screens' wiring to the process's one AppServices (WP6d): no CredentialStore or Uploader is made
// here. The wizard's flows run over the ring's one transport (`BLERingLinks.transport`), or the central's
// scanning transport before the ring has been seen; the background's `retryPending` is the wizard's
// (A23:28: the same one PairingFlow), and `.stopped(at: .syncWait)` calls the coordinator's rule-3 re-check
// (A28 §7.11). Platform independent: OuraRingApp makes one of these and launches it.

import Foundation
import RingCore

public final class AppScreens: @unchecked Sendable {
    public let services: AppServices
    public let prompt: OwnerPromptAdapter
    public let wizard: WizardModel
    public let status: StatusModel
    public let server: ServerModel
    private let importer: BundleImporter
    private let holding: BundleHolding?

    public init(services: AppServices, pkcs12: PKCS12Importing, holding: BundleHolding?, cleaner: BundleFileCleaner) {
        let parts = services.parts
        self.services = services
        self.holding = holding
        prompt = OwnerPromptAdapter(clock: parts.clock)
        let prompt = prompt
        wizard = WizardModel(prompt: prompt, state: services.state, clock: parts.clock, log: parts.log,
                             makeFlow: { serial in Self.flow(serial: serial, services: services, owner: prompt) },
                             recheckArming: { services.coordinator.recheckArming() })
        let server = CurrentServerAPI(credentials: services.credentials, connections: parts.connections)
        status = StatusModel(state: services.state, files: parts.files, clock: parts.clock, log: parts.log,
                             server: { await server.report() }, wake: { _ = services.wake() })
        let hosts = HostQuestion()
        importer = BundleImporter(pkcs12: pkcs12, confirmer: hosts, connections: parts.connections,
                                  credentials: services.credentials, uploads: services.state, cleaner: cleaner, log: parts.log)
        self.server = ServerModel(importer: importer, holding: holding, hosts: hosts)
        let wizard = wizard
        services.setRetryPending { serial in await wizard.retryPending(serial: serial) }
    }

    /// At launch (OuraRingApp's init, before AppDelegate's `services.launch()`): completes or undoes an
    /// import a crash interrupted, deleting the held bundle once its import is complete; then the R11 and
    /// R15 retries of every ring, which `PairingFlow.retryPending` asks for at launch too (the background
    /// runs them only after its sessions). Returns the retries' task.
    @discardableResult
    public func launch() -> Task<Void, Never> {
        do {
            try importer.finishInterruptedImport(bundleAt: holding?.waiting)
        } catch {
            services.parts.log.note("upload", "bundle: the interrupted import could not be finished at launch")
        }
        let serials = ((try? services.state.read())?.rings.keys).map { $0.sorted() } ?? []
        let wizard = wizard
        return Task { for serial in serials { await wizard.retryPending(serial: serial) } }
    }

    /// A flow for `serial` over the ring's one transport when its identifier is known (the ring's entry, or
    /// the wizard's record), else the scanning one; R16 drains through the background's engine when the ring
    /// has an entry, else through one of its own on the flow's transport.
    static func flow(serial: String, services: AppServices, owner: OwnerPrompt) -> WizardFlow {
        let parts = services.parts
        let state = try? services.state.read()
        let known = state?.rings[serial]?.peripheralId ?? state?.wizard.flatMap { $0.serial == serial ? $0.peripheralId : nil }
        let transport: RingTransport
        let ble: BLETransport
        if let known {
            let linked = services.links.transport(serial: serial, peripheralId: known)
            (transport, ble) = (linked, linked.base)
        } else {
            let scanning = parts.central.transport(peripheralId: nil, log: parts.log)
            (transport, ble) = (scanning, scanning)
        }
        let drain = services.engine(serial: serial) ?? DrainEngine(DrainDependencies(
            transport: transport, cipher: parts.cipher, digest: parts.digest, clock: parts.clock, zone: parts.zone,
            ids: parts.ids, state: services.state, keys: parts.keychain, sink: services.uploader,
            notifier: parts.notifier, log: parts.log, appInfo: parts.appInfo, gate: services.gate))
        let flow = PairingFlow(transport: transport, cipher: parts.cipher, digest: parts.digest, clock: parts.clock,
                               zone: parts.zone,
                               server: CurrentServerAPI(credentials: services.credentials, connections: parts.connections),
                               keys: parts.keychain, owner: owner, state: services.state, drain: drain,
                               notifier: parts.notifier, log: parts.log, gate: services.gate)
        return WizardFlow(flow: flow, peripheralId: { ble.peripheralId })
    }
}

/// RingCore's `ServerAPI` with the credentials in force at each call. With none, a call fails as one
/// with no answer (R11 and R15 retry later).
struct CurrentServerAPI: ServerAPI {
    let credentials: CredentialStore
    let connections: ConnectionFactory

    private func client() throws -> ServerClient {
        guard let current = try? credentials.current(), let client = current.client(connections: connections)
        else { throw ServerError(status: nil, code: nil, retryAfter: nil) }
        return client
    }

    /// `GET status` for the status screen; a Keychain that cannot be read now counts as no answer.
    func report() async -> ServerReport {
        do {
            guard try credentials.current() != nil else { return .none }
            return .status(try await status())
        } catch {
            return .unreachable
        }
    }

    func status() async throws -> ServerStatus { try await client().status() }
    func ring(serial: String) async throws -> RingInfo? { try await client().ring(serial: serial) }
    func escrowKey(serial: String, keyHex: String) async throws { try await client().escrowKey(serial: serial, keyHex: keyHex) }
    func markKeyVerified(serial: String, keySha256: String, offlineCopyConfirmed: Bool) async throws {
        try await client().markKeyVerified(serial: serial, keySha256: keySha256, offlineCopyConfirmed: offlineCopyConfirmed)
    }
    func register(serial: String, hardwareId: String?, firmware: String?, bootloader: String?, api: String?,
                  tz: String, utcOffsetSeconds: Int) async throws -> RingInfo {
        try await client().register(serial: serial, hardwareId: hardwareId, firmware: firmware, bootloader: bootloader,
                                    api: api, tz: tz, utcOffsetSeconds: utcOffsetSeconds)
    }
}
