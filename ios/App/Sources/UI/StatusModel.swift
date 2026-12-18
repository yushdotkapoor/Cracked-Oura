// The status screen as data (design v3 G5 "Screens" (1); a1 G2-1 and a1 I1-1's WP6c entry; C3-G1 with
// X G-1; a1 G1-2's R15 row; v3 G1's R12 row; v3:415's key-copy warning; amendment 28 minor 9). Platform
// independent and tested on Linux; StatusView draws `lines` and passes the owner's taps to `perform`.
//
// Each warning shows when its state field is set:
// - "No new ring data since …" when `last_new_data_ms` is over 36 hours old, "No ring data yet." while 0;
// - "The ring may hold data this app cannot read." when `unreachable_suspected` is set and no batch of that
//   ring waits in the outbox, or `last_evidence_ms` is 24 hours old or more (X G-1);
// - registration pending (a1 G1-2's text) and verification pending (A28 minor 9's text);
// - "Pairing unfinished: reconnect test." while an open wizard has its key acknowledged and has not passed R12;
// - amendment 29 §5.2's take-over line while a take-over is open and has not passed RA6 (it stops the ring's
//   syncs until then);
// - the sync latch with its reason ("Clear the stop"), the upload pause ("Try again"; for refused credentials,
//   A3's "reconnect to server" with how), the drain pause
//   ("Resume" for `damaged` only: `outbox_full` clears itself), rejected batches ("Retry rejected");
// - from the server's `GET status`: unreachable (a failed secure connection, the way nginx refuses a
//   certificate, said so), an answer that is not the ring service's (3xx, 404, a page from nginx), not the
//   live server, no backup or one over 48 hours old (by the server's clock), and a ring's key with fewer than
//   two confirmed copies, or with its copies unknown while the server cannot read its key file (m-D6);
// - from the uploader and the credentials, in memory (M4): "certificate problem" after 5 TLS failures or
//   closed connections in a row (v3:147), the answer that stopped the last upload (507 `disk_low` as "server
//   disk is low", v3:145; an answer the ring service never gives as a server set-up problem), and the client
//   certificate's expiry from 30 days before it (v3:354), and the server certificate's likewise (app-sync-3).
// Also each ring's battery from its last `0c 00` reply, "Sync now" (v3:1338; refused while the latch or a
// drain pause is set, G3; it also ends the batches' upload back-off and the Retry-After holds, app-sync-1)
// and the background's debug counters (WP6d acceptance, M19).

import Foundation
import RingCore

public struct StatusLine: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case info, warning }

    public let kind: Kind
    public let text: String
    /// The button on the line, with its title.
    public let action: StatusAction?

    init(_ kind: Kind, _ text: String, _ action: StatusAction? = nil) {
        self.kind = kind
        self.text = text
        self.action = action
    }
}

public enum StatusAction: Equatable, Sendable {
    /// The latch the line showed: the tap clears that one only (review item 15).
    case clearLatch(Pause)
    case tryAgainUploads, resumeSync, retryRejected
    /// Every ring's next attempt now: armed by the background's rule 3 (gate, `Schedule.due`) as at any
    /// arming moment.
    case syncNow

    public var title: String {
        switch self {
        case .clearLatch: return "Clear the stop"
        case .tryAgainUploads: return "Try again"
        case .resumeSync: return "Resume"
        case .retryRejected: return "Retry rejected"
        case .syncNow: return "Sync now"
        }
    }

    /// Its name in the log, without the latch it carries.
    var name: String {
        switch self {
        case .clearLatch: return "clearLatch"
        case .tryAgainUploads: return "tryAgainUploads"
        case .resumeSync: return "resumeSync"
        case .retryRejected: return "retryRejected"
        case .syncNow: return "syncNow"
        }
    }
}

/// What the server's `GET status` said when the screen last asked.
public enum ServerReport: Equatable, Sendable {
    /// No server credentials on this phone.
    case none
    /// The credentials could not be read or used.
    case unreachable
    /// No HTTP answer, and why.
    case noAnswer(TransportFailure)
    /// An HTTP answer that is not the status object (`ServerCallResult.refused`).
    case refused(ServerError)
    case status(ServerStatus)
}

