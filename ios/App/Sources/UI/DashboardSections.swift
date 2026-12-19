// The Today screen's answer as the app decodes it: contract 1 of backend/src/app_view.py, which is additive.
// The decoder is tolerant: unknown fields are ignored, and a section of a kind the app does not know, or whose
// fields do not read or hold a value no view can draw (`isDrawable`), is its fallback text. Every section kind except
// `verdict` is optional: without that one, as its fallback text at least, the answer is no page. The views draw the
// server's strings as plain text; nothing here is a link, a format or markup.

import Foundation

public struct TodayPage: Decodable, Equatable, Sendable {
    public struct Freshness: Decodable, Equatable, Sendable {
        public let serverTimeMs: UInt64?
        public let lastUploadAtMs: UInt64?
        public let lastRecordLocal: String?
        public let dataLastDay: String?
        /// "Data up to Mon, Nov 30".
        public let text: String
    }

    public let day: DashboardDay
    /// The nearest days with data, if any.
    public let prevDay: DashboardDay?
    public let nextDay: DashboardDay?
    public let freshness: Freshness?
    public let sections: [TodaySection]

    private enum CodingKeys: CodingKey { case contract, day, prevDay, nextDay, freshness, sections }

    /// A section that is not an object with a kind has no text to show either, and is left out.
    private struct Lossy: Decodable {
        let section: TodaySection?
        init(from decoder: Decoder) { section = try? TodaySection(from: decoder) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Int.self, forKey: .contract) == 1, let day = DashboardDay(try c.decode(String.self, forKey: .day))
        else { throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath, debugDescription: "not contract 1")) }
        self.day = day
        prevDay = (try? c.decode(String.self, forKey: .prevDay)).flatMap { DashboardDay($0) }
        nextDay = (try? c.decode(String.self, forKey: .nextDay)).flatMap { DashboardDay($0) }
        freshness = try? c.decode(Freshness.self, forKey: .freshness)
        sections = try c.decode([Lossy].self, forKey: .sections).compactMap(\.section)
        guard sections.contains(where: { $0.kind == "verdict" && ($0.content != nil || !$0.fallback.isEmpty) })
        else { throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath, debugDescription: "no verdict")) }
    }

    /// Nil when the body is not a contract 1 page.
    static func parse(_ body: [UInt8]) -> TodayPage? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(TodayPage.self, from: Data(body))
    }
}

public struct TodaySection: Decodable, Equatable, Sendable {
    public enum Content: Equatable, Sendable {
        case verdict(Verdict), night(Night), tiles(Tiles), alerts(Alerts), week(Week), tags(Tags), workouts(Workouts)
    }

    public let kind: String
    /// The section as one text. Also what to show for a section with nothing in it (no tiles, no night).
    public let fallback: String
    /// Nil when only the fallback text can be shown.
    public let content: Content?

    private enum CodingKeys: CodingKey { case kind, fallback }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(String.self, forKey: .kind)
        fallback = (try? c.decode(String.self, forKey: .fallback)) ?? ""
        let content: Content?
        switch kind {
        case "verdict": content = (try? Verdict(from: decoder)).map(Content.verdict)
        case "night": content = (try? Night(from: decoder)).map(Content.night)
        case "tiles": content = (try? Tiles(from: decoder)).map(Content.tiles)
        case "alerts": content = (try? Alerts(from: decoder)).map(Content.alerts)
        case "week": content = (try? Week(from: decoder)).map(Content.week)
        case "tags": content = (try? Tags(from: decoder)).map(Content.tags)
        case "workouts": content = (try? Workouts(from: decoder)).map(Content.workouts)
        default: content = nil
        }
        self.content = content?.isDrawable == true ? content : nil
    }
}

// MARK: - What can be drawn

extension TodaySection.Content {
    /// No number that is not finite, no clock time outside the day, no sparkline of unequal series, and no start or
    /// end that is not a date or time: a view may compute with all of them.
    var isDrawable: Bool {
        switch self {
        case .verdict(let verdict):
            return verdict.scores.allSatisfy { Self.finite([$0.value, $0.baseline, $0.low, $0.high]) }
        case .night(let night):
            let stages = night.stages
            return Self.finite([stages?.deepS, stages?.remS, stages?.lightS, stages?.awakeS])
                && night.items.allSatisfy { Self.fits($0.value, $0.valueKind) }
                && [night.bedtimeStart, night.bedtimeEnd].allSatisfy { $0.map(Self.isLocalTime) ?? true }
        case .tiles(let tiles):
            return tiles.items.allSatisfy { tile in
                let spark = tile.spark
                return Self.fits(tile.value, tile.valueKind) && Self.finite(spark.v + spark.low + spark.high)
                    && spark.low.count == spark.v.count && spark.high.count == spark.v.count && Self.areDays(spark.start, spark.end)
            }
        case .alerts(let alerts): return alerts.event.map { Self.areDays($0.start, $0.end) } ?? true
        case .week(let week): return Self.areDays(week.weekStart, week.weekEnd)
        case .tags, .workouts: return true
        }
    }

    private static func finite(_ values: [Double?]) -> Bool { values.allSatisfy { $0?.isFinite ?? true } }

