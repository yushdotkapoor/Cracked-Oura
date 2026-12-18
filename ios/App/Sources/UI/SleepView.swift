// The Sleep tab: a night of the shared dashboard (its lock, its states), with the session switcher, the stage lane
// when the night has stages, heart rate and HRV over the night, the totals against their usual range and 30 nights of
// bedtime and wake. It holds no logic of its own: SleepFace (DashboardDetailScreens.swift) computes what is drawn.
// Compiled only with Apple's SDK; not built on Linux.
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
            VStack(alignment: .leading, spacing: 16) {
                ChevronHeader(title: sleep?.title ?? SleepFace.title(of: choice), unit: "night", previous: previous, next: next)
                DetailSection(face: face, dashboard: dashboard, perform: { dashboard.perform($0, paths: paths, connect: connect) }) {
                    if let sleep { NightContent(sleep: sleep, choose: { choice = $0 }, go: go) }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .redacted(reason: scenePhase == .active ? [] : .privacy)
        }
        .background(Color(uiColor: .systemGroupedBackground))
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
            }
            .accessibilityHint("Shows another sleep of this night")
        }
        if sleep.stages != nil || sleep.heartRate != nil || sleep.hrv != nil {
            Card {
                if let stages = sleep.stages { StageLaneChart(lane: stages, sleep: sleep) }
                if let line = sleep.heartRate { NightLineChart(line: line, sleep: sleep) }
                if let line = sleep.hrv { NightLineChart(line: line, sleep: sleep) }
            }
        }
        Card {
            CardTitle(sleep.isRingNight ? "This night (est.: estimated by the ring)" : "This night")
            if let score = sleep.score { UsualRowView(row: score, go: go) }
            ForEach(Array(sleep.totals.enumerated()), id: \.offset) { _, row in UsualRowView(row: row, go: go) }
        }
        if let schedule = sleep.schedule {
            Card {
                CardTitle("Bedtime and wake, last 30 nights")
                ScheduleChartView(chart: schedule)
                ForEach(Array(schedule.rows.enumerated()), id: \.offset) { _, row in UsualRowView(row: row, go: go) }
            }
        }
    }
}

/// The stages on their own axis, so that colour is never the only cue.
private struct StageLaneChart: View {
    let lane: StageLane
    let sleep: SleepFace

    var body: some View {
        CardTitle("Stages")
        Chart(lane.spans) { span in
            RectangleMark(xStart: .value("From", span.start), xEnd: .value("To", span.end), y: .value("Stage", span.stage.rawValue))
                .foregroundStyle(Self.color(span.stage))
        }
        .chartXScale(domain: 0 ... sleep.length)
        .chartYScale(domain: StageLane.order.map(\.rawValue))
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { value in
                AxisGridLine()
                AxisValueLabel { Text(verbatim: value.as(Double.self).map(sleep.clock) ?? "") }
            }
        }
        .frame(height: 120)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "Sleep stages over the night"))
    }

    private static func color(_ stage: StageBar.Stage) -> Color {
        switch stage {
        case .deep: return .blue
        case .rem: return .orange
        case .light: return .mint
        case .awake: return .yellow
        }
    }
}

/// Heart rate or HRV, one line a run between gaps; a finger reads a point.
private struct NightLineChart: View {
    let line: NightLine
    let sleep: SleepFace
    @State private var selected: Double?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            CardTitle(line.label)
            Spacer()
            if let selected, let text = line.text(at: selected, origin: sleep.origin) {
                Text(verbatim: text).font(.caption.monospacedDigit())
            }
        }
        Chart {
            ForEach(line.points) { point in
                LineMark(x: .value("Time", point.x), y: .value(line.label, point.value), series: .value("Run", "run \(point.run)"))
                    .foregroundStyle(Color.red)
                if point.isAlone {
                    PointMark(x: .value("Time", point.x), y: .value(line.label, point.value))
                        .foregroundStyle(Color.red)
                        .symbolSize(16)
                }
            }
            if let selected { RuleMark(x: .value("Selected", selected)).foregroundStyle(Color.secondary) }
        }
        .chartXScale(domain: 0 ... sleep.length)
        .chartYScale(domain: line.range)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { value in
                AxisGridLine()
                AxisValueLabel { Text(verbatim: value.as(Double.self).map(sleep.clock) ?? "") }
            }
        }
        .chartXSelection(value: $selected)
        .frame(height: 140)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: line.summary))
    }
}

/// Bedtime and wake on one axis that runs across midnight, each over its usual band: wake, the next morning, is drawn
/// above bedtime.
private struct ScheduleChartView: View {
    let chart: ScheduleChart
    @State private var selected: Int?

    var body: some View {
        if let selected, let text = chart.text(at: selected) { Text(verbatim: text).font(.caption.monospacedDigit()) }
        Chart {
            ForEach(chart.bedtime?.band ?? []) { day in
                AreaMark(x: .value("Night", day.id), yStart: .value("Usual from", day.low), yEnd: .value("Usual to", day.high),
                         series: .value("Band", "bedtime \(day.run)"))
                    .foregroundStyle(Color.indigo.opacity(0.15))
            }
            ForEach(chart.wake?.band ?? []) { day in
                AreaMark(x: .value("Night", day.id), yStart: .value("Usual from", day.low), yEnd: .value("Usual to", day.high),
                         series: .value("Band", "wake \(day.run)"))
                    .foregroundStyle(Color.orange.opacity(0.15))
            }
            ForEach(chart.bedtime?.points ?? []) { day in
                LineMark(x: .value("Night", day.id), y: .value("Time", day.value), series: .value("Line", "bedtime \(day.run)"))
                    .foregroundStyle(Color.indigo)
                PointMark(x: .value("Night", day.id), y: .value("Time", day.value)).foregroundStyle(Color.indigo).symbolSize(12)
            }
            ForEach(chart.wake?.points ?? []) { day in
                LineMark(x: .value("Night", day.id), y: .value("Time", day.value), series: .value("Line", "wake \(day.run)"))
                    .foregroundStyle(Color.orange)
                PointMark(x: .value("Night", day.id), y: .value("Time", day.value)).foregroundStyle(Color.orange).symbolSize(12)
            }
            if let selected { RuleMark(x: .value("Selected", selected)).foregroundStyle(Color.secondary) }
        }
        .chartXScale(domain: 0 ... chart.lastIndex)
        .chartYScale(domain: chart.range)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { value in
                AxisGridLine()
                AxisValueLabel { Text(verbatim: value.as(Double.self).map(chart.label) ?? "") }
            }
        }
        .chartXSelection(value: $selected)
        .frame(height: 180)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "Bedtime and wake time over the last 30 nights"))
        HStack(spacing: 16) {
            Label { Text(verbatim: "Bedtime") } icon: { Circle().fill(Color.indigo).frame(width: 10, height: 10) }
            Label { Text(verbatim: "Wake time") } icon: { Circle().fill(Color.orange).frame(width: 10, height: 10) }
        }
        .font(.caption)
    }
}
#endif
