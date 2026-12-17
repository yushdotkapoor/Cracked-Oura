// DarwinFileStore: RingCore's `FileStore` over the real file system (design v3 G2 "Local state" and "One
// state commit").
//
// Everything lives under one root, on the phone `Application Support/Ring/`. The root and every file and
// directory made under it get file protection completeUntilFirstUserAuthentication (so a background sync
// after the first unlock can read and write them) and are excluded from device backup.
//
// Durability: `writeDurably` returns only after the file's bytes are forced to the medium (`F_FULLFSYNC`
// on Apple, where a plain fsync leaves them in the drive's cache; fsync elsewhere), and `syncDirectory`
// does the same for a directory, which is what makes a rename survive a power cut. RingCore composes the
// commit from these: write `x.tmp`, rename, sync the directory.
//
// Paths: a relative path is taken under the root; an absolute path must lie under the root. A path that
// leaves the root (`..`) is refused, and so is one that passes through or ends at a symbolic link below
// the root (a link could lead out of it). `list` returns the names (not paths) of the regular files directly
// in a directory, sorted; a directory that does not exist lists as empty. `read` of a missing file is
// nil; `remove` of a missing file is not an error; `size` of a missing file throws.

import Foundation
import RingCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum FileStoreError: Error, Equatable {
    /// The path is empty, leaves the root, or names the root itself where a file is needed.
    case badPath(String)
    /// A system call failed. `operation` names it; `code` is errno.
    case io(operation: String, code: Int32)
}

public struct DarwinFileStore: FileStore {
    /// What the store forced to the medium, for tests.
    enum SyncEvent: Equatable, Sendable {
        case file(String)
        case directory(String)
    }

    /// The absolute root, without a trailing slash.
    public let root: String
    private let onSync: (@Sendable (SyncEvent) -> Void)?

    /// Creates the root (and its missing parents) if needed. Whether it was there or not, it is then made
    /// private (mode 0700), protected and not backed up: a root left by an older build is tightened too.
    public init(root: String) throws {
        try self.init(root: root, onSync: nil)
    }

    init(root: String, onSync: (@Sendable (SyncEvent) -> Void)?) throws {
        guard root.hasPrefix("/") else { throw FileStoreError.badPath(root) }
        let parts = try Self.components(root)
        guard !parts.isEmpty else { throw FileStoreError.badPath(root) }
        self.root = "/" + parts.joined(separator: "/")
        self.onSync = onSync
        try makeDirectories(self.root)
        guard chmod(self.root, 0o700) == 0 else { throw FileStoreError.io(operation: "chmod", code: errno) }
        try protect(self.root, isDirectory: true)
    }

    #if os(iOS)  // on macOS this is the owner's real ~/Library/Application Support/Ring
    /// The store at `Application Support/Ring/` of this app.
    public static func applicationSupport() throws -> DarwinFileStore {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        return try DarwinFileStore(root: base.appendingPathComponent("Ring", isDirectory: true).path)
    }
    #endif

    // MARK: FileStore

    public func read(_ path: String) throws -> [UInt8]? {
        let full = try resolveFile(path)
        let fd = open(full, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw FileStoreError.io(operation: "open", code: errno)
        }
        defer { close(fd) }
        var out: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = buffer.withUnsafeMutableBytes { Self.sysRead(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw FileStoreError.io(operation: "read", code: errno)
            }
            if count == 0 { return out }
            out.append(contentsOf: buffer[0 ..< count])
        }
    }

    /// Creates or replaces the file with exactly `data` and forces it to the medium before returning.
    /// Missing parent directories are created. It writes in place: a caller that needs the old content to
    /// survive a crash writes a temporary name and renames, as RingCore's state commit does.
    public func writeDurably(_ path: String, _ data: [UInt8]) throws {
        let full = try resolveFile(path)
        try makeDirectories(Self.parent(full))
        let fd = open(full, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw FileStoreError.io(operation: "open", code: errno) }
        do {
            // The mode given to `open` counts only when the file is created; an existing file is tightened.
            guard fchmod(fd, 0o600) == 0 else { throw FileStoreError.io(operation: "fchmod", code: errno) }
            try protect(full, isDirectory: false)
            try write(data, to: fd)
            try force(fd, .file(full))
        } catch {
            close(fd)
            throw error
        }
        guard close(fd) == 0 else { throw FileStoreError.io(operation: "close", code: errno) }
    }

