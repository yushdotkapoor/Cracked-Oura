// The pairing wizard end to end: the happy paths for evidence A and B, the hand-over at R16, and what
// every step leaves in the state (design v3 G1, amendment 1 G1-1 and G1-2, amendment 3 C3-G3 and C3-G6,
// amendment 14 G-4 and G-6, amendment 15 G-5).

import XCTest
@testable import RingCore

final class PairingFlowTests: XCTestCase {
    static let allSteps: [PairingStep] = [.p1, .p2, .p3, .p4, .p5, .r1, .r2, .r3, .r4, .r5, .r6, .r7, .r8, .r9, .r10,
                                          .r11, .r12, .r13, .r14, .r15, .r16, .r17]

    /// Evidence A: the reset ring answers the probe `2f 02 2f 02`. Every page in order; the key is minted,
    /// escrowed, confirmed, installed, proven, verified; the ring is registered and drained.
    func testHappyPathWithEvidenceA() {
        let w = PairingWorld()
        var atR17: WizardState?
        let recordPeripheral = w.owner.onShow
        w.owner.onShow = { step in
            recordPeripheral?(step)
            if step == .r17 { atR17 = w.wizard }
        }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.owner.shown, Self.allSteps)
        XCTAssertEqual(w.owner.asked, ["showKey", "enterKey", "confirmReset", "confirmOuraAppCutOff", "confirmForgotten",
                                       "pairingPromptSeen", "pairingPromptSeenAgain", "approveBundling"])
        XCTAssertEqual(atR17?.resetEvidence, "A")
        XCTAssertEqual(atR17?.probeClass, "r02")
        XCTAssertEqual(atR17?.installState, .acked)
        XCTAssertEqual(atR17?.installAttempts, 1)
        XCTAssertEqual(atR17?.installAckInferred, false)
        XCTAssertEqual(atR17?.authOk, true)
        XCTAssertEqual(atR17?.verifiedReported, true)
        XCTAssertEqual(atR17?.reconnectOk, true)
        XCTAssertEqual(atR17?.bondProven, true)
        XCTAssertEqual(atR17?.promptSeen, true)
        XCTAssertNil(w.wizard, "R17 clears the wizard")

        let key = w.key!
        XCTAssertEqual(key, [UInt8](repeating: 0x5a, count: 16), "minted by the key store")
        XCTAssertEqual(w.ring.key, key, "the ring holds our key")
        XCTAssertEqual(w.server.keyHex[w.serial], lowercaseHex(key))
        XCTAssertEqual(w.server.verified.map(\.keySha256), [KeyHash.sha256Hex(key: key, digest: TestSHA256())])
        XCTAssertEqual(w.server.verified.map(\.offline), [true])
        XCTAssertEqual(w.ring.writes.installs, 1)
        XCTAssertEqual(w.server.rings[w.serial]?.state, "registered")

