// The replies to the read commands (design v3 G, "Replies used below"): the firmware read `08 03 00 00 00`
// (tag 0x09), the product-info reads `18 03 08 00 10` and `18 03 18 00 10` (tag 0x19: the serial and the
// hardware id) and the battery read `0c 00` (tag 0x0d). They fill `RingState` and `WizardState` (`firmware`,
// `bootloader`, `api`, `hardware_id`) and `BatchHeader.Battery`.
//
// The byte layouts are the ones the reference's tests read (open_oura device.rs; the vectors are ported in
// DrainReplyTests). A single reply of this kind is split with `FrameParser.parse(_, lenient: true)`, which
// takes the padded product-info frame as it is (G2, "Frames").

/// The firmware reply: four version triples and the Bluetooth MAC.
public struct FirmwareInfo: Equatable, Sendable {
    /// payload[0..3], written "a.b.c" in decimal.
    public var api: String
    /// payload[3..6].
    public var firmware: String
    /// payload[6..9].
    public var bootloader: String
    /// payload[9..12], the Bluetooth stack.
    public var btStack: String
    /// payload[12..18] reversed, lowercase hex pairs joined by ":".
    public var mac: String

    public init(api: String, firmware: String, bootloader: String, btStack: String, mac: String) {
        self.api = api
        self.firmware = firmware
        self.bootloader = bootloader
        self.btStack = btStack
        self.mac = mac
    }
}

public enum Replies {
    /// The firmware reply: tag 0x09 with at least 18 payload bytes; nil for any other frame.
    public static func firmware(_ frame: Frame) -> FirmwareInfo? {
        let p = frame.payload
        guard frame.tag == 0x09, p.count >= 18 else { return nil }
        func version(_ range: Range<Int>) -> String { p[range].map { String($0) }.joined(separator: ".") }
        let mac = p[12 ..< 18].reversed().map { byte in
            let digits = Array("0123456789abcdef")
            return String([digits[Int(byte >> 4)], digits[Int(byte & 0x0f)]])
        }.joined(separator: ":")
        return FirmwareInfo(api: version(0 ..< 3), firmware: version(3 ..< 6), bootloader: version(6 ..< 9),
                            btStack: version(9 ..< 12), mac: mac)
    }

    /// The text of a product-info reply (the serial or the hardware id): tag 0x19, a status byte 00, then the
    /// text. Trailing NUL bytes are dropped, then white space at both ends; bytes that are not UTF-8 become
    /// U+FFFD. Nil for another tag, an empty payload, a status other than 00, or an empty text. The caller
    /// checks the text against what it needs (the wizard compares the serial; the header sanitises the
    /// hardware id as free text).
    public static func productText(_ frame: Frame) -> String? {
        let p = frame.payload
        guard frame.tag == 0x19, let status = p.first, status == 0x00 else { return nil }
        var bytes = Array(p.dropFirst())
        while bytes.last == 0x00 { bytes.removeLast() }
        let text = String(decoding: bytes, as: UTF8.self).trimmingWhiteSpace()
        return text.isEmpty ? nil : text
    }

    /// The battery reply: tag 0x0d with at least three payload bytes (percent, charging_progress,
    /// charging_recommended); nil for any other frame. `atMs` is the phone time at which it arrived. A percent
    /// above 100 is kept as read; `BatchHeader.json()` writes such a battery as null (C3-A2).
    public static func battery(_ frame: Frame, atMs: UInt64) -> BatchHeader.Battery? {
        let p = frame.payload
        guard frame.tag == 0x0d, p.count >= 3 else { return nil }
        return BatchHeader.Battery(percent: Int(p[0]), chargingProgress: p[1], chargingRecommended: p[2], atMs: atMs)
    }
}

extension String {
    /// The string without Unicode white space (including new lines) at either end. Written here so that
    /// RingCore does not depend on Foundation's `CharacterSet` for it.
    func trimmingWhiteSpace() -> String {
        let scalars = unicodeScalars
        guard let first = scalars.firstIndex(where: { !$0.properties.isWhitespace }),
              let last = scalars.lastIndex(where: { !$0.properties.isWhitespace })
        else { return "" }
        return String(scalars[first ... last])
    }
}
