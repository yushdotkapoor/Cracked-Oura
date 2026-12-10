// Schedule and SessionGate (amendment 1 G5-1, amendment 3 C3-G5, amendment 14 G-5, amendment 15 G-5).

import RingCore
import XCTest

/// A new ring entry as R12 creates it (C3-G3): every number 0 except `last_evidence_ms`, every flag false
/// except `registration_pending`.
func newRingState(peripheralId: String = "P-1", lastEvidenceMs: UInt64 = 0, registrationPending: Bool = false) -> RingState {
    RingState(peripheralId: peripheralId, hardwareId: "HW5TEST", firmware: "3.4.3", bootloader: "1.0.1", api: "2.0.0",
              cursorMs: 0, marker: nil, fetchBackMs: 0, ffAtTop: false, clockRecordKnown: false, ownClockMissed: false,
              replaying: false, unreachableSuspected: false, lastEvidenceMs: lastEvidenceMs, lastNewDataMs: 0,
              lastDrainMs: 0, nextAttemptMs: 0, retryStep: 0, damagedStreak: 0, authFailStreak: 0,
              registrationPending: registrationPending, verificationPending: false)
}

func emptyAppState() -> AppState {
    AppState(v: 1, rings: [:], outbox: [], tzLog: [], lastTz: nil, rejectionsInARow: 0, syncLatch: nil,
             uploadPause: nil, drainPause: nil, wizard: nil)
}

func wizardState(serial: String, reconnectOk: Bool) -> WizardState {
    WizardState(serial: serial, part: "reset", keySha256: nil, escrowConfirmed: true, offlineCopyConfirmed: true,
                ownerResetConfirmed: true, peripheralId: "P-1", hardwareId: nil, firmware: nil, bootloader: nil, api: nil,
                promptSeen: true, probeClass: "r02", bondProven: true, resetEvidence: "A", installState: .acked,
                installAttempts: 1, installAckInferred: false, authOk: true, verifiedReported: false,
                reconnectOk: reconnectOk, bundlingApproved: false)
}

final class DrainScheduleTests: XCTestCase {
    let serial = "RING0001"
    let hour: UInt64 = 3_600_000
    let minute: UInt64 = 60_000

    private func state(wizard: WizardState? = nil) -> AppState {
        var s = emptyAppState()
        s.rings[serial] = newRingState()
        s.wizard = wizard
        return s
    }

    /// The four cases of amendment 14 G-5.
    func testPairedForTheFourCases() {
        XCTAssertTrue(Schedule.paired(state(), serial: serial), "no wizard")
        XCTAssertFalse(Schedule.paired(state(wizard: wizardState(serial: serial, reconnectOk: false)), serial: serial),
                       "its own wizard before the reconnect test passed")
        XCTAssertTrue(Schedule.paired(state(wizard: wizardState(serial: serial, reconnectOk: true)), serial: serial),
                      "its own wizard after R12 (R13 to R17)")
        XCTAssertTrue(Schedule.paired(state(wizard: wizardState(serial: "OTHER0002", reconnectOk: false)), serial: serial),
                      "a wizard for another ring")
        XCTAssertFalse(Schedule.paired(emptyAppState(), serial: serial), "no entry")
        var other = emptyAppState()
        other.rings["OTHER0002"] = newRingState()
        XCTAssertFalse(Schedule.paired(other, serial: serial), "only another ring has an entry")
    }

