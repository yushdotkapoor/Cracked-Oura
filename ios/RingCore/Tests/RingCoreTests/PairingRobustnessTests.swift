// The reset-day wizard's robustness fixes of the final audit (WP-P): abandoning a pairing, P1 and a ring
// this phone already holds, R3/R4 asked again after "Not done", a held first write, the identifier after a
// Forget, the refused extended fetch, a cancel during R16, a truncated install reply, redacted frames and
// Bluetooth turned off.

import Foundation
import XCTest
@testable import RingCore

/// A connect error that says Bluetooth is off (what the app's BLEError.bluetoothUnavailable is).
struct BluetoothOffForTests: BluetoothStateError {
    var bluetoothUnavailable: Bool { true }
}

final class PairingRobustnessTests: XCTestCase {
    // MARK: Abandon (ios-core-state-2, ios-app-flow-1)

    /// A wizard for a serial the ring does not report stops at R5 for good; it can be abandoned, and the
    /// ring's real serial then pairs from P1.
    func testASerialMismatchAtR5CanBeAbandonedAndTheRealSerialPairs() throws {
        let w = PairingWorld()
        w.ring.reportedSerial = "RING0O01"
        guard case .stopped(at: .r5, let reason) = w.run() else { return XCTFail() }
        XCTAssertTrue(reason.hasPrefix("This is not the ring this pairing is for"), reason)
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, true)
        XCTAssertEqual(w.ring.installs, 0)
        XCTAssertTrue(PairingFlow.abandonAllowed(try XCTUnwrap(w.wizard)))
        XCTAssertThrowsError(try w.flow.abandon(serial: "OTHER0001")) { XCTAssertEqual($0 as? GuardError, .notAllowed) }
        XCTAssertNotNil(w.wizard)
        XCTAssertNoThrow(try w.flow.abandon(serial: w.serial))
        XCTAssertNil(w.wizard, "closed: the start page shows again")
        XCTAssertEqual(w.ring.installs, 0, "nothing was sent to the ring")

