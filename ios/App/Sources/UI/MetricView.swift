// The metric screen, pushed over Today, Sleep or Trends: the server's sentence, 30, 90 or 365 days over the usual
// band (a finger reads a day), best, worst and average, and a score's contributors, on the shared dashboard's lock and
// states. It holds no logic of its own: MetricFace (DashboardDetailScreens.swift) computes what is drawn. Compiled only
// with Apple's SDK; not built on Linux.
//
// Nothing of the metric shows unless the app is in front, so the app switcher's snapshot holds no health value.

#if canImport(SwiftUI) && canImport(UIKit) && canImport(Charts)
import Charts
import SwiftUI
import UIKit

struct MetricView: View {
    let route: MetricRoute
    let dashboard: DashboardModel
    let connect: () -> Void
    @State private var days = MetricDays.thirty
    @StateObject private var redraw: Redraw
    @Environment(\.scenePhase) private var scenePhase

    init(route: MetricRoute, dashboard: DashboardModel, connect: @escaping () -> Void) {
        self.route = route
        self.dashboard = dashboard
        self.connect = connect
        _redraw = StateObject(wrappedValue: Redraw(dashboard.onChange))
    }

    var body: some View {
        let path = MetricFace.path(route, days: days)
        let paths = [path]
        let face = dashboard.face(path)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Picker("Days", selection: $days) {
                    ForEach(MetricDays.allCases, id: \.self) { choice in Text(verbatim: choice.title).tag(choice) }
                }
                .pickerStyle(.segmented)
                DetailSection(face: face, dashboard: dashboard, perform: { dashboard.perform($0, paths: paths, connect: connect) }) {
                    if let metric = face.metric.map({ MetricFace($0) }) { MetricContent(metric: metric) }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .redacted(reason: scenePhase == .active ? [] : .privacy)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .refreshable { await dashboard.show(paths) }
        .task(id: DetailVisit(paths: paths, visit: dashboard.visits)) { await dashboard.show(paths) }
        .navigationTitle(Text(verbatim: face.metric?.label ?? "Metric"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct MetricContent: View {
    let metric: MetricFace

    var body: some View {
        Card {
            Text(verbatim: metric.display).font(.largeTitle.weight(.semibold))
            Text(verbatim: metric.sentence)
            if let usual = metric.usual { Text(verbatim: usual).font(.caption).foregroundStyle(.secondary) }
        }
        if let line = metric.line { Card { MetricChart(metric: metric, line: line) } }
        Card {
            ForEach(Array(metric.stats.enumerated()), id: \.offset) { _, stat in
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: stat.title).font(.subheadline)
                    Text(verbatim: stat.detail).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text(verbatim: stat.display).font(.body.weight(.semibold))
                }
                .accessibilityElement(children: .combine)
            }
        }
        if !metric.contributors.isEmpty {
            Card {
                CardTitle("Contributors")
                ForEach(Array(metric.contributors.enumerated()), id: \.offset) { _, contributor in
                    HStack {
                        Text(verbatim: contributor.label).font(.subheadline)
                        Spacer(minLength: 8)
                        Text(verbatim: contributor.display).font(.body.weight(.semibold))
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

/// The days over the usual band; a finger reads a day.
private struct MetricChart: View {
    let metric: MetricFace
    let line: SparkLine
    @State private var selected: Int?

    var body: some View {
        Text(verbatim: selected.flatMap { metric.text(at: $0) } ?? "Touch the chart to read a day.")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        Chart {
            ForEach(line.band) { day in
                AreaMark(x: .value("Day", day.id), yStart: .value("Usual from", day.low), yEnd: .value("Usual to", day.high),
                         series: .value("Band", "usual \(day.run)"))
                    .foregroundStyle(Color.gray.opacity(0.25))
            }
            ForEach(line.points) { day in
                LineMark(x: .value("Day", day.id), y: .value("Value", day.value), series: .value("Run", "value \(day.run)"))
                    .foregroundStyle(Color.blue)
                if day.isAlone {
                    PointMark(x: .value("Day", day.id), y: .value("Value", day.value)).foregroundStyle(Color.blue).symbolSize(16)
                }
            }
            if let selected { RuleMark(x: .value("Selected", selected)).foregroundStyle(Color.secondary) }
        }
        .chartXScale(domain: 0 ... line.lastIndex)
        .chartYScale(domain: line.range)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { value in
                AxisGridLine()
                AxisValueLabel { Text(verbatim: value.as(Double.self).map(metric.label) ?? "") }
            }
        }
        .chartXSelection(value: $selected)
        .frame(height: 200)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: metric.title + ", " + metric.sentence))
    }
}
#endif
