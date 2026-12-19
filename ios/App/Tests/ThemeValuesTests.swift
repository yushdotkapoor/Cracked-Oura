// The WCAG contrast of every text and fill of the design tokens on the backgrounds it is drawn on, and the
// value-to-drawing mappings the shared components use. ThemeValues.Palette is the only source of the colours.

import Foundation
import XCTest
@testable import OuraRing

final class ThemeValuesTests: XCTestCase {
    private typealias P = ThemeValues.Palette

    private static let backgrounds = [("bg0", P.bg0), ("bg1", P.bg1), ("bg2", P.bg2), ("surface", P.surface), ("surfaceRaised", P.surfaceRaised)]

    func testTheContrastMathsIsWCAGs() {
        XCTAssertEqual(ThemeValues.contrast(0x000000, 0xFFFFFF), 21, accuracy: 1e-9)
        XCTAssertEqual(ThemeValues.contrast(0x777777, 0x777777), 1, accuracy: 1e-9)
        XCTAssertEqual(ThemeValues.contrast(0x767676, 0xFFFFFF), 4.54, accuracy: 0.01, "the usual AA grey")
        XCTAssertEqual(ThemeValues.contrast(0xE8EAF6, 0x06070F), ThemeValues.contrast(0x06070F, 0xE8EAF6), "symmetric")
        XCTAssertEqual(ThemeValues.blend(0xFFFFFF, opacity: 0.5, over: 0x000000), 0x808080)
        XCTAssertEqual(ThemeValues.blend(0x34D399, opacity: 1, over: 0x12162E), 0x34D399)
        XCTAssertEqual(ThemeValues.blend(0x34D399, opacity: 0, over: 0x12162E), 0x12162E)
    }

    /// AA for text: at least 4.5:1 for every text colour on every background, and for a chip's words on its own tint.
    func testEveryTextColourIsReadable() {
        let texts = [("text", P.text), ("textMuted", P.textMuted), ("textFaint", P.textFaint), ("good", P.good), ("bad", P.bad),
                     ("warn", P.warn), ("neutral", P.neutral), ("accent", P.accent)]
        for (text, fg) in texts {
            for (background, bg) in Self.backgrounds {
                XCTAssertGreaterThanOrEqual(ThemeValues.contrast(fg, bg), 4.5, "\(text) on \(background)")
            }
        }
        for tone in [ThemeValues.Tone.good, .bad, .warn, .neutral] {
            for (card, bg) in [("surface", P.surface), ("surfaceRaised", P.surfaceRaised)] {
                let fill = ThemeValues.blend(tone.hex, opacity: P.chipOpacity, over: bg)
                XCTAssertGreaterThanOrEqual(ThemeValues.contrast(tone.hex, fill), 4.5, "\(tone) chip on \(card)")
                XCTAssertGreaterThanOrEqual(ThemeValues.contrast(P.text, fill), 4.5, "a \(tone) pill's words on \(card)")
            }
        }
        XCTAssertGreaterThanOrEqual(ThemeValues.contrast(P.white, P.accentStrong), 4.5, "a filled button's title")
    }

    /// Non-text: at least 3:1 for every fill (rings, bars, stages, chart lines) on every background.
    func testEveryFillStandsOut() {
        var fills = [("stageDeep", P.stageDeep), ("stageLight", P.stageLight), ("stageRem", P.stageRem), ("stageAwake", P.stageAwake),
                     ("hrv", P.hrv), ("hr", P.hr), ("temp", P.temp), ("steps", P.steps), ("breath", P.breath), ("spo2", P.spo2)]
        for score in ThemeValues.Score.allCases { fills += [("\(score) from", score.colors.from), ("\(score) to", score.colors.to)] }
        for (fill, fg) in fills {
            for (background, bg) in Self.backgrounds {
                XCTAssertGreaterThanOrEqual(ThemeValues.contrast(fg, bg), 3, "\(fill) on \(background)")
            }
        }
    }

    func testOneStagePalette() {
        let stages: [StageBar.Stage] = [.deep, .light, .rem, .awake]
        XCTAssertEqual(stages.map(P.stage), [0x5B5BD6, 0x7C9CFF, 0x22D3EE, 0xF472B6])
        XCTAssertEqual(Set(stages.map(P.stage)).count, 4, "four colours apart")
    }

    func testTheMappings() {
        XCTAssertEqual([nil, -5, 0, 42, 100, 140, .nan, .infinity].map(ThemeValues.fraction), [0, 0, 0, 0.42, 1, 1, 0, 0])
        XCTAssertEqual(ThemeValues.spoken(86), "86 out of 100")
        XCTAssertEqual(ThemeValues.spoken(85.6), "86 out of 100")
        XCTAssertEqual(ThemeValues.spoken(140), "100 out of 100")
        XCTAssertEqual(ThemeValues.spoken(nil), "No score")
        XCTAssertEqual(ThemeValues.spoken(.nan), "No score")
        XCTAssertEqual([VsUsual.wellAbove, .above, .within, .below, .wellBelow, .unknown].map(ThemeValues.arrow),
                       ["arrow.up.right", "arrow.up.right", "equal", "arrow.down.right", "arrow.down.right", nil])
        XCTAssertEqual([true, false, nil].map { ThemeValues.Tone(good: $0) }, [.good, .bad, .neutral])
        XCTAssertEqual(ThemeValues.Score(rawValue: "readiness"), .readiness)
        XCTAssertNil(ThemeValues.Score(rawValue: "resilience"))
    }

    func testSpacingAndRadii() {
        typealias S = ThemeValues.Space
        XCTAssertEqual([S.xxs, S.xs, S.s, S.m, S.l, S.xl, S.xxl], [4, 8, 12, 16, 20, 24, 32])
        XCTAssertEqual([S.page, S.card, S.heroCard, S.gap, S.sectionTop], [16, 16, 20, 16, 24])
        typealias R = ThemeValues.Radius
        XCTAssertEqual([R.card, R.chip, R.bar, R.stage, R.sheet], [20, 999, 3, 4, 28])
    }
}
