// The J test build's one run (design v3 J, tests J1 to J4), on the ring while it still holds the Oura app's
// key. The owner's steps are in docs/dev/ring-device-tests.md.
//
// One connection: J1's reads (firmware, serial, hardware id), then J3's `0c 00`, then J4's four read-only
// probes, then J2's nonce request, which is never answered; then the disconnect. `0c 00` comes straight after
// the reads because R5 and R6 send them in that order on reset day, so J3 sees the keyed ring as R6 will see
// the reset one. The nonce request is last: should a keyed ring end an unauthenticated link after a nonce it
// does not see answered, J4 has already run. Every frame goes through CommandSender, so through the
// Allowlist, which in this build holds only these nine. After each frame the run keeps every notification
// until 1 s passes without one (5 s for the first).
//
// The report is for a public paste. It gives each reply's tag, length and bytes, except: the nonce (counted,
// never shown), the serial (its shape only; the page shows the serial apart, for `cli ring authorise`), and
// the Bluetooth address in the firmware reply. A run of bytes equal to the serial is cut from every reply.
// When no serial is recognised (`serialFrame`) it fails closed: no product-info text is shown, and every
// printable run of six or more bytes in any reply is shown by its shape only.

#if RING_J_TEST
import Foundation

public enum JTest {
    public struct Result: Equatable, Sendable {
        /// The report, safe to paste.
        public var text: String
        /// The ring's serial, for the page only; nil when the ring did not give one.
        public var serial: String?
        /// What J3's reply sets `KEYED_PROBE_REPLY` to.
        public var keyedProbeReply: KeyedProbeReply
    }

    /// What the transport and the sender log during a run (`ready`, ATT errors, `link ended`): the report's
    /// last line. The page gives the same object to the transport it makes.
    public final class Notes: Log, @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []

        public init() {}

        public func note(_ category: String, _ message: String) {
            lock.withLock { lines.append("\(category): \(message)") }
        }

