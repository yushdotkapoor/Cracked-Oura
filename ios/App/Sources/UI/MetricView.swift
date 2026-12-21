// The metric screen, pushed over Today, Sleep or Trends: a hero (a score's ring, or the value) with the server's
// sentence, the 30, 90 or 365 days under it, the days in the signal's colour over the usual band (a finger reads a day),
// a score's contributors weakest first, and best, average and worst, on the shared dashboard's lock and states. It holds
// no logic of its own: MetricFace (DashboardDetailScreens.swift) computes what is drawn. A heart rate page has the
// ring's live heart rate on top (LIVE-4, LiveCardFace), never while the dashboard is locked (LIVE-5). Compiled only with
// Apple's SDK; not built on Linux.
//
// Nothing of the metric shows unless the app is in front, so the app switcher's snapshot holds no health value.

#if canImport(SwiftUI) && canImport(UIKit) && canImport(Charts)
import Charts
import SwiftUI
import UIKit

struct MetricView: View {
    let route: MetricRoute
    let dashboard: DashboardModel
    let live: LiveModel
    let connect: () -> Void
    @State private var days = MetricDays.thirty
    @StateObject private var redraw: Redraw
    @Environment(\.scenePhase) private var scenePhase

    init(route: MetricRoute, dashboard: DashboardModel, live: LiveModel, connect: @escaping () -> Void) {
        self.route = route
        self.dashboard = dashboard
        self.live = live
        self.connect = connect
        _redraw = StateObject(wrappedValue: Redraw(dashboard.onChange))
    }

    var body: some View {
        let path = MetricFace.path(route, days: days)
        let paths = [path]
        let face = dashboard.face(path)
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.gap) {
                // LIVE-4: the ring's live heart rate above the day's (LiveViews.swift); LIVE-5: not while locked.
                if LiveCardFace.offered(route), LiveCardFace.unlocked(dashboard.state) { LiveHeartRateCard(model: live) }
                DetailSection(face: face, dashboard: dashboard, perform: { dashboard.perform($0, paths: paths, connect: connect) }) {
                    if let metric = face.metric.map({ MetricFace($0) }) { MetricContent(metric: metric, days: $days) }
                }
                // While another span loads or fails, the picker stays to go back; never while locked.
                if face.body == nil && !face.isAccess { DaysPicker(days: $days) }
            }
            .padding(Theme.Space.page)
            .frame(maxWidth: .infinity, alignment: .leading)
            .redacted(reason: scenePhase == .active ? [] : .privacy)
        }
        .detailPage()
        .refreshable { await dashboard.show(paths) }
        .task(id: DetailVisit(paths: paths, visit: dashboard.visits)) { await dashboard.show(paths) }
        .navigationTitle(Text(verbatim: face.metric?.label ?? "Metric"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct DaysPicker: View {
    @Binding var days: MetricDays

    var body: some View {
        Picker("Days", selection: $days) {
            ForEach(MetricDays.allCases, id: \.self) { choice in Text(verbatim: choice.title).tag(choice) }
        }
        .pickerStyle(.segmented)
    }
}

private struct MetricContent: View {
    let metric: MetricFace
    @Binding var days: MetricDays

    var body: some View {
        MetricHero(metric: metric)
        DaysPicker(days: $days)
        if let line = metric.line { MetricChart(metric: metric, line: line) }
        if let score = metric.score, !metric.contributors.isEmpty {
            SectionHeader("Contributors")
            GlowCard {
                ForEach(Array(metric.contributors.enumerated()), id: \.offset) { _, contributor in
                    ContributorRow(label: contributor.label, value: contributor.value, display: contributor.display, score: score)
                }
            }
        }
        StatCards(stats: metric.stats)
    }
}

/// A score's ring, or the value large; the change as a chip, the server's sentence and the usual range.
private struct MetricHero: View {
    let metric: MetricFace

    var body: some View {
        GlowCard(tone: metric.signal.color, hero: true) {
            VStack(spacing: Theme.Space.s) {
                if let score = metric.score {
                    ScoreRing(value: metric.value, display: metric.display, score: score, label: metric.title, own: metric.own)
                } else {
                    Text(verbatim: metric.display)
                        .font(Theme.Typeface.valueLarge)
                        .foregroundStyle(Theme.Palette.text)
                        .minimumScaleFactor(0.6)
                        .lineLimit(1)
                }
                if let phrase = metric.phrase { DeltaChip(text: phrase, vs: metric.vs, tone: ThemeValues.Tone(good: metric.good)) }
                InsightLine(text: metric.sentence)
                if let usual = metric.usual { Text(verbatim: usual).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textFaint) }
                if let about = metric.about { Text(verbatim: about).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textFaint) }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
        }
    }
}

/// The days in the signal's colour over the usual band, dates under them; a finger reads a day in the header.
private struct MetricChart: View {
    let metric: MetricFace
    let line: SparkLine
    @State private var selected: Int?

    var body: some View {
        let color = metric.signal.color
        GlowCard {
            Text(verbatim: selected.flatMap { metric.text(at: $0) } ?? metric.days.title)
                .font(.caption.monospacedDigit())
                .foregroundStyle(selected == nil ? Theme.Palette.textMuted : Theme.Palette.text)
            Chart {
                ChartParts.band(line, color: color)
                ChartParts.line(line, color: color)
                ChartParts.last(line, color: color)
                rule
            }
            .chartXScale(domain: 0 ... line.lastIndex)
            .chartYScale(domain: line.range)
            .chartXAxis { DetailAxes.days(metric.axisDay) }
            .chartYAxis { ChartParts.axis(count: 4, label: metric.label) }
            .chartLegend(.hidden)
            .chartXSelection(value: $selected)
            .frame(height: 200)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: metric.title + ", " + metric.sentence))
            .accessibilityHint("Touch the chart to read a day.")
        }
    }

    /// Where a finger is, on the days' own (whole-number) axis.
    @ChartContentBuilder
    private var rule: some ChartContent {
        if let selected { RuleMark(x: .value("Selected", selected)).foregroundStyle(Theme.Palette.textMuted) }
    }
}

/// Best, average and worst as three small cards in a row; one column at the largest text sizes.
private struct StatCards: View {
    let stats: [MetricFace.StatRow]
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: Theme.Space.s))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Theme.Space.s))
        layout {
            ForEach(Array(stats.enumerated()), id: \.offset) { _, stat in
                GlowCard {
                    Text(verbatim: stat.title).font(Theme.Typeface.label).foregroundStyle(Theme.Palette.textMuted)
                    Text(verbatim: stat.display)
                        .font(Theme.Typeface.value)
                        .foregroundStyle(Theme.Palette.text)
                        .minimumScaleFactor(0.6)
                        .lineLimit(1)
                    Text(verbatim: stat.detail).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textFaint)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}
#endif
