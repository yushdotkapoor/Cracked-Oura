// The reply parsers for firmware, product info (serial, hardware id) and battery (design v3 G, "Replies used
// below"; Project Agent ruling on the WP5a review).
//
// The firmware, battery and serial reply vectors below are test data ported from open_oura
// (crates/oura-protocol/src/device.rs:113-134), under its licence:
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

final class DrainReplyTests: XCTestCase {
    /// The single frame of a reply notification, split as the app splits a single reply (lenient).
    private func frame(_ hexText: String, file: StaticString = #filePath, line: UInt = #line) throws -> Frame {
        let frames = try FrameParser.parse(hex(hexText), lenient: true)
        XCTAssertEqual(frames.count, 1, file: file, line: line)
        return try XCTUnwrap(frames.first, file: file, line: line)
    }

    // open_oura device.rs `parses_ring3_firmware`: api 2.0.0, firmware 3.4.3, MAC aa:bb:cc:dd:ee:ff.
    func testFirmwareVector() throws {
        let info = try XCTUnwrap(Replies.firmware(try frame("091202000003040301000105000cffeeddccbbaa")))
        XCTAssertEqual(info.api, "2.0.0")
        XCTAssertEqual(info.firmware, "3.4.3")
        XCTAssertEqual(info.mac, "aa:bb:cc:dd:ee:ff")
        // The other two triples of the same layout (payload[6..9] and [9..12]).
        XCTAssertEqual(info.bootloader, "1.0.1")
        XCTAssertEqual(info.btStack, "5.0.12")
    }

    func testFirmwareVersionBytesAreDecimal() {
        let payload: [UInt8] = [255, 0, 10] + [1, 2, 3] + [0, 0, 0] + [9, 9, 9] + [0x01, 0x23, 0x45, 0x67, 0x89, 0xab]
        let info = Replies.firmware(Frame(tag: 0x09, payload: payload))
        XCTAssertEqual(info, FirmwareInfo(api: "255.0.10", firmware: "1.2.3", bootloader: "0.0.0", btStack: "9.9.9",
                                          mac: "ab:89:67:45:23:01"))
        // Bytes after the 18 are ignored.
        XCTAssertEqual(Replies.firmware(Frame(tag: 0x09, payload: payload + [7, 7])), info)
    }

    func testFirmwareRefusesOtherFrames() {
        let payload = [UInt8](repeating: 1, count: 18)
        XCTAssertNil(Replies.firmware(Frame(tag: 0x09, payload: Array(payload.prefix(17)))), "17 bytes")
        XCTAssertNil(Replies.firmware(Frame(tag: 0x09, payload: [])))
        XCTAssertNil(Replies.firmware(Frame(tag: 0x0d, payload: payload)), "another tag")
        XCTAssertNil(Replies.firmware(Frame(tag: 0x2f, payload: payload)), "another tag")
    }

    // open_oura device.rs `parses_battery`: 89 %.
    func testBatteryVector() throws {
        let battery = Replies.battery(try frame("0d0659000001f00f"), atMs: 1_798_761_590_000)
        XCTAssertEqual(battery, BatchHeader.Battery(percent: 89, chargingProgress: 0, chargingRecommended: 0,
                                                    atMs: 1_798_761_590_000))
    }

    func testBatteryFieldsAndRefusals() {
        XCTAssertEqual(Replies.battery(Frame(tag: 0x0d, payload: [100, 255, 7]), atMs: 5),
                       BatchHeader.Battery(percent: 100, chargingProgress: 255, chargingRecommended: 7, atMs: 5))
        // A percent above 100 is kept as read; the header writes that battery as null.
        XCTAssertEqual(Replies.battery(Frame(tag: 0x0d, payload: [101, 0, 0]), atMs: 5)?.percent, 101)
        XCTAssertNil(Replies.battery(Frame(tag: 0x0d, payload: [89, 0]), atMs: 5), "two bytes")
        XCTAssertNil(Replies.battery(Frame(tag: 0x0d, payload: []), atMs: 5))
        XCTAssertNil(Replies.battery(Frame(tag: 0x2f, payload: [0x2f, 0x02]), atMs: 5), "the keyed refusal")
        XCTAssertNil(Replies.battery(Frame(tag: 0x0c, payload: [89, 0, 0]), atMs: 5))
    }

    // open_oura device.rs `parses_serial`: the padded frame (17 declared, 13 present), status 00, then
    // "XXXXXXXXXXXX".
    func testSerialVector() throws {
        XCTAssertEqual(Replies.productText(try frame("191100585858585858585858585858")), "XXXXXXXXXXXX")
    }

    func testProductTextTrimming() {
        func text(_ body: [UInt8]) -> String? { Replies.productText(Frame(tag: 0x19, payload: [0x00] + body)) }
        XCTAssertEqual(text(Array("HW5TEST".utf8) + [0, 0, 0]), "HW5TEST", "trailing NULs")
        XCTAssertEqual(text(Array("  COR 08 \n".utf8) + [0]), "COR 08", "white space at both ends")
        XCTAssertEqual(text(Array("A\0B".utf8)), "A\0B", "an inner NUL stays")
        XCTAssertEqual(text([0x41, 0xff, 0x42]), "A\u{FFFD}B", "a byte that is not UTF-8")
        XCTAssertNil(text([]), "no text")
        XCTAssertNil(text([0, 0]), "only NULs")
        XCTAssertNil(text(Array("   ".utf8)), "only spaces")
    }

    func testProductTextRefusals() {
        XCTAssertNil(Replies.productText(Frame(tag: 0x19, payload: [])), "no status byte")
        XCTAssertNil(Replies.productText(Frame(tag: 0x19, payload: [0x01] + Array("SERIAL".utf8))), "status 01")
        XCTAssertNil(Replies.productText(Frame(tag: 0x09, payload: [0x00] + Array("SERIAL".utf8))), "another tag")
    }
}
