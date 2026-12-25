// LIVE-1: the gesture recogniser on synthetic motions (Gestures.swift), the live screens' model (UI/LiveModel.swift) with
// a fake session, and the session's sync-log line through the scrubber.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

/// A FileStore in memory, for the taught gestures.
final class LiveMemoryFiles: FileStore, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: [UInt8]] = [:]
    var failWrites = false
    func read(_ path: String) throws -> [UInt8]? {
        struct Unreadable: Error {}
        if failReads { throw Unreadable() }
        return lock.withLock { files[path] }
    }
    func writeDurably(_ path: String, _ data: [UInt8]) throws {
        struct Refused: Error {}
        if failWrites { throw Refused() }
        lock.withLock { files[path] = data }
    }
    var failReads = false
    var failRenames = false
    func rename(_ from: String, _ to: String) throws {
        struct Refused: Error {}
        if failRenames { throw Refused() }
        lock.withLock {
            files[to] = files[from]
            files[from] = nil
        }
    }
    /// Runs just after a removal.
    var removed: (() -> Void)?
    func remove(_ path: String) throws {
        lock.withLock { files[path] = nil }
        removed?()
    }
    func list(_ directory: String) throws -> [String] {
        lock.withLock { files.keys.filter { $0.hasPrefix(directory + "/") }.map { String($0.dropFirst(directory.count + 1)) } }
    }
    var failSyncs = false
    private(set) var syncs: [String] = []
    func syncDirectory(_ directory: String) throws {
        struct Refused: Error {}
        if failSyncs { throw Refused() }
        lock.withLock { syncs.append(directory) }
    }
    func size(_ path: String) throws -> Int { lock.withLock { files[path]?.count ?? 0 } }
}

/// Values a callback collects from any task.
final class LiveCollected<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [T] = []
    var items: [T] { lock.withLock { _items } }
    func add(_ item: T) { lock.withLock { _items.append(item) } }
}

/// 50 Hz samples, gravity on z: a second still, the motion (acceleration in g added to gravity), a second still.
func liveSamples(seconds: Double, _ motion: (Double) -> Vec3) -> [AcmSample] {
    func sample(_ g: Vec3) -> AcmSample {
        AcmSample(x: Int16((g.x * 1000).rounded()), y: Int16((g.y * 1000).rounded()), z: Int16((g.z * 1000).rounded()))
    }
    let still = [AcmSample](repeating: sample(Vec3(0, 0, 1)), count: 50)
    let count = Int(seconds * 50)
    return still + (0 ..< count).map { sample(Vec3(0, 0, 1) + motion(Double($0) / Double(count))) } + still
}

/// One loop of a circle in x/y, `scale` g, starting and ending at rest.
func circle(_ scale: Double) -> (Double) -> Vec3 {
    { t in Vec3(sin(2 * .pi * t), cos(2 * .pi * t) - 1, 0) * scale }
}

final class GestureTests: XCTestCase {
    private func run(_ recognizer: inout MotionRecognizer, _ samples: [AcmSample]) -> [MotionRecognizer.Output] {
        samples.compactMap { recognizer.add($0) }
    }

    func testDTWRecognisesATaughtTemplateAndRejectsAnother() {
        var r = MotionRecognizer()
        r.teach("Circle")
        var outputs: [MotionRecognizer.Output] = []
        for (scale, seconds) in [(0.5, 0.9), (0.6, 1.0), (0.7, 1.1)] {
            outputs += run(&r, liveSamples(seconds: seconds, circle(scale)))
        }
        XCTAssertEqual(outputs.count, 3, "\(outputs)")
        XCTAssertEqual(outputs.prefix(2), [.recorded(1), .recorded(2)])
        guard case .taught(let template)? = outputs.last else { return XCTFail("\(outputs)") }
        XCTAssertEqual(template.name, "Circle")
        XCTAssertEqual(template.recordings.count, 3)
        XCTAssertNil(r.teaching)
        // The same shape, bigger and slower: recognised, with a confidence.
        let again = run(&r, liveSamples(seconds: 1.2, circle(0.8)))
        guard case .detected(let found)? = again.first else { return XCTFail("\(again)") }
        XCTAssertEqual(found.name, "Circle")
        XCTAssertGreaterThan(found.confidence ?? 0, 0.5)
        // Another shape: a line along z, and a circle drawn the other way round.
        for other in [{ (t: Double) in Vec3(0, 0, sin(2 * .pi * t) * 0.6) }, { t in Vec3(-sin(2 * .pi * t), cos(2 * .pi * t) - 1, 0) * 0.6 }] {
            let seen = run(&r, liveSamples(seconds: 1.0, other))
            XCTAssertFalse(seen.contains { if case .detected(let d) = $0 { return d.name == "Circle" } else { return false } }, "\(seen)")
        }
    }

    func testTheBuiltInGestures() {
        func taps(_ gapSamples: Int, count: Int, _ g: Double = 2.5) -> [AcmSample] {
            let spike = Vec3(0, 0, g)
            var motion = [Vec3](repeating: .zero, count: 2 * gapSamples)
            for k in 0 ..< count { motion[k * gapSamples] = spike }
            return liveSamples(seconds: Double(motion.count) / 50) { t in motion[min(Int((t * Double(motion.count)).rounded(.down)), motion.count - 1)] }
        }
        var r = MotionRecognizer()
        XCTAssertEqual(run(&r, taps(10, count: 2)), [.detected(GestureDetection(name: Gestures.doubleTap, confidence: nil))])
        XCTAssertEqual(run(&r, taps(10, count: 1, 7)), [.detected(GestureDetection(name: Gestures.flick, confidence: nil))])
        let wave = run(&r, liveSamples(seconds: 1.5) { t in Vec3(sin(2 * .pi * 3 * t) * 1.5, 0, 0) })
        XCTAssertEqual(wave, [.detected(GestureDetection(name: Gestures.wave, confidence: nil))])
        XCTAssertEqual(run(&r, liveSamples(seconds: 3) { _ in .zero }), [], "stillness is nothing")
    }

