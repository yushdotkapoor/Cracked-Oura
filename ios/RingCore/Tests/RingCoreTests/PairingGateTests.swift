// The wizard and the session gate: amendment 14 G-5 and G-6, amendment 15 G-5, amendment 16 G-5 as the
// Project Agent's ruling S2 settles it (`run` awaits `gate.enterPairing()` at its start and at "Retry" of
// R16; `enterPairing` returns once no session of any ring runs; a background session started while the
// wizard holds the gate returns `.skipped` with no transport call).

import XCTest
@testable import RingCore

final class PairingGateTests: XCTestCase {
    /// A session of another ring runs when the wizard starts: the wizard's first page comes only after that
    /// session's last transport call, and the gate is not set before.
    func testRunWaitsForARunningSessionOfAnotherRing() throws {
        let w = PairingWorld()
        let other = w.addPairedRing(serial: "RING0002", name: "ringB")
        other.latencyMs = 400   // a slow session
        let (bg, _) = w.backgroundEngine(other, tag: "bg-B")
        let bgOutcome = ResultBox<SessionOutcome>()
        w.sim.spawn { bgOutcome.set(await bg.runSession(serial: "RING0002")) }
        XCTAssertTrue(w.advance(until: { other.connected }))
        let started = w.start()
        w.sim.executor.runUntilIdle()
        XCTAssertFalse(w.gate.pairingActive, "the gate is set only once no session runs")
        XCTAssertTrue(w.owner.shown.isEmpty)
        XCTAssertTrue(w.advance(until: { started.value != nil }))
        XCTAssertEqual(started.value, .finished)
        XCTAssertEqual(bgOutcome.value, .ok)
        let lines = w.trace.lines
        let lastBg = try XCTUnwrap(lines.lastIndex { $0.hasPrefix("bg-B: ") })
        XCTAssertLessThan(lastBg, try XCTUnwrap(lines.firstIndex(of: "show p1")))
        w.checkAfterRun()
    }

    /// a15 G-5, a16 G-5: a background session of the wizard's ring or of another ring, started while the wizard
    /// is between R13 and R16, returns `.skipped` with no transport call, and the wizard's link sees no
    /// disconnect.
    func testABackgroundSessionBetweenR13AndR16IsSkippedAndTheWizardsLinkStays() throws {
        for step in [PairingStep.r13, .r14, .r15] {
            let w = PairingWorld()
            let other = w.addPairedRing(serial: "RING0002", name: "ringB")
            let (same, sameT) = w.backgroundEngine(w.ring, tag: "bg-A")
            let (bgOther, otherT) = w.backgroundEngine(other, tag: "bg-B")
            let outcomes = Box<[SessionOutcome]>([])
            let link = Box<(connected: Bool, disconnects: Int)?>(nil)
            let disconnectsAtStart = Box(0)
            let serial = w.serial
            w.owner.holdMs[step] = 1_000   // the page is open, the link up
            let base = w.owner.onShow
            w.owner.onShow = { shown in
                base?(shown)
                guard shown == step else { return }
                disconnectsAtStart.value = w.ring.disconnectCalls
                w.detach {
                    outcomes.value.append(await same.runSession(serial: serial))
                    outcomes.value.append(await bgOther.runSession(serial: "RING0002"))
                    link.value = (w.ring.connected, w.ring.disconnectCalls)
                }
            }
            XCTAssertEqual(w.run(), .finished, "\(step)")
            XCTAssertEqual(outcomes.value, [.skipped, .skipped], "\(step)")
            XCTAssertEqual(sameT.calls, 0, "\(step)")
            XCTAssertEqual(otherT.calls, 0, "\(step)")
            XCTAssertEqual(other.totalCalls, 0, "\(step)")
            XCTAssertEqual(link.value?.connected, true, "\(step): the wizard's link is up")
            XCTAssertEqual(link.value?.disconnects, disconnectsAtStart.value, "\(step): no disconnect")
            // The wizard's R12-R15 link ended only after R15.
            let lines = w.trace.lines
            let page = try XCTUnwrap(lines.firstIndex(of: "show \(step.rawValue)"))
            let register = try XCTUnwrap(lines.lastIndex(of: "server register"))
            XCTAssertFalse(lines[page ..< register].contains { $0 == "ring disconnect" || $0 == "ring drop" }, "\(step)")
            XCTAssertEqual(w.log.count(containing: "skipped: the wizard holds the gate"), 2, "\(step)")
        }
    }

