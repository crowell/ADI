#if os(Linux)
import Foundation
import XCTest
@testable import ADI

final class LinuxEngineSmokeTests: XCTestCase {
    /// Build a native ELF on each architecture. A space in the path also
    /// exercises the argument handling in the Linux r2 subprocess.
    private func compileWordCount() throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("Word Count")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        compiler.arguments = ["clang", "-g", "-O0", root.appendingPathComponent("Examples/WordCount.c").path,
                              "-o", binary.path]
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0)
        return binary
    }

    func testELFDisassemblyAndDecompilerAgreeOnCallSites() async throws {
        let binary = try compileWordCount()
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        XCTAssertEqual(info.format, "ELF")
        XCTAssertEqual(info.bits, 64)
        XCTAssertTrue(info.hasDecompiler, "Install r2ghidra for the same radare2 installation as ADI.")
        let main = try XCTUnwrap(info.function(at: info.entry))
        XCTAssertEqual(main.displayName, "main")
        let helper = try XCTUnwrap(info.functions.first { $0.displayName == "analyze_text" })
        let graph = try await engine.graph(at: main.address)
        XCTAssertTrue(graph.contains { $0.jump != nil && $0.fail != nil })
        let listing = try await engine.listing(at: main.address)
        let calls = Set(graph.flatMap(\.instructions).filter { $0.target == helper.address }.map(\.address))
        XCTAssertFalse(calls.isEmpty)
        XCTAssertEqual(calls, Set(listing.filter { main.contains($0.address) && $0.target == helper.address }.map(\.address)))
        let references = try await engine.references(to: helper.address)
        XCTAssertTrue(calls.isSubset(of: references.map(\.address)))
        let strings = try await engine.strings()
        let help = try XCTUnwrap(strings.first { $0.name == "--help" })
        let bytes = try await engine.bytes(at: help.address, count: help.name.utf8.count)
        XCTAssertEqual(bytes, Array(help.name.utf8))
        let code = try await engine.decompile(at: main.address)
        XCTAssertTrue(code.code.contains("analyze_text"))
        XCTAssertTrue(code.code.contains("--help"))
        XCTAssertFalse(calls.isDisjoint(with: code.lineAddresses.values))
    }

    func testELFDatabaseReplaysEditsInFreshSession() async throws {
        let binary = try compileWordCount()
        let original = try Data(contentsOf: binary)
        var edits = try Database(binary: binary)
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        let helper = try XCTUnwrap(info.functions.first { $0.displayName == "analyze_text" })
        let strings = try await engine.strings()
        let help = try XCTUnwrap(strings.first { $0.name == "--help" })
        edits.names[helper.address] = "analyze_input"
        edits.comments[info.entry] = "Inspect command line"
        edits.stringNames = [help.address: "helpOption"]
        let document = binary.appendingPathExtension(Database.fileExtension)
        try edits.save(to: document)
        engine.close()

        let saved = try Database.open(document)
        XCTAssertEqual(saved.documentURL, document)
        XCTAssertEqual(saved.edits, edits)
        let fresh = R2Engine()
        defer { fresh.close() }
        let restored = try await fresh.open(saved.binary, restoring: saved.edits)
        XCTAssertEqual(restored.warnings, [])
        XCTAssertEqual(restored.info.function(at: helper.address)?.displayName, "analyze_input")
        XCTAssertEqual(restored.strings?.first { $0.address == help.address }?.label, "helpOption")
        let listing = try await fresh.listing(at: info.entry)
        XCTAssertEqual(listing.first { $0.address == info.entry }?.comment, "Inspect command line")
        XCTAssertEqual(try Data(contentsOf: binary), original)
    }

    @MainActor
    func testDesktopResumesWithoutOverridingSelectionsAndRespectsManualSave() async throws {
        let binary = try compileWordCount()
        let file = binary.deletingLastPathComponent().appending(path: "settings/desktop.json")
        func launch() async throws -> LinuxWorkspace {
            let workspace = LinuxWorkspace(desktopURL: file)
            workspace.open(binary)
            for _ in 0..<500 {
                if workspace.opening == nil && workspace.loadingViews.isEmpty {
                    XCTAssertTrue(workspace.active, workspace.error)
                    return workspace
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw TypeIssue("Timed out opening the sample.")
        }

        let first = try await launch()
        first.place(.view(.strings), at: .index(0))
        first.place(.view(.pseudo), at: .site(.right))
        first.place(.view(.hex), at: .site(.rightLower))
        first.place(.functions, at: .site(.floating))
        first.place(.output, at: .site(.floating))
        first.desktop.sizes = [.left: 215, .right: 375, .leftLower: 234, .rightLower: 165, .bottom: 153]
        first.desktop[window: nil] = Data([1, 2])
        first.desktop[window: .functions] = Data([3, 4])
        first.desktop[window: .output] = Data([5, 6])
        first.graph = false
        first.zoom = 1.3
        let arranged = first.desktop
        first.close() // close before the delayed autosave fires

        let second = try await launch()
        XCTAssertEqual(second.desktop, arranged)
        XCTAssertEqual(second.layout.primary, .strings)
        XCTAssertEqual(second.tab, .hex)
        XCTAssertFalse(second.bytes.isEmpty)
        XCTAssertNotNil(second.code)
        XCTAssertFalse(try XCTUnwrap(second.tables[.strings]).isEmpty)
        XCTAssertFalse(second.desktopSaved)
        second.hideOutput()
        second.saveDesktop()
        let pinned = second.desktop
        second.place(.functions, at: nil)
        second.restoreDesktop()
        XCTAssertEqual(second.desktop, pinned)
        second.place(.view(.pseudo), at: nil)
        second.close()

        let third = try await launch()
        XCTAssertTrue(third.desktopSaved)
        XCTAssertEqual(third.desktop, pinned)
        third.resetDesktop()
        third.close()
        let reset = LinuxWorkspace(desktopURL: file)
        XCTAssertFalse(reset.desktopSaved)
        XCTAssertEqual(reset.desktop, DesktopLayout(mainWindow: arranged.mainWindow))
        reset.close()
    }

    @MainActor
    func testDesktopSelectionAndDatabaseRoundTrip() async throws {
        let binary = try compileWordCount()
        let workspace = LinuxWorkspace()
        defer { workspace.close() }
        func waitForDesktop() async throws {
            for _ in 0..<500 {
                if workspace.opening == nil && workspace.loadingViews.isEmpty && !workspace.saving {
                    XCTAssertEqual(workspace.error, "")
                    XCTAssertEqual(workspace.editError, "")
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw TypeIssue("Timed out waiting for ADI to load the sample.")
        }

        workspace.open(binary)
        try await waitForDesktop()
        let entry = try XCTUnwrap(workspace.info?.entry)
        let helper = try XCTUnwrap(workspace.info?.functions.first { $0.displayName == "analyze_text" })
        XCTAssertFalse(workspace.blocks.isEmpty)
        workspace.display(.pseudo)
        try await waitForDesktop()
        let code = try XCTUnwrap(workspace.code)
        let call = try XCTUnwrap(code.functionReferences.values.joined().first { $0.name.contains("analyze_text") })
        let site = try XCTUnwrap(code.lineAddresses[call.line])
        workspace.select(PseudocodeSelection(function: call), at: site)
        workspace.rename()
        XCTAssertEqual(workspace.text, helper.displayName)
        workspace.dismiss()
        workspace.setType()
        await workspace.searchTask?.value
        guard case .prototype(let target) = workspace.edit else { return XCTFail("Expected a prototype editor") }
        XCTAssertEqual(target.address, helper.address)
        workspace.dismiss()

        let unknown = VariableReference(name: "unknown_call", line: 0, column: 0, address: nil, access: .read)
        workspace.select(PseudocodeSelection(function: unknown), at: site)
        workspace.rename()
        XCTAssertNil(workspace.edit, "An unresolved call must not rename its caller")
        workspace.display(.disassembly)
        workspace.place(.view(.strings), at: .site(.right))
        try await waitForDesktop()
        let help = try XCTUnwrap(workspace.tables[.strings]?.first { $0.name == "--help" })
        workspace.select(help.address, AssemblyToken(text: try XCTUnwrap(help.label), target: help.address), in: .strings)
        XCTAssertFalse(workspace.loading)
        XCTAssertEqual(workspace.loadingViews, [.disassembly])
        workspace.xrefs()
        await workspace.searchTask?.value
        XCTAssertTrue(workspace.hits.contains { workspace.info?.function(at: $0.address)?.address == entry })
        workspace.dismiss()
        workspace.place(.view(.strings), at: nil)
        try await waitForDesktop()

        // Write to an explicit document inside this test's private directory.
        let file = binary.appendingPathExtension("adi")
        workspace.prompt(.save, file.path)
        workspace.submit()
        try await waitForDesktop()
        workspace.select(help.address, AssemblyToken(text: "aHelp", target: help.address))
        workspace.rename()
        workspace.text = "helpOption"
        workspace.submit()
        try await waitForDesktop()
        workspace.open(file)
        try await waitForDesktop()
        XCTAssertEqual(workspace.stringTable?.first { $0.address == help.address }?.label, "helpOption")
        XCTAssertEqual(workspace.info?.function(at: entry)?.displayName, "main")
        workspace.follow(help.address)
        try await waitForDesktop()
        XCTAssertEqual(workspace.tab, .hex)
        XCTAssertEqual(workspace.bytes.dropFirst(Int(help.address - workspace.hexBase)).prefix(6), ArraySlice("--help".utf8))
        workspace.historyMove(false)
        try await waitForDesktop()
        XCTAssertEqual(workspace.tab, .disassembly)
    }
}
#endif