    func testTemplatesRoundTripThroughTheStore() throws {
        let files = LiveMemoryFiles()
        let store = GestureStore(files: files)
        XCTAssertEqual(store.load(), GestureStore.Loaded(templates: [], problem: nil, canSave: true))
        let template = Gestures.template(name: "Snap", recordings: [[Vec3(0, 0, 1), Vec3(0, 1, 1)], [Vec3(0, 0, 1), Vec3(0, 1.2, 1)]])
        try store.save([template])
        XCTAssertEqual(store.load().templates, [template])
        XCTAssertNotNil(try files.read("Gestures/templates.json"), "in the app's own storage")
    }
}

/// A live session that plays `events`, then ends with `end` at once or, with `waitsForStop`, when stopped.
/// A live session that ends only when the test releases it, whatever `stop` says: the stop's seconds of cleanup.
final class HeldLive: LiveStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var held: [CheckedContinuation<Void, Never>] = []
    private var released = 0
    private var runCount = 0, stopCount = 0
    var runs: Int { lock.withLock { runCount } }
    var stops: Int { lock.withLock { stopCount } }

    func run(_ kind: LiveKind, onEvent: @escaping @Sendable (LiveEvent) -> Void) async -> LiveSummary {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let now: Bool = lock.withLock {
                runCount += 1
                if released > 0 { released -= 1; return true }
                held.append(c)
                return false
            }
            if now { c.resume() }
        }
        return LiveSummary(kind: kind, end: .stopped)
    }

    func stop() { lock.withLock { stopCount += 1 } }

    /// Ends the held session, or the next one at once.
    func release() {
        let c: CheckedContinuation<Void, Never>? = lock.withLock {
            if held.isEmpty { released += 1; return nil }
            return held.removeFirst()
        }
        c?.resume()
    }
}

final class FakeLive: LiveStreaming, @unchecked Sendable {
    private let lock = NSLock()
    let events: [LiveEvent]
    let end: LiveEnd
    let waitsForStop: Bool
    private var stopped = false
    private var waiting: CheckedContinuation<Void, Never>?
    private(set) var runs: [LiveKind] = []
    private var playedAll = false
    /// True once `run` has handed over every event: the page shows them.
    var played: Bool { lock.withLock { playedAll } }
    private var onEvent: (@Sendable (LiveEvent) -> Void)?

    func push(_ event: LiveEvent) { lock.withLock { onEvent }?(event) }

    /// Two samples a frame, as the ring sends them, to the running session's model.
    func send(_ samples: [AcmSample]) {
        let push = lock.withLock { onEvent }
        for start in stride(from: 0, to: samples.count, by: 2) { push?(.motion(Array(samples[start ..< min(start + 2, samples.count)]))) }
    }
    var stops: Int { lock.withLock { stopCount } }
    private var stopCount = 0
    /// LIVE-4: whether the session's task was cancelled when it ended (a cancel reaching RingCore skips OFF and restore).
    var sawCancel: Bool { lock.withLock { cancelledInRun } }
    private var cancelledInRun = false

    init(events: [LiveEvent] = [], end: LiveEnd = .stopped, waitsForStop: Bool = false) {
        (self.events, self.end, self.waitsForStop) = (events, end, waitsForStop)
    }

    func run(_ kind: LiveKind, onEvent: @escaping @Sendable (LiveEvent) -> Void) async -> LiveSummary {
        lock.withLock {
            runs.append(kind)
            self.onEvent = onEvent
        }
        for event in events { onEvent(event) }
        lock.withLock { playedAll = true }
        if waitsForStop {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let now: Bool = lock.withLock {
                    if stopped { return true }
                    waiting = c
                    return false
                }
                if now { c.resume() }
            }
        }
        lock.withLock { cancelledInRun = Task.isCancelled }
        return LiveSummary(kind: kind, end: waitsForStop ? .stopped : end)
    }

    /// GEST-1: called as the stop is asked for, before the session ends.
    var onStop: (@Sendable () -> Void)? {
        get { lock.withLock { stopHook } }
        set { lock.withLock { stopHook = newValue } }
    }
    private var stopHook: (@Sendable () -> Void)?
    /// GEST-1: while true a stop is counted but the session goes on, as one whose OFF is still to be answered.
    var stopsSlowly: Bool {
        get { lock.withLock { slow } }
        set { lock.withLock { slow = newValue } }
    }
    private var slow = false

    func stop() {
        onStop?()
        let c: CheckedContinuation<Void, Never>? = lock.withLock {
            stopCount += 1
            if slow { return nil }
            stopped = true
            defer { waiting = nil }
            return waiting
        }
        c?.resume()
    }
}

final class LiveModelTests: XCTestCase {
    /// Audit 5ac69fe3, N5: the background task's expiry during a live session stops it, and OFF and the restore follow
    /// before the task ends.
    func testTheBackgroundTasksExpiryStopsTheLiveSession() async throws {
        final class Expiry: @unchecked Sendable {
            private let lock = NSLock()
            private var body: (@Sendable () -> Void)?
            func set(_ body: @escaping @Sendable () -> Void) { lock.withLock { self.body = body } }
            func fire() { lock.withLock { body }?() }
        }
        let expiry = Expiry(), order = CallList()
        let w = try UIAppScreensTests.World(runTime: { onExpiry in
            expiry.set(onExpiry)
            order.add("begin")
            return { order.add("end") }
        })
        try w.addRing("RINGB", peripheralId: BackgroundLinksTests.ringB)
        try w.services.state.update { $0.rings["RINGB"]!.nextAttemptMs = UIAppScreensTests.start + 3_600_000 }   // synced: no sync goes first
        let live = try XCTUnwrap(w.services.liveStream())
        let ended = LiveCollected<LiveSummary>()
        let run = Task { ended.add(await live.run(.motion) { _ in }) }
        await waitUntil("the live session connects") { w.driver.starts.count == 1 }
        w.driver.emit(.ready(peripheralId: BackgroundLinksTests.ringB))
        func answer(_ n: Int, _ values: [[UInt8]]) async -> [UInt8] {
            await waitUntil("write \(n)") { w.driver.writes.count >= n }
            w.driver.emit(.wrote(nil))
            for value in values { w.driver.emit(.value(value)) }
            let writes = w.driver.writes
            return writes.count >= n ? writes[n - 1].bytes : []   // no crash when the wait timed out
        }
        let nonce = await answer(1, [[0x2f, 0x10, 0x2c] + [UInt8](repeating: 7, count: 15)])
        XCTAssertEqual(nonce, [0x2f, 0x01, 0x2b])
        _ = await answer(2, [[0x2f, 0x02, 0x2e, 0x00]])
        let start = await answer(3, [[0x07, 0x01, 0x00]])
        XCTAssertEqual(start, [0x06, 0x07, 0x20, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00])
        XCTAssertEqual(order.all, ["begin"])
        expiry.fire()
        let off = await answer(4, [[0x07, 0x01, 0x00]])
        XCTAssertEqual(off, [0x06, 0x04, 0x00, 0x00, 0x00, 0x00], "the expiry's stop sends OFF")
        let restore = await answer(5, [[0x2f, 0x03, 0x23, 0x02, 0x00]])
        XCTAssertEqual(restore, [0x2f, 0x03, 0x22, 0x02, 0x01], "then the restore")
        await waitUntil("the live session ended") { !ended.items.isEmpty }
        guard let summary = ended.items.first else { return }   // failed above; `run` is left waiting, not awaited
        await run.value
        XCTAssertEqual(summary.end, .stopped)
        XCTAssertEqual([summary.offAcked, summary.restoreWritten], [true, true])
        XCTAssertEqual(order.all, ["begin", "end"], "the task ended after OFF and the restore")
        XCTAssertNil(try w.services.state.read().rings["RINGB"]?.liveCleanup)
    }

