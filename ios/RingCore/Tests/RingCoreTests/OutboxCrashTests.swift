// Crash tests of the outbox (v3 G2 "One state commit", "Nothing is deleted except after a 200"; a1 A3-1
// "Retry rejected"). Each operation is cut at every file-system call, the power is lost with every choice of
// which unsynced directory changes survive, the app relaunches (`recoverAtLaunch`), and the outbox must be
// whole: every entry has its file, every file has an entry or sits in rejected/, no temporary file is left,
// the state is the one before or the one after, no ring is rebased, and no batch file was deleted without a
// 200.

import RingCore
import XCTest

final class OutboxCrashTests: XCTestCase {
    let dir = "/app/Ring"
    let serial = "RING0001"
    var directories: [String] { [dir, dir + "/Outbox", dir + "/Outbox/rejected"] }

    private func entry(_ id: String) -> OutboxEntry {
        OutboxEntry(batchId: id, serial: serial, file: id + ".orb", attempts: 0, nextTryMs: 0, fetchedAtMs: 1,
                    ownClockRecords: 0, tzAtMs: [])
    }

    /// A committed state: the ring at cursor 1000 and one batch waiting.
    private func setUpStore() throws -> (MemoryFileStore, StateStore) {
        let files = MemoryFileStore()
        let store = StateStore(files: files, directory: dir, notifier: RecordingNotifier())
        var ring = newRingState()
        ring.cursorMs = 1000
        try store.update(sealing: [("old-1", testBatchBody(batchId: "old-1", serial: serial))]) { state in
            state.rings[self.serial] = ring
            state.outbox.append(self.entry("old-1"))
        }
        // Make everything durable, as after any earlier completed commit.
        for d in directories { try files.syncDirectory(d) }
        files.clearOperations()
        return (files, store)
    }

    /// Runs `operation` cut at every call, with every survival choice, and checks the relaunched outbox.
    /// `allowedStates` lists the acceptable (cursor, set of batch ids with entries) after recovery.
    /// With `tornWrites` a crash inside a write leaves half its bytes, and every batch file in Outbox/ and
    /// rejected/ must then be a whole batch the test wrote.
    private func crashEverywhere(
        tornWrites: Bool = false,
        prepare: (StateStore, MemoryFileStore) throws -> Void = { _, _ in },
        _ operation: (StateStore) throws -> Void,
        allowed: Set<[String]>,
        mustSee: Set<[String]>,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        // The number of mutating calls of an uninterrupted run.
        let (dryFiles, dryStore) = try setUpStore()
        try prepare(dryStore, dryFiles)
        dryFiles.clearOperations()
        try operation(dryStore)
        let count = dryFiles.operations.count
        XCTAssertGreaterThan(count, 0, file: file, line: line)
        var outcomes = Set<[String]>()
        for cut in 0 ... count {
            for mask in 0 ..< (1 << directories.count) {
                let (files, store) = try setUpStore()
                try prepare(store, files)
                let preparedRemovals = files.removed
                files.crashAtOperation = cut == count ? nil : cut
                files.tornWrites = tornWrites
                do { try operation(store) } catch {}
                files.restart { d in
                    guard let i = self.directories.firstIndex(of: d) else { return true }
                    return mask & (1 << i) != 0
                }
                let relaunched = StateStore(files: files, directory: dir, notifier: RecordingNotifier())
                let label = "cut at \(cut) of \(count), survival mask \(mask)"
                let state: AppState
                do {
                    state = try relaunched.recoverAtLaunch(nowMs: 50)
                } catch {
                    XCTFail("state.json does not read (\(error)): \(label)", file: file, line: line)
                    continue
                }
                if tornWrites {
                    for path in files.paths where path.hasSuffix(".orb")
                        && [dir + "/Outbox", dir + "/Outbox/rejected"].contains(MemoryFileStore.parent(path)) {
                        let id = String(path.split(separator: "/").last!.dropLast(".orb".count))
                        XCTAssertEqual(files.contents(path), testBatchBody(batchId: id, serial: serial),
                                       "\(path) is a whole batch: \(label)", file: file, line: line)
                    }
                }
                let outbox = Set(files.paths.filter { MemoryFileStore.parent($0) == dir + "/Outbox" && $0.hasSuffix(".orb") }
                    .map { String($0.dropFirst(dir.count + "/Outbox/".count)) })
                XCTAssertEqual(Set(state.outbox.map(\.file)), outbox, "entries and files match: \(label)", file: file, line: line)
                XCTAssertEqual(state.outbox.count, outbox.count, "no duplicate entry: \(label)", file: file, line: line)
                XCTAssertFalse(files.paths.contains { $0.hasSuffix(".tmp") }, "no temporary file: \(label)", file: file, line: line)
                XCTAssertNotEqual(state.rings[serial]?.cursorMs, 0, "no rebase: \(label)", file: file, line: line)
                let deleted = files.removed.dropFirst(preparedRemovals.count).filter { $0.hasSuffix(".orb") }
                XCTAssertTrue(deleted.allSatisfy { $0 == dir + "/Outbox/up-1.orb" }, "only a 200 deletes: \(label) \(deleted)",
                              file: file, line: line)
                let summary = ["cursor \(state.rings[serial]!.cursorMs)"] + state.outbox.map(\.batchId).sorted()
                outcomes.insert(summary)
                XCTAssertTrue(allowed.contains(summary), "unexpected outcome \(summary): \(label)", file: file, line: line)
            }
        }
        for outcome in mustSee {
            XCTAssertTrue(outcomes.contains(outcome), "never reached \(outcome)", file: file, line: line)
        }
    }

