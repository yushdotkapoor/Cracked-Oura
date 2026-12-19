// What the Today views draw that is computed on the phone, with numbers no metric has: every finite one must be drawn.

import Foundation
import XCTest
@testable import OuraRing

final class TodayDrawingTests: XCTestCase {
    private static let huge: [Double] = [1e300, -1e300, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, 9.3e18, -9.3e18]

    private func spark(_ v: [Double?], low: [Double?]? = nil, high: [Double?]? = nil) -> Tiles.Spark {
        Tiles.Spark(start: "2026-12-30", end: "2027-01-28", v: v, low: low ?? v.map { _ in nil }, high: high ?? v.map { _ in nil })
    }

    func testDaysAndTimesInWords() {
        XCTAssertEqual(TodayText.day("2026-12-10"), "Thu, Dec 10, 2026")
        XCTAssertEqual(TodayText.day("latest"), "latest")
        XCTAssertEqual(TodayText.days("2026-12-10", "2026-12-10"), "Thu, Dec 10, 2026")
        XCTAssertEqual(TodayText.days("2026-12-31", "2027-01-02"), "Thu, Dec 31, 2026 – Sat, Jan 2, 2027")
        XCTAssertEqual(TodayText.day("2026-12-30", plus: 3), "Sat, Jan 2, 2027")
        for (seconds, text) in [(0, "0m"), (29, "0m"), (30, "1m"), (3_570, "1h"), (25_800, "7h 10m"), (-600, "−10m"), (-5, "0m")] as [(Double, String)] {
            XCTAssertEqual(TodayText.duration(seconds: seconds), text, "\(seconds)")
        }
        let values: [(Double, ValueKind, String?, String)] = [
            (52.5, .number, "ms", "52.5 ms"), (91, .number, "%", "91%"), (-0.22, .number, "°C", "−0.22 °C"), (-0.001, .number, nil, "0"), (12_345, .number, "", "12345"),
            (7.1667, .duration, "h", "7h 10m"), (75, .duration, "min", "1h 15m"), (25_800, .duration, "s", "7h 10m"), (9, .duration, "nights", "9 nights"),
            (22.8333, .timeOfDay, "h", "22:50"), (23.9999, .timeOfDay, "h", "00:00"), (-0.5, .timeOfDay, nil, "23:30"),
        ]
        for (value, kind, unit, text) in values { XCTAssertEqual(TodayText.value(value, kind: kind, unit: unit), text) }
    }

    /// `Int(_:)` stops the app on a number past Int, so none may reach it unclamped.
    func testNoFiniteNumberStopsTheApp() throws {
        for value in Self.huge {
            for kind in [ValueKind.number, .duration, .timeOfDay] {
                for unit in ["h", "min", "s", "ms"] { XCTAssertFalse(TodayText.value(value, kind: kind, unit: unit).isEmpty) }
            }
            XCTAssertFalse(TodayText.duration(seconds: value).isEmpty)
            let line = try XCTUnwrap(SparkLine(spark([value, 1, -value], low: [-1e300, value, nil], high: [1e300, value, 3])))
            XCTAssertTrue(line.range.lowerBound.isFinite && line.range.upperBound.isFinite)
            XCTAssertTrue(line.points.allSatisfy { line.range.contains($0.value) })
            XCTAssertFalse(line.day(value).isEmpty)
            let shares = StageBar(Night.Stages(deepS: value, remS: abs(value), lightS: 1, awakeS: abs(value))).parts.map(\.share)
            XCTAssertEqual(shares.reduce(0, +), 1, accuracy: 1e-9)
            XCTAssertTrue(shares.allSatisfy { $0 > 0 && $0 <= 1 })
        }
    }

