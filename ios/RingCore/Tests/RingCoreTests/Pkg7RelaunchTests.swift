// PKG-7a landing condition 1 (the Project Agent's ruling of 2026-12-17): a monotonic reading holds for one process, so
// the epoch's, the clean frame's and R2's page reading stay in memory only. Each link a stored reading gave across
// launches is lost; each test shows the same shape linked (one process) and after `relaunchApp()` (iOS ended the app,
// the phone did not restart), and that after the relaunch CR4 refuses or the rule falls back to the safe side.
// Every link the old boot id gave (each `bootId ==` check before the ruling):
// 1. epochStep: the stored epoch's reading and this session's own 0x42 (testLink1...);
// 2. rule CLEAN at a first link: the clean frame's reading and the first own 0x42 (testLink2...; through the wizard in
//    Pkg7PairingTests);
// 3. R15: R2's page reading and the report (`reportableCleanBefore`; Pkg7PairingTests);
// 4. aheadOfTheCounter: the stored epoch's reading and now (testLink4..., and its way out, "Read the ring again");
// 5. CR4: the epoch's reading and the session's start (testLink5...);
// 6. CR4's token: the completing FINAL's reading and the judgement (testLink6...).
// The other two checks compared two readings of one session (G2's bound and #e759ca13's), never across launches.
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

    // MARK: Link 6, CR4's token: the completing FINAL's reading and the judgement's

    /// The old boot id also linked CR4's token (the reading of the FINAL that completed the read) to the judgement. The token
    /// lives in the engine's memory only: the same process judges it held; after a relaunch the new engine has none, and
    /// the same read is refused (`judgedLate`), never held.
    func testLink6CR4sTokenAfterARelaunch() {
        for relaunch in [false, true] {
            let w = world()
            Pkg7Model.seed(w)
            w.ring.add(100)
            report("link 6", w)
            live(w, hours: 3, each: 5)
            report("link 6", w)
            live(w, hours: 3, each: 5)
            var read = DrainEngine.ResetRead(fromMs: 0, id: "")
            w.setRing { read = DrainEngine.beginResetRead(&$0) }
            var start: UInt64, startMono: MonoReading?, sessions = 0
            repeat {
                sessions += 1
                start = w.phone.nowMs(); startMono = w.phone.monotonic()
                XCTAssertEqual(w.session(resetRead: read), .ok)
            } while w.lastEnd == .passLimit && sessions < 10
            XCTAssertEqual(w.lastEnd, .caughtUp)
            XCTAssertFalse(w.ringState.replaying)
            if relaunch { w.relaunchApp() }
            let term = w.engine.resetRefusal(serial: w.serial, end: .caughtUp, sessionStartMs: start, sessionStartMono: startMono, read: read)
            XCTAssertEqual(term, relaunch ? .judgedLate : nil, "relaunch \(relaunch)")
        }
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
                let (w, all) = link4(label, order, relaunch: relaunch, step: step)
                let noted = all.contains { $0.lines.contains { $0.contains("ahead: the cursor lies") } }
                print("RELAUNCH link 4 \(label) \(order): note \(noted), holds \(all.indices.filter { all[$0].pred }.map { $0 + 2 }), unsealed \(all.map(\.unsealed)), restartSeen \(w.ringState.restartSeenMs != nil)")
                let kept = relaunch && step != 0
                XCTAssertEqual(all.last!.unsealed, kept ? 38 : 0, "\(label) \(order)")
                // PKG-7a (the ruling of 2026-12-18): "Read the ring again from the start" only for the forward step.
                XCTAssertEqual(DrainEngine.readAgainOffered(w.ringState), relaunch && step > 0, "\(label) \(order): the offer")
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

    /// Link 4's shape through session 20 (index 0 is session 2): a record stored 2 h ahead, the own 0x42 hidden in the
    /// first session, then the phone's clock `step` away, after a relaunch or not.
    private func link4(_ label: String, _ order: SimRing.Order, relaunch: Bool, step: Int64) -> (DrainWorld, [Seen]) {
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
        return (w, all)
    }

    // MARK: Link 4's way out: "Read the ring again from the start" (the ruling of 2026-12-18, option A)

    /// The forward case (link 4, relaunch +3 h): through session 20 the 38 records stay unread, with the restart marked and
    /// no counter going back. The owner's ask is offered; it changes nothing but the ask until the next session's start,
    /// which runs E2's re-read from 0 (logged without a count). From that one session on nothing is unsealed, in sorted and in filter
    /// order. The tap (StatusModel.readAgain) runs only with the phone's clock set right (else it records nothing), and
    /// re-anchors in the same commit as the ask: with the server's clean time it clears the mark, the next FINAL links
    /// afresh, nothing is unsealed and no warning is left (`report` fails on CR4 holding over an unsealed record);
    /// refused for want of a clean time, the mark stays and CR4 refuses, and nothing is unsealed either.
    func testLink4ForwardStepTheOwnersReadAgainReadsEverything() {
        for (order, reanchored) in [(SimRing.Order.sorted, false), (.filter, false), (.sorted, true), (.filter, true)] {
            let (w, all) = link4("read again", order, relaunch: true, step: 3 * 3_600_000)
            XCTAssertEqual(all.last!.unsealed, 38, "\(order): the old behaviour")
            XCTAssertTrue(DrainEngine.readAgainOffered(w.ringState), "\(order)")
            let before = w.ringState
            var asked = false
            w.setRing { asked = DrainEngine.askReadAgain(&$0, nowMs: w.now) }
            XCTAssertTrue(asked)
            var expected = before
            expected.readAgainAskedMs = w.now
            XCTAssertEqual(w.ringState, expected, "\(order): the tap notes the ask, nothing else")
            XCTAssertFalse(DrainEngine.readAgainOffered(w.ringState), "\(order): not offered again while the ask waits")
            w.phone.offsetMs = 0   // the owner set the clock right first; else the tap records nothing
            let value = reanchored ? w.ringState.cleanBeforeMs : nil
            var anchored = false
            w.setRing { anchored = DrainEngine.reanchor(&$0, serverValueMs: value, serverNowMs: w.now,
                                                         phoneNowMs: w.phone.nowMs(), mono: w.phone.monotonic()) }
            XCTAssertEqual(anchored, reanchored, "\(order): re-anchor only with the server's clean time")
            XCTAssertEqual(w.ringState.restartSeenMs == nil, reanchored)
            XCTAssertNotNil(w.ringState.readAgainAskedMs, "re-anchor keeps the ask")
            var unsealed: [Int] = []
            for n in 1 ... 2 {
                live(w, hours: 3, each: 20)
                let seen = report("read again", w)
                unsealed.append(seen.unsealed)
                if !reanchored { XCTAssertFalse(seen.pred, "\(order): CR4 refuses") }
                let started = seen.lines.filter { $0.contains("the owner asked to read the ring again") }
                XCTAssertEqual(started, n == 1 ? ["drain: rebase: the owner asked to read the ring again; this session reads from the start"] : [], "\(order)")
                if n == 1 {   // the session that took the ask is a replay from its start: no phone anchor (M12)
                    XCTAssertTrue(seen.lines.contains { $0.hasPrefix("drain: final: replay yes,") && $0.hasSuffix("anchor none (a replay)") }, "\(order): \(seen.lines)")
                }
            }
            print("RELAUNCH read again \(order) re-anchored \(reanchored): unsealed \(unsealed), restartSeen \(w.ringState.restartSeenMs != nil)")
            XCTAssertEqual(unsealed, [0, 0], "\(order): nothing unsealed from the first session after the ask")
            XCTAssertNil(w.ringState.readAgainAskedMs)
            XCTAssertFalse(w.ringState.replaying, "\(order): the re-read completed")
            XCTAssertEqual(w.ringState.restartSeenMs == nil, reanchored, "\(order): no new mark after re-anchor")
            XCTAssertNotNil(w.ringState.readAgainStartedMs, "\(order): when the re-read started, for Status")
            // #07f51326 (F1): with the mark kept (re-anchor refused) the button is offered again once the re-read is done.
            XCTAssertEqual(DrainEngine.readAgainOffered(w.ringState), !reanchored, "\(order)")
        }
    }

    /// #07f51326 (review 0a55c2dd, F1): the reviewer's probe. Link 4's forward step, the owner's ask, its re-anchor refused
    /// (no clean time on the server), the re-read done: the mark stays (sticky). Then a SECOND forward step after another
    /// relaunch, with a record stored ahead again: records are stranded under the same mark. The button must be there
    /// after the first re-read, and a second ask reads everything. In sorted and in filter order.
    func testASecondForwardStepUnderAKeptMarkCanBeReadAgain() {
        for order in [SimRing.Order.sorted, .filter] {
            let (w, _) = link4("second", order, relaunch: true, step: 3 * 3_600_000)
            let ask = {
                var asked = false
                w.setRing { asked = DrainEngine.askReadAgain(&$0, nowMs: w.now) }
                XCTAssertTrue(asked, "\(order): offered and asked")
                var done = true
                w.setRing { done = DrainEngine.reanchor(&$0, serverValueMs: nil, serverNowMs: w.now,
                                                        phoneNowMs: w.phone.nowMs(), mono: w.phone.monotonic()) }
                XCTAssertFalse(done, "\(order): the re-anchor refused, no clean time")
            }
            w.phone.offsetMs = 0
            ask()
            var first: [Int] = []
            for _ in 1 ... 2 { live(w, hours: 3, each: 20); first.append(report("second", w).unsealed) }
            XCTAssertEqual(first, [0, 0], "\(order): the first re-read")
            let mark = w.ringState.restartSeenMs
            XCTAssertNotNil(mark, "\(order): the mark stays")
            XCTAssertFalse(w.ringState.replaying)
            XCTAssertTrue(DrainEngine.readAgainOffered(w.ringState), "\(order): the button after the first re-read")
            // What Status reads (UIStatusTests pins the lines for each shape): no new event since, so the start time stays
            // at or after the mark: "It was read again from the start on <date>. ..." with the button.
            XCTAssertGreaterThanOrEqual(w.ringState.readAgainStartedMs ?? 0, mark ?? .max, "\(order): the read-again sentence")
            // The second forward event: link 4's shape again.
            w.ring.addStored(ringMs: w.ring.counterNow() + 2 * hour)
            w.ring.logsClock = { _ in false }
            w.relaunchApp()
            w.phone.offsetMs = 3 * 3_600_000
            var stranded: [Int] = [report("second", w).unsealed]
            w.ring.logsClock = { _ in true }
            for _ in 1 ... 12 { live(w, hours: 3, each: 20); stranded.append(report("second", w).unsealed) }
            print("RELAUNCH second step \(order): unsealed \(stranded)")
            XCTAssertGreaterThan(stranded.last!, 0, "\(order): records stranded by the second step: \(stranded)")
            XCTAssertEqual(w.ringState.restartSeenMs, mark, "\(order): under the same mark")
            // #1ce7ae71: the new event cleared the start time, so Status shows the plain restart line ("Some records may
            // not have been read since") with the button, not the read-again sentence.
            XCTAssertNil(w.ringState.readAgainStartedMs, "\(order): the plain restart line after the second event")
            XCTAssertTrue(DrainEngine.readAgainOffered(w.ringState), "\(order): the way out is still offered")
            w.phone.offsetMs = 0
            ask()
            var second: [Int] = []
            for _ in 1 ... 2 { live(w, hours: 3, each: 20); second.append(report("second", w).unsealed) }
            XCTAssertEqual(second, [0, 0], "\(order): the second ask reads everything")
        }
    }

    /// Review 4942d64f, N2: G2 (`aboveTheCounter`, at a first link) under a kept mark. After the owner's re-read (its
    /// re-anchor refused) the entry lost its clean time; a status answer adopts it again (`adoptCleanBefore`), which clears
    /// the chain but not `restart_seen_ms`. A record stored ahead then puts the cursor above the counter at that first
    /// link: a new restart event under the mark, which clears `read_again_started_ms` (Status: the plain line again).
    /// Sorted order only: in filter order the cursor does not rest on the ahead record, so G2 has nothing to see.
    func testG2AtAFirstLinkUnderAKeptMarkClearsTheReadAgainTime() {
        for order in [SimRing.Order.sorted] {
            let (w, _) = link4("g2", order, relaunch: true, step: 3 * 3_600_000)
            w.phone.offsetMs = 0
            w.setRing { DrainEngine.askReadAgain(&$0, nowMs: w.now) }
            for _ in 1 ... 2 { live(w, hours: 3, each: 20); report("g2", w) }
            let mark = w.ringState.restartSeenMs
            XCTAssertNotNil(mark, "\(order)")
            XCTAssertNotNil(w.ringState.readAgainStartedMs, "\(order): the re-read done")
            let value = w.ringState.cleanBeforeMs ?? Pkg7Model.serverValue(w)
            var adopted = false
            w.setRing {
                $0.cleanBeforeMs = nil   // dropped by an epoch step that could not carry it (DrainEngine ~:1443)
                adopted = DrainEngine.adoptCleanBefore(&$0, serverValueMs: value, serverNowMs: w.now,
                                                       phoneNowMs: w.phone.nowMs(), mono: w.phone.monotonic())
            }
            XCTAssertTrue(adopted, "\(order)")
            XCTAssertNil(w.ringState.clockEpoch, "\(order): the chain cleared, the mark kept")
            XCTAssertEqual(w.ringState.restartSeenMs, mark)
            w.ring.addStored(ringMs: w.ring.counterNow() + 2 * hour)
            live(w, hours: 1, each: 5)
            let seen = report("g2", w)
            XCTAssertTrue(seen.lines.contains { $0.hasPrefix("drain: restart: the cursor lies") }, "\(order): G2 at the first link: \(seen.lines)")
            XCTAssertEqual(w.ringState.restartSeenMs, mark, "\(order): the same mark")
            XCTAssertNil(w.ringState.readAgainStartedMs, "\(order): the new event cleared the read-again time")
        }
    }

    /// A tap while a session runs: noted only. That session goes on as it would have (cursor, marker, `replaying` as
    /// without the tap); the next session's start takes the ask.
    func testReadAgainTappedDuringASessionWaitsForTheNext() {
        func run(tap: Bool) -> (RingState, [String], DrainWorld) {
            let (w, _) = link4("deferred", .sorted, relaunch: true, step: 3 * 3_600_000)
            live(w, hours: 3, each: 20)
            var tapped = false
            if tap {
                w.sink.onSealed = { _ in
                    guard !tapped else { return }
                    tapped = true
                    var asked = false
                    w.setRing { asked = DrainEngine.askReadAgain(&$0, nowMs: w.now) }
                    XCTAssertTrue(asked, "asked mid-session")
                }
            }
            let seen = report("deferred", w)
            w.sink.onSealed = nil
            XCTAssertEqual(tapped, tap, "the tap came while the session ran")
            return (w.ringState, seen.lines, w)
        }
        let (plain, _, _) = run(tap: false)
        let (ring, lines, w) = run(tap: true)
        XCTAssertNotNil(ring.readAgainAskedMs, "still waiting after the session")
        XCTAssertEqual(ring.cursorMs, plain.cursorMs)
        XCTAssertEqual(ring.marker, plain.marker)
        XCTAssertEqual(ring.replaying, plain.replaying)
        XCTAssertFalse(ring.replaying)
        XCTAssertFalse(lines.contains { $0.contains("the owner asked to read the ring again") })
        let next = report("deferred", w)
        XCTAssertTrue(next.lines.contains("drain: rebase: the owner asked to read the ring again; this session reads from the start"))
        XCTAssertNil(w.ringState.readAgainAskedMs)
    }

    /// The offer: only with a restart marked and its note's `counter_back` false, and no ask waiting. Not with no restart,
    /// a note whose counter went back (E2 re-reads by itself once it passes the old top), a note without a mark (after
    /// re-anchor), or a frozen reference (the back step, which heals once the phone's clock is right).
    func testTheReadAgainOffer() {
        var r = newRingState()
        XCTAssertFalse(DrainEngine.readAgainOffered(r), "no restart")
        r.frozenSinceMs = 5
        XCTAssertFalse(DrainEngine.readAgainOffered(r), "frozen")
        r.frozenSinceMs = nil
        r.restartSeenMs = 5
        XCTAssertFalse(DrainEngine.readAgainOffered(r), "a mark with no note")
        r.restart = RestartNote(oldTopMs: 9, crossoverDone: false, counterBack: true)
        XCTAssertFalse(DrainEngine.readAgainOffered(r), "counter back")
        XCTAssertFalse(DrainEngine.askReadAgain(&r, nowMs: 7))
        XCTAssertNil(r.readAgainAskedMs)
        r.restart = RestartNote(oldTopMs: 9, crossoverDone: true, counterBack: true, ahead: true)
        XCTAssertFalse(DrainEngine.readAgainOffered(r), "counter back, an ahead note")
        r.restart = RestartNote(oldTopMs: 9, crossoverDone: true, counterBack: false)
        XCTAssertTrue(DrainEngine.readAgainOffered(r), "no counter going back")
        r.restartSeenMs = nil
        XCTAssertFalse(DrainEngine.readAgainOffered(r), "the mark cleared (re-anchor)")
        r.restartSeenMs = 5
        r.cursorMs = 50
        r.marker = Marker(tag: 0x60, ringMs: 49, bodySha256: "ab")
        r.fetchBackMs = 3
        let unchanged = r
        XCTAssertFalse(DrainEngine.takeReadAgain(&r, nowMs: 8), "no ask: nothing")
        XCTAssertEqual(r, unchanged)
        XCTAssertTrue(DrainEngine.askReadAgain(&r, nowMs: 7))
        XCTAssertEqual(r.readAgainAskedMs, 7)
        XCTAssertEqual(r.cursorMs, 50, "the ask alone changes nothing else")
        XCTAssertFalse(DrainEngine.readAgainOffered(r), "an ask waits")
        XCTAssertTrue(DrainEngine.takeReadAgain(&r, nowMs: 8))
        var e2 = unchanged
        DrainEngine.readFromStart(&e2)
        e2.readAgainStartedMs = 8
        XCTAssertEqual(r, e2, "exactly E2's re-read")
        XCTAssertEqual(r.cursorMs, 0); XCTAssertNil(r.marker); XCTAssertEqual(r.fetchBackMs, 0); XCTAssertTrue(r.replaying)
        XCTAssertNil(r.readAgainAskedMs)
        XCTAssertEqual(r.restartSeenMs, 5, "the mark stays")
        XCTAssertFalse(DrainEngine.readAgainOffered(r), "a re-read runs")
        // N1 (#0a8eaab2): no button while any re-read runs; #07f51326 (F1): once it is done, offered again for the same mark.
        r.replaying = false
        XCTAssertTrue(DrainEngine.readAgainOffered(r), "the same mark, its re-read done")
        r.replaying = true
        XCTAssertFalse(DrainEngine.readAgainOffered(r), "any re-read running (E2's too)")
        // M14: re-anchor is refused while a re-read runs, with nothing changed.
        r.clockEpoch = ClockEpoch(epochMs: 1, atMs: 2)
        let replaying = r
        XCTAssertFalse(DrainEngine.reanchor(&r, serverValueMs: 1_800_000_000_000, serverNowMs: 1_800_000_000_000,
                                            phoneNowMs: 1_800_000_000_000, mono: MonoReading(ms: 1)))
        XCTAssertEqual(r, replaying)
        r.replaying = false
        XCTAssertTrue(DrainEngine.reanchor(&r, serverValueMs: 1_800_000_000_000, serverNowMs: 1_800_000_000_000,
                                           phoneNowMs: 1_800_000_000_000, mono: MonoReading(ms: 1)), "the same, not replaying")
        XCTAssertNil(r.restartSeenMs)
        XCTAssertNil(r.readAgainStartedMs, "review 4942d64f, N3: the read-again time goes with the mark")
    }

    /// N4 (#0a8eaab2, the reviewer's M7): a re-anchor (the owner's tap) that lands between FINAL's snapshot and its commit
    /// survives the commit, which applies its own changes to the ring as committed, never the snapshot's wholesale. The
    /// twin world gives the id FINAL draws right before its commit. The header's `cursor_end_ms` and the session's log
    /// lines describe the snapshot: the server keeps `cursor_end_ms` for diagnosis only (backend models.py), so that is
    /// metadata, not a record's date.
    func testAReanchorBetweenFinalsSnapshotAndItsCommitSurvives() {
        func made() -> DrainWorld {
            let (w, _) = link4("m7", .sorted, relaunch: true, step: 3 * 3_600_000)
            w.phone.offsetMs = 0
            live(w, hours: 3, each: 20)
            return w
        }
        let twin = made()
        XCTAssertEqual(twin.session(), .ok)
        XCTAssertNotNil(twin.ringState.restartSeenMs, "without the tap the mark stays")
        let last = twin.ids.count
        let w = made()
        let value = w.ringState.cleanBeforeMs
        var landed = false
        w.ids.onUUID = { n in
            guard n == last else { return }
            w.setRing { landed = DrainEngine.reanchor(&$0, serverValueMs: value, serverNowMs: w.now,
                                                      phoneNowMs: w.phone.nowMs(), mono: w.phone.monotonic()) }
        }
        XCTAssertEqual(w.session(), .ok)
        w.ids.onUUID = nil
        XCTAssertTrue(landed, "the re-anchor landed before FINAL's commit")
        XCTAssertNil(w.ringState.restartSeenMs, "the re-anchor survived the commit")
        XCTAssertNil(w.ringState.cleanFrame, "the commit's first link took the re-anchor's frame")
        XCTAssertEqual(w.ringState.clockEpoch?.spanMs, 0, "a first link in this phone's frame")
        // The re-anchor's frame was read after this session's own 0x42, so the first link cannot take it into its frame and
        // drops the clean time (the safe side: CR4 refuses `noCleanTime` until a status answer adopts it again).
        XCTAssertNil(w.ringState.cleanBeforeMs)
        XCTAssertNotNil(value)
    }

    /// N1 (#0a8eaab2), the reviewer's large ring (12k records, 20 a fetch): the re-read the owner asked for takes several
    /// sessions (the pass limit, then caught up). The button is absent while it runs, and back once it is done (#07f51326:
    /// the mark stays, its re-anchor refused for want of a clean time on the server), and for a new mark (after a
    /// re-anchor, a phone clock set forward after another relaunch).
    func testTheReadAgainButtonDuringAndAfterALongReRead() throws {
        let (w, _) = link4("long", .sorted, relaunch: true, step: 3 * 3_600_000)
        w.ring.perFetch = 20
        w.ring.add(12_000 - w.ring.store.count)
        var ends: [String] = []
        repeat { report("long", w); ends.append("\(w.lastEnd.map { "\($0)" } ?? "-")") } while w.lastEnd != .caughtUp && ends.count < 20
        XCTAssertTrue(DrainEngine.readAgainOffered(w.ringState), "\(ends)")
        w.phone.offsetMs = 0
        XCTAssertTrue({ var asked = false; w.setRing { asked = DrainEngine.askReadAgain(&$0, nowMs: w.now) }; return asked }())
        XCTAssertFalse({ var done = true; w.setRing { done = DrainEngine.reanchor(&$0, serverValueMs: nil, serverNowMs: w.now,
                                                                                 phoneNowMs: w.phone.nowMs(), mono: w.phone.monotonic()) }; return done }(), "no clean time")
        ends = []
        var offered: [Bool] = []
        repeat {
            report("long", w)
            ends.append("\(w.lastEnd.map { "\($0)" } ?? "-")")
            offered.append(DrainEngine.readAgainOffered(w.ringState))
        } while w.ringState.replaying && ends.count < 20
        print("RELAUNCH long re-read: ends \(ends)")
        XCTAssertEqual(ends, ["passLimit", "passLimit", "passLimit", "caughtUp"])
        XCTAssertEqual(offered, [false, false, false, true], "no button during the re-read; back once it is done")
        XCTAssertNotNil(w.ringState.restartSeenMs)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(w.ringState.readAgainStartedMs), try XCTUnwrap(w.ringState.restartSeenMs))
        let value = w.ringState.cleanBeforeMs
        XCTAssertTrue({ var done = false; w.setRing { done = DrainEngine.reanchor(&$0, serverValueMs: value, serverNowMs: w.now,
                                                                                  phoneNowMs: w.phone.nowMs(), mono: w.phone.monotonic()) }; return done }())
        live(w, hours: 3, each: 20)
        while report("long", w).unsealed > 0 || w.lastEnd != .caughtUp { if ends.count > 40 { break }; ends.append("catch") }
        w.relaunchApp()
        w.phone.offsetMs = 3_600_000
        live(w, hours: 3, each: 20)
        report("long", w)
        XCTAssertNotNil(w.ringState.restartSeenMs, "a new mark")
        XCTAssertTrue(DrainEngine.readAgainOffered(w.ringState), "offered again for the new mark")
    }

    /// CR4 stays refused while an owner's ask waits for its session (#00ad2ed0) and while the re-read runs (`replaying`): a
    /// state CR4 holds on is refused once the ask is noted, and once it is taken.
    /// The controlled reset itself stays off.
    func testCR4IsRefusedWhileTheOwnersReadAgainRuns() {
        XCTAssertFalse(DrainEngine.controlledResetOffered)
        let w = world()
        Pkg7Model.seed(w)
        w.ring.add(100)
        report("cr4", w)
        live(w, hours: 3, each: 5)
        let start = w.phone.nowMs(), startMono = w.phone.monotonic()
        XCTAssertTrue(report("cr4", w).pred)
        var r = w.ringState
        XCTAssertTrue(Pkg7Model.cr4(r, start, startMono))
        let at = MonoReading(ms: 0, process: UUID())
        let term = { (r: RingState) -> DrainEngine.ResetTerm? in
            var r = r
            r.resetReadDone = "x"
            return DrainEngine.resetRefusal(ring: r, end: .caughtUp, sessionStartMs: start, sessionStartMono: startMono,
                                            read: .init(fromMs: 0, id: "x"), serial: "x",
                                            token: .init(id: "x", serial: "x", mono: at), nowMono: at)
        }
        XCTAssertNil(term(r))
        r.readAgainAskedMs = 1   // #00ad2ed0: asked, its session not started yet
        XCTAssertFalse(Pkg7Model.cr4(r, start, startMono), "an ask pending")
        XCTAssertEqual(term(r), .reReadIncomplete)
        XCTAssertTrue(DrainEngine.takeReadAgain(&r, nowMs: 2))
        XCTAssertFalse(Pkg7Model.cr4(r, start, startMono), "the re-read running")
        XCTAssertEqual(term(r), .reReadIncomplete)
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
