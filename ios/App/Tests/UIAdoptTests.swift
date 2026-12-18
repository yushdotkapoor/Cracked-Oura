// Amendment 29 WP-R6: the App's take-over. The offer rules of §5.2 (plainly with no entry or a latched one,
// behind a confirmation for a healthy entry, only while no pairing is open); Retry takes over again; RA3 calls
// `readyPage` (the app's `central.prepare()`); RA5 records the ring's identifier; RA9's closing page; the
// status line of an open take-over; the status refresh notes the cutovers. UIAdoptLinkTests: §5.10's App
// tests 1-3 (Rule LINK in AppScreens.flow).

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

private func adoptWizard(_ serial: String, peripheralId: String?, scan: Bool = false, past ra6: Bool = false) -> WizardState {
    var w = WizardState(serial: serial, part: "adopt", keySha256: nil, escrowConfirmed: ra6, offlineCopyConfirmed: false,
                        ownerResetConfirmed: false, peripheralId: peripheralId, hardwareId: nil, firmware: nil,
                        bootloader: nil, api: nil, promptSeen: false, probeClass: ra6 ? "keyed" : nil, bondProven: false,
                        resetEvidence: nil, installState: .none, installAttempts: 0, installAckInferred: false,
                        authOk: ra6, verifiedReported: ra6, reconnectOk: ra6, bundlingApproved: false)
    w.scan = scan
    return w
}

private func entry(_ peripheralId: String) -> RingState {
    RingState(peripheralId: peripheralId, hardwareId: nil, firmware: nil, bootloader: nil, api: nil, cursorMs: 0,
              marker: nil, fetchBackMs: 0, ffAtTop: false, clockRecordKnown: false, ownClockMissed: false,
              replaying: false, unreachableSuspected: false, lastEvidenceMs: 0, lastNewDataMs: 0, lastDrainMs: 0,
              nextAttemptMs: 0, retryStep: 0, damagedStreak: 0, authFailStreak: 0, registrationPending: false,
              verificationPending: false)
}

private struct SilentOwner: OwnerPrompt {
    func ask(_ question: OwnerQuestion) async -> OwnerAnswer { .cancelled }
    func show(step: PairingStep, message: String) async {}
}

final class UIAdoptStatusTests: XCTestCase {
    static let now: UInt64 = 1_800_000_000_000
    let serial = "RING0001"

    func testTheOpenTakeOverLineShowsUntilRA6sCommit() {
        var s = AppState(v: 1, rings: [serial: entry("p")], outbox: [], tzLog: [], lastTz: nil, rejectionsInARow: 0,
                         syncLatch: nil, uploadPause: nil, drainPause: nil, wizard: adoptWizard(serial, peripheralId: nil))
        func shown(_ text: String = StatusLines.takeOverOpenText) -> Bool {
            StatusLines.lines(state: s, rejected: 0, server: nil, nowMs: Self.now, time: { "t\($0)" })
                .contains(StatusLine(.warning, text))
        }
        XCTAssertTrue(shown())
        s.wizard?.authNoResult = 1   // Abandon is refused from here (audit 1 N3): the line does not offer it
        XCTAssertTrue(shown(StatusLines.takeOverOpenNoAbandonText))
        XCTAssertFalse(shown())
        s.wizard?.authNoResult = 0
        s.wizard = adoptWizard(serial, peripheralId: "p", past: true)
        XCTAssertFalse(shown(), "after RA6's commit the ring syncs")
        s.wizard?.part = "reset"
        s.wizard?.reconnectOk = false
        XCTAssertFalse(shown())
        s.wizard = nil
        XCTAssertFalse(shown())
    }

    func testTheStatusRefreshNotesTheCutovers() async throws {
        let root = NSTemporaryDirectory() + "ouraring-adopt-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let files = try DarwinFileStore(root: root + "/Ring")
        let store = StateStore(files: files, directory: files.root, notifier: SilentNotifier())
        try store.update { $0.rings[serial] = entry("p") }
        let ring = RingInfo(serial: serial, state: "registered", cutoverUtcMs: Self.now - 1000, resumeCursorMs: 0,
                            recordsTotal: 0, keyEscrowed: true, keyFingerprint: nil, keyVerified: true, confirmedCopies: 1,
                            cleanBeforeMs: Self.now - 2000, serverNowMs: Self.now + 300_000)
        let log = RecordingLog()
        let m = StatusModel(state: store, files: files, clock: SteppedClock(Self.now), log: log,
                            server: { .status(ServerStatus(role: "live", serverTimeMs: Self.now, rings: [ring], backupLastOkMs: nil)) },
                            wake: {})
        XCTAssertNil(try store.read().rings[serial]?.cutoverUtcMs)
        await m.refresh()
        XCTAssertEqual(try store.read().rings[serial]?.cutoverUtcMs, Self.now - 1000)
        // PKG-7's migration: the clean time, 10 min earlier, with the phone's clocks at the answer.
        XCTAssertEqual(try store.read().rings[serial]?.cleanBeforeMs, Self.now - 602_000)
        XCTAssertEqual(try store.read().rings[serial]?.cleanFrame,
                       PhoneReading(wallMs: Self.now, mono: MonoReading(ms: Self.now)))
        XCTAssertEqual(log.lines, ["[background] clocks: wall \(Self.now) ms, monotonic \(Self.now) ms, no boot id"])
    }

