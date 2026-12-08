// Swift-encoded batches fed to the server's own parser, backend/src/ring/wire.py, through
// Tests/CrossCheck/wire_crosscheck.py. It needs the backend's Python environment (pydantic), so it runs
// only where one is given:
//
//     RINGCORE_PYTHON=/path/to/backend/venv/bin/python swift test --filter CodecWireCrossCheckTests
//
// Without RINGCORE_PYTHON it uses <repo>/backend/venv/bin/python when that exists, and is skipped otherwise.
// Python runs with -I -B: isolated, and writing no bytecode next to wire.py.

#if os(Linux) || os(macOS)
import Foundation
import RingCore
import XCTest

final class CodecWireCrossCheckTests: XCTestCase {
    /// <repo>, from this file's path: <repo>/ios/RingCore/Tests/RingCoreTests/<file>.
    static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    static func python() -> String? {
        if let configured = ProcessInfo.processInfo.environment["RINGCORE_PYTHON"], !configured.isEmpty {
            return configured
        }
        let local = repo.appendingPathComponent("backend/venv/bin/python").path
        return FileManager.default.isExecutableFile(atPath: local) ? local : nil
    }

    private var files: [String: [UInt8]] = [:]
    private var manifest: [String: Any] = [:]

    private func recordsJSON(_ records: [RingRecord]) -> [[String: Any]] {
        records.map { ["ring_ms": $0.ringMs, "tag": Int($0.tag), "ctl": Int($0.ctl), "flags": 3, "body": hexString($0.body)] }
    }

    private func add(_ name: String, header: [UInt8], records: [RingRecord], expect: [String: Any] = [:]) {
        files[name] = BatchFile.encode(headerJSON: header, records: records)
        var entry = expect
        entry["records"] = recordsJSON(records)
        manifest[name] = entry
    }

    private func reject(_ name: String, header: [UInt8], records: [RingRecord], code: String) {
        files[name] = BatchFile.encode(headerJSON: header, records: records)
        manifest[name] = ["reject": code]
    }

    private func bundleRecords() throws -> [RingRecord] {
        var parser = EnvelopeParser()
        for frame in try FrameParser.parse(ring5BundleNotification, lenient: false) {
            parser.push(chunkPayload: frame.payload)
        }
        return parser.finish().records
    }

    /// The values of the header vector, as pydantic's `model_dump(mode="json")` gives them.
    static var vectorValues: [String: Any] { [
        "v": 1,
        "batch_id": "00000000-0000-4000-8000-000000000002",
        "ring": ["serial": "SYNTHETIC0001", "hardware_id": "HW5TEST", "firmware": "2.10.4", "bootloader": NSNull(),
                 "api": "1.2.3"],
        "session": ["id": "00000000-0000-4000-8000-0000000000a1", "seq": 3, "final": true,
                    "cursor_start_ms": 1221433268, "cursor_end_ms": 1221517694, "captured_at_ms": 1798761600123],
        "phone": ["time_ms": 1798761600456, "tz": "America/St_Johns", "utc_offset_s": -12600, "app": "1.0 (1)",
                  "os": "iOS 17.5", "model": "iPhone15,2"],
        "battery": ["percent": 95, "charging_progress": 0, "charging_recommended": 0, "at_ms": 1798761590000],
        "clock_set": NSNull(),
        "anchor": ["ring_ms": 1221517694, "unix_ms": 1798761600100],
        "tz_log": [["at_ms": 1798700000000, "tz": "Europe/Lisbon", "utc_offset_s": 0],
                   ["at_ms": 1798750000000, "tz": "America/St_Johns", "utc_offset_s": -12600]],
    ] }

