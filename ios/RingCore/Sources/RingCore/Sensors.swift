// METRICS-1: the three sensors the owner can see and switch on the Ring tab: steps, blood oxygen, workout heart rate.
//
// A feature's mode is read with `2f 02 20 <id>` (reply `2f 06 21 <id> <mode> <status> <state> <sub>`) and set with
// `2f 03 22 <id> 01` or `00` (ack `2f 03 23 <id> <status>`). The frames come from open_oura and noop and were not yet
// tried on the owner's ring, so an odd reply, a refusal and silence are ordinary answers here. Only `mode` is
// interpreted (0 off, 1 on); the last three bytes are only logged.
//
// The drain only ever reads (`SensorAccess.read`), after its FINAL. The one place that switches is
// `LiveSession.switchSensor`, which the app calls for the owner's tap and never repeats.

/// The features' ids are the ring's.
public enum RingSensor: String, CaseIterable, Equatable, Sendable {
    case steps, bloodOxygen = "blood_oxygen", workoutHeartRate = "workout_heart_rate"

    public var id: UInt8 {
        switch self {
        case .steps: return 0x0b
        case .bloodOxygen: return 0x04
        case .workoutHeartRate: return 0x03
        }
    }

    /// Its name in the log.
    var name: String {
        switch self {
        case .steps: return "steps"
        case .bloodOxygen: return "blood oxygen"
        case .workoutHeartRate: return "workout heart rate"
        }
    }
}

/// What a send may do with the sensors, for the guard: read their modes, or read and set exactly one to one value.
public enum SensorAccess: Equatable, Sendable {
    case read
    case set(RingSensor, on: Bool)
}

/// What the ring last said of one sensor, in state.json's ring entry (`sensors`, by `RingSensor.rawValue`).
public struct SensorState: Codable, Equatable, Sendable {
    /// The mode of the last reply and when it came; nil until one was read.
    public var mode: Int?
    public var atMs: UInt64?
    /// The ring's answer to the owner's last switch, as logged: its status, "refused <code>" or "no reply"; nil: never asked.
    public var ack: String?
    /// How often a switch was sent: once for each tap that reached the ring.
    public var attempts: Int

    public init(mode: Int? = nil, atMs: UInt64? = nil, ack: String? = nil, attempts: Int = 0) {
        self.mode = mode
        self.atMs = atMs
        self.ack = ack
        self.attempts = attempts
    }

    enum CodingKeys: String, CodingKey { case mode, atMs = "at_ms", ack, attempts }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(mode, forKey: .mode)
        try c.encode(atMs, forKey: .atMs)
        try c.encode(ack, forKey: .ack)
        try c.encode(attempts, forKey: .attempts)
    }
}

#if !RING_J_TEST
/// The ring's answer to a switch.
public enum SensorAck: Equatable, Sendable {
    case status(UInt8)
    /// `2f 02 2f xx`: the ring refused the command itself.
    case refused(UInt8)
    case none

    var text: String {
        switch self {
        case .status(let x): return "\(x)"
        case .refused(let x): return "refused \(x)"
        case .none: return "no reply"
        }
    }
}

/// The ring's answer to a read of a sensor's mode.
public enum SensorAnswer: Equatable, Sendable {
    /// `rest`: the bytes after the mode, for the log only.
    case mode(UInt8, rest: [UInt8])
    /// A reply for this sensor too short to hold the known fields.
    case odd(count: Int)
    case refused(UInt8)
    case silent
    case lost
    case notAllowed

    public var mode: Int? {
        if case .mode(let mode, _) = self { return Int(mode) }
        return nil
    }

    /// Decimal, each number after a word, so that the log's scrubber sees no frame.
    var text: String {
        switch self {
        case .mode(let mode, let rest):
            return "mode \(mode)" + zip([", status ", ", state ", ", sub "], rest).map { $0 + "\($1)" }.joined()
        case .odd(let count): return "odd reply, \(count) bytes"
        case .refused(let x): return "refused \(x)"
        case .silent: return "no reply"
        case .lost: return "link lost"
        case .notAllowed: return "guard refused the frame"
        }
    }
}

/// One switch the owner asked for, and what came of it.
public struct SensorSwitch: Equatable, Sendable {
    public let sensor: RingSensor
    public let on: Bool
    /// The switch was written to the ring, or its write failed: it may have arrived.
    public var sent = false
    public var ack: SensorAck?
    /// The mode read back after it.
    public var readBack: SensorAnswer?
    public var attempts = 0
    /// `stopped`: the exchange ran to its end; anything else says what kept it from that.
    public var end = LiveEnd.stopped

    public init(_ sensor: RingSensor, on: Bool) {
        (self.sensor, self.on) = (sensor, on)
    }