    /// Audit A, item 4: the app's live session runs inside a background task, begun before the connect and ended after
    /// the session (its OFF and restore included).
    func testTheLiveSessionRunsInsideABackgroundTask() async throws {
        let order = CallList()
        let w = try UIAppScreensTests.World(runTime: { _ in order.add("begin"); return { order.add("end") } })
        try w.addRing("RINGB", peripheralId: BackgroundLinksTests.ringB)
        try w.services.state.update { $0.rings["RINGB"]!.nextAttemptMs = UIAppScreensTests.start + 3_600_000 }   // synced: no sync goes first
        let live = try XCTUnwrap(w.services.liveStream())
        let run = Task { await live.run(.motion) { _ in } }
        await waitUntil("the live session connects") { w.driver.starts.count == 1 }
        XCTAssertEqual(order.all, ["begin"])
        w.driver.emit(.failed(.bluetoothUnavailable))
        let summary = await run.value
        XCTAssertEqual(summary.end, .connectFailed)
        XCTAssertEqual(order.all, ["begin", "end"])
    }

    private func beat(_ ms: Int, _ valid: Bool = true) -> LiveEvent { .beat(LiveBeat(ibiMs: ms, valid: valid)) }

    func testHeartRateIsSmoothedAndSaysWhenBeatsAreInvalid() async {
        let fake = FakeLive(events: [beat(800), beat(1000), beat(1300), beat(1000), beat(1000), beat(900, false)], waitsForStop: true)
        let model = LiveModel(make: { fake }, store: GestureStore(files: LiveMemoryFiles()))
        let run = Task { await model.start(.heartRate) }
        while !fake.played { await Task.yield() }
        let page = model.heartRate
        XCTAssertEqual(page.bpm, 60, "without the shortest and the longest of the five valid beats; an invalid one leaves it")
        XCTAssertEqual(page.pulses, 5)
        XCTAssertTrue(page.running)
        model.stop()
        await run.value
        XCTAssertNil(model.heartRate.bpm, "no reading stays on the page after the session (nor in the app switcher)")
        XCTAssertFalse(model.heartRate.running)
        XCTAssertEqual(model.heartRate.message, "Stopped.")
        let invalid = FakeLive(events: [beat(800)] + (0 ..< 5).map { _ in beat(900, false) }, end: .noBeats)
        let messages = LiveCollected<String?>()
        let watched = LiveModel(make: { invalid }, store: GestureStore(files: LiveMemoryFiles()))
        watched.onChange { messages.add(watched.heartRate.message) }
        await watched.start(.heartRate)
        XCTAssertEqual(messages.items, ["Hold still…", "Hold still…", "Hold still…", "Hold still…", "Hold still…", "Hold still…", "No reading",
                                  LiveModel.notAvailable])
        XCTAssertEqual(watched.heartRate.message, "Live heart rate isn't available from this ring.")
    }

    /// The shown rate after each of `intervals`, all valid.
    private func shownRates(_ intervals: [Int]) async -> [Int?] {
        let fake = FakeLive(waitsForStop: true)
        let model = LiveModel(make: { fake }, store: GestureStore(files: LiveMemoryFiles()))
        let run = Task { await model.start(.heartRate) }
        while !fake.played { await Task.yield() }
        var shown: [Int?] = []
        for ms in intervals {
            fake.push(beat(ms))
            shown.append(model.heartRate.bpm)
        }
        XCTAssertEqual(model.heartRate.pulses, intervals.count, "a pulse for every valid beat, shown rate or not")
        model.stop()
        await run.value
        return shown
    }

    /// LIVE-3: steady at rest whatever the breathing rate, not moved by one misread beat, and following a real change.
    func testTheShownRateIsSteadyAndFollowsAChange() async {
        for cycle in [4, 5, 6, 7, 8, 10, 12, 20] {
            var worst = 0
            for phase in 0 ..< 10 {
                let shown = await shownRates((0 ..< 80).map {
                    Int((900 + 100 * sin(2 * .pi * (Double($0) + Double(phase) / 10) / Double(cycle))).rounded())
                })
                XCTAssertEqual(shown.prefix(4), [nil, nil, nil, nil], "five valid beats first")
                XCTAssertFalse(shown.dropFirst(4).contains(nil))
                let settled = shown.dropFirst(15).compactMap { $0 }
                worst = max(worst, settled.max()! - settled.min()!)
            }
            print("LIVE-3 band at \(cycle) beats a breath: \(worst) bpm")
            XCTAssertLessThanOrEqual(worst, 6, "\(cycle) beats a breath")
        }

        let misread = await shownRates([Int](repeating: 1000, count: 20) + [500] + [Int](repeating: 1000, count: 20))
        XCTAssertTrue(misread.dropFirst(15).allSatisfy { $0.map { abs($0 - 60) <= 1 } ?? false }, "\(misread)")

        let step = await shownRates([Int](repeating: 1000, count: 20) + [Int](repeating: 750, count: 12))
        XCTAssertEqual(step[19], 60)
        XCTAssertEqual([step[28], step[29]], [75, 80], "15 beats, a third off each end: with the tenth")
        XCTAssertTrue(step[29...].allSatisfy { (78 ... 82).contains($0 ?? 0) }, "\(step)")
    }

