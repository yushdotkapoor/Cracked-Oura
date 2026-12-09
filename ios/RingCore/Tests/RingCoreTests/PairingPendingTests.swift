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
        XCTAssertEqual(w.server.verified.map(\.offline), [true])
        XCTAssertEqual(Array(w.server.calls.dropFirst(serverCalls)), ["markKeyVerified"])
        XCTAssertEqual(w.ring.totalCalls, ringCalls)
    }

    /// R11 failing with the wizard still open (R12 then failed): `retryPending` reports the verification from
    /// the wizard's state and sets `verified_reported`; the next run does not call R11 again.
    func testRetryPendingReportsTheVerificationOfAnOpenWizard() {
        let w = PairingWorld()
        w.server.unreachable = ["markKeyVerified"]
        w.ring.connectFails = { $0 == 3 }
        XCTAssertEqual(w.run(), .stopped(at: .r12, reason: PairingFlow.reconnectFailureText))
        XCTAssertEqual(w.wizard?.authOk, true)
        XCTAssertEqual(w.wizard?.verifiedReported, false)

        w.server.unreachable = []
        let ringCalls = w.ring.totalCalls
        retryPending(w)
        XCTAssertEqual(w.wizard?.verifiedReported, true)
        XCTAssertEqual(w.server.verified.count, 1)
        XCTAssertEqual(w.ring.totalCalls, ringCalls)

        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.server.calls.filter { $0 == "markKeyVerified" }.count, 2, "the failed R11 and the retry; none after")
        XCTAssertFalse(w.state.rings[w.serial]!.verificationPending, "R12 copies verified_reported")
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
    /// still set, and nothing left sleeping.
    func testRetryPendingGivesUpAfter10Seconds() {
        let w = PairingWorld()
        w.server.unreachable = ["register", "markKeyVerified"]
        XCTAssertEqual(w.run(), .finished)
        w.server.unreachable = []
        w.server.hang = ["markKeyVerified"]
        let start = w.now
        retryPending(w)
        XCTAssertEqual(w.now - start, PairingFlow.retryPendingBoundMs)
        XCTAssertTrue(w.state.rings[w.serial]!.verificationPending)
        XCTAssertTrue(w.state.rings[w.serial]!.registrationPending, "the registration after it never started")
        XCTAssertEqual(w.sim.clock.sleeping, 0)
        XCTAssertEqual(w.log.count(containing: "pending retries gave up after 10 s"), 1)
        XCTAssertFalse(w.server.calls.suffix(1).contains("register"), "no call starts after giving up")

        // The registration itself hangs.
        let v = PairingWorld()
        v.server.unreachable = ["register"]
        XCTAssertEqual(v.run(), .finished)
        v.server.unreachable = []
        v.server.hang = ["register"]
        let vStart = v.now
        retryPending(v)
        XCTAssertEqual(v.now - vStart, PairingFlow.retryPendingBoundMs)
        XCTAssertTrue(v.state.rings[v.serial]!.registrationPending)
        XCTAssertEqual(v.sim.clock.sleeping, 0)
    }
}
