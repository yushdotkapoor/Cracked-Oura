// What the Sleep tab, the Trends tab and the metric screen draw, and where every tap leads: the session switcher, lines
// split at gaps, the stage lane only with stages, the bedtime and wake axis across midnight, the "vs usual" rows, best,
// worst and average, the week's unusual days, the selection texts, and the navigation model.

import Foundation
import XCTest
@testable import OuraRing

final class DashboardDetailScreensTests: XCTestCase {
    private static let day = DashboardDay("2026-12-10")!

    private static func night(_ name: String = "night_mixed", _ change: ((inout [String: Any]) -> Void)? = nil) throws -> NightPage {
        var json = try DashboardDetailPagesTests.raw(try DashboardDetailPagesTests.fixture(name))
        change?(&json)
        let body = Array(try JSONSerialization.data(withJSONObject: json))
        guard case .night(let page)? = DetailBody.parse(body, for: .night(.latest, session: nil)) else { throw XCTSkip("unreadable") }
        return page
    }

    private static func series(_ start: String, _ t: [Int], _ v: [Double?]) -> [String: Any] {
        ["start": start, "t": t, "v": v.map { $0 as Any? ?? NSNull() }]
    }

    private static func editSession(_ change: @escaping (inout [String: Any]) -> Void) -> (inout [String: Any]) -> Void {
        { json in
            var s = json["session"] as? [String: Any] ?? [:]
            change(&s)
            json["session"] = s
        }
    }

    // MARK: Sleep

    func testTheSessionSwitcherShowsOnlyWithNaps() throws {
        let one = SleepFace(try Self.night())
        XCTAssertEqual(one.sessions, [], "one session: no switcher")
        let two = SleepFace(try Self.night { json in
            var rows = json["sessions"] as? [[String: Any]] ?? []
            rows.append(["index": 1, "type": "sleep", "label": "Nap, 14:00–14:40", "is_main": false,
                         "bedtime_start": "2026-12-10T14:00:00", "bedtime_end": "2026-12-10T14:40:00"])
            json["sessions"] = rows
        })
        XCTAssertEqual(two.sessions.map(\.label), ["Main sleep, 22:24–07:16", "Nap, 14:00–14:40"])
        XCTAssertEqual(two.session, 0)
        XCTAssertEqual(two.sessionLabel, "Main sleep, 22:24–07:16")
        // The choice names the night by its day, not as "latest", so that the session is that night's.
        XCTAssertEqual(two.choose(1), NightChoice(day: Self.day, session: 1))
        XCTAssertEqual(two.choose(1).path, .night(Self.day, session: 1))
        XCTAssertEqual(two.previous, NightChoice(day: DashboardDay("2026-12-09")!))
        XCTAssertEqual(two.next, NightChoice(day: DashboardDay("2026-12-11")!))
        XCTAssertEqual(SleepFace.title(of: NightChoice()), "Last night")
        XCTAssertEqual(SleepFace.title(of: NightChoice(day: Self.day)), "Thu, Dec 10, 2026")
    }

    func testLinesBreakAtGaps() throws {
        let face = SleepFace(try Self.night { json in
            Self.editSession { s in
                s["heart_rate"] = Self.series("2026-12-09T22:34:00", [0, 60, 120, 150, 180, 240, 300], [50, 51, nil, 52, nil, 53, 54])
            }(&json)
        })
        let line = try XCTUnwrap(face.heartRate)
        XCTAssertEqual(line.points.map(\.x), [600, 660, 750, 840, 900], "seconds after the bedtime, 22:24")
        XCTAssertEqual(line.points.map(\.run), [0, 0, 1, 2, 2])
        XCTAssertEqual(line.points.map(\.isAlone), [false, false, true, false, false])
        XCTAssertTrue(line.range.contains(50) && line.range.contains(54))
        XCTAssertEqual(line.value(at: 770), "52 bpm", "the nearest point")
        XCTAssertTrue(face.reading(at: 770)?.hasPrefix("22:36 · 52 bpm") == true, "the finger's time, then each line")
        XCTAssertEqual(line.summary, "Heart rate from 50 bpm to 54 bpm")
        XCTAssertEqual(face.clock(600), "22:34")
        XCTAssertNil(NightLine(NightSeries(start: "2026-12-09T22:34:00", t: [0, 60], v: [nil, nil]), origin: 0, label: "", unit: ""))
        // The ring night's captured series has a gap too.
        let ring = try XCTUnwrap(SleepFace(try Self.night("night_ring_only")).heartRate)
        XCTAssertEqual(Set(ring.points.map(\.run)).count, 2)
    }