    /// Device check A3's line: each refresh logs the wall clock and the monotonic clock, each as itself, also when the
    /// server does not answer; or that the monotonic clock is the missing part.
    func testTheStatusRefreshLogsBothClocks() async throws {
        struct Clock: RingClock {
            let mono: MonoReading?
            func nowMs() -> UInt64 { 1_800_000_000_000 }
            func sleep(ms: UInt64) async {}
            func monotonic() -> MonoReading? { mono }
        }
        let root = NSTemporaryDirectory() + "ouraring-clocks-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let files = try DarwinFileStore(root: root + "/Ring")
        let store = StateStore(files: files, directory: files.root, notifier: SilentNotifier())
        let log = RecordingLog()
        for mono in [MonoReading(ms: 259_200_000), nil] {
            await StatusModel(state: store, files: files, clock: Clock(mono: mono), log: log, server: { .unreachable }, wake: {}).refresh()
        }
        XCTAssertEqual(log.lines, ["[background] clocks: wall 1800000000000 ms, monotonic 259200000 ms, no boot id",
                                   "[background] clocks: wall 1800000000000 ms, no monotonic clock"])
    }

    /// PKG-7a (#00ad2ed0, one line, one button): a phone clock set forward after a relaunch reads as a ring restart with no
    /// counter going back. The line's one button, "Read the ring again from the start", re-checks the ring's clock first
    /// (a fresh server answer, then re-anchor). With no answer, or with the phone's clock over 5 min off the server's, it
    /// stops: no ask, no wake, nothing written, and the line under the restart says why (the button stays). Otherwise the
    /// ask is recorded in the same commit, also when re-anchor cleared the mark (then no warning line is left) and when it
    /// was refused for want of a clean time (the mark stays, without its button while the ask waits); then one wake. The
    /// rebase waits for the next session's start. A second tap does nothing.
    func testReadAgainReChecksTheClockFirstAndAsksOnlyWhenAllowed() async throws {
        let restart = "The ring restarted, or its clock jumped, on \(StatusModel.phoneTime(Self.now - 3_600_000)). Some records may not have been read since. If this phone's clock was changed, set it right first (Settings, General, Date & Time, Set Automatically)."
        let asked = "[pairing] status: the owner asked to read the ring again from the start; the next sync does it"
        for (label, serverNow, clean, answers, cleared, logs, refusal) in [
            ("in step", Self.now + 60_000, Optional(Self.now - 86_400_000), true, true,
             ["[pairing] status: the ring's clock re-checked; the next sync measures it afresh", asked], String?.none),
            ("no clean time", Self.now, nil, true, false,
             ["[pairing] status: the ring's clock was not re-checked (no reset time or no time from your server, or no monotonic clock)", asked], nil),
            ("phone 6 min off", Self.now + 360_000, Self.now - 86_400_000, true, false,
             ["[pairing] status: the ring's clock was not re-checked: the phone's clock is over 5 min off your server's; nothing asked"],
             "Not read again: this phone's clock is more than 5 minutes off your server's. Set it right first (Settings, General, Date & Time, Set Automatically), then try again."),
            ("no answer", Self.now, Self.now - 86_400_000, false, false,
             ["[pairing] status: the ring's clock was not re-checked: no answer from your server; nothing asked"],
             "Not read again: your server did not answer, so the ring's clock could not be re-checked. Try again when your server can be reached.")] {
            let root = NSTemporaryDirectory() + "ouraring-readagain-" + UUID().uuidString.lowercased()
            defer { try? FileManager.default.removeItem(atPath: root) }
            let files = try DarwinFileStore(root: root + "/Ring")
            let store = StateStore(files: files, directory: files.root, notifier: SilentNotifier())
            try store.update {
                var r = entry("p")
                r.restartSeenMs = Self.now - 3_600_000
                r.restart = RestartNote(oldTopMs: 9, crossoverDone: true, counterBack: false)
                r.cleanBeforeMs = Self.now - 86_400_000 - 600_000
                r.clockEpoch = ClockEpoch(epochMs: 1, atMs: Self.now - 3_600_000, offsetMs: 0, mono: nil, spanMs: 10_800_000)
                r.cursorMs = 50
                r.marker = Marker(tag: 0x60, ringMs: 49, bodySha256: "ab")
                $0.rings[serial] = r
            }
            let ring = RingInfo(serial: serial, state: "registered", cutoverUtcMs: nil, resumeCursorMs: 0, recordsTotal: 0,
                                keyEscrowed: true, keyFingerprint: nil, keyVerified: true, confirmedCopies: 2,
                                cleanBeforeMs: clean, serverNowMs: serverNow)
            let log = RecordingLog()
            final class Count: @unchecked Sendable { var value = 0 }
            let woken = Count()
            let m = StatusModel(state: store, files: files, clock: SteppedClock(Self.now), log: log,
                                server: { answers ? .status(ServerStatus(role: "live", serverTimeMs: serverNow, rings: [ring], backupLastOkMs: nil)) : .unreachable },
                                wake: { woken.value += 1 })
            XCTAssertEqual(m.lines.filter { $0.text.contains("restarted") || $0.action == .readAgain(serial) }, [StatusLine(.warning, restart, .readAgain(serial))], "\(label): one line, one button")
            let before = try XCTUnwrap(try store.read().rings[serial])
            await m.readAgain(serial: serial)
            let after = try XCTUnwrap(try store.read().rings[serial])
            XCTAssertEqual(log.lines.filter { $0.hasPrefix("[pairing]") }, logs, label)
            if let refusal {
                XCTAssertEqual(after, before, "\(label): nothing recorded")
                XCTAssertEqual(woken.value, 0, label)
                let shown = m.lines.filter { $0.text == restart || $0.text == refusal }
                XCTAssertEqual(shown, [StatusLine(.warning, restart, .readAgain(serial)), StatusLine(.info, refusal)], label)
                continue
            }
            XCTAssertEqual(after.readAgainAskedMs, Self.now, "\(label): the ask stands")
            XCTAssertEqual(after.cursorMs, before.cursorMs, "\(label): the rebase waits for the next session")
            XCTAssertEqual(after.marker, before.marker, label)
            XCTAssertFalse(after.replaying, label)
            XCTAssertEqual(after.restartSeenMs == nil, cleared, label)
            XCTAssertEqual(after.clockEpoch == nil, cleared, label)
            XCTAssertEqual(woken.value, 1, label)
            XCTAssertEqual(m.lines.filter { $0.text.contains("restarted") || $0.action == .readAgain(serial) }, cleared ? [] : [StatusLine(.warning, restart)], "\(label): no button while the ask waits")
            XCTAssertTrue(m.lines.contains(StatusLine(.info, "The ring will be read again from the start at the next sync.")), label)
            if cleared {
                XCTAssertEqual(after.cleanBeforeMs, Self.now - 86_400_000 - 600_000)
                XCTAssertEqual(after.cleanFrame?.wallMs, Self.now)
                XCTAssertNotNil(after.cleanFrame?.mono, "in memory, within this process")
            } else {
                XCTAssertEqual(after.cleanBeforeMs, before.cleanBeforeMs, label)
                XCTAssertNil(after.cleanFrame, label)
            }
            let lines = log.lines.count
            await m.readAgain(serial: serial)
            XCTAssertEqual(try store.read().rings[serial], after, "\(label): a second tap does nothing")
            XCTAssertEqual(log.lines.count, lines, label)
            XCTAssertEqual(woken.value, 1, label)
        }
    }

