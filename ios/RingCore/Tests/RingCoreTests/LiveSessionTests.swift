// LIVE-1: the live streams (LiveSession.swift): the parsers on open_oura's vectors and their edges, a session's
// writes and stops on the SimRing, and its exclusion with the drain and the wizard.
//
// The two vectors marked "synthetic" are open_oura's own test data (crates/oura-link/src/client.rs,
// acm_frame_decodes_two_samples and live_hr_frame_decodes), not captures; MIT License, Copyright (c) 2026 Thomas
// Marchand, as in THIRD_PARTY_NOTICES.md.

import XCTest
@testable import RingCore

final class LiveEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [LiveEvent] = []
    var events: [LiveEvent] { lock.withLock { _events } }
    func add(_ event: LiveEvent) { lock.withLock { _events.append(event) } }
}

extension DrainWorld {
    func live() -> LiveSession {
        LiveSession(serial: serial, deps: DrainDependencies(
            transport: ring, cipher: XorCipher(), digest: TestSHA256(), clock: phone, zone: zone, ids: ids, state: store,
            keys: keys, sink: sink, notifier: notifier, log: log, appInfo: (app: "1.0 (1)", os: "iOS 17.5", model: "iPhone15,2"),
            gate: gate))
    }

    /// Runs `session` to its end; fails the test on a deadlock.
    func runLive(_ session: LiveSession, _ kind: LiveKind, events: LiveEvents = LiveEvents(), limitMs: UInt64? = nil,
                 file: StaticString = #filePath, line: UInt = #line) -> LiveSummary {
        guard let summary = sim.run({ await session.run(kind, limitMs: limitMs, onEvent: { events.add($0) }) }) else {
            XCTFail("the live session never ended", file: file, line: line)
            return LiveSummary(kind: kind, end: .busy)
        }
        XCTAssertEqual(ring.refusedWrites.count, 0, "a write the Allowlist refuses reached the transport", file: file, line: line)
        return summary
    }

    /// Starts `session` without waiting; the box gets its summary.
    func spawnLive(_ session: LiveSession, _ kind: LiveKind, into box: ResultBox<LiveSummary>) {
        sim.spawn { box.set(await session.run(kind, onEvent: { _ in })) }
    }
}

private let restore: [UInt8] = [0x2f, 0x03, 0x22, 0x02, 0x01]
private let off: [UInt8] = [0x06, 0x04, 0x00, 0x00, 0x00, 0x00]
private let acmStart: [UInt8] = [0x06, 0x07, 0x20, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00]
private let hrStart: [UInt8] = [0x2f, 0x03, 0x22, 0x02, 0x03]

final class LiveParseTests: XCTestCase {
    func testTheAccelerometerVectorSynthetic() {
        // open_oura acm_frame_decodes_two_samples (synthetic): 33 0c 32 01 | 0100 0200 0300 | 0400 0500 0600
        let frame = LiveParse.acm([0x33, 0x0c, 0x32, 0x01, 1, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6, 0])
        XCTAssertEqual(frame?.rate, 0x32)
        XCTAssertEqual(frame?.seq, 1)
        XCTAssertEqual(frame?.samples, [AcmSample(x: 1, y: 2, z: 3), AcmSample(x: 4, y: 5, z: 6)])
    }

    func testTheHeartRateVectorSynthetic() {
        // open_oura live_hr_frame_decodes (synthetic): ibi 857 ms (0x359), validity 1 -> bpm 70
        let beat = LiveParse.beat([0x2f, 0x08, 0x28, 0x02, 0x00, 0x02, 0x00, 0x00, 0x59, 0x13])
        XCTAssertEqual(beat, LiveBeat(ibiMs: 857, valid: true))
        XCTAssertEqual(beat?.bpm, 70)
    }

    func testAccelerometerEdges() {
        let whole: [UInt8] = [0x33, 0x0e, 0x32, 0x07, 0xff, 0xff, 0x00, 0x80, 0xe8, 0x03, 1, 0, 2, 0, 3, 0]
        XCTAssertEqual(LiveParse.acm(whole)?.samples.first, AcmSample(x: -1, y: -32768, z: 1000), "i16 LE, signed")
        for short in 0 ..< 10 { XCTAssertNil(LiveParse.acm(Array(whole.prefix(short))), "\(short) bytes") }
        for one in 10 ..< 16 { XCTAssertEqual(LiveParse.acm(Array(whole.prefix(one)))?.samples.count, 1, "\(one) bytes: one sample") }
        XCTAssertEqual(LiveParse.acm(whole + [9, 9])?.samples.count, 2, "at most two")
        XCTAssertNil(LiveParse.acm([0x34] + whole.dropFirst()), "another tag")
    }

