// The Today tab's coming and going (when it loads, when it asks for Face ID), what each dashboard state shows, where
// the app's taps lead, and what the views must hold that no Linux build can check (by their text).

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

final class TodayScreenTests: XCTestCase {
    /// The app's own screens with a server's credentials, over a scripted transport; a token on the phone.
    private final class World: @unchecked Sendable {
        let transport = ScriptedTransport()
        let app: UIAppScreensTests.World
        var today: TodayScreen { app.screens.today }
        var model: DashboardModel { app.screens.today.dashboard }
        var tokens: OwnedTokens { app.tokens }

        init(server: Bool = true, token: DashboardToken? = testDashboardToken) throws {
            app = try UIAppScreensTests.World(backend: FailingKeychain(), transport: transport, dashboardToken: token)
            if server { _ = try app.services.credentials.useServer() }
        }

        func answerToday(_ day: String = "2026-12-10", prev: String? = nil, next: String? = nil) {
            transport.then(json(200, dashboardPage(day, prev: prev, next: next)))
        }

        /// Today is up, unlocked by the one question, with a page.
        static func shown() async throws -> World {
            let w = try World()
            w.answerToday()
            w.today.phaseChanged(to: .active)
            await w.today.appeared()?.value
            guard case .loaded = w.model.state else { throw TimedOut(what: "the page: \(w.model.state)") }
            return w
        }
    }

    // MARK: When it asks

    func testTheLockAsksByItselfOnceTodayIsUpAndTheAppActive() async throws {
        // The app starts: the tab appears first, the app is active a moment later. Or the other way round.
        for tabFirst in [true, false] {
            let w = try World()
            w.answerToday()
            if tabFirst {
                XCTAssertNil(w.today.appeared())
                XCTAssertNil(w.today.phaseChanged(to: .inactive))
                XCTAssertEqual(w.tokens.asked, 0, "not before the app is active")
                await w.today.phaseChanged(to: .active)?.value
            } else {
                XCTAssertNil(w.today.phaseChanged(to: .active), "another tab is up")
                XCTAssertEqual(w.tokens.asked, 0)
                await w.today.appeared()?.value
            }
            XCTAssertEqual(w.tokens.asked, 1)
            XCTAssertEqual(w.today.face.page?.day.text, "2026-12-10")
            XCTAssertEqual(w.transport.requests.count, 1)
        }
    }

    /// The Face ID sheet makes the app inactive, then active again: a refused owner is not asked for ever.
    func testARefusedOwnerIsAskedAgainOnlyWhenTodayComesUpAgain() async throws {
        let w = try World()
        w.tokens.refuses = true
        w.today.phaseChanged(to: .active)
        await w.today.appeared()?.value
        XCTAssertEqual(w.tokens.asked, 1)
        XCTAssertTrue(w.today.face.isLocked)
        for _ in 1 ... 3 {
            w.today.phaseChanged(to: .inactive)
            XCTAssertNil(w.today.phaseChanged(to: .active))
        }
        XCTAssertEqual(w.tokens.asked, 1)
        w.today.disappeared()
        await w.today.appeared()?.value
        XCTAssertEqual(w.tokens.asked, 2, "the tab was left and selected again")
        XCTAssertEqual(w.transport.requests.count, 0)
    }

    func testAStartInTheBackgroundAsksNothingUntilTheAppIsActive() async throws {
        let w = try World()
        XCTAssertNil(w.today.phaseChanged(to: .background))
        XCTAssertNil(w.today.appeared())
        XCTAssertEqual(w.tokens.asked, 0)
        w.answerToday()
        await w.today.phaseChanged(to: .active)?.value
        XCTAssertEqual(w.tokens.asked, 1)
        XCTAssertNotNil(w.today.face.page)

        // Another tab is up by the time the app is active: nothing loads.
        let other = try World()
        other.today.appeared()
        other.today.disappeared()
        XCTAssertNil(other.today.phaseChanged(to: .active))
    }

    func testEachTimeTheTabAppearsItLoadsAgain() async throws {
        let w = try await World.shown()
        w.today.disappeared()
        w.answerToday("2026-12-11")
        await w.today.appeared()?.value
        XCTAssertEqual(w.today.face.page?.day.text, "2026-12-11")
        XCTAssertEqual(w.transport.requests.count, 2)
        XCTAssertEqual(w.tokens.asked, 1, "still unlocked")
    }

    func testAReturnFromTheBackgroundLoadsAndAfterFiveMinutesAsks() async throws {
        let w = try await World.shown()
        w.today.phaseChanged(to: .inactive)
        w.today.phaseChanged(to: .background)
        w.app.clock.set(w.app.clock.nowMs() + LockPolicy.backgroundLimitMs - 1)
        w.answerToday("2026-12-11")
        await w.today.phaseChanged(to: .active)?.value
        XCTAssertEqual([w.tokens.asked, w.transport.requests.count], [1, 2])
        w.today.phaseChanged(to: .background)
        w.app.clock.set(w.app.clock.nowMs() + LockPolicy.backgroundLimitMs)
        w.answerToday("2026-12-12")
        await w.today.phaseChanged(to: .active)?.value
        XCTAssertEqual([w.tokens.asked, w.transport.requests.count], [2, 3])
        XCTAssertEqual(w.today.face.page?.day.text, "2026-12-12")
    }

