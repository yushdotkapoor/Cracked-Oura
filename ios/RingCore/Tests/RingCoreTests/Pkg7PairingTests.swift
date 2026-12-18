// PKG-7a's pairing part (rule CLEAN): R2's snapshot, R12's copy of it, R15's report, and the adoption of the server's
// clean time by a take-over (RA7) and by every read of a ring object (StateStore.noteCutovers).

import XCTest
@testable import RingCore

final class Pkg7PairingTests: XCTestCase {
    private static let key: [UInt8] = Array(0x40 ..< 0x50)
    private static let tenMin: UInt64 = 600_000
    /// The clean time the server holds for a ring this phone takes over.
    private static let served: UInt64 = PairingWorld.start - 86_400_000

    /// A registered ring of the owner's, its key on the ring, the server and this phone; `entry` is the phone's own.
    private func takeOver(entry: RingState? = nil, served: UInt64? = Pkg7PairingTests.served) -> PairingWorld {
        let w = PairingWorld()
        w.takeOver = true
        w.ring.key = Self.key
        var ring = FakeServer.ring(w.serial, state: "registered")
        ring.cutoverUtcMs = Self.served
        ring.hardwareId = w.ring.hardwareId
        ring.keyVerified = true
        ring.cleanBeforeMs = served
        w.server.rings[w.serial] = ring
        w.server.holdKey(Self.key, serial: w.serial)
        w.server.knowsCleanTimes = true
        try! w.keys.store(key: Self.key, serial: w.serial)
        if let entry { try! w.store.update { $0.rings[w.serial] = entry } }
        return w
    }

    /// The state when the owner first sees `step`.
    private func sight(_ w: PairingWorld, _ step: PairingStep) -> Box<AppState?> {
        let box = Box<AppState?>(nil)
        let base = w.owner.onShow
        w.owner.onShow = { [unowned w] shown in
            base?(shown)
            if shown == step, box.value == nil { box.value = w.state }
        }
        return box
    }

    private func pass(_ w: PairingWorld, ms: UInt64) {
        let clock = w.sim.clock
        XCTAssertEqual(w.sim.run { await clock.sleep(ms: ms); return true }, true)
    }

    private func reading(_ w: PairingWorld) -> PhoneReading { PhoneReading(wallMs: w.phone.nowMs(), mono: w.phone.monotonic()!) }

    // MARK: R2 and R12

    /// The snapshot is in the state before R2's page shows; a later R2, also after Start over (which keeps the wizard
    /// record), keeps the first one: it can only be earlier than the reset.
    func testR2WritesTheSnapshotOnceBeforeItsPage() throws {
        let w = PairingWorld()
        let atR2 = sight(w, .r2)
        w.owner.script["confirmReset"] = [.no]
        guard case .stopped(at: .r2, _) = w.run() else { return XCTFail("did not stop at R2") }
        let page = try XCTUnwrap(atR2.value?.wizard?.resetPage, "no snapshot when the page showed")
        XCTAssertEqual(page, reading(w))
        pass(w, ms: 3_600_000)
        w.ring.authMode = { $0 == 1 ? .result(0x01) : .normal }
        XCTAssertEqual(w.run(), .latched(reason: "authentication refused (result 01)"))
        XCTAssertEqual(w.wizard?.resetPage, page)
        try w.store.clearLatch()
        try w.flow.startOver()
        w.ring.key = nil
        let atR13 = sight(w, .r13)
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(atR13.value?.wizard?.resetPage, page)
        XCTAssertEqual(atR13.value?.rings[w.serial]?.cleanBeforeMs, page.wallMs)
    }

    /// An abandoned wizard's snapshot goes with it.
    func testANewWizardTakesANewSnapshot() throws {
        let w = PairingWorld()
        w.owner.script["confirmReset"] = [.no]
        _ = w.run()
        let first = try XCTUnwrap(w.wizard?.resetPage)
        try w.flow.abandon(serial: w.serial)
        pass(w, ms: 60_000)
        w.owner.script["confirmReset"] = [.no]
        _ = w.run()
        XCTAssertEqual(w.wizard?.resetPage, reading(w))
        XCTAssertNotEqual(w.wizard?.resetPage, first)
    }

