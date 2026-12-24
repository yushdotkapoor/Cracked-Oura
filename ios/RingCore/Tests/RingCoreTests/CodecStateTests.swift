// The state.json types (amendment 3 C3-G3 with amendment 14 G-3): every key is written, nil as null,
// with the snake_case names of C3-G3, and everything decodes back equal.

import Foundation
import RingCore
import XCTest

final class CodecStateTests: XCTestCase {
    static let ringKeys: Set<String> = [
        "peripheral_id", "hardware_id", "firmware", "bootloader", "api", "cursor_ms", "marker", "fetch_back_ms",
        "ff_at_top", "clock_record_known", "own_clock_missed", "replaying", "unreachable_suspected",
        "last_evidence_ms", "last_new_data_ms", "last_drain_ms", "next_attempt_ms", "retry_step",
        "damaged_streak", "auth_fail_streak", "registration_pending", "verification_pending", "battery_percent",
        "battery_at_ms", "cutover_utc_ms", "offline_copy_confirmed",
        "clock_epoch", "clean_before_ms", "restart_seen_ms", "restart", "clean_frame", "frozen_since_ms",   // PKG-7
        "reset_read_id", "reset_read_done",   // PKG-7 z7e (H3)
        "read_again_asked_ms", "read_again_started_ms",   // PKG-7a, the owner's "Read the ring again from the start"
        "live_cleanup",   // LIVE-1
        "sensors", "battery_low_told",   // METRICS-1
    ]
    static let outboxKeys: Set<String> = [
        "batch_id", "serial", "file", "attempts", "next_try_ms", "fetched_at_ms", "own_clock_records", "tz_at_ms",
    ]
    static let wizardKeys: Set<String> = [
        "serial", "part", "key_sha256", "escrow_confirmed", "offline_copy_confirmed", "owner_reset_confirmed",
        "peripheral_id", "hardware_id", "firmware", "bootloader", "api", "prompt_seen", "probe_class",
        "bond_proven", "reset_evidence", "install_state", "install_attempts", "install_ack_inferred",
        "auth_ok", "verified_reported", "reconnect_ok", "bundling_approved", "auth_no_result",
        "install_sent_before", "oura_app_cut_off_confirmed", "forgotten_confirmed", "install_refused_only",
        "key_unverified", "scan", "reset_page",
    ]
    static let appKeys: Set<String> = [
        "v", "rings", "outbox", "tz_log", "last_tz", "rejections_in_a_row", "sync_latch", "upload_pause",
        "drain_pause", "wizard",
    ]

    static func bareRing() -> RingState {
        RingState(peripheralId: "P", hardwareId: nil, firmware: nil, bootloader: nil, api: nil,
                  cursorMs: 0, marker: nil, fetchBackMs: 0, ffAtTop: false, clockRecordKnown: false,
                  ownClockMissed: false, replaying: false, unreachableSuspected: false,
                  lastEvidenceMs: 0, lastNewDataMs: 0, lastDrainMs: 0, nextAttemptMs: 0, retryStep: 0,
                  damagedStreak: 0, authFailStreak: 0, registrationPending: true, verificationPending: false)
    }

    static func bareWizard() -> WizardState {
        WizardState(serial: "SYNTHETIC0001", part: "prepare", keySha256: nil, escrowConfirmed: false,
                    offlineCopyConfirmed: false, ownerResetConfirmed: false, peripheralId: nil, hardwareId: nil,
                    firmware: nil, bootloader: nil, api: nil, promptSeen: false, probeClass: nil, bondProven: false,
                    resetEvidence: nil, installState: .none, installAttempts: 0, installAckInferred: false,
                    authOk: false, verifiedReported: false, reconnectOk: false, bundlingApproved: false)
    }

    /// An AppState in which every optional, at every level, is nil.
    static func allNil() -> AppState {
        AppState(v: 1, rings: ["SYNTHETIC0001": bareRing()],
                 outbox: [OutboxEntry(batchId: "00000000-0000-4000-8000-000000000002", serial: "SYNTHETIC0001",
                                      file: "Outbox/00000000-0000-4000-8000-000000000002.orb", attempts: 0,
                                      nextTryMs: 0, fetchedAtMs: 0, ownClockRecords: 0, tzAtMs: [])],
                 tzLog: [], lastTz: nil, rejectionsInARow: 0, syncLatch: nil, uploadPause: nil, drainPause: nil,
                 wizard: nil)
    }