    private static func fits(_ value: Double?, _ kind: ValueKind) -> Bool {
        guard let value else { return true }
        return kind == .timeOfDay ? value >= 0 && value < 24 : value.isFinite
    }

    private static func areDays(_ start: String, _ end: String) -> Bool { DashboardDay(start) != nil && DashboardDay(end) != nil }

    /// "2026-08-09T00:16:37", as the server's `local_time` writes it.
    private static func isLocalTime(_ text: String) -> Bool {
        let parts = text.split(separator: "T", omittingEmptySubsequences: false)
        guard parts.count == 2, DashboardDay(String(parts[0])) != nil else { return false }
        let clock = parts[1].split(separator: ":", omittingEmptySubsequences: false)
        return clock.count == 3 && zip(clock, [24, 60, 60]).allSatisfy { digits, limit in
            digits.utf8.count == 2 && digits.utf8.allSatisfy { (0x30 ... 0x39).contains($0) } && Int(digits)! < limit
        }
    }
}

// MARK: - The kinds

/// A word of the contract; one the app does not know reads as `other`.
public protocol ContractWord: RawRepresentable, Decodable, Equatable, Sendable where RawValue == String {
    static var other: Self { get }
}

extension ContractWord {
    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
    }
}

/// Where a value lies against the owner's usual range.
public enum VsUsual: String, ContractWord {
    case wellAbove = "well-above", above, within, below, wellBelow = "well-below", unknown
    public static var other: VsUsual { .unknown }
}

/// The axis a value is drawn on. `timeOfDay` values are hours after local midnight, in [0, 24).
public enum ValueKind: String, ContractWord {
    case duration, timeOfDay = "time_of_day", number
    public static var other: ValueKind { .number }
}

/// `display` is the value as the server writes it; `value` is for drawing only.
public struct DashboardItem: Decodable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let display: String
    public let value: Double?
    public let unit: String?
    public let valueKind: ValueKind
}

public struct Verdict: Decodable, Equatable, Sendable {
    public struct Score: Decodable, Equatable, Sendable {
        public let kind: String
        public let label: String
        public let display: String
        public let value: Double?
        public let baseline: Double?
        public let low: Double?
        public let high: Double?
        public let vsUsual: VsUsual
        public let good: Bool?
        /// Only on our own score in Oura's place (its label says "(own)"): why it is missing, or that it is calibrating.
        public let note: String?
        /// The score's metric ("sleep.score", or our own one's "own.sleep_score"); nil from an older server.
        public var id: String? = nil
        /// "own" on our own score in Oura's place.
        public var source: String? = nil
    }

    public struct Resilience: Decodable, Equatable, Sendable {
        public let level: String
        public let label: String
    }

    public let sentence: String
    public let scores: [Score]
    public let resilience: Resilience?
}

public struct Night: Decodable, Equatable, Sendable {
    public struct Stages: Decodable, Equatable, Sendable {
        public let deepS: Double?
        public let remS: Double?
        public let lightS: Double?
        public let awakeS: Double?
    }

    /// Local times, "2026-08-09T00:16:37"; nil with no night.
    public let bedtimeStart: String?
    public let bedtimeEnd: String?
    public let stages: Stages?
    public let items: [DashboardItem]
}

public struct Tiles: Decodable, Equatable, Sendable {
    /// One value a day from `start` to `end`, nil where there is none, with the usual range's bounds.
    public struct Spark: Decodable, Equatable, Sendable {
        public let start: String
        public let end: String
        public let v: [Double?]
        public let low: [Double?]
        public let high: [Double?]
    }

    public struct Tile: Decodable, Equatable, Sendable {
        public let id: String
        public let label: String
        public let display: String
        public let value: Double?
        public let unit: String?
        public let valueKind: ValueKind
        public let vsUsual: VsUsual
        public let sentence: String
        public let diff: String?
        public let usual: String?
        public let good: Bool?
        public let note: String?
        public let spark: Spark
    }

    /// Empty on a day with data but no tile with a value in 30 days.
    public let items: [Tile]
}

public struct Alerts: Decodable, Equatable, Sendable {
    public struct Event: Decodable, Equatable, Sendable {
        public let kind: String
        public let title: String
        public let start: String
        public let end: String
        public let summary: String
        public let note: String?
    }

    public struct Alert: Decodable, Equatable, Sendable {
        public let id: String
        public let label: String
        public let display: String
        public let usual: String?
        /// "up" or "down".
        public let direction: String
        public let good: Bool?
        public let reasons: [String]
    }

    public let event: Event?
    public let items: [Alert]
}

public struct Week: Decodable, Equatable, Sendable {
    public let weekStart: String
    public let weekEnd: String
    public let headline: String
    public let sentences: [String]
}

public struct Tags: Decodable, Equatable, Sendable {
    public struct Tag: Decodable, Equatable, Sendable {
        public let label: String
        /// "19:30".
        public let time: String
    }

    public let nightTags: [Tag]
    public let tags: [Tag]
}

public struct Workouts: Decodable, Equatable, Sendable {
    public struct Workout: Decodable, Equatable, Sendable {
        public let label: String
        public let time: String
        public let display: String
    }

    public let items: [Workout]
}
