import XCTest
@testable import ADI

final class WorkspaceTests: XCTestCase {
    private var info: BinaryInfo {
        BinaryInfo(format: "ELF", arch: "arm64", bits: 64, entry: 0x1000,
                   functions: [FunctionInfo(address: 0x1000, name: "main", size: 16, signature: "int main (int argc);"),
                               FunctionInfo(address: 0x1010, name: "sym._add", size: 16, signature: "int sym._add ();")],
                   sections: [SectionInfo(address: 0x1000, name: ".text", size: 32, permissions: "r-x"),
                              SectionInfo(address: 0x8000, name: ".data", size: 32, permissions: "rw-")],
                   imports: [], exports: [], symbols: [], decompilers: [.r2ghidra])
    }

    func testNavigationScaleSkipsGaps() {
        let scale = AddressScale(info: info)
        XCTAssertEqual(scale.address(0), 0x1000)
        XCTAssertEqual(scale.address(0.5), 0x8000)
        XCTAssertEqual(scale.address(1), 0x801f)
        XCTAssertEqual(scale.position(0x1010), 0.25)
        XCTAssertNil(scale.position(0x1020))
    }

    func testResolveAndRename() {
        var binary = info
        XCTAssertEqual(binary.resolve("main", relativeTo: 0), 0x1000)
        XCTAssertEqual(binary.resolve("_add", relativeTo: 0), 0x1010)
        XCTAssertEqual(binary.resolve(".data", relativeTo: 0), 0x8000)
        XCTAssertEqual(binary.resolve(".text:0000101A", relativeTo: 0), 0x101a)
        XCTAssertEqual(binary.resolve("+10", relativeTo: 0x1000), 0x1010)
        XCTAssertEqual(binary.resolve("-0x10", relativeTo: 0x1000), 0xff0)
        XCTAssertNil(binary.resolve("-1", relativeTo: 0))
        XCTAssertNil(binary.resolve("+1", relativeTo: .max))
        binary.renameFunction(0, to: "i")
        binary.renameFunction(0, to: "start")
        XCTAssertEqual(binary.functions[0].signature, "int start (int argc);")
    }

    func testHistoryBranches() {
        var history = NavigationHistory()
        let a = Location(address: 0x1000, tab: .disassembly)
        let b = Location(address: 0x1010, tab: .pseudo)
        let c = Location(address: 0x8000, tab: .hex)
        history.visit(from: a, to: a)
        XCTAssertEqual(history.previous, [])
        history.visit(from: a, to: b)
        XCTAssertEqual(history.move(from: b, forward: false), a)
        XCTAssertEqual(history.move(from: a, forward: true), b)
        XCTAssertEqual(history.move(from: b, forward: false), a)
        history.visit(from: a, to: c)
        XCTAssertNil(history.move(from: c, forward: true))
        XCTAssertEqual(history.move(from: c, forward: false), a)
    }

    @MainActor
    func testChangingDecompilerInvalidatesOnlyPseudocode() async {
        let original = DecompilerBackend.preferred
        let model = Workspace()
        defer {
            model.closeFile()
            DecompilerBackend.preferred = original
        }
        var loaded = info
        loaded.decompilers.insert(.kuna)
        model.info = loaded
        model.tabs = [.pseudo]
        model.tab = .pseudo
        model.address = 0x1004
        let previous = Location(address: 0x1010, tab: .disassembly)
        model.history.visit(from: previous, to: model.location)
        let old = VariableReference(name: "arg1", line: 1, column: 3, address: model.address, access: .read)
        model.pseudocode = "old(arg1)"
        model.lineAddresses = [1: model.address]
        model.pseudoVariables = [old.name]
        model.pseudoReferences = [old.name: [old]]
        model.selectedReference = old
        model.selectedVariable = old.name
        model.variableJump = VariableJump(reference: old)
        model.viewErrors = [.pseudo: "stale", .hex: "keep"]

        model.selectDecompiler(.kuna)
        XCTAssertEqual(DecompilerBackend.selected(for: loaded), .kuna)
        XCTAssertEqual(model.location, Location(address: 0x1004, tab: .pseudo))
        XCTAssertEqual(model.history.previous, [previous])
        XCTAssertEqual(model.loadingViews, [.pseudo])
        XCTAssertEqual(model.viewErrors, [.hex: "keep"])
        XCTAssertTrue(model.pseudocode.isEmpty)
        XCTAssertTrue(model.lineAddresses.isEmpty)
        XCTAssertTrue(model.pseudoVariables.isEmpty)
        XCTAssertTrue(model.pseudoReferences.isEmpty)
        XCTAssertNil(model.selectedReference)
        XCTAssertNil(model.selectedVariable)
        XCTAssertNil(model.variableJump)

        model.selectDecompiler(.r2ghidra)
        XCTAssertEqual(model.decompiler, .r2ghidra)
        XCTAssertEqual(DecompilerBackend.selected(for: loaded), .r2ghidra)
        XCTAssertEqual(model.loadingViews, [.pseudo])
    }

