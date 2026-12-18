// The Today tab's views: the sync strip, the lock and access states, and the server's sections as cards. They hold
// no logic of their own: TodayScreen says when to load and what each state shows, TodayDrawing.swift computes what
// is drawn. Compiled only with Apple's SDK; not built on Linux.
//
// The server's strings are drawn as plain text (`Text(verbatim:)`, pinned by TodayViewSourceTests). Nothing of the
// page shows unless the app is in front, so the app switcher's snapshot holds no health value.

#if canImport(SwiftUI) && canImport(UIKit) && canImport(Charts)
import Accessibility
import Charts
import RingCore
import SwiftUI
import UIKit

struct TodayView: View {
    let screen: TodayScreen
    /// To the Status or the Ring tab.
    let follow: (SyncStrip.Kind) -> Void
    /// To the Server screen.
    let connect: () -> Void
    /// To a metric, the night on Sleep or the week on Trends.
    let go: (DashboardLink) -> Void
    @StateObject private var redraw: Redraw
    @State private var tick = 0
    @Environment(\.scenePhase) private var scenePhase

    init(screen: TodayScreen, follow: @escaping (SyncStrip.Kind) -> Void, connect: @escaping () -> Void,
         go: @escaping (DashboardLink) -> Void) {
        self.screen = screen
        self.follow = follow
        self.connect = connect
        self.go = go
        _redraw = StateObject(wrappedValue: Redraw(screen.dashboard.onChange))
    }

    var body: some View {
        let face = screen.face
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    SyncStripView(strip: screen.strip, follow: follow) {
                        screen.syncNow()
                        tick += 1
                    }
                }
                .id(tick)   // a refresh or a tap reads the strip again
                if face.showsDays { DayHeader(title: screen.dayTitle, day: screen.dashboard.day, dashboard: screen.dashboard) }
                StateCard(face: face, dashboard: screen.dashboard, perform: perform)
                if let page = face.page {
                    PageView(page: page, go: go)
                        .privacySensitive()
                        .opacity(scenePhase == .active ? 1 : 0)   // a chart is not redacted
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .redacted(reason: scenePhase == .active ? [] : .privacy)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .refreshable {
            await screen.reload()
            tick += 1
        }
        .task {
            await screen.refreshStatus()
            tick += 1
        }
        .onAppear { screen.appeared() }
        .onDisappear { screen.disappeared() }
        .navigationTitle("Today")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if face.showsDays, screen.offersLatest {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Latest") { Task { await screen.dashboard.latestDay() } }
                }
            }
        }
    }

    private func perform(_ tap: TodayFace.Tap) {
        switch tap {
        case .unlock: Task { await screen.dashboard.unlock() }
        case .connect: connect()
        case .getAccess: screen.dashboard.getAccess()
        case .reload:
            Task {
                await screen.reload()
                tick += 1
            }
        }
    }
}

// MARK: - Above the page

private struct SyncStripView: View {
    let strip: SyncStrip
    let follow: (SyncStrip.Kind) -> Void
    let syncNow: () -> Void

