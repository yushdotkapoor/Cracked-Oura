// The parts a debug build runs on when it is started with `-scriptedFakes` (review item 12; ios/project.yml's
// "OuraRing (scripted fakes)" scheme): the app as it is, with the scripted ring and server of
// ScriptedRing.swift. OuraRingApp picks them by `AppPartsChoice` (AppScreens.swift).
//
// They never touch the Keychain (the ring keys and the server credentials are kept in memory), the app's
// state directory (state, outbox and the held bundle go to a new temporary directory), Bluetooth (the
// central's driver is `ScriptedRingDriver`, which plays the scripted ring) or the network (the wizard's and
// the status screen's server is the scripted one, and the connection factory makes no connection).
// The ring is RING0001; the scripted server has authorised it.
//
// Debug builds only: a release build compiles none of this, and its app has no choice but the live parts.

#if DEBUG
import Foundation
import RingCore

/// A Bluetooth driver whose one peripheral is a scripted ring: the central, the transports and the
/// background run over it as over CoreBluetooth. `run` starts its work (the app: a task; tests: the
/// simulation), so that no event comes from inside a call of the central's, which holds its lock then.
final class ScriptedRingDriver: BLEDriver, @unchecked Sendable {
    static let peripheralId = "5c21f0e8-3a6b-4d7e-9c1f-0b2a4d6e8f10"

    let ring: UIRing
    private let run: @Sendable (@escaping @Sendable () async -> Void) -> Void
    private let lock = NSLock()
    private var handler: (@Sendable (UInt64, BLEEvent) -> Void)?
    /// The attempt that holds the ring's link; 0 for none. Events of any other are not sent.
    private var attempt: UInt64 = 0

    init(ring: UIRing, run: @escaping @Sendable (@escaping @Sendable () async -> Void) -> Void) {
        self.ring = ring
        self.run = run
    }

    func setHandler(_ handler: @escaping @Sendable (UInt64, BLEEvent) -> Void) { lock.withLock { self.handler = handler } }

    private func send(_ event: BLEEvent, of attempt: UInt64) {
        lock.withLock { self.attempt == attempt ? handler : nil }?(attempt, event)
    }

    func start(attempt: UInt64, peripheralId: String?) {
        lock.withLock { self.attempt = attempt }
        run { [self] in
            do {
                try await ring.connect()
            } catch {
                return send(.failed(.linkLost), of: attempt)
            }
            let notifications = ring.notifications()
            send(.ready(peripheralId: peripheralId ?? Self.peripheralId), of: attempt)
            // The bond proof: an unbonded Ring 5 refuses the first subscription (as UIRing reports).
            send(.attError(code: 0x05), of: attempt)
            for await value in notifications { send(.value(value), of: attempt) }
        }
    }

    func write(attempt: UInt64, bytes: [UInt8]) {
        let sent: Bool = (try? ring.send(bytes)) != nil
        run { [self] in send(.wrote(sent ? nil : .linkLost), of: attempt) }
    }

    func cancel() {
        lock.withLock { attempt = 0 }
        ring.drop()
    }
}

/// A Keychain in memory: the ring keys and the server credentials (`KeychainStore`), and its accounts.
final class MemoryKeychain: KeychainBackend, KeychainAccountListing, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: KeychainItem] = [:]

    private func slot(_ service: String, _ account: String) -> String { service + "\u{0}" + account }

    func add(_ item: KeychainItem) throws {
        try lock.withLock {
            guard items[slot(item.service, item.account)] == nil else { throw KeychainError.duplicate }
            items[slot(item.service, item.account)] = item
        }
    }

    func copy(service: String, account: String) throws -> [UInt8]? { lock.withLock { items[slot(service, account)]?.data } }

    func update(_ item: KeychainItem) throws {
        try lock.withLock {
            guard items[slot(item.service, item.account)] != nil else { throw KeychainError.missing }
            items[slot(item.service, item.account)] = item
        }
    }

    func delete(service: String, account: String) throws { _ = lock.withLock { items.removeValue(forKey: slot(service, account)) } }

    func accounts(service: String) throws -> [String] {
        lock.withLock { items.values.filter { $0.service == service }.map(\.account).sorted() }
    }
}