    @MainActor
    func testUnavailableDecompilerAndKunaActions() async throws {
        let original = DecompilerBackend.preferred
        let model = Workspace()
        defer {
            model.closeFile()
            DecompilerBackend.preferred = original
        }
        model.info = info
        model.address = 0x1000
        model.selectDecompiler(.kuna)
        XCTAssertEqual(model.failure, DecompilerBackend.kuna.unavailableMessage)
        XCTAssertEqual(DecompilerBackend.preferred, original)
        XCTAssertEqual(model.decompiler, .r2ghidra)

        model.failure = nil
        model.info?.decompilers.insert(.kuna)
        model.selectDecompiler(.kuna)
        XCTAssertTrue(model.loadingViews.isEmpty)
        XCTAssertTrue(model.canRename)
        XCTAssertTrue(model.canSetType)
        model.tab = .pseudo
        XCTAssertFalse(model.canRename)
        XCTAssertFalse(model.canSetType)
        model.showStructTypes(variable: "a0")
        XCTAssertNil(model.structDialog)
        for address: UInt64? in [nil, 0x1014, 0x4000] {
            model.selectedFunction = VariableReference(name: "sym._add", line: 1, column: 4, address: address, access: .read)
            XCTAssertFalse(model.canSetType)
            XCTAssertFalse(model.canRename)
        }
        model.selectedFunction = VariableReference(name: "main", line: 0, column: 4, address: 0x1000, access: .declaration)
        XCTAssertTrue(model.canSetType)
        model.perform(.setType)
        let declaration = try XCTUnwrap(model.typeDialog)
        guard case .function(let current) = declaration.operation else { return XCTFail("Expected a prototype") }
        XCTAssertEqual(current.address, 0x1000)
        model.typeDialog = nil
        let call = VariableReference(name: "sub_1010", line: 1, column: 4, address: 0x1010, access: .read)
        model.selectedFunction = call
        XCTAssertTrue(model.canSetType)
        model.perform(.setType)
        let dialog = try XCTUnwrap(model.typeDialog)
        guard case .function(let target) = dialog.operation else { return XCTFail("Expected a prototype") }
        XCTAssertEqual(target.address, 0x1010)
        XCTAssertNil(model.structDialog)
        model.typeDialog = nil
        model.perform(.rename)
        XCTAssertEqual(model.dialog, .rename)
        XCTAssertEqual(model.dialogAddress, 0x1010)
        model.dialog = nil
        model.perform(.xrefs)
        XCTAssertEqual(model.dialog, .references)
        XCTAssertEqual(model.dialogAddress, 0x1010)
        model.dialog = nil
        model.followSymbol(call.name)
        XCTAssertEqual(model.location, Location(address: 0x1010, tab: .pseudo))
    }