    var body: some View {
        HStack {
            Button { follow(strip.kind) } label: {
                Label {
                    Text(verbatim: strip.text).foregroundStyle(.primary)
                } icon: {
                    switch strip.kind {
                    case .ok: Image(systemName: "checkmark.circle").foregroundStyle(.green)
                    case .attention: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    case .pair: Image(systemName: "circle.circle").foregroundStyle(.secondary)
                    }
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(strip.kind == .pair ? "Opens Ring" : "Opens Status")
            if strip.showsSyncNow { Button("Sync now", action: syncNow).font(.subheadline) }
        }
    }
}

private struct DayHeader: View {
    let title: String
    let day: SelectedDay
    let dashboard: DashboardModel

    var body: some View {
        HStack {
            arrow("chevron.left", "Previous day", enabled: day.previous != nil) { await dashboard.previousDay() }
            Text(verbatim: title)
                .font(.headline)
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)
            arrow("chevron.right", "Next day", enabled: day.next != nil) { await dashboard.nextDay() }
        }
    }

    private func arrow(_ symbol: String, _ name: String, enabled: Bool, move: @escaping @Sendable () async -> Void) -> some View {
        Button { Task { await move() } } label: {
            Image(systemName: symbol).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .disabled(!enabled)
        .accessibilityLabel(Text(verbatim: name))
    }
}

/// What a state says and offers; nothing while the page is simply up. Also over the Sleep and Trends tabs.
struct StateCard: View {
    let face: TodayFace
    let dashboard: DashboardModel
    let perform: (TodayFace.Tap) -> Void

    var body: some View {
        if face.text != nil || face.button != nil || face.isBusy || face.takesCode {
            Card {
                if face.isLocked {
                    Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(.secondary).accessibilityLabel(Text(verbatim: "Locked"))
                }
                if let text = face.text { Text(verbatim: text).fixedSize(horizontal: false, vertical: true) }
                if face.takesCode { CodeEntry(dashboard: dashboard) }
                if face.isBusy { ProgressView().frame(maxWidth: .infinity) }
                if let button = face.button {
                    Button { perform(button.tap) } label: { Text(verbatim: button.title) }.buttonStyle(.borderedProminent)
                }
            }
        }
    }
}

/// The one-time code's field. What was typed goes away with it once the code is sent.
private struct CodeEntry: View {
    let dashboard: DashboardModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var typed = ""

    var body: some View {
        Text(verbatim: "Type the code your server printed.")
        TextField("Code", text: $typed, prompt: Text(verbatim: "ABCD-EFGH"))
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
            .keyboardType(.asciiCapable)
            .font(.title3.monospaced())
            .textFieldStyle(.roundedBorder)
            .privacySensitive()
            .opacity(scenePhase == .active ? 1 : 0)   // typed text may not be redacted
            .onSubmit(send)
        HStack {
            Button("Continue", action: send).buttonStyle(.borderedProminent)
            Button("Cancel", role: .cancel) { dashboard.cancelAccess() }
        }
    }

    private func send() {
        let text = typed
        Task { await dashboard.submit(text) }
    }
}

// MARK: - The page

struct Card<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }
}

struct CardTitle: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(verbatim: title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
    }
}

private struct PageView: View {
    let page: TodayPage
    let go: (DashboardLink) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(Array(page.sections.enumerated()), id: \.offset) { _, section in
                switch section.drawn {
                case .verdict(let verdict)?: VerdictCard(verdict: verdict)
                case .night(let night)?:
                    Button { go(.night(page.day)) } label: { NightCard(night: night) }.buttonStyle(.plain).accessibilityHint("Opens Sleep")
                case .tiles(let tiles)?: TileGrid(tiles: tiles.items, day: page.day, go: go)
                case .alerts(let alerts)?: AlertsCard(alerts: alerts, day: page.day, go: go)
                case .week(let week)?:
                    if let link = week.link {
                        Button { go(link) } label: { WeekCard(week: week) }.buttonStyle(.plain).accessibilityHint("Opens Trends")
                    } else {
                        WeekCard(week: week)
                    }
                case .tags(let tags)?: TagsCard(tags: tags)
                case .workouts(let workouts)?: WorkoutsCard(workouts: workouts.items)
                case nil: if !section.fallback.isEmpty { Card { Text(verbatim: section.fallback) } }
                }
            }
            if let freshness = page.freshness { Text(verbatim: freshness.text).font(.footnote).foregroundStyle(.secondary) }
        }
    }
}

/// Columns as wide as the text size needs: one at the largest sizes.
private struct Columns<Content: View>: View {
    @ScaledMetric private var width: CGFloat
    private let content: Content

    init(minimum: CGFloat, @ViewBuilder content: () -> Content) {
        _width = ScaledMetric(wrappedValue: minimum)
        self.content = content()
    }

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: min(width, 240)), spacing: 12, alignment: .topLeading)], alignment: .leading, spacing: 12) {
            content
        }
    }
}

