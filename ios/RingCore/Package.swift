// swift-tools-version:6.0
//
// RingCore: the pure logic of the ring bridge (design v3 G4, amendment 3 C3-G4).
// It imports Foundation only and has no dependencies; everything that touches the system is injected
// through the protocols in Protocols.swift. It builds and tests on Linux as well as on the Mac.

import PackageDescription

// `RING_J_TEST=1 swift test` builds the J test configuration (design v3 J; docs/dev/ring-device-tests.md): RingCore
// with the compile condition RING_J_TEST, which leaves out PairingFlow, DrainEngine and every command outside
// the J set, and only the J tests. The Xcode scheme "OuraRing (J test)" sets the same condition (ios/project.yml).
// Use its own build directory (`--scratch-path .build-jtest`) so that the two configurations never mix.
let jTest = Context.environment["RING_J_TEST"] == "1"
let core: [SwiftSetting] = jTest ? [.define("RING_J_TEST")] : []

let package = Package(
    name: "RingCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "RingCore", targets: ["RingCore"]),
    ],
    targets: [
        .target(name: "RingCore", swiftSettings: core),
        jTest
            ? .testTarget(name: "RingCoreJTests", dependencies: ["RingCore"], swiftSettings: core)
            : .testTarget(name: "RingCoreTests", dependencies: ["RingCore"]),
    ]
)