    /// The switch's line in the sync log.
    func line(ended: String) -> String {
        "sensor \(sensor.name): switch \(on ? "on" : "off") \(sent ? "sent" : "not sent"), ack \(ack?.text ?? "none")"
            + ", read back: \(readBack?.text ?? "none"), attempts \(attempts), ended: \(ended)"
    }
}

enum SensorIO {
    /// A read's or a switch's wait. The drain's three reads add at most three of them, to a sync whose data is saved.
    static let replyMs: UInt64 = 1_000

    /// Asks the ring for one sensor's mode. Never throws and never latches: every failure is an answer.
    static func read(_ sensor: RingSensor, sender: CommandSender, access: SensorAccess, timeoutMs: UInt64 = replyMs) async -> SensorAnswer {
        do {
            let reply = try await sender.request(.featureStatus(feature: sensor.id), context: context(access), timeoutMs: timeoutMs) {
                answers($0, 0x21, sensor)
            }
            let p = reply.payload
            if p[0] == 0x2f { return .refused(p[1]) }
            guard p.count >= 5 else { return .odd(count: p.count) }
            return .mode(p[2], rest: Array(p[3...].prefix(3)))
        } catch LinkError.timeout {
            return .silent
        } catch is GuardError {
            return .notAllowed
        } catch {
            return .lost
        }
    }

    static func context(_ access: SensorAccess) -> SendContext {
        SendContext(inPairing: false, wizard: nil, sensors: access)
    }

    /// A `2f` reply `tag` for this sensor, or the refusal `2f 02 2f xx`.
    static func answers(_ frame: Frame, _ tag: UInt8, _ sensor: RingSensor) -> Bool {
        let p = frame.payload
        guard frame.tag == 0x2f, p.count >= 2 else { return false }
        return p[0] == tag && p[1] == sensor.id || p[0] == 0x2f && p.count == 2 && p[1] != 0x00
    }

    /// The drain's reads, after FINAL: each sensor once, until `goOn` says no or the link is lost. What was read goes into
    /// the ring's entry in one commit; one that fails only leaves the older values. One log line a sensor.
    static func readAll(serial: String, sender: CommandSender, deps: DrainDependencies, goOn: () -> Bool) async {
        var said: [(sensor: RingSensor, answer: SensorAnswer, atMs: UInt64)] = []
        for sensor in RingSensor.allCases where goOn() {
            let answer = await read(sensor, sender: sender, access: .read)
            said.append((sensor, answer, deps.clock.nowMs()))
            if answer == .lost { break }
        }
        guard !said.isEmpty else { return }
        let saved = try? deps.state.update { state in
            for (sensor, answer, atMs) in said { state.rings[serial]?.keep(answer, of: sensor, atMs: atMs) }
        }
        if saved == nil { deps.log.note("drain", "sensors: not saved") }
        for (sensor, answer, _) in said {
            let last = saved?.rings[serial]?.sensors?[sensor.rawValue]
            let ack = last?.ack ?? "none", attempts = last?.attempts ?? 0
            deps.log.note("drain", "sensor \(sensor.name): \(answer.text); last switch: ack \(ack), attempts \(attempts)")
        }
    }
}
#endif

extension RingState {
    /// Changes one sensor's entry, making it when there is none.
    mutating func change(_ sensor: RingSensor, _ body: (inout SensorState) -> Void) {
        var all = sensors ?? [:]
        body(&all[sensor.rawValue, default: SensorState()])
        sensors = all
    }

    #if !RING_J_TEST
    /// Keeps a mode the ring reported; any other answer changes nothing.
    mutating func keep(_ answer: SensorAnswer, of sensor: RingSensor, atMs: UInt64) {
        guard let mode = answer.mode else { return }
        change(sensor) { ($0.mode, $0.atMs) = (mode, atMs) }
    }
    #endif

    static let batteryLowPercent = 20
    /// Well above the reading's flicker of a point or two around 20, and any charge worth the name passes it.
    static let batteryAlertAgainPercent = 25

    /// METRICS-1: takes the ring's new level; true when the owner is to be told that it is low: at 20 or below, once,
    /// until a level of 25 or more was seen. A level over 100 is no level: it neither tells nor arms again. An entry from
    /// before the flag that is already at 20 or below counts as told, as its level does not fall below 20 now.
    mutating func takeBattery(percent: Int, atMs: UInt64) -> Bool {
        let told = batteryLowTold ?? batteryPercent.map { $0 <= Self.batteryLowPercent } ?? false
        (batteryPercent, batteryAtMs) = (percent, atMs)
        guard (0 ... 100).contains(percent) else {
            batteryLowTold = told
            return false
        }
        batteryLowTold = percent <= Self.batteryLowPercent || told && percent < Self.batteryAlertAgainPercent
        return percent <= Self.batteryLowPercent && !told
    }
}
