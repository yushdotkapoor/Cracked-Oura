// state.json and the outbox (design v3 G2 "Local state", "One state commit", "Nothing is deleted except after
// a 200"; amendment 1 A3-1 with amendment 3 C3-A3, C3-G3, C3-G4; amendment 14 G-3, G-4).
//
// Layout under `directory`: `state.json`, `Outbox/<batch_id>.orb`, `Outbox/rejected/<batch_id>.orb`. Every
// change of state goes through this class, under one lock. The app's FileStore supplies durability: its
// `writeDurably` writes and fsyncs a file (F_FULLFSYNC on Apple), `syncDirectory` fsyncs a directory.

import Foundation

public enum StateStoreError: Error, Equatable {
    /// state.json exists but is not a state this app can read.
    case unreadable
    /// A batch handed to `update(sealing:)` has no outbox entry naming its file in the new state; nothing
    /// was written.
    case sealedWithoutEntry(String)
    /// A batch id that cannot be a file name (only `a-z`, `0-9` and `-`, 1 to 64 characters); nothing was
    /// written.
    case badBatchId(String)
}

public final class StateStore: @unchecked Sendable {
    /// `Outbox/` plus `Outbox/rejected/` at or above this pause the drain (a1 A3-1).
    static let outboxLimitBytes = 268_435_456
    /// Upload back-off after the n-th failure of one batch: 1, 5, 15, 60 minutes, then every 6 hours (A3).
    static let uploadBackoffMs: [UInt64] = [60_000, 5 * 60_000, 15 * 60_000, 60 * 60_000]
    static let uploadBackoffLastMs: UInt64 = 6 * 3_600_000
    /// `Retry-After` is clamped here, once, to 1 to 3,600 seconds (amendment 18 K): below 1 it
    /// waits 1 s, above 3,600 (up to `Int.max`) it waits 3,600 s, with no overflow.
    static let minRetryAfterSeconds = 1
    static let maxRetryAfterSeconds = 3_600
    static let rejectionsBeforePause = 3

    public static let pauseOutboxFull = "outbox_full"
    public static let pauseDamaged = "damaged"

    private let files: FileStore
    private let notifier: Notifier
    private let lock = NSLock()
    public let directory: String
    public let outboxDirectory: String
    public let rejectedDirectory: String
    private let statePath: String
    private let stateTempPath: String
    /// PKG-7a (the Project Agent's ruling of 2026-12-17): the monotonic readings of the last commit, in memory only.
    /// state.json holds none, so a new process (a relaunch) starts without them and every rule that compares one refuses
    /// or falls back. Each goes back only onto the value it was committed with.
    private var monos = Monos()

    public init(files: FileStore, directory: String, notifier: Notifier) {
        self.files = files
        self.notifier = notifier
        self.directory = directory
        outboxDirectory = directory + "/Outbox"
        rejectedDirectory = directory + "/Outbox/rejected"
        statePath = directory + "/state.json"
        stateTempPath = directory + "/state.json.tmp"
    }

    /// The path of an outbox entry's file, for the uploader.
    public func path(of entry: OutboxEntry) -> String { outboxDirectory + "/" + entry.file }

    // MARK: Reading and the one commit

    /// A snapshot of state.json; a fresh state when there is none yet. Never written back by callers.
    public func read() throws -> AppState {
        try lock.withLock { try load() }
    }