    /// LIVE-3: misread beats all in one direction: a swing of 50 ms either way over 10 beats, one beat in ten (at random,
    /// ten fixed seeds) doubled and marked valid. The middle 90 % of the shown rates stay within 5 bpm.
    func testMisreadBeatsInOneDirectionLeaveTheRateSteady() async {
        var worst = 0
        for seed: UInt64 in 1 ... 10 {
            var x = seed
            let shown = await shownRates((0 ..< 600).map {
                x = x &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Int((900 + 50 * sin(2 * .pi * Double($0) / 10)).rounded()) * ((x >> 33) % 10 == 0 ? 2 : 1)
            })
            let sorted = shown.dropFirst(15).compactMap { $0 }.sorted()
            XCTAssertEqual(sorted.count, 585)
            worst = max(worst, sorted[sorted.count * 95 / 100] - sorted[sorted.count * 5 / 100])
        }
        print("LIVE-3 band with misread beats: \(worst) bpm")
        XCTAssertLessThanOrEqual(worst, 5)
    }

    /// LIVE-3: the number goes with the beat that leaves fewer than five valid ones among the last 15, valid or not.
    func testTheRateGoesOnceTooFewBeatsAreValid() async {
        let fake = FakeLive(events: (0 ..< 5).map { _ in beat(1000) }, waitsForStop: true)
        let model = LiveModel(make: { fake }, store: GestureStore(files: LiveMemoryFiles()))
        let run = Task { await model.start(.heartRate) }
        while !fake.played { await Task.yield() }
        for i in 1 ... 12 {
            fake.push(beat(1000, false))
            XCTAssertEqual(model.heartRate.bpm, i < 11 ? 60 : nil, "invalid beat \(i)")
            XCTAssertEqual(model.heartRate.message, i < 5 ? nil : "No reading", "invalid beat \(i)")
        }
        fake.push(beat(1000))
        XCTAssertNil(model.heartRate.bpm)
        XCTAssertEqual(model.heartRate.message, "Hold still…")
        fake.push(beat(1000, false))
        XCTAssertEqual(model.heartRate.message, "Hold still…", "an invalid beat with no number")
        model.stop()
        await run.value
    }

    /// LIVE-3: with a rate on screen, one invalid beat in five brings no text up beside it.
    func testAnInvalidBeatBesideAShownRateSaysNothing() async {
        let fake = FakeLive(waitsForStop: true)
        let model = LiveModel(make: { fake }, store: GestureStore(files: LiveMemoryFiles()))
        let run = Task { await model.start(.heartRate) }
        while !fake.played { await Task.yield() }
        for i in 0 ..< 50 {
            fake.push(beat(1000, i % 5 != 2))
            let page = model.heartRate
            XCTAssertEqual(page.bpm, i < 5 ? nil : 60, "beat \(i)")
            XCTAssertEqual(page.message, i < 5 ? "Hold still…" : nil, "beat \(i)")
        }
        for _ in 0 ..< 5 { fake.push(beat(1000, false)) }
        XCTAssertEqual(model.heartRate.message, "No reading")
        model.stop()
        await run.value
    }

    /// LIVE-4: the card is offered on heart rate pages only.
    func testTheLiveCardIsOfferedOnHeartRatePagesOnly() throws {
        let day = try XCTUnwrap(DashboardDay("2026-12-20"))
        func offered(_ id: String) throws -> Bool { LiveCardFace.offered(try XCTUnwrap(MetricRoute(id, end: day), id)) }
        for id in ["night.lowest_heart_rate", "night.average_heart_rate", "night.lowest_hr_raw"] { XCTAssertTrue(try offered(id), id) }
        for id in ["night.average_hrv", "sleep.score", "readiness.score", "own.readiness_score", "night.total_sleep", "activity.steps"] {
            XCTAssertFalse(try offered(id), id)
        }
    }

    /// LIVE-4: the card's words in each state, as the model leaves the page.
    func testTheLiveCardSaysWhatIsHappening() async {
        func face(_ events: [LiveEvent], end: LiveEnd = .stopped, waits: Bool = false, make: Bool = true) async -> (LiveCardFace, LiveCardFace) {
            let fake = FakeLive(events: events, end: end, waitsForStop: waits)
            let model = LiveModel(make: { make ? fake : nil }, store: GestureStore(files: LiveMemoryFiles()))
            let run = Task { await model.start(.heartRate) }
            if waits { while !fake.played { await Task.yield() } } else { await run.value }
            let during = LiveCardFace(model.heartRate)
            model.stop()
            await run.value
            return (during, LiveCardFace(model.heartRate))
        }
        let idle = LiveCardFace(LiveModel.HeartRatePage())
        XCTAssertEqual([idle.title, idle.bpm, idle.line], ["Live heart rate", nil, nil], "before any start: the title alone")
        XCTAssertNil(idle.button, "live starts by itself")

        let (starting, stopped) = await face([], waits: true)
        XCTAssertEqual(starting, expected("Live now", "–", "Hold still…", true))
        XCTAssertEqual(stopped, expected("Live heart rate", nil, "Stopped.", false))

        let (showing, _) = await face((0 ..< 5).map { _ in .beat(LiveBeat(ibiMs: 1000, valid: true)) }, waits: true)
        XCTAssertEqual(showing, expected("Live now", "60", nil, true))

        let (noReading, _) = await face((0 ..< 5).map { _ in .beat(LiveBeat(ibiMs: 1000, valid: false)) }, waits: true)
        XCTAssertEqual(noReading, expected("Live now", "–", "No reading", true))

        let (_, cantConnect) = await face([], end: .connectFailed)
        XCTAssertEqual(cantConnect, expected("Live heart rate", nil, "The ring could not be reached. Keep it near the phone.", false))
        let (_, busy) = await face([], end: .busy)
        XCTAssertEqual(busy, expected("Live heart rate", nil, "The ring is busy syncing.", false))
        let (_, sync) = await face([.beat(LiveBeat(ibiMs: 1000, valid: true))], end: .sync)
        XCTAssertEqual(sync, expected("Live heart rate", nil, "Stopped: a sync needed the ring.", false), "no number left once ended")
        let (_, noRing) = await face([], make: false)
        XCTAssertEqual(noRing, expected("Live heart rate", nil, "Pair a ring first.", false, tryAgain: true))
    }

