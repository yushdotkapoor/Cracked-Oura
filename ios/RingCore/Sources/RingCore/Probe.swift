// The keyless probe `0c 00` and the classes of its reply (amendment 1 G1-1).

public enum ProbeClass: String, Sendable {
    /// `2f 02 2f 02`: the ring reports the factory-reset state (evidence A).
    case r02
    /// `2f 02 2f 01` or `2f 02 2f 03`: the ring holds a key.
    case keyed
    /// A 0x0d battery reply: percent, charging_progress and charging_recommended at payload[0..2].
    case battery
    /// Anything else: the wizard stops and shows the bytes.
    case other

    /// The class of one reply frame. Each class is an exact form; anything that is not exactly one of
    /// them, including a 0x0d frame with fewer than the three battery bytes, is `.other`.
    public static func classify(_ frame: Frame) -> ProbeClass {
        switch (frame.tag, frame.payload) {
        case (0x2f, [0x2f, 0x02]): return .r02
        case (0x2f, [0x2f, 0x01]), (0x2f, [0x2f, 0x03]): return .keyed
        case (0x0d, let payload) where payload.count >= 3: return .battery
        default: return .other
        }
    }

    /// A reply to the keyless probe: a 0x0d frame, a `2f … 2f` status, or a frame of any tag other than 0x2f
    /// and 0x25 (classified `OTHER`). A 0x2f reply to another 0x2f command is not taken for it, nor is a 0x25
    /// frame, the install's reply: one that comes after R9's 5 s is ignored and the probe decides (review m3).
    public static func isReply(_ frame: Frame) -> Bool {
        frame.tag != 0x25 && (frame.tag == 0x0d || frame.tag != 0x2f || frame.payload.first == 0x2f)
    }
}

/// What the keyed ring answered to the keyless probe in test J3.
public enum KeyedProbeReply: Sendable {
    case refused, battery, unknown
}

/// Set from test J3 on 2026-12-10: the owner's keyed Ring 5 (firmware 2.2.12) answered `0c 00` with
/// `2f 02 2f 01`, both off the charger and on it. While it is not `.refused`, a battery reply to the probe cannot
/// tell a keyed ring from a reset one: the wizard does not start its reset part, and one already past R2 stops
/// at R6 on a battery reply (amendment 1 G1-1, WP-P).
public let KEYED_PROBE_REPLY: KeyedProbeReply = .refused
