// Take over a ring that holds our key (amendment 29 §5, WP-R5): the wizard's part "adopt", RA1 to RA9, with a
// scripted ring, server and owner (§5.9's tests 1 to 16, and §6.5's WP-R5 items). The world's oracle is part
// adopt's in every run here (§5.8): no install or bundling frame, and every authentication block of the wizard
// after the serial match, the server's full-hash check and a "keyed" probe on its link.

import XCTest
@testable import RingCore

final class PairingAdoptTests: XCTestCase {
    /// The ring's key (synthetic), held by the ring and escrowed on the server.
    static let key: [UInt8] = Array(0x40 ..< 0x50)
    static let cutover: UInt64 = PairingWorld.start - 86_400_000
    static let warn = PairingFlow.noForgetText
    static var keyHash: String { KeyHash.sha256Hex(key: key, digest: TestSHA256()) }

    /// The server's one registered ring, its key escrowed (verified or not) and on the ring. With `keychain` the
    /// phone's Keychain holds the key; with `entry` the phone has the ring's entry (identifier I1, cursor C,
    /// marker M). The scripted server fails the test if `escrowKey` is called (§5.9 test 9).
    private func world(keychain: Bool = true, entry: Bool = false, verified: Bool = true, ringKey: [UInt8]? = nil) -> PairingWorld {
        let w = PairingWorld()
        w.takeOver = true
        w.ring.key = ringKey ?? Self.key
        var ring = FakeServer.ring(w.serial, state: "registered")
        ring.cutoverUtcMs = Self.cutover
        ring.hardwareId = w.ring.hardwareId
        ring.lastUpload = RingInfo.LastUpload(atMs: PairingWorld.start - 3_600_000, device: "old phone", records: 42)
        w.server.rings[w.serial] = ring
        w.server.holdKey(Self.key, serial: w.serial)
        w.server.rings[w.serial]?.keyVerified = verified
        w.server.onCall = { name in if name == "escrowKey" { XCTFail("a take-over escrowed a key") } }
        if keychain { try! w.keys.store(key: Self.key, serial: w.serial) }
        if entry {
            try! w.store.update { s in
                var r = newRingState(peripheralId: "I1", lastEvidenceMs: 1)
                r.cursorMs = 5_000_000
                r.marker = Marker(tag: 0x47, ringMs: 5_000_000, bodySha256: String(repeating: "ab", count: 32))
                r.fetchBackMs = 7
                r.authFailStreak = 1
                s.rings[w.serial] = r
            }
        }
        return w
    }

    /// The state when the owner first sees `step`.
    private func sight(_ w: PairingWorld, _ step: PairingStep) -> Box<AppState?> {
        let box = Box<AppState?>(nil)
        let base = w.owner.onShow
        w.owner.onShow = { [unowned w] shown in
            base?(shown)
            if shown == step, box.value == nil { box.value = w.state }
        }
        return box
    }

    private func pending(_ w: PairingWorld) -> [UInt8]? { try? w.keys.key(serial: PairingFlow.pendingKeyAccount(w.serial)) }

    private func wizardBlocks(_ w: PairingWorld) -> Int { w.ring.authWrites.filter { $0.tag == "wizard" }.count }

    // MARK: Cases (a) to (d)

    /// Audit 1 item 2 (B-F2): a drain pause other than `reset_sent` stops at RA1, before the wizard opens and
    /// before the server, the owner or the ring is asked anything; once it is cleared, Take over runs to RA9.
    func testADrainPauseStopsAtRA1BeforeTheWizardOpens() throws {
        let w = world(entry: true)
        try w.store.update { $0.drainPause = Pause(reason: StateStore.pauseDamaged, atMs: 1) }
        XCTAssertEqual(w.run(), .stopped(at: .ra1, reason: PairingFlow.takeOverPausedText + " " + Self.warn))
        XCTAssertNil(w.wizard)
        XCTAssertEqual(w.ring.connectCalls, 0)
        XCTAssertEqual(w.ring.writes, [])
        XCTAssertEqual(w.server.calls, [], "the server was asked nothing (review 7a11f2d5 item 7)")
        XCTAssertEqual(w.owner.asked, [])
        try w.store.update { $0.drainPause = nil }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertNil(w.wizard)
        XCTAssertEqual(w.state.rings[w.serial]?.peripheralId, w.peripheralId)
    }

    /// RA6's commit clears a `reset_sent` drain pause (§5.3), so RA8's session runs; another pause, set after
    /// RA1 (which stops on one, audit 1 item 2), stays.
    func testRA6ClearsAResetSentDrainPause() throws {
        let w = world(entry: true)
        try w.store.update { $0.drainPause = Pause(reason: PairingFlow.resetSentPause, atMs: 1) }
        let atRA7 = sight(w, .ra7)
        XCTAssertEqual(w.run(), .finished)
        XCTAssertNil(atRA7.value?.drainPause)
        XCTAssertNil(w.state.drainPause)

        let other = world(entry: true)
        let base = other.owner.onShow
        other.owner.onShow = { [unowned other] step in
            base?(step)
            if step == .ra4 { _ = try? other.store.update { $0.drainPause = Pause(reason: "damaged", atMs: 1) } }
        }
        let kept = sight(other, .ra7)
        _ = other.run()
        XCTAssertEqual(kept.value?.drainPause?.reason, "damaged")
    }

