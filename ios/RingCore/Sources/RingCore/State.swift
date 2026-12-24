// The data of state.json (amendment 3 C3-G3, with amendment 14 G-3). Data only: StateStore (WP5b) reads
// and writes it. Every struct maps to the snake_case keys of C3-G3 through explicit CodingKeys, and its
// hand-written `encode(to:)` writes every key, a nil value as null.

/// The last record of the last accepted fetch (G2, the marker rule).
public struct Marker: Codable, Equatable, Sendable {
    public var tag: UInt8
    public var ringMs: UInt64
    public var bodySha256: String

    public init(tag: UInt8, ringMs: UInt64, bodySha256: String) {
        self.tag = tag
        self.ringMs = ringMs
        self.bodySha256 = bodySha256
    }

    enum CodingKeys: String, CodingKey {
        case tag, ringMs = "ring_ms", bodySha256 = "body_sha256"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(tag, forKey: .tag)
        try c.encode(ringMs, forKey: .ringMs)
        try c.encode(bodySha256, forKey: .bodySha256)
    }
}

/// `sync_latch`, `upload_pause` and `drain_pause`.
public struct Pause: Codable, Equatable, Sendable {
    public var reason: String
    public var atMs: UInt64

    public init(reason: String, atMs: UInt64) {
        self.reason = reason
        self.atMs = atMs
    }

    enum CodingKeys: String, CodingKey {
        case reason, atMs = "at_ms"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(reason, forKey: .reason)
        try c.encode(atMs, forKey: .atMs)
    }
}

/// One entry of the phone's time-zone history, in state.json and in a batch header.
public struct TzEntry: Codable, Equatable, Sendable {
    public var atMs: UInt64
    public var tz: String
    public var utcOffsetS: Int

    public init(atMs: UInt64, tz: String, utcOffsetS: Int) {
        self.atMs = atMs
        self.tz = tz
        self.utcOffsetS = utcOffsetS
    }

    enum CodingKeys: String, CodingKey {
        case atMs = "at_ms", tz, utcOffsetS = "utc_offset_s"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(atMs, forKey: .atMs)
        try c.encode(tz, forKey: .tz)
        try c.encode(utcOffsetS, forKey: .utcOffsetS)
    }
}

