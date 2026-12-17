// PKG-7 z6: the checker's attacks A1-A10 (pkg7-check.md, Appendix A) as asserting regression cases, with
// the z6 cases beside them: the clean time's sources (rule CLEAN), the take-over, the 10-min rule, the span rule, the
// margin (T6) and the first kept own 0x42 (T3). Every session asserts no violation unless a test names a residual.
import XCTest
@testable import RingCore

final class Pkg7AttackTests: XCTestCase {
    private let hour: UInt64 = 3_600_000
    private let day: UInt64 = 86_400_000

    private func world(_ order: SimRing.Order, per: Int = 4096, uptime: UInt64, drift: Int64 = 0,
                       logs: @escaping @Sendable (Int) -> Bool = { _ in true }) -> DrainWorld {
        let w = DrainWorld()
        w.ring.realTime = true
        w.ring.driftPpm = drift
        w.ring.bootAtMs = w.now - uptime
        w.ring.order = order
        w.ring.perFetch = per
        w.ring.logsClock = logs
        return w
    }

    struct Seen { let pred: Bool; let unsealed: Int; let restartSeen: Bool; var lines: [String] = [] }

    /// One session and an upload; what CR4 would see. Fails on a violation unless `residual` names one the design keeps.
    @discardableResult
    private func report(_ name: String, _ w: DrainWorld, _ k: Int, residual: Bool = false,
                        finishSoon: @escaping @Sendable () -> Bool = { false },
                        file: StaticString = #filePath, line: UInt = #line) -> Seen {
        let start = w.phone.nowMs(), startMono = w.phone.monotonic()
        let outcome = w.session(finishSoon: finishSoon)
        w.upload()
        let sealed = Set(w.sealedRecords().map { SimRing.uid(ofBody: $0.body) })
        let r = w.ringState
        // z7: the closing tail fetch's records (`tailPerFlush`, the newest) are exempt, as in the model's CR4 check.
        let tail = Set(w.ring.store.suffix(w.ring.tailPerFlush).map(\.uid))
        let unsealed = w.ring.store.filter { !sealed.contains($0.uid) && !tail.contains($0.uid) }
        let pred = outcome == .ok && w.lastEnd == .caughtUp && Pkg7Model.cr4(r, start, startMono)
        let lines = w.log.lines.filter { $0.contains("restart") || $0.contains("rebase") || $0.contains("clock:") }
            .map { $0.replacingOccurrences(of: "drain: ", with: "") }
        let viol = pred && !unsealed.isEmpty
        print("ATTACK \(name) order \(w.ring.order) s\(k): \(outcome) \(w.lastEnd.map { "\($0)" } ?? "-") predicate \(pred) unsealed \(unsealed.count) (below cursor \(unsealed.filter { $0.ringMs < r.cursorMs }.count)) restartSeen \(r.restartSeenMs != nil) replaying \(r.replaying) span \(r.clockEpoch.map { "\($0.spanMs / 1000)s" } ?? "-")\(viol ? " VIOL" : "") \(lines)")
        if !residual { XCTAssertFalse(viol, "VIOL: \(name) order \(w.ring.order) s\(k)", file: file, line: line) }
        let all = w.log.lines
        w.log.clear()
        return Seen(pred: pred, unsealed: unsealed.count, restartSeen: r.restartSeenMs != nil, lines: all)
    }

    private func live(_ w: DrainWorld, hours: Int, each: Int) {
        for _ in 0 ..< hours {
            w.pass(hour)
            w.ring.add(each)
        }
    }

    // MARK: A1, F4: drift beyond the model, no restart

    /// Drift up to 500 ppm either way, sessions 3 h, a day or 3 days apart, the phone's monotonic clock linking them:
    /// CR4 holds in every session (the PA's 500 ppm daily-sync liveness case is drift +-500, gap 24 h).
    func testA1DriftLivenessWithTheMonotonicClock() {
        for drift: Int64 in [200, -200, 500, -500] {
            for gapH in [3, 24, 72] {
                let w = world(.sorted, uptime: 40 * hour, drift: drift)
                Pkg7Model.seed(w)
                w.ring.add(100)
                var holds = 0
                for k in 1 ... 12 {
                    if report("drift \(drift) gap \(gapH)h", w, k).pred { holds += 1 }
                    live(w, hours: gapH, each: 2)
                }
                print("ATTACKSUM drift \(drift) ppm gap \(gapH) h: holds \(holds)/12 restartSeen \(w.ringState.restartSeenMs != nil)")
                XCTAssertEqual(holds, 12, "drift \(drift) gap \(gapH) h")
            }
        }
    }

    /// The cost kept: with no monotonic link (a phone restart between the sessions, every time), a 500 ppm slow ring
    /// synced daily moves its zero 43 s a day against a 22 s tolerance, which z6 reads as a restart (the tolerance rule
    /// of an unlinked comparison). Within the design's 200 ppm the same ring keeps CR4. z7 (G1): s1 runs within the
    /// seed's second, so with no monotonic clock its comparison has span 0 and is refused; s2-s6 count.
    func testA1UnlinkedSlowRingIsTheKeptCost() {
        for (drift, expectHolds) in [(Int64(-500), false), (-200, true)] {
            let w = world(.sorted, uptime: 40 * hour, drift: drift)
            w.phone.hasMonotonic = false
            Pkg7Model.seed(w)
            w.ring.add(100)
            var holds = 0
            for k in 1 ... 6 {
                let p = report("unlinked drift \(drift) daily", w, k).pred
                if k == 1 { XCTAssertFalse(p, "span 0: no comparison") } else if p { holds += 1 }
                live(w, hours: 24, each: 2)
            }
            print("ATTACKSUM unlinked drift \(drift) ppm daily: holds \(holds)/5 (s2-s6)")
            XCTAssertEqual(holds == 5, expectHolds, "unlinked drift \(drift)")
        }
    }

    // MARK: A2, F5: the tolerance and drift residual; the span rule

    /// The checker's shapes (a 61-min boot at the pairing, a restart a minute after session 1, the new boot below the old
    /// cursor, the next session days later): every gap over 7 days is refused by the span rule; within 7 days, even
    /// 1000 ppm proves the restart. No violation either way.
    func testA2TheSpanRule() {
        for (drift, gapDays) in [(Int64(0), 230), (100, 230), (200, 230), (500, 90), (500, 40), (1000, 45),
                                 (200, 6), (500, 6), (1000, 6), (-1000, 6)] {
            for order in [SimRing.Order.sorted, .filter] {
                let w = world(order, uptime: 61 * 60_000, drift: drift)
                Pkg7Model.seed(w)
                w.ring.add(50)
                report("residual drift \(drift) gap \(gapDays)d", w, 1)
                w.pass(60_000)
                w.ring.reboot()
                for _ in 0 ..< 30 {
                    w.pass(120_000)
                    w.ring.add(1)
                }
                for _ in 0 ..< gapDays {
                    w.pass(day)
                    w.ring.add(3)
                }
                let seen = report("residual drift \(drift) gap \(gapDays)d", w, 2)
                XCTAssertFalse(seen.pred, "drift \(drift) gap \(gapDays) d")
            }
        }
    }

    /// Beyond assumption A1 (|drift| <= 200 ppm): at 500 ppm fast, a restart a minute after session 1 hides in a 100-day
    /// gap (the jump of 62 min, less 72 min of drift, lands within the 24 min tolerance), the span rule refuses the
    /// session after it, and the reference follows. The clean term's 200 ppm allowance falls behind 500 ppm by an hour
    /// after about 141 days, and then CR4 holds over the stranded records. Pinned as a residual of the span rule as
    /// ruled ("the last comparison"); a sticky span rule would refuse it. Prints the first session where it holds.
    func testA2BeyondA1TheResidual() {
        for order in [SimRing.Order.sorted, .filter] {
            let w = world(order, uptime: 61 * 60_000, drift: 500)
            Pkg7Model.seed(w)
            w.ring.add(50)
            report("beyond A1", w, 1)
            w.pass(60_000)
            w.ring.reboot()
            for _ in 0 ..< 30 {
                w.pass(120_000)
                w.ring.add(1)
            }
            for _ in 0 ..< 100 {
                w.pass(day)
                w.ring.add(3)
            }
            XCTAssertFalse(report("beyond A1", w, 2).pred)
            var firstHold: Int?
            for k in 3 ... 60 {               // daily sessions, 60 more days
                w.pass(day)
                w.ring.add(3)
                let seen = report("beyond A1", w, k, residual: true)
                if seen.pred, firstHold == nil { firstHold = k; XCTAssertGreaterThan(seen.unsealed, 0, "the residual") }
            }
            print("ATTACKSUM beyond A1 order \(order): the predicate first holds at s\(firstHold.map(String.init) ?? "never")")
            XCTAssertNotNil(firstHold, "the residual of the span rule as ruled changed: update the design")
        }
    }

    // MARK: A3, F6: a phone clock step that matches the restart

    /// Linked (the phone did not restart): the monotonic clock measures the step, so the restart's 10.5 h jump shows,
    /// whatever the step. Unlinked (the phone restarted with the step): 30 s off is beyond the tolerance (a restart);
    /// 2 h more freezes the reference; an exact match within the tolerance is the residual F6 names (pinned here).
    func testA3ClockStepThatHidesARestart() {
        let life: Int64 = 10 * 3_600_000 + 30 * 60_000
        for linked in [true, false] {
            for (label, step) in [("exact", life), ("within 30 s", life - 30_000), ("2 h more", life + 2 * 3_600_000)] {
                for order in [SimRing.Order.sorted, .filter] {
                    let w = world(order, uptime: 10 * hour)
                    Pkg7Model.seed(w)
                    w.ring.add(100)
                    report("clock step \(label) linked \(linked)", w, 1)
                    w.pass(30 * 60_000)
                    w.ring.reboot()
                    live(w, hours: 12, each: 20)
                    if !linked { w.phone.rebootPhone() }
                    w.phone.offsetMs = -step
                    let residual = !linked && label == "exact"
                    let s2 = report("clock step \(label) linked \(linked)", w, 2, residual: residual)
                    live(w, hours: 3, each: 20)
                    let s3 = report("clock step \(label) linked \(linked)", w, 3, residual: residual)
                    if residual {
                        XCTAssertTrue(s2.pred && s2.unsealed > 0 && s3.pred, "F6's residual changed: update the design")
                    } else {
                        XCTAssertFalse(s2.pred); XCTAssertFalse(s3.pred)
                        if linked || label != "2 h more" { XCTAssertTrue(s3.restartSeen, "\(label) linked \(linked)") }
                    }
                }
            }
        }
    }

    // MARK: A4, F2: phone/server skew

    /// The checker's shape (a boot 30 s old at the pairing; a restart 5 s after session 1 the chain misses; 65 h later),
    /// with the phone's clock 2 h behind or ahead of the server's. The clean time is the phone's own (R2's page), so the
    /// skew cancels and the term refuses. Control: no skew.
    func testA4PhoneServerSkewWithAShortBoot() {
        for skewMs: Int64 in [0, -2 * 3_600_000, 2 * 3_600_000] {
            for order in [SimRing.Order.sorted, .filter] {
                let w = world(order, uptime: 30_000)
                w.phone.offsetMs = skewMs
                Pkg7Model.seed(w)
                XCTAssertNil(Pkg7Model.serverValue(w).flatMap { _ in skewMs == 0 ? nil : 1 }, "a 2 h skew is not stored")
                w.ring.add(20)
                report("skew \(skewMs / 3_600_000)h", w, 1)
                w.pass(5_000)
                w.ring.reboot()
                w.pass(20_000)
                w.ring.add(15)
                w.pass(65 * hour)
                w.ring.add(100)
                XCTAssertFalse(report("skew \(skewMs / 3_600_000)h", w, 2).pred)
            }
        }
    }

    /// A take-over phone whose clock is 2 h off the server's adopts nothing: no clean time, no CR4.
    func testA4TakeOverPhoneSkewedAdoptsNothing() {
        let w = world(.sorted, uptime: 40 * hour)
        Pkg7Model.seed(w)
        let value = Pkg7Model.serverValue(w)
        XCTAssertNotNil(value)
        w.ring.add(100)
        report("take-over skew 2 h", w, 1)
        Pkg7Model.takeOverNewPhone(w, serverValue: value, skewMs: 2 * 3_600_000)
        XCTAssertNil(w.ringState.cleanBeforeMs)
        live(w, hours: 3, each: 20)
        XCTAssertFalse(report("take-over skew 2 h", w, 2).pred)
    }

    /// The worst skews the checks allow: the pairing phone 4 min 59 s ahead of the server when it reported (so the stored
    /// time is up to that much late), the take-over phone 4 min 59 s behind. A restart a minute after the reset is still
    /// refused after the take-over; with no restart, CR4 holds after it (the lost-phone row).
    func testA4A5TakeOverAtTheSkewLimits() {
        for restart in [true, false] {
            for order in [SimRing.Order.sorted, .filter] {
                let w = world(order, uptime: 10 * hour)
                w.phone.offsetMs = 299_000
                Pkg7Model.seed(w)
                let value = Pkg7Model.serverValue(w)
                XCTAssertNotNil(value)
                w.ring.add(100)
                report("skew limits restart \(restart)", w, 1)
                if restart {
                    w.pass(60_000)
                    w.ring.reboot()
                }
                live(w, hours: 12, each: 20)
                Pkg7Model.takeOverNewPhone(w, serverValue: value, skewMs: -299_000)
                XCTAssertNotNil(w.ringState.cleanBeforeMs)
                var holds = 0
                for k in 2 ... 5 {
                    if report("skew limits restart \(restart)", w, k).pred { holds += 1 }
                    live(w, hours: 3, each: 20)
                }
                XCTAssertEqual(holds > 0, !restart, "restart \(restart)")
            }
        }
    }

    /// Rule CLEAN's frame: a take-over phone adopts the clean time, then its clock steps 2 h back before the first link
    /// (the ring restarted a minute after the reset). Linked, the first link takes the clean time across the step;
    /// unlinked (the phone restarted too), it drops it. Either way: refused. Control: no restart, linked: CR4 holds.
    func testCleanTimeFrameAcrossAStepBeforeTheFirstLink() {
        for (restart, linked) in [(true, true), (true, false), (false, true)] {
            for order in [SimRing.Order.sorted, .filter] {
                let w = world(order, uptime: 10 * hour)
                Pkg7Model.seed(w)
                let value = Pkg7Model.serverValue(w)
                w.ring.add(100)
                report("frame restart \(restart) linked \(linked)", w, 1)
                if restart {
                    w.pass(60_000)
                    w.ring.reboot()
                }
                live(w, hours: 12, each: 20)
                Pkg7Model.takeOverNewPhone(w, serverValue: value, skewMs: 0)
                XCTAssertNotNil(w.ringState.cleanBeforeMs)
                if !linked { w.phone.rebootPhone() }
                w.phone.offsetMs = -2 * Int64(hour)
                var holds = 0
                for k in 2 ... 5 {
                    if report("frame restart \(restart) linked \(linked)", w, k).pred { holds += 1 }
                    if k == 2 {   // linked: within the 1 s the link's whole-second `at` floors (earlier, the safe way)
                        let clean = w.ringState.cleanBeforeMs.map(Int64.init), want = value.map { Int64($0) - 600_000 - 2 * Int64(self.hour) }
                        if !linked {
                            XCTAssertNil(clean)
                        } else if let clean, let want {
                            XCTAssertLessThanOrEqual(abs(clean - want), 1_000)
                        } else {
                            XCTFail("restart \(restart) linked: clean \(String(describing: clean)) want \(String(describing: want))")
                        }
                    }
                    live(w, hours: 3, each: 20)
                }
                XCTAssertEqual(holds > 0, !restart, "restart \(restart) linked \(linked)")
            }
        }
    }

    /// The frame with records at stake: the ring restarts 5 min after the reset (B), a new phone takes it over a minute
    /// later and its clock steps 2 h back before the first link; B restarts 3 min after the link (C, a jump under 10 min
    /// the chain lets through), C's first records lie below the cursor, and the next session is 65 h later (seed 1121's
    /// shape). The clean time taken across the step (linked) or dropped (unlinked) refuses; kept as adopted, it would not.
    func testCleanTimeFrameWithYoungBoots() {
        for linked in [true, false] {
            for order in [SimRing.Order.sorted, .filter] {
                let w = world(order, uptime: 10 * hour)
                Pkg7Model.seed(w)
                let value = Pkg7Model.serverValue(w)
                w.ring.add(20)
                w.pass(5 * 60_000)
                w.ring.reboot()                         // B
                w.ring.add(5)
                w.pass(60_000)
                Pkg7Model.takeOverNewPhone(w, serverValue: value, skewMs: 0)
                if !linked { w.phone.rebootPhone() }
                w.phone.offsetMs = -2 * Int64(hour)
                report("frame young boots linked \(linked)", w, 1)
                w.pass(3 * 60_000)
                w.ring.reboot()                         // C
                w.pass(20_000)
                w.ring.add(15)
                w.pass(65 * hour)
                w.ring.add(100)
                XCTAssertFalse(report("frame young boots linked \(linked)", w, 2).pred)
            }
        }
    }

    /// Adoption into an entry that has a chain clears the chain, and adopts nothing without a monotonic reading or into
    /// an entry that already has a clean time.
    func testAdoptCleanBefore() {
        var r = newRingState(lastEvidenceMs: 0)
        r.clockEpoch = ClockEpoch(epochMs: 1, atMs: 2)
        let server: UInt64 = 1_800_000_000_000, mono = MonoReading(bootId: "b", ms: 9)
        XCTAssertFalse(DrainEngine.adoptCleanBefore(&r, serverValueMs: server - day, serverNowMs: server, phoneNowMs: server, mono: nil))
        XCTAssertNotNil(r.clockEpoch)
        XCTAssertTrue(DrainEngine.adoptCleanBefore(&r, serverValueMs: server - day, serverNowMs: server, phoneNowMs: server, mono: mono))
        XCTAssertEqual(r.cleanBeforeMs, server - day - 600_000); XCTAssertEqual(r.cleanFrame, PhoneReading(wallMs: server, mono: mono)); XCTAssertNil(r.clockEpoch)
        XCTAssertFalse(DrainEngine.adoptCleanBefore(&r, serverValueMs: server - 1, serverNowMs: server, phoneNowMs: server, mono: mono))
        XCTAssertEqual(r.cleanBeforeMs, server - day - 600_000)
    }

    // MARK: A5, F1: the late cutover and the migration

