// METRICS-1: the low battery alert, the drain's sensor reads and the owner's switch, on the SimRing.

import XCTest
@testable import RingCore

private let reads: [[UInt8]] = [[0x2f, 0x02, 0x20, 0x0b], [0x2f, 0x02, 0x20, 0x04], [0x2f, 0x02, 0x20, 0x03]]

private func isSwitch(_ w: [UInt8]) -> Bool { w.starts(with: [0x2f, 0x03, 0x22]) && w[3] != 0x02 }

final class BatteryAlertTests: XCTestCase {
    /// The alerts each of `levels` raises, from an entry whose saved level is `saved` (as before the flag existed).
    private func alerts(_ saved: Int?, _ levels: [Int]) -> [Bool] {
        var ring = CodecStateTests.bareRing()
        ring.batteryPercent = saved
        return levels.map { ring.takeBattery(percent: $0, atMs: 1) }
    }

    func testWhenTheOwnerIsTold() {
        XCTAssertEqual(alerts(21, [20]), [true])
        XCTAssertEqual(alerts(21, [19]), [true])
        XCTAssertEqual(alerts(20, [19]), [false], "it was already low")
        XCTAssertEqual(alerts(nil, [15]), [true])
        XCTAssertEqual(alerts(nil, [21, 20, 21, 20, 24, 20]), [false, true, false, false, false, false], "flicker tells once")
        XCTAssertEqual(alerts(21, [20, 19, 10, 0]), [true, false, false, false])
        XCTAssertEqual(alerts(21, [20, 24, 20, 25, 20]), [true, false, false, false, true], "25 arms it again")
        XCTAssertEqual(alerts(20, [25, 20]), [false, true])
        XCTAssertEqual(alerts(100, [100, 0]), [false, true])
    }

    func testALevelOver100IsNoLevel() {
        XCTAssertEqual(alerts(nil, [101, 255, 20]), [false, false, true])
        XCTAssertEqual(alerts(21, [20, 255, 20]), [true, false, false], "it does not arm it again")
        XCTAssertEqual(alerts(15, [101, 14]), [false, false])
        XCTAssertEqual(alerts(255, [20]), [true])
    }

    func testASessionTellsOnceAndLogsNoLevel() {
        let w = DrainWorld()
        w.setRing { $0.batteryPercent = 21 }
        for percent: UInt8 in [20, 21, 20, 19] {
            w.ring.batteryPercent = percent
            XCTAssertEqual(w.session(), .ok)
            XCTAssertEqual(w.ringState.batteryPercent, Int(percent))
        }
        XCTAssertEqual(w.notifier.kinds, ["battery_low"])
        XCTAssertEqual(w.notifier.texts.first, "Your ring's battery is low: 20%. Charge it soon.")
        XCTAssertFalse(w.log.lines.contains { $0.lowercased().contains("battery") || $0.contains("%") }, "\(w.log.lines)")
        // The flag is in state.json: a relaunched app does not tell again.
        w.relaunchApp()
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.notifier.kinds.count, 1)
    }

    func testALevelThatCouldNotBeSavedTellsAtTheNextSession() {
        let w = DrainWorld()
        w.ring.batteryPercent = 15
        w.sink.onSealed = { _ in w.faulty.refuse = { $0.hasSuffix("state.json") } }   // from FINAL on
        _ = w.session()
        XCTAssertEqual(w.notifier.kinds.count, 0)
        w.faulty.refuse = nil
        w.sink.onSealed = nil
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.notifier.kinds, ["battery_low"])
    }
}

final class SensorReadTests: XCTestCase {
    private func lines(_ w: DrainWorld) -> [String] { w.log.lines.filter { $0.contains("sensor") } }

