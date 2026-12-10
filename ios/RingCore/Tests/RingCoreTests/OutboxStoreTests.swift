// StateStore: the one commit, the launch rules, uploads, pauses and counters (v3 G2; a1 A3-1; C3-A3, C3-G3,
// C3-G4; amendment 14 G-3, G-4; the Retry-After clamp ruled on the WP5a review).

import Foundation
import RingCore
import XCTest

final class OutboxStoreTests: XCTestCase {
    let dir = "/app/Ring"
    let serial = "RING0001"
    var files: MemoryFileStore!
    var notifier: RecordingNotifier!
    var store: StateStore!

    override func setUp() {
        files = MemoryFileStore()
        notifier = RecordingNotifier()
        store = StateStore(files: files, directory: dir, notifier: notifier)
    }

    private func entry(_ id: String, serial: String? = nil, own: Int = 0, fetchedAt: UInt64 = 0, tz: [UInt64] = []) -> OutboxEntry {
        OutboxEntry(batchId: id, serial: serial ?? self.serial, file: id + ".orb", attempts: 0, nextTryMs: 0,
                    fetchedAtMs: fetchedAt, ownClockRecords: own, tzAtMs: tz)
    }

    /// Seals one batch with its entry, as ACCEPT does.
    @discardableResult
    private func seal(_ id: String, own: Int = 0, fetchedAt: UInt64 = 0, tz: [UInt64] = [], ring: String? = nil) throws -> AppState {
        let serial = ring ?? self.serial
        return try store.update(sealing: [(id, testBatchBody(batchId: id, serial: serial))]) { state in
            state.outbox.append(self.entry(id, serial: serial, own: own, fetchedAt: fetchedAt, tz: tz))
        }
    }

    private func withRing(_ ring: RingState? = nil) throws {
        try store.update { $0.rings[self.serial] = ring ?? newRingState() }
    }

    private func orbPaths() -> [String] { files.paths.filter { $0.hasSuffix(".orb") } }

    // MARK: read and update

    func testReadWithNoFileIsAFreshState() throws {
        XCTAssertEqual(try store.read(), emptyAppState())
        XCTAssertTrue(files.operations.isEmpty, "reading writes nothing")
    }

    func testAnUnreadableStateThrows() throws {
        files.seed(dir + "/state.json", Array("{not json".utf8))
        XCTAssertThrowsError(try store.read()) { XCTAssertEqual($0 as? StateStoreError, .unreadable) }
        var other = emptyAppState()
        other.v = 2
        files.seed(dir + "/state.json", Array(try JSONEncoder().encode(other)))
        XCTAssertThrowsError(try store.read()) { XCTAssertEqual($0 as? StateStoreError, .unreadable) }
    }

    func testUpdateCommitsAndReadsBack() throws {
        let after = try store.update { $0.rejectionsInARow = 2 }
        XCTAssertEqual(after.rejectionsInARow, 2)
        XCTAssertEqual(try store.read(), after)
        XCTAssertEqual(files.operations, ["write \(dir)/state.json.tmp", "rename \(dir)/state.json.tmp \(dir)/state.json",
                                          "sync \(dir)"])
        // A second store over the same files sees the same state (no cache).
        XCTAssertEqual(try StateStore(files: files, directory: dir, notifier: notifier).read(), after)
    }

    func testUpdateWhoseBodyThrowsWritesNothing() throws {
        struct Boom: Error {}
        try withRing()
        files.clearOperations()
        XCTAssertThrowsError(try store.update(sealing: [("b1", [1, 2, 3])]) { state in
            state.outbox.append(self.entry("b1"))
            throw Boom()
        })
        XCTAssertTrue(files.operations.isEmpty)
        XCTAssertEqual(try store.read().outbox, [])
    }

