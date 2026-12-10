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
        XCTAssertEqual(w.owner.pages.map(\.message), [PairingFlow.finishingSyncText], "a17 rule 8: the waiting page only")
        XCTAssertEqual(w.owner.shown, [.syncWait], "a22 item 5: its own step")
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
            XCTAssertEqual(outcomes.value, [.skipped(.gateHeld), .skipped(.gateHeld)], "\(step)")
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
        XCTAssertEqual(w.shown(from: from), [.syncWait, .r16, .r17], "the waiting page, then only R16")
        XCTAssertEqual(w.owner.pages[from].message, PairingFlow.finishingSyncText)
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
    /// link lost, the connect failed, the authentication refused (latched) or silent, and the two ends at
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
            }, { w in   // the key back, and the latch its absence set cleared
                try! w.keys.store(key: Array(repeating: 0x5a, count: 16), serial: w.serial)
                try! w.store.update { $0.syncLatch = nil }
            }),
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
        other.dropAfterOpen = { $0 == 1 ? 300 : nil }   // before its first ACCEPT, so it cannot yield (a20 §2)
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

    /// Rule 8 (amendment 23 §2): the owner leaves the waiting page (the app cancels `run`'s task). The waiting
    /// `enterPairing()` returns `.withdrawn` at once: no observer is called, the gate is never set, and `run`
    /// exits with `.stopped(at: .syncWait, …)`, no `leavePairing()`, no state and no transport call. The
    /// background session goes on undisturbed.
    func testLeavingTheWaitingPageWithdrawsTheRequest() {
        let w = PairingWorld()
        let other = w.addPairedRing(serial: "RING0002", name: "ringB")
        other.latencyMs = 400
        let (bg, _) = w.backgroundEngine(other, tag: "bg-B")
        let bgOutcome = ResultBox<SessionOutcome>()
        w.gate.addObserver { active in w.trace.add("gate \(active)") }
        w.sim.spawn { bgOutcome.set(await bg.runSession(serial: "RING0002")) }
        XCTAssertTrue(w.advance(until: { other.connected }))
        let flow = w.flow, serial = w.serial
        let ended = ResultBox<PairingOutcome>()
        let task = w.sim.executor.start { ended.set(await flow.run(serial: serial)) }
        XCTAssertTrue(w.advance(until: { !w.owner.pages.isEmpty }))
        XCTAssertTrue(w.gate.pairingWaits)
        task.cancel()
        w.sim.executor.runUntilIdle()
        XCTAssertEqual(ended.value, .stopped(at: .syncWait, reason: PairingFlow.leftText), "at once, a22 item 5")
        XCTAssertNil(bgOutcome.value, "the session still runs")
        XCTAssertFalse(w.gate.pairingWaits)
        XCTAssertFalse(w.gate.pairingActive)
        XCTAssertEqual(w.owner.pages.map(\.message), [PairingFlow.finishingSyncText])
        XCTAssertEqual(w.owner.shown, [.syncWait])
        XCTAssertEqual(w.log.count(containing: "left the gate"), 0, "no leavePairing()")
        XCTAssertTrue(w.advance(until: { bgOutcome.value != nil }))
        XCTAssertEqual(bgOutcome.value, .ok)
        XCTAssertEqual(w.trace.lines.filter { $0.hasPrefix("gate ") }, [], "no observer call")
        XCTAssertEqual(w.wizardTransport.calls, 0)
        XCTAssertNil(w.wizard)
        XCTAssertTrue(w.server.calls.isEmpty)
    }

    /// A28 §7.5: leaving the waiting page of a Retry of R16 returns `.stopped(at: .syncWait, …)` with the
    /// text "You left while a sync was finishing. Nothing more was sent to the ring.", without
    /// `leavePairing()`; the wizard stays open for the next Retry.
    func testLeavingTheWaitingPageOfARetryOfR16() {
        let w = PairingWorld()
        w.ring.dropOnFetch = { $0 == 1 }
        guard case .stopped(.r16, _) = w.run() else { return XCTFail() }
        w.ring.latencyMs = 300
        let (bg, _) = w.backgroundEngine(w.ring, tag: "bg-A")
        let bgOutcome = ResultBox<SessionOutcome>()
        let serial = w.serial
        w.sim.spawn { bgOutcome.set(await bg.runSession(serial: serial)) }
        XCTAssertTrue(w.advance(until: { w.ring.connected }))
        let pages = w.owner.pages.count
        let left = w.log.count(containing: "left the gate")
        let flow = w.flow
        let ended = ResultBox<PairingOutcome>()
        let task = w.sim.executor.start { ended.set(await flow.run(serial: serial)) }
        XCTAssertTrue(w.advance(until: { w.owner.pages.count > pages }))
        XCTAssertEqual(w.owner.pages.last?.step, .syncWait)
        task.cancel()
        w.sim.executor.runUntilIdle()
        XCTAssertEqual(ended.value, .stopped(at: .syncWait, reason: "You left while a sync was finishing. Nothing more was sent to the ring. Do not use Forget This Device."))
        XCTAssertEqual(w.log.count(containing: "left the gate"), left, "no leavePairing()")
        XCTAssertFalse(w.gate.pairingActive)
        XCTAssertFalse(w.gate.pairingWaits)
        XCTAssertTrue(w.advance(until: { bgOutcome.value != nil }))
        XCTAssertNotNil(w.wizard, "the wizard stays open for Retry")
    }

    /// a17 G-5 rule 6, test line "exit between R5 and R15 makes one disconnect()": every stop while the wizard
    /// holds the connection makes exactly one `disconnect()` after the last connect or page: the end of the
    /// scope it leaves (inside a connection, or right after a failed connect), or one call of its own between
    /// connections. Afterwards `pairingSerial` is nil.
    func testAnExitBetweenR5AndR15MakesOneDisconnect() {
        let cases: [(String, (PairingWorld) -> Void, PairingStep)] = [
            ("R5 connect failed", { $0.ring.connectFails = { $0 == 1 } }, .r5),
            ("R6 keyed", { $0.ring.key = Array(repeating: 0x77, count: 16) }, .r6),
            ("R7 bond question 2", { $0.owner.script["pairingPromptSeenAgain"] = [.yes] }, .r7),
            ("R7 reconnect twice", { $0.ring.connectFails = { $0 == 2 || $0 == 3 } }, .r7),
            ("R8 probe differs", { $0.ring.probeAnswer = { $0 == 2 ? .battery : nil } }, .r8),
            ("R9 refused", { $0.ring.installMode = { _ in .status(0x01) } }, .r9),
            ("R9 unknown, no reconnect", { w in
                w.ring.installMode = { _ in .dropWithoutStoring }
                w.ring.connectFails = { $0 == 3 }
            }, .r9),
            ("R10 silent", { $0.ring.authMode = { $0 == 1 ? .silence : .normal } }, .r10),
            ("R12 no peripheral, between connections", { w in
                let base = w.owner.onShow
                w.owner.onShow = { step in
                    base?(step)
                    if step == .r11 { try! w.store.update { $0.wizard?.peripheralId = nil } }
                }
            }, .r12),
            ("R12 connect failed", { $0.ring.connectFails = { $0 == 3 } }, .r12),
            ("R12 link lost in the hold", { $0.ring.dropAfterOpen = { $0 == 3 ? 10_000 : nil } }, .r12),
            ("R13 resumed, connect failed", { w in
                w.crash(at: .r14)
                w.ring.connectFails = { $0 == 4 }
            }, .r13),
        ]
        for (name, setUp, step) in cases {
            let w = PairingWorld()
            setUp(w)
            let mark = Box(0)
            let disconnects = { w.trace.count(prefix: "wizard: disconnect") }
            w.wizardTransport.onCall = { _, what in if what == "connect" { mark.value = disconnects() } }
            let base = w.owner.onShow
            w.owner.onShow = { shown in
                base?(shown)
                mark.value = disconnects()
            }
            guard case .stopped(let at, _) = w.run(), at == step else {
                XCTFail("\(name): did not stop at \(step)")
                continue
            }
            XCTAssertEqual(disconnects() - mark.value, 1, name)
            XCTAssertEqual(w.trace.lines.last { $0.hasPrefix("wizard: ") }, "wizard: disconnect", name)
            XCTAssertNil(w.pairingSerial, name)
        }
    }

    /// a17 G-5 rule 6, test line "exit at R17 and from the R16 Retry page makes no transport call".
    func testAnExitAtR17OrFromTheR16RetryPageMakesNoTransportCall() {
        let w = PairingWorld()
        let callsAtR17 = Box(-1)
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            if step == .r17 { callsAtR17.value = w.ring.totalCalls }
        }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.totalCalls, callsAtR17.value)

        let v = PairingWorld()
        v.ring.dropOnFetch = { $0 == 1 }
        guard case .stopped(.r16, _) = v.run() else { return XCTFail() }
        let transportLines = v.trace.lines.filter { $0.hasPrefix("wizard: ") || $0.hasPrefix("r16: ") }
        XCTAssertEqual(transportLines.last, "r16: disconnect", "the R16 session's own end is the last transport call")
        XCTAssertEqual(v.ring.totalCalls, v.wizardTransport.calls + v.engineTransport.calls)
    }

    /// a17 G-5 rule 6: `pairingSerial` names the ring from the first connection (R5, or the resumed step) to the
    /// hand-over before R16, and is nil before, after, and after every exit.
    func testPairingSerialNamesTheRingWhileTheWizardHoldsItsConnection() {
        let w = PairingWorld()
        let seen = Box<[PairingStep: String?]>([:])
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            seen.value[step] = w.pairingSerial
        }
        XCTAssertEqual(w.run(), .finished)
        for step in PairingFlowTests.allSteps {
            let holds = [PairingStep.r6, .r7, .r8, .r9, .r10, .r11, .r12, .r13, .r14, .r15].contains(step)
            XCTAssertEqual(seen.value[step] ?? "missing", holds ? w.serial : nil, "\(step)")
        }
        XCTAssertNil(w.pairingSerial)

        // On a resume the wizard holds the connection from the step it resumes at (here R13).
        let v = PairingWorld()
        v.crash(at: .r14)
        let resumed = Box<[PairingStep: String?]>([:])
        let vBase = v.owner.onShow
        v.owner.onShow = { step in
            vBase?(step)
            resumed.value[step] = v.pairingSerial
        }
        XCTAssertEqual(v.run(), .finished)
        XCTAssertEqual(resumed.value[.r13] ?? "missing", v.serial)
        XCTAssertEqual(resumed.value[.r16] ?? "missing", nil)
        XCTAssertNil(v.pairingSerial)
    }

    /// Review m1: one wizard runs in the process. A second `PairingFlow` (for another ring, sharing the gate),
    /// called while the first shows P1, returns at once: it neither enters nor leaves the gate, shows no page
    /// and touches no ring; its `startOver()` is refused while the first runs. The first wizard keeps the gate
    /// to R16, so a background session of its ring at R13 makes no transport call.
    func testASecondPairingFlowDoesNotRunWhileAWizardRuns() {
        let w = PairingWorld()
        let serialB = "RING0003"
        w.server.rings[serialB] = FakeServer.ring(serialB)
        let ringB = WizRing(clock: w.sim.clock, trace: w.trace, name: "ringB", serial: serialB)
        let ownerB = ScriptedOwner(trace: w.trace)
        ownerB.clock = w.sim.clock
        ownerB.holdMs[.p1] = 2_000   // with two wizards running, B's P1 commit would come after A's
        let (engineB, _) = w.backgroundEngine(ringB, tag: "r16-B")
        let transportB = Tagged(ringB, tag: "wizardB")
        let flowB = PairingFlow(transport: transportB, cipher: XorCipher(), digest: TestSHA256(), clock: w.sim.clock,
                                zone: w.zone, server: w.server, keys: w.keys, owner: ownerB, state: w.store, drain: engineB,
                                notifier: w.notifier, log: w.log, gate: w.gate, keyedProbeReply: w.keyedProbeReply)
        w.gate.addObserver { active in w.trace.add("gate \(active)") }
        let (bgSame, bgSameT) = w.backgroundEngine(w.ring, tag: "bg-A")
        let gateAt = Box<[PairingStep: Bool]>([:])
        let bOutcome = Box<PairingOutcome?>(nil)
        let bgOutcome = Box<SessionOutcome?>(nil)
        let startOverRefused = Box<Bool?>(nil)
        let wizardAtR6 = Box<WizardState?>(nil)
        let serial = w.serial
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            gateAt.value[step] = w.gate.pairingActive
            switch step {
            case .p1:
                w.detach { bOutcome.value = await flowB.run(serial: serialB) }
            case .r6:
                wizardAtR6.value = w.wizard
                do {
                    try flowB.startOver()
                    startOverRefused.value = false
                } catch {
                    startOverRefused.value = (error as? GuardError) == .notAllowed
                }
            case .r13:
                w.detach { bgOutcome.value = await bgSame.runSession(serial: serial) }
            default:
                break
            }
        }
        w.owner.holdMs[.p1] = 1_000
        w.owner.holdMs[.r13] = 1_000
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(bOutcome.value, .stopped(at: .p1, reason: "The pairing wizard is already running."))
        XCTAssertTrue(ownerB.pages.isEmpty)
        XCTAssertEqual(transportB.calls, 0)
        XCTAssertEqual(ringB.totalCalls, 0)
        XCTAssertEqual(w.trace.lines.filter { $0.hasPrefix("gate ") }, ["gate true", "gate false"], "only the first wizard's gate")
        for step in PairingFlowTests.allSteps where step != .r17 {
            XCTAssertEqual(gateAt.value[step], true, "the gate is set at \(step)")
        }
        XCTAssertEqual(startOverRefused.value, true)
        XCTAssertEqual(wizardAtR6.value?.ownerResetConfirmed, true, "Start over did not run")
        XCTAssertEqual(bgOutcome.value, .skipped(.gateHeld))
        XCTAssertEqual(bgSameT.calls, 0)
        XCTAssertNil(w.wizard)
    }

    /// Review m1, as the WP5b minor's fix (resume order 0ce424e8 item 3) changes it: with the gate already set
    /// by another call, `run` waits on the syncWait page and uses no transport; that call's `leavePairing()`
    /// wakes it, it sets the gate itself, and leaves it once (rule 8). A run that set the gate leaves it once,
    /// and its log says so.
    func testRunWaitsForAGateAnotherCallSetAndLeavesOnlyItsOwn() {
        let w = PairingWorld()
        let gate = w.gate
        XCTAssertEqual(w.sim.run { await gate.enterPairing(); return true }, true)
        w.gate.addObserver { active in w.trace.add("gate \(active)") }
        let flow = w.flow, serial = w.serial
        let ended = ResultBox<PairingOutcome>()
        w.sim.spawn { ended.set(await flow.run(serial: serial)) }
        XCTAssertTrue(w.advance(until: { !w.owner.pages.isEmpty }))
        XCTAssertNil(ended.value, "waits while the other call holds the gate")
        XCTAssertEqual(w.owner.shown, [.syncWait])
        XCTAssertTrue(gate.pairingWaits)
        XCTAssertEqual(w.wizardTransport.calls, 0)
        XCTAssertFalse(w.trace.lines.contains { $0.hasPrefix("gate ") })
        gate.leavePairing()   // the other call's exit
        XCTAssertTrue(w.advance(until: { ended.value != nil }))
        XCTAssertEqual(ended.value, .finished)
        XCTAssertFalse(gate.pairingActive)
        XCTAssertEqual(w.trace.lines.filter { $0.hasPrefix("gate ") }, ["gate false", "gate true", "gate false"])
        XCTAssertEqual(w.log.count(containing: "left the gate"), 1)

        let v = PairingWorld()
        v.gate.addObserver { active in v.trace.add("gate \(active)") }
        XCTAssertEqual(v.run(), .finished)
        XCTAssertEqual(v.trace.lines.filter { $0.hasPrefix("gate ") }, ["gate true", "gate false"])
        XCTAssertEqual(v.log.count(containing: "left the gate"), 1)
    }

    /// A23 §2 (WP5c's test of rule 8) and A28 §7.10: `run`'s task is cancelled right after the grant (from the
    /// observer's `true`): it calls `leavePairing()` once, the observer hears `false` once, the gate is clear,
    /// no page is shown, no transport call is made, and it stops at the waiting step with the interrupted text.
    func testRunCancelledRightAfterTheGrantLeavesOnceAndSendsNothing() {
        let w = PairingWorld()
        let flow = w.flow, serial = w.serial
        let ended = ResultBox<PairingOutcome>()
        let task = Box<Task<Void, Never>?>(nil)
        w.gate.addObserver { active in
            w.trace.add("gate \(active)")
            if active { task.value?.cancel() }
        }
        task.value = w.sim.executor.start { ended.set(await flow.run(serial: serial)) }
        XCTAssertTrue(w.advance(until: { ended.value != nil }))
        XCTAssertEqual(ended.value, .stopped(at: .syncWait, reason: PairingFlow.interruptedText))
        XCTAssertEqual(w.trace.lines.filter { $0.hasPrefix("gate ") }, ["gate true", "gate false"])
        XCTAssertEqual(w.log.count(containing: "left the gate"), 1)
        XCTAssertFalse(w.gate.pairingActive)
        XCTAssertEqual(w.owner.shown, [])
        XCTAssertEqual(w.wizardTransport.calls, 0)
        XCTAssertNil(w.wizard)
        XCTAssertNil(w.pairingSerial)
    }

    /// A28 §7.10: a cancel after the grant while the wizard holds the connection (on R6's page) writes nothing
    /// more, makes one disconnect, leaves the gate once, and stops at the last step shown.
    func testACancelAtR6StopsThereWithOneDisconnectAndOneLeave() throws {
        let w = PairingWorld()
        w.gate.addObserver { active in w.trace.add("gate \(active)") }
        let task = Box<Task<Void, Never>?>(nil)
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            if step == .r6 { task.value?.cancel() }
        }
        let flow = w.flow, serial = w.serial
        let ended = ResultBox<PairingOutcome>()
        task.value = w.sim.executor.start { ended.set(await flow.run(serial: serial)) }
        XCTAssertTrue(w.advance(until: { ended.value != nil }))
        XCTAssertEqual(ended.value, .stopped(at: .r6, reason: PairingFlow.interruptedText))
        let lines = w.trace.lines
        let page = try XCTUnwrap(lines.firstIndex(of: "show r6"))
        XCTAssertEqual(lines[page...].filter { $0.hasPrefix("wizard: ") }, ["wizard: disconnect"])
        XCTAssertEqual(lines.filter { $0.hasPrefix("gate ") }, ["gate true", "gate false"])
        XCTAssertEqual(w.log.count(containing: "left the gate"), 1)
        XCTAssertEqual(w.owner.shown.last, .r6)
        XCTAssertFalse(w.gate.pairingActive)
        XCTAssertNil(w.pairingSerial)
    }

    /// Delta review m1 (A28 §7.10 with §6.2): a cancel in the block's result wait, with one no-result already
    /// counted, stops at R10 with the interrupted text. Nothing is persisted or notified after the cancel; the
    /// +1 that §6.2 persisted before the block stays, so the next authentication latches before its nonce.
    func testACancelInTheResultWaitWithOneNoResultCountedDoesNotLatch() {
        let w = PairingWorld()
        w.ring.authMode = { _ in .silence }
        guard case .stopped(.r10, _) = w.run() else { return XCTFail() }
        XCTAssertEqual(w.wizard?.authNoResult, 1)
        let task = Box<Task<Void, Never>?>(nil)
        w.ring.onWrite = { bytes in
            if bytes.count == 19, bytes.starts(with: Frames.authPrefix) { task.value?.cancel() }
        }
        let flow = w.flow, serial = w.serial
        let ended = ResultBox<PairingOutcome>()
        task.value = w.sim.executor.start { ended.set(await flow.run(serial: serial)) }
        XCTAssertTrue(w.advance(until: { ended.value != nil }))
        XCTAssertEqual(ended.value, .stopped(at: .r10, reason: PairingWorld.interruptedWarned))
        XCTAssertNil(w.state.syncLatch, "no latch after the cancel")
        XCTAssertEqual(w.notifier.kinds, [], "no notification")
        XCTAssertEqual(w.wizard?.authNoResult, 2, "the +1 persisted before the block stays")
        XCTAssertEqual(w.ring.writes.auths, 2)
        w.ring.onWrite = nil
        XCTAssertEqual(w.run(), .latched(reason: PairingFlow.noResultLatchReason), "the next authentication latches first")
        XCTAssertEqual(w.ring.writes.auths, 2)
    }

    /// Delta review m2 (A28 §7.10): a cancel while R16's page is up starts no R16 session: nothing more
    /// connects, the gate is left once, and the run stops at R16 with the interrupted text.
    func testACancelOnR16sPageStartsNoSession() {
        let w = PairingWorld()
        w.gate.addObserver { active in w.trace.add("gate \(active)") }
        let task = Box<Task<Void, Never>?>(nil)
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            if step == .r16 { task.value?.cancel() }
        }
        let flow = w.flow, serial = w.serial
        let ended = ResultBox<PairingOutcome>()
        task.value = w.sim.executor.start { ended.set(await flow.run(serial: serial)) }
        XCTAssertTrue(w.advance(until: { ended.value != nil }))
        w.settle()
        XCTAssertEqual(ended.value, .stopped(at: .r16, reason: PairingWorld.interruptedWarned))
        XCTAssertEqual(w.engineTransport.calls, 0, "no R16 session")
        XCTAssertFalse(w.trace.lines.contains { $0.hasPrefix("r16: ") })
        XCTAssertEqual(w.trace.lines.filter { $0.hasPrefix("gate ") }, ["gate true", "gate false"])
        XCTAssertFalse(w.ring.connected)
        XCTAssertNotNil(w.wizard, "the wizard stays open for Retry")
    }

    /// Delta review nit (amendment 17 rule 6): a cancel during R7's first connect makes exactly one
    /// `disconnect()` after it: the end of that connection's scope, and none of the exit's own.
    func testACancelDuringR7sFirstConnectMakesOneDisconnect() throws {
        let w = PairingWorld()
        let task = Box<Task<Void, Never>?>(nil)
        let connects = Box(0)
        let mark = Box(0)
        w.wizardTransport.onCall = { _, what in
            guard what == "connect" else { return }
            connects.value += 1
            if connects.value == 2 {   // R5's is the first
                mark.value = w.trace.lines.count
                task.value?.cancel()
            }
        }
        let flow = w.flow, serial = w.serial
        let ended = ResultBox<PairingOutcome>()
        task.value = w.sim.executor.start { ended.set(await flow.run(serial: serial)) }
        XCTAssertTrue(w.advance(until: { ended.value != nil }))
        w.settle()
        XCTAssertEqual(ended.value, .stopped(at: .r7, reason: PairingFlow.interruptedText))
        let after = w.trace.lines.dropFirst(mark.value).filter { $0.hasPrefix("wizard: ") }
        XCTAssertEqual(Array(after), ["wizard: disconnect"])
        XCTAssertNil(w.pairingSerial)
    }

    /// A28 §7.10: a Retry of R16 is a run of its own: it enters the gate again and leaves it once, right after
    /// R16's session and before R17's page.
    func testARetryOfR16EntersAndLeavesTheGateItself() throws {
        let w = PairingWorld()
        w.ring.dropOnFetch = { $0 == 1 }
        w.gate.addObserver { active in w.trace.add("gate \(active)") }
        guard case .stopped(.r16, _) = w.run() else { return XCTFail() }
        XCTAssertEqual(w.trace.lines.filter { $0.hasPrefix("gate ") }, ["gate true", "gate false"])
        let mark = w.trace.lines.count
        XCTAssertEqual(w.run(), .finished)
        let lines = Array(w.trace.lines.dropFirst(mark))
        XCTAssertEqual(lines.filter { $0.hasPrefix("gate ") }, ["gate true", "gate false"])
        XCTAssertLessThan(try XCTUnwrap(lines.firstIndex(of: "gate true")), try XCTUnwrap(lines.firstIndex(of: "show r16")))
        let off = try XCTUnwrap(lines.firstIndex(of: "gate false"))
        XCTAssertLessThan(try XCTUnwrap(lines.lastIndex { $0.hasPrefix("r16: ") }), off)
        XCTAssertLessThan(off, try XCTUnwrap(lines.firstIndex(of: "show r17")))
        XCTAssertEqual(w.log.count(containing: "left the gate"), 2)
    }

    /// T G-5 rule 10: `pairingSerial` is set only through the app's executor hop, and `run` waits for the hop
    /// before it goes on: set at R5's connection, nil at the hand-over before R16, and nil on an exit.
    func testPairingSerialIsSetOnlyThroughTheAppsExecutor() {
        let gateBox = Box<SessionGate?>(nil)
        let hops = Trace()
        let hop: PairingFlow.AppExecutorHop = { body in
            await Task.yield()   // the hop runs later, on another task's turn
            let before = gateBox.value?.pairingSerial
            body()
            hops.add("\(before ?? "nil") -> \(gateBox.value?.pairingSerial ?? "nil")")
        }
        let w = PairingWorld(onAppExecutor: hop)
        gateBox.value = w.gate
        let atR6 = Box<String?>(nil)
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            if step == .r6 { atR6.value = w.pairingSerial }
        }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(hops.lines, ["nil -> \(w.serial)", "\(w.serial) -> nil"])
        XCTAssertEqual(atR6.value, w.serial, "set before R6's page")

        let v = PairingWorld(onAppExecutor: hop)
        gateBox.value = v.gate
        let mark = hops.lines.count
        v.ring.installMode = { _ in .status(0x01) }
        guard case .stopped(.r9, _) = v.run() else { return XCTFail() }
        XCTAssertEqual(Array(hops.lines.dropFirst(mark)), ["nil -> \(v.serial)", "\(v.serial) -> nil"])
        XCTAssertNil(v.pairingSerial)
    }

    /// Rule 8 (A23 §2), the reviewer's MD07: a run that waits behind a gate another call set, and is cancelled
    /// there, is withdrawn and does not call `leavePairing()`. The other call's gate stays set, the observer hears
    /// nothing, no transport call is made, and the run returns the left text.
    func testAWithdrawnRunLeavesAnotherCallsGateSet() {
        let w = PairingWorld()
        let gate = w.gate
        XCTAssertEqual(w.sim.run { await gate.enterPairing() }, .entered)
        w.gate.addObserver { active in w.trace.add("gate \(active)") }
        let flow = w.flow, serial = w.serial
        let ended = ResultBox<PairingOutcome>()
        let task = w.sim.executor.start { ended.set(await flow.run(serial: serial)) }
        XCTAssertTrue(w.advance(until: { !w.owner.pages.isEmpty }))
        XCTAssertTrue(gate.pairingWaits)
        task.cancel()
        XCTAssertTrue(w.advance(until: { ended.value != nil }))
        XCTAssertEqual(ended.value, .stopped(at: .syncWait, reason: PairingFlow.leftText))
        XCTAssertTrue(gate.pairingActive, "the other call's gate stays set")
        XCTAssertFalse(gate.pairingWaits)
        XCTAssertEqual(w.trace.lines.filter { $0.hasPrefix("gate ") }, [], "no observer call")
        XCTAssertEqual(w.log.count(containing: "left the gate"), 0)
        XCTAssertEqual(w.wizardTransport.calls, 0)
        gate.leavePairing()   // the other call's exit
    }

    /// Review MR58: with a pairing for another ring open, `run` refuses before the gate: no observer call, no
    /// page, and it does not wait for a running session.
    func testAnotherRingsOpenPairingIsRefusedBeforeTheGate() {
        let w = PairingWorld()
        w.owner.script["confirmReset"] = [.no]
        guard case .stopped(.r2, _) = w.run() else { return XCTFail() }
        let other = w.addPairedRing(serial: "RING0002", name: "ringB")
        other.latencyMs = 400
        let (bg, _) = w.backgroundEngine(other, tag: "bg-B")
        w.sim.spawn { _ = await bg.runSession(serial: "RING0002") }
        XCTAssertTrue(w.advance(until: { other.connected }))
        w.gate.addObserver { active in w.trace.add("gate \(active)") }
        let pages = w.owner.pages.count
        let flow = w.flow
        let ended = ResultBox<PairingOutcome>()
        w.sim.spawn { ended.set(await flow.run(serial: "RING0003")) }
        w.sim.executor.runUntilIdle()
        XCTAssertEqual(ended.value, .stopped(at: .p1, reason: "A pairing for another ring is open. Finish it first."),
                       "returned at once, while the session runs")
        XCTAssertTrue(w.gate.sessionRunning(serial: "RING0002"))
        w.settle()
        XCTAssertFalse(w.trace.lines.contains { $0.hasPrefix("gate ") }, "the gate was not touched")
        XCTAssertEqual(w.owner.pages.count, pages)
        XCTAssertEqual(w.wizard?.serial, w.serial)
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
