// A `.keyed` probe after an install of this wizard was sent (amendment 22 item 1; amendment 25, the
// `install_sent_before` flag, as amendment 28 §3-§5 change it): the acknowledgement is inferred and R10
// authenticates once; a result 01 or 03 latches, refuses and clears the flag. `25 01 01` to an install sent
// while the flag was already true is checked by one probe (amendment 22 item 2, amendment 28 §3.3).
//
// Probes are numbered over the ring's life, as in PairingInstallTests.

import Foundation
import XCTest
@testable import RingCore

final class PairingKeyedAfterInstallTests: XCTestCase {
    static let foreign: [UInt8] = Array(repeating: 0x77, count: 16)

    // MARK: Amendment 22 item 1: KEYED at R8 after an install that was sent

    /// The review's R1 schedule: the install is stored without an acknowledgement, the probe after it still
    /// answers R02, R8's probe then answers `KEYED`. The acknowledgement is inferred at R8 (without R8's server
    /// checks), R10 authenticates once and the pairing finishes with one install frame.
    func testKeyedAtR8AfterASilentInstallInfersTheAcknowledgement() {
        let w = PairingWorld()
        w.ring.installMode = { _ in .silent }
        w.ring.probeAnswer = { $0 == 3 ? .status(0x02) : nil }
        let atR11 = w.firstSight(of: .r11)
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.installs, 1)
        XCTAssertEqual(w.ring.probes, 4, "R6, R8, the probe after the silence, R8 again")
        XCTAssertEqual(atR11.value?.auths, 1, "one authentication")
        XCTAssertEqual(atR11.value?.wizard?.installAckInferred, true)
        XCTAssertEqual(atR11.value?.wizard?.probeClass, "keyed")
        XCTAssertEqual(w.server.calls.filter { $0 == "status" }.count, 3, "P1, R1 and the first R8; none on the inferred row")
        XCTAssertEqual(w.ring.key, w.key)
    }

    /// The same with a foreign key on the ring by the second R8: one result other than 00, the latch,
    /// "refused", the flag cleared, and no second block, then or on the next run (which stops at the refusal).
    func testKeyedAtR8WithAForeignKeyLatchesAfterOneResult() {
        let w = PairingWorld()
        w.ring.installMode = { _ in .ignore }
        w.ring.probeAnswer = { $0 == 3 ? .status(0x02) : nil }
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            if step == .r8, w.ring.installs == 1 { w.ring.key = Self.foreign }   // another host keyed the ring
        }
        XCTAssertEqual(w.run(), .latched(reason: "authentication refused (result 01)"))
        XCTAssertEqual(w.ring.auths, 1)
        XCTAssertEqual(w.wizard?.installState, .refused)
        XCTAssertEqual(w.wizard?.installSentBefore, false)
        let resumed = w.run()
        XCTAssertEqual(resumed, .stopped(at: .r9, reason: PairingFlow.refusedCause + " " + PairingFlow.latchedStartOverToR2Text),
                       "Retry: the refusal stands; the latch is still set (the PA's ruling 3)")
        // gap-g5-1: an authentication was attempted and refused, and the page names it.
        guard case .stopped(_, let reason) = resumed else { return XCTFail() }
        XCTAssertTrue(reason.contains("at the authentication that checks it"), reason)
        XCTAssertFalse(reason.contains("No authentication is attempted."), reason)
        XCTAssertEqual(w.ring.auths, 1, "no second block")
    }

    /// A record holding an outstanding install and probe class `KEYED` (an earlier build's R8 stop): "Start
    /// over" is refused and changes nothing; its pages never advise a reset; "Retry" takes the inferred-ack
    /// row and finishes.
    func testStartOverIsRefusedWhileAnOutstandingInstallMetAKeyedProbe() {
        let w = PairingWorld()
        w.ring.installMode = { _ in .silent }
        w.crash(when: { w.wizard?.installState == .unknown })
        w.setWizard { $0.probeClass = ProbeClass.keyed.rawValue }
        let before = w.wizard
        XCTAssertThrowsError(try w.flow.startOver()) { XCTAssertEqual($0 as? GuardError, .notAllowed) }
        XCTAssertEqual(w.wizard, before)

        let next = w.ring.connectCalls + 1
        w.ring.connectFails = { $0 == next }
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.keyedAfterOurInstallText))
        w.ring.connectFails = { _ in false }
        XCTAssertEqual(w.run(), .finished, "Retry checks that the key is ours")
        XCTAssertEqual(w.ring.installs, 1)
    }

    /// A record of an earlier build (without the flag) with the install outstanding: after the relaunch the
    /// probe says R02 and R8's says `KEYED`; the outstanding install alone takes the inferred-ack row.
    func testAnOutstandingInstallInARecordWithoutTheFlagStillInfersAtR8() {
        let w = PairingWorld()
        w.ring.installMode = { _ in .silent }
        w.ring.probeAnswer = { $0 == 3 ? .status(0x02) : nil }
        w.killAfterTheInstallFrame()
        w.setWizard { $0.installSentBefore = false }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.installs, 1)
        XCTAssertEqual(w.ring.probes, 4)
        XCTAssertEqual(w.log.count(containing: "r8 keyed after an install of this wizard"), 1)
    }

    /// `KEYED` at R8 with no install sent (`install_state` "none", the flag false) still stops with the reset
    /// text, and "Start over" leads to R2.
    func testKeyedAtR8WithNoInstallSentStillStops() {
        let w = PairingWorld()
        w.ring.probeAnswer = { $0 == 2 ? .status(0x01) : nil }
        XCTAssertEqual(w.run(), .stopped(at: .r8, reason: PairingFlow.keyedText))
        XCTAssertEqual(w.wizard?.installSentBefore, false)
        XCTAssertEqual(w.ring.auths, 0)
        XCTAssertNoThrow(try w.flow.startOver())
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, false, "back to R2")
    }

    // MARK: Amendment 22 item 2: 25 01 01 to a second install

    /// The review's R2 schedule: the first install is stored late, the probes after it and at R8 answer R02,
    /// and the ring refuses the second install with `25 01 01`. One probe says `KEYED`: the acknowledgement is
    /// inferred, R10 authenticates once, and the pairing finishes.
    func testA250101ToASecondInstallIsCheckedByOneProbe() {
        let w = PairingWorld()
        w.ring.installMode = { _ in .silent }
        w.ring.probeAnswer = { ($0 == 3 || $0 == 4) ? .status(0x02) : nil }
        let atR11 = w.firstSight(of: .r11)
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.installs, 2)
        XCTAssertEqual(w.ring.probes, 5, "R6, R8, after the silence, R8 again, after 25 01 01")
        XCTAssertEqual(atR11.value?.auths, 1)
        XCTAssertEqual(atR11.value?.wizard?.installAckInferred, true)
        XCTAssertEqual(w.log.count(containing: "R9 probe after install code 01: keyed"), 1)
    }

    /// The probe after that `25 01 01` answers R02: "refused", no authentication.
    func testA250101ToASecondInstallWithAResetProbeIsRefused() {
        let w = PairingWorld()
        w.ring.installMode = { _ in .silent }
        w.ring.probeAnswer = { (3 ... 5).contains($0) ? .status(0x02) : nil }
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.refusedCause + " " + PairingFlow.flagText))
        XCTAssertEqual(w.wizard?.installState, .refused)
        XCTAssertEqual(w.ring.probes, 5)
        XCTAssertEqual(w.ring.auths, 0)
    }

    /// `25 01 01` to the first install, and `25 01 02` to a second one: "refused" as before, with no probe after
    /// the refusal and no authentication.
    func testOtherInstallRefusalsAreRefusedWithoutAProbe() {
        // The first install refused outright gives wizard-1's stop; after an unanswered one, §3.2's text.
        let cases: [(String, (Int) -> WizRing.InstallMode, Int, String)] = [
            ("25 01 01 at the first install", { _ in .status(0x01) }, 2, PairingWorld.everyInstallRefusedStop),
            ("25 01 02 at the second install", { $0 == 1 ? .ignore : .status(0x02) }, 4,
             PairingFlow.refusedCause + " " + PairingFlow.flagText),
        ]
        for (name, mode, probes, text) in cases {
            let w = PairingWorld()
            w.ring.installMode = mode
            XCTAssertEqual(w.run(), .stopped(at: .r9, reason: text), name)
            XCTAssertEqual(w.wizard?.installState, .refused, name)
            XCTAssertEqual(w.ring.probes, probes, "\(name): none after the refusal")
            XCTAssertEqual(w.ring.auths, 0, name)
        }
    }

    // MARK: Amendment 25: the flag

    /// Cause A: the install is stored without an acknowledgement and the app is killed; the owner taps Start
    /// over (to R5). R6 answers `KEYED`: the acknowledgement is inferred, exactly one authentication, no R7, and
    /// the pairing finishes with one install frame in total.
    func testCauseAStartOverAfterAStoredInstallFinishesThroughR6() {
        let w = PairingWorld()
        w.ring.installMode = { _ in .silent }
        w.killAfterTheInstallFrame()
        XCTAssertNoThrow(try w.flow.startOver())
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, true, "to R5")
        XCTAssertEqual(w.wizard?.installSentBefore, true)
        let atR11 = w.firstSight(of: .r11)
        let from = w.owner.shown.count
        let asked = w.owner.asked.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(Array(w.shown(from: from).prefix(4)), [.r5, .r6, .r10, .r11])
        XCTAssertFalse(w.owner.asked.dropFirst(asked).contains("pairingPromptSeenAgain"), "R7 is not repeated")
        XCTAssertEqual(atR11.value?.auths, 1)
        XCTAssertEqual(atR11.value?.wizard?.installAckInferred, true)
        XCTAssertEqual(w.ring.installs, 1)
    }

    /// A foreign key with the flag set: the install was lost, Start over, another host keyed the ring. R6's
    /// `KEYED` takes the row: one result other than 00, latch, "refused", flag false, no second block. After
    /// `clearLatch` Start over leads to R2, and a run whose R6 answers `KEYED` again stops with the reset text.
    func testAForeignKeyWithTheFlagSetLatchesOnceThenStopsAsBefore() throws {
        let w = PairingWorld()
        w.ring.installMode = { _ in .ignore }
        w.killAfterTheInstallFrame()
        try w.flow.startOver()
        w.ring.key = Self.foreign
        XCTAssertEqual(w.run(), .latched(reason: "authentication refused (result 01)"))
        XCTAssertEqual(w.ring.auths, 1)
        XCTAssertEqual(w.wizard?.installState, .refused)
        XCTAssertEqual(w.wizard?.installSentBefore, false)

        try w.store.clearLatch()
        try w.flow.startOver()
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, false, "to R2")
        XCTAssertEqual(w.run(), .stopped(at: .r6, reason: PairingFlow.keyedText))
        XCTAssertEqual(w.ring.auths, 1, "no block")
    }

    /// The ring is keyed (with our late-applied install) between R6 and R8, with `install_state` "none" and the
    /// flag set: R8 takes the inferred-ack row.
    func testKeyedAtR8WithTheFlagSetAndNoInstallOutstandingInfersTheAcknowledgement() {
        let w = PairingWorld()
        w.ring.installMode = { _ in .ignore }
        w.killAfterTheInstallFrame()
        XCTAssertNoThrow(try w.flow.startOver())
        XCTAssertEqual(w.wizard?.installState, InstallState.none)
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            if step == .r7 { w.ring.key = w.key }   // the first install applied late
        }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.installs, 1)
        XCTAssertEqual(w.log.count(containing: "r8 keyed after an install of this wizard"), 1)
    }

    /// Amendment 25 test 4 as amendment 28 §1.1 reads it: the flag stays true after `startOver()` (to R5,
    /// a28 §3.1), a relaunch, `clearLatch`, a nonce reply `2f 02 2f 02` or an unusable one, a result 02 (a28
    /// §4.2), a result 00, and through the latch for two authentications without one. (01 and 03 clear it:
    /// PairingKeyMayBeOnTheRingTests.)
    func testTheFlagIsKeptByEverythingButAResult01Or03() throws {
        let w = PairingWorld()
        w.ring.installMode = { _ in .ignore }
        w.killAfterTheInstallFrame()
        XCTAssertEqual(w.wizard?.installSentBefore, true, "a relaunch")
        try w.flow.startOver()
        XCTAssertEqual(w.wizard?.installSentBefore, true, "Start over to R5")

        let v = PairingWorld()
        v.ring.nonceAnswer = { $0 == 1 ? .status(0x02) : nil }
        XCTAssertEqual(v.run(), .latched(reason: "the ring refused the nonce request (2f 02 2f 02)"))
        XCTAssertEqual(v.wizard?.installSentBefore, true, "a nonce request refused with 02")
        try v.store.clearLatch()
        XCTAssertEqual(v.wizard?.installSentBefore, true, "clearLatch")
        try v.flow.startOver()
        XCTAssertEqual(v.wizard?.ownerResetConfirmed, true, "a refusal with the flag true: Start over leads to R5 (a28 §3.1)")
        XCTAssertEqual(v.wizard?.installSentBefore, true, "Start over after a refusal")

        let x = PairingWorld()
        x.ring.nonceAnswer = { $0 == 1 ? .status(0x00) : nil }
        guard case .stopped(.r10, _) = x.run() else { return XCTFail("an unusable nonce reply stops") }
        XCTAssertEqual(x.wizard?.installSentBefore, true, "an unusable nonce reply (a26 §1)")

        let z = PairingWorld()
        z.ring.authMode = { $0 == 1 ? .result(0x02) : .normal }
        XCTAssertEqual(z.run(), .latched(reason: "authentication refused (result 02)"))
        XCTAssertEqual(z.wizard?.installSentBefore, true, "a result 02 (a28 §4.2)")

        let u = PairingWorld()
        let atR11 = u.firstSight(of: .r11)
        XCTAssertEqual(u.run(), .finished)
        XCTAssertEqual(atR11.value?.wizard?.installSentBefore, true, "a result 00")

        let t = PairingWorld()
        t.ring.authMode = { _ in .silence }
        _ = t.run()
        XCTAssertEqual(t.run(), .latched(reason: "authentication failed twice without a result"))
        XCTAssertEqual(t.wizard?.installSentBefore, true, "the latch after two authentications without a result")
    }

    /// A record without the field decodes with the flag false; `KEYED` at R6 then stops as before.
    func testARecordWithoutTheFlagDecodesFalseAndKeyedAtR6Stops() throws {
        let w = PairingWorld()
        w.ring.installMode = { _ in .silent }
        w.killAfterTheInstallFrame()
        try w.flow.startOver()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(w.wizard)) as? [String: Any])
        XCTAssertEqual(json.removeValue(forKey: "install_sent_before") as? Bool, true)
        let decoded = try JSONDecoder().decode(WizardState.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertFalse(decoded.installSentBefore)
        try w.store.update { $0.wizard = decoded }   // as an earlier build wrote it

        XCTAssertEqual(w.run(), .stopped(at: .r6, reason: PairingFlow.keyedText))
        XCTAssertEqual(w.ring.auths, 0)
    }

    /// A record holding probe class `KEYED` and the flag with no install outstanding (not written by this
    /// build: "Start over" clears the probe class, and R6 and R8 store `KEYED` with the flag only together
    /// with "acked") resumes at R5 and does not stop with the reset text; R6's probe takes the row.
    func testAKeyedRecordWithTheFlagResumesAtR5() throws {
        let w = PairingWorld()
        w.ring.installMode = { _ in .silent }
        w.killAfterTheInstallFrame()
        try w.flow.startOver()
        w.setWizard { $0.probeClass = ProbeClass.keyed.rawValue }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.installs, 1)
        XCTAssertEqual(w.log.count(containing: "r6 keyed after an install of this wizard"), 1)
    }

    /// The flag is persisted, with "sent", before the install frame is written: a kill between the two leaves
    /// it true.
    func testTheFlagIsPersistedBeforeTheInstallFrame() {
        let w = PairingWorld()
        let atWrite = Box<WizardState?>(nil)
        w.ring.onWrite = { bytes in
            if bytes.count == 18, bytes.starts(with: Frames.installPrefix), atWrite.value == nil { atWrite.value = w.wizard }
        }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(atWrite.value?.installSentBefore, true)
        XCTAssertEqual(atWrite.value?.installState, .sent)

        let v = PairingWorld()
        v.killBeforeTheInstallFrame()
        XCTAssertEqual(v.wizard?.installSentBefore, true, "a kill between the persist and the frame")
    }
}