    private func expected(_ title: String, _ bpm: String?, _ line: String?, _ running: Bool, tryAgain: Bool = false) -> LiveCardFace {
        var page = LiveModel.HeartRatePage()
        page.running = running
        page.message = line
        page.bpm = bpm.flatMap { Int($0) }
        page.canTryAgain = tryAgain
        let made = LiveCardFace(page)
        XCTAssertEqual(made.button, tryAgain ? "Try again" : nil)
        XCTAssertEqual([made.title, made.bpm ?? "nil"], [title, bpm ?? (running ? "–" : "nil")])
        return made
    }

    /// LIVE-4: the Ring tab's screen and a metric page's card both redraw: every observer is told.
    func testEveryObserverIsTold() async {
        let fake = FakeLive(waitsForStop: true)
        let model = LiveModel(make: { fake }, store: GestureStore(files: LiveMemoryFiles()))
        let first = LiveCollected<Int>(), second = LiveCollected<Int>()
        let cards = (NSObject(), NSObject())
        model.onChange(for: cards.0) { first.add(1) }
        model.onChange(for: cards.1) { second.add(1) }
        let run = Task { await model.start(.heartRate) }
        while !fake.played { await Task.yield() }
        fake.push(.beat(LiveBeat(ibiMs: 1000, valid: true)))
        model.stop()
        await run.value
        XCTAssertEqual(first.items.count, second.items.count)
        XCTAssertGreaterThanOrEqual(first.items.count, 3, "start, the beat, the end")
        withExtendedLifetime(cards) {}
    }

    /// LIVE-4 review F3: a card's observer goes with the card, so pages opened over the day leave nothing behind.
    func testAGoneCardIsNoLongerTold() async {
        let model = LiveModel(make: { nil }, store: GestureStore(files: LiveMemoryFiles()))
        let told = LiveCollected<String>()
        let kept = NSObject()
        var gone: NSObject? = NSObject()
        model.onChange(for: kept) { told.add("kept") }
        model.onChange(for: gone!) { told.add("gone") }
        model.onChange { told.add("motion") }
        gone = nil
        await model.start(.heartRate)   // no ring: "Pair a ring first." is told
        XCTAssertEqual(told.items.sorted(), ["kept", "motion"])
        withExtendedLifetime(kept) {}
    }

    /// LIVE-4 review F1: a caller's task that is cancelled (a view's task as it goes) does not reach the session (it
    /// would end without its OFF and restore); the session is stopped once, by the stop.
    func testACancelledCallerDoesNotCancelTheSession() async {
        let fake = FakeLive(waitsForStop: true)
        let model = LiveModel(make: { fake }, store: GestureStore(files: LiveMemoryFiles()))
        let card = Task { await model.start(.heartRate) }
        while !fake.played { await Task.yield() }
        card.cancel()
        model.stop()
        await card.value
        XCTAssertFalse(fake.sawCancel)
        XCTAssertEqual(fake.stops, 1)
    }

    /// LIVE-4 review F1: a caller already cancelled (the page left before the start ran) starts nothing.
    func testACancelledCallerStartsNothing() async {
        let fake = FakeLive()
        let model = LiveModel(make: { fake }, store: GestureStore(files: LiveMemoryFiles()))
        let card = Task {
            while !Task.isCancelled { await Task.yield() }
            await model.start(.heartRate)
        }
        card.cancel()
        await card.value
        XCTAssertEqual(fake.runs, [])
        XCTAssertFalse(model.isRunning)
    }

    /// LIVE-4 review F2: a start asked for while the last session is still stopping (its unsubscribe, OFF and restore
    /// take seconds) begins once that one has ended, instead of being refused.
    func testAStartWaitsForAStoppingSession() async {
        let ring = HeldLive()
        let model = LiveModel(make: { ring }, store: GestureStore(files: LiveMemoryFiles()))
        let first = Task { await model.start(.heartRate) }
        while ring.runs < 1 { await Task.yield() }
        model.stop()   // still stopping until released
        let second = Task { await model.start(.heartRate) }
        for _ in 0 ..< 1000 { await Task.yield() }
        XCTAssertEqual(ring.runs, 1, "not begun while the last one stops")
        ring.release()
        await first.value
        for _ in 0 ..< 10_000 where ring.runs < 2 { await Task.yield() }   // bounded: a refused start must fail, not hang
        XCTAssertEqual(ring.runs, 2, "begun once the last one ended")
        XCTAssertTrue(model.heartRate.running)
        model.stop()
        ring.release()
        await second.value
        XCTAssertEqual(ring.stops, 2)
    }

    /// LIVE-4 review N2: live is foreground only. A start that waited begins nothing once the app is in the background,
    /// and none is accepted there; back in front, Start works.
    func testNothingStartsInTheBackground() async {
        let ring = HeldLive()
        let model = LiveModel(make: { ring }, store: GestureStore(files: LiveMemoryFiles()))
        let first = Task { await model.start(.heartRate) }
        while ring.runs < 1 { await Task.yield() }
        model.stop()   // still stopping until released
        let waiting = Task { await model.start(.heartRate) }
        for _ in 0 ..< 1000 { await Task.yield() }
        model.phaseChanged(active: false, background: true)
        ring.release()
        await first.value
        for _ in 0 ..< 10_000 where ring.runs < 2 { await Task.yield() }
        XCTAssertEqual(ring.runs, 1, "the start that waited")
        XCTAssertFalse(model.isRunning)
        ring.release()   // were one begun, it ends here
        await waiting.value

        let before = ring.runs
        for _ in 0 ..< 3 { ring.release() }   // whatever begins from here on ends at once
        await model.start(.heartRate)
        await model.start(.motion)
        XCTAssertEqual(ring.runs, before, "none accepted in the background")

        model.phaseChanged(active: false, background: false)   // inactive, on the way back
        await model.start(.heartRate)
        XCTAssertEqual(ring.runs, before + 1, "back in front, Start works")
    }

