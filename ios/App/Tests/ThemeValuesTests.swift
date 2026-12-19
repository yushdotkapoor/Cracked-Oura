// The design tokens against the web dashboard's (frontend/src/styles/tokens.css), the WCAG contrast of every text and
// fill on the backgrounds it is drawn on, and the value-to-drawing mappings the shared components use.

import Foundation
import XCTest
@testable import OuraRing

final class ThemeValuesTests: XCTestCase {
    private typealias P = ThemeValues.Palette

    /// Each colour the phone shares with the web, under the web's name.
    private static let shared: [(String, Int)] = [
        ("--g-bg-0", P.bg0), ("--g-bg-1", P.bg1), ("--g-bg-2", P.bg2), ("--g-surface-raised-solid", P.surface),
        ("--g-text", P.text), ("--g-text-muted", P.textMuted), ("--g-text-faint", P.textFaint),
        ("--g-sleep", P.sleep), ("--g-sleep-2", P.sleep2), ("--g-readiness", P.readiness), ("--g-readiness-2", P.readiness2),
        ("--g-activity", P.activity), ("--g-activity-2", P.activity2),
        ("--g-hrv", P.hrv), ("--g-hr", P.hr), ("--g-temp", P.temp), ("--g-steps", P.steps), ("--g-breath", P.breath), ("--g-spo2", P.spo2),
        ("--g-good", P.good), ("--g-bad", P.bad), ("--g-warn", P.warn), ("--g-neutral", P.neutral),
        ("--g-stage-deep", P.stageDeep), ("--g-stage-light", P.stageLight), ("--g-stage-rem", P.stageRem), ("--g-stage-awake", P.stageAwake),
        ("--g-accent", P.accent), ("--g-accent-strong", P.accentStrong),
    ]

    private static let backgrounds = [("bg0", P.bg0), ("bg1", P.bg1), ("bg2", P.bg2), ("surface", P.surface), ("surfaceRaised", P.surfaceRaised)]

    /// Every `--g-name: #rrggbb;` of tokens.css.
    static func webTokens() throws -> [String: Int] {
        let css = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("frontend/src/styles/tokens.css")
        guard let text = try? String(contentsOf: css, encoding: .utf8) else { throw XCTSkip("no frontend tree beside ios/ (\(css.path))") }
        var tokens: [String: Int] = [:]
        for match in text.matches(of: try Regex(#"(--g-[a-z0-9-]+)\s*:\s*#([0-9a-fA-F]{6})\s*;"#)) {
            guard let name = match.output[1].substring, let hex = match.output[2].substring.flatMap({ Int($0, radix: 16) }) else { continue }
            // A second block (a light theme, say) must not silently win.
            if tokens.updateValue(hex, forKey: String(name)) != nil { XCTFail("\(name) is defined twice in tokens.css") }
        }
        return tokens
    }

    func testTheSharedColoursAreTheWebsTokens() throws {
        let web = try Self.webTokens()
        XCTAssertGreaterThan(web.count, 25, "tokens.css read")
        for (name, hex) in Self.shared {
            XCTAssertEqual(web[name], hex, "\(name): web \(web[name].map { String($0, radix: 16) } ?? "none"), app \(String(hex, radix: 16))")
        }
    }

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
