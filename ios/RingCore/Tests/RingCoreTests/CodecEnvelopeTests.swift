// The envelope algorithm and the fetch summary (design v3 G2; the ten values of A4).
//
// The split-envelope, per-envelope-timestamp, real Ring 5 bundle and summary vectors below are test data
// ported from open_oura (crates/oura-protocol/src/events.rs:1199-1280), under its licence:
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

/// The real Ring 5 extended bundle (open_oura events.rs:1249-1260), as one notification.
let ring5BundleNotification = hex(
    "2fa343a000"
        + "e57e13b4afb6c604ca0000d32c00a243b63b27ce5400"
        + "217f0f01cc16b71956f3385f8533c75a5425"
        + "5d4708bdbe013daf114d15"
        + "f47e10e72eac9555133d255451a806516b3f00"
        + "117f0f01a82ead954f9b3f59874fc8656449"
        + "114608fd0bcf0bb80bdd0c"
        + "d74709e1af013ab8054f1002"
        + "9d7e10c22d8c1e30db572ac21bcb055f963c6c"
        + "bf7f0f014755b44b5102544b4150cd5a6b24"
        + "50470983bd013cd0ec600b01")

/// LEB128 of a value, for building envelopes.
func leb128(_ value: UInt64) -> [UInt8] {
    var v = value
    var out: [UInt8] = []
    repeat {
        var byte = UInt8(v & 0x7f)
        v >>= 7
        if v != 0 { byte |= 0x80 }
        out.append(byte)
    } while v != 0
    return out
}

/// One bundled record: `ctl | tag | ext_len | varint | body`.
func bundled(ctl: UInt8 = 0x11, tag: UInt8 = 0x46, varint: [UInt8], body: [UInt8] = [0xaa]) -> [UInt8] {
    let ext = varint + body
    return [ctl, tag, UInt8(ext.count)] + ext
}

/// An envelope: u16 LE length, then its bytes.
func envelope(_ bytes: [UInt8]) -> [UInt8] {
    [UInt8(bytes.count & 0xff), UInt8(bytes.count >> 8)] + bytes
}

/// The payload of a chunk frame holding `bytes`.
func chunk(_ bytes: [UInt8]) -> [UInt8] { [0x43] + bytes }

final class CodecEnvelopeTests: XCTestCase {
    private func run(_ chunks: [[UInt8]]) -> FetchParse {
        var parser = EnvelopeParser()
        for c in chunks { parser.push(chunkPayload: c) }
        return parser.finish()
    }

    private func assertDamaged(_ chunks: [[UInt8]], file: StaticString = #filePath, line: UInt = #line) {
        let result = run(chunks)
        XCTAssertTrue(result.damaged, "expected a damaged fetch", file: file, line: line)
        XCTAssertEqual(result.records, [], "a damaged fetch is discarded whole", file: file, line: line)
    }

    private func pushFrames(_ notifications: [String], into parser: inout EnvelopeParser) throws {
        for n in notifications {
            for frame in try FrameParser.parse(hex(n), lenient: false) {
                XCTAssertEqual(frame.tag, 0x2f)
                parser.push(chunkPayload: frame.payload)
            }
        }
    }

    // MARK: open_oura vectors

    // events.rs `parses_split_ext_envelope`: one envelope split across two chunk frames.
    func testSplitEnvelope() throws {
        var parser = EnvelopeParser()
        try pushFrames(["2f04430600aa", "2f0643430364bbcc"], into: &parser)
        let result = parser.finish()
        XCTAssertFalse(result.damaged)
        XCTAssertEqual(result.records, [RingRecord(ringMs: 100, tag: 0x43, ctl: 0xaa, body: [0xbb, 0xcc])])
    }

    // events.rs `ext_envelope_timestamp_deltas_reset_per_envelope`: each envelope starts absolute; 100, then 200.
    func testEachEnvelopeStartsAbsolute() throws {
        var parser = EnvelopeParser()
        try pushFrames(["2f09430600aa430364bbcc", "2f0a430700aa4304c801ddee"], into: &parser)
        let result = parser.finish()
        XCTAssertFalse(result.damaged)
        XCTAssertEqual(result.records, [
            RingRecord(ringMs: 100, tag: 0x43, ctl: 0xaa, body: [0xbb, 0xcc]),
            RingRecord(ringMs: 200, tag: 0x43, ctl: 0xaa, body: [0xdd, 0xee]),
        ])
    }

