// The Today tab as data: when it asks the server and when it asks for Face ID, the sync strip over the Ring tab's
// status model, and what each state of the dashboard shows (`TodayFace`). Platform independent and tested on
// Linux; TodayView draws it.
//
// Today asks for Face ID by itself once each time it comes up: the tab was selected, or the app came back from the
// background with it up. Never again before that, because the Face ID sheet itself makes the app inactive and then
// active, and a refused owner would be asked for ever.

import Foundation
import RingCore

public final class TodayScreen: @unchecked Sendable {
    /// The app's scene phases.
    public enum Phase: Sendable { case active, inactive, background }

    public let dashboard: DashboardModel
    private let status: StatusModel
    private let state: StateStore
    private let clock: RingClock
    private let progress: SyncProgressBoard
    private let lock = NSLock()
    // Guarded by `lock`.
    private var isUp = false
    private var isActive = false
    /// It came up and has not loaded since; only ever true while `isUp`.
    private var isDue = false
    /// The strip the toolbar last read (`stripNow`), when, and whether a sync ran then.
    private var lastStrip: (strip: SyncStrip, atMs: UInt64, active: Bool)?

    init(dashboard: DashboardModel, status: StatusModel, state: StateStore, clock: RingClock,
         progress: SyncProgressBoard = SyncProgressBoard()) {
        self.progress = progress
        self.dashboard = dashboard
        self.status = status
        self.state = state
        self.clock = clock
    }

    // MARK: Coming and going

    /// The tab was selected, or the app started on it.
    @discardableResult
    public func appeared() -> Task<Void, Never>? {
        lock.withLock { (isUp, isDue) = (true, true) }
        return loadWhenDue()
    }

    public func disappeared() { lock.withLock { (isUp, isDue) = (false, false) } }

    /// The app's phase, whichever tab is up. A start in the background (Bluetooth, background refresh) shows nothing
    /// and asks nothing until the app is active.
    @discardableResult
    public func phaseChanged(to phase: Phase) -> Task<Void, Never>? {
        lock.withLock { isActive = phase == .active }
        switch phase {
        case .background:
            dashboard.enterBackground()
            return nil
        case .inactive:
            // Also on the way back: the lock falls while the page is still hidden. Only `.active` ends the stay, loads
            // and asks.
            dashboard.lockIfOverdue()
            return nil
        case .active:
            if dashboard.enterForeground() { lock.withLock { isDue = isUp } }
            return loadWhenDue()
        }
    }

    private var isShown: Bool { lock.withLock { isUp && isActive } }

    private func loadWhenDue() -> Task<Void, Never>? {
        let loads: Bool = lock.withLock {
            guard isActive, isDue else { return false }
            isDue = false
            return true
        }
        guard loads else { return nil }
        return Task {
            await dashboard.refresh()
            if isShown { await dashboard.unlock() }   // does nothing unless the dashboard is locked
        }
    }

    // MARK: The ring's sync

    /// Reads the state file, as the Ring tab's status lines do.
    public var strip: SyncStrip {
        let now = clock.nowMs()
        return SyncStrip.make(state: try? state.read(), lines: status.lines, progress: progress.current, nowMs: now,
                              time: SyncStrip.phoneTime(nowMs: now))
    }

    static let idleStripMs: UInt64 = 30_000, syncingStripMs: UInt64 = 1_000
    /// How long an ended session's last strip stays while its upload has not begun: the time for its end to be saved. A
    /// drain with no upload after it (ring setup's) shows as ended after this.
    static let uploadWaitMs: UInt64 = 5_000

