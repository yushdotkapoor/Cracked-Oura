// The pairing bundle: reading it, keeping its credentials, and the import (design v3 B2; G5 "Keychain";
// amendment 1 A3-1, "clearUploadPause ... after a new bundle is imported").
//
// The bundle (`cli ring add-device --bundle-out`, backend/src/cli.py) is one JSON object with exactly the
// keys base_url, ca_der_b64, name, p12_b64, token and v. `PairingBundleParser` accepts exactly that and
// nothing else: the six keys once each, v = 1, an https address of host and port only, strict base64 of
// at most the CLI's own input limit (1 MiB decoded), DER that starts as the CLI requires, a well-formed
// token and device name. Every error names a field, never its content.
//
// The import, in this order (B2's steps, with a test call before the store as well as after it, so that
// nothing is stored unless the server accepted the new credentials, and nothing replaces the credentials
// in force unless what the Keychain holds works):
//
//   0. as soon as the app receives the file, `BundleHolding.take` moves it out of Documents/Inbox (or
//      tmp/*-Inbox) into a 0700 folder excluded from device backup; the import reads it from there;
//   1. read and check the file;
//   2. `SecPKCS12Import` with the typed passphrase (a wrong one is reported and nothing is stored);
//   3. the owner confirms the host;
//   4. `GET /api/ring/v1/status` over a session pinned to the bundle's CA and answering with the bundle's
//      identity; only a 200 with the status object continues;
//   5. store the token, the CA and the identity in the Keychain as a candidate (`CredentialStore.install`);
//      the credentials in force do not change;
//   6. read the candidate back from the Keychain, check it is the bundle's, build the client from what was
//      read, and repeat the status call;
//   7. only if that passes: put the candidate in force (`confirmCandidate`), clear the upload pause, delete
//      the bundle file and its inbox copies. If anything in steps 5 to 7 fails, the candidate is removed,
//      the previous credentials (or none) stay in force, the bundle stays on disk, and the failure is
//      reported.
//
// The passphrase is never stored. The p12 bytes and the identity are never written to a file: the
// identity goes to the Keychain only (as a Keychain identity, not as a p12), the token to the Keychain and
// the Authorization header only. Nothing here logs a secret, a host or a name.

import Foundation
import RingCore

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if canImport(Security)
import Security
#endif

// MARK: - The bundle

public enum BundleError: Error, Equatable, Sendable {
    /// The file could not be read, or is not a regular file.
    case unreadable
    /// Larger than `PairingBundleParser.maxFileBytes`.
    case tooLarge
    /// Not one flat JSON object of ASCII text (also: a byte-order mark, invalid UTF-8, trailing bytes,
    /// a nested value).
    case notJSON
    case duplicateKey
    /// A key that is not one of the six.
    case unknownKey
    case missingKey(String)
    case wrongType(String)
    /// `v` is not 1.
    case unsupportedVersion
    case badName
    /// `base_url` is not `https://host[:port]`.
    case badBaseURL
    case badBase64(String)
    /// Decodes to more than `PairingBundleParser.maxDecodedBytes`.
    case oversized(String)
    /// Not the DER the field must hold.
    case notDER(String)
    case badToken
}

/// A checked bundle. Its descriptions show the device name and host only.
public struct PairingBundle: Sendable, CustomStringConvertible, CustomReflectable {
    public let name: String
    public let address: ServerAddress
    public let caDER: [UInt8]
    let p12: [UInt8]
    let token: DeviceToken

    public var description: String { "PairingBundle(\(name), \(address.displayHost))" }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

public enum PairingBundleParser {
    public static let keys: Set<String> = ["v", "name", "base_url", "ca_der_b64", "p12_b64", "token"]
    /// The CLI's limit on each input file (`_BUNDLE_INPUT_LIMIT`, 1 MiB).
    public static let maxDecodedBytes = 1_048_576
    /// Two fields of 1,398,104 base64 characters and the rest of the object fit well under this.
    public static let maxFileBytes = 3 * 1_048_576

    /// The file's bytes. Only a regular file (not a symbolic link) of at most `maxFileBytes` is read.
    public static func read(fileAt url: URL) throws -> [UInt8] {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let handle = try? FileHandle(forReadingFrom: url) else { throw BundleError.unreadable }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxFileBytes + 1) else { throw BundleError.unreadable }
        guard data.count <= maxFileBytes else { throw BundleError.tooLarge }
        return [UInt8](data)
    }

    public static func parse(_ bytes: [UInt8]) throws -> PairingBundle {
        guard bytes.count <= maxFileBytes else { throw BundleError.tooLarge }
        let members: [(key: String, value: FlatJSON.Value)]
        do {
            members = try FlatJSON.parseObject(bytes)
        } catch FlatJSON.Failure.duplicateKey {
            throw BundleError.duplicateKey
        } catch {
            throw BundleError.notJSON
        }
        guard members.allSatisfy({ keys.contains($0.key) }) else { throw BundleError.unknownKey }
        var fields: [String: FlatJSON.Value] = [:]
        for member in members { fields[member.key] = member.value }
        for key in ["v", "name", "base_url", "ca_der_b64", "p12_b64", "token"] where fields[key] == nil {
            throw BundleError.missingKey(key)
        }
        guard case .integer(let version) = fields["v"] else { throw BundleError.wrongType("v") }
        func text(_ key: String) throws -> String {
            guard case .string(let value) = fields[key] else { throw BundleError.wrongType(key) }
            return value
        }
        let name = try text("name"), baseURL = try text("base_url"), caText = try text("ca_der_b64")
        let p12Text = try text("p12_b64"), tokenText = try text("token")
        guard version == 1 else { throw BundleError.unsupportedVersion }
        guard isDeviceName(name) else { throw BundleError.badName }
        guard let address = ServerAddress.parse(baseURL) else { throw BundleError.badBaseURL }
        let caDER = try decode(caText, field: "ca_der_b64")
        guard DER.isSingleSequence(caDER) else { throw BundleError.notDER("ca_der_b64") }
        let p12 = try decode(p12Text, field: "p12_b64")
        guard p12.first == 0x30 else { throw BundleError.notDER("p12_b64") }
        guard let token = DeviceToken(tokenText) else { throw BundleError.badToken }
        return PairingBundle(name: name, address: address, caDER: caDER, p12: p12, token: token)
    }