    /// The seal of three parts of one fetch: before the commit point the old state stands and any part
    /// already renamed is adopted as an orphan (its records are still on the ring behind the old cursor and
    /// the server deduplicates them); after it, the new state with all three parts.
    func testACrashAtEveryStepOfTheSealCommit() throws {
        let ids = ["b1", "b2", "b3"]
        var allowed = Set<[String]>()
        // Old state, with any subset of the parts adopted; or the new state.
        for mask in 0 ..< 8 {
            allowed.insert(["cursor 1000"] + (["old-1"] + ids.enumerated().filter { mask & (1 << $0.offset) != 0 }.map(\.element)).sorted())
        }
        allowed.insert(["cursor 2000", "b1", "b2", "b3", "old-1"])
        try crashEverywhere({ store in
            try store.update(sealing: ids.map { ($0, testBatchBody(batchId: $0, serial: self.serial)) }) { state in
                for id in ids { state.outbox.append(self.entry(id)) }
                state.rings[self.serial]!.cursorMs = 2000
            }
        }, allowed: allowed, mustSee: [["cursor 1000", "old-1"], ["cursor 1000", "b1", "b2", "old-1"],
                                        ["cursor 2000", "b1", "b2", "b3", "old-1"]])
    }

    /// Torn writes (ruling m9): a crash inside a write leaves the first half of its bytes at the path. A batch
    /// file and state.json are written under a temporary name and renamed, so a torn write is only ever a
    /// temporary file, which the launch removes: every batch file is whole and state.json reads, with the same
    /// outcomes as above. It fails if a batch or the state were written in place (the review's O3 and O4).
    func testATornWriteLeavesNoPartialBatchOrState() throws {
        let ids = ["b1", "b2", "b3"]
        var allowed = Set<[String]>()
        for mask in 0 ..< 8 {
            allowed.insert(["cursor 1000"] + (["old-1"] + ids.enumerated().filter { mask & (1 << $0.offset) != 0 }.map(\.element)).sorted())
        }
        allowed.insert(["cursor 2000", "b1", "b2", "b3", "old-1"])
        try crashEverywhere(tornWrites: true, { store in
            try store.update(sealing: ids.map { ($0, testBatchBody(batchId: $0, serial: self.serial)) }) { state in
                for id in ids { state.outbox.append(self.entry(id)) }
                state.rings[self.serial]!.cursorMs = 2000
            }
        }, allowed: allowed, mustSee: [["cursor 1000", "old-1"], ["cursor 2000", "b1", "b2", "b3", "old-1"]])
        try crashEverywhere(tornWrites: true, prepare: { store, _ in
            try store.update(sealing: [("rj-1", testBatchBody(batchId: "rj-1", serial: self.serial))]) { $0.outbox.append(self.entry("rj-1")) }
        }, { store in
            try store.recordUploadResult(batchId: "rj-1", action: .reject(code: "bad_record"), newCount: nil, nowMs: 9)
        }, allowed: [["cursor 1000", "old-1", "rj-1"], ["cursor 1000", "old-1"]],
           mustSee: [["cursor 1000", "old-1", "rj-1"], ["cursor 1000", "old-1"]])
    }

    /// A 200: the entry goes first, then the file. A file left behind is adopted and uploaded again.
    func testACrashAtEveryStepOfAnUploadedBatch() throws {
        try crashEverywhere(prepare: { store, _ in
            try store.update(sealing: [("up-1", testBatchBody(batchId: "up-1", serial: self.serial))]) { $0.outbox.append(self.entry("up-1")) }
        }, { store in
            try store.recordUploadResult(batchId: "up-1", action: .done, newCount: 3, nowMs: 9)
        }, allowed: [["cursor 1000", "old-1", "up-1"], ["cursor 1000", "old-1"]],
           mustSee: [["cursor 1000", "old-1", "up-1"], ["cursor 1000", "old-1"]])
    }

    /// A rejection: the file moves to rejected/ first, then the entry goes. Whatever survives, the file is in
    /// one of the two places and has an entry exactly when it is in Outbox/.
    func testACrashAtEveryStepOfARejection() throws {
        try crashEverywhere(prepare: { store, _ in
            try store.update(sealing: [("rj-1", testBatchBody(batchId: "rj-1", serial: self.serial))]) { $0.outbox.append(self.entry("rj-1")) }
        }, { store in
            try store.recordUploadResult(batchId: "rj-1", action: .reject(code: "bad_record"), newCount: nil, nowMs: 9)
        }, allowed: [["cursor 1000", "old-1", "rj-1"], ["cursor 1000", "old-1"]],
           mustSee: [["cursor 1000", "old-1", "rj-1"], ["cursor 1000", "old-1"]])
    }

