// The upload body (design v3 A1, A2): the batch header in its one canonical form (amendment 1 A2-2,
// amendment 2 B-A2, B-A3, amendment 3 C3-A2), the ORB1 container (amendment 2 B-A1), the split of a fetch
// into batches (amendment 1 G2-4) and the zone-name rule (amendment 14 G-4).

import Foundation

/// Values below this are JSON integers the server accepts (A2: 0 <= x < 2^53).
let integerLimit: UInt64 = 1 << 53
/// `utc_offset_s` range (amendment 1 A2-1).
let utcOffsetLimit = 50400
/// Strings are at most 64 Unicode scalars (amendment 2 B-A2).
let maxStringScalars = 64
/// At most this many `tz_log` entries are written: the newest (amendment 3 C3-A2).
let maxTzLog = 64

/// The header of one batch. `json()` writes the canonical form; the stored values are written through the
/// rules below, so that no value the app holds can produce a header the server refuses for ever.
public struct BatchHeader: Equatable, Sendable {
    public struct Ring: Equatable, Sendable {
        public var serial: String
        public var hardwareId: String?
        public var firmware: String?
        public var bootloader: String?
        public var api: String?

        public init(serial: String, hardwareId: String?, firmware: String?, bootloader: String?, api: String?) {
            self.serial = serial
            self.hardwareId = hardwareId
            self.firmware = firmware
            self.bootloader = bootloader
            self.api = api
        }
    }

    public struct Session: Equatable, Sendable {
        public var id: String
        public var seq: Int
        public var final: Bool
        public var cursorStartMs: UInt64
        public var cursorEndMs: UInt64
        public var capturedAtMs: UInt64

        public init(id: String, seq: Int, final: Bool, cursorStartMs: UInt64, cursorEndMs: UInt64, capturedAtMs: UInt64) {
            self.id = id
            self.seq = seq
            self.final = final
            self.cursorStartMs = cursorStartMs
            self.cursorEndMs = cursorEndMs
            self.capturedAtMs = capturedAtMs
        }
    }

    public struct Phone: Equatable, Sendable {
        public var timeMs: UInt64
        public var tz: String
        public var utcOffsetS: Int
        public var app: String
        public var os: String
        public var model: String

        public init(timeMs: UInt64, tz: String, utcOffsetS: Int, app: String, os: String, model: String) {
            self.timeMs = timeMs
            self.tz = tz
            self.utcOffsetS = utcOffsetS
            self.app = app
            self.os = os
            self.model = model
        }
    }

    public struct Battery: Equatable, Sendable {
        public var percent: Int
        public var chargingProgress: UInt8
        public var chargingRecommended: UInt8
        public var atMs: UInt64

        public init(percent: Int, chargingProgress: UInt8, chargingRecommended: UInt8, atMs: UInt64) {
            self.percent = percent
            self.chargingProgress = chargingProgress
            self.chargingRecommended = chargingRecommended
            self.atMs = atMs
        }
    }

    public struct ClockSet: Equatable, Sendable {
        public var unixS: UInt64
        public var tzByte: UInt8
        public var atMs: UInt64

        public init(unixS: UInt64, tzByte: UInt8, atMs: UInt64) {
            self.unixS = unixS
            self.tzByte = tzByte
            self.atMs = atMs
        }
    }

    public struct Anchor: Equatable, Sendable {
        public var ringMs: UInt64
        public var unixMs: UInt64

        public init(ringMs: UInt64, unixMs: UInt64) {
            self.ringMs = ringMs
            self.unixMs = unixMs
        }
    }

    public var batchId: String
    public var ring: Ring
    public var session: Session
    public var phone: Phone
    public var battery: Battery?
    public var clockSet: ClockSet?
    public var anchor: Anchor?
    /// The pending time-zone log, oldest first. Only the newest 64 are written.
    public var tzLog: [TzEntry]

    public init(batchId: String, ring: Ring, session: Session, phone: Phone, battery: Battery?, clockSet: ClockSet?,
                anchor: Anchor?, tzLog: [TzEntry]) {
        self.batchId = batchId
        self.ring = ring
        self.session = session
        self.phone = phone
        self.battery = battery
        self.clockSet = clockSet
        self.anchor = anchor
        self.tzLog = tzLog
    }

    /// The `at_ms` of every `tz_log` entry `json()` writes, as held (not as written): the value for
    /// `OutboxEntry.tzAtMs` (amendment 14 G-3).
    public var carriedTzAtMs: [UInt64] {
        tzLog.suffix(maxTzLog).map(\.atMs)
    }

