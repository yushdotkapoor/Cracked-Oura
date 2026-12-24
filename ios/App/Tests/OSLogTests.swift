// The log's scrubbing (design v3 G2 "Logging").
//
// The key 4431967d8bacc2659743142b68391d9a (also as base64, RDGWfYuswmWXQxQraDkdmg==), the nonce
// 0e2d6a0a08c99b4365f458e6e97382 and the authentication block a38a8772d3acb6db5c2b516dd56987c8 are test data from
// open_oura, https://github.com/Th0rgal/open_oura at commit e57c43c (crates/oura-protocol/src/auth.rs:69-75 and
// crates/oura-link/src/client.rs:939-943), used here under its licence:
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
@testable import OuraRing

final class OSLogTests: XCTestCase {
    func testOrdinaryLinesPassUnchanged() {
        for line in [
            "fetch done: 412 records, 3 chunks, 1840 ms",
            "upload 200 new 412 in 35 ms",
            "summary result 0 bytes_left 0",
            "sealed 6f1c2a34-9b7e-4c1d-8a2f-0123456789ab at 1782043215250",
            "frame tag 2f len 17",
            "att error 15",
            "",
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), line)
        }
    }

    func testKeysBlocksAndHashesAreRedacted() {
        let key = "4431967d8bacc2659743142b68391d9a"
        let cases = [
            "key \(key)",
            "key=\(key).",
            "k\(key)",
            "KEY \(key.uppercased())",
            "sha bdf60c75ce75c838145176c02d80c213148a23fbea90f47c30a5404497f16a3f end",
            "fingerprint bdf60c75ce75c838",
            "nonce 0e2d6a0a08c99b4365f458e6e97382",
        ]
        for line in cases {
            let out = LogScrubber.scrub(line)
            XCTAssertTrue(out.contains("<redacted>"), out)
            XCTAssertFalse(out.lowercased().contains("4431967d"), out)
            XCTAssertFalse(out.contains("bdf60c75"), out)
            XCTAssertFalse(out.contains("0e2d6a0a"), out)
        }
        XCTAssertEqual(LogScrubber.scrub("key \(key) stored"), "key <redacted> stored")
    }

    func testFramesAreRedactedInEveryCommonSpelling() {
        // The install frame `24 10 <key>` and the authenticate frame `2f 11 2d <block>` must never be shown.
        let install = "24 10 44 31 96 7d 8b ac c2 65 97 43 14 2b 68 39 1d 9a"
        XCTAssertEqual(LogScrubber.scrub("write \(install) ok"), "write <redacted> ok")
        XCTAssertEqual(LogScrubber.scrub("write 2f 11 2d a3 8a 87 72"), "write <redacted>")
        XCTAssertEqual(LogScrubber.scrub("write 2f 11 2d"), "write <redacted>")
        XCTAssertEqual(LogScrubber.scrub("write 2f:11:2d:a3:8a"), "write <redacted>")
        XCTAssertEqual(LogScrubber.scrub("write [0x2f, 0x11, 0x2d, 0xa3]"), "write [<redacted>]")
        XCTAssertEqual(LogScrubber.scrub("write 2F,11,2D,A3"), "write <redacted>")
        XCTAssertEqual(LogScrubber.scrub("2f112da38a8772d3acb6db5c2b516dd56987c8"), "<redacted>")
        // Swift's own description of a byte array is decimal; a frame of three or more bytes below 100 is caught too.
        XCTAssertFalse(LogScrubber.scrub("wrote [47, 17, 45, 99]").contains("47, 17"))
    }

    func testTheKeyIsRedactedInTheSpellingsItIsShownAndPrintedIn() {
        let key = hex("4431967d8bacc2659743142b68391d9a")
        let pairs = key.map { String(format: "%02x", $0) }
        let fours = stride(from: 0, to: 16, by: 2).map { pairs[$0] + pairs[$0 + 1] }
        let eights = stride(from: 0, to: 8, by: 2).map { fours[$0] + fours[$0 + 1] }
        let cases = [
            "key " + fours.joined(separator: " "),          // the eight groups of four shown to the owner
            "key " + fours.joined(separator: "-"),
            "key " + fours.joined(separator: "\t"),
            "key " + fours.joined(separator: "  "),
            "key " + pairs.joined(separator: "-"),
            "key " + pairs.joined(separator: "."),
            "key <" + eights.joined(separator: " ") + ">",  // Data's description
            "key \(key)",                                   // [68, 49, 150, ...]
            "key " + Data(key).base64EncodedString(),
            "key=" + fours.joined(separator: "_") + ";",
        ]
        for line in cases {
            let out = LogScrubber.scrub(line)
            XCTAssertTrue(out.contains("<redacted>"), out)
            for part in ["4431", "967d", "8bac", "68, 49", "150", "RDGW", "ZXQx"] {
                XCTAssertFalse(out.contains(part), "\(part) left in: \(out)")
            }
            XCTAssertFalse(out.contains(where: { $0.isNumber }), "digits left in: \(out)")
        }
        XCTAssertEqual(LogScrubber.scrub("frame 2f112d0102 sent"), "frame <redacted> sent")
        XCTAssertEqual(LogScrubber.scrub("wrote [47, 17, 45, 150]"), "wrote [<redacted>]")
    }

    // MARK: Rule 2, linked groups of 16 bytes, whatever the grouping (finding: ` | ` passed)

    func testTheKeyIsRedactedWhateverItsGroupingAndSeparator() {
        let key = hex("4431967d8bacc2659743142b68391d9a")
        let digits = key.map { String(format: "%02x", $0) }.joined()
        /// The 32 digits in groups of `size`, the last one perhaps shorter.
        func grouped(_ size: Int) -> [String] {
            stride(from: 0, to: 32, by: size).map { start in
                let from = digits.index(digits.startIndex, offsetBy: start)
                return String(digits[from ..< digits.index(from, offsetBy: min(size, 32 - start))])
            }
        }
        var cases: [String] = []
        // Groups of 10 or 12 digits are neither a frame (rule 3) nor 16 in a row (rule 1): only the
        // total of 16 bytes (rule 2) catches them.
        for size in [2, 4, 8, 10, 12, 16] {
            for separator in [" | ", " / ", ", ", "::", " - ", "\t|\t", "\u{2192}", " \u{2502} ", ";", "\n"] {
                cases.append("key " + grouped(size).joined(separator: separator) + " end")
                cases.append("key " + grouped(size).joined(separator: separator).uppercased() + " end")
            }
        }
        cases.append("key " + key.map { String($0) }.joined(separator: " | ") + " end")  // decimal bytes
        cases.append("key " + key.map { String(format: "0x%02X", $0) }.joined(separator: " ") + " end")
        for line in cases {
            let out = LogScrubber.scrub(line)
            XCTAssertTrue(out.hasPrefix("key ") && out.contains("<redacted>"), out)
            XCTAssertFalse(out.contains(where: { $0.isNumber }), "digits left in: \(out)")
        }
        XCTAssertEqual(LogScrubber.scrub("key " + grouped(2).joined(separator: " | ") + " stored"), "key <redacted> stored")
        // NSData's description.
        XCTAssertEqual(LogScrubber.scrub("key {length = 16, bytes = 0x4431967d 8bacc265 9743142b 68391d9a}"),
                       "key {length = 16, bytes = <redacted>}")
    }

    func testBytesPrintedWithoutALeadingZeroAreCountedAsBytes() {
        // `String(byte, radix: 16)`: a byte below 0x10 has one digit. The key then has fewer than 32
        // digits, and a group of one digit at the head is no frame (reviewer's finding, their two keys).
        let lowKey: [UInt8] = [0x44, 0x01, 0x96, 0x0d, 0x8b, 0xac, 0x02, 0x65, 0x97, 0x03, 0x14, 0x2b, 0x08, 0x39,
                               0x1d, 0x9a]
        let low2: [UInt8] = [0x04, 0x31, 0x96, 0x7d, 0x8b, 0x0c, 0xc2, 0x65, 0x97, 0x43, 0x14, 0x2b, 0x68, 0x39,
                             0x1d, 0x9a]
        for key in [lowKey, low2] {
            for separator in [" ", ", ", ":", " | ", "-", "\t"] {
                let spelled = key.map { String($0, radix: 16) }.joined(separator: separator)
                XCTAssertEqual(LogScrubber.scrub("key " + spelled + " end"), "key <redacted> end", spelled)
                XCTAssertEqual(LogScrubber.scrub("key " + spelled.uppercased()), "key <redacted>", spelled)
            }
        }
        XCTAssertEqual(LogScrubber.scrub("key 44 1 96 d 8b ac 2 65 97 3 14 2b 8 39 1d 9a"), "key <redacted>")
        // Sixteen groups hold 16 bytes, whatever their size; fifteen groups of one digit hold 15 and pass.
        // (A word after them whose head is a hex digit would be the 16th, glued to letters: `... 5 end`.)
        let fifteen = (1 ... 15).map { String($0 % 10) }.joined(separator: " ")
        XCTAssertEqual(LogScrubber.scrub("counts " + fifteen + " ok"), "counts " + fifteen + " ok")
        XCTAssertEqual(LogScrubber.scrub("counts " + fifteen + " 6 end"), "counts <redacted> end")
        // A group of nine digits (too long for a frame) holds five bytes: three are 15 and pass, one more
        // group of one digit makes 16.
        XCTAssertEqual(LogScrubber.scrub("n 123456789 123456789 123456789 ok"), "n 123456789 123456789 123456789 ok")
        XCTAssertEqual(LogScrubber.scrub("n 123456789 123456789 123456789 1 ok"), "n <redacted> ok")
    }

    func testQuotedBytesLongSeparatorsAndWordsWithoutLeadingZerosAreRedacted() {
        // Round 1 findings 1 and 5: `", "` has four characters, ` -> ` too, and `e` in a chain of 16-bit
        // words stands for two bytes; each let the key, or half of it, pass.
        let key = hex("4431967d8bacc2659743142b68391d9a")
        let pairs = key.map { String(format: "%02x", $0) }
        let fours = stride(from: 0, to: 16, by: 2).map { pairs[$0] + pairs[$0 + 1] }
        for (line, expected) in [
            // How Swift prints `bytes.map { String(format: "%02x", $0) }`, Python's repr of such a list,
            // and the same once more inside a JSON string.
            ("key \(pairs)", #"key ["<redacted>"]"#),
            ("key [" + pairs.map { "'\($0)'" }.joined(separator: ", ") + "]", "key ['<redacted>']"),
            ("key [" + pairs.map { #"\"\#($0)\""# }.joined(separator: ", ") + "]", #"key [\"<redacted>\"]"#),
            ("key \(fours) end", #"key ["<redacted>"] end"#),
            (#"write ["2f", "11", "2d", "a3", "8a", "87", "72"]"#, #"write ["<redacted>"]"#),
            ("write ['24', '10', '44', '31']", "write ['<redacted>']"),
            // Spaces do not count towards a separator's three characters.
            ("write 2f -> 11 -> 2d -> a3", "write <redacted>"),
            ("key " + pairs.joined(separator: " -> ") + " end", "key <redacted> end"),
            ("key " + fours.joined(separator: "    ") + " end", "key <redacted> end"),
            // 16-bit words without their leading zeros; seven of them hold 14 bytes and pass.
            ("install 68c0:47ef:71a7:e:ce02:93ec:479f:d256", "install <redacted>"),
            ("install 68c0:47ef:71a7:e:ce02:93ec:479f", "install 68c0:47ef:71a7:e:ce02:93ec:479f"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
    }

    func testADateOrTimeInsideTheChainCountsAndGoesWithIt() {
        // Finding F2: the last three bytes read as 12:34:56 and were kept, which left 13 groups.
        for (line, expected) in [
            ("key 44:1:96:d:8b:ac:2:65:97:3:14:2b:8:12:34:56 end", "key <redacted> end"),
            ("key 44:31:96:7d:8b:ac:c2:65:97:43:14:2b:8:12:34:56 end", "key <redacted> end"),
            ("key 44 1 96 d 8b ac 2 12:34:56 65 97 3 14 2b 8 39 end", "key <redacted> end"),
            // A date with its time counts with each field: 9 + 4 + 3 bytes.
            ("key 44 1 96 d 8b ac 2 65 97 2026-12-08 18:25:48 end", "key <redacted> end"),
            // A fraction of three digits holds two bytes: 11 + 3 + 2.
            ("key 44 1 96 d 8b ac 2 65 97 3 14 18:25:48.364 end", "key <redacted> end"),
            // Short of 16 bytes the date or time is kept, and still ends a frame.
            ("key 44 1 96 d 8b ac 2 65 2026-12-08 18:25:48 ok", "key 44 1 96 d 8b ac 2 65 2026-12-08 18:25:48 ok"),
            ("write 2f 11 2d 12:34:56 ok", "write <redacted> 12:34:56 ok"),
            ("write 2f 11 12:34:56 2d 3c ok", "write 2f 11 12:34:56 2d 3c ok"),
            ("at 3 4 2026-12-08 18:25:48", "at 3 4 2026-12-08 18:25:48"),
            // A UUID still ends the chain: 15 groups before it pass, and it stays.
            ("key 44 1 96 d 8b ac 2 65 97 3 14 2b 8 39 1d 6f1c2a34-9b7e-4c1d-8a2f-0123456789ab",
             "key 44 1 96 d 8b ac 2 65 97 3 14 2b 8 39 1d 6f1c2a34-9b7e-4c1d-8a2f-0123456789ab"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
    }

    // MARK: Rule 2 glued to letters (round 4: `f"key{k.hex(' ')}"` writes `key7f 37 b9 ...`)

    func testGroupsGluedToLettersAreCounted() {
        for (line, expected) in [
            // The hex tail of the word before (the chain after it holds 15 bytes) and the hex head of the word
            // after, standing for the key's first and last bytes.
            ("key7f 37 b9 2 b4 8 b2 6 37 e3 bb 6 cf 10 1c f0 end", "key<redacted> end"),
            ("eb 8 26 19 4 9c 9f c 85 d1 b1 3d f1 a0 62 f2x ok", "<redacted> ok"),
            ("x5ed3:8a9c:e73:aec6:7:418c:160:f72ay ok", "x<redacted> ok"),
            // 32-bit words without their leading zeros: `2e9cc2` holds 4 bytes.
            ("keyef3bca89 65574944 b982b901 6a6f6119 ok", "key<redacted> ok"),
            ("47f2a597 841a92e2 73a022 a68dbdffx ok", "<redacted> ok"),
            ("68e7ef15 2e9cc2 77b3edea ebf536e9 1 ok", "<redacted> ok"),
            // The 24 frame of the key, glued: the chain after `key24` holds 17 bytes, so the `24` stays.
            ("key24 10 44 31 96 7d 8b ac c2 65 97 43 14 2b 68 39 1d 9a ok", "key24 <redacted> ok"),
            // A word whose tail or head the chain does not need stays whole.
            ("write 44 31 96 7d 8b ac c2 65 97 43 14 2b 68 39 1d 9a end", "write <redacted> end"),
            ("id 6f1c2a34-9b7e-4c1d-8a2f-0123456789ab-44-31 end", "id <redacted> end"),
            // Read as words, the chain after the tail holds 16 bytes without it; read as bytes it does not.
            ("xab 5ed3:8a9c:e73:aec6:7:418c:160:f72a ok", "xab <redacted> ok"),
            ("xab 47f2a597 841a92e2 73a022 a68dbdff ok", "xab <redacted> ok"),
            // Read as 32-bit words, the chain holds 16 bytes only with the tail, its second group of five
            // to eight digits.
            ("xab12345 1234a 1 2 3 ok", "x<redacted> ok"),
            // So with the tail, the only one with a letter.
            ("xab12345 12345 67890 1 2 ok", "x<redacted> ok"),
            // Glued groups count toward 16 bytes only, not toward a frame.
            ("x2f 11 2d", "x2f 11 2d"),
            ("11 2d 2fold", "11 2d 2fold"),
            // What this costs: a word whose head is hex after 15 bytes is the 16th, and two groups of five to
            // eight digits with a letter among them read the chain as 32-bit words. Without a letter they are
            // decimal counts or durations, and alone a build number; those read as bytes.
            ("counts 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 end", "counts <redacted>"),
            ("ids 1 2 12345 5678b ok", "ids <redacted> ok"),
            ("ids 1 2 12345 56789 ok", "ids 1 2 12345 56789 ok"),
            ("ids 1 2 3 1234a ok", "ids 1 2 3 1234a ok"),
            ("iOS 18.2 (22C152) didDiscoverServices", "iOS 18.2 (22C152) didDiscoverServices"),
            ("drain 535/1016 1% 146435 ms", "drain 535/1016 1% 146435 ms"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
        // Seeded: the same 500 keys each run, in each grouping, glued in each of the six ways.
        var random = SplitMix(state: 0x61ce_d6e0_0b17_e5a1)
        var failures = 0
        var example = ""
        for _ in 0 ..< 500 {
            let key = (0 ..< 16).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            let words16 = stride(from: 0, to: 16, by: 2).map {
                String(UInt16(key[$0]) << 8 | UInt16(key[$0 + 1]), radix: 16)
            }
            let words32 = stride(from: 0, to: 16, by: 4).map { (i: Int) -> String in   // typed: Swift 6.3 times out
                String(UInt32(key[i]) << 24 | UInt32(key[i + 1]) << 16 | UInt32(key[i + 2]) << 8 | UInt32(key[i + 3]),
                       radix: 16)
            }
            let shown: [(pieces: [String], separator: String, perPiece: Int)] = [
                (key.map { String($0, radix: 16) }, " ", 1), (key.map { String(format: "%02x", $0) }, ":", 1),
                (key.map { String($0, radix: 16) }, "-", 1), (key.map { String($0) }, ":", 1),
                (words16, ":", 2), (words32, " ", 4), (["24", "10"] + key.map { String(format: "%02x", $0) }, " ", 1),
            ]
            for (pieces, separator, perPiece) in shown {
                for (before, after) in [("key", ""), ("", "x"), ("v2key", ""), ("x", "y"), ("", "ms"), ("id", "")] {
                    let line = "got " + before + pieces.joined(separator: separator) + after + " ok"
                    let out = LogScrubber.scrub(line)
                    if showsEightKeyBytes(out, pieces, separator, perPiece: perPiece) {
                        failures += 1
                        if example.isEmpty { example = "\(line) -> \(out)" }
                    }
                }
            }
        }
        XCTAssertEqual(failures, 0, example)
    }

    // MARK: Rule 4, escapes (finding: `\x44\x31...` passed)

    func testEscapedBytesAreRedacted() {
        let key = hex("4431967d8bacc2659743142b68391d9a")
        XCTAssertEqual(LogScrubber.scrub("key " + key.map { String(format: "\\x%02x", $0) }.joined() + " end"),
                       "key <redacted> end")
        XCTAssertEqual(LogScrubber.scrub("key " + key.map { String(format: "\\X%02X", $0) }.joined()), "key <redacted>")
        XCTAssertEqual(LogScrubber.scrub("key " + key.map { String(format: "%%%02X", $0) }.joined()), "key <redacted>")
        // Python's repr of the key: printable bytes stand between the escapes.
        XCTAssertEqual(LogScrubber.scrub(#"key b'D1\x96}\x8b\xac\xc2e\x97C\x14+h9\x1d\x9a'"#), "key b'<redacted>'")
        // A frame of three escaped bytes, with a separator of up to three characters.
        XCTAssertEqual(LogScrubber.scrub(#"write \x2f\x11\x2d"#), "write <redacted>")
        XCTAssertEqual(LogScrubber.scrub(#"write \x2f, \x11, \x2d ok"#), "write <redacted> ok")
    }

    // MARK: Rule 7, Python's bytes literal (finding: printable bytes after the last escape passed)

    func testTheInsideOfABytesLiteralWithAnEscapeIsRedactedWhole() {
        for (line, expected) in [
            // The reviewer's two: a printable tail after the last escape, and printable runs of four or
            // more between escapes.
            (#"key b'\x96\x8b\x14+h9D1'"#, "key b'<redacted>'"),
            (#"key b'\x96ABCD\x8b\xac\xc2eFGHI\x97\x14'"#, "key b'<redacted>'"),
            (#"key b'D1\x96}\x8b\xac\xc2e\x97C\x14+h9\x1d\x9a' stored"#, "key b'<redacted>' stored"),
            // One escape is enough; Python's other quotes; an escaped quote does not close it.
            (#"got b'\x01' ok"#, "got b'<redacted>' ok"),
            (#"got b"it's\x96 tail" ok"#, #"got b"<redacted>" ok"#),
            (#"got b'\x96\'+tail' ok"#, "got b'<redacted>' ok"),
            (#"got bytearray(b'\x96abc') ok"#, "got bytearray(b'<redacted>') ok"),
            (#"got [b'\x96a', B'\X8bb'] ok"#, "got [b'<redacted>', B'<redacted>'] ok"),
            // Nothing inside is kept, not even a UUID.
            (#"got b'6f1c2a34-9b7e-4c1d-8a2f-0123456789ab\x01' ok"#, "got b'<redacted>' ok"),
            // No closing quote: up to the end of the line, and the next line is judged on its own.
            ("got b'\\x96+h9D1\nnext line", "got b'<redacted> next line"),
            ("got b'\\x96+h9D1", "got b'<redacted>"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
        // Without a `\x` escape a literal of up to 7 characters is ordinary text: a doubled backslash is a
        // backslash. (8 or more go, `testABytesLiteralOfEightBytesOrMoreGoesWithoutAnEscape`.)
        for line in [#"got b'hello' ok"#, "got b'' ok", #"path b'C:\\x' ok"#, #"got b'a\nb\tc' ok"#,
                     #"it's b' or b""#] {
            XCTAssertEqual(LogScrubber.scrub(line), line)
        }
        // Across the cut at 500 bytes (the line has 503).
        let long = String(repeating: "y ", count: 240) + #"b'\x96\x8b\x14+h9D1' ok"#
        XCTAssertEqual(long.utf8.count, 503)
        XCTAssertEqual(LogScrubber.scrub(long), String(repeating: "y ", count: 240) + "b'<redacted>' ok")
    }

    // MARK: Rule 7 without an escape (round 3 major: a key of 16 printable bytes passed whole)

    func testABytesLiteralOfEightBytesOrMoreGoesWithoutAnEscape() {
        for (line, expected) in [
            // The reviewer's, and the same literal plain, in a list and as a dict key.
            ("18:25:48 key (b'5I_?iu+~wgzUANe}',) 18:25:49", "18:25:48 key (b'<redacted>',) 18:25:49"),
            ("key b'5I_?iu+~wgzUANe}' ok", "key b'<redacted>' ok"),
            ("got [b'5I_?iu+~wgzUANe}']", "got [b'<redacted>']"),
            ("{b'5I_?iu+~wgzUANe}': 1}", "{b'<redacted>': 1}"),
            // Python's other quote, an escaped quote and a backslash inside; the JSON form.
            (#"key b"it's 5I_?iu+~" ok"#, #"key b"<redacted>" ok"#),
            (#"key b'\'\\5I_?iu+~' ok"#, "key b'<redacted>' ok"),
            (#"{"k":"b\"5I_?iu+~wgzUANe}\""}"#, #"{"k":"b\"<redacted>\""}"#),
            // At the bound: 8 characters go, 7 stay; with no closing quote, up to the end of the line.
            ("got b'abcdefgh' ok", "got b'<redacted>' ok"),
            ("got b'abcdefg' ok", "got b'abcdefg' ok"),
            ("got b'abcdefgh\nnext", "got b'<redacted> next"),
            ("got b'abcdefg\nnext", "got b'abcdefg next"),
            // With no escape to show whether the literal is escaped once more, a quote after a doubled
            // backslash may be an escaped quote (`\\'`), so it does not close: up to the end of the line.
            (#"key b'ab\\' ok"#, "key b'<redacted>"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
        // Seeded: the same 2,000 keys of printable bytes each run, in each form.
        var random = SplitMix(state: 0x5eed_9a1e_b17e_0007)
        var failures = 0
        var example = ""
        for _ in 0 ..< 2_000 {
            let key = (0 ..< 16).map { _ in UInt8(0x20 + random.next() % 95) }
            let (literal, quote) = pythonRepr(key)
            let redacted = "b" + quote + "<redacted>" + quote
            for (line, expected) in [(literal, redacted), ("(" + literal + ",)", "(" + redacted + ",)"),
                                     ("[" + literal + "]", "[" + redacted + "]"),
                                     ("{" + literal + ": 1}", "{" + redacted + ": 1}")] {
                // A key that ends in a backslash ends its literal so, and the rest of the line goes too.
                let toTheEnd = line.components(separatedBy: literal)[0] + "b" + quote + "<redacted>"
                for prefix in ["key ", "18:25:48 key ", ""] {
                    let out = LogScrubber.scrub(prefix + line + " ok")
                    if out == prefix + expected + " ok"
                        || (literal.hasSuffix(#"\\"# + quote) && out == prefix + toTheEnd) { continue }
                    failures += 1
                    if example.isEmpty { example = "\(prefix + line) -> \(LogScrubber.scrub(prefix + line + " ok"))" }
                }
            }
        }
        XCTAssertEqual(failures, 0, example)
    }

    // MARK: Rule 7 glued to a word (round 4: `f"key{k!r}"` writes `keyb'...'`)

    func testABytesLiteralGluedToAWordIsRedacted() {
        for (line, expected) in [
            (#"keyb'\x01\xda\xa5`d\'5' ok"#, "keyb'<redacted>' ok"),
            ("v2keyb'5I_?iu+~wgzUANe}' ok", "v2keyb'<redacted>' ok"),
            (#"idB"\x96it's" ok"#, #"idB"<redacted>" ok"#),
            // A raw bytes literal goes as well, and so may quoted text after a word that ends in `b`.
            (#"got rb'\x96' ok"#, "got rb'<redacted>' ok"),
            ("the 'web' interface is 'x'", "the 'web'<redacted>'x'"),
            // Short and without an escape, it stays.
            ("the 'web' or 'x'", "the 'web' or 'x'"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
        // Seeded: the same 2,000 keys each run, every other one printable, glued before and after.
        var random = SplitMix(state: 0x91ae_d0b1_7e5e_ed05)
        var failures = 0
        var example = ""
        for index in 0 ..< 2_000 {
            let key = (0 ..< 16).map { _ in
                index % 2 == 0 ? UInt8(truncatingIfNeeded: random.next()) : UInt8(0x20 + random.next() % 95)
            }
            let (literal, quote) = pythonRepr(key)
            let redacted = "b" + quote + "<redacted>" + quote
            for (before, after) in [("key", ""), ("", "x"), ("v2key", ""), ("x", "y"), ("", "ms"), ("id", "")] {
                let line = "got " + before + literal + after + " ok"
                let out = LogScrubber.scrub(line)
                // A key that ends in a backslash takes the rest of the line (see the test above).
                if out == "got " + before + redacted + after + " ok"
                    || (literal.hasSuffix(#"\\"# + quote) && out == "got " + before + "b" + quote + "<redacted>") {
                    continue
                }
                failures += 1
                if example.isEmpty { example = "\(line) -> \(out)" }
            }
        }
        XCTAssertEqual(failures, 0, example)
    }

    // MARK: Rule 7 before any other rule (finding F1: rule 4 took `(b'` and left the tail)

    func testALiteralRightAfterPunctuationOrBytesIsRedactedWhole() {
        for (line, expected) in [
            // The reviewer's four.
            (#"key (b'\x96\x8b\x14+h9D1', 16)"#, "key (b'<redacted>', 16)"),
            (#"got [b'\x96\x8b\x14+h9D1']"#, "got [b'<redacted>']"),
            (#"{b'\x96\x8b\x14+h9D1': 1}"#, "{b'<redacted>': 1}"),
            (#"args=(b'\x96\x8b\x14+h9D1',)"#, "args=(b'<redacted>',)"),
            // Several escapes and a printable tail, in a tuple, a list and as a dict key.
            (#"key (b'D1\x96}\x8b\xac\xc2e\x97C\x14+h9\x1d\x9a', 16)"#, "key (b'<redacted>', 16)"),
            (#"keys [b'\x96ABCD\x8b\xac\xc2eFGHI\x97\x14', B"\x01\x02\x03tail"]"#, #"keys [b'<redacted>', B"<redacted>"]"#),
            (#"{b'\x96\x8b\xac\xc2+h9D1\x1d\x9a': 1, b'\x01\x02\x03ok': 2}"#, "{b'<redacted>': 1, b'<redacted>': 2}"),
            // Whatever stands just before the `b` cannot take it: escapes, linked groups, base64.
            (#"\x01\x02\x03(b'\x96+h9D1')"#, "<redacted>(b'<redacted>')"),
            (#"key 44 31 96 7d 8b ac c2 65 97 43 14 2b 68 39 1d 9a b'\x96+h9D1'"#, "key <redacted> b'<redacted>'"),
            (#"token QUJDREVGR0hJSktMTU5PUA+b'\x96\x8b+h9D1'"#, "token <redacted>b'<redacted>'"),  // `+` is base64
            // A `b"` inside a literal is part of its inside; the search goes on after the closing quote.
            (#"got b'\x01 b"\x02' ok" and b'\x03'"#, #"got b'<redacted>' ok" and b'<redacted>'"#),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
    }

    func testEscapesLinkedToALiteralGoWithIt() {
        // Finding F3(a): the literal ends at its quote, and two escapes after it passed on their own.
        for (line, expected) in [
            (#"got b'\x01\x02\x03'\x04\x05 ok"#, "got b'<redacted>'<redacted> ok"),
            (#"got b'\x01'\x04 ok"#, "got b'<redacted>'<redacted> ok"),
            (#"got b'\x01', \x04 ok"#, "got b'<redacted>', <redacted> ok"),
            (#"got b'\x01'%41+\x42 ok"#, "got b'<redacted>'<redacted> ok"),
            // The same before the `b`.
            (#"got \x04\x05(b'\x01') ok"#, "got <redacted>(b'<redacted>') ok"),
            (#"got \x04 b'\x01' ok"#, "got <redacted> b'<redacted>' ok"),
            (#"got %41%42 b'\x01' ok"#, "got <redacted> b'<redacted>' ok"),
            // As in rule 4, up to three characters that start a word before the first escape go too.
            (#"key D1\x96(b'\x01') ok"#, "key <redacted>(b'<redacted>') ok"),
            (#"key 2D1\x96(b'\x01') ok"#, "key <redacted>(b'<redacted>') ok"),
            (#"key 12D1\x96(b'\x01') ok"#, "key 12D1<redacted>(b'<redacted>') ok"),  // no word start within three
            (#"key D1 \x96(b'\x01') ok"#, "key D1 <redacted>(b'<redacted>') ok"),
            // Between two literals, once.
            (#"got b'\x01' \x04 b'\x02' ok"#, "got b'<redacted>' <redacted> b'<redacted>' ok"),
            (#"got b'\x01'b'\x02' ok"#, "got b'<redacted>'b'<redacted>' ok"),
            // Three characters between still link (they stay, as `, ` above); four or a line break do not.
            (#"got b'\x01'abc\x04 ok"#, "got b'<redacted>'abc<redacted> ok"),
            (#"got \x04a((b'\x01') ok"#, "got <redacted>a((b'<redacted>') ok"),
            (#"got b'\x01'abcd\x04 ok"#, #"got b'<redacted>'abcd\x04 ok"#),
            ("got b'\\x01'\n\\x04\\x05 ok", #"got b'<redacted>' \x04\x05 ok"#),
            (#"got \x04ab((b'\x01') ok"#, #"got \x04ab((b'<redacted>') ok"#),
            ("got \\x04\n(b'\\x01') ok", #"got \x04 (b'<redacted>') ok"#),
            // A literal without a closing quote ends at the line break, which links nothing.
            ("got b'\\x01\n\\x04 ok", #"got b'<redacted> \x04 ok"#),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
    }

    func testRandomKeysAsPythonReprInATupleAListOrADictKeyLeaveNoByte() {
        // Seeded, so that every run checks the same 2,000 keys.
        var random = SplitMix(state: 0x0123_4567_89ab_cdef)
        var failures = 0
        var example = ""
        for _ in 0 ..< 2_000 {
            let key = (0 ..< 16).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            let (literal, quote) = pythonRepr(key)
            XCTAssertTrue(literal.contains(#"\x"#), literal)
            let redacted = "b" + quote + "<redacted>" + quote
            for (line, expected) in [("(" + literal + ", 16)", "(" + redacted + ", 16)"),
                                     ("[" + literal + "]", "[" + redacted + "]"),
                                     ("{" + literal + ": 1}", "{" + redacted + ": 1}")] {
                for prefix in ["key ", "args=", "", "got 2f 11 "] where LogScrubber.scrub(prefix + line) != prefix + expected {
                    failures += 1
                    if example.isEmpty { example = "\(prefix + line) -> \(LogScrubber.scrub(prefix + line))" }
                }
            }
        }
        XCTAssertEqual(failures, 0, example)
    }

    // MARK: Rule 7 escaped once more (round 2 finding 2: `\\xca` was read as a backslash and an `x`)

    func testABytesLiteralEscapedOnceMoreIsRedactedWhole() {
        for (line, expected) in [
            // The reviewer's, as a JSON string or a debug description writes the tuple.
            (#"(b'\\xca\\x80t98D\\xce\\xfdXs=IJx\\x8b\\x9e', 16)"#, "(b'<redacted>', 16)"),
            // Python's other quote, which JSON writes `\"`; a doubled escaped quote does not close a literal,
            // a doubled backslash before the quote does.
            (#"{"k":"b\"it's\\x96\\x8b+h9D1\""}"#, #"{"k":"b\"<redacted>\""}"#),
            (#"(b'\\x96\\'\"+h9D1', 16)"#, "(b'<redacted>', 16)"),
            (#"(b'\\x96\\\\', 16)"#, "(b'<redacted>', 16)"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
        // Seeded: the same 2,000 keys each run, their repr escaped as JSON escapes a string.
        var random = SplitMix(state: 0x7e57_d0b1_ed0e_5ca9)
        var failures = 0
        var example = ""
        for _ in 0 ..< 2_000 {
            let key = (0 ..< 16).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            let (literal, quote) = pythonRepr(key)
            let doubled = literal.replacingOccurrences(of: #"\"#, with: #"\\"#).replacingOccurrences(of: "\"", with: #"\""#)
            let mark = quote == "'" ? "'" : #"\""#
            let redacted = "b" + mark + "<redacted>" + mark
            for (line, expected) in [("(" + doubled + ", 16)", "(" + redacted + ", 16)"),
                                     ("[" + doubled + "]", "[" + redacted + "]"),
                                     ("{" + doubled + ": 1}", "{" + redacted + ": 1}")]
                where LogScrubber.scrub(line) != expected {
                failures += 1
                if example.isEmpty { example = "\(line) -> \(LogScrubber.scrub(line))" }
            }
        }
        XCTAssertEqual(failures, 0, example)
    }

    // MARK: Rule 6, base64 (finding: base64 of the 16 bytes passed)

    func testBase64OfSixteenBytesIsRedactedWithOrWithoutPadding() {
        let key = Data(hex("4431967d8bacc2659743142b68391d9a")).base64EncodedString()
        XCTAssertEqual(key, "RDGWfYuswmWXQxQraDkdmg==", "no digit, no + or /: only the padding gave it away before")
        let unpadded = String(key.dropLast(2))
        // 16 bytes with + and / in their base64, and the URL-safe spelling of it.
        let signs = Data(hex("fbefbe0f7fff3c4dfbefbe0f7fff3c4d")).base64EncodedString()
        XCTAssertTrue(signs.contains("+") && signs.contains("/"), signs)
        let urlSafe = signs.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        for (line, expected) in [("key " + key, "key <redacted>"), ("key " + unpadded, "key <redacted>"),
                                 ("key=" + unpadded + ";", "key=<redacted>;"), ("key " + signs, "key <redacted>"),
                                 ("key " + urlSafe + " end", "key <redacted> end"),
                                 ("token \"" + unpadded + "\"", "token \"<redacted>\"")] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
        // URL-safe without a digit, read as camel case but for its `-` and `_`, which are signs as `+` and `/` are.
        let camelLike = "AbcDef-GhiJkl_MnoPqrSw"
        XCTAssertEqual(Data(base64Encoded: camelLike.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "==")?.count, 16)
        XCTAssertEqual(LogScrubber.scrub("key " + camelLike + " end"), "key <redacted> end")
    }

    // MARK: A base64 key whose head another rule takes (finding: rule 5 took 8 characters, 16 were left)

    func testABase64KeyWhoseHeadAnotherRuleTakesGoesWhole() {
        let key = "bfae6fDf/WXeZqOh/DovYw=="
        let hexHead = "0123456789abcDEF+WXeZw=="  // 16 hex digits first: rule 1
        for spelling in [key, hexHead] { XCTAssertEqual(Data(base64Encoded: spelling)?.count, 16, spelling) }
        let unpadded = String(key.dropLast(2))
        let urlSafe = unpadded.replacingOccurrences(of: "/", with: "_")
        for (line, expected) in [
            ("key=" + key, "key=<redacted>"),  // the project lead's example
            ("key=" + unpadded, "key=<redacted>"),
            ("key=" + urlSafe + ";", "key=<redacted>;"),
            ("key " + key + " ok", "key <redacted> ok"),
            // The head taken by rule 3 (a frame), rule 1 and rule 4.
            ("got 2f 11 2d " + key + " ok", "got <redacted> ok"),
            ("got 2f 11 2d " + urlSafe, "got <redacted>"),
            ("key " + hexHead + " end", "key <redacted> end"),
            (#"key \x41\x42\x43RDGWfYuswmWXQxQraDkdmg end"#, "key <redacted> end"),
            // The rest of the run stops before a kept item, as rule 6's run does.
            ("write 2f 11 2d-6f1c2a34-9b7e-4c1d-8a2f-0123456789ab", "write <redacted>6f1c2a34-9b7e-4c1d-8a2f-0123456789ab"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
    }

    // MARK: Base64 as JSON and URLs write it (round 1 finding 2: `\/` and `%2F` cut the run)

    func testABase64KeyEscapedForJSONOrAURLGoesWhole() throws {
        let signs = Data(hex("fbefbe0f7fff3c4dfbefbe0f7fff3c4d"))
        let json = String(decoding: try JSONEncoder().encode(["key": signs]), as: UTF8.self)
        XCTAssertTrue(json.contains(#"\/"#), json)
        // + and / inside, not at the head, where rule 4 would take them with `k=` as its lead.
        let mixed = try XCTUnwrap(Data(base64Encoded: "RDGWfYus+wmWX/xQraDkdg=="))
        XCTAssertEqual(mixed.count, 16)
        let query = try XCTUnwrap(mixed.base64EncodedString()
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        XCTAssertEqual(query, "RDGWfYus%2BwmWX%2FxQraDkdg%3D%3D")
        for (line, expected) in [
            (json, #"{"key":"<redacted>"}"#),
            (#"{"key":"bfae6fDf\/WXeZqOh\/DovYw=="}"#, #"{"key":"<redacted>"}"#),  // the head goes to rule 5
            (#"{"key":"bfae6fDf\/WXeZqOh\/DovYw"}"#, #"{"key":"<redacted>"}"#),
            (#"{"key":"fbe+vg9\/\/zxN++\/+D3\/\/PE0="}"#, #"{"key":"<redacted>"}"#),
            (#"{"key":"\/WXeZqOh\/DovYwbfae6fDf=="}"#, #"{"key":"<redacted>"}"#),
            ("GET /x?k=" + query + "&y=1 HTTP/1.1", "GET /x?k=<redacted>&y=1 HTTP/1.1"),
            ("GET /x?k=" + query.lowercased() + "&y=1", "GET /x?k=<redacted>&y=1"),
            // Padding is all that makes (a) take this run (no digit or sign, letters that read as camel
            // case), in either case as a URL writes it (round 3 survivor R24); without it the run stays.
            ("GET /x?k=AbcdEfghIjklMnopQrstUv%3d%3d&y=1", "GET /x?k=<redacted>&y=1"),
            ("GET /x?k=AbcdEfghIjklMnopQrstUv%3D%3D&y=1", "GET /x?k=<redacted>&y=1"),
            ("GET /x?k=AbcdEfghIjklMnopQrstUv&y=1", "GET /x?k=AbcdEfghIjklMnopQrstUv&y=1"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
    }

    // MARK: Rule 6's second part (round 1 finding 3: keys the first part left whole)

    func testWhatRule6sFirstPartLeavesOfAKeyIsRedacted() {
        let same = ""
        for (line, expected) in [
            // The reviewer's: letters that read as camel case, standard and URL-safe, and no capital.
            ("{oNfSzDjWlvGfjeEbEdKvLg: 1}", "{<redacted>: 1}"),
            ("key yfoPcAlAdtXwslrjxcbimw batch 3", "key <redacted> batch 3"),
            ("key axpqmem+abtqp4t765hgpw==", "key <redacted>"),
            // No small letter; no capital with a digit and no padding; letters only with padding.
            ("key AXPQMEM+ABTQP4T765HGPQ==", "key <redacted>"),
            ("key axpqmem-abtqp4t765hgpw end", "key <redacted> end"),
            ("key axpqmemsabtqpttrrhgpqw== end", "key <redacted> end"),
            // Three capitals among the last 22 characters, the last of them A, Q, g or w.
            ("key abcdefGhijklmNopqrStuw end", "key <redacted> end"),
            ("key xyzabcdefGhijklmNopqrStuw end", "key <redacted> end"),  // the last 22 of a longer run
            // 22 characters of their own need nothing more: two capitals, one `=`.
            ("key abcdefGhijklmnopqrStuw end", "key <redacted> end"),
            ("key axpqmemsabtqpttrrhgpqw= end", "key <redacted> end"),
            // Glued to up to three letters or digits they need nothing more either (round 4).
            ("key xabcdefGhijklmnopqrStuw end", "key <redacted> end"),
            ("key xaxpqmemsabtqpttrrhgpqw= end", "key <redacted> end"),
            ("key keyabcdefGhijklmnopqrStuw end", "key <redacted> end"),
            ("key abcdefGhijklmnopqrStuwxyz end", "key <redacted> end"),
            // What this costs: a word of up to 25 letters with such a letter in its 22nd to 25th place.
            ("ble connectionStateDidChange", "ble <redacted>"),
            // After a sign that they start with, nothing is glued to them.
            ("key wxyz/bcdefghijklmnopqrstuw end", "key <redacted> end"),
            // A last character that cannot end 16 bytes, and 21 characters, are no key. (Glued to four letters
            // that do not end in `key`, with two capitals, `wxyz<key>` passes: a known limit, listed in the
            // header and not asserted here.)
            ("key abcdefGhijklmNopqrStux end", same),
            ("key bcdefGhijklmNopqrStuw end", same),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected == same ? line : expected, line)
        }
        for spelling in ["oNfSzDjWlvGfjeEbEdKvLg", "yfoPcAlAdtXwslrjxcbimw", "axpqmem+abtqp4t765hgpw",
                         "AXPQMEM+ABTQP4T765HGPQ", "axpqmemsabtqpttrrhgpqw", "abcdefGhijklmNopqrStuw"] {
            XCTAssertEqual(Data(base64Encoded: spelling + "==")?.count, 16, spelling)
        }
    }

    func testRandomKeysInBase64LeaveNoRunOfTwelveOfTheirCharacters() {
        // Seeded, so that every run checks the same 3,000 keys, each in seven spellings and six places.
        var random = SplitMix(state: 0x0f6a_f00b_a5e0_5eed)
        let hexDigits = Array("0123456789abcdefABCDEF")
        func pick(_ characters: [Character]) -> Character { characters[Int(random.next() % UInt64(characters.count))] }
        var checked = 0
        var failures: [String] = []
        for round in 0 ..< 3_000 {
            var standard = Array(Data((0 ..< 16).map { _ in UInt8(truncatingIfNeeded: random.next()) }).base64EncodedString())
            // Every other key gets a head that another rule takes: 8 to 15 hex digits (rule 5) or 16 to 18
            // (rule 1) before a sign, or a frame of two-digit groups (rule 3). Only characters before the
            // 22nd change, so it is still the base64 of 16 bytes.
            if round % 2 == 1 {
                let kind = random.next() % 3
                if kind < 2 {
                    let count = kind == 0 ? 8 + Int(random.next() % 8) : 16 + Int(random.next() % 3)
                    for index in 0 ..< count { standard[index] = pick(hexDigits) }
                    standard[count] = pick(["+", "/"])
                } else {
                    for index in 0 ..< 3 + Int(random.next() % 2) {
                        standard[3 * index] = pick(hexDigits)
                        standard[3 * index + 1] = pick(hexDigits)
                        standard[3 * index + 2] = pick(["+", "/"])
                    }
                }
            }
            let padded = String(standard)
            XCTAssertEqual(Data(base64Encoded: padded)?.count, 16, padded)
            let unpadded = String(padded.dropLast(2))
            let urlSafe = String(unpadded.map { $0 == "+" ? "-" : $0 == "/" ? "_" : $0 })
            // As JSON writes `/`, and as a URL query writes `+`, `/` and `=`.
            let json = { (text: String) in text.replacingOccurrences(of: "/", with: #"\/"#) }
            let query = { (text: String) in
                text.replacingOccurrences(of: "+", with: "%2B").replacingOccurrences(of: "/", with: "%2F")
                    .replacingOccurrences(of: "=", with: "%3D")
            }
            for spelling in [padded, unpadded, urlSafe, json(padded), json(unpadded), query(padded), query(unpadded)] {
                let characters = Array(spelling)
                for (prefix, suffix) in [("key ", ""), ("key=", ";"), ("token \"", "\" ok"), ("(", ", 16)"), ("[", "]"),
                                         ("at 2026-12-08 18:25:48 ", " done")] {
                    checked += 1
                    let out = LogScrubber.scrub(prefix + spelling + suffix)
                    let left = (0 ... characters.count - 12).contains { out.contains(String(characters[$0 ..< $0 + 12])) }
                    // Rule 4 takes up to three characters before a URL escape near the start (`(f2%2B...`), so
                    // the end of the prefix may go too.
                    let shapes = (spelling.contains("%") ? 0 ... 3 : 0 ... 0)
                        .map { String(prefix.dropLast($0)) + "<redacted>" + suffix }
                    if left || !shapes.contains(out) {
                        failures.append("\(prefix + spelling + suffix) -> \(out)")
                    }
                }
            }
        }
        XCTAssertEqual(checked, 21_000 * 6)
        XCTAssertEqual(failures.count, 0, failures.prefix(5).joined(separator: "\n"))
    }

    // MARK: Rule 6(b) inside a run, and alone (round 2 finding 1: a key with base64 characters after it, or
    // alone with no digit and fewer than three capitals, passed whole)

    func testABase64KeyBetweenSignsOrAloneIsRedacted() {
        for spelling in ["qmjaifyr+f1atqwt8kag2w", "jibxjzujqlMcBetyqtmxaw", "jibxjzujqlmcbetyqtmxaw",
                         "/ibxjzujqlmcbetyqtmxaw"] {
            XCTAssertEqual(Data(base64Encoded: spelling + "==")?.count, 16, spelling)
        }
        for (line, expected) in [
            // The reviewer's four.
            ("POST /api/ring/keys/qmjaifyr+f1atqwt8kag2w/install 200", "POST <redacted> 200"),
            ("key_qmjaifyr+f1atqwt8kag2w_v2 done", "<redacted> done"),
            ("ring abc-qmjaifyr+f1atqwt8kag2w-xyz", "ring <redacted>"),
            ("key jibxjzujqlMcBetyqtmxaw", "key <redacted>"),
            // Letters only between signs, also as JSON writes `/`; a sign at its head, glued to a word.
            ("POST /keys/jibxjzujqlMcBetyqtmxaw/install", "POST <redacted>"),
            (#"{"path":"\/keys\/jibxjzujqlmcbetyqtmxaw\/install"}"#, #"{"path":"<redacted>"}"#),
            ("key keys_ibxjzujqlmcbetyqtmxaw done", "key <redacted> done"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
    }

    func testRandomKeysFromRule6aSHolesLeaveNoRunOfTwelveOfTheirCharacters() {
        // Seeded. Each key has no digit and no padding, and either no capital, no small letter, or one or
        // two capitals in small letters: what rule 6(a) leaves. Before (b) looked inside a run, a key with
        // base64 characters after it passed whole.
        var random = SplitMix(state: 0xb64_0bad_cafe_f00d)
        let lower = Array("abcdefghijklmnopqrstuvwxyz")
        let upper = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        func pick(_ characters: [Character]) -> Character { characters[Int(random.next() % UInt64(characters.count))] }
        var failures: [String] = []
        for round in 0 ..< 3_000 {
            var key: [Character]
            switch round % 3 {
            case 0: key = (0 ..< 21).map { _ in pick(lower + ["+", "/"]) } + [pick(["g", "w"])]
            case 1: key = (0 ..< 21).map { _ in pick(upper + ["+", "/"]) } + [pick(["A", "Q"])]
            default:
                key = (0 ..< 21).map { _ in pick(lower) } + [pick(["g", "w"])]
                for _ in 0 ... round % 2 { key[Int(random.next() % 20)] = pick(upper) }
            }
            let standard = String(key)
            XCTAssertEqual(Data(base64Encoded: standard + "==")?.count, 16, standard)
            let urlSafe = String(key.map { $0 == "+" ? "-" : $0 == "/" ? "_" : $0 })
            let json = standard.replacingOccurrences(of: "/", with: #"\/"#)
            for spelling in [standard, urlSafe, json] {
                let characters = Array(spelling)
                for (prefix, suffix) in [("key ", ""), ("key ", " end"), ("POST /api/ring/keys/", "/install 200"),
                                         ("key_", "_v2 done"), ("ring abc-", "-xyz"), ("(", ", 16)"),
                                         (#"{"k":""#, #""}"#)] {
                    let out = LogScrubber.scrub(prefix + spelling + suffix)
                    if (0 ... characters.count - 12).contains(where: { out.contains(String(characters[$0 ..< $0 + 12])) }) {
                        failures.append("\(prefix + spelling + suffix) -> \(out)")
                    }
                }
            }
        }
        XCTAssertEqual(failures.count, 0, failures.prefix(5).joined(separator: "\n"))
    }

    // MARK: Rule 6(b) glued to a word (round 3 minor (b): `<key>x`, `x<key>y`, `<key>ms` passed whole)

    func testBase64KeysGluedToAWordLeaveNoRunOfEightBytes() {
        // Seeded: every other key is random; the rest are letters that read as camel case (a capital is
        // followed by a small letter), with no digit or sign: what rule 6(a) leaves, about one key in 10,000.
        var random = SplitMix(state: 0x91ed_b64e_7e57_0b5e)
        let lower = Array("abcdefghijklmnopqrstuvwxyz")
        let upper = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        func pick(_ characters: [Character]) -> Character { characters[Int(random.next() % UInt64(characters.count))] }
        var failures = 0
        var example = ""
        for round in 0 ..< 2_000 {
            var key = ""
            if round % 2 == 0 {
                key = Data((0 ..< 16).map { _ in UInt8(truncatingIfNeeded: random.next()) }).base64EncodedString()
                key.removeLast(2)
            } else {
                for _ in 0 ..< 21 {
                    key.append(key.last?.isUppercase == true || random.next() % 2 == 0 ? pick(lower) : pick(upper))
                }
                key.append(key.last?.isUppercase == true ? pick(["g", "w"]) : pick(["A", "Q", "g", "w"]))
            }
            XCTAssertEqual(Data(base64Encoded: key + "==")?.count, 16, key)
            let urlSafe = String(key.map { $0 == "+" ? "-" : $0 == "/" ? "_" : $0 })
            for spelling in [key + "==", key, urlSafe] {
                for (before, after) in [("key", ""), ("", "x"), ("v2key", ""), ("x", "y"), ("", "ms"), ("id", "")] {
                    let line = "got " + before + spelling + after + " ok"
                    let out = LogScrubber.scrub(line)
                    let characters = Array(spelling.prefix(22))
                    // 11 characters hold 8 bytes at the best alignment.
                    if (0 ... 11).contains(where: { out.contains(String(characters[$0 ..< $0 + 11])) }) {
                        failures += 1
                        if example.isEmpty { example = "\(line) -> \(out)" }
                    }
                }
            }
        }
        XCTAssertEqual(failures, 0, example)
    }

    // MARK: Rule 6(b) after a word ending in `key` (round 5 F1: `v2key<key>` with no capital passed whole)

    func testABase64KeyAfterAWordEndingInKeyIsRedacted() {
        for (line, expected) in [
            // The reviewer's, and the key a test here used to pin as passing.
            ("ble auth value=v2keyhijklmnopqrstuvwxyzggg attempt=2", "ble auth value=<redacted> attempt=2"),
            ("id v2keyaxpqmemsabtqpttrrhgpqw", "id <redacted>"),
            // Any case, before a sign as well, and padded.
            ("got deviceKeyaxpqmemsabtqpttrrhgpqw/x ok", "got <redacted> ok"),
            ("got apiKEYaxpqmemsabtqpttrrhgpqw== ok", "got <redacted> ok"),
            // What this costs: a word of `key` and 22 letters whose last is `A` `Q` `g` or `w` (the reviewer's).
            ("ble v2keychainitemsearchpending", "ble <redacted>"),
            // 21 characters in all hold 15 bytes at most: no key. (The 22 pinned here up to 4f78752,
            // `axpqmemsabtqpttrrhxpqx`, decode to 16 bytes with `==`: a decoder leaves the last bits unchecked.)
            ("got v2keyaxpqmemsabtqpttr ok", "got v2keyaxpqmemsabtqpttr ok"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
        // The reviewer's ordinary identifiers that no word ending in `key` heads stay (81504bd took any word).
        for line in ["ble v2bluetoothconnectionpending", "ble v2notificationregistrationpending",
                     "ble v2backgroundsynchronizationwaiting", "ble v2keychainaccessrequestpending",
                     "ble peripheralIdentifierChangedAgainAndAgain",
                     "upload url=https://host.example/v2/notificationsubscriptionpending status=200"] {
            XCTAssertEqual(LogScrubber.scrub(line), line)
        }
        XCTAssertEqual(Data(base64Encoded: "hijklmnopqrstuvwxyzggg==")?.count, 16)
        // Known to pass (the header has the measured numbers): such a key, with no digit, fewer than three
        // capitals and no padding, after four or more letters that do not end in `key` (`auth<key>`), or with
        // letters glued after it, four or more in all (`<key>done`). Not asserted here: no test requires a leak.
        //
        // Seeded: the reviewer's two kinds of key that rule 6(a) cannot take, small letters only and small
        // letters with one capital, after words that end in `key`.
        var random = SplitMix(state: 0xf1_6b_0a_2e_1c_e5_00_05)
        let lower = Array("abcdefghijklmnopqrstuvwxyz")
        var failures = 0
        var example = ""
        for round in 0 ..< 2_000 {
            var key = (0 ..< 21).map { _ in lower[Int(random.next() % 26)] }
            key.append(random.next() % 2 == 0 ? "g" : "w")
            if round % 2 == 1 {
                let place = Int(random.next() % 21)
                key[place] = Character(key[place].uppercased())
            }
            let spelling = String(key)
            XCTAssertEqual(Data(base64Encoded: spelling + "==")?.count, 16, spelling)
            for before in ["key", "v2key", "deviceKey", "apiKEY", "sessionkey", "Key"] {
                for line in ["got " + before + spelling + " ok", "got " + before + spelling + "== ok",
                             "got /keys/" + before + spelling + "/install ok"] {
                    let out = LogScrubber.scrub(line)
                    // 11 characters hold 8 bytes at the best alignment.
                    if (0 ... 11).contains(where: { out.contains(String(key[$0 ..< $0 + 11])) }) {
                        failures += 1
                        if example.isEmpty { example = "\(line) -> \(out)" }
                    }
                }
            }
        }
        XCTAssertEqual(failures, 0, example)
    }

    // MARK: Rule 6(c), the frame of the key in base64 (round 3 minor (c): `24 10 <key>` with no small letter)

    func testABase64FrameStarting24IsRedactedWhateverItsLetters() {
        let same = ""
        for (line, expected) in [
            ("got JBAGZLASMK6DB9V78-7_40XL end", "got <redacted> end"),
            ("k: JBA72DJPGD+EEW9X6UQG0/UB) ok", "k: <redacted>) ok"),
            // 16 characters go and 15 stay; a capital after `P`, or a first letter other than `J`, which no
            // frame starting `24` has, stays.
            ("got JBA72DJPGD+EEW9X end", "got <redacted> end"),
            ("got JBA72DJPGD+EEW9 end", same),
            ("got JQA72DJPGD+EEW9X6UZG0/UB end", same),
            ("got KBA72DJPGD+EEW9X6UZG0/UB end", same),
            // What this costs: a word of 16 letters or more that starts so.
            ("ble JPEGQualityIsLowered", "ble <redacted>"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected == same ? line : expected, line)
        }
        // Seeded: the same 1,000 frames each run, with no small letter, standard and URL-safe, alone and glued.
        var random = SplitMix(state: 0x2410_f4a3_e000_0024)
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/")
        var failures = 0
        var example = ""
        for _ in 0 ..< 1_000 {
            var frame = "JB" + String(Array("ABCD")[Int(random.next() % 4)])
            for _ in 0 ..< 21 { frame.append(alphabet[Int(random.next() % UInt64(alphabet.count))]) }
            XCTAssertEqual(Data(base64Encoded: frame).map { Array($0.prefix(2)) }, [0x24, 0x10], frame)
            let urlSafe = String(frame.map { $0 == "+" ? "-" : $0 == "/" ? "_" : $0 })
            for spelling in [frame, urlSafe] {
                let characters = Array(spelling)
                for (before, after) in [("", ""), ("key", ""), ("", "x"), ("v2key", ""), ("x", "y"), ("", "ms"),
                                         ("id", "")] {
                    let line = "got " + before + spelling + after + " ok"
                    let out = LogScrubber.scrub(line)
                    // 11 characters hold 8 bytes at the best alignment.
                    if (0 ... 13).contains(where: { out.contains(String(characters[$0 ..< $0 + 11])) }) {
                        failures += 1
                        if example.isEmpty { example = "\(line) -> \(out)" }
                    }
                }
            }
        }
        XCTAssertEqual(failures, 0, example)
    }

    // MARK: Rule 6(c) after a prefix (round 5: `TX/<frame>` passed in about 79 of 100 frames)

    func testABase64FrameAfterAPrefixIsRedacted() {
        let same = ""
        for (line, expected) in [
            // The reviewer's: what is before the frame stays.
            ("ble auth value=TX/JBAHHHHHHHHHHHHHHHHHHHHH attempt=2", "ble auth value=TX/<redacted> attempt=2"),
            ("ble auth value=TX/JBA+CL/VRO1Q2X8X/OB7ZEWE attempt=2", "ble auth value=TX/<redacted> attempt=2"),
            ("got SENT/JBA+CL/VRO1Q2X8X/OB7ZEWE ok", "got SENT/<redacted> ok"),
            ("got TX_JBA+CL/VRO1Q2X8X/OB7ZEWE ok", "got TX_<redacted> ok"),
            // The first frame start in the run, after the second sign.
            ("got A/TX/JBA+CL/VRO1Q2X8X/OB7ZEWE ok", "got A/TX/<redacted> ok"),
            // 16 bytes from the sign on go, 15 stay; and a word start is needed: `J` glued to letters stays.
            ("got TX/JPEGQUALITYISLOW ok", "got TX/<redacted> ok"),
            ("got TX/JPEGQUALITYISLO ok", same),
            ("got TXJPEGQUALITYISLOWERED ok", same),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected == same ? line : expected, line)
        }
        // Seeded: frames with no small letter, standard and URL-safe, after the prefixes a log line may give a
        // frame it sends or receives.
        var random = SplitMix(state: 0x2410_7e5e_0000_7e5e)
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/")
        var failures = 0
        var example = ""
        for _ in 0 ..< 1_000 {
            var frame = "JB" + String(Array("ABCD")[Int(random.next() % 4)])
            for _ in 0 ..< 21 { frame.append(alphabet[Int(random.next() % UInt64(alphabet.count))]) }
            XCTAssertEqual(Data(base64Encoded: frame).map { Array($0.prefix(2)) }, [0x24, 0x10], frame)
            let urlSafe = String(frame.map { $0 == "+" ? "-" : $0 == "/" ? "_" : $0 })
            for spelling in [frame, urlSafe] {
                let characters = Array(spelling)
                for prefix in ["TX/", "TX_", "SENT/", "RX/", "tx:", ">>", "TX-", "RX_", "rx/", "SEND/", "W/", "->",
                               "out/", "frame=", "TX: ", "A/TX/"] {
                    let line = "ble " + prefix + spelling + " ok"
                    let out = LogScrubber.scrub(line)
                    // 11 characters hold 8 bytes at the best alignment.
                    if (0 ... 13).contains(where: { out.contains(String(characters[$0 ..< $0 + 11])) }) {
                        failures += 1
                        if example.isEmpty { example = "\(line) -> \(out)" }
                    }
                }
            }
        }
        XCTAssertEqual(failures, 0, example)
    }

    // MARK: URLs (round 5 F2: `https://10.20.30.40:8080/api/...` became `https://<redacted>`)

    func testAURLStaysReadableAndAKeyInItIsRedacted() {
        // Main's own example: main (525fe8d) wrote `upload url=https://<redacted>/api/v2/ring/upload status=200`,
        // and 80fc3a8 dropped the path too (`upload url=https://<redacted> status=200`); both stay now.
        XCTAssertEqual(LogScrubber.scrub("upload url=https://10.20.30.40:8080/api/v2/ring/upload status=200"),
                       "upload url=https://10.20.30.40:8080/api/v2/ring/upload status=200")
        // The reviewer's URLs and the rest of its corpus's: no key, so nothing changes.
        for url in ["https://10.20.30.40:8080/api/v2/ring/upload", "https://[2001:db8:1:2:3:4:5:6]:8443/api/v2/ring",
                    "https://oura.example.com/api/v2/ring/upload",
                    "https://ring-owner.example.net:8443/api/v2/ring", "https://localhost:8443/health",
                    "http://127.0.0.1:8000/api/v2/ring", "https://192.168.1.100:8443/api/v2/ring",
                    "https://oura.example.com/status?count=412&elapsed_ms=1840",
                    "https://oura.example.com/download/sync%20batch%20status",
                    "https://oura.example.com/batches/6f1c2a34-9b7e-4c1d-8a2f-0123456789ab",
                    "https://ring.example.org/api/ring/upload?since=2026-12-08T18:25:48Z&limit=100"] {
            let line = "upload url=" + url + " status=200"
            XCTAssertEqual(LogScrubber.scrub(line), line)
        }
        // But words that `-` joins into 22 characters ending in `g` or `w` read as a key in URL-safe base64
        // glued to a word (`<key>done`, the review of 1c9617b): replaced, as at bc0ec79.
        XCTAssertEqual(LogScrubber.scrub("upload url=https://oura.example.com/api/v2/ring/upload-pending status=200"),
                       "upload url=https://oura.example.<redacted> status=200")
        // An IPv6 address of 16 digits or more could hold 8 bytes of a key: replaced, as at bc0ec79.
        XCTAssertEqual(LogScrubber.scrub("upload url=wss://[fe80::1c2b:3a4d:5e6f:7a8b]:27419/stream status=200"),
                       "upload url=wss://[<redacted> status=200")
        // A key in a URL is still redacted: a path segment, a query value, a host label, the user part.
        for (line, expected) in [
            ("put https://oura.example.com/keys/RDGWfYuswmWXQxQraDkdmg/install ok",
             "put https://oura.example.<redacted> ok"),
            ("put https://oura.example.com/keys/axpqmemsabtqpttrrhgpqw/install ok",
             "put https://oura.example.<redacted> ok"),
            // Small letters in URL-safe base64: only the judging of the path a piece at a time finds it.
            ("put https://oura.example.com/keys/axpqmemsab_qpttrrhgpqw/install ok",
             "put https://oura.example.<redacted> ok"),
            ("put https://oura.example.com/keys/4431967d8bacc2659743142b68391d9a/install ok",
             "put https://oura.example.com/keys/<redacted> ok"),
            ("put https://oura.example.com/keys/44:31:96:7d:8b:ac:c2:65:97:43:14:2b:68:39:1d:9a ok",
             "put https://oura.example.com/keys/<redacted> ok"),
            ("put https://oura.example.com/keys/RDGW%2FfYuswmWXQxQraDkdmg%3D%3D/install ok",
             "put https://oura.example.<redacted> ok"),
            ("put https://oura.example.com/f/JBAGZLASMK6DB9V78-7_40XL ok", "put https://oura.example.<redacted> ok"),
            ("get https://oura.example.com/up?key=RDGW/fYuswmWXQxQraDkdmg==&n=1 ok",
             "get https://oura.example.com/up?key=<redacted>&n=1 ok"),
            ("get https://oura.example.com/up?n=1&key=4431967d8bacc2659743142b68391d9a ok",
             "get https://oura.example.com/up?n=1&key=<redacted> ok"),
            ("get https://4431967d8bacc2659743142b68391d9a.example.com/ ok", "get https://<redacted>.example.com/ ok"),
            ("get https://u:RDGWfYuswmWXQxQraDkdmg@oura.example.com/ ok", "get https://u:<redacted>@oura.example.com/ ok"),
            // Not a URL without its scheme: judged as any text.
            ("at 10.20.30.40:8080 ok", "at <redacted> ok"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
        // Seeded: random keys in a path segment and in a query, as URL-safe base64, as standard base64 written
        // for a URL (`%2F` `%2B` `%3D`) or as it is in a query, and as hex.
        var random = SplitMix(state: 0x0e1_5ca1_ab1e_f2f2)
        var failures = 0
        var example = ""
        for _ in 0 ..< 1_000 {
            let key = Data((0 ..< 16).map { _ in UInt8(truncatingIfNeeded: random.next()) })
            let standard = key.base64EncodedString()
            let urlSafe = String(standard.dropLast(2).map { $0 == "+" ? "-" : $0 == "/" ? "_" : $0 })
            let escaped = standard.replacingOccurrences(of: "/", with: "%2F").replacingOccurrences(of: "+", with: "%2B")
                .replacingOccurrences(of: "=", with: "%3D")
            let hexKey = key.map { String(format: "%02x", $0) }.joined()
            for (spelling, inPath) in [(urlSafe, true), (escaped, true), (hexKey, true), (standard, false)] {
                var lines = ["get https://oura.example.com/x?key=\(spelling)&n=1 ok",
                             "get https://oura.example.com/x?n=1&key=\(spelling) ok"]
                if inPath {
                    lines += ["put https://oura.example.com/keys/\(spelling)/install ok",
                              "put https://10.20.30.40:8080/k/\(spelling) ok"]
                }
                for line in lines {
                    let out = LogScrubber.scrub(line)
                    let characters = Array(spelling)
                    // 11 characters of base64 hold 8 bytes at the best alignment; 11 hex digits, 5.
                    if (0 ... (characters.count - 11)).contains(where: { out.contains(String(characters[$0 ..< $0 + 11])) }) {
                        failures += 1
                        if example.isEmpty { example = "\(line) -> \(out)" }
                    }
                }
            }
        }
        XCTAssertEqual(failures, 0, example)
    }

    /// Round 6, the review of 81504bd: judging a URL a piece at a time let a key across its signs through
    /// (`user:79:04:...@`: 20,000 of 20,000 keys at 81504bd, none at bc0ec79).
    func testAKeyAcrossTheSignsOfAURLIsRedacted() {
        for (line, expected) in [
            ("get https://user:79:04:61:75:d9:5d:39:db:df:ae:80:46:fc:c9:cc:f4@ring.example.org/up status=200",
             "get https://user:<redacted>@ring.example.org/up status=200"),
            ("get https://79.04.61.75.d9.5d.39.db.df.ae.80.46.fc.c9.cc.f4/up status=200",
             "get https://<redacted> status=200"),
            ("get https://ring.example.org:79:04:61:75:d9:5d:39:db:df:ae:80:46:fc:c9:cc:f4/up status=200",
             "get https://ring.example.org:<redacted> status=200"),
            ("get https://ring.example.org/keys/79/04/61/75/d9/5d/39/db/df/ae/80/46/fc/c9/cc/f4/install status=200",
             "get https://ring.example.org/keys/<redacted> status=200"),
            ("get https://ring.example.org/keys/79046175:d95d39db:dfae8046:fcc9ccf4/install status=200",
             "get https://ring.example.org/keys/<redacted> status=200"),
            // Not an IPv6 address: judged as any text.
            ("get https://[79:04:61:75:d9:5d:39:db:df:ae:80:46:fc:c9:cc:f4]:8443/up status=200",
             "get https://[<redacted> status=200"),
            // Standard base64 holding a `/`: a key, a frame starting `24`, a key of capitals, and a frame
            // that starts inside 22 characters that could be a key.
            ("get https://ring.example.org/keys/xDvK12wAipsKa1/JMxVKbQ==/install status=200",
             "get https://ring.example.<redacted>/install status=200"),
            ("get https://ring.example.org/keys/xDvK12wAipsKa1/JMxVKbQ status=200",
             "get https://ring.example.<redacted> status=200"),
            ("get https://ring.example.org/keys/JBA0YL4xIB5p/tqg7ui5mX9c/install status=200",
             "get https://ring.example.<redacted> status=200"),
            ("get https://ring.example.org/keys/+6J4/PP3QPUF3Y551LHVOA==/install status=200",
             "get https://ring.example.<redacted>/install status=200"),
            ("get https://[2001:db8::1]:8443/keys/JBBdGhrL2BOw/R1cDOWsB+bs status=200",
             "get https://[2001:db8::1]:<redacted> status=200"),
            // An IPv6 address of eight full words holds 16 bytes, as a key written so does (at 3820071, 4,000
            // of 4,000 lines passed); one of fewer than 16 digits stays (`[2001:db8:1:2:3:4:5:6]` above), and one
            // of 16 or more could hold 8 bytes, so it is replaced even when shortened by `::` (as at bc0ec79).
            // The rest of the URL goes with it, as above.
            ("get https://[7904:6175:d95d:39db:dfae:8046:fcc9:ccf4]:8443/up status=200",
             "get https://[<redacted> status=200"),
            ("get https://[7904:6175:d95d:39db:dfae:46:fcc9:f4]/up status=200",
             "get https://[<redacted>]/up status=200"),
            ("get https://[2001:db8:10:20:30:4:5:6]/up status=200", "get https://[<redacted>]/up status=200"),
            ("get https://[2001:db8:10:20:3:4:5:6]/up status=200", "get https://[2001:db8:10:20:3:4:5:6]/up status=200"),
            ("get https://[fe80::1ff:fe23:4567:890a]:8443/up status=200", "get https://[<redacted> status=200"),
            // The review of 81504bd's final URL matrix, against 84a60ee: a key glued to the escape of an
            // IPv6 zone (`/MnM9A` was left, 12 bytes), and printable keys written as Python bytes and
            // escaped, which rules 1 to 6 take across the signs that part a URL's pieces (each passed whole).
            // A URL is replaced as plain text is wherever the URL's judging finds anything or an escape.
            ("get https://[fe80::1%25eQRhddldOdvfroBG/MnM9A]:8443/up status=200",
             "get https://[fe80::1%<redacted>]:8443/up status=200"),
            ("get https://[fe80::1%25OLTmUuRNp/I3DZ4mDicTZQ==]:8443/up status=200",
             "get https://[fe80::1%<redacted>]:8443/up status=200"),
            // The review of 4f78752 (mutants that every test passed): a frame starting `24` glued to the escape
            // of a zone (`24 10` and 16 key bytes), which the URL's judging alone finds; and one that starts
            // inside the 24 characters of another and runs on past them (`/HHHHHHHHHHH` was left, 9 bytes).
            ("get https://[fe80::1%25JBDGHHHHHHHHHHHHHHHHHHHH]:8443/up status=200",
             "get https://[fe80::1%25<redacted>]:8443/up status=200"),
            ("get https://[fe80::1%25JBDGHHHHHHH%2FJBDGHHHHHHHH/HHHHHHHHHHH]:8443/up status=200",
             "get https://[fe80::1%25<redacted>]:8443/up status=200"),
            // What runs on past the path is replaced as plain text is, as the query is judged.
            ("get https://ring.example.org/up/2f.02?2f.01 status=200", "get https://ring.example.org/up/<redacted> status=200"),
            ("get https://user:b%27%3Df.BD%2B%28R2N4SVx7F%27@ring.example.org/up status=200",
             "get https://user:b%<redacted>@ring.example.org/up status=200"),
            ("get https://ring.example.org:b%27zIGcn%5D31ED%2F.F9c2%27/up status=200",
             "get https://ring.example.org:b%27zIGcn%<redacted> status=200"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
        //
        // Seeded: keys in the forms rules 1, 2, 4 and 6 take, in each part of a URL.
        var random = SplitMix(state: 0x0e1_5ca1_ab1e_f3f3)
        var failures = 0
        var example = ""
        for _ in 0 ..< 60 {
            let key = (0 ..< 16).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            let hex = key.map { String(format: "%02x", $0) }
            let words = stride(from: 0, to: 16, by: 2).map { hex[$0] + hex[$0 + 1] }
            let frame = Data([0x24, 0x10] + key).base64EncodedString()
            // Each form, and how many of its characters in a row show 8 bytes.
            let forms: [(String, Int)] = [
                (hex.joined(), 16), (hex.joined(separator: ":"), 23), (hex.joined(separator: "."), 23),
                (hex.joined(separator: "/"), 23), (hex.joined(separator: "-"), 23), (words.joined(separator: "."), 19),
                (key.map { String($0) }.joined(separator: "."), 15), (hex.map { "%" + $0 }.joined(), 24),
                (Data(key).base64EncodedString(), 11), (String(Data(key).base64EncodedString().dropLast(2)), 11),
                (frame, 11), (words.joined(separator: ":"), 19),
            ]
            for (spelling, shown) in forms {
                for template in ["https://user:{k}@ring.example.org/up", "https://{k}@ring.example.org/up",
                                 "https://[{k}]:8443/up",
                                 "https://{k}/up", "https://{k}.ring.example.org/up", "https://ring.example.org:{k}/up",
                                 "https://ring.example.org/keys/{k}/install", "https://ring.example.org/up/{k}",
                                 "https://ring.example.org/up?key={k}&n=1", "https://ring.example.org/up#{k}",
                                 "https://[2001:db8::1]:8443/keys/{k}"] {
                    let line = "get " + template.replacingOccurrences(of: "{k}", with: spelling) + " status=200"
                    let out = LogScrubber.scrub(line)
                    let characters = Array(spelling)
                    if (0 ... (characters.count - shown)).contains(where: {
                        out.contains(String(characters[$0 ..< $0 + shown]))
                    }) {
                        failures += 1
                        if example.isEmpty { example = "\(line) -> \(out)" }
                    }
                }
            }
        }
        XCTAssertEqual(failures, 0, example)
    }

    /// A key glued to a word of a URL, which plain text takes and the URL's own judging a piece at a time
    /// does not: at 3233286 such a range was given back (200,000 random lines of URLs and keys: 638 keys
    /// showed 8 bytes or more, against 17 as plain text). A range that holds a capital or 16 hex digits in
    /// pieces of hex digits alone stays replaced.
    func testAURLGivesNothingBackThatCouldHoldAKey() {
        for (line, expected) in [
            ("get x://bYa5Dvc01MAq/XW6vwlIXxQ/ab/1 status=200", "get x:<redacted> status=200"),
            ("get https://hV2Ktt/KlFsirhBljCEGCng status=200", "get https:<redacted> status=200"),
            ("get https://[2001:db8::1]:d5:47:44:4b:a1:b1:9b:41:46:57:2b:06:98:b1:d5:3a-GETdc.0f.8b.f9.b4.40.3e.c9.a7"
                + ".20.35.8a.55.8c.e2.c4/up status=200",
             "get https://[<redacted>.<redacted> status=200"),
            // What stays: an address and the words of a path; an IPv6 address of 16 digits or more does not.
            ("get https://10.20.30.40:8080/api/v2/ring/upload status=200",
             "get https://10.20.30.40:8080/api/v2/ring/upload status=200"),
            ("get https://[2001:db8:1:2:3:4:5:6]:8443/api/v2/ring status=200",
             "get https://[2001:db8:1:2:3:4:5:6]:8443/api/v2/ring status=200"),
            ("get wss://[fe80::1c2b:3a4d:5e6f:7a8b]:27419/stream status=200", "get wss://[<redacted> status=200"),
            // The bound: 15 hex digits in pieces of hex digits alone stay, 16 do not.
            ("get https://10.20.30.40:8080/api/v2/ring/b0c status=200",
             "get https://10.20.30.40:8080/api/v2/ring/b0c status=200"),
            ("get https://10.20.30.40:8080/api/v2/ring/b0c1 status=200", "get https://<redacted> status=200"),
            // The review of 4f78752 (mutants that every test passed): each URL of a line is judged, not only the
            // first; and a range with an escape stays replaced, as what it stands for is not judged here (the
            // key `phvm/tuye/jawjgfundtuw` with its second `/` escaped, which only the escape keeps: no piece
            // holds 22 characters, and the escape breaks the 22 in a row).
            ("get https://localhost/ready then https://10.20.30.40:8080/api/v2/ring/upload status=200",
             "get https://localhost/ready then https://10.20.30.40:8080/api/v2/ring/upload status=200"),
            ("get https://h/keys/phvmstuye/jawjgfundtuw%3d%3d/install status=200", "get https:<redacted> status=200"),
            ("get https://h/keys/phvm/tuye%2fjawjgfundtuw/install status=200", "get https:<redacted> status=200"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
        // Seeded: keys glued to a host or a word of the path.
        var random = SplitMix(state: 0x91ed_0a11_ba5e_0b64)
        var failures = 0
        var example = ""
        for _ in 0 ..< 60 {
            let key = (0 ..< 16).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            let hex = key.map { String(format: "%02x", $0) }
            let base64 = Data(key).base64EncodedString()
            // Each form, and how many of its characters in a row show 8 bytes.
            let forms: [(String, Int)] = [
                (base64, 11), (String(base64.dropLast(2)), 11),
                (base64.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_"), 11),
                (hex.joined(separator: "."), 23), (hex.joined(separator: ":"), 23),
            ]
            for (spelling, shown) in forms {
                for template in ["x://b{k}/ab/1", "https://h{k}", "https://ring.example.org/api/v2/ring{k}/up",
                                 "https://10.20.30.40:8080/up{k}", "https://u:p@h{k}/up", "a://b/{k}x/c"] {
                    let line = "get " + template.replacingOccurrences(of: "{k}", with: spelling) + " status=200"
                    let out = LogScrubber.scrub(line)
                    let characters = Array(spelling)
                    if (0 ... (characters.count - shown)).contains(where: {
                        out.contains(String(characters[$0 ..< $0 + shown]))
                    }) {
                        failures += 1
                        if example.isEmpty { example = "\(line) -> \(out)" }
                    }
                }
            }
        }
        XCTAssertEqual(failures, 0, example)
    }

    /// A key in standard base64 with no capital that a `/` parts into pieces of a URL: the review of 4f78752
    /// found 5 in its million uniformly random keys (and the same 5 padded) given back whole in
    /// `/keys/<key>/install`, which bc0ec79 replaced; and its keys of small letters only.
    func testAKeyWithNoCapitalAcrossASlashOfAURLIsRedacted() {
        for (line, expected) in [
            ("get https://ring.example.org/keys/afhtygatrxy/xoqg++05hw/install status=200",
             "get https://ring.example.<redacted> status=200"),
            ("get https://ring.example.org/keys/afhtygatrxy/xoqg++05hw==/install status=200",
             "get https://ring.example.<redacted>/install status=200"),
            ("get https://ring.example.org/keys/7oujkruty5kjzu6nd45/qg/install status=200",
             "get https://ring.example.<redacted> status=200"),
            ("get https://ring.example.org/keys/7oujkruty5kjzu6nd45/qg==/install status=200",
             "get https://ring.example.<redacted>/install status=200"),
            ("get https://ring.example.org/keys/hn7ptf0fg9a8+8/v9oae0w/install status=200",
             "get https://ring.example.<redacted> status=200"),
            ("get https://ring.example.org/keys/hn7ptf0fg9a8+8/v9oae0w==/install status=200",
             "get https://ring.example.<redacted>/install status=200"),
            ("get https://ring.example.org/keys/66u036ybcwaa+gvkmyl2/w/install status=200",
             "get https://ring.example.<redacted> status=200"),
            ("get https://ring.example.org/keys/66u036ybcwaa+gvkmyl2/w==/install status=200",
             "get https://ring.example.<redacted>/install status=200"),
            ("get https://ring.example.org/keys/rpm4mps/8ldm9sdy/2wpaw/install status=200",
             "get https://ring.example.<redacted> status=200"),
            ("get https://ring.example.org/keys/rpm4mps/8ldm9sdy/2wpaw==/install status=200",
             "get https://ring.example.<redacted>/install status=200"),
            ("get https://h/keys/phvmstuye/jawjgfundtuw/up/install status=200", "get https:<redacted> status=200"),
            ("get https://ring.example.org/keys/phvmstuye/jawjgfundtuw/install status=200",
             "get https://ring.example.<redacted> status=200"),
            ("get https://ring.example.org/keys/phvmstuye/jawjgfundtuw==/install status=200",
             "get https://ring.example.<redacted>/install status=200"),
            ("get https://phvmstuye/jawjgfundtuw/up status=200", "get https:<redacted> status=200"),
            // What this costs: a path of words whose 22 characters in a row end in `g` or `w` (as at bc0ec79).
            ("upload url=https://oura.example.com/api/v2/ring/upload/logs status=200",
             "upload url=https://oura.example.<redacted> status=200"),
            // The bound: 21 such characters in a row stay (`8080/api/v2/ring/blog`), 22 do not.
            ("get https://10.20.30.40:8080/api/v2/ring/blog status=200",
             "get https://10.20.30.40:8080/api/v2/ring/blog status=200"),
            ("get https://10.20.30.40:8080/api/v2/ring/xblog status=200", "get https://<redacted> status=200"),
            // The review of 1c9617b: the run is counted from the range's first character, which may hold a key's
            // head (a mutant that skipped it passed every test).
            ("get https://x.afhtygatrxy/xoqg++05hw/up status=200", "get https://x.<redacted> status=200"),
            ("get https://user:afhtygatrxy/xoqg++05hw@h/up status=200", "get https://user:<redacted>@h/up status=200"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
        // Seeded: such keys (22 characters of small letters, digits, `+` and `/`, one `/` at least, the last `g`
        // or `w`, so 16 bytes) as a piece, padded, the host, glued to a word, after an address.
        var random = SplitMix(state: 0x10e5_ca5e_51a5_4f00)
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789+/")
        var failures = 0
        var example = ""
        for _ in 0 ..< 200 {
            var characters = (0 ..< 21).map { _ in alphabet[Int(random.next() % UInt64(alphabet.count))] }
            characters[Int(random.next() % 19) + 1] = "/"
            characters.append(random.next() % 2 == 0 ? "g" : "w")
            let key = String(characters)
            XCTAssertEqual(Data(base64Encoded: key + "==")?.count, 16, key)
            for template in ["https://ring.example.org/keys/{k}/install", "https://ring.example.org/keys/{k}==/install",
                             "https://{k}/up", "https://h/a{k}b/c", "https://10.20.30.40:8080/up/{k}"] {
                let line = "get " + template.replacingOccurrences(of: "{k}", with: key) + " status=200"
                let out = LogScrubber.scrub(line)
                // 11 characters hold 8 bytes at the best alignment.
                if (0 ... 11).contains(where: { out.contains(String(characters[$0 ..< $0 + 11])) }) {
                    failures += 1
                    if example.isEmpty { example = "\(line) -> \(out)" }
                }
            }
        }
        XCTAssertEqual(failures, 0, example)
    }

    /// The review of 1c9617b: keys with no capital that a URL gave back whole where bc0ec79, which judged a URL
    /// as any text, replaced them: in URL-safe base64 glued to four or more letters or digits (`<key>done`),
    /// two back to back, and keys whose tail alone rule 5 or 3 takes (`authaowf/c5/...`), also after `%2b`.
    func testAKeyWithNoCapitalGluedToWordsInAURLIsRedacted() {
        let host = "get https://ring.example.org/keys/"
        for (path, expected) in [
            // Corpus key 585329 (69f86dca...) in URL-safe base64, as the review glued it.
            ("abafhtygatrxy_xoqg--05hwcd", "get https://ring.example.<redacted> status=200"),
            ("afhtygatrxy_xoqg--05hwdone", "get https://ring.example.<redacted> status=200"),
            ("abcdafhtygatrxy_xoqg--05hwwxyz", "get https://ring.example.<redacted> status=200"),
            ("authafhtygatrxy_xoqg--05hwdone", "get https://ring.example.<redacted> status=200"),
            ("12afhtygatrxy_xoqg--05hw34", "get https://ring.example.<redacted> status=200"),
            ("afhtygatrxy_xoqg--05hw5678", "get https://ring.example.<redacted> status=200"),
            ("abcafhtygatrxy_xoqg--05hwd", "get https://ring.example.<redacted> status=200"),
            ("afhtygatrxy_xoqg--05hwabcde", "get https://ring.example.<redacted> status=200"),
            ("abh4fm-g3g5ehwz_6zygdzhgcd", "get https://ring.example.<redacted> status=200"),
            // Two keys back to back.
            ("tc_zgywiulbzywpd_wvlagusuyfkatru_zx_vkvyolmw", "get https://ring.example.<redacted> status=200"),
            // Keys of small letters, digits and signs, hex digits and signs, or digits and signs, of whose
            // 22 characters rule 5 or 3 takes the tail alone, after a sign (`/`, `+`, `%2b`).
            ("authaowf/c5/55+ea/uhf3z75wdone", "get https://ring.example.org/keys/authaowf/<redacted> status=200"),
            ("/74724+05/889+795+758wdone", "get https://ring.example.org/keys//<redacted> status=200"),
            ("ab1/8+a4+5bb748//a9/6e/wcd", "get https://ring.example.org/keys/ab1/8+<redacted> status=200"),
            ("abcde81+7/544d/72+74/23f+wwxyz", "get https://ring.example.org/keys/abcde81+7/<redacted> status=200"),
            ("1229543094/53/+b7/43/57w34", "get https://ring.example.org/keys/1229543094/<redacted> status=200"),
            ("+275b+77aa6/abf/dea+bgdone", "get https://ring.example.org/keys/+<redacted> status=200"),
            ("auth/3+d0+2d494/08/a6/+a3gdone", "get https://ring.example.org/keys/auth/3+<redacted> status=200"),
            ("7/3e/dbbb4+0912/27+ecg5678", "get https://ring.example.org/keys/7/<redacted> status=200"),
            ("abc36/0+c2+164/be1/9cf/3gd", "get https://ring.example.org/keys/abc36/0+<redacted> status=200"),
            ("auth8a%2bd/30cc0/014/89//04wdone", "get https://ring.example.org/keys/auth8a%<redacted> status=200"),
            ("9/e%2b/a6/f71//8a036d4/gabcde", "get https://ring.example.org/keys/9/e%<redacted> status=200"),
            ("ab792/8%2b74/827/741/30/2wcd", "get https://ring.example.org/keys/ab792/8%<redacted> status=200"),
            ("/4%2b420/56/5967/5074//wdone", "get https://ring.example.org/keys//4%<redacted> status=200"),
            ("auth413%2b33/31/791/27681/2gdone", "get https://ring.example.org/keys/auth413%<redacted> status=200"),
            ("12567215455891%2b/83/75/0g34", "get https://ring.example.org/keys/12567215455891%<redacted> status=200"),
            ("209/1%2b392//33/52/675/w5678", "get https://ring.example.org/keys/209/1%<redacted> status=200"),
            ("90/2%2b4/45/43/491//978wabcde", "get https://ring.example.org/keys/90/2%<redacted> status=200"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(host + path + "/install status=200"), expected, path)
        }
        // What stands before a range counts only toward 22 characters that end inside it: an address after a
        // key stays.
        XCTAssertEqual(LogScrubber.scrub("get https://h/keys/afhtygatrxy_xoqg--05hw https://10.20.30.40:8080/up status=200"),
                       "get https:<redacted> https://10.20.30.40:8080/up status=200")
        // Seeded: such keys in standard and URL-safe base64 and with `+` as `%2b`, glued to words, one after
        // another: the URL leaves none that the same text outside a URL replaces.
        var random = SplitMix(state: 0x1c96_17b0_91e5_da5e)
        var failures = 0
        var example = ""
        for alphabet in ["abcdefghijklmnopqrstuvwxyz0123456789+/", "0123456789abcdef+/", "0123456789+/"].map(Array.init) {
            for _ in 0 ..< 40 {
                let keys = (0 ..< 2).map { _ in
                    (0 ..< 21).map { _ in alphabet[Int(random.next() % UInt64(alphabet.count))] }
                        + [random.next() % 2 == 0 ? "g" : "w"]
                }
                XCTAssertEqual(Data(base64Encoded: String(keys[0]) + "==")?.count, 16, String(keys[0]))
                for spelling in [["+": "+", "/": "/"], ["+": "-", "/": "_"], ["+": "%2b", "/": "/"]] {
                    let spelled = keys.map { $0.map { spelling[String($0)] ?? String($0) } }
                    // 11 characters hold 8 bytes at the best alignment.
                    func leaves(_ out: String) -> Bool {
                        spelled.contains { key in (0 ... 11).contains { out.contains(key[$0 ..< $0 + 11].joined()) } }
                    }
                    for template in ["{k}done", "ab{k}cd", "auth{k}done", "12{k}34", "abcd{k}wxyz", "{k}{k2}", "x/{k}5678"] {
                        let path = template.replacingOccurrences(of: "{k}", with: spelled[0].joined())
                            .replacingOccurrences(of: "{k2}", with: spelled[1].joined())
                        let out = LogScrubber.scrub(host + path + "/install status=200")
                        let plain = LogScrubber.scrub(host.replacingOccurrences(of: "https://", with: "") + path
                            + "/install status=200")
                        if leaves(out), !leaves(plain) {
                            failures += 1
                            if example.isEmpty { example = "\(path) -> \(out)" }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(failures, 0, example)
    }

    /// Bounds that no test held (round 2 finding 3: mutants that every test passed).
    func testSeparatorsWordsPaddingAndSignsAtTheirBounds() {
        let pairs = hex("4431967d8bacc2659743142b68391d9a").map { String(format: "%02x", $0) }
        for (line, expected) in [
            // Quotes and backslashes do not count towards a separator's three characters (`"], ["` has three
            // that do), not even escaped once more.
            ("key [" + pairs.map { #"["\#($0)"]"# }.joined(separator: ", ") + "]", #"key [["<redacted>"]]"#),
            ("key [" + pairs.map { "['\($0)']" }.joined(separator: ", ") + "]", "key [['<redacted>']]"),
            ("key [" + pairs.map { #"\\\"\#($0)\\\""# }.joined(separator: ", ") + "]", #"key [\\\"<redacted>\\\"]"#),
            // Three characters link (four do not, see the holes), and a character outside ASCII counts once.
            ("key " + pairs.joined(separator: " <-> ") + " end", "key <redacted> end"),
            ("key " + pairs.joined(separator: " \u{2190}\u{2192} ") + " end", "key <redacted> end"),
            // A group of three digits shows 16-bit words, as one of four does: eight words, 16 bytes.
            ("install abc:1:2:3:4:5:6:7", "install <redacted>"),
            // `%3D` is padding: `==` after the last 22 characters of a key glued to a word.
            ("id keyaxpqmemsabtqpttrrhgpqw%3D%3D end", "id <redacted> end"),
            // `-` is a sign for rule 6(a), as the header says.
            ("hsts Strict-Transport-Security", "hsts <redacted>"),
            // A word of 22 letters that ends as 16 bytes do, replaced as the header says.
            ("ble peripheralIsConnecting", "ble <redacted>"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
    }

    // MARK: The other direction

    /// Round 5: whatever the scrubber takes, every message the app itself logs passes unchanged.
    func testEveryMessageTheAppLogsPassesUnchanged() throws {
        let messages = try registeredMessages()
        let changed = messages.filter { LogScrubber.scrub($0) != $0 }
        XCTAssertEqual(changed.count, 0, "of \(messages.count): \(changed.prefix(3).map(LogScrubber.scrub))")
    }

    /// Every message the app logs, filled with every registered sample.
    private func registeredMessages() throws -> [String] {
        // Each call of a method of `Log` (`.note(<category>, <message>)`, with or without space or a line break
        // before `(`) in the app's and RingCore's sources: its message is literals joined by `+`, or a choice
        // `c ? a : b` of them, filled with realistic samples of what it interpolates. A message of another
        // form fails, and an interpolation with no samples here fails with "add samples for <file:line>", so a
        // package that adds a log call must register it here.
        let sources = try logSources()
        let counts = ["0", "1", "2", "3", "7", "10", "12", "99", "100", "412", "1000", "4096", "146435"]
        let durations = ["0", "15", "250", "1840", "30000", "146435", "3600000"]
        let seconds = ["-604800", "-12", "0", "3", "605", "86400", "1800000000"]
        let statuses = ["200", "400", "401", "403", "409", "413", "429", "500", "503"]
        let codes = ["bad_record", "batch_conflict", "scope", "ring_not_authorised", "rate", "busy", "disk_low",
                     "not_found", "unknown code", "-"]
        let bytes = (0 ... 255).map { String(format: "%02x", $0) }
        // R7 and R13 log the bundling probe's reply (Pairing.swift `bundlingReplyText`; RingCore's PairingWarningTests
        // pins these forms): every byte value in every field.
        let bundling = bytes.indices.flatMap { b in
            ["mode \(bytes[b]), status \(bytes[(b * 37 + 5) % 256]), state \(bytes[255 - b]), \(b % 250 + 5) bytes",
             "refused, code \(bytes[b])", "not recognised, \(b) bytes"]
        }
        let fields = ["v", "name", "base_url", "ca_der_b64", "p12_b64", "token"]
        let steps = (1 ... 5).map { "p\($0)" } + (1 ... 17).map { "r\($0)" } + (1 ... 9).map { "ra\($0)" } + ["syncWait"]
        // Samples by `<file>: <expression>`, or by the expression in any file.
        var values: [String: [String]] = [
            // BLETransport: an ATT error code is one byte.
            "code": (0 ... 255).map(String.init),
            // The drain, the uploader and the bundle import, as they word their outcomes, counts and durations.
            "s.ignored": counts, "s.releasedCount": counts, "s.releasedFetched": counts, "summary.count": counts,
            "parse.records.count": counts, "parse.skipped.count": counts, "parse.records.count + parse.skipped.count": counts,
            "receipt.new": counts, "certificateFailuresInARow": counts, "elapsed": durations, "elapsedMs": durations,
            "status": statuses, "receipt.status": ["stored", "duplicate"], #"code.map(ServerError.label) ?? "-""#: codes,
            #"error.code.map(ServerError.label) ?? "-""#: codes, #"error.status.map(String.init) ?? "-""#: statuses + ["-"],
            "Self.name(action)": ["done", "reject bad_record", "stop 401", "pause ring_not_authorised",
                                  "retry after 30 s", "back off", "bug not_found", "bug unknown code"],
            "failure": ["tls", "closedWithoutResponse", "timeout", "network", "cancelled", "tls, refused by this app",
                        "tls, error -1200", "tls, error -1200, stream -9802", "network, error -1004, stream 61",
                        "closedWithoutResponse, error -1005, stream 54"],
            "when": ["before the store", "with the stored credentials"],
            "error": ["unreadable", "tooLarge", "notJSON", "duplicateKey", "unknownKey", "unsupportedVersion",
                      "badName", "badBaseURL", "badToken"]
                + ["missingKey", "wrongType", "badBase64", "oversized", "notDER"].flatMap { kind in
                    fields.map { "\(kind)(\"\($0)\")" }
                },
            "reason": ["no ring entry", "no ring key", "state or key unreadable", "latch or drain pause",
                       "state unreadable"],
            "Self.describe(bytes)": ["empty"] + (0 ... 255).flatMap { tag in
                [1, 2, 4, 18, 20].map { "tag 0x\(String(tag, radix: 16)) length \($0)" }
            },
            "Self.hexByte(result)": bytes, "Self.hexByte(frame.payload[1])": bytes,
            // The pairing wizard (WP5c): its steps, phases, probe classes, replies and server answers.
            "step.rawValue": steps, "phase": ["r1", "r3", "r5", "unknownInstall", "r10", "r11", "r12", "r13", "r16", "r17"],
            "probe.rawValue": [ProbeClass.r02, .keyed, .battery, .other].map(\.rawValue),
            "attempt": ["1", "2"], "count": counts, "p.count": counts, "reply.payload.count": counts,
            "Self.hexByte(p[1])": bytes,
            "Self.maxBytes": ["524288"],
            "Self.bundlingReplyText(reply)": bundling, "Self.bundlingReplyText(frame)": bundling,
            #"frame.payload.count > 2 ? Self.hexByte(frame.payload[2]) : "none""#: bytes + ["none"],
            #"lost ? "link lost" : unread ?? "no reply""#: ["link lost", "no reply"]
                + counts.map { "a 25 reply of \($0) bytes, no other status" },
            "transport.lastAttErrorWasInsufficientSecurity": ["true", "false"],
            #"bluetoothOff ? ": Bluetooth unavailable" : """#: ["", ": Bluetooth unavailable"],
            "Self.describeServer(error)": ["no response"] + (statuses + ["no status"]).flatMap { status in
                (codes.dropLast() + [""]).map { "\(status) \($0)" }
            },
            "Pairing.swift: Self.describe(outcome)": ["latched"] + steps.map { "stopped at \($0)" },
            // The drain's per-fetch, FINAL and clock lines (audit PKG-5): back-off steps, one status byte, counts,
            // durations and fixed words. Few samples each, as the line multiplies them; a group of digits between
            // two words links to no other.
            "DrainEngine.swift: back": ["none", "again", "0", "100", "1000"],
            "DrainEngine.swift: result": ["none", "00", "ff", "2f"], "DrainEngine.swift: n": ["none", "0", "65535"],
            "DrainEngine.swift: parser.envelopes": ["0", "4096"], "DrainEngine.swift: records.count": ["0", "4096"],
            "DrainEngine.swift: s.fetchNew": ["0", "4096"], "DrainEngine.swift: far": ["0", "12"],
            "DrainEngine.swift: left": ["none", "0", "16777216"], "DrainEngine.swift: new.count": counts, "s.flushes": counts,
            "DrainEngine.swift: below": ["0", "4096"], "DrainEngine.swift: descents": ["0", "4095"],
            "DrainEngine.swift: chunkBytes": ["0", "16777216"], "DrainEngine.swift: ms": ["0", "120000"],
            "DrainEngine.swift: replay": ["yes", "no"], "DrainEngine.swift: replaying": ["off", "kept", "cleared", "set (a re-read from 0 after a restart)"],
            // PKG-7's epoch lines: seconds, signed.
            "step / 1000": seconds, "jump / 1000": seconds, "-jump / 1000": seconds, "(cursor - ownMs) / 1000": seconds,
            "(cursor - counter) / 1000": seconds,
            #"linked ? "the monotonic clock saw no phone step" : "no monotonic link""#:
                ["the monotonic clock saw no phone step", "no monotonic link"],
            "DrainEngine.swift: s.confirmation": ["none", "delivered", "rolled back"],
            "DrainEngine.swift: anchorNote": ["sent"] + ["nothing accepted", "a replay", "the pass limit", "the wizard waits",
                                                         "the background time ran out", "the last fetch gives none"].map { "none (\($0))" },
            // The background refresh task's length (gap-g4-4).
            "AppDelegate.swift: ms": durations,
            // The launch line and the sync log's own (amendment 31).
            "AppDelegate.swift: version": ["0.1.0 (1)", "1.0 (27)", "10.2.11 (146435)", "? (?)"],
            "AppDelegate.swift: os": ["iOS 17.0.0", "iOS 18.7.2", "iOS 26.10.1"],
            "AppDelegate.swift: model": ["iPhone15,2", "iPhone18,3", "arm64"],
            "SyncLogSender.swift: body.count": ["33", "212304", "1048576"], "SyncLogSender.swift: leftOut": counts,
            // The app's screens (WP6c): a status action that could not be saved, a run's end on the wizard, and
            // the kinds of notification RingCore sends, as the scripted fakes' notifier logs them.
            "StatusModel.swift: action.name": [StatusAction.clearLatch(Pause(reason: "any", atMs: 0)), .tryAgainUploads,
                                                .resumeSync, .retryRejected].map(\.name),
            // PKG-7's device check A3: Unix ms, ms since the phone's boot.
            "clock.nowMs()": ["0", "1800000000000"], "(afterMs + 999) / 1000": ["0", "60", "300", "10800"], "waitS": ["0", "1", "60", "10800"], "mono.ms": ["1", "259200000", "31536000000"],
            "WizardModel.swift: Self.describe(outcome)": ["finished", "latched"] + steps.map { "stopped at \($0)" },
            // The dashboard: a facade answer's status and size.
            "DashboardClient.swift: response.status": statuses + ["307", "404"],
            "DashboardClient.swift: response.body.count": ["0", "59", "24047", "524289"],
            "DashboardClient.swift: endpoint": ["today", "night", "metric", "week", "metrics"],
            "ScriptedParts.swift: kind": ["sync_latch", "upload_pause", "drain_pause", "battery_low"],
            // LIVE-1: the restore's reply status after each drain's authentication, and a live session's line.
            "DrainEngine.swift: status": bytes + ["none"],
            "LiveSession.swift: line": Self.liveLines() + Self.sensorSwitchLines(),
            // METRICS-1: a sensor's mode and the last switch's ack after each sync (SensorIO.readAll).
            "Sensors.swift: sensor.name": ["steps", "blood oxygen", "workout heart rate"],
            "Sensors.swift: answer.text": ["mode 1, status 0, state 2, sub 0", "mode 255, status 255, state 255, sub 255", "mode 1, status 0, state 2",
                                           "odd reply, 3 bytes", "refused 255", "no reply", "link lost", "guard refused the frame"],
            "Sensors.swift: ack": ["none", "0", "255", "refused 1", "no reply"], "Sensors.swift: attempts": counts,
            // GEST-0: the Motion session's gesture line (MotionRecognizer.Stats.line).
            "LiveModel.swift: gestures": GestureSegmentationTests.lines(),
            // GEST-1: a recorded step's counts and the recording's size.
            "GestureRecorder.swift: finished.count": ["2107", "2940"], "GestureRecorder.swift: finished.gaps": counts,
            "GestureRecorder.swift: body.count": ["33", "212304", "1048576"],
        ]
        var missing: [String] = []
        func fill(_ template: [Piece], at place: String) -> [String] {
            var filled = [""]
            for piece in template {
                switch piece {
                case .text(let text): filled = filled.map { $0 + text }
                case .value(let expression):
                    let file = place.prefix(while: { $0 != ":" })
                    guard let options = values["\(file): \(expression)"] ?? values[expression] else {
                        missing.append("add samples for \(place): \(expression)")
                        return []
                    }
                    filled = filled.flatMap { message in options.map { message + $0 } }
                }
            }
            return filled
        }
        // The drain's outcomes as it words them, with every reason its source gives.
        let drain = try XCTUnwrap(sources.first(where: { $0.name == "DrainEngine.swift" })?.text)
        var reasons: Set<String> = []
        for start in drain.indices where drain[start...].starts(with: "reason: \"") {
            let line = drain[..<start].filter { $0 == "\n" }.count + 1
            for template in templates(drain, start + 8 ..< literalEnd(drain, start + 8)) ?? [] {
                reasons.formUnion(fill(template, at: "DrainEngine.swift:\(line)"))
            }
        }
        XCTAssertTrue(reasons.contains("the ring refused a command, code 01"), "\(reasons.sorted().prefix(3))")
        let drainOutcomes = ["ok"] + ["gateHeld", "pairingWaits", "alreadyRunning", "other"].map { "skipped (\($0))" }
            + reasons.sorted().flatMap { ["latched (\($0))", "error (\($0))"] }
        values["DrainEngine.swift: Self.describe(outcome)"] = drainOutcomes
        values["DrainEngine.swift: Self.describe(outcome, okEnd)"] = drainOutcomes
            + ["caught up", "stopped below the top", "the pass limit", "the wizard waits", "the background time ran out"]
            .map { "ok (\($0))" }
        values["Pairing.swift: DrainEngine.describe(outcome)"] = drainOutcomes
        // PKG-7: the lines the epoch steps return, which FINAL logs after its commit (`"\(line)"`).
        // Every literal of the three steps is read, and their code may give a line in the forms below only, so that a line
        // that is not a literal of theirs fails here instead of reaching the log unread (N6).
        var epochLines: [String] = []
        for step in ["epochStep", "aboveTheCounter", "aheadOfTheCounter"] {
            let name = try XCTUnwrap(drain.indices.first { drain[$0...].starts(with: "func \(step)(") }, step)
            let parameters = try XCTUnwrap(drain[name...].firstIndex(of: "("))
            let open = try XCTUnwrap(drain[groupEnd(drain, parameters)...].firstIndex(of: "{"))
            let (code, literals) = codeAndLiterals(drain, from: open)
            for literal in literals {
                let place = "DrainEngine.swift:\(drain[..<literal.lowerBound].filter { $0 == "\n" }.count + 1)"
                epochLines += try XCTUnwrap(templates(drain, literal), place).flatMap { fill($0, at: place) }
            }
            XCTAssertEqual(uses(of: ["lines", "return"], in: code, allowed: [
                "varlines:[String]=[]", "lines.append(\"\")", "lines.append(counterBack?\"\":\"\")", "returnlines}",
                "returnlines+[\"\"]}", "return[\"\"]}", "return[]}",
                "returnaboveTheCounter(s,&ring,ownMs:ownMs,at:at,now:now,monoNow:monoNow)}",
            ]), [], "\(step) gives a line in a form this test does not read")
        }
        values["DrainEngine.swift: line"] = epochLines
        // FINAL logs the lines of these steps and no others.
        let engine = codeAndLiterals(drain, from: nil).code
        XCTAssertEqual(uses(of: ["epochLines"], in: engine, allowed: [
            "varepochLines=epochStep(s,&after,now:now,monoNow:monoNow)if!firstLink{",
            "epochLines+=aheadOfTheCounter(s,&after,now:now,monoNow:monoNow)}",
            "epochLines{deps.log.note(\"\",\"\")}",
        ]), [], "FINAL's epoch lines come from elsewhere too")
        // Each method of `Log`, so that a method added to it is read as well.
        let protocols = String(try XCTUnwrap(sources.first(where: { $0.name == "Protocols.swift" })?.text))
        let body = try XCTUnwrap(protocols.range(of: "public protocol Log:")).upperBound
        let methods = protocols[body...].prefix(while: { $0 != "}" }).components(separatedBy: "func ").dropFirst()
            .map { String($0.prefix(while: { $0 != "(" })) }
        XCTAssertEqual(methods, ["note"])
        var calls = 0
        var unsupported: [String] = []
        func read(_ s: [Character], _ name: String) -> [String] {
            var messages: [String] = []
            for (start, open) in logCalls(s, methods) {
                let place = "\(name):\(s[..<start].filter { $0 == "\n" }.count + 1)"
                let close = groupEnd(s, open)
                let arguments = split(s, open + 1 ..< close - 1, at: ",")
                guard arguments.count == 2, let made = templates(s, arguments[1]) else {
                    unsupported.append("a log call of another form at \(place): \(String(s[start ..< close]))")
                    continue
                }
                calls += 1
                messages += made.flatMap { fill($0, at: place) }
            }
            return messages
        }
        // The reader on the forms the calls take: a choice, literals joined by `+`, a literal inside an
        // interpolation; a space or a line break before `(` (the review of 4f78752: such a call was skipped),
        // the name in backticks and a comment before `(` (the review of 1c9617b: so too); and a message of
        // another form, which is reported, not skipped.
        let sample = #"log.note("upload", ok ? "in \(elapsed) ms" : "x " + "\(code.map(ServerError.label) ?? "-"), \(when)")"# + "\n"
            + #"log.note("ble", "new \(unsampled)")"# + "\n"
            + #"log?.note ("ble", "reviewer probe \(unsampled)")"# + "\n"
            + "log?.note\n" + #"    ("ble", "reviewer probe \(unsampled)")"# + "\n"
            + #"log?.`note`("ble", "reviewer probe \(unsampled)")"# + "\n"
            + #"log?.note /* c */ ("ble", "reviewer probe \(unsampled)")"# + "\n"
            + "log?.note // c\n" + #"    ("ble", "reviewer probe \(unsampled)")"# + "\n"
            + #"log?.note("ble", message)"#
        XCTAssertEqual(read(Array(sample), "sample"),
                       durations.map { "in \($0) ms" } + codes.flatMap { code in
                           ["before the store", "with the stored credentials"].map { "x \(code), \($0)" }
                       })
        XCTAssertEqual(missing, [2, 3, 4, 6, 7, 8].map { "add samples for sample:\($0): unsampled" })
        XCTAssertEqual(unsupported, [#"a log call of another form at sample:10: .note("ble", message)"#])
        calls = 0
        missing = []
        unsupported = []
        let messages = sources.flatMap { read($0.text, $0.name) }
        XCTAssertEqual(missing, [], "\(missing.count) interpolations without samples")
        XCTAssertEqual(unsupported, [])
        // On the tree merged with main at 8409f86 (WP5b, WP5c, WP6b, WP6d), 100 calls give 27,091 messages.
        // The drain and the wizard write a reply's code, not its bytes (`session ended: latched (the ring
        // refused a command, code 01)`), as the Project Agent ruled, so rule 3 takes none of them.
        XCTAssertTrue(Set(["ready", "link ended", "att error 13", "a late answer to an earlier cancel: not this connect's end", "session ended: latched (the ring refused a command, code 01)",
                           "link cancelled after a skipped session", "skipped: no drain engine for this ring",
                           "gate set: 0 pending connects cancelled",
                           "R9 probe after install code 01: keyed", "r4 nonce request refused, code 02",
                           "fetch: back 100, result ff, n 0, left 0, envelopes 0, records 0, new 0, far ahead 0, below start 0, descents 0, 0 bytes, 0 ms",
                           "fetch: back none, result 00, n 65535, left 16777216, envelopes 4096, records 4096, new 4096, far ahead 12, below start 4096, descents 4095, 16777216 bytes, 120000 ms",
                           "final: replay yes, replaying kept, confirmation rolled back, anchor none (a replay)",
                           "clock: the phone's clock moved -12 s against its monotonic clock",
                           "restart: the ring's counter restarted (its zero moved -12 s, the counter went back)",
                           "ahead: the cursor lies 3 s above the counter (a record dated ahead of the ring's clock); the reset waits, and the ring is read from 0 once its counter passes it",
                           "session ended: ok (caught up)", "session ended: ok (the pass limit)",
                           "tail: 3 new left for the next session", "flush: 3 sent, 7 released, 0 also fetched",
                           "yield: the background time ran out", "expiry: the session will finish at the next safe point",
                           "final: replay no, replaying kept, confirmation none, anchor none (the background time ran out)",
                           "clock record known: the ring logs the clock command", "refresh task: expired after 146435 ms",
                           "refresh task: completed after 146435 ms"])
            .isSubset(of: messages), "\(calls) calls, \(messages.count) messages")
        return messages
    }

    #if os(Linux) || os(macOS)
    /// The app's own requests against the backend's endpoint (amendment 31 §4), each body from a phone of its own: the
    /// endpoint takes 6 an hour from one. Then the first body with one byte the form does not allow.
    private static let diagnosticsScript = """
    import json, os, sys
    data = os.environ["CRACKED_OURA_DATA_DIR"]
    from backend.src import database
    assert os.path.realpath(str(database.BASE_DIR)) == os.path.realpath(data), "not the scratch directory"
    database.init_db()
    from fastapi.testclient import TestClient
    from backend.src.api.main import app
    from backend.src.ring import devices, role, synclog

    asked = json.loads(sys.stdin.read())
    role.write_role("live")
    client = TestClient(app)

    def post(number, request, body):
        cert = "%040x" % number
        device_id, token = devices.create_device("phone%d" % number, cert)
        headers = {**request["headers"], "Authorization": "Bearer " + token, "X-Client-Fingerprint": cert}
        status = client.post(request["target"], content=body, headers=headers).status_code
        kept = [log for log in synclog.stored() if log.device_id == device_id]
        return [status, bool(kept) and devices.read_private(synclog._path(device_id)) == body]

    taken = [post(number, request, request["body"].encode("ascii")) for number, request in enumerate(asked)]
    bad = post(len(asked), asked[0], asked[0]["body"].encode("ascii").replace(b" ", b"\\x1b", 1))
    print(json.dumps({"taken": taken, "bad": bad}))
    """

    /// Amendment 31 §10, App 12: the backend takes what the app's file makes of every registered message and of one at
    /// the scrubber's cut, in the request the app sends.
    func testTheBackendTakesTheSyncLogsLines() async throws {
        guard let python = CrossCheck.python() else {
            throw XCTSkip("set RINGCORE_PYTHON to the backend's Python to run the cross-check")
        }
        let long = String(repeating: "word ", count: 120)
        XCTAssertGreaterThan(LogScrubber.scrub(long).utf8.count, LogScrubber.maxLength - 1)
        let messages = [long] + (try registeredMessages())
        let categories = LogScrubber.categories.sorted() + ["none of them"]
        let transport = ScriptedTransport()
        // So few that the file drops none, however long they are.
        let perBody = 1900
        for start in stride(from: 0, to: messages.count, by: perBody) {
            let scratch = try CrossCheck.scratchDirectory("synclog-lines")
            defer { try? FileManager.default.removeItem(at: scratch) }
            let file = SyncLogFile(files: try DarwinFileStore(root: scratch.path), clock: SteppedClock(1_800_000_000_364))
            let log = SystemLog(sink: file), part = messages[start...].prefix(perBody)
            for (number, message) in part.enumerated() { log.note(categories[number % categories.count], message) }
            let (body, leftOut) = file.outgoing()
            XCTAssertEqual(leftOut, 0)
            XCTAssertEqual(body.filter { $0 == 0x0a }.count, part.count)
            transport.then(plain(204))
            _ = await ServerClient(address: testAddress, token: testToken, transport: transport).sendSyncLog(body)
        }
        XCTAssertEqual(Set(transport.requests.map(\.method)), ["POST"])
        let asked: [[String: Any]] = transport.requests.map {
            ["target": $0.url.path, "headers": $0.headers, "body": String(decoding: $0.body ?? [], as: UTF8.self)]
        }
        let answers = try ServerContractCrossCheckTests.backend(python, Self.diagnosticsScript,
                                                                input: Array(try JSONSerialization.data(withJSONObject: asked)))
        let taken = try XCTUnwrap(answers["taken"] as? [[Any]])
        XCTAssertEqual(taken.count, (messages.count + perBody - 1) / perBody)
        XCTAssertEqual(taken.map { $0.first as? Int }, taken.map { _ in 204 })
        XCTAssertEqual(taken.map { $0.last as? Bool }, taken.map { _ in true }, "stored as sent")
        let bad = try XCTUnwrap(answers["bad"] as? [Any])
        XCTAssertEqual(bad.first as? Int, 400)
        XCTAssertEqual(bad.last as? Bool, false)
    }
    #endif

    /// The failure's numbers pass, whatever they are.
    func testEveryFailureCodePasses() {
        for code in -3010 ... -900 {
            let stream = [nil, 1, 54, 61, -9802, -9807, -9825, 2147483647][(code + 3010) % 8]
            let failure = TransportFailure.from(NSError(domain: NSURLErrorDomain, code: code, userInfo: stream.map { ["_kCFStreamErrorCodeKey": $0] } ?? [:]))
            let line = "sync log: no answer (\(failure))"
            XCTAssertEqual(LogScrubber.scrub(line), line)
        }
    }

    /// The calls that log one variable and nothing else, each with every function that builds the line (amendment 31
    /// §10, App 13). Whoever reviews an entry checks that no function is missing from it.
    /// LIVE-1: a live session's line for every end, both kinds, empty and with counts, OFF answered or not.
    static func liveLines() -> [String] {
        [LiveKind.motion, .heartRate, .both].flatMap { kind in
            LiveEnd.allCases.flatMap { end -> [String] in
                var full = LiveSummary(kind: kind, end: end)
                full.durationMs = 300_000
                (full.rates, full.acmFrames, full.acmSamples, full.seqJumps) = ([50, 51], 7499, 14998, 12)
                (full.beats, full.validBeats, full.beatPairs, full.jumps) = (350, 349, 347, 40)
                full.startStatus = "00"
                if kind == .both { (full.motionStatus, full.gone) = ("02", "motion refused, status 02") }   // GEST-6
                // LIVE-2: the subscription's statuses, the tag buckets, the 2f28 share and the source.
                (full.subscribeStatus, full.unsubscribeStatus) = ("00", "00")
                full.tags = ["2f23": 1, "2f27": 2, "80": 45, "2f28": 120, "33": 3, "partial": 1]
                (full.words28, full.plausible28, full.beatSources) = (120, 7, ["80", "2f28"])
                var unanswered = full
                (full.offAcked, full.restoreStatus) = (true, "00")
                (unanswered.offAcked, unanswered.restoreStatus, unanswered.startStatus) = (false, "no reply", "ff")
                (unanswered.subscribeStatus, unanswered.unsubscribeStatus, unanswered.beatSources) = ("no reply", "not sent", ["80"])
                var cleanup = full, cleanupUnanswered = unanswered
                (cleanup.cleanup, cleanupUnanswered.cleanup) = (true, true)
                // LIVE-5: a connect that ran out of time says so ("connect timed out").
                var timedOut = LiveSummary(kind: kind, end: end), timedOutCleanup = cleanup
                (timedOut.failure, timedOutCleanup.failure) = (.error(reason: "connect timed out"), .error(reason: "connect timed out"))
                return [LiveSummary(kind: kind, end: end).line(), full.line(), unanswered.line(), cleanup.line(), cleanupUnanswered.line(),
                        timedOut.line(), timedOutCleanup.line()]
            }
        }
    }

    /// METRICS-1: a switch's line (SensorSwitch.line, by LiveSummary.line).
    static func sensorSwitchLines() -> [String] {
        RingSensor.allCases.flatMap { sensor in
            LiveEnd.allCases.flatMap { end -> [String] in
                var summary = LiveSummary(kind: .motion, end: end), did = SensorSwitch(sensor, on: false)
                summary.sensor = did
                var lines = [summary.line()]
                for (ack, answer) in [(SensorAck.status(255), SensorAnswer.mode(255, rest: [255, 255, 255])), (.refused(255), .odd(count: 4)),
                                      (.none, .lost), (.status(0), .refused(255))] {
                    (did.sent, did.ack, did.readBack, did.attempts) = (true, ack, answer, 146_435)
                    summary.sensor = did
                    lines.append(summary.line())
                }
                return lines
            }
        }
    }

    private static let passedWhole = [
        // Read by hand in PKG-7a's independent review (34435d6): these three put only seconds and fixed words into their
        // lines, and no other function builds them.
        PassedWhole(file: "DrainEngine.swift", expression: "line", builtBy: ["epochStep", "aboveTheCounter", "aheadOfTheCounter"]),
        // LIVE-1: counts, status bytes and fixed words (LiveSummary.line).
        PassedWhole(file: "LiveSession.swift", expression: "line", builtBy: ["line"]),
        // GEST-0: counts, g to two decimals and the built-in gestures' names (MotionRecognizer.Stats.line).
        PassedWhole(file: "LiveModel.swift", expression: "gestures", builtBy: ["line"]),
    ]

    /// The scrubber does not stop a host name, a serial, a passphrase or a health value: only the callers' rule keeps
    /// them out (amendment 31 §3). No value with such a name is logged, as a message or as a drain outcome's reason.
    /// It reads names, not values. A variable joined to other text inside a function that `passedWhole` lists is not
    /// followed: whoever reviews an entry reads those functions for it.
    func testNoLogCallUsesAPrivateName() throws {
        let sources = try logSources()
        XCTAssertGreaterThan(sources.reduce(0) { $0 + logCalls($1.text).count }, 160)
        XCTAssertEqual(privateNames(in: sources, listed: Self.passedWhole), [])
        // Nor the fields the owner types into, nor what a code or a token holds.
        XCTAssertEqual(privateNames(in: sources, listed: Self.passedWhole, words: ["typed", "code.value", "authorization"]), [])
    }

    func testThePrivateNameTestFindsWhatItMust() {
        let file = "Sample.swift"
        func found(_ text: String, _ listed: [PassedWhole] = []) -> [String] { privateNames(in: [(file, Array(text))], listed: listed) }
        for (text, word) in [
            (#"log.note("ble", "ring \(serial)")"#, "serial"),
            (#"log.note("ble", "ring \(ring.Serial)")"#, "serial"),
            (#"log.note("ble", "\(count) from \(peripheralName)")"#, "peripheral"),
            (#"log.note("ble", ok ? "fine" : "at " + "\(server.HOST ?? "-")")"#, "host"),
            (#"log.note("drain", "failed: \(error.localizedDescription)")"#, "localizedDescription"),
            (#"return .error(reason: "hr \(bpm)")"#, "bpm"),
            (#"return .error(reason: "code \(code), \(sample.HRV)")"#, "hrv"),
            ("return .error(reason: s.serial)", "serial"),
        ] {
            XCTAssertEqual(found(text).count, 1, text)
            XCTAssertTrue(found(text).first?.hasSuffix("has the word \(word)") == true, "\(found(text))")
        }
        for text in [#"log.note("ble", "ring \(count), serial and host as words")"#, #"return .error(reason: "code \(code)")"#, #"// "\(serial)""#] {
            XCTAssertEqual(found(text), [], text)
        }
        XCTAssertEqual(found(#"log.note("ble", message)"#).count, 1, "a message of another form is not skipped")
        for text in [
            #"return .error(reason:"hr \(bpm)")"#,
            "return .error(reason:\n    \"hr \\(bpm)\")",
            #"return .error(reason: late ? "hr \(bpm)" : "late")"#,
            "return .error(reason: late\n    ? \"hr \\(bpm)\" : \"late\")",
            #"return .error(reason: "hr " + "\(bpm)")"#,
            #"return .error(reason: "hr " + rate)"#,
            #"return .error(reason: worded(bpm))"#,
            "let reason = \"hr \\(bpm)\"\nreturn .error(reason: reason)",
            "let reason = late\n    ? \"hr \\(bpm)\" : \"late\"\nreturn .error(reason: reason)",
            "let reason: String = \"hr \\(bpm)\"\nreturn .error(reason: reason)",
        ] {
            XCTAssertEqual(found(text).count, 1, "\(text): \(found(text))")
        }
        for text in ["func end(_ n: Int, reason: String) {}", "var reason: String\nvar n = 1", "return .error(reason: Self.lost)",
                     "let reason = \"lost\"\nreturn .error(reason: reason)", "if reason == other {}", "// the reason: worded(bpm)"] {
            XCTAssertEqual(found(text), [], text)
        }

        // A message that is one variable: only with the functions that build it, which are then read.
        let call = #"log.note("drain", "\(line)")"# + "\n"
        func entry(_ functions: [String], _ expression: String = "line", in file: String = "Sample.swift") -> PassedWhole {
            PassedWhole(file: file, expression: expression, builtBy: functions)
        }
        let clean = """
        func step(_ n: Int) -> String {
            // it's "\\(serial)" in a comment, and a lone " too
            let end = { "}" }()
            return "step \\(n) \\(end)" /* " */
        }
        func other() -> String { "\\(serial)" }
        """
        let unclean = #"func more() -> [String] { if n > 0 { return ["n \(n)", "of \(ring.serial)"] }; return [] }"#
        XCTAssertEqual(found(call + clean), ["Sample.swift:1: line is logged whole: list it with the functions that build it"])
        XCTAssertEqual(found(#"log.note("drain", "\(entry.text)")"#).count, 1)
        XCTAssertEqual(found(call + clean, [entry(["step"])]), [])
        XCTAssertEqual(found(call + clean + "\n" + unclean, [entry(["step", "more"])]), ["Sample.swift: more: ring.serial has the word serial"])
        XCTAssertEqual(found(call + clean, [entry(["step", "gone"])]), ["Sample.swift: line: no function gone"])
        XCTAssertEqual(found(clean, [entry(["step"])]), ["Sample.swift: line: no such call"])
        XCTAssertEqual(found(call + clean, [entry(["step"], "text")]).count, 2, "another expression is not listed")
        XCTAssertEqual(found(call + clean, [entry(["step"], in: "Other.swift")]).count, 2, "nor another file's call")
    }

    func testTimestampsUUIDsSerialsAndOrdinaryTextPass() {
        for line in [
            "at 2026-12-08 18:25:48.364",
            "at 2026-12-08T18:25:48Z",
            "at 2026-12-08T18:25:48.364+01:00 and 2026-12-08T18:25:48-0330",
            "window 2026-12-08 18:25:48 to 2026-12-08 19:00:00, next 2026-12-09.",
            "at 18:25:48 then 18:25:49.5",
            "batch 12 6f1c2a34-9b7e-4c1d-8a2f-0123456789ab sealed",
            "uploaded 3 of 4: 6f1c2a34-9b7e-4c1d-8a2f-0123456789ab, 00000000-0000-4000-8000-000000000002",
            "Session-6f1c2a34-9b7e-4c1d-8a2f-0123456789ab done",
            "peripheral 0F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F1",
            "serial 1803080010",
            "serial SYNTHETIC0001",
            "retry in 1, 5, 15, 60 min",
            "battery 95% progress 100% 3/4",
            "firmware 2.10.4 api 1.2.3 ip 192.168.1.20",
            "frame tag 2f len 17",
            "summary result 0 bytes_left 0",
            #"line end \x0d\x0a"#,
            "peripheralIdentifierChangedAgainAndAgain",
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), line)
        }
    }

    func testNearMissesOfTheKeptFormsAreRedacted() {
        for (line, expected) in [
            // The key spelled as a UUID of no version the app makes: 16 bytes like any other.
            ("id 4431967d-8bac-c265-9743-142b68391d9a", "id <redacted>"),
            ("id 4431967d-8bac-4265-c743-142b68391d9a", "id <redacted>"),
            // A time of day that is only the head of a longer chain, or out of range.
            ("write 12:34:56:78:9a", "write <redacted>"),
            ("write 24:10:44", "write <redacted>"),
            ("write 2f:11:2d", "write <redacted>"),
            // A date that is out of range, or the head of a longer chain.
            ("at 2026-13-08 18:25", "at <redacted>"),
            ("at 2026-12-08-44-31", "at <redacted>"),
            // A frame just before a kept UUID: the frame goes, the UUID stays.
            ("write 2f 11 2d 6f1c2a34-9b7e-4c1d-8a2f-0123456789ab", "write <redacted> 6f1c2a34-9b7e-4c1d-8a2f-0123456789ab"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
    }

    /// The holes the header lists, pinned so that closing or widening one is a deliberate change.
    func testTheDocumentedHolesPass() {
        for line in [
            "write 24 10",                    // two groups
            "write 12:34:56",                 // three bytes that read as a time of day
            #"write \x24\x10"#,               // two escapes
            "write 2f ---> 11 ---> 2d ---> a3",  // a frame whose separators have four characters
            #"write \x2fABCD\x11ABCD\x2d"#,     // escapes four characters apart, outside a bytes literal
            "state fadedcab",                 // a hex word of letters only
            "id 1803080010",                  // a hex word of digits only
            // No key bytes are pinned here (round 5): the holes that let a key pass are only listed in the
            // header.
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), line)
        }
    }

    func testEscapesLinkedToTheEndOfARedactionGoWithIt() {
        // Finding F3(b): rule 2 took the `22` of `%22`, and the two escapes after it passed.
        for (line, expected) in [
            (#"x 9001-01-01.263767651->A0A6BFA 6708=%22\x3c\x42 ok"#, "x <redacted> ok"),
            (#"write 2f 11 2d=%22\x3c\x42 ok"#, "write <redacted> ok"),
            (#"key 44 1 96 d 8b ac 2 65 97 3 14 2b 8 39 1d %9a ok"#, "key <redacted> ok"),
            // After the other rules as well: 16 hex digits, a short frame, base64.
            (#"key 4431967d8bacc2659743142b68391d9a\x41 ok"#, "key <redacted> ok"),
            (#"frame 2f112d0102 \x41\x42 ok"#, "frame <redacted> ok"),
            (#"key RDGWfYuswmWXQxQraDkdmg==, %41 ok"#, "key <redacted> ok"),
            // Not linked: four characters or a line break between.
            (#"frame 2f112d0102 abc\x41 ok"#, #"frame <redacted> abc\x41 ok"#),
            ("frame 2f112d0102\n\\x41 ok", #"frame <redacted> \x41 ok"#),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
    }

    func testEscapesOnSeparateLinesAreNotLinked() {
        // Rule 4 links escapes across anything but a line break; the line breaks become spaces.
        XCTAssertEqual(LogScrubber.scrub("write \\x2f\n\\x11\r\n\\x2d"), #"write \x2f \x11  \x2d"#)
        XCTAssertEqual(LogScrubber.scrub("write \\x2f \\x11 \\x2d"), "write <redacted>")
    }

    /// Each rule and each kept form just inside and just outside its bound.
    func testEachRuleAtItsBound() {
        for (line, expected) in [
            // Rule 1: 16 hex digits in a row inside a word; 15 pass.
            ("nonce g0e2d6a0a08c99b43", "nonce g<redacted>"),
            ("nonce g0e2d6a0a08c99b4", "nonce g0e2d6a0a08c99b4"),
            // Rule 4: escapes three characters apart are linked (four apart pass, see the holes).
            (#"write \x2fABC\x11ABC\x2d"#, "write <redacted>"),
            // Rule 5: 8 hex digits with a digit and a letter; 7 pass.
            ("frame 2f112d01 sent", "frame <redacted> sent"),
            ("frame 2f112d0 sent", "frame 2f112d0 sent"),
            // Rule 6: 16 characters with a digit; 15 pass.
            ("token Gh1Gh1Gh1Gh1Gh1G", "token <redacted>"),
            ("token Gh1Gh1Gh1Gh1Gh1", "token Gh1Gh1Gh1Gh1Gh1"),
            // A date followed by `,` and a digit is the head of a chain, not a date.
            ("at 2026-12-08,44,31", "at <redacted>"),
            ("at 2026-12-08, 44", "at 2026-12-08, 44"),
            // A UUID likewise.
            ("id 6f1c2a34-9b7e-4c1d-8a2f-0123456789ab-44-31", "id <redacted>"),
            ("id 6f1c2a34-9b7e-4c1d-8a2f-0123456789ab- 44", "id 6f1c2a34-9b7e-4c1d-8a2f-0123456789ab- 44"),
            // Day 1-31.
            ("at 2026-12-31 18:25", "at 2026-12-31 18:25"),
            ("at 2026-12-32 18:25", "at <redacted>"),
            ("at 2026-12-00 18:25", "at <redacted>"),
            // Minute 0-59, second 0-60 (a leap second).
            ("at 12:59:56", "at 12:59:56"),
            ("write 12:60:56", "write <redacted>"),
            ("at 23:59:60", "at 23:59:60"),
            ("write 12:34:61", "write <redacted>"),
            // A fraction of up to nine digits; a tenth makes it no time, and the three bytes before go.
            ("at 18:25:48.123456789", "at 18:25:48.123456789"),
            ("at 18:25:48.1234567890", "at <redacted>.1234567890"),
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), expected, line)
        }
    }

    func testWordsAndNumbersThatOnlyResembleBytesPass() {
        for line in [
            "x2f 11 2d",                    // the first group starts inside a word: two groups are left
            "11 2d 2fold",                  // the third group runs on into a word
            "wrote 20 of 40 frames in 1500 ms",
            "batch 12 records 3400 bytes 17 ms",
            "peripheralIdentifierChanged",  // long, but no digit
            "http status 404 after 2500 ms",
            "decoded 12345678 ticks",       // eight digits and no letter: a number
            "state fadedcab",               // seven hex letters: a word
            "id 6F1C2A34-9B7E-4C1D-8A2F-0123456789AB done",
        ] {
            XCTAssertEqual(LogScrubber.scrub(line), line)
        }
    }

    func testTheCutComesAfterTheScrubbing() {
        // 490 characters, then the key: a cut made first would leave ten of its digits standing.
        let line = String(repeating: "x", count: 490) + "4431967d8bacc2659743142b68391d9a"
        let out = LogScrubber.scrub(line)
        XCTAssertFalse(out.contains("4431"), out)
        XCTAssertEqual(out, String(repeating: "x", count: 490) + "<redacted>")
        let padded = String(repeating: "y ", count: 248) + "4431 967d 8bac c265 9743 142b 6839 1d9a"
        XCTAssertFalse(LogScrubber.scrub(padded).contains("4431"))
        // The same for the new rules: escapes, ` | ` groups and unpadded base64 across the cut.
        let key = hex("4431967d8bacc2659743142b68391d9a")
        for spelling in [key.map { String(format: "\\x%02x", $0) }.joined(),
                         key.map { String(format: "%02x", $0) }.joined(separator: " | "),
                         "RDGWfYuswmWXQxQraDkdmg"] {
            let out = LogScrubber.scrub(String(repeating: "y ", count: 245) + spelling)
            XCTAssertEqual(out, String(repeating: "y ", count: 245) + "<redacted>")
        }
    }

    // MARK: Cost (finding: 10 KB of `Gh-` took 9 s)

    /// Long lines of near misses, the reviewer's units among them. Each word start inside a base64 run that
    /// fails rule 6 scanned the rest of the run again: 40 KB of `Gh-` took 91 s, of `gh/` 76 s. Now a debug
    /// build takes 6 to 33 ms for any of them; the bound allows 25 ms per KB.
    func testLongLinesScrubInLinearTime() {
        let units = ["1 ", "a-", "Ab/", "12:", "gh/", "Gh-", "GH_", "ab cd gh ", #"\x41\x42 gh "#, "Ghij-",
                     "g0123456789abcde-", "b'b\"", "b'x", "2f 11 ", "ab:cd:ef:gh ", "xY_",
                     "6f1c2a34-9b7e-4c1d-8a2f-0123456789ab-", "1 12:34:56 ", "2026-12-08 9 ", #"(b'\x41', "#,
                     #"\x41 b'\x42' "#, "2f112d0102/Ab ", #"\x41\x42\x43Ab "#, #""ab", "#, #"1    "''"   x "#,
                     #"gh\/"#, "gh%2f", "abcdefghijklmnopqrstuvw-", "abcdefGhijklmnopqrStuw ",
                     // Round 5: a `J` glued inside a run is no frame start, and must not undo the memo.
                     "TXJGLLLLLLLLLLLLLLLLL-",
                     // Each URL here starts inside one chain of groups that runs to the end of the line; judging
                     // every URL anew scanned the rest of the chain again (40 KB of `a://b ` took 616 ms -O).
                     "a://b ", "ab://c?", "a:// "]
        // The review of 1c9617b: in one URL, each piece of 16 hex digits scanned the run to the line's end
        // (40 KB took 7,965 ms); and many keys in one piece look for the next `/` once (looked for anew,
        // 40 KB took 642 ms and 400 KB 62 s), so these go to 160 KB as well.
        let urls = [("https://h/", "0123456789abcdef+/"), ("https://h/", "0123456789abcdef.")]
        for (head, unit) in units.map({ ("", $0) }) + urls {
            // The small size first: a quadratic scrub fails there within a second or so instead of holding
            // the run for minutes on the large one.
            for size in [4_000, 40_000] + (head.isEmpty ? [] : [160_000]) {
                let line = head + String(repeating: unit, count: (size - head.utf8.count) / unit.utf8.count)
                let limit = Double(size) / 40_000
                let started = Date()
                _ = LogScrubber.scrub(line)
                let seconds = Date().timeIntervalSince(started)
                XCTAssertLessThan(seconds, limit, "\(size) bytes of \(unit.debugDescription)")
                if seconds >= limit { break }
            }
        }
    }

    func testARunTooWeakForRule6DoesNotShieldTheNextOne() {
        // What the scrub skips is the rest of a run already found too weak; the next run is judged anew.
        XCTAssertEqual(LogScrubber.scrub("peripheralIdentifierChanged RDGWfYuswmWXQxQraDkdmg"),
                       "peripheralIdentifierChanged <redacted>")
        XCTAssertEqual(LogScrubber.scrub("gh/gh/gh/gh/gh/gh/ RDGWfYuswmWXQxQraDkdmg"), "gh/gh/gh/gh/gh/gh/ <redacted>")
        XCTAssertEqual(LogScrubber.scrub("Gh-Gh-Gh-Gh-Gh-Gh-Gh-Gh-RDGWfYuswmWXQxQraDkdmg ok"), "<redacted> ok")
    }

    func testLineBreaksAndLength() {
        XCTAssertEqual(LogScrubber.scrub("a\nb\r\nc"), "a b  c")
        // 500 bytes pass whole; one more and the line is cut at 500.
        let exact = String(repeating: "x", count: LogScrubber.maxLength)
        XCTAssertEqual(LogScrubber.scrub(exact), exact)
        XCTAssertEqual(LogScrubber.scrub(exact + "y"), exact + "...")
        XCTAssertEqual(LogScrubber.maxLength, 500)
        let long = String(repeating: "x", count: 5000)
        let out = LogScrubber.scrub(long)
        XCTAssertEqual(out.count, LogScrubber.maxLength + 3)
        XCTAssertTrue(out.hasSuffix("..."))
    }

    func testCategories() {
        XCTAssertEqual(LogScrubber.category("ble"), "ble")
        XCTAssertEqual(LogScrubber.category("drain"), "drain")
        XCTAssertEqual(LogScrubber.category("upload"), "upload")
        XCTAssertEqual(LogScrubber.category("pairing"), "pairing", "gap-g4-6")
        XCTAssertEqual(LogScrubber.category("background"), "background", "gap-g4-6")
        XCTAssertEqual(LogScrubber.category("dashboard"), "dashboard")
        XCTAssertEqual(LogScrubber.category("BLE"), "other")
        XCTAssertEqual(LogScrubber.category("x\ny"), "other")
    }

    func testTheLogScrubsBeforeItWrites() {
        let sink = RecordingSink()
        let log: Log = SystemLog(sink: sink)
        log.note("drain", "auth block a38a8772d3acb6db5c2b516dd56987c8 sent")
        log.note("nonsense", "hello")
        XCTAssertEqual(sink.lines.map(\.category), ["drain", "other"])
        XCTAssertEqual(sink.lines.map(\.message), ["auth block <redacted> sent", "hello"])
        XCTAssertEqual(SystemLog.subsystem, "org.crackedoura.ring")
    }
}

/// Python's `repr` of bytes, and the quote it chose.
func pythonRepr(_ bytes: [UInt8]) -> (literal: String, quote: String) {
    let quote: UInt8 = bytes.contains(0x27) && !bytes.contains(0x22) ? 0x22 : 0x27
    var inside = ""
    for byte in bytes {
        switch byte {
        case 0x5c: inside += #"\\"#
        case 0x09: inside += #"\t"#
        case 0x0a: inside += #"\n"#
        case 0x0d: inside += #"\r"#
        case quote: inside += #"\"# + String(UnicodeScalar(byte))
        case 0x20 ... 0x7e: inside += String(UnicodeScalar(byte))
        default: inside += String(format: #"\x%02x"#, byte)
        }
    }
    let mark = String(UnicodeScalar(quote))
    return ("b" + mark + inside + mark, mark)
}

/// Whether `out` still shows 8 bytes of the key or more, as consecutive pieces of it (each `perPiece` bytes)
/// joined by `separator`.
func showsEightKeyBytes(_ out: String, _ pieces: [String], _ separator: String, perPiece: Int) -> Bool {
    let width = (8 + perPiece - 1) / perPiece
    return (0 ... (pieces.count - width)).contains { out.contains(pieces[$0 ..< $0 + width].joined(separator: separator)) }
}

/// SplitMix64, for seeded fuzzing.
struct SplitMix {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}

final class RecordingSink: LogSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [(category: String, message: String)] = []
    var lines: [(category: String, message: String)] { lock.withLock { _lines } }
    func write(category: String, message: String) { lock.withLock { _lines.append((category, message)) } }
}

// Reading the app's log calls from its sources (testEveryMessageTheAppLogsPassesUnchanged).

/// A log message as written: its literal text and the expressions it interpolates.
private enum Piece { case text(String), value(String) }

/// The app's and RingCore's sources.
func logSources() throws -> [(name: String, text: [Character])] {
    let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    var sources: [(name: String, text: [Character])] = []
    for directory in ["App/Sources", "RingCore/Sources"] {
        let root = ios.appendingPathComponent(directory)
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects ?? []
        XCTAssertFalse(files.isEmpty, root.path)
        for case let file as URL in files where file.pathExtension == "swift" {
            sources.append((file.lastPathComponent, Array(try String(contentsOf: file, encoding: .utf8))))
        }
    }
    return sources
}

/// The index of the first character from `start` on that is neither space nor comment.
private func codeStart(_ s: [Character], _ start: Int) -> Int {
    var i = start
    while i < s.count {
        if s[i].isWhitespace {
            i += 1
        } else if s[i] == "/", s[i...].starts(with: "//") {
            i = s[i...].firstIndex(of: "\n") ?? s.count
        } else if s[i] == "/", s[i...].starts(with: "/*") {
            i += 2
            while i < s.count, !s[i...].starts(with: "*/") { i += 1 }
            i += 2
        } else {
            break
        }
    }
    return i
}

/// Each call of a method of `Log`: where its `.` and its `(` are. `.note(`, `.note (`, ``.`note`(`` and
/// `.note /* c */ (`, which Swift reads as a call; and `.note` with `(` on the next line, which Swift does not
/// compile, read as one too, so that no spelling is skipped.
private func logCalls(_ s: [Character], _ methods: [String] = ["note"]) -> [(start: Int, open: Int)] {
    s.indices.filter { s[$0] == "." }.compactMap { start in
        methods.compactMap { method -> Int? in
            guard let name = [method, "`\(method)`"].first(where: { s[(start + 1)...].starts(with: $0) }) else { return nil }
            let open = codeStart(s, start + 1 + name.count)
            return open < s.count && s[open] == "(" ? open : nil
        }.first.map { (start, $0) }
    }
}

/// Every write to a log sink, every append to a file (the only `append` of two values), and, outside SyncLogFile.swift,
/// every use of the sync log's path: `<file>: <call>`.
func logWrites(in sources: [(name: String, text: [Character])]) -> [String] {
    var found: [String] = []
    for (name, s) in sources {
        for (start, open) in logCalls(s, ["write", "append"]) {
            let end = groupEnd(s, open), arguments = split(s, open + 1 ..< end - 1, at: ",")
            let appends = String(s[start ..< open]).contains("append") && arguments.count == 2
            guard appends || s[codeStart(s, open + 1)...].starts(with: "category") else { continue }
            let receiver = s[..<start].lastIndex { !$0.isLetter && !$0.isNumber && $0 != "_" }.map { $0 + 1 } ?? 0
            found.append("\(name): " + String(s[receiver ..< end]).split(whereSeparator: \.isWhitespace).joined(separator: " "))
        }
        guard name != "SyncLogFile.swift" else { continue }
        let text = String(s)
        for path in ["Log/", "sync.log", "SyncLogFile.current", "SyncLogFile.older"] where text.contains(path) { found.append("\(name): \(path)") }
    }
    return found.sorted()
}

/// A log call whose message is one variable and nothing else, with every function that builds the line.
private struct PassedWhole {
    let file: String, expression: String, builtBy: [String]
}

/// Names that say a value is private: an interpolated expression that holds one, in any case, is a fault.
private let privateWords = [
    "serial", "host", "address", "url", "path", "passphrase", "password", "secret", "token", "key", "nonce", "email", "subject", "uuid",
    "identifier", "peripheral", "battery", "percent", "bpm", "hrv", "temperature", "heart", "sleep", "reading", "localizedDescription",
]

/// The reasons that are neither a literal nor a name, and the one name that only looks private, each read by a reviewer:
/// none puts a value into its text.
private let reviewedReasons: Set<String> = [
    "DrainEngine.swift: Self.noKeyReason",
    #"DrainEngine.swift: weight == Self.authSilenceWeight ? "no authentication result" : "link lost""#,
    #"Pairing.swift: reason + " " + Self.noForgetText"#,
    "Pairing.swift: withoutResetAdvice(reason)",
    "TodayView.swift: scenePhase == .active ? [] : .privacy",   // SwiftUI's `redacted(reason:)`
    "SleepView.swift: scenePhase == .active ? [] : .privacy",
    "TrendsView.swift: scenePhase == .active ? [] : .privacy",
    "MetricView.swift: scenePhase == .active ? [] : .privacy",
]

/// The value of each `reason:` and `reason =`, however it is spaced, outside `//` comments. It ends at a `,`, a closing
/// parenthesis, a brace, or a line break that no operator follows.
private func reasons(_ s: [Character]) -> [Range<Int>] {
    func inName(_ i: Int) -> Bool { s.indices.contains(i) && (s[i].isLetter || s[i].isNumber || s[i] == "_") }
    return s.indices.filter { s[$0] == "r" && !inName($0 - 1) && s[$0...].starts(with: "reason") && !inName($0 + 6) }.compactMap { start in
        let line = s[..<start].lastIndex(of: "\n").map { $0 + 1 } ?? 0
        let mark = codeStart(s, start + 6)
        guard !String(s[line ..< start]).contains("//"), mark < s.count,
              s[mark] == ":" || s[mark] == "=" && !s[mark...].starts(with: "==") else { return nil }
        let first = codeStart(s, mark + 1)
        var i = first
        while i < s.count, !",){};".contains(s[i]) {
            if s[i] == "\"" { i = literalEnd(s, i); continue }
            if s[i] == "(" { i = groupEnd(s, i); continue }
            if s[i] == "\n" || s[i...].starts(with: "//") {
                let next = codeStart(s, i)
                guard next < s.count, "?:+.".contains(s[next]) else { break }
                i = next
            }
            i += 1
        }
        return split(s, first ..< i, at: ",")[0]
    }
}

/// The faults of every log call and of every `reason:`, which reaches the log with a drain's outcome.
private func privateNames(in sources: [(name: String, text: [Character])], listed: [PassedWhole], words: [String] = privateWords) -> [String] {
    var faults: [String] = [], met: Set<Int> = []
    func check(_ expressions: [String], _ place: String) {
        for expression in expressions {
            for word in words where expression.lowercased().contains(word.lowercased()) { faults.append("\(place): \(expression) has the word \(word)") }
        }
    }
    func values(_ pieces: [Piece]) -> [String] { pieces.compactMap { if case .value(let expression) = $0 { expression } else { nil } } }
    for (name, s) in sources {
        func place(_ start: Int) -> String { "\(name):\(s[..<start].filter { $0 == "\n" }.count + 1)" }
        for (start, open) in logCalls(s) {
            let arguments = split(s, open + 1 ..< groupEnd(s, open) - 1, at: ",")
            guard arguments.count == 2, let messages = templates(s, arguments[1]) else {
                faults.append("\(place(start)): a log call of another form")
                continue
            }
            for pieces in messages {
                let expressions = values(pieces)
                check(expressions, place(start))
                let hasText = pieces.contains { if case .text(let text) = $0 { !text.isEmpty } else { false } }
                guard !hasText, expressions.count == 1, expressions[0].allSatisfy({ $0.isLetter || $0.isNumber || "_.?!".contains($0) }) else { continue }
                if let entry = listed.firstIndex(where: { $0.file == name && $0.expression == expressions[0] }) {
                    met.insert(entry)
                } else {
                    faults.append("\(place(start)): \(expressions[0]) is logged whole: list it with the functions that build it")
                }
            }
        }
        for reason in reasons(s) {
            let text = String(s[reason])
            if !reason.isEmpty, s[reason.lowerBound] == "\"", literalEnd(s, reason.lowerBound) == reason.upperBound {
                for pieces in templates(s, reason) ?? [] { check(values(pieces), place(reason.lowerBound)) }
            } else if reviewedReasons.contains("\(name): \(text)") {
                continue
            } else if !text.isEmpty, text.allSatisfy({ $0.isLetter || $0.isNumber || "_.".contains($0) }) {
                check([text], place(reason.lowerBound))
            } else {
                faults.append("\(place(reason.lowerBound)): a reason of another form: \(text)")
            }
        }
    }
    for (index, entry) in listed.enumerated() {
        if !met.contains(index) { faults.append("\(entry.file): \(entry.expression): no such call") }
        for function in entry.builtBy {
            let made = sources.flatMap { literals(ofFunction: function, $0.text) }
            if made.isEmpty { faults.append("\(entry.file): \(entry.expression): no function \(function)") }
            for pieces in made { check(values(pieces), "\(entry.file): \(function)") }
        }
    }
    return faults
}

/// The string literals in the bodies of the functions of this name.
private func literals(ofFunction name: String, _ s: [Character]) -> [[Piece]] {
    var found: [[Piece]] = []
    for start in s.indices where s[start] == "f" && s[start...].starts(with: "func \(name)") {
        var i = start + 5 + name.count
        while s[i] != "(", s[i] != "\n" { i += 1 }   // past a generic clause
        guard s[i] == "(", !s[start + 5 + name.count].isLetter, !s[start + 5 + name.count].isNumber, s[start + 5 + name.count] != "_" else { continue }
        i = groupEnd(s, i)
        while s[i] != "{" { i += 1 }
        var depth = 0
        repeat {
            i = codeStart(s, i)
            if s[i] == "\"" {
                let end = literalEnd(s, i)
                found += templates(s, i ..< end) ?? []
                i = end
                continue
            }
            if s[i] == "{" { depth += 1 } else if s[i] == "}" { depth -= 1 }
            i += 1
        } while depth > 0
    }
    return found
}

/// The index just past the literal whose `"` is at `start`, its interpolations and their literals included.
private func literalEnd(_ s: [Character], _ start: Int) -> Int {
    var i = start + 1
    while s[i] != "\"" {
        if s[i] == "\\", s[i + 1] == "(" { i = groupEnd(s, i + 1) } else { i += s[i] == "\\" ? 2 : 1 }
    }
    return i + 1
}

/// The code from the `{` at `open` to the `}` that closes it, or the whole text: without comments and white space, each
/// string literal as `""`; and where those literals are, the ones inside an interpolation left to the literal around them.
private func codeAndLiterals(_ s: [Character], from open: Int?) -> (code: String, literals: [Range<Int>]) {
    var code = "", literals: [Range<Int>] = [], depth = 0, i = open ?? 0
    while i < s.count {
        if s[i] == "/", i + 1 < s.count, s[i + 1] == "/" {
            while i < s.count, s[i] != "\n" { i += 1 }
            continue
        }
        if s[i] == "\"" {
            let end = literalEnd(s, i)
            literals.append(i ..< end)
            code += "\"\""
            i = end
            continue
        }
        if !s[i].isWhitespace { code.append(s[i]) }
        if s[i] == "{" { depth += 1 } else if s[i] == "}" { depth -= 1 }
        i += 1
        if open != nil, depth == 0 { break }
    }
    return (code, literals)
}

/// The places in `code` (as `codeAndLiterals` gives it) that use one of `names` in none of the `allowed` forms.
private func uses(of names: [String], in code: String, allowed: [String]) -> [String] {
    var rest = Substring(code), found: [String] = []
    while !rest.isEmpty {
        if let form = allowed.first(where: { rest.hasPrefix($0) }) {
            rest = rest.dropFirst(form.count)
        } else {
            if names.contains(where: { rest.hasPrefix($0) }) { found.append(String(rest.prefix(60))) }
            rest = rest.dropFirst()
        }
    }
    return found
}

/// The index just past the `)` that closes the `(` at `start`, literals skipped.
private func groupEnd(_ s: [Character], _ start: Int) -> Int {
    var depth = 0, i = start
    repeat {
        if s[i] == "\"" { i = literalEnd(s, i); continue }
        if s[i] == "(" { depth += 1 } else if s[i] == ")" { depth -= 1 }
        i += 1
    } while depth > 0
    return i
}

/// `range` cut at each `separator` outside literals and parentheses, each part without surrounding space.
private func split(_ s: [Character], _ range: Range<Int>, at separator: String) -> [Range<Int>] {
    var parts: [Range<Int>] = [], start = range.lowerBound, i = range.lowerBound
    func trimmed(_ part: Range<Int>) -> Range<Int> {
        var (low, high) = (part.lowerBound, part.upperBound)
        while low < high, s[low].isWhitespace { low += 1 }
        while high > low, s[high - 1].isWhitespace { high -= 1 }
        return low ..< high
    }
    while i < range.upperBound {
        if s[i] == "\"" { i = literalEnd(s, i); continue }
        if s[i] == "(" { i = groupEnd(s, i); continue }
        if s[i...].starts(with: separator) {
            parts.append(trimmed(start ..< i))
            i += separator.count
            start = i
            continue
        }
        i += 1
    }
    return parts + [trimmed(start ..< range.upperBound)]
}

/// The messages that `range` can be: literals joined by `+`, or `c ? a : b` of such; nil for anything else.
private func templates(_ s: [Character], _ range: Range<Int>) -> [[Piece]]? {
    let choice = split(s, range, at: " ? ")
    if choice.count == 2 {
        let branches = split(s, choice[1], at: " : ")
        guard branches.count == 2, let a = templates(s, branches[0]), let b = templates(s, branches[1]) else { return nil }
        return a + b
    }
    var pieces: [Piece] = []
    for part in split(s, range, at: "+") {
        guard !part.isEmpty, s[part.lowerBound] == "\"", literalEnd(s, part.lowerBound) == part.upperBound else { return nil }
        var text = "", i = part.lowerBound + 1
        while i < part.upperBound - 1 {
            if s[i] == "\\", s[i + 1] == "(" {
                let end = groupEnd(s, i + 1)
                pieces += [.text(text), .value(String(s[i + 2 ..< end - 1]))]
                text = ""
                i = end
            } else {
                if s[i] == "\\" { i += 1 }  // `\"` and `\\`; the app's messages use no other escape
                text.append(s[i])
                i += 1
            }
        }
        pieces.append(.text(text))
    }
    return [pieces]
}