    /// Three parts of one fetch: every file is written and renamed, the outbox directory synced, then
    /// state.json once (a1 G2-4, v3 G2 "One state commit").
    func testSealingSeveralBatchesIsOneCommit() throws {
        try withRing()
        files.clearOperations()
        let ids = ["b1", "b2", "b3"]
        try store.update(sealing: ids.map { ($0, testBatchBody(batchId: $0, serial: serial)) }) { state in
            for id in ids { state.outbox.append(self.entry(id)) }
            state.rings[self.serial]!.cursorMs = 99
        }
        let o = dir + "/Outbox"
        XCTAssertEqual(files.operations, [
            "write \(o)/b1.orb.tmp", "rename \(o)/b1.orb.tmp \(o)/b1.orb",
            "write \(o)/b2.orb.tmp", "rename \(o)/b2.orb.tmp \(o)/b2.orb",
            "write \(o)/b3.orb.tmp", "rename \(o)/b3.orb.tmp \(o)/b3.orb",
            "sync \(o)",
            "write \(dir)/state.json.tmp", "rename \(dir)/state.json.tmp \(dir)/state.json", "sync \(dir)",
        ])
        XCTAssertEqual(try store.read().outbox.map(\.batchId), ids)
        XCTAssertEqual(try store.read().rings[serial]!.cursorMs, 99)
    }

    func testASealWithoutItsEntryOrWithABadIdWritesNothing() throws {
        try withRing()
        files.clearOperations()
        XCTAssertThrowsError(try store.update(sealing: [("b1", [1])]) { _ in }) {
            XCTAssertEqual($0 as? StateStoreError, .sealedWithoutEntry("b1"))
        }
        XCTAssertThrowsError(try store.update(sealing: [("b1", [1])]) { state in
            var e = self.entry("b1")
            e.file = "other.orb"
            state.outbox.append(e)
        }) { XCTAssertEqual($0 as? StateStoreError, .sealedWithoutEntry("b1")) }
        for bad in ["../state", "B1", "", "a/b", String(repeating: "a", count: 65)] {
            XCTAssertThrowsError(try store.update(sealing: [(bad, [1])]) { state in
                state.outbox.append(OutboxEntry(batchId: bad, serial: self.serial, file: bad + ".orb", attempts: 0,
                                                nextTryMs: 0, fetchedAtMs: 0, ownClockRecords: 0, tzAtMs: []))
            }) { XCTAssertEqual($0 as? StateStoreError, .badBatchId(bad)) }
        }
        XCTAssertTrue(files.operations.isEmpty)
    }

    /// C3-G4: two updates racing from two threads both take effect; an upload result between two seals is not
    /// undone, and no entry is left without its file.
    func testRacingUpdatesBothTakeEffect() throws {
        try withRing()
        for i in 0 ..< 40 { try seal("old-\(i)") }
        let store: StateStore = self.store
        let serial = self.serial
        DispatchQueue.concurrentPerform(iterations: 80) { i in
            if i % 2 == 0 {
                let id = "new-\(i)"
                _ = try? store.update(sealing: [(id, testBatchBody(batchId: id, serial: serial))]) { state in
                    state.outbox.append(OutboxEntry(batchId: id, serial: serial, file: id + ".orb", attempts: 0, nextTryMs: 0,
                                                    fetchedAtMs: 0, ownClockRecords: 0, tzAtMs: []))
                }
            } else {
                _ = try? store.recordUploadResult(batchId: "old-\(i / 2)", action: .done, newCount: 1, nowMs: 5)
            }
        }
        let state = try store.read()
        XCTAssertEqual(Set(state.outbox.map(\.batchId)), Set((0 ..< 40).map { "new-\($0 * 2)" }))
        XCTAssertEqual(Set(orbPaths()), Set(state.outbox.map { dir + "/Outbox/" + $0.file }))
    }

    // MARK: launch

    func testLaunchAdoptsAnOrphanFile() throws {
        try withRing()
        files.seed(dir + "/Outbox/orphan-1.orb", testBatchBody(batchId: "orphan-1", serial: "OTHER0002"))
        let state = try store.recoverAtLaunch(nowMs: 777)
        XCTAssertEqual(state.outbox, [OutboxEntry(batchId: "orphan-1", serial: "OTHER0002", file: "orphan-1.orb", attempts: 0,
                                                  nextTryMs: 0, fetchedAtMs: 777, ownClockRecords: 0, tzAtMs: [])])
        XCTAssertEqual(try store.uploadable(nowMs: 777).map(\.batchId), ["orphan-1"])
    }

    func testLaunchMovesAnUnreadableOrphanToRejected() throws {
        files.seed(dir + "/Outbox/junk-1.orb", Array("ORB1 nonsense".utf8))
        files.seed(dir + "/Outbox/Not_An_Id.orb", testBatchBody(batchId: "x", serial: serial))
        let state = try store.recoverAtLaunch(nowMs: 1)
        XCTAssertEqual(state.outbox, [])
        XCTAssertEqual(orbPaths(), [dir + "/Outbox/rejected/Not_An_Id.orb", dir + "/Outbox/rejected/junk-1.orb"])
        XCTAssertTrue(files.removed.isEmpty, "nothing is deleted")
    }