    /// `^[a-z0-9][a-z0-9-]{0,31}$`, the device names of design v3 B1.
    public static func isDeviceName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        func allowed(_ byte: UInt8) -> Bool { (0x30 ... 0x39).contains(byte) || (0x61 ... 0x7a).contains(byte) }
        guard (1 ... 32).contains(bytes.count), allowed(bytes[0]) else { return false }
        return bytes.dropFirst().allSatisfy { allowed($0) || $0 == UInt8(ascii: "-") }
    }

    private static func decode(_ text: String, field: String) throws -> [UInt8] {
        switch StrictBase64.decode(text, maxBytes: maxDecodedBytes) {
        case .bytes(let bytes): return bytes
        case .malformed: throw BundleError.badBase64(field)
        case .oversized: throw BundleError.oversized(field)
        }
    }
}

/// Standard base64 as Python's `b64encode` writes it: the alphabet A-Z a-z 0-9 + /, `=` padding to a
/// multiple of four, no whitespace, unused bits zero, not empty.
enum StrictBase64 {
    enum Result: Equatable {
        case bytes([UInt8]), malformed, oversized
    }

    static func decode(_ text: String, maxBytes: Int) -> Result {
        let input = Array(text.utf8)
        // Checked before decoding: the longest text of maxBytes bytes.
        guard input.count <= (maxBytes + 2) / 3 * 4 else { return .oversized }
        guard !input.isEmpty, input.count % 4 == 0 else { return .malformed }
        var padding = 0
        if input[input.count - 1] == UInt8(ascii: "=") { padding = input[input.count - 2] == UInt8(ascii: "=") ? 2 : 1 }
        var out: [UInt8] = []
        out.reserveCapacity(input.count / 4 * 3)
        var buffer: UInt32 = 0
        for (index, byte) in input.enumerated() {
            let value: UInt32
            switch byte {
            case 0x41 ... 0x5a: value = UInt32(byte - 0x41)
            case 0x61 ... 0x7a: value = UInt32(byte - 0x61 + 26)
            case 0x30 ... 0x39: value = UInt32(byte - 0x30 + 52)
            case UInt8(ascii: "+"): value = 62
            case UInt8(ascii: "/"): value = 63
            case UInt8(ascii: "=") where index >= input.count - padding: value = 0
            default: return .malformed
            }
            buffer = buffer << 6 | value
            if index % 4 == 3 {
                out += [UInt8(truncatingIfNeeded: buffer >> 16), UInt8(truncatingIfNeeded: buffer >> 8),
                        UInt8(truncatingIfNeeded: buffer)]
                buffer = 0
            }
        }
        // The bits that padding leaves unused must be zero, so that one text means one byte string.
        let last = Array(input.suffix(4))
        func sextet(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x41 ... 0x5a: return byte - 0x41
            case 0x61 ... 0x7a: return byte - 0x61 + 26
            case 0x30 ... 0x39: return byte - 0x30 + 52
            case UInt8(ascii: "+"): return 62
            case UInt8(ascii: "/"): return 63
            default: return nil
            }
        }
        if padding == 2, let s = sextet(last[1]), s & 0x0f != 0 { return .malformed }
        if padding == 1, let s = sextet(last[2]), s & 0x03 != 0 { return .malformed }
        out.removeLast(padding)
        guard out.count <= maxBytes else { return .oversized }
        return .bytes(out)
    }
}

/// A JSON object whose values are strings or integers (anything else reads as `.other`), with nothing
/// nested. Strict: ASCII only, every key once, nothing but whitespace after the object.
enum FlatJSON {
    enum Value: Equatable {
        case string(String), integer(Int), other
    }

    enum Failure: Error {
        case malformed, duplicateKey
    }

    static func parseObject(_ bytes: [UInt8]) throws -> [(key: String, value: Value)] {
        guard bytes.allSatisfy({ $0 < 0x80 }) else { throw Failure.malformed }
        var scanner = Scanner(bytes: bytes)
        scanner.skipSpace()
        try scanner.expect(UInt8(ascii: "{"))
        var members: [(key: String, value: Value)] = []
        var seen: Set<String> = []
        scanner.skipSpace()
        if scanner.peek() == UInt8(ascii: "}") {
            scanner.index += 1
        } else {
            while true {
                scanner.skipSpace()
                let key = try scanner.string()
                guard seen.insert(key).inserted else { throw Failure.duplicateKey }
                scanner.skipSpace()
                try scanner.expect(UInt8(ascii: ":"))
                scanner.skipSpace()
                members.append((key, try scanner.value()))
                scanner.skipSpace()
                if scanner.peek() == UInt8(ascii: ",") {
                    scanner.index += 1
                    continue
                }
                try scanner.expect(UInt8(ascii: "}"))
                break
            }
        }
        scanner.skipSpace()
        guard scanner.index == bytes.count else { throw Failure.malformed }
        return members
    }

