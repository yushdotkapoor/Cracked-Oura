// The dashboard token's store (KeychainDashboardTokens) over a fake Keychain and a scripted owner: who gets the token
// back, what a token of another connection comes to, and what the iOS-only code asks of the Keychain.

import Foundation
import XCTest
@testable import OuraRing
import RingCore

/// The device name of `BundleParts`, and the connection `useServer()` puts in force.
let testDevice = "phone-1"
let testConnection = DashboardConnection(device: testDevice, address: testAddress, caDER: BundleParts().caDER,
                                         certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: 9))

final class FakeOwnerProof: OwnerProof {}

/// The protected items, by account; `read` takes only a proof the fake owner gave.
final class FakeProtectedKeychain: ProtectedKeychain, @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [String: [UInt8]] = [:]
    private var _adds = 0, _reads = 0
    var unreadable = false, failsToAdd = false, failsToDelete = false
    /// Runs after a search that found nothing, before its answer is out.
    var onNotFound: (() -> Void)?
    /// Runs after a read, before its answer is out.
    var onRead: (() -> Void)?

    var items: [String: [UInt8]] {
        get { lock.withLock { _items } }
        set { lock.withLock { _items = newValue } }
    }
    var adds: Int { lock.withLock { _adds } }
    var reads: Int { lock.withLock { _reads } }

    func contains(service: String, account: String) throws -> Bool {
        XCTAssertEqual(service, "dashboard-token")
        if unreadable { throw KeychainError.status(-25291) }
        if items[account] != nil { return true }
        onNotFound?()
        return false
    }

    func read(service: String, account: String, proof: OwnerProof) throws -> [UInt8]? {
        XCTAssertEqual(service, "dashboard-token")
        XCTAssertTrue(proof is FakeOwnerProof)
        defer { onRead?() }
        return lock.withLock {
            _reads += 1
            return _items[account]
        }
    }

    func add(service: String, account: String, data: [UInt8]) throws {
        XCTAssertEqual(service, "dashboard-token")
        try lock.withLock {
            _adds += 1
            if failsToAdd { throw KeychainError.status(-25308) }
            guard _items[account] == nil else { throw KeychainError.duplicate }
            _items[account] = data
        }
    }

    func deleteAll(service: String) throws {
        XCTAssertEqual(service, "dashboard-token")
        if failsToDelete { throw KeychainError.status(-25308) }
        items = [:]
    }
}

final class FakeOwner: OwnerAuthentication, @unchecked Sendable {
    private let lock = NSLock()
    private var _asked = 0
    private var waiting: CheckedContinuation<Void, Never>?
    var refuses = false, holds = false, hasPasscode = true

    var asked: Int { lock.withLock { _asked } }
    var isWaiting: Bool { lock.withLock { waiting != nil } }
    func passcodeIsSet() -> Bool { hasPasscode }
    func ask(_ reason: String) async -> OwnerCheck {
        XCTAssertEqual(reason, "Show your dashboard")
        lock.withLock { _asked += 1 }
        if holds { await withCheckedContinuation { c in lock.withLock { waiting = c } } }
        return !hasPasscode ? .passcodeNotSet : refuses ? .refused : .passed(FakeOwnerProof())
    }
    func release() {
        lock.withLock {
            defer { waiting = nil }
            return waiting
        }?.resume()
    }
}

/// The app's store over the two, as the model's tests script it.
final class OwnedTokens: DashboardTokenStore, @unchecked Sendable {
    let keychain = FakeProtectedKeychain(), owner = FakeOwner()
    let store: KeychainDashboardTokens

    init(_ token: DashboardToken?) {
        store = KeychainDashboardTokens(keychain: keychain, owner: owner, digest: CryptoKitDigest())
        if let token { keychain.items = [store.account(of: testConnection): store.binding(to: testConnection) + Array(token.value.utf8)] }
    }

    /// The tokens in the Keychain.
    var kept: [DashboardToken] { keychain.items.values.compactMap { DashboardToken(String(decoding: $0.dropFirst(32), as: UTF8.self)) } }
    /// How often the owner was asked, and a token was to be stored.
    var asked: Int { owner.asked }
    var stores: Int { keychain.adds }
    var isWaiting: Bool { owner.isWaiting }
    func release() { owner.release() }
    var refuses: Bool { get { owner.refuses } set { owner.refuses = newValue } }
    var holds: Bool { get { owner.holds } set { owner.holds = newValue } }
    var hasPasscode: Bool { get { owner.hasPasscode } set { owner.hasPasscode = newValue } }
    var unreadable: Bool { get { keychain.unreadable } set { keychain.unreadable = newValue } }
    var failsToStore: Bool { get { keychain.failsToAdd } set { keychain.failsToAdd = newValue } }

