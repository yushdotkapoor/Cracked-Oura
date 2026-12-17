// The phone's clock, time zone and id source for RingCore (design v3 G4 protocols `RingClock`,
// `TimeZoneProvider`, `IDSource`).

import Foundation
// The J test build compiles RingCore's sources into its own module (ios/project.yml).
#if !RING_J_TEST
import RingCore
#endif

/// Phone time: Unix milliseconds from the wall clock, the time the batch header's anchors are in.
public struct SystemClock: RingClock {
    private let now: @Sendable () -> Date

    public init() { self.now = { Date() } }

    /// For tests: a clock that reads the given source.
    init(now: @escaping @Sendable () -> Date) { self.now = now }

    public func nowMs() -> UInt64 {
        let seconds = now().timeIntervalSince1970
        // A phone clock set before 1970 has no Unix-millisecond value; it reads as 0.
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return UInt64(seconds * 1000)
    }

    /// PKG-7 (S11): `CLOCK_MONOTONIC`, which keeps counting while the phone sleeps and which no clock setting moves, with
    /// the kernel's id of this boot. The dashboard's lock measures with it (LockPolicy), so never a clock that stops in sleep
    /// (`CLOCK_UPTIME_RAW`, `mach_absolute_time`, `systemUptime`). Nil off Apple's systems (the Linux tests).
    public func monotonic() -> MonoReading? {
        #if canImport(Darwin)
        let nanoseconds = clock_gettime_nsec_np(CLOCK_MONOTONIC)
        guard nanoseconds > 0, let boot = Self.bootSession() else { return nil }
        return MonoReading(bootId: boot, ms: nanoseconds / 1_000_000)
        #else
        return nil
        #endif
    }

    #if canImport(Darwin)
    private static func bootSession() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return nil }
        let text = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        return text.isEmpty ? nil : text
    }
    #endif

    /// Returns after `ms` milliseconds, or as soon as the calling task is cancelled.
    public func sleep(ms: UInt64) async {
        guard ms > 0 else { return }
        let (nanoseconds, overflow) = ms.multipliedReportingOverflow(by: 1_000_000)
        try? await Task.sleep(nanoseconds: overflow ? UInt64.max : nanoseconds)
    }
}

/// The phone's current zone, read afresh on every call so that travel is seen (design v3 E2).
public struct SystemTimeZone: TimeZoneProvider {
    private let zone: @Sendable () -> TimeZone
    private let now: @Sendable () -> Date

    public init() {
        self.zone = { TimeZone.autoupdatingCurrent }
        self.now = { Date() }
    }

    /// For tests.
    init(zone: @escaping @Sendable () -> TimeZone, now: @escaping @Sendable () -> Date) {
        self.zone = zone
        self.now = now
    }

    /// The zone's name as the system gives it (RingCore sanitises it, amendment 14 G-4) and its offset
    /// from UTC at this moment, daylight saving included.
    public func current() -> (name: String, utcOffsetSeconds: Int) {
        let zone = self.zone()
        return (zone.identifier, zone.secondsFromGMT(for: now()))
    }
}

/// Batch and session ids: a new random UUID as lowercase text (design v3 G2 "Local state").
public struct SystemIDSource: IDSource {
    public init() {}

    public func uuid() -> String { UUID().uuidString.lowercased() }
}