    /// Test 1, case (a): an empty state, the Keychain's key, a registered and verified ring. One authentication
    /// of the wizard, no install or bundling frame; the entry starts at cursor 0 with no marker, the server's
    /// cutover and `reconnect_ok`; RA8's fetch starts at 0; RA7 sends the hint.
    func testCaseAEmptyStateWithTheKeychainKey() throws {
        let w = world()
        let atRA7 = sight(w, .ra7)
        XCTAssertEqual(w.run(), .finished)
        let entry = try XCTUnwrap(atRA7.value?.rings[w.serial])
        XCTAssertEqual(entry.cursorMs, 0)
        XCTAssertNil(entry.marker)
        XCTAssertEqual(entry.cutoverUtcMs, Self.cutover)
        XCTAssertTrue(entry.registrationPending)
        XCTAssertFalse(entry.verificationPending)
        XCTAssertGreaterThan(entry.lastEvidenceMs, 0)
        XCTAssertEqual(atRA7.value?.wizard?.reconnectOk, true)
        XCTAssertEqual(atRA7.value?.wizard?.authOk, true)
        XCTAssertEqual(wizardBlocks(w), 1)
        XCTAssertFalse(w.ring.writes.contains { $0.first == 0x24 || $0.starts(with: [0x2f, 0x02, 0x03]) })
        let fetch = try XCTUnwrap(w.ring.writes.first { $0.count == 14 && $0.starts(with: [0x2f, 0x0c, 0x41]) })
        XCTAssertEqual(Array(fetch[4 ..< 12]), [UInt8](repeating: 0, count: 8), "RA8's session starts at 0")
        XCTAssertEqual(w.shown(), [.ra1, .ra1, .ra2, .ra3, .ra4, .ra5, .ra6, .ra7, .ra8, .ra9])
        XCTAssertEqual(w.server.hints, [Self.cutover])
        XCTAssertEqual(w.server.checks, [Self.keyHash])
        XCTAssertTrue(w.server.verified.isEmpty, "a verified key: nothing to report")
        XCTAssertNil(w.wizard)
        XCTAssertEqual(w.state.rings[w.serial]?.peripheralId, w.peripheralId)
        XCTAssertNil(pending(w))
        let lastUpload = PairingFlow.lastUploadText(w.server.rings[w.serial]?.lastUpload)
        XCTAssertTrue(lastUpload.contains("old phone, 42 records"), lastUpload)
        let empty = PairingFlow.lastUploadText(RingInfo.LastUpload(atMs: PairingWorld.start, device: "old phone", records: 0))
        XCTAssertEqual(empty, "Your server's last upload from this ring: \(PairingFlow.utcText(PairingWorld.start)) from old phone.",
                       "no \", 0 records\" for the usual empty final batch (audit 1 N2)")
        XCTAssertEqual(w.owner.message(.ra1), lastUpload + " " + Self.warn)
        XCTAssertEqual(w.owner.message(.ra3), lastUpload + " " + PairingFlow.takeOverIntroText + " " + PairingFlow.takeOverPrepareText,
                       "RA3's page, which waits for Done, carries RA1's last upload and the second-phone stop (audit 1 B-F1)")
        XCTAssertEqual(w.owner.asked, ["confirmOuraAppCutOff"])
    }

    /// Audit 1 item 1: RA3's Not done is a stop before the ring is touched: no connect, no write; the wizard
    /// stays open with Retry and Abandon.
    func testNotDoneAtRA3StopsWithNothingSentToTheRing() throws {
        let w = world(entry: true)
        w.owner.script["confirmOuraAppCutOff"] = [.no]
        XCTAssertEqual(w.run(), .stopped(at: .ra3, reason: PairingFlow.takeOverCutOffText))
        XCTAssertEqual(w.ring.connectCalls, 0)
        XCTAssertEqual(w.ring.writes, [])
        let open = try XCTUnwrap(w.wizard)
        XCTAssertEqual(open.part, PairingFlow.partAdopt)
        XCTAssertTrue(PairingFlow.abandonAllowed(open))
        XCTAssertEqual(w.state.rings[w.serial]?.peripheralId, "I1", "the entry is unchanged")
        XCTAssertTrue(PairingFlow.takeOverCutOffText.hasPrefix("Nothing was sent to the ring."))
    }

    /// Review 7a11f2d5 finding 2: after an RA6 authentication with no result Abandon is refused, so Not done's
    /// stop does not name it.
    func testNotDoneAfterAnRA6WithNoResultDoesNotOfferAbandon() throws {
        let w = world(entry: true)
        w.ring.authMode = { _ in .silence }
        guard case .stopped(.ra6, _) = w.run() else { return XCTFail("the first run did not stop at RA6") }
        let open = try XCTUnwrap(w.wizard)
        XCTAssertEqual(open.authNoResult, 1)
        XCTAssertFalse(PairingFlow.abandonAllowed(open))
        w.owner.script["confirmOuraAppCutOff"] = [.no]
        XCTAssertEqual(w.run(), .stopped(at: .ra3, reason: PairingFlow.takeOverCutOffNoAbandonText))
        XCTAssertFalse(PairingFlow.takeOverCutOffNoAbandonText.contains("Abandon this pairing"))
    }

    /// Audit 1 item 6 (B-F5, mutant R32): RA5 stops when the app did not record the ring's identifier, after
    /// the keyed probe and before the nonce request or any authentication block; RA6 commits nothing.
    func testRA5StopsWhenTheAppDidNotRecordTheIdentifier() throws {
        let w = world(entry: true)
        w.appRecordsPeripheral = false
        XCTAssertEqual(w.run(), .stopped(at: .ra5, reason: "This app did not record which Bluetooth device the ring is. Nothing more was sent to the ring. " + Self.warn))
        XCTAssertEqual(w.ring.nonceRequests, 0)
        XCTAssertEqual(wizardBlocks(w), 0)
        XCTAssertEqual(w.wizard?.authOk, false)
        XCTAssertEqual(w.state.rings[w.serial]?.cursorMs, 5_000_000, "RA6 committed nothing")
    }

    /// Audit 1 items 5 and 13 (C-7): RA3 and RA4's scan stop never tell the owner to delete "an older copy":
    /// only a second Cracked Oura icon, never the app in use.
    func testRA3NamesOnlyASecondIconToDelete() {
        for text in [PairingFlow.takeOverPrepareText, PairingFlow.takeOverScanText] {
            XCTAssertTrue(text.contains("If a second Cracked Oura icon is on this phone (an install under another team or bundle id), delete that one, never the app you are using now."), text)
            XCTAssertFalse(text.contains("delete it now"), text)
            XCTAssertFalse(text.contains("older copy"), text)
        }
    }

    /// Test 2, case (c): a typed key with the server's fingerprint and a 204 from `check_only` goes into the
    /// pending item; the serial's item is written at RA6's 00, before its commit.
    func testCaseCATypedKeyWaitsInThePendingItemUntilRA6() throws {
        let w = world(keychain: false)
        w.owner.existingKey = lowercaseHex(Self.key)
        let atRA6 = sight(w, .ra6)
        let atRA7 = sight(w, .ra7)
        XCTAssertEqual(w.run(), .finished)
        XCTAssertNotNil(atRA6.value)
        XCTAssertNil(atRA6.value?.rings[w.serial], "no entry before RA6's commit")
        XCTAssertEqual(atRA7.value?.wizard?.authOk, true)
        XCTAssertEqual(w.key, Self.key)
        XCTAssertEqual(pending(w), Self.key)
        XCTAssertEqual(w.server.checks, [Self.keyHash])
        XCTAssertEqual(w.owner.asked, ["enterExistingKey", "confirmOuraAppCutOff"])
    }

