// BackgroundCoordinator: when the app connects to each ring, runs a sync session and uploads, outside the
// wizard (design v3 G5 "When a pending connection exists", WP6d; amendment 1 G5-1 with amendment 3 C3-G5,
// amendment 14 G-5, amendment 15 G-5, amendment 16 G-5 rule 2, amendment 17 G-5 rules 3 to 5; amendment 19
// G-5 rules 3 and 10; amendment 21 section 1; amendment 23 sections 3 and 4 points 5, 6, 8; amendment 28
// section 7 point 11).
//
// The rules, all run on one serial executor (T rule 10: here one lock, so that each rule's test and its
// action are one step):
// - Arming (rule 3). A pending connect for a ring is armed only at an arming moment (launch, foreground,
//   the background refresh task, Bluetooth powered on, the gate cleared, a withdrawn wait, and once at
//   `next_attempt_ms` after a session or a failed connect while the app still runs), and only when the gate
//   is clear, no `enterPairing()` waits, `Schedule.due` is true and no session of that ring runs or is
//   being started. `didConnect` and `didFailToConnect` never arm.
// - `didConnect`: one session (`runSession`, not `fromPairing`), then `retryPending`, inside a background
//   task. A failed connect with no session running steps the back-off (`afterConnectFailure`).
// - After `.skipped`, whatever the reason (rule 4, a16 rule 2): the app cancels that ring's connection
//   unless a session of that ring runs or is being started, or the wizard holds that ring's link
//   (`pairingSerial`). This holds while the gate is set too (A21).
// - The gate's observer (rule 5, `addObserver`): `true` cancels every pending connect; `false` first cancels
//   every connected ring with no `runSession` call in flight that is not `pairingSerial`'s (the release step,
//   A23 section 4 point 8), then re-checks rule 3 for every ring.
// - A waiting `enterPairing()` that returns `.withdrawn` calls no observer (A23 section 3). The app learns of
//   it when `PairingFlow.run` returns `.stopped(at: .syncWait, …)`, and then calls `recheckArming()` (WP6c;
//   A28 section 7 point 11).
//
// Logged (category "background"): what was armed, cancelled and run, as counts. Never a serial.

import Foundation
import RingCore

/// One ring's sync session: the ring's `DrainEngine` in the app.
public protocol RingSession: Sendable {
    func runSession(serial: String, fromPairing: Bool) async -> SessionOutcome
}

extension DrainEngine: RingSession {}

/// The rings' pending connects and connections, as the coordinator drives them. A pending connect stays
/// pending until the ring is in range; the links then report `didConnect`, or `didFailToConnect` when the
/// attempt fails. `arm` and `cancel` return at once and never call the coordinator from inside.
public protocol RingLinks: AnyObject, Sendable {
    /// Arms a pending connect to the ring.
    func arm(serial: String, peripheralId: String)
    /// Cancels the ring's pending connect, or the connection a pending connect made that no session or
    /// wizard took. A connection a session or the wizard took is theirs; this leaves it.
    func cancel(serial: String)
    /// The rings with a pending connect now.
    var pending: Set<String> { get }
    /// The rings connected now.
    var connected: Set<String> { get }
}

public final class BackgroundCoordinator: @unchecked Sendable {
    /// What the owner can read on the phone (v3 WP6d: "checked through a debug counter").
    public struct DebugCounters: Equatable, Sendable {
        /// Pending connects now: 0 after a completed sync, and while the wizard holds or waits for the gate.
        public var pendingConnects: Int
        /// Connected rings now: 0 after a skipped session.
        public var connectedPeripherals: Int
        /// `runSession` calls the app has made that have not returned.
        public var sessionsInFlight: Int
        /// Since launch: connects armed, connections reported, connects that failed, sessions by outcome.
        public var armed: Int
        public var connections: Int
        public var failedConnects: Int
        public var sessionsOk: Int
        public var sessionsSkipped: Int
        public var sessionsFailed: Int
    }

    /// Calls `fire` after `ms` milliseconds, if the app still runs then.
    public typealias Wake = @Sendable (_ ms: UInt64, _ fire: @escaping @Sendable () -> Void) -> Void

