import XCTest
@testable import ADI

final class VariableDisplayTests: XCTestCase {
    func testRenameAfterRetypingKeepsMemberAndVariableXrefsAligned() throws {
        let source = """
        void count(Stats *arg1, int arg10)
        {
            int iVar1;
            /* 🌱 */ arg1->arg1 = iVar1 + arg1->arg1 + arg10; // arg1
            puts("arg1 iVar1");
        }
        """
        let bytes = Data(source.utf8)
        var annotations = [[String: Any]](), fields = [[String: Any]]()
        var cursor = 0
        func mark(_ word: String, _ kind: String) throws {
            let range = try XCTUnwrap(bytes.range(of: Data(word.utf8), in: cursor..<bytes.count))
            cursor = range.upperBound
            var mark: [String: Any] = ["start": range.lowerBound, "end": range.upperBound, "name": word]
            if kind == "field" {
                mark["owner"] = "Stats"
                mark["address"] = 0x1240
                fields.append(mark)
            } else {
                mark["type"] = kind
                if kind == "syntax_highlight" { mark["syntax_highlight"] = "datatype" }
                annotations.append(mark)
            }
        }
        try mark("arg1", "function_parameter")
        try mark("arg10", "function_parameter")
        try mark("int", "syntax_highlight")
        try mark("iVar1", "local_variable")
        annotations.append(["type": "offset", "start": cursor, "end": bytes.count, "offset": 0x1234])
        try mark("arg1", "function_parameter")
        try mark("arg1", "field")
        try mark("iVar1", "local_variable")
        try mark("arg1", "function_parameter")
        try mark("arg1", "field")
        try mark("arg10", "function_parameter")
        var function = DecompiledFunction(source: source, annotations: annotations, fields: fields)
        function.displayTypes(["iVar1": .init(base: "Record", depth: 1, constant: false)])
        let addresses = function.lineAddresses
        try function.displayNames(["arg1": "stats", "iVar1": "p"])
        XCTAssertEqual(function.code, """
        void count(Stats *stats, int arg10)
        {
            Record *p;
            /* 🌱 */ stats->arg1 = p + stats->arg1 + arg10; // arg1
            puts("arg1 iVar1");
        }
        """)
        XCTAssertEqual(function.variables, ["stats", "arg10", "p"])
        XCTAssertEqual(function.displayOnlyTypes, ["p"])
        XCTAssertEqual(function.lineAddresses, addresses)
        XCTAssertNil(function.references["arg1"])
        XCTAssertEqual(function.references["stats"]?.map(\.access), [.declaration, .field, .read])
        let key = MemberKey(owner: "Stats", name: "arg1")
        let uses = try XCTUnwrap(function.memberReferences[key])
        XCTAssertEqual(uses.map(\.address), [0x1240, 0x1240])
        XCTAssertEqual(uses.map(\.access), [.write, .read])
        let lines = function.code.components(separatedBy: "\n")
        for use in Array(function.references.values.joined()) + uses {
            XCTAssertNotNil(use.range(in: lines[use.line]))
        }
    }

    func testSimultaneousSwapsAndAtomicFailureOnInvalidAnnotations() throws {
        let a = VariableReference(name: "a", line: 0, column: 0, address: 1, access: .read)
        let bc = VariableReference(name: "bc", line: 1, column: 0, address: 2, access: .write)
        var function = DecompiledFunction(code: "a\nbc", lineAddresses: [:], variables: ["a", "bc"],
                                          unresolvedTypes: ["a"], references: ["a": [a], "bc": [bc]])
        XCTAssertThrowsError(try function.displayNames(["a": "bc"]))
        XCTAssertThrowsError(try function.displayNames(["missing": "name"]))
        var stale = bc
        stale.column = 1
        function.references["bc"] = [stale]
        XCTAssertThrowsError(try function.displayNames(["a": "changed"]))
        function.references["bc"] = [bc, bc]
        XCTAssertThrowsError(try function.displayNames(["a": "changed"]))
        XCTAssertEqual(function.code, "a\nbc")
        XCTAssertEqual(function.references["a"], [a])
        function.references["bc"] = [bc]
        try function.displayNames(["a": "bc", "bc": "a"])
        XCTAssertEqual(function.code, "bc\na")
        XCTAssertEqual(function.references["bc"]?.first?.address, 1)
        XCTAssertEqual(function.references["a"]?.first?.access, .write)
        XCTAssertEqual(function.unresolvedTypes, ["bc"])
    }
}
