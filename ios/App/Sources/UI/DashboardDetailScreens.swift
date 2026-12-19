// What the Sleep tab, the Trends tab and the metric screen draw, computed from the server's answers: the session
// switcher, the night's lines split at their gaps, the stage lane, the bedtime and wake chart on one axis across
// midnight, the "vs usual" rows, best, worst and average, the week's unusual days, and the text a chart selection
// reads. Also where Today's cards lead. Platform independent and tested on Linux; SleepView, TrendsView and
// MetricView draw it.

import Foundation

// MARK: - Every detail screen

/// What a detail screen shows for its state: Today's card for the lock, access and error states, and the body.
public struct DetailFace: Equatable, Sendable {
    /// Nil while a body is simply up.
    public let card: TodayFace?
    /// Under an old body: "This was loaded at 07:12."
    public let loadedAt: String?
    public let body: DetailBody?
    /// The dashboard's lock or access state, the same on every path: a screen of two paths shows it once.
    public let isAccess: Bool

    /// `time` writes a phone time for the owner.
    init(_ state: DetailState, time: (UInt64) -> String) {
        if case .access = state { isAccess = true } else { isAccess = false }
        switch state {
        case .access(let access): (card, loadedAt, body) = (TodayFace(access, time: time), nil, nil)
        case .loading: (card, loadedAt, body) = (TodayFace(.loading, time: time), nil, nil)
        case .loaded(let kept): (card, loadedAt, body) = (nil, nil, kept.body)
        case .stale(let since, let reached):
            // Today says "this day"; a detail screen is a page of its own.
            let face = TodayFace(.stale(since: nil, reached: reached), time: time)
            card = reached ? face.saying("Your server could not show this page. Try again later.") : face
            loadedAt = since.map { "This was loaded at \(time($0.atMs))." }
            body = since?.body
        case .noData: (card, loadedAt, body) = (TodayFace(.noData, time: time), nil, nil)
        case .needsUpdate: (card, loadedAt, body) = (TodayFace(.needsUpdate, time: time), nil, nil)
        }
    }
}

extension DetailFace {
    var night: NightPage? { if case .night(let page)? = body { return page } else { return nil } }
    var metric: MetricPage? { if case .metric(let page)? = body { return page } else { return nil } }
    var week: WeekPage? { if case .week(let page)? = body { return page } else { return nil } }
    var metrics: MetricsPage? { if case .metrics(let page)? = body { return page } else { return nil } }
}

extension DashboardModel {
    /// A detail screen's tap on its card: Unlock and Retry show the screen's paths again (Face ID first when locked).
    @discardableResult
    public func perform(_ tap: TodayFace.Tap, paths: [DashboardPath], connect: () -> Void) -> Task<Void, Never>? {
        switch tap {
        case .unlock, .reload: return Task { await show(paths) }
        case .connect: connect()
        case .getAccess: getAccess()
        }
        return nil
    }
}

/// A value against the usual range, as a row that opens its metric.
public struct UsualRow: Equatable, Sendable {
    public let id: String
    public let label: String
    public let display: String
    /// "A little above usual"; nil when nothing is compared (a nap).
    public let phrase: String?
    /// "7h 47m–8h 12m", as the server writes it; a card says "Usual" itself.
    public let range: String?
    /// "Usual 7h 47m–8h 12m".
    public var usual: String? { range.map { "Usual " + $0 } }
    public let note: String?
    public let good: Bool?
    public let link: DashboardLink?
    /// For drawing only: a score's ring, a chip's arrow.
    public let value: Double?
    public let vs: VsUsual
    /// The server's sentence, "74 is a little below your usual range (77–87)."
    public let sentence: String?

