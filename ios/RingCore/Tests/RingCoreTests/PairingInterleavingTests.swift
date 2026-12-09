// Random interleavings of the wizard with WP5b's engine: ring A is paired and drained by the app in the
// background; ring W is being paired, and once R12 has made its entry the app drains it in the background
// too. The owner answers after random delays and taps Retry (or "Start over" when the page offers it) after
// every stop; connects fail, links drop and installs are lost at random. On every transport call the test checks:
//
//   - no background session calls its transport while the gate is set (a14 G-5, a15 G-5);
//   - the wizard and its R16 engine call their transport only while the gate is set (ruling S2);
//   - when the wizard or its R16 engine connects, no other session holds a link to either ring;
//   - no ring sees a connect while it is connected or connecting, and each connection has one reader;
//   - a17 rule 8, review m6: when a background session calls its transport during a run of the wizard before
//     that run's gate is set (the wizard waits for it), the waiting page was shown before the gate is set.
//
// Each seed must end with the wizard finished. Across the seeds every interleaving of interest must occur.

import XCTest
@testable import RingCore

final class PairingInterleavingTests: XCTestCase {
    func testRandomInterleavingsOfTheWizardTwoRingsAndBackgroundSessions() {
        var coverage: [String: Int] = [:]
        var longestMs: UInt64 = 0
        for seed in UInt64(1) ... 100 {
            let run = WizardInterleaving(seed: seed)
            run.run()
            for (kind, n) in run.coverage() { coverage[kind, default: 0] += n }
            longestMs = max(longestMs, run.durationMs)
        }
        print("wizard interleaving coverage over 100 seeds: \(coverage.sorted { $0.key < $1.key }); longest seed \(longestMs / 60_000) min")
        for (kind, n) in coverage.sorted(by: { $0.key < $1.key }) {
            XCTAssertGreaterThan(n, 0, "never seen over 100 seeds: \(kind)")
        }
    }
}

final class WizardInterleaving: @unchecked Sendable {
    static let serialA = "RING0002"
    let seed: UInt64
    var rng: SplitMix64
    let w = PairingWorld()
    var ringA: WizRing!
    var violations: [String] = []
    var outcomes: [PairingOutcome] = []
    var backgroundOutcomes: [String: [SessionOutcome]] = ["A": [], "W": []]
    var waited = 0
    /// Within the current call of `run`: a background transport call before the gate was set, the waiting
    /// page, the gate set; and how many runs showed the waiting page.
    var inRun = false
    var backgroundBeforeGate = false
    var waitingPageShown = false
    var gateSetInRun = false
    var waitingPages = 0
    var driverDone = false
    /// Phone time from the start to the owner's last action.
    var durationMs: UInt64 = 0
    /// A seed whose owner has not finished after this much phone time fails (a wizard that waits forever).
    static let boundMs: UInt64 = 2 * 3_600_000   // the longest seed takes about 5 minutes

    init(seed: UInt64) {
        self.seed = seed
        rng = SplitMix64(seed: seed)
    }

    var context: String { "seed \(seed): \(w.trace.lines.suffix(14).joined(separator: " > "))" }

    func coverage() -> [String: Int] {
        var out: [String: Int] = [
            "the wizard waited for a running session": waited,
            "the waiting page was shown": waitingPages,
            "Retry of R16": outcomes.filter { if case .stopped(.r16, _) = $0 { return true }; return false }.count,
            "a background session of W ran": backgroundOutcomes["W"]!.filter { $0 == .ok }.count,
            "a background session of A ran": backgroundOutcomes["A"]!.filter { $0 == .ok }.count,
            "a stop before R16": outcomes.filter { if case .stopped(let s, _) = $0 { return s != .r16 }; return false }.count,
        ]
        for kind in ["skipped: the wizard holds the gate", "skipped: the wizard is waiting to start", "R9 install unknown"] {
            out[kind] = w.log.count(containing: kind)
        }
        return out
    }

