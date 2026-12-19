// The status screen (design v3 G5 (1), a1 G2-1, a1 I1-1's WP6c entry, C3-G1 with X G-1, amendment 28
// minor 9): each warning of the list shows when its state field is set, and only then; its button calls the
// matching clear function.

import Foundation
import XCTest
import RingCore
@testable import OuraRing

final class UIStatusTests: XCTestCase {
    static let now: UInt64 = 1_800_000_000_000
    static let hour: UInt64 = 3_600_000
    let serial = "RING0001"

    func ring(_ change: (inout RingState) -> Void = { _ in }) -> RingState {
        var r = RingState(peripheralId: "4b1d8a5e-0c3f-4e7a-9b21-6d5f0e2c7a19", hardwareId: nil, firmware: nil,
                          bootloader: nil, api: nil, cursorMs: 0, marker: nil, fetchBackMs: 0, ffAtTop: false,
                          clockRecordKnown: true, ownClockMissed: false, replaying: false, unreachableSuspected: false,
                          lastEvidenceMs: Self.now - Self.hour, lastNewDataMs: Self.now - Self.hour,
                          lastDrainMs: Self.now - Self.hour, nextAttemptMs: 0, retryStep: 0, damagedStreak: 0,
                          authFailStreak: 0, registrationPending: false, verificationPending: false, cleanBeforeMs: 1)
        change(&r)
        return r
    }

    func state(_ change: (inout AppState) -> Void = { _ in }) -> AppState {
        var s = AppState(v: 1, rings: [serial: ring()], outbox: [], tzLog: [], lastTz: nil, rejectionsInARow: 0,
                         syncLatch: nil, uploadPause: nil, drainPause: nil, wizard: nil)
        change(&s)
        return s
    }

    func entry(_ serial: String) -> OutboxEntry {
        OutboxEntry(batchId: "0b6f1d2e-9c3a-4e57-8a1b-2c3d4e5f6a7b", serial: serial,
                    file: "0b6f1d2e-9c3a-4e57-8a1b-2c3d4e5f6a7b.orb", attempts: 0, nextTryMs: 0,
                    fetchedAtMs: Self.now - Self.hour, ownClockRecords: 0, tzAtMs: [])
    }

    func info(copies: Int = 2) -> RingInfo {
        RingInfo(serial: serial, state: "active", cutoverUtcMs: nil, resumeCursorMs: 0, recordsTotal: 10,
                 keyEscrowed: true, keyFingerprint: "ab12cd34", keyVerified: true, confirmedCopies: copies)
    }

    func live(backup: UInt64? = UIStatusTests.now - UIStatusTests.hour, role: String = "live", copies: Int = 2) -> ServerReport {
        .status(ServerStatus(role: role, serverTimeMs: Self.now, rings: [info(copies: copies)], backupLastOkMs: backup))
    }

    func lines(_ s: AppState, rejected: Int = 0, server: ServerReport? = nil, extras: StatusExtras = StatusExtras()) -> [StatusLine] {
        StatusLines.lines(state: s, rejected: rejected, server: server, extras: extras, nowMs: Self.now, time: { "t\($0)" })
    }

    func warnings(_ s: AppState, rejected: Int = 0, server: ServerReport? = nil, extras: StatusExtras = StatusExtras()) -> [StatusLine] {
        lines(s, rejected: rejected, server: server, extras: extras).filter { $0.kind == .warning }
    }

    /// The warning `s` adds to a quiet screen, with its button.
    func added(_ s: AppState, rejected: Int = 0, server: ServerReport? = nil, extras: StatusExtras = StatusExtras(),
               file: StaticString = #filePath, line: UInt = #line) -> StatusLine? {
        let w = warnings(s, rejected: rejected, server: server, extras: extras)
        XCTAssertEqual(w.count, 1, "\(w)", file: file, line: line)
        return w.first
    }

    func testAQuietStateShowsNoWarning() {
        XCTAssertEqual(warnings(state(), server: live()), [])
        let all = lines(state(), server: live()).map(\.text)
        XCTAssertEqual(all, ["Ring RING0001", "Last sync: t\(Self.now - Self.hour).",
                             "Newest ring data: t\(Self.now - Self.hour).", "Batches waiting: 0.",
                             "The ring syncs about every 3 hours while it is near this phone.", "Server: reachable.",
                             "Your server's last backup is under 48 hours old."])
    }

    /// The Ring tab's grouping: the ring's and the server's lines in their cards, every warning under "Needs
    /// attention", the waiting batches, the newest data and the background counters under "Details".
    func testTheLinesAreGroupedByTopic() {
        let counters = BackgroundCoordinator.DebugCounters(pendingConnects: 0, connectedPeripherals: 0, sessionsInFlight: 0, armed: 1, connections: 1,
                                                           failedConnects: 0, sessionsOk: 1, sessionsSkipped: 0, sessionsFailed: 0)
        let quiet = StatusGroups(lines(state(), server: live(), extras: StatusExtras(counters: counters)))
        XCTAssertEqual(quiet.ring.map(\.text), ["Ring RING0001", "Last sync: t\(Self.now - Self.hour).",
                                                "The ring syncs about every 3 hours while it is near this phone."])
        XCTAssertEqual(quiet.ring.last?.action, .syncNow)
        XCTAssertEqual(quiet.server.map(\.text), ["Server: reachable.", "Your server's last backup is under 48 hours old."])
        XCTAssertEqual(quiet.attention, [])
        XCTAssertEqual(quiet.details.map(\.topic), [.debug, .upload, .debug], "newest data, batches waiting, the counters")
        XCTAssertTrue(quiet.details.allSatisfy { $0.kind == .info }, "warnings are under Needs attention only")
        XCTAssertTrue(quiet.details.last?.text.hasPrefix("Background since launch: 1 connects armed") == true)
        XCTAssertFalse(quiet.showsSetup)

        let busy = StatusGroups(lines(state { $0.uploadPause = Pause(reason: "rejected", atMs: Self.now) }, rejected: 1,
                                      server: live(backup: nil), extras: StatusExtras(certificateProblem: true)))
        XCTAssertEqual(busy.attention.map(\.topic), [.upload, .upload, .server, .server])
        XCTAssertEqual(busy.attention.map(\.action), [.tryAgainUploads, .retryRejected, nil, nil])
        XCTAssertEqual(busy.server.map(\.text), ["Server: reachable."], "the backup warning is not in the card")

        // No ring on this phone: the card offers the wizard, whatever the warnings.
        let none = StatusGroups(lines(state { $0.rings = [:] }, server: ServerReport.none))
        XCTAssertTrue(none.showsSetup)
        XCTAssertEqual(none.attention.map(\.topic), [.server])
        XCTAssertEqual(none.details, [])
        // Its warnings stay out of Details too.
        XCTAssertFalse(StatusGroups(lines(state { $0.rings = [:] }, rejected: 1)).details.contains { $0.kind == .warning })
    }

