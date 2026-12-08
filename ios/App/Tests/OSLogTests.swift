// The log's scrubbing (design v3 G2 "Logging").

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
    }

    func testLineBreaksAndLength() {
        XCTAssertEqual(LogScrubber.scrub("a\nb\r\nc"), "a b  c")
        let long = String(repeating: "x", count: 5000)
        let out = LogScrubber.scrub(long)
        XCTAssertEqual(out.count, LogScrubber.maxLength + 3)
        XCTAssertTrue(out.hasSuffix("..."))
    }

    func testCategories() {
        XCTAssertEqual(LogScrubber.category("ble"), "ble")
        XCTAssertEqual(LogScrubber.category("drain"), "drain")
        XCTAssertEqual(LogScrubber.category("upload"), "upload")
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

final class RecordingSink: LogSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [(category: String, message: String)] = []
    var lines: [(category: String, message: String)] { lock.withLock { _lines } }
    func write(category: String, message: String) { lock.withLock { _lines.append((category, message)) } }
}