    private let state: StateStore
    private let gate: SessionGate
    private let links: RingLinks
    private let sessions: @Sendable (String) -> RingSession?
    private let clock: RingClock
    private let log: Log
    private let wake: Wake
    private let runTime: @Sendable () -> @Sendable () -> Void
    private let retryPending: @Sendable (String) async -> Void
    /// The serial executor of T rule 10. Lock order: this one, then the gate's, the store's, the links'.
    private let lock = NSLock()
    // All below is guarded by `lock`.
    private var inFlight: [String: Int] = [:]
    private var timers: [String: Int] = [:]
    private var observer: Int?
    private var counters = DebugCounters(pendingConnects: 0, connectedPeripherals: 0, sessionsInFlight: 0, armed: 0,
                                         connections: 0, failedConnects: 0, sessionsOk: 0, sessionsSkipped: 0,
                                         sessionsFailed: 0)
    private var tasks: [Int: Task<Void, Never>] = [:]
    private var nextTask = 0

    /// `sessions` gives a ring's session runner (nil: the ring cannot sync, and its link is cancelled).
    /// `runTime` begins a background task and returns its end (UIApplication's `beginBackgroundTask`).
    /// `retryPending` is `PairingFlow.retryPending` (R11 and R15 retries), run after each session that was
    /// not skipped. `wake` defaults to a task sleeping on `clock`.
    public init(state: StateStore, gate: SessionGate, links: RingLinks, clock: RingClock, log: Log,
                sessions: @escaping @Sendable (String) -> RingSession?,
                runTime: @escaping @Sendable () -> @Sendable () -> Void = { {} },
                retryPending: @escaping @Sendable (String) async -> Void = { _ in },
                wake: Wake? = nil) {
        self.state = state
        self.gate = gate
        self.links = links
        self.clock = clock
        self.log = log
        self.sessions = sessions
        self.runTime = runTime
        self.retryPending = retryPending
        self.wake = wake ?? { ms, fire in Task { await clock.sleep(ms: ms); fire() } }
    }

    deinit {
        if let observer { gate.removeObserver(observer) }
    }

    public var debugCounters: DebugCounters {
        lock.withLock {
            var now = counters
            now.pendingConnects = links.pending.count
            now.connectedPeripherals = links.connected.count
            now.sessionsInFlight = inFlight.values.reduce(0, +)
            return now
        }
    }

    // MARK: Arming moments

    /// The launch moment: registers with the gate (once) and re-checks rule 3 for every ring. A force-quit
    /// app re-arms here according to `due`.
    public func start() {
        let token = gate.addObserver { [weak self] active in self?.gateChanged(active) }
        let duplicate: Bool = lock.withLock {
            guard observer == nil else { return true }
            observer = token
            return false
        }
        if duplicate { gate.removeObserver(token) }
        recheckArming()
    }

    /// Re-checks rule 3 for every ring: the foreground, the background refresh task, Bluetooth powered on,
    /// and the call WP6c makes when `PairingFlow.run` returns `.stopped(at: .syncWait, …)` (a withdrawn
    /// wait calls no observer; A28 section 7 point 11).
    public func recheckArming() {
        lock.withLock { armAll() }
    }

    /// The earliest `next_attempt_ms` of the rings: when the background refresh task should next run.
    public func nextWakeMs() -> UInt64? {
        (try? state.read())?.rings.values.map(\.nextAttemptMs).min()
    }

    // MARK: Events of the links

    /// The system connected a ring that had a pending connect: one session, then `retryPending`.
    public func didConnect(serial: String) {
        lock.withLock {
            counters.connections += 1
            inFlight[serial, default: 0] += 1
            nextTask += 1
            let id = nextTask
            tasks[id] = Task { await self.session(serial, task: id) }
        }
        log.note("background", "connected: session started")
    }

    /// A pending connect failed. Counted once (C3-G5): only when no session of that ring runs.
    public func didFailToConnect(serial: String) {
        lock.withLock {
            counters.failedConnects += 1
            guard inFlight[serial] == nil, !gate.sessionRunning(serial: serial) else { return }
            let now = clock.nowMs()
            do {
                try state.update { state in
                    guard var ring = state.rings[serial] else { return }
                    Schedule.afterConnectFailure(&ring, nowMs: now)
                    state.rings[serial] = ring
                }
            } catch {
                log.note("background", "connect failed: back-off not persisted")
            }
            setTimer(serial)
        }
        log.note("background", "connect failed")
    }

