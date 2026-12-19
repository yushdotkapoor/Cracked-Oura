// The drain engine's test world, part 2: the engine wired to a SimRing, a StateStore on a MemoryFileStore,
// and a server that takes the outbox's batches and answers from the A3 table.

import Foundation
import XCTest
@testable import RingCore

final class MemoryKeyStore: KeyStore, @unchecked Sendable {
    struct Locked: Error {}
    private let lock = NSLock()
    private var keys: [String: [UInt8]] = [:]
    var locked = false

    func key(serial: String) throws -> [UInt8]? {
        try lock.withLock {
            if locked { throw Locked() }
            return keys[serial]
        }
    }

    func store(key: [UInt8], serial: String) throws { lock.withLock { keys[serial] = key } }
    func randomKey() throws -> [UInt8] { [UInt8](repeating: 0x5a, count: 16) }
    func remove(serial: String) { lock.withLock { keys[serial] = nil } }
}

final class RecordingSink: BatchSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _ids: [String] = []
    var ids: [String] { lock.withLock { _ids } }
    /// Called after each id is recorded, as the uploader would start an upload.
    var onSealed: ((String) -> Void)?
    func sealed(batchId: String) {
        lock.withLock { _ids.append(batchId) }
        onSealed?(batchId)
    }
}

final class CountingIDs: IDSource, @unchecked Sendable {
    private let lock = NSLock()
    private var n: UInt64 = 0
    /// PKG-7 z7g: called before each id is made, with its number. FINAL's is the last of a session, right before its commit.
    var onUUID: ((UInt64) -> Void)?
    var count: UInt64 { lock.withLock { n } }
    func uuid() -> String {
        onUUID?(count + 1)
        return lock.withLock {
            n += 1
            let hex = String(n, radix: 16)
            return "00000000-0000-4000-8000-" + String(repeating: "0", count: 12 - hex.count) + hex
        }
    }
}

final class SimZone: TimeZoneProvider, @unchecked Sendable {
    var zone: (name: String, utcOffsetSeconds: Int) = ("Europe/Lisbon", 0)
    func current() -> (name: String, utcOffsetSeconds: Int) { zone }
}

/// One decoded batch file.
struct DecodedBatch {
    let header: [String: Any]
    let records: [RingRecord]

    var session: [String: Any] { header["session"] as! [String: Any] }
    var isFinal: Bool { session["final"] as! Bool }
    var anchor: [String: Any]? { header["anchor"] as? [String: Any] }
    var uids: [UInt32] { records.map { SimRing.uid(ofBody: $0.body) } }

    /// The ORB1 container of BatchFile.encode.
    init(_ body: [UInt8]) {
        func u32(_ i: Int) -> Int { Int(body[i]) | Int(body[i + 1]) << 8 | Int(body[i + 2]) << 16 | Int(body[i + 3]) << 24 }
        precondition(Array(body[0 ..< 4]) == Array("ORB1".utf8))
        let headerLength = u32(4)
        header = try! JSONSerialization.jsonObject(with: Data(body[8 ..< 8 + headerLength])) as! [String: Any]
        var i = 8 + headerLength
        let count = u32(i)
        i += 4
        var records: [RingRecord] = []
        for _ in 0 ..< count {
            let ringMs = body[i ..< i + 8].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            let tag = body[i + 8], ctl = body[i + 9], length = Int(body[i + 11])
            records.append(RingRecord(ringMs: ringMs, tag: tag, ctl: ctl, body: Array(body[i + 12 ..< i + 12 + length])))
            i += 12 + length
        }
        self.records = records
    }
}

/// A FileStore that refuses the writes a test names, and otherwise is the MemoryFileStore it wraps.
final class FaultyFiles: FileStore, @unchecked Sendable {
    struct Refused: Error {}
    let base: MemoryFileStore
    private let lock = NSLock()
    private var _refuse: ((String) -> Bool)?
    /// A write or rename to a path for which this is true throws, and changes nothing.
    var refuse: ((String) -> Bool)? {
        get { lock.withLock { _refuse } }
        set { lock.withLock { _refuse = newValue } }
    }

    init(_ base: MemoryFileStore) { self.base = base }

