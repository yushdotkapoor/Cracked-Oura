// The dashboard's state as data (native-app plan, "Dashboard lock and access states"; security model "In memory
// and on screen"). One model is shared by the dashboard tabs: one lock, one selected day. The views draw `state`
// and call the day moves and "Get access" (`getAccess`, `submit`, `cancelAccess`; DashboardAccess.swift). TodayScreen
// calls `refresh`, `unlock`, `enterBackground`, `lockIfOverdue` and `enterForeground` as the tab and the app come and go.
//
// While locked, neither the token nor anything the server sent is in memory. Nothing is written to disk, and
// nothing is asked of the server in the background.

import Foundation
import RingCore

// MARK: - The lock

/// Locked at launch, and again after 5 minutes away. A stay away starts when the app leaves for the background and lasts
/// until it is active again, so the inactive time of a return counts too. It is measured by the phone's monotonic clock,
/// which runs while the app is suspended and which nobody can set; a stay that clock cannot measure (no reading, one
/// that went back, one of another process) locks.
public struct LockPolicy: Sendable {
    public static let backgroundLimitMs: UInt64 = 5 * 60_000

    private struct Stay {
        let since: MonoReading?
    }

    private let clock: RingClock
    public private(set) var isLocked = true
    private var stay: Stay?

    public init(clock: RingClock) { self.clock = clock }

    /// From the background until the app is active.
    public var isAway: Bool { stay != nil }

    /// The stay is over the limit, or cannot be measured.
    public var isOverdue: Bool {
        guard let stay else { return false }
        guard let since = stay.since, let away = clock.monotonic()?.elapsedMs(since: since) else { return true }
        return away >= Self.backgroundLimitMs
    }

    public mutating func unlock() { isLocked = false }
    public mutating func lock() { isLocked = true }

    /// A second call during a stay changes nothing.
    public mutating func enterBackground() { stay = stay ?? Stay(since: clock.monotonic()) }

    /// Ends the stay, and locks when it was too long; true when the dashboard is locked now.
    public mutating func enterForeground() -> Bool {
        if isOverdue { isLocked = true }
        stay = nil
        return isLocked
    }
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

    case noServer
    /// Without a passcode the token could not be kept.
    case noPasscode
    /// `device`: this phone's name on the server, for the command.
    case noAccess(device: String)
    /// The owner types the one-time code. `malformed`: what was typed last is not a code, and was not sent.
    case enteringCode(malformed: Bool)
    case asking
    case accessFailed(DashboardAccessFailure)
    case locked, loading
    case loaded(TodayPage)
    /// The last call failed. `since`: what this session loaded of the selected day, if anything. `reached`: the
    /// server answered, with something the app cannot show.
    case stale(since: Kept?, reached: Bool)
    /// The server no longer takes the token.
    case refused(device: String)
    case needsUpdate, noData

    /// What to tell the owner in place of the page, or above a stale one; `locked`'s is its button's title.
    public var text: String? {
        switch self {
        case .noServer: return "Connect this phone to your server first (Server screen)."
        case .noPasscode: return "Set a passcode on this iPhone first. Dashboard access is kept behind it."
        case .noAccess(let device): return Self.notSetUp(device)
        case .enteringCode(malformed: false), .asking: return nil
        case .enteringCode(malformed: true): return "That is not a code: it has 8 letters and digits, never 0, O, 1 or I."
        case .accessFailed(let failure): return failure.text
        case .locked: return "Unlock with Face ID"
        case .loading, .loaded: return nil
        case .stale(_, reached: false): return "Can't reach your server."
        case .stale(_, reached: true): return "Your server could not show this day. Try again later."
        case .refused(let device): return "Dashboard access was removed or replaced. " + Self.notSetUp(device)
        case .needsUpdate: return "Your server or this app needs an update."
        case .noData: return "No data yet."
        }
    }

    private static func notSetUp(_ device: String) -> String {
        "Dashboard access is not set up. On your server run `cli ring grant-dashboard \(device)` (update the server first), then type the code it prints."
    }

    /// The button of "Get access", when the state has one: both call `getAccess`.
    public enum AccessButton: String, Sendable { case getAccess = "Get access", tryAgain = "Try again" }

    public var accessButton: AccessButton? {
        switch self {
        case .noAccess, .refused: return .getAccess
        case .accessFailed(let failure) where failure.canTryAgain: return .tryAgain
        default: return nil
        }
    }

    /// "Get access" is under way, or can be tried again: not left for "not set up" when the screen is shown again
    /// (the owner may have left the app to read the code).
    var isGettingAccess: Bool {
        switch self {
        case .enteringCode, .asking: return true
        case .accessFailed(let failure): return failure.canTryAgain
        default: return false
        }
    }
}

