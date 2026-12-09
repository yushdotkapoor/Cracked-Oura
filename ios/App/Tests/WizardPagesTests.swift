// WP6c's acceptance on the logic layer (v3:1614): every page of G1 can be reached with scripted fakes; the
// key-entry page cannot go back to the page that shows the key; the waiting page (A22 item 5, A28 §7.5);
// one run at a time (A23 §2); the re-check after `.stopped(at: .syncWait, …)` (A28 §7.11).

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

final class WizardPagesTests: XCTestCase {
    static let g1: [PairingStep] = [.p1, .p2, .p3, .p4, .p5, .r1, .r2, .r3, .r4, .r5, .r6, .r7, .r8, .r9, .r10, .r11,
                                    .r12, .r13, .r14, .r15, .r16, .r17]

    /// Every page of G1, the waiting page and every question page, in one pairing through the real flow.
    func testEveryPageOfG1CanBeReached() throws {
        let w = try WizardWorld()
        // A session of another ring runs when Start is tapped: the wizard waits for it.
        XCTAssertEqual(w.gate.beginSession(serial: "OTHER", fromPairing: false), .started)
        let done = w.tap(.start, text: w.serial)
        w.drive(until: { w.prompt.lastShown?.step == .syncWait })
        w.clock.pass(WizardModel.waitingDelayMs)
        XCTAssertEqual(w.look().kind, .waiting)
        w.gate.endSession(serial: "OTHER")
        XCTAssertTrue(w.drive(until: { done.isSet }), "the run never ended")

        XCTAssertEqual(w.model.page.kind, .finished)
        XCTAssertEqual(w.model.page.actions, [.done])
        XCTAssertEqual(w.model.page.text, w.pages.last { $0.step == .r17 && $0.kind == .working }?.text)
        XCTAssertEqual(w.steps.filter { $0 != .syncWait }, Self.g1, "each page of G1 once, in order")
        XCTAssertEqual(w.steps.first, .syncWait)
        let questions = w.pages.filter { $0.kind == .question }.map { "\($0.step?.rawValue ?? "-"): \($0.prompt)" }
        XCTAssertEqual(questions, ["p4: This is the ring's key.", "p4: Type the key you wrote down.", "r2: Done?", "r3: Done?",
                                   "r4: Done?", "r5: Did iOS show a Bluetooth pairing request, and did you tap Pair?",
                                   "r7: Did iOS show a pairing request again?",
                                   "r13: The ring reports bundling off. Send the command that turns it on (2f 02 03 01)?"])
        XCTAssertNil(w.wizard, "R17 cleared the wizard")
        XCTAssertNotNil(w.state.rings[w.serial])
        XCTAssertEqual(w.state.rings[w.serial]?.peripheralId, w.peripheralId, "R5 recorded the ring's identifier")
        XCTAssertEqual(w.flows.count, 1)
        XCTAssertEqual(w.rechecks, 0)
    }

    /// P2's other question: the server holds a key and this phone does not.
    func testTheExistingKeyPageCanBeReached() throws {
        let w = try WizardWorld()
        let key: [UInt8] = Array(0x10 ..< 0x20)
        w.server.holdKey(key, serial: w.serial)
        let typed = key.map { String(format: "%02x", $0) }.joined()
        let page = w.run(owner: { page in
            page.prompt.hasPrefix("Your server holds a key") ? (.submit, typed) : nil
        })
        let asked = try XCTUnwrap(w.pages.first { $0.prompt.hasPrefix("Your server holds a key") })
        XCTAssertEqual(asked.entry, .key)
        XCTAssertEqual(asked.actions, [.submit, .cancel])
        XCTAssertTrue(asked.prompt.contains(try XCTUnwrap(w.server.rings[w.serial]?.keyFingerprint)))
        XCTAssertEqual(page.kind, .finished)
    }

    // MARK: The key

    /// v3:1614: the key-entry page cannot go back to the page that shows the key.
    func testTheKeyEntryPageCannotGoBackToTheKey() throws {
        let w = try WizardWorld()
        let done = w.tap(.start, text: w.serial)
        var keyPage: WizardPage?
        w.drive(until: { w.model.page.entry == .key }, owner: { page in
            if case .keyGroups = page.entry { keyPage = page }
            return nil
        })
        let shown = try XCTUnwrap(keyPage)
        let entry = w.model.page
        XCTAssertEqual(entry.kind, .question)
        XCTAssertEqual(entry.actions, [.submit, .cancel], "no way back")
        XCTAssertFalse(entry.text.contains(where: \.isHexDigit) && entry.text.count == 32)
        if case .keyGroups = entry.entry { XCTFail("the key-entry page shows the key") }
        // The key page's button, tapped late (a second tap), answers nothing and changes nothing.
        w.tap(.yes)
        _ = w.spawn { [model = w.model!] in await model.perform(.yes, questionId: shown.questionId) }
        XCTAssertFalse(w.prompt.answer(try XCTUnwrap(shown.questionId), .yes))
        XCTAssertEqual(w.model.page, entry)
        XCTAssertFalse(w.pages.drop { $0 != entry }.contains { if case .keyGroups = $0.entry { return true }; return false })
        // Cancel ends the run at P4; the next run shows the key again (RingCore's rule).
        w.tap(.cancel)
        XCTAssertTrue(w.drive(until: { done.isSet }))
        XCTAssertEqual(w.model.page.kind, .stopped)
        XCTAssertEqual(w.model.page.step, .p4)
    }

    // MARK: One run at a time

    /// A23 §2: the app has one PairingFlow, and a new run starts only after the previous one returned.
    func testASecondStartWhileARunIsInFlightStartsNoOther() throws {
        let w = try WizardWorld()
        let first = w.tap(.start, text: w.serial)
        w.drive(until: { w.model.page.kind == .question })
        let page = w.model.page
        let second = w.spawn { [model = w.model!, serial = w.serial] in await model.start(serial: serial) }
        XCTAssertTrue(second.isSet, "the second start returned at once")
        XCTAssertEqual(w.model.runsStarted, 1)
        XCTAssertEqual(w.model.page, page, "the run's page stays")
        XCTAssertTrue(w.log.lines.contains("[pairing] wizard: start ignored, a run is in flight"))
        XCTAssertTrue(w.drive(until: { first.isSet }))
        XCTAssertEqual(w.model.page.kind, .finished)
        XCTAssertFalse(w.pages.contains { $0.text == "The pairing wizard is already running." })
        // After it returned, a new run starts, on the same flow.
        w.run(.done)
        XCTAssertEqual(w.model.page.kind, .start)
        XCTAssertEqual(w.flows.count, 1)
    }

    /// v3:1614 and the brief: the wizard does not retry a stop by itself (WP6d's connect waits for a
    /// background cleanup); the owner's Retry is the next run.
    func testAStopIsNotRetriedByTheWizard() throws {
        let w = try WizardWorld()
        w.ring.connectFails = { _ in true }
        let page = w.run()
        XCTAssertEqual(page.kind, .stopped)
        XCTAssertEqual(page.step, .r5)
        w.drive(until: { false })
        XCTAssertEqual(w.model.runsStarted, 1)
        XCTAssertEqual(w.ring.connectCalls, 1)
        XCTAssertEqual(w.model.page, page)
        w.ring.connectFails = { _ in false }
        XCTAssertEqual(w.run(.retry).kind, .finished, "Retry resumes at R5")
        XCTAssertEqual(w.model.runsStarted, 2)
        XCTAssertEqual(w.flows.count, 1, "one flow for the app")
    }
}