    func testTheStageLaneOnlyWithStages() throws {
        XCTAssertNil(SleepFace(try Self.night("night_ring_only")).stages, "a ring night: no lane")
        XCTAssertNil(SleepFace(try Self.night("night_mixed")).stages)
        let export = try XCTUnwrap(SleepFace(try Self.night("night_export_only")).stages)
        XCTAssertFalse(export.spans.isEmpty)
        XCTAssertTrue(zip(export.spans, export.spans.dropFirst()).allSatisfy { $0.end == $1.start && $0.stage != $1.stage }, "merged spans meet")
        let lane = try XCTUnwrap(StageLane(NightStages(start: "2026-12-09T22:30:00", t: [0, 300, 600, 900, 1200],
                                                     stage: ["light", "light", "deep", "dreaming", "awake"]),
                                           origin: LocalTime.seconds("2026-12-09T22:24:00")!, end: 2000))
        XCTAssertEqual(lane.spans.map(\.stage), [.light, .deep, .awake], "equal stages merge; an unknown one is left out")
        XCTAssertEqual(lane.spans.map(\.start), [360, 960, 1560])
        XCTAssertEqual(lane.spans.map(\.end), [960, 1260, 2000], "the last lasts to the night's end")
        let open = StageLane(NightStages(start: "2026-12-09T22:30:00", t: [0, 300], stage: ["light", "rem"]), origin: LocalTime.seconds("2026-12-09T22:30:00")!, end: nil)
        XCTAssertEqual(open?.spans.last?.end, 600, "or as long as the one before")
        XCTAssertNil(StageLane(NightStages(start: "2026-12-09T22:30:00", t: [0], stage: ["x"]), origin: 0, end: nil))
        XCTAssertEqual(StageLane.order.map(\.rawValue), ["Awake", "REM", "Light", "Deep"])
    }

    func testBedtimeAndWakeShareOneAxisAcrossMidnight() throws {
        let face = SleepFace(try Self.night())
        let chart = try XCTUnwrap(face.schedule)
        let bed = try XCTUnwrap(chart.bedtime), wake = try XCTUnwrap(chart.wake)
        XCTAssertEqual(bed.points[3].value, 24.572, accuracy: 1e-9, "00:34 stays after midnight, as 24.6")
        XCTAssertEqual(wake.points[0].value, 6.474 + 24, accuracy: 1e-9, "a wake time is the next morning's")
        XCTAssertTrue(bed.points.allSatisfy { $0.value < wake.points.map(\.value).min()! }, "every bedtime is above every wake time")
        XCTAssertTrue(chart.range.contains(bed.points.map(\.value).min()!) && chart.range.contains(wake.points.map(\.value).max()!))
        XCTAssertEqual(chart.label(24.5), "00:30")
        XCTAssertEqual(chart.label(31.25), "07:15")
        XCTAssertEqual(chart.text(at: 3), "Sat, Nov 14, 2026 · bedtime 00:34 · wake 08:34")
        XCTAssertNil(chart.text(at: 30))
        XCTAssertEqual(chart.rows.map(\.label), ["Bedtime", "Wake time"])
        XCTAssertEqual(chart.axisDay(3), "Nov 14")
        XCTAssertEqual(chart.rows.first?.range, "22:24–23:30")
        XCTAssertEqual(chart.rows.first?.usual, "Usual 22:24–23:30")
        // A nap: no schedule, and its totals are not compared.
        let nap = SleepFace(try Self.night { json in
            Self.editSession { $0["is_main"] = false }(&json)
            var rows = json["sessions"] as? [[String: Any]] ?? []
            rows[0]["is_main"] = false
            json["sessions"] = rows
            json["schedule"] = [] as [Any]
        })
        XCTAssertNil(nap.schedule)
        XCTAssertTrue(nap.totals.allSatisfy { $0.phrase == nil && $0.usual == nil })
        XCTAssertTrue(nap.totals.allSatisfy { $0.link == nil }, "a nap's row would open the main night's value")
        XCTAssertTrue(SleepFace(try Self.night()).totals.allSatisfy { $0.link != nil })
    }