/// The per-ring fields of state.json.
public struct RingState: Codable, Equatable, Sendable {
    public var peripheralId: String
    public var hardwareId: String?
    public var firmware: String?
    public var bootloader: String?
    public var api: String?
    public var cursorMs: UInt64
    public var marker: Marker?
    public var fetchBackMs: UInt64
    public var ffAtTop: Bool
    public var clockRecordKnown: Bool
    public var ownClockMissed: Bool
    public var replaying: Bool
    public var unreachableSuspected: Bool
    public var lastEvidenceMs: UInt64
    public var lastNewDataMs: UInt64
    public var lastDrainMs: UInt64
    public var nextAttemptMs: UInt64
    public var retryStep: Int
    public var damagedStreak: Int
    public var authFailStreak: Int
    public var registrationPending: Bool
    public var verificationPending: Bool
    /// The ring's battery as its last `0c 00` reply gave it, and the phone time of that reply (v3:1338's
    /// status line); nil until a session reads it. Absent from a state.json written before them.
    public var batteryPercent: Int?
    public var batteryAtMs: UInt64?
    /// The server's cutover for the ring (amendment 29 §6.2): set from every ring object the app reads while
    /// the ring is "registered" and the value is not null, never overwritten with null; sent as the start hint
    /// when the phone registers again. Absent from a state.json written before it.
    public var cutoverUtcMs: UInt64?
    /// Whether the pairing that made this entry confirmed the written copy (P4): false after a take-over,
    /// which never checks it. A pending verification's retry sends it. Nil (written before it): true.
    public var offlineCopyConfirmed: Bool?
    /// PKG-7: the epoch of the ring's counter (the phone time of its zero, in the chain's clock) from the last own clock
    /// record the chain accepted. Nil until the first.
    public var clockEpoch: ClockEpoch?
    /// PKG-7: a phone time no later than the moment the ring's buffer was last emptied (rule CLEAN). Written once:
    /// R2's page time on the phone that paired, or the server's `clean_before_ms` adopted with the skew check.
    public var cleanBeforeMs: UInt64?
    /// PKG-7: the phone's wall and monotonic clocks read when `cleanBeforeMs` was written while no chain existed. The
    /// first link takes the clean time into its own clock frame through it (a phone step between them is measured), or
    /// drops the clean time when the two do not link; then it is cleared.
    public var cleanFrame: PhoneReading?
    /// PKG-7: the phone time a restart (or a jump of the counter's zero of 10 min or more) was first seen; sticky.
    public var restartSeenMs: UInt64?
    /// PKG-7: the recovery of the latest proven restart.
    public var restart: RestartNote?
    /// PKG-7 z7 (G8): the phone time the reference first froze (a backward move of the counter's zero beyond the
    /// tolerance that the monotonic clock did not link, so the reference stayed); nil once it follows again. Re-anchor
    /// accepts it as it accepts `restartSeenMs`. Absent from a state.json written before it.
    public var frozenSinceMs: UInt64?
    /// PKG-7 z7e (H3): the id of the reset re-read in progress, set by `beginResetRead`; moved to `resetReadDone` by the
    /// FINAL that clears `replaying`, cleared by any other FINAL. Absent from a state.json written before it.
    public var resetReadId: String?
    /// PKG-7 z7e (H3): the id of the re-read whose FINAL cleared `replaying`; cleared by the next FINAL. CR4 requires the
    /// caller's read to carry it, so a kept `ResetRead` from an earlier re-read is refused.
    public var resetReadDone: String?
    /// PKG-7a (the Project Agent's ruling of 2026-12-18, option A): the phone time the owner asked, on Status, to read the
    /// ring again from the start. The next session's start takes it: E2's re-read (`DrainEngine.readFromStart`), then nil.
    /// Never in the middle of a session. Absent from a state.json written before it.
    public var readAgainAskedMs: UInt64?
    /// PKG-7a (#07f51326): the phone time a session last started an owner's re-read; Status tells the owner when the ring
    /// was read again. Cleared by a new restart event while the mark stands (#1ce7ae71), so Status shows the plain line
    /// again. Display only: it gates nothing. Absent from a state.json written before it (and `read_again_mark_ms`,
    /// its predecessor on this branch, is ignored).
    public var readAgainStartedMs: UInt64?
    /// LIVE-1 (audit A): the live stream (`LiveKind`'s raw value) a live session started and has not yet seen stopped:
    /// set before its start is sent, cleared once real-time OFF and the restore were both written, whatever their replies. While it is set, the
    /// next drain first runs a cleanup-only live session (`DrainEngine.run`). Absent from a state.json written before it.
    public var liveCleanup: String?
    /// METRICS-1: what the ring last said of each sensor, by `RingSensor.rawValue`. Absent from a state.json written before.
    public var sensors: [String: SensorState]?
    /// METRICS-1: the owner was told that the battery is low, and no level of 25 or more came since (`takeBattery`). Nil:
    /// a state.json written before it, or no level yet.
    public var batteryLowTold: Bool?