    func canStore() -> Bool { store.canStore() }
    func hasToken(for connection: DashboardConnection) throws -> Bool { try store.hasToken(for: connection) }
    func read(for connection: DashboardConnection) async throws -> DashboardToken? { try await store.read(for: connection) }
    func store(_ token: DashboardToken, for connection: DashboardConnection, while isInForce: () -> Bool) throws {
        try store.store(token, for: connection, while: isInForce)
    }
    func store(_ token: DashboardToken, for connection: DashboardConnection) throws { try store(token, for: connection) { true } }
    func deleteOthers(than connection: DashboardConnection) throws { try store.deleteOthers(than: connection) }
}

final class DashboardTokensTests: XCTestCase {
    private static func connection(_ device: String = testDevice, _ address: String = testAddress.baseURL, ca: [UInt8] = testConnection.caDER,
                                   certificate: [UInt8] = testConnection.certificateDER) -> DashboardConnection {
        DashboardConnection(device: device, address: ServerAddress.parse(address)!, caDER: ca, certificateDER: certificate)
    }

    /// Each value of the connection, changed alone.
    private static let others: [(String, DashboardConnection)] = [
        ("host", connection(testDevice, "https://other.example.test:27443")), ("port", connection(testDevice, "https://ring.example.test:27444")),
        ("CA", connection(ca: [1, 2, 3])), ("certificate", connection(certificate: [1, 2, 3])), ("name", connection("phone-2")),
    ]

    func testTheTokenComesBackAfterTheOwnerPassed() async throws {
        let tokens = OwnedTokens(nil)
        XCTAssertFalse(try tokens.hasToken(for: testConnection))
        try tokens.store(testDashboardToken, for: testConnection)
        XCTAssertTrue(try tokens.hasToken(for: testConnection))
        XCTAssertEqual(tokens.asked, 0, "neither storing nor finding asks")
        for times in 1 ... 2 {
            let read = try await tokens.read(for: testConnection)
            XCTAssertEqual(read, testDashboardToken)
            XCTAssertEqual(tokens.asked, times, "each read asks anew")
        }
    }

    /// A token of another connection is not given out, and is deleted once that one is in force, without the owner: no
    /// import back brings it again.
    func testATokenOfAnotherConnectionIsDeleted() async throws {
        for (what, other) in Self.others {
            let tokens = OwnedTokens(testDashboardToken)
            let read = try await tokens.read(for: other)
            XCTAssertNil(read, what)
            XCTAssertEqual(tokens.asked, 1)
            try tokens.deleteOthers(than: testConnection)
            XCTAssertEqual(tokens.kept, [testDashboardToken], what)
            try tokens.deleteOthers(than: other)
            XCTAssertEqual(tokens.keychain.items, [:], what)
            XCTAssertFalse(try tokens.hasToken(for: testConnection), what)
            XCTAssertEqual(tokens.asked, 1, "no owner for it")
        }
    }

    /// The connection sealed with the token is compared too, should an item of another one ever have this account.
    func testTheSealedConnectionIsComparedToo() async throws {
        for (what, other) in Self.others {
            let tokens = OwnedTokens(nil)
            tokens.keychain.items = [tokens.store.account(of: testConnection): tokens.store.binding(to: other) + Array(testDashboardTokenText.utf8)]
            XCTAssertTrue(try tokens.hasToken(for: testConnection))
            let read = try await tokens.read(for: testConnection)
            XCTAssertNil(read, what)
            XCTAssertEqual(tokens.keychain.items, [:], what)
        }
    }

    /// Audit M2: a save and a new bundle go in one order. The save that has found its connection in force ends before the
    /// deletion begins, which then finds it; the one that comes after finds the new connection in force.
    func testASaveAndANewBundleGoInOneOrder() async throws {
        let tokens = OwnedTokens(nil), other = Self.others[0].1
        let deleted = ResultFlag()
        try tokens.store(testDashboardToken, for: testConnection) {
            Thread.detachNewThread {
                try? tokens.deleteOthers(than: other)
                deleted.set()
            }
            Thread.sleep(forTimeInterval: 0.1)
            return true
        }
        await waitUntil("the deletion") { deleted.isSet }
        XCTAssertEqual(tokens.keychain.items, [:])
        XCTAssertThrowsError(try tokens.store(testDashboardToken, for: testConnection) { false })
        XCTAssertEqual(tokens.keychain.items, [:])
    }

