import Foundation
import XCTest
@testable import ADI

extension EngineTests {
    @MainActor
    private func waitForView(_ model: Workspace) async throws {
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.loading)
        XCTAssertNil(model.viewError)
        XCTAssertNil(model.failure)
    }

    private func uses(_ name: String, in lines: [Instruction], function: FunctionInfo) -> Set<UInt64> {
        Set(lines.compactMap { line in
            guard function.contains(line.address), AssemblyOperands(line, arm: true).parts.contains(where: {
                $0.kind == .variable && $0.token.text == name && $0.token.target == nil
            }) else { return nil }
            return line.address
        })
    }

    @MainActor
    func testStackOperandRenameIsScopedAndCanBeResetAfterReopen() async throws {
        let binary = try compileSample().resolvingSymlinksInPath()
        let document = binary.appendingPathExtension("adi")
        defer { try? FileManager.default.removeItem(at: document) }
        let model = Workspace()
        defer { model.closeFile() }
        let info = try await model.engine.open(binary)
        try XCTSkipUnless(info.arch == "arm64", "This fixture uses ARM64 stack slots.")
        let main = try XCTUnwrap(info.function(at: info.entry))
        let other = try XCTUnwrap(info.functions.first { $0.name.hasSuffix("_count_char") })
        model.info = info
        model.binary = binary
        model.database = try Database(binary: binary)
        model.databaseURL = document
        model.address = main.address
        model.setGraphMode(true)
        try await waitForView(model)

        // Both functions use [var_8h]. Only main's slot should change.
        let old = "var_8h", new = "argumentCount"
        let initial = model.blocks.flatMap(\.instructions)
        let expected = uses(old, in: initial, function: main)
        XCTAssertGreaterThanOrEqual(expected.count, 2)
        let line = try XCTUnwrap(initial.first { expected.contains($0.address) })
        let parts = AssemblyOperands(line, arm: true).parts
        let operand = try XCTUnwrap(parts.first { $0.token.text == old }?.token)
        model.selectOperand(at: line.address, token: operand)
        model.perform(.rename)
        XCTAssertEqual(model.dialogAddress, main.address)
        XCTAssertEqual(model.dialog, .renameStack(old))
        let kind = try XCTUnwrap(model.dialog)
        for invalid in ["var_10h", "X0", "sp", "bad;name"] {
            do {
                try await model.edit(kind, text: invalid)
                XCTFail("Accepted invalid stack name \(invalid)")
            } catch {
                XCTAssertTrue((model.database?.stackNames ?? []).isEmpty)
                XCTAssertEqual(uses(old, in: model.blocks.flatMap(\.instructions), function: main), expected)
            }
        }
        try await model.edit(kind, text: new)
        model.dialog = nil
        try await waitForView(model)
        XCTAssertEqual(model.address, line.address)
        XCTAssertEqual(model.selectedOperand, AssemblyToken(text: new))
        model.perform(.xrefs)
        let usesAfterRename = try await model.referenceRows()
        XCTAssertEqual(Set(usesAfterRename.map(\.address)), expected)
        model.dialog = nil
        XCTAssertEqual(uses(new, in: model.blocks.flatMap(\.instructions), function: main), expected)
        XCTAssertTrue(model.blocks.flatMap(\.stackVariables).contains { $0.name == new })
        let saved = try Database.read(document)
        XCTAssertEqual(saved.stackNames?.count, 1)
        XCTAssertTrue(saved.names.isEmpty)

        let next = Workspace()
        defer { next.closeFile() }
        let restored = next.engine
        next.info = try await restored.open(binary)
        next.binary = binary
        next.database = saved
        next.databaseURL = document
        let warnings = await restored.restoreStackNames(saved.stackNames ?? [])
        XCTAssertTrue(warnings.isEmpty, "\(warnings)")
        for engine in [model.engine, restored] {
            let graph = try await engine.graph(at: main.address)
            let listing = try await engine.listing(at: main.address)
            for lines in [graph.flatMap(\.instructions), listing] {
                XCTAssertEqual(uses(new, in: lines, function: main), expected)
                XCTAssertTrue(uses(old, in: lines, function: main).isEmpty)
            }
            let sibling = try await engine.graph(at: other.address).flatMap(\.instructions)
            XCTAssertFalse(uses(old, in: sibling, function: other).isEmpty)
            XCTAssertTrue(uses(new, in: sibling, function: other).isEmpty)
        }

        next.address = line.address
        next.setGraphMode(false)
        try await waitForView(next)
        let current = try XCTUnwrap(next.line(at: line.address))
        let renamed = try XCTUnwrap(AssemblyOperands(current, arm: true).parts.first { $0.token.text == new }?.token)
        next.selectOperand(at: current.address, token: renamed)
        next.performAssemblyAction(.rename, at: current.address)
        XCTAssertEqual(next.dialog, .renameStack(new))
        try await next.edit(try XCTUnwrap(next.dialog), text: "")
        next.dialog = nil
        try await waitForView(next)
        XCTAssertEqual(uses(old, in: next.instructions, function: main), expected)
        XCTAssertTrue((try Database.read(document).stackNames ?? []).isEmpty)
    }

    @MainActor
    func testStackNameFromFrameListChecksStorageOnReplay() async throws {
        let binary = try compileSample().resolvingSymlinksInPath()
        let document = binary.appendingPathExtension("adi")
        defer { try? FileManager.default.removeItem(at: document) }
        let model = Workspace()
        defer { model.closeFile() }
        let info = try await model.engine.open(binary)
        try XCTSkipUnless(info.arch == "arm64", "This fixture uses the ARM64 saved frame.")
        let main = try XCTUnwrap(info.function(at: info.entry))
        model.info = info
        model.binary = binary
        model.database = try Database(binary: binary)
        model.databaseURL = document
        model.address = main.address
        model.setGraphMode(true)
        try await waitForView(model)
        let slot = try XCTUnwrap(model.blocks.flatMap(\.stackVariables).first { $0.name == "var_10h" })
        let row = CodeStyle(fontSize: 12, dark: false).stackVariableDefinition(slot)
        model.selectOperand(at: main.address, token: row.graphOperand(at: 2))
        model.perform(.rename)
        XCTAssertEqual(model.dialog, .renameStack("var_10h"))
        try await model.edit(try XCTUnwrap(model.dialog), text: "savedFrame")
        let graph = model.blocks.flatMap(\.instructions)
        XCTAssertEqual(uses("savedFrame", in: graph, function: main).count, 2)
        let edit = try XCTUnwrap(Database.read(document).stackNames?.first)
        XCTAssertEqual(edit.slot.group, "sp")
        XCTAssertEqual(edit.slot.offset, 16)
        XCTAssertEqual(edit.slot.base, "sp")
        let wrong = StackNameEdit(slot: .init(function: main.address, group: "bp", base: "x29", offset: -16),
                                  original: edit.original, name: "wrongFrame")
        let fresh = R2Engine()
        defer { fresh.close() }
        _ = try await fresh.open(binary)
        let warnings = await fresh.restoreStackNames([wrong, edit])
        XCTAssertEqual(warnings.count, 1)
        let listing = try await fresh.listing(at: main.address)
        XCTAssertEqual(uses("savedFrame", in: listing, function: main), uses("savedFrame", in: graph, function: main))
        XCTAssertTrue(uses("wrongFrame", in: listing, function: main).isEmpty)
    }
}