    /// An unreadable state says nothing of a ring: no "Set up ring", only the warning.
    func testAnUnreadableStateOffersNoSetup() throws {
        let (m, _, files, _, root) = try model()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try files.writeDurably(files.root + "/state.json", Array("not json".utf8))   // a damaged state file
        let groups = StatusGroups(m.lines)
        XCTAssertEqual(groups.attention.map(\.text), ["The app's state cannot be read now. Unlock the phone and try again."])
        XCTAssertEqual(groups.ring, [])
        XCTAssertFalse(groups.showsSetup)
    }

    /// PKG-7 (section 5's two lines): a restart seen, with its time, and an entry with no clean time.
    func testTheRestartAndNoCleanTimeLines() {
        var s = state()
        s.rings[serial]?.restartSeenMs = Self.now - 5
        XCTAssertEqual(added(s, server: live()), StatusLine(.warning, "The ring restarted, or its clock jumped, on t\(Self.now - 5). Some records may not have been read since. If this phone's clock was changed, set it right first (Settings, General, Date & Time, Set Automatically)."))
        let none = StatusLine(.info, "This phone has no reset time for the ring; a controlled reset is unavailable until it gets one from your server.")
        XCTAssertFalse(lines(s).contains(none))
        s.rings[serial]?.restartSeenMs = nil
        s.rings[serial]?.cleanBeforeMs = nil
        XCTAssertTrue(lines(s).contains(none))
        XCTAssertEqual(warnings(s, server: live()), [])
    }

    /// PKG-7a (#00ad2ed0): a restart marked shows one line; with no counter going back it carries the one button, "Read
    /// the ring again from the start", which asks first. The same line without a button with the counter gone back
    /// (E2 re-reads by itself) and while an ask waits (with a line that says so); no line with no restart (a frozen
    /// reference included).
    func testTheReadAgainLineAndItsOffer() throws {
        let seen = Self.now - 5
        let notRead = "The ring restarted, or its clock jumped, on t\(seen). Some records may not have been read since. If this phone's clock was changed, set it right first (Settings, General, Date & Time, Set Automatically)."
        var s = state()
        s.rings[serial]?.restartSeenMs = seen
        s.rings[serial]?.restart = RestartNote(oldTopMs: 9, crossoverDone: true, counterBack: false)
        XCTAssertEqual(warnings(s), [StatusLine(.warning, notRead, .readAgain(serial))], "one line, one button")
        XCTAssertEqual(StatusAction.readAgain(serial).title, "Read the ring again from the start")
        XCTAssertEqual(StatusAction.readAgain(serial).confirmation, "This reads every record on the ring again, from the start. It takes longer than a normal sync. Nothing is lost: your server discards the records it already has. A sync running now finishes first; the next one reads from the start.")
        XCTAssertNil(StatusAction.syncNow.confirmation)
        var asked = s
        asked.rings[serial]?.readAgainAskedMs = Self.now
        XCTAssertEqual(warnings(asked), [StatusLine(.warning, notRead)])
        XCTAssertTrue(lines(asked).contains(StatusLine(.info, "The ring will be read again from the start at the next sync.")))
        XCTAssertFalse(lines(s).contains { $0.text.hasPrefix("The ring will be read again") })
        var back = s
        back.rings[serial]?.restart?.counterBack = true
        XCTAssertEqual(warnings(back), [StatusLine(.warning, notRead)], "counter back: the same one line, no button")
        // N1 (#0a8eaab2): no button while any re-read runs; while an owner's re-read since the mark runs, a line says so.
        // #07f51326 (F1): once it is done and the mark stays (its re-anchor refused), the restart line, then when it was
        // read again, with the button; never "nothing more is needed". A re-read before the mark (an older one) says nothing.
        var running = s
        running.rings[serial]?.replaying = true
        XCTAssertEqual(warnings(running), [StatusLine(.warning, notRead)], "E2's re-read running: no button")
        XCTAssertFalse(lines(running).contains { $0.text.hasPrefix("The ring is being read") }, "not the owner's")
        running.rings[serial]?.readAgainStartedMs = seen + 2
        XCTAssertEqual(warnings(running), [StatusLine(.warning, notRead)])
        XCTAssertTrue(lines(running).contains(StatusLine(.info, "The ring is being read again from the start; this can take a few syncs.")))
        var done = running
        done.rings[serial]?.replaying = false
        let restartAt = try XCTUnwrap(lines(done).firstIndex(of: StatusLine(.warning, notRead)), "the restart line, no button")
        XCTAssertEqual(lines(done)[restartAt + 1], StatusLine(.info, "It was read again from the start on t\(seen + 2). If the ring restarted again after that, read it again.", .readAgain(serial)), "then when, then the button")
        XCTAssertEqual(lines(done).filter { $0.action == .readAgain(serial) }.count, 1, "one button")
        XCTAssertFalse(lines(done).contains { $0.text.contains("nothing more is needed") || $0.text.hasPrefix("The ring is being read") })
        var healed = done   // review 4942d64f, N1: E2 rewrote the note (counter back) after the re-read: no button, no advice
        healed.rings[serial]?.restart?.counterBack = true
        XCTAssertEqual(lines(healed)[restartAt + 1], StatusLine(.info, "It was read again from the start on t\(seen + 2)."))
        XCTAssertFalse(lines(healed).contains { $0.action == .readAgain(serial) || $0.text.contains("read it again") })
        var cleared = done   // #1ce7ae71: a new restart event under the same mark cleared the start time: the plain line
        cleared.rings[serial]?.readAgainStartedMs = nil
        XCTAssertEqual(warnings(cleared), [StatusLine(.warning, notRead, .readAgain(serial))])
        XCTAssertFalse(lines(cleared).contains { $0.text.hasPrefix("It was read again") })
        done.rings[serial]?.restartSeenMs = seen + 3
        XCTAssertEqual(warnings(done), [StatusLine(.warning, "The ring restarted, or its clock jumped, on t\(seen + 3). Some records may not have been read since. If this phone's clock was changed, set it right first (Settings, General, Date & Time, Set Automatically).", .readAgain(serial))], "a mark after the re-read: the plain line")
        XCTAssertFalse(lines(done).contains { $0.text.hasPrefix("It was read again") })
        var frozen = state()
        frozen.rings[serial]?.frozenSinceMs = seen
        frozen.rings[serial]?.restart = RestartNote(oldTopMs: 9, crossoverDone: true, counterBack: false)
        XCTAssertFalse(lines(frozen).contains { $0.text.contains("Some records") || $0.action == .readAgain(serial) }, "frozen")
    }

