import Foundation
import XCTest
@testable import ADI

final class TemporaryTypesTests: XCTestCase {
    @MainActor
    private func prepare(_ name: String) async throws -> (Workspace, FunctionInfo) {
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

        let model = Workspace()
        let info = try await model.engine.open(binary)
        try XCTSkipUnless(info.arch == "arm64", "These checks use the ARM64 WordCount register allocation.")
        let function = try XCTUnwrap(info.functions.first { $0.name == name })
        model.info = info
        model.binary = binary
        model.database = try Database(binary: binary)
        model.databaseURL = binary.appendingPathExtension("adi")
        model.address = function.address
        model.show(.pseudo)
        try await waitForPseudocode(model)
        try await model.applyType(TypeDialog(operation: .add, source: ""),
                                  source: "struct WordStats { int words; int letters; int digits; };")
        try await waitForPseudocode(model)
        return (model, function)
    }

    @MainActor
    private func waitForPseudocode(_ model: Workspace) async throws {
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.loading)
        XCTAssertNil(model.viewError)
        XCTAssertNil(model.failure)
    }

    @MainActor
    private func reopen(_ model: Workspace) async throws -> R2Engine {
        let database = try Database.read(XCTUnwrap(model.databaseURL))
        let edits = try XCTUnwrap(database.typeEdits)
        let fresh = R2Engine()
        var info = try await fresh.open(URL(fileURLWithPath: database.path))
        let warnings = await fresh.restoreTypes(edits, info: &info)
        XCTAssertEqual(warnings, [])
        if let names = database.variableNames {
            let nameWarnings = try await fresh.restoreVariableNames(names, info: &info)
            XCTAssertEqual(nameWarnings, [])
        }
        return fresh
    }

    @MainActor
    func testRenameImportedMemberThroughTypedefAndLocalTypes() async throws {
        let (model, function) = try await prepare("dbg.count_char")
        defer { model.closeFile() }
        let old = MemberKey(owner: "Counts", name: "digits")
        let key = MemberKey(owner: "Counts", name: "digitCount")
        let uses = try XCTUnwrap(model.pseudoMembers[old])
        model.selectedVariable = "totals"
        model.selectedMember = old
        model.selectedReference = uses.last
        model.perform(.rename)
        XCTAssertEqual(model.dialog, .renameMember(old))
        let kind = try XCTUnwrap(model.dialog)
        do {
            try await model.edit(kind, text: "letters")
            XCTFail("Accepted a duplicate name from a typedef")
        } catch is TypeIssue {}
        try await model.edit(kind, text: key.name)
        model.dialog = nil
        XCTAssertEqual(model.selectedMember, key)
        XCTAssertEqual(model.variableJump?.reference, model.pseudoMembers[key]?.last)
        XCTAssertEqual(model.selectedVariable, "totals")
        XCTAssertTrue(model.pseudocode.contains("totals->digitCount = totals->digitCount"))
        let imported = try XCTUnwrap(model.database?.typeEdits?.importedMemberEdits?.first)
        let backing = MemberKey(owner: imported.owner, name: key.name)
        // Retype through the typedef, keeping the imported layout intact.
        model.perform(.setType)
        let typeDialog = try XCTUnwrap(model.dialog)
        XCTAssertEqual(typeDialog, .setMemberType(key))
        do {
            try await model.edit(typeDialog, text: "double")
            XCTFail("Resized an imported field")
        } catch is TypeIssue {}
        XCTAssertNil(model.database?.typeEdits?.importedMemberTypes)
        try await model.edit(typeDialog, text: "int")
        model.dialog = nil
        XCTAssertEqual(model.selectedMember, key)
        XCTAssertEqual(model.database?.typeEdits?.importedMemberTypes?.first?.owner, backing.owner)
        let fresh = try await reopen(model)
        defer { fresh.close() }
        let restoredType = try await fresh.memberType(for: key)
        XCTAssertEqual(restoredType, "int")
        let types = try await fresh.types()
        let type = try XCTUnwrap(types.first { $0.name == backing.owner })
        XCTAssertEqual(type.members.last?.offset, 8)
        XCTAssertEqual(type.members.last?.size, 4)
        XCTAssertEqual(type.members.last?.key, backing)
        let restored = try await fresh.decompile(at: function.address)
        XCTAssertEqual(restored.code, model.pseudocode)
        let other = try XCTUnwrap(model.info?.functions.first { $0.name == "dbg.count_words" })
        let otherCode = try await fresh.decompile(at: other.address)
        XCTAssertTrue(otherCode.code.contains(".digitCount"))

        model.show(.types)
        try await waitForPseudocode(model)
        model.selectedTypeMember = backing
        var results = MemberResults()
        try await model.searchMembers(backing) { results = $0 }
        let hit = try XCTUnwrap(results.hits.first { $0.function.address == function.address })
        XCTAssertEqual(hit.member, key)
        model.perform(.rename)
        XCTAssertEqual(model.dialog, .renameMember(backing))
        try await model.edit(try XCTUnwrap(model.dialog), text: old.name)
        model.dialog = nil
        let restoredKey = MemberKey(owner: backing.owner, name: old.name)
        XCTAssertEqual(model.selectedTypeMember, restoredKey)
        XCTAssertNil(model.database?.typeEdits?.importedMemberEdits)
        model.perform(.setType)
        let fromLayout = try XCTUnwrap(model.dialog)
        XCTAssertEqual(fromLayout, .setMemberType(restoredKey))
        try await model.edit(fromLayout, text: "unsigned int")
        model.dialog = nil
        XCTAssertEqual(model.selectedTypeMember, restoredKey)
        XCTAssertNil(model.database?.typeEdits?.importedMemberTypes)
        model.show(.pseudo)
        try await waitForPseudocode(model)
        XCTAssertTrue(model.pseudocode.contains("totals->digits"))
    }

    @MainActor
    func testSetCalleePrototypePreservesCallSelectionAndPersistsOnlyTarget() async throws {
        let (model, caller) = try await prepare("dbg.count_char")
        defer { model.closeFile() }
        let callee = try XCTUnwrap(model.info?.functions.first { $0.name == "dbg.is_digit" })
        let call = try XCTUnwrap(model.pseudoFunctions.values.joined().first { $0.address == callee.address })
        let instruction = try XCTUnwrap(model.lineAddresses[call.line])
        model.select(instruction, in: .pseudo)
        model.selectedFunction = call
        XCTAssertTrue(model.canSetType)
        model.perform(.setType)
        let editor = try XCTUnwrap(model.typeDialog)
        guard case .function(let target) = editor.operation else { return XCTFail("Expected a prototype editor") }
        XCTAssertEqual(target.address, callee.address)
        XCTAssertNil(model.structDialog)
        XCTAssertEqual(model.address, instruction)
        let original = try FunctionDeclaration(editor.source)
        XCTAssertEqual(FunctionInfo.displayName(for: original.name), callee.displayName)
        XCTAssertEqual(original.returnType, "int")
        XCTAssertEqual(original.parameters.first?.type, "unsigned char")

        try await model.applyType(editor, source: "long is_digit(int value);")
        model.typeDialog = nil
        try await waitForPseudocode(model)
        XCTAssertEqual(model.tab, .pseudo)
        XCTAssertEqual(model.address, instruction)
        XCTAssertEqual(model.function, caller)
        let selected = try XCTUnwrap(model.selectedFunction)
        XCTAssertEqual(selected.address, callee.address)
        XCTAssertTrue(model.pseudoFunctions[selected.line]?.contains(selected) == true)
        let updated = try XCTUnwrap(model.info?.function(at: callee.address))
        let saved = try Database.read(XCTUnwrap(model.databaseURL))
        let signatures = try XCTUnwrap(saved.typeEdits?.signatures)
        XCTAssertEqual(signatures, [callee.address: updated.signature])
        let fresh = try await reopen(model)
        defer { fresh.close() }
        for engine in [model.engine, fresh] {
            let declaration = try await engine.functionDeclaration(at: callee.address)
            XCTAssertEqual(declaration.returnType, "long")
            XCTAssertEqual(declaration.parameters.first?.type, "int")
            XCTAssertEqual(declaration.parameters.first?.name, "value")
            let function = try await engine.decompile(at: callee.address)
            XCTAssertTrue(function.variables.contains("value"), function.code)
            XCTAssertFalse(function.code.contains("//int is_digit"), function.code)
            let body = try await engine.decompile(at: caller.address)
            XCTAssertTrue(body.functionReferences.values.joined().contains { $0.address == callee.address })
        }

        model.selectedFunction = VariableReference(name: "unknownCall", line: call.line, column: call.column,
                                                   address: nil, access: .read)
        XCTAssertFalse(model.canSetType)
    }

    @MainActor
    func testRenameCalleeAfterRenamingLocalKeepsCallerAndSignature() async throws {
        let (model, caller) = try await prepare("dbg.count_char")
        defer { model.closeFile() }
        let target = try XCTUnwrap(model.info?.functions.first { $0.name == "dbg.is_digit" })
        model.selectedVariable = "iVar1"
        model.perform(.rename)
        try await model.edit(try XCTUnwrap(model.dialog), text: "isMatchingCharacter")
        model.dialog = nil
        let token = try XCTUnwrap(model.pseudoFunctions.values.joined().first { $0.address == target.address })
        let lines = model.pseudocode.components(separatedBy: "\n")
        XCTAssertNotNil(token.range(in: lines[token.line]))
        let index = (model.pseudocode as NSString).range(of: "dbg.is_digit").upperBound - 1
        let hit = PseudocodeMapping.selection(at: index, in: model.pseudocode, onLine: token.line,
                                             names: model.pseudoVariables, variables: model.pseudoReferences,
                                             members: model.pseudoMembers, functions: model.pseudoFunctions)
        model.selectedFunction = hit.function
        model.selectedVariable = hit.variable
        model.selectedReference = hit.reference
        model.selectedMember = hit.member
        model.select(try XCTUnwrap(model.lineAddresses[token.line]), in: .pseudo)
        XCTAssertEqual(hit.function, token)
        XCTAssertEqual(model.function?.address, caller.address)
        model.perform(.xrefs)
        XCTAssertEqual(model.dialogAddress, target.address)
        model.dialog = nil
        model.perform(.rename)
        XCTAssertEqual(model.dialog, .rename)
        XCTAssertEqual(model.dialogAddress, target.address)
        try await model.edit(.rename, text: "isDecimalDigit")
        model.dialog = nil
        try await waitForPseudocode(model)
        XCTAssertEqual(model.function?.name, caller.name)
        XCTAssertTrue(model.pseudocode.contains("isMatchingCharacter = isDecimalDigit(c)"), model.pseudocode)
        XCTAssertEqual(model.selectedFunction?.address, target.address)
        XCTAssertEqual(model.database?.names, [target.address: "isDecimalDigit"])
        let document = try Database.read(XCTUnwrap(model.databaseURL))
        let engine = R2Engine()
        defer { engine.close() }
        _ = try await engine.open(URL(fileURLWithPath: document.path))
        for (address, name) in document.names { try await engine.rename(at: address, to: name) }
        let code = try await engine.decompile(at: caller.address)
        XCTAssertTrue(code.code.contains("isDecimalDigit(c)"))
        XCTAssertTrue(code.code.contains(caller.name))
        let prototype = try await engine.functionDeclaration(at: target.address)
        XCTAssertEqual(prototype.returnType, "int")
        XCTAssertEqual(prototype.parameters.first?.type, "unsigned char")
        model.selectedFunction = model.pseudoFunctions.values.joined().first { $0.access == .declaration }
        model.perform(.rename)
        XCTAssertEqual(model.dialogAddress, caller.address)
        model.dialog = nil
        model.selectedFunction = VariableReference(name: "unknownCall", line: 5, column: 0, address: nil, access: .read)
        XCTAssertFalse(model.canRename)
    }

    @MainActor
    func testRenameArgumentWithDebugPrototypeAndUserComment() async throws {
        let (model, function) = try await prepare("dbg.count_char")
        defer { model.closeFile() }
        let start = function.address
        model.selectedVariable = "totals"
        model.perform(.rename)
        try await model.edit(try XCTUnwrap(model.dialog), text: "stats")
        model.dialog = nil
        XCTAssertTrue(model.pseudocode.contains("stats->digits"))
        XCTAssertFalse(model.pseudocode.contains("totals"), model.pseudocode)
        let types = try await model.engine.types()
        let prototype = try XCTUnwrap(types.first { $0.name == "count_char" && $0.kind == "Prototype" })
        XCTAssertTrue(prototype.declaration.contains("stats"))
        let comment = "void count_char(Counts * totals,unsigned char c);"
        try await model.engine.comment(at: start, text: comment)
        let code = try await model.engine.decompile(at: start)
        XCTAssertTrue(code.code.contains("//" + comment))
        XCTAssertTrue(code.code.contains("stats->digits"))
        let changed = "void count_char(Counts *result, unsigned char c);"
        try await model.applyType(TypeDialog(operation: .function(function), source: changed), source: changed)
        try await waitForPseudocode(model)
        XCTAssertNil(model.database?.variableNames)
        XCTAssertTrue(model.pseudocode.contains("result->digits"), model.pseudocode)
    }

    @MainActor
    func testRenameStackLocalAndRetypeItAcrossSessions() async throws {
        let (model, function) = try await prepare("dbg.count_words")
        defer { model.closeFile() }
        let start = function.address
        let original = try await model.engine.typeTargets(at: start)
        let local = try XCTUnwrap(original.first { model.pseudocode.contains("dbg.count_char(&\($0.name),") })
        guard case .stack = local.storage else { return XCTFail("Expected a stack variable") }
        model.selectedVariable = local.name
        model.perform(.rename)
        try await model.edit(try XCTUnwrap(model.dialog), text: "summary")
        model.dialog = nil
        let targets = try await model.engine.typeTargets(at: start)
        let renamed = try XCTUnwrap(targets.first { $0.name == "summary" })
        XCTAssertEqual(renamed.storage, local.storage)
        try await model.setStructure("WordStats", on: renamed, in: function)
        try await waitForPseudocode(model)
        XCTAssertTrue(model.pseudocode.contains("WordStats summary;"))
        let fresh = try await reopen(model)
        defer { fresh.close() }
        let result = try await fresh.decompile(at: start)
        XCTAssertEqual(result.code, model.pseudocode)
        XCTAssertTrue(result.code.contains("summary.digits"))
    }

    @MainActor
    func testRegisterTypeFromDebugSampleDistinguishesPointerAndRenamedTemporary() async throws {
        let (model, function) = try await prepare("dbg.count_char")
        defer { model.closeFile() }
        model.selectedVariable = "iVar1"
        model.perform(.rename)
        try await model.edit(XCTUnwrap(model.dialog), text: "isDigit")
        model.dialog = nil
        XCTAssertTrue(model.pseudoVariables.contains("isDigit"))
        try await waitForPseudocode(model)
        model.setGraphMode(true)
        try await waitForPseudocode(model)
        let body = model.blocks.flatMap(\.instructions)
        let field = try XCTUnwrap(body.first { $0.pointerMember?.name == "digits" && $0.type == "load" })
        let pointer = try await model.engine.registerTypeTarget(at: function.address,
            selection: RegisterSelection(name: "X9", address: field.address))
        XCTAssertEqual(pointer.name, "totals")
        XCTAssertEqual(pointer.storage, .parameter(0))
        let branch = try XCTUnwrap(body.first { AssemblyOperands($0, arm: true).display.hasPrefix("CBZ W0,") })
        model.selectOperand(at: branch.address, token: AssemblyToken(text: "W0"))
        model.perform(.setType)
        let selection = try XCTUnwrap(model.structDialog?.register)
        let result = try await model.engine.registerTypeTarget(at: function.address, selection: selection)
        XCTAssertEqual(result.name, "isDigit")
        XCTAssertEqual(result.storage, .temporary)
        try await model.setStructure("WordStats *", on: result, in: function)
        model.structDialog = nil
        let fresh = try await reopen(model)
        defer { fresh.close() }
        let restored = try await fresh.registerTypeTarget(at: function.address, selection: selection)
        XCTAssertEqual(restored.name, "isDigit")
        XCTAssertEqual(restored.type, "WordStats *")
        let code = try await fresh.decompile(at: function.address).code
        XCTAssertNotNil(code.range(of: #"WordStats\s*\*\s*isDigit\s*;"#, options: .regularExpression))
        XCTAssertTrue(code.contains("totals->digits"))
    }

    @MainActor
    func testRenamedRegisterKeepsXrefsAndTypeAcrossSessions() async throws {
        let (model, function) = try await prepare("dbg.count_char")
        defer { model.closeFile() }
        let original = try XCTUnwrap(model.pseudoReferences["iVar1"])
        model.selectedVariable = "iVar1"
        model.perform(.rename)
        XCTAssertEqual(model.dialog, .renameVariable("iVar1"))
        try await model.edit(.renameVariable("iVar1"), text: "isDigit")
        model.dialog = nil
        try await waitForPseudocode(model)
        XCTAssertFalse(model.pseudocode.contains("iVar1"))
        XCTAssertTrue(model.pseudoVariables.contains("isDigit"))
        XCTAssertNil(model.pseudoReferences["iVar1"])

        model.selectedVariable = "isDigit"
        model.perform(.xrefs)
        XCTAssertEqual(model.dialog, .variableReferences)
        XCTAssertEqual(model.variableReferences.map(\.access), original.map(\.access))
        XCTAssertEqual(model.variableReferences.map(\.address), original.map(\.address))
        let lines = model.pseudocode.components(separatedBy: "\n")
        for ref in model.variableReferences {
            XCTAssertEqual(ref.name, "isDigit")
            XCTAssertNotNil(ref.range(in: lines[ref.line]))
        }
        model.dialog = nil
        model.perform(.setType)
        XCTAssertEqual(model.structDialog?.variable, "isDigit")
        let targets = try await model.engine.typeTargets(at: function.address)
        let local = try XCTUnwrap(targets.first { $0.name == "isDigit" })
        XCTAssertEqual(local.storage, .temporary)
        try await model.setStructure("WordStats *", on: local, in: function)
        model.structDialog = nil
        try await waitForPseudocode(model)
        XCTAssertNotNil(model.pseudocode.range(of: #"WordStats\s*\*\s*isDigit\s*;"#, options: .regularExpression))
        let fresh = try await reopen(model)
        defer { fresh.close() }
        let restored = try await fresh.decompile(at: function.address)
        XCTAssertEqual(restored.code, model.pseudocode)
        XCTAssertEqual(restored.references["isDigit"], model.pseudoReferences["isDigit"])
        let other = try await fresh.decompile(at: XCTUnwrap(model.info?.entry))
        XCTAssertTrue(other.variables.contains("iVar1"))
        XCTAssertFalse(other.variables.contains("isDigit"))

        let edited = try await model.engine.typeTargets(at: function.address)
        let assigned = try XCTUnwrap(edited.first { $0.name == "isDigit" })
        XCTAssertTrue(assigned.hasOverride)
        try await model.resetTemporary(assigned, in: function)
        try await waitForPseudocode(model)
        let reset = try await reopen(model)
        defer { reset.close() }
        let inferred = try await reset.decompile(at: function.address)
        XCTAssertFalse(inferred.code.contains("WordStats"))
        XCTAssertEqual(inferred.references["isDigit"]?.count, original.count)
        XCTAssertNil(inferred.references["iVar1"])
    }

    @MainActor
    func testRegisterTypeFollowsTheLocalAndResetsAcrossSessions() async throws {
        let (model, function) = try await prepare("dbg.count_char")
        defer { model.closeFile() }
        XCTAssertTrue(model.pseudoVariables.contains("iVar1"))
        XCTAssertEqual(model.pseudoReferences["iVar1"]?.count, 5)
        model.selectedVariable = "iVar1"
        model.perform(.setType)
        XCTAssertEqual(model.structDialog?.variable, "iVar1")
        let original = try await model.engine.typeTargets(at: function.address)
        let local = try XCTUnwrap(original.first { $0.name == "iVar1" })
        XCTAssertEqual(local.storage, .temporary)
        XCTAssertFalse(local.hasOverride)
        try await model.setStructure("WordStats *", on: local, in: function)
        try await waitForPseudocode(model)
        XCTAssertNotNil(model.pseudocode.range(of: #"WordStats\s*\*\s*iVar1\s*;"#, options: .regularExpression))
        XCTAssertTrue(model.pseudoVariables.contains("iVar1"))
        if ProcessInfo.processInfo.environment["ADI_TEST_NATIVE"] == "1" {
            XCTAssertTrue(model.displayOnlyTypes.isEmpty)
            XCTAssertTrue(model.pseudocode.contains("iVar1 != NULL"), model.pseudocode)
        }
        XCTAssertEqual(model.pseudoReferences["iVar1"]?.count, 5)

        let fresh = try await reopen(model)
        defer { fresh.close() }
        for engine in [model.engine, fresh] {
            let targets = try await engine.typeTargets(at: function.address)
            let assigned = try XCTUnwrap(targets.first { $0.name == local.name })
            XCTAssertTrue(assigned.hasOverride)
            XCTAssertEqual(assigned.type, "WordStats *")
            // The argument and the call result share the same physical register.
            XCTAssertEqual(targets.first { $0.name == "totals" }?.type, "Counts *")
            let code = try await engine.decompile(at: function.address).code
            XCTAssertTrue(code.contains("totals->digits"))
            XCTAssertNotNil(code.range(of: #"WordStats\s*\*\s*iVar1\s*;"#, options: .regularExpression))
            // main has a different temporary with the very same printed name.
            let other = try await engine.decompile(at: XCTUnwrap(model.info?.entry))
            XCTAssertTrue(other.code.contains("iVar1"))
            XCTAssertFalse(other.code.contains("WordStats"))
        }
        do {
            try await fresh.setLocalTypes([])
            XCTFail("Deleted a type still used by the restored register local")
        } catch is TypeIssue {}

        let targets = try await model.engine.typeTargets(at: function.address)
        let assigned = try XCTUnwrap(targets.first { $0.name == local.name })
        try await model.resetTemporary(assigned, in: function)
        try await waitForPseudocode(model)
        XCTAssertFalse(model.pseudocode.contains("WordStats"))
        let reset = try await reopen(model)
        defer { reset.close() }
        let restored = try await reset.typeTargets(at: function.address)
        let inferred = try XCTUnwrap(restored.first { $0.name == local.name })
        XCTAssertFalse(inferred.hasOverride)
        XCTAssertEqual(inferred.type, local.type)
        try await reset.setLocalTypes([])
    }

    @MainActor
    func testRetypingDynamicTemporaryDoesNotAffectOtherHashLocals() async throws {
        let (model, function) = try await prepare("dbg.count_words")
        defer { model.closeFile() }
        let targets = try await model.engine.typeTargets(at: function.address)
        let flag = try XCTUnwrap(targets.first { $0.name == "bVar3" })
        XCTAssertEqual(flag.storage, .temporary)
        try await model.setStructure("WordStats", on: flag, in: function)
        try await waitForPseudocode(model)
        XCTAssertNotNil(model.pseudocode.range(of: #"WordStats\s+bVar3\s*;"#, options: .regularExpression))
        let edited = try await model.engine.typeTargets(at: function.address)
        let assigned = try XCTUnwrap(edited.first { $0.name == flag.name })
        try await model.setStructure("const WordStats **", on: assigned, in: function)
        try await waitForPseudocode(model)

        let fresh = try await reopen(model)
        defer { fresh.close() }
        let restored = try await fresh.typeTargets(at: function.address)
        XCTAssertEqual(restored.filter(\.hasOverride).map(\.name), [flag.name])
        XCTAssertEqual(restored.first { $0.name == flag.name }?.type, "const WordStats **")
        let code = try await fresh.decompile(at: function.address).code
        XCTAssertNotNil(code.range(of: #"WordStats\s*\*\s*\*\s*bVar3\s*;"#, options: .regularExpression))
        XCTAssertTrue(code.contains("Counts CVar2;"))
    }
}
