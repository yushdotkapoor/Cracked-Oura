// "Start over" (amendment 1 G1-2, amendment 3 C3-G4: to R2 after a refusal, a `KEYED` probe at R6 or R8,
// or a failed R10, while `install_sent_before` is false, amendment 28 §3.1; to R5 otherwise) and the app
// killed at every step (v3 G1's interruption table).

import XCTest
@testable import RingCore

final class PairingRecoveryTests: XCTestCase {
    static let fromR1 = Array(PairingFlowTests.allSteps.drop { $0 != .r1 })
    static let fromR5 = Array(PairingFlowTests.allSteps.drop { $0 != .r5 })

    /// What "Start over" to R2 leaves: the key and part 1 kept, every flag from `owner_reset_confirmed` on
    /// cleared.
    private func assertBackAtR2(_ w: PairingWorld, keySha256: String?, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let wz = w.wizard else { return XCTFail("\(name): no wizard", file: file, line: line) }
        XCTAssertEqual(wz.part, "reset", name, file: file, line: line)
        XCTAssertEqual(wz.keySha256, keySha256, name, file: file, line: line)
        XCTAssertTrue(wz.escrowConfirmed && wz.offlineCopyConfirmed, name, file: file, line: line)
        XCTAssertFalse(wz.ownerResetConfirmed, name, file: file, line: line)
        XCTAssertNil(wz.peripheralId, name, file: file, line: line)
        XCTAssertEqual([wz.hardwareId, wz.firmware, wz.bootloader, wz.api], [nil, nil, nil, nil], name, file: file, line: line)
        XCTAssertFalse(wz.promptSeen || wz.bondProven || wz.authOk || wz.installAckInferred, name, file: file, line: line)
        XCTAssertFalse(wz.verifiedReported || wz.reconnectOk || wz.bundlingApproved, name, file: file, line: line)
        XCTAssertNil(wz.probeClass, name, file: file, line: line)
        XCTAssertNil(wz.resetEvidence, name, file: file, line: line)
        XCTAssertEqual(wz.installState, .none, name, file: file, line: line)
        XCTAssertEqual(wz.installAttempts, 0, name, file: file, line: line)
    }

    // MARK: Start over to R2

