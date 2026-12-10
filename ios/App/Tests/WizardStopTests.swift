// Stop and latch pages (amendment 28 §3.2, §3.4; WP5c's notes on latched outcomes): a stop page shows
// RingCore's text and adds no advice of its own; a latched outcome shows the latch page with `sync_latch`'s
// reason; R12's and R13's latch pages never offer Start over; no R2, R3 or R4 page unless run shows it; and
// after a cancelled latch, the pages of the next run on the no-result, R12 and R10 "refused" paths.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

#if DEBUG   // the scripted fakes (Sources/UI/Debug) exist in debug builds only (review item 18)
final class WizardStopTests: XCTestCase {
    /// A28 §3 test 4's phrases: advice no page may give while the flag is true.
    static let advice = ["reset the ring in the Oura app", "set the ring up again", "set up again with the Oura app",
                         "Forget This Device", "forget the ring", "Nothing has been changed"]

    /// The app's own words on every page: question prompts and button titles. None advises a reset or Forget
    /// This Device, or says Start over.
    private func assertNoAdviceOfItsOwn(_ pages: [WizardPage], file: StaticString = #filePath, line: UInt = #line) {
        for page in pages {
            let own = [page.prompt] + page.buttons.map(\.title).filter { $0 != "Start over" }
            for words in own {
                XCTAssertFalse(Self.advice.contains(where: words.contains), "the app's own advice: \(words)", file: file, line: line)
                XCTAssertFalse(words.contains("Start over"), "the app's own advice: \(words)", file: file, line: line)
            }
            if [.stopped, .latched].contains(page.kind) {
                XCTAssertEqual(page.prompt, "", file: file, line: line)
                XCTAssertEqual(page.entry, .none, file: file, line: line)
            }
        }
    }

    /// A stop page's text is the outcome's reason, as RingCore gave it.
    func testAStopPageShowsRingCoreTextAndNothingElse() throws {
        let w = try WizardWorld()
        let page = w.run(owner: { $0.step == .r2 ? (.no, "") : nil })
        XCTAssertEqual(page.kind, .stopped)
        XCTAssertEqual(page.step, .r2)
        XCTAssertEqual(page.text, "The ring was not reset. Nothing has been changed.")
        XCTAssertNil(page.latchReason)
        XCTAssertEqual(page.actions, [.retry, .startOver, .abandon])
        assertNoAdviceOfItsOwn(w.pages)
    }

    /// ios-core-state-2, ios-app-flow-1: a stop before any install offers "Abandon this pairing". It sends
    /// nothing, closes the wizard, and the start page shows again; a new run then opens a new wizard at P1.
    /// (With an install sent, the next test's stop offers no Abandon.)
    func testAbandonBeforeAnInstallShowsTheStartPageAgain() throws {
        let w = try WizardWorld()
        w.ring.connectFails = { _ in true }
        let stop = w.run()
        XCTAssertEqual(stop.step, .r5)
        XCTAssertEqual(stop.actions, [.retry, .startOver, .abandon])
        let calls = w.ring.totalCalls
        let done = w.tap(.abandon)
        XCTAssertTrue(w.drive(until: { done.isSet }))
        XCTAssertNil(w.wizard)
        XCTAssertEqual(w.model.page.kind, .start)
        XCTAssertEqual(w.model.page.entry, .serial)
        XCTAssertEqual(w.ring.totalCalls, calls, "abandoning sends nothing to the ring")
        XCTAssertTrue(w.log.lines.contains("[pairing] wizard: abandoned"))
        w.ring.connectFails = { _ in false }
        let before = w.pages.count
        XCTAssertEqual(w.run().kind, .finished)
        let steps = Array(w.pages.dropFirst(before)).compactMap { [.working, .question].contains($0.kind) ? $0.step : nil }
        XCTAssertEqual(steps.first, .p1, "a new wizard: \(steps)")
    }

    /// A28 §3.2 and §3.4: with the flag true (an install of this wizard was acknowledged, then R10's result 02
    /// set "refused" and kept the flag: not every install was refused outright, audit wizard-1) the stop shows
    /// §3.2's text from RingCore; Start over then leads to R5, and no R2, R3 or R4 page appears.
    func testWithTheFlagTrueTheStopAndTheNextRunShowOnlyRingCoresPages() throws {
        let w = try WizardWorld()
        w.ring.authMode = { n in n == 1 ? .result(0x02) : .normal }
        XCTAssertEqual(w.run().kind, .latched)
        w.tap(.clearStop)
        let page = w.run(.retry)
        XCTAssertEqual(page.kind, .stopped)
        XCTAssertEqual(page.step, .r9)
        XCTAssertEqual(page.text, PairingFlow.refusedCause + " " + PairingFlow.flagText)
        XCTAssertEqual(page.actions, [.retry, .startOver])
        XCTAssertEqual(w.wizard?.installSentBefore, true)
        let before = w.pages.count
        let next = w.run(.startOver)
        XCTAssertEqual(next.kind, .finished)
        let steps = Array(w.pages.dropFirst(before)).compactMap { [.working, .question].contains($0.kind) ? $0.step : nil }
        XCTAssertEqual(steps.first, .r5, "Start over led to R5")
        XCTAssertFalse(steps.contains { [.r1, .r2, .r3, .r4].contains($0) }, "\(steps)")
        XCTAssertEqual(w.flows.count, 2, "a new flow after Start over")
        assertNoAdviceOfItsOwn(w.pages)
        // From the refused install on (the flag true), RingCore's pages give no reset or Forget advice; R17's
        // list and the wizard-2 warning forbid Forget This Device.
        for page in w.pages.dropFirst(before - 1) where [.stopped, .latched, .working].contains(page.kind) && page.step != .r17 {
            let text = page.text.replacingOccurrences(of: "Do not use Forget This Device.", with: "")
            XCTAssertFalse(Self.advice.contains(where: text.contains) && !text.contains(PairingFlow.flagText), "\(page.text)")
        }
    }

