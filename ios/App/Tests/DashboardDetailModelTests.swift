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
        let first = Task { await model.load(.metrics) }
        await waitUntil("the call") { transport.waiting == 1 }
        let second = Task { await model.load(.metrics) }
        transport.release()
        await first.value
        await second.value
        XCTAssertEqual(transport.requests.count, 3, "one call for both")
        guard case .loaded = model.detail(.metrics) else { return XCTFail("\(model.detail(.metrics))") }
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
        XCTAssertEqual(face(.stale(since: nil, reached: true)).card?.text, "Your server could not show this day. Try again later.")
        XCTAssertNil(face(.stale(since: nil, reached: true)).body)
        XCTAssertEqual(face(.noData).card?.text, "No data yet.")
        XCTAssertEqual(face(.noData).card?.button?.tap, .reload)
        XCTAssertEqual(face(.needsUpdate).card?.text, "Your server or this app needs an update.")
    }
}
