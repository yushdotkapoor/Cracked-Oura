// The server screen as data: a pairing bundle received by "Open in" is held (`BundleHolding.take`), the
// owner types its passphrase, confirms the server's host (B2 step 2, `HostConfirming`) and reads the
// import's outcome. Platform independent; ServerView draws it. The passphrase is passed through and never
// kept or logged.

import Foundation
import RingCore

/// `HostConfirming` as a question on the server screen.
public final class HostQuestion: HostConfirming, @unchecked Sendable {
    private let lock = NSLock()
    private var open: (host: String, answer: CheckedContinuation<Bool, Never>)?
    private var changed: @Sendable () -> Void = {}

    public init() {}

    func onChange(_ body: @escaping @Sendable () -> Void) { lock.withLock { changed = body } }

    /// The host being asked about.
    public var host: String? { lock.withLock { open?.host } }

    public func confirm(host: String) async -> Bool {
        let notify = lock.withLock { changed }
        let answer = await withCheckedContinuation { (answer: CheckedContinuation<Bool, Never>) in
            let earlier: CheckedContinuation<Bool, Never>? = lock.withLock {
                defer { open = (host, answer) }
                return open?.answer
            }
            earlier?.resume(returning: false)   // one import at a time: never more than one open
            notify()
        }
        notify()
        return answer
    }

    /// The owner's answer; false when no question is open.
    @discardableResult
    public func answer(_ yes: Bool) -> Bool {
        let open: CheckedContinuation<Bool, Never>? = lock.withLock {
            defer { self.open = nil }
            return self.open?.answer
        }
        open?.resume(returning: yes)
        return open != nil
    }
}

public final class ServerModel: @unchecked Sendable {
    private let importer: BundleImporter
    private let holding: BundleHolding?
    public let hosts: HostQuestion
    private let imported: @Sendable () async -> Void
    private let lock = NSLock()
    private var importing = false
    private var said: String?
    private var changed: @Sendable () -> Void = {}

    /// `imported` runs once another server's credentials are in force (the dashboard drops what it has of the old one).
    public init(importer: BundleImporter, holding: BundleHolding?, hosts: HostQuestion, imported: @escaping @Sendable () async -> Void = {}) {
        self.imported = imported
        self.importer = importer
        self.holding = holding
        self.hosts = hosts
        hosts.onChange { [weak self] in self?.notify() }
    }

    public func onChange(_ body: @escaping @Sendable () -> Void) { lock.withLock { changed = body } }

    private func notify() { lock.withLock { changed }() }

    /// A bundle waits for its passphrase.
    public var bundleWaiting: Bool { holding?.waiting != nil }
    public var isImporting: Bool { lock.withLock { importing } }
    /// What the last action came to.
    public var message: String? { lock.withLock { said } }

    private func say(_ text: String?) {
        lock.withLock { said = text }
        notify()
    }

    /// A file the system opened the app with.
    public func receive(_ url: URL) {
        guard let holding else { return say("This phone cannot hold the bundle: the app's folder is not available.") }
        do {
            let taken = try holding.take(url)
            say(taken.originalRemoved ? "Bundle received. Type its passphrase."
                : "Bundle received. Type its passphrase. A copy in the Files app could not be deleted; it is deleted after the import.")
        } catch let error as BundleError {
            say(Self.text(.invalidBundle(error)))
        } catch {
            say("The bundle could not be kept on this phone. Open it again.")
        }
    }

    public func importBundle(passphrase: String) async {
        guard let url = holding?.waiting else { return say("No bundle is waiting. Open a pairing bundle with this app.") }
        let begun: Bool = lock.withLock {
            if importing { return false }
            importing = true
            return true
        }
        guard begun else { return }
        say("Importing…")
        let outcome = await importer.importBundle(at: url, passphrase: passphrase)
        lock.withLock { importing = false }
        say(Self.text(outcome))
        switch outcome {
        case .imported, .importedNotFinished: await imported()
        default: break
        }
    }

    /// Deletes the waiting bundle without importing it.
    public func discard() {
        guard let url = holding?.waiting else { return }
        say(importer.discard(at: url) ? "The bundle was deleted." : "The bundle could not be deleted now. Try again.")
    }

    static func text(_ outcome: BundleImportOutcome) -> String {
        switch outcome {
        case .imported(let host, true):
            return "This phone now uses your server at \(host). The bundle file was deleted."
        case .imported(let host, false):
            return "This phone now uses your server at \(host). A copy of the bundle file could not be deleted: delete it in the Files app."
        case .importedNotFinished(let host):
            return "This phone now uses your server at \(host). The import finishes when the app next starts, which deletes the bundle file."
        case .alreadyRunning:
            return "An import is already running."
        case .invalidBundle(let error):
            return "This file is not a usable pairing bundle (\(error))."
        case .wrongPassphrase:
            return "The passphrase is wrong. Type it again."
        case .unusableIdentity:
            return "The bundle's client certificate cannot be used. Make a new bundle on the server."
        case .identityNotFromCA:
            return "Not imported: the bundle's client certificate was not issued by its server's CA, or has expired. The file may have been altered. Make a new bundle on the server. Nothing changed."
        case .hostNotConfirmed:
            return "Not imported: the server was not confirmed. Nothing changed."
        case .serverRefused(let error):
            return "Not imported: the server refused the test call (\(error.status.map(String.init) ?? "no status")\(error.code.map { " " + ServerError.label($0) } ?? "")). Nothing changed."
        case .serverUnreachable(let failure):
            return "Not imported: the server did not answer the test call (\(failure)). Nothing changed."
        case .notStored:
            return "Not imported: the bundle could not be stored in the Keychain. The previous settings stay in force."
        }
    }
}