    @MainActor
    func testKunaLocalActionsAndMemberPrecedence() async {
        let original = DecompilerBackend.preferred
        let model = Workspace()
        defer {
            model.closeFile()
            DecompilerBackend.preferred = original
        }
        model.info = info
        model.info?.decompilers = [.kuna]
        model.address = 0x1004
        model.selectDecompiler(.kuna)
        model.tab = .pseudo
        let local = VariableReference(name: "v3", line: 1, column: 2, address: model.address, access: .read)
        model.selectedVariable = local.name
        model.selectedReference = local
        model.pseudoReferences = [local.name: [local]]
        model.perform(.rename)
        XCTAssertEqual(model.dialog, .renameVariable(local.name))
        XCTAssertEqual(model.dialogAddress, 0x1000)
        model.dialog = nil
        model.perform(.setType)
        XCTAssertEqual(model.structDialog?.variable, local.name)
        XCTAssertNil(model.typeDialog)
        model.structDialog = nil

        let field = MemberKey(owner: "WordStats", name: "digitCount")
        let ref = VariableReference(name: field.name, line: 1, column: 6, address: model.address, access: .read)
        model.selectedMember = field
        model.selectedReference = ref
        XCTAssertFalse(model.canRename, "A stale member must not redirect N to its base.")
        XCTAssertFalse(model.canSetType, "A stale member must not redirect Y to its base.")
        model.pseudoMembers = [field: [ref]]
        XCTAssertTrue(model.canRename)
        model.perform(.rename)
        XCTAssertEqual(model.dialog, .renameMember(field))
        model.dialog = nil
        model.perform(.xrefs)
        XCTAssertEqual(model.dialog, .memberReferences(field))
        model.dialog = nil
        model.perform(.setType)
        XCTAssertEqual(model.dialog, .setMemberType(field))
        XCTAssertNil(model.structDialog)
        XCTAssertNil(model.typeDialog)
        model.dialog = nil
        model.selectedVariable = nil
        XCTAssertTrue(model.canSetType, "A resolved field does not require a named base.")
        model.selectedMember = nil
        model.selectedVariable = local.name
        model.selectedReference = local
        model.perform(.setType)
        XCTAssertEqual(model.structDialog?.variable, local.name)
    }

    @MainActor
    func testLocalTypesRequiresACurrentMemberAndNeverFallsBackToTheFunction() async throws {
        let model = Workspace()
        defer { model.closeFile() }
        model.info = info
        model.tab = .types
        model.address = 0x1004
        let key = MemberKey(owner: "WordStats", name: "digitCount")
        let other = MemberKey(owner: "Other", name: key.name)
        model.types = [key, other].map { field in
            TypeInfo(name: field.owner, kind: "Struct", size: 4,
                     declaration: "struct \(field.owner) { int digitCount; };",
                     members: [.init(key: field, offset: 0, size: 4)])
        }
        XCTAssertFalse(model.canSetType)
        model.selectedTypeMember = MemberKey(owner: "Deleted", name: key.name)
        XCTAssertFalse(model.canSetType)
        model.selectedTypeMember = key
        model.loadingViews.insert(.types)
        XCTAssertFalse(model.canSetType)
        model.loadingViews.remove(.types)
        model.viewErrors[.types] = "Failed to load types"
        XCTAssertFalse(model.canSetType)
        model.viewErrors[.types] = nil
        XCTAssertTrue(model.canSetType)
        model.perform(.setType, at: model.address)
        XCTAssertNotNil(model.typeDialog, "An explicit function action still targets its prototype.")
        model.typeDialog = nil
        model.address = 0x8000
        XCTAssertNil(model.function)
        model.perform(.setType)
        let dialog = try XCTUnwrap(model.dialog)
        XCTAssertEqual(dialog, .setMemberType(key))
        XCTAssertNil(model.typeDialog)
        XCTAssertNil(model.structDialog)
        model.selectedTypeMember = other
        do {
            try await model.edit(dialog, text: "float")
            XCTFail("Edited a stale member")
        } catch is TypeIssue {}
    }

