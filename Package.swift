// swift-tools-version: 5.10
import PackageDescription

#if os(Linux)
// Keep Darwin builds entirely on the Apple SDK. QtSwiftUI and the Qt bridge
// are Linux dependencies, and SwiftPM builds them with a Swift 6.2 toolchain.
let dependencies: [Package.Dependency] = [
    .package(url: "https://github.com/crowell/QtSwiftUI.git",
             revision: "52c2c573b30c894671eb238b911fa8185c931f22")
]
let macUI = [
    "ADIApp", "About", "Actions", "AnalysisSheet", "CodeListing", "CodeStyle", "CodeViews",
    "DebugControls", "DebugInspector", "DockViews", "Docking", "GraphView", "HexInspector",
    "MainView", "Panes", "StructTypeSheet", "SymbolBrowser", "Toolbar", "TypeBrowser", "TypeEditor", "Workspace"
].map { $0 + ".swift" }
let macTests = [
    "About", "BrandMigration", "Code", "DebugInspector", "DecompilerTypes", "Docking", "Engine", "FrameTypes",
    "GraphToken", "MemberReference", "RegisterPointer", "RegisterType", "StackNames", "TemporaryTypes",
    "TypeEditing", "Workspace"
].map { $0 + "Tests.swift" }
let targets: [Target] = [
    .systemLibrary(name: "COpenSSL", pkgConfig: "libcrypto", providers: [.apt(["libssl-dev"])]),
    .executableTarget(name: "ADI", dependencies: [
        .product(name: "SwiftUI", package: "QtSwiftUI"), "COpenSSL"
    ], exclude: macUI),
    .testTarget(name: "ADITests", dependencies: ["ADI"], exclude: macTests)
]
#else
let dependencies: [Package.Dependency] = []
let targets: [Target] = [
    .executableTarget(name: "ADI", exclude: ["Linux"]),
    .testTarget(name: "ADITests", dependencies: ["ADI"], exclude: ["Linux"])
]
#endif

let package = Package(name: "ADI", platforms: [.macOS(.v14)], dependencies: dependencies, targets: targets)
