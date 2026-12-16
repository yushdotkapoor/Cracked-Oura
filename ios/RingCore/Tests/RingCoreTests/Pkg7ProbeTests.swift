// PKG-7 prototype (scratch only): one probe per reboot-loss class, on a ring whose counter follows the phone clock.
// Prints one PROBE line per probe and order. z6 (F12): every session asserts no violation (the predicate held while the ring
// holds a record no batch sealed), and each probe asserts the outcome the design names for it.
import XCTest
@testable import RingCore

final class Pkg7ProbeTests: XCTestCase {
    private let hour: UInt64 = 3_600_000

    private func world(_ order: SimRing.Order, per: Int, uptime: UInt64, logs: @escaping @Sendable (Int) -> Bool = { _ in true }) -> DrainWorld {
        let w = DrainWorld()
        w.ring.realTime = true
        w.ring.bootAtMs = w.now - uptime
        w.ring.order = order
        w.ring.perFetch = per
        w.ring.logsClock = logs
        Pkg7Model.seed(w)
        return w
    }

    struct Seen { let pred: Bool; let unsealed: Int; let restartSeen: Bool; var lines: [String] = [] }

    /// One session; then what CR4 would see: the end, the predicate, and the records the ring holds unsealed.
    @discardableResult
    private func report(_ name: String, _ w: DrainWorld, _ k: Int, file: StaticString = #filePath, line: UInt = #line) -> Seen {
        let start = w.phone.nowMs(), startMono = w.phone.monotonic()
        let outcome = w.session()
        w.upload()
        let sealed = Set(w.sealedRecords().map { SimRing.uid(ofBody: $0.body) })
        let r = w.ringState
        let unsealed = w.ring.store.filter { !sealed.contains($0.uid) }
        let pred = outcome == .ok && w.lastEnd == .caughtUp && Pkg7Model.cr4(r, start, startMono)
        let lines = w.log.lines.filter { $0.contains("restart") || $0.contains("rebase") || $0.contains("marker lost") }
        if ProcessInfo.processInfo.environment["PKG7_PROBE_LOG"] == "1" {
            if let e = r.clockEpoch { print("  REF \(name) s\(k): counter at the reference \(Int64(e.atMs) - e.offsetMs - e.epochMs) ms, epoch \(e.epochMs), counter now \(w.ring.counterNow()) ms, session start \(start)") }
            for l in w.log.lines where l.contains("restart") || l.contains("rebase") || l.contains("clock") || l.contains("final") {
                print("  LOG \(name) s\(k): \(l)")
            }
        }
        print("PROBE \(name) order \(w.ring.order) s\(k): \(outcome) \(w.lastEnd.map { "\($0)" } ?? "-") ocm \(r.ownClockMissed) predicate \(pred) unsealed \(unsealed.count) of \(w.ring.store.count) (below cursor \(unsealed.filter { $0.ringMs < r.cursorMs }.count)) restart/rebase lines \(lines.count)")
        XCTAssertFalse(pred && !unsealed.isEmpty, "VIOL: \(name) order \(w.ring.order) s\(k)", file: file, line: line)
        let all = w.log.lines
        w.log.clear()
        return Seen(pred: pred, unsealed: unsealed.count, restartSeen: r.restartSeenMs != nil, lines: all)
    }

    /// Records written over `hours`, `each` per hour (the phone clock passes; the counter follows it).
    private func live(_ w: DrainWorld, hours: Int, each: Int) {
        for _ in 0 ..< hours {
            w.pass(hour)
            w.ring.add(each)
        }
    }

    /// CARRY 2 / drain-4: the new counter passes the old cursor before the next session.
    func testCrossover() {
        for order in [SimRing.Order.filter, .sorted, .storageOrder] {
            let w = world(order, per: 4096, uptime: 2 * hour)
            w.ring.add(100)
            XCTAssertTrue(report("crossover", w, 1).pred)
            live(w, hours: 1, each: 20)            // the old boot, above the cursor
            w.ring.reboot()
            live(w, hours: 5, each: 20)            // the new boot: 0 to 5 h, the old cursor near 2 h
            for k in 2 ... 3 {
                let seen = report("crossover", w, k)
                XCTAssertFalse(seen.pred); XCTAssertTrue(seen.restartSeen)
            }
        }
    }