    /// THE ONLY WAY TO CHANGE STATE (C3-G4). Under the lock: load the current file, apply `body`, write each
    /// batch file (`.orb.tmp`, fsync, rename to `.orb`), fsync `Outbox/`, then write `state.json.tmp`, fsync,
    /// rename over `state.json`, fsync the directory. The last rename is the commit point. When `body` throws,
    /// or a sealed batch has no entry naming its file in the new state, nothing is written. `body` must not
    /// call any method of this store (the lock is not re-entrant). Sets of `upload_pause` and `drain_pause`
    /// raise a local notification (amendment 14 G-4).
    @discardableResult
    public func update(sealing batches: [(id: String, body: [UInt8])] = [],
                       _ body: (inout AppState) throws -> Void) throws -> AppState {
        try lock.withLock {
            var state = try load()
            let before = state
            try body(&state)
            for batch in batches {
                guard Self.isValidBatchId(batch.id) else { throw StateStoreError.badBatchId(batch.id) }
                let file = batch.id + ".orb"
                guard state.outbox.contains(where: { $0.batchId == batch.id && $0.file == file }) else {
                    throw StateStoreError.sealedWithoutEntry(batch.id)
                }
            }
            for batch in batches {
                let final = outboxDirectory + "/" + batch.id + ".orb"
                try files.writeDurably(final + ".tmp", batch.body)
                try files.rename(final + ".tmp", final)
            }
            if !batches.isEmpty { try files.syncDirectory(outboxDirectory) }
            try commit(state, before: before)
            return state
        }
    }

    // MARK: Launch

    /// The launch rules of v3 G2 and C3-G3, in one pass:
    /// - `.orb.tmp` files and a `state.json.tmp` are removed: they were never sealed or committed;
    /// - an entry whose file is missing from `Outbox/` is removed and its ring is rebased (cursor 0, no marker,
    ///   `replaying` set), because the app cannot know which records the file held. If the file is in
    ///   `Outbox/rejected/`, a rejection moved it and crashed before its commit: the entry is removed and
    ///   nothing is rebased, as when that rejection completes;
    /// - an `.orb` file with no entry gets one (the serial from its header, `fetched_at_ms` = now,
    ///   `own_clock_records` 0, `tz_at_ms` empty) and is uploaded; a file whose header or name cannot be read
    ///   is moved to `Outbox/rejected/`;
    /// - LIVE-1 (audit A): a ring whose `live_cleanup` is set (a live session the app could not end) is due now, so its
    ///   next drain, which runs the cleanup first, is armed at this launch. Once per launch: no retry loop.
    @discardableResult
    public func recoverAtLaunch(nowMs: UInt64) throws -> AppState {
        try lock.withLock {
            var state = try load()
            let before = state
            for name in try files.list(directory) where name == "state.json.tmp" {
                try files.remove(stateTempPath)
            }
            var outboxNames = Set<String>()
            for name in try files.list(outboxDirectory) {
                if name.hasSuffix(".orb.tmp") {
                    try files.remove(outboxDirectory + "/" + name)
                } else if name.hasSuffix(".orb") {
                    outboxNames.insert(name)
                }
            }
            let rejectedNames = Set(try files.list(rejectedDirectory).filter { $0.hasSuffix(".orb") })

            var kept: [OutboxEntry] = []
            for entry in state.outbox {
                if outboxNames.contains(entry.file) {
                    kept.append(entry)
                } else if !rejectedNames.contains(entry.file), var ring = state.rings[entry.serial] {
                    ring.cursorMs = 0
                    ring.marker = nil
                    ring.fetchBackMs = 0
                    ring.replaying = true
                    state.rings[entry.serial] = ring
                }
            }
            state.outbox = kept

            var movedToRejected = false
            let known = Set(state.outbox.map(\.file))
            for name in outboxNames.sorted() where !known.contains(name) {
                let id = String(name.dropLast(".orb".count))
                let body = try files.read(outboxDirectory + "/" + name)
                if Self.isValidBatchId(id), let body, let serial = BatchFile.serial(ofBody: body) {
                    state.outbox.append(OutboxEntry(batchId: id, serial: serial, file: name, attempts: 0, nextTryMs: 0,
                                                    fetchedAtMs: nowMs, ownClockRecords: 0, tzAtMs: []))
                } else if !rejectedNames.contains(name) {
                    try files.rename(outboxDirectory + "/" + name, rejectedDirectory + "/" + name)
                    movedToRejected = true
                }
            }
            if movedToRejected {
                try files.syncDirectory(rejectedDirectory)
                try files.syncDirectory(outboxDirectory)
            }
            for (serial, ring) in state.rings where ring.liveCleanup != nil && ring.nextAttemptMs > nowMs {
                state.rings[serial]?.nextAttemptMs = nowMs
            }
            if state != before { try commit(state, before: before) }
            return state
        }
    }