    @MainActor
    func testAssemblyFieldActionsRequireTheCurrentOperand() async throws {
        let model = Workspace()
        defer { model.closeFile() }
        model.info = info
        model.graphEnabled = false
        model.address = 0x1004
        let key = MemberKey(owner: "WordStats", name: "digitCount")
        let field = AssemblyToken(text: key.name, member: key)
        let row = Instruction(address: model.address, bytes: "080840b9", opcode: "ldr w8, [x0,#WordStats.digitCount]",
                              type: "load", comment: "", stackVariableNames: [key.name], pointerMember: key)
        model.instructions = [row]
        model.selectOperand(at: row.address, token: field)
        XCTAssertEqual(CodeListing.typeMenuTitle(for: field, arm: true) { _ in true }, "Set type for WordStats.digitCount…")
        XCTAssertTrue(model.canRename && model.canSetType)
        // Explicit function actions from another pane bypass the field.
        model.perform(.setType, at: row.address)
        XCTAssertNotNil(model.typeDialog)
        XCTAssertNil(model.dialog)
        model.typeDialog = nil
        model.loadingViews.insert(.disassembly)
        XCTAssertFalse(model.canRename)
        XCTAssertFalse(model.canSetType)
        model.loadingViews.remove(.disassembly)
        model.perform(.setType)
        let dialog = try XCTUnwrap(model.dialog)
        XCTAssertEqual(dialog, .setMemberType(key))
        model.instructions[0].pointerMember = MemberKey(owner: "Other", name: key.name)
        XCTAssertFalse(model.canRename)
        XCTAssertFalse(model.canSetType)
        do {
            try await model.edit(dialog, text: "int")
            XCTFail("The selected operand changed while the editor was open.")
        } catch is TypeIssue {}
    }

    @MainActor
    func testGhidraFieldAndBaseHaveSeparateTypeActions() async throws {
        let model = Workspace()
        defer { model.closeFile() }
        model.info = info
        model.address = 0x1004
        model.tab = .pseudo
        let key = MemberKey(owner: "WordStats", name: "digitCount")
        let base = VariableReference(name: "stats", line: 0, column: 0, address: model.address, access: .read)
        for op in ["->", "."] {
            let field = VariableReference(name: key.name, line: 0, column: base.name.count + op.count,
                                          address: model.address, access: .read)
            model.pseudocode = base.name + op + key.name
            model.pseudoMembers = [key: [field]]
            func click(_ column: Int) {
                let hit = PseudocodeMapping.selection(at: column, in: model.pseudocode, onLine: 0, names: [base.name],
                                                      variables: [base.name: [base]], members: model.pseudoMembers)
                model.selectedMember = hit.member
                model.selectedReference = hit.reference
                model.selectedVariable = hit.variable
            }
            click(field.column + 2)
            XCTAssertEqual(model.selectedVariable, base.name)
            XCTAssertTrue(model.canSetType)
            model.perform(.setType)
            let dialog = try XCTUnwrap(model.dialog)
            XCTAssertEqual(dialog, .setMemberType(key))
            XCTAssertEqual(model.dialogAddress, 0x1000)
            XCTAssertNil(model.structDialog)
            XCTAssertNil(model.typeDialog)
            model.selectedVariable = nil
            XCTAssertTrue(model.canSetType, "A member reached through X can have no named base.")
            model.selectedVariable = base.name
            model.selectedReference = base
            XCTAssertFalse(model.canSetType)
            do {
                try await model.edit(dialog, text: "int")
                XCTFail("Accepted an obsolete field selection")
            } catch is TypeIssue {}
            model.dialog = nil
            click(1)
            model.perform(.setType)
            XCTAssertEqual(model.structDialog?.variable, base.name)
            XCTAssertNil(model.dialog)
            model.structDialog = nil
        }
    }

    @MainActor
    private func loadKunaWordCount(into model: Workspace) async throws -> (BinaryInfo, URL, URL) {
        let env = ProcessInfo.processInfo.environment
        guard env["ADI_KUNA"] != nil, let sample = env["ADI_SAMPLE"] else {
            throw XCTSkip("Set ADI_KUNA and ADI_SAMPLE to test Kuna edits on WordCount.")
        }
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("Word Count")
        let document = binary.appendingPathExtension("adi")
        try files.copyItem(at: URL(fileURLWithPath: sample), to: binary)
        let loaded = try await model.engine.open(binary)
        model.info = loaded
        model.binary = binary
        model.database = try Database(binary: binary)
        model.databaseURL = document
        return (loaded, binary, document)
    }

