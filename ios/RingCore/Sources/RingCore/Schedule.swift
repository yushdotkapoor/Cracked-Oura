// When a sync session may start (amendment 1 G5-1 as changed by amendment 3 C3-G5, amendment 14 G-5,
// amendment 15 G-5 and amendment 17 G-5). These are pure functions of the persisted state, so the rules are
// tested on Linux; the app (WP6d) calls them at the arming moments and arms a pending connection only when
// `due` is true, no session of that ring runs and the session gate is clear.

import Foundation

/// How one drain session ended (C3-G4).
public enum SessionOutcome: Equatable, Sendable {
    case ok
    /// Nothing was attempted; the reason says why, and whether the transport was touched.
    case skipped(SkipReason)
    case latched(reason: String)
    case error(reason: String)
}

/// How a session ended (WP-D2; the recovery design's CR4 check reads it): `DrainEngine.runSessionEnded`.
public enum SessionEnd: Equatable, Sendable {
    /// `ok` at the top of the ring's buffer: rule T closed the session, or a fetch at the top had nothing new and
    /// contradicted no earlier answer of the session (WP-D2 ruling R8': it rolled back no ACCEPT, lacked no record
    /// the first read from its start delivered, and followed no fetch that said bytes were left), and an ff there
    /// came after an `ok` fetch (ruling R9); and this session's own clock record (0x42) was delivered by a fetch no
    /// rollback took back (rulings R7, R7a'), so a ring that never logs the clock never ends caught up.
    case caughtUp
    /// `ok` below the top: a fetch was cut before a record to read again, or the fetch that ended the session
    /// contradicted an earlier answer (R8'), or was an ff at the session's first fetch (R9); or at a top this
    /// session's own clock record did not vouch for (R7). The next session reads on.
    case stoppedShort
    /// `ok` at the 200-pass limit.
    case passLimit
    /// `ok`, yielding to the wizard that waits (amendment 20 section 2).
    case yield
    /// `ok`, yielding because the background time ran out (WP-D2 rule E).
    case expiry
    /// `skipped`.
    case skipped
    /// `error` or `latched`.
    case error
}

/// Why a session was skipped (amendment 18 G-5 (d)). No rule reads it: it is for the log and the tests.
public enum SkipReason: Equatable, Sendable {
    /// The wizard holds the gate. `beginSession` refused: no transport call, no state change (amendment 17
    /// G-5 rule 1).
    case gateHeld
    /// `enterPairing()` is waiting for the running sessions. `beginSession` refused: no transport call, no
    /// state change (amendment 17 G-5 rule 1).
    case pairingWaits
    /// A session of this ring is running (`beginSession` refused; it tests this first), or this engine is
    /// running one (T G-5): that session owns the link. No transport call, no state change.
    case alreadyRunning
    /// A START row (a3:299-300): the state, the ring entry or the ring key cannot be read, or a sync latch or
    /// a drain pause is set. END(skipped): one `disconnect()` and nothing else (Project Agent ruling S1).
    case other
}

public enum ReconnectPolicy: Sendable {
    /// Disconnect after every session; the next one is armed by `Schedule.due` (G5-1).
    case disconnectAfterSync
    /// Stay connected and idle between syncs: the fallback of [M 20], not built.
    case parked
}

public let RECONNECT_POLICY: ReconnectPolicy = .disconnectAfterSync

public enum Schedule {
    /// After a completed sync the next one is due 3 hours later.
    static let afterOkMs: UInt64 = 3 * 3_600_000
    /// After the n-th failure in a row (n = 1, 2, 3, 4) the next attempt waits this long; from the fifth on,
    /// 3 hours (C3-G5: attempts at 0, 1, 6, 21 and 81 minutes, then one per 3 hours).
    static let failureDelaysMs: [UInt64] = [60_000, 5 * 60_000, 15 * 60_000, 60 * 60_000]

    /// A ring is paired when it has an entry and no wizard is open for it before its reconnect test passed:
    /// `wizard` is null, or belongs to another ring, or has `reconnect_ok` (amendment 14 G-5).
    public static func paired(_ state: AppState, serial: String) -> Bool {
        guard state.rings[serial] != nil else { return false }
        guard let wizard = state.wizard else { return true }
        return wizard.serial != serial || wizard.reconnectOk
    }

    /// Paired, no sync latch, no drain pause, and the ring's `next_attempt_ms` has come. Registration pending
    /// does not change it (a1 G5-1). The app also requires the session gate to be open (amendment 15 G-5);
    /// that is held in memory by `SessionGate`, not in the state.
    public static func due(_ state: AppState, serial: String, nowMs: UInt64) -> Bool {
        guard mayArm(state, serial: serial), let ring = state.rings[serial] else { return false }
        return waitMs(ring, nowMs: nowMs) == 0
    }

