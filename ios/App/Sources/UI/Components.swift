#if canImport(SwiftUI) && canImport(UIKit) && canImport(Charts)
// The shared pieces every screen is drawn from, in Theme's colours and type: score rings, contributor bars, metric
// cards, insight lines, section headers, chips, cards, skeletons and the chart style. Every text is the server's or a
// literal, drawn verbatim. With Reduce Motion on nothing moves but the system's spinner.

import Charts
import RingCore
import SwiftUI

// MARK: - ScoreRing

/// A 0–100 score as an arc in its family's gradient over a faint track, the number in the middle. Our own score (not
/// the export's) has a dashed outer circle and says so to VoiceOver.
/// It shrinks to a narrower place than its size; the number scales down with it.
struct ScoreRing: View {
    enum Size { case large, small }

    let value: Double?
    let display: String
    let score: ThemeValues.Score
    let label: String
    let size: Size
    let own: Bool
    @ScaledMetric private var diameter: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawn: Double = 0

    init(value: Double?, display: String, score: ThemeValues.Score, label: String, size: Size = .large, own: Bool = false) {
        self.value = value
        self.display = display
        self.score = score
        self.label = label
        self.size = size
        self.own = own
        _diameter = ScaledMetric(wrappedValue: size == .large ? 184 : 96, relativeTo: size == .large ? .largeTitle : .title)
    }

    private var fraction: Double { ThemeValues.fraction(value) }
    /// No wider than a phone's column at the largest text sizes.
    private var side: CGFloat { min(diameter, size == .large ? 260 : 140) }
    private var line: CGFloat {
        let ratio: CGFloat = size == .large ? 14.0 / 184 : 9.0 / 96
        return side * ratio
    }
    private var digits: CGFloat {
        let ratio: CGFloat = size == .large ? 56.0 / 184 : 30.0 / 96
        return side * ratio
    }

    var body: some View {
        let colors = Theme.Palette.score(score)
        let arc = Circle()
            .trim(from: 0, to: drawn)
            .stroke(AngularGradient(colors: [colors.from, colors.to], center: .center, startAngle: .degrees(0),
                                    endAngle: .degrees(360 * max(drawn, 0.01))),
                    style: StrokeStyle(lineWidth: line, lineCap: .round))
            .rotationEffect(.degrees(-90))
        ZStack {
            Circle().stroke(Theme.Palette.track, lineWidth: line)
            arc.blur(radius: line * 0.8).opacity(0.6)
            arc
            if own {
                Circle().stroke(Color.white.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [3, 4])).padding(-(line / 2 + 4))
            }
            Text(verbatim: value == nil ? "–" : display)
                .font(Theme.Typeface.score(size: digits))
                .foregroundStyle(value == nil ? Theme.Palette.textFaint : Theme.Palette.text)
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .padding(line)
        }
        // The strokes are centred on their circles: inset by half a line (and the dash's gap) so all fits the frame.
        .padding(own ? line / 2 + 4 : line / 2)
        // As big as the text size asks, but no wider than its column: three small rings share a narrow phone's row.
        .aspectRatio(1, contentMode: .fit)
        .frame(idealWidth: side, maxWidth: side, idealHeight: side, maxHeight: side)
        .onAppear { show() }
        .onChange(of: fraction) { show() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityValue(Text(verbatim: ThemeValues.spoken(value) + (own ? ", own score, computed by this app" : "")))
    }

    @MainActor private func show() {
        guard !reduceMotion else {
            drawn = fraction
            return
        }
        withAnimation(.easeOut(duration: 0.42)) { drawn = fraction }
    }
}

// MARK: - ContributorRow

/// One part of a score: the label and number over a thin bar in the score's gradient.
struct ContributorRow: View {
    let label: String
    let value: Double?
    let display: String
    let score: ThemeValues.Score
    @ScaledMetric private var bar: CGFloat = 6

    var body: some View {
        let colors = Theme.Palette.score(score)
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: label).font(Theme.Typeface.label).foregroundStyle(Theme.Palette.textMuted)
                Spacer(minLength: Theme.Space.xs)
                Text(verbatim: display).font(.subheadline.weight(.semibold)).monospacedDigit().foregroundStyle(Theme.Palette.text)
            }
            Capsule()
                .fill(Theme.Palette.track)
                .frame(height: bar)
                .overlay(alignment: .leading) {
                    GeometryReader { space in
                        Capsule()
                            .fill(LinearGradient(colors: [colors.from, colors.to], startPoint: .leading, endPoint: .trailing))
                            .frame(width: space.size.width * ThemeValues.fraction(value))
                    }
                }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityValue(Text(verbatim: ThemeValues.spoken(value)))
    }
}

// MARK: - MetricCard

