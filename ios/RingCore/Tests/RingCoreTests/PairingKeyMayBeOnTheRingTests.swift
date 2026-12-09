// Amendment 28: while `install_sent_before` is true our key may be on the ring. Start over leads to R5 (§3.1),
// `25 01 01` is checked by one probe when the flag was true before the install (§3.3), and only a result 01
// or 03 clears the flag (§4). Each test names its section.
//
// Probes, installs and authentications are numbered over the ring's life, as in PairingInstallTests.

import Foundation
import XCTest
@testable import RingCore

final class PairingKeyMayBeOnTheRingTests: XCTestCase {
    static let foreign: [UInt8] = Array(repeating: 0x77, count: 16)
    /// A nonce reply from a reset ring that gives one (the ring holds no key to check the block against).
    static let nonce: WizRing.ProbeAnswer = .bytes([0x2f, 0x10, 0x2c] + Array(repeating: 0x5a, count: 15))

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
        XCTAssertEqual(w.log.count(containing: "R9 probe after 25 01 01: keyed"), 1)
        XCTAssertEqual(atR11.value?.auths, 1)
        XCTAssertEqual(atR11.value?.wizard?.installAckInferred, true)
    }

    // MARK: §3.2

    /// §3 test 3, the common case: a ring keyed by another host refuses our first install with `25 01 02` →
    /// "refused", the flag true, §3.2's text. Start over → R5 (no R1 to R4); R6 `.keyed` → exactly one
    /// authentication; result 01 → latch, "refused", the flag false, and the latch's page gives a1:390's text.
    /// `clearLatch`, Start over → R2; a new run whose R6 answers `.keyed` stops and writes no block.
    func testAForeignKeyCostsOneResultThenStartOverLeadsToR2() throws {
        let w = PairingWorld()
        w.ring.installMode = { _ in .status(0x02) }
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.flagText))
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
                       "The ring's sync is stopped: authentication refused (result 01). " + PairingFlow.startOverToR2Text)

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
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.flagText))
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
    /// writes no `2f 11 2d`.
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

            let v = PairingWorld()
            v.ring.nonceAnswer = { $0 == 1 ? .status(byte) : nil }
            XCTAssertEqual(v.run(), .latched(reason: "the ring refused the nonce request (2f 02 2f \(hex))"), hex)
            XCTAssertEqual(v.wizard?.installState, .refused, hex)
            XCTAssertEqual(v.wizard?.installSentBefore, !clears, "nonce refused with \(hex)")
            XCTAssertEqual(v.ring.writes.auths, 0, "\(hex): no 2f 11 2d")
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