/// What the screen shows that state.json does not hold (M4, WP6d): the uploader's and the credentials'
/// facts, which live in memory, and the background's debug counters.
public struct StatusExtras: Equatable, Sendable {
    /// `Uploader.certificateProblem`.
    public var certificateProblem: Bool
    /// `Uploader.lastStop`.
    public var lastStop: ServerAnswer?
    /// `ServerCredentials.certificateNotAfterMs` of the credentials in force.
    public var certificateNotAfterMs: UInt64?
    /// The `notAfter` of the server's certificate at the last secure connection it passed (`ServerCertificateExpiry`).
    public var serverCertificateNotAfterMs: UInt64?
    /// `BackgroundCoordinator.debugCounters`.
    public var counters: BackgroundCoordinator.DebugCounters?

    public init(certificateProblem: Bool = false, lastStop: ServerAnswer? = nil, certificateNotAfterMs: UInt64? = nil,
                serverCertificateNotAfterMs: UInt64? = nil, counters: BackgroundCoordinator.DebugCounters? = nil) {
        self.certificateProblem = certificateProblem
        self.lastStop = lastStop
        self.certificateNotAfterMs = certificateNotAfterMs
        self.serverCertificateNotAfterMs = serverCertificateNotAfterMs
        self.counters = counters
    }
}

public enum StatusLines {
    static let newDataWarnMs: UInt64 = 36 * 3_600_000
    static let evidenceWarnMs: UInt64 = 24 * 3_600_000
    static let backupWarnMs: UInt64 = 48 * 3_600_000

    /// Amendment 29 §5.2.
    static let takeOverOpenText = "Take over is open: the ring does not sync until it finishes or you abandon it."
    /// Once Abandon is refused (an authentication without a result, §5.7): only finishing ends it (audit 1 N3).
    static let takeOverOpenNoAbandonText = "Take over is open: the ring does not sync until it finishes."
    static let registrationPendingText = "Registration pending: the ring's data is being read and kept on this phone; the server will accept it once registration succeeds."
    /// Amendment 28 minor 9, word for word.
    static let verificationPendingText = "Verification pending: the server has not yet confirmed that its key copy is this ring's key. If this stays while the server is reachable, the server may hold another key (409 `key_mismatch`): restore this ring's key from your written copy with `cli ring set-key --replace`."

    /// The renewal's `init` with the arguments it requires (oura-access.sh's usage; docs/setup.md 2.1).
    static let initCommand = "`oura-access.sh init` with your server's DNS name and port, as at set-up,"
    static let certificateProblemText = "Certificate problem: the last uploads ended in a failed secure connection, or one your server closed without an answer. Your server's own certificate may have expired (renew it on the server with \(initCommand) and `sudo oura-access.sh install`), or your server may refuse this phone's certificate (revoked, expired, or not installed with `sudo oura-access.sh install`). Ring data is kept on this phone."
    /// The upload pause reasons of `UploadAction.stopAuth`: every 401 (its known codes, an unknown code, or
    /// none) and 403 `scope`. A 401 pauses with "unknown code"; so could three 411/413/415 rejections in a row
    /// carrying a code the app does not know (`uploadAction`, StateStore's rejection pause), which this screen
    /// then shows as a credentials problem. Neither our server nor nginx sends one.
    static let credentialCodes: Set<String> = ["no_credentials", "bad_token", "scope", "401", "unknown code"]
    /// After the absent-key latch's reason (critic-4): the stop alone comes back at the next connect.
    static let noKeyRecoveryText = " To put the key back: on the Ring tab, type this ring's serial and tap Start, then type the key from your written copy; it must be the one your server holds. Nothing is sent to the ring. Then clear the stop here. Cleared without the key, sync stops again at the next connect."
    static let notTheRingService = "is not one the ring service gives: check the server's address, and that its nginx site passes the ring's requests to the app."

    /// The line for the answer that stopped the last upload pass, unless a pause line shows it already.
    static func stopText(_ answer: ServerAnswer) -> String? {
        let named = String(answer.status) + (answer.code.map { " " + ServerError.label($0) } ?? "")
        let bug = "Your server's answer to an upload (\(named)) \(notTheRingService) Ring data is kept on this phone."
        if answer.status == 200 { return bug }   // a 200 that is not this batch's receipt
        switch uploadAction(status: answer.status, code: answer.code, retryAfter: nil) {
        case .showBug:   // 3xx, 404, ...
            return bug
        case .backoff, .retryAfter:
            return answer.status == 507
                ? "Your server's disk is low (\(named)). Ring data is kept on this phone; uploads are retried."
                : "Your server is not taking uploads now (\(named)). Ring data is kept on this phone; uploads are retried."
        case .done, .reject, .pauseUploads, .stopAuth:
            return nil
        }
    }

