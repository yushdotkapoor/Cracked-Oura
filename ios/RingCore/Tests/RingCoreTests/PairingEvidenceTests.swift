// Before the install: the server checks of P1 and R1, the key of P2 to P4, the bond proof (R5, R7) and the
// evidence that the ring is reset (R6, R8). Design v3 G1 and C, amendment 1 G1-1 and G1-2 (evidence A and B
// only), amendment 3 C3-G4 (`keyedProbeReply`).
//
// The key 4431967d8bacc2659743142b68391d9a (as bytes and as text, also cut short) is test data from open_oura,
// https://github.com/Th0rgal/open_oura at commit e57c43c (crates/oura-link/src/client.rs:943), used here under its
// licence:
//
//   MIT License
//
//   Copyright (c) 2026 Thomas Marchand
//
//   Permission is hereby granted, free of charge, to any person obtaining a copy
//   of this software and associated documentation files (the "Software"), to deal
//   in the Software without restriction, including without limitation the rights
//   to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//   copies of the Software, and to permit persons to whom the Software is
//   furnished to do so, subject to the following conditions:
//
//   The above copyright notice and this permission notice shall be included in all
//   copies or substantial portions of the Software.
//
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//   IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//   FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//   AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//   LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//   OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//   SOFTWARE.

import XCTest
@testable import RingCore

final class PairingEvidenceTests: XCTestCase {
    // MARK: P1 and R1

    /// Each stop of P1: role, authorisation, another active ring, backup age; and a server that cannot be
    /// reached. The wizard stops before anything is persisted, touches no ring and makes no key.
    func testEachStopOfP1() {
        let cases: [(String, (PairingWorld) -> Void, String)] = [
            ("role", { $0.server.role = "scratch" }, "not your live server"),
            ("not authorised", { $0.server.rings[$0.serial] = nil }, "not authorised"),
            ("already registered", { $0.server.rings[$0.serial]?.state = "registered" }, "registered on your server"),
            ("ended", { $0.server.rings[$0.serial]?.state = "ended" }, "ended on your server"),
            ("other active ring", { $0.server.rings["RING0002"] = FakeServer.ring("RING0002", state: "registered") }, "Another ring"),
            ("backup old", { $0.server.backupLastOkMs = PairingWorld.start - 48 * 3_600_000 }, "more than 48 hours"),
            ("backup absent", { $0.server.backupLastOkMs = nil }, "no successful backup"),
            ("unreachable", { $0.server.unreachable = ["status"] }, "could not be reached"),
            ("ring call refused", { $0.server.failures["ring"] = ServerError(status: 403, code: "role_mismatch", retryAfter: nil) }, "role_mismatch"),
        ]
        for (name, setUp, text) in cases {
            let w = PairingWorld()
            setUp(w)
            let outcome = w.run()
            guard case .stopped(.p1, let reason) = outcome else {
                XCTFail("\(name): \(outcome)")
                continue
            }
            XCTAssertTrue(reason.contains(text), "\(name): \(reason)")
            XCTAssertNil(w.wizard, name)
            XCTAssertEqual(w.ring.totalCalls, 0, name)
            XCTAssertNil(w.key, name)
            XCTAssertEqual(w.owner.shown, [.p1], name)
        }
    }

    /// A backup 1 ms under 48 hours old passes (by the server's clock).
    func testBackupJustUnder48HoursPasses() {
        let w = PairingWorld()
        w.server.backupLastOkMs = PairingWorld.start - 48 * 3_600_000 + 1
        w.owner.script["confirmReset"] = [.cancelled]
        XCTAssertEqual(w.run(), .stopped(at: .r2, reason: "The ring was not reset. Nothing has been changed."))
        XCTAssertEqual(w.owner.shown, [.p1, .p2, .p3, .p4, .p5, .r1, .r2])
    }

