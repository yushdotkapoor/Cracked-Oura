// The Today tab's views: the sync pill, the lock and access states, and the server's sections as cards. They hold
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
    /// To the Ring tab.
    let follow: (SyncStrip.Kind) -> Void
    /// To the Server screen.
    let connect: () -> Void
    /// To a metric, the night on Sleep or the week on Trends.
    let go: (DashboardLink) -> Void
    /// LIVE-5: the ring's live heart rate, a line above the page while a rate flows.
    let live: LiveModel
    @StateObject private var redraw: Redraw
    @State private var tick = 0
    @Environment(\.scenePhase) private var scenePhase

    init(screen: TodayScreen, follow: @escaping (SyncStrip.Kind) -> Void, connect: @escaping () -> Void,
         go: @escaping (DashboardLink) -> Void, live: LiveModel) {
        self.screen = screen
        self.live = live
        self.follow = follow
        self.connect = connect
        self.go = go
        _redraw = StateObject(wrappedValue: Redraw(screen.dashboard.onChange))
    }

    var body: some View {
        let face = screen.face
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.gap) {
                if face.showsDays {
                    DayHeader(title: screen.dayTitle, day: screen.dashboard.day, dashboard: screen.dashboard, offersLatest: screen.offersLatest)
                }
                if let loadedAt = face.loadedAt, face.page != nil {
                    StaleBanner(loadedAt: loadedAt, spoken: face.text) { perform(.reload) }
                } else if face.isBusy && face.showsDays {
                    TodaySkeleton()
                } else {
                    StateCard(face: face, dashboard: screen.dashboard, perform: perform)
                }
                TodayLiveLine(live: live, state: screen.dashboard.state)
                if let page = face.page {
                    PageView(page: page, go: go)
                        .privacySensitive()
                        .opacity(scenePhase == .active ? 1 : 0)   // a chart is not redacted
                        .opacity(face.loadedAt == nil ? 1 : 0.6)   // an old page, under its banner
                }
            }
            .padding(Theme.Space.page)
            .frame(maxWidth: .infinity, alignment: .leading)
            .redacted(reason: scenePhase == .active ? [] : .privacy)
        }
        .background(Theme.Palette.background.ignoresSafeArea())
        .toolbarBackground(Theme.Palette.bg2, for: .navigationBar)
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
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // Once a second the board is read; state.json once a second only while a sync runs, else every 30 s (stripNow).
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    SyncPill(strip: screen.stripNow(), follow: follow) {
                        screen.syncNow()
                        tick += 1
                    }
                }
                .id(tick)   // a refresh or a tap reads the strip again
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

/// The ring's sync as a dot and its time; VoiceOver reads the whole line. A tap follows the strip's kind (to the Ring tab).
private struct SyncPill: View {
    let strip: SyncStrip
    let follow: (SyncStrip.Kind) -> Void
    let syncNow: () -> Void

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            if strip.showsSyncNow { Button("Sync now", action: syncNow).font(.caption.weight(.semibold)).tint(Theme.Palette.accent) }
            Button { follow(strip.kind) } label: {
                VStack(spacing: 2) {
                    StatusPill(text: strip.pill, tone: strip.tone)
                    if let syncing = strip.syncing { SyncBar(progress: syncing) }
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: strip.text))
            .accessibilityHint("Opens Ring")
        }
    }
}

/// A running sync under the pill: a thin bar with the share read, else one that sweeps (no share known). The pill's label
/// says it to VoiceOver.
private struct SyncBar: View {
    let progress: SyncProgress

    var body: some View {
        Group {
            if progress.phase == .reading, let fraction = progress.readFraction {
                ProgressView(value: fraction)
            } else {
                // Indeterminate: the bar fills once a second, redrawn four times a second.
                TimelineView(.animation(minimumInterval: 0.25)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
                    ProgressView(value: t)
                }
            }
        }
        .progressViewStyle(.linear)
        .tint(Theme.Palette.accent)
        .padding(.horizontal, 10)
        .accessibilityHidden(true)
    }
}

/// The day under the large title, with the arrows to the days around it and, off the latest day, a way back to it.
private struct DayHeader: View {
    let title: String
    let day: SelectedDay
    let dashboard: DashboardModel
    let offersLatest: Bool