    /// WP5c's note: for `.latched` the app shows the latch page with `sync_latch`'s reason. At R10 (result 01,
    /// the flag cleared) RingCore's latch page says to clear the stop and then tap Start over: the page
    /// offers only "Clear the stop", then Retry and Start over.
    func testALatchedOutcomeShowsTheLatchPageWithItsReason() throws {
        let w = try WizardWorld()
        w.ring.authMode = { _ in .result(0x01) }
        let page = w.run()
        let reason = try XCTUnwrap(w.state.syncLatch?.reason)
        XCTAssertEqual(page.kind, .latched)
        XCTAssertEqual(page.step, .r10)
        XCTAssertEqual(page.latchReason, reason)
        XCTAssertEqual(page.text, "The ring's sync is stopped: \(reason). " + PairingFlow.latchedStartOverToR2Text)
        XCTAssertEqual(page.actions, [.clearStop, .startOver])
        w.tap(.clearStop)
        XCTAssertNil(w.state.syncLatch)
        XCTAssertNil(w.model.page.latchReason)
        XCTAssertEqual(w.model.page.text, page.text, "RingCore's text stays")
        XCTAssertEqual(w.model.page.actions, [.retry, .startOver])
        XCTAssertTrue(w.log.lines.contains("[pairing] wizard: the stop was cleared"))
        assertNoAdviceOfItsOwn(w.pages)
    }

    /// A latch without a page of RingCore's (a refusal after authentication at R13): the latch page holds the
    /// reason, and RingCore's last progress page is not repeated as if it were about the latch; the key is on
    /// the ring, so the page says not to use Forget This Device (wizard-2).
    func testALatchWithoutRingCoresPageShowsTheReason() throws {
        let w = try WizardWorld()
        w.ring.refuseAfterAuth = { $0 == [0x2f, 0x03, 0x22, 0x02, 0x01] ? 0x01 : nil }
        let page = w.run()
        XCTAssertEqual(page.kind, .latched)
        XCTAssertEqual(page.latchReason, "the ring refused a command (2f 02 2f 01)")
        XCTAssertEqual(page.text, "Do not use Forget This Device.")
        XCTAssertEqual(page.actions, [.clearStop])
    }

    /// Required behaviour 5: a latch page shows `sync_latch`'s reason. The view shows `latchLine` above the
    /// page's text; on every page with the latch one of the two holds the reason, and `latchLine` does not
    /// repeat a reason RingCore's text already gives. Once the stop is cleared there is no latch line.
    func testEveryLatchPageShowsTheReasonInWhatTheViewBinds() throws {
        // R13: no page of RingCore's about the latch, so the page's text is only the Forget warning.
        let v = try WizardWorld()
        v.ring.refuseAfterAuth = { $0 == [0x2f, 0x03, 0x22, 0x02, 0x01] ? 0x01 : nil }
        let r13 = v.run()
        XCTAssertEqual(r13.text, "Do not use Forget This Device.")
        XCTAssertEqual(r13.latchLine, "Ring sync is stopped: the ring refused a command (2f 02 2f 01).")
        v.tap(.clearStop)
        XCTAssertNil(v.model.page.latchLine)

        // R10: RingCore's latch page names the reason itself.
        let w = try WizardWorld()
        w.ring.authMode = { _ in .result(0x01) }
        let r10 = w.run()
        XCTAssertTrue(r10.text.contains(try XCTUnwrap(r10.latchReason)))
        XCTAssertNil(r10.latchLine)

        // R9's stop with the latch set (a cancelled R10): RingCore's stop text does not name the reason.
        let u = try WizardWorld()
        try latched(u, reason: "authentication refused (result 01)") { $0.installState = .refused }
        let r9 = u.run()
        XCTAssertEqual(r9.kind, .stopped)
        XCTAssertFalse(r9.text.contains("authentication refused (result 01)"))
        XCTAssertEqual(r9.latchLine, "Ring sync is stopped: authentication refused (result 01).")

        for page in v.pages + w.pages + u.pages {
            guard let reason = page.latchReason else {
                XCTAssertNil(page.latchLine, "\(page)")
                continue
            }
            XCTAssertTrue(page.text.contains(reason) || page.latchLine?.contains(reason) == true, "\(page)")
        }
    }

    /// A28 §3.2: R12's and R13's latch pages never offer Start over (`startOver()` is refused there), before
    /// or after the stop is cleared.
    func testR12AndR13LatchPagesNeverOfferStartOver() throws {
        // R12: the reconnect test's authentication is refused.
        let w = try WizardWorld()
        w.ring.authMode = { n in n == 1 ? .normal : .result(0x01) }
        let r12 = w.run()
        XCTAssertEqual(r12.kind, .latched)
        XCTAssertEqual(r12.step, .r12)
        XCTAssertTrue(r12.text.hasSuffix(PairingFlow.reconnectFailureText))
        XCTAssertEqual(r12.actions, [.clearStop])
        w.tap(.clearStop)
        XCTAssertEqual(w.model.page.actions, [.retry])

        // R13: R13's own latch (a refused command), then on the Retry R13's authentication is refused.
        let v = try WizardWorld()
        v.ring.refuseAfterAuth = { $0 == [0x2f, 0x03, 0x22, 0x02, 0x01] ? 0x01 : nil }
        XCTAssertEqual(v.run().actions, [.clearStop])
        v.tap(.clearStop)
        XCTAssertEqual(v.model.page.actions, [.retry])
        v.ring.refuseAfterAuth = { _ in nil }
        let auths = v.ring.auths
        v.ring.authMode = { n in n <= auths ? .normal : .result(0x01) }
        let r13 = v.run(.retry)
        XCTAssertEqual(r13.kind, .latched)
        XCTAssertEqual(r13.step, .r13)
        XCTAssertTrue(r13.text.hasSuffix(PairingFlow.reconnectFailureText))
        XCTAssertEqual(r13.actions, [.clearStop])
        v.tap(.clearStop)
        XCTAssertEqual(v.model.page.actions, [.retry])
        for page in w.pages + v.pages { XCTAssertFalse(page.actions.contains(.startOver), "\(page)") }
    }

    // MARK: After a cancelled latch

    /// The state a cancelled latch leaves: the latch set, the wizard where it latched.
    private func latched(_ w: WizardWorld, reason: String, _ change: (inout WizardState) -> Void) throws {
        try seed(w, latch: reason, change)
    }

    /// A wizard past R9 (install acked, the flag true, `install_refused_only` false), changed by `change`, with
    /// the latch set to `latch` when given.
    private func seed(_ w: WizardWorld, latch: String?, _ change: (inout WizardState) -> Void) throws {
        try w.store.update { s in
            var wizard = WizardState(serial: w.serial, part: "reset", keySha256: nil, escrowConfirmed: true,
                                     offlineCopyConfirmed: true, ownerResetConfirmed: true, peripheralId: w.peripheralId,
                                     hardwareId: nil, firmware: nil, bootloader: nil, api: nil, promptSeen: true,
                                     probeClass: "r02", bondProven: true, resetEvidence: "A", installState: .acked,
                                     installAttempts: 1, installAckInferred: false, authOk: false,
                                     verifiedReported: false, reconnectOk: false, bundlingApproved: false,
                                     installSentBefore: true)
            change(&wizard)
            s.wizard = wizard
            s.syncLatch = latch.map { Pause(reason: $0, atMs: WizardWorld.start) }
        }
    }

