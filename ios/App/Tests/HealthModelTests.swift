// HEALTH-1: the "Apple Health" card (UI/HealthModel.swift) over a made-up HealthKit: what is asked and read, and when; the
// days of a window; what the owner is told; and the whole way through the backend. Every value here is made up.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

final class HealthModelTests: XCTestCase {
    private static let day: UInt64 = 86_400_000, quarter: UInt64 = 15 * 60_000

    private static func ms(_ text: String) -> UInt64 {
        UInt64(ISO8601DateFormatter().date(from: text)!.timeIntervalSince1970 * 1000)
    }

    private static func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    /// HealthKit as this app sees it: samples of steps in, sums per calendar day of the phone's zone out.
    private final class Health: HealthReading, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [String] = []
        private var _hold: CheckedContinuation<Void, Never>?
        var isAvailable = true
        var askFails = false
        var failure: HealthReadError?
        var zone = TimeZone(identifier: "UTC")!
        /// (when, how many)
        var walked: [(Date, Double)] = []
        var trained: [HealthWorkout] = []
        /// Runs in the middle of a read.
        var during: (@Sendable () -> Void)?

        var calls: [String] { lock.withLock { _calls } }

        func ask() async throws {
            lock.withLock { _calls.append("ask") }
            if askFails { throw HealthReadError.failed }
        }

        func steps(from start: Date, to end: Date) async throws -> [(from: Date, to: Date, count: Double)] {
            lock.withLock { _calls.append("steps") }
            during?()
            if let failure { throw failure }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            var out: [(from: Date, to: Date, count: Double)] = [], at = start
            while at < end {
                let next = calendar.date(byAdding: .day, value: 1, to: at)!
                let found = walked.filter { $0.0 >= at && $0.0 < next }
                if !found.isEmpty { out.append((from: at, to: next, count: found.reduce(0) { $0 + $1.1 })) }
                at = next
            }
            return out
        }