    struct Scanner {
        let bytes: [UInt8]
        var index = 0

        func peek() -> UInt8? { index < bytes.count ? bytes[index] : nil }

        mutating func skipSpace() {
            while let byte = peek(), byte == 0x20 || byte == 0x09 || byte == 0x0a || byte == 0x0d { index += 1 }
        }

        mutating func expect(_ byte: UInt8) throws {
            guard peek() == byte else { throw Failure.malformed }
            index += 1
        }

        mutating func value() throws -> Value {
            guard let byte = peek() else { throw Failure.malformed }
            switch byte {
            case UInt8(ascii: "\""):
                return .string(try string())
            case UInt8(ascii: "-"), 0x30 ... 0x39:
                return try number()
            case UInt8(ascii: "t"):
                try literal("true")
                return .other
            case UInt8(ascii: "f"):
                try literal("false")
                return .other
            case UInt8(ascii: "n"):
                try literal("null")
                return .other
            default:
                throw Failure.malformed   // also `{` and `[`: nothing is nested in a bundle
            }
        }

        mutating func literal(_ word: String) throws {
            for byte in word.utf8 { try expect(byte) }
        }

        /// An integer `-?(0|[1-9][0-9]*)`; a fraction, an exponent or a value beyond `Int` reads as `.other`.
        mutating func number() throws -> Value {
            let start = index
            if peek() == UInt8(ascii: "-") { index += 1 }
            guard let first = peek(), (0x30 ... 0x39).contains(first) else { throw Failure.malformed }
            index += 1
            if first != 0x30 { while let byte = peek(), (0x30 ... 0x39).contains(byte) { index += 1 } }
            var integral = true
            if peek() == UInt8(ascii: ".") {
                integral = false
                index += 1
                try digits()
            }
            if peek() == UInt8(ascii: "e") || peek() == UInt8(ascii: "E") {
                integral = false
                index += 1
                if peek() == UInt8(ascii: "+") || peek() == UInt8(ascii: "-") { index += 1 }
                try digits()
            }
            if let byte = peek(), (0x30 ... 0x39).contains(byte) { throw Failure.malformed }  // a leading zero
            guard integral, let value = Int(String(decoding: bytes[start ..< index], as: UTF8.self)) else {
                return .other
            }
            return .integer(value)
        }

        mutating func digits() throws {
            guard let byte = peek(), (0x30 ... 0x39).contains(byte) else { throw Failure.malformed }
            while let byte = peek(), (0x30 ... 0x39).contains(byte) { index += 1 }
        }

        mutating func string() throws -> String {
            try expect(UInt8(ascii: "\""))
            var scalars = String.UnicodeScalarView()
            while true {
                guard let byte = peek() else { throw Failure.malformed }
                index += 1
                switch byte {
                case UInt8(ascii: "\""):
                    return String(scalars)
                case 0 ..< 0x20:
                    throw Failure.malformed
                case UInt8(ascii: "\\"):
                    guard let escape = peek() else { throw Failure.malformed }
                    index += 1
                    switch escape {
                    case UInt8(ascii: "\""): scalars.append("\"")
                    case UInt8(ascii: "\\"): scalars.append("\\")
                    case UInt8(ascii: "/"): scalars.append("/")
                    case UInt8(ascii: "b"): scalars.append("\u{08}")
                    case UInt8(ascii: "f"): scalars.append("\u{0c}")
                    case UInt8(ascii: "n"): scalars.append("\n")
                    case UInt8(ascii: "r"): scalars.append("\r")
                    case UInt8(ascii: "t"): scalars.append("\t")
                    case UInt8(ascii: "u"):
                        var code = try hex4()
                        if (0xd800 ... 0xdbff).contains(code) {
                            try expect(UInt8(ascii: "\\"))
                            try expect(UInt8(ascii: "u"))
                            let low = try hex4()
                            guard (0xdc00 ... 0xdfff).contains(low) else { throw Failure.malformed }
                            code = 0x10000 + (code - 0xd800) << 10 + (low - 0xdc00)
                        }
                        guard let scalar = Unicode.Scalar(code) else { throw Failure.malformed }   // a lone low half
                        scalars.append(scalar)
                    default:
                        throw Failure.malformed
                    }
                default:
                    scalars.append(Unicode.Scalar(byte))
                }
            }
        }

        mutating func hex4() throws -> UInt32 {
            var value: UInt32 = 0
            for _ in 0 ..< 4 {
                guard let byte = peek() else { throw Failure.malformed }
                index += 1
                let digit: UInt32
                switch byte {
                case 0x30 ... 0x39: digit = UInt32(byte - 0x30)
                case 0x61 ... 0x66: digit = UInt32(byte - 0x61 + 10)
                case 0x41 ... 0x46: digit = UInt32(byte - 0x41 + 10)
                default: throw Failure.malformed
                }
                value = value << 4 | digit
            }
            return value
        }
    }
}

// MARK: - The identity: PKCS#12 and the Keychain

public enum PKCS12Error: Error, Equatable, Sendable {
    case wrongPassphrase
    /// Not a PKCS#12 file the system can read.
    case notPKCS12
    /// The file holds no identity (a certificate with its private key).
    case noIdentity
    case failed(Int32)
}

public protocol PKCS12Importing: Sendable {
    /// The identity of the p12, in memory.
    func importIdentity(p12: [UInt8], passphrase: String) throws -> ClientIdentity
}