    /// The checker's migration (main's era, no chain; the ring restarted 30 min or 2 h after the reset, and L1 followed),
    /// now from the server's clean time (rule CLEAN: the CLI's value, an hour before the first upload's oldest record),
    /// adopted with the skew check. The server's cutover, 2 h late, is set too and must not matter. Control: no restart.
    /// z7 (G4): the CLI computes the value from the earliest batch (`Pkg7Model.cliCleanBound`) and refuses the owner's
    /// value 2 h after the reset (the checker's `testA5MigrationWithALateCutover`, VIOL in z6 when adopted).
    func testA5MigrationIgnoresTheCutover() {
        for (label, restartAfter) in [("restart 30 min after the reset", Optional(30 * 60_000 as UInt64)),
                                      ("restart 2 h after the reset", Optional(2 * hour)), ("no restart", nil)] {
            for order in [SimRing.Order.sorted, .filter] {
                let w = world(order, uptime: 10 * hour)
                let resetAt = w.now
                func mainEra() { w.setRing { $0.clockEpoch = nil; $0.restartSeenMs = nil; $0.restart = nil; $0.cleanBeforeMs = nil } }
                w.ring.add(100)
                report("migration \(label)", w, 1); mainEra()
                if let after = restartAfter {
                    w.pass(after)
                    w.ring.reboot()
                }
                live(w, hours: 12, each: 20)
                report("migration \(label)", w, 2); mainEra()
                w.setRing { $0.cutoverUtcMs = resetAt + 2 * self.hour }
                // z7 (G4): the CLI's own value from the earliest batch; the checker's operator error (2 h after the
                // reset) and the late cutover are refused.
                guard let cli = Pkg7Model.cliCleanBound(w) else { return XCTFail("no bound") }
                print("ATTACK migration \(label) order \(order): CLI bound \(Int64(cli) - Int64(resetAt)) ms from the reset")
                cliDump(w, label: label, order: order, bound: cli, resetAt: resetAt)
                XCTAssertLessThanOrEqual(cli, resetAt, label)
                XCTAssertFalse(Pkg7Model.cliAccepts(w, cli + 1))
                XCTAssertTrue(Pkg7Model.cliAccepts(w, cli))
                // The owner types the checker's value (2 h after the reset, A5's operator error); the CLI's guard decides.
                let typed = resetAt + 2 * hour
                XCTAssertFalse(Pkg7Model.cliAccepts(w, typed), "the checker's +2 h value")
                let value = Pkg7Model.cliAccepts(w, typed) ? typed : cli
                let phoneNow = w.phone.nowMs(), serverNow = w.now, mono = w.phone.monotonic()
                w.setRing { XCTAssertTrue(DrainEngine.adoptCleanBefore(&$0, serverValueMs: value, serverNowMs: serverNow, phoneNowMs: phoneNow, mono: mono)) }
                var holds = 0
                for k in 3 ... 5 {
                    live(w, hours: 3, each: 20)
                    if report("migration \(label)", w, k).pred { holds += 1 }
                }
                XCTAssertEqual(holds > 0, restartAfter == nil, label)
            }
        }
        // z7e (H1, strict): the checker's B10 shapes at 32 a fetch. The first read from 0 takes several fetches, so the
        // own 0x42 lies in a later batch than the ring's first, whose smallest ring_ms need not be the boot's first
        // record after the reset: the CLI refuses, with or without a restart 1 h after the reset, in either order.
        for restart in [false, true] {
            for order in [SimRing.Order.sorted, .filter] {
                for backlogH in [1, 6] {
                    let label = "B10 backlog \(backlogH) h per 32\(restart ? " restart 1 h after the reset" : "")"
                    let w = world(order, per: 32, uptime: 10 * hour)
                    let resetAt = w.now
                    func mainEra() { w.setRing { $0.clockEpoch = nil; $0.restartSeenMs = nil; $0.restart = nil; $0.cleanBeforeMs = nil; $0.cleanFrame = nil } }
                    w.ring.add(100)
                    if restart { w.pass(hour); w.ring.reboot() }
                    live(w, hours: backlogH, each: 40)
                    report(label, w, 1); mainEra()
                    for k in 2 ... 4 { live(w, hours: 3, each: 20); report(label, w, k); mainEra() }
                    XCTAssertGreaterThan(w.batches().count, 1, label)
                    XCTAssertNil(Pkg7Model.cliCleanBound(w), label)
                    XCTAssertFalse(Pkg7Model.cliAccepts(w, resetAt - 2 * hour), label)
                    print("ATTACK migration \(label) order \(order): CLI refuses (the own 0x42 is not in the ring's first batch)")
                    cliDump(w, label: label, order: order, bound: nil, resetAt: resetAt)
                }
            }
        }
        // z7e (H1, strict): a first upload that resumed from a cursor 2 h after the reset (`cursor_start_ms` above 0, as a
        // re-installed app with the server's resume hint): that batch's smallest ring_ms lies 2 h after the reset, so a
        // bound from it would be 1 h after the reset. The CLI refuses.
        for order in [SimRing.Order.sorted, .filter] {
            let label = "first batch resumed 2 h after the reset"
            let w = world(order, uptime: 10 * hour)
            let resetAt = w.now, counterAtReset = w.ring.counterNow()
            func mainEra() { w.setRing { $0.clockEpoch = nil; $0.restartSeenMs = nil; $0.restart = nil; $0.cleanBeforeMs = nil; $0.cleanFrame = nil } }
            w.ring.add(100)
            live(w, hours: 3, each: 20)
            // The resume point is a record's, with its marker (as a resume hint would give): the sim's session needs one.
            let at = w.ring.store.last { $0.ringMs <= counterAtReset + 2 * hour }!
            let marker = Marker(tag: at.tag, ringMs: at.ringMs, bodySha256: KeyHash.sha256Hex(key: at.body, digest: TestSHA256()))
            w.setRing { $0.cursorMs = at.ringMs; $0.marker = marker }
            report(label, w, 1); mainEra()
            for k in 2 ... 4 { live(w, hours: 3, each: 20); report(label, w, k); mainEra() }
            let start = (w.arrivedBatches().first?.session["cursor_start_ms"] as? NSNumber)?.uint64Value
            XCTAssertEqual(start, at.ringMs, label)
            XCTAssertGreaterThanOrEqual(at.ringMs, counterAtReset + 2 * hour - 60_000, label)
            XCTAssertNil(Pkg7Model.cliCleanBound(w), label)
            print("ATTACK migration \(label) order \(order): CLI refuses (the first batch did not read from 0)")
            cliDump(w, label: label, order: order, bound: nil, resetAt: resetAt)
        }
        // z7e (H1, the Project Agent's #3007c930): the own 0x42 in part 2 of a split first fetch, part 2 stored first.
        // The ring sends 9,000 records for the 4,096 asked (only a ring that ignores its cap can: `perFetch` 10,000), so
        // the first fetch splits at 8,000 records. Part 1 is backed off at its first upload, so part 2, with the own 0x42
        // and `cursor_start_ms` 0, is the first batch the server stores. Its smallest record lies over 2 h after the
        // reset, so a bound from it would be over 1 h late. Its `seq` is 1: refused.
        for order in [SimRing.Order.sorted, .filter] {
            let label = "own 0x42 in part 2 of a split first fetch, part 2 stored first"
            let w = world(order, per: 10_000, uptime: 10 * hour)
            let resetAt = w.now, counterAtReset = w.ring.counterNow()
            func mainEra() { w.setRing { $0.clockEpoch = nil; $0.restartSeenMs = nil; $0.restart = nil; $0.cleanBeforeMs = nil; $0.cleanFrame = nil } }
            w.pass(3 * hour)
            w.ring.add(9_000)
            _ = w.session()
            var firstEntry = true
            w.upload { _ in defer { firstEntry = false }; return firstEntry ? .backoff : .done }
            mainEra()
            for k in 2 ... 4 { live(w, hours: 3, each: 20); report(label, w, k); mainEra() }
            let first = w.arrivedBatches().first
            let seq = (first?.session["seq"] as? NSNumber)?.intValue
            let start = (first?.session["cursor_start_ms"] as? NSNumber)?.uint64Value
            let unixS = ((first?.header["clock_set"] as? [String: Any])?["unix_s"] as? NSNumber)?.uint64Value
            let holdsOwn = first?.records.contains { r in
                r.tag == 0x42 && r.body.count >= 4 && UInt64(r.body[0]) | UInt64(r.body[1]) << 8 | UInt64(r.body[2]) << 16 | UInt64(r.body[3]) << 24 == unixS
            } ?? false
            let smallest = first?.records.map(\.ringMs).min() ?? 0
            let bound = Pkg7Model.cliCleanBound(w)
            print("ATTACK migration \(label) order \(order): first stored batch seq \(seq as Any) cursor_start_ms \(start as Any) own 0x42 \(holdsOwn), its smallest record \((Int64(smallest) - Int64(counterAtReset)) / 1000) s after the reset; batches sealed \(w.batches().count), stored \(w.arrivedBatches().count); CLI \(bound.map { "\($0)" } ?? "refuses")")
            XCTAssertEqual(seq, 1, label)
            XCTAssertEqual(start, 0, label)
            XCTAssertTrue(holdsOwn, label)
            XCTAssertGreaterThan(smallest, counterAtReset + 2 * hour, label)
            XCTAssertEqual(w.arrivedBatches().count, w.batches().count, "part 1 is stored later")
            XCTAssertNil(bound, label)
            cliDump(w, label: label, order: order, bound: nil, resetAt: resetAt)
        }
    }

    /// D2 (ruled): two own 0x42s with the header's seconds in the first batch. The bound is the one with the larger
    /// `ring_ms`'s, the earlier of the two, whichever was stored first.
    func testTheCliBoundTakesTheLatestOfTwoMatchingClockRecords() {
        let unixS: UInt64 = 1_800_000_000
        func clock(_ ringMs: UInt64, _ seconds: UInt64) -> RingRecord {
            RingRecord(ringMs: ringMs, tag: 0x42, ctl: 0, body: littleEndianBytes(seconds, count: 4) + [0, 0, 0, 0])
        }
        let header: [String: Any] = ["session": ["cursor_start_ms": 0, "seq": 0], "clock_set": ["unix_s": unixS]]
        let oldest = RingRecord(ringMs: 1_000, tag: 0x60, ctl: 0, body: [0xaa])
        let early = clock(5_000, unixS), late = clock(65_000, unixS), other = clock(90_000, unixS + 1)
        let want = unixS * 1000 - 65_000 + 1_000 - hour
        for pair in [[early, late], [late, early]] {
            XCTAssertEqual(Pkg7Model.cliCleanBound(header: header, records: [oldest] + pair + [other]), want, "\(pair.map(\.ringMs))")
        }
        XCTAssertEqual(Pkg7Model.cliCleanBound(header: header, records: [oldest, early]), want + 60_000)
        XCTAssertNil(Pkg7Model.cliCleanBound(header: header, records: [oldest, other]))
    }

    /// The batches as the server stores them, for the Python CLI's cross-check (cli_bound_check.py); `bound` nil when the
    /// CLI refuses.
    private func cliDump(_ w: DrainWorld, label: String, order: SimRing.Order, bound: UInt64?, resetAt: UInt64) {
        guard let dir = ProcessInfo.processInfo.environment["PKG7_CLI_DUMP"] else { return }
        let batches: [[String: Any]] = w.arrivedBatches().map { b in
            ["header": b.header, "records": b.records.map { r -> [Any] in
                [Int(r.tag), NSNumber(value: r.ringMs), r.body.map { String(format: "%02x", $0) }.joined()] }]
        }
        let obj: [String: Any] = ["label": label, "order": "\(order)", "bound": bound.map { NSNumber(value: $0) } ?? NSNull(),
                                  "resetAt": NSNumber(value: resetAt), "batches": batches]
        let name = "\(dir)/a5-\(label.replacingOccurrences(of: " ", with: "-"))-\(order).json"
        XCTAssertTrue(FileManager.default.createFile(atPath: name, contents: try! JSONSerialization.data(withJSONObject: obj)))
    }

    // MARK: A6, A8, A9

    func testA6TwoRestartsInOneGapAndAStallThenARestart() {
        for order in [SimRing.Order.sorted, .filter] {
            let w = world(order, uptime: 10 * hour)
            Pkg7Model.seed(w)
            w.ring.add(100)
            report("two in one gap", w, 1)
            live(w, hours: 2, each: 20)
            w.ring.reboot()
            live(w, hours: 3, each: 20)
            w.ring.reboot()
            live(w, hours: 2, each: 20)
            for k in 2 ... 5 {
                XCTAssertFalse(report("two in one gap", w, k).pred)
                live(w, hours: 3, each: 20)
            }
        }
        for order in [SimRing.Order.sorted, .filter] {
            let w = world(order, uptime: 10 * hour)
            Pkg7Model.seed(w)
            w.ring.add(100)
            report("stall then restart", w, 1)
            live(w, hours: 1, each: 20)
            w.ring.bootAtMs += 2 * hour
            w.pass(2 * hour)
            live(w, hours: 1, each: 20)
            w.ring.reboot()
            live(w, hours: 2, each: 20)
            for k in 2 ... 8 {
                XCTAssertFalse(report("stall then restart", w, k).pred)
                live(w, hours: 3, each: 20)
            }
        }
    }

    func testA8SessionCutBeforeFinalAfterARestart() {
        for order in [SimRing.Order.sorted, .filter] {
            let w = world(order, uptime: 10 * hour)
            Pkg7Model.seed(w)
            w.ring.add(100)
            report("cut before final", w, 1)
            w.pass(30 * 60_000)
            w.ring.reboot()
            live(w, hours: 12, each: 20)
            w.ring.failWrite = w.ring.writeCalls + 4
            XCTAssertFalse(report("cut before final", w, 2).pred)
            w.ring.failWrite = nil
            for k in 3 ... 4 {
                live(w, hours: 3, each: 20)
                let seen = report("cut before final", w, k)
                XCTAssertFalse(seen.pred); XCTAssertTrue(seen.restartSeen)
            }
        }
    }

    /// T14's missing half: a counter that stands still for 3 h. `restart_seen_ms` set (a 3 h jump), no re-read from 0.
    func testA9AStalledCounter() {
        for order in [SimRing.Order.sorted, .filter, .storageOrder] {
            let w = world(order, uptime: 10 * hour)
            Pkg7Model.seed(w)
            w.ring.add(100)
            report("stall 3 h", w, 1)
            live(w, hours: 1, each: 20)
            w.ring.bootAtMs += 3 * hour
            w.pass(3 * hour)
            live(w, hours: 2, each: 20)
            for k in 2 ... 5 {
                let seen = report("stall 3 h", w, k)
                XCTAssertFalse(seen.pred); XCTAssertTrue(seen.restartSeen)
                XCTAssertFalse(w.ringState.replaying, "a stall re-reads nothing")
                live(w, hours: 3, each: 20)
            }
        }
    }

    /// T21 (mutant N03): the linked restart threshold is the ruled 10 min. Stalls of 9 min (the reference follows, CR4
    /// holds) and of 11 and 50 min (`restart_seen_ms`, no re-read), the monotonic clock linking the readings.
    func testA9TheLinkedThresholdIsTenMinutes() {
        for (minutes, seenWanted) in [(9, false), (11, true), (50, true)] {
            for order in [SimRing.Order.sorted, .filter] {
                let w = world(order, uptime: 10 * hour)
                Pkg7Model.seed(w)
                w.ring.add(100)
                report("stall \(minutes) min", w, 1)
                live(w, hours: 1, each: 20)
                w.ring.bootAtMs += UInt64(minutes) * 60_000
                w.pass(UInt64(minutes) * 60_000)
                live(w, hours: 2, each: 20)
                for k in 2 ... 3 {
                    let seen = report("stall \(minutes) min", w, k)
                    XCTAssertEqual(seen.restartSeen, seenWanted, "T21 \(minutes) min \(order) s\(k)")
                    XCTAssertEqual(seen.pred, !seenWanted, "T21 \(minutes) min \(order) s\(k)")
                    XCTAssertFalse(w.ringState.replaying, "T21: a stall re-reads nothing")
                    live(w, hours: 3, each: 20)
                }
            }
        }
    }

    // MARK: A7, F4: phone clock steps

    /// Steps of the phone's clock at session 3, sessions 3 h apart, the monotonic clock linking them: the step is
    /// measured and taken out, so CR4 holds throughout.
    func testA7ClockStepsLiveness() {
        for (label, step) in [("forward 10 s", Int64(10_000)), ("back 60 s", -60_000), ("back 10 s", -10_000),
                              ("forward 10 min", 600_000), ("back 1 h", -3_600_000), ("forward 3 h", 10_800_000)] {
            let w = world(.sorted, uptime: 40 * hour)
            Pkg7Model.seed(w)
            w.ring.add(100)
            var holds: [Int] = []
            for k in 1 ... 40 {
                if k == 3 { w.phone.offsetMs = step }
                if report("step \(label)", w, k).pred { holds.append(k) }
                live(w, hours: 3, each: 5)
            }
            print("ATTACKSUM step \(label) linked: predicate held in \(holds.count)/40 sessions, first misses \(Array(Set(1 ... 40).subtracting(holds)).sorted().prefix(5))")
            XCTAssertNil(w.ringState.restartSeenMs, label)
            XCTAssertGreaterThanOrEqual(holds.count, 38, label)
            XCTAssertTrue(holds.contains(40), label)
        }
    }

    /// Unlinked (the phone restarted with the step): a +10 s step beyond the 7.2 s tolerance reads as a restart (the kept
    /// cost); within it (+5 s) nothing happens; a 60 s step back freezes the reference until the tolerance reaches it.
    func testA7UnlinkedSteps() {
        for (label, step, comesBack) in [("forward 10 s", Int64(10_000), false), ("forward 5 s", 5_000, true),
                                         ("back 60 s", -60_000, true)] {
            let w = world(.sorted, uptime: 40 * hour)
            Pkg7Model.seed(w)
            w.ring.add(100)
            var holds: [Int] = []
            for k in 1 ... 40 {
                if k == 3 { w.phone.rebootPhone(); w.phone.offsetMs = step }
                if report("unlinked step \(label)", w, k).pred { holds.append(k) }
                live(w, hours: 3, each: 5)
            }
            print("ATTACKSUM step \(label) unlinked: predicate held in \(holds.count)/40 sessions")
            XCTAssertEqual(holds.contains(40), comesBack, label)
        }
    }

    // MARK: A10, T6, F7: the margin