    func read(_ path: String) throws -> [UInt8]? { try base.read(path) }
    func writeDurably(_ path: String, _ data: [UInt8]) throws {
        if refuse?(path) == true { throw Refused() }
        try base.writeDurably(path, data)
    }
    func rename(_ from: String, _ to: String) throws {
        if refuse?(to) == true { throw Refused() }
        try base.rename(from, to)
    }
    func remove(_ path: String) throws { try base.remove(path) }
    func list(_ directory: String) throws -> [String] { try base.list(directory) }
    func syncDirectory(_ directory: String) throws { try base.syncDirectory(directory) }
    func size(_ path: String) throws -> Int { try base.size(path) }
}

/// PKG-7 (z6; after the checker's harness): the phone's clock as the engine sees it. Its wall clock is the sim's plus
/// `offsetMs` (a wrong or stepped phone clock); its monotonic clock counts the sim's time within one phone boot
/// (`rebootPhone()` starts another) and one app process (`relaunchApp()` starts another: a reading holds for one process,
/// the ruling of 2026-12-17), and is absent when `hasMonotonic` is false. The ring's counter keeps the sim clock.
final class PhoneClock: RingClock, @unchecked Sendable {
    private let lock = NSLock()
    private var _base: RingClock
    private var _offset: Int64 = 0
    /// Every world's first process is the same one, so that two worlds' states compare equal.
    private static let firstProcess = UUID()
    private var _process = PhoneClock.firstProcess
    private var _hasMonotonic = true
    /// A relaunched app's sim has its own clock object.
    var base: RingClock { get { lock.withLock { _base } } set { lock.withLock { _base = newValue } } }
    var offsetMs: Int64 { get { lock.withLock { _offset } } set { lock.withLock { _offset = newValue } } }
    var hasMonotonic: Bool { get { lock.withLock { _hasMonotonic } } set { lock.withLock { _hasMonotonic = newValue } } }
    init(_ base: RingClock) { _base = base }
    func nowMs() -> UInt64 { UInt64(Int64(base.nowMs()) + offsetMs) }
    func sleep(ms: UInt64) async { await base.sleep(ms: ms) }
    func monotonic() -> MonoReading? {
        let ms = base.nowMs()
        return lock.withLock { _hasMonotonic ? MonoReading(ms: ms, process: _process) : nil }
    }
    /// The phone restarts: its monotonic clock links nothing before.
    func rebootPhone() { lock.withLock { _process = UUID() } }
    /// The app is launched again: no reading of the process before links (iOS gives an app no boot id).
    func relaunchApp() { lock.withLock { _process = UUID() } }
}

final class DrainWorld {
    static let start: UInt64 = 1_800_000_000_000
    let serial = "RING0001"
    let phone: PhoneClock
    let sim: Sim
    let files = MemoryFileStore()
    let faulty: FaultyFiles
    let notifier = RecordingNotifier()
    let log = RecordingLog()
    let keys = MemoryKeyStore()
    let sink = RecordingSink()
    let ids = CountingIDs()
    let zone = SimZone()
    let gate = SessionGate()
    /// SYNC-PROGRESS: the board the engine publishes to; nil, as in the app before it, publishes nothing.
    let progress: SyncProgressBoard?
    private(set) var store: StateStore
    let ring: SimRing
    private(set) var engine: DrainEngine
    let ringKey: [UInt8] = Array(1 ... 16)

    // The server.
    private(set) var serverUids: [UInt32: Int] = [:]      // record id -> times received in a 200
    private(set) var serverBatches: [String: Int] = [:]   // batch id -> times answered 200
    private(set) var arrivalOrder: [String] = []          // z7e: batch ids in the order the server first stored them
    private(set) var serverAnchors: [[String: Any]] = []
    /// Every batch ever sealed, by id, decoded at the moment it was first seen in the outbox.
    private(set) var sealed: [String: DecodedBatch] = [:]
    private(set) var sealOrder: [String] = []

