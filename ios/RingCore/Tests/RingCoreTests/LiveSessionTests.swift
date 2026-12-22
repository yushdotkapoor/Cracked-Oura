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
    func spawnLive(_ session: LiveSession, _ kind: LiveKind, into box: ResultBox<LiveSummary>, events: LiveEvents = LiveEvents()) {
        sim.spawn { box.set(await session.run(kind, onEvent: { events.add($0) })) }
    }
}

private let restore: [UInt8] = [0x2f, 0x03, 0x22, 0x02, 0x01]
private let off: [UInt8] = [0x06, 0x04, 0x00, 0x00, 0x00, 0x00]
private let acmStart: [UInt8] = [0x06, 0x07, 0x20, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00]
private let hrStart: [UInt8] = [0x2f, 0x03, 0x22, 0x02, 0x03]
private let subscribe: [UInt8] = [0x2f, 0x03, 0x26, 0x02, 0x02]
private let unsubscribe: [UInt8] = [0x2f, 0x03, 0x26, 0x02, 0x00]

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
        XCTAssertEqual(heart.line(), "live heart rate: 0 s, ended: a sync or ring setup held the ring; start status none, valid share none, jump share none"
                       + ", subscription status none, tags none, 2f28 ring 5 valid share none, beats from none")
        heart.count(LiveBeat(ibiMs: 857, valid: true))
        heart.count(LiveBeat(ibiMs: 857, valid: false))
        XCTAssertEqual([heart.beats, heart.validBeats], [2, 1])
        heart.count(LiveBeat(ibiMs: 857, valid: false))
        XCTAssertTrue(heart.line().contains("valid share 0.3,"), "1 of 3, one decimal, no counts: \(heart.line())")
        XCTAssertEqual(heart.line(), "live heart rate: 0 s, ended: a sync or ring setup held the ring; start status none, valid share 0.3, jump share none"
                       + ", subscription status none, tags none, 2f28 ring 5 valid share none, beats from none", "no counts")
    }

    /// LIVE-3: the share of pairs of consecutive valid beats that differ by more than 30 % of the earlier interval.
    func testTheJumpShare() {
        func line(_ beats: [(Int, Bool)], hidden: Set<Int> = []) -> String {
            var summary = LiveSummary(kind: .heartRate, end: .stopped)
            for (i, b) in beats.enumerated() { summary.count(LiveBeat(ibiMs: b.0, valid: b.1), shown: !hidden.contains(i)) }
            return summary.line()
        }
        XCTAssertTrue(line([(1000, true)]).contains(", jump share none,"), "one beat, no pair")
        XCTAssertTrue(line([(1000, true), (400, false), (500, true)]).contains(", jump share none,"), "an invalid beat breaks the pair")
        XCTAssertTrue(line([(1000, true), (1300, true), (910, true)]).contains(", jump share 0.0,"), "30 % exactly is no jump")
        XCTAssertTrue(line([(1000, true), (1301, true)]).contains(", jump share 1.0,"))
        XCTAssertTrue(line([(1000, true), (699, true)]).contains(", jump share 1.0,"))
        XCTAssertTrue(line([(1000, true), (1000, true), (500, true), (1000, true), (1000, true)]).contains(", jump share 0.5,"),
                      "one misread beat: two of four pairs")
        XCTAssertTrue(line([(1000, true), (500, true), (1000, true)], hidden: [1]).contains(", jump share 0.0,"), "a beat not shown is in no pair")
    }
}

/// LIVE-2: Ring 5's frames, read frame by frame.
final class LiveRing5ParseTests: XCTestCase {
    func testPushedBeatsDecodeAsTheBackend() {
        // ibi 857 = 107 << 3 | 1; quality 1: b1 = 1 | 1 << 3.
        XCTAssertEqual(LiveParse.pushedBeats([1, 2, 3, 4, 107, 0x09]), [LiveBeat(ibiMs: 857, valid: true)])
        XCTAssertEqual(LiveParse.pushedBeats([1, 2, 3, 4, 107, 0x01]), [LiveBeat(ibiMs: 857, valid: false)], "quality 0")
        XCTAssertEqual(LiveParse.pushedBeats([1, 2, 3, 4, 107, 0x11]), [LiveBeat(ibiMs: 857, valid: false)], "quality 2")
        XCTAssertEqual(LiveParse.pushedBeats([0, 0, 0, 0, 37, 0x0c, 250, 0x08, 255, 0xff]),
                       [LiveBeat(ibiMs: 300, valid: true), LiveBeat(ibiMs: 2000, valid: true), LiveBeat(ibiMs: 2047, valid: false)],
                       "300 and 2000 ms in, 2047 out; the flag bits above quality ignored")
        XCTAssertEqual(LiveParse.pushedBeats([0, 0, 0, 0, 37, 0x0b]), [LiveBeat(ibiMs: 299, valid: false)], "299 ms, quality 1: out")
        XCTAssertEqual(LiveParse.pushedBeats([0, 0, 0, 0, 107, 0x09, 7]).count, 1, "an odd last byte is ignored, as the backend")
        XCTAssertEqual(LiveParse.pushedBeats([0, 0, 0, 0, 107]), [], "a body under two bytes")
        XCTAssertEqual(LiveParse.pushedBeats([0, 0, 0]), [])
    }

    func testANotificationIsReadFrameByFrame() {
        let packed: [UInt8] = [0x2f, 0x03, 0x23, 0x02, 0x00] + [0x2f, 0x08, 0x28, 0x02, 0x00, 0x02, 0x00, 0x00, 0x59, 0x13]
            + [0x80, 0x06, 1, 2, 3, 4, 107, 0x09] + [0x2f, 0x05]
        let (frames, partial) = LiveParse.frames(packed)
        XCTAssertEqual(frames.map(\.tag), [0x2f, 0x2f, 0x80])
        XCTAssertTrue(partial, "the cut-short last frame is reported, the whole ones kept")
        XCTAssertEqual(LiveParse.beat(frames[1]), LiveBeat(ibiMs: 857, valid: true))
        XCTAssertNil(LiveParse.beat(frames[0]))
        XCTAssertFalse(LiveParse.frames(packed.dropLast(2).map { $0 }).partial)
        XCTAssertEqual(LiveParse.frames([]).frames, [])
        XCTAssertTrue(LiveParse.frames([0x2f]).partial)
        // The 2f28 word read as a Ring 5 beat: 0x59 0x13 -> ibi (0x59 << 3) | 3 = 715, quality (0x13 >> 3) & 3 = 2: not valid.
        XCTAssertFalse(LiveParse.ring5Plausible(frames[1]))
        XCTAssertTrue(LiveParse.ring5Plausible(Frame(tag: 0x2f, payload: [0x28, 0x02, 0, 2, 0, 0, 107, 0x09])))
    }