    /// The strip as the toolbar reads it each second: each time only the board, and the state file (`strip`) at most once a
    /// second while a sync or its upload runs, every 30 s otherwise, and at once when a sync starts or ends. The drain
    /// holds the store's lock across its commits, so an idle Today keeps off it.
    /// UI-FIX-1: between a session's end and its upload the board says done or failed for a moment; the running strip stays
    /// (`uploadWaitMs`), so the pill does not flash "synced" in between. After the upload the board is empty: shown at once.
    public func stripNow() -> SyncStrip {
        let current = progress.current, active = current?.active == true, now = clock.nowMs()
        if current != nil, !active, let last = lock.withLock({ lastStrip }), last.strip.syncing != nil, now >= last.atMs,
           now - last.atMs < Self.uploadWaitMs { return last.strip }
        if let last = lock.withLock({ lastStrip }), last.active == active, now >= last.atMs,
           now - last.atMs < (active ? Self.syncingStripMs : Self.idleStripMs) { return last.strip }
        let made = strip
        lock.withLock { lastStrip = (made, now, active) }
        return made
    }

    /// The next `stripNow` reads the state file again: after a tap or a refresh.
    private func stripChanged() { lock.withLock { lastStrip = nil } }

    public func syncNow() {
        status.perform(.syncNow)
        stripChanged()
    }

    /// Asks the server for its status, as the Ring tab's status page does when it appears: Today is the tab the app
    /// starts on, and the answer also gives each ring its cutover. Not a child of the caller's task: a call that SwiftUI cancels
    /// would read as a server that cannot be reached.
    public func refreshStatus() async {
        await Task { await status.refresh() }.value
        stripChanged()
    }

    /// Pulled down, or Retry.
    public func reload() async {
        async let ring: Void = refreshStatus()
        await dashboard.refresh()
        await ring
    }

    // MARK: The page

    public var face: TodayFace { TodayFace(dashboard.state, time: SyncStrip.phoneTime(nowMs: clock.nowMs())) }

    /// The title over the page: its day, or the one asked for.
    public var dayTitle: String { Self.title(of: face.page?.day ?? dashboard.day.day) }

    static func title(of day: DashboardDay) -> String { day == .latest ? "Latest day" : TodayText.day(day.text) }

    /// A way back to the latest day, unless it is the one shown.
    public var offersLatest: Bool {
        let selected = dashboard.day
        return selected.day != .latest && (selected.next != nil || face.page == nil)
    }
}

extension TodayFace {
    /// The same face with other words: a detail screen's for the same state.
    func saying(_ words: String?) -> TodayFace {
        var face = self
        face.text = words
        return face
    }
}

/// What Today shows for a state of the dashboard.
public struct TodayFace: Equatable, Sendable {
    public enum Tap: Equatable, Sendable { case unlock, connect, getAccess, reload }

    public struct Button: Equatable, Sendable {
        public let tap: Tap
        public let title: String
    }

    /// Said in place of the page, or above an old one.
    public private(set) var text: String?
    public private(set) var button: Button?
    public private(set) var page: TodayPage?
    public private(set) var isLocked = false
    public private(set) var isBusy = false
    public private(set) var takesCode = false
    /// The previous and next day can be asked for: the dashboard is open.
    public private(set) var showsDays = false
    /// When an old page shown under a failed load was loaded ("06:12").
    public private(set) var loadedAt: String?

    /// `time` writes a phone time for the owner.
    init(_ state: DashboardState, time: (UInt64) -> String) {
        text = state.text
        button = state.accessButton.map { Button(tap: .getAccess, title: $0.rawValue) }
        switch state {
        case .noServer: button = Button(tap: .connect, title: "Connect this phone")
        case .noPasscode, .noAccess, .accessFailed, .refused: break
        case .enteringCode: takesCode = true
        case .asking: isBusy = true
        case .locked:
            isLocked = true
            button = state.text.map { Button(tap: .unlock, title: $0) }
            text = nil
        case .loading: (isBusy, showsDays) = (true, true)
        case .loaded(let page): (self.page, showsDays) = (page, true)
        case .stale(let since, _):
            page = since?.page
            if let since {
                loadedAt = time(since.atMs)
                text = (text ?? "") + " This was loaded at \(time(since.atMs))."
            }
            (button, showsDays) = (Button(tap: .reload, title: "Retry"), true)
        case .needsUpdate, .noData: (button, showsDays) = (Button(tap: .reload, title: "Retry"), true)
        }
    }
}