    init(now: UInt64 = DrainWorld.start, lastEvidenceMs: UInt64? = nil, progress: SyncProgressBoard? = nil) {
        self.progress = progress
        sim = Sim(nowMs: now)
        faulty = FaultyFiles(files)
        store = StateStore(files: faulty, directory: "/app", notifier: notifier)
        ring = SimRing(clock: sim.clock, key: ringKey)
        try! keys.store(key: ringKey, serial: serial)
        phone = PhoneClock(sim.clock)
        engine = Self.engine(ring, phone, store, zone, ids, keys, sink, notifier, log, gate, progress)
        let evidence = lastEvidenceMs ?? now
        try! store.update { $0.rings[self.serial] = newRingState(lastEvidenceMs: evidence) }
    }

    private static func engine(_ ring: SimRing, _ phone: PhoneClock, _ store: StateStore, _ zone: SimZone, _ ids: CountingIDs,
                               _ keys: MemoryKeyStore, _ sink: RecordingSink, _ notifier: RecordingNotifier, _ log: RecordingLog,
                               _ gate: SessionGate, _ progress: SyncProgressBoard?) -> DrainEngine {
        DrainEngine(DrainDependencies(
            transport: ring, cipher: XorCipher(), digest: TestSHA256(), clock: phone, zone: zone, ids: ids,
            state: store, keys: keys, sink: sink, notifier: notifier, log: log,
            appInfo: (app: "1.0 (1)", os: "iOS 17.5", model: "iPhone15,2"), gate: gate, progress: progress))
    }

    /// PKG-7a (the ruling of 2026-12-17): iOS ends the app and launches it again; the phone does not restart. The files
    /// stay; the store's and the engine's memory and the monotonic clock's process are new.
    func relaunchApp() {
        phone.relaunchApp()
        store = StateStore(files: faulty, directory: "/app", notifier: notifier)
        engine = Self.engine(ring, phone, store, zone, ids, keys, sink, notifier, log, gate, progress)
    }

    var now: UInt64 { sim.clock.nowMs() }
    var state: AppState { try! store.read() }
    var ringState: RingState { state.rings[serial]! }

    func setRing(_ change: (inout RingState) -> Void) {
        try! store.update { state in
            var ring = state.rings[self.serial]!
            change(&ring)
            state.rings[self.serial] = ring
        }
    }

    /// Sets the gate as the wizard does; fails the test unless `enterPairing()` returns `.entered`.
    func enterPairing(file: StaticString = #filePath, line: UInt = #line) {
        let gate = self.gate
        let returned: SessionGate.Entry? = sim.run { await gate.enterPairing() }
        XCTAssertEqual(returned, .entered, "enterPairing did not return .entered", file: file, line: line)
    }

    /// WP-D choice (a): no marker means cursor 0, which every path that writes them keeps (rebase,
    /// recoverAtLaunch, R12, ACCEPT, rollback). `session()` checks it at both ends; a test that starts outside it
    /// on purpose sets this. A resume cursor (WP-R) breaks it: see the jump check in Envelope.swift.
    var markerlessCursorAllowed = false
    /// How the last `session()` ended (`runSessionEnded`).
    private(set) var lastEnd: SessionEnd?

    /// Runs one session to its end. Fails the test on a deadlock. `linkStaysUp`: a link the session found up
    /// is not its own (the wizard's) and stays up.
    @discardableResult
    func session(fromPairing: Bool = false, linkStaysUp: Bool = false,
                 finishSoon: @escaping @Sendable () -> Bool = { false },   // PKG-7 z7: a background expiry mid-session
                 resetRead: DrainEngine.ResetRead? = nil,   // PKG-7 z7f: CR4's page runs this session for its read
                 file: StaticString = #filePath, line: UInt = #line) -> SessionOutcome {
        let engine = self.engine
        let serial = self.serial
        let connectsBefore = ring.connectCalls
        let markerless = { (when: String) in
            guard !self.markerlessCursorAllowed, let r = (try? self.store.read())?.rings[serial] else { return }
            XCTAssertTrue(r.marker != nil || r.cursorMs == 0, "no marker and cursor \(r.cursorMs) \(when) the session",
                          file: file, line: line)
        }
        markerless("before")
        defer { markerless("after") }
        guard let (outcome, end) = sim.run({ await engine.runSessionEnded(serial: serial, fromPairing: fromPairing, resetRead: resetRead,
                                                                    finishSoon: finishSoon) }) else {
            XCTFail("the session never ended", file: file, line: line)
            return .error(reason: "deadlock")
        }
        lastEnd = end
        switch outcome {
        case .ok: XCTAssertFalse([.skipped, .error].contains(end), "\(end)", file: file, line: line)
        case .skipped: XCTAssertEqual(end, .skipped, file: file, line: line)
        case .latched, .error: XCTAssertEqual(end, .error, file: file, line: line)
        }
        noteSealed()
        XCTAssertEqual(ring.connected, linkStaysUp, linkStaysUp ? "the wizard's link was cut" : "the session left the link open",
                       file: file, line: line)
        XCTAssertEqual(ring.refusedWrites.count, 0, "a write the Allowlist refuses reached the transport", file: file, line: line)
        XCTAssertTrue(ring.consumersPerConnection.allSatisfy { $0 <= 1 }, "more than one reader of a stream", file: file, line: line)
        if ring.connectCalls > connectsBefore {
            XCTAssertEqual(ring.events.last, "disconnect", "a session that connected must disconnect", file: file, line: line)
        }
        XCTAssertEqual(sim.clock.sleeping, 0, "a task still sleeps after the session", file: file, line: line)
        return outcome
    }