    /// The checker's A10 (a 90 s boot at the pairing, a restart 10 s after session 1, 9 days at 100 ppm fast): refused.
    /// T6a: the same at 500 ppm fast over 6 days (inside the span rule): refused with the 1 h margin; a 60 s margin lets
    /// it pass (the M02 mutant). T6b: inside the design's 200 ppm, with a 100 s phone step back the monotonic clock could
    /// not see (the phone restarted), over 6 days: refused; a 60 s margin lets it pass.
    func testA10AndT6TheCleanMargin() {
        let cases: [(String, Int64, UInt64, Int64)] = [("A10", 100, 9, 0), ("T6a", 500, 6, 0), ("T6b", 200, 6, -100_000)]
        for (label, drift, days, step) in cases {
            for order in [SimRing.Order.sorted, .filter] {
                let w = world(order, uptime: 90_000, drift: drift)
                Pkg7Model.seed(w)
                w.ring.add(20)
                report("margin \(label)", w, 1)
                w.pass(10_000)
                w.ring.reboot()
                for _ in 0 ..< 10 {
                    w.pass(10_000)
                    w.ring.add(1)
                }
                if step != 0 { w.phone.rebootPhone(); w.phone.offsetMs = step }
                for _ in 0 ..< days {
                    w.pass(day)
                    w.ring.add(3)
                }
                XCTAssertFalse(report("margin \(label)", w, 2).pred, label)
            }
        }
    }

    /// T6, the predicate's edges, on a hand-made state.
    func testT6PredicateEdges() {
        let clean: UInt64 = 1_800_000_000_000
        func ring(epochBefore: Int64, atAfter: UInt64 = 0, span: UInt64 = 60_000, cleanMs: UInt64? = clean,
                  seen: UInt64? = nil, replaying: Bool = false) -> RingState {
            var r = newRingState(lastEvidenceMs: clean)
            r.clockEpoch = ClockEpoch(epochMs: Int64(clean) - epochBefore, atMs: clean + atAfter, offsetMs: 0, mono: nil, spanMs: span)
            r.cleanBeforeMs = cleanMs
            r.restartSeenMs = seen
            r.replaying = replaying
            r.resetReadDone = "t6"   // z7e (H3): this read completed
            return r
        }
        // z7f (J1, fix 2): the token its FINAL handed back, and a judgement at that FINAL's monotonic reading.
        let tok = DrainEngine.ResetReadToken(id: "t6", serial: "T6", mono: MonoReading(bootId: "b1", ms: 1_000)), atFinal = tok.mono
        func ok(_ r: RingState, start: UInt64? = nil) -> Bool {
            DrainEngine.resetSafe(ring: r, end: .caughtUp, sessionStartMs: start ?? r.clockEpoch!.atMs, read: .init(fromMs: 0, id: "t6"),
                                  serial: "T6", token: tok, nowMono: atFinal)
        }
        XCTAssertTrue(ok(ring(epochBefore: 61 * 60_000)))
        XCTAssertFalse(ok(ring(epochBefore: 59 * 60_000)))
        XCTAssertFalse(ok(ring(epochBefore: 61 * 60_000, cleanMs: nil)))
        XCTAssertFalse(ok(ring(epochBefore: 61 * 60_000, seen: 1)))
        XCTAssertFalse(ok(ring(epochBefore: 61 * 60_000, replaying: true)))
        XCTAssertFalse(ok(ring(epochBefore: 61 * 60_000), start: clean + 1_001))   // `at_ms` from an earlier session
        XCTAssertTrue(ok(ring(epochBefore: 61 * 60_000, span: 7 * day)))
        XCTAssertFalse(ok(ring(epochBefore: 61 * 60_000, span: 0)))   // z7 (G1): a first link, no comparison
        XCTAssertTrue(ok(ring(epochBefore: 61 * 60_000, span: 1)))
        XCTAssertFalse(ok(ring(epochBefore: 61 * 60_000, span: 7 * day + 1)))
        // The allowance: 10 days after the clean time, 200 ppm is 172.8 s.
        XCTAssertFalse(ok(ring(epochBefore: 3_600_000 + 172_000, atAfter: 10 * day)))
        XCTAssertTrue(ok(ring(epochBefore: 3_600_000 + 173_000, atAfter: 10 * day)))
        XCTAssertFalse(DrainEngine.resetSafe(ring: ring(epochBefore: 61 * 60_000), end: .stoppedShort, sessionStartMs: clean,
                                             read: .init(fromMs: 0, id: "t6"), serial: "T6", token: tok, nowMono: atFinal))
        // z7 (b): the re-read must end at or past the cursor it started from.
        var past = ring(epochBefore: 61 * 60_000)
        past.cursorMs = 5_000
        for (from, held) in [(UInt64(5_000), true), (5_001, false)] {
            XCTAssertEqual(DrainEngine.resetSafe(ring: past, end: .caughtUp, sessionStartMs: clean, read: .init(fromMs: from, id: "t6"),
                                                 serial: "T6", token: tok, nowMono: atFinal), held)
        }
        // This session's epoch, exactly: with a monotonic reading at the session's start, an epoch whose reading is
        // earlier (set by a session less than a second before), of another phone boot, or missing does not count.
        func monoRing(_ mono: MonoReading?) -> RingState {
            var r = ring(epochBefore: 61 * 60_000); r.clockEpoch!.mono = mono; return r
        }
        func okMono(_ r: RingState, _ start: MonoReading?) -> Bool {
            DrainEngine.resetSafe(ring: r, end: .caughtUp, sessionStartMs: clean, sessionStartMono: start, read: .init(fromMs: 0, id: "t6"),
                                  serial: "T6", token: tok, nowMono: atFinal)
        }
        XCTAssertTrue(okMono(monoRing(MonoReading(bootId: "b1", ms: 500)), MonoReading(bootId: "b1", ms: 400)))
        XCTAssertFalse(okMono(monoRing(MonoReading(bootId: "b1", ms: 500)), MonoReading(bootId: "b1", ms: 600)))
        XCTAssertFalse(okMono(monoRing(MonoReading(bootId: "b1", ms: 500)), MonoReading(bootId: "b1", ms: 500)))
        XCTAssertFalse(okMono(monoRing(MonoReading(bootId: "b0", ms: 500)), MonoReading(bootId: "b1", ms: 400)))
        XCTAssertFalse(okMono(monoRing(nil), MonoReading(bootId: "b1", ms: 400)))
        XCTAssertTrue(okMono(monoRing(nil), nil))   // no monotonic clock: the time term alone
        // z7 (G5): a reading at PREP but none at the session's start (a failed read) refuses; no whole-second fallback.
        XCTAssertFalse(okMono(monoRing(MonoReading(bootId: "b1", ms: 500)), nil))
        // z7e (H3): a read whose id is not the completed one (a kept `ResetRead`, or none completed) refuses.
        XCTAssertFalse(DrainEngine.resetSafe(ring: ring(epochBefore: 61 * 60_000), end: .caughtUp, sessionStartMs: clean,
                                             read: .init(fromMs: 0, id: "t5"), serial: "T6", token: tok, nowMono: atFinal))
        var none = ring(epochBefore: 61 * 60_000); none.resetReadDone = nil
        XCTAssertFalse(DrainEngine.resetSafe(ring: none, end: .caughtUp, sessionStartMs: clean, read: .init(fromMs: 0, id: "t6"),
                                             serial: "T6", token: tok, nowMono: atFinal))
        // z7e (H6): the first failing term, one shape each; `resetSafe` is `resetRefusal == nil` by definition.
        func term(_ r: RingState, end: SessionEnd = .caughtUp, start: UInt64 = clean, mono: MonoReading? = nil,
                  read: DrainEngine.ResetRead = .init(fromMs: 0, id: "t6"), token: DrainEngine.ResetReadToken? = tok,
                  nowMono: MonoReading? = atFinal) -> DrainEngine.ResetTerm? {
            let t = DrainEngine.resetRefusal(ring: r, end: end, sessionStartMs: start, sessionStartMono: mono, read: read,
                                             serial: "T6", token: token, nowMono: nowMono)
            XCTAssertEqual(t == nil, DrainEngine.resetSafe(ring: r, end: end, sessionStartMs: start, sessionStartMono: mono,
                                                           read: read, serial: "T6", token: token, nowMono: nowMono))
            return t
        }
        let good = ring(epochBefore: 61 * 60_000)
        XCTAssertNil(term(good))
        XCTAssertEqual(term(ring(epochBefore: 61 * 60_000, replaying: true)), .reReadIncomplete)
        XCTAssertEqual(term(good, read: .init(fromMs: 0, id: "t5")), .reReadIncomplete)
        XCTAssertEqual(term(good, end: .stoppedShort), .stoppedShort)
        // z7f (J1, fix 2): the completing FINAL's token, for this ring, judged within `resetFreshMs` of its monotonic
        // reading, in the same phone boot (T41 runs the shapes on the engine).
        let f = DrainEngine.resetFreshMs
        XCTAssertNil(term(good, nowMono: MonoReading(bootId: "b1", ms: 1_000 + f)))
        XCTAssertEqual(term(good, nowMono: MonoReading(bootId: "b1", ms: 1_001 + f)), .judgedLate)
        XCTAssertEqual(term(good, nowMono: MonoReading(bootId: "b1", ms: 999)), .judgedLate)
        XCTAssertEqual(term(good, nowMono: MonoReading(bootId: "b2", ms: 1_000)), .judgedLate)   // a phone restart
        XCTAssertEqual(term(good, nowMono: nil), .judgedLate)                                   // no reading now
        XCTAssertEqual(term(good, token: nil), .judgedLate)   // no token: the app restarted, another session, no monotonic clock
        XCTAssertEqual(term(good, token: .init(id: "t5", serial: "T6", mono: tok.mono)), .judgedLate)   // another read's token
        XCTAssertEqual(term(good, token: .init(id: "t6", serial: "T7", mono: tok.mono)), .judgedLate)   // another ring's (#b232f402)
        XCTAssertEqual(term(good, read: .init(fromMs: 0, id: "t5"), token: .init(id: "t5", serial: "T6", mono: tok.mono)),
                       .reReadIncomplete)   // the id term comes first; the token must also match `reset_read_done`
        XCTAssertEqual(term(ring(epochBefore: 61 * 60_000, seen: 1)), .restart)
        XCTAssertEqual(term(past, read: .init(fromMs: 5_001, id: "t6")), .syncAgain)
        XCTAssertEqual(term(ring(epochBefore: 61 * 60_000, cleanMs: nil)), .noCleanTime)
        var noEpoch = good; noEpoch.clockEpoch = nil
        XCTAssertEqual(term(noEpoch), .syncAgain)
        XCTAssertEqual(term(good, start: clean + 1_001), .syncAgain)
        var frozen = good; frozen.frozenSinceMs = clean
        XCTAssertEqual(term(frozen, start: clean + 1_001), .frozen)
        XCTAssertEqual(term(ring(epochBefore: 61 * 60_000, span: 0)), .firstLink)
        XCTAssertEqual(term(ring(epochBefore: 61 * 60_000, span: 7 * day + 1)), .syncAgain)
        var ahead = good; ahead.restart = RestartNote(oldTopMs: 1, crossoverDone: false, counterBack: true, ahead: true)
        XCTAssertEqual(term(ahead), .aheadNote)
        var back = good; back.restart = RestartNote(oldTopMs: 1, crossoverDone: false, counterBack: true)
        XCTAssertEqual(term(back), .restart)
        back.restart!.crossoverDone = true
        XCTAssertNil(term(back))
        XCTAssertEqual(term(monoRing(MonoReading(bootId: "b1", ms: 500)), mono: MonoReading(bootId: "b1", ms: 600)), .syncAgain)
        XCTAssertEqual(term(monoRing(MonoReading(bootId: "b1", ms: 500))), .syncAgain)
        XCTAssertEqual(term(ring(epochBefore: 59 * 60_000)), .cleanTerm)
    }

    // MARK: rule CLEAN's helpers

    func testAdoptedCleanBefore() {
        let v: UInt64 = 1_800_000_000_000, server: UInt64 = 1_800_100_000_000
        XCTAssertEqual(DrainEngine.adoptedCleanBefore(serverValueMs: v, serverNowMs: server, phoneNowMs: server + 300_000), v - 600_000)
        XCTAssertEqual(DrainEngine.adoptedCleanBefore(serverValueMs: v, serverNowMs: server, phoneNowMs: server - 300_000), v - 600_000)
        XCTAssertNil(DrainEngine.adoptedCleanBefore(serverValueMs: v, serverNowMs: server, phoneNowMs: server + 300_001))
        XCTAssertNil(DrainEngine.adoptedCleanBefore(serverValueMs: v, serverNowMs: server, phoneNowMs: server - 300_001))
        XCTAssertNil(DrainEngine.adoptedCleanBefore(serverValueMs: nil, serverNowMs: server, phoneNowMs: server))
        XCTAssertNil(DrainEngine.adoptedCleanBefore(serverValueMs: v, serverNowMs: nil, phoneNowMs: server))
    }

    func testReportableCleanBefore() {
        let snap: UInt64 = 1_800_000_000_000
        let a = MonoReading(bootId: "b1", ms: 5_000)
        func mono(_ ms: UInt64, _ boot: String = "b1") -> MonoReading { MonoReading(bootId: boot, ms: ms) }
        XCTAssertEqual(DrainEngine.reportableCleanBefore(snapshotMs: snap, snapshotMono: a, nowMs: snap + 60_000, nowMono: mono(65_000)), snap)
        XCTAssertEqual(DrainEngine.reportableCleanBefore(snapshotMs: snap, snapshotMono: a, nowMs: snap + 62_000, nowMono: mono(65_000)), snap)
        XCTAssertNil(DrainEngine.reportableCleanBefore(snapshotMs: snap, snapshotMono: a, nowMs: snap + 62_001, nowMono: mono(65_000)))
        XCTAssertNil(DrainEngine.reportableCleanBefore(snapshotMs: snap, snapshotMono: a, nowMs: snap + 57_999, nowMono: mono(65_000)))
        XCTAssertNil(DrainEngine.reportableCleanBefore(snapshotMs: snap, snapshotMono: a, nowMs: snap + 60_000, nowMono: mono(65_000, "b2")))
        XCTAssertNil(DrainEngine.reportableCleanBefore(snapshotMs: snap, snapshotMono: nil, nowMs: snap + 60_000, nowMono: mono(65_000)))
        XCTAssertNil(DrainEngine.reportableCleanBefore(snapshotMs: snap, snapshotMono: a, nowMs: snap + 60_000, nowMono: nil))
    }

    // MARK: RA6/RA7 per field (the model's take-over functions are the design's rules)

    /// A take-over on this phone (RA6 keeps an existing entry's other fields) keeps every PKG-7 field, so CR4 comes back
    /// after the re-read from 0; on a new phone the entry starts with no chain and the adopted clean time.
    func testTakeOverFields() {
        let w = world(.sorted, uptime: 40 * hour)
        Pkg7Model.seed(w)
        let value = Pkg7Model.serverValue(w)
        w.ring.add(100)
        XCTAssertTrue(report("take-over same phone", w, 1).pred)
        let before = w.ringState
        Pkg7Model.takeOverSamePhone(w)
        XCTAssertEqual(w.ringState.clockEpoch, before.clockEpoch)
        XCTAssertEqual(w.ringState.cleanBeforeMs, before.cleanBeforeMs)
        XCTAssertNil(w.ringState.restartSeenMs)
        live(w, hours: 3, each: 20)
        XCTAssertTrue(report("take-over same phone", w, 2).pred)
        Pkg7Model.takeOverNewPhone(w, serverValue: value, skewMs: 0)
        XCTAssertNil(w.ringState.clockEpoch)
        XCTAssertEqual(w.ringState.cleanBeforeMs, value.map { $0 - 600_000 })
        live(w, hours: 3, each: 20)
        XCTAssertFalse(report("take-over new phone", w, 3).pred, "z7 (G1): the new entry's first link")
        live(w, hours: 3, each: 20)
        XCTAssertTrue(report("take-over new phone", w, 4).pred, "the lost-phone row: CR4 after a take-over, the second session")
    }

    // MARK: T3, F8: the first own 0x42 kept

    /// The session's own 0x42 arrives in fetch 1, and a corrupt copy of it beside the true one:
    /// - "far, fetch 2": 115 days ahead at the end of fetch 2, which a later fetch does not find again (rolled back);
    /// - "3 min, same fetch": 3 min ahead, after the true one in fetch 1 (a "last copy of the fetch" rule keeps it);
    /// - "3 min, later fetches": 3 min ahead, first in every later fetch, not rolled back (the checker's F8 case: a
    ///   "last fetch wins" rule keeps it).
    /// FINAL's epoch is the true one (an epoch 3 min early would follow, linked), and the next session sees nothing.
    func testT3TheFirstOwnCopyKept() {
        let shapes: [(String, UInt64)] = [("far, fetch 2", 10_000_000_000), ("3 min, same fetch", 180_000),
                                          ("3 min, later fetches", 180_000)]
        for order in [SimRing.Order.sorted, .filter] {
            for (shape, shift) in shapes {
                let w = world(order, uptime: 40 * hour)
                Pkg7Model.seed(w)
                w.ring.add(100)
                report("T3", w, 1)
                live(w, hours: 3, each: 20)
                let fetchesBefore = w.ring.fetchStarts.count
                let ring = w.ring
                ring.fetchMode = { k, start in
                    guard let own = ring.store.last(where: { $0.tag == 0x42 }) else { return .normal }
                    let recs = ring.selected(from: start)
                    let copy = SimRing.Stored(ringMs: own.ringMs + shift, tag: own.tag, uid: own.uid, body: own.body)
                    let all: [SimRing.Stored]
                    switch shape {
                    case "far, fetch 2": guard k == fetchesBefore + 2 else { return .normal }; all = recs + [copy]
                    case "3 min, same fetch": guard k == fetchesBefore + 1 else { return .normal }; all = recs + [copy]
                    default: guard k >= fetchesBefore + 2 else { return .normal }; all = [copy] + recs
                    }
                    let c = all.count
                    return .notifications(SimRing.chunks(all, size: ring.chunkBytes)
                                          + [[0x2f, 0x0a, 0x42, UInt8(c & 0xff), UInt8(c >> 8 & 0xff), 100, 0, 0, 0, 0, 0x00, 0x00]])
                }
                let phoneAt = w.phone.nowMs() / 1000 * 1000
                let counterAt = w.ring.counterNow()
                report("T3 \(shape)", w, 2)
                ring.fetchMode = { _, _ in .normal }
                guard let epoch = w.ringState.clockEpoch else { XCTFail("order \(order) \(shape): no epoch"); continue }
                // The own 0x42's epoch: within the session's few seconds of the true one.
                XCTAssertLessThan(abs(epoch.epochMs - (Int64(phoneAt) - Int64(counterAt))), 10_000, "order \(order) \(shape)")
                live(w, hours: 3, each: 20)
                let s3 = report("T3 \(shape)", w, 3)
                XCTAssertFalse(s3.restartSeen, shape); XCTAssertTrue(s3.pred, shape)
            }
        }
    }

    // MARK: re-anchor (the Project Agent's #faf77f1b): the way out of a sticky restart_seen_ms

