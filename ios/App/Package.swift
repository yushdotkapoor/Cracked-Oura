// swift-tools-version:6.0
//
// The app's system adapters as a SwiftPM package, so that their logic builds and is tested with
// `swift build` / `swift test` on Linux as well as on the Mac. The iPhone app itself is the XcodeGen
// target of ios/project.yml, which compiles the same Sources/ and Tests/ folders; this manifest is not
// part of it. Settings mirror the app target (design v3 G5): Swift 5 language mode with complete
// strict-concurrency checking.

import PackageDescription

let settings: [SwiftSetting] = [.enableUpcomingFeature("StrictConcurrency")]

let package = Package(
    name: "OuraRing",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "OuraRing", targets: ["OuraRing"]),
    ],
    dependencies: [
        .package(path: "../RingCore"),
    ],
    targets: [
        // The app icon is the Xcode target's resource (project.yml), not this package's.
        .target(name: "OuraRing", dependencies: ["RingCore"], path: "Sources", exclude: ["Assets.xcassets"],
                swiftSettings: settings),
        .testTarget(name: "OuraRingTests", dependencies: ["OuraRing", "RingCore"], path: "Tests",
                    swiftSettings: settings),
    ],
    swiftLanguageModes: [.v5]
)