    static func full() -> AppState {
        var ring = bareRing()
        ring.hardwareId = "HW5TEST"
        ring.firmware = "2.10.4"
        ring.bootloader = "1.0.1"
        ring.api = "1.2.3"
        ring.cursorMs = 1221517694
        ring.marker = Marker(tag: 0x47, ringMs: 1221517694, bodySha256: String(repeating: "ab", count: 32))
        ring.fetchBackMs = 100
        ring.ffAtTop = true
        ring.clockRecordKnown = true
        ring.ownClockMissed = true
        ring.replaying = true
        ring.clockEpoch = ClockEpoch(epochMs: 1_797_000_000_000, atMs: 1_798_700_000_000, offsetMs: -12_000,
                                     mono: MonoReading(run: "BOOT-1", ms: 86_400_000), spanMs: 10_800_000)
        ring.cleanBeforeMs = 1_797_500_000_000
        ring.restartSeenMs = 1_798_600_000_000
        ring.restart = RestartNote(oldTopMs: 153_020_402, crossoverDone: true, counterBack: true)
        ring.cleanFrame = PhoneReading(wallMs: 1_797_400_000_000, mono: MonoReading(run: "BOOT-0", ms: 5_000))
        ring.frozenSinceMs = 1_797_500_000_000
        ring.resetReadId = "READ-2"
        ring.resetReadDone = "READ-1"
        ring.readAgainAskedMs = 1_700_000_000_123
        ring.readAgainStartedMs = 1_700_000_000_100
        ring.liveCleanup = "motion"
        ring.sensors = ["steps": SensorState(mode: 1, atMs: 1_798_761_600_005, ack: "0", attempts: 2), "blood_oxygen": SensorState()]
        ring.batteryLowTold = false
        ring.unreachableSuspected = true
        ring.lastEvidenceMs = 1798761600000
        ring.lastNewDataMs = 1798761600001
        ring.lastDrainMs = 1798761600002
        ring.nextAttemptMs = 1798761600003
        ring.retryStep = 2
        ring.damagedStreak = 1
        ring.batteryPercent = 64
        ring.batteryAtMs = 1798761600004
        ring.authFailStreak = 3
        ring.verificationPending = true
        var wizard = bareWizard()
        wizard.part = "reset"
        wizard.keySha256 = "bdf60c75ce75c838145176c02d80c213148a23fbea90f47c30a5404497f16a3f"
        wizard.escrowConfirmed = true
        wizard.offlineCopyConfirmed = true
        wizard.ownerResetConfirmed = true
        wizard.peripheralId = "8D1F2C1A-0000-4000-8000-000000000000"
        wizard.hardwareId = "HW5TEST"
        wizard.firmware = "2.10.4"
        wizard.bootloader = "1.0.1"
        wizard.api = "1.2.3"
        wizard.promptSeen = true
        wizard.probeClass = "r02"
        wizard.bondProven = true
        wizard.resetEvidence = "A"
        wizard.installState = .acked
        wizard.installAttempts = 1
        wizard.installAckInferred = true
        wizard.authOk = true
        wizard.verifiedReported = true
        wizard.reconnectOk = true
        wizard.bundlingApproved = true
        wizard.ouraAppCutOffConfirmed = true
        wizard.forgottenConfirmed = true
        wizard.installRefusedOnly = true
        wizard.resetPage = PhoneReading(wallMs: 1_798_700_000_000, mono: MonoReading(run: "BOOT-0", ms: 4_000))
        var state = allNil()
        state.rings["SYNTHETIC0001"] = ring
        state.outbox[0].tzAtMs = [1798700000000, 1798750000000]
        state.tzLog = [TzEntry(atMs: 1798700000000, tz: "Europe/Lisbon", utcOffsetS: 0),
                       TzEntry(atMs: 1798750000000, tz: "America/St_Johns", utcOffsetS: -12600)]
        state.lastTz = "America/St_Johns"
        state.rejectionsInARow = 2
        state.syncLatch = Pause(reason: "guard", atMs: 1)
        state.uploadPause = Pause(reason: "bad_header", atMs: 2)
        state.drainPause = Pause(reason: "outbox_full", atMs: 3)
        state.wizard = wizard
        return state
    }

