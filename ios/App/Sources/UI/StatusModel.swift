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
// - the sync latch with its reason ("Clear the stop"), the upload pause ("Try again"), the drain pause
//   ("Resume" for `damaged` only: `outbox_full` clears itself), rejected batches ("Retry rejected");
// - from the server's `GET status`: unreachable, not the live server, no backup or one over 48 hours old
//   (by the server's clock), and a ring's key with fewer than two confirmed copies.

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

    public var title: String {
        switch self {
        case .clearLatch: return "Clear the stop"
        case .tryAgainUploads: return "Try again"
        case .resumeSync: return "Resume"
        case .retryRejected: return "Retry rejected"
        }
    }

    /// Its name in the log, without the latch it carries.
    var name: String {
        switch self {
        case .clearLatch: return "clearLatch"
        case .tryAgainUploads: return "tryAgainUploads"
        case .resumeSync: return "resumeSync"
        case .retryRejected: return "retryRejected"
        }
    }
}

/// What the server's `GET status` said when the screen last asked.
public enum ServerReport: Equatable, Sendable {
    /// No server credentials on this phone.
    case none
    case unreachable
    case status(ServerStatus)
}

public enum StatusLines {
    static let newDataWarnMs: UInt64 = 36 * 3_600_000
    static let evidenceWarnMs: UInt64 = 24 * 3_600_000
    static let backupWarnMs: UInt64 = 48 * 3_600_000

    static let registrationPendingText = "Registration pending: the ring's data is being read and kept on this phone; the server will accept it once registration succeeds."
    /// Amendment 28 minor 9, word for word.
    static let verificationPendingText = "Verification pending: the server has not yet confirmed that its key copy is this ring's key. If this stays while the server is reachable, the server may hold another key (409 `key_mismatch`): restore this ring's key from your written copy with `cli ring set-key --replace`."

    /// The screen's lines for `state`, `rejected` files in `Outbox/rejected/` and the server's last report,
    /// at phone time `nowMs`. `time` writes a phone time for the owner.
    public static func lines(state: AppState, rejected: Int, server: ServerReport?, nowMs: UInt64,
                             time: (UInt64) -> String) -> [StatusLine] {
        var lines: [StatusLine] = []
        if let latch = state.syncLatch { lines.append(StatusLine(.warning, "Ring sync is stopped: \(latch.reason).", .clearLatch(latch))) }
        if let pause = state.drainPause {
            // The texts of StateStore's notifications; `outbox_full` clears itself, so it has no button.
            lines.append(pause.reason == StateStore.pauseDamaged
                ? StatusLine(.warning, "Ring sync is paused: the ring sent data this app cannot read.", .resumeSync)
                : StatusLine(.warning, "Ring sync is paused: this phone holds 256 MiB of ring data that has not reached your server."))
        }
        if let pause = state.uploadPause {
            lines.append(StatusLine(.warning, "Uploads to your server are paused (\(pause.reason)). Ring data is kept on this phone.", .tryAgainUploads))
        }
        if rejected > 0 { lines.append(StatusLine(.warning, "Rejected batches: \(rejected).", .retryRejected)) }
        if let w = state.wizard, w.installState == .acked, !w.reconnectOk {
            lines.append(StatusLine(.warning, "Pairing unfinished: reconnect test."))
        }
        for serial in state.rings.keys.sorted() {
            let ring = state.rings[serial]!
            lines.append(StatusLine(.info, "Ring \(serial)"))
            lines.append(StatusLine(.info, ring.lastDrainMs == 0 ? "Last sync: none yet." : "Last sync: \(time(ring.lastDrainMs))."))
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
            if ring.verificationPending { lines.append(StatusLine(.warning, verificationPendingText)) }
        }
        switch server {
        case nil:
            break
        case .none?:
            lines.append(StatusLine(.warning, "No server is set up on this phone. Import a pairing bundle on the Server screen."))
        case .unreachable?:
            lines.append(StatusLine(.warning, "Your server's status could not be read."))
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
            for ring in status.rings where (state.rings[ring.serial] != nil || ring.serial == escrowed) && ring.confirmedCopies < 2 {
                lines.append(StatusLine(.warning, "Ring \(ring.serial): fewer than two copies of its key are confirmed (the server's copy verified, your written copy)."))
            }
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
    private let wake: @Sendable () -> Void
    private let time: @Sendable (UInt64) -> String
    private let lock = NSLock()
    private var report: ServerReport?

    /// `server` asks `GET status` with the credentials in force; `wake` (AppServices.wake) re-arms the
    /// background and kicks the uploader after a clear.
    public init(state: StateStore, files: FileStore, clock: RingClock, log: Log,
                server: @escaping @Sendable () async -> ServerReport, wake: @escaping @Sendable () -> Void,
                time: @escaping @Sendable (UInt64) -> String = StatusModel.phoneTime) {
        self.state = state
        self.files = files
        self.clock = clock
        self.log = log
        self.server = server
        self.wake = wake
        self.time = time
    }

    public var lines: [StatusLine] {
        guard let now = try? state.read() else { return [StatusLine(.warning, "The app's state cannot be read now. Unlock the phone and try again.")] }
        let rejected = ((try? files.list(state.rejectedDirectory)) ?? []).filter { $0.hasSuffix(".orb") }.count
        return StatusLines.lines(state: now, rejected: rejected, server: lock.withLock { report }, nowMs: clock.nowMs(), time: time)
    }

    /// Asks the server again.
    public func refresh() async {
        let answer = await server()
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
            }
        } catch GuardError.notAllowed {
            return   // a latch set since the line was drawn is not the one it showed: it stays (review item 15)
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
