// The closed set of commands the app can send (design v3 G "Replies used below", G2 "Fetch", G3).
// CommandSender (WP5b) checks every encoded command against the Allowlist immediately before the write.
//
// The J test build (RING_J_TEST, design v3 J) has only the J set: the reads, the nonce request, `0c 00` and the
// read-only probes. Every command that changes the ring, authenticates or fetches does not exist there.

public enum Command: Equatable, Sendable {
    case firmware, serial, hardwareId, battery, nonce
    case featureStatus(feature: UInt8), capabilities(page: UInt8)
    #if !RING_J_TEST
    case flush, daytimeHeartRateAuto
    case authenticate(block: [UInt8]), installKey([UInt8])
    case setClock(unixSeconds: UInt64, tzByte: UInt8), fetch(startMs: UInt64)
    case setBundlingOn
    /// Live, foreground only (LiveSession.swift): the accelerometer stream for one minute, every real-time stream off,
    /// and daytime heart rate CONNECTED_LIVE (undone by `daytimeHeartRateAuto`).
    case liveMotionStart, liveOff, liveHeartRateStart
    /// LIVE-2: SetFeatureSubscription(DAYTIME_HR, LATEST), and back to 0. Ring 5 sends dense beats only with it.
    case liveHeartRateSubscribe, liveHeartRateUnsubscribe
    /// METRICS-1: one of the three sensors on or off, for the owner's tap only (Sensors.swift).
    case setSensor(RingSensor, on: Bool)
    #endif

    /// The frame bytes. Encoding never traps: a block or key of the wrong length gives a frame that no row
    /// of the Allowlist accepts, so the guard refuses it before it can reach the ring.
    public func encoded() -> [UInt8] {
        switch self {
        case .firmware: return [0x08, 0x03, 0x00, 0x00, 0x00]
        case .serial: return [0x18, 0x03, 0x08, 0x00, 0x10]
        case .hardwareId: return [0x18, 0x03, 0x18, 0x00, 0x10]
        case .battery: return [0x0c, 0x00]   // also the keyless probe
        case .nonce: return [0x2f, 0x01, 0x2b]
        case .featureStatus(let feature): return [0x2f, 0x02, 0x20, feature]
        case .capabilities(let page): return [0x2f, 0x02, 0x01, page]
        #if !RING_J_TEST
        case .flush: return [0x28, 0x01, 0x00]
        case .daytimeHeartRateAuto: return [0x2f, 0x03, 0x22, 0x02, 0x01]
        case .authenticate(let block): return Self.frame(0x2f, [0x2d] + block)
        case .installKey(let key): return Self.frame(0x24, key)
        case .setClock(let unixSeconds, let tzByte):
            // `12 09 <u64 LE Unix seconds> <tz byte>` (design v3 E2, "Ring clock").
            return Self.frame(0x12, littleEndian(unixSeconds) + [tzByte])
        case .fetch(let startMs):
            // `2f 0c 41 00 <start_ms u64 LE> 00 10`: buffer 0, at most 4096 events (G2).
            return Self.frame(0x2f, [0x41, 0x00] + littleEndian(startMs) + [0x00, 0x10])
        case .setBundlingOn: return [0x2f, 0x02, 0x03, 0x01]
        // `06 <len> <type mask u32 LE> <minutes u16 LE> <delay>`: ACM (0x20) for 1 minute; mask 0 stops every stream
        // (open_oura protocol.rs req_set_realtime / req_realtime_off).
        case .liveMotionStart: return [0x06, 0x07, 0x20, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00]
        case .liveOff: return [0x06, 0x04, 0x00, 0x00, 0x00, 0x00]
        case .liveHeartRateStart: return [0x2f, 0x03, 0x22, 0x02, 0x03]
        case .liveHeartRateSubscribe: return [0x2f, 0x03, 0x26, 0x02, 0x02]
        case .liveHeartRateUnsubscribe: return [0x2f, 0x03, 0x26, 0x02, 0x00]
        case .setSensor(let sensor, let on): return [0x2f, 0x03, 0x22, sensor.id, on ? 0x01 : 0x00]
        #endif
        }
    }

    private static func frame(_ tag: UInt8, _ payload: [UInt8]) -> [UInt8] {
        [tag, UInt8(truncatingIfNeeded: payload.count)] + payload
    }
}

func littleEndian(_ value: UInt64) -> [UInt8] {
    (0 ..< 8).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
}

/// What a command is sent under, for the guard (G3). `wizard` is nil outside the wizard.
public struct SendContext: Sendable {
    public var inPairing: Bool
    public var wizard: WizardState?
    /// LIVE-1: a live session's sends (LiveSession.swift). Only this context allows the three live frames.
    public var live: Bool
    /// METRICS-1: a sensor read or switch (Sensors.swift). Such a context allows its own sensor frames and no other frame.
    public var sensors: SensorAccess?

    public init(inPairing: Bool, wizard: WizardState?, live: Bool = false, sensors: SensorAccess? = nil) {
        self.inPairing = inPairing
        self.wizard = wizard
        self.live = live
        self.sensors = sensors
    }
}
