// LIVE-5: live whenever the app is in front. The model's rules with scripted sessions and a back-off the test releases;
// then the app's real live session over the fake Bluetooth driver: the background's OFF and restore, a due sync taking
// the ring, and a sync that comes first.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

/// One live session that ends at once with `end`, or (nil) streams until stopped.
final class ScriptSession: LiveStreaming, @unchecked Sendable {
    private let lock = NSLock()
    let end: LiveEnd?
    private var ranKind: LiveKind?
    private var stopped = false
    private var waiting: CheckedContinuation<Void, Never>?
    private var stopCount = 0

    init(end: LiveEnd?) { self.end = end }

    var kind: LiveKind? { lock.withLock { ranKind } }
    var stops: Int { lock.withLock { stopCount } }
    var streaming: Bool { lock.withLock { waiting != nil } }

    func run(_ kind: LiveKind, onEvent: @escaping @Sendable (LiveEvent) -> Void) async -> LiveSummary {
        lock.withLock { ranKind = kind }
        if let end {
            var summary = LiveSummary(kind: kind, end: end)
            if end == .timeLimit { summary.durationMs = kind == .motion ? 120_000 : 300_000 }
            return summary
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let now: Bool = lock.withLock {
                if stopped { return true }
                waiting = c
                return false
            }
            if now { c.resume() }
        }
        var summary = LiveSummary(kind: kind, end: .stopped)
        summary.durationMs = 1_000
        return summary
    }

    func stop() {
        let c: CheckedContinuation<Void, Never>? = lock.withLock {
            stopCount += 1
            stopped = true
            defer { waiting = nil }
            return waiting
        }
        c?.resume()
    }
}

/// The paired ring's sessions, one per start, from `script` in order; past it, each streams until stopped.
final class ScriptRing: @unchecked Sendable {
    private let lock = NSLock()
    private var script: [LiveEnd?]
    private var made: [ScriptSession] = []

    init(_ script: [LiveEnd?] = []) { self.script = script }

    func make() -> LiveStreaming {
        lock.withLock {
            let session = ScriptSession(end: script.isEmpty ? nil : script.removeFirst())
            made.append(session)
            return session
        }
    }

    var runs: [LiveKind] { lock.withLock { made }.compactMap(\.kind) }
    var stops: Int { lock.withLock { made }.reduce(0) { $0 + $1.stops } }
    var streaming: Bool { lock.withLock { made.last }?.streaming ?? false }
}

/// The back-off's waits, held until the test wakes them.
final class TestSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [CheckedContinuation<Void, Never>] = []
    private var _asked: [UInt64] = []

    var asked: [UInt64] { lock.withLock { _asked } }
    var waiting: Int { lock.withLock { held.count } }

    func sleep(_ ms: UInt64) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.withLock {
                _asked.append(ms)
                held.append(c)
            }
        }
    }

    func wake() {
        let all: [CheckedContinuation<Void, Never>] = lock.withLock {
            defer { held = [] }
            return held
        }
        for c in all { c.resume() }
    }
}

final class LiveAlwaysOnTests: XCTestCase {
    private func model(_ ring: ScriptRing, _ sleeper: TestSleeper) -> LiveModel {
        LiveModel(make: { ring.make() }, store: GestureStore(files: LiveMemoryFiles()), sleep: { await sleeper.sleep($0) })
    }

    private func settle() async { for _ in 0 ..< 2000 { await Task.yield() } }

    private func front(_ model: LiveModel) { model.phaseChanged(active: true, background: false) }
    private func back(_ model: LiveModel) { model.phaseChanged(active: false, background: true) }

    /// (a) A cold start runs live heart rate once the app becomes active, with no tap and no heart rate page open; the
    /// launch's inactive phase does not, nor does an inactive moment after (Control Center, the app switcher).
    func testAColdStartThatBecomesActiveRunsHeartRate() async {
        let ring = ScriptRing(), sleeper = TestSleeper()
        let live = model(ring, sleeper)
        live.phaseChanged(active: false, background: false)   // the launch: inactive first
        await settle()
        XCTAssertEqual(ring.runs, [])
        front(live)
        await waitUntil("heart rate runs") { ring.streaming }
        XCTAssertEqual(ring.runs, [.heartRate])
        XCTAssertTrue(live.heartRate.running)
        live.phaseChanged(active: false, background: false)
        front(live)
        await settle()
        XCTAssertEqual([ring.runs.count, ring.stops], [1, 0], "inactive and back: the same session goes on")
        back(live)
        await waitUntil("stopped") { !live.isRunning }
    }

