import Foundation
import XCTest
@testable import ADI

final class KunaMemberTests: XCTestCase {
    private let key = MemberKey(owner: "WordStats", name: "digitCount")

    func testChangingOneFieldPreservesItsOwnerAndOtherMembers() throws {
        let record = try LocalDeclaration("union Payload { int *values[3]; unsigned int flags; };")
        XCTAssertEqual(try record.memberType("values"), "int *[3]")
        let updated = try record.changingMemberType("values", to: "const WordStats *[2]")
        XCTAssertEqual(updated.kind, "union")
        XCTAssertEqual(updated.name, record.name)
        XCTAssertEqual(updated.members, record.members)
        XCTAssertEqual(updated.dependencies, ["WordStats"])
        XCTAssertEqual(try updated.memberType("flags"), "unsigned int")
        XCTAssertEqual(try updated.memberType("values"), "const WordStats *[2]")
        let scalar = try updated.changingMemberType("values", to: "float")
        XCTAssertEqual(try scalar.memberType("values"), "float")
        XCTAssertTrue(scalar.dependencies.isEmpty)
        for invalid in ["", "void", "const void", "int[0]", "int[2][4]", "int replacement", "int; char extra", "Payload"] {
            XCTAssertThrowsError(try record.changingMemberType("values", to: invalid), invalid)
        }
        XCTAssertThrowsError(try record.changingMemberType("missing", to: "int"))
    }

    private func token(_ name: String, after prefix: String, at address: UInt64? = nil) -> VariableReference {
        VariableReference(name: name, line: 0, column: prefix.utf16.count, address: address, access: .read)
    }

    func testSameLineKeepsDistinctAddressesAndOwners() throws {
        let prefix = "/* 🔥 */ "
        let rhs = prefix + "stats->digitCount = "
        let other = rhs + "stats->digitCount + "
        var code = DecompiledFunction(code: other + "other.digitCount;", lineAddresses: [0: 42])
        code.references["stats"] = [token("stats", after: prefix), token("stats", after: rhs)]
        code.references["other"] = [token("other", after: other)]
        let fields = [
            token(key.name, after: prefix + "stats->", at: 44),
            token(key.name, after: rhs + "stats->", at: 40),
            token(key.name, after: other + "other.")
        ]
        code.indexKunaMembers(fields, types: ["stats": "const WordStats *", "other": "struct Other"],
                              declarations: [try LocalDeclaration("struct WordStats { int digitCount; };")])
        XCTAssertTrue(code.hasMemberMetadata)
        let uses = try XCTUnwrap(code.memberReferences[key])
        XCTAssertEqual(uses.map(\.access), [.write, .read])
        XCTAssertEqual(uses.map(\.address), [44, 40])
        XCTAssertEqual(code.memberReferences[MemberKey(owner: "Other", name: key.name)]?.first?.address, 42)
        let selection = PseudocodeMapping.selection(at: fields[1].column, in: code.code, onLine: 0,
            names: ["stats", "other"], variables: code.references, members: code.memberReferences)
        XCTAssertEqual(selection.member, key)
        XCTAssertEqual(selection.reference, uses[1])
        XCTAssertEqual(selection.variable, "stats")
    }

    func testNestedTypesFollowArrayElementsAndAliases() throws {
        let declarations = try LocalDeclaration.parseGroup("""
        struct WordStats { int digitCount; };
        typedef struct WordStats Counts;
        union Batch { Counts rows[3]; Counts *current; };
        """)
        let rhs = "batch->rows[i].digitCount++; return &"
        var code = DecompiledFunction(code: rhs + "(*batch).current->digitCount;", lineAddresses: [:])
        code.references["batch"] = [token("batch", after: ""), token("batch", after: rhs + "(*")]
        code.indexKunaMembers([
            token("rows", after: "batch->"), token(key.name, after: "batch->rows[i]."),
            token("current", after: rhs + "(*batch)."), token(key.name, after: rhs + "(*batch).current->")
        ], types: ["batch": "union Batch *"], declarations: declarations)
        XCTAssertTrue(code.hasMemberMetadata)
        XCTAssertEqual(code.memberReferences[key]?.map(\.access), [.modify, .address])
        let current = MemberKey(owner: "Batch", name: "current")
        XCTAssertEqual(code.memberReferences[current]?.first?.access, .read)
    }

