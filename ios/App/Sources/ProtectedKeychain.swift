// Keychain items only the owner opens: Face ID or the passcode at each read (`.userPresence`), only on a phone with a
// passcode and never on another device or in a backup (`WhenPasscodeSetThisDeviceOnly`). iOS deletes them when the
// passcode is turned off. KeychainStore's items are the opposite, readable in the background, and share no code path
// with these.
//
// The Security framework is behind `ProtectedKeychain`, as in KeychainStore.swift; `SecProtectedKeychain` is the thin
// real one and exists only on iOS.

import RingCore

#if canImport(Security) && canImport(LocalAuthentication) && os(iOS)
import Foundation
import LocalAuthentication
import Security
#endif

public protocol ProtectedKeychain: Sendable {
    /// Whether there is such an item. Never asks the owner.
    func contains(service: String, account: String) throws -> Bool
    /// Nil when there is no such item. `proof`: the owner has just passed, and is not asked again.
    func read(service: String, account: String, proof: OwnerProof) throws -> [UInt8]?
    /// Throws when the item exists, when this phone has no passcode, and while it is locked.
    func add(service: String, account: String, data: [UInt8]) throws
    /// Every item of the service; none is not an error. Never asks the owner.
    func deleteAll(service: String) throws
}

#if canImport(Security) && canImport(LocalAuthentication) && os(iOS)
public struct SecProtectedKeychain: ProtectedKeychain {
    public init() {}

    private func items(service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    private func item(service: String, account: String) -> [String: Any] {
        var query = items(service: service)
        query[kSecAttrAccount as String] = account
        return query
    }

    public func contains(service: String, account: String) throws -> Bool {
        let silent = LAContext()
        silent.interactionNotAllowed = true
        var query = item(service: service, account: account)
        query[kSecUseAuthenticationContext as String] = silent
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        switch status {
        case errSecSuccess, errSecInteractionNotAllowed: return true   // the second: there is one, and it would ask
        case errSecItemNotFound: return false
        default: throw KeychainError.status(status)
        }
    }

    public func read(service: String, account: String, proof: OwnerProof) throws -> [UInt8]? {
        guard let proof = proof as? LAOwnerProof else { throw KeychainError.status(errSecParam) }
        return try read(service: service, account: account, context: proof.context)
    }

    func read(service: String, account: String, context: LAContext) throws -> [UInt8]? {
        var query = item(service: service, account: account)
        query[kSecUseAuthenticationContext as String] = context
        query[kSecReturnData as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError.status(status) }
        return [UInt8](data)
    }

    public func add(service: String, account: String, data: [UInt8]) throws {
        guard let access = SecAccessControlCreateWithFlags(kCFAllocatorDefault, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                                                           .userPresence, nil)
        else { throw KeychainError.status(errSecParam) }
        var attributes = item(service: service, account: account)
        attributes[kSecAttrAccessControl as String] = access
        attributes[kSecValueData as String] = Data(data)
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem { throw KeychainError.duplicate }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }

    public func deleteAll(service: String) throws {
        let status = SecItemDelete(items(service: service) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
    }
}
#endif