    func testHeartRateEdges() {
        func frame(_ lo: UInt8, _ hi: UInt8) -> [UInt8] { [0x2f, 0x08, 0x28, 0x02, 0x00, 0x02, 0x00, 0x00, lo, hi] }
        for validity: UInt8 in [0x0, 0x2, 0x3, 0xf] {
            let beat = LiveParse.beat(frame(0x59, validity << 4 | 0x03))
            XCTAssertEqual(beat, LiveBeat(ibiMs: 857, valid: false), "validity \(validity) is a beat, not a valid one")
            XCTAssertNil(beat?.bpm)
        }
        XCTAssertEqual(LiveParse.beat(frame(0x2c, 0x11))?.valid, true, "300 ms")
        XCTAssertEqual(LiveParse.beat(frame(0x2b, 0x11))?.valid, false, "299 ms")
        XCTAssertEqual(LiveParse.beat(frame(0xd0, 0x17))?.bpm, 30, "2000 ms")
        XCTAssertEqual(LiveParse.beat(frame(0xd1, 0x17))?.valid, false, "2001 ms")
        for short in 0 ..< 10 { XCTAssertNil(LiveParse.beat(Array(frame(0x59, 0x13).prefix(short))), "\(short) bytes") }
        XCTAssertNil(LiveParse.beat([0x2f, 0x08, 0x23, 0x02, 0x00, 0x02, 0x00, 0x00, 0x59, 0x13]), "another sub-tag")
        XCTAssertNil(LiveParse.beat([0x2f, 0x08, 0x28, 0x05, 0x00, 0x02, 0x00, 0x00, 0x59, 0x13]), "another feature")
        XCTAssertNil(LiveParse.beat([0x33, 0x08, 0x28, 0x02, 0x00, 0x02, 0x00, 0x00, 0x59, 0x13]), "another tag")
    }

    func testSequenceJumpsAndTheLine() {
        var summary = LiveSummary(kind: .motion, end: .stopped)
        for seq: UInt8 in [254, 255, 0, 1, 3, 4, 4, 9] {
            summary.count(AcmFrame(rate: 0x32, seq: seq, samples: [AcmSample(x: 0, y: 0, z: 0)]))
        }
        XCTAssertEqual(summary.seqJumps, 3, "1 -> 3, 4 -> 4, 4 -> 9; 255 -> 0 is no jump")
        XCTAssertEqual(summary.acmFrames, 8)
        summary.durationMs = 120_400
        summary.offAcked = true
        summary.restoreStatus = "00"
        XCTAssertEqual(summary.line(), "live motion: 120 s, ended: stopped; rate byte 50, 8 frames, 8 samples, 3 seq jumps; "
                       + "off acked, restore status 00")
        var heart = LiveSummary(kind: .heartRate, end: .busy)
        XCTAssertEqual(heart.line(), "live heart rate: 0 s, ended: a sync or ring setup held the ring; start status none, valid share none")
        heart.count(LiveBeat(ibiMs: 857, valid: true))
        heart.count(LiveBeat(ibiMs: 857, valid: false))
        XCTAssertEqual([heart.beats, heart.validBeats], [2, 1])
        heart.count(LiveBeat(ibiMs: 857, valid: false))
        XCTAssertTrue(heart.line().hasSuffix("valid share 0.3"), "1 of 3, one decimal, no counts: \(heart.line())")
        XCTAssertFalse(heart.line().contains(" of ") || heart.line().contains("beats"), "no counts: \(heart.line())")
    }
}

final class LiveSessionTests: XCTestCase {
    private func index(_ frame: [UInt8], in writes: [[UInt8]], after start: Int = 0) -> Int? {
        writes.indices.first { $0 >= start && writes[$0] == frame }
    }