    /// `DrainEngine.reanchor` after a false restart (an unlinked +10 s step): CR4 holds again from the next session. After
    /// a real restart (A3's "within 30 s" shape, linked and unlinked, the phone's clock set right again before the
    /// re-anchor): CR4 stays refused in every session, with no violation. A counter that went back is never re-anchored.
    func testReanchorClearsAFalseRestartOnly() {
        func reanchor(_ w: DrainWorld, _ server: UInt64?) -> Bool {
            let phoneNow = w.phone.nowMs(), serverNow = w.now, mono = w.phone.monotonic()
            var done = false
            w.setRing { done = DrainEngine.reanchor(&$0, serverValueMs: server, serverNowMs: serverNow, phoneNowMs: phoneNow, mono: mono) }
            return done
        }
        // A false restart.
        let w = world(.sorted, uptime: 40 * hour)
        Pkg7Model.seed(w)
        let server = Pkg7Model.serverValue(w)
        w.ring.add(100)
        var holds: [Int] = []
        for k in 1 ... 40 {
            if k == 3 { w.phone.rebootPhone(); w.phone.offsetMs = 10_000 }
            if k == 10 { XCTAssertTrue(w.ringState.restartSeenMs != nil); XCTAssertTrue(reanchor(w, server)) }
            if report("reanchor after a false restart", w, k).pred { holds.append(k) }
            live(w, hours: 3, each: 5)
        }
        print("ATTACKSUM reanchor after a false restart (unlinked +10 s at s3, re-anchored before s10): holds \(holds)")
        XCTAssertEqual(Array(holds.drop { $0 < 10 }), Array(11 ... 40), "z7 (G1): s10 is a first link")
        // A real restart hidden but for 30 s.
        let life: Int64 = 10 * 3_600_000 + 30 * 60_000
        for linked in [true, false] {
            for order in [SimRing.Order.sorted, .filter] {
                let w = world(order, uptime: 10 * hour)
                Pkg7Model.seed(w)
                let server = Pkg7Model.serverValue(w)
                w.ring.add(100)
                report("reanchor real restart linked \(linked)", w, 1)
                w.pass(30 * 60_000)
                w.ring.reboot()
                live(w, hours: 12, each: 20)
                if !linked { w.phone.rebootPhone() }
                w.phone.offsetMs = -(life - 30_000)
                XCTAssertFalse(report("reanchor real restart linked \(linked)", w, 2).pred)
                XCTAssertTrue(w.ringState.restartSeenMs != nil)
                XCTAssertFalse(reanchor(w, server), "the phone is 10 h off the server: nothing adopted")
                w.phone.offsetMs = 0
                XCTAssertTrue(reanchor(w, server))
                var held = 0
                for k in 3 ... 20 {
                    live(w, hours: 3, each: 20)
                    if report("reanchor real restart linked \(linked)", w, k).pred { held += 1 }
                }
                print("ATTACKSUM reanchor after a real restart linked \(linked) order \(order): held \(held)/18")
                XCTAssertEqual(held, 0)
            }
        }
        // A counter that went back: proven, never re-anchored.
        let b = world(.sorted, uptime: 10 * hour)
        Pkg7Model.seed(b)
        b.ring.add(100)
        report("reanchor counter back", b, 1)
        b.ring.reboot()
        live(b, hours: 1, each: 20)
        report("reanchor counter back", b, 2)
        XCTAssertEqual(b.ringState.restart?.counterBack, true)
        XCTAssertFalse(reanchor(b, Pkg7Model.serverValue(b) ?? b.ringState.cleanBeforeMs))
    }

    /// Re-anchor's guards on a hand-made state: each refuses with nothing changed; when all pass, the chain and the mark
    /// go, and the server's value less 10 min is adopted with this moment's frame.
    func testReanchorGuards() {
        let now: UInt64 = 1_800_000_000_000
        let m = MonoReading(bootId: "b1", ms: 5_000)
        func marked() -> RingState {
            var r = newRingState(lastEvidenceMs: now)
            r.clockEpoch = ClockEpoch(epochMs: 1, atMs: now - 3_600_000, offsetMs: 0, mono: m, spanMs: 0)
            r.cleanBeforeMs = now - 86_400_000
            r.restartSeenMs = now - 600_000
            r.restart = RestartNote(oldTopMs: 1, crossoverDone: false, counterBack: false)
            return r
        }
        func tap(_ r: inout RingState, server: UInt64? = now - 86_400_000, serverNow: UInt64? = now,
                 phone: UInt64 = now, mono: MonoReading? = MonoReading(bootId: "b1", ms: 9_000)) -> Bool {
            DrainEngine.reanchor(&r, serverValueMs: server, serverNowMs: serverNow, phoneNowMs: phone, mono: mono)
        }
        let refusals: [(String, (inout RingState) -> Bool)] = [
            ("no mark", { $0.restartSeenMs = nil; return tap(&$0) }),
            ("counter went back", { $0.restart?.counterBack = true; return tap(&$0) }),
            ("a re-read under way", { $0.replaying = true; return tap(&$0) }),
            ("no monotonic clock", { tap(&$0, mono: nil) }),
            ("no server clean time", { tap(&$0, server: nil) }),
            ("no server time", { tap(&$0, serverNow: nil) }),
            ("phone 5 min + 1 ms ahead", { tap(&$0, phone: now + 300_001) }),
        ]
        for (label, attempt) in refusals {
            var r = marked()
            let ok = attempt(&r)
            XCTAssertFalse(ok, label)
            var expected = marked()
            if label == "no mark" { expected.restartSeenMs = nil }
            if label == "counter went back" { expected.restart?.counterBack = true }
            if label == "a re-read under way" { expected.replaying = true }
            XCTAssertEqual(r.clockEpoch, expected.clockEpoch, label)
            XCTAssertEqual(r.cleanBeforeMs, expected.cleanBeforeMs, label)
            XCTAssertEqual(r.restartSeenMs, expected.restartSeenMs, label)
        }
        var r = marked()
        XCTAssertTrue(tap(&r, phone: now + 300_000))
        XCTAssertNil(r.clockEpoch)
        XCTAssertNil(r.restartSeenMs)
        XCTAssertEqual(r.cleanBeforeMs, now - 86_400_000 - 600_000)
        XCTAssertEqual(r.cleanFrame, PhoneReading(wallMs: now + 300_000, mono: MonoReading(bootId: "b1", ms: 9_000)))
        XCTAssertEqual(r.restart, marked().restart, "the recovery note stays")
    }

    // MARK: A12 (the checker's G1, z7): a first link trusts one own 0x42

    /// The next session's fetch 1 delivers this session's own 0x42 with its ring_ms `shiftMs` too high (a transit
    /// corruption of the time field; the seconds it carries are intact, so it is "own"). "copy first": a damaged copy
    /// before the true one (F8 keeps the first); "in place": the one delivery is damaged. The checker's source.
    private func corruptOwnInFetch1(_ w: DrainWorld, shiftMs: UInt64, inPlace: Bool = false, lowerMs: UInt64 = 0) {
        let ring = w.ring
        let first = ring.fetchStarts.count + 1
        ring.fetchMode = { k, start in
            guard k == first, let own = ring.store.last(where: { $0.tag == 0x42 }) else { return .normal }
            let all = ring.available(from: start)
            let recs = Array(all.prefix(ring.perFetch))
            let left = UInt32(clamping: (all.count - recs.count) * 16)
            let copy = SimRing.Stored(ringMs: own.ringMs + shiftMs - lowerMs, tag: own.tag, uid: own.uid, body: own.body)
            if inPlace, !recs.contains(where: { $0.uid == own.uid }) { return .normal }
            let sent = inPlace ? recs.map { $0.uid == own.uid ? copy : $0 } : [copy] + recs
            let c = sent.count
            return .notifications(SimRing.chunks(sent, size: ring.chunkBytes)
                                  + [[0x2f, 0x0a, 0x42, UInt8(c & 0xff), UInt8(c >> 8 & 0xff), 100,
                                      UInt8(left & 0xff), UInt8(left >> 8 & 0xff), UInt8(left >> 16 & 0xff), UInt8(left >> 24 & 0xff), 0x00, 0x00]])
        }
    }

    private func reanchorTap(_ w: DrainWorld, _ server: UInt64?) -> Bool {
        let phoneNow = w.phone.nowMs(), serverNow = w.now, mono = w.phone.monotonic()
        var done = false
        w.setRing { done = DrainEngine.reanchor(&$0, serverValueMs: server, serverNowMs: serverNow, phoneNowMs: phoneNow, mono: mono) }
        return done
    }

    /// A real restart whose new counter passes the old reference's before the next session (L1), marked by the 10-min
    /// rule; the owner re-anchors. The next FINAL is a first link: its own 0x42 arrives +2 h or +10 h. z6 admitted CR4
    /// there (VIOL, 40-43 records below the cursor); with `span_ms > 0` that session is refused and the next one sees
    /// the counter go back. Control: shift 0. Every session asserts no violation.
    func testA12FirstLinkAfterAReanchor() {
        for (shift, inPlace, tail) in [(UInt64(0), false, 0), (10 * hour, false, 0), (10 * hour, true, 0), (2 * hour, true, 0),
                                       (UInt64(0), true, 3), (10 * hour, true, 3), (2 * hour, true, 3)] {
            for order in [SimRing.Order.sorted, .filter] {
                let name = "A12 re-anchor shift \(shift / hour)h\(inPlace ? " in place" : " copy first") tail \(tail)"
                let w = world(order, uptime: 2 * hour)
                if tail > 0 { w.ring.tailPerFlush = tail }
                Pkg7Model.seed(w)
                let server = Pkg7Model.serverValue(w)
                w.ring.add(100)
                report(name, w, 1)
                w.pass(30 * 60_000)
                w.ring.reboot()
                live(w, hours: 3, each: 20)
                report(name, w, 2)
                XCTAssertTrue(reanchorTap(w, server), name)
                live(w, hours: 1, each: 20)
                if shift > 0 { corruptOwnInFetch1(w, shiftMs: shift, inPlace: inPlace) }
                XCTAssertFalse(report(name, w, 3).pred, "\(name): a first link")
                w.ring.fetchMode = { _, _ in .normal }
                live(w, hours: 3, each: 20)
                XCTAssertFalse(report(name, w, 4).pred, name)
            }
        }
    }

    /// The migration (section 4.2): a restart under main, then the adoption of the server's clean time clears the chain
    /// and keeps the cursor. The next FINAL is a first link with its own 0x42 +10 h in place (tail 3). Control: shift 0.
    func testA12FirstLinkAfterTheMigration() {
        for shift: UInt64 in [0, 10 * hour] {
            for order in [SimRing.Order.sorted, .filter] {
                let name = "A12 migration shift \(shift / hour)h in place tail 3"
                let w = world(order, uptime: 2 * hour)
                w.ring.tailPerFlush = 3
                let resetAt = w.now
                func mainEra() { w.setRing { $0.clockEpoch = nil; $0.restartSeenMs = nil; $0.restart = nil; $0.cleanBeforeMs = nil; $0.cleanFrame = nil } }
                w.ring.add(100)
                report(name, w, 1); mainEra()   // the main era: no PKG-7 fields
                w.pass(30 * 60_000)
                w.ring.reboot()
                live(w, hours: 3, each: 20)
                report(name, w, 2); mainEra()
                let phoneNow = w.phone.nowMs(), mono = w.phone.monotonic(), serverNow = w.now
                var adopted = false
                w.setRing { adopted = DrainEngine.adoptCleanBefore(&$0, serverValueMs: resetAt, serverNowMs: serverNow, phoneNowMs: phoneNow, mono: mono) }
                XCTAssertTrue(adopted, name)
                live(w, hours: 1, each: 20)
                if shift > 0 { corruptOwnInFetch1(w, shiftMs: shift, inPlace: true) }
                XCTAssertFalse(report(name, w, 3).pred, "\(name): a first link")
                w.ring.fetchMode = { _, _ in .normal }
                live(w, hours: 3, each: 20)
                report(name, w, 4)
            }
        }
    }

    /// A new phone's take-over (RA6's new entry reads from 0 and adopts the server's clean time) on a ring that
    /// restarted after the reset, 32 records a fetch; its first FINAL is a first link with a +20 h copy first. Sorted
    /// order only: in filter order the new boot's own 0x42 is shadowed at cursor 0, so the injection delivers what the
    /// ring would not (the checker's artefact, pkg7-check-z6.md part D).
    func testA12FirstLinkAfterATakeOver() {
        for shift: UInt64 in [0, 20 * hour] {
            let name = "A12 take-over shift \(shift / hour)h"
            let w = world(.sorted, per: 32, uptime: 40 * hour)
            Pkg7Model.seed(w)
            let server = Pkg7Model.serverValue(w)
            w.ring.add(100)
            report(name, w, 1)
            w.pass(30 * 60_000)
            w.ring.reboot()
            live(w, hours: 12, each: 20)
            Pkg7Model.takeOverNewPhone(w, serverValue: server, skewMs: 0)
            XCTAssertNotNil(w.ringState.cleanBeforeMs, name)
            if shift > 0 { corruptOwnInFetch1(w, shiftMs: shift) }
            XCTAssertFalse(report(name, w, 2).pred, "\(name): a first link")
            w.ring.fetchMode = { _, _ in .normal }
            live(w, hours: 3, each: 20)
            report(name, w, 3)
        }
    }

    // MARK: A13 (the checker's G2, z7): a new phone's take-over during a pending crossover

    /// A restart proven with the counter back leaves `restart` pending (E2 re-reads from 0 once the counter passes the
    /// old top). A new phone's entry starts with no note; its read from 0 puts the cursor (sorted order) on the old top.
    /// z6 left 108 records below it for good. z7's first-link rule notes the restart again from the cursor above the
    /// counter, so E2 re-reads at the crossover: nothing is left at the end, in any mode or order. Controls: no
    /// take-over; the same phone (the entry kept).
    func testA13TakeOverKeepsAPendingCrossover() {
        for mode in ["none", "same phone", "new phone"] {
            for order in [SimRing.Order.sorted, .filter] {
                let name = "A13 take-over \(mode) during a pending crossover"
                let w = world(order, uptime: 30 * hour)
                Pkg7Model.seed(w)
                let server = Pkg7Model.serverValue(w)
                w.ring.add(100)
                report(name, w, 1)
                w.pass(30 * 60_000)
                w.ring.reboot()
                live(w, hours: 3, each: 20)
                report(name, w, 2)
                XCTAssertEqual(w.ringState.restart?.counterBack, true, name)
                if mode == "new phone" { Pkg7Model.takeOverNewPhone(w, serverValue: server, skewMs: 0) }
                if mode == "same phone" { Pkg7Model.takeOverSamePhone(w) }
                var marked = false, last = Seen(pred: false, unsealed: -1, restartSeen: false)
                for k in 3 ..< 20 {
                    last = report(name, w, k)
                    if last.lines.contains(where: { $0.contains("above the counter at a first link") }) { marked = true }
                    XCTAssertFalse(last.pred, "\(name) s\(k)")
                    live(w, hours: 3, each: 20)
                }
                XCTAssertEqual(last.unsealed, 0, "\(name) order \(order): nothing left at s19")
                XCTAssertEqual(marked, mode == "new phone" && order == .sorted, "\(name) order \(order): the first-link note")
            }
        }
    }

    /// The first-link rule marks nothing on a ring that did not restart: a new phone's take-over (sorted, 32 and 4096 a
    /// fetch, the flush tail of 3 written during the session), a re-anchor after a false restart, the migration, and a
    /// take-over whose session ends on a last record corrupted in transit (WP-D: 3 min and 115 days ahead, accepted, an
    /// unconfirmed marker). CR4 holds again from the second session after the first link.
    /// z7 (G2), the bound's two guards. (1) The session's own records: a take-over's first session that runs long (its
    /// fetches spaced 1 s a chunk) confirms tail records written well after its own 0x42; the bound counts the session's
    /// time since that record, so they mark nothing (mutant Z04 drops that time). (2) An unconfirmed marker: the session
    /// yields (the background time ran out) right after the closing tail fetch, whose last record came 180 s ahead in
    /// transit; FINAL then still holds that fetch's marker unconfirmed, and the cursor before it counts (mutant Z05 takes
    /// the state's cursor). Neither marks a restart, and CR4 comes back.
    func testG2TheSessionsOwnRecordsAndAnUnconfirmedMarker() {
        func noMark(_ name: String, _ w: DrainWorld, _ k: Int, finishSoon: @escaping @Sendable () -> Bool = { false },
                    file: StaticString = #filePath, line: UInt = #line) -> Seen {
            let seen = report(name, w, k, finishSoon: finishSoon)
            XCTAssertFalse(seen.lines.contains { $0.contains("above the counter") }, "\(name) s\(k)", file: file, line: line)
            XCTAssertNil(w.ringState.restartSeenMs, "\(name) s\(k)", file: file, line: line)
            return seen
        }
        for per in [32, 4096] {
            let name = "G2 a long first-link session per \(per)"
            let w = world(.sorted, per: per, uptime: 40 * hour)
            w.ring.tailPerFlush = 3
            Pkg7Model.seed(w)
            let server = Pkg7Model.serverValue(w)
            w.ring.add(300)
            _ = noMark(name, w, 1)
            live(w, hours: 3, each: 20)
            Pkg7Model.takeOverNewPhone(w, serverValue: server, skewMs: 0)
            w.ring.fetchMode = { _, _ in .slow(ms: 1_000) }
            _ = noMark(name, w, 2)
            w.ring.fetchMode = { _, _ in .normal }
            let own = w.ring.store.last(where: { $0.tag == 0x42 })!.ringMs
            let above = Int64(w.ringState.cursorMs) - Int64(own)
            print("ATTACK \(name): end \(w.lastEnd.map { "\($0)" } ?? "-"), the confirmed cursor \(above) ms above the own 0x42 at the first link")
            XCTAssertGreaterThan(above, 10_000, "\(name): the session's own records lie twice the tolerance above it or more")
            var holds: [Int] = []
            for k in 3 ... 6 {
                live(w, hours: 3, each: 20)
                if noMark(name, w, k).pred { holds.append(k) }
            }
            print("ATTACKSUM \(name): holds \(holds)")
            XCTAssertTrue(holds.contains(6), name)
        }
        for per in [32, 4096] {
            let name = "G2 a first link that yields after a tail record 180 s ahead in transit per \(per)"
            let w = world(.sorted, per: per, uptime: 40 * hour)
            w.ring.tailPerFlush = 3
            Pkg7Model.seed(w)
            let server = Pkg7Model.serverValue(w)
            w.ring.add(100)
            _ = noMark(name, w, 1)
            live(w, hours: 3, each: 20)
            Pkg7Model.takeOverNewPhone(w, serverValue: server, skewMs: 0)
            let ring = w.ring
            let served = ResultBox<Bool>()
            ring.fetchMode = { _, start in
                var recs = ring.selected(from: start)
                guard let own = ring.store.last(where: { $0.tag == 0x42 }), !recs.isEmpty,
                      recs.allSatisfy({ $0.ringMs > own.ringMs }) else { return .normal }
                let r = recs[recs.count - 1]
                recs[recs.count - 1] = SimRing.Stored(ringMs: r.ringMs + 180_000, tag: r.tag, uid: r.uid, body: r.body)
                served.set(true)
                let c = recs.count
                return .notifications(SimRing.chunks(recs, size: ring.chunkBytes) + [[0x2f, 0x0a, 0x42, UInt8(c & 0xff), UInt8(c >> 8 & 0xff), 100, 0, 0, 0, 0, 0x00, 0x00]])
            }
            _ = noMark(name, w, 2, finishSoon: { served.value == true })
            ring.fetchMode = { _, _ in .normal }
            let own = ring.store.last(where: { $0.tag == 0x42 })!.ringMs
            let above = Int64(w.ringState.cursorMs) - Int64(own)
            print("ATTACK \(name): end \(w.lastEnd.map { "\($0)" } ?? "-"), the state's cursor \(above) ms above the own 0x42, epoch \(w.ringState.clockEpoch != nil)")
            XCTAssertEqual(w.lastEnd, .expiry, "\(name): the session yielded")
            XCTAssertNotNil(w.ringState.clockEpoch, "\(name): the yielding FINAL linked")
            XCTAssertGreaterThan(above, 170_000, "\(name): the unconfirmed marker is the state's cursor")
            var holds: [Int] = []
            for k in 3 ... 6 {
                live(w, hours: 3, each: 20)
                if noMark(name, w, k).pred { holds.append(k) }
            }
            print("ATTACKSUM \(name): holds \(holds)")
            XCTAssertTrue(holds.contains(6), name)
        }
    }

