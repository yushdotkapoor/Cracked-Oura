// Uploader: sends the sealed batches of the outbox and reports every answer (design v3 A3, G5
// "Uploading"; amendment 1 A3-1 and I1-1 WP6b; amendment 3 C3-A3; amendment 16 Z K point 3).
//
// - It sends only what the outbox's `uploadable` returns, the file's bytes exactly as sealed, and reports
//   each answer through `recordUploadResult` with the action of RingCore's `uploadAction` (A3's table,
//   implemented once in RingCore) and, for a 200, the response's `new`.
// - Only the outbox (StateStore, WP5b) deletes or moves a file, and it does so only for `done` (delete)
//   and `reject` (move to rejected/). This file never touches the outbox's files.
// - A 200 counts as `done` only when its body is the success object for this very batch. Any other 200
//   is not recognised and is reported as `showBug(code: "200")`, which keeps the file.
// - The server's `Retry-After` is passed to `uploadAction` unchanged; the wait recorded with the entry
//   is clamped to 1 to 3,600 seconds here, before `recordUploadResult` (Z K point 3).
// - No request leaves the phone for a ring whose `registration_pending` is true, or while
//   `upload_pause` is set, even if `uploadable` were to return such an entry (a1 I1-1 WP6b).
// - One pass at a time. A batch sealed during a pass starts one more pass after it.
// - "Certificate problem" (A3's last row): five answers in a row that were a TLS failure or a connection
//   closed without a response. Kept in memory: state.json has no field for it.
//
// The design hands what is left at the end of a wake to a background URLSession (G5). That is not done
// here: such a session's requests, Authorization header included, are kept by the system outside the
// Keychain. Batches wait in the outbox for the next wake instead.
//
// Logged (category "upload"): status codes, the server's machine code, counts and durations. Never a
// body, the token, a batch id or a serial.

import Foundation
import RingCore

// MARK: - What the uploader needs from the outbox and the server

/// The outbox, as the uploader uses it. WP5b's `StateStore` provides these (its `read`, `uploadable` and
/// `recordUploadResult`; the body is the file at its `path(of:)`); the app's adapter maps them.
public protocol UploadOutbox: Sendable {
    func read() throws -> AppState
    func uploadable(nowMs: UInt64) throws -> [OutboxEntry]
    /// The sealed batch file of the entry, or nil when it does not exist.
    func batchBody(_ entry: OutboxEntry) throws -> [UInt8]?
    func recordUploadResult(batchId: String, action: UploadAction, newCount: Int?, nowMs: UInt64) throws -> AppState
}

/// Endpoint 1. `ServerClient` is the real one.
public protocol BatchUploading: Sendable {
    func upload(batch body: [UInt8]) async -> UploadOutcome
}

extension ServerClient: BatchUploading {}

// MARK: - The uploader

public struct UploadPassReport: Equatable, Sendable {
    public enum End: Equatable, Sendable {
        /// Every uploadable entry was tried (or there was none).
        case finished
        /// An action other than `done` and `reject` ended the pass (A3: pause, stop, wait or back off).
        case stopped(UploadAction)
        /// `upload_pause` is set: nothing is sent.
        case paused
        /// The task was cancelled; a request it cancelled is not recorded.
        case cancelled
        /// state.json could not be read or written; nothing more is sent.
        case stateError
    }

    /// Requests sent, answered or not.
    public var sent: Int
    /// Recognised 200s.
    public var done: Int
    public var end: End
    /// For `.stopped`: the entry's `next_try_ms` as recorded, when it is still in the outbox.
    public var retryAtMs: UInt64?

    public init(sent: Int, done: Int, end: End, retryAtMs: UInt64?) {
        self.sent = sent
        self.done = done
        self.end = end
        self.retryAtMs = retryAtMs
    }
}

public final class Uploader: BatchSink, @unchecked Sendable {
    /// A3: "after 5 in a row show 'certificate problem'".
    public static let certificateProblemAfter = 5

    private let outbox: UploadOutbox
    private let server: BatchUploading
    private let clock: RingClock
    private let log: Log
    private let gate = AsyncGate()
    private let lock = NSLock()
    private var kickQueued = false
    private var certificateFailures = 0

    public init(outbox: UploadOutbox, server: BatchUploading, clock: RingClock, log: Log) {
        self.outbox = outbox
        self.server = server
        self.clock = clock
        self.log = log
    }

    /// TLS failures and connections closed without a response, in a row; any HTTP response resets it.
    public var certificateFailuresInARow: Int { lock.withLock { certificateFailures } }

    /// True while the screen should show "certificate problem".
    public var certificateProblem: Bool { certificateFailuresInARow >= Self.certificateProblemAfter }

    // MARK: BatchSink

    /// A batch was sealed: start a pass.
    public func sealed(batchId: String) { kick() }

    /// Starts a pass after the running one, unless one is already waiting to start (then that one will
    /// also see this batch). Returns the started task, or nil when it joined the waiting one.
    @discardableResult
    public func kick() -> Task<Void, Never>? {
        let start: Bool = lock.withLock {
            if kickQueued { return false }
            kickQueued = true
            return true
        }
        guard start else { return nil }
        return Task {
            await self.gate.acquire()
            self.lock.withLock { self.kickQueued = false }
            _ = await self.pass()
            self.gate.release()
        }
    }

