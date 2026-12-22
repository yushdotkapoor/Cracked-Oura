// GEST-2: each rule of the built-in gestures (Gestures.builtInGesture), and typing-like and walking-like movement that must
// give nothing, on hand-made 49 Hz motions.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class GestureRuleTests: XCTestCase {
    private static let hz = 49.0

    private static func still(_ count: Int) -> [Vec3] { [Vec3](repeating: Vec3(0, 0, 1), count: count) }
    /// Knocks of `g`, each one sample long, at these samples of `count`.
    private static func knocks(_ g: Double, at: [Int], of count: Int) -> [Vec3] {
        var out = still(count)
        for i in at { out[i].z += g }
        return out
    }
    /// A swing along x: `g` times `shape(u)`, u from 0 to 1 over `seconds`.
    private static func swing(_ seconds: Double, _ g: Double, _ shape: (Double) -> Double) -> [Vec3] {
        let n = Int(seconds * hz)
        return (0 ..< n).map { Vec3(g * shape(Double($0) / Double(n)), 0, 1) }
    }

    /// What a second still, the motion and a second still give.
    private func seen(_ motion: [Vec3], _ r: MotionRecognizer = MotionRecognizer()) -> [String] {
        var r = r
        return (Self.still(49) + motion + Self.still(49)).compactMap { g in
            let counts = AcmSample(x: Int16((g.x * 1000).rounded()), y: Int16((g.y * 1000).rounded()), z: Int16((g.z * 1000).rounded()))
            if case .detected(let d)? = r.add(counts) { return d.name } else { return nil }
        }
    }

    func testAFlickIsOneHardKnock() {
        XCTAssertEqual(seen(Self.knocks(7, at: [5], of: 20)), [Gestures.flick])
        XCTAssertEqual(seen(Self.knocks(5, at: [5], of: 20)), [], "a tap on a desk or a key")
        var clap = Self.knocks(7, at: [12], of: 30)
        for i in 6 ..< 9 { clap[i].x += [0.8, 2, 0.8][i - 6] }   // the hand swings in first
        XCTAssertEqual(seen(clap), [], "a clap")
    }

    func testADoubleTapIsTwoKnocksApart() {
        for gap in [9, 11, 12] { XCTAssertEqual(seen(Self.knocks(2.5, at: [5, 5 + gap], of: 40)), [Gestures.doubleTap], "\(gap) samples") }
        XCTAssertEqual(seen(Self.knocks(2.5, at: [5, 9], of: 40)), [], "80 ms apart is one knock ringing")
        XCTAssertEqual(seen(Self.knocks(2.5, at: [5, 45], of: 80)), [], "0.8 s apart")
        XCTAssertEqual(seen(Self.knocks(2.5, at: [5, 15, 25], of: 50)), [], "three")
        XCTAssertEqual(seen(Self.knocks(1.2, at: [5, 15], of: 40)), [], "soft")
    }

    /// Two knocks with the same steps, told apart by how much moves around and between them.
    func testADoubleClapAndADoubleSnapShakeMoreThanADoubleTap() {
        func shaken(_ g: Double, _ gap: Int) -> [Vec3] {
            var out = Self.knocks(7, at: [8, 8 + gap], of: 40)
            for i in 11 ..< 8 + gap - 1 { out[i].x += i % 2 == 0 ? g : -g }
            return out
        }
        XCTAssertEqual(seen(shaken(0, 11)), [Gestures.doubleTap])
        XCTAssertEqual(seen(shaken(0.6, 11)), [Gestures.doubleClap])
        XCTAssertEqual(seen(shaken(1.2, 16)), [Gestures.doubleSnap])
    }

    /// `n` swings of `g`, over and back, in 0.8 s; the hand then stays where it got to.
    private static func turns(_ n: Double, _ g: Double) -> [Vec3] {
        let turned = swing(0.8, g) { (1 - cos(n * .pi * $0)) / 2 }
        return turned + [Vec3](repeating: turned.last!, count: 30)
    }

    func testATwistIsOverAndBack() {
        XCTAssertEqual(seen(Self.turns(2, 2.2)), [Gestures.twist])
        XCTAssertEqual(seen(Self.turns(3, 1.8)), [Gestures.twist], "a small swing too many")
        XCTAssertEqual(seen(Self.turns(2, 1.3)), [], "small")
        XCTAssertEqual(seen(Self.turns(1, 2.2)), [], "over only")
    }

    /// A wave that is over within 1.1 s is nothing, not a twist; one that lasts longer is a wave.
    func testABriskWaveIsNoTwist() {
        XCTAssertEqual(seen(Self.turns(3, 2.2)), [], "three full swings")
        XCTAssertEqual(seen(Self.turns(4, 1.8)), [], "four small ones")
        for (hz, cycles, wave) in [(2.5, 2.0, false), (2.5, 2.5, false), (2.5, 3, true), (1.8, 2, false), (1.8, 2.5, true), (3.5, 3.5, false)] {
            let motion = Self.swing(cycles / hz, 1.5) { sin(2 * .pi * cycles * $0) }
            XCTAssertEqual(seen(motion), wave ? [Gestures.wave] : [], "\(cycles) cycles at \(hz) Hz")
        }
    }

    /// Two hard knocks too far apart in one motion (the hand moves on between them): no double and no Flick.
    func testTwoKnocksTooFarApartInOneMotionAreNothing() {
        for g in [2.5, 7] {
            var motion = Self.knocks(g, at: [5, 35], of: 60)
            for i in 6 ..< 35 { motion[i].x += i % 8 < 4 ? 0.2 : -0.2 }
            XCTAssertEqual(seen(motion), [], "\(g) g")
        }
    }

    /// A knock is a jump from one sample to the next, whatever its shape: one spread over a few samples counts, one on the
    /// motion's first sample that dies away slowly too; a quick wave has none.
    func testAKnockIsAJump() {
        func add(_ shape: [Double], at: [Int], of count: Int) -> [Vec3] {
            var out = Self.still(count)
            for i in at { for (k, g) in shape.enumerated() { out[i + k].z += g } }
            return out
        }
        XCTAssertEqual(seen(add([2.2, 2.9, 0.7], at: [5, 16], of: 40)), [Gestures.doubleTap])
        XCTAssertEqual(seen(add([7, 5.6, 4.3, 3, 1.7, 0.4], at: [0], of: 20)), [Gestures.flick])
        XCTAssertEqual(seen(Self.swing(1.4, 1.5) { sin(2 * .pi * 6.5 * 1.4 * $0) }), [Gestures.wave])
    }

    /// A gesture taught under a name that is now a built-in's: only the taught one goes by it.
    func testATaughtGestureKeepsItsNameFromABuiltIn() throws {
        let circle = Self.swing(1, 1) { sin(2 * .pi * $0) }
        let taught = Gestures.template(name: Gestures.flick, recordings: [circle, circle, circle])
        XCTAssertEqual(seen(Self.knocks(7, at: [5], of: 20), MotionRecognizer(templates: [taught])), [])
        XCTAssertEqual(seen(circle, MotionRecognizer(templates: [taught])), [Gestures.flick])
        let store = GestureStore(files: LiveMemoryFiles())
        try store.save([taught])
        let rows = LiveModel(make: { nil }, store: store).motionPage.gestures.filter { $0.name == Gestures.flick }
        XCTAssertEqual(rows.map(\.builtIn), [false], "one row")
    }

    func testAWaveIsThreeBigSwings() {
        for cycles in [2.5, 3, 4] {
            XCTAssertEqual(seen(Self.swing(cycles / 1.8, 1.5) { sin(2 * .pi * cycles * $0) }), [Gestures.wave], "\(cycles) cycles")
        }
        XCTAssertEqual(seen(Self.swing(1.6, 0.6) { sin(2 * .pi * 3 * $0) }), [], "small")
        XCTAssertEqual(seen(Self.swing(0.4, 2.4) { (1 - cos(.pi * $0)) / 2 } + [Vec3](repeating: Vec3(2.4, 0, 1), count: 30)), [], "one way")
    }

    /// A hand that drifts a little off the rest and stays put is in no motion: the calm goes on, and no peak is logged.
    func testAHandThatStaysPutOffTheEstimateIsCalm() {
        var r = MotionRecognizer()
        for i in 0 ..< 120 {
            _ = r.add(AcmSample(x: i < 60 ? 0 : 160, y: 0, z: 1000))
            XCTAssertFalse(r.moving, "\(i)")
        }
        XCTAssertEqual([r.stats.started, r.stats.ended], [1, 1])
        XCTAssertEqual(r.stats.peaks, [])
    }

    /// The hand ends in another pose: the motion ends 240 ms after it stops, not when the gravity estimate gets there.
    func testAGestureEndsWhenTheHandStopsInAnyPose() {
        let turned = Vec3(0.8, 0, 0.6)
        var r = MotionRecognizer(), at: Int?
        let samples = Self.still(49) + Self.knocks(7, at: [0], of: 2) + [Vec3](repeating: turned, count: 60)
        for (i, g) in samples.enumerated() {
            if case .detected(let d)? = r.add(AcmSample(x: Int16(g.x * 1000), y: 0, z: Int16(g.z * 1000))) {
                XCTAssertEqual(d.name, Gestures.flick)
                at = i
            }
        }
        XCTAssertEqual(at, 51 + MotionRecognizer.quietSamples)
        XCTAssertFalse(r.moving, "the new pose is the rest")
    }

    /// Keys struck at uneven gaps in bursts with short rests: up to 1.4 g, and one hard 3 g strike in every fourth burst.
    func testTypingIsNoGesture() {
        var typed: [Vec3] = []
        for burst in 0 ..< 40 {
            let strikes = 3 + burst % 7
            for k in 0 ..< strikes {
                let g = burst % 4 == 0 && k == 1 ? 3 : 0.2 + 0.3 * Double((burst + 3 * k) % 5)
                typed += Self.knocks(g, at: [0], of: 5 + (burst * k) % 6)
            }
            typed += Self.still(8 + burst % 30)
        }
        XCTAssertEqual(seen(typed), [])
    }

    /// Steps at 2 Hz: an arm swing of 0.5 g with a 1 g heel strike on every step, stopping at any point.
    func testWalkingIsNoGesture() {
        for length in stride(from: 40, through: 700, by: 11) {
            let walk = (0 ..< length).map { i in
                Vec3(0.5 * sin(2 * .pi * Double(i) / Self.hz), 0.2 * cos(4 * .pi * Double(i) / Self.hz), 1 + (i % 24 == 0 ? 1 : 0))
            }
            XCTAssertEqual(seen(walk), [], "\(length) samples")
        }
    }

    /// What the trigger lets through of these samples.
    private func fired(_ samples: [Vec3]) -> [String] {
        var r = MotionRecognizer(), t = GestureTrigger()
        return samples.compactMap { g in
            var found: String?
            if case .detected(let d)? = r.add(AcmSample(x: Int16(g.x * 1000), y: 0, z: Int16(g.z * 1000))) { found = d.name }
            return t.step(moving: r.moving, detected: found)
        }
    }

    /// B5: the calm before and after, to the sample.
    func testTheCalmBeforeAndAfter() {
        for (before, after, runs) in [(35, 15, true), (34, 15, false), (35, 14, false)] {
            var t = GestureTrigger(), found: [String] = []
            for moving in [Bool](repeating: false, count: before) + [true] { XCTAssertNil(t.step(moving: moving, detected: nil)) }
            for i in 0 ..< after { t.step(moving: false, detected: i == 0 ? Gestures.flick : nil).map { found.append($0) } }
            XCTAssertNil(t.step(moving: true, detected: nil))
            XCTAssertEqual(found, runs ? [Gestures.flick] : [], "\(before) before, \(after) after")
        }
    }

    /// B5: two hard knocks never run a Flick up to 0.53 s apart, a slow double; further apart they are two Flicks.
    func testASlowDoubleRunsNoFlick() {
        for gap in 9 ... 26 {
            XCTAssertFalse(fired(Self.knocks(7, at: [100, 100 + gap], of: 250)).contains(Gestures.flick), "\(gap) samples")
        }
        XCTAssertEqual(fired(Self.knocks(7, at: [100, 160], of: 300)), [Gestures.flick, Gestures.flick], "1.2 s")
    }

    /// A gesture taught before GEST-2, as saved: its recordings ended in some of the held pose. It still matches.
    func testATaughtGestureSavedWithAStillTailStillMatches() throws {
        let nod = Self.swing(0.8, 1) { sin(2 * .pi * $0) }
        let old = Gestures.template(name: "Nod", recordings: [4, 8, 12].map { nod + Self.still($0) })
        let saved = try JSONDecoder().decode([GestureTemplate].self, from: JSONEncoder().encode([old]))
        XCTAssertEqual(seen(nod, MotionRecognizer(templates: saved)), ["Nod"])
    }

    // MARK: GEST-5: a taught gesture takes no built-in one that it was not taught as

    /// A clap as taught: the hand swings in, one hard knock. No built-in gesture.
    private static func clap(_ g: Double) -> [Vec3] {
        var out = knocks(g, at: [12], of: 30)
        for i in 6 ..< 9 { out[i].x += [0.8, 2, 0.8][i - 6] }
        return out
    }
    private static let wave = swing(1.7, 1.5) { sin(6 * .pi * $0) }
    private static let builtIns: [(String, [Vec3])] = [
        (Gestures.wave, wave), (Gestures.flick, knocks(7, at: [5], of: 20)), (Gestures.twist, turns(2, 2.2)),
        (Gestures.doubleTap, knocks(2.5, at: [5, 16], of: 40)),
    ]
    /// Taught as the app does: each motion, then a second still.
    private func taught(_ motions: [[Vec3]]) -> (template: GestureTemplate?, counts: [Int]) {
        var r = MotionRecognizer(), counts: [Int] = []
        r.teach("Mine")
        for g in Self.still(49) + motions.flatMap({ $0 + Self.still(49) }) {
            switch r.add(AcmSample(x: Int16((g.x * 1000).rounded()), y: Int16((g.y * 1000).rounded()), z: Int16((g.z * 1000).rounded()))) {
            case .recorded(let n)?: counts.append(n)
            case .taught(let t)?: return (t, counts)
            default: break
            }
        }
        return (nil, counts)
    }

    func testATaughtGestureTakesNoBuiltIn() throws {
        var mine = try XCTUnwrap(taught([7, 8, 6].map(Self.clap)).template)
        XCTAssertNil(mine.like)
        mine.threshold = 10   // any shape is close enough
        XCTAssertEqual(seen(Self.clap(7), MotionRecognizer(templates: [mine])), ["Mine"])
        for (name, motion) in Self.builtIns { XCTAssertEqual(seen(motion, MotionRecognizer(templates: [mine])), [name]) }
    }

    /// Taught as a built-in gesture, two of the three times at least, it takes that one and no other.
    func testAGestureTaughtAsABuiltInTakesThatOne() throws {
        let twist = Self.turns(2, 2.2)
        var mine = try XCTUnwrap(taught([Self.wave, twist, Self.wave]).template)
        XCTAssertEqual(mine.like, Gestures.wave)
        mine.threshold = 10
        for (name, motion) in Self.builtIns {
            XCTAssertEqual(seen(motion, MotionRecognizer(templates: [mine])), [name == Gestures.wave ? "Mine" : name])
        }
        XCTAssertEqual(seen(Self.clap(7), MotionRecognizer(templates: [mine])), [], "no built-in gesture is not a Wave")
        XCTAssertNil(try XCTUnwrap(taught([Self.wave, twist, Self.clap(2.5)]).template).like, "no two alike")
    }

    /// The shape alone is not enough: the same movement at under half the size of the smallest recording is not the gesture.
    func testAMuchSmallerMotionIsNotTheTaughtGesture() throws {
        func nod(_ g: Double) -> [Vec3] { Self.swing(0.8, g) { sin(2 * .pi * $0) } }
        var mine = try XCTUnwrap(taught([1.6, 1, 1.4].map(nod)).template)
        mine.threshold = 10
        XCTAssertEqual([0.4, 0.6, 1.1, 1.4].map { seen(nod($0), MotionRecognizer(templates: [mine])) }, [[], ["Mine"], ["Mine"], ["Mine"]])
    }

    /// The hand's small moves between the gestures being taught, the first of them too, are no recording.
    func testASmallMoveWhileTeachingIsNoRecording() throws {
        let move = Self.swing(0.6, 0.3) { sin(2 * .pi * $0) }
        let (mine, counts) = taught([move, Self.wave, move, Self.wave, Self.wave])
        XCTAssertEqual(counts, [1, 1, 1, 2])
        XCTAssertEqual(try XCTUnwrap(mine).like, Gestures.wave)
    }

    /// Saved before GEST-5: no size and no built-in. It loads, and matches as it did, a built-in gesture too.
    func testAGestureSavedBeforeStillLoadsAndMatches() throws {
        var old = try XCTUnwrap(taught([7, 8, 6].map(Self.clap)).template)
        (old.size, old.like, old.threshold) = (nil, nil, 10)
        let json = String(decoding: try JSONEncoder().encode([old]), as: UTF8.self)
        XCTAssertFalse(json.contains("size") || json.contains("like"), "as an earlier version wrote it")
        let files = LiveMemoryFiles()
        try files.writeDurably(GestureStore.path, Array(json.utf8))
        let loaded = GestureStore(files: files).load()
        XCTAssertEqual(loaded, .init(templates: [old], problem: nil, canSave: true))
        for motion in [Self.clap(7), Self.clap(2.5), Self.wave] {
            XCTAssertEqual(seen(motion, MotionRecognizer(templates: loaded.templates)), ["Mine"])
        }
    }
}
