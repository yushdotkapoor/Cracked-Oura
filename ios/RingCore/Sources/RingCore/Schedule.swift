// When a sync session may start (amendment 1 G5-1 as changed by amendment 3 C3-G5, amendment 14 G-5 and
// amendment 15 G-5). These are pure functions of the persisted state, so the rules are tested on Linux; the
// app (WP6d) calls them at the arming moments and arms a pending connection only when `due` is true and the
// session gate is open.

import Foundation

/// How one drain session ended (C3-G4).
public enum SessionOutcome: Equatable, Sendable {
    case ok
    /// Nothing was attempted: the state or the key could not be read, a latch or a drain pause is set, or a
    /// wizard holds the gate. No transport call was made (amendment 15 G-5).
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
/// the app's `DrainDependencies` and its `PairingFlow`.
public final class SessionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var active = false

    public init() {}

    public var pairingActive: Bool { lock.withLock { active } }

    public func enterPairing() { lock.withLock { active = true } }

    public func leavePairing() { lock.withLock { active = false } }
}