    @MainActor
    func testKunaRenameTypeMemberSearchAndReopen() async throws {
        let original = DecompilerBackend.preferred
        let model = Workspace()
        defer {
            model.closeFile()
            DecompilerBackend.preferred = original
        }
        let (loaded, binary, document) = try await loadKunaWordCount(into: model)
        let function = try XCTUnwrap(loaded.functions.first { $0.name.hasSuffix("count_char") })
        model.address = function.address
        model.selectDecompiler(.kuna)
        let source = "struct WordStats { unsigned int words; unsigned int letters; unsigned int digitCount; };"
        try await model.applyType(TypeDialog(operation: .add, source: ""), source: source)
        model.show(.pseudo)
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.loading)
        XCTAssertNil(model.viewError)
        let targets = try await model.engine.kunaTargets(at: function.address)
        let arg = try XCTUnwrap(targets.first { $0.storage == .parameter(0) })
        model.selectedVariable = arg.name
        model.selectedReference = model.pseudoReferences[arg.name]?.last
        model.perform(.rename)
        let dialog = try XCTUnwrap(model.dialog)
        XCTAssertEqual(dialog, .renameVariable(arg.name))
        try await model.edit(dialog, text: "stats")
        model.dialog = nil
        XCTAssertEqual(model.selectedVariable, "stats")
        XCTAssertEqual(model.variableJump?.reference, model.pseudoReferences["stats"]?.last)
        model.perform(.setType)
        XCTAssertEqual(model.structDialog?.variable, "stats")
        let renamed = try await model.engine.kunaTargets(at: function.address)
        try await model.setStructure("WordStats *", on: XCTUnwrap(renamed.first { $0.name == "stats" }), in: function)
        model.structDialog = nil
        let key = MemberKey(owner: "WordStats", name: "digitCount")
        XCTAssertTrue(model.pseudocode.contains("stats->digitCount"))
        let accesses = try XCTUnwrap(model.pseudoMembers[key])
        XCTAssertEqual(accesses.map(\.access), [.write, .read])
        model.selectedMember = key
        model.perform(.xrefs)
        XCTAssertEqual(model.dialog, .memberReferences(key))
        var results = MemberResults()
        try await model.searchMembers(key) { results = $0 }
        let hits = results.hits.filter { $0.function.address == function.address }
        XCTAssertEqual(hits.map(\.reference), accesses)
        model.dialog = nil
        let hit = try XCTUnwrap(hits.last)
        model.jumpToMember(key, hit: hit)
        XCTAssertEqual(model.variableJump?.reference, hit.reference)

        // The read is the second occurrence on the same line. The new name
        // shifts its column, and N must keep this occurrence selected.
        let range = try XCTUnwrap(model.pseudocode.range(of: key.name, options: .backwards))
        let token = PseudocodeMapping.selection(at: range.lowerBound.utf16Offset(in: model.pseudocode),
                                               in: model.pseudocode, onLine: hit.reference.line,
                                               names: model.pseudoVariables, variables: model.pseudoReferences,
                                               members: model.pseudoMembers, functions: model.pseudoFunctions)
        XCTAssertEqual(token.member, key)
        XCTAssertEqual(token.reference, hit.reference)
        XCTAssertEqual(token.variable, "stats")
        model.selectedVariable = token.variable
        model.types = try await model.engine.types()
        let newKey = MemberKey(owner: key.owner, name: "numberOfDigits")
        model.perform(.rename)
        let renameField = try XCTUnwrap(model.dialog)
        XCTAssertEqual(renameField, .renameMember(key))
        try await model.edit(renameField, text: newKey.name)
        model.dialog = nil
        XCTAssertNil(model.pseudoMembers[key])
        let renamedAccesses = try XCTUnwrap(model.pseudoMembers[newKey])
        XCTAssertEqual(renamedAccesses.map(\.access), [.write, .read])
        XCTAssertEqual(model.selectedMember, newKey)
        XCTAssertEqual(model.selectedVariable, "stats")
        XCTAssertEqual(model.selectedReference, renamedAccesses.last)
        XCTAssertEqual(model.variableJump?.member, newKey)
        XCTAssertEqual(model.variableJump?.reference, renamedAccesses.last)
        let layout = try XCTUnwrap(model.types?.first { $0.name == key.owner })
        XCTAssertTrue(layout.members.contains { $0.key == newKey })
        XCTAssertFalse(layout.members.contains { $0.key == key })
        model.perform(.xrefs)
        XCTAssertEqual(model.dialog, .memberReferences(newKey))
        try await model.searchMembers(newKey) { results = $0 }
        let newHits = results.hits.filter { $0.function.address == function.address }
        XCTAssertEqual(newHits.map(\.reference), renamedAccesses)
        XCTAssertTrue(newHits.allSatisfy { $0.context.contains("stats->numberOfDigits") })
        try await model.searchMembers(key) { results = $0 }
        XCTAssertTrue(results.hits.isEmpty)
        model.dialog = nil

