// The dashboard's state machine over the real client, credentials and decoder (a scripted transport), the lock's
// edges, what a lock drops, and the selected day.

import Foundation
import XCTest
@testable import OuraRing
import RingCore

final class DashboardLockPolicyTests: XCTestCase {
    private let start: UInt64 = 1_800_000_000_000

    func testItIsLockedAtLaunchAndStaysUnlockedOnTheScreen() {
        let clock = SteppedClock(start)
        var policy = LockPolicy(clock: clock)
        XCTAssertTrue(policy.isLocked)
        policy.unlock()
        clock.set(start + 86_400_000)
        XCTAssertFalse(policy.check())
        XCTAssertFalse(policy.enterForeground())
        policy.lock()
        XCTAssertTrue(policy.isLocked)
    }

    func testItLocksAtExactlyFiveMinutesInTheBackground() {
        for (away, locks) in [(0, false), (1, false), (299_999, false), (300_000, true), (300_001, true), (86_400_000, true)] as [(UInt64, Bool)] {
            let clock = SteppedClock(start)
            var policy = LockPolicy(clock: clock)
            policy.unlock()
            policy.enterBackground()
            XCTAssertTrue(policy.isInBackground)
            clock.set(start + away)
            XCTAssertEqual(policy.enterForeground(), locks, "\(away) ms")
            XCTAssertEqual(policy.isLocked, locks, "\(away) ms")
            XCTAssertFalse(policy.isInBackground)
        }
    }

    func testEachStayInTheBackgroundCountsAlone() {
        let clock = SteppedClock(start)
        var policy = LockPolicy(clock: clock)
        policy.unlock()
        for i in 1 ... 3 as ClosedRange<UInt64> {
            policy.enterBackground()
            clock.set(start + i * 299_999)
            XCTAssertFalse(policy.enterForeground())
        }
        // Reported twice, one stay counts from its start.
        policy.enterBackground()
        let left = clock.nowMs()
        clock.set(left + 200_000)
        policy.enterBackground()
        clock.set(left + 300_000)
        XCTAssertTrue(policy.enterForeground())
    }

    func testAClockSetBackLocks() {
        let clock = SteppedClock(start)
        var policy = LockPolicy(clock: clock)
        policy.unlock()
        policy.enterBackground()
        clock.set(start - 1)
        XCTAssertTrue(policy.enterForeground())
    }
}

final class DashboardModelTests: XCTestCase {
    private static let start: UInt64 = 1_800_000_000_000
    private static let noData = "{\"detail\": \"No data for this day.\", \"code\": \"no_data\"}"

    /// The token's store as the owner's Face ID answers it, and the token on its way.
    final class Access: DashboardTokenStore, DashboardAccessSource, @unchecked Sendable {
        struct Refused: Error {}
        private let lock = NSLock()
        private var _kept: DashboardToken?
        private var _asked = 0
        private var waiting: CheckedContinuation<Void, Never>?
        var refuses = false, unreadable = false, holds = false
        var arrived: DashboardToken?

        init(_ kept: DashboardToken?) { _kept = kept }

        var kept: DashboardToken? { lock.withLock { _kept } }
        var asked: Int { lock.withLock { _asked } }
        func hasToken() throws -> Bool {
            if unreadable { throw Refused() }
            return kept != nil
        }
        func read() async throws -> DashboardToken? {
            lock.withLock { _asked += 1 }
            if holds { await withCheckedContinuation { c in lock.withLock { waiting = c } } }
            if refuses { throw Refused() }
            return kept
        }
        func release() {
            lock.withLock {
                defer { waiting = nil }
                return waiting
            }?.resume()
        }
        var isWaiting: Bool { lock.withLock { waiting != nil } }
        func save(_ token: DashboardToken) throws { lock.withLock { _kept = token } }
        func take() async throws -> DashboardToken? {
            defer { arrived = nil }
            return arrived
        }
    }

    private final class World {
        let clock = SteppedClock(DashboardModelTests.start)
        let transport = ScriptedTransport()
        let access: Access
        let log = RecordingLog()
        let model: DashboardModel
        let changes = Counter()

        init(server: Bool = true, token: DashboardToken? = testDashboardToken) throws {
            let credentials = dashboardCredentials()
            if server { _ = try credentials.useServer() }
            access = Access(token)
            model = DashboardModel(server: CurrentDashboardServer(credentials: credentials, connections: FakeConnections(transport), log: log),
                                   tokens: access, access: access, clock: clock)
            model.onChange { [changes] in changes.add() }
        }

        /// Unlocked, with 2026-12-10 shown as the latest day.
        static func loaded() async throws -> World {
            let w = try World()
            w.transport.then(json(200, dashboardPage("2026-12-10", prev: "2026-12-09")))
            await w.model.unlock()
            XCTAssertEqual(w.shownDay, "2026-12-10")
            return w
        }

