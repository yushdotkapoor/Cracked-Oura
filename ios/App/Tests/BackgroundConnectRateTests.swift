// How often the background sync connects when iOS, the ring, the phone's clock or Bluetooth misbehaves (review of the
// delayed connect: F1 to F4, with its probes P2 to P5, P7 and P8; P1 and P6 are in BackgroundLinksTests). Each connect
// costs the ring's battery, so each fault needs a bound that holds for a whole night.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

final class BackgroundConnectRateTests: XCTestCase {
    typealias W = BackgroundWorld

    /// What each sync session comes to.
    private enum Sync { case ok, fails, skipped }

    private struct Rate: Equatable {
        /// The most in any 60 minutes: connects that reached the ring, and connects armed.
        var connects: Int
        var arms: Int
    }

    private func world(_ sync: Sync = .ok, nextAttemptMs: UInt64 = 0, _ faults: FakeLinks.Faults = .init()) throws -> W {
        let w = try W()
        try w.addRing("RINGA", nextAttemptMs: nextAttemptMs, ok: sync == .ok)
        w.links.dropsEveryLink = sync == .fails
        w.keys.unreadable = sync == .skipped
        w.links.faults = faults
        return w
    }

    /// Runs `hours` hours in steps of a second, the ring always in range. `awake`: the app's timers fire too, as when iOS
    /// never suspends it, which costs the most. `each` runs in every second before iOS does.
    private func rate(_ w: W, hours: Int, awake: Bool = true, each: (Int) -> Void = { _ in }) async -> Rate {
        var connects: [Int] = [], arms: [Int] = []
        w.coordinator.start()
        for second in 0 ..< hours * 3600 {
            if awake { w.timers.fireDue() }
            each(second)
            var turns = 0
            while w.links.step() {
                await w.coordinator.idle()
                turns += 1
                guard turns < 20 else {
                    XCTFail("a loop: \(turns) connects in one second, \(second) s in")
                    return Rate(connects: .max, arms: .max)
                }
            }
            connects += Array(repeating: second, count: w.links.connects - connects.count)
            arms += Array(repeating: second, count: w.links.armCount - arms.count)
            w.clock.pass(1000)
        }
        func most(_ times: [Int]) -> Int { times.map { at in times.filter { (at ..< at + 3600).contains($0) }.count }.max() ?? 0 }
        return Rate(connects: most(connects), arms: most(arms))
    }

    // MARK: The most connects in an hour, over 12 hours

    func testIOSKeepsTheDelay() async throws {
        for awake in [true, false] {
            let w = try world()
            let rate = await rate(w, hours: 12, awake: awake)
            XCTAssertEqual(rate, Rate(connects: 1, arms: 2), "awake: \(awake)")
            XCTAssertEqual(w.ok("RINGA").runs.count, 4, "a sync every 3 hours")
        }
    }

    func testEverySessionOrEveryConnectFails() async throws {
        var refuses = FakeLinks.Faults()
        refuses.refuses = true
        for (sync, faults) in [(Sync.fails, FakeLinks.Faults()), (.ok, refuses)] {
            let rate = await rate(try world(sync, faults), hours: 12)
            XCTAssertEqual(rate, Rate(connects: 4, arms: 5), "\(sync): at 0, 1, 6 and 21 minutes")
        }
    }

    /// P4 and P8: each next attempt costs at most two connects that came early; once they have come, only the app's timer or
    /// an arming moment connects again.
    func testIOSIgnoresTheDelay() async throws {
        var ignores = FakeLinks.Faults()
        ignores.ignoresDelay = true
        let ok = try world(.ok, ignores)
        let okRate = await rate(ok, hours: 12)
        XCTAssertEqual(okRate, Rate(connects: 3, arms: 3))
        XCTAssertEqual(ok.ok("RINGA").runs.count, 4, "with its timers the app syncs every 3 hours all the same")
        let failing = await rate(try world(.fails, ignores), hours: 12)
        XCTAssertEqual(failing, Rate(connects: 12, arms: 12), "four attempts, each with two early ones")
        var both = ignores
        both.refuses = true
        let refused = await rate(try world(.ok, both), hours: 12)
        XCTAssertEqual(refused, Rate(connects: 12, arms: 12), "the same when the connects themselves fail")
        let skipped = await rate(try world(.skipped, ignores), hours: 12)
        XCTAssertEqual(skipped, Rate(connects: 1, arms: 1))

        for sync in [Sync.ok, .fails] {
            let w = try world(sync, ignores)
            _ = await rate(w, hours: 12, awake: false)
            XCTAssertEqual(w.links.connects, 3, "\(sync), suspended: none after the first three")
        }
    }

