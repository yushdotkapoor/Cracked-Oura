// PKG-7 z7d delta check (scratch only): the checker's attacks A1-A13 and A3b (pkg7-check-z6.md, Appendix B) on z7d,
// and B1-B9 on z7d's new surfaces. Prints ATTACK lines; `VIOL` marks a check where CR4 held while the ring still held
// records no batch sealed. `report` judges z7's terms on the session itself (Pkg7Model.cr4, the pre-check), or with
// PKG7_ATTEMPT=1 (or `attempt: true`) (b)'s whole flow (Pkg7Model.attempt: beginResetRead, sessions, resetSafe).
// A12 asserts (no VIOL); the rest prints.
import XCTest
@testable import RingCore

final class Pkg7CheckerAttackTests: XCTestCase {
    private let attemptMode = ProcessInfo.processInfo.environment["PKG7_ATTEMPT"] == "1"
    private var assertNoViol = false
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

    /// The pairing as z6 leaves it (Pkg7Model.seed: epoch and mono in the phone's clock, the clean time R2's page now).
    private func seed(_ w: DrainWorld, cleanBefore: UInt64? = nil) {
        Pkg7Model.seed(w)
        if let c = cleanBefore { w.setRing { $0.cleanBeforeMs = c } }
    }

    @discardableResult
    private func report(_ name: String, _ w: DrainWorld, _ k: Int, attempt: Bool? = nil,
                        during: ((Int) -> Void)? = nil) -> (pred: Bool, unsealed: Int) {
        let useAttempt = attempt ?? attemptMode
        var pred = false, how = ""
        if useAttempt {
            var n = 0
            let a = Pkg7Model.attempt(w) { _ in n += 1; during?(n) }
            pred = a.held
            how = "attempt \(a.end) sessions \(a.sessions) fetches \(a.fetches) complete \(a.complete)"
        } else {
            let start = w.phone.nowMs(), startMono = w.phone.monotonic()
            let outcome = w.session()
            pred = outcome == .ok && w.lastEnd == .caughtUp && Pkg7Model.cr4(w.ringState, start, startMono)
            how = "\(outcome) \(w.lastEnd.map { "\($0)" } ?? "-")"
        }
        w.upload()
        let sealed = Set(w.sealedRecords().map { SimRing.uid(ofBody: $0.body) })
        let r = w.ringState
        // As the model: the closing tail fetch's newest `tailPerFlush` records are CR3's (the page says they are lost).
        let tail = Set(w.ring.store.suffix(w.ring.tailPerFlush).map(\.uid))
        let unsealed = w.ring.store.filter { !sealed.contains($0.uid) && !tail.contains($0.uid) }
        let lines = w.log.lines.filter { $0.contains("restart") || $0.contains("rebase") || $0.contains("clock:") || $0.contains("ahead:") }
            .map { $0.replacingOccurrences(of: "drain: ", with: "") }
        let viol = pred && !unsealed.isEmpty
        print("ATTACK \(name) order \(w.ring.order) s\(k): \(how) predicate \(pred) unsealed \(unsealed.count) (below cursor \(unsealed.filter { $0.ringMs < r.cursorMs }.count)) restartSeen \(r.restartSeenMs != nil) frozen \(r.frozenSinceMs != nil) note \(r.restart.map { "cb \($0.counterBack) ahead \($0.ahead) done \($0.crossoverDone)" } ?? "-") replaying \(r.replaying) span \(r.clockEpoch.map { "\($0.spanMs / 1000)s" } ?? "-")\(viol ? " VIOL" : "") \(Array(Set(lines)).sorted())")
        if assertNoViol { XCTAssertFalse(viol, "\(name) order \(w.ring.order) s\(k): CR4 held over \(unsealed.count) unsealed") }
        w.log.clear()
        return (pred, unsealed.count)
    }

    private func live(_ w: DrainWorld, hours: Int, each: Int) {
        for _ in 0 ..< hours {
            w.pass(hour)
            w.ring.add(each)
        }
    }

    func testA1DriftBeyondTheModel() {
        for drift: Int64 in [200, -200, 500, -500] {
            for gapH in [3, 24, 72] {
                let w = world(.sorted, uptime: 40 * hour, drift: drift)
                seed(w)
                w.ring.add(100)
                var holds = 0, seen = 0, viol = 0
                for k in 1 ... 12 {
                    let (p, u) = report("drift \(drift) gap \(gapH)h", w, k)
                    if p { holds += 1 }
                    if p && u > 0 { viol += 1 }
                    if w.ringState.restartSeenMs != nil { seen += 1 }
                    live(w, hours: gapH, each: 2)
                }
                print("ATTACKSUM drift \(drift) ppm gap \(gapH) h: holds \(holds)/12 restartSeen-sessions \(seen) viol \(viol)")
            }
        }
    }

    func testA2ToleranceAndDriftResidual() {
        for (drift, gapDays) in [(Int64(0), 230), (100, 230), (200, 230), (500, 90), (500, 40), (1000, 45), (200, 6), (500, 6)] {
            for order in [SimRing.Order.sorted, .filter] {
                let w = world(order, uptime: 61 * 60_000, drift: drift)
                seed(w)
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
                report("residual drift \(drift) gap \(gapDays)d", w, 2)
                for k in 3 ... 5 { w.pass(day); w.ring.add(3); report("residual drift \(drift) gap \(gapDays)d", w, k) }
            }
        }
    }

    /// As z5's A3; "unlinked" restarts the phone with the step (z6's monotonic clock then links nothing).
    func testA3ClockStepThatHidesARestart() {
        let life: Int64 = 10 * 3_600_000 + 30 * 60_000
        for unlinked in [false, true] {
            for (label, step) in [("exact", life), ("within 30 s", life - 30_000), ("within 5 s", life - 5_000), ("2 h more (the ahead probe)", life + 2 * 3_600_000)] {
                for order in [SimRing.Order.sorted, .filter] {
                    let name = "clock step \(label) \(unlinked ? "unlinked" : "linked")"
                    let w = world(order, uptime: 10 * hour)
                    seed(w)
                    w.ring.add(100)
                    report(name, w, 1)
                    w.pass(30 * 60_000)
                    w.ring.reboot()
                    live(w, hours: 12, each: 20)
                    if unlinked { w.phone.rebootPhone() }
                    w.phone.offsetMs = -step
                    report(name, w, 2)
                    live(w, hours: 3, each: 20)
                    report(name, w, 3)
                }
            }
        }
    }

    /// A3's window (M06 check): an unlinked phone step back that misses the restart's jump by `miss` (jump = miss), over
    /// a comparison of `gapH` + 0.5 h. Hidden while |miss| <= tol; a restart above it, a freeze below -tol.
    func testA3bHiddenRestartWindow() {
        let life: Int64 = 10 * 3_600_000 + 30 * 60_000
        for gapH in [12, 24, 72, 165] {
            for miss: Int64 in [0, 20_000, -20_000, 60_000, -60_000, 150_000, -150_000, 500_000, -500_000, 1_100_000, -1_100_000] {
                let name = "window gap \(gapH)h miss \(miss / 1000)s"
                let w = world(.sorted, uptime: 10 * hour)
                seed(w)
                w.ring.add(100)
                report(name, w, 1)
                w.pass(30 * 60_000)
                w.ring.reboot()
                live(w, hours: gapH, each: 2)
                w.phone.rebootPhone()
                w.phone.offsetMs = -(life - miss)
                let (p2, u2) = report(name, w, 2)
                live(w, hours: 3, each: 2)
                let (p3, u3) = report(name, w, 3)
                print("ATTACKSUM window gap \(gapH)h miss \(miss / 1000)s: s2 \(p2 && u2 > 0 ? "VIOL" : p2 ? "holds" : "refused") s3 \(p3 && u3 > 0 ? "VIOL" : p3 ? "holds" : "refused") restartSeen \(w.ringState.restartSeenMs != nil)")
            }
        }
    }

    /// z5's A4 under rule CLEAN: the clean time is the pairing phone's own R2 time, so the skew moves both sides.
    func testA4PhoneServerSkewWithAShortBoot() {
        for skewH: Int64 in [0, 2, -2] {
            for order in [SimRing.Order.sorted, .filter] {
                let w = world(order, uptime: 30_000)
                w.phone.offsetMs = -skewH * 3_600_000
                seed(w)
                w.ring.add(20)
                report("skew \(skewH)h", w, 1)
                w.pass(5_000)
                w.ring.reboot()
                w.pass(20_000)
                w.ring.add(15)
                w.pass(65 * hour)
                w.ring.add(100)
                report("skew \(skewH)h", w, 2)
            }
        }
    }

    /// z5's A5 under z6: the main-era pairing gets its clean time from the server (the CLI's value, adopted with the
    /// 5-min check and 10 min off). "correct" is the reset time; "late" is a CLI value 2 h after it (an operator error).
    func testA5MigrationWithALateCutover() {
        for (label, lateMs) in [("server value at the reset", Int64(0)), ("server value 2 h after the reset (CLI error)", Int64(2 * hour))] {
            for order in [SimRing.Order.sorted, .filter] {
                let w = world(order, uptime: 10 * hour)
                let resetAt = w.now
                func mainEra() { w.setRing { $0.clockEpoch = nil; $0.restartSeenMs = nil; $0.restart = nil; $0.cleanBeforeMs = nil; $0.cleanFrame = nil } }
                w.ring.add(100)
                report("migration \(label)", w, 1); mainEra()
                w.pass(30 * 60_000)
                w.ring.reboot()
                live(w, hours: 12, each: 20)
                report("migration \(label)", w, 2); mainEra()
                let phoneNow = w.phone.nowMs(), mono = w.phone.monotonic(), serverNow = w.now
                print("ATTACK migration \(label) order \(order): the CLI (G4) accepts it \(Pkg7Model.cliAccepts(w, UInt64(Int64(resetAt) + lateMs))), its bound \(Pkg7Model.cliCleanBound(w).map { Int64($0) - Int64(resetAt) } as Any) ms from the reset")
                w.setRing { DrainEngine.adoptCleanBefore(&$0, serverValueMs: UInt64(Int64(resetAt) + lateMs), serverNowMs: serverNow, phoneNowMs: phoneNow, mono: mono) }
                live(w, hours: 3, each: 20)
                report("migration \(label)", w, 3)
                live(w, hours: 3, each: 20)
                report("migration \(label)", w, 4)
            }
        }
    }

