// The Sleep tab: a night of the shared dashboard (its lock, its states), with the session switcher, the score (or the
// total sleep) as the hero, one card with the stage lane, heart rate and HRV on one time axis, the stages' shares, the
// totals as cards against their usual range and 30 nights of bedtime and wake. It holds no logic of its own: SleepFace
// (DashboardDetailScreens.swift) computes what is drawn. Compiled only with Apple's SDK; not built on Linux.
//
// Nothing of the night shows unless the app is in front, so the app switcher's snapshot holds no health value.

#if canImport(SwiftUI) && canImport(UIKit) && canImport(Charts)
import Charts
import SwiftUI
import UIKit

struct SleepView: View {
    let dashboard: DashboardModel
    @Binding var choice: NightChoice
    let go: (DashboardLink) -> Void
    let connect: () -> Void
    @StateObject private var redraw: Redraw
    @Environment(\.scenePhase) private var scenePhase

    init(dashboard: DashboardModel, choice: Binding<NightChoice>, go: @escaping (DashboardLink) -> Void, connect: @escaping () -> Void) {
        self.dashboard = dashboard
        _choice = choice
        self.go = go
        self.connect = connect
        _redraw = StateObject(wrappedValue: Redraw(dashboard.onChange))
    }

    var body: some View {
        let paths = [choice.path]
        let face = dashboard.face(choice.path)
        let sleep = face.night.map { SleepFace($0) }
        // Typed one at a time: one long expression in a view body is slow for the type checker.
        let previous: (() -> Void)? = sleep?.previous.map { day in { choice = day } }
        let next: (() -> Void)? = sleep?.next.map { day in { choice = day } }
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.gap) {
                ChevronHeader(title: sleep?.title ?? SleepFace.title(of: choice), unit: "night", previous: previous, next: next)
                DetailSection(face: face, dashboard: dashboard, perform: { dashboard.perform($0, paths: paths, connect: connect) }) {
                    if let sleep { NightContent(sleep: sleep, choose: { choice = $0 }, go: go) }
                }
            }
            .padding(Theme.Space.page)
            .frame(maxWidth: .infinity, alignment: .leading)
            .redacted(reason: scenePhase == .active ? [] : .privacy)
        }
        .detailPage()
        .refreshable { await dashboard.show(paths) }
        .task(id: DetailVisit(paths: paths, visit: dashboard.visits)) { await dashboard.show(paths) }
        .navigationTitle("Sleep")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// What a detail screen loads for: its paths, and each unlock and return of the app.
struct DetailVisit: Equatable {
    let paths: [DashboardPath]
    let visit: Int
}

private struct NightContent: View {
    let sleep: SleepFace
    let choose: (NightChoice) -> Void
    let go: (DashboardLink) -> Void

    var body: some View {
        if !sleep.sessions.isEmpty {
            Menu {
                ForEach(sleep.sessions) { session in
                    Button { choose(sleep.choose(session.id)) } label: { Text(verbatim: session.label) }
                }
            } label: {
                Label { Text(verbatim: sleep.sessionLabel) } icon: { Image(systemName: "moon.zzz") }
                    .font(Theme.Typeface.label)
                    .foregroundStyle(Theme.Palette.accent)
            }
            .accessibilityHint("Shows another sleep of this night")
        }
        if let hero = sleep.hero { NightHero(sleep: sleep, hero: hero, go: go) }
        // Said once for the whole night, with or without a hero.
        if sleep.isRingNight { StatusPill(text: "Estimated by the ring", tone: .neutral) }
        if sleep.stages != nil || sleep.heartRate != nil || sleep.hrv != nil { NightChartsCard(sleep: sleep) }
        if !sleep.stageRows.isEmpty { StageRowsCard(rows: sleep.stageRows, go: go) }
        if !sleep.numbers.isEmpty { NumbersGrid(rows: sleep.numbers, go: go) }
        if let schedule = sleep.schedule { ScheduleCard(chart: schedule, go: go) }
    }
}

// MARK: - The hero