    /// LIVE-4 review N1, for a start with no card (the Motion screen's): Start tapped while a heart rate session still
    /// stops, then the screen left (`stop()`). The start that waited begins nothing; a later Start works.
    func testAStopRefusesAStartThatWaits() async {
        let ring = HeldLive()
        let model = LiveModel(make: { ring }, store: GestureStore(files: LiveMemoryFiles()))
        let heart = Task { await model.start(.heartRate) }
        while ring.runs < 1 { await Task.yield() }
        model.stop()   // still stopping until released
        let begun = Counter()
        let tapped = Task {
            begun.add()
            await model.start(.motion)
        }
        while begun.value < 1 { await Task.yield() }   // asked for before the stop, however busy the machine
        for _ in 0 ..< 1000 { await Task.yield() }
        model.stop()   // the Motion screen left
        ring.release()
        await heart.value
        for _ in 0 ..< 10_000 where ring.runs < 2 { await Task.yield() }
        XCTAssertEqual(ring.runs, 1)
        XCTAssertFalse(model.isRunning)
        ring.release()   // were one begun, it ends here
        await tapped.value

        ring.release()   // the next one ends at once
        await model.start(.motion)
        XCTAssertEqual(ring.runs, 2, "a Start after the stop is accepted")
    }

    /// LIVE-4 review F2: a session that is not stopping still refuses a second start at once.
    func testAStartIsRefusedWhileASessionRuns() async {
        let ring = HeldLive()
        let model = LiveModel(make: { ring }, store: GestureStore(files: LiveMemoryFiles()))
        let first = Task { await model.start(.heartRate) }
        while ring.runs < 1 { await Task.yield() }
        await model.start(.heartRate)   // returns at once
        XCTAssertEqual(ring.runs, 1)
        model.stop()
        ring.release()
        await first.value
    }

    /// Beats that stop after valid ones (RingCore's `.beatsStopped`, 5 s after the last): the rate is hidden and the page
    /// says so while the session goes on; the next valid beat shows a rate of the new beats only.
    func testBeatsThatStopHideTheRate() async {
        let fake = FakeLive(events: [beat(1000), beat(1000), beat(1000), beat(1000), beat(1000), .beatsStopped], waitsForStop: true)
        let model = LiveModel(make: { fake }, store: GestureStore(files: LiveMemoryFiles()))
        let run = Task { await model.start(.heartRate) }
        while !fake.played { await Task.yield() }
        XCTAssertNil(model.heartRate.bpm)
        XCTAssertEqual(model.heartRate.message, "No reading")
        XCTAssertTrue(model.isRunning)
        for _ in 0 ..< 4 { fake.push(beat(500)) }
        XCTAssertNil(model.heartRate.bpm, "the old beats do not count towards the five")
        XCTAssertEqual(model.heartRate.message, "Hold still…")
        fake.push(beat(500))
        XCTAssertEqual(model.heartRate.bpm, 120)
        XCTAssertNil(model.heartRate.message)
        model.stop()
        await run.value
    }

    /// Foreground only: the app going to the background stops the session; so does the Stop button.
    func testBackgroundAndExitStopTheSession() async {
        for path in ["background", "exit"] {
            let fake = FakeLive(waitsForStop: true)
            let model = LiveModel(make: { fake }, store: GestureStore(files: LiveMemoryFiles()))
            model.motionScreen(open: true)   // LIVE-5: where motion's Stop is
            let run = Task { await model.start(.motion) }
            while !fake.played { await Task.yield() }
            XCTAssertTrue(model.isRunning)
            model.phaseChanged(active: true, background: false)
            model.phaseChanged(active: false, background: false)
            XCTAssertEqual(fake.stops, 0, "an active or inactive scene does not stop it")
            if path == "background" { model.phaseChanged(active: false, background: true) } else { model.stop() }
            await run.value
            XCTAssertEqual(fake.stops, 1, path)
            XCTAssertFalse(model.isRunning, path)
            XCTAssertEqual(model.motionPage.message, "Stopped.", path)
            XCTAssertEqual(model.motionPage.trace, [], "\(path): no trace stays on the page")
        }
    }

    func testOneSessionAtATimeAndNoRing() async {
        let none = LiveModel(make: { nil }, store: GestureStore(files: LiveMemoryFiles()))
        await none.start(.motion)
        XCTAssertEqual(none.motionPage.message, "Pair a ring first.")
        let fake = FakeLive(waitsForStop: true)
        let model = LiveModel(make: { fake }, store: GestureStore(files: LiveMemoryFiles()))
        let run = Task { await model.start(.heartRate) }
        while !fake.played { await Task.yield() }
        await model.start(.motion)   // returns at once: one runs
        XCTAssertEqual(fake.runs, [.heartRate])
        model.stop()
        await run.value
    }

