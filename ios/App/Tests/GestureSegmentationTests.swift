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

    /// One second still at 0 degrees, a wave of ±40 degrees, three swings a half second, ending `end` degrees off, held
    /// `hold` seconds.
    private static func wave(endingOff end: Double, cycles: Double = 3, hold: Double = 5) -> [AcmSample] {
        turn(1) { _ in 0 } + turn(cycles / 2) { u in 40 * sin(2 * .pi * cycles * u) + end * u } + turn(hold) { _ in end }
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

    func testAMotionAtTheCapIsClassified() {
        var r = MotionRecognizer()
        let samples = Self.wave(endingOff: 0, cycles: 12)   // 6 s of waving: longer than the 200-sample cap
        let start = Int(Self.hz)
        var first: Int?
        for (i, sample) in samples.enumerated() {
            if case .detected(let d)? = r.add(sample), first == nil {
                XCTAssertEqual(d.name, Gestures.wave)
                first = i
            }
        }
        XCTAssertEqual(r.stats.capped, 1)
        XCTAssertLessThan(first ?? .max, start + MotionRecognizer.longest + 5, "the capped motion itself, not what follows it")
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
        XCTAssertEqual(line, "motion gestures: still median 1000 counts; motions 4 started, 4 ended, 0 capped; ended peak g p50 2.50 max 2.50; Wave 1, Flick 0, Double tap 3, taught 0")
        XCTAssertEqual(LogScrubber.scrub(line), line)
        let fixed = Self.lines()
        XCTAssertEqual(fixed.first, "motion gestures: still median none; motions 0 started, 0 ended, 0 capped; ended peak g none; Wave 0, Flick 0, Double tap 0, taught 0")
        XCTAssertEqual(fixed.last, "motion gestures: still median 1003 counts; motions 1234 started, 1200 ended, 34 capped; ended peak g p50 2.50 max 12.35; Wave 120, Flick 7, Double tap 45, taught 3")
        for line in fixed { XCTAssertEqual(LogScrubber.scrub(line), line) }
    }

    /// The gesture line of a session with nothing, and of one with every count large (OSLogTests reads these too).
    static func lines() -> [String] {
        var full = MotionRecognizer.Stats()
        (full.still, full.started, full.ended, full.capped) = ([1012, 998, 1003], 1234, 1200, 34)
        full.peaks = [0.149, 2.5, 12.345]
        full.detections = [Gestures.wave: 120, Gestures.flick: 7, Gestures.doubleTap: 45, "taught": 3]
        return [MotionRecognizer.Stats().line(), full.line()]
    }

    /// A double tap at 49 Hz, the ring held `degrees` turned: two spikes of 2.5 g on z, 10 samples apart, a second still
    /// after.
    private func liveTaps(at degrees: Double) -> [AcmSample] {
        let held = Self.pose(degrees), spike = AcmSample(x: held.x, y: 0, z: held.z + 2500)
        return [spike] + [AcmSample](repeating: held, count: 9) + [spike] + [AcmSample](repeating: held, count: Int(Self.hz))
    }
}