    /// (b) The background stops it and plans nothing; the next return to the front starts it again. Nothing measured
    /// stays on the page (the app switcher's snapshot).
    func testTheBackgroundStopsLiveAndTheFrontStartsItAgain() async {
        let ring = ScriptRing(), sleeper = TestSleeper()
        let live = model(ring, sleeper)
        front(live)
        await waitUntil("heart rate runs") { ring.streaming }
        back(live)
        await waitUntil("stopped") { !live.isRunning }
        await settle()
        XCTAssertEqual([ring.runs.count, ring.stops], [1, 1])
        XCTAssertEqual(sleeper.asked, [], "no retry in the background")
        XCTAssertNil(live.heartRate.bpm)
        XCTAssertEqual(live.heartRate.message, "Stopped.")
        front(live)
        await waitUntil("heart rate again") { ring.runs.count == 2 && ring.streaming }
        XCTAssertEqual(ring.runs, [.heartRate, .heartRate])
        back(live)
        await waitUntil("stopped") { !live.isRunning }
    }

    /// (c) Ends that can clear by themselves begin again after 2, 5, 15, then every 30 s while the app is in front; the
    /// card says so. A session that streamed (its time limit) starts the back-off over.
    func testEndsThatClearBeginAgainAfterTheBackOff() async {
        for end in [LiveEnd.connectFailed, .linkLost, .sync, .busy, .wizard] {
            let ring = ScriptRing([end, end, end, end, end]), sleeper = TestSleeper()
            let live = model(ring, sleeper)
            front(live)
            for tries in 1 ... 5 {
                await waitUntil("\(end): wait \(tries)") { sleeper.waiting == 1 }
                XCTAssertEqual(ring.runs.count, tries, "\(end)")
                XCTAssertTrue(live.heartRate.message?.hasSuffix("Live starts again by itself.") == true, "\(end): \(live.heartRate.message ?? "nil")")
                sleeper.wake()
            }
            await waitUntil("\(end): the sixth streams") { ring.streaming }
            XCTAssertEqual(sleeper.asked, [2_000, 5_000, 15_000, 30_000, 30_000], "\(end)")
            XCTAssertEqual(ring.runs, Array(repeating: .heartRate, count: 6))
            back(live)
            await waitUntil("\(end): stopped") { !live.isRunning }
        }
        let ring = ScriptRing([.timeLimit, .timeLimit]), sleeper = TestSleeper()
        let live = model(ring, sleeper)
        front(live)
        for _ in 1 ... 2 {
            await waitUntil("a wait") { sleeper.waiting == 1 }
            sleeper.wake()
        }
        await waitUntil("the third streams") { ring.streaming }
        XCTAssertEqual(sleeper.asked, [2_000, 2_000], "it streamed: the back-off starts over")
        back(live)
        await waitUntil("stopped") { !live.isRunning }
    }

    /// (c) Never in the background: a retry planned before it does nothing, and a session that ends there plans none.
    func testNothingIsTriedAgainInTheBackground() async {
        let ring = ScriptRing([.connectFailed]), sleeper = TestSleeper()
        let live = model(ring, sleeper)
        front(live)
        await waitUntil("a wait") { sleeper.waiting == 1 }
        back(live)
        sleeper.wake()
        await settle()
        XCTAssertEqual(ring.runs.count, 1, "the planned retry did nothing")
        front(live)
        await waitUntil("back in front") { ring.streaming }
        XCTAssertEqual(ring.runs.count, 2)

        // A link lost as the app goes: the end comes in the background, and nothing is planned.
        let lost = ScriptRing(), other = TestSleeper()
        let second = model(lost, other)
        front(second)
        await waitUntil("streams") { lost.streaming }
        back(second)
        await waitUntil("stopped") { !second.isRunning }
        await settle()
        XCTAssertEqual(other.asked, [])
        back(live)
        await waitUntil("stopped") { !live.isRunning }
    }