    // events.rs `parses_real_ring5_ext_bundle_like_legacy`, with the ten millisecond values of design v3 A4.
    func testRealRing5Bundle() throws {
        var parser = EnvelopeParser()
        for frame in try FrameParser.parse(ring5BundleNotification, lenient: false) {
            parser.push(chunkPayload: frame.payload)
        }
        let result = parser.finish()
        XCTAssertFalse(result.damaged)
        XCTAssertEqual(result.records.map(\.ringMs), [
            1221433268, 1221433269, 1221457650, 1221463641, 1221463642,
            1221465175, 1221487672, 1221493498, 1221493499, 1221517694,
        ])
        XCTAssertEqual(result.records.map(\.tag), [0x7e, 0x7f, 0x47, 0x7e, 0x7f, 0x46, 0x47, 0x7e, 0x7f, 0x47])
        XCTAssertEqual(result.records.map(\.ctl), [0xe5, 0x21, 0x5d, 0xf4, 0x11, 0x11, 0xd7, 0x9d, 0xbf, 0x50])
        // The reference re-encodes each record as a legacy frame: tag, length, a 4-byte decisecond time,
        // then the same body bytes. Tag and body must agree with it.
        let legacy = [
            "7e123c60ba00ca0000d32c00a243b63b27ce5400",
            "7f123d60ba00cc16b71956f3385f8533c75a5425",
            "47093061ba003daf114d15",
            "7e126c61ba00ac9555133d255451a806516b3f00",
            "7f126d61ba00a82ead954f9b3f59874fc8656449",
            "460a7b61ba00cf0bb80bdd0c",
            "470a5c62ba003ab8054f1002",
            "7e129662ba008c1e30db572ac21bcb055f963c6c",
            "7f129762ba004755b44b5102544b4150cd5a6b24",
            "470a8863ba003cd0ec600b01",
        ].map(hex)
        XCTAssertEqual(result.records.count, legacy.count)
        for (record, frame) in zip(result.records, legacy) {
            XCTAssertEqual(record.tag, frame[0])
            XCTAssertEqual(record.body, Array(frame[6...]))
        }
        // The two records of the golden vector (A4) are the sixth and seventh.
        XCTAssertEqual(result.records[5], RingRecord(ringMs: 1221465175, tag: 0x46, ctl: 0x11, body: hex("cf0bb80bdd0c")))
        XCTAssertEqual(result.records[6], RingRecord(ringMs: 1221487672, tag: 0x47, ctl: 0xd7, body: hex("3ab8054f1002")))
    }

    func testRealBundleSplitAtEveryByteGivesTheSameRecords() throws {
        let payload = try FrameParser.parse(ring5BundleNotification, lenient: false)[0].payload
        let whole = run([payload]).records
        let stream = Array(payload.dropFirst())
        for cut in 0 ... stream.count {
            let result = run([chunk(Array(stream[..<cut])), chunk(Array(stream[cut...]))])
            XCTAssertFalse(result.damaged, "cut at \(cut)")
            XCTAssertEqual(result.records, whole, "cut at \(cut)")
        }
        // One byte per chunk.
        XCTAssertEqual(run(stream.map { chunk([$0]) }).records, whole)
    }

    // MARK: Envelope rules

    func testDeltaAndAbsoluteThreshold() {
        let records = run([chunk(envelope(
            bundled(varint: leb128(5_000_000_000))
                + bundled(varint: leb128(99_999_999))      // below 100,000,000: a delta
                + bundled(varint: leb128(100_000_000))     // absolute
                + bundled(varint: leb128(0))               // a delta of 0
        ))]).records
        XCTAssertEqual(records.map(\.ringMs), [5_000_000_000, 5_099_999_999, 100_000_000, 100_000_000])
    }

    func testFirstRecordOfAnEnvelopeIsAbsoluteEvenWhenSmall() {
        let result = run([chunk(envelope(bundled(varint: leb128(1_000_000_000)))
                                + envelope(bundled(varint: leb128(7)) + bundled(varint: leb128(3))))])
        XCTAssertFalse(result.damaged)
        XCTAssertEqual(result.records.map(\.ringMs), [1_000_000_000, 7, 10])
    }

    func testACounterRestartIsNotDamage() {
        let result = run([chunk(envelope(bundled(varint: leb128(9_000_000_000)))
                                + envelope(bundled(varint: leb128(1_000))))])
        XCTAssertFalse(result.damaged)
        XCTAssertEqual(result.records.map(\.ringMs), [9_000_000_000, 1_000])
    }