    // MARK: Rules

    private func session(_ serial: String, task id: Int) async {
        let endRunTime = runTime()
        defer {
            lock.withLock { tasks[id] = nil }
            endRunTime()
        }
        let outcome = await sessions(serial)?.runSession(serial: serial, fromPairing: false) ?? .skipped(.other)
        let cancelled: Bool = lock.withLock {
            inFlight[serial, default: 1] -= 1
            if inFlight[serial] == 0 { inFlight[serial] = nil }
            switch outcome {
            case .ok: counters.sessionsOk += 1
            case .skipped: counters.sessionsSkipped += 1
            case .latched, .error: counters.sessionsFailed += 1
            }
            setTimer(serial)
            // Rule 4: a skipped session leaves no link up that no session or wizard owns.
            guard case .skipped = outcome, inFlight[serial] == nil, !gate.sessionRunning(serial: serial),
                  gate.pairingSerial != serial else { return false }
            links.cancel(serial: serial)
            return true
        }
        log.note("background", "session ended: \(Self.describe(outcome))\(cancelled ? "; link cancelled" : "")")
        if case .skipped = outcome { return }
        await retryPending(serial)
    }

    /// Rule 5 with the release step.
    private func gateChanged(_ active: Bool) {
        let count: Int = lock.withLock {
            if active {
                let pending = links.pending.sorted()
                for serial in pending { links.cancel(serial: serial) }
                return pending.count
            }
            let released = links.connected.sorted().filter { inFlight[$0] == nil && gate.pairingSerial != $0 }
            for serial in released { links.cancel(serial: serial) }
            armAll()
            return released.count
        }
        log.note("background", active ? "gate set: \(count) pending connects cancelled"
                                      : "gate cleared: \(count) links released")
    }

    /// Under the lock: rule 3 for every ring.
    private func armAll() {
        guard let state = try? state.read() else {
            log.note("background", "state unreadable: nothing armed")
            return
        }
        for serial in state.rings.keys.sorted() { arm(serial, state) }
    }

    /// Under the lock: rule 3 for one ring.
    private func arm(_ serial: String, _ state: AppState) {
        guard !gate.pairingActive, !gate.pairingWaits, Schedule.due(state, serial: serial, nowMs: clock.nowMs()),
              !gate.sessionRunning(serial: serial), inFlight[serial] == nil, let ring = state.rings[serial],
              !links.pending.contains(serial), !links.connected.contains(serial) else { return }
        links.arm(serial: serial, peripheralId: ring.peripheralId)
        counters.armed += 1
        log.note("background", "armed a connect")
    }

    /// Under the lock: once at the ring's `next_attempt_ms`, if that is still to come, re-check rule 3 for
    /// it (a1 G5-1). A later timer for the same ring replaces an earlier one.
    private func setTimer(_ serial: String) {
        let now = clock.nowMs()
        guard let next = (try? state.read())?.rings[serial]?.nextAttemptMs, next > now else { return }
        timers[serial, default: 0] += 1
        let generation = timers[serial]!
        wake(next - now) { [weak self] in self?.timerFired(serial, generation) }
    }

    private func timerFired(_ serial: String, _ generation: Int) {
        lock.withLock {
            guard timers[serial] == generation, let state = try? state.read() else { return }
            arm(serial, state)
        }
    }

    static func describe(_ outcome: SessionOutcome) -> String {
        switch outcome {
        case .ok: return "ok"
        case .skipped(let reason): return "skipped (\(reason))"
        case .latched: return "latched"
        case .error: return "error"
        }
    }

    /// Tests only: returns once every session the coordinator started has ended.
    func idle() async {
        while let next = lock.withLock({ tasks.values.first }) { await next.value }
    }
}

// MARK: - The links over Bluetooth