/// A signal's day: the label with a dot in its colour, the value, the change as a chip, the usual range, a spark.
/// VoiceOver reads `spoken` as one element; the caller adds the chart descriptor.
struct MetricCard<Spark: View>: View {
    let label: String
    let display: String
    var unit: String?
    let signal: Color
    var chip: DeltaChip?
    var usual: String?
    let spoken: String
    @ViewBuilder let spark: Spark

    var body: some View {
        GlowCard {
            HStack(spacing: Theme.Space.xs) {
                Circle().fill(signal).frame(width: 8, height: 8)
                Text(verbatim: label).font(Theme.Typeface.label).foregroundStyle(Theme.Palette.textMuted)
            }
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xxs) {
                Text(verbatim: display).font(Theme.Typeface.value).foregroundStyle(Theme.Palette.text)
                if let unit { Text(verbatim: unit).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textMuted) }
            }
            if let chip { chip }
            if let usual { Text(verbatim: "Usual " + usual).font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.textFaint) }
            spark
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: spoken))
    }
}

/// The last 30 days in a signal's colour over its usual band, no axes.
struct SignalSpark: View {
    let line: SparkLine
    let color: Color
    @ScaledMetric private var height: CGFloat = 44

    var body: some View {
        Chart {
            ChartParts.band(line, color: color)
            ChartParts.line(line, color: color)
            ChartParts.last(line, color: color)
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .chartXScale(domain: 0 ... line.lastIndex)
        .chartYScale(domain: line.range)
        .frame(height: height)
    }
}

// MARK: - Text

/// A plain-language sentence of the server's, with an optional symbol in the accent colour; no card around it.
struct InsightLine: View {
    let text: String
    var icon: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
            if let icon { Image(systemName: icon).font(.subheadline).foregroundStyle(Theme.Palette.accent).accessibilityHidden(true) }
            Text(verbatim: text).font(Theme.Typeface.insight).foregroundStyle(Theme.Palette.text).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// An upper-case group title, with an optional view (such as a "See all" button) on the right.
struct SectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(verbatim: title.uppercased())
                .font(Theme.Typeface.section)
                .tracking(Theme.Typeface.sectionTracking)
                .foregroundStyle(Theme.Palette.textMuted)
                .accessibilityLabel(Text(verbatim: title))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: Theme.Space.xs)
            trailing.font(Theme.Typeface.caption).foregroundStyle(Theme.Palette.accent)
        }
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(_ title: String) { self.init(title: title) { EmptyView() } }
}

// MARK: - Chips and pills

/// A change against the usual, such as "−4 ms", with an arrow, in good, bad or neutral.
struct DeltaChip: View {
    let text: String
    let vs: VsUsual
    let tone: ThemeValues.Tone

    var body: some View {
        let color = Theme.Palette.tone(tone)
        HStack(spacing: Theme.Space.xxs) {
            if let arrow = ThemeValues.arrow(vs) { Image(systemName: arrow).accessibilityHidden(true) }
            Text(verbatim: text)
        }
        .font(.caption.weight(.semibold))
        .monospacedDigit()
        .foregroundStyle(color)
        .padding(.horizontal, Theme.Space.xs)
        .padding(.vertical, 3)
        .background(color.opacity(ThemeValues.Palette.chipOpacity), in: Capsule())
    }
}

/// A short state ("Synced", "Waiting") with a dot in its tone.
struct StatusPill: View {
    let text: String
    let tone: ThemeValues.Tone
    /// A running sync's mark, in place of the dot.
    var mark: SyncProgress.Mark?

    var body: some View {
        let color = Theme.Palette.tone(tone)
        HStack(spacing: 6) {
            if let mark { SyncMark(mark: mark) } else { Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true) }
            Text(verbatim: text).monospacedDigit().foregroundStyle(Theme.Palette.text)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, Theme.Space.xxs)
        .background(color.opacity(ThemeValues.Palette.chipOpacity), in: Capsule())
    }
}

/// A running sync's small round mark (SyncProgress.mark): the ring filled to the share read, or the system's spinner. One
/// size for both, so the pill does not move from phase to phase. The pill's label says it to VoiceOver.
private struct SyncMark: View {
    let mark: SyncProgress.Mark
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            switch mark {
            case .spinner:
                ProgressView().progressViewStyle(.circular).controlSize(.mini).tint(Theme.Palette.accent).scaleEffect(0.6)
            case .ring(let share):
                Circle().stroke(Theme.Palette.accent.opacity(0.25), lineWidth: 2)
                Circle().trim(from: 0, to: share)
                    .stroke(Theme.Palette.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.5), value: share)
            }
        }
        .frame(width: 12, height: 12)
        .accessibilityHidden(true)
    }
}

// MARK: - Surfaces

