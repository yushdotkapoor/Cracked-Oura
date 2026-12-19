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
            VStack(alignment: .leading, spacing: Theme.Space.gap) {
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
            .padding(Theme.Space.page)
            .frame(maxWidth: .infinity, alignment: .leading)
            .redacted(reason: scenePhase == .active ? [] : .privacy)
        }
        .background(Theme.Palette.background.ignoresSafeArea())
        // Dark only for now: system colours on this page (the state card, secondary text) follow the theme, here only.
        .environment(\.colorScheme, .dark)
        .toolbarBackground(Theme.Palette.bg2, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .refreshable { await dashboard.show(paths) }
        .task(id: DetailVisit(paths: paths, visit: dashboard.visits)) { await dashboard.show(paths) }
        .navigationTitle("Trends")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The week: a hero card with the headline and the sentences (a linked one opens its metric), the events as tinted
/// banners and the unusual days as rows with a chip.
private struct WeekContent: View {
    let week: WeekFace
    let go: (DashboardLink) -> Void

    var body: some View {
        GlowCard(tone: Theme.Palette.accent, hero: true) {
            Text(verbatim: week.headline)
                .font(Theme.Typeface.title)
                .foregroundStyle(Theme.Palette.text)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(week.lines.enumerated()), id: \.offset) { _, line in
                if let link = line.link {
                    Button { go(link) } label: { LinkRow { InsightLine(text: line.text) } }.buttonStyle(.plain)
                } else {
                    InsightLine(text: line.text)
                }
            }
        }
        if !week.events.isEmpty {
            SectionHeader("Events").padding(.top, Theme.Space.xs)
            ForEach(Array(week.events.enumerated()), id: \.offset) { _, event in EventBanner(event: event) }
        }
        if !week.unusual.isEmpty {
            SectionHeader("Unusual days").padding(.top, Theme.Space.xs)
            GlowCard {
                ForEach(Array(week.unusual.enumerated()), id: \.offset) { index, row in
                    if index > 0 { Divider().overlay(Theme.Palette.hairline) }
                    if let link = row.link {
                        Button { go(link) } label: { LinkRow { UnusualRow(row: row) } }.buttonStyle(.plain)
                    } else {
                        UnusualRow(row: row)
                    }
                }
            }
        }
    }
}

/// A tappable row: its content, then a faint chevron.
private struct LinkRow<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Space.xs) {
            content.frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Theme.Palette.textFaint)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }
}

/// An event of the week on a surface tinted in the accent colour.
private struct EventBanner: View {
    let event: WeekFace.Event

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Image(systemName: "calendar").foregroundStyle(Theme.Palette.accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Space.xxs) {
                Text(verbatim: event.title).font(.headline).foregroundStyle(Theme.Palette.text)
                Text(verbatim: event.days).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textMuted)
                Text(verbatim: event.summary).font(.subheadline).foregroundStyle(Theme.Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                if let note = event.note {
                    Text(verbatim: note).font(.footnote).foregroundStyle(Theme.Palette.textMuted).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(Theme.Space.card)
        .background(Theme.Palette.accent.opacity(ThemeValues.Palette.chipOpacity), in: shape)   // the tint, over
        .background(Theme.Palette.surface, in: shape)                                              // the opaque card
        .overlay(shape.strokeBorder(Theme.Palette.accent.opacity(0.3), lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

/// The day over what stood out, with the usual and the reasons under it; a chip with its direction.
private struct UnusualRow: View {
    let row: WeekFace.Unusual

    var body: some View {
        let vs: VsUsual = row.isUp ? .above : .below
        HStack(alignment: .center, spacing: Theme.Space.s) {
            VStack(alignment: .leading, spacing: 2) {
                // The day is a whole date ("Sun, Aug 9, 2026"): above the label, not beside it, so the label keeps its width.
                Text(verbatim: row.day).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textMuted)
                Text(verbatim: row.title).font(Theme.Typeface.label).foregroundStyle(Theme.Palette.text)
                if !row.detail.isEmpty {
                    Text(verbatim: row.detail).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            DeltaChip(text: row.isUp ? "Above usual" : "Below usual", vs: vs, tone: ThemeValues.Tone(good: row.good))
        }
        .padding(.vertical, Theme.Space.xxs)
        .accessibilityElement(children: .combine)
    }
}

/// Every metric with data: a header per category, its rows in one card on the page.
private struct MetricList: View {
    let list: MetricsFace
    let go: (DashboardLink) -> Void

    var body: some View {
        ForEach(Array(list.groups.enumerated()), id: \.offset) { _, group in
            SectionHeader(group.label).padding(.top, Theme.Space.xs)
            GlowCard {
                ForEach(Array(group.rows.enumerated()), id: \.offset) { index, row in
                    if index > 0 { Divider().overlay(Theme.Palette.hairline) }
                    if let link = row.link {
                        Button { go(link) } label: { LinkRow { MetricRow(row: row) } }.buttonStyle(.plain)
                    } else {
                        MetricRow(row: row)
                    }
                }
            }
        }
    }
}

/// Dot · label (and the day, when older than the list's) · value · how it stands against the usual.
private struct MetricRow: View {
    let row: MetricsFace.Row

    var body: some View {
        let tone = ThemeValues.Tone(good: row.good)
        HStack(alignment: .center, spacing: Theme.Space.xs) {
            Circle().fill(Theme.Palette.tone(tone)).frame(width: 8, height: 8).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.label).font(Theme.Typeface.label).foregroundStyle(Theme.Palette.text)
                if let day = row.day { Text(verbatim: day).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textFaint) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: Theme.Space.xxs) {
                Text(verbatim: row.display).font(.body.weight(.semibold)).monospacedDigit().foregroundStyle(Theme.Palette.text)
                // The phrase is the app's own words for vs_usual; the face keeps no direction, so the chip has no arrow.
                DeltaChip(text: row.phrase, vs: .unknown, tone: tone)
            }
        }
        .padding(.vertical, Theme.Space.xxs)
        .accessibilityElement(children: .combine)
    }
}
#endif