/// Where identities are kept: the Keychain, under a label.
public protocol IdentityKeychain: Sendable {
    /// Adds the identity under the label, this-device-only and readable after the first unlock. Adding
    /// the same identity under the same label again succeeds.
    func add(_ identity: ClientIdentity, label: String) throws
    func identity(label: String) throws -> ClientIdentity?
    /// Deleting what does not exist is not an error.
    func delete(label: String) throws
}

#if canImport(Security)
/// `SecPKCS12Import` [M 22]: 3DES/SHA1 PKCS#12 as oura-access.sh writes it.
public struct SecPKCS12Importer: PKCS12Importing {
    public init() {}

    public func importIdentity(p12: [UInt8], passphrase: String) throws -> ClientIdentity {
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: passphrase] as CFDictionary
        let status = SecPKCS12Import(Data(p12) as CFData, options, &items)
        switch status {
        case errSecSuccess: break
        case errSecAuthFailed, -25264: throw PKCS12Error.wrongPassphrase   // -25264: errSecPkcs12VerifyFailure
        case errSecDecode: throw PKCS12Error.notPKCS12
        default: throw PKCS12Error.failed(status)
        }
        guard let list = items as? [[String: Any]], let first = list.first,
              let value = first[kSecImportItemIdentity as String],
              CFGetTypeID(value as CFTypeRef) == SecIdentityGetTypeID(),
              let identity = SecClientIdentity(identity: value as! SecIdentity) else { throw PKCS12Error.noIdentity }
        return identity
    }
}

/// Identities in the Keychain, found by label (`kSecClassIdentity`, `kSecAttrLabel`).
public struct SecIdentityKeychain: IdentityKeychain {
    public init() {}

    public func add(_ identity: ClientIdentity, label: String) throws {
        guard let identity = identity as? SecClientIdentity else { throw KeychainError.status(errSecParam) }
        let attributes: [String: Any] = [
            kSecValueRef as String: identity.identity,
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem, try self.identity(label: label) != nil { return }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }

    public func identity(label: String) throws -> ClientIdentity? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecAttrLabel as String: label,
            kSecReturnRef as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let result, CFGetTypeID(result) == SecIdentityGetTypeID() else {
            throw KeychainError.status(status)
        }
        return SecClientIdentity(identity: result as! SecIdentity)
    }

    public func delete(label: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassIdentity, kSecAttrLabel as String: label]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
    }
}
#endif

// MARK: - The stored credentials

/// What the app needs to reach its server: read from the Keychain, held in memory.
public struct ServerCredentials: Sendable, CustomStringConvertible {
    public let deviceName: String
    public let address: ServerAddress
    public let caDER: [UInt8]
    let token: DeviceToken
    public let identity: ClientIdentity
    public let certificateNotAfterMs: UInt64?

    public var description: String { "ServerCredentials(\(deviceName), \(address.displayHost))" }

    /// B2: the warning 30 days before the client certificate expires.
    public func certificateExpiresSoon(nowMs: UInt64) -> Bool {
        CertificateValidity.expiresSoon(notAfterMs: certificateNotAfterMs, nowMs: nowMs)
    }

    /// The client over a transport made for these credentials, or nil when none can be made.
    public func client(connections: ConnectionFactory) -> ServerClient? {
        guard let transport = connections.transport(address: address, caDER: caDER, identity: identity) else { return nil }
        return ServerClient(address: address, token: token, transport: transport)
    }
}

public enum CredentialError: Error, Equatable, Sendable {
    /// A record exists but an item it names is missing or malformed: import a bundle again.
    case incomplete
    /// The generation id from the id source is not a lowercase UUID.
    case badGeneration
}

/// The server credentials in the Keychain (all items this-device-only, after first unlock, not
/// synchronizable, through `KeychainStore`). Each import writes a new generation:
///
///   generic password  server-token / <generation>    the token
///   generic password  server-ca / <generation>       the CA's DER
///   identity          label org.crackedoura.ring.identity.<SHA-256 of its certificate>
///   generic password  server-config / current        {generation, identity label, name, base_url, expiry}
///   generic password  server-config / candidate      the same, for a generation not yet in force
///   generic password  server-config / pending        what an import in progress is doing
///
/// An import has two steps. `install` writes the new generation and the `candidate` record and leaves
/// `current`, the credentials in force, as it was. The importer reads the candidate back (`candidate()`)
/// and tests it against the server; then `confirmCandidate()` makes it current and removes the generation
/// it replaced, or `discardCandidate()` removes it. The `pending` record, written before anything else,
/// says which of the two an interrupted import was in, so that the next import or
/// `finishInterruptedImport()` at launch completes the confirm or the discard. An identity is labelled by
/// its certificate's hash, so that importing the same bundle twice stores it once and neither step removes
/// the identity still in use.
///
/// `install` never needs `current`: a malformed record there does not stop a new bundle from replacing it
/// (its generation's items cannot be found, and stay).
public final class CredentialStore: @unchecked Sendable {
    public static let tokenService = "server-token"
    public static let caService = "server-ca"
    public static let configService = "server-config"
    static let currentAccount = "current"
    static let candidateAccount = "candidate"
    static let pendingAccount = "pending"
    public static let identityLabelPrefix = "org.crackedoura.ring.identity."

    private let keychain: KeychainStore
    private let identities: IdentityKeychain
    private let ids: IDSource
    private let digest: RingDigest
    private let lock = NSLock()

