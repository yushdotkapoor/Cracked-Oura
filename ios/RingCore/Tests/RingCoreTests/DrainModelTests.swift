// A model-based test of the drain engine and the outbox: random rings (reboots, empty rings, stalls, damaged
// fetches, refusals, a lost link or a failing write at every step, connects that fail or hang, wrong or
// silent authentication) and a server that answers from the A3 table in random order, with the owner
// sometimes clearing a pause or retrying rejected batches. After every session and at the end:
//
// - the outbox is consistent: every entry has its file and every file its entry, no temporary file;
// - no record is sealed twice, except in a session that replays (`replaying` at its start, a rebase or a
//   cursor reset in it); no record is sealed twice within one session;
// - the cursor never passes unsealed data: every record below the cursor has been sealed (until the ring's
//   counter restarts, after which the known limit [M 8] applies);
// - at most one rebase per session;
// - nothing the Allowlist refuses is written, every connection is disconnected and read by one consumer
//   (checked by DrainWorld.session);
// - a session skipped because the wizard holds the gate (`.skipped(.gateHeld)`) makes no transport call,
//   one skipped by a START row (`.skipped(.other)`) exactly one, a disconnect (ruling S1); a session that
//   is not `ok` seals no final batch, an `ok` one exactly one;
// - at the end, after a quiet period: every sealed batch reached the server exactly once, and (without a
//   reboot) every record the ring still holds did;
// - without a reboot, every FINAL anchor is a record the ring wrote, and no record written before the anchor's
//   phone time lies above it (WP-D2);
// - without a reboot, a ring with a live tail and at least 32 records per fetch never ends a session at the pass
//   limit (WP-D2 rule T);
// - without a reboot, an ok session that ends caught up leaves at most the closing fetch's tail (`tailPerFlush`)
//   unsealed above the cursor (WP-D2 ruling R6: the recovery design's CR4 trusts caught up before a ring reset).
//
// WP-D2 adds, on a second generator so that a seed keeps its stock faults: R16's live tail (1-6 records at every
// flush, 60% of seeds), filter, storage and sorted order (a third each), reboots on 30% of seeds only, a buffer
// above one fetch (4%) and an overwriting buffer (25%). WP5B_REPORT_REBOOT=1 prints what each rebooted seed lost
// (the restart handling, PKG-7, is deferred).
//
// WP-D2 ruling R8' adds, with WP5B_SHORT=1 only and on a third generator (so a stock run is unchanged), the review's
// short-answer fault in a quarter of the sessions with no other fault: `burst` records are written at fetch n, and
// the answer after it contradicts an earlier one, so the R6 invariant covers R8' (a) and (b). The ff kind: fetch n,
// after an accepted fetch, is a spurious ff, and the confirming fetch answers only up to the marker held before that
// ACCEPT, which the rollback restores (result 00 or ff). The ff kind raises `fetch_back_ms` to 1000 for its session,
// as if the ring had learned it (the confirming fetch needs it; few model rings learn it), and lowers it back after:
// a raise that outlived its session opened the route of the carried item B (seed 1573: a re-read from 0 at
// `fetch_back_ms` 100 crawls to the pass limit). The far kind: fetch n brings a record 200 days ahead (skipped, so
// made again), and the repeat answers only up to the marker, or (half of them, WP-D2 ruling R10) lacks one record past
// the marker: a middle one, with a later one after it, or the first read's last one while the ring writes 1-3 more
// between the reads. WP5B_REPORT_SHORT=1 prints each session it was set for;
// WP5B_REPORT_ENDS=1 prints how each seed's sessions ended.
// WP5B_REANCHOR=0 turns off PKG-7's re-anchor taps (the owner's "Re-check the ring's clock").

import XCTest
@testable import RingCore

struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
    mutating func int(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &self) }
    mutating func chance(_ percent: Int) -> Bool { int(1 ... 100) <= percent }
}

final class DrainModelTests: XCTestCase {
    private let hour: UInt64 = 3_600_000

    func testRandomRingsAndServersKeepTheInvariants() {
        // WP5B_SEEDS=n runs seeds 1...n (default 40), from WP5B_FIRST if set (to run chunks side by side);
        // WP5B_TRACE=seed runs one seed and prints each session.
        let env = ProcessInfo.processInfo.environment
        let only = env["WP5B_TRACE"].flatMap(UInt64.init)
        let seeds = env["WP5B_SEEDS"].flatMap(UInt64.init) ?? 40
        let first = env["WP5B_FIRST"].flatMap(UInt64.init) ?? 1
        for seed in only.map({ $0 ... $0 }) ?? first ... seeds {
            runModel(seed: seed, sessions: 50)
        }
    }

