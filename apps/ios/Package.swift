// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CommunicationSpike",
    platforms: [.macOS(.v13), .iOS(.v17)],
    targets: [
        .target(name: "SpikeCore"),
        .testTarget(name: "SpikeCoreTests", dependencies: ["SpikeCore"]),
    ]
)