    public init(peripheralId: String, hardwareId: String?, firmware: String?, bootloader: String?, api: String?,
                cursorMs: UInt64, marker: Marker?, fetchBackMs: UInt64, ffAtTop: Bool,
                clockRecordKnown: Bool, ownClockMissed: Bool, replaying: Bool, unreachableSuspected: Bool,
                lastEvidenceMs: UInt64, lastNewDataMs: UInt64, lastDrainMs: UInt64, nextAttemptMs: UInt64,
                retryStep: Int, damagedStreak: Int, authFailStreak: Int,
                registrationPending: Bool, verificationPending: Bool,
                batteryPercent: Int? = nil, batteryAtMs: UInt64? = nil, cutoverUtcMs: UInt64? = nil,
                offlineCopyConfirmed: Bool? = nil, clockEpoch: ClockEpoch? = nil, cleanBeforeMs: UInt64? = nil,
                restartSeenMs: UInt64? = nil, restart: RestartNote? = nil, cleanFrame: PhoneReading? = nil,
                frozenSinceMs: UInt64? = nil, resetReadId: String? = nil, resetReadDone: String? = nil,
                readAgainAskedMs: UInt64? = nil, readAgainStartedMs: UInt64? = nil, liveCleanup: String? = nil,
                sensors: [String: SensorState]? = nil, batteryLowTold: Bool? = nil) {
        self.peripheralId = peripheralId
        self.hardwareId = hardwareId
        self.firmware = firmware
        self.bootloader = bootloader
        self.api = api
        self.cursorMs = cursorMs
        self.marker = marker
        self.fetchBackMs = fetchBackMs
        self.ffAtTop = ffAtTop
        self.clockRecordKnown = clockRecordKnown
        self.ownClockMissed = ownClockMissed
        self.replaying = replaying
        self.unreachableSuspected = unreachableSuspected
        self.lastEvidenceMs = lastEvidenceMs
        self.lastNewDataMs = lastNewDataMs
        self.lastDrainMs = lastDrainMs
        self.nextAttemptMs = nextAttemptMs
        self.retryStep = retryStep
        self.damagedStreak = damagedStreak
        self.authFailStreak = authFailStreak
        self.registrationPending = registrationPending
        self.verificationPending = verificationPending
        self.batteryPercent = batteryPercent
        self.batteryAtMs = batteryAtMs
        self.cutoverUtcMs = cutoverUtcMs
        self.offlineCopyConfirmed = offlineCopyConfirmed
        self.clockEpoch = clockEpoch
        self.cleanBeforeMs = cleanBeforeMs
        self.restartSeenMs = restartSeenMs
        self.restart = restart
        self.cleanFrame = cleanFrame
        self.frozenSinceMs = frozenSinceMs
        self.resetReadId = resetReadId
        self.resetReadDone = resetReadDone
        self.readAgainAskedMs = readAgainAskedMs
        self.readAgainStartedMs = readAgainStartedMs
        self.liveCleanup = liveCleanup
        self.sensors = sensors
        self.batteryLowTold = batteryLowTold
    }

