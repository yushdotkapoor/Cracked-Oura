// The Sleep tab's, the Trends tab's and the metric screen's answers as the app decodes them: contract 1 of
// backend/src/app_detail.py (/night, /metric, /week, /metrics), which is additive, so unknown keys are ignored. A body
// that does not read, holds a value no view can draw, or is not the one asked for is no page (`DetailBody.parse`). The
// views draw the server's strings as plain text.

import Foundation

extension DashboardDay: Decodable {
    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let day = DashboardDay(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a day"))
        }
        self = day
    }
}

extension MetricID: Decodable {
    public init(from decoder: Decoder) throws {
        guard let id = MetricID(try decoder.singleValueContainer().decode(String.self)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a metric id"))
        }
        self = id
    }
}

extension MetricDays: Decodable {}

/// A value with where it sits against the owner's usual range. Time-of-day numbers are hours after midnight in [0, 24).
public struct UsualItem: Decodable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let display: String
    public let value: Double?
    public let unit: String?
    public let valueKind: ValueKind
    public let vsUsual: VsUsual
    public let sentence: String?
    public let diff: String?
    public let baseline: Double?
    public let low: Double?
    public let high: Double?
    /// The usual range as the server writes it; nil without one.
    public let usual: String?
    public let good: Bool?
    /// "est." on a ring night's estimates.
    public let note: String?
}

/// One value a day from `start` to `end`, nil where there is none. Time-of-day values run on across midnight: a
/// bedtime is in [18, 42).
public struct DailySeries: Decodable, Equatable, Sendable {
    public let id: String
    public let start: DashboardDay
    public let end: DashboardDay
    public let v: [Double?]
    public let low: [Double?]
    public let high: [Double?]

    var spark: Tiles.Spark { Tiles.Spark(start: start.text, end: end.text, v: v, low: low, high: high) }
}

/// A night's measurements: `t` seconds after the local time `start`, ascending; a nil value is a gap.
public struct NightSeries: Decodable, Equatable, Sendable {
    public let start: String
    public let t: [Int]
    public let v: [Double?]
}

/// The night's stages (Oura export nights only): `stage[i]` from `t[i]` seconds after `start`.
public struct NightStages: Decodable, Equatable, Sendable {
    public let start: String
    public let t: [Int]
    public let stage: [String]
}

public struct NightPage: Decodable, Equatable, Sendable {
    public struct SessionRow: Decodable, Equatable, Sendable {
        public let index: Int
        public let label: String
        public let isMain: Bool
    }

    public struct Session: Decodable, Equatable, Sendable {
        public let index: Int
        public let isMain: Bool
        /// "ring" or "export".
        public let source: String
        public let bedtimeStart: String?
        public let bedtimeEnd: String?
        public let score: UsualItem?
        public let totals: [UsualItem]
        public let heartRate: NightSeries?
        public let hrv: NightSeries?
        public let stages: NightStages?
    }

    /// Bedtime or wake time, with its last 30 nights.
    public struct Schedule: Decodable, Equatable, Sendable {
        public let item: UsualItem
        public let series: DailySeries

        private enum CodingKeys: CodingKey { case series }

        public init(from decoder: Decoder) throws {
            item = try UsualItem(from: decoder)
            series = try decoder.container(keyedBy: CodingKeys.self).decode(DailySeries.self, forKey: .series)
        }
    }

    public let contract: Int
    public let day: DashboardDay
    public let prevDay: DashboardDay?
    public let nextDay: DashboardDay?
    public let sessions: [SessionRow]
    public let session: Session
    /// Empty for a nap.
    public let schedule: [Schedule]
}

public struct MetricPage: Decodable, Equatable, Sendable {
    public struct DayValue: Decodable, Equatable, Sendable {
        public let day: DashboardDay
        public let value: Double?
        public let display: String
    }

    public struct Average: Decodable, Equatable, Sendable {
        public let value: Double?
        public let display: String
    }

    /// Computed on the server. Best and worst are nil when neither direction is better.
    public struct Stats: Decodable, Equatable, Sendable {
        public let best: DayValue?
        public let worst: DayValue?
        public let average: Average?
        public let count: Int
    }

    public struct Contributor: Decodable, Equatable, Sendable {
        public let label: String
        /// 0–100; drawn clamped (`ThemeValues.fraction`).
        public let value: Double?
        public let display: String
    }

    public let contract: Int
    public let id: MetricID
    public let label: String
    public let description: String?
    public let end: DashboardDay
    public let days: MetricDays
    public let current: UsualItem
    public let series: DailySeries
    public let stats: Stats
    public let contributors: [Contributor]
}

public struct WeekPage: Decodable, Equatable, Sendable {
    public struct Highlight: Decodable, Equatable, Sendable {
        public let kind: String
        public let text: String
        public let day: DashboardDay?
        public let id: String?
    }

    public struct Anomaly: Decodable, Equatable, Sendable {
        public let id: String
        public let label: String
        public let display: String
        public let value: Double?
        public let valueKind: ValueKind
        public let day: DashboardDay
        public let usual: String?
        /// "up" or "down".
        public let direction: String
        public let good: Bool?
        public let reasons: [String]
    }

    public let contract: Int
    public let weekStart: DashboardDay
    public let weekEnd: DashboardDay
    public let prevWeekEnd: DashboardDay?
    public let nextWeekEnd: DashboardDay?
    public let headline: String
    public let sentences: [String]
    public let highlights: [Highlight]
    public let events: [Alerts.Event]
    public let anomalies: [Anomaly]
}

