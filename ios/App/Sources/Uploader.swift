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
// - The server's `Retry-After` is clamped to 1 to 3,600 seconds (Z K point 3) before it goes to
//   `uploadAction`, so 0 waits 1 s rather than backing off (the same as WP5b's single clamp over an
//   `uploadAction` that passes the value through). The wait is recorded with the entry and holds the
//   whole server: no batch goes to that server until it has passed (kept in memory; after a relaunch the
//   entries' own `next_try_ms` remain).
// - The answer that stopped the last pass (status and machine code, such as 507 `disk_low`) is kept in
//   `lastStop` and in the pass's report, so the screen can say what the server said.
// - No request leaves the phone for a ring whose `registration_pending` is true, or while
//   `upload_pause` is set, even if `uploadable` were to return such an entry (a1 I1-1 WP6b).
// - The server is read from the credentials in force at the start of every pass
//   (`CurrentCredentialsServer`), so a newly imported bundle is used from the next pass on.
// - One pass at a time. A batch sealed during a pass starts one more pass after it.
// - "Certificate problem" (A3's last row): five answers in a row that were a TLS failure or a connection
//   closed without a response. The count is kept in memory only (state.json has no field for it): it
//   starts at 0 when the app is launched and when the server changes, so after a relaunch the screen
//   shows the problem again only after five more such failures.
//
// Known limit, accepted by the Project Agent: the design hands what is left at the end of a wake to a
// background URLSession (G5). That is not done here: such a session's requests, Authorization header
// included, are kept by the system outside the Keychain. Nothing is lost: the batches wait in the outbox,
// and large ones go when the app next runs (in the foreground, or at the next wake).
//
// For WP6d: WP5b's `StateStore` is not in this base. The app conforms it to `UploadOutbox` with
//
//     extension StateStore: UploadOutbox {
//         public func batchBody(_ entry: OutboxEntry) throws -> [UInt8]? {
//             let path = path(of: entry)                     // the outbox file of the entry
//             guard try files.exists(path) else { return nil } // a missing file is not an error here
//             return try files.read(path)
//         }
//     }
//
// where `read`, `uploadable(nowMs:)` and `recordUploadResult(batchId:action:newCount:nowMs:)` are
// StateStore's own (a1 A3-1), `path(of:)` and `files` stand for however StateStore names an entry's file
// and its `FileStore`; it is also the `UploadPauseClearing` of the import (`clearUploadPause`).
//
// Logged (category "upload"): status codes, the server's machine code, counts and durations. Never a
// body, the token, a batch id, a serial or the server's address.

import Foundation
import RingCore

// MARK: - What the uploader needs from the outbox and the server

/// The outbox, as the uploader uses it. WP5b's `StateStore` provides these (see the note above).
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

/// The server of one pass. `id` says which server it is: a Retry-After holds that server.
public struct UploadServer: Sendable {
    public let id: String
    public let uploader: BatchUploading

    public init(id: String, uploader: BatchUploading) {
        self.id = id
        self.uploader = uploader
    }
}

/// Where a pass uploads to, asked once at the start of every pass.
public protocol UploadServerSource: Sendable {
    /// Nil when there are no credentials; throws when they cannot be read or used. Either way nothing is
    /// sent.
    func server() throws -> UploadServer?
}

/// Always the same server.
public struct FixedUploadServer: UploadServerSource {
    let fixed: UploadServer

    public init(_ uploader: BatchUploading, id: String = "fixed") { fixed = UploadServer(id: id, uploader: uploader) }

    public func server() throws -> UploadServer? { fixed }
}

/// The credentials in force, read from the Keychain at the start of every pass.
public struct CurrentCredentialsServer: UploadServerSource {
    public enum Failure: Error, Equatable { case noTransport }

    private let credentials: CredentialStore
    private let connections: ConnectionFactory

    public init(credentials: CredentialStore, connections: ConnectionFactory) {
        self.credentials = credentials
        self.connections = connections
    }

    public func server() throws -> UploadServer? {
        guard let current = try credentials.current() else { return nil }
        guard let client = current.client(connections: connections) else { throw Failure.noTransport }
        return UploadServer(id: current.address.displayHost, uploader: client)
    }
}

// MARK: - The uploader

/// An answer of the server, as far as the screen shows it.
public struct ServerAnswer: Equatable, Sendable {
    public let status: Int
    /// The machine code of the error body (`disk_low`, `busy`, ...), when there is one, as the server sent it: shown
    /// only through `ServerError.label`.
    public let code: String?

    public init(status: Int, code: String?) {
        self.status = status
        self.code = code
    }
}

public struct UploadPassReport: Equatable, Sendable {
    public enum End: Equatable, Sendable {
        /// Every uploadable entry was tried (or there was none).
        case finished
        /// An action other than `done` and `reject` ended the pass (A3: pause, stop, wait or back off).
        case stopped(UploadAction)
        /// `upload_pause` is set: nothing is sent.
        case paused
        /// A Retry-After of this server has not passed yet: nothing is sent before `untilMs`.
        case held(untilMs: UInt64)
        /// No credentials are in force, or they could not be read or used: nothing is sent.
        case noServer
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
    /// For `.stopped` by an answer: that answer (507 `disk_low`, 503 `busy`, ...).
    public var stopAnswer: ServerAnswer?

