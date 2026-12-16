#if os(Linux)
import Foundation
import XCTest
@testable import ADI

final class LinuxEngineSmokeTests: XCTestCase {
    /// Build a native ELF on each architecture. A space in the path also
    /// exercises the argument handling in the Linux r2 subprocess.
    private func compileWordCount(debugInfo: Bool = true) throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("Word Count")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        compiler.arguments = ["clang", debugInfo ? "-g" : "-g0", "-O0", root.appendingPathComponent("Examples/WordCount.c").path,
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
        XCTAssertTrue(info.decompilers.contains(.r2ghidra), "Install r2ghidra for the same radare2 installation as ADI.")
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
    private func waitForDesktop(_ model: LinuxWorkspace, expectingEditError: Bool = false) async throws {
        for _ in 0..<500 {
            if model.opening == nil && model.loadingViews.isEmpty && !model.saving {
                XCTAssertEqual(model.error, "")
                if expectingEditError { XCTAssertFalse(model.editError.isEmpty) }
                else { XCTAssertEqual(model.editError, "") }
                XCTAssertTrue(model.failedViews.isEmpty, "\(model.failedViews)")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TypeIssue("Timed out waiting for ADI to load the sample.")
    }

    @MainActor
    private func loadGhidraFields(in model: LinuxWorkspace) async throws -> (FunctionInfo, URL) {
        let binary = try compileWordCount(debugInfo: false)
        let document = binary.appendingPathExtension("adi")
        var database = try Database(binary: binary)
        database.typeEdits = TypeEdits(declarations: ["struct WordStats { int words; int letters; int digitCount; };"])
        try database.save(to: document)
        model.open(document)
        try await waitForDesktop(model)
        let function = try XCTUnwrap(model.info?.functions.first { $0.displayName == "count_char" })
        model.selectDecompiler(.r2ghidra)
        model.select(function.address)
        model.prompt(.prototype(function), "void count_char(WordStats *stats, int c);")
        model.submit()
        try await waitForDesktop(model)
        return (function, document)
    }

    @MainActor
    func testLocalTypesMemberSearchAndJumpWithPDCSelected() async throws {
        let previous = DecompilerBackend.preferred
        let model = LinuxWorkspace()
        defer {
            model.close()
            DecompilerBackend.preferred = previous
        }
        let (function, _) = try await loadGhidraFields(in: model)
        model.selectDecompiler(.pdc)
        model.display(.types)
        try await waitForDesktop(model)
        let key = MemberKey(owner: "WordStats", name: "digitCount")
        let record = try XCTUnwrap(model.types.first { $0.name == key.owner })
        model.selectType(record, member: key)
        model.xrefs()
        await model.searchTask?.value
        XCTAssertEqual(model.decompiler, .pdc)
        let hits = try XCTUnwrap(model.memberHits)
        let (row, hit) = try XCTUnwrap(zip(model.hits, hits).first { $0.1.function.address == function.address })
        model.followReference(row, memberHit: hit)
        try await waitForDesktop(model)
        XCTAssertEqual(model.tab, .pseudo)
        XCTAssertEqual(model.decompiler, .r2ghidra)
        XCTAssertEqual(model.member, key)
        XCTAssertEqual(model.reference, hit.reference)
        XCTAssertEqual(DecompilerBackend.preferred, .pdc)
    }

    @MainActor
    func testNavigationPreservesTheByteAndEditsTheInstruction() async throws {
        let binary = try compileWordCount()
        let document = binary.appendingPathExtension("adi")
        try Database(binary: binary).save(to: document)
        let model = LinuxWorkspace()
        defer { model.close() }
        model.open(document)
        try await waitForDesktop(model)
        let info = try XCTUnwrap(model.info)
        let instruction = try XCTUnwrap(model.blocks.flatMap(\.instructions).first { $0.contains($0.address + 1) })
        let scale = AddressScale(info: info)
        let position = try XCTUnwrap(scale.position(instruction.address + 1))
        let target = try XCTUnwrap(scale.destination(position, in: info, from: .disassembly))
        model.navigate(target.address, in: target.tab)
        try await waitForDesktop(model)
        model.toggleBreakpoint()
        XCTAssertEqual(model.debugger.breakpoints, [instruction.address])
        model.editComment()
        model.text = "At the instruction"
        model.submit()
        try await waitForDesktop(model)
        XCTAssertEqual(model.address, instruction.address + 1)
        XCTAssertEqual(model.database?.comments[instruction.address], "At the instruction")
        XCTAssertNil(model.database?.comments[model.address])
        model.editComment()
        XCTAssertEqual(model.text, "At the instruction")
    }

    @MainActor
    func testLocalTypesFieldEditsWithoutFunctionRefreshSplitsAndPersist() async throws {
        let previous = DecompilerBackend.preferred
        let model = LinuxWorkspace()
        defer {
            model.close()
            DecompilerBackend.preferred = previous
        }
        let (function, document) = try await loadGhidraFields(in: model)
        let signature = model.database?.typeEdits?.signatures[function.address]
        let key = MemberKey(owner: "WordStats", name: "digitCount")
        if model.info?.decompilers.contains(.kuna) == true { model.selectDecompiler(.kuna) }
        model.navigate(0, in: .types)
        try await waitForDesktop(model)
        XCTAssertNil(model.function)
        let record = try XCTUnwrap(model.types.first { $0.name == key.owner })
        model.selectType(record, member: key)
        model.setType()
        await model.searchTask?.value
        guard case .fieldType(let field) = model.edit else { return XCTFail("Missing Local Types field editor") }
        XCTAssertEqual(field, key)
        XCTAssertEqual(model.text, "int")
        let index = model.memberIndex
        model.text = "uint32_t"
        model.submit()
        try await waitForDesktop(model)
        XCTAssertFalse(index === model.memberIndex)
        XCTAssertEqual(model.selectedTypeID, record.id)
        XCTAssertEqual(model.selectedTypeField, key)
        XCTAssertTrue(model.types.contains { $0.id == record.id && $0.declaration.contains("uint32_t digitCount") })

        model.selectDecompiler(.r2ghidra)
        model.navigate(function.address, in: .disassembly)
        model.place(.view(.pseudo), at: .site(.right))
        model.place(.view(.types), at: .site(.bottom))
        try await waitForDesktop(model)
        model.selectType(try XCTUnwrap(model.types.first { $0.id == record.id }), member: key)
        model.rename()
        let renamed = MemberKey(owner: key.owner, name: "digits")
        model.text = renamed.name
        model.submit()
        try await waitForDesktop(model)
        XCTAssertEqual(model.selectedTypeField, renamed)
        model.setType()
        await model.searchTask?.value
        XCTAssertEqual(model.text, "uint32_t")
        model.text = "unsigned int"
        model.submit()
        try await waitForDesktop(model)
        XCTAssertEqual(model.selectedTypeField, renamed)
        XCTAssertNotNil(model.code?.memberReferences[renamed])
        if model.info?.isARM == true, model.info?.bits == 64 {
            XCTAssertTrue(model.blocks.flatMap(\.instructions).contains { $0.pointerMember == renamed })
        }
        let saved = try Database.read(document)
        XCTAssertEqual(saved.typeEdits?.signatures[function.address], signature)
        XCTAssertTrue(saved.typeEdits?.declarations.contains { $0.contains("unsigned int digits;") } == true)
    }

    @MainActor
    func testGhidraFieldTypeTargetsTheClickedMemberAndPersists() async throws {
        let previous = DecompilerBackend.preferred
        let model = LinuxWorkspace()
        defer {
            model.close()
            DecompilerBackend.preferred = previous
        }
        let (function, document) = try await loadGhidraFields(in: model)
        model.navigate(function.address, in: .pseudo)
        try await waitForDesktop(model)
        let code = try XCTUnwrap(model.code)
        let key = MemberKey(owner: "WordStats", name: "digitCount")
        let hit = try XCTUnwrap(code.memberReferences[key]?.last, code.code)
        let lineStart = code.code.components(separatedBy: "\n").prefix(hit.line).reduce(0) { $0 + $1.utf16.count + 1 }
        func click(_ column: Int) {
            let selection = PseudocodeMapping.selection(at: lineStart + column, in: code.code, onLine: hit.line,
                names: code.variables, variables: code.references, members: code.memberReferences)
            model.select(selection, at: code.lineAddresses[hit.line] ?? function.address)
        }
        click(hit.column)
        let base = try XCTUnwrap(model.variable, code.code)
        XCTAssertEqual(model.selectedTypeField, key)
        click(hit.column - 3) // Last character of the base in stats->digitCount.
        model.setType()
        await model.searchTask?.value
        guard case .assign(let variable) = model.edit else { return XCTFail("Missing base type editor") }
        XCTAssertEqual(variable.name, base)
        model.dismiss()

        click(hit.column)
        model.setType()
        await model.searchTask?.value
        guard case .fieldType(let field) = model.edit else { return XCTFail("Missing r2ghidra member type editor") }
        XCTAssertEqual(field, key)
        XCTAssertEqual(model.text, "int")
        let signature = model.database?.typeEdits?.signatures[function.address]
        let index = model.memberIndex
        model.text = "uint32_t"
        model.submit()
        try await waitForDesktop(model)
        XCTAssertFalse(index === model.memberIndex)
        XCTAssertEqual(model.selectedTypeField, key)
        XCTAssertEqual(model.reference, model.code?.memberReferences[key]?.last)
        XCTAssertEqual(model.variable, base)
        XCTAssertEqual(model.database?.typeEdits?.signatures[function.address], signature)
        XCTAssertTrue(model.types.contains { $0.name == key.owner && $0.declaration.contains("uint32_t digitCount") })

        model.open(document)
        try await waitForDesktop(model)
        model.navigate(function.address, in: .pseudo)
        try await waitForDesktop(model)
        let restored = try XCTUnwrap(model.code?.memberReferences[key]?.first)
        model.select(PseudocodeSelection(member: key, reference: restored), at: restored.address ?? function.address)
        model.setType()
        await model.searchTask?.value
        guard case .fieldType(let reopened) = model.edit else { return XCTFail("Missing restored field type") }
        XCTAssertEqual(reopened, key)
        XCTAssertEqual(model.text, "uint32_t")
    }

    @MainActor
    func testAssemblyFieldEditsRefreshSplitPseudocodeAndPersist() async throws {
        let previous = DecompilerBackend.preferred
        let model = LinuxWorkspace()
        defer {
            model.close()
            DecompilerBackend.preferred = previous
        }
        let (_, document) = try await loadGhidraFields(in: model)
        let info = try XCTUnwrap(model.info)
        try XCTSkipUnless(info.isARM && info.bits == 64, "Register pointer fields require ARM64.")
        model.place(.view(.pseudo), at: .site(.right))
        try await waitForDesktop(model)

        let key = MemberKey(owner: "WordStats", name: "digitCount")
        let lines = model.blocks.flatMap(\.instructions)
        let line = try XCTUnwrap(lines.first { $0.pointerMember == key }, lines.map(\.opcode).joined(separator: "\n"))
        let field = try XCTUnwrap(AssemblyOperands(line, arm: true).parts.first { $0.token.member == key })
        model.select(line.address, field.token, in: .disassembly)
        model.rename()
        guard case .field(let selected) = model.edit else { return XCTFail("Missing assembly member editor") }
        XCTAssertEqual(selected, key)
        let renamed = MemberKey(owner: key.owner, name: "numberOfDigits")
        model.text = renamed.name
        model.submit()
        try await waitForDesktop(model)
        XCTAssertEqual(model.selectedTypeField, renamed)
        XCTAssertEqual(model.selectedLine?.pointerMember, renamed)
        XCTAssertEqual(model.location, Location(address: line.address, tab: .disassembly))
        XCTAssertNil(model.code?.memberReferences[key])
        XCTAssertNotNil(model.code?.memberReferences[renamed], model.code?.code ?? "")

        // Use Y immediately after N, while the selection is still in the graph.
        model.setType()
        await model.searchTask?.value
        guard case .fieldType(let typed) = model.edit else { return XCTFail("Missing assembly member type editor") }
        XCTAssertEqual(typed, renamed)
        XCTAssertEqual(model.text, "int")
        let index = model.memberIndex
        model.text = "uint32_t"
        model.submit()
        try await waitForDesktop(model)
        XCTAssertFalse(index === model.memberIndex)
        XCTAssertEqual(model.selectedTypeField, renamed)
        XCTAssertTrue(model.types.contains { $0.name == key.owner && $0.declaration.contains("uint32_t numberOfDigits") })
        XCTAssertNotNil(model.code?.memberReferences[renamed])

        model.open(document)
        try await waitForDesktop(model)
        model.graph = false
        model.navigate(line.address)
        try await waitForDesktop(model)
        let restored = try XCTUnwrap(model.selectedLine)
        XCTAssertEqual(restored.pointerMember, renamed)
        let part = try XCTUnwrap(AssemblyOperands(restored, arm: true).parts.first { $0.token.member == renamed })
        model.select(line.address, part.token, in: .disassembly)
        model.setType()
        await model.searchTask?.value
        XCTAssertEqual(model.text, "uint32_t")
        XCTAssertEqual(model.selectedTypeField, renamed)
        XCTAssertNotNil(model.code?.memberReferences[renamed])
    }

    @MainActor
    func testKunaCallPrototypeStaysAtCallerAndPersists() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ADI_KUNA"] != nil, "Set ADI_KUNA for the Kuna desktop test.")
        let binary = try compileWordCount(debugInfo: false)
        let document = binary.appendingPathExtension("adi")
        try Database(binary: binary).save(to: document)
        let previous = DecompilerBackend.preferred
        let model = LinuxWorkspace()
        defer {
            model.close()
            DecompilerBackend.preferred = previous
        }
        model.open(document)
        try await waitForDesktop(model)
        model.selectDecompiler(.kuna)
        let caller = try XCTUnwrap(model.info?.functions.first { $0.displayName == "count_char" })
        let callee = try XCTUnwrap(model.info?.functions.first { $0.displayName == "is_digit" })
        model.navigate(caller.address, in: .pseudo)
        try await waitForDesktop(model)
        let code = try XCTUnwrap(model.code)
        let call = try XCTUnwrap(code.functionReferences.values.joined().first { $0.address == callee.address })
        let site = try XCTUnwrap(code.lineAddresses[call.line])
        model.select(PseudocodeSelection(function: call), at: site)
        model.setType()
        await model.searchTask?.value
        guard case .prototype(let target) = model.edit else { return XCTFail("Missing Kuna prototype editor") }
        XCTAssertEqual(target.address, callee.address)
        XCTAssertTrue(model.text.contains("is_digit"), model.text)
        let index = model.memberIndex
        model.text = "int is_digit(int character);"
        model.submit()
        try await waitForDesktop(model)
        XCTAssertFalse(model.memberIndex === index)
        XCTAssertEqual(model.location, Location(address: site, tab: .pseudo))
        XCTAssertEqual(model.selectedCall?.address, callee.address)
        XCTAssertEqual(model.selectedCall?.access, .read)
        let signatures = try XCTUnwrap(Database.read(document).typeEdits?.signatures)
        XCTAssertNil(signatures[caller.address])
        XCTAssertTrue(try XCTUnwrap(signatures[callee.address]).contains("character"))

        model.open(document)
        try await waitForDesktop(model)
        model.navigate(callee.address, in: .pseudo)
        try await waitForDesktop(model)
        let restored = try XCTUnwrap(model.code)
        let declaration = try XCTUnwrap(restored.functionReferences.values.joined().first {
            $0.address == callee.address && $0.access == .declaration
        })
        model.select(PseudocodeSelection(function: declaration), at: callee.address)
        model.setType()
        await model.searchTask?.value
        guard case .prototype(let reopened) = model.edit else { return XCTFail("Missing Kuna declaration editor") }
        XCTAssertEqual(reopened.address, callee.address)
        XCTAssertTrue(model.text.contains("character"), model.text)
    }

    func testKunaImportedFieldRenameSurvivesTypedefAndDatabaseRestore() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ADI_KUNA"] != nil, "Set ADI_KUNA for the Kuna debug type test.")
        let binary = try compileWordCount()
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        let functions = try ["count_char", "count_words", "print_summary"].map { name in
            try XCTUnwrap(info.functions.first { $0.displayName == name })
        }
        let old = MemberKey(owner: "Counts", name: "digits")
        let key = MemberKey(owner: "Counts", name: "digitCount")
        let address = functions[0].address
        let initial = try await engine.decompile(at: address, using: .kuna)
        let accesses = try XCTUnwrap(initial.memberReferences[old], initial.code)
        let renamed = try await engine.renameMember(old, to: key.name, edits: TypeEdits())
        let change = try XCTUnwrap(renamed.edits.importedMemberEdits?.first)
        XCTAssertTrue(renamed.owners.isSuperset(of: [key.owner, change.owner]))
        let types = try await engine.types()
        let layout = try XCTUnwrap(types.first { $0.name == change.owner })
        XCTAssertEqual(layout.members.last?.key.name, key.name)
        XCTAssertEqual(layout.members.last?.offset, 8)
        let argument = try XCTUnwrap(initial.kunaTargets.first { $0.storage == .parameter(0) })
        let typed = try await engine.setKunaType("Counts *", on: argument, at: address)
        let updated = try XCTUnwrap(typed.code.memberReferences[key], typed.code.code)
        XCTAssertEqual(updated.map(\.access), accesses.map(\.access))
        XCTAssertEqual(updated.map(\.address), accesses.map(\.address))
        let alias = try await engine.renameKunaVariable(at: address, from: typed.name, to: "stats")
        XCTAssertTrue(alias.code.code.contains("stats->digitCount = stats->digitCount"), alias.code.code)
        var db = try Database(binary: binary)
        db.typeEdits = renamed.edits
        db.setKunaEdits(alias.edits, at: address)
        let file = binary.appendingPathExtension("adi")
        try db.save(to: file)
        let fresh = R2Engine()
        defer { fresh.close() }
        let reopened = try await fresh.open(binary, restoring: Database.read(file))
        XCTAssertTrue(reopened.warnings.isEmpty, "\(reopened.warnings)")
        for function in functions {
            let code = try await fresh.decompile(at: function.address, using: .kuna)
            XCTAssertTrue(code.unresolvedTypes.isEmpty)
            XCTAssertNil(code.memberReferences[old])
            let refs = try XCTUnwrap(code.memberReferences[key], code.code)
            let lines = code.code.components(separatedBy: "\n")
            XCTAssertFalse(refs.isEmpty)
            for ref in refs { XCTAssertNotNil(ref.range(in: lines[ref.line])) }
        }
        let reset = try await fresh.renameMember(key, to: old.name, edits: renamed.edits)
        XCTAssertNil(reset.edits.importedMemberEdits)
        let reverted = try await fresh.decompile(at: address, using: .kuna)
        XCTAssertTrue(reverted.code.contains("stats->digits = stats->digits"), reverted.code)
    }

    @MainActor
    func testKunaEditsAndFieldReferencesInDesktop() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ADI_KUNA"] != nil, "Set ADI_KUNA for the Kuna desktop test.")
        let binary = try compileWordCount(debugInfo: false)
        let document = binary.appendingPathExtension("adi")
        var database = try Database(binary: binary)
        database.typeEdits = TypeEdits(declarations: ["struct WordStats { int words; int letters; int digitCount; };"])
        try database.save(to: document)
        let previous = DecompilerBackend.preferred
        let model = LinuxWorkspace()
        defer {
            model.close()
            DecompilerBackend.preferred = previous
        }
        model.open(document)
        try await waitForDesktop(model)
        model.selectDecompiler(.kuna)
        let function = try XCTUnwrap(model.info?.functions.first { $0.displayName == "count_char" })
        model.navigate(function.address, in: .pseudo)
        try await waitForDesktop(model)
        let argument = try XCTUnwrap(model.code?.kunaTargets.first { $0.storage == .parameter(0) })
        let declaration = try XCTUnwrap(model.code?.references[argument.name]?.first)
        model.select(PseudocodeSelection(variable: argument.name, reference: declaration), at: function.address)
        model.rename()
        model.text = "stats"
        model.submit()
        try await waitForDesktop(model)
        XCTAssertEqual(model.variable, "stats")
        model.setType()
        await model.searchTask?.value
        guard case .assign(let target) = model.edit else { return XCTFail("Missing Kuna type editor") }
        XCTAssertNotNil(target.kuna)
        model.text = "WordStats *"
        model.submit()
        try await waitForDesktop(model)
        let key = MemberKey(owner: "WordStats", name: "digitCount")
        let hit = try XCTUnwrap(model.code?.memberReferences[key]?.first)
        model.select(PseudocodeSelection(variable: "stats", member: key, reference: hit), at: hit.address ?? function.address)
        model.xrefs()
        await model.searchTask?.value
        let hits = try XCTUnwrap(model.memberHits)
        XCTAssertTrue(hits.contains { AccessFilter.reads.includes($0.reference.access) })
        let (row, write) = try XCTUnwrap(zip(model.hits, hits).first {
            $0.1.function == function && AccessFilter.writes.includes($0.1.reference.access)
        })
        model.followReference(row, memberHit: write)
        try await waitForDesktop(model)
        XCTAssertEqual(model.member, key)
        XCTAssertEqual(model.reference, write.reference)
        XCTAssertFalse(try XCTUnwrap(Database.read(document).kunaEdits?[function.address]).isEmpty)

        // Selecting a field also carries its base. N and Y must leave that
        // argument alone, including a later occurrence on the same line.
        let last = try XCTUnwrap(model.code?.memberReferences[key]?.last)
        model.select(PseudocodeSelection(variable: "stats", member: key, reference: last), at: last.address ?? function.address)
        model.rename()
        guard case .field(let picked) = model.edit else { return XCTFail("Missing Kuna member editor") }
        XCTAssertEqual(picked, key)
        let renamed = MemberKey(owner: key.owner, name: "numberOfDigits")
        model.text = renamed.name
        model.submit()
        try await waitForDesktop(model)
        XCTAssertEqual(model.member, renamed)
        XCTAssertEqual(model.variable, "stats")
        XCTAssertNil(model.code?.memberReferences[key])
        XCTAssertEqual(model.reference, try XCTUnwrap(model.code?.memberReferences[renamed]?.last))
        let definition = try XCTUnwrap(model.types.first { $0.kind == "Struct" && $0.name == key.owner })
        XCTAssertTrue(definition.declaration.contains(renamed.name))
        XCTAssertFalse(definition.declaration.contains(key.name))
        model.xrefs()
        await model.searchTask?.value
        let refreshed = try XCTUnwrap(model.memberHits)
        XCTAssertEqual(refreshed.count, hits.count)
        XCTAssertTrue(refreshed.allSatisfy { $0.member == renamed && $0.context.contains(renamed.name) })
        model.dismiss()

        model.setType()
        await model.searchTask?.value
        guard case .fieldType(let field) = model.edit else { return XCTFail("Missing Kuna field type editor") }
        XCTAssertEqual(field, renamed)
        XCTAssertEqual(model.edit?.title, "Set type for WordStats.numberOfDigits")
        XCTAssertEqual(model.text, "int")
        let before = try Database.read(document)
        let index = model.memberIndex
        model.text = "int; bad"
        model.submit()
        try await waitForDesktop(model, expectingEditError: true)
        XCTAssertNotNil(model.edit)
        XCTAssertTrue(model.memberIndex === index)
        XCTAssertEqual(try Database.read(document), before)

        model.text = "uint32_t"
        model.submit()
        try await waitForDesktop(model)
        XCTAssertFalse(model.memberIndex === index)
        XCTAssertEqual(model.member, renamed)
        XCTAssertEqual(model.variable, "stats")
        XCTAssertEqual(model.reference, try XCTUnwrap(model.code?.memberReferences[renamed]?.last))
        let updated = try XCTUnwrap(model.types.first { $0.kind == "Struct" && $0.name == key.owner })
        XCTAssertTrue(updated.declaration.contains("uint32_t numberOfDigits"), updated.declaration)
        XCTAssertEqual(try Database.read(document).kunaEdits, before.kunaEdits)
        model.xrefs()
        await model.searchTask?.value
        let retyped = try XCTUnwrap(model.memberHits)
        XCTAssertTrue(retyped.contains { $0.member == renamed && AccessFilter.reads.includes($0.reference.access) })
        XCTAssertTrue(retyped.contains { $0.member == renamed && AccessFilter.writes.includes($0.reference.access) })
        model.dismiss()

        model.open(document)
        try await waitForDesktop(model)
        model.navigate(function.address, in: .pseudo)
        try await waitForDesktop(model)
        XCTAssertNil(model.code?.memberReferences[key])
        let restored = try XCTUnwrap(model.code?.memberReferences[renamed]?.first)
        model.select(PseudocodeSelection(member: renamed, reference: restored), at: restored.address ?? function.address)
        model.setType()
        await model.searchTask?.value
        guard case .fieldType(let reopened) = model.edit else { return XCTFail("Missing restored field type") }
        XCTAssertEqual(reopened, renamed)
        XCTAssertEqual(model.text, "uint32_t")
        model.dismiss()
        model.select(PseudocodeSelection(variable: "stats"), at: function.address)
        model.setType()
        await model.searchTask?.value
        guard case .assign(let typed) = model.edit else { return XCTFail("Missing Kuna reset control") }
        XCTAssertTrue(typed.hasOverride)
        model.text = ""
        model.submit()
        try await waitForDesktop(model)
        XCTAssertFalse(try XCTUnwrap(model.code?.kunaTargets.first { $0.name == "stats" }).hasOverride)
    }

    @MainActor
    func testDesktopSelectionAndDatabaseRoundTrip() async throws {
        let binary = try compileWordCount()
        let workspace = LinuxWorkspace()
        let previous = DecompilerBackend.preferred
        defer {
            workspace.close()
            DecompilerBackend.preferred = previous
        }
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
        workspace.selectDecompiler(.pdc)
        workspace.display(.pseudo)
        try await waitForDesktop()
        XCTAssertFalse(try XCTUnwrap(workspace.code).code.isEmpty)
        // The prototype editor needs resolved function tokens from Ghidra.
        workspace.selectDecompiler(.r2ghidra)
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
