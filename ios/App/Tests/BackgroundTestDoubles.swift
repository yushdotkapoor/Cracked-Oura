// Fakes for the background coordinator's tests: a clock the test moves, timers the test fires, links that
// record every arm and cancel, a transport for the real DrainEngine, a session that completes a sync, and a
// world that puts them together around a real StateStore (on a temporary directory) and a real SessionGate.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

/// Phone time that moves only when the test moves it. `sleep` returns when the time passes its deadline or
/// the task is cancelled (the drain engine's timers rely on the latter).
final class SteppedClock: RingClock, @unchecked Sendable {
    private let lock = NSLock()
    private var now: UInt64
    private var reading: MonoReading?
    private var sleepers: [Int: (deadline: UInt64, wake: CheckedContinuation<Void, Never>)] = [:]
    private var next = 0

    init(_ now: UInt64) { (self.now, reading) = (now, Self.reading(now)) }

    /// The monotonic reading that goes with the phone's time.
    static func reading(_ ms: UInt64) -> MonoReading { MonoReading(ms: ms) }

    func nowMs() -> UInt64 { lock.withLock { now } }
    func monotonic() -> MonoReading? { lock.withLock { reading } }

    /// How many `sleep` calls are waiting.
    var sleeping: Int { lock.withLock { sleepers.count } }

    /// The time no one can set, as iOS and the app's timers count it.
    var real: UInt64 { lock.withLock { reading?.ms ?? now } }

    /// Both clocks move on by `ms`, however far apart they are.
    func pass(_ ms: UInt64) {
        let (time, mono) = lock.withLock { (now, reading) }
        set(time + ms, monotonic: mono.map { MonoReading(ms: $0.ms + ms) })
    }

    /// The owner sets the phone's clock back: the monotonic one goes on.
    func setBack(_ ms: UInt64) { set(nowMs() - ms, monotonic: monotonic()) }

    /// Both clocks move together.
    func set(_ time: UInt64) { set(time, monotonic: Self.reading(time)) }

    /// The phone's time, which ends the sleeps, apart from its monotonic clock.
    func set(_ time: UInt64, monotonic: MonoReading?) {
        let due: [CheckedContinuation<Void, Never>] = lock.withLock {
            (now, reading) = (time, monotonic)
            let ids = sleepers.filter { $0.value.deadline <= time }.map(\.key)
            return ids.compactMap { sleepers.removeValue(forKey: $0)?.wake }
        }
        due.forEach { $0.resume() }
    }

    func sleep(ms: UInt64) async {
        let id: Int = lock.withLock {
            next += 1
            return next
        }
        let deadline = nowMs() + ms
        await withTaskCancellationHandler {
            await withCheckedContinuation { (wake: CheckedContinuation<Void, Never>) in
                let now: Bool = lock.withLock {
                    if Task.isCancelled || self.now >= deadline { return true }
                    sleepers[id] = (deadline, wake)
                    return false
                }
                if now { wake.resume() }
            }
        } onCancel: {
            lock.withLock { sleepers.removeValue(forKey: id) }?.wake.resume()
        }
    }
}

/// The coordinator's "once at next_attempt_ms" timers, fired by the test in time order. They sleep for a time, which a
/// clock set meanwhile does not change.
final class TestTimers: @unchecked Sendable {
    let clock: SteppedClock
    private let lock = NSLock()
    private var timers: [(at: UInt64, fire: @Sendable () -> Void, id: Int)] = []
    private var made = 0

    init(clock: SteppedClock) { self.clock = clock }

    /// A cancelled timer is dropped (the coordinator's one timer per ring, delta review N2).
    var wake: BackgroundCoordinator.Wake {
        { [self] ms, fire in
            let id: Int = lock.withLock {
                made += 1
                timers.append((clock.real + ms, fire, made))
                return made
            }
            return { [self] in lock.withLock { timers.removeAll { $0.id == id } } }
        }
    }