    func testMotionStreamsRearmsAndStopsAtItsTimeLimit() {
        let w = DrainWorld()
        let events = LiveEvents()
        let summary = w.runLive(w.live(), .motion, events: events)
        XCTAssertEqual(summary.end, .timeLimit)
        XCTAssertEqual(summary.durationMs, 120_000)
        let writes = w.ring.writes
        XCTAssertEqual(writes[0], [0x2f, 0x01, 0x2b], "authenticated first")
        XCTAssertEqual(Array(writes[1].prefix(3)), [0x2f, 0x11, 0x2d])
        XCTAssertEqual(Array(writes[2...]), [acmStart, acmStart, acmStart, off, restore],
                       "re-armed at 45 s and 90 s; then OFF and the restore")
        let start = w.ring.writeTimes[2]
        XCTAssertEqual(w.ring.writeTimes[3] - start, 45_000)
        XCTAssertEqual(w.ring.writeTimes[4] - start, 90_000)
        XCTAssertEqual(w.ring.events.last, "disconnect")
        XCTAssertFalse(w.ring.connected)
        XCTAssertNil(w.ring.acmUntilMs, "the stream is off")
        XCTAssertEqual(summary.rates, [0x32])
        XCTAssertEqual(summary.seqJumps, 0)
        XCTAssertEqual(summary.acmFrames, 120_000 / 40 - 1)
        XCTAssertEqual(summary.acmSamples, 2 * summary.acmFrames)
        XCTAssertEqual(events.events.count, summary.acmFrames)
        XCTAssertEqual(summary.offAcked, true)
        XCTAssertEqual(summary.restoreStatus, "00")
        XCTAssertEqual(w.log.lines.filter { $0.hasPrefix("ble: live motion: 120 s, ended: time limit; rate byte 50, 2999 frames") }.count, 1,
                       w.log.lines.joined(separator: "\n"))
        XCTAssertFalse(w.gate.sessionRunning(serial: w.serial), "the slot is free again")
    }

    func testHeartRateCountsBeatsAndRestoresAtItsTimeLimit() {
        let w = DrainWorld()
        let events = LiveEvents()
        let summary = w.runLive(w.live(), .heartRate, events: events)
        XCTAssertEqual(summary.end, .timeLimit)
        XCTAssertEqual(summary.durationMs, 300_000)
        XCTAssertEqual(summary.startStatus, "00")
        XCTAssertEqual(summary.beats, 300_000 / 857)
        XCTAssertEqual(summary.validBeats, summary.beats)
        XCTAssertEqual(events.events.first, .beat(LiveBeat(ibiMs: 857, valid: true)))
        XCTAssertEqual(Array(w.ring.writes[2...]), [hrStart, off, restore])
        XCTAssertFalse(w.ring.heartRateLive, "AUTOMATIC again")
        XCTAssertEqual(w.log.count(containing: "ble: live heart rate: 300 s, ended: time limit; start status 00, valid share 1.0; off acked, restore status 00"), 1,
                       w.log.lines.joined(separator: "\n"))
    }

    /// Beats that stop after valid ones: `.beatsStopped` 5 s after the last valid beat, the session going on; again after
    /// the next valid beat stops.
    func testBeatsThatStopAreSaidAndTheSessionGoesOn() {
        let w = DrainWorld()
        let live = w.live()
        let events = LiveEvents()
        let box = ResultBox<LiveSummary>()
        w.sim.spawn { box.set(await live.run(.heartRate, onEvent: { events.add($0) })) }
        w.sim.runUntil(ms: DrainWorld.start + 10_000)
        XCTAssertFalse(events.events.contains(.beatsStopped))
        w.ring.beatsPaused = true
        w.sim.runUntil(ms: DrainWorld.start + 30_000)
        XCTAssertEqual(events.events.filter { $0 == .beatsStopped }.count, 1)
        XCTAssertNil(box.value, "the session goes on")
        w.ring.beatsPaused = false
        w.sim.runUntil(ms: DrainWorld.start + 40_000)
        w.ring.beatsPaused = true
        w.sim.runUntil(ms: DrainWorld.start + 50_000)
        XCTAssertEqual(events.events.filter { $0 == .beatsStopped }.count, 2)
        let last = events.events.lastIndex(of: .beatsStopped)!, valid = events.events.lastIndex(of: .beat(LiveBeat(ibiMs: 857, valid: true)))!
        XCTAssertLessThan(valid, last)
        live.stop()
        w.sim.runUntil(ms: DrainWorld.start + 60_000)
        XCTAssertEqual(box.value?.end, .stopped)
    }

    func testNoValidBeatFor20SecondsEndsAndRestores() {
        let w = DrainWorld()
        w.ring.liveHeartRateMode = .beats(ibiMs: 857, validity: 2, everyMs: 857)
        let summary = w.runLive(w.live(), .heartRate)
        XCTAssertEqual(summary.end, .noBeats)
        XCTAssertEqual(summary.durationMs, 20_000)
        XCTAssertEqual(summary.validBeats, 0)
        XCTAssertEqual(summary.beats, 20_000 / 857)
        XCTAssertEqual(Array(w.ring.writes[2...]), [hrStart, off, restore])
        XCTAssertFalse(w.ring.heartRateLive)
    }