/// The card: an opaque surface with a hairline border and, given a tone, a thin light along its top edge.
struct GlowCard<Content: View>: View {
    var tone: Color?
    var hero = false
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        VStack(alignment: .leading, spacing: Theme.Space.s) { content }
            .padding(hero ? Theme.Space.heroCard : Theme.Space.card)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.Palette.surface, in: shape)
            .overlay(alignment: .top) {
                if let tone {
                    LinearGradient(colors: [.clear, tone.opacity(0.8), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(height: 1)
                        .padding(.horizontal, Theme.Radius.card)
                }
            }
            .overlay(shape.strokeBorder(Theme.Palette.hairline, lineWidth: 1))
    }
}

/// A notice on a surface tinted in its colour, its symbol on the left: an event, a page that is not up to date.
struct TintedBanner<Content: View>: View {
    let tint: Color
    let icon: String
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Image(systemName: icon).foregroundStyle(tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Space.xxs) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(Theme.Space.card)
        .background(tint.opacity(ThemeValues.Palette.chipOpacity), in: shape)   // the tint, over
        .background(Theme.Palette.surface, in: shape)                           // the opaque card
        .overlay(shape.strokeBorder(tint.opacity(0.3), lineWidth: 1))
    }
}

/// A placeholder of the size of what is loading; it shimmers unless Reduce Motion is on.
struct Skeleton: View {
    var height: CGFloat = 16
    var radius: CGFloat = Theme.Radius.bar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = -1

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        shape.fill(Theme.Palette.track)
            .frame(height: height)
            .overlay {
                if !reduceMotion {
                    GeometryReader { space in
                        LinearGradient(colors: [.clear, Color.white.opacity(0.08), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: space.size.width * 0.6)
                            .offset(x: phase * space.size.width)
                    }
                }
            }
            .clipShape(shape)
            .onAppear { shimmer() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "Loading"))
    }

    @MainActor private func shimmer() {
        guard !reduceMotion else { return }
        phase = -1
        withAnimation(.linear(duration: 1.2).repeatForever(autoreverses: false)) { phase = 1.4 }
    }
}

// MARK: - Charts

/// The marks the charts share, as small builders so no Chart body grows past what the type checker manages.
@MainActor
enum ChartParts {
    /// Axis marks in the theme: faint grid lines, caption2 labels in the faint text colour.
    @AxisContentBuilder
    static func axis(count: Int = 4) -> some AxisContent {
        AxisMarks(values: .automatic(desiredCount: count)) { _ in
            AxisGridLine().foregroundStyle(Theme.Palette.grid)
            AxisValueLabel().font(.caption2).foregroundStyle(Theme.Palette.textFaint)
        }
    }

    /// The same, each value written by `label` (a clock time, say).
    @AxisContentBuilder
    static func axis(count: Int = 4, label: @escaping (Double) -> String) -> some AxisContent {
        AxisMarks(values: .automatic(desiredCount: count)) { value in
            AxisGridLine().foregroundStyle(Theme.Palette.grid)
            AxisValueLabel {
                Text(verbatim: value.as(Double.self).map(label) ?? "").font(.caption2).foregroundStyle(Theme.Palette.textFaint)
            }
        }
    }

    /// The usual range as a faint area in the signal's colour.
    @ChartContentBuilder
    static func band(_ line: SparkLine, color: Color) -> some ChartContent {
        ForEach(line.band) { day in
            AreaMark(x: .value("Day", day.id), yStart: .value("Usual from", day.low), yEnd: .value("Usual to", day.high),
                     series: .value("Band", "usual \(day.run)"))
                .foregroundStyle(color.opacity(0.12))
                .interpolationMethod(.monotone)
        }
    }

    /// The values, one soft line a run; a value alone in its run is a dot.
    @ChartContentBuilder
    static func line(_ line: SparkLine, color: Color) -> some ChartContent {
        ForEach(line.points) { day in
            LineMark(x: .value("Day", day.id), y: .value("Value", day.value), series: .value("Run", "value \(day.run)"))
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                .interpolationMethod(.monotone)
            if day.isAlone && day.id != line.lastIndex {
                PointMark(x: .value("Day", day.id), y: .value("Value", day.value)).foregroundStyle(color).symbolSize(16)
            }
        }
    }

    /// The last day's value as a dot with a halo.
    @ChartContentBuilder
    static func last(_ line: SparkLine, color: Color) -> some ChartContent {
        if let last = line.points.last, last.id == line.lastIndex {
            PointMark(x: .value("Day", last.id), y: .value("Value", last.value)).foregroundStyle(color.opacity(0.25)).symbolSize(160)
            PointMark(x: .value("Day", last.id), y: .value("Value", last.value)).foregroundStyle(color).symbolSize(40)
        }
    }

    /// Where a finger is, as a muted rule.
    @ChartContentBuilder
    static func selection(_ x: Double?) -> some ChartContent {
        if let x { RuleMark(x: .value("Selected", x)).foregroundStyle(Theme.Palette.textMuted) }
    }
}
#endif