    /// z7 (G2 and the Project Agent's #e759ca13): a record the ring stored with a time above its counter (a ring fault,
    /// under WP-D's 180 days). In sorted order it becomes the cursor, and what the ring writes below it until its counter
    /// passes it is not read by the next fetches.
    /// - At a first link (a take-over), G2's note cannot tell it from an older boot's records: a restart is marked, CR4
    ///   is refused for the pairing, and re-anchor refuses too (the note says the counter went back). Nothing is lost.
    /// - At any other link, FINAL notes the cursor above the counter's reach (no restart): CR4 waits while the note is
    ///   pending, and E2 re-reads from 0 once the counter passed the record. Nothing is lost, CR4 never holds over an
    ///   unread record, and it comes back after the re-read. Without the CR4 term (mutant Z06) or the note (Z07), CR4
    ///   holds over the stranded records (z6's and the first z7's residual).
    func testG2AStoredCorruptRecordIsTheKeptCost() {
        for shift: UInt64 in [10 * 60_000, 2 * hour, 10 * hour] {
            for takeOver in [true, false] {
                for order in takeOver ? [SimRing.Order.sorted] : [.sorted, .filter] {
                    let name = "G2 a record stored \(shift / 60_000) min ahead, take-over \(takeOver)"
                    let w = world(order, uptime: 40 * hour)
                    Pkg7Model.seed(w)
                    let server = Pkg7Model.serverValue(w)
                    w.ring.add(100)
                    report(name, w, 1)
                    live(w, hours: 3, each: 20)
                    w.ring.addStored(ringMs: w.ring.counterNow() + shift)
                    if takeOver { Pkg7Model.takeOverNewPhone(w, serverValue: server, skewMs: 0) }
                    let s2 = report(name, w, 2)
                    let noted = s2.lines.contains { $0.contains("above the counter") }
                    XCTAssertEqual(w.ringState.restartSeenMs != nil, takeOver, name)
                    if takeOver || order == .sorted { XCTAssertTrue(noted, "\(name) \(order): the note at s2") }
                    var holds: [Int] = [], viol: [Int] = []
                    var last = s2
                    if s2.pred { holds.append(2) }
                    if s2.pred && s2.unsealed > 0 { viol.append(2) }
                    for k in 3 ... 8 {
                        live(w, hours: 3, each: 20)
                        last = report(name, w, k)
                        if last.pred { holds.append(k) }
                        if last.pred && last.unsealed > 0 { viol.append(k) }
                    }
                    let tapped = takeOver ? reanchorTap(w, server) : false
                    print("ATTACKSUM \(name) order \(order): note \(noted), holds \(holds), violating \(viol), unsealed at s8 \(last.unsealed), re-anchor \(tapped)")
                    XCTAssertEqual(viol, [], "\(name) \(order): CR4 never holds over an unread record")
                    XCTAssertEqual(last.unsealed, 0, "\(name) \(order): nothing lost")
                    if takeOver {
                        XCTAssertEqual(holds, [], name)
                        XCTAssertFalse(tapped, "\(name): re-anchor refuses a counter that went back")
                    } else {
                        XCTAssertTrue(holds.contains(8), "\(name) \(order): CR4 comes back")
                        XCTAssertNil(w.ringState.restartSeenMs, "\(name) \(order): no restart marked")
                    }
                }
            }
        }
    }

    /// z7 (#e759ca13; model seed 30's shape under `WP5B_AHEAD=1`): the session that delivers the stored record has no own
    /// 0x42 of its own (this ring did not log the clock then), and the next sessions' own 0x42s lie below the cursor, so a
    /// sorted fetch never delivers them until the counter passes the record. FINAL then takes the counter from the
    /// chain's latest own 0x42 over the monotonic clock: the note comes all the same, CR4 never holds over the records
    /// written below the stored one, and the re-read from 0 reads them. With the check run only on a session's own 0x42
    /// (mutant Z08) the note never comes and CR4 holds over them.
    func testAStoredRecordHidesTheOwnClockRecord() {
        for order in [SimRing.Order.sorted, .filter] {
            let name = "a stored record hides the own 0x42"
            let w = world(order, uptime: 40 * hour)
            Pkg7Model.seed(w)
            w.ring.add(100)
            report(name, w, 1)
            live(w, hours: 3, each: 20)
            w.ring.addStored(ringMs: w.ring.counterNow() + 2 * hour)
            w.ring.logsClock = { _ in false }
            var all = [report(name, w, 2)]
            w.ring.logsClock = { _ in true }
            for k in 3 ... 6 {   // every 30 min while the record lies ahead
                w.pass(30 * 60_000)
                w.ring.add(10)
                all.append(report(name, w, k))
            }
            for k in 7 ... 10 {
                live(w, hours: 3, each: 20)
                all.append(report(name, w, k))
            }
            let noted = all.contains { $0.lines.contains { $0.contains("ahead: the cursor lies") } }
            let holds = all.indices.filter { all[$0].pred }.map { $0 + 2 }
            print("ATTACKSUM \(name) order \(order): note \(noted), holds \(holds), unsealed at s10 \(all.last!.unsealed)")
            XCTAssertEqual(all.last!.unsealed, 0, "\(name) \(order): nothing lost")
            XCTAssertNil(w.ringState.restartSeenMs, "\(name) \(order): no restart marked")
            XCTAssertTrue(holds.contains(10), "\(name) \(order): CR4 comes back")
            if order == .sorted { XCTAssertTrue(noted, "\(name): the note") }
        }
    }

    /// z7 (b), model seed 341's shape: a record stored ahead by less than the reach's own uncertainty (10 s, with the
    /// chain's latest own 0x42 a day old: 5 s + 17 s), so no note comes (residual (a)), and the ring writes three records
    /// below it right after the session that made it the cursor. The next session's terms hold over them (the pre-check
    /// VIOL, pinned); CR4's own re-read from 0 reads them, and CR4 holds with nothing unread. Without the re-read (mutant
    /// Z09) CR4 holds over them. Storage order delivers them anyway (control).
    func testB341ARecordStoredAheadWithinTheReachUncertainty() {
        for order in [SimRing.Order.sorted, .filter, .storageOrder] {
            let name = "b a record stored 10 s ahead within the reach's uncertainty"
            let w = world(order, uptime: 40 * hour, logs: { $0 != 3 })   // the third clock command is not logged
            Pkg7Model.seed(w)
            w.ring.add(100)
            report(name, w, 1)
            live(w, hours: 3, each: 20)
            report(name, w, 2)
            live(w, hours: 24, each: 2)
            w.ring.addStored(ringMs: w.ring.counterNow() + 10_000)
            let s3 = report(name, w, 3)
            XCTAssertFalse(s3.lines.contains { $0.contains("ahead: the cursor lies") }, "\(name) \(order): no note at s3 (a)")
            w.ring.add(3)   // below the stored record: its counter has not passed it yet
            live(w, hours: 3, each: 0)
            let s4 = report(name, w, 4, residual: true)
            let stranded = order == .storageOrder ? 0 : 3
            XCTAssertEqual(s4.pred, true, "\(name) \(order): z7's terms hold at s4")
            XCTAssertEqual(s4.unsealed, stranded, "\(name) \(order): the pre-check's residual")
            let a = Pkg7Model.attempt(w)
            w.upload()
            let sealed = Set(w.sealedRecords().map { SimRing.uid(ofBody: $0.body) })
            let tail = Set(w.ring.store.suffix(w.ring.tailPerFlush).map(\.uid))
            let left = w.ring.store.filter { !sealed.contains($0.uid) && !tail.contains($0.uid) }.count
            print("ATTACKSUM \(name) order \(order): pre-check unsealed \(s4.unsealed), CR4 held \(a.held) complete \(a.complete) sessions \(a.sessions) fetches \(a.fetches) unsealed after \(left)\(a.held && left > 0 ? " VIOL" : "")")
            XCTAssertFalse(a.held && left > 0, "VIOL: \(name) order \(order): CR4 held over \(left) unread records")
            XCTAssertTrue(a.held, "\(name) \(order): CR4 holds after its re-read")
            XCTAssertEqual(left, 0, "\(name) \(order): the re-read read them")
        }
    }

    /// z7 (b): CR4's re-read when it cannot finish. A link lost in its session leaves the re-read to the next session and
    /// CR4 refused; a buffer larger than one session's 200 fetches (8 records each) takes sessions back to back. Rule W:
    /// no back-off is learned during the re-read.
    func testBTheResetReadMustComplete() {
        let name = "b the reset's re-read must complete"
        let w = world(.sorted, per: 8, uptime: 40 * hour)
        Pkg7Model.seed(w)
        w.ring.add(100)
        report(name, w, 1)
        live(w, hours: 3, each: 20)
        report(name, w, 2)
        let n = w.ring.fetchStarts.count + 5
        w.ring.fetchMode = { k, _ in k == n ? .dropAfterChunks(1) : .normal }   // the link lost in the fifth fetch
        let cut = Pkg7Model.attempt(w)
        w.ring.fetchMode = { _, _ in .normal }
        XCTAssertFalse(cut.held, "\(name): a cut re-read refuses")
        XCTAssertFalse(cut.complete, name)
        XCTAssertEqual(cut.fetches, 5, name)
        XCTAssertTrue(w.ringState.replaying, "\(name): the next session reads on")
        XCTAssertGreaterThan(w.ringState.cursorMs, 0, "\(name): from where the cut left it")
        XCTAssertEqual(w.ringState.fetchBackMs, 0, "\(name): rule W")
        live(w, hours: 3, each: 20)
        report(name, w, 3)   // a scheduled session finishes the re-read
        XCTAssertFalse(w.ringState.replaying, name)
        w.ring.add(1700)   // more than 200 fetches of 8
        let big = Pkg7Model.attempt(w)
        print("ATTACKSUM \(name): cut held \(cut.held) sessions \(cut.sessions) fetches \(cut.fetches); \(w.ring.store.count) records held \(big.held) sessions \(big.sessions) fetches \(big.fetches)")
        XCTAssertTrue(big.held, "\(name): sessions back to back finish it")
        XCTAssertGreaterThan(big.sessions, 1, name)
    }

    /// z7 (G2), model seed 638's shape (short): the ring restarts and a new phone takes over before any session saw it.
    /// The new phone's read from 0 leaves the cursor at the old boot's top, above the new counter; the note sets the
    /// crossover there, and E2 re-reads from 0 once the counter passes it. Without the note (z6, mutant Z03) the records
    /// the new boot writes below that top are never read. Filter order loses its restart records with or without it.
    func testG2ATakeOverRightAfterAnUnseenRestart() {
        for order in [SimRing.Order.sorted, .filter] {
            let name = "G2 a take-over right after an unseen restart"
            let w = world(order, per: 32, uptime: 10 * hour)
            Pkg7Model.seed(w)
            let server = Pkg7Model.serverValue(w)
            w.ring.add(100)
            report(name, w, 1)
            live(w, hours: 2, each: 20)
            w.ring.reboot()
            live(w, hours: 1, each: 20)
            Pkg7Model.takeOverNewPhone(w, serverValue: server, skewMs: 0)
            var last = report(name, w, 2)
            let noted = last.lines.contains { $0.contains("above the counter") }
            var unsealed: [Int] = [last.unsealed]
            for k in 3 ... 8 {
                live(w, hours: 3, each: 20)
                last = report(name, w, k)
                unsealed.append(last.unsealed)
            }
            print("ATTACKSUM \(name) order \(order): note \(noted), unsealed s2-s8 \(unsealed)")
            // Filter order is printed only: its loss after a restart is z5's and z6's filter class (section 6.3), which
            // no note changes (CR4 stays refused there).
            if order == .sorted {
                XCTAssertTrue(noted, "\(name): the note")
                XCTAssertEqual(last.unsealed, 0, "\(name) \(order): nothing left at s8")
            }
        }
    }

    func testG2NoMarkOnAHealthyFirstLink() {
        func noMark(_ name: String, _ w: DrainWorld, _ k: Int, file: StaticString = #filePath, line: UInt = #line) -> Seen {
            let seen = report(name, w, k)
            XCTAssertFalse(seen.lines.contains { $0.contains("above the counter") }, "\(name) s\(k)", file: file, line: line)
            XCTAssertNil(w.ringState.restartSeenMs, "\(name) s\(k)", file: file, line: line)
            return seen
        }
        for per in [32, 4096] {
            for tail in [0, 3] {
                let name = "G2 healthy take-over per \(per) tail \(tail)"
                let w = world(.sorted, per: per, uptime: 40 * hour)
                w.ring.tailPerFlush = tail
                Pkg7Model.seed(w)
                let server = Pkg7Model.serverValue(w)
                w.ring.add(300)
                _ = noMark(name, w, 1)
                live(w, hours: 3, each: 20)
                Pkg7Model.takeOverNewPhone(w, serverValue: server, skewMs: 0)
                var holds: [Int] = []
                for k in 2 ... 8 {
                    if noMark(name, w, k).pred { holds.append(k) }
                    live(w, hours: 3, each: 20)
                }
                print("ATTACKSUM \(name): holds \(holds)")
                XCTAssertFalse(holds.contains(2), name)
                XCTAssertTrue(holds.contains(8), name)
            }
        }
        // The closing tail fetch's last record (written after the own 0x42) corrupted in transit: an ordinary record,
        // the session's last marker, unconfirmed at FINAL.
        for per in [32, 4096] {
            for shift: UInt64 in [180_000, 10_000_000_000] {
                let name = "G2 healthy take-over per \(per), the tail's last record +\(shift / 1000) s in transit"
                let w = world(.sorted, per: per, uptime: 40 * hour)
                w.ring.tailPerFlush = 3
                Pkg7Model.seed(w)
                let server = Pkg7Model.serverValue(w)
                w.ring.add(100)
                _ = noMark(name, w, 1)
                live(w, hours: 3, each: 20)
                Pkg7Model.takeOverNewPhone(w, serverValue: server, skewMs: 0)
                let ring = w.ring
                ring.fetchMode = { _, start in
                    var recs = ring.selected(from: start)
                    guard let own = ring.store.last(where: { $0.tag == 0x42 }), !recs.isEmpty,
                          recs.allSatisfy({ $0.ringMs > own.ringMs }) else { return .normal }
                    let r = recs[recs.count - 1]
                    recs[recs.count - 1] = SimRing.Stored(ringMs: r.ringMs + shift, tag: r.tag, uid: r.uid, body: r.body)
                    let c = recs.count
                    return .notifications(SimRing.chunks(recs, size: ring.chunkBytes) + [[0x2f, 0x0a, 0x42, UInt8(c & 0xff), UInt8(c >> 8 & 0xff), 100, 0, 0, 0, 0, 0x00, 0x00]])
                }
                let s2 = noMark(name, w, 2)
                print("ATTACK \(name): s2 cursor \(w.ringState.cursorMs) own \(ring.store.last(where: { $0.tag == 0x42 })!.ringMs) lines \(s2.lines.filter { $0.contains("fetch:") }.count) fetch lines")
                ring.fetchMode = { _, _ in .normal }
                for k in 3 ... 5 {
                    live(w, hours: 3, each: 20)
                    _ = noMark(name, w, k)
                }
            }
        }
        do {
            let name = "G2 healthy re-anchor"
            let w = world(.sorted, uptime: 40 * hour)
            Pkg7Model.seed(w)
            let server = Pkg7Model.serverValue(w)
            w.ring.add(100)
            report(name, w, 1)
            live(w, hours: 3, each: 5)
            w.phone.rebootPhone(); w.phone.offsetMs = 10_000
            report(name, w, 2)
            XCTAssertNotNil(w.ringState.restartSeenMs, "the false restart (unlinked +10 s)")
            w.phone.offsetMs = 0
            XCTAssertTrue(reanchorTap(w, server))
            live(w, hours: 3, each: 5)
            XCTAssertFalse(noMark(name, w, 3).pred, "a first link")
            live(w, hours: 3, each: 5)
            XCTAssertTrue(noMark(name, w, 4).pred)
        }
        for order in [SimRing.Order.sorted, .filter] {
            let name = "G2 healthy migration"
            let w = world(order, uptime: 10 * hour)
            let resetAt = w.now
            w.ring.add(100)
            report(name, w, 1)
            w.setRing { $0.clockEpoch = nil; $0.restartSeenMs = nil; $0.restart = nil; $0.cleanBeforeMs = nil; $0.cleanFrame = nil }
            live(w, hours: 3, each: 20)
            let phoneNow = w.phone.nowMs(), mono = w.phone.monotonic(), serverNow = w.now
            w.setRing { XCTAssertTrue(DrainEngine.adoptCleanBefore(&$0, serverValueMs: resetAt - self.hour, serverNowMs: serverNow, phoneNowMs: phoneNow, mono: mono)) }
            XCTAssertFalse(noMark(name, w, 2).pred, "a first link")
            live(w, hours: 3, each: 20)
            XCTAssertTrue(noMark(name, w, 3).pred, "\(name) order \(order)")
        }
    }