        model.perform(.setType)
        let setFieldType = try XCTUnwrap(model.dialog)
        XCTAssertEqual(setFieldType, .setMemberType(newKey))
        XCTAssertNil(model.structDialog)
        let before = try await model.engine.memberType(for: newKey)
        XCTAssertEqual(before, "unsigned int")
        let previousEdits = model.database?.typeEdits
        do {
            try await model.edit(setFieldType, text: "int; int unexpected")
            XCTFail("A field type cannot introduce another member.")
        } catch is TypeIssue {}
        XCTAssertEqual(model.database?.typeEdits, previousEdits)
        XCTAssertEqual(model.selectedReference, renamedAccesses.last)
        try await model.edit(setFieldType, text: "int")
        model.dialog = nil
        let after = try await model.engine.memberType(for: newKey)
        XCTAssertEqual(after, "int")
        let typedAccesses = try XCTUnwrap(model.pseudoMembers[newKey])
        XCTAssertEqual(typedAccesses.map(\.access), [.write, .read])
        XCTAssertEqual(model.selectedMember, newKey)
        XCTAssertEqual(model.selectedVariable, "stats")
        XCTAssertEqual(model.variableJump?.member, newKey)
        XCTAssertEqual(model.variableJump?.reference, typedAccesses.last)
        let updated = try XCTUnwrap(model.types?.first { $0.name == key.owner })
        XCTAssertNotEqual(updated.declaration, layout.declaration)
        XCTAssertEqual(updated.members.map(\.offset), layout.members.map(\.offset))