    /// The no-result path (R10 resumed) and the R12 path: the next run returns `.latched`, and the page is
    /// the latch page with the reason, offering only "Clear the stop", then no Start over.
    func testAfterACancelledLatchTheNoResultAndR12PathsShowTheLatchPage() throws {
        for (reason, resume) in [(PairingFlow.noResultLatchReason, PairingStep.r10), ("authentication refused (result 01)", .r12)] {
            let w = try WizardWorld()
            try latched(w, reason: reason) { wizard in
                if resume == .r12 {
                    wizard.authOk = true
                    wizard.verifiedReported = true
                }
            }
            let page = w.run()
            XCTAssertEqual(page.kind, .latched, "\(resume)")
            XCTAssertEqual(page.latchReason, reason)
            XCTAssertEqual(page.actions, [.clearStop])
            XCTAssertEqual(w.ring.connectCalls, 0, "nothing connects while the latch is set")
            w.tap(.clearStop)
            XCTAssertEqual(w.model.page.actions, [.retry], "\(resume): acked, so no Start over")
        }
    }

    /// The R10 "refused" path: run returns `.stopped(at: .r9, …)` with "Clear the stop on this page" advice
    /// (RingCore's text, either form of the flag), and the R9 page shows the latch so it can be cleared.
    func testAfterACancelledLatchTheR10RefusedPathShowsTheLatchOnTheR9Page() throws {
        for flag in [false, true] {
            let w = try WizardWorld()
            let reason = "authentication refused (result \(flag ? "02" : "01"))"
            try latched(w, reason: reason) { wizard in
                wizard.installState = .refused
                wizard.installSentBefore = flag
            }
            let page = w.run()
            XCTAssertEqual(page.kind, .stopped)
            XCTAssertEqual(page.step, .r9)
            XCTAssertEqual(page.text, PairingFlow.refusedCause + " "
                + (flag ? PairingFlow.flagLatchedText : PairingFlow.latchedStartOverToR2Text))
            XCTAssertTrue(page.text.contains("Clear the stop on this page"))
            // gap-g5-1: R10's authentication was attempted and refused; the page names it.
            XCTAssertTrue(page.text.contains("at the authentication that checks it"), page.text)
            XCTAssertFalse(page.text.contains("No authentication is attempted."), page.text)
            XCTAssertEqual(page.latchReason, reason, "the latch is on the page")
            XCTAssertEqual(page.actions, [.clearStop, .startOver])
            w.tap(.clearStop)
            XCTAssertNil(w.state.syncLatch)
            XCTAssertEqual(w.model.page.actions, [.retry, .startOver])
            XCTAssertEqual(w.model.page.text, page.text)
        }
    }

    // MARK: Start over while the latch is set

    /// A28 §3.2: on a latched page where `startOver()` is allowed, "Clear the stop" and "Start over" go in
    /// either order. Start over keeps the latch and nothing connects until it is cleared; both orders end
    /// in the same run from where Start over leads (R1 and R2 with the flag false, R5 with it true).
    func testOnALatchedPageStartOverAndClearTheStopGoInEitherOrder() throws {
        // The flag false: R10's refusal (result 01) latches and clears the flag. The flag true: a cancelled
        // latch on R10's "refused" path, whose next run stops at R9 with the latch on the page.
        let cases: [(name: String, flag: Bool, setUp: (WizardWorld) throws -> Void)] = [
            ("R10 refused, flag false", false, { w in w.ring.authMode = { _ in .result(0x01) } }),
            ("R9 after a cancelled latch, flag true", true, { [unowned self] w in
                try latched(w, reason: "authentication refused (result 02)") { wizard in
                    wizard.installState = .refused
                    wizard.installSentBefore = true
                }
            }),
        ]
        for c in cases {
            var ends: [(page: WizardPage, steps: [PairingStep])] = []
            for startOverFirst in [false, true] {
                let context = "\(c.name), \(startOverFirst ? "Start over first" : "Clear the stop first")"
                let w = try WizardWorld()
                try c.setUp(w)
                let latchedPage = w.run()
                XCTAssertNotNil(latchedPage.latchReason, context)
                XCTAssertEqual(latchedPage.actions, [.clearStop, .startOver], context)
                let reason = try XCTUnwrap(w.state.syncLatch?.reason, context)
                XCTAssertEqual(w.state.wizard?.installSentBefore, c.flag, context)
                w.ring.authMode = { _ in .normal }
                let runs = w.model.runsStarted
                let connects = w.ring.connectCalls
                let before = w.pages.count
                let end: WizardPage
                if startOverFirst {
                    let done = w.tap(.startOver)
                    XCTAssertTrue(w.drive(until: { done.isSet }), context)
                    XCTAssertEqual(w.state.syncLatch?.reason, reason, "\(context): Start over keeps the latch")
                    XCTAssertTrue(w.log.lines.contains("[pairing] wizard: start over"), context)
                    XCTAssertEqual(w.model.runsStarted, runs, "\(context): no run while the latch is set")
                    XCTAssertEqual(w.ring.connectCalls, connects, context)
                    XCTAssertEqual(w.model.page.actions, c.flag ? [.clearStop] : [.clearStop, .abandon], "\(context): Start over is done")
                    XCTAssertEqual(w.model.page.text, latchedPage.text, "\(context): RingCore's text stays")
                    end = w.run(.clearStop)
                } else {
                    w.run(.clearStop)
                    XCTAssertNil(w.state.syncLatch, context)
                    XCTAssertEqual(w.model.runsStarted, runs, "\(context): clearing alone does not run")
                    XCTAssertEqual(w.model.page.actions, [.retry, .startOver], context)
                    end = w.run(.startOver)
                }
                XCTAssertNil(w.state.syncLatch, context)
                XCTAssertEqual(w.model.runsStarted, runs + 1, context)
                let steps = w.pages.dropFirst(before).compactMap { [.working, .question].contains($0.kind) ? $0.step : nil }
                // The flag false: from the first pages (R1's page, then R2); true: from R5, no R1 to R4 page.
                XCTAssertEqual(steps.first, c.flag ? .r5 : .r1, "\(context): \(steps)")
                XCTAssertEqual(steps.contains(.r2), !c.flag, "\(context): \(steps)")
                ends.append((end, steps))
                assertNoAdviceOfItsOwn(w.pages)
            }
            XCTAssertEqual(ends[0].page, ends[1].page, "\(c.name): the same end in either order")
            XCTAssertEqual(ends[0].steps.reduce(into: [PairingStep]()) { if $0.last != $1 { $0.append($1) } },
                           ends[1].steps.reduce(into: [PairingStep]()) { if $0.last != $1 { $0.append($1) } }, c.name)
        }
    }