    func testLaunchRebasesTheRingOfAnEntryWhoseFileIsMissing() throws {
        var ring = newRingState()
        ring.cursorMs = 5000
        ring.marker = Marker(tag: 0x46, ringMs: 5000, bodySha256: String(repeating: "a", count: 64))
        ring.fetchBackMs = 100
        try withRing(ring)
        try store.update { $0.outbox.append(self.entry("lost-1")) }   // an entry with no file
        let state = try store.recoverAtLaunch(nowMs: 1)
        XCTAssertEqual(state.outbox, [])
        let after = state.rings[serial]!
        XCTAssertEqual(after.cursorMs, 0)
        XCTAssertNil(after.marker)
        XCTAssertEqual(after.fetchBackMs, 0)
        XCTAssertTrue(after.replaying, "a rebase sets replaying (C3-G1)")
    }

    /// A rejection renamed the file and crashed before its commit: the entry goes, nothing is rebased.
    func testLaunchDropsAnEntryWhoseFileWasRejectedWithoutRebasing() throws {
        var ring = newRingState()
        ring.cursorMs = 5000
        try withRing(ring)
        try store.update { $0.outbox.append(self.entry("rej-1")) }
        files.seed(dir + "/Outbox/rejected/rej-1.orb", testBatchBody(batchId: "rej-1", serial: serial))
        let state = try store.recoverAtLaunch(nowMs: 1)
        XCTAssertEqual(state.outbox, [])
        XCTAssertEqual(state.rings[serial]!.cursorMs, 5000)
        XCTAssertEqual(orbPaths(), [dir + "/Outbox/rejected/rej-1.orb"])
    }

    func testLaunchRemovesTemporaryFiles() throws {
        try withRing()
        try seal("kept-1")
        files.seed(dir + "/Outbox/torn-1.orb.tmp", [1, 2])
        files.seed(dir + "/state.json.tmp", [3])
        let before = try store.read()
        let state = try store.recoverAtLaunch(nowMs: 1)
        XCTAssertEqual(state, before)
        XCTAssertFalse(files.paths.contains { $0.hasSuffix(".tmp") })
        XCTAssertEqual(Set(files.removed), [dir + "/Outbox/torn-1.orb.tmp", dir + "/state.json.tmp"])
        XCTAssertEqual(orbPaths(), [dir + "/Outbox/kept-1.orb"])
    }

    func testLaunchWithNothingToDoWritesNothing() throws {
        try withRing()
        try seal("kept-1")
        files.clearOperations()
        _ = try store.recoverAtLaunch(nowMs: 1)
        XCTAssertTrue(files.operations.isEmpty)
    }

    // MARK: uploadable

    func testUploadableRespectsThePauseRegistrationAndNextTry() throws {
        try withRing()
        try store.update { $0.rings["PENDING0003"] = newRingState(registrationPending: true) }
        try seal("a")
        try seal("p", ring: "PENDING0003")
        try seal("b")
        try store.update { $0.outbox[2].nextTryMs = 500 }
        XCTAssertEqual(try store.uploadable(nowMs: 499).map(\.batchId), ["a"])
        XCTAssertEqual(try store.uploadable(nowMs: 500).map(\.batchId), ["a", "b"])
        try store.update { $0.uploadPause = Pause(reason: "bad_token", atMs: 1) }
        XCTAssertEqual(try store.uploadable(nowMs: 500), [])
        try store.clearUploadPause()
        try store.update { $0.rings["PENDING0003"]!.registrationPending = false }
        XCTAssertEqual(try store.uploadable(nowMs: 500).map(\.batchId), ["a", "p", "b"])
    }

    /// m-D8: a `next_try_ms` further ahead than the longest wait set here (6 hours) comes from a phone clock
    /// corrected backwards, and counts as come.
    func testANextTryBeyondTheLongestWaitIsUploadable() throws {
        try withRing()
        try seal("a")
        let now: UInt64 = 1_800_000_000_000, hour: UInt64 = 3_600_000
        try store.update { $0.outbox[0].nextTryMs = now + 30 * 24 * hour }
        XCTAssertEqual(try store.uploadable(nowMs: now).map(\.batchId), ["a"], "30 days ahead")
        try store.update { $0.outbox[0].nextTryMs = now + 6 * hour }
        XCTAssertEqual(try store.uploadable(nowMs: now), [], "the back-off's 6 hours")
        try store.update { $0.outbox[0].nextTryMs = now + 6 * hour + 1 }
        XCTAssertEqual(try store.uploadable(nowMs: now).map(\.batchId), ["a"])
    }

