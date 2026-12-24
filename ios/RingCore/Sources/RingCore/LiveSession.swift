// Live streams, foreground and on demand only (LIVE-1): the live heart rate (daytime heart rate CONNECTED_LIVE: one
// inter-beat interval per beat, not raw PPG; seen from a Ring 5 on 20 Dec 2026) and the accelerometer (real-time ACM, ~50 Hz,
// verified on a Ring 5 by the ring-5-observations.md of open_oura).
//
// Exclusion: a live session takes its ring's slot in the SessionGate (`beginLive`), so no drain and no wizard uses the
// link meanwhile and the app arms no connect. A drain that finds it there stops it and waits for its end (`stopLive`,
// DrainEngine.run); `enterPairing()` stops it too. Stopping sends real-time OFF and the restore (daytime heart rate
// AUTOMATIC), each waited for, then drops the link. Each drain also sends the restore after its authentication, so a
// killed app leaves CONNECTED_LIVE on until the next sync at most; the accelerometer is asked for one minute at a time
// (re-armed every 45 s), so it stops by itself within a minute.
//
// LIVE-2 (Ring 5): after the start's reply 00 the heart rate session subscribes to the daytime heart rate's latest values
// (`2f 03 26 02 02`; open_oura saw dense beats on a Ring 5 only with it) and sets the subscription back to 0 first when it
// stops, a cleanup too. Each notification is read frame by frame; beats come from `2f .. 28` indications
// (the Gen 3/4 layout, which a Ring 5 sends too: seen 20 Dec 2026, only with the subscription) and from pushed 0x80
// frames (none seen in that session), and the evidence line names the frames seen, in buckets (few, tens, hundreds).
//
// GEST-6: `.both` runs the two on one link: the heart rate as above, then the accelerometer once the subscription is
// answered (or after 2 s). They are separate features of the ring with separate frames, but no source says whether a ring
// sends both at once (open_oura runs one at a time), so the session finds out: a stream refused, or missing while the
// other comes, ends it as `.oneStream`, the line says which, and the app goes on with one (LiveModel). Once both have come,
// beats that stop do not end it: the ring is off the finger more likely than unable. Every stop sends
// the subscription's 0, OFF and the restore.
//
// The parsers port open_oura's (crates/oura-link/src/client.rs: parse_acm_frame, parse_live_hr_frame, bpm_from_ibi),
// MIT License, Copyright (c) 2026 Thomas Marchand; the full notice is in THIRD_PARTY_NOTICES.md.

#if !RING_J_TEST
import Foundation

/// One accelerometer sample, in raw counts (about 1000 per g).
public struct AcmSample: Equatable, Sendable {
    public let x: Int16
    public let y: Int16
    public let z: Int16

    public init(x: Int16, y: Int16, z: Int16) {
        (self.x, self.y, self.z) = (x, y, z)
    }
}

/// One beat of the live heart rate: its inter-beat interval and whether the ring marked it valid.
public struct LiveBeat: Equatable, Sendable {
    public let ibiMs: Int
    /// The validity nibble is 1 and the interval lies in 300...2000 ms (open_oura's plausibility bound).
    public let valid: Bool

    public init(ibiMs: Int, valid: Bool) {
        (self.ibiMs, self.valid) = (ibiMs, valid)
    }

    public var bpm: Int? { valid ? 60_000 / ibiMs : nil }
}

public struct AcmFrame: Equatable, Sendable {
    public let rate: UInt8
    public let seq: UInt8
    public let samples: [AcmSample]
}

public enum LiveParse {
    /// An accelerometer indication `33 len rate seq x y z [x y z]`, each axis i16 LE, up to two samples. Read from the
    /// notification's own bytes as open_oura does, not by its length byte (open_oura's vector carries 0x0c for 14
    /// bytes). Nil for another tag or fewer than 10 bytes.
    public static func acm(_ n: [UInt8]) -> AcmFrame? {
        guard n.count >= 10, n[0] == 0x33 else { return nil }
        func axis(_ i: Int) -> Int16 { Int16(bitPattern: UInt16(n[i]) | UInt16(n[i + 1]) << 8) }
        func sample(_ i: Int) -> AcmSample { AcmSample(x: axis(i), y: axis(i + 2), z: axis(i + 4)) }
        return AcmFrame(rate: n[2], seq: n[3], samples: n.count >= 16 ? [sample(4), sample(10)] : [sample(4)])
    }

    /// A live heart rate notification `2f len 28 02 status state timeSince(u16) ibi(u16 LE)`: the interval is the low
    /// 12 bits in ms, the high nibble its validity (1 = valid). Nil for any other frame or fewer than 10 bytes.
    /// The Gen 3/4 layout; a Ring 5 sends it too (seen 20 Dec 2026), only with the subscription (LIVE-2).
    public static func beat(_ n: [UInt8]) -> LiveBeat? {
        guard n.count >= 10, n[0] == 0x2f, n[2] == 0x28, n[3] == 0x02 else { return nil }
        let ibi = Int(n[9] & 0x0f) << 8 | Int(n[8])
        return LiveBeat(ibiMs: ibi, valid: n[9] >> 4 == 1 && (300 ... 2000).contains(ibi))
    }

    /// `acm` of one frame of a notification.
    static func acm(_ frame: Frame) -> AcmFrame? { acm([frame.tag, 0] + frame.payload) }

    /// `beat` of one frame of a notification.
    static func beat(_ frame: Frame) -> LiveBeat? {
        beat([frame.tag, UInt8(truncatingIfNeeded: frame.payload.count)] + frame.payload)
    }

