// METRICS-1: the Sensors card's texts and taps, and the app's switch over the fake Bluetooth driver.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class SensorsModelTests: XCTestCase {
    private func world(_ sensors: [String: SensorState]? = nil) throws -> UIAppScreensTests.World {
        let w = try UIAppScreensTests.World()
        try w.addRing("RINGB", peripheralId: BackgroundLinksTests.ringB)
        try w.services.state.update {
            $0.rings["RINGB"]!.nextAttemptMs = UIAppScreensTests.start + 3_600_000   // synced: no sync goes first
            $0.rings["RINGB"]!.sensors = sensors
        }
        return w
    }

    func testWhatEachRowShows() throws {
        let cases: [(SensorState?, String, [Bool])] = [
            (nil, "Not read yet.", [true, false]),
            (SensorState(mode: 0, atMs: 5), "Off, reported T5.", [true]),
            (SensorState(mode: 1, atMs: 5, ack: "0", attempts: 1), "On, reported T5.", [false]),
            (SensorState(mode: 3, atMs: 5), "Unknown: the ring reported a mode this app does not know, reported T5.", [true, false]),
            (SensorState(ack: "1", attempts: 1), "Not supported by this ring.", [true, false]),
            (SensorState(mode: 0, atMs: 5, ack: "1", attempts: 1), "Off, reported T5. The ring says it does not support this.", [true]),
            (SensorState(mode: 1, atMs: 5, ack: "1", attempts: 1), "On, reported T5.", [false]),
        ]
        for (said, text, offers) in cases {
            let w = try world(said.map { ["blood_oxygen": $0] })
            let model = SensorsModel(state: w.services.state, change: { SensorSwitch($0, on: $1) }, time: { "T\($0)" })
            XCTAssertEqual(model.rows.map(\.title), ["Steps", "Blood oxygen", "Workout heart rate"])
            XCTAssertEqual(model.rows[1].state, text)
            XCTAssertEqual(model.rows[1].offers, offers, text)
            XCTAssertEqual(model.rows[0].state, "Not read yet.")
            XCTAssertEqual(model.rows.compactMap(\.note), [])
        }
        let none = try UIAppScreensTests.World()
        XCTAssertEqual(none.screens.sensors.rows, [], "no ring")
    }

    func testWhatATapSays() {
        func note(_ ack: SensorAck?, _ back: SensorAnswer?, on: Bool = true) -> String {
            var did = SensorSwitch(.steps, on: on)
            (did.sent, did.ack, did.readBack) = (true, ack, back)
            return SensorsModel.outcome(did)
        }
        let on = SensorAnswer.mode(1, rest: []), off = SensorAnswer.mode(0, rest: [])
        XCTAssertEqual(note(.status(0), on), "Done: the ring reports it is on.")
        XCTAssertEqual(note(.status(0), off, on: false), "Done: the ring reports it is off.")
        XCTAssertEqual(note(SensorAck.none, on), "Done: the ring reports it is on.", "the read-back decides")
        XCTAssertEqual(note(.status(0), off), "The ring accepted this, but did not change.")
        XCTAssertEqual(note(.status(1), off), "The ring says it does not support this.")
        XCTAssertEqual(note(.status(2), off), "The ring says this is not available now.")
        XCTAssertEqual(note(.status(3), off), "The ring says it is not on your finger. Put it on, then try again.")
        XCTAssertEqual(note(.status(5), off), "The ring says its battery is too low. Charge it, then try again.")
        for ack in [SensorAck.status(4), .status(6), .status(255), .refused(1)] {
            XCTAssertEqual(note(ack, off), "The ring refused, for a reason this app does not know.")
        }
        XCTAssertEqual(note(SensorAck.none, off), "The ring did not answer.")
        XCTAssertEqual(note(.status(0), .lost), "The link to the ring was lost before the app could check the change. The next sync reads it again.")
        XCTAssertEqual(note(SensorAck.none, .lost), "The link to the ring was lost before the app could check the change. The next sync reads it again.")
        XCTAssertEqual(note(.status(0), .silent), "The ring did not say whether it changed. The next sync reads it again.")
        XCTAssertEqual(note(.status(1), .silent), "The ring says it does not support this. The ring did not say whether it changed. The next sync reads it again.")
        for end in LiveEnd.allCases {
            var did = SensorSwitch(.steps, on: true)
            did.end = end
            XCTAssertTrue(SensorsModel.outcome(did).hasSuffix(" Nothing was changed."), "\(end)")
        }
    }

    /// One switch a tap, one at a time; the note goes once the ring reported again.
    func testATapSwitchesOnceAndItsNoteGoesWithTheNextReport() async throws {
        let w = try world(["steps": SensorState(mode: 0, atMs: 5)]), state = w.services.state
        let asked = LiveCollected<String>(), gate = TestSleeper()
        let model = SensorsModel(state: state, change: { sensor, on in
            asked.add("\(sensor.rawValue) \(on)")
            await gate.sleep(0)
            var did = SensorSwitch(sensor, on: on)
            (did.sent, did.ack, did.readBack) = (true, .status(3), .mode(0, rest: []))
            _ = try? state.update { $0.rings["RINGB"]!.sensors = ["steps": SensorState(mode: 0, atMs: 6, ack: "3", attempts: 1)] }
            return did
        }, time: { "T\($0)" })
        XCTAssertEqual(asked.items, [], "drawing asks for nothing")
        let tap = Task { await model.tap(.steps, on: true) }
        await waitUntil("asked") { gate.waiting == 1 }
        XCTAssertTrue(model.isAsking)
        XCTAssertEqual(model.rows[0].state, "Off, reported T5.", "what the ring said, not what was asked for")
        XCTAssertEqual(model.rows[0].note, SensorsModel.askingText)
        await model.tap(.steps, on: true)
        await model.tap(.bloodOxygen, on: true)
        XCTAssertEqual(asked.items, ["steps true"], "one at a time")
        gate.wake()
        await tap.value
        XCTAssertFalse(model.isAsking)
        XCTAssertEqual(model.rows[0].state, "Off, reported T6.")
        XCTAssertEqual(model.rows[0].note, "The ring says it is not on your finger. Put it on, then try again.")
        try state.update { $0.rings["RINGB"]!.sensors = ["steps": SensorState(mode: 1, atMs: 7, ack: "3", attempts: 1)] }
        XCTAssertEqual(model.rows[0].state, "On, reported T7.")
        XCTAssertNil(model.rows[0].note)
        XCTAssertEqual(asked.items, ["steps true"], "nothing asks again")
    }

    /// The ring's side of one accepted "blood oxygen on": its connect, authentication, the ack and the read-back.
    private func answerTheSwitch(_ w: UIAppScreensTests.World) async {
        await waitUntil("connects") { w.driver.starts.contains { $0.afterMs == 0 } }
        w.driver.emit(.ready(peripheralId: BackgroundLinksTests.ringB))
        for (n, value) in [[0x2f, 0x10, 0x2c] + [UInt8](repeating: 7, count: 15), [0x2f, 0x02, 0x2e, 0x00], [0x2f, 0x03, 0x23, 0x04, 0x00],
                           [0x2f, 0x06, 0x21, 0x04, 0x01, 0, 2, 0]].enumerated() {
            await waitUntil("write \(n + 1)") { w.driver.writes.count > n }
            w.driver.emit(.wrote(nil))
            w.driver.emit(.value(value))
        }
    }

    /// Live, kept off the ring by a switch, starts as soon as the switch ends: its back-off's wait is never woken here.
    func testLiveComesBackAtOnceAfterASwitch() async throws {
        let w = try world(), sleeper = TestSleeper(), services = w.services
        let live = LiveModel(make: { services.liveStream() }, store: GestureStore(files: LiveMemoryFiles()), sleep: { await sleeper.sleep($0) })
        services.setDrainEnded { _ in live.ringFreed() }   // as AppScreens, whose own live model really sleeps
        let tap = Task { await services.switchSensor(.bloodOxygen, on: true) }
        await waitUntil("the switch connects") { w.driver.starts.contains { $0.afterMs == 0 } }
        live.phaseChanged(active: true, background: false)
        await waitUntil("live waits for its back-off") { sleeper.waiting == 1 }
        await answerTheSwitch(w)
        await waitUntil("live connects") { w.driver.starts.filter { $0.afterMs == 0 }.count == 2 }
        XCTAssertEqual(sleeper.asked, [2_000], "by the switch's end, not by its back-off")
        live.phaseChanged(active: false, background: true)
        await waitUntil("live ended") {
            w.driver.emit(.failed(.connectFailed))
            return !live.isRunning
        }
        sleeper.wake()
        let did = await tap.value
        XCTAssertEqual(did.readBack?.mode, 1)
    }

    /// The app's own: the tap connects, authenticates, sends one switch and reads it back; the arming is checked again.
    func testTheAppsSwitch() async throws {
        let w = try world()
        let model = w.screens.sensors
        w.services.coordinator.recheckArming()   // the launch's arming: a delayed connect for the next sync
        XCTAssertEqual(w.services.links.delayed, ["RINGB"])
        let tap = Task { await model.tap(.bloodOxygen, on: true) }
        await answerTheSwitch(w)
        await waitUntil("done") { !model.isAsking }
        if model.isAsking { return w.driver.emit(.failed(.connectFailed)) }
        await tap.value
        XCTAssertEqual(w.driver.writes.map(\.bytes).suffix(2), [[0x2f, 0x03, 0x22, 0x04, 0x01], [0x2f, 0x02, 0x20, 0x04]])
        XCTAssertEqual(w.driver.writes.count, 4)
        XCTAssertEqual(model.rows[1].note, "Done: the ring reports it is on.")
        XCTAssertEqual(model.rows[1].offers, [false])
        XCTAssertEqual(try w.services.state.read().rings["RINGB"]?.sensors?["blood_oxygen"]?.mode, 1)
        XCTAssertFalse(w.services.gate.sessionRunning(serial: "RINGB"))
        XCTAssertEqual(w.services.links.delayed, ["RINGB"], "the next sync is armed again")
        XCTAssertTrue(w.log.lines.contains { $0.contains("sensor blood oxygen: switch on sent, ack 0") }, "\(w.log.lines)")
    }

    func testADueSyncAndNoRingSendNothing() async throws {
        let due = try UIAppScreensTests.World()
        try due.addRing("RINGB", peripheralId: BackgroundLinksTests.ringB)   // due now
        let did = await due.services.switchSensor(.steps, on: true)
        XCTAssertEqual(did.end, .sync)
        XCTAssertFalse(did.sent)
        let none = await (try UIAppScreensTests.World()).services.switchSensor(.steps, on: true)
        XCTAssertEqual(none.end, .noRing)
        XCTAssertEqual(due.driver.writes.count, 0)
    }

    /// The one path from a tap to a switch, in the whole app: the card's button, the model, AppServices, the session.
    func testOnlyTheTapLeadsToASwitch() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        var calls: [String: Int] = [:]
        for folder in ["Sources", "../RingCore/Sources/RingCore"] {
            let root = here.appendingPathComponent(folder)
            guard let files = FileManager.default.enumerator(atPath: root.path) else { throw XCTSkip("the sources are not readable here") }
            for case let name as String in files where name.hasSuffix(".swift") {
                let text = try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
                for call in [".setSensor(", ".switchSensor(", "sensors.tap(", "model.tap("] {
                    let n = text.components(separatedBy: call).count - 1
                    if n > 0 { calls["\(name) \(call)", default: 0] += n }
                }
            }
        }
        XCTAssertEqual(calls, ["Allowlist.swift .setSensor(": 0, "Commands.swift .setSensor(": 1, "LiveSession.swift .setSensor(": 1,
                               "UI/LiveModel.swift .switchSensor(": 1, "UI/AppScreens.swift .switchSensor(": 1,
                               "UI/OuraRingApp.swift model.tap(": 1].filter { $0.value > 0 })
    }
}