    public init(sent: Int, done: Int, end: End, retryAtMs: UInt64?, stopAnswer: ServerAnswer? = nil) {
        self.sent = sent
        self.done = done
        self.end = end
        self.retryAtMs = retryAtMs
        self.stopAnswer = stopAnswer
    }
}

public final class Uploader: BatchSink, @unchecked Sendable {
    /// A3: "after 5 in a row show 'certificate problem'".
    public static let certificateProblemAfter = 5

    let outbox: UploadOutbox
    private let servers: UploadServerSource
    private let clock: RingClock
    private let log: Log
    private let gate = AsyncGate()
    private let lock = NSLock()
    /// The pass waiting at the gate, if any: a kick joins it.
    private var queued: Task<Void, Never>?
    private var certificateFailures = 0
    /// Retry-After holds, by server id: the time each ends.
    private var holds: [String: UInt64] = [:]
    private var lastServer: String?
    private var _lastStop: ServerAnswer?

    public init(outbox: UploadOutbox, servers: UploadServerSource, clock: RingClock, log: Log) {
        self.outbox = outbox
        self.servers = servers
        self.clock = clock
        self.log = log
    }

    /// Always the same server.
    public convenience init(outbox: UploadOutbox, server: BatchUploading, clock: RingClock, log: Log) {
        self.init(outbox: outbox, servers: FixedUploadServer(server), clock: clock, log: log)
    }

    /// TLS failures and connections closed without a response, in a row; any HTTP response resets it.
    public var certificateFailuresInARow: Int { lock.withLock { certificateFailures } }

    /// True while the screen should show "certificate problem".
    public var certificateProblem: Bool { certificateFailuresInARow >= Self.certificateProblemAfter }

    /// The answer that stopped the last pass that sent something; nil when that pass was not stopped by
    /// an answer.
    public var lastStop: ServerAnswer? { lock.withLock { _lastStop } }

    /// When a Retry-After holds the server of the last pass, the time it ends.
    public var heldUntilMs: UInt64? {
        lock.withLock {
            guard let lastServer, let until = holds[lastServer], Self.stillHolds(until, nowMs: clock.nowMs())
            else { return nil }
            return until
        }
    }

    /// A hold still to come and at most the longest Retry-After away; one further ahead was set before the
    /// clock moved back and has expired (as m-D8 treats `next_attempt_ms`).
    private static func stillHolds(_ until: UInt64, nowMs now: UInt64) -> Bool {
        until > now && until - now <= UInt64(RetryAfter.maxSeconds) * 1000
    }

    // MARK: BatchSink

    /// A batch was sealed: start a pass.
    public func sealed(batchId: String) { kick() }

    /// Starts a pass after the running one, unless one is already waiting to start (then that one will
    /// also see this batch). Returns the pass that will see the outbox as it is now: the started one, or
    /// the waiting one it joined (app-sync-4: the refresh task waits for it).
    @discardableResult
    public func kick() -> Task<Void, Never> {
        lock.withLock {
            if let queued { return queued }
            // Its first lock waits for this one, so `queued` is set before the pass can clear it.
            let task = Task {
                await self.gate.acquire()
                self.lock.withLock { self.queued = nil }
                _ = await self.pass()
                self.gate.release()
            }
            queued = task
            return task
        }
    }

    /// The owner's "Sync now" (app-sync-1): every Retry-After hold ends; the next pass sends at once.
    public func clearHolds() { lock.withLock { holds.removeAll() } }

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
        if entries.isEmpty { return report }

        let server: UploadServer
        do {
            guard let found = try servers.server() else {
                report.end = .noServer
                return report
            }
            server = found
        } catch {
            log.note("upload", "pass not started: credentials unreadable or unusable")
            report.end = .noServer
            return report
        }
        let heldUntil: UInt64? = lock.withLock {
            if lastServer != server.id {
                // Another server: the certificate count and the last stop were about the previous one.
                lastServer = server.id
                certificateFailures = 0
                _lastStop = nil
            }
            let now = clock.nowMs()
            holds = holds.filter { Self.stillHolds($0.value, nowMs: now) }
            guard let until = holds[server.id] else { return nil }
            return until
        }
        if let heldUntil {
            report.end = .held(untilMs: heldUntil)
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
            let outcome = await server.uploader.upload(batch: body)
            report.sent += 1
            let elapsed = clock.nowMs() &- started
            guard let (action, newCount) = decide(outcome, for: entry) else {
                log.note("upload", "request cancelled after \(elapsed) ms; not recorded")
                report.end = .cancelled
                break
            }
            note(outcome, action: action, elapsedMs: elapsed)
            let now = clock.nowMs()
            if case .retryAfter(let seconds) = action {
                let until = now.addingReportingOverflow(UInt64(seconds) * 1000)
                lock.withLock { holds[server.id] = until.overflow ? .max : until.partialValue }
            }
            do {
                state = try outbox.recordUploadResult(batchId: entry.batchId, action: action, newCount: newCount,
                                                      nowMs: now)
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
                if case let .answered(status, code, _, _) = outcome {
                    report.stopAnswer = ServerAnswer(status: status, code: code)
                }
            }
            if case .stopped = report.end { break }
        }
        if report.sent > 0 { lock.withLock { _lastStop = report.stopAnswer } }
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
            let action = RetryAfter.action(status: status, code: code, retryAfter: retryAfter)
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
                log.note("upload", "\(status) \(code.map(ServerError.label) ?? "-") in \(elapsedMs) ms: \(Self.name(action))")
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
