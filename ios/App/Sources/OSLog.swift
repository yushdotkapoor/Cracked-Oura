// The app's `Log` (design v3 G2 "Logging"). Categories ble, drain, upload. Callers log only tags, counts,
// lengths, status codes and durations; never bodies, the key, the nonce, the encrypted block, the token,
// the full serial or decoded values.
//
// As a second line of defence every message is scrubbed before it reaches the system log: what looks like
// a run of raw bytes is replaced (the forms are listed at `LogScrubber.scrub`), so that a frame, a key or
// a hash a caller put in a message by mistake is, in the usual spellings, not written out. It is a net
// with holes, not a guarantee, and the rule above stays with the callers. Known to pass: fewer than three
// byte groups (`24 10`), a hex run shorter than 8 digits, bytes spelled as a UUID, a serial number, and
// any encoding not listed.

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

    /// Replaces what looks like raw bytes, then cuts the result to `maxLength` (in that order, so the cut
    /// cannot leave the head of a secret standing). Replaced are:
    ///
    /// - 16 or more hex digits in a row, anywhere (8 bytes: a key, a nonce, a block, a hash, a token);
    /// - at the start of a word: 8 to 15 hex digits holding both a digit and a letter (a short frame);
    /// - at the start of a word: groups of 2 to 8 hex digits, with or without `0x`, separated by one or
    ///   two characters that are neither letters nor digits (space, tab, colon, comma, dash, dot ...):
    ///   four or more groups, or three or more when every group is two digits (`2f 11 2d`). That covers
    ///   the key as shown to the owner (`4431 967d ...`), `Data`'s description and a decimal byte array;
    /// - at the start of a word: 16 or more base64 characters with a capital, a small letter and a digit,
    ///   `+`, `/` or `=` padding.
    ///
    /// Line breaks become spaces. A UUID in the usual 8-4-4-4-12 form (batch and session ids) and decimal
    /// numbers of up to 15 digits pass.
    public static func scrub(_ message: String) -> String {
        let bytes = Array(message.utf8)
        var out: [UInt8] = []
        var index = 0
        while index < bytes.count {
            if let end = uuidEnd(bytes, from: index) {
                out += bytes[index ..< end]
                index = end
                continue
            }
            if let end = redactableRun(bytes, from: index) {
                out += Array(placeholder.utf8)
                index = end
                continue
            }
            let byte = bytes[index]
            out.append(byte == 0x0a || byte == 0x0d ? 0x20 : byte)
            index += 1
        }
        if out.count > maxLength { out = Array(out.prefix(maxLength)) + Array("...".utf8) }
        return String(decoding: out, as: UTF8.self)
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (0x30 ... 0x39).contains(byte) }
    private static func isUpper(_ byte: UInt8) -> Bool { (0x41 ... 0x5a).contains(byte) }
    private static func isLower(_ byte: UInt8) -> Bool { (0x61 ... 0x7a).contains(byte) }

    private static func isHex(_ byte: UInt8) -> Bool {
        isDigit(byte) || (0x61 ... 0x66).contains(byte) || (0x41 ... 0x46).contains(byte)
    }

    private static func isWordByte(_ byte: UInt8) -> Bool {
        isDigit(byte) || isUpper(byte) || isLower(byte)
    }

    /// ASCII that is neither a letter nor a digit: what may stand between two byte groups.
    private static func isSeparator(_ byte: UInt8) -> Bool {
        byte < 0x80 && !isWordByte(byte)
    }

    private static func startsWord(_ bytes: [UInt8], _ start: Int) -> Bool {
        start == 0 || !isWordByte(bytes[start - 1])
    }

    private static func hexRunEnd(_ bytes: [UInt8], from start: Int) -> Int {
        var end = start
        while end < bytes.count, isHex(bytes[end]) { end += 1 }
        return end
    }

    /// The end of a UUID (8-4-4-4-12 hex digits) that is a word of its own starting at `start`, or nil.
    private static func uuidEnd(_ bytes: [UInt8], from start: Int) -> Int? {
        guard startsWord(bytes, start), start + 36 <= bytes.count else { return nil }
        for offset in 0 ..< 36 {
            let byte = bytes[start + offset]
            if [8, 13, 18, 23].contains(offset) {
                guard byte == 0x2d else { return nil }
            } else {
                guard isHex(byte) else { return nil }
            }
        }
        let end = start + 36
        if end < bytes.count, isWordByte(bytes[end]) { return nil }
        return end
    }

    /// The end of a redactable run that starts at `start`, or nil.
    private static func redactableRun(_ bytes: [UInt8], from start: Int) -> Int? {
        // A long unbroken run of hex digits, wherever it starts.
        let runEnd = hexRunEnd(bytes, from: start)
        if runEnd - start >= 16 { return runEnd }
        // Everything else only at the start of a word, so that ordinary words and numbers pass.
        guard startsWord(bytes, start) else { return nil }
        return groupsEnd(bytes, from: start) ?? shortHexEnd(bytes, from: start, runEnd: runEnd)
            ?? base64End(bytes, from: start)
    }

    /// Groups of hex digits with separators between them.
    private static func groupsEnd(_ bytes: [UInt8], from start: Int) -> Int? {
        var groups = 0
        var allTwoDigits = true
        var cursor = start
        var lastGroupEnd = start
        while true {
            var position = cursor
            if position + 1 < bytes.count, bytes[position] == 0x30, bytes[position + 1] == 0x78 { position += 2 }
            let after = hexRunEnd(bytes, from: position)
            guard (2 ... 8).contains(after - position) else { break }
            // "2f" at the head of "2fold" is not a byte.
            if after < bytes.count, isWordByte(bytes[after]) { break }
            groups += 1
            if after - position != 2 { allTwoDigits = false }
            lastGroupEnd = after
            cursor = after
            while cursor < bytes.count, cursor - after < 2, isSeparator(bytes[cursor]) { cursor += 1 }
            guard cursor > after else { break }
        }
        return groups >= 4 || (groups >= 3 && allTwoDigits) ? lastGroupEnd : nil
    }

    /// 8 to 15 hex digits as a word of their own, with a digit and a letter among them.
    private static func shortHexEnd(_ bytes: [UInt8], from start: Int, runEnd: Int) -> Int? {
        guard runEnd - start >= 8 else { return nil }
        if runEnd < bytes.count, isWordByte(bytes[runEnd]) { return nil }
        let run = bytes[start ..< runEnd]
        return run.contains(where: isDigit) && !run.allSatisfy(isDigit) ? runEnd : nil
    }

    /// 16 or more base64 characters with a capital and a small letter, and with something a camel-case
    /// name does not have: a digit, `+`, `/` or `=` padding (16 bytes always end in `==`).
    private static func base64End(_ bytes: [UInt8], from start: Int) -> Int? {
        var end = start
        while end < bytes.count, isWordByte(bytes[end]) || bytes[end] == 0x2b || bytes[end] == 0x2f { end += 1 }
        guard end - start >= 16 else { return nil }
        let run = bytes[start ..< end]
        let bodyEnd = end
        while end < bytes.count, end - bodyEnd < 2, bytes[end] == 0x3d { end += 1 }
        guard run.contains(where: isUpper), run.contains(where: isLower),
              end > bodyEnd || run.contains(where: { !isUpper($0) && !isLower($0) }) else { return nil }
        return end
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