    /// CARRY 1 and F4: a restart found by the missing own 0x42; then the new boot writes below the cursor until it passes it.
    func testStrandedBelowTheCursor() {
        for (order, per) in [(SimRing.Order.filter, 128), (.sorted, 128), (.filter, 4096), (.sorted, 4096)] {
            let w = world(order, per: per, uptime: 10 * hour)
            w.ring.add(1000)
            XCTAssertTrue(report("stranded per \(per)", w, 1).pred)
            w.ring.reboot()
            live(w, hours: 1, each: 30)
            var k = 2
            XCTAssertFalse(report("stranded per \(per)", w, k).pred)
            for _ in 0 ..< 5 {                      // sessions 3 hours apart until the new counter passes about 10 h, and one more
                live(w, hours: 3, each: 30)
                k += 1
                let seen = report("stranded per \(per)", w, k)
                XCTAssertFalse(seen.pred)
                // T2: proven by s5 (filter per 128: the new boot's own 0x42 lies below the cursor until the crossover).
                if k >= 5 { XCTAssertTrue(seen.restartSeen, "s\(k)") }
            }
        }
    }

    /// F3 / drain-1: storage order with an old boot larger than one fetch.
    func testStorageLoop() {
        let w = world(.storageOrder, per: 128, uptime: 10 * hour)
        w.ring.add(1000)
        XCTAssertTrue(report("storage loop", w, 1).pred)
        w.ring.reboot()
        live(w, hours: 1, each: 30)
        for k in 2 ... 6 {
            XCTAssertFalse(report("storage loop", w, k).pred)
            live(w, hours: 3, each: 30)
        }
    }

    /// A ring that never logs the clock command: CARRY 2's crossover with no own 0x42 to see it.
    func testClockless() {
        for order in [SimRing.Order.filter, .sorted, .storageOrder] {
            let w = world(order, per: 4096, uptime: 2 * hour, logs: { _ in false })
            w.ring.add(100)
            for k in 1 ... 3 {                      // no own 0x42: the predicate never holds
                if k == 2 { w.ring.reboot(); live(w, hours: 5, each: 20) }
                if k == 3 { w.pass(7 * hour) }
                XCTAssertFalse(report("clockless", w, k).pred)
            }
        }
    }
    /// (e): a reboot after a long uptime; the old boot's top lies 48 h up, the buffer holds 1200 records, so the new boot's
    /// first records are overwritten (at about 40 h) before its counter passes the old top. Counts the records ever written
    /// that never reached the server: still on the ring, or overwritten unread.
    func testOverwriteBeforeTheCrossover() {
        for order in [SimRing.Order.sorted, .filter] {
            let w = world(order, per: 4096, uptime: 48 * hour)
            w.ring.capacity = 1200
            w.ring.add(1000)
            var written = Set(w.ring.store.map { $0.uid })
            report("overwrite", w, 1)
            w.ring.reboot()
            func liveTracked(_ hours: Int) {
                for _ in 0 ..< hours {
                    w.pass(hour)
                    w.ring.add(30)
                    written.formUnion(w.ring.store.map { $0.uid })
                }
            }
            liveTracked(1)
            report("overwrite", w, 2)
            for k in 3 ... 20 {                     // sessions 3 hours apart, to 52 h: the crossover is near 48 h
                liveTracked(3)
                report("overwrite", w, k)
            }
            let sealed = Set(w.sealedRecords().map { SimRing.uid(ofBody: $0.body) })
            let onRing = Set(w.ring.store.map { $0.uid })
            let gone = written.subtracting(onRing).subtracting(sealed).count
            let left = onRing.subtracting(sealed).count
            let lines = w.log.lines.count
            print("PROBE overwrite order \(order) total: written \(written.count) overwritten unread \(gone) on the ring unsealed \(left) (log lines \(lines))")
            XCTAssertEqual(gone, 0, "T11: overwritten unread, order \(order)")
            XCTAssertEqual(left, 0, "T11: unsealed at the end, order \(order)")
        }
    }
    /// R2's old top when the restart is proven by a re-read from 0 that an earlier session started (per 8: 1600 records a
    /// session): the old top is the re-read's, not the cursor this session started from. Reports, at the end, the records
    /// the ring holds unsealed.
    func testRestartProvenInAReReadSpanningSessions() {
        let w = world(.sorted, per: 8, uptime: 10 * hour)
        w.ring.add(1000)
        XCTAssertTrue(report("spanning", w, 1).pred)
        w.ring.reboot()
        live(w, hours: 2, each: 1000)
        var last = Seen(pred: false, unsealed: -1, restartSeen: false)
        for k in 2 ... 14 {                         // sessions 3 hours apart: the new counter passes 10 h near session 5
            last = report("spanning", w, k)
            XCTAssertFalse(last.pred)
            live(w, hours: 3, each: 30)
        }
        XCTAssertEqual(last.unsealed, 0, "the spanning re-read ends with nothing unsealed")
    }

