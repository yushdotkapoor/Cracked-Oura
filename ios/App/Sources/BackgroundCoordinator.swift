// BackgroundCoordinator: when the app connects to each ring, runs a sync session and uploads, outside the
// wizard (design v3 G5 "When a pending connection exists", WP6d; amendment 1 G5-1 with amendment 3 C3-G5,
// amendment 14 G-5, amendment 15 G-5, amendment 16 G-5 rule 2, amendment 17 G-5 rules 3 to 5; amendment 19
// G-5 rules 3 and 10; amendment 21 section 1; amendment 23 sections 3 and 4 points 5, 6, 8; amendment 28
// section 7 point 11).
//
// The rules, all run on one serial executor (T rule 10: here one lock, so that each rule's test and its
// action are one step):
// - The next sync (fix of device run 1: no background sync in the 8 hours after it). A suspended app has no timers and may
//   get no refresh task for days, so while no ring is due and nothing runs, the ring with the earliest
//   `next_attempt_ms` has a delayed connect: iOS starts it then, and its connection wakes the app. It is armed
//   at the arming moments below and after each session or failed connect (`armNext`), so that a ring or an iOS that
//   misbehaves costs a bounded number of connects: not after a skipped session, and only once more for each
//   `next_attempt_ms` after a connect that came or failed before its time.
// - Arming (rule 3). Any other pending connect for a ring is armed only at an arming moment (launch, foreground,
//   the background refresh task, Bluetooth powered on, the gate cleared, a withdrawn wait, an upload that ends the
//   drain pause of a full outbox, and once at
//   `next_attempt_ms` after a session or a failed connect while the app still runs), and only when the gate
//   is clear, no `enterPairing()` waits, `Schedule.due` is true and no session of that ring runs or is
//   being started. `didConnect` and `didFailToConnect` never arm one.
// - `didConnect`: one session (`runSession`, not `fromPairing`), then `retryPending`, then an upload pass for
//   what the session sealed, inside one background task (design-app-6: a Bluetooth wake's batches reach the
//   server before the task ends, not at the next wake). A failed connect with no session running steps the
//   back-off (`afterConnectFailure`).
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
    /// `finishSoon` says true once the caller's background time ran out: this call's session then ends at its next
    /// safe point (WP-D2 rule E). No default: a drift of DrainEngine's signature must not compile into a call that
    /// asks nothing.
    func runSession(serial: String, fromPairing: Bool, finishSoon: @escaping @Sendable () -> Bool) async -> SessionOutcome
}

extension DrainEngine: RingSession {}

/// The rings' pending connects and connections, as the coordinator drives them. A pending connect stays
/// pending until the ring is in range; the links then report `didConnect`, or `didFailToConnect` when the
/// attempt fails. `arm` and `cancel` return at once and never call the coordinator from inside.
public protocol RingLinks: AnyObject, Sendable {
    /// Arms a pending connect to the ring, which iOS starts after `afterMs`.
    func arm(serial: String, peripheralId: String, afterMs: UInt64)
    /// Cancels the ring's pending connect, or the connection a pending connect made that no session or
    /// wizard took. A connection a session or the wizard took is theirs; this leaves it.
    func cancel(serial: String)
    /// The rings with a pending connect armed for at once.
    var pending: Set<String> { get }
    /// The rings with a pending connect armed for later (`afterMs` above 0).
    var delayed: Set<String> { get }
    /// The rings connected now.
    var connected: Set<String> { get }
}

public final class BackgroundCoordinator: @unchecked Sendable {
    /// What the owner can read on the phone (v3 WP6d: "checked through a debug counter").
    public struct DebugCounters: Equatable, Sendable {
        /// Pending connects now: 1 after a completed sync (the next one, delayed), 0 while the wizard holds the gate.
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

    /// Calls `fire` after `ms` milliseconds, if the app still runs then, unless the returned cancel is called first.
    public typealias Wake = @Sendable (_ ms: UInt64, _ fire: @escaping @Sendable () -> Void) -> @Sendable () -> Void

    private let state: StateStore
    private let gate: SessionGate
    private let links: RingLinks
    private let sessions: @Sendable (String) -> RingSession?
    private let clock: RingClock
    private let log: Log
    private let wake: Wake
    private let runTime: @Sendable (_ onExpiry: @escaping @Sendable () -> Void) async -> @Sendable () async -> Void
    private let retryPending: @Sendable (String) async -> Void
    private let upload: @Sendable () async -> Void
    private let drainEnded: @Sendable (String) -> Void
    /// The serial executor of T rule 10. Lock order: this one, then the gate's, the store's, the links'.
    private let lock = NSLock()
    // All below is guarded by `lock`.
    private var inFlight: [String: Int] = [:]
    private var observer: Int?
    private var counters = DebugCounters(pendingConnects: 0, connectedPeripherals: 0, sessionsInFlight: 0, armed: 0,
                                         connections: 0, failedConnects: 0, sessionsOk: 0, sessionsSkipped: 0,
                                         sessionsFailed: 0)
    private var tasks: [Int: Task<Void, Never>] = [:]
    private var nextTask = 0
    /// The tasks whose `runSession` call has not returned (for the expiry's log line), and the tasks whose
    /// background time ran out: each task's session reads only its own (WP-D2 review round 2).
    private var sessionTasks: Set<Int> = []
    private var expiredTasks: Set<Int> = []
    /// Each ring's latest armed connect: the delay iOS was given, and the monotonic clock then.
    private var armedLast: [String: (afterMs: UInt64, at: MonoReading?)] = [:]
    /// The next attempt for which a ring's connect came or failed early and one more was armed: no second one for it.
    private var rearmedFor: [String: UInt64] = [:]
    /// The cancel of each ring's one timer (`setTimer`).
    private var timers: [String: @Sendable () -> Void] = [:]