    init(_ item: UsualItem, day: DashboardDay, compared: Bool = true) {
        id = item.id
        label = item.label
        display = item.display
        phrase = compared ? (item.value == nil ? "No value for this day" : item.vsUsual.phrase) : nil
        range = compared ? item.usual : nil
        note = item.note
        good = item.good
        // A nap's row would open the metric screen, which shows the main night's value.
        link = compared ? MetricRoute(item.id, end: day).map { .metric($0) } : nil
        value = item.value
        vs = compared ? item.vsUsual : .unknown
        sentence = compared ? item.sentence : nil
    }

    /// For VoiceOver, as one element: "Total sleep, 8h 13m, est., A little above usual, Usual 7h 47m–8h 12m".
    var spoken: String { ([label, display, note, phrase, usual] as [String?]).compactMap { $0 }.joined(separator: ", ") }
}

// MARK: - The night

/// A night's measurement over time, in seconds after the night's origin. A gap breaks the line.
struct NightLine: Equatable {
    struct Point: Equatable, Identifiable {
        let id: Int
        let x: Double
        let value: Double
        /// Points without a gap between them share a run, which is one line.
        let run: Int
        /// The only point of its run, which no line shows.
        var isAlone = false
    }

    let label: String
    let unit: String
    let points: [Point]
    let range: ClosedRange<Double>

    /// Nil with no value to draw.
    init?(_ series: NightSeries?, origin: Int, label: String, unit: String) {
        guard let series, let start = LocalTime.seconds(series.start) else { return nil }
        var points: [Point] = []
        var run = 0, broken = true
        for (index, (t, value)) in zip(series.t, series.v).enumerated() {
            guard let value else {
                broken = true
                continue
            }
            if broken, !points.isEmpty { run += 1 }
            let follows = !broken
            if follows { points[points.count - 1].isAlone = false }
            points.append(Point(id: index, x: Double(start - origin + t), value: value.clamped, run: run, isAlone: !follows))
            broken = false
        }
        guard let low = points.map(\.value).min(), let high = points.map(\.value).max() else { return nil }
        let margin = high > low ? (high - low) * 0.1 : 1
        (self.label, self.unit, self.points, range) = (label, unit, points, (low - margin) ... (high + margin))
    }

    var lastX: Double { points.last?.x ?? 0 }

    /// What a finger on the chart reads: the nearest point's value, "54 bpm".
    func value(at x: Double) -> String? { nearest(x).map { TodayText.value($0.value, kind: .number, unit: unit) } }

    private func nearest(_ x: Double) -> Point? { points.min(by: { abs($0.x - x) < abs($1.x - x) }) }

    /// For VoiceOver: "Heart rate from 48 to 62 bpm".
    var summary: String {
        let values = points.map(\.value)
        return "\(label) from \(TodayText.value(values.min() ?? 0, kind: .number, unit: unit)) to \(TodayText.value(values.max() ?? 0, kind: .number, unit: unit))"
    }
}

/// The night's stages as spans of one lane; a stage the app does not know is left out.
struct StageLane: Equatable {
    struct Span: Equatable, Identifiable {
        let id: Int
        let start: Double
        let end: Double
        let stage: StageBar.Stage
    }

    /// Top to bottom, as the lane's axis lists them.
    static let order: [StageBar.Stage] = [.awake, .rem, .light, .deep]

    let spans: [Span]

    /// Nil without stages: only nights from an Oura export have them. The last stage lasts to `end` (seconds after the
    /// origin), or as long as the one before it.
    init?(_ stages: NightStages?, origin: Int, end: Double?) {
        guard let stages, let start = LocalTime.seconds(stages.start) else { return nil }
        let starts = stages.t.map { Double(start - origin + $0) }
        var spans: [Span] = []
        for (index, name) in stages.stage.enumerated() where index < starts.count {
            let from = starts[index]
            let step = index > 0 ? from - starts[index - 1] : 300
            let to = index + 1 < starts.count ? starts[index + 1] : max(end ?? 0, from + max(step, 1))
            guard let stage = Self.stage(name), to > from else { continue }
            if let last = spans.last, last.stage == stage, last.end == from {
                spans[spans.count - 1] = Span(id: last.id, start: last.start, end: to, stage: stage)
            } else {
                spans.append(Span(id: spans.count, start: from, end: to, stage: stage))
            }
        }
        guard !spans.isEmpty else { return nil }
        self.spans = spans
    }

