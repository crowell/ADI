import XCTest
@testable import ADI

final class VariableReferenceTests: XCTestCase {
    func testAnnotatedOccurrencesSurviveUnicodeAndDisplayOverride() throws {
        let source = "\nvoid demo()\n{\n    int iVar1;\n    /* 🧩 */ iVar1 = iVar1 + 1; // iVar1\n}\n"
        let bytes = Data(source.utf8)
        var annotations = [[String: Any]]()
        func add(_ type: String, token: String, from: Int = 0, extra: [String: Any] = [:]) throws -> Int {
            let range = try XCTUnwrap(bytes.range(of: Data(token.utf8), in: from..<bytes.count))
            var row = extra
            row["type"] = type
            row["start"] = range.lowerBound
            row["end"] = range.upperBound
            annotations.append(row)
            return range.upperBound
        }
        let typeEnd = try add("syntax_highlight", token: "int", extra: ["syntax_highlight": "datatype"])
        _ = try add("offset", token: "iVar1 = iVar1", extra: ["offset": 0x1234])
        var next = typeEnd
        for _ in 0..<3 {
            next = try add("local_variable", token: "iVar1", from: next, extra: ["name": "iVar1"])
        }
        annotations.append(try XCTUnwrap(annotations.last))
        var code = DecompiledFunction(source: source, annotations: annotations)
        code.displayTypes(["iVar1": .init(base: "Item", depth: 2, constant: true)])
        let rows = try XCTUnwrap(code.references["iVar1"])
        XCTAssertEqual(rows.map(\.access), [.declaration, .write, .read])
        XCTAssertEqual(rows.map(\.line), [2, 3, 3])
        XCTAssertEqual(rows.map(\.address), [nil, 0x1234, 0x1234])
        let lines = code.code.components(separatedBy: "\n")
        XCTAssertEqual(lines[2], "    const Item **iVar1;")
        for row in rows { XCTAssertNotNil(row.range(in: lines[row.line])) }
        let comment = (code.code as NSString).range(of: "iVar1", options: .backwards)
        XCTAssertNil(PseudocodeMapping.variable(at: comment.location, in: code.code, names: code.variables,
                                                 onLine: 3, references: code.references))
    }

    func testInvalidSavedTemporaryCannotBecomeAnOption() throws {
        let key = TemporaryBinding.snapshot(name: "iVar1", digest: "")
        for (name, type) in [("iVar1;bad", "Record"), ("iVar1\n", "Record"), ("iVar1", "Record\nbad"), ("iVar1", "Record:other"),
                             ("iVar1", "void"), ("iVar1", "Record ***")] {
            let edit = TemporaryTypeEdit(function: 0, name: name, binding: key, type: type)
            XCTAssertThrowsError(try edit.validated())
        }
    }
}