    func testTotalsAreUsualRowsThatOpenTheirMetric() throws {
        let face = SleepFace(try Self.night())
        let total = try XCTUnwrap(face.totals.first)
        XCTAssertEqual(total.label, "Total sleep")
        XCTAssertEqual(total.display, "8h 13m")
        XCTAssertEqual(total.phrase, "A little above usual")
        XCTAssertEqual(total.usual, "Usual 7h 47m–8h 12m")
        XCTAssertEqual(total.note, "est.", "a ring estimate says so")
        XCTAssertEqual(total.link, .metric(MetricRoute("night.total_sleep", end: Self.day)!))
        XCTAssertTrue(face.isRingNight)
        XCTAssertEqual(SleepFace(try Self.night("night_export_only")).score?.display, "74")
        XCTAssertNil(face.score)
        XCTAssertGreaterThanOrEqual(face.length, face.heartRate?.lastX ?? 0)
    }

    // MARK: The metric

    private static func metric(_ name: String = "metric_export_only", _ change: ((inout [String: Any]) -> Void)? = nil) throws -> MetricPage {
        var json = try DashboardDetailPagesTests.raw(try DashboardDetailPagesTests.fixture(name))
        change?(&json)
        let body = Array(try JSONSerialization.data(withJSONObject: json))
        guard case .metric(let page)? = DetailBody.parse(body, for: try DashboardDetailPagesTests.path("metric", body)) else { throw XCTSkip("unreadable") }
        return page
    }

    func testBestWorstAndAverage() throws {
        let face = MetricFace(try Self.metric())
        XCTAssertEqual(face.title, "Sleep score")
        XCTAssertEqual(face.sentence, "91 is a little above your usual range (79–88).")
        XCTAssertEqual(face.stats, [
            MetricFace.StatRow(title: "Best", display: "97", detail: "Fri, Nov 6, 2026"),
            MetricFace.StatRow(title: "Average", display: "83", detail: "30 days with a value"),
            MetricFace.StatRow(title: "Worst", display: "63", detail: "Sun, Nov 15, 2026"),
        ], "the three cards, left to right")
        let neither = MetricFace(try Self.metric { json in
            var stats = json["stats"] as? [String: Any] ?? [:]
            (stats["best"], stats["worst"], stats["count"]) = (NSNull(), NSNull(), 1)
            json["stats"] = stats
        })
        XCTAssertEqual(neither.stats.map(\.title), ["Average"], "no better direction: no best or worst")
        XCTAssertEqual(neither.stats.first?.detail, "1 day with a value")
        let none = MetricFace(try Self.metric { json in
            json["stats"] = ["best": NSNull(), "worst": NSNull(), "average": NSNull(), "count": 0]
        })
        XCTAssertEqual(none.stats, [MetricFace.StatRow(title: "No value", display: "–", detail: "None in these 30 days")])
        let noSentence = MetricFace(try Self.metric { json in
            var current = json["current"] as? [String: Any] ?? [:]
            current["sentence"] = NSNull()
            json["current"] = current
        })
        XCTAssertEqual(noSentence.sentence, "A little above usual")
    }

