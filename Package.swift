// swift-tools-version: 5.9
import PackageDescription

// CI exercises the file and format contracts without simulated camera hardware.
let package = Package(
    name: "PureRAWCore",
    platforms: [.macOS(.v13), .iOS(.v16)],
    targets: [
        .target(name: "PureRAWCore", path: "Core", resources: [.process("G4Assets"), .process("G5Assets")]),
        .testTarget(name: "PureRAWCoreTests", dependencies: ["PureRAWCore"], path: "Tests")
    ]
)