    // MARK: Uploads (a1 A3-1)

    /// What the uploader may send now, in seal order: nothing while `upload_pause` is set; never a batch of a
    /// ring whose `registration_pending` is true, nor one whose `next_try_ms` is in the future. A `next_try_ms`
    /// further ahead than the longest wait set here (6 hours) comes only from a phone clock corrected
    /// backwards (m-D8), and counts as come. No answer sets more: back-off and showBug (507 included) end at
    /// 6 hours, a Retry-After is clamped to 1 hour (testEveryWaitAnAnswerSetsIsWithinTheBound).
    public func uploadable(nowMs: UInt64) throws -> [OutboxEntry] {
        try lock.withLock { Self.uploadable(try load(), nowMs: nowMs) }
    }

    /// `uploadable(nowMs:)` of a state already read (the Today strip's count).
    public static func uploadable(_ state: AppState, nowMs: UInt64) -> [OutboxEntry] {
        guard state.uploadPause == nil else { return [] }
        return state.outbox.filter { entry in
            if let ring = state.rings[entry.serial], ring.registrationPending { return false }
            return entry.nextTryMs <= nowMs || entry.nextTryMs - nowMs > uploadBackoffLastMs
        }
    }

    /// Records the answer to one upload (A3, a1 A3-1, C3-A3, C3-G1 rule 3, amendment 14 G-3):
    /// - done: the entry is removed and committed, then the file; the `tz_log` entries the batch carried are
    ///   dropped; the rejection counter is reset; when `newCount` is above the batch's own-0x42 count, the
    ///   ring's `last_new_data_ms` and `last_evidence_ms` become the later of their value and the batch's
    ///   `fetched_at_ms`, and `unreachable_suspected` is cleared;
    /// - reject(code): the file moves to `Outbox/rejected/` and the entry is removed; the third rejection in a
    ///   row sets `upload_pause` with that code;
    /// - pauseUploads(code), stopAuth(code): the file stays; `upload_pause` is set with the code; for
    ///   `ring_not_registered` the ring's `registration_pending` and `verification_pending` are set too, so that
    ///   it is registered again and its key proven again (amendment 29 §6.2);
    /// - retryAfter(seconds): the file stays; the next try waits that long, clamped to 1 to 3,600 seconds;
    /// - backoff, showBug: the file stays; the next try waits 1, 5, 15, 60 minutes, then 6 hours.
    /// An unknown batch id changes nothing. A file is never removed except on `done`.
    @discardableResult
    public func recordUploadResult(batchId: String, action: UploadAction, newCount: Int?, nowMs: UInt64) throws -> AppState {
        try lock.withLock {
            var state = try load()
            let before = state
            guard let index = state.outbox.firstIndex(where: { $0.batchId == batchId }) else { return state }
            let entry = state.outbox[index]
            switch action {
            case .done:
                state.outbox.remove(at: index)
                let carried = Set(entry.tzAtMs)
                state.tzLog.removeAll { carried.contains($0.atMs) }
                state.rejectionsInARow = 0
                if let newCount, newCount > entry.ownClockRecords, var ring = state.rings[entry.serial] {
                    ring.lastNewDataMs = max(ring.lastNewDataMs, entry.fetchedAtMs)
                    ring.lastEvidenceMs = max(ring.lastEvidenceMs, entry.fetchedAtMs)
                    ring.unreachableSuspected = false
                    state.rings[entry.serial] = ring
                }
                try refreshOutboxPause(&state, nowMs: nowMs, removing: entry.file)
                try commit(state, before: before)
                // After the commit. If this fails, the file is an orphan at the next launch and is uploaded
                // again; the server answers "duplicate".
                try? files.remove(outboxDirectory + "/" + entry.file)
                return state
            case .reject(let code):
                try files.rename(outboxDirectory + "/" + entry.file, rejectedDirectory + "/" + entry.file)
                try files.syncDirectory(rejectedDirectory)
                try files.syncDirectory(outboxDirectory)
                state.outbox.remove(at: index)
                state.rejectionsInARow = state.rejectionsInARow < Int.max ? state.rejectionsInARow + 1 : Int.max
                if state.rejectionsInARow >= Self.rejectionsBeforePause, state.uploadPause == nil {
                    state.uploadPause = Pause(reason: code, atMs: nowMs)
                }
            case .pauseUploads(let code), .stopAuth(let code):
                state.outbox[index].attempts = Self.bumped(entry.attempts)
                if state.uploadPause == nil { state.uploadPause = Pause(reason: code, atMs: nowMs) }
                // The server no longer knows the registration (restored from an older archive): register
                // again, as R15's retry does (ios-core-state-3).
                // Amendment 29 §6.2 (data:D4): the restored server may hold the key unverified; the phone's key is
                // the one the ring accepts, so it proves it again.
                if code == "ring_not_registered" {
                    state.rings[entry.serial]?.registrationPending = true
                    state.rings[entry.serial]?.verificationPending = true
                }
            case .retryAfter(let seconds):
                state.outbox[index].attempts = Self.bumped(entry.attempts)
                state.outbox[index].nextTryMs = saturatingAdd(nowMs, Self.retryAfterMs(seconds))
            case .backoff, .showBug:
                let attempts = Self.bumped(entry.attempts)
                state.outbox[index].attempts = attempts
                state.outbox[index].nextTryMs = saturatingAdd(nowMs, Self.uploadBackoffMs(attempts: attempts))
            }
            try refreshOutboxPause(&state, nowMs: nowMs, removing: nil)
            try commit(state, before: before)
            return state
        }
    }