    func testTheSelectionReadsTheDay() throws {
        let face = MetricFace(try Self.metric())
        XCTAssertEqual(face.text(at: 0), "Sun, Nov 1, 2026: 68 · usual 78.8–90")
        XCTAssertNil(face.text(at: 30))
        XCTAssertNil(face.text(at: -1))
        let gap = MetricFace(try Self.metric { json in
            var series = json["series"] as? [String: Any] ?? [:]
            var v = series["v"] as? [Any] ?? []
            v[2] = NSNull()
            series["v"] = v
            json["series"] = series
        })
        XCTAssertEqual(gap.text(at: 2), "Tue, Nov 3, 2026: no value")
        XCTAssertEqual(face.days, .thirty)
        let route = try XCTUnwrap(MetricRoute("sleep.score", end: Self.day))
        XCTAssertEqual(MetricFace.path(route, days: .year), .metric(route.id, end: Self.day, days: .year), "the picker changes the days only")
        // A clock metric is written as a time.
        let bedtime = MetricFace(try Self.metric("metric_ring_only"))
        if bedtime.title == "Bedtime" { XCTAssertEqual(bedtime.label(25.5), "01:30") }
    }

    func testTheHeroIsARingForAScoreOnly() throws {
        let score = MetricFace(try Self.metric())
        XCTAssertEqual(score.score, .sleep)
        XCTAssertEqual(score.signal, .family(.sleep))
        XCTAssertEqual(score.value, 91)
        XCTAssertEqual(score.phrase, "A little above usual")
        XCTAssertEqual(score.vs, .above)
        // Weakest first; equal values keep the server's order.
        XCTAssertEqual(score.contributors.map(\.label), ["Restfulness", "Efficiency", "REM sleep", "Timing", "Deep sleep", "Latency", "Total sleep"])
        let hrv = MetricFace(try Self.metric("metric_mixed"))
        XCTAssertNil(hrv.score, "a number, not a ring")
        XCTAssertEqual(hrv.signal, .hrv)
        XCTAssertEqual(hrv.contributors, [])
        XCTAssertEqual(MetricFace.score("readiness.score"), .readiness)
        XCTAssertEqual(MetricFace.score("activity.score"), .activity)
        XCTAssertNil(MetricFace.score("sleep.deep_sleep"))
        XCTAssertNil(MetricFace.score("body.score"))
        XCTAssertEqual(MetricFace.score("own.sleep_score"), .sleep)
        XCTAssertEqual(MetricFace.score("own.readiness_score"), .readiness)
        XCTAssertNil(MetricFace.score("own.sleep"))
        XCTAssertFalse(score.own)
        XCTAssertNil(score.about, "Oura's page says nothing of ours")
        // Our own score: its family's ring marked as ours, the catalogue's "not Oura's" line, its contributors weakest first.
        let own = MetricFace(try Self.metric("metric_own_ring_only"))
        XCTAssertEqual(own.score, .readiness)
        XCTAssertTrue(own.own)
        XCTAssertEqual(own.about, "Computed by Cracked Oura from the ring's own data; not Oura's score and not on its scale")
        XCTAssertEqual(own.contributors.map(\.label), ["Resting heart rate", "Body temperature", "HRV balance", "Recovery index", "Sleep balance", "Previous night", "Early-night HRV (not counted)"])
        XCTAssertEqual(own.stats.map(\.display), ["100", "93", "86"])
        XCTAssertEqual(MetricFace.signal("night.lowest_heart_rate"), .heartRate)
        XCTAssertEqual(MetricFace.signal("night.average_breath"), .breath)
        XCTAssertEqual(MetricFace.signal("body.skin_temp"), .temperature)
        XCTAssertEqual(MetricFace.signal("activity.steps"), .steps)
        XCTAssertEqual(MetricFace.signal("readiness.recovery_index"), .family(.readiness))
        XCTAssertEqual(MetricFace.signal("night.efficiency"), .family(.sleep))
        // Without a value or a usual range the chip is not drawn; a missing contributor value sorts last.
        let unknown = MetricFace(try Self.metric { json in
            var current = json["current"] as? [String: Any] ?? [:]
            current["vs_usual"] = "unknown"
            json["current"] = current
            var rows = json["contributors"] as? [[String: Any]] ?? []
            rows[0]["value"] = NSNull()
            json["contributors"] = rows
        })
        XCTAssertNil(unknown.phrase)
        XCTAssertEqual(unknown.contributors.last?.label, "Deep sleep")
        XCTAssertEqual(score.axisDay(0), "Nov 1")
        XCTAssertEqual(score.axisDay(29), "Nov 30")
    }