    /// The page is drawn again at `.active`, so after a long stay it must be gone by the `.inactive` before that.
    func testALongStayLocksBeforeThePageIsDrawnAgain() async throws {
        let w = try await World.shown()
        w.today.phaseChanged(to: .inactive)
        XCTAssertNotNil(w.today.face.page, "on the way out nothing changes")
        w.today.phaseChanged(to: .background)
        w.app.clock.set(w.app.clock.nowMs() + LockPolicy.backgroundLimitMs + 60_000)
        XCTAssertNil(w.today.phaseChanged(to: .inactive))
        XCTAssertNil(w.today.face.page)
        XCTAssertTrue(w.today.face.isLocked)
        XCTAssertFalse(held(w.model).contains("2026-12"), "a response is still in memory")
        XCTAssertEqual([w.tokens.asked, w.transport.requests.count], [1, 1], "nothing is asked before the app is active")
        w.answerToday("2026-12-11")
        await w.today.phaseChanged(to: .active)?.value
        XCTAssertEqual([w.tokens.asked, w.transport.requests.count], [2, 2])
        XCTAssertEqual(w.today.face.page?.day.text, "2026-12-11")
    }

    /// Audit B1: the stay lasts until the app is active, so the 5 minutes can end while it is inactive: by the time
    /// `.active` comes, or with the timer that runs on.
    func testAStayThatEndsWhileInactiveLocks() async throws {
        for byTheTimer in [false, true] {
            let w = try await World.shown()
            let clock = w.app.clock, start = clock.nowMs(), model = w.model
            w.today.phaseChanged(to: .background)
            await waitUntil("the timer") { clock.sleeping > 0 }
            func pass(_ ms: UInt64) { clock.set(byTheTimer ? start + ms : start, monotonic: SteppedClock.reading(start + ms)) }
            pass(LockPolicy.backgroundLimitMs - 1_000)
            XCTAssertNil(w.today.phaseChanged(to: .inactive))
            XCTAssertNotNil(w.today.face.page, "not yet")
            pass(LockPolicy.backgroundLimitMs + 60_000)
            if byTheTimer { await waitUntil("the lock") { model.state == .locked } }
            XCTAssertNil(w.today.face.page)
            // Away again and back: by then the page is also out of memory (review N4).
            w.today.phaseChanged(to: .background)
            XCTAssertNil(w.today.phaseChanged(to: .inactive))
            XCTAssertFalse(held(model).contains("2026-12"), "a response is still in memory, by the timer: \(byTheTimer)")
            XCTAssertEqual([w.tokens.asked, w.transport.requests.count], [1, 1], "nothing is asked before the app is active")
            w.answerToday("2026-12-11")
            await w.today.phaseChanged(to: .active)?.value
            XCTAssertEqual([w.tokens.asked, w.transport.requests.count], [2, 2])
        }
    }

    /// Away, inactive and away again is one stay.
    func testInactiveDoesNotStartTheStayAgain() async throws {
        let w = try await World.shown()
        let start = w.app.clock.nowMs()
        w.today.phaseChanged(to: .background)
        w.app.clock.set(start + 200_000)
        w.today.phaseChanged(to: .inactive)
        w.today.phaseChanged(to: .background)
        w.app.clock.set(start + 200_001, monotonic: SteppedClock.reading(start + LockPolicy.backgroundLimitMs))
        w.answerToday("2026-12-11")
        await w.today.phaseChanged(to: .active)?.value
        XCTAssertEqual(w.tokens.asked, 2)
    }

    /// The tab comes up while the app is inactive (a notification over it): nothing loads or asks yet.
    func testNothingLoadsWhileTheAppIsInactive() async throws {
        let w = try World()
        w.today.phaseChanged(to: .active)
        w.today.phaseChanged(to: .inactive)
        XCTAssertNil(w.today.appeared())
        XCTAssertEqual(w.tokens.asked, 0)
    }

    /// On another tab the return locks, and asks nothing: neither the server nor the owner.
    func testAReturnWithAnotherTabUpOnlyLocks() async throws {
        let w = try await World.shown()
        w.today.disappeared()
        w.today.phaseChanged(to: .background)
        w.app.clock.set(w.app.clock.nowMs() + LockPolicy.backgroundLimitMs)
        let changes = Counter()
        w.model.onChange { changes.add() }
        XCTAssertNil(w.today.phaseChanged(to: .active))
        XCTAssertEqual(w.model.state, .locked)
        XCTAssertEqual(changes.value, 1, "the views hear of the lock at once")
        XCTAssertEqual([w.tokens.asked, w.transport.requests.count], [1, 1])
    }

