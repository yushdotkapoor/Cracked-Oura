// What the Today views draw that is computed on the phone: the sparklines' points, the stage bar, and the few texts
// the server does not write. Platform independent and tested on Linux. A number of the server's may be any finite
// one (`isDrawable`), so each is clamped here before it is computed with: Int(_:) stops the app on one too large.

import Foundation

extension Double {
    /// Within ±1e9, far past every metric and far inside Int.
    var clamped: Double { Swift.min(Swift.max(self, -1e9), 1e9) }
}

enum TodayText {
    /// "Thu, Dec 10, 2026", in English as every text of the app and the server; a text that is not a day stays as it is.
    static func day(_ text: String) -> String {
        guard DashboardDay(text) != nil, let date = date(text) else { return text }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "EEE, MMM d, yyyy"
        return formatter.string(from: date)
    }

    static func days(_ start: String, _ end: String) -> String { start == end ? day(start) : "\(day(start)) – \(day(end))" }

    /// The day `offset` days after `start`.
    static func day(_ start: String, plus offset: Int) -> String {
        guard let first = date(start), let date = calendar.date(byAdding: .day, value: offset, to: first) else { return start }
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        func two(_ number: Int?) -> String { let text = String(number ?? 0); return text.count < 2 ? "0" + text : text }
        return day("\(parts.year ?? 0)-\(two(parts.month))-\(two(parts.day))")
    }

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? calendar.timeZone
        return calendar
    }()

    private static func date(_ day: String) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// "7h 10m", "45m".
    static func duration(seconds: Double) -> String {
        let minutes = Int((abs(seconds.clamped) / 60).rounded())
        let text = minutes < 60 ? "\(minutes)m" : minutes % 60 == 0 ? "\(minutes / 60)h" : "\(minutes / 60)h \(minutes % 60)m"
        return seconds < 0 && minutes > 0 ? "−" + text : text
    }

    /// A point of a sparkline, for VoiceOver: the server writes only the day's own value.
    static func value(_ value: Double, kind: ValueKind, unit: String?) -> String {
        let value = value.clamped
        switch (kind, unit) {
        case (.timeOfDay, _):
            let minutes = ((Int((value * 60).rounded()) % 1440) + 1440) % 1440
            return String(format: "%02d:%02d", minutes / 60, minutes % 60)
        case (.duration, "h"): return duration(seconds: value * 3600)
        case (.duration, "min"): return duration(seconds: value * 60)
        case (.duration, "s"): return duration(seconds: value)
        default:
            let hundredths = Int((abs(value) * 100).rounded())
            var text = String(hundredths / 100)
            if hundredths % 100 != 0 { text += String(format: ".%02d", hundredths % 100) }
            if text.contains("."), text.hasSuffix("0") { text.removeLast() }
            return (value < 0 && hundredths > 0 ? "−" : "") + text + (unit.map { $0.isEmpty ? "" : $0 == "%" ? "%" : " " + $0 } ?? "")
        }
    }
}

extension VsUsual {
    /// A tile's line; the colour says only whether it is a good sign.
    var phrase: String {
        switch self {
        case .wellAbove: return "Well above usual"
        case .above: return "A little above usual"
        case .within: return "In your usual range"
        case .below: return "A little below usual"
        case .wellBelow: return "Well below usual"
        case .unknown: return "No usual range yet"
        }
    }
}

extension Tiles.Tile {
    var phrase: String { value == nil ? "No value for this day" : vsUsual.phrase }
    /// The tile as VoiceOver reads it.
    var spoken: String { [label + ": " + display, sentence, note].compactMap { $0 }.joined(separator: ". ") }
}

extension Verdict {
    /// A day without Oura's scores has only the sentence, and our own scores where shown: a missing one with its note.
    var shownScores: [Score] { scores.filter { $0.value != nil || $0.note != nil } }
}

extension Verdict.Score {
    /// The line under a score: where it lies against its usual range, then an own score's note.
    var caption: String { [value == nil ? nil : vsUsual.phrase, note].compactMap { $0 }.joined(separator: " · ") }
}

extension TodaySection {
    /// What to draw; nil for the fallback text, also when there is nothing in the section.
    var drawn: Content? {
        switch content {
        case .night(let night): return night.items.isEmpty && StageBar(night.stages).parts.isEmpty ? nil : content
        case .tiles(let tiles): return tiles.items.isEmpty ? nil : content
        case .alerts(let alerts): return alerts.event == nil && alerts.items.isEmpty ? nil : content
        case .tags(let tags): return tags.nightTags.isEmpty && tags.tags.isEmpty ? nil : content
        case .workouts(let workouts): return workouts.items.isEmpty ? nil : content
        case .verdict, .week, nil: return content
        }
    }
}

/// The night's stages as parts of one bar, in the web's order; a stage without time has none.
struct StageBar: Equatable {
    enum Stage: String { case deep = "Deep", rem = "REM", light = "Light", awake = "Awake" }

    struct Part: Equatable {
        let stage: Stage
        /// Of the bar; all parts together are 1.
        let share: Double
        let duration: String
    }

    let parts: [Part]

    init(_ stages: Night.Stages?) {
        let known: [(Stage, Double)] = [(.deep, stages?.deepS), (.rem, stages?.remS), (.light, stages?.lightS), (.awake, stages?.awakeS)]
            .compactMap { stage, seconds in seconds.map { (stage, $0.clamped) } }.filter { $0.1 > 0 }
        let total = known.reduce(0) { $0 + $1.1 }
        parts = known.map { Part(stage: $0.0, share: $0.1 / total, duration: TodayText.duration(seconds: $0.1)) }
    }
}

