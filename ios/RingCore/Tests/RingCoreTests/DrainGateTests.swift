// The wizard's gate and the exclusive sessions of one ring: amendment 17 G-5 (which keeps the shape the
// Project Agent's rulings S1 and S2 on amendment 15 gave it):
// - `beginSession` decides first; when it refuses (the gate is set, `enterPairing()` waits, or a session
//   of that ring runs) the session is skipped with no transport call (rule 1). A START row's skip
//   disconnects once, so a ring the system connected is not left connected with no session (S1);
// - sessions of one ring are exclusive; `enterPairing()` (and a retry of R16) waits for the running
//   sessions of every ring and sets the gate only then; the observers are told before it returns (rule 2);
// - while `enterPairing()` waits, every row of a background session whose Next is FLUSH or FETCH takes
//   FINAL instead with no action, except a non-empty ACCEPT, which seals first (G-5 rule 7 as amendment 20
//   section 2 states it: no REBASE, no cursor reset, and a yielding FINAL never clears `replaying`);
// - the gate decides before the engine's own lock (Project Agent addendum 3 to ORDER 3).
// The last test runs random interleavings of an app around the engine (WP6d's rules 3 to 6, modelled here)
// and checks: no transport call by a background session while the gate is set, nothing armed while the
// gate is set, the wizard's link never cut by the app, no ring left connected with no session, no wizard
// and no pending connect, and every ring drained again once the owner is done.

import XCTest
@testable import RingCore

/// Strings appended from any task, read back in order.
final class CallList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ item: String) { lock.withLock { items.append(item) } }
    var all: [String] { lock.withLock { items } }
}

/// A transport in front of a SimRing that tells `onCall` which engine called it.
final class TaggedTransport: RingTransport, @unchecked Sendable {
    let base: SimRing
    let tag: String
    let onCall: (String, String) -> Void

    init(_ base: SimRing, tag: String, onCall: @escaping (String, String) -> Void) {
        self.base = base
        self.tag = tag
        self.onCall = onCall
    }

    func connect() async throws {
        onCall(tag, "connect")
        try await base.connect()
    }

    func disconnect() async {
        onCall(tag, "disconnect")
        await base.disconnect()
    }

    func write(_ bytes: [UInt8]) async throws {
        onCall(tag, "write")
        try await base.write(bytes)
    }

    func notifications() -> AsyncStream<[UInt8]> {
        onCall(tag, "notifications")
        return base.notifications()
    }

    var lastAttErrorWasInsufficientSecurity: Bool { base.lastAttErrorWasInsufficientSecurity }
}

extension DrainWorld {
    /// An engine for `serial` on `transport`, sharing this world's state, keys, clock, log and gate.
    func engine(transport: RingTransport) -> DrainEngine {
        DrainEngine(DrainDependencies(
            transport: transport, cipher: XorCipher(), digest: TestSHA256(), clock: sim.clock, zone: zone, ids: ids,
            state: store, keys: keys, sink: sink, notifier: notifier, log: log,
            appInfo: (app: "1.0 (1)", os: "iOS 17.5", model: "iPhone15,2"), gate: gate))
    }

    /// A second ring: its own SimRing, key and state entry.
    func addRing(serial: String) -> SimRing {
        let other = SimRing(clock: sim.clock, key: ringKey)
        try! keys.store(key: ringKey, serial: serial)
        try! store.update { $0.rings[serial] = newRingState(lastEvidenceMs: self.now) }
        return other
    }
}

final class DrainGateTests: XCTestCase {
    // MARK: S1

    func testASkipAfterDidConnectDisconnectsOnceExceptForTheGate() {
        let reasons: [(String, (DrainWorld) -> Void)] = [
            ("state unreadable", { $0.files.seed("/app/state.json", Array("{\"v\":2}".utf8)) }),
            ("no ring entry", { w in try! w.store.update { $0.rings = [:] } }),
            ("no key", { $0.keys.remove(serial: $0.serial) }),   // latched as well (testAMissingKeyLatches)
            ("phone locked", { $0.keys.locked = true }),
            ("sync latch", { w in try! w.store.update { $0.syncLatch = Pause(reason: "x", atMs: 1) } }),
            ("drain pause", { w in try! w.store.update { $0.drainPause = Pause(reason: StateStore.pauseDamaged, atMs: 1) } }),
            ("outbox full", { $0.files.seed("/app/Outbox/x.orb", size: Int(StateStore.outboxLimitBytes)) }),
            ("gate", { $0.enterPairing() }),
        ]
        for (reason, setUp) in reasons {
            let w = DrainWorld()
            w.ring.add(3)
            setUp(w)
            w.ring.didConnect()
            let gate = reason == "gate"
            let expected: SessionOutcome = reason == "no key" ? .latched(reason: "this ring's key is not on this phone")
                : .skipped(gate ? .gateHeld : .other)
            XCTAssertEqual(w.session(linkStaysUp: gate), expected, reason)
            XCTAssertEqual(w.ring.events, gate ? ["didConnect"] : ["didConnect", "disconnect"], reason)
            XCTAssertEqual(w.ring.totalCalls, gate ? 0 : 1, reason)
            XCTAssertFalse(w.gate.sessionRunning(serial: w.serial), reason)
        }
    }

    /// END(error) at START, before any connect (the zone cannot be committed): one disconnect too.
    func testAStartThatCannotCommitTheZoneDisconnectsOnce() {
        let w = DrainWorld()
        w.ring.didConnect()
        w.faulty.refuse = { $0.hasPrefix("/app/state") }
        XCTAssertEqual(w.session(), .error(reason: "state commit failed"))
        XCTAssertEqual(w.ring.events, ["didConnect", "disconnect"])
        XCTAssertEqual(w.ring.totalCalls, 1)
    }

    // MARK: S2

    /// A background session runs; the wizard asks for the gate. No new session starts meanwhile (another
    /// ring's is skipped with no transport call; the app cancels its link, rule 4), the running one ends as
    /// the table says (here no ACCEPT yields: its single fetch is in flight), and the gate is set, and the
    /// observers told, only when it has ended, after its last transport call.
    func testEnterPairingWaitsForTheRunningSessionsAndSetsTheGateAfterThem() {
        let w = DrainWorld()
        w.ring.add(400)
        w.ring.fetchMode = { n, _ in n == 1 ? .slow(ms: 1000) : .normal }   // about 18 s of fetching
        let other = w.addRing(serial: "RING0002")
        let otherEngine = w.engine(transport: other)
        let engine = w.engine, serial = w.serial, gate = w.gate, clock = w.sim.clock
        let told = ResultBox<[String]>()
        told.set([])
        gate.addObserver { active in told.set(told.value! + ["\(active) at \(clock.nowMs())"]) }
        let outcome = ResultBox<SessionOutcome>()
        let ended = ResultBox<UInt64>()
        w.sim.spawn {
            outcome.set(await engine.runSession(serial: serial))
            ended.set(clock.nowMs())
        }
        w.sim.runUntil(ms: w.now + 10_000)
        XCTAssertTrue(gate.sessionRunning(serial: serial))
        let entered = ResultBox<UInt64>()
        w.sim.spawn {
            await gate.enterPairing()
            entered.set(clock.nowMs())
        }
        XCTAssertNil(entered.value)
        XCTAssertFalse(gate.pairingActive, "not set while a session runs")

        // Ring 2 is seen meanwhile: its session does not start and makes no transport call (rule 1).
        other.didConnect()
        let otherOutcome = ResultBox<SessionOutcome>()
        w.sim.spawn { otherOutcome.set(await otherEngine.runSession(serial: "RING0002")) }
        XCTAssertEqual(otherOutcome.value, .skipped(.pairingWaits))
        XCTAssertEqual(other.events, ["didConnect"])
        XCTAssertEqual(w.log.count(containing: "skipped: the wizard is waiting to start"), 1)

        let asked = w.now
        w.sim.runUntil(ms: w.now + 600_000)
        w.noteSealed()
        XCTAssertEqual(outcome.value, .ok, "not interrupted")
        XCTAssertEqual(w.sealedRecordsCount(), 401)
        guard let end = ended.value, let set = entered.value else { return XCTFail("did not end") }
        XCTAssertGreaterThan(end, asked, "the session ran on after the wizard asked")
        XCTAssertEqual(set, end, "the gate is set when the session ends")
        XCTAssertLessThanOrEqual(w.ring.writeTimes.last!, set)
        XCTAssertEqual(w.ring.events.last, "disconnect")
        XCTAssertTrue(gate.pairingActive)
        XCTAssertEqual(told.value!, ["true at \(set)"])
        gate.leavePairing()
        XCTAssertEqual(told.value!, ["true at \(set)", "false at \(w.now)"])
    }

    /// With nothing running the gate is set at once.
    func testEnterPairingWithNothingRunningReturnsAtOnce() {
        let w = DrainWorld()
        let before = w.now
        w.enterPairing()
        XCTAssertEqual(w.now, before)
        XCTAssertTrue(w.gate.pairingActive)
    }

