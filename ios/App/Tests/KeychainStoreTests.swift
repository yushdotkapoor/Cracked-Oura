// KeychainStore's rules, against a Keychain in memory. The real Keychain round trip needs a device.
//
// The key of design C's shared vector (4431967d...) is test data from open_oura
// (crates/oura-link/src/client.rs:943), under its licence:
//
//   MIT License
//
//   Copyright (c) 2026 Thomas Marchand
//
//   Permission is hereby granted, free of charge, to any person obtaining a copy
//   of this software and associated documentation files (the "Software"), to deal
//   in the Software without restriction, including without limitation the rights
//   to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//   copies of the Software, and to permit persons to whom the Software is
//   furnished to do so, subject to the following conditions:
//
//   The above copyright notice and this permission notice shall be included in all
//   copies or substantial portions of the Software.
//
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//   IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//   FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//   AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//   LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//   OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//   SOFTWARE.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class KeychainStoreTests: XCTestCase {
    static let key = hex("4431967d8bacc2659743142b68391d9a")
    static let serial = "SYNTHETIC0001"

    func testRoundTripAndTheItemThatIsStored() throws {
        let backend = InMemoryKeychain()
        let store = KeychainStore(backend: backend, random: FixedRandom())
        XCTAssertNil(try store.key(serial: Self.serial))
        try store.store(key: Self.key, serial: Self.serial)
        XCTAssertEqual(try store.key(serial: Self.serial), Self.key)
        // Design v3 C: service `ring-key`, account = serial, after-first-unlock this-device-only, not synchronizable.
        XCTAssertEqual(backend.stored, [KeychainItem(service: "ring-key", account: Self.serial, data: Self.key,
                                                     accessibility: .afterFirstUnlockThisDeviceOnly,
                                                     synchronizable: false)])
    }

    func testKeysAreKeptPerSerial() throws {
        let store = KeychainStore(backend: InMemoryKeychain(), random: FixedRandom())
        let other = [UInt8](repeating: 0xaa, count: 16)
        try store.store(key: Self.key, serial: "A1")
        try store.store(key: other, serial: "B2")
        XCTAssertEqual(try store.key(serial: "A1"), Self.key)
        XCTAssertEqual(try store.key(serial: "B2"), other)
        XCTAssertNil(try store.key(serial: "C3"))
    }

    func testStoringAgainReplacesByUpdateAndStaysDeviceOnly() throws {
        let backend = InMemoryKeychain()
        let store = KeychainStore(backend: backend, random: FixedRandom())
        let newer = [UInt8](repeating: 0x5c, count: 16)
        try store.store(key: Self.key, serial: Self.serial)
        try store.store(key: newer, serial: Self.serial)
        XCTAssertEqual(try store.key(serial: Self.serial), newer)
        XCTAssertEqual(backend.stored.count, 1)
        let item = KeychainItem(service: "ring-key", account: Self.serial, data: newer)
        XCTAssertEqual(Array(backend.calls.suffix(3)), [.add(item), .update(item), .copy("ring-key", Self.serial)])
        XCTAssertFalse(item.synchronizable)
        XCTAssertEqual(item.accessibility, .afterFirstUnlockThisDeviceOnly)
    }

    func testAKeyOfAnotherLengthIsNeverStoredOrReturned() throws {
        let backend = InMemoryKeychain()
        let store = KeychainStore(backend: backend, random: FixedRandom())
        for length in [0, 15, 17, 32] {
            XCTAssertThrowsError(try store.store(key: [UInt8](repeating: 1, count: length), serial: Self.serial)) {
                XCTAssertEqual($0 as? KeychainError, .keyLength)
            }
        }
        XCTAssertTrue(backend.calls.isEmpty, "nothing reaches the Keychain")
        backend.plant(KeychainItem(service: "ring-key", account: Self.serial, data: [1, 2, 3]))
        XCTAssertThrowsError(try store.key(serial: Self.serial)) { XCTAssertEqual($0 as? KeychainError, .keyLength) }
    }

    func testEmptySerialIsRefused() {
        let backend = InMemoryKeychain()
        let store = KeychainStore(backend: backend, random: FixedRandom())
        XCTAssertThrowsError(try store.key(serial: "")) { XCTAssertEqual($0 as? KeychainError, .emptyName) }
        XCTAssertThrowsError(try store.store(key: Self.key, serial: "")) { XCTAssertEqual($0 as? KeychainError, .emptyName) }
        XCTAssertTrue(backend.calls.isEmpty)
    }

    func testBackendErrorsPropagate() {
        let backend = InMemoryKeychain()
        backend.failWith = .status(-25308)  // errSecInteractionNotAllowed: locked before first unlock
        let store = KeychainStore(backend: backend, random: FixedRandom())
        XCTAssertThrowsError(try store.key(serial: Self.serial)) { XCTAssertEqual($0 as? KeychainError, .status(-25308)) }
        XCTAssertThrowsError(try store.store(key: Self.key, serial: Self.serial)) {
            XCTAssertEqual($0 as? KeychainError, .status(-25308))
        }
        // A failed add that is not "duplicate" is not followed by an update.
        XCTAssertEqual(backend.calls.filter { if case .update = $0 { return true } else { return false } }.count, 0)
    }

    func testRandomKey() throws {
        let fixed = KeychainStore(backend: InMemoryKeychain(), random: FixedRandom(output: Self.key))
        XCTAssertEqual(try fixed.randomKey(), Self.key)
        for bad in [nil, [UInt8](repeating: 0, count: 15), [UInt8](repeating: 0, count: 17)] as [[UInt8]?] {
            let store = KeychainStore(backend: InMemoryKeychain(), random: FixedRandom(output: bad))
            XCTAssertThrowsError(try store.randomKey()) { XCTAssertEqual($0 as? KeychainError, .random) }
        }
        // The system source: 16 bytes, and not the same 16 bytes every time.
        let system = KeychainStore(backend: InMemoryKeychain())
        let keys = try (0 ..< 8).map { _ in try system.randomKey() }
        XCTAssertTrue(keys.allSatisfy { $0.count == 16 })
        XCTAssertEqual(Set(keys).count, 8)
        // Minting stores nothing.
        let backend = InMemoryKeychain()
        _ = try KeychainStore(backend: backend).randomKey()
        XCTAssertTrue(backend.calls.isEmpty)
    }

    func testOtherSecretsAreSeparateFromTheRingKey() throws {
        let backend = InMemoryKeychain()
        let store = KeychainStore(backend: backend, random: FixedRandom())
        try store.store(key: Self.key, serial: Self.serial)
        try store.write(service: "device-token", account: Self.serial, data: [9, 9])
        XCTAssertEqual(try store.read(service: "device-token", account: Self.serial), [9, 9])
        XCTAssertEqual(try store.key(serial: Self.serial), Self.key)
        try store.delete(service: "device-token", account: Self.serial)
        XCTAssertNil(try store.read(service: "device-token", account: Self.serial))
        try store.delete(service: "device-token", account: Self.serial)  // deleting nothing is fine
        XCTAssertEqual(try store.key(serial: Self.serial), Self.key)
        XCTAssertTrue(backend.stored.allSatisfy { !$0.synchronizable && $0.accessibility == .afterFirstUnlockThisDeviceOnly })
    }
}

