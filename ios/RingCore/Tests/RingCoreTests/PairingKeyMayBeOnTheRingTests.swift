// Amendment 28: while `install_sent_before` is true our key may be on the ring. Start over leads to R5 (§3.1),
// no page advises a reset or Forget This Device (§3.2), `25 01 01` is checked by one probe when the flag was
// true before the install (§3.3), only a result 01 or 03 clears the flag (§4), and a "no" to bond question 1
// goes on to R6 (§5). Each test names its section.
//
// Probes, installs and authentications are numbered over the ring's life, as in PairingInstallTests.

import Foundation
import XCTest
@testable import RingCore

final class PairingKeyMayBeOnTheRingTests: XCTestCase {
    static let foreign: [UInt8] = Array(repeating: 0x77, count: 16)
    /// A nonce reply from a reset ring that gives one (the ring holds no key to check the block against).
    static let nonce: WizRing.ProbeAnswer = .bytes([0x2f, 0x10, 0x2c] + Array(repeating: 0x5a, count: 15))

    // MARK: §3.1 and §5

    /// §3 test 1, B-1's schedule (review-amend22.md:26-30): install 1 is stored but applied late; the probe
    /// answers `.r02`; install 2 is acked but not kept; R10's nonce request is answered `2f 02 2f 02` → latch,
    /// "refused", the flag true, and the latch's page in §3.2's latched form. The late key lands; `clearLatch`,
    /// Start over → R5 with `owner_reset_confirmed` true and `install_attempts` 0. The run: question 1 "no"
    /// (§5), R6 `.keyed` → inferred ack, one authentication 00, finished.
    func testB1sScheduleFinishesThroughR5AndR6sInferredRow() throws {
        let w = PairingWorld()
        w.ring.installMode = { $0 == 1 ? .ignore : .frame([0x25, 0x01, 0x00]) }   // the reset ring answers 2f 02 2f 02
        XCTAssertEqual(w.run(), .latched(reason: "the ring refused the nonce request (2f 02 2f 02)"))
        XCTAssertEqual(w.ring.installs, 2)
        XCTAssertEqual(w.wizard?.installState, .refused)
        XCTAssertEqual(w.wizard?.installSentBefore, true)
        XCTAssertEqual(w.owner.pages.last?.message,
                       "The ring's sync is stopped: the ring refused the nonce request (2f 02 2f 02). " + PairingFlow.flagLatchedText)

        w.ring.key = w.key   // install 1 lands
        try w.store.clearLatch()
        try w.flow.startOver()
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, true, "to R5")
        XCTAssertEqual(w.wizard?.installAttempts, 0)
        w.owner.script["pairingPromptSeen"] = [.no]
        let atR10 = w.firstSight(of: .r10)
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(Array(w.shown(from: from).prefix(3)), [.r5, .r6, .r10], "no stop at R5")
        XCTAssertEqual(atR10.value?.wizard?.promptSeen, false)
        XCTAssertEqual(atR10.value?.wizard?.installAckInferred, true)
        XCTAssertEqual(w.ring.auths, 3, "R10's, then R12's and R16's on the ring's own key")
        XCTAssertEqual(w.ring.installs, 2, "no third install")
    }

    /// §5 test 1, A25 test 1 with question 1 answered "no": the install is stored without an ack; kill; Start
    /// over → R5; "no" → R6 `.keyed` → inferred ack, one authentication, finished. There is no stop at R5.
    func testBondQuestion1NoWithTheFlagGoesOnToR6sInferredRow() throws {
        let w = PairingWorld()
        w.ring.installMode = { _ in .silent }
        w.killAfterTheInstallFrame()
        try w.flow.startOver()
        w.owner.script["pairingPromptSeen"] = [.no]
        let atR11 = w.firstSight(of: .r11)
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(Array(w.shown(from: from).prefix(4)), [.r5, .r6, .r10, .r11])
        XCTAssertEqual(w.log.count(containing: "R5 no pairing request; an install was sent before"), 1)
        XCTAssertEqual(atR11.value?.wizard?.promptSeen, false)
        XCTAssertEqual(atR11.value?.auths, 1)
        XCTAssertEqual(w.ring.installs, 1)
    }

    /// §5 test 2: the flag true, R6 `.r02`, question 1 "no" → R7 runs (§5.2); its reconnect fails twice → stop
    /// with §3.2's text, and no install frame is written.
    func testBondQuestion1NoWithTheFlagStillNeedsR7BeforeAnInstall() throws {
        let w = PairingWorld()
        w.ring.installMode = { _ in .ignore }   // the ring stays reset
        w.killAfterTheInstallFrame()
        try w.flow.startOver()
        w.owner.script["pairingPromptSeen"] = [.no]
        let connects = w.ring.connectCalls
        w.ring.connectFails = { $0 > connects + 1 }   // R5's connect works; both of R7's fail
        let installs = w.ring.writes.filter { $0.starts(with: Frames.installPrefix) }.count
        XCTAssertEqual(w.run(), .stopped(at: .r7, reason: "The phone could not reconnect to the ring twice in a row, so the pairing stops before the key is installed. " + PairingFlow.flagText))
        XCTAssertEqual(w.log.count(containing: "R7 reconnect attempt 2 failed"), 1)
        XCTAssertEqual(w.wizard?.promptSeen, false)
        XCTAssertEqual(w.wizard?.bondProven, false)
        XCTAssertEqual(w.ring.writes.filter { $0.starts(with: Frames.installPrefix) }.count, installs, "no install frame")
    }

    // §5 test 3 (the flag false, question 1 "no" → stop before the install) is
    // PairingEvidenceTests.testBondQuestion1NoStopsBeforeTheInstall, which stands.

    // MARK: §3.3

    /// §3 test 2, the one-fault variant: install 1 is stored late; kill; Start over (to R5, `install_attempts`
    /// 0). The key lands after R8's probe; install 2 is answered `25 01 01`. The flag was true before install
    /// 2's persist, so one keyless probe decides: `.keyed`, inferred ack, one authentication, finished.
    func testA250101AfterAStartOverToR5IsCheckedByOneProbe() throws {
        let w = PairingWorld()
        w.ring.installMode = { _ in .ignore }   // install 1 is applied late, below
        w.killAfterTheInstallFrame()
        try w.flow.startOver()
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, true, "to R5")
        XCTAssertEqual(w.wizard?.installAttempts, 0)
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            if step == .r9 { w.ring.key = w.key }   // install 1 lands before install 2
        }
        let atR11 = w.firstSight(of: .r11)
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.installs, 2)
        XCTAssertEqual(w.log.count(containing: "R9 probe after install code 01: keyed"), 1)
        XCTAssertEqual(atR11.value?.auths, 1)
        XCTAssertEqual(atR11.value?.wizard?.installAckInferred, true)
    }

    // MARK: §3.2

    /// §3 test 3, the common case: a ring keyed by another host refuses our first install with `25 01 02` →
    /// "refused", the flag true, and (every install refused outright) wizard-1's stop in place of §3.2's text, with
    /// Start over still offered. Start over → R5 (no R1 to R4); R6 `.keyed` → exactly one
    /// authentication; result 01 → latch, "refused", the flag false, and the latch's page gives a1:390's text.
    /// `clearLatch`, Start over → R2; a new run whose R6 answers `.keyed` stops and writes no block.
    func testAForeignKeyCostsOneResultThenStartOverLeadsToR2() throws {
        let w = PairingWorld()
        w.ring.installMode = { _ in .status(0x02) }
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingWorld.everyInstallRefusedStop))
        XCTAssertEqual(w.wizard?.installState, .refused)
        XCTAssertEqual(w.wizard?.installSentBefore, true)
        w.ring.key = Self.foreign   // the other host's key, behind the refusal

        try w.flow.startOver()
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, true, "to R5")
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .latched(reason: "authentication refused (result 01)"))
        XCTAssertFalse(w.owner.shown.dropFirst(from).contains { [.r1, .r2, .r3, .r4].contains($0) })
        XCTAssertEqual(w.ring.auths, 1)
        XCTAssertEqual(w.wizard?.installState, .refused)
        XCTAssertEqual(w.wizard?.installSentBefore, false)
        XCTAssertEqual(w.owner.pages.last?.step, .r10)
        XCTAssertEqual(w.owner.pages.last?.message,
                       "The ring's sync is stopped: authentication refused (result 01). " + PairingFlow.latchedStartOverToR2Text)

        try w.store.clearLatch()
        try w.flow.startOver()
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, false, "to R2")
        XCTAssertEqual(w.run(), .stopped(at: .r6, reason: PairingFlow.keyedText))
        XCTAssertEqual(w.ring.writes.auths, 1, "no second block")
        XCTAssertEqual(w.ring.installs, 1)
    }

    /// §3 test 3 with R10's nonce request answered `2f 02 2f 03` in place of the result 01 (§4.4): latch,
    /// "refused", the flag false, no `2f 11 2d` written; `clearLatch`, Start over → R2.
    func testAForeignKeysNonceRefusal03ClearsTheFlagAndStartOverLeadsToR2() throws {
        let w = PairingWorld()
        w.ring.installMode = { _ in .status(0x02) }
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingWorld.everyInstallRefusedStop))
        w.ring.key = Self.foreign
        w.ring.nonceAnswer = { _ in .status(0x03) }
        try w.flow.startOver()
        XCTAssertEqual(w.run(), .latched(reason: "the ring refused the nonce request (2f 02 2f 03)"))
        XCTAssertEqual(w.wizard?.installState, .refused)
        XCTAssertEqual(w.wizard?.installSentBefore, false)
        XCTAssertEqual(w.ring.writes.auths, 0, "no 2f 11 2d")
        try w.store.clearLatch()
        try w.flow.startOver()
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, false, "to R2")
    }

    /// The PA's ruling 1 on §3.2: with the flag true, each stop of R5 to R9 keeps its cause in front and puts
    /// §3.2's text in place of the advice; none holds a forbidden phrase. Each case: the first install was
    /// lost (the ring stays reset), kill, Start over to R5, then the fault.
    func testEachStopWithTheFlagKeepsItsCauseAndGivesSection32sText() throws {
        let cases: [(String, PairingStep, String, (PairingWorld, _ connects: Int, _ probes: Int) -> Void)] = [
            ("R5 connect failed", .r5, "The phone could not connect to the ring. Put it next to the phone and try again.",
             { w, c, _ in w.ring.connectFails = { $0 == c + 1 } }),
            ("R5 firmware read unanswered", .r5, "The ring did not answer the firmware read.",
             { w, c, _ in w.ring.firmwareSilent = { $0 == c + 1 } }),
            ("R5 another ring's serial", .r5,
             "This is not the ring this pairing is for (its serial differs). Nothing more was sent to it. If another Oura ring is near the phone, take it to another room, then tap Retry.",
             { w, _, _ in w.ring.reportedSerial = "RING0002" }),
            ("R5 question 1 not answered", .r5,
             "Without the pairing request the phone cannot show that it is paired with the ring, so the pairing stops before the key is installed.",
             { w, _, _ in w.owner.script["pairingPromptSeen"] = [.cancelled] }),
            ("R6 probe unanswered", .r6, "The ring did not answer the reset check.",
             { w, _, p in w.ring.probeAnswer = { $0 == p + 1 ? .silence : nil } }),
            ("R7 reconnect failed twice", .r7,
             "The phone could not reconnect to the ring twice in a row, so the pairing stops before the key is installed.",
             { w, c, _ in w.ring.connectFails = { $0 > c + 1 } }),
            ("R7 question 2 yes", .r7,
             "iOS asked to pair again, so the phone and the ring did not keep their pairing. The pairing stops before the key is installed.",
             { w, _, _ in w.owner.script["pairingPromptSeenAgain"] = [.yes] }),
            ("R8 probe unanswered", .r8, "The ring did not answer the reset check.",
             { w, _, p in w.ring.probeAnswer = { $0 == p + 2 ? .silence : nil } }),
            ("R9 refused", .r9, PairingFlow.refusedCause, { w, _, _ in w.ring.installMode = { _ in .status(0x02) } }),
        ]
        for (name, step, cause, fault) in cases {
            let w = PairingWorld()
            w.ring.installMode = { _ in .ignore }
            w.killAfterTheInstallFrame()
            try w.flow.startOver()
            fault(w, w.ring.connectCalls, w.ring.probes)
            XCTAssertEqual(w.run(), .stopped(at: step, reason: cause + " " + PairingFlow.flagText), name)
            XCTAssertEqual(w.wizard?.installSentBefore, true, name)
        }
    }

    /// Resume order item 4 (§3.2's R12/R13 point; §3 test 4 does not catch it): the latched-stop page at R12
    /// or R13 shows the latch's reason with R12's failure text (v3:1000) and never mentions Start over, which
    /// is refused there. For a byte that keeps the flag (02) and one that clears it (01), after the block and
    /// as the nonce request's refusal.
    func testTheR12AndR13LatchedPageNeverOffersStartOver() {
        for byte: UInt8 in [0x01, 0x02] {
            for nonce in [false, true] {
                for step in [PairingStep.r12, .r13] {
                    let name = "\(step.rawValue), \(nonce ? "nonce refused" : "result") \(PairingFlow.hexByte(byte))"
                    let w = PairingWorld()
                    if step == .r13 { w.crash(at: .r14) }
                    let n = step == .r12 ? 2 : 3   // R10 is the 1st; R13 authenticates only on a resume (v3:996)
                    if nonce {
                        w.ring.nonceAnswer = { $0 == n ? .status(byte) : nil }
                    } else {
                        w.ring.authMode = { $0 == n ? .result(byte) : .normal }
                    }
                    guard case .latched = w.run() else {
                        XCTFail("\(name): no latch")
                        continue
                    }
                    XCTAssertEqual(w.log.count(containing: "latched at \(step.rawValue)"), 1, name)
                    XCTAssertEqual(w.owner.pages.last?.step, step, name)
                    XCTAssertEqual(w.owner.pages.last.map { $0.message.hasSuffix(PairingFlow.reconnectFailureText) }, true, name)
                    XCTAssertFalse(w.owner.pages.contains { $0.message.contains("Start over") }, name)
                    XCTAssertEqual(w.wizard?.installState, .acked, name)
                    XCTAssertThrowsError(try w.flow.startOver(), name)
                }
            }
        }
    }

    // MARK: §4

    /// §4 test 1, B-2's schedule: install 1 is stored late, install 2 is acked but not kept; R10 is answered
    /// `2f 02 2e 02` → latch, "refused", the flag kept. The key lands; `clearLatch`, Start over (to R5); R6
    /// `.keyed` → inferred ack, one authentication 00, finished.
    func testAResult02KeepsTheFlagAndTheLateKeyIsFoundAfterStartOver() throws {
        let w = PairingWorld()
        w.ring.installMode = { $0 == 1 ? .ignore : .frame([0x25, 0x01, 0x00]) }
        w.ring.nonceAnswer = { $0 == 1 ? Self.nonce : nil }
        w.ring.authMode = { $0 == 1 ? .result(0x02) : .normal }
        XCTAssertEqual(w.run(), .latched(reason: "authentication refused (result 02)"))
        XCTAssertEqual(w.wizard?.installState, .refused)
        XCTAssertEqual(w.wizard?.installSentBefore, true)
        XCTAssertEqual(w.owner.pages.last?.message, "The ring's sync is stopped: authentication refused (result 02). " + PairingFlow.flagLatchedText,
                       "§3.2's latched form")

        w.ring.key = w.key   // install 1 lands
        try w.store.clearLatch()
        try w.flow.startOver()
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, true, "to R5")
        let atR11 = w.firstSight(of: .r11)
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.log.count(containing: "r6 keyed after an install of this wizard"), 1)
        XCTAssertEqual(atR11.value?.auths, 2, "one more authentication, 00")
        XCTAssertEqual(w.ring.installs, 2)
    }

    /// §4 test 2: each result byte at R10, after the block and as the nonce request's refusal `2f 02 2f xx`.
    /// 01 and 03 clear the flag; 02, 04 and ff keep it. Each latches and sets "refused"; the nonce refusal
    /// writes no `2f 11 2d`. The latch's page says "Clear the stop on this page, then tap Start over" either
    /// way: in a1:390's text once the flag is cleared (the PA's ruling 3), in §3.2's while it is kept.
    func testEachResultByteAtR10() {
        for byte: UInt8 in [0x01, 0x03, 0x02, 0x04, 0xff] {
            let hex = PairingFlow.hexByte(byte)
            let clears = byte == 0x01 || byte == 0x03

            let w = PairingWorld()
            w.ring.authMode = { $0 == 1 ? .result(byte) : .normal }
            XCTAssertEqual(w.run(), .latched(reason: "authentication refused (result \(hex))"), hex)
            XCTAssertEqual(w.wizard?.installState, .refused, hex)
            XCTAssertEqual(w.wizard?.installSentBefore, !clears, "result \(hex)")
            XCTAssertEqual(w.ring.auths, 1, hex)
            let advice = clears ? PairingFlow.latchedStartOverToR2Text : PairingFlow.flagLatchedText
            XCTAssertEqual(w.owner.pages.last?.message, "The ring's sync is stopped: authentication refused (result \(hex)). " + advice, hex)
            XCTAssertEqual(w.owner.pages.last?.message.contains("Clear the stop on this page, then tap Start over"), true, hex)

            let v = PairingWorld()
            v.ring.nonceAnswer = { $0 == 1 ? .status(byte) : nil }
            XCTAssertEqual(v.run(), .latched(reason: "the ring refused the nonce request (2f 02 2f \(hex))"), hex)
            XCTAssertEqual(v.wizard?.installState, .refused, hex)
            XCTAssertEqual(v.wizard?.installSentBefore, !clears, "nonce refused with \(hex)")
            XCTAssertEqual(v.ring.writes.auths, 0, "\(hex): no 2f 11 2d")
            XCTAssertEqual(v.owner.pages.last?.message,
                           "The ring's sync is stopped: the ring refused the nonce request (2f 02 2f \(hex)). " + advice, hex)
        }
    }

    /// §4 test 3: a result 02 at R12 latches; `install_state` stays "acked" and the flag true.
    func testAResult02AtR12LatchesAndKeepsTheFlag() {
        let w = PairingWorld()
        w.ring.authMode = { $0 == 2 ? .result(0x02) : .normal }   // 1 is R10's
        XCTAssertEqual(w.run(), .latched(reason: "authentication refused (result 02)"))
        XCTAssertEqual(w.log.count(containing: "latched at r12"), 1)
        XCTAssertEqual(w.wizard?.installState, .acked)
        XCTAssertEqual(w.wizard?.installSentBefore, true)
        XCTAssertEqual(w.wizard?.reconnectOk, false)
    }

    // MARK: §6.2

    /// §6 test 1: a kill after the block, relaunch, a kill after the block again, relaunch → the third
    /// authentication latches before `2f 01 2b`. Exactly two blocks are written.
    func testTwoKillsInsideTheResultWaitLatchTheThirdAuthenticationBeforeTheNonce() {
        let w = PairingWorld()
        w.ring.authMode = { _ in .silence }
        w.crash(when: { w.ring.writes.auths == 1 })
        XCTAssertEqual(w.wizard?.authNoResult, 1, "the kill inside the wait counts")
        w.crash(when: { w.ring.writes.auths == 2 })
        XCTAssertEqual(w.wizard?.authNoResult, 2)
        let nonces = w.ring.writes.filter { $0 == Frames.nonce }.count
        XCTAssertEqual(w.run(), .latched(reason: PairingFlow.noResultLatchReason))
        XCTAssertEqual(w.ring.writes.filter { $0 == Frames.nonce }.count, nonces, "nothing written, not even 2f 01 2b")
        XCTAssertEqual(w.ring.writes.auths, 2, "exactly two blocks")
        XCTAssertEqual(w.wizard?.authNoResult, 0)
    }

    /// §6 test 2: when the ring receives `2f 11 2d`, the store already holds the old count + 1 (old count 0 at
    /// R10, 1 at R10's retry, 0 again at R12).
    func testTheCountIsPersistedBeforeTheBlockIsWritten() {
        let w = PairingWorld()
        let seen = Box<[Int?]>([])
        w.ring.onWrite = { bytes in
            if bytes.count == 19, bytes.starts(with: Frames.authPrefix) { seen.value.append(w.wizard?.authNoResult) }
        }
        w.ring.authMode = { $0 == 1 ? .silence : .normal }
        guard case .stopped(.r10, _) = w.run() else { return XCTFail() }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(Array(seen.value.prefix(3)), [1, 2, 1])
    }

    /// §6 tests 3 and 4: from old count 0, a result 00 → 0, a result 01 → 0 and latched, silence → 1 and no
    /// latch; from old count 1, silence → latch and 0, and a result 02 takes off only its own 1 (→ 1).
    func testTheCountAfterEachEndOfAnAuthentication() {
        let ok = PairingWorld()
        let atR11 = ok.firstSight(of: .r11)
        XCTAssertEqual(ok.run(), .finished)
        XCTAssertEqual(atR11.value?.wizard?.authNoResult, 0, "00 → 0")

        let refused = PairingWorld()
        refused.ring.authMode = { _ in .result(0x01) }
        XCTAssertEqual(refused.run(), .latched(reason: "authentication refused (result 01)"))
        XCTAssertEqual(refused.wizard?.authNoResult, 0, "01 → 0")

        let silent = PairingWorld()
        silent.ring.authMode = { _ in .silence }
        guard case .stopped(.r10, _) = silent.run() else { return XCTFail() }
        XCTAssertEqual(silent.wizard?.authNoResult, 1, "silence → 1")
        XCTAssertNil(silent.state.syncLatch)
        XCTAssertEqual(silent.run(), .latched(reason: PairingFlow.noResultLatchReason), "old count 1, silence")
        XCTAssertEqual(silent.wizard?.authNoResult, 0)

        let late = PairingWorld()
        late.ring.authMode = { $0 == 1 ? .silence : .result(0x02) }
        guard case .stopped(.r10, _) = late.run() else { return XCTFail() }
        XCTAssertEqual(late.run(), .latched(reason: "authentication refused (result 02)"))
        XCTAssertEqual(late.wizard?.authNoResult, 1, "old count 1, result 02: its own 1 taken off")
    }

    // MARK: §7.6

    /// §7 point 6: a kill between the "sent" persist and the install frame; another host keys the ring;
    /// relaunch. "sent" is read as "unknown", the keyless probe answers `.keyed` → inferred ack; exactly one
    /// authentication, result 01 → latch, "refused", the flag false. No install frame reached the ring, and
    /// no second block follows.
    func testAKillBeforeTheInstallFrameThenAForeignKeyCostsOneResult() {
        let w = PairingWorld()
        w.killBeforeTheInstallFrame()
        XCTAssertEqual(w.wizard?.installState, .sent)
        XCTAssertEqual(w.wizard?.installSentBefore, true)
        w.ring.key = Self.foreign
        XCTAssertEqual(w.run(), .latched(reason: "authentication refused (result 01)"))
        XCTAssertEqual(w.log.count(containing: "R9 probe after a lost install: keyed"), 1)
        XCTAssertEqual(w.wizard?.installState, .refused)
        XCTAssertEqual(w.wizard?.installSentBefore, false)
        XCTAssertEqual(w.ring.auths, 1)
        XCTAssertEqual(w.ring.installs, 0)
        try? w.store.clearLatch()
        _ = w.run()
        XCTAssertEqual(w.ring.auths, 1, "no second block")
    }
}