    /// Test 2: the serial's item is empty until the block passed (a kill at RA6's page leaves it empty).
    func testCaseCTheSerialsItemIsEmptyBeforeRA6s00() {
        let w = world(keychain: false)
        w.owner.existingKey = lowercaseHex(Self.key)
        w.crash(at: .ra6)
        XCTAssertNil(w.key)
        XCTAssertEqual(pending(w), Self.key)
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.key, Self.key)
    }

    /// Test 2: a key with another fingerprint, or a 409 from the check, stops with no Keychain write and no
    /// connect.
    func testCaseCAWrongKeyOrA409StopsWithNoKeychainWriteAndNoConnect() {
        let w = world(keychain: false)
        w.owner.existingKey = lowercaseHex(Array(0x60 ..< 0x70))
        XCTAssertEqual(w.run(), .stopped(at: .ra2, reason: "That key is not the one your server holds (its fingerprint differs). " + Self.warn))
        XCTAssertNil(w.key)
        XCTAssertNil(pending(w))
        XCTAssertEqual(w.ring.connectCalls, 0)
        XCTAssertTrue(w.server.checks.isEmpty)

        let v = world(keychain: false)
        v.owner.existingKey = lowercaseHex(Self.key)
        v.server.failures["checkKey"] = ServerError(status: 409, code: "key_mismatch", retryAfter: nil)
        XCTAssertEqual(v.run(), .stopped(at: .ra2, reason: PairingFlow.takeOverKeyMismatchText + " " + Self.warn))
        XCTAssertNil(v.key)
        XCTAssertNil(pending(v))
        XCTAssertEqual(v.ring.connectCalls, 0)
        XCTAssertEqual(v.wizard?.escrowConfirmed, false)
    }

    /// Test 3, case (b): an entry with cursor C, marker M and identifier I1. A failed connect by I1 sets `scan`
    /// and keeps the wizard; a failed scan says so. The run that records I2: after RA6 the entry has cursor 0,
    /// no marker and still I1; RA9 sets I2.
    func testCaseBAFailedConnectSetsScanAndRA9SetsTheNewIdentifier() throws {
        let w = world(entry: true)
        w.ring.connectFails = { $0 <= 2 }
        XCTAssertEqual(w.run(), .stopped(at: .ra4, reason: PairingFlow.takeOverIdentifierText + " " + Self.warn))
        XCTAssertEqual(w.wizard?.scan, true)
        XCTAssertEqual(w.wizard?.part, PairingFlow.partAdopt)
        XCTAssertEqual(w.state.rings[w.serial]?.cursorMs, 5_000_000, "nothing committed")
        // The next run's flow scans (the app's factory), and its failure says so; `scan` stays.
        XCTAssertEqual(w.run(), .stopped(at: .ra4, reason: PairingFlow.takeOverScanText + " " + Self.warn))
        XCTAssertEqual(w.wizard?.scan, true)

        w.peripheralId = "I2"
        let atRA7 = sight(w, .ra7)
        XCTAssertEqual(w.run(), .finished)
        let entry = try XCTUnwrap(atRA7.value?.rings[w.serial])
        XCTAssertEqual(entry.cursorMs, 0)
        XCTAssertNil(entry.marker)
        XCTAssertEqual(entry.fetchBackMs, 0)
        XCTAssertEqual(entry.authFailStreak, 0)
        XCTAssertTrue(entry.registrationPending)
        XCTAssertEqual(entry.peripheralId, "I1", "the identifier changes only at RA9")
        XCTAssertEqual(entry.hardwareId, "HW5TEST")
        XCTAssertEqual(atRA7.value?.wizard?.peripheralId, "I2")
        XCTAssertEqual(w.state.rings[w.serial]?.peripheralId, "I2")
        XCTAssertNil(w.wizard)
    }

    /// Test 3: RA8 failing keeps I1 in the entry; the Retry runs RA8 alone (registration is done) and RA9.
    func testCaseBAFailedFirstDrainKeepsTheOldIdentifier() {
        let w = world(entry: true)
        w.peripheralId = "I2"
        w.ring.dropOnFetch = { _ in true }
        XCTAssertEqual(w.run(), .stopped(at: .ra8, reason: PairingFlow.takeOverDrainText + " " + Self.warn))
        XCTAssertEqual(w.state.rings[w.serial]?.peripheralId, "I1")
        XCTAssertEqual(w.wizard?.peripheralId, "I2")
        XCTAssertEqual(w.wizard?.authOk, true)
        XCTAssertFalse(PairingFlow.abandonAllowed(w.wizard!), "after RA6's commit the wizard only goes forward")

        w.ring.dropOnFetch = { _ in false }
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.shown(from: from), [.ra8, .ra9])
        XCTAssertEqual(w.state.rings[w.serial]?.peripheralId, "I2")
        XCTAssertEqual(wizardBlocks(w), 1)
    }

    /// Test 4, case (d): the connect by I1 succeeds; `scan` stays false.
    func testCaseDTheConnectByTheEntrysIdentifierSucceeds() throws {
        let w = world(entry: true)
        w.peripheralId = "I1"
        let atRA7 = sight(w, .ra7)
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(atRA7.value?.wizard?.scan, false)
        XCTAssertEqual(atRA7.value?.rings[w.serial]?.cursorMs, 0)
        XCTAssertEqual(w.state.rings[w.serial]?.peripheralId, "I1")
    }

    // MARK: Checks on the link

    /// Test 5 (protocol:BLE-12): a serial mismatch writes exactly the firmware and serial reads; a hardware id
    /// mismatch the three reads; then nothing. No identifier is persisted.
    func testASerialOrHardwareMismatchStopsAfterItsRead() {
        let w = world()
        w.ring.reportedSerial = "RING9999"
        XCTAssertEqual(w.run(), .stopped(at: .ra4, reason: PairingFlow.takeOverNotYourRingText + " " + Self.warn))
        XCTAssertEqual(w.ring.writes, [[0x08, 0x03, 0x00, 0x00, 0x00], [0x18, 0x03, 0x08, 0x00, 0x10]])
        XCTAssertNil(w.wizard?.peripheralId)
        XCTAssertNil(w.wizard?.hardwareId)

        let v = world()
        v.server.rings[v.serial]?.hardwareId = "OTHERHW"
        XCTAssertEqual(v.run(), .stopped(at: .ra4, reason: PairingFlow.takeOverNotYourRingText + " " + Self.warn))
        XCTAssertEqual(v.ring.writes, [[0x08, 0x03, 0x00, 0x00, 0x00], [0x18, 0x03, 0x08, 0x00, 0x10], [0x18, 0x03, 0x18, 0x00, 0x10]])
        XCTAssertNil(v.wizard?.peripheralId)
        XCTAssertNil(v.wizard?.hardwareId)
    }

    /// Test 6 (Q8 a; security:SEC-1): `.r02`, `.battery` and `.other` are never followed by the nonce request.
    /// The reset answer's text advises neither mark-reset nor Start; the wizard is kept and its identifier
    /// cleared.
    func testAResetOrUnknownProbeAnswerSendsNoNonceAndKeepsTheWizard() {
        let answers: [(String, WizRing.ProbeAnswer)] = [("r02", .status(0x02)), ("battery", .battery),
                                                        ("other", .bytes([0x2f, 0x02, 0x2f, 0x07]))]
        for (name, answer) in answers {
            let w = world()
            w.ring.probeAnswer = { _ in answer }
            guard case .stopped(.ra5, let reason) = w.run() else {
                XCTFail(name)
                continue
            }
            XCTAssertFalse(w.ring.writes.contains([0x2f, 0x01, 0x2b]), name)
            XCTAssertEqual(w.wizard?.part, PairingFlow.partAdopt, name)
            XCTAssertNil(w.wizard?.peripheralId, name)
            XCTAssertNil(w.wizard?.probeClass, name)
            if name == "other" {
                XCTAssertTrue(reason.contains("2f 02 2f 07"), name)
            } else {
                XCTAssertEqual(reason, PairingFlow.takeOverResetAnswerText + " " + Self.warn, name)
                XCTAssertFalse(reason.contains("mark-reset"), name)
                XCTAssertFalse(reason.contains("Start"), name)
            }
        }
    }

    // MARK: Authentication

    /// Test 7: a nonce request refused with 01, 02 or 03 latches with no block, clears the wizard, and has its
    /// own text with list A.
    func testANonceRefusalLatchesWithNoBlockAndClearsTheWizard() {
        for code: UInt8 in [0x01, 0x02, 0x03] {
            let w = world()
            w.ring.nonceAnswer = { _ in .status(code) }
            XCTAssertEqual(w.run(), .latched(reason: "the ring refused the nonce request (2f 02 2f 0\(code))"))
            XCTAssertEqual(w.ring.writes.auths, 0)
            XCTAssertNil(w.wizard)
            XCTAssertNil(w.state.rings[w.serial])
            XCTAssertNotNil(w.state.syncLatch)
            let page = w.owner.message(.ra6) ?? ""
            XCTAssertTrue(page.contains("before any key was used (2f 02 2f 0\(code))"), page)
            XCTAssertTrue(page.contains(PairingFlow.recoveryListA))
            XCTAssertTrue(page.hasSuffix(Self.warn))
        }
    }

    /// Test 7: a result 01, 02, 03 or 04 latches after one block, with no entry and the wizard cleared; 03 gives
    /// list A, 01 list B, 02 and others the reset answer.
    func testAResultOtherThan00LatchesAfterOneBlockWithNoEntry() {
        for code: UInt8 in [0x01, 0x02, 0x03, 0x04] {
            let w = world()
            w.ring.authMode = { _ in .result(code) }
            XCTAssertEqual(w.run(), .latched(reason: "authentication refused (result 0\(code))"))
            XCTAssertEqual(w.ring.writes.auths, 1)
            XCTAssertNil(w.wizard)
            XCTAssertNil(w.state.rings[w.serial])
            XCTAssertEqual(w.owner.message(.ra6), "The ring's sync is stopped: authentication refused (result 0\(code)). "
                           + PairingFlow.takeOverRefusedText(code) + " " + Self.warn)
        }
        XCTAssertTrue(PairingFlow.takeOverRefusedText(0x03).contains(PairingFlow.recoveryListA))
        XCTAssertTrue(PairingFlow.takeOverRefusedText(0x01).contains(PairingFlow.recoveryListB))
        XCTAssertTrue(PairingFlow.takeOverRefusedText(0x02).contains("as a reset ring"))
        // Audit 1 item 4: no placeholder command, no "Pair again" (it reads as an iOS re-pair).
        for list in [PairingFlow.recoveryListA, PairingFlow.recoveryListB] {
            XCTAssertTrue(list.contains("retire") && list.contains("as docs/setup.md 8.2 says"), list)
            XCTAssertFalse(list.contains("revoke-device") || list.contains("<"), list)
            XCTAssertFalse(list.contains("Pair again"), list)
        }
        XCTAssertTrue(PairingFlow.recoveryListA.contains("2. Clear the stop, then tap Take over again, on the powered charger, with Bluetooth turned off and on. At most twice."))
    }

    /// Test 8 (A28 §6.2 tests 1 and 2 in part adopt): no result twice latches, with two blocks at most; after the
    /// first, Abandon is refused.
    func testNoResultTwiceLatchesWithTwoBlocksAtMost() throws {
        let w = world()
        w.ring.authMode = { _ in .silence }
        XCTAssertEqual(w.run(), .stopped(at: .ra6, reason: PairingFlow.takeOverLostText + " " + Self.warn))
        XCTAssertEqual(w.wizard?.authNoResult, 1)
        XCTAssertNil(w.wizard?.peripheralId)
        XCTAssertFalse(PairingFlow.abandonAllowed(try XCTUnwrap(w.wizard)))
        XCTAssertThrowsError(try w.flow.abandon(serial: w.serial))
        XCTAssertEqual(w.run(), .latched(reason: PairingFlow.noResultLatchReason))
        XCTAssertEqual(w.ring.writes.auths, 2)
        XCTAssertNil(w.wizard)
        XCTAssertNil(w.state.rings[w.serial])
    }

    /// Test 8: a kill inside the result wait keeps the count; the next block with no result latches. A kill after
    /// the second block's count latches the next authentication before `2f 01 2b`.
    func testAKillInTheResultWaitKeepsTheCount() {
        let w = world()
        w.ring.authMode = { _ in .silence }
        w.crash(when: { [unowned w] in w.ring.auths == 1 })
        XCTAssertEqual(w.wizard?.authNoResult, 1, "test 12: a kill after RA6's block keeps auth_no_result 1")
        XCTAssertEqual(w.wizard?.authOk, false)
        XCTAssertEqual(w.run(), .latched(reason: PairingFlow.noResultLatchReason))
        XCTAssertEqual(w.ring.writes.auths, 2)

        let v = world()
        v.ring.authMode = { _ in .silence }
        XCTAssertEqual(v.run(), .stopped(at: .ra6, reason: PairingFlow.takeOverLostText + " " + Self.warn))
        v.crash(when: { [unowned v] in v.ring.auths == 2 })
        XCTAssertEqual(v.wizard?.authNoResult, 2)
        let nonces = v.ring.nonceRequests
        XCTAssertEqual(v.run(), .latched(reason: PairingFlow.noResultLatchReason))
        XCTAssertEqual(v.ring.nonceRequests, nonces, "latched before 2f 01 2b")
        XCTAssertEqual(v.ring.writes.auths, 2)
        XCTAssertNil(v.wizard)
    }

    /// Test 8 (consistency:C3-5): block, no result, Retry, `.r02` at RA5, Retry: the next block with no result
    /// latches, as RA5's stop keeps the wizard and its count.
    func testAResetAnswerBetweenTwoNoResultsKeepsTheCount() {
        let w = world()
        w.ring.authMode = { _ in .silence }
        XCTAssertEqual(w.run(), .stopped(at: .ra6, reason: PairingFlow.takeOverLostText + " " + Self.warn))
        w.ring.probeAnswer = { _ in .status(0x02) }
        XCTAssertEqual(w.run(), .stopped(at: .ra5, reason: PairingFlow.takeOverResetAnswerText + " " + Self.warn))
        XCTAssertEqual(w.wizard?.authNoResult, 1)
        w.ring.probeAnswer = { _ in nil }
        XCTAssertEqual(w.run(), .latched(reason: PairingFlow.noResultLatchReason))
        XCTAssertEqual(w.ring.writes.auths, 2)
    }

    /// RA6: no battery reply, or the link lost in the 30 s hold, stops with nothing committed.
    func testNoBatteryReplyOrALostHoldCommitsNothing() {
        let w = world()
        w.ring.batteryAfterAuth = .silence
        XCTAssertEqual(w.run(), .stopped(at: .ra6, reason: PairingFlow.takeOverLostText + " " + Self.warn))
        XCTAssertNil(w.state.rings[w.serial])
        XCTAssertEqual(w.wizard?.authOk, false)
        XCTAssertEqual(w.wizard?.authNoResult, 0)

        let v = world(keychain: false)
        v.owner.existingKey = lowercaseHex(Self.key)
        v.ring.dropAfterOpen = { _ in 10_000 }   // inside the hold
        XCTAssertEqual(v.run(), .stopped(at: .ra6, reason: PairingFlow.takeOverLostText + " " + Self.warn))
        XCTAssertNil(v.state.rings[v.serial])
        XCTAssertNil(v.key, "the typed key reaches the serial's item only once the hold passed")
    }

    // MARK: Texts

    /// Test 10: every take-over page and stop warns against Forget This Device (or names it), and no WP-R5 text
    /// names Reset the ring, a re-pair, the M 4 page or Move to a new phone.
    func testEveryPageAndStopWarnsAndNamesNoLaterFeature() {
        let scenarios: [(String, (PairingWorld) -> Void)] = [
            ("finished", { _ in }),
            ("typed wrong", { w in try! w.keys.store(key: Array(0x70 ..< 0x80), serial: w.serial); w.owner.existingKey = "00" }),
            ("409", { w in w.server.failures["checkKey"] = ServerError(status: 409, code: "key_mismatch", retryAfter: nil) }),
            ("not done", { w in w.owner.script["confirmOuraAppCutOff"] = [.no] }),
            ("connect", { w in w.ring.connectFails = { _ in true } }),
            ("serial", { w in w.ring.reportedSerial = "RING9999" }),
            ("r02", { w in w.ring.probeAnswer = { _ in .status(0x02) } }),
            ("other", { w in w.ring.probeAnswer = { _ in .bytes([0x2f, 0x02, 0x2f, 0x07]) } }),
            ("nonce", { w in w.ring.nonceAnswer = { _ in .status(0x03) } }),
            ("01", { w in w.ring.authMode = { _ in .result(0x01) } }),
            ("03", { w in w.ring.authMode = { _ in .result(0x03) } }),
            ("silence", { w in w.ring.authMode = { _ in .silence } }),
            ("drain", { w in w.ring.dropOnFetch = { _ in true } }),
            ("ended", { w in w.server.rings[w.serial]?.state = "ended" }),
            ("authorised", { w in w.server.rings[w.serial]?.state = "authorised" }),
            ("reset", { w in w.server.rings[w.serial]?.resetAtMs = 1 }),
            ("no escrow", { w in w.server.rings[w.serial]?.keyEscrowed = false }),
            ("unreadable", { w in w.server.rings[w.serial]?.keyEscrowed = nil }),
            ("unreachable", { w in w.server.unreachable = ["status"] }),
        ]
        let later = ["Reset the ring", "re-pair", "M 4", "Move to a new phone", "mark-reset"]
        for (name, setUp) in scenarios {
            let w = world(entry: name == "connect")
            setUp(w)
            let outcome = w.run()
            var texts = w.owner.pages.filter { PairingFlow.isTakeOver($0.step) }.map(\.message)
            if case .stopped(_, let reason) = outcome { texts.append(reason) }
            XCTAssertFalse(texts.isEmpty, name)
            for text in texts {
                XCTAssertTrue(text.contains("Forget This Device"), "\(name): \(text)")
                for phrase in later { XCTAssertFalse(text.contains(phrase), "\(name) names \(phrase): \(text)") }
            }
        }
    }

    // MARK: Server states and the key

    /// Test 13: an "ended" or "authorised" ring, or one with `reset_at_ms` set, stops at RA1 with §5.5's text
    /// and clears an open take-over.
    func testAnEndedAuthorisedOrResetRingStopsAtRA1AndClearsTheWizard() {
        let resetAt = PairingWorld.start - 1_000
        let cases: [(String, (inout RingInfo) -> Void, String)] = [
            ("ended", { $0.state = "ended" }, PairingFlow.takeOverEndedText),
            ("authorised", { $0.state = "authorised" }, PairingFlow.takeOverAuthorisedText),
            ("reset", { $0.resetAtMs = resetAt; $0.resetDevice = "old phone" },
             "Your server records that this ring was reset (\(PairingFlow.utcText(resetAt)), by old phone). This version cannot set a reset ring up again: do not reset it again, and stop and ask."),
        ]
        for (name, change, text) in cases {
            let w = world()
            w.owner.script["confirmOuraAppCutOff"] = [.no]
            XCTAssertEqual(w.run(), .stopped(at: .ra3, reason: PairingFlow.takeOverCutOffText), name)
            XCTAssertEqual(w.wizard?.part, PairingFlow.partAdopt, name)
            change(&w.server.rings[w.serial]!)
            XCTAssertEqual(w.run(), .stopped(at: .ra1, reason: text + " " + Self.warn), name)
            XCTAssertNil(w.wizard, name)
            XCTAssertEqual(w.ring.connectCalls, 0, name)
        }
        XCTAssertTrue(PairingFlow.utcText(resetAt).hasSuffix("Z"))
    }

    /// Audit 1 item 3 (C-2): a serial the server does not know stops at RA1 with the take-over's own text (a
    /// typo, or stop and ask), never the first pairing's `cli ring authorise`; it closes an open take-over.
    func testAnUnknownSerialStopsAtRA1WithoutInvitingAnAuthorise() throws {
        let w = world(entry: true)
        w.owner.script["confirmOuraAppCutOff"] = [.no]
        XCTAssertEqual(w.run(), .stopped(at: .ra3, reason: PairingFlow.takeOverCutOffText))
        XCTAssertNotNil(w.wizard)
        w.server.rings[w.serial] = nil
        XCTAssertEqual(w.run(), .stopped(at: .ra1, reason: PairingFlow.takeOverUnknownRingText + " " + Self.warn))
        XCTAssertFalse(PairingFlow.takeOverUnknownRingText.contains("authorise"))
        XCTAssertTrue(PairingFlow.closesTakeOver(.ra1, PairingFlow.takeOverUnknownRingText + " " + Self.warn))
        XCTAssertNil(w.wizard, "the closing stop cleared the take-over")
        XCTAssertEqual(w.ring.connectCalls, 0)
        XCTAssertEqual(w.ring.writes, [])
    }

    /// Audit 1 D-2: an older server's 400 `bad_body` at RA2 closes the take-over, so that the ring syncs again
    /// with no Abandon, and writes no key, with the Keychain's key or a typed one. Retry is not offered.
    func testAnOlderServersBadBodyAtRA2ClosesTheTakeOver() throws {
        for keychain in [true, false] {
            let w = world(keychain: keychain, entry: true)
            if !keychain { w.owner.existingKey = lowercaseHex(Self.key) }
            w.server.failures["checkKey"] = ServerError(status: 400, code: "bad_body", retryAfter: nil)
            let open = sight(w, .ra2)
            XCTAssertEqual(w.run(), .stopped(at: .ra2, reason: PairingFlow.takeOverOldServerText + " " + Self.warn))
            XCTAssertEqual(open.value?.wizard?.part, "adopt", "the take-over was open at RA2")
            XCTAssertFalse(open.value.map { Schedule.paired($0, serial: w.serial) } ?? true, "it held the ring's syncs")
            XCTAssertNil(w.wizard, "the stop closed it")
            XCTAssertTrue(Schedule.paired(w.state, serial: w.serial), "the ring syncs again")
            XCTAssertEqual(w.key, keychain ? Self.key : nil)
            XCTAssertNil(pending(w))
            XCTAssertEqual(w.ring.connectCalls, 0)
            XCTAssertEqual(w.ring.writes, [])
        }
        // Every other RA2 server error keeps the wizard as before.
        let w = world(entry: true)
        w.server.failures["checkKey"] = ServerError(status: 400, code: "other", retryAfter: nil)
        XCTAssertEqual(w.run(), .stopped(at: .ra2, reason: "Your server answered 400 (unknown code). Nothing was sent to the ring; try again. " + Self.warn))
        XCTAssertNotNil(w.wizard)
    }

    /// RA1: no escrow, or the key file unreadable, stops and keeps the wizard; a server failure too.
    func testNoEscrowOrAServerFailureKeepsTheWizard() {
        let w = world()
        w.owner.script["confirmOuraAppCutOff"] = [.no]
        XCTAssertEqual(w.run(), .stopped(at: .ra3, reason: PairingFlow.takeOverCutOffText))
        w.server.rings[w.serial]?.keyEscrowed = false
        XCTAssertEqual(w.run(), .stopped(at: .ra1, reason: PairingFlow.takeOverNoEscrowText + " " + Self.warn))
        XCTAssertNotNil(w.wizard)
        w.server.rings[w.serial]?.keyEscrowed = nil
        XCTAssertEqual(w.run(), .stopped(at: .ra1, reason: PairingFlow.keyFileUnreadableText + " " + Self.warn))
        XCTAssertNotNil(w.wizard)
        w.server.unreachable = ["status"]
        guard case .stopped(.ra1, _) = w.run() else { return XCTFail() }
        XCTAssertNotNil(w.wizard)
    }

    /// Test 15 (data:D2-5): an unverified key, from the Keychain and typed: RA1 passes, RA2's check verifies
    /// nothing, and RA7 sends `PUT key/verified` with `offline_copy_confirmed` false after RA6's 00.
    func testAnUnverifiedKeyIsProvenByRA7AfterRA6s00() {
        for keychain in [true, false] {
            let w = world(keychain: keychain, verified: false)
            if !keychain { w.owner.existingKey = lowercaseHex(Self.key) }
            let atRA6 = sight(w, .ra6)
            var verifiedAtRA6: Bool?
            let base = w.owner.onShow
            w.owner.onShow = { [unowned w] step in
                base?(step)
                if step == .ra6, verifiedAtRA6 == nil { verifiedAtRA6 = w.server.rings[w.serial]?.keyVerified }
            }
            XCTAssertEqual(w.run(), .finished)
            XCTAssertEqual(atRA6.value?.wizard?.keyUnverified, true)
            XCTAssertEqual(verifiedAtRA6, false, "RA2's check verifies nothing")
            XCTAssertEqual(w.server.checks, [Self.keyHash])
            XCTAssertEqual(w.server.verified.map(\.keySha256), [Self.keyHash])
            XCTAssertEqual(w.server.verified.map(\.offline), [false])
            let block = w.trace.firstIndex("ring write 2f 11 2d")
            let report = w.trace.firstIndex("server markKeyVerified")
            XCTAssertNotNil(block)
            XCTAssertNotNil(report)
            if let block, let report { XCTAssertLessThan(block, report) }
            XCTAssertEqual(w.state.rings[w.serial]?.verificationPending, false)
        }
    }

    /// Test 15 with RA7's report failing: verification stays pending on the entry, and `retryPending` reports it
    /// after the registration (§6.2). Once RA9 closed the wizard the retry still says what the take-over
    /// confirmed: no offline copy (PA ruling on deviation 4; the server would keep a true "if null").
    func testAFailedRA7ReportStaysPendingAndIsRetried() {
        let w = world(verified: false)
        w.server.unreachable = ["markKeyVerified", "register"]
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.state.rings[w.serial]?.verificationPending, true)
        XCTAssertEqual(w.state.rings[w.serial]?.registrationPending, true)
        XCTAssertEqual(w.state.rings[w.serial]?.offlineCopyConfirmed, false)
        XCTAssertNil(w.state.wizard)
        w.server.unreachable = []
        let calls = w.server.calls.count
        let flow = w.flow, serial = w.serial
        let ended: Bool? = w.sim.run {
            await flow.retryPending(serial: serial)
            return true
        }
        XCTAssertEqual(ended, true)
        XCTAssertEqual(Array(w.server.calls.dropFirst(calls)), ["register", "markKeyVerified"])
        XCTAssertEqual(w.state.rings[w.serial]?.verificationPending, false)
        XCTAssertEqual(w.server.verified.map(\.keySha256), [Self.keyHash])
        XCTAssertEqual(w.server.verified.map(\.offline), [false])
    }

    /// Test 16 (data:D3-4): case (d) after a restore, the Keychain's key with another fingerprint. RA2 shows both;
    /// a typed K0 that the ring answers with 01 leaves the serial's item unchanged.
    func testTheRestoreCaseShowsBothFingerprintsAndKeepsTheSerialsItem() {
        let old: [UInt8] = Array(0x70 ..< 0x80)
        let w = world(keychain: false, entry: true, ringKey: old)
        try! w.keys.store(key: old, serial: w.serial)
        w.owner.existingKey = lowercaseHex(Self.key)
        XCTAssertEqual(w.run(), .latched(reason: "authentication refused (result 01)"))
        let page = w.owner.pages.first { $0.step == .ra2 && $0.message.hasPrefix("This phone holds a key with fingerprint") }?.message ?? ""
        XCTAssertTrue(page.contains(KeyHash.fingerprint(key: old, digest: TestSHA256())), page)
        XCTAssertTrue(page.contains(KeyHash.fingerprint(key: Self.key, digest: TestSHA256())), page)
        XCTAssertTrue(page.contains("docs/disaster-restore.md"))
        XCTAssertEqual(w.key, old)
        XCTAssertEqual(pending(w), Self.key)
        XCTAssertEqual(w.ring.writes.auths, 1)
        XCTAssertEqual(w.state.rings[w.serial]?.cursorMs, 5_000_000, "the entry is untouched")
    }

    // MARK: Interruptions (test 12)

    /// A kill at RA1 to RA6 (before its commit) resumes at RA1, clearing the link's fields; `scan` stays.
    func testAKillBeforeRA6sCommitResumesAtRA1() throws {
        for step: PairingStep in [.ra1, .ra2, .ra3, .ra4, .ra5, .ra6] {
            let w = world(entry: true)
            w.crash(at: step)
            if step != .ra1 { w.setWizard { $0.scan = true } }
            if step == .ra5 || step == .ra6 { XCTAssertNotNil(w.wizard?.peripheralId, "\(step)") }
            let atRA2 = sight(w, .ra2)
            let from = w.owner.shown.count
            XCTAssertEqual(w.run(), .finished, "\(step)")
            XCTAssertEqual(w.shown(from: from).first, .ra1, "\(step)")
            let resumed = try XCTUnwrap(atRA2.value?.wizard, "\(step)")
            XCTAssertNil(resumed.peripheralId, "\(step)")
            XCTAssertNil(resumed.probeClass, "\(step)")
            XCTAssertNil(resumed.hardwareId, "\(step)")
            XCTAssertNil(resumed.firmware, "\(step)")
            XCTAssertFalse(resumed.escrowConfirmed, "\(step)")
            XCTAssertEqual(resumed.scan, step != .ra1, "\(step)")
            XCTAssertEqual(wizardBlocks(w), 1, "\(step)")
        }
    }

    /// After RA6's commit: RA7 while registration is pending, else RA8; after RA8's `.ok`, RA9 is done.
    func testAKillAfterRA6sCommitResumesAtRA7OrRA8() {
        let w = world()
        w.crash(at: .ra7)
        XCTAssertEqual(w.wizard?.authOk, true)
        var from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.shown(from: from), [.ra7, .ra8, .ra9])
        XCTAssertEqual(wizardBlocks(w), 1, "no second authentication of the wizard")

        let v = world()
        v.crash(at: .ra8)
        from = v.owner.shown.count
        XCTAssertEqual(v.run(), .finished)
        XCTAssertEqual(v.shown(from: from), [.ra8, .ra9])

        let u = world(entry: true)
        u.peripheralId = "I2"
        u.crash(at: .ra9)
        XCTAssertNil(u.wizard, "RA9's commit came before its page")
        XCTAssertEqual(u.state.rings[u.serial]?.peripheralId, "I2")
    }

    // MARK: Entry points and other parts

    /// §5.7: Start over changes nothing in part adopt; Take over while a pairing of the ring is open stops.
    func testStartOverDoesNothingAndAnOpenPairingBlocksATakeOver() throws {
        let w = world()
        w.owner.script["confirmOuraAppCutOff"] = [.no]
        XCTAssertEqual(w.run(), .stopped(at: .ra3, reason: PairingFlow.takeOverCutOffText))
        let before = w.wizard
        try w.flow.startOver(serial: w.serial)
        XCTAssertEqual(w.wizard, before)
        XCTAssertTrue(PairingFlow.abandonAllowed(try XCTUnwrap(w.wizard)))
        try w.flow.abandon(serial: w.serial)
        XCTAssertNil(w.wizard)

        let v = PairingWorld()
        v.owner.script["confirmReset"] = [.no]
        guard case .stopped(.r2, _) = v.run() else { return XCTFail() }
        v.takeOver = true
        XCTAssertEqual(v.run(), .stopped(at: .ra1, reason: "A pairing of this ring is open. Finish it or abandon it first. " + Self.warn))
        XCTAssertEqual(v.wizard?.part, PairingFlow.partReset)
    }

    /// §7.2's interim P1 text: Start for a ring the server lists as registered, with no entry on this phone.
    func testP1ForARegisteredRingPointsToTakeOver() {
        let w = world()
        w.takeOver = false
        XCTAssertEqual(w.run(), .stopped(at: .p1, reason: PairingFlow.registeredAtP1Text))
        XCTAssertNil(w.wizard)
    }

    /// §6.2 (WP-R5): R15 stores the response's cutover and sends no hint while the entry has none.
    func testR15StoresTheCutoverAndSendsNoHintWithoutOne() {
        let w = PairingWorld()
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.server.hints, [nil])
        XCTAssertNotNil(w.server.rings[w.serial]?.cutoverUtcMs)
        XCTAssertEqual(w.state.rings[w.serial]?.cutoverUtcMs, w.server.rings[w.serial]?.cutoverUtcMs)
    }

    /// §6.2 (WP-R5): an entry from before the field gets the cutover from one ring object of a registered ring,
    /// keeps it when a later one shows null, and ignores a ring that is not registered.
    func testNoteCutoversNeverOverwritesWithNull() throws {
        let w = PairingWorld()
        try w.store.update { $0.rings[w.serial] = newRingState() }
        var ring = FakeServer.ring(w.serial, state: "registered")
        ring.cutoverUtcMs = 123
        try w.store.noteCutovers([ring], phoneNowMs: w.now, mono: nil)
        XCTAssertEqual(w.state.rings[w.serial]?.cutoverUtcMs, 123)
        ring.cutoverUtcMs = nil
        try w.store.noteCutovers([ring], phoneNowMs: w.now, mono: nil)
        XCTAssertEqual(w.state.rings[w.serial]?.cutoverUtcMs, 123)
        ring.cutoverUtcMs = 456
        ring.state = "authorised"
        try w.store.noteCutovers([ring], phoneNowMs: w.now, mono: nil)
        XCTAssertEqual(w.state.rings[w.serial]?.cutoverUtcMs, 123)
        try w.store.noteCutovers([FakeServer.ring("OTHER0001", state: "registered")], phoneNowMs: w.now, mono: nil)
        XCTAssertNil(w.state.rings["OTHER0001"])
    }

    /// §6.2 (review 5): P2's key restore notes the cutover of the ring object it reads.
    func testP2sKeyRestoreNotesTheCutover() {
        let w = world(keychain: false, entry: true)
        w.takeOver = false
        w.owner.existingKey = lowercaseHex(Self.key)
        XCTAssertNil(w.state.rings[w.serial]?.cutoverUtcMs)
        XCTAssertEqual(w.run(), .stopped(at: .p2, reason: PairingFlow.keyRestoredText))
        XCTAssertEqual(w.state.rings[w.serial]?.cutoverUtcMs, Self.cutover)
    }

    /// §6.2 (review 5): the server checks (P1, R1, R8) note the cutovers of the status's rings, here another
    /// ring this phone holds, before they stop for it.
    func testTheServerChecksNoteTheStatussCutovers() throws {
        let w = PairingWorld()
        var other = FakeServer.ring("OTHER0001", state: "registered")
        other.cutoverUtcMs = 777
        w.server.rings["OTHER0001"] = other
        try w.store.update { $0.rings["OTHER0001"] = newRingState() }
        XCTAssertEqual(w.run(), .stopped(at: .p1, reason: "Another ring is registered on your server. End its ownership first."))
        XCTAssertEqual(w.state.rings["OTHER0001"]?.cutoverUtcMs, 777)
    }

    // MARK: Review round 1

    /// RA1 refuses a server whose role is not "live" (review 4, M26): no wizard, nothing sent to the ring.
    func testRA1RefusesAServerThatIsNotLive() {
        let w = world()
        w.server.role = "scratch"
        XCTAssertEqual(w.run(), .stopped(at: .ra1, reason: "This server is not your live server (its role is scratch). " + Self.warn))
        XCTAssertNil(w.wizard)
        XCTAssertTrue(w.ring.writes.isEmpty)
    }

    /// RA6: a battery reply the app cannot read (a 0d frame too short) stops as a lost link, with nothing
    /// committed (review 4, M30).
    func testAnUnreadableBatteryReplyCommitsNothing() {
        let w = world()
        w.ring.batteryAfterAuth = .bytes([0x0d, 0x02, 0x50, 0x00])
        XCTAssertEqual(w.run(), .stopped(at: .ra6, reason: PairingFlow.takeOverLostText + " " + Self.warn))
        XCTAssertNil(w.state.rings[w.serial])
        XCTAssertEqual(w.wizard?.authOk, false)
    }

    /// Review (f): a sync latch stops the take-over at RA1, before a key is asked for or anything is sent.
    func testASyncLatchStopsAtRA1BeforeTheKey() throws {
        let w = world(keychain: false, entry: true)
        let reason = "authentication failed twice without a result"
        try w.store.update { $0.syncLatch = Pause(reason: reason, atMs: 1) }
        XCTAssertEqual(w.run(), .latched(reason: reason))
        XCTAssertEqual(w.owner.asked, [])
        XCTAssertNil(w.wizard)
        XCTAssertTrue(w.ring.writes.isEmpty)
        XCTAssertTrue(w.server.checks.isEmpty)
    }

    /// Review observation 7: the run leaves the gate only after RA9's commit moved the entry to the wizard's
    /// identifier (I2), so no background connect is armed by I1 in between.
    func testTheGateIsLeftAfterRA9sCommit() throws {
        let w = world(entry: true)
        w.peripheralId = "I2"
        let atLeave = Box<AppState?>(nil)
        w.log.onNote = { [unowned w] message in
            if message == "left the gate", atLeave.value == nil { atLeave.value = w.state }
        }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(atLeave.value?.rings[w.serial]?.peripheralId, "I2")
        XCTAssertNil(atLeave.value?.wizard)
    }

    /// Review observation 7: with the gate left after RA9's commit, every RA8 stop still leaves it, once: the
    /// session's error, skip and latch, and a cancel on RA8's page.
    func testEveryRA8StopLeavesTheGate() throws {
        let drainStop = PairingOutcome.stopped(at: .ra8, reason: PairingFlow.takeOverDrainText + " " + Self.warn)
        let pausedStop = PairingOutcome.stopped(at: .ra8, reason: PairingFlow.takeOverDrainPausedText + " " + Self.warn)
        func check(_ w: PairingWorld, _ ended: PairingOutcome?, _ expected: PairingOutcome, line: UInt = #line) {
            XCTAssertEqual(ended, expected, line: line)
            XCTAssertEqual(w.shown().last, .ra8, line: line)
            XCTAssertFalse(w.gate.pairingActive, line: line)
            XCTAssertEqual(w.log.count(containing: "left the gate"), 1, line: line)
        }
        func atRA8(_ w: PairingWorld, _ body: @escaping () -> Void) {
            let base = w.owner.onShow
            w.owner.onShow = { step in
                base?(step)
                if step == .ra8 { body() }
            }
        }

        let error = world(entry: true)
        error.ring.dropOnFetch = { _ in true }
        check(error, error.run(), drainStop)

        let skipped = world(entry: true)   // a pause set after RA1, which stops on one (audit 1 item 2)
        atRA8(skipped) { [unowned skipped] in _ = try? skipped.store.update { $0.drainPause = Pause(reason: "damaged", atMs: 1) } }
        check(skipped, skipped.run(), pausedStop)

        // Review 7a11f2d5 finding 3: RA8's own START finds the outbox full, sets `outbox_full` and skips.
        let full = world(entry: true)
        atRA8(full) { [unowned full] in full.files.seed("/app/Outbox/full.orb", size: Int(StateStore.outboxLimitBytes)) }
        check(full, full.run(), pausedStop)
        XCTAssertEqual(full.state.drainPause?.reason, StateStore.pauseOutboxFull)
        XCTAssertFalse(PairingFlow.takeOverDrainPausedText.contains("charger"))

        let latched = world(entry: true)
        atRA8(latched) { [unowned latched] in latched.keys.remove(serial: latched.serial) }
        check(latched, latched.run(), .latched(reason: DrainEngine.noKeyReason))

        let cancelled = world(entry: true)
        let task = Box<Task<Void, Never>?>(nil)
        atRA8(cancelled) { task.value?.cancel() }
        let flow = cancelled.flow, serial = cancelled.serial
        let ended = ResultBox<PairingOutcome>()
        task.value = cancelled.sim.executor.start { ended.set(await flow.run(serial: serial, takeOver: true)) }
        XCTAssertTrue(cancelled.advance(until: { ended.value != nil }))
        cancelled.checkAfterRun()
        check(cancelled, ended.value, .stopped(at: .ra8, reason: PairingWorld.interruptedWarned))
    }

    /// §6.2 (WP-R5, data:D4): a 403 `ring_not_registered` sets both pending flags.
    func testA403RingNotRegisteredSetsBothPendingFlags() throws {
        let w = PairingWorld()
        XCTAssertEqual(w.run(), .finished)
        let entry = try XCTUnwrap(w.state.rings[w.serial])
        XCTAssertFalse(entry.registrationPending)
        XCTAssertFalse(entry.verificationPending)
        let batch = try XCTUnwrap(w.state.outbox.first?.batchId)
        _ = try w.store.recordUploadResult(batchId: batch, action: uploadAction(status: 403, code: "ring_not_registered", retryAfter: nil),
                                           newCount: nil, nowMs: w.now)
        XCTAssertEqual(w.state.rings[w.serial]?.registrationPending, true)
        XCTAssertEqual(w.state.rings[w.serial]?.verificationPending, true)
    }
}