    func testTheNightsHeroStagesAndNumbers() throws {
        let export = SleepFace(try Self.night("night_export_only"))
        XCTAssertEqual(export.hero?.display, "74", "the score")
        XCTAssertEqual(export.hero?.value, 74)
        XCTAssertEqual(export.hero?.sentence, "74 is a little below your usual range (77–87).")
        XCTAssertEqual(export.stageRows.map(\.stage), [.awake, .rem, .light, .deep], "the lane's order")
        XCTAssertEqual(export.stageRows.map(\.percent), ["2%", "16%", "59%", "22%"], "10 min, 1h 5m, 4h, 1h 30m")
        XCTAssertEqual(export.stageRows.reduce(0) { $0 + $1.share }, 1, accuracy: 1e-9)
        XCTAssertEqual(export.numbers.map(\.id), ["night.total_sleep", "night.efficiency", "night.latency", "night.lowest_heart_rate",
                                                  "night.average_hrv", "night.average_breath"], "no stage twice")
        XCTAssertEqual(export.span, "00:16 → 07:01 · 6h 35m asleep")
        XCTAssertFalse(export.isRingNight)
        let lane = try XCTUnwrap(export.stages)
        XCTAssertEqual(lane.stage(at: lane.spans[0].start), lane.spans[0].stage)
        XCTAssertNil(lane.stage(at: -1))
        XCTAssertTrue(lane.summary.contains("Deep "), lane.summary)
        // A ring night: no score, so the total sleep leads, and no stage rows (no deep, light or REM).
        let ring = SleepFace(try Self.night())
        XCTAssertNil(ring.score)
        XCTAssertEqual(ring.hero?.id, "night.total_sleep")
        XCTAssertEqual(ring.stageRows, [])
        XCTAssertEqual(ring.numbers.map(\.id), ["night.awake_time", "night.efficiency", "night.latency", "night.lowest_heart_rate", "night.average_hrv"])
        XCTAssertTrue(ring.numbers.first?.spoken.hasPrefix("Awake time, 39 min, est., Well below usual, Usual ") == true, "est. for VoiceOver only")
        XCTAssertEqual(ring.numbers.first?.vs, .wellBelow)
        XCTAssertEqual(ring.span, "22:24 → 07:16 · 8h 13m asleep")
        let reading = try XCTUnwrap(ring.reading(at: 600))
        XCTAssertTrue(reading.hasPrefix("22:34 · ") && reading.contains(" bpm") && reading.contains(" ms"), reading)
        XCTAssertEqual(try XCTUnwrap(SleepFace.minutes(try XCTUnwrap(try Self.night("night_export_only").session.totals.first))), 395, accuracy: 1e-9, "6h 35m")
    }

    private static func totals(_ change: @escaping (inout [[String: Any]]) -> Void) -> (inout [String: Any]) -> Void {
        editSession { s in
            var rows = s["totals"] as? [[String: Any]] ?? []
            change(&rows)
            s["totals"] = rows
        }
    }