/// The score as a ring with the server's sentence; a night without one (a ring night) leads with its total sleep.
private struct NightHero: View {
    let sleep: SleepFace
    let hero: UsualRow
    let go: (DashboardLink) -> Void

    var body: some View {
        LinkedCard(link: hero.link, go: go) {
            GlowCard(tone: Theme.Palette.score(.sleep).from, hero: true) {
                VStack(spacing: Theme.Space.s) {
                    if sleep.score != nil {
                        ScoreRing(value: hero.value, display: hero.display, score: .sleep, label: hero.label)
                    } else {
                        VStack(spacing: Theme.Space.xxs) {
                            Text(verbatim: hero.label).font(Theme.Typeface.label).foregroundStyle(Theme.Palette.textMuted)
                            Text(verbatim: hero.display).font(Theme.Typeface.valueLarge).foregroundStyle(Theme.Palette.text)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(verbatim: hero.spoken))
                    }
                    if let text = hero.sentence ?? hero.phrase { InsightLine(text: text) }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            }
        }
    }
}

// MARK: - The night's card

/// The stage lane, heart rate and HRV on one time axis; a finger on any of them reads all three at that time, in the
/// card's header.
private struct NightChartsCard: View {
    let sleep: SleepFace
    @State private var selected: Double?
    /// One width for every chart's y labels, so that their time axes line up.
    @ScaledMetric(relativeTo: .caption2) private var labelWidth: CGFloat = 40

    var body: some View {
        GlowCard {
            // Always one line, so the charts never move while a finger reads them.
            let header = selected.flatMap({ sleep.reading(at: $0) }) ?? sleep.span
            Text(verbatim: header ?? " ")
                .font(.caption.monospacedDigit())
                .foregroundStyle(selected == nil ? Theme.Palette.textMuted : Theme.Palette.text)
                .lineLimit(1)
                .accessibilityHidden(header == nil)   // the placeholder " " only holds the line
            if let lane = sleep.stages {
                StageLaneChart(lane: lane, sleep: sleep, selected: $selected, axis: sleep.heartRate == nil && sleep.hrv == nil, labelWidth: labelWidth)
            }
            if let line = sleep.heartRate {
                NightLineChart(line: line, color: Theme.Palette.hr, sleep: sleep, selected: $selected, axis: sleep.hrv == nil, labelWidth: labelWidth)
            }
            if let line = sleep.hrv {
                NightLineChart(line: line, color: Theme.Palette.hrv, sleep: sleep, selected: $selected, axis: true, labelWidth: labelWidth)
            }
        }
    }
}

/// The y labels of the night's charts, each `width` wide.
@MainActor
private enum NightAxes {
    @AxisContentBuilder
    static func stages(width: CGFloat) -> some AxisContent {
        AxisMarks(position: .leading) { value in
            AxisValueLabel {
                Text(verbatim: value.as(String.self) ?? "")
                    .font(.caption2)
                    .foregroundStyle(Theme.Palette.textFaint)
                    .frame(width: width, alignment: .leading)
            }
        }
    }

    @AxisContentBuilder
    static func values(width: CGFloat) -> some AxisContent {
        AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
            AxisGridLine().foregroundStyle(Theme.Palette.grid)
            AxisValueLabel {
                Text(verbatim: value.as(Double.self).map { String(Int($0.rounded())) } ?? "")
                    .font(.caption2)
                    .foregroundStyle(Theme.Palette.textFaint)
                    .frame(width: width, alignment: .leading)
            }
        }
    }
}

/// The stages on their own axis, so that colour is never the only cue.
private struct StageLaneChart: View {
    let lane: StageLane
    let sleep: SleepFace
    @Binding var selected: Double?
    /// Only the card's last chart writes the times.
    let axis: Bool
    let labelWidth: CGFloat
    @ScaledMetric private var height: CGFloat = 100

