// The detail screens' states on the dashboard's one lock: nothing is asked before the unlock, each answer is its
// state, a lock or a refusal drops what they loaded, a move to the background drops their calls, another bundle locks,
// and the same call is never sent twice at once.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

final class DashboardDetailModelTests: XCTestCase {
    private static let start: UInt64 = 1_800_000_000_000
    private static let week = DashboardPath.week(end: .latest)

    private final class World {
        let clock = SteppedClock(DashboardDetailModelTests.start)
        let transport = ScriptedTransport()
        let tokens: OwnedTokens
        let credentials = dashboardCredentials()
        let model: DashboardModel

        init(token: DashboardToken? = testDashboardToken) throws {
            _ = try credentials.useServer()
            tokens = OwnedTokens(token)
            model = DashboardModel(server: CurrentDashboardServer(credentials: credentials, connections: FakeConnections(transport), log: RecordingLog()),
                                   tokens: tokens, clock: clock)
        }

        /// Unlocked through a detail screen: Today's page, then the week.
        static func showingWeek() async throws -> World {
            let w = try World()
            w.transport.then(json(200, dashboardPage("2026-12-10")))
            w.transport.then(json(200, try weekBody()))
            await w.model.show([DashboardDetailModelTests.week])
            guard case .loaded = w.model.detail(DashboardDetailModelTests.week) else { throw TimedOut(what: "the week: \(w.model.detail(week))") }
            return w
        }

        var paths: [String] { transport.requests.map(\.url.path) }
    }

    private static func weekBody() throws -> String { String(decoding: try DashboardDetailPagesTests.fixture("week_export_only"), as: UTF8.self) }
    /// A text of the week fixture, to look for in memory.
    private static let headline = "A tough week for recovery."

    func testNothingIsAskedBeforeTheUnlock() async throws {
        let w = try World()
        XCTAssertEqual(w.model.detail(Self.week), .access(.locked))
        await w.model.load(Self.week)
        XCTAssertEqual(w.transport.requests.count, 0)
        w.tokens.refuses = true
        await w.model.show([Self.week, .metrics])
        XCTAssertEqual(w.tokens.asked, 1)
        XCTAssertEqual(w.transport.requests.count, 0, "a refused owner: nothing is asked of the server")
        XCTAssertEqual(w.model.detail(.metrics), .access(.locked))
        let bare = try World(token: nil)
        await bare.model.show([Self.week])
        XCTAssertEqual(bare.model.detail(Self.week), .access(.noAccess(device: testDevice)), "the tab says what is missing, as Today")
        XCTAssertEqual(bare.tokens.asked, 0)
        XCTAssertEqual(bare.transport.requests.count, 0)
    }

    func testShowUnlocksOnceThenLoads() async throws {
        let w = try await World.showingWeek()
        XCTAssertEqual(w.tokens.asked, 1)
        XCTAssertEqual(w.paths, ["/api/app/v1/today", "/api/app/v1/week"])
        guard case .loaded(let kept) = w.model.detail(Self.week), case .week(let page) = kept.body else { return XCTFail() }
        XCTAssertEqual(page.headline, Self.headline)
        XCTAssertEqual(kept.atMs, Self.start)
        XCTAssertEqual(w.model.detail(.metrics), .loading, "not asked yet")
        w.transport.then(json(200, String(decoding: try DashboardDetailPagesTests.fixture("metrics_mixed"), as: UTF8.self)))
        await w.model.show([.metrics])
        XCTAssertEqual(w.tokens.asked, 1, "open: not asked again")
        guard case .loaded = w.model.detail(.metrics) else { return XCTFail("\(w.model.detail(.metrics))") }
    }