    public init(keychain: KeychainStore, identities: IdentityKeychain, ids: IDSource, digest: RingDigest) {
        self.keychain = keychain
        self.identities = identities
        self.ids = ids
        self.digest = digest
    }

    struct Config: Codable, Equatable {
        let v: Int
        let generation: String
        let identity_label: String
        let name: String
        let base_url: String
        let cert_not_after_ms: UInt64?

        var json: [UInt8] {
            JSONBody.object([("v", .int(v)), ("generation", .string(generation)),
                             ("identity_label", .string(identity_label)), ("name", .string(name)),
                             ("base_url", .string(base_url)),
                             ("cert_not_after_ms",
                              cert_not_after_ms.flatMap { Int(exactly: $0) }.map { JSONBody.Value.int($0) } ?? .null)])
        }

        var isValid: Bool {
            v == 1 && CredentialStore.isGeneration(generation) && CredentialStore.isIdentityLabel(identity_label)
        }
    }

    /// The import in progress. Unconfirmed: it is discarded if interrupted. Confirmed: it is completed,
    /// and `replaces_*` name the generation it replaces.
    struct Pending: Codable, Equatable {
        let v: Int
        let generation: String
        let identity_label: String
        let confirmed: Bool
        let replaces_generation: String?
        let replaces_identity_label: String?

        var json: [UInt8] {
            JSONBody.object([("v", .int(v)), ("generation", .string(generation)),
                             ("identity_label", .string(identity_label)), ("confirmed", .bool(confirmed)),
                             ("replaces_generation", replaces_generation.map { .string($0) } ?? .null),
                             ("replaces_identity_label", replaces_identity_label.map { .string($0) } ?? .null)])
        }
    }

    /// The credentials in force; nil when no bundle was ever imported. Throws when the Keychain cannot
    /// be read (before the first unlock, for example) or holds an incomplete or malformed set.
    public func current() throws -> ServerCredentials? {
        try lock.withLock { try credentials(account: Self.currentAccount) }
    }

    /// The credentials `install` wrote and that are not yet in force, read back from the Keychain the
    /// same way as `current()`.
    public func candidate() throws -> ServerCredentials? {
        try lock.withLock { try credentials(account: Self.candidateAccount) }
    }

    /// Stores the bundle's credentials as a new generation, as the candidate. What is in force does not
    /// change until `confirmCandidate()`.
    public func install(_ bundle: PairingBundle, identity: ClientIdentity, certificateNotAfterMs: UInt64?) throws {
        try lock.withLock {
            try finishInterruptedLocked()
            let generation = ids.uuid()
            guard Self.isGeneration(generation) else { throw CredentialError.badGeneration }
            let label = identityLabel(identity)
            try writePending(Pending(v: 1, generation: generation, identity_label: label, confirmed: false,
                                     replaces_generation: nil, replaces_identity_label: nil))
            try keychain.write(service: Self.tokenService, account: generation, data: Array(bundle.token.value.utf8))
            try keychain.write(service: Self.caService, account: generation, data: bundle.caDER)
            try identities.add(identity, label: label)
            let config = Config(v: 1, generation: generation, identity_label: label, name: bundle.name,
                                base_url: bundle.address.baseURL, cert_not_after_ms: certificateNotAfterMs)
            try keychain.write(service: Self.configService, account: Self.candidateAccount, data: config.json)
        }
    }

    /// Puts the candidate in force and removes the generation it replaces.
    public func confirmCandidate() throws {
        try lock.withLock {
            guard let pending = try readPending(), !pending.confirmed,
                  let candidate = try readConfig(account: Self.candidateAccount),
                  candidate.generation == pending.generation, candidate.identity_label == pending.identity_label
            else { throw CredentialError.incomplete }
            let replaced = lenientConfig(try keychain.read(service: Self.configService, account: Self.currentAccount))
            let confirmed = Pending(v: 1, generation: pending.generation, identity_label: pending.identity_label,
                                    confirmed: true, replaces_generation: replaced?.generation,
                                    replaces_identity_label: replaced?.identity_label)
            try writePending(confirmed)
            try completeLocked(confirmed)
        }
    }

    /// Removes the candidate; what is in force stays as it was.
    public func discardCandidate() throws {
        try lock.withLock { try finishInterruptedLocked() }
    }

    /// Completes a confirmed import or removes an unconfirmed one that was interrupted. Call at launch;
    /// `install` calls it too.
    public func finishInterruptedImport() throws {
        try lock.withLock { try finishInterruptedLocked() }
    }

    // MARK: Steps

    private func finishInterruptedLocked() throws {
        guard let bytes = try keychain.read(service: Self.configService, account: Self.pendingAccount) else {
            // A candidate without a pending record cannot be from a running import.
            try keychain.delete(service: Self.configService, account: Self.candidateAccount)
            return
        }
        guard let pending = try? JSONDecoder().decode(Pending.self, from: Data(bytes)), pending.v == 1,
              Self.isGeneration(pending.generation), Self.isIdentityLabel(pending.identity_label) else {
            try keychain.delete(service: Self.configService, account: Self.candidateAccount)
            try keychain.delete(service: Self.configService, account: Self.pendingAccount)
            return
        }
        if pending.confirmed {
            try completeLocked(pending)
        } else {
            try discardLocked(pending)
        }
    }