public final class DashboardModel: @unchecked Sendable {
    private let server: DashboardServer
    private let tokens: DashboardTokenStore
    private let clock: RingClock
    private let lock = NSLock()
    // Guarded by `lock`.
    private var policy: LockPolicy
    /// The token while unlocked, and the only connection it goes over.
    private var open: (token: DashboardToken, connection: DashboardConnection)?
    private var selected = SelectedDay()
    private var kept: [DashboardDay: DashboardState.Kept] = [:]
    private var shown = DashboardState.locked
    /// Counts the calls, the locks, the moves to the background and the answers to a code; what started under an older one
    /// is dropped.
    private var epoch = 0
    private var call: Task<DashboardAnswer, Never>?
    private var unlocking = false
    /// Locks at the end of the 5 minutes of the stay away with this number.
    private var relock: Task<Void, Never>?
    private var stay = 0
    /// What the Sleep and Trends tabs and the metric screens loaded, by path; dropped with the token.
    private var details: [DashboardPath: DetailState] = [:]
    private var detailCalls: [DashboardPath: Task<DashboardFetch, Never>] = [:]
    private var visit = 0
    private var changed: [@Sendable () -> Void] = []

    /// Over the app's one set of services.
    public convenience init(services: AppServices, tokens: DashboardTokenStore) {
        let parts = services.parts
        self.init(server: CurrentDashboardServer(credentials: services.credentials, connections: parts.connections, log: parts.log),
                  tokens: tokens, clock: parts.clock)
    }

    init(server: DashboardServer, tokens: DashboardTokenStore, clock: RingClock) {
        self.server = server
        self.tokens = tokens
        self.clock = clock
        policy = LockPolicy(clock: clock)
    }

    deinit { relock?.cancel() }

    /// Every view of the dashboard tabs listens. shortcut: a listener is never removed (each holds its view weakly, so a
    /// gone one does nothing); a list keyed by its view if pushing metric screens ever runs into the thousands.
    public func onChange(_ body: @escaping @Sendable () -> Void) { lock.withLock { changed.append(body) } }

    /// Locked as soon as a stay away is too long: a view may be drawn before the lock has dropped what it held.
    public var state: DashboardState { lock.withLock { isOverdue ? .locked : shown } }
    public var day: SelectedDay { lock.withLock { isOverdue ? SelectedDay() : selected } }

    /// Unlocked, and the stay away is too long. Called with `lock` held.
    private var isOverdue: Bool { open != nil && policy.isOverdue }

    private func notify() { for body in lock.withLock({ changed }) { body() } }

    // MARK: Loading

    /// Asks the server for the selected day. A page already shown stays up until the answer is there. Locks when
    /// the credentials are no longer those of the unlock.
    public func refresh() async {
        guard lock.withLock({ open != nil }) else { return showAccess() }
        // Not a child of the caller's task: SwiftUI cancels a `.refreshable` when the view redraws.
        let started: (call: Task<DashboardAnswer, Never>, day: DashboardDay, epoch: Int)? = lock.withLock {
            guard let open, !policy.isAway else { return nil }
            drop()
            switch shown {
            case .loaded, .stale(since: .some, _): break
            default: shown = .loading
            }
            let day = selected.day
            let call = Task { [server] in await server.today(day, token: open.token, over: open.connection) }
            self.call = call
            return (call, day, epoch)
        }
        guard let started else { return }
        notify()
        let answer = await started.call.value
        let locks: Bool = lock.withLock {
            guard epoch == started.epoch else { return false }
            call = nil
            guard answer != .otherConnection else {
                lockNow()
                return true
            }
            show(answer, for: started.day)
            return false
        }
        if locks { showAccess() } else { notify() }
    }