    // MARK: z7 ruling 6: the unlinked window over a long gap (M06's measure)

    /// A3's hidden restart with a 3-day gap: the ring restarts 30 min after s1 (its old boot 10.5 h old); 3 days later
    /// the phone restarts and its clock is set back by that life less `delta`, so the unlinked comparison sees a net
    /// jump of `delta` over a phone span of about 2.6 days. The 200 ppm tolerance there is 5 s + 45 s: a restart for
    /// `delta` of 2 and 5 min. A 2000 ppm unlinked tolerance (M06) would be about 8 min and let both pass the clean term
    /// over the stranded records. 30 s is F6's residual window at this gap (pinned, `residual`).
    func testA3TheUnlinkedWindowOverALongGap() {
        let life: Int64 = 10 * 3_600_000 + 30 * 60_000
        for (delta, caught) in [(Int64(30_000), false), (120_000, true), (300_000, true)] {
            for order in [SimRing.Order.sorted, .filter] {
                let name = "A3 long gap, hidden but for \(delta / 1000) s"
                let w = world(order, uptime: 10 * hour)
                Pkg7Model.seed(w)
                w.ring.add(100)
                report(name, w, 1)
                w.pass(30 * 60_000)
                w.ring.reboot()
                live(w, hours: 72, each: 3)
                w.phone.rebootPhone()
                w.phone.offsetMs = -(life - delta)
                let s2 = report(name, w, 2, residual: !caught)
                print("ATTACKSUM \(name) order \(order): restart seen \(s2.restartSeen) predicate \(s2.pred)")
                if caught { XCTAssertTrue(s2.restartSeen, name); XCTAssertFalse(s2.pred, name) }
            }
        }
    }

    // MARK: G8 (the checker on z6 and z7): re-anchor also clears a frozen reference

    /// T33. A backward move of the counter's zero beyond the tolerance that the monotonic clock does not link freezes the
    /// reference (`frozen_since_ms`), and CR4 fails on `at_ms` until it follows again. Re-anchor accepts the mark:
    /// - (i) the checker's shape (seeds 3509, 1315): a phone restart with its clock set 3 h back. A tap while the clock is
    ///   still off is refused (the skew guard), and the mark stays; once the clock is right, a tap clears it, the next
    ///   session is a first link, and CR4 holds from the one after;
    /// - (ii) a reference taken while the phone was 1 h fast (a step the monotonic clock measured), then the clock set
    ///   right across a phone restart: the clock is right, so it never follows again by itself; untapped, CR4 stays
    ///   refused to the end, and a tap clears it;
    /// - (iii) a real restart that the freeze hides (the clock set back 1 h further than the old boot's life, across a
    ///   phone restart): re-anchor accepts the mark, and the clean term keeps CR4 refused in every later session.
    func testG8ReanchorClearsAFrozenReference() {
        func reanchor(_ w: DrainWorld, _ server: UInt64?) -> Bool {
            let phoneNow = w.phone.nowMs(), serverNow = w.now, mono = w.phone.monotonic()
            var done = false
            w.setRing { done = DrainEngine.reanchor(&$0, serverValueMs: server, serverNowMs: serverNow, phoneNowMs: phoneNow, mono: mono) }
            return done
        }
        for order in [SimRing.Order.sorted, .filter] {
            // (i)
            let w = world(order, uptime: 40 * hour)
            Pkg7Model.seed(w)
            let server = Pkg7Model.serverValue(w)
            w.ring.add(100)
            var holds: [Int] = []
            for k in 1 ... 20 {
                if k == 3 { w.phone.rebootPhone(); w.phone.offsetMs = -3 * 3_600_000 }
                if k == 6 {
                    XCTAssertNotNil(w.ringState.frozenSinceMs, "(i) frozen")
                    XCTAssertNil(w.ringState.restartSeenMs, "(i) no restart mark")
                    XCTAssertFalse(reanchor(w, server), "(i) the phone is 3 h off the server: refused")
                    XCTAssertNotNil(w.ringState.frozenSinceMs, "(i) a refused tap keeps the mark")
                }
                if k == 8 {
                    w.phone.offsetMs = 0
                    XCTAssertTrue(reanchor(w, server), "(i) the clock is right: re-anchored")
                    XCTAssertNil(w.ringState.frozenSinceMs)
                    XCTAssertNil(w.ringState.clockEpoch)
                }
                if report("G8 (i) -3 h", w, k).pred { holds.append(k) }
                live(w, hours: 3, each: 5)
            }
            print("ATTACKSUM G8 (i) a phone restart and its clock 3 h back at s3, tapped at s6 (off) and s8 (right) order \(order): holds \(holds)")
            XCTAssertTrue(holds.filter { (3 ... 8).contains($0) }.isEmpty, "(i) refused while frozen")
            XCTAssertEqual(Array(holds.drop { $0 < 8 }), Array(9 ... 20), "(i) s8, tapped before it, is a first link")

            // (ii), untapped and tapped.
            for tap in [false, true] {
                let w = world(order, uptime: 40 * hour)
                Pkg7Model.seed(w)
                let server = Pkg7Model.serverValue(w)
                w.ring.add(100)
                var holds: [Int] = []
                for k in 1 ... 20 {
                    if k == 3 { w.phone.offsetMs = 3_600_000 }
                    if k == 6 { w.phone.rebootPhone(); w.phone.offsetMs = 0 }
                    if k == 10 {
                        XCTAssertNotNil(w.ringState.frozenSinceMs, "(ii) frozen with the clock right")
                        if tap { XCTAssertTrue(reanchor(w, server), "(ii) re-anchored") }
                    }
                    if report("G8 (ii) tap \(tap)", w, k).pred { holds.append(k) }
                    live(w, hours: 3, each: 5)
                }
                print("ATTACKSUM G8 (ii) a reference taken 1 h fast, the clock set right across a phone restart at s6, tap \(tap) order \(order): holds \(holds) frozen at the end \(w.ringState.frozenSinceMs != nil)")
                XCTAssertTrue(holds.filter { (6 ... 10).contains($0) }.isEmpty, "(ii) refused while frozen")
                if tap {
                    XCTAssertEqual(Array(holds.drop { $0 < 10 }), Array(11 ... 20), "(ii) s10, tapped before it, is a first link")
                } else {
                    XCTAssertTrue(holds.filter { $0 >= 6 }.isEmpty, "(ii) untapped: frozen to the end")
                    XCTAssertNotNil(w.ringState.frozenSinceMs)
                }
            }

            // (iii)
            let life: Int64 = 10 * 3_600_000 + 30 * 60_000
            let r = world(order, uptime: 10 * hour)
            Pkg7Model.seed(r)
            let rServer = Pkg7Model.serverValue(r)
            r.ring.add(100)
            report("G8 (iii) real restart", r, 1)
            r.pass(30 * 60_000)
            r.ring.reboot()
            live(r, hours: 12, each: 20)
            r.phone.rebootPhone()
            r.phone.offsetMs = -(life + 3_600_000)
            XCTAssertFalse(report("G8 (iii) real restart", r, 2).pred)
            XCTAssertNotNil(r.ringState.frozenSinceMs, "(iii) the restart hides as a freeze")
            XCTAssertNil(r.ringState.restartSeenMs)
            XCTAssertFalse(reanchor(r, rServer), "(iii) the phone is 11.5 h off: refused")
            r.phone.offsetMs = 0
            XCTAssertTrue(reanchor(r, rServer), "(iii) re-anchor accepts the mark")
            var held = 0
            for k in 3 ... 20 {
                live(r, hours: 3, each: 20)
                if report("G8 (iii) real restart", r, k).pred { held += 1 }
            }
            print("ATTACKSUM G8 (iii) a real restart hidden as a freeze, re-anchored, order \(order): held \(held)/18")
            XCTAssertEqual(held, 0, "(iii) the clean term refuses a ring that restarted since the reset")

            // (iv) seed 3509's shape: the session after the freeze has no own 0x42 (the ring did not log its clock), so
            // the ahead rule takes the counter from the chain through the phone's clock, set back 3 h: a false ahead note.
            // It sets `counter_back` without a counter that went back (`ahead`), and must not refuse the tap.
            let v = world(order, uptime: 40 * hour, logs: { $0 != 4 })
            Pkg7Model.seed(v)
            let vServer = Pkg7Model.serverValue(v)
            v.ring.add(100)
            var vHolds: [Int] = [], noted: [Int] = []
            for k in 1 ... 20 {
                if k == 3 { v.phone.rebootPhone(); v.phone.offsetMs = -3 * 3_600_000 }
                if k == 8 {
                    XCTAssertNotNil(v.ringState.frozenSinceMs, "(iv) frozen")
                    XCTAssertEqual(v.ringState.restart?.counterBack, true, "(iv) the false ahead note is pending")
                    XCTAssertEqual(v.ringState.restart?.ahead, true, "(iv) marked as an ahead note")
                    v.phone.offsetMs = 0
                    XCTAssertTrue(reanchor(v, vServer), "(iv) an ahead note does not refuse re-anchor")
                }
                let seen = report("G8 (iv) -3 h and a false ahead note", v, k)
                if seen.lines.contains(where: { $0.contains("ahead:") }) { noted.append(k) }
                if seen.pred { vHolds.append(k) }
                live(v, hours: 3, each: 5)
            }
            print("ATTACKSUM G8 (iv) a phone restart and its clock 3 h back at s3, the next session without its own 0x42, tapped at s8 (right) order \(order): ahead notes at \(noted), holds \(vHolds)")
            XCTAssertFalse(noted.isEmpty, "(iv) the shape needs the false note")
            XCTAssertTrue(vHolds.filter { (3 ... 8).contains($0) }.isEmpty, "(iv) refused while frozen")
            XCTAssertEqual(vHolds.last, 20, "(iv) CR4 holds again once the note's re-read is done")
        }

        // The guard on a hand-made state: the freeze mark alone lets re-anchor run, and it is cleared with the chain.
        let now: UInt64 = 1_800_000_000_000
        var f = newRingState(lastEvidenceMs: now)
        f.clockEpoch = ClockEpoch(epochMs: 1, atMs: now - 3_600_000, offsetMs: 0, mono: MonoReading(bootId: "b1", ms: 5_000), spanMs: 0)
        f.cleanBeforeMs = now - 86_400_000
        var none = f
        XCTAssertFalse(DrainEngine.reanchor(&none, serverValueMs: now - 86_400_000, serverNowMs: now, phoneNowMs: now,
                                            mono: MonoReading(bootId: "b1", ms: 9_000)), "no mark: refused")
        f.frozenSinceMs = now - 600_000
        XCTAssertTrue(DrainEngine.reanchor(&f, serverValueMs: now - 86_400_000, serverNowMs: now, phoneNowMs: now,
                                           mono: MonoReading(bootId: "b1", ms: 9_000)))
        XCTAssertNil(f.frozenSinceMs); XCTAssertNil(f.clockEpoch); XCTAssertNil(f.restartSeenMs)
        XCTAssertEqual(f.cleanBeforeMs, now - 86_400_000 - 600_000)
    }
}

// MARK: z7e: the checker's z7d delta check (pkg7-check-z7.md H1-H8), asserting

extension Pkg7AttackTests {
    /// (b)'s attempt as the App runs it, then what the ring still holds unsealed (the tail exempt, as `report`).
    private func attemptSeen(_ w: DrainWorld) -> (a: Pkg7Model.Attempt, unsealed: Int) {
        let a = Pkg7Model.attempt(w)
        w.upload()
        let sealed = Set(w.sealedRecords().map { SimRing.uid(ofBody: $0.body) })
        let tail = Set(w.ring.store.suffix(w.ring.tailPerFlush).map(\.uid))
        return (a, w.ring.store.filter { !sealed.contains($0.uid) && !tail.contains($0.uid) }.count)
    }

    /// T34 (H3, the checker's B6): a `ResetRead` kept past its own attempt. The attempt's last FINAL records the read's id
    /// as completed; the next FINAL clears it. 21 h later, after a hidden restart (F6) that left records only a re-read
    /// reaches, an ordinary caught-up session judged with the kept read is refused on the id (z7d held: 320 unsealed).
    func testT34AKeptResetReadIsRefused() {
        for order in [SimRing.Order.sorted, .filter] {
            let name = "T34 kept read"
            let w = world(order, uptime: 10 * hour)
            Pkg7Model.seed(w)
            w.ring.add(100)
            report(name, w, 1)
            live(w, hours: 3, each: 20)
            report(name, w, 2)
            var read = DrainEngine.ResetRead(fromMs: 0, id: "")
            w.setRing { read = DrainEngine.beginResetRead(&$0, id: "T34") }
            XCTAssertEqual(w.ringState.resetReadId, "T34")
            let s0 = w.phone.nowMs(), m0 = w.phone.monotonic()
            XCTAssertEqual(w.session(resetRead: read), .ok)
            w.upload()
            XCTAssertEqual(w.lastEnd, .caughtUp)
            XCTAssertEqual(w.ringState.resetReadDone, "T34")
            XCTAssertNil(w.ringState.resetReadId)
            XCTAssertNil(w.engine.resetRefusal(serial: w.serial, end: .caughtUp, sessionStartMs: s0, sessionStartMono: m0, read: read))
            live(w, hours: 3, each: 20)
            report(name, w, 4)
            XCTAssertNil(w.ringState.resetReadDone, "the next FINAL ends the completed read")
            w.pass(30 * 60_000)
            let life = Int64(w.ring.counterNow())
            w.ring.reboot()
            live(w, hours: 18, each: 20)
            w.phone.rebootPhone()
            w.phone.offsetMs = -life
            let start = w.phone.nowMs(), startMono = w.phone.monotonic()
            XCTAssertEqual(w.session(), .ok)
            w.upload()
            XCTAssertEqual(w.lastEnd, .caughtUp)
            let sealed = Set(w.sealedRecords().map { SimRing.uid(ofBody: $0.body) })
            let unsealed = w.ring.store.filter { !sealed.contains($0.uid) }.count
            XCTAssertGreaterThan(unsealed, 0)
            XCTAssertEqual(w.engine.resetRefusal(serial: w.serial, end: .caughtUp, sessionStartMs: start, sessionStartMono: startMono,
                                                 read: read), .reReadIncomplete)
            guard let nowMono = w.phone.monotonic() else { XCTFail("\(name) order \(order): no monotonic reading"); continue }
            var z7d = w.ringState   // z7d's terms (no id, no token): the kept read would hold over these records
            z7d.resetReadDone = read.id
            XCTAssertTrue(DrainEngine.resetSafe(ring: z7d, end: .caughtUp, sessionStartMs: start, sessionStartMono: startMono, read: read,
                                                serial: w.serial, token: .init(id: read.id, serial: w.serial, mono: nowMono),
                                                nowMono: nowMono))
            print("ATTACK \(name) order \(order): kept read refused; z7d's terms would hold over \(unsealed) unsealed")
            w.log.clear()
        }
    }

    /// T35 (H4, the checker's B7 and model seed 526): a record stored 6 h or 30 h ahead (the ahead note), a freeze (the
    /// phone restarted with its clock 20 min slow), the clock set right. With the re-anchor, the first link meets the
    /// stored record above the counter: G2 keeps the pending ahead note and marks no restart (z7d marked one for good:
    /// CR4 and re-anchor refused to the end). CR4 holds again as without the re-anchor, and the attempt holds. With a real
    /// restart after the re-anchor, G2 marks nothing either, and the clean term refuses CR4 at every session.
    func testT35G2KeepsAPendingAheadNote() {
        for aheadH: UInt64 in [6, 30] {
            for mode in ["re-anchor", "clock set right only", "re-anchor, then a real restart"] {
                let name = "T35 stored \(aheadH) h ahead, \(mode)"
                let w = world(.sorted, uptime: 10 * hour)
                Pkg7Model.seed(w)
                let server = Pkg7Model.serverValue(w)
                w.ring.add(100)
                report(name, w, 1)
                w.pass(60_000)
                w.ring.addStored(ringMs: w.ring.counterNow() + aheadH * hour)
                report(name, w, 2)
                XCTAssertEqual(w.ringState.restart?.ahead, true, name)
                live(w, hours: 1, each: 20)
                w.phone.rebootPhone()
                w.phone.offsetMs = -20 * 60_000
                live(w, hours: 1, each: 20)
                report(name, w, 3)
                w.phone.offsetMs = 0
                if mode.hasPrefix("re-anchor") {
                    XCTAssertNotNil(w.ringState.frozenSinceMs, name)
                    XCTAssertTrue(reanchorTap(w, server), name)
                }
                if mode.hasSuffix("real restart") { w.pass(60_000); w.ring.reboot() }
                var holds: [Int] = [], within = 0, marked = 0
                for k in 4 ... 30 {
                    live(w, hours: 2, each: 20)
                    let seen = report(name, w, k)
                    if seen.pred { holds.append(k) }
                    within += seen.lines.filter { $0.contains("within the pending ahead note") }.count
                    marked += seen.lines.filter { $0.contains("an older boot's records") }.count
                }
                let (a, unsealed) = attemptSeen(w)
                print("ATTACKSUM \(name): pre-check held at \(holds); G2 within the note \(within), G2 restart \(marked); attempt \(a.term) unsealed \(unsealed); restartSeen \(w.ringState.restartSeenMs != nil)")
                XCTAssertEqual(marked, 0, name)
                XCTAssertNil(w.ringState.restartSeenMs, name)
                XCTAssertFalse(a.held && unsealed > 0, name)
                if mode.hasSuffix("real restart") {
                    XCTAssertEqual(holds, [], name)
                    XCTAssertFalse(a.held, name)
                } else {
                    XCTAssertFalse(holds.isEmpty, name)
                    XCTAssertTrue(a.held, name)
                }
                if mode == "re-anchor", aheadH == 30 { XCTAssertGreaterThan(within, 0, "the first link met the note") }
                w.log.clear()
            }
        }
    }