    /// The tap (after the owner confirmed) goes through `StatusModel.readAgain` (UIAdoptStatusTests has its re-anchor
    /// cases). Where it is not offered (the counter went back) the action does nothing: no ask, no server call, no wake.
    /// `perform` with a button not on the screen does nothing either.
    func testTheReadAgainTapIsRefusedWhereNotOffered() async throws {
        let (m, store, _, syncs, root) = try model()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try store.update {
            $0.rings[serial] = ring {
                $0.restartSeenMs = Self.now - 5
                $0.restart = RestartNote(oldTopMs: 9, crossoverDone: true, counterBack: true)
            }
        }
        let before = try store.read()
        m.perform(.readAgain(serial))
        await m.readAgain(serial: serial)
        XCTAssertEqual(try store.read(), before)
        XCTAssertEqual(syncs.value, 0)
    }

    // MARK: - M4: the uploader, the credentials, the server's answer

    /// v3:147: five TLS failures or closed connections in a row (`Uploader.certificateProblem`).
    func testTheCertificateProblemShows() {
        XCTAssertEqual(added(state(), extras: StatusExtras(certificateProblem: true))?.text, StatusLines.certificateProblemText)
        XCTAssertTrue(StatusLines.certificateProblemText.hasPrefix("Certificate problem:"))
        // app-sync-3: the server's own certificate is named too, with its renewal.
        XCTAssertTrue(StatusLines.certificateProblemText.contains("Your server's own certificate may have expired (renew it on the server with `oura-access.sh init` with your server's DNS name and port, as at set-up, and `sudo oura-access.sh install`)"))
    }

    /// app-sync-3: the server certificate's expiry warns from 30 days before it, and once it has, with the
    /// renewal on the server (no new bundle).
    func testTheServerCertificateExpiryWarnsFrom30DaysBefore() {
        let day = 24 * Self.hour
        func expiry(_ notAfter: UInt64?) -> [String] {
            warnings(state(), extras: StatusExtras(serverCertificateNotAfterMs: notAfter)).map(\.text)
        }
        let renew = "Renew it on the server with `oura-access.sh init` with your server's DNS name and port, as at set-up, and `sudo oura-access.sh install`; the phone needs no new bundle."
        XCTAssertEqual(expiry(Self.now + 30 * day + 1), [])
        XCTAssertEqual(expiry(Self.now + 30 * day), ["Your server's certificate expires on t\(Self.now + 30 * day). " + renew])
        XCTAssertEqual(expiry(Self.now), ["Your server's certificate expired on t\(Self.now): uploads fail until it is renewed. " + renew])
        XCTAssertEqual(expiry(nil), [], "not known yet")
    }

    /// The server certificate's expiry is read from the leaf of a trust that passed; other bytes change nothing.
    func testTheServerCertificateExpiryIsRecordedFromTheLeaf() throws {
        let der = BundleParts().caDER
        let notAfter = try XCTUnwrap(CertificateValidity.notAfterMs(certificateDER: der))
        let expiry = ServerCertificateExpiry()
        XCTAssertNil(expiry.notAfterMs)
        expiry.record(leafDER: der)
        XCTAssertEqual(expiry.notAfterMs, notAfter)
        expiry.record(leafDER: [0x30, 0x00])
        XCTAssertEqual(expiry.notAfterMs, notAfter, "not a certificate: kept")
    }

    /// v3:145: the 507 `disk_low` that stopped the last upload pass shows as "server disk is low"; another
    /// back-off or wait shows with its answer; one the ring service never gives (a 200 that is not the receipt,
    /// a redirect, a 404) as a set-up problem; a pause's answer only on the pause's own line.
    func testTheStopAnswerShows() {
        func stop(_ status: Int, _ code: String?) -> String? {
            added(state(), extras: StatusExtras(lastStop: ServerAnswer(status: status, code: code)))?.text
        }
        XCTAssertEqual(stop(507, "disk_low"), "Your server's disk is low (507 disk_low). Ring data is kept on this phone; uploads are retried.")
        XCTAssertEqual(stop(503, "busy"), "Your server is not taking uploads now (503 busy). Ring data is kept on this phone; uploads are retried.")
        XCTAssertEqual(stop(502, nil), "Your server is not taking uploads now (502). Ring data is kept on this phone; uploads are retried.")
        let setUp = "is not one the ring service gives: check the server's address, and that its nginx site passes the ring's requests to the app. Ring data is kept on this phone."
        XCTAssertEqual(stop(302, nil), "Your server's answer to an upload (302) " + setUp)
        XCTAssertEqual(stop(404, nil), "Your server's answer to an upload (404) " + setUp)
        XCTAssertEqual(stop(404, "not_found"), "Your server's answer to an upload (404 not_found) " + setUp)
        XCTAssertEqual(stop(200, nil), "Your server's answer to an upload (200) " + setUp)
        XCTAssertEqual(warnings(state(), extras: StatusExtras(lastStop: ServerAnswer(status: 401, code: "bad_token"))), [])
        XCTAssertEqual(warnings(state(), extras: StatusExtras(lastStop: ServerAnswer(status: 403, code: "ring_not_registered"))), [])
    }

