import XCTest
@testable import ADI

final class StructLayoutTests: XCTestCase {
    private func form(_ source: String) throws -> TypeDraft.Form {
        .from(try LocalDeclaration(source))
    }

    func testIntegerFieldsUseBackendRecognizedSpellings() throws {
        let record = try LocalDeclaration("""
            struct Record {
                unsigned counts[3]; signed delta; const signed int limit;
                unsigned char flag; signed char code; unsigned long long mask;
            };
            """)
        let fields = TypeDraft.Form.from(record)
        XCTAssertEqual(fields.rows.map(\.type), ["unsigned int", "int", "const int",
                                                 "unsigned char", "signed char", "unsigned long long"])
        let layout = StructLayout(fields)
        XCTAssertEqual(fields.rows.map { layout.fields[$0.id]?.size }, [12, 4, 4, 1, 1, 8])
        XCTAssertEqual(try LocalDeclaration("typedef const unsigned Count;").source, "typedef const unsigned int Count;")
        XCTAssertEqual(try LocalDeclaration(record.source).command, record.command)
    }

    func testArrayAlignmentAndTrailingPadding() throws {
        let record = try form("struct Record { char tag; uint16_t data[3]; const char *name; uint8_t flag; };")
        let layout = StructLayout(record)
        let fields = record.rows.compactMap { layout.fields[$0.id] }
        XCTAssertEqual(fields.map(\.offset), [0, 2, 8, 16])
        XCTAssertEqual(fields.map(\.size), [1, 6, 8, 1])
        XCTAssertEqual(fields.map(\.padding), [0, 1, 0, 0])
        XCTAssertEqual(layout.alignment, 8)
        XCTAssertEqual(layout.size, 24)
        XCTAssertEqual(layout.padding, 8)
        let narrow = StructLayout(record, catalog: .init(bits: 32))
        XCTAssertEqual(narrow.size, 16)
        XCTAssertEqual(narrow.fields[record.rows[3].id]?.offset, 12)
    }

    func testEmbeddedTypesUnionsAndTypedefs() throws {
        let catalog = StructLayout.Catalog(declarations: [
            "typedef uint32_t Identifier;",
            "struct Entry { Identifier key; char kind; };"
        ])
        var record = try form("struct Packet { char tag; struct Entry entries[2]; struct Packet *next; };")
        let layout = StructLayout(record, catalog: catalog)
        XCTAssertEqual(record.rows.map { layout.fields[$0.id]?.offset }, [0, 4, 24])
        XCTAssertEqual(layout.fields[record.rows[1].id]?.size, 16)
        XCTAssertEqual(layout.size, 32)
        record.union = true
        let overlay = StructLayout(record, catalog: catalog)
        XCTAssertEqual(record.rows.map { overlay.fields[$0.id]?.offset }, [0, 0, 0])
        XCTAssertEqual(overlay.size, 16)
        XCTAssertEqual(overlay.padding, 0)
    }

    func testUnresolvedTypesAndInvalidInputLeaveUnknownOffsetsBlank() throws {
        var record = try form("struct Unknown { int first; Missing data; int last; };")
        let layout = StructLayout(record)
        XCTAssertNil(layout.size)
        XCTAssertNil(layout.fields[record.rows[2].id]?.offset)
        record.rows[1].name = "first"
        record.rows[2].value = "0"
        let invalid = StructLayout(record)
        XCTAssertNotNil(invalid.fields[record.rows[1].id]?.problem)
        XCTAssertNotNil(invalid.fields[record.rows[2].id]?.problem)
        XCTAssertNil(invalid.fields[record.rows[2].id]?.size)
    }

    func testRecursiveAndOversizedLayoutsAreUnresolved() throws {
        let catalog = StructLayout.Catalog(declarations: [
            "typedef A B;", "typedef B A;",
            "struct Big { uint64_t x[1048576]; };",
            "struct Bigger { struct Big blocks[1048576]; };"
        ])
        let recursive = try form("struct Recursive { A value; };")
        XCTAssertNil(StructLayout(recursive, catalog: catalog).size)
        let overflowing = try form("struct Huge { struct Bigger blocks[1048576]; };")
        XCTAssertNil(StructLayout(overflowing, catalog: catalog).size)
    }
}
