// SYNC-PROGRESS: the progress board is read-only for the drain. With a board the session's writes and their times, its
// log, its state and its sealed batches are those without one; and over a multi-fetch session the board moves through
// the phases in order with a share read that never falls.
import XCTest
@testable import RingCore

final class DrainProgressTests: XCTestCase {
    private let hour: UInt64 = 3_600_000

    /// A ring whose counter follows the phone clock, with a clock epoch, 30 records a fetch and `records` waiting.
    private func world(_ progress: SyncProgressBoard?, records: Int = 200) -> DrainWorld {
        let w = DrainWorld(progress: progress)
        w.ring.realTime = true
        w.ring.bootAtMs = w.now - 2 * hour
        w.ring.perFetch = 30
        Pkg7Model.seed(w)
        for _ in 0 ..< 4 {
            w.pass(hour)
            w.ring.add(records / 4)
        }
        return w
    }

    private struct Trace: Equatable {
        let writes: [[UInt8]], writeTimes: [UInt64], events: [String], log: [String], state: AppState, batches: [[UInt8]]
        let outcomes: [String]
    }

    /// Three sessions (the first reads the backlog over several fetches, then two more), with uploads between.
    private func trace(_ w: DrainWorld) -> Trace {
        var outcomes: [String] = [], batches: [[UInt8]] = []
        for _ in 0 ..< 3 {
            outcomes.append("\(w.session()) \(w.lastEnd.map { "\($0)" } ?? "-")")
            batches += w.state.outbox.compactMap { w.files.contents(w.store.path(of: $0)) }   // before the upload removes them
            w.upload()
            w.pass(hour)
            w.ring.add(40)
        }
        return Trace(writes: w.ring.writes, writeTimes: w.ring.writeTimes, events: w.ring.events, log: w.log.lines, state: w.state,
                     batches: batches, outcomes: outcomes)
    }

    func testTheDrainIsTheSameWithAndWithoutABoard() {
        let board = SyncProgressBoard()
        var seen = 0
        board.didSet = { _ in seen += 1 }
        let without = trace(world(nil))
        let with = trace(world(board))
        XCTAssertGreaterThan(seen, 0, "the board was never set")
        XCTAssertGreaterThan(without.writes.count, 10)
        XCTAssertEqual(without.writes, with.writes)
        XCTAssertEqual(without.writeTimes, with.writeTimes)
        XCTAssertEqual(without.events, with.events)
        XCTAssertEqual(without.log, with.log)
        XCTAssertEqual(without.state, with.state)
        XCTAssertEqual(without.batches, with.batches)
        XCTAssertFalse(without.batches.isEmpty)
        XCTAssertEqual(without.outcomes, with.outcomes)
    }

    func testPhasesInOrderAndTheShareNeverFalls() {
        let board = SyncProgressBoard()
        var seen: [SyncProgress] = []
        board.didSet = { if let p = $0 { seen.append(p) } }
        let w = world(board)
        XCTAssertEqual(w.session(), .ok)
        let fetches = w.log.count(containing: "drain: fetch: back")
        XCTAssertGreaterThan(fetches, 3, "not a multi-fetch session")

        var phases: [SyncProgress.Phase] = []
        for p in seen where phases.last != p.phase { phases.append(p.phase) }
        XCTAssertEqual(phases, [.connecting, .unlocking, .preparing, .reading, .done])

        let shares = seen.compactMap(\.readFraction)
        XCTAssertGreaterThan(Set(shares).count, 3, "the share moved too seldom: \(shares)")
        XCTAssertEqual(shares, shares.sorted(), "the share fell")
        XCTAssertTrue(shares.allSatisfy { $0 >= 0 && $0 <= 1 })
        XCTAssertGreaterThan(shares.last!, 0.9, "a caught-up session read nearly all: \(shares)")
        XCTAssertEqual(board.current?.phase, .done)
        XCTAssertEqual(board.current?.readFraction, shares.last)
        XCTAssertEqual(seen.map(\.fill), seen.map(\.fill).sorted(), "the ring went back")
        XCTAssertEqual(board.current?.fill, 0.15 + 0.75 * shares.last!, "its end leaves the ring where it was")

        // The upload after it, as the app runs it.
        board.beginUpload()
        XCTAssertEqual(board.current, SyncProgress(phase: .uploading))
        board.endUpload()
        XCTAssertNil(board.current, "nothing to show until the next session")
        board.beginUpload()
        XCTAssertNil(board.current, "an upload after a skipped session (no phase set) shows nothing")
    }

    /// No clock epoch (a first link): no counter estimate, so no share; the phases still move.
    func testNoEpochNoShare() {
        let board = SyncProgressBoard()
        var seen: [SyncProgress] = []
        board.didSet = { if let p = $0 { seen.append(p) } }
        let w = world(board)
        w.setRing { $0.clockEpoch = nil }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertTrue(seen.contains { $0.phase == .reading })
        XCTAssertTrue(seen.allSatisfy { $0.readFraction == nil })
    }

    /// Ring setup's session has no upload pass after it: it empties the board, so the next sync starts afresh.
    func testRingSetupsSessionEndsItsSync() {
        let board = SyncProgressBoard()
        var seen: [SyncProgress] = []
        board.didSet = { if let p = $0 { seen.append(p) } }
        let w = world(board)
        XCTAssertEqual(w.session(fromPairing: true), .ok)
        XCTAssertGreaterThan(seen.last?.fill ?? 0, 0.5)
        XCTAssertNil(board.current)
        board.set(.connecting)
        XCTAssertEqual(board.current?.fill, 0.05)
    }

