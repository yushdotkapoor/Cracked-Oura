// The wizard screens' test world: the real PairingFlow, StateStore, SessionGate and DrainEngine behind
// WizardModel and OwnerPromptAdapter, with WP5c's scripted fakes. The fakes are copied from RingCore's tests
// (they are not a module the app's tests can import) and cut to what these tests use:
//   SimExecutor, SimClock, Sim, XorCipher, chunks   from RingCore/Tests/RingCoreTests/DrainSim.swift
//   UIRing (WizRing), UIServer (FakeServer)          from RingCore/Tests/RingCoreTests/PairingWorld.swift
//   MemoryKeys (MemoryKeyStore)                      from RingCore/Tests/RingCoreTests/DrainWorld.swift
// Every task runs on the SimExecutor and the SimClock, so a run is deterministic and takes no real time.
// The SimExecutor is a TaskExecutor, which iOS has from 18 (macOS 15); the tests build for iOS 17
// (ios/project.yml), so it is gated for that, and on an older OS `WizardWorld()` skips its test.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

// MARK: - The simulation (DrainSim.swift)

/// Runs the jobs of the tasks `start` makes, and of their child tasks, on the test's thread in `runUntilIdle`.
final class SimExecutor: @unchecked Sendable {
    /// Whether this OS has `TaskExecutor`.
    static var isAvailable: Bool {
        if #available(macOS 15, iOS 18, tvOS 18, watchOS 11, visionOS 2, *) { return true }
        return false
    }

    private let lock = NSLock()
    private var jobs: [UnownedJob] = []

    /// Starts `body` in a task whose jobs this executor runs.
    func start(_ body: @escaping @Sendable () async -> Void) {
        guard #available(macOS 15, iOS 18, tvOS 18, watchOS 11, visionOS 2, *) else { preconditionFailure("no TaskExecutor") }
        Task(executorPreference: self) { await body() }
    }

    func runUntilIdle() {
        guard #available(macOS 15, iOS 18, tvOS 18, watchOS 11, visionOS 2, *) else { preconditionFailure("no TaskExecutor") }
        while let job = lock.withLock({ jobs.isEmpty ? nil : jobs.removeFirst() }) {
            job.runSynchronously(on: asUnownedTaskExecutor())
        }
    }
}

@available(macOS 15, iOS 18, tvOS 18, watchOS 11, visionOS 2, *)
extension SimExecutor: TaskExecutor {
    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        lock.withLock { jobs.append(unowned) }
    }
}

/// Phone time. `sleep` returns early when its task is cancelled. Ring events run on the same timeline.
final class SimClock: RingClock, @unchecked Sendable {
    private let lock = NSLock()
    private var now: UInt64
    private var seq = 0
    private var sleepers: [Int: (at: UInt64, continuation: CheckedContinuation<Void, Never>)] = [:]
    private var cancelledEarly: Set<Int> = []
    private var actions: [(at: UInt64, seq: Int, run: () -> Void)] = []

    init(nowMs: UInt64) { now = nowMs }

    func nowMs() -> UInt64 { lock.withLock { now } }

    func sleep(ms: UInt64) async {
        let id: Int = lock.withLock {
            seq += 1
            return seq
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let cancelled: Bool = lock.withLock {
                    if cancelledEarly.remove(id) != nil { return true }
                    let (at, overflow) = now.addingReportingOverflow(ms)
                    sleepers[id] = (overflow ? .max : at, continuation)
                    return false
                }
                if cancelled { continuation.resume() }
            }
        } onCancel: {
            let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
                if let sleeper = sleepers.removeValue(forKey: id) { return sleeper.continuation }
                cancelledEarly.insert(id)
                return nil
            }
            continuation?.resume()
        }
    }

    func schedule(afterMs: UInt64, _ run: @escaping () -> Void) {
        lock.withLock {
            seq += 1
            actions.append((now + afterMs, seq, run))
        }
    }

    /// Moves to the earliest sleeper or event and fires it. False when nothing is pending.
    func advance() -> Bool {
        enum Due {
            case sleeper(CheckedContinuation<Void, Never>)
            case action(() -> Void)
        }
        let due: Due? = lock.withLock {
            let sleeper = sleepers.min { ($0.value.at, $0.key) < ($1.value.at, $1.key) }
            let index = actions.indices.min { (actions[$0].at, actions[$0].seq) < (actions[$1].at, actions[$1].seq) }
            switch (sleeper, index) {
            case (nil, nil):
                return nil
            case let (s?, i?) where (actions[i].at, actions[i].seq) < (s.value.at, s.key):
                let action = actions.remove(at: i)
                now = max(now, action.at)
                return .action(action.run)
            case let (s?, _):
                sleepers[s.key] = nil
                now = max(now, s.value.at)
                return .sleeper(s.value.continuation)
            case let (nil, i?):
                let action = actions.remove(at: i)
                now = max(now, action.at)
                return .action(action.run)
            }
        }
        switch due {
        case .sleeper(let continuation)?: continuation.resume()
        case .action(let run)?: run()
        case nil: return false
        }
        return true
    }

    /// Moves time on with nothing firing (the owner looking at a page).
    func pass(_ ms: UInt64) { lock.withLock { now += ms } }

    var sleeping: Int { lock.withLock { sleepers.count } }
}

