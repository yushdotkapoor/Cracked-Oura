// ios/project.yml against the table of design v3 G5 ("Project settings"), and its signing files. XcodeGen
// and Xcode are not available where these tests also run, so this checks the text of the files, not the
// generated project.

import Foundation
import XCTest

final class ProjectSettingsTests: XCTestCase {
    /// The lines of a file in ios/, trimmed, without blank lines and lines starting with `comment`.
    private func lines(of name: String, comment: String = "#") throws -> [String] {
        // ios/App/Tests/ProjectSettingsTests.swift -> ios/<name>
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(name)
        // Inside a test bundle on a phone the source tree is not there; the check belongs to the build host.
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw XCTSkip("\(name) is not readable here: \(url.path)")
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix(comment) && !$0.isEmpty }
    }

    private func projectLines() throws -> [String] { try lines(of: "project.yml") }

    func testSettingsOfTheDesign() throws {
        let lines = try projectLines()
        for expected in [
            "PRODUCT_BUNDLE_IDENTIFIER: $(CRACKED_OURA_BUNDLE_ID)",
            "PRODUCT_BUNDLE_IDENTIFIER: $(CRACKED_OURA_BUNDLE_ID).tests",
            "Debug: Signing.xcconfig",
            "Release: Signing.xcconfig",
            "CODE_SIGN_STYLE: Automatic",
            "iOS: \"17.0\"",
            "TARGETED_DEVICE_FAMILY: \"1\"",
            // Ruled for WP6a in place of the design's "5.10", which is not a Swift language mode.
            "SWIFT_VERSION: \"5.0\"",
            "SWIFT_STRICT_CONCURRENCY: complete",
            "NSBluetoothAlwaysUsageDescription: Reads your ring's recorded data.",
            "NSLocalNetworkUsageDescription: Connects to your own server on your home network.",
            "- bluetooth-central",
            "- fetch",
            "- org.crackedoura.ring.refresh",
            "- UTTypeIdentifier: org.crackedoura.ring-bundle",
            "- org.crackedoura.ring-bundle",
            "- ouraring",
            "- public.data",
            "CFBundleTypeRole: Viewer",
            "LSSupportsOpeningDocumentsInPlace: false",
            "path: RingCore",
            "- path: App/Sources",
            "- path: App/Tests",
        ] {
            XCTAssertTrue(lines.contains(expected), "project.yml lacks: \(expected)")
        }
        // One language mode for every target: no target sets another.
        XCTAssertEqual(lines.filter { $0.hasPrefix("SWIFT_VERSION") }, ["SWIFT_VERSION: \"5.0\""])
    }

    func testNothingTheDesignForbids() throws {
        let lines = try projectLines()
        // The team lives in the untracked Local.xcconfig; there are no entitlements; only two background modes.
        XCTAssertFalse(lines.contains { $0.hasPrefix("DEVELOPMENT_TEAM") })
        XCTAssertFalse(lines.contains { $0.lowercased().contains("entitlements:") })
        XCTAssertFalse(lines.contains { $0.contains("CODE_SIGN_IDENTITY") || $0.contains("PROVISIONING_PROFILE") })
        let modes = ["- audio", "- location", "- voip", "- remote-notification", "- processing",
                     "- bluetooth-peripheral", "- external-accessory"]
        XCTAssertFalse(lines.contains { modes.contains($0) })
        XCTAssertFalse(lines.contains { $0.contains("NSAllowsArbitraryLoads") })
    }

    /// One bundle id, from Signing.xcconfig, which the owner's untracked Local.xcconfig overrides; nothing in
    /// project.yml may set it (project settings beat a project's .xcconfig) or make one up (bundleIdPrefix).
    func testTheBundleIdAndTeamComeFromLocalXcconfig() throws {
        // Without quotes, a `"CRACKED_OURA_BUNDLE_ID":` key (or one in a `{ … }` map) reads as the key it is.
        let project = try projectLines().map { $0.filter { $0 != "\"" && $0 != "'" } }
        func sets(_ key: String) -> [String] {
            project.filter { $0.range(of: "\\b\(key)\\s*:", options: .regularExpression) != nil }
        }
        XCTAssertEqual(sets("bundleIdPrefix"), [])
        XCTAssertEqual(sets("CRACKED_OURA_BUNDLE_ID"), [])
        XCTAssertEqual(sets("DEVELOPMENT_TEAM"), [])
        XCTAssertEqual(sets("PRODUCT_BUNDLE_IDENTIFIER"), ["PRODUCT_BUNDLE_IDENTIFIER: $(CRACKED_OURA_BUNDLE_ID)",
                                                           "PRODUCT_BUNDLE_IDENTIFIER: $(CRACKED_OURA_BUNDLE_ID).tests"])
        // "Designed for iPhone" on a Mac or a Vision Pro builds with the iphoneos SDK: the guard would let the
        // live id through, onto that device.
        XCTAssertEqual(sets("SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD"), ["SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD: NO"])
        XCTAssertEqual(sets("SUPPORTS_XR_DESIGNED_FOR_IPHONE_IPAD"), ["SUPPORTS_XR_DESIGNED_FOR_IPHONE_IPAD: NO"])

        XCTAssertEqual(try lines(of: "Signing.xcconfig", comment: "//"),
                       ["CRACKED_OURA_BUNDLE_ID = org.crackedoura.ring", "#include? \"Local.xcconfig\""])
        XCTAssertTrue(try lines(of: ".gitignore").contains("Local.xcconfig"))
    }

    /// The iPhone guard, as it is: it refuses Signing.xcconfig's placeholder, and neither it nor anything else in
    /// project.yml prints the bundle id or the team, or has Xcode write the build's environment into the log.
    func testTheIPhoneGuard() throws {
        let project = try projectLines()
        let guardLines = [
            "- name: Refuse the placeholder bundle id on an iPhone",
            "basedOnDependencyAnalysis: false",
            "showEnvVars: false",
            "script: |",
            "if [ \"$PLATFORM_NAME\" = iphoneos ] && { [ -z \"$CRACKED_OURA_BUNDLE_ID\" ] || "
                + "[ \"$CRACKED_OURA_BUNDLE_ID\" = org.crackedoura.ring ]; }; then",
            "echo \"error: an iPhone build needs CRACKED_OURA_BUNDLE_ID in ios/Local.xcconfig (docs/mac-first-build.md)\"",
            "exit 1",
            "fi",
            "settings:",
        ]
        let at = try XCTUnwrap(project.firstIndex(of: guardLines[0]))
        XCTAssertEqual(Array(project[at...].prefix(guardLines.count)), guardLines)
        XCTAssertEqual(project.filter { $0.contains("showEnvVars") }, ["showEnvVars: false"])
        let printed = project.filter { line in
            ["$CRACKED_OURA_BUNDLE_ID", "${CRACKED_OURA_BUNDLE_ID", "$DEVELOPMENT_TEAM", "${DEVELOPMENT_TEAM",
             "$(DEVELOPMENT_TEAM)"].contains { line.contains($0) }
        }
        XCTAssertEqual(printed, [guardLines[4]])
    }
}