    /// The load ends after the owner went to another tab, or while the app is inactive: Face ID does not come up.
    func testTheQuestionDoesNotFollowToAnotherTab() async throws {
        for leave in [{ $0.disappeared() }, { $0.phaseChanged(to: .inactive) }] as [(TodayScreen) -> Void] {
            let w = try await World.shown()
            let transport = w.transport
            w.today.disappeared()
            transport.hold()
            w.answerToday()
            let load = w.today.appeared()
            await waitUntil("the load") { transport.waiting == 1 }
            leave(w.today)
            _ = try w.app.services.credentials.useServer(seed: 10)   // the load then locks: another certificate
            w.tokens.unreadable = true                               // and does not know that its token is none for it
            transport.release()
            await load?.value
            XCTAssertEqual(w.model.state, .locked)
            XCTAssertEqual(w.tokens.asked, 1)
        }
    }

    /// Leaving for the code and back keeps the code field, and asks nothing.
    func testTheCodeFieldStaysUpOverAReturn() async throws {
        let w = try World(token: nil)
        w.today.phaseChanged(to: .active)
        await w.today.appeared()?.value
        XCTAssertEqual(w.today.face.button, TodayFace.Button(tap: .getAccess, title: "Get access"))
        w.model.getAccess()
        w.today.phaseChanged(to: .background)
        await w.today.phaseChanged(to: .active)?.value
        XCTAssertTrue(w.today.face.takesCode)
        // The token came: locked, and only the owner's tap asks.
        w.transport.then(json(200, "{\"contract\": 1, \"token\": \"\(testDashboardTokenText)\"}"))
        await w.model.submit("ABCD-EFGH")
        XCTAssertTrue(w.today.face.isLocked)
        XCTAssertEqual(w.tokens.asked, 0)
    }

    // MARK: The ring and the server's status

    /// The app starts on Today, so Today asks for the server's status as the Status screen did at each start.
    func testTodayRefreshesTheStatusAndTheStripFollowsIt() async throws {
        let w = try World()
        XCTAssertEqual(w.today.strip, SyncStrip(kind: .pair, text: "Pair your ring", showsSyncNow: false))
        try w.app.addRing("RINGB", peripheralId: BackgroundLinksTests.ringB)
        try w.app.services.state.update { state in
            let now = w.app.clock.nowMs()
            state.rings["RINGB"]?.lastDrainMs = now
            state.rings["RINGB"]?.lastNewDataMs = now
            state.rings["RINGB"]?.verificationPending = false
            state.rings["RINGB"]?.nextAttemptMs = now + 10_000
        }
        XCTAssertEqual(w.today.strip.kind, .ok)
        XCTAssertTrue(w.today.strip.showsSyncNow)
        let body = "{\"contract\": 1, \"role\": \"live\", \"server_time_ms\": 5, \"rings\": [], \"backup\": {\"last_ok_at_ms\": null}}"
        w.transport.then(json(200, body))
        await w.today.refreshStatus()
        XCTAssertEqual(w.transport.requests.map(\.url.path), ["/api/ring/v1/status"])
        XCTAssertEqual(w.today.strip.kind, .attention, "the server has no backup: a warning on Status")
        w.today.syncNow()
        XCTAssertEqual(try w.app.services.state.read().rings["RINGB"]?.nextAttemptMs, w.app.clock.nowMs())
        w.app.services.links.cancel(serial: "RINGB")
    }

    /// N1: the toolbar reads the strip each second; idle, the state file only every 30 s, while a sync runs once a second,
    /// and at once when one starts or ends or after Sync now.
    func testAnIdleStripReadsTheStateEvery30Seconds() throws {
        let w = try World()
        let board = w.app.services.progress
        XCTAssertEqual(w.today.stripNow().kind, .pair)
        try w.app.addRing("RINGB", peripheralId: BackgroundLinksTests.ringB)
        for _ in 0 ..< 29 {
            w.app.clock.set(w.app.clock.nowMs() + 1000)
            XCTAssertEqual(w.today.stripNow().kind, .pair, "the state file was read again within 30 s")
        }
        w.app.clock.set(w.app.clock.nowMs() + 1000)
        XCTAssertNotEqual(w.today.stripNow().kind, .pair, "read again after 30 s")
        board.set(.connecting)
        XCTAssertEqual(w.today.stripNow().pill, "Connecting", "a sync that starts shows at once")
        board.set(.unlocking)
        XCTAssertEqual(w.today.stripNow().pill, "Connecting", "at most once a second")
        w.app.clock.set(w.app.clock.nowMs() + 1000)
        XCTAssertEqual(w.today.stripNow().pill, "Unlocking")
        board.set(.done)
        board.beginUpload()
        board.endUpload()
        XCTAssertNil(w.today.stripNow().syncing, "an ended sync shows at once")
        try w.app.services.state.update { $0.rings = [:] }
        XCTAssertNotEqual(w.today.stripNow().kind, .pair, "not read again yet")
        w.today.syncNow()
        XCTAssertEqual(w.today.stripNow().kind, .pair, "Sync now reads it again")
        w.app.services.links.cancel(serial: "RINGB")
    }