    /// m-D8's bound holds no real wait: every wait an answer sets (the back-off ladder well past its last
    /// step, 507 `disk_low`, a bug answer, the largest Retry-After) is at most 6 hours, and the batch is not
    /// uploadable at once.
    func testEveryWaitAnAnswerSetsIsWithinTheBound() throws {
        try withRing()
        try seal("a")
        let now: UInt64 = 1_800_000_000_000
        let answers: [(String, UploadAction)] = [
            ("back-off", .backoff), ("507", uploadAction(status: 507, code: "disk_low", retryAfter: nil)),
            ("bug", .showBug(code: "302")), ("Retry-After Int.max", uploadAction(status: 503, code: "busy", retryAfter: .max)),
            ("Retry-After 7 h", uploadAction(status: 429, code: "rate", retryAfter: 7 * 3_600)),
        ]
        for (name, action) in answers {
            for attempt in 1 ... 8 {
                let state = try store.recordUploadResult(batchId: "a", action: action, newCount: nil, nowMs: now)
                let ahead = state.outbox[0].nextTryMs - now
                XCTAssertTrue(ahead > 0 && ahead <= 6 * 3_600_000, "\(name) \(attempt): \(ahead) ms")
                XCTAssertEqual(try store.uploadable(nowMs: now), [], "\(name) \(attempt)")
            }
        }
    }

    // MARK: recordUploadResult

    /// ios-core-state-3: a 403 `ring_not_registered` (a server restored from before the registration) pauses
    /// uploads as A3 says, and sets the ring's `registration_pending`, so that the R15 retry registers it
    /// again. Another pause code leaves the flag alone.
    func testRingNotRegisteredSetsRegistrationPending() throws {
        try withRing()
        try seal("a")
        let state = try store.recordUploadResult(batchId: "a", action: uploadAction(status: 403, code: "ring_not_registered", retryAfter: nil),
                                                 newCount: nil, nowMs: 5)
        XCTAssertEqual(state.uploadPause, Pause(reason: "ring_not_registered", atMs: 5))
        XCTAssertEqual(state.rings.values.map(\.registrationPending), [true])
        XCTAssertEqual(state.outbox.map(\.batchId), ["a"], "the file is kept")
        try store.update { s in for k in s.rings.keys { s.rings[k]!.registrationPending = false } }
        try store.clearUploadPause()
        let other = try store.recordUploadResult(batchId: "a", action: .pauseUploads(code: "ring_not_authorised"), newCount: nil, nowMs: 6)
        XCTAssertEqual(other.rings.values.map(\.registrationPending), [false])
    }

    func testDoneRemovesTheEntryThenTheFile() throws {
        try withRing()
        try seal("a")
        try store.update { $0.rejectionsInARow = 2 }
        files.clearOperations()
        let state = try store.recordUploadResult(batchId: "a", action: .done, newCount: 0, nowMs: 9)
        XCTAssertEqual(state.outbox, [])
        XCTAssertEqual(state.rejectionsInARow, 0)
        XCTAssertEqual(files.operations, ["write \(dir)/state.json.tmp", "rename \(dir)/state.json.tmp \(dir)/state.json",
                                          "sync \(dir)", "remove \(dir)/Outbox/a.orb"])
    }

