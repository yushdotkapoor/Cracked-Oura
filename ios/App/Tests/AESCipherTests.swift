// AESCipher against the design's authentication vector (design v3 I2) and the standard's own vectors.
//
// The authentication key, nonce and block are test data ported from open_oura
// (crates/oura-protocol/src/auth.rs:66-76), under its licence:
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

import RingCore
import XCTest
@testable import OuraRing

final class AESCipherTests: XCTestCase {
    static let key = hex("4431967d8bacc2659743142b68391d9a")
    static let nonce = hex("0e2d6a0a08c99b4365f458e6e97382")
    static let block = hex("a38a8772d3acb6db5c2b516dd56987c8")

    /// (key, plaintext, ciphertext): FIPS-197 appendix C.1, the four ECB-AES128 blocks of SP 800-38A
    /// F.1.1, and the design's vector as a raw block.
    static let vectors: [(String, String, String)] = [
        ("000102030405060708090a0b0c0d0e0f", "00112233445566778899aabbccddeeff", "69c4e0d86a7b0430d8cdb78070b4c55a"),
        ("2b7e151628aed2a6abf7158809cf4f3c", "6bc1bee22e409f96e93d7e117393172a", "3ad77bb40d7a3660a89ecaf32466ef97"),
        ("2b7e151628aed2a6abf7158809cf4f3c", "ae2d8a571e03ac9c9eb76fac45af8e51", "f5d3d58503b9699de785895a96fdbaaf"),
        ("2b7e151628aed2a6abf7158809cf4f3c", "30c81c46a35ce411e5fbc1191a0a52ef", "43b1cd7f598ece23881b00e3ed030688"),
        ("2b7e151628aed2a6abf7158809cf4f3c", "f69f2445df4f9b17ad2b417be66c3710", "7b0c785e27e8ad3f8223207104725dd4"),
        ("4431967d8bacc2659743142b68391d9a", "0e2d6a0a08c99b4365f458e6e9738201", "a38a8772d3acb6db5c2b516dd56987c8"),
    ]

    func testAuthVectorThroughRingCore() throws {
        // The whole path the app uses: RingCore pads the 15-byte nonce and asks the cipher for one block.
        XCTAssertEqual(try Auth.block(nonce: Self.nonce, key: Self.key, cipher: AESCipher()), Self.block)
    }

    func testStandardVectors() throws {
        for (key, plain, cipher) in Self.vectors {
            XCTAssertEqual(hexString(try AESCipher().encryptBlock(key: hex(key), block: hex(plain))), cipher)
            XCTAssertEqual(hexString(SoftwareAES128.encryptBlock(key: hex(key), block: hex(plain))), cipher)
        }
    }

    func testSboxAndKeySchedule() {
        // FIPS-197 figure 7 (corners and two inner values) and appendix A.1 (the last round key).
        XCTAssertEqual(SoftwareAES128.sbox.count, 256)
        XCTAssertEqual(SoftwareAES128.sbox[0x00], 0x63)
        XCTAssertEqual(SoftwareAES128.sbox[0x01], 0x7c)
        XCTAssertEqual(SoftwareAES128.sbox[0x53], 0xed)
        XCTAssertEqual(SoftwareAES128.sbox[0xff], 0x16)
        XCTAssertEqual(Set(SoftwareAES128.sbox).count, 256)
        let roundKeys = SoftwareAES128.expandKey(hex("2b7e151628aed2a6abf7158809cf4f3c"))
        XCTAssertEqual(roundKeys.count, 11)
        XCTAssertEqual(hexString(roundKeys[1]), "a0fafe1788542cb123a339392a6c7605")
        XCTAssertEqual(hexString(roundKeys[10]), "d014f9a8c9ee2589e13f0cc8b6630ca6")
    }

    func testOneBlockOnlyAndNoPadding() throws {
        let cipher = AESCipher()
        for length in [0, 15, 17, 32] {
            XCTAssertThrowsError(try cipher.encryptBlock(key: Self.key, block: [UInt8](repeating: 0, count: length))) {
                XCTAssertEqual($0 as? AESCipherError, .blockLength)
            }
        }
        for length in [0, 15, 17, 24, 32] {
            XCTAssertThrowsError(try cipher.encryptBlock(key: [UInt8](repeating: 0, count: length), block: Self.block)) {
                XCTAssertEqual($0 as? AESCipherError, .keyLength)
            }
        }
        // No padding block is appended: exactly 16 bytes come back.
        XCTAssertEqual(try cipher.encryptBlock(key: Self.key, block: Self.block).count, 16)
    }

    func testKeyAndBlockBothMatter() throws {
        let cipher = AESCipher()
        var otherKey = Self.key
        otherKey[15] ^= 1
        var otherBlock = Self.nonce + [0x01]
        otherBlock[0] ^= 1
        XCTAssertNotEqual(try cipher.encryptBlock(key: otherKey, block: Self.nonce + [0x01]), Self.block)
        XCTAssertNotEqual(try cipher.encryptBlock(key: Self.key, block: otherBlock), Self.block)
    }

    #if canImport(CommonCrypto)
    func testCommonCryptoAgreesWithTheSoftwareCipher() throws {
        var generator = SystemRandomNumberGenerator()
        for _ in 0 ..< 200 {
            let key = (0 ..< 16).map { _ in UInt8.random(in: 0 ... 255, using: &generator) }
            let block = (0 ..< 16).map { _ in UInt8.random(in: 0 ... 255, using: &generator) }
            XCTAssertEqual(try AESCipher.commonCryptoEncrypt(key: key, block: block),
                           SoftwareAES128.encryptBlock(key: key, block: block))
        }
    }
    #endif
}