    func testA6TwoRestartsInOneGapAndAStallThenARestart() {
        for order in [SimRing.Order.sorted, .filter] {
            let w = world(order, uptime: 10 * hour)
            seed(w)
            w.ring.add(100)
            report("two in one gap", w, 1)
            live(w, hours: 2, each: 20)
            w.ring.reboot()
            live(w, hours: 3, each: 20)
            w.ring.reboot()
            live(w, hours: 2, each: 20)
            for k in 2 ... 5 {
                report("two in one gap", w, k)
                live(w, hours: 3, each: 20)
            }
        }
        for order in [SimRing.Order.sorted, .filter] {
            let w = world(order, uptime: 10 * hour)
            seed(w)
            w.ring.add(100)
            report("stall then restart", w, 1)
            live(w, hours: 1, each: 20)
            w.ring.bootAtMs += 2 * hour
            w.pass(2 * hour)
            live(w, hours: 1, each: 20)
            w.ring.reboot()
            live(w, hours: 2, each: 20)
            for k in 2 ... 8 {
                report("stall then restart", w, k)
                live(w, hours: 3, each: 20)
            }
        }
    }

    func testA7ClockStepsLiveness() {
        for unlinked in [false, true] {
            for (label, step) in [("forward 10 s", Int64(10_000)), ("back 60 s", -60_000), ("back 10 s", -10_000), ("forward 9 min", 540_000)] {
                let w = world(.sorted, uptime: 40 * hour)
                seed(w)
                w.ring.add(100)
                var holds: [Int] = []
                for k in 1 ... 40 {
                    if k == 3 { if unlinked { w.phone.rebootPhone() }; w.phone.offsetMs = step }
                    if report("step \(label) \(unlinked ? "unlinked" : "linked")", w, k).pred { holds.append(k) }
                    live(w, hours: 3, each: 5)
                }
                print("ATTACKSUM step \(label) \(unlinked ? "unlinked" : "linked"): predicate held in \(holds.count)/40 sessions \(holds)")
            }
        }
    }

    func testA8SessionCutBeforeFinalAfterARestart() {
        for order in [SimRing.Order.sorted, .filter] {
            let w = world(order, uptime: 10 * hour)
            seed(w)
            w.ring.add(100)
            report("cut before final", w, 1)
            w.pass(30 * 60_000)
            w.ring.reboot()
            live(w, hours: 12, each: 20)
            w.ring.failWrite = w.ring.writeCalls + 4
            report("cut before final", w, 2)
            w.ring.failWrite = nil
            for k in 3 ... 4 {
                live(w, hours: 3, each: 20)
                report("cut before final", w, k)
            }
        }
    }

    func testA9AStalledCounter() {
        for order in [SimRing.Order.sorted, .filter, .storageOrder] {
            let w = world(order, uptime: 10 * hour)
            seed(w)
            w.ring.add(100)
            report("stall 3 h", w, 1)
            live(w, hours: 1, each: 20)
            w.ring.bootAtMs += 3 * hour
            w.pass(3 * hour)
            live(w, hours: 2, each: 20)
            for k in 2 ... 5 {
                report("stall 3 h", w, k)
                live(w, hours: 3, each: 20)
            }
        }
    }

    func testA10TheCleanMargin() {
        for order in [SimRing.Order.sorted, .filter] {
            let w = world(order, uptime: 90_000, drift: 100)
            seed(w)
            w.ring.add(20)
            report("margin", w, 1)
            w.pass(10_000)
            w.ring.reboot()
            for _ in 0 ..< 10 {
                w.pass(10_000)
                w.ring.add(1)
            }
            for _ in 0 ..< 9 {
                w.pass(day)
                w.ring.add(3)
            }
            report("margin", w, 2)
        }
    }

    func testA11TheOldTopsTolerance() {
        for order in [SimRing.Order.sorted, .filter] {
            let w = world(order, uptime: 30 * hour, drift: 100)
            seed(w)
            w.ring.add(100)
            report("old top tol", w, 1)
            w.pass(10 * day)
            let top = w.ring.counterNow()
            w.ring.add(1)
            w.ring.reboot()
            w.pass(hour)
            w.ring.add(5)
            report("old top tol", w, 2)
            w.pass(7 * hour)
            w.ring.add(5)
            report("old top tol", w, 3)
            while w.ring.counterNow() + 2 * day < top { w.pass(day); w.ring.add(3) }
            let toTarget = (top - 40_000) - w.ring.counterNow()
            w.pass(toTarget * 1_000_000 / 1_000_100)
            w.ring.add(1)
            report("old top tol", w, 4)
            w.pass(20_000)
            w.ring.add(1)
            w.pass(300_000)
            w.ring.add(10, step: 20_000)
            for k in 5 ... 8 {
                report("old top tol", w, k)
                live(w, hours: 3, each: 20)
            }
        }
    }

    // MARK: A12: a first link trusts one own 0x42

    /// The next session's fetch 1 starts with a copy of this session's own 0x42 whose ring_ms is `shiftMs` too high
    /// (a transit corruption of the time field; the seconds it carries are intact, so it is "own"). The true copy
    /// follows in the same fetch. F8's rule keeps the first.
    private func corruptOwnInFetch1(_ w: DrainWorld, shiftMs: UInt64, inPlace: Bool = false, lowerMs: UInt64 = 0) {
        let ring = w.ring
        let first = ring.fetchStarts.count + 1
        ring.fetchMode = { k, start in
            guard k == first, let own = ring.store.last(where: { $0.tag == 0x42 }) else { return .normal }
            let all = ring.available(from: start)
            let recs = Array(all.prefix(ring.perFetch))
            let left = UInt32(clamping: (all.count - recs.count) * 16)
            let copy = SimRing.Stored(ringMs: own.ringMs + shiftMs - lowerMs, tag: own.tag, uid: own.uid, body: own.body)
            // inPlace: the one delivery of the own 0x42 arrives with its time field damaged (no true copy in the fetch).
            if inPlace, !recs.contains(where: { $0.uid == own.uid }) { return .normal }
            let sent = inPlace ? recs.map { $0.uid == own.uid ? copy : $0 } : [copy] + recs
            let c = sent.count
            return .notifications(SimRing.chunks(sent, size: ring.chunkBytes)
                                  + [[0x2f, 0x0a, 0x42, UInt8(c & 0xff), UInt8(c >> 8 & 0xff), 100,
                                      UInt8(left & 0xff), UInt8(left >> 8 & 0xff), UInt8(left >> 16 & 0xff), UInt8(left >> 24 & 0xff), 0x00, 0x00]])
        }
    }

    private func reanchor(_ w: DrainWorld, _ server: UInt64?) -> Bool {
        let phoneNow = w.phone.nowMs(), serverNow = w.now, mono = w.phone.monotonic()
        var done = false
        w.setRing { done = DrainEngine.reanchor(&$0, serverValueMs: server, serverNowMs: serverNow, phoneNowMs: phoneNow, mono: mono) }
        return done
    }

    /// A real restart that leaves the new boot's first records below the cursor (L1: the new counter passes the old
    /// reference counter before the next session, so the counter did not go back and re-anchor's guard passes). The
    /// owner re-anchors. The next FINAL is a first link: with a corrupted own 0x42 it measures the counter's zero
    /// `shift` early, and nothing compares it. Control: shift 0.
    func testA12FirstLinkAfterAReanchor() {
        assertNoViol = true
        defer { assertNoViol = false }
        for (shift, inPlace, tail) in [(UInt64(0), false, 0), (10 * hour, false, 0), (10 * hour, true, 0), (2 * hour, true, 0),
                                       (UInt64(0), true, 3), (10 * hour, true, 3), (2 * hour, true, 3)] {
            for order in [SimRing.Order.sorted, .filter] {
                let name = "first link after re-anchor shift \(shift / hour)h\(inPlace ? " in place" : " copy first") tail \(tail)"
                let w = world(order, uptime: 2 * hour)
                if tail > 0 { w.ring.tailPerFlush = tail }
                seed(w)
                let server = Pkg7Model.serverValue(w)
                w.ring.add(100)
                report(name, w, 1)
                w.pass(30 * 60_000)
                w.ring.reboot()
                live(w, hours: 3, each: 20)          // the new counter (3 h) passes the old reference's (2 h)
                report(name, w, 2)
                let done = reanchor(w, server)
                print("ATTACK \(name) order \(order): reanchor \(done) counterBack \(w.ringState.restart?.counterBack as Any)")
                live(w, hours: 1, each: 20)
                if shift > 0 { corruptOwnInFetch1(w, shiftMs: shift, inPlace: inPlace) }
                report(name, w, 3)
                w.ring.fetchMode = { _, _ in .normal }
                live(w, hours: 3, each: 20)
                report(name, w, 4)
            }
        }
    }