    func testEachAnswerIsItsState() async throws {
        func code(_ status: Int, _ code: String) -> ScriptedTransport.Answer { errorBody(status, code) }
        let cases: [(ScriptedTransport.Answer, DetailState)] = [
            (code(404, "no_data"), .noData), (code(403, "scope"), .needsUpdate), (code(404, "not_found"), .needsUpdate),
            (code(400, "bad_query"), .stale(since: nil, reached: true)), (code(500, "internal"), .stale(since: nil, reached: true)),
            (json(200, "{\"contract\": 1}"), .stale(since: nil, reached: true)), (.failure(.network), .stale(since: nil, reached: false)),
            (.failure(.tooLarge), .stale(since: nil, reached: true)),
        ]
        for (answer, expected) in cases {
            let w = try await World.showingWeek()
            w.transport.then(answer)
            await w.model.load(.metrics)
            XCTAssertEqual(w.model.detail(.metrics), expected, "\(answer)")
            guard case .loaded = w.model.detail(Self.week) else { return XCTFail("another path keeps its page") }
        }
    }

    /// 401 on any screen is the dashboard's: every page goes, and every tab offers "Get access".
    func testARefusalDropsEverything() async throws {
        let w = try await World.showingWeek()
        w.transport.then(errorBody(401, "bad_token"))
        await w.model.load(.metrics)
        XCTAssertEqual(w.model.detail(.metrics), .access(.refused(device: testDevice)))
        XCTAssertEqual(w.model.detail(Self.week), .access(.refused(device: testDevice)))
        XCTAssertEqual(w.model.state, .refused(device: testDevice))
        XCTAssertEqual(w.model.state.accessButton, .getAccess)
        XCTAssertFalse(held(w.model).contains(Self.headline))
    }

    func testAFailureKeepsThePageAndItsTime() async throws {
        let w = try await World.showingWeek()
        w.clock.set(Self.start + 60_000)
        w.transport.then(.failure(.timeout))
        await w.model.load(Self.week)
        guard case .stale(since: let kept?, reached: false) = w.model.detail(Self.week) else { return XCTFail("\(w.model.detail(Self.week))") }
        XCTAssertEqual(kept.atMs, Self.start)
        // Still kept over a second failure, then replaced; no data drops it.
        w.transport.then(errorBody(500, "internal"))
        await w.model.load(Self.week)
        guard case .stale(since: _?, reached: true) = w.model.detail(Self.week) else { return XCTFail("\(w.model.detail(Self.week))") }
        w.transport.then(json(200, try Self.weekBody()))
        await w.model.load(Self.week)
        guard case .loaded(let again) = w.model.detail(Self.week) else { return XCTFail() }
        XCTAssertEqual(again.atMs, Self.start + 60_000)
        w.transport.then(errorBody(404, "no_data"))
        await w.model.load(Self.week)
        XCTAssertEqual(w.model.detail(Self.week), .noData)
        XCTAssertFalse(held(w.model).contains(Self.headline))
    }

    func testFiveMinutesAwayDropEveryDetail() async throws {
        let w = try await World.showingWeek()
        let visits = w.model.visits
        w.model.enterBackground()
        w.clock.set(Self.start + 299_999)
        XCTAssertTrue(w.model.enterForeground())
        XCTAssertEqual(w.model.visits, visits + 1, "a return is a new visit: the tab loads again")
        guard case .loaded = w.model.detail(Self.week) else { return XCTFail("still unlocked") }
        w.model.enterBackground()
        w.clock.set(Self.start + 299_999 + 300_000)
        XCTAssertEqual(w.model.detail(Self.week), .access(.locked), "locked before the lock has dropped it")
        XCTAssertTrue(w.model.enterForeground())
        XCTAssertEqual(w.model.detail(Self.week), .access(.locked))
        XCTAssertFalse(held(w.model).contains(Self.headline), "a response is still in memory")
        await w.model.load(Self.week)
        XCTAssertEqual(w.transport.requests.count, 2, "no token is left to ask with")
        XCTAssertFalse(w.model.enterForeground(), "inactive and back is no visit")
        XCTAssertEqual(w.model.visits, visits + 2)
    }