    func testEmptyEnvelopeAndEmptyFetch() {
        XCTAssertEqual(run([]).records, [])
        XCTAssertFalse(run([]).damaged)
        let result = run([chunk([0x00, 0x00] + envelope(bundled(varint: leb128(1_000_000_000))) + [0x00, 0x00])])
        XCTAssertFalse(result.damaged)
        XCTAssertEqual(result.records.map(\.ringMs), [1_000_000_000])
    }

    func testOneAndTwoTrailingBytesInAnEnvelopeAreIgnored() {
        for trailing in [[0x11], [0x11, 0x46]] as [[UInt8]] {
            let result = run([chunk(envelope(bundled(varint: leb128(1_000_000_000)) + trailing))])
            XCTAssertFalse(result.damaged, "trailing \(trailing)")
            XCTAssertEqual(result.records.count, 1)
        }
    }

    func testARecordWithAnEmptyBody() {
        let result = run([chunk(envelope(bundled(varint: leb128(1_000_000_000), body: [])))])
        XCTAssertFalse(result.damaged)
        XCTAssertEqual(result.records, [RingRecord(ringMs: 1_000_000_000, tag: 0x46, ctl: 0x11, body: [])])
    }

    func testLengthPrefixSplitAcrossChunks() {
        let env = envelope(bundled(varint: leb128(1_000_000_000)) + bundled(varint: leb128(1)))
        let result = run([chunk([env[0]]), chunk([env[1]]), chunk(Array(env[2...]))])
        XCTAssertFalse(result.damaged)
        XCTAssertEqual(result.records.map(\.ringMs), [1_000_000_000, 1_000_000_001])
    }

    func testTheLargestVarintIsAccepted() {
        // 2^53 - 1 is the largest value; its LEB128 is seven 0xff bytes then 0x0f.
        XCTAssertEqual(leb128((1 << 53) - 1), [0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x0f])
        let ok = run([chunk(envelope(bundled(varint: leb128((1 << 53) - 1))))])
        XCTAssertFalse(ok.damaged)
        XCTAssertEqual(ok.records.map(\.ringMs), [(1 << 53) - 1])
    }

    func testANonCanonicalVarintIsAccepted() {
        // 0x80 0x00 is a two-byte zero; it ends within the ext bytes.
        let result = run([chunk(envelope(bundled(varint: leb128(1_000_000_000)) + bundled(varint: [0x80, 0x00])))])
        XCTAssertFalse(result.damaged)
        XCTAssertEqual(result.records.map(\.ringMs), [1_000_000_000, 1_000_000_000])
    }

    func testAJumpOfExactly180DaysIsAccepted() {
        let start: UInt64 = 1_000_000_000
        let result = run([chunk(envelope(bundled(varint: leb128(start)))
                                + envelope(bundled(varint: leb128(start + 15_552_000_000))))])
        XCTAssertFalse(result.damaged)
        XCTAssertEqual(result.records.map(\.ringMs), [start, start + 15_552_000_000])
    }

    // MARK: Damage, one case at a time (G2 rule 6), and rule 7: discarded whole

    func testDamageTagBelow0x41() {
        assertDamaged([chunk(envelope(bundled(varint: leb128(1_000_000_000))
                                      + bundled(tag: 0x40, varint: leb128(1))))])
        // 0x41 itself is a record tag.
        XCTAssertFalse(run([chunk(envelope(bundled(tag: 0x41, varint: leb128(1))))]).damaged)
    }

    func testDamageExtLengthOverrunsItsEnvelope() {
        var record = bundled(varint: leb128(1_000_000_000), body: [0xaa, 0xbb])
        record[2] += 1   // ext_len one past the end of the envelope
        assertDamaged([chunk(envelope(record))])
    }

    func testDamageVarintDoesNotEndWithinTheExtBytes() {
        assertDamaged([chunk(envelope([0x11, 0x46, 0x03, 0x80, 0x80, 0x80]))])
        assertDamaged([chunk(envelope([0x11, 0x46, 0x00]))])   // ext_len 0: no varint at all
    }

    func testDamageVarintLongerThanTenBytes() {
        // Ten continuation bytes, then a terminator: 11 bytes, inside a longer ext.
        assertDamaged([chunk(envelope([0x11, 0x46, 0x0c] + [UInt8](repeating: 0x80, count: 10) + [0x00, 0xaa]))])
        // Ten bytes that end the varint are accepted (a zero written long).
        let ten = [UInt8](repeating: 0x80, count: 9) + [0x00]
        XCTAssertFalse(run([chunk(envelope([0x11, 0x46, 0x0b] + ten + [0xaa]))]).damaged)
    }