    func testTeachingThroughTheModelSavesOnThePhoneAndDetects() async {
        let files = LiveMemoryFiles()
        var samples: [AcmSample] = []
        for scale in [0.5, 0.6, 0.7] { samples += liveSamples(seconds: 1, circle(scale)) }
        let teachRun = FakeLive(events: [.motion([])], waitsForStop: true)
        let haptics = LiveCollected<Int>()
        let model = LiveModel(make: { teachRun }, store: GestureStore(files: files), onDetect: { haptics.add(1) })
        XCTAssertEqual(model.motionPage.gestures.map(\.name), Gestures.builtIn)
        model.motionScreen(open: true)
        let run = Task { await model.start(.motion) }
        while !teachRun.played { await Task.yield() }
        model.teach("  Circle ")
        XCTAssertEqual(model.motionPage.teaching, "Do “Circle”, then hold still: 0 of 3. If the count stays, tap Cancel and start again.")
        // The fake's stream: feed the model as the session would.
        teachRun.send(samples)
        XCTAssertNil(model.motionPage.teaching)
        XCTAssertEqual(model.motionPage.gestures.map(\.name), Gestures.builtIn + ["Circle"])
        XCTAssertEqual(GestureStore(files: files).load().templates.map(\.name), ["Circle"], "saved on the phone")
        XCTAssertEqual(model.motionPage.trace.count, LiveModel.traceLength)
        teachRun.send(liveSamples(seconds: 1.1, circle(0.65)))
        XCTAssertEqual(model.motionPage.flash?.name, "Circle")
        XCTAssertEqual(model.motionPage.gestures.last?.seen, 1)
        XCTAssertNotNil(model.motionPage.gestures.last?.lastConfidence)
        XCTAssertEqual(haptics.items.count, 1)
        model.stop()
        await run.value
        // A new model (the next launch) has it; forgetting removes it from the phone.
        let next = LiveModel(make: { nil }, store: GestureStore(files: files))
        XCTAssertEqual(next.motionPage.gestures.map(\.name).last, "Circle")
        next.forget("Circle")
        XCTAssertEqual(GestureStore(files: files).load().templates, [])
    }

    /// GEST-5: a gesture taught as a built-in one takes its place, and the screen says so.
    func testAGestureTaughtAsABuiltInSaysSo() async {
        let fake = FakeLive(waitsForStop: true)
        let model = LiveModel(make: { fake }, store: GestureStore(files: LiveMemoryFiles()))
        let run = Task { await model.start(.motion) }
        while !fake.played { await Task.yield() }
        let hello = "“Hello” looks like a Wave, so it now counts in place of Wave. Forget it to undo that."
        for (name, size, says) in [("Circle", 0.6, nil), ("Hello", 1.5, hello), ("Sway", 0.6, nil), ("Hello", 1.5, hello)] {
            if name == "Hello" { model.forget(name) }   // a name in use is refused
            model.teach(name)
            for _ in 0 ..< 3 { fake.send(liveSamples(seconds: 1.7) { Vec3(size * sin(2 * .pi * 1.8 * $0), 0, 0) }) }
            XCTAssertNil(model.motionPage.teaching, name)
            XCTAssertEqual(model.motionPage.message, says)
        }
        model.forget("Circle")
        XCTAssertEqual(model.motionPage.message, hello, "another gesture's")
        model.forget("Hello")
        XCTAssertNil(model.motionPage.message)
        model.stop()
        await run.value
    }

    /// A name a gesture has, built-in or taught, in any case, is refused with a message, and nothing is taught.
    func testATakenNameIsRefused() async {
        let files = LiveMemoryFiles()
        try! GestureStore(files: files).save([Gestures.template(name: "Circle", recordings: [[Vec3(0, 0, 1), Vec3(0, 1, 1)]])])
        let model = LiveModel(make: { nil }, store: GestureStore(files: files))
        for name in ["wave", " FLICK ", "Double Tap", "circle"] {
            model.teach(name)
            XCTAssertNil(model.motionPage.teaching, name)
            XCTAssertEqual(model.motionPage.message, "A gesture is already called “\(name.trimmingCharacters(in: .whitespaces))”. Choose another name.")
        }
        model.teach("Square")
        XCTAssertEqual(model.motionPage.teaching, "Do “Square”, then hold still: 0 of 3. If the count stays, tap Cancel and start again.")
        XCTAssertEqual(Set(model.motionPage.gestures.map { $0.name.lowercased() }).count, model.motionPage.gestures.count, "ids unique")
    }

    /// A templates file that does not decode is moved aside before anything is saved, and the owner is told; one that
    /// cannot be read (or moved) blocks saving, so it is never overwritten.
    func testAnUnreadableStoreIsNeverOverwritten() async {
        let garbage = Array("not json".utf8)
        let files = LiveMemoryFiles()
        try! files.writeDurably("Gestures/templates.json", garbage)
        let model = LiveModel(make: { nil }, store: GestureStore(files: files))
        XCTAssertEqual(model.motionPage.message, "Your taught gestures could not be read. Their file is kept aside on this phone; teach them again.")
        XCTAssertEqual(try files.read("Gestures/templates.unreadable-1.json"), garbage)
        XCTAssertNil(try files.read("Gestures/templates.json"))
        XCTAssertEqual(files.syncs, ["Gestures"], "the move is synced")
        // Audit 5ac69fe3, N6: a second unreadable file goes to the next free name; the first is kept.
        let other = Array("also not json".utf8)
        try! files.writeDurably("Gestures/templates.json", other)
        _ = GestureStore(files: files).load()
        XCTAssertEqual(try files.read("Gestures/templates.unreadable-1.json"), garbage)
        XCTAssertEqual(try files.read("Gestures/templates.unreadable-2.json"), other)
        for failure in ["read", "rename", "sync"] {
            let blocked = LiveMemoryFiles()
            try! blocked.writeDurably("Gestures/templates.json", garbage)
            switch failure {
            case "read": blocked.failReads = true
            case "rename": blocked.failRenames = true
            default: blocked.failSyncs = true
            }
            let store = GestureStore(files: blocked)
            let loaded = store.load()
            XCTAssertFalse(loaded.canSave, failure)
            if failure == "sync" {   // moved, not known to be durable: nothing is saved in this run
                XCTAssertEqual(loaded.problem, "Your taught gestures could not be read. Their file was moved aside and kept; new ones are not saved until the app is opened again.")
                XCTAssertEqual(try blocked.read("Gestures/templates.unreadable-1.json"), garbage)
                continue
            }
            let model = LiveModel(make: { nil }, store: store)
            XCTAssertNotNil(model.motionPage.message, failure)
            blocked.failReads = false
            model.forget("anything")   // a save attempt
            XCTAssertEqual(try blocked.read("Gestures/templates.json"), garbage, "\(failure): not overwritten")
            XCTAssertEqual(model.motionPage.message, "The gesture is not saved on this phone: it lasts until the app is closed.")
        }
    }

