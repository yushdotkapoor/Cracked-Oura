// The app's `Log` (design v3 G2 "Logging"). Categories ble, drain, upload. Callers log only tags, counts,
// lengths, status codes and durations; never bodies, the key, the nonce, the encrypted block, the token,
// the full serial or decoded values.
//
// As a second line of defence every message is scrubbed before it reaches the system log: anything that
// looks like a run of raw bytes is replaced, so a frame, a key or a hash that a caller put in a message by
// mistake is not written out. That covers the frames starting `24` and `2f 11 2d`, which the design
// requires to be redacted wherever a frame could be shown.

import RingCore

#if canImport(os)
import os
#else
import Foundation
#endif

public enum LogScrubber {
    public static let placeholder = "<redacted>"
    /// The categories of the design; anything else is filed under `other`.
    public static let categories: Set<String> = ["ble", "drain", "upload"]
    /// A longer message is cut: nothing the app may log needs more.
    public static let maxLength = 500

    public static func category(_ category: String) -> String {
        categories.contains(category) ? category : "other"
    }

    /// Replaces every run of bytes written as hex: 16 or more hex digits in a row (8 bytes: a key, a
    /// nonce, a block, a hash, a token), or 3 or more two-digit hex groups separated by single spaces,
    /// colons or commas, with or without `0x` (a frame; `2f 11 2d` is three). Line breaks become spaces. UUIDs (batch and
    /// session ids) and decimal numbers of up to 15 digits pass.
    public static func scrub(_ message: String) -> String {
        var bytes = Array(message.utf8.prefix(maxLength))
        if bytes.count < message.utf8.count { bytes += Array("...".utf8) }
        var out: [UInt8] = []
        var index = 0
        while index < bytes.count {
            if let end = redactableRun(bytes, from: index) {
                out += Array(placeholder.utf8)
                index = end
                continue
            }
            let byte = bytes[index]
            out.append(byte == 0x0a || byte == 0x0d ? 0x20 : byte)
            index += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (0x30 ... 0x39).contains(byte) || (0x61 ... 0x66).contains(byte) || (0x41 ... 0x46).contains(byte)
    }

    private static func isWordByte(_ byte: UInt8) -> Bool {
        (0x30 ... 0x39).contains(byte) || (0x61 ... 0x7a).contains(byte) || (0x41 ... 0x5a).contains(byte)
    }

    /// The end of a redactable run that starts at `start`, or nil.
    private static func redactableRun(_ bytes: [UInt8], from start: Int) -> Int? {
        // A long unbroken run of hex digits.
        var end = start
        while end < bytes.count, isHex(bytes[end]) { end += 1 }
        if end - start >= 16 { return end }

        // Two-digit groups with single separators, not starting inside a word.
        if start > 0, isWordByte(bytes[start - 1]) { return nil }
        var groups = 0
        var cursor = start
        var lastGroupEnd = start
        while true {
            var position = cursor
            if position + 1 < bytes.count, bytes[position] == 0x30, bytes[position + 1] == 0x78 { position += 2 }
            guard position + 1 < bytes.count, isHex(bytes[position]), isHex(bytes[position + 1]) else { break }
            let after = position + 2
            if after < bytes.count, isWordByte(bytes[after]) { break }
            groups += 1
            lastGroupEnd = after
            guard after < bytes.count, [0x20, 0x3a, 0x2c].contains(bytes[after]) else { break }
            cursor = after + 1
            // "0x2f, 0x11": a comma may be followed by one space.
            if bytes[after] == 0x2c, cursor < bytes.count, bytes[cursor] == 0x20 { cursor += 1 }
        }
        return groups >= 3 ? lastGroupEnd : nil
    }
}

/// Where scrubbed lines go. The app uses the system log; tests use a recorder.
public protocol LogSink: Sendable {
    func write(category: String, message: String)
}

/// `Log` for RingCore and the app: scrubs, then writes to the sink. Not called `OSLog`, which is a class of
/// the `os` module this file imports.
public struct SystemLog: Log {
    public static let subsystem = "org.crackedoura.ring"
    private let sink: LogSink

    public init() { self.sink = SystemLogSink() }

    public init(sink: LogSink) { self.sink = sink }

    public func note(_ category: String, _ message: String) {
        sink.write(category: LogScrubber.category(category), message: LogScrubber.scrub(message))
    }
}

/// The unified system log on Apple platforms; standard error elsewhere.
public struct SystemLogSink: LogSink {
    public init() {}

    public func write(category: String, message: String) {
        #if canImport(os)
        // The message is already scrubbed and holds no personal data by the rule above, so it is public:
        // a private message would show as "<private>" in a sysdiagnose and be useless for [M] measurements.
        Logger(subsystem: SystemLog.subsystem, category: category).notice("\(message, privacy: .public)")
        #else
        FileHandle.standardError.write(Data("[\(category)] \(message)\n".utf8))
        #endif
    }
}
