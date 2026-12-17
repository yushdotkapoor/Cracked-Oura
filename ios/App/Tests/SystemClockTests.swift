import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class SystemClockTests: XCTestCase {
    func testNowIsUnixMilliseconds() {
        XCTAssertEqual(SystemClock(now: { Date(timeIntervalSince1970: 1_782_043_215.25) }).nowMs(), 1_782_043_215_250)
        XCTAssertEqual(SystemClock(now: { Date(timeIntervalSince1970: 0.001) }).nowMs(), 1)
        XCTAssertEqual(SystemClock(now: { Date(timeIntervalSince1970: -5) }).nowMs(), 0)
        // The real clock agrees with the system's wall clock.
        let before = UInt64(Date().timeIntervalSince1970 * 1000)
        let now = SystemClock().nowMs()
        let after = UInt64(Date().timeIntervalSince1970 * 1000)
        XCTAssertTrue(before <= now && now <= after, "\(before) <= \(now) <= \(after)")
    }

    /// PKG-7 (S11): the same boot, and time that passes. Off Apple's systems there is none.
    func testMonotonicCountsWithinOneBoot() async throws {
        let clock = SystemClock(now: { Date(timeIntervalSince1970: 0) })   // the wall clock has no part in it
        #if canImport(Darwin)
        let a = try XCTUnwrap(clock.monotonic())
        await clock.sleep(ms: 60)
        let b = try XCTUnwrap(clock.monotonic())
        XCTAssertNotNil(UUID(uuidString: a.bootId), a.bootId)
        XCTAssertEqual(a.bootId, b.bootId)
        XCTAssertTrue(b.ms >= a.ms + 55 && b.ms < a.ms + 2000, "\(a.ms), \(b.ms)")
        #else
        XCTAssertNil(clock.monotonic())
        #endif
    }

    /// Linux cannot run the Darwin path, so its source is checked: `CLOCK_MONOTONIC` counts through sleep, the clocks that
    /// stop then are not read, and the boot is the kernel's.
    func testTheMonotonicClockIsTheOneThatCountsThroughSleep() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/SystemClock.swift")
        let code = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            .filter { !$0.drop(while: { $0 == " " }).hasPrefix("//") }.joined(separator: "\n")
        XCTAssertTrue(code.contains("clock_gettime_nsec_np(CLOCK_MONOTONIC)"))
        XCTAssertTrue(code.contains("\"kern.bootsessionuuid\""))
        for stops in ["CLOCK_UPTIME_RAW", "CLOCK_MONOTONIC_RAW", "mach_absolute_time", "systemUptime", "SuspendingClock"] {
            XCTAssertFalse(code.contains(stops), stops)
        }
    }

    func testSleepWaitsAboutThatLong() async {
        let clock = SystemClock()
        let start = clock.nowMs()
        await clock.sleep(ms: 60)
        let waited = clock.nowMs() - start
        XCTAssertTrue(waited >= 55 && waited < 2000, "waited \(waited) ms")
        await clock.sleep(ms: 0)
    }

    func testSleepEndsWhenTheTaskIsCancelled() async throws {
        let clock = SystemClock()
        let start = clock.nowMs()
        let task = Task { await clock.sleep(ms: UInt64.max) }  // also: no overflow trap
        task.cancel()
        _ = try await awaitedValue(of: task)
        XCTAssertLessThan(clock.nowMs() - start, 2000)
    }

    func testAVeryLongSleepDoesNotWrapIntoAShortOne() async throws {
        // 18,446,744,073,710 ms in nanoseconds is 448,384 more than UInt64 holds: unclamped, the sleep
        // would be over in half a millisecond.
        let clock = SystemClock()
        let done = Flag()
        let task = Task {
            await clock.sleep(ms: 18_446_744_073_710)
            done.set()
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(done.isSet, "the sleep returned early")
        task.cancel()
        _ = try await awaitedValue(of: task)
    }

    func testZoneNameAndOffsetAtTheGivenMoment() throws {
        let lisbon = try XCTUnwrap(TimeZone(identifier: "Europe/Lisbon"))
        let winter = Date(timeIntervalSince1970: 1_768_000_000)  // January 2026
        let summer = Date(timeIntervalSince1970: 1_783_000_000)  // July 2026
        let inWinter = SystemTimeZone(zone: { lisbon }, now: { winter }).current()
        XCTAssertEqual(inWinter.name, "Europe/Lisbon")
        XCTAssertEqual(inWinter.utcOffsetSeconds, 0)
        XCTAssertEqual(SystemTimeZone(zone: { lisbon }, now: { summer }).current().utcOffsetSeconds, 3600)
        let kolkata = try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
        XCTAssertEqual(SystemTimeZone(zone: { kolkata }, now: { winter }).current().utcOffsetSeconds, 19800)
        let newYork = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        XCTAssertEqual(SystemTimeZone(zone: { newYork }, now: { winter }).current().utcOffsetSeconds, -18000)
        // The real provider answers with the system's zone.
        let real = SystemTimeZone().current()
        XCTAssertEqual(real.name, TimeZone.autoupdatingCurrent.identifier)
        XCTAssertFalse(real.name.isEmpty)
    }

    func testIdsAreLowercaseVersion4AndDistinct() {
        let source = SystemIDSource()
        let ids = (0 ..< 50).map { _ in source.uuid() }
        XCTAssertEqual(Set(ids).count, 50)
        for id in ids {
            XCTAssertEqual(id, id.lowercased())
            XCTAssertNotNil(UUID(uuidString: id))
            let characters = Array(id)
            XCTAssertEqual(characters.count, 36)
            XCTAssertEqual(characters[14], "4")
            XCTAssertTrue("89ab".contains(characters[19]))
        }
    }
}