    /// After a refused install: the install set `install_sent_before`, so "Start over" leads to R5, with
    /// `owner_reset_confirmed` and the ring's recorded identity kept (amendment 28 §3.1). The next run starts
    /// at R5 and finishes.
    func testStartOverAfterARefusedInstallGoesToR5WhileTheFlagIsTrue() {
        let w = PairingWorld()
        w.ring.installMode = { n in n == 1 ? .status(0x01) : .ack }
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.refusedCause + " " + PairingFlow.flagText))
        XCTAssertEqual(w.wizard?.installSentBefore, true)
        XCTAssertNoThrow(try w.flow.startOver())
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, true)
        XCTAssertNotNil(w.wizard?.peripheralId)
        XCTAssertEqual(w.wizard?.installState, InstallState.none)
        XCTAssertEqual(w.wizard?.installAttempts, 0)
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.shown(from: from), Self.fromR5)
        XCTAssertEqual(w.ring.installs, 2)
        XCTAssertEqual(w.ring.key, w.key)
    }

    /// After R10's result 01 (another host's key): latch, "refused", the flag cleared; once the latch is
    /// cleared "Start over" leads to R2 (a1 G1-2; amendment 28 §3.1, §4.3). The owner resets the ring in the
    /// Oura app again; the next run passes R1's checks, asks R2 to R4 again and finishes.
    func testStartOverAfterAResult01GoesToR2() throws {
        let w = PairingWorld()
        w.ring.authMode = { $0 == 1 ? .result(0x01) : .normal }
        XCTAssertEqual(w.run(), .latched(reason: "authentication refused (result 01)"))
        XCTAssertEqual(w.wizard?.installSentBefore, false)
        let sha = w.wizard?.keySha256
        try w.store.clearLatch()
        XCTAssertNoThrow(try w.flow.startOver())
        assertBackAtR2(w, keySha256: sha, "result 01")
        w.ring.key = nil   // reset again in the Oura app
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.shown(from: from), Self.fromR1)
        XCTAssertEqual(w.ring.installs, 2)
        XCTAssertEqual(w.ring.key, w.key)
    }

    /// After a `KEYED` probe at R6: every run stops there without touching the ring until "Start over", which
    /// goes to R2.
    func testStartOverAfterAKeyedProbeAtR6GoesToR2() {
        let w = PairingWorld()
        w.ring.key = Array(repeating: 0x77, count: 16)   // the Oura app set the ring up again with its own key
        XCTAssertEqual(w.run(), .stopped(at: .r6, reason: PairingFlow.keyedText))
        XCTAssertEqual(w.wizard?.probeClass, "keyed")
        XCTAssertEqual(w.ring.writes.last, Frames.probe, "nothing after the probe")
        let calls = w.ring.totalCalls
        XCTAssertEqual(w.run(), .stopped(at: .r6, reason: PairingFlow.keyedText))
        XCTAssertEqual(w.ring.totalCalls, calls, "a KEYED ring is not touched again before Start over")
        XCTAssertNoThrow(try w.flow.startOver())
        assertBackAtR2(w, keySha256: w.wizard?.keySha256, "keyed at R6")
        w.ring.key = nil   // reset again in the Oura app
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.shown(from: from), Self.fromR1)
    }

    /// After a `KEYED` probe at R8 (no install was sent): back to R2.
    func testStartOverAfterAKeyedProbeAtR8GoesToR2() {
        let w = PairingWorld()
        w.ring.probeAnswer = { $0 == 2 ? .status(0x01) : nil }
        XCTAssertEqual(w.run(), .stopped(at: .r8, reason: PairingFlow.keyedText))
        XCTAssertEqual(w.wizard?.probeClass, "keyed")
        XCTAssertEqual(w.ring.installs, 0)
        XCTAssertNoThrow(try w.flow.startOver())
        assertBackAtR2(w, keySha256: w.wizard?.keySha256, "keyed at R8")
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.shown(from: from), Self.fromR1)
        XCTAssertEqual(w.ring.installs, 1)
    }

    /// After a failed R10 (a result other than 00): back to R2. The owner clears the latch and resets the ring.
    func testStartOverAfterAFailedR10GoesToR2() {
        let w = PairingWorld()
        w.ring.authMode = { $0 == 1 ? .result(0x01) : .normal }
        XCTAssertEqual(w.run(), .latched(reason: "authentication refused (result 01)"))
        XCTAssertNoThrow(try w.flow.startOver())
        assertBackAtR2(w, keySha256: w.wizard?.keySha256, "failed R10")
        try! w.store.update { $0.syncLatch = nil }   // the owner clears the latch (WP6)
        w.ring.key = nil                              // and resets the ring in the Oura app
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.shown(from: from), Self.fromR1)
        XCTAssertEqual(w.ring.installs, 2)
    }

    // MARK: Start over to R5

    /// Every other stop before the ring acknowledged our key: back to R5, with the reset confirmation, the
    /// peripheral and the four attributes kept and the sequence flags and install counters cleared.
    func testStartOverOtherwiseGoesToR5() {
        let cases: [(String, (PairingWorld) -> Void, PairingStep)] = [
            ("bond question 2", { $0.owner.script["pairingPromptSeenAgain"] = [.yes] }, .r7),
            ("R8 probe differs", { $0.ring.probeAnswer = { $0 == 2 ? .battery : nil } }, .r8),
            ("two silent installs", { $0.ring.installMode = { $0 <= 2 ? .ignore : .ack } }, .r9),
            ("R7 reconnect twice", { $0.ring.connectFails = { $0 == 2 || $0 == 3 } }, .r7),
            ("R6 no reply", { $0.ring.probeAnswer = { $0 == 1 ? .silence : nil } }, .r6),
        ]
        for (name, setUp, step) in cases {
            let w = PairingWorld()
            setUp(w)
            guard case .stopped(let at, _) = w.run(), at == step else {
                XCTFail("\(name): did not stop at \(step)")
                continue
            }
            XCTAssertNoThrow(try w.flow.startOver(), name)
            let wz = w.wizard!
            XCTAssertTrue(wz.ownerResetConfirmed, name)
            XCTAssertEqual(wz.peripheralId, w.peripheralId, name)
            XCTAssertEqual(wz.hardwareId, "HW5TEST", name)
            XCTAssertNil(wz.probeClass, name)
            XCTAssertNil(wz.resetEvidence, name)
            XCTAssertFalse(wz.bondProven || wz.promptSeen, name)
            XCTAssertEqual(wz.installState, .none, name)
            XCTAssertEqual(wz.installAttempts, 0, name)
            let from = w.owner.shown.count
            XCTAssertEqual(w.run(), .finished, name)
            XCTAssertEqual(w.shown(from: from), Self.fromR5, name)
        }
    }

    // MARK: When Start over is refused or does nothing

    /// Once the ring acknowledged our key (after R10's stop, R12's failure, or with the acknowledgement inferred)
    /// "Start over" is refused and changes nothing.
    func testStartOverIsRefusedOnceTheRingAcknowledgedTheKey() {
        let cases: [(String, (PairingWorld) -> Void, PairingStep)] = [
            ("R10 silent", { $0.ring.authMode = { $0 == 1 ? .silence : .normal } }, .r10),
            ("R12 connect", { $0.ring.connectFails = { $0 == 3 } }, .r12),
            ("R12 connect after an inferred ack", { w in
                w.ring.installMode = { _ in .silent }
                w.ring.connectFails = { $0 == 3 }
            }, .r12),
            ("R16 session", { $0.ring.dropOnFetch = { $0 == 1 } }, .r16),
        ]
        for (name, setUp, step) in cases {
            let w = PairingWorld()
            setUp(w)
            guard case .stopped(let at, _) = w.run(), at == step else {
                XCTFail("\(name): did not stop at \(step)")
                continue
            }
            let before = w.wizard
            XCTAssertThrowsError(try w.flow.startOver(), name) { XCTAssertEqual($0 as? GuardError, .notAllowed, name) }
            XCTAssertEqual(w.wizard, before, name)
            XCTAssertEqual(w.run(), .finished, name)
            XCTAssertEqual(w.ring.installs, 1, name)
        }
    }

    /// "Start over" while `run` is active is refused.
    func testStartOverWhileTheWizardRunsIsRefused() {
        let w = PairingWorld()
        w.owner.holdMs[.r7] = 60_000
        let box = w.start()
        XCTAssertTrue(w.advance(until: { w.owner.shown.last == .r7 }))
        let before = w.wizard
        XCTAssertThrowsError(try w.flow.startOver())
        XCTAssertEqual(w.wizard, before)
        XCTAssertTrue(w.advance(until: { box.value != nil }))
        XCTAssertEqual(box.value, .finished)
    }

    /// "Start over" for a serial resets only that ring's wizard: with another's open (or none) it is refused
    /// inside the same state update, so nothing is written (WP6c review item 16).
    func testStartOverForAnotherSerialIsRefusedAndWritesNothing() throws {
        let w = PairingWorld()
        w.ring.installMode = { n in n == 1 ? .status(0x01) : .ack }
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.refusedCause + " " + PairingFlow.flagText))
        let before = w.files.contents("/app/state.json")
        XCTAssertNotNil(before)
        XCTAssertThrowsError(try w.flow.startOver(serial: "OTHER0001")) { XCTAssertEqual($0 as? GuardError, .notAllowed) }
        XCTAssertEqual(w.files.contents("/app/state.json"), before, "state.json byte-identical")
        XCTAssertEqual(w.wizard?.installState, .refused)
        XCTAssertEqual(w.wizard?.installAttempts, 1)
        XCTAssertNoThrow(try w.flow.startOver(serial: w.serial))
        XCTAssertEqual(w.wizard?.installState, InstallState.none)
        XCTAssertEqual(w.wizard?.installAttempts, 0)
    }

    /// With no wizard, or one still in part 1, "Start over" changes nothing.
    func testStartOverWithoutAResetPartDoesNothing() {
        let w = PairingWorld()
        XCTAssertNoThrow(try w.flow.startOver())
        XCTAssertNil(w.wizard)
        w.owner.script["showKey"] = [.no]
        guard case .stopped(.p4, _) = w.run() else { return XCTFail() }
        let before = w.wizard
        XCTAssertNoThrow(try w.flow.startOver())
        XCTAssertEqual(w.wizard, before)
    }

    // MARK: The app killed at every step (v3 G1)

    /// Killed while each page is shown, then launched again: the wizard resumes where G1's table says and
    /// finishes, with one install, the ring holding our key, and the state as after an uninterrupted run.
    func testAKillAtEveryPageResumesAsG1SaysAndFinishes() {
        let resumesAt: [PairingStep: PairingStep] = [
            .p1: .p1, .p2: .p2, .p3: .p3, .p4: .p4, .p5: .p5,
            .r1: .r1, .r2: .r1,                                   // owner_reset_confirmed is set when R2 is answered
            .r3: .r3, .r4: .r4,                                   // the first not confirmed since R2 (ios-app-flow-2)
            .r5: .r5, .r6: .r5, .r7: .r5, .r8: .r5,
            .r9: .r5,                                             // R9's page comes before "sent" is persisted
            .r10: .r10, .r11: .r11, .r12: .r12,
            .r13: .r13, .r14: .r13, .r15: .r13, .r16: .r13, .r17: .r13,
        ]
        for step in PairingFlowTests.allSteps {
            let w = PairingWorld()
            w.crash(at: step)
            XCTAssertEqual(w.launches, 2, "\(step)")
            let from = w.owner.shown.count
            XCTAssertEqual(w.run(), .finished, "\(step)")
            XCTAssertEqual(w.shown(from: from).first, resumesAt[step], "\(step)")
            XCTAssertEqual(w.shown(from: from).last, .r17, "\(step)")
            XCTAssertEqual(w.ring.installs, 1, "\(step)")
            XCTAssertEqual(w.ring.key, w.key, "\(step)")
            XCTAssertNil(w.wizard, "\(step)")
            XCTAssertEqual(w.server.verified.count, 1, "\(step)")
            let entry = w.state.rings[w.serial]
            XCTAssertEqual(entry?.registrationPending, false, "\(step)")
            XCTAssertEqual(entry?.verificationPending, false, "\(step)")
            XCTAssertNil(w.state.syncLatch, "\(step)")
        }
    }

    /// Killed right after the install frame was written, before its reply: "sent" is "unknown" on launch; the
    /// wizard reconnects, probes, and either infers the acknowledgement (the ring stored the key) or installs
    /// once more (it did not).
    func testAKillAfterTheInstallWasWrittenResumesWithTheProbe() {
        let w = PairingWorld()
        w.crash(when: { w.ring.installs == 1 })
        XCTAssertEqual(w.wizard?.installState, .sent)
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.shown(from: from).first, .r9)
        XCTAssertEqual(w.ring.installs, 1)
        XCTAssertEqual(w.ring.probes, 3)

        let v = PairingWorld()
        v.ring.installMode = { $0 == 1 ? .ignore : .ack }
        v.crash(when: { v.ring.installs == 1 })
        XCTAssertEqual(v.run(), .finished)
        XCTAssertEqual(v.ring.installs, 2)
    }

    /// Killed during R16's session: the next launch repeats R13 to R15 (nothing persisted tells them from R16)
    /// and runs R16 again.
    func testAKillDuringR16sSessionRepeatsR13ToR16() {
        let w = PairingWorld()
        w.crash(when: { w.ring.fetches == 1 })
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.shown(from: from), [.r13, .r14, .r15, .r16, .r17])
        XCTAssertEqual(w.ring.installs, 1)
    }
}