    /// A restart whose epoch jump the phone's clock hides: the counter is ahead of the reference afterwards (as when the
    /// phone's clock moved back further than the old boot's uptime). The new boot's first records lie below the cursor.
    func testCounterAheadAfterARestart() {
        for order in [SimRing.Order.filter, .sorted] {
            let w = world(order, per: 4096, uptime: 10 * hour)
            w.ring.add(1000)
            XCTAssertTrue(report("ahead", w, 1).pred)
            let epochBefore = w.ringState.clockEpoch
            w.ring.reboot()
            live(w, hours: 2, each: 30)            // the new boot, 0 to 2 h: below the old top
            w.ring.bootAtMs -= 12 * hour           // the counter now reads 12 h more: past the old top
            live(w, hours: 1, each: 30)
            for k in 2 ... 3 { XCTAssertFalse(report("ahead", w, k).pred) }
            // T5: the backward epoch (beyond 10 min) leaves the reference where it was.
            XCTAssertEqual(w.ringState.clockEpoch?.epochMs, epochBefore?.epochMs)
            XCTAssertEqual(w.ringState.clockEpoch?.atMs, epochBefore?.atMs)
        }
    }

    /// Two restarts, the second boot shorter than the first: boot X runs 30 h, Y 7 h, then Z runs past X's top (30 h).
    /// Sessions 3 hours apart. Reports, per session, what the ring holds unsealed; X's top is the cursor after any re-read.
    func testTwoRestartsTheSecondBootShorter() {
        for order in [SimRing.Order.sorted, .filter] {
            let w = world(order, per: 4096, uptime: 30 * hour)
            w.ring.add(1000)
            XCTAssertTrue(report("two restarts", w, 1).pred)
            w.ring.reboot()                         // Y
            live(w, hours: 1, each: 30)
            report("two restarts", w, 2)
            live(w, hours: 3, each: 30)
            report("two restarts", w, 3)
            live(w, hours: 3, each: 30)
            report("two restarts", w, 4)
            w.ring.reboot()                         // Z, after Y ran about 7 h
            live(w, hours: 1, each: 30)
            var k = 5
            report("two restarts", w, k)
            for _ in 0 ..< 13 {                     // to about 40 h of Z: past X's top near 30 h
                live(w, hours: 3, each: 30)
                k += 1
                let seen = report("two restarts", w, k)
                XCTAssertFalse(seen.pred)
                // T12 (sorted): X's top stays the old top after Y's restart, so nothing is left unsealed from s16.
                if order == .sorted, k >= 16 { XCTAssertEqual(seen.unsealed, 0, "T12 s\(k)") }
            }
        }
    }

    /// Passes the phone's clock until the ring's counter reads at least `counter`.
    private func passTo(_ w: DrainWorld, counter: UInt64) {
        while w.ring.counterNow() < counter { w.pass(max(1, (counter - w.ring.counterNow()) * 1_000_000 / 1_000_300)) }
    }