    /// The call's request holds the token: it is dropped as the app leaves, and nothing is asked in the background.
    func testTheBackgroundDropsTheCallInFlight() async throws {
        let w = try await World.showingWeek()
        let model = w.model, transport = w.transport
        transport.hold()
        transport.then(json(200, String(decoding: try DashboardDetailPagesTests.fixture("metrics_mixed"), as: UTF8.self)))
        let run = Task { await model.load(.metrics) }
        await waitUntil("the call") { transport.waiting == 1 }
        model.enterBackground()
        transport.release()
        await run.value
        XCTAssertEqual(model.detail(.metrics), .loading, "its answer was dropped")
        await model.load(.metrics)
        XCTAssertEqual(transport.requests.count, 3, "nothing asked in the background")
    }

    func testAnotherBundleDuringACallLocks() async throws {
        let w = try await World.showingWeek()
        let model = w.model, transport = w.transport
        transport.hold()
        transport.then(json(200, String(decoding: try DashboardDetailPagesTests.fixture("metrics_mixed"), as: UTF8.self)))
        let run = Task { await model.load(.metrics) }
        await waitUntil("the call") { transport.waiting == 1 }
        var other = BundleParts()
        other.baseURL = "https://other.example.test:27443"
        _ = try w.credentials.useServer(other)
        transport.release()
        await run.value
        XCTAssertEqual(model.state, .noAccess(device: testDevice))
        XCTAssertEqual(model.detail(.metrics), .access(.noAccess(device: testDevice)))
        XCTAssertFalse(held(model).contains(Self.headline))
    }

    func testTheSameCallIsJoined() async throws {
        let w = try await World.showingWeek()
        let model = w.model, transport = w.transport
        transport.hold()
        transport.then(json(200, String(decoding: try DashboardDetailPagesTests.fixture("metrics_mixed"), as: UTF8.self)))
        let changes = Counter()
        model.onChange { changes.add() }
        let first = Task { await model.load(.metrics) }
        await waitUntil("the call") { transport.waiting == 1 }
        let second = Task { await model.load(.metrics) }
        // Each load notifies once it has its call, the first one too: the second's notice is the second.
        await waitUntil("the second load joined") { changes.value == 2 }
        transport.release()
        await first.value
        await second.value
        XCTAssertEqual(transport.requests.count, 3, "one call for both")
        guard case .loaded = model.detail(.metrics) else { return XCTFail("\(model.detail(.metrics))") }
    }

    /// A transport whose answers for each path wait until the test opens them, in the order it chooses.
    private final class GatedTransport: HTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var gates: [String: CheckedContinuation<ScriptedTransport.Answer, Never>] = [:]
        private var sent = 0
        /// Set: every request answers this at once (a request that should not have been sent must not hang the test).
        private var passing: ScriptedTransport.Answer?
        /// Set: Today's call waits too, instead of answering a page at once.
        private var gatesToday = false
        var count: Int { lock.withLock { sent } }
        func holdToday() { lock.withLock { gatesToday = true } }
        func answerAll(_ answer: ScriptedTransport.Answer) { lock.withLock { passing = answer } }
        func isHeld(_ path: String) -> Bool { lock.withLock { gates[path] != nil } }
        func open(_ path: String, _ answer: ScriptedTransport.Answer) { lock.withLock { gates.removeValue(forKey: path) }?.resume(returning: answer) }