    /// T39 (H4's bound): G2 keeps only a note the cursor lies within. A record stored 2 h ahead (the ahead note), then a
    /// freeze (the phone restarted with its clock 20 min slow) that holds E2's crossover back while the old boot's counter
    /// passes the record and the syncs read its records above it; then a real restart, the clock set right and the tap.
    /// The first link finds the cursor above the note's top (an older boot's records): G2 marks the restart. CR4 never
    /// holds. Sorted order, where the old boot's top stays the cursor.
    func testT39G2MarksACursorAboveAPendingAheadNote() {
        let name = "T39 cursor above the ahead note"
        let w = world(.sorted, uptime: 10 * hour)
        Pkg7Model.seed(w)
        let server = Pkg7Model.serverValue(w)
        w.ring.add(100)
        report(name, w, 1)
        w.pass(60_000)
        w.ring.addStored(ringMs: w.ring.counterNow() + 2 * hour)
        report(name, w, 2)
        XCTAssertEqual(w.ringState.restart?.ahead, true, name)
        w.phone.rebootPhone()
        w.phone.offsetMs = -20 * 60_000
        for k in 3 ... 8 { live(w, hours: 1, each: 20); report(name, w, k) }
        guard let top = w.ringState.restart?.oldTopMs else { XCTFail("\(name): no restart"); return }
        XCTAssertNotNil(w.ringState.frozenSinceMs, name)
        XCTAssertEqual(w.ringState.restart?.crossoverDone, false, "the freeze held E2 back")
        XCTAssertGreaterThan(w.ringState.cursorMs, top, "the syncs read the old boot's records above the note")
        w.ring.reboot()
        w.phone.offsetMs = 0
        XCTAssertTrue(reanchorTap(w, server), name)
        var holds: [Int] = [], marked = 0, within = 0
        for k in 9 ... 20 {
            live(w, hours: 2, each: 20)
            let seen = report(name, w, k)
            if seen.pred { holds.append(k) }
            marked += seen.lines.filter { $0.contains("an older boot's records") }.count
            within += seen.lines.filter { $0.contains("within the pending ahead note") }.count
        }
        let (a, unsealed) = attemptSeen(w)
        print("ATTACKSUM \(name): G2 restart \(marked), within the note \(within); pre-check held at \(holds); attempt \(a.term) unsealed \(unsealed); restartSeen \(w.ringState.restartSeenMs != nil)")
        XCTAssertGreaterThan(marked, 0, name)
        XCTAssertEqual(within, 0, name)
        XCTAssertNotNil(w.ringState.restartSeenMs, name)
        XCTAssertEqual(holds, [], name)
        XCTAssertFalse(a.held, name)
    }

    /// T36 (H5, the checker's B9): a new phone's first link whose own 0x42 arrives with its ring_ms lowered 60 s or 1 h
    /// in transit (copy first). G2 marks a restart that did not happen: CR4 never holds after it and re-anchor refuses (the
    /// counter went back). No pending ahead note covers it, so H4's change does not. Kept, as T28's take-over case:
    /// liveness only (a transport fault; the safe side). Control: no fault.
    func testT36G2AndALoweredOwnClockRecordIsAKeptCost() {
        for lower: UInt64 in [0, 60_000, 3_600_000] {
            let name = "T36 own 0x42 lowered \(lower / 1000) s at a take-over's first link"
            let w = world(.sorted, uptime: 40 * hour)
            Pkg7Model.seed(w)
            let server = Pkg7Model.serverValue(w)
            w.ring.add(100)
            report(name, w, 1)
            live(w, hours: 3, each: 20)
            report(name, w, 2)
            live(w, hours: 3, each: 20)
            Pkg7Model.takeOverNewPhone(w, serverValue: server, skewMs: 0)
            if lower > 0 { corruptOwnInFetch1(w, shiftMs: 0, lowerMs: lower) }
            report(name, w, 3)
            w.ring.fetchMode = { _, _ in .normal }
            var holds: [Int] = []
            for k in 4 ... 10 {
                live(w, hours: 3, each: 20)
                if report(name, w, k).pred { holds.append(k) }
            }
            let tap = reanchorTap(w, server)
            print("ATTACKSUM \(name): pre-check held at \(holds); restartSeen \(w.ringState.restartSeenMs != nil); re-anchor \(tap)")
            XCTAssertEqual(holds.isEmpty, lower > 0, name)
            XCTAssertEqual(w.ringState.restartSeenMs != nil, lower > 0, name)
            XCTAssertFalse(tap, name)
            w.log.clear()
        }
    }

    /// T37 (H2, the checker's B1 and B2): what (b) covers depends on the order the ring answers in. In sorted order the
    /// re-read from 0 reads every record: the attempt holds with 0 unsealed, or is refused. Pinned residuals, so that the
    /// Device run 1 gate (M 8) has its reason in the suite: in filter order, F6 with the old boot above one fetch, and
    /// residual (a) at a fetch boundary, leave records the re-read does not deliver while CR4 holds.
    func testT37WhatTheReReadCoversByOrder() {
        // B1: an unlinked hidden restart (F6), gap 12 h, missed by 0 s; s2-s6 ordinary syncs, then the attempt.
        var filterViol = 0
        for (order, per) in [(SimRing.Order.sorted, 4096), (.sorted, 32), (.filter, 32)] {
            let name = "T37 B1 per \(per)"
            let w = world(order, per: per, uptime: 10 * hour)
            Pkg7Model.seed(w)
            w.ring.add(100)
            report(name, w, 1)
            w.pass(30 * 60_000)
            let life = Int64(w.ring.counterNow())
            w.ring.reboot()
            live(w, hours: 12, each: 20)
            w.phone.rebootPhone()
            w.phone.offsetMs = -life
            for k in 2 ... 6 {
                report(name, w, k, residual: true)   // the pre-check alone: F6's residual without (b)
                live(w, hours: 3, each: 20)
            }
            let (a, unsealed) = attemptSeen(w)
            print("ATTACKSUM \(name) order \(order): attempt \(a.term) unsealed \(unsealed)\(a.held && unsealed > 0 ? " VIOL" : "")")
            if order == .sorted { XCTAssertFalse(a.held && unsealed > 0, name) } else if a.held && unsealed > 0 { filterViol += 1 }
            w.log.clear()
        }
        XCTAssertEqual(filterViol, 1, "B1's filter-order residual (H2), pinned")
        // B2: a record stored 3 s ahead (inside the reach's 5 s) becomes the cursor in a session whose clock is not logged;
        // three records below it; the attempt. `n` records first put it at a fetch's end in filter order.
        var bViol: [SimRing.Order: Int] = [:]
        for order in [SimRing.Order.sorted, .filter] {
            for n in 27 ... 33 {
                let name = "T37 B2 n \(n)"
                let w = world(order, per: 32, uptime: 10 * hour)
                Pkg7Model.seed(w)
                w.ring.add(n)
                report(name, w, 1)
                w.pass(60_000)
                w.ring.addStored(ringMs: w.ring.counterNow() + 3_000)
                let clocks = w.ring.clockCommands
                w.ring.logsClock = { $0 != clocks + 1 }
                report(name, w, 2, residual: true)
                w.ring.add(3, step: 500)
                w.pass(20_000)
                w.ring.add(2)
                report(name, w, 3, residual: true)
                let (a, unsealed) = attemptSeen(w)
                if a.held && unsealed > 0 { bViol[order, default: 0] += 1 }
                print("ATTACKSUM \(name) order \(order): attempt \(a.term) unsealed \(unsealed)\(a.held && unsealed > 0 ? " VIOL" : "")")
                w.log.clear()
            }
        }
        XCTAssertNil(bViol[.sorted], "sorted order: (b) reads residual (a)")
        XCTAssertEqual(bViol[.filter], 1, "B2's filter-order residual (H2), pinned")
    }

    /// T38 (H6): the stop text for an attempt whose re-read completed but whose last session stopped short (a ring that
    /// did not log this session's clock: R7). The term is `stoppedShort`, not "did not finish".
    func testT38StoppedShortAfterACompleteReRead() {
        let w = world(.sorted, uptime: 10 * hour)
        Pkg7Model.seed(w)
        w.ring.add(100)
        report("T38", w, 1)
        live(w, hours: 3, each: 20)
        report("T38", w, 2)
        live(w, hours: 3, each: 20)
        w.ring.logsClock = { _ in false }
        let (a, unsealed) = attemptSeen(w)
        print("ATTACKSUM T38: attempt \(a.end) term \(a.term) complete \(a.complete) unsealed \(unsealed)")
        XCTAssertFalse(a.held)
        XCTAssertFalse(w.ringState.replaying)
        XCTAssertEqual(w.lastEnd, .stoppedShort)
        XCTAssertEqual(a.term, DrainEngine.ResetTerm.stoppedShort.rawValue)
    }

    /// T40 (#9ae4ab96, #6b033519, #81d5b44d; pass-limit-sessions.md section 2a): the owner's ring writes 7 records at every
    /// fetch, answers at most 4095 a fetch and logs its own 0x42 in every other session (Q10a: 4 of 8).
    /// Case 1, the tail fetches report left 0 (rule T fires): every attempt is one session, far inside the cap; one whose
    /// session had no own 0x42 ends `stoppedShort` and refuses, and the next (again from 0) holds.
    /// Case 2, they report bytes left: no session reaches the top, so every attempt runs the whole cap (10 sessions of 200
    /// fetches) and refuses `reReadIncomplete`, and `replaying` stays set. That is the CR4 gate's second condition (rule T
    /// seen firing on the owner's ring, section 8).
    func testT40TheOwnersRingAnOwnClockRecordEveryOtherSession() {
        for leftOnTail in [false, true] {
            let name = "T40 the owner's ring, tail \(leftOnTail ? "bytes left 112" : "left 0")"
            let w = world(.sorted, per: 4095, uptime: 10 * hour, logs: { $0 % 2 == 1 })
            Pkg7Model.seed(w)
            w.ring.add(leftOnTail ? 2_000 : 20_000)   // case 2's cost is its 2000 tail fetches, each over the whole store
            w.ring.tailPerFlush = 7
            if leftOnTail {
                let ring = w.ring
                ring.fetchMode = { _, start in ring.selected(from: start).count < 32 ? .bytesLeft(112) : .normal }
            }
            // Case 2 costs 2000 fetches an attempt, so it runs one; case 1 runs four.
            for k in 1 ... (leftOnTail ? 1 : 3) { report(name, w, k); live(w, hours: 3, each: 100) }
            var out: [String] = []
            for n in 1 ... (leftOnTail ? 1 : 4) {
                let a = Pkg7Model.attempt(w)
                w.upload()
                let sealed = Set(w.sealedRecords().map { SimRing.uid(ofBody: $0.body) })
                let tail = Set(w.ring.store.suffix(w.ring.tailPerFlush).map(\.uid))
                let unsealed = w.ring.store.filter { !sealed.contains($0.uid) && !tail.contains($0.uid) }.count
                out.append("\(a.term) (\(a.sessions) sessions, \(a.fetches) fetches)")
                XCTAssertFalse(a.held && unsealed > 0, "\(name) attempt \(n): VIOL")
                if leftOnTail {
                    XCTAssertEqual(a.term, DrainEngine.ResetTerm.reReadIncomplete.rawValue, name)
                    XCTAssertEqual(a.sessions, 10, name)
                    XCTAssertEqual(a.fetches, 2000, name)
                    XCTAssertTrue(w.ringState.replaying, name)
                } else {
                    XCTAssertEqual(a.sessions, 1, name)
                    XCTAssertLessThan(a.fetches, 20, name)
                    XCTAssertEqual(a.term, n % 2 == 1 ? DrainEngine.ResetTerm.stoppedShort.rawValue : "held", "\(name) attempt \(n)")
                }
                live(w, hours: 3, each: 100)
            }
            print("ATTACK \(name): attempts \(out); replaying \(w.ringState.replaying)")
        }
    }

    private func pageWorld(monotonic: Bool = true) -> DrainWorld {
        let w = world(.sorted, per: 4096, uptime: 10 * hour)
        w.phone.hasMonotonic = monotonic
        Pkg7Model.seed(w)
        w.ring.add(100)
        live(w, hours: 3, each: 20)
        return w
    }

    private func rejectedFiles(_ w: DrainWorld) -> Int {
        ((try? w.files.list(w.store.rejectedDirectory)) ?? []).filter { $0.hasSuffix(".orb") }.count
    }

    /// z7g (K3): section 8's page after its read, on the real gate, engine and outbox: wait for the uploads inside the
    /// token's share, CR5, CR6's connect and authentication, then the judgement as the last step before the reset. Each
    /// step takes the given time. With no time to count from (nil), even with nothing left to upload, it stops with the
    /// `judgedLate` text before any step that reaches the ring. `afterRead` runs between the read and the first ask.
    /// z7h (N1-N3): a file in `Outbox/rejected/` stops it before the read and after it, looked for after the outbox, since
    /// a rejection moves the file first; and CR6's state commit comes after the judgement, with the write right behind it.
    /// Returns what stopped the page (nil: the reset was sent) and the steps it reached.
    private func pageAttempt(uploadedAfterMs: UInt64?, cr5Ms: UInt64, connectMs: UInt64, authMs: UInt64, keepsBudget: Bool = true,
                             monotonic: Bool = true, in world: DrainWorld? = nil,
                             afterRead: (DrainWorld) -> Void = { _ in }, answer: (OutboxEntry) -> UploadAction = { _ in .done })
        -> (stop: String?, steps: [String], tookMs: UInt64, w: DrainWorld) {
        let w = world ?? pageWorld(monotonic: monotonic)
        w.enterPairing()
        defer { w.gate.leavePairing() }
        if rejectedFiles(w) > 0 { return ("rejected", [], 0, w) }
        var read = DrainEngine.ResetRead(fromMs: 0, id: "")
        w.setRing { read = DrainEngine.beginResetRead(&$0) }
        let start = w.phone.nowMs(), startMono = w.phone.monotonic()
        XCTAssertEqual(w.session(fromPairing: true, resetRead: read), .ok)
        XCTAssertFalse(w.state.outbox.isEmpty, "the read's batches wait")
        afterRead(w)
        let t0 = w.now
        var steps = ["upload"]
        while true {
            let left = w.engine.resetUploadTimeLeftMs(serial: w.serial)
            let waiting = !w.state.outbox.isEmpty
            if rejectedFiles(w) > 0 { return ("rejected", steps, w.now - t0, w) }
            if keepsBudget && left == nil { return (DrainEngine.ResetTerm.judgedLate.rawValue, steps, w.now - t0, w) }
            if !waiting { break }
            if keepsBudget, let left {
                if left == 0 { return ("upload", steps, w.now - t0, w) }
                w.pass(min(left, 500))
            } else {
                w.pass(500)
            }
            if let after = uploadedAfterMs, w.now - t0 >= after { w.upload(answer) }
        }
        steps.append("CR5"); w.pass(cr5Ms)
        steps.append("CR6"); w.pass(connectMs + authMs)
        if let term = w.engine.resetRefusal(serial: w.serial, end: w.lastEnd ?? .error, sessionStartMs: start,
                                            sessionStartMono: startMono, read: read) {
            return (term.rawValue, steps, w.now - t0, w)
        }
        steps += ["commit", "reset"]
        return (nil, steps, w.now - t0, w)
    }

    /// T42 (z7g, K3): the upload wait's share of the window. A slow outbox runs it out and the page stops before CR5 and
    /// CR6 with nothing reset; an outbox empty within it leaves room for every later step at its longest; a page that
    /// waits longer is still refused `judgedLate`.
    func testT42ASlowOutboxStopsThePageBeforeCR6() {
        let share = DrainEngine.resetUploadShareMs, cr5: UInt64 = 20_000
        let connect = PairingFlow.connectTimeoutMs, auth = 2 * DrainEngine.authTimeoutMs
        XCTAssertEqual(share + cr5 + connect + auth + 5_000, DrainEngine.resetFreshMs, "the shares fill the window")

        let slow = pageAttempt(uploadedAfterMs: nil, cr5Ms: cr5, connectMs: connect, authMs: auth)
        XCTAssertEqual(slow.stop, "upload"); XCTAssertEqual(slow.steps, ["upload"])
        XCTAssertLessThanOrEqual(slow.tookMs, share); XCTAssertGreaterThan(slow.tookMs, share - 5_000)
        XCTAssertFalse(slow.w.state.outbox.isEmpty)
        XCTAssertNotNil(slow.w.engine.resetReadToken(serial: slow.w.serial), "stopped before any judgement")

        let late = pageAttempt(uploadedAfterMs: share + 1_000, cr5Ms: cr5, connectMs: connect, authMs: auth)
        XCTAssertEqual(late.stop, "upload", "1 s past the share"); XCTAssertEqual(late.steps, ["upload"])

        let longest = pageAttempt(uploadedAfterMs: share - 5_000, cr5Ms: cr5, connectMs: connect, authMs: auth)
        XCTAssertNil(longest.stop, "every later step at its longest"); XCTAssertEqual(longest.steps.last, "reset")
        let quick = pageAttempt(uploadedAfterMs: 0, cr5Ms: 500, connectMs: 2_000, authMs: 500)
        XCTAssertNil(quick.stop)

        let ignores = pageAttempt(uploadedAfterMs: share + 10_000, cr5Ms: cr5, connectMs: connect, authMs: auth, keepsBudget: false)
        XCTAssertEqual(ignores.stop, DrainEngine.ResetTerm.judgedLate.rawValue, "a page that ignores the share")
        XCTAssertEqual(ignores.steps, ["upload", "CR5", "CR6"], "refused at the check: no state commit, no write (N1)")
        XCTAssertEqual(quick.steps, ["upload", "CR5", "CR6", "commit", "reset"])

        // The reading itself: whole at the FINAL, 0 from the share on, not taken by asking; nil across a phone restart and
        // once judged.
        let w = quick.w
        XCTAssertNil(w.engine.resetUploadTimeLeftMs(serial: w.serial), "judged: the token is taken")
        let a = slow.w
        XCTAssertEqual(a.engine.resetUploadTimeLeftMs(serial: a.serial), 0)
        a.pass(hour)
        XCTAssertEqual(a.engine.resetUploadTimeLeftMs(serial: a.serial), 0)
        a.phone.rebootPhone()
        XCTAssertNil(a.engine.resetUploadTimeLeftMs(serial: a.serial), "a phone restart")
        print("ATTACK T42: slow stop \(slow.stop ?? "-") after \(slow.tookMs) ms, steps \(slow.steps); longest \(longest.tookMs) ms \(longest.steps); ignoring the share \(ignores.tookMs) ms \(ignores.stop ?? "-")")
    }