    // MARK: Start over belongs to the open wizard's ring

    /// `PairingFlow.startOver()` resets the open wizard, whichever ring it is for. A run for another serial
    /// stops at P1 ("A pairing for another ring is open"); its page must not offer Start over, and a Start
    /// over tapped anyway must not rewrite the saved ring's install state or attempt count.
    func testStartOverForAnotherSerialLeavesTheSavedRingAlone() throws {
        let w = try WizardWorld()
        try w.store.update { s in
            s.wizard = WizardState(serial: "RING0002", part: "reset", keySha256: nil, escrowConfirmed: true,
                                   offlineCopyConfirmed: true, ownerResetConfirmed: true, peripheralId: nil,
                                   hardwareId: nil, firmware: nil, bootloader: nil, api: nil, promptSeen: true,
                                   probeClass: "r02", bondProven: true, resetEvidence: "A", installState: .refused,
                                   installAttempts: 1, installAckInferred: false, authOk: false,
                                   verifiedReported: false, reconnectOk: false, bundlingApproved: false)
        }
        let saved = try XCTUnwrap(w.state.wizard)
        let page = w.run()   // serial RING0001
        XCTAssertEqual(page.kind, .stopped)
        XCTAssertEqual(page.step, .p1)
        XCTAssertFalse(page.actions.contains(.startOver), "Start over would reset RING0002's wizard: \(page.actions)")
        // A Start over from an earlier page: testAStaleStartOverLeavesAnotherRingsWizardAlone.
        XCTAssertEqual(w.state.wizard, saved, "the saved ring's wizard is untouched")
        XCTAssertEqual(w.state.wizard?.installState, .refused)
        XCTAssertEqual(w.state.wizard?.installAttempts, 1)
    }

    /// The same through `startOver()`'s own check: a page of RING0001's offered Start over, and the saved
    /// wizard is RING0002's by the time it is tapped. The page is read from the state at each draw (review
    /// item 8), so a later draw no longer offers it; the button drawn before the change is caught by Start
    /// over's claim, which checks the page the state now makes (review item 15). Both leave RING0002's alone.
    func testAStaleStartOverLeavesAnotherRingsWizardAlone() throws {
        let w = try WizardWorld()
        let page = w.run(owner: { $0.step == .r2 ? (.no, "") : nil })
        XCTAssertEqual(page.actions, [.retry, .startOver, .abandon])
        let other: (inout WizardState) -> Void = { wz in
            wz.serial = "RING0002"
            wz.installState = .refused
            wz.installAttempts = 1
        }
        // The button as drawn (RING0001's page); read 1 after it is the claim's page check (each later read:
        // testAStartOverChecksTheSerialInsideItsOwnUpdate).
        let startOver = page.button(.startOver)
        let direct = StateStore(files: w.files, directory: w.files.root, notifier: SilentNotifier())
        w.hooks.beforeRead(1) { try! direct.update { s in other(&s.wizard!) } }
        let runs = w.model.runsStarted
        let done = w.perform(startOver)
        XCTAssertTrue(w.drive(until: { done.isSet }))
        let saved = try XCTUnwrap(w.state.wizard)
        XCTAssertEqual(saved.serial, "RING0002", "the change landed between the two reads")
        XCTAssertEqual(saved.installState, .refused, "the saved ring's wizard is untouched")
        XCTAssertEqual(saved.installAttempts, 1)
        XCTAssertEqual(w.model.runsStarted, runs, "no run")
        XCTAssertFalse(w.log.lines.contains("[pairing] wizard: start over"))
        XCTAssertEqual(w.model.page.actions, [.retry, .done], "a later draw offers no Start over")
    }

    /// Review item 16: the same change before each read a Start over makes, up to and including
    /// `PairingFlow.startOver`'s own update (the reviewer's `beforeRead(3)` at 0d40327). The serial is checked
    /// inside that update, so RING0002's wizard is untouched whichever read the change lands before.
    func testAStartOverChecksTheSerialInsideItsOwnUpdate() throws {
        var refusedInTheUpdate = false
        for n in 1 ... 10 {
            let w = try WizardWorld()
            let page = w.run(owner: { $0.step == .r2 ? (.no, "") : nil })
            XCTAssertEqual(page.actions, [.retry, .startOver, .abandon])
            let startOver = page.button(.startOver)   // as drawn, before the change
            let direct = StateStore(files: w.files, directory: w.files.root, notifier: SilentNotifier())
            let swapped = ResultFlag()
            w.hooks.beforeRead(n) {
                try! direct.update { s in
                    s.wizard!.serial = "RING0002"
                    s.wizard!.installState = .refused
                    s.wizard!.installAttempts = 1
                }
                swapped.set()
            }
            let runs = w.model.runsStarted
            let done = w.perform(startOver)
            XCTAssertTrue(w.drive(until: { done.isSet }), "read \(n)")
            guard swapped.isSet else { break }   // past the last read the Start over makes
            let saved = try XCTUnwrap(w.state.wizard)
            XCTAssertEqual(saved.serial, "RING0002", "read \(n)")
            XCTAssertEqual(saved.installState, .refused, "read \(n): the saved ring's wizard is untouched")
            XCTAssertEqual(saved.installAttempts, 1, "read \(n)")
            refusedInTheUpdate = refusedInTheUpdate || w.log.lines.contains("[pairing] wizard: start over refused")
            // A change after the reset is not a race with it: its run follows, and stops at P1 for RING0002's.
            if w.log.lines.contains("[pairing] wizard: start over") { break }
            XCTAssertEqual(w.model.runsStarted, runs, "read \(n): no run")
        }
        XCTAssertTrue(refusedInTheUpdate, "a change landed just before PairingFlow.startOver's own update")
    }

    // MARK: Stale actions