    func testTheSparklineStopsAtADayWithoutAValue() throws {
        let line = try XCTUnwrap(SparkLine(spark([nil, 5, 7, nil, 6, nil, nil, 8, 9], low: [4, 4, nil, 4, 9, 4, 4, 4, 4], high: [8, 8, 8, 8, 3, 8, 8, 8, 8])))
        XCTAssertEqual(line.points.map(\.id), [1, 2, 4, 7, 8])
        XCTAssertEqual(line.points.map(\.run), [1, 1, 4, 7, 7])
        XCTAssertEqual(line.points.map(\.isAlone), [false, false, true, false, false])
        XCTAssertEqual(line.band.map(\.id), [0, 1, 3, 5, 6, 7, 8], "no band without both bounds, nor upside down")
        XCTAssertEqual(line.band.map(\.run), [0, 0, 3, 5, 5, 5, 5])
        XCTAssertEqual(line.lastIndex, 8)
        XCTAssertTrue(line.range.contains(4) && line.range.contains(9) && line.range.upperBound < 10)
        XCTAssertEqual(line.day(3), "Sat, Jan 2, 2027")
        XCTAssertNil(SparkLine(spark([nil, nil])))
        XCTAssertNil(SparkLine(spark([])))
        let flat = try XCTUnwrap(SparkLine(spark([5])))
        XCTAssertEqual(flat.range, 4 ... 6)
        XCTAssertEqual(flat.lastIndex, 1, "an axis is never empty")
    }

    func testTheStageBar() {
        XCTAssertEqual(StageBar(nil).parts, [])
        XCTAssertEqual(StageBar(Night.Stages(deepS: 0, remS: nil, lightS: -5, awakeS: 0)).parts, [])
        let bar = StageBar(Night.Stages(deepS: 3_600, remS: 0, lightS: 7_200, awakeS: 3_600))
        XCTAssertEqual(bar.parts.map(\.stage), [.deep, .light, .awake])
        XCTAssertEqual(bar.parts.map(\.share), [0.25, 0.5, 0.25])
        XCTAssertEqual(bar.parts.map(\.duration), ["1h", "2h", "1h"])
    }

    private func verdict(_ name: String) throws -> Verdict {
        let page = try XCTUnwrap(TodayPage.parse(try DashboardSectionsTests.fixture(name)), name)
        guard case .verdict(let verdict)? = page.sections.first?.content else { throw XCTSkip("\(name) has no verdict") }
        return verdict
    }

    /// Our own scores where Oura has none (the show switch on): marked "(own)" by the server's label, under it the
    /// vs-usual of their own usual range, and a missing or calibrating one's note. Oura's scores have no note.
    func testOwnScoresShowTheirMarkAndNote() throws {
        let full = try verdict("own_ring_only")
        XCTAssertEqual(full.shownScores.map(\.label), ["Sleep (own)", "Readiness (own)"])
        XCTAssertEqual(full.shownScores.map(\.caption), ["In your usual range", "A little above usual"])
        let early = try verdict("own_calibrating")
        XCTAssertEqual(early.shownScores.map(\.display), ["100", "–"])
        XCTAssertEqual(early.shownScores.map(\.caption), ["No usual range yet", "Calibrating: 4 of 7 nights"])
        XCTAssertEqual(try verdict("own_mixed").shownScores.map(\.caption), ["In your usual range", "No usual range yet · Calibrating"])
        let oura = try verdict("export_only")
        XCTAssertEqual(oura.shownScores.map(\.label), ["Sleep", "Readiness", "Activity"])
        XCTAssertEqual(oura.shownScores.map(\.caption), oura.shownScores.map(\.vsUsual.phrase))
        XCTAssertTrue(try verdict("ring_only").shownScores.isEmpty, "switch off: a ring day has only the sentence")
        // An own ring opens its own metric screen (N9: the server serves a shown own id), as Oura's do.
        let day = try XCTUnwrap(DashboardDay("2026-12-10"))
        for name in ["own_ring_only", "own_calibrating", "own_mixed"] {
            for score in try verdict(name).scores where score.id?.hasPrefix("own.") == true {
                XCTAssertEqual(score.source, "own", "\(name): \(score.label)")
                XCTAssertEqual(score.link(day), MetricRoute(try XCTUnwrap(score.id), end: day).map { .metric($0) }, "\(name): \(score.label)")
                XCTAssertNotNil(score.link(day), "\(name): \(score.label)")
            }
        }
        XCTAssertTrue(try verdict("own_mixed").scores.contains { $0.source == "own" }, "the fixture has an own score")
        XCTAssertTrue(oura.scores.allSatisfy { $0.link(day) != nil })
        let mixed = try verdict("own_ring_only").scores
        XCTAssertEqual(mixed.first { $0.id == "activity.score" }?.link(day), MetricRoute("activity.score", end: day).map { .metric($0) },
                       "Oura's ring next to our own keeps its link")
    }