    /// UI-FIX-1: from a session's end to its upload the pill keeps the running sync's strip (no flash of "synced"), for at
    /// most 5 s, whether the session was done or failed; once the upload is over it shows the end at once.
    func testThePillDoesNotFlashBetweenASessionAndItsUpload() throws {
        for end in [SyncProgress.Phase.done, .failed] {
            let w = try World()
            let board = w.app.services.progress
            func wait(_ ms: UInt64) { w.app.clock.set(w.app.clock.nowMs() + ms) }
            try w.app.addRing("RINGB", peripheralId: BackgroundLinksTests.ringB)
            try w.app.services.state.update { state in   // no warning, which would hide the upload
                state.rings["RINGB"]?.lastDrainMs = w.app.clock.nowMs()
                state.rings["RINGB"]?.lastNewDataMs = w.app.clock.nowMs()
                state.rings["RINGB"]?.verificationPending = false
            }
            board.set(.connecting)
            board.read(0.97)
            XCTAssertEqual(w.today.stripNow().pill, "Reading 88%")
            board.set(end)
            XCTAssertEqual(w.today.stripNow().pill, "Reading 88%", "\(end)")
            wait(4_999)
            XCTAssertEqual(w.today.stripNow().syncing?.percent, 88, "\(end)")
            board.beginUpload()
            XCTAssertEqual(w.today.stripNow().syncing?.phase, .uploading, "\(end): the wait was not cached")
            board.endUpload()
            XCTAssertNil(w.today.stripNow().syncing, "\(end): over at once")

            board.set(.connecting)
            XCTAssertEqual(w.today.stripNow().pill, "Connecting")
            board.set(end)
            wait(5_000)
            XCTAssertNil(w.today.stripNow().syncing, "\(end): no upload came")
        }
    }

    /// UI-FIX-2: the ring's last tenth over a real upload pass after a session, by the files the server took. What each case
    /// sees is every change of the board from the upload's start to its end.
    func testTheUploadFillsTheLastTenth() async throws {
        func fills(_ files: Int, gains: Bool = false, _ answers: [(Int) -> ScriptedTransport.Answer]) async throws -> [Double] {
            let w = try World(), services = w.app.services, board = services.progress, now = w.app.clock.nowMs()
            try w.app.addRing("RINGB", peripheralId: BackgroundLinksTests.ringB)
            @Sendable func seal(_ n: Int) throws {
                let id = testBatchId(n)
                try services.state.update(sealing: [(id: id, body: sealedBatch(id, serial: "RINGB"))]) { state in
                    state.outbox.append(OutboxEntry(batchId: id, serial: "RINGB", file: id + ".orb", attempts: 0, nextTryMs: 0,
                                                    fetchedAtMs: now, ownClockRecords: 0, tzAtMs: []))
                }
            }
            for n in 0 ..< files { try seal(n) }
            for (n, answer) in answers.enumerated() {
                let answer = answer(n)
                w.transport.then { _ in
                    if gains, n == 0 { try? seal(files) }   // another session's file, while the first is on its way
                    return answer
                }
            }
            board.set(.connecting)
            board.set(.done)
            let seen = CallList()
            board.didSet = { seen.add($0.map { String(format: "%.4f", $0.fill) } ?? "end") }
            await services.uploadAfterSession()
            board.didSet = nil
            XCTAssertEqual(w.transport.requests.count, answers.count)
            XCTAssertEqual(seen.all.last, "end")
            let fills = seen.all.compactMap(Double.init)
            XCTAssertEqual(fills, fills.sorted(), "the ring went back")
            return fills
        }
        let ok = { (n: Int) in stored(testBatchId(n)) }, busy = { (_: Int) in errorBody(500, "busy") }
        let refused = { (_: Int) in errorBody(400, "bad_record") }
        let all = try await fills(4, [ok, ok, ok, ok])
        XCTAssertEqual(all, [0.9, 0.9, 0.925, 0.95, 0.975, 1])
        // The pass sends what waited when it began; the gained file's own pass comes after it.
        let gained = try await fills(3, gains: true, [ok, ok, ok])
        XCTAssertEqual(gained, [0.9, 0.9, 0.925, 0.95, 0.975])
        let backedOff = try await fills(2, [ok, busy])
        XCTAssertEqual(backedOff, [0.9, 0.9, 0.95, 0.95], "the file that backed off is not a file sent")
        let rejected = try await fills(2, [refused, ok])
        XCTAssertEqual(rejected, [0.9, 0.9, 0.9, 0.95], "nor is one the server refused")
        let nothing = try await fills(0, [])
        XCTAssertEqual(nothing, [0.9, 0.9], "nothing to send")
    }

    /// Two passes in one upload (one that a sealed file started, then the session's own): a file that backed off in the
    /// first still counts, and files gained in place of it do not hide it; once it is taken the ring is full.
    func testAFileThatBackedOffStillCountsInTheNextPass() {
        let board = SyncProgressBoard()
        func files(_ ids: String...) -> [OutboxEntry] {
            ids.map { OutboxEntry(batchId: $0, serial: "RINGB", file: $0, attempts: 0, nextTryMs: 0, fetchedAtMs: 0, ownClockRecords: 0, tzAtMs: []) }
        }
        board.upload(waiting: files("a"), taken: "z")
        XCTAssertNil(board.current, "a pass with no sync shows nothing")
        board.set(.connecting)
        board.upload(waiting: files("a"), taken: "z")
        XCTAssertEqual(board.current?.phase, .connecting, "nor over a running session")
        board.set(.done)
        board.beginUpload()
        board.upload(waiting: files("a", "b"))
        board.upload(waiting: files("b"))              // a backed off
        board.upload(waiting: files("b", "c"))         // one gained in its place
        board.upload(waiting: files("c"), taken: "b")
        board.upload(waiting: files(), taken: "c")
        XCTAssertEqual(board.current?.fill ?? 0, 0.9 + 0.1 * 2 / 3, accuracy: 1e-9)
        board.upload(waiting: files(), taken: "a")
        XCTAssertEqual(board.current?.fill, 1)
    }