    /// N7 (#fe40e89c): a refusal shown under the restart line goes away with the next recorded ask, also one whose re-anchor
    /// is refused for want of a clean time (the mark stays), and whenever the mark changes or clears; it never comes back
    /// for a later mark.
    func testTheReadAgainRefusalClearsWithAnAskOrANewMark() async throws {
        let serial = self.serial
        let noAnswer = "Not read again: your server did not answer, so the ring's clock could not be re-checked. Try again when your server can be reached."
        for next in ["an ask, no clean time", "a new mark", "the mark cleared"] {
            let root = NSTemporaryDirectory() + "ouraring-readagain-" + UUID().uuidString.lowercased()
            defer { try? FileManager.default.removeItem(atPath: root) }
            let files = try DarwinFileStore(root: root + "/Ring")
            let store = StateStore(files: files, directory: files.root, notifier: SilentNotifier())
            try store.update {
                var r = entry("p")
                r.restartSeenMs = Self.now - 3_600_000
                r.restart = RestartNote(oldTopMs: 9, crossoverDone: true, counterBack: false)
                r.cleanBeforeMs = Self.now - 86_400_000 - 600_000
                $0.rings[serial] = r
            }
            let ring = RingInfo(serial: serial, state: "registered", cutoverUtcMs: nil, resumeCursorMs: 0, recordsTotal: 0,
                                keyEscrowed: true, keyFingerprint: nil, keyVerified: true, confirmedCopies: 2,
                                cleanBeforeMs: nil, serverNowMs: Self.now)
            final class Answers: @unchecked Sendable { var up = false }
            let answers = Answers()
            let m = StatusModel(state: store, files: files, clock: SteppedClock(Self.now), log: RecordingLog(),
                                server: { answers.up ? .status(ServerStatus(role: "live", serverTimeMs: Self.now, rings: [ring], backupLastOkMs: nil)) : .unreachable },
                                wake: {})
            await m.readAgain(serial: serial)
            XCTAssertTrue(m.lines.contains(StatusLine(.info, noAnswer)), next)
            switch next {
            case "an ask, no clean time":
                answers.up = true
                await m.readAgain(serial: serial)
                XCTAssertNotNil(try store.read().rings[serial]?.readAgainAskedMs, next)
                XCTAssertNotNil(try store.read().rings[serial]?.restartSeenMs, "\(next): the mark stays")
            case "a new mark":
                try store.update { $0.rings[serial]?.restartSeenMs = Self.now - 60_000 }
            default:
                try store.update { $0.rings[serial]?.restartSeenMs = nil }
            }
            XCTAssertFalse(m.lines.contains { $0.text.hasPrefix("Not read again") }, next)
            if next != "an ask, no clean time" {   // and never back for the old mark's value either
                try store.update { $0.rings[serial]?.restartSeenMs = Self.now - 3_600_000 }
                XCTAssertFalse(m.lines.contains { $0.text.hasPrefix("Not read again") }, "\(next), then the old mark again")
            }
        }
    }

