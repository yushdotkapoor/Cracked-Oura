// R11 and R15 when the server does not answer, and `retryPending` (amendment 1 G1-2, amendment 3 C3-G3,
// C3-G4, C3-G5): the pairing goes on, the ring's entry keeps `verification_pending` or
// `registration_pending`, no batch of an unregistered ring is uploaded, and `retryPending` clears the flags
// on success without touching the ring and gives up after 10 s.

import XCTest
@testable import RingCore

final class PairingPendingTests: XCTestCase {
    private func retryPending(_ w: PairingWorld) {
        let flow = w.flow, serial = w.serial
        let ended: Bool? = w.sim.run {
            await flow.retryPending(serial: serial)
            return true
        }
        XCTAssertEqual(ended, true)
    }

    /// R15 failing (no answer, 409 `another_ring_active`, 500) still reaches R16 and R17: the ring is drained,
    /// its entry keeps `registration_pending`, and no batch of it is uploadable. `retryPending` then clears the
    /// flag on a 200, writes no frame to the transport, and the batches become uploadable.
    func testR15FailingReachesR16AndRetryPendingClearsItOn200() {
        let cases: [(String, (FakeServer) -> Void)] = [
            ("unreachable", { $0.unreachable = ["register"] }),
            ("409 another_ring_active", { $0.failures["register"] = ServerError(status: 409, code: "another_ring_active", retryAfter: nil) }),
            ("500", { $0.failures["register"] = ServerError(status: 500, code: nil, retryAfter: nil) }),
        ]
        for (name, fail) in cases {
            let w = PairingWorld()
            fail(w.server)
            XCTAssertEqual(w.run(), .finished, name)
            XCTAssertEqual(Array(w.owner.shown.suffix(3)), [.r15, .r16, .r17], name)
            let entry = w.state.rings[w.serial]!
            XCTAssertTrue(entry.registrationPending, name)
            XCTAssertGreaterThan(entry.lastDrainMs, 0, "\(name): R16 drained the ring")
            XCTAssertFalse(w.state.outbox.isEmpty, name)
            XCTAssertTrue(try w.store.uploadable(nowMs: w.now).isEmpty, "\(name): nothing of an unregistered ring is uploaded")

            w.server.unreachable = []
            w.server.failures = [:]
            let ringCalls = w.ring.totalCalls
            let serverCalls = w.server.calls.count
            retryPending(w)
            XCTAssertFalse(w.state.rings[w.serial]!.registrationPending, name)
            XCTAssertEqual(w.ring.totalCalls, ringCalls, "\(name): no frame, no connect")
            XCTAssertEqual(Array(w.server.calls.dropFirst(serverCalls)), ["register"], name)
            XCTAssertEqual(w.server.registrations.last?.hardwareId, "HW5TEST", name)
            XCTAssertEqual(w.server.registrations.last?.firmware, "3.4.3", name)
            XCTAssertFalse(try w.store.uploadable(nowMs: w.now).isEmpty, "\(name): the batches are uploadable now")
        }
    }

    /// A 403 `ring_not_registered` pauses uploads and sets `registration_pending`; the R15 retry's 200 clears
    /// both, and the batches are uploadable again. An upload pause with another reason stays.
    func testR15On200ClearsTheRingNotRegisteredPauseOnly() throws {
        for (code, cleared) in [("ring_not_registered", true), ("ring_not_authorised", false)] {
            let w = PairingWorld()
            XCTAssertEqual(w.run(), .finished, code)
            let batch = try XCTUnwrap(w.state.outbox.first?.batchId, code)
            let paused = try w.store.recordUploadResult(batchId: batch, action: uploadAction(status: 403, code: code, retryAfter: nil),
                                                        newCount: nil, nowMs: w.now)
            XCTAssertEqual(paused.uploadPause?.reason, code)
            try w.store.update { $0.rings[w.serial]?.registrationPending = true }   // so that the retry registers
            retryPending(w)
            XCTAssertFalse(w.state.rings[w.serial]!.registrationPending, code)
            XCTAssertEqual(w.state.uploadPause == nil, cleared, code)
            XCTAssertEqual(try w.store.uploadable(nowMs: w.now).isEmpty, !cleared, code)
        }
    }

    /// A failing retry leaves the flag set and touches no ring.
    func testAFailingRetryLeavesRegistrationPending() {
        let w = PairingWorld()
        w.server.unreachable = ["register"]
        XCTAssertEqual(w.run(), .finished)
        let ringCalls = w.ring.totalCalls
        retryPending(w)
        XCTAssertTrue(w.state.rings[w.serial]!.registrationPending)
        XCTAssertEqual(w.ring.totalCalls, ringCalls)
    }