    enum CodingKeys: String, CodingKey {
        case peripheralId = "peripheral_id", hardwareId = "hardware_id", firmware, bootloader, api
        case cursorMs = "cursor_ms", marker, fetchBackMs = "fetch_back_ms", ffAtTop = "ff_at_top"
        case clockRecordKnown = "clock_record_known", ownClockMissed = "own_clock_missed"
        case replaying, unreachableSuspected = "unreachable_suspected"
        case lastEvidenceMs = "last_evidence_ms", lastNewDataMs = "last_new_data_ms"
        case lastDrainMs = "last_drain_ms", nextAttemptMs = "next_attempt_ms", retryStep = "retry_step"
        case damagedStreak = "damaged_streak", authFailStreak = "auth_fail_streak"
        case registrationPending = "registration_pending", verificationPending = "verification_pending"
        case batteryPercent = "battery_percent", batteryAtMs = "battery_at_ms", cutoverUtcMs = "cutover_utc_ms"
        case offlineCopyConfirmed = "offline_copy_confirmed"
        case clockEpoch = "clock_epoch", cleanBeforeMs = "clean_before_ms", restartSeenMs = "restart_seen_ms", restart
        case cleanFrame = "clean_frame", frozenSinceMs = "frozen_since_ms"
        case resetReadId = "reset_read_id", resetReadDone = "reset_read_done"
        case readAgainAskedMs = "read_again_asked_ms", readAgainStartedMs = "read_again_started_ms"
        case liveCleanup = "live_cleanup", sensors, batteryLowTold = "battery_low_told"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(peripheralId, forKey: .peripheralId)
        try c.encode(hardwareId, forKey: .hardwareId)
        try c.encode(firmware, forKey: .firmware)
        try c.encode(bootloader, forKey: .bootloader)
        try c.encode(api, forKey: .api)
        try c.encode(cursorMs, forKey: .cursorMs)
        try c.encode(marker, forKey: .marker)
        try c.encode(fetchBackMs, forKey: .fetchBackMs)
        try c.encode(ffAtTop, forKey: .ffAtTop)
        try c.encode(clockRecordKnown, forKey: .clockRecordKnown)
        try c.encode(ownClockMissed, forKey: .ownClockMissed)
        try c.encode(replaying, forKey: .replaying)
        try c.encode(unreachableSuspected, forKey: .unreachableSuspected)
        try c.encode(lastEvidenceMs, forKey: .lastEvidenceMs)
        try c.encode(lastNewDataMs, forKey: .lastNewDataMs)
        try c.encode(lastDrainMs, forKey: .lastDrainMs)
        try c.encode(nextAttemptMs, forKey: .nextAttemptMs)
        try c.encode(retryStep, forKey: .retryStep)
        try c.encode(damagedStreak, forKey: .damagedStreak)
        try c.encode(authFailStreak, forKey: .authFailStreak)
        try c.encode(registrationPending, forKey: .registrationPending)
        try c.encode(verificationPending, forKey: .verificationPending)
        try c.encode(batteryPercent, forKey: .batteryPercent)
        try c.encode(batteryAtMs, forKey: .batteryAtMs)
        try c.encode(cutoverUtcMs, forKey: .cutoverUtcMs)
        try c.encode(offlineCopyConfirmed, forKey: .offlineCopyConfirmed)
        try c.encode(clockEpoch, forKey: .clockEpoch)
        try c.encode(cleanBeforeMs, forKey: .cleanBeforeMs)
        try c.encode(restartSeenMs, forKey: .restartSeenMs)
        try c.encode(restart, forKey: .restart)
        try c.encode(cleanFrame, forKey: .cleanFrame)
        try c.encode(frozenSinceMs, forKey: .frozenSinceMs)
        try c.encode(resetReadId, forKey: .resetReadId)
        try c.encode(resetReadDone, forKey: .resetReadDone)
        try c.encode(readAgainAskedMs, forKey: .readAgainAskedMs)
        try c.encode(readAgainStartedMs, forKey: .readAgainStartedMs)
        try c.encode(liveCleanup, forKey: .liveCleanup)
        try c.encode(sensors, forKey: .sensors)
        try c.encode(batteryLowTold, forKey: .batteryLowTold)
    }
}

/// PKG-7 (D4): the reference of the chain of epochs, written by the FINAL that accepted it.
public struct ClockEpoch: Codable, Equatable, Sendable {
    /// The counter's zero in the chain's clock: the phone time the own 0x42 carries, less `offsetMs`, less its ring_ms.
    public var epochMs: Int64
    /// The phone time (whole seconds, in ms) the own 0x42 carries.
    public var atMs: UInt64
    /// The phone clock's steps measured since the chain began (S11): the phone time less the chain's clock.
    public var offsetMs: Int64
    /// The monotonic reading taken with `atMs`; nil when the platform gave none. Never stored (the ruling of 2026-12-17):
    /// a decoded epoch has none, and StateStore puts it back from memory while the process that read it runs.
    public var mono: MonoReading?
    /// The time the comparison that admitted this epoch spanned (0 for the chain's first link); rule SPAN.
    public var spanMs: UInt64

    public init(epochMs: Int64, atMs: UInt64, offsetMs: Int64 = 0, mono: MonoReading? = nil, spanMs: UInt64 = 0) {
        self.epochMs = epochMs
        self.atMs = atMs
        self.offsetMs = offsetMs
        self.mono = mono
        self.spanMs = spanMs
    }

    enum CodingKeys: String, CodingKey {
        case epochMs = "epoch_ms", atMs = "at_ms", offsetMs = "offset_ms", spanMs = "span_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        epochMs = try c.decode(Int64.self, forKey: .epochMs)
        atMs = try c.decode(UInt64.self, forKey: .atMs)
        offsetMs = try c.decodeIfPresent(Int64.self, forKey: .offsetMs) ?? 0
        mono = nil   // a `mono` key a state.json before the ruling wrote is ignored
        spanMs = try c.decodeIfPresent(UInt64.self, forKey: .spanMs) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(epochMs, forKey: .epochMs)
        try c.encode(atMs, forKey: .atMs)
        try c.encode(offsetMs, forKey: .offsetMs)
        try c.encode(spanMs, forKey: .spanMs)
    }
}