/// An AES stand-in: the ring and the phone must only agree. Key XOR block.
struct XorCipher: BlockCipher {
    func encryptBlock(key: [UInt8], block: [UInt8]) throws -> [UInt8] { zip(key, block).map { $0 ^ $1 } }
}

final class MemoryKeys: KeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [String: [UInt8]] = [:]
    private var next: UInt8 = 0x40

    func key(serial: String) throws -> [UInt8]? { lock.withLock { keys[serial] } }
    func store(key: [UInt8], serial: String) throws { lock.withLock { keys[serial] = key } }
    func randomKey() throws -> [UInt8] {
        lock.withLock {
            next &+= 1
            return (0 ..< 16).map { next &+ UInt8($0) }
        }
    }
}

// MARK: - The ring (PairingWorld.swift's WizRing, cut)

/// A Ring 5 as the wizard and the drain see it. With `key` nil it is reset. Unauthenticated, a keyed ring
/// refuses everything but the keyless reads. Everything runs on the test thread.
final class UIRing: RingTransport, @unchecked Sendable {
    struct Gone: Error {}
    struct Stored {
        let ringMs: UInt64
        let tag: UInt8
        let body: [UInt8]
    }

    enum ProbeAnswer { case status(UInt8), battery, silence }
    enum InstallMode { case ack, silent, status(UInt8) }
    enum AuthMode { case normal, result(UInt8), silence }

    let clock: SimClock
    let serial: String
    var key: [UInt8]?
    var resetProbe = ProbeAnswer.status(0x02)
    var keyedProbe = ProbeAnswer.status(0x01)
    var installMode: (Int) -> InstallMode = { _ in .ack }
    var authMode: (Int) -> AuthMode = { _ in .normal }
    var nonceAnswer: (Int) -> ProbeAnswer? = { _ in nil }
    var connectFails: (Int) -> Bool = { _ in false }
    var refuseAfterAuth: ([UInt8]) -> UInt8? = { _ in nil }
    var bundlingOff = true
    let latencyMs: UInt64 = 20
    let connectMs: UInt64 = 100

    private(set) var writes: [[UInt8]] = []
    private(set) var connectCalls = 0
    private(set) var disconnectCalls = 0
    private(set) var connected = false
    private(set) var installs = 0
    private(set) var auths = 0
    private(set) var nonceRequests = 0

    private var store: [Stored] = []
    private var ms: UInt64 = 5_000
    private var authenticated = false
    private var nonce: [UInt8] = []
    private var nonceCounter: UInt8 = 0
    private var continuation: AsyncStream<[UInt8]>.Continuation?
    private var stream: AsyncStream<[UInt8]>?
    private var generation = 0

    init(clock: SimClock, serial: String) {
        self.clock = clock
        self.serial = serial
        for _ in 0 ..< 5 {
            ms += 1000
            store.append(Stored(ringMs: ms, tag: 0x60, body: [0xaa, 1, 2, 3, 4]))
        }
    }

    var totalCalls: Int { connectCalls + disconnectCalls + writes.count }

    /// Every record the ring holds, oldest first.
    var stored: [Stored] { store }

