// The background sync's rules (WP6d), on fakes: a fake clock and timers, fake links, the real StateStore,
// the real SessionGate and, where a session's own behaviour matters, the real DrainEngine. Each test names
// the acceptance item or rule it proves (design v3 WP6d; a1 I1-1 WP6d as replaced by C3-G5's list; X, Y, Z
// and V G-5; T G-5 rules 3 and 10 with T:57 as A23 section 4 point 6 words it; A21 section 1 with A23
// section 4 point 8; A23 section 3 with A28 section 7 point 11).

import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class BackgroundCoordinatorTests: XCTestCase {
    typealias W = BackgroundWorld

    /// Waits until the gate has a waiting `enterPairing()`.
    private func waitForWaiting(_ gate: SessionGate) async { await waitUntil("enterPairing to wait") { gate.pairingWaits } }

    // MARK: Arming only when due (a1 G5-1)

    func testArmsOnlyRingsThatAreDue() async throws {
        let w = try W()
        try w.addRing("RINGA")
        try w.addRing("RINGB", nextAttemptMs: W.start + W.hour)
        w.coordinator.start()
        XCTAssertEqual(w.links.events, ["arm RINGA"], "only the ring whose next_attempt_ms has come")

        // Arming moments before B is due arm nothing more; A is already pending and is not armed twice.
        for _ in 0 ..< 3 { w.coordinator.recheckArming() }
        XCTAssertEqual(w.links.events, ["arm RINGA"])

        w.timers.advance(to: W.start + W.hour)
        w.coordinator.recheckArming()
        XCTAssertEqual(w.links.events, ["arm RINGA", "arm RINGB"])
    }

    func testALatchOrADrainPauseArmsNothing() async throws {
        for pause in ["latch", "drain"] {
            let w = try W()
            try w.addRing("RINGA")
            try w.store.update { state in
                if pause == "latch" { state.syncLatch = Pause(reason: "auth", atMs: 1) }
                else { state.drainPause = Pause(reason: StateStore.pauseDamaged, atMs: 1) }
            }
            w.coordinator.start()
            w.coordinator.recheckArming()
            XCTAssertEqual(w.links.events, [], pause)
            XCTAssertEqual(w.counters.armed, 0, pause)
        }
    }

    /// `didConnect` and `didFailToConnect` arm nothing for now; the next connect waits for the back-off.
    func testAFailedConnectDoesNotArmAgainAtOnce() async throws {
        let w = try W()
        try w.addRing("RINGA")
        w.coordinator.start()
        w.links.refuse("RINGA")
        XCTAssertEqual(w.links.pending, [])
        w.coordinator.recheckArming()
        XCTAssertEqual(w.links.events, ["arm RINGA", "arm RINGA in 60 s"], "not due again until one minute later")
        XCTAssertEqual(try w.ring("RINGA").retryStep, 1)
        XCTAssertEqual(try w.ring("RINGA").nextAttemptMs, W.start + W.minute)
        w.links.dropDelayed("RINGA")   // Bluetooth went off and on: iOS forgot it
        w.timers.advance(to: W.start + W.minute)
        XCTAssertEqual(w.links.pending, ["RINGA"], "the timer at next_attempt_ms arms it")
    }

    /// Rule 3: no connect for a ring whose `runSession` call is in flight, or whose session runs (here the
    /// wizard's R16 session, which the app did not start), even once its link is gone.
    func testNoConnectIsArmedForARingWhoseSessionIsInFlightOrRunning() async throws {
        let w = try W()
        try w.addRing("RINGA")
        try w.addRing("RINGB", ok: false)
        w.coordinator.start()
        w.ok("RINGA").hold()
        w.links.seen("RINGA")
        await waitUntil("A's session to run") { w.ok("RINGA").isHeld }
        w.links.cancel(serial: "RINGB")
        w.links.transport("RINGB").hold()
        let r16 = Task { await w.session("RINGB").runSession(serial: "RINGB", fromPairing: true, finishSoon: { false }) }
        await waitUntil("B's session to run") { w.links.transport("RINGB").isHeld }
        w.links.dropped("RINGA")
        w.coordinator.recheckArming()
        XCTAssertEqual(w.links.pending, [])
        XCTAssertEqual(w.counters.sessionsInFlight, 1)

        // A failed connect that arrives while a session of that ring runs is not counted (C3-G5).
        w.coordinator.didFailToConnect(serial: "RINGA")
        w.coordinator.didFailToConnect(serial: "RINGB")
        XCTAssertEqual(try w.ring("RINGA").retryStep, 0)
        XCTAssertEqual(try w.ring("RINGB").retryStep, 0)

        w.ok("RINGA").release()
        w.links.transport("RINGB").release()
        _ = await r16.value
        await w.coordinator.idle()
    }

    /// a1 G5-1: while the app runs, the timer alone arms the next attempt at `next_attempt_ms`, after a
    /// completed sync (3 hours) and after a failed one (1 minute), with no other arming moment, when iOS holds none.
    func testTheTimerAloneArmsTheNextAttempt() async throws {
        let w = try W()
        try w.addRing("RINGA")
        try w.addRing("RINGB", ok: false)
        w.links.dropsEveryLink = true   // B's session ends in error; A's ok session does not connect
        w.coordinator.start()
        w.links.seen("RINGA")
        w.links.seen("RINGB")
        await w.coordinator.idle()
        XCTAssertEqual(w.links.pending, [])
        for serial in w.links.delayed { w.links.dropDelayed(serial) }
        w.timers.advance(to: W.start + W.minute)
        XCTAssertEqual(w.links.pending, ["RINGB"])
        w.timers.advance(to: W.start + 3 * W.hour - 1)
        XCTAssertEqual(w.links.pending, ["RINGB"])
        w.timers.advance(to: W.start + 3 * W.hour)
        XCTAssertEqual(w.links.pending, ["RINGA", "RINGB"])
    }

    // MARK: The next sync while the app is suspended (device run 1: none came in the 8 hours after it)

    /// The app suspended after the wizard: no timer fires, nobody opens the app and iOS runs no refresh task. Only a
    /// connect that iOS holds can start the next sync, so one must stand from the wizard's end on, and after each sync.
    func testASuspendedAppStillSyncsEveryThreeHoursAfterTheWizard() async throws {
        let w = try W()
        try w.addRing("RINGA", nextAttemptMs: W.start + W.hour)
        w.coordinator.start()
        XCTAssertEqual(w.links.delayed, ["RINGA"])
        _ = await w.gate.enterPairing()
        XCTAssertEqual(w.counters.pendingConnects, 0, "the wizard needs the link")
        try w.setNextAttempt("RINGA", w.now + 3 * W.hour)   // the wizard's own session: ok
        w.gate.leavePairing()
        XCTAssertTrue(w.log.lines.contains { $0.contains("not due: the next attempt is in 10800 s") }, "\(w.log.lines)")
        XCTAssertTrue(w.log.lines.contains { $0.contains("armed a connect in 10800 s") }, "\(w.log.lines)")
        for n in UInt64(1) ... 6 {
            let due = W.start + n * 3 * W.hour
            XCTAssertEqual(w.links.delayedUntil("RINGA"), due, "sync \(n)")
            w.clock.set(due - 1)
            XCTAssertFalse(w.links.iOSConnects("RINGA"), "not before its time")
            w.clock.set(due)   // the clock alone: `w.timers` never fire
            XCTAssertTrue(w.links.iOSConnects("RINGA"), "sync \(n)")
            await w.coordinator.idle()
        }
        XCTAssertEqual(w.ok("RINGA").runs.count, 6)
    }

    /// After a failed connect or session the suspended app tries again at the back-off's time.
    func testASuspendedAppTriesAgainAfterAFailure() async throws {
        let w = try W()
        try w.addRing("RINGA", ok: false)
        w.links.dropsEveryLink = true
        w.coordinator.start()
        w.links.refuse("RINGA")
        XCTAssertEqual(w.links.delayedUntil("RINGA"), W.start + W.minute)
        w.clock.set(W.start + W.minute)
        XCTAssertTrue(w.links.iOSConnects("RINGA"))
        await w.coordinator.idle()
        XCTAssertEqual(w.links.delayedUntil("RINGA"), W.start + 6 * W.minute)
    }

    /// Should iOS not keep the delay, sessions must not follow each other without a pause: none runs, and after the second
    /// such connect nothing is armed until the next arming moment.
    func testConnectsLongBeforeTheirTimeRunNoSessionAndEndAfterTwo() async throws {
        let w = try W()
        try w.addRing("RINGA", nextAttemptMs: W.start + 3 * W.hour)
        w.coordinator.start()
        XCTAssertTrue(w.links.iOSConnects("RINGA", early: true))
        XCTAssertTrue(w.links.iOSConnects("RINGA", early: true))
        await w.coordinator.idle()
        XCTAssertEqual(w.ok("RINGA").runs, [])
        XCTAssertGreaterThan(w.timers.count, 0, "the app's own timer, if it still runs")
        XCTAssertEqual(w.counters.connectedPeripherals, 0)
        XCTAssertEqual(w.counters.pendingConnects, 0)
        w.coordinator.recheckArming()
        XCTAssertEqual(w.links.delayed, ["RINGA"])
    }

    /// The delayed connect gives way to one for now at an arming moment (Sync now, or iOS did not start it), but not to
    /// the timer, which after a suspension fires just as iOS connects. A latch arms none.
    func testADueRingsDelayedConnectIsMadeAnewByAnArmingMomentOnly() async throws {
        let w = try W()
        try w.addRing("RINGA")
        w.coordinator.start()
        w.links.seen("RINGA")
        await w.coordinator.idle()
        w.timers.advance(to: W.start + 3 * W.hour)
        XCTAssertEqual(w.links.delayed, ["RINGA"], "left to iOS")
        w.coordinator.recheckArming()
        XCTAssertEqual(w.links.delayed, [])
        XCTAssertEqual(w.links.pending, ["RINGA"])

        w.makeCoordinator()
        try w.store.update { $0.syncLatch = Pause(reason: "x", atMs: 1) }
        try w.setNextAttempt("RINGA", w.now + W.hour)
        w.coordinator.start()
        XCTAssertEqual(w.counters.pendingConnects, 0)
    }

    /// The app's Bluetooth holds one link at a time: the earliest ring has the delayed connect, and a ring that is due
    /// takes its place.
    func testOneRingHasTheDelayedConnectAndADueRingTakesItsPlace() async throws {
        let w = try W()
        try w.addRing("RINGA", nextAttemptMs: W.start + 2 * W.hour)
        try w.addRing("RINGB", nextAttemptMs: W.start + W.hour)
        w.coordinator.start()
        XCTAssertEqual(w.links.delayed, ["RINGB"])
        try w.setNextAttempt("RINGA", w.now)
        w.coordinator.recheckArming()
        XCTAssertEqual(w.links.delayed, [])
        XCTAssertEqual(w.links.pending, ["RINGA"])
    }

    // MARK: At most one connection per 3 hours when idle; after a completed sync only the next one is pending

    func testIdleNightAtMostOneConnectionPerThreeHours() async throws {
        let w = try W()
        try w.addRing("RINGA")
        w.coordinator.start()
        var connects: [UInt64] = []
        // 24 hours with the ring always in range and an arming moment every 5 minutes (foreground, the
        // refresh task and Bluetooth all re-check rule 3), plus the coordinator's own timers.
        for step in UInt64(0) ... 24 * 12 {
            w.timers.advance(to: W.start + step * 5 * W.minute)
            w.coordinator.recheckArming()
            guard w.links.pending.contains("RINGA") else { continue }
            connects.append(w.now - W.start)
            w.links.seen("RINGA")
            await w.coordinator.idle()
            // After a completed sync only the next one's connection is pending, and nothing stays connected.
            XCTAssertEqual(w.counters.pendingConnects, 1)
            XCTAssertEqual(w.links.delayedUntil("RINGA"), w.now + 3 * W.hour)
            XCTAssertEqual(w.counters.connectedPeripherals, 0)
        }
        XCTAssertEqual(connects, (0 ... 8).map { UInt64($0) * 3 * W.hour })
        XCTAssertEqual(w.ok("RINGA").runs.count, 9, "one session per connection")
        XCTAssertEqual(w.counters.sessionsOk, 9)
        XCTAssertEqual(w.counters.connections, 9)
    }

    // MARK: The back-off: at most four attempts in the first 81 minutes, then one per 3 hours

    func testBackOffWhenTheRingRefusesOrDropsEveryConnection() async throws {
        for kind in ["refuses", "drops"] {
            let w = try W()
            try w.addRing("RINGA", ok: false)   // the real engine: a dropped link ends its session in error
            w.links.dropsEveryLink = kind == "drops"
            w.coordinator.start()
            // 12 hours, an arming moment every minute, and the timers.
            for minute in UInt64(0) ... 12 * 60 {
                w.timers.advance(to: W.start + minute * W.minute)
                w.coordinator.recheckArming()
                guard w.links.pending.contains("RINGA") else { continue }
                if kind == "refuses" {
                    w.links.refuse("RINGA")
                } else {
                    w.links.seen("RINGA")
                    await w.coordinator.idle()
                }
            }
            let minutes = w.links.arms.map { ($0.atMs - W.start) / W.minute }
            XCTAssertEqual(minutes, [0, 1, 6, 21, 81, 261, 441, 621], kind)
            XCTAssertEqual(minutes.filter { $0 < 81 }.count, 4, "\(kind): four attempts in the first 81 minutes")
            XCTAssertEqual(try w.ring("RINGA").retryStep, 5, "\(kind): the back-off is persisted and stops growing")
            if kind == "drops" {
                XCTAssertEqual(w.counters.sessionsFailed, 8)
                XCTAssertEqual(w.counters.failedConnects, 0, "a failure is counted once: by the session")
            } else {
                XCTAssertEqual(w.counters.failedConnects, 8)
            }
        }
    }

    /// A ring out of range keeps its one pending connect: further arming moments cost nothing.
    func testAPendingConnectForARingOutOfRangeIsNotArmedAgain() async throws {
        let w = try W()
        try w.addRing("RINGA")
        w.coordinator.start()
        for hour in UInt64(1) ... 12 {
            w.timers.advance(to: W.start + hour * W.hour)
            w.coordinator.recheckArming()
        }
        XCTAssertEqual(w.links.events, ["arm RINGA"])
        XCTAssertEqual(w.counters.pendingConnects, 1)
    }

    // MARK: Registration pending: sessions run, batches wait (a1 I1-1 WP6d)

    func testRegistrationPendingSessionsRunAndBatchesWait() async throws {
        let w = try W()
        try w.addRing("RINGA", registrationPending: true)
        let server = CountingUploads()
        let uploader = Uploader(outbox: StateOutbox(state: w.store, files: w.files), server: server, clock: w.clock,
                                log: w.log)
        let store = w.store, clock = w.clock
        w.ok("RINGA").during = { serial in
            let id = "b\(clock.nowMs())"
            _ = try? store.update(sealing: [(id: id, body: sealedBatch(id, serial: serial))]) { state in
                state.outbox.append(OutboxEntry(batchId: id, serial: serial, file: id + ".orb", attempts: 0, nextTryMs: 0,
                                                fetchedAtMs: clock.nowMs(), ownClockRecords: 0, tzAtMs: []))
            }
            uploader.sealed(batchId: id)
        }
        w.coordinator.start()
        for hour: UInt64 in [0, 3] {
            w.timers.advance(to: W.start + hour * W.hour)
            w.coordinator.recheckArming()
            w.links.seen("RINGA")
            await w.coordinator.idle()
            _ = await uploader.uploadPass()
        }
        XCTAssertEqual(w.ok("RINGA").runs.count, 2, "sessions run while registration is pending")
        XCTAssertEqual(server.count, 0, "no request leaves the phone")
        let outbox = try w.store.read().outbox
        XCTAssertEqual(outbox.count, 2)
        for entry in outbox { XCTAssertNotNil(try w.files.read(w.store.path(of: entry)), "the batch waits") }

        // Control: once registered, the same outbox is sent.
        try w.store.update { $0.rings["RINGA"]?.registrationPending = false }
        _ = await uploader.uploadPass()
        XCTAssertEqual(server.count, 1, "sent once registered (the first answer, none, stops the pass)")
    }

    // MARK: The gate: nothing pending while the wizard holds it; setting it cancels; releasing arms (rule 3, 5)

    func testSettingTheGateCancelsEveryPendingConnectAndReleasingArmsWhereDue() async throws {
        let w = try W()
        try w.addRing("RINGA")
        try w.addRing("RINGB")
        try w.addRing("RINGC", nextAttemptMs: W.start + W.hour)
        w.coordinator.start()
        XCTAssertEqual(w.counters.pendingConnects, 2)

        let entry = await w.gate.enterPairing()
        XCTAssertEqual(entry, .entered)
        XCTAssertEqual(w.counters.pendingConnects, 0, "no pending connect once enterPairing() has returned")
        XCTAssertEqual(w.links.events, ["arm RINGA", "arm RINGB", "cancel RINGA", "cancel RINGB"])

        // While the wizard holds the gate no arming moment arms anything, the timers included.
        w.timers.advance(to: W.start + 2 * W.hour)
        for _ in 0 ..< 3 { w.coordinator.recheckArming() }
        XCTAssertEqual(w.counters.pendingConnects, 0)

        w.gate.leavePairing()
        XCTAssertEqual(w.links.pending, ["RINGA", "RINGB", "RINGC"], "releasing arms every ring that is due")

        // A ring that is not due is not armed by the release.
        try w.setNextAttempt("RINGA", w.now + W.hour)
        w.links.cancel(serial: "RINGA")
        _ = await w.gate.enterPairing()
        w.gate.leavePairing()
        XCTAssertEqual(w.links.pending, ["RINGB", "RINGC"])
    }

    /// T:57 as A23 section 4 point 6: while an `enterPairing()` call waits, no connect is newly armed for any
    /// ring; one armed before the call stays until the observer's `true` cancels it.
    func testNoConnectIsNewlyArmedWhileEnterPairingWaits() async throws {
        let w = try W()
        try w.addRing("RINGA")
        try w.addRing("RINGB", nextAttemptMs: W.start + W.hour)
        try w.addRing("RINGC", ok: false)
        w.coordinator.start()
        XCTAssertEqual(w.links.pending, ["RINGA", "RINGC"])

        // C's session runs (its connect is held), so the wizard's enterPairing() waits.
        w.links.transport("RINGC").hold()
        w.links.seen("RINGC")
        await waitUntil("C's session to run") { w.links.transport("RINGC").isHeld }
        let wizard = Task { await w.gate.enterPairing() }
        await waitForWaiting(w.gate)

        try w.setNextAttempt("RINGB", w.now)
        for _ in 0 ..< 3 { w.coordinator.recheckArming() }
        XCTAssertEqual(w.links.pending, ["RINGA"], "B is due but not newly armed; A's earlier arm stays")

        w.links.transport("RINGC").release()
        let entry = await wizard.value
        XCTAssertEqual(entry, .entered)
        XCTAssertEqual(w.counters.pendingConnects, 0, "the observer's true cancelled A")
        await w.coordinator.idle()
        w.gate.leavePairing()
        XCTAssertEqual(w.links.pending, ["RINGA", "RINGB"], "C's failed session put it in back-off")
    }

    // MARK: A withdrawn wait, then the one re-check call (A23 section 3; A28 section 7 point 11)

    func testTheRecheckCallArmsEachRingAfterAWithdrawnWait() async throws {
        let w = try W()
        try w.addRing("RINGA", nextAttemptMs: W.start + W.hour)
        try w.addRing("RINGB", nextAttemptMs: W.start + W.hour)
        try w.addRing("RINGC", ok: false)
        let observed = ObserverCount()
        w.gate.addObserver { observed.add($0) }
        w.coordinator.start()
        XCTAssertEqual(w.links.pending, ["RINGC"])
        w.links.transport("RINGC").hold()
        w.links.seen("RINGC")
        await waitUntil("C's session to run") { w.links.transport("RINGC").isHeld }

        let wizard = Task { await w.gate.enterPairing() }
        await waitForWaiting(w.gate)
        try w.setNextAttempt("RINGA", w.now)
        try w.setNextAttempt("RINGB", w.now)
        w.coordinator.recheckArming()
        XCTAssertEqual(w.links.pending, [], "nothing is armed while the wait lasts")

        wizard.cancel()   // the owner leaves the waiting page
        let entry = await wizard.value
        XCTAssertEqual(entry, .withdrawn)
        XCTAssertEqual(observed.calls, [], "a withdrawal calls no observer")
        XCTAssertEqual(w.links.pending, [], "so nothing re-arms by itself")

        // WP6c calls this when PairingFlow.run returns .stopped(at: .syncWait, …).
        w.coordinator.recheckArming()
        XCTAssertEqual(w.links.pending, ["RINGA", "RINGB"], "a connect is armed for each of the two rings")
        XCTAssertEqual(observed.calls, [])

        w.links.transport("RINGC").release()
        await w.coordinator.idle()
    }

    // MARK: The release step (A21 section 1 with A23 section 4 point 8)

    func testTheReleaseStepCancelsAConnectedRingWithNoSessionBeforeArming() async throws {
        let w = try W()
        try w.addRing("RINGA")
        try w.addRing("RINGB")
        _ = await w.gate.enterPairing()
        w.coordinator.start()   // with the gate set: registers the observer, arms nothing
        XCTAssertEqual(w.links.events, [])
        // A was connected by a connect that raced the gate; its didConnect has not been handled. B's
        // runSession call is in flight (the session is held), so B is not released.
        w.links.plantConnected("RINGA")
        w.ok("RINGB").hold()
        w.links.raceConnect("RINGB")
        await waitUntil("B's session to run") { w.ok("RINGB").isHeld }

        w.gate.leavePairing()
        XCTAssertEqual(w.links.events, ["cancel RINGA", "arm RINGA"], "cancelled before any connect is armed; B left")
        XCTAssertEqual(w.links.connected, ["RINGB"])

        w.ok("RINGB").release()
        await w.coordinator.idle()
        XCTAssertEqual(w.counters.connectedPeripherals, 0)
    }

    // MARK: A skipped session leaves no connected peripheral (Z G-5, V rule 4, A21)

    func testAGateSkipLeavesNoConnectedPeripheralUnlessTheWizardHoldsThatRing() async throws {
        let w = try W()
        try w.addRing("RINGA", ok: false)
        try w.addRing("RINGB", ok: false)
        _ = await w.gate.enterPairing()
        w.gate.setPairingSerial("RINGB")
        // didConnects that raced the gate's cancel: the engine skips with no transport call.
        w.links.raceConnect("RINGA")
        w.links.raceConnect("RINGB")
        await w.coordinator.idle()
        XCTAssertEqual(w.links.transport("RINGA").calls, [], "a gate skip makes no transport call")
        XCTAssertEqual(w.links.connected, ["RINGB"], "A cancelled; B is the wizard's link and stays")
        XCTAssertEqual(w.counters.sessionsSkipped, 2)
        w.gate.setPairingSerial(nil)
        w.gate.leavePairing()
    }

    func testASkipWithADrainPauseOrUnreadableKeysLeavesNothingConnectedAndDoesNotLoop() async throws {
        for cause in ["drain pause", "keys unreadable (restart before first unlock)"] {
            let w = try W()
            try w.addRing("RINGA", ok: false)
            w.coordinator.start()
            XCTAssertEqual(w.links.pending, ["RINGA"])
            let before = try w.ring("RINGA")
            if cause == "drain pause" {
                try w.store.update { $0.drainPause = Pause(reason: StateStore.pauseDamaged, atMs: 1) }
            } else {
                w.keys.unreadable = true
            }
            w.links.seen("RINGA")
            await w.coordinator.idle()
            XCTAssertEqual(w.counters.connectedPeripherals, 0, cause)
            XCTAssertEqual(w.counters.sessionsSkipped, 1, cause)
            XCTAssertEqual(w.links.events, ["arm RINGA", "cancel RINGA"], "\(cause): cancelled and not re-armed at once")
            XCTAssertEqual(w.links.transport("RINGA").calls, ["disconnect"], "\(cause): the START row's one disconnect")
            let after = try w.ring("RINGA")
            XCTAssertEqual(after.retryStep, before.retryStep, "\(cause): a skip steps no back-off (a1 G5-1)")
            XCTAssertEqual(after.nextAttemptMs, before.nextAttemptMs, cause)
        }
    }

    /// Rule 4's "unless a session for that serial is running": the wizard's R16 session, which the app did
    /// not start, keeps its link when a raced background session of the same ring is skipped.
    func testASkipLeavesTheLinkOfARunningSessionTheAppDidNotStart() async throws {
        let w = try W()
        try w.addRing("RINGA", nextAttemptMs: W.start + W.hour, ok: false)
        _ = await w.gate.enterPairing()
        w.links.transport("RINGA").hold()
        let r16 = Task { await w.session("RINGA").runSession(serial: "RINGA", fromPairing: true, finishSoon: { false }) }
        await waitUntil("R16's session to run") { w.links.transport("RINGA").isHeld }
        w.links.raceConnect("RINGA")
        await waitUntil("the raced session to be skipped") { w.counters.sessionsSkipped == 1 }
        XCTAssertEqual(w.links.events, [], "nothing cancelled")
        XCTAssertEqual(w.links.connected, ["RINGA"])
        w.links.transport("RINGA").release()
        _ = await r16.value
        await w.coordinator.idle()
        w.gate.leavePairing()
    }

    /// Rule 4 as built here: a ring with another `runSession` call in flight (not yet past `beginSession`)
    /// keeps its link when one of its sessions is skipped.
    func testASkipLeavesTheLinkWhileAnotherCallForTheRingIsInFlight() async throws {
        let w = try W()
        try w.addRing("RINGA")
        let session = HoldFirstSession()
        let coordinator = BackgroundCoordinator(state: w.store, gate: w.gate, links: w.links, clock: w.clock,
                                                log: w.log, sessions: { _ in session }, wake: w.timers.wake)
        w.links.coordinator = coordinator
        coordinator.start()
        w.links.seen("RINGA")
        await waitUntil("the first call to hold") { session.isHeld }
        w.links.raceConnect("RINGA")
        await waitUntil("the second call to be skipped") { coordinator.debugCounters.sessionsSkipped == 1 }
        XCTAssertEqual(w.links.events, ["arm RINGA"], "nothing cancelled")
        XCTAssertEqual(w.links.connected, ["RINGA"])
        session.release()
        await coordinator.idle()
    }

    /// WP-V review: a ring with no drain engine is skipped with a line of its own, so that J5's "every connected
    /// has a session ended, skipped or latched after it" holds; its link is cancelled (rule 4).
    func testARingWithNoEngineLogsItsSkip() async throws {
        let w = try W()
        try w.addRing("RINGA")
        let coordinator = BackgroundCoordinator(state: w.store, gate: w.gate, links: w.links, clock: w.clock,
                                                log: w.log, sessions: { _ in nil }, wake: w.timers.wake)
        w.links.coordinator = coordinator
        coordinator.start()
        w.links.seen("RINGA")
        await waitUntil("the session to be skipped") { coordinator.debugCounters.sessionsSkipped == 1 }
        await coordinator.idle()
        let lines = w.log.lines
        XCTAssertEqual(lines.filter { $0.contains("skipped: no drain engine for this ring") }.count, 1, "\(lines)")
        XCTAssertEqual(lines.filter { $0.contains("link cancelled after a skipped session") }.count, 1, "\(lines)")
    }

    /// V G-5's acceptance: a second didConnect during a session leaves that session's link up.
    func testASecondDidConnectDuringASessionLeavesItsLinkUp() async throws {
        let w = try W()
        try w.addRing("RINGA", ok: false)
        w.coordinator.start()
        w.links.transport("RINGA").hold()
        w.links.seen("RINGA")
        await waitUntil("A's session to run") { w.links.transport("RINGA").isHeld }
        w.links.raceConnect("RINGA")
        await waitUntil("the second session to be skipped") { w.counters.sessionsSkipped == 1 }
        XCTAssertEqual(w.links.connected, ["RINGA"])
        XCTAssertFalse(w.links.events.contains("cancel RINGA"))
        XCTAssertEqual(w.links.transport("RINGA").calls, ["connect"], "the skipped session made no transport call")
        w.links.transport("RINGA").release()
        await w.coordinator.idle()
    }

    // MARK: Force-quit and reopen re-arms by due

    func testForceQuitAndReopenRearmsAccordingToDue() async throws {
        let w = try W()
        try w.addRing("RINGA")
        try w.addRing("RINGB")
        w.coordinator.start()
        w.links.seen("RINGA")   // a completed sync: next in 3 hours
        w.links.refuse("RINGB")
        // A's session ends before time moves on, so B's next connect is armed delayed, as after any session (a test
        // race before: it ended at a time load decided, and the second failure found a pending connect or none).
        await w.coordinator.idle()
        XCTAssertEqual(w.links.delayed, ["RINGB"])
        w.timers.advance(to: W.start + W.minute)
        w.links.faults.refuses = true
        XCTAssertTrue(w.links.step(), "iOS starts B's delayed connect at its time")   // and it fails
        XCTAssertEqual(try w.ring("RINGB").retryStep, 2, "two failures in a row: the next attempt 5 minutes later")
        await w.coordinator.idle()

        // Killed; opened again 2 minutes later: nothing is due, so only the earliest next attempt is armed, for its time.
        w.makeCoordinator()
        w.clock.set(W.start + 3 * W.minute)
        w.coordinator.start()
        XCTAssertEqual(w.links.events, ["arm RINGB in 180 s"])
        XCTAssertEqual(try w.ring("RINGB").retryStep, 2, "the back-off survived")

        w.makeCoordinator()
        w.clock.set(W.start + 6 * W.minute)
        w.coordinator.start()
        XCTAssertEqual(w.links.events, ["arm RINGB"])

        w.makeCoordinator()
        w.clock.set(W.start + 3 * W.hour)
        w.coordinator.start()
        XCTAssertEqual(w.links.events, ["arm RINGA", "arm RINGB"])
    }

    // MARK: The background refresh task's end (app-sync-4, review A-1)

    /// Expiry completes the task at once, as failed, while the pass it waited for still waits for the running
    /// one; it does not cancel that pass, which other kicks may have joined. The pass's end completes nothing more.
    func testRefreshTaskExpiryCompletesAtOnceAndCancelsNothing() async {
        let running = AsyncGate()
        await running.acquire()   // the pass already running
        let queued = Task { await running.acquire(); running.release() }
        let completions = CallList()
        let end = RefreshTaskEnd(waitingFor: queued) { completions.add("\($0)") }
        let refresh = Task { await end.run() }

        XCTAssertTrue(end.expire())
        XCTAssertEqual(completions.all, ["false"], "at once, the running pass not ended")
        XCTAssertFalse(queued.isCancelled, "the shared pass is not cancelled")
        XCTAssertFalse(end.expire())

        running.release()
        let completedByRun = await refresh.value
        XCTAssertFalse(completedByRun)
        XCTAssertEqual(completions.all, ["false"], "exactly once")
    }

    /// Without expiry the task is completed only once the pass has ended (review 046e430d F1): completed at its
    /// start, iOS would suspend the app before the upload.
    func testRefreshTaskRunWaitsForThePass() async {
        let pass = AsyncGate()
        await pass.acquire()
        let upload = Task { await pass.acquire(); pass.release() }
        let completions = CallList()
        let end = RefreshTaskEnd(waitingFor: upload) { completions.add("\($0)") }
        let refresh = Task { await end.run() }
        for _ in 0 ..< 100 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(completions.all, [], "not before the pass ends")

        pass.release()
        let completedByRun = await refresh.value
        XCTAssertTrue(completedByRun)
        XCTAssertEqual(completions.all, ["true"])
    }

    /// The pass's end completes the task as successful; a later expiry does nothing.
    func testRefreshTaskCompletesOnceWhenThePassEnds() async {
        for upload in [Task<Void, Never> {}, nil] {
            let completions = CallList()
            let end = RefreshTaskEnd(waitingFor: upload) { completions.add("\($0)") }
            let completedByRun = await end.run()
            XCTAssertTrue(completedByRun)
            XCTAssertFalse(end.expire())
            XCTAssertEqual(completions.all, ["true"])
        }
    }

    /// Expiry and the pass's end racing on different threads complete the task exactly once.
    func testRefreshTaskRaceCompletesExactlyOnce() async {
        for _ in 0 ..< 500 {
            let completions = CallList()
            let end = RefreshTaskEnd(waitingFor: nil) { completions.add("\($0)") }
            let won = await withTaskGroup(of: Bool.self) { group in
                group.addTask { end.expire() }
                group.addTask { await end.run() }
                return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
            }
            XCTAssertEqual(won, 1)
            XCTAssertEqual(completions.all.count, 1)
        }
    }

    // MARK: didConnect: the session first, then retryPending (C3-G5), then an upload pass, inside a background task

    func testRetryPendingRunsAfterTheSessionAndInsideTheRunTime() async throws {
        let w = try W()
        try w.addRing("RINGA")
        let order = CallList()
        let session = OrderedSession(order: order)
        let coordinator = BackgroundCoordinator(
            state: w.store, gate: w.gate, links: w.links, clock: w.clock, log: w.log, sessions: { _ in session },
            runTime: { _ in order.add("begin"); return { order.add("end") } },
            retryPending: { serial in order.add("retry \(serial)") }, upload: { order.add("upload") }, wake: w.timers.wake)
        w.links.coordinator = coordinator
        coordinator.start()
        w.links.seen("RINGA")
        await coordinator.idle()
        XCTAssertEqual(order.all, ["begin", "session RINGA", "retry RINGA", "upload", "end"])

        // After a failed session too (C3-G5: "after each session"), but not after a skipped one.
        session.outcome = .error(reason: "test")
        w.links.raceConnect("RINGA")
        await coordinator.idle()
        XCTAssertEqual(order.all.suffix(5), ["begin", "session RINGA", "retry RINGA", "upload", "end"])
        session.outcome = .skipped(.gateHeld)
        w.links.raceConnect("RINGA")
        await coordinator.idle()
        XCTAssertEqual(order.all.suffix(4), ["begin", "session RINGA", "upload", "end"])
    }

    /// design-app-6: a batch the session sealed (the uploader's `sealed` kick) is answered before the
    /// session's background task ends, through the app's own wiring (`AppServices`' upload is one
    /// `uploadPass`, which runs after the kicked pass).
    func testASealedBatchIsUploadedBeforeTheBackgroundTaskEnds() async throws {
        final class SealingSession: RingSession, @unchecked Sendable {
            let order: CallList, sink: BatchSink, id: String
            init(order: CallList, sink: BatchSink, id: String) { (self.order, self.sink, self.id) = (order, sink, id) }
            func runSession(serial: String, fromPairing: Bool, finishSoon: @escaping @Sendable () -> Bool) async -> SessionOutcome {
                order.add("session")
                sink.sealed(batchId: id)
                return .ok
            }
        }
        let w = try W()
        try w.addRing("RINGA")
        let id = testBatchId(1), outbox = FakeOutbox(), transport = ScriptedTransport(), order = CallList()
        outbox.add(id, body: sealedBatch(id))
        transport.then { _ in order.add("answered"); return stored(id) }
        let uploader = Uploader(outbox: outbox, server: ServerClient(address: testAddress, token: testToken, transport: transport),
                                clock: ManualClock(), log: RecordingLog())
        let session = SealingSession(order: order, sink: uploader, id: id)
        let coordinator = BackgroundCoordinator(
            state: w.store, gate: w.gate, links: w.links, clock: w.clock, log: w.log, sessions: { _ in session },
            runTime: { _ in order.add("begin"); return { order.add("end") } },
            upload: { _ = await uploader.uploadPass() }, wake: w.timers.wake)
        w.links.coordinator = coordinator
        coordinator.start()
        w.links.seen("RINGA")
        await coordinator.idle()
        XCTAssertEqual(order.all, ["begin", "session", "answered", "end"])
        XCTAssertNil(outbox.file(id), "delivered inside the background task")
    }

    /// Review finding 3: the background task has begun before the session starts, even when the main actor
    /// (where UIKit's begin runs) is busy when the ring connects; it is ended once, after `retryPending`.
    func testTheSessionStartsOnlyOnceItsBackgroundTaskHasBegun() async throws {
        let w = try W()
        try w.addRing("RINGA")
        let order = CallList()
        let calls = await FakeTaskCalls(order: order)
        let asked = Flag()
        let coordinator = BackgroundCoordinator(
            state: w.store, gate: w.gate, links: w.links, clock: w.clock, log: w.log,
            sessions: { _ in OrderedSession(order: order) },
            runTime: { _ in
                asked.set()
                return await RunTime.begin(calls)
            },
            retryPending: { serial in order.add("retry \(serial)") }, wake: w.timers.wake)
        w.links.coordinator = coordinator
        coordinator.start()

        let mainBusy = DispatchSemaphore(value: 0), freeMain = DispatchSemaphore(value: 0)
        let holdMain = { _ = freeMain.wait(timeout: .now() + 5) }   // synchronous: Apple's wait is noasync
        Task { @MainActor in
            mainBusy.signal()
            holdMain()
        }
        XCTAssertEqual(mainBusy.wait(timeout: .now() + 5), .success)
        w.links.seen("RINGA")
        await waitUntil("the session to ask for its background task") { asked.isSet }
        // An absence, so a bounded look: a session that did not wait for the main actor starts within it.
        let early = await soon(within: 0.5) { !order.all.isEmpty }
        XCTAssertFalse(early, "nothing runs before the background task has begun: \(order.all)")
        freeMain.signal()
        await coordinator.idle()
        XCTAssertEqual(order.all, ["begin 1", "session RINGA", "retry RINGA", "end 1"])
    }

    /// Expiry asks the session to finish at its next safe point (WP-D2 rule E) and ends the task at once, on the
    /// main actor; the session's end later does not end it again, and a second expiry does nothing.
    func testAnExpiredBackgroundTaskIsEndedOnce() async throws {
        let w = try W()
        try w.addRing("RINGA")
        let order = CallList()
        let calls = await FakeTaskCalls(order: order)
        let session = HoldFirstSession()
        let coordinator = BackgroundCoordinator(
            state: w.store, gate: w.gate, links: w.links, clock: w.clock, log: w.log, sessions: { _ in session },
            runTime: { onExpiry in await RunTime.begin(calls, onExpiry: onExpiry) }, retryPending: { serial in order.add("retry \(serial)") },
            wake: w.timers.wake)
        w.links.coordinator = coordinator
        coordinator.start()
        w.links.seen("RINGA")
        await waitUntil("the session to run") { session.isHeld }
        XCTAssertFalse(session.finishAsked)
        await calls.expire()
        await calls.expire()
        XCTAssertEqual(order.all, ["begin 1", "end 1"])
        XCTAssertTrue(session.finishAsked)
        XCTAssertEqual(w.log.lines.filter { $0.contains("expiry") }, ["[background] expiry: the session will finish at the next safe point"])
        session.release()
        await coordinator.idle()
        XCTAssertEqual(order.all, ["begin 1", "end 1", "retry RINGA"])
    }

    /// WP-D2 review: an expiry after this task's session returned, here during the upload, finds no session (the
    /// ring's engine, shared with the wizard and other tasks, may run another one, which reads its own task's
    /// expiry only). The task is ended once, and not again when the upload returns.
    func testAnExpiryAfterTheSessionAsksNoSessionToFinish() async throws {
        let w = try W()
        try w.addRing("RINGA")
        let order = CallList()
        let calls = await FakeTaskCalls(order: order)
        let upload = HeldUpload()
        let coordinator = BackgroundCoordinator(
            state: w.store, gate: w.gate, links: w.links, clock: w.clock, log: w.log,
            sessions: { _ in OrderedSession(order: order) },
            runTime: { onExpiry in await RunTime.begin(calls, onExpiry: onExpiry) },
            retryPending: { serial in order.add("retry \(serial)") },
            upload: { order.add("upload"); await upload.run() }, wake: w.timers.wake)
        w.links.coordinator = coordinator
        coordinator.start()
        w.links.seen("RINGA")
        await waitUntil("the upload to run") { upload.isHeld }
        await calls.expire()
        XCTAssertEqual(order.all, ["begin 1", "session RINGA", "retry RINGA", "upload", "end 1"], "not asked at its start")
        XCTAssertEqual(w.log.lines.filter { $0.contains("expiry") }, ["[background] expiry: no session was running"])
        upload.release()
        await coordinator.idle()
        XCTAssertEqual(order.all, ["begin 1", "session RINGA", "retry RINGA", "upload", "end 1"], "no second end")
    }

    /// WP-D2 review round 2: an expiry after the task began and before its session started (the engine's run
    /// begins later, and used to clear an earlier ask at its start) is not lost: the session is asked from its start.
    func testAnExpiryBeforeTheSessionStartsIsNotLost() async throws {
        let w = try W()
        try w.addRing("RINGA")
        let order = CallList()
        let calls = await FakeTaskCalls(order: order)
        let coordinator = BackgroundCoordinator(
            state: w.store, gate: w.gate, links: w.links, clock: w.clock, log: w.log,
            sessions: { _ in OrderedSession(order: order) },
            runTime: { onExpiry in
                let end = await RunTime.begin(calls, onExpiry: onExpiry)
                await calls.expire()   // begun, the session not started
                return end
            },
            retryPending: { serial in order.add("retry \(serial)") }, wake: w.timers.wake)
        w.links.coordinator = coordinator
        coordinator.start()
        w.links.seen("RINGA")
        await coordinator.idle()
        XCTAssertEqual(order.all, ["begin 1", "end 1", "session RINGA asked", "retry RINGA"])
        XCTAssertEqual(w.log.lines.filter { $0.contains("expiry") }, ["[background] expiry: the session will finish at the next safe point"])
    }

    /// WP-D2 review round 2: a task's expiry reaches its own session only. Task 1 expires during its upload; task 2's
    /// session, which starts after that, is not asked.
    func testAnExpiryReachesOnlyItsOwnTasksSession() async throws {
        let w = try W()
        try w.addRing("RINGA")
        try w.addRing("RINGB")
        let order = CallList()
        let calls = await FakeTaskCalls(order: order)
        let upload = HeldUpload()
        let coordinator = BackgroundCoordinator(
            state: w.store, gate: w.gate, links: w.links, clock: w.clock, log: w.log,
            sessions: { _ in OrderedSession(order: order) },
            runTime: { onExpiry in await RunTime.begin(calls, onExpiry: onExpiry) },
            retryPending: { serial in order.add("retry \(serial)") },
            upload: { if !order.all.contains("upload") { order.add("upload"); await upload.run() } }, wake: w.timers.wake)
        w.links.coordinator = coordinator
        coordinator.start()
        w.links.seen("RINGA")
        await waitUntil("task 1's upload to run") { upload.isHeld }
        await calls.expire()
        w.links.seen("RINGB")
        await waitUntil("task 2 to end") { order.all.contains("end 2") }
        XCTAssertEqual(order.all, ["begin 1", "session RINGA", "retry RINGA", "upload", "end 1", "begin 2", "session RINGB",
                                   "retry RINGB", "end 2"])
        upload.release()
        await coordinator.idle()
    }

    func testStartRegistersOneObserver() async throws {
        let w = try W()
        try w.addRing("RINGA")
        w.coordinator.start()
        w.coordinator.start()
        _ = await w.gate.enterPairing()
        XCTAssertEqual(w.links.events.filter { $0.hasPrefix("cancel") }.count, 1)
        w.gate.leavePairing()
        XCTAssertEqual(w.links.events.filter { $0.hasPrefix("arm") }.count, 2, "one re-arm per release")
    }

    func testNextWakeIsTheEarliestNextAttempt() async throws {
        let w = try W()
        XCTAssertNil(w.coordinator.nextWakeMs())
        try w.addRing("RINGA", nextAttemptMs: 50)
        try w.addRing("RINGB", nextAttemptMs: 40)
        XCTAssertEqual(w.coordinator.nextWakeMs(), 40)
    }

    /// m-D8: a next attempt a clock corrected backwards left 30 days ahead wakes the refresh task now, not
    /// in 30 days; and the timer after a session is not set for it.
    func testANextAttemptFarAheadWakesNow() async throws {
        let w = try W()
        let now = w.clock.nowMs()
        try w.addRing("RINGA", nextAttemptMs: now + 30 * 24 * 3_600_000)
        XCTAssertEqual(w.coordinator.nextWakeMs(), now)
        try w.addRing("RINGB", nextAttemptMs: now + 3_600_000)
        XCTAssertEqual(w.coordinator.nextWakeMs(), now, "the far one counts as now")

        let session = OrderedSession(order: CallList())
        session.outcome = .skipped(.gateHeld)
        let coordinator = BackgroundCoordinator(
            state: w.store, gate: w.gate, links: w.links, clock: w.clock, log: w.log, sessions: { _ in session },
            retryPending: { _ in }, wake: w.timers.wake)
        w.links.coordinator = coordinator
        let timers = w.timers.count
        w.links.raceConnect("RINGA")
        await coordinator.idle()
        XCTAssertEqual(coordinator.debugCounters.sessionsSkipped, 1)
        XCTAssertEqual(w.timers.count, timers, "no 30-day timer after the skipped session")
    }
}

