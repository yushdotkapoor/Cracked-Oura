// Audit PKG-5 (drain-2, gap-g4-3): the sync log's per-fetch, FINAL and clock lines, which answer device rows
// M 6 to 10 and M 24 (docs/dev/ring-device-tests.md).

import Foundation
import XCTest
@testable import RingCore

final class DrainLogTests: XCTestCase {
    private let hour: UInt64 = 3_600_000

    /// The fields of one `fetch:` line, in order; nil when the line has another form.
    private static let fetchLine = try! NSRegularExpression(pattern:
        #"^drain: fetch: back (none|again|0|100|1000), result (none|[0-9a-f]{2}), n (none|\d+), left (none|\d+), envelopes (\d+), "#
        + #"records (\d+), new (\d+), far ahead (\d+), below start (\d+), descents (\d+), (\d+) bytes, (\d+) ms$"#)

    private struct Fetch {
        let back, result: String
        let records, new, below, descents, bytes: Int
    }

    private static func fetches(_ lines: [String]) -> [Fetch] {
        lines.filter { $0.hasPrefix("drain: fetch: back ") }.map { line in
            guard let m = fetchLine.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else {
                XCTFail("a fetch line of another form: \(line)")
                return Fetch(back: "", result: "", records: -1, new: -1, below: -1, descents: -1, bytes: -1)
            }
            func field(_ i: Int) -> String { String(line[Range(m.range(at: i), in: line)!]) }
            return Fetch(back: field(1), result: field(2), records: Int(field(6))!, new: Int(field(7))!,
                         below: Int(field(9))!, descents: Int(field(10))!, bytes: Int(field(11))!)
        }
    }

    /// One `fetch:` line per fetch sent. After a reboot that kept the buffer, the first fetch from the old marker
    /// shows descents and records below its start on a ring that delivers in storage order, and neither on one
    /// that filters by ring_ms, which never delivers a record below the start [M 8].
    func testOneFetchLinePerFetchAndTheOrderAfterAReboot() {
        for order in [SimRing.Order.storageOrder, .filter] {
            let label = "\(order)"
            let w = DrainWorld()
            w.ring.order = order
            w.ring.add(10)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            let first = Self.fetches(w.log.lines)
            XCTAssertEqual(first.first?.back, "none", label)
            XCTAssertEqual(first.first?.result, "00", label)
            XCTAssertEqual(first.first?.records, 11, label)   // ten and the own 0x42
            XCTAssertEqual(first.first?.new, 11, label)
            XCTAssertGreaterThan(first.first?.bytes ?? 0, 0, label)
            XCTAssertEqual(w.log.count(containing: "drain: clock record known: the ring logs the clock command"), 1, label)
            let afterFirst = w.log.lines.count

            w.pass(3 * hour)
            w.ring.reboot()
            w.ring.add(5)
            XCTAssertEqual(w.session(), .ok, label)
            w.upload()
            let lines = w.log.lines
            XCTAssertEqual(Self.fetches(lines).count, w.ring.fetchStarts.count, label)
            XCTAssertEqual(lines.filter { $0.hasPrefix("drain: fetch: back ") }.count, w.ring.fetchStarts.count, label)
            XCTAssertEqual(w.log.count(containing: "drain: final: "), 2, label)
            XCTAssertEqual(w.log.count(containing: "clock record known"), 1, "\(label): only when first set")
            let second = Self.fetches(Array(lines[afterFirst...]))
            XCTAssertEqual(second.first?.back, "0", label)
            let finals = lines[afterFirst...].filter { $0.hasPrefix("drain: final: ") }
            switch order {
            case .storageOrder:
                // The first fetch from the old marker: the marker, then the new boot below it.
                XCTAssertEqual(second.first?.new, 6, label)
                XCTAssertEqual(second.first?.descents, 1, label)
                XCTAssertEqual(second.first?.below, 6, label)
                XCTAssertEqual(finals, ["drain: final: replay no, replaying off, confirmation none, anchor sent"], label)
            case .filter:
                // The fetch from the old marker gets the marker alone; the re-read from 0 shows the restart as a
                // descent (the whole buffer in storage order), and no fetch ever gets a record below its start.
                XCTAssertEqual(second.map(\.back), ["0", "none", "0"], label)
                XCTAssertEqual(second.map(\.new), [0, 17, 0], label)
                XCTAssertEqual(second.map(\.descents), [0, 1, 1], label)
                XCTAssertEqual((first + second).map(\.below), [0, 0, 0, 0, 0], label)
                XCTAssertEqual(w.log.count(containing: "rebase: own clock record missing"), 1, label)
                // The re-read from 0 is a replay: the line says so, and why no anchor was sent (gap-g4-3).
                XCTAssertEqual(finals, ["drain: final: replay yes, replaying cleared, confirmation none, anchor none (a replay)"],
                               label)
            case .sorted:
                XCTFail("not run")
            }
        }
    }

    /// gap-g4-3: the confirmation fetch answered ff with nothing leaves its own `fetch:` line (back "again") and
    /// its outcome on the FINAL line: since WP-D2 (drain-8) a rollback, with no anchor.
    func testTheFFEmptyConfirmationLeavesALine() {
        let w = DrainWorld()
        let ring = w.ring
        ring.logsClock = { _ in false }
        ring.add(6, step: 1_200_000)
        ring.fetchMode = { n, _ in n == 1 ? .normal : n == 5 ? .result(0xff) : .ff }
        XCTAssertEqual(w.session(), .ok)
        let fetches = Self.fetches(w.log.lines)
        XCTAssertEqual(fetches.map(\.back), ["none", "0", "100", "1000", "again"])
        XCTAssertEqual(fetches.map(\.result), ["00", "ff", "ff", "ff", "ff"])
        XCTAssertEqual(fetches.map(\.records), [6, 0, 0, 0, 0])
        XCTAssertEqual(w.log.lines.filter { $0.hasPrefix("drain: final: ") },
                       ["drain: final: replay no, replaying kept, confirmation rolled back, anchor none (the last fetch gives none)"])
        XCTAssertEqual(w.log.count(containing: "clock record known"), 0)
    }

    /// A fetch that ends without a summary still leaves its line, with no result.
    func testAFetchWithNoSummaryLeavesALine() {
        let w = DrainWorld()
        w.ring.add(3)
        w.ring.fetchMode = { _, _ in .silence }
        XCTAssertEqual(w.session(), .error(reason: "fetch timed out"))
        let fetches = Self.fetches(w.log.lines)
        XCTAssertEqual(fetches.count, 1)
        XCTAssertEqual(fetches.first?.result, "none")
        XCTAssertEqual(w.log.count(containing: "drain: final: "), 0)
    }
}
