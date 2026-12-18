// PKG-7a landing condition 1 (the Project Agent's ruling of 2026-12-17): a monotonic reading holds for one process, so
// the epoch's, the clean frame's and R2's page reading stay in memory only. Each link a stored reading gave across
// launches is lost; each test shows the same shape linked (one process) and after `relaunchApp()` (iOS ended the app,
// the phone did not restart), and that after the relaunch CR4 refuses or the rule falls back to the safe side.
import XCTest
@testable import RingCore

final class Pkg7RelaunchTests: XCTestCase {
    private let hour: UInt64 = 3_600_000

    private func world(_ order: SimRing.Order = .sorted, uptime: UInt64 = 40 * 3_600_000) -> DrainWorld {
        let w = DrainWorld()
        w.ring.realTime = true
        w.ring.bootAtMs = w.now - uptime
        w.ring.order = order
        return w
    }

    private func live(_ w: DrainWorld, hours: Int, each: Int) {
        for _ in 0 ..< hours {
            w.pass(hour)
            w.ring.add(each)
        }
    }

    struct Seen { let pred: Bool; let unsealed: Int; let lines: [String] }

    /// One session and an upload; whether CR4's terms hold on what it left (as Pkg7AttackTests' `report`). Fails on a
    /// violation: CR4 holding while a record below the newest tail is not sealed.
    @discardableResult
    private func report(_ name: String, _ w: DrainWorld, file: StaticString = #filePath, line: UInt = #line) -> Seen {
        let start = w.phone.nowMs(), startMono = w.phone.monotonic()
        let outcome = w.session()
        w.upload()
        let sealed = Set(w.sealedRecords().map { SimRing.uid(ofBody: $0.body) })
        let tail = Set(w.ring.store.suffix(w.ring.tailPerFlush).map(\.uid))
        let unsealed = w.ring.store.filter { !sealed.contains($0.uid) && !tail.contains($0.uid) }.count
        let pred = outcome == .ok && w.lastEnd == .caughtUp && Pkg7Model.cr4(w.ringState, start, startMono)
        XCTAssertFalse(pred && unsealed > 0, "VIOL: \(name)", file: file, line: line)
        let lines = w.log.lines
        w.log.clear()
        return Seen(pred: pred, unsealed: unsealed, lines: lines)
    }

    // MARK: Link 1, epochStep: the stored epoch and this session's own 0x42

    /// Linked, a phone clock set 10 s forward is measured and taken out; after a relaunch nothing links the two, so the
    /// same step looks like a ring restart: `restart_seen_ms` is set and CR4 refuses (`restart`) until the owner's
    /// re-anchor. A relaunch with no step changes nothing. A step back after a relaunch freezes the reference
    /// (`frozen_since_ms`) and CR4 refuses.
    func testLink1EpochStepAfterARelaunch() {
        for (label, relaunch, step, restart, frozen) in [("linked +10 s", false, Int64(10_000), false, false),
                                                         ("relaunch, no step", true, 0, false, false),
                                                         ("relaunch +10 s", true, 10_000, true, false),
                                                         ("relaunch -60 s", true, -60_000, false, true)] {
            let w = world()
            Pkg7Model.seed(w)
            w.ring.add(100)
            report(label, w)
            live(w, hours: 3, each: 5)
            XCTAssertNotNil(w.ringState.clockEpoch?.mono, "\(label): kept in memory within the process")
            if relaunch {
                w.relaunchApp()
                XCTAssertNil(w.ringState.clockEpoch?.mono, "\(label): no reading after a relaunch")
            }
            w.phone.offsetMs = step
            var holds: [Bool] = []
            for _ in 2 ... 4 {
                holds.append(report(label, w).pred)
                live(w, hours: 3, each: 5)
            }
            XCTAssertEqual(w.ringState.restartSeenMs != nil, restart, label)
            XCTAssertEqual(w.ringState.frozenSinceMs != nil, frozen, label)
            XCTAssertEqual(holds, restart || frozen ? [false, false, false] : [true, true, true], label)
        }
    }

    // MARK: Link 5, CR4's check that the epoch is this session's

