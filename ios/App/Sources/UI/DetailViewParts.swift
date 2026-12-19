// What the Sleep, Trends and metric views share: a path's state card above its body, which shows only while the app
// is in front, the arrows over a night or a week, a "vs usual" row, the dark page, a card that opens its metric, a day
// axis and the signals' colours. They hold no logic of their own
// (DashboardDetailScreens.swift computes what is drawn). Compiled only with Apple's SDK; not built on Linux.
//
// The server's strings are drawn as plain text (`Text(verbatim:)`, pinned by DetailViewSourceTests).

#if canImport(SwiftUI) && canImport(UIKit) && canImport(Charts)
import Charts
import SwiftUI
import UIKit

/// A path's card (lock, access, error) and its body. The body is hidden unless the app is in front, so the app
/// switcher's snapshot holds no health value.
struct DetailSection<Content: View>: View {
    let face: DetailFace
    let dashboard: DashboardModel
    let perform: (TodayFace.Tap) -> Void
    let content: Content
    @Environment(\.scenePhase) private var scenePhase

    init(face: DetailFace, dashboard: DashboardModel, perform: @escaping (TodayFace.Tap) -> Void, @ViewBuilder content: () -> Content) {
        self.face = face
        self.dashboard = dashboard
        self.perform = perform
        self.content = content()
    }

    var body: some View {
        if let card = face.card { StateCard(face: card, dashboard: dashboard, perform: perform) }
        if let loadedAt = face.loadedAt { Text(verbatim: loadedAt).font(.footnote).foregroundStyle(.secondary) }
        if face.body != nil {
            VStack(alignment: .leading, spacing: 16) { content }
                .privacySensitive()
                .opacity(scenePhase == .active ? 1 : 0)   // a chart is not redacted
        }
    }
}

/// A title between the previous and the next night or week; an arrow without one is disabled.
struct ChevronHeader: View {
    let title: String
    let unit: String
    let previous: (() -> Void)?
    let next: (() -> Void)?

    var body: some View {
        HStack {
            arrow("chevron.left", "Previous " + unit, previous)
            Text(verbatim: title)
                .font(.headline)
                .foregroundStyle(Theme.Palette.text)
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)
            arrow("chevron.right", "Next " + unit, next)
        }
    }

    private func arrow(_ symbol: String, _ name: String, _ action: (() -> Void)?) -> some View {
        Button { action?() } label: {
            Image(systemName: symbol).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .tint(Theme.Palette.accent)
        .disabled(action == nil)
        .accessibilityLabel(Text(verbatim: name))
    }
}

/// A value against the usual range; a tap opens its metric.
struct UsualRowView: View {
    let row: UsualRow
    let go: (DashboardLink) -> Void

    var body: some View {
        if let link = row.link {
            Button { go(link) } label: { content }.buttonStyle(.plain)
        } else {
            content
        }
    }

    /// The note ("est.") is VoiceOver's only: a ring night says it once, under its hero.
    private var content: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.label).font(Theme.Typeface.label).foregroundStyle(Theme.Palette.text)
                Text(verbatim: [row.phrase, row.usual].compactMap { $0 }.joined(separator: " · "))
                    .font(Theme.Typeface.caption)
                    .foregroundStyle(Theme.Palette.textFaint)
            }
            Spacer(minLength: Theme.Space.xs)
            Text(verbatim: row.display).font(.subheadline.weight(.semibold)).monospacedDigit().foregroundStyle(Theme.Palette.text)
            if row.link != nil { Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.Palette.textFaint) }
        }
        .padding(.vertical, Theme.Space.xxs)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: row.spoken))
    }
}

/// A card that opens its metric when it has one.
struct LinkedCard<Content: View>: View {
    let link: DashboardLink?
    let go: (DashboardLink) -> Void
    @ViewBuilder let content: Content

    var body: some View {
        if let link {
            Button { go(link) } label: { content }
                .buttonStyle(.plain)
                .accessibilityHint("Opens its trend")
        } else {
            content
        }
    }
}

extension View {
    /// A detail screen's page: the theme's dark background under a dark navigation bar (the app's root sets dark).
    @MainActor
    func detailPage() -> some View {
        background(Theme.Palette.background.ignoresSafeArea())
            .toolbarBackground(Theme.Palette.bg2, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
    }
}

/// An x axis of day indexes, each written short by `label` ("Nov 1").
@MainActor
enum DetailAxes {
    @AxisContentBuilder
    static func days(count: Int = 4, _ label: @escaping (Int) -> String) -> some AxisContent {
        AxisMarks(values: .automatic(desiredCount: count)) { value in
            AxisGridLine().foregroundStyle(Theme.Palette.grid)
            AxisValueLabel {
                // An Int-plotted tick may come back as a Double: either way it is a day.
                Text(verbatim: (value.as(Int.self) ?? value.as(Double.self).map { Int($0.clamped.rounded()) }).map(label) ?? "")
                    .font(.caption2)
                    .foregroundStyle(Theme.Palette.textFaint)
            }
        }
    }
}

extension MetricFace.Signal {
    /// The theme's colour for the signal: a score family's first colour, or the signal's own.
    var color: Color {
        switch self {
        case .family(let score): return Theme.Palette.score(score).from
        case .hrv: return Theme.Palette.hrv
        case .heartRate: return Theme.Palette.hr
        case .temperature: return Theme.Palette.temp
        case .breath: return Theme.Palette.breath
        case .steps: return Theme.Palette.steps
        }
    }
}

extension Optional where Wrapped == Bool {
    /// Green for a good sign, orange for a bad one; the words say the rest.
    var signColor: Color { self == true ? Color.green : self == false ? Color.orange : Color.secondary }
}
#endif