    /// R12's entry takes the clean time and its frame from the snapshot; the server gets it at R15 with the phone's clock
    /// at that moment, and its answer does not replace the entry's own.
    func testR12TakesTheSnapshotAndR15ReportsIt() throws {
        let w = PairingWorld()
        w.server.knowsCleanTimes = true
        let atR13 = sight(w, .r13)
        let atRegister = Box<UInt64>(0)
        w.server.onCall = { [unowned w] in if $0 == "register" { atRegister.value = w.phone.nowMs() } }
        XCTAssertEqual(w.run(), .finished)
        let page = try XCTUnwrap(atR13.value?.wizard?.resetPage)
        let entry = try XCTUnwrap(atR13.value?.rings[w.serial])
        XCTAssertEqual(entry.cleanBeforeMs, page.wallMs)
        XCTAssertEqual(entry.cleanFrame, page)
        XCTAssertNil(entry.clockEpoch)
        XCTAssertEqual(w.server.cleanTimes.count, 1)
        XCTAssertEqual(w.server.cleanTimes.first?.cleanBeforeMs, page.wallMs)
        XCTAssertEqual(w.server.cleanTimes.first?.phoneNowMs, atRegister.value)
        XCTAssertEqual(w.server.rings[w.serial]?.cleanBeforeMs, page.wallMs)
        XCTAssertEqual(w.state.rings[w.serial]?.cleanBeforeMs, page.wallMs, "not the server's copy less 10 min")
    }

    /// No monotonic clock: no snapshot, no clean time, nothing reported, nothing adopted; the pairing runs as before.
    func testWithNoMonotonicClockNothingIsWrittenOrReported() {
        let w = PairingWorld()
        w.server.knowsCleanTimes = true
        w.server.rings[w.serial]?.cleanBeforeMs = Self.served
        w.phone.hasMonotonic = false
        let atR13 = sight(w, .r13)
        XCTAssertEqual(w.run(), .finished)
        XCTAssertNotNil(atR13.value?.wizard)
        XCTAssertNil(atR13.value?.wizard?.resetPage)
        XCTAssertNil(atR13.value?.rings[w.serial]?.cleanFrame)
        XCTAssertNil(w.state.rings[w.serial]?.cleanBeforeMs)
        XCTAssertEqual(w.server.cleanTimes.map(\.cleanBeforeMs), [nil])
    }

    /// R15 reports nothing once the phone's clock stepped by more than 2 s, or the phone restarted, since R2.
    func testR15ReportsNothingAfterAStepOrAPhoneRestart() {
        let changes: [(String, Bool, (PairingWorld) -> Void)] = [
            ("2 s", true, { $0.phone.offsetMs += 2_000 }),
            ("2.1 s", false, { $0.phone.offsetMs += 2_100 }),
            ("back 2.1 s", false, { $0.phone.offsetMs -= 2_100 }),
            ("restart", false, { $0.phone.rebootPhone() }),
        ]
        for (name, reported, change) in changes {
            let w = PairingWorld()
            let base = w.owner.onShow
            w.owner.onShow = { [unowned w] step in
                base?(step)
                if step == .r15 { change(w) }
            }
            XCTAssertEqual(w.run(), .finished, name)
            XCTAssertEqual(w.server.cleanTimes.map { $0.cleanBeforeMs != nil }, [reported], name)
        }
    }

