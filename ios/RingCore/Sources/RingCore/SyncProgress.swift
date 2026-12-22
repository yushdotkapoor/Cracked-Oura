// SYNC-PROGRESS: what a running sync is doing, for the Today strip. Read-only for the drain: it sets it at points it
// already passes and never reads it back, so with or without a board the session's writes, waits and state are the same.
// Phase names and a fraction of ring time only: no health value.

import Foundation

public struct SyncProgress: Equatable, Sendable {
    public enum Phase: String, Equatable, Sendable {
        case connecting, unlocking, preparing, reading, uploading, done, failed
    }

    public let phase: Phase
    /// The share of the ring's time between the session's start cursor and the ring's counter at PREP that the cursor has
    /// passed, 0...1, never lower than before in the session. Nil without a counter estimate (no clock epoch yet).
    public let readFraction: Double?
    /// How far the whole sync is, 0...1: its phase's `step`, which the board never lowers within a sync. The strip draws it
    /// and writes it as a percentage.
    public fileprivate(set) var fill: Double

    /// `uploadFraction`: the share of the upload's files the server took, 0...1.
    public init(phase: Phase, readFraction: Double? = nil, uploadFraction: Double? = nil) {
        self.phase = phase
        self.readFraction = readFraction
        fill = Self.step(phase, phase == .uploading ? uploadFraction : readFraction)
    }

    /// Reading, the longest phase, has the most of the ring. `share` is of the phase's own work, nil while unknown.
    /// An ended session adds nothing, as its upload is still to come.
    static func step(_ phase: Phase, _ share: Double?) -> Double {
        switch phase {
        case .connecting: return 0.05
        case .unlocking: return 0.10
        case .preparing: return 0.15
        case .reading: return 0.15 + 0.75 * (share ?? 0)
        case .uploading: return 0.90 + 0.10 * (share ?? 0)
        case .done, .failed: return 0
        }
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
/// One sync is all that is set until the board is empty again (`endUpload`, `clear`): a session that starts before then,
/// a reconnect or another ring's, goes on with it.
public final class SyncProgressBoard: @unchecked Sendable {
    private let lock = NSLock()
    private var value: SyncProgress?
    /// The running upload's files, by batch id, and how many of them the server took. Guarded by `lock`.
    private var files = Set<String>(), sent = 0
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
        change {
            guard $0?.active == false else { return }
            $0 = SyncProgress(phase: .uploading)
            (files, sent) = ([], 0)
        }
    }

    /// While an upload is shown: `waiting` is what the uploader may send now, `taken` the file the server just took. A file
    /// that backed off or was refused stays one of the upload's files and is never taken, so such an upload does not fill
    /// the ring.
    public func upload(waiting: [OutboxEntry], taken: String? = nil) {
        change {
            guard $0?.phase == .uploading else { return }
            files.formUnion(waiting.map(\.batchId))
            if let taken {
                files.insert(taken)
                sent += 1
            }
            $0 = SyncProgress(phase: .uploading, uploadFraction: files.isEmpty ? nil : Double(sent) / Double(files.count))
        }
    }

    /// The pass ended: nothing to show until the next session.
    public func endUpload() {
        change { if $0?.phase == .uploading { $0 = nil } }
    }

    /// Ring setup's session ended: no upload pass follows it that would end the sync.
    public func clear() { change { $0 = nil } }

    private func change(_ body: (inout SyncProgress?) -> Void) {
        let now: SyncProgress? = lock.withLock {
            let before = value?.fill ?? 0
            body(&value)
            if let fill = value?.fill { value?.fill = max(before, fill) }   // never back within a sync
            return value
        }
        didSet?(now)
    }
}