    /// (c) Ends that cannot clear by themselves are not tried again until the next return to the front (an inactive
    /// moment is not one), or Start.
    func testEndsThatCannotClearWaitForTheNextFront() async {
        for end in [LiveEnd.noBeats, .refused, .noRing, .latched, .authFailed, .guardRefused, .stateFailed] {
            let ring = ScriptRing([end, end]), sleeper = TestSleeper()
            let live = model(ring, sleeper)
            front(live)
            await waitUntil("\(end): ended") { ring.runs.count == 1 && !live.isRunning }
            live.phaseChanged(active: false, background: false)
            front(live)
            await settle()
            XCTAssertEqual(ring.runs.count, 1, "\(end)")
            XCTAssertEqual(sleeper.asked, [], "\(end)")
            XCTAssertEqual(live.heartRate.message, LiveModel.text(end, .heartRate), "\(end): no promise to start again")
            back(live)
            front(live)
            await waitUntil("\(end): the next front") { ring.runs.count == 2 && !live.isRunning }
            live.resume()
            await waitUntil("\(end): Start") { ring.streaming }
            XCTAssertEqual(ring.runs.count, 3, "\(end)")
            back(live)
            await waitUntil("\(end): stopped") { !live.isRunning }
        }
    }

    /// (d) Stop holds until the next return to the front (not an inactive moment), or Start.
    func testStopHoldsUntilTheNextFront() async {
        let ring = ScriptRing(), sleeper = TestSleeper()
        let live = model(ring, sleeper)
        front(live)
        await waitUntil("streams") { ring.streaming }
        live.stop()
        await waitUntil("stopped") { !live.isRunning }
        live.phaseChanged(active: false, background: false)
        front(live)
        await settle()
        XCTAssertEqual(ring.runs.count, 1, "held")
        XCTAssertEqual(sleeper.asked, [])
        live.resume()
        await waitUntil("Start") { ring.runs.count == 2 && ring.streaming }
        live.stop()
        await waitUntil("stopped") { !live.isRunning }
        back(live)
        front(live)
        await waitUntil("the next front") { ring.runs.count == 3 && ring.streaming }
        back(live)
        await waitUntil("stopped") { !live.isRunning }
    }

    /// (e) The Motion screen takes the ring for motion and heart rate stops; motion comes back after the background
    /// while the screen is open; leaving it brings heart rate back. One stream at a time throughout.
    func testTheMotionScreenTakesTheRing() async {
        let ring = ScriptRing(), sleeper = TestSleeper()
        let live = model(ring, sleeper)
        front(live)
        await waitUntil("heart rate") { ring.streaming }
        live.motionScreen(open: true)
        await waitUntil("motion") { ring.runs.count == 2 && ring.streaming }
        XCTAssertEqual(ring.runs, [.heartRate, .motion])
        XCTAssertFalse(live.heartRate.running)
        XCTAssertTrue(live.motionPage.running)
        back(live)   // a Shortcut opened by a gesture sends the app to the background
        await waitUntil("stopped") { !live.isRunning }
        front(live)
        await waitUntil("motion again") { ring.runs.count == 3 && ring.streaming }
        XCTAssertEqual(ring.runs.last, .motion)
        live.motionScreen(open: false)
        await waitUntil("heart rate back") { ring.runs.count == 4 && ring.streaming }
        XCTAssertEqual(ring.runs, [.heartRate, .motion, .motion, .heartRate])
        XCTAssertEqual(ring.stops, 3, "each stopped before the next began")
        back(live)
        await waitUntil("stopped") { !live.isRunning }
    }

    /// (e) A motion session at its 2-minute limit begins again while the screen is open; Stop holds motion as it does
    /// heart rate.
    func testMotionBeginsAgainAtItsLimitAndStopHoldsIt() async {
        let ring = ScriptRing([.timeLimit]), sleeper = TestSleeper()
        let live = model(ring, sleeper)
        live.motionScreen(open: true)
        front(live)
        await waitUntil("the limit's wait") { sleeper.waiting == 1 }
        XCTAssertEqual(ring.runs, [.motion])
        sleeper.wake()
        await waitUntil("motion again") { ring.streaming }
        XCTAssertEqual(ring.runs, [.motion, .motion])
        live.stop()
        await waitUntil("stopped") { !live.isRunning }
        live.motionScreen(open: false)
        await settle()
        XCTAssertEqual(ring.runs.count, 2, "held: leaving the screen starts nothing")
        back(live)
        front(live)
        await waitUntil("heart rate at the next front") { ring.runs.count == 3 && ring.streaming }
        XCTAssertEqual(ring.runs.last, .heartRate)
        back(live)
        await waitUntil("stopped") { !live.isRunning }
    }