    /// Review item 15, the reviewer's schedule: the page's Clear is drawn for latch A; the status screen clears
    /// A, and a background drain sets latch B (DrainEngine.swift:772), which the page now shows. The Clear
    /// drawn for A, tapped late, must leave B (which the owner never saw on that page) and its page alone.
    func testAClearDrawnForOneLatchLeavesALatchSetSinceAlone() throws {
        let w = try WizardWorld()
        w.ring.authMode = { _ in .result(0x01) }
        let page1 = w.run()
        XCTAssertEqual(page1.actions, [.clearStop, .startOver])
        let clear = page1.button(.clearStop)
        try w.store.clearLatch()
        let later = Pause(reason: "Later independent drain stop", atMs: w.clock.nowMs())
        try w.store.update { $0.syncLatch = later }
        let page2 = w.model.page
        XCTAssertTrue(page2.lines.map(\.text).joined(separator: "\n").contains(later.reason))
        let done = w.perform(clear)
        XCTAssertTrue(w.drive(until: { done.isSet }))
        XCTAssertEqual(w.state.syncLatch, later, "the latch set since survives")
        XCTAssertEqual(w.model.page, page2, "and the page still shows it")
    }

    /// Review item 15, the reviewer's third schedule: after a valid Clear the page offers Retry; a background
    /// drain then sets another latch, which takes Retry off the page without moving the epoch. The Retry
    /// drawn before it starts no run, and the page (with the new latch) stays.
    func testARetryALatchTookOffThePageStartsNoRun() throws {
        let w = try WizardWorld()
        w.ring.authMode = { _ in .result(0x01) }
        XCTAssertEqual(w.run().actions, [.clearStop, .startOver])
        let cleared = w.tap(.clearStop)
        XCTAssertTrue(w.drive(until: { cleared.isSet }))
        let page1 = w.model.page
        XCTAssertNil(w.state.syncLatch)
        let retry = page1.button(.retry)
        XCTAssertNotNil(retry, "\(page1.actions)")
        try w.store.update { $0.syncLatch = Pause(reason: "Later independent drain stop", atMs: w.clock.nowMs()) }
        let page2 = w.model.page
        XCTAssertFalse(page2.actions.contains(.retry), "\(page2.actions)")
        let runs = w.model.runsStarted
        let done = w.perform(retry)
        XCTAssertTrue(w.drive(until: { done.isSet }))
        XCTAssertEqual(w.model.runsStarted, runs, "no run")
        XCTAssertEqual(w.model.page, page2)
    }

    /// No false drop: a Retry drawn on a page, tapped after redraws and a change that leaves Retry on the page
    /// (an upload pause, which the wizard's page does not show), still starts its run.
    func testARetryStillOfferedAfterARedrawStillRuns() throws {
        let w = try WizardWorld()
        let owner: (WizardPage) -> (WizardPage.Action, String)? = { $0.step == .r2 ? (.no, "") : nil }
        let page1 = w.run(owner: owner)
        let retry = page1.button(.retry)
        XCTAssertNotNil(retry)
        try w.store.update { $0.uploadPause = Pause(reason: "rejected", atMs: w.clock.nowMs()) }
        for _ in 0 ..< 3 { XCTAssertEqual(w.model.page.actions, page1.actions) }
        let runs = w.model.runsStarted
        let done = w.perform(retry)
        XCTAssertTrue(w.drive(until: { done.isSet }, owner: owner))
        XCTAssertEqual(w.model.runsStarted, runs + 1, "the Retry ran")
    }

    /// Review item 15, the other buttons: each carries its page's epoch, not the one current when it is
    /// performed. Page 1's Retry, tapped after another run has put up page 2, starts no run.
    func testARetryDrawnOnAnEarlierPageStartsNoRun() throws {
        let w = try WizardWorld()
        let owner: (WizardPage) -> (WizardPage.Action, String)? = { $0.step == .r2 ? (.no, "") : nil }
        let page1 = w.run(owner: owner)
        let retry = page1.button(.retry)
        XCTAssertNotNil(retry)
        let page2 = w.run(.retry, owner: owner)
        XCTAssertEqual(page2.actions, page1.actions)
        let runs = w.model.runsStarted
        let done = w.perform(retry)
        XCTAssertTrue(w.drive(until: { done.isSet }, owner: owner))
        XCTAssertEqual(w.model.runsStarted, runs, "no run")
        XCTAssertEqual(w.model.page, page2, "page 2 is unchanged")
    }

    /// Review item 15, across a run: page 1's Clear is kept while the latch is cleared on the status screen and
    /// a Start over's run latches again (page 2). Page 1's Clear, tapped late, clears nothing and page 2 stays.
    func testAClearFromAnEarlierPageLeavesTheNextRunsLatchAlone() throws {
        let w = try WizardWorld()
        w.ring.authMode = { _ in .result(0x01) }
        let page1 = w.run()
        let first = try XCTUnwrap(w.state.syncLatch)
        let clear = page1.button(.clearStop)
        try w.store.clearLatch()
        w.clock.pass(60_000)
        w.ring.key = nil   // reset again in the Oura app
        let page2 = w.run(.startOver)
        let second = try XCTUnwrap(w.state.syncLatch, "the run latched again")
        XCTAssertNotEqual(second, first)
        XCTAssertTrue(page2.actions.contains(.clearStop))
        let done = w.perform(clear)
        XCTAssertTrue(w.drive(until: { done.isSet }))
        XCTAssertEqual(w.state.syncLatch, second, "nothing cleared")
        XCTAssertEqual(w.model.page, page2, "page 2 is unchanged")
    }

    /// The reviewer's repro: "Clear the stop" clears the latch, and its thread pauses before it puts up the
    /// page without the latch. Meanwhile the owner taps Start over on the latch page, and that run stops at
    /// R5. The paused Clear then belongs to an outcome no longer shown: it must not put the old R10 page
    /// back over the R5 stop.
    func testAStaleClearDoesNotOverwriteALaterRunsPage() throws {
        let w = try WizardWorld()
        w.ring.authMode = { _ in .result(0x01) }
        let latched = w.run()
        XCTAssertEqual(latched.step, .r10)
        XCTAssertEqual(latched.actions, [.clearStop, .startOver])
        w.modelLog.hold("[pairing] wizard: the stop was cleared")
        let clear = try XCTUnwrap(latched.button(.clearStop))
        let cleared = offSimulation { [model = w.model!] in await model.perform(clear) }
        XCTAssertTrue(w.modelLog.waitHeld(), "the Clear never cleared the latch")
        XCTAssertNil(w.state.syncLatch)
        w.ring.connectFails = { _ in true }
        let r5 = w.run(.startOver)
        XCTAssertEqual(r5.kind, .stopped)
        XCTAssertEqual(r5.step, .r5)
        w.modelLog.release()
        XCTAssertTrue(cleared.waitSet(), "the Clear never returned")
        XCTAssertEqual(w.model.page, r5, "the stale Clear's page was dropped")
    }