    func run() {
        ringA = w.addPairedRing(serial: Self.serialA, name: "ringA")
        let (engineA, transportA) = w.backgroundEngine(ringA, tag: "bg-A")
        let (engineW, transportW) = w.backgroundEngine(w.ring, tag: "bg-W")
        ringA.add(rng.int(0 ... 400))   // sessions of A of different lengths
        for ring in [w.ring, ringA!] {
            ring.latencyMs = UInt64(rng.int(10 ... 300))
            ring.connectFails = { [unowned self] _ in rng.chance(8) }
            ring.dropAfterOpen = { [unowned self] _ in rng.chance(10) ? UInt64(rng.int(50 ... 40_000)) : nil }
        }
        w.ring.installMode = { [unowned self] _ in
            switch rng.int(1 ... 100) {
            case 1 ... 8: return .silent
            case 9 ... 16: return .dropAfterStoring
            case 17 ... 22: return .ignore
            case 23 ... 28: return .dropWithoutStoring
            default: return .ack
            }
        }
        w.owner.thinkMs = { [unowned self] in UInt64(rng.int(0 ... 20_000)) }
        transportA.onCall = { [unowned self] tag, what in background(tag, what) }
        transportW.onCall = { [unowned self] tag, what in background(tag, what) }
        w.wizardTransport.onCall = { [unowned self] tag, what in wizard(tag, what) }
        w.engineTransport.onCall = { [unowned self] tag, what in wizard(tag, what) }
        let baseShow = w.owner.onShow
        w.owner.onShow = { [unowned self] step in
            baseShow?(step)
            guard inRun, step == .syncWait else { return }
            waitingPageShown = true
            waitingPages += 1
            // Sessions asked for while the wizard waits: the ring not running one is refused (`pairingWaits`).
            // Sessions now yield to a waiting wizard at their next ACCEPT (amendment 20 §2), so a random start
            // rarely lands here.
            if rng.chance(50) {
                session("A", engineA, Self.serialA)
                session("W", engineW, w.serial)
            }
        }
        w.gate.addObserver { [unowned self] active in
            guard active, inRun else { return }
            gateSetInRun = true
            if backgroundBeforeGate && !waitingPageShown {
                violations.append("the wizard waited for a session with no waiting page: \(context)")
            }
        }

        // The app: background sessions of A and W at random moments until the wizard is done.
        w.detach { [self] in
            while !driverDone {
                await w.sim.clock.sleep(ms: UInt64(rng.chance(30) ? rng.int(50 ... 1_500) : rng.int(1_500 ... 45_000)))
                if driverDone { break }
                let which = rng.int(0 ... 2)
                if which != 1 { session("A", engineA, Self.serialA) }
                if which != 0 { session("W", engineW, w.serial) }
            }
        }
        // The owner.
        let flow = w.flow, serial = w.serial
        w.detach { [self] in
            await w.sim.clock.sleep(ms: UInt64(rng.int(0 ... 20_000)))
            for _ in 0 ..< 80 {
                if w.gate.sessionRunning(serial: Self.serialA) || w.gate.sessionRunning(serial: serial) { waited += 1 }
                (inRun, backgroundBeforeGate, waitingPageShown, gateSetInRun) = (true, false, false, false)
                let outcome = await flow.run(serial: serial)
                inRun = false
                outcomes.append(outcome)
                if outcome == .finished { break }
                switch outcome {
                case .latched:
                    _ = try? w.store.update { $0.syncLatch = nil }   // the owner clears the latch
                case .stopped(_, let reason) where reason == PairingFlow.twoInstallsText:
                    try? flow.startOver()
                default:
                    break
                }
                await w.sim.clock.sleep(ms: UInt64(rng.int(1_000 ... 90_000)))
            }
            driverDone = true
        }
        let start = w.now
        let bounded = w.advance(until: { [self] in driverDone || w.now - start > Self.boundMs })
        durationMs = w.now - start
        guard bounded, driverDone else {
            return XCTFail("seed \(seed): the owner did not finish within 2 h of phone time: \(outcomes.suffix(3)) \(context)")
        }
        w.settle()

        XCTAssertEqual(outcomes.last, .finished, "seed \(seed): \(outcomes)")
        for v in Set(violations).sorted() { XCTFail(v) }
        for ring in [w.ring, ringA!] {
            XCTAssertEqual(ring.overlaps, 0, "seed \(seed): \(ring.name) overlapping connect")
            XCTAssertTrue(ring.consumersPerConnection.allSatisfy { $0 <= 1 }, "seed \(seed): \(ring.name) two readers")
            XCTAssertFalse(ring.connected, "seed \(seed): \(ring.name) left connected")
        }
        XCTAssertFalse(w.gate.pairingActive, "seed \(seed)")
        XCTAssertNil(w.wizard, "seed \(seed)")
        XCTAssertEqual(w.ring.key, w.key, "seed \(seed)")
        XCTAssertNotNil(w.state.rings[w.serial], "seed \(seed)")
        XCTAssertEqual(w.sim.clock.sleeping, 0, "seed \(seed)")
        w.assertNoKeyFrameBeforeInstall()
    }

    private func session(_ name: String, _ engine: DrainEngine, _ serial: String) {
        w.detach { [self] in
            let outcome = await engine.runSession(serial: serial)
            backgroundOutcomes[name]!.append(outcome)
        }
    }

    private func background(_ tag: String, _ what: String) {
        if w.gate.pairingActive { violations.append("\(tag) \(what) while the gate is set: \(context)") }
        if inRun && !gateSetInRun { backgroundBeforeGate = true }
    }

    private func wizard(_ tag: String, _ what: String) {
        if !w.gate.pairingActive { violations.append("\(tag) \(what) without the gate: \(context)") }
        if what == "connect", ringA.connected || w.ring.connected {
            violations.append("\(tag) connect while a ring is connected: \(context)")
        }
    }
}