    /// Every captured page of the server: each section is drawn, or its fallback text is there.
    func testEverySectionOfTheServersPagesShowsSomething() throws {
        var drawn: Set<String> = []
        for name in ["all_kinds", "export_only", "mixed", "null_alert", "own_calibrating", "own_mixed", "own_ring_only", "ring_no_night", "ring_only"] {
            let page = try XCTUnwrap(TodayPage.parse(try DashboardSectionsTests.fixture(name)), name)
            for section in page.sections {
                XCTAssertTrue(section.drawn != nil || !section.fallback.isEmpty, "\(name): \(section.kind)")
                if section.drawn != nil { drawn.insert(section.kind) }
                if case .tiles(let tiles)? = section.drawn {
                    for tile in tiles.items {
                        XCTAssertNotNil(SparkLine(tile.spark), "\(name): \(tile.id)")
                        XCTAssertTrue(tile.spoken.hasPrefix("\(tile.label): \(tile.display). "), tile.spoken)
                        XCTAssertEqual(tile.phrase == "No value for this day", tile.value == nil)
                    }
                }
                if case .verdict(let verdict)? = section.drawn { XCTAssertTrue(verdict.shownScores.allSatisfy { $0.value != nil || $0.note != nil }) }
            }
        }
        XCTAssertEqual(drawn, Set(DashboardSectionsTests.known))
        let bare = try XCTUnwrap(TodayPage.parse(try DashboardSectionsTests.fixture("ring_no_night")))
        XCTAssertEqual(bare.sections.filter { $0.drawn == nil }.map(\.kind).filter { ["night", "tiles"].contains($0) }.sorted(), ["night", "tiles"],
                       "empty ones show their fallback")
        XCTAssertEqual(Set([VsUsual.wellAbove, .above, .within, .below, .wellBelow, .unknown].map(\.phrase)).count, 6)
    }

    func testTheScoreChipsWordsDiffer() {
        XCTAssertEqual(Set([VsUsual.wellAbove, .above, .within, .below, .wellBelow, .unknown].map(\.short)).count, 6)
    }

    /// The page in Today's order, the tags and workouts in one card, the night's span and figures of its own items,
    /// and each ring's metric.
    func testThePageAsTodayDrawsIt() throws {
        let page = try XCTUnwrap(TodayPage.parse(try DashboardSectionsTests.fixture("all_kinds")))
        XCTAssertEqual(page.ordered.map(\.kind), ["verdict", "alerts", "night", "tiles", "week", "tags", "workouts"])
        XCTAssertTrue(page.hasTags)
        XCTAssertNotNil(page.workouts)
        for section in page.sections {
            if case .night(let night)? = section.drawn {
                let span = try XCTUnwrap(night.span)
                XCTAssertTrue(span.hasSuffix(" asleep"), span)
                XCTAssertTrue(span.contains(" – "), span)
                XCTAssertFalse(night.figures.contains { ["night.bedtime", "night.wake_time", "night.total_sleep"].contains($0.id) })
                XCTAssertEqual(night.figures.count, night.items.count - 3)
            }
            if case .verdict(let verdict)? = section.drawn {
                XCTAssertEqual(verdict.scores.map(\.family), [.sleep, .readiness, .activity])
                XCTAssertEqual(verdict.scores.compactMap(\.id), ["sleep.score", "readiness.score", "activity.score"])
                XCTAssertEqual(verdict.scores[0].link(page.day), MetricRoute("sleep.score", end: page.day).map { .metric($0) })
            }
        }
    }
}
