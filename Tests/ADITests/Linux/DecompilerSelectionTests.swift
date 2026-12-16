import Foundation
import XCTest
@testable import ADI

final class DecompilerSelectionTests: XCTestCase {
    @MainActor
    private func workspace(kuna: Bool) -> LinuxWorkspace {
        let model = LinuxWorkspace()
        let main = FunctionInfo(address: 0x100, name: "main", size: 16, signature: "")
        let helper = FunctionInfo(address: 0x200, name: "helper", size: 16, signature: "")
        model.info = BinaryInfo(format: "ELF", arch: "arm", bits: 64, entry: main.address,
                                functions: [main, helper], sections: [], imports: [], exports: [],
                                symbols: [], decompilers: kuna ? [.r2ghidra, .kuna] : [.r2ghidra])
        model.select(main.address)
        return model
    }

    @MainActor
    func testLocalTypesSelectionRequiresACurrentField() async {
        let model = workspace(kuna: false)
        defer { model.close() }
        let key = MemberKey(owner: "WordStats", name: "digitCount")
        let record = TypeInfo(name: key.owner, kind: "Struct", declaration: "struct WordStats { int digitCount; };",
                              members: [.init(key: key, offset: 0, size: 4)])
        let other = TypeInfo(name: "Other", kind: "Union", declaration: "union Other { int digitCount; };",
                             members: [.init(key: .init(owner: "Other", name: key.name), offset: 0, size: 4)])
        model.updateTypes([record, other])
        model.selectType(record, member: key)
        XCTAssertEqual(model.tab, .types)
        XCTAssertEqual(model.selectedTypeField, key)
        model.rename()
        guard case .field(let picked) = model.edit else { return XCTFail("Expected the member editor") }
        XCTAssertEqual(picked, key)
        model.dismiss()
        model.selectType(other)
        XCTAssertNil(model.member)
        model.setType()
        XCTAssertNil(model.edit)
        XCTAssertNil(model.searchTask, "Without a field, Y must not target the current function")

        model.selectType(record, member: key)
        model.updateTypes([other])
        model.setType()
        XCTAssertNil(model.selectedTypeField)
        XCTAssertNil(model.searchTask, "A matching field name in another type must not revive the selection")
    }

    @MainActor
    func testUnavailableDecompilerPreservesSelectionAndPreference() async {
        let previous = DecompilerBackend.preferred
        let model = workspace(kuna: false)
        defer { model.close() }
        model.activate(.pseudo)
        model.code = DecompiledFunction(code: "arg1", lineAddresses: [0: 0x104])
        model.select(PseudocodeSelection(variable: "arg1"), at: 0x104)
        model.selectDecompiler(.kuna)
        XCTAssertEqual(model.decompiler, .r2ghidra)
        XCTAssertEqual(DecompilerBackend.preferred, previous)
        XCTAssertEqual(model.error, DecompilerBackend.kuna.unavailableMessage)
        XCTAssertEqual(model.code?.code, "arg1")
        XCTAssertEqual(model.variable, "arg1")
        XCTAssertFalse(model.loading)
    }

    @MainActor
    func testSwitchClearsTokensAndRefreshesWithoutNavigating() async {
        let previous = DecompilerBackend.preferred
        let model = workspace(kuna: true)
        defer {
            model.close()
            DecompilerBackend.preferred = previous
        }
        // No decompiler process is needed to test selection and scheduling.
        model.selectDecompiler(.kuna)
        XCTAssertEqual(DecompilerBackend.preferred, .kuna)
        XCTAssertTrue(model.loadingViews.isEmpty)
        model.activate(.pseudo)
        model.select(PseudocodeSelection(), at: 0x104)
        model.rename()
        XCTAssertNil(model.edit, "An unrecognized Kuna local must not rename the caller")
        model.setType()
        XCTAssertNil(model.searchTask)
        let call = VariableReference(name: "helper", line: 0, column: 0, address: 0x200, access: .read)
        model.code = DecompiledFunction(code: "helper();", lineAddresses: [0: 0x104])
        model.select(PseudocodeSelection(function: call), at: 0x104)
        XCTAssertEqual(model.callee, 0x200)
        model.rename()
        guard case .name(let target) = model.edit else { return XCTFail("Expected a function rename") }
        XCTAssertEqual(target.address, 0x200)
        model.dismiss()
        model.selectDecompiler(.r2ghidra)
        XCTAssertNil(model.selectedCall)
        XCTAssertNil(model.reference)
        XCTAssertNil(model.code)
        XCTAssertEqual(model.loadingViews, [.pseudo])
        XCTAssertEqual(model.location, Location(address: 0x104, tab: .pseudo))
        XCTAssertTrue(model.history.previous.isEmpty)
    }