    /// Audit m1: looking whether there is a token deletes nothing, and a read deletes only what it has read: a token kept
    /// meanwhile stays.
    func testOnlyWhatWasReadIsDeleted() async throws {
        let tokens = OwnedTokens(testDashboardToken)
        XCTAssertFalse(try tokens.hasToken(for: Self.others[0].1))
        XCTAssertEqual(tokens.kept, [testDashboardToken])
        tokens.keychain.items = [tokens.store.account(of: testConnection): [1]]
        let saved = ResultFlag()
        tokens.keychain.onRead = {
            Thread.detachNewThread {
                try? tokens.store(testDashboardToken, for: testConnection)
                saved.set()
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        let read = try await tokens.read(for: testConnection)
        XCTAssertNil(read)
        await waitUntil("the save") { saved.isSet }
        XCTAssertEqual(tokens.kept, [testDashboardToken])
    }

    /// When it cannot be deleted it is still not given out.
    func testATokenThatCannotBeDeletedIsNotGivenOut() async throws {
        let tokens = OwnedTokens(testDashboardToken)
        tokens.keychain.failsToDelete = true
        for (what, other) in Self.others.dropLast() {
            do {
                let read = try await tokens.read(for: other)
                XCTAssertNil(read, what)
            } catch {}
        }
        XCTAssertThrowsError(try tokens.deleteOthers(than: Self.connection("phone-2")))
        let read = try await tokens.read(for: testConnection)
        XCTAssertEqual(read, testDashboardToken)
    }

    func testWhatIsNotATokenIsDeleted() async throws {
        for odd in [[], [1], Array(repeating: 0, count: 32), Array(testDashboardTokenText.utf8)] as [[UInt8]] {
            let tokens = OwnedTokens(nil)
            tokens.keychain.items = [tokens.store.account(of: testConnection): odd]
            let read = try await tokens.read(for: testConnection)
            XCTAssertNil(read)
            XCTAssertEqual(tokens.keychain.items, [:])
        }
        let tokens = OwnedTokens(nil)
        tokens.keychain.items = [tokens.store.account(of: testConnection): tokens.store.binding(to: testConnection) + Array(testTokenText.utf8)]
        let ring = try await tokens.read(for: testConnection)
        XCTAssertNil(ring, "a ring token is not a dashboard token")
    }

    /// The Keychain is not read before the owner has passed, and nothing is deleted.
    func testWithoutTheOwnerNothingIsRead() async throws {
        for hasPasscode in [true, false] {
            let tokens = OwnedTokens(testDashboardToken)
            tokens.refuses = true
            tokens.hasPasscode = hasPasscode
            XCTAssertEqual(tokens.canStore(), hasPasscode)
            do {
                _ = try await tokens.read(for: testConnection)
                XCTFail("given out")
            } catch {}
            XCTAssertEqual(tokens.keychain.reads, 0)
            XCTAssertEqual(tokens.kept, [testDashboardToken])
        }
    }

    func testStoringReplacesEveryOther() async throws {
        let tokens = OwnedTokens(testDashboardToken)
        tokens.keychain.items["old-phone"] = [1, 2, 3]
        let newer = try XCTUnwrap(DashboardToken("cod1_89abcdef_" + String(repeating: "C", count: 43)))
        try tokens.store(newer, for: Self.others[0].1)
        XCTAssertEqual(tokens.kept, [newer])
        XCTAssertEqual(tokens.keychain.items.count, 1)
        let read = try await tokens.read(for: Self.others[0].1)
        XCTAssertEqual(read, newer)
        // A phone that is locked (an answer that came late) or has no passcode.
        tokens.failsToStore = true
        XCTAssertThrowsError(try tokens.store(newer, for: testConnection))
        XCTAssertEqual(tokens.kept, [])
    }

    /// One wrong byte of the 32, wherever it is, is another connection.
    func testEveryByteOfTheBindingCounts() async throws {
        for index in 0 ..< 32 {
            let tokens = OwnedTokens(testDashboardToken)
            tokens.keychain.items[tokens.store.account(of: testConnection)]![index] ^= 1
            let read = try await tokens.read(for: testConnection)
            XCTAssertNil(read, "byte \(index)")
            XCTAssertEqual(tokens.keychain.items, [:])
        }
    }

    /// Two connections whose values would run together into the same bytes are still two.
    func testTheBindingKeepsTheValuesApart() {
        let store = OwnedTokens(nil).store
        let one = store.binding(to: Self.connection(ca: [1, 2], certificate: [3])), two = store.binding(to: Self.connection(ca: [1], certificate: [2, 3]))
        XCTAssertNotEqual(one, two)
        XCTAssertNotEqual(one, store.binding(to: Self.connection(ca: [3], certificate: [1, 2])))
        XCTAssertEqual(one.count, 32)
        // Every value counts by itself, the name too, which is also the item's account.
        XCTAssertEqual(Set(([testConnection] + Self.others.map(\.1)).map(store.binding)).count, Self.others.count + 1)
    }

    /// The iOS-only code neither builds nor runs here: what it asks of the Keychain and of the owner, by its text.
    func testTheRealStoreAsksForTheProtectionOfTheDesign() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        func code(_ name: String) throws -> String {
            let url = sources.appendingPathComponent(name)
            guard FileManager.default.isReadableFile(atPath: url.path) else { throw XCTSkip("the app's sources are not readable here: \(url.path)") }
            return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.hasPrefix("//") }.map { $0.components(separatedBy: "   //")[0] }.joined(separator: " ")
        }
        func count(_ text: String, in code: String) -> Int { code.components(separatedBy: text).count - 1 }
        let keychain = try code("ProtectedKeychain.swift")
        XCTAssertEqual(count("SecAccessControlCreateWithFlags(kCFAllocatorDefault, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, nil)",
                             in: keychain), 1)
        XCTAssertEqual(count("kSecAttrAccessible", in: keychain), 1, "no other accessibility")
        XCTAssertEqual(count("attributes[kSecAttrAccessControl as String] = access", in: keychain), 1)
        XCTAssertEqual(count("kSecAttrSynchronizable as String: kCFBooleanFalse as Any", in: keychain), 1)
        XCTAssertEqual(count("kSecAttrAccessGroup", in: keychain), 0)
        XCTAssertEqual(count("SecItemUpdate", in: keychain), 0)
        XCTAssertEqual(count("silent.interactionNotAllowed = true", in: keychain), 1)
        // Every query names the class, the service and, but for deleteAll, the account: without the service deleteAll would
        // erase the ring key and the server's credentials. A search that fails is never "there is none", which deletes the
        // token: it throws. The read goes with the context the owner has passed.
        for expected in [
            "[ kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, "
                + "kSecAttrSynchronizable as String: kCFBooleanFalse as Any, ]",
            "var query = items(service: service) query[kSecAttrAccount as String] = account return query",
            "let silent = LAContext() silent.interactionNotAllowed = true var query = item(service: service, account: account) "
                + "query[kSecUseAuthenticationContext as String] = silent let status = SecItemCopyMatching(query as CFDictionary, nil) "
                + "switch status { case errSecSuccess, errSecInteractionNotAllowed: return true case errSecItemNotFound: return false "
                + "default: throw KeychainError.status(status) }",
            "guard let proof = proof as? LAOwnerProof else { throw KeychainError.status(errSecParam) } "
                + "return try read(service: service, account: account, context: proof.context)",
            "var query = item(service: service, account: account) query[kSecUseAuthenticationContext as String] = context "
                + "query[kSecReturnData as String]",
            "if status == errSecItemNotFound { return nil } guard status == errSecSuccess, let data = result as? Data "
                + "else { throw KeychainError.status(status) }",
            "let status = SecItemDelete(items(service: service) as CFDictionary)",
        ] {
            XCTAssertEqual(count(expected, in: keychain), 1, "ProtectedKeychain.swift lacks: \(expected)")
        }
        XCTAssertEqual(count("SecItemDelete", in: keychain), 1)
        let owner = try code("OwnerAuthentication.swift")
        // A new context for each question, and only "passed" passes.
        XCTAssertEqual(count("let proof = LAOwnerProof(LAContext())", in: owner), 1)
        XCTAssertEqual(count("proof.context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { passed, error in "
                                 + "if passed { answered.resume(returning: .passed(proof)) } "
                                 + "else if let error = error as? LAError, error.code == .passcodeNotSet { answered.resume(returning: .passcodeNotSet) } "
                                 + "else { answered.resume(returning: .refused) } }", in: owner), 1)
        XCTAssertEqual(count(".deviceOwnerAuthentication,", in: owner), 2)
        XCTAssertEqual(count("deviceOwnerAuthenticationWithBiometrics", in: owner), 0, "the passcode is the fallback")
    }
}
