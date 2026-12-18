import Foundation
import XCTest
@testable import RingCore

/// PKG-7 (S11): a monotonic reading holds for the process that took it.
final class MonoReadingTests: XCTestCase {
    func testElapsedIsMeasuredWithinOneProcessOnly() {
        let a = MonoReading(ms: 1_000)
        XCTAssertEqual(MonoReading(ms: 1_000).elapsedMs(since: a), 0)
        XCTAssertEqual(MonoReading(ms: 61_000).elapsedMs(since: a), 60_000)
        XCTAssertNil(MonoReading(ms: 999).elapsedMs(since: a), "it went back")
        let other = MonoReading(ms: 61_000, process: UUID())
        XCTAssertNil(other.elapsedMs(since: a), "another process")
        XCTAssertNil(MonoReading(ms: 61_000).elapsedMs(since: MonoReading(ms: 1_000, process: UUID())), "another process")
        XCTAssertNotEqual(other, MonoReading(ms: 61_000))
    }

    /// Stored, it would come back in another launch, perhaps after a restart of the phone.
    func testItCannotBeStored() {
        let reading: Any = MonoReading(ms: 1_000)
        XCTAssertFalse(reading is any Encodable)
        XCTAssertFalse(MonoReading.self is any Decodable.Type)
    }

    /// PKG-7a landing condition 5: no code saves `reading.ms` and makes a reading of it after a relaunch. `init(ms:)` is
    /// public (App's SystemClock reads the clock), so the sources are checked: a reading is built only where the clock is
    /// read now (SystemClock; the DEBUG scripted ring's own clock), and nothing in RingCore builds one at all.
    func testReadingsAreBuiltOnlyFromTheClockNow() throws {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        var builders: [String] = []
        for dir in ["App/Sources", "RingCore/Sources"] {
            let root = ios.appendingPathComponent(dir)
            let files = try XCTUnwrap(FileManager.default.enumerator(atPath: root.path)).compactMap { $0 as? String }
            for file in files where file.hasSuffix(".swift") {
                let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
                for line in text.split(separator: "\n") where line.contains("MonoReading(") && !line.contains("///") {
                    builders.append("\(dir)/\(file): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        XCTAssertEqual(builders.sorted(), [
            "App/Sources/SystemClock.swift: return nanoseconds > 0 ? MonoReading(ms: nanoseconds / 1_000_000) : nil",
            "App/Sources/UI/Debug/ScriptedRing.swift: func monotonic() -> MonoReading? { MonoReading(ms: nowMs()) }",
        ])
    }
}

extension MonoReading {
    /// Tests: a reading of the process named `name` (the same id for the same name, at most 16 bytes of it).
    init(run name: String, ms: UInt64) {
        var b = Array(name.utf8.prefix(16)) + [UInt8](repeating: 0, count: 16)
        b[15] = 0xA5   // never the all-zero id
        self.init(ms: ms, process: UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11],
                                               b[12], b[13], b[14], b[15])))
    }
}
