import Foundation
import XCTest
@testable import ADI

extension EngineTests {
    func testRegisterPointerInOptimizedLeafUsesTheActualArgumentRegister() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let binary = try compileSample(source: root.appendingPathComponent("Examples/MemberReferences.c"), optimized: true)
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        try XCTSkipUnless(info.arch == "arm64")
        let function = try XCTUnwrap(info.functions.first { $0.name.hasSuffix("_increment_digits") })
        let start = function.address
        try await engine.setLocalTypes(["struct WordStats { unsigned words; unsigned letters; unsigned digitCount; };"])
        _ = try await engine.setPrototype("void \(function.name)(WordStats *stats);", at: start)
        let graph = try await engine.graph(at: start, combineAddresses: true).flatMap(\.instructions)
        let listing = try await engine.listing(at: start, combineAddresses: true)
        for lines in [graph, listing] {
            let operations = lines.filter { $0.pointerMember != nil }
            XCTAssertEqual(operations.map(\.type).sorted(), ["load", "store"])
            for line in operations {
                XCTAssertTrue(function.contains(line.address))
                let operands = AssemblyOperands(line, arm: true)
                XCTAssertTrue(operands.display.hasSuffix("[X0,#WordStats.digitCount]"), operands.display)
                XCTAssertEqual(operands.parts.last?.token.member, MemberKey(owner: "WordStats", name: "digitCount"))
            }
        }
    }

    @MainActor
    func testRegisterPointerFieldsFollowArgumentTypeRenameAndReopen() async throws {
        let binary = try compileSample().resolvingSymlinksInPath()
        let document = binary.appendingPathExtension("adi")
        addTeardownBlock { try? FileManager.default.removeItem(at: document) }
        let model = Workspace()
        defer { model.closeFile() }
        let info = try await model.engine.open(binary)
        try XCTSkipUnless(info.arch == "arm64", "Uses the ARM64 WordCount register assignments.")
        let function = try XCTUnwrap(info.functions.first { $0.name == "sym._count_char" })
        model.info = info
        model.binary = binary
        model.database = try Database(binary: binary)
        model.databaseURL = document
        model.address = function.address

        @MainActor func waitForView() async throws {
            for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(model.loading)
            XCTAssertNil(model.viewError)
            XCTAssertNil(model.failure)
        }

        model.show(.pseudo)
        try await waitForView()
        let targets = try await model.engine.typeTargets(at: function.address)
        let pointer = try XCTUnwrap(targets.first { $0.storage == .parameter(0) })
        model.selectedVariable = pointer.name
        model.perform(.setType)
        XCTAssertEqual(model.structDialog?.variable, pointer.name)
        try await model.applyType(TypeDialog(operation: .add, source: ""),
            source: "struct WordStats { unsigned int words; unsigned int letters; unsigned int digitCount; };")
        try await model.setStructure("WordStats *", on: pointer, in: function)
        model.structDialog = nil
        try await waitForView()
        XCTAssertTrue(model.pseudocode.contains("\(pointer.name)->digitCount"))

        // At -O0 count_char spills X0, calls is_digit and is_letter, then
        // reloads the pointer into X9 in each corresponding branch.
        func checkFields(_ lines: [Instruction], digits: String) {
            let body = lines.filter { function.contains($0.address) }
            let text = body.map { AssemblyOperands($0, arm: true).display }
            XCTAssertTrue(text.contains("STR X0, [var_8h]"))
            XCTAssertEqual(text.filter { $0 == "LDR X9, [var_8h]" }.count, 2)
            for name in [digits, "letters"] {
                let uses = body.filter { AssemblyOperands($0, arm: true).display.contains("[X9,#WordStats.\(name)]") }
                XCTAssertEqual(uses.map(\.type).sorted(), ["load", "store"], text.joined(separator: "\n"))
            }
            XCTAssertEqual(text.filter { $0.contains("#WordStats.") }.count, 4)
            XCTAssertFalse(lines.contains { !function.contains($0.address) && $0.opcode.contains("#WordStats.") })
        }

        model.setGraphMode(true)
        try await waitForView()
        let graph = model.blocks.flatMap(\.instructions)
        checkFields(graph, digits: "digitCount")
        let site = try XCTUnwrap(graph.first { AssemblyOperands($0, arm: true).display.contains(".digitCount]") })
        let parts = AssemblyOperands(site, arm: true).parts
        XCTAssertTrue(parts.contains { $0.kind == .register && $0.token == AssemblyToken(text: "X9") })
        let key = MemberKey(owner: "WordStats", name: "digitCount")
        let field = try XCTUnwrap(parts.first { $0.token.member == key }?.token)
        model.selectOperand(at: site.address, token: field)
        model.perform(.xrefs)
        XCTAssertEqual(model.dialog, .memberReferences(key))
        var results = MemberResults()
        try await model.searchMembers(key) { results = $0 }
        let local = results.hits.filter { $0.function.address == function.address }
        XCTAssertEqual(Set(local.compactMap(\.reference.address)),
                       Set(graph.filter { $0.pointerMember == key }.map(\.address)))
        model.dialog = nil
        model.performAssemblyAction(.rename, at: site.address)
        XCTAssertEqual(model.dialog, .renameMember(key))
        try await model.edit(XCTUnwrap(model.dialog), text: "digits")
        model.dialog = nil
        checkFields(model.blocks.flatMap(\.instructions), digits: "digits")
        model.setGraphMode(false)
        try await waitForView()
        checkFields(model.instructions, digits: "digits")

        let saved = try Database.read(document)
        let fresh = R2Engine()
        defer { fresh.close() }
        var restored = try await fresh.open(binary)
        let warnings = await fresh.restoreTypes(try XCTUnwrap(saved.typeEdits), info: &restored)
        XCTAssertEqual(warnings, [])
        checkFields(try await fresh.listing(at: site.address), digits: "digits")
        let code = try await fresh.decompile(at: function.address)
        XCTAssertTrue(code.code.contains("\(pointer.name)->digits"))
        _ = try await fresh.setPrototype("void \(function.name)(int64_t arg1, int64_t arg2);", at: function.address)
        let cleared = try await fresh.graph(at: function.address).flatMap(\.instructions)
        let raw = try XCTUnwrap(cleared.first { $0.address == site.address })
        XCTAssertEqual(raw.bytes, site.bytes)
        XCTAssertFalse(cleared.contains { $0.opcode.contains("#WordStats.") })
        XCTAssertFalse(AssemblyOperands(raw, arm: true).parts.contains { $0.token.member != nil })
    }
}

