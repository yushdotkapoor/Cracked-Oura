// Key hashes (design v3 C), with the shared vector, through a test RingDigest.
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

import RingCore
import XCTest

final class CodecKeyHashTests: XCTestCase {
    /// The test digest itself, against the FIPS 180-2 examples (one block, two blocks) and the empty message.
    func testTestDigestStandardVectors() {
        let digest = TestSHA256()
        XCTAssertEqual(hexString(digest.sha256([])),
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(hexString(digest.sha256(Array("abc".utf8))),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(hexString(digest.sha256(Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8))),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        // 55 and 56 bytes straddle the padding boundary.
        XCTAssertEqual(hexString(digest.sha256([UInt8](repeating: 0x61, count: 55))),
                       "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318")
        XCTAssertEqual(hexString(digest.sha256([UInt8](repeating: 0x61, count: 56))),
                       "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a")
    }

    /// The shared vector of design v3 C; `ring/keys.py` has a test with the same values.
    func testSharedKeyHashVector() {
        let key = hex("4431967d8bacc2659743142b68391d9a")
        XCTAssertEqual(KeyHash.sha256Hex(key: key, digest: TestSHA256()),
                       "bdf60c75ce75c838145176c02d80c213148a23fbea90f47c30a5404497f16a3f")
        XCTAssertEqual(KeyHash.fingerprint(key: key, digest: TestSHA256()), "bdf60c75ce75c838")
    }

    func testHashIsOverTheGivenBytesOnly() {
        let key = hex("4431967d8bacc2659743142b68391d9a")
        XCTAssertNotEqual(KeyHash.sha256Hex(key: key + [0], digest: TestSHA256()),
                          KeyHash.sha256Hex(key: key, digest: TestSHA256()))
    }
}