    /// `due` without the time: what must also hold for a connect that iOS starts only at `next_attempt_ms`.
    public static func mayArm(_ state: AppState, serial: String) -> Bool {
        paired(state, serial: serial) && state.syncLatch == nil && state.drainPause == nil
    }

    /// The time left until the ring's next attempt: 0 once `next_attempt_ms` has come, and also when it lies
    /// further ahead than any delay set here (3 hours), which only a phone clock corrected backwards gives
    /// (m-D8): that attempt is due now rather than after the size of the jump. The bound is `afterOkMs`, the
    /// longest delay `afterSession` and `afterConnectFailure` set (testEveryDelayTheScheduleSetsIsWithinTheBound).
    public static func waitMs(_ ring: RingState, nowMs: UInt64) -> UInt64 {
        guard ring.nextAttemptMs > nowMs, ring.nextAttemptMs - nowMs <= afterOkMs else { return 0 }
        return ring.nextAttemptMs - nowMs
    }

    /// Applied once at the end of every session (C3-G5): ok moves the next attempt 3 hours on and resets the
    /// back-off; an error (a lost link and a connect that threw included) steps the back-off; skipped and
    /// latched change nothing.
    public static func afterSession(_ ring: inout RingState, outcome: SessionOutcome, nowMs: UInt64) {
        switch outcome {
        case .ok:
            ring.retryStep = 0
            ring.nextAttemptMs = saturatingAdd(nowMs, afterOkMs)
        case .error:
            stepBack(&ring, nowMs: nowMs)
        case .skipped, .latched:
            break
        }
    }

    /// A `didFailToConnect` that arrives with no session running (C3-G5: a failure is counted once).
    public static func afterConnectFailure(_ ring: inout RingState, nowMs: UInt64) {
        stepBack(&ring, nowMs: nowMs)
    }

    /// The delay after the n-th failure in a row (n >= 1).
    static func failureDelayMs(step: Int) -> UInt64 {
        guard step >= 1 else { return failureDelaysMs[0] }
        return step <= failureDelaysMs.count ? failureDelaysMs[step - 1] : afterOkMs
    }

    private static func stepBack(_ ring: inout RingState, nowMs: UInt64) {
        // retry_step only selects a delay; it stops growing once it passes the table, so it cannot overflow.
        let last = failureDelaysMs.count + 1
        ring.retryStep = ring.retryStep >= last ? last : max(ring.retryStep, 0) + 1
        ring.nextAttemptMs = saturatingAdd(nowMs, failureDelayMs(step: ring.retryStep))
    }
}

/// `a + b`, or `UInt64.max` when the sum does not fit.
func saturatingAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
    let (sum, overflow) = a.addingReportingOverflow(b)
    return overflow ? .max : sum
}

/// The wizard's gate (amendment 17 G-5). While `PairingFlow.run` holds it, no background session starts for
/// any ring and the app arms no pending connection. Held in memory only: it ends with the app. One gate is
/// shared by the app's `DrainDependencies` (every ring's) and its `PairingFlow`.
///
/// It also keeps the sessions of one ring exclusive: it knows which rings have a session running, a second
/// session for such a ring does not start, and `enterPairing()` does not return while a session of any ring
/// runs. The gate is set only once none runs, so a background session never uses the transport while the
/// gate is set.
///
/// What the app (WP6d) does with it (G-5 rules 3 to 5 as amendment 21 section 1 gathers them; T rule 3;
/// amendment 23 sections 3 and 4 point 8):
/// - Arming: no pending connect while `pairingActive` or `pairingWaits` is true; otherwise one for a ring
///   only when `due` is true and `sessionRunning(serial:)` is false.
/// - After `.skipped` (whatever the reason) it cancels that peripheral's connection, unless a session for
///   that serial is running when it cancels or `pairingSerial` equals that serial. This holds while the gate
///   is set too.
/// - Its observer cancels every pending connect on `true`. On `false` (the release step) it cancels every
///   connected peripheral for which no `runSession` call is in flight and which is not `pairingSerial`,
///   then re-checks the arming rule for every ring.
/// - When a waiting `enterPairing()` returns `.withdrawn` (no observer is called), it re-checks the arming
///   rule for every ring.
public final class SessionGate: @unchecked Sendable {
    /// What `beginSession` decided.
    enum Begin: Equatable, Sendable {
        case started
        /// A session for this ring runs; it owns the link.
        case alreadyRunning
        /// The wizard holds the gate; the link may be the wizard's.
        case gateHeld
        /// A live session (LiveSession.swift) holds this ring's slot: the drain stops it first (`stopLive`).
        case liveRunning
        /// `enterPairing()` waits for the running sessions to end; no new one starts meanwhile. The wizard
        /// does not use the link yet.
        case pairingWaits
    }