public struct MetricsPage: Decodable, Equatable, Sendable {
    public struct Chip: Decodable, Equatable, Sendable {
        public let id: String
        public let label: String
        public let display: String
        public let value: Double?
        public let valueKind: ValueKind
        /// The last day with a value, up to the page's day.
        public let day: DashboardDay
        public let vsUsual: VsUsual
        public let good: Bool?
    }

    public struct Group: Decodable, Equatable, Sendable {
        public let category: String
        public let label: String
        public let metrics: [Chip]
    }

    public let contract: Int
    public let day: DashboardDay
    public let groups: [Group]
}

/// A detail answer, read for the path it was asked for.
public enum DetailBody: Equatable, Sendable {
    case night(NightPage), metric(MetricPage), week(WeekPage), metrics(MetricsPage)

    /// Nil when the body is not contract 1, holds a value no view can draw, or is not what `path` asked for.
    static func parse(_ body: [UInt8], for path: DashboardPath) -> DetailBody? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        func read<T: Decodable>(_ type: T.Type) -> T? { try? decoder.decode(type, from: Data(body)) }
        let parsed: DetailBody?
        switch path {
        case .today: return nil
        case .night(let day, let session):
            parsed = read(NightPage.self).flatMap {
                (day == .latest || $0.day == day) && (session == nil || $0.session.index == session) ? .night($0) : nil
            }
        case .metric(let id, let end, let days):
            parsed = read(MetricPage.self).flatMap {
                $0.id == id && $0.days == days && (end == .latest || $0.end == end) ? .metric($0) : nil
            }
        case .week(let end): parsed = read(WeekPage.self).flatMap { end == .latest || $0.weekEnd == end ? .week($0) : nil }
        case .metrics: parsed = read(MetricsPage.self).map { .metrics($0) }
        }
        return parsed?.isDrawable == true ? parsed : nil
    }

    /// Contract 1, and nothing a view computes with that would stop it: every series as long as its days, a night's
    /// times ascending, every clock time within the day.
    var isDrawable: Bool {
        switch self {
        case .night(let page):
            let s = page.session
            return page.contract == 1 && (1 ... 20).contains(page.sessions.count)
                && page.sessions.enumerated().allSatisfy { $0.offset == $0.element.index }
                && page.sessions.indices.contains(s.index)
                && ([s.score].compactMap { $0 } + s.totals + page.schedule.map(\.item)).allSatisfy(\.isDrawable)
                && page.schedule.allSatisfy { $0.series.isDrawable }
                && [s.bedtimeStart, s.bedtimeEnd].allSatisfy { $0.map { LocalTime.seconds($0) != nil } ?? true }
                && [s.heartRate, s.hrv].allSatisfy { $0.map { Self.isNight($0.start, $0.t, $0.v.count) } ?? true }
                && (s.stages.map { Self.isNight($0.start, $0.t, $0.stage.count) } ?? true)
        case .metric(let page):
            return page.contract == 1 && page.current.isDrawable && page.series.isDrawable && page.series.v.count == page.days.rawValue
        case .week(let page): return page.contract == 1 && page.events.allSatisfy { DashboardDay($0.start) != nil && DashboardDay($0.end) != nil }
        case .metrics(let page):
            return page.contract == 1 && page.groups.allSatisfy { $0.metrics.allSatisfy { UsualItem.fits($0.value, $0.valueKind) } }
        }
    }

    private static func isNight(_ start: String, _ t: [Int], _ count: Int) -> Bool {
        LocalTime.seconds(start) != nil && t.count == count && t.first.map { $0 >= 0 } ?? true && zip(t, t.dropFirst()).allSatisfy { $0 <= $1 }
            && t.allSatisfy { $0 <= 7 * 86_400 }
    }
}

extension UsualItem {
    var isDrawable: Bool { [value, baseline, low, high].allSatisfy { Self.fits($0, valueKind) } }

    static func fits(_ value: Double?, _ kind: ValueKind) -> Bool {
        guard let value else { return true }
        return kind == .timeOfDay ? value >= 0 && value < 24 : value.isFinite
    }
}

extension DailySeries {
    /// Three series of the same length, one entry a day, each a time within two days or any finite number.
    var isDrawable: Bool {
        !v.isEmpty && low.count == v.count && high.count == v.count && v.count <= 400
            && (v + low + high).allSatisfy { $0.map { $0.isFinite && abs($0) < 1e9 } ?? true }
    }
}

/// The server's local times, "2026-08-09T00:16:37", as seconds on one line that runs across days.
enum LocalTime {
    static func seconds(_ text: String) -> Int? {
        let parts = text.split(separator: "T", omittingEmptySubsequences: false)
        guard parts.count == 2, DashboardDay(String(parts[0])) != nil else { return nil }
        let clock = parts[1].split(separator: ":", omittingEmptySubsequences: false)
        guard clock.count == 3, zip(clock, [24, 60, 60]).allSatisfy({ digits, limit in
            digits.utf8.count == 2 && digits.utf8.allSatisfy { (0x30 ... 0x39).contains($0) } && Int(digits)! < limit
        }) else { return nil }
        let date = parts[0].split(separator: "-").map { Int($0)! }
        let time = clock.map { Int($0)! }
        return days(year: date[0], month: date[1], day: date[2]) * 86_400 + time[0] * 3600 + time[1] * 60 + time[2]
    }

    /// Days since 1970-01-01 of a day of the Gregorian calendar.
    static func days(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        return era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
    }

    /// "02:14" for a time in seconds.
    static func clock(_ seconds: Int) -> String {
        let minutes = ((seconds / 60) % 1440 + 1440) % 1440
        return String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }
}