    /// The same for Start over's continuation: Start over on the latch page pauses after
    /// `PairingFlow.startOver()`. Meanwhile the owner clears the stop and taps Retry, and that run stops at
    /// R5. The paused Start over must not start a run of its own over the R5 stop, nor change its page.
    func testAStaleStartOverDoesNotStartARunOverALaterRunsPage() throws {
        let w = try WizardWorld()
        w.ring.authMode = { _ in .result(0x01) }
        let latched = w.run()
        XCTAssertEqual(latched.actions, [.clearStop, .startOver])
        w.modelLog.hold("[pairing] wizard: start over")
        let startOver = try XCTUnwrap(latched.button(.startOver))
        let startedOver = offSimulation { [model = w.model!] in await model.perform(startOver) }
        XCTAssertTrue(w.modelLog.waitHeld(), "Start over never reached PairingFlow.startOver()")
        w.tap(.clearStop)
        XCTAssertNil(w.state.syncLatch)
        XCTAssertEqual(w.model.page.actions, [.retry, .startOver, .abandon])
        w.ring.connectFails = { _ in true }
        let r5 = w.run(.retry)
        XCTAssertEqual(r5.kind, .stopped)
        XCTAssertEqual(r5.step, .r5)
        let runs = w.model.runsStarted
        w.modelLog.release()
        // A run it started would run on its own thread, with real time: give it the patience of one.
        XCTAssertTrue(startedOver.waitSet(), "Start over never returned")
        XCTAssertEqual(w.model.runsStarted, runs, "the stale Start over started no run")
        XCTAssertTrue(w.log.lines.contains("[pairing] wizard: start dropped, its page is gone"))
        XCTAssertEqual(w.model.page, r5, "the stale Start over's page was dropped")
    }

    /// Final review (O3), from the reviewer's probe: the latched page's Start over, tapped once, leaves the page
    /// without Start over (same epoch). After the background's retry has made the flow again, a second tap of
    /// that same drawn button does nothing: no second reset.
    func testAStartOverTappedAgainAfterItsOwnStartOverDoesNothing() throws {
        let w = try WizardWorld()
        w.ring.authMode = { _ in .result(0x01) }
        let latched = w.run()
        XCTAssertEqual(latched.actions, [.clearStop, .startOver])
        let over = try XCTUnwrap(latched.button(.startOver))
        let first = w.perform(over)
        XCTAssertTrue(w.drive(until: { first.isSet }))
        XCTAssertEqual(w.model.page.actions, [.clearStop, .abandon])
        let resets = { w.log.lines.filter { $0 == "[pairing] wizard: start over" }.count }
        XCTAssertEqual(resets(), 1)
        let retried = w.spawn { await w.model.retryPending(serial: w.serial) }
        XCTAssertTrue(w.drive(until: { retried.isSet }))
        let second = w.perform(over)
        XCTAssertTrue(w.drive(until: { second.isSet }))
        XCTAssertEqual(resets(), 1, "the drawn Start over acted again after the page stopped offering it")
    }

    /// Final review (O3), with the latch cleared on the status screen in between: the page then offers Retry,
    /// not Start over, and the Start over drawn on the latched page starts no run.
    func testAStartOverTappedAgainAfterTheStatusClearStartsNoRun() throws {
        let w = try WizardWorld()
        w.ring.authMode = { _ in .result(0x01) }
        let over = try XCTUnwrap(w.run().button(.startOver))
        let first = w.perform(over)
        XCTAssertTrue(w.drive(until: { first.isSet }))
        let status = StatusModel(state: w.store, files: w.files, clock: w.clock, log: w.log, server: { .none }, wake: {})
        status.perform(try XCTUnwrap(status.clearAction))
        XCTAssertNil(w.state.syncLatch)
        XCTAssertFalse(w.model.page.actions.contains(.startOver), "\(w.model.page.actions)")
        let retried = w.spawn { await w.model.retryPending(serial: w.serial) }
        XCTAssertTrue(w.drive(until: { retried.isSet }))
        let runs = w.model.runsStarted
        let second = w.perform(over)
        XCTAssertTrue(w.drive(until: { second.isSet }, owner: { $0.step == .r2 ? (.no, "") : nil }))
        XCTAssertEqual(w.model.runsStarted, runs, "a Start over the page no longer offered started a run")
    }

    // MARK: Review item 3+

    /// Review item 3+: on R9's, R10's, R12's and R13's pages the text the view shows (`lines`, which it
    /// draws and nothing else) holds the stop's reason and the latch's reason.
    func testTheVisibleTextHoldsTheReasonOnR9R10R12AndR13() throws {
        let r9 = try WizardWorld()
        try latched(r9, reason: "authentication refused (result 01)") { $0.installState = .refused }
        let r10 = try WizardWorld()
        r10.ring.authMode = { _ in .result(0x01) }
        let r12 = try WizardWorld()
        r12.ring.authMode = { n in n == 1 ? .normal : .result(0x01) }
        let r13 = try WizardWorld()
        r13.ring.refuseAfterAuth = { $0 == [0x2f, 0x03, 0x22, 0x02, 0x01] ? 0x01 : nil }
        for (step, w) in [(PairingStep.r9, r9), (.r10, r10), (.r12, r12), (.r13, r13)] {
            let page = w.run()
            let visible = page.lines.map(\.text).joined(separator: "\n")
            XCTAssertEqual(page.step, step, "\(page)")
            let latch = try XCTUnwrap(w.state.syncLatch?.reason, "\(step)")
            XCTAssertTrue(visible.contains(latch), "\(step): the latch's reason is not shown: \(visible)")
            if page.kind == .stopped { XCTAssertTrue(visible.contains(page.text) && !page.text.isEmpty, "\(step)") }
            XCTAssertFalse(visible.isEmpty)
        }
    }

    // MARK: Review item 8

