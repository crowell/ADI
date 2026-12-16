import Foundation
import XCTest
@testable import ADI

extension EngineTests {
    @MainActor
    private func waitForFrame(_ model: Workspace) async throws {
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.loading)
        XCTAssertNil(model.viewError)
        XCTAssertNil(model.failure)
    }

    @MainActor
    private func frameFixture(_ functionName: String, graph: Bool) async throws
        -> (Workspace, FunctionInfo) {
        let binary = try compileSample().resolvingSymlinksInPath()
        let document = binary.appendingPathExtension("adi")
        addTeardownBlock { try? FileManager.default.removeItem(at: document) }
        let model = Workspace()
        let info = try await model.engine.open(binary)
        try XCTSkipUnless(info.arch == "arm64", "These tests use the ARM64 WordCount stack layout.")
        let function = try XCTUnwrap(info.functions.first { $0.name == functionName })
        model.info = info
        model.binary = binary
        model.database = try Database(binary: binary)
        model.databaseURL = document
        model.address = function.address
        model.setGraphMode(graph)
        try await waitForFrame(model)
        try await model.applyType(TypeDialog(operation: .add, source: ""),
            source: "struct Stats { unsigned int terms; unsigned int alphabetic; unsigned int numeric; };")
        try await waitForFrame(model)
        return (model, function)
    }

    @MainActor
    private func reopenFrame(_ model: Workspace) async throws -> Workspace {
        let document = try XCTUnwrap(model.databaseURL)
        let saved = try Database.read(document)
        let edits = try XCTUnwrap(saved.typeEdits)
        XCTAssertEqual(edits.frameTypes?.count, 1)
        XCTAssertTrue(edits.signatures.isEmpty)
        XCTAssertEqual(saved.stackNames?.count, 1)
        let reopened = Workspace()
        let binary = URL(fileURLWithPath: saved.path)
        var info = try await reopened.engine.open(binary)
        let typeWarnings = await reopened.engine.restoreTypes(edits, info: &info)
        let nameWarnings = await reopened.engine.restoreStackNames(saved.stackNames ?? [])
        XCTAssertEqual(typeWarnings + nameWarnings, [])
        reopened.info = info
        reopened.binary = binary
        reopened.database = saved
        reopened.databaseURL = document
        reopened.address = model.address
        reopened.setGraphMode(model.usesGraph)
        try await waitForFrame(reopened)
        return reopened
    }

    @MainActor
    private func selectFrameOperand(_ name: String, in model: Workspace) throws -> UInt64 {
        let instructions = model.usesGraph ? model.blocks.flatMap(\.instructions) : model.instructions
        let function = try XCTUnwrap(model.function)
        for line in instructions where function.contains(line.address) {
            let parts = AssemblyOperands(line, arm: true).parts
            if let part = parts.first(where: { $0.kind == .variable && $0.token.text == name }) {
                model.selectOperand(at: line.address, token: part.token)
                return line.address
            }
        }
        throw TypeIssue("No instruction references \(name) in \(function.displayName).")
    }

    @MainActor
    func testFrameTypeOnSavedRegistersKeepsAssemblyAndPseudocodeConsistent() async throws {
        let (model, main) = try await frameFixture("main", graph: true)
        defer { model.closeFile() }
        let before = try await model.engine.decompile(at: main.address)
        let neighbor = try XCTUnwrap(model.blocks.flatMap(\.stackVariables).first { $0.name == "var_18h" })
        let name = "var_10h"
        let site = try selectFrameOperand(name, in: model)
        XCTAssertTrue(model.canSetType)
        model.perform(.setType)
        XCTAssertNil(model.typeDialog)
        let picker = try XCTUnwrap(model.structDialog)
        XCTAssertTrue(picker.isFrame)
        XCTAssertEqual(picker.variable, name)
        XCTAssertEqual(picker.function.address, main.address)

        let target = try await model.engine.frameTypeTarget(at: main.address, named: name)
        XCTAssertFalse(target.hasOverride)
        try await model.setStructure("Stats", on: target, in: main)
        model.structDialog = nil
        try await waitForFrame(model)
        XCTAssertEqual(model.address, site)
        XCTAssertEqual(model.selectedOperand?.text, name)
        let slot = try XCTUnwrap(model.blocks.flatMap(\.stackVariables).first { $0.name == name })
        XCTAssertEqual(slot.type, "Stats")
        // A twelve-byte override at SP+16 must preserve the next eight-byte slot.
        XCTAssertTrue(model.blocks.flatMap(\.stackVariables).contains(neighbor))
        model.perform(.xrefs)
        let references = try await model.referenceRows()
        XCTAssertEqual(references.count, 2)
        XCTAssertTrue(references.contains { $0.address == site })
        model.dialog = nil

        // These STP/LDP saves have no corresponding source local in main.
        let typed = try await model.engine.decompile(at: main.address)
        XCTAssertEqual(typed.variables, before.variables)
        XCTAssertTrue(typed.code.split(separator: "\n").contains {
            $0.contains("Stats") && $0.contains(name) && ($0.contains("//") || $0.contains("/*"))
        }, typed.code)

        model.perform(.rename)
        XCTAssertEqual(model.dialog, .renameStack(name))
        try await model.edit(try XCTUnwrap(model.dialog), text: "savedFrame")
        model.dialog = nil
        let next = try await reopenFrame(model)
        defer { next.closeFile() }
        let restored = try await next.engine.frameTypeTarget(at: main.address, named: "savedFrame")
        XCTAssertTrue(restored.hasOverride)
        XCTAssertEqual(restored.type, "Stats")
        XCTAssertTrue(next.blocks.flatMap(\.stackVariables).contains(neighbor))
        let listing = try await next.engine.listing(at: main.address)
        XCTAssertEqual(listing.first { $0.address == site }?.stackTypes["savedFrame"], "Stats")
        let code = try await next.engine.decompile(at: main.address)
        XCTAssertTrue(code.code.contains("savedFrame") && code.code.contains("Stats"), code.code)
        XCTAssertEqual(code.variables, before.variables)

        try await next.resetFrameType(restored, in: main)
        try await waitForFrame(next)
        let reset = try await next.engine.frameTypeTarget(at: main.address, named: "savedFrame")
        XCTAssertFalse(reset.hasOverride)
        XCTAssertEqual(reset.type, target.type)
        let cleared = try await next.engine.decompile(at: main.address)
        XCTAssertFalse(cleared.code.contains("Stats"), cleared.code)
        let saved = try Database.read(XCTUnwrap(next.databaseURL))
        XCTAssertTrue((saved.typeEdits?.frameTypes ?? []).isEmpty)
        XCTAssertEqual(saved.stackNames?.first?.name, "savedFrame")
    }

    @MainActor
    func testFrameTypeRequiresMatchingStorageAndPreservesTheUnderlyingFrame() async throws {
        let (model, function) = try await frameFixture("sym._count_words", graph: true)
        defer { model.closeFile() }
        let start = function.address, engine = model.engine
        let original = try await engine.decompile(at: start)
        let bp = try await engine.frameTypeTarget(at: start, named: "var_10h")
        let saved = try await engine.frameTypeTarget(at: start, named: "var_50h")
        let pointer = try await engine.frameTypeTarget(at: start, named: "var_20h")
        // SP+80 and BP-16 both resolve numerically to -16 in this function.
        // Ghidra's symbol at that location belongs to the BP variable only.
        XCTAssertEqual(bp.decompilerName, bp.name)
        XCTAssertNil(saved.decompilerName)
        XCTAssertNotNil(pointer.decompilerName)
        try await model.setStructure("Stats *", on: pointer, in: function)
        try await model.setStructure("Stats *", on: bp, in: function)
        try await model.setStructure("Stats", on: saved, in: function)
        let first = try await engine.decompile(at: start)
        XCTAssertTrue(first.code.contains("Stats *var_10h;"), first.code)
        XCTAssertTrue(first.code.contains("->terms"), first.code)
        XCTAssertTrue(first.code.contains("Stats var_50h"), first.code)
        XCTAssertFalse(first.code.contains("Stats var_10h;"), first.code)
        XCTAssertTrue(first.displayOnlyTypes.isEmpty, "\(first.displayOnlyTypes)")
        let again = try await engine.decompile(at: start)
        XCTAssertEqual(again.code, first.code)
        let fromPseudo = try await engine.typeTargets(at: start)
        let linked = try XCTUnwrap(fromPseudo.first { $0.name == pointer.decompilerName })
        XCTAssertEqual(linked.type, "Stats *")
        try await model.resetFrameType(linked, in: function)
        try await model.resetFrameType(bp, in: function)
        try await model.resetFrameType(saved, in: function)
        let restored = try await engine.decompile(at: start)
        XCTAssertEqual(restored.code, original.code)
        let frame = try await engine.graph(at: start).flatMap(\.stackVariables)
        XCTAssertFalse(frame.contains { $0.name == pointer.decompilerName })
    }

    @MainActor
    func testFrameTypeRejectsStaleEditsAndProtectsDefinitions() async throws {
        let (model, main) = try await frameFixture("main", graph: true)
        defer { model.closeFile() }
        let target = try await model.engine.frameTypeTarget(at: main.address, named: "var_10h")
        guard case .frame(let slot) = target.storage else { return XCTFail("Expected a frame target") }
        let wrong = StackNameEdit.Slot(function: main.address, group: "bp", base: "x29", offset: -16)
        let invalid = [
            FrameTypeEdit(slot: wrong, name: target.name, type: "Stats"),
            FrameTypeEdit(slot: slot, name: target.name, type: "Stats;afl"),
            FrameTypeEdit(slot: slot, name: target.name, type: "MissingStruct"),
            FrameTypeEdit(slot: slot, name: "var_18h", type: "Stats")
        ]
        var info = try XCTUnwrap(model.info)
        let warnings = await model.engine.restoreTypes(TypeEdits(frameTypes: invalid), info: &info)
        XCTAssertEqual(warnings.count, invalid.count)
        let unchanged = try await model.engine.frameTypeTarget(at: main.address, named: target.name)
        XCTAssertFalse(unchanged.hasOverride)
        model.selectOperand(at: main.address, token: AssemblyToken(text: "SP"))
        XCTAssertFalse(model.canSetType)
        model.selectOperand(at: main.address, token: AssemblyToken(text: target.name))
        model.perform(.setType)
        XCTAssertEqual(model.structDialog?.variable, target.name)
        try await model.setStructure("const Stats **", on: target, in: main)
        model.structDialog = nil
        do {
            try await model.engine.setLocalTypes([])
            XCTFail("Removed a definition used by a frame-only type")
        } catch is TypeIssue {}
        try await model.resetFrameType(target, in: main)
        try await model.engine.setLocalTypes([])
    }

    @MainActor
    func testFrameMemberOperandsFollowBaseAndFieldRenamesAcrossViewsAndReopen() async throws {
        let (model, function) = try await frameFixture("sym._count_words", graph: true)
        defer { model.closeFile() }
        // r2 gives the third field, eight bytes into the struct, its own slot.
        let sites = model.blocks.flatMap(\.instructions).filter {
            AssemblyOperands($0, arm: true).display.contains("[var_30h]")
        }
        XCTAssertEqual(sites.map(\.type).sorted(), ["load", "store"])
        let site = try selectFrameOperand("var_30h", in: model)
        @MainActor
        func check(_ workspace: Workspace, _ operand: String) throws {
            for original in sites {
                let line = try XCTUnwrap(workspace.line(at: original.address))
                let expected = AssemblyOperands(original, arm: true).display
                    .replacingOccurrences(of: "[var_30h]", with: "[\(operand)]")
                XCTAssertEqual(AssemblyOperands(line, arm: true).display, expected)
                XCTAssertEqual(line.bytes, original.bytes)
            }
        }

        let target = try await model.engine.frameTypeTarget(at: function.address, named: "var_28h")
        try await model.setStructure("Stats", on: target, in: function)
        try check(model, "var_28h.numeric")
        let line = try XCTUnwrap(model.line(at: site))
        let row = CodeStyle(fontSize: 12, dark: false).instruction(line)
        let range = (row.string as NSString).range(of: "var_28h.numeric")
        guard range.location != NSNotFound else { return XCTFail(row.string) }
        let base = try XCTUnwrap(row.assemblyToken(at: range.location))
        XCTAssertEqual(base, AssemblyToken(text: "var_28h"))
        XCTAssertEqual(row.assemblyToken(at: NSMaxRange(range) - 1)?.member, MemberKey(owner: "Stats", name: "numeric"))
        model.selectOperand(at: site, token: base)
        model.perform(.xrefs)
        let uses = try await model.referenceRows()
        XCTAssertTrue(Set(sites.map(\.address)).isSubset(of: Set(uses.map(\.address))))
        model.dialog = nil
        model.perform(.setType)
        XCTAssertEqual(model.structDialog?.variable, "var_28h")
        model.structDialog = nil
        model.perform(.rename)
        XCTAssertEqual(model.dialog, .renameStack("var_28h"))
        try await model.edit(try XCTUnwrap(model.dialog), text: "totals")
        model.dialog = nil
        try check(model, "totals.numeric")

        model.setGraphMode(false)
        try await waitForFrame(model)
        try check(model, "totals.numeric")
        let parts = AssemblyOperands(try XCTUnwrap(model.line(at: site)), arm: true).parts
        let field = try XCTUnwrap(parts.first { $0.token.text == "numeric" }?.token)
        model.selectOperand(at: site, token: field)
        model.perform(.xrefs)
        XCTAssertEqual(model.dialog, .memberReferences(MemberKey(owner: "Stats", name: "numeric")))
        var results = MemberResults()
        try await model.searchMembers(XCTUnwrap(field.member)) { results = $0 }
        XCTAssertTrue(results.hits.contains { $0.function.address == function.address && $0.context.contains(".numeric") })
        model.dialog = nil
        model.performAssemblyAction(.rename, at: site)
        XCTAssertEqual(model.dialog, .renameMember(MemberKey(owner: "Stats", name: "numeric")))
        try await model.edit(try XCTUnwrap(model.dialog), text: "digitCount")
        model.dialog = nil
        try await waitForFrame(model)
        try check(model, "totals.digitCount")
        let key = MemberKey(owner: "Stats", name: "digitCount")
        XCTAssertEqual(model.selectedOperand?.member, key)
        XCTAssertTrue(model.canSetType)
        model.perform(.setType)
        XCTAssertEqual(model.dialog, .setMemberType(key))
        XCTAssertNil(model.structDialog)
        try await model.edit(XCTUnwrap(model.dialog), text: "int")
        model.dialog = nil
        try check(model, "totals.digitCount")
        XCTAssertEqual(model.selectedOperand?.member, key)

        let next = try await reopenFrame(model)
        defer { next.closeFile() }
        let fieldType = try await next.engine.memberType(for: key)
        XCTAssertEqual(fieldType, "int")
        try check(next, "totals.digitCount")
        next.setGraphMode(true)
        try await waitForFrame(next)
        try check(next, "totals.digitCount")
        // The machine code still accesses four bytes after the field shrinks.
        next.selectOperand(at: site, token: AssemblyToken(text: key.name, member: key))
        next.perform(.setType)
        try await next.edit(XCTUnwrap(next.dialog), text: "char")
        next.dialog = nil
        try check(next, "var_30h")
        XCTAssertNil(next.selectedOperand)
        let restored = try await next.engine.frameTypeTarget(at: function.address, named: "totals")
        try await next.resetFrameType(restored, in: function)
        try check(next, "var_30h")
        try await next.setStructure("Stats *", on: restored, in: function)
        try check(next, "var_30h")
    }

    @MainActor
    func testFrameTypeOnRenamedLinearOperandReachesDecompilerFieldsAfterReopen() async throws {
        let (model, function) = try await frameFixture("sym._count_words", graph: false)
        defer { model.closeFile() }
        let site = try selectFrameOperand("var_28h", in: model)
        model.performAssemblyAction(.rename, at: site)
        try await model.edit(try XCTUnwrap(model.dialog), text: "totals")
        model.dialog = nil
        try await waitForFrame(model)
        model.performAssemblyAction(.setType, at: site)
        XCTAssertNil(model.typeDialog)
        let picker = try XCTUnwrap(model.structDialog)
        XCTAssertTrue(picker.isFrame)
        XCTAssertEqual(picker.variable, "totals")
        let target = try await model.engine.frameTypeTarget(at: function.address, named: "totals")
        try await model.setStructure("Stats", on: target, in: function)
        model.structDialog = nil
        try await waitForFrame(model)
        XCTAssertEqual(model.selectedOperand?.text, "totals")
        XCTAssertEqual(model.address, site)
        let next = try await reopenFrame(model)
        defer { next.closeFile() }
        for workspace in [model, next] {
            let current = try await workspace.engine.frameTypeTarget(at: function.address, named: "totals")
            XCTAssertEqual(current.type, "Stats")
            XCTAssertTrue(current.hasOverride)
            XCTAssertEqual(workspace.line(at: site)?.stackTypes["totals"], "Stats")
            let code = try await workspace.engine.decompile(at: function.address).code
            XCTAssertTrue(code.contains("Stats "), code)
            XCTAssertTrue(code.contains(".terms"), code)
            XCTAssertTrue(code.contains(".numeric"), code)
        }
    }
}