    private let lock = NSLock()
    private var active = false
    private var serialInPairing: String?
    private var requests = 0
    private var running: Set<String> = []
    /// `enterPairing()` calls waiting for the running sessions to end, by call.
    private var waiters: [Int: CheckedContinuation<Wake, Never>] = [:]
    private var nextWaiter = 0
    private var observers: [Int: @Sendable (Bool) -> Void] = [:]
    private var nextObserver = 0
    /// The live session of each ring that runs one: how to stop it, and the `stopLive` calls waiting for its end.
    private var liveStops: [String: @Sendable (_ forPairing: Bool) -> Void] = [:]
    private var liveEnded: [String: [CheckedContinuation<Void, Never>]] = [:]

    public init() {}

    /// The result of `enterPairing()` (G-5 rule 8, amendment 23 section 2).
    public enum Entry: Sendable {
        /// This call set the gate, also when its task was cancelled afterwards. `PairingFlow.run` calls
        /// `leavePairing()` on every exit path.
        case entered
        /// The waiting task was cancelled: the request was withdrawn in the same locked step, no observer was
        /// called and the gate was not set. `run` exits without `leavePairing()` and sends nothing.
        case withdrawn
    }

    /// What a waiting `enterPairing()` is woken with.
    private enum Wake: Sendable {
        /// The last running session ended: look again (a session of the wizard may have started).
        case look
        /// The call's task was cancelled: its request is withdrawn (T G-5 rule 8).
        case withdrawn
        /// The gate is set; these observers are to be told.
        case set([@Sendable (Bool) -> Void])
    }

    /// True while the gate is set.
    public var pairingActive: Bool { lock.withLock { active } }

    /// The ring whose connection `PairingFlow.run` holds (T G-5 rule 6), and only that: nil when
    /// it holds none. The app leaves this ring's link up after a skip (rule 4).
    public var pairingSerial: String? { lock.withLock { serialInPairing } }

    /// Called by `PairingFlow.run` only: with the ring's serial when it takes the connection (R5, or R13 on
    /// a resume), and with nil at the hand-over before R16 and at every exit. `leavePairing()` also clears it.
    public func setPairingSerial(_ serial: String?) {
        lock.withLock { serialInPairing = serial }
    }

    /// True while an `enterPairing()` call is waiting for the running sessions to end. A background session
    /// then yields (G-5 rule 7, amendment 20 section 2), and the app arms no connect (T rule 3).
    public var pairingWaits: Bool { lock.withLock { requests > 0 } }

    /// True while a session for `serial` runs.
    public func sessionRunning(serial: String) -> Bool { lock.withLock { running.contains(serial) } }