    /// Item 8: the stop cleared on the status screen is gone from the wizard's page too, at its next draw:
    /// no latch reason and no "Clear the stop", but Retry.
    func testAStopClearedOnTheStatusScreenIsGoneFromTheWizard() throws {
        let w = try WizardWorld()
        w.ring.authMode = { _ in .result(0x01) }
        XCTAssertEqual(w.run().actions, [.clearStop, .startOver])
        let status = StatusModel(state: w.store, files: w.files, clock: w.clock, log: w.log, server: { .none }, wake: {})
        status.perform(try XCTUnwrap(status.clearAction))
        XCTAssertNil(w.state.syncLatch)
        let page = w.model.page
        XCTAssertNil(page.latchReason)
        XCTAssertFalse(page.actions.contains(.clearStop), "\(page.actions)")
        XCTAssertEqual(page.actions, [.retry, .startOver])
    }

    /// P1's key restore sends nothing to the ring, so its stop keeps Retry while the absent-key latch is set:
    /// a mistyped key, Retry, then the right key restores it (WP-P C).
    func testAMistypedRestoreKeyCanBeRetriedWhileTheLatchIsSet() throws {
        let w = try WizardWorld()
        XCTAssertEqual(w.run().kind, .finished)
        let key = try XCTUnwrap(w.keys.key(serial: w.serial))
        try w.keys.store(key: [], serial: w.serial)   // no usable key on this phone (WP-P E)
        try w.store.update { $0.syncLatch = Pause(reason: DrainEngine.noKeyReason, atMs: 1) }
        w.tap(.done)
        let writes = w.ring.writes.count
        let mistyped = w.run(owner: { $0.entry == .key ? (.submit, hexString(key.map { $0 ^ 0xff })) : nil })
        XCTAssertEqual(mistyped.step, .p2)
        XCTAssertEqual(mistyped.actions, [.retry, .clearStop])
        let restored = w.run(.retry, owner: { $0.entry == .key ? (.submit, hexString(key)) : nil })
        XCTAssertEqual(restored.text, PairingFlow.keyRestoredText)
        XCTAssertEqual(restored.actions, [.clearStop], "the key is back: Retry would change nothing")
        XCTAssertEqual(try w.keys.key(serial: w.serial), key)
        XCTAssertNotNil(w.state.syncLatch, "cleared by the owner")
        XCTAssertEqual(w.ring.writes.count, writes, "nothing sent to the ring")
    }

    /// The restore's stops keep Retry while latched only where Retry can change the outcome (WP-P C): a
    /// mistyped key, no escrow yet, the server not reached; not once the key is back, nor while R11's report
    /// is pending. Only the restore's: not a stop at another step, nor a P2 stop of an open wizard (a pairing).
    func testOnlyRestoreStopsThatRetryCanChangeKeepRetryWhileLatched() {
        let latched = AppState(v: 1, rings: [:], outbox: [], tzLog: [], lastTz: nil, rejectionsInARow: 0,
                               syncLatch: Pause(reason: DrainEngine.noKeyReason, atMs: 1), uploadPause: nil,
                               drainPause: nil, wizard: nil)
        func actions(_ reason: String) -> [WizardPage.Action] {
            WizardModel.outcomePage(.stopped(at: .p2, reason: reason), serial: "RING0001", lastShown: nil, state: latched).actions
        }
        for reason in ["That key is not the one your server holds (its fingerprint differs).",
                       PairingFlow.noEscrowToRestoreText, "Your server could not be reached."] {
            XCTAssertEqual(actions(reason), [.retry, .clearStop], reason)
        }
        for reason in [PairingFlow.keyRestoredText, PairingFlow.restoreUnverifiedText] {
            XCTAssertEqual(actions(reason), [.clearStop], reason)
        }
        let mistyped = "That key is not the one your server holds (its fingerprint differs)."
        XCTAssertEqual(WizardModel.outcomePage(.stopped(at: .p1, reason: mistyped), serial: "RING0001", lastShown: nil,
                                               state: latched).actions, [.clearStop], "not P2")
        var pairing = latched
        pairing.wizard = WizardState(serial: "RING0001", part: "prepare", keySha256: nil, escrowConfirmed: false,
                                     offlineCopyConfirmed: false, ownerResetConfirmed: false, peripheralId: nil,
                                     hardwareId: nil, firmware: nil, bootloader: nil, api: nil, promptSeen: false,
                                     probeClass: nil, bondProven: false, resetEvidence: nil, installState: .none,
                                     installAttempts: 0, installAckInferred: false, authOk: false,
                                     verifiedReported: false, reconnectOk: false, bundlingApproved: false)
        XCTAssertEqual(WizardModel.outcomePage(.stopped(at: .p2, reason: mistyped), serial: "RING0001", lastShown: nil,
                                               state: pairing).actions, [.clearStop, .abandon], "a wizard of this ring is open")
    }

    /// Ruling E with the shipped key store: a Keychain item that is not 16 bytes makes KeychainStore throw
    /// `keyLength`. The drain latches as for no key, and P1 then restores the server's key over the item.
    func testAKeychainItemOfTheWrongLengthLatchesAndIsRestored() throws {
        let backend = InMemoryKeychain()
        let w = try WizardWorld(keys: KeychainStore(backend: backend, random: FixedRandom(output: Array(0x40 ..< 0x50))))
        XCTAssertEqual(w.run().kind, .finished)
        let key = try XCTUnwrap(w.keys.key(serial: w.serial))
        backend.plant(KeychainItem(service: "ring-key", account: w.serial, data: Array(key.prefix(15))))
        XCTAssertThrowsError(try w.keys.key(serial: w.serial)) { XCTAssertEqual($0 as? KeychainError, .keyLength) }
        let engine = w.makeEngine()
        let done = w.spawn { [serial = w.serial] in _ = await engine.runSession(serial: serial) }
        XCTAssertTrue(w.drive(until: { done.isSet }), "the session never ended")
        XCTAssertEqual(w.state.syncLatch?.reason, DrainEngine.noKeyReason)
        w.tap(.done)
        let restored = w.run(owner: { $0.entry == .key ? (.submit, hexString(key)) : nil })
        XCTAssertEqual(restored.text, PairingFlow.keyRestoredText)
        XCTAssertEqual(try w.keys.key(serial: w.serial), key)
    }

    // MARK: PKG-4 (audit wizard-1, wizard-2, wizard-3)