    private func object(_ state: AppState) throws -> [String: Any] {
        let data = try JSONEncoder().encode(state)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testAllNilEncodesEveryKeyWithNullAndDecodesBackEqual() throws {
        let state = Self.allNil()
        let data = try JSONEncoder().encode(state)
        let top = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(top.keys), Self.appKeys)
        for key in ["last_tz", "sync_latch", "upload_pause", "drain_pause", "wizard"] {
            XCTAssertTrue(top[key] is NSNull, "\(key) must be null")
        }
        let ring = try XCTUnwrap((top["rings"] as? [String: Any])?["SYNTHETIC0001"] as? [String: Any])
        XCTAssertEqual(Set(ring.keys), Self.ringKeys)
        for key in ["hardware_id", "firmware", "bootloader", "api", "marker", "battery_percent", "battery_at_ms",
                    "clock_epoch", "clean_before_ms", "restart_seen_ms", "restart", "clean_frame", "frozen_since_ms",
                    "reset_read_id", "reset_read_done", "read_again_asked_ms", "read_again_started_ms", "live_cleanup", "sensors", "battery_low_told"] {
            XCTAssertTrue(ring[key] is NSNull, "ring \(key) must be null")
        }
        let entry = try XCTUnwrap((top["outbox"] as? [Any])?.first as? [String: Any])
        XCTAssertEqual(Set(entry.keys), Self.outboxKeys)
        XCTAssertEqual(entry["tz_at_ms"] as? [Int], [])
        XCTAssertEqual(try JSONDecoder().decode(AppState.self, from: data), state)
    }

    func testAWizardWithEveryOptionalNil() throws {
        var state = Self.allNil()
        state.wizard = Self.bareWizard()
        let data = try JSONEncoder().encode(state)
        let wizard = try XCTUnwrap(try object(state)["wizard"] as? [String: Any])
        XCTAssertEqual(Set(wizard.keys), Self.wizardKeys)
        for key in ["key_sha256", "peripheral_id", "hardware_id", "firmware", "bootloader", "api",
                    "probe_class", "reset_evidence", "reset_page"] {
            XCTAssertTrue(wizard[key] is NSNull, "wizard \(key) must be null")
        }
        XCTAssertEqual(wizard["install_state"] as? String, "none")
        XCTAssertEqual(try JSONDecoder().decode(AppState.self, from: data), state)
    }

    func testFullStateRoundTripsWithItsValues() throws {
        let state = Self.full()
        let data = try JSONEncoder().encode(state)
        var stored = state   // the ruling of 2026-12-17: no monotonic reading is stored
        stored.rings["SYNTHETIC0001"]?.clockEpoch?.mono = nil
        stored.rings["SYNTHETIC0001"]?.cleanFrame?.mono = nil
        stored.wizard?.resetPage?.mono = nil
        XCTAssertEqual(try JSONDecoder().decode(AppState.self, from: data), stored)
        let top = try object(state)
        XCTAssertEqual(Set(top.keys), Self.appKeys)
        let ring = try XCTUnwrap((top["rings"] as? [String: Any])?["SYNTHETIC0001"] as? [String: Any])
        XCTAssertEqual(Set(ring.keys), Self.ringKeys)
        let marker = try XCTUnwrap(ring["marker"] as? [String: Any])
        XCTAssertEqual(Set(marker.keys), ["tag", "ring_ms", "body_sha256"])
        XCTAssertEqual(marker["tag"] as? Int, 0x47)
        XCTAssertEqual(marker["ring_ms"] as? Int, 1221517694)
        XCTAssertEqual(marker["body_sha256"] as? String, String(repeating: "ab", count: 32))
        XCTAssertEqual(ring["cursor_ms"] as? Int, 1221517694)
        XCTAssertEqual(ring["auth_fail_streak"] as? Int, 3)
        XCTAssertEqual(ring["battery_percent"] as? Int, 64)
        XCTAssertEqual(ring["battery_at_ms"] as? Int, 1798761600004)
        let wizard = try XCTUnwrap(top["wizard"] as? [String: Any])
        XCTAssertEqual(Set(wizard.keys), Self.wizardKeys)
        XCTAssertEqual(wizard["install_state"] as? String, "acked")
        XCTAssertEqual(wizard["reset_evidence"] as? String, "A")
        let tzLog = try XCTUnwrap(top["tz_log"] as? [[String: Any]])
        XCTAssertEqual(tzLog.map { Set($0.keys) }, [["at_ms", "tz", "utc_offset_s"], ["at_ms", "tz", "utc_offset_s"]])
        XCTAssertEqual(tzLog.map { $0["at_ms"] as? Int }, [1798700000000, 1798750000000])
        XCTAssertEqual(tzLog.map { $0["tz"] as? String }, ["Europe/Lisbon", "America/St_Johns"])
        XCTAssertEqual(tzLog.map { $0["utc_offset_s"] as? Int }, [0, -12600])
        let pause = try XCTUnwrap(top["upload_pause"] as? [String: Any])
        XCTAssertEqual(Set(pause.keys), ["reason", "at_ms"])
        XCTAssertEqual(pause["reason"] as? String, "bad_header")
        XCTAssertEqual(pause["at_ms"] as? Int, 2)
        let entry = try XCTUnwrap((top["outbox"] as? [Any])?.first as? [String: Any])
        XCTAssertEqual(entry["tz_at_ms"] as? [Int], [1798700000000, 1798750000000])
    }