    var body: some View {
        HStack(spacing: 0) {
            Text(verbatim: title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.Palette.textMuted)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: Theme.Space.xs)
            if offersLatest {
                Button { Task { await dashboard.latestDay() } } label: { StatusPill(text: "Latest", tone: .neutral) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: "Latest day"))
            }
            arrow("chevron.left", "Previous day", enabled: day.previous != nil) { await dashboard.previousDay() }
            arrow("chevron.right", "Next day", enabled: day.next != nil) { await dashboard.nextDay() }
        }
    }

    private func arrow(_ symbol: String, _ name: String, enabled: Bool, move: @escaping @Sendable () async -> Void) -> some View {
        Button { Task { await move() } } label: {
            Image(systemName: symbol).font(.subheadline.weight(.semibold)).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .tint(Theme.Palette.accent)
        .disabled(!enabled)
        .accessibilityLabel(Text(verbatim: name))
    }
}

/// An old page is under it: when it was loaded, and Retry.
private struct StaleBanner: View {
    let loadedAt: String
    let spoken: String?
    let retry: () -> Void

    var body: some View {
        TintedBanner(tint: Theme.Palette.warn, icon: "exclamationmark.triangle.fill") {
            HStack(spacing: Theme.Space.s) {
                Text(verbatim: "Not updated — loaded at " + loadedAt)
                    .font(.subheadline)
                    .foregroundStyle(Theme.Palette.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(Text(verbatim: spoken ?? "Not updated — loaded at " + loadedAt))
                Button("Retry", action: retry).font(.subheadline.weight(.semibold)).tint(Theme.Palette.warn)
            }
        }
    }
}

/// Three rings and two cards while the day loads; VoiceOver hears "Loading" once.
private struct TodaySkeleton: View {
    @ScaledMetric(relativeTo: .title) private var diameter: CGFloat = 96

    var body: some View {
        let ring = min(diameter, 140)
        VStack(alignment: .leading, spacing: Theme.Space.gap) {
            GlowCard(hero: true) {
                HStack {
                    ForEach(0 ..< 3, id: \.self) { _ in Skeleton(height: ring, radius: ring / 2).frame(width: ring).frame(maxWidth: .infinity) }
                }
                Skeleton(height: 14)
                Skeleton(height: 14).padding(.trailing, Theme.Space.xxl * 2)
            }
            ForEach(0 ..< 2, id: \.self) { _ in
                GlowCard {
                    Skeleton(height: 12).frame(width: 120)
                    Skeleton(height: 56)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "Loading"))
    }
}

/// What a state says and offers; nothing while the page is simply up. Also over the Sleep and Trends tabs.
struct StateCard: View {
    let face: TodayFace
    let dashboard: DashboardModel
    let perform: (TodayFace.Tap) -> Void

    var body: some View {
        if face.isLocked {
            LockedCard(face: face, perform: perform)
        } else if face.text != nil || face.button != nil || face.isBusy || face.takesCode {
            GlowCard {
                if let text = face.text {
                    Text(verbatim: text).font(Theme.Typeface.insight).foregroundStyle(Theme.Palette.text).fixedSize(horizontal: false, vertical: true)
                }
                if face.takesCode { CodeEntry(dashboard: dashboard) }
                if face.isBusy { ProgressView().tint(Theme.Palette.accent).frame(maxWidth: .infinity) }
                if let button = face.button {
                    Button { perform(button.tap) } label: { Text(verbatim: button.title) }.buttonStyle(.borderedProminent).tint(Theme.Palette.accent)
                }
            }
        }
    }
}

/// The lock in an accent circle, one sentence and the unlock button, down the middle of the page.
private struct LockedCard: View {
    let face: TodayFace
    let perform: (TodayFace.Tap) -> Void
    @ScaledMetric(relativeTo: .title) private var circle: CGFloat = 72