    func testARefusedStartStopsAndStillRestores() {
        for mode in [SimRing.LiveHeartRateMode.status(0x01), .refuse(0x03)] {
            let w = DrainWorld()
            w.ring.liveHeartRateMode = mode
            let summary = w.runLive(w.live(), .heartRate)
            XCTAssertEqual(summary.end, .refused, "\(mode)")
            XCTAssertEqual(Array(w.ring.writes[2...]), [hrStart, off, restore], "\(mode)")
            XCTAssertNil(w.state.syncLatch, "a live refusal never latches the sync")
        }
    }

    func testTheUsersStopEndsWithOffAndRestore() {
        let w = DrainWorld()
        let live = w.live()
        let box = ResultBox<LiveSummary>()
        w.spawnLive(live, .motion, into: box)
        w.sim.runUntil(ms: DrainWorld.start + 10_000)
        XCTAssertTrue(w.ring.connected)
        XCTAssertNotNil(w.ring.acmUntilMs)
        live.stop()
        w.sim.runUntil(ms: DrainWorld.start + 20_000)
        XCTAssertEqual(box.value?.end, .stopped)
        XCTAssertEqual(Array(w.ring.writes.suffix(2)), [off, restore])
        XCTAssertFalse(w.ring.connected)
        XCTAssertNil(w.ring.acmUntilMs)
    }

    func testAStopBeforeTheConnectSendsNothing() {
        let w = DrainWorld()
        let live = w.live()
        live.stop()
        let summary = w.runLive(live, .motion)
        XCTAssertEqual(summary.end, .stopped)
        XCTAssertFalse(w.ring.writes.contains(acmStart))
        XCTAssertFalse(w.ring.connected)
    }

    func testLiveCannotStartDuringADrainOrTheWizard() {
        // A drain of this ring holds the slot (the drain's own START step).
        let w = DrainWorld()
        XCTAssertEqual(w.gate.beginSession(serial: w.serial, fromPairing: false), .started)
        XCTAssertEqual(w.runLive(w.live(), .motion).end, .busy)
        XCTAssertEqual(w.ring.totalCalls, 0, "no transport call")
        XCTAssertEqual(w.log.count(containing: "ble: live motion: 0 s, ended: a sync or ring setup held the ring"), 1)
        w.gate.endSession(serial: w.serial)
        // A real drain in flight: the live start comes mid-session.
        let v = DrainWorld()
        v.ring.add(5)
        v.ring.flushMode = .trickle(live: 2, everyMs: 1000)   // a drain that runs a while
        let drain = ResultBox<SessionOutcome>()
        let engine = v.engine, serial = v.serial
        v.sim.spawn { drain.set(await engine.runSession(serial: serial)) }
        v.sim.runUntil(ms: DrainWorld.start + 2_000)
        XCTAssertTrue(v.gate.sessionRunning(serial: v.serial))
        let box = ResultBox<LiveSummary>()
        v.spawnLive(v.live(), .heartRate, into: box)
        XCTAssertEqual(box.value?.end, .busy)
        XCTAssertFalse(v.ring.writes.contains(hrStart))
        // The wizard's gate, and a waiting enterPairing.
        let u = DrainWorld()
        u.enterPairing()
        XCTAssertEqual(u.runLive(u.live(), .motion).end, .busy)
        XCTAssertEqual(u.ring.totalCalls, 0)
    }

    /// A drain that wants the link stops the live session first: OFF and the restore are written and answered, the
    /// live link is dropped, and only then does the drain connect, authenticate and fetch.
    func testADrainStopsLiveFirst() {
        for kind in [LiveKind.motion, .heartRate] {
            let w = DrainWorld()
            w.ring.add(5)
            let box = ResultBox<LiveSummary>()
            w.spawnLive(w.live(), kind, into: box)
            w.sim.runUntil(ms: DrainWorld.start + 10_000)
            let liveWrites = w.ring.writes.count
            XCTAssertEqual(w.session(), .ok, "\(kind)")
            XCTAssertEqual(box.value?.end, .sync, "\(kind)")
            let writes = w.ring.writes
            XCTAssertEqual(Array(writes[liveWrites ..< liveWrites + 3]), [off, restore, [0x2f, 0x01, 0x2b]],
                           "\(kind): OFF and the restore, then the drain's nonce")
            let fetch = writes.indices.first { writes[$0].starts(with: [0x2f, 0x0c, 0x41]) }!
            XCTAssertLessThan(index(restore, in: writes, after: liveWrites)!, fetch)
            let events = w.ring.events
            let liveEnd = events.lastIndex(of: "write 2f0322")!   // the drain's own restore
            XCTAssertEqual(events.filter { $0 == "connect" }.count, 2, "\(kind): the live link and the drain's own")
            XCTAssertLessThan(events.firstIndex(of: "disconnect")!, events.lastIndex(of: "connect")!, "dropped before the drain connects")
            XCTAssertLessThan(events.lastIndex(of: "connect")!, liveEnd)
            XCTAssertFalse(w.ring.heartRateLive)
            XCTAssertNil(w.ring.acmUntilMs)
            XCTAssertEqual(w.log.count(containing: "drain: a live session holds the ring: stopping it first"), 1)
            XCTAssertEqual(w.log.count(containing: "ended: a sync needed the ring"), 1)
        }
    }