    /// v3:354: the warning from 30 days before the client certificate expires, and once it has.
    func testTheCertificateExpiryWarnsFrom30DaysBefore() {
        let day = 24 * Self.hour
        func expiry(_ notAfter: UInt64) -> String? {
            warnings(state(), extras: StatusExtras(certificateNotAfterMs: notAfter)).first?.text
        }
        XCTAssertNil(expiry(Self.now + 30 * day + 1))
        XCTAssertEqual(expiry(Self.now + 30 * day), "This phone's certificate for your server expires on t\(Self.now + 30 * day). Import a new pairing bundle before then.")
        XCTAssertEqual(expiry(Self.now), "This phone's certificate for your server expired on t\(Self.now). Import a new pairing bundle.")
        XCTAssertEqual(warnings(state(), extras: StatusExtras(certificateNotAfterMs: nil)), [], "no expiry known")
    }

    /// critic-signing-identity-keychain-4: the drain latches when the ring's key is absent (DrainEngine's
    /// reason, word for word); the screen states it, says how to recover (the key first, then the clear) and
    /// offers to clear it, and offers no "Sync now". Another latch's reason gets no such advice.
    func testAnAbsentRingKeyShowsAsTheLatch() {
        let s = state { $0.syncLatch = Pause(reason: "this ring's key is not on this phone", atMs: Self.now) }
        XCTAssertEqual(added(s), StatusLine(.warning, "Ring sync is stopped: this ring's key is not on this phone. To put the key back: open Ring setup (the menu at the top right), type this ring's serial and tap Start, then type the key from your written copy; it must be the one your server holds. Nothing is sent to the ring. Then clear the stop here. Cleared without the key, sync stops again at the next connect.", .clearLatch(s.syncLatch!)))
        XCTAssertFalse(lines(s).contains { $0.action == .syncNow })
        let other = state { $0.syncLatch = Pause(reason: "the ring refused this phone's key", atMs: Self.now) }
        XCTAssertEqual(added(other), StatusLine(.warning, "Ring sync is stopped: the ring refused this phone's key.", .clearLatch(other.syncLatch!)))
    }

    /// v3:1338: the ring's battery from its last `0c 00` reply, when one was read.
    func testTheRingBatteryShows() {
        let read = state {
            $0.rings[serial]!.batteryPercent = 64
            $0.rings[serial]!.batteryAtMs = Self.now - 2 * Self.hour
        }
        XCTAssertEqual(lines(read).map(\.text)[2], "Ring battery: 64% (t\(Self.now - 2 * Self.hour)).")
        XCTAssertEqual(warnings(read), [])
        XCTAssertFalse(lines(state()).contains { $0.text.hasPrefix("Ring battery") }, "none read yet")
    }

    /// The server's `GET status` failures say what they were; m-D6's unknown key copies show as unknown.
    func testTheServersFailuresAndUnknownKeyCopiesShow() {
        let cert = "Your server's status could not be read (tls): the secure connection failed, or your server closed it without an answer. Your server may refuse this phone's certificate (revoked, expired, or not installed with `sudo oura-access.sh install`)."
        XCTAssertEqual(added(state(), server: .noAnswer(.tls))?.text, cert)
        XCTAssertEqual(added(state(), server: .noAnswer(.refusedByThisApp))?.text, cert.replacingOccurrences(of: "(tls)", with: "(tls, refused by this app)"))
        XCTAssertEqual(added(state(), server: .noAnswer(.closedWithoutResponse))?.text, cert.replacingOccurrences(of: "(tls)", with: "(closedWithoutResponse)"))
        XCTAssertEqual(added(state(), server: .noAnswer(.timeout))?.text, "Your server's status could not be read (timeout).")
        XCTAssertEqual(added(state(), server: .noAnswer(.from(NSError(domain: NSURLErrorDomain, code: -1004, userInfo: ["_kCFStreamErrorCodeKey": 61]))))?.text,
                       "Your server's status could not be read (network, error -1004, stream 61).")
        XCTAssertEqual(added(state(), server: .noAnswer(.cancelled))?.text, "Your server's status could not be read (cancelled).")
        XCTAssertEqual(added(state(), server: .refused(ServerError(status: 302, code: nil, retryAfter: nil)))?.text,
                       "Your server's answer to a status request (302) is not one the ring service gives: check the server's address, and that its nginx site passes the ring's requests to the app.")
        XCTAssertEqual(added(state(), server: .refused(ServerError(status: 200, code: "bad_response", retryAfter: nil)))?.text,
                       "Your server's answer to a status request (200 bad_response) is not one the ring service gives: check the server's address, and that its nginx site passes the ring's requests to the app.")
        XCTAssertEqual(added(state(), server: .refused(ServerError(status: 401, code: "bad_token", retryAfter: nil)))?.text,
                       "Your server refused the status request (401 bad_token).")
        var unknown = info(copies: 0)
        unknown.keyEscrowed = nil
        unknown.keyVerified = nil
        unknown.keyFingerprint = nil
        let report = ServerReport.status(ServerStatus(role: "live", serverTimeMs: Self.now, rings: [unknown], backupLastOkMs: Self.now))
        XCTAssertEqual(added(state(), server: report)?.text,
                       "Ring RING0001: the copies of its key are unknown: your server cannot read its ring-key file (ring_keys.json in its data folder).")
    }

