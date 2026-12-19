// The design tokens as plain numbers, so Linux can test them: the colours (dark only, the web dashboard's "Night glow"
// hexes from frontend/src/styles/tokens.css under the same names), spacing, radii, the WCAG contrast maths and the few
// value-to-drawing mappings the shared components use. Theme.swift wraps these for SwiftUI.

import Foundation

enum ThemeValues {
    /// 0xRRGGBB. Every one that shares a name with the web is checked against tokens.css by ThemeValuesTests.
    enum Palette {
        static let bg0 = 0x06070F, bg1 = 0x0A0D1C, bg2 = 0x161B3D
        /// Cards. Opaque (the web's --g-surface-raised-solid): glass blur costs GPU and hurts contrast.
        static let surface = 0x12162E
        static let surfaceRaised = 0x181D3A

        static let text = 0xE8EAF6, textMuted = 0x9AA0C0, textFaint = 0x8A90B4

        static let sleep = 0x8B7CFF, sleep2 = 0x5B8CFF
        static let readiness = 0x2DD4BF, readiness2 = 0x22D3EE
        static let activity = 0xFBBF24, activity2 = 0xFB7185

        static let hrv = 0x60A5FA, hr = 0xF87171, temp = 0xFB923C, steps = 0xFBBF24, breath = 0xA78BFA, spo2 = 0x38BDF8

        static let good = 0x34D399, bad = 0xF87171, warn = 0xFBBF24, neutral = 0x9AA0C0

        static let stageDeep = 0x5B5BD6, stageLight = 0x7C9CFF, stageRem = 0x22D3EE, stageAwake = 0xF472B6

        static let accent = 0x8B7CFF, accentStrong = 0x6D5DF2
        static let white = 0xFFFFFF

        /// White over a surface, as an opacity: the card's 1 px border and a ring's or bar's empty track.
        static let hairlineOpacity = 0.08, trackOpacity = 0.07, gridOpacity = 0.06
        /// A chip's or pill's fill: its tone at this opacity over the card.
        static let chipOpacity = 0.14

        /// The one stage palette, for Today's bar and Sleep's lane alike.
        static func stage(_ stage: StageBar.Stage) -> Int {
            switch stage {
            case .deep: return stageDeep
            case .light: return stageLight
            case .rem: return stageRem
            case .awake: return stageAwake
            }
        }
    }

    /// The spacing scale, in points.
    enum Space {
        static let xxs: Double = 4, xs: Double = 8, s: Double = 12, m: Double = 16, l: Double = 20, xl: Double = 24, xxl: Double = 32
        static let page = m, card = m, heroCard = l, gap = m, sectionTop = xl
    }

    /// Corner radii, in points; drawn as continuous rounded rectangles.
    enum Radius {
        static let card: Double = 20, chip: Double = 999, bar: Double = 3, stage: Double = 4, sheet: Double = 28
    }

    /// A score ring's family: its two gradient colours.
    enum Score: String, CaseIterable, Sendable {
        case sleep, readiness, activity

        var colors: (from: Int, to: Int) {
            switch self {
            case .sleep: return (Palette.sleep, Palette.sleep2)
            case .readiness: return (Palette.readiness, Palette.readiness2)
            case .activity: return (Palette.activity, Palette.activity2)
            }
        }
    }

    /// What a change means for the owner; nil `good` (neither direction better, or unknown) is neutral.
    enum Tone: Sendable {
        case good, bad, warn, neutral

        init(good: Bool?) { self = good.map { $0 ? .good : .bad } ?? .neutral }

        var hex: Int {
            switch self {
            case .good: return Palette.good
            case .bad: return Palette.bad
            case .warn: return Palette.warn
            case .neutral: return Palette.neutral
            }
        }
    }

    /// A 0–100 score as the share of a ring or bar to fill, 0 when there is none.
    static func fraction(_ value: Double?) -> Double {
        guard let value, value.isFinite else { return 0 }
        return min(max(value, 0), 100) / 100
    }

    /// VoiceOver's value for a 0–100 score: "86 out of 100", "No score" without one.
    static func spoken(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "No score" }
        return String(Int(min(max(value, 0), 100).rounded())) + " out of 100"
    }

    /// The SF Symbol for a value against its usual range; nil when it is not known.
    static func arrow(_ vs: VsUsual) -> String? {
        switch vs {
        case .wellAbove, .above: return "arrow.up.right"
        case .wellBelow, .below: return "arrow.down.right"
        case .within: return "equal"
        case .unknown: return nil
        }
    }

    // MARK: Contrast (WCAG 2.x)

    /// Relative luminance of 0xRRGGBB.
    static func luminance(_ hex: Int) -> Double {
        func linear(_ channel: Int) -> Double {
            let c = Double(channel & 0xFF) / 255
            return c <= 0.040_45 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(hex >> 16) + 0.7152 * linear(hex >> 8) + 0.0722 * linear(hex)
    }

    /// `top` at `opacity` over the opaque `bottom`, as the screen shows it (sRGB, rounded to 8 bits).
    static func blend(_ top: Int, opacity: Double, over bottom: Int) -> Int {
        [16, 8, 0].reduce(0) { hex, shift in
            let mixed = Double(top >> shift & 0xFF) * opacity + Double(bottom >> shift & 0xFF) * (1 - opacity)
            return hex | Int(mixed.rounded()) << shift
        }
    }

    /// The contrast ratio of two opaque colours, 1 to 21.
    static func contrast(_ a: Int, _ b: Int) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
}