    /// Candidate to current, then the replaced generation removed. Each step can be repeated.
    private func completeLocked(_ pending: Pending) throws {
        if let candidate = try keychain.read(service: Self.configService, account: Self.candidateAccount) {
            guard let config = lenientConfig(candidate), config.generation == pending.generation else {
                throw CredentialError.incomplete
            }
            try keychain.write(service: Self.configService, account: Self.currentAccount, data: candidate)
        }
        if let old = pending.replaces_generation {
            try removeGeneration(old, identityLabel: pending.replaces_identity_label,
                                 keeping: (pending.generation, pending.identity_label))
        }
        try keychain.delete(service: Self.configService, account: Self.candidateAccount)
        try keychain.delete(service: Self.configService, account: Self.pendingAccount)
    }

    /// The candidate's items removed, except what the credentials in force also use.
    private func discardLocked(_ pending: Pending) throws {
        let inForce = lenientConfig(try keychain.read(service: Self.configService, account: Self.currentAccount))
        try keychain.delete(service: Self.configService, account: Self.candidateAccount)
        try removeGeneration(pending.generation, identityLabel: pending.identity_label,
                             keeping: inForce.map { ($0.generation, $0.identity_label) })
        try keychain.delete(service: Self.configService, account: Self.pendingAccount)
    }

    private func removeGeneration(_ generation: String, identityLabel: String?,
                                  keeping kept: (generation: String, identityLabel: String)?) throws {
        if Self.isGeneration(generation), generation != kept?.generation {
            try keychain.delete(service: Self.tokenService, account: generation)
            try keychain.delete(service: Self.caService, account: generation)
        }
        if let identityLabel, Self.isIdentityLabel(identityLabel), identityLabel != kept?.identityLabel {
            try identities.delete(label: identityLabel)
        }
    }

    // MARK: Records

    private func credentials(account: String) throws -> ServerCredentials? {
        guard let config = try readConfig(account: account) else { return nil }
        guard let address = ServerAddress.parse(config.base_url),
              PairingBundleParser.isDeviceName(config.name),
              let tokenBytes = try keychain.read(service: Self.tokenService, account: config.generation),
              let token = DeviceToken(String(decoding: tokenBytes, as: UTF8.self)),
              let caDER = try keychain.read(service: Self.caService, account: config.generation),
              DER.isSingleSequence(caDER),
              let identity = try identities.identity(label: config.identity_label)
        else { throw CredentialError.incomplete }
        return ServerCredentials(deviceName: config.name, address: address, caDER: caDER, token: token,
                                 identity: identity, certificateNotAfterMs: config.cert_not_after_ms)
    }

    private func readConfig(account: String) throws -> Config? {
        guard let bytes = try keychain.read(service: Self.configService, account: account) else { return nil }
        guard let config = lenientConfig(bytes) else { throw CredentialError.incomplete }
        return config
    }

    /// The record, or nil when it is absent or malformed.
    private func lenientConfig(_ bytes: [UInt8]?) -> Config? {
        guard let bytes, let config = try? JSONDecoder().decode(Config.self, from: Data(bytes)), config.isValid
        else { return nil }
        return config
    }

    private func readPending() throws -> Pending? {
        guard let bytes = try keychain.read(service: Self.configService, account: Self.pendingAccount) else { return nil }
        return try? JSONDecoder().decode(Pending.self, from: Data(bytes))
    }

    private func writePending(_ pending: Pending) throws {
        try keychain.write(service: Self.configService, account: Self.pendingAccount, data: pending.json)
    }

    func identityLabel(_ identity: ClientIdentity) -> String {
        Self.identityLabelPrefix + digest.sha256(identity.certificateDER).map { hexByte($0) }.joined()
    }

    static func isGeneration(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 36 else { return false }
        return bytes.enumerated().allSatisfy { index, byte in
            [8, 13, 18, 23].contains(index) ? byte == UInt8(ascii: "-")
                : (0x30 ... 0x39).contains(byte) || (0x61 ... 0x66).contains(byte)
        }
    }

    static func isIdentityLabel(_ text: String) -> Bool {
        guard text.hasPrefix(identityLabelPrefix) else { return false }
        let hash = text.utf8.dropFirst(identityLabelPrefix.utf8.count)
        return hash.count == 64 && hash.allSatisfy { (0x30 ... 0x39).contains($0) || (0x61 ... 0x66).contains($0) }
    }
}

private func hexByte(_ byte: UInt8) -> String {
    let digits = Array("0123456789abcdef".utf8)
    return String(decoding: [digits[Int(byte >> 4)], digits[Int(byte & 0xf)]], as: UTF8.self)
}

// MARK: - The bundle file

/// Removes an imported bundle and its inbox copies (B2 step 5). Only regular files named `*.ouraring`
/// are removed.
public struct BundleFileCleaner: Sendable {
    public let inboxDirectories: [URL]

    public init(inboxDirectories: [URL]) { self.inboxDirectories = inboxDirectories }

    /// `Documents/Inbox` (where "Open in" and AirDrop place a copy) and every `*-Inbox` folder of the
    /// temporary directory (where a document picker places one).
    public static func appDefault() -> BundleFileCleaner {
        var directories: [URL] = []
        if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            directories.append(documents.appendingPathComponent("Inbox", isDirectory: true))
        }
        let temporary = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? []
        directories += names.filter { $0.hasSuffix("-Inbox") }.map { temporary.appendingPathComponent($0, isDirectory: true) }
        return BundleFileCleaner(inboxDirectories: directories)
    }

    /// True when neither the file nor any bundle in the inbox folders remains.
    @discardableResult
    public func remove(imported url: URL) -> Bool {
        var targets = [url]
        for directory in inboxDirectories {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            targets += names.map { directory.appendingPathComponent($0) }
        }
        var clean = true
        for target in targets where Self.isBundle(target) {
            do {
                try FileManager.default.removeItem(at: target)
            } catch {
                clean = false
            }
        }
        return clean
    }

    static func isBundle(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "ouraring",
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        return attributes[.type] as? FileAttributeType == .typeRegular
    }
}