    /// The screen's lines for `state`, `rejected` files in `Outbox/rejected/`, the server's last report and
    /// the facts in memory, at phone time `nowMs`. `time` writes a phone time for the owner.
    public static func lines(state: AppState, rejected: Int, server: ServerReport?, extras: StatusExtras = StatusExtras(),
                             nowMs: UInt64, time: (UInt64) -> String) -> [StatusLine] {
        var lines: [StatusLine] = []
        if let latch = state.syncLatch {
            let recovery = latch.reason == DrainEngine.noKeyReason ? noKeyRecoveryText : ""
            lines.append(StatusLine(.warning, "Ring sync is stopped: \(latch.reason)." + recovery, .clearLatch(latch)))
        }
        if let pause = state.drainPause {
            // The texts of StateStore's notifications; `outbox_full` clears itself, so it has no button.
            lines.append(pause.reason == StateStore.pauseDamaged
                ? StatusLine(.warning, "Ring sync is paused: the ring sent data this app cannot read.", .resumeSync)
                : StatusLine(.warning, "Ring sync is paused: this phone holds 256 MiB of ring data that has not reached your server."))
        }
        if let pause = state.uploadPause {
            // A3's 401 row and 403 `scope` (stopAuth): a retry fails the same way, only a new bundle helps.
            lines.append(StatusLine(.warning, credentialCodes.contains(pause.reason)
                ? "Your server refused this phone's credentials (\(pause.reason)), so uploads are stopped. Reconnect to your server: on the server run `oura-access.sh add-app` with a new name and `sudo oura-access.sh install`, then import the new pairing bundle on the Server screen. Ring data is kept on this phone."
                : "Uploads to your server are paused (\(pause.reason)). Ring data is kept on this phone.", .tryAgainUploads))
        }
        if rejected > 0 { lines.append(StatusLine(.warning, "Rejected batches: \(rejected).", .retryRejected)) }
        if extras.certificateProblem { lines.append(StatusLine(.warning, certificateProblemText)) }
        if let stop = extras.lastStop, let text = stopText(stop) { lines.append(StatusLine(.warning, text)) }
        if let expiry = extras.serverCertificateNotAfterMs, CertificateValidity.expiresSoon(notAfterMs: expiry, nowMs: nowMs) {
            let renew = "Renew it on the server with \(initCommand) and `sudo oura-access.sh install`; the phone needs no new bundle."
            lines.append(StatusLine(.warning, expiry <= nowMs
                ? "Your server's certificate expired on \(time(expiry)): uploads fail until it is renewed. " + renew
                : "Your server's certificate expires on \(time(expiry)). " + renew))
        }
        if let expiry = extras.certificateNotAfterMs, CertificateValidity.expiresSoon(notAfterMs: expiry, nowMs: nowMs) {
            lines.append(StatusLine(.warning, expiry <= nowMs
                ? "This phone's certificate for your server expired on \(time(expiry)). Import a new pairing bundle."
                : "This phone's certificate for your server expires on \(time(expiry)). Import a new pairing bundle before then."))
        }
        if let w = state.wizard, w.installState == .acked, !w.reconnectOk {
            lines.append(StatusLine(.warning, "Pairing unfinished: reconnect test."))
        }
        if let w = state.wizard, w.part == "adopt", !w.reconnectOk {
            lines.append(StatusLine(.warning, PairingFlow.abandonAllowed(w) ? takeOverOpenText : takeOverOpenNoAbandonText))
        }
        for serial in state.rings.keys.sorted() {
            let ring = state.rings[serial]!
            lines.append(StatusLine(.info, "Ring \(serial)"))
            lines.append(StatusLine(.info, ring.lastDrainMs == 0 ? "Last sync: none yet." : "Last sync: \(time(ring.lastDrainMs))."))
            if let percent = ring.batteryPercent, let at = ring.batteryAtMs {
                lines.append(StatusLine(.info, "Ring battery: \(percent)% (\(time(at)))."))
            }
            if ring.lastNewDataMs == 0 {
                lines.append(StatusLine(.warning, "No ring data yet."))
            } else if nowMs >= ring.lastNewDataMs, nowMs - ring.lastNewDataMs > newDataWarnMs {
                lines.append(StatusLine(.warning, "No new ring data since \(time(ring.lastNewDataMs))."))
            } else {
                lines.append(StatusLine(.info, "Newest ring data: \(time(ring.lastNewDataMs))."))
            }
            let waiting = state.outbox.filter { $0.serial == serial }.count
            let evidenceOld = nowMs >= ring.lastEvidenceMs && nowMs - ring.lastEvidenceMs >= evidenceWarnMs
            if ring.unreachableSuspected, waiting == 0 || evidenceOld {
                lines.append(StatusLine(.warning, "The ring may hold data this app cannot read."))
            }
            lines.append(StatusLine(.info, "Batches waiting: \(waiting)."))
            if ring.registrationPending { lines.append(StatusLine(.warning, registrationPendingText)) }
            // A verification waits for the registration (audit 1 D-1): it is not sent yet, so no key_mismatch advice.
            if ring.verificationPending, !ring.registrationPending { lines.append(StatusLine(.warning, verificationPendingText)) }
        }
        if !state.rings.isEmpty, state.syncLatch == nil, state.drainPause == nil {
            lines.append(StatusLine(.info, "The ring syncs about every 3 hours while it is near this phone.", .syncNow))
        }
        switch server {
        case nil:
            break
        case .none?:
            lines.append(StatusLine(.warning, "No server is set up on this phone. Import a pairing bundle on the Server screen."))
        case .unreachable?:
            lines.append(StatusLine(.warning, "Your server's status could not be read."))
        case .noAnswer(let failure)? where failure != .tls && failure != .closedWithoutResponse:
            lines.append(StatusLine(.warning, "Your server's status could not be read (\(failure))."))
        case .noAnswer(let failure)?:
            lines.append(StatusLine(.warning, "Your server's status could not be read (\(failure)): the secure connection failed, or your server closed it without an answer. Your server may refuse this phone's certificate (revoked, expired, or not installed with `sudo oura-access.sh install`)."))
        case .refused(let error)?:
            let status = error.status ?? 0
            let named = String(status) + (error.code.map { " " + ServerError.label($0) } ?? "")
            // A 200 that is not the status object (bad_response), a redirect, a 404: not the ring service.
            lines.append(status == 200 || (300 ..< 400).contains(status) || status == 404
                ? StatusLine(.warning, "Your server's answer to a status request (\(named)) \(notTheRingService)")
                : StatusLine(.warning, "Your server refused the status request (\(named))."))
        case .status(let status)?:
            lines.append(status.role == "live" ? StatusLine(.info, "Server: reachable.")
                : StatusLine(.warning, "This server is not your live server (its role is \(status.role))."))
            if let ok = status.backupLastOkMs {
                let old = status.serverTimeMs >= ok && status.serverTimeMs - ok >= backupWarnMs
                lines.append(old ? StatusLine(.warning, "Your server's last backup is more than 48 hours old.")
                    : StatusLine(.info, "Your server's last backup is under 48 hours old."))
            } else {
                lines.append(StatusLine(.warning, "Your server has no successful backup."))
            }
            // v3:415: a ring with an entry, or the open wizard's once its key is escrowed (before R12 makes the entry).
            let escrowed = state.wizard.flatMap { $0.escrowConfirmed ? $0.serial : nil }
            for ring in status.rings where state.rings[ring.serial] != nil || ring.serial == escrowed {
                if ring.keyEscrowed == nil {
                    lines.append(StatusLine(.warning, "Ring \(ring.serial): the copies of its key are unknown: your server cannot read its ring-key file (ring_keys.json in its data folder)."))
                } else if ring.confirmedCopies < 2 {
                    lines.append(StatusLine(.warning, "Ring \(ring.serial): fewer than two copies of its key are confirmed (the server's copy verified, your written copy)."))
                }
            }
        }
        if let c = extras.counters {
            lines.append(StatusLine(.info, "Background since launch: \(c.armed) connects armed, \(c.connections) connections, \(c.failedConnects) failed connects; sessions \(c.sessionsOk) ok, \(c.sessionsSkipped) skipped, \(c.sessionsFailed) failed. Now: \(c.pendingConnects) pending, \(c.connectedPeripherals) connected, \(c.sessionsInFlight) running."))
        }
        return lines
    }
}