    /// P2: iOS does not know the ring's identifier. No connect reaches the ring.
    func testEveryConnectFailsAtOnce() async throws {
        var unknown = FakeLinks.Faults()
        unknown.failsAtOnce = true
        let w = try world(.ok, unknown)
        w.coordinator.start()
        var failures = 0
        while failures < 500, w.links.step() { failures += 1 }
        XCTAssertEqual(failures, 3, "at one instant")
        let hour = await rate(try world(.ok, unknown), hours: 12)
        XCTAssertEqual(hour, Rate(connects: 0, arms: 12), "four attempts, each with two that fail early")
    }

    /// The phone's clock is set back by half an hour every 10 minutes: the syncs still come every 3 hours of real time.
    func testTheClockIsSetBackAgainAndAgain() async throws {
        let w = try world()
        let rate = await rate(w, hours: 12, awake: false) { second in
            if second % 600 == 599 { w.clock.setBack(30 * W.minute) }
        }
        XCTAssertEqual(rate, Rate(connects: 1, arms: 2))
        XCTAssertEqual(w.ok("RINGA").runs.count, 4)
    }

    /// Bluetooth goes off and on every minute: iOS forgets its connects, and each "on" is an arming moment.
    func testBluetoothTogglesEveryMinute() async throws {
        var ignores = FakeLinks.Faults()
        ignores.ignoresDelay = true
        for (faults, expected) in [(FakeLinks.Faults(), 1), (ignores, 63)] {
            let w = try world(.ok, faults)
            let rate = await rate(w, hours: 4, awake: false) { second in
                guard second % 60 == 59 else { return }
                w.links.dropDelayed("RINGA")
                w.coordinator.recheckArming()
            }
            XCTAssertEqual(rate.connects, expected, "if iOS ignores the delay too, the first three and one for each time it comes on")
        }
    }

    // MARK: A connect before its time

    /// P3: iOS ignores the delay, a 1-minute back-off runs and the ring key cannot be read, so each session is skipped.
    func testSkippedSessionsDoNotFollowEachOther() async throws {
        var ignores = FakeLinks.Faults()
        ignores.ignoresDelay = true
        let w = try world(.skipped, nextAttemptMs: W.start + W.minute, ignores)
        w.coordinator.start()
        for _ in 0 ..< 60 {
            _ = w.links.step()
            await w.coordinator.idle()
            w.clock.pass(1000)
        }
        XCTAssertEqual(w.links.connects, 2)

        // One that comes late enough to count: its skipped session arms nothing either.
        let late = try world(.skipped, nextAttemptMs: W.start + W.minute)
        late.coordinator.start()
        late.clock.pass(40_000)
        XCTAssertTrue(late.links.iOSConnects("RINGA", early: true))
        await late.coordinator.idle()
        XCTAssertEqual(late.counters.sessionsSkipped, 1)
        XCTAssertEqual(late.links.armCount, 1)
    }

    /// F4: after one early connect the next is armed again, once for each next attempt; after the next sync once more.
    func testOneEarlyConnectDoesNotEndTheBackgroundSync() async throws {
        let w = try world(nextAttemptMs: W.start + 3 * W.hour)
        w.coordinator.start()
        for n in UInt64(1) ... 3 {
            XCTAssertTrue(w.links.iOSConnects("RINGA", early: true))
            XCTAssertEqual(w.links.delayedUntil("RINGA"), W.start + n * 3 * W.hour, "armed again for the same time")
            w.clock.set(W.start + n * 3 * W.hour)
            XCTAssertTrue(w.links.iOSConnects("RINGA"))
            await w.coordinator.idle()
        }
        XCTAssertEqual(w.ok("RINGA").runs.count, 3)
        XCTAssertTrue(w.links.iOSConnects("RINGA", early: true))
        XCTAssertTrue(w.links.iOSConnects("RINGA", early: true))
        XCTAssertEqual(w.counters.pendingConnects, 0, "no second one")
        XCTAssertEqual(w.counters.connectedPeripherals, 0)
    }