    func testEveryInstallStateRoundTrips() throws {
        for value in [InstallState.none, .sent, .acked, .refused, .unknown] {
            var state = Self.allNil()
            state.wizard = Self.bareWizard()
            state.wizard?.installState = value
            let data = try JSONEncoder().encode(state)
            XCTAssertEqual(try JSONDecoder().decode(AppState.self, from: data).wizard?.installState, value)
            XCTAssertEqual((try object(state)["wizard"] as? [String: Any])?["install_state"] as? String, value.rawValue)
        }
    }

    func testDecodesTheSnakeCaseForm() throws {
        let json = """
            {"v":1,"rings":{},"outbox":[{"batch_id":"b","serial":"S","file":"f","attempts":1,"next_try_ms":2,
            "fetched_at_ms":3,"own_clock_records":4,"tz_at_ms":[5]}],"tz_log":[{"at_ms":6,"tz":"UTC","utc_offset_s":-7}],
            "last_tz":"UTC","rejections_in_a_row":8,"sync_latch":null,"upload_pause":{"reason":"r","at_ms":9},
            "drain_pause":null,"wizard":null}
            """
        let state = try JSONDecoder().decode(AppState.self, from: Data(json.utf8))
        XCTAssertEqual(state.outbox, [OutboxEntry(batchId: "b", serial: "S", file: "f", attempts: 1, nextTryMs: 2,
                                                  fetchedAtMs: 3, ownClockRecords: 4, tzAtMs: [5])])
        XCTAssertEqual(state.tzLog, [TzEntry(atMs: 6, tz: "UTC", utcOffsetS: -7)])
        XCTAssertEqual(state.rejectionsInARow, 8)
        XCTAssertEqual(state.uploadPause, Pause(reason: "r", atMs: 9))
        XCTAssertNil(state.syncLatch)
    }

