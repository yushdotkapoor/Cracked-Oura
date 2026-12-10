// Structural: the app and its tests build for iOS 17 (ios/project.yml's deployment target), so every use of
// an API newer than that sits in a scope gated for iOS 18 by `@available` or `#available`. The APIs checked
// are the ones the toolchain's _Concurrency and Synchronization interfaces declare only from iOS 18 (macOS
// 15): TaskExecutor and its family, Mutex and Atomic.

import Foundation
import XCTest

final class UIAvailabilityTests: XCTestCase {
    static let newer = ["TaskExecutor", "UnownedTaskExecutor", "asUnownedTaskExecutor", "executorPreference",
                        "withTaskExecutorPreference", "Mutex", "Atomic", "Synchronization"]

    func testAPIsNewerThanIOS17AreUsedOnlyWhereGated() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        var found: [String] = []
        for folder in ["Sources", "Tests"] {
            let root = app.appendingPathComponent(folder)
            guard let files = FileManager.default.enumerator(atPath: root.path) else {
                throw XCTSkip("the app's files are not readable here: \(root.path)")
            }
            for case let name as String in files where name.hasSuffix(".swift") {
                let text = try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
                found += Self.ungated(text).map { "\(folder)/\(name):\($0)" }
            }
        }
        XCTAssertEqual(found, [], "uses of an API newer than iOS 17 outside an iOS 18 gate")
    }

    /// The scanner itself, on a file with each kind of gate and one use outside them.
    func testTheScannerFindsAnUngatedUseAndAcceptsEachGate() {
        let text = """
        @available(macOS 15, iOS 18, *)
        extension A: TaskExecutor {
            func f() { _ = asUnownedTaskExecutor() }
        }
        func g() {
            if #available(macOS 15, iOS 18, *) { Task(executorPreference: e) {} }
            guard #available(macOS 15, iOS 18, *) else { return }
            Task(executorPreference: e) {}
        }
        // TaskExecutor in a comment, and "TaskExecutor" in a string, are no use
        let s = "TaskExecutor"
        final class B: TaskExecutor {}
        @available(macOS 14, iOS 17, *)
        extension C: TaskExecutor {}
        """
        XCTAssertEqual(Self.ungated(text), [12, 14])
    }

    /// The lines (from 1) that use a `newer` API outside a scope gated for iOS 18 or later. A scope is gated
    /// by an `@available` or `if #available` just before its `{`, or by a `guard #available` before it in the
    /// scope. Comments and string literals (multi-line ones too) are skipped.
    static func ungated(_ text: String) -> [Int] {
        let gate = try! NSRegularExpression(pattern: #"[@#]available\([^)]*\biOS (1[89]|[2-9][0-9])\b"#)
        let uses = try! NSRegularExpression(pattern: #"\b("# + newer.joined(separator: "|") + #")\b"#)
        let strings = try! NSRegularExpression(pattern: #""(\\.|[^"\\])*""#)
        var scopes = [false]   // whether each open scope is gated
        var pending = false    // a gate whose `{` is still to come
        var lines: [Int] = []
        var inText = false     // inside a multi-line string literal
        let quotes = String(repeating: "\"", count: 3)
        for (index, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            var line = String(raw)
            if line.components(separatedBy: quotes).count % 2 == 0 {   // an odd number of them opens or closes one
                inText.toggle()
                continue
            }
            if inText { continue }
            line = strings.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line), withTemplate: "\"\"")
            if let comment = line.range(of: "//") { line = String(line[..<comment.lowerBound]) }
            let range = NSRange(line.startIndex..., in: line)
            if gate.firstMatch(in: line, range: range) != nil {
                if line.contains("guard ") { scopes[scopes.count - 1] = true } else { pending = true }
            }
            if uses.firstMatch(in: line, range: range) != nil, !(pending || scopes.last!) { lines.append(index + 1) }
            for character in line {
                if character == "{" {
                    scopes.append(pending || scopes.last!)
                    pending = false
                } else if character == "}", scopes.count > 1 {
                    scopes.removeLast()
                }
            }
        }
        return lines
    }
}