final class CountingUploads: BatchUploading, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var count: Int { lock.withLock { calls } }

    func upload(batch body: [UInt8]) async -> UploadOutcome {
        lock.withLock { calls += 1 }
        return .noAnswer(.network)
    }
}

/// UIApplication's background task calls, recorded.
@MainActor final class FakeTaskCalls: BackgroundTaskCalls {
    let order: CallList
    private var last = 0
    private var expiries: [Int: @MainActor @Sendable () -> Void] = [:]

    init(order: CallList) { self.order = order }

    func beginTask(expiry: @escaping @MainActor @Sendable () -> Void) -> Int {
        last += 1
        expiries[last] = expiry
        order.add("begin \(last)")
        return last
    }

    func endTask(_ id: Int) { order.add("end \(id)") }

    /// The system's expiry of every task begun so far.
    func expire() { expiries.values.forEach { $0() } }
}

final class CallList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var all: [String] { lock.withLock { items } }
}

final class OrderedSession: RingSession, @unchecked Sendable {
    let order: CallList
    private let lock = NSLock()
    private var _outcome = SessionOutcome.ok
    var outcome: SessionOutcome {
        get { lock.withLock { _outcome } }
        set { lock.withLock { _outcome = newValue } }
    }

    init(order: CallList) { self.order = order }