    /// LIVE-2, evidence only: whether the same `2f .. 28` word read as a Ring 5 beat (11-bit interval, 2-bit quality, as
    /// `pushedBeats`) is a valid one.
    static func ring5Plausible(_ frame: Frame) -> Bool {
        let p = frame.payload
        return ring5Beat(p[6], p[7]).valid
    }

    /// LIVE-2: the beats of a pushed 0x80 frame `80 len time(u32) [b0 b1]...`, in order: per two bytes ibi_ms =
    /// (b1 & 7) | (b0 << 3) and quality = (b1 >> 3) & 3, valid when quality is 1 and the interval 300...2000 ms. The
    /// backend's decoder exactly (backend/src/ring/layouts.py `_decode_beats`, derive.py `_plausible_beat`): an odd last
    /// byte is ignored. Empty for a body under two bytes.
    public static func pushedBeats(_ payload: [UInt8]) -> [LiveBeat] {
        let body = Array(payload.dropFirst(4))
        guard body.count >= 2 else { return [] }
        return stride(from: 0, to: body.count - 1, by: 2).map { ring5Beat(body[$0], body[$0 + 1]) }
    }

    private static func ring5Beat(_ b0: UInt8, _ b1: UInt8) -> LiveBeat {
        let ibi = Int(b1 & 0x07) | Int(b0) << 3
        return LiveBeat(ibiMs: ibi, valid: (b1 >> 3) & 0x03 == 1 && (300 ... 2000).contains(ibi))
    }

    /// GEST-6: how a stop's replies are read (`CommandSender.request`): a reply may share its notification with accelerometer
    /// frames, which `FrameParser` sizes by their length byte. Nil without one: read as every other reply.
    static let withMotion: @Sendable ([UInt8]) -> [Frame]? = { bytes in
        let read = frames(bytes).frames
        return read.contains { $0.tag == 0x33 } ? read : nil
    }

    /// LIVE-2: the whole frames of a notification, in order (a Ring 5 packs several into one), and whether bytes were
    /// left that make no whole frame. GEST-6: an accelerometer frame's size is not what its length byte says (`acm`): it is
    /// 10 bytes (one sample) for 0x08 or less, as that byte may say less than is there (0x0c for 14 bytes), else 16; one cut
    /// short after its first sample is still given, for that sample. Not `FrameParser`, which drops the whole notification
    /// for a cut-short last frame.
    static func frames(_ n: [UInt8]) -> (frames: [Frame], partial: Bool) {
        var frames: [Frame] = []
        var i = 0
        while i + 2 <= n.count {
            let motion = n[i] == 0x33
            let size = motion ? (n[i + 1] <= 0x08 ? 10 : 16) : 2 + Int(n[i + 1])
            let end = min(i + size, n.count)
            guard end == i + size || motion && end - i >= 10 else { break }
            frames.append(Frame(tag: n[i], payload: Array(n[(i + 2) ..< end])))
            if end < i + size { return (frames, true) }
            i = end
        }
        return (frames, i < n.count)
    }
}

public enum LiveKind: String, Sendable {
    case heartRate = "heart rate"
    case motion
    /// GEST-6: both on one link.
    case both = "heart rate and motion"

    public var hasMotion: Bool { self != .heartRate }
    public var hasHeartRate: Bool { self != .motion }
}

public enum LiveEvent: Equatable, Sendable {
    case motion([AcmSample])
    /// GEST-1: the sequence number jumped: samples were lost before the `motion` that follows.
    case motionGap
    case beat(LiveBeat)
    /// No valid beat for `LiveSession.staleMs` after one: the shown rate is out of date (the session goes on).
    case beatsStopped
}

/// Why a live session ended, or did not start.
public enum LiveEnd: String, CaseIterable, Equatable, Sendable {
    case stopped
    case timeLimit = "time limit"
    case noBeats = "no valid beat"
    case sync = "a sync needed the ring"
    case wizard = "ring setup needed the ring"
    case refused = "the ring refused"
    /// GEST-6: `.both` only: one of the two was refused, or did not come or stopped while the other came (`LiveSummary.gone`).
    case oneStream = "one stream only"
    /// GEST-6: `.both` only: nothing came of either, which says nothing about sending both.
    case bothSilent = "both silent"
    /// GEST-6: motion alone: no sample came, or they stopped.
    case noMotion = "no motion", motionStopped = "motion stopped"
    case linkLost = "link lost"
    case busy = "a sync or ring setup held the ring"
    case noRing = "no ring or key"
    case latched = "sync is stopped"
    case connectFailed = "connect failed"
    case authFailed = "authentication failed"
    case guardRefused = "guard refused a frame"
    /// The cleanup flag could not be written before the start, so nothing was started.
    case stateFailed = "state not saved"
}