    /// m-D6: at P2 a server that cannot read its ring-key file (escrowed unknown) stops the wizard before
    /// the phone makes or keeps a key: no key is stored, nothing is escrowed, the ring is not touched.
    func testP2StopsWhileTheServersKeyFileIsUnreadable() {
        let w = PairingWorld()
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            if step == .p2 { w.server.rings[w.serial]?.keyEscrowed = nil }
        }
        let outcome = w.run()
        guard case .stopped(.p2, let reason) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(reason.contains("cannot read its ring-key file"), reason)
        XCTAssertNil(try? w.keys.key(serial: w.serial))
        XCTAssertFalse(w.server.calls.contains { $0.hasPrefix("escrow") }, "\(w.server.calls)")
        XCTAssertEqual(w.ring.totalCalls, 0)
    }

    /// ios-app-flow-10: with no server credentials on the phone the wizard says so, not "could not be reached".
    func testNoServerIsNotUnreachable() {
        XCTAssertTrue(PairingFlow.serverText(ServerError(status: nil, code: ServerError.noServer, retryAfter: nil))
            .hasPrefix("No server is set up on this phone."))
        XCTAssertTrue(PairingFlow.serverText(ServerError(status: nil, code: nil, retryAfter: nil)).contains("could not be reached"))
    }

    /// Each stop of R1 (role, authorisation, other active ring, backup age, our fingerprint, the server down):
    /// before the ring is touched, with `owner_reset_confirmed` not set, so the next run resumes at R1.
    func testEachStopOfR1() {
        let cases: [(String, (PairingWorld) -> Void, String)] = [
            ("role", { $0.server.role = "scratch" }, "not your live server"),
            ("not authorised", { $0.server.rings[$0.serial] = nil }, "not authorised"),
            ("other active ring", { $0.server.rings["RING0002"] = FakeServer.ring("RING0002", state: "registered") }, "Another ring"),
            ("backup old", { $0.server.backupLastOkMs = PairingWorld.start - 49 * 3_600_000 }, "more than 48 hours"),
            ("fingerprint", { $0.server.rings[$0.serial]?.keyFingerprint = "0000000000000000" }, "fingerprints differ"),
            ("key not escrowed", { $0.server.rings[$0.serial]?.keyEscrowed = false }, "fingerprints differ"),
            ("key file unreadable", { $0.server.rings[$0.serial]?.keyEscrowed = nil }, "cannot read its ring-key file"),
            ("unreachable", { $0.server.unreachable = ["ring"] }, "could not be reached"),
        ]
        for (name, setUp, text) in cases {
            let w = PairingWorld()
            let base = w.owner.onShow
            w.owner.onShow = { step in
                base?(step)
                if step == .r1 { setUp(w) }
            }
            let outcome = w.run()
            guard case .stopped(.r1, let reason) = outcome else {
                XCTFail("\(name): \(outcome)")
                continue
            }
            XCTAssertTrue(reason.contains(text), "\(name): \(reason)")
            XCTAssertEqual(w.ring.totalCalls, 0, name)
            XCTAssertEqual(w.wizard?.part, "reset", name)
            XCTAssertEqual(w.wizard?.ownerResetConfirmed, false, name)
            XCTAssertEqual(w.owner.shown.last, .r1, name)
        }
    }

    /// Review MR40: a step that uses the key checks it against `key_sha256`. The Keychain's key replaced after
    /// a stop at R2: R1 stops before any server check, and the ring is not touched.
    func testAKeyThatIsNotTheChosenOneStopsAtR1() {
        let w = PairingWorld()
        w.owner.script["confirmReset"] = [.no]
        guard case .stopped(.r2, _) = w.run() else { return XCTFail() }
        try! w.keys.store(key: Array(repeating: 0x11, count: 16), serial: w.serial)
        let serverCalls = w.server.calls.count
        XCTAssertEqual(w.run(), .stopped(at: .r1, reason: "The key on this phone is not the one chosen for this ring."))
        XCTAssertEqual(w.server.calls.count, serverCalls, "no server check with another key")
        XCTAssertEqual(w.ring.totalCalls, 0)
    }

    // MARK: P2-P4: the key

    /// v3 C rule 1: the server holds a key and the Keychain holds the same: it is used, nothing is minted.
    func testAnEscrowedKeyInTheKeychainIsUsed() {
        let w = PairingWorld()
        let key: [UInt8] = Array(100 ..< 116)
        try! w.keys.store(key: key, serial: w.serial)
        w.server.holdKey(key, serial: w.serial)
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.key, key)
        XCTAssertEqual(w.ring.key, key)
        XCTAssertFalse(w.owner.asked.contains("enterExistingKey"))
    }

    /// Rule 1: the server holds a key the Keychain does not: the owner enters it; it must match the fingerprint.
    func testAnEscrowedKeyIsEnteredByTheOwnerAndChecked() {
        let key: [UInt8] = Array(100 ..< 116)
        let other: [UInt8] = Array(200 ..< 216)
        // Wrong key typed: stop at P2, nothing stored.
        let w = PairingWorld()
        try! w.keys.store(key: other, serial: w.serial)
        w.server.holdKey(key, serial: w.serial)
        w.owner.existingKey = lowercaseHex(other)
        guard case .stopped(.p2, let reason) = w.run() else { return XCTFail() }
        XCTAssertTrue(reason.contains("not the one your server holds"))
        XCTAssertEqual(w.key, other, "the Keychain is unchanged")
        XCTAssertNil(w.wizard?.keySha256)
        // The right key, typed in upper case with spaces: stored and used.
        w.owner.existingKey = lowercaseHex(key).uppercased().enumerated().map { $0.offset % 4 == 3 ? "\($0.element) " : "\($0.element)" }.joined()
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.key, key)
        XCTAssertEqual(w.ring.key, key)
        XCTAssertEqual(w.owner.asked.filter { $0 == "enterExistingKey" }.count, 2)
    }

    /// Rule 2: no key on the server and one in the Keychain: that key is escrowed, nothing is minted.
    func testAKeychainKeyIsEscrowed() {
        let w = PairingWorld()
        let key: [UInt8] = Array(50 ..< 66)
        try! w.keys.store(key: key, serial: w.serial)
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.server.keyHex[w.serial], lowercaseHex(key))
        XCTAssertEqual(w.ring.key, key)
    }

    /// P3: 409 `key_exists` stops; nothing is sent to the ring.
    func testEscrowConflictStops() {
        let w = PairingWorld()
        w.server.failures["escrowKey"] = ServerError(status: 409, code: "key_exists", retryAfter: nil)
        guard case .stopped(.p3, let reason) = w.run() else { return XCTFail() }
        XCTAssertTrue(reason.contains("different key"))
        XCTAssertEqual(w.wizard?.escrowConfirmed, false)
        XCTAssertEqual(w.ring.totalCalls, 0)
    }

    /// P4: the key is shown as eight groups of four; a typed key that does not match stops, and the next run
    /// shows the key again. A match is required.
    func testOfflineCopyMustMatch() {
        let w = PairingWorld()
        w.owner.script["enterKey"] = [.text("00000000000000000000000000000000")]
        guard case .stopped(.p4, _) = w.run() else { return XCTFail() }
        XCTAssertEqual(w.wizard?.offlineCopyConfirmed, false)
        XCTAssertEqual(w.ring.totalCalls, 0)
        w.owner.script["confirmReset"] = [.cancelled]
        guard case .stopped(.r2, _) = w.run() else { return XCTFail() }
        XCTAssertEqual(w.owner.asked.filter { $0 == "showKey" }.count, 2)
        XCTAssertEqual(w.wizard?.offlineCopyConfirmed, true)
    }

    /// The key of v3 C's vector is shown as eight groups of four lowercase hex characters, and typing it back
    /// accepts spaces, dashes and upper case but needs all 32 characters.
    func testTheKeyIsShownInEightGroupsOfFour() {
        let w = PairingWorld()
        let key: [UInt8] = [0x44, 0x31, 0x96, 0x7d, 0x8b, 0xac, 0xc2, 0x65, 0x97, 0x43, 0x14, 0x2b, 0x68, 0x39, 0x1d, 0x9a]
        try! w.keys.store(key: key, serial: w.serial)
        w.owner.script["enterKey"] = [.cancelled]
        guard case .stopped(.p4, _) = w.run() else { return XCTFail() }
        XCTAssertEqual(w.owner.lastGroups, ["4431", "967d", "8bac", "c265", "9743", "142b", "6839", "1d9a"])
        XCTAssertEqual(PairingFlow.parseKey("4431 967d-8BAC c265 9743 142b 6839 1d9a"), key)
        XCTAssertNil(PairingFlow.parseKey("4431967d8bacc2659743142b68391d9"))
        XCTAssertNil(PairingFlow.parseKey("4431967d8bacc2659743142b68391d9g"))
        XCTAssertEqual(w.wizard?.offlineCopyConfirmed, false)
    }

    // MARK: R6: the probe

    /// `BAT` while `KEYED_PROBE_REPLY` is not `.refused` (a1 G1-1): a wizard past R2 stops at R6 and sends nothing
    /// after the probe. Both other values of the constant, in one test build (C3-G4 `keyedProbeReply`).
    func testBatteryWithoutEvidenceBStopsAtR6WithNothingSentAfterTheProbe() {
        for reply in [KeyedProbeReply.unknown, .battery] {
            let w = PairingWorld()
            w.ring.resetProbe = .battery
            w.keyedProbeReply = reply   // WP-P B: both refuse a new reset part, so only a wizard past R2 reaches R6
            w.crash(at: .r5)
            XCTAssertEqual(w.run(), .stopped(at: .r6, reason: PairingFlow.ambiguousBatteryText))
            XCTAssertEqual(w.ring.writes.last, Frames.probe, "\(reply)")
            XCTAssertEqual(w.ring.writes.filter { $0 == Frames.probe }.count, 1, "one probe")
            XCTAssertEqual(w.ring.writes.installs, 0)
            XCTAssertEqual(w.wizard?.probeClass, "battery")
            XCTAssertNil(w.wizard?.resetEvidence)
            XCTAssertFalse(w.owner.shown.contains(.r7))
        }
    }

    /// `KEYED` at R6: stop, send nothing more. A later run sends nothing at all until "Start over", which leads
    /// to R2 (a1 G1-1, G1-2).
    func testKeyedProbeAtR6StopsWithNothingMoreSent() {
        let w = PairingWorld()
        w.ring.key = Array(200 ..< 216)   // another host's key
        XCTAssertEqual(w.run(), .stopped(at: .r6, reason: PairingFlow.keyedText))
        XCTAssertEqual(w.ring.writes.last, Frames.probe)
        XCTAssertEqual(w.wizard?.probeClass, "keyed")
        XCTAssertEqual(w.ring.writes.installs, 0)

        let calls = w.ring.totalCalls
        XCTAssertEqual(w.run(), .stopped(at: .r6, reason: PairingFlow.keyedText))
        XCTAssertEqual(w.ring.totalCalls, calls, "nothing is sent to a keyed ring before Start over")
    }

    /// Abandon on R6's keyed stop: the owner's reset did not take, so the start page's notice hedges it as
    /// v3:990 does and does not call the ring reset (the review).
    func testAnAbandonAfterAKeyedR6DoesNotCallTheRingReset() throws {
        let w = PairingWorld()
        w.ring.key = Array(200 ..< 216)   // another host's key
        XCTAssertEqual(w.run(), .stopped(at: .r6, reason: PairingFlow.keyedText))
        let calls = w.ring.totalCalls
        let said = try XCTUnwrap(w.flow.abandon(serial: w.serial))
        XCTAssertEqual(said, PairingFlow.abandonedAfterResetText)
        XCTAssertTrue(said.contains("If the ring's reset took, it is open to any phone in range"), said)
        XCTAssertFalse(said.contains("stays reset"), said)
        XCTAssertNil(w.wizard)
        XCTAssertEqual(w.ring.totalCalls, calls, "abandoning sends nothing to the ring")
    }

    /// `KEYED` at R6 for each keyed status the probe class knows (01 and 03).
    func testKeyedStatus03IsKeyedToo() {
        let w = PairingWorld()
        w.ring.key = Array(200 ..< 216)
        w.ring.keyedProbe = .status(0x03)
        XCTAssertEqual(w.run(), .stopped(at: .r6, reason: PairingFlow.keyedText))
    }

    /// `OTHER`: stop and show the bytes.
    func testOtherProbeReplyStopsAndShowsTheBytes() {
        let w = PairingWorld()
        w.ring.resetProbe = .bytes([0x2f, 0x02, 0x2f, 0x07])
        XCTAssertEqual(w.run(), .stopped(at: .r6, reason: "The ring answered the reset check with something this app does not know (2f 02 2f 07). Nothing more was sent to the ring."))
        XCTAssertEqual(w.ring.writes.last, Frames.probe)
    }

    /// No answer to the probe: stop at R6, nothing more sent.
    func testNoProbeReplyStops() {
        let w = PairingWorld()
        w.ring.resetProbe = .silence
        guard case .stopped(.r6, _) = w.run() else { return XCTFail() }
        XCTAssertEqual(w.ring.writes.last, Frames.probe)
    }

    // MARK: R5 and R7: the bond proof

    /// Bond question 1 answered no: stop before the install, with no probe sent.
    func testBondQuestion1NoStopsBeforeTheInstall() {
        for answer in [OwnerAnswer.no, .cancelled] {
            let w = PairingWorld()
            w.owner.script["pairingPromptSeen"] = [answer]
            guard case .stopped(.r5, let reason) = w.run() else { return XCTFail() }
            XCTAssertTrue(reason.contains("before the key is installed"))
            XCTAssertEqual(w.ring.writes, [[0x08, 0x03, 0x00, 0x00, 0x00], [0x18, 0x03, 0x08, 0x00, 0x10], [0x18, 0x03, 0x18, 0x00, 0x10]])
            XCTAssertEqual(w.wizard?.promptSeen, false)
        }
    }

    /// The serial read at R5 must equal the wizard's: another ring stops before the probe and the question.
    /// The stop says what to do with the other ring, and that the owner's own ring is reset and unpaired; P5
    /// asked for no other Oura ring near the phone.
    func testAnotherRingsSerialStopsAtR5() {
        let w = PairingWorld()
        w.ring.reportedSerial = "RING0002"
        guard case .stopped(.r5, let reason) = w.run() else { return XCTFail() }
        XCTAssertEqual(reason, "This is not the ring this pairing is for (its serial differs). Nothing more was sent to it. If another Oura ring is near the phone, take it to another room, then tap Retry. Your own ring is reset and not paired, so it stays open to any phone in range: finish the pairing now, or set the ring up again with the Oura app.")
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, true)
        XCTAssertTrue(w.owner.message(.p5)?.contains("the Oura app on this phone, and no other Oura ring near the phone.") == true,
                      w.owner.message(.p5) ?? "no P5")
        XCTAssertFalse(w.ring.writes.contains(Frames.probe))
        XCTAssertFalse(w.owner.asked.contains("pairingPromptSeen"))
        XCTAssertEqual(w.wizard?.promptSeen, false)
    }

    /// The reconnect of R7 failing twice (connect fails, or no firmware within 5 s) stops before the install.
    func testTheReconnectFailingTwiceStopsBeforeTheInstall() {
        let modes: [(String, (WizRing) -> Void)] = [
            ("connect fails", { $0.connectFails = { $0 == 2 || $0 == 3 } }),
            ("no firmware reply", { $0.firmwareSilent = { $0 >= 2 } }),
            ("one of each", { r in
                r.connectFails = { $0 == 2 }
                r.firmwareSilent = { $0 == 2 }   // the second connect is the second connection's
            }),
        ]
        for (name, setUp) in modes {
            let w = PairingWorld()
            setUp(w.ring)
            guard case .stopped(.r7, let reason) = w.run() else { return XCTFail(name) }
            XCTAssertTrue(reason.contains("twice"), name)
            XCTAssertEqual(w.ring.writes.installs, 0, name)
            XCTAssertEqual(w.wizard?.bondProven, false, name)
            XCTAssertFalse(w.owner.asked.contains("pairingPromptSeenAgain"), name)
        }
    }

    /// One failed reconnect is retried after 5 s; the second succeeds.
    func testOneFailedReconnectIsRetried() {
        let w = PairingWorld()
        w.ring.connectFails = { $0 == 2 }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.connectCalls, 5)
    }

    /// R7: the disconnect, 5 s, the reconnect; bond question 2 answered yes stops before the install.
    func testBondQuestion2YesStopsBeforeTheInstall() throws {
        let w = PairingWorld()
        w.owner.script["pairingPromptSeenAgain"] = [.yes]
        guard case .stopped(.r7, let reason) = w.run() else { return XCTFail() }
        XCTAssertTrue(reason.contains("did not keep their pairing"))
        XCTAssertEqual(w.ring.writes.installs, 0)
        XCTAssertEqual(w.wizard?.bondProven, false)
        // The reconnect came at least 5 s after the deliberate disconnect.
        let lines = w.trace.lines
        let disconnect = try XCTUnwrap(lines.firstIndex(of: "wizard: disconnect"))
        XCTAssertEqual(lines[(disconnect + 1)...].first { $0.hasPrefix("wizard: ") }, "wizard: connect")
    }

    /// Review MR55: bond question 2 not answered stops before the install, as a yes does.
    func testBondQuestion2UnansweredStopsBeforeTheInstall() {
        let w = PairingWorld()
        w.owner.script["pairingPromptSeenAgain"] = [.cancelled]
        guard case .stopped(.r7, let reason) = w.run() else { return XCTFail() }
        XCTAssertTrue(reason.contains("not answered"))
        XCTAssertEqual(w.ring.writes.installs, 0)
        XCTAssertEqual(w.wizard?.bondProven, false)
        XCTAssertFalse(w.ring.writes.contains([0x2f, 0x02, 0x20, 0x05]), "no read-only probe after the question")
    }

    // MARK: R8

    /// `KEYED` at R8 (the ring was reset at R6): stop, nothing more sent, `probe_class` "keyed".
    func testKeyedProbeAtR8Stops() {
        let w = PairingWorld()
        w.ring.probeAnswer = { $0 == 2 ? .status(0x01) : nil }
        XCTAssertEqual(w.run(), .stopped(at: .r8, reason: PairingFlow.keyedText))
        XCTAssertEqual(w.ring.writes.last, Frames.probe)
        XCTAssertEqual(w.wizard?.probeClass, "keyed")
        XCTAssertEqual(w.ring.writes.installs, 0)
    }

    /// R8 requires the same class as R6 (v3 R8: "same class required"); evidence A at R6 and a battery reply at
    /// R8 stops, even with evidence B available.
    func testR8NeedsTheSameClassAsR6() {
        let w = PairingWorld(keyedProbeReply: .refused)
        w.ring.probeAnswer = { $0 == 2 ? .battery : nil }
        guard case .stopped(.r8, let reason) = w.run() else { return XCTFail() }
        XCTAssertTrue(reason.contains("differently"))
        XCTAssertEqual(w.ring.writes.installs, 0)
        XCTAssertNil(w.wizard?.resetEvidence)
    }

    /// R8's server checks, immediately before the install: a server change since R1 stops (and the ring keeps
    /// its reset state).
    func testR8ServerChecksStopBeforeTheInstall() {
        let cases: [(String, (PairingWorld) -> Void)] = [
            ("fingerprint", { $0.server.rings[$0.serial]?.keyFingerprint = "ffffffffffffffff" }),
            ("other ring", { $0.server.rings["RING0002"] = FakeServer.ring("RING0002", state: "registered") }),
            ("not authorised", { $0.server.rings[$0.serial]?.state = "registered" }),
            ("unreachable", { $0.server.unreachable = ["status", "ring"] }),
        ]
        for (name, setUp) in cases {
            let w = PairingWorld()
            let base = w.owner.onShow
            w.owner.onShow = { step in
                base?(step)
                if step == .r8 { setUp(w) }
            }
            guard case .stopped(.r8, _) = w.run() else { return XCTFail(name) }
            XCTAssertEqual(w.ring.writes.installs, 0, name)
            XCTAssertNil(w.wizard?.resetEvidence, name)
            XCTAssertNil(w.ring.key, name)
        }
    }

    /// The app must have recorded the ring's peripheral before the install (R12 copies it into the entry, and
    /// RingCore cannot read it from the transport).
    func testNoPeripheralRecordedStopsAtR8BeforeTheInstall() {
        let w = PairingWorld()
        w.appRecordsPeripheral = false
        guard case .stopped(.r8, let reason) = w.run() else { return XCTFail() }
        XCTAssertTrue(reason.contains("did not record"))
        XCTAssertEqual(w.ring.writes.installs, 0)
    }

    /// R5-R8 belong to one connection sequence: a later run starts at R5 with `bond_proven`, `probe_class`
    /// and `reset_evidence` cleared.
    func testAStopBeforeTheInstallResumesAtR5WithTheSequenceFlagsCleared() {
        let w = PairingWorld()
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            if step == .r8 { w.server.unreachable = ["status"] }
        }
        guard case .stopped(.r8, _) = w.run() else { return XCTFail() }
        XCTAssertEqual(w.wizard?.bondProven, true)
        XCTAssertEqual(w.wizard?.probeClass, "r02")
        let pages = w.owner.shown.count
        var atR5: WizardState?
        w.owner.onShow = { step in
            base?(step)
            if step == .r5 { atR5 = w.wizard }
        }
        w.server.unreachable = []
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.shown(from: pages).first, .r5)
        XCTAssertEqual(atR5?.bondProven, false)
        XCTAssertNil(atR5?.probeClass)
        XCTAssertNil(atR5?.resetEvidence)
        XCTAssertEqual(atR5?.promptSeen, true, "R5 asks question 1 again and overwrites it")
    }
}