    /// R11 failing: the pairing goes on; the entry keeps `verification_pending`; `retryPending` sends
    /// `PUT key/verified` with the key's hash and clears it on 204, with no ring traffic.
    func testR11FailingLeavesVerificationPendingAndRetryPendingClearsIt() {
        let w = PairingWorld()
        w.server.unreachable = ["markKeyVerified"]
        XCTAssertEqual(w.run(), .finished)
        XCTAssertTrue(w.state.rings[w.serial]!.verificationPending)
        XCTAssertFalse(w.state.rings[w.serial]!.registrationPending)
        XCTAssertTrue(w.server.verified.isEmpty)

        w.server.unreachable = []
        let ringCalls = w.ring.totalCalls
        let serverCalls = w.server.calls.count
        retryPending(w)
        XCTAssertFalse(w.state.rings[w.serial]!.verificationPending)
        XCTAssertEqual(w.server.verified.map(\.keySha256), [KeyHash.sha256Hex(key: w.key!, digest: TestSHA256())])
        XCTAssertNil(w.state.rings[w.serial]!.offlineCopyConfirmed, "a first pairing's entry: P4 confirmed the copy")
        XCTAssertEqual(w.server.verified.map(\.offline), [true])
        XCTAssertEqual(Array(w.server.calls.dropFirst(serverCalls)), ["markKeyVerified"])
        XCTAssertEqual(w.ring.totalCalls, ringCalls)
    }