/// One ring's transport as the app hands it to the ring's `DrainEngine` (and `PairingFlow`): the ring's
/// `BLETransport` plus the pending connect the coordinator arms on it. The pending connect is the
/// transport's own `connect()`, which CoreBluetooth keeps pending until the ring is in range. The connection
/// it makes goes to the first `connect()` after it, which then returns at once.
public final class LinkedTransport: RingTransport, @unchecked Sendable {
    enum Phase: Equatable { case idle, pending, armed, taken }

    let base: BLETransport
    private let log: Log
    private let lock = NSLock()
    // All below is guarded by `lock`.
    private var phase = Phase.idle
    /// Moves on with every change of link, so that a late result of an old one changes nothing.
    private var link = 0
    private var armTask: Task<Void, Never>?
    /// The disconnect of a cancelled connection, which a new pending connect waits for.
    private var dropping: Task<Void, Never>?

    init(base: BLETransport, log: Log) {
        self.base = base
        self.log = log
    }

    var current: Phase { lock.withLock { phase } }

    /// Starts a pending connect unless one is pending or the ring is connected. `ready` is called when it
    /// connects; `failed` when it fails, except by a cancel, Bluetooth being off or the link being busy
    /// (`BLECentral` holds one link at a time), which are not the ring's failures.
    func arm(ready: @escaping @Sendable () -> Void, failed: @escaping @Sendable () -> Void) {
        lock.withLock {
            guard phase == .idle else { return }
            phase = .pending
            link += 1
            let mine = link, before = dropping
            armTask = Task {
                await before?.value
                do {
                    try await base.connect()
                } catch {
                    let ours: Bool = lock.withLock {
                        guard link == mine else { return false }
                        phase = .idle
                        return true
                    }
                    guard ours else { return }
                    switch error {
                    case BLEError.busy: log.note("background", "connect not armed: the link is busy")
                    case BLEError.bluetoothUnavailable: log.note("background", "connect not armed: Bluetooth is off")
                    default: failed()
                    }
                    return
                }
                let ours: Bool = lock.withLock {
                    guard link == mine else { return false }
                    phase = .armed
                    return true
                }
                // Cancelled while the connect was completing: the link is ours alone, so drop it.
                if ours { ready() } else { await base.disconnect() }
            }
        }
    }

    /// Cancels the pending connect, or the connection it made that nobody took. A taken one is left.
    func cancelArmed() {
        lock.withLock {
            switch phase {
            case .pending:
                phase = .idle
                link += 1
                armTask?.cancel()   // ends that attempt only (BLETransport's cancel handler)
            case .armed:
                phase = .idle
                link += 1
                let base = base
                dropping = Task { await base.disconnect() }
            case .idle, .taken:
                break
            }
        }
    }

    public func connect() async throws {
        let adopted: Bool = lock.withLock {
            guard phase == .armed else { return false }
            phase = .taken
            return true
        }
        if adopted { return }
        try await base.connect()
        lock.withLock {
            phase = .taken
            link += 1
        }
    }

    public func disconnect() async {
        lock.withLock {
            phase = .idle
            link += 1
        }
        await base.disconnect()
    }

    public func write(_ bytes: [UInt8]) async throws { try await base.write(bytes) }

    /// The base's stream, passed on unbounded; when it ends (link lost or disconnect) the ring counts as
    /// no longer connected, also when its owner does not call `disconnect()` after a lost link.
    public func notifications() -> AsyncStream<[UInt8]> {
        let source = base.notifications()
        let mine = lock.withLock { link }
        return AsyncStream(bufferingPolicy: .unbounded) { out in
            let pump = Task {
                for await bytes in source { out.yield(bytes) }
                if !Task.isCancelled {
                    lock.withLock { if link == mine { phase = .idle } }
                }
                out.finish()
            }
            out.onTermination = { _ in pump.cancel() }
        }
    }

    public var lastAttErrorWasInsufficientSecurity: Bool { base.lastAttErrorWasInsufficientSecurity }
}

/// `RingLinks` over the app's `BLECentral`: one `LinkedTransport` per ring (a14 G-4), the same one the
/// ring's `DrainEngine` uses. `BLECentral` lets one transport hold the link at a time, so on the phone a
/// second ring cannot have a pending connect while the first has one (it is armed at a later moment).
public final class BLERingLinks: RingLinks, @unchecked Sendable {
    private let central: BLECentral
    private let log: Log
    private let lock = NSLock()
    private var rings: [String: LinkedTransport] = [:]
    private weak var coordinator: BackgroundCoordinator?

