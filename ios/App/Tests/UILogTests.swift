// Every log message WP6c adds comes out of LogScrubber unchanged, with realistic values: none carries a key,
// a token, a passphrase or a frame, so the scrubber has nothing to take out of it.

import Foundation
import XCTest
@testable import OuraRing
import RingCore

final class UILogTests: XCTestCase {
    static let steps = ["p1", "p2", "p3", "p4", "p5"] + (1 ... 17).map { "r\($0)" } + ["syncWait"]

    func testEveryNewMessagePassesTheScrubberUnchanged() {
        var messages = [
            "wizard: the owner left the waiting page",
            "wizard: start ignored, a run is in flight",
            "wizard: start dropped, its page is gone",
            "wizard: run started",
            "wizard: start over refused",
            "wizard: start over",
            "wizard: the stop could not be cleared",
            "wizard: the stop was cleared",
            "wizard: the ring's Bluetooth identifier is not known at R5",
            "wizard: the ring's Bluetooth identifier recorded",
            "wizard: the ring's Bluetooth identifier could not be saved",
            "bundle: the interrupted import could not be finished at launch",
        ]
        let steps = Self.steps.map { PairingStep(rawValue: $0)! }
        XCTAssertEqual(steps.count, 23)
        var outcomes: [PairingOutcome] = [.finished, .latched(reason: "authentication failed twice without a result")]
        outcomes += steps.map { .stopped(at: $0, reason: "The ring refused the key (25 01 02). No authentication is attempted.") }
        messages += outcomes.map { "wizard: run ended (\(WizardModel.describe($0)))" }
        for action in [StatusAction.clearLatch, .tryAgainUploads, .resumeSync, .retryRejected] {
            messages.append("status: the owner's \(action) could not be saved")
        }
        for message in messages {
            XCTAssertEqual(LogScrubber.scrub(message), message)
        }
        // The outcome's reason (RingCore's text, with frame bytes) is never in the message.
        XCTAssertEqual(messages.filter { $0.contains("25 01 02") }, [])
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