    var body: some View {
        Chart {
            spans
            ChartParts.selection(selected)
        }
        .chartXScale(domain: 0 ... sleep.length)
        .chartYScale(domain: StageLane.order.map(\.rawValue))
        .chartXAxis { ChartParts.axis(count: 4, label: sleep.clock) }
        .chartXAxis(axis ? .automatic : .hidden)
        .chartYAxis { NightAxes.stages(width: labelWidth) }
        .chartLegend(.hidden)
        .chartXSelection(value: $selected)
        .frame(height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "Sleep stages over the night"))
        .accessibilityValue(Text(verbatim: lane.summary))
        .accessibilityChartDescriptor(StageLaneDescriptor(lane: lane, sleep: sleep))
    }

    @ChartContentBuilder
    private var spans: some ChartContent {
        ForEach(lane.spans) { span in
            RectangleMark(xStart: .value("From", span.start), xEnd: .value("To", span.end), y: .value("Stage", span.stage.rawValue),
                          height: .ratio(0.7))
                .foregroundStyle(span.stage.color)
                .cornerRadius(Theme.Radius.stage)
        }
    }
}

/// Heart rate or HRV in its signal's colour, one line a run between gaps.
private struct NightLineChart: View {
    let line: NightLine
    let color: Color
    let sleep: SleepFace
    @Binding var selected: Double?
    let axis: Bool
    let labelWidth: CGFloat
    @ScaledMetric private var height: CGFloat = 96

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(verbatim: line.label).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textMuted)
        }
        .accessibilityHidden(true)
        Chart {
            marks
            ChartParts.selection(selected)
        }
        .chartXScale(domain: 0 ... sleep.length)
        .chartYScale(domain: line.range)
        .chartXAxis { ChartParts.axis(count: 4, label: sleep.clock) }
        .chartXAxis(axis ? .automatic : .hidden)
        .chartYAxis { NightAxes.values(width: labelWidth) }
        .chartLegend(.hidden)
        .chartXSelection(value: $selected)
        .frame(height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: line.summary))
        .accessibilityChartDescriptor(NightLineDescriptor(line: line, sleep: sleep))
    }

    @ChartContentBuilder
    private var marks: some ChartContent {
        ForEach(line.points) { point in
            LineMark(x: .value("Time", point.x), y: .value(line.label, point.value), series: .value("Run", "run \(point.run)"))
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                .interpolationMethod(.monotone)
            if point.isAlone {
                PointMark(x: .value("Time", point.x), y: .value(line.label, point.value))
                    .foregroundStyle(color)
                    .symbolSize(16)
            }
        }
    }
}

// MARK: - Stages and numbers

/// Each stage's share of the night as one bar, then a row a stage: its time, share and usual range.
private struct StageRowsCard: View {
    let rows: [SleepFace.StageRow]
    let go: (DashboardLink) -> Void

    var body: some View {
        SectionHeader("Stages")
        GlowCard {
            GeometryReader { space in
                let gaps = CGFloat(rows.count - 1) * 2
                HStack(spacing: 2) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        RoundedRectangle(cornerRadius: Theme.Radius.stage, style: .continuous)
                            .fill(row.stage.color)
                            .frame(width: max(0, (space.size.width - gaps) * row.share))
                    }
                }
            }
            .frame(height: 10)
            .accessibilityHidden(true)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                LinkedCard(link: row.row.link, go: go) { StageRowView(row: row) }
            }
        }
    }
}

private struct StageRowView: View {
    let row: SleepFace.StageRow

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
            Circle().fill(row.stage.color).frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.row.label).font(Theme.Typeface.label).foregroundStyle(Theme.Palette.text)
                Text(verbatim: ([row.percent] + [row.row.usual].compactMap { $0 }).joined(separator: " · "))
                    .font(Theme.Typeface.caption)
                    .foregroundStyle(Theme.Palette.textFaint)
            }
            Spacer(minLength: Theme.Space.xs)
            Text(verbatim: row.row.display).font(.subheadline.weight(.semibold)).monospacedDigit().foregroundStyle(Theme.Palette.text)
        }
        .padding(.vertical, Theme.Space.xxs)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: row.row.spoken + ", " + row.percent + " of the night"))
    }
}