    /// SwiftUI may cancel the task of a pulled list or a tab that goes away: neither call is cancelled with it.
    func testACancelledPullStillGetsItsAnswers() async throws {
        let w = try await World.shown()
        w.transport.hold()
        let cancelled = Counter()
        for _ in 0 ..< 2 {
            w.transport.then { _ in   // runs in the caller's task, as URLSession would see its cancellation
                if Task.isCancelled { cancelled.add() }
                return json(200, dashboardPage("2026-12-11"))
            }
        }
        let today = w.today, transport = w.transport
        let pull = Task { await today.reload() }
        await waitUntil("both calls") { transport.waiting == 2 }
        pull.cancel()
        transport.release()
        await pull.value
        XCTAssertEqual(w.today.face.page?.day.text, "2026-12-11")
        XCTAssertEqual(cancelled.value, 0)
        XCTAssertEqual(Set(w.transport.requests.dropFirst().map(\.url.path)), ["/api/ring/v1/status", DashboardClient.todayPath])
    }

    // MARK: What is shown

    func testWhatEachStateShows() throws {
        let page = try XCTUnwrap(TodayPage.parse(Array(dashboardPage("2026-12-10").utf8)))
        func face(_ state: DashboardState) -> TodayFace { TodayFace(state) { "at \($0)" } }
        func tap(_ state: DashboardState) -> String? { face(state).button.map { "\($0.tap): \($0.title)" } }
        XCTAssertEqual(tap(.noServer), "connect: Connect this phone")
        XCTAssertEqual(tap(.noAccess(device: "phone-1")), "getAccess: Get access")
        XCTAssertEqual(tap(.refused(device: "phone-1")), "getAccess: Get access")
        XCTAssertEqual(tap(.accessFailed(.notGranted)), "getAccess: Try again")
        XCTAssertEqual(tap(.locked), "unlock: Unlock with Face ID")
        for state in [DashboardState.stale(since: nil, reached: false), .needsUpdate, .noData] { XCTAssertEqual(tap(state), "reload: Retry") }
        for state in [DashboardState.noPasscode, .enteringCode(malformed: false), .asking, .accessFailed(.serverTooOld), .loading, .loaded(page)] {
            XCTAssertNil(tap(state), "\(state)")
        }
        XCTAssertNil(face(.locked).text, "its text is the button's")
        XCTAssertTrue(face(.locked).isLocked)
        XCTAssertTrue(face(.enteringCode(malformed: true)).takesCode)
        XCTAssertNotNil(face(.enteringCode(malformed: true)).text)
        XCTAssertTrue(face(.asking).isBusy && face(.loading).isBusy)
        XCTAssertEqual(face(.loaded(page)).page, page)
        let old = face(.stale(since: .init(page: page, atMs: 7), reached: false))
        XCTAssertEqual(old.page, page)
        XCTAssertEqual(old.text, "Can't reach your server. This was loaded at at 7.")
        XCTAssertEqual(old.loadedAt, "at 7", "the stale banner's time")
        XCTAssertNil(face(.stale(since: nil, reached: false)).loadedAt)
        XCTAssertNil(face(.loaded(page)).loadedAt)
        // Every state says or offers something, but the page itself.
        for state in [DashboardState.noServer, .noPasscode, .noAccess(device: "x"), .enteringCode(malformed: false), .asking, .locked, .loading,
                      .refused(device: "x"), .needsUpdate, .noData] + DashboardAccessFailure.allCases.map(DashboardState.accessFailed) {
            let face = face(state)
            XCTAssertTrue(face.text != nil || face.button != nil || face.isBusy || face.takesCode, "\(state)")
            XCTAssertNil(face.page)
        }
        // The days can be changed only while the dashboard is open.
        for state in [DashboardState.locked, .noServer, .noPasscode, .noAccess(device: "x"), .refused(device: "x"), .asking, .enteringCode(malformed: false)] {
            XCTAssertFalse(face(state).showsDays, "\(state)")
        }
    }

