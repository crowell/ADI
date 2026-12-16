import Foundation
import XCTest
@testable import ADI

final class TypeEditingTests: XCTestCase {
    func testFormAndDeclarationEditingStayInSync() throws {
        var draft = TypeDraft()
        XCTAssertEqual(draft.tab, .declaration)
        draft.source = "union Payload { const char **label; unsigned long ids[16]; };"
        draft.select(.structure)
        XCTAssertTrue(draft.form.union)
        XCTAssertEqual(draft.form.name, "Payload")
        XCTAssertEqual(draft.form.rows.map(\.type), ["const char **", "unsigned long"])
        XCTAssertEqual(draft.form.rows.map(\.value), ["", "16"])
        draft.form.rows.swapAt(0, 1)
        draft.form.rows[0].value = "4"
        draft.form.union = false
        draft.select(.declaration)
        XCTAssertEqual(draft.source, "struct Payload {\n    unsigned long ids[4];\n    const char ** label;\n};")

        draft.source = "enum Color { red = 0xA, green, blue = 12 };"
        draft.select(.enumeration)
        XCTAssertEqual(draft.form.rows.map(\.name), ["red", "green", "blue"])
        XCTAssertEqual(draft.form.rows.map(\.value), ["10", "", "12"])
        draft.form.rows[2].value = "0xff"
        draft.select(.structure)
        XCTAssertEqual(draft.form.name, "Payload")
        draft.select(.declaration)
        XCTAssertEqual(draft.source, "enum Color {\n    red = 10,\n    green,\n    blue = 255\n};")
    }

    func testFormSizeAndIncompleteEdits() throws {
        var draft = TypeDraft()
        draft.source = "typedef uint32_t MyWord;"
        draft.select(.structure)
        draft.form.name = "Buffer"
        draft.form.byteCount = "0"
        XCTAssertThrowsError(try draft.submission())
        draft.select(.declaration)
        XCTAssertEqual(draft.source, "typedef uint32_t MyWord;")
        draft.select(.structure)
        XCTAssertEqual(draft.form.name, "Buffer")
        draft.form.byteCount = "64"
        XCTAssertEqual(try draft.submission(), "struct Buffer {\n    uint8_t data[64];\n};")
        draft.form.addMember()
        XCTAssertEqual(draft.form.rows.first?.name, "data")
        XCTAssertThrowsError(try draft.submission())
        draft.form.rows[1].name = "length"
        XCTAssertEqual(try LocalDeclaration(draft.submission()).members, ["data", "length"])
        draft.form.rows[1].type = "int hidden; int"
        XCTAssertThrowsError(try draft.submission())
        draft.select(.enumeration)
        draft.form.name = "Status"
        draft.form.rows[0].name = "ok"
        draft.form.rows[0].value = "0, injected = 1"
        XCTAssertThrowsError(try draft.submission())
    }

    func testParseAndValidateDeclarations() throws {
        let point = try LocalDeclaration("typedef struct { int x; /* depth */ float z; char name[16]; } Point;")
        XCTAssertEqual(point.name, "Point")
        XCTAssertEqual(point.members, ["x", "z", "name"])
        XCTAssertEqual(point.source, try LocalDeclaration(point.source).source)
        let node = try LocalDeclaration("struct Node { struct Node *next; Point p; };")
        XCTAssertEqual(node.dependencies, ["Point"])
        let prototype = try FunctionDeclaration("const Point *sym.helper (const struct Node *node, size_t n);")
        XCTAssertEqual(prototype.name, "sym.helper")
        XCTAssertEqual(prototype.returnType, "const Point *")
        XCTAssertEqual(prototype.dependencies, ["Point", "Node", "size_t"])
        XCTAssertThrowsError(try prototype.prototype(for: "name; q"))
    }

    func testParseDeclarationsAsAGroup() throws {
        let batch = try LocalDeclaration.parseGroup("""
        // A definition that uses a type below.
        struct S { ID first; ID second; };
        /* ; } */ typedef uint32_t ID;
        enum State { ready, finished = 64 };
        """)
        XCTAssertEqual(batch.map(\.name), ["S", "ID", "State"])
        XCTAssertThrowsError(try LocalDeclaration.parseGroup("typedef int ID; q;"))
        XCTAssertThrowsError(try LocalDeclaration.parseGroup("typedef int ID; struct S { int broken;"))
    }

