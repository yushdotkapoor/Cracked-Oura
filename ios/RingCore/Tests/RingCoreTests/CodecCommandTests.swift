// Command encodings (design v3 G, G2, G3).
//
// The firmware-request and extended-request-layout vectors and the clock time 1782043215 (`4fd2376a`) are test
// data ported from open_oura (crates/oura-protocol/src/protocol.rs:421-443, events.rs:1317-1323), under its
// licence:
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

final class CodecCommandTests: XCTestCase {
    // protocol.rs `firmware_request_matches_known_hex`.
    func testFirmwareRequestVector() {
        XCTAssertEqual(Command.firmware.encoded(), hex("0803000000"))
    }

    // protocol.rs:442-443, layout check only: the reference asks for u16::MAX events, our encoder for 4096
    // (`00 10`), so only the first 12 bytes are compared.
    func testExtendedFetchLayout() {
        let reference = hex("2f0c410008e2010000000000ffff")
        let ours = Command.fetch(startMs: 123_400).encoded()
        XCTAssertEqual(ours.count, reference.count)
        XCTAssertEqual(Array(ours.prefix(12)), Array(reference.prefix(12)))
        XCTAssertEqual(Array(ours.suffix(2)), [0x00, 0x10])
    }

    func testEveryCommandEncoding() {
        let block = [UInt8](0 ..< 16)
        let key = [UInt8](100 ..< 116)
        let expected: [(Command, String)] = [
            (.firmware, "0803000000"),
            (.serial, "1803080010"),
            (.hardwareId, "1803180010"),
            (.battery, "0c00"),
            (.nonce, "2f012b"),
            (.flush, "280100"),
            (.daytimeHeartRateAuto, "2f03220201"),
            (.authenticate(block: block), "2f112d" + hexString(block)),
            (.installKey(key), "2410" + hexString(key)),
            (.setClock(unixSeconds: 1782043215, tzByte: 0), "12094fd2376a0000000000"),
            (.setClock(unixSeconds: 0x0102030405060708, tzByte: 0xfe), "12090807060504030201fe"),
            (.fetch(startMs: 0), "2f0c4100000000000000000000" + "10"),
            (.fetch(startMs: 1221517694), "2f0c41007ee1ce4800000000" + "0010"),
            (.featureStatus(feature: 0x05), "2f022005"),
            (.featureStatus(feature: 0x02), "2f022002"),
            (.capabilities(page: 0), "2f020100"),
            (.capabilities(page: 1), "2f020101"),
            (.setBundlingOn, "2f020301"),
        ]
        for (command, bytes) in expected {
            XCTAssertEqual(hexString(command.encoded()), bytes, "\(command)")
        }
    }

    /// The set-clock body begins with the seconds as u32 LE, which is how the ring's own 0x42 record is
    /// recognised (G2, "own clock record"): the 0x42 body 4fd2376a0000000000 holds 1782043215.
    func testSetClockSecondsMatchTheTimeAnchorBody() {
        let encoded = Command.setClock(unixSeconds: 1782043215, tzByte: 0).encoded()
        XCTAssertEqual(Array(encoded[2 ..< 6]), Array(hex("4fd2376a0000000000").prefix(4)))
    }

    func testWrongLengthBlockOrKeyEncodesWithoutTrapping() {
        XCTAssertEqual(Command.authenticate(block: [1, 2]).encoded(), [0x2f, 0x03, 0x2d, 1, 2])
        XCTAssertEqual(Command.installKey([]).encoded(), [0x24, 0x00])
        let long = Command.authenticate(block: [UInt8](repeating: 7, count: 300)).encoded()
        XCTAssertEqual(long.count, 303)
    }
}