    /// CR4 compares the epoch's reading with the session's start. The same stored state judged after a relaunch has no
    /// epoch reading: refused (`syncAgain`), never held.
    func testLink5TheEpochOfAnEarlierLaunchIsRefused() {
        let w = world()
        Pkg7Model.seed(w)
        w.ring.add(100)
        report("link 5", w)
        live(w, hours: 3, each: 5)
        let start = w.phone.nowMs(), startMono = w.phone.monotonic()
        XCTAssertTrue(report("link 5", w).pred)
        XCTAssertTrue(Pkg7Model.cr4(w.ringState, start, startMono), "the same process: held")
        w.relaunchApp()
        XCTAssertFalse(Pkg7Model.cr4(w.ringState, start, startMono), "after a relaunch: refused")
        var r = w.ringState
        r.resetReadDone = "x"
        let at = MonoReading(ms: 0, process: UUID())
        XCTAssertEqual(DrainEngine.resetRefusal(ring: r, end: .caughtUp, sessionStartMs: start, sessionStartMono: startMono,
                                                read: .init(fromMs: 0, id: "x"), serial: "x",
                                                token: .init(id: "x", serial: "x", mono: at), nowMono: at), .syncAgain)
    }

    // MARK: Link 2, rule CLEAN at a first link: the clean frame and the first link's own 0x42

    /// A take-over's new entry adopts the server's clean time with this moment's reading. Linked, the first link takes
    /// it into its frame across a 2 h phone step and CR4 can hold; after a relaunch before the first link the clean time
    /// is dropped and CR4 refuses with `noCleanTime` until it is adopted again.
    func testLink2TheCleanFrameAfterARelaunch() {
        for relaunch in [false, true] {
            let w = world(uptime: 10 * hour)
            Pkg7Model.seed(w)
            let value = Pkg7Model.serverValue(w)
            w.ring.add(100)
            report("link 2", w)
            live(w, hours: 12, each: 20)
            Pkg7Model.takeOverNewPhone(w, serverValue: value, skewMs: 0)
            XCTAssertNotNil(w.ringState.cleanFrame?.mono)
            if relaunch {
                w.relaunchApp()
                XCTAssertNil(w.ringState.cleanFrame?.mono)
            }
            w.phone.offsetMs = -2 * Int64(hour)
            report("link 2", w)
            XCTAssertEqual(w.ringState.cleanBeforeMs == nil, relaunch, "relaunch \(relaunch)")
            live(w, hours: 3, each: 20)
            var holds = false
            for _ in 3 ... 5 {
                holds = report("link 2", w).pred || holds
                live(w, hours: 3, each: 20)
            }
            XCTAssertEqual(holds, !relaunch, "relaunch \(relaunch)")
            if relaunch {
                let a = Pkg7Model.attempt(w)
                XCTAssertEqual(a.term, DrainEngine.ResetTerm.noCleanTime.rawValue)
            }
        }
    }

    // MARK: Link 4, aheadOfTheCounter: the stored epoch and now

    /// A record stored 2 h ahead of the ring's counter hides the own 0x42 (sorted order), so sessions without it take the
    /// bound from the stored epoch and the time since it. After a relaunch that time is the phone clock's alone. With no
    /// step it is the same as linked: the note, the re-read, nothing unsealed. With a step beyond the tolerance it is the
    /// old phone-restart kept cost, now at every relaunch (sent to the Project Agent): +3 h hides the note and the first
    /// own 0x42 reads as a restart with no re-read; -1 h freezes the reference before the crossover. The records below
    /// stay unread (38 here, through 42 h); CR4 never holds over them (`report` asserts it). Setting the clock right
    /// brings the frozen case back.
    func testLink4TheAheadBoundAfterARelaunch() {
        for (label, relaunch, step) in [("linked", false, Int64(0)), ("relaunch", true, 0),
                                        ("linked +3 h", false, 3 * 3_600_000), ("linked -1 h", false, -3_600_000),
                                        ("relaunch +3 h", true, 3 * 3_600_000), ("relaunch -1 h", true, -3_600_000)] {
            for order in [SimRing.Order.sorted, .filter] {
                let w = world(order)
                Pkg7Model.seed(w)
                w.ring.add(100)
                report(label, w)
                live(w, hours: 3, each: 20)
                w.ring.addStored(ringMs: w.ring.counterNow() + 2 * hour)
                w.ring.logsClock = { _ in false }
                if relaunch { w.relaunchApp() }
                w.phone.offsetMs = step
                var all = [report(label, w)]
                w.ring.logsClock = { _ in true }
                for _ in 3 ... 6 {
                    w.pass(30 * 60_000)
                    w.ring.add(10)
                    all.append(report(label, w))
                }
                for _ in 7 ... 20 {
                    live(w, hours: 3, each: 20)
                    all.append(report(label, w))
                }
                let noted = all.contains { $0.lines.contains { $0.contains("ahead: the cursor lies") } }
                print("RELAUNCH link 4 \(label) \(order): note \(noted), holds \(all.indices.filter { all[$0].pred }.map { $0 + 2 }), unsealed \(all.map(\.unsealed)), restartSeen \(w.ringState.restartSeenMs != nil)")
                let kept = relaunch && step != 0
                XCTAssertEqual(all.last!.unsealed, kept ? 38 : 0, "\(label) \(order)")
                XCTAssertEqual(all.contains { $0.pred }, !kept, "\(label) \(order)")
                if order == .sorted { XCTAssertEqual(noted, !(relaunch && step > 0), "\(label): the note") }
                if kept && step < 0 {   // the owner sets the clock right: the reference follows, the crossover re-reads
                    w.phone.offsetMs = 0
                    var last = all.last!
                    for _ in 1 ... 3 { live(w, hours: 3, each: 20); last = report(label, w) }
                    XCTAssertEqual(last.unsealed, 0, "\(label) \(order): the clock set right")
                }
            }
        }
    }

