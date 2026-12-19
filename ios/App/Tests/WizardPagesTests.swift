// WP6c's acceptance on the logic layer (v3:1614): every page of G1 can be reached with scripted fakes; the
// key-entry page cannot go back to the page that shows the key; the waiting page (A22 item 5, A28 §7.5);
// one run at a time (A23 §2); the re-check after `.stopped(at: .syncWait, …)` (A28 §7.11).

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

#if DEBUG   // the scripted fakes (Sources/UI/Debug) exist in debug builds only (review item 18)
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
        // P5's warning waits for Continue (review item 7): its page has RingCore's text and no question of ours.
        XCTAssertEqual(questions, ["p4: This is the ring's key.", "p4: Type the key you wrote down.", "p5: ", "r2: Done?", "r3: Done?",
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
        w.perform(shown.button(.yes))
        XCTAssertFalse(w.prompt.answer(try XCTUnwrap(shown.questionId), .yes))
        XCTAssertEqual(w.model.page, entry)
        XCTAssertFalse(w.pages.drop { $0 != entry }.contains { if case .keyGroups = $0.entry { return true }; return false })
        // Cancel ends the run at P4; the next run shows the key again (RingCore's rule).
        w.tap(.cancel)
        XCTAssertTrue(w.drive(until: { done.isSet }))
        XCTAssertEqual(w.model.page.kind, .stopped)
        XCTAssertEqual(w.model.page.step, .p4)
    }

    /// Every string in `subject`'s stored values (an object's own fields, not other objects').
    private func held(_ subject: Any, depth: Int = 0) -> [String] {
        if let text = subject as? String { return [text] }
        let mirror = Mirror(reflecting: subject)
        guard depth < 12, depth == 0 || mirror.displayStyle != .class else { return [] }
        return mirror.children.flatMap { held($0.value, depth: depth + 1) }
    }

    /// Review item 11: once P4's entry is submitted, neither the model nor the adapter holds what was typed,
    /// and no log line has it. (The view's field is a SecureField, cleared on the tap: OuraRingApp.swift.)
    func testNothingKeepsTheTypedKeyAfterSubmit() throws {
        let w = try WizardWorld()
        let done = w.tap(.start, text: w.serial)
        var groups: [String] = []
        XCTAssertTrue(w.drive(until: {
            if case .keyGroups(let shown) = w.model.page.entry { groups = shown }
            return w.model.page.entry == .key
        }))
        let typed = groups.joined(separator: " ")
        w.tap(.submit, text: typed)
        XCTAssertEqual(w.model.page.step, .p5, "the key was accepted")
        let kept = held(w.model!) + held(w.prompt)
        XCTAssertFalse(kept.isEmpty, "the reflection reaches the fields")
        XCTAssertFalse(kept.contains { $0.contains(typed) || $0.contains(groups.joined()) }, "\(kept)")
        XCTAssertTrue(w.drive(until: { done.isSet }))
        XCTAssertFalse(w.log.lines.contains { line in groups.contains { line.contains($0) } }, "a key group was logged")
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

    /// ios-app-flow-3, m-D10, ios-app-flow-4: P5's page calls `readyPage` (the app asks iOS for Bluetooth and
    /// notifications there), once; each run is wrapped in `duringRun` (a background task in the app), and
    /// every task begun is ended by the run's end.
    func testP5CallsReadyPageAndEachRunIsWrapped() throws {
        let w = try WizardWorld()
        let run = w.tap(.start, text: w.serial)
        XCTAssertTrue(w.drive(until: { w.pages.contains { $0.step == .p5 } }))
        XCTAssertEqual(w.readyPages, 1)
        XCTAssertEqual(w.runTimesBegun, 1, "the run's own, before the ring's steps")
        XCTAssertEqual(w.liveRunTimes, 1, "the run is in flight")
        XCTAssertTrue(w.drive(until: { run.isSet }))
        XCTAssertEqual(w.model.page.kind, .finished)
        XCTAssertEqual(w.readyPages, 1)
        XCTAssertGreaterThan(w.runTimesBegun, 1, "the ring's steps began their own")
        XCTAssertEqual(w.liveRunTimes, 0, "all ended")
    }

    /// ios-app-flow-4 (WP-P review): the run's task expires while the owner is in the Oura app or Settings
    /// (R2-R4); R12 and R16 still run under a live task, the one their page began.
    func testR12AndR16RunUnderABackgroundTaskOfTheirOwn() throws {
        let w = try WizardWorld()
        let run = w.tap(.start, text: w.serial)
        XCTAssertTrue(w.drive(until: { w.model.page.step == .r2 }))
        XCTAssertEqual(w.liveRunTimes, 1)
        w.expireRunTimes()
        var live: [PairingStep: Int] = [:]   // the fewest live tasks seen on each page
        XCTAssertTrue(w.drive(until: {
            if let step = w.model.page.step, [.r3, .r4, .r12, .r16].contains(step) {
                live[step] = min(live[step] ?? .max, w.liveRunTimes)
            }
            return run.isSet
        }))
        XCTAssertEqual(w.model.page.kind, .finished)
        XCTAssertEqual(live[.r3], 0, "no task of its own before the ring's steps: \(live)")
        XCTAssertEqual(live[.r12], 1, "\(live)")
        XCTAssertEqual(live[.r16], 1, "\(live)")
        XCTAssertEqual(w.liveRunTimes, 0)
    }

    /// WP-P review (replaces the tab rule): auto-lock is off only while a run is in flight at R5-R16; P1-P5 (the
    /// key's pages included), the start, stop and finished pages keep it on.
    func testAutoLockIsOffOnlyAtTheRingsStepsOfARun() throws {
        for step in [PairingStep.p1, .p2, .p3, .p4, .p5, .r1, .r2, .r3, .r4, .r17, .syncWait] {
            XCTAssertFalse(WizardModel.keepsScreenOn(running: true, step: step), "\(step)")
        }
        for step in [PairingStep.r5, .r6, .r7, .r8, .r9, .r10, .r11, .r12, .r13, .r14, .r15, .r16] {
            XCTAssertTrue(WizardModel.keepsScreenOn(running: true, step: step), "\(step)")
            XCTAssertFalse(WizardModel.keepsScreenOn(running: false, step: step), "\(step): the run has ended")
        }
        XCTAssertFalse(WizardModel.keepsScreenOn(running: true, step: nil))

        let w = try WizardWorld()
        var onAt: Set<PairingStep> = [], offAt: Set<PairingStep> = []
        let run = w.tap(.start, text: w.serial)
        XCTAssertTrue(w.drive(until: {
            if let step = w.model.page.step {
                if w.model.keepsScreenOn { onAt.insert(step) } else { offAt.insert(step) }
            }
            return run.isSet
        }))
        // The pages the run waits on (P1-P3 pass at once in the simulation; the table above covers them).
        XCTAssertTrue(offAt.isSuperset(of: [.p4, .p5, .r2, .r3, .r4, .r17]), "\(offAt)")
        XCTAssertTrue(onAt.isSuperset(of: [.r5, .r12, .r16]), "\(onAt)")
        XCTAssertTrue(onAt.isSubset(of: WizardModel.ringSteps), "\(onAt)")
        XCTAssertEqual(w.screenOn, [false, true, false], "told off, on at R5, off at the end")
        XCTAssertFalse(w.model.keepsScreenOn, "the finished page")
    }

    /// WP-P review, fix 5: the bundling page gives its real reason: the probe's "off", or R16's refused fetch.
    /// The restyled page: its first strong line is the large title, the rest body text in order; the buttons that give
    /// up progress or take a ring over are drawn destructive.
    func testThePagesTitleBodyAndDestructiveButtons() {
        var page = WizardPage(kind: .question)
        (page.text, page.prompt) = ("RingCore's text.", "The question?")
        XCTAssertEqual(page.title, "The question?")
        XCTAssertEqual(page.bodyLines, ["RingCore's text."])
        page.latchReason = "the reason"
        XCTAssertEqual(page.title, "Ring sync is stopped: the reason.", "the latch line comes first")
        XCTAssertEqual(page.bodyLines, ["RingCore's text.", "The question?"])
        let plain = WizardPage(kind: .stopped, text: "Only text.")
        XCTAssertNil(plain.title)
        XCTAssertEqual(plain.bodyLines, ["Only text."])
        let destructive: [WizardPage.Action] = [.startOver, .abandon, .confirmTakeOver]
        for action in [WizardPage.Action.start, .yes, .no, .submit, .cancel, .retry, .startOver, .clearStop, .done, .abandon, .takeOver, .confirmTakeOver] {
            XCTAssertEqual(WizardPage.Button(action: action, title: "-").isDestructive, destructive.contains(action), "\(action)")
        }
    }

    func testTheBundlingPageSaysWhyItIsAsked() {
        let off = WizardModel.questionPage(.init(id: 1, question: .approveBundling(fetchRefused: false)), text: "")
        XCTAssertEqual(off.prompt, "The ring reports bundling off. Send the command that turns it on (2f 02 03 01)?")
        let refused = WizardModel.questionPage(.init(id: 2, question: .approveBundling(fetchRefused: true)), text: "")
        XCTAssertTrue(refused.prompt.hasPrefix("The ring refused to send its full history (2f 02 00 41)."), refused.prompt)
        XCTAssertFalse(refused.prompt.contains("reports bundling off"))
        XCTAssertEqual(refused.actions, off.actions)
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

    // MARK: Review items 6, 7 and 10

    /// Item 6: a serial typed wrong but well formed, before any wizard state exists, stops at P1; the page
    /// offers a way back to the serial entry, where the right serial pairs.
    func testATypoInTheSerialCanBeCorrected() throws {
        let w = try WizardWorld()
        let typo = w.tap(.start, text: "RING0009")
        XCTAssertTrue(w.drive(until: { typo.isSet }))
        XCTAssertNil(w.wizard)
        let stop = w.model.page
        XCTAssertEqual(stop.kind, .stopped)
        XCTAssertEqual(stop.step, .p1)
        XCTAssertTrue(stop.actions.contains(.done), "only Retry, which repeats the typo: \(stop.actions)")
        w.tap(.done)
        XCTAssertEqual(w.model.page.kind, .start)
        XCTAssertEqual(w.model.page.entry, .serial)
        XCTAssertEqual(w.run().kind, .finished)
    }

    /// Item 15: "Change the serial" drawn on the P1 stop, tapped after a background latch took it off the page
    /// (a latched page offers only "Clear the stop"), does nothing: the latch page stays.
    func testAChangeTheSerialALatchTookOffThePageDoesNothing() throws {
        let w = try WizardWorld()
        let typo = w.tap(.start, text: "RING0009")
        XCTAssertTrue(w.drive(until: { typo.isSet }))
        let change = w.model.page.button(.done)
        XCTAssertNotNil(change)
        try w.store.update { $0.syncLatch = Pause(reason: "Later independent drain stop", atMs: w.clock.nowMs()) }
        let latched = w.model.page
        XCTAssertFalse(latched.actions.contains(.done), "\(latched.actions)")
        let done = w.perform(change)
        XCTAssertTrue(w.drive(until: { done.isSet }))
        XCTAssertEqual(w.model.page, latched)
    }

    /// Item 7: P5's warning ("… no way to reset a Ring 5 without a working connection is known") is on a
    /// page the owner acts on, at the first draw after P4's submit, with no time passed, and stays until
    /// the owner continues.
    func testTheP5WarningStaysUntilTheOwnerContinues() throws {
        let w = try WizardWorld()
        let done = w.tap(.start, text: w.serial)
        var groups: [String] = []
        XCTAssertTrue(w.drive(until: {
            if case .keyGroups(let shown) = w.model.page.entry { groups = shown }
            return w.model.page.entry == .key
        }))
        let at = w.clock.nowMs()
        w.tap(.submit, text: groups.joined(separator: " "))
        let page = w.model.page
        XCTAssertEqual(w.clock.nowMs(), at, "no time has passed")
        XCTAssertEqual(page.step, .p5, "\(page)")
        XCTAssertTrue(page.text.contains("no way to reset a Ring 5 without a working connection is known"), page.text)
        XCTAssertFalse(page.actions.isEmpty, "a page the owner acts on")
        w.clock.pass(3_600_000)
        w.executor.runUntilIdle()
        XCTAssertEqual(w.model.page, page, "it waits for the owner")
        w.tap(.yes)
        XCTAssertTrue(w.drive(until: { done.isSet }))
        XCTAssertEqual(w.model.page.kind, .finished)
    }

    /// A paired ring whose key the server has not confirmed yet: R11's retry calls the server.
    private func pendingVerification(_ w: WizardWorld, serial: String) throws {
        try w.keys.store(key: Array(0 ..< 16), serial: serial)
        try w.store.update { s in
            s.rings[serial] = RingState(
                peripheralId: w.peripheralId, hardwareId: nil, firmware: nil, bootloader: nil, api: nil, cursorMs: 0,
                marker: nil, fetchBackMs: 0, ffAtTop: false, clockRecordKnown: false, ownClockMissed: false,
                replaying: false, unreachableSuspected: false, lastEvidenceMs: 0, lastNewDataMs: 0, lastDrainMs: 0,
                nextAttemptMs: 0, retryStep: 0, damagedStreak: 0, authFailStreak: 0, registrationPending: false,
                verificationPending: true)
        }
    }

    /// Item 10, A23:28: one PairingFlow, and a new run only after the previous one returned, the launch's
    /// `retryPending` included. A start for another serial while the retry is suspended mid-way waits for
    /// it: its flow is made only after the retry has returned.
    func testAStartWaitsForASuspendedRetryBeforeItMakesAFlow() throws {
        let w = try WizardWorld()
        try pendingVerification(w, serial: w.serial)
        w.server.delayMs["markKeyVerified"] = 3_000
        let retry = w.spawn { [model = w.model!, serial = w.serial] in await model.retryPending(serial: serial) }
        XCTAssertFalse(retry.isSet, "suspended in PUT key/verified")
        XCTAssertEqual(w.flows.count, 1)
        let other = w.perform(w.model.page.button(.start), text: "RING0002")
        XCTAssertEqual(w.flows.count, 1, "no second flow while the retry is suspended")
        XCTAssertTrue(w.drive(until: { other.isSet }))
        XCTAssertTrue(retry.isSet)
        XCTAssertEqual(w.flows.count, 2)
        let retryEnd = try XCTUnwrap(w.log.lines.lastIndex(of: "[pairing] verification confirmed"))
        XCTAssertGreaterThan(w.flowMadeAt[1], retryEnd, "the second flow was made after the retry returned")
    }

    /// The other half: a retry (here another ring's) while a run is in flight does not start beside it; the
    /// background retries after its next session.
    func testARetryWhileARunIsInFlightIsSkipped() throws {
        let w = try WizardWorld()
        let run = w.tap(.start, text: w.serial)
        w.drive(until: { w.model.page.kind == .question })
        try pendingVerification(w, serial: "RING0002")
        let retry = w.spawn { [model = w.model!] in await model.retryPending(serial: "RING0002") }
        XCTAssertTrue(retry.isSet, "returned at once")
        XCTAssertFalse(w.log.lines.contains { $0.hasPrefix("[pairing] verification") }, "no server call beside the run")
        XCTAssertTrue(w.log.lines.contains("[pairing] wizard: pending retries skipped, a run is in flight"))
        XCTAssertTrue(w.drive(until: { run.isSet }))
    }
}
#endif