    /// (g) Live shows on Today and the heart rate pages only while the dashboard is unlocked, and on Today only while a
    /// rate flows.
    func testNothingLiveShowsWhileLocked() throws {
        let page = try XCTUnwrap(TodayPage.parse(Array(dashboardPage("2026-12-10").utf8)))
        var flowing = LiveModel.HeartRatePage()
        (flowing.running, flowing.bpm) = (true, 61)
        let open: [DashboardState] = [.loading, .loaded(page), .stale(since: nil, reached: false), .noData, .needsUpdate]
        let shut: [DashboardState] = [.locked, .noServer, .noPasscode, .noAccess(device: "phone-1"), .enteringCode(malformed: false), .asking,
                                      .accessFailed(.notGranted), .refused(device: "phone-1")]
        for state in open {
            XCTAssertTrue(LiveCardFace.unlocked(state), "\(state)")
            XCTAssertEqual(LiveCardFace.today(flowing, state), "61", "\(state)")
        }
        for state in shut {
            XCTAssertFalse(LiveCardFace.unlocked(state), "\(state)")
            XCTAssertNil(LiveCardFace.today(flowing, state), "\(state)")
        }
        var starting = flowing
        starting.bpm = nil
        XCTAssertNil(LiveCardFace.today(starting, .loaded(page)), "no rate yet")
        var ended = flowing
        ended.running = false
        XCTAssertNil(LiveCardFace.today(ended, .loaded(page)), "not running")
    }

    /// (g) The app's dashboard at launch is locked: nothing live shows, whatever the ring sends.
    func testTheDashboardAtLaunchShowsNoLive() throws {
        let w = try UIAppScreensTests.World()
        var flowing = LiveModel.HeartRatePage()
        (flowing.running, flowing.bpm) = (true, 61)
        XCTAssertFalse(LiveCardFace.unlocked(w.screens.today.dashboard.state))
        XCTAssertNil(LiveCardFace.today(flowing, w.screens.today.dashboard.state))
    }

    // MARK: The app's live session

    private func synced(_ w: UIAppScreensTests.World, _ serial: String) throws {
        let now = w.clock.nowMs()
        try w.services.state.update { $0.rings[serial]!.nextAttemptMs = now + 3 * 3_600_000 }
    }

    /// Answers write `n` (its "written") with `values`; returns what was written.
    private func answer(_ w: UIAppScreensTests.World, _ n: Int, _ values: [[UInt8]]) async -> [UInt8] {
        await waitUntil("write \(n)") { w.driver.writes.count >= n }
        w.driver.emit(.wrote(nil))
        for value in values { w.driver.emit(.value(value)) }
        let writes = w.driver.writes
        return writes.count >= n ? writes[n - 1].bytes : []
    }

    /// A live heart rate session over the fake driver, from its connect to its subscription: writes `from` on.
    private func streamHeartRate(_ w: UIAppScreensTests.World, from first: Int) async {
        w.driver.emit(.ready(peripheralId: BackgroundLinksTests.ringB))
        _ = await answer(w, first, [[0x2f, 0x10, 0x2c] + [UInt8](repeating: 7, count: 15)])
        _ = await answer(w, first + 1, [[0x2f, 0x02, 0x2e, 0x00]])
        let start = await answer(w, first + 2, [[0x2f, 0x03, 0x23, 0x02, 0x00]])
        XCTAssertEqual(start, [0x2f, 0x03, 0x22, 0x02, 0x03], "the live heart rate start")
        let subscribe = await answer(w, first + 3, [[0x2f, 0x03, 0x27, 0x02, 0x00]])
        XCTAssertEqual(subscribe, [0x2f, 0x03, 0x26, 0x02, 0x02])
    }

    /// Its stop: the subscription's 0, OFF and the restore, writes `from` on.
    private func stopsHeartRate(_ w: UIAppScreensTests.World, from first: Int) async {
        let unsubscribe = await answer(w, first, [[0x2f, 0x03, 0x27, 0x02, 0x00]])
        XCTAssertEqual(unsubscribe, [0x2f, 0x03, 0x26, 0x02, 0x00])
        let off = await answer(w, first + 1, [[0x07, 0x01, 0x00]])
        XCTAssertEqual(off, [0x06, 0x04, 0x00, 0x00, 0x00, 0x00], "OFF")
        let restore = await answer(w, first + 2, [[0x2f, 0x03, 0x23, 0x02, 0x00]])
        XCTAssertEqual(restore, [0x2f, 0x03, 0x22, 0x02, 0x01], "the restore")
    }