    /// With no token in memory: what is missing, in the order the owner sets it up.
    private func showAccess() {
        let began = lock.withLock { epoch }
        var state = DashboardState.locked   // also when the Keychain cannot tell now
        do {
            if let connection = try server.connection() {
                if try !tokens.hasToken(for: connection) {
                    state = tokens.canStore() ? .noAccess(device: connection.device) : .noPasscode
                }
            } else {
                state = .noServer
            }
        } catch {}
        lock.withLock {
            guard open == nil, shown != .asking, epoch == began else { return }
            if shown.isGettingAccess, state != .noServer, state != .noPasscode { return }
            shown = state
        }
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
        case .noData:
            // The page it had goes under both names; without a latest day there is no day at all.
            let gone = kept[day]?.page.day ?? day
            kept = day == .latest ? [:] : kept.filter { $0.key != day && $0.value.page.day != gone }
            shown = .noData
        case .refused:
            kept = [:]
            drop()   // every call out holds the refused token, Today's too, and its answer must not land
            dropDetails()
            details = [:]
            shown = .refused(device: open?.connection.device ?? "")
        case .needsUpdate: shown = .needsUpdate
        case .otherConnection: break   // `refresh` locks
        case .unreachable, .failed:
            if let page = kept[day]?.page { selected.loaded(page) }
            shown = .stale(since: kept[day], reached: answer == .failed)
        }
    }

    /// Another bundle is in force, or the same one again: a token kept for another connection is deleted, also while the
    /// dashboard is locked.
    public func bundleChanged() throws {
        if let connection = try server.connection() { try tokens.deleteOthers(than: connection) }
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
            guard open != nil, body(&selected) else { return false }
            shown = .loading
            return true
        }
        if moved { await refresh() }
    }

    // MARK: The lock

    /// Asks the owner for Face ID, then loads. Does nothing while it is already asking.
    public func unlock() async {
        let began: Int? = lock.withLock {
            guard shown == .locked, open == nil, !unlocking, !policy.isAway else { return nil }
            unlocking = true
            return epoch
        }
        guard let began else { return }
        var read: (token: DashboardToken, connection: DashboardConnection)?
        if let connection = try? server.connection(), let token = try? await tokens.read(for: connection) {
            read = (token, connection)
        }
        lock.withLock {
            unlocking = false
            guard let read, epoch == began else { return }   // refused, or gone to the background meanwhile
            open = read
            policy.unlock()
            visit += 1
        }
        await refresh()
    }

    /// Drops the token and everything that came from the server. Called with `lock` held.
    private func lockNow() {
        policy.lock()
        drop()
        open = nil
        kept = [:]
        dropDetails()
        details = [:]
        selected = SelectedDay()
        if !shown.isGettingAccess { shown = .locked }
    }

    /// The app has left the screen. The lock falls after 5 minutes if the app still runs then, and otherwise
    /// when it runs again. The timer runs on until the app is active.
    public func enterBackground() {
        lock.withLock {
            guard !policy.isAway else { return }
            drop()
            dropDetails()
            policy.enterBackground()
            stay += 1
            relock = Task { [weak self, clock, stay] in
                await clock.sleep(ms: LockPolicy.backgroundLimitMs)
                self?.timeIsUp(stay: stay)
            }
        }
    }

    /// The timer of a stay has ended. It counts whatever the phone's clocks say. A
    /// cancelled timer comes here too: its stay is over, and it must not lock a later one.
    private func timeIsUp(stay ended: Int) {
        let locks: Bool = lock.withLock {
            guard policy.isAway, stay == ended else { return false }
            lockNow()
            return true
        }
        if locks { notify() }
    }

    /// The app is on its way back, and not active yet: locks when it is time, and the stay goes on.
    public func lockIfOverdue() {
        let locks: Bool = lock.withLock {
            guard isOverdue else { return false }
            lockNow()
            return true
        }
        if locks { notify() }
    }

    /// The app is active again: ends the stay, and locks when it was too long. True when it had left for the background,
    /// after which what Today shows must be asked for again; `.inactive` and back changes nothing. Not async, so that a
    /// background that follows at once finds the stay ended.
    public func enterForeground() -> Bool {
        let returned: Bool = lock.withLock {
            guard policy.isAway else { return false }
            relock?.cancel()
            relock = nil
            if policy.enterForeground() { lockNow() }
            visit += 1
            return true
        }
        if returned { notify() }   // also when it locked; the detail screens load again on a new visit
        return returned
    }

    // MARK: Getting access

    /// The owner's "Get access" or "Try again": asks for the code, unless this phone could not keep the token, which
    /// would use the code up for nothing. A button no longer on the screen (a stale tap) does nothing.
    public func getAccess() {
        let canStore = tokens.canStore()
        lock.withLock {
            guard shown.accessButton != nil, !policy.isAway else { return }
            lockNow()   // after a refusal: the old token and what it loaded
            shown = canStore ? .enteringCode(malformed: false) : .noPasscode
        }
        notify()
    }

    /// Sends the code the owner typed, once: whatever comes of it, only another tap sends again. The token goes to the
    /// store and is not kept here: the first Face ID proves that it reads back. An answer that comes after the app
    /// has left the screen still counts, as the code is used up.
    public func submit(_ typed: String) async {
        let canStore = tokens.canStore()
        let code: DashboardCode? = lock.withLock {
            guard case .enteringCode = shown, !policy.isAway else { return nil }
            guard canStore else {
                shown = .noPasscode
                return nil
            }
            let code = DashboardCode(typed: typed)
            shown = code == nil ? .enteringCode(malformed: true) : .asking
            return code
        }
        notify()
        guard let code else { return }
        let next: DashboardState
        // Not a child of the caller's task: a view that goes away must not lose a token on its way.
        switch await Task(operation: { [server] in await server.access(code) }).value {
        case .granted(let token, let connection):
            do {
                try tokens.store(token, for: connection) { (try? server.connection()) == connection }
                next = .locked
            } catch {
                next = .accessFailed(.notSaved)
            }
        case .noServer: next = .noServer
        case .failed(let failure): next = .accessFailed(failure)
        }
        lock.withLock {
            shown = next
            epoch += 1   // a search from before the token was kept says nothing
        }
        if next == .locked { showAccess() } else { notify() }
    }

    /// Leaves the code field.
    public func cancelAccess() {
        lock.withLock { if case .enteringCode = shown { shown = .locked } }
        showAccess()
    }
}

