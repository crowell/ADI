import XCTest
@testable import ADI

final class ARM64AddressPairTests: XCTestCase {
    private let page = Instruction(address: 0x1FFC, bytes: "01000090", opcode: "adrp x1, loc.header",
                                   type: "lea", comment: "Page", target: 0x1000)
    private let add = Instruction(address: 0x2000, bytes: "214c2691", opcode: "add x1, x1, 0x993",
                                  type: "add", comment: "Flag", target: 0x1993, stringLiteral: "--help")

    func testFoldRetainsBothWordsAndNotesAcrossPageBoundary() throws {
        let pair = try XCTUnwrap(ARM64AddressPair(page, add))
        let line = pair.combined(page, add, label: "aHelp", literal: add.stringLiteral)
        XCTAssertEqual(line.opcode, "adrl x1, aHelp")
        XCTAssertEqual(line.target, 0x1993)
        XCTAssertEqual(line.stringLiteral, "--help")
        XCTAssertEqual(line.comment, "Page  ; Flag")
        XCTAssertEqual(line.bytes, page.bytes + add.bytes)
        XCTAssertEqual(line.address, page.address)
        XCTAssertEqual(line.secondAddress, add.address)
        XCTAssertTrue(line.contains(add.address + 3))
        XCTAssertFalse(line.contains(add.address + 4))
    }

    func testSignedPageDisplacementWithoutResolvedReference() {
        var first = page, second = add
        first.target = nil
        second.target = nil
        first.bytes = "e1fffff0" // ADRP X1, -1 page
        XCTAssertEqual(ARM64AddressPair(first, second)?.target, 0x993)
        first.bytes = "210000b0" // ADRP X1, +5 pages
        XCTAssertEqual(ARM64AddressPair(first, second)?.target, 0x6993)
    }

    func testRejectsRegisterChangesAndOtherInstructionForms() {
        var first = page, second = add
        for bytes in ["224c2691", "414c2691", "214c2611", "214c6691", "214c"] {
            // Different destination, different source, W register, shifted ADD, truncated word.
            second.bytes = bytes
            XCTAssertNil(ARM64AddressPair(first, second), bytes)
        }
        first.bytes = "1f000090"
        second.bytes = "ff4f2691"
        XCTAssertNil(ARM64AddressPair(first, second)) // XZR and SP share encoding 31.
        first.bytes = "01000010" // ADR
        XCTAssertNil(ARM64AddressPair(first, add))
    }

    func testRejectsNonAdjacentWordsAndConflictingReference() {
        var second = add
        second.address += 4
        XCTAssertNil(ARM64AddressPair(page, second))
        second.address = add.address
        second.target = 0x2993
        XCTAssertNil(ARM64AddressPair(page, second))
    }
}