    /// Both live screens are hidden unless the app is in front, as the dashboard's are; the app's phase reaches the
    /// tested `phaseChanged(active:background:)`.
    func testTheScreensAreHiddenInTheAppSwitcher() throws {
        let ui = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/UI")
        func source(_ name: String) throws -> String {
            guard let text = try? String(contentsOf: ui.appendingPathComponent(name), encoding: .utf8) else { throw XCTSkip("\(name) is not readable here") }
            return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let views = try source("LiveViews.swift")
        XCTAssertEqual(views.components(separatedBy: "@Environment(\\.scenePhase) private var scenePhase").count - 1, 3)
        XCTAssertTrue(views.contains("} .privacySensitive() .opacity(scenePhase == .active ? 1 : 0) .navigationTitle(\"Shortcut\")"), "the Shortcut sheet: its bar is not hidden, so it names no gesture")
        XCTAssertEqual(views.components(separatedBy: "edit.title").count - 1, 1, "in the hidden form only")
        XCTAssertEqual(views.components(separatedBy: ".padding(Theme.Space.page) .privacySensitive() .opacity(scenePhase == .active ? 1 : 0) }").count - 1, 1,
                       "Motion's whole content")
        // LIVE-4: the heart rate card hides itself, wherever it is drawn. LIVE-5: it starts and stops nothing as it comes
        // and goes. UI-FIX-1: it has no Stop, and one button only when the face says so.
        XCTAssertTrue(views.contains(".privacySensitive() .opacity(scenePhase == .active ? 1 : 0) } }"))
        XCTAssertTrue(views.contains("if let button = face.button { Button { model.resume(.heartRate) } label: { Text(verbatim: button) }"), "the card's")
        XCTAssertEqual(views.components(separatedBy: "Button(\"Stop\") { model.stop() }").count - 1, 1, "Motion's")
        XCTAssertEqual(views.components(separatedBy: "Button(\"Start\") { model.resume(.motion) }").count - 1, 1, "Motion's")
        XCTAssertFalse(views.contains("model.start("), "no view starts a session itself")
        // LIVE-5: the Motion screen takes the ring while it is open.
        XCTAssertTrue(views.contains(".onAppear { model.motionScreen(open: true) } .onDisappear { model.motionScreen(open: false) } } }"))
        // GEST-6: the "Live heart rate" screen says when it is open, and gestures ask the dashboard's lock.
        XCTAssertTrue(views.contains(".onAppear { model.heartRateScreen(open: true) } .onDisappear { model.heartRateScreen(open: false) } } }"))
        XCTAssertFalse(views.contains("and this screen open") || views.contains("every 2 minutes"))
        // LIVE-4 review: LiveModel runs the session in its own task, so no caller's cancel reaches RingCore
        // (testACancelledCallerDoesNotCancelTheSession), and a card's observer goes with it (testAGoneCardIsNoLongerTold).
        XCTAssertTrue(try source("LiveModel.swift").contains(
            "let run = Task { notify() if kind == .motion { lock.withLock { recorder }?(.began) } let summary = await made.run(kind) { [weak self] event in self?.handle(event) } finish(kind, summary) } runTask = run"))
        XCTAssertTrue(views.contains("_redraw = StateObject(wrappedValue: Redraw(owned: model.onChange(for:_:)))"))
        // Review F5: the Ring menu's screen shows the card only while the dashboard is unlocked, as the pages do.
        XCTAssertTrue(views.contains("VStack(alignment: .leading, spacing: Theme.Space.l) { if LiveCardFace.unlocked(dashboard.state) { LiveHeartRateCard(model: model) } else { Text(verbatim: LiveCardFace.lockedLine)"), "the Ring menu's screen")
        XCTAssertTrue(views.contains("_redraw = StateObject(wrappedValue: Redraw(dashboard.onChange))"), "it redraws as the lock changes")
        XCTAssertTrue(try source("OuraRingApp.swift").contains("case .liveHeartRate: LiveHeartRateView(model: screens.live, dashboard: dashboard)"))
        // LIVE-5: above the hero, never while the dashboard is locked (LiveCardFace.unlocked).
        XCTAssertTrue(try source("MetricView.swift").contains(
            "if LiveCardFace.offered(route), LiveCardFace.unlocked(dashboard.state) { LiveHeartRateCard(model: live) } DetailSection("), "above the hero")
        XCTAssertTrue(try source("OuraRingApp.swift").contains(
            "screens.live.phaseChanged(active: phase == .active, background: phase == .background)"))
        // LIVE-5: Today's line: hidden in the app switcher, shown only from LiveCardFace.today (unlocked, a rate flowing).
        let today = try source("TodayView.swift")
        XCTAssertTrue(today.contains("TodayLiveLine(live: live, state: screen.dashboard.state) if let page = face.page {"))
        XCTAssertTrue(today.contains("if let bpm = LiveCardFace.today(live.heartRate, state) {"))
        XCTAssertTrue(today.contains("Text(verbatim: \"Live now\")"))
        XCTAssertTrue(today.contains(".privacySensitive() .opacity(scenePhase == .active ? 1 : 0) } else if let note = LiveCardFace.todayNote(live.heartRate, state) {"))
        XCTAssertTrue(try source("OuraRingApp.swift").contains("go: { navigation.go($0) }, live: screens.live)"))
    }

    /// The session's line reaches the sync log as written: the scrubber keeps it whole, under "ble".
    func testTheEvidenceLinePassesTheScrubber() {
        var summary = LiveSummary(kind: .motion, end: .timeLimit)
        summary.durationMs = 120_000
        summary.rates = [50]
        summary.acmFrames = 2999
        summary.acmSamples = 5998
        summary.offAcked = true
        summary.restoreStatus = "00"
        var heart = LiveSummary(kind: .heartRate, end: .noBeats)
        heart.durationMs = 20_000
        heart.startStatus = "00"
        heart.beats = 23
        (heart.beatPairs, heart.jumps) = (17, 5)
        heart.offAcked = false
        heart.restoreStatus = "no reply"
        for line in [summary.line(), heart.line(), LiveSummary(kind: .motion, end: .busy).line()] {
            XCTAssertEqual(LogScrubber.scrub(line), line)
        }
        XCTAssertEqual(LogScrubber.category("ble"), "ble")
    }
}