    func testSwiftEncodedBatchesParseWithTheServerParser() throws {
        guard let python = Self.python() else {
            throw XCTSkip("set RINGCORE_PYTHON to the backend's Python to run the cross-check")
        }
        let wireDir = Self.repo.appendingPathComponent("backend/src/ring")
        let script = Self.repo.appendingPathComponent("ios/RingCore/Tests/CrossCheck/wire_crosscheck.py")
        XCTAssertTrue(FileManager.default.fileExists(atPath: wireDir.appendingPathComponent("wire.py").path))

        let bundle = try bundleRecords()

        // The golden vector of A4 (container framing only) and the header vector of a1 A2-2.
        add("golden", header: CodecBatchFileTests.goldenHeader, records: CodecBatchFileTests.goldenRecords,
            expect: ["container_only": true, "sha256": CodecBatchFileTests.goldenSha256])
        add("vector_with_bundle", header: CodecBatchHeaderTests.vectorHeader().json(), records: bundle,
            expect: ["header": Self.vectorValues, "header_sha256": CodecBatchHeaderTests.headerVectorSha256])

        // A non-final batch with every optional nil and no records.
        var bareValues = Self.vectorValues
        bareValues["batch_id"] = "00000000-0000-4000-8000-000000000003"
        bareValues["ring"] = ["serial": "SYNTHETIC0001", "hardware_id": NSNull(), "firmware": NSNull(),
                              "bootloader": NSNull(), "api": NSNull()]
        bareValues["session"] = ["id": "00000000-0000-4000-8000-0000000000a2", "seq": 0, "final": false,
                                 "cursor_start_ms": 0, "cursor_end_ms": 5, "captured_at_ms": 6]
        bareValues["phone"] = ["time_ms": 7, "tz": "Europe/Lisbon", "utc_offset_s": 0, "app": "a", "os": "o", "model": "m"]
        bareValues["battery"] = NSNull()
        bareValues["anchor"] = NSNull()
        bareValues["tz_log"] = [Any]()
        add("bare_non_final", header: CodecBatchHeaderTests.bareHeader().json(), records: [], expect: ["header": bareValues])

        // Values that the header rules must turn into something the server accepts.
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        var messy = CodecBatchHeaderTests.vectorHeader()
        messy.batchId = "00000000-0000-4000-8000-00000000000B"
        messy.session.id = "ABCDEF00-0000-4000-8000-0000000000A1"
        messy.session.final = false          // so the anchor must be written as null
        messy.phone.app = "quote\" back\\ del\u{7F} nl\n tab\t" + String(repeating: family, count: 10)
        messy.phone.os = String(repeating: family, count: 10)
        messy.phone.model = String(repeating: "\u{10FFFF}", count: 70)
        messy.phone.tz = "Not A Zone \"[{\u{0}"
        messy.phone.utcOffsetS = 90000
        messy.ring.hardwareId = String(repeating: "{[", count: 40)
        messy.ring.firmware = "\u{2028}\u{2029}\u{FEFF}\u{FFFE}é"
        messy.battery?.percent = 101
        messy.clockSet = .init(unixS: 1798761600, tzByte: 255, atMs: 1798761600000)
        messy.tzLog = (0 ..< 70).map { (i: Int) -> TzEntry in
            let zone: String = i % 2 == 0 ? "Europe/Lisbon" : "x y\u{1}"
            let offset: Int = i % 3 == 0 ? -60000 : 3600
            return TzEntry(atMs: UInt64(1_000 + i), tz: zone, utcOffsetS: offset)
        }
        let extremes = [
            RingRecord(ringMs: 0, tag: 0x41, ctl: 0, body: []),
            RingRecord(ringMs: (1 << 53) - 1, tag: 0xff, ctl: 0xff, body: [UInt8](repeating: 0xab, count: 255)),
            RingRecord(ringMs: 1, tag: 0x46, ctl: 0x80, body: [0]),
        ]
        add("messy_values", header: messy.json(), records: extremes)

        // The largest header the app can produce.
        let wide = String(repeating: "\u{10FFFF}", count: 70)
        let largest = BatchHeader(
            batchId: wide,
            ring: .init(serial: "S", hardwareId: wide, firmware: wide, bootloader: wide, api: wide),
            session: .init(id: "00000000-0000-4000-8000-0000000000ff", seq: Int.max, final: true,
                           cursorStartMs: .max, cursorEndMs: .max, capturedAtMs: .max),
            phone: .init(timeMs: .max, tz: String(repeating: "Z", count: 99), utcOffsetS: Int.min,
                         app: String(repeating: "[{", count: 40), os: wide, model: wide),
            battery: .init(percent: 100, chargingProgress: 255, chargingRecommended: 255, atMs: (1 << 53) - 1),
            clockSet: .init(unixS: (1 << 53) - 1, tzByte: 255, atMs: (1 << 53) - 1),
            anchor: .init(ringMs: (1 << 53) - 1, unixMs: (1 << 53) - 1),
            tzLog: (0 ..< 64).map { _ in TzEntry(atMs: (1 << 53) - 1, tz: String(repeating: "Y", count: 64), utcOffsetS: -50400) })
        // The batch id is not a UUID, so the server must refuse this one; the same header with a UUID passes.
        reject("largest_with_bad_batch_id", header: largest.json(), records: [], code: "bad_header")
        var largestValid = largest
        largestValid.batchId = "00000000-0000-4000-8000-0000000000fe"
        add("largest", header: largestValid.json(), records: extremes)

        // Full parts from BatchSplit: at the record limit and at the byte limit.
        let manySmall = (0 ..< 8001).map { RingRecord(ringMs: UInt64(1_000_000 + $0), tag: 0x47, ctl: 0x11, body: [1, 2, 3]) }
        let byRecords = BatchSplit.parts(manySmall)
        XCTAssertEqual(byRecords.map(\.count), [8000, 1])
        add("split_8000_records", header: CodecBatchHeaderTests.bareHeader().json(), records: byRecords[0])
        let big = (0 ..< 7116).map { RingRecord(ringMs: UInt64($0), tag: 0x80, ctl: 0x22, body: [UInt8](repeating: UInt8($0 & 0xff), count: 255)) }
            + [RingRecord(ringMs: 7116, tag: 0x80, ctl: 0x22, body: [UInt8](repeating: 7, count: 16))]
        let byBytes = BatchSplit.parts(big + [RingRecord(ringMs: 7117, tag: 0x80, ctl: 0, body: [])])
        XCTAssertEqual(byBytes.map(\.count), [7117, 1])
        add("split_byte_limit", header: CodecBatchHeaderTests.vectorHeader().json(), records: byBytes[0])

        // Controls: the parser must refuse these, so the check cannot pass on a parser that accepts anything.
        let anchorNotFinal = CodecBatchHeaderTests.headerVector.replacingOccurrences(of: #""final":true"#, with: #""final":false"#)
        reject("control_anchor_not_final", header: Array(anchorNotFinal.utf8), records: [], code: "bad_header")
        let unknownKey = CodecBatchHeaderTests.headerVector.replacingOccurrences(of: #""v":1}"#, with: #""v":1,"x":0}"#)
        reject("control_unknown_key", header: Array(unknownKey.utf8), records: [], code: "bad_header")
        reject("control_tag_0x40", header: CodecBatchHeaderTests.vectorHeader().json(),
               records: [RingRecord(ringMs: 1, tag: 0x40, ctl: 0, body: [])], code: "bad_record")

        // Write, run, clean up.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ringcore-crosscheck-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (name, body) in files {
            try Data(body).write(to: directory.appendingPathComponent("\(name).orb"))
        }
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
            .write(to: directory.appendingPathComponent("manifest.json"))

        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-I", "-B", script.path, wireDir.path, directory.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, text)
        XCTAssertEqual(text.trimmingCharacters(in: .whitespacesAndNewlines), "OK \(files.count) bodies")
    }
}
#endif