    /// Evidence rule 3 of C3-G1: a 200 whose `new` is above the batch's own-0x42 count.
    func testDoneWithNewRecordsIsEvidence() throws {
        var ring = newRingState()
        ring.unreachableSuspected = true
        ring.lastNewDataMs = 1000
        ring.lastEvidenceMs = 3000
        try withRing(ring)
        try seal("own-only", own: 1, fetchedAt: 2000)
        try seal("fresh", own: 1, fetchedAt: 2000)
        try seal("no-count", own: 0, fetchedAt: 9000)

        var state = try store.recordUploadResult(batchId: "own-only", action: .done, newCount: 1, nowMs: 5)
        XCTAssertTrue(state.rings[serial]!.unreachableSuspected, "new equal to the own count is not evidence")
        XCTAssertEqual(state.rings[serial]!.lastNewDataMs, 1000)

        state = try store.recordUploadResult(batchId: "no-count", action: .done, newCount: nil, nowMs: 5)
        XCTAssertTrue(state.rings[serial]!.unreachableSuspected, "no count is not evidence")

        state = try store.recordUploadResult(batchId: "fresh", action: .done, newCount: 2, nowMs: 5)
        XCTAssertFalse(state.rings[serial]!.unreachableSuspected)
        XCTAssertEqual(state.rings[serial]!.lastNewDataMs, 2000, "the later of the value and fetched_at_ms")
        XCTAssertEqual(state.rings[serial]!.lastEvidenceMs, 3000, "never moved back")

        // An older batch acknowledged later moves neither time back.
        try seal("older", own: 0, fetchedAt: 500)
        state = try store.recordUploadResult(batchId: "older", action: .done, newCount: 4, nowMs: 6)
        XCTAssertEqual(state.rings[serial]!.lastNewDataMs, 2000)
        XCTAssertEqual(state.rings[serial]!.lastEvidenceMs, 3000)
    }

    /// Amendment 14 G-3: 70 pending entries and two batches; after both 200s the six entries that no batch
    /// carried are still pending.
    func testTzEntriesAreDroppedExactlyAsCarried() throws {
        try withRing()
        let pending = (1 ... 70).map { TzEntry(atMs: UInt64($0), tz: "Zone/N\($0)", utcOffsetS: 0) }
        try store.update { $0.tzLog = pending }
        for id in ["t1", "t2"] {
            let header = BatchHeader(
                batchId: id, ring: .init(serial: serial, hardwareId: nil, firmware: nil, bootloader: nil, api: nil),
                session: .init(id: "s", seq: 0, final: false, cursorStartMs: 0, cursorEndMs: 0, capturedAtMs: 0),
                phone: .init(timeMs: 0, tz: "UTC", utcOffsetS: 0, app: "", os: "", model: ""),
                battery: nil, clockSet: nil, anchor: nil, tzLog: try store.read().tzLog)
            try store.update(sealing: [(id, BatchFile.encode(headerJSON: header.json(), records: []))]) { state in
                state.outbox.append(self.entry(id, tz: header.carriedTzAtMs))
            }
        }
        try store.recordUploadResult(batchId: "t1", action: .done, newCount: 0, nowMs: 1)
        try store.recordUploadResult(batchId: "t2", action: .done, newCount: 0, nowMs: 1)
        XCTAssertEqual(try store.read().tzLog, Array(pending.prefix(6)))
        // An entry added after a seal stays pending after that batch's 200.
        try seal("t3", tz: [1, 2])
        try store.recordZone(name: "Zone/Later", utcOffsetS: 0, nowMs: 100)
        try store.recordUploadResult(batchId: "t3", action: .done, newCount: 0, nowMs: 1)
        XCTAssertEqual(try store.read().tzLog.map(\.atMs), [3, 4, 5, 6, 100])
    }

    /// a1 A3-1: the third rejection in a row pauses uploads with its code; a 200 resets the count.
    func testRejectionsMoveTheFileAndTheThirdPauses() throws {
        try withRing()
        for id in ["r1", "r2", "ok", "r3", "r4", "r5", "r6"] { try seal(id) }
        var state = try store.recordUploadResult(batchId: "r1", action: .reject(code: "bad_record"), newCount: nil, nowMs: 1)
        state = try store.recordUploadResult(batchId: "r2", action: .reject(code: "bad_header"), newCount: nil, nowMs: 2)
        XCTAssertEqual(state.rejectionsInARow, 2)
        state = try store.recordUploadResult(batchId: "ok", action: .done, newCount: 1, nowMs: 3)
        XCTAssertEqual(state.rejectionsInARow, 0, "a 200 in between")
        for (i, id) in ["r3", "r4"].enumerated() {
            state = try store.recordUploadResult(batchId: id, action: .reject(code: "bad_record"), newCount: nil, nowMs: 4 + UInt64(i))
        }
        XCTAssertNil(state.uploadPause)
        XCTAssertTrue(notifier.kinds.isEmpty)
        state = try store.recordUploadResult(batchId: "r5", action: .reject(code: "413"), newCount: nil, nowMs: 7)
        XCTAssertEqual(state.uploadPause, Pause(reason: "413", atMs: 7), "the third rejection's code")
        XCTAssertEqual(notifier.kinds, ["upload_pause"])
        state = try store.recordUploadResult(batchId: "r6", action: .reject(code: "bad_record"), newCount: nil, nowMs: 8)
        XCTAssertEqual(state.uploadPause, Pause(reason: "413", atMs: 7), "a fourth does not replace it")
        XCTAssertEqual(notifier.kinds, ["upload_pause"], "and does not notify again")
        XCTAssertEqual(Set(orbPaths()), Set(["r1", "r2", "r3", "r4", "r5", "r6"].map { dir + "/Outbox/rejected/\($0).orb" }))
        XCTAssertEqual(state.outbox, [])
        XCTAssertEqual(files.removed, [dir + "/Outbox/ok.orb"], "only the 200 deletes a file")
        try store.clearUploadPause()
        XCTAssertNil(try store.read().uploadPause)
        XCTAssertEqual(try store.read().rejectionsInARow, 0)
    }

