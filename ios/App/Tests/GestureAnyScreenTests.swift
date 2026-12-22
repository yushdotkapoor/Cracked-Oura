// GEST-6: gestures run their Shortcuts on every screen: heart rate and motion in one session, the fallback when the ring
// sends only one of them, and when nothing runs. Then the app's real session over the fake Bluetooth driver.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class GestureAnyScreenTests: XCTestCase {
    private typealias Lives = GestureShortcutTests.Lives
    private typealias Opened = GestureShortcutTests.Opened
    private static let rest = AcmSample(x: 0, y: 0, z: 1000), spike = AcmSample(x: 0, y: 0, z: 3500)
    private static func still(_ seconds: Double) -> [AcmSample] { [AcmSample](repeating: rest, count: Int(seconds * 49)) }
    private static let doubleTap = [spike] + [AcmSample](repeating: rest, count: 9) + [spike] + still(1)

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ value: Bool) { self.value = value }
        var on: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private func mapped(_ model: LiveModel) -> LiveModel {
        model.setShortcut("Lights", for: Gestures.doubleTap)
        model.setRunShortcuts(true)
        return model
    }

    private func model(_ lives: Lives, _ opened: Opened, unlocked: Flag = Flag(true), haptics: Counter = Counter(),
                       sleeper: TestSleeper = TestSleeper()) -> LiveModel {
        mapped(LiveModel(make: { lives.make() }, store: GestureStore(files: LiveMemoryFiles()), onDetect: { haptics.add() },
                         openURL: { opened.open($0) }, now: { opened.now }, unlocked: { unlocked.on }, sleep: { await sleeper.sleep($0) }))
    }

    private func model(_ ring: ScriptRing, sleeper: TestSleeper? = nil) -> LiveModel {
        mapped(LiveModel(make: { ring.make() }, store: GestureStore(files: LiveMemoryFiles()), sleep: { await sleeper?.sleep($0) }))
    }

    private func settle() async { for _ in 0 ..< 2000 { await Task.yield() } }
    private func front(_ model: LiveModel) { model.phaseChanged(active: true, background: false) }
    private func leave(_ model: LiveModel) {
        model.phaseChanged(active: false, background: false)
        model.phaseChanged(active: false, background: true)
    }
    private func end(_ model: LiveModel) async {
        leave(model)
        model.stop()
        await waitUntil("stopped") { !model.isRunning }
    }

    /// No Motion screen: one session of both, a gesture opens its Shortcut, the session outlives the trip to Shortcuts, and
    /// the next gesture opens it again. The heart rate shows all the while.
    func testAGestureRunsItsShortcutFromAnyScreenAndAgainAfterComingBack() async {
        let lives = Lives(), opened = Opened()
        let model = model(lives, opened)
        front(model)
        await waitUntil("both run") { lives.last?.played == true }
        XCTAssertEqual(lives.last?.runs, [.both])
        for _ in 0 ..< 5 { lives.last?.push(.beat(LiveBeat(ibiMs: 1000, valid: true))) }
        XCTAssertEqual(model.heartRate.bpm, 60)
        lives.last?.send(Self.still(1) + Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 1)
        opened.advance(0.5)
        leave(model)
        opened.advance(8)
        lives.last?.send(Self.still(1) + Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 1, "nothing in the background")
        front(model)
        lives.last?.send(Self.still(1) + Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 2)
        XCTAssertEqual([lives.count, lives.last?.stops], [1, 0], "the same session")
        opened.advance(LiveModel.leavingS)
        await end(model)
    }

    /// The switch off, or no gesture with a Shortcut: heart rate alone, and motion alone on the Motion screen, as before.
    func testWithoutAShortcutToRunNothingChanges() async {
        for change in ["switch off", "nothing assigned"] {
            let ring = ScriptRing()
            let model = model(ring)
            if change == "switch off" { model.setRunShortcuts(false) } else { model.setShortcut("", for: Gestures.doubleTap) }
            front(model)
            await waitUntil("heart rate") { ring.streaming }
            model.heartRateScreen(open: true)
            model.heartRateScreen(open: false)
            model.motionScreen(open: true)
            await waitUntil("motion") { ring.runs.count == 2 && ring.streaming }
            model.motionScreen(open: false)
            await waitUntil("heart rate again") { ring.runs.count == 3 && ring.streaming }
            XCTAssertEqual(ring.runs, [.heartRate, .motion, .heartRate], change)
            await end(model)
        }
    }

    /// One session goes on from screen to screen; turning the switch on or off counts once the Motion screen is left. What
    /// is taught or set there ends with the screen.
    func testTheSessionGoesOnFromScreenToScreen() async {
        let lives = Lives(), opened = Opened()
        let model = model(lives, opened)
        front(model)
        await waitUntil("both run") { lives.last?.played == true }
        model.motionScreen(open: true)
        XCTAssertTrue(model.motionPage.running)
        model.teach("Knock")
        lives.last?.send(Self.still(1) + Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 0, "teaching")
        model.motionScreen(open: false)
        XCTAssertNil(model.motionPage.teaching)
        model.motionScreen(open: true)
        model.shortcutSheet(open: true)
        lives.last?.send(Self.still(1) + Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 0, "the sheet is open")
        model.shortcutSheet(open: false)
        model.motionScreen(open: false)
        model.heartRateScreen(open: true)
        lives.last?.send(Self.still(1) + Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 1)
        model.heartRateScreen(open: false)
        XCTAssertEqual([lives.count, lives.last?.stops], [1, 0], "never restarted")
        model.motionScreen(open: true)
        model.setRunShortcuts(false)
        XCTAssertEqual(lives.last?.stops, 0, "not under the owner's hands")
        model.motionScreen(open: false)
        await waitUntil("heart rate alone") { lives.count == 2 && lives.last?.runs == [.heartRate] }
        await end(model)
    }

    /// Locked: motion runs, but no Shortcut opens, except on the Motion screen, as before.
    func testNoShortcutRunsWhileLocked() async {
        let lives = Lives(), opened = Opened(), unlocked = Flag(false)
        let model = model(lives, opened, unlocked: unlocked)
        front(model)
        await waitUntil("both run") { lives.last?.played == true }
        lives.last?.send(Self.still(1) + Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 0)
        unlocked.on = true
        lives.last?.send(Self.still(1) + Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 1)
        opened.advance(10)
        unlocked.on = false
        model.motionScreen(open: true)
        lives.last?.send(Self.still(1) + Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 2, "the Motion screen")
        XCTAssertEqual(lives.count, 1)
        opened.advance(LiveModel.leavingS)
        await end(model)
    }

    /// Typing on any screen looks like taps: nothing opens while the keyboard is up, nor for a gesture begun then.
    func testNoShortcutRunsWhileTyping() async throws {
        let lives = Lives(), opened = Opened()
        let model = model(lives, opened)
        front(model)
        await waitUntil("both run") { lives.last?.played == true }
        lives.last?.send(Self.still(1))
        model.keyboard(shown: true)
        lives.last?.send(Self.doubleTap + Self.still(1) + [Self.spike])
        model.keyboard(shown: false)
        lives.last?.send([AcmSample](repeating: Self.rest, count: 9) + [Self.spike] + Self.still(1))
        XCTAssertEqual(opened.urls.count, 0)
        lives.last?.send(Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 1)
        opened.advance(LiveModel.leavingS)
        await end(model)
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/UI/OuraRingApp.swift")
        let text = try String(contentsOf: app, encoding: .utf8)
        XCTAssertTrue(text.contains("keyboardWillShowNotification)) { _ in screens.live.keyboard(shown: true) }"))
        XCTAssertTrue(text.contains("keyboardDidHideNotification)) { _ in screens.live.keyboard(shown: false) }"))
    }

    /// Off the Motion screen the phone buzzes for a Shortcut that opens, not for each movement that looks like a gesture, and
    /// the stream redraws no heart rate card.
    func testTheOtherScreensStayQuiet() async {
        let lives = Lives(), opened = Opened(), haptics = Counter(), cards = Counter()
        let model = model(lives, opened, haptics: haptics)
        model.setShortcut("", for: Gestures.doubleTap)
        model.setShortcut("Lights", for: Gestures.wave)
        let card = NSObject()
        front(model)
        await waitUntil("both run") { lives.last?.played == true }
        await waitUntil("told") { model.heartRate.running }
        model.onChange(for: card) { cards.add() }
        lives.last?.send(Self.still(4))
        XCTAssertEqual(cards.value, 0)
        lives.last?.send(Self.doubleTap)
        XCTAssertEqual(model.motionPage.gestures.first { $0.name == Gestures.doubleTap }?.seen, 1)
        XCTAssertEqual(haptics.value, 0, "seen, no Shortcut")
        model.setShortcut("Lights", for: Gestures.doubleTap)
        lives.last?.send(Self.still(1) + Self.doubleTap)
        XCTAssertEqual([opened.urls.count, haptics.value], [1, 1])
        withExtendedLifetime(card) {}
        opened.advance(LiveModel.leavingS)
        await end(model)
    }

    // MARK: One stream only

    /// The ring misses one of the two: motion runs at once in their place, the card says why; heart rate goes first while
    /// its own screen is open. "Try again" tries both.
    func testOneStreamOnlyGivesGesturesTheRing() async {
        let ring = ScriptRing([.oneStream])
        let model = model(ring)
        front(model)
        await waitUntil("motion alone") { ring.runs.count == 2 && ring.streaming }
        XCTAssertEqual(ring.runs, [.both, .motion])
        let face = LiveCardFace(model.heartRate)
        XCTAssertEqual([face.title, face.line, face.button], ["Live heart rate", LiveModel.givesWay("heart rate silent"), "Try again"])
        XCTAssertEqual(LiveCardFace.todayNote(model.heartRate, .noData), LiveModel.givesWay("heart rate silent"))
        XCTAssertNil(LiveCardFace.todayNote(model.heartRate, .locked))
        model.heartRateScreen(open: true)
        await waitUntil("heart rate") { ring.runs.count == 3 && ring.streaming }
        XCTAssertEqual(ring.runs.last, .heartRate)
        XCTAssertTrue(model.heartRate.running)
        XCTAssertNil(LiveCardFace.todayNote(model.heartRate, .noData))
        model.heartRateScreen(open: false)
        await waitUntil("motion again") { ring.runs.count == 4 && ring.streaming }
        XCTAssertEqual(ring.runs.last, .motion)
        model.resume(.heartRate)
        await waitUntil("both are tried again") { ring.runs.count == 5 && ring.streaming }
        XCTAssertEqual(ring.runs.last, .both)
        await end(model)
    }

    /// Goes to the background and back, with no Shortcut opened, and waits for the session that runs then.
    private func away(_ model: LiveModel, _ ring: ScriptRing) async {
        leave(model)
        await waitUntil("stopped") { !model.isRunning }
        front(model)
        await waitUntil("a session streams") { ring.streaming }
    }

    /// A silent or stopped stream is forgotten at the next ordinary return: both are tried again, and if one is missing
    /// again motion alone follows with no wait.
    func testAnOrdinaryReturnTriesBothAgain() async {
        let ring = ScriptRing([.oneStream, nil, .oneStream]), sleeper = TestSleeper()
        let model = model(ring, sleeper: sleeper)
        front(model)
        await waitUntil("motion alone") { ring.runs.count == 2 && ring.streaming }
        await away(model, ring)
        await waitUntil("motion alone again") { ring.runs.count == 4 && ring.streaming }
        XCTAssertEqual(ring.runs, [.both, .motion, .both, .motion])
        await away(model, ring)
        XCTAssertEqual(ring.runs.last, .both)
        XCTAssertEqual(sleeper.asked, [], "no back-off on the way")
        await end(model)
    }

    /// Back before the background's stop has ended the old session: no session is kept, so both are tried.
    func testAQuickOrdinaryReturnTriesBothToo() async {
        let first = FakeLive(end: .oneStream), slow = FakeLive(waitsForStop: true), last = FakeLive(waitsForStop: true)
        let left = LiveCollected<Bool>()
        let model = mapped(LiveModel(make: {
            left.add(true)
            return [first, slow, last][left.items.count - 1]
        }, store: GestureStore(files: LiveMemoryFiles())))
        front(model)
        await waitUntil("motion alone") { slow.played }
        XCTAssertEqual(slow.runs, [.motion])
        slow.stopsSlowly = true
        leave(model)
        front(model)
        slow.stopsSlowly = false
        slow.stop()
        await waitUntil("the next") { last.played }
        XCTAssertEqual(last.runs, [.both])
        await end(model)
    }

    /// What the ring refused is remembered over ordinary returns, each on its own; "Try again" clears it.
    func testARefusalIsRemembered() async {
        let ring = ScriptRing([.oneStream], gone: "heart rate refused, status 01")
        let model = model(ring)
        front(model)
        await waitUntil("motion alone") { ring.runs.count == 2 && ring.streaming }
        await away(model, ring)
        XCTAssertEqual(ring.runs, [.both, .motion, .motion])
        model.resume(.heartRate)
        await waitUntil("both") { ring.runs.count == 4 && ring.streaming }
        await away(model, ring)
        XCTAssertEqual(ring.runs, [.both, .motion, .motion, .both, .both], "Try again cleared it")
        await end(model)

        for (gone, dead, after) in [("motion silent", LiveEnd.refused, LiveKind.heartRate), ("motion refused, status 02", .noMotion, .motion)] {
            let ring = ScriptRing([.oneStream, dead], gone: gone)
            let model = self.model(ring)
            front(model)
            await waitUntil("heart rate") { ring.runs.count == 3 && ring.streaming }
            await away(model, ring)
            XCTAssertEqual(ring.runs, [.both, .motion, .heartRate, after], "\(gone), then \(dead)")
            await end(model)
        }
    }

    /// Back from a Shortcut within its time: the kept session goes on and so does the fallback. Back later, with that session
    /// stopped, is an ordinary return.
    func testAReturnFromAShortcutKeepsTheFallback() async {
        let ring = ScriptRing([.oneStream]), sleeper = TestSleeper()
        let model = model(ring, sleeper: sleeper)
        front(model)
        await waitUntil("motion alone") { ring.runs.count == 2 && ring.streaming }
        model.runShortcut("Lights")
        leave(model)
        await waitUntil("the wait") { sleeper.waiting == 1 }
        front(model)
        sleeper.wake()
        await settle()
        XCTAssertEqual([ring.runs.count, ring.stops], [2, 0], "the same session")
        XCTAssertEqual(model.heartRate.message, LiveModel.givesWay("heart rate silent"))
        model.motionScreen(open: true)
        model.motionScreen(open: false)
        await settle()
        XCTAssertEqual([ring.runs.count, ring.stops], [2, 0], "and it stays")
        model.runShortcut("Lights")
        leave(model)
        await waitUntil("the wait") { sleeper.waiting == 1 }
        sleeper.wake()
        await waitUntil("stopped") { !model.isRunning }
        front(model)
        await waitUntil("both") { ring.runs.count == 3 && ring.streaming }
        XCTAssertEqual(ring.runs.last, .both)
        await end(model)
    }

    /// Motion does not come alone either: heart rate runs everywhere rather than nothing. The Motion screen still tries, and
    /// once samples came there gestures have the ring again.
    func testMotionThatNeverComesLeavesHeartRate() async {
        for dead in [LiveEnd.noMotion, .refused] {
            let ring = ScriptRing([.oneStream, dead, nil, dead])
            let model = model(ring)
            front(model)
            await waitUntil("heart rate") { ring.runs.count == 3 && ring.streaming }
            XCTAssertEqual(ring.runs, [.both, .motion, .heartRate], "\(dead)")
            XCTAssertEqual(model.motionPage.notWorking, "Gestures don't work now. \(LiveModel.text(dead, .motion)) Tap Start to try again.")
            XCTAssertNil(LiveCardFace.todayNote(model.heartRate, .noData))
            model.motionScreen(open: true)
            await waitUntil("the Motion screen says so") { ring.runs.count == 4 && !model.isRunning }
            XCTAssertEqual(model.motionPage.message, LiveModel.text(dead, .motion))
            model.motionScreen(open: false)
            await waitUntil("heart rate again") { ring.runs.count == 5 && ring.streaming }
            XCTAssertEqual(ring.runs.last, .heartRate)
            model.motionScreen(open: true)
            model.resume(.motion)   // Start: its last end there could not clear by itself
            await waitUntil("motion comes") { ring.runs.count == 6 && ring.streaming }
            XCTAssertNil(model.motionPage.notWorking)
            XCTAssertEqual(model.heartRate.message, LiveModel.givesWay(nil))
            model.motionScreen(open: false)
            await settle()
            XCTAssertEqual(ring.runs.count, 6, "that session goes on: gestures have the ring again")
            XCTAssertTrue(ring.streaming)
            await away(model, ring)
            XCTAssertEqual(ring.runs.last, .both, "\(dead): a refusal the samples disproved is forgotten")
            await end(model)
        }
    }

    /// The card says what is known: that the ring does not send both only after it refused motion beside heart rate.
    func testTheCardClaimsNoMoreThanTheRingSaid() {
        let end = ", and your gestures need motion. The Live heart rate screen shows it, and gestures wait there."
        for gone in ["heart rate silent", "motion silent", "motion stopped", nil] {
            XCTAssertEqual(LiveModel.givesWay(gone), "Not live now: your ring didn't keep sending heart rate and motion together" + end)
        }
        XCTAssertEqual(LiveModel.givesWay("motion refused, status 02"), "Not live: your ring doesn't send motion together with heart rate" + end)
        XCTAssertEqual(LiveModel.givesWay("heart rate refused, status 01"), "Not live: your ring refused live heart rate. Your gestures still work.")
    }

    /// Motion alone runs in heart rate's place, then does not: the card says what is wrong now, not that motion runs.
    func testTheCardSaysWhyMotionDoesNotRunEither() async {
        for (end, line, button) in [(LiveEnd.connectFailed, "The ring could not be reached. Keep it near the phone. Live starts again by itself.", nil),
                                    (.latched, "Ring sync is stopped; the Ring tab says why.", "Try again"),
                                    (.authFailed, "The ring did not accept this phone's key.", "Try again")] as [(LiveEnd, String, String?)] {
            let ring = ScriptRing([.oneStream, end]), sleeper = TestSleeper()
            let model = model(ring, sleeper: sleeper)
            front(model)
            await waitUntil("motion ended") { ring.runs.count == 2 && !model.isRunning }
            let face = LiveCardFace(model.heartRate)
            XCTAssertEqual([face.line, face.button], [line, button], "\(end)")
            XCTAssertNil(LiveCardFace.todayNote(model.heartRate, .noData))
            leave(model)
            sleeper.wake()
        }
    }

    /// The reason remembered with a refusal is that refusal's, whatever came after it.
    func testARememberedRefusalKeepsItsReason() async {
        let gone = "heart rate refused, status 01"
        let ring = ScriptRing([.oneStream, .noMotion], gone: gone)
        let model = model(ring)
        front(model)
        await waitUntil("heart rate") { ring.runs.count == 3 && ring.streaming }
        await away(model, ring)
        XCTAssertEqual(ring.runs.last, .motion)
        XCTAssertEqual(model.heartRate.message, LiveModel.givesWay(gone))
        XCTAssertNil(model.motionPage.notWorking)
        await end(model)
    }

    /// Neither stream came: both are tried once more, then motion alone; the next ordinary return tries both again.
    func testSilentTwiceTriesMotionAlone() async {
        let ring = ScriptRing([.bothSilent, .bothSilent]), sleeper = TestSleeper()
        let model = model(ring, sleeper: sleeper)
        front(model)
        await waitUntil("the wait") { sleeper.waiting == 1 }
        XCTAssertEqual(LiveCardFace(model.heartRate).line, "The ring sent nothing. Live starts again by itself.")
        sleeper.wake()
        await waitUntil("motion alone") { ring.runs.count == 3 && ring.streaming }
        XCTAssertEqual(ring.runs, [.both, .both, .motion])
        XCTAssertEqual(sleeper.asked, [2_000], "motion follows at once")
        XCTAssertEqual(model.heartRate.message, LiveModel.givesWay(nil))
        await away(model, ring)
        XCTAssertEqual(ring.runs.last, .both)
        await end(model)
    }

    /// Motion does not come alone either: heart rate everywhere. If that doesn't come too, the ring is not said to lack it.
    func testSilentTwiceAndNoMotionLeavesHeartRate() async {
        for none in [false, true] {
            let ring = ScriptRing([.bothSilent, .bothSilent, .noMotion] + (none ? [.noBeats] : [])), sleeper = TestSleeper()
            let model = model(ring, sleeper: sleeper)
            front(model)
            await waitUntil("the wait") { sleeper.waiting == 1 }
            sleeper.wake()
            await waitUntil("heart rate") { ring.runs.count == 4 && (none ? !model.isRunning : ring.streaming) }
            XCTAssertEqual(ring.runs, [.both, .both, .motion, .heartRate])
            XCTAssertEqual(sleeper.asked, [2_000])
            XCTAssertEqual(model.motionPage.notWorking, "Gestures don't work now. The ring sent no motion. Tap Start to try again.")
            if none {
                let face = LiveCardFace(model.heartRate)
                XCTAssertEqual([face.line, face.button], ["No heart rate could be read.", "Try again"])
            }
            await end(model)
        }
    }

    /// "Try again" after that starts the count over too: a connect that fails then settles nothing.
    func testTryAgainAfterSilentTwiceCountsAnew() async {
        let ring = ScriptRing([.bothSilent, .bothSilent, .latched, .connectFailed]), sleeper = TestSleeper()
        let model = model(ring, sleeper: sleeper)
        front(model)
        await waitUntil("the wait") { sleeper.waiting == 1 }
        sleeper.wake()
        await waitUntil("motion ended") { ring.runs.count == 3 && !model.isRunning }
        model.resume(.heartRate)
        await waitUntil("the wait") { sleeper.waiting == 1 }
        sleeper.wake()
        await waitUntil("a stream") { ring.runs.count == 5 && ring.streaming }
        XCTAssertEqual(ring.runs, [.both, .both, .motion, .both, .both])
        await end(model)
    }

    /// Only two in a row count: not over a session that got the streams, however it ended, nor over an ordinary return. A
    /// connect that failed between them says nothing.
    func testTheSilentCountStartsOver() async {
        for (script, came, last) in [([.bothSilent, .bothSilent, .bothSilent], [1], LiveKind.both), ([.bothSilent, .linkLost, .bothSilent], [1], .both),
                                     ([.bothSilent, .connectFailed, .bothSilent], [], .motion)] as [([LiveEnd?], Set<Int>, LiveKind)] {
            let ring = ScriptRing(script, came: came), sleeper = TestSleeper()
            let model = model(ring, sleeper: sleeper)
            front(model)
            for _ in 0 ..< (last == .both ? 3 : 2) {
                await waitUntil("the wait") { sleeper.waiting == 1 }
                sleeper.wake()
            }
            await waitUntil("a stream") { ring.runs.count == 4 && ring.streaming }
            XCTAssertEqual(ring.runs, [.both, .both, .both, last], "\(script)")
            await end(model)
        }
        let ring = ScriptRing([.bothSilent, .bothSilent]), sleeper = TestSleeper()
        let model = model(ring, sleeper: sleeper)
        front(model)
        await waitUntil("the wait") { sleeper.waiting == 1 }
        leave(model)
        front(model)
        await waitUntil("both waits") { sleeper.waiting == 2 }
        sleeper.wake()
        await waitUntil("a stream") { ring.runs.count == 3 && ring.streaming }
        XCTAssertEqual(ring.runs, [.both, .both, .both], "a return")
        await end(model)
    }

    /// Motion that starts and stops within a minute is tried less and less often; after a longer session at once again.
    func testMotionThatKeepsStoppingBacksOff() async {
        for (ms, waits) in [(UInt64(20_000), [UInt64(2_000), 5_000, 15_000]), (60_000, [2_000, 2_000, 2_000])] {
            let ring = ScriptRing([.oneStream, .motionStopped, .motionStopped, .motionStopped], stoppedAfterMs: ms), sleeper = TestSleeper()
            let model = model(ring, sleeper: sleeper)
            front(model)
            for _ in waits {
                await waitUntil("the wait") { sleeper.waiting == 1 }
                sleeper.wake()
            }
            await waitUntil("motion") { ring.runs.count == 5 && ring.streaming }
            XCTAssertEqual(sleeper.asked, waits, "\(ms) ms")
            await end(model)
        }
    }

    /// "Try again" on the card counts for the session of both, though its last end could not clear by itself.
    func testTryAgainStartsBothAfterADeadEnd() async {
        let ring = ScriptRing([.authFailed])
        let model = model(ring)
        front(model)
        await waitUntil("ended") { ring.runs.count == 1 && !model.isRunning }
        XCTAssertEqual(LiveCardFace(model.heartRate).button, "Try again")
        model.resume(.heartRate)
        await waitUntil("both") { ring.runs.count == 2 && ring.streaming }
        XCTAssertEqual(ring.runs, [.both, .both])
        await end(model)
    }

    /// The keyboard goes with the app to the background; one that is up again before the app is active still counts.
    func testTheKeyboardIsForgottenOnTheWayOutNotOnTheReturn() async {
        for (upAgain, count) in [(false, 1), (true, 0)] {
            let lives = Lives(), opened = Opened()
            let model = model(lives, opened)
            front(model)
            await waitUntil("both run") { lives.last?.played == true }
            model.keyboard(shown: true)
            leave(model)
            await waitUntil("stopped") { !model.isRunning }
            if upAgain { model.keyboard(shown: true) }
            front(model)
            await waitUntil("both run again") { lives.count == 2 && lives.last?.played == true }
            lives.last?.send(Self.still(1) + Self.doubleTap)
            XCTAssertEqual(opened.urls.count, count)
            opened.advance(LiveModel.leavingS)
            await end(model)
        }
    }

    func testTheMotionScreenSaysThatGesturesDoNotWork() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/UI/LiveViews.swift")
        let text = try String(contentsOf: views, encoding: .utf8)
        XCTAssertTrue(text.contains("if let problem = page.notWorking {"))
        XCTAssertTrue(text.contains("Text(verbatim: problem)"))
    }

    // MARK: The app's session

    /// The app's own session streams both on one link. Locked, as at launch, a gesture opens nothing; on the Motion screen
    /// it does. A sync falling due takes the ring at once, with the subscription's 0, OFF and the restore.
    func testTheAppsSessionStreamsBothAndYieldsToASync() async throws {
        let opened = Opened()
        let w = try UIAppScreensTests.World(openURL: { opened.open($0) })
        try w.addRing("RINGB", peripheralId: BackgroundLinksTests.ringB)
        let now = w.clock.nowMs()
        try w.services.state.update { $0.rings["RINGB"]!.nextAttemptMs = now + 3 * 3_600_000 }
        let live = mapped(w.screens.live)
        front(live)
        await waitUntil("the live session connects") { w.driver.starts.count == 1 }
        w.driver.emit(.ready(peripheralId: BackgroundLinksTests.ringB))
        func answer(_ n: Int, _ value: [UInt8]) async -> [UInt8] {
            await waitUntil("write \(n)") { w.driver.writes.count >= n }
            w.driver.emit(.wrote(nil))
            w.driver.emit(.value(value))
            return w.driver.writes.count >= n ? w.driver.writes[n - 1].bytes : []
        }
        _ = await answer(1, [0x2f, 0x10, 0x2c] + [UInt8](repeating: 7, count: 15))
        _ = await answer(2, [0x2f, 0x02, 0x2e, 0x00])
        let heart = await answer(3, [0x2f, 0x03, 0x23, 0x02, 0x00])
        let subscribe = await answer(4, [0x2f, 0x03, 0x27, 0x02, 0x00])
        XCTAssertEqual([heart, subscribe], [[0x2f, 0x03, 0x22, 0x02, 0x03], [0x2f, 0x03, 0x26, 0x02, 0x02]])
        w.clock.pass(1)   // motion is asked for by a timer of 0 ms
        let motion = await answer(5, [0x07, 0x01, 0x00])
        XCTAssertEqual(motion, [0x06, 0x07, 0x20, 0, 0, 0, 1, 0, 0])
        var seq: UInt8 = 0
        func gesture() {
            let samples = Self.still(1) + Self.doubleTap
            for i in stride(from: 0, to: samples.count - 1, by: 2) {
                func le(_ v: Int16) -> [UInt8] { [UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8)] }
                let axes = [samples[i], samples[i + 1]].flatMap { le($0.x) + le($0.y) + le($0.z) }
                w.driver.emit(.value([0x33, 0x0e, 0x32, seq] + axes))
                seq &+= 1
            }
        }
        @Sendable func seen() -> Int { live.motionPage.gestures.first { $0.name == Gestures.doubleTap }?.seen ?? 0 }
        gesture()
        w.driver.emit(.value([0x2f, 0x08, 0x28, 0x02, 0x00, 0x02, 0x00, 0x00, 0x59, 0x13]))
        await waitUntil("seen, and the beat after it") { seen() == 1 && live.heartRate.pulses == 1 }
        XCTAssertEqual(opened.urls.count, 0, "locked")
        live.motionScreen(open: true)
        gesture()
        await waitUntil("opened") { opened.urls.count == 1 }
        live.motionScreen(open: false)
        let due = w.clock.nowMs()
        try w.services.state.update { $0.rings["RINGB"]!.nextAttemptMs = due }
        w.services.coordinator.recheckArming()
        let stops = [await answer(6, [0x2f, 0x03, 0x27, 0x02, 0x00]), await answer(7, [0x07, 0x01, 0x00]), await answer(8, [0x2f, 0x03, 0x23, 0x02, 0x00])]
        XCTAssertEqual(stops, [[0x2f, 0x03, 0x26, 0x02, 0x00], [0x06, 0x04, 0, 0, 0, 0], [0x2f, 0x03, 0x22, 0x02, 0x01]])
        await waitUntil("the sync's connect") { w.driver.starts.filter { $0.afterMs == 0 }.count == 2 }
        let lines = w.log.lines.filter { $0.contains("live heart rate and motion: ") }
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].contains("ended: a sync needed the ring; arrived: both; rate byte 50"), lines[0])
        XCTAssertFalse(lines[0].contains("Lights"))
        w.driver.emit(.failed(.connectFailed))
        await end(live)
    }
}
