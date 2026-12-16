// swift-tools-version: 5.10
import PackageDescription

#if os(Linux) || os(Windows)
// Keep Darwin builds on Apple's SwiftUI. The Qt desktop uses Swift 6.2.
#if os(Windows)
let qtRevision = "f08c4131ef9ece2cbf952d4f7e1ce68be8b8afb2"
let digestProvider: Target = .target(name: "CWindowsCrypto", linkerSettings: [.linkedLibrary("bcrypt")])
#else
let qtRevision = "52c2c573b30c894671eb238b911fa8185c931f22"
let digestProvider: Target = .systemLibrary(name: "COpenSSL", pkgConfig: "libcrypto", providers: [.apt(["libssl-dev"])])
#endif
let dependencies: [Package.Dependency] = [
    .package(url: "https://github.com/crowell/QtSwiftUI.git", revision: qtRevision)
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
    digestProvider,
    .executableTarget(name: "ADI", dependencies: [
        .product(name: "SwiftUI", package: "QtSwiftUI"), .target(name: digestProvider.name)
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