/// What a session saw, as counts: the evidence line of the sync log (`line`). No beat or sample is
/// kept but the last valid interval, for `jumps`; it is never printed.
public struct LiveSummary: Equatable, Sendable {
    public var kind: LiveKind
    public var end: LiveEnd
    public var durationMs: UInt64 = 0
    /// The accelerometer's sample-rate bytes seen.
    public var rates: Set<UInt8> = []
    public var acmFrames = 0
    public var acmSamples = 0
    /// Frames whose sequence byte was not the previous one plus one (mod 256).
    public var seqJumps = 0
    public var beats = 0
    public var validBeats = 0
    /// LIVE-3: pairs of consecutive valid beats, and those whose intervals differ by more than 30 % of the earlier one:
    /// many for misread beats, almost none for breathing.
    public var beatPairs = 0
    public var jumps = 0
    /// GEST-6: the status byte of the ring's reply to the accelerometer's start (`07 01 xx`, or a `2f 02 2f xx` refusal), as hex.
    public var motionStatus: String?
    /// GEST-6: which stream of `.both` did not come or stopped, and how: "motion silent".
    public var gone: String?
    /// GEST-6: the ring said no to a live start, or to one of the two of `.both`: asking again gives the same answer. Not
    /// a refusal while authenticating, which says nothing of the streams.
    public var refused: Bool { failure == nil && (end == .refused || gone?.contains(" refused, ") == true) }
    /// The status byte of the ring's reply to the live heart rate start (`2f .. 23`), as hex.
    public var startStatus: String?
    public var offAcked: Bool?
    /// OFF was written (answered or timed out), acked or not. With `restoreWritten` it clears `live_cleanup`: the ring's
    /// reply to OFF is unverified (the Project Agent's ruling on bac766b).
    public var offWritten = false
    /// The restore was written (answered or not). With `offWritten` it clears `live_cleanup`, whatever the restore's
    /// status: every drain sends the restore again after its AUTH (audit 5ac69fe3, N2).
    public var restoreWritten = false
    /// The session failed at the connect or the authentication: how the drain's own session would have ended at the same
    /// step (the same reasons; a latch as `latched`). Nil once authenticated. A failed cleanup ends the drain's wake with
    /// it (audit 5ac69fe3, N1).
    public var failure: SessionOutcome?
    public var restoreStatus: String?
    /// LIVE-2: the status bytes of the replies (`2f .. 27`) to the subscription and to its 0, as hex.
    public var subscribeStatus: String?
    public var unsubscribeStatus: String?
    /// LIVE-2: the frames seen while streaming, by name (`2f` and the first payload byte, else the tag; "partial" for
    /// left bytes). The line shows buckets only.
    public var tags: [String: Int] = [:]
    /// LIVE-2: `2f .. 28` words, and those `LiveParse.ring5Plausible` finds valid.
    public var words28 = 0
    public var plausible28 = 0
    /// LIVE-2: where valid beats came from: "80" (pushed 0x80) and "2f28".
    public var beatSources: Set<String> = []
    /// A cleanup-only session (audit A): authentication, OFF and the restore, no start.
    public var cleanup = false
    /// Audit 0e01d08d, major 1: a motion session found a heart rate cleanup pending, kept that flag, and undoes the
    /// subscription in its stop.
    public var heartRatePending = false
    /// METRICS-1: a session that only switches a sensor (`switchSensor`): no stream, no cleanup.
    public var sensor: SensorSwitch?
    private var lastSeq: UInt8?
    private var lastValidMs: Int?

    public init(kind: LiveKind, end: LiveEnd) {
        (self.kind, self.end) = (kind, end)
    }

    mutating func count(_ frame: AcmFrame) {
        acmFrames += 1
        acmSamples += frame.samples.count
        rates.insert(frame.rate)
        if let lastSeq, frame.seq != lastSeq &+ 1 { seqJumps += 1 }
        lastSeq = frame.seq
    }

    /// `shown`: false for a beat the screen does not get, which is in no pair.
    mutating func count(_ beat: LiveBeat, shown: Bool = true) {
        beats += 1
        if beat.valid { validBeats += 1 }
        guard shown else { return }
        if beat.valid, let lastValidMs {
            beatPairs += 1
            if abs(beat.ibiMs - lastValidMs) * 10 > lastValidMs * 3 { jumps += 1 }
        }
        lastValidMs = beat.valid ? beat.ibiMs : nil
    }

    mutating func see(_ frame: Frame) {
        let name = frame.tag == 0x2f && !frame.payload.isEmpty ? "2f" + DrainEngine.hexByte(frame.payload[0]) : DrainEngine.hexByte(frame.tag)
        tags[name, default: 0] += 1
    }

    /// One decimal, no counts: counts and the duration would give the mean heart rate.
    private static func share(_ part: Int, of whole: Int) -> String {
        guard whole > 0 else { return "none" }
        let tenths = (part * 10 + whole / 2) / whole
        return "\(tenths / 10).\(tenths % 10)"
    }

    /// 1-9, 10-99, 100+, as words: digits would link the tags into what the log's scrubber reads as a frame.
    private static func bucket(_ n: Int) -> String { n >= 100 ? "hundreds" : n >= 10 ? "tens" : "few" }

    /// The session's line for the sync log: counts, status bytes and fixed words only. No battery level: the log's rule
    /// keeps it out (OSLogTests `privateWords`); the drain's batches carry it.
    public func line() -> String {
        let unsubscribed = unsubscribeStatus.map { ", unsubscribe status \($0)" } ?? ""
        let stopped = offAcked.map { "; off \($0 ? "acked" : "not acked"), restore status \(restoreStatus ?? "none")\(unsubscribed)" } ?? ""
        // LIVE-5: a connect that ran out of time (30 s) is told apart from one that failed at once; both end as
        // `connectFailed`.
        let ended = end == .connectFailed && failure == .error(reason: "connect timed out") ? "connect timed out" : end.rawValue
        if let sensor { return sensor.line(ended: ended) }
        if cleanup { return "live \(kind.rawValue) cleanup: ended: \(ended)\(stopped)" }
        var parts: [String] = []
        if kind == .both {
            let arrived = acmFrames > 0 ? (beats > 0 ? "both" : "motion only") : beats > 0 ? "heart rate only" : "neither"
            parts.append("arrived: \(arrived)" + (gone.map { ", \($0)" } ?? ""))
        }
        if kind.hasMotion {
            let status = motionStatus.map { $0 == "00" ? "" : "motion status \($0), " } ?? ""
            let rateText = rates.isEmpty ? "none" : rates.sorted().map { "\($0)" }.joined(separator: "/")
            parts.append("\(status)rate byte \(rateText), \(acmFrames) frames, \(acmSamples) samples, \(seqJumps) seq jumps")
        }
        if kind.hasHeartRate {
            // Shares and buckets, not counts: counts and the duration would give the mean heart rate.
            let seen = tags.isEmpty ? "none" : tags.keys.sorted().map { "\($0) \(Self.bucket(tags[$0]!))" }.joined(separator: ", ")
            let source = beatSources.isEmpty ? "none" : beatSources.count == 2 ? "both" : beatSources.first!
            parts.append("start status \(startStatus ?? "none"), valid share \(Self.share(validBeats, of: beats))"
                + ", jump share \(Self.share(jumps, of: beatPairs))"
                + ", subscription status \(subscribeStatus ?? "none"), tags \(seen)"
                + ", 2f28 ring 5 valid share \(Self.share(plausible28, of: words28)), beats from \(source)")
        }
        return "live \(kind.rawValue): \(durationMs / 1000) s, ended: \(ended); \(parts.joined(separator: "; "))\(stopped)"
    }
}