    func testTheDayOverThePageAndTheWayBackToTheLatest() async throws {
        let w = try World()
        XCTAssertEqual(w.today.dayTitle, "Latest day")
        w.answerToday("2026-12-10", prev: "2026-12-09")
        w.today.phaseChanged(to: .active)
        await w.today.appeared()?.value
        XCTAssertEqual(w.today.dayTitle, "Thu, Dec 10, 2026")
        XCTAssertFalse(w.today.offersLatest)
        w.answerToday("2026-12-09", next: "2026-12-10")
        await w.model.previousDay()
        XCTAssertEqual(w.today.dayTitle, "Wed, Dec 9, 2026")
        XCTAssertTrue(w.today.offersLatest)
        w.answerToday("2026-12-10", prev: "2026-12-09")
        await w.model.nextDay()
        XCTAssertFalse(w.today.offersLatest, "the last day is the latest")
        w.answerToday("2026-12-09", next: "2026-12-10")
        await w.model.previousDay()
        w.answerToday("2026-12-10")
        await w.model.latestDay()
        XCTAssertEqual(w.transport.requests.last?.url.query, "day=latest")
        XCTAssertFalse(w.today.offersLatest)
    }

    // MARK: Around it

    /// Another server's bundle: what came from the old one is dropped at once, not when Today is next shown.
    func testAnImportRefreshesTheDashboard() async throws {
        for finishes in [true, false] { _ = try await anImport(finishes: finishes) }
    }

    /// Audit M2: a bundle of the same name with another certificate deletes the old token at once, without the owner,
    /// also while the dashboard is locked: no import back brings it again. The same certificate keeps it.
    func testAnImportDeletesTheTokenOfTheBundleLeft() async throws {
        for unlocked in [true, false] {
            let app = try await anImport(unlocked: unlocked)
            XCTAssertEqual(app.tokens.keychain.items, [:], "unlocked \(unlocked)")
            XCTAssertEqual(app.tokens.asked, unlocked ? 1 : 0)
            await app.screens.today.dashboard.refresh()
            XCTAssertEqual(app.screens.today.dashboard.state, .noAccess(device: testDevice))
        }
        let same = try await anImport(unlocked: false, seed: 9)
        XCTAssertEqual(same.tokens.keychain.items.count, 1)
        await same.screens.today.dashboard.refresh()
        XCTAssertEqual(same.screens.today.dashboard.state, .locked)
    }

    /// Review N1: a Keychain that refuses then, or an app that ends before it is asked. Every launch tries again, whether
    /// or not it has an import to complete.
    func testALaunchDeletesTheTokenAnImportLeftBehind() async throws {
        for finishes in [false, true] {
            let late = try await anImport(finishes: finishes, deletes: false)
            let refused = "[dashboard] access: an old token could not be looked for or deleted"
            XCTAssertEqual(late.tokens.keychain.items.count, 1)
            XCTAssertEqual(late.log.lines.filter { $0 == refused }.count, 1, "\(late.log.lines)")
            late.screens.launch()
            XCTAssertEqual(late.tokens.keychain.items.count, 1)
            XCTAssertEqual(late.log.lines.filter { $0 == refused }.count, 2, "\(late.log.lines)")
            late.tokens.keychain.failsToDelete = false
            late.screens.launch()
            XCTAssertEqual(late.tokens.keychain.items, [:], "finishes \(finishes)")
        }
    }

    /// The token of the server in force outlives every launch: also when the Keychain cannot be read then, when the
    /// credentials cannot, and without a server.
    func testALaunchKeepsTheTokenInForce() async throws {
        let app = try await anImport(unlocked: false, seed: 9)
        let kept = app.tokens.keychain.items
        XCTAssertEqual(kept.count, 1)
        app.screens.launch()
        XCTAssertEqual(app.tokens.keychain.items, kept)
        app.tokens.keychain.unreadable = true
        app.screens.launch()
        app.tokens.keychain.unreadable = false
        XCTAssertEqual(app.tokens.keychain.items, kept)

        let backend = FailingKeychain()
        let locked = try UIAppScreensTests.World(backend: backend, dashboardToken: testDashboardToken)
        locked.screens.launch()
        XCTAssertEqual(locked.tokens.keychain.items, kept, "no server")
        _ = try locked.services.credentials.useServer()
        backend.inner.failWith = .status(-25308)
        locked.screens.launch()
        XCTAssertEqual(locked.tokens.keychain.items, kept, "the credentials cannot be read")
    }