/// PKG-7: a proven counter restart: the old boot's top, whether the re-read from 0 after the new counter passed it was
/// set going, and whether the counter went back (only then that re-read runs).
public struct RestartNote: Codable, Equatable, Sendable {
    public var oldTopMs: UInt64
    public var crossoverDone: Bool
    public var counterBack: Bool
    /// z7: `counterBack` comes from an ahead note only (a record stored above the counter's reach), not from a counter
    /// proven to have gone back; re-anchor is not refused for it. Absent from a state.json written before it: false.
    public var ahead: Bool

    public init(oldTopMs: UInt64, crossoverDone: Bool, counterBack: Bool, ahead: Bool = false) {
        self.oldTopMs = oldTopMs
        self.crossoverDone = crossoverDone
        self.counterBack = counterBack
        self.ahead = ahead
    }

    enum CodingKeys: String, CodingKey {
        case oldTopMs = "old_top_ms", crossoverDone = "crossover_done", counterBack = "counter_back", ahead
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        oldTopMs = try c.decode(UInt64.self, forKey: .oldTopMs)
        crossoverDone = try c.decode(Bool.self, forKey: .crossoverDone)
        counterBack = try c.decodeIfPresent(Bool.self, forKey: .counterBack) ?? false
        ahead = try c.decodeIfPresent(Bool.self, forKey: .ahead) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(oldTopMs, forKey: .oldTopMs)
        try c.encode(crossoverDone, forKey: .crossoverDone)
        try c.encode(counterBack, forKey: .counterBack)
        try c.encode(ahead, forKey: .ahead)
    }
}

/// One sealed batch waiting for a 200.
public struct OutboxEntry: Codable, Equatable, Sendable {
    public var batchId: String
    public var serial: String
    public var file: String
    public var attempts: Int
    public var nextTryMs: UInt64
    public var fetchedAtMs: UInt64
    public var ownClockRecords: Int
    /// The `at_ms` of every `tz_log` entry this batch's header carried (amendment 14 G-3); `[]` for an
    /// orphan file's entry. Use `BatchHeader.carriedTzAtMs` to fill it.
    public var tzAtMs: [UInt64]

    public init(batchId: String, serial: String, file: String, attempts: Int, nextTryMs: UInt64,
                fetchedAtMs: UInt64, ownClockRecords: Int, tzAtMs: [UInt64]) {
        self.batchId = batchId
        self.serial = serial
        self.file = file
        self.attempts = attempts
        self.nextTryMs = nextTryMs
        self.fetchedAtMs = fetchedAtMs
        self.ownClockRecords = ownClockRecords
        self.tzAtMs = tzAtMs
    }

    enum CodingKeys: String, CodingKey {
        case batchId = "batch_id", serial, file, attempts, nextTryMs = "next_try_ms"
        case fetchedAtMs = "fetched_at_ms", ownClockRecords = "own_clock_records", tzAtMs = "tz_at_ms"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(batchId, forKey: .batchId)
        try c.encode(serial, forKey: .serial)
        try c.encode(file, forKey: .file)
        try c.encode(attempts, forKey: .attempts)
        try c.encode(nextTryMs, forKey: .nextTryMs)
        try c.encode(fetchedAtMs, forKey: .fetchedAtMs)
        try c.encode(ownClockRecords, forKey: .ownClockRecords)
        try c.encode(tzAtMs, forKey: .tzAtMs)
    }
}

public enum InstallState: String, Codable, Sendable {
    case none, sent, acked, refused, unknown
}

