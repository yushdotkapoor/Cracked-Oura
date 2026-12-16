// The dashboard's state as data (native-app plan, "Dashboard lock and access states"; security model "In memory
// and on screen"). One model is shared by the dashboard tabs: one lock, one selected day. The views draw `state`
// and call `refresh` (shown, pulled, retried), `unlock`, the day moves, and `enterBackground` and
// `enterForeground` from the app's scene phase (`.background` and `.active`).
//
// While locked, neither the token nor anything the server sent is in memory. Nothing is written to disk, and
// nothing is asked of the server in the background.

import Foundation
import RingCore

// MARK: - The lock

/// Locked at launch, and again after 5 minutes in the background. A phone clock set back while the app was in
/// the background counts as 5 minutes, as how long it was is then not known.
public struct LockPolicy: Sendable {
    public static let backgroundLimitMs: UInt64 = 5 * 60_000

    private let clock: RingClock
    public private(set) var isLocked = true
    private var backgroundSinceMs: UInt64?

    public init(clock: RingClock) { self.clock = clock }

    public var isInBackground: Bool { backgroundSinceMs != nil }

    public mutating func unlock() { isLocked = false }
    public mutating func lock() { isLocked = true }

    /// A second call while in the background changes nothing.
    public mutating func enterBackground() { backgroundSinceMs = backgroundSinceMs ?? clock.nowMs() }

    /// Locks when the time in the background is up; true when the dashboard is locked now.
    public mutating func check() -> Bool {
        if let since = backgroundSinceMs {
            let now = clock.nowMs()
            if now < since || now - since >= Self.backgroundLimitMs { isLocked = true }
        }
        return isLocked
    }

    public mutating func enterForeground() -> Bool {
        defer { backgroundSinceMs = nil }
        return check()
    }
}

// MARK: - The token's store and its way in

/// Where the dashboard token is kept. On the phone a Keychain item only Face ID or the passcode opens
/// (WP-DASH-LOCK); in tests and the scripted fakes, memory.
public protocol DashboardTokenStore: Sendable {
    /// Whether a token is kept. Never asks the owner.
    func hasToken() throws -> Bool
    /// The token, once the owner has passed Face ID or typed the passcode; nil when none is kept. Throws when the
    /// owner was refused or cancelled.
    func read() async throws -> DashboardToken?
    /// Keeps `token` in place of any other.
    func save(_ token: DashboardToken) throws
}

/// How a new dashboard token reaches this phone. The delivery is being designed; what it must check (that the
/// token is for the server in force) is its own.
public protocol DashboardAccessSource: Sendable {
    /// The token that has arrived, or nil when none has.
    func take() async throws -> DashboardToken?
}

// MARK: - The selected day

/// The day the dashboard tabs show, with the days before and after it that have data.
public struct SelectedDay: Equatable, Sendable {
    public private(set) var day = DashboardDay.latest
    public private(set) var previous: DashboardDay?
    public private(set) var next: DashboardDay?
    /// The day itself: the server says which one `latest` is.
    private var shown: DashboardDay?

    public init() {}

    mutating func loaded(_ page: TodayPage) {
        (shown, previous, next) = (page.day, page.prevDay, page.nextDay)
    }

    /// The day left is the new day's next one, so that the owner can go back although the new day does not load.
    mutating func goToPrevious() -> Bool {
        guard let previous else { return false }
        self = SelectedDay(day: previous, previous: nil, next: shown)
        return true
    }

    mutating func goToNext() -> Bool {
        guard let next else { return false }
        self = SelectedDay(day: next, previous: shown, next: nil)
        return true
    }

    private init(day: DashboardDay, previous: DashboardDay?, next: DashboardDay?) {
        (self.day, self.previous, self.next, shown) = (day, previous, next, day)
    }
}

// MARK: - The model

public enum DashboardState: Equatable, Sendable {
    /// A page loaded earlier in this session, and the phone time it came at.
    public struct Kept: Equatable, Sendable {
        public let page: TodayPage
        public let atMs: UInt64
    }

    case noServer, noAccess, locked, loading
    case loaded(TodayPage)
    /// The last call failed. `since`: what this session loaded of the selected day, if anything. `reached`: the
    /// server answered, with something the app cannot show.
    case stale(since: Kept?, reached: Bool)
    case refused, needsUpdate, noData

    /// What to tell the owner in place of the page, or above a stale one (first wording, WP-DASH-UI has the last
    /// word).
    public var text: String? {
        switch self {
        case .noServer: return "Connect this phone to your server."
        case .noAccess: return "Dashboard access is not set up. On the server, run oura-access.sh add-dash with this phone's name."
        case .locked: return "Unlock with Face ID"
        case .loading, .loaded: return nil
        case .stale(_, reached: false): return "Can't reach your server."
        case .stale(_, reached: true): return "Your server could not show this day. Try again later."
        case .refused: return "Dashboard access was revoked, or this phone has a new certificate. On the server, run oura-access.sh add-dash again."
        case .needsUpdate: return "Your server or this app needs an update."
        case .noData: return "No data yet."
        }
    }
}

public final class DashboardModel: @unchecked Sendable {
    private let server: DashboardServer
    private let tokens: DashboardTokenStore
    private let access: DashboardAccessSource
    private let clock: RingClock
    private let lock = NSLock()
    // Guarded by `lock`.
    private var policy: LockPolicy
    private var token: DashboardToken?
    private var selected = SelectedDay()
    private var kept: [DashboardDay: DashboardState.Kept] = [:]
    private var shown = DashboardState.locked
    /// Counts the calls, the locks and the moves to the background; what started under an older one is dropped.
    private var epoch = 0
    private var call: Task<DashboardAnswer, Never>?
    private var unlocking = false
    private var relock: Task<Void, Never>?
    private var changed: @Sendable () -> Void = {}