        let entry = w.state.rings[w.serial]!
        XCTAssertEqual(entry.peripheralId, w.peripheralId)
        XCTAssertFalse(entry.registrationPending)
        XCTAssertFalse(entry.verificationPending)
        XCTAssertGreaterThan(entry.lastDrainMs, 0, "R16 drained the ring")
        XCTAssertGreaterThan(w.state.outbox.count, 0, "R16 sealed batches")
        XCTAssertTrue(w.notifier.kinds.isEmpty)
        XCTAssertNil(w.state.syncLatch)
    }

    /// Evidence B: the ring answers the probe with its battery, and test J3 measured that a keyed ring refuses it
    /// (`keyedProbeReply` .refused).
    func testHappyPathWithEvidenceB() {
        let w = PairingWorld(keyedProbeReply: .refused)
        w.ring.resetProbe = .battery
        var atR17: WizardState?
        let recordPeripheral = w.owner.onShow
        w.owner.onShow = { step in
            recordPeripheral?(step)
            if step == .r17 { atR17 = w.wizard }
        }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.owner.shown, Self.allSteps)
        XCTAssertEqual(atR17?.resetEvidence, "B")
        XCTAssertEqual(atR17?.probeClass, "battery")
        XCTAssertEqual(w.ring.key, w.key)
        XCTAssertNil(w.wizard)
    }

    /// R12 creates the ring's entry from the wizard: `peripheral_id` and the four attributes read at R5 (C3-G6),
    /// cursor 0, no marker, `last_evidence_ms` = now, every other number 0, every flag false except
    /// `registration_pending`, and `verification_pending` = not `verified_reported` (C3-G3).
    func testR12CreatesTheEntryWithTheFourAttributes() {
        let w = PairingWorld()
        w.ring.hardwareId = "HWX-77"
        w.server.unreachable = ["markKeyVerified"]   // R11 fails: verification stays pending
        var entryAtR12: RingState?
        var wizardAtR13: WizardState?
        var nowAtR13: UInt64 = 0
        let recordPeripheral = w.owner.onShow
        w.owner.onShow = { step in
            recordPeripheral?(step)
            if step == .r13 {
                entryAtR12 = w.state.rings[w.serial]
                wizardAtR13 = w.wizard
                nowAtR13 = w.now
            }
        }
        XCTAssertEqual(w.run(), .finished)
        let e = entryAtR12!
        let wz = wizardAtR13!
        XCTAssertEqual(wz.hardwareId, "HWX-77")
        XCTAssertEqual(wz.firmware, "3.4.3")
        XCTAssertEqual(wz.bootloader, "1.0.1")
        XCTAssertEqual(wz.api, "2.0.0")
        XCTAssertEqual(e.peripheralId, w.peripheralId)
        XCTAssertEqual(e.hardwareId, wz.hardwareId)
        XCTAssertEqual(e.firmware, wz.firmware)
        XCTAssertEqual(e.bootloader, wz.bootloader)
        XCTAssertEqual(e.api, wz.api)
        XCTAssertEqual(e.cursorMs, 0)
        XCTAssertNil(e.marker)
        XCTAssertEqual(e.fetchBackMs, 0)
        XCTAssertEqual(e.lastEvidenceMs, nowAtR13, "set when the entry is created, at the end of R12")
        XCTAssertEqual([e.lastNewDataMs, e.lastDrainMs, e.nextAttemptMs], [0, 0, 0])
        XCTAssertEqual([e.retryStep, e.damagedStreak, e.authFailStreak], [0, 0, 0])
        XCTAssertEqual([e.ffAtTop, e.clockRecordKnown, e.ownClockMissed, e.replaying, e.unreachableSuspected],
                       [false, false, false, false, false])
        XCTAssertTrue(e.registrationPending)
        XCTAssertTrue(e.verificationPending, "R11 did not get its 204")
        XCTAssertTrue(wz.reconnectOk)
        // R15 sent the same attributes, and the zone sanitised (a14 G-4).
        XCTAssertEqual(w.server.registrations.count, 1)
        XCTAssertEqual(w.server.registrations.first?.hardwareId, "HWX-77")
        XCTAssertEqual(w.server.registrations.first?.firmware, "3.4.3")
        XCTAssertEqual(w.server.registrations.first?.bootloader, "1.0.1")
        XCTAssertEqual(w.server.registrations.first?.api, "2.0.0")
    }

    /// R15 sends `ZoneName.sanitised(zone.current().name)` (a14 G-4).
    func testRegistrationSendsTheSanitisedZone() {
        let w = PairingWorld()
        w.zone.zone = ("Europe/Lis\"bon<x>", 3600)
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.server.registrations.first?.tz, ZoneName.sanitised("Europe/Lis\"bon<x>"))
        XCTAssertEqual(w.server.registrations.first?.tz, "Europe/Lis?bon?x?")
        XCTAssertEqual(w.server.registrations.first?.utcOffsetSeconds, 3600)
    }

    /// a14 G-6: before R16 the wizard disconnects and ends its reader; the engine then connects from START. The
    /// transport sees the wizard's disconnect before the engine's connect, and each connection's stream has
    /// exactly one consumer.
    func testR16HandOverDisconnectsBeforeTheEnginesConnectWithOneReaderPerConnection() throws {
        let w = PairingWorld()
        XCTAssertEqual(w.run(), .finished)
        let lines = w.trace.lines
        let engineConnect = try XCTUnwrap(lines.firstIndex(of: "r16: connect"))
        let register = try XCTUnwrap(lines.lastIndex(of: "server register"))
        let wizardDisconnect = try XCTUnwrap(lines[register...].firstIndex(of: "wizard: disconnect"))
        XCTAssertLessThan(wizardDisconnect, engineConnect, "the wizard disconnects before the engine connects")
        XCTAssertFalse(lines[register ..< engineConnect].contains("wizard: write"), "no wizard write after R15")
        XCTAssertFalse(lines[engineConnect...].contains { $0.hasPrefix("wizard: ") }, "the wizard is silent while the engine runs")
        // Between the wizard's disconnect and the engine's connect no connection is open.
        XCTAssertFalse(lines[wizardDisconnect ..< engineConnect].contains("ring connected"))
        XCTAssertEqual(w.ring.consumersPerConnection, [Int](repeating: 1, count: w.ring.connections),
                       "exactly one consumer of each connection's stream")
        // The engine's whole session ran with the gate set for the wizard (`fromPairing`), and the engine sent
        // no command in the wizard's context: the Allowlist refuses those it would need the wizard state for.
        XCTAssertEqual(w.ring.writes.installs, 1)
    }

    /// The wizard's connections: R5-R6, R7-R10, R12-R15, then the engine's own one at R16.
    func testConnectionScopes() {
        let w = PairingWorld()
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.connectCalls, 4)
        XCTAssertEqual(w.trace.count(prefix: "wizard: connect"), 3)
        XCTAssertEqual(w.trace.count(prefix: "r16: connect"), 1)
        XCTAssertEqual(w.ring.overlaps, 0)
    }

    /// Review MR20: R13 offers `2f 02 03 01` only when the bundling probe's reply shows it off (mode, status and
    /// state 00). A reply that shows it on: no question and no frame.
    func testBundlingIsNotOfferedWhenTheProbeShowsItOn() {
        let w = PairingWorld()
        w.ring.bundlingOff = false
        XCTAssertEqual(w.run(), .finished)
        XCTAssertFalse(w.owner.asked.contains("approveBundling"))
        XCTAssertFalse(w.ring.writes.contains(Frames.bundlingOn))
        XCTAssertTrue(w.ring.writes.contains([0x2f, 0x02, 0x20, 0x05]), "the probe was read")
    }

    /// [M 5] R7 and R13 log the bundling probe's fields and its length, so that reset day records them (WP-J). Audit m3:
    /// of a reply of another shape only the length, and of a longer one no byte behind the fields. App/Tests/OSLogTests
    /// checks that the app's log scrubber keeps such a line.
    func testR7AndR13LogTheBundlingReplysFieldsOnly() {
        for (reply, expected) in [
            (nil, "mode 01, status 00, state 01, 6 bytes"),
            ([0x2f, 0x0a, 0x21, 0x05, 1, 0, 1, 0xde, 0xad, 0xbe, 0xef, 0xc4], "mode 01, status 00, state 01, 10 bytes"),
            ([0x2f, 0x06, 0x21, 0x02, 0xde, 0xad, 0xbe, 0xef], "not recognised, 6 bytes"),
            ([0x2f, 0x04, 0x21, 0x05, 0xde, 0xad], "not recognised, 4 bytes"),
        ] as [([UInt8]?, String)] {
            let w = PairingWorld()
            w.ring.bundlingOff = false
            w.ring.bundlingReply = reply
            XCTAssertEqual(w.run(), .finished)
            XCTAssertEqual(w.log.lines.filter { $0.contains("bundling probe reply") },
                           ["pairing: R7 bundling probe reply: " + expected, "pairing: R13 bundling probe reply: " + expected])
            for byte in ["de", "ad", "be", "ef", "c4"] { XCTAssertFalse(w.log.lines.contains { $0.contains("=" + byte) || $0.contains(" " + byte + " ") }, byte) }
        }
        // R7 takes any `2f` frame as the reply; what it holds is not logged.
        let w = PairingWorld()
        w.ring.bundlingOff = false
        w.ring.bundlingReply = [0x2f, 0x11, 0x2d] + (0xa0 ... 0xaf)
        _ = w.run()
        XCTAssertTrue(w.log.lines.contains("pairing: R7 bundling probe reply: not recognised, 17 bytes"), "\(w.log.lines)")
    }

    /// Review MR36: R14 waits 1 s on the link after `12 09` before it sends `0c 00`.
    func testR14WaitsOneSecondAfterSettingTheClock() throws {
        let w = PairingWorld()
        let writes = Box<[(bytes: [UInt8], ms: UInt64)]>([])
        w.ring.onWrite = { [unowned ring = w.ring] bytes in writes.value.append((bytes, ring.clock.nowMs())) }
        XCTAssertEqual(w.run(), .finished)
        let all = writes.value
        let setClock = try XCTUnwrap(all.firstIndex { $0.bytes.count == 11 && $0.bytes[0] == 0x12 }, "R14's 12 09")
        XCTAssertLessThan(setClock + 1, all.count)
        guard setClock + 1 < all.count else { return }
        XCTAssertEqual(all[setClock + 1].bytes, Frames.probe, "R14's 0c 00 is the next write")
        XCTAssertGreaterThanOrEqual(all[setClock + 1].ms - all[setClock].ms, PairingFlow.clockSettleMs)
    }
}