    /// The stage at `x`, nil between spans.
    func stage(at x: Double) -> StageBar.Stage? { spans.first { $0.start <= x && x < $0.end }?.stage }

    /// For VoiceOver: "Light 3h 10m, Deep 1h 30m, …", the time in each stage, in the lane's order.
    var summary: String {
        Self.order.compactMap { stage in
            let seconds = spans.filter { $0.stage == stage }.reduce(0) { $0 + $1.end - $1.start }
            return seconds > 0 ? stage.rawValue + " " + TodayText.duration(seconds: seconds) : nil
        }.joined(separator: ", ")
    }

    static func stage(_ name: String) -> StageBar.Stage? {
        switch name {
        case "deep": return .deep
        case "rem": return .rem
        case "light": return .light
        case "awake": return .awake
        default: return nil
        }
    }
}

/// The last 30 nights' bedtime and wake time on one axis of hours after the evening's midnight: a bedtime runs on across
/// midnight (01:30 is 25.5), and a wake time is the next morning's (07:00 is 31), so the night lies between them.
struct ScheduleChart: Equatable {
    let bedtime: SparkLine?
    let wake: SparkLine?
    let range: ClosedRange<Double>
    let lastIndex: Int
    let rows: [UsualRow]
    private let bedtimeSeries: DailySeries?
    private let wakeSeries: DailySeries?

    static let wakeShift = 24.0

    init?(_ schedule: [NightPage.Schedule], day: DashboardDay) {
        let bed = schedule.first { $0.item.id == "night.bedtime" }?.series
        let wake = schedule.first { $0.item.id == "night.wake_time" }?.series
        func shifted(_ values: [Double?]) -> [Double?] { values.map { $0.map { $0 + Self.wakeShift } } }
        bedtime = bed.flatMap { SparkLine($0.spark) }
        self.wake = wake.flatMap { SparkLine(Tiles.Spark(start: $0.start.text, end: $0.end.text, v: shifted($0.v), low: shifted($0.low),
                                                          high: shifted($0.high))) }
        let ranges = [bedtime?.range, self.wake?.range].compactMap { $0 }
        guard let low = ranges.map(\.lowerBound).min(), let high = ranges.map(\.upperBound).max() else { return nil }
        range = low ... high
        lastIndex = max(bedtime?.lastIndex ?? 1, self.wake?.lastIndex ?? 1)
        rows = schedule.map { UsualRow($0.item, day: day) }
        (bedtimeSeries, wakeSeries) = (bed, wake)
    }

    /// An axis value as a clock time.
    func label(_ hours: Double) -> String { TodayText.value(hours, kind: .timeOfDay, unit: nil) }

    /// An x axis night, short: "Nov 11".
    func axisDay(_ index: Int) -> String { (bedtimeSeries ?? wakeSeries).map { TodayText.shortDay($0.start.text, plus: index) } ?? "" }

    /// What a finger on day `index` reads: "Thu, Dec 10, 2026 · bedtime 22:24 · wake 07:16".
    func text(at index: Int) -> String? {
        func at(_ series: DailySeries?) -> Double? { series.flatMap { $0.v.indices.contains(index) ? $0.v[index] : nil } }
        let parts = [at(bedtimeSeries).map { "bedtime " + label($0) }, at(wakeSeries).map { "wake " + label($0) }].compactMap { $0 }
        guard let start = (bedtimeSeries ?? wakeSeries)?.start, !parts.isEmpty else { return nil }
        return ([TodayText.day(start.text, plus: index)] + parts).joined(separator: " · ")
    }
}