    var count: Int { lock.withLock { timers.count } }

    /// Fires every timer due now.
    func fireDue() {
        let due: [@Sendable () -> Void] = lock.withLock {
            defer { timers.removeAll { $0.at <= clock.real } }
            return timers.filter { $0.at <= clock.real }.map(\.fire)
        }
        due.forEach { $0() }
    }

    /// Moves the clock to `time`, firing every timer due by then at its own time.
    func advance(to time: UInt64) {
        while let due: (at: UInt64, fire: @Sendable () -> Void, id: Int) = lock.withLock({
            guard let index = timers.indices.filter({ timers[$0].at <= time }).min(by: { timers[$0].at < timers[$1].at })
            else { return nil }
            return timers.remove(at: index)
        }) {
            clock.set(max(due.at, clock.nowMs()))
            due.fire()
        }
        clock.set(time)
    }
}

/// The links as the coordinator sees them: every arm and cancel is recorded; the test says when a ring is
/// seen (its pending connect connects) or refuses (it fails).
final class FakeLinks: RingLinks, @unchecked Sendable {
    private let lock = NSLock()
    private let clock: SteppedClock
    private var _pending: Set<String> = []
    private var _delayed: [String: UInt64] = [:]
    private var _connected: Set<String> = []
    private var _events: [String] = []
    private var _arms: [(serial: String, atMs: UInt64)] = []
    private var transports: [String: FakeRingTransport] = [:]
    private weak var _coordinator: BackgroundCoordinator?
    /// Every connection drops before the session's connect returns.
    var dropsEveryLink = false

    /// What a connect that iOS holds comes to (`step`): with none of these set, a connection at its time.
    struct Faults {
        /// iOS starts a delayed connect at once.
        var ignoresDelay = false
        /// A connect fails as soon as it is armed, its delay not waited for: iOS does not know the identifier.
        var failsAtOnce = false
        /// A connect fails once it is started.
        var refuses = false
    }
    var faults = Faults()
    private var _connects = 0
    /// Connects that reached the ring in `step`: those that cost its battery.
    var connects: Int { lock.withLock { _connects } }
    /// Connects armed, for now or for later.
    var armCount: Int { lock.withLock { _events.filter { $0.hasPrefix("arm ") }.count } }
    /// Called inside `arm`, before it arms.
    var onArm: (@Sendable () -> Void)?

    init(clock: SteppedClock) { self.clock = clock }

    /// The ring is in range: what iOS does next with one connect it holds, now. False when that is nothing.
    func step() -> Bool {
        let next: (serial: String, failed: Bool)? = lock.withLock {
            let held = _pending.union(_delayed.filter { faults.failsAtOnce || faults.ignoresDelay || $0.value <= clock.real }.keys)
            guard let serial = held.min() else { return nil }
            _pending.remove(serial)
            _delayed[serial] = nil
            if !faults.failsAtOnce { _connects += 1 }
            let failed = faults.failsAtOnce || faults.refuses
            if !failed { _connected.insert(serial) }
            return (serial, failed)
        }
        guard let next else { return false }
        if next.failed { coordinator?.didFailToConnect(serial: next.serial) } else { coordinator?.didConnect(serial: next.serial) }
        return true
    }

    var coordinator: BackgroundCoordinator? {
        get { lock.withLock { _coordinator } }
        set { lock.withLock { _coordinator = newValue } }
    }

    func arm(serial: String, peripheralId: String, afterMs: UInt64) {
        onArm?()
        lock.withLock {
            guard afterMs == 0 else {
                _delayed[serial] = clock.real + afterMs
                _events.append("arm \(serial) in \(afterMs / 1000) s")
                return
            }
            _pending.insert(serial)
            _events.append("arm \(serial)")
            _arms.append((serial, clock.nowMs()))
        }
    }

