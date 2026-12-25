// ios/project.yml against the table of design v3 G5 ("Project settings"), and its signing files. XcodeGen
// and Xcode are not available where these tests also run, so this checks the text of the files, not the
// generated project.

import Foundation
import XCTest

final class ProjectSettingsTests: XCTestCase {
    // ios/App/Tests/ProjectSettingsTests.swift -> ios/
    private static let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    /// The lines of a file in ios/, trimmed (or not), without blank lines and lines starting with `comment`.
    private func lines(of name: String, comment: String = "#", trimmed: Bool = true) throws -> [String] {
        let url = Self.ios.appendingPathComponent(name)
        // Inside a test bundle on a phone the source tree is not there; the check belongs to the build host.
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw XCTSkip("\(name) is not readable here: \(url.path)")
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n").map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix(comment) && !$0.allSatisfy(\.isWhitespace) }
            .map { trimmed ? $0.trimmingCharacters(in: .whitespaces) : $0 }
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
            "NSFaceIDUsageDescription: Checks that it is you before your dashboard is shown.",
            "NSHealthShareUsageDescription: Reads your daily steps and your workouts, and sends them to your own server.",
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
        // iPhone only, on each of the three targets: XcodeGen's iOS preset gives a target "1,2" over the project's
        // settings, and the iPad-capable app got Xcode's orientations warning on the first device build.
        let targets = try XCTUnwrap(lines.firstIndex(of: "targets:"))
        XCTAssertEqual(lines[targets...].filter { $0.hasPrefix("TARGETED_DEVICE_FAMILY") },
                       Array(repeating: "TARGETED_DEVICE_FAMILY: \"1\"", count: 3))
        XCTAssertFalse(lines[..<targets].contains { $0.hasPrefix("TARGETED_DEVICE_FAMILY") })
    }

