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

/// Polls until the condition holds; fails the test after two seconds.
func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line,
               _ condition: @Sendable () -> Bool) async {
    for _ in 0 ..< 2000 {
        if condition() { return }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTFail("timed out waiting for \(what)", file: file, line: line)
}
