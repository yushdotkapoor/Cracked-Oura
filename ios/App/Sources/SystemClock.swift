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

    private let sinceBootNs: @Sendable () -> UInt64

    public init() { self.init(now: { Date() }) }

    /// For tests: a clock that reads the given sources.
    init(now: @escaping @Sendable () -> Date, sinceBootNs: @escaping @Sendable () -> UInt64 = { Self.sinceBoot() }) {
        self.now = now
        self.sinceBootNs = sinceBootNs
    }

    public func nowMs() -> UInt64 {
        let seconds = now().timeIntervalSince1970
        // A phone clock set before 1970 has no Unix-millisecond value; it reads as 0.
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return UInt64(seconds * 1000)
    }

    /// PKG-7 (S11): a clock that keeps counting while the phone sleeps and that no clock setting moves; nil when it fails.
    /// The dashboard's lock measures with it (LockPolicy).
    public func monotonic() -> MonoReading? {
        let nanoseconds = sinceBootNs()
        return nanoseconds > 0 ? MonoReading(ms: nanoseconds / 1_000_000) : nil
    }

    /// Nanoseconds since the phone started, sleep included; 0 when the clock cannot be read. Never a clock that stops in
    /// sleep (`CLOCK_UPTIME_RAW`, `mach_absolute_time`, `systemUptime`), nor `CLOCK_MONOTONIC`: that is the wall clock minus
    /// the boot time, so a read while the time is being set can be off by the whole step.
    private static func sinceBoot() -> UInt64 {
        #if canImport(Darwin)
        return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        #else
        var time = timespec()
        guard clock_gettime(CLOCK_BOOTTIME, &time) == 0 else { return 0 }
        return UInt64(time.tv_sec) * 1_000_000_000 + UInt64(time.tv_nsec)
        #endif
    }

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