    func testAStageShareIsRoundedNotCut() throws {
        // 10.6 of 405.6 minutes is 2.61%.
        let face = SleepFace(try Self.night("night_export_only", Self.totals { rows in
            if let awake = rows.firstIndex(where: { $0["id"] as? String == "night.awake_time" }) { rows[awake]["value"] = 10.6 }
        }))
        XCTAssertEqual(face.stageRows.first?.stage, .awake)
        XCTAssertEqual(face.stageRows.first?.percent, "3%")
    }

    func testNoStageRowsWithoutDeepSleep() throws {
        let face = SleepFace(try Self.night("night_export_only", Self.totals { rows in rows.removeAll { $0["id"] as? String == "night.deep_sleep" } }))
        XCTAssertEqual(face.stageRows, [], "light and REM alone are not the night's stages")
        XCTAssertTrue(face.numbers.contains { $0.id == "night.light_sleep" }, "their times stay as numbers")
    }

    /// Deep and light without REM are not the night's stages either (M6): no rows, no shares.
    func testNoStageRowsWithoutREM() throws {
        let face = SleepFace(try Self.night("night_export_only", Self.totals { rows in rows.removeAll { $0["id"] as? String == "night.rem_sleep" } }))
        XCTAssertEqual(face.stageRows, [], "no stage row and no share")
        XCTAssertTrue(face.numbers.contains { $0.id == "night.deep_sleep" }, "their times stay as numbers")
    }

    // MARK: Trends

    private static func week(_ name: String = "week_export_only") throws -> WeekPage {
        guard case .week(let page)? = DetailBody.parse(try DashboardDetailPagesTests.fixture(name), for: .week(end: .latest)) else { throw XCTSkip("") }
        return page
    }

    func testTheWeek() throws {
        let face = WeekFace(try Self.week())
        XCTAssertEqual(face.title, "Mon, Aug 3, 2026 – Sun, Aug 9, 2026")
        XCTAssertEqual(face.headline, "A tough week for recovery.")
        XCTAssertEqual(face.lines.count, 11, "every sentence, and no highlight twice")
        XCTAssertTrue(face.lines[10].text.hasPrefix("You logged Late meal"), "a highlight no sentence holds comes after")
        XCTAssertEqual(face.lines[10].link, .metric(MetricRoute("night.latency", end: DashboardDay("2026-08-09")!)!), "the week's end without a day")
        XCTAssertEqual(face.lines[1].link, .metric(MetricRoute("sleep.score", end: DashboardDay("2026-08-09")!)!), "a highlight opens its metric")
        XCTAssertNil(face.lines[0].link)
        XCTAssertEqual(face.lines[7].link, .metric(MetricRoute("sleep.score", end: DashboardDay("2026-08-05")!)!), "on its day")
        XCTAssertEqual(face.events.first?.days, "Sat, Aug 8, 2026 – Sun, Aug 9, 2026")
        XCTAssertEqual(face.previous?.text, "2026-08-02")
        XCTAssertEqual(face.next?.text, "2026-08-16")
        XCTAssertEqual(WeekFace.title(of: .latest), "This week")
    }

    func testTheUnusualDays() throws {
        let face = WeekFace(try Self.week())
        XCTAssertEqual(face.unusual.count, 4)
        let readiness = face.unusual[2]
        XCTAssertEqual(readiness.title, "Readiness score 62")
        XCTAssertEqual(readiness.detail, "usual 78 · after Alcohol · recovery has been low")
        XCTAssertEqual(readiness.day, "Sun, Aug 9, 2026")
        XCTAssertFalse(readiness.isUp)
        XCTAssertEqual(readiness.good, false)
        XCTAssertEqual(readiness.link, .metric(MetricRoute("readiness.score", end: DashboardDay("2026-08-09")!)!), "that day's metric")
        XCTAssertEqual(face.unusual[3].link, .metric(MetricRoute("readiness.score", end: DashboardDay("2026-08-08")!)!), "a day before the week's end")
        XCTAssertTrue(face.unusual[0].isUp)
        XCTAssertEqual(face.unusual[1].detail, "usual 14.1/min")
        XCTAssertEqual(WeekFace(try Self.week("week_mixed")).unusual, [])
    }

