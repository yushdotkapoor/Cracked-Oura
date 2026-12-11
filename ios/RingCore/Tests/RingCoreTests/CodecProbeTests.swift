// Probe classification (amendment 1 G1-1).
//
// The battery reply and the batch summary `2f0a420800039e0e00000000` below are test data ported from open_oura
// (crates/oura-protocol/src/device.rs:126-130, events.rs:1203-1206), under its licence:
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

final class CodecProbeTests: XCTestCase {
    private func classify(_ notification: String) throws -> ProbeClass {
        let frames = try FrameParser.parse(hex(notification), lenient: false)
        XCTAssertEqual(frames.count, 1)
        return ProbeClass.classify(frames[0])
    }

    func testReset() throws {
        XCTAssertEqual(try classify("2f022f02"), .r02)
    }

    func testKeyed() throws {
        XCTAssertEqual(try classify("2f022f01"), .keyed)
        XCTAssertEqual(try classify("2f022f03"), .keyed)
    }

    func testBattery() throws {
        XCTAssertEqual(try classify("0d0659000001f00f"), .battery)   // open_oura device.rs `parses_battery`
        XCTAssertEqual(try classify("0d03590000"), .battery)
    }

    func testOther() throws {
        for notification in [
            "2f022f00", "2f022f04", "2f022fff", "2f032f0200", "2f012f", "2f022e02", "2f02302f",
            "2e022f02", "0d025900", "0d00", "250100", "0903010203", "2f0a420800039e0e00000000",
        ] {
            XCTAssertEqual(try classify(notification), .other, notification)
        }
    }

    func testRawValuesAndTheDefaultKeyedReply() {
        XCTAssertEqual(ProbeClass.r02.rawValue, "r02")
        XCTAssertEqual(ProbeClass.keyed.rawValue, "keyed")
        XCTAssertEqual(ProbeClass.battery.rawValue, "battery")
        XCTAssertEqual(ProbeClass.other.rawValue, "other")
        // Set from test J3 on the keyed ring (G1-1): it refused 0c 00 with 2f 02 2f 01.
        guard case .refused = KEYED_PROBE_REPLY else { return XCTFail("KEYED_PROBE_REPLY must be .refused") }
    }
}