    /// `finishes: false`: the old credentials cannot be deleted, so the import ends at the next launch. `seed`: the
    /// certificate imported; the one in force before is 9. `deletes: false`: the dashboard's Keychain deletes nothing.
    private func anImport(finishes: Bool = true, unlocked: Bool = true, seed: UInt8 = 11, deletes: Bool = true) async throws -> UIAppScreensTests.World {
        let folder = NSTemporaryDirectory() + "ouraring-holding-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let holding = BundleHolding(directory: URL(fileURLWithPath: folder, isDirectory: true), backup: FakeBackupExclusion())
        let transport = ScriptedTransport()
        let identity = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: seed))
        let backend = FailingKeychain()
        let app = try UIAppScreensTests.World(holding: holding, backend: backend, transport: transport,
                                              pkcs12: FakePKCS12(passphrase: "correct horse", identity: identity), dashboardToken: testDashboardToken)
        _ = try app.services.credentials.useServer()
        app.tokens.keychain.failsToDelete = !deletes
        if unlocked {
            transport.then(json(200, dashboardPage("2026-12-10")))
            await app.screens.today.dashboard.unlock()
            XCTAssertNotNil(app.screens.today.face.page)
        }
        app.screens.today.disappeared()

        let received = URL(fileURLWithPath: NSTemporaryDirectory() + "ouraring-received-" + UUID().uuidString.lowercased() + ".ouraring")
        try Data(BundleParts().bytes).write(to: received)
        defer { try? FileManager.default.removeItem(at: received) }
        app.screens.server.receive(received)
        let status = "{\"contract\": 1, \"role\": \"live\", \"server_time_ms\": 5, \"rings\": [], \"backup\": {\"last_ok_at_ms\": null}}"
        transport.then(json(200, status))
        transport.then(json(200, status))
        // Refused first: nothing changed, and the page stays.
        let refused = Task { await app.screens.server.importBundle(passphrase: "wrong") }
        await refused.value
        XCTAssertEqual(app.screens.today.face.page != nil, unlocked)
        XCTAssertEqual(app.tokens.keychain.items.count, 1)
        let decided = Flag()
        backend.failWhen = { operation, service, account in
            if operation == "update", service == "server-config", account == "pending" { decided.set() }
            return !finishes && decided.isSet && operation == "delete"
        }
        let run = Task { await app.screens.server.importBundle(passphrase: "correct horse") }
        await waitUntil("the host question") { app.screens.server.hosts.host != nil }
        app.screens.server.hosts.answer(true)
        await run.value
        let message = app.screens.server.message ?? "-"
        XCTAssertTrue(message.hasPrefix("This phone now uses your server"), message)
        XCTAssertEqual(message.contains("The import finishes when the app next starts"), !finishes)
        XCTAssertNil(app.screens.today.face.page)
        XCTAssertFalse(transport.requests.dropFirst().contains { $0.url.path == DashboardClient.todayPath }, "the old token went nowhere")
        backend.failWhen = nil
        return app
    }

    func testWhereTheTapsLead() {
        var at = AppNavigation()
        XCTAssertEqual(at.pane, .today, "the app opens on Today")
        XCTAssertEqual(at.ringPath, [])
        at.showServer()
        XCTAssertEqual(at.pane, .ring)
        XCTAssertEqual(at.ringPath, [.server])
        at.showServer()
        XCTAssertEqual(at.ringPath, [.server], "a second bundle pushes no second screen")
        at.pane = .today
        at.follow(.attention)
        XCTAssertEqual(at.pane, .ring)
        XCTAssertEqual(at.ringPath, [], "the reason is on the Ring tab's status page itself")
        at.follow(.pair)
        XCTAssertEqual(at.pane, .ring)
        XCTAssertEqual(at.ringPath, [.setup], "no ring: the wizard")
        at.pane = .sleep
        at.follow(.ok)
        XCTAssertEqual(at.pane, .ring)
        XCTAssertEqual(at.ringPath, [], "the wizard popped")
        // A metric opens over a dashboard tab only.
        at.go(.metric(MetricRoute("sleep.score", end: .latest)!))
        XCTAssertEqual(at.ringPath, [])
        XCTAssertEqual(at.todayPath + at.sleepPath + at.trendsPath, [])
    }
}