    /// The app icon: the OuraRing target alone names AppIcon, and its one image is a 1024 opaque RGB PNG
    /// (an icon with alpha is refused at upload; iOS rounds the corners itself).
    func testTheAppIcon() throws {
        let lines = try projectLines()
        let targets = try XCTUnwrap(lines.firstIndex(of: "targets:"))
        let start = try XCTUnwrap(lines[targets...].firstIndex(of: "OuraRing:"))
        let end = try XCTUnwrap(lines[start...].firstIndex(of: "OuraRingJTest:"))
        XCTAssertTrue(lines[start ..< end].contains("ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon"))
        XCTAssertEqual(lines.filter { $0.hasPrefix("ASSETCATALOG_COMPILER_APPICON_NAME") }.count, 1)

        let set = Self.ios.appendingPathComponent("App/Sources/Assets.xcassets/AppIcon.appiconset")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: set.appendingPathComponent("Contents.json")))
        let images = try XCTUnwrap((json as? [String: Any])?["images"] as? [[String: String]])
        XCTAssertEqual(images, [["filename": "AppIcon.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"]])

        let png = try [UInt8](Data(contentsOf: set.appendingPathComponent("AppIcon.png")))
        XCTAssertEqual(Array(png.prefix(16)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13] + Array("IHDR".utf8))
        let be32 = { (i: Int) in png[i ..< i + 4].reduce(0) { $0 << 8 | Int($1) } }
        XCTAssertEqual([be32(16), be32(20)], [1024, 1024])
        XCTAssertEqual([png[24], png[25]], [8, 2], "bit depth 8, colour type 2 (RGB, no alpha)")
    }

    /// The J test build (WP-J): the live bundle id plus `.jtest`, the app's iPhone guard and "Designed for
    /// iPhone" settings, its own compile condition, RingCore's sources compiled in rather than the package, and
    /// of the app only the transport, the clock and the digest. No background mode.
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
            "PRODUCT_BUNDLE_IDENTIFIER: $(CRACKED_OURA_BUNDLE_ID).jtest",
            "SWIFT_ACTIVE_COMPILATION_CONDITIONS: \"$(inherited) RING_J_TEST\"",
            "TARGETED_DEVICE_FAMILY: \"1\"",
            "NSBluetoothAlwaysUsageDescription: Reads your ring's firmware, serial and status once, for a test.",
            "SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD: NO",
            "SUPPORTS_XR_DESIGNED_FOR_IPHONE_IPAD: NO",
            "path: App/JTest/Info.plist",
        ] {
            XCTAssertTrue(target.contains(expected), "the J target lacks: \(expected)")
        }
        let at = try XCTUnwrap(target.firstIndex(of: Self.iPhoneGuard[0]), "the J target has no iPhone guard")
        XCTAssertEqual(Array(target[at...].prefix(Self.iPhoneGuard.count)), Self.iPhoneGuard)
        // CRACKED_OURA_BUNDLE_ID and the team reach it as they reach the app: the project's one configFiles.
        XCTAssertEqual(lines.filter { $0.hasPrefix("configFiles") }, ["configFiles:"])
        XCTAssertLessThan(try XCTUnwrap(lines.firstIndex(of: "configFiles:")), try XCTUnwrap(lines.firstIndex(of: "targets:")))
        XCTAssertFalse(target.contains { $0.contains("NSFaceIDUsageDescription") }, "only the app asks for Face ID")
        XCTAssertFalse(target.contains { $0.contains("UIBackgroundModes") || $0.contains("BGTaskScheduler") })
        guard let scheme = lines.firstIndex(of: "OuraRing (J test):") else { return XCTFail("no J test scheme") }
        XCTAssertEqual(Array(lines[scheme...].prefix(6)),
                       ["OuraRing (J test):", "build:", "targets:", "OuraRingJTest: all", "run:", "config: Debug"])
        XCTAssertEqual(lines.filter { $0.contains("RING_J_TEST") }.count, 1, "only the J target sets the condition")
    }

    /// The J target compiles RingCore's sources and its page into one module, where a top-level name of RingCore,
    /// internal or public, hides the SwiftUI or UIKit name it repeats: RingCore's `enum Text` broke every `Text("…")`
    /// of the page on the first Mac build. So the page's code (without comments and strings) may use no RingCore
    /// name but the one it means.
    func testTheJTestPageUsesNoRingCoreNameByChance() throws {
        let core = Self.ios.appendingPathComponent("RingCore/Sources/RingCore")
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: core.path) else {
            throw XCTSkip("RingCore's sources are not readable here: \(core.path)")
        }
        // Every declaration at the start of a line, whatever #if it is in: the J build's top-level names and more.
        let declaration = try Regex(#"(?m)^(?:[@\w()]+[ \t]+)*?(?:enum|struct|class|actor|protocol|typealias|func|let|var)[ \t]+(\w+)"#)
        var declared: Set<String> = []
        for file in files where file.hasSuffix(".swift") {
            let text = try String(contentsOf: core.appendingPathComponent(file), encoding: .utf8)
            for match in text.matches(of: declaration) { declared.insert(String(match.output[1].substring ?? "")) }
        }
        XCTAssertTrue(declared.isSuperset(of: ["JTest", "Command", "littleEndian", "KEYED_PROBE_REPLY"]), "the scan misses declarations")
        let commentOrString = try Regex(#"//[^\n]*|"(?:\\.|[^"\\\n])*""#)
        let word = try Regex(#"\w+"#)
        let page = try String(contentsOf: Self.ios.appendingPathComponent("App/JTest/JTestApp.swift"), encoding: .utf8)
            .replacing(commentOrString, with: " ")
        let used = Set(page.matches(of: word).map { String(page[$0.range]) })
        XCTAssertEqual(used.intersection(declared), ["JTest"], "rename the RingCore declaration, or list a name the page means here")
    }

    func testNothingTheDesignForbids() throws {
        let lines = try projectLines()
        // The team lives in the untracked Local.xcconfig; only two background modes. One entitlement, on the app alone:
        // HealthKit (HEALTH-1). With a Keychain group the app's default group could change, and the ring's key be lost.
        XCTAssertFalse(lines.contains { $0.hasPrefix("DEVELOPMENT_TEAM") })
        let at = try XCTUnwrap(lines.firstIndex(of: "entitlements:"))
        XCTAssertEqual(Array(lines[at...].prefix(5)),
                       ["entitlements:", "path: App/OuraRing.entitlements", "properties:", "com.apple.developer.healthkit: true", "info:"])
        XCTAssertLessThan(at, try XCTUnwrap(lines.firstIndex(of: "OuraRingJTest:")))
        XCTAssertEqual(lines.filter { $0.lowercased().contains("entitlements") }.count, 2)
        XCTAssertEqual(lines.filter { $0.lowercased().contains("healthkit") }, ["com.apple.developer.healthkit: true"], "no background delivery")
        XCTAssertFalse(lines.contains { $0.contains("NSHealthUpdateUsageDescription") }, "the app writes nothing to Health")
        XCTAssertFalse(lines.contains { $0.contains("keychain-access-groups") })
        XCTAssertFalse(lines.contains { $0.contains("CODE_SIGN_IDENTITY") || $0.contains("PROVISIONING_PROFILE") })
        let modes = ["- audio", "- location", "- voip", "- remote-notification", "- processing",
                     "- bluetooth-peripheral", "- external-accessory"]
        XCTAssertFalse(lines.contains { modes.contains($0) })
    }

    /// ATS refused the server's private CA after the pinned delegate had accepted it (-9802): the app's Info.plist
    /// lets every load through, and the app alone holds https and the pin. Only that key, only on the app.
    func testTheAppTargetLetsThePinnedSessionPastATS() throws {
        // Untrimmed: the depth is the meaning (a key of the info properties, not of a dict inside them).
        let raw = try lines(of: "project.yml", trimmed: false)
        func indent(_ line: String) -> Int { line.prefix { $0 == " " }.count }
        let targets = try XCTUnwrap(raw.firstIndex(of: "targets:"))
        let app = try XCTUnwrap(raw[targets...].firstIndex(of: "  OuraRing:"))
        let end = try XCTUnwrap(raw[app...].firstIndex(of: "  OuraRingJTest:"))
        let info = try XCTUnwrap(raw[app ..< end].firstIndex(of: "    info:"))   // the entitlements have properties too
        let properties = try XCTUnwrap(raw[info ..< end].firstIndex(of: "      properties:"))
        let keys = raw[(properties + 1) ..< end].prefix { indent($0) > 6 }
        let ats = try XCTUnwrap(keys.firstIndex(of: "        NSAppTransportSecurity:"),
                                "the app's info properties lack NSAppTransportSecurity")
        XCTAssertEqual(raw[ats + 1], "          NSAllowsArbitraryLoads: true")
        XCTAssertLessThanOrEqual(indent(raw[ats + 2]), 8, "NSAllowsArbitraryLoads is NSAppTransportSecurity's one key")
        XCTAssertEqual(raw.filter { $0.contains("NSAppTransportSecurity") }, ["        NSAppTransportSecurity:"])
        XCTAssertEqual(raw.filter { $0.contains("NSAllows") }, ["          NSAllowsArbitraryLoads: true"],
                       "No other NSAllows* key: with one, iOS ignores NSAllowsArbitraryLoads and ATS refuses the private CA again (-9802).")
        XCTAssertFalse(raw.contains { $0.contains("NSExceptionDomains") || $0.contains("NSPinnedDomains") })
    }

    /// GEST-3: Shortcuts' return scheme, on the app only, named on its own: no bundle id, team or build setting.
    func testTheAppHasTheShortcutsReturnScheme() throws {
        let raw = try lines(of: "project.yml", trimmed: false)
        let targets = try XCTUnwrap(raw.firstIndex(of: "targets:"))
        let app = try XCTUnwrap(raw[targets...].firstIndex(of: "  OuraRing:"))
        let end = try XCTUnwrap(raw[app...].firstIndex(of: "  OuraRingJTest:"))
        let info = try XCTUnwrap(raw[app ..< end].firstIndex(of: "    info:"))   // the entitlements have properties too
        let properties = try XCTUnwrap(raw[info ..< end].firstIndex(of: "      properties:"))
        let types = try XCTUnwrap(raw[properties ..< end].firstIndex(of: "        CFBundleURLTypes:"))
        XCTAssertEqual(Array(raw[types ..< types + 4]), [
            "        CFBundleURLTypes:",
            "          - CFBundleURLName: org.crackedoura.shortcuts-return",
            "            CFBundleURLSchemes:",
            "              - crackedoura",   // GestureActions.returnScheme
        ])
        XCTAssertLessThanOrEqual(raw[types + 4].prefix { $0 == " " }.count, 8, "one scheme, one URL type")
        XCTAssertEqual(raw.filter { $0.contains("CFBundleURL") }.count, 3, "the app only")
        XCTAssertFalse(raw[types ..< types + 4].contains { $0.contains("$(") || $0.contains("BUNDLE_ID") || $0.contains("TEAM") })
    }

    /// v1 is dark only: the app's Info.plist says so, so the launch screen and the system's sheets are dark too. The
    /// J test build keeps the system's choice.
    func testTheAppIsDarkOnly() throws {
        let raw = try lines(of: "project.yml", trimmed: false)
        let targets = try XCTUnwrap(raw.firstIndex(of: "targets:"))
        let app = try XCTUnwrap(raw[targets...].firstIndex(of: "  OuraRing:"))
        let end = try XCTUnwrap(raw[app...].firstIndex(of: "  OuraRingJTest:"))
        let info = try XCTUnwrap(raw[app ..< end].firstIndex(of: "    info:"))   // the entitlements have properties too
        let properties = try XCTUnwrap(raw[info ..< end].firstIndex(of: "      properties:"))
        XCTAssertTrue(raw[properties ..< end].contains("        UIUserInterfaceStyle: Dark"))
        XCTAssertEqual(raw.filter { $0.contains("UIUserInterfaceStyle") }.count, 1, "the app only")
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
                                                           "PRODUCT_BUNDLE_IDENTIFIER: $(CRACKED_OURA_BUNDLE_ID).jtest",
                                                           "PRODUCT_BUNDLE_IDENTIFIER: $(CRACKED_OURA_BUNDLE_ID).tests"])
        // "Designed for iPhone" on a Mac or a Vision Pro builds with the iphoneos SDK: the guard would let the
        // live id through, onto that device. The app and the J build each say so.
        XCTAssertEqual(sets("SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD"), Array(repeating: "SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD: NO", count: 2))
        XCTAssertEqual(sets("SUPPORTS_XR_DESIGNED_FOR_IPHONE_IPAD"), Array(repeating: "SUPPORTS_XR_DESIGNED_FOR_IPHONE_IPAD: NO", count: 2))

        XCTAssertEqual(try lines(of: "Signing.xcconfig", comment: "//"),
                       ["CRACKED_OURA_BUNDLE_ID = org.crackedoura.ring", "#include? \"Local.xcconfig\""])
        XCTAssertTrue(try lines(of: ".gitignore").contains("Local.xcconfig"))
        // privacy-frontend-1: editor and backup copies, and the secret-bearing files, under any suffix.
        XCTAssertTrue(Set(try lines(of: ".gitignore")).isSuperset(of: ["Local.xcconfig*", ".Local.xcconfig*", "Local.env*",
                                                                       "*.ouraring*", "*.p12*", "*.tar.gpg*",
                                                                       // Emacs's autosave copy (review A-5).
                                                                       "\\#Local.xcconfig*", "\\#Local.env*"]))
    }

    /// The iPhone guard, as it is, on the app and (a copy) on the J build.
    private static let iPhoneGuard = [
        "- name: Refuse the placeholder bundle id on an iPhone",
        "basedOnDependencyAnalysis: false",
        "showEnvVars: false",
        "script: |",
        "if [ \"$PLATFORM_NAME\" = iphoneos ] && { [ -z \"$CRACKED_OURA_BUNDLE_ID\" ] || "
            + "[ \"$CRACKED_OURA_BUNDLE_ID\" = org.crackedoura.ring ]; }; then",
        "echo \"error: an iPhone build needs CRACKED_OURA_BUNDLE_ID in ios/Local.xcconfig (docs/setup.md)\"",
        "exit 1",
        "fi",
        "settings:",
    ]

    /// The iPhone guard, as it is: it refuses Signing.xcconfig's placeholder, and neither it nor anything else in
    /// project.yml prints the bundle id or the team, or has Xcode write the build's environment into the log.
    /// Two copies: the app's and the J build's (testTheJTestTarget checks which target holds the second).
    func testTheIPhoneGuard() throws {
        let project = try projectLines()
        let guardLines = Self.iPhoneGuard
        let starts = project.indices.filter { project[$0] == guardLines[0] }
        XCTAssertEqual(starts.count, 2)
        for at in starts { XCTAssertEqual(Array(project[at...].prefix(guardLines.count)), guardLines) }
        let printed = project.filter { line in
            ["$CRACKED_OURA_BUNDLE_ID", "${CRACKED_OURA_BUNDLE_ID", "$DEVELOPMENT_TEAM", "${DEVELOPMENT_TEAM",
             "$(DEVELOPMENT_TEAM)"].contains { line.contains($0) }
        }
        XCTAssertEqual(printed, [guardLines[4], guardLines[4]])
    }

    /// Unless told not to, Xcode writes a script phase's whole environment, team and bundle id included, into
    /// the build log (XcodeGen's showEnvVars defaults to true): every phase of every target says it must not.
    func testNoScriptPhaseWritesItsEnvironmentIntoTheLog() throws {
        let raw = try lines(of: "project.yml", trimmed: false)
        func indent(_ line: String) -> Int { line.prefix { $0 == " " }.count }
        var phases: [[String]] = []
        var outside: [String] = []
        var block: (indent: Int, items: Int?)?   // inside preBuildScripts, postCompileScripts, postBuildScripts
        for line in raw {
            let text = line.trimmingCharacters(in: .whitespaces).filter { $0 != "\"" && $0 != "'" }
            if let open = block, indent(line) <= open.indent { block = nil }
            if block == nil, let key = text.range(of: "^[A-Za-z]*[Ss]cripts\\s*:", options: .regularExpression) {
                block = (indent(line), nil)
                let rest = text[key.upperBound...].trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty { phases.append([rest]) }   // `postBuildScripts: [{ script: env }]`
            } else if let open = block {
                if text.hasPrefix("- "), open.items == nil || indent(line) == open.items {
                    block = (open.indent, indent(line))
                    phases.append([text])
                } else if !phases.isEmpty {
                    phases[phases.count - 1].append(text)
                }
            } else if text.range(of: "(^|[-{,\\s])script\\s*:", options: .regularExpression) != nil {
                outside.append(text)
            }
        }
        XCTAssertFalse(phases.isEmpty, "the iPhone guard is a script phase")
        let hidden = "showEnvVars\\s*:\\s*false"
        for phase in phases {
            XCTAssertTrue(phase.contains { $0.range(of: hidden, options: .regularExpression) != nil },
                          "a script phase without showEnvVars: false: \(phase.first ?? "")")
        }
        XCTAssertEqual(outside, [], "a script outside preBuildScripts, postCompileScripts and postBuildScripts")
    }
}