    /// `sessions` gives a ring's session runner (nil: the ring cannot sync, and its link is cancelled).
    /// `runTime` begins a background task and returns, once it has begun, its end (`RunTime.begin`); its
    /// `onExpiry` runs if the task's time runs out first.
    /// `drainEnded`: a session of the ring has ended and its slot is free (LIVE-5 review F6: live tries again at once).
    /// `retryPending` is `PairingFlow.retryPending` (R11 and R15 retries), run after each session that was
    /// not skipped. `upload` is one upload pass (`Uploader.uploadPass`), run after them in the same background
    /// task. `wake` defaults to a task sleeping on `clock`.
    public init(state: StateStore, gate: SessionGate, links: RingLinks, clock: RingClock, log: Log,
                sessions: @escaping @Sendable (String) -> RingSession?,
                runTime: @escaping @Sendable (_ onExpiry: @escaping @Sendable () -> Void) async -> @Sendable () async -> Void = { _ in {} },
                retryPending: @escaping @Sendable (String) async -> Void = { _ in },
                upload: @escaping @Sendable () async -> Void = {},
                drainEnded: @escaping @Sendable (String) -> Void = { _ in },
                wake: Wake? = nil) {
        self.state = state
        self.gate = gate
        self.links = links
        self.clock = clock
        self.log = log
        self.sessions = sessions
        self.runTime = runTime
        self.retryPending = retryPending
        self.upload = upload
        self.drainEnded = drainEnded
        self.wake = wake ?? { ms, fire in
            let timer = Task {
                await clock.sleep(ms: ms)   // returns at once when cancelled
                if !Task.isCancelled { fire() }
            }
            return { timer.cancel() }
        }
    }

    deinit {
        if let observer { gate.removeObserver(observer) }
    }

    public var debugCounters: DebugCounters {
        lock.withLock {
            var now = counters
            now.pendingConnects = links.pending.count + links.delayed.count
            now.connectedPeripherals = links.connected.count
            now.sessionsInFlight = inFlight.values.reduce(0, +)
            return now
        }
    }

    // MARK: Arming moments

    /// The launch moment: registers with the gate (once) and re-checks rule 3 for every ring. A force-quit
    /// app re-arms here according to `due`.
    public func start() {
        lock.withLock {
            if observer == nil { observer = gate.addObserver { [weak self] active in self?.gateChanged(active) } }
        }
        recheckArming()
    }

    /// Re-checks rule 3 for every ring: the foreground, the background refresh task, Bluetooth powered on,
    /// and the call WP6c makes when `PairingFlow.run` returns `.stopped(at: .syncWait, …)` (a withdrawn
    /// wait calls no observer; A28 section 7 point 11).
    public func recheckArming() {
        lock.withLock { armAll() }
    }

    /// LIVE-5 review F1: a live session took the ring's slot and cancelled its connect (RingLive), which was the one wake
    /// at the ring's next attempt while the app is in front. A sync due now takes the ring back at once (`arm` yields
    /// live: also when a connect for now was armed between RingLive's check and the slot); else a timer re-checks at
    /// the next attempt and does then. So live never delays a drain beyond the moment it falls due.
    public func liveTookRing(serial: String) {
        lock.withLock {
            guard let state = try? state.read() else { return }
            arm(serial, state)
            setTimer(serial)
        }
    }

    /// The earliest next attempt of the rings: when the background refresh task should next run. A
    /// `next_attempt_ms` a clock corrected backwards left far ahead counts as now (`Schedule.waitMs`).
    public func nextWakeMs() -> UInt64? {
        let now = clock.nowMs()
        return (try? state.read())?.rings.values.map { Schedule.waitMs($0, nowMs: now) == 0 ? min($0.nextAttemptMs, now) : $0.nextAttemptMs }.min()
    }

    // MARK: Events of the links

    /// How early a delayed connect may come, though never before half its delay: one that comes at once, as from an
    /// iOS that ignores the delay, is always early, so connects cannot follow each other without a pause.
    static let earlyMs: UInt64 = 60_000

    /// Under the lock: whether the ring's connect came, or failed, before the time it was armed for. Measured on the
    /// monotonic clock, as the phone's time may have been set meanwhile. One armed for now is never early.
    private func early(_ serial: String, _ ring: RingState) -> Bool {
        guard let armed = armedLast[serial], armed.afterMs > 0 else { return false }
        var left = Schedule.waitMs(ring, nowMs: clock.nowMs())
        if let at = armed.at, let waited = clock.monotonic()?.elapsedMs(since: at) {
            left = armed.afterMs - min(waited, armed.afterMs)
        }
        return left > min(Self.earlyMs, armed.afterMs / 2)
    }