    public init(central: BLECentral, log: Log) {
        self.central = central
        self.log = log
        central.onPoweredOn { [weak self] in self?.reportTo()?.recheckArming() }
    }

    /// Where the links report `didConnect`, `didFailToConnect` and Bluetooth powered on.
    func report(to coordinator: BackgroundCoordinator) { lock.withLock { self.coordinator = coordinator } }

    private func reportTo() -> BackgroundCoordinator? { lock.withLock { coordinator } }

    /// The ring's one transport, for its `DrainEngine` and its `PairingFlow`.
    public func transport(serial: String, peripheralId: String) -> LinkedTransport {
        let (made, replaced): (LinkedTransport, LinkedTransport?) = lock.withLock {
            let old = rings[serial]
            if let old, old.base.peripheralId?.lowercased() == peripheralId.lowercased() { return (old, nil) }
            let made = LinkedTransport(base: central.transport(peripheralId: peripheralId, log: log), log: log)
            rings[serial] = made
            return (made, old)
        }
        replaced?.cancelArmed()
        return made
    }

    public func arm(serial: String, peripheralId: String) {
        transport(serial: serial, peripheralId: peripheralId).arm(
            ready: { [weak self] in self?.reportTo()?.didConnect(serial: serial) },
            failed: { [weak self] in self?.reportTo()?.didFailToConnect(serial: serial) })
    }

    public func cancel(serial: String) {
        lock.withLock { rings[serial] }?.cancelArmed()
    }

    public var pending: Set<String> { serials { $0 == .pending } }
    public var connected: Set<String> { serials { $0 == .armed || $0 == .taken } }

    private func serials(_ phase: (LinkedTransport.Phase) -> Bool) -> Set<String> {
        Set(lock.withLock { rings }.filter { phase($0.value.current) }.keys)
    }
}

// MARK: - The app's one set of services

extension StateStore: UploadPauseClearing {}

/// The outbox as the uploader reads it: the store's entries and answers, the files read through the same
/// `FileStore` the store writes them with.
struct StateOutbox: UploadOutbox {
    let state: StateStore
    let files: FileStore

    func read() throws -> AppState { try state.read() }
    func uploadable(nowMs: UInt64) throws -> [OutboxEntry] { try state.uploadable(nowMs: nowMs) }
    /// Nil when the file is missing (`FileStore.read` of a missing file).
    func batchBody(_ entry: OutboxEntry) throws -> [UInt8]? { try files.read(state.path(of: entry)) }
    func recordUploadResult(batchId: String, action: UploadAction, newCount: Int?, nowMs: UInt64) throws -> AppState {
        try state.recordUploadResult(batchId: batchId, action: action, newCount: newCount, nowMs: nowMs)
    }
}

/// The app's services, made once per process (`shared`). This is the only place in the app that makes a
/// `CredentialStore` or an `Uploader`: two credential stores can wedge an import with `incomplete` (WP6b
/// review). Everything that needs the credentials, the uploader, the state or the gate gets these.
public final class AppServices: @unchecked Sendable {
    public struct Parts: Sendable {
        public var files: FileStore
        /// The directory of state.json and the outbox, inside `files`.
        public var directory: String
        /// Ring keys and the server credentials.
        public var keychain: KeychainStore
        public var accounts: KeychainAccountListing
        public var identities: IdentityKeychain
        public var connections: ConnectionFactory
        public var cipher: BlockCipher
        public var digest: RingDigest
        public var clock: RingClock
        public var zone: TimeZoneProvider
        public var ids: IDSource
        public var notifier: Notifier
        public var log: Log
        public var appInfo: (app: String, os: String, model: String)
        public var central: BLECentral
        /// Begins a background task and returns its end.
        public var runTime: @Sendable () -> @Sendable () -> Void

