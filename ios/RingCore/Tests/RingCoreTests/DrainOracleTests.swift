// The engine against the design check's Python model of the drain table (drain14.py with the switches of
// amendment 14 on; the drivers of g12.py). The expected numbers are that model's output at the sizes used
// here (500 records on the ring at the start, 128 records per fetch, sessions 3 h apart, every batch
// uploaded after each session), produced by re-running the model with these parameters:
//
//   records between sessions 30: every pattern 0 rebases; sealed = written (7940, 7820, 7701, 7700, 7916, 7724);
//   records between sessions 1:  every pattern 0 rebases; sealed = written (980, 860, 741, 740, 956, 764);
//   records between sessions 0:  rebases 0, 120, 1, 1, 24, 24; sealed 740, 67880, 1002, 1000, 15416, 12824;
//   never uploaded: 0 in every case.
//
// At the check's own sizes (20,000 records, 4,096 per fetch, 300 records between sessions) the model gives
// the same rebase counts; with 300 between and 500 at the start the Swift engine was also run and matched
// (sealed 72740, 72620, 72501, 72500, 72716, 72524), but takes 20 s in a debug build, so it is not kept.

import XCTest
@testable import RingCore

final class DrainOracleTests: XCTestCase {
    private let hour: UInt64 = 3_600_000

    private struct Run: Equatable {
        var rebases = 0
        var sealed = 0
        var written = 0
        var neverUploaded = 0
    }

    private static let patterns: [(String, @Sendable (Int) -> Bool)] = [
        ("every", { _ in true }), ("every other", { $0 % 2 == 1 }), ("first only", { $0 == 1 }),
        ("never", { _ in false }), ("9 of 10", { $0 % 10 != 0 }), ("1 of 10", { $0 % 10 == 1 }),
    ]

    /// One session; returns the records it sealed, its rebases and whether its final batch had an anchor.
    private func sessionTally(_ w: DrainWorld) -> (sealed: Int, rebases: Int, anchor: Bool) {
        let sealedBefore = w.sealOrder.count, logBefore = w.log.lines.count
        XCTAssertEqual(w.session(), .ok)
        let batches = w.batches(since: sealedBefore)
        let result = (batches.flatMap(\.records).count, w.rebases(in: Array(w.log.lines[logBefore...])),
                      batches.last?.anchor != nil)
        w.upload()
        w.assertOutboxConsistent()
        return result
    }

    private func run(between: Int, logs: @escaping @Sendable (Int) -> Bool, sessions: Int = 240) -> Run {
        let w = DrainWorld()
        w.ring.perFetch = 128
        w.ring.logsClock = logs
        w.ring.add(500)
        var run = Run()
        for _ in 0 ..< sessions {
            let start = w.now
            w.ring.add(between)
            let t = sessionTally(w)
            run.sealed += t.sealed
            run.rebases += t.rebases
            w.pass(start + 3 * hour - w.now)
        }
        run.written = w.ring.store.count
        run.neverUploaded = w.neverUploaded.count
        return run
    }

    /// Amendment 15 G-1's test line: a worn ring (at least one record between sessions) that logs the clock
    /// command every other time rebases at most once over 240 sessions; the model gives 0 for every pattern.
    func testAWornRingRebasesAsTheModelSays() {
        for (between, sealed) in [(30, [7940, 7820, 7701, 7700, 7916, 7724]), (1, [980, 860, 741, 740, 956, 764])] {
            for (i, (name, logs)) in Self.patterns.enumerated() {
                XCTAssertEqual(run(between: between, logs: logs),
                               Run(rebases: 0, sealed: sealed[i], written: sealed[i], neverUploaded: 0), "\(between) \(name)")
            }
        }
    }

    func testAnUnwornRingRebasesAsTheModelSays() {
        let expected = [(0, 740, 740), (120, 67880, 620), (1, 1002, 501), (1, 1000, 500), (24, 15416, 716), (24, 12824, 524)]
        for (i, (name, logs)) in Self.patterns.enumerated() {
            let e = expected[i]
            XCTAssertEqual(run(between: 0, logs: logs), Run(rebases: e.0, sealed: e.1, written: e.2, neverUploaded: 0), name)
        }
    }