    /// Two engines on one ring's transport (the background's and the wizard's): while one runs a session
    /// of that ring, the other's does not start and makes no transport call, also with `fromPairing`.
    func testASecondSessionOfARingWithOneRunningDoesNotStart() {
        let w = DrainWorld()
        w.ring.add(400)
        w.ring.fetchMode = { n, _ in n == 1 ? .slow(ms: 1000) : .normal }
        let wizard = w.engine(transport: w.ring)
        let engine = w.engine, serial = w.serial
        let first = ResultBox<SessionOutcome>()
        w.sim.spawn { first.set(await engine.runSession(serial: serial)) }
        w.sim.runUntil(ms: w.now + 10_000)
        let calls = w.ring.totalCalls
        for fromPairing in [false, true] {
            let second = ResultBox<SessionOutcome>()
            w.sim.spawn { second.set(await wizard.runSession(serial: serial, fromPairing: fromPairing)) }
            XCTAssertEqual(second.value, .skipped(.alreadyRunning))
        }
        XCTAssertEqual(w.ring.totalCalls, calls, "no call by the sessions that did not start")
        XCTAssertEqual(w.log.count(containing: "skipped: a session of this ring is running"), 2)
        w.sim.runUntil(ms: w.now + 600_000)
        XCTAssertEqual(first.value, .ok)
        XCTAssertFalse(w.gate.sessionRunning(serial: serial))
        XCTAssertEqual(w.session(), .ok, "the ring's next session runs")
    }

    /// One engine has one transport and runs one session at a time, whatever the ring: a call for another
    /// ring while one runs is skipped with no transport call, and the gate does not keep it registered.
    func testAnEngineRunsOneSessionAtATime() {
        let w = DrainWorld()
        w.ring.add(400)
        w.ring.fetchMode = { n, _ in n == 1 ? .slow(ms: 1000) : .normal }
        let other = "RING0002"
        _ = w.addRing(serial: other)
        let engine = w.engine, serial = w.serial
        let first = ResultBox<SessionOutcome>()
        w.sim.spawn { first.set(await engine.runSession(serial: serial)) }
        w.sim.runUntil(ms: w.now + 10_000)
        let calls = w.ring.totalCalls
        for fromPairing in [false, true] {
            let second = ResultBox<SessionOutcome>()
            w.sim.spawn { second.set(await engine.runSession(serial: other, fromPairing: fromPairing)) }
            XCTAssertEqual(second.value, .skipped(.alreadyRunning))
            XCTAssertFalse(w.gate.sessionRunning(serial: other))
        }
        XCTAssertEqual(w.ring.totalCalls, calls, "no call by the sessions that did not start")
        XCTAssertEqual(w.log.count(containing: "skipped: a session is already running"), 2)
        w.sim.runUntil(ms: w.now + 600_000)
        XCTAssertEqual(first.value, .ok)
        let returned: SessionOutcome? = w.sim.run { await engine.runSession(serial: other) }
        XCTAssertNotNil(returned)
        if case .skipped = returned { XCTFail("the engine is not free again") }
    }

    /// T G-5 rule 1 (ORDER 4 ruling 3): each refusal by `beginSession`, and the engine's own one-session-at-a-
    /// time skip, returns `.skipped` with its reason, makes 0 transport calls and changes no state of that
    /// ring. The refused call's engine has its own counting transport, except for the engine's own skip,
    /// whose engine is busy with a session blocked on a slow fetch: no call happens in that instant.
    func testEveryRefusalAndTheEnginesSkipMakeNoTransportCall() {
        let other = "RING0002"
        for refusal in ["gateHeld", "pairingWaits", "alreadyRunning (gate)", "alreadyRunning (engine)"] {
            let w = DrainWorld()
            w.ring.add(400)
            let b = w.addRing(serial: other)
            b.add(400)
            let calls = CallList()
            let tagged = TaggedTransport(w.ring, tag: "refused") { _, c in calls.append(c) }
            var refused = w.engine(transport: tagged)
            var serial = w.serial
            switch refusal {
            case "gateHeld":
                w.enterPairing()
            case "pairingWaits":
                // Ring B's session runs, and an `enterPairing()` call waits for it.
                b.fetchMode = { _, _ in .slow(ms: 1000) }
                let engineB = w.engine(transport: b)
                w.sim.spawn { _ = await engineB.runSession(serial: other) }
                w.sim.runUntil(ms: w.now + 10_000)
                _ = ask(w)
            case "alreadyRunning (gate)":
                // Another engine runs a session of this ring.
                w.ring.fetchMode = { _, _ in .slow(ms: 1000) }
                let first = w.engine(transport: w.ring), mine = w.serial
                w.sim.spawn { _ = await first.runSession(serial: mine) }
                w.sim.runUntil(ms: w.now + 10_000)
            default:
                // The refused engine itself runs a session of this ring; it is asked for ring B.
                w.ring.fetchMode = { _, _ in .slow(ms: 1000) }
                refused = w.engine
                serial = other
                let busy = w.engine, mine = w.serial
                w.sim.spawn { _ = await busy.runSession(serial: mine) }
                w.sim.runUntil(ms: w.now + 10_000)
            }
            let before = w.state.rings[serial], callsBefore = w.ring.totalCalls + b.totalCalls
            let outcome = ResultBox<SessionOutcome>()
            let engine = refused, asked = serial
            w.sim.spawn { outcome.set(await engine.runSession(serial: asked)) }
            let reason: SkipReason = refusal == "gateHeld" ? .gateHeld : refusal == "pairingWaits" ? .pairingWaits : .alreadyRunning
            XCTAssertEqual(outcome.value, .skipped(reason), refusal)
            XCTAssertEqual(calls.all, [], refusal)
            XCTAssertEqual(w.ring.totalCalls + b.totalCalls, callsBefore, refusal)
            XCTAssertEqual(w.state.rings[serial], before, "no state change; " + refusal)
            w.sim.runUntil(ms: w.now + 3_600_000)
        }
    }

    /// G-5 rule 8 (amendment 23 section 2; ORDER 4 ruling 4): a waiting `enterPairing()` whose task is
    /// cancelled withdraws its request in the same locked step, calls no observer and returns `.withdrawn`;
    /// `pairingWaits` and `pairingActive` are false afterwards, and stay so when the session it waited for
    /// ends. That session is not cut (it may have yielded meanwhile); a later call gets `.entered` as before.
    func testACancelledWaitingEnterPairingWithdrawsItsRequest() {
        let w = DrainWorld()
        w.ring.add(400)
        w.ring.fetchMode = { _, _ in .slow(ms: 1000) }
        let gate = w.gate
        let seen = CallList()
        gate.addObserver { seen.append("\($0)") }
        let session = start(w)
        w.sim.runUntil(ms: w.now + 5_000)
        XCTAssertTrue(gate.sessionRunning(serial: w.serial))
        let done = ResultBox<SessionGate.Entry>()
        let task = w.sim.executor.start { done.set(await gate.enterPairing()) }
        w.sim.runUntil(ms: w.now)
        XCTAssertTrue(gate.pairingWaits)
        XCTAssertNil(done.value)
        task.cancel()
        w.sim.runUntil(ms: w.now)
        XCTAssertEqual(done.value, .withdrawn, "returns at the cancel")
        XCTAssertFalse(gate.pairingWaits)
        XCTAssertFalse(gate.pairingActive)
        XCTAssertEqual(seen.all, [], "no observer")
        w.sim.runUntil(ms: w.now + 3_600_000)
        XCTAssertEqual(session.value, .ok)
        XCTAssertFalse(gate.sessionRunning(serial: w.serial))
        XCTAssertFalse(gate.pairingWaits)
        XCTAssertFalse(gate.pairingActive, "not set when the session ends")
        XCTAssertEqual(seen.all, [])
        let later: SessionGate.Entry? = w.sim.run { await gate.enterPairing() }
        XCTAssertEqual(later, .entered)
        XCTAssertTrue(gate.pairingActive)
        XCTAssertEqual(seen.all, ["true"])
        gate.leavePairing()
        XCTAssertEqual(seen.all, ["true", "false"])
    }

    /// G-5 rule 8: a task already cancelled when it calls `enterPairing()` gets `.withdrawn` at once, with a
    /// session running (it would wait) and with none (it never takes the gate, since its caller exits
    /// without `leavePairing()` after `.withdrawn`). No request is left and no observer is called.
    func testACancelledTaskNeverSetsTheGate() {
        for sessionRuns in [true, false] {
            let label = sessionRuns ? "a session runs" : "nothing runs"
            let w = DrainWorld()
            w.ring.add(400)
            w.ring.fetchMode = { _, _ in .slow(ms: 1000) }
            let gate = w.gate
            let seen = CallList()
            gate.addObserver { seen.append("\($0)") }
            if sessionRuns {
                _ = start(w)
                w.sim.runUntil(ms: w.now + 5_000)
            }
            XCTAssertEqual(gate.sessionRunning(serial: w.serial), sessionRuns, label)
            let done = ResultBox<SessionGate.Entry>()
            let task = w.sim.executor.start {
                withUnsafeCurrentTask { $0?.cancel() }
                done.set(await gate.enterPairing())
            }
            w.sim.runUntil(ms: w.now)
            XCTAssertTrue(task.isCancelled, label)
            XCTAssertEqual(done.value, .withdrawn, label)
            XCTAssertFalse(gate.pairingWaits, label)
            XCTAssertFalse(gate.pairingActive, label)
            w.sim.runUntil(ms: w.now + 3_600_000)
            XCTAssertFalse(gate.pairingActive, label)
            XCTAssertEqual(seen.all, [], label)
        }
    }