        public init(files: FileStore, directory: String, keychain: KeychainStore, accounts: KeychainAccountListing,
                    identities: IdentityKeychain, connections: ConnectionFactory, cipher: BlockCipher,
                    digest: RingDigest, clock: RingClock, zone: TimeZoneProvider, ids: IDSource, notifier: Notifier,
                    log: Log, appInfo: (app: String, os: String, model: String), central: BLECentral,
                    runTime: @escaping @Sendable () -> @Sendable () -> Void) {
            self.files = files
            self.directory = directory
            self.keychain = keychain
            self.accounts = accounts
            self.identities = identities
            self.connections = connections
            self.cipher = cipher
            self.digest = digest
            self.clock = clock
            self.zone = zone
            self.ids = ids
            self.notifier = notifier
            self.log = log
            self.appInfo = appInfo
            self.central = central
            self.runTime = runTime
        }
    }

    public let parts: Parts
    public let state: StateStore
    public let gate = SessionGate()
    public let credentials: CredentialStore
    public let uploader: Uploader
    public let links: BLERingLinks
    public private(set) var coordinator: BackgroundCoordinator!
    private let lock = NSLock()
    private var engines: [String: (transport: LinkedTransport, engine: DrainEngine)] = [:]
    private var pairingRetry: (@Sendable (String) async -> Void)?

    private static let made = NSLock()
    nonisolated(unsafe) private static var instance: AppServices?

    /// The process's one instance: `make` runs on the first call only.
    public static func shared(_ make: () throws -> Parts) rethrows -> AppServices {
        try made.withLock {
            if let instance { return instance }
            let services = AppServices(try make())
            instance = services
            return services
        }
    }

    /// Tests use this directly; the app uses `shared`.
    init(_ parts: Parts) {
        self.parts = parts
        state = StateStore(files: parts.files, directory: parts.directory, notifier: parts.notifier)
        credentials = CredentialStore(keychain: parts.keychain, accounts: parts.accounts, identities: parts.identities,
                                      ids: parts.ids, digest: parts.digest)
        uploader = Uploader(outbox: StateOutbox(state: state, files: parts.files),
                            servers: CurrentCredentialsServer(credentials: credentials, connections: parts.connections),
                            clock: parts.clock, log: parts.log)
        links = BLERingLinks(central: parts.central, log: parts.log)
        coordinator = BackgroundCoordinator(
            state: state, gate: gate, links: links, clock: parts.clock, log: parts.log,
            sessions: { [weak self] serial in self?.engine(serial: serial) }, runTime: parts.runTime,
            retryPending: { [weak self] serial in await self?.retryPending(serial) })
        links.report(to: coordinator)
    }

    /// The ring's drain engine (one per ring and transport, a14 G-4): the background's, and `PairingFlow`'s
    /// `drain` for R16. Nil while the ring has no entry.
    public func engine(serial: String) -> DrainEngine? {
        guard let peripheralId = (try? state.read())?.rings[serial]?.peripheralId else { return nil }
        let transport = links.transport(serial: serial, peripheralId: peripheralId)
        return lock.withLock {
            if let made = engines[serial], made.transport === transport { return made.engine }
            let engine = DrainEngine(DrainDependencies(
                transport: transport, cipher: parts.cipher, digest: parts.digest, clock: parts.clock, zone: parts.zone,
                ids: parts.ids, state: state, keys: parts.keychain, sink: uploader, notifier: parts.notifier,
                log: parts.log, appInfo: parts.appInfo, gate: gate))
            engines[serial] = (transport, engine)
            return engine
        }
    }

    /// `PairingFlow.retryPending(serial:)`, run after each background session (C3-G5). Set by WP6c.
    public func setRetryPending(_ retry: @escaping @Sendable (String) async -> Void) {
        lock.withLock { pairingRetry = retry }
    }

    private func retryPending(_ serial: String) async {
        let retry = lock.withLock { pairingRetry }
        await retry?(serial)
    }

    /// The launch: the store's launch rules, then the arming of the launch moment, then an upload pass for
    /// what the outbox still holds.
    public func launch() {
        do {
            try state.recoverAtLaunch(nowMs: parts.clock.nowMs())
        } catch {
            parts.log.note("background", "launch recovery failed")
        }
        coordinator.start()
        uploader.kick()
    }

    /// Foreground and the background refresh task: re-arm where due, and upload what waits.
    public func wake() -> Task<Void, Never>? {
        coordinator.recheckArming()
        return uploader.kick()
    }
}