    func testAnOrdinarySyncReadsTheThreeModesOnceAfterItsData() {
        let w = DrainWorld()
        w.ring.add(5)
        w.ring.sensorModes = [0x0b: 1, 0x04: 0, 0x03: 3]
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.lastEnd, .caughtUp)
        XCTAssertEqual(Array(w.ring.writes.suffix(3)), reads, "after every other write")
        XCTAssertEqual(w.ring.writes.filter { reads.contains($0) }.count, 3)
        XCTAssertEqual(w.ringState.sensors?.mapValues(\.mode), ["steps": 1, "blood_oxygen": 0, "workout_heart_rate": 3])
        XCTAssertNotNil(w.ringState.sensors?["steps"]?.atMs)
        XCTAssertEqual(lines(w), ["drain: sensor steps: mode 1, status 0, state 2, sub 0; last switch: ack none, attempts 0",
                                  "drain: sensor blood oxygen: mode 0, status 0, state 2, sub 0; last switch: ack none, attempts 0",
                                  "drain: sensor workout heart rate: mode 3, status 0, state 2, sub 0; last switch: ack none, attempts 0"])
    }

    /// Silence, refusals, odd replies and a lost link: the sync ends as without them, unlatched, its data saved, within 3 s,
    /// and what was known of the sensors stays.
    func testReadsThatFailChangeNothingOfTheSync() {
        let known = ["steps": SensorState(mode: 1, atMs: 7, ack: "0", attempts: 1)]
        func run(_ mode: SimRing.SensorMode) -> (DrainWorld, UInt64) {
            let w = DrainWorld()
            w.ring.add(5)
            w.setRing { $0.sensors = known }
            w.ring.sensorRead = { _ in mode }
            XCTAssertEqual(w.session(), .ok, "\(mode)")
            XCTAssertEqual(w.lastEnd, .caughtUp)
            XCTAssertNil(w.state.syncLatch, "\(mode)")
            XCTAssertEqual(w.notifier.kinds.count, 0)
            XCTAssertEqual(w.ringState.retryStep, 0)
            XCTAssertTrue(w.batches().contains { $0.isFinal })
            XCTAssertFalse(w.ring.writes.contains(where: isSwitch))
            return (w, w.now)
        }
        let (_, normal) = run(.ok)
        for (mode, said, asked) in [(SimRing.SensorMode.silence, "no reply", 3), (.refuse(1), "refused 1", 3), (.drop, "link lost", 1),
                                    (.raw([0x2f, 0x03, 0x21, 0x0b, 0x01]), "odd reply, 3 bytes", 3),
                                    (.raw([0x2f, 0x06, 0x21, 0x05, 1, 0, 2, 0]), "no reply", 3), (.raw([0xff]), "no reply", 3)] {
            let (w, ended) = run(mode)
            XCTAssertLessThanOrEqual(ended, normal + 3_000, "\(mode)")
            XCTAssertEqual(w.ringState.sensors, known, "\(mode)")
            XCTAssertEqual(lines(w).first, "drain: sensor steps: \(said); last switch: ack 0, attempts 1")
            XCTAssertEqual(w.ring.writes.filter { reads.contains($0) }.count, asked, "\(mode)")
        }
    }

    func testOneSilentSensorDoesNotHideTheOthers() {
        let w = DrainWorld()
        w.ring.sensorRead = { $0 == 0x04 ? .silence : .ok }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ringState.sensors.map { Set($0.keys) }, ["steps", "workout_heart_rate"])
    }

    func testTheWizardsSyncAndOneThatYieldsReadNothing() {
        let pairing = DrainWorld()
        XCTAssertEqual(pairing.session(fromPairing: true), .ok)
        let expired = DrainWorld()
        expired.ring.add(5)
        XCTAssertEqual(expired.session(finishSoon: { true }), .ok)
        for w in [pairing, expired] {
            XCTAssertFalse(w.ring.writes.contains { reads.contains($0) || isSwitch($0) })
            XCTAssertNil(w.ringState.sensors)
        }
    }

    /// CR4's re-read reads no sensors; the ordinary sync after it does.
    func testTheResetReReadReadsNothing() {
        let w = DrainWorld()
        w.ring.add(5)
        XCTAssertEqual(w.session(), .ok)
        w.setRing { $0.sensors = nil }
        var read = DrainEngine.ResetRead(fromMs: 0, id: "")
        w.setRing { read = DrainEngine.beginResetRead(&$0) }
        let before = w.ring.writes.count
        XCTAssertEqual(w.session(resetRead: read), .ok)
        XCTAssertEqual(w.lastEnd, .caughtUp, "nothing but the re-read keeps the sensors from being read")
        XCTAssertFalse(w.ring.writes.dropFirst(before).contains { reads.contains($0) })
        XCTAssertNil(w.ringState.sensors)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ringState.sensors?.count, 3)
    }

    /// The background time running out, or a wizard that comes, during the first read: only that one is sent.
    func testAnExpiryOrAWizardDuringTheReadsEndsThem() {
        for wizard in [false, true] {
            let w = DrainWorld(), asked = ResultBox<Bool>(), entered = ResultBox<SessionGate.Entry>()
            let gate = w.gate, executor = w.sim.executor
            w.ring.sensorRead = { _ in
                guard asked.value == nil else { return .silence }
                asked.set(true)
                if wizard { _ = executor.start { entered.set(await gate.enterPairing()) } }
                return .silence   // its second lets the wizard wait before the next read
            }
            XCTAssertEqual(w.session(finishSoon: { !wizard && asked.value == true }), .ok)
            XCTAssertEqual(w.lastEnd, .caughtUp, "it came after FINAL")
            XCTAssertEqual(w.ring.writes.filter { reads.contains($0) }, [reads[0]], wizard ? "a wizard" : "an expiry")
            XCTAssertEqual(entered.value, wizard ? .entered : nil)
        }
    }

    /// A state that cannot be saved then: the older values stay, and the sync still ended ok.
    func testModesThatCannotBeSaved() {
        let w = DrainWorld()
        w.sink.onSealed = { id in
            w.noteSealed()
            if w.sealed[id]?.isFinal == true { w.faulty.refuse = { $0.hasSuffix("state.json") } }   // after FINAL's commit
        }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertNil(w.ringState.sensors)
        XCTAssertTrue(w.log.lines.contains("drain: sensors: not saved"))
    }
}