    func testTheSyncLatchShowsItsReasonAndClearTheStop() {
        let s = state { $0.syncLatch = Pause(reason: "authentication failed twice without a result", atMs: Self.now) }
        XCTAssertEqual(added(s), StatusLine(.warning, "Ring sync is stopped: authentication failed twice without a result.",
                                            .clearLatch(s.syncLatch!)))
        XCTAssertEqual(StatusAction.clearLatch(s.syncLatch!).title, "Clear the stop")
    }

    func testTheDrainPauseOffersResumeOnlyWhenDamaged() {
        let damaged = state { $0.drainPause = Pause(reason: "damaged", atMs: Self.now) }
        XCTAssertEqual(added(damaged), StatusLine(.warning, "Ring sync is paused: the ring sent data this app cannot read.", .resumeSync))
        XCTAssertEqual(StatusAction.resumeSync.title, "Resume")
        let full = state { $0.drainPause = Pause(reason: "outbox_full", atMs: Self.now) }
        XCTAssertEqual(added(full), StatusLine(.warning, "Ring sync is paused: this phone holds 256 MiB of ring data that has not reached your server."))
    }

    func testTheUploadPauseOffersTryAgain() {
        let s = state { $0.uploadPause = Pause(reason: "rejected", atMs: Self.now) }
        XCTAssertEqual(added(s), StatusLine(.warning, "Uploads to your server are paused (rejected). Ring data is kept on this phone.", .tryAgainUploads, topic: .upload))
        XCTAssertEqual(StatusAction.tryAgainUploads.title, "Try again")
    }

    /// app-sync-2: A3's 401 row and 403 `scope` pause the uploads with their code; the line says to reconnect
    /// with a new pairing bundle, not only "paused", and opens Server; a second line keeps "Try again" for a refusal
    /// fixed on the server. Another pause keeps the plain line.
    func testRefusedCredentialsShowTheNewBundleText() {
        func pauseLines(_ status: Int, _ code: String?) -> [StatusLine] {
            let reason: String
            switch uploadAction(status: status, code: code, retryAfter: nil) {
            case .stopAuth(let c), .pauseUploads(let c): reason = c
            default: XCTFail("\(status) \(code ?? "")"); return []
            }
            return warnings(state { $0.uploadPause = Pause(reason: reason, atMs: Self.now) })
        }
        func pauseLine(_ status: Int, _ code: String?) -> StatusLine? {
            let reason: String
            switch uploadAction(status: status, code: code, retryAfter: nil) {
            case .stopAuth(let c), .pauseUploads(let c): reason = c
            default: XCTFail("\(status) \(code ?? "")"); return nil
            }
            return added(state { $0.uploadPause = Pause(reason: reason, atMs: Self.now) })
        }
        for (status, code, shown) in [(401, "bad_token", "bad_token"), (401, "no_credentials", "no_credentials"),
                                      (401, nil, "401"), (401, "not_a_code", "unknown code"),
                                      (403, "scope", "scope")] {
            XCTAssertEqual(pauseLines(status, code), [
                StatusLine(.warning, "Your server refused this phone's credentials (\(shown)), so uploads are stopped. Reconnect to your server: on the server run `oura-access.sh add-app` with a new name and `sudo oura-access.sh install`, then import the new pairing bundle on the Server screen. Ring data is kept on this phone.", .openServer, topic: .upload),
                StatusLine(.warning, "If the refusal was a mistake on your server and you have fixed it there, try the uploads again.", .tryAgainUploads, topic: .upload),
            ], "\(status) \(code ?? "")")
            XCTAssertEqual(StatusGroups(pauseLines(status, code)).attention.map(\.action), [.openServer, .tryAgainUploads], "both under Needs attention")
        }
        XCTAssertEqual(pauseLine(403, "ring_not_authorised")?.text, "Uploads to your server are paused (ring_not_authorised). Ring data is kept on this phone.")
        XCTAssertEqual(pauseLine(403, "ring_not_authorised")?.action, .tryAgainUploads, "a pause a retry may clear")
        XCTAssertEqual(StatusAction.openServer.title, "Open Server")
    }

    /// "Open Server" is the view's: the model's tap changes nothing, wakes nothing, and the pause stays until a new
    /// bundle's import clears it.
    func testOpenServerChangesNothing() throws {
        let (m, store, _, syncs, root) = try model()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try store.update { $0.rings[serial] = ring(); $0.uploadPause = Pause(reason: "bad_token", atMs: Self.now) }
        XCTAssertTrue(m.lines.contains { $0.action == .openServer })
        m.perform(.openServer)
        XCTAssertEqual(try store.read().uploadPause, Pause(reason: "bad_token", atMs: Self.now))
        XCTAssertEqual(syncs.value, 0)
        // Its "Try again", for a refusal fixed on the server, clears the pause and wakes the uploads.
        m.perform(.tryAgainUploads)
        XCTAssertNil(try store.read().uploadPause)
        XCTAssertEqual(syncs.value, 1)
    }

    func testRejectedBatchesOfferRetryRejected() {
        XCTAssertEqual(added(state(), rejected: 2), StatusLine(.warning, "Rejected batches: 2.", .retryRejected, topic: .upload))
        XCTAssertEqual(StatusAction.retryRejected.title, "Retry rejected")
    }

    func testOldOrMissingRingDataWarns() {
        let old = state { $0.rings[serial]!.lastNewDataMs = Self.now - 36 * Self.hour - 1 }
        XCTAssertEqual(added(old)?.text, "No new ring data since t\(Self.now - 36 * Self.hour - 1).")
        let edge = state { $0.rings[serial]!.lastNewDataMs = Self.now - 36 * Self.hour }
        XCTAssertEqual(warnings(edge), [])
        let none = state { $0.rings[serial]!.lastNewDataMs = 0 }
        XCTAssertEqual(added(none)?.text, "No ring data yet.")
    }

