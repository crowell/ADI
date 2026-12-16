// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "ADI",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "ADI"),
        .testTarget(name: "ADITests", dependencies: ["ADI"])
    ]
)
