// The sync log kept on the phone (SyncLogFile.swift; amendment 31 §2, §4 and §6): what gets in, how it rolls, what a
// send takes out, and that no failure of the file reaches the caller.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

/// The app's real file store, where a test makes an operation fail or runs something during a read.
final class FaultyLogStorage: SyncLogStorage, @unchecked Sendable {
    let base: DarwinFileStore
    var failsToAppend = false, failsToRename = false
    var unreadable: Set<String> = []
    var duringRead: (String) -> Void = { _ in }

    init(_ base: DarwinFileStore) { self.base = base }

    func append(_ path: String, _ data: [UInt8]) throws {
        if failsToAppend { throw FileStoreError.io(operation: "write", code: 28) }
        try base.append(path, data)
    }

    func read(_ path: String) throws -> [UInt8]? {
        duringRead(path)
        if unreadable.contains(path) { throw FileStoreError.io(operation: "open", code: 1) }
        return try base.read(path)
    }

    func rename(_ from: String, _ to: String) throws {
        if failsToRename { throw FileStoreError.io(operation: "rename", code: 5) }
        try base.rename(from, to)
    }

    func size(_ path: String) throws -> Int { try base.size(path) }
}

/// How often it was taken.
private final class CountingLock: NSObject, NSLocking, @unchecked Sendable {
    let holds = Counter()
    private let base = NSLock()
    func lock() {
        base.lock()
        holds.add()
    }
    func unlock() { base.unlock() }
}

