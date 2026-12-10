// Frame encoding and strict / lenient frame parsing (design v3 G2, "Frames").
//
// Some vectors below are test data ported from open_oura (crates/oura-protocol/src/protocol.rs:416-500,
// device.rs:113-134, and the head `2f0a4208` of events.rs:1205), under its licence:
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

final class CodecFrameTests: XCTestCase {
    private func parse(_ text: String, lenient: Bool) throws -> [Frame] {
        try FrameParser.parse(hex(text), lenient: lenient)
    }

    private func assertLeftover(_ text: String, lenient: Bool, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try parse(text, lenient: lenient), file: file, line: line) { error in
            guard case FrameError.leftoverBytes = error else {
                return XCTFail("expected leftoverBytes, got \(error)", file: file, line: line)
            }
        }
    }

    // open_oura protocol.rs `encodes_and_parses_roundtrip`.
    func testRoundTrip() throws {
        let frame = Frame(tag: 0x2f, payload: [0x2b])
        XCTAssertEqual(frame.encoded(), hex("2f012b"))
        XCTAssertEqual(try FrameParser.parse(frame.encoded(), lenient: false), [frame])
        XCTAssertEqual(try FrameParser.parse(frame.encoded(), lenient: true), [frame])
    }

    func testEncodedEmptyAndLongestPayload() {
        XCTAssertEqual(Frame(tag: 0x29, payload: []).encoded(), [0x29, 0x00])
        let longest = Frame(tag: 0x2f, payload: [UInt8](repeating: 0xab, count: 255))
        XCTAssertEqual(longest.encoded().count, 257)
        XCTAssertEqual(longest.encoded()[1], 0xff)
    }

    // open_oura protocol.rs `parses_concatenated_packets`: a battery reply and a flush reply in one notification.
    func testConcatenatedFrames() throws {
        let expected = [Frame(tag: 0x0d, payload: hex("39000000360f")), Frame(tag: 0x29, payload: [0x00])]
        XCTAssertEqual(try parse("0d0639000000360f290100", lenient: false), expected)
        XCTAssertEqual(try parse("0d0639000000360f290100", lenient: true), expected)
    }

    // open_oura protocol.rs `parse_handles_padding`.
    func testPaddingVector() throws {
        XCTAssertEqual(try parse("250100", lenient: false), [Frame(tag: 0x25, payload: [0x00])])
        XCTAssertEqual(try parse("250100", lenient: true), [Frame(tag: 0x25, payload: [0x00])])
    }

    func testBytesAfterACompleteFrame() throws {
        assertLeftover("25010000", lenient: false)
        XCTAssertEqual(try parse("25010000", lenient: true), [Frame(tag: 0x25, payload: [0x00])])
        assertLeftover("2501000001", lenient: false)
        XCTAssertEqual(try parse("2501000001", lenient: true), [Frame(tag: 0x25, payload: [0x00])])
        // Every whole frame before the trailing bytes is kept.
        XCTAssertEqual(try parse("290100250100ff", lenient: true),
                       [Frame(tag: 0x29, payload: [0x00]), Frame(tag: 0x25, payload: [0x00])])
    }

    // open_oura device.rs `parses_serial`: declared length 17, 13 bytes present. This is the padded frame of G2.
    func testPaddedSerialVector() throws {
        assertLeftover("191100585858585858585858585858", lenient: false)
        let frames = try parse("191100585858585858585858585858", lenient: true)
        XCTAssertEqual(frames, [Frame(tag: 0x19, payload: [0x00] + [UInt8](repeating: 0x58, count: 12))])
        XCTAssertEqual(String(decoding: frames[0].payload.dropFirst(), as: UTF8.self), "XXXXXXXXXXXX")
    }

    // open_oura device.rs `parses_ring3_firmware`: the MAC is at payload offsets 12-17, reversed (G "Replies").
    func testFirmwareReplyVector() throws {
        let frames = try parse("091202000003040301000105000cffeeddccbbaa", lenient: false)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].tag, 0x09)
        XCTAssertEqual(frames[0].payload.count, 18)
        XCTAssertEqual(Array(frames[0].payload[0 ..< 3]), [2, 0, 0])   // api 2.0.0
        XCTAssertEqual(Array(frames[0].payload[3 ..< 6]), [3, 4, 3])   // firmware 3.4.3
        XCTAssertEqual(Array(frames[0].payload[12 ..< 18].reversed()), hex("aabbccddeeff"))
        XCTAssertEqual(try parse("091202000003040301000105000cffeeddccbbaa", lenient: true), frames)
    }

    // open_oura device.rs `parses_battery`: percent, charging_progress, charging_recommended at payload[0..2].
    func testBatteryReplyVector() throws {
        let frames = try parse("0d0659000001f00f", lenient: false)
        XCTAssertEqual(frames, [Frame(tag: 0x0d, payload: hex("59000001f00f"))])
        XCTAssertEqual(frames[0].payload[0], 89)
    }

    func testEmptyNotificationHasNoFrames() throws {
        XCTAssertEqual(try FrameParser.parse([], lenient: false), [])
        XCTAssertEqual(try FrameParser.parse([], lenient: true), [])
    }

    func testZeroLengthFrame() throws {
        XCTAssertEqual(try parse("2900", lenient: false), [Frame(tag: 0x29, payload: [])])
    }

    func testALoneByteIsNeverAFrame() {
        assertLeftover("0c", lenient: false)
        assertLeftover("0c", lenient: true)
        assertLeftover("2f", lenient: true)
    }

    func testStrictRefusesAShortFrame() {
        assertLeftover("0d0659", lenient: false)
        assertLeftover("2f0a4208", lenient: false)
        assertLeftover("2f012b2f", lenient: false)          // a whole frame, then one byte
        assertLeftover("2f012b2f0a4208", lenient: false)    // a whole frame, then a short one
    }

    /// Leniency never applies to 0x2f: a notification whose first byte is 0x2f, or that holds a 0x2f frame
    /// (whole or partial), is parsed strictly even when the caller asks for leniency.
    func testLeniencyNeverAppliesToA2fNotification() {
        assertLeftover("2f0a4208", lenient: true)            // first byte 0x2f, short
        assertLeftover("2f012b00", lenient: true)            // whole 0x2f frame, then a byte
        assertLeftover("0d03590000" + "2f0542", lenient: true)  // partial 0x2f frame after a whole frame
        assertLeftover("290100" + "2f012b" + "0d", lenient: true)  // a whole 0x2f frame in the middle
    }
}