/// One live session of one ring. Single use: `run` (or `cleanUp`) once, `stop` from anywhere.
///
/// Latching (audit A, as the drain's AUTH): an authentication result other than 00, a frame the guard refuses and a
/// `2f 02 2f xx` refusal (xx not 00) while authenticating set the sync latch; no result counts 3 towards
/// `auth_fail_streak` and a link lost while waiting for it 2, latching at 6; a result of 00 resets it. A ring refusing the
/// live start (its `2f .. 23` reply, or `2f 02 2f xx` once streaming) ends the session without a latch.
///
/// Cleanup (audit A): `live_cleanup` is written before the start and cleared once OFF and the restore were both written
/// (their replies are logged, not required: OFF's is unverified, and every drain sends the restore again). A session that ends with it still set
/// makes the ring due now; the next drain runs `cleanUp` first.
public final class LiveSession: @unchecked Sendable {
    /// GEST-6: a gesture made while a session starts again is missed, so sessions with motion are long. A limit stays so that
    /// the evidence line is written now and then while the app is left open. What protects the ring does not depend on it:
    /// the accelerometer is asked for a minute at a time, and a due sync or the background stops the session at once.
    public static let motionLimitMs: UInt64 = 1_800_000
    public static let heartRateLimitMs: UInt64 = 300_000
    /// The accelerometer is asked for one minute; asked again this often while the session runs.
    static let rearmMs: UInt64 = 45_000
    /// The live heart rate is "not available" when no valid beat came this long after the start.
    static let noBeatMs: UInt64 = 40_000   // LIVE-2: no Ring 5 warm-up figure is known
    /// After a valid beat, this long without another sends `.beatsStopped`.
    static let staleMs: UInt64 = 5_000
    /// GEST-6: how often the streams are looked at. The accelerometer sends about 25 frames a second as long as it runs, so
    /// one such time without any, while beats come, is a stop; with no beats either it takes two, longer than the few
    /// seconds a weak link lasts before it is lost. No beat frame, valid or not, for `noBeatMs` is a silent heart rate; until
    /// then a first beat may still come, so with nothing at all from the start the session waits as long.
    static let quietMs: UInt64 = 5_000
    static let replyMs: UInt64 = 2_000
    static let authMs: UInt64 = 5_000
    static let connectTimeoutMs: UInt64 = 30_000
    /// The timer id `stop` posts; RingLink's own timers count from 1.
    static let stopTimer = 0

    private let serial: String
    private let deps: DrainDependencies
    private let sender: CommandSender
    private let context = SendContext(inPairing: false, wizard: nil, live: true)
    private let lock = NSLock()
    private var stopAsked: LiveEnd?
    private var link: RingLink?
    /// Set where the connect or the authentication fails; read once the connection ended (`LiveSummary.failure`).
    private var failure: SessionOutcome?

    /// `deps`: the ring's, as its DrainEngine has them (transport, cipher, clock, keys, state, log and the gate).
    public init(serial: String, deps: DrainDependencies) {
        self.serial = serial
        self.deps = deps
        sender = CommandSender(transport: deps.transport, clock: deps.clock, digest: deps.digest, log: deps.log)
    }

    /// Ends the session: at once when it has not started streaming, else with OFF and the restore.
    /// shortcut: a stop while the connect is pending takes effect when it returns (30 s at most); cancel the connect if
    /// a drain is seen waiting that long.
    public func stop() { stop(.stopped) }

    func stop(_ end: LiveEnd) {
        let link: RingLink? = lock.withLock {
            if stopAsked == nil { stopAsked = end }
            return self.link
        }
        link?.post(.timeout(Self.stopTimer))
    }

    private var asked: LiveEnd? { lock.withLock { stopAsked } }

    /// Runs the session until `stop`, its time limit (`limitMs`, by default 30 minutes with motion and 5 for the heart
    /// rate alone), the gate's stop, a refusal or a lost link. `prepare` runs once the ring's slot is taken, before the
    /// connect (the app cancels the ring's pending connect there). `onEvent` gets every sample and beat. Writes the
    /// summary's line to the log and returns it.
    public func run(_ kind: LiveKind, limitMs: UInt64? = nil, prepare: @Sendable () -> Void = {},
                    onEvent: @escaping @Sendable (LiveEvent) -> Void) async -> LiveSummary {
        let limit = limitMs ?? (kind.hasMotion ? Self.motionLimitMs : Self.heartRateLimitMs)
        return await session(LiveSummary(kind: kind, end: .busy), prepare: prepare) { link, s in
            await self.stream(kind, limitMs: limit, link: link, &s, onEvent: onEvent)
        }
    }

