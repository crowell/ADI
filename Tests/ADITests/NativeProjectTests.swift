import Foundation
import XCTest
@testable import ADI

final class NativeProjectTests: XCTestCase {
    func fixture() throws -> (URL, URL) {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try files.removeItem(at: folder) }
        let source = ProcessInfo.processInfo.environment["ADI_SAMPLE"] ?? "/usr/bin/true"
        let binary = folder.appendingPathComponent("Sample binary")
        try files.copyItem(at: URL(fileURLWithPath: source), to: binary)
        return (binary, folder.appendingPathComponent("A project; copy.RPRJ"))
    }

    func radare(_ binary: URL, _ commands: String) throws -> String {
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

    func testLargeAnnotationsSurviveExportReopenAndAutosave() async throws {
        let (binary, file) = try fixture()
        let engine = R2Engine()
        defer { engine.close(waitForExit: true) }
        let info = try await engine.open(binary)
        var edits = try Database(binary: binary)
        for i in 0..<800 { edits.comments[info.entry + UInt64(i)] = "note \(i)" }
        let writer = try await engine.saveAs(file, edits: edits)
        defer { writer.close(waitForExit: true) }
        let reader = R2Engine()
        defer { reader.close(waitForExit: true) }
        let reopened = try await reader.openDocument(file)
        XCTAssertEqual(reopened.edits.comments[info.entry + 799], "note 799")
        let copy = binary.deletingLastPathComponent().appendingPathComponent("copy.rprj")
        try await reader.persist(reopened.edits, to: copy)
        let saved = try radare(binary, "prj load copy.rprj;tk adi.annotations.v1")
        XCTAssertTrue(saved.contains("parts."), saved)
        let annotations = try ProjectAnnotations.read { query in
            try radare(binary, "prj load copy.rprj;\(query)").trimmingCharacters(in: .newlines)
        }
        XCTAssertTrue(try XCTUnwrap(annotations).commented.isSuperset(of: edits.comments.keys))
    }

    func testAnnotationPartsAreVerifiedAndRemovedWhenShrinking() throws {
        var keys = [String: String]()
        func query(_ command: String) -> String {
            XCTAssertLessThan(command.utf8.count, 4094)
            let parts = command.dropFirst(3).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(parts[0])
            if parts.count == 2 { keys[key] = parts[1].isEmpty ? nil : String(parts[1]) }
            return keys[key] ?? ""
        }
        let (binary, _) = try fixture()
        var edits = try Database(binary: binary)
        for i in 0..<2_000 { edits.comments[UInt64(i)] = "ok" }
        try ProjectAnnotations(edits).write(using: query)
        let key = ProjectAnnotations.key
        XCTAssertGreaterThan(keys.count, 2)
        keys[key + ".1"] = keys[key + ".0"]
        XCTAssertThrowsError(try ProjectAnnotations.read(using: query))
        keys[key + ".0"] = nil
        XCTAssertThrowsError(try ProjectAnnotations.read(using: query))
        edits.comments = [:]
        try ProjectAnnotations(edits).write(using: query)
        XCTAssertEqual(Array(keys.keys), [key])
        XCTAssertEqual(try ProjectAnnotations.read(using: query)?.commented, [])
    }

    func testNativeBreakpointActionSurvivesAnUnrelatedEdit() async throws {
        let (binary, _) = try fixture()
        let file = binary.deletingLastPathComponent().appendingPathComponent("bp.rprj")
        _ = try radare(binary, "db entry0;dbc entry0 ?e review-marker;prj save bp.rprj")
        let snapshot = try NativeProject(file)
        let site = try XCTUnwrap(snapshot.actions.keys.first)
        let marker = Data("?e review-marker".utf8)
        XCTAssertEqual(snapshot.actions[site]?.command, marker)
        let input = file.deletingLastPathComponent().appendingPathComponent("staged.rprj")
        try snapshot.sessionData.write(to: input)
        XCTAssertTrue(try NativeProject(input).actions.isEmpty)

        let engine = R2Engine()
        defer { engine.close(waitForExit: true) }
        var opened = try await engine.openDocument(file)
        try await engine.comment(at: site, text: "unrelated comment")
        opened.edits.comments[site] = "unrelated comment"
        try await engine.persist(opened.edits, to: file)
        let result = try radare(binary, "prj load bp.rprj;dbj;CCj")
        XCTAssertTrue(result.contains("review-marker"), result)
        XCTAssertTrue(result.contains("unrelated comment"), result)
        // Deleting and re-adding a breakpoint must not revive an old action.
        opened.edits.breakpoints = []
        try await engine.persist(opened.edits, to: file)
        opened.edits.breakpoints = [site]
        try await engine.persist(opened.edits, to: file)
        XCTAssertTrue(try NativeProject(file).actions.isEmpty)
    }

    func testNativeSaveAndExternalChanges() async throws {
        let (binary, file) = try fixture()
        let engine = R2Engine()
        defer { engine.close(waitForExit: true) }
        let info = try await engine.open(binary)
        let entry = try XCTUnwrap(info.function(at: info.entry)).address
        var edits = try Database(binary: binary)
        edits.names[entry] = "project_main"
        edits.comments[entry] = "saved by ADI"
        edits.breakpoints = [entry]
        edits.typeEdits = TypeEdits(declarations: ["struct SavedPair { int left; int right; };"])
        edits.setVariableNames([.init(storage: .parameter(0), name: "savedArg")], at: entry)
        let writer = try await engine.saveAs(file, edits: edits)
        defer { writer.close(waitForExit: true) }
        XCTAssertEqual(try Data(contentsOf: file).prefix(4), Data("RPRJ".utf8))
        let copy = binary.deletingLastPathComponent().appendingPathComponent("input.rprj")
        try FileManager.default.copyItem(at: file, to: copy)
        let output = try radare(binary, "prj load input.rprj;aflj;CCj;dbj;tsc SavedPair;afn external_main @ \(entry);CC- @ \(entry);CCu external @ \(entry);prj save changed.rprj")
        XCTAssertTrue(output.contains("project_main"))
        XCTAssertTrue(output.contains("saved by ADI"))
        XCTAssertTrue(output.contains("SavedPair"))
        let changed = binary.deletingLastPathComponent().appendingPathComponent("changed.rprj")
        let reader = R2Engine()
        defer { reader.close(waitForExit: true) }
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
        defer { reread.close(waitForExit: true) }
        let saved = try await reread.openDocument(changed)
        XCTAssertEqual(saved.edits.comments[entry], "second edit")
        XCTAssertEqual(saved.edits.breakpoints, [])
    }

    func testExternalProjectWithoutAutoanalysis() async throws {
        let (binary, _) = try fixture()
        _ = try radare(binary, "af-*;prj save external.rprj")
        let file = binary.deletingLastPathComponent().appendingPathComponent("external.rprj")
        do {
            let engine = R2Engine()
            defer { engine.close(waitForExit: true) }
            let result = try await engine.openDocument(file)
            XCTAssertEqual(result.binary, binary)
            XCTAssertTrue(result.info.functions.isEmpty)
            XCTAssertFalse(result.info.sections.isEmpty)
        }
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
        defer {
            model.engine.close(waitForExit: true)
            model.close()
        }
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
        defer { reader.close(waitForExit: true) }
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
