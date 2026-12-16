import Foundation
import XCTest
@testable import ADI

final class DecompilerTypesTests: XCTestCase {
    private let stats = "struct Stats { unsigned int terms; unsigned int alphabetic; unsigned int numeric; };"

    func testMemberClickAndGeneratedStackName() {
        let code = "/* 🧩 */ totals->alphabetic = value.terms;"
        for (token, expected) in [("totals", "totals"), ("alphabetic", "totals"), ("terms", "value")] {
            let index = (code as NSString).range(of: token).location
            XCTAssertEqual(PseudocodeMapping.variable(at: index, in: code, names: ["totals", "value"]), expected)
        }
        XCTAssertNil(PseudocodeMapping.variable(at: 0, in: code, names: ["totals"]))
        let edit = StackTypeEdit(function: 100, name: "CStack_38", offset: -56, type: "Stats")
        let renamed = TypeTarget(name: "SStack_38", type: "Stats", storage: .stack(-56))
        XCTAssertTrue(edit.matchesStorage(renamed, restoring: true))
        XCTAssertFalse(edit.matchesStorage(renamed, restoring: false))
        XCTAssertFalse(edit.matchesStorage(TypeTarget(name: "value", type: "Stats", storage: .stack(-56)), restoring: true))
    }

    private func compileSample() throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("WordCount")
        let clang = Process()
        clang.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        clang.arguments = ["clang", "-g", "-O0", "-o", binary.path, root.appendingPathComponent("Examples/WordCount.c").path]
        try clang.run()
        clang.waitUntilExit()
        XCTAssertEqual(clang.terminationStatus, 0)
        return binary
    }

    private func reopen(_ binary: URL, edits: TypeEdits) async throws -> R2Engine {
        var database = try Database(binary: binary)
        database.typeEdits = edits
        let url = binary.appendingPathExtension("adi")
        try database.save(to: url)
        let (program, saved) = try Database.load(url)
        let restored = try XCTUnwrap(saved.typeEdits)
        XCTAssertEqual(restored, edits)
        let fresh = R2Engine()
        var info = try await fresh.open(program)
        let warnings = await fresh.restoreTypes(restored, info: &info)
        XCTAssertEqual(warnings, [])
        return fresh
    }

    func testStructPointerChangesDebugParameterAndMemberAccess() async throws {
        let binary = try compileSample()
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        let function = try XCTUnwrap(info.functions.first { $0.name == "dbg.count_char" })
        let original = try await engine.decompile(at: function.address)
        XCTAssertTrue(original.variables.contains("totals"))
        if info.arch == "arm64" {
            let graph = try await engine.graph(at: function.address).flatMap(\.instructions)
            XCTAssertEqual(graph.filter { $0.pointerMember == MemberKey(owner: "Counts", name: "digits") }.count, 2)
        }
        let targets = try await engine.typeTargets(at: function.address)
        let totals = try XCTUnwrap(targets.first { $0.name == "totals" })
        XCTAssertEqual(totals.storage, .parameter(0))

        try await engine.setLocalTypes([stats])
        let text = try FunctionDeclaration(function.signature).changingType("Stats *", parameter: 0)
        let signature = try await engine.setPrototype(text, at: function.address)
        XCTAssertEqual(try FunctionDeclaration(signature).arguments, ["Stats * totals", "unsigned char c"])
        let edits = TypeEdits(declarations: [stats], signatures: [function.address: signature])
        let fresh = try await reopen(binary, edits: edits)
        defer { fresh.close() }
        for session in [engine, fresh] {
            let code = try await session.decompile(at: function.address).code
            XCTAssertTrue(code.contains("totals->numeric"))
            XCTAssertTrue(code.contains("totals->alphabetic"))
            if info.arch == "arm64" {
                let graph = try await session.graph(at: function.address).flatMap(\.instructions)
                XCTAssertEqual(graph.filter { $0.pointerMember == MemberKey(owner: "Stats", name: "numeric") }.count, 2)
                XCTAssertFalse(graph.contains { $0.pointerMember?.owner == "Counts" })
            }
        }
    }

    func testStructStackLocalUsesVerifiedStorageAndSurvivesReopen() async throws {
        let binary = try compileSample()
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        try XCTSkipUnless(info.arch == "arm64")
        let function = try XCTUnwrap(info.functions.first { $0.name == "dbg.count_words" })
        let debugLines = try await engine.graph(at: function.address).flatMap(\.instructions)
        let digits = debugLines.filter { $0.opcode.contains("[totals.digits]") }
        XCTAssertEqual(digits.map(\.type).sorted(), ["load", "store"])
        XCTAssertEqual(digits.first?.stackMember?.key, MemberKey(owner: "Counts", name: "digits"))
        XCTAssertTrue(debugLines.contains { $0.opcode.contains("[totals.words]") })
        XCTAssertTrue(debugLines.contains { $0.opcode == "str xzr, [totals]" })
        let original = try await engine.decompile(at: function.address)
        let targets = try await engine.typeTargets(at: function.address)
        let local = try XCTUnwrap(targets.first { original.code.contains("dbg.count_char(&\($0.name),") })
        guard case .stack(let offset) = local.storage else { return XCTFail("Expected a stack-backed Counts value") }
        XCTAssertTrue(original.variables.contains(local.name))
        try await engine.setLocalTypes([stats])
        for (name, delta) in [("forged", offset), ("bad;name", offset), (local.name, offset + 1)] {
            do {
                try await engine.setStackType(StackTypeEdit(function: function.address, name: name, offset: delta, type: "Stats"))
                XCTFail("Accepted an invalid stack binding for \(name) at \(delta)")
            } catch is TypeIssue {}
        }

        let edit = StackTypeEdit(function: function.address, name: local.name, offset: offset, type: "Stats")
        try await engine.setStackType(edit)
        let fresh = try await reopen(binary, edits: TypeEdits(declarations: [stats], stackTypes: [edit]))
        defer { fresh.close() }
        for session in [engine, fresh] {
            let listing = try await session.listing(at: function.address)
            XCTAssertEqual(listing.filter { $0.opcode.contains("[totals.numeric]") }.map(\.address).sorted(),
                           digits.map(\.address).sorted())
            XCTAssertFalse(listing.contains { !function.contains($0.address) && $0.stackMember != nil })
            let code = try await session.decompile(at: function.address).code
            XCTAssertTrue(code.contains("Stats \(local.name);"))
            XCTAssertTrue(code.contains("\(local.name).terms"))
            XCTAssertTrue(code.contains("\(local.name).numeric"))
        }
        do {
            try await fresh.setLocalTypes([])
            XCTFail("Removed a struct that still types a stack variable")
        } catch is TypeIssue {}
    }
}
