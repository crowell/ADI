import XCTest
@testable import ADI

final class AddressScaleTests: XCTestCase {
    private var info: BinaryInfo {
        BinaryInfo(format: "ELF", arch: "arm", bits: 64, entry: 0x1000,
                   functions: [FunctionInfo(address: 0x1000, name: "main", size: 15, signature: "")],
                   sections: [
                    SectionInfo(address: 0x1000, name: ".text", size: 15, permissions: "r-x"),
                    SectionInfo(address: 0x8000, name: ".data", size: 7, permissions: "rw-")
                   ], imports: [], exports: [], symbols: [], decompilers: [.pdc])
    }

    func testClickKeepsPreviewedByteInsideFunction() throws {
        let scale = AddressScale(info: info)
        let position = try XCTUnwrap(scale.position(0x100B))
        for view in [Subview.disassembly, .pseudo, .hex] {
            XCTAssertEqual(scale.destination(position, in: info, from: view), Location(address: 0x100B, tab: view))
        }
        XCTAssertEqual(scale.destination(position, in: info, from: .types), Location(address: 0x100B, tab: .disassembly))
        XCTAssertEqual(scale.destination(1, in: info, from: .pseudo), Location(address: 0x8006, tab: .hex))
    }

    @MainActor
    func testFoldedInstructionActionsKeepTheNavigationByte() async {
        let line = Instruction(address: 0x1000, bytes: "0100009001000091", opcode: "adrl x1, data",
                               type: "adrl", comment: "")
        #if os(macOS)
        let model = Workspace()
        defer { model.closeFile() }
        model.graphEnabled = false
        #else
        let model = LinuxWorkspace()
        defer { model.close() }
        model.graph = false
        #endif
        model.info = info
        model.instructions = [line]
        model.address = 0x1002
        XCTAssertEqual(model.instructionAddress, 0x1000)
        model.address = 0x1007
        XCTAssertEqual(model.instructionAddress, 0x1004)
        #if os(macOS)
        model.perform(.comment)
        XCTAssertEqual(model.dialogAddress, 0x1004)
        #else
        model.toggleBreakpoint()
        XCTAssertEqual(model.debugger.breakpoints, [0x1004])
        #endif
        XCTAssertEqual(model.address, 0x1007)
    }

    func testSectionBoundarySurvivesFractionalRounding() throws {
        let scale = AddressScale(info: info)
        // 15 / 22 * 22 lands just below 15 in binary floating point.
        let start = try XCTUnwrap(scale.position(0x8000))
        XCTAssertEqual(scale.address(start), 0x8000)
        XCTAssertEqual(scale.address(start.nextDown), 0x100E)
    }

    func testOverlapsAndUnmappedBytesHaveNoExtraPositions() throws {
        var binary = info
        binary.sections.insert(SectionInfo(address: 0x100A, name: "alias", size: 8, permissions: "r-x"), at: 1)
        binary.mappings = [0x1002...0x1004, 0x1009...0x1010, 0x8000...0x8001]
        let scale = AddressScale(info: binary)
        let addresses = binary.mappings.flatMap { Array($0) }
        XCTAssertEqual(scale.count, Double(addresses.count))
        XCTAssertNil(scale.position(0x1005))
        XCTAssertNil(scale.position(0x1011))
        for (index, address) in addresses.enumerated() {
            XCTAssertEqual(scale.position(address), Double(index) / scale.count)
            XCTAssertEqual(scale.address(Double(index) / scale.count), address)
        }
        XCTAssertEqual(scale.address(-1), addresses.first)
        XCTAssertEqual(scale.address(1), addresses.last)
    }
}
