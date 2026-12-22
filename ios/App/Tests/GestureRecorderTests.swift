// GEST-1: "Record gestures" (UI/GestureRecorder.swift, GestureRecording.swift, LiveModel.record) on synthetic samples:
// consent, the paced steps, interruptions, the file, Send and Delete, and the whole way through the backend.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class GestureRecorderTests: XCTestCase {
    /// A time that moves on with the samples sent, 49 a second.
    private final class Time: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds: TimeInterval = 1000
        func advance(_ by: TimeInterval) { lock.withLock { seconds += by } }
        var now: TimeInterval { lock.withLock { seconds } }
    }

    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var got: [[UInt8]] = []
        private var says: String?
        var bodies: [[UInt8]] { lock.withLock { got } }
        var answer: String? {
            get { lock.withLock { says } }
            set { lock.withLock { says = newValue } }
        }
        func take(_ body: [UInt8]) -> String? {
            lock.withLock {
                got.append(body)
                return says
            }
        }
    }

    private final class World: @unchecked Sendable {
        let files: LiveMemoryFiles
        let lives = GestureShortcutTests.Lives(), opened = GestureShortcutTests.Opened(), log = RecordingLog()
        let time = Time(), server = Server(), cues = Counter(), screen = LiveCollected<Bool>()
        let live: LiveModel
        let recorder: GestureRecorder
        private var sent = 0

        init(files: LiveMemoryFiles = LiveMemoryFiles()) {
            self.files = files
            live = LiveModel(make: { [lives] in lives.make() }, store: GestureStore(files: files), log: log,
                             openURL: { [opened] in opened.open($0) }, now: { [opened] in opened.now })
            recorder = GestureRecorder(live: live, files: files, upload: { [server] in server.take($0) },
                                       onCue: { [cues] in cues.add() }, keepScreenOn: { [screen] in screen.add($0) }, log: log,
                                       now: { [time] in time.now })
        }

        /// The app in front with the Motion screen open and "Record gestures" over it, its session running.
        func open() async {
            live.phaseChanged(active: true, background: false)
            live.motionScreen(open: true)
            recorder.open()
            live.motionScreen(open: false)   // SwiftUI tells the covered screen that it disappeared
            await session()
        }

        /// Waits until a motion session streams that nothing has stopped.
        func session() async {
            await waitUntil("motion streams") { self.lives.last.map { $0.played && $0.stops == 0 && $0.runs == [.motion] } ?? false }
        }

        /// Record tapped, and the session for it running: the same one, or the next when the tap stopped it.
        func record() async {
            recorder.record()
            await session()
        }

        /// `count` samples, each different from the ones before, in frames of two.
        @discardableResult
        func stream(_ count: Int) -> [[Int16]] {
            var all: [[Int16]] = []
            for start in stride(from: 0, to: count, by: 2) {
                let frame = (start ..< min(start + 2, count)).map { _ -> AcmSample in
                    sent += 1
                    return AcmSample(x: Int16(sent % 30_000), y: Int16(-(sent % 7919)), z: 1000)
                }
                time.advance(Double(frame.count) / 49)
                lives.last?.push(.motion(frame))
                all += frame.map { [$0.x, $0.y, $0.z] }
            }
            return all
        }

        func stored() throws -> [GestureStep] { try GestureRecordingStore(files: files).load() }

        func end() async {
            recorder.close()
            live.phaseChanged(active: false, background: true)
            await waitUntil("stopped") { !self.live.isRunning }
        }
    }

    /// Nothing is kept before Record is tapped, nor after the step ended.
    func testNothingIsKeptBeforeRecord() async throws {
        let w = World()
        await w.open()
        w.stream(500)
        XCTAssertEqual(try w.files.list("Gestures"), [])
        await w.record()
        let first = w.stream(GestureLabel.wave.length)
        w.stream(500)
        let steps = try w.stored()
        XCTAssertEqual(steps.map(\.label), [.wave])
        XCTAssertEqual(steps.first?.samples, first, "from the tap to the step's end, and no other sample")
        XCTAssertEqual(w.recorder.page.current, .flick)
        XCTAssertEqual(w.recorder.page.phase, .ready)
        XCTAssertEqual(w.server.bodies.count, 0, "nothing is sent without a tap")
        await w.end()
    }

    /// Ten cues 4 s apart, on the screen and by the haptic, at the positions the step stores; none for a movement.
    func testTheCuesArePacedAndStored() async throws {
        let w = World()
        await w.open()
        await w.record()
        w.stream(147)
        XCTAssertEqual([w.cues.value, w.recorder.page.cue], [0, 0])
        w.stream(2)
        XCTAssertEqual([w.cues.value, w.recorder.page.cue], [1, 1])
        XCTAssertTrue(w.recorder.page.now)
        w.stream(50)
        XCTAssertFalse(w.recorder.page.now, "hold still again")
        w.stream(GestureLabel.wave.length - 199)
        XCTAssertEqual(w.cues.value, 10)
        let wave = try XCTUnwrap(try w.stored().first)
        XCTAssertEqual(wave.cues, (0 ..< 10).map { 147 + 196 * $0 })
        XCTAssertEqual(wave.rate, 49, accuracy: 0.2)
        w.recorder.select(.resting)
        await w.record()
        w.stream(GestureLabel.resting.length)
        XCTAssertEqual(try w.stored().last?.cues, [])
        XCTAssertEqual(try w.stored().last?.samples.count, 60 * 49)
        XCTAssertEqual(w.cues.value, 10)
        XCTAssertEqual(w.screen.items, [true, false, true, false], "auto-lock is off only while a step runs")
        await w.end()
    }

    func testSequenceGapsAreStoredByPosition() async throws {
        let w = World()
        await w.open()
        await w.record()
        w.lives.last?.push(.motionGap)   // before the step's first sample: not in it
        w.stream(100)
        w.lives.last?.push(.motionGap)
        w.lives.last?.push(.motionGap)
        w.stream(50)
        w.lives.last?.push(.motionGap)
        w.stream(GestureLabel.wave.length - 150)
        XCTAssertEqual(try w.stored().first?.gaps, [100, 150])
        await w.end()
    }

    /// The screen left, the app no longer in front, and each end of the link: the step under way is dropped and done
    /// again; the finished one stays, and only that one is sent.
    func testAnInterruptedStepIsRedoneAndNeverSent() async throws {
        let interruptions: [(String, (World) async -> Void)] = [
            ("a call", { $0.recorder.interrupt() }),
            ("the link", { w in
                w.lives.last?.stop()
                await waitUntil("dropped") { w.recorder.page.phase == .ready }
            }),
            ("the background", { w in
                w.live.phaseChanged(active: false, background: true)
                await waitUntil("dropped") { w.recorder.page.phase == .ready }
                w.live.phaseChanged(active: true, background: false)
            }),
            ("the screen left", { w in
                w.recorder.close()
                w.recorder.open()
            }),
        ]
        for (name, interrupt) in interruptions {
            let w = World()
            await w.open()
            await w.record()
            let wave = w.stream(GestureLabel.wave.length)
            await w.record()
            w.stream(GestureLabel.flick.length - 1)
            XCTAssertEqual(w.recorder.page.phase, .recording, name)
            await interrupt(w)
            XCTAssertEqual(w.recorder.page.phase, .ready, name)
            XCTAssertEqual(w.recorder.page.current, .flick, "\(name): the same step again")
            XCTAssertTrue(w.recorder.page.message?.contains(GestureRecorder.again) ?? false, name)
            await w.session()
            w.stream(200)   // what streams on does not complete it
            XCTAssertEqual(try w.stored().map(\.label), [.wave], name)
            await w.recorder.send()
            let sent = try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(w.server.bodies.first))) as? [String: Any]
            let steps = try XCTUnwrap(sent?["steps"] as? [[String: Any]])
            XCTAssertEqual(steps.compactMap { $0["label"] as? String }, ["wave"], name)
            XCTAssertEqual(steps.first?["samples"] as? [[Int]], wave.map { $0.map(Int.init) }, name)
            XCTAssertEqual(w.screen.items.last, false, name)
            await w.end()
        }
    }

    /// A step begins in the running session only with time for all of it; else in a fresh one, with none of the old
    /// one's samples.
    func testAStepNeverSpansARestart() async throws {
        let w = World()
        await w.open()
        await w.record()   // the session began before the screen knew of it: a fresh one
        let sessions = w.lives.count
        w.stream(GestureLabel.wave.length)
        await w.record()
        w.stream(GestureLabel.flick.length)
        XCTAssertEqual(w.lives.count, sessions, "two steps fit in one session")
        w.stream(GestureRecorder.sessionLength - GestureLabel.wave.length - GestureLabel.flick.length - GestureLabel.doubleTap.length)
        let old = try XCTUnwrap(w.lives.last)
        let phases = LiveCollected<GestureRecorder.Phase>()
        old.onStop = { [recorder = w.recorder] in   // a last sample, before its OFF
            old.push(.motion([AcmSample(x: 7777, y: 0, z: 0)]))
            phases.add(recorder.page.phase)
        }
        await w.record()
        XCTAssertEqual(phases.items, [.connecting], "the old session's samples begin nothing")
        let tap = w.stream(GestureLabel.doubleTap.length)
        XCTAssertEqual(try w.stored().last?.samples, tap)
        XCTAssertEqual(try w.stored().map(\.label), [.wave, .flick, .doubleTap])
        await w.end()
    }

    /// The screen left and opened again while the old session is still ending: motion comes next, not heart rate.
    func testOpenedAgainAtOnceItStillGetsMotion() async throws {
        let w = World()
        await w.open()
        let old = try XCTUnwrap(w.lives.last), before = w.lives.count
        old.stopsSlowly = true
        w.recorder.close()
        XCTAssertEqual(old.stops, 1)
        w.recorder.open()
        XCTAssertEqual(old.stops, 2, "stopped again: the heart rate start that waits for its end is void")
        old.stopsSlowly = false
        old.stop()
        await waitUntil("the next session") { w.lives.count > before && w.lives.last?.played == true }
        XCTAssertEqual(w.lives.last?.runs, [.motion])
        await w.end()
    }

    /// Record with no ring paired says so and is ready again, instead of connecting for ever.
    func testRecordWithoutARingSaysSo() async throws {
        let files = LiveMemoryFiles()
        let live = LiveModel(make: { nil }, store: GestureStore(files: files))
        let recorder = GestureRecorder(live: live, files: files, upload: { _ in nil })
        live.phaseChanged(active: true, background: false)
        recorder.open()
        recorder.record()
        await waitUntil("told") { recorder.page.phase == .ready }
        XCTAssertTrue(recorder.page.message?.hasPrefix("Pair a ring first.") ?? false, recorder.page.message ?? "none")
        recorder.close()
    }

    /// Where the phone goes, for each step: out of the ring hand wherever a cue buzzes, and in use on a walk.
    func testEachStepSaysWhereThePhoneGoes() throws {
        for label in GestureLabel.allCases {
            let place = label.phonePlace
            switch label {
            case .clap, .doubleClap: XCTAssertTrue(place.contains("lay the phone down") && place.contains("not on your lap"), place)
            case .doubleTap: XCTAssertTrue(place.contains("other hand, not on the table"), place)
            case .typing: XCTAssertTrue(place.contains("as you normally do"), place)
            case .walking: XCTAssertTrue(place.contains("other hand with the screen on. Don't lock it"), place)
            default: XCTAssertTrue(place.contains("out of your ring hand"), place)
            }
        }
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/UI/RecordGesturesView.swift")
        let view = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(view.contains("note(label.phonePlace)"), "in the step's card, in every phase")
        XCTAssertTrue(view.contains("note(Self.phone)"), "above the steps, before Record")
        XCTAssertTrue(view.contains("keep the phone out of your ring hand. Each step says where the phone goes."))
    }

    /// Any one step fits a session with the margin.
    func testEveryStepFitsASession() {
        for label in GestureLabel.allCases { XCTAssertLessThanOrEqual(label.length + GestureRecorder.margin, GestureRecorder.sessionLength) }
        XCTAssertEqual(GestureRecorder.sessionLength, 1_800 * 49)
        // The whole recording at its widest is within the server's 1 MiB.
        let widest = GestureLabel.allCases.map {
            GestureStep(label: $0, rate: 49.9, samples: Array(repeating: [.min, .min, .min], count: $0.length), gaps: Array(1 ..< $0.length / 10), cues: $0.cuePositions)
        }
        XCTAssertLessThan(try GestureRecordingStore.body(widest).count, 1_048_576)
    }

    /// Run Shortcuts on and Double tap mapped: the same movement opens the Shortcut on the Motion screen, and nothing
    /// while "Record gestures" is open, recording or not; nor is a gesture detected.
    func testNoShortcutRunsWhileRecording() async throws {
        let still = [AcmSample](repeating: AcmSample(x: 0, y: 0, z: 1000), count: 49), spike = [AcmSample(x: 0, y: 0, z: 3500)]
        let tap = still + still + still + still + spike + Array(still.prefix(9)) + spike + still + still
        let w = World()
        w.live.setShortcut("Lights", for: Gestures.doubleTap)
        w.live.setRunShortcuts(true)
        await w.open()
        w.lives.last?.send(tap)
        await w.record()
        w.lives.last?.send(tap)
        XCTAssertEqual(w.recorder.page.phase, .recording)
        XCTAssertEqual(w.opened.urls, [])
        XCTAssertEqual(w.live.motionPage.flashes, 0)
        w.live.motionScreen(open: true)
        w.recorder.close()
        await waitUntil("both again") { w.lives.last?.played == true && w.lives.last?.runs == [.both] }
        w.lives.last?.send(tap)
        XCTAssertEqual(w.opened.urls.count, 1, "back on the Motion screen it runs again")
        w.opened.advance(LiveModel.leavingS)
        await w.end()
    }

    func testStepsCanBeSkippedAndRedone() async throws {
        let w = World()
        await w.open()
        w.recorder.skip()
        XCTAssertEqual(w.recorder.page.rows.first?.state, .skipped)
        XCTAssertEqual(w.recorder.page.current, .flick)
        await w.record()
        w.stream(GestureLabel.flick.length)
        w.recorder.select(.flick)
        await w.record()
        w.stream(100)
        w.recorder.interrupt()
        XCTAssertEqual(try w.stored().map(\.samples.count), [GestureLabel.flick.length], "the earlier take stays until a new one is complete")
        await w.record()
        let again = w.stream(GestureLabel.flick.length)
        XCTAssertEqual(try w.stored().map(\.samples), [again], "replaced, not added")
        for label in GestureLabel.allCases.dropFirst(2) {
            XCTAssertEqual(w.recorder.page.current, label)
            w.recorder.skip()
        }
        XCTAssertNil(w.recorder.page.current, "the end")
        XCTAssertTrue(w.recorder.page.hasRecording)
        await w.end()
    }

    /// The phone's copy goes after the server's confirmation and not before: a failed send keeps it, for a retry with
    /// the same bytes, also after the app was closed.
    func testThePhonesCopyGoesOnlyAfterTheConfirmation() async throws {
        let w = World()
        await w.open()
        await w.record()
        w.stream(GestureLabel.wave.length)
        w.server.answer = "No answer from your server (timeout)."
        await w.recorder.send()
        XCTAssertEqual(try w.stored().count, 1)
        XCTAssertEqual(w.recorder.page.message, "No answer from your server (timeout). The recording is still on this phone.")
        await w.end()

        let next = World(files: w.files)
        await next.open()
        XCTAssertEqual(next.recorder.page.rows.first?.state, .done)
        await next.recorder.send()
        XCTAssertEqual(next.server.bodies, w.server.bodies, "the same bytes: the server keeps them once")
        XCTAssertEqual(try next.files.list("Gestures"), [])
        XCTAssertFalse(next.recorder.page.hasRecording)
        XCTAssertTrue(next.recorder.page.message?.hasPrefix("Sent.") ?? false)
        await next.recorder.send()
        XCTAssertEqual(next.server.bodies.count, 1, "nothing left to send")
        await next.end()
    }

    func testDeleteRemovesEveryTrace() async throws {
        let w = World()
        await w.open()
        await w.record()
        w.stream(GestureLabel.wave.length)
        try w.files.writeDurably(GestureRecordingStore.temporary, [1])   // of a save a crash cut off
        w.recorder.delete()
        XCTAssertEqual(try w.files.list("Gestures"), [])
        XCTAssertFalse(w.recorder.page.hasRecording)
        XCTAssertEqual(w.server.bodies.count, 0)
        await w.end()
    }

    /// A file that cannot be read now blocks recording, so nothing is written over it; one that does not decode goes.
    func testAnUnreadableFile() async throws {
        let files = LiveMemoryFiles()
        try files.writeDurably(GestureRecordingStore.path, Array("{not json".utf8))
        files.failReads = true
        let w = World(files: files)
        await w.open()
        w.recorder.record()
        XCTAssertEqual(w.recorder.page.phase, .ready)
        XCTAssertTrue(w.recorder.page.message?.contains("could not be read") ?? false)
        files.failReads = false
        w.recorder.open()
        XCTAssertEqual(try files.list("Gestures"), [])
        XCTAssertNil(w.recorder.page.message)
        files.failWrites = true
        await w.record()
        w.stream(GestureLabel.wave.length)
        XCTAssertTrue(w.recorder.page.message?.contains("not saved on this phone") ?? false)
        await w.end()
    }

    /// A stream far from the ring's rate (stalled, then all at once) is no measure of a gesture.
    func testAnUnevenStreamIsNotKept() async throws {
        let w = World()
        await w.open()
        await w.record()
        w.stream(1000)
        w.time.advance(120)
        w.stream(GestureLabel.wave.length - 1000)
        XCTAssertEqual(try w.stored(), [])
        XCTAssertEqual(w.recorder.page.current, .wave)
        XCTAssertTrue(w.recorder.page.message?.contains(GestureRecorder.again) ?? false)
        await w.end()
    }

    /// The log has counts and fixed words: no sample, no label.
    func testNoSampleOrLabelReachesTheLog() async throws {
        let w = World()
        await w.open()
        w.recorder.select(.doubleSnap)
        await w.record()
        w.stream(100)
        w.lives.last?.push(.motionGap)
        w.stream(GestureLabel.doubleSnap.length - 100)
        await w.recorder.send()
        await w.end()
        XCTAssertTrue(w.log.lines.contains("[ble] gestures: a step was recorded, 2107 samples, 1 gaps"), "\(w.log.lines)")
        let gestures = MotionRecognizer.Stats().line()   // names every built-in, whatever was recorded
        for line in w.log.lines where line != "[ble] " + gestures { XCTAssertFalse(line.lowercased().contains("snap"), line) }
    }

    /// Send through the app's own screens and services: the request, and what each answer says and does.
    func testTheRequestAndItsAnswers() async throws {
        let step = GestureStep(label: .walking, rate: 49, samples: [[1, 2, 3]], gaps: [], cues: [])
        let body = "{\"steps\":[{\"cues\":[],\"gaps\":[],\"label\":\"walking\",\"rate_hz\":49,\"samples\":[[1,2,3]]}],\"v\":1}"
        let answers: [(ScriptedTransport.Answer, String, String)] = [
            (plain(204), "Sent.", "sent, \(body.utf8.count) bytes"),
            (errorBody(401, "bad_token"), "Your server does not accept", "refused, status 401"),
            (errorBody(404, "not_found"), "Your server needs an update", "refused, status 404"),
            (errorBody(413, "too_large"), "Your server did not take the recording (413 too_large).", "refused, status 413"),
            (errorBody(429, "rate", retryAfter: "60"), "Your server takes no more", "refused, status 429"),
            (errorBody(429, "byte_budget", retryAfter: "60"), "Your server has taken all", "refused, status 429"),
            (errorBody(507, "disk_low"), "Your server could not store", "refused, status 507"),
            (plain(200), "Your server did not take the recording (200).", "refused, status 200"),
            (.failure(.refusedByThisApp), "No answer from your server", "no answer (tls, refused by this app)"),
        ]
        for (answer, text, line) in answers {
            let transport = ScriptedTransport()
            let app = try UIAppScreensTests.World(backend: FailingKeychain(), transport: transport)
            _ = try app.services.credentials.useServer()
            let store = GestureRecordingStore(files: app.files)
            try store.save([step])
            app.screens.recorder.open()
            transport.then(answer)
            await app.screens.recorder.send()
            let request = try XCTUnwrap(transport.requests.first)
            XCTAssertEqual(request.method + " " + request.url.path, "POST /api/ring/v1/gesture-recordings")
            XCTAssertEqual(String(decoding: request.body ?? [], as: UTF8.self), body)
            XCTAssertEqual(request.headers["Authorization"], "Bearer " + testTokenText)
            XCTAssertTrue(app.screens.recorder.page.message?.hasPrefix(text) ?? false, "\(app.screens.recorder.page.message ?? "")")
            XCTAssertEqual(app.log.lines.last, "[upload] gestures: " + line)
            XCTAssertEqual(try store.load(), line.hasPrefix("sent") ? [] : [step], text)
            app.screens.recorder.close()
        }
        let none = try UIAppScreensTests.World(backend: FailingKeychain())
        try GestureRecordingStore(files: none.files).save([step])
        none.screens.recorder.open()
        await none.screens.recorder.send()
        XCTAssertTrue(none.screens.recorder.page.message?.hasPrefix("Connect this phone") ?? false)
        none.screens.recorder.close()
    }

    /// RecordGesturesView is not compiled here: its wiring is read.
    func testTheScreenIsWired() throws {
        let ui = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/UI")
        func source(_ name: String) throws -> String {
            try String(contentsOf: ui.appendingPathComponent(name), encoding: .utf8).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let view = try source("RecordGesturesView.swift")
        for expected in [".onAppear { model.open() } .onDisappear { model.close() }",
                         ".onChange(of: scenePhase) { _, phase in if phase != .active { model.interrupt() } }",
                         "Nothing is recorded before you tap Record", "They go to your own server only, and are deleted there after the tuning."] {
            XCTAssertTrue(view.contains(expected), expected)
        }
        for call in ["model.record()", "model.send()", "model.delete()"] {
            XCTAssertEqual(view.components(separatedBy: call).count, 2, "\(call): one button")
        }
        XCTAssertTrue(try source("LiveViews.swift").contains("NavigationLink(\"Record gestures\", value: AppNavigation.RingPage.recordGestures)"))
        XCTAssertTrue(try source("OuraRingApp.swift").contains("case .recordGestures: RecordGesturesView(model: screens.recorder)"))
    }

    #if os(Linux) || os(macOS)
    /// The app's request to the backend's route, with a token of the backend's; then each refusal, and the owner's export.
    private static let recordingScript = """
    import json, os, sys
    data = os.environ["CRACKED_OURA_DATA_DIR"]
    from backend.src import database
    assert os.path.realpath(str(database.BASE_DIR)) == os.path.realpath(data), "not the scratch directory"
    database.init_db()
    from fastapi.testclient import TestClient
    from backend.src import cli
    from backend.src.api import ring_routes
    from backend.src.api.main import app
    from backend.src.ring import devices, role

    ring_routes._free_bytes = lambda: 100 * 1024 ** 3
    asked = json.loads(sys.stdin.read())
    role.write_role("live")
    cert = "%040x" % 7
    _, token = devices.create_device("phone", cert)
    client = TestClient(app)

    def post(body, **changes):
        headers = {**asked["headers"], "Authorization": "Bearer " + token, "X-Client-Fingerprint": cert, **changes}
        return client.post(asked["target"], content=body, headers=headers).status_code

    body = asked["body"].encode("ascii")
    out = {"unauthenticated": post(body, Authorization="Bearer nothing"),
           "malformed": post(body.replace(b'"wave"', b'"wavy"'), **{"Content-Length": str(len(body))}),
           "sent": [post(body), post(body)]}
    path = os.path.join(os.environ["HOME"], "recordings.json")
    out["export"] = cli.main(["ring", "export-gestures", path])
    out["mode"] = oct(os.stat(path).st_mode & 0o777)
    out["recordings"] = json.load(open(path))["recordings"]
    print(json.dumps(out))
    """

    /// Record, file, upload, server, export: the same samples, labels, gaps and cue positions come back.
    func testTheRecordingComesBackFromTheServersExport() async throws {
        guard let python = CrossCheck.python() else {
            throw XCTSkip("set RINGCORE_PYTHON to the backend's Python to run the cross-check")
        }
        let w = World()
        await w.open()
        var streamed: [GestureLabel: [[Int16]]] = [:]
        for label in [GestureLabel.wave, .doubleSnap, .walking] {
            w.recorder.select(label)
            await w.record()
            streamed[label] = w.stream(100)
            w.lives.last?.push(.motionGap)
            streamed[label]! += w.stream(label.length - 100)
        }
        let stored = try w.stored()
        await w.recorder.send()
        await w.end()
        let transport = ScriptedTransport([plain(204)])
        _ = await ServerClient(address: testAddress, token: testToken, transport: transport).sendGestureRecording(try XCTUnwrap(w.server.bodies.first))
        let request = try XCTUnwrap(transport.requests.first)
        let asked: [String: Any] = ["target": request.url.path, "headers": request.headers, "body": String(decoding: request.body ?? [], as: UTF8.self)]
        let answers = try ServerContractCrossCheckTests.backend(python, Self.recordingScript, input: Array(try JSONSerialization.data(withJSONObject: asked)))
        XCTAssertEqual(answers["unauthenticated"] as? Int, 401)
        XCTAssertEqual(answers["malformed"] as? Int, 400)
        XCTAssertEqual(answers["sent"] as? [Int], [204, 204])
        XCTAssertEqual(answers["export"] as? Int, 0)
        XCTAssertEqual(answers["mode"] as? String, "0o600")
        let recordings = try XCTUnwrap(answers["recordings"] as? [[String: Any]])
        XCTAssertEqual(recordings.count, 1, "a repeated send is kept once")
        let steps = try JSONDecoder().decode([GestureStep].self, from: try JSONSerialization.data(withJSONObject: try XCTUnwrap(recordings.first?["steps"])))
        XCTAssertEqual(steps, stored)
        XCTAssertEqual(steps.map(\.label), [.wave, .doubleSnap, .walking])
        for step in steps {
            XCTAssertEqual(step.samples, streamed[step.label])
            XCTAssertEqual(step.gaps, [100])
            XCTAssertEqual(step.cues, step.label.cuePositions)
        }
    }
    #endif
}