    /// `count` new records, one second apart.
    func addRecords(_ count: Int) {
        for n in 0 ..< count {
            ms += 1000
            store.append(Stored(ringMs: ms, tag: 0x60, body: [0xaa, UInt8(truncatingIfNeeded: store.count), UInt8(n), 3, 4]))
        }
    }

    func connect() async throws {
        connectCalls += 1
        let n = connectCalls
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in clock.schedule(afterMs: connectMs) { c.resume() } }
        if connectFails(n) { throw Gone() }
        generation += 1
        let (stream, continuation) = AsyncStream<[UInt8]>.makeStream()
        self.stream = stream
        self.continuation = continuation
        connected = true
        authenticated = false
    }

    func disconnect() async {
        disconnectCalls += 1
        connected = false
        authenticated = false
        continuation?.finish()
        continuation = nil
        stream = nil
        generation += 1
    }

    func write(_ bytes: [UInt8]) async throws {
        writes.append(bytes)
        guard connected else { throw Gone() }
        respond(bytes)
    }

    func notifications() -> AsyncStream<[UInt8]> { stream ?? AsyncStream { $0.finish() } }

    var lastAttErrorWasInsufficientSecurity: Bool { true }

    private func deliver(_ notifications: [[UInt8]]) {
        let gen = generation
        clock.schedule(afterMs: latencyMs) { [self] in
            guard gen == generation else { return }
            for n in notifications { continuation?.yield(n) }
        }
    }

    private func answer(_ probe: ProbeAnswer) {
        switch probe {
        case .status(let x): deliver([[0x2f, 0x02, 0x2f, x]])
        case .battery: deliver([[0x0d, 0x06, 0x50, 0x00, 0x00, 0x01, 0xf0, 0x0f]])
        case .silence: break
        }
    }

    private func respond(_ b: [UInt8]) {
        if b == [0x08, 0x03, 0x00, 0x00, 0x00] {
            deliver([[0x09, 0x12, 2, 0, 0, 3, 4, 3, 1, 0, 1, 1, 2, 3, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66]])
        } else if b == [0x18, 0x03, 0x08, 0x00, 0x10] {
            deliver([Self.productText(serial)])
        } else if b == [0x18, 0x03, 0x18, 0x00, 0x10] {
            deliver([Self.productText("HW5TEST")])
        } else if b == [0x0c, 0x00] {
            answer(authenticated ? .battery : key == nil ? resetProbe : keyedProbe)
        } else if b == [0x2f, 0x01, 0x2b] {
            nonceRequests += 1
            if let scripted = nonceAnswer(nonceRequests) { return answer(scripted) }
            guard key != nil else { return deliver([[0x2f, 0x02, 0x2f, 0x02]]) }
            nonceCounter &+= 1
            nonce = (0 ..< 15).map { nonceCounter &+ UInt8($0) }
            deliver([[0x2f, 0x10, 0x2c] + nonce])
        } else if b.count == 19, b.starts(with: [0x2f, 0x11, 0x2d]) {
            auths += 1
            switch authMode(auths) {
            case .normal:
                let ok = key.map { k in (try? XorCipher().encryptBlock(key: k, block: nonce + [0x01])) == Array(b[3...]) } ?? false
                if ok { authenticated = true }
                deliver([[0x2f, 0x02, 0x2e, ok ? 0x00 : 0x01]])
            case .result(let x): deliver([[0x2f, 0x02, 0x2e, x]])
            case .silence: break
            }
        } else if b.count == 18, b.starts(with: [0x24, 0x10]) {
            installs += 1
            guard key == nil else { return deliver([[0x25, 0x01, 0x01]]) }
            switch installMode(installs) {
            case .ack:
                key = Array(b[2...])
                deliver([[0x25, 0x01, 0x00]])
            case .silent:
                key = Array(b[2...])
            case .status(let x):
                deliver([[0x25, 0x01, x]])
            }
        } else if key != nil && !authenticated {
            deliver([[0x2f, 0x02, 0x2f, 0x01]])
        } else if let x = refuseAfterAuth(b) {
            deliver([[0x2f, 0x02, 0x2f, x]])
        } else if b == [0x2f, 0x03, 0x22, 0x02, 0x01] {
            deliver([[0x2f, 0x03, 0x23, 0x02, 0x00]])
        } else if b == [0x2f, 0x02, 0x20, 0x05] {
            deliver([bundlingOff ? [0x2f, 0x06, 0x21, 0x05, 0, 0, 0, 0] : [0x2f, 0x06, 0x21, 0x05, 1, 0, 1, 0]])
        } else if b == [0x2f, 0x02, 0x20, 0x02] {
            deliver([[0x2f, 0x06, 0x21, 0x02, 1, 0, 1, 0]])
        } else if b == [0x2f, 0x02, 0x01, 0x00] || b == [0x2f, 0x02, 0x01, 0x01] {
            deliver([[0x2f, 0x04, 0x02, b[3], 0x01, 0x01]])
        } else if b == [0x2f, 0x02, 0x03, 0x01] {
            bundlingOff = false
            deliver([[0x2f, 0x02, 0x04, 0x01]])
        } else if b == [0x28, 0x01, 0x00] {
            deliver([[0x29, 0x01, 0x00]])
        } else if b.count == 11, b[0] == 0x12 {
            let seconds = b[2 ..< 10].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            ms += 10
            store.append(Stored(ringMs: ms, tag: 0x42, body: (0 ..< 4).map { UInt8(truncatingIfNeeded: seconds >> (8 * UInt64($0))) }))
        } else if b.count == 14, b.starts(with: [0x2f, 0x0c, 0x41]) {
            let start = b[4 ..< 12].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            let records = store.filter { $0.ringMs >= start }
            let count = records.count
            let summary: [UInt8] = [0x2f, 0x0a, 0x42, UInt8(count & 0xff), UInt8(count >> 8 & 0xff), 100, 0, 0, 0, 0, 0x00, 0x00]
            deliver(Self.chunks(records) + [summary])
        }
    }

    static func productText(_ text: String) -> [UInt8] {
        let bytes = [UInt8(0x00)] + Array(text.utf8)
        return [0x19, UInt8(bytes.count)] + bytes
    }

    /// The records as envelopes in fetch chunks (DrainSim's `SimRing.chunks`).
    static func chunks(_ records: [Stored]) -> [[UInt8]] {
        func leb128(_ value: UInt64) -> [UInt8] {
            var v = value, out: [UInt8] = []
            repeat {
                let byte = UInt8(v & 0x7f)
                v >>= 7
                out.append(v == 0 ? byte : byte | 0x80)
            } while v != 0
            return out
        }
        var joined: [UInt8] = [], envelope: [UInt8] = []
        var previous: UInt64?
        func close() {
            guard !envelope.isEmpty else { return }
            joined += [UInt8(envelope.count & 0xff), UInt8(envelope.count >> 8)] + envelope
            envelope = []
            previous = nil
        }
        for r in records {
            var value = r.ringMs
            if let p = previous, r.ringMs >= p, r.ringMs - p < 100_000_000, envelope.count < 2000 { value = r.ringMs - p } else { close() }
            let ext = leb128(value) + r.body
            envelope += [0x11, r.tag, UInt8(ext.count)] + ext
            previous = r.ringMs
        }
        close()
        return stride(from: 0, to: joined.count, by: 240).map { index in
            let piece = Array(joined[index ..< min(index + 240, joined.count)])
            return [0x2f, UInt8(piece.count + 1), 0x43] + piece
        }
    }
}