    /// G-5 rule 8 (amendment 23 section 2): once a call has set the gate it returns `.entered`, also when
    /// its task is cancelled afterwards. The cancel is delivered by the observer, which runs on the waiting
    /// task after the grant and before the call returns: after a wait for a session, and with none running.
    /// The gate stays set until `leavePairing()`, which the caller owes after `.entered`.
    func testACancelAfterTheGrantGivesEntered() {
        for sessionRuns in [true, false] {
            let label = sessionRuns ? "after a wait" : "at once"
            let w = DrainWorld()
            w.ring.add(400)
            w.ring.fetchMode = { _, _ in .slow(ms: 1000) }
            let gate = w.gate
            let seen = CallList()
            let handle = ResultBox<Task<Void, Never>>()
            gate.addObserver { active in
                seen.append("\(active)")
                if active { handle.value?.cancel() }
            }
            if sessionRuns {
                _ = start(w)
                w.sim.runUntil(ms: w.now + 5_000)
            }
            let done = ResultBox<SessionGate.Entry>(), cancelled = ResultBox<Bool>()
            handle.set(w.sim.executor.start {
                done.set(await gate.enterPairing())
                cancelled.set(Task.isCancelled)
            })
            w.sim.runUntil(ms: w.now + 3_600_000)
            XCTAssertEqual(done.value, .entered, label)
            XCTAssertEqual(cancelled.value, true, "the cancel came after the grant; " + label)
            XCTAssertTrue(gate.pairingActive, label)
            XCTAssertFalse(gate.pairingWaits, label)
            XCTAssertEqual(seen.all, ["true"], label)
            gate.leavePairing()
            XCTAssertFalse(gate.pairingActive, label)
            XCTAssertEqual(seen.all, ["true", "false"], label)
        }
    }

    /// A retry of R16 calls `enterPairing()` again after `leavePairing()`: it waits for a background
    /// session that started in between, then the wizard's session runs.
    func testARetryOfR16WaitsForABackgroundSession() {
        let w = DrainWorld()
        w.ring.add(400)
        w.enterPairing()
        w.ring.authMode = .silence
        XCTAssertEqual(w.session(fromPairing: true), .error(reason: "no authentication result"))
        w.gate.leavePairing()
        w.ring.authMode = .ok
        w.ring.fetchMode = { _, _ in .slow(ms: 1000) }
        let engine = w.engine, serial = w.serial, gate = w.gate, clock = w.sim.clock
        let background = ResultBox<UInt64>()
        w.sim.spawn {
            _ = await engine.runSession(serial: serial)
            background.set(clock.nowMs())
        }
        w.sim.runUntil(ms: w.now + 5_000)
        let retry = ResultBox<(UInt64, SessionOutcome)>()
        w.sim.spawn {
            await gate.enterPairing()
            let start = clock.nowMs()
            retry.set((start, await engine.runSession(serial: serial, fromPairing: true)))
            gate.leavePairing()
        }
        w.sim.runUntil(ms: w.now + 1_200_000)
        guard let end = background.value, let (start, outcome) = retry.value else { return XCTFail("did not end") }
        XCTAssertGreaterThanOrEqual(start, end, "the retry's session started after the background one ended")
        XCTAssertEqual(outcome, .ok)
        XCTAssertFalse(w.gate.pairingActive)
    }

    // MARK: The yield (G-5 rule 7, amendment 20 section 2, and its six WP5b tests)

    /// Runs the sim a millisecond at a time until `condition` holds (at most `limitMs`).
    private func step(_ w: DrainWorld, limitMs: Int = 600_000, until condition: () -> Bool,
                      file: StaticString = #filePath, line: UInt = #line) {
        var ms = 0
        while !condition(), ms < limitMs {
            w.sim.runUntil(ms: w.now + 1)
            ms += 1
        }
        XCTAssertTrue(condition(), "the awaited step never came", file: file, line: line)
    }

    /// The wizard calls `enterPairing()` now; the box gets the time it returns.
    private func ask(_ w: DrainWorld) -> ResultBox<UInt64> {
        let gate = w.gate, clock = w.sim.clock
        let entered = ResultBox<UInt64>()
        w.sim.spawn {
            await gate.enterPairing()
            entered.set(clock.nowMs())
        }
        XCTAssertTrue(gate.pairingWaits)
        return entered
    }

    /// Starts a background session; the box gets its outcome, and `end` how it ended.
    private func start(_ w: DrainWorld, end: ResultBox<SessionEnd>? = nil) -> ResultBox<SessionOutcome> {
        let engine = w.engine, serial = w.serial
        let outcome = ResultBox<SessionOutcome>()
        w.sim.spawn {
            let ended = await engine.runSessionEnded(serial: serial)
            end?.set(ended.end)
            outcome.set(ended.outcome)
        }
        return outcome
    }

    /// Amendment 20 section 2 test 1, and FLUSH_WAIT's row to FETCH. 400 records, 8 a fetch, slow fetches; the
    /// wizard asks about 5 s in, once inside a fetch (COLLECT) and once inside a FLUSH. Asked in a fetch:
    /// that fetch completes, its records are sealed, and no FLUSH or fetch is written after the ask. Asked in
    /// a FLUSH: no fetch is written after the ask. FINAL carries no anchor; the gate is set at the end.
    func testASessionYieldsWhilePairingWaits() {
        for askInFlush in [false, true] {
            let w = DrainWorld()
            w.ring.add(400)
            w.ring.perFetch = 8
            w.ring.logsClock = { _ in false }
            w.ring.fetchMode = { _, _ in .slow(ms: 200) }
            let engine = w.engine, serial = w.serial, gate = w.gate, clock = w.sim.clock
            let outcome = ResultBox<SessionOutcome>()
            let ended = ResultBox<UInt64>(), end = ResultBox<SessionEnd>()
            w.sim.spawn {
                let result = await engine.runSessionEnded(serial: serial)
                end.set(result.end)
                outcome.set(result.outcome)
                ended.set(clock.nowMs())
            }
            // Each fetch has its own FLUSH first: one more FLUSH than fetches means a FLUSH is in flight.
            let flush = "write " + hexString([0x28, 0x01, 0x00])
            func flushes() -> Int { w.ring.events.filter { $0 == flush }.count }
            w.sim.runUntil(ms: w.now + 5_000)
            var steps = 0
            while (flushes() > w.ring.fetchStarts.count) != askInFlush, steps < 5_000 {
                w.sim.runUntil(ms: w.now + 1)
                steps += 1
            }
            let fetchesAtAsk = w.ring.fetchStarts.count, flushesAtAsk = flushes()
            XCTAssertGreaterThan(fetchesAtAsk, 1)
            XCTAssertEqual(flushesAtAsk, fetchesAtAsk + (askInFlush ? 1 : 0))
            XCTAssertNil(outcome.value)
            XCTAssertFalse(gate.pairingWaits)
            let entered = ResultBox<UInt64>()
            w.sim.spawn {
                await gate.enterPairing()
                entered.set(clock.nowMs())
            }
            XCTAssertTrue(gate.pairingWaits)
            w.sim.runUntil(ms: w.now + 3_600_000)
            let label = askInFlush ? "asked in a FLUSH" : "asked in a fetch"
            let fetches = w.ring.fetchStarts.count
            XCTAssertEqual(outcome.value, .ok, label)
            XCTAssertEqual(end.value, .yield, label)
            XCTAssertEqual(fetches, fetchesAtAsk, "no fetch is written after the ask; " + label)
            XCTAssertEqual(flushes(), flushesAtAsk, "no FLUSH starts after the ask; " + label)
            XCTAssertEqual(w.log.count(containing: "yield: the wizard is waiting"), 1, label)
            w.noteSealed()
            XCTAssertEqual(w.sealedRecords().count, 8 + 7 * (fetches - 1), "every fetch accepted whole; " + label)
            XCTAssertEqual(w.sealedRecords().last?.ringMs, w.ring.selected(from: w.ring.fetchStarts.last!).last?.ringMs,
                           "the last fetch's records are sealed; " + label)
            let final = w.batches().last!
            XCTAssertTrue(final.isFinal, label)
            XCTAssertNil(final.anchor, "as at 200 passes; " + label)
            XCTAssertEqual(entered.value, ended.value, "the gate is set when the session ends; " + label)
            XCTAssertFalse(gate.pairingWaits, label)
            XCTAssertEqual(w.ringState.cursorMs, w.sealedRecords().last!.ringMs, "the next session goes on; " + label)
        }
    }

    /// The drain-table fields a skipped row could change.
    private struct TableState: Equatable {
        let cursorMs: UInt64, marker: Marker?, fetchBackMs: UInt64, ffAtTop: Bool, clockRecordKnown: Bool
        let ownClockMissed: Bool, replaying: Bool, unreachableSuspected: Bool, lastEvidenceMs: UInt64, damagedStreak: Int
        init(_ r: RingState) {
            cursorMs = r.cursorMs; marker = r.marker; fetchBackMs = r.fetchBackMs; ffAtTop = r.ffAtTop
            clockRecordKnown = r.clockRecordKnown; ownClockMissed = r.ownClockMissed; replaying = r.replaying
            unreachableSuspected = r.unreachableSuspected; lastEvidenceMs = r.lastEvidenceMs; damagedStreak = r.damagedStreak
        }
    }