    /// Sets the gate once no session runs and the gate is not set, and returns `.entered` then; a gate
    /// another call set is waited for until its `leavePairing()`. From the call on no new background
    /// session starts; a session already running is not interrupted and ends by the drain table's own
    /// rules. When the gate is set the observers are told (`true`) before this returns, so the app cancels
    /// every pending connect before the wizard uses the ring. Called at the start of `PairingFlow.run` and by
    /// a retry of R16. It waits for the sessions of every ring (amendment 17 G-5 rule 2).
    ///
    /// G-5 rule 8 (amendment 23 section 2): when the calling task is cancelled while this waits, the request
    /// is withdrawn in the same locked step, no observer is called, the gate is not set, and this returns
    /// `.withdrawn`. Once this call has set the gate it returns `.entered`, also when its task is cancelled
    /// afterwards. A task already cancelled when it calls this gets `.withdrawn` at once and never takes the
    /// gate, whether or not it would have waited.
    @discardableResult
    public func enterPairing() async -> Entry {
        let (id, lives): (Int, [@Sendable (Bool) -> Void]) = lock.withLock {
            requests += 1
            nextWaiter += 1
            return (nextWaiter, Array(liveStops.values))
        }
        for stop in lives { stop(true) }   // a live session gives way to the wizard as a drain does
        while true {
            let wake: Wake = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Wake, Never>) in
                    let now: Wake? = lock.withLock {
                        if Task.isCancelled {
                            requests -= 1
                            return .withdrawn
                        }
                        // A gate another call set is waited for like a running session: its holder's
                        // `leavePairing()` must not clear this call's gate (WP5b review minor).
                        guard running.isEmpty, !active else {
                            waiters[id] = continuation
                            return nil
                        }
                        // The request ends and the gate is set in one step, so no session starts in between.
                        requests -= 1
                        active = true
                        return .set(observers.sorted { $0.key < $1.key }.map(\.value))
                    }
                    if let now { continuation.resume(returning: now) }
                }
            } onCancel: {
                // Withdraws a registered wait; one not yet registered sees `Task.isCancelled` above.
                let continuation: CheckedContinuation<Wake, Never>? = lock.withLock {
                    guard let continuation = waiters.removeValue(forKey: id) else { return nil }
                    requests -= 1
                    return continuation
                }
                continuation?.resume(returning: .withdrawn)
            }
            switch wake {
            case .look:
                continue
            case .withdrawn:
                return .withdrawn
            case .set(let toTell):
                for observer in toTell { observer(true) }
                return .entered
            }
        }
    }

    /// Clears the gate and `pairingSerial`, and tells the observers (`false`) before it returns: the app
    /// re-checks the arming rule for every ring. A waiting `enterPairing()` then looks again.
    public func leavePairing() {
        let (toTell, waiting): ([@Sendable (Bool) -> Void], [CheckedContinuation<Wake, Never>]) = lock.withLock {
            serialInPairing = nil
            guard active else { return ([], []) }
            active = false
            defer { waiters = [:] }
            return (observers.sorted { $0.key < $1.key }.map(\.value), Array(waiters.values))
        }
        for observer in toTell { observer(false) }
        for continuation in waiting { continuation.resume(returning: .look) }
    }

    /// `handler` is called with the new `pairingActive` each time it changes, on the task that changed it
    /// and before `enterPairing()` returns or `leavePairing()` returns. The app's arming (WP6d) cancels its
    /// pending connects on `true` and re-checks `due` for every ring on `false` (amendment 15 G-5).
    @discardableResult
    public func addObserver(_ handler: @escaping @Sendable (_ pairingActive: Bool) -> Void) -> Int {
        lock.withLock {
            nextObserver += 1
            observers[nextObserver] = handler
            return nextObserver
        }
    }

    public func removeObserver(_ token: Int) {
        lock.withLock { observers[token] = nil }
    }

    /// START's first step (G-5 rule 1, V and T): registers a session for `serial`, or says why it does not
    /// start. One decision under the lock, so a session either registers before `enterPairing()` looks or
    /// sees its request. `DrainEngine.runSession` calls it first and, for `.started`, `endSession` on every
    /// path; nothing else does, so it is internal.
    func beginSession(serial: String, fromPairing: Bool) -> Begin {
        lock.withLock {
            // The built order, which amendment 20 section 3 accepts: this ring's running session, the gate, a
            // waiting `enterPairing()`. A `fromPairing` call skips the last two. No rule reads which refusal
            // applies when two do.
            if running.contains(serial) { return liveStops[serial] != nil ? .liveRunning : .alreadyRunning }
            if !fromPairing {
                if active { return .gateHeld }
                if requests > 0 { return .pairingWaits }
            }
            running.insert(serial)
            return .started
        }
    }

    /// A live session's start (LiveSession.swift): takes the ring's slot as a session does, so no drain and no wizard
    /// uses the link meanwhile, and keeps `stop`, which a drain (`stopLive`) or `enterPairing()` calls. Refused while
    /// a session of that ring runs, the gate is set or `enterPairing()` waits. `stop(true)`: for the wizard.
    func beginLive(serial: String, stop: @escaping @Sendable (_ forPairing: Bool) -> Void) -> Bool {
        lock.withLock {
            guard !running.contains(serial), !active, requests == 0 else { return false }
            running.insert(serial)
            liveStops[serial] = stop
            return true
        }
    }

    /// The end of a live session that `beginLive` started: frees the slot, then wakes the `stopLive` calls.
    func endLive(serial: String) {
        let waiting: [CheckedContinuation<Void, Never>] = lock.withLock {
            liveStops[serial] = nil
            return liveEnded.removeValue(forKey: serial) ?? []
        }
        endSession(serial: serial)
        for continuation in waiting { continuation.resume() }
    }

    /// Asks the ring's live session to stop and returns once it has ended (its OFF and restore sent, its link
    /// dropped); at once when none runs.
    func stopLive(serial: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let stop: (@Sendable (Bool) -> Void)? = lock.withLock {
                guard let stop = liveStops[serial] else { return nil }
                liveEnded[serial, default: []].append(continuation)
                return stop
            }
            if let stop { stop(false) } else { continuation.resume() }
        }
    }

    /// LIVE-5: a sync is due while the ring's live session holds its slot: asks that session to stop as a drain does
    /// (it ends as `.sync`, with its OFF and restore), without waiting. Nothing when no live session runs.
    public func yieldLive(serial: String) {
        lock.withLock { liveStops[serial] }?(false)
    }

    /// END of a session that `beginSession` started; wakes `enterPairing()` when none runs.
    func endSession(serial: String) {
        let waiting: [CheckedContinuation<Wake, Never>] = lock.withLock {
            running.remove(serial)
            guard running.isEmpty else { return [] }
            defer { waiters = [:] }
            return Array(waiters.values)
        }
        for continuation in waiting { continuation.resume(returning: .look) }
    }
}