// MARK: - Where a received bundle waits

/// Marks a folder so that neither it nor its contents are part of the device's backup.
public protocol BackupExcluding: Sendable {
    func excludeFromBackup(_ directory: URL) throws
}

#if canImport(Darwin)
/// `URLResourceValues.isExcludedFromBackup`, read back after it is set.
public struct ResourceValueBackupExclusion: BackupExcluding {
    public init() {}

    public func excludeFromBackup(_ directory: URL) throws {
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        url.removeAllCachedResourceValues()
        guard try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw BundleHolding.Failure.notExcluded
        }
    }
}
#endif

/// Where a received bundle waits for its import. The system puts a file opened in the app ("Open in",
/// AirDrop) in `Documents/Inbox` and a picked one in `tmp/*-Inbox`; Documents is in the device backup,
/// and the bundle holds the token in clear. So the app calls `take` as soon as it receives the file,
/// before the import screen is shown: the file is moved to a folder of its own (Application
/// Support/PairingBundle, 0700, excluded from backup before the file goes in), as `received.ouraring`
/// (0600). One bundle waits at a time: a newer one replaces it. `BundleImporter` deletes it after a
/// successful import and `discard` when the owner gives up; after any other outcome it stays there, so
/// the owner can try again.
public struct BundleHolding: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        /// The holding folder cannot be made or restricted, or something other than a folder is there.
        case folder
        /// The holding folder could not be excluded from backup. Nothing was moved.
        case notExcluded
        /// The file could be neither moved nor copied. It is where it was.
        case notMoved
    }

    public static let fileName = "received.ouraring"

    public let directory: URL
    private let backup: BackupExcluding

    public init(directory: URL, backup: BackupExcluding) {
        self.directory = directory
        self.backup = backup
    }

    #if canImport(Darwin)
    public static func appDefault() -> BundleHolding? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        return BundleHolding(directory: support.appendingPathComponent("PairingBundle", isDirectory: true),
                             backup: ResourceValueBackupExclusion())
    }
    #endif

    /// The held bundle, when one is waiting.
    public var waiting: URL? { BundleFileCleaner.isBundle(held) ? held : nil }

    private var held: URL { directory.appendingPathComponent(Self.fileName) }

    /// Moves `received` into the holding folder and returns where it is now. Only a regular file named
    /// `*.ouraring` of at most `PairingBundleParser.maxFileBytes` is taken (`BundleError.unreadable` or
    /// `.tooLarge` otherwise, and the file is left alone). When it cannot be moved, its bytes are copied
    /// and the original removed; `originalRemoved` is false when that removal failed (the import's
    /// cleaner tries the inbox folders again).
    public func take(_ received: URL) throws -> (url: URL, originalRemoved: Bool) {
        let fm = FileManager.default
        guard BundleFileCleaner.isBundle(received),
              let size = (try? fm.attributesOfItem(atPath: received.path))?[.size] as? NSNumber
        else { throw BundleError.unreadable }
        guard size.uint64Value <= UInt64(PairingBundleParser.maxFileBytes) else { throw BundleError.tooLarge }
        if received.standardizedFileURL.path == held.standardizedFileURL.path { return (held, true) }

        try prepareFolder()
        // A bundle already waiting is replaced by the newer one. Everything in this folder is ours.
        if (try? fm.attributesOfItem(atPath: held.path)) != nil {
            do { try fm.removeItem(at: held) } catch { throw Failure.notMoved }
        }
        var originalRemoved = true
        do {
            try fm.moveItem(at: received, to: held)
        } catch {
            // Copy the bytes (bounded, a regular file only) under a temporary name, then put them in place.
            let partial = directory.appendingPathComponent(Self.fileName + ".partial")
            try? fm.removeItem(at: partial)
            guard let bytes = try? PairingBundleParser.read(fileAt: received),
                  fm.createFile(atPath: partial.path, contents: Data(bytes), attributes: [.posixPermissions: 0o600])
            else { throw Failure.notMoved }
            do {
                try fm.moveItem(at: partial, to: held)
            } catch {
                try? fm.removeItem(at: partial)
                throw Failure.notMoved
            }
            originalRemoved = (try? fm.removeItem(at: received)) != nil
        }
        do {
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: held.path)
        } catch {
            // The folder is 0700 and excluded from backup already; the file stays and can be imported.
        }
        return (held, originalRemoved)
    }

    private func prepareFolder() throws {
        let fm = FileManager.default
        if let attributes = try? fm.attributesOfItem(atPath: directory.path) {
            // Not following a symbolic link: only a plain folder is used.
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw Failure.folder }
        } else {
            do {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
            } catch {
                throw Failure.folder
            }
        }
        do {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            throw Failure.folder
        }
        do {
            try backup.excludeFromBackup(directory)
        } catch {
            throw Failure.notExcluded
        }
    }
}

// MARK: - The import

/// The owner's answer to "connect to this server?" (B2 step 2).
public protocol HostConfirming: Sendable {
    func confirm(host: String) async -> Bool
}

/// WP5b's `StateStore.clearUploadPause`.
public protocol UploadPauseClearing: Sendable {
    func clearUploadPause() throws
}