// MARK: - The detail screens

/// What a detail screen (Sleep, Trends, a metric) shows for one path.
public enum DetailState: Equatable, Sendable {
    public struct Kept: Equatable, Sendable {
        public let body: DetailBody
        /// The phone time it came at.
        public let atMs: UInt64
    }

    /// The dashboard is not open: Today's lock or access state, which every dashboard tab shows alike.
    case access(DashboardState)
    case loading
    case loaded(Kept)
    /// The last call failed; `since` is what this session loaded of the path, if anything.
    case stale(since: Kept?, reached: Bool)
    case noData, needsUpdate
}

extension DashboardState {
    /// The dashboard cannot show anything: it is locked, not set up, or its token was refused.
    var closesDetails: Bool {
        switch self {
        case .loading, .loaded, .stale, .needsUpdate, .noData: return false
        default: return true
        }
    }
}

extension DashboardModel {
    /// Counts the unlocks and the returns from the background: a detail screen loads again on each.
    public var visits: Int { lock.withLock { visit } }

    /// The face of `path`, its times written as the phone's.
    public func face(_ path: DashboardPath) -> DetailFace { DetailFace(detail(path), time: SyncStrip.phoneTime(nowMs: clock.nowMs())) }

    /// What `path` shows now. Locked as soon as a stay away is too long.
    public func detail(_ path: DashboardPath) -> DetailState {
        lock.withLock {
            if isOverdue { return .access(.locked) }
            guard open != nil, !shown.closesDetails else { return .access(shown) }
            return details[path] ?? .loading
        }
    }

    /// A detail screen came up, or asks again: Face ID first when the dashboard is locked (nothing when the app is not
    /// active or the owner is already asked), then each path. Nothing is asked of the server before the unlock.
    public func show(_ paths: [DashboardPath]) async {
        if lock.withLock({ open == nil }) {
            await refresh()   // without the token: finds what is missing, as Today does before it asks
            await unlock()
        }
        await withTaskGroup(of: Void.self) { group in
            for path in paths { group.addTask { await self.load(path) } }
        }
    }

    /// Asks the server for `path`, while unlocked and in front. What it showed stays up until the answer is there; a
    /// call for the same path already under way is joined, not sent again. Not a child of the caller's task, as `refresh`.
    func load(_ path: DashboardPath) async {
        let call: Task<DashboardFetch, Never>? = lock.withLock {
            guard let open, !policy.isAway, !shown.closesDetails else { return nil }
            if let running = detailCalls[path] { return running }
            let call = Task { [server] in await server.fetch(path, token: open.token, over: open.connection) }
            detailCalls[path] = call
            return call
        }
        guard let call else { return }
        notify()
        let answer = await call.value
        let locks: Bool = lock.withLock {
            guard detailCalls[path] == call else { return false }   // dropped by a lock or a move away, or joined
            detailCalls[path] = nil
            guard answer != .otherConnection else {
                lockNow()
                return true
            }
            record(answer, for: path)
            return false
        }
        if locks { showAccess() } else { notify() }
    }

    /// Called with `lock` held.
    private func record(_ answer: DashboardFetch, for path: DashboardPath) {
        let before: DetailState.Kept?
        switch details[path] {
        case .loaded(let kept)?, .stale(since: let kept?, _)?: before = kept
        default: before = nil
        }
        switch answer {
        case .body(let body):
            if let parsed = DetailBody.parse(body, for: path) {
                details[path] = .loaded(DetailState.Kept(body: parsed, atMs: clock.nowMs()))
            } else {
                details[path] = .stale(since: before, reached: true)
            }
        case .noData: details[path] = .noData
        case .refused: show(.refused, for: selected.day)   // as Today's own call: everything goes, "Get access"
        case .needsUpdate: details[path] = .needsUpdate
        case .otherConnection: break   // `load` locks
        case .unreachable, .failed: details[path] = .stale(since: before, reached: answer == .failed)
        }
    }

    /// Cancels the detail calls in flight, whose requests hold the token, and drops their answers. Called with `lock` held.
    private func dropDetails() {
        for call in detailCalls.values { call.cancel() }
        detailCalls = [:]
    }
}