        var shownDay: String? {
            switch model.state {
            case .loaded(let page): return page.day.text
            case .stale(since: let kept?, _): return kept.page.day.text + " (stale)"
            default: return nil
            }
        }

        var queries: [String?] { transport.requests.map(\.url.query) }
    }

    /// The texts of everything a value holds, as a debugger would list it.
    private func held(_ model: DashboardModel) -> String {
        var out = ""
        dump(model, to: &out)
        return out
    }

    // MARK: The states

    func testWhatIsMissingIsShownInOrder() async throws {
        let bare = try World(server: false, token: nil)
        XCTAssertEqual(bare.model.state, .locked)
        await bare.model.refresh()
        XCTAssertEqual(bare.model.state, .noServer)
        let noToken = try World(token: nil)
        await noToken.model.refresh()
        XCTAssertEqual(noToken.model.state, .noAccess)
        await noToken.model.unlock()
        XCTAssertEqual(noToken.model.state, .noAccess)
        let ready = try World()
        await ready.model.refresh()
        XCTAssertEqual(ready.model.state, .locked)
        let unreadable = try World()
        unreadable.access.unreadable = true
        await unreadable.model.refresh()
        XCTAssertEqual(unreadable.model.state, .locked, "a store that cannot tell is not one without a token")
        for w in [bare, noToken, ready, unreadable] { XCTAssertEqual(w.transport.requests.count, 0, "nothing is asked while locked") }
    }

    func testUnlockLoadsTheLatestDay() async throws {
        let w = try World()
        w.transport.hold()
        w.transport.then(json(200, dashboardPage("2026-12-10")))
        let model = w.model, transport = w.transport
        let run = Task { await model.unlock() }
        await waitUntil("the call") { transport.waiting == 1 }
        XCTAssertEqual(model.state, .loading)
        transport.release()
        await run.value
        XCTAssertEqual(w.shownDay, "2026-12-10")
        XCTAssertEqual(w.queries, ["day=latest"])
        XCTAssertEqual(w.transport.requests.first?.headers["Authorization"], "Bearer " + testDashboardTokenText)
        XCTAssertGreaterThanOrEqual(w.changes.value, 2)
        await model.unlock()
        XCTAssertEqual(w.access.asked, 1, "already unlocked")
    }

    func testARefusedOwnerStaysLocked() async throws {
        let w = try World()
        w.access.refuses = true
        await w.model.unlock()
        XCTAssertEqual(w.model.state, .locked)
        XCTAssertEqual(w.transport.requests.count, 0)
        w.access.refuses = false
        w.transport.then(json(404, Self.noData))
        await w.model.unlock()
        XCTAssertEqual(w.model.state, .noData)
    }

    func testTheOwnerIsAskedOnceAtATime() async throws {
        let w = try World()
        w.access.holds = true
        w.transport.then(json(404, Self.noData))
        let model = w.model, access = w.access
        let first = Task { await model.unlock() }
        await waitUntil("Face ID") { access.isWaiting }
        await model.unlock()
        XCTAssertEqual(access.asked, 1)
        access.release()
        await first.value
        XCTAssertEqual(model.state, .noData)
    }

    func testEachAnswerIsItsState() async throws {
        func code(_ status: Int, _ code: String) -> ScriptedTransport.Answer { errorBody(status, code) }
        let cases: [(ScriptedTransport.Answer, DashboardState)] = [
            (json(404, Self.noData), .noData), (code(401, "bad_token"), .refused), (code(403, "scope"), .needsUpdate),
            (code(404, "not_found"), .needsUpdate), (code(500, "internal"), .stale(since: nil, reached: true)),
            (.failure(.network), .stale(since: nil, reached: false)),
        ]
        for (answer, expected) in cases {
            let w = try World()
            w.transport.then(answer)
            await w.model.unlock()
            XCTAssertEqual(w.model.state, expected)
            XCTAssertNotNil(expected.text)
        }
        XCTAssertTrue(try XCTUnwrap(DashboardState.refused.text).contains("add-dash again"))
        XCTAssertEqual(DashboardState.needsUpdate.text, "Your server or this app needs an update.")
        XCTAssertEqual(DashboardState.noData.text, "No data yet.")
    }

