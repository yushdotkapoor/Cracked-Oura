// Helpers and fakes shared by the app's tests.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

func hex(_ text: String) -> [UInt8] {
    let digits = Array(text.utf8)
    precondition(digits.count % 2 == 0)
    func value(_ c: UInt8) -> UInt8 {
        switch c {
        case 0x30 ... 0x39: return c - 0x30
        case 0x61 ... 0x66: return c - 0x61 + 10
        default: preconditionFailure("lowercase hex only")
        }
    }
    return stride(from: 0, to: digits.count, by: 2).map { value(digits[$0]) << 4 | value(digits[$0 + 1]) }
}

func hexString(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

/// The deterministic bytes the reference hashes in CryptoKitDigestTests were computed over.
func pattern(_ count: Int) -> [UInt8] {
    (0 ..< count).map { UInt8(truncatingIfNeeded: $0 * 7 + 3) }
}

/// How long, in seconds of wall-clock time, a test waits for anything before it fails. What it waits for
/// takes milliseconds; the limit only decides how soon a hung test is reported.
let patience: TimeInterval = 3

/// Polls until the condition holds; fails the test after `seconds`.
func waitUntil(_ what: String, within seconds: TimeInterval = patience, file: StaticString = #filePath,
               line: UInt = #line, _ condition: @Sendable () -> Bool) async {
    let deadline = Date() + seconds
    while !condition() {
        guard Date() < deadline else {
            XCTFail("timed out waiting for \(what)", file: file, line: line)
            return
        }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
}

/// What a test throws when something it waited for did not come.
struct TimedOut: Error, CustomStringConvertible {
    let what: String
    var description: String { "timed out waiting for \(what)" }
}

private final class Slot<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    var value: T? { lock.withLock { stored } }
    func set(_ value: T) { lock.withLock { stored = value } }
}

/// What `wait` returns, or nil if it has not returned after `seconds`: then the test has failed and
/// `cancel` has been called.
private func bounded<T: Sendable>(_ what: String, within seconds: TimeInterval, file: StaticString, line: UInt,
                                  cancel: @escaping @Sendable () -> Void,
                                  _ wait: @escaping @Sendable () async -> T) async -> T? {
    let slot = Slot<T>()
    let waiter = Task { slot.set(await wait()) }
    let deadline = Date() + seconds
    while true {
        if let value = slot.value { return value }
        guard Date() < deadline else {
            XCTFail("timed out waiting for \(what)", file: file, line: line)
            cancel()
            waiter.cancel()
            return nil
        }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
}

/// The result of `task`, waited for at most `seconds`. After that the test fails, the task is cancelled
/// and the result is a `TimedOut` failure.
func result<T: Sendable>(of task: Task<T, Error>, _ what: String = "the task", within seconds: TimeInterval = patience,
                         file: StaticString = #filePath, line: UInt = #line) async -> Result<T, Error> {
    await bounded(what, within: seconds, file: file, line: line, cancel: { task.cancel() }) { await task.result }
        ?? .failure(TimedOut(what: what))
}

/// The value of `task`, waited for at most `seconds`; throws `TimedOut` after that.
func awaitedValue<T: Sendable>(of task: Task<T, Error>, _ what: String = "the task", within seconds: TimeInterval = patience,
                               file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    try await result(of: task, what, within: seconds, file: file, line: line).get()
}

/// The value of `task`, waited for at most `seconds`; throws `TimedOut` after that.
func awaitedValue<T: Sendable>(of task: Task<T, Never>, _ what: String = "the task", within seconds: TimeInterval = patience,
                               file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    guard let value = await bounded(what, within: seconds, file: file, line: line, cancel: { task.cancel() },
                                    { await task.value }) else { throw TimedOut(what: what) }
    return value
}