    /// The canonical header (amendment 1 A2-2): keys in ascending byte order at every level, no whitespace,
    /// integers in decimal, strings as raw UTF-8 with no escape sequences, every key present and `null` for
    /// an absent value, `"v":1`. This equals Python's
    /// `json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False)` of the same values.
    ///
    /// Rules applied while writing (C3-A2, B-A2, A2-2), so that the server never refuses the header:
    /// - free text (`app`, `os`, `model`, and the ring's `hardware_id`, `firmware`, `bootloader`, `api`):
    ///   `"`, `\`, U+007F and every scalar below U+0020 become `?`, then cut to 64 scalars;
    /// - zone names (`phone.tz`, `tz_log[].tz`): `ZoneName.sanitised`;
    /// - identifiers (`batch_id`, `session.id`, `ring.serial`): every scalar outside `A-Z a-z 0-9 -` becomes
    ///   `?`, then cut to 64 scalars; the two UUIDs are written in lower case. A valid value is unchanged;
    ///   an invalid one stays invalid but cannot break the JSON or add a bracket;
    /// - `tz_log`: only the newest 64 entries;
    /// - `utc_offset_s`: clamped to -50400...50400;
    /// - `battery`: `null` when `percent` is outside 0...100 or `at_ms` is 2^53 or more;
    /// - `clock_set`, `anchor`: `null` when one of their integers is 2^53 or more; `anchor` also when
    ///   `final` is false (A2: an anchor is allowed only in the final batch);
    /// - every other integer is clamped to 0...2^53 - 1.
    public func json() -> [UInt8] {
        var anchorJSON = "null"
        if let a = anchor, session.final, a.ringMs < integerLimit, a.unixMs < integerLimit {
            anchorJSON = object([("ring_ms", int(a.ringMs)), ("unix_ms", int(a.unixMs))])
        }
        var batteryJSON = "null"
        if let b = battery, (0 ... 100).contains(b.percent), b.atMs < integerLimit {
            batteryJSON = object([
                ("at_ms", int(b.atMs)),
                ("charging_progress", String(b.chargingProgress)),
                ("charging_recommended", String(b.chargingRecommended)),
                ("percent", String(b.percent)),
            ])
        }
        var clockSetJSON = "null"
        if let c = clockSet, c.unixS < integerLimit, c.atMs < integerLimit {
            clockSetJSON = object([("at_ms", int(c.atMs)), ("tz_byte", String(c.tzByte)), ("unix_s", int(c.unixS))])
        }
        let phoneJSON = object([
            ("app", string(HeaderText.freeText(phone.app))),
            ("model", string(HeaderText.freeText(phone.model))),
            ("os", string(HeaderText.freeText(phone.os))),
            ("time_ms", int(phone.timeMs)),
            ("tz", string(ZoneName.sanitised(phone.tz))),
            ("utc_offset_s", offset(phone.utcOffsetS)),
        ])
        let ringJSON = object([
            ("api", optional(ring.api)),
            ("bootloader", optional(ring.bootloader)),
            ("firmware", optional(ring.firmware)),
            ("hardware_id", optional(ring.hardwareId)),
            ("serial", string(HeaderText.identifier(ring.serial, lowercase: false))),
        ])
        let sessionJSON = object([
            ("captured_at_ms", int(session.capturedAtMs)),
            ("cursor_end_ms", int(session.cursorEndMs)),
            ("cursor_start_ms", int(session.cursorStartMs)),
            ("final", session.final ? "true" : "false"),
            ("id", string(HeaderText.identifier(session.id, lowercase: true))),
            ("seq", String(min(max(session.seq, 0), Int(integerLimit - 1)))),
        ])
        let tzLogJSON = "[" + tzLog.suffix(maxTzLog).map { entry in
            object([
                ("at_ms", int(entry.atMs)),
                ("tz", string(ZoneName.sanitised(entry.tz))),
                ("utc_offset_s", offset(entry.utcOffsetS)),
            ])
        }.joined(separator: ",") + "]"
        let top = object([
            ("anchor", anchorJSON),
            ("batch_id", string(HeaderText.identifier(batchId, lowercase: true))),
            ("battery", batteryJSON),
            ("clock_set", clockSetJSON),
            ("phone", phoneJSON),
            ("ring", ringJSON),
            ("session", sessionJSON),
            ("tz_log", tzLogJSON),
            ("v", "1"),
        ])
        return Array(top.utf8)
    }

    /// Members are given in ascending key order; the order is checked in the tests, not sorted here.
    private func object(_ members: [(String, String)]) -> String {
        "{" + members.map { "\"\($0.0)\":\($0.1)" }.joined(separator: ",") + "}"
    }

    private func string(_ value: String) -> String { "\"" + value + "\"" }

    private func optional(_ value: String?) -> String {
        value.map { string(HeaderText.freeText($0)) } ?? "null"
    }

    private func int(_ value: UInt64) -> String { String(min(value, integerLimit - 1)) }

    private func offset(_ value: Int) -> String { String(min(max(value, -utcOffsetLimit), utcOffsetLimit)) }
}

/// The string rules of the header.
enum HeaderText {
    /// Free text (amendment 1 A2-2): `"`, `\`, U+007F and every scalar below U+0020 become `?`; then the
    /// value is cut to 64 Unicode scalars (amendment 2 B-A3; not grapheme clusters).
    static func freeText(_ value: String) -> String {
        map(value) { u in u == "\"" || u == "\\" || u.value == 0x7f || u.value < 0x20 ? "?" : u }
    }