public enum BundleImportOutcome: Equatable, Sendable {
    /// Stored. `bundleRemoved` is false when the file or an inbox copy could not be deleted (the owner is
    /// then asked to delete it).
    case imported(host: String, bundleRemoved: Bool)
    case invalidBundle(BundleError)
    case wrongPassphrase
    /// The p12 cannot be read, or holds no identity.
    case unusableIdentity
    case hostNotConfirmed
    /// A status call (before the store, or after it with the stored credentials) was answered with
    /// something other than a 200 and the status object.
    case serverRefused(ServerError)
    /// A status call got no answer (a TLS failure included: a server with a certificate from another CA
    /// ends here).
    case serverUnreachable(TransportFailure)
    /// The Keychain refused a write, or what it holds did not read back as the bundle's credentials; the
    /// previous credentials stay in force.
    case notStored
}

public struct BundleImporter: Sendable {
    private let pkcs12: PKCS12Importing
    private let confirmer: HostConfirming
    private let connections: ConnectionFactory
    private let credentials: CredentialStore
    private let uploads: UploadPauseClearing
    private let cleaner: BundleFileCleaner
    private let log: Log

    public init(pkcs12: PKCS12Importing, confirmer: HostConfirming, connections: ConnectionFactory,
                credentials: CredentialStore, uploads: UploadPauseClearing, cleaner: BundleFileCleaner, log: Log) {
        self.pkcs12 = pkcs12
        self.confirmer = confirmer
        self.connections = connections
        self.credentials = credentials
        self.uploads = uploads
        self.cleaner = cleaner
        self.log = log
    }

    /// Imports the bundle at `url`. On every outcome but `.imported` nothing is stored and the file is
    /// left where it is (the owner may retype the passphrase; `discard` removes it).
    public func importBundle(at url: URL, passphrase: String) async -> BundleImportOutcome {
        let bundle: PairingBundle
        do {
            bundle = try PairingBundleParser.parse(try PairingBundleParser.read(fileAt: url))
        } catch let error as BundleError {
            log.note("upload", "bundle refused: \(error)")
            return .invalidBundle(error)
        } catch {
            return .invalidBundle(.unreadable)
        }

        let identity: ClientIdentity
        do {
            identity = try pkcs12.importIdentity(p12: bundle.p12, passphrase: passphrase)
        } catch PKCS12Error.wrongPassphrase {
            log.note("upload", "bundle: wrong passphrase")
            return .wrongPassphrase
        } catch {
            log.note("upload", "bundle: no usable identity")
            return .unusableIdentity
        }

        guard await confirmer.confirm(host: bundle.address.displayHost) else { return .hostNotConfirmed }

        guard let transport = connections.transport(address: bundle.address, caDER: bundle.caDER, identity: identity)
        else { return .serverUnreachable(.tls) }
        let client = ServerClient(address: bundle.address, token: bundle.token, transport: transport)
        if let failure = await testCall(client, when: "before the store") { return failure }

        do {
            try credentials.install(bundle, identity: identity,
                                    certificateNotAfterMs: CertificateValidity.notAfterMs(certificateDER: identity.certificateDER))
        } catch {
            log.note("upload", "bundle: credentials not stored")
            discardCandidate()
            return .notStored
        }
        // What the Keychain now holds, read back, must be the bundle's, and must work.
        let stored: ServerCredentials
        do {
            guard let candidate = try credentials.candidate(), Self.isBundle(candidate, bundle, identity) else {
                throw CredentialError.incomplete
            }
            stored = candidate
        } catch {
            log.note("upload", "bundle: the stored credentials do not read back")
            discardCandidate()
            return .notStored
        }
        guard let storedClient = stored.client(connections: connections) else {
            discardCandidate()
            return .serverUnreachable(.tls)
        }
        if let failure = await testCall(storedClient, when: "with the stored credentials") {
            discardCandidate()
            return failure
        }
        do {
            try credentials.confirmCandidate()
        } catch {
            log.note("upload", "bundle: the stored credentials could not be put in force")
            discardCandidate()
            return .notStored
        }

        do {
            try uploads.clearUploadPause()
        } catch {
            log.note("upload", "bundle: upload pause not cleared")
        }
        let removed = cleaner.remove(imported: url)
        log.note("upload", removed ? "bundle imported and removed" : "bundle imported; a copy could not be removed")
        return .imported(host: bundle.address.displayHost, bundleRemoved: removed)
    }

    /// Nil when the status call passed; otherwise the outcome to report.
    private func testCall(_ client: ServerClient, when: String) async -> BundleImportOutcome? {
        switch await client.statusCall() {
        case .ok:
            return nil
        case .refused(let error):
            log.note("upload", "bundle test call \(when): \(error.status.map(String.init) ?? "-") \(error.code ?? "-")")
            return .serverRefused(error)
        case .noAnswer(let failure):
            log.note("upload", "bundle test call \(when): no answer (\(failure))")
            return .serverUnreachable(failure)
        }
    }

    private func discardCandidate() {
        do {
            try credentials.discardCandidate()
        } catch {
            // The pending record stays; `finishInterruptedImport` at the next launch removes the candidate.
            log.note("upload", "bundle: the candidate could not be removed yet")
        }
    }

    static func isBundle(_ stored: ServerCredentials, _ bundle: PairingBundle, _ identity: ClientIdentity) -> Bool {
        stored.token == bundle.token && stored.address == bundle.address && stored.caDER == bundle.caDER
            && stored.deviceName == bundle.name && stored.identity.certificateDER == identity.certificateDER
    }

    /// Removes the bundle without importing it.
    @discardableResult
    public func discard(at url: URL) -> Bool { cleaner.remove(imported: url) }
}