    func cancel(serial: String) {
        lock.withLock {
            _pending.remove(serial)
            _delayed[serial] = nil
            _connected.remove(serial)
            _events.append("cancel \(serial)")
        }
    }

    var pending: Set<String> { lock.withLock { _pending } }
    var delayed: Set<String> { lock.withLock { Set(_delayed.keys) } }
    /// When iOS starts the ring's delayed connect, on the clock no one can set.
    func delayedUntil(_ serial: String) -> UInt64? { lock.withLock { _delayed[serial] } }
    var connected: Set<String> { lock.withLock { _connected } }
    var events: [String] { lock.withLock { _events } }
    var arms: [(serial: String, atMs: UInt64)] { lock.withLock { _arms } }

    /// The ring is in range: its pending connect connects and the coordinator is told.
    func seen(_ serial: String) {
        let had: Bool = lock.withLock {
            guard _pending.remove(serial) != nil else { return false }
            _connected.insert(serial)
            return true
        }
        if had { coordinator?.didConnect(serial: serial) }
    }

    /// iOS no longer holds the ring's delayed connect (Bluetooth went off).
    func dropDelayed(_ serial: String) { lock.withLock { _delayed[serial] = nil } }

    /// The app is suspended and the ring in range: iOS starts the delayed connect at its time, or before it
    /// (`early`), and its connection wakes the app. False when there was none to start.
    func iOSConnects(_ serial: String, early: Bool = false) -> Bool {
        let had: Bool = lock.withLock {
            guard let at = _delayed[serial], early || at <= clock.real else { return false }
            _delayed[serial] = nil
            _connected.insert(serial)
            return true
        }
        if had { coordinator?.didConnect(serial: serial) }
        return had
    }

    /// The ring refuses: its pending connect fails.
    func refuse(_ serial: String) {
        let had = lock.withLock { _pending.remove(serial) != nil }
        if had { coordinator?.didFailToConnect(serial: serial) }
    }

    /// A `didConnect` that raced a cancel: the ring is connected and reported with no pending connect.
    func raceConnect(_ serial: String) {
        lock.withLock { _ = _connected.insert(serial) }
        coordinator?.didConnect(serial: serial)
    }

    /// A connection nobody reported (a `didConnect` still on its way).
    func plantConnected(_ serial: String) {
        lock.withLock { _ = _connected.insert(serial) }
    }

    func dropped(_ serial: String) {
        lock.withLock { _ = _connected.remove(serial) }
    }

    func isConnected(_ serial: String) -> Bool { lock.withLock { _connected.contains(serial) } }

    func transport(_ serial: String) -> FakeRingTransport {
        lock.withLock {
            if let made = transports[serial] { return made }
            let made = FakeRingTransport(serial: serial, links: self)
            transports[serial] = made
            return made
        }
    }
}

/// The transport the real DrainEngine uses: `connect` takes the connection the links made (or waits while
/// `hold()` is in force), and every write fails as a lost link.
final class FakeRingTransport: RingTransport, @unchecked Sendable {
    let serial: String
    private unowned let links: FakeLinks
    private let lock = NSLock()
    private var _calls: [String] = []
    private var holding = false
    private var held: CheckedContinuation<Void, Never>?

    init(serial: String, links: FakeLinks) {
        self.serial = serial
        self.links = links
    }

    var calls: [String] { lock.withLock { _calls } }
    var isHeld: Bool { lock.withLock { held != nil } }

    /// `connect()` waits until `release()`, then fails: the session stays running meanwhile.
    func hold() { lock.withLock { holding = true } }