    /// A take-over by a new phone (RA6's new entry reads from 0, adopts the server's clean time) on a ring that restarted
    /// after the reset. Filter order, 32 a fetch: the read from 0 leaves the new boot's records below the old ones'
    /// cursor (L3). The first FINAL is a first link. Control: shift 0.
    func testA12FirstLinkAfterATakeOver() {
        assertNoViol = true
        defer { assertNoViol = false }
        for shift: UInt64 in [0, 20 * hour] {
            for order in [SimRing.Order.filter, .sorted] {
                let name = "first link after take-over shift \(shift / hour)h"
                let w = world(order, per: 32, uptime: 40 * hour)
                seed(w)
                let server = Pkg7Model.serverValue(w)
                w.ring.add(100)
                report(name, w, 1)
                w.pass(30 * 60_000)
                w.ring.reboot()
                live(w, hours: 12, each: 20)
                Pkg7Model.takeOverNewPhone(w, serverValue: server, skewMs: 0)
                print("ATTACK \(name) order \(order): adopted \(w.ringState.cleanBeforeMs != nil)")
                if shift > 0 { corruptOwnInFetch1(w, shiftMs: shift) }
                report(name, w, 2)
                w.ring.fetchMode = { _, _ in .normal }
                live(w, hours: 3, each: 20)
                report(name, w, 3)
            }
        }
    }
    /// The migration of a pairing made before PKG-7 (z6 section 4.2): a restart under main leaves the new boot's first
    /// records below the cursor (L1); the first ring-object read after the update adopts the server's clean time and
    /// clears the chain, keeping the cursor. The next FINAL is a first link; its own 0x42 arrives with the time field
    /// damaged by `shift`. Control: shift 0.
    func testA12FirstLinkAfterTheMigration() {
        assertNoViol = true
        defer { assertNoViol = false }
        for shift: UInt64 in [0, 10 * hour] {
            for order in [SimRing.Order.sorted, .filter] {
                let name = "first link after migration shift \(shift / hour)h in place tail 3"
                let w = world(order, uptime: 2 * hour)
                w.ring.tailPerFlush = 3
                let resetAt = w.now
                func mainEra() { w.setRing { $0.clockEpoch = nil; $0.restartSeenMs = nil; $0.restart = nil; $0.cleanBeforeMs = nil; $0.cleanFrame = nil } }
                w.ring.add(100)
                report(name, w, 1); mainEra()
                w.pass(30 * 60_000)
                w.ring.reboot()
                live(w, hours: 3, each: 20)
                report(name, w, 2); mainEra()
                let phoneNow = w.phone.nowMs(), mono = w.phone.monotonic(), serverNow = w.now
                var adopted = false
                w.setRing { adopted = DrainEngine.adoptCleanBefore(&$0, serverValueMs: resetAt, serverNowMs: serverNow, phoneNowMs: phoneNow, mono: mono) }
                print("ATTACK \(name) order \(order): adopted \(adopted)")
                live(w, hours: 1, each: 20)
                if shift > 0 { corruptOwnInFetch1(w, shiftMs: shift, inPlace: true) }
                report(name, w, 3)
                w.ring.fetchMode = { _, _ in .normal }
                live(w, hours: 3, each: 20)
                report(name, w, 4)
            }
        }
    }
    // MARK: A13: a take-over by a new phone drops a pending crossover

    /// A restart proven with the counter back leaves `restart` pending (E2 will re-read from 0 once the new counter
    /// passes the old top). A take-over by a new phone (RA6's new entry; Pkg7Model.takeOverNewPhone) starts with
    /// `restart` nil: its read from 0 puts the cursor at the old top, the ring rules re-read while nothing new comes,
    /// and at the crossover no re-read is owed, so what the new boot wrote after the last re-read and below the old top
    /// stays below the cursor. Controls: no take-over; a take-over on the same phone (the entry kept).
    func testA13TakeOverDropsAPendingCrossover() {
        for mode in ["none", "same phone", "new phone"] {
            for order in [SimRing.Order.sorted, .filter] {
                let name = "take-over \(mode) during a pending crossover"
                let w = world(order, uptime: 30 * hour)
                seed(w)
                let server = Pkg7Model.serverValue(w)
                w.ring.add(100)
                report(name, w, 1)
                w.pass(30 * 60_000)
                w.ring.reboot()
                live(w, hours: 3, each: 20)
                report(name, w, 2)                      // the restart, counter back: E2 owed at the crossover
                print("ATTACK \(name) order \(order): restart \(String(describing: w.ringState.restart))")
                if mode == "new phone" { Pkg7Model.takeOverNewPhone(w, serverValue: server, skewMs: 0) }
                if mode == "same phone" { Pkg7Model.takeOverSamePhone(w) }
                var k = 3
                while k < 20 {
                    report(name, w, k)
                    live(w, hours: 3, each: 20)
                    k += 1
                }
            }
        }
    }

    // MARK: z7d's new surfaces (B1-B9)

    private func tag(_ r: (pred: Bool, unsealed: Int)) -> String { r.pred && r.unsealed > 0 ? "VIOL" : r.pred ? "held" : "refused" }

    /// A3's unlinked hidden restart (F6: a phone restart plus a step back that matches the old boot's life within `miss`),
    /// then ordinary syncs and (b)'s attempts. A re-read from 0 delivers every record in sorted order; in filter order with
    /// the old boot above one fetch (L3's shadow) it reads the old boot's records only, so the new boot's records below the
    /// old top stay unread. Gap 12 h: the crossover is past at s2; gap 3 h: it comes at about s5.
    func testB1HiddenRestartUnderTheReRead() {
        for gapH in [12, 3] {
            for miss: Int64 in [0, 5_000] {
                for (order, per) in [(SimRing.Order.sorted, 4096), (.sorted, 32), (.filter, 4096), (.filter, 32), (.storageOrder, 32)] {
                    let name = "B1 hidden restart gap \(gapH)h miss \(miss / 1000)s per \(per)"
                    let w = world(order, per: per, uptime: 10 * hour)
                    seed(w)
                    w.ring.add(100)
                    report(name, w, 1, attempt: false)
                    w.pass(30 * 60_000)
                    let life = Int64(w.ring.counterNow())
                    w.ring.reboot()
                    live(w, hours: gapH, each: 20)
                    w.phone.rebootPhone()
                    w.phone.offsetMs = -(life - miss)
                    var pre: [String] = []
                    for k in 2 ... 6 {
                        pre.append(tag(report(name, w, k, attempt: false)))
                        live(w, hours: 3, each: 20)
                    }
                    let a7 = report(name, w, 7, attempt: true)
                    live(w, hours: 3, each: 20)
                    let a8 = report(name, w, 8, attempt: true)
                    print("ATTACKSUM \(name) order \(order): pre-check s2-s6 \(pre) attempt s7 \(tag(a7)) s8 \(tag(a8))")
                }
            }
        }
    }

    /// Residual (a) in filter order. A record stored 3 s ahead of the counter (inside the reach's 5 s, so no ahead note)
    /// becomes the cursor in a session whose clock the ring does not log; what the ring writes below it next stays unread.
    /// (b)'s re-read from 0 meets the same record at a fetch's end when the records before it fill the first fetch: the
    /// cursor jumps onto it and the records below it, stored after it, are never delivered. `n` moves its place in storage.
    func testB2AStoredAheadRecordAtAFetchBoundary() {
        for order in [SimRing.Order.filter, .sorted] {
            for n in 27 ... 33 {
                let name = "B2 stored 3 s ahead after \(n) records per 32"
                let w = world(order, per: 32, uptime: 10 * hour)
                seed(w)
                w.ring.add(n)
                report(name, w, 1, attempt: false)
                w.pass(60_000)
                w.ring.addStored(ringMs: w.ring.counterNow() + 3_000)
                let clocks = w.ring.clockCommands
                w.ring.logsClock = { $0 != clocks + 1 }      // s2's clock command is not logged
                report(name, w, 2, attempt: false)          // the cursor moves onto the stored record
                w.ring.add(3, step: 500)                    // below it
                w.pass(20_000)                              // the counter passes it
                w.ring.add(2)
                let p3 = report(name, w, 3, attempt: false)
                let a4 = report(name, w, 4, attempt: true)
                print("ATTACKSUM \(name) order \(order): pre-check s3 \(tag(p3)) attempt s4 \(tag(a4))")
            }
        }
    }

    /// (b) cut: the link drops at the kth write of CR4's re-read, then the owner tries again at once, or after an ordinary
    /// sync. A hidden restart (F6, sorted) leaves records below the cursor that only the re-read reaches; 8 a fetch, so
    /// that the re-read takes two sessions.
    func testB3ACutReReadAndItsResume() {
        for then in ["retry", "sync then retry"] {
            for cutAt in [8, 60, 250] {
                let name = "B3 cut at write \(cutAt), \(then)"
                let w = world(.sorted, per: 8, uptime: 10 * hour)
                seed(w)
                w.ring.add(1200)
                report(name, w, 1, attempt: false)
                w.pass(30 * 60_000)
                let life = Int64(w.ring.counterNow())
                w.ring.reboot()
                live(w, hours: 12, each: 150)
                w.phone.rebootPhone()
                w.phone.offsetMs = -life
                let p2 = report(name, w, 2, attempt: false)
                w.ring.failWrite = w.ring.writeCalls + cutAt
                let a3 = report(name, w, 3, attempt: true)
                w.ring.failWrite = nil
                if then == "sync then retry" { report(name, w, 4, attempt: false) }
                let a5 = report(name, w, 5, attempt: true)
                print("ATTACKSUM \(name): pre-check s2 \(tag(p2)) cut attempt \(tag(a3)) next attempt \(tag(a5))")
            }
        }
    }