    /// X G-1: the unreachable warning shows while no batch of the ring waits, or once the evidence is 24 hours old.
    func testTheUnreachableWarningFollowsXG1() {
        let text = "The ring may hold data this app cannot read."
        let alone = state { $0.rings[serial]!.unreachableSuspected = true }
        XCTAssertEqual(added(alone)?.text, text)
        let waiting = state {
            $0.rings[serial]!.unreachableSuspected = true
            $0.outbox = [entry(serial)]
        }
        XCTAssertEqual(warnings(waiting), [], "a batch of the ring waits and the evidence is fresh")
        let otherRing = state {
            $0.rings[serial]!.unreachableSuspected = true
            $0.outbox = [entry("RING0002")]
        }
        XCTAssertEqual(added(otherRing)?.text, text, "another ring's batch does not count")
        let stale = state {
            $0.rings[serial]!.unreachableSuspected = true
            $0.rings[serial]!.lastEvidenceMs = Self.now - 24 * Self.hour
            $0.outbox = [entry(serial)]
        }
        XCTAssertEqual(added(stale)?.text, text)
        XCTAssertEqual(warnings(state { $0.outbox = [entry(serial)] }), [], "the flag is not set")
    }

    func testRegistrationPendingShowsA1G12sText() {
        let s = state { $0.rings[serial]!.registrationPending = true }
        XCTAssertEqual(added(s)?.text, "Registration pending: the ring's data is being read and kept on this phone; the server will accept it once registration succeeds.")
    }

    /// Amendment 28 minor 9's line, word for word.
    func testVerificationPendingShowsA28Minor9sLine() {
        let s = state { $0.rings[serial]!.verificationPending = true }
        XCTAssertEqual(added(s)?.text, "Verification pending: the server has not yet confirmed that its key copy is this ring's key. If this stays while the server is reachable, the server may hold another key (409 `key_mismatch`): restore this ring's key from your written copy with `cli ring set-key --replace`.")
    }

    /// Review 7a11f2d5 Δ1: with both pending, the verification is not sent until the registration succeeds
    /// (audit 1 D-1), so only the registration line shows; once the registration succeeded, the verification
    /// line is back.
    func testBothPendingShowsOnlyTheRegistrationLine() {
        let s = state {
            $0.rings[serial]!.registrationPending = true
            $0.rings[serial]!.verificationPending = true
        }
        XCTAssertEqual(added(s)?.text, StatusLines.registrationPendingText)
        let registered = state { $0.rings[serial]!.verificationPending = true }
        XCTAssertEqual(added(registered)?.text, StatusLines.verificationPendingText)
    }

    func testAnUnfinishedPairingShowsTheReconnectTest() {
        func wizard(_ install: InstallState, reconnect: Bool) -> WizardState {
            WizardState(serial: "RING0002", part: "pair", keySha256: "00", escrowConfirmed: true, offlineCopyConfirmed: true,
                        ownerResetConfirmed: true, peripheralId: nil, hardwareId: nil, firmware: nil, bootloader: nil,
                        api: nil, promptSeen: true, probeClass: "unkeyed", bondProven: true, resetEvidence: nil,
                        installState: install, installAttempts: 1, installAckInferred: false, authOk: true,
                        verifiedReported: false, reconnectOk: reconnect, bundlingApproved: false)
        }
        XCTAssertEqual(added(state { $0.wizard = wizard(.acked, reconnect: false) })?.text, "Pairing unfinished: reconnect test.")
        XCTAssertEqual(warnings(state { $0.wizard = wizard(.acked, reconnect: true) }), [])
        XCTAssertEqual(warnings(state { $0.wizard = wizard(.sent, reconnect: false) }), [])
    }

    func testTheServersReportWarns() {
        XCTAssertEqual(added(state(), server: .unreachable)?.text, "Your server's status could not be read.")
        XCTAssertEqual(added(state(), server: ServerReport.none)?.text,
                       "No server is set up on this phone. Import a pairing bundle on the Server screen.")
        XCTAssertEqual(added(state(), server: live(role: "standby"))?.text,
                       "This server is not your live server (its role is standby).")
        XCTAssertEqual(added(state(), server: live(backup: nil))?.text, "Your server has no successful backup.")
        XCTAssertEqual(added(state(), server: live(backup: Self.now - 48 * Self.hour))?.text,
                       "Your server's last backup is more than 48 hours old.")
        XCTAssertEqual(warnings(state(), server: live(backup: Self.now - 48 * Self.hour + 1)), [])
        XCTAssertEqual(added(state(), server: live(copies: 1))?.text,
                       "Ring RING0001: fewer than two copies of its key are confirmed (the server's copy verified, your written copy).")
        XCTAssertEqual(warnings(state { $0.rings = [:] }, server: live(copies: 0)), [], "a ring this phone does not hold")
    }

    // MARK: - The buttons

    final class Syncs: @unchecked Sendable {
        let lock = NSLock()
        var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    func model() throws -> (StatusModel, StateStore, DarwinFileStore, Syncs, String) {
        let root = NSTemporaryDirectory() + "ouraring-status-" + UUID().uuidString.lowercased()
        let files = try DarwinFileStore(root: root + "/Ring")
        let store = StateStore(files: files, directory: files.root, notifier: SilentNotifier())
        let syncs = Syncs()
        let m = StatusModel(state: store, files: files, clock: SteppedClock(Self.now), log: RecordingLog(),
                            server: { .unreachable }, wake: { syncs.add() }, time: { "t\($0)" })
        return (m, store, files, syncs, root)
    }

