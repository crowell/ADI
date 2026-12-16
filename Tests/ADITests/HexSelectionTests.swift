import XCTest
@testable import ADI

final class HexSelectionTests: XCTestCase {
    func testHexAndASCIIDragsCoverTheSameBytesAcrossRows() throws {
        for columns in [2, 4, 8, 16] {
            let grid = HexGrid(base: 0x1003, count: 35, columns: columns, digits: 16, characterWidth: 8, rowHeight: 15)
            func point(_ column: Int, row: Int) -> CGPoint {
                CGPoint(x: column * 8 + 4, y: row * 15 + 7)
            }
            for i in 0..<columns {
                let address = grid.base + UInt64(i)
                XCTAssertEqual(grid.address(at: point(grid.hexColumn(i), row: 0)), address)
                XCTAssertEqual(grid.address(at: point(grid.hexColumn(i) + 1, row: 0)), address)
                XCTAssertEqual(grid.address(at: point(grid.asciiStart + i, row: 0)), address)
            }
            let hex = try XCTUnwrap(grid.selection(from: point(grid.hexColumn(1), row: 0),
                                                   to: point(grid.hexColumn(0), row: 2)))
            let ascii = try XCTUnwrap(grid.selection(from: point(grid.asciiStart, row: 2),
                                                     to: point(grid.asciiStart + 1, row: 0)))
            XCTAssertEqual(hex.range, (grid.base + 1)...(grid.base + UInt64(columns * 2)))
            XCTAssertEqual(ascii.range, hex.range)
            XCTAssertEqual(ascii.anchor, hex.cursor)
        }
    }

    func testPartialLastRowAndClipboardOrder() throws {
        let grid = HexGrid(base: .max - 18, count: 19, columns: 16, digits: 8, characterWidth: 1, rowHeight: 1)
        XCTAssertEqual(grid.asciiStart, 61)
        XCTAssertEqual(grid.address(at: CGPoint(x: 34, y: 0)), grid.base + 7)
        XCTAssertNil(grid.address(at: CGPoint(x: 64, y: 1)))
        XCTAssertNil(grid.address(at: CGPoint(x: 19, y: 1)))
        let selection = try XCTUnwrap(grid.selection(from: CGPoint(x: 62, y: 1), to: CGPoint(x: 0, y: -2)))
        XCTAssertEqual(selection.cursor, grid.base)
        XCTAssertEqual(grid.address(at: CGPoint(x: 75, y: 1), clamping: true), .max)
        let bytes = HexSelection(anchor: .max, cursor: .max - 3).bytes(in: [0, 0x41, 0x42, 0xFF, 0x0A], base: .max - 4)
        XCTAssertEqual(bytes.hexText, "41 42 FF 0A")
        XCTAssertEqual(bytes.asciiText, "AB..")
        XCTAssertTrue(selection.bytes(in: [0, 1], base: grid.base).isEmpty)
    }

    #if os(macOS)
    @MainActor
    func testShiftExtensionClampsAndResetsOnNavigation() async {
        let model = Workspace()
        model.tabs = [.hex, .disassembly]
        model.tab = .hex
        model.base = 0x100
        model.rawBytes = Array(0...19)
        model.selectBytes(HexSelection(anchor: 0x108, cursor: 0x10A))
        model.extendHexSelection(by: 16)
        XCTAssertEqual(model.hexSelection.range, 0x108...0x113)
        model.extendHexSelection(by: -16)
        XCTAssertEqual(model.hexSelection.range, 0x103...0x108)
        model.extendHexSelection(by: -16)
        XCTAssertEqual(model.hexSelection.range, 0x100...0x108)
        model.selectBytes(HexSelection(anchor: 0x100, cursor: 0x100))
        XCTAssertEqual(model.hexSelection.range, 0x100...0x100)
        model.extendHexSelection(by: 1)
        model.select(0x10B)
        XCTAssertEqual(model.hexSelection.range, 0x10B...0x10B)
        model.closeFile()
    }
    #endif
}