/// The pairing wizard's persisted progress.
public struct WizardState: Codable, Equatable, Sendable {
    public var serial: String
    /// "prepare" or "reset"; "adopt" for a take-over (amendment 29 §5).
    public var part: String
    public var keySha256: String?
    public var escrowConfirmed: Bool
    public var offlineCopyConfirmed: Bool
    public var ownerResetConfirmed: Bool
    public var peripheralId: String?
    public var hardwareId: String?
    public var firmware: String?
    public var bootloader: String?
    public var api: String?
    public var promptSeen: Bool
    public var probeClass: String?
    public var bondProven: Bool
    /// "A", "B" or nil (amendment 1 G1-1: there is no evidence C).
    public var resetEvidence: String?
    public var installState: InstallState
    public var installAttempts: Int
    public var installAckInferred: Bool
    public var authOk: Bool
    public var verifiedReported: Bool
    public var reconnectOk: Bool
    public var bundlingApproved: Bool
    /// Authentications of the wizard that ended without a result since the last 00 (amendment 22 item 4); 0
    /// when the key is absent.
    public var authNoResult: Int
    /// An install of this wizard was sent (amendment 25): set with every "sent", cleared only by an
    /// authentication result other than 00; false when the key is absent.
    public var installSentBefore: Bool
    /// Every install of this wizard was refused outright at R9 (audit wizard-1, the PA's ruling): set false by
    /// each "sent", restored only by R9's explicit refusal (`25 01 xx` or `2f 02 2f xx`, xx not 00), and false
    /// when the key is absent.
    public var installRefusedOnly: Bool
    /// R3 (the Oura app cut off) and R4 (Forget This Device) confirmed since the last R2 (ios-app-flow-2): a
    /// resume asks the first one not confirmed. False when the key is absent (an earlier build's record asks
    /// both again).
    public var ouraAppCutOffConfirmed: Bool
    public var forgottenConfirmed: Bool
    /// Part "adopt" (amendment 29 §5.3 RA1): the server's key was not yet verified when the take-over began,
    /// so RA7 proves it after RA6's 00. False when absent.
    public var keyUnverified: Bool
    /// Amendment 29 §5.10 item 4: a connect by the ring entry's identifier failed, so the next run's flow
    /// scans for the ring. False when absent.
    public var scan: Bool
    /// PKG-7 (rule CLEAN): the phone's clocks when R2's page, which asks for the reset, was first shown; written once.
    /// Nil when absent, and on a phone with no monotonic clock.
    public var resetPage: PhoneReading?

    public init(serial: String, part: String, keySha256: String?,
                escrowConfirmed: Bool, offlineCopyConfirmed: Bool, ownerResetConfirmed: Bool,
                peripheralId: String?, hardwareId: String?, firmware: String?, bootloader: String?, api: String?,
                promptSeen: Bool, probeClass: String?, bondProven: Bool, resetEvidence: String?,
                installState: InstallState, installAttempts: Int, installAckInferred: Bool,
                authOk: Bool, verifiedReported: Bool, reconnectOk: Bool, bundlingApproved: Bool,
                authNoResult: Int = 0, installSentBefore: Bool = false,
                ouraAppCutOffConfirmed: Bool = false, forgottenConfirmed: Bool = false, installRefusedOnly: Bool = false,
                keyUnverified: Bool = false, scan: Bool = false, resetPage: PhoneReading? = nil) {
        self.serial = serial
        self.part = part
        self.keySha256 = keySha256
        self.escrowConfirmed = escrowConfirmed
        self.offlineCopyConfirmed = offlineCopyConfirmed
        self.ownerResetConfirmed = ownerResetConfirmed
        self.peripheralId = peripheralId
        self.hardwareId = hardwareId
        self.firmware = firmware
        self.bootloader = bootloader
        self.api = api
        self.promptSeen = promptSeen
        self.probeClass = probeClass
        self.bondProven = bondProven
        self.resetEvidence = resetEvidence
        self.installState = installState
        self.installAttempts = installAttempts
        self.installAckInferred = installAckInferred
        self.authOk = authOk
        self.verifiedReported = verifiedReported
        self.reconnectOk = reconnectOk
        self.bundlingApproved = bundlingApproved
        self.authNoResult = authNoResult
        self.installSentBefore = installSentBefore
        self.ouraAppCutOffConfirmed = ouraAppCutOffConfirmed
        self.forgottenConfirmed = forgottenConfirmed
        self.installRefusedOnly = installRefusedOnly
        self.keyUnverified = keyUnverified
        self.scan = scan
        self.resetPage = resetPage
    }

