// Every log message WP6c adds comes out of LogScrubber unchanged, with realistic values: none carries a key,
// a token, a passphrase or a frame, so the scrubber has nothing to take out of it.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

#if DEBUG   // the scripted fakes (Sources/UI/Debug) exist in debug builds only (review item 18)
final class UILogTests: XCTestCase {
    static let steps = ["p1", "p2", "p3", "p4", "p5"] + (1 ... 17).map { "r\($0)" } + (1 ... 9).map { "ra\($0)" } + ["syncWait"]

    /// The messages, as the real paths write them (review item 13, M20): each path is driven and its lines
    /// are taken from the log, so a message changed at its call site is the one checked.
    static let messages = [
        "wizard: the owner left the waiting page",
        "wizard: start ignored, a run is in flight",
        "wizard: start dropped, its page is gone",
        "wizard: run started",
        "wizard: start over refused",
        "wizard: start over",
        "wizard: the stop could not be cleared",
        "wizard: the stop was cleared",
        "wizard: pending retries skipped, a run is in flight",
        "wizard: the ring's Bluetooth identifier is not known at R5",
        "wizard: the ring's Bluetooth identifier recorded",
        "wizard: the ring's Bluetooth identifier could not be saved",
        "status: the owner's clearLatch could not be saved",
        "bundle: the interrupted import could not be finished at launch",
        "wizard: run ended (finished)",
        "wizard: run ended (latched)",
        "wizard: run ended (stopped at r2)",
        "wizard: run ended (stopped at r8)",
        "wizard: run ended (stopped at syncWait)",
    ]

    /// The model's, the status screen's and the launch's lines a world's log holds, without their category.
    private func written(_ lines: [String]) -> [String] {
        lines.map { String($0.drop { $0 != "]" }.dropFirst(2)) }
            .filter { $0.hasPrefix("wizard: ") || $0.hasPrefix("status: ") || $0.hasPrefix("bundle: ") }
    }

    func testEveryNewMessagePassesTheScrubberUnchanged() async throws {
        // A first pairing, with the ring's identifier not known at R5 and then its record failing: either way
        // R8 has no identifier and stops.
        let a = try WizardWorld()
        a.reportsPeripheral = false
        XCTAssertEqual(a.run().step, .r8)
        let b = try WizardWorld()
        b.onPeripheralRead = { [hooks = b.hooks] in hooks.failNextWrite() }
        XCTAssertEqual(b.run().step, .r8)
        // A second start, a retry and a stale start while a run is in flight; then a stop at R2, Start over
        // refused (the wizard authenticated after the page was drawn), and a Start over.
        let c = try WizardWorld()
        let first = c.tap(.start, text: c.serial)
        c.drive(until: { c.model.page.step == .r2 && c.model.page.kind == .question })
        _ = c.spawn { [model = c.model!, serial = c.serial] in await model.start(serial: serial) }
        _ = c.spawn { [model = c.model!] in await model.retryPending(serial: "RING0002") }
        c.tap(.no)
        XCTAssertTrue(c.drive(until: { first.isSet }))
        _ = c.spawn { [model = c.model!, serial = c.serial] in await model.start(serial: serial, epoch: -1) }
        let direct = StateStore(files: c.files, directory: c.files.root, notifier: SilentNotifier())
        let startOver = c.model.page.button(.startOver)   // as drawn; then read 1: the claim's page check,
        c.hooks.beforeRead(2) { try! direct.update { $0.wizard?.authOk = true } }   // read 2: Start over's own update
        XCTAssertTrue(c.perform(startOver).isSet)
        try c.setWizard { $0.authOk = false }
        XCTAssertEqual(c.run(.startOver).kind, .finished)
        // The latch: clearing it fails once (the wizard's page, then the status screen's), then succeeds.
        let d = try WizardWorld()
        d.ring.authMode = { _ in .result(0x01) }
        XCTAssertEqual(d.run().actions, [.clearStop, .startOver])
        d.hooks.failNextWrite()
        d.tap(.clearStop)
        let status = StatusModel(state: d.store, files: d.files, clock: d.clock, log: d.log, server: { .none }, wake: {})
        d.hooks.failNextWrite()
        status.perform(try XCTUnwrap(status.clearAction))
        d.tap(.clearStop)
        XCTAssertNil(d.state.syncLatch)
        // The owner leaves the waiting page.
        let e = try WizardWorld()
        XCTAssertEqual(e.gate.beginSession(serial: "OTHER", fromPairing: false), .started)
        let left = e.tap(.start, text: e.serial)
        e.drive(until: { e.prompt.lastShown?.step == .syncWait })
        e.model.leave()
        XCTAssertTrue(e.drive(until: { left.isSet }))
        // The launch, while an import runs.
        let f = try UIAppScreensTests.World()
        XCTAssertTrue(f.services.credentials.beginImport())
        f.screens.launch()
        f.services.credentials.endImport()

        let lines = [a, b, c, d, e].flatMap { written($0.log.lines) } + written(f.log.lines)
        XCTAssertEqual(Set(Self.messages).subtracting(lines), [], "a path was not reached")
        XCTAssertEqual(Set(lines).subtracting(Self.messages), [], "a message no test names")
        for line in Set(lines) { XCTAssertEqual(LogScrubber.scrub(line), line) }
        // `describe` is what "run ended" names: every step's stop, and a stop's reason is never in it.
        let steps = Self.steps.map { PairingStep(rawValue: $0)! }
        XCTAssertEqual(steps.count, 32)
        let reason = "The ring refused the key (25 01 02). No authentication is attempted."
        for outcome in steps.map({ PairingOutcome.stopped(at: $0, reason: reason) }) {
            let line = "wizard: run ended (\(WizardModel.describe(outcome)))"
            XCTAssertEqual(LogScrubber.scrub(line), line)
            XCTAssertFalse(line.contains("25 01 02"))
        }
    }

    /// The lines a full first pairing writes, ring and server included, as RecordingLog saw them.
    func testAFullPairingsLinesPassTheScrubberUnchanged() throws {
        let w = try WizardWorld()
        XCTAssertEqual(w.run().kind, .finished)
        let wizard = w.log.lines.filter { $0.contains("wizard: ") }
        XCTAssertEqual(wizard.first, "[pairing] wizard: run started")
        XCTAssertEqual(wizard.last, "[pairing] wizard: run ended (finished)")
        for line in wizard {
            let message = String(line.drop { $0 != "]" }.dropFirst(2))
            XCTAssertEqual(LogScrubber.scrub(message), message)
        }
    }
}
#endif
