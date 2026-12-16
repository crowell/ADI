import Foundation
import XCTest
@testable import ADI

final class MemberSelectionTests: XCTestCase {
    private let stats = MemberKey(owner: "WordStats", name: "digitCount")
    private let other = MemberKey(owner: "Other", name: "digitCount")

    func testMemberHitTakesPrecedenceOverBaseOnlyInsideItsUTF16Range() {
        let prefix = "void demo()\n"
        let line = "    /* 🧩 */ arg1->digitCount = totals.digitCount + digitCount; // digitCount"
        let text = line as NSString
        let lhs = text.range(of: "digitCount")
        let rhs = text.range(of: "totals.").upperBound
        let members = [
            stats: [VariableReference(name: stats.name, line: 1, column: lhs.location, address: 80, access: .write)],
            other: [VariableReference(name: other.name, line: 1, column: rhs, address: 76, access: .read)]
        ]
        let base = text.range(of: "arg1").location
        let variables = ["arg1": [VariableReference(name: "arg1", line: 1, column: base, address: 80, access: .field)]]
        func hit(_ column: Int) -> PseudocodeSelection {
            let index = prefix.utf16.count + column
            return PseudocodeMapping.selection(at: index, in: prefix + line, onLine: 1, names: ["arg1"],
                                               variables: variables, members: members)
        }
        XCTAssertEqual(hit(base).referenceName, "arg1")
        XCTAssertEqual(hit(base + 3).reference, variables["arg1"]?.first)
        XCTAssertEqual(hit(lhs.location).reference, members[stats]?.first)
        XCTAssertNil(PseudocodeMapping.selection(at: prefix.utf16.count + lhs.location, in: prefix + line,
                                                 onLine: 1, names: ["arg1"], variables: variables, members: [:]).variable)
        XCTAssertNil(hit(lhs.location - 1).member)
        for column in [lhs.location, lhs.upperBound - 1] {
            let selection = hit(column)
            XCTAssertEqual(selection.variable, "arg1")
            XCTAssertEqual(selection.member, stats)
            XCTAssertEqual(selection.referenceName, "WordStats.digitCount")
        }
        XCTAssertNil(hit(lhs.upperBound).member)
        XCTAssertEqual(hit(rhs).member, other)
        XCTAssertNil(hit(text.range(of: "+ ").upperBound).member)
        XCTAssertNil(hit(text.range(of: "digitCount", options: .backwards).location).member)
    }

    func testCalleeSelectionDistinguishesCallsOnOneLineAndTheSignature() {
        let prefix = "void dbg.run(int a)\n"
        let line = "    /* 🌸 */ sym._is_digit(a) + sym._is_digit(a);"
        let code = prefix + line
        let text = line as NSString
        let name = "sym._is_digit"
        let call1 = text.range(of: name)
        let call2 = text.range(of: name, options: .backwards)
        let declaration = VariableReference(name: "dbg.run", line: 0, column: 5, address: 1, access: .declaration)
        let first = VariableReference(name: name, line: 1, column: call1.location, address: 42, access: .read)
        let second = VariableReference(name: name, line: 1, column: call2.location, address: 84, access: .read)
        let arg = VariableReference(name: "a", line: 1, column: call1.upperBound + 1, address: 2, access: .read)
        let functions = [0: [declaration], 1: [first, second]]
        func hit(_ column: Int, row: Int = 1) -> PseudocodeSelection {
            PseudocodeMapping.selection(at: (row == 1 ? prefix.utf16.count : 0) + column, in: code, onLine: row,
                                        names: ["a"], variables: ["a": [arg]], members: [:], functions: functions)
        }
        XCTAssertEqual(hit(9, row: 0).function, declaration)
        for column in call1.location..<call1.upperBound {
            XCTAssertEqual(hit(column).function, first)
            XCTAssertEqual(hit(column).referenceName, name)
        }
        XCTAssertEqual(hit(call2.upperBound - 1).function, second)
        XCTAssertNil(hit(call1.upperBound).function)
        XCTAssertNil(hit(arg.column).function)
        XCTAssertEqual(hit(arg.column).reference, arg)
    }

    func testMissingCalleeMetadataDoesNotTurnCommentsFieldsOrPointersIntoCalls() throws {
        let line = #"if (callback(a)) sym.imp.printf("skip()"); obj.action(); ptr-> other(); /* hidden() */ plain (); // note()"#
        let callback = VariableReference(name: "callback", line: 0, column: 4, address: 10, access: .read)
        let field = MemberKey(owner: "Item", name: "action")
        let action = VariableReference(name: "action", line: 0, column: (line as NSString).range(of: "action").location,
                                       address: 12, access: .read)
        func hit(_ word: String) -> PseudocodeSelection {
            let index = (line as NSString).range(of: word).location
            return PseudocodeMapping.selection(at: index, in: line, onLine: 0, names: ["callback"],
                                               variables: ["callback": [callback]], members: [field: [action]])
        }
        let imported = try XCTUnwrap(hit("printf").function)
        XCTAssertEqual(imported.name, "sym.imp.printf")
        XCTAssertNil(imported.address)
        XCTAssertEqual(hit("sym.").function, imported)
        XCTAssertEqual(hit("plain").function?.name, "plain")
        XCTAssertEqual(hit("action").member, field)
        XCTAssertEqual(hit("callback").reference, callback)
        for word in ["if", "callback", "skip", "action", "other", "hidden", "note"] {
            XCTAssertNil(hit(word).function, word)
        }
        let comment = "/*\nfoo()\n*/"
        XCTAssertNil(PseudocodeMapping.selection(at: 3, in: comment, onLine: 1, names: [],
                                                 variables: [:], members: [:]).function)
    }

    func testNestedFieldsUseTheAnnotatedOwnerAndRejectStaleOrAmbiguousHits() {
        let code = "rows[i].stats->digitCount"
        let column = (code as NSString).range(of: "digitCount").location
        let use = VariableReference(name: stats.name, line: 0, column: column, address: 100, access: .read)
        let members = [stats: [use]]
        XCTAssertEqual(PseudocodeMapping.member(at: column, in: code, onLine: 0, references: members), stats)
        XCTAssertNil(PseudocodeMapping.member(at: column, in: code, onLine: 1, references: members))
        XCTAssertNil(PseudocodeMapping.member(at: column, in: "rows[i].stats->other", onLine: 0, references: members))
        XCTAssertNil(PseudocodeMapping.member(at: column, in: code, onLine: 0, references: [stats: [use], other: [use]]))
        for index in [-1, code.utf16.count, NSNotFound] {
            XCTAssertNil(PseudocodeMapping.member(at: index, in: code, onLine: 0, references: members))
        }
    }
}