    /// a15 G-5: after R16 the gate is free while R17's page waits, and a background session runs then.
    func testTheGateIsFreeWhileR17sPageWaits() {
        let w = PairingWorld()
        w.owner.holdMs[.r17] = 120_000
        let (bg, bgT) = w.backgroundEngine(w.ring, tag: "bg-A")
        let activeAt = Box<[PairingStep: Bool]>([:])
        let bgOutcome = Box<SessionOutcome?>(nil)
        let wizardOpenAtBgEnd = Box<Bool?>(nil)
        let serial = w.serial
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            activeAt.value[step] = w.gate.pairingActive
            if step == .r17 {
                w.detach {
                    bgOutcome.value = await bg.runSession(serial: serial)
                    wizardOpenAtBgEnd.value = w.wizard != nil
                }
            }
        }
        XCTAssertEqual(w.run(), .finished)
        for step in PairingFlowTests.allSteps where step != .r17 {
            XCTAssertEqual(activeAt.value[step], true, "the gate is set at \(step)")
        }
        XCTAssertEqual(activeAt.value[.r17], false)
        XCTAssertEqual(bgOutcome.value, .ok)
        XCTAssertGreaterThan(bgT.calls, 0)
        XCTAssertEqual(wizardOpenAtBgEnd.value, true, "the session ran while R17's page was open")
    }

    /// a16 G-5: R16's session fails: the gate is released and the wizard stops at R16. A background session of
    /// the same ring is running when the owner taps "Retry": the retry awaits `enterPairing()`, runs only R16,
    /// and its session connects after the background session's END; no connect overlaps.
    func testRetryOfR16WaitsForABackgroundSessionOfTheSameRing() throws {
        let w = PairingWorld()
        w.ring.dropOnFetch = { $0 == 1 }
        guard case .stopped(.r16, _) = w.run() else { return XCTFail() }
        XCTAssertFalse(w.gate.pairingActive)
        XCTAssertNotNil(w.wizard, "the wizard stays open for Retry")

        w.ring.latencyMs = 300
        let (bg, bgT) = w.backgroundEngine(w.ring, tag: "bg-A")
        let bgOutcome = ResultBox<SessionOutcome>()
        let serial = w.serial
        w.sim.spawn { bgOutcome.set(await bg.runSession(serial: serial)) }
        XCTAssertTrue(w.advance(until: { w.ring.connected }))
        let from = w.owner.shown.count
        let mark = w.trace.lines.count
        let retry = w.start()
        w.sim.executor.runUntilIdle()
        XCTAssertFalse(w.gate.pairingActive, "Retry waits for the session before it sets the gate")
        XCTAssertTrue(w.advance(until: { retry.value != nil }))
        XCTAssertEqual(retry.value, .finished)
        XCTAssertEqual(bgOutcome.value, .ok)
        XCTAssertGreaterThan(bgT.calls, 0)
        XCTAssertEqual(w.shown(from: from), [.r16, .r17], "Retry runs only R16")
        let lines = Array(w.trace.lines.dropFirst(mark))
        let lastBg = try XCTUnwrap(lines.lastIndex { $0.hasPrefix("bg-A: ") })
        let retryConnect = try XCTUnwrap(lines.firstIndex(of: "r16: connect"))
        XCTAssertLessThan(lastBg, try XCTUnwrap(lines.firstIndex(of: "show r16")))
        XCTAssertLessThan(lastBg, retryConnect)
        XCTAssertFalse(lines.contains { $0.hasPrefix("wizard: ") }, "Retry opens no connection of the wizard's")
        w.checkAfterRun()
    }

    /// R16's session ends latched: the wizard ends latched and releases the gate.
    func testALatchedR16SessionEndsTheWizardLatched() {
        let w = PairingWorld()
        w.ring.authMode = { $0 == 3 ? .result(0x01) : .normal }   // R10, R12, then R16's session
        guard case .latched = w.run() else { return XCTFail() }
        XCTAssertNotNil(w.state.syncLatch)
        XCTAssertEqual(w.owner.shown.last, .r16)
        XCTAssertFalse(w.gate.pairingActive)
    }

    /// After a relaunch the wizard has no memory of R16's failure: it repeats R13 to R15 (all safe to repeat)
    /// before R16.
    func testRetryOfR16AfterARelaunchRepeatsR13ToR15() {
        let w = PairingWorld()
        w.ring.dropOnFetch = { $0 == 1 }
        guard case .stopped(.r16, _) = w.run() else { return XCTFail() }
        w.relaunch()
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.shown(from: from), [.r13, .r14, .r15, .r16, .r17])
    }

    /// The observer of the gate hears `true` before the wizard's first page and `false` right after R16's
    /// session, before R17's page (a15 G-5).
    func testTheGateObserverHearsTheWizard() throws {
        let w = PairingWorld()
        w.gate.addObserver { active in w.trace.add("gate \(active)") }
        XCTAssertEqual(w.run(), .finished)
        let lines = w.trace.lines
        XCTAssertEqual(lines.filter { $0.hasPrefix("gate ") }, ["gate true", "gate false"])
        XCTAssertLessThan(try XCTUnwrap(lines.firstIndex(of: "gate true")), try XCTUnwrap(lines.firstIndex(of: "show p1")))
        let off = try XCTUnwrap(lines.firstIndex(of: "gate false"))
        XCTAssertLessThan(try XCTUnwrap(lines.lastIndex { $0.hasPrefix("r16: ") }), off)
        XCTAssertLessThan(off, try XCTUnwrap(lines.firstIndex(of: "show r17")))
    }

    /// Ruling (a) on review-amend16 G5-D: `run` disconnects only while it holds the connection, from R5 to the
    /// hand-over before R16. A background session that starts while R17's page is open is still connected
    /// when `run` returns, and `run`'s exit does not cut it. A stop at R16 (the Retry page) makes no transport
    /// call of the wizard's after the hand-over either.
    func testRunNeverDisconnectsAfterTheHandOver() throws {
        let w = PairingWorld()
        w.owner.holdMs[.r17] = 1_000
        let (bg, _) = w.backgroundEngine(w.ring, tag: "bg-A")
        let bgOutcome = Box<SessionOutcome?>(nil)
        let serial = w.serial
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            guard step == .r17 else { return }
            w.ring.add(60)
            w.ring.latencyMs = 300   // a session longer than the page
            w.detach { bgOutcome.value = await bg.runSession(serial: serial) }
        }
        let box = w.start()
        XCTAssertTrue(w.advance(until: { box.value != nil }))
        XCTAssertEqual(box.value, .finished)
        XCTAssertNil(bgOutcome.value, "the background session still runs when run returns")
        XCTAssertTrue(w.ring.connected, "and holds its link")
        XCTAssertTrue(w.advance(until: { bgOutcome.value != nil }))
        XCTAssertEqual(bgOutcome.value, .ok, "run's exit did not cut it")
        var lines = w.trace.lines
        XCTAssertFalse(lines[try XCTUnwrap(lines.firstIndex(of: "r16: connect"))...].contains { $0.hasPrefix("wizard: ") })
        XCTAssertFalse(lines.contains("ring drop"))
        w.checkAfterRun()

        let v = PairingWorld()
        v.ring.dropOnFetch = { $0 == 1 }
        guard case .stopped(.r16, _) = v.run() else { return XCTFail() }
        lines = v.trace.lines
        XCTAssertFalse(lines[try XCTUnwrap(lines.firstIndex(of: "r16: connect"))...].contains { $0.hasPrefix("wizard: ") })
    }

    /// Ruling (c) on review-amend16 (G5-F): every exit of the session the wizard starts at R16 ends it in the
    /// gate (`endSession`), so a later `enterPairing()` returns and the owner's Retry finishes. Exits: ok, the
    /// link lost, the connect failed, the authentication refused (latched) or silent, and the two skips after
    /// START (a drain pause, no key).
    func testEveryExitOfTheWizardsSessionEndsItAndEnterPairingReturns() {
        let none: (PairingWorld) -> Void = { _ in }
        let cases: [(String, (PairingWorld) -> Void, (PairingWorld) -> Void)] = [
            ("ok", none, none),
            ("link lost", { $0.ring.dropOnFetch = { $0 == 1 } }, none),
            ("connect failed", { $0.ring.connectFails = { $0 == 4 } }, none),
            ("authentication refused", { $0.ring.authMode = { $0 == 3 ? .result(0x01) : .normal } },
             { w in try! w.store.update { $0.syncLatch = nil } }),
            ("authentication silent", { $0.ring.authMode = { $0 == 3 ? .silence : .normal } }, none),
            ("drain pause", { w in
                let base = w.owner.onShow
                w.owner.onShow = { step in
                    base?(step)
                    if step == .r16 { try! w.store.update { $0.drainPause = Pause(reason: StateStore.pauseDamaged, atMs: 1) } }
                }
            }, { w in try! w.store.update { $0.drainPause = nil } }),
            ("no key", { w in
                let base = w.owner.onShow
                w.owner.onShow = { step in
                    base?(step)
                    if step == .r16 { w.keys.remove(serial: w.serial) }
                }
            }, { w in try! w.keys.store(key: Array(repeating: 0x5a, count: 16), serial: w.serial) }),
        ]
        for (name, fault, repair) in cases {
            let w = PairingWorld()
            fault(w)
            let outcome = w.run()
            XCTAssertGreaterThan(w.trace.count(prefix: "r16: "), 0, "\(name): the wizard started its session")
            XCTAssertFalse(w.gate.sessionRunning(serial: w.serial), "\(name): the session ended in the gate")
            let gate = w.gate
            let entered: Bool? = w.sim.run {
                await gate.enterPairing()
                gate.leavePairing()
                return true
            }
            XCTAssertEqual(entered, true, "\(name): enterPairing returns")
            if outcome == .finished { continue }
            XCTAssertNotEqual(name, "ok")
            w.owner.onShow = { step in
                if step == .r5 { try! w.store.update { $0.wizard?.peripheralId = w.peripheralId } }
            }
            w.ring.dropOnFetch = { _ in false }
            w.ring.connectFails = { _ in false }
            w.ring.authMode = { _ in .normal }
            repair(w)
            XCTAssertEqual(w.run(), .finished, "\(name): Retry finishes")
        }
    }

    /// The wizard waits for a background session of another ring that ends in error, as for one that ends ok.
    func testRunWaitsForASessionOfAnotherRingThatFails() throws {
        let w = PairingWorld()
        let other = w.addPairedRing(serial: "RING0002", name: "ringB")
        other.latencyMs = 400
        other.dropOnFetch = { $0 == 1 }
        let (bg, _) = w.backgroundEngine(other, tag: "bg-B")
        let bgOutcome = ResultBox<SessionOutcome>()
        w.sim.spawn { bgOutcome.set(await bg.runSession(serial: "RING0002")) }
        XCTAssertTrue(w.advance(until: { other.connected }))
        let started = w.start()
        XCTAssertTrue(w.advance(until: { started.value != nil }))
        XCTAssertEqual(started.value, .finished)
        guard case .error? = bgOutcome.value else { return XCTFail("\(String(describing: bgOutcome.value))") }
        let lines = w.trace.lines
        XCTAssertLessThan(try XCTUnwrap(lines.lastIndex { $0.hasPrefix("bg-B: ") }), try XCTUnwrap(lines.firstIndex(of: "show p1")))
        w.checkAfterRun()
    }

    /// Every way out of `run` releases the gate: a stop at P1, at R5, at R16, and a latch.
    func testEveryExitReleasesTheGate() {
        let cases: [(String, (PairingWorld) -> Void)] = [
            ("P1", { $0.server.role = "scratch" }),
            ("R5", { $0.ring.connectFails = { $0 == 1 } }),
            ("R9 refused", { $0.ring.installMode = { _ in .status(0x01) } }),
            ("R10 latched", { $0.ring.authMode = { _ in .result(0x02) } }),
            ("R16", { $0.ring.dropOnFetch = { $0 == 1 } }),
        ]
        for (name, setUp) in cases {
            let w = PairingWorld()
            setUp(w)
            let outcome = w.run()
            XCTAssertNotEqual(outcome, .finished, name)
            XCTAssertFalse(w.gate.pairingActive, name)
        }
    }
}