/// The client identities, in memory.
final class MemoryIdentities: IdentityKeychain, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: ClientIdentity] = [:]

    func add(_ identity: ClientIdentity, label: String) throws { lock.withLock { items[label] = identity } }
    func identity(label: String) throws -> ClientIdentity? { lock.withLock { items[label] } }
    func delete(label: String) throws { _ = lock.withLock { items.removeValue(forKey: label) } }
    func allLabels() throws -> [String] { lock.withLock { Array(items.keys) } }
}

/// No connection is ever made: every server call fails as one with no answer.
struct NoConnections: ConnectionFactory {
    func transport(address: ServerAddress, caDER: [UInt8], identity: ClientIdentity) -> HTTPTransport? { nil }
}

/// Notifications are only logged.
struct LoggedNotifier: Notifier {
    let log: Log
    func notify(kind: String, text: String) { log.note("background", "notification: \(kind)") }
}

/// A temporary folder is not backed up anyway.
struct NoBackupExclusion: BackupExcluding {
    func excludeFromBackup(_ directory: URL) throws {}
}

/// The scripted parts, and the scripted server and bundle folder the screens use with them.
struct ScriptedFakes {
    static let argument = "-scriptedFakes"
    static let serial = "RING0001"

    let parts: AppServices.Parts
    let ring: UIRing
    let server: UIServer
    let holding: BundleHolding
    /// The temporary directory everything is kept in.
    let root: String

    /// `root` must be a new directory; `clock` is the parts' clock (the app moves it with the phone's time);
    /// `run` starts the scripted driver's work (the app: a task).
    init(root: String, clock: SimClock, log: Log, run: @escaping @Sendable (@escaping @Sendable () async -> Void) -> Void) throws {
        self.root = root
        let files = try DarwinFileStore(root: root + "/Ring")
        let keychain = MemoryKeychain()
        ring = UIRing(clock: clock, serial: Self.serial)
        server = UIServer(clock: clock)
        server.rings[Self.serial] = RingInfo(serial: Self.serial, state: "authorised", cutoverUtcMs: nil, resumeCursorMs: 0,
                                             recordsTotal: 0, keyEscrowed: false, keyFingerprint: nil, keyVerified: false,
                                             confirmedCopies: 0)
        server.backupLastOkMs = clock.nowMs()
        holding = BundleHolding(directory: URL(fileURLWithPath: root + "/PairingBundle", isDirectory: true),
                                backup: NoBackupExclusion())
        var parts = AppServices.Parts(
            files: files, directory: files.root, keychain: KeychainStore(backend: keychain), accounts: keychain,
            identities: MemoryIdentities(), connections: NoConnections(), cipher: XorCipher(), digest: CryptoKitDigest(),
            clock: clock, zone: SystemTimeZone(), ids: SystemIDSource(), notifier: LoggedNotifier(log: log), log: log,
            appInfo: (app: "scripted", os: "scripted", model: "scripted"),
            central: BLECentral(driver: ScriptedRingDriver(ring: ring, run: run)), runTime: { _ in {} })
        parts.keyedProbeReply = .refused   // the scripted ring's reply to a keyed probe (as J3 would measure it)
        self.parts = parts
    }

    /// The screens over `services`, which must have been made from these parts: the app has one AppServices,
    /// and with `-scriptedFakes` it is this one.
    func screens(services: AppServices, pkcs12: PKCS12Importing) -> AppScreens {
        precondition(services.parts.central === parts.central, "-scriptedFakes: the app's services were made from other parts")
        return AppScreens(services: services, pkcs12: pkcs12, holding: holding, cleaner: BundleFileCleaner(inboxDirectories: []),
                          server: server)
    }
}
#endif
