// The waiting page (amendment 22 item 5 and its test 5's WP6c part; amendment 28 §7.5): told by its step,
// a progress indicator and no button, not flashed for a grant that did not wait, and leaving it cancels
// run's task (amendment 23 §2). Then `run` returns `.stopped(at: .syncWait, …)` and the arming rule is
// re-checked once (amendment 28 §7.11).

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

#if DEBUG   // the scripted fakes (Sources/UI/Debug) exist in debug builds only (review item 18)
final class WizardWaitingTests: XCTestCase {
    /// Starts a run while a session of another ring runs, and drives it until RingCore shows the waiting page.
    private func waiting(_ w: WizardWorld) -> ResultFlag {
        XCTAssertEqual(w.gate.beginSession(serial: "OTHER", fromPairing: false), .started)
        let done = w.tap(.start, text: w.serial)
        w.drive(until: { w.prompt.lastShown?.step == .syncWait })
        return done
    }

    func testTheWaitingPageHasAProgressIndicatorAndNoButton() throws {
        let w = try WizardWorld()
        let done = waiting(w)
        w.clock.pass(WizardModel.waitingDelayMs)
        let page = w.look()
        XCTAssertEqual(page.kind, .waiting)
        XCTAssertEqual(page.step, .syncWait)
        XCTAssertTrue(page.showsProgress)
        XCTAssertEqual(page.buttons, [])
        XCTAssertEqual(page.entry, .none)
        XCTAssertEqual(page.text, PairingFlow.finishingSyncText)
        w.gate.endSession(serial: "OTHER")
        XCTAssertTrue(w.drive(until: { done.isSet }))
        XCTAssertEqual(w.model.page.kind, .finished)
    }

    /// U test 5 (WP6c): the page is told by its step, with any text; not by its text.
    func testTheWaitingPageIsToldByItsStepNotItsText() async throws {
        let w = try WizardWorld()
        let done = waiting(w)
        await w.prompt.show(step: .syncWait, message: "Any other words")
        w.clock.pass(WizardModel.waitingDelayMs)
        XCTAssertEqual(w.model.page.kind, .waiting)
        XCTAssertEqual(w.model.page.text, "Any other words")
        await w.prompt.show(step: .p1, message: PairingFlow.finishingSyncText)
        w.clock.pass(WizardModel.waitingDelayMs)
        XCTAssertEqual(w.model.page.kind, .working, "P1 with the waiting text is P1's page")
        XCTAssertEqual(w.model.page.step, .p1)
        XCTAssertEqual(w.model.page.buttons, [])
        w.gate.endSession(serial: "OTHER")
        XCTAssertTrue(w.drive(until: { done.isSet }))
    }

    /// `pairingWaits` is briefly true inside `enterPairing()` even when the grant does not wait, so RingCore
    /// may show the waiting page and P1 a moment later: the waiting page never shows.
    func testAGrantThatDidNotWaitDoesNotFlashTheWaitingPage() async throws {
        let w = try WizardWorld()
        let done = waiting(w)
        XCTAssertEqual(w.look().kind, .working, "RingCore's waiting page is not up yet")
        w.clock.pass(WizardModel.waitingDelayMs - 1)
        XCTAssertEqual(w.look().kind, .working)
        await w.prompt.show(step: .p1, message: "Checking your server.")
        w.clock.pass(10 * WizardModel.waitingDelayMs)
        XCTAssertEqual(w.look().step, .p1)
        // The real flow, whose session ends within the delay: its waiting page never shows either.
        w.gate.endSession(serial: "OTHER")
        XCTAssertTrue(w.drive(until: { done.isSet }))
        XCTAssertFalse(w.pages.contains { $0.kind == .waiting }, "\(w.pages.map(\.kind))")
        XCTAssertEqual(w.model.page.kind, .finished)
    }

    /// A23 §2, A28 §7.5 and §7.11: leaving the waiting page cancels run's task; run returns
    /// `.stopped(at: .syncWait, …)` with nothing sent and the gate as it was; the arming is re-checked once.
    func testLeavingTheWaitingPageCancelsTheRunAndRechecksTheArmingOnce() throws {
        let w = try WizardWorld()
        let done = waiting(w)
        w.clock.pass(WizardModel.waitingDelayMs)
        XCTAssertEqual(w.look().kind, .waiting)
        XCTAssertTrue(w.gate.pairingWaits)
        w.model.leave()
        XCTAssertTrue(w.drive(until: { done.isSet }))
        let page = w.model.page
        XCTAssertEqual(page.kind, .stopped)
        XCTAssertEqual(page.step, .syncWait)
        XCTAssertEqual(page.text, "You left while a sync was finishing. Nothing more was sent to the ring.")
        XCTAssertEqual(page.actions, [.retry, .done], "no wizard of this ring yet: the serial can be changed")
        XCTAssertEqual(w.rechecks, 1, "the re-check, once")
        XCTAssertFalse(w.gate.pairingWaits)
        XCTAssertFalse(w.gate.pairingActive)
        XCTAssertTrue(w.gate.sessionRunning(serial: "OTHER"), "the session was not touched")
        XCTAssertEqual(w.ring.totalCalls, 0)
        XCTAssertTrue(w.log.lines.contains("[pairing] wizard: the owner left the waiting page"))
        // Retry once the sync has finished: a new run on the same flow.
        w.gate.endSession(serial: "OTHER")
        XCTAssertEqual(w.run(.retry).kind, .finished)
        XCTAssertEqual(w.rechecks, 1)
        XCTAssertEqual(w.flows.count, 1)
    }

    /// Leaving before the waiting page has shown (within its delay) also leaves the wait.
    func testLeavingWithinTheDelayAlsoLeaves() throws {
        let w = try WizardWorld()
        let done = waiting(w)
        XCTAssertEqual(w.look().kind, .working)
        w.model.leave()
        XCTAssertTrue(w.drive(until: { done.isSet }))
        XCTAssertEqual(w.model.page.step, .syncWait)
        XCTAssertEqual(w.rechecks, 1)
        w.gate.endSession(serial: "OTHER")
    }

    /// Leaving any other page of the run changes nothing: the run goes on where it is.
    func testLeavingAnotherPageDoesNotCancel() throws {
        let w = try WizardWorld()
        let done = w.tap(.start, text: w.serial)
        w.drive(until: { w.model.page.kind == .question })
        let page = w.model.page
        w.model.leave()
        w.executor.runUntilIdle()
        XCTAssertEqual(w.model.page, page)
        XCTAssertTrue(w.drive(until: { done.isSet }))
        XCTAssertEqual(w.model.page.kind, .finished)
        XCTAssertEqual(w.rechecks, 0, "no re-check for a run that did not stop at the waiting page")
    }

    /// The re-check is made for `.stopped(at: .syncWait, …)` only.
    func testNoRecheckForOtherOutcomes() throws {
        let w = try WizardWorld()
        w.ring.connectFails = { _ in true }
        XCTAssertEqual(w.run().kind, .stopped)
        w.ring.connectFails = { _ in false }
        w.ring.authMode = { _ in .result(0x01) }
        XCTAssertEqual(w.run(.retry).kind, .latched)
        XCTAssertEqual(w.rechecks, 0)
    }
}
#endif