    /// PKG-7a landing condition 1, link 3 (R15, `reportableCleanBefore`) and link 2 through the wizard (R12 copies R2's
    /// page into the clean frame): the app is ended and launched again between R2 and R15, the phone not restarted. R2's
    /// page reading is gone (the ruling of 2026-12-17), so R15 reports nothing, the first link drops the clean time, and
    /// the entry ends with none (CR4: `noCleanTime`). Without the relaunch the same run reports it and keeps it.
    func testARelaunchAfterR2ReportsNothingAndKeepsNoCleanTime() {
        for relaunch in [false, true] {
            let w = PairingWorld()
            w.server.knowsCleanTimes = true
            if relaunch {
                w.crash(at: .r13)
                XCTAssertNotNil(w.wizard?.resetPage)
                XCTAssertNil(w.wizard?.resetPage?.mono)
            }
            XCTAssertEqual(w.run(), .finished, "relaunch \(relaunch)")
            XCTAssertEqual(w.server.cleanTimes.map { $0.cleanBeforeMs != nil }, [!relaunch], "relaunch \(relaunch)")
            XCTAssertEqual(w.state.rings[w.serial]?.cleanBeforeMs == nil, relaunch, "relaunch \(relaunch)")
        }
    }

    /// A registration that failed and succeeds only after the wizard closed has no snapshot left to report; the entry
    /// keeps its own clean time.
    func testR15sRetryAfterTheWizardReportsNothing() throws {
        let w = PairingWorld()
        w.server.knowsCleanTimes = true
        w.server.unreachable = ["register"]
        XCTAssertEqual(w.run(), .finished)
        w.server.unreachable = []
        let before = try XCTUnwrap(w.state.rings[w.serial]?.cleanBeforeMs)
        let flow = w.flow, serial = w.serial
        XCTAssertEqual(w.sim.run { await flow.retryPending(serial: serial); return true }, true)
        XCTAssertEqual(w.server.cleanTimes.map(\.cleanBeforeMs), [nil])
        XCTAssertEqual(w.state.rings[w.serial]?.cleanBeforeMs, before)
    }

    /// A ring's pending registration, retried while another ring's wizard is open past R2, reports no clean time: the
    /// snapshot is the other ring's.
    func testAnotherRingsRetryDoesNotReportThisWizardsSnapshot() throws {
        let w = PairingWorld()
        w.server.knowsCleanTimes = true
        w.owner.script["confirmReset"] = [.no]
        _ = w.run()
        XCTAssertNotNil(w.wizard?.resetPage)
        w.server.rings["OTHER0001"] = FakeServer.ring("OTHER0001")
        var other = newRingState()
        other.registrationPending = true
        try w.store.update { $0.rings["OTHER0001"] = other }
        let flow = w.flow
        XCTAssertEqual(w.sim.run { await flow.retryPending(serial: "OTHER0001"); return true }, true)
        XCTAssertEqual(w.server.cleanTimes.map(\.cleanBeforeMs), [nil])
        XCTAssertNil(w.state.rings["OTHER0001"]?.cleanBeforeMs)
    }

    // MARK: The take-over (RA6, RA7)

    /// A new entry has none of PKG-7's fields after RA6; RA7 reports no clean time and adopts the server's, 10 min
    /// earlier, with the phone's clocks as the answer arrived (here the phone's clock steps during the call).
    func testRA7AdoptsTheServersCleanTimeIntoANewEntry() throws {
        let w = takeOver()
        let atRA7 = sight(w, .ra7), atRA8 = sight(w, .ra8)
        let answered = Box<PhoneReading?>(nil)
        w.server.onCall = { [unowned w] name in
            guard name == "register" else { return }
            w.phone.offsetMs = 240_000
            answered.value = self.reading(w)
        }
        XCTAssertEqual(w.run(), .finished)
        let fresh = try XCTUnwrap(atRA7.value?.rings[w.serial])
        XCTAssertNil(fresh.cleanBeforeMs); XCTAssertNil(fresh.cleanFrame); XCTAssertNil(fresh.clockEpoch)
        XCTAssertNil(fresh.restartSeenMs); XCTAssertNil(fresh.restart); XCTAssertNil(fresh.frozenSinceMs)
        XCTAssertNil(fresh.resetReadId); XCTAssertNil(fresh.resetReadDone)
        XCTAssertEqual(w.server.cleanTimes.map(\.cleanBeforeMs), [nil])
        XCTAssertEqual(atRA8.value?.rings[w.serial]?.cleanBeforeMs, Self.served - Self.tenMin)
        XCTAssertEqual(atRA8.value?.rings[w.serial]?.cleanFrame, answered.value)
    }