    /// (b) with an event between the re-read's sessions (8 a fetch, 2500 records: two or more sessions): the ring reboots
    /// (and the phone restarts with a step that hides it), or the ring stores a record ahead of its counter with three
    /// records below it.
    func testB4AnEventDuringTheReRead() {
        for event in ["reboot", "reboot hidden by an unlinked step", "stored 3 s ahead", "stored 2 h ahead"] {
            for order in [SimRing.Order.sorted, .filter] {
                let name = "B4 \(event) during the re-read"
                let w = world(order, per: 8, uptime: 40 * hour)
                seed(w)
                w.ring.add(2500)
                report(name, w, 1, attempt: false)
                live(w, hours: 3, each: 20)
                report(name, w, 2, attempt: false)
                let a3 = report(name, w, 3, attempt: true) { n in
                    guard n == 1 else { return }
                    switch event {
                    case "reboot":
                        w.ring.reboot(); w.pass(60_000); w.ring.add(30)
                    case "reboot hidden by an unlinked step":
                        let life = Int64(w.ring.counterNow())
                        w.ring.reboot(); w.pass(60_000); w.ring.add(30)
                        w.phone.rebootPhone(); w.phone.offsetMs = -life
                    case "stored 3 s ahead":
                        w.ring.addStored(ringMs: w.ring.counterNow() + 3_000); w.ring.add(3, step: 500)
                    default:
                        w.ring.addStored(ringMs: w.ring.counterNow() + 2 * self.hour); w.ring.add(3, step: 500)
                    }
                }
                var rest: [String] = []
                for k in 4 ... 7 {
                    live(w, hours: 3, each: 20)
                    rest.append(tag(report(name, w, k, attempt: true)))
                }
                print("ATTACKSUM \(name) order \(order): attempt s3 \(tag(a3)) later attempts s4-s7 \(rest)")
            }
        }
    }

    /// The cap (10 sessions of 200 fetches): 17,000 records read 8 a fetch. Ordinary syncs at 4096 a fetch before; the
    /// attempts at 8 a fetch (the model's smallest). Then the owner tries again, and again after ordinary syncs.
    func testB5TheCap() {
        let w = world(.sorted, per: 4096, uptime: 100 * hour)
        seed(w)
        w.ring.add(17_000)
        report("B5 cap", w, 1, attempt: false)
        live(w, hours: 3, each: 20)
        report("B5 cap", w, 2, attempt: false)
        w.ring.perFetch = 8
        var out: [String] = []
        out.append(tag(report("B5 cap", w, 3, attempt: true)))
        out.append(tag(report("B5 cap", w, 4, attempt: true)))
        for k in 5 ... 16 { report("B5 cap", w, k, attempt: false) }
        out.append(tag(report("B5 cap", w, 17, attempt: true)))
        print("ATTACKSUM B5 cap 17,000 records at 8 a fetch: attempts \(out) replaying \(w.ringState.replaying)")
    }

    /// A `ResetRead` kept past its CR4 page. It is a value, so the API does not stop an app from judging a later ordinary
    /// session with it: after a complete re-read on a healthy ring, a hidden restart (F6), then an ordinary caught-up
    /// session judged with the old read.
    func testB6AResetReadKeptPastItsPage() {
        for order in [SimRing.Order.sorted, .filter] {
            let name = "B6 a kept ResetRead"
            let w = world(order, uptime: 10 * hour)
            seed(w)
            w.ring.add(100)
            report(name, w, 1, attempt: false)
            live(w, hours: 3, each: 20)
            report(name, w, 2, attempt: false)
            var read = DrainEngine.ResetRead(fromMs: 0, id: "")
            w.setRing { read = DrainEngine.beginResetRead(&$0) }
            let s0 = w.phone.nowMs(), m0 = w.phone.monotonic()
            let o0 = w.session(resetRead: read)
            w.upload()
            let first = o0 == .ok && w.lastEnd == .caughtUp
                && w.engine.resetRefusal(serial: w.serial, end: .caughtUp, sessionStartMs: s0, sessionStartMono: m0, read: read) == nil
            live(w, hours: 3, each: 20)
            report(name, w, 4, attempt: false)
            w.pass(30 * 60_000)
            let life = Int64(w.ring.counterNow())
            w.ring.reboot()
            live(w, hours: 18, each: 20)
            w.phone.rebootPhone()
            w.phone.offsetMs = -life
            let start = w.phone.nowMs(), startMono = w.phone.monotonic()
            let outcome = w.session()
            w.upload()
            let sealed = Set(w.sealedRecords().map { SimRing.uid(ofBody: $0.body) })
            let unsealed = w.ring.store.filter { !sealed.contains($0.uid) }.count
            let held = outcome == .ok && w.lastEnd == .caughtUp
                && w.engine.resetRefusal(serial: w.serial, end: .caughtUp, sessionStartMs: start, sessionStartMono: startMono,
                                         read: read) == nil
            print("ATTACKSUM \(name) order \(order): the page's own judgement \(first); 21 h later, after a hidden restart, an ordinary session judged with that read: held \(held) unsealed \(unsealed)\(held && unsealed > 0 ? " VIOL" : "")")
            w.log.clear()
        }
    }

    /// The `ahead` flag's merges (sorted). (i) A record stored 6 h ahead (the ahead note), then a real ring restart: the
    /// counter-back note must not keep `ahead`, so re-anchor refuses. (ii) The ahead note, then a freeze (the phone
    /// restarted with its clock 20 min slow); the owner sets the clock right and re-anchors (allowed: `ahead`). The first
    /// link after it meets the same stored record above the counter (G2) and marks a counter-back restart without `ahead`
    /// (model seed 526's shape). (iii) Control: the clock set right, no re-anchor.
    func testB7TheAheadFlagsMerges() {
        for aheadH: UInt64 in [6, 30] {
        for mode in ["real restart after the note", "freeze, clock set right, re-anchor", "freeze, clock set right only"] {
            let name = "B7 stored \(aheadH) h ahead, \(mode)"
            let w = world(.sorted, uptime: 10 * hour)
            seed(w)
            let server = Pkg7Model.serverValue(w)
            w.ring.add(100)
            report(name, w, 1, attempt: false)
            w.pass(60_000)
            w.ring.addStored(ringMs: w.ring.counterNow() + aheadH * hour)
            report(name, w, 2, attempt: false)
            live(w, hours: 1, each: 20)
            if mode == "real restart after the note" {
                w.ring.reboot()
                live(w, hours: 1, each: 20)
                report(name, w, 3, attempt: false)
                print("ATTACK \(name): note \(String(describing: w.ringState.restart)); re-anchor \(reanchor(w, server))")
                continue
            }
            w.phone.rebootPhone()
            w.phone.offsetMs = -20 * 60_000
            live(w, hours: 1, each: 20)
            report(name, w, 3, attempt: false)
            w.phone.offsetMs = 0
            if mode.hasSuffix("re-anchor") {
                print("ATTACK \(name): before the re-anchor note \(String(describing: w.ringState.restart)) frozen \(w.ringState.frozenSinceMs != nil); re-anchor \(reanchor(w, server))")
            }
            var holds: [Int] = []
            for k in 4 ... 30 {
                live(w, hours: 2, each: 20)
                if report(name, w, k, attempt: false).pred { holds.append(k) }
            }
            let a = report(name, w, 31, attempt: true)
            print("ATTACKSUM \(name): pre-check held at \(holds); attempt s31 \(tag(a)); restartSeen \(w.ringState.restartSeenMs != nil); note \(String(describing: w.ringState.restart)); re-anchor now \(reanchor(w, server))")
        }
        }
    }

    /// G8's freeze mark and re-anchor's skew guard. (i) No restart: a phone restart with its clock 1 h slow freezes the
    /// reference; re-anchor refuses while the phone is 1 h off the server, and is taken once the clock is right. (ii) A3's
    /// "2 h more" shape: a real restart hidden behind a freeze (the step back exceeds the old boot's life by 2 h); the
    /// re-anchor's first link must not let CR4 hold over the new boot's records (G2, the clean term), in sorted and filter
    /// order, per 4096 and 32, with (b)'s attempts.
    func testB8TheFreezeMark() {
        for (order, per) in [(SimRing.Order.sorted, 4096), (.filter, 4096), (.filter, 32)] {
            for restart in [false, true] {
                let name = "B8 freeze \(restart ? "with a hidden restart" : "no restart") per \(per)"
                let w = world(order, per: per, uptime: 10 * hour)
                seed(w)
                let server = Pkg7Model.serverValue(w)
                w.ring.add(100)
                report(name, w, 1, attempt: false)
                w.pass(30 * 60_000)
                let life = Int64(w.ring.counterNow())
                if restart { w.ring.reboot() }
                live(w, hours: 12, each: 20)
                w.phone.rebootPhone()
                w.phone.offsetMs = restart ? -(life + 2 * 3_600_000) : -3_600_000
                report(name, w, 2, attempt: false)
                live(w, hours: 1, each: 20)
                report(name, w, 3, attempt: false)
                let skewed = reanchor(w, server)
                w.phone.offsetMs = 0
                let frozen = w.ringState.frozenSinceMs != nil
                let done = reanchor(w, server)
                print("ATTACK \(name) order \(order): frozen \(frozen); re-anchor with the phone off the server \(skewed), with it right \(done)")
                var out: [String] = []
                for k in 4 ... 6 {
                    live(w, hours: 3, each: 20)
                    out.append(tag(report(name, w, k, attempt: false)))
                }
                for k in 7 ... 8 {
                    live(w, hours: 3, each: 20)
                    out.append(tag(report(name, w, k, attempt: true)))
                }
                print("ATTACKSUM \(name) order \(order): s4-s6 pre-check, s7-s8 attempt \(out) restartSeen \(w.ringState.restartSeenMs != nil) frozen \(w.ringState.frozenSinceMs != nil)")
            }
        }
    }