    /// Amendment 20 section 2 test 2: `pairingWaits` set before FLUSH: during AUTH, and during PREP with the
    /// battery answering or silent (both of PREP's rows lead to FLUSH). No `28 01 00` and no fetch is
    /// written at all. Asked during AUTH, PREP's row is not performed either: no clock and no battery
    /// command. The session ends ok with a FINAL batch without an anchor and the table state unchanged.
    func testAYieldBeforeFlushWritesNoFetch() {
        let flush = "write " + hexString([0x28, 0x01, 0x00])
        let auth = "write " + hexString([0x2f, 0x11, 0x2d])
        let battery = "write " + hexString([0x0c, 0x00])
        for phase in ["AUTH", "PREP", "PREP, battery silent"] {
            let label = "asked during " + phase
            let duringAuth = phase == "AUTH"
            let w = DrainWorld()
            w.ring.add(50)
            if phase == "PREP, battery silent" { w.ring.batteryMode = .silence }
            let before = TableState(w.ringState)
            let end = ResultBox<SessionEnd>()
            let outcome = start(w, end: end)
            step(w) { w.ring.events.contains(duringAuth ? auth : battery) }   // its reply comes 20 ms later
            XCTAssertEqual(w.ring.clockCommands, duringAuth ? 0 : 1, label)
            let entered = ask(w)
            w.sim.runUntil(ms: w.now + 3_600_000)
            XCTAssertEqual(outcome.value, .ok, label)
            XCTAssertEqual(end.value, .yield, label)
            XCTAssertFalse(w.ring.events.contains(flush), "no FLUSH; " + label)
            XCTAssertEqual(w.ring.fetchStarts, [], "no fetch; " + label)
            XCTAssertEqual(w.ring.clockCommands, duringAuth ? 0 : 1, label)
            XCTAssertEqual(w.ring.events.contains(battery), !duringAuth, label)
            XCTAssertEqual(w.ring.events.last, "disconnect", label)
            XCTAssertEqual(w.log.count(containing: "yield: the wizard is waiting"), 1, label)
            w.noteSealed()
            XCTAssertEqual(w.batches().count, 1, label)
            XCTAssertTrue(w.batches()[0].isFinal, label)
            XCTAssertNil(w.batches()[0].anchor, label)
            XCTAssertEqual(w.sealedRecords().count, 0, label)
            XCTAssertEqual(TableState(w.ringState), before, label)
            XCTAssertNotNil(entered.value, "the gate is set when the session ends; " + label)
        }
    }

    /// Amendment 20 section 2 test 6 (the cursor reset), and EVAL's other two rows that lead to FETCH: once
    /// `pairingWaits` is true they take FINAL and their action is not performed: the `fetch_back_ms` step
    /// (the marker is missing from the fetch), the REBASE "marker lost" (after both steps) and the cursor
    /// reset (ff without a marker). The wizard asks while the fetch whose EVAL takes that row is in flight:
    /// no fetch is written after it, and the ring's table state (`cursor_ms` and `replaying` among it) is as
    /// before the session.
    func testEvalRowsToFetchYieldWithNoStateChange() {
        let lost = Marker(tag: 0x42, ringMs: 4500, bodySha256: String(repeating: "0", count: 64))
        let cases: [(row: String, marker: Marker?, mode: SimRing.FetchMode, fetches: [UInt64], skipped: String)] = [
            ("the fetch_back_ms step", lost, .normal, [4500], "drain: rebase"),
            ("REBASE marker lost", lost, .normal, [4500, 4400, 3500], "drain: rebase"),
            ("the cursor reset", nil, .ff, [4500], "drain: cursor reset"),
        ]
        for c in cases {
            let w = DrainWorld()
            w.ring.add(5)
            w.setRing { $0.cursorMs = 4500; $0.marker = c.marker }
            let mode = c.mode
            w.ring.fetchMode = { _, _ in mode }
            let before = TableState(w.ringState)
            let end = ResultBox<SessionEnd>()
            let outcome = start(w, end: end)
            step(w) { w.ring.fetchStarts.count == c.fetches.count }
            let entered = ask(w)
            w.sim.runUntil(ms: w.now + 3_600_000)
            XCTAssertEqual(outcome.value, .ok, c.row)
            XCTAssertEqual(end.value, .yield, c.row)
            XCTAssertEqual(w.ring.fetchStarts, c.fetches, "no fetch after the ask; " + c.row)
            XCTAssertEqual(w.log.count(containing: c.skipped), 0, "the row's action is not performed; " + c.row)
            XCTAssertEqual(w.log.count(containing: "yield: the wizard is waiting"), 1, c.row)
            XCTAssertEqual(TableState(w.ringState), before, c.row)
            w.noteSealed()
            XCTAssertEqual(w.batches().count, 1, c.row)
            XCTAssertTrue(w.batches()[0].isFinal, c.row)
            XCTAssertNil(w.batches()[0].anchor, c.row)
            XCTAssertNotNil(entered.value, c.row)
        }
    }

    /// Amendment 20 section 2 tests 3 and 4: an empty ACCEPT with `pairingWaits` set and a REBASE row's
    /// conditions true takes FINAL, and the skipped row changes nothing: `cursor_ms`, the marker,
    /// `own_clock_missed`, `unreachable_suspected`, `last_evidence_ms` and `replaying` are as before. Both
    /// REBASE rows of FRESH; the first also with `replaying` set from an earlier session (test 4), which the
    /// yielding FINAL must not clear although the fetch reached the top (review of amendment 17, C-1).
    func testAnEmptyAcceptWithARebaseRowDueYieldsWithNoStateChange() {
        for (row, replaying) in [("own clock record missing", false), ("own clock record missing", true),
                                 ("nothing for 6 hours", false)] {
            let label = "\(row), replaying \(replaying)"
            let w: DrainWorld
            if row == "nothing for 6 hours" {
                w = DrainWorld(lastEvidenceMs: DrainWorld.start - 6 * 3_600_000)
                w.ring.logsClock = { _ in false }
                w.ring.add(3)
                w.setRing { $0.cursorMs = 3000; $0.marker = w.marker(of: w.ring.store[2]) }
            } else {
                w = DrainWorld()
                w.ring.add(3)
                w.session()
                XCTAssertTrue(w.ringState.clockRecordKnown, label)
                w.sim.clock.pass(3_600_000)
                w.ring.logsClock = { _ in false }
            }
            w.setRing { $0.replaying = replaying }
            w.noteSealed()
            let before = TableState(w.ringState), fetchesBefore = w.ring.fetchStarts.count, sealedBefore = w.batches().count
            let end = ResultBox<SessionEnd>()
            let outcome = start(w, end: end)
            step(w) { w.ring.fetchStarts.count == fetchesBefore + 1 }
            let entered = ask(w)
            w.sim.runUntil(ms: w.now + 3_600_000)
            XCTAssertEqual(outcome.value, .ok, label)
            XCTAssertEqual(end.value, .yield, label)
            XCTAssertEqual(w.ring.fetchStarts.count, fetchesBefore + 1, "no fetch after the ask; " + label)
            XCTAssertEqual(w.log.count(containing: "drain: rebase"), 0, "no REBASE; " + label)
            XCTAssertEqual(w.log.count(containing: "yield: the wizard is waiting"), 1, label)
            XCTAssertEqual(TableState(w.ringState), before, label)
            XCTAssertEqual(w.ringState.replaying, replaying, label)
            w.noteSealed()
            let batches = w.batches(since: sealedBefore)
            XCTAssertEqual(batches.count, 1, "FINAL only; " + label)
            XCTAssertTrue(batches[0].isFinal, label)
            XCTAssertNil(batches[0].anchor, label)
            XCTAssertNotNil(entered.value, label)
        }
    }

    /// Amendment 20 section 2 test 5: `replaying` set, `pairingWaits` set during COLLECT, an empty ACCEPT at
    /// the top, and FRESH's row "anything else" (no REBASE row's conditions hold) → FINAL. That FINAL is not
    /// a yielding one, so it clears `replaying` as a3:339 says, and no fetch follows.
    func testANonYieldingFinalClearsReplayingWhilePairingWaits() {
        let w = DrainWorld()
        w.ring.logsClock = { _ in false }
        w.ring.add(3)
        w.setRing { $0.cursorMs = 3000; $0.marker = w.marker(of: w.ring.store[2]); $0.replaying = true }
        XCTAssertFalse(w.ringState.clockRecordKnown, "FRESH's clock rows do not apply")
        let outcome = start(w)
        step(w) { w.ring.fetchStarts.count == 1 }
        let entered = ask(w)
        w.sim.runUntil(ms: w.now + 3_600_000)
        XCTAssertEqual(outcome.value, .ok)
        XCTAssertEqual(w.ring.fetchStarts, [3000], "no fetch after the ask")
        XCTAssertEqual(w.log.count(containing: "yield"), 0, "no row yielded")
        XCTAssertEqual(w.log.count(containing: "drain: rebase"), 0)
        XCTAssertFalse(w.ringState.replaying, "a FINAL that is not a yield clears replaying")
        w.noteSealed()
        XCTAssertEqual(w.batches().count, 1)
        XCTAssertTrue(w.batches()[0].isFinal)
        XCTAssertNotNil(entered.value)
    }

