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

    private func page(_ sections: String) throws -> TodayPage {
        try XCTUnwrap(TodayPage.parse(Array("{\"contract\": 1, \"day\": \"2026-12-10\", \"sections\": [\(sections)]}".utf8)))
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
                same(verdict.scores.map(\.display), "scores", "display")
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
        XCTAssertEqual(names, ["all_kinds", "empty", "export_only", "mixed", "null_alert", "ring_no_night", "ring_only"])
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
        let p = try page("""
        {"kind": "hologram", "fallback": "Something new.", "items": [1, 2], "sentence": 4},
        {"kind": "week", "fallback": "A week.", "week_start": "2026-12-04", "week_end": "2026-12-10", "headline": "A week.", "sentences": []}
        """)
        XCTAssertEqual(p.sections.map(\.kind), ["hologram", "week"])
        XCTAssertEqual(p.sections[0].fallback, "Something new.")
        XCTAssertNil(p.sections[0].content)
        XCTAssertNotNil(p.sections[1].content)
    }

    func testUnknownFieldsAreIgnoredAndUnknownWordsRead() throws {
        let item = "{\"id\": \"x\", \"label\": \"X\", \"display\": \"3 x\", \"value\": 3, \"unit\": \"x\", \"value_kind\": \"spectrum\", \"new\": {\"a\": [1]}}"
        let score = "{\"kind\": \"sleep\", \"label\": \"Sleep\", \"display\": \"80\", \"vs_usual\": \"sideways\", \"new\": null}"
        let p = try page("""
        {"kind": "night", "fallback": "f", "items": [\(item)], "new": 1},
        {"kind": "verdict", "fallback": "f", "sentence": "s", "scores": [\(score)], "new": []}
        """)
        guard case .night(let night)? = p.sections[0].content, case .verdict(let verdict)? = p.sections[1].content
        else { return XCTFail("\(p.sections)") }
        XCTAssertEqual(night.items.map(\.valueKind), [.number])
        XCTAssertEqual(night.items.map(\.value), [3])
        XCTAssertEqual(verdict.scores.map(\.vsUsual), [.unknown])
    }

    /// A known section the app cannot read does not take the page with it.
    func testASectionThatDoesNotReadIsItsFallbackText() throws {
        let p = try page("""
        {"kind": "tiles", "fallback": "HRV 50 ms", "items": [{"id": "night.average_hrv", "label": 5}]},
        {"kind": "week", "fallback": "A week."}, {"kind": "tags", "fallback": 7}, {"fallback": "no kind"}, "text", null, 3,
        {"kind": "workouts", "fallback": "Workouts: Run", "items": []}
        """)
        XCTAssertEqual(p.sections.map(\.kind), ["tiles", "week", "tags", "workouts"])
        XCTAssertEqual(p.sections.map(\.fallback), ["HRV 50 ms", "A week.", "", "Workouts: Run"])
        XCTAssertEqual(p.sections.map { $0.content == nil }, [true, true, true, false])
    }

    func testThePageNeedsOnlyItsContractDayAndSections() throws {
        let bare = try page("")
        XCTAssertEqual(bare.sections, [])
        XCTAssertNil(bare.prevDay)
        XCTAssertNil(bare.freshness)
        func parse(_ text: String) -> TodayPage? { TodayPage.parse(Array(text.utf8)) }
        let odd = parse("{\"contract\": 1, \"day\": \"2026-12-10\", \"prev_day\": \"../x\", \"next_day\": 4, \"freshness\": [], \"sections\": []}")
        XCTAssertNotNil(odd)
        XCTAssertNil(odd?.prevDay, "a day that is not one is not offered")
        XCTAssertNil(odd?.nextDay)
        for bad in ["{\"contract\": 2, \"day\": \"2026-12-10\", \"sections\": []}", "{\"day\": \"2026-12-10\", \"sections\": []}",
                    "{\"contract\": 1, \"sections\": []}", "{\"contract\": 1, \"day\": \"2026-12-10\"}", "[]", ""] {
            XCTAssertNil(parse(bad), bad)
        }
    }
}
