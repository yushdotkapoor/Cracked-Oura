// Live streams, foreground and on demand only (LIVE-1): the live heart rate (daytime heart rate CONNECTED_LIVE: one
// inter-beat interval per beat, not raw PPG; unverified on a Ring 5) and the accelerometer (real-time ACM, ~50 Hz,
// verified on a Ring 5 by open_oura docs/ring-5-observations.md).
//
// Exclusion: a live session takes its ring's slot in the SessionGate (`beginLive`), so no drain and no wizard uses the
// link meanwhile and the app arms no connect. A drain that finds it there stops it and waits for its end (`stopLive`,
// DrainEngine.run); `enterPairing()` stops it too. Stopping sends real-time OFF and the restore (daytime heart rate
// AUTOMATIC), each waited for, then drops the link. Each drain also sends the restore after its authentication, so a
// killed app leaves CONNECTED_LIVE on until the next sync at most; the accelerometer is asked for one minute at a time
// (re-armed every 45 s), so it stops by itself within a minute.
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
    public static func beat(_ n: [UInt8]) -> LiveBeat? {
        guard n.count >= 10, n[0] == 0x2f, n[2] == 0x28, n[3] == 0x02 else { return nil }
        let ibi = Int(n[9] & 0x0f) << 8 | Int(n[8])
        return LiveBeat(ibiMs: ibi, valid: n[9] >> 4 == 1 && (300 ... 2000).contains(ibi))
    }
}

public enum LiveKind: String, Sendable {
    case heartRate = "heart rate"
    case motion
}

public enum LiveEvent: Equatable, Sendable {
    case motion([AcmSample])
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
    case linkLost = "link lost"
    case busy = "a sync or ring setup held the ring"
    case noRing = "no ring or key"
    case latched = "sync is stopped"
    case connectFailed = "connect failed"
    case authFailed = "authentication failed"
    case guardRefused = "guard refused a frame"
}

/// What a session saw, as counts: the evidence line of the sync log (`line`). No beat or sample is kept.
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
    /// The status byte of the ring's reply to the live heart rate start (`2f .. 23`), as hex.
    public var startStatus: String?
    public var offAcked: Bool?
    public var restoreStatus: String?
    private var lastSeq: UInt8?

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

    mutating func count(_ beat: LiveBeat) {
        beats += 1
        if beat.valid { validBeats += 1 }
    }

    /// The session's line for the sync log: counts, status bytes and fixed words only. No battery level: the log's rule
    /// keeps it out (OSLogTests `privateWords`); the drain's batches carry it.
    public func line() -> String {
        let what: String
        switch kind {
        case .motion:
            let rateText = rates.isEmpty ? "none" : rates.sorted().map { "\($0)" }.joined(separator: "/")
            what = "rate byte \(rateText), \(acmFrames) frames, \(acmSamples) samples, \(seqJumps) seq jumps"
        case .heartRate:
            // A share, not counts: counts and the duration would give the mean heart rate.
            let tenths = beats == 0 ? 0 : (validBeats * 10 + beats / 2) / beats
            let share = beats == 0 ? "none" : "\(tenths / 10).\(tenths % 10)"
            what = "start status \(startStatus ?? "none"), valid share \(share)"
        }
        let stopped = offAcked.map { "; off \($0 ? "acked" : "not acked"), restore status \(restoreStatus ?? "none")" } ?? ""
        return "live \(kind.rawValue): \(durationMs / 1000) s, ended: \(end.rawValue); \(what)\(stopped)"
    }
}

/// One live session of one ring. Single use: `run` once, `stop` from anywhere.
public final class LiveSession: @unchecked Sendable {
    public static let motionLimitMs: UInt64 = 120_000
    public static let heartRateLimitMs: UInt64 = 300_000
    /// The accelerometer is asked for one minute; asked again this often while the session runs.
    static let rearmMs: UInt64 = 45_000
    /// The live heart rate is "not available" when no valid beat came this long after the start.
    static let noBeatMs: UInt64 = 20_000
    /// After a valid beat, this long without another sends `.beatsStopped`.
    static let staleMs: UInt64 = 5_000
    static let replyMs: UInt64 = 2_000
    static let authMs: UInt64 = 5_000
    static let connectTimeoutMs: UInt64 = 30_000
    /// The timer id `stop` posts; RingLink's own timers count from 1.
    static let stopTimer = 0

