// The dashboard's state machine over the real client, credentials and decoder (a scripted transport), the lock's
// edges, what a lock drops, and the selected day.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

final class DashboardLockPolicyTests: XCTestCase {
    private let start: UInt64 = 1_800_000_000_000

    func testItIsLockedAtLaunchAndStaysUnlockedOnTheScreen() {
        let clock = SteppedClock(start)
        var policy = LockPolicy(clock: clock)
        XCTAssertTrue(policy.isLocked)
        policy.unlock()
        clock.set(start + 86_400_000)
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
            XCTAssertTrue(policy.isAway)
            clock.set(start + away)
            XCTAssertEqual(policy.enterForeground(), locks, "\(away) ms")
            XCTAssertEqual(policy.isLocked, locks, "\(away) ms")
            XCTAssertFalse(policy.isAway)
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

    /// The phone's time can be set in any direction during a stay; only the monotonic clock measures it, and a reading
    /// that cannot measure it locks.
    func testOnlyTheMonotonicClockMeasuresAStay() {
        func at(_ ms: UInt64) -> MonoReading { SteppedClock.reading(start + ms) }
        let cases: [(String, wall: UInt64, MonoReading?, locks: Bool)] = [
            ("set back by two of six minutes", start + 240_000, at(360_000), true),
            ("set back past the start, after a minute", start - 3_600_000, at(60_000), false),
            ("set forward, after a minute", start + 86_400_000, at(60_000), false),
            ("one millisecond short", start, at(299_999), false), ("the limit", start, at(300_000), true),
            ("no reading", start + 1_000, nil, true), ("a reading that went back", start + 1_000, SteppedClock.reading(start - 1), true),
            ("another process", start + 1_000, MonoReading(ms: start + 1_000, process: UUID()), true),
        ]
        for (what, wall, reading, locks) in cases {
            let clock = SteppedClock(start)
            var policy = LockPolicy(clock: clock)
            policy.unlock()
            policy.enterBackground()
            clock.set(wall, monotonic: reading)
            XCTAssertEqual(policy.enterForeground(), locks, what)
        }
        // No reading when the app left: nothing measures the stay.
        let clock = SteppedClock(start)
        clock.set(start, monotonic: nil)
        var policy = LockPolicy(clock: clock)
        policy.unlock()
        policy.enterBackground()
        clock.set(start + 1_000)
        XCTAssertTrue(policy.enterForeground())
        // Nor does a reading that works when the same stay is reported again: it is not the stay's start.
        policy.unlock()
        clock.set(start, monotonic: nil)
        policy.enterBackground()
        clock.set(start + 400_000)
        policy.enterBackground()
        clock.set(start + 401_000)
        XCTAssertTrue(policy.enterForeground())
    }
}

/// A clock whose sleeps end only when the test says so, in any order: not by its time, nor when they are cancelled.
private final class HandClock: RingClock, @unchecked Sendable {
    private let lock = NSLock()
    private var now: UInt64
    private var sleeps: [CheckedContinuation<Void, Never>?] = []
    private let reading: MonoReading

    init(_ now: UInt64) { (self.now, reading) = (now, SteppedClock.reading(now)) }
    func nowMs() -> UInt64 { lock.withLock { now } }
    /// Stands still: by this clock no stay is ever too long.
    func monotonic() -> MonoReading? { reading }
    func set(_ time: UInt64) { lock.withLock { now = time } }
    /// How many sleeps have started.
    var started: Int { lock.withLock { sleeps.count } }
    func sleep(ms: UInt64) async { await withCheckedContinuation { c in lock.withLock { sleeps.append(c) } } }
    func wake(_ index: Int) {
        lock.withLock {
            defer { sleeps[index] = nil }
            return sleeps[index]
        }?.resume()
    }
}

extension DashboardModel {
    /// The app on the screen again with Today up, as TodayScreen does it (without asking for Face ID).
    func comeBack() async { if enterForeground() { await refresh() } }
}

/// The texts of everything a value holds, as a debugger would list it.
func held(_ model: DashboardModel) -> String {
    var out = ""
    dump(model, to: &out)
    return out
}

final class DashboardModelTests: XCTestCase {
    private static let start: UInt64 = 1_800_000_000_000
    private static let noData = "{\"detail\": \"No data for this day.\", \"code\": \"no_data\"}"

    private final class World {
        let clock = SteppedClock(DashboardModelTests.start)
        let transport = ScriptedTransport()
        let tokens: OwnedTokens
        let credentials = dashboardCredentials()
        let log = RecordingLog()
        let model: DashboardModel
        let changes = Counter()