    /// Nothing is adopted from a server from before PKG-7, from one with no clean time, over 5 min of skew, or without a
    /// monotonic clock; the take-over finishes as before.
    func testRA7AdoptsNothingWithoutASafeValue() {
        let cases: [(String, (PairingWorld) -> Void)] = [
            ("an older server", { $0.server.knowsCleanTimes = false }),
            ("no clean time", { $0.server.rings[$0.serial]?.cleanBeforeMs = nil }),
            ("skew", { $0.phone.offsetMs = 300_001 }),
            ("skew back", { $0.phone.offsetMs = -300_001 }),
            ("no monotonic clock", { $0.phone.hasMonotonic = false }),
        ]
        for (name, change) in cases {
            let w = takeOver()
            change(w)
            XCTAssertEqual(w.run(), .finished, name)
            XCTAssertEqual(w.state.rings[w.serial]?.registrationPending, false, name)
            XCTAssertNil(w.state.rings[w.serial]?.cleanBeforeMs, name)
            XCTAssertNil(w.state.rings[w.serial]?.cleanFrame, name)
        }
    }

    /// RA6 keeps every PKG-7 field of an entry the phone has, and RA1's and RA7's answers leave its clean time.
    func testRA6KeepsAKeptEntrysFields() throws {
        var kept = newRingState(peripheralId: "I1", lastEvidenceMs: 1)
        kept.cursorMs = 5_000_000
        kept.clockEpoch = ClockEpoch(epochMs: 1, atMs: 2, offsetMs: 3, mono: MonoReading(run: "b", ms: 4), spanMs: 5)
        kept.cleanBeforeMs = 6
        kept.cleanFrame = PhoneReading(wallMs: 7, mono: MonoReading(run: "b", ms: 8))
        kept.restartSeenMs = 9
        kept.restart = RestartNote(oldTopMs: 10, crossoverDone: false, counterBack: true, ahead: true)
        kept.frozenSinceMs = 11
        kept.resetReadId = "read-a"
        kept.resetReadDone = "read-b"
        let w = takeOver(entry: kept)
        let atRA7 = sight(w, .ra7), atRA8 = sight(w, .ra8)
        _ = w.run()
        let ring = try XCTUnwrap(atRA7.value?.rings[w.serial])
        XCTAssertEqual(ring.cursorMs, 0)
        for entry in [ring, try XCTUnwrap(atRA8.value?.rings[w.serial])] {
            XCTAssertEqual(entry.clockEpoch, kept.clockEpoch)
            XCTAssertEqual(entry.cleanBeforeMs, kept.cleanBeforeMs)
            XCTAssertEqual(entry.cleanFrame, kept.cleanFrame)
            XCTAssertEqual(entry.restartSeenMs, kept.restartSeenMs)
            XCTAssertEqual(entry.restart, kept.restart)
            XCTAssertEqual(entry.frozenSinceMs, kept.frozenSinceMs)
            XCTAssertEqual(entry.resetReadId, kept.resetReadId)
            XCTAssertEqual(entry.resetReadDone, kept.resetReadDone)
        }
    }

    // MARK: Every read of a ring object (the migration)

    /// RA1 reads the ring object before anything else: an entry from before PKG-7 has its clean time when RA2 shows.
    func testRA1AdoptsIntoAnEntryFromBeforePkg7() {
        let w = takeOver(entry: newRingState(peripheralId: "I1", lastEvidenceMs: 1))
        let atRA2 = sight(w, .ra2)
        let page = reading(w)
        _ = w.run()
        XCTAssertEqual(atRA2.value?.rings[w.serial]?.cleanBeforeMs, Self.served - Self.tenMin)
        XCTAssertEqual(atRA2.value?.rings[w.serial]?.cleanFrame, page)
    }