    /// One pass, after any running one.
    public func uploadPass() async -> UploadPassReport {
        await gate.acquire()
        defer { gate.release() }
        return await pass()
    }

    // MARK: The pass

    private func pass() async -> UploadPassReport {
        var report = UploadPassReport(sent: 0, done: 0, end: .finished, retryAtMs: nil)
        var state: AppState
        let entries: [OutboxEntry]
        do {
            state = try outbox.read()
            if state.uploadPause != nil {
                report.end = .paused
                return report
            }
            entries = try outbox.uploadable(nowMs: clock.nowMs())
        } catch {
            log.note("upload", "pass not started: state unreadable")
            report.end = .stateError
            return report
        }
        for entry in entries {
            if Task.isCancelled {
                report.end = .cancelled
                break
            }
            if state.uploadPause != nil {
                report.end = .paused
                break
            }
            // Never sent for a ring whose registration is pending, and never for an entry that has gone.
            if state.rings[entry.serial]?.registrationPending == true { continue }
            guard state.outbox.contains(where: { $0.batchId == entry.batchId }) else { continue }
            let body: [UInt8]
            do {
                guard let read = try outbox.batchBody(entry) else {
                    log.note("upload", "batch file missing; left to the launch rule")
                    continue
                }
                body = read
            } catch {
                log.note("upload", "batch file unreadable; left in the outbox")
                continue
            }

            let started = clock.nowMs()
            let outcome = await server.upload(batch: body)
            report.sent += 1
            let elapsed = clock.nowMs() &- started
            guard let (action, newCount) = decide(outcome, for: entry) else {
                log.note("upload", "request cancelled after \(elapsed) ms; not recorded")
                report.end = .cancelled
                break
            }
            note(outcome, action: action, elapsedMs: elapsed)
            do {
                state = try outbox.recordUploadResult(batchId: entry.batchId, action: action, newCount: newCount,
                                                      nowMs: clock.nowMs())
            } catch {
                log.note("upload", "answer not recorded: state unwritable")
                report.end = .stateError
                break
            }
            switch action {
            case .done:
                report.done += 1
            case .reject:
                break
            default:
                report.end = .stopped(action)
                report.retryAtMs = state.outbox.first(where: { $0.batchId == entry.batchId })?.nextTryMs
            }
            if case .stopped = report.end { break }
        }
        return report
    }

    /// The action and `new` count to record, or nil for a request the app cancelled itself.
    private func decide(_ outcome: UploadOutcome, for entry: OutboxEntry) -> (UploadAction, Int?)? {
        switch outcome {
        case .noAnswer(.cancelled):
            return nil
        case .noAnswer(let failure):
            if failure == .tls || failure == .closedWithoutResponse {
                lock.withLock { certificateFailures = certificateFailures < Int.max ? certificateFailures + 1 : Int.max }
            }
            return (uploadAction(status: nil, code: nil, retryAfter: nil), nil)
        case let .answered(status, code, retryAfter, receipt):
            lock.withLock { certificateFailures = 0 }
            let action = RetryAfter.clamped(uploadAction(status: status, code: code, retryAfter: retryAfter))
            guard action == .done else { return (action, nil) }
            guard let receipt, receipt.batchId == entry.batchId else { return (.showBug(code: "200"), nil) }
            return (.done, receipt.new)
        }
    }

    private func note(_ outcome: UploadOutcome, action: UploadAction, elapsedMs: UInt64) {
        switch outcome {
        case let .answered(status, code, _, receipt):
            if action == .done, let receipt {
                log.note("upload", "\(status) \(receipt.status) new \(receipt.new) in \(elapsedMs) ms")
            } else {
                log.note("upload", "\(status) \(code ?? "-") in \(elapsedMs) ms: \(Self.name(action))")
            }
        case .noAnswer(let failure):
            log.note("upload", "no answer (\(failure)) in \(elapsedMs) ms: \(Self.name(action)); "
                + "certificate failures in a row \(certificateFailuresInARow)")
        }
    }

    static func name(_ action: UploadAction) -> String {
        switch action {
        case .done: return "done"
        case .reject(let code): return "reject \(code)"
        case .pauseUploads(let code): return "pause \(code)"
        case .stopAuth(let code): return "stop \(code)"
        case .retryAfter(let seconds): return "retry after \(seconds) s"
        case .backoff: return "back off"
        case .showBug(let code): return "bug \(code)"
        }
    }
}

/// A lock for async code that does not hold a thread while it waits: waiters are resumed in order.
final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now: Bool = lock.withLock {
                if held {
                    waiters.append(continuation)
                    return false
                }
                held = true
                return true
            }
            if now { continuation.resume() }
        }
    }

    func release() {
        let next: CheckedContinuation<Void, Never>? = lock.withLock {
            if waiters.isEmpty {
                held = false
                return nil
            }
            return waiters.removeFirst()
        }
        next?.resume()
    }
}
