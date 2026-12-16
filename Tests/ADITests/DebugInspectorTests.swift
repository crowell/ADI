import XCTest
@testable import ADI

final class DebugInspectorTests: XCTestCase {
    func testPseudocodeArrowChoosesOneRowForSparseAndRepeatedOffsets() {
        let lines: [Int: UInt64] = [7: 0x140, 2: 0x150, 5: 0x140, 9: 0x100]
        XCTAssertEqual(PseudocodeMapping.row(for: 0x140, in: lines), 5)
        XCTAssertEqual(PseudocodeMapping.row(for: 0x14c, in: lines), 5)
        XCTAssertEqual(PseudocodeMapping.row(for: 0x150, in: lines, exact: true), 2)
        XCTAssertNil(PseudocodeMapping.row(for: 0x170, in: lines, exact: true))
        XCTAssertNil(PseudocodeMapping.row(for: 0x80, in: lines))
    }

    func testRegisterNumbersAndSummaries() {
        XCTAssertEqual(DebugRegisterFormat.number("0x000000010000FF00 main + 24"), 0x10000ff00)
        XCTAssertEqual(DebugRegisterFormat.number("0Xffff"), 0xffff)
        XCTAssertEqual(DebugRegisterFormat.number("  16384"), 16384)
        XCTAssertNil(DebugRegisterFormat.number("<unavailable>"))
        XCTAssertNil(DebugRegisterFormat.number("(-1)"))
        XCTAssertNil(DebugRegisterFormat.number("0x10000000000000000"))
    }

    func testFlagLabelsUseArchitectureBitPositions() {
        XCTAssertEqual(DebugRegisterFormat.flags(name: "cpsr", value: "0x60000000"),
                       ["N 0", "Z 1", "C 1", "V 0"])
        XCTAssertEqual(DebugRegisterFormat.flags(name: "RFLAGS", value: "0x202"),
                       ["CF 0", "PF 0", "AF 0", "ZF 0", "SF 0", "TF 0", "IF 1", "DF 0", "OF 0"])
        XCTAssertTrue(DebugRegisterFormat.flags(name: "x0", value: "0x00000001").isEmpty)
    }
}