    /// The review of amendment 17, C-1, as the Project Agent put it: an empty fetch, FRESH's REBASE sets
    /// `replaying`, then an `enterPairing()` call waits; the session ends, and `replaying` is still set. The
    /// REBASE ran before the ask, so the re-read it started (the fetch from 0 in flight at the ask) is
    /// sealed and no fetch follows. The next session carries the re-read on and only then clears `replaying`.
    func testAYieldAfterARebaseLeavesReplayingSet() {
        let w = DrainWorld()
        w.ring.add(3)
        w.session()
        w.sim.clock.pass(3_600_000)
        w.ring.logsClock = { _ in false }
        XCTAssertFalse(w.ringState.replaying)
        let fetchesBefore = w.ring.fetchStarts.count, sealedBefore = w.batches().count
        let end = ResultBox<SessionEnd>()
        let outcome = start(w, end: end)
        step(w) { w.ring.fetchStarts.count == fetchesBefore + 2 }
        XCTAssertEqual(w.ring.fetchStarts.last, 0, "the REBASE's re-read")
        XCTAssertEqual(w.log.count(containing: "drain: rebase: own clock record missing"), 1)
        XCTAssertTrue(w.ringState.replaying, "set by the REBASE")
        _ = ask(w)
        w.sim.runUntil(ms: w.now + 3_600_000)
        XCTAssertEqual(outcome.value, .ok)
        XCTAssertEqual(end.value, .yield)
        XCTAssertEqual(w.ring.fetchStarts.count, fetchesBefore + 2, "no fetch after the ask")
        XCTAssertEqual(w.log.count(containing: "yield: the wizard is waiting"), 1)
        XCTAssertTrue(w.ringState.replaying, "a yielding FINAL never clears replaying")
        w.noteSealed()
        XCTAssertEqual(w.sealedRecords(since: sealedBefore).count, 4, "the re-read is sealed")
        XCTAssertTrue(w.batches().last!.isFinal)
        XCTAssertNil(w.batches().last!.anchor)
        w.gate.leavePairing()
        let sealedAfter = w.batches().count
        XCTAssertEqual(w.session(), .ok)
        XCTAssertFalse(w.ringState.replaying, "the re-read reached the top in the next session")
        XCTAssertNil(w.batches(since: sealedAfter).last!.anchor, "a replay carries no anchor")
    }

    /// Project Agent addendum 3 to ORDER 3: the gate decides before this engine's own lock is taken, so a
    /// background call cannot make the wizard's R16 call skip. The background call is paused between the
    /// two (the gate has refused it; it has not reached the engine's lock) when the wizard's `fromPairing`
    /// call arrives: the wizard's session runs, and the background call ends skipped.
    func testABackgroundCallBetweenTheGateAndTheEngineLockDoesNotSkipTheWizard() {
        let w = DrainWorld()
        w.ring.add(5)
        w.enterPairing()
        let engine = w.engine, serial = w.serial, clock = w.sim.clock
        let paused = ResultBox<Bool>()
        engine.afterGateDecision = {
            guard paused.value == nil else { return }
            paused.set(true)
            await clock.sleep(ms: 10_000)
        }
        let background = start(w)
        XCTAssertEqual(paused.value, true, "the background call is paused between the two locks")
        XCTAssertNil(background.value)
        let wizard = ResultBox<SessionOutcome>()
        w.sim.spawn { wizard.set(await engine.runSession(serial: serial, fromPairing: true)) }
        w.sim.runUntil(ms: w.now + 3_600_000)
        XCTAssertEqual(wizard.value, .ok, "the wizard's session runs")
        XCTAssertEqual(background.value, .skipped(.gateHeld))
        w.noteSealed()
        XCTAssertEqual(w.sealedRecords().count, 6, "five records and the session's clock record")
        XCTAssertTrue(w.gate.pairingActive)
    }

    /// The wizard's own session never yields, also while another `enterPairing()` waits for it.
    func testTheWizardsOwnSessionDoesNotYield() {
        let w = DrainWorld()
        w.ring.add(200)
        w.ring.perFetch = 8
        w.ring.fetchMode = { _, _ in .slow(ms: 200) }
        w.enterPairing()
        let engine = w.engine, serial = w.serial, gate = w.gate
        let outcome = ResultBox<SessionOutcome>()
        w.sim.spawn { outcome.set(await engine.runSession(serial: serial, fromPairing: true)) }
        w.sim.runUntil(ms: w.now + 5_000)
        gate.leavePairing()
        let entered = ResultBox<Bool>()
        w.sim.spawn {
            await gate.enterPairing()
            entered.set(true)
        }
        XCTAssertTrue(gate.pairingWaits)
        w.sim.runUntil(ms: w.now + 3_600_000)
        XCTAssertEqual(outcome.value, .ok)
        XCTAssertEqual(w.log.count(containing: "yield"), 0)
        w.noteSealed()
        XCTAssertEqual(w.sealedRecords().count, 201, "drained to the top")
        XCTAssertEqual(entered.value, true)
    }

    /// Audit mutation-2: amendment 20 rule 7 at the two FETCH rows WP-D added. The wizard asks while the fetch
    /// whose EVAL takes the row is in flight: a far-future record's repeat fetch and the confirmation's fetch made
    /// again are not written, and the session ends at FINAL with no anchor.
    func testTheRepeatAndTheConfirmationRowsYield() {
        let day: UInt64 = 86_400_000
        for row in ["repeat", "confirmation"] {
            let w = DrainWorld()
            let ring = w.ring
            ring.logsClock = { _ in false }
            ring.add(5, step: 1_200_000)
            if row == "repeat" {
                // The first fetch ends with a record more than 180 days above the others.
                ring.fetchMode = { _, start in
                    var recs = ring.selected(from: start)
                    recs.append(SimRing.Stored(ringMs: recs.last!.ringMs + 200 * day, tag: 0x60, uid: 0x7fff_0000,
                                               body: [0xbb] + littleEndianBytes(0x7fff_0000, count: 4)))
                    let n = UInt8(recs.count)
                    return .notifications(SimRing.chunks(recs, size: 240) + [[0x2f, 0x0a, 0x42, n, 0, 100, 0, 0, 0, 0, 0x00, 0x00]])
                }
            } else {
                ring.fetchMode = { n, _ in n == 1 ? .normal : .ff }   // ff at every back-off after the accepted fetch
            }
            let fetchesAtAsk = row == "repeat" ? 1 : 4
            let end = ResultBox<SessionEnd>()
            let outcome = start(w, end: end)
            step(w) { ring.fetchStarts.count == fetchesAtAsk }
            let entered = ask(w)
            w.sim.runUntil(ms: w.now + 3_600_000)
            XCTAssertEqual(outcome.value, .ok, row)
            XCTAssertEqual(end.value, .yield, row)
            XCTAssertEqual(ring.fetchStarts.count, fetchesAtAsk, "no fetch after the ask; " + row)
            XCTAssertEqual(w.log.count(containing: "fetching again"), 0, row)
            XCTAssertEqual(w.log.count(containing: "fetching the marker's record again"), 0, row)
            XCTAssertEqual(w.log.count(containing: "yield: the wizard is waiting"), 1, row)
            XCTAssertEqual(w.log.count(containing: "session ended: ok (the wizard waits)"), 1, row)
            w.noteSealed()
            XCTAssertTrue(w.batches().last!.isFinal, row)
            XCTAssertNil(w.batches().last!.anchor, row)
            XCTAssertEqual(w.sealedRecords().count, row == "repeat" ? 0 : 5, "the accepted fetch is sealed first; " + row)
            XCTAssertFalse(w.ringState.ffAtTop, row)
            XCTAssertNotNil(entered.value, row)
        }
    }

    /// T G-5 rule 6: `PairingFlow.run` sets `pairingSerial` when it takes the connection and
    /// clears it at the hand-over; `enterPairing()` leaves it alone and `leavePairing()` clears it.
    func testPairingSerialIsTheWizardsToSet() {
        let w = DrainWorld()
        let gate = w.gate
        XCTAssertNil(gate.pairingSerial)
        w.enterPairing()
        XCTAssertNil(gate.pairingSerial, "enterPairing does not set it")
        gate.setPairingSerial(w.serial)   // R5: the wizard takes the connection
        XCTAssertEqual(gate.pairingSerial, w.serial)
        gate.setPairingSerial(nil)        // the hand-over before R16
        XCTAssertNil(gate.pairingSerial)
        XCTAssertTrue(gate.pairingActive, "the gate is not touched")
        gate.setPairingSerial(w.serial)
        gate.leavePairing()
        XCTAssertNil(gate.pairingSerial, "leavePairing clears it")
        XCTAssertFalse(gate.pairingActive)
    }

    func testObserversSeeEveryChangeOnce() {
        let w = DrainWorld()
        let seen = ResultBox<[Bool]>()
        seen.set([])
        let token = w.gate.addObserver { seen.set(seen.value! + [$0]) }
        w.gate.leavePairing()
        w.enterPairing()
        w.gate.leavePairing()
        w.gate.leavePairing()
        // A second `enterPairing()` while the gate is set now waits (GateSecondEnterTests), so it is not here.
        XCTAssertEqual(seen.value!, [true, false])
        w.gate.removeObserver(token)
        w.enterPairing()
        XCTAssertEqual(seen.value!, [true, false])
    }

    // MARK: Amendment 17 G-5, the WP5b tests of section 4