/// The Sleep tab's night.
struct SleepFace: Equatable {
    struct SessionChoice: Equatable, Identifiable {
        let id: Int
        let label: String
    }

    /// A stage's time against its usual, with its share of the night.
    struct StageRow: Equatable {
        let stage: StageBar.Stage
        let row: UsualRow
        /// Of the stages together, which add up to 1.
        let share: Double
        /// "23%".
        var percent: String { "\(Int((share * 100).rounded()))%" }
    }

    /// The totals that are stages, in the lane's order.
    static let stageIDs: [(id: String, stage: StageBar.Stage)] = [("night.awake_time", .awake), ("night.rem_sleep", .rem),
                                                                   ("night.light_sleep", .light), ("night.deep_sleep", .deep)]

    let title: String
    /// Offered only when the night has more than one session.
    let sessions: [SessionChoice]
    let session: Int
    let previous: NightChoice?
    let next: NightChoice?
    let score: UsualRow?
    let totals: [UsualRow]
    /// The top of the page: the score, or without one (a ring night) the total sleep.
    let hero: UsualRow?
    /// Under the lane: only when deep, light and REM all have a time (export nights).
    let stageRows: [StageRow]
    /// The totals as cards: neither the hero nor a stage row.
    let numbers: [UsualRow]
    /// "00:16 → 07:01 · 6h 35m asleep"; nil without the session's times.
    let span: String?
    /// The time every chart's x counts from: the session's bedtime.
    let origin: Int
    /// The charts' x domain, in seconds after the origin.
    let length: Double
    let heartRate: NightLine?
    let hrv: NightLine?
    /// Nil without stages: no lane is drawn.
    let stages: StageLane?
    let schedule: ScheduleChart?
    /// "est." rows: a ring night's amounts are estimated.
    let isRingNight: Bool

    init(_ page: NightPage) {
        let s = page.session
        title = TodayText.day(page.day.text)
        sessions = page.sessions.count > 1 ? page.sessions.map { SessionChoice(id: $0.index, label: $0.label) } : []
        session = s.index
        previous = page.prevDay.map { NightChoice(day: $0) }
        next = page.nextDay.map { NightChoice(day: $0) }
        score = s.score.map { UsualRow($0, day: page.day) }
        totals = s.totals.map { UsualRow($0, day: page.day, compared: s.isMain) }
        let hero = score ?? totals.first { $0.id == "night.total_sleep" }
        self.hero = hero
        stageRows = Self.stageRows(s.totals, rows: totals)
        let staged = Set(stageRows.map(\.row.id))
        numbers = totals.filter { $0.id != hero?.id && !staged.contains($0.id) }
        let starts = [s.bedtimeStart, s.heartRate?.start, s.hrv?.start, s.stages?.start].compactMap { $0.flatMap(LocalTime.seconds) }
        let origin = s.bedtimeStart.flatMap(LocalTime.seconds) ?? starts.min() ?? 0
        let end = s.bedtimeEnd.flatMap(LocalTime.seconds).map { Double($0 - origin) }
        heartRate = NightLine(s.heartRate, origin: origin, label: "Heart rate", unit: "bpm")
        hrv = NightLine(s.hrv, origin: origin, label: "HRV", unit: "ms")
        stages = StageLane(s.stages, origin: origin, end: end)
        length = max([end ?? 0, heartRate?.lastX ?? 0, hrv?.lastX ?? 0, stages?.spans.last?.end ?? 0].max() ?? 0, 60)
        self.origin = origin
        schedule = s.isMain ? ScheduleChart(page.schedule, day: page.day) : nil
        isRingNight = s.source == "ring"
        sessionDay = page.day
        let asleep = totals.first { $0.id == "night.total_sleep" }.map { " · " + $0.display + " asleep" } ?? ""
        span = s.bedtimeStart.flatMap(LocalTime.seconds).flatMap { from in
            s.bedtimeEnd.flatMap(LocalTime.seconds).map { LocalTime.clock(from) + " → " + LocalTime.clock($0) + asleep }
        }
    }