    func testAFailedRefreshKeepsThePageAndItsTime() async throws {
        let w = try await World.loaded()
        w.clock.set(Self.start + 60_000)
        w.transport.then(.failure(.timeout))
        await w.model.refresh()
        guard case .stale(since: let kept?, reached: false) = w.model.state else { return XCTFail("\(w.model.state)") }
        XCTAssertEqual(kept.atMs, Self.start)
        XCTAssertEqual(kept.page.day.text, "2026-12-10")
        // It stays up while the next try runs, and goes back to loaded.
        w.transport.hold()
        w.transport.then(json(200, dashboardPage("2026-12-10", fallback: "Newer.")))
        let model = w.model, transport = w.transport
        let run = Task { await model.refresh() }
        await waitUntil("the call") { transport.waiting == 1 }
        XCTAssertEqual(w.shownDay, "2026-12-10 (stale)")
        transport.release()
        await run.value
        guard case .loaded(let page) = model.state else { return XCTFail("\(model.state)") }
        XCTAssertEqual(page.sections.first?.fallback, "Newer.")
    }

    func testARefusalDropsThePages() async throws {
        let w = try await World.loaded()
        w.transport.then(errorBody(401, "bad_token"))
        await w.model.refresh()
        XCTAssertEqual(w.model.state, .refused)
        w.transport.then(.failure(.network))
        await w.model.refresh()
        XCTAssertEqual(w.model.state, .stale(since: nil, reached: false))
    }

    // MARK: The day

    func testTheDaysBeforeAndAfter() async throws {
        let w = try await World.loaded()
        XCTAssertEqual(w.model.day.previous?.text, "2026-12-09")
        XCTAssertNil(w.model.day.next)
        await w.model.nextDay()
        XCTAssertEqual(w.queries, ["day=latest"], "there is no next day")
        w.transport.then(json(200, dashboardPage("2026-12-09", prev: "2026-12-05", next: "2026-12-10")))
        await w.model.previousDay()
        XCTAssertEqual(w.shownDay, "2026-12-09")
        w.transport.then(json(200, dashboardPage("2026-12-05", next: "2026-12-09")))
        await w.model.previousDay()
        XCTAssertEqual(w.model.day.day.text, "2026-12-05")
        XCTAssertNil(w.model.day.previous)
        await w.model.previousDay()
        w.transport.then(json(200, dashboardPage("2026-12-09", prev: "2026-12-05", next: "2026-12-10")))
        await w.model.nextDay()
        w.transport.then(json(200, dashboardPage("2026-12-10", prev: "2026-12-09")))
        await w.model.latestDay()
        XCTAssertEqual(w.model.day.day, .latest)
        XCTAssertEqual(w.shownDay, "2026-12-10")
        XCTAssertEqual(w.queries, ["day=latest", "day=2026-12-09", "day=2026-12-05", "day=2026-12-09", "day=latest"])
    }

    /// Offline, a day not loaded before has nothing to show and the owner can go back to the one that was.
    func testADayThatDoesNotLoadCanBeLeft() async throws {
        let w = try await World.loaded()
        for _ in 0 ..< 2 { w.transport.then(.failure(.network)) }
        await w.model.previousDay()
        XCTAssertEqual(w.model.state, .stale(since: nil, reached: false), "never another day's page")
        XCTAssertEqual(w.model.day.next?.text, "2026-12-10")
        await w.model.nextDay()
        XCTAssertEqual(w.shownDay, "2026-12-10 (stale)")
        XCTAssertEqual(w.model.day.previous?.text, "2026-12-09", "from the page kept")
    }

    /// The answer for a day left meanwhile is dropped, whenever it comes.
    func testALateAnswerForAnotherDayIsDropped() async throws {
        let w = try await World.loaded()
        let model = w.model, transport = w.transport
        transport.hold()
        let answer: @Sendable (HTTPRequest) -> ScriptedTransport.Answer = { request in
            json(200, dashboardPage(request.url.query == "day=latest" ? "2026-12-10" : "2026-12-09"))
        }
        transport.then(answer)
        transport.then(answer)
        let slow = Task { await model.previousDay() }
        await waitUntil("the first call") { transport.waiting == 1 }
        let latest = Task { await model.latestDay() }
        await waitUntil("the second call") { transport.waiting == 2 }
        transport.release()
        await slow.value
        await latest.value
        XCTAssertEqual(w.shownDay, "2026-12-10")
        XCTAssertEqual(model.day.day, .latest)
    }

    // MARK: The lock

    func testFiveMinutesInTheBackgroundDropEverything() async throws {
        let w = try await World.loaded()
        XCTAssertTrue(held(w.model).contains("2026-12-10"))
        w.model.enterBackground()
        w.clock.set(Self.start + 299_999)
        w.transport.then(json(200, dashboardPage("2026-12-10", prev: "2026-12-09")))
        await w.model.enterForeground()
        XCTAssertEqual(w.shownDay, "2026-12-10", "one millisecond short: still unlocked, and asked again")
        XCTAssertEqual(w.transport.requests.count, 2)
        w.model.enterBackground()
        w.clock.set(Self.start + 299_999 + 300_000)
        await w.model.enterForeground()
        XCTAssertEqual(w.model.state, .locked)
        XCTAssertEqual(w.model.day, SelectedDay())
        XCTAssertFalse(held(w.model).contains("2026-12"), "a response is still in memory")
        await w.model.refresh()
        await w.model.previousDay()
        await w.model.latestDay()
        XCTAssertEqual(w.transport.requests.count, 2, "no token is left to ask with")
        XCTAssertEqual(w.access.asked, 1)
        w.transport.then(.failure(.network))
        await w.model.unlock()
        XCTAssertEqual(w.access.asked, 2, "the owner is asked again")
        XCTAssertEqual(w.model.state, .stale(since: nil, reached: false), "no page was kept")
    }

