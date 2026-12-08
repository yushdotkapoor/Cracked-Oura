// The authentication block, with a table cipher (design v3 I2: real AES is WP6a's test on the Mac).
//
// The key, nonce and block below are test data ported from open_oura (crates/oura-protocol/src/auth.rs:66-76),
// under its licence:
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

final class CodecAuthTests: XCTestCase {
    static let key = hex("4431967d8bacc2659743142b68391d9a")
    static let nonce = hex("0e2d6a0a08c99b4365f458e6e97382")
    static let block = hex("a38a8772d3acb6db5c2b516dd56987c8")

    /// The cipher knows exactly one pair: the key and the nonce padded with one 0x01 byte (PKCS#7 of 15 bytes).
    static func cipher() -> TableCipher {
        TableCipher([(key: key, block: nonce + [0x01], output: block)])
    }

    func testVectorThroughTheTableCipher() throws {
        let cipher = Self.cipher()
        XCTAssertEqual(Self.nonce.count, 15)
        XCTAssertEqual(try Auth.block(nonce: Self.nonce, key: Self.key, cipher: cipher), Self.block)
        XCTAssertEqual(cipher.calls.count, 1)
        XCTAssertEqual(cipher.calls.first?.key, Self.key)
        XCTAssertEqual(cipher.calls.first?.block, Self.nonce + [0x01])
    }

    func testTheBlockMakesAnAllowedAuthenticateFrame() throws {
        let block = try Auth.block(nonce: Self.nonce, key: Self.key, cipher: Self.cipher())
        let frame = Command.authenticate(block: block).encoded()
        XCTAssertEqual(frame, hex("2f112d") + Self.block)
        XCTAssertNoThrow(try Allowlist.check(frame, context: SendContext(inPairing: false, wizard: nil),
                                             digest: TestSHA256()))
    }

    func testNonceOfAnyOtherLengthIsAnError() {
        for length in [0, 1, 14, 16, 17] {
            let cipher = Self.cipher()
            XCTAssertThrowsError(try Auth.block(nonce: [UInt8](repeating: 1, count: length), key: Self.key,
                                                cipher: cipher)) { error in
                XCTAssertEqual(error as? AuthError, .nonceLength)
            }
            XCTAssertEqual(cipher.calls.count, 0, "nothing is encrypted for a nonce of \(length) bytes")
        }
    }

    func testKeyOfAnyOtherLengthIsAnError() {
        for length in [0, 15, 17, 32] {
            XCTAssertThrowsError(try Auth.block(nonce: Self.nonce, key: [UInt8](repeating: 1, count: length),
                                                cipher: Self.cipher())) { error in
                XCTAssertEqual(error as? AuthError, .keyLength)
            }
        }
    }

    func testCipherFailureAndWrongOutputLength() {
        // A key the table does not know: the cipher's error propagates.
        XCTAssertThrowsError(try Auth.block(nonce: Self.nonce, key: [UInt8](repeating: 0, count: 16),
                                            cipher: Self.cipher())) { error in
            XCTAssertTrue(error is TableCipher.Unknown)
        }
        let short = TableCipher([(key: Self.key, block: Self.nonce + [0x01], output: [UInt8](repeating: 0, count: 15))])
        XCTAssertThrowsError(try Auth.block(nonce: Self.nonce, key: Self.key, cipher: short)) { error in
            XCTAssertEqual(error as? AuthError, .blockLength)
        }
    }
}