/// A Keychain in memory that keeps a record of everything asked of it.
final class InMemoryKeychain: KeychainBackend, @unchecked Sendable {
    enum Call: Equatable {
        case add(KeychainItem), copy(String, String), update(KeychainItem), delete(String, String)
    }

    private let lock = NSLock()
    private var items: [String: KeychainItem] = [:]
    private var _calls: [Call] = []
    var failWith: KeychainError?

    var calls: [Call] { lock.withLock { _calls } }
    var stored: [KeychainItem] { lock.withLock { items.values.sorted { $0.account < $1.account } } }

    private func slot(_ service: String, _ account: String) -> String { service + "\u{0}" + account }

    func plant(_ item: KeychainItem) { lock.withLock { items[slot(item.service, item.account)] = item } }

    func add(_ item: KeychainItem) throws {
        try lock.withLock {
            _calls.append(.add(item))
            if let failWith { throw failWith }
            guard items[slot(item.service, item.account)] == nil else { throw KeychainError.duplicate }
            items[slot(item.service, item.account)] = item
        }
    }

    func copy(service: String, account: String) throws -> [UInt8]? {
        try lock.withLock {
            _calls.append(.copy(service, account))
            if let failWith { throw failWith }
            return items[slot(service, account)]?.data
        }
    }

    func update(_ item: KeychainItem) throws {
        try lock.withLock {
            _calls.append(.update(item))
            if let failWith { throw failWith }
            guard items[slot(item.service, item.account)] != nil else { throw KeychainError.missing }
            items[slot(item.service, item.account)] = item
        }
    }

    func delete(service: String, account: String) throws {
        try lock.withLock {
            _calls.append(.delete(service, account))
            if let failWith { throw failWith }
            items[slot(service, account)] = nil
        }
    }
}

struct FixedRandom: RandomSource {
    var output: [UInt8]?
    func bytes(count: Int) throws -> [UInt8] {
        guard let output else { throw KeychainError.random }
        return output
    }
}