    func testRejectInvalidAndMultiCommandInput() throws {
        for source in ["struct Empty {};", "struct S {int value; double value;};",
                       "struct S {struct S recurse;};", "struct S {int data[0];};",
                       "struct S {int i;}; q", "struct S {int i;};\n\"iI\"",
                       "typedef int A @ main;", "typedef int *;", "enum Bad { A = 1 | 2 };",
                       "typedef uint32_t Value; typedef int Overwrite;",
                       "typedef int Bad\nq;", "struct S {int /*bad**/ y;};\u{0}"] {
            XCTAssertThrowsError(try LocalDeclaration(source), source)
        }
        for source in ["int main(int x) @ 0", "int main (int count, int count)",
                       "void main(void); q", "int name (int *arg)\nq",
                       "int main (int x);;","int main(int x, typedef int Trojan)"] {
            XCTAssertThrowsError(try FunctionDeclaration(source), source)
        }
    }

    func testLocalTypesAndPrototypeRoundTrip() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let binary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: binary) }
        let clang = Process()
        clang.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        clang.arguments = ["clang", "-O0", "-o", binary.path, root.appendingPathComponent("Examples/WordCount.c").path]
        try clang.run()
        clang.waitUntilExit()
        XCTAssertEqual(clang.terminationStatus, 0)

        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        var bytes = TypeDraft()
        bytes.select(.structure)
        bytes.form.name = "OpaqueBuffer"
        bytes.form.byteCount = "48"
        let declarations = [
            "struct Record { Word count; char text[8]; };",
            "typedef uint32_t Word;",
            "enum Stage { Empty, Active = 0x10, Finished };",
            "union Number { int integer; float decimal; };",
            try bytes.submission()
        ]
        try await engine.setLocalTypes(declarations)
        let types = try await engine.types()
        let entry = try XCTUnwrap(types.first { $0.name == "Record" })
        XCTAssertTrue(entry.declaration.contains("text[8]"))
        XCTAssertEqual(entry.size, 12)
        XCTAssertEqual(types.first { $0.name == "OpaqueBuffer" }?.size, 48)
        XCTAssertTrue(entry.memberLayout.contains { $0.contains("0x4") && $0.contains("text") })
        XCTAssertTrue(types.contains { $0.kind == "Union" && $0.name == "Number" })
        XCTAssertTrue(types.contains { $0.kind == "Enum" && $0.declaration.contains("Active = 16") })
        XCTAssertTrue(types.contains { $0.kind == "Typedef" && $0.name == "Word" })
        let next = ["struct Record { Word count; char text[16]; };", "typedef uint32_t Word;"]
        try await engine.setLocalTypes(next)
        let updated = try await engine.types()
        XCTAssertFalse(updated.contains { $0.name == "Number" || $0.name == "Stage" })
        XCTAssertTrue(updated.contains { $0.name == "Record" && $0.declaration.contains("text[16]") })

        for bad in [["struct Record { Missing value; };"], ["typedef uint8_t size_t;"],
                    ["typedef Cycle Cycle;"], [declarations[0]]] {
            do {
                try await engine.setLocalTypes(bad)
                XCTFail("Replaced existing types: \(bad)")
            } catch is TypeIssue {}
        }
        let signature = try await engine.setPrototype("long main (int count, const char **values)", at: info.entry)
        XCTAssertTrue(signature.contains("long main"))
        let decompiled = try await engine.decompile(at: info.entry)
        XCTAssertTrue(decompiled.code.contains("count"))
        let pointer = try await engine.setPrototype("Record *main (Record *r)", at: info.entry)
        do {
            try await engine.setLocalTypes([])
            XCTFail("Deleted a type in use by a function.")
        } catch is TypeIssue {}
        let edits = TypeEdits(declarations: next, signatures: [info.entry: pointer])
        let restored = try JSONDecoder().decode(TypeEdits.self, from: JSONEncoder().encode(edits))
        let fresh = R2Engine()
        defer { fresh.close() }
        var reopened = try await fresh.open(binary)
        let warnings = await fresh.restoreTypes(restored, info: &reopened)
        XCTAssertEqual(warnings, [])
        XCTAssertEqual(reopened.function(at: info.entry)?.signature, pointer)
        let replayed = try await fresh.types()
        XCTAssertTrue(replayed.contains { $0.name == "Record" && $0.declaration.contains("text[16]") })
    }
}
