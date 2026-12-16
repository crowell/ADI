#if os(Linux)
import Foundation
import XCTest
@testable import ADI

final class KunaImportedMemberTypeTests: XCTestCase {
    func testRetypeRenameAndRestoreImportedField() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["ADI_KUNA"] != nil, let sample = env["ADI_SAMPLE"] else {
            throw XCTSkip("Set ADI_KUNA and ADI_SAMPLE to test the WordCount debug types.")
        }
        let binary = URL(fileURLWithPath: sample)
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        let functions = try ["count_char", "count_words", "print_summary"].map { name in
            try XCTUnwrap(info.functions.first { $0.displayName == name })
        }
        let old = MemberKey(owner: "Counts", name: "digits")
        let key = MemberKey(owner: "Counts", name: "digitCount")
        let original = try await engine.memberType(for: old)
        XCTAssertEqual(original, "unsigned int")
        let typed = try await engine.setMemberType("float", for: old, edits: TypeEdits(), in: functions[0].address)
        let tag = try XCTUnwrap(typed.edits.importedMemberTypes?.first?.owner)
        XCTAssertTrue(typed.owners.isSuperset(of: [old.owner, tag]))

        func checkLayout(_ session: R2Engine, _ field: MemberKey, _ expected: String) async throws {
            let type = try await session.memberType(for: field)
            XCTAssertEqual(type, expected)
            let types = try await session.types()
            let layout = try XCTUnwrap(types.first { $0.name == tag })
            let slot = try XCTUnwrap(layout.members.first { $0.key.name == field.name })
            XCTAssertEqual(slot.offset, 8)
            XCTAssertEqual(slot.size, 4)
            XCTAssertTrue(layout.declaration.contains("\(expected) \(field.name);"), layout.declaration)
        }

        for invalid in ["void", "double", "MissingType"] {
            do {
                _ = try await engine.setMemberType(invalid, for: old, edits: typed.edits)
                XCTFail("Accepted invalid imported field type \(invalid)")
            } catch is TypeIssue {}
            try await checkLayout(engine, old, "float")
        }
        let words = functions[1]
        let changed = try await engine.decompile(at: words.address, using: .kuna)
        XCTAssertTrue(changed.code.contains(".digits = 0.0f"), changed.code)
        let renamed = try await engine.renameMember(old, to: key.name, edits: typed.edits)
        var document = try Database(binary: binary)
        document.typeEdits = renamed.edits
        let fresh = R2Engine()
        defer { fresh.close() }
        let restored = try await fresh.open(binary, restoring: document)
        XCTAssertEqual(restored.warnings, [])
        try await checkLayout(fresh, key, "float")
        for function in functions {
            let code = try await fresh.decompile(at: function.address, using: .kuna)
            XCTAssertTrue(code.unresolvedTypes.isEmpty, code.code)
            XCTAssertNil(code.memberReferences[old])
            let uses = try XCTUnwrap(code.memberReferences[key], code.code)
            XCTAssertFalse(uses.isEmpty)
            let lines = code.code.components(separatedBy: "\n")
            for use in uses {
                XCTAssertTrue(lines.indices.contains(use.line) && use.range(in: lines[use.line]) != nil, code.code)
            }
            XCTAssertTrue(code.kunaTargets.contains { $0.type == "Counts" || $0.type == "Counts *" }, code.code)
            XCTAssertNil(code.code.range(of: #"(?i)\b(?:_+)?(?:adi_|type_0x)"#, options: .regularExpression), code.code)
            let evidence = function.address == words.address ? ".digitCount = 0.0f" : "float"
            XCTAssertTrue(code.code.contains(evidence), code.code)
        }

        let reset = try await fresh.setMemberType(original, for: key, edits: renamed.edits)
        XCTAssertNil(reset.edits.importedMemberTypes)
        try await checkLayout(fresh, key, original)
        let reverted = try await fresh.decompile(at: words.address, using: .kuna)
        XCTAssertTrue(reverted.code.contains(".digitCount = 0;"), reverted.code)
    }
}
#endif