    /// Minutes of a stage's total; nil for a unit the app does not know.
    static func minutes(_ item: UsualItem) -> Double? {
        guard let value = item.value, value.isFinite, value >= 0 else { return nil }
        switch item.unit {
        case "h": return value * 60
        case "min": return value
        case "s": return value / 60
        default: return nil
        }
    }

    private static func stageRows(_ items: [UsualItem], rows: [UsualRow]) -> [StageRow] {
        let found = stageIDs.compactMap { entry -> (StageBar.Stage, UsualRow, Double)? in
            guard let index = items.firstIndex(where: { $0.id == entry.id }), let minutes = minutes(items[index]) else { return nil }
            return (entry.stage, rows[index], minutes)
        }
        let stages = Set(found.map(\.0))
        let all = found.reduce(0) { $0 + $1.2 }
        guard stages.isSuperset(of: [.deep, .light, .rem]), all > 0 else { return [] }
        return found.map { StageRow(stage: $0.0, row: $0.1, share: $0.2 / all) }
    }

    private let sessionDay: DashboardDay

    /// The switcher's title: the session shown.
    var sessionLabel: String { sessions.first { $0.id == session }?.label ?? "" }

    /// The switcher's choice: the same night, as a day, so that the session is that night's.
    func choose(_ session: Int) -> NightChoice { NightChoice(day: sessionDay, session: session) }

    /// An x axis value as a clock time.
    func clock(_ x: Double) -> String { LocalTime.clock(origin + Int(x.clamped)) }

    /// What a finger on the night's card reads, across the lane and both lines: "02:14 · Light · 54 bpm · 48 ms".
    func reading(at x: Double) -> String? {
        let parts = [stages?.stage(at: x)?.rawValue, heartRate?.value(at: x), hrv?.value(at: x)].compactMap { $0 }
        return parts.isEmpty ? nil : ([clock(x)] + parts).joined(separator: " · ")
    }

    /// Above the page while it is not loaded: the night asked for.
    static func title(of choice: NightChoice) -> String { choice.day == .latest ? "Last night" : TodayText.day(choice.day.text) }
}

// MARK: - A metric

/// The metric screen's page.
struct MetricFace: Equatable {
    /// The colour a metric is drawn in: a score's family, or one of the signals.
    enum Signal: Equatable {
        case family(ThemeValues.Score)
        case hrv, heartRate, temperature, breath, steps
    }

    struct StatRow: Equatable {
        let title: String
        let display: String
        let detail: String
    }

    let title: String
    let display: String
    /// The server's sentence, "67 ms is above your usual range (49–59 ms): a good sign".
    let sentence: String
    let usual: String?
    let line: SparkLine?
    let stats: [StatRow]
    /// Weakest first; one without a value last.
    let contributors: [MetricPage.Contributor]
    let days: MetricDays
    /// A score's family: the hero is its ring, and only a score has contributors. Nil: the hero is the number.
    let score: ThemeValues.Score?
    /// Our own score ("own.sleep_score"): its ring is marked as ours and `about` says it is not Oura's.
    let own: Bool
    let about: String?
    let value: Double?
    /// "A little above usual" for the chip; nil when nothing is known.
    let phrase: String?
    let vs: VsUsual
    let good: Bool?
    let signal: Signal
    private let series: DailySeries
    private let kind: ValueKind
    private let unit: String?