    /// The cleanup of a live session that ended without OFF and the restore both written (`live_cleanup` set):
    /// authentication, OFF, the restore, and the link dropped; nothing is started. Nil, with no transport call, when no
    /// cleanup is pending. `DrainEngine.run` calls it before its own session. A cleanup the gate refuses logs nothing
    /// (audit 5ac69fe3, N4): the drain's own gate decision that follows logs why.
    public func cleanUp() async -> LiveSummary? {
        // A drain pause: as without the flag, the drain's START row skips (delta 99e10647, item 1).
        guard let state = try? deps.state.read(), state.drainPause == nil, let pending = state.rings[serial]?.liveCleanup
        else { return nil }
        var start = LiveSummary(kind: LiveKind(rawValue: pending) ?? .motion, end: .busy)
        start.cleanup = true
        return await session(start, prepare: {}) { _, s in
            s.end = .stopped
            await self.stopStreams(&s)
            self.settle(s)
        }
    }

    /// METRICS-1: the owner's tap on a sensor's switch, in a connection of its own: a live session gives way as to a drain,
    /// then authentication, the switch once, its ack, and the mode read back, which is what the app shows. Nothing is ever
    /// sent again. A stop (a sync that is due, ring setup, the background time) before the switch sends nothing; after it
    /// the few seconds left run out. When the mode could not be read back the ring is due now, so the next drain reads it.
    public func switchSensor(_ sensor: RingSensor, on: Bool, prepare: @Sendable () -> Void = {}) async -> SensorSwitch {
        await deps.gate.stopLive(serial: serial)
        var start = LiveSummary(kind: .motion, end: .busy)
        start.sensor = SensorSwitch(sensor, on: on)
        let summary = await session(start, prepare: prepare) { _, s in
            var did = SensorSwitch(sensor, on: on)
            s.end = await self.exchange(&did)
            s.sensor = did
        }
        var did = summary.sensor ?? SensorSwitch(sensor, on: on)
        did.end = summary.end
        return did
    }

    private func exchange(_ did: inout SensorSwitch) async -> LiveEnd {
        if let asked { return asked }
        let sensor = did.sensor, access = SensorAccess.set(did.sensor, on: did.on)
        var attempts = 0
        guard setRing({ ring in
            ring.change(sensor) {
                $0.attempts += 1
                $0.ack = SensorAck.none.text
                attempts = $0.attempts
            }
        }) else { return .stateFailed }
        did.attempts = attempts
        did.sent = true
        do {
            let reply = try await sender.request(.setSensor(sensor, on: did.on), context: SensorIO.context(access), timeoutMs: Self.replyMs) {
                SensorIO.answers($0, 0x23, sensor) && ($0.payload[0] == 0x2f || $0.payload.count >= 3)
            }
            did.ack = reply.payload[0] == 0x2f ? .refused(reply.payload[1]) : .status(reply.payload[2])
        } catch LinkError.timeout {
            did.ack = SensorAck.none
        } catch is GuardError {
            did.sent = false
            return .guardRefused
        } catch {
            did.ack = SensorAck.none
            did.readBack = .lost
        }
        if did.readBack == nil {
            did.readBack = await SensorIO.read(sensor, sender: sender, access: access, timeoutMs: Self.replyMs)
        }
        let ack = did.ack ?? .none, answer = did.readBack ?? .silent, now = deps.clock.nowMs()
        setRing { ring in
            ring.change(sensor) { $0.ack = ack.text }
            ring.keep(answer, of: sensor, atMs: now)
            if answer.mode == nil, ring.nextAttemptMs > now { ring.nextAttemptMs = now }
        }
        return answer == .lost ? .linkLost : .stopped
    }

    /// The gate's slot, the ring's key, the connect and the authentication; then `body` on the authenticated link.
    private func session(_ start: LiveSummary, prepare: @Sendable () -> Void,
                         body: (RingLink, inout LiveSummary) async -> Void) async -> LiveSummary {
        var summary = start
        defer {
            if !(summary.cleanup && summary.end == .busy) {
                let line = summary.line()
                deps.log.note("ble", "\(line)")
            }
        }
        guard deps.gate.beginLive(serial: serial, stop: { [weak self] forPairing in self?.stop(forPairing ? .wizard : .sync) })
        else { return summary }
        defer { deps.gate.endLive(serial: serial) }
        let key: [UInt8]
        do {
            let state = try deps.state.read()
            guard state.rings[serial] != nil, let k = try deps.keys.key(serial: serial), k.count == 16 else {
                summary.end = .noRing
                return summary
            }
            guard state.syncLatch == nil else {
                summary.end = .latched
                return summary
            }
            key = k
        } catch {
            summary.end = .noRing
            return summary
        }
        // LIVE-5 review F1: before the check, as the app's `prepare` yields the ring to a sync that is due by now.
        prepare()
        if let asked, !summary.cleanup {   // audit A, nit 6: a stop before the connect connects nothing
            summary.end = asked
            return summary
        }
        let authed = summary
        let opened = await RingLink.withConnection(transport: deps.transport, clock: deps.clock,
                                                   connectTimeoutMs: Self.connectTimeoutMs, sender: sender) { link in
            var s = authed
            self.lock.withLock { self.link = link }
            defer { self.lock.withLock { self.link = nil } }
            if let end = await self.authenticate(key, link, stoppable: !s.cleanup) {
                s.end = end
                s.failure = self.failure
                return s
            }
            await body(link, &s)
            return s
        }
        switch opened {
        case .ran(let ran): summary = ran
        case .connectFailed:
            summary.end = (summary.cleanup ? nil : asked) ?? .connectFailed
            summary.failure = .error(reason: "connect failed")
        case .connectTimedOut:
            summary.end = (summary.cleanup ? nil : asked) ?? .connectFailed
            summary.failure = .error(reason: "connect timed out")
        }
        return summary
    }