final class PointerMemberTests: XCTestCase {
    private let key = MemberKey(owner: "WordStats", name: "digitCount")

    private func line(_ raw: String, in members: PointerMembers, at address: UInt64 = 0x1000, type: String = "load") -> Instruction {
        var result = Instruction(address: address, bytes: "080840b9", opcode: raw, type: type, comment: "user note", target: nil)
        members.apply(to: &result, raw: raw)
        return result
    }

    func testOnlyPreciseArrowReferencesCanRelabelRegisterOperands() {
        let source = "a->digitCount = b->digitCount + c.digitCount;"
        let names = source.components(separatedBy: "digitCount")
        let first = names[0].count
        let second = first + key.name.count + names[1].count
        let third = second + key.name.count + names[2].count
        let fields: [[String: Any]] = [first, second, third].map {
            ["name": key.name, "owner": key.owner, "offset": 8, "start": $0, "end": $0 + key.name.count]
        }
        let code = DecompiledFunction(source: source, annotations: [
            ["type": "offset", "offset": 0x1010, "start": 0, "end": source.count],
            ["type": "offset", "offset": 0x1000, "start": second - 2, "end": second],
            ["type": "offset", "offset": 0x1004, "start": third - 1, "end": third]
        ], fields: fields)
        XCTAssertEqual(code.pointerAccesses, [0x1000: [PointerAccess(key: key, offset: 8, access: .read)]])
        let members = PointerMembers(code.pointerAccesses, fields: [.init(key: key, offset: 8, size: 4)])
        XCTAssertEqual(line("ldr w0, [x0, 8]", in: members).pointerMember, key)
        XCTAssertNil(line("ldr w0, [x0, 8]", in: members, at: 0x1004).pointerMember)
        XCTAssertNil(line("str w0, [x0, 8]", in: members, at: 0x1010, type: "store").pointerMember)
    }

    func testFieldHitAndRegisterHitRemainIndependent() throws {
        let members = PointerMembers([0x1000: [.init(key: key, offset: 8, access: .read)]],
                                     fields: [.init(key: key, offset: 8, size: 4)])
        let instruction = line("ldr w8, [x0, #0x8]", in: members)
        var style = CodeStyle(fontSize: 12, dark: false)
        style.arm = true
        let row = style.instruction(instruction)
        let text = row.string as NSString
        XCTAssertTrue(row.string.contains("[X0,#WordStats.digitCount]"))
        XCTAssertEqual(row.assemblyToken(at: text.range(of: "X0").location), AssemblyToken(text: "X0"))
        let field = try XCTUnwrap(row.assemblyToken(at: text.range(of: key.name).location))
        XCTAssertEqual(field, AssemblyToken(text: key.name, member: key))
        XCTAssertEqual(row.assemblyToken(at: text.range(of: key.owner).location), field)
        XCTAssertEqual(field.referenceTitle, "Cross references to WordStats.digitCount")
        XCTAssertEqual(instruction.comment, "user note")
        XCTAssertNil(row.assemblyToken(at: text.range(of: "user note").location))
    }

    func testNoLabelForAmbiguousStaleIndexedOrMismatchedAccess() {
        let read = PointerAccess(key: key, offset: 8, access: .read)
        let other = PointerAccess(key: MemberKey(owner: "Other", name: key.name), offset: 8, access: .read)
        let members = PointerMembers([0x1000: [read], 0x1004: [read, other], 0x1008: [other],
                                       0x100c: [.init(key: key, offset: 4, access: .read)]],
                                     fields: [.init(key: key, offset: 8, size: 4)])
        for raw in ["ldr w0, [x0, 4]", "ldr x0, [x0, 8]", "ldr w0, [sp, 8]", "ldr w0, [x29, 8]",
                    "ldr w0, [x0, x1]", "ldp w0, w1, [x0, 8]", "ldr w0, [x0, 8]!", "ldr w0, [x0], 8"] {
            XCTAssertEqual(line(raw, in: members).opcode, raw)
        }
        for address: UInt64 in [0x1004, 0x1008, 0x100c, 0x1010] {
            XCTAssertNil(line("ldr w0, [x0, 8]", in: members, at: address).pointerMember)
        }
        XCTAssertNil(line("str w0, [x0, 8]", in: members, type: "store").pointerMember)
        let zero = MemberKey(owner: "WordStats", name: "words")
        let first = PointerMembers([0x1000: [.init(key: zero, offset: 0, access: .write)]],
                                   fields: [.init(key: zero, offset: 0, size: 4)])
        XCTAssertEqual(line("str wzr, [x1]", in: first, type: "store").opcode, "str wzr, [x1,#WordStats.words]")
    }
}