public final class StatusModel: @unchecked Sendable {
    private let state: StateStore
    private let files: FileStore
    private let clock: RingClock
    private let log: Log
    private let server: @Sendable () async -> ServerReport
    private let extras: @Sendable () -> StatusExtras
    private let wake: @Sendable () -> Void
    private let clearHolds: @Sendable () -> Void
    private let time: @Sendable (UInt64) -> String
    private let lock = NSLock()
    private var report: ServerReport?

    /// `server` asks `GET status` with the credentials in force; `extras` reads the facts held in memory each
    /// time the lines are drawn; `wake` (AppServices.wake) re-arms the background and kicks the uploader
    /// after a clear or "Sync now"; `clearHolds` (`Uploader.clearHolds`) ends the Retry-After holds at "Sync now".
    public init(state: StateStore, files: FileStore, clock: RingClock, log: Log,
                server: @escaping @Sendable () async -> ServerReport,
                extras: @escaping @Sendable () -> StatusExtras = { StatusExtras() },
                wake: @escaping @Sendable () -> Void,
                clearHolds: @escaping @Sendable () -> Void = {},
                time: @escaping @Sendable (UInt64) -> String = StatusModel.phoneTime) {
        self.state = state
        self.files = files
        self.clock = clock
        self.log = log
        self.server = server
        self.extras = extras
        self.wake = wake
        self.clearHolds = clearHolds
        self.time = time
    }