    /// m-D8: a `next_attempt_ms` further ahead than any delay the schedule sets (3 hours) comes from a phone
    /// clock corrected backwards. It counts as due, so the sync does not wait for the size of the jump; the
    /// longest real delay still waits. The background's timer and refresh task use the same bound.
    func testANextAttemptBeyondTheLongestDelayIsDue() {
        let now = 1_800_000_000_000 as UInt64
        var s = state()
        s.rings[serial]!.nextAttemptMs = now + 30 * 24 * hour
        XCTAssertTrue(Schedule.due(s, serial: serial, nowMs: now), "30 days ahead")
        XCTAssertEqual(Schedule.waitMs(s.rings[serial]!, nowMs: now), 0)
        s.rings[serial]!.nextAttemptMs = now + 3 * hour + 1
        XCTAssertTrue(Schedule.due(s, serial: serial, nowMs: now))
        s.rings[serial]!.nextAttemptMs = now + 3 * hour
        XCTAssertFalse(Schedule.due(s, serial: serial, nowMs: now), "an ok sync's 3 hours")
        XCTAssertEqual(Schedule.waitMs(s.rings[serial]!, nowMs: now), 3 * hour)
        s.rings[serial]!.nextAttemptMs = .max
        XCTAssertTrue(Schedule.due(s, serial: serial, nowMs: now))
        s.syncLatch = Pause(reason: "x", atMs: 1)
        XCTAssertFalse(Schedule.due(s, serial: serial, nowMs: now), "the latch still holds")
    }

    /// m-D8's bound holds no real delay: every next attempt the schedule sets (an ok sync, each step of the
    /// back-off up to well past its last, a failed connect) is at most 3 hours ahead and is not due at once.
    func testEveryDelayTheScheduleSetsIsWithinTheBound() {
        let now = 1_800_000_000_000 as UInt64
        var s = state()
        func check(_ what: String) {
            let ahead = s.rings[serial]!.nextAttemptMs - now
            XCTAssertTrue(ahead > 0 && ahead <= 3 * hour, "\(what): \(ahead) ms")
            XCTAssertFalse(Schedule.due(s, serial: serial, nowMs: now), what)
            XCTAssertEqual(Schedule.waitMs(s.rings[serial]!, nowMs: now), ahead, what)
        }
        Schedule.afterSession(&s.rings[serial]!, outcome: .ok, nowMs: now)
        check("ok")
        for step in 1 ... 10 {
            Schedule.afterSession(&s.rings[serial]!, outcome: .error(reason: "x"), nowMs: now)
            check("error \(step)")
        }
        s.rings[serial]!.retryStep = 0
        for step in 1 ... 10 {
            Schedule.afterConnectFailure(&s.rings[serial]!, nowMs: now)
            check("failed connect \(step)")
        }
    }

    func testDueNeedsPairedNoLatchNoDrainPauseAndTheTime() {
        var s = state()
        s.rings[serial]!.nextAttemptMs = 10 * hour
        XCTAssertFalse(Schedule.due(s, serial: serial, nowMs: 10 * hour - 1))
        XCTAssertTrue(Schedule.due(s, serial: serial, nowMs: 10 * hour))
        XCTAssertTrue(Schedule.due(s, serial: serial, nowMs: 11 * hour))

        var latched = s
        latched.syncLatch = Pause(reason: "authentication refused", atMs: 1)
        XCTAssertFalse(Schedule.due(latched, serial: serial, nowMs: 11 * hour))
        for reason in ["outbox_full", "damaged"] {
            var paused = s
            paused.drainPause = Pause(reason: reason, atMs: 1)
            XCTAssertFalse(Schedule.due(paused, serial: serial, nowMs: 11 * hour), reason)
        }
        var wizard = s
        wizard.wizard = wizardState(serial: serial, reconnectOk: false)
        XCTAssertFalse(Schedule.due(wizard, serial: serial, nowMs: 11 * hour), "not paired")
        XCTAssertFalse(Schedule.due(s, serial: "OTHER0002", nowMs: 11 * hour), "no entry")

        // Neither an upload pause nor registration pending changes it (a1 G5-1).
        var uploads = s
        uploads.uploadPause = Pause(reason: "bad_token", atMs: 1)
        uploads.rings[serial]!.registrationPending = true
        XCTAssertTrue(Schedule.due(uploads, serial: serial, nowMs: 11 * hour))
    }

    func testAfterSessionOkWaitsThreeHoursAndResetsTheBackOff() {
        var ring = newRingState()
        ring.retryStep = 4
        Schedule.afterSession(&ring, outcome: .ok, nowMs: 100 * hour)
        XCTAssertEqual(ring.nextAttemptMs, 103 * hour)
        XCTAssertEqual(ring.retryStep, 0)
    }