    /// wizard-2: once an install of this wizard was sent, or its authentication passed, every stop and latch
    /// page the owner sees says not to use Forget This Device: R9 unknown, R10 (also resumed and latched),
    /// R12, R13 (latched, resumed), R16. Not wizard-1's stop: the key is not on the ring there (the review).
    /// Literal texts: the sweep also builds without PKG-4.
    func testEveryStopOnceTheKeyMayBeOnTheRingForbidsForget() throws {
        var worlds: [(name: String, world: WizardWorld)] = []
        func add(_ name: String, _ setUp: (WizardWorld) throws -> Void, then: [WizardPage.Action] = []) throws {
            let w = try WizardWorld()
            try setUp(w)
            w.run()
            for action in then { w.run(action) }
            worlds.append((name, w))
        }
        try add("R9 unknown, no connection", { w in
            try seed(w, latch: nil) { $0.installState = .unknown }
            w.ring.connectFails = { _ in true }
        })
        try add("R10 no result, then resumed with no connection", { $0.ring.authMode = { $0 == 1 ? .silence : .normal } })
        let r10 = try XCTUnwrap(worlds.last?.world)
        r10.ring.connectFails = { _ in true }
        XCTAssertEqual(r10.run(.retry).step, .r10)
        try add("R10 two without a result (latch)", { $0.ring.authMode = { _ in .silence } }, then: [.retry])
        try add("R10 result 02 (latch, the flag kept)", { $0.ring.authMode = { _ in .result(0x02) } })
        try add("R12 no connection", { $0.ring.connectFails = { $0 == 3 } })
        try add("R13 refused command (latch)", { $0.ring.refuseAfterAuth = { $0 == [0x2f, 0x03, 0x22, 0x02, 0x01] ? 0x01 : nil } })
        try add("R13 resumed, no connection", { w in
            try seed(w, latch: nil) { wizard in
                wizard.authOk = true
                wizard.verifiedReported = true
                wizard.reconnectOk = true
            }
            w.ring.connectFails = { _ in true }
        })
        try add("R16 did not finish", { $0.ring.connectFails = { $0 == 4 } })   // R5, R7, R12, then R16's session
        for (name, w) in worlds {
            let wizard = try XCTUnwrap(w.wizard, name)
            XCTAssertTrue(wizard.installSentBefore || wizard.authOk, "\(name): an install was sent")
            let stops = w.pages.filter { [.stopped, .latched].contains($0.kind) }
            XCTAssertFalse(stops.isEmpty, name)
            for page in stops {
                let visible = page.lines.map(\.text).joined(separator: " ")
                XCTAssertTrue(visible.lowercased().contains("do not use forget this device"), "\(name) at \(String(describing: page.step)): \(visible)")
            }
        }
    }

    /// wizard-3: after the owner reset the ring at R2, R5 to R8's stops no longer say "Nothing has been changed
    /// on the ring": they say the ring is reset, and offer finishing now or the Oura app. Abandon there does not
    /// close silently: the start page says what to do with the reset ring, until the next run. Before the
    /// reset an Abandon says nothing.
    func testAfterTheOwnersResetStopsSayTheRingIsResetAndAbandonSaysWhatToDo() throws {
        let w = try WizardWorld()
        w.ring.connectFails = { _ in true }
        let stop = w.run()
        XCTAssertEqual(stop.step, .r5)
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, true)
        XCTAssertFalse(stop.text.contains("Nothing has been changed"), stop.text)
        XCTAssertTrue(stop.text.contains("you reset it in the Oura app"), stop.text)
        XCTAssertTrue(stop.text.contains("tap Retry to finish the pairing now, or set the ring up again with the Oura app"), stop.text)
        XCTAssertEqual(stop.actions, [.retry, .startOver, .abandon], "the Retry the text names")
        let done = w.tap(.abandon)
        XCTAssertTrue(w.drive(until: { done.isSet }))
        let start = w.model.page
        XCTAssertEqual(start.kind, .start)
        XCTAssertTrue(start.text.contains("The pairing was abandoned. If the ring's reset took"), start.text)
        XCTAssertTrue(start.text.contains("set the ring up again with the Oura app"), start.text)
        XCTAssertEqual(start.lines.map(\.text), [start.text], "the view shows it")
        w.ring.connectFails = { _ in false }
        XCTAssertEqual(w.run().kind, .finished)
        w.tap(.done)
        XCTAssertEqual(w.model.page.kind, .start)
        XCTAssertEqual(w.model.page.text, "", "the next run cleared it")

        let before = try WizardWorld()
        let r2 = before.run(owner: { $0.step == .r2 ? (.no, "") : nil })
        XCTAssertEqual(r2.step, .r2)
        let abandoned = before.tap(.abandon)
        XCTAssertTrue(before.drive(until: { abandoned.isSet }))
        XCTAssertEqual(before.model.page.kind, .start)
        XCTAssertEqual(before.model.page.text, "", "the ring was not reset: nothing to say")
    }

    /// wizard-1 (the PA's ruling): the only install refused outright. The stop names Start over and the Oura
    /// app and offers Abandon; Abandon sends nothing and leaves nothing that blocks a fresh pairing, which
    /// starts at P1 and finishes with the same key.
    func testEveryInstallRefusedOffersAbandonWithTheNewText() throws {
        let w = try WizardWorld()
        w.ring.installMode = { n in n == 1 ? .status(0x02) : .ack }
        let page = w.run()
        XCTAssertEqual(page.kind, .stopped)
        XCTAssertEqual(page.step, .r9)
        XCTAssertEqual(page.text, "The ring refused this app's key, so the key is not on the ring. Tap Start over to send it again, or tap Abandon this pairing and set the ring up again with the Oura app: a reset ring accepts that, and so does one whose reset did not take. After Start over, Abandon this pairing comes back only if the ring refuses the key outright again.")
        XCTAssertEqual(page.actions, [.retry, .startOver, .abandon])
        assertNoAdviceOfItsOwn(w.pages)
        let key = try XCTUnwrap(w.keys.key(serial: w.serial))
        let calls = w.ring.totalCalls
        let done = w.tap(.abandon)
        XCTAssertTrue(w.drive(until: { done.isSet }))
        XCTAssertNil(w.wizard)
        XCTAssertEqual(w.ring.totalCalls, calls, "abandoning sends nothing to the ring")
        XCTAssertTrue(w.model.page.text.contains("set the ring up again with the Oura app"), w.model.page.text)
        let before = w.pages.count
        XCTAssertEqual(w.run().kind, .finished)
        let steps = Array(w.pages.dropFirst(before)).compactMap { [.working, .question].contains($0.kind) ? $0.step : nil }
        XCTAssertEqual(steps.first, .p1, "a new wizard: \(steps)")
        XCTAssertEqual(try w.keys.key(serial: w.serial), key, "the kept key is used again")
    }
}
#endif