    /// N3 (#0a8eaab2): a re-read that starts while the tap waits for the server's answer (a session's E2 crossover sets
    /// `replaying`) leaves the tap nothing to ask: nothing recorded, no re-anchor, no wake, and a log line that says so.
    func testReadAgainRecordsNothingWhenAReReadStartedMeanwhile() async throws {
        let serial = self.serial
        let root = NSTemporaryDirectory() + "ouraring-readagain-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let files = try DarwinFileStore(root: root + "/Ring")
        let store = StateStore(files: files, directory: files.root, notifier: SilentNotifier())
        try store.update {
            var r = entry("p")
            r.restartSeenMs = Self.now - 3_600_000
            r.restart = RestartNote(oldTopMs: 9, crossoverDone: true, counterBack: false)
            r.cleanBeforeMs = Self.now - 86_400_000 - 600_000
            $0.rings[serial] = r
        }
        let ring = RingInfo(serial: serial, state: "registered", cutoverUtcMs: nil, resumeCursorMs: 0, recordsTotal: 0,
                            keyEscrowed: true, keyFingerprint: nil, keyVerified: true, confirmedCopies: 2,
                            cleanBeforeMs: Self.now - 86_400_000, serverNowMs: Self.now)
        let log = RecordingLog()
        final class Count: @unchecked Sendable { var value = 0 }
        let woken = Count()
        let m = StatusModel(state: store, files: files, clock: SteppedClock(Self.now), log: log,
                            server: {
                                try? store.update { $0.rings[serial]?.replaying = true }   // a session's crossover, meanwhile
                                return .status(ServerStatus(role: "live", serverTimeMs: Self.now, rings: [ring], backupLastOkMs: nil))
                            },
                            wake: { woken.value += 1 })
        await m.readAgain(serial: serial)
        let after = try XCTUnwrap(try store.read().rings[serial])
        XCTAssertNil(after.readAgainAskedMs)
        XCTAssertNil(after.readAgainStartedMs)
        XCTAssertNotNil(after.restartSeenMs, "no re-anchor")
        XCTAssertEqual(woken.value, 0)
        XCTAssertEqual(log.lines.filter { $0.hasPrefix("[pairing]") },
                       ["[pairing] status: nothing asked: an ask already waits, the ring is already being read again, or its restart mark cleared"])
    }
}

#if DEBUG   // WizardWorld runs on the DEBUG-only scripted fakes
final class UIAdoptTests: XCTestCase {
    static let key = [UInt8](0x40 ..< 0x50)

    /// The server's registered ring with this app's key escrowed and verified; the key on this phone and on
    /// the ring. `entry`: this phone's entry (the world's identifier); `latched`: a sync latch.
    private func world(entry hasEntry: Bool, latched: Bool = false) throws -> WizardWorld {
        let w = try WizardWorld()
        try w.keys.store(key: Self.key, serial: w.serial)
        w.ring.key = Self.key
        w.server.rings[w.serial] = RingInfo(serial: w.serial, state: "registered", cutoverUtcMs: WizardWorld.start - 86_400_000,
                                            resumeCursorMs: 0, recordsTotal: 0, keyEscrowed: false, keyFingerprint: nil,
                                            keyVerified: true, confirmedCopies: 1)
        w.server.holdKey(Self.key, serial: w.serial)
        try w.store.update { s in
            if hasEntry { s.rings[w.serial] = entry(w.peripheralId) }
            if latched { s.syncLatch = Pause(reason: "authentication failed twice without a result", atMs: WizardWorld.start) }
        }
        return w
    }

    /// Taps Take over with the serial typed and drives the run to its end.
    private func takeOver(_ w: WizardWorld, file: StaticString = #filePath, line: UInt = #line) -> WizardPage {
        let done = w.tap(.takeOver, text: w.serial)
        XCTAssertTrue(w.drive(until: { done.isSet }), "the run never ended", file: file, line: line)
        return w.model.page
    }

    /// The take-over steps the run's pages showed.
    private func takeOverSteps(_ w: WizardWorld) -> [PairingStep] { w.steps.filter(PairingFlow.isTakeOver) }

    func testTakeOverIsOfferedWhileNoPairingIsOpen() throws {
        let w = try world(entry: false)
        XCTAssertEqual(w.look().actions, [.start, .takeOver])
        try w.store.update { $0.wizard = adoptWizard(w.serial, peripheralId: nil) }
        XCTAssertEqual(w.look().actions, [.start], "Continue only")
        try w.store.update { $0.wizard?.part = "reset" }
        XCTAssertEqual(w.look().actions, [.start])
    }

