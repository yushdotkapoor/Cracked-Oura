// Audit wizard-1, the PA's ruling: after the owner's reset, when every install of the wizard was refused
// outright at R9, none reached the ring. The stop then names Start over and the Oura app, and Abandon is
// allowed; `install_refused_only` records it. Any other history (an install with no answer, an acknowledgement,
// inferred or not) keeps §3.2's text and no Abandon.

import Foundation
import XCTest
@testable import RingCore

final class PairingEveryInstallRefusedTests: XCTestCase {
    /// The rule alone: the four inputs true give the new stop and Abandon; each one false on its own gives the
    /// refusal text and no Abandon.
    func testThePredicateNeedsAllFourInputs() {
        var all = CodecStateTests.bareWizard()
        all.part = "reset"
        all.ownerResetConfirmed = true
        all.installState = .refused
        all.installAttempts = 1
        all.installRefusedOnly = true
        all.installSentBefore = true
        XCTAssertTrue(PairingFlow.everyInstallRefused(all))
        XCTAssertTrue(PairingFlow.abandonAllowed(all))
        XCTAssertEqual(PairingFlow.refusedStopText(all), PairingFlow.everyInstallRefusedText)
        let flips: [(String, (inout WizardState) -> Void)] = [
            ("owner_reset_confirmed", { $0.ownerResetConfirmed = false }),
            ("install_state unknown", { $0.installState = .unknown }),
            ("install_state acked", { $0.installState = .acked }),
            ("install_refused_only", { $0.installRefusedOnly = false }),
            ("install_sent_before", { $0.installSentBefore = false }),
        ]
        for (name, flip) in flips {
            var w = all
            flip(&w)
            XCTAssertFalse(PairingFlow.everyInstallRefused(w), name)
            XCTAssertFalse(PairingFlow.abandonAllowed(w), name)
            XCTAssertEqual(PairingFlow.refusedStopText(w), PairingFlow.refusedText, name)
        }
    }

