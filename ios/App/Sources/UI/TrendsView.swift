// The Trends tab: this week (its headline, sentences, events and unusual days) and every metric with data by
// category, on the shared dashboard's lock and states. A row opens its metric. It holds no logic of its own: WeekFace
// and MetricsFace (DashboardDetailScreens.swift) compute what is drawn. Compiled only with Apple's SDK; not built on
// Linux.
//
// Nothing of the week or the list shows unless the app is in front, so the app switcher's snapshot holds no health value.

#if canImport(SwiftUI) && canImport(UIKit) && canImport(Charts)
import SwiftUI
import UIKit

struct TrendsView: View {
    let dashboard: DashboardModel
    @Binding var weekEnd: DashboardDay
    let go: (DashboardLink) -> Void
    let connect: () -> Void
    @StateObject private var redraw: Redraw
    @Environment(\.scenePhase) private var scenePhase

    init(dashboard: DashboardModel, weekEnd: Binding<DashboardDay>, go: @escaping (DashboardLink) -> Void, connect: @escaping () -> Void) {
        self.dashboard = dashboard
        _weekEnd = weekEnd
        self.go = go
        self.connect = connect
        _redraw = StateObject(wrappedValue: Redraw(dashboard.onChange))
    }

    var body: some View {
        let weekPath = DashboardPath.week(end: weekEnd)
        let paths = [weekPath, DashboardPath.metrics]
        let weekFace = dashboard.face(weekPath), listFace = dashboard.face(.metrics)
        let week = weekFace.week.map { WeekFace($0) }
        let perform: (TodayFace.Tap) -> Void = { dashboard.perform($0, paths: paths, connect: connect) }
        // Typed one at a time: one long expression in a view body is slow for the type checker.
        let previous: (() -> Void)? = week?.previous.map { day in { weekEnd = day } }
        let next: (() -> Void)? = week?.next.map { day in { weekEnd = day } }
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ChevronHeader(title: week?.title ?? WeekFace.title(of: weekEnd), unit: "week", previous: previous, next: next)
                DetailSection(face: weekFace, dashboard: dashboard, perform: perform) {
                    if let week { WeekContent(week: week, go: go) }
                }
                if !weekFace.isAccess {
                    DetailSection(face: listFace, dashboard: dashboard, perform: perform) {
                        if let list = listFace.metrics.map({ MetricsFace($0) }) { MetricList(list: list, go: go) }
                    }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .redacted(reason: scenePhase == .active ? [] : .privacy)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .refreshable { await dashboard.show(paths) }
        .task(id: DetailVisit(paths: paths, visit: dashboard.visits)) { await dashboard.show(paths) }
        .navigationTitle("Trends")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct WeekContent: View {
    let week: WeekFace
    let go: (DashboardLink) -> Void

    var body: some View {
        Card {
            Text(verbatim: week.headline).font(.title3)
            ForEach(Array(week.lines.enumerated()), id: \.offset) { _, line in
                if let link = line.link {
                    Button { go(link) } label: {
                        HStack(alignment: .firstTextBaseline) {
                            Text(verbatim: line.text).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(verbatim: line.text).font(.subheadline)
                }
            }
        }
        ForEach(Array(week.events.enumerated()), id: \.offset) { _, event in
            Card {
                Text(verbatim: event.title).font(.headline)
                Text(verbatim: event.days).font(.caption).foregroundStyle(.secondary)
                Text(verbatim: event.summary)
                if let note = event.note { Text(verbatim: note).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        if !week.unusual.isEmpty {
            Card {
                CardTitle("Unusual days")
                ForEach(Array(week.unusual.enumerated()), id: \.offset) { _, row in
                    if let link = row.link {
                        Button { go(link) } label: { UnusualRow(row: row) }.buttonStyle(.plain)
                    } else {
                        UnusualRow(row: row)
                    }
                }
            }
        }
    }
}

private struct UnusualRow: View {
    let row: WeekFace.Unusual

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.title)
                Text(verbatim: row.day).font(.caption).foregroundStyle(.secondary)
                if !row.detail.isEmpty { Text(verbatim: row.detail).font(.caption).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } icon: {
            Image(systemName: row.isUp ? "arrow.up" : "arrow.down").foregroundStyle(row.good.signColor)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct MetricList: View {
    let list: MetricsFace
    let go: (DashboardLink) -> Void

    var body: some View {
        ForEach(Array(list.groups.enumerated()), id: \.offset) { _, group in
            Card {
                CardTitle(group.label)
                ForEach(Array(group.rows.enumerated()), id: \.offset) { _, row in
                    if let link = row.link {
                        Button { go(link) } label: { MetricRow(row: row) }.buttonStyle(.plain)
                    } else {
                        MetricRow(row: row)
                    }
                }
            }
        }
    }
}

private struct MetricRow: View {
    let row: MetricsFace.Row

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.label).font(.subheadline)
                Text(verbatim: row.phrase).font(.caption).foregroundStyle(row.good.signColor)
                if let day = row.day { Text(verbatim: day).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            Text(verbatim: row.display).font(.body.weight(.semibold))
            if row.link != nil { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary) }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
#endif