    /// GEST-6: accelerometer frames among others in one notification, each by its own size.
    func testMotionIsReadFrameByFrameToo() {
        let beat: [UInt8] = [0x2f, 0x08, 0x28, 0x02, 0x00, 0x02, 0x00, 0x00, 0x59, 0x13]
        let unknown: [UInt8] = [0x46, 0x02, 0x33, 0x33]
        func acm(_ length: UInt8, _ samples: Int) -> [UInt8] { [0x33, length, 0x32, 7, 1, 0, 2, 0, 3, 0] + (samples == 2 ? [4, 0, 5, 0, 6, 0] : []) }
        // The bytes, then what each frame is: the samples of an accelerometer frame, 0 for another one.
        let rows: [(String, [UInt8], [Int], Bool)] = [
            ("motion, beat", acm(0x0e, 2) + beat, [2, 0], false),
            ("beat, motion", beat + acm(0x0e, 2), [0, 2], false),
            ("one sample, beat", acm(0x08, 1) + beat, [1, 0], false),
            ("one sample whose length byte says less", acm(0x06, 1) + beat, [1, 0], false),
            ("open_oura's length byte", acm(0x0c, 2) + beat + acm(0x0c, 2), [2, 0, 2], false),
            ("two motion frames", acm(0x0e, 2) + acm(0x0e, 2), [2, 2], false),
            ("one sample twice", acm(0x08, 1) + acm(0x08, 1), [1, 1], false),
            ("cut after one sample", beat + acm(0x0e, 2).dropLast(3), [0, 1], true),
            ("cut in the first sample", beat + acm(0x0e, 2).prefix(9), [0], true),
            ("a cut beat", acm(0x0e, 2) + beat.dropLast(), [2], true),
            ("an unknown tag", unknown + acm(0x0e, 2) + unknown + beat, [0, 2, 0, 0], false),
        ]
        for (name, bytes, kinds, partial) in rows {
            let read = LiveParse.frames(bytes)
            XCTAssertEqual(read.frames.map { LiveParse.acm($0)?.samples.count ?? 0 }, kinds, name)
            XCTAssertEqual(read.partial, partial, name)
            for case let motion? in read.frames.map({ LiveParse.acm($0) }) {
                XCTAssertEqual([motion.rate, motion.seq], [0x32, 7], name)
                XCTAssertEqual(motion.samples, Array([AcmSample(x: 1, y: 2, z: 3), AcmSample(x: 4, y: 5, z: 6)].prefix(motion.samples.count)), name)
            }
            XCTAssertEqual(read.frames.compactMap { LiveParse.beat($0) }.count, kinds.contains(0) ? 1 : 0, name)
        }
    }

