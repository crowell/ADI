import Foundation
import XCTest
@testable import ADI

extension NativeProjectTests {
    func testExternalStructChangesSurviveAnUnrelatedTypeEdit() async throws {
        let (binary, _) = try fixture()
        let folder = binary.deletingLastPathComponent()
        let engine = R2Engine()
        defer { engine.close(waitForExit: true) }
        _ = try await engine.open(binary)
        var db = try Database(binary: binary)
        db.typeEdits = TypeEdits(declarations: [
            "struct SavedPair { int left; int right; };",
            "struct Removed { int obsolete; };"
        ])
        let writer = try await engine.saveAs(folder.appendingPathComponent("original.rprj"), edits: db)
        defer { writer.close(waitForExit: true) }
        _ = try radare(binary, #"prj load original.rprj;t- Removed;t- SavedPair;"td struct SavedPair { int left; int total; };";prj save external.rprj"#)

        let reader = R2Engine()
        defer { reader.close(waitForExit: true) }
        let file = folder.appendingPathComponent("external.rprj")
        var opened = try await reader.openDocument(file)
        var types = try XCTUnwrap(opened.edits.typeEdits)
        XCTAssertEqual(types.localNames, ["SavedPair"])
        let key = MemberKey(owner: "SavedPair", name: "total")
        let type = try await reader.memberType(for: key)
        XCTAssertEqual(type, "int")
        types.declarations.append("struct Separate { int a; };")
        try await reader.setLocalTypes(types.declarations)
        opened.edits.typeEdits = types
        try await reader.persist(opened.edits, to: file)

        let output = try radare(binary, "prj load external.rprj;tsc SavedPair;tsc Separate;tsc Removed")
        XCTAssertTrue(output.contains("int total;"), output)
        XCTAssertFalse(output.contains("int right;"), output)
        XCTAssertTrue(output.contains("struct Separate"), output)
        XCTAssertFalse(output.contains("struct Removed"), output)
    }
}

#if os(macOS)
extension DecompilerTypesTests {
    func testNativeStackTypeRetainsAssemblyBindingAndDependency() async throws {
        let binary = try compileSample()
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        try XCTSkipUnless(info.arch == "arm64")
        let function = try XCTUnwrap(info.functions.first { $0.name == "dbg.count_words" })
        let code = try await engine.decompile(at: function.address)
        let targets = try await engine.typeTargets(at: function.address)
        let local = try XCTUnwrap(targets.first { code.code.contains("dbg.count_char(&\($0.name),") })
        guard case .stack(let offset) = local.storage else { return XCTFail("Expected stack storage") }
        let edit = StackTypeEdit(function: function.address, name: local.name, offset: offset, type: "Stats")
        var db = try Database(binary: binary)
        db.typeEdits = TypeEdits(declarations: ["struct Stats { unsigned terms; unsigned letters; unsigned numeric; };"],
                                 stackTypes: [edit])
        let file = binary.appendingPathExtension("rprj")
        let writer = try await engine.saveAs(file, edits: db)
        defer { writer.close() }
        let reader = R2Engine()
        defer { reader.close() }
        let opened = try await reader.openDocument(file)
        XCTAssertTrue(opened.warnings.isEmpty, "\(opened.warnings)")
        let listing = try await reader.listing(at: function.address)
        XCTAssertTrue(listing.contains { $0.opcode.contains("[totals.numeric]") })
        do {
            try await reader.setLocalTypes([])
            XCTFail("Removed a struct still used by a stack variable")
        } catch is TypeIssue {}
    }
}
#endif
