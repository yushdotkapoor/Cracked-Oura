// The ORB1 container (design v3 A1; the golden vector of A4; amendment 2 B-A1), BatchFile.serial(ofBody:)
// (amendment 3 C3-G3) and BatchSplit (amendment 1 G2-4).
//
// The two record bodies cf0bb80bdd0c and 3ab8054f1002 come from a real Ring 5 bundle in the tests of open_oura
// (crates/oura-protocol/src/events.rs:1256-1257 and :1273-1274, test parses_real_ring5_ext_bundle_like_legacy),
// used here as test data under its licence:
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

final class CodecBatchFileTests: XCTestCase {
    /// The golden vector of design v3 A4: 105 bytes.
    static let golden = hex(
        "4f524231390000007b2276223a312c2262617463685f6964223a2230303030303030302d303030302d343030302d383030302d"
            + "303030303030303030303031227d020000005714ce480000000046110306cf0bb80bdd0c386cce480000000047d703063ab8"
            + "054f1002")
    static let goldenSha256 = "1bb804ddc47e76c569116cfb9fe397bd5c9836509ca29b3b637d4b9a80f885fb"
    /// Deliberately incomplete: it tests framing only, never header validation.
    static let goldenHeader = Array(#"{"v":1,"batch_id":"00000000-0000-4000-8000-000000000001"}"#.utf8)
    static let goldenRecords = [
        RingRecord(ringMs: 1221465175, tag: 0x46, ctl: 0x11, body: hex("cf0bb80bdd0c")),
        RingRecord(ringMs: 1221487672, tag: 0x47, ctl: 0xd7, body: hex("3ab8054f1002")),
    ]

    func testGoldenVector() {
        XCTAssertEqual(Self.goldenHeader.count, 57)
        let body = BatchFile.encode(headerJSON: Self.goldenHeader, records: Self.goldenRecords)
        XCTAssertEqual(body, Self.golden)
        XCTAssertEqual(body.count, 105)
        XCTAssertEqual(hexString(TestSHA256().sha256(body)), Self.goldenSha256)
    }

    /// From the ring's bytes to the golden vector: the bundle's sixth and seventh records, as the envelope
    /// parser delivers them, encode to exactly the shared bytes.
    func testGoldenVectorFromTheParsedBundle() throws {
        var parser = EnvelopeParser()
        for frame in try FrameParser.parse(ring5BundleNotification, lenient: false) {
            parser.push(chunkPayload: frame.payload)
        }
        let records = parser.finish().records
        XCTAssertEqual(BatchFile.encode(headerJSON: Self.goldenHeader, records: Array(records[5 ... 6])), Self.golden)
    }

    /// Amendment 2 B-A1: flags 0x03 and the record's ctl for every record.
    func testFlags0x03AndCtlForEveryRecord() throws {
        var parser = EnvelopeParser()
        for frame in try FrameParser.parse(ring5BundleNotification, lenient: false) {
            parser.push(chunkPayload: frame.payload)
        }
        var records = parser.finish().records
        records.append(RingRecord(ringMs: 1, tag: 0x41, ctl: 0x00, body: []))
        records.append(RingRecord(ringMs: (1 << 53) - 1, tag: 0xff, ctl: 0xff, body: [UInt8](repeating: 9, count: 255)))
        let header = Array("{}".utf8)
        let body = BatchFile.encode(headerJSON: header, records: records)
        // Walk the container by hand.
        XCTAssertEqual(Array(body[0 ..< 4]), Array("ORB1".utf8))
        XCTAssertEqual(Array(body[4 ..< 8]), [2, 0, 0, 0])
        XCTAssertEqual(Array(body[8 ..< 10]), header)
        XCTAssertEqual(Array(body[10 ..< 14]), [UInt8(records.count), 0, 0, 0])
        var offset = 14
        for record in records {
            let ringMs = (0 ..< 8).reduce(UInt64(0)) { $0 | UInt64(body[offset + $1]) << (8 * UInt64($1)) }
            XCTAssertEqual(ringMs, record.ringMs)
            XCTAssertEqual(body[offset + 8], record.tag)
            XCTAssertEqual(body[offset + 9], record.ctl, "ctl as delivered")
            XCTAssertEqual(body[offset + 10], 0x03, "flags")
            XCTAssertEqual(Int(body[offset + 11]), record.body.count)
            XCTAssertEqual(Array(body[(offset + 12) ..< (offset + 12 + record.body.count)]), record.body)
            offset += 12 + record.body.count
        }
        XCTAssertEqual(offset, body.count, "nothing after the last record")
    }

    func testZeroRecords() {
        XCTAssertEqual(BatchFile.encode(headerJSON: Array("{}".utf8), records: []), hex("4f524231 02000000 7b7d 00000000"))
    }

    // MARK: serial(ofBody:)

    private func body(serial: Any) throws -> [UInt8] {
        let header = try JSONSerialization.data(withJSONObject: ["ring": ["serial": serial], "v": 1])
        return BatchFile.encode(headerJSON: Array(header), records: Self.goldenRecords)
    }

    func testSerialOfAFullBatch() {
        let header = CodecBatchHeaderTests.vectorHeader().json()
        XCTAssertEqual(BatchFile.serial(ofBody: BatchFile.encode(headerJSON: header, records: Self.goldenRecords)),
                       "SYNTHETIC0001")
        XCTAssertEqual(BatchFile.serial(ofBody: BatchFile.encode(headerJSON: header, records: [])), "SYNTHETIC0001")
    }

    func testSerialEdges() throws {
        XCTAssertEqual(BatchFile.serial(ofBody: try body(serial: "A")), "A")
        XCTAssertEqual(BatchFile.serial(ofBody: try body(serial: String(repeating: "z9", count: 16))), String(repeating: "z9", count: 16))
        XCTAssertNil(BatchFile.serial(ofBody: try body(serial: "")))
        XCTAssertNil(BatchFile.serial(ofBody: try body(serial: String(repeating: "A", count: 33))))
        XCTAssertNil(BatchFile.serial(ofBody: try body(serial: "SYN?0001")))
        XCTAssertNil(BatchFile.serial(ofBody: try body(serial: "SYN 0001")))
        XCTAssertNil(BatchFile.serial(ofBody: try body(serial: "SYNTHÉTIC")))
        XCTAssertNil(BatchFile.serial(ofBody: try body(serial: 12345)))
        XCTAssertNil(BatchFile.serial(ofBody: try body(serial: NSNull())))
    }

    func testSerialOfAnUnreadableHeaderIsNil() {
        let good = BatchFile.encode(headerJSON: CodecBatchHeaderTests.vectorHeader().json(), records: [])
        XCTAssertNil(BatchFile.serial(ofBody: Self.golden), "the golden header has no ring")
        XCTAssertNil(BatchFile.serial(ofBody: []))
        XCTAssertNil(BatchFile.serial(ofBody: Array(good.prefix(7))))
        XCTAssertNil(BatchFile.serial(ofBody: Array(good.prefix(100))), "header runs past the end")
        var badMagic = good
        badMagic[3] = UInt8(ascii: "2")
        XCTAssertNil(BatchFile.serial(ofBody: badMagic))
        XCTAssertNil(BatchFile.serial(ofBody: BatchFile.encode(headerJSON: [0x7b], records: [])), "header_len 1")
        XCTAssertNil(BatchFile.serial(ofBody: BatchFile.encode(headerJSON: Array("not json".utf8), records: [])))
        XCTAssertNil(BatchFile.serial(ofBody: BatchFile.encode(headerJSON: Array("[1,2]".utf8), records: [])))
        XCTAssertNil(BatchFile.serial(ofBody: BatchFile.encode(headerJSON: [0x7b, 0xff, 0xfe, 0x7d], records: [])))
        var huge = good
        huge.replaceSubrange(4 ..< 8, with: [0x01, 0x40, 0x00, 0x00])   // 16385
        XCTAssertNil(BatchFile.serial(ofBody: huge + [UInt8](repeating: 0x20, count: 20000)))
    }

    // MARK: BatchSplit (amendment 1 G2-4)

    private func records(_ count: Int, bodyLength: Int = 2) -> [RingRecord] {
        (0 ..< count).map { RingRecord(ringMs: UInt64($0), tag: 0x46, ctl: 0x11, body: [UInt8](repeating: 1, count: bodyLength)) }
    }

    func testSplitAt8000And8001Records() {
        let exactly = records(8000)
        XCTAssertEqual(BatchSplit.parts(exactly).map(\.count), [8000])
        let oneMore = records(8001)
        let parts = BatchSplit.parts(oneMore)
        XCTAssertEqual(parts.map(\.count), [8000, 1])
        XCTAssertEqual(parts.flatMap { $0 }, oneMore, "delivery order kept")
        XCTAssertEqual(BatchSplit.parts(records(16001)).map(\.count), [8000, 8000, 1])
    }

    func testSplitAtTheByteLimit() {
        // 7,116 records of 267 bytes and one of 28 bytes make exactly 1,900,000 bytes: one part.
        let full = records(7116, bodyLength: 255) + [RingRecord(ringMs: 9, tag: 0x46, ctl: 0, body: [UInt8](repeating: 2, count: 16))]
        XCTAssertEqual(full.reduce(0) { $0 + 12 + $1.body.count }, 1_900_000)
        XCTAssertEqual(BatchSplit.parts(full).map(\.count), [7117])
        // One more byte in the last record closes the part before it.
        var over = full
        over[over.count - 1].body.append(3)
        XCTAssertEqual(BatchSplit.parts(over).map(\.count), [7116, 1])
        // Another record after an exactly full part starts a new part.
        XCTAssertEqual(BatchSplit.parts(full + records(1, bodyLength: 0)).map(\.count), [7117, 1])
        // Every part is within both limits and nothing is lost or reordered.
        let mixed = records(20000, bodyLength: 120)
        let parts = BatchSplit.parts(mixed)
        XCTAssertEqual(parts.flatMap { $0 }, mixed)
        for part in parts {
            XCTAssertLessThanOrEqual(part.count, 8000)
            XCTAssertLessThanOrEqual(part.reduce(0) { $0 + 12 + $1.body.count }, 1_900_000)
        }
        XCTAssertEqual(parts.map(\.count), [8000, 8000, 4000])
        XCTAssertEqual(BatchSplit.parts(records(20000, bodyLength: 255)).map(\.count), [7116, 7116, 5768])
    }

    func testSplitOfNothing() {
        XCTAssertEqual(BatchSplit.parts([]).count, 0)
        XCTAssertEqual(BatchSplit.parts(records(1)).map(\.count), [1])
    }

    /// With a header of at most 16,384 bytes every part is under the server's 2 MiB body limit (G2-4).
    func testAFullPartIsUnderTheBodyLimit() {
        let part = BatchSplit.parts(records(7200, bodyLength: 255))[0]
        let body = BatchFile.encode(headerJSON: [UInt8](repeating: 0x20, count: 16384), records: part)
        XCTAssertLessThanOrEqual(body.count, 2_097_152)
    }
}
