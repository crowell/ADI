#if os(Windows)
import Foundation
import XCTest
@testable import ADI

final class WindowsSmokeTests: XCTestCase {
    /// The Windows build provides the sample. Work on a copy so the test also
    /// exercises spaces in Windows paths, without executing the input.
    @MainActor
    func testPEDesktopAndDatabaseRoundTrip() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("Word Count.exe")
        let document = binary.appendingPathExtension("adi")
        let desktop = directory.appending(path: "ADI/desktop.json")

        func waitForViews(_ model: LinuxWorkspace) async throws {
            for _ in 0..<1500 {
                if model.opening == nil && model.loadingViews.isEmpty && !model.saving {
                    XCTAssertEqual(model.error, "")
                    XCTAssertEqual(model.editError, "")
                    XCTAssertEqual(model.failedViews, [:])
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw TypeIssue("Timed out loading the PE sample.")
        }

        let first = LinuxWorkspace(desktopURL: desktop)
        defer { if !first.closing { first.close() } }
        let sample = try XCTUnwrap(first.sample, "Build Examples/WordCount.c and set ADI_SAMPLE to WordCount.exe.")
        try files.copyItem(at: sample, to: binary)
        first.open(binary)
        try await waitForViews(first)
        let info = try XCTUnwrap(first.info)
        XCTAssertEqual(info.format, "PE")
        XCTAssertEqual(info.bits, 64)
        XCTAssertFalse(first.blocks.isEmpty)
        if ProcessInfo.processInfo.environment["ADI_REQUIRE_DECOMPILER"] == "1" {
            XCTAssertTrue(info.decompilers.contains(.r2ghidra), "Missing r2ghidra for the selected radare2.exe")
        }
        if !info.decompilers.isEmpty {
            first.display(.pseudo)
            try await waitForViews(first)
            XCTAssertFalse(try XCTUnwrap(first.code).code.isEmpty)
            first.display(.disassembly)
            try await waitForViews(first)
        }

        first.prompt(.save, document.path)
        first.submit()
        try await waitForViews(first)
        XCTAssertEqual(first.document, document)
        first.prompt(.comment, "Windows entry")
        first.submit()
        try await waitForViews(first)
        first.place(.view(.strings), at: .site(.right))
        first.place(.functions, at: .site(.floating))
        first.desktop.sizes[.right] = 360
        try await waitForViews(first)
        let layout = first.desktop
        first.close()

        let second = LinuxWorkspace(desktopURL: desktop)
        defer { second.close() }
        second.open(document)
        try await waitForViews(second)
        XCTAssertEqual(second.desktop, layout)
        XCTAssertEqual(second.database?.comments[info.entry], "Windows entry")
        let help = try XCTUnwrap(second.tables[.strings]?.first { $0.name == "--help" })
        second.follow(help.address)
        try await waitForViews(second)
        XCTAssertEqual(second.tab, .hex)
        let offset = try XCTUnwrap(Int(exactly: help.address &- second.hexBase))
        XCTAssertEqual(Array(second.bytes.dropFirst(offset).prefix(6)), Array("--help".utf8))
        XCTAssertEqual(try Data(contentsOf: binary), try Data(contentsOf: sample))
    }
}
#endif