    var body: some View {
        VStack(spacing: Theme.Space.m) {
            Image(systemName: "lock.fill")
                .font(.title)
                .foregroundStyle(Theme.Palette.accent)
                .frame(width: circle, height: circle)
                .background(Theme.Palette.accent.opacity(ThemeValues.Palette.chipOpacity), in: Circle())
                .accessibilityLabel(Text(verbatim: "Locked"))
            Text(verbatim: face.text ?? "Your health data is locked.")
                .font(Theme.Typeface.insight)
                .foregroundStyle(Theme.Palette.textMuted)
                .fixedSize(horizontal: false, vertical: true)
            if let button = face.button {
                Button { perform(button.tap) } label: { Text(verbatim: button.title).frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .tint(Theme.Palette.accent)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        // shortcut: a fixed inset, not the page's true middle; measure the page on the Mac if it looks off.
        .padding(.vertical, Theme.Space.xxl * 3)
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

// MARK: - Live

/// LIVE-5: the ring's live heart rate, one line headed "Live now" so it is never taken for the day's value; only while a
/// rate flows and the dashboard is unlocked (LiveCardFace.today). Hidden unless the app is in front. `state` is passed as
/// a value, so that the dashboard locking redraws the line at once, not at the next beat.
private struct TodayLiveLine: View {
    let live: LiveModel
    let state: DashboardState
    @StateObject private var redraw: Redraw
    @Environment(\.scenePhase) private var scenePhase

    init(live: LiveModel, state: DashboardState) {
        self.live = live
        self.state = state
        _redraw = StateObject(wrappedValue: Redraw(owned: live.onChange(for:_:)))
    }

    var body: some View {
        if let bpm = LiveCardFace.today(live.heartRate, state) {
            GlowCard(tone: Theme.Palette.hr) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                    Text(verbatim: "Live now").font(Theme.Typeface.label).foregroundStyle(Theme.Palette.textMuted)
                    Spacer()
                    Image(systemName: "heart.fill").foregroundStyle(Theme.Palette.hr).accessibilityHidden(true)
                    Text(verbatim: bpm).font(Theme.Typeface.value).foregroundStyle(Theme.Palette.text)
                    Text(verbatim: "bpm").font(Theme.Typeface.label).foregroundStyle(Theme.Palette.textMuted)
                }
                .accessibilityElement(children: .combine)
            }
            .privacySensitive()
            .opacity(scenePhase == .active ? 1 : 0)
        }
    }
}

// MARK: - The page

private struct PageView: View {
    let page: TodayPage
    let go: (DashboardLink) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.gap) {
            ForEach(Array(page.ordered.enumerated()), id: \.offset) { _, section in
                switch section.drawn {
                case .verdict(let verdict)?: VerdictCard(verdict: verdict, day: page.day, go: go)
                case .night(let night)?:
                    SectionHeader(title: "Last night") {
                        Button { go(.night(page.day)) } label: { DetailsLabel() }.accessibilityHidden(true)   // the card opens it too
                    }
                    .padding(.top, Theme.Space.xs)
                    Button { go(.night(page.day)) } label: { NightCard(night: night) }.buttonStyle(.plain).accessibilityHint("Opens Sleep")
                case .tiles(let tiles)?:
                    SectionHeader("Key metrics").padding(.top, Theme.Space.xs)
                    TileGrid(tiles: tiles.items, day: page.day, go: go)
                case .alerts(let alerts)?: AlertsView(alerts: alerts, day: page.day, go: go)
                case .week(let week)?:
                    SectionHeader("This week").padding(.top, Theme.Space.xs)
                    if let link = week.link {
                        Button { go(link) } label: { WeekCard(week: week) }.buttonStyle(.plain).accessibilityHint("Opens Trends")
                    } else {
                        WeekCard(week: week)
                    }
                case .tags(let tags)?: ExtrasCard(tags: tags, workouts: page.workouts?.items ?? [])
                case .workouts(let workouts)?: if !page.hasTags { ExtrasCard(tags: nil, workouts: workouts.items) }
                case nil:
                    if !section.fallback.isEmpty {
                        GlowCard { Text(verbatim: section.fallback).font(Theme.Typeface.insight).foregroundStyle(Theme.Palette.text) }
                    }
                }
            }
            if let freshness = page.freshness {
                Text(verbatim: freshness.text).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textFaint).padding(.top, Theme.Space.xs)
            }
        }
    }
}

/// "Details" and a chevron, in a section header's trailing place.
private struct DetailsLabel: View {
    var body: some View {
        HStack(spacing: 2) {
            Text(verbatim: "Details")
            Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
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
        LazyVGrid(columns: [GridItem(.adaptive(minimum: min(width, 240)), spacing: Theme.Space.s, alignment: .topLeading)], alignment: .leading,
                  spacing: Theme.Space.s) {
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
            Text(verbatim: label).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textMuted)
            Text(verbatim: display).font(.body.weight(.semibold)).monospacedDigit().foregroundStyle(Theme.Palette.text)
            if let note { Text(verbatim: note).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textFaint) }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - The verdict

/// The three scores as equal rings, each with its change against the usual; the server's sentence and resilience under them.
private struct VerdictCard: View {
    let verdict: Verdict
    let day: DashboardDay
    let go: (DashboardLink) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GlowCard(tone: Theme.Palette.accent, hero: true) {
            // A day without Oura's scores (and none of ours) has only the sentence.
            if !verdict.shownScores.isEmpty {
                // Side by side, each ring shrinks to its third of the card when the text size or a narrow screen asks it to;
                // at the accessibility sizes they stack.
                if typeSize.isAccessibilitySize {
                    VStack(spacing: Theme.Space.m) { rings }.frame(maxWidth: .infinity)
                } else {
                    HStack(alignment: .top, spacing: 0) { rings }
                }
                Divider().overlay(Theme.Palette.hairline)
            }
            InsightLine(text: verdict.sentence)
            if let resilience = verdict.resilience {
                HStack(spacing: Theme.Space.xxs) {
                    Image(systemName: "shield.lefthalf.filled").accessibilityHidden(true)
                    Text(verbatim: "Resilience · " + resilience.label)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.Palette.accent)
                .padding(.horizontal, 10)
                .padding(.vertical, Theme.Space.xxs)
                .background(Theme.Palette.accent.opacity(ThemeValues.Palette.chipOpacity), in: Capsule())
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var rings: some View {
        ForEach(Array(verdict.scores.enumerated()), id: \.offset) { _, score in
            if let link = score.link(day) {
                Button { go(link) } label: { ScoreColumn(score: score) }.buttonStyle(.plain).accessibilityHint("Opens its trend")
            } else {
                ScoreColumn(score: score)
            }
        }
    }
}

/// A score's ring, its name, its change against the usual as a chip and, for our own score, its note.
private struct ScoreColumn: View {
    let score: Verdict.Score

    var body: some View {
        VStack(spacing: Theme.Space.xs) {
            ScoreRing(value: score.value, display: score.display, score: score.family, label: score.label, size: .small, own: score.source == "own")
            Text(verbatim: score.label)
                .font(Theme.Typeface.label)
                .foregroundStyle(Theme.Palette.textMuted)
                .lineLimit(2)
                .accessibilityHidden(true)   // the ring says it
            if score.value != nil {
                DeltaChip(text: score.vsUsual.short, vs: score.vsUsual, tone: ThemeValues.Tone(good: score.good))
                    .accessibilityLabel(Text(verbatim: score.vsUsual.phrase))
            }
            if let note = score.note {
                Text(verbatim: note).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textFaint).lineLimit(2)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

// MARK: - The night

private struct NightCard: View {
    let night: Night

    var body: some View {
        GlowCard(tone: Theme.Palette.score(.sleep).from) {
            if let span = night.span {
                Text(verbatim: span).font(.headline.monospacedDigit()).foregroundStyle(Theme.Palette.text)
            }
            StageBarView(bar: StageBar(night.stages))
            let figures = night.figures
            if !figures.isEmpty {
                HStack(alignment: .top, spacing: Theme.Space.s) {
                    ForEach(Array(figures.prefix(4).enumerated()), id: \.offset) { _, item in
                        Figure(label: item.label, display: item.display).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if figures.count > 4 {
                    Columns(minimum: 90) {
                        ForEach(Array(figures.dropFirst(4).enumerated()), id: \.offset) { _, item in Figure(label: item.label, display: item.display) }
                    }
                }
            }
        }
    }
}

private struct StageBarView: View {
    let bar: StageBar
    @ScaledMetric private var height: CGFloat = 12

    var body: some View {
        if !bar.parts.isEmpty {
            GeometryReader { space in
                let room = max(0, space.size.width - 2 * CGFloat(bar.parts.count - 1))
                HStack(spacing: 2) {
                    ForEach(bar.parts, id: \.stage) { part in Rectangle().fill(part.stage.color).frame(width: room * part.share) }
                }
            }
            .frame(height: height)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.stage, style: .continuous))
            .accessibilityHidden(true)   // the legend holds it all
            Columns(minimum: 110) {
                ForEach(bar.parts, id: \.stage) { part in
                    HStack(spacing: 6) {
                        Circle().fill(part.stage.color).frame(width: 8, height: 8)
                        Text(verbatim: part.stage.rawValue + " " + part.duration).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textMuted)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

// MARK: - Tiles

/// Two cards a row, one at the largest text sizes.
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
        let color = MetricFace.signal(tile.id).color
        // Without a value there is no direction to show, only the words.
        let chip = DeltaChip(text: tile.phrase, vs: tile.value == nil ? .unknown : tile.vsUsual, tone: ThemeValues.Tone(good: tile.good))
        let card = MetricCard(label: tile.label, display: tile.display, signal: color, chip: chip, usual: tile.usual, spoken: tile.spoken) {
            if let note = tile.note { Text(verbatim: note).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textFaint) }
            if let line { SignalSpark(line: line, color: color) }
        }
        if let line {
            card.accessibilityChartDescriptor(SparkDescriptor(tile: tile, line: line))
        } else {
            card
        }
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

// MARK: - Alerts

/// The day's event as a tinted banner, then what stood out as rows with a chip.
private struct AlertsView: View {
    let alerts: Alerts
    let day: DashboardDay
    let go: (DashboardLink) -> Void

    var body: some View {
        if let event = alerts.event { EventBanner(event: event) }
        if !alerts.items.isEmpty {
            SectionHeader("Stood out").padding(.top, Theme.Space.xs)
            GlowCard {
                ForEach(Array(alerts.items.enumerated()), id: \.offset) { index, alert in
                    if index > 0 { Divider().overlay(Theme.Palette.hairline) }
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

/// An event on a surface tinted good or warn.
private struct EventBanner: View {
    let event: Alerts.Event

    var body: some View {
        TintedBanner(tint: event.isGood ? Theme.Palette.good : Theme.Palette.warn, icon: event.isGood ? "sparkles" : "exclamationmark.triangle.fill") {
            Text(verbatim: event.title).font(.headline).foregroundStyle(Theme.Palette.text)
            Text(verbatim: TodayText.days(event.start, event.end)).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textMuted)
            Text(verbatim: event.summary).font(.subheadline).foregroundStyle(Theme.Palette.text).fixedSize(horizontal: false, vertical: true)
            if let note = event.note {
                Text(verbatim: note).font(.footnote).foregroundStyle(Theme.Palette.textMuted).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The metric and its value over the usual and the reasons; a chip with its direction.
private struct AlertRow: View {
    let alert: Alerts.Alert

    var body: some View {
        let up = alert.direction != "down"
        HStack(alignment: .center, spacing: Theme.Space.s) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: alert.label + " " + alert.display).font(Theme.Typeface.label).foregroundStyle(Theme.Palette.text)
                let more = ([alert.usual].compactMap { $0 } + alert.reasons).joined(separator: " · ")
                if !more.isEmpty {
                    Text(verbatim: more).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textFaint).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            DeltaChip(text: up ? "Above usual" : "Below usual", vs: up ? .above : .below, tone: ThemeValues.Tone(good: alert.good))
        }
        .padding(.vertical, Theme.Space.xxs)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - The week, tags and workouts

private struct WeekCard: View {
    let week: Week

    var body: some View {
        GlowCard {
            InsightLine(text: week.headline, icon: "calendar")
            ForEach(Array(week.sentences.enumerated()), id: \.offset) { _, sentence in
                Text(verbatim: sentence).font(.subheadline).foregroundStyle(Theme.Palette.textMuted).fixedSize(horizontal: false, vertical: true)
            }
            if week.link != nil {
                HStack(spacing: 2) {
                    Text(verbatim: "See trends")
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                }
                .font(Theme.Typeface.caption)
                .foregroundStyle(Theme.Palette.accent)
                .accessibilityHidden(true)   // the hint says it
            }
        }
    }
}

/// The tags and the workouts of the day, in one compact card.
private struct ExtrasCard: View {
    let tags: Tags?
    let workouts: [Workouts.Workout]

    var body: some View {
        SectionHeader([tags.map { _ in "Tags" }, workouts.isEmpty ? nil : "Workouts"].compactMap { $0 }.joined(separator: " · "))
            .padding(.top, Theme.Space.xs)
        GlowCard {
            if let tags {
                rows("Last evening", tags.nightTags)
                rows("This day", tags.tags)
            }
            ForEach(Array(workouts.enumerated()), id: \.offset) { _, workout in
                Figure(label: workout.time, display: workout.label, note: workout.display)
            }
        }
    }

    @ViewBuilder
    private func rows(_ title: String, _ tags: [Tags.Tag]) -> some View {
        if !tags.isEmpty {
            Text(verbatim: title).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textMuted)
            ForEach(Array(tags.enumerated()), id: \.offset) { _, tag in
                Text(verbatim: tag.label + " · " + tag.time).font(.subheadline).foregroundStyle(Theme.Palette.text)
            }
        }
    }
}
#endif