    /// The 0x80 decoding against the backend's own (backend/src/ring/layouts.py `_decode_beats`, derive.py
    /// `_plausible_beat`) for every two-byte beat. Needs the backend's Python, as CodecWireCrossCheckTests.
    func testPushedBeatsMatchTheBackendForEveryPair() throws {
        guard let python = CodecWireCrossCheckTests.python() else {
            throw XCTSkip("set RINGCORE_PYTHON to the backend's Python to run the cross-check")
        }
        let body = (0 ..< 65_536).flatMap { [UInt8($0 >> 8), UInt8($0 & 0xff)] }
        let script = """
        import sys
        sys.path.insert(0, sys.argv[1])
        from backend.src.ring.layouts import _decode_beats
        from backend.src.ring.derive import _plausible_beat
        body = bytes.fromhex(sys.stdin.read().strip())
        print("".join("%d,%d;" % (ibi, 1 if _plausible_beat(ibi, q) else 0) for ibi, q in _decode_beats(body).beats))
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-I", "-B", "-c", script, CodecWireCrossCheckTests.repo.path]
        let input = Pipe(), output = Pipe()
        (process.standardInput, process.standardOutput) = (input, output)
        try process.run()
        input.fileHandleForWriting.write(Data(hexString(body).utf8))
        input.fileHandleForWriting.closeFile()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let backend = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let swift = LiveParse.pushedBeats([0, 0, 0, 0] + body).map { "\($0.ibiMs),\($0.valid ? 1 : 0);" }.joined()
        XCTAssertEqual(swift.count, backend.count)
        XCTAssertTrue(swift == backend, "the Swift and backend decodings differ")
        XCTAssertTrue(backend.contains("857,1;"), "the check is not vacuous")
    }
}

final class LiveSessionTests: XCTestCase {
    private func index(_ frame: [UInt8], in writes: [[UInt8]], after start: Int = 0) -> Int? {
        writes.indices.first { $0 >= start && writes[$0] == frame }
    }

    func testMotionStreamsRearmsAndStopsAtItsTimeLimit() {
        let w = DrainWorld()
        let events = LiveEvents()
        XCTAssertEqual(LiveSession.motionLimitMs, 1_800_000, "GEST-6: 30 minutes by itself")
        let summary = w.runLive(w.live(), .motion, events: events, limitMs: 120_000)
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
        XCTAssertEqual(Array(w.ring.writes[2...]), [hrStart, subscribe, unsubscribe, off, restore])
        XCTAssertFalse(w.ring.heartRateLive, "AUTOMATIC again")
        XCTAssertFalse(w.ring.subscribed, "the subscription back to 0")
        XCTAssertEqual(w.log.count(containing: "ble: live heart rate: 300 s, ended: time limit; start status 00, valid share 1.0, jump share 0.0, subscription status 00, "
                                   + "tags 2f23 few, 2f27 few, 2f28 hundreds, 2f28 ring 5 valid share 0.0, beats from 2f28; off acked, restore status 00, "
                                   + "unsubscribe status 00"), 1,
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

    func testNoValidBeatFor40SecondsEndsAndRestores() {
        let w = DrainWorld()
        w.ring.liveHeartRateMode = .beats(ibiMs: 857, validity: 2, everyMs: 857)
        let summary = w.runLive(w.live(), .heartRate)
        XCTAssertEqual(summary.end, .noBeats)
        XCTAssertEqual(summary.durationMs, 40_000, "LIVE-2: 40 s")
        XCTAssertEqual(summary.validBeats, 0)
        XCTAssertEqual(summary.beats, 40_000 / 857)
        XCTAssertEqual(Array(w.ring.writes[2...]), [hrStart, subscribe, unsubscribe, off, restore])
        XCTAssertFalse(w.ring.heartRateLive)
    }

    func testARefusedStartStopsAndStillRestores() {
        for mode in [SimRing.LiveHeartRateMode.status(0x01), .refuse(0x03)] {
            let w = DrainWorld()
            w.ring.liveHeartRateMode = mode
            let summary = w.runLive(w.live(), .heartRate)
            XCTAssertEqual(summary.end, .refused, "\(mode)")
            XCTAssertTrue(summary.refused)
            XCTAssertEqual(Array(w.ring.writes[2...]), [hrStart, unsubscribe, off, restore], "\(mode): no subscription; its 0 all the same")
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

    // MARK: GEST-6: heart rate and motion on one link

    /// Both arrive: the heart rate starts, motion is asked for once the subscription is answered and again every 45 s, both
    /// kinds of frames reach the app, and the stop undoes both.
    func testBothStreamsRunOnOneLink() {
        let w = DrainWorld()
        let events = LiveEvents()
        let summary = w.runLive(w.live(), .both, events: events, limitMs: 100_000)
        XCTAssertEqual(summary.end, .timeLimit)
        XCTAssertEqual(Array(w.ring.writes[2...]), [hrStart, subscribe, acmStart, acmStart, acmStart, unsubscribe, off, restore])
        XCTAssertLessThan(w.ring.writeTimes[4] - w.ring.writeTimes[2], 1_000, "motion does not wait for a beat")
        XCTAssertEqual(w.ring.writeTimes[5] - w.ring.writeTimes[4], 45_000)
        XCTAssertTrue(events.events.contains { if case .motion = $0 { return true } else { return false } })
        XCTAssertTrue(events.events.contains(.beat(LiveBeat(ibiMs: 857, valid: true))))
        XCTAssertNil(summary.gone)
        XCTAssertFalse(w.ring.heartRateLive || w.ring.subscribed || w.ring.acmUntilMs != nil, "both off")
        XCTAssertNil(w.ringState.liveCleanup)
        XCTAssertEqual(summary.line(), "live heart rate and motion: 100 s, ended: time limit; arrived: both; rate byte 50, "
                       + "\(summary.acmFrames) frames, \(2 * summary.acmFrames) samples, 0 seq jumps; start status 00, valid share 1.0, jump share 0.0, "
                       + "subscription status 00, tags 07 few, 2f23 few, 2f27 few, 2f28 hundreds, 2f28 ring 5 valid share 0.0, beats from 2f28; "
                       + "off acked, restore status 00, unsubscribe status 00")
        XCTAssertGreaterThan(summary.acmFrames, 2_400)
        let long = DrainWorld()
        XCTAssertEqual(long.runLive(long.live(), .both).durationMs, LiveSession.motionLimitMs, "neither is taken for silent in 30 minutes")
    }

    /// One stream refused, silent or stopping: the session ends as `.oneStream` in time, says which, and undoes both.
    func testAMissingStreamEndsBothAndSaysWhich() {
        struct Row {
            let gone: String, arrived: String, byMs: ClosedRange<UInt64>, set: (SimRing) -> Void
            var laterMs: UInt64 = 0, later: (SimRing) -> Void = { _ in }
        }
        let rows = [
            Row(gone: "motion refused, status 02", arrived: "heart rate only", byMs: 5_000 ... 6_000, set: { $0.acmReply = [0x07, 0x01, 0x02] }),
            Row(gone: "motion refused, status 02", arrived: "neither", byMs: 5_000 ... 6_000, set: { ($0.acmReply, $0.beatsPaused) = ([0x07, 0x01, 0x02], true) }),
            Row(gone: "motion refused, status 01", arrived: "neither", byMs: 0 ... 500, set: { $0.acmReply = [0x2f, 0x02, 0x2f, 0x01] }),
            Row(gone: "motion silent", arrived: "heart rate only", byMs: 5_000 ... 6_000, set: { $0.acmPaused = true }),
            Row(gone: "motion silent", arrived: "heart rate only", byMs: 15_000 ... 16_000, set: { ($0.acmPaused, $0.beatsPaused) = (true, true) },
                laterMs: 12_000, later: { $0.beatsPaused = false }),
            Row(gone: "motion stopped", arrived: "both", byMs: 25_000 ... 31_000, set: { _ in }, laterMs: 20_000, later: { $0.acmPaused = true }),
            Row(gone: "heart rate silent", arrived: "motion only", byMs: 40_000 ... 43_000, set: { $0.beatsPaused = true }),
            Row(gone: "heart rate refused, status 01", arrived: "neither", byMs: 0 ... 500, set: { $0.liveHeartRateMode = .status(0x01) }),
            Row(gone: "heart rate refused, status 03", arrived: "neither", byMs: 0 ... 500, set: { $0.liveHeartRateMode = .refuse(0x03) }),
        ]
        for row in rows {
            let w = DrainWorld()
            row.set(w.ring)
            let box = ResultBox<LiveSummary>()
            w.spawnLive(w.live(), .both, into: box)
            if row.laterMs > 0 {
                w.sim.runUntil(ms: DrainWorld.start + row.laterMs)
                XCTAssertNil(box.value, row.gone)
                row.later(w.ring)
            }
            w.sim.runUntil(ms: DrainWorld.start + 120_000)
            guard let summary = box.value else { XCTFail("\(row.gone): never ended"); continue }
            XCTAssertEqual(summary.end, .oneStream, row.gone)
            XCTAssertEqual(summary.gone, row.gone)
            XCTAssertEqual(summary.refused, row.gone.contains("refused"), row.gone)
            if row.gone == "heart rate silent" {
                XCTAssertGreaterThan(summary.acmFrames, 900, "motion streams all the while: only the heart rate is waited for")
            }
            XCTAssertTrue(row.byMs.contains(summary.durationMs), "\(row.gone): \(summary.durationMs) ms")
            XCTAssertTrue(summary.line().contains(" s, ended: one stream only; arrived: \(row.arrived), \(row.gone); "), summary.line())
            XCTAssertEqual(Array(w.ring.writes.suffix(3)), [unsubscribe, off, restore], row.gone)
            XCTAssertFalse(w.ring.heartRateLive || w.ring.subscribed || w.ring.acmUntilMs != nil, "\(row.gone): both off")
            XCTAssertNil(w.ringState.liveCleanup, row.gone)
            XCTAssertNil(w.state.syncLatch, "a live refusal never latches the sync")
        }
    }

    /// Nothing at all says nothing about sending both, from the start or later on: another end, which names no stream.
    func testBothSilentIsNotAMissingStream() {
        for (after, arrived, byMs) in [(UInt64(0), "neither", UInt64(40_000) ... 41_000), (20_000, "both", 30_000 ... 33_000)] {
            let w = DrainWorld()
            let box = ResultBox<LiveSummary>()
            if after == 0 { (w.ring.acmPaused, w.ring.beatsPaused) = (true, true) }
            w.spawnLive(w.live(), .both, into: box)
            w.sim.runUntil(ms: DrainWorld.start + after)
            (w.ring.acmPaused, w.ring.beatsPaused) = (true, true)
            w.sim.runUntil(ms: DrainWorld.start + 120_000)
            guard let summary = box.value else { XCTFail("\(arrived): never ended"); continue }
            XCTAssertEqual(summary.end, .bothSilent, arrived)
            XCTAssertTrue(byMs.contains(summary.durationMs), "\(arrived): \(summary.durationMs) ms")
            XCTAssertTrue(summary.line().contains(" s, ended: both silent; arrived: \(arrived); "), summary.line())
            XCTAssertFalse(summary.refused)
            XCTAssertEqual(Array(w.ring.writes.suffix(3)), [unsubscribe, off, restore], arrived)
            XCTAssertNil(w.ringState.liveCleanup)
        }
    }

    /// Once both came, beats that stop (the ring is off the finger) leave the session running, "No reading" shows, and they
    /// come back; the line says so.
    func testBeatsThatStopLaterDoNotEndBoth() {
        for back in [false, true] {
            let w = DrainWorld(), events = LiveEvents()
            let box = ResultBox<LiveSummary>()
            let live = w.live()
            w.spawnLive(live, .both, into: box, events: events)
            w.sim.runUntil(ms: DrainWorld.start + 20_000)
            w.ring.beatsPaused = true
            w.sim.runUntil(ms: DrainWorld.start + 200_000)
            XCTAssertNil(box.value)
            XCTAssertTrue(events.events.contains(.beatsStopped))
            let beats = events.events.filter { if case .beat = $0 { return true } else { return false } }.count
            w.ring.beatsPaused = !back
            w.sim.runUntil(ms: DrainWorld.start + 220_000)
            let after = events.events.filter { if case .beat = $0 { return true } else { return false } }.count
            XCTAssertEqual(after > beats, back)
            live.stop()
            w.sim.runUntil(ms: DrainWorld.start + 230_000)
            XCTAssertEqual(box.value?.end, .stopped)
            let gone = "arrived: both, heart rate stopped" + (back ? " and came back; " : "; ")
            XCTAssertTrue(box.value?.line().contains(gone) == true, box.value?.line() ?? "")
        }
    }

    /// Both in one notification, in any order: each beat and each sample is read, and no sample is made of a beat's bytes.
    func testBothInOneNotificationAreBothRead() {
        let one: ([UInt8]) -> [UInt8] = { [0x33, 0x08] + $0[2 ..< 10] }
        let packings: [(String, Int, ([UInt8], [UInt8]) -> [UInt8])] = [
            ("motion, beat", 2, { $0 + $1 }), ("beat, motion", 2, { $1 + $0 }), ("one sample, beat", 1, { one($0) + $1 }),
        ]
        for (name, samples, pack) in packings {
            let w = DrainWorld(), events = LiveEvents()
            w.ring.packBoth = pack
            let summary = w.runLive(w.live(), .both, events: events, limitMs: 60_000)
            XCTAssertEqual(summary.end, .timeLimit, name)
            XCTAssertNil(summary.gone, name)
            XCTAssertGreaterThan(summary.acmFrames, 1_400, name)
            XCTAssertEqual(summary.beats, summary.acmFrames, name)
            let sent = [AcmSample(x: 16, y: 32, z: 1000), AcmSample(x: 17, y: 33, z: 1001)].prefix(samples)
            for case .motion(let read) in events.events where read != Array(sent) { return XCTFail("\(name): \(read)") }
        }
    }

    /// A stop's reply behind an accelerometer frame in one notification is read, whatever that frame's length byte says:
    /// no wait for a reply that came, and no "no reply" in the line.
    func testAStopsReplyBehindMotionIsRead() {
        for length: UInt8 in [0x0e, 0x0c] {
            let w = DrainWorld()
            (w.ring.acmLengthByte, w.ring.stopRepliesBehindMotion) = (length, true)
            let summary = w.runLive(w.live(), .both, limitMs: 10_000)
            XCTAssertTrue(summary.line().hasSuffix("; off acked, restore status 00, unsubscribe status 00"), "\(length): \(summary.line())")
            XCTAssertEqual(Array(w.ring.writes.suffix(3)), [unsubscribe, off, restore])
            let times = w.ring.writeTimes.suffix(3)
            XCTAssertLessThan(times.last! - times.first!, 500, "\(length)")
        }
        // Only a notification that holds motion is read the live way: any other goes through the frame parser, as before.
        let reply: [UInt8] = [0x07, 0x01, 0x00], beat: [UInt8] = [0x2f, 0x08, 0x28, 0x02, 0x00, 0x02, 0x00, 0x00, 0x59, 0x13]
        XCTAssertNil(LiveParse.withMotion(reply))
        XCTAssertNil(LiveParse.withMotion(beat + reply))
        XCTAssertEqual(LiveParse.withMotion(beat + [0x33, 0x0c, 0x32, 1] + [UInt8](repeating: 0, count: 12) + reply)?.map(\.tag), [0x2f, 0x33, 0x07])
    }

    /// A pause shorter than two looks with no beat either (a weak link), and beats that are all invalid (the hand moves),
    /// are not a missing stream.
    func testAShortPauseOrInvalidBeatsKeepBoth() {
        let w = DrainWorld()
        let box = ResultBox<LiveSummary>()
        let live = w.live()
        w.spawnLive(live, .both, into: box)
        w.sim.runUntil(ms: DrainWorld.start + 20_000)
        (w.ring.acmPaused, w.ring.beatsPaused) = (true, true)
        w.sim.runUntil(ms: DrainWorld.start + 26_000)
        (w.ring.acmPaused, w.ring.beatsPaused) = (false, false)
        w.sim.runUntil(ms: DrainWorld.start + 90_000)
        XCTAssertNil(box.value)
        live.stop()
        w.sim.runUntil(ms: DrainWorld.start + 95_000)
        XCTAssertEqual(box.value?.end, .stopped)
        let v = DrainWorld()
        v.ring.liveHeartRateMode = .beats(ibiMs: 857, validity: 2, everyMs: 857)
        XCTAssertEqual(v.runLive(v.live(), .both, limitMs: 120_000).end, .timeLimit)
    }

    /// The heart rate's replies missing do not hold motion back: it is asked for 2 s after the start.
    func testMotionIsAskedForWithoutTheSubscriptionsReply() {
        let w = DrainWorld()
        w.ring.subscriptionReply = nil
        let summary = w.runLive(w.live(), .both, limitMs: 10_000)
        XCTAssertEqual(summary.end, .timeLimit)
        XCTAssertEqual(Array(w.ring.writes[2 ... 4]), [hrStart, subscribe, acmStart])
        XCTAssertEqual(w.ring.writeTimes[4] - w.ring.writeTimes[2], 2_000)
        XCTAssertEqual(w.ring.writes.filter { $0 == acmStart }.count, 1)
    }

    /// Motion alone that never comes, or stops, ends too: a 30-minute session is not left silent.
    func testMotionAloneThatIsSilentEnds() {
        let w = DrainWorld()
        w.ring.acmPaused = true
        let silent = w.runLive(w.live(), .motion)
        XCTAssertEqual([silent.end], [.noMotion])
        XCTAssertEqual(silent.durationMs, 5_000)
        XCTAssertEqual(Array(w.ring.writes.suffix(2)), [off, restore])
        let v = DrainWorld()
        let box = ResultBox<LiveSummary>()
        v.spawnLive(v.live(), .motion, into: box)
        v.sim.runUntil(ms: DrainWorld.start + 20_000)
        v.ring.acmPaused = true
        v.sim.runUntil(ms: DrainWorld.start + 60_000)
        XCTAssertEqual(box.value?.end, .motionStopped)
    }

    /// A lost link leaves the heart rate's cleanup, which undoes both.
    func testALostLinkOfBothIsCleanedUp() {
        let v = DrainWorld()
        let lost = ResultBox<LiveSummary>(), cleaned = ResultBox<LiveSummary?>()
        v.spawnLive(v.live(), .both, into: lost)
        v.sim.runUntil(ms: DrainWorld.start + 10_000)
        v.ring.dropLink()
        v.sim.runUntil(ms: DrainWorld.start + 15_000)
        XCTAssertEqual(lost.value?.end, .linkLost)
        XCTAssertEqual(v.ringState.liveCleanup, "heart rate")
        let next = v.live()
        v.sim.spawn { cleaned.set(await next.cleanUp()) }
        v.sim.runUntil(ms: DrainWorld.start + 25_000)
        XCTAssertEqual(cleaned.value??.end, .stopped)
        XCTAssertEqual(Array(v.ring.writes.suffix(3)), [unsubscribe, off, restore])
        XCTAssertNil(v.ringState.liveCleanup)
        XCTAssertFalse(v.ring.heartRateLive || v.ring.subscribed)
    }

    /// GEST-1: lost frames give one gap, just before the samples that follow it.
    func testLostFramesAreAGapBeforeTheNextSamples() {
        let w = DrainWorld()
        let live = w.live(), events = LiveEvents()
        let box = ResultBox<LiveSummary>()
        w.spawnLive(live, .motion, into: box, events: events)
        w.sim.runUntil(ms: DrainWorld.start + 10_000)
        XCTAssertFalse(events.events.contains(.motionGap))
        let before = events.events.count
        w.ring.acmLost = 3
        w.sim.runUntil(ms: DrainWorld.start + 11_000)
        XCTAssertEqual(events.events.firstIndex(of: .motionGap), before)
        XCTAssertEqual(events.events.filter { $0 == .motionGap }.count, 1)
        live.stop()
        w.sim.runUntil(ms: DrainWorld.start + 20_000)
        XCTAssertEqual(box.value?.seqJumps, 1)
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
        for kind in [LiveKind.motion, .heartRate, .both] {
            let w = DrainWorld()
            w.ring.add(5)
            let box = ResultBox<LiveSummary>()
            w.spawnLive(w.live(), kind, into: box)
            w.sim.runUntil(ms: DrainWorld.start + 10_000)
            let liveWrites = w.ring.writes.count
            XCTAssertEqual(w.session(), .ok, "\(kind)")
            XCTAssertEqual(box.value?.end, .sync, "\(kind)")
            let writes = w.ring.writes
            let stops = kind.hasHeartRate ? [unsubscribe, off, restore] : [off, restore]
            XCTAssertEqual(Array(writes[liveWrites ..< liveWrites + stops.count + 1]), stops + [[0x2f, 0x01, 0x2b]],
                           "\(kind): (the subscription's 0,) OFF and the restore, then the drain's nonce")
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

    /// LIVE-5: the sync log tells a connect that ran out of time (30 s) from one that failed at once; the owner's card
    /// says the same for both (`connectFailed`).
    func testTheLineTellsATimedOutConnectFromAFailedOne() {
        for (mode, words, ms) in [(SimRing.ConnectMode.hang, "connect timed out", UInt64(30_000)), (.fail, "connect failed", 0)] {
            let w = DrainWorld()
            let box = ResultBox<LiveSummary>()
            w.ring.connectMode = mode
            let before = w.phone.nowMs()
            w.spawnLive(w.live(), .heartRate, into: box)
            w.sim.runUntil(ms: DrainWorld.start + 60_000)
            XCTAssertEqual(box.value?.end, .connectFailed, words)
            XCTAssertEqual(w.log.count(containing: "live heart rate: 0 s, ended: \(words);"), 1, w.log.lines.joined(separator: "\n"))
            XCTAssertEqual(w.log.count(containing: "ended: connect"), 1, "\(words): one line")
            if case .hang = mode { XCTAssertGreaterThanOrEqual(w.phone.nowMs() - before, ms) }
        }
        var cleanup = LiveSummary(kind: .motion, end: .connectFailed)
        cleanup.cleanup = true
        cleanup.failure = .error(reason: "connect timed out")
        XCTAssertEqual(cleanup.line(), "live motion cleanup: ended: connect timed out")
    }

    /// LIVE-5: a sync due while live holds the ring (the app in front, live always on) takes it at once: the gate's
    /// `yieldLive` stops live as a drain would, with its OFF and restore, and nothing when no live session runs.
    func testASyncDueWhileLiveRunsTakesTheRing() {
        for kind in [LiveKind.motion, .heartRate, .both] {
            let w = DrainWorld()
            w.gate.yieldLive(serial: w.serial)   // none runs: nothing
            let box = ResultBox<LiveSummary>()
            w.spawnLive(w.live(), kind, into: box)
            w.sim.runUntil(ms: DrainWorld.start + 10_000)
            XCTAssertTrue(w.gate.sessionRunning(serial: w.serial), "\(kind)")
            let before = w.ring.writes.count
            w.gate.yieldLive(serial: w.serial)
            w.sim.runUntil(ms: DrainWorld.start + 20_000)
            XCTAssertEqual(box.value?.end, .sync, "\(kind)")
            let stops = kind.hasHeartRate ? [unsubscribe, off, restore] : [off, restore]
            XCTAssertEqual(Array(w.ring.writes[before...]), stops, "\(kind): (the subscription's 0,) OFF and the restore")
            XCTAssertFalse(w.gate.sessionRunning(serial: w.serial), "\(kind): the slot is free for the drain")
            XCTAssertEqual(w.log.count(containing: "ended: a sync needed the ring"), 1)
        }
    }

    /// LIVE-2, the owner's Ring 5 as open_oura saw one: beats come only once subscribed, as 0x80 frames. The subscription
    /// is written after the start's 00 reply, and set back to 0 before OFF and the restore.
    func testARing5SendsBeatsOnceSubscribed() {
        let w = DrainWorld()
        w.ring.liveHeartRateMode = .ring5(ibiMs: 857, quality: 1, everyMs: 857)
        let events = LiveEvents()
        let summary = w.runLive(w.live(), .heartRate, events: events, limitMs: 30_000)
        XCTAssertEqual(summary.end, .timeLimit)
        XCTAssertEqual(Array(w.ring.writes[2...]), [hrStart, subscribe, unsubscribe, off, restore])
        XCTAssertGreaterThan(w.ring.writeTimes[3], w.ring.writeTimes[2], "the subscription after the start's reply")
        XCTAssertEqual(events.events.first, .beat(LiveBeat(ibiMs: 857, valid: true)))
        XCTAssertGreaterThan(summary.validBeats, 30)
        XCTAssertEqual(summary.validBeats, summary.beats)
        XCTAssertEqual(summary.beatSources, ["80"])
        XCTAssertFalse(w.ring.subscribed)
        XCTAssertEqual(w.log.count(containing: "ble: live heart rate: 30 s, ended: time limit; start status 00, valid share 1.0, jump share 0.0, subscription status 00, "
                                   + "tags 2f23 few, 2f27 few, 80 tens, 2f28 ring 5 valid share none, beats from 80; off acked, restore status 00, "
                                   + "unsubscribe status 00"), 1, w.log.lines.joined(separator: "\n"))
        // Without a reply to the subscription the session goes on, and says so.
        let v = DrainWorld()
        v.ring.liveHeartRateMode = .ring5(ibiMs: 857, quality: 1, everyMs: 857)
        v.ring.subscriptionReply = nil
        let quiet = v.runLive(v.live(), .heartRate, limitMs: 5_000)
        XCTAssertEqual([quiet.subscribeStatus, quiet.unsubscribeStatus], ["no reply", "no reply"])
        XCTAssertEqual([quiet.offAcked, quiet.restoreWritten], [true, true], "OFF and the restore follow all the same")
        XCTAssertTrue(quiet.validBeats > 0, "the sim pushes once subscribed, reply or not")
    }

    /// LIVE-2: a beat in the same notification as the start's `2f .. 23` reply, after it, is read (it was skipped).
    func testABeatPackedAfterTheStartReplyIsRead() {
        let w = DrainWorld()
        w.ring.liveHeartRateMode = .beats(ibiMs: 857, validity: 1, everyMs: 600_000)   // the packed beat only
        w.ring.packBeatWithReply = true
        let events = LiveEvents()
        let summary = w.runLive(w.live(), .heartRate, events: events, limitMs: 3_000)
        XCTAssertEqual(summary.startStatus, "00")
        XCTAssertEqual(events.events, [.beat(LiveBeat(ibiMs: 857, valid: true))])
        XCTAssertEqual([summary.beats, summary.validBeats, summary.words28, summary.plausible28], [1, 1, 1, 0])
        XCTAssertEqual(summary.beatSources, ["2f28"])
        XCTAssertEqual(summary.tags, ["2f23": 1, "2f28": 1, "2f27": 1])
    }

    /// LIVE-2: motion is read as before, also from notifications whose length byte does not fit their size (open_oura's
    /// Ring 5 vector: 0x0c for 14 bytes): the same counts and line for both.
    func testMotionIsUnchangedForRealShapedNotifications() {
        var lines: [String] = []
        for length: UInt8 in [0x0e, 0x0c] {
            let w = DrainWorld()
            w.ring.acmLengthByte = length
            let events = LiveEvents()
            let summary = w.runLive(w.live(), .motion, events: events, limitMs: 10_000)
            XCTAssertEqual(summary.acmFrames, 10_000 / 40 - 1, "\(length)")
            XCTAssertEqual(summary.acmSamples, 2 * summary.acmFrames)
            XCTAssertEqual(events.events.first, .motion([AcmSample(x: 16, y: 32, z: 1000), AcmSample(x: 17, y: 33, z: 1001)]))
            XCTAssertEqual(Array(w.ring.writes[2...]), [acmStart, off, restore], "no subscription for motion")
            lines.append(summary.line())
        }
        XCTAssertEqual(lines[0], lines[1])
        XCTAssertEqual(lines[0], "live motion: 10 s, ended: time limit; rate byte 50, 249 frames, 498 samples, 0 seq jumps; off acked, restore status 00")
    }

    /// Audit 0e01d08d, major 1: a heart rate session that lost its link leaves the subscription on and "heart rate" set.
    /// A motion session before any drain keeps that flag, and its stop writes the subscription's 0 before OFF and the
    /// restore; only then is the flag cleared.
    func testAMotionSessionUndoesALostHeartRateSubscription() {
        let w = DrainWorld()
        w.ring.liveHeartRateMode = .ring5(ibiMs: 857, quality: 1, everyMs: 857)
        let lost = ResultBox<LiveSummary>()
        w.spawnLive(w.live(), .heartRate, into: lost)
        w.sim.runUntil(ms: DrainWorld.start + 10_000)
        w.ring.dropLink()
        w.sim.runUntil(ms: DrainWorld.start + 15_000)
        XCTAssertEqual(lost.value?.end, .linkLost)
        XCTAssertTrue(w.ring.subscribed)
        XCTAssertEqual(w.ringState.liveCleanup, "heart rate")
        let before = w.ring.writes.count
        let live = w.live()
        let motion = ResultBox<LiveSummary>()
        w.spawnLive(live, .motion, into: motion)
        w.sim.runUntil(ms: DrainWorld.start + 20_000)
        XCTAssertEqual(w.ringState.liveCleanup, "heart rate", "not replaced by motion")
        live.stop()
        w.sim.runUntil(ms: DrainWorld.start + 25_000)
        XCTAssertEqual(motion.value?.end, .stopped)
        XCTAssertEqual(Array(w.ring.writes[(before + 2)...]), [acmStart, unsubscribe, off, restore])
        XCTAssertFalse(w.ring.subscribed)
        XCTAssertNil(w.ringState.liveCleanup, "cleared once the 0 was written")
        XCTAssertEqual(motion.value?.unsubscribeStatus, "00")
        XCTAssertEqual(w.ring.refusedWrites.count, 0)
    }

    /// Audit 0e01d08d, major 1: that motion session's subscription 0 lost to a link error sends nothing more and keeps
    /// "heart rate".
    func testAMotionSessionWhoseUnsubscribeFailsKeepsTheHeartRateFlag() {
        let w = DrainWorld()
        w.setRing { $0.liveCleanup = "heart rate" }
        w.ring.failWrite = w.ring.writeCalls + 4   // nonce, AUTH, the accelerometer, then the subscription's 0
        let live = w.live()
        let motion = ResultBox<LiveSummary>()
        w.spawnLive(live, .motion, into: motion)
        w.sim.runUntil(ms: DrainWorld.start + 5_000)
        live.stop()
        w.sim.runUntil(ms: DrainWorld.start + 10_000)
        XCTAssertEqual(motion.value?.unsubscribeStatus, "not sent")
        XCTAssertEqual(Array(w.ring.writes.suffix(2)), [acmStart, unsubscribe])
        XCTAssertEqual(w.ringState.liveCleanup, "heart rate")
    }

    /// Audit 0e01d08d, nit 2: a `2f .. 27` reply of another id is not taken for the subscription 0's.
    func testTheUnsubscribeTakesOnlyItsOwnReply() {
        let w = DrainWorld()
        w.ring.liveHeartRateMode = .ring5(ibiMs: 857, quality: 1, everyMs: 857)
        w.ring.subscriptionReplyId = 0x05
        let summary = w.runLive(w.live(), .heartRate, limitMs: 5_000)
        XCTAssertEqual(summary.unsubscribeStatus, "no reply")
        XCTAssertEqual([summary.offAcked, summary.restoreWritten], [true, true])
    }

    /// Audit 0e01d08d, nit 5: once a valid 0x80 beat came, `2f .. 28` beats are counted but not shown.
    func testPushedBeatsSilenceThe2f28Beats() {
        let w = DrainWorld()
        w.ring.liveHeartRateMode = .ring5(ibiMs: 857, quality: 1, everyMs: 857)
        w.ring.ring5Also28 = (ibiMs: 500, everyMs: 600)
        let events = LiveEvents()
        let summary = w.runLive(w.live(), .heartRate, events: events, limitMs: 10_000)
        let shown = events.events
        let first80 = shown.firstIndex(of: .beat(LiveBeat(ibiMs: 857, valid: true)))!
        XCTAssertGreaterThan(first80, 0, "a 2f28 beat before the first 0x80 one is shown")
        XCTAssertFalse(shown[first80...].contains(.beat(LiveBeat(ibiMs: 500, valid: true))))
        XCTAssertGreaterThan(summary.words28, 10, "still counted")
        XCTAssertEqual(summary.jumps, 1, "500 to 857, both shown; the hidden ones are in no pair")
        XCTAssertEqual(summary.beatSources, ["80", "2f28"])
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

    /// A link lost mid-session sends no stop: `live_cleanup` stays set and the ring is due now. The next drain first runs
    /// the cleanup in its own connection (authentication, OFF, restore, no start), which clears the flag; then its own
    /// session, whose first write after AUTH is the restore, as in every drain session.
    func testALinkLostMidSessionIsCleanedUpByTheNextDrain() {
        let w = DrainWorld()
        w.ring.add(5)
        w.setRing { $0.nextAttemptMs = DrainWorld.start + 3_600_000 }
        let box = ResultBox<LiveSummary>()
        w.spawnLive(w.live(), .heartRate, into: box)
        w.sim.runUntil(ms: DrainWorld.start + 10_000)
        XCTAssertTrue(w.ring.heartRateLive)
        XCTAssertEqual(w.ringState.liveCleanup, "heart rate", "written before the start")
        w.ring.dropLink()
        w.sim.runUntil(ms: DrainWorld.start + 15_000)
        XCTAssertEqual(box.value?.end, .linkLost)
        XCTAssertEqual(box.value?.restoreStatus, nil)
        XCTAssertTrue(w.ring.heartRateLive, "left live by the lost link")
        XCTAssertEqual(w.ringState.liveCleanup, "heart rate", "kept: no OFF, no restore")
        XCTAssertTrue(Schedule.due(w.state, serial: w.serial, nowMs: w.phone.nowMs()), "due now")
        let before = w.ring.writes.count
        XCTAssertEqual(w.session(), .ok)
        let writes = Array(w.ring.writes[before...])
        XCTAssertEqual(writes[0], [0x2f, 0x01, 0x2b])
        XCTAssertEqual(Array(writes[2 ..< 6]), [unsubscribe, off, restore, [0x2f, 0x01, 0x2b]],
                       "the cleanup's subscription 0, OFF and restore, then the drain's nonce")
        XCTAssertFalse(writes.contains(hrStart) || writes.contains(acmStart) || writes.contains(subscribe), "the cleanup starts nothing")
        XCTAssertEqual(writes[7], restore, "the drain's own restore right after its AUTH")
        XCTAssertFalse(w.ring.subscribed)
        XCTAssertFalse(w.ring.heartRateLive)
        XCTAssertNil(w.ringState.liveCleanup, "cleared: OFF and the restore both acked")
        XCTAssertEqual(w.log.count(containing: "ble: live heart rate cleanup: ended: stopped; off acked, restore status 00, unsubscribe status 00"), 1,
                       w.log.lines.joined(separator: "\n"))
        XCTAssertEqual(w.ring.refusedWrites.count, 0)
        for _ in 0 ..< 2 {
            w.ring.add(1)
            let next = w.ring.writes.count
            XCTAssertEqual(w.session(), .ok)
            XCTAssertEqual(w.ring.writes[next + 2], restore, "no cleanup pending: the drain alone, its restore after AUTH")
        }
        XCTAssertEqual(w.log.count(containing: "cleanup"), 1)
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

    /// Audit A, item 1: the drain's latch rules in the live authentication. Each row: the ring's behaviour, the end, the
    /// streak after, and the latch's reason (nil: no latch). No start is ever sent.
    func testTheAuthenticationLatchesAsTheDrainDoes() {
        typealias Row = (label: String, setUp: (DrainWorld) -> Void, end: LiveEnd, streak: Int, latch: String?)
        let rows: [Row] = [
            ("result 01", { $0.ring.authMode = .result(0x01) }, .authFailed, 0, "authentication refused (result 01)"),
            ("refusal for the block", { $0.ring.authMode = .refuse(0x05) }, .refused, 0, "the ring refused a command, code 05"),
            ("refusal for the nonce", { $0.ring.nonceMode = .refuse(0x05) }, .refused, 0, "the ring refused a command, code 05"),
            ("no result", { $0.ring.authMode = .silence }, .authFailed, 3, nil),
            ("link lost for the result", { $0.ring.authMode = .drop }, .linkLost, 2, nil),
            ("no result, streak 3", { $0.ring.authMode = .silence; $0.setRing { $0.authFailStreak = 3 } }, .authFailed, 6,
             "authentication failed repeatedly"),
            ("no nonce", { $0.ring.nonceMode = .silence }, .authFailed, 1, nil),
            ("a nonce of another length", { $0.ring.nonceMode = .length(9) }, .authFailed, 1, nil),
            ("ok, streak 5", { $0.setRing { $0.authFailStreak = 5 } }, .stopped, 0, nil),
        ]
        for row in rows {
            let w = DrainWorld()
            if row.label.hasPrefix("no nonce") || row.label.hasPrefix("a nonce") { w.setRing { $0.authFailStreak = 1 } }
            row.setUp(w)
            let live = w.live()
            if row.end == .stopped {
                let box = ResultBox<LiveSummary>()
                w.spawnLive(live, .motion, into: box)
                w.sim.runUntil(ms: DrainWorld.start + 5_000)
                live.stop()
                w.sim.runUntil(ms: DrainWorld.start + 10_000)
                XCTAssertEqual(box.value?.end, .stopped, row.label)
            } else {
                let summary = w.runLive(live, .motion)
                XCTAssertEqual(summary.end, row.end, row.label)
                XCTAssertFalse(summary.refused, "\(row.label): it says nothing of the streams")
                XCTAssertFalse(w.ring.writes.contains(acmStart), "\(row.label): no start")
                XCTAssertNil(w.ringState.liveCleanup, "\(row.label): no cleanup flag without a start")
            }
            XCTAssertEqual(w.ringState.authFailStreak, row.streak, row.label)
            XCTAssertEqual(w.state.syncLatch?.reason, row.latch, row.label)
            XCTAssertEqual(w.notifier.texts, row.latch.map { ["Ring sync stopped: \($0). Open the app to see why."] } ?? [], row.label)
            XCTAssertFalse(w.ring.connected, row.label)
        }
    }

    /// Audit A, nit 5: a stop while authenticating ends with the stop's reason at once, counting nothing.
    func testAStopWhileAuthenticatingEndsWithTheStop() {
        let w = DrainWorld()
        w.ring.authMode = .silence
        let live = w.live()
        let box = ResultBox<LiveSummary>()
        w.spawnLive(live, .motion, into: box)
        w.sim.runUntil(ms: DrainWorld.start + 1_000)
        XCTAssertNil(box.value)
        live.stop()
        w.sim.runUntil(ms: DrainWorld.start + 1_500)
        XCTAssertEqual(box.value?.end, .stopped)
        XCTAssertEqual(w.ringState.authFailStreak, 0)
        XCTAssertNil(w.state.syncLatch)
        XCTAssertEqual(w.log.count(containing: "ble: live motion: 0 s, ended: stopped"), 1)
    }

    /// Audit A, items 2 and 3: the flag is written before the start and cleared once OFF and the restore were written,
    /// whatever their replies (rulings on bac766b and in audit 5ac69fe3, N2); the replies are logged.
    func testTheCleanupFlagFollowsTheStop() {
        let w = DrainWorld()
        w.setRing { $0.nextAttemptMs = DrainWorld.start + 3_600_000 }
        let live = w.live()
        let box = ResultBox<LiveSummary>()
        w.spawnLive(live, .motion, into: box)
        w.sim.runUntil(ms: DrainWorld.start + 5_000)
        XCTAssertEqual(w.ringState.liveCleanup, "motion")
        live.stop()
        w.sim.runUntil(ms: DrainWorld.start + 10_000)
        XCTAssertEqual(box.value?.end, .stopped)
        XCTAssertNil(w.ringState.liveCleanup)
        XCTAssertEqual(w.ringState.nextAttemptMs, DrainWorld.start + 3_600_000, "the schedule as it was")

        let v = DrainWorld()
        v.setRing { $0.nextAttemptMs = DrainWorld.start + 3_600_000 }
        v.ring.answersOff = false
        let summary = v.runLive(v.live(), .motion, limitMs: 5_000)
        XCTAssertEqual([summary.offAcked, summary.offWritten, summary.restoreStatus == "00"], [false, true, true])
        XCTAssertNil(v.ringState.liveCleanup, "OFF written, not acked, restore 00: cleared")
        XCTAssertEqual(v.ringState.nextAttemptMs, DrainWorld.start + 3_600_000)
        XCTAssertEqual(v.log.count(containing: "off not acked, restore status 00"), 1, "the log still tells")

        let u = DrainWorld()
        u.setRing { $0.nextAttemptMs = DrainWorld.start + 3_600_000 }
        u.ring.restoreStatus = 0x01
        let refused = u.runLive(u.live(), .heartRate, limitMs: 5_000)
        XCTAssertEqual([refused.offAcked, refused.restoreStatus == "01"], [true, true])
        XCTAssertNil(u.ringState.liveCleanup, "restore written, status 01: cleared")
        XCTAssertEqual(u.ringState.nextAttemptMs, DrainWorld.start + 3_600_000)
        XCTAssertEqual(u.log.count(containing: "off acked, restore status 01"), 1, "the status is logged")
    }

    /// A killed app runs nothing at its end: the flag stays as the start wrote it; the next launch makes the ring due
    /// now, and the drain then armed runs the cleanup first.
    func testAKillMidMotionIsCleanedUpAfterTheNextLaunch() throws {
        let w = DrainWorld()
        w.ring.add(3)
        w.setRing { $0.liveCleanup = "motion"; $0.nextAttemptMs = DrainWorld.start + 3_600_000 }   // as the kill left it
        XCTAssertFalse(Schedule.due(w.state, serial: w.serial, nowMs: w.phone.nowMs()))
        try w.store.recoverAtLaunch(nowMs: w.phone.nowMs())
        XCTAssertTrue(Schedule.due(w.state, serial: w.serial, nowMs: w.phone.nowMs()), "due at the launch")
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(Array(w.ring.writes[2 ..< 4]), [off, restore])
        XCTAssertFalse(w.ring.writes.contains(acmStart))
        XCTAssertNil(w.ringState.liveCleanup)
        XCTAssertEqual(w.log.count(containing: "ble: live motion cleanup: ended: stopped; off acked, restore status 00"), 1)
        XCTAssertGreaterThan(w.ringState.nextAttemptMs, w.phone.nowMs(), "the drain's own schedule after")
    }

    /// A cleanup whose OFF and restore are written clears the flag, whatever their replies (rulings on bac766b and in
    /// audit 5ac69fe3, N2). One that fails before them (no nonce) keeps it and ends the wake as the drain would have.
    func testACleanupThatFailsBeforeOffKeepsTheFlag() {
        let t = DrainWorld()
        t.ring.add(3)
        t.ring.answersOff = false
        t.setRing { $0.liveCleanup = "motion" }
        XCTAssertEqual(t.session(), .ok)
        XCTAssertNil(t.ringState.liveCleanup, "OFF written, not acked, restore 00: cleared")
        XCTAssertEqual(t.log.count(containing: "ble: live motion cleanup: ended: stopped; off not acked, restore status 00"), 1)

        let v = DrainWorld()
        v.ring.nonceMode = .silence
        v.setRing { $0.liveCleanup = "heart rate" }
        XCTAssertEqual(v.session(), .error(reason: "no nonce"))
        XCTAssertEqual(v.ringState.liveCleanup, "heart rate")
        XCTAssertEqual(v.log.count(containing: "ble: live heart rate cleanup: ended: authentication failed"), 1)
        XCTAssertEqual(v.ring.connectCalls, 1, "the drain's own session did not run in this wake")
        XCTAssertNil(v.state.syncLatch)
    }

    /// Audit 5ac69fe3, N2: a ring that answers the restore with 01 has the flag cleared by the first cleanup; two drains
    /// in a row run one cleanup.
    func testARestoreOf01ClearsTheFlagOnce() {
        let w = DrainWorld()
        w.ring.add(3)
        w.ring.restoreStatus = 0x01
        w.setRing { $0.liveCleanup = "motion" }
        for _ in 0 ..< 2 {
            XCTAssertEqual(w.session(), .ok)
            w.ring.add(1)
        }
        XCTAssertNil(w.ringState.liveCleanup)
        XCTAssertEqual(w.log.count(containing: "cleanup"), 1, w.log.lines.joined(separator: "\n"))
        XCTAssertEqual(w.log.count(containing: "ble: live motion cleanup: ended: stopped; off acked, restore status 01"), 1)
    }

    /// Audit 5ac69fe3, N1: with the flag set, a wake whose cleanup gets no authentication result ends there, as the drain's
    /// own session would have: one connection, the streak +3 (not +6), no latch, the drain's back-off and END line. The
    /// next wake runs as usual. Also for a connect that fails.
    func testAFailedCleanupEndsTheWake() {
        let w = DrainWorld()
        w.ring.add(3)
        w.ring.authMode = .silence
        w.setRing { $0.liveCleanup = "motion"; $0.authFailStreak = 0; $0.retryStep = 0 }
        XCTAssertEqual(w.session(), .error(reason: "no authentication result"))
        XCTAssertEqual(w.ringState.authFailStreak, 3)
        XCTAssertNil(w.state.syncLatch)
        XCTAssertEqual(w.ring.connectCalls, 1)
        XCTAssertFalse(w.ring.writes.contains(off), "no OFF: the cleanup failed at its authentication")
        XCTAssertEqual(w.ringState.liveCleanup, "motion")
        XCTAssertEqual(w.ringState.retryStep, 1, "the drain's back-off")
        XCTAssertEqual(w.ringState.nextAttemptMs, w.phone.nowMs() + 60_000)
        XCTAssertEqual(w.log.count(containing: "drain: session ended: error (no authentication result)"), 1,
                       w.log.lines.joined(separator: "\n"))
        w.ring.authMode = .ok
        w.sim.runUntil(ms: w.phone.nowMs() + 60_000)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertNil(w.ringState.liveCleanup)
        XCTAssertEqual(w.ringState.authFailStreak, 0)
        XCTAssertEqual(w.ring.connectCalls, 3, "the next wake: the cleanup's connection and the drain's")

        let v = DrainWorld()
        v.ring.connectMode = .fail
        v.setRing { $0.liveCleanup = "heart rate" }
        XCTAssertEqual(v.session(), .error(reason: "connect failed"))
        XCTAssertEqual(v.ring.connectCalls, 1, "one connect wait per wake")
        XCTAssertEqual(v.ringState.retryStep, 1)
    }

    /// Delta 99e10647, item 2: OFF written and the restore timing out (written, no reply) clears the flag.
    func testARestoreTimeoutStillClearsTheFlag() {
        let w = DrainWorld()
        w.ring.add(3)
        w.ring.restoreSilent = true
        w.setRing { $0.liveCleanup = "heart rate" }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertNil(w.ringState.liveCleanup)
        XCTAssertEqual(w.log.count(containing: "ble: live heart rate cleanup: ended: stopped; off acked, restore status no reply, unsubscribe status 00"), 1,
                       w.log.lines.joined(separator: "\n"))
    }

    /// Delta 99e10647, item 1: with a drain pause, a pending cleanup changes nothing: no transport call, the drain's
    /// "latch or drain pause" skip, no back-off, the flag kept.
    func testADrainPauseSkipsTheCleanupAsTheDrain() {
        let w = DrainWorld()
        w.ring.connectMode = .fail
        w.setRing { $0.liveCleanup = "motion"; $0.retryStep = 0 }
        try! w.store.update { $0.drainPause = Pause(reason: "x", atMs: 0) }
        let next = w.ringState.nextAttemptMs
        XCTAssertEqual(w.session(), .skipped(.other))
        XCTAssertEqual(w.ring.connectCalls, 0)
        XCTAssertEqual(w.log.count(containing: "cleanup"), 0)
        XCTAssertEqual(w.log.count(containing: "skipped: latch or drain pause"), 1, w.log.lines.joined(separator: "\n"))
        XCTAssertEqual([w.ringState.retryStep, Int(w.ringState.nextAttemptMs - next)], [0, 0])
        XCTAssertEqual(w.ringState.liveCleanup, "motion")
    }

    /// Audit 5ac69fe3, N4: a cleanup the gate refuses (the wizard holds it) logs nothing; the drain's skip line says why.
    func testACleanupTheGateRefusesLogsNothing() {
        let w = DrainWorld()
        w.setRing { $0.liveCleanup = "motion" }
        w.enterPairing()
        XCTAssertEqual(w.session(), .skipped(.gateHeld))
        XCTAssertEqual(w.log.count(containing: "cleanup"), 0, w.log.lines.joined(separator: "\n"))
        XCTAssertEqual(w.log.count(containing: "drain: skipped: the wizard holds the gate"), 1)
        XCTAssertEqual(w.ring.totalCalls, 0)
        XCTAssertEqual(w.ringState.liveCleanup, "motion")
    }

    /// A ring that never acks OFF (ruling on bac766b): the first drain's cleanup clears the flag, so two drains in a row
    /// run one cleanup, not one each.
    func testARingThatNeverAcksOffCostsOneCleanupAtMost() {
        let w = DrainWorld()
        w.ring.add(3)
        w.ring.answersOff = false
        let summary = w.runLive(w.live(), .motion, limitMs: 5_000)
        XCTAssertEqual(summary.offAcked, false)
        XCTAssertNil(w.ringState.liveCleanup, "the session's own stop cleared it")
        w.setRing { $0.liveCleanup = "motion" }   // as a kill would leave it
        for _ in 0 ..< 2 {
            XCTAssertEqual(w.session(), .ok)
            w.ring.add(1)
        }
        XCTAssertEqual(w.log.count(containing: "cleanup"), 1, w.log.lines.joined(separator: "\n"))
        XCTAssertNil(w.ringState.liveCleanup)
    }

    /// No cleanup pending: the drain makes no extra connection.
    func testNoCleanupPendingMeansOneConnection() {
        let w = DrainWorld()
        w.ring.add(2)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ring.events.filter { $0 == "connect" }.count, 1)
        XCTAssertEqual(w.log.count(containing: "cleanup"), 0)
    }
}