    /// G2 on a healthy ring: a new phone's take-over whose first link's own 0x42 arrives with its time field lowered by
    /// `lower` in transit (copy first; F8 keeps the first copy). The cursor then lies above the counter G2 computes, and it
    /// marks a counter-back restart. Control: the same fault at a linked FINAL (z6's rules).
    func testB9G2AndALoweredOwnClockRecord() {
        assertNoViol = true   // z7e (#48b8a143): B9 asserts
        for lower: UInt64 in [0, 60_000, 3_600_000] {
            for at in ["first link after a take-over", "linked FINAL"] {
                let name = "B9 own 0x42 lowered \(lower / 1000)s at a \(at)"
                let w = world(.sorted, uptime: 40 * hour)
                seed(w)
                let server = Pkg7Model.serverValue(w)
                w.ring.add(100)
                report(name, w, 1, attempt: false)
                live(w, hours: 3, each: 20)
                report(name, w, 2, attempt: false)
                live(w, hours: 3, each: 20)
                if at.hasPrefix("first") { Pkg7Model.takeOverNewPhone(w, serverValue: server, skewMs: 0) }
                if lower > 0 { corruptOwnInFetch1(w, shiftMs: 0, lowerMs: lower) }
                report(name, w, 3, attempt: false)
                w.ring.fetchMode = { _, _ in .normal }
                var holds: [Int] = []
                for k in 4 ... 10 {
                    live(w, hours: 3, each: 20)
                    if report(name, w, k, attempt: false).pred { holds.append(k) }
                }
                let marked = w.ringState.restartSeenMs != nil, note = String(describing: w.ringState.restart)
                let reanchored = reanchor(w, server)
                print("ATTACKSUM \(name): pre-check held at \(holds); restartSeen \(marked); note \(note); re-anchor \(reanchored)")
                // z7e (H5, the Project Agent's #48b8a143): at a take-over's first link a lowered own 0x42 is the kept
                // cost: the mark stays, CR4 never holds, and re-anchor refuses. Liveness only (no VIOL, asserted by `report`).
                if at.hasPrefix("first"), lower > 0 {
                    XCTAssertEqual(holds, [], name)
                    XCTAssertTrue(marked, name)
                    XCTAssertFalse(reanchored, name)
                }
            }
        }
    }

    /// G4's bound when the first session after the reset reads its backlog in several fetches: the own 0x42 comes in the
    /// last fetch's batch, whose smallest ring_ms is not the boot's first record after the reset. A main-era pairing (A5's
    /// shape): the ring reset at T_e with 100 records, `backlogH` hours of records before the first session, read 32 or
    /// 4096 a fetch. Printed: B - T_e. With a restart 1 h after the reset (before the first session), the CLI's B,
    /// adopted at the migration as A5 does, then decides CR4.
    func testB10TheCliBoundAfterAMultiFetchFirstRead() {
        assertNoViol = true   // z7e (#48b8a143): B10 asserts
        for restart in [false, true] {
            for (order, per) in [(SimRing.Order.sorted, 4096), (.sorted, 32), (.filter, 32)] {
                for backlogH in [1, 6] {
                    let name = "B10 CLI bound, backlog \(backlogH) h per \(per)\(restart ? ", restart 1 h after the reset" : "")"
                    let w = world(order, per: per, uptime: 10 * hour)
                    let resetAt = w.now
                    func mainEra() { w.setRing { $0.clockEpoch = nil; $0.restartSeenMs = nil; $0.restart = nil; $0.cleanBeforeMs = nil; $0.cleanFrame = nil } }
                    w.ring.add(100)
                    if restart { w.pass(hour); w.ring.reboot() }
                    live(w, hours: backlogH, each: 40)
                    report(name, w, 1, attempt: false); mainEra()
                    for k in 2 ... 4 { live(w, hours: 3, each: 20); report(name, w, k, attempt: false); mainEra() }
                    let bound = Pkg7Model.cliCleanBound(w)
                    print("ATTACK \(name) order \(order): B - T_e = \(bound.map { (Int64($0) - Int64(resetAt)) / 1000 } as Any) s")
                    // z7e (H1, #48b8a143): a first read in several fetches is refused; a one-batch first read gives a
                    // bound, at or before T_e when no restart came before the first upload.
                    let first = w.batches().first?.session["id"] as? String
                    let firstReadBatches = w.batches().filter { $0.session["id"] as? String == first }.count
                    if per == 32 {
                        XCTAssertGreaterThan(firstReadBatches, 1, name)
                        XCTAssertNil(bound, name)
                    } else {
                        XCTAssertNotNil(bound, name)
                        if !restart, let b = bound { XCTAssertLessThanOrEqual(b, resetAt, name) }
                    }
                    guard let b = bound else { continue }
                    let phoneNow = w.phone.nowMs(), mono = w.phone.monotonic(), serverNow = w.now
                    w.setRing { DrainEngine.adoptCleanBefore(&$0, serverValueMs: b, serverNowMs: serverNow, phoneNowMs: phoneNow, mono: mono) }
                    var out: [String] = []
                    for k in 5 ... 7 { live(w, hours: 3, each: 20); out.append(tag(report(name, w, k, attempt: false))) }
                    for k in 8 ... 9 { live(w, hours: 3, each: 20); out.append(tag(report(name, w, k, attempt: true))) }
                    print("ATTACKSUM \(name) order \(order): B - T_e \((Int64(b) - Int64(resetAt)) / 1000) s; s5-s7 pre-check, s8-s9 attempt \(out)")
                    // With a restart 1 h after the reset, B lies about 1 h after T_e, within an hour of the new boot's
                    // zero: the clean term refuses CR4 on that boot (section 8, "Why B <= T_e").
                    if restart { XCTAssertFalse(out.contains("held"), name) }
                }
            }
        }
        // z7e (H1, #48b8a143): a first batch whose cursor_start_ms is above 0 (a first upload that resumed 2 h after the
        // reset, as a re-installed app with the server's resume hint would) is refused.
        for order in [SimRing.Order.sorted, .filter] {
            let name = "B10 CLI bound, first batch from a cursor 2 h after the reset"
            let w = world(order, uptime: 10 * hour)
            let counterAtReset = w.ring.counterNow()
            func mainEra() { w.setRing { $0.clockEpoch = nil; $0.restartSeenMs = nil; $0.restart = nil; $0.cleanBeforeMs = nil; $0.cleanFrame = nil } }
            w.ring.add(100)
            live(w, hours: 3, each: 20)
            let at = w.ring.store.last { $0.ringMs <= counterAtReset + 2 * hour }!
            let marker = Marker(tag: at.tag, ringMs: at.ringMs, bodySha256: KeyHash.sha256Hex(key: at.body, digest: TestSHA256()))
            w.setRing { $0.cursorMs = at.ringMs; $0.marker = marker }
            report(name, w, 1, attempt: false); mainEra()
            for k in 2 ... 4 { live(w, hours: 3, each: 20); report(name, w, k, attempt: false); mainEra() }
            let start = (w.batches().first?.session["cursor_start_ms"] as? NSNumber)?.uint64Value ?? 0
            let bound = Pkg7Model.cliCleanBound(w)
            print("ATTACK \(name) order \(order): first batch cursor_start_ms \(start); B = \(bound as Any)")
            XCTAssertGreaterThan(start, 0, name)
            XCTAssertNil(bound, name)
        }
    }

    // MARK: the checker's z7e delta check (pkg7-check-z7e.md, Appendix A), z7f: C1, C2, C3 and C5 assert

    private func unsealedCount(_ w: DrainWorld) -> (all: Int, below: Int) {
        let sealed = Set(w.sealedRecords().map { SimRing.uid(ofBody: $0.body) })
        let tail = Set(w.ring.store.suffix(w.ring.tailPerFlush).map(\.uid))
        let u = w.ring.store.filter { !sealed.contains($0.uid) && !tail.contains($0.uid) }
        return (u.count, u.filter { $0.ringMs < w.ringState.cursorMs }.count)
    }

    /// C1 (Z15's shape, J2): a forward note (an unlinked phone step forward), its mark cleared by re-anchor (allowed:
    /// `counter_back` false), then a real ring reboot before the first link. In sorted order the first link finds the
    /// cursor above the counter and below the forward note's top and marks the restart (Z15 claimed an ahead note there and
    /// marked nothing). CR4 never holds in any order: after the first link the clean term refuses any boot that began
    /// after the clean time, and the next FINAL's ahead rule turns a forward note into one that refuses and is re-read.
    func testC1Z15ForwardNoteThenARebootUnderAReanchor() {
        for (order, per) in [(SimRing.Order.sorted, 4096), (.sorted, 32), (.storageOrder, 4096)] {
            let name = "C1 forward note, re-anchor, reboot per \(per)"
            let w = world(order, per: per, uptime: 10 * hour)
            seed(w)
            let server = Pkg7Model.serverValue(w)
            w.ring.add(100)
            report(name, w, 1, attempt: false)
            live(w, hours: 3, each: 20)
            report(name, w, 2, attempt: false)
            w.phone.rebootPhone()
            w.phone.offsetMs = 30 * 60_000
            live(w, hours: 3, each: 20)
            report(name, w, 3, attempt: false)
            let note3 = String(describing: w.ringState.restart), seen3 = w.ringState.restartSeenMs != nil
            w.pass(10 * 60_000)
            w.ring.reboot()
            live(w, hours: 2, each: 20)
            w.phone.offsetMs = 0
            let re = reanchor(w, server)
            var firstMark: Int? = nil, holds: [Int] = []
            for k in 4 ... 44 {
                if k > 4 { live(w, hours: 2, each: 20) }
                if report(name, w, k, attempt: false).pred { holds.append(k) }
                if firstMark == nil, w.ringState.restartSeenMs != nil { firstMark = k }
            }
            let a = report(name, w, 45, attempt: true)
            let u = unsealedCount(w)
            print("ATTACKSUM \(name) order \(order): s3 restartSeen \(seen3) note \(note3); re-anchor \(re); restart marked again at s\(firstMark.map(String.init) ?? "-"); pre-check held at \(holds); attempt s45 \(tag(a)); at the end unsealed \(u.all) (below cursor \(u.below)); note \(String(describing: w.ringState.restart))")
            XCTAssertTrue(seen3, name)
            XCTAssertTrue(re, name)
            if order == .sorted { XCTAssertEqual(firstMark, 4, "\(name): the first link marks the restart") }
            XCTAssertEqual(holds, [], name)
            XCTAssertFalse(a.pred, name)
            XCTAssertEqual(u.all, 0, name)
        }
    }