    /// Decodes every batch file in the outbox not seen before.
    func noteSealed() {
        guard let state = try? store.read() else { return }
        for entry in state.outbox where sealed[entry.batchId] == nil {
            guard let body = files.contents(store.path(of: entry)) else { continue }
            sealed[entry.batchId] = DecodedBatch(body)
            sealOrder.append(entry.batchId)
        }
    }

    /// Batches sealed since `count` batches had been sealed, in seal order.
    func batches(since count: Int = 0) -> [DecodedBatch] {
        sealOrder.dropFirst(count).map { sealed[$0]! }
    }

    /// z7e: the batches the server stored, in the order it first stored them (its `ring_upload_batch.id` order).
    func arrivedBatches() -> [DecodedBatch] {
        arrivalOrder.map { sealed[$0]! }
    }

    /// Records in the sealed batches since `count`, in order.
    func sealedRecords(since count: Int = 0) -> [RingRecord] {
        batches(since: count).flatMap(\.records)
    }

    /// Uploads every uploadable batch, oldest first, with the answer `answer` gives; a 200 counts as
    /// `new` the records the server had not seen.
    func upload(_ answer: (OutboxEntry) -> UploadAction = { _ in .done }) {
        noteSealed()
        let entries = (try? store.uploadable(nowMs: now)) ?? []
        for entry in entries {
            let action = answer(entry)
            var newCount: Int?
            if action == .done {
                let batch = sealed[entry.batchId]!
                XCTAssertNotNil(files.contents(store.path(of: entry)), "an entry without its file")
                newCount = batch.uids.filter { serverUids[$0] == nil }.count
                for uid in batch.uids { serverUids[uid, default: 0] += 1 }
                if serverBatches[entry.batchId] == nil { arrivalOrder.append(entry.batchId) }
                serverBatches[entry.batchId, default: 0] += 1
                if let anchor = batch.anchor { serverAnchors.append(anchor) }
            }
            _ = try? store.recordUploadResult(batchId: entry.batchId, action: action, newCount: newCount, nowMs: now)
        }
    }

    /// Ring records the server has not received.
    var neverUploaded: [SimRing.Stored] {
        ring.store.filter { serverUids[$0.uid] == nil }
    }

    /// Outbox consistency: every entry has its file and every file its entry, ids are unique, no `.tmp`.
    func assertOutboxConsistent(file: StaticString = #filePath, line: UInt = #line) {
        let state = self.state
        let entryFiles = Set(state.outbox.map(\.file))
        XCTAssertEqual(entryFiles.count, state.outbox.count, "duplicate outbox entries", file: file, line: line)
        let onDisk = Set(((try? files.list(store.outboxDirectory)) ?? []).filter { $0.hasSuffix(".orb") })
        XCTAssertEqual(onDisk, entryFiles, "outbox entries and files differ", file: file, line: line)
        let tmp = files.paths.filter { $0.hasSuffix(".tmp") }
        XCTAssertEqual(tmp, [], "temporary files left", file: file, line: line)
    }

    func rebases(in lines: [String]) -> Int {
        lines.filter { $0.contains("drain: rebase:") }.count
    }
}