    init(_ page: MetricPage) {
        let current = page.current
        title = page.label
        display = current.display
        sentence = current.sentence ?? (current.value == nil ? "No value for this day" : current.vsUsual.phrase)
        usual = current.usual.map { "Usual " + $0 }
        line = SparkLine(page.series.spark)
        let s = page.stats
        if s.count == 0 {
            stats = [StatRow(title: "No value", display: "–", detail: "None in these \(page.days.rawValue) days")]
        } else {
            stats = [s.best.map { StatRow(title: "Best", display: $0.display, detail: TodayText.day($0.day.text)) },
                     s.average.map { StatRow(title: "Average", display: $0.display, detail: s.count == 1 ? "1 day with a value" : "\(s.count) days with a value") },
                     s.worst.map { StatRow(title: "Worst", display: $0.display, detail: TodayText.day($0.day.text)) }]
                .compactMap { $0 }
        }
        let score = Self.score(page.id.text)
        self.score = score
        own = page.id.text.hasPrefix("own.")
        about = own ? page.description : nil
        // Stable: equal values keep the server's order.
        func weight(_ c: MetricPage.Contributor) -> Double { c.value.flatMap { $0.isFinite ? $0 : nil } ?? .infinity }
        contributors = score == nil ? [] : page.contributors.enumerated().sorted { a, b in
            (weight(a.element), a.offset) < (weight(b.element), b.offset)
        }.map(\.element)
        value = current.value
        phrase = current.value == nil || current.vsUsual == .unknown ? nil : current.vsUsual.phrase
        vs = current.vsUsual
        good = current.good
        signal = score.map { .family($0) } ?? Self.signal(page.id.text)
        days = page.days
        (series, kind, unit) = (page.series, current.valueKind, current.unit)
    }

    /// An axis value as the metric writes it.
    func label(_ value: Double) -> String { TodayText.value(value, kind: kind, unit: unit) }

    /// What a finger on day `index` reads: "Thu, Dec 10, 2026: 67 ms · usual 49 ms–59 ms".
    func text(at index: Int) -> String? {
        guard series.v.indices.contains(index) else { return nil }
        let day = TodayText.day(series.start.text, plus: index)
        guard let value = series.v[index] else { return day + ": no value" }
        var text = day + ": " + label(value)
        if let low = series.low[index], let high = series.high[index] { text += " · usual " + label(low) + "–" + label(high) }
        return text
    }

    static func path(_ route: MetricRoute, days: MetricDays) -> DashboardPath { .metric(route.id, end: route.end, days: days) }

    /// "sleep.score" and our own "own.sleep_score" are the sleep family's; any other id is not a score.
    static func score(_ id: String) -> ThemeValues.Score? {
        let parts = id.split(separator: ".")
        guard parts.count == 2 else { return nil }
        if parts[0] == "own", parts[1].hasSuffix("_score") { return ThemeValues.Score(rawValue: String(parts[1].dropLast(6))) }
        guard parts[1] == "score" else { return nil }
        return ThemeValues.Score(rawValue: String(parts[0]))
    }

    /// A signal by the words of its id; otherwise its category's family ("night." is sleep's).
    static func signal(_ id: String) -> Signal {
        let name = id.split(separator: ".").last.map(String.init) ?? ""
        if name.contains("hrv") { return .hrv }
        if name.contains("heart_rate") || name.contains("hr_") { return .heartRate }
        if name.contains("temp") { return .temperature }
        if name.contains("breath") { return .breath }
        if name.contains("steps") { return .steps }
        switch id.split(separator: ".").first {
        case "readiness": return .family(.readiness)
        case "activity": return .family(.activity)
        default: return .family(.sleep)
        }
    }

    /// An x axis day, short: "Nov 1".
    func axisDay(_ index: Int) -> String { TodayText.shortDay(series.start.text, plus: index) }
}

extension TodayText {
    /// "Nov 1": the day `offset` days after `start`, for an axis.
    static func shortDay(_ start: String, plus offset: Int) -> String {
        let parts = day(start, plus: offset).components(separatedBy: ", ")
        return parts.count == 3 ? parts[1] : parts.joined(separator: ", ")
    }
}

// MARK: - The week and the metric list

