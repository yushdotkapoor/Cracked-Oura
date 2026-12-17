// The sync log kept on the phone for the owner's "Send sync log" (amendment 31 §2, §6): the lines the system log
// gets, in `Log/sync.log` and the older `Log/sync.log.1` of the app's storage, 1 MiB together at most.
//
// A line gets in only as the output of the scrubber: SystemLog, in OSLog.swift, writes the same text to this sink and
// to the system log, and nothing else may write to it.
//
// Writing must never disturb a sync: no fsync, and a failure is ignored (the system log still has the line). While
// the sink's lock is held it only appends, rotates, or reads both files for a send, and calls nothing that logs.

import Foundation
import RingCore

/// The file operations the sync log needs: DarwinFileStore's, or a test's that fail.
protocol SyncLogStorage: Sendable {
    func append(_ path: String, _ data: [UInt8]) throws
    func read(_ path: String) throws -> [UInt8]?
    func rename(_ from: String, _ to: String) throws
    func size(_ path: String) throws -> Int
}

extension DarwinFileStore: SyncLogStorage {}

public final class SyncLogFile: LogSink, @unchecked Sendable {
    static let current = "Log/sync.log"
    static let older = "Log/sync.log.1"
    /// A line that would take the current file past this starts a new one.
    static let fileLimit = 524_288
    /// The most the server takes (amendment 31 §4).
    static let bodyLimit = 1_048_576

    private let files: SyncLogStorage
    private let clock: RingClock
    private let lock: NSLocking

    /// `lock`: a test's, which counts.
    init(files: SyncLogStorage, clock: RingClock, lock: NSLocking = NSLock()) {
        self.files = files
        self.clock = clock
        self.lock = lock
    }

    // MARK: Writing

    public func write(category: String, message: String) {
        let line = Self.line(atMs: clock.nowMs(), category: category, message: message)
        lock.withLock {
            do {
                // A line that cannot be rotated in is dropped, so that the file never grows past its limit.
                if try size() + line.count > Self.fileLimit { try files.rename(Self.current, Self.older) }
                try files.append(Self.current, line)
            } catch {}
        }
    }

    /// The current file's size; 0 when there is none yet.
    private func size() throws -> Int {
        do { return try files.size(Self.current) } catch FileStoreError.io(_, ENOENT) { return 0 }
    }

    /// `2026-12-16T18:25:48.364Z drain final: ...` and a line feed. Anything outside printable ASCII becomes `?`.
    static func line(atMs ms: UInt64, category: String, message: String) -> [UInt8] {
        var seconds = time_t(ms / 1000), t = tm()
        gmtime_r(&seconds, &t)
        let time = String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ", Int(t.tm_year) + 1900, Int(t.tm_mon) + 1, Int(t.tm_mday),
                          Int(t.tm_hour), Int(t.tm_min), Int(t.tm_sec), Int(ms % 1000))
        let text = message.unicodeScalars.map { (0x20 ... 0x7e).contains($0.value) ? UInt8($0.value) : UInt8(ascii: "?") }
        return Array("\(time) \(category) ".utf8) + text + [0x0a]
    }

    // MARK: Sending

    /// The request's body, older lines first, and how many lines it leaves out: those that do not fit the server's
    /// form (one cut off by a crash), and the oldest when the rest is too large. A file that cannot be read is left
    /// out. Both are read under one hold of the lock, so that the file cannot roll between the two reads.
    func outgoing() -> (body: [UInt8], leftOut: Int) {
        let read = lock.withLock { [Self.older, Self.current].map { (try? files.read($0)) ?? [] } }
        var kept: [ArraySlice<UInt8>] = [], leftOut = 0
        for file in read {
            var rest = file[...]
            while !rest.isEmpty {
                let end = rest.firstIndex(of: 0x0a) ?? rest.endIndex   // without a line feed: cut off
                if end < rest.endIndex, Self.fits(rest[..<end]) { kept.append(rest[...end]) } else { leftOut += 1 }
                rest = rest[min(end + 1, rest.endIndex)...]
            }
        }
        var size = 0
        let newest = kept.reversed().prefix {
            size += $0.count
            return size <= Self.bodyLimit
        }
        return (Array(newest.reversed().joined()), leftOut + kept.count - newest.count)
    }

    /// The server's form of a line without its line feed (amendment 31 §4):
    /// `[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z [a-z]{1,16} [\x20-\x7e]{1,512}`
    static func fits(_ line: ArraySlice<UInt8>) -> Bool {
        let time = Array("0000-00-00T00:00:00.000Z ".utf8)   // 0: any digit
        guard line.count > time.count, zip(line, time).allSatisfy({ $1 == 0x30 ? (0x30 ... 0x39).contains($0) : $0 == $1 }) else { return false }
        let rest = line.dropFirst(time.count)
        let category = rest.prefix { (0x61 ... 0x7a).contains($0) }
        let message = rest.dropFirst(category.count + 1)
        return (1 ... 16).contains(category.count) && rest.dropFirst(category.count).first == 0x20
            && (1 ... 512).contains(message.count) && message.allSatisfy { (0x20 ... 0x7e).contains($0) }
    }
}