    /// With the gate set, `beginSession` refuses every serial without `fromPairing` and starts it with it;
    /// while `enterPairing()` waits, the same with `.pairingWaits`.
    func testBeginSessionWithTheGateSetOrRequested() {
        let w = DrainWorld()
        let gate = w.gate, serials = ["RING0001", "RING0002", "RING0003"]
        w.enterPairing()
        for serial in serials {
            XCTAssertEqual(gate.beginSession(serial: serial, fromPairing: false), .gateHeld, serial)
            XCTAssertFalse(gate.sessionRunning(serial: serial), serial)
            XCTAssertEqual(gate.beginSession(serial: serial, fromPairing: true), .started, serial)
            XCTAssertTrue(gate.sessionRunning(serial: serial), serial)
        }
        gate.leavePairing()
        // Sessions run (the wizard's three): a new enterPairing waits, and requests.
        let entered = ResultBox<Bool>()
        w.sim.spawn {
            await gate.enterPairing()
            entered.set(true)
        }
        XCTAssertNil(entered.value)
        XCTAssertTrue(gate.pairingWaits)
        XCTAssertEqual(gate.beginSession(serial: "RING0004", fromPairing: false), .pairingWaits)
        XCTAssertEqual(gate.beginSession(serial: "RING0004", fromPairing: true), .started)
        for serial in serials + ["RING0004"] { gate.endSession(serial: serial) }
        w.sim.runUntil(ms: w.now + 1)
        XCTAssertEqual(entered.value, true)
        XCTAssertTrue(gate.pairingActive)
        XCTAssertFalse(gate.pairingWaits)
    }

    /// The built order, which amendment 20 section 3 accepts: `beginSession` tests the ring's running
    /// session, then the gate, then a waiting `enterPairing()`; a `fromPairing` call only the first. Every
    /// refusal gives its own reason (amendment 18 G-5 (d)).
    func testBeginSessionDecidesInTheBuiltOrder() {
        let w = DrainWorld()
        let gate = w.gate, a = "RING0001", b = "RING0002"
        XCTAssertEqual(gate.beginSession(serial: a, fromPairing: false), .started)
        XCTAssertEqual(gate.beginSession(serial: a, fromPairing: false), .alreadyRunning, "running only")
        XCTAssertEqual(gate.beginSession(serial: a, fromPairing: true), .alreadyRunning, "fromPairing, running")
        let entered = ResultBox<Bool>()
        w.sim.spawn {
            await gate.enterPairing()
            entered.set(true)
        }
        XCTAssertTrue(gate.pairingWaits)
        XCTAssertEqual(gate.beginSession(serial: a, fromPairing: false), .alreadyRunning, "waiting and running")
        XCTAssertEqual(gate.beginSession(serial: b, fromPairing: false), .pairingWaits, "waiting")
        gate.endSession(serial: a)
        w.sim.runUntil(ms: w.now + 1)
        XCTAssertEqual(entered.value, true)
        XCTAssertEqual(gate.beginSession(serial: a, fromPairing: true), .started)
        XCTAssertEqual(gate.beginSession(serial: a, fromPairing: false), .alreadyRunning, "gate set and running")
        XCTAssertEqual(gate.beginSession(serial: b, fromPairing: false), .gateHeld, "gate set")
        XCTAssertEqual(gate.beginSession(serial: a, fromPairing: true), .alreadyRunning, "fromPairing, running")
        // A second `enterPairing()` waits for that session and for the gate while the gate is set: the gate is
        // tested first.
        let second = ResultBox<Bool>()
        w.sim.spawn {
            await gate.enterPairing()
            second.set(true)
        }
        XCTAssertTrue(gate.pairingActive)
        XCTAssertTrue(gate.pairingWaits)
        XCTAssertEqual(gate.beginSession(serial: b, fromPairing: false), .gateHeld, "gate set and waiting")
        XCTAssertEqual(gate.beginSession(serial: a, fromPairing: false), .alreadyRunning, "gate set, waiting, running")
        gate.endSession(serial: a)
        w.sim.runUntil(ms: w.now + 1)
        XCTAssertNil(second.value, "the first call still holds the gate (the WP5b review minor)")
        gate.leavePairing()
        w.sim.runUntil(ms: w.now + 1)
        XCTAssertEqual(second.value, true)
        gate.leavePairing()
        XCTAssertFalse(gate.sessionRunning(serial: a))
        XCTAssertFalse(gate.sessionRunning(serial: b))
    }

    /// `enterPairing()` for ring A does not return while a session of ring B runs.
    func testEnterPairingWaitsForAnotherRingsSession() {
        let w = DrainWorld()
        let other = w.addRing(serial: "RING0002")
        other.add(400)
        other.fetchMode = { n, _ in n == 1 ? .slow(ms: 1000) : .normal }   // about 18 s of fetching
        let engine = w.engine(transport: other), gate = w.gate, clock = w.sim.clock
        let ended = ResultBox<UInt64>(), entered = ResultBox<UInt64>()
        w.sim.spawn {
            _ = await engine.runSession(serial: "RING0002")
            ended.set(clock.nowMs())
        }
        w.sim.runUntil(ms: w.now + 5_000)
        XCTAssertTrue(gate.sessionRunning(serial: "RING0002"))
        w.sim.spawn {
            await gate.enterPairing()
            entered.set(clock.nowMs())
        }
        w.sim.runUntil(ms: w.now + 1_000)
        XCTAssertNil(entered.value, "returned while ring B's session runs")
        XCTAssertFalse(gate.pairingActive)
        w.sim.runUntil(ms: w.now + 600_000)
        XCTAssertNotNil(ended.value)
        XCTAssertEqual(entered.value, ended.value)
        XCTAssertEqual(w.ring.totalCalls, 0, "ring A untouched")
    }

    // MARK: The review's amendment 17 checks (the WP5b reviewer's ReviewerA17Tests, kept)

    /// With the gate set and the wizard's link up, a background call skipped for any reason makes no
    /// transport call: the gate decides before any START row.
    func testTheGateDecidesBeforeEveryStartRow() {
        let reasons: [(String, (DrainWorld) -> Void)] = [
            ("none", { _ in }),
            ("state unreadable", { $0.files.seed("/app/state.json", Array("{\"v\":2}".utf8)) }),
            ("no ring entry", { w in try! w.store.update { $0.rings = [:] } }),
            ("no key", { $0.keys.remove(serial: $0.serial) }),
            ("phone locked", { $0.keys.locked = true }),
            ("sync latch", { w in try! w.store.update { $0.syncLatch = Pause(reason: "x", atMs: 1) } }),
            ("drain pause", { w in try! w.store.update { $0.drainPause = Pause(reason: StateStore.pauseDamaged, atMs: 1) } }),
            ("outbox full", { $0.files.seed("/app/Outbox/x.orb", size: Int(StateStore.outboxLimitBytes)) }),
        ]
        for (reason, setUp) in reasons {
            let w = DrainWorld()
            w.ring.add(3)
            w.enterPairing()
            setUp(w)
            w.ring.didConnect()   // the wizard's link
            XCTAssertEqual(w.session(linkStaysUp: true), .skipped(.gateHeld), reason)
            XCTAssertEqual(w.ring.events, ["didConnect"], reason)
            XCTAssertEqual(w.ring.totalCalls, 0, reason)
        }
    }

    /// With the gate set, a background call and the wizard's R16 call in the same instant, both orders: the
    /// wizard's session runs; the background one is skipped with no transport call.
    func testABackgroundCallNeverMakesTheWizardsSessionSkip() {
        for order in 0 ..< 2 {
            let w = DrainWorld()
            w.ring.add(50)
            w.enterPairing()
            let bgCalls = CallList()
            let bg = w.engine(transport: TaggedTransport(w.ring, tag: "bg") { _, c in bgCalls.append(c) })
            let wizard = w.engine(transport: w.ring)
            let serial = w.serial
            let ob = ResultBox<SessionOutcome>(), ow = ResultBox<SessionOutcome>()
            w.sim.spawn {
                await withTaskGroup(of: Void.self) { g in
                    if order == 0 {
                        g.addTask { ob.set(await bg.runSession(serial: serial)) }
                        g.addTask { ow.set(await wizard.runSession(serial: serial, fromPairing: true)) }
                    } else {
                        g.addTask { ow.set(await wizard.runSession(serial: serial, fromPairing: true)) }
                        g.addTask { ob.set(await bg.runSession(serial: serial)) }
                    }
                }
            }
            w.sim.runUntil(ms: w.now + 600_000)
            XCTAssertEqual(ow.value, .ok, "order \(order)")
            // Background first: the gate refuses it. The wizard's session first: it runs, and that is tested
            // before the gate (amendment 20 section 3).
            XCTAssertEqual(ob.value, .skipped(order == 0 ? .gateHeld : .alreadyRunning), "order \(order)")
            XCTAssertEqual(bgCalls.all, [], "order \(order)")
        }
    }