    func release() {
        let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
            holding = false
            defer { held = nil }
            return held
        }
        waiting?.resume()
    }

    func connect() async throws {
        let wait: Bool = lock.withLock {
            _calls.append("connect")
            return holding
        }
        if wait {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.withLock { held = continuation }
            }
            throw BLEError.linkLost
        }
        if links.dropsEveryLink {
            links.dropped(serial)
            throw BLEError.linkLost
        }
        guard links.isConnected(serial) else { throw BLEError.connectFailed }
    }

    func disconnect() async {
        lock.withLock { _calls.append("disconnect") }
        links.dropped(serial)
    }

    func write(_ bytes: [UInt8]) async throws {
        lock.withLock { _calls.append("write") }
        throw BLEError.linkLost
    }

    func notifications() -> AsyncStream<[UInt8]> { AsyncStream { $0.finish() } }

    var lastAttErrorWasInsufficientSecurity: Bool { false }
}

/// A session that completes a sync, as the engine's END does it: the link is dropped and
/// `Schedule.afterSession(.ok)` is persisted. `hold()` keeps it running until `release()`.
final class OkSession: RingSession, @unchecked Sendable {
    private let state: StateStore
    private let links: FakeLinks
    private let clock: RingClock
    private let lock = NSLock()
    private var holding = false
    private var held: CheckedContinuation<Void, Never>?
    private var _runs: [UInt64] = []
    /// Called in the session, before END: seals a batch, for example.
    var during: (@Sendable (String) -> Void)?

    init(state: StateStore, links: FakeLinks, clock: RingClock) {
        self.state = state
        self.links = links
        self.clock = clock
    }

    var runs: [UInt64] { lock.withLock { _runs } }
    var isHeld: Bool { lock.withLock { held != nil } }

    func hold() { lock.withLock { holding = true } }

    func release() {
        let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
            holding = false
            defer { held = nil }
            return held
        }
        waiting?.resume()
    }

    func runSession(serial: String, fromPairing: Bool, finishSoon: @escaping @Sendable () -> Bool) async -> SessionOutcome {
        let wait: Bool = lock.withLock {
            _runs.append(clock.nowMs())
            return holding
        }
        if wait {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.withLock { held = continuation }
            }
        }
        during?(serial)
        await links.transport(serial).disconnect()
        let now = clock.nowMs()
        _ = try? state.update { state in
            guard var ring = state.rings[serial] else { return }
            Schedule.afterSession(&ring, outcome: .ok, nowMs: now)
            state.rings[serial] = ring
        }
        return .ok
    }
}

struct TestZone: TimeZoneProvider {
    func current() -> (name: String, utcOffsetSeconds: Int) { ("UTC", 0) }
}

struct SilentNotifier: Notifier {
    func notify(kind: String, text: String) {}
}

struct NoSink: BatchSink {
    func sealed(batchId: String) {}
}

/// Ring keys; `unreadable` is the Keychain before the first unlock after a restart.
final class TestKeys: KeyStore, @unchecked Sendable {
    var unreadable = false
    func key(serial: String) throws -> [UInt8]? {
        if unreadable { throw KeychainError.status(-25308) }
        return Array(repeating: 0x5a, count: 16)
    }
    func store(key: [UInt8], serial: String) throws {}
    func randomKey() throws -> [UInt8] { Array(repeating: 1, count: 16) }
}

/// The coordinator around a real StateStore and a real SessionGate. Each ring's session is the real
/// DrainEngine (`engine`) or an `OkSession` (`ok`).
final class BackgroundWorld: @unchecked Sendable {
    static let start: UInt64 = 1_800_000_000_000
    static let minute: UInt64 = 60_000
    static let hour: UInt64 = 3_600_000

    let root: String
    let files: DarwinFileStore
    var store: StateStore
    var gate = SessionGate()
    let clock = SteppedClock(BackgroundWorld.start)
    let timers: TestTimers
    var links: FakeLinks
    let log = RecordingLog()
    let keys = TestKeys()
    private let lock = NSLock()
    private var engines: [String: DrainEngine] = [:]
    private var oks: [String: OkSession] = [:]
    var coordinator: BackgroundCoordinator!
    private var _retried: [String] = []

    var retried: [String] { lock.withLock { _retried } }

