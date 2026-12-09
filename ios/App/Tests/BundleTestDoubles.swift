// Test doubles for the bundle import: PKCS#12, the Keychain's identities, the connections and the owner.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

// MARK: - PKCS#12, Keychain, connections, the owner

struct FakePKCS12: PKCS12Importing {
    let passphrase: String
    let identity: FakeIdentity
    var failure: PKCS12Error?

    func importIdentity(p12: [UInt8], passphrase: String) throws -> ClientIdentity {
        if let failure { throw failure }
        guard passphrase == self.passphrase else { throw PKCS12Error.wrongPassphrase }
        return identity
    }
}

final class FakeIdentityKeychain: IdentityKeychain, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: ClientIdentity] = [:]
    var failAdd = false
    var failDelete = false
    /// `add` succeeds but keeps nothing, so a lookup by the label finds nothing (an identity the Keychain
    /// stored under another label, or not at all).
    var loseAdds = false

    var labels: Set<String> { lock.withLock { Set(items.keys) } }

    func add(_ identity: ClientIdentity, label: String) throws {
        try lock.withLock {
            if failAdd { throw KeychainError.status(-25299) }
            if loseAdds { return }
            items[label] = identity
        }
    }

    func identity(label: String) throws -> ClientIdentity? { lock.withLock { items[label] } }

    func delete(label: String) throws {
        try lock.withLock {
            if failDelete { throw KeychainError.status(-25300) }
            items[label] = nil
        }
    }
}

final class FakeConnections: ConnectionFactory, @unchecked Sendable {
    private let lock = NSLock()
    let transport: HTTPTransport?
    private var _made: [(address: ServerAddress, caDER: [UInt8], certificate: [UInt8])] = []
    init(_ transport: HTTPTransport?) { self.transport = transport }
    var made: [(address: ServerAddress, caDER: [UInt8], certificate: [UInt8])] { lock.withLock { _made } }

    func transport(address: ServerAddress, caDER: [UInt8], identity: ClientIdentity) -> HTTPTransport? {
        lock.withLock { _made.append((address, caDER, identity.certificateDER)) }
        return transport
    }
}

final class FakeConfirmer: HostConfirming, @unchecked Sendable {
    private let lock = NSLock()
    let answer: Bool
    private var _hosts: [String] = []
    init(_ answer: Bool) { self.answer = answer }
    var hosts: [String] { lock.withLock { _hosts } }
    func confirm(host: String) async -> Bool {
        lock.withLock { _hosts.append(host) }
        return answer
    }
}

/// Records each folder it is asked to exclude from backup, with what the folder held at that moment.
final class FakeBackupExclusion: BackupExcluding, @unchecked Sendable {
    private let lock = NSLock()
    private var _fail = false
    private var _excluded: [(url: URL, contents: [String])] = []

    var fail: Bool {
        get { lock.withLock { _fail } }
        set { lock.withLock { _fail = newValue } }
    }

    var excluded: [(url: URL, contents: [String])] { lock.withLock { _excluded } }

    struct Failure: Error {}

    func excludeFromBackup(_ directory: URL) throws {
        try lock.withLock {
            if _fail { throw Failure() }
            _excluded.append((directory, (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []))
        }
    }
}

// MARK: - The upload pause, a failing Keychain, a made-up bundle

final class PauseClearer: UploadPauseClearing, @unchecked Sendable {
    private let lock = NSLock()
    private var _clears = 0
    var fail = false
    var clears: Int { lock.withLock { _clears } }
    func clearUploadPause() throws {
        try lock.withLock {
            if fail { throw KeychainError.status(-1) }
            _clears += 1
        }
    }
}

/// A Keychain whose `failAt`-th change (add, update or delete, counted from 1) fails, as a crash there would.
final class FailingKeychain: KeychainBackend, @unchecked Sendable {
    let inner = InMemoryKeychain()
    private let lock = NSLock()
    private var changes = 0
    var failAt: Int?
    /// Fails a change when it returns true for the change's service and account ("add", "update" or
    /// "delete" first).
    var failWhen: ((String, String, String) -> Bool)?
    /// Stores this instead of what is written to a service (a Keychain that gives back other bytes).
    var replaceWritesTo: [String: [UInt8]] = [:]

    var changeCount: Int { lock.withLock { changes } }

    private func change(_ operation: String, _ service: String, _ account: String) throws {
        try lock.withLock {
            changes += 1
            if changes == failAt || failWhen?(operation, service, account) == true { throw KeychainError.status(-25293) }
        }
    }

    private func replaced(_ item: KeychainItem) -> KeychainItem {
        var item = item
        if let data = lock.withLock({ replaceWritesTo[item.service] }) { item.data = data }
        return item
    }

    func add(_ item: KeychainItem) throws {
        try change("add", item.service, item.account)
        try inner.add(replaced(item))
    }

    func copy(service: String, account: String) throws -> [UInt8]? { try inner.copy(service: service, account: account) }

    func update(_ item: KeychainItem) throws {
        try change("update", item.service, item.account)
        try inner.update(replaced(item))
    }

    func delete(service: String, account: String) throws {
        try change("delete", service, account)
        try inner.delete(service: service, account: account)
    }
}

/// The made-up contents of a bundle.
struct BundleParts {
    var name = "phone-1"
    var baseURL = "https://ring.example.test:27443"
    var caDER = madeUpCertificate(notAfter: "360101000000Z", seed: 7)
    var p12: [UInt8] = [0x30, 0x82, 0x01, 0x00] + pattern(256)
    var token = testTokenText

    /// The bundle as `cli ring add-device` writes it: `json.dumps` of the six keys, then a newline.
    var text: String {
        "{\"v\": 1, \"name\": \"\(name)\", \"base_url\": \"\(baseURL)\", "
            + "\"ca_der_b64\": \"\(Data(caDER).base64EncodedString())\", "
            + "\"p12_b64\": \"\(Data(p12).base64EncodedString())\", \"token\": \"\(token)\"}\n"
    }

    var bytes: [UInt8] { Array(text.utf8) }
}

func bytesContain(_ haystack: [UInt8], _ needle: some Collection<UInt8>) -> Bool {
    let needle = Array(needle)
    guard !needle.isEmpty, haystack.count >= needle.count else { return false }
    for start in 0 ... haystack.count - needle.count where haystack[start] == needle[0] {
        if Array(haystack[start ..< start + needle.count]) == needle { return true }
    }
    return false
}