/// A label over its value.
private struct Figure: View {
    let label: String
    let display: String
    var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: label).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: display).font(.title3.weight(.semibold))
            if let note { Text(verbatim: note).font(.caption).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct VerdictCard: View {
    let verdict: Verdict

    var body: some View {
        Card {
            Text(verbatim: verdict.sentence).font(.title3)
            if !verdict.shownScores.isEmpty {
                Columns(minimum: 90) {
                    ForEach(Array(verdict.shownScores.enumerated()), id: \.offset) { _, score in
                        Figure(label: score.label, display: score.display, note: score.vsUsual.phrase)
                    }
                }
            }
            if let resilience = verdict.resilience { Text(verbatim: "Resilience: " + resilience.label).font(.subheadline) }
        }
    }
}

private struct NightCard: View {
    let night: Night

    var body: some View {
        Card {
            CardTitle("Last night")
            StageBarView(bar: StageBar(night.stages))
            Columns(minimum: 90) {
                ForEach(Array(night.items.enumerated()), id: \.offset) { _, item in Figure(label: item.label, display: item.display) }
            }
        }
    }
}

private struct StageBarView: View {
    let bar: StageBar
    @ScaledMetric private var height: CGFloat = 14
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if !bar.parts.isEmpty {
            GeometryReader { space in
                let room = max(0, space.size.width - 2 * CGFloat(bar.parts.count - 1))
                HStack(spacing: 2) {
                    ForEach(bar.parts, id: \.stage) { part in Rectangle().fill(color(part.stage)).frame(width: room * part.share) }
                }
            }
            .frame(height: height)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .accessibilityHidden(true)   // the legend holds it all
            Columns(minimum: 130) {
                ForEach(bar.parts, id: \.stage) { part in
                    HStack(spacing: 6) {
                        Circle().fill(color(part.stage)).frame(width: 10, height: 10)
                        Text(verbatim: part.stage.rawValue + " " + part.duration).font(.caption)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    /// Four neighbours that stay apart for colour-blind eyes, on the light and the dark card; each is named in the legend.
    private func color(_ stage: StageBar.Stage) -> Color {
        let dark = scheme == .dark
        switch stage {
        case .deep: return dark ? Color(hex: 0x338CED) : Color(hex: 0x257DE0)
        case .rem: return dark ? Color(hex: 0xE76624) : Color(hex: 0xF47230)
        case .light: return dark ? Color(hex: 0x00A888) : Color(hex: 0x00B894)
        case .awake: return dark ? Color(hex: 0xD28E05) : Color(hex: 0xF2A600)
        }
    }
}

private extension Color {
    init(hex: Int) {
        self.init(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

private struct TileGrid: View {
    let tiles: [Tiles.Tile]
    let day: DashboardDay
    let go: (DashboardLink) -> Void

    var body: some View {
        Columns(minimum: 150) {
            ForEach(Array(tiles.enumerated()), id: \.offset) { _, tile in
                if let link = tile.link(day) {
                    Button { go(link) } label: { TileView(tile: tile) }.buttonStyle(.plain)
                } else {
                    TileView(tile: tile)
                }
            }
        }
    }
}

private struct TileView: View {
    let tile: Tiles.Tile

    var body: some View {
        let line = SparkLine(tile.spark)
        let card = Card {
            Text(verbatim: tile.label).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: tile.display).font(.title3.weight(.semibold))
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: symbol).foregroundStyle(tile.good == true ? Color.green : tile.good == false ? Color.orange : Color.secondary)
                Text(verbatim: tile.phrase)
            }
            .font(.caption)
            if let usual = tile.usual { Text(verbatim: "Usual " + usual).font(.caption).foregroundStyle(.secondary) }
            if let note = tile.note { Text(verbatim: note).font(.caption).foregroundStyle(.secondary) }
            if let line { SparkChart(line: line) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: tile.spoken))
        if let line {
            card.accessibilityChartDescriptor(SparkDescriptor(tile: tile, line: line))
        } else {
            card
        }
    }

    private var symbol: String {
        guard tile.value != nil else { return "minus" }
        switch tile.vsUsual {
        case .wellAbove, .above: return "arrow.up"
        case .wellBelow, .below: return "arrow.down"
        case .within: return "equal"
        case .unknown: return "minus"
        }
    }
}

/// The last 30 days over the usual range. No axis: the tile holds the day's value and the range in words.
private struct SparkChart: View {
    let line: SparkLine
    @ScaledMetric private var height: CGFloat = 44

    var body: some View {
        Chart {
            ForEach(line.band) { day in
                AreaMark(x: .value("Day", day.id), yStart: .value("Usual from", day.low), yEnd: .value("Usual to", day.high),
                         series: .value("Band", "usual \(day.run)"))
                    .foregroundStyle(Color.gray.opacity(0.25))
            }
            ForEach(line.points) { day in
                LineMark(x: .value("Day", day.id), y: .value("Value", day.value), series: .value("Run", "value \(day.run)"))
                    .foregroundStyle(Color.blue)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                if day.isAlone || day.id == line.lastIndex {
                    PointMark(x: .value("Day", day.id), y: .value("Value", day.value))
                        .foregroundStyle(Color.blue)
                        .symbolSize(day.id == line.lastIndex ? 48 : 16)
                }
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .chartXScale(domain: 0 ... line.lastIndex)
        .chartYScale(domain: line.range)
        .frame(height: height)
    }
}

/// The sparkline for VoiceOver's audio graph.
private struct SparkDescriptor: AXChartDescriptorRepresentable {
    let tile: Tiles.Tile
    let line: SparkLine

    func makeChartDescriptor() -> AXChartDescriptor {
        let days = AXNumericDataAxisDescriptor(title: "Day", range: 0 ... Double(line.lastIndex), gridlinePositions: []) { [line] in line.day($0) }
        let values = AXNumericDataAxisDescriptor(title: tile.label, range: line.range, gridlinePositions: []) { [tile] in
            TodayText.value($0, kind: tile.valueKind, unit: tile.unit)
        }
        let series = AXDataSeriesDescriptor(name: tile.label, isContinuous: true,
                                            dataPoints: line.points.map { AXDataPoint(x: Double($0.id), y: $0.value) })
        return AXChartDescriptor(title: tile.label + ", last 30 days", summary: tile.sentence, xAxis: days, yAxis: values, additionalAxes: [],
                                 series: [series])
    }
}

private struct AlertsCard: View {
    let alerts: Alerts
    let day: DashboardDay
    let go: (DashboardLink) -> Void

    var body: some View {
        Card {
            if let event = alerts.event {
                Text(verbatim: event.title).font(.headline)
                Text(verbatim: TodayText.days(event.start, event.end)).font(.caption).foregroundStyle(.secondary)
                Text(verbatim: event.summary)
                if let note = event.note { Text(verbatim: note).font(.footnote).foregroundStyle(.secondary) }
            }
            if !alerts.items.isEmpty {
                CardTitle("Stood out")
                ForEach(Array(alerts.items.enumerated()), id: \.offset) { _, alert in
                    if let link = alert.link(day) {
                        Button { go(link) } label: { AlertRow(alert: alert) }.buttonStyle(.plain)
                    } else {
                        AlertRow(alert: alert)
                    }
                }
            }
        }
    }
}

private struct AlertRow: View {
    let alert: Alerts.Alert

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: alert.label + " " + alert.display)
                let more = ([alert.usual].compactMap { $0 } + alert.reasons).joined(separator: " · ")
                if !more.isEmpty { Text(verbatim: more).font(.caption).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } icon: {
            Image(systemName: alert.direction == "down" ? "arrow.down" : "arrow.up")
                .foregroundStyle(alert.good == true ? Color.green : alert.good == false ? Color.orange : Color.secondary)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct WeekCard: View {
    let week: Week

    var body: some View {
        Card {
            CardTitle("This week")
            Text(verbatim: week.headline).font(.headline)
            ForEach(Array(week.sentences.enumerated()), id: \.offset) { _, sentence in Text(verbatim: sentence).font(.subheadline) }
        }
    }
}

private struct TagsCard: View {
    let tags: Tags

    var body: some View {
        Card {
            CardTitle("Tags")
            rows("Last evening", tags.nightTags)
            rows("This day", tags.tags)
        }
    }

    @ViewBuilder
    private func rows(_ title: String, _ tags: [Tags.Tag]) -> some View {
        if !tags.isEmpty {
            Text(verbatim: title).font(.caption).foregroundStyle(.secondary)
            ForEach(Array(tags.enumerated()), id: \.offset) { _, tag in Text(verbatim: tag.label + " · " + tag.time) }
        }
    }
}

private struct WorkoutsCard: View {
    let workouts: [Workouts.Workout]

    var body: some View {
        Card {
            CardTitle("Workouts")
            ForEach(Array(workouts.enumerated()), id: \.offset) { _, workout in
                Figure(label: workout.time, display: workout.label, note: workout.display)
            }
        }
    }
}
#endif
