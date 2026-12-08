// The batch header's canonical form (amendment 1 A2-2; amendment 2 B-A2, B-A3; amendment 3 C3-A2;
// amendment 14 G-3, G-4).

import Foundation
import RingCore
import XCTest

final class CodecBatchHeaderTests: XCTestCase {
    /// The header vector of amendment 1 A2-2: 774 bytes, one line, ASCII.
    static let headerVector = #"{"anchor":{"ring_ms":1221517694,"unix_ms":1798761600100},"batch_id":"00000000-0000-4000-8000-000000000002","battery":{"at_ms":1798761590000,"charging_progress":0,"charging_recommended":0,"percent":95},"clock_set":null,"phone":{"app":"1.0 (1)","model":"iPhone15,2","os":"iOS 17.5","time_ms":1798761600456,"tz":"America/St_Johns","utc_offset_s":-12600},"ring":{"api":"1.2.3","bootloader":null,"firmware":"2.10.4","hardware_id":"HW5TEST","serial":"SYNTHETIC0001"},"session":{"captured_at_ms":1798761600123,"cursor_end_ms":1221517694,"cursor_start_ms":1221433268,"final":true,"id":"00000000-0000-4000-8000-0000000000a1","seq":3},"tz_log":[{"at_ms":1798700000000,"tz":"Europe/Lisbon","utc_offset_s":0},{"at_ms":1798750000000,"tz":"America/St_Johns","utc_offset_s":-12600}],"v":1}"#
    static let headerVectorSha256 = "f7c9454e087b1672e81ae3aeca8af29bf52209e95828912e0f8d648d6c3913f4"

    /// The values of the header vector (amendment 1 A2-2).
    static func vectorHeader() -> BatchHeader {
        BatchHeader(
            batchId: "00000000-0000-4000-8000-000000000002",
            ring: .init(serial: "SYNTHETIC0001", hardwareId: "HW5TEST", firmware: "2.10.4", bootloader: nil, api: "1.2.3"),
            session: .init(id: "00000000-0000-4000-8000-0000000000a1", seq: 3, final: true,
                           cursorStartMs: 1221433268, cursorEndMs: 1221517694, capturedAtMs: 1798761600123),
            phone: .init(timeMs: 1798761600456, tz: "America/St_Johns", utcOffsetS: -12600,
                         app: "1.0 (1)", os: "iOS 17.5", model: "iPhone15,2"),
            battery: .init(percent: 95, chargingProgress: 0, chargingRecommended: 0, atMs: 1798761590000),
            clockSet: nil,
            anchor: .init(ringMs: 1221517694, unixMs: 1798761600100),
            tzLog: [TzEntry(atMs: 1798700000000, tz: "Europe/Lisbon", utcOffsetS: 0),
                    TzEntry(atMs: 1798750000000, tz: "America/St_Johns", utcOffsetS: -12600)])
    }

    /// A non-final header with `anchor`, `battery`, `clock_set` and all four optional ring fields nil.
    static func bareHeader() -> BatchHeader {
        BatchHeader(
            batchId: "00000000-0000-4000-8000-000000000003",
            ring: .init(serial: "SYNTHETIC0001", hardwareId: nil, firmware: nil, bootloader: nil, api: nil),
            session: .init(id: "00000000-0000-4000-8000-0000000000a2", seq: 0, final: false,
                           cursorStartMs: 0, cursorEndMs: 5, capturedAtMs: 6),
            phone: .init(timeMs: 7, tz: "Europe/Lisbon", utcOffsetS: 0, app: "a", os: "o", model: "m"),
            battery: nil, clockSet: nil, anchor: nil, tzLog: [])
    }

    private func text(_ header: BatchHeader) -> String { String(decoding: header.json(), as: UTF8.self) }