final class SensorSwitchTests: XCTestCase {
    private func change(_ w: DrainWorld, _ sensor: RingSensor = .steps, on: Bool = true,
                        file: StaticString = #filePath, line: UInt = #line) -> SensorSwitch {
        let session = w.live()
        guard let did = w.sim.run({ await session.switchSensor(sensor, on: on) }) else {
            XCTFail("the switch never ended", file: file, line: line)
            return SensorSwitch(sensor, on: on)
        }
        XCTAssertFalse(w.ring.connected, file: file, line: line)
        XCTAssertEqual(w.ring.refusedWrites.count, 0, file: file, line: line)
        XCTAssertLessThanOrEqual(w.ring.writes.filter(isSwitch).count, 1, "sent once at most", file: file, line: line)
        XCTAssertNil(w.state.syncLatch, file: file, line: line)
        return did
    }

    func testEachSensorOnAndOff() {
        for sensor in RingSensor.allCases {
            for on in [true, false] {
                let w = DrainWorld()
                w.ring.sensorModes[sensor.id] = on ? 0 : 1
                let did = change(w, sensor, on: on)
                XCTAssertEqual(did.ack, .status(0))
                XCTAssertEqual(did.readBack, .mode(on ? 1 : 0, rest: [0, 2, 0]))
                XCTAssertEqual(did.end, .stopped)
                XCTAssertEqual(Array(w.ring.writes.suffix(2)), [[0x2f, 0x03, 0x22, sensor.id, on ? 1 : 0], [0x2f, 0x02, 0x20, sensor.id]])
                XCTAssertEqual(w.ring.writes.count, 4, "nonce, authentication, the switch, the read-back")
                let state = w.ringState.sensors?[sensor.rawValue]
                XCTAssertEqual(state?.mode, on ? 1 : 0)
                XCTAssertEqual(state?.ack, "0")
                XCTAssertEqual(state?.attempts, 1)
                XCTAssertEqual(w.ringState.sensors?.count, 1, "the others are untouched")
                XCTAssertEqual(w.log.lines.last, "ble: sensor \(sensor.name): switch \(on ? "on" : "off") sent, ack 0"
                    + ", read back: mode \(on ? 1 : 0), status 0, state 2, sub 0, attempts 1, ended: stopped")
            }
        }
    }

    /// Every ack but 0, a refused command and silence: never sent again, read back all the same, and the read-back is kept,
    /// also when it contradicts the ack.
    func testEveryAckIsReadBack() {
        for ack: UInt8 in [1, 2, 3, 4, 5, 6, 0xff] {
            for takes in [false, true] {
                let w = DrainWorld()
                (w.ring.sensorAck, w.ring.sensorTakes) = (ack, takes)
                let did = change(w)
                XCTAssertEqual(did.ack, .status(ack))
                XCTAssertEqual(did.readBack?.mode, takes ? 1 : 0)
                XCTAssertEqual(w.ringState.sensors?["steps"]?.mode, takes ? 1 : 0)
                XCTAssertEqual(w.ringState.sensors?["steps"]?.ack, "\(ack)")
            }
        }
        for (mode, ack, text) in [(SimRing.SensorMode.refuse(4), SensorAck.refused(4), "refused 4"), (.silence, .none, "no reply"),
                                  (.raw([0x2f, 0x02, 0x23, 0x0b]), .none, "no reply"), (.raw([0x2f, 0x03, 0x23, 0x04, 0]), .none, "no reply")] {
            let w = DrainWorld()
            (w.ring.sensorSwitch, w.ring.sensorTakes) = (mode, false)
            let did = change(w)
            XCTAssertEqual(did.ack, ack)
            XCTAssertEqual(did.readBack?.mode, 0)
            XCTAssertEqual(w.ringState.sensors?["steps"]?.ack, text)
        }
        let ignored = DrainWorld()   // acked, not taken
        ignored.ring.sensorTakes = false
        XCTAssertEqual(change(ignored).readBack?.mode, 0)
        XCTAssertEqual(ignored.ringState.sensors?["steps"]?.mode, 0)
    }