/// The night's other totals as cards, two a row: the value, the change as a chip and the usual range.
private struct NumbersGrid: View {
    let rows: [UsualRow]
    let go: (DashboardLink) -> Void

    var body: some View {
        SectionHeader("The numbers")
        LazyVGrid(columns: [GridItem(.flexible(), spacing: Theme.Space.s, alignment: .top), GridItem(.flexible(), alignment: .top)],
                  spacing: Theme.Space.s) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                LinkedCard(link: row.link, go: go) { NumberCard(row: row) }
            }
        }
    }
}

private struct NumberCard: View {
    let row: UsualRow

    var body: some View {
        let chip = row.phrase.map { DeltaChip(text: $0, vs: row.vs, tone: ThemeValues.Tone(good: row.good)) }
        MetricCard(label: row.label, display: row.display, signal: MetricFace.signal(row.id).color, chip: chip, usual: row.range,
                   spoken: row.spoken) { EmptyView() }
    }
}

// MARK: - Schedule

/// Bedtime and wake on one axis that runs across midnight, each over its usual band: wake, the next morning, is drawn
/// above bedtime. Bedtime is in sleep's colour, wake in activity's.
private struct ScheduleCard: View {
    let chart: ScheduleChart
    let go: (DashboardLink) -> Void

    var body: some View {
        SectionHeader("Schedule")
        GlowCard {
            ScheduleChartView(chart: chart)
            ForEach(Array(chart.rows.enumerated()), id: \.offset) { _, row in UsualRowView(row: row, go: go) }
        }
    }
}

private struct ScheduleChartView: View {
    let chart: ScheduleChart
    @State private var selected: Int?
    private let bedtime = Theme.Palette.score(.sleep).from
    private let wake = Theme.Palette.score(.activity).from

    var body: some View {
        Text(verbatim: selected.flatMap { chart.text(at: $0) } ?? "Last 30 nights")
            .font(.caption.monospacedDigit())
            .foregroundStyle(selected == nil ? Theme.Palette.textMuted : Theme.Palette.text)
        Chart {
            bands
            lines
            if let selected { RuleMark(x: .value("Selected", selected)).foregroundStyle(Theme.Palette.textMuted) }
        }
        .chartXScale(domain: 0 ... chart.lastIndex)
        .chartYScale(domain: chart.range)
        .chartXAxis { DetailAxes.days(chart.axisDay) }
        .chartYAxis { ChartParts.axis(count: 4, label: chart.label) }
        .chartLegend(.hidden)
        .chartXSelection(value: $selected)
        .frame(height: 180)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "Bedtime and wake time over the last 30 nights"))
        .accessibilityChartDescriptor(ScheduleDescriptor(chart: chart))
        HStack(spacing: Theme.Space.xs) {
            LegendChip(text: "Bedtime", color: bedtime)
            LegendChip(text: "Wake time", color: wake)
        }
        .accessibilityHidden(true)
    }

    @ChartContentBuilder
    private var bands: some ChartContent {
        ForEach(chart.bedtime?.band ?? []) { day in
            AreaMark(x: .value("Night", day.id), yStart: .value("Usual from", day.low), yEnd: .value("Usual to", day.high),
                     series: .value("Band", "bedtime \(day.run)"))
                .foregroundStyle(bedtime.opacity(0.14))
        }
        ForEach(chart.wake?.band ?? []) { day in
            AreaMark(x: .value("Night", day.id), yStart: .value("Usual from", day.low), yEnd: .value("Usual to", day.high),
                     series: .value("Band", "wake \(day.run)"))
                .foregroundStyle(wake.opacity(0.14))
        }
    }

    @ChartContentBuilder
    private var lines: some ChartContent {
        ForEach(chart.bedtime?.points ?? []) { day in
            LineMark(x: .value("Night", day.id), y: .value("Time", day.value), series: .value("Line", "bedtime \(day.run)"))
                .foregroundStyle(bedtime)
            PointMark(x: .value("Night", day.id), y: .value("Time", day.value)).foregroundStyle(bedtime).symbolSize(12)
        }
        ForEach(chart.wake?.points ?? []) { day in
            LineMark(x: .value("Night", day.id), y: .value("Time", day.value), series: .value("Line", "wake \(day.run)"))
                .foregroundStyle(wake)
            PointMark(x: .value("Night", day.id), y: .value("Time", day.value)).foregroundStyle(wake).symbolSize(12)
        }
    }
}