    /// §5.2: a healthy entry asks first; Cancel goes back with nothing opened; confirming takes over to RA9.
    func testAHealthyEntryAsksBeforeItTakesOver() throws {
        let w = try world(entry: true)
        w.tap(.takeOver, text: w.serial)
        var page = w.look()
        XCTAssertEqual(page.kind, .question)
        XCTAssertEqual(page.text, WizardModel.confirmTakeOverText)
        XCTAssertTrue(page.text.hasSuffix(" " + PairingFlow.noForgetText), "a take-over page (audit 1 N3)")
        XCTAssertEqual(page.actions, [.confirmTakeOver, .done])
        XCTAssertEqual(page.serial, w.serial)
        XCTAssertTrue(w.flows.isEmpty, "nothing ran")
        w.tap(.done)
        page = w.look()
        XCTAssertEqual(page.kind, .start)
        XCTAssertNil(w.wizard)
        XCTAssertTrue(w.flows.isEmpty)

        w.tap(.takeOver, text: w.serial)
        page = w.run(.confirmTakeOver)
        XCTAssertEqual(page.kind, .finished)
        XCTAssertEqual(page.step, .ra9, "RA9's closing page")
        XCTAssertEqual(page.text, PairingFlow.takeOverDoneText + " " + PairingFlow.neverListText)
        XCTAssertEqual(takeOverSteps(w), [.ra1, .ra2, .ra3, .ra4, .ra5, .ra6, .ra7, .ra8, .ra9])
        XCTAssertEqual(w.readyPages, 1, "RA3 calls readyPage (the app's central.prepare())")
        XCTAssertNil(w.wizard)
        XCTAssertEqual(w.state.rings[w.serial]?.peripheralId, w.peripheralId)
        XCTAssertEqual(w.ring.installs, 0, "a take-over never installs a key")
    }

    /// §5.2: with no entry, or a latched one, Take over runs at once. RA5's hook records the identifier the
    /// new entry gets; the latch stops the connect until the owner clears it.
    func testNoEntryOrALatchedEntryTakesOverAtOnce() throws {
        let w = try world(entry: false)
        let page = takeOver(w)
        XCTAssertFalse(w.pages.contains { $0.text == WizardModel.confirmTakeOverText })
        XCTAssertEqual(page.step, .ra9)
        XCTAssertEqual(w.state.rings[w.serial]?.peripheralId, w.peripheralId, "RA5 recorded it")
        XCTAssertEqual(w.readyPages, 1)

        let latched = try world(entry: true, latched: true)
        let stopped = takeOver(latched)
        XCTAssertFalse(latched.pages.contains { $0.text == WizardModel.confirmTakeOverText })
        XCTAssertEqual(latched.flows.count, 1)
        XCTAssertTrue(stopped.actions.contains(.clearStop), "\(stopped)")
        XCTAssertEqual(latched.ring.auths, 0)
    }

    /// RA1's latch (review 8) stops before the wizard opens: once the owner clears the stop, the RA1 page
    /// offers Retry (it closed no take-over), and the Retry takes over to RA9.
    func testClearingRA1sLatchOffersRetry() throws {
        let w = try world(entry: true, latched: true)
        let stopped = takeOver(w)
        XCTAssertEqual(stopped.kind, .latched)
        XCTAssertEqual(stopped.step, .ra1)
        XCTAssertNil(w.wizard)
        let cleared = w.tap(.clearStop)
        XCTAssertTrue(w.drive(until: { cleared.isSet }))
        XCTAssertNil(w.state.syncLatch)
        let page = w.look()
        XCTAssertEqual(page.step, .ra1)
        XCTAssertTrue(page.actions.contains(.retry), "\(page)")
        XCTAssertEqual(w.run(.retry).step, .ra9)
        XCTAssertTrue(w.steps.allSatisfy(PairingFlow.isTakeOver), "\(w.steps)")
    }

    /// Audit 1 item 1 (B-F1, C-3): RA3's page, the first that waits, shows RA1's last upload and the
    /// second-phone stop as the owner sees it; Not done stops there with nothing sent to the ring.
    func testRA3sVisiblePageCarriesTheLastUploadAndNotDoneStops() throws {
        let w = try world(entry: true)
        w.server.rings[w.serial]?.lastUpload = RingInfo.LastUpload(atMs: WizardWorld.start - 3_600_000, device: "old phone", records: 42)
        let lastUpload = PairingFlow.lastUploadText(w.server.rings[w.serial]?.lastUpload)
        let seen = WizardEngineTests.Box<WizardPage>()
        w.tap(.takeOver, text: w.serial)
        let done = w.tap(.confirmTakeOver)
        XCTAssertTrue(w.drive(until: { done.isSet }, owner: { page in
            guard page.step == .ra3 else { return nil }
            seen.value = page
            return (.no, "")
        }))
        let ra3 = try XCTUnwrap(seen.value)
        XCTAssertEqual(ra3.text, lastUpload + " " + PairingFlow.takeOverIntroText + " " + PairingFlow.takeOverPrepareText)
        XCTAssertTrue(ra3.text.contains("old phone, 42 records"), ra3.text)
        XCTAssertEqual(ra3.buttons.map(\.title), ["Done", "Not done"])
        let stopped = w.model.page
        XCTAssertEqual(stopped.kind, .stopped)
        XCTAssertEqual(stopped.step, .ra3)
        XCTAssertEqual(stopped.text, PairingFlow.takeOverCutOffText)
        XCTAssertEqual(stopped.actions, [.retry, .abandon])
        XCTAssertEqual(w.ring.connectCalls, 0)
        XCTAssertEqual(w.ring.writes, [])
    }