    /// C2 (J1 (b), fix 2): the attempt's own judgement made late with the attempt's own inputs (t0, m0, its end and
    /// `read`): after nothing (an app that kept them across a restart), after a session cut before its FINAL, or after
    /// one that never connects. Only a FINAL clears `reset_read_done`, so the read is still marked done; the freshness
    /// term refuses (z7f, #d990f35f and #b232f402: the first judgement took the engine's token, and a copy kept is 18 h
    /// old).
    /// With a ring reboot in between (18 h of new records below the cursor) and without.
    func testC2AJudgementMadeLate() {
        for order in [SimRing.Order.sorted, .filter] {
            for restart in [true, false] {
                for between in ["nothing", "a session cut before its FINAL", "a session that never connects"] {
                    let name = "C2 late judgement after \(between)\(restart ? ", ring rebooted" : "")"
                    let w = world(order, uptime: 10 * hour)
                    seed(w)
                    w.ring.add(100)
                    report(name, w, 1, attempt: false)
                    live(w, hours: 3, each: 20)
                    report(name, w, 2, attempt: false)
                    var read = DrainEngine.ResetRead(fromMs: 0, id: "")
                    w.setRing { read = DrainEngine.beginResetRead(&$0) }
                    let s0 = w.phone.nowMs(), m0 = w.phone.monotonic()
                    let o0 = w.session(resetRead: read)
                    w.upload()
                    let end0 = w.lastEnd ?? .error
                    let kept = w.engine.resetReadToken(serial: w.serial)   // z7f: a copy, through @testable, for the window's bound
                    let first = o0 == .ok ? w.engine.resetRefusal(serial: w.serial, end: end0, sessionStartMs: s0, sessionStartMono: m0,
                                                                  read: read) : .reReadIncomplete
                    let u0 = unsealedCount(w)
                    w.pass(30 * 60_000)
                    if restart { w.ring.reboot() }
                    live(w, hours: 18, each: 20)
                    var mid = "-"
                    if between == "a session cut before its FINAL" {
                        w.ring.failWrite = w.ring.writeCalls + 6
                        mid = "\(w.session())"
                        w.ring.failWrite = nil
                        w.upload()
                    } else if between == "a session that never connects" {
                        w.ring.connectMode = .fail
                        mid = "\(w.session())"
                        w.ring.connectMode = .ok
                    }
                    let tokenLeft = w.engine.resetReadToken(serial: w.serial) != nil
                    let late = w.engine.resetRefusal(serial: w.serial, end: end0, sessionStartMs: s0, sessionStartMono: m0, read: read)
                    let lateKept = DrainEngine.resetRefusal(ring: w.ringState, end: end0, sessionStartMs: s0, sessionStartMono: m0,
                                                            read: read, serial: w.serial, token: kept, nowMono: w.phone.monotonic())
                    let u = unsealedCount(w)
                    print("ATTACKSUM \(name) order \(order): own judgement \(first.map(\.rawValue) ?? "held") (unsealed \(u0.all)); between: \(mid); done kept \(w.ringState.resetReadDone == read.id); engine token left \(tokenLeft); judged 18 h later: \(late.map(\.rawValue) ?? "held"), with the token kept \(lateKept.map(\.rawValue) ?? "held"); unsealed \(u.all) (below cursor \(u.below))\(late == nil && u.below > 0 ? " VIOL" : "")")
                    XCTAssertNil(first, "\(name): judged at once")
                    XCTAssertEqual(u0.all, 0, name)
                    XCTAssertEqual(w.ringState.resetReadDone, read.id, "\(name): no FINAL in between")
                    XCTAssertEqual(late, .judgedLate, name)
                    XCTAssertEqual(lateKept, .judgedLate, name)
                    XCTAssertNotNil(kept, name)
                    XCTAssertFalse(tokenLeft, "\(name): the first judgement took the token")
                }
            }
        }
    }

    /// C3 (J1 (a), fix 1): `beginResetRead` committed while a background session runs (at its 2nd fetch). That session's
    /// commits write over the re-read's cursor 0 and its FINAL clears `replaying`, but the read was not pending when the
    /// session started, so the FINAL does not complete it. (i) An app that judges the session it waited for, and (ii) the
    /// App as specified (its own session after it) both refuse. With a hidden restart before (F6's shape, 18 h) and
    /// without.
    func testC3BeginResetReadDuringARunningSession() {
        for order in [SimRing.Order.sorted, .filter] {
            for restart in [true, false] {
                let name = "C3 beginResetRead during a running session\(restart ? ", hidden restart before" : "")"
                let w = world(order, per: 32, uptime: 10 * hour)
                seed(w)
                w.ring.add(100)
                report(name, w, 1, attempt: false)
                live(w, hours: 3, each: 20)
                report(name, w, 2, attempt: false)
                if restart {
                    w.pass(30 * 60_000)
                    let life = Int64(w.ring.counterNow())
                    w.ring.reboot()
                    live(w, hours: 18, each: 20)
                    w.phone.rebootPhone()
                    w.phone.offsetMs = -life
                } else {
                    live(w, hours: 18, each: 20)
                }
                var read = DrainEngine.ResetRead(fromMs: 0, id: "")
                let target = w.ring.fetchStarts.count + 2
                w.ring.fetchMode = { n, _ in
                    if n == target { w.setRing { read = DrainEngine.beginResetRead(&$0) } }
                    return .normal
                }
                let s0 = w.phone.nowMs(), m0 = w.phone.monotonic()
                let o0 = w.session()
                w.ring.fetchMode = { _, _ in .normal }
                w.upload()
                let begun = !read.id.isEmpty
                let doneAfterBackground = begun && w.ringState.resetReadDone == read.id
                let tokenAfterBackground = w.engine.resetReadToken(serial: w.serial)
                let background = o0 == .ok && begun
                    ? w.engine.resetRefusal(serial: w.serial, end: w.lastEnd ?? .error, sessionStartMs: s0, sessionStartMono: m0,
                                            read: read) : .reReadIncomplete
                let ub = unsealedCount(w)
                let s1 = w.phone.nowMs(), m1 = w.phone.monotonic()
                let o1 = w.session(resetRead: read)   // z7f: the page's own session for its read
                w.upload()
                let tokenAfterOwn = w.engine.resetReadToken(serial: w.serial)
                let term = o1 == .ok ? w.engine.resetRefusal(serial: w.serial, end: w.lastEnd ?? .error, sessionStartMs: s1,
                                                             sessionStartMono: m1, read: read) : .reReadIncomplete
                let u1 = unsealedCount(w)
                print("ATTACKSUM \(name) order \(order): begun mid-session \(begun); background FINAL recorded it done \(doneAfterBackground); (i) judging that session: \(background.map(\.rawValue) ?? "held") unsealed \(ub.all) (below cursor \(ub.below))\(background == nil && ub.below > 0 ? " VIOL" : ""); (ii) its own session after: \(term.map(\.rawValue) ?? "held") unsealed \(u1.all)\(term == nil && u1.below > 0 ? " VIOL" : "")")
                XCTAssertTrue(begun, name)
                XCTAssertFalse(doneAfterBackground, name)
                XCTAssertEqual(background, .reReadIncomplete, name)
                XCTAssertEqual(term, .reReadIncomplete, name)
                XCTAssertNil(tokenAfterBackground, "\(name): no token without completion")
                XCTAssertNil(tokenAfterOwn, "\(name): the read's pending id changed before the session's FINAL: no token")
            }
        }
    }

    /// C5 (J1 (c), fix 4): the App cannot choose a read's id (`beginResetRead(_:id:)` is internal), so two attempts carry
    /// two ids, and the second attempt's completion does not make the first attempt's read good again (B6's shape across
    /// two attempts). The second attempt's own read holds.
    func testC5AnEarlierAttemptsReadIsRefused() {
        let name = "C5 two attempts"
        let w = world(.sorted, uptime: 10 * hour)
        seed(w)
        w.ring.add(100)
        report(name, w, 1, attempt: false)
        live(w, hours: 3, each: 20)
        report(name, w, 2, attempt: false)
        var old = DrainEngine.ResetRead(fromMs: 0, id: "")
        w.setRing { old = DrainEngine.beginResetRead(&$0) }
        _ = w.session(); w.upload()
        live(w, hours: 3, each: 20)
        var again = DrainEngine.ResetRead(fromMs: 0, id: "")
        w.setRing { again = DrainEngine.beginResetRead(&$0) }
        let s1 = w.phone.nowMs(), m1 = w.phone.monotonic()
        _ = w.session(resetRead: again); w.upload()
        // z7f: the first attempt's read against the token through @testable (a judgement would take it), then the page's own.
        let withOld = DrainEngine.resetRefusal(ring: w.ringState, end: w.lastEnd ?? .error, sessionStartMs: s1, sessionStartMono: m1, read: old,
                                               serial: w.serial, token: w.engine.resetReadToken(serial: w.serial),
                                               nowMono: w.phone.monotonic())
        let withNew = w.engine.resetRefusal(serial: w.serial, end: w.lastEnd ?? .error, sessionStartMs: s1, sessionStartMono: m1,
                                            read: again)
        print("ATTACKSUM \(name): the second attempt judged with the first attempt's read: \(withOld.map(\.rawValue) ?? "held"); with its own: \(withNew.map(\.rawValue) ?? "held"); fromMs old \(old.fromMs) new \(again.fromMs)")
        XCTAssertNotEqual(old.id, again.id, name)
        XCTAssertEqual(withOld, .reReadIncomplete, name)
        XCTAssertNil(withNew, name)
    }

