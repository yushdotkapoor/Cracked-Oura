// Amendment 22 item 2's same-key test: every install frame of one wizard carries the one key whose hash is
// `key_sha256`, across "Start over" to R5 and to R2, and a Keychain key with another hash stops before any
// frame (MR40).

import Foundation
import XCTest
@testable import RingCore

final class PairingSameKeyTests: XCTestCase {
    static let mismatchText = "The key on this phone is not the one chosen for this ring."

    /// Two installs without an answer, Start over (to R5); an acknowledged install whose authentication gets
    /// result 01 (latch, "refused", the flag cleared), `clearLatch`, Start over (to R2); the owner resets the
    /// ring again; an acknowledged install: all four install frames are byte-equal and carry the key whose
    /// hash is `key_sha256`.
    func testEveryInstallFrameOfOneWizardCarriesTheSameKey() throws {
        let w = PairingWorld()
        w.ring.installMode = { n in n <= 2 ? .ignore : .ack }
        w.ring.authMode = { $0 == 1 ? .result(0x01) : .normal }
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.twoInstallsText))
        try w.flow.startOver()
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, true, "to R5")
        XCTAssertEqual(w.run(), .latched(reason: "authentication refused (result 01)"))
        try w.store.clearLatch()
        try w.flow.startOver()
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, false, "to R2")
        w.ring.key = nil   // reset again in the Oura app
        let chosen = w.wizard?.keySha256
        XCTAssertEqual(w.run(), .finished)
        let frames = w.installFrames
        XCTAssertEqual(frames.count, 4)
        XCTAssertEqual(Set(frames).count, 1, "byte-equal")
        let key = try XCTUnwrap(w.key)
        XCTAssertEqual(frames.first, Command.installKey(key).encoded())
        XCTAssertEqual(chosen, KeyHash.sha256Hex(key: key, digest: TestSHA256()))
    }

    /// A Keychain key whose hash is not `key_sha256`, found at R9: the wizard stops before the install frame
    /// and persists nothing as sent.
    func testAKeyThatIsNotTheChosenOneStopsBeforeTheInstallFrame() {
        let w = PairingWorld()
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            if step == .r9 { try! w.keys.store(key: Array(repeating: 0x11, count: 16), serial: w.serial) }
        }
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: Self.mismatchText))
        XCTAssertEqual(w.installFrames.count, 0)
        XCTAssertEqual(w.wizard?.installState, InstallState.none, "nothing was persisted as sent")
        XCTAssertEqual(w.wizard?.installAttempts, 0)
    }
}