    enum CodingKeys: String, CodingKey {
        case serial, part, keySha256 = "key_sha256"
        case escrowConfirmed = "escrow_confirmed", offlineCopyConfirmed = "offline_copy_confirmed"
        case ownerResetConfirmed = "owner_reset_confirmed", peripheralId = "peripheral_id"
        case hardwareId = "hardware_id", firmware, bootloader, api
        case promptSeen = "prompt_seen", probeClass = "probe_class", bondProven = "bond_proven"
        case resetEvidence = "reset_evidence", installState = "install_state", installAttempts = "install_attempts"
        case installAckInferred = "install_ack_inferred", authOk = "auth_ok", verifiedReported = "verified_reported"
        case reconnectOk = "reconnect_ok", bundlingApproved = "bundling_approved"
        case authNoResult = "auth_no_result", installSentBefore = "install_sent_before"
        case ouraAppCutOffConfirmed = "oura_app_cut_off_confirmed", forgottenConfirmed = "forgotten_confirmed"
        case installRefusedOnly = "install_refused_only"
        case keyUnverified = "key_unverified", scan, resetPage = "reset_page"
    }

    /// Every key as C3-G3 has it; the keys added later (amendment 22 item 4, amendment 25, ios-app-flow-2, wizard-1,
    /// amendment 29, PKG-7)
    /// default when absent, so a record written by an earlier build still decodes.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        serial = try c.decode(String.self, forKey: .serial)
        part = try c.decode(String.self, forKey: .part)
        keySha256 = try c.decodeIfPresent(String.self, forKey: .keySha256)
        escrowConfirmed = try c.decode(Bool.self, forKey: .escrowConfirmed)
        offlineCopyConfirmed = try c.decode(Bool.self, forKey: .offlineCopyConfirmed)
        ownerResetConfirmed = try c.decode(Bool.self, forKey: .ownerResetConfirmed)
        peripheralId = try c.decodeIfPresent(String.self, forKey: .peripheralId)
        hardwareId = try c.decodeIfPresent(String.self, forKey: .hardwareId)
        firmware = try c.decodeIfPresent(String.self, forKey: .firmware)
        bootloader = try c.decodeIfPresent(String.self, forKey: .bootloader)
        api = try c.decodeIfPresent(String.self, forKey: .api)
        promptSeen = try c.decode(Bool.self, forKey: .promptSeen)
        probeClass = try c.decodeIfPresent(String.self, forKey: .probeClass)
        bondProven = try c.decode(Bool.self, forKey: .bondProven)
        resetEvidence = try c.decodeIfPresent(String.self, forKey: .resetEvidence)
        installState = try c.decode(InstallState.self, forKey: .installState)
        installAttempts = try c.decode(Int.self, forKey: .installAttempts)
        installAckInferred = try c.decode(Bool.self, forKey: .installAckInferred)
        authOk = try c.decode(Bool.self, forKey: .authOk)
        verifiedReported = try c.decode(Bool.self, forKey: .verifiedReported)
        reconnectOk = try c.decode(Bool.self, forKey: .reconnectOk)
        bundlingApproved = try c.decode(Bool.self, forKey: .bundlingApproved)
        authNoResult = try c.decodeIfPresent(Int.self, forKey: .authNoResult) ?? 0
        installSentBefore = try c.decodeIfPresent(Bool.self, forKey: .installSentBefore) ?? false
        ouraAppCutOffConfirmed = try c.decodeIfPresent(Bool.self, forKey: .ouraAppCutOffConfirmed) ?? false
        forgottenConfirmed = try c.decodeIfPresent(Bool.self, forKey: .forgottenConfirmed) ?? false
        installRefusedOnly = try c.decodeIfPresent(Bool.self, forKey: .installRefusedOnly) ?? false
        keyUnverified = try c.decodeIfPresent(Bool.self, forKey: .keyUnverified) ?? false
        scan = try c.decodeIfPresent(Bool.self, forKey: .scan) ?? false
        resetPage = try c.decodeIfPresent(PhoneReading.self, forKey: .resetPage)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(serial, forKey: .serial)
        try c.encode(part, forKey: .part)
        try c.encode(keySha256, forKey: .keySha256)
        try c.encode(escrowConfirmed, forKey: .escrowConfirmed)
        try c.encode(offlineCopyConfirmed, forKey: .offlineCopyConfirmed)
        try c.encode(ownerResetConfirmed, forKey: .ownerResetConfirmed)
        try c.encode(peripheralId, forKey: .peripheralId)
        try c.encode(hardwareId, forKey: .hardwareId)
        try c.encode(firmware, forKey: .firmware)
        try c.encode(bootloader, forKey: .bootloader)
        try c.encode(api, forKey: .api)
        try c.encode(promptSeen, forKey: .promptSeen)
        try c.encode(probeClass, forKey: .probeClass)
        try c.encode(bondProven, forKey: .bondProven)
        try c.encode(resetEvidence, forKey: .resetEvidence)
        try c.encode(installState, forKey: .installState)
        try c.encode(installAttempts, forKey: .installAttempts)
        try c.encode(installAckInferred, forKey: .installAckInferred)
        try c.encode(authOk, forKey: .authOk)
        try c.encode(verifiedReported, forKey: .verifiedReported)
        try c.encode(reconnectOk, forKey: .reconnectOk)
        try c.encode(bundlingApproved, forKey: .bundlingApproved)
        try c.encode(authNoResult, forKey: .authNoResult)
        try c.encode(installSentBefore, forKey: .installSentBefore)
        try c.encode(ouraAppCutOffConfirmed, forKey: .ouraAppCutOffConfirmed)
        try c.encode(forgottenConfirmed, forKey: .forgottenConfirmed)
        try c.encode(installRefusedOnly, forKey: .installRefusedOnly)
        try c.encode(keyUnverified, forKey: .keyUnverified)
        try c.encode(scan, forKey: .scan)
        try c.encode(resetPage, forKey: .resetPage)
    }
}