        var all: [String] { lock.withLock { lines } }
    }

    /// The J set, in the order sent.
    static let steps: [(name: String, command: Command)] = [
        ("J1 firmware", .firmware),
        ("J1 serial", .serial),
        ("J1 hardware id", .hardwareId),
        ("J3 keyless probe", .battery),
        ("J4 bundling status", .featureStatus(feature: 0x05)),
        ("J4 daytime heart rate status", .featureStatus(feature: 0x02)),
        ("J4 capabilities, page 0", .capabilities(page: 0x00)),
        ("J4 capabilities, page 1", .capabilities(page: 0x01)),
        ("J2 nonce request", .nonce),
    ]

    /// What one frame brought back.
    struct Exchange: Sendable {
        let name: String
        let command: Command
        var writeError: String?
        /// Each notification with the milliseconds from the write to its arrival.
        var notifications: [(afterMs: UInt64, bytes: [UInt8])] = []
        var lost = false
    }

    public static func run(transport: RingTransport, clock: RingClock, digest: RingDigest, notes: Notes) async -> Result {
        await run(transport: transport, clock: clock, digest: digest, notes: notes,
                  connectTimeoutMs: 60_000, firstReplyMs: 5_000, quietMs: 1_000)
    }

    /// The run with its bounds as arguments, so that the tests need not wait seconds.
    static func run(transport: RingTransport, clock: RingClock, digest: RingDigest, notes: Notes,
                    connectTimeoutMs: UInt64, firstReplyMs: UInt64, quietMs: UInt64) async -> Result {
        let sender = CommandSender(transport: transport, clock: clock, digest: digest, log: notes)
        let started = clock.nowMs()
        let opened = await RingLink.withConnection(transport: transport, clock: clock, connectTimeoutMs: connectTimeoutMs,
                                                   sender: sender) { link in
            let connectedAfterMs = clock.nowMs() - started
            let insecure = transport.lastAttErrorWasInsufficientSecurity
            var done: [Exchange] = []
            for step in steps {
                let exchange = await exchange(step, sender, link, clock, firstReplyMs: firstReplyMs, quietMs: quietMs)
                done.append(exchange)
                if exchange.lost { break }
            }
            return (connectedAfterMs, insecure, done)
        }
        let total = clock.nowMs() - started
        switch opened {
        case .ran(let (connectedAfterMs, insecure, done)):
            return report(done, connectedAfterMs: connectedAfterMs, insecure: insecure, totalMs: total, notes: notes.all)
        case .connectFailed:
            return Result(text: header + "connect: failed after \(total) ms; nothing was sent\n" + noteLine(notes.all),
                          serial: nil, keyedProbeReply: .unknown)
        case .connectTimedOut:
            return Result(text: header + "connect: no ring within \(total / 1000) s; nothing was sent\n" + noteLine(notes.all),
                          serial: nil, keyedProbeReply: .unknown)
        }
    }

    private static func exchange(_ step: (name: String, command: Command), _ sender: CommandSender, _ link: RingLink,
                                 _ clock: RingClock, firstReplyMs: UInt64, quietMs: UInt64) async -> Exchange {
        var record = Exchange(name: step.name, command: step.command)
        link.dropNotifications()
        let sentAt = clock.nowMs()
        do {
            try await sender.send(step.command, context: SendContext(inPairing: false, wizard: nil))
        } catch {
            record.writeError = "\(error)"
            return record
        }
        var timer = link.arm(afterMs: firstReplyMs)
        defer { link.disarm(timer) }
        while true {
            switch await link.next() {
            case .notification(let bytes):
                record.notifications.append((clock.nowMs() - sentAt, bytes))
                link.disarm(timer)
                timer = link.arm(afterMs: quietMs)
            case .timeout(let id) where id == timer:
                return record
            case .lost:
                record.lost = true
                return record
            default:
                continue
            }
        }
    }

    static let header = "Ring J test (design v3 J, tests J1 to J4). Paste all of it back.\n"

    static func noteLine(_ notes: [String]) -> String {
        "notes: " + (notes.isEmpty ? "none" : notes.joined(separator: " | ")) + "\n"
    }

    static func report(_ done: [Exchange], connectedAfterMs: UInt64, insecure: Bool, totalMs: UInt64,
                       notes: [String]) -> Result {
        let found = serialFrame(done)
        let serial = found.flatMap(Replies.productText)
        let serialBytes = found.map(rawText).flatMap { $0.count >= 4 ? $0 : nil }
        var lines = ["connect: ready after \(connectedAfterMs) ms; insufficient security seen: \(insecure ? "yes" : "no")"]
        for exchange in done {
            lines.append("\(exchange.name): sent \(hex(exchange.command.encoded()))")
            if let error = exchange.writeError { lines.append("  the write failed: \(error)") }
            for (afterMs, bytes) in exchange.notifications {
                lines.append("  after \(afterMs) ms: " + describe(bytes, step: exchange.command, serial: serialBytes))
            }
            if exchange.writeError == nil, exchange.notifications.isEmpty { lines.append("  no reply") }
            if exchange.lost { lines.append("  the link was lost") }
        }
        let j3 = keyedProbeReply(done.first { $0.command == .battery })
        lines.append("disconnected; \(totalMs) ms in all")
        lines.append("J3 result: KEYED_PROBE_REPLY = .\(j3.value) (\(j3.why))")
        return Result(text: header + lines.joined(separator: "\n") + "\n" + noteLine(notes), serial: serial,
                      keyedProbeReply: j3.value)
    }

    /// The serial's reply: the run's first product-info frame (tag 0x19, status 00, some text), and only when it
    /// came in the serial read's own window. Outside it, it could be the hardware id's reply, in either order, so
    /// none is taken and the report fails closed (the owner runs again).
    static func serialFrame(_ done: [Exchange]) -> Frame? {
        let texts: [(step: Command, frame: Frame)] = done.flatMap { exchange in
            exchange.notifications.flatMap { frames($0.bytes) }.filter { Replies.productText($0) != nil }
                .map { (exchange.command, $0) }
        }
        guard let first = texts.first, first.step == .serial else { return nil }
        return first.frame
    }

    /// A product-info frame's text as it arrived: the bytes after the status, without NUL or white space at
    /// either end. The serial is cut as these bytes, so a text that is not UTF-8 is cut too.
    static func rawText(_ frame: Frame) -> [UInt8] {
        let blank: Set<UInt8> = [0x00, 0x09, 0x0a, 0x0d, 0x20]
        var bytes = frame.payload.dropFirst().drop { blank.contains($0) }
        while let last = bytes.last, blank.contains(last) { bytes.removeLast() }
        return Array(bytes)
    }

    /// J3: `.refused` when the first reply the wizard's R6 would take is a refusal (`2f 02 2f 01` or `03`),
    /// `.battery` when it is a battery frame, else `.unknown` (design v3 J3; amendment 1 G1-1).
    static func keyedProbeReply(_ exchange: Exchange?) -> (value: KeyedProbeReply, why: String) {
        guard let exchange else { return (.unknown, "J3 did not run") }
        guard let frame = exchange.notifications.lazy.flatMap({ frames($0.bytes) }).first(where: ProbeClass.isReply) else {
            return (.unknown, "no reply to 0c 00")
        }
        switch ProbeClass.classify(frame) {
        case .keyed: return (.refused, "the ring refused 0c 00 with \(hex(frame.encoded()))")
        case .battery: return (.battery, "the ring answered 0c 00 with a battery frame")
        case .r02: return (.unknown, "the ring answered 2f 02 2f 02, the reset ring's reply, while it holds a key")
        case .other: return (.unknown, "the reply to 0c 00 is of no known class")
        }
    }

    /// One notification as the report shows it: its frames, split as `CommandSender.request` splits them.
    static func describe(_ bytes: [UInt8], step: Command, serial: [UInt8]?) -> String {
        let parsed = frames(bytes)
        guard !parsed.isEmpty else {
            let secret = step == .serial || step == .nonce
            return "\(bytes.count) bytes that are not whole frames" + (secret ? " [not shown]" : ": " + masked(bytes, serial))
        }
        return parsed.map { describe($0, step: step, serial: serial) }.joined(separator: " | ")
    }

    static func describe(_ frame: Frame, step: Command, serial: [UInt8]?) -> String {
        let p = frame.payload
        let head = hex([frame.tag, UInt8(p.count)])
        if frame.tag == 0x2f, p.first == 0x2c {
            let count = p.count - 1
            return "\(head) 2c [\(count) bytes not shown: the nonce]; J2 wants 15: \(count == 15 ? "ok" : "NOT 15")"
        }
        // The serial's reply wherever it came, and with no serial recognised every product-info reply.
        if frame.tag == 0x19, step == .serial || serial.map({ contains(p, $0) }) ?? true {
            var text = Array(p.dropFirst())
            var zeros = 0
            while text.last == 0x00 {
                text.removeLast()
                zeros += 1
            }
            let status = p.first.map(hexByte) ?? "none"
            return "\(head), status \(status), text of \(text.count) bytes shaped \(shape(text)), then \(zeros) zero bytes"
                + (serial == nil ? " [not shown: no serial was recognised, so no product-info text is]"
                    : " [the serial is on the page, not here]")
        }
        if frame.tag == 0x09, p.count >= 18 {
            var line = "\(head) \(hex(Array(p[0 ..< 12]))) [6 bytes not shown: the Bluetooth address]"
            if p.count > 18 { line += " \(masked(Array(p[18...]), serial))" }
            if let info = Replies.firmware(frame) {
                line += "; api \(info.api), firmware \(info.firmware), bootloader \(info.bootloader), bt stack \(info.btStack)"
            }
            return line
        }
        var line = masked(frame.encoded(), serial)
        if frame.tag == 0x19, let text = Replies.productText(frame), serial.map({ !contains(Array(text.utf8), $0) }) ?? true {
            line += "; text \"\(text)\""
        }
        return line
    }

    /// The frames of one notification, split leniently as `CommandSender.request` does; none when it fails.
    static func frames(_ bytes: [UInt8]) -> [Frame] {
        (try? FrameParser.parse(bytes, lenient: true)) ?? []
    }

    /// `bytes` in hex, with every run equal to `serial` cut; with no serial, every printable run of six or more
    /// bytes is shown by its shape only, as any of them may be the serial.
    static func masked(_ bytes: [UInt8], _ serial: [UInt8]?) -> String {
        var parts: [String] = []
        var plain: [UInt8] = []
        var i = 0
        func flush() {
            if !plain.isEmpty { parts.append(hex(plain)) }
            plain = []
        }
        while i < bytes.count {
            let printable = bytes[i...].prefix { (0x20 ... 0x7e).contains($0) }
            if let serial, !serial.isEmpty, bytes[i...].starts(with: serial) {
                flush()
                parts.append("[the serial, not shown]")
                i += serial.count
            } else if serial == nil, printable.count >= 6 {
                flush()
                parts.append("[\(printable.count) printable bytes shaped \(shape(Array(printable)))]")
                i += printable.count
            } else {
                plain.append(bytes[i])
                i += 1
            }
        }
        flush()
        return parts.joined(separator: " ")
    }

    private static func contains(_ bytes: [UInt8], _ part: [UInt8]) -> Bool {
        !part.isEmpty && bytes.indices.contains { bytes[$0...].starts(with: part) }
    }

    /// A text's shape: `A` for a letter, `9` for a digit, any other byte as `?`.
    static func shape(_ bytes: [UInt8]) -> String {
        String(bytes.map { b -> Character in
            switch b {
            case UInt8(ascii: "A") ... UInt8(ascii: "Z"), UInt8(ascii: "a") ... UInt8(ascii: "z"): return "A"
            case UInt8(ascii: "0") ... UInt8(ascii: "9"): return "9"
            default: return "?"
            }
        })
    }

    static func hexByte(_ b: UInt8) -> String {
        let digits = Array("0123456789abcdef")
        return String([digits[Int(b >> 4)], digits[Int(b & 0x0f)]])
    }

    static func hex(_ bytes: [UInt8]) -> String { bytes.map(hexByte).joined(separator: " ") }
}
#endif