/// The Trends tab's week.
struct WeekFace: Equatable {
    struct Line: Equatable {
        let text: String
        let link: DashboardLink?
    }

    struct Unusual: Equatable {
        /// "Readiness score 62".
        let title: String
        /// "usual 78 · after Alcohol · recovery has been low".
        let detail: String
        let day: String
        let isUp: Bool
        let good: Bool?
        let link: DashboardLink?
    }

    struct Event: Equatable {
        let title: String
        let days: String
        let summary: String
        let note: String?
    }

    let title: String
    let headline: String
    /// The sentences, each opening its metric when a highlight names one; then the highlights no sentence holds.
    let lines: [Line]
    let events: [Event]
    let unusual: [Unusual]
    let previous: DashboardDay?
    let next: DashboardDay?

    init(_ page: WeekPage) {
        title = TodayText.days(page.weekStart.text, page.weekEnd.text)
        headline = page.headline
        func link(_ highlight: WeekPage.Highlight?) -> DashboardLink? {
            highlight.flatMap { h in h.id.flatMap { MetricRoute($0, end: h.day ?? page.weekEnd) }.map { .metric($0) } }
        }
        let said = Set(page.sentences)
        lines = page.sentences.map { sentence in Line(text: sentence, link: link(page.highlights.first { $0.text == sentence && $0.id != nil })) }
            + page.highlights.filter { !said.contains($0.text) && $0.kind != "anomaly" }.map { Line(text: $0.text, link: link($0)) }
        events = page.events.map { Event(title: $0.title, days: TodayText.days($0.start, $0.end), summary: $0.summary, note: $0.note) }
        unusual = page.anomalies.map { a in
            Unusual(title: a.label + " " + a.display, detail: ([a.usual].compactMap { $0 } + a.reasons).joined(separator: " · "),
                    day: TodayText.day(a.day.text), isUp: a.direction != "down", good: a.good,
                    link: MetricRoute(a.id, end: a.day).map { .metric($0) })
        }
        previous = page.prevWeekEnd
        next = page.nextWeekEnd
    }

    /// Above the week while it is not loaded.
    static func title(of end: DashboardDay) -> String { end == .latest ? "This week" : "Week to " + TodayText.day(end.text) }
}

/// The Trends tab's metrics by category, each with its last value.
struct MetricsFace: Equatable {
    struct Row: Equatable {
        let label: String
        let display: String
        let phrase: String
        /// "Thu, Dec 10, 2026" when the value is older than the list's day.
        let day: String?
        let good: Bool?
        let link: DashboardLink?
    }

    struct Group: Equatable {
        let label: String
        let rows: [Row]
    }

    let groups: [Group]

    init(_ page: MetricsPage) {
        groups = page.groups.map { group in
            Group(label: group.label, rows: group.metrics.map { chip in
                Row(label: chip.label, display: chip.display, phrase: chip.value == nil ? "No value" : chip.vsUsual.phrase,
                    day: chip.day == page.day ? nil : TodayText.day(chip.day.text), good: chip.good,
                    link: MetricRoute(chip.id, end: chip.day).map { .metric($0) })
            })
        }
    }
}

// MARK: - Where Today's cards lead

extension Tiles.Tile {
    func link(_ day: DashboardDay) -> DashboardLink? { MetricRoute(id, end: day).map { .metric($0) } }
}

extension Alerts.Alert {
    func link(_ day: DashboardDay) -> DashboardLink? { MetricRoute(id, end: day).map { .metric($0) } }
}

extension Verdict.Score {
    /// Our own score's too: the server shows its metric screen while the owner shows the score (N9).
    func link(_ day: DashboardDay) -> DashboardLink? { id.flatMap { MetricRoute($0, end: day) }.map { .metric($0) } }
}

extension Week {
    /// The Trends tab on this week; nil for a week whose end is not a day.
    var link: DashboardLink? { DashboardDay(weekEnd).map { .week($0) } }
}
