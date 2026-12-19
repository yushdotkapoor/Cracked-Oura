// Release 2's answers: the decoders against the server's 16 captured bodies (backend/tests/fixtures/app_v1/release2),
// compared with the raw JSON; the requests' exact paths; what each error answer means; and the bodies refused.

import Foundation
import XCTest
@testable import OuraRing
import RingCore

final class DashboardDetailPagesTests: XCTestCase {
    static let databases = ["export_only", "ring_only", "mixed"]

    static func fixture(_ name: String) throws -> [UInt8] {
        [UInt8](try Data(contentsOf: try DashboardSectionsTests.fixtures().appendingPathComponent("release2/" + name + ".captured.json")))
    }

    static func raw(_ body: [UInt8]) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(body)) as? [String: Any])
    }

    /// The path a body answers, as the app asks for the latest.
    static func path(_ endpoint: String, _ body: [UInt8]) throws -> DashboardPath {
        switch endpoint {
        case "night": return .night(.latest, session: nil)
        case "metric":
            let json = try raw(body)
            return .metric(try XCTUnwrap(MetricID(json["id"] as? String ?? "")), end: .latest,
                           days: try XCTUnwrap(MetricDays(rawValue: json["days"] as? Int ?? 0)))
        case "week": return .week(end: .latest)
        default: return .metrics
        }
    }

    func testEveryRelease2FixtureDecodes() throws {
        var count = 0
        for endpoint in ["night", "metric", "week", "metrics"] {
            let empty = try Self.fixture(endpoint + "_empty")
            XCTAssertEqual(DashboardClient.fetched(status: 404, body: empty), .noData, endpoint)
            count += 1
            for database in Self.databases {
                let name = endpoint + "_" + database
                let body = try Self.fixture(name)
                let parsed = try XCTUnwrap(DetailBody.parse(body, for: try Self.path(endpoint, body)), name)
                try Self.compare(parsed, with: try Self.raw(body), name)
                count += 1
            }
        }
        XCTAssertEqual(count, 16)
    }

    /// Our own score's page (N9): the shared shape, decoded whole.
    func testTheOwnMetricFixtureDecodes() throws {
        let name = "metric_own_ring_only"
        let body = try Self.fixture(name)
        let parsed = try XCTUnwrap(DetailBody.parse(body, for: try Self.path("metric", body)), name)
        try Self.compare(parsed, with: try Self.raw(body), name)
        guard case .metric(let page) = parsed else { return XCTFail(name) }
        XCTAssertEqual(page.id.text, "own.readiness_score")
        XCTAssertEqual(page.contributors.map(\.label).last, "Previous night")
    }

    /// What was decoded is all there was: counts and values against the raw JSON.
    static func compare(_ parsed: DetailBody, with json: [String: Any], _ name: String) throws {
        func list(_ value: Any?) -> [Any] { value as? [Any] ?? [] }
        func object(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }
        switch parsed {
        case .night(let page):
            let session = object(json["session"])
            XCTAssertEqual(page.day.text, json["day"] as? String, name)
            XCTAssertEqual(page.sessions.count, list(json["sessions"]).count, name)
            XCTAssertEqual(page.session.totals.map(\.id), list(session["totals"]).map { object($0)["id"] as? String ?? "" }, name)
            XCTAssertEqual(page.session.totals.map(\.display), list(session["totals"]).map { object($0)["display"] as? String ?? "" }, name)
            XCTAssertEqual(page.session.heartRate?.t.count, (session["heart_rate"] as? [String: Any]).map { list($0["t"]).count }, name)
            XCTAssertEqual(page.session.hrv?.v.count, (session["hrv"] as? [String: Any]).map { list($0["v"]).count }, name)
            XCTAssertEqual(page.session.stages?.stage.count, (session["stages"] as? [String: Any]).map { list($0["stage"]).count }, name)
            XCTAssertEqual(page.session.score?.display, (session["score"] as? [String: Any])?["display"] as? String, name)
            XCTAssertEqual(page.schedule.map(\.item.id), list(json["schedule"]).map { object($0)["id"] as? String ?? "" }, name)
            XCTAssertEqual(page.schedule.map(\.series.v.count), list(json["schedule"]).map { list(object(object($0)["series"])["v"]).count }, name)
        case .metric(let page):
            XCTAssertEqual(page.id.text, json["id"] as? String, name)
            XCTAssertEqual(page.current.display, object(json["current"])["display"] as? String, name)
            XCTAssertEqual(page.series.v.count, page.days.rawValue, name)
            let stats = object(json["stats"])
            XCTAssertEqual(page.stats.count, stats["count"] as? Int, name)
            XCTAssertEqual(page.stats.best?.display, (stats["best"] as? [String: Any])?["display"] as? String, name)
            XCTAssertEqual(page.stats.worst?.display, (stats["worst"] as? [String: Any])?["display"] as? String, name)
            XCTAssertEqual(page.stats.average?.display, (stats["average"] as? [String: Any])?["display"] as? String, name)
            XCTAssertEqual(page.contributors.map(\.label), list(json["contributors"]).map { object($0)["label"] as? String ?? "" }, name)
            XCTAssertEqual(page.contributors.map(\.value), list(json["contributors"]).map { (object($0)["value"] as? NSNumber)?.doubleValue }, name)
        case .week(let page):
            XCTAssertEqual(page.headline, json["headline"] as? String, name)
            XCTAssertEqual(page.sentences.count, list(json["sentences"]).count, name)
            XCTAssertEqual(page.highlights.count, list(json["highlights"]).count, name)
            XCTAssertEqual(page.events.count, list(json["events"]).count, name)
            XCTAssertEqual(page.anomalies.map(\.display), list(json["anomalies"]).map { object($0)["display"] as? String ?? "" }, name)
            XCTAssertEqual(page.prevWeekEnd?.text, json["prev_week_end"] as? String, name)
        case .metrics(let page):
            XCTAssertEqual(page.groups.map(\.label), list(json["groups"]).map { object($0)["label"] as? String ?? "" }, name)
            XCTAssertEqual(page.groups.map(\.metrics.count), list(json["groups"]).map { list(object($0)["metrics"]).count }, name)
        }
    }

    /// The 0–100 value of each contributor, which the bars draw.
    func testTheContributorValuesDecode() throws {
        let body = try Self.fixture("metric_export_only")
        guard case .metric(let page)? = DetailBody.parse(body, for: try Self.path("metric", body)) else { return XCTFail("the metric") }
        XCTAssertEqual(page.contributors.map(\.label), ["Deep sleep", "Efficiency", "Latency", "REM sleep", "Restfulness", "Timing", "Total sleep"])
        XCTAssertEqual(page.contributors.map(\.value), [100, 85, 100, 87, 66, 97, 100])
        XCTAssertEqual(page.contributors.map(\.display), ["100", "85", "100", "87", "66", "97", "100"])
        var json = try Self.raw(body)
        json["contributors"] = [["label": "Timing", "value": NSNull(), "display": "–"], ["label": "Latency", "display": "–"]]
        let missing = Array(try JSONSerialization.data(withJSONObject: json))
        guard case .metric(let without)? = DetailBody.parse(missing, for: try Self.path("metric", body)) else { return XCTFail("null and absent") }
        XCTAssertEqual(without.contributors.map(\.value), [nil, nil])
    }

    func testTheFixturesCoverWhatTheScreensBranchOn() throws {
        func night(_ database: String) throws -> NightPage {
            guard case .night(let page)? = DetailBody.parse(try Self.fixture("night_" + database), for: .night(.latest, session: nil))
            else { throw XCTSkip("unreadable") }
            return page
        }
        XCTAssertNotNil(try night("export_only").session.stages, "an export night has stages")
        XCTAssertNil(try night("ring_only").session.stages, "a ring night has none")
        XCTAssertEqual(try night("ring_only").session.source, "ring")
        XCTAssertTrue(try night("ring_only").session.heartRate?.v.contains(nil) == true, "a gap")
    }

    // MARK: The requests

    func testEachPathIsExact() throws {
        let day = try XCTUnwrap(DashboardDay("2026-12-10")), hrv = try XCTUnwrap(MetricID("night.average_hrv"))
        let cases: [(DashboardPath, String, String)] = [
            (.today(.latest), "/api/app/v1/today?day=latest", "today"),
            (.night(.latest, session: nil), "/api/app/v1/night/latest", "night"),
            (.night(day, session: 2), "/api/app/v1/night/2026-12-10?session=2", "night"),
            (.night(day, session: 20), "/api/app/v1/night/2026-12-10", "night"),
            (.night(day, session: -1), "/api/app/v1/night/2026-12-10", "night"),
            (.metric(hrv, end: day, days: .ninety), "/api/app/v1/metric/night.average_hrv?end=2026-12-10&days=90", "metric"),
            (.metric(hrv, end: .latest, days: .year), "/api/app/v1/metric/night.average_hrv?end=latest&days=365", "metric"),
            (.week(end: day), "/api/app/v1/week?week_end=2026-12-10", "week"),
            (.metrics, "/api/app/v1/metrics", "metrics"),
        ]
        for (path, target, name) in cases {
            XCTAssertEqual(path.target, target)
            XCTAssertEqual(path.name, name)
        }
        XCTAssertEqual(MetricDays.allCases.map(\.rawValue), [30, 90, 365])
        XCTAssertEqual(MetricDays.allCases.map(\.title), ["30 days", "90 days", "1 year"])
    }

    /// Nothing the server names can change a URL: an id is small letters, digits and `_` in parts joined by dots.
    func testOnlyACatalogueShapedIdIsAMetric() {
        for good in ["sleep.score", "night.average_hrv", "readiness.temperature_deviation", "a.b.c", "x1.y_2"] {
            XCTAssertNotNil(MetricID(good), good)
        }
        for bad in ["", "sleep", "sleep.", ".score", "sleep..score", "Sleep.score", "sleep.score?days=1", "sleep/score", "../metrics",
                    "sleep.score ", "sleep.sco%72e", "sleep.scöre", "/", "sleep.sco/re", "night.a/../b", "sleep./score", String(repeating: "a.", count: 32) + "aa"] {
            XCTAssertNil(MetricID(bad), bad)
        }
        XCTAssertNil(MetricRoute("night.total sleep", end: .latest))
    }

    func testTheRequestCarriesTheTokenAndLogsNoDayOrId() async throws {
        let transport = ScriptedTransport([json(200, "{}")]), log = RecordingLog()
        let client = DashboardClient(address: testAddress, token: testDashboardToken, transport: transport, log: log)
        let answer = await client.fetch(.metric(try XCTUnwrap(MetricID("night.average_hrv")), end: try XCTUnwrap(DashboardDay("2026-12-10")), days: .thirty))
        XCTAssertEqual(answer, .body(Array("{}".utf8)))
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.url.path, "/api/app/v1/metric/night.average_hrv")
        XCTAssertEqual(request.url.query, "end=2026-12-10&days=30")
        XCTAssertEqual(request.headers["Authorization"], "Bearer " + testDashboardTokenText)
        XCTAssertEqual(request.maxAnswerBytes, DashboardClient.maxBytes)
        XCTAssertEqual(log.lines, ["[dashboard] metric: status 200, 2 bytes"])
        XCTAssertFalse(log.text.contains("2026") || log.text.contains("hrv") || log.text.contains(testDashboardTokenText))
    }

    /// Every answer of the contract, and the transport's failures.
    func testEachAnswerIsAFetch() async throws {
        func code(_ status: Int, _ code: String) -> ScriptedTransport.Answer { errorBody(status, code) }
        let cases: [(ScriptedTransport.Answer, DashboardFetch)] = [
            (code(404, "no_data"), .noData), (code(401, "bad_token"), .refused), (code(403, "scope"), .needsUpdate),
            (code(404, "not_found"), .needsUpdate), (code(400, "bad_query"), .failed), (code(400, "bad_day"), .failed),
            (code(500, "internal"), .failed), (code(404, "other"), .failed), (json(503, "busy"), .failed),
            (.failure(.network), .unreachable), (.failure(.timeout), .unreachable), (.failure(.tooLarge), .failed),
        ]
        for (answer, expected) in cases {
            let client = DashboardClient(address: testAddress, token: testDashboardToken, transport: ScriptedTransport([answer]), log: RecordingLog())
            let fetched = await client.fetch(.metrics)
            XCTAssertEqual(fetched, expected, "\(answer)")
        }
        let over = Array(repeating: UInt8(ascii: " "), count: DashboardClient.maxBytes + 1)
        XCTAssertEqual(DashboardClient.fetched(status: 200, body: over), .failed)
    }

    // MARK: The bodies refused

    func testABodyForAnotherRequestOrUndrawableIsNoPage() throws {
        let night = try Self.fixture("night_export_only"), metric = try Self.fixture("metric_export_only"), week = try Self.fixture("week_export_only")
        let other = try XCTUnwrap(DashboardDay("2020-01-01"))
        XCTAssertNil(DetailBody.parse(night, for: .night(other, session: nil)), "another day")
        XCTAssertNil(DetailBody.parse(night, for: .night(.latest, session: 1)), "another session")
        XCTAssertNotNil(DetailBody.parse(night, for: .night(.latest, session: 0)))
        XCTAssertNil(DetailBody.parse(night, for: .metrics), "another endpoint")
        XCTAssertNil(DetailBody.parse(night, for: .today(.latest)))
        let score = try XCTUnwrap(MetricID("sleep.score"))
        XCTAssertNotNil(DetailBody.parse(metric, for: .metric(score, end: .latest, days: .thirty)))
        XCTAssertNil(DetailBody.parse(metric, for: .metric(score, end: .latest, days: .ninety)), "other days")
        XCTAssertNil(DetailBody.parse(metric, for: .metric(try XCTUnwrap(MetricID("sleep.other")), end: .latest, days: .thirty)), "another id")
        XCTAssertNil(DetailBody.parse(metric, for: .metric(score, end: other, days: .thirty)), "another end")
        XCTAssertNil(DetailBody.parse(week, for: .week(end: other)), "another week")

        func edited(_ body: [UInt8], _ change: (inout [String: Any]) -> Void) throws -> [UInt8] {
            var json = try Self.raw(body)
            change(&json)
            return Array(try JSONSerialization.data(withJSONObject: json))
        }
        func session(_ change: @escaping (inout [String: Any]) -> Void) -> (inout [String: Any]) -> Void {
            { json in
                var s = json["session"] as? [String: Any] ?? [:]
                change(&s)
                json["session"] = s
            }
        }
        let latest = DashboardPath.night(.latest, session: nil)
        let refused: [(String, [UInt8], DashboardPath)] = [
            ("contract 2", try edited(night) { $0["contract"] = 2 }, latest),
            ("no sessions", try edited(night) { $0["sessions"] = [] as [Any] }, latest),
            ("a session out of the list", try edited(night, session { $0["index"] = 3 }), latest),
            ("times out of order", try edited(night, session { s in
                var hr = s["heart_rate"] as? [String: Any] ?? [:]
                hr["t"] = (hr["t"] as? [Int] ?? []).reversed() as [Int]
                s["heart_rate"] = hr
            }), latest),
            ("a series shorter than its times", try edited(night, session { s in
                var hr = s["hrv"] as? [String: Any] ?? [:]
                hr["v"] = [1.0]
                s["hrv"] = hr
            }), latest),
            ("a start that is not a time", try edited(night, session { $0["bedtime_start"] = "yesterday" }), latest),
            ("a clock time past the day", try edited(night) { json in
                var schedule = json["schedule"] as? [[String: Any]] ?? []
                schedule[0]["value"] = 24.0
                json["schedule"] = schedule
            }, latest),
            ("a band shorter than its values", try edited(metric) { json in
                var series = json["series"] as? [String: Any] ?? [:]
                series["low"] = [1.0]
                json["series"] = series
            }, .metric(score, end: .latest, days: .thirty)),
            ("days that are not the series'", try edited(metric) { $0["days"] = 90 }, .metric(score, end: .latest, days: .ninety)),
            ("an event without days", try edited(week) { json in
                var events = json["events"] as? [[String: Any]] ?? []
                events[0]["start"] = "soon"
                json["events"] = events
            }, .week(end: .latest)),
            ("a week end that is not a day", try edited(week) { $0["week_end"] = "2026-02-30" }, .week(end: .latest)),
        ]
        for (what, body, path) in refused { XCTAssertNil(DetailBody.parse(body, for: path), what) }
        // Keys the contract adds later are read past.
        XCTAssertNotNil(DetailBody.parse(try edited(night) { $0["own_scores"] = ["sleep": 80] }, for: latest))
    }

    /// The shapes the server review (d01c67bf) named: numbers as integers, every nullable key null or absent, open texts,
    /// series of nulls, and /metric and /week answering 200 with nothing in them. Each decodes and draws a sensible face.
    func testTheContractsLooseShapesDecode() throws {
        func edited(_ name: String, _ change: (inout [String: Any]) -> Void) throws -> [UInt8] {
            var json = try Self.raw(try Self.fixture(name))
            change(&json)
            return Array(try JSONSerialization.data(withJSONObject: json))
        }
        func nulls(_ count: Int) -> [Any] { Array(repeating: NSNull(), count: count) }

        // The night: no neighbours, an unknown session type, no times, no series, a missing `good`, an integer value.
        let night = try edited("night_mixed") { json in
            json["prev_day"] = NSNull()
            json.removeValue(forKey: "next_day")
            var rows = json["sessions"] as? [[String: Any]] ?? []
            rows[0]["type"] = "a_type_added_later"
            rows[0]["bedtime_start"] = NSNull()
            rows[0].removeValue(forKey: "bedtime_end")
            json["sessions"] = rows
            var s = json["session"] as? [String: Any] ?? [:]
            s["type"] = "a_type_added_later"
            (s["bedtime_start"], s["bedtime_end"], s["heart_rate"], s["score"]) = (NSNull(), NSNull(), NSNull(), NSNull())
            s.removeValue(forKey: "hrv")
            s.removeValue(forKey: "stages")
            var totals = s["totals"] as? [[String: Any]] ?? []
            totals[0].removeValue(forKey: "good")
            totals[1]["value"] = 39
            s["totals"] = totals
            json["session"] = s
            var schedule = json["schedule"] as? [[String: Any]] ?? []
            for i in schedule.indices {
                var series = schedule[i]["series"] as? [String: Any] ?? [:]
                (series["v"], series["low"], series["high"]) = (nulls(30), nulls(30), nulls(30))
                schedule[i]["series"] = series
                (schedule[i]["value"], schedule[i]["good"]) = (NSNull(), NSNull())
            }
            json["schedule"] = schedule
        }
        guard case .night(let page)? = DetailBody.parse(night, for: .night(.latest, session: nil)) else { return XCTFail("the night") }
        XCTAssertNil(page.prevDay)
        XCTAssertNil(page.nextDay)
        XCTAssertEqual(page.session.totals[1].value, 39)
        let sleep = SleepFace(page)
        XCTAssertNil(sleep.heartRate)
        XCTAssertNil(sleep.hrv)
        XCTAssertNil(sleep.stages)
        XCTAssertNil(sleep.schedule, "nothing to draw: no chart")
        XCTAssertEqual(sleep.totals.count, page.session.totals.count)

        // The metric outside the data: no value, all-null series, count 0; integers, a contributor without an id.
        let empty = try edited("metric_export_only") { json in
            json["higher_is_better"] = NSNull()
            json.removeValue(forKey: "description")
            var current = json["current"] as? [String: Any] ?? [:]
            for key in ["value", "sentence", "diff", "baseline", "low", "high", "usual", "good", "note"] { current[key] = NSNull() }
            (current["display"], current["vs_usual"]) = ("–", "unknown")
            json["current"] = current
            var series = json["series"] as? [String: Any] ?? [:]
            (series["v"], series["low"], series["high"]) = (nulls(30), nulls(30), nulls(30))
            json["series"] = series
            json["stats"] = ["best": NSNull(), "worst": NSNull(), "average": NSNull(), "count": 0]
            json["contributors"] = [["id": NSNull(), "label": "Timing", "value": 97, "display": "97"]]
        }
        let score = try XCTUnwrap(MetricID("sleep.score"))
        guard case .metric(let metric)? = DetailBody.parse(empty, for: .metric(score, end: .latest, days: .thirty)) else { return XCTFail("the metric") }
        let face = MetricFace(metric)
        XCTAssertNil(face.line, "no chart")
        XCTAssertEqual(face.display, "–")
        XCTAssertEqual(face.sentence, "No value for this day")
        XCTAssertEqual(face.stats.map(\.title), ["No value"])
        XCTAssertEqual(face.text(at: 0), "Sun, Nov 1, 2026: no value")
        let integers = try edited("metric_export_only") { json in
            var series = json["series"] as? [String: Any] ?? [:]
            series["v"] = (0 ..< 30).map { 60 + $0 }
            json["series"] = series
            var current = json["current"] as? [String: Any] ?? [:]
            current["value"] = 91
            json["current"] = current
        }
        guard case .metric(let whole)? = DetailBody.parse(integers, for: .metric(score, end: .latest, days: .thirty)) else { return XCTFail("integers") }
        XCTAssertEqual(whole.series.v.first, 60)

        // The week outside the data: the summary's own headline and nothing else; highlights and events without the
        // keys that may be null or absent.
        let week = try edited("week_mixed") { json in
            json["headline"] = "No data for this week."
            json["sentences"] = [] as [Any]
            json["prev_week_end"] = NSNull()
            json.removeValue(forKey: "next_week_end")
            json["highlights"] = [["kind": "tag", "text": "A", "day": NSNull(), "id": NSNull()], ["kind": "metric", "text": "B"]]
            json["events"] = [["kind": "poor_recovery", "title": "T", "start": "2026-12-08", "end": "2026-12-09", "days": 2, "summary": "S"]]
        }
        guard case .week(let weekPage)? = DetailBody.parse(week, for: .week(end: .latest)) else { return XCTFail("the week") }
        let weekFace = WeekFace(weekPage)
        XCTAssertEqual(weekFace.headline, "No data for this week.")
        XCTAssertEqual(weekFace.lines.map(\.text), ["A", "B"])
        XCTAssertTrue(weekFace.lines.allSatisfy { $0.link == nil })
        XCTAssertNil(weekFace.events.first?.note)
        XCTAssertEqual(weekFace.unusual, [])
        XCTAssertNil(weekFace.previous)
        XCTAssertNil(weekFace.next)

        // The list: a chip without `good`.
        let list = try edited("metrics_ring_only") { json in
            var groups = json["groups"] as? [[String: Any]] ?? []
            var chips = groups[0]["metrics"] as? [[String: Any]] ?? []
            chips[0].removeValue(forKey: "good")
            groups[0]["metrics"] = chips
            json["groups"] = groups
        }
        XCTAssertNotNil(DetailBody.parse(list, for: .metrics))
    }

    /// The reviewer's list (d2231c96), one fixture edit each: every case parses.
    func testEachLooseShapeTheReviewNamedParses() throws {
        func edited(_ name: String, _ change: (inout [String: Any]) -> Void) throws -> [UInt8] {
            var json = try Self.raw(try Self.fixture(name))
            change(&json)
            return Array(try JSONSerialization.data(withJSONObject: json))
        }
        func inner(_ json: inout [String: Any], _ key: String, _ change: (inout [String: Any]) -> Void) {
            var object = json[key] as? [String: Any] ?? [:]
            change(&object)
            json[key] = object
        }
        func nulls(_ count: Int) -> [Any] { Array(repeating: NSNull(), count: count) }
        let score = try XCTUnwrap(MetricID("sleep.score"))
        let night = DashboardPath.night(.latest, session: nil)
        let metric = DashboardPath.metric(score, end: .latest, days: .thirty)
        let week = DashboardPath.week(end: .latest)
        let cases: [(String, [UInt8], DashboardPath)] = [
            ("an int current.value", try edited("metric_export_only") { inner(&$0, "current") { $0["value"] = 91 } }, metric),
            ("a contributor with id null and an int value", try edited("metric_export_only") {
                $0["contributors"] = [["id": NSNull(), "label": "Timing", "value": 97, "display": "97"]]
            }, metric),
            ("prev_day absent, next_day null", try edited("night_mixed") {
                $0.removeValue(forKey: "prev_day")
                $0["next_day"] = NSNull()
            }, night),
            ("bedtime_end absent", try edited("night_mixed") { json in
                inner(&json, "session") { $0.removeValue(forKey: "bedtime_end") }
                var rows = json["sessions"] as? [[String: Any]] ?? []
                rows[0].removeValue(forKey: "bedtime_end")
                json["sessions"] = rows
            }, night),
            ("an event without a note", try edited("week_mixed") {
                $0["events"] = [["kind": "poor_recovery", "title": "T", "start": "2026-12-08", "end": "2026-12-09", "days": 2, "summary": "S"]]
            }, week),
            ("a highlight without a day or id", try edited("week_mixed") { $0["highlights"] = [["kind": "metric", "text": "B"]] }, week),
            ("an unknown session type", try edited("night_mixed") { json in
                inner(&json, "session") { $0["type"] = "some_future_type" }
                var rows = json["sessions"] as? [[String: Any]] ?? []
                rows[0]["type"] = "some_future_type"
                json["sessions"] = rows
            }, night),
            ("a /metric 200 with an all-null series and count 0", try edited("metric_export_only") { json in
                inner(&json, "current") { $0["value"] = NSNull() }
                inner(&json, "series") { s in
                    let n = (s["v"] as? [Any])?.count ?? 30
                    (s["v"], s["low"], s["high"]) = (nulls(n), nulls(n), nulls(n))
                }
                json["stats"] = ["best": NSNull(), "worst": NSNull(), "average": NSNull(), "count": 0]
            }, metric),
            ("a /week 200 with no data and empty lists", try edited("week_mixed") {
                $0["headline"] = "No data for this week."
                for key in ["sentences", "highlights", "events"] { $0[key] = [] as [Any] }
            }, week),
            ("a 200 night with every series and the bedtimes null", try edited("night_mixed") { json in
                inner(&json, "session") { s in
                    for key in ["heart_rate", "hrv", "stages", "bedtime_start", "bedtime_end"] { s[key] = NSNull() }
                }
                var rows = json["sessions"] as? [[String: Any]] ?? []
                for i in rows.indices { (rows[i]["bedtime_start"], rows[i]["bedtime_end"]) = (NSNull(), NSNull()) }
                json["sessions"] = rows
            }, night),
        ]
        for (what, body, path) in cases { XCTAssertNotNil(DetailBody.parse(body, for: path), what) }
    }

    func testLocalTimes() {
        XCTAssertEqual(LocalTime.seconds("1970-01-01T00:00:00"), 0)
        XCTAssertEqual(LocalTime.seconds("2026-12-10T07:16:00"), 1_796_886_960)
        XCTAssertEqual(LocalTime.seconds("2024-03-01T00:00:00").map { $0 - LocalTime.seconds("2024-02-28T00:00:00")! }, 2 * 86_400, "a leap day")
        for bad in ["2026-12-10 07:16:00", "2026-12-10T7:16:00", "2026-12-10T24:00:00", "2026-12-10T07:60:00", "2026-13-10T07:16:00", "x"] {
            XCTAssertNil(LocalTime.seconds(bad), bad)
        }
        XCTAssertEqual(LocalTime.clock(1_796_886_960), "07:16")
        XCTAssertEqual(LocalTime.clock(-60), "23:59")
    }
}