/// A tile's 30 days as the chart draws them.
struct SparkLine: Equatable {
    struct Point: Equatable, Identifiable {
        /// Days after the first one.
        let id: Int
        let value: Double
        /// Points next to each other share a run: the line does not cross a day without a value.
        let run: Int
        /// The only one of its run, which no line shows.
        fileprivate(set) var isAlone = false
    }

    struct Band: Equatable, Identifiable {
        let id: Int
        let low: Double
        let high: Double
        let run: Int
    }

    let points: [Point]
    let band: [Band]
    let lastIndex: Int
    /// Holds every point and the band, and is never empty.
    let range: ClosedRange<Double>
    private let start: String

    /// Nil when there is no value to draw.
    init?(_ spark: Tiles.Spark) {
        var points: [Point] = [], band: [Band] = []
        for (day, value) in spark.v.enumerated() {
            guard let value else { continue }
            let follows = points.last?.id == day - 1
            if follows { points[points.count - 1].isAlone = false }
            points.append(Point(id: day, value: value.clamped, run: follows ? points.last!.run : day, isAlone: !follows))
        }
        guard !points.isEmpty else { return nil }
        for (day, (low, high)) in zip(spark.low, spark.high).enumerated() {
            guard let low = low?.clamped, let high = high?.clamped, low <= high else { continue }
            band.append(Band(id: day, low: low, high: high, run: band.last?.id == day - 1 ? band.last!.run : day))
        }
        let all = points.map(\.value) + band.flatMap { [$0.low, $0.high] }
        let low = all.min() ?? 0, high = all.max() ?? 0
        let margin = high > low ? (high - low) * 0.08 : 1
        self.points = points
        self.band = band
        lastIndex = max(spark.v.count - 1, 1)
        range = (low - margin) ... (high + margin)
        start = spark.start
    }

    func day(_ index: Double) -> String { TodayText.day(start, plus: Int(index.clamped.rounded())) }
}

extension SyncStrip {
    /// The toolbar pill's words: the sync time alone ("06:12"), else the state in two words. `text` says it all to
    /// VoiceOver.
    var pill: String {
        if let syncing {
            switch syncing.phase {
            case .connecting: return "Connecting"
            case .unlocking: return "Unlocking"
            case .preparing: return "Preparing"
            case .reading: return syncing.percent.map { "Reading \($0)%" } ?? "Reading"
            case .uploading: return toUpload > 0 ? "Uploading \(toUpload)" : "Uploading"
            case .done, .failed: break
            }
        }
        switch kind {
        case .ok:
            let first = text.components(separatedBy: " · ")[0], prefix = "Ring synced "
            return first.hasPrefix(prefix) ? String(first.dropFirst(prefix.count)) : "Not synced"
        case .attention: return "Attention"
        case .pair: return "Pair ring"
        }
    }

    var tone: ThemeValues.Tone {
        if syncing != nil { return .neutral }
        switch kind {
        case .ok: return .good
        case .attention: return .warn
        case .pair: return .neutral
        }
    }
}

extension VsUsual {
    /// A score's chip under its ring, short: three rings share a row. VoiceOver reads `phrase`.
    var short: String {
        switch self {
        case .wellAbove: return "Well above"
        case .above: return "Above"
        case .within: return "Usual"
        case .below: return "Below"
        case .wellBelow: return "Well below"
        case .unknown: return "No usual yet"
        }
    }
}

extension Verdict.Score {
    /// The ring's colours; a kind from a newer server is drawn in readiness's.
    var family: ThemeValues.Score { ThemeValues.Score(rawValue: kind) ?? .readiness }
}

extension Night {
    /// "22:50 – 06:40 · 7h 10m asleep", of the server's own items; nil without them.
    var span: String? {
        let shown = Dictionary(items.map { ($0.id, $0.display) }, uniquingKeysWith: { first, _ in first })
        var parts: [String] = []
        if let start = shown["night.bedtime"], let end = shown["night.wake_time"] { parts.append(start + " – " + end) }
        if let asleep = shown["night.total_sleep"] { parts.append(asleep + " asleep") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The items the span does not say.
    var figures: [DashboardItem] {
        let ids = Set(items.map(\.id))
        var inSpan: Set = ["night.total_sleep"]
        if ids.isSuperset(of: ["night.bedtime", "night.wake_time"]) { inSpan.formUnion(["night.bedtime", "night.wake_time"]) }
        return items.filter { !inSpan.contains($0.id) }
    }
}

extension Alerts.Event {
    var isGood: Bool { kind == "great_recovery" }
}

extension TodayPage {
    private static let order = ["verdict", "alerts", "night", "tiles", "week", "tags", "workouts"]

    /// The sections in Today's order: the verdict, the alerts (an event, what stood out), the night, the tiles, the
    /// week, the tags and workouts. A section of a newer kind comes last; each keeps the server's order within its rank.
    var ordered: [TodaySection] {
        func rank(_ kind: String) -> Int { Self.order.firstIndex(of: kind) ?? Self.order.count }
        return sections.enumerated().sorted { (rank($0.element.kind), $0.offset) < (rank($1.element.kind), $1.offset) }.map(\.element)
    }

    /// The workouts, drawn in the tags' card when there are tags too.
    var workouts: Workouts? {
        sections.lazy.compactMap { section -> Workouts? in
            if case .workouts(let workouts)? = section.drawn { return workouts }
            return nil
        }.first
    }

    var hasTags: Bool {
        sections.contains { section in
            if case .tags? = section.drawn { return true }
            return false
        }
    }
}