/// The whole of state.json.
public struct AppState: Codable, Equatable, Sendable {
    public var v: Int
    public var rings: [String: RingState]
    public var outbox: [OutboxEntry]
    public var tzLog: [TzEntry]
    public var lastTz: String?
    public var rejectionsInARow: Int
    public var syncLatch: Pause?
    public var uploadPause: Pause?
    public var drainPause: Pause?
    public var wizard: WizardState?

    public init(v: Int, rings: [String: RingState], outbox: [OutboxEntry], tzLog: [TzEntry], lastTz: String?,
                rejectionsInARow: Int, syncLatch: Pause?, uploadPause: Pause?, drainPause: Pause?,
                wizard: WizardState?) {
        self.v = v
        self.rings = rings
        self.outbox = outbox
        self.tzLog = tzLog
        self.lastTz = lastTz
        self.rejectionsInARow = rejectionsInARow
        self.syncLatch = syncLatch
        self.uploadPause = uploadPause
        self.drainPause = drainPause
        self.wizard = wizard
    }

    enum CodingKeys: String, CodingKey {
        case v, rings, outbox, tzLog = "tz_log", lastTz = "last_tz", rejectionsInARow = "rejections_in_a_row"
        case syncLatch = "sync_latch", uploadPause = "upload_pause", drainPause = "drain_pause", wizard
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(v, forKey: .v)
        try c.encode(rings, forKey: .rings)
        try c.encode(outbox, forKey: .outbox)
        try c.encode(tzLog, forKey: .tzLog)
        try c.encode(lastTz, forKey: .lastTz)
        try c.encode(rejectionsInARow, forKey: .rejectionsInARow)
        try c.encode(syncLatch, forKey: .syncLatch)
        try c.encode(uploadPause, forKey: .uploadPause)
        try c.encode(drainPause, forKey: .drainPause)
        try c.encode(wizard, forKey: .wizard)
    }
}
