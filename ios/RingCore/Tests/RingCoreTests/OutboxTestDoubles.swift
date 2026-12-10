// Test doubles for the state store: an in-memory FileStore that can crash and restart, and notifier and log
// recorders.

import Foundation
import RingCore

/// A file system in memory, with the durability rules the commit protocol relies on:
/// - `writeDurably` makes a file's bytes durable, but a new name only becomes durable when its directory is
///   synced;
/// - `rename` and `remove` change names, which become durable when the directories involved are synced.
/// `restart(keep:)` models a power loss: for each directory, the names it held since its last sync are either
/// kept or lost (both happen on real file systems). A rename between two directories is atomic, as on APFS
/// and the journaling Linux file systems: it survives whole or not at all (whole when either side was synced
/// after it, else as `keep` says for its destination). `restart(keep:tornRenames: true)` drops that guarantee,
/// for a test of the worst case. `crashAtOperation` makes the n-th mutating call (0-based)
/// and every call after it throw, as if the process died there. With `tornWrites` a crash that falls on a
/// `writeDurably` leaves the first half of its bytes at the path (a torn write) instead of nothing.
final class MemoryFileStore: FileStore, @unchecked Sendable {
    struct Crashed: Error {}
    struct NotFound: Error { let path: String }

    private let lock = NSLock()
    private var current: [String: [UInt8]] = [:]
    private var durable: [String: [UInt8]] = [:]
    /// Sizes reported for files seeded with `seed(_:size:)`, so a test can fill the outbox without the memory.
    private var virtualSize: [String: Int] = [:]
    /// Renames between two directories not yet synced on both sides, in order.
    private var pendingMoves: [(from: String, to: String, data: [UInt8], fromSynced: Bool, toSynced: Bool)] = []
    private var _operations: [String] = []
    private var _removed: [String] = []
    private var crashed = false
    private var _crashAtOperation: Int?
    private var _tornWrites = false
    private var mutatingCount = 0

    var operations: [String] { lock.withLock { _operations } }
    /// Every path removed, in order.
    var removed: [String] { lock.withLock { _removed } }
    var crashAtOperation: Int? {
        get { lock.withLock { _crashAtOperation } }
        set { lock.withLock { _crashAtOperation = newValue; mutatingCount = 0 } }
    }
    var tornWrites: Bool {
        get { lock.withLock { _tornWrites } }
        set { lock.withLock { _tornWrites = newValue } }
    }
    private var _failNextMutation = false
    /// The next mutating call throws and changes nothing; the store goes on (a failed save, not a crash).
    var failNextMutation: Bool {
        get { lock.withLock { _failNextMutation } }
        set { lock.withLock { _failNextMutation = newValue } }
    }