    /// (a, b) The app's real session: live heart rate begins as the app becomes active, with no page; the background
    /// stops it with the subscription's 0, OFF and the restore; the next return to the front connects again.
    func testTheAppsLiveHeartRateFollowsTheFront() async throws {
        let w = try UIAppScreensTests.World()
        try w.addRing("RINGB", peripheralId: BackgroundLinksTests.ringB)
        try synced(w, "RINGB")
        let live = w.screens.live
        live.phaseChanged(active: true, background: false)
        await waitUntil("the live session connects") { w.driver.starts.count == 1 }
        await streamHeartRate(w, from: 1)
        XCTAssertTrue(live.heartRate.running)
        live.phaseChanged(active: false, background: true)
        await stopsHeartRate(w, from: 5)
        await waitUntil("ended") { !live.isRunning }
        XCTAssertEqual(w.log.lines.filter { $0.contains("live heart rate: ") && $0.contains("ended: stopped") }.count, 1)
        XCTAssertNil(try w.services.state.read().rings["RINGB"]?.liveCleanup, "nothing left to clean up")
        let connects = w.driver.starts.filter { $0.afterMs == 0 }.count
        live.phaseChanged(active: true, background: false)
        await waitUntil("connects again") { w.driver.starts.filter { $0.afterMs == 0 }.count == connects + 1 }
        live.phaseChanged(active: false, background: true)
        w.driver.emit(.failed(.connectFailed))   // a stop during the connect takes effect when it returns
        await waitUntil("ended") { !live.isRunning }
    }

    /// A sync that is due goes first: the app's live session touches nothing and logs nothing, and is tried again later.
    func testADueSyncGoesBeforeLive() async throws {
        let w = try UIAppScreensTests.World()
        try w.addRing("RINGB", peripheralId: BackgroundLinksTests.ringB)   // due now
        let stream = try XCTUnwrap(w.services.liveStream())
        let ended = LiveCollected<LiveSummary>()
        let run = Task { ended.add(await stream.run(.heartRate) { _ in }) }
        await waitUntil("returned at once") { !ended.items.isEmpty }
        XCTAssertEqual(w.driver.starts.count, 0, "no connect")
        if ended.items.isEmpty { w.driver.emit(.failed(.connectFailed)) }   // failed above: end its connect, not hang
        await run.value
        XCTAssertEqual(ended.items.first?.end, .busy)
        XCTAssertFalse(w.log.lines.contains { $0.contains("live heart rate") }, "nothing logged")
        XCTAssertTrue(LiveModel.retries(.busy))
    }

    /// A sync that falls due while live runs takes the ring at once (live never delays a drain): live stops with its
    /// subscription's 0, OFF and restore as `.sync`, and the coordinator connects for the sync straight after.
    func testASyncDueWhileLiveRunsTakesTheRing() async throws {
        let w = try UIAppScreensTests.World()
        try w.addRing("RINGB", peripheralId: BackgroundLinksTests.ringB)
        try synced(w, "RINGB")
        let stream = try XCTUnwrap(w.services.liveStream())
        let ended = LiveCollected<LiveSummary>()
        let run = Task { ended.add(await stream.run(.heartRate) { _ in }) }
        await waitUntil("the live session connects") { w.driver.starts.count == 1 }
        await streamHeartRate(w, from: 1)
        let now = w.clock.nowMs()
        try w.services.state.update { $0.rings["RINGB"]!.nextAttemptMs = now }   // "Sync now", or its time came
        w.services.coordinator.recheckArming()
        await stopsHeartRate(w, from: 5)
        await waitUntil("live ended") { !ended.items.isEmpty }
        guard !ended.items.isEmpty else { return }   // failed above; `run` is left waiting, not awaited
        await run.value
        XCTAssertEqual(ended.items.first?.end, .sync)
        XCTAssertFalse(LiveModel.retries(.stopped))
        await waitUntil("the sync's connect") { w.driver.starts.count == 2 }
        XCTAssertEqual(w.driver.starts.last?.afterMs, 0, "armed for now")
    }
}
