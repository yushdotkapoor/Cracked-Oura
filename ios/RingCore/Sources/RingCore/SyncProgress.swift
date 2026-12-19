// SYNC-PROGRESS: what a running sync is doing, for the Today strip. Read-only for the drain: it sets it at points it
// already passes and never reads it back, so with or without a board the session's writes, waits and state are the same.
// Phase names and a fraction of ring time only: no health value.

import Foundation

public struct SyncProgress: Equatable, Sendable {
    public enum Phase: String, Equatable, Sendable {
        case connecting, unlocking, preparing, reading, uploading, done, failed
    }

    public var phase: Phase
    /// The share of the ring's time between the session's start cursor and the ring's counter at PREP that the cursor has
    /// passed, 0...1, never lower than before in the session. Nil without a counter estimate (no clock epoch yet).
    public var readFraction: Double?

    public init(phase: Phase, readFraction: Double? = nil) {
        self.phase = phase
        self.readFraction = readFraction
    }

    /// The drain or its upload is under way.
    public var active: Bool { phase != .done && phase != .failed }

    /// `cursor` read from `start` towards `top` (all ring_ms); nil when `top` is not above `start`.
    public static func fraction(start: UInt64, cursor: UInt64, top: UInt64) -> Double? {
        guard top > start else { return nil }
        return min(1, Double(cursor > start ? cursor - start : 0) / Double(top - start))
    }
}

/// The latest progress of the app's sessions, shared by the drain engines and the app; the strip reads `current`.
public final class SyncProgressBoard: @unchecked Sendable {
    private let lock = NSLock()
    private var value: SyncProgress?
    /// Tests only: called with each value set, outside the lock.
    var didSet: ((SyncProgress?) -> Void)?

    public init() {}

    public var current: SyncProgress? { lock.withLock { value } }

    /// A phase of the running session; the fraction is kept.
    public func set(_ phase: SyncProgress.Phase) {
        change { $0 = SyncProgress(phase: phase, readFraction: phase == .connecting ? nil : $0?.readFraction) }
    }

    /// Reading, at `fraction` if it is above the last one (a rebase or rollback moves the cursor back; the bar does not).
    public func read(_ fraction: Double?) {
        change { $0 = SyncProgress(phase: .reading, readFraction: [$0?.readFraction, fraction].compactMap { $0 }.max()) }
    }

    /// The app's upload pass after a session: shown only right after a session that ran (done or failed), so never after
    /// a skipped one, and never over a session under way.
    public func beginUpload() {
        change { if $0?.active == false { $0 = SyncProgress(phase: .uploading) } }
    }

    /// The pass ended: nothing to show until the next session.
    public func endUpload() {
        change { if $0?.phase == .uploading { $0 = nil } }
    }

    private func change(_ body: (inout SyncProgress?) -> Void) {
        let now: SyncProgress? = lock.withLock {
            body(&value)
            return value
        }
        didSet?(now)
    }
}