    /// Review m2: R11 failing with the wizard still open and R12 not passed: `retryPending` makes no server
    /// call; the next run reports the verification at R11 ("retried at every launch", v3 R11) and finishes.
    func testRetryPendingWaitsForR12OfAnOpenWizardWhoseR11Failed() {
        let w = PairingWorld()
        w.server.unreachable = ["markKeyVerified"]
        w.ring.connectFails = { $0 == 3 }
        XCTAssertEqual(w.run(), .stopped(at: .r12, reason: PairingFlow.reconnectFailureText))
        XCTAssertEqual(w.wizard?.authOk, true)
        XCTAssertEqual(w.wizard?.verifiedReported, false)

        w.server.unreachable = []
        let ringCalls = w.ring.totalCalls
        let serverCalls = w.server.calls.count
        retryPending(w)
        XCTAssertEqual(w.server.calls.count, serverCalls)
        XCTAssertEqual(w.wizard?.verifiedReported, false)
        XCTAssertEqual(w.ring.totalCalls, ringCalls)
        XCTAssertEqual(w.log.count(containing: "pending retries skipped"), 1)

        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.shown(from: from).first, .r11)
        XCTAssertEqual(w.server.verified.count, 1, "the run's R11")
        XCTAssertEqual(w.server.calls.filter { $0 == "markKeyVerified" }.count, 2, "the failed R11 and the run's; none after")
        XCTAssertFalse(w.state.rings[w.serial]!.verificationPending, "R12 copies verified_reported")
    }

    /// Review m2 (the reviewer's R6): a pairing of a serial that has an entry from an earlier pairing, with
    /// both retries pending, stopped before R10 passed. `retryPending` acts on neither the old entry nor the
    /// wizard: no server call. After R12 has replaced the entry the retries run again.
    func testRetryPendingIgnoresAnOldEntryWhileTheSameSerialIsPairedAgain() {
        let w = PairingWorld()
        w.ring.authMode = { $0 == 1 ? .silence : .normal }
        guard case .stopped(.r10, _) = w.run() else { return XCTFail() }
        try! w.store.update { s in
            var r = newRingState(peripheralId: "OLD", lastEvidenceMs: 1, registrationPending: true)
            r.verificationPending = true
            s.rings[w.serial] = r
        }
        let serverCalls = w.server.calls.count
        retryPending(w)
        XCTAssertEqual(Array(w.server.calls.dropFirst(serverCalls)), [])
        XCTAssertTrue(w.server.verified.isEmpty)
        XCTAssertTrue(w.server.registrations.isEmpty)
        XCTAssertEqual(w.state.rings[w.serial]?.peripheralId, "OLD")

        // R12 replaces the entry and R15 registers. With R15 failing, the retry registers the new entry.
        w.server.unreachable = ["register"]
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.state.rings[w.serial]?.peripheralId, w.peripheralId)
        XCTAssertEqual(w.state.rings[w.serial]?.registrationPending, true)
        w.server.unreachable = []
        retryPending(w)
        XCTAssertEqual(w.state.rings[w.serial]?.registrationPending, false)
    }

    /// Before R10 has passed nothing is reported: `PUT key/verified` waits for the ring's own proof.
    func testRetryPendingReportsNothingBeforeR10() {
        let w = PairingWorld()
        w.ring.authMode = { $0 == 1 ? .silence : .normal }
        guard case .stopped(.r10, _) = w.run() else { return XCTFail() }
        let serverCalls = w.server.calls.count
        retryPending(w)
        XCTAssertEqual(w.server.calls.count, serverCalls)
    }

    /// With nothing pending `retryPending` makes no call at all.
    func testRetryPendingWithNothingPendingCallsNothing() {
        let w = PairingWorld()
        XCTAssertEqual(w.run(), .finished)
        let ringCalls = w.ring.totalCalls
        let serverCalls = w.server.calls.count
        retryPending(w)
        XCTAssertEqual(w.server.calls.count, serverCalls)
        XCTAssertEqual(w.ring.totalCalls, ringCalls)
    }

    /// A server that never answers: `retryPending` returns after 10 s, the call in flight cancelled, the flag
    /// still set, and nothing left sleeping. It registers before it verifies (amendment 29 §6.2).
    func testRetryPendingGivesUpAfter10Seconds() {
        let w = PairingWorld()
        w.server.unreachable = ["register", "markKeyVerified"]
        XCTAssertEqual(w.run(), .finished)
        w.server.unreachable = []
        w.server.hang = ["register"]
        let start = w.now
        let calls = w.server.calls.count
        retryPending(w)
        XCTAssertEqual(w.now - start, PairingFlow.retryPendingBoundMs)
        XCTAssertTrue(w.state.rings[w.serial]!.registrationPending)
        XCTAssertTrue(w.state.rings[w.serial]!.verificationPending, "the verification after it never started")
        XCTAssertEqual(w.sim.clock.sleeping, 0)
        XCTAssertEqual(w.log.count(containing: "pending retries gave up after 10 s"), 1)
        XCTAssertEqual(Array(w.server.calls.dropFirst(calls)), ["register"], "no call starts after giving up")

        // The verification itself hangs, after the registration's 200.
        let v = PairingWorld()
        v.server.unreachable = ["register", "markKeyVerified"]
        XCTAssertEqual(v.run(), .finished)
        v.server.unreachable = []
        v.server.hang = ["markKeyVerified"]
        let vStart = v.now
        retryPending(v)
        XCTAssertEqual(v.now - vStart, PairingFlow.retryPendingBoundMs)
        XCTAssertFalse(v.state.rings[v.serial]!.registrationPending)
        XCTAssertTrue(v.state.rings[v.serial]!.verificationPending)
        XCTAssertEqual(v.sim.clock.sleeping, 0)
    }

    /// Amendment 29 §6.2: with both pending, `retryPending` registers first, then verifies: verifying first
    /// would set the server's `verified_at` and void the start hint.
    func testRetryPendingRegistersBeforeItVerifies() {
        let w = PairingWorld()
        w.server.unreachable = ["register", "markKeyVerified"]
        XCTAssertEqual(w.run(), .finished)
        w.server.unreachable = []
        let calls = w.server.calls.count
        retryPending(w)
        XCTAssertEqual(Array(w.server.calls.dropFirst(calls)), ["register", "markKeyVerified"])
        XCTAssertFalse(w.state.rings[w.serial]!.registrationPending)
        XCTAssertFalse(w.state.rings[w.serial]!.verificationPending)
    }

    /// Audit 1 D-1: a registration that fails in the retry (no answer, 409, 503) stops the retry before it
    /// verifies, so the server's `verified_at` stays unset and the next registration's start hint still counts.
    func testRetryPendingDoesNotVerifyAfterAFailedRegistration() {
        let cases: [(String, (FakeServer) -> Void)] = [
            ("unreachable", { $0.unreachable = ["register"] }),
            ("409 another_ring_active", { $0.failures["register"] = ServerError(status: 409, code: "another_ring_active", retryAfter: nil) }),
            ("503 busy", { $0.failures["register"] = ServerError(status: 503, code: "busy", retryAfter: nil) }),
        ]
        for (name, fail) in cases {
            let w = PairingWorld()
            w.server.unreachable = ["register", "markKeyVerified"]
            XCTAssertEqual(w.run(), .finished, name)
            w.server.unreachable = []
            fail(w.server)
            let calls = w.server.calls.count
            retryPending(w)
            XCTAssertEqual(Array(w.server.calls.dropFirst(calls)), ["register"], name)
            XCTAssertTrue(w.state.rings[w.serial]!.registrationPending, name)
            XCTAssertTrue(w.state.rings[w.serial]!.verificationPending, name)
            XCTAssertTrue(w.server.verified.isEmpty, name)
        }
    }
}