    /// "Retry rejected" (a1 A3-1): renames every file of `Outbox/rejected/` back into `Outbox/`, then adds
    /// their entries, then clears the upload pause, in that order. A crash in between leaves files without
    /// entries, which the next launch adopts. A file whose header cannot be read stays in `rejected/`.
    public func retryRejected() throws {
        try lock.withLock {
            let inOutbox = Set(try files.list(outboxDirectory))
            var moved: [(name: String, serial: String)] = []
            for name in try files.list(rejectedDirectory).sorted() where name.hasSuffix(".orb") && !inOutbox.contains(name) {
                let id = String(name.dropLast(".orb".count))
                guard Self.isValidBatchId(id), let body = try files.read(rejectedDirectory + "/" + name),
                      let serial = BatchFile.serial(ofBody: body)
                else { continue }
                try files.rename(rejectedDirectory + "/" + name, outboxDirectory + "/" + name)
                moved.append((name, serial))
            }
            if !moved.isEmpty {
                try files.syncDirectory(outboxDirectory)
                try files.syncDirectory(rejectedDirectory)
            }
            var state = try load()
            let before = state
            let known = Set(state.outbox.map(\.file))
            for (name, serial) in moved where !known.contains(name) {
                // The time it was fetched is not known here; 0 lets evidence rule 3 clear the flag without
                // moving the evidence times.
                state.outbox.append(OutboxEntry(batchId: String(name.dropLast(".orb".count)), serial: serial, file: name,
                                                attempts: 0, nextTryMs: 0, fetchedAtMs: 0, ownClockRecords: 0, tzAtMs: []))
            }
            state.uploadPause = nil
            state.rejectionsInARow = 0
            if state != before { try commit(state, before: before) }
        }
    }

    // MARK: Pauses and the latch

    /// Sets `drain_pause` with reason `outbox_full` when `Outbox/` plus `Outbox/rejected/` hold 268,435,456
    /// bytes or more, and clears that reason, by itself, below. A `damaged` pause is left alone: only the
    /// owner clears it.
    @discardableResult
    public func refreshOutboxPause(nowMs: UInt64) throws -> AppState {
        try lock.withLock {
            var state = try load()
            let before = state
            try refreshOutboxPause(&state, nowMs: nowMs, removing: nil, always: true)
            if state != before { try commit(state, before: before) }
            return state
        }
    }