    /// The wizard's `enterPairing()` stops a live session and is entered once it has ended.
    func testTheWizardStopsLive() {
        let w = DrainWorld()
        let box = ResultBox<LiveSummary>()
        w.spawnLive(w.live(), .motion, into: box)
        w.sim.runUntil(ms: DrainWorld.start + 5_000)
        w.enterPairing()
        XCTAssertEqual(box.value?.end, .wizard)
        XCTAssertEqual(Array(w.ring.writes.suffix(2)), [off, restore])
        XCTAssertFalse(w.ring.connected)
    }

    /// A killed app sends no stop: the accelerometer, asked for one minute, ends with the link (and by itself within a
    /// minute); CONNECTED_LIVE stays until the next drain, whose first write after AUTH is the restore. Every drain
    /// session sends it.
    func testAKilledSessionIsUndoneByTheNextDrain() {
        let w = DrainWorld()
        w.ring.add(5)
        let box = ResultBox<LiveSummary>()
        w.spawnLive(w.live(), .heartRate, into: box)
        w.sim.runUntil(ms: DrainWorld.start + 10_000)
        XCTAssertTrue(w.ring.heartRateLive)
        w.ring.dropLink()   // the app is gone: no OFF, no restore
        w.sim.runUntil(ms: DrainWorld.start + 15_000)
        XCTAssertEqual(box.value?.end, .linkLost)
        XCTAssertEqual(box.value?.restoreStatus, nil)
        XCTAssertTrue(w.ring.heartRateLive, "left live by the kill")
        for _ in 0 ..< 3 {
            let before = w.ring.writes.count
            XCTAssertEqual(w.session(), .ok)
            XCTAssertEqual(w.ring.writes[before + 2], restore, "every session: the restore right after AUTH")
            XCTAssertFalse(w.ring.heartRateLive)
            w.ring.add(1)
        }
        // The accelerometer: started, then never re-armed (a suspended app), stops by itself after its minute.
        let v = DrainWorld()
        let live = v.live()
        let motion = ResultBox<LiveSummary>()
        v.spawnLive(live, .motion, into: motion)
        v.sim.runUntil(ms: DrainWorld.start + 1_000)
        XCTAssertNotNil(v.ring.acmUntilMs)
        XCTAssertLessThanOrEqual(v.ring.acmUntilMs! - v.ring.writeTimes[2], 60_000, "one minute at a time")
        live.stop()
        v.sim.runUntil(ms: DrainWorld.start + 10_000)
    }

    func testNoRingNoKeyOrALatchSendsNothing() {
        let w = DrainWorld()
        w.keys.remove(serial: w.serial)
        XCTAssertEqual(w.runLive(w.live(), .motion).end, .noRing)
        let v = DrainWorld()
        try! v.store.update { $0.syncLatch = Pause(reason: "x", atMs: 0) }
        XCTAssertEqual(v.runLive(v.live(), .motion).end, .latched)
        for world in [w, v] {
            XCTAssertEqual(world.ring.totalCalls, 0)
            XCTAssertFalse(world.gate.sessionRunning(serial: world.serial))
        }
    }

    func testAFailedAuthenticationSendsNoStart() {
        let w = DrainWorld()
        w.ring.authMode = .result(0x01)
        let summary = w.runLive(w.live(), .motion)
        XCTAssertEqual(summary.end, .authFailed)
        XCTAssertEqual(w.ring.writes.count, 2)
        XCTAssertEqual(w.ringState.authFailStreak, 0, "the drain's streak is the drain's")
        XCTAssertEqual(w.ring.events.last, "disconnect")
    }
}