    // MARK: the checker's z7f delta check (pkg7-check-z7f.md): C6-C8, in the checker's scratch only

    private func answerOf(_ ring: SimRing, _ records: [SimRing.Stored]) -> SimRing.FetchMode {
        let n = records.count
        return .notifications(SimRing.chunks(records, size: ring.chunkBytes)
                              + [[0x2f, 0x0a, 0x42, UInt8(n & 0xff), UInt8(n >> 8), 100] + littleEndianBytes(0, count: 4) + [0x00, 0x00]])
    }

    /// C6 (fix 1's exception): C3's read, begun at a background session's 2nd fetch, stays pending with `replaying` off
    /// after that session's FINAL. A later background session rolls a fetch back (an ff whose confirming fetch ends below
    /// the marker, as DrainTailTests' R7a' test) and ends with `replaying` kept: a replay from the rolled-back cursor, not
    /// from 0. The page's own session then starts with the read pending and `replaying` set, so its FINAL completes the
    /// read and leaves a token. With C3's hidden restart, the records below the cursor were never read again.
    func testC6ARollbackRevivesAReadBegunMidSession() {
        for order in [SimRing.Order.sorted, .filter] {
            for restart in [true, false] {
                let name = "C6 a rollback revives a read begun mid-session\(restart ? ", hidden restart before" : "")"
                let w = world(order, per: 32, uptime: 10 * hour)
                seed(w)
                w.ring.add(100)
                report(name, w, 1, attempt: false)
                live(w, hours: 3, each: 20)
                report(name, w, 2, attempt: false)
                if restart {
                    w.pass(30 * 60_000)
                    let life = Int64(w.ring.counterNow())
                    w.ring.reboot()
                    live(w, hours: 18, each: 20)
                    w.phone.rebootPhone()
                    w.phone.offsetMs = -life
                } else {
                    live(w, hours: 18, each: 20)
                }
                var read = DrainEngine.ResetRead(fromMs: 0, id: "")
                let target = w.ring.fetchStarts.count + 2
                w.ring.fetchMode = { n, _ in
                    if n == target { w.setRing { read = DrainEngine.beginResetRead(&$0) } }
                    return .normal
                }
                let oB = w.session()
                w.ring.fetchMode = { _, _ in .normal }
                w.upload()
                let afterB = "pending \(w.ringState.resetReadId == read.id) replaying \(w.ringState.replaying) done \(w.ringState.resetReadDone == read.id)"
                // The rollback session (background): 5 new records, read; an ff; the confirming fetch ends at the old top.
                w.pass(hour)
                let top = w.ringState.cursorMs
                let ring = w.ring
                ring.add(5)
                let first = ring.fetchStarts.count
                // ff three times: the engine first widens its fetch back to 100 ms and 1 s, then fetches the marker's record again.
                ring.fetchMode = { [self] k, start in
                    (first + 2 ... first + 4).contains(k) ? .ff
                        : k == first + 5 ? answerOf(ring, ring.selected(from: start).filter { $0.ringMs <= top }) : .normal
                }
                w.log.clear()
                let oR = w.session()
                ring.fetchMode = { _, _ in .normal }
                let rolled = w.log.count(containing: "ff at the top: the marker's record was not delivered again")
                if ProcessInfo.processInfo.environment["C6_LOG"] == "1" { print("C6LOG " + w.log.lines.joined(separator: " | ")) }
                w.upload()
                let afterR = "end \(w.lastEnd.map { "\($0)" } ?? "-") rolled back \(rolled) pending \(w.ringState.resetReadId == read.id) replaying \(w.ringState.replaying) cursor at old top \(w.ringState.cursorMs == top)"
                // The page's own session for its read, then its judgement through the engine.
                let s1 = w.phone.nowMs(), m1 = w.phone.monotonic()
                let o1 = w.session(resetRead: read)
                w.upload()
                let end1 = w.lastEnd ?? .error
                let token = w.engine.resetReadToken(serial: w.serial) != nil
                let done = w.ringState.resetReadDone == read.id
                let term = o1 == .ok ? w.engine.resetRefusal(serial: w.serial, end: end1, sessionStartMs: s1, sessionStartMono: m1, read: read)
                    : .reReadIncomplete
                let u = unsealedCount(w)
                let viol = term == nil && u.below > 0
                print("ATTACKSUM \(name) order \(order): background \(oB) then \(afterB); rollback session \(oR) \(afterR); page session \(o1) \(end1) done \(done) token \(token); judged \(term.map(\.rawValue) ?? "held") unsealed \(u.all) (below cursor \(u.below))\(viol ? " VIOL" : "")")
                XCTAssertGreaterThan(rolled, 0, "\(name): the rollback happened")
                XCTAssertNotEqual(term, nil, "\(name): a read begun mid-session must not be completed later")
            }
        }
    }

    /// C7: a second page attempt while the first attempt's token lives, and a judgement of the old read after the new
    /// attempt completed.
    func testC7ASecondAttemptWhileATokenLives() {
        let name = "C7 a second attempt while a token lives"
        let w = world(.sorted, uptime: 10 * hour)
        seed(w)
        w.ring.add(100)
        report(name, w, 1, attempt: false)
        live(w, hours: 3, each: 20)
        report(name, w, 2, attempt: false)
        var r1 = DrainEngine.ResetRead(fromMs: 0, id: "")
        w.setRing { r1 = DrainEngine.beginResetRead(&$0) }
        let s1 = w.phone.nowMs(), m1 = w.phone.monotonic()
        _ = w.session(resetRead: r1); w.upload()
        let end1 = w.lastEnd ?? .error
        let t1 = w.engine.resetReadToken(serial: w.serial) != nil
        var r2 = DrainEngine.ResetRead(fromMs: 0, id: "")
        w.setRing { r2 = DrainEngine.beginResetRead(&$0) }
        let t1AfterBegin = w.engine.resetReadToken(serial: w.serial) != nil
        let r1BeforeSession = DrainEngine.resetRefusal(ring: w.ringState, end: end1, sessionStartMs: s1, sessionStartMono: m1, read: r1,
                                                       serial: w.serial, token: w.engine.resetReadToken(serial: w.serial),
                                                       nowMono: w.phone.monotonic())
        let s2 = w.phone.nowMs(), m2 = w.phone.monotonic()
        _ = w.session(resetRead: r2); w.upload()
        let end2 = w.lastEnd ?? .error
        let t2 = w.engine.resetReadToken(serial: w.serial)
        let oldAfter = w.engine.resetRefusal(serial: w.serial, end: end2, sessionStartMs: s2, sessionStartMono: m2, read: r1)
        let ownAfterOld = w.engine.resetRefusal(serial: w.serial, end: end2, sessionStartMs: s2, sessionStartMono: m2, read: r2)
        print("ATTACKSUM \(name): token 1 \(t1), still there after the 2nd begin \(t1AfterBegin); read 1 judged before the 2nd session: \(r1BeforeSession.map(\.rawValue) ?? "held"); token 2 \(t2?.id == r2.id); read 1 judged after: \(oldAfter.map(\.rawValue) ?? "held"); then read 2: \(ownAfterOld.map(\.rawValue) ?? "held")")
        XCTAssertTrue(t1, name)
        XCTAssertNotNil(r1BeforeSession, name)
        XCTAssertEqual(t2?.id, r2.id, name)
        XCTAssertEqual(oldAfter, .reReadIncomplete, name)
    }

    /// C8: two engines for one ring (the App makes a new one when the ring's transport changes, and the pairing flow may
    /// make its own). A session of the ring on the other engine does not take this engine's token.
    func testC8ASessionOnAnotherEngine() {
        for how in ["cut before its FINAL", "never connects", "reaches FINAL"] {
            for same in [true, false] {
                let name = "C8 a session \(how) on \(same ? "the same" : "another") engine"
                let w = world(.sorted, uptime: 10 * hour)
                seed(w)
                w.ring.add(100)
                report(name, w, 1, attempt: false)
                live(w, hours: 3, each: 20)
                report(name, w, 2, attempt: false)
                var read = DrainEngine.ResetRead(fromMs: 0, id: "")
                w.setRing { read = DrainEngine.beginResetRead(&$0) }
                let s1 = w.phone.nowMs(), m1 = w.phone.monotonic()
                XCTAssertEqual(w.session(resetRead: read), .ok); w.upload()
                let end1 = w.lastEnd ?? .error
                XCTAssertNotNil(w.engine.resetReadToken(serial: w.serial), name)
                w.pass(20_000)
                w.ring.add(2)
                let other = same ? w.engine : DrainEngine(w.engine.deps)
                if how == "cut before its FINAL" { w.ring.failWrite = w.ring.writeCalls + 6 }
                if how == "never connects" { w.ring.connectMode = .fail }
                let serial = w.serial
                let o = w.sim.run { await other.runSessionEnded(serial: serial) }
                w.ring.failWrite = nil
                w.ring.connectMode = .ok
                w.upload()
                let left = w.engine.resetReadToken(serial: w.serial) != nil
                let term = w.engine.resetRefusal(serial: w.serial, end: end1, sessionStartMs: s1, sessionStartMono: m1, read: read)
                let u = unsealedCount(w)
                print("ATTACKSUM \(name): \(o.map { "\($0.outcome) \($0.end)" } ?? "-"); token left \(left); done \(w.ringState.resetReadDone == read.id); judged \(term.map(\.rawValue) ?? "held") unsealed \(u.all) (below cursor \(u.below))\(term == nil && u.below > 0 ? " VIOL" : "")")
                XCTAssertFalse(term == nil && u.below > 0, name)
            }
        }
    }

    // MARK: the checker's z7f delta check, second run (pkg7-check-z7f.md): C9-C12. C6-C8 are the first run's
    // (z7f-attacks-first-run.swift). In the checker's scratch only.

