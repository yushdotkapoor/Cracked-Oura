#if canImport(SwiftUI) && canImport(UIKit) && canImport(Charts)
// The design tokens for SwiftUI: ThemeValues' numbers as Colors, Fonts and CGFloats. Dark only for now. Numbers use SF
// Pro Rounded with monospaced digits; every font is a text style, so Dynamic Type scales it.

import SwiftUI

enum Theme {
    enum Palette {
        private typealias V = ThemeValues.Palette

        static let bg0 = Color(hex: V.bg0), bg1 = Color(hex: V.bg1), bg2 = Color(hex: V.bg2)
        static let surface = Color(hex: V.surface), surfaceRaised = Color(hex: V.surfaceRaised)
        static let hairline = Color.white.opacity(V.hairlineOpacity), track = Color.white.opacity(V.trackOpacity)
        static let grid = Color.white.opacity(V.gridOpacity)

        static let text = Color(hex: V.text), textMuted = Color(hex: V.textMuted), textFaint = Color(hex: V.textFaint)

        static let hrv = Color(hex: V.hrv), hr = Color(hex: V.hr), temp = Color(hex: V.temp), steps = Color(hex: V.steps)
        static let breath = Color(hex: V.breath), spo2 = Color(hex: V.spo2)

        static let good = Color(hex: V.good), bad = Color(hex: V.bad), warn = Color(hex: V.warn), neutral = Color(hex: V.neutral)
        static let accent = Color(hex: V.accent), accentStrong = Color(hex: V.accentStrong)

        /// The page: lit at the top, darkest at the bottom.
        static var background: LinearGradient { LinearGradient(colors: [bg2, bg1, bg0], startPoint: .top, endPoint: .center) }

        static func tone(_ tone: ThemeValues.Tone) -> Color { Color(hex: tone.hex) }

        static func score(_ score: ThemeValues.Score) -> (from: Color, to: Color) {
            (Color(hex: score.colors.from), Color(hex: score.colors.to))
        }
    }

    /// Computed, not stored: nothing here has to be Sendable.
    enum Typeface {
        static var valueLarge: Font { .system(.largeTitle, design: .rounded, weight: .semibold).monospacedDigit() }
        static var value: Font { .system(.title2, design: .rounded, weight: .semibold).monospacedDigit() }
        static var title: Font { .title2.weight(.bold) }
        /// Upper-cased by SectionHeader, with tracking `sectionTracking`.
        static var section: Font { .footnote.weight(.semibold) }
        static let sectionTracking: CGFloat = 0.8
        static var insight: Font { .body }
        static var label: Font { .subheadline.weight(.medium) }
        static var caption: Font { .caption }

        /// The number in a score ring, at a size the ring scales with `@ScaledMetric`.
        static func score(size: CGFloat) -> Font { .system(size: size, weight: .semibold, design: .rounded).monospacedDigit() }
    }

    enum Space {
        private typealias V = ThemeValues.Space
        static let xxs = CGFloat(V.xxs), xs = CGFloat(V.xs), s = CGFloat(V.s), m = CGFloat(V.m), l = CGFloat(V.l), xl = CGFloat(V.xl)
        static let xxl = CGFloat(V.xxl)
        static let page = CGFloat(V.page), card = CGFloat(V.card), heroCard = CGFloat(V.heroCard), gap = CGFloat(V.gap)
        static let sectionTop = CGFloat(V.sectionTop)
    }

    enum Radius {
        private typealias V = ThemeValues.Radius
        static let card = CGFloat(V.card), chip = CGFloat(V.chip), bar = CGFloat(V.bar), stage = CGFloat(V.stage), sheet = CGFloat(V.sheet)
    }
}

extension Color {
    /// 0xRRGGBB, opaque, sRGB.
    init(hex: Int) {
        self.init(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

extension StageBar.Stage {
    /// The one stage palette: Today's bar and Sleep's lane draw a night in the same colours.
    var color: Color { Color(hex: ThemeValues.Palette.stage(self)) }
}
#endif