    /// After OFF and the restore (or a session that set `live_cleanup` and could not send them): both written clears the
    /// flag; else a live session makes the ring due now, so that its next drain cleans up. A cleanup's own failure
    /// leaves the drain's schedule as it is: the drain that ran it is the next attempt, so no retry loop.
    private func settle(_ s: LiveSummary) {
        if s.offWritten, s.restoreWritten {
            setRing { $0.liveCleanup = nil }
        } else if !s.cleanup {
            let now = deps.clock.nowMs()
            setRing { if $0.nextAttemptMs > now { $0.nextAttemptMs = now } }
        }
    }

    private func stream(_ kind: LiveKind, limitMs: UInt64, link: RingLink, _ s: inout LiveSummary,
                        onEvent: @Sendable (LiveEvent) -> Void) async {
        if let asked {
            s.end = asked
            return
        }
        // A pending "heart rate" flag is kept: only a stop that writes the subscription's 0 may clear it (audit 0e01d08d).
        var pending = false
        guard setRing({
            pending = $0.liveCleanup == LiveKind.heartRate.rawValue
            // `.both` needs the heart rate's cleanup, which stops motion too.
            if !pending { $0.liveCleanup = (kind == .motion ? LiveKind.motion : .heartRate).rawValue }
        }) else {
            s.end = .stateFailed
            return
        }
        s.heartRatePending = pending && kind == .motion
        defer { settle(s) }
        let startedMs = deps.clock.nowMs()
        if let end = await ask(kind == .motion ? .liveMotionStart : .liveHeartRateStart) {
            s.end = end
            return
        }
        s.end = await streaming(kind, limitMs: limitMs, link: link, &s, onEvent: onEvent)
        s.durationMs = deps.clock.nowMs() - startedMs
        if s.end != .linkLost { await stopStreams(&s) }
    }

    /// Writes one command of the running session; nil once written.
    private func ask(_ command: Command) async -> LiveEnd? {
        do {
            try await sender.send(command, context: context)
            return nil
        } catch is GuardError {
            return .guardRefused
        } catch {
            return .linkLost
        }
    }