    init() throws {
        root = NSTemporaryDirectory() + "ouraring-background-" + UUID().uuidString.lowercased()
        files = try DarwinFileStore(root: root + "/Ring")
        store = StateStore(files: files, directory: files.root, notifier: SilentNotifier())
        timers = TestTimers(clock: clock)
        links = FakeLinks(clock: clock)
        makeCoordinator()
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    var now: UInt64 { clock.nowMs() }

    /// A new coordinator, gate and links over the same state: the app killed and opened again.
    func makeCoordinator() {
        gate = SessionGate()
        links = FakeLinks(clock: clock)
        lock.withLock {
            engines = [:]
            oks = [:]
        }
        store = StateStore(files: files, directory: files.root, notifier: SilentNotifier())
        coordinator = BackgroundCoordinator(
            state: store, gate: gate, links: links, clock: clock, log: log,
            sessions: { [unowned self] serial in session(serial) },
            retryPending: { [unowned self] serial in lock.withLock { _retried.append(serial) } },
            wake: timers.wake)
        links.coordinator = coordinator
    }

    /// Ring entries: those named in `ok` complete every sync; the others run the real engine.
    var okRings: Set<String> = []

    func session(_ serial: String) -> RingSession {
        lock.withLock {
            if okRings.contains(serial) {
                if let made = oks[serial] { return made }
                let made = OkSession(state: store, links: links, clock: clock)
                oks[serial] = made
                return made
            }
            if let made = engines[serial] { return made }
            let made = DrainEngine(DrainDependencies(
                transport: links.transport(serial), cipher: AESCipher(), digest: CryptoKitDigest(), clock: clock,
                zone: TestZone(), ids: SystemIDSource(), state: store, keys: keys, sink: NoSink(),
                notifier: SilentNotifier(), log: log, appInfo: (app: "1.0 (1)", os: "iOS 17.5", model: "iPhone15,2"),
                gate: gate))
            engines[serial] = made
            return made
        }
    }

    func ok(_ serial: String) -> OkSession { session(serial) as! OkSession }

    func addRing(_ serial: String, nextAttemptMs: UInt64 = 0, registrationPending: Bool = false, ok: Bool = true) throws {
        if ok { lock.withLock { _ = okRings.insert(serial) } }
        let peripheral = "0f1e2d3c-4b5a-4978-8695-" + String(repeating: "0", count: 12 - serial.count) + serial.lowercased()
        try store.update { state in
            state.rings[serial] = RingState(
                peripheralId: peripheral, hardwareId: nil, firmware: nil, bootloader: nil, api: nil, cursorMs: 0,
                marker: nil, fetchBackMs: 0, ffAtTop: false, clockRecordKnown: false, ownClockMissed: false,
                replaying: false, unreachableSuspected: false, lastEvidenceMs: 0, lastNewDataMs: 0, lastDrainMs: 0,
                nextAttemptMs: nextAttemptMs, retryStep: 0, damagedStreak: 0, authFailStreak: 0,
                registrationPending: registrationPending, verificationPending: false)
        }
    }

    func setNextAttempt(_ serial: String, _ ms: UInt64) throws {
        try store.update { $0.rings[serial]?.nextAttemptMs = ms }
    }

    func ring(_ serial: String) throws -> RingState { try XCTUnwrap(store.read().rings[serial]) }

    var counters: BackgroundCoordinator.DebugCounters { coordinator.debugCounters }
}

/// Counts the gate's observer calls.
final class ObserverCount: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [Bool] = []
    var calls: [Bool] { lock.withLock { _calls } }
    func add(_ active: Bool) { lock.withLock { _calls.append(active) } }
}

/// Polls until the condition holds or `seconds` pass, without failing: for a bounded look at "this does not
/// happen", whose result the caller asserts.
func soon(within seconds: TimeInterval, _ condition: @Sendable () -> Bool) async -> Bool {
    let deadline = Date() + seconds
    while !condition() {
        guard Date() < deadline else { return false }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return true
}