    @MainActor
    func testKunaPrototypeEditorRequiresAResolvedFunctionToken() async {
        let previous = DecompilerBackend.preferred
        let model = workspace(kuna: true)
        defer {
            model.close()
            DecompilerBackend.preferred = previous
        }
        model.selectDecompiler(.kuna)
        // A matching name or a PC inside a function is not a verified call target.
        for address in [nil, UInt64(0x204)] {
            let call = VariableReference(name: "helper", line: 1, column: 2, address: address, access: .read)
            model.select(PseudocodeSelection(function: call), at: 0x104)
            model.setType()
            XCTAssertNil(model.searchTask)
            XCTAssertNil(model.edit)
        }
        let calls = [
            VariableReference(name: "helper", line: 1, column: 2, address: 0x200, access: .read),
            VariableReference(name: "main", line: 0, column: 4, address: 0x100, access: .declaration)
        ]
        for token in calls {
            model.select(PseudocodeSelection(function: token), at: token.line == 0 ? 0x100 : 0x104)
            model.setType()
            await model.searchTask?.value
            guard case .prototype(let target) = model.edit else { return XCTFail("Missing prototype editor") }
            XCTAssertEqual(target.address, token.address)
            XCTAssertTrue(model.text.contains(token.name))
            XCTAssertEqual(model.selectedCall, token)
            XCTAssertTrue(model.history.previous.isEmpty)
            model.dismiss()
        }
    }

    @MainActor
    func testKunaEditsDistinguishVariablesFromTheirFields() async throws {
        let previous = DecompilerBackend.preferred
        let model = workspace(kuna: true)
        defer {
            model.close()
            DecompilerBackend.preferred = previous
        }
        let ghidraIndex = model.memberIndex
        model.selectDecompiler(.kuna)
        let kunaIndex = model.memberIndex
        XCTAssertFalse(kunaIndex === ghidraIndex)
        let json = Data(#"""
        {"functions":[{"address":256,"code":"void f(Stats *a0)\n{\n  int v1;\n  v1 = a0->count;\n}",
          "tokens":[{"kind":"punctuation","text":"void f("},
            {"kind":"type","text":"Stats *","decl":"param"},
            {"kind":"parameter","text":"a0","decl":"param"},
            {"kind":"punctuation","text":")\n{\n  "},
            {"kind":"type","text":"int","decl":"local"},{"kind":"whitespace","text":" "},
            {"kind":"variable","text":"v1","decl":"local"},
            {"kind":"punctuation","text":";\n  "},
            {"kind":"variable","text":"v1","address":260},{"kind":"operator","text":" = "},
            {"kind":"parameter","text":"a0","address":260},{"kind":"operator","text":"->"},
            {"kind":"field","text":"count","address":260},{"kind":"punctuation","text":";\n}"}
          ]}]}
        """#.utf8)
        let code = try KunaOutput.decode(json, at: 0x100)
        model.code = code
        func click(_ token: String) {
            let index = (code.code as NSString).range(of: token, options: .backwards).location
            let selection = PseudocodeMapping.selection(at: index, in: code.code, onLine: 3, names: code.variables,
                variables: code.references, members: code.memberReferences)
            model.select(selection, at: 0x104)
        }
        for name in ["v1", "a0"] {
            click(name)
            XCTAssertNil(model.selectedTypeField)
            model.rename()
            guard case .variable(let source) = model.edit else { return XCTFail("Missing variable prompt") }
            XCTAssertEqual(source, name)
            model.dismiss()
        }
        click("count")
        XCTAssertEqual(model.member, MemberKey(owner: "Stats", name: "count"))
        XCTAssertEqual(model.variable, "a0")
        model.rename()
        guard case .field(let key) = model.edit else { return XCTFail("Missing field rename prompt") }
        XCTAssertEqual(key, MemberKey(owner: "Stats", name: "count"))
        XCTAssertEqual(model.text, "count")
        model.dismiss()
        XCTAssertEqual(model.selectedTypeField, key, "The field takes precedence over its base for Y")
        let hit = try XCTUnwrap(model.reference)
        model.select(PseudocodeSelection(member: key, reference: hit), at: 0x104)
        XCTAssertEqual(model.selectedTypeField, key, "A field reached through X can have no base variable")
        click("count")
        model.code?.memberReferences = [:]
        model.rename()
        XCTAssertNil(model.edit, "A stale field must not rename the base variable or function")
        model.setType()
        XCTAssertNil(model.searchTask, "A stale field must not open the base variable's type editor")
        XCTAssertNil(model.edit)
        model.selectDecompiler(.r2ghidra)
        XCTAssertFalse(model.memberIndex === kunaIndex)
        XCTAssertNil(model.member)
        model.code = code
        click("count")
        XCTAssertEqual(model.selectedTypeField, key, "r2ghidra uses the same field selection as Kuna")
        XCTAssertEqual(model.variable, "a0")
        click("a0")
        XCTAssertNil(model.selectedTypeField)
        XCTAssertEqual(model.variable, "a0")
    }

    @MainActor
    func testSwitchKeepsCompanionSelectionAndResumesUnfinishedViews() async {
        let previous = DecompilerBackend.preferred
        let model = workspace(kuna: true)
        defer {
            model.close()
            DecompilerBackend.preferred = previous
        }
        model.desktop.layout.place(.view(.pseudo), at: .site(.floating))
        model.desktop.layout.place(.view(.hex), at: .site(.right))
        let token = AssemblyToken(text: "helper", target: 0x200)
        model.select(0x104, token)
        model.loadingViews = [.hex, .pseudo]
        model.selectDecompiler(.kuna)
        XCTAssertEqual(model.tab, .disassembly)
        XCTAssertEqual(model.operand, token)
        XCTAssertEqual(model.loadingViews, [.pseudo, .hex])
    }
}