    public init(server: DashboardServer, tokens: DashboardTokenStore, access: DashboardAccessSource, clock: RingClock) {
        self.server = server
        self.tokens = tokens
        self.access = access
        self.clock = clock
        policy = LockPolicy(clock: clock)
    }

    deinit { relock?.cancel() }

    public func onChange(_ body: @escaping @Sendable () -> Void) { lock.withLock { changed = body } }

    public var state: DashboardState { lock.withLock { shown } }
    public var day: SelectedDay { lock.withLock { selected } }

    private func notify() { lock.withLock { changed }() }

    // MARK: Loading

    /// Asks the server for the selected day. A page already shown stays up until the answer is there.
    public func refresh() async {
        guard lock.withLock({ token != nil }) else { return showAccess() }
        // Not a child of the caller's task: SwiftUI cancels a `.refreshable` when the view redraws.
        let started: (call: Task<DashboardAnswer, Never>, day: DashboardDay, epoch: Int)? = lock.withLock {
            guard let token, !policy.isInBackground else { return nil }
            drop()
            switch shown {
            case .loaded, .stale(since: .some, _): break
            default: shown = .loading
            }
            let day = selected.day
            let call = Task { [server] in await server.today(day, token: token) }
            self.call = call
            return (call, day, epoch)
        }
        guard let started else { return }
        notify()
        let answer = await started.call.value
        lock.withLock {
            guard epoch == started.epoch else { return }
            call = nil
            show(answer, for: started.day)
        }
        notify()
    }

    /// With no token in memory: what is missing, in the order the owner sets it up.
    private func showAccess() {
        let state: DashboardState = !server.isSetUp ? .noServer : (try? tokens.hasToken()) == false ? .noAccess : .locked
        lock.withLock { if token == nil { shown = state } }
        notify()
    }

    /// Cancels the call in flight, whose request holds the token, and drops its answer. Called with `lock` held.
    private func drop() {
        call?.cancel()
        call = nil
        epoch += 1
    }

    private func show(_ answer: DashboardAnswer, for day: DashboardDay) {
        switch answer {
        case .page(let page):
            selected.loaded(page)
            // Under both names, as going back to the latest day asks for it by its date.
            let now = DashboardState.Kept(page: page, atMs: clock.nowMs())
            kept[day] = now
            kept[page.day] = now
            shown = .loaded(page)
        case .noData: shown = .noData
        case .refused:
            kept = [:]
            shown = .refused
        case .needsUpdate: shown = .needsUpdate
        case .noServer: shown = .noServer
        case .unreachable, .failed:
            if let page = kept[day]?.page { selected.loaded(page) }
            shown = .stale(since: kept[day], reached: answer == .failed)
        }
    }

    // MARK: The day

    public func previousDay() async { await move { $0.goToPrevious() } }
    public func nextDay() async { await move { $0.goToNext() } }
    public func latestDay() async {
        await move {
            $0 = SelectedDay()
            return true
        }
    }

    private func move(_ body: (inout SelectedDay) -> Bool) async {
        let moved: Bool = lock.withLock {
            guard token != nil, body(&selected) else { return false }
            shown = .loading
            return true
        }
        if moved { await refresh() }
    }

    // MARK: The lock

    /// Asks the owner for Face ID, then loads. Does nothing while it is already asking.
    public func unlock() async {
        let began: Int? = lock.withLock {
            guard token == nil, !unlocking, !policy.isInBackground else { return nil }
            unlocking = true
            return epoch
        }
        guard let began else { return }
        let read = try? await tokens.read()
        lock.withLock {
            unlocking = false
            guard let read, epoch == began else { return }   // refused, or gone to the background meanwhile
            token = read
            policy.unlock()
        }
        await refresh()
    }

    /// Drops the token and everything that came from the server. Called with `lock` held.
    private func lockNow() {
        policy.lock()
        drop()
        token = nil
        kept = [:]
        selected = SelectedDay()
        shown = .locked
    }

    /// The app has left the screen. The lock falls after 5 minutes if the app still runs then, and otherwise
    /// when it runs again.
    public func enterBackground() {
        guard !lock.withLock({ policy.isInBackground }) else { return }
        let timer = Task { [weak self, clock] in
            await clock.sleep(ms: LockPolicy.backgroundLimitMs)
            if !Task.isCancelled { self?.lockIfDue() }
        }
        lock.withLock {
            drop()
            policy.enterBackground()
            relock = timer
        }
    }

    private func lockIfDue() {
        lock.withLock { if policy.isInBackground, policy.check() { lockNow() } }
        notify()
    }

    /// The app is on the screen again: locks when it is time, and asks the server again otherwise. Does nothing
    /// when it never left for the background (`.inactive` and back).
    public func enterForeground() async {
        let returned: Bool = lock.withLock {
            guard policy.isInBackground else { return false }
            relock?.cancel()
            relock = nil
            if policy.enterForeground() { lockNow() }
            return true
        }
        guard returned else { return }
        await refresh()
    }

    // MARK: Access

    /// Keeps the token that has arrived, if one has, and locks: the owner opens the new one with Face ID. False
    /// when none has arrived.
    public func takeAccess() async throws -> Bool {
        guard let new = try await access.take() else { return false }
        try tokens.save(new)
        lock.withLock { lockNow() }
        await refresh()
        return true
    }
}
