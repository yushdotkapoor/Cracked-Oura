// When a sync session may start (amendment 1 G5-1 as changed by amendment 3 C3-G5, amendment 14 G-5 and
// amendment 15 G-5). These are pure functions of the persisted state, so the rules are tested on Linux; the
// app (WP6d) calls them at the arming moments and arms a pending connection only when `due` is true and the
// session gate is open.

import Foundation

/// How one drain session ended (C3-G4).
public enum SessionOutcome: Equatable, Sendable {
    case ok
    /// Nothing was attempted. Skipped because the link is another's (a session of this ring runs, or the
    /// wizard holds the gate): no transport call (amendment 15 G-5). Skipped for any other reason (the state
    /// or the key could not be read, a latch or a drain pause is set, the wizard is waiting for the gate):
    /// one `disconnect()` and nothing else (Project Agent ruling S1; amendment 16 Z G-5 rule 1).
    case skipped
    case latched(reason: String)
    case error(reason: String)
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
        guard paired(state, serial: serial), state.syncLatch == nil, state.drainPause == nil,
              let ring = state.rings[serial]
        else { return false }
        return nowMs >= ring.nextAttemptMs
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

/// While `PairingFlow.run` holds it, no background session starts (amendment 14 G-5) and the app arms no
/// pending connection (amendment 15 G-5). Held in memory only: it ends with the app. One gate is shared by
/// the app's `DrainDependencies` (every ring's) and its `PairingFlow`.
///
/// It also keeps the sessions of one ring exclusive (Project Agent ruling S2 on amendment 15): it knows
/// which rings have a session running, a second session for such a ring does not start, and
/// `enterPairing()` does not return while any session runs. The gate is set only once none runs, so a
/// background session never uses the transport while the gate is set.
public final class SessionGate: @unchecked Sendable {
    /// What `beginSession` decided.
    public enum Begin: Equatable, Sendable {
        case started
        /// A session for this ring runs; it owns the link.
        case alreadyRunning
        /// The wizard holds the gate; the link may be the wizard's.
        case gateHeld
        /// `enterPairing()` waits for the running sessions to end; no new one starts meanwhile. The wizard
        /// does not use the link yet.
        case pairingRequested
    }

    private let lock = NSLock()
    private var active = false
    /// Set only in the step that sets the gate (or while it is set), cleared with it in `leavePairing()`.
    private var activeSerial: String?
    private var requests = 0
    private var running: Set<String> = []
    /// `enterPairing()` calls waiting for the running sessions to end.
    private var idleWaiters: [CheckedContinuation<[@Sendable (Bool) -> Void]?, Never>] = []
    private var observers: [Int: @Sendable (Bool) -> Void] = [:]
    private var nextObserver = 0

    public init() {}

    public var pairingActive: Bool { lock.withLock { active } }

    /// The ring the wizard said it pairs when it set the gate (`enterPairing(serial:)`); nil when the gate is
    /// clear or the serial was not given (a new ring before its serial is read). The app (WP6d) leaves the
    /// link of a session skipped by the gate alone when it is this ring's (amendment 16 Z G-5 rule 2).
    public var pairingSerial: String? { lock.withLock { activeSerial } }

    /// True while `enterPairing()` waits for the running sessions to end. A background session then yields
    /// at its next safe point (amendment 16 Z G-5 rule 5).
    public var pairingWaits: Bool { lock.withLock { requests > 0 } }

    /// True while a session for `serial` runs.
    public func sessionRunning(serial: String) -> Bool { lock.withLock { running.contains(serial) } }

    /// Sets the gate once no session runs, and returns then. From the call on no new background session
    /// starts; a session already running is not interrupted and ends by the drain table's own rules. When
    /// the gate is set the observers are told (`true`) before this returns, so the app cancels every pending
    /// connect before the wizard uses the ring. Called at the start of `PairingFlow.run` and by a retry of R16,
    /// with the ring's serial when the wizard knows it. It waits for the sessions of every ring, not only that
    /// one (stricter than amendment 16 Z G-5 rule 4; accepted by the Project Agent).
    public func enterPairing(serial: String? = nil) async {
        lock.withLock { requests += 1 }
        while true {
            // Nil: woken because the last session ended; look again (a session of the wizard may run).
            let set = await withCheckedContinuation { (continuation: CheckedContinuation<[@Sendable (Bool) -> Void]?, Never>) in
                let toTell: [@Sendable (Bool) -> Void]? = lock.withLock {
                    guard running.isEmpty else {
                        idleWaiters.append(continuation)
                        return nil
                    }
                    // The request ends and the gate is set in one step, so no session starts in between.
                    requests -= 1
                    activeSerial = serial
                    guard !active else { return [] }
                    active = true
                    return observers.sorted { $0.key < $1.key }.map(\.value)
                }
                if let toTell { continuation.resume(returning: toTell) }
            }
            if let set {
                for observer in set { observer(true) }
                return
            }
        }
    }

    /// Clears the gate and tells the observers (`false`): the app re-checks `due` for every ring.
    public func leavePairing() {
        let toTell: [@Sendable (Bool) -> Void] = lock.withLock {
            guard active else { return [] }
            active = false
            activeSerial = nil
            return observers.sorted { $0.key < $1.key }.map(\.value)
        }
        for observer in toTell { observer(false) }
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

    /// START: registers a session for `serial`, or says why it does not start. One decision under the lock,
    /// so a session either registers before `enterPairing()` looks or sees its request. `DrainEngine.runSession`
    /// calls it and, for `.started`, `endSession` on every path; nothing else needs to.
    public func beginSession(serial: String, fromPairing: Bool) -> Begin {
        lock.withLock {
            if running.contains(serial) { return .alreadyRunning }
            if !fromPairing {
                if active { return .gateHeld }
                if requests > 0 { return .pairingRequested }
            }
            running.insert(serial)
            return .started
        }
    }

    /// END of a session that `beginSession` started; wakes `enterPairing()` when none runs.
    public func endSession(serial: String) {
        let waiting: [CheckedContinuation<[@Sendable (Bool) -> Void]?, Never>] = lock.withLock {
            running.remove(serial)
            guard running.isEmpty else { return [] }
            defer { idleWaiters = [] }
            return idleWaiters
        }
        for continuation in waiting { continuation.resume(returning: nil) }
    }
}
