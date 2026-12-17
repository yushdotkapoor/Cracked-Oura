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
}