    private let serial: String
    private let deps: DrainDependencies
    private let sender: CommandSender
    private let context = SendContext(inPairing: false, wizard: nil)
    private let lock = NSLock()
    private var stopAsked: LiveEnd?
    private var link: RingLink?

    /// `deps`: the ring's, as its DrainEngine has them (transport, cipher, clock, keys, state, log and the gate).
    public init(serial: String, deps: DrainDependencies) {
        self.serial = serial
        self.deps = deps
        sender = CommandSender(transport: deps.transport, clock: deps.clock, digest: deps.digest, log: deps.log)
    }

    /// Ends the session: at once when it has not started streaming, else with OFF and the restore.
    /// shortcut: a stop while the connect is pending takes effect when it returns (30 s at most), and one during the
    /// authentication after it (10 s at most); cancel the connect if a drain is seen waiting that long.
    public func stop() { stop(.stopped) }

    func stop(_ end: LiveEnd) {
        let link: RingLink? = lock.withLock {
            if stopAsked == nil { stopAsked = end }
            return self.link
        }
        link?.post(.timeout(Self.stopTimer))
    }

    private var asked: LiveEnd? { lock.withLock { stopAsked } }

    /// Runs the session until `stop`, its time limit (`limitMs`, by default 2 minutes for motion and 5 for the heart
    /// rate), the gate's stop, a refusal or a lost link. `prepare` runs once the ring's slot is taken, before the
    /// connect (the app cancels the ring's pending connect there). `onEvent` gets every sample and beat. Writes the
    /// summary's line to the log and returns it.
    public func run(_ kind: LiveKind, limitMs: UInt64? = nil, prepare: @Sendable () -> Void = {},
                    onEvent: @escaping @Sendable (LiveEvent) -> Void) async -> LiveSummary {
        var summary = LiveSummary(kind: kind, end: .busy)
        defer {
            let line = summary.line()
            deps.log.note("ble", "\(line)")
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
        prepare()
        let limit = limitMs ?? (kind == .motion ? Self.motionLimitMs : Self.heartRateLimitMs)
        let start = summary
        let opened = await RingLink.withConnection(transport: deps.transport, clock: deps.clock,
                                                   connectTimeoutMs: Self.connectTimeoutMs, sender: sender) { link in
            await self.stream(kind, key: key, limitMs: limit, link: link, start, onEvent: onEvent)
        }
        switch opened {
        case .ran(let ran): summary = ran
        case .connectFailed, .connectTimedOut: summary.end = .connectFailed
        }
        return summary
    }

    private func stream(_ kind: LiveKind, key: [UInt8], limitMs: UInt64, link: RingLink, _ start: LiveSummary,
                        onEvent: @Sendable (LiveEvent) -> Void) async -> LiveSummary {
        var s = start
        lock.withLock { self.link = link }
        defer { lock.withLock { self.link = nil } }
        if let end = await authenticate(key) ?? asked {
            s.end = end
            return s
        }
        let startedMs = deps.clock.nowMs()
        do {
            try await sender.send(kind == .motion ? .liveMotionStart : .liveHeartRateStart, context: context)
        } catch is GuardError {
            s.end = .guardRefused
            return s
        } catch {
            s.end = .linkLost
            return s
        }
        s.end = await streaming(kind, limitMs: limitMs, link: link, &s, onEvent: onEvent)
        s.durationMs = deps.clock.nowMs() - startedMs
        if s.end != .linkLost { await stopStreams(&s) }
        return s
    }

    /// Reads the stream until it ends; returns why.
    private func streaming(_ kind: LiveKind, limitMs: UInt64, link: RingLink, _ s: inout LiveSummary,
                           onEvent: @Sendable (LiveEvent) -> Void) async -> LiveEnd {
        let limit = link.arm(afterMs: limitMs)
        var rearm = kind == .motion ? link.arm(afterMs: Self.rearmMs) : nil
        var noBeat = kind == .heartRate ? link.arm(afterMs: Self.noBeatMs) : nil
        var stale: Int?
        defer { for timer in [limit, rearm, noBeat, stale].compactMap({ $0 }) { link.disarm(timer) } }
        while true {
            if let asked { return asked }
            switch await link.next() {
            case .notification(let bytes):
                if let reply = Self.modeReply(bytes) {   // the reply to the live heart rate start
                    s.startStatus = reply
                    if reply != "00" { return .refused }
                } else if bytes.count == 4, bytes[0] == 0x2f, bytes[1] == 0x02, bytes[2] == 0x2f, bytes[3] != 0x00 {
                    return .refused
                } else if kind == .motion, let frame = LiveParse.acm(bytes) {
                    s.count(frame)
                    onEvent(.motion(frame.samples))
                } else if kind == .heartRate, let beat = LiveParse.beat(bytes) {
                    s.count(beat)
                    if beat.valid {
                        for timer in [noBeat, stale].compactMap({ $0 }) { link.disarm(timer) }
                        noBeat = nil
                        stale = link.arm(afterMs: Self.staleMs)
                    }
                    onEvent(.beat(beat))
                }
            case .timeout(let id) where id == limit:
                return .timeLimit
            case .timeout(let id) where id == noBeat:
                return .noBeats
            case .timeout(let id) where id == stale:
                stale = nil   // armed again by the next valid beat
                onEvent(.beatsStopped)
            case .timeout(let id) where id == rearm:
                do {
                    try await sender.send(.liveMotionStart, context: context)
                } catch is GuardError {
                    return .guardRefused
                } catch {
                    return .linkLost
                }
                rearm = link.arm(afterMs: Self.rearmMs)
            case .lost:
                return .linkLost
            default:
                continue
            }
        }
    }

    /// Real-time OFF, then daytime heart rate AUTOMATIC, each waited for. A reply that does not come is noted and the
    /// next is sent; `withConnection` drops the link after this in every case.
    private func stopStreams(_ s: inout LiveSummary) async {
        do {
            _ = try await sender.request(.liveOff, context: context, timeoutMs: Self.replyMs) { $0.tag == 0x07 }
            s.offAcked = true
        } catch LinkError.timeout {
            s.offAcked = false
        } catch {
            s.offAcked = false
            return
        }
        do {
            let reply = try await sender.request(.daytimeHeartRateAuto, context: context, timeoutMs: Self.replyMs) {
                $0.tag == 0x2f && $0.payload.first == 0x23
            }
            s.restoreStatus = reply.payload.count > 2 ? DrainEngine.hexByte(reply.payload[2]) : "none"
        } catch LinkError.timeout {
            s.restoreStatus = "no reply"
        } catch {}
    }

    /// The status byte (hex) of a `2f .. 23` reply in this notification, if it holds one.
    static func modeReply(_ bytes: [UInt8]) -> String? {
        guard let frames = try? FrameParser.parse(bytes, lenient: false),
              let reply = frames.first(where: { $0.tag == 0x2f && $0.payload.first == 0x23 }) else { return nil }
        return reply.payload.count > 2 ? DrainEngine.hexByte(reply.payload[2]) : "none"
    }

    /// The application authentication of this connection; nil when it passed.
    private func authenticate(_ key: [UInt8]) async -> LiveEnd? {
        do {
            let nonce = try await sender.request(.nonce, context: context, timeoutMs: Self.authMs) {
                $0.tag == 0x2f && $0.payload.first == 0x2c
            }
            guard nonce.payload.count == 16 else { return .authFailed }
            let block = try Auth.block(nonce: Array(nonce.payload.dropFirst()), key: key, cipher: deps.cipher)
            let result = try await sender.request(.authenticate(block: block), context: context, timeoutMs: Self.authMs) {
                $0.tag == 0x2f && $0.payload.count == 2 && $0.payload[0] == 0x2e
            }
            return result.payload[1] == 0x00 ? nil : .authFailed
        } catch is GuardError {
            return .guardRefused
        } catch LinkError.linkLost {
            return .linkLost
        } catch {
            return .authFailed
        }
    }

}
#endif