        w.ring.reportedSerial = nil
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.shown(from: from).first, .p1)
        XCTAssertEqual(w.ring.installs, 1)
    }

    /// Abandoning is refused once an install of this wizard may have reached the ring: with the flag set,
    /// with an install outstanding, and once acknowledged; and while a run is in flight. Nothing is written.
    func testAbandonIsRefusedOnceAnInstallWasSent() {
        // Refused by the ring (`25 01 02`) after an unanswered install: "refused", the flag true. (Every install
        // refused outright allows Abandon: PairingEveryInstallRefusedTests.)
        let refused = PairingWorld()
        refused.ring.installMode = { $0 == 1 ? .ignore : .status(0x02) }
        guard case .stopped(at: .r9, _) = refused.run() else { return XCTFail() }
        XCTAssertEqual(refused.wizard?.installSentBefore, true)
        assertAbandonRefused(refused)
        // A Start over to R5 sets the counters to 0, but the flag stays: still refused.
        XCTAssertNoThrow(try refused.flow.startOver(serial: refused.serial))
        XCTAssertEqual(refused.wizard?.installAttempts, 0)
        assertAbandonRefused(refused)

        // Killed after the install frame: "sent", then "unknown" on launch.
        let killed = PairingWorld()
        killed.killAfterTheInstallFrame()
        assertAbandonRefused(killed)

        // Acknowledged, R10 passed, stopped at R12.
        let acked = PairingWorld()
        acked.ring.connectFails = { $0 >= 3 }   // R5, R7 (bond proof, then R8-R10), then R12's reconnect fails
        guard case .stopped(at: .r12, _) = acked.run() else { return XCTFail() }
        XCTAssertEqual(acked.wizard?.installState, .acked)
        assertAbandonRefused(acked)

        // Every state the wizard can hold with an install sent, by the rule alone.
        var w = CodecStateTests.bareWizard()
        w.installSentBefore = true
        XCTAssertFalse(PairingFlow.abandonAllowed(w))
        for state in [InstallState.sent, .unknown, .acked, .refused] {
            var v = CodecStateTests.bareWizard()
            v.installState = state
            v.installAttempts = 1
            XCTAssertFalse(PairingFlow.abandonAllowed(v), "\(state)")
        }
    }

    private func assertAbandonRefused(_ w: PairingWorld, file: StaticString = #filePath, line: UInt = #line) {
        let before = w.files.contents("/app/state.json")
        XCTAssertThrowsError(try w.flow.abandon(serial: w.serial), file: file, line: line) {
            XCTAssertEqual($0 as? GuardError, .notAllowed, file: file, line: line)
        }
        XCTAssertEqual(w.files.contents("/app/state.json"), before, "state.json byte-identical", file: file, line: line)
        XCTAssertNotNil(w.wizard, file: file, line: line)
    }

    /// While a run is in flight abandoning is refused (the process's one wizard slot).
    func testAbandonIsRefusedWhileARunIsInFlight() {
        let w = PairingWorld()
        w.owner.freezeAt = .r3
        let ended = w.start()
        XCTAssertTrue(w.advance(until: { w.owner.frozen == .r3 }))
        XCTAssertNil(ended.value)
        XCTAssertThrowsError(try w.flow.abandon(serial: w.serial)) { XCTAssertEqual($0 as? GuardError, .notAllowed) }
        XCTAssertNotNil(w.wizard)
    }

    /// A ring this phone already holds an entry of, whose R15 registration is pending: Start (P1) opens no
    /// wizard, retries the registration, and the ring keeps syncing.
    func testP1RefusesAPairedRingAndRetriesItsRegistration() throws {
        let w = PairingWorld()
        w.server.failures["register"] = ServerError(status: 503, code: "busy", retryAfter: nil)
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.state.rings[w.serial]?.registrationPending, true)
        let installs = w.ring.installs, pages = w.owner.shown.count

        // The server still refuses: the stop says registration is pending.
        XCTAssertEqual(w.run(), .stopped(at: .p1, reason: PairingFlow.alreadyPairedPendingText))
        XCTAssertNil(w.wizard, "no wizard opened")
        XCTAssertTrue(Schedule.paired(w.state, serial: w.serial))

        // The server answers again: Start registers the ring.
        w.server.failures = [:]
        XCTAssertEqual(w.run(), .stopped(at: .p1, reason: PairingFlow.alreadyPairedText))
        XCTAssertNil(w.wizard)
        XCTAssertEqual(w.state.rings[w.serial]?.registrationPending, false)
        XCTAssertEqual(w.server.rings[w.serial]?.state, "registered")
        XCTAssertTrue(Schedule.paired(w.state, serial: w.serial))
        XCTAssertEqual(w.ring.installs, installs, "nothing was sent to the ring")
        XCTAssertEqual(Set(w.shown(from: pages)), [.p1], "no other page after the first pairing")
    }

    /// The state an earlier build could leave (a wizard reopened for a ring with an entry, stopped at R6 with
    /// our key on the ring): it can be abandoned, and the pending registration is then retried.
    func testAWizardReopenedForAPairedRingCanBeAbandoned() throws {
        let w = PairingWorld()
        w.server.failures["register"] = ServerError(status: 503, code: "busy", retryAfter: nil)
        XCTAssertEqual(w.run(), .finished)
        w.server.failures = [:]
        let entry = try XCTUnwrap(w.state.rings[w.serial])
        try w.store.update { s in
            var reopened = CodecStateTests.bareWizard()
            reopened.serial = w.serial
            reopened.part = "reset"
            reopened.ownerResetConfirmed = true
            reopened.probeClass = ProbeClass.keyed.rawValue
            s.wizard = reopened
        }
        XCTAssertFalse(Schedule.paired(w.state, serial: w.serial))
        XCTAssertNoThrow(try w.flow.abandon(serial: w.serial))
        XCTAssertNil(w.wizard)
        XCTAssertEqual(w.state.rings[w.serial], entry, "the entry is kept as it was")
        XCTAssertTrue(Schedule.paired(w.state, serial: w.serial))
        let flow = w.flow, serial = w.serial
        _ = w.sim.run { await flow.retryPending(serial: serial); return true }
        XCTAssertEqual(w.state.rings[w.serial]?.registrationPending, false)
    }

    // MARK: A ring entry without its key on this phone (WP-A1's absent-key latch; reviewer finding 1)

    /// The phone lost the ring's key (restored from a backup): P1 puts the server's escrowed key back from the
    /// owner's copy, sends nothing to the ring, opens no wizard, and leaves the entry and the latch as they are.
    func testAMissingKeyIsRestoredFromTheServersCopyWithNothingSentToTheRing() throws {
        let w = PairingWorld()
        XCTAssertEqual(w.run(), .finished)
        let key = try XCTUnwrap(w.keys.key(serial: w.serial))
        w.keys.remove(serial: w.serial)
        try w.store.update { $0.syncLatch = Pause(reason: DrainEngine.noKeyReason, atMs: 1) }
        let before = w.state, writes = w.ring.writes.count, connects = w.ring.connectCalls, pages = w.owner.shown.count
        w.owner.existingKey = lowercaseHex(key)
        XCTAssertEqual(w.run(), .stopped(at: .p2, reason: PairingFlow.keyRestoredText))
        XCTAssertEqual(try w.keys.key(serial: w.serial), key)
        XCTAssertEqual(w.ring.writes.count, writes, "no frame written")
        XCTAssertEqual(w.ring.connectCalls, connects, "no connect")
        XCTAssertNil(w.wizard, "no wizard left open")
        XCTAssertTrue(Schedule.paired(w.state, serial: w.serial))
        XCTAssertEqual(w.state.rings, before.rings, "the entry as it was")
        XCTAssertEqual(w.state.syncLatch, before.syncLatch, "the owner clears the stop")
        XCTAssertEqual(w.shown(from: pages), [.p1, .p2])
        // The key is back: the next Start is the paired ring's stop.
        XCTAssertEqual(w.run(), .stopped(at: .p1, reason: PairingFlow.alreadyPairedText))
    }

    /// A key that is not the server's is refused and nothing is stored; without an escrowed key the restore
    /// stops, asks for nothing and makes no key.
    func testTheRestoreTakesOnlyTheServersKey() throws {
        let w = PairingWorld()
        XCTAssertEqual(w.run(), .finished)
        let key = try XCTUnwrap(w.keys.key(serial: w.serial))
        w.keys.remove(serial: w.serial)
        let writes = w.ring.writes.count
        w.owner.existingKey = lowercaseHex(key.map { $0 ^ 0xff })
        XCTAssertEqual(w.run(), .stopped(at: .p2, reason: "That key is not the one your server holds (its fingerprint differs)."))
        XCTAssertNil(try w.keys.key(serial: w.serial))
        XCTAssertNil(w.wizard)

        w.server.rings[w.serial]?.keyEscrowed = false
        w.server.rings[w.serial]?.keyFingerprint = nil
        let asked = w.owner.asked.count
        XCTAssertEqual(w.run(), .stopped(at: .p2, reason: PairingFlow.noEscrowToRestoreText))
        XCTAssertNil(try w.keys.key(serial: w.serial), "no key made")
        XCTAssertEqual(w.owner.asked.count, asked, "nothing asked")
        XCTAssertNil(w.wizard)
        XCTAssertEqual(w.ring.writes.count, writes, "no frame written")
    }

    /// Review 7a11f2d5 item 6 (mutants M13b, M13c): the first pairing's 404 text, which invites `cli ring
    /// authorise`, stays at P2's restore and in serverText's 404; only the take-over's RA1 has its own.
    func testP2AndServerTextsA404InviteTheAuthorise() throws {
        let w = PairingWorld()
        XCTAssertEqual(w.run(), .finished)
        w.keys.remove(serial: w.serial)
        w.server.rings[w.serial] = nil
        XCTAssertEqual(w.run(), .stopped(at: .p2, reason: PairingFlow.unknownRingText))
        XCTAssertNil(try w.keys.key(serial: w.serial))
        XCTAssertEqual(PairingFlow.serverText(ServerError(status: 404, code: "unknown_ring", retryAfter: nil)), PairingFlow.unknownRingText)
        XCTAssertTrue(PairingFlow.unknownRingText.contains("cli ring authorise"))
    }

    /// While R11's verification is pending the server's key was never confirmed for this ring: no restore, no
    /// Keychain write and no `markKeyVerified`; the entry and the latch stay (WP-P D).
    func testNoRestoreWhileTheVerificationIsPending() throws {
        let w = PairingWorld()
        XCTAssertEqual(w.run(), .finished)
        let key = try XCTUnwrap(w.keys.key(serial: w.serial))
        w.keys.remove(serial: w.serial)
        try w.store.update {
            $0.rings[w.serial]?.verificationPending = true
            $0.syncLatch = Pause(reason: DrainEngine.noKeyReason, atMs: 1)
        }
        let before = w.state, calls = w.server.calls.count
        w.owner.existingKey = lowercaseHex(key)
        XCTAssertEqual(w.run(), .stopped(at: .p2, reason: PairingFlow.restoreUnverifiedText))
        XCTAssertEqual(w.run(), .stopped(at: .p2, reason: PairingFlow.restoreUnverifiedText), "Retry too")
        XCTAssertNil(try w.keys.key(serial: w.serial), "no Keychain write")
        XCTAssertFalse(w.server.calls.dropFirst(calls).contains("markKeyVerified"))
        XCTAssertEqual(w.state.rings, before.rings, "the entry as it was")
        XCTAssertEqual(w.state.syncLatch, before.syncLatch, "the latch as it was")
        XCTAssertNil(w.wizard)
    }

    /// Any other key store error (a locked phone) is not a missing key: P1 stops with the unreadable text and
    /// asks for no key (ruling E maps only `wrongKeyLength` to no key).
    func testALockedKeyStoreIsNotAMissingKey() throws {
        let w = PairingWorld()
        XCTAssertEqual(w.run(), .finished)
        let asked = w.owner.asked.count, writes = w.ring.writes.count, pages = w.owner.shown.count
        w.keys.locked = true
        XCTAssertEqual(w.run(), .stopped(at: .p1, reason: "The key store on this phone cannot be read now. Unlock the phone and try again."))
        XCTAssertEqual(w.owner.asked.count, asked, "no restore asked")
        XCTAssertEqual(w.shown(from: pages), [.p1], "no restore page")
        XCTAssertEqual(w.ring.writes.count, writes)
        w.keys.locked = false
        XCTAssertEqual(w.run(), .stopped(at: .p1, reason: PairingFlow.alreadyPairedText), "the key was there all along")
    }

    /// A stored key that is not 16 bytes counts as missing: the fingerprint-checked restore replaces it (WP-P E).
    func testAKeyOfTheWrongLengthIsRestored() throws {
        let w = PairingWorld()
        XCTAssertEqual(w.run(), .finished)
        let key = try XCTUnwrap(w.keys.key(serial: w.serial))
        try w.keys.store(key: Array(key.prefix(15)), serial: w.serial)
        w.owner.existingKey = lowercaseHex(key)
        XCTAssertEqual(w.run(), .stopped(at: .p2, reason: PairingFlow.keyRestoredText))
        XCTAssertEqual(try w.keys.key(serial: w.serial), key)
    }

    // MARK: R3 and R4 after "Not done" (ios-app-flow-2)

    func testRetryAfterNotDoneAtR3ShowsR3AndR4() {
        let w = PairingWorld()
        w.owner.script["confirmOuraAppCutOff"] = [.no]
        guard case .stopped(at: .r3, _) = w.run() else { return XCTFail() }
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, true)
        let from = w.owner.shown.count, asked = w.owner.asked.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(Array(w.shown(from: from).prefix(3)), [.r3, .r4, .r5])
        XCTAssertEqual(Array(w.owner.asked.dropFirst(asked).prefix(2)), ["confirmOuraAppCutOff", "confirmForgotten"])
    }

    func testStartOverAfterNotDoneAtR3ShowsR3AndR4() {
        let w = PairingWorld()
        w.owner.script["confirmOuraAppCutOff"] = [.no]
        guard case .stopped(at: .r3, _) = w.run() else { return XCTFail() }
        XCTAssertNoThrow(try w.flow.startOver(serial: w.serial))
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(Array(w.shown(from: from).prefix(3)), [.r3, .r4, .r5])
    }

    /// "Not done" at R4: R3 was confirmed, so only R4 is asked again.
    func testRetryAfterNotDoneAtR4ShowsR4() {
        let w = PairingWorld()
        w.owner.script["confirmForgotten"] = [.no]
        guard case .stopped(at: .r4, _) = w.run() else { return XCTFail() }
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(Array(w.shown(from: from).prefix(2)), [.r4, .r5])
    }

    /// A new R2 (after a Start over to R2) asks R3 and R4 again, though they were confirmed before it.
    func testANewR2AsksR3AndR4Again() {
        let w = PairingWorld()
        w.ring.key = Array(0x50 ..< 0x60)   // keyed by another host: R6 stops before any install
        guard case .stopped(at: .r6, _) = w.run() else { return XCTFail() }
        XCTAssertEqual(w.wizard?.forgottenConfirmed, true)
        XCTAssertNoThrow(try w.flow.startOver(serial: w.serial))   // to R2
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, false)
        w.ring.key = nil
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(Array(w.shown(from: from).prefix(5)), [.r1, .r2, .r3, .r4, .r5])
    }

    /// M3: a record an earlier build wrote (no R3/R4 confirmations) with the flag true, Started over, resumes
    /// at R5: R3's and R4's pages advise setting the ring up again, never while our key may be on the ring.
    func testAnEarlierBuildsRecordWithTheFlagTrueResumesAtR5() throws {
        let w = PairingWorld()
        w.ring.installMode = { n in n == 1 ? .status(0x02) : .ack }
        guard case .stopped(at: .r9, _) = w.run() else { return XCTFail() }
        w.setWizard {
            $0.ouraAppCutOffConfirmed = false
            $0.forgottenConfirmed = false
        }
        XCTAssertEqual(w.wizard?.installSentBefore, true)
        try w.flow.startOver(serial: w.serial)
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        let steps = w.shown(from: from)
        XCTAssertEqual(steps.first, .r5, "\(steps)")
        XCTAssertFalse(steps.contains(.r3) || steps.contains(.r4), "\(steps)")
    }

    // MARK: R5's first write held by the pairing prompt (ios-protocol-safety-3)

    /// iOS holds R5's first write (the firmware read) for 6 s while the owner reads the pairing prompt; the
    /// ring answers at once after it. The reply is still taken.
    func testA6SecondWriteDelayAtR5StillGetsTheFirmwareReply() {
        let w = PairingWorld()
        w.ring.writeHoldMs = { $0 == 1 ? 6_000 : 0 }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.writes.first, [0x08, 0x03, 0x00, 0x00, 0x00])
        XCTAssertEqual(w.ring.installs, 1)
    }

    /// The bound still holds once the write returned: a ring that never answers times out 5 s after it.
    func testTheReplyTimeoutStartsAfterTheWrite() {
        let sim = Sim(nowMs: 1_000_000)
        let ring = WizRing(clock: sim.clock, trace: Trace(), serial: "RING0001")
        ring.writeHoldMs = { _ in 6_000 }
        ring.firmwareSilent = { _ in true }
        let sender = CommandSender(transport: ring, clock: sim.clock, digest: TestSHA256(), log: RecordingLog())
        let opened = sim.run {
            await RingLink.withConnection(transport: ring, clock: sim.clock, connectTimeoutMs: 30_000, sender: sender) { _ -> (LinkError?, UInt64) in
                let start = sim.clock.nowMs()
                do {
                    _ = try await sender.request(.firmware, context: SendContext(inPairing: true, wizard: nil), timeoutMs: 5_000,
                                                 accept: { $0.tag == 0x09 })
                    return (nil, sim.clock.nowMs() - start)
                } catch {
                    return (error as? LinkError, sim.clock.nowMs() - start)
                }
            }
        }
        guard case .ran(let result)? = opened else { return XCTFail("\(String(describing: opened))") }
        XCTAssertEqual(result.0, .timeout)
        XCTAssertEqual(result.1, 11_000, "6 s in the write, then 5 s for the reply")
    }

    // MARK: The identifier after "forget the ring again" (ios-protocol-safety-4)

    func testANoToBondQuestion1ClearsTheRecordedIdentifier() throws {
        let w = PairingWorld()
        w.owner.script["pairingPromptSeen"] = [.no]
        guard case .stopped(at: .r5, let reason) = w.run() else { return XCTFail() }
        let forget = try XCTUnwrap(reason.range(of: "forget the ring again"), reason)
        let retry = try XCTUnwrap(reason.range(of: "tap Retry"), reason)
        XCTAssertLessThan(forget.lowerBound, retry.lowerBound, "forget before Retry (the review): \(reason)")
        XCTAssertNil(w.wizard?.peripheralId, "the next run scans for the ring")
        XCTAssertEqual(w.run(), .finished)   // R5 records it again
        XCTAssertEqual(w.state.rings[w.serial]?.peripheralId, w.peripheralId)
    }

    // MARK: The refused extended fetch (design-app-2, v3:1142)

    /// R16's fetch is refused with `2f 02 00 41` while the probe's reply does not read as "off": the stop says
    /// so, and Retry offers the bundling page at R13; once approved, `2f 02 03 01` is sent and R16 finishes.
    func testARefusedFetchInR16OffersApproveBundling() {
        let w = PairingWorld()
        w.ring.bundlingReply = [0x2f, 0x03, 0x21, 0x05, 0x00]   // a layout bundlingShowsOff does not read as off
        w.ring.refuseFetchWhileBundlingOff = true
        XCTAssertEqual(w.run(), .stopped(at: .r16, reason: PairingFlow.fetchRefusedText))
        XCTAssertFalse(w.owner.asked.contains("approveBundling"))
        XCTAssertFalse(w.ring.writes.contains(Frames.bundlingOn))
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.shown(from: from).first, .r13)
        XCTAssertEqual(w.owner.asked.filter { $0 == "approveBundling" }.count, 1)
        XCTAssertEqual(w.ring.writes.filter { $0 == Frames.bundlingOn }.count, 1)
        XCTAssertEqual(w.ring.installs, 1)
    }

    /// The same with a probe that gets no reply; and the owner who leaves bundling off: nothing is sent and
    /// the next Retry asks again.
    func testARefusedFetchWithASilentProbeAndTheOwnerSayingNo() {
        let w = PairingWorld()
        w.ring.bundlingReply = [0x77, 0x00]   // not a 0x2f reply: the probe times out
        w.ring.refuseFetchWhileBundlingOff = true
        XCTAssertEqual(w.run(), .stopped(at: .r16, reason: PairingFlow.fetchRefusedText))
        w.owner.script["approveBundling"] = [.no]
        XCTAssertEqual(w.run(), .stopped(at: .r16, reason: PairingFlow.fetchRefusedText))
        XCTAssertFalse(w.ring.writes.contains(Frames.bundlingOn))
        XCTAssertEqual(w.wizard?.bundlingApproved, false)
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.owner.asked.filter { $0 == "approveBundling" }.count, 2)
        XCTAssertEqual(w.ring.writes.filter { $0 == Frames.bundlingOn }.count, 1)
    }

    /// The owner approved `2f 02 03 01` at R13, but the ring turned bundling off again before R16 and refused
    /// its fetch (`2f 02 00 41`): the refusal stores no (WP-P A). `saveFails`: that save fails (the stored yes
    /// stays; reviewer item 4).
    private func refusedAfterAnApproval(saveFails: Bool = false) -> PairingWorld {
        let w = PairingWorld()
        if saveFails {
            w.log.onNote = { [unowned w] note in if note.hasPrefix("R16 session:") { w.files.failNextMutation = true } }
        }
        w.ring.refuseFetchWhileBundlingOff = true
        let recordAtR5 = w.owner.onShow
        var turnedOff = false
        w.owner.onShow = { [unowned w] step in
            recordAtR5?(step)
            if step == .r16, !turnedOff { turnedOff = true; w.ring.bundlingOff = true }
        }
        XCTAssertEqual(w.run(), .stopped(at: .r16, reason: saveFails ? PairingFlow.saveFailedText + " " + PairingFlow.noForgetText : PairingFlow.fetchRefusedText))
        w.log.onNote = nil
        XCTAssertEqual(w.owner.bundlingAsks, [false], "approved at R13")
        XCTAssertEqual(w.wizard?.bundlingApproved, saveFails, "the refusal stores no, unless that save failed")
        return w
    }

    /// "Leave it off" on the page a refused fetch brings sticks: after an R14 stop, Retry asks again, and no
    /// `2f 02 03 01` goes out without a new yes. Also when the refusal's save failed (reviewer item 4): this
    /// process still asks, and the no is stored over the old yes.
    func testLeaveItOffAfterARefusedFetchSticksAcrossAnR14Stop() {
        for saveFails in [false, true] {
            let w = refusedAfterAnApproval(saveFails: saveFails)
            let from = w.ring.writes.count
            w.owner.script["approveBundling"] = [.no, .no]
            w.ring.onWrite = { [unowned ring = w.ring] bytes in if bytes.first == 0x12, bytes.count == 11 { ring.dropLink() } }
            guard case .stopped(.r14, _) = w.run() else { return XCTFail("R14's clock write lost") }
            XCTAssertEqual(w.owner.bundlingAsks, [false, true], "\(saveFails): the refusal is the reason")
            guard case .stopped(.r14, _) = w.run() else { return XCTFail("R14's clock write lost") }
            XCTAssertEqual(w.owner.bundlingAsks, [false, true, false], "\(saveFails): asked again")
            XCTAssertFalse(w.ring.writes.dropFirst(from).contains(Frames.bundlingOn), "\(saveFails): no new yes, no 2f 02 03 01")
            XCTAssertEqual(w.wizard?.bundlingApproved, false, "\(saveFails)")
        }
    }

    /// After a refused fetch and a relaunch (the in-memory reason is gone) the stored no still holds: Retry asks
    /// before any `2f 02 03 01`.
    func testARefusedFetchIsAskedAgainAfterARelaunch() {
        let w = refusedAfterAnApproval()
        w.relaunch()
        let mark = w.trace.lines.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.owner.bundlingAsks, [false, false])
        let lines = Array(w.trace.lines.dropFirst(mark))
        let asked = lines.firstIndex(of: "ask approveBundling"), sent = lines.firstIndex { $0.hasSuffix("write 2f 02 03") }
        XCTAssertNotNil(asked)
        XCTAssertNotNil(sent)
        XCTAssertLessThan(asked ?? .max, sent ?? -1, "asked before 2f 02 03 01")
    }

    // MARK: KEYED_PROBE_REPLY unknown (WP-P B)

    /// While `KEYED_PROBE_REPLY` is not `.refused` (`.unknown`: J3 not run; `.battery`: K5) the reset part does
    /// not start: P1-P5 run (phone and server only), then the stop names J3, before R1's and R2's pages and with no
    /// ring command; Retry too.
    func testAKeyedProbeReplyOtherThanRefusedRefusesTheResetPartBeforeR2() {
        for reply in [KeyedProbeReply.unknown, .battery] {
            let w = PairingWorld(keyedProbeReply: reply)
            XCTAssertEqual(w.run(), .stopped(at: .r1, reason: PairingFlow.keyedProbeNotRefusedText), "\(reply)")
            XCTAssertEqual(w.run(), .stopped(at: .r1, reason: PairingFlow.keyedProbeNotRefusedText), "\(reply)")
            XCTAssertTrue(w.owner.shown.contains(.p5), "\(reply): P1-P5 ran")
            XCTAssertFalse(w.owner.shown.contains(.r1), "\(reply)")
            XCTAssertFalse(w.owner.shown.contains(.r2), "\(reply): no reset page")
            XCTAssertFalse(w.owner.asked.contains("confirmReset"), "\(reply)")
            XCTAssertEqual(w.ring.writes.count, 0, "\(reply): no frame")
            XCTAssertEqual(w.ring.connectCalls, 0, "\(reply): no connect")
            XCTAssertEqual(w.wizard?.ownerResetConfirmed, false, "\(reply)")
            XCTAssertNotNil(w.key, "\(reply): the key is kept")
        }
    }

    /// A wizard already past R2 when the build's value is `.unknown` is not stranded: it resumes and pairs.
    func testAWizardPastR2ResumesWhileTheKeyedProbeReplyIsUnknown() {
        let w = PairingWorld()
        w.keyedProbeReply = .unknown
        w.crash(at: .r5)   // R2 confirmed under .refused; the relaunched flow has .unknown
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, true)
        XCTAssertEqual(w.run(), .finished)
    }

    // MARK: A cancel during R16's session (gap-g3-1, A28 §7.10)

    /// Not a cancel: a real link loss in R16's session is the ring's outcome and is saved (M4: the guard is the
    /// cancel's alone).
    func testALinkLossInR16IsStillSaved() {
        let w = PairingWorld()
        w.ring.dropOnFetch = { $0 == 1 }
        guard case .stopped(at: .r16, _) = w.run() else { return XCTFail() }
        XCTAssertEqual(w.state.rings[w.serial]?.retryStep, 1)
    }

    /// The wizard's run is cancelled while R16's session connects, or right after it wrote its
    /// authentication block: nothing of that session is saved in the ring's entry.
    func testACancelDuringR16SavesNothing() throws {
        for point in ["connect", "block"] {
            let w = PairingWorld()
            let task = Box<Task<Void, Never>?>(nil)
            let atR16 = Box(false)
            let base = w.owner.onShow
            w.owner.onShow = { step in
                base?(step)
                if step == .r16 { atR16.value = true }
            }
            if point == "connect" {
                w.engineTransport.onCall = { tag, what in
                    if tag == "r16", what == "connect" { task.value?.cancel() }
                }
            } else {
                w.ring.onWrite = { bytes in
                    if atR16.value, bytes.count == 19, bytes.starts(with: Frames.authPrefix) { task.value?.cancel() }
                }
            }
            let flow = w.flow, serial = w.serial
            let ended = ResultBox<PairingOutcome>()
            task.value = w.sim.executor.start { ended.set(await flow.run(serial: serial)) }
            XCTAssertTrue(w.advance(until: { ended.value != nil }), point)
            w.settle()
            XCTAssertEqual(ended.value, .stopped(at: .r16, reason: PairingWorld.interruptedWarned), point)
            let entry = try XCTUnwrap(w.state.rings[w.serial], point)
            XCTAssertEqual(entry.authFailStreak, 0, point)
            XCTAssertEqual(entry.retryStep, 0, point)
            XCTAssertEqual(entry.nextAttemptMs, 0, point)
            XCTAssertNil(w.state.syncLatch, point)
            XCTAssertTrue(w.log.lines.contains { $0.contains("session cancelled") }, point)
        }
    }

    // MARK: A truncated install reply (ios-protocol-safety-5)

    /// `25 05 00` (5 bytes declared, 1 present) is not the acknowledgement: the install is "unknown" and the
    /// probe decides (the ring is still reset, so a second install is sent and acknowledged).
    func testATruncatedInstallReplyIsNotAnAcknowledgement() {
        let w = PairingWorld()
        w.ring.installMode = { n in n == 1 ? .frame([0x25, 0x05, 0x00]) : .ack }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.installs, 2)
        XCTAssertTrue(w.log.lines.contains { $0.contains("R9 install unknown") })
    }

    // MARK: Frames on a stop page (ios-protocol-safety-6)

    func testAFrameThatMayHoldTheKeyIsNotShownOnAStopPage() {
        let key: [UInt8] = Array(0xa0 ..< 0xb0)
        XCTAssertFalse(PairingFlow.hex([0x24, 0x10] + key).contains("a0 a1"))
        XCTAssertFalse(PairingFlow.hex([0x2f, 0x11, 0x2d] + key).contains("a0 a1"))
        XCTAssertEqual(PairingFlow.hex([0x0d, 0x01, 0x40]), "0d 01 40")

        let w = PairingWorld()
        w.ring.probeAnswer = { _ in .bytes([0x24, 0x10] + key) }
        guard case .stopped(at: .r6, let reason) = w.run() else { return XCTFail() }
        XCTAssertTrue(reason.contains("24 … (18 bytes, not shown)"), reason)
        XCTAssertFalse(reason.contains("a0 a1"), reason)
    }

    // MARK: Bluetooth off or not allowed (ios-app-flow-3)

    func testBluetoothOffAtR5HasItsOwnText() {
        let w = PairingWorld()
        w.ring.connectFails = { $0 == 1 }
        w.ring.connectFailure = BluetoothOffForTests()
        XCTAssertEqual(w.run(), .stopped(at: .r5, reason: PairingFlow.bluetoothOffText))
        XCTAssertFalse(PairingFlow.bluetoothOffText.contains("next to the phone"))
        XCTAssertEqual(w.run(), .finished)
    }

    /// At R12 the key is on the ring: the Bluetooth-off stop keeps R12's warning, and §3.2's rewrite leaves it.
    func testBluetoothOffAtR12KeepsR12sWarning() {
        let w = PairingWorld()
        w.ring.connectFails = { $0 >= 3 }   // R12 is the third connection
        w.ring.connectFailure = BluetoothOffForTests()
        XCTAssertEqual(w.run(), .stopped(at: .r12, reason: PairingFlow.bluetoothOffAtR12Text))
        XCTAssertTrue(PairingFlow.bluetoothOffAtR12Text.hasSuffix("Do not use Forget This Device."))
        w.ring.connectFails = { _ in false }
        XCTAssertEqual(w.run(), .finished)
    }

    /// Any other connect failure keeps the text it had.
    func testAnotherConnectFailureAtR5KeepsItsText() {
        let w = PairingWorld()
        w.ring.connectFails = { $0 == 1 }
        guard case .stopped(at: .r5, let reason) = w.run() else { return XCTFail() }
        XCTAssertTrue(reason.hasPrefix("The phone could not connect to the ring. Put it next to the phone"), reason)
    }
}