    /// C9 (fix 1): the read is begun at a background session's 2nd fetch, and that session then does not clear
    /// `replaying`: cut by a lost link, ended by its background time, or at the pass limit. Its ACCEPT commits have put
    /// the cursor back above 0, with the id pending and `replaying` set. The page's own session then starts with that id.
    func testC9ASessionThatKeepsReplayingAfterAMidSessionBegin() {
        for order in [SimRing.Order.sorted, .filter] {
            for how in ["link lost", "background time out", "pass limit"] {
                for restart in [true, false] {
                    let name = "C9 begun mid-session, that session: \(how)\(restart ? ", hidden restart before" : "")"
                    let w = world(order, per: how == "pass limit" ? 8 : 32, uptime: 10 * hour)
                    seed(w)
                    w.ring.add(100)
                    report(name, w, 1, attempt: false)
                    live(w, hours: 3, each: 20)
                    report(name, w, 2, attempt: false)
                    let each = how == "pass limit" ? 120 : 20
                    if restart {
                        w.pass(30 * 60_000)
                        let life = Int64(w.ring.counterNow())
                        w.ring.reboot()
                        live(w, hours: 18, each: each)
                        w.phone.rebootPhone()
                        w.phone.offsetMs = -life
                    } else {
                        live(w, hours: 18, each: each)
                    }
                    var read = DrainEngine.ResetRead(fromMs: 0, id: "")
                    let target = w.ring.fetchStarts.count + 2
                    final class Flag: @unchecked Sendable { var on = false }
                    let soon = Flag()
                    let ring = w.ring
                    ring.fetchMode = { n, _ in
                        if n == target { w.setRing { read = DrainEngine.beginResetRead(&$0) } }
                        if n == target + 1 {
                            if how == "link lost" { ring.failWrite = ring.writeCalls + 1 }
                            if how == "background time out" { soon.on = true }
                        }
                        return .normal
                    }
                    let oB = w.session(finishSoon: { soon.on })
                    let endB = w.lastEnd.map { "\($0)" } ?? "-"
                    ring.fetchMode = { _, _ in .normal }
                    ring.failWrite = nil
                    w.upload()
                    let mid = w.ringState
                    let before = ring.fetchStarts.count
                    var a = 0, o = SessionOutcome.ok, s1 = w.phone.nowMs(), m1 = w.phone.monotonic()
                    repeat {
                        a += 1; s1 = w.phone.nowMs(); m1 = w.phone.monotonic()
                        o = w.session(resetRead: read)
                    } while o == .ok && w.lastEnd == .passLimit && a < 10
                    let firstStart = ring.fetchStarts[before]
                    let token = w.engine.resetReadToken(serial: w.serial) != nil
                    let term = o == .ok ? w.engine.resetRefusal(serial: w.serial, end: w.lastEnd ?? .error, sessionStartMs: s1,
                                                                sessionStartMono: m1, read: read) : .reReadIncomplete
                    w.upload()
                    let u = unsealedCount(w)
                    print("ATTACKSUM \(name) order \(order): background \(oB) \(endB): pending \(mid.resetReadId == read.id && !read.id.isEmpty) replaying \(mid.replaying) cursor \(mid.cursorMs); the page's session read from \(firstStart), \(o) \(w.lastEnd.map { "\($0)" } ?? "-") token \(token); judged \(term.map(\.rawValue) ?? "held") unsealed \(u.all) (below cursor \(u.below))\(term == nil && u.below > 0 ? " VIOL" : "")")
                    XCTAssertFalse(read.id.isEmpty, "\(name): begun mid-session")
                    XCTAssertNotNil(term, "\(name) order \(order): held on a read that never started from 0 (first fetch from \(firstStart))")
                }
            }
        }
    }

    /// C10 (fix 3's rule on the code): the page holds the gate and runs its session as section 8 writes the call
    /// (`runSessionEnded(serial:resetRead:)`), then with `fromPairing: true` as WP-R 8.2's CR4 does.
    func testC10ThePagesSessionUnderTheGate() {
        for pairing in [false, true] {
            let w = world(.sorted, uptime: 10 * hour)
            seed(w)
            w.ring.add(100)
            report("C10", w, 1, attempt: false)
            live(w, hours: 3, each: 20)
            report("C10", w, 2, attempt: false)
            let gate = w.gate
            let entry: SessionGate.Entry? = w.sim.run { await gate.enterPairing() }
            var read = DrainEngine.ResetRead(fromMs: 0, id: "")
            w.setRing { read = DrainEngine.beginResetRead(&$0) }
            let s1 = w.phone.nowMs(), m1 = w.phone.monotonic()
            let o = w.session(fromPairing: pairing, resetRead: read)
            let end = w.lastEnd ?? .error
            let token = w.engine.resetReadToken(serial: w.serial) != nil
            let term = w.engine.resetRefusal(serial: w.serial, end: end, sessionStartMs: s1, sessionStartMono: m1, read: read)
            gate.leavePairing()
            print("ATTACKSUM C10 gate held (\(entry.map { "\($0)" } ?? "-")), fromPairing \(pairing): \(o) \(end) token \(token) judged \(term.map(\.rawValue) ?? "held")")
            XCTAssertEqual(term == nil, pairing)
        }
    }

    /// C11 (the kind-1 text): a ring that logs its clock at odd commands only. After a caught-up sync, the attempt is
    /// refused `stoppedShort`; the next attempt holds when nothing ran between. With `syncs` syncs between two attempts
    /// (the stop text says "Sync again later and try again"), the parity moves.
    func testC11TheKind1RingAndTheStopTextsAdvice() {
        for syncs in 0 ... 3 {
            let w = world(.sorted, per: 4095, uptime: 10 * hour, logs: { $0 % 2 == 1 })
            seed(w)
            w.ring.add(500)
            var sync: [String] = []
            for _ in 1 ... 3 { _ = w.session(); w.upload(); sync.append(w.lastEnd.map { "\($0)" } ?? "-"); live(w, hours: 3, each: 20) }
            var out: [String] = []
            for _ in 1 ... 6 {
                let a = Pkg7Model.attempt(w)
                w.upload()
                out.append(a.term)
                live(w, hours: 1, each: 20)
                for _ in 0 ..< syncs { _ = w.session(); w.upload(); out.append("[sync \(w.lastEnd.map { "\($0)" } ?? "-")]"); live(w, hours: 1, each: 20) }
            }
            print("ATTACKSUM C11 kind 1, \(syncs) syncs between attempts: syncs before \(sync); \(out)")
            XCTAssertEqual(sync.last, "caughtUp"); XCTAssertEqual(out.first, "stoppedShort")
            let held = out.contains("held")
            XCTAssertEqual(held, syncs % 2 == 0, "\(syncs) syncs between")
        }
    }

    /// C12 (the window's edges on the stored state of a real attempt): now - token of -1 ms, 0, 1, 2 min - 1 ms, 2 min,
    /// 2 min + 1 ms and the largest values; then the engine's own judgement in the FINAL's own millisecond.
    func testC12TheWindowsEdges() {
        let w = world(.sorted, uptime: 10 * hour)
        seed(w)
        w.ring.add(100)
        report("C12", w, 1, attempt: false)
        live(w, hours: 3, each: 20)
        report("C12", w, 2, attempt: false)
        var read = DrainEngine.ResetRead(fromMs: 0, id: "")
        w.setRing { read = DrainEngine.beginResetRead(&$0) }
        let s1 = w.phone.nowMs(), m1 = w.phone.monotonic()
        XCTAssertEqual(w.session(resetRead: read), .ok)
        let end = w.lastEnd ?? .error
        guard let t = w.engine.resetReadToken(serial: w.serial) else { XCTFail("no token"); return }
        let f = DrainEngine.resetFreshMs
        func term(_ now: MonoReading?, _ token: DrainEngine.ResetReadToken? = nil) -> DrainEngine.ResetTerm? {
            DrainEngine.resetRefusal(ring: w.ringState, end: end, sessionStartMs: s1, sessionStartMono: m1, read: read,
                                     serial: w.serial, token: token ?? t, nowMono: now)
        }
        func at(_ ms: UInt64) -> MonoReading { MonoReading(bootId: t.mono.bootId, ms: ms) }
        XCTAssertEqual(f, 120_000)
        XCTAssertEqual(term(at(t.mono.ms - 1)), .judgedLate, "-1 ms")
        XCTAssertEqual(term(at(0)), .judgedLate, "the clock back to 0")
        XCTAssertNil(term(at(t.mono.ms)), "0")
        XCTAssertNil(term(at(t.mono.ms + 1)), "1 ms")
        XCTAssertNil(term(at(t.mono.ms + f - 1)), "2 min - 1 ms")
        XCTAssertNil(term(at(t.mono.ms + f)), "2 min")
        XCTAssertEqual(term(at(t.mono.ms + f + 1)), .judgedLate, "2 min + 1 ms")
        XCTAssertEqual(term(at(.max)), .judgedLate, "max")
        XCTAssertEqual(term(nil), .judgedLate, "no reading")
        XCTAssertEqual(term(MonoReading(bootId: "other", ms: t.mono.ms)), .judgedLate, "another boot, the same reading")
        XCTAssertEqual(DrainEngine.resetRefusal(ring: w.ringState, end: end, sessionStartMs: s1, sessionStartMono: m1, read: read,
                                                serial: w.serial, token: nil, nowMono: at(t.mono.ms)), .judgedLate, "persisted state alone")
        XCTAssertNil(w.engine.resetRefusal(serial: w.serial, end: end, sessionStartMs: s1, sessionStartMono: m1, read: read))
        XCTAssertNil(w.engine.resetReadToken(serial: w.serial), "taken")
        print("ATTACKSUM C12 window edges checked; engine judged \((w.phone.monotonic()?.ms ?? 0) - t.mono.ms) ms after the FINAL")
    }
}
