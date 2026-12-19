// The ring-sync strip on top of Today (native-app plan, "Today"): a pure function over state.json and the Ring
// tab's status lines. Of a line it uses the kind and the action only, never the text. It shows no health value, so
// it stays up while the dashboard is locked.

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

    /// `state` is `services.state.read()`, nil when it cannot be read (its line on the Ring tab's status page is a
    /// warning); `lines` is `StatusModel.lines`; `time` writes a phone time for the owner. With no ring the strip says so
    /// whatever the lines warn of: a phone that is not set up yet has warnings too.
    public static func make(state: AppState?, lines: [StatusLine], time: (UInt64) -> String) -> SyncStrip {
        let syncNow = lines.contains { $0.action == .syncNow }
        if let state, state.rings.isEmpty { return SyncStrip(kind: .pair, text: "Pair your ring", showsSyncNow: syncNow) }
        // The ring that synced last; the first by serial when several did at once.
        guard !lines.contains(where: { $0.kind == .warning }),
              let ring = state?.rings.min(by: { ($1.value.lastDrainMs, $0.key) < ($0.value.lastDrainMs, $1.key) })?.value
        else { return SyncStrip(kind: .attention, text: "Ring needs attention", showsSyncNow: syncNow) }
        var text = ring.lastDrainMs == 0 ? "Ring not synced yet" : "Ring synced \(time(ring.lastDrainMs))"
        if let percent = ring.batteryPercent, ring.batteryAtMs != nil { text += " · battery \(percent)%" }
        return SyncStrip(kind: .ok, text: text, showsSyncNow: syncNow)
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