    /// The owner's "Try again", and after a new bundle is imported: clears `upload_pause` and the rejection
    /// counter.
    public func clearUploadPause() throws {
        try change { state in
            state.uploadPause = nil
            state.rejectionsInARow = 0
        }
    }

    /// The owner's "Resume": clears `drain_pause` and zeroes every ring's `damaged_streak`. An `outbox_full`
    /// pause comes back at the next session's START if the outbox is still full.
    public func clearDrainPause() throws {
        try change { state in
            state.drainPause = nil
            for serial in state.rings.keys { state.rings[serial]!.damagedStreak = 0 }
        }
    }

    /// The owner clears the sync latch on the page that states its reason; this also zeroes every ring's
    /// `auth_fail_streak`. With `shown`, the latch that page showed: another one, or none, is left as it is,
    /// checked in the same update, and `GuardError.notAllowed` is thrown without a write.
    public func clearLatch(shown: Pause? = nil) throws {
        try change { state in
            if let shown, state.syncLatch != shown { throw GuardError.notAllowed }
            state.syncLatch = nil
            for serial in state.rings.keys { state.rings[serial]!.authFailStreak = 0 }
        }
    }

    /// Amendment 29 §6.2: each ring entry takes the cutover of the server's ring object for its serial while
    /// that ring is "registered" and the value is not null; a null never overwrites it (the restore case).
    /// PKG-7 (rule CLEAN): an entry with no clean time also adopts the object's; `phoneNowMs` and `mono` are the phone's
    /// clocks read as the answer arrived. Writes only when an entry changes.
    public func noteCutovers(_ rings: [RingInfo], phoneNowMs: UInt64, mono: MonoReading?) throws {
        try change { state in
            for ring in rings where ring.state == "registered" {
                guard var entry = state.rings[ring.serial] else { continue }
                if let cutover = ring.cutoverUtcMs { entry.cutoverUtcMs = cutover }
                #if !RING_J_TEST   // the J build has no DrainEngine, and asks no server
                DrainEngine.adoptCleanBefore(&entry, serverValueMs: ring.cleanBeforeMs, serverNowMs: ring.serverNowMs,
                                             phoneNowMs: phoneNowMs, mono: mono)
                #endif
                state.rings[ring.serial] = entry
            }
        }
    }

    /// Records the phone's time zone in `tz_log` when its name differs from `last_tz` (v3 A2: one entry when
    /// the app first runs and one each time it sees a different zone; E2: from the first wake after the
    /// change). The drain engine calls it at the start of every session; the app may call it at launch.
    @discardableResult
    public func recordZone(name: String, utcOffsetS: Int, nowMs: UInt64) throws -> AppState {
        try lock.withLock {
            var state = try load()
            guard state.lastTz != name else { return state }
            let before = state
            state.tzLog.append(TzEntry(atMs: nowMs, tz: name, utcOffsetS: utcOffsetS))
            state.lastTz = name
            try commit(state, before: before)
            return state
        }
    }

    // MARK: Internals (called with the lock held)

    private func change(_ body: (inout AppState) throws -> Void) throws {
        try lock.withLock {
            var state = try load()
            let before = state
            try body(&state)
            if state != before { try commit(state, before: before) }
        }
    }

    private func load() throws -> AppState {
        guard let bytes = try files.read(statePath) else {
            return AppState(v: 1, rings: [:], outbox: [], tzLog: [], lastTz: nil, rejectionsInARow: 0, syncLatch: nil,
                            uploadPause: nil, drainPause: nil, wizard: nil)
        }
        guard var state = try? JSONDecoder().decode(AppState.self, from: Data(bytes)), state.v == 1 else {
            throw StateStoreError.unreadable
        }
        monos.restore(&state)
        return state
    }