/// What only the text of the views can show here: they compile on the Mac alone.
final class TodayViewSourceTests: XCTestCase {
    private func source(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/UI/" + name)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw XCTSkip("\(name) is not readable here") }
        return text.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The server's strings are never a format, markup or a link.
    func testTodayDrawsPlainTextOnly() throws {
        let view = try source("TodayView.swift")
        XCTAssertGreaterThan(view.components(separatedBy: "Text(verbatim:").count, 20)
        for hit in view.matches(of: try Regex(#"\bText\((?!verbatim:)"#)) { XCTFail("a Text that is not verbatim: \(view[hit.range.lowerBound...].prefix(40))") }
        for banned in ["AttributedString", "LocalizedStringKey", "Link(", "markdown", "openURL"] { XCTAssertFalse(view.contains(banned), banned) }
        // Titles given as a string are the app's own words.
        for hit in view.matches(of: try Regex(#"\b(?:Button|Label|navigationTitle|accessibilityHint)\((?!"|action:|strip\.kind == )[^)]"#)) {
            XCTFail("a title that is not a literal: \(view[hit.range.lowerBound...].prefix(40))")
        }
    }

    /// UI-FIX-2: a running sync is the pill's progress ring in every phase, never a spinner; nothing is filled by the clock.
    func testTheSyncPillHasAProgressRing() throws {
        let view = try source("TodayView.swift"), shared = try source("Components.swift")
        XCTAssertTrue(view.contains("StatusPill(text: strip.pill, tone: strip.tone, fill: strip.syncing?.fill) .frame(minHeight: 44)"))
        XCTAssertTrue(view.contains(".accessibilityLabel(Text(verbatim: strip.text))"))
        for gone in ["ProgressView(value:", ".progressViewStyle(.linear)", "truncatingRemainder"] {
            XCTAssertFalse(view.contains(gone) || shared.contains(gone), gone)
        }
        XCTAssertTrue(shared.contains("if let fill { SyncMark(fill: fill) } else"))
        for (file, part) in [(shared, "struct StatusPill: View"), (shared, "private struct SyncMark: View"), (view, "private struct SyncPill: View")] {
            let rest = try XCTUnwrap(file.range(of: part)).upperBound
            let body = file[rest...].components(separatedBy: " struct ")[0]
            XCTAssertTrue(body.contains("var body: some View"), part)
            for gone in ["ProgressView", "spinner", "TimelineView", "Date"] { XCTAssertFalse(body.contains(gone), "\(part): \(gone)") }
        }
        XCTAssertTrue(shared.contains("Circle().trim(from: 0, to: fill)"))
        XCTAssertTrue(shared.contains(".frame(width: 16, height: 16) .geometryGroup() // moved by the words beside it, track and arc move as one .accessibilityHidden(true)"))
        XCTAssertTrue(shared.contains(".animation(reduceMotion ? nil : .easeOut(duration: 0.5), value: fill)"))
    }

    /// The one line that draws an own score's "(own)" label and its note.
    func testAScoreTileDrawsItsLabelAndNote() throws {
        let view = try source("TodayView.swift")
        XCTAssertTrue(view.contains("label: score.label"))
        XCTAssertTrue(view.contains("if let note = score.note { Text(verbatim: note)"))
    }

    /// Three rings side by side, each column a third of the card; a ring shrinks to its column (ScoreRing's frame is a
    /// maximum, square), so a larger text size or a narrow screen does not push them off the card. Stacked only at the
    /// accessibility sizes. An own score's ring has its dashed mark.
    func testTheRingsSitSideBySide() throws {
        let view = try source("TodayView.swift")
        XCTAssertTrue(view.contains("if typeSize.isAccessibilitySize { VStack(spacing: Theme.Space.m) { rings }.frame(maxWidth: .infinity) } "
            + "else { HStack(alignment: .top, spacing: 0) { rings } }"))
        XCTAssertFalse(view.contains("ViewThatFits"))
        let ring = try source("Components.swift")
        XCTAssertTrue(ring.contains(".aspectRatio(1, contentMode: .fit) .frame(idealWidth: side, maxWidth: side, idealHeight: side, maxHeight: side)"))
        XCTAssertFalse(ring.contains(".frame(width: side, height: side)"), "a fixed ring overflows its column")
        XCTAssertTrue(ring.contains(".minimumScaleFactor("), "the number fits a smaller ring")
        XCTAssertTrue(view.contains("size: .small, own: score.source == \"own\")"))
        XCTAssertTrue(view.contains(".multilineTextAlignment(.center) .frame(maxWidth: .infinity)"), "each column a third")
    }

    func testThePageIsHiddenUnlessTheAppIsInFront() throws {
        let view = try source("TodayView.swift")
        XCTAssertTrue(view.contains("PageView(page: page, go: go) .privacySensitive() .opacity(scenePhase == .active ? 1 : 0)"))
        XCTAssertTrue(view.contains(".redacted(reason: scenePhase == .active ? [] : .privacy)"))
        XCTAssertEqual(view.components(separatedBy: ".privacySensitive() .opacity(scenePhase == .active ? 1 : 0)").count, 4, "the page, the typed code and the live line (LIVE-5)")
        XCTAssertEqual(view.components(separatedBy: "PageView(page:").count, 2, "the page is drawn in one place")
        XCTAssertEqual(view.components(separatedBy: ".privacySensitive()").count, 4, "the page, the code field and the live line (LIVE-5)")
    }

    func testTheShellIsWired() throws {
        let app = try source("OuraRingApp.swift"), view = try source("TodayView.swift")
        for expected in [
            "DashboardModel(services: services, tokens: KeychainDashboardTokens())",
            "@State private var navigation = AppNavigation()",
            "TabView(selection: $navigation.pane)",
            "NavigationStack(path: $navigation.ringPath) { StatusView(model: screens.status, sensors: screens.sensors, health: screens.health, open: { navigation.ringPath = [$0] })",
            ".navigationDestination(for: AppNavigation.RingPage.self) { page in switch page {",
            "case .setup: WizardView(model: screens.wizard).navigationTitle(\"Ring setup\")",
            ".tag(AppNavigation.Pane.ring)",
            ".onOpenURL { url in if screens.open(url) { navigation.showServer() } }",
            ".onChange(of: scenePhase, initial: true)",
            "case .active: screens.today.phaseChanged(to: .active) case .background: screens.today.phaseChanged(to: .background) "
                + "default: screens.today.phaseChanged(to: .inactive)",
            "#if DEBUG .task { await fakes?.play(on: screens) { navigation = $0 } } #endif",
        ] { XCTAssertTrue(app.contains(expected), expected) }
        for expected in [".onAppear { screen.appeared() }", ".onDisappear { screen.disappeared() }", "await screen.refreshStatus()",
                         ".accessibilityChartDescriptor("] {
            XCTAssertTrue(view.contains(expected), expected)
        }
        XCTAssertEqual(view.components(separatedBy: "@ScaledMetric private var height").count, 2, "the stage bar; the spark is SignalSpark's")
    }
}