    /// The only install refused outright: the new stop (no Forget warning), the bit set, Abandon allowed
    /// and offered by RingCore's own check. Abandon sends nothing, keeps the key and its escrow, and a later
    /// fresh pairing reuses that key and finishes.
    func testARefusedOnlyInstallStopsWithTheNewTextAndCanBeAbandoned() throws {
        let w = PairingWorld()
        w.ring.installMode = { n in n == 1 ? .status(0x02) : .ack }
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingWorld.everyInstallRefusedStop))
        let wizard = try XCTUnwrap(w.wizard)
        XCTAssertTrue(wizard.installRefusedOnly)
        XCTAssertTrue(PairingFlow.abandonAllowed(wizard))
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingWorld.everyInstallRefusedStop), "Retry: the same stop")
        let key = try XCTUnwrap(w.key)
        let writes = w.ring.writes.count
        XCTAssertEqual(try w.flow.abandon(serial: w.serial), PairingFlow.abandonedAfterResetText)
        XCTAssertNil(w.wizard, "nothing left to block a new pairing")
        XCTAssertEqual(w.ring.writes.count, writes, "nothing sent to the ring")
        XCTAssertEqual(w.key, key, "the key stays on the phone")
        XCTAssertEqual(w.server.rings[w.serial]?.keyEscrowed, true, "and in escrow")
        XCTAssertNil(w.state.rings[w.serial], "no ring entry: R12 never passed")

        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.shown(from: from).first, .p1, "a new wizard")
        XCTAssertEqual(w.key, key, "the escrowed key is reused")
        XCTAssertEqual(w.ring.key, key)
    }

    /// Refused outright, Start over (to R5), refused outright again: still every install refused.
    func testTwoOutrightRefusalsAcrossAStartOverKeepTheBit() throws {
        let w = PairingWorld()
        w.ring.installMode = { _ in .status(0x02) }
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingWorld.everyInstallRefusedStop))
        try w.flow.startOver()
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingWorld.everyInstallRefusedStop))
        XCTAssertEqual(w.ring.installs, 2)
        XCTAssertEqual(w.wizard?.installRefusedOnly, true)
        XCTAssertTrue(PairingFlow.abandonAllowed(try XCTUnwrap(w.wizard)))
    }

    /// An install with no answer (killed after its frame), then Start over (which sets the counters to 0),
    /// then a refusal: the first may be on the ring (A22's open limit B), so §3.2's text and no Abandon.
    func testAnUnknownInstallThenStartOverThenARefusalKeepsTheBitFalse() throws {
        let w = PairingWorld()
        w.ring.installMode = { n in n == 1 ? .ignore : .status(0x02) }
        w.killAfterTheInstallFrame()
        try w.flow.startOver()
        XCTAssertEqual(w.wizard?.installAttempts, 0)
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.refusedCause + " " + PairingFlow.flagText))
        let wizard = try XCTUnwrap(w.wizard)
        XCTAssertEqual(wizard.installState, .refused)
        XCTAssertEqual(wizard.installAttempts, 1, "the record a lone refusal also leaves")
        XCTAssertFalse(wizard.installRefusedOnly)
        XCTAssertThrowsError(try w.flow.abandon(serial: w.serial)) { XCTAssertEqual($0 as? GuardError, .notAllowed) }
        XCTAssertNotNil(w.wizard)
    }

    /// R10's refusal after an acknowledgement (result 02 keeps the flag, A28 §4.2) sets "refused" too: the
    /// next run's R9 stop keeps §3.2's text and offers no Abandon. Both the ring's ack and an inferred one (a
    /// keyed R6 after an outright refusal and Start over).
    func testAnR10RefusalAfterAnAcknowledgementKeepsTheBitFalse() throws {
        let acked = PairingWorld()
        acked.ring.authMode = { _ in .result(0x02) }
        XCTAssertEqual(acked.run(), .latched(reason: "authentication refused (result 02)"))
        try acked.store.clearLatch()

        let inferred = PairingWorld()
        inferred.ring.installMode = { _ in .status(0x02) }
        XCTAssertEqual(inferred.run(), .stopped(at: .r9, reason: PairingWorld.everyInstallRefusedStop))
        XCTAssertEqual(inferred.wizard?.installRefusedOnly, true)
        inferred.ring.key = Array(repeating: 0x77, count: 16)   // keyed by then: R6 takes the inferred-ack row
        inferred.ring.authMode = { _ in .result(0x02) }
        try inferred.flow.startOver()
        XCTAssertEqual(inferred.run(), .latched(reason: "authentication refused (result 02)"))
        XCTAssertEqual(inferred.wizard?.installAckInferred, true)
        try inferred.store.clearLatch()

        for (name, w) in [("acked", acked), ("inferred", inferred)] {
            let wizard = try XCTUnwrap(w.wizard, name)
            XCTAssertEqual(wizard.installState, .refused, name)
            XCTAssertEqual(wizard.installSentBefore, true, name)
            XCTAssertFalse(wizard.installRefusedOnly, name)
            XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.refusedCause + " " + PairingFlow.flagText), name)
            XCTAssertThrowsError(try w.flow.abandon(serial: w.serial), name)
        }
    }

    /// The review: only `25 01 xx` and `2f 02 2f xx`, xx not 00, are refusals the design names (A26 §1, A28
    /// §4.1). A first install answered `2f 02 2f 00`, `2f 01 2f` or `2f 03 2f 02 00` ends "refused" too, but keeps the bit false:
    /// §3.2's text and no Abandon.
    func testARefusalOfAShapeTheDesignDoesNotNameGivesNoAbandon() throws {
        let replies: [(String, [UInt8])] = [("2f 02 2f 00", [0x2f, 0x02, 0x2f, 0x00]), ("2f 01 2f", [0x2f, 0x01, 0x2f]),
                                            ("2f 03 2f 02 00", [0x2f, 0x03, 0x2f, 0x02, 0x00])]
        for (name, reply) in replies {
            let w = PairingWorld()
            w.ring.installMode = { _ in .frame(reply) }
            XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.refusedCause + " " + PairingFlow.flagText), name)
            let wizard = try XCTUnwrap(w.wizard, name)
            XCTAssertEqual(wizard.installState, .refused, name)
            XCTAssertEqual(wizard.installAttempts, 1, name)
            XCTAssertFalse(wizard.installRefusedOnly, name)
            XCTAssertFalse(PairingFlow.abandonAllowed(wizard), name)
            XCTAssertThrowsError(try w.flow.abandon(serial: w.serial), name) { XCTAssertEqual($0 as? GuardError, .notAllowed, name) }
            XCTAssertNotNil(w.wizard, name)
        }
    }

    /// Refused outright, Start over, an install killed after its frame (it may be on the ring), Start over,
    /// refused outright: the killed install's "sent" cleared the bit and nothing restores it, so §3.2's text
    /// and no Abandon.
    func testARefusalAfterAKilledInstallBetweenTwoStartOversGivesNoAbandon() throws {
        let w = PairingWorld()
        w.ring.installMode = { n in n == 2 ? .ignore : .status(0x02) }
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingWorld.everyInstallRefusedStop))
        XCTAssertEqual(w.wizard?.installRefusedOnly, true)
        try w.flow.startOver()
        w.crash(when: { w.ring.installs == 2 })
        XCTAssertEqual(w.wizard?.installState, .sent)
        XCTAssertEqual(w.wizard?.installRefusedOnly, false)
        try w.flow.startOver()
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.refusedCause + " " + PairingFlow.flagText))
        XCTAssertEqual(w.ring.installs, 3)
        let wizard = try XCTUnwrap(w.wizard)
        XCTAssertEqual(wizard.installState, .refused)
        XCTAssertFalse(wizard.installRefusedOnly)
        XCTAssertThrowsError(try w.flow.abandon(serial: w.serial)) { XCTAssertEqual($0 as? GuardError, .notAllowed) }
    }

    /// `25 01 01` to an install sent after an earlier one is checked by a probe (amendment 22 item 2); when that
    /// probe answers R02 the install ends "refused", but its answer was no outright refusal: the bit stays false.
    func testA250101AfterAnEarlierInstallKeepsTheBitFalse() throws {
        let w = PairingWorld()
        w.ring.installMode = { n in n == 1 ? .status(0x02) : .status(0x01) }
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingWorld.everyInstallRefusedStop))
        try w.flow.startOver()
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.refusedCause + " " + PairingFlow.flagText))
        XCTAssertEqual(w.log.count(containing: "R9 install refused with code 01 after an earlier install"), 1)
        XCTAssertFalse(try XCTUnwrap(w.wizard).installRefusedOnly)
    }
}