    /// Reads the stream until it ends; returns why.
    private func streaming(_ kind: LiveKind, limitMs: UInt64, link: RingLink, _ s: inout LiveSummary,
                           onEvent: @Sendable (LiveEvent) -> Void) async -> LiveEnd {
        let limit = link.arm(afterMs: limitMs)
        // `.both` asks for motion later: once the subscription is answered, at `motionStart` at the latest.
        var motionStart = kind == .both ? link.arm(afterMs: Self.replyMs) : nil
        var rearm = kind == .motion ? link.arm(afterMs: Self.rearmMs) : nil
        var look = kind == .motion ? link.arm(afterMs: Self.quietMs) : nil
        var seen = (frames: 0, beats: 0), quiet = (motion: UInt64(0), heartRate: UInt64(0))
        var lastAsked = kind == .motion ? LiveKind.motion : .heartRate   // whose a `2f 02 2f xx` refusal is
        var noBeat = kind == .heartRate ? link.arm(afterMs: Self.noBeatMs) : nil
        var stale: Int?
        defer { for timer in [limit, motionStart, rearm, look, noBeat, stale].compactMap({ $0 }) { link.disarm(timer) } }
        while true {
            if let asked { return asked }
            switch await link.next() {
            case .notification(let bytes):
                let (frames, partial) = LiveParse.frames(bytes)
                if partial { s.tags["partial", default: 0] += 1 }
                var valid = false
                for frame in frames {   // in order: a Ring 5 packs several frames into one notification
                    if kind.hasMotion, let motion = LiveParse.acm(frame) {
                        let jumps = s.seqJumps
                        s.count(motion)
                        if s.seqJumps > jumps { onEvent(.motionGap) }
                        onEvent(.motion(motion.samples))
                        continue
                    }
                    s.see(frame)
                    if frame.tag == 0x2f, frame.payload.first == 0x23 {   // the reply to the live heart rate start
                        let status = frame.payload.count > 2 ? DrainEngine.hexByte(frame.payload[2]) : "none"
                        s.startStatus = status
                        if status != "00" {
                            guard kind == .both else { return .refused }
                            s.gone = "heart rate refused, status \(status)"
                            return .oneStream
                        }
                        if kind.hasHeartRate, s.subscribeStatus == nil {
                            s.subscribeStatus = "no reply"
                            lastAsked = .heartRate
                            if let end = await ask(.liveHeartRateSubscribe) { return end }
                        }
                    } else if let code = Self.refusalCode([frame]) {   // the ring refusing the live start: no latch (audit A)
                        if lastAsked == .motion { s.motionStatus = code }
                        guard kind == .both else { return .refused }
                        s.gone = "\(lastAsked.rawValue) refused, status \(code)"
                        return .oneStream
                    } else if kind.hasMotion, frame.tag == 0x07, let status = frame.payload.first {
                        // Only noted: what a Ring 5 answers here is not known for certain, so the samples decide (`look`).
                        s.motionStatus = DrainEngine.hexByte(status)
                    } else if frame.tag == 0x2f, frame.payload.first == 0x27 {   // the subscription's reply
                        s.subscribeStatus = frame.payload.count > 2 ? DrainEngine.hexByte(frame.payload[2]) : "none"
                        if let id = motionStart { link.disarm(id); motionStart = link.arm(afterMs: 0) }
                    } else if kind.hasHeartRate, let beat = LiveParse.beat(frame) {
                        s.words28 += 1
                        if LiveParse.ring5Plausible(frame) { s.plausible28 += 1 }
                        // Audit 0e01d08d, nit 5: once 0x80 gave a valid beat, 2f28 words are counted, not shown.
                        let shown = !s.beatSources.contains("80")
                        s.count(beat, shown: shown)
                        guard shown else { continue }
                        if beat.valid { (valid, _) = (true, s.beatSources.insert("2f28")) }
                        onEvent(.beat(beat))
                    } else if kind.hasHeartRate, frame.tag == 0x80 {
                        for beat in LiveParse.pushedBeats(frame.payload) {
                            s.count(beat)
                            if beat.valid { (valid, _) = (true, s.beatSources.insert("80")) }
                            onEvent(.beat(beat))
                        }
                    }
                }
                if valid {
                    for timer in [noBeat, stale].compactMap({ $0 }) { link.disarm(timer) }
                    noBeat = nil
                    stale = link.arm(afterMs: Self.staleMs)
                }
            case .timeout(let id) where id == limit:
                return .timeLimit
            case .timeout(let id) where id == noBeat:
                return .noBeats
            case .timeout(let id) where id == stale:
                stale = nil   // armed again by the next valid beat
                onEvent(.beatsStopped)
            case .timeout(let id) where id == rearm || id == motionStart:
                lastAsked = .motion
                if let end = await ask(.liveMotionStart) { return end }
                rearm = link.arm(afterMs: Self.rearmMs)
                if look == nil { look = link.arm(afterMs: Self.quietMs) }
                motionStart = nil
            case .timeout(let id) where id == look:
                quiet = (s.acmFrames == seen.frames ? quiet.motion + 1 : 0, s.beats == seen.beats ? quiet.heartRate + 1 : 0)
                seen = (s.acmFrames, s.beats)
                if s.gone == "heart rate stopped", quiet.heartRate == 0 { s.gone = "heart rate stopped and came back" }
                if kind == .motion {
                    if s.acmFrames == 0 { return .noMotion }
                    if quiet.motion > 1 { return .motionStopped }
                } else if quiet.motion > 0 {
                    let refused = s.motionStatus.flatMap { s.acmFrames > 0 || $0 == "00" ? nil : "refused, status \($0)" }
                    if refused != nil || quiet.heartRate == 0 {
                        s.gone = "motion " + (refused ?? (s.acmFrames > 0 ? "stopped" : "silent"))
                        return .oneStream
                    }
                    if quiet.motion >= (s.acmFrames > 0 ? 2 : Self.noBeatMs / Self.quietMs) { return .bothSilent }
                } else if quiet.heartRate * Self.quietMs >= Self.noBeatMs {
                    s.gone = "heart rate " + (s.beats > 0 ? "stopped" : "silent")
                    if s.beats == 0 { return .oneStream }
                }
                look = link.arm(afterMs: Self.quietMs)
            case .lost:
                return .linkLost
            default:
                continue
            }
        }
    }

    /// For the heart rate, or a pending heart rate flag, the subscription back to 0 (LIVE-2), then real-time OFF, then
    /// daytime heart rate AUTOMATIC, each waited for. A reply that does not come is noted and the next is sent; a link
    /// error stops there, so the flag stays. `withConnection` drops the link after this in every case.
    private func stopStreams(_ s: inout LiveSummary) async {
        // LIVE-2: the subscription back to 0 first, also in a cleanup, and in a motion session that kept a heart rate flag.
        if s.kind.hasHeartRate || s.heartRatePending {
            do {
                let reply = try await sender.request(.liveHeartRateUnsubscribe, context: context, timeoutMs: Self.replyMs, split: LiveParse.withMotion) {
                    $0.tag == 0x2f && $0.payload.count > 1 && $0.payload[0] == 0x27 && $0.payload[1] == 0x02
                }
                s.unsubscribeStatus = reply.payload.count > 2 ? DrainEngine.hexByte(reply.payload[2]) : "none"
            } catch LinkError.timeout {
                s.unsubscribeStatus = "no reply"
            } catch {
                s.unsubscribeStatus = "not sent"
                s.offAcked = false
                return
            }
        }
        do {
            _ = try await sender.request(.liveOff, context: context, timeoutMs: Self.replyMs, split: LiveParse.withMotion) { $0.tag == 0x07 }
            (s.offAcked, s.offWritten) = (true, true)
        } catch LinkError.timeout {
            (s.offAcked, s.offWritten) = (false, true)   // written; no reply
        } catch {
            s.offAcked = false
            return
        }
        do {
            let reply = try await sender.request(.daytimeHeartRateAuto, context: context, timeoutMs: Self.replyMs) {
                $0.tag == 0x2f && $0.payload.first == 0x23
            }
            s.restoreStatus = reply.payload.count > 2 ? DrainEngine.hexByte(reply.payload[2]) : "none"
            s.restoreWritten = true
        } catch LinkError.timeout {
            s.restoreStatus = "no reply"
            s.restoreWritten = true
        } catch {}
    }

    /// The code of a `2f 02 2f xx` refusal (xx not 00) among `frames`, as hex.
    static func refusalCode(_ frames: [Frame]) -> String? {
        frames.first { $0.tag == 0x2f && $0.payload.count == 2 && $0.payload[0] == 0x2f && $0.payload[1] != 0x00 }
            .map { DrainEngine.hexByte($0.payload[1]) }
    }