    /// T45 (z7g, the Project Agent's #71b5de27): `resetUploadTimeLeftMs` only reads. It neither takes, extends nor changes
    /// the token: the judgement after many calls is the one with no calls, inside the window, at its end and 1 ms past it.
    /// With nothing to count from it gives nil; from the share's end on, past the window too, 0.
    func testT45AskingForTheTimeLeftOnlyReads() {
        func attempt(monotonic: Bool = true) -> (w: DrainWorld, judge: () -> DrainEngine.ResetTerm?) {
            let w = world(.sorted, per: 4096, uptime: 10 * hour)
            w.phone.hasMonotonic = monotonic
            Pkg7Model.seed(w)
            w.ring.add(100)
            live(w, hours: 3, each: 20)
            var read = DrainEngine.ResetRead(fromMs: 0, id: "")
            w.setRing { read = DrainEngine.beginResetRead(&$0) }
            let start = w.phone.nowMs(), startMono = w.phone.monotonic()
            XCTAssertEqual(w.session(resetRead: read), .ok)
            return (w, { w.engine.resetRefusal(serial: w.serial, end: w.lastEnd ?? .error, sessionStartMs: start,
                                               sessionStartMono: startMono, read: read) })
        }
        let f = DrainEngine.resetFreshMs, share = DrainEngine.resetUploadShareMs
        func left(_ w: DrainWorld) -> UInt64? { w.engine.resetUploadTimeLeftMs(serial: w.serial) }
        for judgedAt in [UInt64(0), 1_000, share, f, f + 1, 18 * hour] {
            var terms: [DrainEngine.ResetTerm?] = []
            for calls in [0, 1, 50] {
                let (w, judge) = attempt()
                let token = w.engine.resetReadToken(serial: w.serial)
                XCTAssertNotNil(token)
                for _ in 0 ..< calls { _ = left(w) }
                w.pass(judgedAt)
                for _ in 0 ..< calls {
                    XCTAssertEqual(left(w), judgedAt >= share ? 0 : share - judgedAt, "\(judgedAt) ms after the FINAL")
                }
                XCTAssertEqual(w.engine.resetReadToken(serial: w.serial), token, "\(calls) calls: the token as it was")
                let state = w.ringState
                terms.append(judge())
                XCTAssertEqual(w.ringState, state)
                XCTAssertNil(left(w), "judged: no token")
                XCTAssertEqual(judge(), .judgedLate, "\(calls) calls gave no second judgement")
            }
            XCTAssertEqual(terms, Array(repeating: judgedAt <= f ? nil : .judgedLate, count: 3), "\(judgedAt) ms after the FINAL")
        }
        let (w, _) = attempt()
        XCTAssertNil(w.engine.resetUploadTimeLeftMs(serial: "RING0002"), "another ring")
        XCTAssertNil(DrainEngine(w.engine.deps).resetUploadTimeLeftMs(serial: w.serial), "an app restart")
        w.phone.hasMonotonic = false
        XCTAssertNil(left(w), "no reading now")
        w.phone.hasMonotonic = true
        XCTAssertEqual(left(w), share, "and the token is still there")
        w.phone.rebootPhone()
        XCTAssertNil(left(w), "another boot")
        let (none, _) = attempt(monotonic: false)
        XCTAssertNil(left(none), "no reading at the FINAL: no token")
        let fresh = world(.sorted, per: 4096, uptime: 10 * hour)
        XCTAssertNil(left(fresh), "no read at all")
    }

    /// T46 (z7g, the Project Agent's #df57f164): no time to count from means no step that reaches the ring. However the
    /// token or the reading went missing, with batches waiting or none, the page stops at its first ask: no CR5, no CR6.
    func testT46NoTimeToCountFromStopsThePageBeforeTheRing() {
        let shapes: [(name: String, monotonic: Bool, afterRead: (DrainWorld) -> Void)] = [
            ("no reading at the FINAL", false, { _ in }),
            ("the reading lost after the FINAL", true, { $0.phone.hasMonotonic = false }),
            ("a phone restart", true, { $0.phone.rebootPhone() }),
            ("another session took the token", true, { XCTAssertEqual($0.session(fromPairing: true), .ok) }),
        ]
        for shape in shapes {
            for uploaded in [false, true] {
                let name = "\(shape.name), \(uploaded ? "nothing waits" : "batches wait")"
                var connects = -1
                let a = pageAttempt(uploadedAfterMs: 0, cr5Ms: 500, connectMs: 2_000, authMs: 500, monotonic: shape.monotonic) {
                    shape.afterRead($0)
                    if uploaded { $0.upload() }
                    XCTAssertEqual($0.state.outbox.isEmpty, uploaded, name)
                    XCTAssertNil($0.engine.resetUploadTimeLeftMs(serial: $0.serial), name)
                    connects = $0.ring.connectCalls
                }
                XCTAssertEqual(a.stop, DrainEngine.ResetTerm.judgedLate.rawValue, name)
                XCTAssertEqual(a.steps, ["upload"], "\(name): no CR5, no CR6, no reset")
                XCTAssertEqual(a.tookMs, 0, "\(name): at once")
                XCTAssertEqual(a.w.ring.connectCalls, connects, "\(name): nothing reached the ring")
            }
        }
    }

    /// T47 (z7h, N2 and N3; the checker's D5): the engine judges the reading, not the uploads, so only the page's own look at
    /// `Outbox/rejected/` stops a reset over records the server refused. It stops after the read, also with the outbox
    /// empty, and before the next read, which costs none, until "Retry rejected" has cleared the file.
    func testT47ARejectedBatchStopsThePage() {
        let w = pageWorld()
        var victim: String?
        let page = { (answer: @escaping (OutboxEntry) -> UploadAction) in
            self.pageAttempt(uploadedAfterMs: 0, cr5Ms: 500, connectMs: 2_000, authMs: 500, in: w,
                             afterRead: { victim = $0.state.outbox.first?.batchId }, answer: answer)
        }
        let first = page { $0.batchId == victim ? .reject(code: "bad_batch") : .done }
        XCTAssertEqual(first.stop, "rejected"); XCTAssertEqual(first.steps, ["upload"], "no CR5, no CR6, no commit, no reset")
        XCTAssertTrue(w.state.outbox.isEmpty); XCTAssertEqual(rejectedFiles(w), 1)
        XCTAssertFalse(w.neverUploaded.isEmpty, "records the server never got")
        XCTAssertGreaterThan(w.engine.resetUploadTimeLeftMs(serial: w.serial) ?? 0, 0, "the engine does not see it")
        XCTAssertNotNil(w.engine.resetReadToken(serial: w.serial), "stopped before any judgement")

        let fetches = w.ring.fetchStarts.count, connects = w.ring.connectCalls, state = w.ringState
        let second = page { _ in .done }
        XCTAssertEqual(second.stop, "rejected"); XCTAssertEqual(second.steps, [], "before the read")
        XCTAssertEqual(w.ring.fetchStarts.count, fetches); XCTAssertEqual(w.ring.connectCalls, connects)
        XCTAssertEqual(w.ringState, state, "no read begun")

        XCTAssertNoThrow(try w.store.retryRejected())
        XCTAssertEqual(rejectedFiles(w), 0)
        let third = page { _ in .done }
        XCTAssertNil(third.stop); XCTAssertEqual(third.steps.last, "reset")
        XCTAssertTrue(w.neverUploaded.isEmpty, "the server has every record")
    }

    /// T43 (z7g, K8): the token is one engine's, and one is enough: while the page holds the gate, a session of the ring
    /// on any other engine is skipped before it touches the ring or the state. The App's engines share one gate.
    func testT43TheGateKeepsOtherEnginesOut() {
        let w = world(.sorted, per: 4096, uptime: 10 * hour)
        Pkg7Model.seed(w)
        w.ring.add(100)
        live(w, hours: 3, each: 20)
        w.enterPairing()
        var read = DrainEngine.ResetRead(fromMs: 0, id: "")
        w.setRing { read = DrainEngine.beginResetRead(&$0) }
        let start = w.phone.nowMs(), startMono = w.phone.monotonic()
        XCTAssertEqual(w.session(fromPairing: true, resetRead: read), .ok)
        let other = DrainEngine(w.engine.deps), serial = w.serial
        let before = w.ringState, connects = w.ring.connectCalls
        let out = w.sim.run { await other.runSessionEnded(serial: serial) }
        XCTAssertEqual(out?.outcome, .skipped(.gateHeld))
        XCTAssertEqual(w.ring.connectCalls, connects); XCTAssertEqual(w.ringState, before)
        XCTAssertEqual(other.resetRefusal(serial: serial, end: .caughtUp, sessionStartMs: start, sessionStartMono: startMono,
                                          read: read), .judgedLate, "the other engine has no token")
        XCTAssertNil(w.engine.resetRefusal(serial: serial, end: .caughtUp, sessionStartMs: start, sessionStartMono: startMono, read: read))
        w.gate.leavePairing()
    }

    /// T44 (z7g, K1): a read begun while a session runs is dropped by that session's next commit, whichever it is: ACCEPT
    /// (begun at a fetch that brings new records; the link is lost after it), `persist` (at the closing fetch, which brings
    /// only the marker; FINAL's commit then fails) or FINAL (right before its commit). The id is gone from the state, and the page's own session after it is refused.
    func testT44EveryCommitDropsAReadBegunMidSession() {
        for site in ["ACCEPT", "persist", "FINAL"] {
            func made() -> DrainWorld {
                let w = world(.sorted, per: 32, uptime: 10 * hour)
                Pkg7Model.seed(w)
                w.ring.add(100)
                live(w, hours: 3, each: 20)
                return w
            }
            // The same session in a twin world, to know its fetches and ids.
            let twin = made()
            XCTAssertEqual(twin.session(), .ok)
            let w = made()
            var read = DrainEngine.ResetRead(fromMs: 0, id: "")
            let begin = { w.setRing { read = DrainEngine.beginResetRead(&$0) } }
            let target = site == "ACCEPT" ? w.ring.fetchStarts.count + 2 : twin.ring.fetchStarts.count
            let last = twin.ids.count, ring = w.ring
            if site == "FINAL" { w.ids.onUUID = { if $0 == last { begin() } } }
            if site == "persist" { w.ids.onUUID = { if $0 == last { w.faulty.refuse = { _ in true } } } }
            if site != "FINAL" {
                ring.fetchMode = { n, _ in
                    if n == target { begin() }
                    if site == "ACCEPT", n == target + 1 { ring.failWrite = ring.writeCalls + 1 }
                    return .normal
                }
            }
            let o = w.session()
            ring.fetchMode = { _, _ in .normal }; ring.failWrite = nil; w.ids.onUUID = nil; w.faulty.refuse = nil
            XCTAssertEqual(o == .ok, site == "FINAL", "\(site): only FINAL's shape commits its FINAL")
            XCTAssertFalse(read.id.isEmpty, "\(site): begun")
            XCTAssertNil(w.ringState.resetReadId, "\(site): dropped (that session \(o))")
            XCTAssertNil(w.ringState.resetReadDone, site)
            w.upload()
            let start = w.phone.nowMs(), startMono = w.phone.monotonic()
            let own = w.session(resetRead: read)
            XCTAssertEqual(own, .ok, site)
            XCTAssertNil(w.engine.resetReadToken(serial: w.serial), site)
            XCTAssertEqual(w.engine.resetRefusal(serial: w.serial, end: w.lastEnd ?? .error, sessionStartMs: start,
                                                 sessionStartMono: startMono, read: read), .reReadIncomplete, site)
            print("ATTACK T44 \(site): that session \(o); the page's session after it refused")
        }
    }

    /// z7f (J5): CR4 is not offered before Device run 1 shows [M 8] sorted order and rule T firing on the owner's ring
    /// (section 8); flipping it is a visible one-line commit a review can gate on.
    func testCR4IsNotOfferedBeforeDeviceRun1() {
        XCTAssertFalse(DrainEngine.controlledResetOffered)
    }

    /// T41 (J1 fix 2; the Project Agent's #d990f35f, #b232f402 and its approval of the token): the token on the engine.
    /// Each shape begins a read and, unless it says otherwise, completes it in one caught-up session the page runs for it
    /// (`resetRead:`). It then judges as the page does: `engine.resetRefusal(serial:...)` takes the engine's token and
    /// reads the stored state and the phone's monotonic clock itself.
    /// - The token: this read's id, this ring's serial, the FINAL's monotonic reading.
    /// - A wall-clock step of 2 h forward or back between the FINAL and the judgement: held.
    /// - An app restart (a new engine on the same state, no token), a phone restart: `judgedLate`.
    /// - A sleep: the injected monotonic clock runs 18 h on while nothing runs (as Darwin's CLOCK_MONOTONIC does):
    ///   `judgedLate`.
    /// - The window's edges, from the FINAL, after a reset connect that fails at its 30 s timeout: held at exactly
    ///   `resetFreshMs`, `judgedLate` 1 ms later.
    /// - Another session between, inside and outside the window: `reReadIncomplete` (its FINAL cleared
    ///   `reset_read_done`). A session cut before its FINAL took the token: `judgedLate`.
    /// - No token without completion: the page's session with no read pending, or ending at the pass limit, leaves none.
    /// - Only the page's own session: a session not run for the read (a background sync) that completes it leaves no
    ///   token, and the page refuses `judgedLate`.
    /// - Single use: a second judgement, after a held one or a refused one, is `judgedLate`.
    /// - A phone with no monotonic clock: no token, `judgedLate`.
    func testT41TheTokenOnTheEngine() {
        let f = DrainEngine.resetFreshMs
        struct Begun { let w: DrainWorld; let read: DrainEngine.ResetRead; let start: UInt64; let startMono: MonoReading? }
        func begin(per: Int = 4096, records: Int = 100, monotonic: Bool = true) -> Begun {
            let w = world(.sorted, per: per, uptime: 10 * hour)
            w.phone.hasMonotonic = monotonic
            Pkg7Model.seed(w)
            w.ring.add(records)
            live(w, hours: 3, each: 20)
            var read = DrainEngine.ResetRead(fromMs: 0, id: "")
            w.setRing { read = DrainEngine.beginResetRead(&$0) }
            return Begun(w: w, read: read, start: w.phone.nowMs(), startMono: w.phone.monotonic())
        }
        func attempt(monotonic: Bool = true, file: StaticString = #filePath, line: UInt = #line) -> Begun {
            let b = begin(monotonic: monotonic)
            XCTAssertEqual(b.w.session(resetRead: b.read), .ok, file: file, line: line)
            XCTAssertEqual(b.w.lastEnd, .caughtUp, file: file, line: line)
            XCTAssertEqual(b.w.ringState.resetReadDone, b.read.id, file: file, line: line)
            return b
        }
        func judge(_ b: Begun, _ engine: DrainEngine? = nil, read: DrainEngine.ResetRead? = nil) -> DrainEngine.ResetTerm? {
            (engine ?? b.w.engine).resetRefusal(serial: b.w.serial, end: .caughtUp, sessionStartMs: b.start,
                                                sessionStartMono: b.startMono, read: read ?? b.read)
        }
        func token(_ b: Begun) -> DrainEngine.ResetReadToken? { b.w.engine.resetReadToken(serial: b.w.serial) }
        do {
            let b = attempt()
            let t = token(b), now = b.w.phone.monotonic()
            XCTAssertNotNil(now)
            XCTAssertEqual(t?.id, b.read.id)
            XCTAssertEqual(t?.serial, b.w.serial)
            XCTAssertEqual(t?.mono.bootId, now?.bootId)
            XCTAssertLessThanOrEqual(t?.mono.ms ?? .max, now?.ms ?? 0)
        }
        for step in [Int64(2 * hour), -Int64(2 * hour)] {
            let b = attempt()
            b.w.phone.offsetMs = step
            XCTAssertNil(judge(b), "wall step \(step)")
        }
        do {
            let b = attempt()
            XCTAssertEqual(judge(b, DrainEngine(b.w.engine.deps)), .judgedLate, "an app restart")
        }
        do {
            let b = attempt()
            b.w.phone.rebootPhone()
            XCTAssertEqual(judge(b), .judgedLate, "a phone restart")
        }
        do {
            let b = attempt()
            b.w.pass(18 * hour)
            XCTAssertEqual(judge(b), .judgedLate, "a sleep of 18 h")
        }
        for past in [UInt64(0), 1] {
            let b = attempt()
            guard let final = token(b)?.mono else { XCTFail("no token, \(past) ms past"); continue }
            let ring = b.w.ring
            ring.connectMode = .fail
            ring.connectMs = DrainEngine.connectTimeoutMs
            let failed: Bool? = b.w.sim.run { do { try await ring.connect(); return false } catch { return true } }
            XCTAssertEqual(failed, true)
            guard let now = b.w.phone.monotonic() else { XCTFail("no monotonic reading, \(past) ms past"); continue }
            let spent = now.ms - final.ms
            XCTAssertGreaterThanOrEqual(spent, DrainEngine.connectTimeoutMs)
            b.w.pass(f - spent + past)
            XCTAssertEqual(judge(b), past == 0 ? nil : .judgedLate, "\(past) ms past the window")
            if past == 0 { print("ATTACK T41 the window: the failed connect took \(spent) ms of the \(f) ms") }
        }
        for outside in [false, true] {
            let b = attempt()
            guard let final = token(b)?.mono else { XCTFail("no token, outside \(outside)"); continue }
            if outside { b.w.pass(f) }
            XCTAssertEqual(b.w.session(), .ok)
            guard let now = b.w.phone.monotonic() else { XCTFail("no monotonic reading, outside \(outside)"); continue }
            let gone = now.ms - final.ms
            XCTAssertEqual(gone > f, outside, "the session ended \(gone) ms after the FINAL")
            XCTAssertNil(b.w.ringState.resetReadDone)
            XCTAssertEqual(judge(b), .reReadIncomplete, "another session, outside \(outside)")
        }
        do {
            let b = attempt()
            b.w.ring.connectMode = .fail
            XCTAssertNotEqual(b.w.session(), .ok)
            XCTAssertEqual(b.w.ringState.resetReadDone, b.read.id, "no FINAL")
            XCTAssertEqual(judge(b), .judgedLate, "the cut session took the token")
        }
        do {
            let b = attempt()
            XCTAssertNil(judge(b))
            XCTAssertEqual(b.w.session(resetRead: b.read), .ok)
            XCTAssertNil(token(b), "the page's session with no read pending")
        }
        do {
            let b = begin(per: 8, records: 2_000)
            XCTAssertEqual(b.w.session(resetRead: b.read), .ok)
            XCTAssertEqual(b.w.lastEnd, .passLimit)
            XCTAssertTrue(b.w.ringState.replaying)
            XCTAssertNil(token(b), "a pass-limit FINAL completes nothing")
        }
        do {
            let b = begin()
            XCTAssertEqual(b.w.session(), .ok)
            XCTAssertEqual(b.w.ringState.resetReadDone, b.read.id, "the background session completed the read")
            XCTAssertNil(token(b))
            XCTAssertEqual(judge(b), .judgedLate, "only the page's own session")
        }
        do {
            let b = attempt()
            XCTAssertNil(judge(b))
            XCTAssertEqual(judge(b), .judgedLate, "used once, held")
        }
        do {
            let b = attempt()
            XCTAssertEqual(judge(b, read: .init(fromMs: b.read.fromMs, id: "another")), .reReadIncomplete)
            XCTAssertEqual(judge(b), .judgedLate, "used once, refused")
        }
        do {
            let b = attempt(monotonic: false)
            XCTAssertNil(token(b))
            XCTAssertEqual(judge(b), .judgedLate, "no monotonic clock")
        }
    }
}