    /// P2's key restore and the server checks (P1) adopt too.
    func testP2AndTheServerChecksAdopt() throws {
        let w = takeOver(entry: newRingState(peripheralId: "I1", lastEvidenceMs: 1))
        w.takeOver = false
        w.keys.remove(serial: w.serial)
        w.owner.existingKey = lowercaseHex(Self.key)
        XCTAssertEqual(w.run(), .stopped(at: .p2, reason: PairingFlow.keyRestoredText))
        XCTAssertEqual(w.state.rings[w.serial]?.cleanBeforeMs, Self.served - Self.tenMin)

        let v = PairingWorld()
        v.server.knowsCleanTimes = true
        var other = FakeServer.ring("OTHER0001", state: "registered")
        other.cleanBeforeMs = Self.served
        v.server.rings["OTHER0001"] = other
        try v.store.update { $0.rings["OTHER0001"] = newRingState() }
        _ = v.run()
        XCTAssertEqual(v.state.rings["OTHER0001"]?.cleanBeforeMs, Self.served - Self.tenMin)
        XCTAssertEqual(v.state.rings["OTHER0001"]?.cleanFrame, reading(v))
    }

    /// Adopted once, for a registered ring of this phone only, also when the cutover is null; a chain measured before it
    /// is dropped, so that the next session links afresh.
    func testNoteCutoversAdoptsOnce() throws {
        let w = PairingWorld()
        var entry = newRingState()
        entry.clockEpoch = ClockEpoch(epochMs: 1, atMs: 2)
        entry.frozenSinceMs = 3
        try w.store.update { $0.rings[w.serial] = entry }
        var ring = FakeServer.ring(w.serial, state: "authorised")
        ring.cleanBeforeMs = Self.served
        ring.serverNowMs = w.now
        let mono = MonoReading(run: "b", ms: 50)
        try w.store.noteCutovers([ring], phoneNowMs: w.now, mono: mono)
        XCTAssertEqual(w.state.rings[w.serial], entry, "not registered")
        ring.state = "registered"
        try w.store.noteCutovers([ring], phoneNowMs: w.now + 300_000, mono: mono)
        XCTAssertEqual(w.state.rings[w.serial]?.cleanBeforeMs, Self.served - Self.tenMin)
        XCTAssertEqual(w.state.rings[w.serial]?.cleanFrame, PhoneReading(wallMs: w.now + 300_000, mono: mono))
        XCTAssertNil(w.state.rings[w.serial]?.clockEpoch)
        XCTAssertNil(w.state.rings[w.serial]?.frozenSinceMs)
        let adopted = w.state
        ring.cleanBeforeMs = Self.served + 1
        ring.serial = w.serial
        try w.store.noteCutovers([ring], phoneNowMs: w.now, mono: mono)
        XCTAssertEqual(w.state, adopted, "adopted once")
        ring.serial = "OTHER0001"
        try w.store.noteCutovers([ring], phoneNowMs: w.now, mono: mono)
        XCTAssertNil(w.state.rings["OTHER0001"])
    }

    /// The migration adopts nothing while the phone's and the server's clocks are more than 5 min apart, either way.
    func testNoteCutoversAdoptsNothingOverFiveMinutesOfSkew() throws {
        let w = PairingWorld()
        try w.store.update { $0.rings[w.serial] = newRingState() }
        var ring = FakeServer.ring(w.serial, state: "registered")
        ring.cleanBeforeMs = Self.served
        ring.serverNowMs = w.now
        for phone in [w.now + 300_001, w.now - 300_001] {
            try w.store.noteCutovers([ring], phoneNowMs: phone, mono: MonoReading(run: "b", ms: 50))
            XCTAssertNil(w.state.rings[w.serial]?.cleanBeforeMs)
            XCTAssertNil(w.state.rings[w.serial]?.cleanFrame)
        }
    }
}