    /// The model's reboot cases (g12.py): sessions with 30 records between them, a counter restart with the
    /// buffer kept, then 12 sessions. The model's output at these sizes:
    ///   every:                    first rebase 1; sealed [624, 0...]; new-boot records on the server 0 of 372
    ///   never:                    first rebase 2; sealed [0, 620, 0...]; 0 of 360
    ///   once (6 sessions before): first rebase 2; sealed [0, 681, 0...]; 0 of 360
    ///   every other, last a miss: first rebase 2; sealed [0, 561, 0...]; 0 of 366
    ///   every other, last a hit:  first rebase 2; sealed [0, 592, 0...]; 0 of 366
    /// and the flags before and at the end as asserted. No new-boot record arrives: the ring returns the old
    /// boot's records first and the cursor passes the new ones (the known limit [M 8]).
    func testRebootsAsTheModelSays() {
        struct Case { let name: String; let logs: @Sendable (Int) -> Bool; let pre: Int; let before: String
                      let first: Int; let sealed: Int; let newBoot: Int; let end: String }
        let cases = [
            Case(name: "every", logs: { _ in true }, pre: 4, before: "1 0 0 0", first: 1, sealed: 624, newBoot: 372, end: "1 1 0 1"),
            Case(name: "never", logs: { _ in false }, pre: 4, before: "0 0 0 0", first: 2, sealed: 620, newBoot: 360, end: "0 0 0 1"),
            Case(name: "once", logs: { $0 == 1 }, pre: 6, before: "1 1 0 0", first: 2, sealed: 681, newBoot: 360, end: "1 1 0 1"),
            Case(name: "every other, last a miss", logs: { $0 % 2 == 1 }, pre: 2, before: "1 1 0 0", first: 2, sealed: 561,
                 newBoot: 366, end: "1 1 0 1"),
            Case(name: "every other, last a hit", logs: { $0 % 2 == 1 }, pre: 3, before: "1 1 0 0", first: 2, sealed: 592,
                 newBoot: 366, end: "1 1 0 1"),
        ]
        func flags(_ r: RingState) -> String {
            [r.clockRecordKnown, r.ownClockMissed, r.replaying, r.unreachableSuspected].map { $0 ? "1" : "0" }.joined(separator: " ")
        }
        for c in cases {
            let w = DrainWorld()
            w.ring.perFetch = 128
            w.ring.logsClock = c.logs
            w.ring.add(500)
            for _ in 0 ..< c.pre {
                let start = w.now
                w.ring.add(30)
                _ = sessionTally(w)
                w.pass(start + 3 * hour - w.now)
            }
            XCTAssertEqual(flags(w.ringState), c.before, c.name)
            w.ring.reboot()
            let lastOldUid = w.ring.store.last!.uid
            var first: Int?
            var sealed: [Int] = []
            for k in 1 ... 12 {
                let start = w.now
                w.ring.add(30)
                let t = sessionTally(w)
                sealed.append(t.sealed)
                if t.rebases > 0 && first == nil { first = k }
                w.pass(start + 3 * hour - w.now)
            }
            let newBoot = w.ring.store.filter { $0.uid > lastOldUid }
            XCTAssertEqual(first, c.first, c.name)
            XCTAssertEqual(sealed, (1 ... 12).map { $0 == c.first ? c.sealed : 0 }, c.name)
            XCTAssertEqual(newBoot.count, c.newBoot, c.name)
            XCTAssertEqual(newBoot.filter { w.serverUids[$0.uid] != nil }.count, 0, c.name)
            XCTAssertEqual(flags(w.ringState), c.end, c.name)
        }
    }

    /// Amendment 14 G-2 (H8): a ring that logs every other clock command, 125 records per session.
    func testEveryOtherClockCommandWith125RecordsPerSession() {
        let w = DrainWorld()
        w.ring.perFetch = 128
        w.ring.logsClock = { $0 % 2 == 1 }
        w.ring.add(500)
        var tallies: [String] = []
        var ends: [SessionEnd?] = []
        for _ in 0 ..< 6 {
            let start = w.now
            w.ring.add(125)
            let t = sessionTally(w)
            tallies.append("\(t.sealed) \(t.rebases) \(t.anchor ? "A" : "-")")
            ends.append(w.lastEnd)
            w.pass(start + 3 * hour - w.now)
        }
        // The even sessions' own 0x42 is not logged: with the ring known to log the clock, each ends with no anchor
        // (WP-D2 rulings R3, where session 2 sets `own_clock_missed`, and R3b').
        XCTAssertEqual(tallies, ["626 0 A", "125 0 -", "126 0 A", "125 0 -", "126 0 A", "125 0 -"])
        XCTAssertEqual(ends, [.caughtUp, .stoppedShort, .caughtUp, .stoppedShort, .caughtUp, .stoppedShort])
    }

    /// Amendment 14 G-2 (H8): a rebased session followed by an empty fetch does not re-deliver its records.
    func testARebasedSessionIsNotDeliveredAgain() {
        let w = DrainWorld()
        w.ring.perFetch = 128
        w.ring.logsClock = { _ in false }
        w.ring.add(500)
        _ = sessionTally(w)
        w.pass(7 * hour)
        let rebased = sessionTally(w)
        XCTAssertEqual(rebased.sealed, 500)
        XCTAssertEqual(rebased.rebases, 1)
        w.pass(3 * hour)
        w.ring.add(125)
        let evidence = w.ringState.lastNewDataMs
        let next = sessionTally(w)
        XCTAssertEqual(next.sealed, 125)
        XCTAssertTrue(next.anchor)
        XCTAssertGreaterThan(w.ringState.lastNewDataMs, evidence, "local evidence")
    }
}
