// The START and END rows of the drain table (C3-G2; amendment 14 G-2 and G-5; amendment 15 G-5 as ruled by
// the Project Agent, S1): a session skipped while the wizard holds the gate never touches the transport,
// one skipped for any other reason disconnects once and does nothing else; the connect bound, the gate,
// the schedule applied once.

import XCTest
@testable import RingCore

extension DrainWorld {
    func marker(of r: SimRing.Stored) -> Marker {
        Marker(tag: r.tag, ringMs: r.ringMs, bodySha256: KeyHash.sha256Hex(key: r.body, digest: TestSHA256()))
    }
}

final class DrainStartTests: XCTestCase {
    private let minute: UInt64 = 60_000

    /// A skipped session: a START row's skip makes one disconnect and no other transport call (ruling S1),
    /// the gate's refusal no call at all (amendment 17 G-5 rule 1); the schedule unchanged.
    private func assertSkipped(_ w: DrainWorld, gate: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
        let before = try? w.store.read().rings[w.serial]
        XCTAssertEqual(w.session(file: file, line: line), .skipped(gate ? .gateHeld : .other), file: file, line: line)
        XCTAssertEqual(w.ring.connectCalls, 0, "connect", file: file, line: line)
        XCTAssertEqual(w.ring.disconnectCalls, gate ? 0 : 1, "disconnect", file: file, line: line)
        XCTAssertEqual(w.ring.writeCalls, 0, "write", file: file, line: line)
        XCTAssertEqual(w.ring.notificationCalls, 0, "notifications", file: file, line: line)
        XCTAssertEqual(try? w.store.read().rings[w.serial], before, "the schedule changed", file: file, line: line)
    }

    func testUnreadableStateIsSkipped() {
        let w = DrainWorld()
        w.files.seed("/app/state.json", Array("{\"v\":2}".utf8))
        XCTAssertEqual(w.session(), .skipped(.other))
        XCTAssertEqual(w.ring.events, ["disconnect"])
        XCTAssertEqual(w.files.contents("/app/state.json"), Array("{\"v\":2}".utf8), "nothing written")
    }

    func testUnreadableKeyIsSkipped() {
        let w = DrainWorld()
        w.keys.locked = true
        w.files.clearOperations()
        assertSkipped(w)
        XCTAssertEqual(w.files.operations, [], "a key that cannot be read changes nothing")
    }

    func testMissingRingEntryIsSkipped() {
        let v = DrainWorld()
        try! v.store.update { $0.rings = [:] }
        XCTAssertEqual(v.session(), .skipped(.other))
        XCTAssertEqual(v.ring.events, ["disconnect"])
    }

    /// critic-signing-identity-keychain-4: a ring key absent from the key store is not skipped silently.
    /// START disconnects once, as a skip does, and sets the latch with its notification; the schedule is
    /// unchanged and the ring is no longer due, so no arming moment connects again. A latch set before stays
    /// as it was, and the session is a plain skip.
    func testAMissingKeyLatches() {
        let w = DrainWorld()
        w.keys.remove(serial: w.serial)
        let before = w.ringState
        XCTAssertTrue(Schedule.due(w.state, serial: w.serial, nowMs: w.now))
        XCTAssertEqual(w.session(), .latched(reason: "this ring's key is not on this phone"))
        XCTAssertEqual(w.ring.events, ["disconnect"])
        XCTAssertEqual(w.ring.connectCalls + w.ring.writeCalls, 0)
        XCTAssertEqual(w.state.syncLatch?.reason, "this ring's key is not on this phone")
        XCTAssertEqual(w.notifier.kinds, ["sync_latch"])
        XCTAssertEqual(w.ringState, before, "the schedule unchanged")
        XCTAssertFalse(Schedule.due(w.state, serial: w.serial, nowMs: w.now))

        let v = DrainWorld()
        v.keys.remove(serial: v.serial)
        try! v.store.update { $0.syncLatch = Pause(reason: "x", atMs: 1) }
        assertSkipped(v)
        XCTAssertEqual(v.state.syncLatch, Pause(reason: "x", atMs: 1))
        XCTAssertEqual(v.notifier.kinds, [])
    }

