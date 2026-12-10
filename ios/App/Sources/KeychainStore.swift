// KeychainStore: the phone's copy of the ring key, and the other secrets of the app (design v3 C "Where
// copies live", G5 "Keychain"). Every item is a generic password with
// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and is not synchronizable; no entitlement is needed
// (the default Keychain group).
//
// The Security framework is behind `KeychainBackend`, so the store's rules are tested with an in-memory
// backend; `SecItemBackend` is the thin real one and exists only on iOS.

import RingCore

#if canImport(Security)
import Foundation
import Security
#endif

/// One generic-password item. Accessibility and synchronisation are part of the item so that a backend
/// (and a test) sees exactly what is asked of the Keychain.
public struct KeychainItem: Equatable, Sendable {
    public enum Accessibility: Equatable, Sendable {
        /// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`: readable in the background after the first
        /// unlock, never restored onto another device.
        case afterFirstUnlockThisDeviceOnly
    }

    public var service: String
    public var account: String
    public var data: [UInt8]
    public var accessibility: Accessibility
    public var synchronizable: Bool

    public init(service: String, account: String, data: [UInt8],
                accessibility: Accessibility = .afterFirstUnlockThisDeviceOnly, synchronizable: Bool = false) {
        self.service = service
        self.account = account
        self.data = data
        self.accessibility = accessibility
        self.synchronizable = synchronizable
    }
}

public enum KeychainError: Error, Equatable, KeyStoreError {
    /// `add` found an item with the same service and account.
    case duplicate
    /// `update` found no item.
    case missing
    /// Any other status of the Security framework (an `OSStatus`).
    case status(Int32)
    /// The service or account is empty.
    case emptyName
    /// A ring key that is not exactly 16 bytes was offered, or was found stored.
    case keyLength
    /// The random source failed or returned something other than 16 bytes.
    case random

    /// `keyLength`: the stored item is no key (RingCore's `KeyStoreError`, WP-P ruling E).
    public var wrongKeyLength: Bool { self == .keyLength }
}

/// The four operations the store needs, in the shape of `SecItemAdd`, `SecItemCopyMatching`,
/// `SecItemUpdate` and `SecItemDelete`.
public protocol KeychainBackend: Sendable {
    /// Throws `KeychainError.duplicate` when the item exists.
    func add(_ item: KeychainItem) throws
    /// Nil when there is no such item.
    func copy(service: String, account: String) throws -> [UInt8]?
    /// Replaces the data and the attributes of an existing item. Throws `KeychainError.missing` when there is none.
    func update(_ item: KeychainItem) throws
    /// Deleting an item that does not exist is not an error.
    func delete(service: String, account: String) throws
}

/// Cryptographically secure random bytes.
public protocol RandomSource: Sendable {
    func bytes(count: Int) throws -> [UInt8]
}

/// `SecRandomCopyBytes` on Apple platforms (design v3 C: "mint 16 bytes with `SecRandomCopyBytes`");
/// the system generator elsewhere.
public struct SystemRandomSource: RandomSource {
    public init() {}

    public func bytes(count: Int) throws -> [UInt8] {
        #if canImport(Security)
        var out = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &out)
        guard status == errSecSuccess else { throw KeychainError.random }
        return out
        #else
        var generator = SystemRandomNumberGenerator()
        return (0 ..< count).map { _ in UInt8.random(in: UInt8.min ... UInt8.max, using: &generator) }
        #endif
    }
}

public struct KeychainStore: KeyStore {
    /// The service of the ring key; the account is the ring's serial (design v3 C).
    public static let ringKeyService = "ring-key"
    public static let keyLength = 16

    private let backend: KeychainBackend
    private let random: RandomSource

    public init(backend: KeychainBackend, random: RandomSource = SystemRandomSource()) {
        self.backend = backend
        self.random = random
    }

    #if canImport(Security) && os(iOS)
    /// The store over the real Keychain.
    public init() { self.init(backend: SecItemBackend()) }
    #endif

    // MARK: KeyStore

    /// The key stored for this ring, or nil. A stored value of another length is an error, never a key.
    public func key(serial: String) throws -> [UInt8]? {
        guard let stored = try read(service: Self.ringKeyService, account: serial) else { return nil }
        guard stored.count == Self.keyLength else { throw KeychainError.keyLength }
        return stored
    }

    /// Stores the key for this ring, replacing one already stored (the owner entering the escrowed key
    /// on a phone that held another one, design v3 C "Which key the app uses").
    public func store(key: [UInt8], serial: String) throws {
        guard key.count == Self.keyLength else { throw KeychainError.keyLength }
        try write(service: Self.ringKeyService, account: serial, data: key)
    }

    public func randomKey() throws -> [UInt8] {
        let key = try random.bytes(count: Self.keyLength)
        guard key.count == Self.keyLength else { throw KeychainError.random }
        return key
    }

    // MARK: Other secrets (the device token and the CA certificate of WP6b use these)

    public func read(service: String, account: String) throws -> [UInt8]? {
        guard !service.isEmpty, !account.isEmpty else { throw KeychainError.emptyName }
        return try backend.copy(service: service, account: account)
    }

    /// Adds the item, or replaces the data of the one that exists. Always this-device-only and not
    /// synchronizable; there is no way to ask for anything else.
    public func write(service: String, account: String, data: [UInt8]) throws {
        guard !service.isEmpty, !account.isEmpty else { throw KeychainError.emptyName }
        let item = KeychainItem(service: service, account: account, data: data)
        do {
            try backend.add(item)
        } catch KeychainError.duplicate {
            try backend.update(item)
        }
    }

    public func delete(service: String, account: String) throws {
        guard !service.isEmpty, !account.isEmpty else { throw KeychainError.emptyName }
        try backend.delete(service: service, account: account)
    }
}

// iOS only: on macOS only `swift test` builds this, as the owner, where it would reach their real Keychain.
#if canImport(Security) && os(iOS)
/// The real Keychain. Thin: each method is one Security call.
public struct SecItemBackend: KeychainBackend {
    public init() {}

    private func identity(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            // Only items that are not synchronizable are ever matched, written or deleted.
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    private func accessible(_ accessibility: KeychainItem.Accessibility) -> CFString {
        switch accessibility {
        case .afterFirstUnlockThisDeviceOnly: return kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
    }

    public func add(_ item: KeychainItem) throws {
        // The backend cannot make a synchronizable item, whatever it is handed.
        guard !item.synchronizable else { throw KeychainError.status(errSecParam) }
        var attributes = identity(service: item.service, account: item.account)
        attributes[kSecAttrAccessible as String] = accessible(item.accessibility)
        attributes[kSecValueData as String] = Data(item.data)
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem { throw KeychainError.duplicate }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }

    public func copy(service: String, account: String) throws -> [UInt8]? {
        var query = identity(service: service, account: account)
        query[kSecReturnData as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError.status(status) }
        return [UInt8](data)
    }

    public func update(_ item: KeychainItem) throws {
        guard !item.synchronizable else { throw KeychainError.status(errSecParam) }
        let changes: [String: Any] = [
            kSecValueData as String: Data(item.data),
            kSecAttrAccessible as String: accessible(item.accessibility),
        ]
        let status = SecItemUpdate(identity(service: item.service, account: item.account) as CFDictionary,
                                   changes as CFDictionary)
        if status == errSecItemNotFound { throw KeychainError.missing }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }

    public func delete(service: String, account: String) throws {
        let status = SecItemDelete(identity(service: service, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
    }
}
#endif