/// A series' name with a dot in its colour.
private struct LegendChip: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(verbatim: text).foregroundStyle(Theme.Palette.textMuted)
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, Theme.Space.xxs)
        .background(color.opacity(ThemeValues.Palette.chipOpacity), in: Capsule())
    }
}

// MARK: - VoiceOver's charts

private struct StageLaneDescriptor: AXChartDescriptorRepresentable {
    let lane: StageLane
    let sleep: SleepFace

    func makeChartDescriptor() -> AXChartDescriptor {
        let order = Array(StageLane.order.reversed())
        let time = AXNumericDataAxisDescriptor(title: "Time", range: 0 ... sleep.length, gridlinePositions: []) { [sleep] in sleep.clock($0) }
        let stage = AXNumericDataAxisDescriptor(title: "Stage", range: 0 ... Double(order.count - 1), gridlinePositions: []) { value in
            let index = Int(value.clamped.rounded())
            return order.indices.contains(index) ? order[index].rawValue : ""
        }
        let points = lane.spans.map { span in
            AXDataPoint(x: span.start, y: Double(order.firstIndex(of: span.stage) ?? 0), additionalValues: [],
                        label: span.stage.rawValue + " until " + sleep.clock(span.end))
        }
        return AXChartDescriptor(title: "Sleep stages over the night", summary: lane.summary, xAxis: time, yAxis: stage, additionalAxes: [],
                                 series: [AXDataSeriesDescriptor(name: "Stages", isContinuous: false, dataPoints: points)])
    }
}

private struct NightLineDescriptor: AXChartDescriptorRepresentable {
    let line: NightLine
    let sleep: SleepFace

    func makeChartDescriptor() -> AXChartDescriptor {
        let time = AXNumericDataAxisDescriptor(title: "Time", range: 0 ... sleep.length, gridlinePositions: []) { [sleep] in sleep.clock($0) }
        let values = AXNumericDataAxisDescriptor(title: line.label, range: line.range, gridlinePositions: []) { [line] in
            TodayText.value($0, kind: .number, unit: line.unit)
        }
        let series = AXDataSeriesDescriptor(name: line.label, isContinuous: true, dataPoints: line.points.map { AXDataPoint(x: $0.x, y: $0.value) })
        return AXChartDescriptor(title: line.label + " over the night", summary: line.summary, xAxis: time, yAxis: values, additionalAxes: [],
                                 series: [series])
    }
}

private struct ScheduleDescriptor: AXChartDescriptorRepresentable {
    let chart: ScheduleChart

    func makeChartDescriptor() -> AXChartDescriptor {
        let nights = AXNumericDataAxisDescriptor(title: "Night", range: 0 ... Double(chart.lastIndex), gridlinePositions: []) { [chart] in
            chart.axisDay(Int($0.clamped.rounded()))
        }
        let times = AXNumericDataAxisDescriptor(title: "Time", range: chart.range, gridlinePositions: []) { [chart] in chart.label($0) }
        func series(_ name: String, _ line: SparkLine?) -> AXDataSeriesDescriptor {
            AXDataSeriesDescriptor(name: name, isContinuous: true, dataPoints: (line?.points ?? []).map { AXDataPoint(x: Double($0.id), y: $0.value) })
        }
        return AXChartDescriptor(title: "Bedtime and wake time over the last 30 nights", summary: nil, xAxis: nights, yAxis: times,
                                 additionalAxes: [], series: [series("Bedtime", chart.bedtime), series("Wake time", chart.wake)])
    }
}
#endif