    /// The second half of the one commit: `state.json.tmp`, fsync, rename over `state.json`, fsync the
    /// directory. Then the notifications for pauses this commit set.
    private func commit(_ state: AppState, before: AppState) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = Array(try encoder.encode(state))
        try files.writeDurably(stateTempPath, bytes)
        try files.rename(stateTempPath, statePath)
        try files.syncDirectory(directory)
        monos = Monos(state)
        if let pause = state.uploadPause, pause.reason != before.uploadPause?.reason {
            notifier.notify(kind: "upload_pause",
                            text: "Uploads to your server are paused (\(pause.reason)). Ring data is kept on this phone.")
        }
        if let pause = state.drainPause, pause.reason != before.drainPause?.reason {
            let text = pause.reason == Self.pauseDamaged
                ? "Ring sync is paused: the ring sent data this app cannot read."
                : "Ring sync is paused: this phone holds 256 MiB of ring data that has not reached your server."
            notifier.notify(kind: "drain_pause", text: text)
        }
    }

    /// The outbox-size rule on a state being changed. `always` false only re-checks a set `outbox_full`
    /// pause (an upload result only shrinks the outbox, so it can clear the pause but never set it).
    /// `removing` is a file that the caller is about to delete and must not be counted.
    private func refreshOutboxPause(_ state: inout AppState, nowMs: UInt64, removing: String?, always: Bool = false) throws {
        guard always || state.drainPause?.reason == Self.pauseOutboxFull else { return }
        var total = 0
        for dir in [outboxDirectory, rejectedDirectory] {
            for name in try files.list(dir) where name.hasSuffix(".orb") || name.hasSuffix(".orb.tmp") {
                if dir == outboxDirectory, name == removing { continue }
                let (sum, overflow) = total.addingReportingOverflow(max(try files.size(dir + "/" + name), 0))
                total = overflow ? Int.max : sum
            }
        }
        if total >= Self.outboxLimitBytes {
            if state.drainPause == nil { state.drainPause = Pause(reason: Self.pauseOutboxFull, atMs: nowMs) }
        } else if state.drainPause?.reason == Self.pauseOutboxFull {
            state.drainPause = nil
        }
    }

    static func isValidBatchId(_ id: String) -> Bool {
        (1 ... 64).contains(id.utf8.count) && id.utf8.allSatisfy { b in
            (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z")) || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
                || b == UInt8(ascii: "-")
        }
    }

    static func retryAfterMs(_ seconds: Int) -> UInt64 {
        UInt64(min(max(seconds, minRetryAfterSeconds), maxRetryAfterSeconds)) * 1000
    }

    static func uploadBackoffMs(attempts: Int) -> UInt64 {
        attempts >= 1 && attempts <= uploadBackoffMs.count ? uploadBackoffMs[attempts - 1] : uploadBackoffLastMs
    }

    private static func bumped(_ attempts: Int) -> Int { attempts < Int.max ? max(attempts, 0) + 1 : Int.max }
}

/// The readings `StateStore` keeps in memory: each ring's epoch and clean frame, and the wizard's reset page, as committed.
private struct Monos {
    var epochs: [String: ClockEpoch] = [:]
    var frames: [String: PhoneReading] = [:]
    var page: (serial: String, reading: PhoneReading)?

    init() {}

    init(_ state: AppState) {
        for (serial, ring) in state.rings {
            epochs[serial] = ring.clockEpoch
            frames[serial] = ring.cleanFrame
        }
        if let w = state.wizard, let p = w.resetPage { page = (w.serial, p) }
    }

    /// A decoded value has no reading; it gets the one it was committed with when all else is equal.
    func restore(_ state: inout AppState) {
        for serial in state.rings.keys {
            state.rings[serial]!.clockEpoch = Self.same(state.rings[serial]!.clockEpoch, epochs[serial]) { $0.mono = nil }
            state.rings[serial]!.cleanFrame = Self.same(state.rings[serial]!.cleanFrame, frames[serial]) { $0.mono = nil }
        }
        if let p = page, state.wizard?.serial == p.serial {
            state.wizard!.resetPage = Self.same(state.wizard!.resetPage, p.reading) { $0.mono = nil }
        }
    }

    private static func same<T: Equatable>(_ decoded: T?, _ kept: T?, stripped: (inout T) -> Void) -> T? {
        guard var k = kept, let d = decoded else { return decoded }
        let full = k
        stripped(&k)
        return k == d ? full : decoded
    }
}
