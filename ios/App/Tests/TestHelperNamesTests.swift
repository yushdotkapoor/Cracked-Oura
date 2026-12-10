// On Apple platforms XCTestCase is an NSObject; on Linux it is not. Inside a test class, a member's base name
// (NSObject's `value(forKey:)`, XCTestCase's `wait(for:timeout:)`, `name`, ...) hides a file-scope function or
// constant of the same name, so a call that builds on Linux fails on the Mac. The first Mac build's 42 errors
// were the test helper `value(of:)`. This reads the test sources of both packages for such names.

import Foundation
import XCTest

final class TestHelperNamesTests: XCTestCase {
    /// Base names of the members NSObject (with its Foundation, AppKit and UIKit categories) and XCTestCase
    /// have as Swift imports them from Apple's SDKs; any name holding "accessibility" is one too.
    static let members = Set("""
        alloc autoContentAccessingProxy awakeAfter cancelPreviousPerformRequests classForArchiver classForCoder
        classForKeyedArchiver classFallbacksForKeyedArchiver conforms copy debugDescription description
        doesNotRecognizeSelector forwardingTarget hash initialize instanceMethod instancesRespond isEqual isKind
        isMember isProxy isSubclass load method mutableCopy new perform performSelector replacementObject
        resolveClassMethod resolveInstanceMethod responds setVersion superclass version zone
        accessInstanceVariablesDirectly addObserver automaticallyNotifiesObservers dictionaryWithValues didChange
        didChangeValue keyPathsForValuesAffectingValue mutableArrayValue mutableOrderedSetValue mutableSetValue
        observationInfo observe observeValue removeObserver setNilValueForKey setValue setValuesForKeys
        validateValue value willChange willChangeValue
        attemptRecovery attributeKeys awakeFromNib bind classCode classDescription className coerceValue
        doesContain exposedBindings indicesOfObjects infoForBinding insertValue inverse isCaseInsensitiveLike
        isGreaterThan isGreaterThanOrEqual isLessThan isLessThanOrEqual isLike isNotEqual newScriptingObject
        objectSpecifier optionDescriptionsForBinding prepareForInterfaceBuilder removeValue replaceValue
        scriptingBegins scriptingContains scriptingEnds scriptingIsEqual scriptingProperties
        toManyRelationshipKeys toOneRelationshipKeys unbind valueClassForBinding
        add addTeardownBlock addUIInterruptionMonitor continueAfterFailure defaultMeasureOptions defaultMetrics
        defaultPerformanceMetrics defaultTestSuite executionTimeAllowance expectation fulfillment invocation
        invokeTest keyValueObservingExpectation measure measureMetrics name nestedWaiter record recordFailure
        removeUIInterruptionMonitor run runsForEachTargetApplicationUIConfiguration setUp setUpWithError
        startMeasuring stopMeasuring tearDown tearDownWithError testCaseCount testInvocations testRun
        testRunClass wait waitForExpectations waiter
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    static func isTaken(_ name: String) -> Bool { members.contains(name) || name.lowercased().contains("accessibility") }

    /// The name a file-scope `func`, `let` or `var` on this line declares, after its attributes and modifiers.
    static func fileScopeName(_ line: Substring) -> String? {
        guard let first = line.first, !first.isWhitespace else { return nil }
        let tokens = line.split(separator: " ")
        let modifiers: Set<Substring> = ["private", "fileprivate", "internal", "public", "nonisolated", "nonisolated(unsafe)"]
        guard let at = tokens.firstIndex(where: { ["func", "let", "var"].contains($0) }), at + 1 < tokens.count,
              tokens[..<at].allSatisfy({ $0.hasPrefix("@") || $0.hasSuffix(")") || modifiers.contains($0) })
        else { return nil }
        return String(tokens[at + 1].prefix { $0.isLetter || $0.isNumber || $0 == "_" })
    }

    func testTheLineReader() {
        XCTAssertEqual(Self.fileScopeName("func value<T: Sendable>(of task: Task<T, Error>,"), "value")
        XCTAssertEqual(Self.fileScopeName("@available(*, noasync) private func wait(_ x: Int) {"), "wait")
        XCTAssertEqual(Self.fileScopeName("nonisolated(unsafe) var name = 1"), "name")
        XCTAssertNil(Self.fileScopeName("    func value(of task: Int) {}"))   // a member: it is not hidden
        XCTAssertNil(Self.fileScopeName("extension Thing { func value() {} }"))
        XCTAssertTrue(Self.isTaken("value") && Self.isTaken("accessibilityLabel"))
        XCTAssertFalse(Self.isTaken("awaitedValue"))
    }

    func testNoFileScopeNameInTheTestsIsAnNSObjectOrXCTestCaseMember() throws {
        // ios/App/Tests/TestHelperNamesTests.swift -> ios
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        var declared: [String: String] = [:]   // name: where
        for dir in ["App/Tests", "RingCore/Tests"] {
            let root = ios.appendingPathComponent(dir)
            guard let files = FileManager.default.enumerator(atPath: root.path) else {
                throw XCTSkip("the test sources are not readable here: \(root.path)")
            }
            for case let file as String in files where file.hasSuffix(".swift") {
                let source = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
                for (index, line) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    if let name = Self.fileScopeName(line) { declared[name] = "\(dir)/\(file):\(index + 1)" }
                }
            }
        }
        XCTAssertNotNil(declared["awaitedValue"], "App/Tests was read")
        XCTAssertNotNil(declared["leb128"], "RingCore/Tests was read")
        let hidden = declared.filter { Self.isTaken($0.key) }.map { "\($0.value): \($0.key)" }.sorted()
        XCTAssertEqual(hidden, [], "inside a test class on Apple platforms, these names mean NSObject's or XCTestCase's member")
    }
}
