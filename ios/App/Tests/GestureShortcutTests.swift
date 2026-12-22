// GEST-3: a gesture runs an Apple Shortcut. The mapping and the switch on the phone (GestureStore), the x-callback
// URL (GestureActions.url), which detections open it (LiveModel, GestureTrigger), the return scheme doing nothing
// (AppScreens.open), and no name reaching the sync log.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class GestureShortcutTests: XCTestCase {
    static let hz = 49

    final class Opened: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [URL] = []
        private var time: TimeInterval = 1000
        func open(_ url: URL) { lock.withLock { all.append(url) } }
        var urls: [URL] { lock.withLock { all } }
        var now: TimeInterval { lock.withLock { time } }
        func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
    }

    private static let rest = AcmSample(x: 0, y: 0, z: 1000)
    private static func still(_ seconds: Double) -> [AcmSample] { [AcmSample](repeating: rest, count: Int(seconds * Double(hz))) }
    /// A spike of 2.5 g on z.
    private static let spike = AcmSample(x: 0, y: 0, z: 3500)
    /// A flick: one knock of 7 g.
    private static let flick = AcmSample(x: 0, y: 0, z: 8000)
    /// A double tap (two spikes 10 samples apart), then a second still.
    private static let doubleTap = [spike] + [AcmSample](repeating: rest, count: 9) + [spike] + still(1)

    private struct Run {
        let model: LiveModel
        let fake: FakeLive
        let opened: Opened
        let log: RecordingLog
        let files: LiveMemoryFiles
    }

    /// A model with Double tap mapped (unless `mapped` is nil), the switch as `run`, in a running Motion session.
    private func running(mapped: String? = "Lights & Music", run: Bool = true, teach: String? = nil,
                         files: LiveMemoryFiles = LiveMemoryFiles(),
                         _ body: (Run) async -> Void) async {
        let fake = FakeLive(waitsForStop: true), opened = Opened(), log = RecordingLog()
        let model = LiveModel(make: { fake }, store: GestureStore(files: files), log: log, openURL: { opened.open($0) },
                              now: { opened.now })
        if let mapped { model.setShortcut(mapped, for: Gestures.doubleTap) }
        model.setRunShortcuts(run)
        if let teach { model.teach(teach) }
        let session = Task { await model.start(.motion) }
        while !fake.played { await Task.yield() }
        await body(Run(model: model, fake: fake, opened: opened, log: log, files: files))
        model.stop()
        await session.value
    }

    private static let expected = URL(string: "shortcuts://x-callback-url/run-shortcut?name=Lights%20%26%20Music&x-success=crackedoura%3A%2F%2F")!

    func testAMappingSavesLoadsAndClears() {
        let files = LiveMemoryFiles()
        let model = LiveModel(make: { nil }, store: GestureStore(files: files))
        XCTAssertFalse(model.motionPage.runShortcuts, "off until turned on")
        XCTAssertEqual(model.motionPage.gestures.map(\.shortcut), Gestures.builtIn.map { _ in nil })
        model.setShortcut("  Lights & Music ", for: Gestures.wave)
        model.setShortcut("Ignored", for: "No such gesture")
        model.setRunShortcuts(true)
        let loaded = LiveModel(make: { nil }, store: GestureStore(files: files)).motionPage
        XCTAssertTrue(loaded.runShortcuts)
        XCTAssertEqual(loaded.gestures.first { $0.name == Gestures.wave }?.shortcut, "Lights & Music")
        XCTAssertEqual(GestureStore(files: files).loadActions(), GestureActions(run: true, shortcuts: [Gestures.wave: "Lights & Music"]))
        model.setShortcut(" ", for: Gestures.wave)
        model.setRunShortcuts(false)
        XCTAssertEqual(GestureStore(files: files).loadActions(), GestureActions())
        XCTAssertEqual(LiveModel(make: { nil }, store: GestureStore(files: files)).motionPage.gestures.map(\.shortcut), Gestures.builtIn.map { _ in nil })
        // An unreadable file is none, the switch off.
        try? files.writeDurably(GestureStore.actionsPath, Array("{not json".utf8))
        XCTAssertEqual(GestureStore(files: files).loadActions(), GestureActions())
    }

    /// UI-FIX-1: the sheet owns its gesture's name, so what it saves reaches that gesture alone, whatever the screen's own
    /// state is by then (the alert read the name from a state its dismissal cleared).
    func testTheSheetSavesForItsOwnGesture() throws {
        let files = LiveMemoryFiles()
        let model = LiveModel(make: { nil }, store: GestureStore(files: files))
        var editing: ShortcutEdit? = ShortcutEdit(model.motionPage.gestures.first { $0.name == Gestures.flick }!)
        let sheet = try XCTUnwrap(editing)
        editing = nil   // dismissed first, then the button's action
        XCTAssertNil(editing)
        XCTAssertEqual([sheet.title, sheet.current], ["Shortcut for \(Gestures.flick)", ""])
        sheet.save(" Lights & Music ", to: model)
        XCTAssertEqual(GestureStore(files: files).loadActions().shortcuts, [Gestures.flick: "Lights & Music"])
        let again = ShortcutEdit(model.motionPage.gestures.first { $0.name == Gestures.flick }!)
        XCTAssertEqual(again.current, "Lights & Music", "the field starts with it")
        again.save("", to: model)
        XCTAssertEqual(GestureStore(files: files).loadActions().shortcuts, [:])

        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/UI/LiveViews.swift")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw XCTSkip("LiveViews.swift is not readable here") }
        let views = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(views.contains(".onTapGesture { editing = ShortcutEdit(row) }"))
        XCTAssertTrue(views.contains(".sheet(item: $editing) { ShortcutSheet(edit: $0, model: model) }"))
        XCTAssertTrue(views.contains("Button(\"Save\") { edit.save(typed, to: model) dismiss() }"))
        XCTAssertTrue(views.contains("Button(\"Run it now\") { model.runShortcut(typed) }"))
        XCTAssertFalse(views.contains(".alert(\"Shortcut\""))
        XCTAssertTrue(views.contains(".autocorrectionDisabled().textInputAutocapitalization(.never)"), "the name as typed")
        XCTAssertTrue(views.contains(".onAppear { model.shortcutSheet(open: true) } .onDisappear { model.shortcutSheet(open: false) }"))
        // "Name the gesture" reads the typed name from a state its dismissal does not clear.
        XCTAssertTrue(views.contains(".alert(\"Name the gesture\", isPresented: $naming) { TextField(\"Name\", text: $name) Button(\"Teach\") { model.teach(name) }"))
    }

    /// UI-FIX-1: "Run it now" opens the typed name once per tap, with the switch off, nothing saved and no session, and
    /// also right after a gesture's open (its cooldown is the gestures').
    func testRunItNowOpensOneURLWithTheSwitchOff() async {
        let opened = Opened(), files = LiveMemoryFiles()
        let model = LiveModel(make: { nil }, store: GestureStore(files: files), openURL: { opened.open($0) }, now: { opened.now })
        model.runShortcut("  ")
        XCTAssertEqual(opened.urls, [], "blank")
        model.runShortcut(" Lights & Music ")
        XCTAssertEqual(opened.urls, [Self.expected])
        XCTAssertFalse(model.motionPage.runShortcuts)
        XCTAssertEqual(GestureStore(files: files).loadActions(), GestureActions(), "it saves nothing")
        await running { r in
            r.fake.send(Self.still(3.5) + Self.doubleTap + Self.still(1))
            XCTAssertEqual(r.opened.urls.count, 1)
            r.model.runShortcut("Lights & Music")
            XCTAssertEqual(r.opened.urls, [Self.expected, Self.expected], "inside the cooldown")
            XCTAssertTrue(r.log.lines.allSatisfy { !$0.contains("Lights") })
        }
    }

    /// UI-FIX-1: no gesture opens a Shortcut while the sheet is open, nor after it closes for one made before; "Run it now"
    /// still does. Closed, or the Motion screen left with it open, gestures work again.
    func testNoGestureOpensAShortcutWhileTheSheetIsOpen() async {
        await running { r in
            r.fake.send(Self.still(3.5))
            r.model.shortcutSheet(open: true)
            r.fake.send(Self.doubleTap + Self.still(1.5))
            XCTAssertEqual(r.model.motionPage.gestures.first { $0.name == Gestures.doubleTap }?.seen, 1, "it was detected")
            XCTAssertEqual(r.opened.urls, [], "open")
            r.model.runShortcut("Lights & Music")
            XCTAssertEqual(r.opened.urls, [Self.expected], "Run it now")
            r.fake.send(Array(Self.doubleTap.prefix(11 + 14)))   // detected, its calm after not over yet
            XCTAssertEqual(r.model.motionPage.gestures.first { $0.name == Gestures.doubleTap }?.seen, 2, "detected while open")
            r.model.shortcutSheet(open: false)
            r.fake.send(Self.still(3.5))
            XCTAssertEqual(r.opened.urls.count, 1, "not after it closed")
            r.fake.send(Self.doubleTap)
            XCTAssertEqual(r.opened.urls.count, 2, "closed: gestures work again")
        }
        await running { r in
            r.model.motionScreen(open: true)
            r.model.shortcutSheet(open: true)
            r.model.motionScreen(open: false)   // left with the sheet open, and no word of the sheet closing
            r.fake.send(Self.still(3.5) + Self.doubleTap)
            XCTAssertEqual(r.opened.urls, [Self.expected], "the flag went with the screen")
        }
    }

    /// Forgetting a taught gesture drops its Shortcut: a gesture taught later under the name does not inherit it.
    func testForgettingATaughtGestureDropsItsShortcut() throws {
        let files = LiveMemoryFiles()
        let store = GestureStore(files: files)
        try store.save([Gestures.template(name: "Knock", recordings: [(0 ..< 30).map { _ in Vec3(0, 0, 1) }])])
        let model = LiveModel(make: { nil }, store: store)
        model.setShortcut("Front door", for: "Knock")
        XCTAssertEqual(store.loadActions().shortcuts, ["Knock": "Front door"])
        model.forget("Knock")
        XCTAssertEqual(store.loadActions().shortcuts, [:])
    }

    func testTheURLIsPercentEncoded() throws {
        XCTAssertEqual(GestureActions.url(running: "Lights & Music"), Self.expected)
        let names = ["Lights Off", "A & B", "Why? #1", "a+b=c/d;e", "Café crème", "Ünïcödé", "🎵 Play 🌙", "50% off"]
        for name in names {
            let url = try XCTUnwrap(GestureActions.url(running: name), name)
            let text = url.absoluteString
            XCTAssertTrue(text.hasPrefix("shortcuts://x-callback-url/run-shortcut?name="), text)
            let query = String(text.split(separator: "?", maxSplits: 1)[1])
            XCTAssertEqual(query.split(separator: "&").count, 2, "the name adds no parameter: \(text)")
            XCTAssertFalse(text.contains("#") || query.contains(" ") || query.contains("+"), text)
            XCTAssertTrue(text.allSatisfy(\.isASCII), text)
            let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, text)
            XCTAssertEqual(items, [URLQueryItem(name: "name", value: name), URLQueryItem(name: "x-success", value: "crackedoura://")], text)
        }
        XCTAssertEqual(GestureActions.url(running: "Café 🎵")?.absoluteString,
                       "shortcuts://x-callback-url/run-shortcut?name=Caf%C3%A9%20%F0%9F%8E%B5&x-success=crackedoura%3A%2F%2F")
    }

    /// The switch on, Double tap mapped, done on its own after the session's first seconds: one URL, once.
    func testAMappedDetectionOpensOneURL() async {
        await running { r in
            r.fake.send(Self.still(3.5) + Self.doubleTap + Self.still(2))
            XCTAssertEqual(r.opened.urls, [Self.expected])
        }
    }

    func testNoURLWithTheSwitchOffOrNoMapping() async {
        await running(run: false) { r in
            r.fake.send(Self.still(3.5) + Self.doubleTap)
            XCTAssertEqual(r.model.motionPage.gestures.first { $0.name == Gestures.doubleTap }?.seen, 1, "it was detected")
            XCTAssertEqual(r.opened.urls, [])
        }
        await running(mapped: nil) { r in
            r.model.setShortcut("Lights", for: Gestures.wave)
            r.fake.send(Self.still(3.5) + Self.doubleTap)
            XCTAssertEqual(r.model.motionPage.gestures.first { $0.name == Gestures.doubleTap }?.seen, 1)
            XCTAssertEqual(r.opened.urls, [])
        }
    }

    /// Nothing until the hand has been still for the calm before, from the session's start.
    func testNoURLBeforeTheSessionsFirstCalm() async {
        await running { r in
            r.fake.send(Self.still(0.6) + Self.doubleTap)
            XCTAssertEqual(r.model.motionPage.gestures.first { $0.name == Gestures.doubleTap }?.seen, 1)
            XCTAssertEqual(r.opened.urls, [])
            r.fake.send(Self.still(1) + Self.doubleTap)
            XCTAssertEqual(r.opened.urls, [Self.expected], "past the first calm")
        }
    }

    /// Nothing for 3 s after a Shortcut was opened (the clock, not the samples: it spans sessions).
    func testNoURLInsideTheCooldown() async {
        await running { r in
            r.fake.send(Self.still(3.5) + Self.doubleTap)
            XCTAssertEqual(r.opened.urls.count, 1)
            r.opened.advance(2.9)
            r.fake.send(Self.still(1.5) + Self.doubleTap)
            XCTAssertEqual(r.opened.urls.count, 1, "2.9 s after")
            r.opened.advance(0.2)
            r.fake.send(Self.still(1.5) + Self.doubleTap)
            XCTAssertEqual(r.opened.urls.count, 2, "3.1 s after")
            XCTAssertEqual(r.model.motionPage.gestures.first { $0.name == Gestures.doubleTap }?.seen, 3)
        }
    }

    /// A gesture inside other movement opens nothing: one followed within 0.3 s by another motion (typing, the first of
    /// a slow double tap's two Flicks), one that began less than 0.7 s after the last (inside a burst, the second Flick).
    func testNoURLForAGestureThatIsNotOnItsOwn() async {
        let tap = [Self.spike] + Self.still(0.3)
        await running { r in
            r.fake.send(Self.still(3.5) + Array(Self.doubleTap.prefix(10 + 20)) + tap)   // a tap 0.4 s after the double tap
            r.fake.send(Self.still(0.6) + Self.doubleTap + Self.still(1))                 // one 0.6 s after a tap
            XCTAssertEqual(r.model.motionPage.gestures.first { $0.name == Gestures.doubleTap }?.seen, 2)
            XCTAssertEqual(r.opened.urls, [])
        }
        // Two hard knocks over ~245 ms apart are two Flicks: neither stands alone.
        await running(mapped: nil) { r in
            r.model.setShortcut("Lights", for: Gestures.flick)
            r.fake.send(Self.still(3.5) + [Self.flick] + Self.still(0.4) + [Self.flick] + Self.still(2))
            XCTAssertEqual(r.model.motionPage.gestures.first { $0.name == Gestures.flick }?.seen, 2)
            XCTAssertEqual(r.opened.urls, [])
        }
    }

    /// A teaching recording is no detection: nothing opens, whatever it looks like.
    func testATeachingRecordingOpensNothing() async {
        await running(teach: "Knock") { r in
            r.fake.send(Self.still(3.5) + Self.doubleTap + Self.still(1))
            XCTAssertEqual(r.model.motionPage.teaching, LiveModel.teachingText("Knock", 1))
            XCTAssertEqual(r.opened.urls, [])
        }
    }

    /// A taught gesture runs its Shortcut too; neither its name nor the Shortcut's reaches the sync log, which counts
    /// the open.
    func testATaughtGestureRunsItsShortcutAndNoNameIsLogged() async throws {
        let files = LiveMemoryFiles(), taught = "Secret Café", shortcut = "Private & Thing #2"
        let circles = (0 ..< 3).flatMap { _ in liveSamples(seconds: 1, circle(0.6)) }
        await running(mapped: nil, teach: taught, files: files) { r in
            r.fake.send(circles)
        }
        XCTAssertEqual(GestureStore(files: files).load().templates.map(\.name), [taught])
        await running(mapped: nil, files: files) { r in
            r.model.setShortcut(shortcut, for: taught)
            r.fake.send(Self.still(3.5) + liveSamples(seconds: 1, circle(0.6)) + Self.still(1))
            XCTAssertEqual(r.opened.urls, [GestureActions.url(running: shortcut)])
            let logged = r.log.lines
            r.model.stop()
            while r.log.lines.count == logged.count { await Task.yield() }
            let all = r.log.lines
            XCTAssertTrue(all.last?.hasSuffix("taught 1; actions run 1") == true, "\(all)")
            for line in all {
                for secret in [taught, shortcut, "Secret", "Private", "Caf"] { XCTAssertFalse(line.contains(secret), line) }
                XCTAssertEqual(LogScrubber.scrub(line), line)
            }
        }
    }

    // MARK: GEST-3 review (M1, M9): across teaching, sessions and the background

    /// A new FakeLive for each session, as the app makes a new session for each start.
    final class Lives: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [FakeLive] = []
        func make() -> LiveStreaming {
            lock.withLock {
                let fake = FakeLive(waitsForStop: true)
                made.append(fake)
                return fake
            }
        }
        var count: Int { lock.withLock { made.count } }
        var last: FakeLive? { lock.withLock { made.last } }
    }

    private func mapped(_ lives: Lives, _ opened: Opened) -> LiveModel {
        let model = LiveModel(make: { lives.make() }, store: GestureStore(files: LiveMemoryFiles()), openURL: { opened.open($0) },
                              now: { opened.now })
        model.setShortcut("Lights & Music", for: Gestures.doubleTap)
        model.setRunShortcuts(true)
        return model
    }

    /// Starts a Motion session and returns once its fake runs.
    private func session(_ model: LiveModel, _ lives: Lives) async -> (Task<Void, Never>, FakeLive) {
        let before = lives.count
        let task = Task { await model.start(.motion) }
        while lives.count == before || lives.last?.played != true { await Task.yield() }
        return (task, lives.last!)
    }

    /// M1: a gesture detected, then Teach tapped before its 0.5 s calm after: the open it was waiting for does not come
    /// (no Shortcut runs while teaching). Once teaching is cancelled, the next one does.
    func testTeachingBeforeTheCalmAfterOpensNothing() async {
        await running { r in
            r.fake.send(Self.still(3.5) + [Self.spike] + [AcmSample](repeating: Self.rest, count: 9) + [Self.spike])
            var calm = 0
            while r.model.motionPage.gestures.first(where: { $0.name == Gestures.doubleTap })?.seen != 1, calm < Self.hz {
                r.fake.send([Self.rest])
                calm += 1
            }
            XCTAssertEqual(r.model.motionPage.gestures.first { $0.name == Gestures.doubleTap }?.seen, 1, "detected")
            XCTAssertLessThan(calm, GestureTrigger.calmAfter, "before its calm after")
            XCTAssertEqual(r.opened.urls, [])
            r.model.teach("Knock")
            r.fake.send(Self.still(1))
            XCTAssertEqual(r.opened.urls, [], "teaching began: nothing opens")
            r.model.cancelTeaching()
            r.fake.send(Self.still(1) + Self.doubleTap + Self.still(1))
            XCTAssertEqual(r.opened.urls, [Self.expected], "teaching cancelled: the next one opens")
        }
    }

    /// M9: each session settles anew. Two sessions on one model, Stop then Start: a double tap before the calm of the
    /// second opens nothing, however long the first ran; one after its first calm does.
    func testEachSessionSettlesAnew() async {
        let lives = Lives(), opened = Opened()
        let model = mapped(lives, opened)
        let (first, one) = await session(model, lives)
        one.send(Self.still(3.5))
        model.stop()
        await first.value
        opened.advance(60)
        let (second, two) = await session(model, lives)
        two.send(Self.still(0.6) + Self.doubleTap)
        XCTAssertEqual(opened.urls, [], "before the second session's calm")
        two.send(Self.still(2) + Self.doubleTap)
        XCTAssertEqual(opened.urls, [Self.expected])
        model.stop()
        await second.value
    }

    /// The 3 s after an open hold across Stop and Start (the clock, not the session).
    func testTheCooldownHoldsAcrossStopAndStart() async {
        let lives = Lives(), opened = Opened()
        let model = mapped(lives, opened)
        let (first, one) = await session(model, lives)
        one.send(Self.still(3.5) + Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 1)
        model.stop()
        await first.value
        opened.advance(1)
        let (second, two) = await session(model, lives)
        two.send(Self.still(3.5) + Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 1, "1 s after the open, in a new session")
        opened.advance(2.1)
        two.send(Self.still(1.5) + Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 2, "3.1 s after")
        model.stop()
        await second.value
    }

    /// The app back from the background (from Shortcuts) with the Motion screen open: motion starts again by itself
    /// (LIVE-5), with a fresh calm before.
    func testAReturnFromTheBackgroundRestartsMotionWithAFreshSettle() async {
        let lives = Lives(), opened = Opened()
        let model = mapped(lives, opened)
        model.motionScreen(open: true)
        model.phaseChanged(active: true, background: false)
        await waitUntil("motion runs") { lives.count == 1 && lives.last?.played == true }
        lives.last?.send(Self.still(3.5))
        model.phaseChanged(active: false, background: true)
        await waitUntil("stopped") { !model.isRunning }
        model.phaseChanged(active: true, background: false)
        await waitUntil("motion again") { lives.count == 2 && lives.last?.played == true }
        XCTAssertEqual(lives.last?.runs, [.motion])
        lives.last?.send(Self.still(0.6) + Self.doubleTap)
        XCTAssertEqual(opened.urls, [], "a fresh calm")
        lives.last?.send(Self.still(2) + Self.doubleTap)
        XCTAssertEqual(opened.urls, [Self.expected])
        opened.advance(LiveModel.leavingS)   // not because of the Shortcut
        model.phaseChanged(active: false, background: true)
        await waitUntil("stopped") { !model.isRunning }
    }

    // MARK: GEST-2: back from a Shortcut, the next gesture works again

    /// A Motion screen in front with a session streaming, the waits held by `sleeper`; a double tap has opened its Shortcut.
    private func gone(_ lives: Lives, _ opened: Opened, _ sleeper: TestSleeper) async -> LiveModel {
        let model = LiveModel(make: { lives.make() }, store: GestureStore(files: LiveMemoryFiles()), openURL: { opened.open($0) },
                              now: { opened.now }, sleep: { await sleeper.sleep($0) })
        model.setShortcut("Lights & Music", for: Gestures.doubleTap)
        model.setRunShortcuts(true)
        model.motionScreen(open: true)
        model.phaseChanged(active: true, background: false)
        await waitUntil("motion runs") { lives.last?.played == true }
        lives.last?.send(Self.still(1) + Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 1)
        opened.advance(0.5)
        leave(model)
        return model
    }
    private func leave(_ model: LiveModel) {
        model.phaseChanged(active: false, background: false)
        model.phaseChanged(active: false, background: true)
    }
    private func comeBack(_ model: LiveModel) {
        model.phaseChanged(active: false, background: false)
        model.phaseChanged(active: true, background: false)
    }

    /// Back in time: the same session, and the next gesture after the calm opens its Shortcut. Nothing opens
    /// while the app is not active, and a gesture straddling the return, or before the calm, opens nothing.
    func testBackFromAShortcutTheSameSessionRunsTheNextGesture() async {
        let lives = Lives(), opened = Opened(), sleeper = TestSleeper()
        let model = await gone(lives, opened, sleeper)
        await waitUntil("the wait") { sleeper.waiting == 1 }
        XCTAssertEqual(sleeper.asked, [LiveModel.awayMs])
        opened.advance(10)
        lives.last?.send(Self.still(2) + Self.doubleTap + Self.still(1))
        XCTAssertEqual(opened.urls.count, 1, "not in the background")
        model.phaseChanged(active: false, background: false)
        lives.last?.send(Self.still(2) + Self.doubleTap + Self.still(1) + [Self.spike])
        XCTAssertEqual(opened.urls.count, 1, "nor while inactive")
        model.phaseChanged(active: true, background: false)
        XCTAssertFalse(model.motionPage.ready)
        lives.last?.send([AcmSample](repeating: Self.rest, count: 9) + [Self.spike] + Self.still(0.6))
        XCTAssertEqual(opened.urls.count, 1, "a gesture straddling the return")
        lives.last?.send(Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 1, "before the calm")
        sleeper.wake()   // the wait of the time away does nothing now
        for _ in 0 ..< 2000 { await Task.yield() }
        XCTAssertEqual([lives.count, lives.last?.stops], [1, 0], "the same session goes on")
        lives.last?.send(Self.still(1))
        XCTAssertTrue(model.motionPage.ready)
        lives.last?.send(Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 2, "one gesture, one open")
        XCTAssertFalse(model.motionPage.ready, "the cooldown")
        model.stop()
        await waitUntil("stopped") { !model.isRunning }
    }

    /// A Shortcut that returns at once: nothing opens again without a new gesture, however long the hand is still.
    func testAShortcutThatReturnsAtOnceDoesNotLoop() async {
        let lives = Lives(), opened = Opened(), sleeper = TestSleeper()
        let model = await gone(lives, opened, sleeper)
        comeBack(model)
        opened.advance(10)
        lives.last?.send(Self.still(20))
        XCTAssertEqual(opened.urls.count, 1)
        model.stop()
        await waitUntil("stopped") { !model.isRunning }
    }

    /// Not back in time: the session is stopped; the return starts a new one, ready after its first calm.
    func testNotBackInTimeStopsTheSession() async {
        let lives = Lives(), opened = Opened(), sleeper = TestSleeper()
        let model = await gone(lives, opened, sleeper)
        await waitUntil("the wait") { sleeper.waiting == 1 }
        XCTAssertTrue(model.isRunning)
        sleeper.wake()
        await waitUntil("stopped") { !model.isRunning }
        XCTAssertEqual(lives.last?.stops, 1)
        XCTAssertEqual(lives.count, 1, "none starts in the background")
        opened.advance(20)
        comeBack(model)
        await waitUntil("motion again") { lives.count == 2 && lives.last?.played == true }
        lives.last?.send(Self.still(1) + Self.doubleTap)
        XCTAssertEqual(opened.urls.count, 2)
        leave(model)   // straight after an open again
        await waitUntil("another wait") { sleeper.waiting == 1 }
        sleeper.wake()
        await waitUntil("stopped") { !model.isRunning }
    }

    /// Any other way to the background stops motion at once: with no Shortcut opened, one opened a while ago, one already
    /// used up by a background and a return, or while a gesture is being taught or recorded. "Run it now" counts as a
    /// Shortcut.
    func testAnyOtherBackgroundStopsAtOnce() async {
        for path in ["none", "long ago", "used up", "teaching", "recording", "run it now"] {
            let lives = Lives(), opened = Opened(), sleeper = TestSleeper()
            let model = LiveModel(make: { lives.make() }, store: GestureStore(files: LiveMemoryFiles()), openURL: { opened.open($0) },
                                  now: { opened.now }, sleep: { await sleeper.sleep($0) })
            model.motionScreen(open: true)
            model.phaseChanged(active: true, background: false)
            await waitUntil("motion runs") { lives.last?.played == true }
            if path != "none" { model.runShortcut("Lights & Music") }
            switch path {
            case "long ago": opened.advance(LiveModel.leavingS)
            case "used up":
                leave(model)
                comeBack(model)
            case "teaching": model.teach("Knock")
            case "recording": model.record { _ in }
            default: break
            }
            XCTAssertEqual(lives.last?.stops, 0, path)
            leave(model)
            if path == "run it now" {
                await waitUntil("the wait") { sleeper.waiting == 1 }
                XCTAssertEqual(lives.last?.stops, 0, path)
                sleeper.wake()
            } else {
                XCTAssertEqual(lives.last?.stops, 1, path)
            }
            await waitUntil("\(path): stopped") { !model.isRunning }
        }
    }

    /// Any app or web page can open the return scheme: it brings the app up and changes nothing. A file is still a
    /// pairing bundle for the Server screen.
    func testAnIncomingURLOnOurSchemeChangesNothing() throws {
        let folder = NSTemporaryDirectory() + "ouraring-holding-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let holding = BundleHolding(directory: URL(fileURLWithPath: folder, isDirectory: true), backup: FakeBackupExclusion())
        let w = try UIAppScreensTests.World(holding: holding)
        let motion = w.screens.live.motionPage, logged = w.log.lines
        for text in ["crackedoura://", "crackedoura://run-shortcut?name=x", "crackedoura://start?motion=1",
                     "crackedoura:///private/var/mobile/x.ouraring", "https://example.com/x.ouraring"] {
            XCTAssertFalse(w.screens.open(try XCTUnwrap(URL(string: text))), text)
        }
        XCTAssertNil(w.screens.server.message)
        XCTAssertFalse(w.screens.server.bundleWaiting)
        XCTAssertFalse(w.screens.live.isRunning)
        XCTAssertEqual(w.screens.live.motionPage, motion)
        XCTAssertEqual(w.log.lines, logged)
        // The file a pairing bundle comes as still goes to the Server screen.
        let received = URL(fileURLWithPath: NSTemporaryDirectory() + "ouraring-received-" + UUID().uuidString.lowercased() + ".ouraring")
        try Data("{}".utf8).write(to: received)
        defer { try? FileManager.default.removeItem(at: received) }
        XCTAssertTrue(w.screens.open(received))
        XCTAssertTrue(w.screens.server.bundleWaiting)
    }
}