        func workouts(from start: Date, to end: Date) async throws -> [HealthWorkout] {
            lock.withLock { _calls.append("workouts") }
            if let failure { throw failure }
            return trained.filter { $0.start >= start && $0.start < end }
        }
    }

    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var got: [[UInt8]] = []
        var says: String?
        var bodies: [[UInt8]] { lock.withLock { got } }
        func take(_ body: [UInt8]) -> String? {
            lock.withLock { got.append(body) }
            return says
        }
    }

    private struct Sent: Decodable, Equatable {
        struct Steps: Decodable, Equatable { var day: String, count: Int }
        struct Workout: Decodable, Equatable { var id: String, type: String, start: String, seconds: Int, kcal: Int?, m: Int? }
        var v: Int, first: String, last: String, steps: [Steps]?, workouts: [Workout]?
    }

    private final class World: @unchecked Sendable {
        let health = Health(), server = Server(), files = LiveMemoryFiles(), log = RecordingLog()
        let clock: SteppedClock
        let model: HealthModel

        init(_ now: String = "2026-12-24T09:00:00Z") {
            clock = SteppedClock(HealthModelTests.ms(now))
            model = HealthModel(reader: health, files: files, clock: clock, log: log, zone: { [health] in health.zone },
                                time: { "T\($0)" }, send: { [server] in server.take($0) })
        }

        func walk(_ when: String, _ count: Double) { health.walked.append((HealthModelTests.date(when), count)) }
        func pass(_ ms: UInt64) { clock.set(clock.nowMs() + ms) }
        var note: String? { model.card?.note }
        var connected: Bool { model.card?.isConnected == true }
        func sent() throws -> [Sent] { try server.bodies.map { try JSONDecoder().decode(Sent.self, from: Data($0)) } }
        func last() throws -> Sent { try XCTUnwrap(try sent().last) }
    }

    private static func workout(_ n: UInt8 = 1, _ start: String = "2026-12-23T18:00:00Z", minutes: Double = 30, type: UInt = 37,
                                zone: String? = nil, kilocalories: Double? = nil, metres: Double? = nil) -> HealthWorkout {
        let from = date(start)
        return HealthWorkout(id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, n)), type: type, start: from,
                             end: from + minutes * 60, zone: zone.flatMap { TimeZone(identifier: $0) }, kilocalories: kilocalories, metres: metres)
    }

    // MARK: When it asks and reads

    func testNothingIsAskedOrReadBeforeTheTap() async throws {
        let w = World()
        w.walk("2026-12-23T10:00:00Z", 100)
        for _ in 0 ..< 3 {
            await w.model.cameToFront()
            w.pass(Self.day)
        }
        XCTAssertEqual(w.model.card, .init(what: HealthModel.whatText, lastSent: nil, note: nil, isConnected: false, isBusy: false))
        XCTAssertEqual(w.health.calls, [])
        XCTAssertEqual(w.server.bodies.count, 0)
        XCTAssertEqual(try w.files.read(HealthModel.path), nil)
        XCTAssertEqual(w.log.lines, [])

        await w.model.connect()
        XCTAssertEqual(w.health.calls, ["ask", "steps", "workouts"])
        XCTAssertEqual(w.server.bodies.count, 1)
        XCTAssertEqual(w.model.card?.lastSent, "Last sent T\(w.clock.nowMs()).")
        XCTAssertNil(w.note)
        await w.model.connect()   // a second tap that was under way
        XCTAssertEqual(w.health.calls.filter { $0 == "ask" }.count, 1)
    }

    func testAFailedSheetConnectsNothing() async {
        let w = World()
        w.health.askFails = true
        await w.model.connect()
        XCTAssertEqual(w.health.calls, ["ask"])
        XCTAssertEqual(w.note, "Apple Health could not be asked. Try again.")
        XCTAssertFalse(w.connected)
    }

    func testAPhoneThatCannotSaveTheTapReadsNothing() async {
        let w = World()
        w.files.failWrites = true
        await w.model.connect()
        XCTAssertEqual(w.health.calls, ["ask"])
        XCTAssertEqual(w.note, HealthModel.notSavedText)
        XCTAssertFalse(w.connected)
    }

    func testWithoutHealthThereIsNoCard() async throws {
        let w = World()
        w.health.isAvailable = false
        XCTAssertNil(w.model.card)
        await w.model.connect()
        XCTAssertEqual(w.health.calls, [])
        XCTAssertNil(try UIAppScreensTests.World().screens.health.card, "the scripted screens")
    }

    func testAtMostEvery15Minutes() async throws {
        let w = World()
        w.walk("2026-12-23T10:00:00Z", 100)
        await w.model.connect()
        w.pass(Self.quarter - 1)
        await w.model.cameToFront()
        XCTAssertEqual(w.server.bodies.count, 1)
        w.pass(1)
        await w.model.cameToFront()
        XCTAssertEqual(w.server.bodies.count, 2)
        // The time of the last send holds after a relaunch too.
        let again = HealthModel(reader: w.health, files: w.files, clock: w.clock, log: w.log, send: { [server = w.server] in server.take($0) })
        await again.cameToFront()
        XCTAssertEqual(w.server.bodies.count, 2)
        // A failed send waits as long.
        w.pass(Self.quarter)
        w.server.says = "No answer."
        await w.model.cameToFront()
        await w.model.cameToFront()
        XCTAssertEqual(w.server.bodies.count, 3)
        // The phone's clock was set back: due.
        w.server.says = nil
        w.clock.set(w.clock.nowMs() - Self.day)
        await w.model.cameToFront()
        XCTAssertEqual(w.server.bodies.count, 4)
    }

    // MARK: Stop

    func testStopReadsAndSendsNothingMore() async throws {
        let w = World()
        w.walk("2026-12-23T10:00:00Z", 100)
        await w.model.connect()
        w.model.stop()
        XCTAssertEqual(w.model.card, .init(what: HealthModel.whatText, lastSent: nil, note: HealthModel.stoppedText, isConnected: false, isBusy: false))
        XCTAssertEqual(try w.files.read(HealthModel.path), nil)
        let calls = w.health.calls.count
        w.pass(Self.day)
        await w.model.cameToFront()
        XCTAssertEqual(w.health.calls.count, calls)
        // Connecting again sends at once, and the first 90 days again.
        await w.model.connect()
        XCTAssertEqual(try w.last().first, "2026-09-27")
        XCTAssertNil(w.note)
    }

    func testStopDuringAReadSendsNothing() async {
        let w = World()
        w.walk("2026-12-23T10:00:00Z", 100)
        w.health.during = { [model = w.model] in model.stop() }
        await w.model.connect()
        XCTAssertEqual(w.server.bodies.count, 0)
        XCTAssertEqual(w.note, HealthModel.stoppedText)
        XCTAssertFalse(w.connected)
        XCTAssertEqual(w.model.card?.isBusy, false)
    }

    func testStopDuringASendStaysStopped() async {
        let w = World()
        w.walk("2026-12-23T10:00:00Z", 100)
        let stop = LiveCollected<@Sendable () -> Void>()
        let model = HealthModel(reader: w.health, files: w.files, clock: w.clock, log: w.log, send: { _ in stop.items.first?(); return nil })
        stop.add { model.stop() }
        await model.connect()
        XCTAssertEqual(model.card?.isConnected, false)
        XCTAssertEqual(model.card?.note, HealthModel.stoppedText)
        XCTAssertEqual(try w.files.read(HealthModel.path), nil, "the finished send wrote no time")
    }

    /// The server's answer lands just after Stop removed the file: the send must not write it again.
    func testAnAnswerInTheMiddleOfAStopDoesNotReconnect() async throws {
        let w = World()
        w.walk("2026-12-23T10:00:00Z", 100)
        let answer = LiveCollected<CheckedContinuation<Void, Never>>()
        let model = HealthModel(reader: w.health, files: w.files, clock: w.clock, log: w.log, send: { _ in
            await withCheckedContinuation { answer.add($0) }
            return nil
        })
        let connecting = Task { await model.connect() }
        await waitUntil("the send waits for its answer") { answer.items.count == 1 }
        w.files.removed = { [files = w.files] in
            answer.items[0].resume()
            // Time for the send to end, were it free to.
            for _ in 0 ..< 100 where (try? files.read(HealthModel.path)) == .some(nil) { usleep(5000) }
        }
        model.stop()
        await connecting.value
        XCTAssertEqual(model.card?.isConnected, false)
        XCTAssertEqual(model.card?.note, HealthModel.stoppedText)
        XCTAssertEqual(try w.files.read(HealthModel.path), nil)
    }

    // MARK: The days

    func testTheFirstSendIs90DaysAndLaterOnesTheLast14() async throws {
        let w = World()
        w.walk("2026-12-23T10:00:00Z", 100)
        await w.model.connect()
        XCTAssertEqual(try [w.last().first, w.last().last], ["2026-09-26", "2026-12-24"])
        w.pass(Self.quarter)
        await w.model.cameToFront()
        XCTAssertEqual(try [w.last().first, w.last().last], ["2026-12-11", "2026-12-24"])
        // After ten days away: 14 days and those ten, so none is missed; and never more than 90.
        w.pass(10 * Self.day)
        w.walk("2027-01-02T10:00:00Z", 100)
        await w.model.cameToFront()
        XCTAssertEqual(try [w.last().first, w.last().last], ["2026-12-11", "2027-01-03"])
        w.pass(200 * Self.day)
        w.walk("2027-07-20T10:00:00Z", 100)
        await w.model.cameToFront()
        let last = try w.last()
        XCTAssertEqual(Self.date(last.last + "T00:00:00Z").timeIntervalSince(Self.date(last.first + "T00:00:00Z")), 89 * 86_400)
    }

    /// New York: the day of 1 Nov 2026 has 25 hours and that of 8 Mar 2026 has 23.
    func testTheDaysOfAClockChange() async throws {
        for (now, day, next, early, late) in [
            ("2026-11-03T17:00:00Z", "2026-11-01", "2026-11-02", "2026-11-01T04:00:00Z", "2026-11-02T04:59:59Z"),
            ("2026-03-10T17:00:00Z", "2026-03-08", "2026-03-09", "2026-03-08T05:00:00Z", "2026-03-09T03:59:59Z"),
        ] {
            let w = World(now)
            w.health.zone = TimeZone(identifier: "America/New_York")!
            w.walk(early, 10)
            w.walk(late, 200)
            w.health.walked.append((Self.date(late) + 1, 4000))
            await w.model.connect()
            XCTAssertEqual(try w.last().steps, [.init(day: day, count: 210), .init(day: next, count: 4000)])
        }
    }

    /// Lisbon, then Tokyo: the days are the current zone's, and a workout keeps the wall time it was recorded at.
    func testAnotherTimeZone() async throws {
        let w = World()
        w.walk("2026-12-23T20:00:00Z", 700)
        w.health.trained = [Self.workout(1, "2026-12-23T20:00:00Z", zone: "Europe/Lisbon"), Self.workout(2, "2026-12-23T20:00:00Z")]
        await w.model.connect()
        XCTAssertEqual(try w.last().steps, [.init(day: "2026-12-23", count: 700)])
        w.health.zone = TimeZone(identifier: "Asia/Tokyo")!
        w.pass(Self.quarter)
        await w.model.cameToFront()
        XCTAssertEqual(try w.last().steps, [.init(day: "2026-12-24", count: 700)])
        XCTAssertEqual(try w.last().workouts?.map(\.start).sorted(), ["2026-12-23T20:00:00", "2026-12-24T05:00:00"])
        // Midnight in Tokyo: a new day there, though not in UTC.
        w.clock.set(Self.ms("2026-12-24T15:00:00Z"))
        await w.model.cameToFront()
        XCTAssertEqual(try w.last().last, "2026-12-25")
    }

    /// It starts on the evening before the phone's first day, which is that day's morning where it was recorded.
    func testAWorkoutOnTheFirstDayOfItsOwnZone() async throws {
        let w = World()
        w.health.trained = [Self.workout(1, "2026-09-25T20:00:00Z", zone: "Asia/Tokyo")]
        await w.model.connect()
        XCTAssertEqual(try w.last().first, "2026-09-26")
        XCTAssertEqual(try w.last().workouts?.map(\.start), ["2026-09-26T05:00:00"])
    }

    func testCorrectedAndDeletedEntriesFollow() async throws {
        let w = World()
        w.walk("2026-12-22T10:00:00Z", 100)
        w.walk("2026-12-23T10:00:00Z", 200)
        w.health.trained = [Self.workout()]
        await w.model.connect()
        XCTAssertEqual(try w.last().workouts?.count, 1)
        w.health.walked = [(Self.date("2026-12-23T10:00:00Z"), 250.4)]
        w.health.trained = []
        w.pass(Self.quarter)
        await w.model.cameToFront()
        XCTAssertEqual(try w.last().steps, [.init(day: "2026-12-23", count: 250)])
        XCTAssertEqual(try w.last().workouts, [], "none, so that the server deletes the one it has")
    }

    func testAWorkoutAsItIsSentAndTheOnesTheServerWouldRefuse() async throws {
        let w = World()
        w.walk("2026-12-24T08:00:00Z", 5)
        w.health.trained = [
            Self.workout(1, kilocalories: 300.6, metres: 5010.4), Self.workout(2, "2026-12-24T07:00:00Z", minutes: 45.01, type: 3000),
            Self.workout(3, minutes: 0), Self.workout(4, minutes: -5), Self.workout(5, minutes: 60 * 49),
            Self.workout(6, type: 9999, kilocalories: -1, metres: .infinity), Self.workout(1),
            Self.workout(7, "2026-09-25T23:59:59Z"), Self.workout(8, "2026-12-25T00:00:00Z"),
        ]
        await w.model.connect()
        let id = "00000000-0000-4000-8000-00000000000"
        XCTAssertEqual(try w.last().workouts, [
            .init(id: id + "1", type: "running", start: "2026-12-23T18:00:00", seconds: 1800, kcal: 301, m: 5010),
            .init(id: id + "6", type: "workout", start: "2026-12-23T18:00:00", seconds: 1800, kcal: nil, m: nil),
            .init(id: id + "2", type: "workout", start: "2026-12-24T07:00:00", seconds: 2701, kcal: nil, m: nil),
        ])
        XCTAssertEqual([1, 13, 20, 37, 46, 50, 52, 57, 58, 63, 70, 77, 80, 81, 82, 84].map(HealthModel.typeName),
                       ["american_football", "cycling", "functional_strength_training", "running", "swimming", "traditional_strength_training",
                        "walking", "yoga", "barre", "high_intensity_interval_training", "wheelchair_walk_pace", "cardio_dance", "cooldown",
                        "workout", "swim_bike_run", "underwater_diving"])
    }

    // MARK: What the owner is told

    func testNothingReturnedSendsNothingAndNeverSaysRefused() async throws {
        let w = World()
        await w.model.connect()
        XCTAssertEqual(w.note, HealthModel.nothingText)
        XCTAssertEqual(w.model.card?.lastSent, "Nothing sent yet.")
        XCTAssertTrue(w.connected)
        XCTAssertEqual(w.server.bodies.count, 0, "the server's rows stay")
        // Workouts only: the steps are left out, not sent as none.
        w.health.trained = [Self.workout()]
        w.pass(Self.quarter)
        await w.model.cameToFront()
        XCTAssertNil(try w.last().steps)
        XCTAssertEqual(try w.last().workouts?.count, 1)
        XCTAssertEqual(w.note, HealthModel.noStepsText)
        for text in [HealthModel.nothingText, HealthModel.noStepsText] {
            XCTAssertTrue(text.contains("open the Health app"))
            for word in ["refus", "denied", "allow"] { XCTAssertFalse(text.contains(word), word) }
        }
    }

    func testALockedPhoneAndAFailedRead() async {
        let w = World()
        w.health.failure = .locked
        await w.model.connect()
        XCTAssertEqual(w.note, HealthModel.lockedText)
        w.health.failure = .failed
        w.pass(Self.quarter)
        await w.model.cameToFront()
        XCTAssertEqual(w.note, "Apple Health could not be read. The app tries again when you open it, at most every 15 minutes.")
        XCTAssertEqual(w.server.bodies.count, 0)
        XCTAssertTrue(w.connected)
    }

    func testAnUnreachableServerIsSaidAndTriedAgain() async throws {
        let transport = ScriptedTransport()
        let health = Health()
        health.walked = [(Date(timeIntervalSince1970: Double(UIAppScreensTests.start) / 1000 - 3600), 23_117)]
        let app = try UIAppScreensTests.World(backend: FailingKeychain(), transport: transport, keepsSyncLog: true, health: health)
        let model = app.screens.health
        await model.connect()
        XCTAssertEqual(model.card?.note, "Connect this phone to your server first (Server screen).")
        _ = try app.services.credentials.useServer()
        for (answer, said) in [
            (.failure(.network), "No answer from your server (network). The app tries again when you open it, at most every 15 minutes."),
            (errorBody(404, "not_found"), "Your server needs an update before it can take Apple Health's data."),
            (errorBody(401, "bad_token"), "Your server does not accept this phone's connection."),
            (errorBody(429, "rate", retryAfter: "60"), "Your server could not take this just now. The app tries again when you open it, at most every 15 minutes."),
            (errorBody(400, "bad_body"), "Your server did not take this (400 bad_body)."),
        ] as [(ScriptedTransport.Answer, String)] {
            app.clock.set(app.clock.nowMs() + Self.quarter)
            transport.then(answer)
            await model.cameToFront()
            XCTAssertEqual(model.card?.note, said)
            XCTAssertEqual(model.card?.lastSent, "Nothing sent yet.")
        }
        app.clock.set(app.clock.nowMs() + Self.quarter)
        transport.then(plain(204))
        await model.cameToFront()
        XCTAssertNil(model.card?.note)
        let request = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual("\(request.method) \(request.url.path)", "POST /api/ring/v1/health")
        XCTAssertEqual(request.headers["Authorization"], "Bearer " + testTokenText)
        XCTAssertTrue(String(decoding: request.body ?? [], as: UTF8.self).contains("23117"))
        // No value, day or size reaches the log, its file or any other file of the app.
        XCTAssertEqual(app.log.lines.filter { $0.contains("health") }.last, "[upload] health: sent")
        XCTAssertFalse(app.log.lines.contains { $0.contains("23117") || $0.contains("bytes") })
        for path in try FileManager.default.subpathsOfDirectory(atPath: app.root) {
            guard let data = FileManager.default.contents(atPath: app.root + "/" + path) else { continue }
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("23117"), path)
        }
    }

    // MARK: Beside a ring sync

    /// A sync holds the gate while a send hangs, and the other way round: neither waits, and state.json is not touched.
    func testARingSyncAtTheSameTime() async throws {
        let transport = ScriptedTransport()
        let health = Health()
        health.walked = [(Date(timeIntervalSince1970: Double(UIAppScreensTests.start) / 1000 - 3600), 10)]
        let w = try UIAppScreensTests.World(backend: FailingKeychain(), transport: transport, health: health)
        _ = try w.services.credentials.useServer()
        try w.addRing("RING0001", peripheralId: UUID().uuidString)
        let before = try w.files.read("state.json")
        XCTAssertNotNil(before)
        XCTAssertEqual(w.services.gate.beginSession(serial: "RING0001", fromPairing: false), .started)
        transport.then(plain(204))
        await w.screens.health.connect()
        XCTAssertNil(w.screens.health.card?.note, "sent while the sync ran")
        w.services.gate.endSession(serial: "RING0001")

        transport.hold()
        transport.then(.failure(.network))
        w.clock.set(w.clock.nowMs() + Self.quarter)
        let sending = Task { await w.screens.health.cameToFront() }
        await waitUntil("the send hangs") { transport.waiting == 1 }
        XCTAssertEqual(w.services.gate.beginSession(serial: "RING0001", fromPairing: false), .started)
        w.services.gate.endSession(serial: "RING0001")
        transport.release()
        await sending.value
        XCTAssertEqual(try w.files.read("state.json"), before, "no hold, latch or pause")
        XCTAssertNil(w.services.uploader.lastStop)
    }

    // MARK: The wiring (SwiftUI and HealthKit are not built here)

    private func source(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/" + name)
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw XCTSkip("\(name) is not readable here") }
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testTheWiring() throws {
        let app = try source("UI/OuraRingApp.swift")
        for expected in ["health: HealthKitReader())", "HealthCard(model: health)", "health: screens.health,",
                         "if phase == .active { Task(priority: .utility) { [health = screens.health] in await health.cameToFront() } }",
                         "Button(\"Stop sending\") { model.stop() }", "Button(\"Connect\") { Task { await model.connect() } }"] {
            XCTAssertEqual(app.components(separatedBy: expected).count, 2, expected)
        }
        let reader = try source("HealthKitReader.swift")
        XCTAssertTrue(reader.contains("requestAuthorization(toShare: [], read: [HKQuantityType(.stepCount), HKObjectType.workoutType()])"))
        for word in ["save(", "delete(", "enableBackgroundDelivery", "HKObserverQuery", "heartRate", "sleepAnalysis", "bodyMass"] {
            XCTAssertFalse(reader.contains(word), word)
        }
        // Nothing else in the app imports HealthKit.
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        for path in try FileManager.default.subpathsOfDirectory(atPath: sources.path) where path.hasSuffix(".swift") && path != "HealthKitReader.swift" {
            XCTAssertFalse(try source(path).contains("import HealthKit"), path)
        }
    }

    #if os(Linux) || os(macOS)
    // MARK: Through the backend

    private static let healthScript = """
    import json, os, sys, sqlite3
    data = os.environ["CRACKED_OURA_DATA_DIR"]
    from backend.src import database
    assert os.path.realpath(str(database.BASE_DIR)) == os.path.realpath(data), "not the scratch directory"
    database.init_db()
    from fastapi.testclient import TestClient
    from backend.src import health
    from backend.src.api import ring_routes
    from backend.src.api.main import app
    from backend.src.ring import devices, role

    ring_routes._free_bytes = lambda: 100 * 1024 ** 3
    asked = json.loads(sys.stdin.read())
    class Day(health.date):
        @classmethod
        def today(cls):
            return cls(2026, 12, 24)
    health.date = Day
    role.write_role("live")
    cert = "%040x" % 7
    _, token = devices.create_device("phone", cert)
    client = TestClient(app)

    def rows():
        conn = sqlite3.connect(database.DB_PATH)
        return [[list(r) for r in conn.execute(q)] for q in ("SELECT * FROM health_steps ORDER BY day", "SELECT * FROM health_workout ORDER BY start_time")]

    out = {"status": [], "rows": []}
    for body in asked["bodies"]:
        headers = {**asked["headers"], "Authorization": "Bearer " + token, "X-Client-Fingerprint": cert, "Content-Length": str(len(body))}
        out["status"].append(client.post(asked["target"], content=body.encode("ascii"), headers=headers).status_code)
        out["rows"].append(rows())
    out["max"] = [health.MAX_DAYS, health.MAX_WORKOUTS, health.MAX_STEPS, health.MAX_AMOUNT, health.MAX_SECONDS]
    out["types"] = [t for t in asked["types"] if not health._TYPE_RE.fullmatch(t)]
    print(json.dumps(out))
    """

    /// Two sends of the app, through the backend's own route: the rows are what Health held, the second's in place of the first's.
    func testTheServerStoresWhatHealthHolds() async throws {
        guard let python = CrossCheck.python() else {
            throw XCTSkip("set RINGCORE_PYTHON to the backend's Python to run the cross-check")
        }
        let w = World()
        for i in 0 ..< 90 { w.health.walked.append((Self.date("2026-09-26T12:00:00Z") + Double(i) * 86_400 - (i == 89 ? 14_400 : 0), Double(1000 + i))) }
        w.health.trained = [Self.workout(1, kilocalories: 300, metres: 5000), Self.workout(2, "2026-12-22T18:00:00Z", type: 63)]
        await w.model.connect()
        w.health.walked[88].1 = 7
        w.health.trained.removeFirst()
        w.pass(Self.quarter)
        await w.model.cameToFront()
        XCTAssertEqual(w.server.bodies.count, 2)

        let transport = ScriptedTransport([plain(204)])
        _ = await ServerClient(address: testAddress, token: testToken, transport: transport).sendHealth(w.server.bodies[0])
        let request = try XCTUnwrap(transport.requests.first)
        let asked: [String: Any] = ["target": request.url.path, "headers": request.headers,
                                    "bodies": w.server.bodies.map { String(decoding: $0, as: UTF8.self) },
                                    "types": (0 ... 90).map { HealthModel.typeName($0) }]
        let answers = try ServerContractCrossCheckTests.backend(python, Self.healthScript, input: Array(try JSONSerialization.data(withJSONObject: asked)))
        XCTAssertEqual(answers["status"] as? [Int], [204, 204])
        XCTAssertEqual(answers["types"] as? [String], [])
        XCTAssertEqual(answers["max"] as? [Int], [HealthModel.firstDays, HealthModel.maxWorkouts, HealthModel.maxSteps, HealthModel.maxAmount, HealthModel.maxSeconds])
        let rows = try XCTUnwrap(answers["rows"] as? [[[[Any]]]])
        let steps = rows[1][0], workouts = rows[1][1]
        XCTAssertEqual(steps.count, 90)
        XCTAssertEqual(steps[0][1] as? Int, 1000)
        XCTAssertEqual(steps[88].prefix(2).map { "\($0)" }, ["2026-12-23", "7"])
        XCTAssertEqual(steps[89][2] as? Int, 1089, "today, so far")
        XCTAssertTrue(steps[89][1] is NSNull)
        XCTAssertEqual(rows[0][1].count, 2)
        XCTAssertEqual(workouts.count, 1)
        XCTAssertEqual(workouts[0][2 ... 4].map { "\($0)" }, ["2026-12-22 18:00:00.000000", "2026-12-22 18:30:00.000000", "high_intensity_interval_training"])
    }
    #endif
}