    func testPauseAndStopKeepTheFileAndSetThePause() throws {
        try withRing()
        try seal("a")
        try seal("b")
        var state = try store.recordUploadResult(batchId: "a", action: .pauseUploads(code: "ring_not_authorised"), newCount: nil, nowMs: 5)
        XCTAssertEqual(state.uploadPause, Pause(reason: "ring_not_authorised", atMs: 5))
        XCTAssertEqual(state.outbox.map(\.attempts), [1, 0])
        try store.clearUploadPause()
        state = try store.recordUploadResult(batchId: "b", action: .stopAuth(code: "bad_token"), newCount: nil, nowMs: 6)
        XCTAssertEqual(state.uploadPause, Pause(reason: "bad_token", atMs: 6))
        XCTAssertEqual(notifier.kinds, ["upload_pause", "upload_pause"])
        XCTAssertEqual(orbPaths().count, 2)
        XCTAssertEqual(try store.uploadable(nowMs: 100), [])
    }

    /// The Retry-After clamp (amendment 18 K): 1 to 3,600 seconds, here and only here. Its test values 0, -5,
    /// 30 and 100,000 pass through `uploadAction` unchanged and wait 1, 1, 30 and 3,600 s; Int.max waits
    /// 3,600 s with no overflow.
    func testRetryAfterIsClampedWithoutOverflow() throws {
        try withRing()
        try seal("a")
        var state = try store.recordUploadResult(batchId: "a", action: .retryAfter(seconds: 30), newCount: nil, nowMs: 1000)
        XCTAssertEqual(state.outbox[0].nextTryMs, 31_000)
        for (seconds, waitMs) in [(0, 1000), (30, 30_000), (100_000, 3_600_000), (3_600, 3_600_000), (3_601, 3_600_000), (1, 1000)] {
            state = try store.recordUploadResult(batchId: "a", action: .retryAfter(seconds: seconds), newCount: nil, nowMs: 0)
            XCTAssertEqual(state.outbox[0].nextTryMs, UInt64(waitMs), "\(seconds)")
        }
        state = try store.recordUploadResult(batchId: "a", action: .retryAfter(seconds: Int.max), newCount: nil, nowMs: 1000)
        XCTAssertEqual(state.outbox[0].nextTryMs, 1000 + 3_600_000)
        state = try store.recordUploadResult(batchId: "a", action: .retryAfter(seconds: Int.max), newCount: nil, nowMs: .max - 10)
        XCTAssertEqual(state.outbox[0].nextTryMs, .max, "saturates at the end of time")
        for seconds in [0, -1, Int.min] {
            state = try store.recordUploadResult(batchId: "a", action: .retryAfter(seconds: seconds), newCount: nil, nowMs: 50)
            XCTAssertEqual(state.outbox[0].nextTryMs, 1050, "\(seconds)")
        }
        // Amendment 18 K's test: through `uploadAction` unchanged, then the stored wait.
        for (seconds, waitMs) in [(0, 1000), (-5, 1000), (30, 30_000), (100_000, 3_600_000)] {
            let action = uploadAction(status: 429, code: "rate", retryAfter: seconds)
            XCTAssertEqual(action, .retryAfter(seconds: seconds))
            state = try store.recordUploadResult(batchId: "a", action: action, newCount: nil, nowMs: 0)
            XCTAssertEqual(state.outbox[0].nextTryMs, UInt64(waitMs), "\(seconds)")
        }
        // Through the table of A3: a 429 carrying Int.max, and one carrying 0.
        state = try store.recordUploadResult(batchId: "a", action: uploadAction(status: 429, code: "byte_budget", retryAfter: Int.max),
                                             newCount: nil, nowMs: 7)
        XCTAssertEqual(state.outbox[0].nextTryMs, 7 + 3_600_000)
        state = try store.recordUploadResult(batchId: "a", action: uploadAction(status: 429, code: "rate", retryAfter: 0),
                                             newCount: nil, nowMs: 7)
        XCTAssertEqual(state.outbox[0].nextTryMs, 7 + 1000)
        XCTAssertEqual(orbPaths(), [dir + "/Outbox/a.orb"])
    }