    func testImportedNamesFollowSlotsWithoutTouchingOtherFieldsOrLiterals() throws {
        let owner = "type_0x123"
        let alias = "WordStats"
        var names = KunaMemberNames()
        func change(_ index: Int, _ from: String, _ to: String) {
            let edit = ImportedMemberEdit(owner: owner, kind: "struct", index: index, descriptor: "int,\(index * 4),0",
                                          original: from, name: to)
            names.record(edit, owners: [owner, alias])
        }
        change(0, "digitCount", "previous")
        change(1, "other", "digitCount")
        change(0, "previous", "numberOfDigits")

        let prefix = "/* 🔥 */ stats->"
        let second = prefix + "digitCount = stats->"
        let third = second + "other + unrelated."
        let end = third + #"digitCount; log("digitCount", "#
        var code = DecompiledFunction(code: end + "stats);", lineAddresses: [:])
        let other = MemberKey(owner: owner, name: "other")
        let unrelated = MemberKey(owner: "Unrelated", name: "digitCount")
        code.memberReferences[key] = [token(key.name, after: prefix, at: 42)]
        code.memberReferences[other] = [token(other.name, after: second, at: 44)]
        code.memberReferences[unrelated] = [token(unrelated.name, after: third, at: 46)]
        code.functionReferences[0] = [token("log", after: third + "digitCount; ", at: 50)]
        code.variables = ["stats"]
        code.references["stats"] = [token("stats", after: end, at: 48)]
        try names.apply(to: &code)
        XCTAssertEqual(code.code, #"/* 🔥 */ stats->numberOfDigits = stats->digitCount + unrelated.digitCount; log("digitCount", stats);"#)
        XCTAssertEqual(code.memberReferences[MemberKey(owner: alias, name: "numberOfDigits")]?.first?.address, 42)
        XCTAssertEqual(code.memberReferences[MemberKey(owner: owner, name: "digitCount")]?.first?.address, 44)
        XCTAssertEqual(code.memberReferences[unrelated]?.first?.address, 46)
        for ref in code.memberReferences.values.joined() { XCTAssertNotNil(ref.range(in: code.code)) }
        XCTAssertNotNil(code.functionReferences[0]?.first?.range(in: code.code))
        XCTAssertNotNil(code.references["stats"]?.first?.range(in: code.code))
    }

    func testExplicitOwnerWinsAndUnknownReceiversStayUnresolved() {
        let prefix = "p->digitCount + "
        let last = prefix + "factory(p)->digitCount + "
        var code = DecompiledFunction(code: last + "v->digitCount;", lineAddresses: [:])
        code.references["p"] = [token("p", after: ""), token("p", after: prefix + "factory(")]
        code.references["v"] = [token("v", after: last)]
        let explicit = token(key.name, after: "p->")
        let fields = [explicit, token(key.name, after: prefix + "factory(p)->"), token(key.name, after: last + "v->")]
        code.indexKunaMembers(fields, types: ["p": "Other *", "v": "struct_1 *"],
                              declarations: [], owners: [explicit: "struct WordStats"])
        XCTAssertFalse(code.hasMemberMetadata)
        XCTAssertEqual(code.memberReferences, [key: [explicit]])
    }

    func testMissingMemberDoesNotMatchUnrelatedDeclaration() throws {
        var code = DecompiledFunction(code: "v.digitCount;", lineAddresses: [:])
        code.references["v"] = [token("v", after: "")]
        code.indexKunaMembers([token(key.name, after: "v.")], types: ["v": "Other"],
                              declarations: try LocalDeclaration.parseGroup("""
                              struct WordStats { int digitCount; };
                              struct Other { int words; };
                              """))
        XCTAssertFalse(code.hasMemberMetadata)
        XCTAssertTrue(code.memberReferences.isEmpty)
    }
}