    /// T19 (mutant M11): the old top covers the old boot's last record. A ring 200 ppm fast (A1) runs 3 days past the
    /// reference, so the measured jump falls about 58 s short of the old boot's counter at its end; the tolerance (5 s +
    /// span/5000) covers it. Then, after 7 quiet hours, a sync re-reads from 0 ("nothing for 6 hours") with its own 0x42
    /// 40 s below the old boot's last record, a second follows 10 s later, and records are written every 5 s up past the
    /// old top. A crossover declared at the first (the old top without its tolerance) re-reads from 0 at the second,
    /// below the old top, and strands the records written after it for good (sorted: the cursor is the old top).
    func testTheOldTopCoversTheDriftOfALongGap() {
        for order in [SimRing.Order.filter, .sorted] {
            let w = world(order, per: 4096, uptime: 10 * hour)
            w.ring.driftPpm = 200
            w.ring.add(100)
            XCTAssertTrue(report("old top", w, 1).pred)
            live(w, hours: 72, each: 2)             // 3 days with no sync, the last record at the old boot's end
            w.ring.add(1)
            let lastOld = w.ring.store.last!.ringMs
            w.ring.reboot()
            live(w, hours: 1, each: 2)              // the new boot, 1 h: below the reference's 10 h, so the counter went back
            var k = 1
            var note: RestartNote?
            while note == nil, k < 12 {             // until a session proves the restart (filter: by a re-read from 0)
                k += 1
                report("old top", w, k)
                note = w.ringState.restart
                live(w, hours: 3, each: 2)
            }
            guard let note else { XCTFail("T19 \(order): no restart noted by s\(k)"); continue }
            XCTAssertTrue(note.counterBack, "T19 \(order)")
            XCTAssertGreaterThanOrEqual(note.oldTopMs, lastOld, "T19 \(order): the old top lies below the old boot's last record")
            // Sessions 3 hours apart up to 7-10 hours before the old top; then none for over 6 hours.
            while w.ring.counterNow() + 3 * hour + 7 * hour < lastOld {
                live(w, hours: 3, each: 2)
                k += 1
                report("old top", w, k)
            }
            live(w, hours: 6, each: 2)
            passTo(w, counter: lastOld - 40_000)
            k += 1; report("old top", w, k)
            passTo(w, counter: lastOld - 30_000)
            k += 1; report("old top", w, k)
            for _ in 0 ..< 18 { w.pass(5_000); w.ring.add(1) }
            var last = Seen(pred: false, unsealed: -1, restartSeen: false)
            for _ in 0 ..< 3 {
                live(w, hours: 3, each: 2)
                k += 1
                last = report("old top", w, k)
            }
            XCTAssertEqual(last.unsealed, 0, "T19 \(order): records left unsealed after the crossover")
            XCTAssertEqual(w.ringState.restart?.crossoverDone, true, "T19 \(order)")
        }
    }

    /// T20 (mutant M14): a crossover in a session that rebased. Its re-read from 0 began after this session's own 0x42, so
    /// after the crossover: E2 adds no second re-read. Here the marker is lost (three empty answers) in the session whose
    /// own 0x42 first passes the old top; the session reads everything, and the next session reads on from the top.
    func testACrossoverInASessionThatRebasedNeedsNoSecondReRead() {
        for order in [SimRing.Order.filter, .sorted, .storageOrder] {
            let w = world(order, per: 4096, uptime: 10 * hour)
            w.ring.add(100)
            XCTAssertTrue(report("rebased crossover", w, 1).pred)
            live(w, hours: 2, each: 20)
            let lastOld = w.ring.store.last!.ringMs
            w.ring.reboot()
            live(w, hours: 1, each: 20)             // below the reference's 10 h: the counter went back
            var k = 1
            var note: RestartNote?
            while note == nil, k < 12 {
                k += 1
                report("rebased crossover", w, k)
                note = w.ringState.restart
                live(w, hours: 2, each: 20)
            }
            guard let note else { XCTFail("T20 \(order): no restart noted by s\(k)"); continue }
            XCTAssertTrue(note.counterBack, "T20 \(order)")
            XCTAssertFalse(note.crossoverDone, "T20 \(order)")
            while w.ring.counterNow() + 2 * hour < note.oldTopMs {
                live(w, hours: 2, each: 20)
                k += 1
                report("rebased crossover", w, k)
                XCTAssertEqual(w.ringState.restart?.crossoverDone, false, "T20 \(order) s\(k): the crossover came early")
            }
            passTo(w, counter: max(note.oldTopMs, lastOld) + hour)
            w.ring.add(20)
            let first = w.ring.fetchStarts.count
            w.ring.fetchMode = { i, _ in i - first <= 3 ? .result(0x00) : .normal }   // the session's first three: the marker lost
            k += 1
            let log = report("rebased crossover", w, k).lines
            w.ring.fetchMode = { _, _ in .normal }
            print("PROBE rebased crossover order \(order) s\(k): replaying \(w.ringState.replaying) restart \(String(describing: w.ringState.restart)) lines \(log.filter { $0.contains("rebase") || $0.contains("restart") })")
            XCTAssertEqual(log.filter { $0.contains("rebase: marker lost") }.count, 1, "T20 \(order): one rebase")
            XCTAssertEqual(w.ringState.restart?.crossoverDone, true, "T20 \(order): the crossover in the rebased session")
            XCTAssertEqual(log.filter { $0.contains("passed the old top") }.count, 0, "T20 \(order): a second re-read")
            XCTAssertFalse(w.ringState.replaying, "T20 \(order): still replaying")
            live(w, hours: 2, each: 20)
            k += 1
            let next = report("rebased crossover", w, k)
            XCTAssertEqual(next.unsealed, 0, "T20 \(order): records left unsealed")
            XCTAssertEqual(next.lines.filter { $0.contains("rebase") }.count, 0, "T20 \(order): a re-read in the next session")
        }
    }
}