    /// Errors step through 1, 5, 15, 60 minutes and then 3 hours; counting the first attempt, at most five
    /// attempts fall in the first 81 minutes (C3-G5).
    func testErrorsStepThroughTheDelays() {
        var ring = newRingState()
        var now: UInt64 = 0
        var attempts: [UInt64] = [0]
        var delays: [UInt64] = []
        for _ in 0 ..< 8 {
            Schedule.afterSession(&ring, outcome: .error(reason: "link lost"), nowMs: now)
            delays.append(ring.nextAttemptMs - now)
            now = ring.nextAttemptMs
            attempts.append(now)
        }
        XCTAssertEqual(delays, [1, 5, 15, 60, 180, 180, 180, 180].map { $0 * minute })
        XCTAssertEqual(Array(attempts.prefix(5)), [0, 1, 6, 21, 81].map { $0 * minute })
        XCTAssertEqual(attempts.filter { $0 <= 81 * minute }.count, 5)
        // An ok resets the ladder: the next error waits 1 minute again.
        Schedule.afterSession(&ring, outcome: .ok, nowMs: now)
        Schedule.afterSession(&ring, outcome: .error(reason: "x"), nowMs: now)
        XCTAssertEqual(ring.nextAttemptMs, now + minute)
    }

    func testSkippedAndLatchedChangeNothing() {
        var ring = newRingState()
        ring.retryStep = 2
        ring.nextAttemptMs = 77
        let before = ring
        for reason: SkipReason in [.gateHeld, .pairingWaits, .alreadyRunning, .other] {
            Schedule.afterSession(&ring, outcome: .skipped(reason), nowMs: 5 * hour)
        }
        Schedule.afterSession(&ring, outcome: .latched(reason: "x"), nowMs: 5 * hour)
        XCTAssertEqual(ring, before)
    }

    func testAConnectFailureCountsAsAnError() {
        var a = newRingState()
        var b = newRingState()
        for step in 0 ..< 6 {
            Schedule.afterConnectFailure(&a, nowMs: UInt64(step) * hour)
            Schedule.afterSession(&b, outcome: .error(reason: "connect failed"), nowMs: UInt64(step) * hour)
            XCTAssertEqual(a, b)
        }
    }

    /// The back-off survives a restart because both fields are in state.json: they round-trip through the
    /// encoded form.
    func testTheBackOffFieldsRoundTripThroughStateJSON() throws {
        var s = state()
        Schedule.afterSession(&s.rings[serial]!, outcome: .error(reason: "x"), nowMs: 0)
        Schedule.afterSession(&s.rings[serial]!, outcome: .error(reason: "x"), nowMs: minute)
        let decoded = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(decoded.rings[serial]!.retryStep, 2)
        XCTAssertEqual(decoded.rings[serial]!.nextAttemptMs, 6 * minute)
        var ring = decoded.rings[serial]!
        Schedule.afterSession(&ring, outcome: .error(reason: "x"), nowMs: 6 * minute)
        XCTAssertEqual(ring.nextAttemptMs, 21 * minute, "the ladder continues after the restart")
    }

    func testNoOverflowNearTheEndOfTime() {
        var ring = newRingState()
        Schedule.afterSession(&ring, outcome: .ok, nowMs: .max - 5)
        XCTAssertEqual(ring.nextAttemptMs, .max)
        ring.retryStep = .max
        Schedule.afterSession(&ring, outcome: .error(reason: "x"), nowMs: .max)
        XCTAssertEqual(ring.nextAttemptMs, .max)
        XCTAssertEqual(ring.retryStep, 5)
    }

    func testTheGate() {
        let gate = SessionGate()
        XCTAssertFalse(gate.pairingActive)
        let returned: Bool? = Sim(nowMs: 0).run { await gate.enterPairing(); return true }
        XCTAssertEqual(returned, true, "nothing runs: it returns at once")
        XCTAssertTrue(gate.pairingActive)
        gate.leavePairing()
        XCTAssertFalse(gate.pairingActive)
        XCTAssertEqual(RECONNECT_POLICY, .disconnectAfterSync)
    }
}