    /// An identifier: every scalar outside `A-Z a-z 0-9 -` becomes `?`, then cut to 64 scalars.
    static func identifier(_ value: String, lowercase: Bool) -> String {
        map(value) { u in
            switch u.value {
            case 0x41 ... 0x5a: return lowercase ? Unicode.Scalar(u.value + 0x20)! : u
            case 0x61 ... 0x7a, 0x30 ... 0x39, 0x2d: return u
            default: return "?"
            }
        }
    }

    static func map(_ value: String, _ transform: (Unicode.Scalar) -> Unicode.Scalar) -> String {
        var out = String.UnicodeScalarView()
        for u in value.unicodeScalars.prefix(maxStringScalars) { out.append(transform(u)) }
        return String(out)
    }
}

/// Zone names (amendment 3 C3-A2), sanitised in RingCore in one place (amendment 14 G-4).
public enum ZoneName {
    /// Every Unicode scalar outside `A-Z a-z 0-9 _ + - /` becomes `?`, then the name is cut to 64 scalars;
    /// an empty name becomes `?`. The result is ASCII and never holds a quote, a control character or a bracket.
    public static func sanitised(_ name: String) -> String {
        let out = HeaderText.map(name) { u in
            switch u.value {
            case 0x41 ... 0x5a, 0x61 ... 0x7a, 0x30 ... 0x39, 0x5f, 0x2b, 0x2d, 0x2f: return u
            default: return "?"
            }
        }
        return out.isEmpty ? "?" : out
    }
}

/// The ORB1 container (design v3 A1). All integers little-endian.
public enum BatchFile {
    static let magic: [UInt8] = Array("ORB1".utf8)
    /// Bit 0: `ring_ms` is the millisecond value of the extended fetch; bit 1: `ctl` holds the bundle's
    /// control byte. The app has this one case only (amendment 2 B-A1).
    static let flags: UInt8 = 0x03

    /// `"ORB1" | u32 header_len | header | u32 record_count | records`, each record
    /// `u64 ring_ms | u8 tag | u8 ctl | u8 flags | u8 body_len | body`, with flags 0x03 and the record's
    /// `ctl` as delivered. The header is written as given. A record body is at most 255 bytes (the envelope
    /// parser cannot deliver a longer one); a longer body is a programming error and traps.
    public static func encode(headerJSON: [UInt8], records: [RingRecord]) -> [UInt8] {
        var out = magic
        out.reserveCapacity(12 + headerJSON.count + records.reduce(0) { $0 + 12 + $1.body.count })
        out += littleEndian32(headerJSON.count)
        out += headerJSON
        out += littleEndian32(records.count)
        for record in records {
            precondition(record.body.count <= 255, "a record body is at most 255 bytes")
            out += littleEndian(record.ringMs)
            out += [record.tag, record.ctl, flags, UInt8(record.body.count)]
            out += record.body
        }
        return out
    }

    /// The ring serial in the header of a batch body, for an orphan file found at launch (C3-G3). Nil when
    /// the container prefix is not ORB1 with a header length of 2...16384 that fits the body, when the
    /// header is not a JSON object, or when `ring.serial` is not a string matching `^[A-Za-z0-9]{1,32}$`.
    public static func serial(ofBody body: [UInt8]) -> String? {
        guard body.count >= 8, Array(body[0 ..< 4]) == magic else { return nil }
        let headerLength = Int(body[4]) | Int(body[5]) << 8 | Int(body[6]) << 16 | Int(body[7]) << 24
        guard (2 ... 16384).contains(headerLength), body.count - 8 >= headerLength else { return nil }
        let header = Data(body[8 ..< 8 + headerLength])
        guard let object = try? JSONSerialization.jsonObject(with: header) as? [String: Any],
              let ring = object["ring"] as? [String: Any],
              let serial = ring["serial"] as? String,
              (1 ... 32).contains(serial.unicodeScalars.count),
              serial.unicodeScalars.allSatisfy({ ("A" ... "Z").contains($0) || ("a" ... "z").contains($0) || ("0" ... "9").contains($0) })
        else { return nil }
        return serial
    }

    private static func littleEndian32(_ value: Int) -> [UInt8] {
        precondition(value >= 0 && value <= Int(UInt32.max))
        return (0 ..< 4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }
}

/// Splitting the new records of one accepted fetch into batches (amendment 1 G2-4).
public enum BatchSplit {
    static let maxRecords = 8000
    static let maxBytes = 1_900_000

    /// The records in delivery order, cut into parts: a part is closed before the record that would make it
    /// exceed 8,000 records or 1,900,000 bytes (12 bytes plus the body length for each record). No records
    /// give no parts.
    public static func parts(_ records: [RingRecord]) -> [[RingRecord]] {
        var parts: [[RingRecord]] = []
        var current: [RingRecord] = []
        var bytes = 0
        for record in records {
            let size = 12 + record.body.count
            if !current.isEmpty && (current.count + 1 > maxRecords || bytes + size > maxBytes) {
                parts.append(current)
                current = []
                bytes = 0
            }
            current.append(record)
            bytes += size
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }
}
