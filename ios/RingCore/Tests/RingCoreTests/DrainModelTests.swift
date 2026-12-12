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
        var ends: [String: Int] = [:]
        let label = "seed \(seed)"
        let w = DrainWorld()
        let ring = w.ring
        ring.perFetch = [8, 32, 128, 4096][rng.int(0 ... 3)]   // 2 per fetch and the 200-pass limit: DrainAcceptTests
        _ = rng.chance(80)
        ring.order = [.filter, .storageOrder, .sorted][extra.int(0 ... 2)]
        ring.emptyIsFF = rng.chance(30)
        let logs: [@Sendable (Int) -> Bool] = [{ _ in true }, { $0 % 2 == 1 }, { $0 == 1 }, { _ in false }, { $0 % 3 == 0 }]
        ring.logsClock = logs[rng.int(0 ... logs.count - 1)]
        let initial = rng.chance(20) ? 0 : rng.int(1 ... 200)
        if extra.chance(60) { ring.tailPerFlush = extra.int(1 ... 6) }
        let reboots = extra.chance(30)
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
        var sessionNumber = 0

        for _ in 0 ..< sessions {
            sessionNumber += 1
            let thisSession = sessionNumber
            // The ring between sessions.
            if rng.chance(5) && reboots {
                ring.reboot()
                rebooted = true
            }
            if !rng.chance(30) { ring.add(rng.int(1 ... 40)) }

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

            let replayingBefore = w.ringState.replaying
            let logBefore = w.log.lines.count
            let sealedBefore = w.sealOrder.count
            let callsBefore = ring.totalCalls
            let disconnectsBefore = ring.disconnectCalls
            let gateSet = w.gate.pairingActive
            let cursorBefore = w.ringState.cursorMs
            let fetchBefore = ring.fetchStarts.count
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
            let replayed = replayingBefore || lines.contains { $0.contains("drain: rebase:") || $0.contains("cursor reset") }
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
            if case .skipped(let reason) = outcome {
                // The gate's refusal makes no call (amendment 17 G-5 rule 1); a START row's skip one disconnect.
                XCTAssertEqual(reason, gateSet ? .gateHeld : .other, context)
                XCTAssertEqual(ring.totalCalls, callsBefore + (gateSet ? 0 : 1), context)
                XCTAssertEqual(ring.disconnectCalls, disconnectsBefore + (gateSet ? 0 : 1), context)
            }
            XCTAssertEqual(batches.filter(\.isFinal).count, outcome == .ok ? 1 : 0, context)
            if !rebooted, let state = try? w.store.read(), let r = state.rings[w.serial] {
                let passed = ring.store.filter { $0.ringMs < r.cursorMs && sealedTimes[$0.uid] == nil }
                XCTAssertEqual(passed.map(\.uid), [], "the cursor passed unsealed records: \(context)")
            }
            if !rebooted {
                for anchor in batches.compactMap(\.anchor) {
                    let ms = anchor["ring_ms"] as! UInt64, at = UInt64(anchor["unix_ms"] as! Int)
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
            w.pass(UInt64(rng.int(1 ... 8)) * hour)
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
            let outcome = w.session()
            if !rebooted { XCTAssertEqual(outcome, .ok, "\(label): quiet session") }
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
        if rebooted, ProcessInfo.processInfo.environment["WP5B_REPORT_REBOOT"] == "1" {
            print("REBOOT \(label) order \(ring.order) per \(ring.perFetch) lost \(w.neverUploaded.count) of \(ring.store.count)")
        }
        if !rebooted {
            XCTAssertEqual(w.neverUploaded.map(\.uid), [], "\(label): records lost")
            if ProcessInfo.processInfo.environment["WP5B_TRACE"] == "\(seed)" {
                for r in w.neverUploaded { print("TRACE lost uid \(r.uid) ms \(r.ringMs) tag \(r.tag) sealed \(sealedTimes[r.uid] ?? 0)") }
                print("TRACE end cursor \(w.ringState.cursorMs) marker \(String(describing: w.ringState.marker)) store tail \(ring.store.suffix(3).map { ($0.uid, $0.ringMs, $0.tag) }) outbox \(w.state.outbox.count)")
            }
        }
    }
}