    /// A second `didConnect` while a session of that serial runs: the second `runSession` is skipped
    /// (`.alreadyRunning`) with no transport call, the app's rule 4 leaves the link up because that session
    /// runs, and the first session is not cut.
    func testASecondDidConnectDoesNotCutTheRunningSession() {
        let w = DrainWorld()
        w.ring.add(400)
        w.ring.fetchMode = { n, _ in n == 1 ? .slow(ms: 1000) : .normal }
        let firstCalls = CallList(), secondCalls = CallList()
        let first = w.engine(transport: TaggedTransport(w.ring, tag: "1") { _, c in firstCalls.append(c) })
        let second = w.engine(transport: TaggedTransport(w.ring, tag: "2") { _, c in secondCalls.append(c) })
        let serial = w.serial, gate = w.gate, ring = w.ring
        let o1 = ResultBox<SessionOutcome>()
        w.sim.spawn { o1.set(await first.runSession(serial: serial)) }
        w.sim.runUntil(ms: w.now + 10_000)
        let o2 = ResultBox<SessionOutcome>()
        let runningAtSkip = ResultBox<Bool>()
        let appCancelled = ResultBox<Bool>()
        w.sim.spawn {
            let outcome = await second.runSession(serial: serial)
            o2.set(outcome)
            // The app's rule 4 (amendment 17 G-5).
            let running = gate.sessionRunning(serial: serial)
            runningAtSkip.set(running)
            if case .skipped = outcome, !running, gate.pairingSerial != serial {
                appCancelled.set(true)
                ring.dropLink()
            } else {
                appCancelled.set(false)
            }
        }
        w.sim.runUntil(ms: w.now + 600_000)
        XCTAssertEqual(o2.value, .skipped(.alreadyRunning))
        XCTAssertEqual(secondCalls.all, [])
        XCTAssertEqual(runningAtSkip.value, true)
        XCTAssertEqual(appCancelled.value, false)
        XCTAssertEqual(o1.value, .ok)
        XCTAssertFalse(firstCalls.all.isEmpty)
    }

    /// The observer has run before `enterPairing()` returns, and before `leavePairing()` returns.
    func testTheObserverRunsBeforeEnterAndLeaveReturn() {
        let w = DrainWorld()
        w.ring.add(400)
        w.ring.fetchMode = { n, _ in n == 1 ? .slow(ms: 1000) : .normal }
        let gate = w.gate, engine = w.engine, serial = w.serial
        let seen = CallList()
        gate.addObserver { seen.append("\($0)") }
        w.sim.spawn { _ = await engine.runSession(serial: serial) }
        w.sim.runUntil(ms: w.now + 5_000)
        let afterEnter = ResultBox<[String]>(), afterLeave = ResultBox<[String]>()
        w.sim.spawn {
            await gate.enterPairing()
            afterEnter.set(seen.all)
            gate.leavePairing()
            afterLeave.set(seen.all)
        }
        w.sim.runUntil(ms: w.now + 600_000)
        XCTAssertEqual(afterEnter.value, ["true"])
        XCTAssertEqual(afterLeave.value, ["true", "false"])
    }

    /// `endSession` on every path: after each kind of END (a thrown persist and a cancelled task included)
    /// no session is registered and `enterPairing()` returns at once.
    func testEndSessionOnEveryPath() {
        let cases: [(String, (DrainWorld) -> Void)] = [
            ("ok", { _ in }),
            ("connect fails", { $0.ring.connectMode = .fail }),
            ("connect hangs", { $0.ring.connectMode = .hang }),
            ("connect late", { $0.ring.connectMode = .late(ms: 40_000) }),
            ("no nonce", { $0.ring.nonceMode = .silence }),
            ("wrong key", { $0.ring.authMode = .result(0x01) }),
            ("auth drop", { $0.ring.authMode = .drop }),
            ("flush silence", { $0.ring.flushMode = .silence }),
            ("damaged", { $0.ring.fetchMode = { _, _ in .damaged } }),
            ("drop mid fetch", { $0.ring.fetchMode = { _, _ in .dropAfterChunks(1) } }),
            ("write throws", { $0.ring.failWrite = 5 }),
            ("commit fails", { w in w.faulty.refuse = { $0.hasPrefix("/app/state") } }),
            ("seal fails", { w in w.faulty.refuse = { $0.hasSuffix(".orb.tmp") } }),
            ("latch skip", { w in try! w.store.update { $0.syncLatch = Pause(reason: "x", atMs: 1) } }),
            ("locked skip", { $0.keys.locked = true }),
        ]
        var outcomes: [String] = []
        for (label, setUp) in cases {
            let w = DrainWorld()
            w.ring.add(20)
            setUp(w)
            outcomes.append("\(label): \(w.session())")
            XCTAssertFalse(w.gate.sessionRunning(serial: w.serial), label)
            let before = w.now
            w.enterPairing()
            XCTAssertEqual(w.now, before, "\(label): enterPairing waited")
        }
        // The cases reach the kinds of END they are named for.
        for kind in ["ok: ok", "latched(", "error(reason: \"state commit failed\")", "skipped(", "error(reason: \"link lost\")"] {
            XCTAssertTrue(outcomes.contains { $0.contains(kind) }, "never reached \(kind): \(outcomes)")
        }
        // A session whose task is cancelled mid-fetch.
        let w = DrainWorld()
        w.ring.add(400)
        w.ring.fetchMode = { _, _ in .slow(ms: 1000) }
        let engine = w.engine, serial = w.serial
        let out = ResultBox<SessionOutcome>()
        let task = w.sim.executor.start { out.set(await engine.runSession(serial: serial)) }
        w.sim.runUntil(ms: w.now + 5_000)
        XCTAssertTrue(w.gate.sessionRunning(serial: serial))
        task.cancel()
        w.sim.runUntil(ms: w.now + 600_000)
        XCTAssertNotNil(out.value)
        XCTAssertFalse(w.gate.sessionRunning(serial: serial))
        XCTAssertFalse(w.ring.connected)
    }

    // MARK: The property, over random interleavings

    func testRandomInterleavingsKeepTheGateAndEveryRingDrained() {
        let seeds = Int(ProcessInfo.processInfo.environment["WP5B_GATE_SEEDS"] ?? "") ?? 200
        var seen: [String: Int] = [:]
        for seed in 1 ... seeds {
            let run = GateRun(seed: UInt64(seed))
            run.run()
            seen.merge(run.coverage()) { $0 + $1 }
        }
        // The runs reach the cases the rulings are about.
        for kind in ["the wizard waited for a session", "skipped: the wizard is waiting to start",
                     "skipped: the wizard holds the gate", "r16 ok", "retry ok", "skipped: latch or drain pause",
                     "cancel0", "cancel1", "withdrawn"] {
            XCTAssertGreaterThan(seen[kind] ?? 0, 0, "never reached: \(kind); seen \(seen)")
        }
    }
}

extension DrainWorld {
    func sealedRecordsCount() -> Int { sealedRecords().count }
}

/// One random run: two rings (A, whose wizard runs, and B), the engine for each, the wizard, and the app as
/// G-5 describes it (amendment 21 section 1 and amendment 23; WP6d, modelled here): a pending connect is
/// armed at an arming moment only when the gate is clear, no `enterPairing()` waits, `due` is true and no
/// session of that ring runs (rule 3); after `.skipped`, whatever the reason, the app cancels the ring's
/// connection unless a session of that ring runs or `pairingSerial` is that ring's (rule 4); the gate's
/// observer cancels every pending connect when the gate is set, and when it is cleared cancels every
/// connected ring with no running session that is not `pairingSerial`'s (the release step) and re-arms
/// (rule 5); after a withdrawn wait the app re-arms too (amendment 23 section 3); after each session the
/// app arms again at `next_attempt_ms`. The wizard sets `pairingSerial` while it holds ring A's connection
/// (rule 6). The owner may leave the waiting page, which cancels the waiting `enterPairing()` (rule 8).
private final class GateRun: @unchecked Sendable {
    enum Wizard: Equatable { case idle, waiting, holding, r16, r17, r16retry }

    let seed: UInt64
    var rng: SplitMix64
    let w: DrainWorld
    let serials = ["RING0001", "RING0002"]
    var rings: [SimRing] = []
    var background: [DrainEngine] = []
    var wizardEngine: DrainEngine!
    var pending = [false, false]
    var wizard = Wizard.idle
    var wizardLink = false
    var okSessions = [0, 0]
    var trace: [String] = []
    var violations: [String] = []
    var waited = 0
    var waitingTask: Task<Void, Never>?

    init(seed: UInt64) {
        self.seed = seed
        rng = SplitMix64(seed: seed)
        w = DrainWorld()
    }

    var context: String { "gate seed \(seed): \(trace.suffix(12).joined(separator: " > "))" }

    func coverage() -> [String: Int] {
        var out = ["the wizard waited for a session": waited]
        for kind in ["skipped: the wizard is waiting to start", "skipped: the wizard holds the gate",
                     "skipped: latch or drain pause", "skipped: a session of this ring is running"] {
            out[kind] = w.log.count(containing: kind)
        }
        for kind in ["r16 ok", "retry ok", "cancel0", "cancel1", "withdrawn"] {
            out[kind] = trace.filter { $0 == kind }.count
        }
        return out
    }

    func run() {
        rings = [w.ring, w.addRing(serial: serials[1])]
        for i in 0 ..< 2 {
            rings[i].add(30)
            let tag = "bg\(i)"
            background.append(w.engine(transport: TaggedTransport(rings[i], tag: tag) { [unowned self] tag, method in
                self.noteCall(tag: tag, method: method)
            }))
        }
        wizardEngine = w.engine(transport: TaggedTransport(rings[0], tag: "wizard") { _, _ in })
        w.gate.addObserver { [unowned self] active in
            if active {
                pending = [false, false]   // a15 G-5: enterPairing cancels every pending connect
            } else {
                release()
                armAll()                    // leavePairing is an arming moment
            }
        }
        armAll()
        for _ in 0 ..< 60 {
            step()
            check()
        }
        settle()
        for v in Set(violations) { XCTFail(v) }
    }

    // MARK: The app

