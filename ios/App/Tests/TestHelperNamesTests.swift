// On Apple platforms XCTestCase is an NSObject; on Linux it is not. Inside a test class, a member's base name
// (NSObject's `value(forKey:)`, XCTestCase's `wait(for:timeout:)`, `name`, ...) hides a file-scope function or
// constant of the same name, so a call that builds on Linux fails on the Mac. The first Mac build's 42 errors
// were the test helper `value(of:)`. This reads the test sources of both packages for such names.
// Linux also builds with names that iOS lacks: one declared under `#if os(Linux) || os(macOS)`, or `Process`, used
// outside such a region stops the build of Xcode's test target. App/Tests is read for those too.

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

    /// In files (name: text) of one target, the uses on iOS of a name that iOS lacks: Foundation's, or one declared under
    /// `#if os(Linux) || os(macOS)` as deep as that `#if` stands (not the members of a type declared there).
    /// Only that form (its terms in any order or repeated, after `#if` and a space) marks a region iOS leaves out;
    /// any other condition counts as built on iOS. An `#if` with no space after it (`#if(`) is not read, so its
    /// line is returned as a place too.
    static func missingOnIOS(_ files: [String: String]) -> [String] {
        var missing: Set = ["Process", "homeDirectoryForCurrentUser"]
        var onIOS: [(place: String, code: String)] = []
        var unread: [String] = []
        for (file, text) in files {
            var open: [(off: Bool, indent: Substring)] = []   // each open #if: whether iOS leaves its region out
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let indent = line.prefix { $0 == " " }, code = line.dropFirst(indent.count)
                if code.hasPrefix("#if"), !code.hasPrefix("#if ") {
                    unread.append("\(file):\(index + 1)")
                    open.append((false, indent))
                } else if code.hasPrefix("#if ") {
                    let terms = code.dropFirst(4).components(separatedBy: "//")[0].components(separatedBy: "||")
                    open.append((terms.allSatisfy { ["os(Linux)", "os(macOS)"].contains($0.trimmingCharacters(in: .whitespaces)) }, indent))
                } else if code.hasPrefix("#else") {   // and #elseif
                    open[open.count - 1].off = false
                } else if code.hasPrefix("#endif") {
                    open.removeLast()
                } else if let region = open.last(where: \.off) {
                    let declared = #"^([@\w()]+ )*(enum|struct|class|actor|protocol|typealias|func|let|var) \w+"#
                    if indent == region.indent, let found = code.range(of: declared, options: .regularExpression) {
                        missing.insert(String(code[found].split(separator: " ").last!))
                    }
                } else {
                    onIOS.append(("\(file):\(index + 1)", String(code)))
                }
            }
        }
        // Not in a comment, nor as a string of its own (the two names above).
        let use = #"^((?!(?<!:)//).)*(?<!")\b("# + missing.sorted().joined(separator: "|") + #")\b(?!")"#
        return (unread + onIOS.filter { $0.code.range(of: use, options: .regularExpression) != nil }.map(\.place)).sorted()
    }

    func testTheRegionReader() {
        let helpers = ["#if os(Linux) || os(macOS)", "enum Runner {", "    static let root = 1", "}", "#else", "let other = 1", "#endif"]
        let uses = ["let a = Runner.root", "// Runner", "let root = other   // Runner", "let b = \"https://a\" + Runner.name",
                    "final class C {", "    #if os(macOS)", "    private static let script = 1", "    #if DEBUG", "    let c = Runner.root",
                    "    #endif", "    #endif", "    let d = Self.script", "    let e = " + "Process" + "()", "}"]
        // N2: `#if(` is not read: its line is reported, and its `#endif` still closes it.
        let unspaced = ["#if(os(Linux) || os(macOS))", "enum Hidden {}", "#endif", "let h = 1"]
        XCTAssertEqual(Self.missingOnIOS(["A": helpers.joined(separator: "\n"), "B": uses.joined(separator: "\n"),
                                          "C": unspaced.joined(separator: "\n")]),
                       ["B:1", "B:12", "B:13", "B:4", "C:1"])
    }

    func testNoTestUsesANameThatIOSLacks() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: tests.path) else {
            throw XCTSkip("the test sources are not readable here: \(tests.path)")
        }
        var files: [String: String] = [:]
        for name in names where name.hasSuffix(".swift") {
            files[name] = try String(contentsOf: tests.appendingPathComponent(name), encoding: .utf8)
        }
        XCTAssertNotNil(files["ServerTestDoubles.swift"], "App/Tests was read")
        XCTAssertEqual(Self.missingOnIOS(files), [], "these lines do not build for iOS: Xcode's test target")
    }
}
