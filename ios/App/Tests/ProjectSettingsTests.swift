// ios/project.yml against the table of design v3 G5 ("Project settings"). XcodeGen and Xcode are not
// available where these tests also run, so this checks the text of the file, not the generated project.

import Foundation
import XCTest

final class ProjectSettingsTests: XCTestCase {
    private func projectLines() throws -> [String] {
        // ios/App/Tests/ProjectSettingsTests.swift -> ios/project.yml
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("project.yml")
        // Inside a test bundle on a phone the source tree is not there; the check belongs to the build host.
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw XCTSkip("project.yml is not readable here: \(url.path)")
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("#") && !$0.isEmpty }
    }

    func testSettingsOfTheDesign() throws {
        let lines = try projectLines()
        for expected in [
            "PRODUCT_BUNDLE_IDENTIFIER: org.crackedoura.ring",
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

    /// The J test build (WP-J): its own bundle id and compile condition, RingCore's sources compiled in rather
    /// than the package, and of the app only the transport, the clock and the digest. No background mode.
    func testTheJTestTarget() throws {
        let lines = try projectLines()
        guard let start = lines.firstIndex(of: "OuraRingJTest:"), let end = lines[start...].firstIndex(of: "OuraRingTests:") else {
            return XCTFail("project.yml has no OuraRingJTest target before OuraRingTests")
        }
        let target = Array(lines[start ..< end])
        XCTAssertEqual(target.filter { $0.hasPrefix("- path:") || $0.hasPrefix("- package:") || $0.hasPrefix("- target:") }, [
            "- path: RingCore/Sources/RingCore",
            "- path: App/Sources/BLETransport.swift",
            "- path: App/Sources/SystemClock.swift",
            "- path: App/Sources/CryptoKitDigest.swift",
            "- path: App/JTest/JTestApp.swift",
        ])
        for expected in [
            "PRODUCT_BUNDLE_IDENTIFIER: org.crackedoura.ring.jtest",
            "SWIFT_ACTIVE_COMPILATION_CONDITIONS: \"$(inherited) RING_J_TEST\"",
            "path: App/JTest/Info.plist",
        ] {
            XCTAssertTrue(target.contains(expected), "the J target lacks: \(expected)")
        }
        XCTAssertFalse(target.contains { $0.contains("UIBackgroundModes") || $0.contains("BGTaskScheduler") })
        guard let scheme = lines.firstIndex(of: "OuraRing (J test):") else { return XCTFail("no J test scheme") }
        XCTAssertEqual(Array(lines[scheme...].prefix(6)),
                       ["OuraRing (J test):", "build:", "targets:", "OuraRingJTest: all", "run:", "config: Debug"])
        XCTAssertEqual(lines.filter { $0.contains("RING_J_TEST") }.count, 1, "only the J target sets the condition")
    }

    func testNothingTheDesignForbids() throws {
        let lines = try projectLines()
        // The team is passed on the xcodebuild command line; there are no entitlements; only two background modes.
        XCTAssertFalse(lines.contains { $0.hasPrefix("DEVELOPMENT_TEAM") })
        XCTAssertFalse(lines.contains { $0.lowercased().contains("entitlements:") })
        XCTAssertFalse(lines.contains { $0.contains("CODE_SIGN_IDENTITY") || $0.contains("PROVISIONING_PROFILE") })
        let modes = ["- audio", "- location", "- voip", "- remote-notification", "- processing",
                     "- bluetooth-peripheral", "- external-accessory"]
        XCTAssertFalse(lines.contains { modes.contains($0) })
        XCTAssertFalse(lines.contains { $0.contains("NSAllowsArbitraryLoads") })
    }
}