    /// G1: the same after one early failure, such as a late answer to the driver's own cancel. A second one for the same next
    /// attempt, or an early connect after it, arms nothing.
    func testOneEarlyFailureDoesNotEndTheBackgroundSync() async throws {
        let w = try world(nextAttemptMs: W.start + 3 * W.hour)
        w.coordinator.start()
        for n in UInt64(1) ... 2 {
            w.clock.pass(W.hour)
            w.links.faults.failsAtOnce = true
            XCTAssertTrue(w.links.step())
            w.links.faults.failsAtOnce = false
            XCTAssertEqual(try w.ring("RINGA").retryStep, 0, "no attempt")
            XCTAssertEqual(w.links.delayedUntil("RINGA"), W.start + n * 3 * W.hour, "armed again for the same time")
            w.clock.set(W.start + n * 3 * W.hour)
            XCTAssertTrue(w.links.iOSConnects("RINGA"))
            await w.coordinator.idle()
            XCTAssertEqual(w.ok("RINGA").runs.count, Int(n))
        }
        w.links.faults.failsAtOnce = true
        XCTAssertTrue(w.links.step())
        XCTAssertTrue(w.links.iOSConnects("RINGA", early: true))
        XCTAssertEqual(w.counters.pendingConnects, 0)
    }

    /// F7, M12: up to a minute early counts as on time, and so does the failure of such a connect.
    func testAMinuteEarlyIsOnTime() async throws {
        for (leftMs, onTime) in [(UInt64(61_000), false), (59_000, true)] {
            let w = try world(nextAttemptMs: W.start + 3 * W.hour)
            w.coordinator.start()
            w.clock.pass(3 * W.hour - leftMs)
            XCTAssertTrue(w.links.iOSConnects("RINGA", early: true))
            await w.coordinator.idle()
            XCTAssertEqual(w.ok("RINGA").runs.count, onTime ? 1 : 0, "\(leftMs) ms early")

            let failing = try world(nextAttemptMs: W.start + 3 * W.hour)
            failing.links.faults.failsAtOnce = true
            failing.coordinator.start()
            failing.clock.pass(3 * W.hour - leftMs)
            XCTAssertTrue(failing.links.step())
            XCTAssertEqual(try failing.ring("RINGA").retryStep, onTime ? 1 : 0)
            XCTAssertEqual(failing.links.delayedUntil("RINGA"), onTime ? failing.clock.real + W.minute : W.start + 3 * W.hour)
        }
    }

    /// With no monotonic clock the phone's time decides.
    func testWithoutAMonotonicClockThePhonesTimeDecides() async throws {
        let w = try world(nextAttemptMs: W.start + 3 * W.hour)
        w.clock.set(W.start, monotonic: nil)
        w.coordinator.start()
        XCTAssertTrue(w.links.iOSConnects("RINGA", early: true))
        await w.coordinator.idle()
        XCTAssertEqual(w.ok("RINGA").runs, [])
        w.clock.set(W.start + 3 * W.hour, monotonic: nil)
        XCTAssertTrue(w.links.iOSConnects("RINGA"))
        await w.coordinator.idle()
        XCTAssertEqual(w.ok("RINGA").runs.count, 1)

        // Not for a connect armed for now.
        try w.setNextAttempt("RINGA", w.now)
        w.coordinator.recheckArming()
        w.clock.set(w.now - W.hour, monotonic: nil)
        w.links.seen("RINGA")
        await w.coordinator.idle()
        XCTAssertEqual(w.ok("RINGA").runs.count, 2)
    }

    /// The two log lines about one wait give the same number, rounded up as the driver does.
    func testBothLogLinesRoundTheWaitUp() throws {
        let w = try world(nextAttemptMs: W.start + 59_001)
        w.coordinator.start()
        for line in ["not due: the next attempt is in 60 s", "armed a connect in 60 s"] {
            XCTAssertTrue(w.log.lines.contains { $0.contains(line) }, "\(line): \(w.log.lines)")
        }
    }