    /// The link lost, or silence, between the switch and the read-back: the older mode stays with its time, the ring is due
    /// so that a sync reads it, and that sync sends no switch.
    func testNoReadBack() {
        for (mode, answer, end) in [(SimRing.SensorMode.drop, SensorAnswer.lost, LiveEnd.linkLost), (.silence, .silent, .stopped), (.refuse(2), .refused(2), .stopped)] {
            let w = DrainWorld()
            w.setRing {
                $0.sensors = ["steps": SensorState(mode: 0, atMs: 7)]
                $0.nextAttemptMs = w.now + 3_600_000
            }
            w.ring.sensorRead = { _ in mode }
            let did = change(w)
            XCTAssertEqual([did.ack], [.status(0)])
            XCTAssertEqual(did.readBack, answer)
            XCTAssertEqual(did.end, end)
            XCTAssertEqual(w.ringState.sensors?["steps"], SensorState(mode: 0, atMs: 7, ack: "0", attempts: 1))
            XCTAssertLessThanOrEqual(w.ringState.nextAttemptMs, w.now)
            w.ring.sensorRead = { _ in .ok }
            XCTAssertEqual(w.session(), .ok)
            XCTAssertEqual(w.ringState.sensors?["steps"]?.mode, 1)
            XCTAssertEqual(w.ring.writes.filter(isSwitch).count, 1, "nothing switches again")
        }
    }

    func testALinkLostAtTheSwitch() {
        for dropped in [true, false] {
            let w = DrainWorld()
            if dropped { w.ring.sensorSwitch = .drop } else { w.ring.failWrite = 3 }
            let did = change(w)
            XCTAssertTrue(did.sent)
            XCTAssertEqual(did.end, .linkLost)
            XCTAssertEqual(did.readBack, .lost)
            XCTAssertNil(w.ringState.sensors?["steps"]?.mode)
            XCTAssertEqual(w.ringState.sensors?["steps"]?.ack, "no reply")
        }
    }

    /// What keeps the switch from the ring sends nothing and changes nothing.
    func testWhatSendsNothing() {
        let far = DrainWorld()
        far.ring.connectMode = .fail
        XCTAssertEqual(change(far).end, .connectFailed)
        let noKey = DrainWorld()
        noKey.keys.remove(serial: noKey.serial)
        XCTAssertEqual(change(noKey).end, .noRing)
        let wizard = DrainWorld()
        wizard.enterPairing()
        XCTAssertEqual(change(wizard).end, .busy)
        let stopped = DrainWorld(), session = stopped.live()
        session.stop()
        XCTAssertEqual(stopped.sim.run({ await session.switchSensor(.steps, on: true) })?.end, .stopped)
        let unsaved = DrainWorld()
        unsaved.faulty.refuse = { $0.hasSuffix("state.json") }
        XCTAssertEqual(change(unsaved).end, .stateFailed)
        for w in [far, noKey, wizard, stopped, unsaved] {
            XCTAssertFalse(w.ring.writes.contains(where: isSwitch))
            XCTAssertNil(w.ringState.sensors)
        }
    }

    func testALiveSessionGivesWayAndStopsItsStreams() {
        let w = DrainWorld(), box = ResultBox<LiveSummary>()
        w.spawnLive(w.live(), .motion, into: box)
        w.sim.runUntil(ms: w.now + 3_000)
        XCTAssertNotNil(w.ring.acmUntilMs)
        XCTAssertEqual(change(w).readBack?.mode, 1)
        XCTAssertEqual(box.value?.end, .sync)
        XCTAssertNil(w.ringState.liveCleanup)
        XCTAssertFalse(w.ring.heartRateLive)
    }

    /// Nothing but the owner's switch turns a sensor on: a pairing's first sync, ordinary syncs, live sessions, a cleanup,
    /// a relaunch and a ring that was reset to its factory state send no switch.
    func testNothingElseSwitches() {
        let w = DrainWorld()
        w.ring.add(5)
        XCTAssertEqual(w.session(fromPairing: true), .ok)
        XCTAssertEqual(w.session(), .ok)
        for kind in [LiveKind.motion, .heartRate, .both] { _ = w.runLive(w.live(), kind, limitMs: 3_000) }
        w.setRing { $0.liveCleanup = "motion" }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertFalse(w.ring.writes.contains(where: isSwitch))
        XCTAssertEqual(change(w).readBack?.mode, 1)
        w.ring.sensorModes[0x0b] = 0   // the ring lost it
        w.relaunchApp()
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ringState.sensors?["steps"]?.mode, 0)
        XCTAssertEqual(w.ring.writes.filter(isSwitch).count, 1, "the owner's one")
    }
}