    func testEachButtonCallsItsClearFunctionThenWakes() async throws {
        let (m, store, files, syncs, root) = try model()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try store.update { s in
            s.rings[serial] = ring { $0.authFailStreak = 2; $0.damagedStreak = 2 }
            s.syncLatch = Pause(reason: "authentication failed twice without a result", atMs: Self.now)
            s.uploadPause = Pause(reason: "rejected", atMs: Self.now)
            s.rejectionsInARow = 3
            s.drainPause = Pause(reason: "damaged", atMs: Self.now)
        }
        let clear = try XCTUnwrap(m.clearAction)
        m.perform(clear)
        XCTAssertNil(try store.read().syncLatch)
        XCTAssertEqual(try store.read().rings[serial]!.authFailStreak, 0)
        m.perform(.tryAgainUploads)
        XCTAssertNil(try store.read().uploadPause)
        XCTAssertEqual(try store.read().rejectionsInARow, 0)
        m.perform(.resumeSync)
        XCTAssertNil(try store.read().drainPause)
        XCTAssertEqual(try store.read().rings[serial]!.damagedStreak, 0)
        XCTAssertEqual(syncs.value, 3)

        // A stale tap: the line is gone, nothing happens.
        m.perform(clear)
        XCTAssertEqual(syncs.value, 3)

        // "Resume" is not offered for outbox_full, so its tap does nothing.
        try store.update { $0.drainPause = Pause(reason: "outbox_full", atMs: Self.now) }
        m.perform(.resumeSync)
        XCTAssertEqual(try store.read().drainPause?.reason, "outbox_full")
        XCTAssertEqual(syncs.value, 3)

        // Rejected batches are counted from Outbox/rejected/ and the tap moves them back.
        XCTAssertFalse(m.lines.contains { $0.action == .retryRejected })
        let body = try XCTUnwrap(files.read(store.directory + "/state.json"))   // any bytes: only counted here
        try files.writeDurably(store.rejectedDirectory + "/0b6f1d2e-9c3a-4e57-8a1b-2c3d4e5f6a7b.orb", body)
        try files.writeDurably(store.rejectedDirectory + "/notes.txt", body)
        XCTAssertTrue(m.lines.contains(StatusLine(.warning, "Rejected batches: 1.", .retryRejected, topic: .upload)))
        m.perform(.retryRejected)
        XCTAssertEqual(syncs.value, 4)
    }

    /// Review item 15, the status screen's version of the reviewer's schedule: its Clear is drawn for latch A;
    /// before each read its tap makes, A is cleared elsewhere and a background drain sets latch B. The tap
    /// clears only the latch its line showed, so B survives (and its line stays) whichever read that lands before.
    func testAClearDrawnForOneLatchLeavesALatchSetSinceAlone() throws {
        let shown = Pause(reason: "authentication failed twice without a result", atMs: Self.now)
        let later = Pause(reason: "Later independent drain stop", atMs: Self.now + 1)
        var n = 1
        while true {
            let root = NSTemporaryDirectory() + "uistatus-" + UUID().uuidString
            defer { try? FileManager.default.removeItem(atPath: root) }
            let darwin = try DarwinFileStore(root: root + "/Ring")
            let files = HookedFiles(base: darwin)
            let store = StateStore(files: files, directory: darwin.root, notifier: SilentNotifier())
            let syncs = Syncs()
            let m = StatusModel(state: store, files: files, clock: SteppedClock(Self.now), log: RecordingLog(),
                                server: { .unreachable }, wake: { syncs.add() }, time: { "t\($0)" })
            try store.update { s in
                s.rings[serial] = ring { $0.authFailStreak = 2 }
                s.syncLatch = shown
            }
            let clear = try XCTUnwrap(m.lines.first { $0.text == "Ring sync is stopped: \(shown.reason)." }?.action)
            let direct = StateStore(files: darwin, directory: darwin.root, notifier: SilentNotifier())
            let replaced = ResultFlag()
            files.beforeRead(n) {
                try! direct.clearLatch()
                try! direct.update { s in
                    s.syncLatch = later
                    s.rings[self.serial]!.authFailStreak = 3
                }
                replaced.set()
            }
            m.perform(clear)
            guard replaced.isSet else { break }   // past the last read the tap makes
            XCTAssertEqual(try store.read().syncLatch, later, "read \(n): the latch set since survives")
            XCTAssertEqual(try store.read().rings[serial]!.authFailStreak, 3, "read \(n)")
            XCTAssertEqual(syncs.value, 0, "read \(n): nothing cleared, nothing woken")
            XCTAssertTrue(m.lines.contains { $0.text == "Ring sync is stopped: \(later.reason)." }, "read \(n)")
            n += 1
        }
        XCTAssertGreaterThan(n, 1, "the tap reads the state")
    }

    // MARK: Sync now (m-D5)

    /// "Sync now" makes every ring's next attempt now and wakes the background, whose rule 3 arms it (G-5).
    /// It is not offered, and its tap does nothing, while the latch or a drain pause is set (G3), also when one
    /// was set after the line was drawn.
    func testSyncNowRefusesWhileLatchedAndOtherwiseMakesTheRingDue() throws {
        let (m, store, _, syncs, root) = try model()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let later = Self.now + 2 * Self.hour
        try store.update { $0.rings[serial] = ring { $0.nextAttemptMs = later } }
        XCTAssertFalse(Schedule.due(try store.read(), serial: serial, nowMs: Self.now))

        try store.update { $0.syncLatch = Pause(reason: "authentication failed twice without a result", atMs: Self.now) }
        XCTAssertFalse(m.lines.contains { $0.action == .syncNow }, "not offered while latched")
        m.perform(.syncNow)
        XCTAssertEqual(try store.read().rings[serial]!.nextAttemptMs, later, "refused while latched")
        XCTAssertEqual(syncs.value, 0)

        try store.clearLatch()
        try store.update { $0.drainPause = Pause(reason: "damaged", atMs: Self.now) }
        XCTAssertFalse(m.lines.contains { $0.action == .syncNow }, "nor while the drain is paused")
        m.perform(.syncNow)
        XCTAssertEqual(try store.read().rings[serial]!.nextAttemptMs, later)
        try store.clearDrainPause()
        XCTAssertTrue(m.lines.contains(StatusLine(.info, "The ring syncs about every 3 hours while it is near this phone.", .syncNow)))
        XCTAssertEqual(StatusAction.syncNow.title, "Sync now")
        m.perform(.syncNow)
        XCTAssertEqual(try store.read().rings[serial]!.nextAttemptMs, Self.now)
        XCTAssertTrue(Schedule.due(try store.read(), serial: serial, nowMs: Self.now))
        XCTAssertEqual(syncs.value, 1, "woken: the background re-arms and the uploader runs")
    }

