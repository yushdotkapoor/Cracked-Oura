// Audit PKG-4: once our key may be on the ring, every stop says not to use Forget This Device (wizard-2); R17
// names what cuts the phone off from the ring (runbook-2/3); the R7/R13 bundling log redacts a key-bearing
// frame (security-1). Literal texts, so that these tests also build against the code before PKG-4.

import Foundation
import XCTest
@testable import RingCore

final class PairingWarningTests: XCTestCase {
    static let warning = "Do not use Forget This Device"

    private func assertWarned(_ outcome: PairingOutcome, at step: PairingStep, _ w: PairingWorld, _ name: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        guard case .stopped(step, let reason) = outcome else { return XCTFail("\(name): \(outcome)", file: file, line: line) }
        let wizard = w.wizard
        XCTAssertTrue(wizard?.installSentBefore == true || wizard?.authOk == true, "\(name): an install was sent", file: file, line: line)
        XCTAssertTrue(reason.contains(Self.warning), "\(name): \(reason)", file: file, line: line)
    }

    /// The stops the audit names (R9 unknown, R10, R13, Bluetooth off outside R12) and R16's.
    func testEveryStopOnceAnInstallWasSentForbidsForget() {
        // R9: killed after the install frame, then no connection to check whether the key arrived.
        let r9 = PairingWorld()
        r9.ring.installMode = { _ in .ignore }
        r9.killAfterTheInstallFrame()
        r9.ring.connectFails = { _ in true }
        assertWarned(r9.run(), at: .r9, r9, "R9 unknown, no connection")

        // R10: the authentication's result never comes; then R10 resumed cannot connect, or Bluetooth is off.
        let r10 = PairingWorld()
        r10.ring.authMode = { $0 == 1 ? .silence : .normal }
        assertWarned(r10.run(), at: .r10, r10, "R10, no result")
        r10.ring.connectFails = { _ in true }
        assertWarned(r10.run(), at: .r10, r10, "R10 resumed, no connection")
        r10.ring.connectFailure = BluetoothOffForTests()
        let off = r10.run()
        assertWarned(off, at: .r10, r10, "R10 resumed, Bluetooth off")
        if case .stopped(_, let reason) = off { XCTAssertTrue(reason.hasPrefix("Bluetooth is off"), reason) }

        // R13 resumed (killed at R14): no connection, then Bluetooth off.
        let r13 = PairingWorld()
        r13.crash(at: .r14)
        r13.ring.connectFails = { _ in true }
        assertWarned(r13.run(), at: .r13, r13, "R13 resumed, no connection")
        r13.ring.connectFailure = BluetoothOffForTests()
        assertWarned(r13.run(), at: .r13, r13, "R13 resumed, Bluetooth off")

        // R16: the first reading cannot connect.
        let r16 = PairingWorld()
        r16.ring.connectFails = { $0 == 4 }   // R5, R7, R12, then R16's session
        assertWarned(r16.run(), at: .r16, r16, "R16 did not finish")
    }

    /// Before any install the Forget warning is not given: R4 asks for Forget This Device, and Bluetooth off at
    /// R5 keeps its text.
    func testNoWarningBeforeAnInstall() {
        let w = PairingWorld()
        w.ring.connectFails = { $0 == 1 }
        w.ring.connectFailure = BluetoothOffForTests()
        guard case .stopped(.r5, let reason) = w.run() else { return XCTFail() }
        XCTAssertFalse(reason.contains("Forget This Device"), reason)
    }

    /// Runbook-2/3: R17's page names every action that loses the phone's bond or the app's key, then, apart
    /// from that list, not to force-quit the app (a sync-health note, no lock-out).
    func testR17NamesWhatCutsThePhoneOffFromTheRing() throws {
        let w = PairingWorld()
        XCTAssertEqual(w.run(), .finished)
        let r17 = try XCTUnwrap(w.owner.message(.r17))
        for phrase in ["Forget This Device", "Settings > General > Transfer or Reset iPhone, and its Reset menu",
                       "Reset All Settings", "Reset Network Settings", "Erase All Content and Settings", "delete this app",
                       "another team or bundle id", "if the phone loses its pairing with the ring"] {
            XCTAssertTrue(r17.contains(phrase), "R17 lacks \(phrase): \(r17)")
        }
        XCTAssertTrue(r17.hasSuffix("bundle id. Do not force-quit this app: iOS then stops waking it for the ring until you open it again."), r17)
    }

    /// Security-1 and audit m3: of a frame that is no feature 05 status, the bundling probe's log line has the length only.
    func testBundlingReplyTextShowsOnlyFieldsItKnows() {
        let secret = Array(UInt8(0xa0) ... 0xaf)
        for (tag, payload, expected) in [
            (0x24, secret, "not recognised, 16 bytes"), (0x2f, [0x2d] + secret, "not recognised, 17 bytes"),
            (0x2f, [], "not recognised, 0 bytes"), (0x2f, [0x2f], "not recognised, 1 bytes"),
            (0x2f, [0x2f, 0x01, 0xaa], "not recognised, 3 bytes"), (0x2f, [0x2f, 0x01], "refused, code 01"),
            (0x2f, [0x21, 0x05, 0x02, 0x00], "not recognised, 4 bytes"),
            (0x2f, [0x21, 0x05, 0x02, 0x00, 0x03], "mode 02, status 00, state 03, 5 bytes"),
            (0x2f, [0x21, 0x05, 0x02, 0x00, 0x03] + secret, "mode 02, status 00, state 03, 21 bytes"),
            (0x21, [0x21, 0x05, 0x02, 0x00, 0x03], "not recognised, 5 bytes"),
        ] as [(UInt8, [UInt8], String)] {
            XCTAssertEqual(PairingFlow.bundlingReplyText(Frame(tag: tag, payload: payload)), expected)
        }
    }
}