    /// RA5 stops when the app did not record the ring's identifier, before any key-derived frame.
    func testRA5NeedsTheRecordedIdentifier() throws {
        let w = try world(entry: false)
        w.reportsPeripheral = false
        let page = takeOver(w)
        XCTAssertEqual(page.step, .ra5)
        XCTAssertTrue(page.text.contains("This app did not record which Bluetooth device the ring is."), page.text)
        XCTAssertEqual(w.ring.nonceRequests, 0)
        XCTAssertEqual(w.ring.auths, 0)
    }

    /// Review 1 (§5.5, Retry no): Continue of an open take-over that RA1 closes (ended, authorised, unknown,
    /// reset) offers no Retry, and a Retry tapped anyway runs nothing.
    func testRA1sClosingStopsOfferNoRetry() throws {
        let cases: [(String, (inout RingInfo?) -> Void)] = [
            ("ended", { $0?.state = "ended" }),
            ("authorised", { $0?.state = "authorised" }),
            ("other state", { $0?.state = "revoked" }),
            ("unknown", { $0 = nil }),
            ("reset", { $0?.resetAtMs = WizardWorld.start - 1000 }),
        ]
        for (name, change) in cases {
            let w = try world(entry: true)
            var ring = w.server.rings[w.serial]
            change(&ring)
            w.server.rings[w.serial] = ring
            try w.store.update { $0.wizard = adoptWizard(w.serial, peripheralId: nil) }
            let page = w.run()   // Continue
            XCTAssertEqual(page.kind, .stopped, name)
            XCTAssertEqual(page.step, .ra1, name)
            XCTAssertFalse(page.actions.contains(.retry), "\(name): \(page.actions)")
            XCTAssertNil(w.wizard, name)
            let runs = w.model.runsStarted
            w.tap(.retry)
            XCTAssertEqual(w.model.runsStarted, runs, name)
            XCTAssertTrue(w.steps.allSatisfy(PairingFlow.isTakeOver), "\(name): \(w.steps)")
        }
    }

    /// Audit 1 D-2: an older server's 400 `bad_body` at RA2 closes the take-over: no Retry, Change the serial,
    /// and the Status tab no longer says the take-over is open.
    func testAnOlderServersBadBodyAtRA2ClosesTheTakeOver() throws {
        let w = try world(entry: true)
        w.server.failures["checkKey"] = ServerError(status: 400, code: "bad_body", retryAfter: nil)
        w.tap(.takeOver, text: w.serial)
        let done = w.tap(.confirmTakeOver)
        XCTAssertTrue(w.drive(until: { done.isSet }))
        let page = w.model.page
        XCTAssertEqual(page.kind, .stopped)
        XCTAssertEqual(page.step, .ra2)
        XCTAssertEqual(page.text, PairingFlow.takeOverOldServerText + " " + PairingFlow.noForgetText)
        XCTAssertEqual(page.buttons.map(\.title), ["Change the serial"])
        XCTAssertTrue(page.text.contains("tap Change the serial"), "the text names the page's button (review 7a11f2d5 Δ2)")
        XCTAssertNil(w.wizard)
        let lines = StatusLines.lines(state: try w.store.read(), rejected: 0, server: nil, nowMs: WizardWorld.start, time: { "t\($0)" })
        XCTAssertFalse(lines.contains { $0.text.hasPrefix("Take over is open") }, "\(lines)")
        XCTAssertEqual(w.ring.connectCalls, 0)
        XCTAssertEqual(w.ring.writes, [])
    }

    /// Review 1 (b): a Retry after an RA stop whose wizard vanished between the page and the run (another
    /// writer, between Retry's claim and the run's first read) takes over again; it never enters P1.
    func testARetryAfterATakeOverStopNeverEntersP1() throws {
        let w = try world(entry: false)
        try w.store.update { $0.wizard = adoptWizard(w.serial, peripheralId: nil) }
        w.ring.connectFails = { _ in true }
        let page = w.run()   // Continue: the run is not a Take over tap
        XCTAssertEqual(page.step, .ra4)
        XCTAssertTrue(page.actions.contains(.retry), "\(page.actions)")
        w.ring.connectFails = { _ in false }
        let retry = page.button(.retry)   // as drawn: the reads after it are Retry's claim, then the run's
        let direct = StateStore(files: w.files, directory: w.files.root, notifier: SilentNotifier())
        w.hooks.beforeRead(2) { try! direct.update { $0.wizard = nil } }
        let seen = w.steps.count
        let done = w.perform(retry)
        XCTAssertTrue(w.drive(until: { done.isSet }))
        XCTAssertGreaterThan(w.steps.count, seen, "the Retry ran")
        let after = Array(w.steps.dropFirst(seen))
        XCTAssertTrue(after.allSatisfy(PairingFlow.isTakeOver), "\(after)")
        XCTAssertEqual(w.model.page.step, .ra9, "\(w.model.page)")
    }

    /// A take-over's stop before its wizard opened (RA1, no server): Retry takes over again; it never runs the
    /// reset part.
    func testRetryOfATakeOverStopTakesOverAgain() throws {
        let w = try world(entry: false)
        w.server.unreachable = ["status"]
        var page = takeOver(w)
        XCTAssertEqual(page.step, .ra1)
        XCTAssertNil(w.wizard)
        XCTAssertTrue(page.actions.contains(.retry), "\(page)")
        w.server.unreachable = []
        page = w.run(.retry)
        XCTAssertEqual(page.step, .ra9)
        XCTAssertTrue(w.steps.allSatisfy(PairingFlow.isTakeOver), "\(w.steps)")
    }
}
#endif

