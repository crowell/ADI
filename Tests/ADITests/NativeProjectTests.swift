import Foundation
import XCTest
@testable import ADI

final class NativeProjectTests: XCTestCase {
    private func fixture() throws -> (URL, URL) {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try files.removeItem(at: folder) }
        let source = ProcessInfo.processInfo.environment["ADI_SAMPLE"] ?? "/usr/bin/true"
        let binary = folder.appendingPathComponent("Sample binary")
        try files.copyItem(at: URL(fileURLWithPath: source), to: binary)
        return (binary, folder.appendingPathComponent("A project; copy.RPRJ"))
    }

    private func radare(_ binary: URL, _ commands: String) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = try RadareExecutable.locate(in: ProcessInfo.processInfo.environment)
        process.currentDirectoryURL = binary.deletingLastPathComponent()
        process.arguments = ["-Nq", "-e", "scr.color=0", "-e", "bin.relocs.apply=true", "-c", commands, binary.path]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return String(decoding: output, as: UTF8.self)
    }

    func testNativeSaveAndExternalChanges() async throws {
        let (binary, file) = try fixture()
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        let entry = try XCTUnwrap(info.function(at: info.entry)).address
        var edits = try Database(binary: binary)
        edits.names[entry] = "project_main"
        edits.comments[entry] = "saved by ADI"
        edits.breakpoints = [entry]
        edits.typeEdits = TypeEdits(declarations: ["struct SavedPair { int left; int right; };"])
        edits.setVariableNames([.init(storage: .parameter(0), name: "savedArg")], at: entry)
        let writer = try await engine.saveAs(file, edits: edits)
        defer { writer.close() }
        XCTAssertEqual(try Data(contentsOf: file).prefix(4), Data("RPRJ".utf8))
        let copy = binary.deletingLastPathComponent().appendingPathComponent("input.rprj")
        try FileManager.default.copyItem(at: file, to: copy)
        let output = try radare(binary, "prj load input.rprj;aflj;CCj;dbj;tsc SavedPair;afn external_main @ \(entry);CC- @ \(entry);CCu external @ \(entry);prj save changed.rprj")
        XCTAssertTrue(output.contains("project_main"))
        XCTAssertTrue(output.contains("saved by ADI"))
        XCTAssertTrue(output.contains("SavedPair"))
        let changed = binary.deletingLastPathComponent().appendingPathComponent("changed.rprj")
        let reader = R2Engine()
        defer { reader.close() }
        let result = try await reader.openDocument(changed)
        XCTAssertEqual(result.binary, binary)
        XCTAssertEqual(result.info.format, info.format)
        XCTAssertEqual(result.info.sections, info.sections)
        XCTAssertEqual(result.info.function(at: entry)?.name, "external_main")
        XCTAssertEqual(result.edits.comments[entry], "external")
        XCTAssertEqual(result.edits.variableNames, edits.variableNames)
        XCTAssertEqual(result.edits.breakpoints, [entry])
        XCTAssertTrue(result.warnings.isEmpty, "\(result.warnings)")
        let listing = try await reader.listing(at: entry)
        XCTAssertEqual(listing.first { $0.address == entry }?.comment, "external")
        var next = result.edits
        next.comments[entry] = "second edit"
        next.breakpoints = []
        try await reader.comment(at: entry, text: "second edit")
        try await reader.persist(next, to: changed)
        let reread = R2Engine()
        defer { reread.close() }
        let saved = try await reread.openDocument(changed)
        XCTAssertEqual(saved.edits.comments[entry], "second edit")
        XCTAssertEqual(saved.edits.breakpoints, [])
    }

    func testExternalProjectWithoutAutoanalysis() async throws {
        let (binary, _) = try fixture()
        _ = try radare(binary, "af-*;prj save external.rprj")
        let file = binary.deletingLastPathComponent().appendingPathComponent("external.rprj")
        let engine = R2Engine()
        defer { engine.close() }
        let result = try await engine.openDocument(file)
        XCTAssertEqual(result.binary, binary)
        XCTAssertTrue(result.info.functions.isEmpty)
        XCTAssertFalse(result.info.sections.isEmpty)
        try FileManager.default.removeItem(at: binary)
        XCTAssertThrowsError(try NativeProject(file))
    }

    @MainActor
    func testDesktopSaveAsAndAutosaveBothFormats() async throws {
        let (binary, project) = try fixture()
        let legacy = binary.appendingPathExtension("adi")
        #if os(macOS)
        let model = Workspace()
        defer { model.closeFile() }
        let info = try await model.engine.open(binary)
        model.binary = binary
        model.info = info
        model.database = try Database(binary: binary)
        model.address = info.entry
        model.dialogAddress = info.entry
        try await model.saveDocument(to: project)
        XCTAssertEqual(model.databaseURL, project)
        try await model.edit(.comment, text: "native comment")
        try await model.saveDocument(to: legacy)
        try await model.edit(.comment, text: "ADI comment")
        XCTAssertNil(model.failure)
        #else
        let model = LinuxWorkspace(desktopURL: binary.appendingPathExtension("json"))
        defer { model.close() }
        func waitForSave() async throws {
            for _ in 0..<500 where model.saving || model.opening != nil || model.loading {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(model.saving)
            XCTAssertEqual(model.error, "")
            XCTAssertEqual(model.editError, "")
        }
        model.open(binary)
        try await waitForSave()
        let info = try XCTUnwrap(model.info)
        model.saveAs()
        XCTAssertTrue(model.text.hasSuffix(".rprj"))
        model.text = project.path
        model.submit()
        try await waitForSave()
        XCTAssertEqual(model.document, project)
        for (edit, text) in [(LinuxWorkspace.Edit.comment, "native comment"), (.save, legacy.path), (.comment, "ADI comment")] {
            model.prompt(edit, text)
            model.submit()
            try await waitForSave()
        }
        #endif
        XCTAssertEqual(try Database.read(legacy).comments[info.entry], "ADI comment")
        let reader = R2Engine()
        defer { reader.close() }
        let opened = try await reader.openDocument(project)
        XCTAssertEqual(opened.edits.comments[info.entry], "native comment")
    }

    func testCorruptProjectCannotOverwriteInputOrBecomeBinary() async throws {
        let (binary, file) = try fixture()
        let initial = try Data(contentsOf: binary)
        for data in [Data(), Data("RPRJ".utf8), Data([82, 80, 82, 74, 6, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])] {
            try data.write(to: file)
            XCTAssertThrowsError(try NativeProject(file))
        }
        let engine = R2Engine()
        do {
            _ = try await engine.saveAs(binary, edits: Database(binary: binary))
            XCTFail("Overwriting the input should be refused.")
        } catch { }
        XCTAssertEqual(try Data(contentsOf: binary), initial)
    }
}
