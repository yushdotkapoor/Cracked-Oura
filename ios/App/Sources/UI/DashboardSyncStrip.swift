// The ring-sync strip on top of Today (native-app plan, "Today"): a pure function over state.json and the Ring
// tab's status lines. Of a line it uses the kind and the action only, never the text. It shows no health value, so
// it stays up while the dashboard is locked. SYNC-PROGRESS: while a sync runs it shows its phase, the share of the
// ring's time read and the batch files waiting to upload: phase names, a percentage of ring time and a count only.

import Foundation
import RingCore

public struct SyncStrip: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case ok
        /// Drawn in orange; the Ring tab's status page has the reason.
        case attention
        /// No ring on this phone: the strip leads to Ring setup.
        case pair
    }

    public let kind: Kind
    public let text: String
    /// The button performs `.syncNow` on the StatusModel, which offers it on one of its lines now.
    public let showsSyncNow: Bool
    /// The running sync, nil when none runs: the strip then says what it does instead of the last sync.
    public var syncing: SyncProgress? = nil
    /// Batch files the upload pass will try (`StateStore.uploadable`), shown while uploading.
    public var toUpload = 0

    /// `state` is `services.state.read()`, nil when it cannot be read (its line on the Ring tab's status page is a
    /// warning); `lines` is `StatusModel.lines`; `time` writes a phone time for the owner. With no ring the strip says so
    /// whatever the lines warn of: a phone that is not set up yet has warnings too.
    /// `progress` is the board's (`SyncProgressBoard.current`); one that is done or failed shows the strip as before, and
    /// so does an upload while a line warns (a latched ring needs attention, not an upload bar). `nowMs` is the phone's
    /// time, for the batches the upload pass will try.
    public static func make(state: AppState?, lines: [StatusLine], progress: SyncProgress? = nil, nowMs: UInt64 = 0,
                            time: (UInt64) -> String) -> SyncStrip {
        let syncNow = lines.contains { $0.action == .syncNow }
        if let state, state.rings.isEmpty { return SyncStrip(kind: .pair, text: "Pair your ring", showsSyncNow: syncNow) }
        if let progress, progress.active, progress.phase != .uploading || !lines.contains(where: { $0.kind == .warning }) {
            let toUpload = state.map { StateStore.uploadable($0, nowMs: nowMs).count } ?? 0
            return SyncStrip(kind: .ok, text: "Syncing: " + Self.doing(progress, toUpload: toUpload), showsSyncNow: false,
                             syncing: progress, toUpload: toUpload)
        }
        // The ring that synced last; the first by serial when several did at once.
        guard !lines.contains(where: { $0.kind == .warning }),
              let ring = state?.rings.min(by: { ($1.value.lastDrainMs, $0.key) < ($0.value.lastDrainMs, $1.key) })?.value
        else { return SyncStrip(kind: .attention, text: "Ring needs attention", showsSyncNow: syncNow) }
        var text = ring.lastDrainMs == 0 ? "Ring not synced yet" : "Ring synced \(time(ring.lastDrainMs))"
        if let percent = ring.batteryPercent, ring.batteryAtMs != nil { text += " · battery \(percent)%" }
        return SyncStrip(kind: .ok, text: text, showsSyncNow: syncNow)
    }

    /// What the running sync does, in words.
    static func doing(_ progress: SyncProgress, toUpload: Int) -> String {
        switch progress.phase {
        case .connecting: return "connecting to the ring"
        case .unlocking: return "unlocking the ring"
        case .preparing: return "preparing the ring"
        case .reading: return "reading the ring" + (progress.percent.map { ", \($0)%" } ?? "")
        case .uploading: return toUpload > 0 ? "uploading, \(toUpload) to upload" : "uploading"
        case .done, .failed: return "done"   // not shown: an ended sync shows the strip as before
        }
    }

    /// "06:12" for a time of today, with its date otherwise, so that an old sync never reads as today's.
    public static func phoneTime(nowMs: UInt64, zone: TimeZone = .autoupdatingCurrent) -> (UInt64) -> String {
        { ms in
            let formatter = DateFormatter()
            formatter.timeZone = zone
            formatter.timeStyle = .short
            formatter.dateStyle = .none
            var calendar = Calendar.autoupdatingCurrent
            calendar.timeZone = zone
            let at = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
            if !calendar.isDate(at, inSameDayAs: Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000)) {
                formatter.dateStyle = .medium
            }
            return formatter.string(from: at)
        }
    }
}

extension SyncProgress {
    /// The read share in whole percent, rounded down: 100 only once the cursor reached the top.
    var percent: Int? { readFraction.map { Int(($0 * 100).rounded(.down)) } }

    /// The pill's small round mark: a ring filled to the share read while one is known (the board never lowers it within
    /// a session), else a plain spinner, which claims no share.
    enum Mark: Equatable { case spinner, ring(Double) }
    var mark: Mark { phase == .reading ? readFraction.map(Mark.ring) ?? .spinner : .spinner }
}