    /// Under the lock, after an early connect or failure: one more connect for the same next attempt, as a suspended app
    /// has nothing else to wake it. After a second early one only the timer and the arming moments try again.
    private func armOnceMore(_ serial: String, _ ring: RingState) {
        setTimer(serial)
        guard rearmedFor[serial] != ring.nextAttemptMs else { return }
        rearmedFor[serial] = ring.nextAttemptMs
        armNext()
    }

    /// The system connected a ring that had a pending connect: one session, then `retryPending`.
    public func didConnect(serial: String) {
        lock.withLock {
            counters.connections += 1
            if inFlight[serial] == nil, !gate.sessionRunning(serial: serial), let ring = (try? state.read())?.rings[serial],
               early(serial, ring) {
                links.cancel(serial: serial)
                log.note("background", "connected before the next attempt: link cancelled")
                armOnceMore(serial, ring)
                return
            }
            inFlight[serial, default: 0] += 1
            nextTask += 1
            let id = nextTask
            sessionTasks.insert(id)   // until its `runSession` returns
            tasks[id] = Task { await self.session(serial, task: id) }
            log.note("background", "connected: session started")
        }
    }

    /// A pending connect failed. Counted once (C3-G5): only when no session of that ring runs. One that failed before
    /// its time (a late answer to an earlier cancel, an identifier iOS does not know, a delay it ignored) was no
    /// attempt and steps no back-off.
    public func didFailToConnect(serial: String) {
        lock.withLock {
            counters.failedConnects += 1
            guard inFlight[serial] == nil, !gate.sessionRunning(serial: serial) else {
                log.note("background", "connect failed")
                return
            }
            if let ring = (try? state.read())?.rings[serial], early(serial, ring) {
                log.note("background", "connect failed before the next attempt")
                armOnceMore(serial, ring)
                return
            }
            log.note("background", "connect failed")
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
            armNext()
        }
    }

    // MARK: Rules

    /// One session, its `retryPending` and an upload pass, inside a background task that has begun before
    /// the session starts (C3-G5; WP6d review finding 3) and is ended after them, whatever the outcome.
    private func session(_ serial: String, task id: Int) async {
        let session = sessions(serial)
        // Rule E (WP-D2): on expiry the session ends at its next safe point, not mid-fetch with an error. Only this
        // task's own session, also when it has not started yet: the ring's engine is shared with the wizard and
        // other tasks.
        let endRunTime = await runTime { [self] in
            let running = lock.withLock {
                expiredTasks.insert(id)
                return sessionTasks.contains(id)
            }
            log.note("background", running ? "expiry: the session will finish at the next safe point" : "expiry: no session was running")
        }
        await runOnce(serial, session, task: id)
        drainEnded(serial)
        await upload()
        await endRunTime()
        lock.withLock {
            tasks[id] = nil
            expiredTasks.remove(id)
        }
    }

    private func runOnce(_ serial: String, _ session: RingSession?, task id: Int) async {
        if session == nil { log.note("background", "skipped: no drain engine for this ring") }
        let finishSoon: @Sendable () -> Bool = { [self] in lock.withLock { expiredTasks.contains(id) } }
        let outcome = await session?.runSession(serial: serial, fromPairing: false, finishSoon: finishSoon) ?? .skipped(.other)
        let cancelled: Bool = lock.withLock {
            sessionTasks.remove(id)
            inFlight[serial, default: 1] -= 1
            if inFlight[serial] == 0 { inFlight[serial] = nil }
            switch outcome {
            case .ok: counters.sessionsOk += 1
            case .skipped: counters.sessionsSkipped += 1
            case .latched, .error: counters.sessionsFailed += 1
            }
            setTimer(serial)
            // A skipped session moved no next attempt, so it arms none.
            guard case .skipped = outcome else {
                armNext()   // while the background task still runs: the app may be suspended right after it
                return false
            }
            // Rule 4: a skipped session leaves no link up that no session or wizard owns.
            guard inFlight[serial] == nil, !gate.sessionRunning(serial: serial),
                  gate.pairingSerial != serial else { return false }
            links.cancel(serial: serial)
            return true
        }
        // The drain logs how its session ended, or why it was skipped or latched (audit gap-g4-5); this adds
        // only the cancel.
        if cancelled { log.note("background", "link cancelled after a skipped session") }
        if case .skipped = outcome { return }
        await retryPending(serial)
    }