/// §5.10's App tests 1-3: Rule LINK in AppScreens.flow, over the real links and a FakeDriver.
final class UIAdoptLinkTests: XCTestCase {
    static let i1 = BackgroundLinksTests.ringA
    static let i2 = BackgroundLinksTests.ringB
    let serial = UIRoutedTransportTests.serial

    private func world(wizard: WizardState) throws -> UIRoutedTransportTests.World {
        let w = try UIRoutedTransportTests.World(answersStart: false)
        try w.keychain.store(key: Array(0 ..< 16), serial: serial)
        try w.services.state.update { s in
            s.rings[serial] = entry(Self.i1)
            s.wizard = wizard
        }
        return w
    }

    /// App test 1, and test 3's cases on the entry's identifier and on a scan.
    func testATakeOverOnI1UsesTheBackgroundsEngineThenScans() async throws {
        let w = try world(wizard: adoptWizard(serial, peripheralId: nil))
        var first: WizardFlow? = AppScreens.flow(serial: serial, services: w.services, owner: SilentOwner())
        XCTAssertTrue(first?.transport === w.services.links.transport(serial: serial, peripheralId: Self.i1), "over I1's link")
        XCTAssertTrue(first?.drain === w.services.engine(serial: serial), "the background's engine")
        XCTAssertEqual(first?.reusable(), true)

        // RA4's connect failed: `scan` (PairingAdoptTests case B).
        try w.services.state.update { $0.wizard?.scan = true }
        XCTAssertEqual(first?.reusable(), false, "a flow on the entry's identifier once scan is set")
        let cancels = w.driver.cancels
        w.services.links.arm(serial: serial, peripheralId: Self.i1, afterMs: 0)   // the background's pending connect
        XCTAssertEqual(w.services.links.pending, [serial])
        first = nil   // Start replaces the model's flow
        let second = AppScreens.flow(serial: serial, services: w.services, owner: SilentOwner())
        XCTAssertEqual(w.services.links.pending, [], "releaseRing cancelled it")
        // The cancelled connect frees the central (`finish`, with the driver's cancel) before the scan claims it.
        await waitUntil("the cancelled connect to let go") { w.driver.cancels > cancels }
        let routed = try XCTUnwrap(second.transport as? RoutedTransport, "a scan")
        XCTAssertTrue(second.drain?.deps.transport === routed, "an engine of the flow's own")
        XCTAssertEqual(second.reusable(), false, "it reached nothing while scan is true")

        let starts = w.driver.starts.count
        let connect = Task { try await routed.connect() }
        await waitUntil("the scan starts") { w.driver.starts.count > starts }
        XCTAssertNil(w.driver.starts.last?.peripheralId, "a scan")
        w.driver.emit(.ready(peripheralId: Self.i1))
        try await connect.value
        XCTAssertEqual(second.peripheralId(), Self.i1, "the scan adopted I1")
        XCTAssertTrue(w.services.links.transport(serial: serial, peripheralId: Self.i1).base === routed.scanning,
                      "one transport for the ring")
        try w.services.state.update { $0.wizard?.peripheralId = Self.i1 }   // RA5
        XCTAssertEqual(second.reusable(), true, "a run that scanned, on the wizard's identifier")
        await routed.disconnect()
    }

    /// App test 2 (a kill after RA6's commit on I2, entry I1) and test 3's case on the wizard's identifier.
    func testAfterRA6sCommitOnI2TheFlowUsesI2WithItsOwnEngine() throws {
        let w = try world(wizard: adoptWizard(serial, peripheralId: Self.i2, scan: true, past: true))
        let made = AppScreens.flow(serial: serial, services: w.services, owner: SilentOwner())
        let i2 = w.services.links.transport(serial: serial, peripheralId: Self.i2)
        XCTAssertTrue(made.transport === i2, "over I2's link")
        XCTAssertTrue(made.drain?.deps.transport === i2, "RA8 drains on I2, with an engine of the flow's own")
        XCTAssertFalse(made.drain === w.services.engine(serial: serial), "not the background's (I1)")
        XCTAssertEqual(made.peripheralId(), Self.i2)
        XCTAssertTrue(made.reusable(), "after RA8 fails on the wizard's identifier")
    }
}

#if DEBUG   // UIServer is the debug build's scripted fake
/// Review 4 (§5.10's App tests through WizardModel): AppScreens' factory, the real links and central over a
/// FakeDriver, after launch's `retryPending` cached a flow (UI/AppScreens.swift's `launch`).
final class UIAdoptScreensTests: XCTestCase {
    let serial = "RINGB"
    static let i1 = BackgroundLinksTests.ringA
    static let i2 = BackgroundLinksTests.ringB

    /// The server's registered ring holding the key the phone holds; the phone's entry I1.
    private func world() throws -> UIAppScreensTests.World {
        let server = UIServer(clock: SystemClock())
        server.rings[serial] = RingInfo(serial: serial, state: "registered", cutoverUtcMs: UIAppScreensTests.start - 86_400_000,
                                        resumeCursorMs: 0, recordsTotal: 0, keyEscrowed: false, keyFingerprint: nil,
                                        keyVerified: true, confirmedCopies: 1)
        server.holdKey(Array(0 ..< 16), serial: serial)
        server.backupLastOkMs = UIAppScreensTests.start
        let w = try UIAppScreensTests.World(server: server)
        try w.addRing(serial, peripheralId: Self.i1)
        return w
    }

