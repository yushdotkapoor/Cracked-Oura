// swift-tools-version:6.0
//
// RingCore: the pure logic of the ring bridge (design v3 G4, amendment 3 C3-G4).
// It imports Foundation only and has no dependencies; everything that touches the system is injected
// through the protocols in Protocols.swift. It builds and tests on Linux as well as on the Mac.

import PackageDescription

let package = Package(
    name: "RingCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "RingCore", targets: ["RingCore"]),
    ],
    targets: [
        .target(name: "RingCore"),
        .testTarget(name: "RingCoreTests", dependencies: ["RingCore"]),
    ]
)