    func testTheMetricList() throws {
        guard case .metrics(let page)? = DetailBody.parse(try DashboardDetailPagesTests.fixture("metrics_mixed"), for: .metrics) else { return XCTFail() }
        let face = MetricsFace(page)
        XCTAssertEqual(face.groups.map(\.label), ["Sleep", "Readiness", "Activity", "Night", "Body", "Stress"])
        let night = try XCTUnwrap(face.groups.first { $0.label == "Night" })
        let total = try XCTUnwrap(night.rows.first { $0.label == "Total sleep" })
        XCTAssertNil(total.day, "a value of the list's day says no day")
        XCTAssertEqual(total.phrase, "In your usual range")
        let deep = try XCTUnwrap(night.rows.first { $0.label == "Deep sleep" })
        XCTAssertEqual(deep.day, "Mon, Nov 30, 2026", "an older one says when")
        XCTAssertEqual(deep.link, .metric(MetricRoute("night.deep_sleep", end: DashboardDay("2026-11-30")!)!))
    }

    // MARK: Where the taps lead

    func testEveryDashboardTapLeadsSomewhere() throws {
        var at = AppNavigation()
        let route = try XCTUnwrap(MetricRoute("night.average_hrv", end: Self.day))
        at.go(.metric(route))
        XCTAssertEqual(at.todayPath, [route], "pushed over Today")
        at.pane = .sleep
        at.go(.metric(route))
        XCTAssertEqual(at.sleepPath, [route])
        at.pane = .trends
        at.go(.metric(route))
        at.go(.metric(route))
        XCTAssertEqual(at.trendsPath, [route, route])
        at.pane = .ring
        at.go(.metric(route))
        XCTAssertEqual([at.todayPath.count, at.sleepPath.count, at.trendsPath.count], [1, 1, 2], "never over Ring")
        XCTAssertEqual(at.ringPath, [])
        at.go(.night(Self.day))
        XCTAssertEqual(at.pane, .sleep)
        XCTAssertEqual(at.night, NightChoice(day: Self.day))
        XCTAssertEqual(at.sleepPath, [], "the night at the tab's root")
        at.night = NightChoice(day: Self.day, session: 1)
        at.go(.night(Self.day))
        XCTAssertNil(at.night.session, "the main session")
        at.go(.week(Self.day))
        XCTAssertEqual(at.pane, .trends)
        XCTAssertEqual(at.weekEnd, Self.day)
        XCTAssertEqual(at.trendsPath, [])
        XCTAssertEqual(AppNavigation().night.path, .night(.latest, session: nil))
        XCTAssertEqual(AppNavigation().weekEnd, .latest)
    }

    func testTodaysTilesAlertsNightAndWeekLead() throws {
        let page = try XCTUnwrap(TodayPage.parse(try DashboardSectionsTests.fixture("all_kinds")))
        var tiles: [Tiles.Tile] = [], alerts: [Alerts.Alert] = [], weeks: [Week] = []
        for section in page.sections {
            switch section.content {
            case .tiles(let t)?: tiles = t.items
            case .alerts(let a)?: alerts = a.items
            case .week(let w)?: weeks = [w]
            default: break
            }
        }
        XCTAssertFalse(tiles.isEmpty || alerts.isEmpty || weeks.isEmpty)
        for tile in tiles { XCTAssertEqual(tile.link(page.day), .metric(MetricRoute(tile.id, end: page.day)!), tile.id) }
        for alert in alerts { XCTAssertEqual(alert.link(page.day), .metric(MetricRoute(alert.id, end: page.day)!), alert.id) }
        XCTAssertEqual(weeks[0].link, .week(DashboardDay(weeks[0].weekEnd)!))
        XCTAssertNil(Week(weekStart: "x", weekEnd: "soon", headline: "", sentences: []).link)
    }
}