    private func object(_ header: BatchHeader) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(header.json())) as? [String: Any])
    }

    // B-A3 test 1 (and amendment 1 A2-2's Swift test): the vector's values give exactly the vector's bytes.
    func testHeaderVectorByteForByte() {
        let json = Self.vectorHeader().json()
        XCTAssertEqual(json, Array(Self.headerVector.utf8))
        XCTAssertEqual(json.count, 774)
        XCTAssertEqual(hexString(TestSHA256().sha256(json)), Self.headerVectorSha256)
        XCTAssertEqual(Self.vectorHeader().carriedTzAtMs, [1798700000000, 1798750000000])
    }

    // B-A3 test 2: every key present, each nil one as null.
    func testNonFinalHeaderWritesEveryKeyWithNulls() throws {
        let top = try object(Self.bareHeader())
        XCTAssertEqual(Set(top.keys), ["anchor", "batch_id", "battery", "clock_set", "phone", "ring", "session", "tz_log", "v"])
        for key in ["anchor", "battery", "clock_set"] {
            XCTAssertTrue(top[key] is NSNull, "\(key) must be null")
        }
        let ring = try XCTUnwrap(top["ring"] as? [String: Any])
        XCTAssertEqual(Set(ring.keys), ["api", "bootloader", "firmware", "hardware_id", "serial"])
        for key in ["api", "bootloader", "firmware", "hardware_id"] {
            XCTAssertTrue(ring[key] is NSNull, "ring.\(key) must be null")
        }
        let session = try XCTUnwrap(top["session"] as? [String: Any])
        XCTAssertEqual(Set(session.keys), ["captured_at_ms", "cursor_end_ms", "cursor_start_ms", "final", "id", "seq"])
        let phone = try XCTUnwrap(top["phone"] as? [String: Any])
        XCTAssertEqual(Set(phone.keys), ["app", "model", "os", "time_ms", "tz", "utc_offset_s"])
        XCTAssertEqual(text(Self.bareHeader()),
                       #"{"anchor":null,"batch_id":"00000000-0000-4000-8000-000000000003","battery":null,"clock_set":null,"#
                           + #""phone":{"app":"a","model":"m","os":"o","time_ms":7,"tz":"Europe/Lisbon","utc_offset_s":0},"#
                           + #""ring":{"api":null,"bootloader":null,"firmware":null,"hardware_id":null,"serial":"SYNTHETIC0001"},"#
                           + #""session":{"captured_at_ms":6,"cursor_end_ms":5,"cursor_start_ms":0,"final":false,"#
                           + #""id":"00000000-0000-4000-8000-0000000000a2","seq":0},"tz_log":[],"v":1}"#)
    }

    // B-A3 test 3: a 70-scalar string that contains multi-scalar emoji is cut to 64 scalars.
    func testSeventyScalarsWithMultiScalarEmojiAreCutTo64() throws {
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"   // 7 scalars, 1 grapheme
        let value = String(repeating: family, count: 10)
        XCTAssertEqual(value.unicodeScalars.count, 70)
        XCTAssertEqual(value.count, 10)
        var header = Self.bareHeader()
        header.phone.model = value
        header.ring.firmware = value
        let top = try object(header)
        let model = try XCTUnwrap((top["phone"] as? [String: Any])?["model"] as? String)
        XCTAssertEqual(model.unicodeScalars.count, 64)
        XCTAssertEqual(Array(model.unicodeScalars), Array(value.unicodeScalars.prefix(64)))
        let firmware = try XCTUnwrap((top["ring"] as? [String: Any])?["firmware"] as? String)
        XCTAssertEqual(firmware, model)
        // Exactly 64 is kept whole.
        header.phone.model = String(repeating: "x", count: 64)
        XCTAssertTrue(text(header).contains("\"model\":\"" + String(repeating: "x", count: 64) + "\""))
    }

    // amendment 1 I1-1 WP5a: `BatchHeader.json()` replaces the listed characters with `?`.
    func testFreeTextReplacesTheListedCharacters() throws {
        var controls = ""
        for v in 0 ..< 0x20 { controls.unicodeScalars.append(Unicode.Scalar(UInt8(v))) }
        let value = "a\"b\\c\u{7F}d" + controls + "e/{[}]é\u{2028}"
        var header = Self.bareHeader()
        header.phone.app = value
        header.phone.os = value
        header.phone.model = value
        header.ring.hardwareId = value
        header.ring.firmware = value
        header.ring.bootloader = value
        header.ring.api = value
        let expected = "a?b?c?d" + String(repeating: "?", count: 0x20) + "e/{[}]é\u{2028}"
        let json = text(header)
        XCTAssertEqual(json.components(separatedBy: "\"" + expected + "\"").count - 1, 7)
        XCTAssertFalse(json.contains("\\"), "no escape sequence anywhere")
        let top = try object(header)
        XCTAssertEqual((top["phone"] as? [String: Any])?["app"] as? String, expected)
        XCTAssertEqual((top["ring"] as? [String: Any])?["api"] as? String, expected)
    }

    func testZoneNameRule() {
        XCTAssertEqual(ZoneName.sanitised("America/St_Johns"), "America/St_Johns")
        XCTAssertEqual(ZoneName.sanitised("Etc/GMT+5"), "Etc/GMT+5")
        XCTAssertEqual(ZoneName.sanitised("America/Port-au-Prince"), "America/Port-au-Prince")
        XCTAssertEqual(ZoneName.sanitised(""), "?")
        XCTAssertEqual(ZoneName.sanitised("a b\"c\\d{e[f]g}h\u{0}i\u{7F}j.k:l"), "a?b?c?d?e?f?g?h?i?j?k?l")
        XCTAssertEqual(ZoneName.sanitised("Café"), "Caf?")
        XCTAssertEqual(ZoneName.sanitised("e\u{301}"), "e?", "per Unicode scalar, not per grapheme")
        XCTAssertEqual(ZoneName.sanitised("\u{1F468}\u{200D}\u{1F469}"), "???")
        XCTAssertEqual(ZoneName.sanitised(String(repeating: "Z", count: 70)), String(repeating: "Z", count: 64))
        XCTAssertEqual(ZoneName.sanitised(String(repeating: "[", count: 70)), String(repeating: "?", count: 64))
    }

    func testZoneNamesInTheHeaderAreSanitised() throws {
        var header = Self.bareHeader()
        header.phone.tz = "Bad Zone\""
        header.tzLog = [TzEntry(atMs: 1, tz: "", utcOffsetS: 0), TzEntry(atMs: 2, tz: "{x}", utcOffsetS: 0)]
        let json = text(header)
        XCTAssertTrue(json.contains(#""tz":"Bad?Zone?""#))
        XCTAssertTrue(json.contains(#""tz_log":[{"at_ms":1,"tz":"?","utc_offset_s":0},{"at_ms":2,"tz":"?x?","utc_offset_s":0}]"#))
    }

    // amendment 3 C3-A2 and amendment 14 G-3: only the newest 64 pending entries; carriedTzAtMs names them.
    func testTzLogKeepsTheNewest64() throws {
        var header = Self.bareHeader()
        header.tzLog = (0 ..< 70).map { TzEntry(atMs: 1_000 + UInt64($0), tz: "Etc/GMT-\($0 % 14)", utcOffsetS: $0) }
        let log = try XCTUnwrap(try object(header)["tz_log"] as? [[String: Any]])
        XCTAssertEqual(log.count, 64)
        XCTAssertEqual(log.map { $0["at_ms"] as? Int }, (6 ..< 70).map { 1_000 + $0 })
        XCTAssertEqual(header.carriedTzAtMs, (6 ..< 70).map { 1_000 + UInt64($0) })
        header.tzLog = Array(header.tzLog.prefix(64))
        XCTAssertEqual(header.carriedTzAtMs.count, 64)
        XCTAssertEqual(header.carriedTzAtMs.first, 1_000)
        header.tzLog = []
        XCTAssertEqual(header.carriedTzAtMs, [])
    }

    // amendment 3 C3-A2, numbers.
    func testBatteryOutsideZeroToHundredIsNull() throws {
        var header = Self.vectorHeader()
        for percent in [-1, 101, Int.max, Int.min] {
            header.battery?.percent = percent
            XCTAssertTrue(try object(header)["battery"] is NSNull, "\(percent)")
        }
        for percent in [0, 100] {
            header.battery?.percent = percent
            XCTAssertEqual((try object(header)["battery"] as? [String: Any])?["percent"] as? Int, percent)
        }
        header.battery = .init(percent: 50, chargingProgress: 255, chargingRecommended: 255, atMs: 1)
        XCTAssertTrue(text(header).contains(#""battery":{"at_ms":1,"charging_progress":255,"charging_recommended":255,"percent":50}"#))
    }

    func testUtcOffsetIsClamped() {
        var header = Self.bareHeader()
        header.phone.utcOffsetS = 50401
        header.tzLog = [TzEntry(atMs: 1, tz: "UTC", utcOffsetS: -50401), TzEntry(atMs: 2, tz: "UTC", utcOffsetS: Int.min),
                        TzEntry(atMs: 3, tz: "UTC", utcOffsetS: 50400), TzEntry(atMs: 4, tz: "UTC", utcOffsetS: -50400)]
        let json = text(header)
        XCTAssertTrue(json.contains(#""utc_offset_s":50400},"ring""#))
        XCTAssertTrue(json.contains(#"[{"at_ms":1,"tz":"UTC","utc_offset_s":-50400},{"at_ms":2,"tz":"UTC","utc_offset_s":-50400},"#
                                        + #"{"at_ms":3,"tz":"UTC","utc_offset_s":50400},{"at_ms":4,"tz":"UTC","utc_offset_s":-50400}]"#))
    }

    func testAnchorOnlyInTheFinalBatch() throws {
        var header = Self.vectorHeader()
        header.session.final = false
        XCTAssertTrue(try object(header)["anchor"] is NSNull)
        header.session.final = true
        XCTAssertNotNil(try object(header)["anchor"] as? [String: Any])
    }

    func testIntegersAtOrAbove2Pow53() throws {
        let limit: UInt64 = 1 << 53
        var header = Self.vectorHeader()
        header.clockSet = .init(unixS: 1798761600, tzByte: 0xff, atMs: 1798761600000)
        XCTAssertTrue(text(header).contains(#""clock_set":{"at_ms":1798761600000,"tz_byte":255,"unix_s":1798761600}"#))
        header.clockSet?.unixS = limit
        XCTAssertTrue(try object(header)["clock_set"] is NSNull)
        header.clockSet = nil
        header.anchor?.unixMs = limit
        XCTAssertTrue(try object(header)["anchor"] is NSNull)
        header = Self.vectorHeader()
        header.battery?.atMs = UInt64.max
        XCTAssertTrue(try object(header)["battery"] is NSNull)
        header = Self.vectorHeader()
        header.phone.timeMs = UInt64.max
        header.session.cursorEndMs = limit
        header.session.seq = -5
        header.tzLog[0].atMs = UInt64.max
        let json = text(header)
        XCTAssertTrue(json.contains(#""time_ms":9007199254740991,"#))
        XCTAssertTrue(json.contains(#""cursor_end_ms":9007199254740991,"#))
        XCTAssertTrue(json.contains(#""seq":0}"#))
        XCTAssertTrue(json.contains(#"[{"at_ms":9007199254740991,"#))
        XCTAssertEqual(header.carriedTzAtMs.first, UInt64.max, "carriedTzAtMs holds the values as held")
        header.session.seq = Int.max
        XCTAssertTrue(text(header).contains(#""seq":9007199254740991}"#))
        header.anchor = .init(ringMs: limit - 1, unixMs: limit - 1)
        XCTAssertTrue(text(header).contains(#""anchor":{"ring_ms":9007199254740991,"unix_ms":9007199254740991}"#))
    }

    func testIdentifiersAreLowerCaseUUIDsAndCannotBreakTheJSON() throws {
        var header = Self.vectorHeader()
        header.batchId = "00000000-0000-4000-8000-00000000000A"
        header.session.id = "ABCDEF00-0000-4000-8000-0000000000A1"
        let json = text(header)
        XCTAssertTrue(json.contains(#""batch_id":"00000000-0000-4000-8000-00000000000a""#))
        XCTAssertTrue(json.contains(#""id":"abcdef00-0000-4000-8000-0000000000a1""#))
        header.ring.serial = "SYN\"{[\\"
        header.batchId = "x\"y"
        XCTAssertTrue(text(header).contains(#""serial":"SYN????""#))
        XCTAssertTrue(text(header).contains(#""batch_id":"x?y""#))
        XCTAssertNotNil(try? object(header))
    }

    /// The largest header the app can produce stays inside the server's limits: 16,384 bytes and 1,024
    /// bracket bytes (B-A2). Free text may hold 64 brackets each; nothing else can hold one.
    func testTheLargestHeaderIsInsideTheServerLimits() throws {
        let wide = String(repeating: "\u{10FFFF}", count: 70)   // four UTF-8 bytes per scalar
        let brackets = String(repeating: "{[", count: 40)
        let header = BatchHeader(
            batchId: wide,
            ring: .init(serial: wide, hardwareId: brackets, firmware: brackets, bootloader: brackets, api: brackets),
            session: .init(id: wide, seq: Int.max, final: true, cursorStartMs: .max, cursorEndMs: .max, capturedAtMs: .max),
            phone: .init(timeMs: .max, tz: wide, utcOffsetS: Int.min, app: brackets, os: brackets, model: brackets),
            battery: .init(percent: 100, chargingProgress: 255, chargingRecommended: 255, atMs: (1 << 53) - 1),
            clockSet: .init(unixS: (1 << 53) - 1, tzByte: 255, atMs: (1 << 53) - 1),
            anchor: .init(ringMs: (1 << 53) - 1, unixMs: (1 << 53) - 1),
            tzLog: (0 ..< 100).map { _ in TzEntry(atMs: .max, tz: String(repeating: "X", count: 100), utcOffsetS: Int.min) })
        let json = header.json()
        let bracketBytes = json.filter { $0 == UInt8(ascii: "[") || $0 == UInt8(ascii: "{") }.count
        XCTAssertEqual(bracketBytes, 7 * 64 + 7 + 1 + 64)   // 520: free text, 7 objects, the list, 64 entries
        XCTAssertLessThanOrEqual(json.count, 16384)
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: Data(json)) as? [String: Any])
        // Free text with 4-byte scalars is the widest a string can be.
        var wideText = header
        wideText.ring = .init(serial: wide, hardwareId: wide, firmware: wide, bootloader: wide, api: wide)
        wideText.phone.app = wide
        wideText.phone.os = wide
        wideText.phone.model = wide
        XCTAssertLessThanOrEqual(wideText.json().count, 16384)
    }
}
