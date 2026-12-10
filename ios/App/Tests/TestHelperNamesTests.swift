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
        index
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    static func isTaken(_ name: String) -> Bool { members.contains(name) || name.lowercased().contains("accessibility") }

    /// The names a file-scope `func`, `let` or `var` on this line declares (`let (a, b)` declares two), after
    /// its attributes (`@available(macOS 10.15, *)`) and modifiers.
    static func fileScopeNames(_ line: Substring) -> [String] {
        guard let first = line.first, !first.isWhitespace else { return [] }
        var rest = line
        while rest.first == "@" {   // an attribute, with its arguments, which may hold spaces
            var depth = 0
            let end = rest.firstIndex { character in
                if character == "(" { depth += 1 } else if character == ")" { depth -= 1 }
                return depth == 0 && character.isWhitespace
            } ?? rest.endIndex
            rest = rest[end...].drop { $0.isWhitespace }
        }
        let tokens = rest.split(separator: " ")
        let modifiers: Set<Substring> = ["private", "fileprivate", "internal", "package", "public", "nonisolated",
                                         "nonisolated(unsafe)"]
        guard let at = tokens.firstIndex(where: { ["func", "let", "var"].contains($0) }), at + 1 < tokens.count,
              tokens[..<at].allSatisfy({ modifiers.contains($0) || $0.hasSuffix("(set)") })
        else { return [] }
        let names = tokens[at + 1].hasPrefix("(")
            ? rest[tokens[at + 1].startIndex...].dropFirst().prefix { $0 != ")" }.split(separator: ",")
            : [tokens[at + 1]]
        return names.map { String($0.drop { $0.isWhitespace }.prefix { $0.isLetter || $0.isNumber || $0 == "_" }) }
            .filter { !$0.isEmpty }
    }

    func testTheLineReader() {
        XCTAssertEqual(Self.fileScopeNames("func value<T: Sendable>(of task: Task<T, Error>,"), ["value"])
        XCTAssertEqual(Self.fileScopeNames("@available(*, noasync) private func wait(_ x: Int) {"), ["wait"])
        XCTAssertEqual(Self.fileScopeNames("@available(macOS 10.15, *) func name() {}"), ["name"])
        XCTAssertEqual(Self.fileScopeNames("@MainActor @available(iOS 17, *) package func copy() {}"), ["copy"])
        XCTAssertEqual(Self.fileScopeNames("nonisolated(unsafe) var name = 1"), ["name"])
        XCTAssertEqual(Self.fileScopeNames("private(set) var index = 0"), ["index"])
        XCTAssertEqual(Self.fileScopeNames("let (description, _, other) = (1, 2, 3)"), ["description", "_", "other"])
        XCTAssertEqual(Self.fileScopeNames("@MainActor"), [])
        XCTAssertEqual(Self.fileScopeNames("    func value(of task: Int) {}"), [])   // a member: it is not hidden
        XCTAssertEqual(Self.fileScopeNames("extension Thing { func value() {} }"), [])
        XCTAssertTrue(Self.isTaken("value") && Self.isTaken("index") && Self.isTaken("accessibilityLabel"))
        XCTAssertFalse(Self.isTaken("awaitedValue"))
    }

    func testNoFileScopeNameInTheTestsIsAnNSObjectOrXCTestCaseMember() throws {
        // ios/App/Tests/TestHelperNamesTests.swift -> ios
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        var declared: [String: String] = [:]   // name: where
        for dir in ["App/Tests", "RingCore/Tests"] {
            let root = ios.appendingPathComponent(dir)
            // On a phone or simulator the sources are not there (an enumerator of a missing path is not nil).
            guard FileManager.default.isReadableFile(atPath: root.path),
                  let files = FileManager.default.enumerator(atPath: root.path) else {
                throw XCTSkip("the test sources are not readable here: \(root.path)")
            }
            for case let file as String in files where file.hasSuffix(".swift") {
                let source = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
                for (index, line) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    for name in Self.fileScopeNames(line) { declared[name] = "\(dir)/\(file):\(index + 1)" }
                }
            }
        }
        XCTAssertNotNil(declared["awaitedValue"], "App/Tests was read")
        XCTAssertNotNil(declared["leb128"], "RingCore/Tests was read")
        let hidden = declared.filter { Self.isTaken($0.key) }.map { "\($0.value): \($0.key)" }.sorted()
        XCTAssertEqual(hidden, [], "inside a test class on Apple platforms, these names mean NSObject's or XCTestCase's member")
    }
}
