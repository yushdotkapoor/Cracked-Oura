// CryptoKitDigest against the key-hash vector of design v3 C and reference hashes from Python's hashlib.

import RingCore
import XCTest
@testable import OuraRing

final class CryptoKitDigestTests: XCTestCase {
    static let key = hex("4431967d8bacc2659743142b68391d9a")

    func testKeyHashVector() {
        let digest = CryptoKitDigest()
        XCTAssertEqual(hexString(digest.sha256(Self.key)),
                       "bdf60c75ce75c838145176c02d80c213148a23fbea90f47c30a5404497f16a3f")
        XCTAssertEqual(KeyHash.sha256Hex(key: Self.key, digest: digest),
                       "bdf60c75ce75c838145176c02d80c213148a23fbea90f47c30a5404497f16a3f")
        XCTAssertEqual(KeyHash.fingerprint(key: Self.key, digest: digest), "bdf60c75ce75c838")
    }

    /// hashlib.sha256(bytes((i*7+3) & 0xff for i in range(n))) for lengths around the padding boundaries.
    static let reference: [(Int, String)] = [
        (0, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
        (3, "6ab0dba1f4f1dfbb37b4f9eeb092c09fca4900ad32bdcd147d8dde35d6c87c35"),
        (55, "e7313d333c272e639f790978283f9eb392e843d0f29b7016828bb1daa4aac70b"),
        (56, "4324d65f3c103567f5589c710bc08f8523f929a9272e3af36fc968e52abc6c27"),
        (63, "81c80242132f230c3bd41b3e63bbcff16107339549214a99614ff26664625055"),
        (64, "39e3d7b6b5d075d37d053ad89b24b41bef4f3c29760c84447cab3f3be1882241"),
        (65, "aacca6ff74fdbb296d165a45cecfa04e5127bc008770fbbdd48006f2d2fae95e"),
        (119, "9ce7368e4daf32341631b492e80359dc9f594b48453cd0dd5bf0b19279cc177e"),
        (120, "7836b787757e95e58b3ca5aec90b1b004e8deba1e50e9675af9cabf1a13a04b5"),
        (1000, "1e9bc38cbf860b9ec31918b065f9b52476c549a782e0e7990bed8ce3868d2371"),
    ]

    func testReferenceHashes() {
        for (length, expected) in Self.reference {
            XCTAssertEqual(hexString(CryptoKitDigest().sha256(pattern(length))), expected, "length \(length)")
            XCTAssertEqual(hexString(SoftwareSHA256.hash(pattern(length))), expected, "software, length \(length)")
        }
        XCTAssertEqual(hexString(CryptoKitDigest().sha256(Array("abc".utf8))),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    #if canImport(CryptoKit)
    func testCryptoKitAgreesWithTheSoftwareHash() {
        for length in 0 ..< 300 {
            XCTAssertEqual(CryptoKitDigest().sha256(pattern(length)), SoftwareSHA256.hash(pattern(length)))
        }
    }
    #endif
}
