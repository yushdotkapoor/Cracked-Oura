// The decoder against the server's captured answers (backend/tests/fixtures/app_v1), compared with the raw JSON, and
// its tolerance: a section the app cannot read is its fallback text, and the others stay.

import Foundation
import XCTest
@testable import OuraRing

final class DashboardSectionsTests: XCTestCase {
    /// <repo>/backend/tests/fixtures/app_v1, from this file's path (as `CrossCheck.repo`). Skips only without the
    /// backend tree (a copy of ios/ alone, the simulator); a backend without the fixtures fails.
    static func fixtures() throws -> URL {
        let backend = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("backend")
        guard FileManager.default.fileExists(atPath: backend.path) else {
            throw XCTSkip("no backend tree beside ios/: the server's captured answers are not here (\(backend.path))")
        }
        return backend.appendingPathComponent("tests/fixtures/app_v1")
    }

    static func fixture(_ name: String) throws -> [UInt8] {
        [UInt8](try Data(contentsOf: try fixtures().appendingPathComponent(name + ".captured.json")))
    }

    static let known = ["verdict", "night", "tiles", "alerts", "week", "tags", "workouts"]

    private static let verdict = "{\"kind\": \"verdict\", \"fallback\": \"v\"}"

    /// The sections as they read in a page, which also has the verdict it needs.
    private func sections(_ sections: String) throws -> [TodaySection] {
        let body = "{\"contract\": 1, \"day\": \"2026-12-10\", \"sections\": [\(sections), \(Self.verdict)]}"
        return try XCTUnwrap(TodayPage.parse(Array(body.utf8))).sections.dropLast()
    }