    /// Answers the run's questions (RA3's: Done) until `condition` holds; fails once after `patience` seconds.
    /// Before a run shows its first step, the only sleeper on the World's stepped clock is the gate's look
    /// (`PairingFlow.gateLookMs`, run's `showWhileWaiting`), which the clock is moved past.
    private func drive(_ w: UIAppScreensTests.World, _ what: String, file: StaticString = #filePath, line: UInt = #line,
                       until condition: @Sendable () -> Bool) async {
        let model = w.screens.wizard
        let deadline = Date() + patience
        var answered: Int?
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out waiting for \(what): \(model.page)", file: file, line: line) }
            let page = model.page
            if page.kind == .question, page.questionId != answered, let yes = page.button(.yes) {
                answered = page.questionId
                await model.perform(yes)
                continue
            }
            if page.step == nil || page.step == .syncWait || page.kind == .stopped, w.clock.sleeping > 0 {
                w.clock.set(w.clock.nowMs() + PairingFlow.gateLookMs)
            }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    /// App test 1: the take-over runs on the flow launch cached, by I1; RA3 calls `prepare()`. A failed connect
    /// sets `scan`, and the Retry's flow releases the ring and scans, and adopts what the scan reports.
    func testATakeOverOnTheLaunchsFlowConnectsByI1ThenScansOnRetry() async throws {
        let w = try world()
        await w.screens.launch().value   // caches the model's flow (I1)
        let model = w.screens.wizard
        await model.perform(try XCTUnwrap(model.page.button(.takeOver)), text: serial)
        XCTAssertEqual(model.page.text, WizardModel.confirmTakeOverText)
        let first = Task { await model.perform(try! XCTUnwrap(model.page.button(.confirmTakeOver))) }
        await drive(w, "RA4 connects") { w.driver.starts.count == 1 }
        XCTAssertEqual(w.driver.starts.last?.peripheralId, Self.i1, "by the entry's identifier")
        XCTAssertEqual(w.driver.prepares, 1, "RA3's page called prepare()")
        w.driver.emit(.failed(.linkLost))
        await first.value
        XCTAssertEqual(model.page.step, .ra4)
        XCTAssertEqual(model.page.text, PairingFlow.takeOverIdentifierText + " " + PairingFlow.noForgetText)
        XCTAssertEqual(try w.services.state.read().wizard?.scan, true)

        w.services.links.arm(serial: serial, peripheralId: Self.i1, afterMs: 0)   // a background connect, pending
        await waitUntil("the arm's connect starts") { w.driver.starts.count == 2 }   // arm's connect runs in its Task
        let retry = Task { await model.perform(try! XCTUnwrap(model.page.button(.retry))) }
        await drive(w, "RA4 scans") { w.driver.starts.count == 3 }
        XCTAssertEqual(w.driver.starts.last?.peripheralId ?? "scan", "scan", "the Retry's flow scans")
        XCTAssertEqual(w.services.links.pending, [], "releaseRing cancelled the pending connect")
        w.driver.emit(.ready(peripheralId: Self.i1))
        await waitUntil("RA4's firmware read") { w.driver.writes.count >= 1 }
        w.driver.emit(.wrote(nil))
        w.driver.emit(.value([0x09, 0x12, 2, 0, 0, 3, 4, 3, 1, 0, 1, 1, 2, 3, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66]))
        await waitUntil("RA4's serial read") { w.driver.writes.count >= 2 }
        w.driver.emit(.wrote(nil))
        let other = [UInt8(0)] + Array("RINGOTHER".utf8)
        w.driver.emit(.value([0x19, UInt8(other.count)] + other))
        await retry.value
        XCTAssertEqual(model.page.text, PairingFlow.takeOverNotYourRingText + " " + PairingFlow.noForgetText,
                       "the scan adopted I1 and read it")
    }

    /// App test 2: a kill after RA6's commit on I2 (entry I1). Continue on the flow launch cached connects RA8's
    /// session by I2, with an engine of the flow's own; until RA9 the entry keeps I1.
    func testAfterRA6sCommitOnI2RA8ConnectsByI2() async throws {
        let w = try world()
        try w.services.state.update { $0.wizard = adoptWizard(serial, peripheralId: Self.i2, scan: true, past: true) }
        await w.screens.launch().value
        let model = w.screens.wizard
        let run = Task { [serial] in await model.start(serial: serial) }   // Continue
        await drive(w, "RA8 connects") { w.driver.starts.count == 1 }
        XCTAssertEqual(w.driver.starts.last?.peripheralId, Self.i2)
        w.driver.emit(.failed(.linkLost))
        await run.value
        XCTAssertEqual(model.page.step, .ra8)
        XCTAssertEqual(try w.services.state.read().rings[serial]?.peripheralId, Self.i1, "RA9 not reached")
        XCTAssertEqual(try w.services.state.read().wizard?.peripheralId, Self.i2)
    }
}
#endif
