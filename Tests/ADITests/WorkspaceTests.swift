import XCTest
@testable import ADI

final class WorkspaceTests: XCTestCase {
    private var info: BinaryInfo {
        BinaryInfo(format: "ELF", arch: "arm64", bits: 64, entry: 0x1000,
                   functions: [FunctionInfo(address: 0x1000, name: "main", size: 16, signature: "int main (int argc);"),
                               FunctionInfo(address: 0x1010, name: "sym._add", size: 16, signature: "int sym._add ();")],
                   sections: [SectionInfo(address: 0x1000, name: ".text", size: 32, permissions: "r-x"),
                              SectionInfo(address: 0x8000, name: ".data", size: 32, permissions: "rw-")],
                   imports: [], exports: [], symbols: [], hasDecompiler: true)
    }

    func testNavigationScaleSkipsGaps() {
        let scale = AddressScale(info: info)
        XCTAssertEqual(scale.address(0), 0x1000)
        XCTAssertEqual(scale.address(0.5), 0x8000)
        XCTAssertEqual(scale.address(1), 0x801f)
        XCTAssertEqual(scale.position(0x1010), 0.25)
        XCTAssertNil(scale.position(0x1020))
    }

    func testResolveAndRename() {
        var binary = info
        XCTAssertEqual(binary.resolve("main", relativeTo: 0), 0x1000)
        XCTAssertEqual(binary.resolve("_add", relativeTo: 0), 0x1010)
        XCTAssertEqual(binary.resolve(".data", relativeTo: 0), 0x8000)
        XCTAssertEqual(binary.resolve(".text:0000101A", relativeTo: 0), 0x101a)
        XCTAssertEqual(binary.resolve("+10", relativeTo: 0x1000), 0x1010)
        XCTAssertEqual(binary.resolve("-0x10", relativeTo: 0x1000), 0xff0)
        XCTAssertNil(binary.resolve("-1", relativeTo: 0))
        XCTAssertNil(binary.resolve("+1", relativeTo: .max))
        binary.renameFunction(0, to: "i")
        binary.renameFunction(0, to: "start")
        XCTAssertEqual(binary.functions[0].signature, "int start (int argc);")
    }

    func testHistoryBranches() {
        var history = NavigationHistory()
        let a = Location(address: 0x1000, tab: .disassembly)
        let b = Location(address: 0x1010, tab: .pseudo)
        let c = Location(address: 0x8000, tab: .hex)
        history.visit(from: a, to: a)
        XCTAssertEqual(history.previous, [])
        history.visit(from: a, to: b)
        XCTAssertEqual(history.move(from: b, forward: false), a)
        XCTAssertEqual(history.move(from: a, forward: true), b)
        XCTAssertEqual(history.move(from: b, forward: false), a)
        history.visit(from: a, to: c)
        XCTAssertNil(history.move(from: c, forward: true))
        XCTAssertEqual(history.move(from: c, forward: false), a)
    }

    func testDatabaseRoundTripAndChangedBinary() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("input").resolvingSymlinksInPath()
        let saved = directory.appendingPathComponent("snapshot.r2ida")
        try Data([0,1,2]).write(to: input)
        var db = try Database.load(input).1
        db.names[0x1000] = "my_name"
        db.comments[0x1004] = "☕\nSee also init"
        try db.save(to: saved)
        XCTAssertEqual(try Database.load(saved).1, db)
        try Data([0,1,2,3]).write(to: input)
        XCTAssertThrowsError(try Database.load(saved))
    }
}