// MARK: - The server (PairingWorld.swift's FakeServer, cut)

final class UIServer: ServerAPI, @unchecked Sendable {
    private let lock = NSLock()
    let clock: SimClock
    let digest = CryptoKitDigest()
    var role = "live"
    var rings: [String: RingInfo] = [:]
    var backupLastOkMs: UInt64?
    private var keyHex: [String: String] = [:]
    var unreachable: Set<String> = []
    /// Calls that take this long on the clock before they answer, by name.
    var delayMs: [String: UInt64] = [:]

    init(clock: SimClock) { self.clock = clock }

    func holdKey(_ key: [UInt8], serial: String) {
        keyHex[serial] = key.map { String(format: "%02x", $0) }.joined()
        rings[serial]?.keyEscrowed = true
        rings[serial]?.keyFingerprint = KeyHash.fingerprint(key: key, digest: digest)
    }

    private func enter(_ name: String) async throws {
        if let ms = delayMs[name] { await clock.sleep(ms: ms) }
        if unreachable.contains(name) { throw ServerError(status: nil, code: nil, retryAfter: nil) }
    }

    func status() async throws -> ServerStatus {
        try await enter("status")
        return ServerStatus(role: role, serverTimeMs: clock.nowMs(), rings: rings.values.sorted { $0.serial < $1.serial },
                            backupLastOkMs: backupLastOkMs)
    }

