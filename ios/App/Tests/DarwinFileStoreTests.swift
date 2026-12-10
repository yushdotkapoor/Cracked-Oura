// DarwinFileStore on a real directory under the system's temporary folder, including the state commit of
// design v3 G2 ("One state commit") stopped at every step.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class SyncLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [DarwinFileStore.SyncEvent] = []
    var events: [DarwinFileStore.SyncEvent] { lock.withLock { _events } }
    func add(_ event: DarwinFileStore.SyncEvent) { lock.withLock { _events.append(event) } }
}

final class DarwinFileStoreTests: XCTestCase {
    private var root = ""
    private var syncs = SyncLog()
    private var store: DarwinFileStore!

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "ouraring-filestore-" + UUID().uuidString.lowercased() + "/Ring"
        syncs = SyncLog()
        let log = syncs
        store = try DarwinFileStore(root: root, onSync: { log.add($0) })
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: (root as NSString).deletingLastPathComponent)
    }

    private func mode(_ path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testRootIsCreatedPrivate() throws {
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: root, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertEqual(try mode(root), 0o700)
        XCTAssertEqual(store.root, root)
        XCTAssertThrowsError(try DarwinFileStore(root: "relative/Ring"))
        XCTAssertThrowsError(try DarwinFileStore(root: root + "/../escape"))
    }

    func testWriteReadRoundTrip() throws {
        XCTAssertNil(try store.read("state.json"))
        try store.writeDurably("state.json", Array("{\"v\": 1}".utf8))
        XCTAssertEqual(try store.read("state.json"), Array("{\"v\": 1}".utf8))
        XCTAssertEqual(try store.size("state.json"), 8)
        XCTAssertEqual(try mode(root + "/state.json"), 0o600)
        // The bytes are really in that file of the real file system.
        XCTAssertEqual(FileManager.default.contents(atPath: root + "/state.json"), Data("{\"v\": 1}".utf8))
        // Replacing with something shorter leaves nothing of the old content.
        try store.writeDurably("state.json", [0x7b, 0x7d])
        XCTAssertEqual(try store.read("state.json"), [0x7b, 0x7d])
        XCTAssertEqual(try store.size("state.json"), 2)
        try store.writeDurably("empty", [])
        XCTAssertEqual(try store.read("empty"), [])
        XCTAssertEqual(try store.size("empty"), 0)
    }

    func testALargeBinaryBodySurvivesExactly() throws {
        // Larger than the read buffer and holding every byte value: a batch file is binary.
        let body = (0 ..< 300_001).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ ($0 >> 8)) }
        try store.writeDurably("Outbox/big.orb", body)
        XCTAssertEqual(try store.read("Outbox/big.orb"), body)
        XCTAssertEqual(try store.size("Outbox/big.orb"), 300_001)
    }

    func testWriteDurablyForcesTheFileBeforeItReturns() throws {
        try store.writeDurably("Outbox/a.orb.tmp", [1, 2, 3])
        XCTAssertEqual(syncs.events, [.file(root + "/Outbox/a.orb.tmp")])
        try store.syncDirectory("Outbox")
        XCTAssertEqual(syncs.events, [.file(root + "/Outbox/a.orb.tmp"), .directory(root + "/Outbox")])
        try store.syncDirectory("")
        XCTAssertEqual(syncs.events.last, .directory(root))
        // Renaming and removing force nothing by themselves: the caller syncs the directory.
        try store.rename("Outbox/a.orb.tmp", "Outbox/a.orb")
        try store.remove("Outbox/a.orb")
        XCTAssertEqual(syncs.events.count, 3)
    }

    func testParentDirectoriesAreCreatedPrivate() throws {
        try store.writeDurably("Outbox/rejected/x.orb", [9])
        XCTAssertEqual(try mode(root + "/Outbox"), 0o700)
        XCTAssertEqual(try mode(root + "/Outbox/rejected"), 0o700)
        XCTAssertEqual(try store.read("Outbox/rejected/x.orb"), [9])
        // A directory that is missing is made by syncDirectory, so that a first launch can sync an empty outbox.
        try store.syncDirectory("Other")
        XCTAssertEqual(try mode(root + "/Other"), 0o700)
    }

    func testRenameReplacesAndMovesBetweenDirectories() throws {
        try store.writeDurably("state.json", [1])
        try store.writeDurably("state.json.tmp", [2, 2])
        try store.rename("state.json.tmp", "state.json")
        XCTAssertEqual(try store.read("state.json"), [2, 2])
        XCTAssertNil(try store.read("state.json.tmp"))
        // A rejected batch moves to Outbox/rejected/, which does not exist yet.
        try store.writeDurably("Outbox/b.orb", [7, 7, 7])
        try store.rename("Outbox/b.orb", "Outbox/rejected/b.orb")
        XCTAssertNil(try store.read("Outbox/b.orb"))
        XCTAssertEqual(try store.read("Outbox/rejected/b.orb"), [7, 7, 7])
        XCTAssertThrowsError(try store.rename("missing", "anything")) {
            XCTAssertEqual($0 as? FileStoreError, .io(operation: "rename", code: ENOENT))
        }
    }

    func testRemove() throws {
        try store.writeDurably("Outbox/c.orb", [1])
        try store.remove("Outbox/c.orb")
        XCTAssertNil(try store.read("Outbox/c.orb"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/Outbox/c.orb"))
        XCTAssertNoThrow(try store.remove("Outbox/c.orb"), "removing what is not there is not an error")
        XCTAssertNoThrow(try store.remove("NoSuchDirectory/c.orb"))
    }

    func testListGivesSortedFileNamesOfThatDirectoryOnly() throws {
        XCTAssertEqual(try store.list("Outbox"), [], "a missing directory lists as empty")
        try store.writeDurably("Outbox/b.orb", [1])
        try store.writeDurably("Outbox/a.orb", [1])
        try store.writeDurably("Outbox/c.orb.tmp", [1])
        try store.writeDurably("Outbox/rejected/z.orb", [1])
        try store.writeDurably("state.json", [1])
        try FileManager.default.createSymbolicLink(atPath: root + "/Outbox/link.orb", withDestinationPath: "/etc/hostname")
        XCTAssertEqual(try store.list("Outbox"), ["a.orb", "b.orb", "c.orb.tmp"])
        XCTAssertEqual(try store.list("Outbox/"), ["a.orb", "b.orb", "c.orb.tmp"])
        XCTAssertEqual(try store.list("Outbox/rejected"), ["z.orb"])
        XCTAssertEqual(try store.list(""), ["state.json"])
        XCTAssertEqual(try store.list(root + "/Outbox"), ["a.orb", "b.orb", "c.orb.tmp"])
    }

    func testSizeOfMissingFileThrows() {
        XCTAssertThrowsError(try store.size("nothing")) {
            XCTAssertEqual($0 as? FileStoreError, .io(operation: "lstat", code: ENOENT))
        }
    }

    func testPathsCannotLeaveTheRoot() throws {
        let outside = (root as NSString).deletingLastPathComponent + "/outside"
        for path in ["../outside", "Outbox/../../outside", "/etc/hostname", outside, root + "x/file", "a/../b"] {
            XCTAssertThrowsError(try store.writeDurably(path, [1]), path) {
                XCTAssertEqual($0 as? FileStoreError, .badPath(path))
            }
            XCTAssertThrowsError(try store.read(path), path)
            XCTAssertThrowsError(try store.remove(path), path)
            XCTAssertThrowsError(try store.list(path), path)
            XCTAssertThrowsError(try store.size(path), path)
            XCTAssertThrowsError(try store.syncDirectory(path), path)
            XCTAssertThrowsError(try store.rename("state.json", path), path)
            XCTAssertThrowsError(try store.rename(path, "state.json"), path)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside))
        // The root itself is not a file.
        let store = self.store!
        for path in ["", ".", "./", root, root + "/", root + "/."] {
            for call in [{ try store.writeDurably(path, [1]) }, { _ = try store.read(path) },
                         { _ = try store.size(path) }, { try store.remove(path) },
                         { try store.rename(path, "elsewhere") }, { try store.rename("state.json", path) }] {
                XCTAssertThrowsError(try call(), path) {
                    XCTAssertEqual($0 as? FileStoreError, .badPath(path))
                }
            }
        }
        // Absolute paths under the root, doubled slashes and "." name the same file as the relative path.
        try store.writeDurably(root + "/Outbox/d.orb", [4])
        XCTAssertEqual(try store.read("Outbox/d.orb"), [4])
        XCTAssertEqual(try store.read("./Outbox//d.orb"), [4])
        XCTAssertEqual(try store.resolve("Outbox/d.orb"), root + "/Outbox/d.orb")
    }

    func testASymbolicLinkCannotLeadOutOfTheRoot() throws {
        let outside = (root as NSString).deletingLastPathComponent + "/outside"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: outside)
        try Data([9]).write(to: URL(fileURLWithPath: outside + "/secret.bin"))
        try FileManager.default.createSymbolicLink(atPath: root + "/file-link", withDestinationPath: outside + "/secret.bin")
        try store.writeDurably("real.bin", [1])

        XCTAssertThrowsError(try store.writeDurably("link/escaped.bin", [1, 2, 3])) {
            XCTAssertEqual($0 as? FileStoreError, .badPath("link/escaped.bin"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside + "/escaped.bin"))
        XCTAssertThrowsError(try store.writeDurably("link/deeper/escaped.bin", [1]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside + "/deeper"))
        XCTAssertThrowsError(try store.read("link/secret.bin"))
        XCTAssertThrowsError(try store.read(root + "/link/secret.bin"))
        XCTAssertThrowsError(try store.list("link"))
        XCTAssertThrowsError(try store.syncDirectory("link"))
        XCTAssertThrowsError(try store.rename("real.bin", "link/moved.bin"))
        XCTAssertThrowsError(try store.remove("link/secret.bin"))
        // A link in the place of the file itself is not followed either.
        XCTAssertThrowsError(try store.read("file-link"))
        XCTAssertThrowsError(try store.writeDurably("file-link", [7, 7]))
        XCTAssertThrowsError(try store.size("file-link")) {
            XCTAssertEqual($0 as? FileStoreError, .badPath("file-link"))
        }
        XCTAssertEqual([UInt8](try Data(contentsOf: URL(fileURLWithPath: outside + "/secret.bin"))), [9])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside), ["secret.bin"])
        XCTAssertEqual(try store.read("real.bin"), [1])
        XCTAssertEqual(try store.list(""), ["real.bin"], "links are never listed")
    }

    func testAnExistingFileAndRootAreTightened() throws {
        try store.writeDurably("state.json", [1])
        XCTAssertEqual(chmod(root + "/state.json", 0o644), 0)
        XCTAssertEqual(chmod(root, 0o755), 0)
        try store.writeDurably("state.json", [2])
        XCTAssertEqual(try mode(root + "/state.json"), 0o600)
        // A store opened on a root that is already there (every launch but the first).
        _ = try DarwinFileStore(root: root)
        XCTAssertEqual(try mode(root), 0o700)
        XCTAssertEqual(try store.read("state.json"), [2])
    }

    func testOnlyAMissingFullSyncFallsBackToAPlainOne() {
        XCTAssertEqual(DarwinFileStore.afterFailedFullSync(ENOTSUP), .plainSync)
        XCTAssertEqual(DarwinFileStore.afterFailedFullSync(ENOTTY), .plainSync)
        XCTAssertEqual(DarwinFileStore.afterFailedFullSync(EINTR), .retry)
        for code in [EIO, ENOSPC, EBADF, EDQUOT, EINVAL, EROFS] {
            XCTAssertEqual(DarwinFileStore.afterFailedFullSync(code), .fail, "errno \(code)")
        }
    }

    func testAFileWhereADirectoryIsNeededIsAnError() throws {
        try store.writeDurably("Outbox", [1])
        // Refused where the directories are made, before anything is opened.
        XCTAssertThrowsError(try store.writeDurably("Outbox/a.orb", [1])) {
            XCTAssertEqual($0 as? FileStoreError, .io(operation: "mkdir", code: ENOTDIR))
        }
        XCTAssertThrowsError(try store.writeDurably("Outbox/deeper/a.orb", [1])) {
            XCTAssertEqual($0 as? FileStoreError, .io(operation: "mkdir", code: ENOTDIR))
        }
        XCTAssertThrowsError(try store.syncDirectory("Outbox")) {
            XCTAssertEqual($0 as? FileStoreError, .io(operation: "mkdir", code: ENOTDIR))
        }
        XCTAssertEqual(try store.read("Outbox"), [1])
    }

    func testSizeIsOnlyForRegularFiles() throws {
        try store.writeDurably("Outbox/a.orb", [1, 2, 3])
        XCTAssertEqual(try store.size("Outbox/a.orb"), 3)
        // A directory has a size of its own on most file systems; it is not a file's.
        XCTAssertThrowsError(try store.size("Outbox")) {
            XCTAssertEqual($0 as? FileStoreError, .badPath("Outbox"))
        }
        XCTAssertEqual(mkfifo(root + "/pipe", 0o600), 0)
        XCTAssertThrowsError(try store.size("pipe")) {
            XCTAssertEqual($0 as? FileStoreError, .badPath("pipe"))
        }
        XCTAssertEqual(try store.list(""), [], "nor are they listed")
    }

    func testAPathWithANulIsRefused() throws {
        // A C call would stop at the NUL and write `a` instead.
        for path in ["a\u{0}b", "Outbox/\u{0}", "\u{0}"] {
            XCTAssertThrowsError(try store.writeDurably(path, [1])) {
                XCTAssertEqual($0 as? FileStoreError, .badPath(path))
            }
        }
        XCTAssertThrowsError(try DarwinFileStore(root: root + "/x\u{0}y"))
        XCTAssertEqual(try store.list(""), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/a"))
    }

    func testDotsAndDoubledSlashesAreDroppedFromTheNames() throws {
        XCTAssertEqual(try store.resolve("./Outbox//./d.orb"), root + "/Outbox/d.orb")
        XCTAssertEqual(try store.resolve(root + "/./Outbox/"), root + "/Outbox")
        XCTAssertEqual(try store.resolve("."), root)
        XCTAssertEqual(try DarwinFileStore(root: root + "/./").root, root)
        XCTAssertEqual(try DarwinFileStore(root: "/" + root + "//").root, root)
    }

    func testTheFileSystemRootCannotBeTheStoresRoot() {
        for path in ["/", "//", "/./"] {
            XCTAssertThrowsError(try DarwinFileStore(root: path)) {
                XCTAssertEqual($0 as? FileStoreError, .badPath(path))
            }
        }
    }

    func testDirectoriesMadeAtTheSameTimeByOthersAreNotAnError() throws {
        // Two writers that both find a parent missing both try to make it; the second finds it made.
        // Repeated so that the two meet between the check and the mkdir at least once.
        let failures = Counter()
        let store = self.store!
        for round in 0 ..< 40 {
            DispatchQueue.concurrentPerform(iterations: 8) { writer in
                do {
                    try store.writeDurably("Race/\(round)/a/b/c/\(writer).bin", [UInt8(writer)])
                } catch {
                    failures.add()
                }
            }
        }
        XCTAssertEqual(failures.value, 0)
        XCTAssertEqual(try store.list("Race/0/a/b/c").count, 8)
    }

    /// The commit of G2, stopped after each step. A stop is modelled by opening a second store on the
    /// same directory, as a relaunched app would; what a power cut does to unsynced data cannot be
    /// reproduced here, which is why the sync order is asserted as well.
    func testStateCommitStoppedAtEveryStep() throws {
        let old = Array("{\"v\": 1, \"outbox\": []}".utf8)
        let new = Array("{\"v\": 1, \"outbox\": [\"id1\"]}".utf8)
        let body = (0 ..< 5000).map { UInt8(truncatingIfNeeded: $0) }
        try store.writeDurably("state.json", old)

        func relaunched() throws -> DarwinFileStore { try DarwinFileStore(root: root) }

        // (1) the batch body under its temporary name
        try store.writeDurably("Outbox/id1.orb.tmp", body)
        XCTAssertEqual(try relaunched().list("Outbox"), ["id1.orb.tmp"])
        XCTAssertEqual(try relaunched().read("state.json"), old)

        try store.rename("Outbox/id1.orb.tmp", "Outbox/id1.orb")
        try store.syncDirectory("Outbox")
        XCTAssertEqual(try relaunched().list("Outbox"), ["id1.orb"], "sealed, no entry yet: launch adopts it")
        XCTAssertEqual(try relaunched().read("Outbox/id1.orb"), body)
        XCTAssertEqual(try relaunched().read("state.json"), old)

        // (2) the state under its temporary name: the old state is still whole
        try store.writeDurably("state.json.tmp", new)
        XCTAssertEqual(try relaunched().read("state.json"), old)
        XCTAssertEqual(try relaunched().list(""), ["state.json", "state.json.tmp"])

        // the commit point
        try store.rename("state.json.tmp", "state.json")
        XCTAssertEqual(try relaunched().read("state.json"), new)
        XCTAssertEqual(try relaunched().list(""), ["state.json"])
        try store.syncDirectory("")

        XCTAssertEqual(syncs.events, [
            .file(root + "/state.json"),
            .file(root + "/Outbox/id1.orb.tmp"), .directory(root + "/Outbox"),
            .file(root + "/state.json.tmp"), .directory(root),
        ])
        // After a 200 the batch is deleted and nothing else changes.
        try store.remove("Outbox/id1.orb")
        try store.syncDirectory("Outbox")
        XCTAssertEqual(try relaunched().list("Outbox"), [])
        XCTAssertEqual(try relaunched().read("state.json"), new)
    }

    func testApplicationSupportStoreEndsInRing() throws {
        #if os(iOS)  // it makes the folder: in the app's sandbox on iOS, the owner's own on macOS
        let shared = try DarwinFileStore.applicationSupport()
        XCTAssertTrue(shared.root.hasSuffix("/Application Support/Ring"), shared.root)
        #endif
    }
}