    /// app-sync-1: a batch in the 6-hour upload back-off, behind a Retry-After hold on the server, is sent at
    /// "Sync now", through the real store and uploader; until then nothing is sent.
    func testSyncNowSendsABatchInBackoffAndUnderARetryAfterHold() async throws {
        let root = NSTemporaryDirectory() + "uistatus-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: root) }
        let files = try DarwinFileStore(root: root + "/Ring")
        let store = StateStore(files: files, directory: files.root, notifier: SilentNotifier())
        let clock = ManualClock(Self.now), transport = ScriptedTransport()
        let uploader = Uploader(outbox: StateOutbox(state: store, files: files),
                                server: ServerClient(address: testAddress, token: testToken, transport: transport),
                                clock: clock, log: RecordingLog())
        let m = StatusModel(state: store, files: files, clock: clock, log: RecordingLog(), server: { .unreachable },
                            wake: { _ = uploader.kick() }, clearHolds: { uploader.clearHolds() }, time: { "t\($0)" })
        let id = testBatchId(1)
        try store.update(sealing: [(id, sealedBatch(id))]) { s in
            s.rings[self.serial] = self.ring()
            s.outbox = [OutboxEntry(batchId: id, serial: self.serial, file: id + ".orb", attempts: 4, nextTryMs: 0,
                                    fetchedAtMs: Self.now - Self.hour, ownClockRecords: 0, tzAtMs: [])]
        }
        transport.then(errorBody(503, "busy", retryAfter: "3600"))
        _ = await uploader.uploadPass()
        XCTAssertNotNil(uploader.heldUntilMs, "the server is held for an hour")
        try store.update { $0.outbox[0].nextTryMs = Self.now + 6 * Self.hour }   // the fifth failure's back-off
        clock.advance(ms: 60_000)
        _ = await uploader.uploadPass()
        XCTAssertEqual(transport.requests.count, 1, "nothing is sent before Sync now")

        transport.then(stored(id))
        m.perform(.syncNow)
        await uploader.kick().value   // the pass Sync now started, or one after it
        XCTAssertEqual(transport.requests.count, 2, "Sync now sends it")
        XCTAssertEqual(try store.read().outbox, [])
        XCTAssertNil(uploader.heldUntilMs)
    }

    /// Drawn while clear, latched before any read the tap makes: refused, by the line check or in the tap's
    /// own update (G3), with no change and no wake.
    func testSyncNowRefusesALatchSetAfterTheLineWasDrawn() throws {
        let later = Self.now + 2 * Self.hour
        var n = 1
        while true {
            let root = NSTemporaryDirectory() + "uistatus-" + UUID().uuidString
            defer { try? FileManager.default.removeItem(atPath: root) }
            let darwin = try DarwinFileStore(root: root + "/Ring")
            let files = HookedFiles(base: darwin)
            let store = StateStore(files: files, directory: darwin.root, notifier: SilentNotifier())
            let syncs = Syncs()
            let m = StatusModel(state: store, files: files, clock: SteppedClock(Self.now), log: RecordingLog(),
                                server: { .unreachable }, wake: { syncs.add() }, time: { "t\($0)" })
            try store.update { $0.rings[self.serial] = self.ring { $0.nextAttemptMs = later } }
            XCTAssertTrue(m.lines.contains { $0.action == .syncNow })
            let direct = StateStore(files: darwin, directory: darwin.root, notifier: SilentNotifier())
            let latched = ResultFlag()
            files.beforeRead(n) {
                try! direct.update { $0.syncLatch = Pause(reason: "x", atMs: Self.now) }
                latched.set()
            }
            m.perform(.syncNow)
            guard latched.isSet else { break }   // past the last read the tap makes
            XCTAssertEqual(try store.read().rings[serial]!.nextAttemptMs, later, "read \(n)")
            XCTAssertEqual(syncs.value, 0, "read \(n)")
            n += 1
        }
        XCTAssertGreaterThan(n, 2, "the line check and the update each read the state")
    }

    func testRefreshShowsTheServersAnswer() async throws {
        let (m, _, _, _, root) = try model()
        defer { try? FileManager.default.removeItem(atPath: root) }
        XCTAssertFalse(m.lines.contains { $0.text == "Your server's status could not be read." })
        await m.refresh()
        XCTAssertTrue(m.lines.contains { $0.text == "Your server's status could not be read." })
    }

    // MARK: Review item 9

    /// Item 9, v3:415: below two confirmed copies the key warning is shown. An open wizard before R12 (no
    /// ring entry yet) whose escrow is confirmed has a key on the server: the warning shows for 0 and 1
    /// copies, and not for 2. (X G-1's rule is the "may hold data" warning of a ring entry: not this state.)
    func testTheKeyCopyWarningShowsForAnOpenWizardWithItsEscrowConfirmed() {
        let open = state { s in
            s.rings = [:]
            s.wizard = WizardState(serial: serial, part: "reset", keySha256: nil, escrowConfirmed: true,
                                   offlineCopyConfirmed: true, ownerResetConfirmed: false, peripheralId: nil, hardwareId: nil,
                                   firmware: nil, bootloader: nil, api: nil, promptSeen: false, probeClass: nil,
                                   bondProven: false, resetEvidence: nil, installState: .none, installAttempts: 0,
                                   installAckInferred: false, authOk: false, verifiedReported: false, reconnectOk: false,
                                   bundlingApproved: false)
        }
        for copies in 0 ... 2 {
            let shown = warnings(open, server: live(copies: copies)).contains { $0.text.contains("fewer than two copies of its key") }
            XCTAssertEqual(shown, copies < 2, "\(copies) confirmed copies")
        }
        // Before the escrow there is no key on the server, and no warning about its copies.
        var before = open
        before.wizard?.escrowConfirmed = false
        XCTAssertFalse(warnings(before, server: live(copies: 0)).contains { $0.text.contains("copies of its key") })
    }
}


extension StatusModel {
    /// The "Clear the stop" button as the screen draws it now: it carries the latch its line shows.
    var clearAction: StatusAction? {
        lines.compactMap(\.action).first { if case .clearLatch = $0 { return true } else { return false } }
    }
}