        func send(_ request: HTTPRequest) async -> Result<HTTPResponse, TransportFailure> {
            if let passing = lock.withLock({ () -> ScriptedTransport.Answer? in
                sent += 1
                return passing
            }) { return passing }
            if request.url.path == DashboardClient.todayPath, !lock.withLock({ gatesToday }) { return json(200, dashboardPage("2026-12-10")) }
            return await withCheckedContinuation { gate in lock.withLock { gates[request.url.path] = gate } }
        }
    }

    private struct Gated {
        let clock = SteppedClock(DashboardDetailModelTests.start)
        let transport = GatedTransport()
        let credentials = dashboardCredentials()
        let model: DashboardModel

        init() async throws {
            _ = try credentials.useServer()
            model = DashboardModel(server: CurrentDashboardServer(credentials: credentials, connections: FakeConnections(transport), log: RecordingLog()),
                                   tokens: OwnedTokens(testDashboardToken), clock: clock)
            await model.unlock()
        }

        /// Starts a load of `path` and waits until its request is held.
        func start(_ path: DashboardPath) async -> Task<Void, Never> {
            let model = model, transport = transport
            let run = Task { await model.load(path) }
            await waitUntil("the call") { transport.isHeld("/api/app/v1/" + path.name) }
            return run
        }
    }

    /// Review F1: a 401 drops every call still out; their answers, with the same refused token, never land.
    func testARefusalDropsTheOtherCallsOut() async throws {
        let w = try await Gated()
        let week = await w.start(Self.week), metrics = await w.start(.metrics)
        w.transport.open("/api/app/v1/metrics", errorBody(401, "bad_token"))
        await metrics.value
        w.transport.open("/api/app/v1/week", json(200, try Self.weekBody()))
        await week.value
        XCTAssertEqual(w.model.detail(Self.week), .access(.refused(device: testDevice)))
        XCTAssertFalse(held(w.model).contains(Self.headline), "the late 200 was written")
        // M11: refused, nothing is asked any more.
        let sent = w.transport.count
        w.transport.answerAll(json(200, try Self.weekBody()))
        await w.model.load(Self.week)
        await w.model.load(.metrics)
        XCTAssertEqual(w.transport.count, sent)
    }

    /// Review N2: a detail screen's 401 also drops Today's call in flight; its late 200 must not bring the page back.
    func testARefusalDropsTodaysCallToo() async throws {
        let w = try await Gated()
        w.transport.holdToday()
        let model = w.model, transport = w.transport
        let today = Task { await model.refresh() }
        await waitUntil("Today's call") { transport.isHeld(DashboardClient.todayPath) }
        let metrics = await w.start(.metrics)
        transport.open("/api/app/v1/metrics", errorBody(401, "bad_token"))
        await metrics.value
        XCTAssertEqual(model.state, .refused(device: testDevice))
        transport.open(DashboardClient.todayPath, json(200, dashboardPage("2026-12-10")))
        await today.value
        XCTAssertEqual(model.state, .refused(device: testDevice), "Today's late 200 brought the page back")
        XCTAssertEqual(model.state.accessButton, .getAccess)
    }

    /// M10: a lock during a call drops it, whatever locks: five minutes away, or another bundle seen by Today's call.
    func testALockDuringACallKeepsNothing() async throws {
        let away = try await Gated()
        let run = await away.start(Self.week)
        away.model.enterBackground()
        away.clock.set(Self.start + LockPolicy.backgroundLimitMs)
        XCTAssertTrue(away.model.enterForeground())
        away.transport.open("/api/app/v1/week", json(200, try Self.weekBody()))
        await run.value
        XCTAssertEqual(away.model.detail(Self.week), .access(.locked))
        XCTAssertFalse(held(away.model).contains(Self.headline))
        // In front all along: Today's call finds another bundle and locks; the first bundle is back before the week answers,
        // so only the lock itself can stop that answer.
        let other = try await Gated()
        let call = await other.start(Self.week)
        var bundle = BundleParts()
        bundle.baseURL = "https://other.example.test:27443"
        _ = try other.credentials.useServer(bundle)
        await other.model.refresh()
        XCTAssertEqual(other.model.state, .noAccess(device: testDevice))
        _ = try other.credentials.useServer()
        other.transport.open("/api/app/v1/week", json(200, try Self.weekBody()))
        await call.value
        XCTAssertFalse(held(other.model).contains(Self.headline), "the answer of a call from before the lock was kept")
        XCTAssertEqual(other.model.detail(Self.week), .access(.noAccess(device: testDevice)), "the state the lock showed")
    }

    func testEveryViewHearsTheChanges() async throws {
        let w = try World()
        let one = Counter(), two = Counter()
        w.model.onChange { one.add() }
        w.model.onChange { two.add() }
        w.transport.then(json(200, dashboardPage("2026-12-10")))
        await w.model.unlock()
        XCTAssertGreaterThan(one.value, 0)
        XCTAssertEqual(one.value, two.value)
        XCTAssertEqual(w.model.visits, 1)
    }

    func testTheCardTapsOfADetailScreen() async throws {
        let w = try World()
        w.transport.then(json(200, dashboardPage("2026-12-10")))
        w.transport.then(json(200, try Self.weekBody()))
        await w.model.perform(.unlock, paths: [Self.week], connect: { XCTFail("not connect") })?.value
        XCTAssertEqual(w.tokens.asked, 1)
        guard case .loaded = w.model.detail(Self.week) else { return XCTFail("unlock shows the paths") }
        w.transport.then(.failure(.network))
        await w.model.perform(.reload, paths: [Self.week], connect: {})?.value
        guard case .stale = w.model.detail(Self.week) else { return XCTFail("retry asks again") }
        var connected = false
        XCTAssertNil(w.model.perform(.connect, paths: [Self.week], connect: { connected = true }))
        XCTAssertTrue(connected)
        w.transport.then(errorBody(401, "bad_token"))
        await w.model.load(Self.week)
        XCTAssertNil(w.model.perform(.getAccess, paths: [Self.week], connect: {}))
        XCTAssertEqual(w.model.detail(Self.week), .access(.enteringCode(malformed: false)), "the code field, on this tab too")
        XCTAssertEqual(w.transport.requests.count, 4)
    }

    // MARK: The faces

    func testWhatEachStateShows() throws {
        let body = try XCTUnwrap(DetailBody.parse(try DashboardDetailPagesTests.fixture("week_mixed"), for: Self.week))
        let kept = DetailState.Kept(body: body, atMs: 7)
        func face(_ state: DetailState) -> DetailFace { DetailFace(state, time: { "at \($0)" }) }
        XCTAssertEqual(face(.access(.locked)).card?.button, TodayFace.Button(tap: .unlock, title: "Unlock with Face ID"))
        XCTAssertNil(face(.access(.locked)).body)
        XCTAssertTrue(face(.access(.locked)).isAccess)
        XCTAssertFalse(face(.noData).isAccess || face(.loading).isAccess || face(.loaded(kept)).isAccess)
        XCTAssertEqual(face(.access(.noServer)).card?.button?.tap, .connect)
        XCTAssertEqual(face(.access(.refused(device: "p"))).card?.button?.tap, .getAccess)
        XCTAssertTrue(face(.access(.enteringCode(malformed: false))).card?.takesCode == true)
        XCTAssertTrue(face(.loading).card?.isBusy == true)
        XCTAssertNil(face(.loaded(kept)).card)
        XCTAssertEqual(face(.loaded(kept)).body, body)
        let stale = face(.stale(since: kept, reached: false))
        XCTAssertEqual(stale.card?.text, "Can't reach your server.")
        XCTAssertEqual(stale.card?.button?.tap, .reload)
        XCTAssertEqual(stale.loadedAt, "This was loaded at at 7.")
        XCTAssertEqual(stale.body, body)
        XCTAssertEqual(face(.stale(since: nil, reached: true)).card?.text, "Your server could not show this page. Try again later.")
        XCTAssertEqual(DashboardState.stale(since: nil, reached: true).text, "Your server could not show this day. Try again later.", "Today keeps its own")
        XCTAssertNil(face(.stale(since: nil, reached: true)).body)
        XCTAssertEqual(face(.noData).card?.text, "No data yet.")
        XCTAssertEqual(face(.noData).card?.button?.tap, .reload)
        XCTAssertEqual(face(.needsUpdate).card?.text, "Your server or this app needs an update.")
    }
}