    func noteCall(tag: String, method: String) {
        if w.gate.pairingActive {
            violations.append("P1 \(tag) \(method) while the gate is set: \(context)")
        }
        if tag == "bg0", wizardLink {
            violations.append("X bg0 \(method) on the wizard's link: \(context)")
        }
    }

    func arm(_ r: Int) {
        guard !w.gate.pairingActive, !w.gate.pairingWaits, let state = try? w.store.read(),
              Schedule.due(state, serial: serials[r], nowMs: w.now), !w.gate.sessionRunning(serial: serials[r])
        else { return }
        pending[r] = true
    }

    func armAll() {
        for r in 0 ..< 2 { arm(r) }
    }

    /// The system connects a ring that has a pending connect; the app runs a background session.
    func ringSeen(_ r: Int) {
        guard pending[r] else { return }
        pending[r] = false
        guard !w.gate.sessionRunning(serial: serials[r]) else { return }
        rings[r].didConnect()
        let engine = background[r], serial = serials[r]
        w.sim.spawn { [unowned self] in
            let outcome = await engine.runSession(serial: serial)
            trace.append("end\(r) \(outcome)")
            if outcome == .ok { okSessions[r] += 1 }
            afterSkip(r, outcome)
            setTimer(r)
        }
    }

    /// Rule 4: after `.skipped`, whatever the reason, the app cancels that ring's connection, unless a
    /// session of that ring runs when it cancels or the wizard holds that ring's link (`pairingSerial`).
    func afterSkip(_ r: Int, _ outcome: SessionOutcome) {
        guard case .skipped = outcome, !w.gate.sessionRunning(serial: serials[r]), w.gate.pairingSerial != serials[r]
        else { return }
        if r == 0 && wizardLink { violations.append("W the app cut the wizard's link: \(context)") }
        if rings[r].connected { trace.append("cancel\(r)") }
        rings[r].dropLinkIfUp()
    }

    /// The release step (amendment 21 section 1, adding to rule 5): when the gate is cleared, the app
    /// cancels every connected ring with no running session.
    func release() {
        for r in 0 ..< 2 where rings[r].connected && !w.gate.sessionRunning(serial: serials[r])
            && w.gate.pairingSerial != serials[r] {
            if r == 0 && wizardLink { violations.append("W the release step cut the wizard's link: \(context)") }
            trace.append("release\(r)")
            rings[r].dropLink()
        }
    }

    /// After every session, the wizard's too, the app's timer arms again at `next_attempt_ms` (a1 G5-1).
    func setTimer(_ r: Int) {
        guard let ring = try? w.store.read().rings[serials[r]] else { return }
        let next = ring.nextAttemptMs
        w.sim.clock.schedule(afterMs: next > w.now ? next - w.now : 0) { [unowned self] in arm(r) }
    }

    /// A background session of ring A that the app starts anyway while the wizard holds the gate (a
    /// `didConnect` that raced the cancel of its pending connect). It must not touch the wizard's link.
    func raceA() {
        guard w.gate.pairingActive else { return }
        let engine = background[0], serial = serials[0]
        w.sim.spawn { [unowned self] in
            let outcome = await engine.runSession(serial: serial)
            trace.append("race \(outcome)")
            guard case .skipped = outcome else {
                return violations.append("R a background session ran while the gate was set: \(context)")
            }
            afterSkip(0, outcome)
        }
    }

    // MARK: The wizard of ring A

    func openWizard() {
        guard wizard == .idle else { return }
        wizard = .waiting
        let gate = w.gate
        if w.gate.sessionRunning(serial: serials[0]) || w.gate.sessionRunning(serial: serials[1]) { waited += 1 }
        waitingTask = w.sim.executor.start { [unowned self] in
            let entry = await gate.enterPairing()
            guard wizard == .waiting else { return }
            if entry == .withdrawn {
                // Rule 8 (amendment 23 section 2): `run` exits without `leavePairing()`; section 3: the app
                // re-checks rule 3 for every ring.
                trace.append("withdrawn")
                wizard = .idle
                armAll()
                return
            }
            if Task.isCancelled {
                // Cancelled after the grant: `.entered`, so `run` leaves the gate on its way out.
                trace.append("entered, then cancelled")
                gate.leavePairing()
                wizard = .idle
                return
            }
            wizard = .holding
            gate.setPairingSerial(serials[0])   // rule 6: it takes the connection
            rings[0].didConnect()             // the wizard's own connection (R5 to R15)
            wizardLink = true
        }
        w.sim.executor.runUntilIdle()
    }

    /// The owner leaves the waiting page: that cancels the waiting task (rule 8).
    func leaveWaitingPage() {
        guard wizard == .waiting else { return }
        waitingTask?.cancel()
        w.sim.executor.runUntilIdle()
    }

    func reachR16() {
        guard wizard == .holding else { return }
        wizard = .r16
        let gate = w.gate, engine = wizardEngine!, serial = serials[0]
        w.sim.spawn { [unowned self] in
            await rings[0].disconnect()   // the hand-over (X G-6)
            wizardLink = false
            gate.setPairingSerial(nil)      // rule 6: at the hand-over
            let outcome = await engine.runSession(serial: serial, fromPairing: true)
            trace.append("r16 \(outcome)")
            setTimer(0)
            gate.leavePairing()           // a15 G-5: at once after R16
            wizard = outcome == .ok ? .r17 : .r16retry
        }
    }

    func retry() {
        guard wizard == .r16retry else { return }
        wizard = .r16
        let gate = w.gate, engine = wizardEngine!, serial = serials[0]
        w.sim.spawn { [unowned self] in
            await gate.enterPairing()
            let outcome = await engine.runSession(serial: serial, fromPairing: true)
            trace.append("retry \(outcome)")
            setTimer(0)
            gate.leavePairing()
            wizard = outcome == .ok ? .r17 : .r16retry
        }
    }

    /// The owner leaves the wizard where it is (R16 and R17 have left the gate already).
    func closeWizard() {
        switch wizard {
        case .holding:
            w.gate.setPairingSerial(nil)
            rings[0].dropLinkIfUp()
            wizardLink = false
            w.gate.leavePairing()
            wizard = .idle
        case .r17, .r16retry:
            wizard = .idle
        default:
            break
        }
    }

    // MARK: Steps

    func step() {
        let choice = rng.int(0 ... 13)
        switch choice {
        case 0, 1: trace.append("time"); w.sim.runUntil(ms: w.now + UInt64(rng.int(1 ... 240)) * 60_000)
        case 2: trace.append("tick"); w.sim.runUntil(ms: w.now + UInt64(rng.int(1 ... 40)) * 1000)
        case 3: trace.append("seen0"); ringSeen(0)
        case 4: trace.append("seen1"); ringSeen(1)
        case 5: trace.append("timer"); armAll()
        case 6: trace.append("open"); openWizard()
        case 7: trace.append("r16"); reachR16()
        case 8: trace.append("retry"); retry()
        case 9: trace.append("close"); closeWizard()
        case 12: trace.append("raceA"); raceA()
        case 13: trace.append("leave"); leaveWaitingPage()
        case 10:
            let r = rng.int(0 ... 1)
            if rng.chance(50) {
                trace.append("pause")
                _ = try? w.store.update { state in
                    if r == 0 { state.syncLatch = Pause(reason: "x", atMs: 1) } else { state.drainPause = Pause(reason: "damaged", atMs: 1) }
                }
            } else {
                trace.append("clear")
                _ = try? w.store.update { state in
                    state.syncLatch = nil
                    state.drainPause = nil
                }
                armAll()
            }
        default:
            let r = rng.int(0 ... 1)
            trace.append("drop\(r)")
            if !(r == 0 && wizardLink) { rings[r].dropLinkIfUp() }
        }
    }

    func check() {
        if w.gate.pairingActive && pending.contains(true) {
            violations.append("P2 a pending connect while the gate is set: \(context)")
        }
        for r in 0 ..< 2 where rings[r].connected {
            let owned = w.gate.sessionRunning(serial: serials[r]) || pending[r] || (r == 0 && wizardLink)
            if !owned { violations.append("L ring \(r) connected with no session, no wizard and no pending connect: \(context)") }
        }
    }

    /// The owner finishes: the wizard is closed, pauses cleared. Then only time, timers and the rings being
    /// seen: every ring is drained again within a day.
    func settle() {
        trace.append("settle")
        w.sim.runUntil(ms: w.now + 600_000)
        closeWizard()
        w.sim.runUntil(ms: w.now + 600_000)
        closeWizard()
        if let state = try? w.store.read(), state.syncLatch != nil || state.drainPause != nil {
            _ = try? w.store.update { state in
                state.syncLatch = nil
                state.drainPause = nil
            }
            armAll()   // the owner's clearing is an arming moment; otherwise only the gate and timers arm
        }
        let before = okSessions
        let end = w.now + 24 * 3_600_000
        while w.now < end, okSessions[0] == before[0] || okSessions[1] == before[1] {
            ringSeen(0)
            ringSeen(1)
            w.sim.runUntil(ms: w.now + 60_000)
            check()
        }
        for r in 0 ..< 2 where okSessions[r] == before[r] {
            violations.append("D ring \(r) not drained within a day after the owner finished: \(context)")
        }
        if wizard == .waiting || wizard == .r16 { violations.append("W the wizard never got the gate: \(context)") }
    }
}

extension SimRing {
    func dropLinkIfUp() {
        if connected { dropLink() }
    }
}