    func testDamageVarintValueAt2Pow53() {
        assertDamaged([chunk(envelope(bundled(varint: leb128(1 << 53))))])
        assertDamaged([chunk(envelope(bundled(varint: leb128(UInt64.max))))])
        // Bits above 2^63 in a tenth byte.
        assertDamaged([chunk(envelope(bundled(varint: [UInt8](repeating: 0x80, count: 9) + [0x7f])))])
    }

    func testDamageSumAt2Pow53() {
        let base: UInt64 = (1 << 53) - 10
        assertDamaged([chunk(envelope(bundled(varint: leb128(base)) + bundled(varint: leb128(10))))])
        let ok = run([chunk(envelope(bundled(varint: leb128(base)) + bundled(varint: leb128(9))))])
        XCTAssertFalse(ok.damaged)
        XCTAssertEqual(ok.records.last?.ringMs, (1 << 53) - 1)
    }

    /// Round 3 item 12: a delta sum past 2^53 that continues a skipped chain is skipped with it, not damage.
    /// Its base, stored near 2^53, would otherwise damage every fetch while it stays in the buffer.
    func testASumPast2Pow53OnASkippedBaseIsSkipped() {
        let start: UInt64 = 1_000_000_000
        let base: UInt64 = (1 << 53) - 10
        let parse = run([chunk(envelope(bundled(varint: leb128(start)))
                               + envelope(bundled(varint: leb128(base)) + bundled(varint: leb128(10)) + bundled(varint: leb128(20)))
                               + envelope(bundled(varint: leb128(start + 1_200_000))))])
        XCTAssertFalse(parse.damaged)
        XCTAssertEqual(parse.records.map(\.ringMs), [start, start + 1_200_000])
        XCTAssertEqual(parse.skipped.map(\.ringMs), [base, 1 << 53, (1 << 53) + 20])
    }

    func testDamagePartialLengthPrefixAtTheSummary() {
        assertDamaged([chunk(envelope(bundled(varint: leb128(1_000_000_000))) + [0x05])])
    }

    func testDamagePartialEnvelopeAtTheSummary() {
        let env = envelope(bundled(varint: leb128(1_000_000_000)))
        assertDamaged([chunk(Array(env.dropLast()))])
        assertDamaged([chunk([0x05, 0x00])])   // a length with no envelope bytes at all
    }

    /// WP-D (critic-far-future-record-cursor-1): a jump of more than 180 days skips that record; it no longer
    /// damages the fetch. The check is against the highest ring_ms the fetch delivered before (skipped ones
    /// included), and a delta from a skipped record is skipped with it.
    func testAJumpOfMoreThan180DaysIsSkipped() {
        let start: UInt64 = 1_000_000_000
        let jump = start + 15_552_000_001
        // Across envelopes.
        let across = run([chunk(envelope(bundled(varint: leb128(start))) + envelope(bundled(varint: leb128(jump))))])
        XCTAssertFalse(across.damaged)
        XCTAssertEqual(across.records.map(\.ringMs), [start])
        XCTAssertEqual(across.skipped.map(\.ringMs), [jump])
        // Inside one envelope, through a delta chain is impossible (deltas are below 10^8), but an absolute
        // value inside the envelope can jump.
        let inside = run([chunk(envelope(bundled(varint: leb128(start)) + bundled(varint: leb128(jump))))])
        XCTAssertEqual(inside.records.map(\.ringMs), [start])
        XCTAssertEqual(inside.skipped.map(\.ringMs), [jump])
        // A delta from a skipped record shares its base and is skipped too (this kept jump + 5 before the WP-D
        // review); a step back below the highest is kept.
        let after = run([chunk(envelope(bundled(varint: leb128(start)) + bundled(varint: leb128(jump))
                                        + bundled(varint: leb128(5)) + bundled(varint: leb128(start + 7))))])
        XCTAssertEqual(after.records.map(\.ringMs), [start, start + 7])
        XCTAssertEqual(after.skipped.map(\.ringMs), [jump, jump + 5])
        // The first record of a fetch has nothing before it: never skipped.
        XCTAssertEqual(run([chunk(envelope(bundled(varint: leb128((1 << 53) - 1))))]).skipped, [])
        // Damage still discards everything, skips included.
        let damaged = run([chunk(envelope(bundled(varint: leb128(start)) + bundled(varint: leb128(jump)))), [0x42]])
        XCTAssertTrue(damaged.damaged)
        XCTAssertEqual(damaged.records, [])
    }