    private func runModel(seed: UInt64, sessions: Int) {
        var rng = SplitMix64(seed: seed)
        var extra = SplitMix64(seed: seed ^ 0x5eed_d2d2)   // WP-D2's draws, so that `rng` keeps its sequence
        var short = SplitMix64(seed: seed ^ 0x5407_d2d2)   // the short-answer fault's draws (WP5B_SHORT=1)
        let shortFault = ProcessInfo.processInfo.environment["WP5B_SHORT"] == "1"
        var pk = SplitMix64(seed: seed ^ 0x9e07_d2d2)   // PKG-7's draws: the counter, its drift, when a reboot happened
        var capG = SplitMix64(seed: seed ^ 0xca9d_d2d2)   // the capped fault's draws (WP5B_SHORT=1)
        var ph = SplitMix64(seed: seed ^ 0x9407_d2d2)   // PKG-7 z6's draws: the phone's clock, boots under 2 h, take-overs
        var ra = SplitMix64(seed: seed ^ 0x2ea0_d2d2)   // PKG-7 z6's re-anchor taps, so that `ph` keeps its sequence
        var ah = SplitMix64(seed: seed ^ 0xa4ea_d2d2)   // PKG-7 z7's records stored ahead (WP5B_AHEAD=1)
        var aheads: [String] = []
        let reanchorOn = ProcessInfo.processInfo.environment["WP5B_REANCHOR"] != "0"
        let aheadOn = ProcessInfo.processInfo.environment["WP5B_AHEAD"] == "1"
        // PKG-7 z7 (b): the owner's CR4 runs its own re-read from 0 first (WP5B_RESET_READ=0: z7's CR4 on the session itself).
        let resetReadOn = ProcessInfo.processInfo.environment["WP5B_RESET_READ"] != "0"
        // Without WP5B_RESET_TRIES=1 the owner tries only where z7's terms would hold over an unread record (mode O), so the
        // run is the one without (b) up to each such moment; with it also at random, a fifth of those tries cut (mode R).
        let randomTries = ProcessInfo.processInfo.environment["WP5B_RESET_TRIES"] == "1"
        var rr = SplitMix64(seed: seed ^ 0x2e5e_d2d2)   // its attempts and their cut links
        var attemptAfter: (session: Int, fault: String, pre: Bool)?
        var attempts = 0, attemptsHeld = 0, attemptsCut = 0, preHolds = 0, preViolations = 0
        var attemptsPre = 0, heldPre = 0, heldRefused = 0, attemptEnds: [String: Int] = [:], attemptTerms: [String: Int] = [:]
        var heldMaxRecords = 0, heldMaxFetches = 0, heldMaxSessions = 0, heldFetches: [Int] = []
        var ends: [String: Int] = [:]
        let label = "seed \(seed)"
        let w = DrainWorld()
        let ring = w.ring
        ring.perFetch = [8, 32, 128, 4096][rng.int(0 ... 3)]   // 2 per fetch and the 200-pass limit: DrainAcceptTests
        _ = rng.chance(80)
        ring.order = [.filter, .storageOrder, .sorted][extra.int(0 ... 2)]
        ring.emptyIsFF = rng.chance(30)
        let logs: [@Sendable (Int) -> Bool] = [{ _ in true }, { $0 % 2 == 1 }, { $0 == 1 }, { _ in false }, { $0 % 3 == 0 }]
        let logsIndex = rng.int(0 ... logs.count - 1)   // 0 every, 1 odd, 2 first only, 3 never, 4 every third
        ring.logsClock = logs[logsIndex]
        let initial = rng.chance(20) ? 0 : rng.int(1 ... 200)
        if extra.chance(60) { ring.tailPerFlush = extra.int(1 ... 6) }
        let reboots = extra.chance(30)
        // PKG-7 model: the counter is ms since the ring's boot, which may be minutes or days before the pairing.
        ring.realTime = true
        ring.driftPpm = Int64(pk.int(-100 ... 100)) * 2   // z6: the design's bound, +-200 ppm (assumption A1)
        var uptime = pk.chance(10) ? UInt64(pk.int(0 ... 60_000)) : UInt64(pk.int(1 ... 100)) * hour
        if ph.chance(3) { uptime = UInt64(ph.int(60_001 ... 7_200_000)) }   // z6 (F7): boots between a minute and 2 h
        ring.bootAtMs = w.now - uptime
        if extra.chance(4) {
            ring.perFetch = 4096
            ring.add(extra.int(4097 ... 6000))
        } else {
            if extra.chance(25) { ring.capacity = extra.int(300 ... 2000) }
            ring.add(initial)
        }

        var sealedTimes: [UInt32: Int] = [:]
        var sealedCopies = Set<[UInt64]>()   // (uid, ring_ms) of every record sealed
        var rebooted = false
        var rebootLogAt: Int?   // PKG-7 z7 (G2): the log's length at the ring's first reboot; a mark before it is false
        var sessionNumber = 0
        var lastGap: UInt64 = 0
        // PKG-7 z6: the phone's clock may be wrong at the pairing (20% of seeds, up to 2 h either way) and may have no
        // monotonic clock (10%); the server keeps the clean time only within 5 min (rule CLEAN).
        if ph.chance(20) { w.phone.offsetMs = Int64(ph.int(-7_200_000 ... 7_200_000)) }
        if ph.chance(10) { w.phone.hasMonotonic = false }
        let skew0 = w.phone.offsetMs, mono = w.phone.hasMonotonic
        // PKG-7: the pairing after a reset leaves the epoch of the ring's counter, from R16's own 0x42 (the buffer holds only
        // this boot's records).
        Pkg7Model.seed(w)
        let serverClean = Pkg7Model.serverValue(w)
        var phoneSteps = 0, phoneReboots = 0, takeOvers: [String] = [], takeOverReplay = false
        var holdsAfterNewPhone = 0, holdsAfterStep = 0
        var caught = 0, holds = 0, holdsRebooted = 0, violations = 0, carry = 0
        var taps = 0, reanchors = 0, holdsAfterReanchor = 0
        // z7 (G8): a frozen reference (`frozen_since_ms`): whether the seed ever had one, and the caught-up sessions refused
        // while it was set.
        var frozenEver = false, frozenCaught = 0
        // PKG-7 z6 (#6a7234f6): how long `restart_seen_ms` stays set, from the first session that ends with it to the
        // first that ends without it (a re-anchor) or the run's end; in time and in caught-up sessions refused for it.
        var seenEver = false, stuckFrom: UInt64?, stuckCaught = 0, stuckMaxMs: UInt64 = 0, stuckMaxCaught = 0, stuckOpen = false
        func closeStuck(_ from: UInt64) {
            stuckMaxMs = max(stuckMaxMs, w.now - from)
            stuckMaxCaught = max(stuckMaxCaught, stuckCaught)
            stuckFrom = nil
        }
        func checkCR4(_ outcome: SessionOutcome, startMs: UInt64, startMono: MonoReading?, session: Int, fault: String) {
            let seen = w.ringState.restartSeenMs != nil
            if seen, stuckFrom == nil { stuckFrom = w.now; stuckCaught = 0; seenEver = true }
            if w.ringState.frozenSinceMs != nil {
                frozenEver = true
                if outcome == .ok, w.lastEnd == .caughtUp { frozenCaught += 1 }
            }
            if seen, outcome == .ok, w.lastEnd == .caughtUp { stuckCaught += 1 }
            if !seen, let from = stuckFrom { closeStuck(from) }
            guard outcome == .ok, w.lastEnd == .caughtUp else { return }
            caught += 1
            if !w.ringState.ownClockMissed { carry += 1 }
            if resetReadOn {
                // z7's terms on this session: the owner tries a reset at every moment they would hold over an unread record
                // (the worst case, chosen with the oracle); in mode R also at 10% of their other holds and 5% of their refusals.
                let pre = Pkg7Model.cr4(w.ringState, startMs, startMono)
                let tail = Set(ring.store.suffix(ring.tailPerFlush).map(\.uid))
                let unread = pre && ring.store.contains { sealedTimes[$0.uid] == nil && !tail.contains($0.uid) }
                if pre { preHolds += 1 }
                if unread { preViolations += 1 }
                if unread || randomTries && rr.chance(pre ? 10 : 5) { attemptAfter = (session, fault, pre) }
                return
            }
            guard Pkg7Model.cr4(w.ringState, startMs, startMono) else { return }
            recordHold(session: session, fault: fault)
        }
        func recordHold(session: Int, fault: String) {
            holds += 1
            if rebooted { holdsRebooted += 1 }
            if takeOvers.contains(where: { $0.hasPrefix("new") }) { holdsAfterNewPhone += 1 }
            if phoneSteps > 0 { holdsAfterStep += 1 }
            if reanchors > 0 { holdsAfterReanchor += 1 }
            // The closing tail fetch's records are the newest the ring wrote; CR3's page says they are lost.
            let tail = Set(ring.store.suffix(ring.tailPerFlush).map(\.uid))
            let unsealed = ring.store.filter { sealedTimes[$0.uid] == nil && !tail.contains($0.uid) }
            guard !unsealed.isEmpty else { return }
            violations += 1
            let cursor = w.ringState.cursorMs
            let line = "CR4VIOL \(label) s\(session) order \(ring.order) rebooted \(rebooted) unsealed \(unsealed.count) below cursor \(unsealed.filter { $0.ringMs < cursor }.count) ocm \(w.ringState.ownClockMissed) clock \(logsIndex) per \(ring.perFetch) (\(fault))"
            print(line)
            if ProcessInfo.processInfo.environment["WP5B_CR4_STRICT"] == "1" { XCTFail(line) }
        }
        // z7 (b): the attempt, right after the session that chose it. In mode R a fifth of them lose the link at a random moment.
        func attemptCR4(session: Int, fault: String, pre: Bool) {
            attempts += 1
            if pre { attemptsPre += 1 }
            var live = true
            if randomTries, rr.chance(20) {
                let at = UInt64(rr.int(0 ... 4000))
                w.sim.clock.schedule(afterMs: at) { if live { ring.dropLink() } }
            }
            var mark = w.sealOrder.count
            let a = Pkg7Model.attempt(w) { _ in
                for record in w.batches(since: mark).flatMap(\.records) {
                    let uid = SimRing.uid(ofBody: record.body)
                    sealedTimes[uid, default: 0] += 1
                    sealedCopies.insert([UInt64(uid), record.ringMs])
                }
                mark = w.sealOrder.count
            }
            live = false
            if !a.complete { attemptsCut += 1 }
            attemptEnds[a.held ? "held" : a.end, default: 0] += 1
            attemptTerms[a.term, default: 0] += 1   // z7e (H6): the stop text the App would show
            if ProcessInfo.processInfo.environment["WP5B_TRACE"] == "\(seed)" {
                print("TRACE attempt after s\(session): held \(a.held) complete \(a.complete) sessions \(a.sessions) fetches \(a.fetches) cursor \(w.ringState.cursorMs) replaying \(w.ringState.replaying) store \(ring.store.count)")
            }
            guard a.held else { return }
            attemptsHeld += 1
            if pre { heldPre += 1 } else { heldRefused += 1 }
            heldMaxRecords = max(heldMaxRecords, ring.store.count)
            heldMaxFetches = max(heldMaxFetches, a.fetches)
            heldMaxSessions = max(heldMaxSessions, a.sessions)
            heldFetches.append(a.fetches)
            recordHold(session: session, fault: "attempt after \(fault)")
        }

        for _ in 0 ..< sessions {
            sessionNumber += 1
            let thisSession = sessionNumber
            // The ring between sessions.
            if rng.chance(5) && reboots {
                ring.reboot(agoMs: UInt64(pk.int(0 ... Int(lastGap))))
                if !rebooted { rebootLogAt = w.log.lines.count }
                rebooted = true
            }
            if !rng.chance(30) { ring.add(rng.int(1 ... 40)) }
            // PKG-7 z7 (#e759ca13; WP5B_AHEAD=1, on a generator of its own so every other draw keeps its sequence): the
            // ring stores a record dated ahead of its counter (under WP-D's 180 days), and half the time writes on below it.
            if aheadOn, ah.chance(3) {
                let shifts: [UInt64] = [10_000, 120_000, 600_000, 7_200_000, 36_000_000, 3 * 86_400_000]
                let shift = shifts[ah.int(0 ... shifts.count - 1)]
                ring.addStored(ringMs: ring.counterNow() + shift)
                aheads.append("\(shift / 1000)@s\(thisSession)")
                if ah.chance(50) { ring.add(ah.int(1 ... 40)) }
            }
            // PKG-7 z6 (F12): the phone's clock steps (half of them with a phone restart, which unlinks the monotonic
            // clock), the phone restarts alone, and the ring is taken over (WP-R RA6/RA7) by another phone or this one.
            if ph.chance(3) {
                let sizes: [Int64] = [2_000, 10_000, 60_000, 600_000, 3_600_000, 10_800_000]
                let step = sizes[ph.int(0 ... sizes.count - 1)] * (ph.chance(50) ? 1 : -1)
                if ph.chance(50) { w.phone.rebootPhone(); phoneReboots += 1 }
                w.phone.offsetMs += step
                phoneSteps += 1
            }
            if ph.chance(3) { w.phone.rebootPhone(); phoneReboots += 1 }
            if ph.chance(2) {
                takeOverReplay = true
                if ph.chance(60) {
                    let skew = Int64(ph.int(-600_000 ... 600_000))
                    Pkg7Model.takeOverNewPhone(w, serverValue: serverClean, skewMs: skew)
                    takeOvers.append("new(\(skew / 1000)s,\(w.ringState.cleanBeforeMs == nil ? "no clean" : "clean"))")
                } else {
                    Pkg7Model.takeOverSamePhone(w)
                    takeOvers.append("same")
                }
            }
            // PKG-7 z6 (#faf77f1b): the owner taps "Re-check the ring's clock" on CR4's refusal page before 30% of the
            // sessions while `restart_seen_ms` is set, mostly after setting the phone's clock right (the page asks for
            // automatic time); `DrainEngine.reanchor` keeps its own guards (WP5B_REANCHOR=0: never). z7 (G8): also while the
            // reference is frozen.
            if reanchorOn, w.ringState.restartSeenMs != nil || w.ringState.frozenSinceMs != nil, ra.chance(30) {
                if ra.chance(80) { w.phone.offsetMs = 0 }
                let phoneNow = w.phone.nowMs(), serverNow = w.now, mono = w.phone.monotonic()
                var done = false
                w.setRing { done = DrainEngine.reanchor(&$0, serverValueMs: serverClean, serverNowMs: serverNow, phoneNowMs: phoneNow, mono: mono) }
                taps += 1
                if done { reanchors += 1 }
            }

            // One fault for this session, or none.
            var fault = "none"
            var transitCopy = false
            let fetchesSoFar = ring.fetchStarts.count
            switch rng.int(0 ... 19) {
            case 0: fault = "drop after a write"; ring.dropAfterWrite = ring.writeCalls + rng.int(1 ... 12)
            case 1: fault = "write throws"; ring.failWrite = ring.writeCalls + rng.int(1 ... 12)
            case 2:
                let at = UInt64(rng.int(0 ... 4000))
                fault = "drop at \(at) ms"
                w.sim.clock.schedule(afterMs: at) { if sessionNumber == thisSession { ring.dropLink() } }
            case 3, 4:
                let modes: [SimRing.FetchMode] = [
                    .damaged, .badEnvelope, .silence, .stall(afterChunks: 1), .dropAfterChunks(1), .ff, .result(0x05),
                    .notifications([[0x2f, 0x02, 0x00, 0x41]]), .notifications([[0x2f, 0x02, 0x2f, 0x00]]),
                    .notifications([[0x2f, 0x02, 0x2f, 0x01]]), .bytesLeft(50), .chatter,
                ]
                let mode = modes[rng.int(0 ... modes.count - 1)]
                let n = fetchesSoFar + rng.int(1 ... 4)
                fault = "fetch \(n - fetchesSoFar): \(mode)"
                ring.fetchMode = { k, _ in k == n ? mode : .normal }
            case 5: fault = "auth silence"; ring.authMode = .silence
            case 6: fault = "auth drop"; ring.authMode = .drop
            case 7: fault = "nonce"; ring.nonceMode = rng.chance(50) ? .silence : .length(3)
            case 8: fault = "flush"; ring.flushMode = [.silence, .chatter, .refuse(0x01)][rng.int(0 ... 2)]
            case 9: fault = "battery"; ring.batteryMode = .silence
            case 10: fault = "connect"; ring.connectMode = [.fail, .hang, .late(ms: 40_000)][rng.int(0 ... 2)]
            case 11 where rng.chance(20): fault = "wrong key"; ring.authMode = .result(0x01)
            case 12 where rng.chance(30): fault = "gate"; w.enterPairing()
            case 13:
                // WP-D: the first or last record of one fetch far ahead in transit: under 180 days (accepted,
                // then not found again), over them (skipped, then read again), or at 2^53 - 1.
                let shift: UInt64 = [10_000_000_000, 200 * 86_400_000, 0][rng.int(0 ... 2)]
                let first = rng.chance(30)
                let n = fetchesSoFar + rng.int(1 ... 4)
                fault = "fetch \(n - fetchesSoFar): \(first ? "first" : "last") record +\(shift)"
                transitCopy = true
                ring.fetchMode = { k, start in
                    var recs = ring.selected(from: start)
                    guard k == n, !recs.isEmpty else { return .normal }
                    let i = first ? 0 : recs.count - 1
                    let r = recs[i]
                    let top: UInt64 = (1 << 53) - 1
                    recs[i] = SimRing.Stored(ringMs: shift == 0 ? top : min(r.ringMs + shift, top), tag: r.tag, uid: r.uid, body: r.body)
                    let c = recs.count
                    let summary: [UInt8] = [0x2f, 0x0a, 0x42, UInt8(c & 0xff), UInt8(c >> 8 & 0xff), 100, 0, 0, 0, 0, 0x00, 0x00]
                    return .notifications(SimRing.chunks(recs, size: ring.chunkBytes) + [summary])
                }
            default: break
            }
            // The short-answer fault (WP5B_SHORT=1; see the top). It answers no fetch it cannot tell from the truth: the
            // ff kind's ff needs a marker and `fetch_back_ms` 1000 (below it an ff widens the window: the stock ff fault's
            // class), and only an answer that holds the marker is cut, at it, or (R10) lacks one record past it.
            var cut = false
            var backBefore: UInt64?
            if shortFault, fault == "none", short.chance(25) {
                let n = fetchesSoFar + short.int(2 ... 4)
                let burst = short.int(0 ... 40)
                let far = short.chance(50)
                let result: UInt8 = !far && short.chance(30) ? 0xff : 0x00
                let omit = far && short.chance(50)   // R10: the repeat lacks a record past the marker instead
                let last = omit && short.chance(50)   // the first read's last one, and more written between the reads
                let pick = omit && !last ? short.int(0 ... 999) : 0
                let between = last ? short.int(1 ... 3) : 0
                let kind = last ? "a far record, then a repeat without the last record, \(between) written between"
                    : omit ? "a far record, then a repeat without a middle record" : far ? "a far record, then a short repeat"
                    : "ff, then a short confirming answer, result \(result)"
                fault = "short: fetch \(n - fetchesSoFar): \(kind), \(burst) written"
                if !far {
                    backBefore = w.ringState.fetchBackMs
                    w.setRing { $0.fetchBackMs = 1000 }
                }
                var held: Marker?
                var heldStart: UInt64?
                var firstLast: SimRing.Stored?
                ring.fetchMode = { k, start in
                    func answer(_ recs: [SimRing.Stored]) -> SimRing.FetchMode {
                        let c = recs.count
                        return .notifications(SimRing.chunks(recs, size: ring.chunkBytes)
                                              + [[0x2f, 0x0a, 0x42, UInt8(c & 0xff), UInt8(c >> 8 & 0xff), 100, 0, 0, 0, 0, 0x00, result]])
                    }
                    if k == (far ? n : n - 1) { held = w.ringState.marker; heldStart = start }
                    if k == n {
                        ring.add(burst)
                        if !far { return held != nil && w.ringState.fetchBackMs >= 1000 ? .ff : .normal }
                        let recs = ring.selected(from: start)
                        guard held != nil, let lastRecord = recs.last else { return .normal }
                        firstLast = lastRecord
                        let record = SimRing.Stored(ringMs: lastRecord.ringMs + 200 * 86_400_000, tag: 0x60, uid: 0x7fff_0001,
                                                    body: [0xdd] + littleEndianBytes(UInt64(0x7fff_0001), count: 4))
                        return answer(recs + [record])
                    }
                    if k == n + 1, start == heldStart, let m = held {
                        if last { ring.add(between) }
                        let recs = ring.selected(from: start)
                        if let i = recs.firstIndex(where: { $0.tag == m.tag && $0.ringMs == m.ringMs }) {
                            if last {
                                guard let x = firstLast, let j = recs.firstIndex(of: x), j > i else { return .normal }
                                cut = true
                                var rest = recs
                                rest.remove(at: j)
                                return answer(rest)
                            }
                            if omit {
                                let middle = recs.count - i - 2   // past the marker, with a later record after it
                                guard middle > 0 else { return .normal }
                                cut = true
                                var rest = recs
                                rest.remove(at: i + 1 + pick % middle)
                                return answer(rest)
                            }
                            cut = true
                            return answer(Array(recs[...i]))
                        }
                    }
                    return .normal
                }
            }

            // The capped fault (WP5B_SHORT=1, own generator; the carried item of WP-D2's landing): fetch n is cut past the
            // marker with bytes left, and the next fetch answers only up to that fetch's last record, while the ring holds
            // more. R8' (c) makes that answer no top.
            if shortFault, fault == "none", capG.chance(25) {
                let n = fetchesSoFar + capG.int(1 ... 3)
                fault = "capped: fetch \(n - fetchesSoFar) cut with bytes left, the next brings nothing new"
                var cutLast: SimRing.Stored?
                ring.fetchMode = { k, start in
                    func answer(_ recs: [SimRing.Stored], left: Int) -> SimRing.FetchMode {
                        let c = recs.count
                        return .notifications(SimRing.chunks(recs, size: ring.chunkBytes)
                            + [[0x2f, 0x0a, 0x42, UInt8(c & 0xff), UInt8(c >> 8 & 0xff), 100] + littleEndianBytes(UInt64(left * 16), count: 4) + [0x00, 0x00]])
                    }
                    let recs = ring.selected(from: start)
                    if k == n {
                        let m = w.ringState.marker
                        let found = m.flatMap { m in recs.firstIndex { $0.tag == m.tag && $0.ringMs == m.ringMs } }
                        guard m == nil || found != nil else { return .normal }
                        let i = found ?? -1
                        guard recs.count - i >= 3 else { return .normal }
                        let keep = i + 1 + (recs.count - i - 1) / 2
                        cutLast = recs[keep - 1]
                        return answer(Array(recs[..<keep]), left: recs.count - keep)
                    }
                    if k == n + 1, let x = cutLast, let j = recs.firstIndex(of: x), j < recs.count - 1 {
                        return answer(Array(recs[...j]), left: 0)   // nothing new, while the ring holds more
                    }
                    return .normal
                }
            }

            let replayingBefore = w.ringState.replaying
            let logBefore = w.log.lines.count
            let sealedBefore = w.sealOrder.count
            let callsBefore = ring.totalCalls
            let disconnectsBefore = ring.disconnectCalls
            let gateSet = w.gate.pairingActive
            let cursorBefore = w.ringState.cursorMs
            let fetchBefore = ring.fetchStarts.count
            let startMs = w.phone.nowMs(), startMono = w.phone.monotonic()
            let outcome = w.session()
            let end = w.lastEnd.map { "\($0)" } ?? "-"
            ends[end, default: 0] += 1
            if fault == "none" { ends["none " + end, default: 0] += 1 }
            if ProcessInfo.processInfo.environment["WP5B_TRACE"] == "\(seed)" {
                let sealedNow = w.batches(since: sealedBefore).flatMap(\.records).map { SimRing.uid(ofBody: $0.body) }
                print("TRACE s\(thisSession) fault=\(fault) out=\(outcome) cursor \(cursorBefore)->\(w.ringState.cursorMs) fetches=\(Array(ring.fetchStarts[fetchBefore...])) sealed=\(sealedNow.first.map { "\($0)" } ?? "-")...\(sealedNow.last.map { "\($0)" } ?? "-") n=\(sealedNow.count) replaying \(replayingBefore)->\(w.ringState.replaying) rebooted=\(rebooted) order=\(ring.order) per=\(ring.perFetch) tail=\(ring.tailPerFlush) cap=\(ring.capacity.map(String.init) ?? "-") store=\(ring.store.count) log=\(Array(w.log.lines[logBefore...]).filter { !$0.contains("flush:") })")
            }
            let context = "\(label), session \(thisSession), fault \(fault), outcome \(outcome)"

            // Faults end with the session.
            ring.dropAfterWrite = nil
            ring.failWrite = nil
            ring.fetchMode = { _, _ in .normal }
            ring.authMode = .ok
            ring.nonceMode = .ok
            ring.flushMode = .reply(live: 2)
            ring.batteryMode = .reply
            ring.connectMode = .ok
            w.gate.leavePairing()
            if let back = backBefore { w.setRing { $0.fetchBackMs = min($0.fetchBackMs, back) } }

            // Invariants of the session.
            w.assertOutboxConsistent()
            let lines = Array(w.log.lines[logBefore...])
            XCTAssertLessThanOrEqual(w.rebases(in: lines), 1, context)
            let replayed = replayingBefore || takeOverReplay || lines.contains { $0.contains("drain: rebase:") || $0.contains("cursor reset") }
            let batches = w.batches(since: sealedBefore)
            // Fault 13 only, by identity: a copy damaged in transit differs from its record in ring_ms only.
            var inSession = Set<[UInt64]>()
            for record in batches.flatMap(\.records) {
                let uid = SimRing.uid(ofBody: record.body)
                let copy = [UInt64(uid), record.ringMs]
                XCTAssertTrue(inSession.insert(transitCopy ? copy : [UInt64(uid)]).inserted, "a record sealed twice in one session: \(context)")
                let again = transitCopy ? sealedCopies.contains(copy) : sealedTimes[uid] != nil
                if again && !replayed { XCTFail("record \(uid) sealed again outside a replay: \(context)") }
                sealedTimes[uid, default: 0] += 1
                sealedCopies.insert(copy)
            }
            checkCR4(outcome, startMs: startMs, startMono: startMono, session: thisSession, fault: fault)
            if outcome == .ok, w.lastEnd == .caughtUp { takeOverReplay = false }
            if case .skipped(let reason) = outcome {
                // The gate's refusal makes no call (amendment 17 G-5 rule 1); a START row's skip one disconnect.
                XCTAssertEqual(reason, gateSet ? .gateHeld : .other, context)
                XCTAssertEqual(ring.totalCalls, callsBefore + (gateSet ? 0 : 1), context)
                XCTAssertEqual(ring.disconnectCalls, disconnectsBefore + (gateSet ? 0 : 1), context)
            }
            XCTAssertEqual(batches.filter(\.isFinal).count, outcome == .ok ? 1 : 0, context)
            // z7: a record stored ahead strands what is written below it until the re-read, as a restart does.
            if !rebooted, aheads.isEmpty, let state = try? w.store.read(), let r = state.rings[w.serial] {
                let passed = ring.store.filter { $0.ringMs < r.cursorMs && sealedTimes[$0.uid] == nil }
                XCTAssertEqual(passed.map(\.uid), [], "the cursor passed unsealed records: \(context)")
            }
            if !rebooted, aheads.isEmpty {   // z7: a record stored ahead breaks ring_ms rising with the writes
                for anchor in batches.compactMap(\.anchor) {
                    // z6: the anchor is in the phone's time; the ring's writes in the sim's.
                    guard let ms = anchor["ring_ms"] as? UInt64, let unix = anchor["unix_ms"] as? Int else {
                        XCTFail("an anchor without ring_ms or unix_ms: \(context)"); continue
                    }
                    let at = UInt64(Int64(unix) - w.phone.offsetMs)
                    XCTAssertTrue(ring.written.contains { $0.ringMs == ms }, "an anchor on no record the ring wrote: \(context)")
                    // Strictly before: the next flush, sent the instant the summary arrives, writes at `at`.
                    let above = ring.written.first { $0.atMs < at && $0.ringMs > ms }
                    XCTAssertNil(above, "a stale anchor (\(ms) at \(at)): \(context)")
                }
                if ring.tailPerFlush > 0 && ring.perFetch >= 32 {
                    XCTAssertNotEqual(w.lastEnd, .passLimit, "a tail ran to the pass limit: \(context)")
                }
                if outcome == .ok, w.lastEnd == .caughtUp, let cursor = (try? w.store.read())?.rings[w.serial]?.cursorMs {
                    let left = ring.store.filter { $0.ringMs > cursor && sealedTimes[$0.uid] == nil }
                    XCTAssertLessThanOrEqual(left.count, ring.tailPerFlush, "caught up with \(left.count) records unsealed above the cursor: \(context)")
                }
            }

            if fault.hasPrefix("short"), ProcessInfo.processInfo.environment["WP5B_REPORT_SHORT"] == "1" {
                let rolledBack = lines.contains { $0.contains("ff at the top: the marker's record was not delivered again") }
                let cursor = (try? w.store.read())?.rings[w.serial]?.cursorMs ?? 0
                let above = ring.store.filter { $0.ringMs > cursor && sealedTimes[$0.uid] == nil }.count
                print("SHORTFAULT \(label) s\(thisSession) cut \(cut) rolled back \(rolledBack) end \(end) rebooted \(rebooted) tail \(ring.tailPerFlush) unsealed above \(above) (\(fault))")
            }

            if let a = attemptAfter { attemptAfter = nil; attemptCR4(session: a.session, fault: a.fault, pre: a.pre) }

            // The server, from the A3 table in random order.
            let answers: [UploadAction] = [
                .done, .done, .done, .done, .reject(code: "bad_header"), .pauseUploads(code: "ring_not_authorised"),
                .stopAuth(code: "401"), .retryAfter(seconds: 30), .retryAfter(seconds: Int.max), .backoff,
                .showBug(code: "not_found"),
            ]
            w.upload { _ in answers[rng.int(0 ... answers.count - 1)] }
            w.assertOutboxConsistent()

            // The owner.
            if rng.chance(50) { try? w.store.clearUploadPause() }
            if rng.chance(30) { try? w.store.retryRejected() }
            if rng.chance(50) { try? w.store.clearDrainPause() }
            if rng.chance(50) { try? w.store.clearLatch() }
            w.assertOutboxConsistent()
            lastGap = UInt64(rng.int(1 ... 8)) * hour
            w.pass(lastGap)
        }

        // A quiet end: the owner clears everything, the ring behaves (and stops writing), the server answers 200.
        ring.tailPerFlush = 0
        try? w.store.clearUploadPause()
        try? w.store.clearDrainPause()
        try? w.store.clearLatch()
        try? w.store.retryRejected()
        // Sessions an hour apart (no six-hour rebase) until one ends at the newest record; a ring whose counter
        // restarted may lose its marker for ever when it delivers in storage order, so only `ok` is required
        // only without a reboot.
        var quiet = 0
        for _ in 0 ..< 40 {
            sessionNumber += 1
            quiet += 1
            let sealedBefore = w.sealOrder.count
            let startMs = w.phone.nowMs(), startMono = w.phone.monotonic()
            let qCursor = w.ringState.cursorMs, qLog = w.log.lines.count
            let outcome = w.session()
            if ProcessInfo.processInfo.environment["WP5B_TRACE"] == "\(seed)" {   // PKG-7 z7: the quiet sessions too
                print("TRACE q\(quiet) out=\(outcome) cursor \(qCursor)->\(w.ringState.cursorMs) replaying \(w.ringState.replaying) restart \(String(describing: w.ringState.restart)) log=\(Array(w.log.lines[qLog...]).filter { $0.contains("rebase") || $0.contains("restart") })")
            }
            for record in w.batches(since: sealedBefore).flatMap(\.records) { sealedTimes[SimRing.uid(ofBody: record.body), default: 0] += 1 }
            checkCR4(outcome, startMs: startMs, startMono: startMono, session: sessionNumber, fault: "quiet")
            if !rebooted { XCTAssertEqual(outcome, .ok, "\(label): quiet session") }
            if let a = attemptAfter { attemptAfter = nil; attemptCR4(session: sessionNumber, fault: a.fault, pre: a.pre) }
            w.upload()
            w.pass(hour)
            if !rebooted, outcome == .ok, w.ringState.cursorMs == ring.store.last?.ringMs ?? 0, !w.ringState.replaying { break }
        }
        for _ in 0 ..< 10 where !w.state.outbox.isEmpty {
            w.upload()
            w.pass(7 * hour)
        }
        XCTAssertEqual(w.state.outbox.count, 0, "\(label): the outbox drains")
        XCTAssertEqual(((try? w.files.list(w.store.rejectedDirectory)) ?? []).count, 0, label)
        for id in w.sealOrder {
            XCTAssertEqual(w.serverBatches[id], 1, "\(label): batch \(id) reached the server \(w.serverBatches[id] ?? 0) times")
        }
        if ProcessInfo.processInfo.environment["WP5B_REPORT_ENDS"] == "1" {
            print("ENDS \(label) rebooted \(rebooted) quiet \(quiet) \(ends.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
        }
        if let from = stuckFrom { closeStuck(from); stuckOpen = true }
        // PKG-7 z7 (G2): first-link marks from a cursor above the counter, and those before any ring reboot (false).
        let g2Marks = w.log.lines.indices.filter { w.log.lines[$0].contains("above the counter at a first link") }
        let g2False = g2Marks.filter { rebootLogAt == nil || $0 < rebootLogAt! }.count
        let aheadNotes = w.log.lines.filter { $0.contains("ahead: the cursor lies") }.count
        if ProcessInfo.processInfo.environment["WP5B_REPORT_CR4"] == "1" {
            print("G2 \(label) marks \(g2Marks.count) false \(g2False) rebooted \(rebooted) order \(ring.order)")
            if resetReadOn {
                let f = heldFetches.sorted()
                print("RESETREAD \(label) mode \(randomTries ? "R" : "O") rebooted \(rebooted) order \(ring.order) per \(ring.perFetch) caught \(caught) preHolds \(preHolds) preViol \(preViolations) attempts \(attempts) held \(attemptsHeld) cut \(attemptsCut) attemptsPre \(attemptsPre) heldPre \(heldPre) heldRefused \(heldRefused) heldMaxRecords \(heldMaxRecords) heldMaxFetches \(heldMaxFetches) heldMedianFetches \(f.isEmpty ? 0 : f[f.count / 2]) heldMaxSessions \(heldMaxSessions) ends \(attemptEnds.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")) terms \(attemptTerms.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ","))")
            }
            if aheadOn { print("AHEAD \(label) stored \(aheads.count) shifts \(aheads.joined(separator: ",")) notes \(aheadNotes) rebooted \(rebooted) order \(ring.order) lost \(w.neverUploaded.count) pending above cursor \(w.neverUploaded.filter { $0.ringMs >= w.ringState.cursorMs }.count) replaying \(w.ringState.replaying)") }
            print("CR4 \(label) rebooted \(rebooted) order \(ring.order) caught \(caught) holds \(holds) after-reboot \(holdsRebooted) viol \(violations) carry \(carry) clock \(logsIndex) uptime \(uptime / 1000)s drift \(ring.driftPpm) skew0 \(skew0 / 1000)s mono \(mono) serverClean \(serverClean != nil) steps \(phoneSteps) phoneReboots \(phoneReboots) takeovers \(takeOvers.isEmpty ? "-" : takeOvers.joined(separator: ",")) restartSeen \(w.ringState.restartSeenMs != nil) clean \(w.ringState.cleanBeforeMs != nil) holdsAfterNewPhone \(holdsAfterNewPhone) holdsAfterStep \(holdsAfterStep) taps \(taps) reanchors \(reanchors) holdsAfterReanchor \(holdsAfterReanchor) seenEver \(seenEver) stuckMax \(stuckMaxMs / 3_600_000)h stuckMaxCaught \(stuckMaxCaught) stuckOpen \(stuckOpen) frozenEver \(frozenEver) frozenEnd \(w.ringState.frozenSinceMs != nil) frozenCaught \(frozenCaught)")
        }
        if rebooted, ProcessInfo.processInfo.environment["WP5B_REPORT_REBOOT"] == "1" {
            // PKG-7 z7: of those, the ones at or above the final cursor are still to be read (end-of-run accounting).
            let pendingAbove = w.neverUploaded.filter { $0.ringMs >= w.ringState.cursorMs }.count
            print("REBOOT \(label) order \(ring.order) per \(ring.perFetch) lost \(w.neverUploaded.count) of \(ring.store.count) clock \(logsIndex) cap \(ring.capacity.map(String.init) ?? "-") pending above cursor \(pendingAbove) replaying \(w.ringState.replaying)")
        }
        if !rebooted, aheads.isEmpty { XCTAssertEqual(w.neverUploaded.map(\.uid), [], "\(label): records lost") }
        do {   // PKG-7 z7: the trace lists the records lost on a rebooted seed too
            if ProcessInfo.processInfo.environment["WP5B_TRACE"] == "\(seed)" {
                for r in w.neverUploaded { print("TRACE lost uid \(r.uid) ms \(r.ringMs) tag \(r.tag) sealed \(sealedTimes[r.uid] ?? 0)") }
                print("TRACE end cursor \(w.ringState.cursorMs) marker \(String(describing: w.ringState.marker)) store tail \(ring.store.suffix(3).map { ($0.uid, $0.ringMs, $0.tag) }) outbox \(w.state.outbox.count)")
            }
        }
        // PKG-7 z7 (G2's accounting): three more sessions 7 h apart, the ring writing nothing but their own 0x42s, so
        // that a pending crossover or the 6-hour rule may re-read. What is still never uploaded after them is stranded;
        // the REBOOT line's count also holds what the next re-read would bring (end-of-run accounting).
        if rebooted, ProcessInfo.processInfo.environment["WP5B_REPORT_DRAINOUT"] == "1" {
            let count = Int(ProcessInfo.processInfo.environment["WP5B_DRAINOUT_N"] ?? "") ?? 3   // more: a later crossover
            for _ in 0 ..< count {
                w.pass(7 * hour)
                _ = w.session()
                w.upload()
            }
            print("DRAINOUT \(label) sessions \(count) order \(ring.order) per \(ring.perFetch) lost \(w.neverUploaded.count) of \(ring.store.count) below cursor \(w.neverUploaded.filter { $0.ringMs < w.ringState.cursorMs }.count)")
        }
    }
}