    // MARK: Condition 3, the drift of CLOCK_MONOTONIC_RAW

    /// The monotonic clock runs at the phone's crystal (up to 50 ppm off network time, A3): a gap between the two clocks
    /// within 2 s plus 50 ppm of the span is not logged as a move of the phone's clock (6.3 s over 24 h, 15 s over 72 h);
    /// beyond it, it is (the phone's whole seconds add up to 1 s, so the cases keep 1 s clear of the line). Only the line:
    /// CR4 holds in every case, as before.
    func testDriftWithinFiftyPpmIsNotLoggedAsAMove() {
        for (gapHours, moveMs, logged) in [(24, Int64(4_000), false), (24, -4_000, false), (24, 8_000, true),
                                          (24, -8_000, true), (72, 11_000, false), (3, 3_600, true)] {
            let w = world()
            Pkg7Model.seed(w)
            w.ring.add(100)
            report("drift", w)
            live(w, hours: 3, each: 5)
            report("drift", w)
            live(w, hours: gapHours, each: 2)
            w.phone.offsetMs = moveMs
            let seen = report("drift", w)
            let moved = seen.lines.contains { $0.contains("the phone's clock moved") }
            XCTAssertEqual(moved, logged, "\(moveMs) ms over \(gapHours) h")
            XCTAssertTrue(seen.pred, "\(moveMs) ms over \(gapHours) h")
        }
    }

    // MARK: StateStore's memory

    /// The store puts a reading back only onto the value it committed: within its process it survives every load, a
    /// new store (a relaunch) has none, and a value another writer changed gets none.
    func testTheStoreKeepsReadingsForItsOwnCommitsOnly() throws {
        let files = MemoryFileStore()
        let a = StateStore(files: files, directory: "/app", notifier: RecordingNotifier())
        let m = MonoReading(ms: 5_000)
        let epoch = ClockEpoch(epochMs: 1, atMs: 2, offsetMs: 0, mono: m, spanMs: 3)
        let page = PhoneReading(wallMs: 4, mono: m)
        try a.update {
            var r = newRingState()
            r.clockEpoch = epoch
            r.cleanFrame = page
            $0.rings["S"] = r
        }
        XCTAssertEqual(try a.read().rings["S"]?.clockEpoch, epoch)
        XCTAssertEqual(try a.read().rings["S"]?.cleanFrame, page)
        let b = StateStore(files: files, directory: "/app", notifier: RecordingNotifier())
        XCTAssertNil(try b.read().rings["S"]?.clockEpoch?.mono, "another store: no reading")
        XCTAssertNil(try b.read().rings["S"]?.cleanFrame?.mono)
        try b.update { $0.rings["S"]?.clockEpoch?.atMs = 9; $0.rings["S"]?.cleanFrame?.wallMs = 8 }
        XCTAssertNil(try a.read().rings["S"]?.clockEpoch?.mono, "changed by another writer: not its reading")
        XCTAssertNil(try a.read().rings["S"]?.cleanFrame?.mono)
        XCTAssertEqual(try a.read().rings["S"]?.clockEpoch?.atMs, 9)
    }
}