    /// WP-D review (P2): a corrupt far-past record hides nothing after it. Before, the record after it was checked
    /// against it alone and skipped for good.
    func testAFarPastRecordDoesNotSkipTheRecordAfterIt() {
        let base: UInt64 = 200 * 86_400_000   // a counter past 180 days
        let parse = run([chunk(envelope(bundled(varint: leb128(base))) + envelope(bundled(varint: leb128(5)))
                               + envelope(bundled(varint: leb128(base + 1_200_000))))])
        XCTAssertEqual(parse.records.map(\.ringMs), [base, 5, base + 1_200_000])
        XCTAssertEqual(parse.skipped, [])
    }

    /// A genuine idle gap of more than 180 days loses the first envelope after it, and only that (accepted cost of
    /// the WP-D review): the next envelope is checked against the highest delivered, the skipped one included.
    func testAGenuineIdleGapLosesOnlyItsFirstEnvelope() {
        let base: UInt64 = 1_000_000_000
        let woke = base + 181 * 86_400_000
        let parse = run([chunk(envelope(bundled(varint: leb128(base)))
                               + envelope(bundled(varint: leb128(woke)) + bundled(varint: leb128(1_200_000)))
                               + envelope(bundled(varint: leb128(woke + 200_000_000)) + bundled(varint: leb128(1_200_000))))])
        XCTAssertEqual(parse.records.map(\.ringMs), [base, woke + 200_000_000, woke + 201_200_000])
        XCTAssertEqual(parse.skipped.map(\.ringMs), [woke, woke + 1_200_000])
    }

    func testDamageChunkPayloadWithoutThe43SubTag() {
        assertDamaged([[0x42] + envelope(bundled(varint: leb128(1_000_000_000)))])
        assertDamaged([[]])
        // A good chunk, then a bad one: the whole fetch is damaged.
        assertDamaged([chunk(envelope(bundled(varint: leb128(1_000_000_000)))), envelope(bundled(varint: leb128(1)))])
    }

    func testDamageDiscardsRecordsParsedBeforeIt() {
        var parser = EnvelopeParser()
        parser.push(chunkPayload: chunk(envelope(bundled(varint: leb128(1_000_000_000)))))
        parser.push(chunkPayload: chunk(envelope(bundled(tag: 0x10, varint: leb128(1)))))
        // Later good chunks do not undo the damage.
        parser.push(chunkPayload: chunk(envelope(bundled(varint: leb128(1_000_000_500)))))
        let result = parser.finish()
        XCTAssertTrue(result.damaged)
        XCTAssertEqual(result.records, [])
    }

    // MARK: Summary

    // events.rs `parses_ext_batch_summary`.
    func testSummaryVector() throws {
        let frames = try FrameParser.parse(hex("2f0a420800039e0e00000000"), lenient: false)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(FetchSummary.parse(frames[0]),
                       FetchSummary(count: 8, progress: 3, bytesLeft: 3742, buffer: 0, result: 0))
    }

    func testSummaryResultFF() {
        let frame = Frame(tag: 0x2f, payload: hex("42 0000 00 00000000 00 ff"))
        XCTAssertEqual(FetchSummary.parse(frame)?.result, 0xff)
        let full = Frame(tag: 0x2f, payload: hex("42 3412 07 78563412 01 ff"))
        XCTAssertEqual(FetchSummary.parse(full),
                       FetchSummary(count: 0x1234, progress: 7, bytesLeft: 0x12345678, buffer: 1, result: 0xff))
    }

    func testNotASummary() {
        XCTAssertNil(FetchSummary.parse(Frame(tag: 0x2e, payload: hex("420800039e0e00000000"))))
        XCTAssertNil(FetchSummary.parse(Frame(tag: 0x2f, payload: hex("430800039e0e00000000"))))
        XCTAssertNil(FetchSummary.parse(Frame(tag: 0x2f, payload: hex("420800039e0e000000"))))   // 9 bytes
        XCTAssertNil(FetchSummary.parse(Frame(tag: 0x2f, payload: [])))
        XCTAssertNotNil(FetchSummary.parse(Frame(tag: 0x2f, payload: hex("420800039e0e0000000000"))))   // 11 bytes
    }
}