    /// "Retry rejected" interrupted between the renames and the commit: the files moved back are adopted at
    /// the next launch (a1 A3-1).
    func testACrashAtEveryStepOfRetryRejected() throws {
        var allowed = Set<[String]>()
        for mask in 0 ..< 4 {
            allowed.insert(["cursor 1000"] + (["old-1"] + ["rj-1", "rj-2"].enumerated().filter { mask & (1 << $0.offset) != 0 }.map(\.element)).sorted())
        }
        try crashEverywhere(prepare: { store, files in
            for id in ["rj-1", "rj-2"] {
                try store.update(sealing: [(id, testBatchBody(batchId: id, serial: self.serial))]) { $0.outbox.append(self.entry(id)) }
                try store.recordUploadResult(batchId: id, action: .reject(code: "bad_record"), newCount: nil, nowMs: 9)
            }
            for d in self.directories { try files.syncDirectory(d) }
        }, { store in
            try store.retryRejected()
        }, allowed: allowed, mustSee: [["cursor 1000", "old-1"], ["cursor 1000", "old-1", "rj-1"],
                                        ["cursor 1000", "old-1", "rj-1", "rj-2"]])
    }

    /// The launch rules themselves cut at every step (an orphan, an unreadable orphan, a torn temporary file):
    /// the next launch finishes the job.
    func testACrashDuringRecoveryIsRecoveredByTheNextLaunch() throws {
        try crashEverywhere(prepare: { _, files in
            files.seed(self.dir + "/Outbox/orph-1.orb", testBatchBody(batchId: "orph-1", serial: self.serial))
            files.seed(self.dir + "/Outbox/junk-1.orb", [1, 2, 3])
            files.seed(self.dir + "/Outbox/torn-1.orb.tmp", [4])
            files.seed(self.dir + "/state.json.tmp", [5])
        }, { store in
            try store.recoverAtLaunch(nowMs: 40)
        }, allowed: [["cursor 1000", "old-1", "orph-1"]], mustSee: [["cursor 1000", "old-1", "orph-1"]])
    }

    /// The worst case, a file system that can tear a rename between two directories (the file is lost from
    /// the source and never reaches the destination). For a rejection the outbox must still never point at a
    /// missing file, and a batch whose file vanished must leave its ring rebased, so that its records are read
    /// from the ring again: nothing is lost, at the cost of a full re-read.
    ///
    /// Known limit, not tested here: "Retry rejected" renames files that have no entry (a1 A3-1), so a torn
    /// rename there would lose a rejected file with nothing to rebase. APFS and the journaling Linux file
    /// systems do not tear a rename; the main tests above model that.
    func testTornRenamesNeverLoseRecords() throws {
        let cases: [(prepare: (StateStore, MemoryFileStore) throws -> Void, operation: (StateStore) throws -> Void, ids: [String])] = [
            ({ store, _ in
                try store.update(sealing: [("rj-1", testBatchBody(batchId: "rj-1", serial: self.serial))]) { $0.outbox.append(self.entry("rj-1")) }
            }, { store in
                try store.recordUploadResult(batchId: "rj-1", action: .reject(code: "bad_record"), newCount: nil, nowMs: 9)
            }, ["rj-1"]),
        ]
        var sawRebase = false
        for c in cases {
            let (dryFiles, dryStore) = try setUpStore()
            try c.prepare(dryStore, dryFiles)
            dryFiles.clearOperations()
            try c.operation(dryStore)
            let count = dryFiles.operations.count
            for cut in 0 ... count {
                for mask in 0 ..< (1 << directories.count) {
                    let (files, store) = try setUpStore()
                    try c.prepare(store, files)
                    files.crashAtOperation = cut == count ? nil : cut
                    do { try c.operation(store) } catch {}
                    files.restart(keep: { d in
                        guard let i = self.directories.firstIndex(of: d) else { return true }
                        return mask & (1 << i) != 0
                    }, tornRenames: true)
                    let state = try StateStore(files: files, directory: dir, notifier: RecordingNotifier()).recoverAtLaunch(nowMs: 50)
                    let label = "cut at \(cut) of \(count), mask \(mask)"
                    for e in state.outbox {
                        XCTAssertNotNil(files.contents(dir + "/Outbox/" + e.file), "entry \(e.batchId) has its file: \(label)")
                    }
                    let rebased = state.rings[serial]!.cursorMs == 0
                    sawRebase = sawRebase || rebased
                    for id in c.ids {
                        let somewhere = files.contents(dir + "/Outbox/\(id).orb") != nil
                            || files.contents(dir + "/Outbox/rejected/\(id).orb") != nil
                        XCTAssertTrue(somewhere || rebased, "\(id) lost without a rebase: \(label)")
                    }
                }
            }
        }
        XCTAssertTrue(sawRebase, "the torn case was reached")
    }
}