    func ring(serial: String) async throws -> RingInfo? {
        try await enter("ring")
        return rings[serial]
    }

    func escrowKey(serial: String, keyHex hex: String) async throws {
        try await enter("escrowKey")
        if let held = keyHex[serial], held != hex { throw ServerError(status: 409, code: "key_exists", retryAfter: nil) }
        holdKey(PairingFlow.parseKey(hex)!, serial: serial)
    }

    func markKeyVerified(serial: String, keySha256: String, offlineCopyConfirmed: Bool) async throws {
        try await enter("markKeyVerified")
        rings[serial]?.keyVerified = true
    }

    func register(serial: String, hardwareId: String?, firmware: String?, bootloader: String?, api: String?,
                  tz: String, utcOffsetSeconds: Int) async throws -> RingInfo {
        try await enter("register")
        guard var ring = rings[serial] else { throw ServerError(status: 403, code: "ring_not_authorised", retryAfter: nil) }
        ring.state = "registered"
        rings[serial] = ring
        return ring
    }
}

/// The store's files, where a test runs `body` just before the `n`th next read of state.json: a change by
/// another thread between two of the model's reads. `body` must not use the store reading (its lock is held).
/// `failNextWrite()`: the next commit of state.json fails, as on a full disk.
final class HookedFiles: FileStore, @unchecked Sendable {
    let base: FileStore
    private let lock = NSLock()
    private var hook: (reads: Int, body: () -> Void)?
    private var failing = false

    func failNextWrite() { lock.withLock { failing = true } }

    init(base: FileStore) { self.base = base }

    func beforeRead(_ n: Int, _ body: @escaping () -> Void) { lock.withLock { hook = (n, body) } }

    func read(_ path: String) throws -> [UInt8]? {
        let run: (() -> Void)? = lock.withLock {
            guard path.hasSuffix("/state.json"), let now = hook else { return nil }
            hook = now.reads > 1 ? (now.reads - 1, now.body) : nil
            return now.reads > 1 ? nil : now.body
        }
        run?()
        return try base.read(path)
    }

    func writeDurably(_ path: String, _ data: [UInt8]) throws {
        let fail: Bool = lock.withLock {
            guard failing, path.hasSuffix("/state.json.tmp") else { return false }
            failing = false
            return true
        }
        if fail { throw CocoaError(.fileWriteOutOfSpace) }
        try base.writeDurably(path, data)
    }
    func rename(_ from: String, _ to: String) throws { try base.rename(from, to) }
    func remove(_ path: String) throws { try base.remove(path) }
    func list(_ directory: String) throws -> [String] { try base.list(directory) }
    func syncDirectory(_ directory: String) throws { try base.syncDirectory(directory) }
    func size(_ path: String) throws -> Int { try base.size(path) }
}

// MARK: - The world

/// The app around the wizard's screens: the model, the adapter, the real flow (one per serial, made by the
/// model), the store, the gate and an engine for R16, over a scripted ring and server.
final class WizardWorld: @unchecked Sendable {
    static let start: UInt64 = 1_800_000_000_000
    let serial = "RING0001"
    let peripheralId = "4b1d8a5e-0c3f-4e7a-9b21-6d5f0e2c7a19"
    let executor = SimExecutor()
    let clock = SimClock(nowMs: WizardWorld.start)
    let root: String
    let files: DarwinFileStore
    /// `store`'s files; `files` with a hook.
    let hooks: HookedFiles
    let store: StateStore
    let gate = SessionGate()
    let keys = MemoryKeys()
    let log = RecordingLog()
    /// The model's own log (not the flows'): `log`, after `ModelLog.hold`.
    let modelLog: ModelLog
    let ring: UIRing
    let server: UIServer
    let prompt: OwnerPromptAdapter
    private(set) var model: WizardModel!
    private let lock = NSLock()
    private var _flows: [PairingFlow] = []
    private var _engines: [DrainEngine] = []
    private var _rechecks = 0
    private var _pages: [WizardPage] = []
    private var _flowMadeAt: [Int] = []
    /// What the transport reports as the ring's identifier (nil: not yet known).
    var reportsPeripheral = true
    /// Runs each time the model reads the ring's identifier from the flow (R5, before it records it).
    var onPeripheralRead: (() -> Void)?