    /// A3: 1, 5, 15, 60 minutes, then every 6 hours; a bug answer is kept and backs off the same way.
    func testBackoffLadderAndShowBug() throws {
        try withRing()
        try seal("a")
        var delays: [UInt64] = []
        for i in 0 ..< 7 {
            let action: UploadAction = i == 2 ? .showBug(code: "not_found") : .backoff
            let state = try store.recordUploadResult(batchId: "a", action: action, newCount: nil, nowMs: 1000)
            delays.append(state.outbox[0].nextTryMs - 1000)
            XCTAssertEqual(state.outbox[0].attempts, i + 1)
        }
        XCTAssertEqual(delays, [1, 5, 15, 60, 360, 360, 360].map { UInt64($0) * 60_000 })
        XCTAssertEqual(orbPaths(), [dir + "/Outbox/a.orb"])
        XCTAssertNil(try store.read().uploadPause)
    }

    func testAnUnknownBatchChangesNothing() throws {
        try withRing()
        try seal("a")
        files.clearOperations()
        for action in [UploadAction.done, .reject(code: "x"), .backoff, .stopAuth(code: "x")] {
            try store.recordUploadResult(batchId: "nope", action: action, newCount: 5, nowMs: 1)
        }
        XCTAssertTrue(files.operations.isEmpty)
    }

    // MARK: retry rejected

    func testRetryRejectedBringsFilesBackAndClearsThePause() throws {
        try withRing()
        for id in ["r1", "r2", "r3"] {
            try seal(id)
            try store.recordUploadResult(batchId: id, action: .reject(code: "bad_record"), newCount: nil, nowMs: 1)
        }
        files.seed(dir + "/Outbox/rejected/junk-9.orb", [1, 2, 3])
        XCTAssertNotNil(try store.read().uploadPause)
        try store.retryRejected()
        let state = try store.read()
        XCTAssertEqual(state.outbox.map(\.batchId), ["r1", "r2", "r3"])
        XCTAssertEqual(state.outbox.map(\.serial), [serial, serial, serial], "the serial from each header")
        XCTAssertNil(state.uploadPause)
        XCTAssertEqual(state.rejectionsInARow, 0)
        XCTAssertEqual(Set(orbPaths()), Set(["r1", "r2", "r3"].map { dir + "/Outbox/\($0).orb" } + [dir + "/Outbox/rejected/junk-9.orb"]))
        XCTAssertTrue(files.removed.isEmpty)
    }

    // MARK: pauses and the latch

    func testOutboxPauseSetsAtTheLimitAndClearsItselfBelow() throws {
        try withRing()
        files.seed(dir + "/Outbox/big-1.orb", size: 200_000_000)
        files.seed(dir + "/Outbox/rejected/big-2.orb", size: 68_435_455)
        try store.recoverAtLaunch(nowMs: 1)   // adopts nothing readable: big-1 moves to rejected
        XCTAssertNil(try store.refreshOutboxPause(nowMs: 2).drainPause, "one byte under the limit")
        files.seed(dir + "/Outbox/x-1.orb.tmp", [0])
        XCTAssertEqual(try store.refreshOutboxPause(nowMs: 3).drainPause, Pause(reason: "outbox_full", atMs: 3), "at the limit")
        XCTAssertEqual(notifier.kinds, ["drain_pause"])
        XCTAssertEqual(try store.refreshOutboxPause(nowMs: 4).drainPause, Pause(reason: "outbox_full", atMs: 3), "kept")
        XCTAssertEqual(notifier.kinds, ["drain_pause"], "no second notification")
        try files.remove(dir + "/Outbox/x-1.orb.tmp")
        XCTAssertNil(try store.refreshOutboxPause(nowMs: 5).drainPause, "cleared by itself")
    }