    /// Notes whether it was asked to finish when it started.
    func runSession(serial: String, fromPairing: Bool, finishSoon: @escaping @Sendable () -> Bool) async -> SessionOutcome {
        order.add("session \(serial)" + (finishSoon() ? " asked" : ""))
        return outcome
    }
}

/// The first call holds until `release()` (in flight, not registered with the gate); later calls are
/// skipped at once.
final class HoldFirstSession: RingSession, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var held: CheckedContinuation<Void, Never>?

    var isHeld: Bool { lock.withLock { held != nil } }
    private var finishSoon: (@Sendable () -> Bool)?
    /// What the first call's `finishSoon` says now.
    var finishAsked: Bool { lock.withLock { finishSoon }?() ?? false }

    func release() {
        let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
            defer { held = nil }
            return held
        }
        waiting?.resume()
    }

    func runSession(serial: String, fromPairing: Bool, finishSoon: @escaping @Sendable () -> Bool) async -> SessionOutcome {
        let first: Bool = lock.withLock {
            calls += 1
            if calls == 1 { self.finishSoon = finishSoon }
            return calls == 1
        }
        guard first else { return .skipped(.alreadyRunning) }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.withLock { held = continuation }
        }
        return .ok
    }
}

/// An upload pass that holds until `release()`.
final class HeldUpload: @unchecked Sendable {
    private let lock = NSLock()
    private var held: CheckedContinuation<Void, Never>?
    private var released = false

    var isHeld: Bool { lock.withLock { held != nil } }

    func run() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let go: Bool = lock.withLock {
                if !released { held = continuation }
                return released
            }
            if go { continuation.resume() }
        }
    }

    func release() {
        let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
            released = true
            defer { held = nil }
            return held
        }
        waiting?.resume()
    }
}