    /// Adds `data` to the end of the file, which is made when it is missing (and its missing parent directories).
    /// Nothing is forced to the medium: for the sync log, which a crash may cut short (amendment 31 §2).
    public func append(_ path: String, _ data: [UInt8]) throws {
        let full = try resolveFile(path)
        var fd = open(full, O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0, errno == ENOENT {
            try makeDirectories(Self.parent(full))
            fd = open(full, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            if fd >= 0 {
                do {
                    try protect(full, isDirectory: false)
                } catch {   // the next append makes it again, protected
                    close(fd)
                    unlink(full)
                    throw error
                }
            }
        }
        guard fd >= 0 else { throw FileStoreError.io(operation: "open", code: errno) }
        defer { close(fd) }
        try write(data, to: fd)
    }

    private func write(_ data: [UInt8], to fd: Int32) throws {
        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeBytes { Self.sysWrite(fd, $0.baseAddress! + offset, data.count - offset) }
            if count < 0 {
                if errno == EINTR { continue }
                throw FileStoreError.io(operation: "write", code: errno)
            }
            offset += count
        }
    }

    /// Atomic; replaces a file at `to`. The destination's missing parent directories are created. The
    /// rename is durable only after `syncDirectory` of the directories involved.
    public func rename(_ from: String, _ to: String) throws {
        let source = try resolveFile(from)
        let destination = try resolveFile(to)
        try makeDirectories(Self.parent(destination))
        guard Self.sysRename(source, destination) == 0 else { throw FileStoreError.io(operation: "rename", code: errno) }
    }

    public func remove(_ path: String) throws {
        let full = try resolveFile(path)
        guard unlink(full) == 0 || errno == ENOENT else { throw FileStoreError.io(operation: "unlink", code: errno) }
    }

    public func list(_ directory: String) throws -> [String] {
        let full = try resolve(directory)
        guard let stream = opendir(full) else {
            if errno == ENOENT { return [] }
            throw FileStoreError.io(operation: "opendir", code: errno)
        }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw FileStoreError.io(operation: "readdir", code: errno) }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            var info = stat()
            // lstat: a symbolic link is not a regular file and is never listed.
            guard lstat(full + "/" + name, &info) == 0 else {
                if errno == ENOENT { continue }
                throw FileStoreError.io(operation: "lstat", code: errno)
            }
            if (info.st_mode & S_IFMT) == S_IFREG { names.append(name) }
        }
        return names.sorted()
    }

    /// Forces the directory's entries (creations, renames, removals) to the medium. Creates it if missing.
    public func syncDirectory(_ directory: String) throws {
        let full = try resolve(directory)
        try makeDirectories(full)
        let fd = open(full, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw FileStoreError.io(operation: "open", code: errno) }
        do {
            try force(fd, .directory(full))
        } catch {
            close(fd)
            throw error
        }
        guard close(fd) == 0 else { throw FileStoreError.io(operation: "close", code: errno) }
    }

    public func size(_ path: String) throws -> Int {
        let full = try resolveFile(path)
        var info = stat()
        guard lstat(full, &info) == 0 else { throw FileStoreError.io(operation: "lstat", code: errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw FileStoreError.badPath(path) }
        return Int(info.st_size)
    }

    // MARK: Paths

    /// The components of a path with empty and `.` components dropped. `..` is refused, as is a NUL.
    private static func components(_ path: String) throws -> [String] {
        var parts: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            guard part != "..", !part.utf8.contains(0) else { throw FileStoreError.badPath(path) }
            parts.append(String(part))
        }
        return parts
    }

    /// The absolute path under the root that `path` names; the root itself for "" and ".".
    func resolve(_ path: String) throws -> String {
        let parts = try Self.components(path)
        let joined = parts.joined(separator: "/")
        var full = parts.isEmpty ? root : root + "/" + joined
        if path.hasPrefix("/") {
            full = "/" + joined
            guard full == root || full.hasPrefix(root + "/") else { throw FileStoreError.badPath(path) }
        }
        try refuseLinks(full, path)
        return full
    }

    /// Confinement by the path's text is not enough: a symbolic link below the root could lead out of it.
    /// Every existing component below the root (the last one included) must not be a link. The root's
    /// own path is not checked; the system may reach it through links of its own.
    /// Untested (audit gap-g4-2): O_NOFOLLOW, O_DIRECTORY, size's lstat, list's ENOENT skip act only in a race with it.
    private func refuseLinks(_ full: String, _ path: String) throws {
        var current = root
        for part in full.dropFirst(root.count).split(separator: "/") {
            current += "/" + part
            var info = stat()
            guard lstat(current, &info) == 0 else {
                if errno == ENOENT || errno == ENOTDIR { return }
                throw FileStoreError.io(operation: "lstat", code: errno)
            }
            if (info.st_mode & S_IFMT) == S_IFLNK { throw FileStoreError.badPath(path) }
        }
    }

    private func resolveFile(_ path: String) throws -> String {
        let full = try resolve(path)
        guard full != root else { throw FileStoreError.badPath(path) }
        return full
    }

    private static func parent(_ full: String) -> String {
        String(full[..<(full.lastIndex(of: "/") ?? full.startIndex)])
    }

    // MARK: System

    /// Makes the directory and its missing parents, mode 0700, each protected and excluded from backup.
    private func makeDirectories(_ full: String) throws {
        var info = stat()
        if stat(full, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR else { throw FileStoreError.io(operation: "mkdir", code: ENOTDIR) }
            return
        }
        let up = Self.parent(full)
        if !up.isEmpty { try makeDirectories(up) }
        guard mkdir(full, 0o700) == 0 || errno == EEXIST else { throw FileStoreError.io(operation: "mkdir", code: errno) }
        try protect(full, isDirectory: true)
    }

    /// File protection and backup exclusion. Both exist only on Apple platforms; elsewhere this does nothing.
    private func protect(_ full: String, isDirectory: Bool) throws {
        #if canImport(Darwin)
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        do {
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: full)
        } catch {
            throw FileStoreError.io(operation: "protect", code: Int32((error as NSError).code))
        }
        #endif
        if isDirectory {
            // Excluding a directory excludes everything in it: the state file, Outbox/ and Outbox/rejected/.
            var url = URL(fileURLWithPath: full, isDirectory: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            do {
                try url.setResourceValues(values)
            } catch {
                throw FileStoreError.io(operation: "exclude", code: Int32((error as NSError).code))
            }
        }
        #endif
    }

    /// Forces what the descriptor refers to onto the medium, then tells the test hook.
    private func force(_ fd: Int32, _ event: SyncEvent) throws {
        #if canImport(Darwin)
        // F_FULLFSYNC asks the drive to empty its cache: the guarantee the state commit rests on.
        fullSync: while fcntl(fd, F_FULLFSYNC) != 0 {
            let code = errno
            switch Self.afterFailedFullSync(code) {
            case .retry: continue
            case .fail: throw FileStoreError.io(operation: "fullfsync", code: code)
            case .plainSync:
                try Self.plainSync(fd)
                break fullSync
            }
        }
        #else
        try Self.plainSync(fd)
        #endif
        onSync?(event)
    }

    enum FullSyncFailure: Equatable {
        case retry, plainSync, fail
    }

    /// What to do when `F_FULLFSYNC` fails with `code`. Only a file system that does not offer it
    /// (ENOTSUP, ENOTTY) is answered with a plain fsync, then the strongest thing there is. An interrupted
    /// call is made again. Anything else (EIO ...) means the bytes may not be on the medium: the write fails.
    static func afterFailedFullSync(_ code: Int32) -> FullSyncFailure {
        switch code {
        case EINTR: return .retry
        case ENOTSUP, ENOTTY: return .plainSync
        default: return .fail
        }
    }

    private static func plainSync(_ fd: Int32) throws {
        while fsync(fd) != 0 {
            if errno == EINTR { continue }
            throw FileStoreError.io(operation: "fsync", code: errno)
        }
    }

    // The libc calls whose names the methods above shadow.
    private static func sysRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.read(fd, buffer, count)
        #elseif canImport(Glibc)
        return Glibc.read(fd, buffer, count)
        #else
        return Musl.read(fd, buffer, count)
        #endif
    }

    private static func sysWrite(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.write(fd, buffer, count)
        #elseif canImport(Glibc)
        return Glibc.write(fd, buffer, count)
        #else
        return Musl.write(fd, buffer, count)
        #endif
    }

    private static func sysRename(_ from: String, _ to: String) -> Int32 {
        #if canImport(Darwin)
        return Darwin.rename(from, to)
        #elseif canImport(Glibc)
        return Glibc.rename(from, to)
        #else
        return Musl.rename(from, to)
        #endif
    }
}