    /// A wizard written before `oura_app_cut_off_confirmed` and `forgotten_confirmed` existed decodes, with
    /// both false: R3 and R4 are asked again (ios-app-flow-2).
    func testAWizardWithoutTheR3AndR4KeysDecodes() throws {
        var wizard = Self.bareWizard()
        wizard.ownerResetConfirmed = true
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(wizard)) as? [String: Any])
        XCTAssertNotNil(object.removeValue(forKey: "oura_app_cut_off_confirmed"))
        XCTAssertNotNil(object.removeValue(forKey: "forgotten_confirmed"))
        let decoded = try JSONDecoder().decode(WizardState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(decoded, wizard)
        XCTAssertFalse(decoded.ouraAppCutOffConfirmed)
        XCTAssertFalse(decoded.forgottenConfirmed)
    }

    /// A wizard written before `install_refused_only` existed decodes with it false, so an older record never
    /// gets wizard-1's stop or its Abandon (the PA's ruling).
    func testAWizardWithoutTheRefusedOnlyKeyDecodesFalse() throws {
        var wizard = Self.bareWizard()
        wizard.ownerResetConfirmed = true
        wizard.installState = .refused
        wizard.installSentBefore = true
        wizard.installRefusedOnly = true
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(wizard)) as? [String: Any])
        XCTAssertEqual(object.removeValue(forKey: "install_refused_only") as? Bool, true)
        let decoded = try JSONDecoder().decode(WizardState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertFalse(decoded.installRefusedOnly)
        XCTAssertFalse(PairingFlow.everyInstallRefused(decoded))
        XCTAssertFalse(PairingFlow.abandonAllowed(decoded))
    }

    /// A ring written before `battery_percent` and `battery_at_ms` existed decodes, with no battery.
    func testARingWithoutTheBatteryKeysDecodes() throws {
        var ring = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Self.bareRing())) as? [String: Any])
        XCTAssertNotNil(ring.removeValue(forKey: "battery_percent"))
        XCTAssertNotNil(ring.removeValue(forKey: "battery_at_ms"))
        let decoded = try JSONDecoder().decode(RingState.self, from: JSONSerialization.data(withJSONObject: ring))
        XCTAssertEqual(decoded, Self.bareRing())
        XCTAssertNil(decoded.batteryPercent)
    }

    /// PKG-7: the eight ring keys round-trip; a record from before them decodes with nil, and a `clock_epoch` or `restart`
    /// written before z6's and z7's keys (`offset_ms`, `mono`, `span_ms`; `counter_back`, `ahead`) decodes with 0, nil, 0,
    /// false and false.
    func testThePkg7KeysRoundTripAndDecodeWhenAbsent() throws {
        let full = try XCTUnwrap(Self.full().rings["SYNTHETIC0001"])
        // The ruling of 2026-12-17: the monotonic readings are never stored, so they do not come back.
        var stored = full
        stored.clockEpoch?.mono = nil
        stored.cleanFrame?.mono = nil
        XCTAssertNotNil(full.clockEpoch?.mono)
        XCTAssertNotNil(full.cleanFrame?.mono)
        XCTAssertEqual(try JSONDecoder().decode(RingState.self, from: JSONEncoder().encode(full)), stored)
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(full)) as? [String: Any])
        let epoch = try XCTUnwrap(object["clock_epoch"] as? [String: Any])
        XCTAssertEqual(Set(epoch.keys), ["epoch_ms", "at_ms", "offset_ms", "span_ms"])
        XCTAssertEqual(Set(try XCTUnwrap(object["clean_frame"] as? [String: Any]).keys), ["wall_ms"])
        // A state.json written before the ruling (with `mono {boot_id, ms}`) decodes, its readings dropped.
        let old = try JSONDecoder().decode(ClockEpoch.self, from: Data(#"{"epoch_ms": -5, "at_ms": 7, "offset_ms": 1, "span_ms": 2, "mono": {"boot_id": "B", "ms": 9}}"#.utf8))
        XCTAssertEqual(old, ClockEpoch(epochMs: -5, atMs: 7, offsetMs: 1, mono: nil, spanMs: 2))
        let oldFrame = try JSONDecoder().decode(PhoneReading.self, from: Data(#"{"wall_ms": 7, "mono": {"boot_id": "B", "ms": 9}}"#.utf8))
        XCTAssertEqual(oldFrame, PhoneReading(wallMs: 7, mono: nil))
        XCTAssertEqual(Set(try XCTUnwrap(object["restart"] as? [String: Any]).keys), ["old_top_ms", "crossover_done", "counter_back", "ahead"])
        for key in ["clock_epoch", "clean_before_ms", "restart_seen_ms", "restart", "clean_frame", "frozen_since_ms",
                    "reset_read_id", "reset_read_done", "read_again_asked_ms", "read_again_started_ms", "live_cleanup", "sensors", "battery_low_told"] { XCTAssertNotNil(object.removeValue(forKey: key)) }
        let bare = try JSONDecoder().decode(RingState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(bare.clockEpoch); XCTAssertNil(bare.cleanBeforeMs); XCTAssertNil(bare.restartSeenMs); XCTAssertNil(bare.restart)
        XCTAssertNil(bare.cleanFrame); XCTAssertNil(bare.frozenSinceMs); XCTAssertNil(bare.resetReadId); XCTAssertNil(bare.resetReadDone)
        XCTAssertNil(bare.readAgainAskedMs); XCTAssertNil(bare.readAgainStartedMs); XCTAssertNil(bare.liveCleanup); XCTAssertNil(bare.sensors); XCTAssertNil(bare.batteryLowTold)

        let z5Epoch = try JSONDecoder().decode(ClockEpoch.self, from: Data(#"{"epoch_ms": -5, "at_ms": 7}"#.utf8))
        XCTAssertEqual(z5Epoch, ClockEpoch(epochMs: -5, atMs: 7, offsetMs: 0, mono: nil, spanMs: 0))
        let z5Note = try JSONDecoder().decode(RestartNote.self, from: Data(#"{"old_top_ms": 9, "crossover_done": false}"#.utf8))
        XCTAssertEqual(z5Note, RestartNote(oldTopMs: 9, crossoverDone: false, counterBack: false))
    }

    /// PKG-7: a whole state.json from before it decodes with every new field nil and the rest unchanged.
    func testAStateFromBeforePkg7Decodes() throws {
        var expected = Self.full()
        var top = try object(expected)
        var ring = try XCTUnwrap((top["rings"] as? [String: Any])?["SYNTHETIC0001"] as? [String: Any])
        for key in ["clock_epoch", "clean_before_ms", "restart_seen_ms", "restart", "clean_frame", "frozen_since_ms",
                    "reset_read_id", "reset_read_done", "read_again_asked_ms", "read_again_started_ms", "live_cleanup", "sensors", "battery_low_told"] { XCTAssertNotNil(ring.removeValue(forKey: key), key) }
        ring["read_again_mark_ms"] = 5   // #07f51326: the dropped field of an earlier build on this branch is ignored
        top["rings"] = ["SYNTHETIC0001": ring]
        var wizard = try XCTUnwrap(top["wizard"] as? [String: Any])
        XCTAssertEqual(Set(try XCTUnwrap(wizard.removeValue(forKey: "reset_page") as? [String: Any]).keys), ["wall_ms"])
        top["wizard"] = wizard
        expected.wizard?.resetPage = nil
        var r = try XCTUnwrap(expected.rings["SYNTHETIC0001"])
        r.clockEpoch = nil; r.cleanBeforeMs = nil; r.restartSeenMs = nil; r.restart = nil
        r.cleanFrame = nil; r.frozenSinceMs = nil; r.resetReadId = nil; r.resetReadDone = nil; r.readAgainAskedMs = nil; r.readAgainStartedMs = nil; r.liveCleanup = nil; r.sensors = nil; r.batteryLowTold = nil
        expected.rings = ["SYNTHETIC0001": r]
        XCTAssertEqual(try JSONDecoder().decode(AppState.self, from: JSONSerialization.data(withJSONObject: top)), expected)
    }

    /// Amendment 29: `cutover_utc_ms` (§6.2), `key_unverified` and `scan` (§5.3, §5.10) are written, and a
    /// record from before them decodes with nil and false.
    func testTheTakeOverKeysRoundTripAndDecodeWhenAbsent() throws {
        var ring = Self.bareRing()
        ring.cutoverUtcMs = 1_798_000_000_000
        ring.offlineCopyConfirmed = false
        XCTAssertEqual(try JSONDecoder().decode(RingState.self, from: JSONEncoder().encode(ring)), ring)
        var ringObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(ring)) as? [String: Any])
        XCTAssertEqual(ringObject.removeValue(forKey: "cutover_utc_ms") as? Int, 1_798_000_000_000)
        XCTAssertEqual(ringObject.removeValue(forKey: "offline_copy_confirmed") as? Bool, false)
        let bare = try JSONDecoder().decode(RingState.self, from: JSONSerialization.data(withJSONObject: ringObject))
        XCTAssertNil(bare.cutoverUtcMs)
        XCTAssertNil(bare.offlineCopyConfirmed)

        var wizard = Self.bareWizard()
        wizard.part = "adopt"
        wizard.keyUnverified = true
        wizard.scan = true
        XCTAssertEqual(try JSONDecoder().decode(WizardState.self, from: JSONEncoder().encode(wizard)), wizard)
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(wizard)) as? [String: Any])
        XCTAssertEqual(object.removeValue(forKey: "key_unverified") as? Bool, true)
        XCTAssertEqual(object.removeValue(forKey: "scan") as? Bool, true)
        let decoded = try JSONDecoder().decode(WizardState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertFalse(decoded.keyUnverified)
        XCTAssertFalse(decoded.scan)
    }
}
