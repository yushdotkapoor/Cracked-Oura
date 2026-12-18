// The Status screen's "Send sync log" (amendment 31 §6): the owner's tap sends the phone's log file to their server,
// and the answer is said in the app's own words. Platform independent; OuraRingApp draws the button and the alert.
//
// It sends only on a tap, never again by itself, and it knows neither the state file nor the uploader: no answer
// pauses, latches or delays anything, and it also works while uploads or syncs are paused.

import Foundation
import RingCore

public final class SyncLogSender: @unchecked Sendable {
    private let file: SyncLogFile?
    private let credentials: CredentialStore
    private let connections: ConnectionFactory
    private let log: Log
    private let lock = NSLock()
    private var sending = false
    private var result: String?
    private var changed: @Sendable () -> Void = {}

    /// `file`: nil when this run keeps none (the scripted screens).
    init(file: SyncLogFile?, credentials: CredentialStore, connections: ConnectionFactory, log: Log) {
        self.file = file
        self.credentials = credentials
        self.connections = connections
        self.log = log
    }

    public func onChange(_ body: @escaping @Sendable () -> Void) { lock.withLock { changed = body } }
    private func notify() { lock.withLock { changed }() }

    /// The button is off meanwhile.
    public var isSending: Bool { lock.withLock { sending } }
    /// What came of the last tap, until the owner closes it.
    public var said: String? { lock.withLock { result } }

    public func dismiss() {
        lock.withLock { result = nil }
        notify()
    }

    /// The owner's tap. A second one while the first still runs does nothing.
    public func send() async {
        let starts: Bool = lock.withLock {
            guard !sending else { return false }
            (sending, result) = (true, nil)
            return true
        }
        guard starts else { return }
        notify()
        let text = await sendNow()
        lock.withLock { (sending, result) = (false, text) }
        notify()
    }

    private func sendNow() async -> String {
        guard let (body, leftOut) = file?.outgoing(), !body.isEmpty else { return "There is no sync log yet." }
        let client: ServerClient?
        do {
            guard let current = try credentials.current() else { return "Connect this phone to your server first (Server screen)." }
            client = current.client(connections: connections)
        } catch CredentialError.incomplete {
            log.note("upload", "sync log: not sent, the server settings are incomplete")
            return "This phone's settings for your server are incomplete. Import a new pairing bundle on the Server screen."
        } catch {
            client = nil   // a Keychain that cannot be read now
        }
        switch await client?.sendSyncLog(body) ?? .noAnswer(.tls) {
        case .ok:
            log.note("upload", "sync log: sent, \(body.count) bytes, \(leftOut) lines left out")
            return "Sent. On your server, `cli ring diag` shows it."
        case .refused(let error):
            let status = error.status ?? 0
            log.note("upload", "sync log: refused, status \(status)")
            return Self.text(status: status, code: error.code)
        case .noAnswer(.tooLarge):
            log.note("upload", "sync log: the answer is too large")
            return "Your server gave no usable answer. `cli ring diag` on it shows whether the log came."
        case .noAnswer(let failure):
            log.note("upload", "sync log: no answer (\(failure))")
            return "No answer from your server (\(failure))."
        }
    }

    static func text(status: Int, code: String?) -> String {
        switch (status, code) {
        case (401, _), (403, _): return "Your server does not accept this phone's connection."
        case (404, _): return "Your server needs an update before it can take the sync log."
        case (429, "rate"): return "Your server takes no more logs just now. Try again later."
        case (429, "byte_budget"): return "Your server has taken all the data it accepts today. Try again tomorrow."
        case (500, _), (503, _): return "Your server could not store the log. Try again later."
        default: return "Your server did not take the log (\(status)\(code.map { " " + ServerError.label($0) } ?? ""))."
        }
    }
}