    func testAnUploadThatShrinksTheOutboxClearsTheOutboxPause() throws {
        try withRing()
        try seal("a")
        files.seed(dir + "/Outbox/rejected/big-2.orb", size: 268_435_456 - files.contents(dir + "/Outbox/a.orb")!.count)
        XCTAssertNotNil(try store.refreshOutboxPause(nowMs: 1).drainPause)
        let state = try store.recordUploadResult(batchId: "a", action: .done, newCount: 1, nowMs: 2)
        XCTAssertNil(state.drainPause)
    }

    func testADamagedPauseIsLeftToTheOwner() throws {
        try withRing()
        try store.update { $0.drainPause = Pause(reason: "damaged", atMs: 1); $0.rings[self.serial]!.damagedStreak = 2 }
        XCTAssertEqual(notifier.kinds, ["drain_pause"], "a pause set through update notifies (amendment 14 G-4)")
        XCTAssertEqual(notifier.texts, ["Ring sync is paused: the ring sent data this app cannot read."])
        XCTAssertEqual(try store.refreshOutboxPause(nowMs: 2).drainPause?.reason, "damaged", "not cleared by size")
        files.seed(dir + "/Outbox/rejected/big-2.orb", size: 268_435_456)
        XCTAssertEqual(try store.refreshOutboxPause(nowMs: 3).drainPause?.reason, "damaged", "not replaced either")
        try store.clearDrainPause()
        let state = try store.read()
        XCTAssertNil(state.drainPause)
        XCTAssertEqual(state.rings[serial]!.damagedStreak, 0)
    }

    func testClearLatchZeroesTheAuthenticationStreak() throws {
        var ring = newRingState()
        ring.authFailStreak = 6
        try withRing(ring)
        try store.update { $0.syncLatch = Pause(reason: "authentication refused", atMs: 1) }
        XCTAssertTrue(notifier.kinds.isEmpty, "the latch is notified by the engine, not the store")
        try store.clearLatch()
        XCTAssertNil(try store.read().syncLatch)
        XCTAssertEqual(try store.read().rings[serial]!.authFailStreak, 0)
    }

    /// The owner clears the latch a page showed (WP6c review item 15): a stale one, another latch since or
    /// none, is refused inside the same update and nothing is written.
    func testClearLatchShownClearsOnlyThatLatch() throws {
        var ring = newRingState()
        ring.authFailStreak = 6
        try withRing(ring)
        let shown = Pause(reason: "authentication refused", atMs: 1)
        let newer = Pause(reason: "authentication refused", atMs: 2)
        try store.update { $0.syncLatch = newer }
        let path = dir + "/state.json"
        let before = files.contents(path)
        XCTAssertNotNil(before)
        XCTAssertThrowsError(try store.clearLatch(shown: shown)) { XCTAssertEqual($0 as? GuardError, .notAllowed) }
        XCTAssertEqual(files.contents(path), before, "state.json byte-identical")
        try store.clearLatch(shown: newer)
        XCTAssertNil(try store.read().syncLatch)
        XCTAssertEqual(try store.read().rings[serial]!.authFailStreak, 0)
        let cleared = files.contents(path)
        XCTAssertThrowsError(try store.clearLatch(shown: newer), "no latch is not the one shown")
        XCTAssertEqual(files.contents(path), cleared)
    }

    // MARK: zones

    func testRecordZoneAddsAnEntryOnlyOnAChange() throws {
        try store.recordZone(name: "Europe/Lisbon", utcOffsetS: 0, nowMs: 10)
        try store.recordZone(name: "Europe/Lisbon", utcOffsetS: 3600, nowMs: 20)
        try store.recordZone(name: "America/St_Johns", utcOffsetS: -12600, nowMs: 30)
        let state = try store.read()
        XCTAssertEqual(state.tzLog, [TzEntry(atMs: 10, tz: "Europe/Lisbon", utcOffsetS: 0),
                                     TzEntry(atMs: 30, tz: "America/St_Johns", utcOffsetS: -12600)])
        XCTAssertEqual(state.lastTz, "America/St_Johns")
    }
}