    var flows: [PairingFlow] { lock.withLock { _flows } }
    /// The R16 engine of each flow, in order.
    var engines: [DrainEngine] { lock.withLock { _engines } }
    var rechecks: Int { lock.withLock { _rechecks } }
    /// For each flow, how many lines `log` held when it was made.
    var flowMadeAt: [Int] { lock.withLock { _flowMadeAt } }
    /// Every page the model offered, in order: each change, and each page the loop saw.
    var pages: [WizardPage] { lock.withLock { _pages } }

    init() throws {
        guard SimExecutor.isAvailable else { throw XCTSkip("the wizard's simulation needs TaskExecutor (iOS 18, macOS 15)") }
        PairingFlow.processEnded()   // each world is a new process: no run of an earlier test holds the slot
        root = NSTemporaryDirectory() + "ouraring-wizard-" + UUID().uuidString.lowercased()
        files = try DarwinFileStore(root: root + "/Ring")
        hooks = HookedFiles(base: files)
        store = StateStore(files: hooks, directory: files.root, notifier: SilentNotifier())
        ring = UIRing(clock: clock, serial: serial)
        server = UIServer(clock: clock)
        server.rings[serial] = RingInfo(serial: serial, state: "authorised", cutoverUtcMs: nil, resumeCursorMs: 0,
                                        recordsTotal: 0, keyEscrowed: false, keyFingerprint: nil, keyVerified: false,
                                        confirmedCopies: 0)
        server.backupLastOkMs = Self.start - 3_600_000
        prompt = OwnerPromptAdapter(clock: clock)
        modelLog = ModelLog(base: log)
        model = WizardModel(prompt: prompt, state: store, clock: clock, log: modelLog,
                            makeFlow: { [unowned self] _ in makeFlow() },
                            recheckArming: { [unowned self] in lock.withLock { _rechecks += 1 } })
        model.onChange { [unowned self] in note(model.page) }
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    /// An engine of this ring over the same transport, store, keys and gate (AppServices.engine's parts).
    func makeEngine() -> DrainEngine {
        DrainEngine(DrainDependencies(
            transport: ring, cipher: XorCipher(), digest: CryptoKitDigest(), clock: clock, zone: TestZone(),
            ids: SystemIDSource(), state: store, keys: keys, sink: NoSink(), notifier: SilentNotifier(), log: log,
            appInfo: (app: "1.0 (1)", os: "iOS 17.5", model: "iPhone15,2"), gate: gate))
    }

    private func makeFlow() -> WizardFlow {
        let engine = makeEngine()
        let flow = PairingFlow(transport: ring, cipher: XorCipher(), digest: CryptoKitDigest(), clock: clock, zone: TestZone(),
                               server: server, keys: keys, owner: prompt, state: store, drain: engine,
                               notifier: SilentNotifier(), log: log, gate: gate)
        let at = log.lines.count
        lock.withLock {
            _flows.append(flow)
            _engines.append(engine)
            _flowMadeAt.append(at)
        }
        return WizardFlow(flow: flow, peripheralId: { [unowned self] in
            onPeripheralRead?()
            return reportsPeripheral ? peripheralId : nil
        })
    }

    private func note(_ page: WizardPage) {
        lock.withLock { if _pages.last != page { _pages.append(page) } }
    }

    /// The page up now, noted in `pages`.
    @discardableResult
    func look() -> WizardPage {
        let page = model.page
        note(page)
        return page
    }

    var state: AppState { try! store.read() }
    var wizard: WizardState? { state.wizard }

    // MARK: Driving

    /// Starts `body` on the simulation; `drive` runs it.
    @discardableResult
    func spawn(_ body: @escaping @Sendable () async -> Void) -> ResultFlag {
        let done = ResultFlag()
        executor.start {
            await body()
            done.set()
        }
        executor.runUntilIdle()
        return done
    }

    /// The owner taps a button of the page now up.
    @discardableResult
    func tap(_ action: WizardPage.Action, text: String = "") -> ResultFlag {
        let page = model.page
        return spawn { [model] in await model!.perform(action, questionId: page.questionId, text: text) }
    }

    /// Runs the simulation until `condition` holds, answering each question with `owner` (default: the
    /// owner of WP5c's ScriptedOwner: yes to every confirmation, no to the second pairing prompt, the key
    /// typed back as shown). Returns false when nothing is left to run first.
    @discardableResult
    func drive(until condition: () -> Bool, owner: ((WizardPage) -> (WizardPage.Action, String)?)? = nil,
               maxSteps: Int = 2_000_000) -> Bool {
        var groups: [String] = []
        for _ in 0 ..< maxSteps {
            executor.runUntilIdle()
            let page = model.page
            note(page)
            if condition() { return true }
            if page.kind == .question {
                if case .keyGroups(let shown) = page.entry { groups = shown }
                if let (action, text) = owner?(page) ?? Self.defaultAnswer(page, groups: groups) {
                    tap(action, text: text)
                    continue
                }
            }
            guard clock.advance() else { return condition() }
        }
        return false
    }

    static func defaultAnswer(_ page: WizardPage, groups: [String]) -> (WizardPage.Action, String)? {
        if page.prompt == "Did iOS show a pairing request again?" { return (.no, "") }
        if page.entry == .key { return (.submit, groups.joined(separator: " ")) }
        return (.yes, "")
    }

    /// Taps Start (or the page's `action`) and drives the run to its end.
    @discardableResult
    func run(_ action: WizardPage.Action = .start, owner: ((WizardPage) -> (WizardPage.Action, String)?)? = nil,
             file: StaticString = #filePath, line: UInt = #line) -> WizardPage {
        let done = tap(action, text: action == .start ? serial : "")
        XCTAssertTrue(drive(until: { done.isSet }, owner: owner), "the run never ended", file: file, line: line)
        return model.page
    }

    /// The steps of the pages run showed, in order, once each time they came up.
    var steps: [PairingStep] {
        pages.compactMap { [.working, .question, .waiting].contains($0.kind) ? $0.step : nil }
            .reduce(into: []) { if $0.last != $1 { $0.append($1) } }
    }

    func setWizard(_ change: (inout WizardState) -> Void) throws {
        try store.update { s in
            var w = s.wizard!
            change(&w)
            s.wizard = w
        }
    }
}

/// The model's log. `hold(line)` stops the next action of the model that notes `line`, on that action's
/// own thread, until `release()`: a test runs the simulation meanwhile, as if that thread had paused there.
final class ModelLog: Log, @unchecked Sendable {
    private let base: Log
    private let lock = NSLock()
    private var held: String?
    private let reached = DispatchSemaphore(value: 0)
    private let gate = DispatchSemaphore(value: 0)

