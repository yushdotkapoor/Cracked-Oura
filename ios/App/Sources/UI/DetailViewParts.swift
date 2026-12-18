// What the Sleep, Trends and metric views share: a path's state card above its body, which shows only while the app
// is in front, the arrows over a night or a week, and a "vs usual" row. They hold no logic of their own
// (DashboardDetailScreens.swift computes what is drawn). Compiled only with Apple's SDK; not built on Linux.
//
// The server's strings are drawn as plain text (`Text(verbatim:)`, pinned by DetailViewSourceTests).

#if canImport(SwiftUI) && canImport(UIKit) && canImport(Charts)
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
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)
            arrow("chevron.right", "Next " + unit, next)
        }
    }

    private func arrow(_ symbol: String, _ name: String, _ action: (() -> Void)?) -> some View {
        Button { action?() } label: {
            Image(systemName: symbol).frame(width: 44, height: 44).contentShape(Rectangle())
        }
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

    private var content: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.label).font(.subheadline)
                if let phrase = row.phrase { Text(verbatim: phrase).font(.caption).foregroundStyle(row.good.signColor) }
                if let usual = row.usual { Text(verbatim: usual).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            Text(verbatim: row.display).font(.body.weight(.semibold))
            if let note = row.note { Text(verbatim: note).font(.caption).foregroundStyle(.secondary) }
            if row.link != nil { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary) }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

extension Optional where Wrapped == Bool {
    /// Green for a good sign, orange for a bad one; the words say the rest.
    var signColor: Color { self == true ? Color.green : self == false ? Color.orange : Color.secondary }
}
#endif
