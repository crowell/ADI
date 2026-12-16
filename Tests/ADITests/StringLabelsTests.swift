import XCTest
@testable import ADI

final class StringLabelsTests: XCTestCase {
    private func row(_ address: UInt64, _ literal: String) -> SymbolRow {
        SymbolRow(address: address, name: literal, detail: "ascii")
    }

    func testStringNamesAndLengthLimit() {
        var labels = StringLabels([row(0x1000, "--help"), row(0x2000, "Hello from radare2")])
        XCTAssertEqual(labels[0x1000], "aHelp")
        XCTAssertEqual(labels[0x2000], "aHelloFromRadar")
        XCTAssertEqual(labels.assign("hello from radar station", at: 0x3000), "aHelloFromRadar_0")
        XCTAssertEqual(labels.assign("  say:  hello\tworld!  ", at: 0x4000), "aSayHelloWorld")
        XCTAssertEqual(labels.assign("  item-42\n", at: 0x5000), "aItem42")
    }

    func testAddressOrderingDuplicatesAndExistingSymbols() {
        let rows = [row(30, "Help!"), row(10, "--help"), row(20, "HELP"), row(10, "--help")]
        var labels = StringLabels(rows, reserved: ["aHelp", "aHelp_1"])
        XCTAssertEqual(labels[10], "aHelp_0")
        XCTAssertEqual(labels[20], "aHelp_2")
        XCTAssertEqual(labels[30], "aHelp_3")
        XCTAssertEqual(labels.assign("other", at: 20), "aHelp_2")
        XCTAssertNil(labels[40])
        XCTAssertEqual(labels.assign("help", at: 40), "aHelp_4")
    }

    func testEscapedControlsAndLiteralBackslashes() {
        var labels = StringLabels([])
        XCTAssertEqual(labels.assign(#"line\nnext\tpage\r\n"#, at: 1), "aLineNextPage")
        XCTAssertEqual(labels.assign(#"path\\name"#, at: 2), "aPathName")
        XCTAssertEqual(labels.assign(#"%u %s%s\n"#, at: 3), "aUSS")
    }

    func testAddressBasedFallbackForUnusableText() {
        var labels = StringLabels([], reserved: ["asc_ABC"])
        XCTAssertEqual(labels.assign(" \t\r\n  ", at: 0xabc), "asc_ABC_0")
        XCTAssertEqual(labels.assign("🎉你好", at: 0xdef), "asc_DEF")
        XCTAssertEqual(labels.assign(#"\n\r"#, at: 0x123), "asc_123")
    }

    func testOverridesArePerAddressAndResetDoesNotRenumberNeighbors() throws {
        var labels = StringLabels([row(1, "--help"), row(2, "--help")], reserved: ["main"])
        try labels.rename(at: 1, to: "flags.help")
        XCTAssertEqual(labels.assign("--help", at: 1), "flags.help")
        XCTAssertEqual(labels[2], "aHelp_0")
        XCTAssertEqual(labels.assign("--help", at: 3), "aHelp_1")
        for bad in ["main", "aHelp", "flags.help", "has space", "2nd", "ok\n", "x;y", String(repeating: "a", count: 256)] {
            XCTAssertThrowsError(try labels.rename(at: 2, to: bad))
            XCTAssertEqual(labels[2], "aHelp_0")
        }
        XCTAssertThrowsError(try labels.rename(at: 99, to: "missing"))
        try labels.rename(at: 1, to: "")
        XCTAssertEqual(labels[1], "aHelp")
        XCTAssertTrue(labels.overrides.isEmpty)
        try labels.rename(at: 2, to: "flags.help")
        XCTAssertEqual(labels[2], "flags.help")
        try labels.rename(at: 2, to: "aHelp_0")
        XCTAssertTrue(labels.overrides.isEmpty)
    }
}