    /// Rule 5 with the release step.
    private func gateChanged(_ active: Bool) {
        let count: Int = lock.withLock {
            if active {
                let pending = links.pending.union(links.delayed).sorted()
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
        for serial in state.rings.keys.sorted() {
            // A delayed connect whose time has come, by "Sync now" or because iOS did not start it, is made anew.
            if Schedule.due(state, serial: serial, nowMs: clock.nowMs()), links.delayed.contains(serial) { links.cancel(serial: serial) }
            arm(serial, state)
        }
        armNext()
    }

    /// Under the lock: the delayed connect of the ring whose next attempt is the earliest still to come. Only while
    /// nothing else is armed, connected or running: the app's Bluetooth holds one link at a time.
    private func armNext() {
        guard links.pending.isEmpty, links.delayed.isEmpty, links.connected.isEmpty, inFlight.isEmpty,
              let state = try? state.read() else { return }
        let now = clock.nowMs()
        let next = state.rings.filter { gateAllows($0.key) && Schedule.mayArm(state, serial: $0.key) && Schedule.waitMs($0.value, nowMs: now) > 0 }
            .min { ($0.value.nextAttemptMs, $0.key) < ($1.value.nextAttemptMs, $1.key) }
        guard let (serial, ring) = next else { return }
        armConnect(serial, ring, afterMs: Schedule.waitMs(ring, nowMs: now))
    }

    /// Under the lock: rule 3 for one ring. The gate changes under its own lock, not this one, so its half
    /// of rule 3 is read again once the connect is armed: a wait, a pairing or a session that began in
    /// between withdraws it at once, and it never counts as armed (WP6d review finding 1).
    private func arm(_ serial: String, _ state: AppState) {
        let now = clock.nowMs()
        // LIVE-5: live runs whenever the app is in front; a sync that is due takes the ring from it at once (it stops
        // with its OFF and restore), and its end re-checks the arming (RingLive). Nothing when no live session runs.
        if Schedule.due(state, serial: serial, nowMs: now), inFlight[serial] == nil, !gate.pairingActive, !gate.pairingWaits,
           gate.sessionRunning(serial: serial) {
            gate.yieldLive(serial: serial)
        }
        if gateAllows(serial), Schedule.mayArm(state, serial: serial), let ring = state.rings[serial] {
            let waitS = (Schedule.waitMs(ring, nowMs: now) + 999) / 1000
            if waitS > 0 { log.note("background", "not due: the next attempt is in \(waitS) s") }
        }
        guard gateAllows(serial), Schedule.due(state, serial: serial, nowMs: now),
              inFlight[serial] == nil, let ring = state.rings[serial],
              !links.pending.contains(serial), !links.delayed.contains(serial), !links.connected.contains(serial)
        else { return }
        for other in links.delayed { links.cancel(serial: other) }   // it would hold the app's one link
        armConnect(serial, ring, afterMs: 0)
    }

    private func armConnect(_ serial: String, _ ring: RingState, afterMs: UInt64) {
        armedLast[serial] = (afterMs, clock.monotonic())
        links.arm(serial: serial, peripheralId: ring.peripheralId, afterMs: afterMs)
        guard gateAllows(serial) else {
            links.cancel(serial: serial)
            log.note("background", "connect withdrawn: the gate changed while it was armed")
            return
        }
        counters.armed += 1
        log.note("background", afterMs == 0 ? "armed a connect" : "armed a connect in \((afterMs + 999) / 1000) s")
    }

    private func gateAllows(_ serial: String) -> Bool {
        !gate.pairingActive && !gate.pairingWaits && !gate.sessionRunning(serial: serial)
    }

    /// Under the lock: once at the ring's `next_attempt_ms`, if that is still to come, re-check rule 3 for
    /// it (a1 G5-1). It leaves the ring's delayed connect alone: after a suspension it fires just as that connect wakes
    /// the app. One timer per ring (delta review N2): a later one replaces the earlier, which is cancelled, as each reads
    /// the ring's next attempt anew; so live's every start (`liveTookRing`) leaves one sleeping task, not one more.
    private func setTimer(_ serial: String) {
        let now = clock.nowMs()
        guard let ring = (try? state.read())?.rings[serial] else { return }
        let wait = Schedule.waitMs(ring, nowMs: now)
        guard wait > 0 else { return }
        timers.removeValue(forKey: serial)?()   // one that fires all the same only re-checks, as any arming moment
        timers[serial] = wake(wait) { [weak self] in self?.timerFired(serial) }
    }

    private func timerFired(_ serial: String) {
        lock.withLock {
            guard let state = try? state.read() else { return }
            arm(serial, state)
        }
    }

    /// Tests only: returns once every session the coordinator started has ended.
    func idle() async {
        while let next = lock.withLock({ tasks.values.first }) { await next.value }
    }
}

// MARK: - The background task around a session

/// UIApplication's `beginBackgroundTask` and `endBackgroundTask` (AppDelegate), main-actor bound as UIKit is.
@MainActor public protocol BackgroundTaskCalls: AnyObject, Sendable {
    /// Begins a background task and returns its identifier. `expiry` runs on the main actor if the task's
    /// time runs out before it is ended.
    func beginTask(expiry: @escaping @MainActor @Sendable () -> Void) -> Int
    func endTask(_ id: Int)
}

/// One background task around one session (C3-G5: the session runs "inside beginBackgroundTask"). `begin`
/// returns once the task has begun on the main actor, so before the session starts; it is ended once, by
/// the session's end or by its expiry, whichever comes first.
@MainActor public final class RunTime {
    private let calls: BackgroundTaskCalls
    /// Nil once ended.
    private var id: Int?

    private init(_ calls: BackgroundTaskCalls) { self.calls = calls }

    /// Begins the task and returns its end. `onExpiry` runs, before the task is ended, if its time runs out.
    public nonisolated static func begin(_ calls: BackgroundTaskCalls,
                                         onExpiry: @escaping @Sendable () -> Void = {}) async -> @Sendable () async -> Void {
        let task = await MainActor.run { () -> RunTime in
            let task = RunTime(calls)
            task.id = calls.beginTask {
                if task.id != nil { onExpiry() }
                task.end()
            }
            return task
        }
        return { await task.end() }
    }

    func end() {
        guard let id else { return }
        self.id = nil
        calls.endTask(id)
    }
}

/// The end of one background refresh task (AppDelegate; app-sync-4, review A-1): `complete` (iOS's
/// `setTaskCompleted`) runs exactly once, from whichever comes first: the upload pass's end, or the task's
/// expiry, which completes it at once.
///
/// Expiry stops the wait and cancels nothing. The pass waited for is `kick()`'s queued one, which the
/// `sealed()` kicks may have joined too: a cancel would leave their batches until the next kick. A cancel
/// would not shorten the wait either, since the queued pass waits for the running one (AsyncGate.acquire
/// does not see cancellation).
public final class RefreshTaskEnd: @unchecked Sendable {
    private let upload: Task<Void, Never>?
    private let lock = NSLock()
    /// Nil once called.
    private var complete: (@Sendable (_ success: Bool) -> Void)?

    public init(waitingFor upload: Task<Void, Never>?, complete: @escaping @Sendable (_ success: Bool) -> Void) {
        self.upload = upload
        self.complete = complete
    }

    /// The task's time ran out: completes it as failed now, unless it is complete. True if this call completed it.
    @discardableResult public func expire() -> Bool { finish(success: false) }

    /// Waits for the upload pass, then completes the task as successful unless it expired first. True if this
    /// call completed it.
    @discardableResult public func run() async -> Bool {
        await upload?.value
        return finish(success: true)
    }

    private func finish(success: Bool) -> Bool {
        let complete: (@Sendable (Bool) -> Void)? = lock.withLock {
            defer { self.complete = nil }
            return self.complete
        }
        complete?(success)
        return complete != nil
    }
}

// MARK: - The links over Bluetooth

/// One ring's transport as the app hands it to the ring's `DrainEngine` (and `PairingFlow`): the ring's
/// `BLETransport` plus the pending connect the coordinator arms on it. The pending connect is the
/// transport's own `connect()`, which CoreBluetooth keeps pending until the ring is in range. The connection
/// it makes goes to the first `connect()` after it, which then returns at once.
///
/// Every cleanup here ends the base's attempt that made the link it cleans up, never the base's current one
/// (WP6d review finding 2): a late pending connect cannot end a link the wizard or a session made since.
public final class LinkedTransport: RingTransport, @unchecked Sendable {
    enum Phase: Equatable { case idle, pending, armed, taken }

    /// How long an owner's connect waits for a cancelled pending connect to let go of the link: the drain's
    /// 30 s connect timeout. Then it fails as a connect does (the wizard stops at R13 as on a timeout).
    static let cleanupWaitMs: UInt64 = 30_000

    let base: BLETransport
    private let log: Log
    private let clock: RingClock
    private let lock = NSLock()
    // All below is guarded by `lock`. Lock order: this one, then the base's.
    private var phase = Phase.idle
    /// The latest pending connect was armed for later.
    private var later = false
    /// Bluetooth came on while that connect still counted as pending, so the arming moment passed it over.
    private var missedPowerOn = false
    /// Moves on with every change of owner, so that a pending connect that completes late knows it was
    /// cancelled.
    private var link = 0
    /// The base's attempt that made the link of `.armed` and `.taken`: the link is up while it is current.
    private var attempt: UInt64 = 0
    /// Pending connects made, and how many have ended. They end in the order they were made: each waits for
    /// the one before it to end, so that it never finds that one's link busy.
    private var armsMade = 0
    private var armsEnded = 0
    /// Connects waiting until `armsEnded` reaches `upTo`, by id; and ids given up on before they waited.
    private var waiters: [Int: (upTo: Int, wake: CheckedContinuation<Bool, Never>)] = [:]
    private var lastWaiter = 0
    private var givenUp: Set<Int> = []
    /// The latest pending connect, cancelled with it (`BLETransport`'s cancel handler ends its attempt).
    private var armTask: Task<Void, Never>?

    init(base: BLETransport, log: Log, clock: RingClock) {
        self.base = base
        self.log = log
        self.clock = clock
    }

    var current: Phase { lock.withLock { settled() } }

    /// Whether a pending connect was armed for later; nil when none is pending.
    var pendingForLater: Bool? { lock.withLock { settled() == .pending ? later : nil } }

    /// How many connects wait now for earlier pending connects to end: the tests' signal that a connect has
    /// reached that wait.
    var waitingForPendingConnects: Int { lock.withLock { waiters.count } }

    /// Pending connects that have not ended yet.
    var pendingConnectsRunning: Int { lock.withLock { armsMade - armsEnded } }

    /// Under the lock: the phase, where a link that was lost counts as gone, also when its owner does not
    /// call `disconnect()` after it (the wizard after a lost link).
    private func settled() -> Phase {
        if phase == .armed || phase == .taken, base.currentAttempt != attempt { phase = .idle }
        return phase
    }

    /// Bluetooth is on: called before the arming moment that goes with it.
    func poweredOn() {
        lock.withLock { if settled() == .pending { missedPowerOn = true } }
    }

    /// Starts a pending connect unless one is pending or the ring is connected. `ready` is called when it
    /// connects; `failed` when it fails, except by a cancel, Bluetooth being off or the link being busy
    /// (`BLECentral` holds one link at a time), which are not the ring's failures. `backOn` is called when it ended
    /// with Bluetooth, which came on again before that was seen: at most once for each time it comes on.
    func arm(afterMs: UInt64, ready: @escaping @Sendable () -> Void, failed: @escaping @Sendable () -> Void,
             backOn: @escaping @Sendable () -> Void) {
        lock.withLock {
            guard settled() == .idle else { return }
            phase = .pending
            later = afterMs > 0
            missedPowerOn = false
            link += 1
            armsMade += 1
            let mine = link, ticket = armsMade
            armTask = Task {
                _ = await armsEnd(upTo: ticket - 1, as: newWaiter())
                await connectPending(mine, afterMs: afterMs, ready: ready, failed: failed, backOn: backOn)
                endArm(ticket)
            }
        }
    }

    /// The pending connect of link `mine`.
    private func connectPending(_ mine: Int, afterMs: UInt64, ready: @Sendable () -> Void, failed: @Sendable () -> Void,
                                backOn: @Sendable () -> Void) async {
        let made: UInt64
        do {
            made = try await base.connectAttempt(afterMs: afterMs)
        } catch {
            let (ours, missed): (Bool, Bool) = lock.withLock {
                guard link == mine else { return (false, false) }
                phase = .idle
                return (true, missedPowerOn)
            }
            guard ours else { return }
            switch error {
            case BLEError.busy: log.note("background", "connect not armed: the link is busy")
            case BLEError.bluetoothUnavailable:
                log.note("background", "connect not armed: Bluetooth is off")
                if missed { backOn() }
            default: failed()
            }
            return
        }
        let ours: Bool = lock.withLock {
            guard link == mine else { return false }
            phase = .armed
            attempt = made
            return true
        }
        if ours { return ready() }
        // Cancelled while the connect was completing: end that attempt, never a later link.
        base.disconnect(attempt: made)
        log.note("background", "stale connect ended")
    }

    /// Cancels the pending connect, or ends the connection it made that nobody took, before it returns.
    /// A taken one is left.
    func cancelArmed() {
        lock.withLock {
            switch settled() {
            case .pending:
                phase = .idle
                link += 1
                armTask?.cancel()   // ends that attempt only (BLETransport's cancel handler)
            case .armed:
                phase = .idle
                link += 1
                base.disconnect(attempt: attempt)
            case .idle, .taken:
                break
            }
        }
    }

    public func connect() async throws {
        let adopted: Bool = lock.withLock {
            guard settled() == .armed else { return false }
            phase = .taken
            return true
        }
        if adopted { return }
        let made: UInt64
        do {
            made = try await base.connectAttempt()
        } catch BLEError.busy {
            // A pending connect cancelled as it completed may still hold its link (the gate's cancel came
            // first): wait, bounded, for the pending connects made so far to end, then try once more (WP6d
            // delta review). A live pending connect is not waited for.
            let upTo: Int? = lock.withLock { phase == .pending ? nil : armsMade }
            guard let upTo, await armsEnd(upTo: upTo, withinMs: Self.cleanupWaitMs) else {
                try Task.checkCancellation()
                throw BLEError.busy
            }
            made = try await base.connectAttempt()
        }
        lock.withLock {
            phase = .taken
            attempt = made
            link += 1
        }
    }

    // MARK: Waiting for pending connects to end

    private func newWaiter() -> Int {
        lock.withLock {
            lastWaiter += 1
            return lastWaiter
        }
    }

    /// Waits until the first `count` pending connects have ended (true), or until `giveUp(id)` (false).
    private func armsEnd(upTo count: Int, as id: Int) async -> Bool {
        await withCheckedContinuation { (wake: CheckedContinuation<Bool, Never>) in
            let now: Bool? = lock.withLock {
                if armsEnded >= count { return true }
                if givenUp.remove(id) != nil { return false }
                waiters[id] = (count, wake)
                return nil
            }
            if let now { wake.resume(returning: now) }
        }
    }

    /// The same, but false once `ms` have passed on the clock or the caller is cancelled (`withConnection`'s
    /// connect timeout).
    private func armsEnd(upTo count: Int, withinMs ms: UInt64) async -> Bool {
        let id = newWaiter()
        let timer = Task { [clock] in
            await clock.sleep(ms: ms)
            giveUp(id)
        }
        let ended = await withTaskCancellationHandler { await armsEnd(upTo: count, as: id) } onCancel: { giveUp(id) }
        timer.cancel()
        await timer.value
        lock.withLock { _ = givenUp.remove(id) }   // the timer's give-up after the end
        return ended
    }

    private func giveUp(_ id: Int) {
        let wake: CheckedContinuation<Bool, Never>? = lock.withLock {
            if let waiter = waiters.removeValue(forKey: id) { return waiter.wake }
            givenUp.insert(id)
            return nil
        }
        wake?.resume(returning: false)
    }

    /// Pending connect `ticket` has ended: wakes the connects that waited for it.
    private func endArm(_ ticket: Int) {
        let woken: [CheckedContinuation<Bool, Never>] = lock.withLock {
            armsEnded = ticket
            let due = waiters.filter { $0.value.upTo <= ticket }
            for id in due.keys { waiters[id] = nil }
            return due.values.map(\.wake)
        }
        woken.forEach { $0.resume(returning: true) }
    }

    /// The owner's: ends whatever the base holds, a connect still pending included (`withConnection`'s
    /// connect timeout).
    public func disconnect() async {
        lock.withLock {
            phase = .idle
            link += 1
        }
        await base.disconnect()
    }

    public func write(_ bytes: [UInt8]) async throws { try await base.write(bytes) }

    public func notifications() -> AsyncStream<[UInt8]> { base.notifications() }

    public var lastAttErrorWasInsufficientSecurity: Bool { base.lastAttErrorWasInsufficientSecurity }
}

/// `RingLinks` over the app's `BLECentral`: one `LinkedTransport` per ring (a14 G-4), the same one the
/// ring's `DrainEngine` uses. `BLECentral` lets one transport hold the link at a time, so on the phone a
/// second ring cannot have a pending connect while the first has one (it is armed at a later moment).
public final class BLERingLinks: RingLinks, @unchecked Sendable {
    private let central: BLECentral
    private let log: Log
    private let clock: RingClock
    private let lock = NSLock()
    private var rings: [String: LinkedTransport] = [:]
    private weak var coordinator: BackgroundCoordinator?

    /// `clock` bounds a connect's wait for a cancelled pending connect (`LinkedTransport.cleanupWaitMs`).
    public init(central: BLECentral, log: Log, clock: RingClock = SystemClock()) {
        self.central = central
        self.log = log
        self.clock = clock
        central.onPoweredOn { [weak self] in
            guard let self else { return }
            for ring in lock.withLock({ self.rings }).values { ring.poweredOn() }
            recheckArming()
        }
    }

    /// Where the links report `didConnect`, `didFailToConnect` and Bluetooth powered on.
    func report(to coordinator: BackgroundCoordinator) { lock.withLock { self.coordinator = coordinator } }

    private func reportTo() -> BackgroundCoordinator? { lock.withLock { coordinator } }

    /// An arming moment.
    func recheckArming() { reportTo()?.recheckArming() }

    /// The ring's one transport, for its `DrainEngine` and its `PairingFlow`.
    public func transport(serial: String, peripheralId: String) -> LinkedTransport {
        let (made, replaced): (LinkedTransport, LinkedTransport?) = lock.withLock {
            let old = rings[serial]
            if let old, old.base.peripheralId?.lowercased() == peripheralId.lowercased() { return (old, nil) }
            let made = LinkedTransport(base: central.transport(peripheralId: peripheralId, log: log), log: log,
                                       clock: clock)
            rings[serial] = made
            return (made, old)
        }
        replaced?.cancelArmed()
        return made
    }

    public func arm(serial: String, peripheralId: String, afterMs: UInt64) {
        transport(serial: serial, peripheralId: peripheralId).arm(
            afterMs: afterMs,
            ready: { [weak self] in self?.reportTo()?.didConnect(serial: serial) },
            failed: { [weak self] in self?.reportTo()?.didFailToConnect(serial: serial) },
            backOn: { [weak self] in self?.recheckArming() })
    }

    public func cancel(serial: String) {
        lock.withLock { rings[serial] }?.cancelArmed()
    }

    /// Lets go of the ring's link unless it has a connection or a pending connect: its base transport then
    /// goes once nothing else holds it, so a scan that finds the same identifier can make it the ring's.
    func dropIdle(serial: String) {
        guard let link = lock.withLock({ rings[serial] }), link.current == .idle else { return }
        lock.withLock { if rings[serial] === link { rings[serial] = nil } }
    }

    public var pending: Set<String> { serials { $0.pendingForLater == false } }
    public var delayed: Set<String> { serials { $0.pendingForLater == true } }
    public var connected: Set<String> { serials { [.armed, .taken].contains($0.current) } }

    private func serials(_ which: (LinkedTransport) -> Bool) -> Set<String> {
        Set(lock.withLock { rings }.filter { which($0.value) }.keys)
    }
}

// MARK: - The app's one set of services

extension StateStore: UploadPauseClearing {}

/// The outbox as the uploader reads it: the store's entries and answers, the files read through the same
/// `FileStore` the store writes them with.
struct StateOutbox: UploadOutbox {
    let state: StateStore
    let files: FileStore
    /// An upload made room in a full outbox, which had paused the sync: an arming moment.
    var pauseCleared: @Sendable () -> Void = {}
    /// SYNC-PROGRESS: after each saved answer.
    var progress: SyncProgressBoard?

    func read() throws -> AppState { try state.read() }
    func uploadable(nowMs: UInt64) throws -> [OutboxEntry] { try state.uploadable(nowMs: nowMs) }
    /// Nil when the file is missing (`FileStore.read` of a missing file).
    func batchBody(_ entry: OutboxEntry) throws -> [UInt8]? { try files.read(state.path(of: entry)) }
    func recordUploadResult(batchId: String, action: UploadAction, newCount: Int?, nowMs: UInt64) throws -> AppState {
        let paused = (try? state.read())?.drainPause != nil
        let after = try state.recordUploadResult(batchId: batchId, action: action, newCount: newCount, nowMs: nowMs)
        if paused, after.drainPause == nil { pauseCleared() }
        progress?.upload(waiting: StateStore.uploadable(after, nowMs: nowMs), taken: action == .done ? batchId : nil)
        return after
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
        /// Begins a background task and returns, once it has begun, its end (`RunTime.begin`).
        public var runTime: @Sendable (_ onExpiry: @escaping @Sendable () -> Void) async -> @Sendable () async -> Void
        /// The file `log` also writes to, which the owner can send to the server; nil in the scripted run.
        public var syncLog: SyncLogFile?
        /// The wizard's `KEYED_PROBE_REPLY`: the shipped value, but the scripted ring's (`-scriptedFakes`).
        public var keyedProbeReply = KEYED_PROBE_REPLY

        public init(files: FileStore, directory: String, keychain: KeychainStore, accounts: KeychainAccountListing,
                    identities: IdentityKeychain, connections: ConnectionFactory, cipher: BlockCipher,
                    digest: RingDigest, clock: RingClock, zone: TimeZoneProvider, ids: IDSource, notifier: Notifier,
                    log: Log, appInfo: (app: String, os: String, model: String), central: BLECentral,
                    runTime: @escaping @Sendable (_ onExpiry: @escaping @Sendable () -> Void) async -> @Sendable () async -> Void) {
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
    /// SYNC-PROGRESS: the running sync's phase, set by the engines and the upload after a session; the Today strip reads it.
    public let progress = SyncProgressBoard()
    public let credentials: CredentialStore
    public let uploader: Uploader
    public let links: BLERingLinks
    public private(set) var coordinator: BackgroundCoordinator!
    private let lock = NSLock()
    private var engines: [String: (transport: LinkedTransport, engine: DrainEngine)] = [:]
    private var pairingRetry: (@Sendable (String) async -> Void)?
    private var drainEndedHook: (@Sendable (String) -> Void)?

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
        links = BLERingLinks(central: parts.central, log: parts.log, clock: parts.clock)
        uploader = Uploader(outbox: StateOutbox(state: state, files: parts.files, pauseCleared: { [links] in links.recheckArming() },
                                                  progress: progress),
                            servers: CurrentCredentialsServer(credentials: credentials, connections: parts.connections),
                            clock: parts.clock, log: parts.log)
        coordinator = BackgroundCoordinator(
            state: state, gate: gate, links: links, clock: parts.clock, log: parts.log,
            sessions: { [weak self] serial in self?.engine(serial: serial) }, runTime: parts.runTime,
            retryPending: { [weak self] serial in await self?.retryPending(serial) },
            upload: { [weak self] in await self?.uploadAfterSession() },
            drainEnded: { [weak self] serial in self?.drainEnded(serial) })
        links.report(to: coordinator)
    }

    func uploadAfterSession() async {
        progress.beginUpload()
        progress.upload(waiting: (try? state.uploadable(nowMs: parts.clock.nowMs())) ?? [])
        _ = await uploader.uploadPass()
        progress.endUpload()
    }

    /// Rule LINK item 3 (amendment 29 §5.10): before a wizard's flow scans for `serial`, the ring's armed
    /// connect is cancelled, its idle link let go and its engine forgotten, so that the scan can adopt the old
    /// identifier. A link with a connection (a session in flight) stays; the scan's connect then fails.
    public func releaseRing(serial: String) {
        links.cancel(serial: serial)
        links.dropIdle(serial: serial)
        lock.withLock { engines[serial] = nil }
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
                log: parts.log, appInfo: parts.appInfo, gate: gate, progress: progress))
            engines[serial] = (transport, engine)
            return engine
        }
    }

    /// `PairingFlow.retryPending(serial:)`, run after each background session (C3-G5). Set by WP6c.
    public func setRetryPending(_ retry: @escaping @Sendable (String) async -> Void) {
        lock.withLock { pairingRetry = retry }
    }

    /// LIVE-5 review F6: told when a background drain has ended (LiveModel.ringFreed, set by AppScreens).
    public func setDrainEnded(_ ended: @escaping @Sendable (String) -> Void) {
        lock.withLock { drainEndedHook = ended }
    }

    private func drainEnded(_ serial: String) {
        lock.withLock { drainEndedHook }?(serial)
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
    public func wake() -> Task<Void, Never> {
        coordinator.recheckArming()
        return uploader.kick()
    }
}