    /// UI-FIX-2 N5: the board is emptied only once the session is saved, or the strip would read the old times for 30 s;
    /// and on every path: a session that failed, a commit that threw, a wizard's run that was cancelled (not saved).
    func testRingSetupsSessionIsSavedBeforeTheBoardIsEmpty() {
        for path in ["ok", "connect failed", "commit failed", "cancelled"] {
            let board = SyncProgressBoard()
            let w = world(board)
            let before = w.ringState
            var cleared: [RingState] = []
            board.didSet = { if $0 == nil { cleared.append(w.ringState) } }
            switch path {
            case "connect failed": w.ring.connectMode = .fail
            case "commit failed": w.faulty.refuse = { $0.hasSuffix(".orb.tmp") }
            default: break
            }
            if path == "cancelled" {
                let engine = w.engine, serial = w.serial
                _ = w.sim.executor.start {
                    withUnsafeCurrentTask { $0?.cancel() }
                    _ = await engine.runSession(serial: serial, fromPairing: true)
                }
                w.sim.runUntil(ms: w.now + 3_600_000)
                XCTAssertEqual(w.log.count(containing: "not saved"), 1)
            } else {
                let outcome = w.session(fromPairing: true)
                XCTAssertEqual(outcome == .ok, path == "ok", path)
                XCTAssertNotEqual(cleared.first?.nextAttemptMs, before.nextAttemptMs, "\(path): emptied before the save")
            }
            XCTAssertEqual(cleared.count, 1, path)
            XCTAssertEqual(cleared.first, w.ringState, path)
            XCTAssertNil(board.current, path)
        }
    }

    /// A session that fails ends the board failed; an upload may then show.
    func testAFailedSessionEndsFailed() {
        let board = SyncProgressBoard()
        let w = world(board)
        w.ring.connectMode = .fail
        if case .error = w.session() {} else { XCTFail("not an error") }
        XCTAssertEqual(board.current?.phase, .failed)
        board.beginUpload()
        XCTAssertEqual(board.current?.phase, .uploading)
    }

    /// An upload never covers a running session's phase, and its end leaves that phase.
    func testUploadDoesNotOverwriteARunningSession() {
        let board = SyncProgressBoard()
        board.set(.connecting)
        board.read(0.4)
        board.beginUpload()
        XCTAssertEqual(board.current, SyncProgress(phase: .reading, readFraction: 0.4))
        board.endUpload()
        XCTAssertEqual(board.current, SyncProgress(phase: .reading, readFraction: 0.4))
        board.read(0.2)
        XCTAssertEqual(board.current?.readFraction, 0.4)
        board.set(.connecting)
        XCTAssertNil(board.current?.readFraction, "a new session starts from no share")
    }

    /// N6: a damaged epoch gives no share and never traps.
    func testAnAbsurdEpochGivesNoCounter() {
        let mono = MonoReading(run: "r", ms: 10)
        for e in [ClockEpoch(epochMs: .min, atMs: .max, offsetMs: .min, mono: nil, spanMs: 0),   // atMs beyond Int64
                  ClockEpoch(epochMs: .min, atMs: 5, offsetMs: 0, mono: nil, spanMs: 0),       // overflows
                  ClockEpoch(epochMs: 0, atMs: 5, offsetMs: .min, mono: nil, spanMs: 0),       // overflows
                  ClockEpoch(epochMs: .max, atMs: 5, offsetMs: 0, mono: nil, spanMs: 0),       // below 0
                  ClockEpoch(epochMs: -(.max), atMs: UInt64(Int64.max), offsetMs: 0, mono: MonoReading(run: "r", ms: 0), spanMs: 0)] {
            XCTAssertNil(DrainEngine.counterEstimate(e, nowMs: 6, mono: mono), "\(e)")
            _ = DrainEngine.counterEstimate(e, nowMs: .max, mono: mono)   // never traps
        }
        // A sane one: the counter at the reference (1000 - 0 - 400 = 600) plus the monotonic time since it (10).
        let e = ClockEpoch(epochMs: 400, atMs: 1000, offsetMs: 0, mono: MonoReading(run: "r", ms: 0), spanMs: 0)
        XCTAssertEqual(DrainEngine.counterEstimate(e, nowMs: 5000, mono: mono), 610)
        // And a whole session over an epoch whose counter falls below 0: no share, the session as without a board.
        let board = SyncProgressBoard()
        let w = world(board)
        w.setRing { $0.clockEpoch?.epochMs = Int64(w.phone.nowMs()) * 4 }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertNil(board.current?.readFraction)
    }

    func testFraction() {
        XCTAssertNil(SyncProgress.fraction(start: 10, cursor: 20, top: 10))
        XCTAssertEqual(SyncProgress.fraction(start: 10, cursor: 5, top: 20), 0)
        XCTAssertEqual(SyncProgress.fraction(start: 10, cursor: 15, top: 20), 0.5)
        XCTAssertEqual(SyncProgress.fraction(start: 10, cursor: 40, top: 20), 1)
    }
}