    static func parent(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    /// Paths currently present, sorted.
    var paths: [String] { lock.withLock { current.keys.sorted() } }

    func contents(_ path: String) -> [UInt8]? { lock.withLock { current[path] } }

    /// Puts a file in place and makes it durable, for setting up a test.
    func seed(_ path: String, _ data: [UInt8]) {
        lock.withLock {
            current[path] = data
            durable[path] = data
        }
    }

    /// A durable file that reports `size` bytes but holds none.
    func seed(_ path: String, size: Int) {
        lock.withLock {
            current[path] = []
            durable[path] = []
            virtualSize[path] = size
        }
    }

    func clearOperations() { lock.withLock { _operations.removeAll() } }

    /// `torn`: what this call leaves behind when the crash falls on it and `tornWrites` is set.
    private func mutate(_ description: String, torn: (() -> Void)? = nil, _ body: () throws -> Void) throws {
        try lock.withLock {
            guard !crashed else { throw Crashed() }
            if _failNextMutation {
                _failNextMutation = false
                throw Crashed()
            }
            if let at = _crashAtOperation, mutatingCount == at {
                crashed = true
                if _tornWrites { torn?() }
                throw Crashed()
            }
            mutatingCount += 1
            try body()
            _operations.append(description)
        }
    }

    func read(_ path: String) throws -> [UInt8]? {
        try lock.withLock {
            guard !crashed else { throw Crashed() }
            return current[path]
        }
    }

    func writeDurably(_ path: String, _ data: [UInt8]) throws {
        func put(_ bytes: [UInt8]) {
            current[path] = bytes
            if durable[path] != nil { durable[path] = bytes }
        }
        try mutate("write \(path)", torn: { put(Array(data.prefix(data.count / 2))) }) { put(data) }
    }

    func rename(_ from: String, _ to: String) throws {
        try mutate("rename \(from) \(to)") {
            guard let data = current[from] else { throw NotFound(path: from) }
            current[to] = data
            current[from] = nil
            virtualSize[to] = virtualSize.removeValue(forKey: from)
            if Self.parent(from) != Self.parent(to) {
                pendingMoves.append((from, to, data, false, false))
            }
        }
    }

    func remove(_ path: String) throws {
        try mutate("remove \(path)") {
            guard current[path] != nil else { throw NotFound(path: path) }
            current[path] = nil
            virtualSize[path] = nil
            _removed.append(path)
        }
    }

    func list(_ directory: String) throws -> [String] {
        try lock.withLock {
            guard !crashed else { throw Crashed() }
            return current.keys.filter { Self.parent($0) == directory }
                .map { String($0.dropFirst(directory.count + 1)) }.sorted()
        }
    }

    func syncDirectory(_ directory: String) throws {
        try mutate("sync \(directory)") {
            for path in durable.keys where Self.parent(path) == directory { durable[path] = nil }
            for (path, data) in current where Self.parent(path) == directory { durable[path] = data }
            for i in pendingMoves.indices {
                if Self.parent(pendingMoves[i].from) == directory { pendingMoves[i].fromSynced = true }
                if Self.parent(pendingMoves[i].to) == directory { pendingMoves[i].toSynced = true }
            }
            pendingMoves.removeAll { $0.fromSynced && $0.toSynced }
        }
    }

    func size(_ path: String) throws -> Int {
        try lock.withLock {
            guard !crashed else { throw Crashed() }
            guard let data = current[path] else { throw NotFound(path: path) }
            return virtualSize[path] ?? data.count
        }
    }

    /// Power loss and restart. For each directory that holds or held a file, `keep` decides whether its
    /// unsynced names survive (true) or it falls back to its last synced names (false).
    func restart(keep: (String) -> Bool, tornRenames: Bool = false) {
        lock.withLock {
            let dirs = Set(current.keys.map(Self.parent)).union(durable.keys.map(Self.parent))
            var next: [String: [UInt8]] = [:]
            for dir in dirs {
                let source = keep(dir) ? current : durable
                for (path, data) in source where Self.parent(path) == dir { next[path] = data }
            }
            if !tornRenames {
                for move in pendingMoves {
                    let survives = move.toSynced || move.fromSynced || keep(Self.parent(move.to))
                    if survives {
                        next[move.to] = move.data
                        next[move.from] = nil
                    } else {
                        next[move.from] = move.data
                        next[move.to] = nil
                    }
                }
            }
            pendingMoves.removeAll()
            current = next
            durable = next
            crashed = false
            _crashAtOperation = nil
            mutatingCount = 0
        }
    }
}

final class RecordingNotifier: Notifier, @unchecked Sendable {
    private let lock = NSLock()
    private var _notes: [(kind: String, text: String)] = []
    var kinds: [String] { lock.withLock { _notes.map(\.kind) } }
    var texts: [String] { lock.withLock { _notes.map(\.text) } }
    /// Called after each notification, on the notifying task (WP5c's cancel-race tests cancel right after a latch).
    var onNotify: ((String) -> Void)?
    func notify(kind: String, text: String) {
        lock.withLock { _notes.append((kind, text)) }
        onNotify?(kind)
    }
}

final class RecordingLog: Log, @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    var lines: [String] { lock.withLock { _lines } }
    /// Called after each note, on the noting task (WP5c's cancel-race tests cancel there: right after a reply
    /// the wizard noted, before it acted on it).
    var onNote: ((String) -> Void)?
    func note(_ category: String, _ message: String) {
        lock.withLock { _lines.append("\(category): \(message)") }
        onNote?(message)
    }
    func count(containing text: String) -> Int { lines.filter { $0.contains(text) }.count }
    func clear() { lock.withLock { _lines.removeAll() } }
}

/// A batch body as the drain seals it, for a given serial and records.
func testBatchBody(batchId: String, serial: String, records: [RingRecord] = [], tzLog: [TzEntry] = [], final: Bool = false) -> [UInt8] {
    let header = BatchHeader(
        batchId: batchId,
        ring: .init(serial: serial, hardwareId: nil, firmware: nil, bootloader: nil, api: nil),
        session: .init(id: "00000000-0000-4000-8000-0000000000a1", seq: 0, final: final, cursorStartMs: 0,
                       cursorEndMs: records.last?.ringMs ?? 0, capturedAtMs: 1),
        phone: .init(timeMs: 1, tz: "Europe/Lisbon", utcOffsetS: 0, app: "t", os: "t", model: "t"),
        battery: nil, clockSet: nil, anchor: nil, tzLog: tzLog)
    return BatchFile.encode(headerJSON: header.json(), records: records)
}