        let saved = try Database.read(document)
        XCTAssertNil(saved.variableNames)
        XCTAssertNil(saved.typeEdits?.signatures[function.address])
        let definitions = try XCTUnwrap(saved.typeEdits).declarations.map(LocalDeclaration.init)
        XCTAssertEqual(definitions.first { $0.name == key.owner }?.members, ["words", "letters", newKey.name])
        let fresh = R2Engine()
        defer { fresh.close() }
        let reopened = try await fresh.open(binary, restoring: saved)
        XCTAssertTrue(reopened.warnings.isEmpty, "\(reopened.warnings)")
        let restoredType = try await fresh.memberType(for: newKey)
        XCTAssertEqual(restoredType, "int")
        let restored = try await fresh.decompile(at: function.address, using: .kuna)
        XCTAssertEqual(restored.code, model.pseudocode)
        XCTAssertEqual(restored.memberReferences[newKey], typedAccesses)
        XCTAssertNil(restored.memberReferences[key])
        let typed = try await model.engine.kunaTargets(at: function.address)
        let target = try XCTUnwrap(typed.first { $0.name == "stats" })
        XCTAssertTrue(target.hasOverride)
        try await model.updateKunaType(nil, on: target, in: function)
        XCTAssertNil(model.pseudoMembers[newKey])
        XCTAssertTrue(model.pseudoVariables.contains("stats"))
        XCTAssertNil(model.failure)
    }

    #if os(macOS) && arch(arm64)
    @MainActor
    func testKunaEditCalleePrototypeKeepsCallSelectedAndReopens() async throws {
        let original = DecompilerBackend.preferred
        let model = Workspace()
        defer {
            model.closeFile()
            DecompilerBackend.preferred = original
        }
        let (loaded, binary, document) = try await loadKunaWordCount(into: model)
        let caller = try XCTUnwrap(loaded.functions.first { $0.name.hasSuffix("_count_char") })
        let callee = try XCTUnwrap(loaded.functions.first { $0.name.hasSuffix("_is_digit") })
        // Y should prefill a prior Kuna argument rename, then replace it with
        // the explicit prototype so the old name cannot return on reopen.
        let arguments = try await model.engine.kunaTargets(at: callee.address)
        let originalArgument = try XCTUnwrap(arguments.first { $0.storage == .parameter(0) })
        let renamed = try await model.engine.renameKunaVariable(at: callee.address, from: originalArgument.name, to: "selectedByte")
        model.database?.setKunaEdits(renamed.edits, at: callee.address)
        model.address = caller.address
        model.selectDecompiler(.kuna)
        model.show(.pseudo)
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.loading)
        XCTAssertNil(model.viewError)
        let call = try XCTUnwrap(model.pseudoFunctions.values.joined().first {
            $0.access == .read && $0.address == callee.address
        }, model.pseudocode)
        let site = try XCTUnwrap(model.lineAddresses[call.line])
        model.select(site, in: .pseudo)
        model.selectedFunction = call
        model.perform(.setType)
        let editor = try XCTUnwrap(model.typeDialog)
        guard case .function(let target) = editor.operation else { return XCTFail("Expected a prototype") }
        XCTAssertEqual(target, callee)
        let prefill = try FunctionDeclaration(await model.engine.prototypeSource(for: target, using: .kuna))
        XCTAssertTrue(prefill.name.hasSuffix("is_digit"))
        XCTAssertEqual(prefill.parameters.first?.name, "selectedByte")
        try await model.applyType(editor, source: "bool _is_digit(unsigned char value);")
        model.typeDialog = nil
        XCTAssertNil(model.failure)
        XCTAssertNil(model.viewError)
        XCTAssertEqual(model.address, site)
        XCTAssertEqual(model.function, caller)
        XCTAssertEqual(model.selectedFunction?.address, callee.address)
        XCTAssertEqual(model.variableJump?.reference, model.selectedFunction)
        XCTAssertEqual(model.variableJump?.isFunction, true)

        let saved = try Database.read(document)
        XCTAssertNil(saved.typeEdits?.signatures[caller.address])
        XCTAssertNil(saved.kunaEdits?[callee.address])
        let source = try XCTUnwrap(saved.typeEdits?.signatures[callee.address])
        let signature = try FunctionDeclaration(source)
        XCTAssertEqual(signature.returnType, "bool")
        XCTAssertEqual(signature.parameters.first?.name, "value")
        let fresh = R2Engine()
        defer { fresh.close() }
        let reopened = try await fresh.open(binary, restoring: saved)
        XCTAssertTrue(reopened.warnings.isEmpty, "\(reopened.warnings)")
        let restoredCaller = try await fresh.decompile(at: caller.address, using: .kuna)
        XCTAssertEqual(restoredCaller.code, model.pseudocode)
        let restoredCallee = try await fresh.decompile(at: callee.address, using: .kuna)
        let parameter = try XCTUnwrap(restoredCallee.kunaTargets.first { $0.storage == .parameter(0) })
        XCTAssertEqual(parameter.name, "value")
        let reopenedSource = try FunctionDeclaration(await fresh.prototypeSource(for: callee, using: .kuna))
        XCTAssertEqual(reopenedSource.parameters.first?.type, "unsigned char")
        if reopened.info.decompilers.contains(.r2ghidra) {
            let ghidra = try await fresh.decompile(at: callee.address, using: .r2ghidra)
            XCTAssertTrue(ghidra.code.contains("_is_digit(unsigned char value)"), ghidra.code)
        }
    }

    @MainActor
    func testKunaRenameAndRetypeMergedLocalAfterTypingArgv() async throws {
        let original = DecompilerBackend.preferred
        let model = Workspace()
        defer {
            model.closeFile()
            DecompilerBackend.preferred = original
        }
        let (loaded, binary, document) = try await loadKunaWordCount(into: model)
        try XCTSkipUnless(loaded.arch == "arm64", "WordCount's merged local is specific to ARM64.")
        let function = try XCTUnwrap(loaded.function(at: loaded.entry))
        model.address = function.address
        model.selectDecompiler(.kuna)
        model.show(.pseudo)
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.loading)
        XCTAssertNil(model.viewError)

        func selectDeclaration(_ name: String) throws {
            let ref = try XCTUnwrap(model.pseudoReferences[name]?.first { $0.access == .declaration }, model.pseudocode)
            model.jumpToVariableReference(ref)
            XCTAssertEqual(model.selectedReference, ref)
        }
        func rename(_ name: String, to replacement: String) async throws {
            try selectDeclaration(name)
            model.perform(.rename)
            let dialog = try XCTUnwrap(model.dialog)
            XCTAssertEqual(dialog, .renameVariable(name))
            try await model.edit(dialog, text: replacement)
            model.dialog = nil
            XCTAssertEqual(model.selectedVariable, replacement)
            XCTAssertNil(model.pseudoReferences[name])
        }
        func setType(_ type: String, on name: String) async throws {
            try selectDeclaration(name)
            model.perform(.setType)
            XCTAssertEqual(model.structDialog?.variable, name)
            let targets = try await model.engine.kunaTargets(at: function.address)
            let target = try XCTUnwrap(targets.first { $0.name == name })
            try await model.updateKunaType(type, on: target, in: function)
            model.structDialog = nil
        }

        // Typing argv merges s1 and v2 into a new local absent from the original analysis.
        XCTAssertNil(model.pseudoReferences["v1"])
        try await setType("char **", on: "a1")
        try await rename("a1", to: "argv")
        try await rename("a0", to: "argc")
        XCTAssertEqual(model.pseudoReferences["v1"]?.count, 5, model.pseudocode)
        XCTAssertNotNil(model.pseudoReferences["v3"])
        try await rename("v1", to: "inputText")
        let refs = try XCTUnwrap(model.pseudoReferences["inputText"])
        XCTAssertEqual(refs.count, 5)
        let lines = model.pseudocode.components(separatedBy: "\n")
        for ref in refs {
            XCTAssertTrue(lines.indices.contains(ref.line) && ref.range(in: lines[ref.line]) != nil)
        }
        try await setType("unsigned char *", on: "inputText")
        try await rename("argc", to: "argumentCount")
        XCTAssertNil(model.failure)

        let fresh = R2Engine()
        defer { fresh.close() }
        _ = try await fresh.open(binary, restoring: Database.read(document))
        let restored = try await fresh.decompile(at: function.address, using: .kuna)
        XCTAssertTrue(restored.unresolvedTypes.isEmpty)
        XCTAssertEqual(restored.code, model.pseudocode)
        XCTAssertEqual(restored.references["inputText"]?.count, 5)
        XCTAssertNotNil(restored.references["argumentCount"])
        XCTAssertEqual(restored.kunaTargets.first { $0.name == "argv" }?.type, "char **")
        let local = try XCTUnwrap(restored.kunaTargets.first { $0.name == "inputText" })
        XCTAssertTrue(local.hasOverride)
        XCTAssertEqual(local.type, "unsigned char *")
    }
    #endif

    func testDatabaseRoundTripAndChangedBinary() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("input").resolvingSymlinksInPath()
        let saved = directory.appendingPathComponent("snapshot.r2ida")
        try Data([0,1,2]).write(to: input)
        var db = try Database.load(input).1
        db.names[0x1000] = "my_name"
        db.comments[0x1004] = "☕\nSee also init"
        try db.save(to: saved)
        XCTAssertEqual(try Database.load(saved).1, db)
        try Data([0,1,2,3]).write(to: input)
        XCTAssertThrowsError(try Database.load(saved))
    }
}