    /// A decoded page shows exactly what its JSON says: every section typed, with every item's label and display.
    static func check(_ body: [UInt8], _ name: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let page = try XCTUnwrap(TodayPage.parse(body), name, file: file, line: line)
        let raw = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(body)) as? [String: Any])
        XCTAssertEqual(page.day.text, raw["day"] as? String, name, file: file, line: line)
        XCTAssertEqual(page.prevDay?.text, raw["prev_day"] as? String, name, file: file, line: line)
        XCTAssertEqual(page.nextDay?.text, raw["next_day"] as? String, name, file: file, line: line)
        let freshness = raw["freshness"] as? [String: Any]
        XCTAssertNotNil(page.freshness, name, file: file, line: line)
        XCTAssertEqual(page.freshness?.text, freshness?["text"] as? String, name, file: file, line: line)
        XCTAssertEqual(page.freshness?.lastUploadAtMs, (freshness?["last_upload_at_ms"] as? NSNumber)?.uint64Value, name, file: file, line: line)
        let sections = try XCTUnwrap(raw["sections"] as? [[String: Any]])
        XCTAssertEqual(page.sections.map(\.kind), sections.compactMap { $0["kind"] as? String }, name, file: file, line: line)
        for (section, json) in zip(page.sections, sections) {
            let at = "\(name) \(section.kind)"
            XCTAssertEqual(section.fallback, json["fallback"] as? String, at, file: file, line: line)
            guard known.contains(section.kind) else {
                XCTAssertNil(section.content, at, file: file, line: line)
                continue
            }
            func rows(_ key: String) -> [[String: Any]] { json[key] as? [[String: Any]] ?? [] }
            func same(_ shown: [String], _ key: String, _ field: String) {
                XCTAssertEqual(shown, rows(key).compactMap { $0[field] as? String }, "\(at) \(field)", file: file, line: line)
            }
            func sameValues(_ shown: [Double?], _ key: String) {
                XCTAssertEqual(shown, rows(key).map { ($0["value"] as? NSNumber)?.doubleValue }, at, file: file, line: line)
            }
            func sameKinds(_ shown: [ValueKind], _ values: [Double?], _ key: String) {
                same(shown.map(\.rawValue), key, "value_kind")
                for case (.timeOfDay, let hours?) in zip(shown, values) {
                    XCTAssertTrue(hours >= 0 && hours < 24, "\(at): \(hours) is not hours after midnight", file: file, line: line)
                }
            }
            switch try XCTUnwrap(section.content, "\(at) did not decode", file: file, line: line) {
            case .verdict(let verdict):
                XCTAssertEqual(verdict.sentence, json["sentence"] as? String, at, file: file, line: line)
                same(verdict.scores.map(\.label), "scores", "label")
                same(verdict.scores.map(\.display), "scores", "display")
                same(verdict.scores.compactMap(\.note), "scores", "note")
                same(verdict.scores.map(\.vsUsual.rawValue), "scores", "vs_usual")
                sameValues(verdict.scores.map(\.value), "scores")
                XCTAssertEqual(verdict.resilience?.label, (json["resilience"] as? [String: Any])?["label"] as? String, at, file: file, line: line)
            case .night(let night):
                XCTAssertEqual(night.bedtimeStart, json["bedtime_start"] as? String, at, file: file, line: line)
                XCTAssertEqual(night.bedtimeEnd, json["bedtime_end"] as? String, at, file: file, line: line)
                let stages = json["stages"] as? [String: Any]
                XCTAssertEqual(night.stages == nil, stages == nil, at, file: file, line: line)
                XCTAssertEqual([night.stages?.deepS, night.stages?.remS, night.stages?.lightS, night.stages?.awakeS],
                               ["deep_s", "rem_s", "light_s", "awake_s"].map { (stages?[$0] as? NSNumber)?.doubleValue }, at, file: file, line: line)
                same(night.items.map(\.display), "items", "display")
                sameValues(night.items.map(\.value), "items")
                sameKinds(night.items.map(\.valueKind), night.items.map(\.value), "items")
            case .tiles(let tiles):
                same(tiles.items.map(\.label), "items", "label")
                same(tiles.items.map(\.display), "items", "display")
                same(tiles.items.map(\.sentence), "items", "sentence")
                same(tiles.items.map(\.vsUsual.rawValue), "items", "vs_usual")
                same(tiles.items.compactMap(\.usual), "items", "usual")
                same(tiles.items.compactMap(\.note), "items", "note")
                sameValues(tiles.items.map(\.value), "items")
                sameKinds(tiles.items.map(\.valueKind), tiles.items.map(\.value), "items")
                for (tile, row) in zip(tiles.items, rows("items")) {
                    let spark = row["spark"] as? [String: Any]
                    XCTAssertEqual([tile.spark.v, tile.spark.low, tile.spark.high],
                                   ["v", "low", "high"].map { (spark?[$0] as? [Any] ?? []).map { ($0 as? NSNumber)?.doubleValue } },
                                   at, file: file, line: line)
                }
            case .alerts(let alerts):
                same(alerts.items.map(\.display), "items", "display")
                same(alerts.items.compactMap(\.usual), "items", "usual")
                same(alerts.items.map(\.direction), "items", "direction")
                XCTAssertEqual(alerts.event?.title, (json["event"] as? [String: Any])?["title"] as? String, at, file: file, line: line)
            case .week(let week):
                XCTAssertEqual(week.headline, json["headline"] as? String, at, file: file, line: line)
                XCTAssertEqual(week.sentences, json["sentences"] as? [String], at, file: file, line: line)
            case .tags(let tags):
                same(tags.nightTags.map(\.label), "night_tags", "label")
                same(tags.tags.map(\.time), "tags", "time")
            case .workouts(let workouts):
                same(workouts.items.map(\.label), "items", "label")
                same(workouts.items.map(\.display), "items", "display")
            }
        }
    }

    func testEveryCapturedPageDecodes() throws {
        let folder = try Self.fixtures()
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".captured.json") }
            .map { String($0.dropLast(".captured.json".count)) }.sorted()
        XCTAssertEqual(names, ["all_kinds", "empty", "export_only", "mixed", "null_alert", "own_calibrating", "own_mixed", "own_ring_only",
                               "ring_no_night", "ring_only"])
        for name in names where name != "empty" { try Self.check(try Self.fixture(name), name) }
        XCTAssertEqual(DashboardClient.answer(status: 404, body: try Self.fixture("empty")), .noData)
        let all = try XCTUnwrap(TodayPage.parse(try Self.fixture("all_kinds")))
        XCTAssertEqual(all.sections.map(\.kind), Self.known)
        // The shapes the app must bear: no tiles, no night, an alert without its usual value.
        let bare = try XCTUnwrap(TodayPage.parse(try Self.fixture("ring_no_night")))
        XCTAssertTrue(bare.sections.contains { $0.content == .tiles(Tiles(items: [])) && $0.fallback == "No key metrics for this day." })
        XCTAssertTrue(bare.sections.contains { $0.content == .night(Night(bedtimeStart: nil, bedtimeEnd: nil, stages: nil, items: [])) })
        let alert = try XCTUnwrap(TodayPage.parse(try Self.fixture("null_alert"))).sections.compactMap { section -> Alerts? in
            if case .alerts(let alerts)? = section.content { return alerts }
            return nil
        }
        XCTAssertEqual(alert.first?.items.map(\.usual), [nil])
    }

    /// Each wording case's tile and score words are ones the app knows.
    func testEveryPlaceOfTheWordingCasesIsKnown() throws {
        let data = try Data(contentsOf: try Self.fixtures().appendingPathComponent("wording_cases.json"))
        let cases = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let places = try XCTUnwrap(cases["vs_usual"] as? [[String: Any]]).compactMap { $0["expect"] as? String }
        XCTAssertFalse(places.isEmpty)
        for place in places { XCTAssertNotNil(VsUsual(rawValue: place), place) }
    }

    func testAnUnknownKindIsItsFallbackText() throws {
        let p = try sections("""
        {"kind": "hologram", "fallback": "Something new.", "items": [1, 2], "sentence": 4},
        {"kind": "week", "fallback": "A week.", "week_start": "2026-12-04", "week_end": "2026-12-10", "headline": "A week.", "sentences": []}
        """)
        XCTAssertEqual(p.map(\.kind), ["hologram", "week"])
        XCTAssertEqual(p[0].fallback, "Something new.")
        XCTAssertNil(p[0].content)
        XCTAssertNotNil(p[1].content)
    }

    func testUnknownFieldsAreIgnoredAndUnknownWordsRead() throws {
        let item = "{\"id\": \"x\", \"label\": \"X\", \"display\": \"3 x\", \"value\": 3, \"unit\": \"x\", \"value_kind\": \"spectrum\", \"new\": {\"a\": [1]}}"
        let score = "{\"kind\": \"sleep\", \"label\": \"Sleep\", \"display\": \"80\", \"vs_usual\": \"sideways\", \"new\": null}"
        let p = try sections("""
        {"kind": "night", "fallback": "f", "items": [\(item)], "new": 1},
        {"kind": "verdict", "fallback": "f", "sentence": "s", "scores": [\(score)], "new": []}
        """)
        guard case .night(let night)? = p[0].content, case .verdict(let verdict)? = p[1].content
        else { return XCTFail("\(p)") }
        XCTAssertEqual(night.items.map(\.valueKind), [.number])
        XCTAssertEqual(night.items.map(\.value), [3])
        XCTAssertEqual(verdict.scores.map(\.vsUsual), [.unknown])
    }

    /// A known section the app cannot read does not take the page with it.
    func testASectionThatDoesNotReadIsItsFallbackText() throws {
        let p = try sections("""
        {"kind": "tiles", "fallback": "HRV 50 ms", "items": [{"id": "night.average_hrv", "label": 5}]},
        {"kind": "week", "fallback": "A week."}, {"kind": "tags", "fallback": 7}, {"fallback": "no kind"}, "text", null, 3,
        {"kind": "workouts", "fallback": "Workouts: Run", "items": []}
        """)
        XCTAssertEqual(p.map(\.kind), ["tiles", "week", "tags", "workouts"])
        XCTAssertEqual(p.map(\.fallback), ["HRV 50 ms", "A week.", "", "Workouts: Run"])
        XCTAssertEqual(p.map { $0.content == nil }, [true, true, true, false])
    }

    // MARK: Hostile values

    private static func tile(value: String = "50", kind: String = "number", start: String = "2026-12-08", end: String = "2026-12-10",
                             v: String = "[1, null, 3]", low: String = "[0, 0, 0]", high: String = "[4, 4, 4]") -> String {
        """
        {"kind": "tiles", "fallback": "f", "items": [{"id": "x", "label": "X", "display": "x", "value": \(value), "value_kind": "\(kind)",
         "vs_usual": "within", "sentence": "s", "spark": {"start": "\(start)", "end": "\(end)", "v": \(v), "low": \(low), "high": \(high)}}]}
        """
    }

    private static func night(value: String = "7", kind: String = "number", stages: String = "null", start: String = "2026-12-09T23:59:59",
                              end: String = "2026-12-10T00:00:00") -> String {
        """
        {"kind": "night", "fallback": "f", "bedtime_start": "\(start)", "bedtime_end": "\(end)", "stages": \(stages),
         "items": [{"id": "x", "label": "X", "display": "x", "value": \(value), "value_kind": "\(kind)"}]}
        """
    }

    private static func verdict(_ field: String, _ value: String) -> String {
        """
        {"kind": "verdict", "fallback": "f", "sentence": "s",
         "scores": [{"kind": "sleep", "label": "Sleep", "display": "80", "vs_usual": "within", "\(field)": \(value)}]}
        """
    }

    private static func event(_ start: String, _ end: String) -> String {
        """
        {"kind": "alerts", "fallback": "f", "event": {"kind": "k", "title": "t", "start": "\(start)", "end": "\(end)", "summary": "s"}, "items": []}
        """
    }

    private static func week(_ start: String, _ end: String) -> String {
        """
        {"kind": "week", "fallback": "f", "week_start": "\(start)", "week_end": "\(end)", "headline": "h", "sentences": []}
        """
    }

    /// Each section is its fallback text, and the one after it is still read.
    private func fallsBack(_ sections: [String], file: StaticString = #filePath, line: UInt = #line) throws {
        for section in sections {
            let p = try self.sections(section + ", {\"kind\": \"workouts\", \"fallback\": \"w\", \"items\": []}")
            XCTAssertEqual(p.map(\.fallback), ["f", "w"], file: file, line: line)
            XCTAssertEqual(p.map { $0.content == nil }, [true, false], section, file: file, line: line)
        }
    }

    /// What the hostile cases change is readable as it stands, also at its limits.
    func testTheValuesAtTheLimitsAreDrawn() throws {
        for section in [Self.tile(), Self.tile(value: "null"), Self.tile(value: "0", kind: "time_of_day"), Self.tile(v: "[]", low: "[]", high: "[]"),
                        Self.tile(value: "-3.5"), Self.night(), Self.night(value: "23.9999", kind: "time_of_day"), Self.night(value: "24"),
                        Self.night(stages: "{\"deep_s\": 1}"), Self.verdict("value", "80"), Self.event("2026-12-09", "2026-12-10"),
                        Self.week("2026-12-04", "2026-12-10")] {
            XCTAssertNotNil(try sections(section).first?.content, section)
        }
    }

    func testANumberThatIsNotFiniteIsTheFallback() throws {
        for huge in ["1e999", "-1e999"] {
            try fallsBack([Self.tile(value: huge), Self.tile(v: "[1, \(huge), 3]"), Self.tile(low: "[0, 0, \(huge)]"), Self.tile(high: "[\(huge), 4, 4]"),
                           Self.night(value: huge)] + ["deep_s", "rem_s", "light_s", "awake_s"].map { Self.night(stages: "{\"\($0)\": \(huge)}") }
                          + ["value", "baseline", "low", "high"].map { Self.verdict($0, huge) })
        }
        // Not JSON: no page, and no crash.
        for word in ["NaN", "Infinity", "-Infinity"] {
            XCTAssertNil(TodayPage.parse(Array("{\"contract\": 1, \"day\": \"2026-12-10\", \"sections\": [\(Self.tile(value: word)), \(Self.verdict)]}".utf8)))
        }
    }

    /// The same, for a decoder that reads such a number instead of refusing it.
    func testADecodedNumberThatIsNotFiniteCannotBeDrawn() {
        for odd in [Double.nan, .infinity, -.infinity] {
            func score(_ v: Double?, _ b: Double?, _ l: Double?, _ h: Double?) -> TodaySection.Content {
                .verdict(Verdict(sentence: "", scores: [.init(kind: "", label: "", display: "", value: v, baseline: b, low: l, high: h, vsUsual: .within, good: nil, note: nil)],
                                 resilience: nil))
            }
            func night(_ value: Double?, _ kind: ValueKind, _ s: [Double?]) -> TodaySection.Content {
                .night(Night(bedtimeStart: nil, bedtimeEnd: nil, stages: .init(deepS: s[0], remS: s[1], lightS: s[2], awakeS: s[3]),
                             items: [DashboardItem(id: "", label: "", display: "", value: value, unit: nil, valueKind: kind)]))
            }
            func tile(_ value: Double?, _ v: Double?, _ low: Double?, _ high: Double?) -> TodaySection.Content {
                .tiles(Tiles(items: [.init(id: "", label: "", display: "", value: value, unit: nil, valueKind: .number, vsUsual: .within, sentence: "",
                                           diff: nil, usual: nil, good: nil, note: nil,
                                           spark: .init(start: "2026-12-10", end: "2026-12-10", v: [v], low: [low], high: [high]))]))
            }
            for good in [score(nil, 1, 1, 1), night(1, .number, [1, nil, 1, 1]), tile(1, nil, 1, 1)] { XCTAssertTrue(good.isDrawable) }
            for bad in [score(odd, 1, 1, 1), score(1, odd, 1, 1), score(1, 1, odd, 1), score(1, 1, 1, odd),
                        night(odd, .number, [1, 1, 1, 1]), night(odd, .timeOfDay, [1, 1, 1, 1]), night(1, .number, [odd, 1, 1, 1]),
                        night(1, .number, [1, odd, 1, 1]), night(1, .number, [1, 1, odd, 1]), night(1, .number, [1, 1, 1, odd]),
                        tile(odd, 1, 1, 1), tile(1, odd, 1, 1), tile(1, 1, odd, 1), tile(1, 1, 1, odd)] {
                XCTAssertFalse(bad.isDrawable, "\(bad)")
            }
        }
    }

    func testAClockTimeOutsideTheDayIsTheFallback() throws {
        try fallsBack(["24", "-0.01", "1e300"].flatMap { [Self.tile(value: $0, kind: "time_of_day"), Self.night(value: $0, kind: "time_of_day")] })
    }

    func testASparklineOfUnequalSeriesIsTheFallback() throws {
        try fallsBack([Self.tile(v: "[1, 2]"), Self.tile(v: "[]"), Self.tile(low: "[0, 0]"), Self.tile(high: "[4, 4, 4, 4]"),
                       Self.tile(low: "[]", high: "[]")])
    }

    func testAStartOrEndThatDoesNotParseIsTheFallback() throws {
        for bad in ["", "latest", "2026-02-30", "2026-13-01", "10 Dec", "2026-12-10T00:00:00"] {
            try fallsBack([Self.tile(start: bad), Self.tile(end: bad), Self.event(bad, "2026-12-10"), Self.event("2026-12-10", bad),
                           Self.week(bad, "2026-12-10"), Self.week("2026-12-10", bad)])
        }
        for bad in ["", "2026-12-10", "2026-12-10 00:00:00", "2026-02-30T00:00:00", "2026-12-10T24:00:00", "2026-12-10T00:60:00", "2026-12-10T00:00:60",
                    "2026-12-10T00:00", "2026-12-10T00:00:0", "2026-12-10T+1:00:00", "2026-12-10T00:00:00T", "2026-12-10T00:00:00Z"] {
            try fallsBack([Self.night(start: bad), Self.night(end: bad)])
        }
    }

    /// Audit m2: a page also needs its verdict, as text at least.
    func testThePageNeedsOnlyItsContractDayAndVerdict() throws {
        func parse(_ text: String) -> TodayPage? { TodayPage.parse(Array(text.utf8)) }
        let bare = try XCTUnwrap(parse("{\"contract\": 1, \"day\": \"2026-12-10\", \"sections\": [\(Self.verdict)]}"))
        XCTAssertEqual(bare.sections.map(\.fallback), ["v"])
        XCTAssertNil(bare.prevDay)
        XCTAssertNil(bare.freshness)
        let odd = parse("{\"contract\": 1, \"day\": \"2026-12-10\", \"prev_day\": \"../x\", \"next_day\": 4, \"freshness\": [], \"sections\": [\(Self.verdict)]}")
        XCTAssertNotNil(odd)
        XCTAssertNil(odd?.prevDay, "a day that is not one is not offered")
        XCTAssertNil(odd?.nextDay)
        for bad in ["{\"contract\": 2, \"day\": \"2026-12-10\", \"sections\": [\(Self.verdict)]}", "{\"day\": \"2026-12-10\", \"sections\": [\(Self.verdict)]}",
                    "{\"contract\": 1, \"sections\": [\(Self.verdict)]}", "{\"contract\": 1, \"day\": \"2026-12-10\"}", "[]", ""]
            + ["", "{\"kind\": \"week\", \"fallback\": \"A week.\"}", "{\"kind\": \"verdict\"}", "{\"kind\": \"verdict\", \"fallback\": \"\"}", "{\"fallback\": \"v\"}"]
            .map({ "{\"contract\": 1, \"day\": \"2026-12-10\", \"sections\": [\($0)]}" }) {
            XCTAssertNil(parse(bad), bad)
        }
    }
}