    init(base: Log) { self.base = base }

    func note(_ category: String, _ message: String) {
        let line = "[\(category)] \(message)"
        let hold: Bool = lock.withLock {
            guard held == line else { return false }
            held = nil
            return true
        }
        if hold {
            reached.signal()
            _ = gate.wait(timeout: .now() + 10)   // bounded: a test that never releases fails, it does not hang
        }
        base.note(category, message)
    }

    func hold(_ line: String) { lock.withLock { held = line } }
    /// Waits (at most 10 s) until an action is held.
    func waitHeld() -> Bool { reached.wait(timeout: .now() + 10) == .success }
    func release() { gate.signal() }
}

/// Runs `body` on its own thread, off the simulation (an action a test holds with `ModelLog.hold`).
func offSimulation(_ body: @escaping @Sendable () async -> Void) -> ResultFlag {
    let done = ResultFlag()
    Task.detached {
        await body()
        done.set()
    }
    return done
}

extension ResultFlag {
    /// Waits (at most 10 s, wall clock) until it is set.
    func waitSet() -> Bool {
        let deadline = Date() + 10
        while !isSet, Date() < deadline { usleep(1_000) }
        return isSet
    }
}

final class ResultFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    var isSet: Bool { lock.withLock { done } }
    func set() { lock.withLock { done = true } }
}