    /// An app that still runs in the background (a ring sync) locks there, not only when it is seen again.
    func testItLocksWhileStillInTheBackground() async throws {
        let w = try await World.loaded()
        let model = w.model, clock = w.clock
        model.enterBackground()
        await waitUntil("the timer") { clock.sleeping == 1 }
        clock.set(Self.start + 299_999)
        XCTAssertEqual(w.shownDay, "2026-12-10")
        clock.set(Self.start + 300_000)
        await waitUntil("the lock") { model.state == .locked }
        XCTAssertFalse(held(model).contains("2026-12"))
    }

    /// Foreground only: the call in flight is cancelled and dropped, and none starts until the app is back.
    func testNothingIsAskedInTheBackground() async throws {
        let w = try await World.loaded()
        let model = w.model, transport = w.transport
        transport.hold()
        let cancelled = ResultFlag()
        transport.then { _ in
            if Task.isCancelled { cancelled.set() }
            return json(200, dashboardPage("2026-12-10", fallback: "Late."))
        }
        let run = Task { await model.refresh() }
        await waitUntil("the call") { transport.waiting == 1 }
        model.enterBackground()
        transport.release()
        await run.value
        XCTAssertTrue(cancelled.isSet, "the request, which holds the token, is cancelled")
        guard case .loaded(let page) = model.state else { return XCTFail("\(model.state)") }
        XCTAssertEqual(page.sections.first?.fallback, "A section.", "the answer of a call left behind is dropped")
        await model.refresh()
        await model.unlock()
        XCTAssertEqual(transport.requests.count, 2)
        transport.then(json(200, dashboardPage("2026-12-10")))
        await model.enterForeground()
        XCTAssertEqual(transport.requests.count, 3)
        await model.enterForeground()
        XCTAssertEqual(transport.requests.count, 3, "inactive and back is not a return")
    }

    /// The answer of a call made before a lock does not come back after it.
    func testALockDropsTheCallInFlight() async throws {
        let w = try await World.loaded()
        let model = w.model, transport = w.transport
        transport.hold()
        transport.then(json(200, dashboardPage("2026-12-10")))
        let run = Task { await model.refresh() }
        await waitUntil("the call") { transport.waiting == 1 }
        model.enterBackground()
        w.clock.set(Self.start + 300_000)
        let back = Task { await model.enterForeground() }   // a lock that fails would call, and wait for the release
        await waitUntil("the lock") { model.state == .locked }
        transport.release()
        await back.value
        await run.value
        XCTAssertEqual(model.state, .locked)
        XCTAssertFalse(held(model).contains("2026-12"))
    }

    /// Face ID answered after the app has left the screen does not unlock it.
    func testAnUnlockLeftBehindDoesNotCount() async throws {
        let w = try World()
        w.access.holds = true
        let model = w.model, access = w.access
        let run = Task { await model.unlock() }
        await waitUntil("Face ID") { access.isWaiting }
        model.enterBackground()
        access.release()
        await run.value
        XCTAssertEqual(model.state, .locked)
        await model.enterForeground()
        XCTAssertEqual(model.state, .locked)
        XCTAssertEqual(w.transport.requests.count, 0)
    }

    // MARK: Access

    func testANewTokenIsKeptAndOpenedByTheOwner() async throws {
        let w = try World(token: nil)
        let none = try await w.model.takeAccess()
        XCTAssertFalse(none)
        w.access.arrived = testDashboardToken
        let taken = try await w.model.takeAccess()
        XCTAssertTrue(taken)
        XCTAssertEqual(w.access.kept, testDashboardToken)
        XCTAssertEqual(w.model.state, .locked)
        // A later one replaces the one in use, and what that one loaded is dropped.
        w.transport.then(json(200, dashboardPage("2026-12-10")))
        await w.model.unlock()
        let newer = try XCTUnwrap(DashboardToken("cod1_89abcdef_" + String(repeating: "C", count: 43)))
        w.access.arrived = newer
        _ = try await w.model.takeAccess()
        XCTAssertEqual(w.model.state, .locked)
        w.transport.then(json(404, Self.noData))
        await w.model.unlock()
        XCTAssertEqual(w.transport.requests.last?.headers["Authorization"], newer.authorization)
    }
}