    /// The application authentication of this connection, with the drain's latch rules; nil when it passed. A stop
    /// (`stoppable`) ends the waits with the stop's reason, counting nothing (audit A, nit 5).
    private func authenticate(_ key: [UInt8], _ link: RingLink, stoppable: Bool) async -> LiveEnd? {
        if stoppable, let asked { return asked }
        if let end = await send(.nonce) { return end }
        var nonce: [UInt8]?
        let nonceTimer = link.arm(afterMs: Self.authMs)
        defer { link.disarm(nonceTimer) }
        while nonce == nil {
            switch await link.next() {
            case .notification(let bytes):
                let frames = DrainEngine.replyFrames(bytes)
                if let code = Self.refusalCode(frames) { return latch("the ring refused a command, code \(code)", .refused) }
                guard let frame = frames.first(where: { $0.tag == 0x2f && $0.payload.first == 0x2c }) else { continue }
                guard frame.payload.count == 16 else {   // as the drain: an error, no streak
                    return fail("nonce of another length", .authFailed)
                }
                nonce = Array(frame.payload.dropFirst())
            case .timeout(let id) where id == nonceTimer: return fail("no nonce", .authFailed)   // no streak, as the drain
            case .timeout(let id) where id == Self.stopTimer && stoppable: if let asked { return asked }
            case .lost: return fail("link lost", .linkLost)
            default: continue
            }
        }
        guard let block = try? Auth.block(nonce: nonce!, key: key, cipher: deps.cipher) else { return fail("cipher failed", .authFailed) }
        do {
            try await sender.send(.authenticate(block: block), context: context)
        } catch is GuardError {
            return latch("guard refused a frame", .guardRefused)
        } catch {
            return authFailed(weight: DrainEngine.authLostWeight, .linkLost)
        }
        let resultTimer = link.arm(afterMs: Self.authMs)
        defer { link.disarm(resultTimer) }
        while true {
            switch await link.next() {
            case .notification(let bytes):
                let frames = DrainEngine.replyFrames(bytes)
                if let code = Self.refusalCode(frames) { return latch("the ring refused a command, code \(code)", .refused) }
                guard let frame = frames.first(where: { $0.tag == 0x2f && $0.payload.count == 2 && $0.payload[0] == 0x2e })
                else { continue }
                guard frame.payload[1] == 0x00 else {
                    return latch("authentication refused (result \(DrainEngine.hexByte(frame.payload[1])))", .authFailed)
                }
                setRing { $0.authFailStreak = 0 }
                return nil
            case .timeout(let id) where id == resultTimer: return authFailed(weight: DrainEngine.authSilenceWeight, .authFailed)
            case .timeout(let id) where id == Self.stopTimer && stoppable: if let asked { return asked }
            case .lost: return authFailed(weight: DrainEngine.authLostWeight, .linkLost)
            default: continue
            }
        }
    }

    /// Sends one command of the authentication: a guard refusal latches; a write that throws is a lost link.
    private func send(_ command: Command) async -> LiveEnd? {
        do {
            try await sender.send(command, context: context)
            return nil
        } catch is GuardError {
            return latch("guard refused a frame", .guardRefused)
        } catch {
            return fail("link lost", .linkLost)
        }
    }

    /// An authentication error that is no latch: the drain's `.error` with the same reason.
    private func fail(_ reason: String, _ end: LiveEnd) -> LiveEnd {
        failure = .error(reason: reason)
        return end
    }

    /// The sync latch, as the drain's `latch`: persisted, then notified. Returns `end`.
    private func latch(_ reason: String, _ end: LiveEnd) -> LiveEnd {
        let now = deps.clock.nowMs()
        guard (try? deps.state.update({ $0.syncLatch = Pause(reason: reason, atMs: now) })) != nil else {
            return fail("state commit failed", end)
        }
        failure = .latched(reason: reason)
        deps.notifier.notify(kind: "sync_latch", text: "Ring sync stopped: \(reason). Open the app to see why.")
        return end
    }

    /// No authentication result: the drain's `authFailed`. The weight is added to `auth_fail_streak`; at 6 or more the
    /// latch is set in the same commit.
    private func authFailed(weight: Int, _ end: LiveEnd) -> LiveEnd {
        let now = deps.clock.nowMs()
        let reason = "authentication failed repeatedly"
        var latched = false
        let saved = (try? deps.state.update { state in
            guard var ring = state.rings[serial] else { return }
            ring.authFailStreak = ring.authFailStreak > Int.max - weight ? Int.max : max(ring.authFailStreak, 0) + weight
            latched = ring.authFailStreak >= DrainEngine.authLatchWeight
            state.rings[serial] = ring
            if latched { state.syncLatch = Pause(reason: reason, atMs: now) }
        }) != nil
        guard saved else { return fail("state commit failed", end) }
        if latched {
            failure = .latched(reason: reason)
        } else if weight == DrainEngine.authSilenceWeight {
            failure = .error(reason: "no authentication result")
        } else {
            failure = .error(reason: "link lost")
        }
        if latched {
            deps.notifier.notify(kind: "sync_latch", text: "Ring sync stopped: \(reason). Open the app to see why.")
        }
        return end
    }

    /// One change of the ring's state entry; false when it was not written.
    @discardableResult
    private func setRing(_ change: (inout RingState) -> Void) -> Bool {
        do {
            let state = try deps.state.update { state in
                guard var ring = state.rings[serial] else { return }
                change(&ring)
                state.rings[serial] = ring
            }
            return state.rings[serial] != nil
        } catch {
            return false
        }
    }
}
#endif
