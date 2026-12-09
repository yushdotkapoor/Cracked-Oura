// Amendment 22 item 2's same-key test: every install frame of one wizard carries the one key whose hash is
// `key_sha256`, across "Start over", and a Keychain key with another hash stops before any frame (MR40).

import Foundation
import XCTest
@testable import RingCore

final class PairingSameKeyTests: XCTestCase {
    static let mismatchText = "The key on this phone is not the one chosen for this ring."

    private func installFrames(_ w: PairingWorld) -> [[UInt8]] {
        w.ring.writes.filter { $0.count == 18 && $0.starts(with: Frames.installPrefix) }
    }

    /// Two installs without an answer, Start over (to R5), a refusal (`25 01 02`), Start over (to R2), an
    /// acknowledged install: all four install frames are byte-equal and carry the key whose hash is
    /// `key_sha256`.
    func testEveryInstallFrameOfOneWizardCarriesTheSameKey() throws {
        let w = PairingWorld()
        w.ring.installMode = { n in n <= 2 ? .ignore : (n == 3 ? .status(0x02) : .ack) }
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.twoInstallsText))
        try w.flow.startOver()
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, true, "to R5")
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.refusedText))
        try w.flow.startOver()
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, false, "to R2")
        let chosen = w.wizard?.keySha256
        XCTAssertEqual(w.run(), .finished)
        let frames = installFrames(w)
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
        XCTAssertEqual(installFrames(w).count, 0)
        XCTAssertEqual(w.wizard?.installState, InstallState.none, "nothing was persisted as sent")
        XCTAssertEqual(w.wizard?.installAttempts, 0)
    }
}