final class SyncLogFileTests: XCTestCase {
    private var root = ""
    private var store: DarwinFileStore!
    private var storage: FaultyLogStorage!
    private var file: SyncLogFile!
    private let clock = SteppedClock(1_800_000_000_364)

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "ouraring-synclog-" + UUID().uuidString.lowercased()
        store = try DarwinFileStore(root: root)
        storage = FaultyLogStorage(store)
        file = SyncLogFile(files: storage, clock: clock)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: root) }

    private func kept(_ path: String = SyncLogFile.current) throws -> String { String(decoding: try store.read(path) ?? [], as: UTF8.self) }
    private func sent() -> String { String(decoding: file.outgoing().body, as: UTF8.self) }
    private let time = "2027-01-15T08:00:00.364Z"

    /// Lines of 501 bytes, each with its own number.
    private func longLine(_ n: Int) -> String {
        let head = "\(time) drain \(n) "
        return head + String(repeating: "x", count: 500 - head.utf8.count) + "\n"
    }

    // MARK: Writing

    func testTheFileHoldsOnlyWhatTheScrubberLeaves() throws {
        let system = RecordingSink()
        let log = SystemLog(sink: BothLogSinks(system, file))
        let key = "a38a8772d3acb6db5c2b516dd56987c8"
        log.note("drain", "auth block \(key) sent")
        log.note("ble", "write 2f 11 2d a3")
        log.note("upload", "token \(testTokenText)")
        let text = try kept()
        XCTAssertEqual(text, "\(time) drain auth block <redacted> sent\n\(time) ble write <redacted>\n\(time) upload token <redacted>\n")
        XCTAssertEqual(system.lines.map { "\(time) \($0.category) \($0.message)\n" }.joined(), text, "the system log has the same text")
    }

    /// Nothing but `SystemLog.note` writes to a sink, and nothing but the sink appends to a file or names the log's, so
    /// nothing unscrubbed reaches it.
    func testOnlyTheScrubbedLogWritesToASink() throws {
        XCTAssertEqual(logWrites(in: try logSources()), [
            "OSLog.swift: first.write(category: category, message: message)",    // BothLogSinks passes on what it was given
            "OSLog.swift: second.write(category: category, message: message)",
            "OSLog.swift: sink.write(category: LogScrubber.category(category), message: LogScrubber.scrub(message))",
            "SyncLogFile.swift: files.append(Self.current, line)",
        ])
        for text in [
            #"log.write(category: "ble", message: serial)"#,
            "syncLog.write(\n    category: \"ble\", message: serial)",
            "syncLog.write( // c\n    category: \"ble\", message: serial)",
            #"try files.append("Log/sync.log", line)"#,
            "try files.append(\n    place, line)",
            #"try files.writeDurably("Log/sync.log", line)"#,
            "try files.writeDurably(SyncLogFile.current, line)",
            "try files.writeDurably(SyncLogFile.older, line)",
        ] {
            XCTAssertFalse(logWrites(in: [("Sample.swift", Array(text))]).isEmpty, text)
        }
        let others = "lines.append(Line(a, b)); try files.writeDurably(path, bytes); file.write(data)"
        XCTAssertEqual(logWrites(in: [("Sample.swift", Array(others))]), [])
    }

    func testTheLineForm() throws {
        file.write(category: "drain", message: "final: replay no")
        file.write(category: "background", message: "a\u{2026}b\nc\r\nd\te \u{7f}\u{e9}\u{1f600}~")
        let log = SystemLog(sink: file)
        log.note("upload", String(repeating: "word ", count: 120))
        let lines = try kept().split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(lines[0], "\(time) drain final: replay no")
        XCTAssertEqual(lines[1], "\(time) background a?b?c??d?e ???~")
        XCTAssertEqual(lines[2].utf8.count, "\(time) upload ".utf8.count + 503, "a message at the scrubber's cut")
        XCTAssertTrue(lines[2].hasSuffix("..."))
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(file.outgoing().leftOut, 0)
        XCTAssertEqual(sent(), try kept())
        for (ms, text) in [(0, "1970-01-01T00:00:00.000Z"), (951_782_400_009, "2000-02-29T00:00:00.009Z"), (1_798_761_599_999, "2026-12-31T23:59:59.999Z")] as [(UInt64, String)] {
            XCTAssertEqual(String(decoding: SyncLogFile.line(atMs: ms, category: "ble", message: "x"), as: UTF8.self), text + " ble x\n")
        }
    }

    func testTheFileRollsAtItsLimit() throws {
        let line = "\(time) drain x\n"
        // One byte short of the limit, then exactly at it, then past it.
        try store.append(SyncLogFile.current, [UInt8](repeating: 0x2e, count: SyncLogFile.fileLimit - line.utf8.count))
        file.write(category: "drain", message: "x")
        XCTAssertEqual(try store.size(SyncLogFile.current), 524_288)
        XCTAssertEqual(try store.list("Log"), ["sync.log"])
        file.write(category: "drain", message: "y")
        XCTAssertEqual(try store.size(SyncLogFile.older), 524_288)
        XCTAssertEqual(try kept(), "\(time) drain y\n")

        // Many lines: two files, never over their limit, and the newest lines in order.
        var n = 0
        func fill(_ lines: Int) throws {
            for _ in 0 ..< lines {
                file.write(category: "drain", message: "\(n) " + String(repeating: "x", count: 480))
                n += 1
                let sizes = try store.list("Log").map { try store.size("Log/" + $0) }
                XCTAssertLessThanOrEqual(sizes.max() ?? 0, 524_288)
                XCTAssertLessThanOrEqual(sizes.reduce(0, +), 1_048_576)
            }
        }
        try fill(3_500)
        XCTAssertEqual(try store.list("Log"), ["sync.log", "sync.log.1"], "no third file")
        let numbers = sent().split(separator: "\n").compactMap { Int($0.split(separator: " ")[2]) }
        XCTAssertEqual(numbers, Array((n - numbers.count) ..< n), "older lines first, none missing")
        XCTAssertGreaterThan(numbers.count, 1_000)
    }

    /// Before the first unlock, on a full disk: nothing is thrown or logged, and the system log has the line.
    func testAFailedAppendIsIgnored() throws {
        let system = RecordingSink()
        let log = SystemLog(sink: BothLogSinks(system, file))
        storage.failsToAppend = true
        log.note("ble", "one")
        XCTAssertEqual(system.lines.map(\.message), ["one"])
        XCTAssertEqual(try store.list("Log"), [])
        storage.failsToAppend = false
        log.note("ble", "two")
        XCTAssertEqual(try kept(), "\(time) ble two\n")
    }

    func testAFailedRenameDropsTheLineAndTheLogGoesOnLater() throws {
        try store.append(SyncLogFile.current, Array((0 ..< 1_046).map(longLine).joined().utf8))   // 242 bytes short of the limit
        storage.failsToRename = true
        let before = try kept()
        for _ in 0 ..< 3 { file.write(category: "ble", message: String(repeating: "y", count: 400)) }
        XCTAssertEqual(try kept(), before, "the file does not grow")
        XCTAssertEqual(file.outgoing().leftOut, 0)
        XCTAssertTrue(sent().hasPrefix(longLine(0)), "a send still works")
        storage.failsToRename = false
        file.write(category: "ble", message: "back " + String(repeating: "z", count: 400))
        XCTAssertTrue(try kept().hasPrefix("\(time) ble back z"))
        XCTAssertEqual(try store.list("Log"), ["sync.log", "sync.log.1"])
    }

    func testTwoThreadsNeverMixLines() throws {
        let file = file!
        DispatchQueue.concurrentPerform(iterations: 8) { thread in
            for n in 0 ..< 200 { file.write(category: "ble", message: "thread \(thread) line \(n) " + String(repeating: "\(thread)", count: 60)) }
        }
        let (body, leftOut) = file.outgoing()
        let lines = String(decoding: body, as: UTF8.self).split(separator: "\n")
        XCTAssertEqual([lines.count, leftOut], [1_600, 0])
        for thread in 0 ..< 8 {
            let own = lines.filter { $0.hasSuffix(" " + String(repeating: "\(thread)", count: 60)) }
            XCTAssertEqual(own.map { String($0.split(separator: " ")[5]) }, (0 ..< 200).map(String.init), "thread \(thread), in order")
        }
    }

    // MARK: Sending

    /// The server's check of one line (amendment 31 §4), as the app applies it.
    func testTheFormOfALine() {
        func fits(_ text: String) -> Bool { SyncLogFile.fits(Array(text.utf8)[...]) }
        for good in ["\(time) a x", "\(time) \(String(repeating: "z", count: 16)) ~ !", "\(time) ble  ", "\(time) ble " + String(repeating: "x", count: 512)] {
            XCTAssertTrue(fits(good), good)
        }
        for bad in ["", time, "\(time) ", "\(time) ble", "\(time) ble ", "\(time)  x", "\(time) BLE x", "\(time) \(String(repeating: "z", count: 17)) x",
                    "\(time) ble " + String(repeating: "x", count: 513), "\(time) ble a\tb", "\(time) ble a\rb", "\(time) ble \u{e9}", "\(time) ble \u{7f}",
                    " \(time) ble x", "2027-01-15T08:00:00Z ble x", "2027-01-15 08:00:00.364Z ble x", "2027-01-15T08:00:00.364+ ble x", "x027-01-15T08:00:00.364Z ble x"] {
            XCTAssertFalse(fits(bad), bad)
        }
    }

    func testBadLinesAreLeftOutAndCounted() throws {
        let good = "\(time) ble one\n", last = "\(time) drain two\n"
        try store.append(SyncLogFile.older, Array((good + "\(time) ble cut o").utf8))
        try store.append(SyncLogFile.current, Array("\(time) ble \n\n\(time) ble a".utf8) + [0x00, 0xff, 0x0a] + Array((last + "2027-01-1").utf8))
        let (body, leftOut) = file.outgoing()
        XCTAssertEqual(String(decoding: body, as: UTF8.self), good + last)
        XCTAssertEqual(leftOut, 5, "two cut off, an empty message, an empty line and a damaged one")
    }

    func testWithoutAGoodLineThereIsNothingToSend() throws {
        XCTAssertEqual(file.outgoing().body, [])
        try store.append(SyncLogFile.current, Array("damaged\n\(time) ble ".utf8))
        XCTAssertEqual(file.outgoing().body, [])
        XCTAssertEqual(file.outgoing().leftOut, 2)
    }

    func testAnUnreadableFileIsSkipped() throws {
        try store.append(SyncLogFile.older, Array("\(time) ble old\n".utf8))
        try store.append(SyncLogFile.current, Array("\(time) ble new\n".utf8))
        storage.unreadable = [SyncLogFile.older]
        XCTAssertEqual(sent(), "\(time) ble new\n")
        storage.unreadable = [SyncLogFile.current]
        XCTAssertEqual(sent(), "\(time) ble old\n")
        storage.unreadable = []
        XCTAssertEqual(sent(), "\(time) ble old\n\(time) ble new\n")
    }

    /// Files over the limit (none this version writes): the newest whole lines that fit.
    func testOversizedFilesSendTheirNewestLines() throws {
        try store.append(SyncLogFile.older, Array((0 ..< 1_500).map(longLine).joined().utf8))
        try store.append(SyncLogFile.current, Array((1_500 ..< 3_000).map(longLine).joined().utf8))
        let (body, leftOut) = file.outgoing()
        let fitting = 1_048_576 / longLine(0).utf8.count
        XCTAssertLessThanOrEqual(body.count, 1_048_576)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), ((3_000 - fitting) ..< 3_000).map(longLine).joined())
        XCTAssertEqual(leftOut, 3_000 - fitting)
    }

    /// The server's 1 MiB to the byte: 2,048 lines of 512 bytes go whole, and one byte more drops the oldest line.
    func testTheBodyLimitIsExact() throws {
        func lines(_ count: Int, _ size: Int = 512) -> String {
            let start = "\(time) ble "
            return String(repeating: start + String(repeating: "x", count: size - start.utf8.count - 1) + "\n", count: count)
        }
        try store.append(SyncLogFile.older, Array(lines(1_024).utf8))
        try store.append(SyncLogFile.current, Array(lines(1_024).utf8))
        let whole = file.outgoing()
        XCTAssertEqual([whole.body.count, whole.leftOut], [1_048_576, 0])
        try store.writeDurably(SyncLogFile.current, Array((lines(1_023) + lines(1, 513)).utf8))
        let over = file.outgoing()
        XCTAssertEqual([over.body.count, over.leftOut], [1_048_576 - 511, 1])
    }

    /// Both files are read under one hold of the lock: a line that would roll the file waits, and no line is missed.
    func testALineThatRollsTheFileWaitsForASend() throws {
        try store.append(SyncLogFile.older, Array((0 ..< 1_000).map(longLine).joined().utf8))
        try store.append(SyncLogFile.current, Array((1_000 ..< 2_048).map(longLine).joined().utf8))
        let before = try kept(SyncLogFile.older) + kept()
        let file = file!, written = Flag(), done = DispatchSemaphore(value: 0)
        var early = false
        storage.duringRead = { path in
            if path == SyncLogFile.older {
                Thread.detachNewThread {
                    file.write(category: "ble", message: String(repeating: "y", count: 400))
                    written.set()
                    done.signal()
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
            early = early || written.isSet
        }
        XCTAssertEqual(sent(), before)
        XCTAssertFalse(early, "the line waited")
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(try kept().hasPrefix("\(time) ble yyy"), "and then rolled the file")
        // Between two holds the file could roll; that race is too rare to play.
        let lock = CountingLock()
        _ = SyncLogFile(files: store, clock: clock, lock: lock).outgoing()
        XCTAssertEqual(lock.holds.value, 1)
    }

    // MARK: The file store

    func testAppendMakesAPrivateFileAndForcesNothing() throws {
        let syncs = SyncLog()
        let store = try DarwinFileStore(root: root + "/Ring", onSync: { syncs.add($0) })
        try store.append("Log/a", [1, 2])
        try store.append("Log/a", [3])
        XCTAssertEqual(try store.read("Log/a"), [1, 2, 3])
        XCTAssertEqual(syncs.events, [])
        func mode(_ path: String) throws -> Int? { (try FileManager.default.attributesOfItem(atPath: store.root + path)[.posixPermissions] as? NSNumber)?.intValue }
        XCTAssertEqual(try mode("/Log/a"), 0o600)
        XCTAssertEqual(try mode("/Log"), 0o700)
        for path in ["../a", "", "/etc/a"] { XCTAssertThrowsError(try store.append(path, [1])) }
        try FileManager.default.createSymbolicLink(atPath: store.root + "/link", withDestinationPath: store.root + "/Log/a")
        XCTAssertThrowsError(try store.append("link", [4]))
        XCTAssertEqual(try store.read("Log/a"), [1, 2, 3])
    }
}