        init(server: Bool = true, token: DashboardToken? = testDashboardToken) throws {
            if server { _ = try credentials.useServer() }
            tokens = OwnedTokens(token)
            model = DashboardModel(server: CurrentDashboardServer(credentials: credentials, connections: FakeConnections(transport), log: log),
                                   tokens: tokens, clock: clock)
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

    // MARK: The states

    func testWhatIsMissingIsShownInOrder() async throws {
        let bare = try World(server: false, token: nil)
        XCTAssertEqual(bare.model.state, .locked)
        await bare.model.refresh()
        XCTAssertEqual(bare.model.state, .noServer)
        let noToken = try World(token: nil)
        await noToken.model.refresh()
        XCTAssertEqual(noToken.model.state, .noAccess(device: testDevice))
        await noToken.model.unlock()
        XCTAssertEqual(noToken.model.state, .noAccess(device: testDevice))
        XCTAssertEqual(noToken.tokens.asked, 0)
        let ready = try World()
        await ready.model.refresh()
        XCTAssertEqual(ready.model.state, .locked)
        let unreadable = try World()
        unreadable.tokens.unreadable = true
        await unreadable.model.refresh()
        XCTAssertEqual(unreadable.model.state, .locked, "a store that cannot tell is not one without a token")
        XCTAssertEqual(unreadable.tokens.kept, [testDashboardToken], "and deletes nothing")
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
        XCTAssertEqual(w.tokens.asked, 1, "already unlocked")
    }

    func testARefusedOwnerStaysLocked() async throws {
        let w = try World()
        w.tokens.refuses = true
        await w.model.unlock()
        XCTAssertEqual(w.model.state, .locked)
        XCTAssertEqual(w.transport.requests.count, 0)
        w.tokens.refuses = false
        w.transport.then(json(404, Self.noData))
        await w.model.unlock()
        XCTAssertEqual(w.model.state, .noData)
    }

    func testTheOwnerIsAskedOnceAtATime() async throws {
        let w = try World()
        w.tokens.holds = true
        w.transport.then(json(404, Self.noData))
        let model = w.model, access = w.tokens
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
            (json(404, Self.noData), .noData), (code(401, "bad_token"), .refused(device: testDevice)), (code(403, "scope"), .needsUpdate),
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

    /// Audit m2: once the server says that a day has no data, the page it had is not shown as an old one either, by its
    /// date or as the latest day; another day's stays. An answer for the latest day says that there is no day at all.
    func testADayWithoutDataLeavesNoOldPage() async throws {
        let w = try await World.loaded()
        w.transport.then(json(200, dashboardPage("2026-12-09", next: "2026-12-10")))
        await w.model.previousDay()
        w.transport.then(json(404, Self.noData))
        await w.model.nextDay()
        XCTAssertEqual(w.model.state, .noData)
        for _ in 0 ..< 3 { w.transport.then(.failure(.network)) }
        await w.model.refresh()
        XCTAssertEqual(w.model.state, .stale(since: nil, reached: false), "by its date")
        await w.model.latestDay()
        XCTAssertEqual(w.model.state, .stale(since: nil, reached: false), "as the latest day")

        let other = try await World.loaded()
        other.transport.then(json(404, Self.noData))
        await other.model.previousDay()
        other.transport.then(.failure(.network))
        await other.model.nextDay()
        XCTAssertEqual(other.shownDay, "2026-12-10 (stale)")
        other.transport.then(json(404, Self.noData))
        await other.model.latestDay()
        XCTAssertEqual(other.model.state, .noData)
        XCTAssertFalse(held(other.model).contains("A section."), "no page is left")
    }

    func testARefusalDropsThePages() async throws {
        let w = try await World.loaded()
        w.transport.then(errorBody(401, "bad_token"))
        await w.model.refresh()
        XCTAssertEqual(w.model.state, .refused(device: testDevice))
        w.transport.then(.failure(.network))
        await w.model.refresh()
        XCTAssertEqual(w.model.state, .stale(since: nil, reached: false))
    }

    // MARK: Another bundle

    /// Every way the credentials can change: another host, port, server CA, client certificate or name.
    private static func otherBundles() -> [(String, BundleParts, UInt8)] {
        func parts(_ change: (inout BundleParts) -> Void) -> BundleParts {
            var bundle = BundleParts()
            change(&bundle)
            return bundle
        }
        return [("host", parts { $0.baseURL = "https://other.example.test:27443" }, 9), ("port", parts { $0.baseURL = "https://ring.example.test:27444" }, 9),
                ("CA", parts { $0.caDER = madeUpCertificate(notAfter: "360101000000Z", seed: 8) }, 9), ("certificate", BundleParts(), 10),
                ("name", parts { $0.name = "phone-2" }, 9)]
    }

    /// The token and the pages are dropped, and nothing is sent with that token to whatever is in force now.
    func testAnotherBundleLocks() async throws {
        for (what, bundle, seed) in Self.otherBundles() {
            let w = try await World.loaded()
            _ = try w.credentials.useServer(bundle, seed: seed)
            await w.model.refresh()
            XCTAssertEqual(w.model.state, .noAccess(device: bundle.name), "\(what): the token is not this connection's")
            XCTAssertEqual(w.model.day, SelectedDay(), what)
            XCTAssertFalse(held(w.model).contains("2026-12"), what)
            await w.model.refresh()
            await w.model.latestDay()
            XCTAssertEqual(w.transport.requests.count, 1, what)
            // Nor is the owner asked for a token that would not be given out.
            await w.model.unlock()
            XCTAssertEqual(w.tokens.asked, 1, what)
            XCTAssertEqual(w.transport.requests.count, 1, what)
            XCTAssertEqual(w.tokens.kept, [testDashboardToken], "\(what): looking deletes nothing")
            try w.model.bundleChanged()   // as the importer does
            XCTAssertEqual(w.tokens.kept, [], what)
            XCTAssertEqual(w.model.state, .noAccess(device: bundle.name), what)
        }
        // The same bundle again changes nothing. A move by day and a return from the background find the change too.
        let same = try await World.loaded()
        _ = try same.credentials.useServer()
        same.transport.then(json(200, dashboardPage("2026-12-10", prev: "2026-12-09")))
        await same.model.refresh()
        XCTAssertEqual(same.shownDay, "2026-12-10")
        _ = try same.credentials.useServer(Self.otherBundles()[0].1)
        await same.model.previousDay()
        XCTAssertEqual(same.model.state, .noAccess(device: testDevice))
        XCTAssertEqual(same.transport.requests.count, 2)
        let away = try await World.loaded()
        away.model.enterBackground()
        _ = try away.credentials.useServer(Self.otherBundles()[0].1)
        await away.model.comeBack()
        XCTAssertEqual(away.model.state, .noAccess(device: testDevice))
        XCTAssertEqual(away.transport.requests.count, 1)
    }

    /// Imported while a call is out: its answer, from the server left, is not shown.
    func testAnotherBundleDuringACallLocks() async throws {
        let w = try await World.loaded()
        let model = w.model, transport = w.transport
        transport.hold()
        transport.then(json(200, dashboardPage("2026-12-10")))
        let run = Task { await model.refresh() }
        await waitUntil("the call") { transport.waiting == 1 }
        _ = try w.credentials.useServer(Self.otherBundles()[0].1)
        transport.release()
        await run.value
        XCTAssertEqual(model.state, .noAccess(device: testDevice))
        XCTAssertFalse(held(model).contains("2026-12"))
    }

    /// Imported while the owner is asked: the token was read for the server left.
    func testAnotherBundleDuringFaceIDLocks() async throws {
        let w = try World()
        w.tokens.holds = true
        let model = w.model, tokens = w.tokens
        let run = Task { await model.unlock() }
        await waitUntil("Face ID") { tokens.isWaiting }
        _ = try w.credentials.useServer(Self.otherBundles()[0].1)
        tokens.release()
        await run.value
        XCTAssertEqual(model.state, .noAccess(device: testDevice))
        XCTAssertEqual(w.transport.requests.count, 0)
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
        await w.model.comeBack()
        XCTAssertEqual(w.shownDay, "2026-12-10", "one millisecond short: still unlocked, and asked again")
        XCTAssertEqual(w.transport.requests.count, 2)
        w.model.enterBackground()
        w.clock.set(Self.start + 299_999 + 300_000)
        await w.model.comeBack()
        XCTAssertEqual(w.model.state, .locked)
        XCTAssertEqual(w.model.day, SelectedDay())
        XCTAssertFalse(held(w.model).contains("2026-12"), "a response is still in memory")
        await w.model.refresh()
        await w.model.previousDay()
        await w.model.latestDay()
        XCTAssertEqual(w.transport.requests.count, 2, "no token is left to ask with")
        XCTAssertEqual(w.tokens.asked, 1)
        w.transport.then(.failure(.network))
        await w.model.unlock()
        XCTAssertEqual(w.tokens.asked, 2, "the owner is asked again")
        XCTAssertEqual(w.model.state, .stale(since: nil, reached: false), "no page was kept")
    }

    /// Audit B1: suspended for six minutes, with the phone's time set back by two of them. The timer has not run.
    func testASuspendedStayWithTheClockSetBackLocks() async throws {
        let w = try await World.loaded()
        w.model.enterBackground()
        w.clock.set(Self.start + 240_000, monotonic: SteppedClock.reading(Self.start + 360_000))
        XCTAssertEqual(w.model.state, .locked, "a view drawn before the app's phase is told")
        XCTAssertEqual(w.model.day, SelectedDay())
        await w.model.comeBack()
        XCTAssertEqual(w.model.state, .locked)
        XCTAssertFalse(held(w.model).contains("2026-12"), "a response is still in memory")
        XCTAssertEqual(w.transport.requests.count, 1, "no token is left to ask with")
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

    /// Unlocked with a page, in the background, with the timer running.
    private func leftBehind(_ clock: HandClock, _ transport: ScriptedTransport) async throws -> DashboardModel {
        let credentials = dashboardCredentials()
        _ = try credentials.useServer()
        let server = CurrentDashboardServer(credentials: credentials, connections: FakeConnections(transport), log: RecordingLog())
        let model = DashboardModel(server: server, tokens: OwnedTokens(testDashboardToken), clock: clock)
        transport.then(json(200, dashboardPage("2026-12-10")))
        await model.unlock()
        model.enterBackground()
        await waitUntil("the timer") { clock.started == 1 }
        return model
    }

    /// The timer's end locks whatever the phone's clocks say then.
    func testTheTimerLocksWhateverTheClockSays() async throws {
        for now in [Self.start + 299_999, Self.start + 60_000, Self.start, Self.start - 3_600_000] {
            let clock = HandClock(Self.start)
            let model = try await leftBehind(clock, ScriptedTransport())
            clock.set(now)
            XCTAssertNotEqual(model.state, .locked)
            clock.wake(0)
            await waitUntil("the lock at \(now)") { model.state == .locked }
            XCTAssertFalse(held(model).contains("2026-12"))
            await model.comeBack()
            XCTAssertEqual(model.state, .locked)
        }
    }

    /// A timer that ends after its stay, too late for its cancel, locks nothing: not the app on the screen, and
    /// not the next stay, whose own timer still does.
    func testAnOldTimerNeverLocksALaterStay() async throws {
        let clock = HandClock(Self.start), transport = ScriptedTransport()
        let model = try await leftBehind(clock, transport)
        for _ in 0 ..< 2 { transport.then(json(200, dashboardPage("2026-12-10"))) }
        await model.comeBack()
        model.enterBackground()
        await waitUntil("the second timer") { clock.started == 2 }
        await model.comeBack()
        model.enterBackground()
        await waitUntil("the third timer") { clock.started == 3 }
        clock.wake(0)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNotEqual(model.state, .locked, "the first stay's timer, in the third")
        transport.then(json(200, dashboardPage("2026-12-10")))
        await model.comeBack()
        clock.wake(1)
        clock.wake(2)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNotEqual(model.state, .locked, "the ended stays' timers, on the screen")
        // A fourth stay's own timer locks it.
        model.enterBackground()
        await waitUntil("the fourth timer") { clock.started == 4 }
        clock.wake(3)
        await waitUntil("the lock") { model.state == .locked }
    }

    /// Back on the screen no timer is left running.
    func testTheReturnEndsTheTimer() async throws {
        let w = try await World.loaded()
        let clock = w.clock
        for _ in 0 ..< 3 {
            w.model.enterBackground()
            await waitUntil("the timer") { clock.sleeping == 1 }
            w.transport.then(json(200, dashboardPage("2026-12-10")))
            await w.model.comeBack()
            await waitUntil("no timer") { clock.sleeping == 0 }
        }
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
        await model.comeBack()
        XCTAssertEqual(transport.requests.count, 3)
        await model.comeBack()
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
        let back = Task { await model.comeBack() }   // a lock that fails would call, and wait for the release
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
        w.tokens.holds = true
        let model = w.model, access = w.tokens
        let run = Task { await model.unlock() }
        await waitUntil("Face ID") { access.isWaiting }
        model.enterBackground()
        access.release()
        await run.value
        XCTAssertEqual(model.state, .locked)
        await model.comeBack()
        XCTAssertEqual(model.state, .locked)
        XCTAssertEqual(w.transport.requests.count, 0)
    }
}