    /// v3:1338: the battery of the session's `0c 00` reply is kept in the ring's entry at END, for the status
    /// screen; a session the ring sends no battery reply in keeps the last one.
    func testTheBatteryReplyIsKeptAtEnd() throws {
        let w = DrainWorld()
        w.ring.add(3)
        XCTAssertNil(w.ringState.batteryPercent)
        let start = w.now
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ringState.batteryPercent, 0x50)
        let at = try XCTUnwrap(w.ringState.batteryAtMs)
        XCTAssertTrue(at >= start && at <= w.now)
        w.ring.batteryMode = .silence
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ringState.batteryPercent, 0x50)
        XCTAssertEqual(w.ringState.batteryAtMs, at)
    }

    func testLatchIsSkipped() {
        let w = DrainWorld()
        try! w.store.update { $0.syncLatch = Pause(reason: "x", atMs: 1) }
        assertSkipped(w)
    }

    func testDrainPauseIsSkipped() {
        let w = DrainWorld()
        try! w.store.update { $0.drainPause = Pause(reason: StateStore.pauseDamaged, atMs: 1) }
        assertSkipped(w)
    }

    func testFullOutboxSetsTheDrainPauseAtStartAndSkips() {
        let w = DrainWorld()
        w.files.seed("/app/Outbox/x.orb", size: Int(StateStore.outboxLimitBytes))
        assertSkipped(w)
        XCTAssertEqual(w.state.drainPause?.reason, StateStore.pauseOutboxFull)
        XCTAssertEqual(w.notifier.kinds, ["drain_pause"])
        try! w.files.remove("/app/Outbox/x.orb")
        XCTAssertEqual(w.session(), .ok, "refreshOutboxPause clears the outbox pause at the next START")
        XCTAssertNil(w.state.drainPause)
    }

    func testGateSkipsAndTheWizardsOwnSessionRuns() {
        let w = DrainWorld()
        w.ring.add(3)
        w.enterPairing()
        assertSkipped(w, gate: true)
        XCTAssertEqual(w.session(fromPairing: true), .ok)
        XCTAssertEqual(w.ring.connectCalls, 1)
        w.gate.leavePairing()
        XCTAssertEqual(w.session(), .ok)
    }

    func testConnectThatThrowsEndsInErrorAndStepsTheScheduleBackOnce() {
        let w = DrainWorld()
        w.ring.connectMode = .fail
        XCTAssertEqual(w.session(), .error(reason: "connect failed"))
        XCTAssertEqual(w.ring.events, ["connect", "disconnect"])
        XCTAssertEqual(w.ringState.retryStep, 1)
        XCTAssertEqual(w.ringState.nextAttemptMs, w.now + minute)
    }

    func testConnectBoundIs30Seconds() {
        let w = DrainWorld()
        w.ring.connectMode = .hang
        let start = w.now
        XCTAssertEqual(w.session(), .error(reason: "connect timed out"))
        XCTAssertEqual(w.now - start, 30_000)
        XCTAssertEqual(w.ring.events, ["connect", "disconnect"])
        XCTAssertEqual(w.ring.writeCalls, 0)
    }

    func testEverySessionHasANewIdAndTheFinalBatch() {
        let w = DrainWorld()
        w.ring.add(2)
        w.session()
        w.ring.add(2)
        w.session()
        let ids = Set(w.batches().map { $0.session["id"] as! String })
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(w.batches().filter(\.isFinal).count, 2)
    }

    func testOneSessionAtATime() {
        let w = DrainWorld()
        w.ring.add(5)
        let engine = w.engine, serial = w.serial
        let outcomes = w.sim.run { () -> [SessionOutcome] in
            async let a = engine.runSession(serial: serial)
            async let b = engine.runSession(serial: serial)
            return await [a, b]
        }
        XCTAssertEqual(outcomes?.filter { $0 == .skipped(.alreadyRunning) }.count, 1)
        XCTAssertEqual(outcomes?.filter { $0 == .ok }.count, 1)
        XCTAssertEqual(w.ring.connectCalls, 1)
    }

    func testTheZoneIsRecordedAndCarriedByEveryBatch() {
        let w = DrainWorld()
        w.zone.zone = ("America/St_Johns", -12600)
        w.ring.add(3)
        w.session()
        let tz = w.state.tzLog
        XCTAssertEqual(tz.map(\.tz), ["America/St_Johns"])
        for batch in w.batches() {
            XCTAssertEqual((batch.header["tz_log"] as! [[String: Any]]).count, 1)
            XCTAssertEqual((batch.header["phone"] as! [String: Any])["tz"] as? String, "America/St_Johns")
        }
        XCTAssertEqual(w.state.outbox.map(\.tzAtMs), [[tz[0].atMs], [tz[0].atMs]])
        w.session()
        XCTAssertEqual(w.state.tzLog.count, 1, "an unchanged zone adds no entry")
    }

    func testEndAppliesTheScheduleOnce() {
        let w = DrainWorld()
        w.ring.add(1)
        w.setRing { $0.retryStep = 3 }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ringState.retryStep, 0)
        XCTAssertEqual(w.ringState.nextAttemptMs, w.now + 3 * 60 * minute)
        w.ring.nonceMode = .silence
        XCTAssertEqual(w.session(), .error(reason: "no nonce"))
        XCTAssertEqual(w.ringState.retryStep, 1, "one error is one step")
        XCTAssertEqual(w.ringState.nextAttemptMs, w.now + minute)
        w.ring.authMode = .result(0x01)
        w.ring.nonceMode = .ok
        let before = w.ringState
        XCTAssertEqual(w.session(), .latched(reason: "authentication refused (result 01)"))
        XCTAssertEqual(w.ringState.retryStep, before.retryStep, "a latch leaves the schedule")
        XCTAssertEqual(w.ringState.nextAttemptMs, before.nextAttemptMs)
    }
}