    public var lines: [StatusLine] {
        guard let now = try? state.read() else { return [StatusLine(.warning, "The app's state cannot be read now. Unlock the phone and try again.")] }
        let rejected = ((try? files.list(state.rejectedDirectory)) ?? []).filter { $0.hasSuffix(".orb") }.count
        return StatusLines.lines(state: now, rejected: rejected, server: lock.withLock { report }, extras: extras(),
                                 nowMs: clock.nowMs(), time: time)
    }

    /// Asks the server again. A status answer gives each ring entry its cutover (amendment 29 §6.2).
    public func refresh() async {
        // PKG-7's device check A3 (docs/dev/ring-device-tests.md): the phone's two clocks, side by side.
        if let mono = clock.monotonic() {
            log.note("background", "clocks: wall \(clock.nowMs()) ms, monotonic \(mono.ms) ms, no boot id")
        } else {
            log.note("background", "clocks: wall \(clock.nowMs()) ms, no monotonic clock")
        }
        let answer = await server()
        if case .status(let status) = answer, (try? state.noteCutovers(status.rings)) == nil {
            log.note("upload", "status: the rings' cutovers could not be saved")
        }
        lock.withLock { report = answer }
    }

    /// The owner's tap; a button no longer on the screen (a stale tap) does nothing.
    public func perform(_ action: StatusAction) {
        guard lines.contains(where: { $0.action == action }) else { return }
        do {
            switch action {
            case .clearLatch(let shown): try state.clearLatch(shown: shown)
            case .tryAgainUploads: try state.clearUploadPause()
            case .resumeSync: try state.clearDrainPause()
            case .retryRejected: try state.retryRejected()
            case .syncNow:
                let now = clock.nowMs()
                try state.update { s in
                    // G3: no sync, manual or not, while the latch is set; nor while the drain is paused.
                    guard s.syncLatch == nil, s.drainPause == nil else { throw GuardError.notAllowed }
                    for serial in s.rings.keys where s.rings[serial]!.nextAttemptMs > now { s.rings[serial]!.nextAttemptMs = now }
                    // app-sync-1: the batches' back-off (up to 6 h) ends too; the upload pause is "Try again"'s.
                    for i in s.outbox.indices where s.outbox[i].nextTryMs > now { s.outbox[i].nextTryMs = now }
                }
                clearHolds()
            }
        } catch GuardError.notAllowed {
            // A latch set since the line was drawn is not the one it showed: it stays (review item 15). Sync now
            // with a latch or drain pause set since: refused.
            return
        } catch {
            log.note("pairing", "status: the owner's \(action.name) could not be saved")
            return
        }
        wake()
    }

    public static let phoneTime: @Sendable (UInt64) -> String = { ms in
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
    }
}