    // MARK: The phone's clock set back

    /// P5: the delayed connect comes at its time, though the phone's clock says it is an hour early. P5b: a connect for now,
    /// pending while the ring was out of range. Both sync, and a failure on time steps the back-off as ever.
    func testAClockSetBackLosesNoSync() async throws {
        let delayed = try world(nextAttemptMs: W.start + 3 * W.hour)
        delayed.coordinator.start()
        delayed.clock.setBack(W.hour)
        delayed.clock.pass(3 * W.hour)
        XCTAssertTrue(delayed.links.iOSConnects("RINGA"))
        await delayed.coordinator.idle()
        XCTAssertEqual(delayed.ok("RINGA").runs.count, 1)
        XCTAssertEqual(delayed.links.delayed, ["RINGA"])

        let outOfRange = try world(nextAttemptMs: W.start)
        outOfRange.coordinator.start()
        outOfRange.clock.setBack(W.hour)
        outOfRange.links.seen("RINGA")
        await outOfRange.coordinator.idle()
        XCTAssertEqual(outOfRange.ok("RINGA").runs.count, 1)

        let failing = try world(nextAttemptMs: W.start + 3 * W.hour)
        failing.links.faults.refuses = true
        failing.coordinator.start()
        failing.clock.setBack(W.hour)
        failing.clock.pass(3 * W.hour)
        XCTAssertTrue(failing.links.step())
        XCTAssertEqual(try failing.ring("RINGA").retryStep, 1)
        XCTAssertEqual(failing.links.delayedUntil("RINGA"), failing.clock.real + W.minute)
    }

    // MARK: A pause that ends, and the gate

    /// P7: the session fills the outbox, which pauses the sync; its own upload makes room.
    func testAPauseThatTheUploadEndsLeavesTheNextConnectArmed() async throws {
        let w = try world()
        let store = w.store
        w.ok("RINGA").during = { serial in
            _ = try? store.update(sealing: [(id: "b1", body: sealedBatch("b1", serial: serial))]) { state in
                state.outbox.append(OutboxEntry(batchId: "b1", serial: serial, file: "b1.orb", attempts: 0, nextTryMs: 0,
                                                fetchedAtMs: 0, ownClockRecords: 0, tzAtMs: []))
                state.drainPause = Pause(reason: StateStore.pauseOutboxFull, atMs: 1)
            }
        }
        let outbox = StateOutbox(state: store, files: w.files, pauseCleared: { [links = w.links] in links.coordinator?.recheckArming() })
        let coordinator = BackgroundCoordinator(
            state: store, gate: w.gate, links: w.links, clock: w.clock, log: w.log, sessions: { [unowned w] in w.session($0) },
            upload: { _ = try? outbox.recordUploadResult(batchId: "b1", action: .done, newCount: nil, nowMs: 1) }, wake: w.timers.wake)
        w.links.coordinator = coordinator
        coordinator.start()
        w.links.seen("RINGA")
        await coordinator.idle()
        XCTAssertNil(try store.read().drainPause)
        XCTAssertEqual(w.links.delayedUntil("RINGA"), W.start + 3 * W.hour)
    }

    /// F7, M6: while the wizard waits for the gate or holds it, no delayed connect is even armed and withdrawn.
    func testNoDelayedConnectIsArmedWhileTheWizardWaitsOrRuns() async throws {
        let w = try world(nextAttemptMs: W.start + W.hour)
        XCTAssertEqual(w.gate.beginSession(serial: "BUSY", fromPairing: false), .started)
        let wizard = Task { await w.gate.enterPairing() }
        await waitUntil("the gate to wait") { w.gate.pairingWaits }
        w.coordinator.start()
        XCTAssertEqual(w.links.events, [])
        w.gate.endSession(serial: "BUSY")
        _ = await wizard.value
        w.coordinator.recheckArming()
        XCTAssertEqual(w.links.events, [])
        w.gate.leavePairing()
        XCTAssertEqual(w.links.delayed, ["RINGA"])
    }
}
