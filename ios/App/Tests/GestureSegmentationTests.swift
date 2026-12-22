// GEST-0: the recogniser's motion segmentation (Gestures.swift, MotionRecognizer.add) on synthetic 49 Hz motions, and
// the Motion session's gesture line (MotionRecognizer.Stats, logged by UI/LiveModel.swift) through the scrubber.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class GestureSegmentationTests: XCTestCase {
    static let hz = 49.0

    /// The ring turned `degrees` about its y axis, gravity on z at 0, in counts.
    private static func pose(_ degrees: Double) -> AcmSample {
        let r = degrees * .pi / 180
        return AcmSample(x: Int16((sin(r) * 1000).rounded()), y: 0, z: Int16((cos(r) * 1000).rounded()))
    }

    /// `seconds` of the angle `angle(u)`, u from 0 to 1.
    private static func turn(_ seconds: Double, _ angle: (Double) -> Double) -> [AcmSample] {
        let n = Int(seconds * hz)
        return (0 ..< n).map { pose(angle(Double($0) / Double(n))) }
    }

    /// One second still at 0 degrees, a wave of ±1.5 g along x at 2 Hz, ending `end` degrees off, held `hold` seconds.
    private static func wave(endingOff end: Double, cycles: Double = 3, hold: Double = 5) -> [AcmSample] {
        let swing = turn(cycles / 2) { u in end * u }
        return turn(1) { _ in 0 } + swing.enumerated().map { i, s in
            AcmSample(x: s.x + Int16((1500 * sin(2 * .pi * cycles * Double(i) / Double(swing.count))).rounded()), y: 0, z: s.z)
        } + turn(hold) { _ in end }
    }

    /// `seconds` of a smooth sway of ±1.2 g along x: what a wave does, but for its length.
    private static func sway(_ seconds: Double, _ hz: Double) -> [AcmSample] {
        (0 ..< Int(seconds * Self.hz)).map { AcmSample(x: Int16((1200 * sin(2 * .pi * hz * Double($0) / Self.hz)).rounded()), y: 0, z: 1000) }
    }

    /// A slow tilt to 20 degrees over a second, then held.
    private static let tiltAndHold = turn(1) { _ in 0 } + turn(1) { u in 20 * (1 - cos(.pi * u)) / 2 } + turn(5) { _ in 20 }

    private func detections(_ samples: [AcmSample], _ r: inout MotionRecognizer) -> [String] {
        samples.compactMap { r.add($0) }.compactMap { if case .detected(let d) = $0 { d.name } else { nil } }
    }

    func testAWaveEndingOffItsStartPoseIsClassified() {
        for end in [0.0, 9, 10, 12, 20] {
            var r = MotionRecognizer()
            XCTAssertEqual(detections(Self.wave(endingOff: end), &r), [Gestures.wave], "ending \(end) degrees off")
            XCTAssertEqual([r.stats.started, r.stats.ended, r.stats.capped], [1, 1, 0], "\(end): it ended, not at the cap")
        }
    }

    func testASlowTiltAndHoldIsNoGestureAndBecomesTheRest() throws {
        var r = MotionRecognizer()
        let samples = Self.tiltAndHold
        let held = samples.count - Int(5 * Self.hz), followed = held + Int(3 * Self.hz)
        XCTAssertEqual(detections(Array(samples[..<followed]), &r), [])
        let rest = try XCTUnwrap(r.gravity), pose = Vec3(sin(20 * .pi / 180), 0, cos(20 * .pi / 180))
        let off = ((rest - pose) * (rest - pose)).sum().squareRoot()
        print("GEST-0 gravity 3 s into a held 20 degree tilt: \(off) g off the pose")
        XCTAssertLessThan(off, 0.03, "the gravity estimate follows a held new pose within ~3 s")
        XCTAssertEqual(detections(Array(samples[followed...]), &r), [])
        XCTAssertEqual(r.stats.capped, 0)
        XCTAssertEqual(r.stats.started, r.stats.ended, "every motion it started has ended")
    }

    /// Continuous activity runs into the 200-sample cap: no gesture, built-in or taught, however long it goes on.
    func testAMotionAtTheCapIsNoGesture() {
        var r = MotionRecognizer(templates: [Gestures.template(name: "Swing", recordings: (0 ..< 3).map { _ in
            Self.sway(4, 1).map { Vec3(Double($0.x), Double($0.y), Double($0.z)) / 1000 }
        })])
        let start = Int(Self.hz)
        let waving = Self.turn(1) { _ in 0 } + Self.turn(Double(MotionRecognizer.longest + 10) / Self.hz) { u in 40 * sin(2 * .pi * 12 * u) }
        var seen: [String] = []
        for (i, sample) in waving.enumerated() {
            if case .detected(let d)? = r.add(sample) { seen.append("\(d.name) at \(i)") }
            if i == start + MotionRecognizer.longest + 5 { XCTAssertEqual(r.stats.capped, 1) }
        }
        XCTAssertEqual(seen, [], "nothing at or before the cap")
        XCTAssertEqual(r.stats.capped, 1)
        XCTAssertEqual(r.stats.ended, 0)
        // ±1.2 g at 1 Hz, then still: its tail after the last cap is the same activity, however like a wave.
        let swinging = Self.turn(1) { _ in 0 } + Self.sway(19, 1) + Self.turn(2) { _ in 0 }
        XCTAssertEqual(detections(swinging, &r), [], "an arm swing")
        XCTAssertGreaterThan(r.stats.ended, 0, "it stopped")
    }

    /// Walking: 2 Hz along x at 0.35 and 1.2 g (swings as big as a wave's) for 20, 10 and 6 s, from every phase of a cycle, then 2 s still. No
    /// gesture: the capped motions give none, nor does the tail after the last cap that ends when the owner stops. The
    /// gravity estimate after a cap is the low-pass alone (a cap's quiet tail of 1-11 samples is no held pose). A real
    /// wave once the owner stood still is a Wave.
    func testWalkingIsNoGestureAndACapLeavesGravityTheLowPass() throws {
        for seconds in [20.0, 10, 6] {
            for amplitude in [0.35, 1.2] {
                for delay in 0 ..< 25 {
                    let what = "\(seconds) s at \(amplitude) g, delay \(delay)"
                    let n = Int(seconds * Self.hz)
                    let samples = [AcmSample](repeating: Self.pose(0), count: Int(Self.hz) + delay) + (0 ..< n).map { i in
                        AcmSample(x: Int16((amplitude * sin(2 * .pi * 2 * Double(i) / Self.hz) * 1000).rounded()), y: 0, z: 1000)
                    } + Self.turn(2) { _ in 0 }
                    var r = MotionRecognizer()
                    var lowPass: Vec3?
                    var caps = 0
                    for sample in samples {
                        let g = Vec3(Double(sample.x), Double(sample.y), Double(sample.z)) / 1000
                        let before = lowPass ?? g
                        lowPass = before + (g - before) * 0.02
                        if case .detected(let d)? = r.add(sample) { XCTFail("\(what): \(d.name)") }
                        if r.stats.capped > caps {
                            caps = r.stats.capped
                            let off = try XCTUnwrap(r.gravity) - XCTUnwrap(lowPass)
                            XCTAssertLessThan((off * off).sum().squareRoot(), 1e-9, "\(what), cap \(caps)")
                        }
                    }
                    XCTAssertEqual(caps, n / MotionRecognizer.longest, what)
                    XCTAssertEqual(r.stats.ended, 1, "\(what): the tail ended when the walking stopped")
                    XCTAssertEqual(detections(Self.wave(endingOff: 0), &r), [Gestures.wave], "\(what): a wave after standing still")
                }
            }
        }
    }

    /// A cap that ends with the hand still: the full quiet run after it clears the cap's rule, so the owner's next
    /// gesture counts (only the motion straight after a cap, with no quiet run between, is the same activity).
    func testAStillHandAfterACapLetsTheNextGestureCount() {
        func waving(_ n: Int) -> [AcmSample] {
            Self.turn(1) { _ in 0 } + (0 ..< n).map { Self.pose(40 * sin(2 * .pi * 1.5 * Double($0) / Self.hz)) } + Self.turn(2) { _ in 0 }
        }
        let cleanWave = Array(Self.wave(endingOff: 0).dropFirst(Int(Self.hz)))
        for n in [200, 201, 202] {
            var r = MotionRecognizer()
            XCTAssertEqual(detections(waving(n) + cleanWave, &r), [Gestures.wave], "\(n) samples")
            XCTAssertEqual(r.stats.capped, 1, "\(n) samples")
        }
        var r = MotionRecognizer()
        XCTAssertEqual(detections(waving(201) + liveTaps(at: 0), &r), [Gestures.doubleTap])
        XCTAssertEqual(r.stats.capped, 1)
    }

    /// Walks of 1.2 g at 2 Hz that fade out over their last second, of lengths that leave no tail after the last cap
    /// as well as ones that do; then 2 s still and a wave: the walk gives nothing, the wave one Wave.
    func testAFadingWalkThenAWaveIsOneWave() {
        for length in stride(from: 300, through: 700, by: 7) {
            let fade = Int(Self.hz)
            let walk = (0 ..< length).map { i in
                let amplitude = 1.2 * min(1, Double(length - i) / Double(fade))
                return AcmSample(x: Int16((amplitude * sin(2 * .pi * 2 * Double(i) / Self.hz) * 1000).rounded()), y: 0, z: 1000)
            }
            var r = MotionRecognizer()
            let walked = detections(Self.turn(1) { _ in 0 } + walk + Self.turn(2) { _ in 0 }, &r)
            XCTAssertEqual(walked, [], "a walk of \(length) samples")
            XCTAssertGreaterThan(r.stats.capped, 0, "\(length)")
            XCTAssertEqual(detections(Self.wave(endingOff: 0), &r), [Gestures.wave], "the wave after a walk of \(length) samples")
        }
    }

    /// The session's line, as LiveModel writes it at the end of a Motion session, passes the scrubber whole.
    func testTheGestureLineIsLoggedAndPassesTheScrubber() async {
        let samples = Self.wave(endingOff: 20) + Self.turn(1) { _ in 20 } + (0 ..< 3).flatMap { _ in liveTaps(at: 20) }
        let fake = FakeLive(waitsForStop: true)
        let log = RecordingLog()
        let model = LiveModel(make: { fake }, store: GestureStore(files: LiveMemoryFiles()), log: log)
        let run = Task { await model.start(.motion) }
        while !fake.played { await Task.yield() }
        fake.send(samples)
        model.stop()
        await run.value
        let logged = log.lines
        XCTAssertEqual(logged.count, 1, "\(logged)")
        let line = String(logged.first?.dropFirst("[ble] ".count) ?? "")
        print("GEST-0 line: \(line)")
        XCTAssertEqual(line, "motion gestures: still median 1000 counts; motions 4 started, 4 ended, 0 capped; ended peak g p50 2.50 max 2.50; Wave 1, Flick 0, Double tap 3, Twist 0, Double clap 0, Double snap 0, taught 0; actions run 0")
        XCTAssertEqual(LogScrubber.scrub(line), line)
        let fixed = Self.lines()
        XCTAssertEqual(fixed.first, "motion gestures: still median none; motions 0 started, 0 ended, 0 capped; ended peak g none; Wave 0, Flick 0, Double tap 0, Twist 0, Double clap 0, Double snap 0, taught 0; actions run 0")
        XCTAssertEqual(fixed.last, "motion gestures: still median 1003 counts; motions 1234 started, 1200 ended, 34 capped; ended peak g p50 2.50 max 12.35; Wave 120, Flick 7, Double tap 45, Twist 0, Double clap 0, Double snap 0, taught 3; actions run 2")
        for line in fixed { XCTAssertEqual(LogScrubber.scrub(line), line) }
    }

    /// The gesture line of a session with nothing, and of one with every count large (OSLogTests reads these too).
    static func lines() -> [String] {
        var full = MotionRecognizer.Stats()
        (full.still, full.started, full.ended, full.capped) = ([1012, 998, 1003], 1234, 1200, 34)
        full.peaks = [0.149, 2.5, 12.345]
        full.detections = [Gestures.wave: 120, Gestures.flick: 7, Gestures.doubleTap: 45, "taught": 3]
        full.actionsRun = 2
        return [MotionRecognizer.Stats().line(), full.line()]
    }

    /// Each Motion session starts with a new recognizer: a motion the last one stopped in does not carry over, so
    /// `ended` never exceeds `started`. A gesture being taught (Teach can be tapped before Start) is kept.
    func testEachSessionStartsClean() async {
        final class Fakes: @unchecked Sendable {
            private let lock = NSLock()
            private var all: [FakeLive] = []
            var count: Int { lock.withLock { all.count } }
            var last: FakeLive? { lock.withLock { all.last } }
            func make() -> FakeLive { lock.withLock { all.append(FakeLive(waitsForStop: true)); return all.last! } }
        }
        let fakes = Fakes(), log = RecordingLog()
        let model = LiveModel(make: { fakes.make() }, store: GestureStore(files: LiveMemoryFiles()), log: log)
        func session(_ samples: [AcmSample]) async {
            let made = fakes.count
            let run = Task { await model.start(.motion) }
            while fakes.count == made || !(fakes.last?.played ?? false) { await Task.yield() }   // this session's fake
            fakes.last?.send(samples)
            model.stop()
            await run.value
        }
        await session(Self.turn(1) { _ in 0 } + Self.turn(0.3) { u in 40 * u })   // stopped mid-motion, 40 degrees off
        await session(Self.turn(1) { _ in 0 } + liveTaps(at: 0) + Self.turn(0.8) { u in 60 * sin(2 * .pi * u) } + Self.turn(1) { _ in 0 })
        XCTAssertEqual(log.lines.last, "[ble] motion gestures: still median 1000 counts; motions 2 started, 2 ended, 0 capped; ended peak g p50 2.50 max 2.50; Wave 0, Flick 0, Double tap 1, Twist 0, Double clap 0, Double snap 0, taught 0; actions run 0")
        // Teaching asked for before Start records in the session.
        model.teach("Circle")
        let circles = (0 ..< 3).flatMap { _ in liveSamples(seconds: 1, circle(0.6)) }
        await session(circles)
        XCTAssertEqual(model.motionPage.gestures.map(\.name).last, "Circle")
        XCTAssertNil(model.motionPage.teaching)
    }

    /// A double tap at 49 Hz, the ring held `degrees` turned: two spikes of 2.5 g on z, 10 samples apart, a second still
    /// after.
    private func liveTaps(at degrees: Double) -> [AcmSample] {
        let held = Self.pose(degrees), spike = AcmSample(x: held.x, y: 0, z: held.z + 2500)
        return [spike] + [AcmSample](repeating: held, count: 9) + [spike] + [AcmSample](repeating: held, count: Int(Self.hz))
    }
}
