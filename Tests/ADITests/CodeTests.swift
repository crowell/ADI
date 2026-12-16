import AppKit
import XCTest
@testable import ADI

final class CodeTests: XCTestCase {
    private let style = CodeStyle(fontSize: 12, dark: false)

    func testStringCommentsAreQuotedGrayAndIndependentOfUserNotes() throws {
        let line = Instruction(address: 0x1004, bytes: "214c2691", opcode: "add x1, x1, 0x993",
                               type: "add", comment: "Check the flag", target: 0x1993, stringLiteral: "--help")
        for dark in [false, true] {
            let theme = CodeStyle(fontSize: 12, dark: dark)
            let listing = CodeListing(instructions: [line], function: nil, section: ".text", showBytes: false, style: theme)
            for text in [theme.instruction(line), listing.text] {
                let source = text.string as NSString
                XCTAssertTrue(text.string.hasSuffix("; \"--help\"  ; Check the flag"))
                for (token, color) in [("; \"--help\"", theme.detailColor), ("; Check the flag", theme.commentColor)] {
                    let range = source.range(of: token)
                    guard range.location != NSNotFound else { return XCTFail("Missing \(token)") }
                    XCTAssertEqual(text.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor, color)
                }
            }
        }
    }

    func testEscapedAndLongStringCommentsStayOnOneInstructionRow() {
        var line = Instruction(address: 0x1004, bytes: "214c2691", opcode: "add x1, x1, 0x993",
                               type: "add", comment: "", target: 0x1993,
                               stringLiteral: "A\t\"🔥\"\nraw\\n\u{2028}tail")
        XCTAssertTrue(style.instruction(line).string.hasSuffix(#"; "A\t\"🔥\"\nraw\n\ntail""#))
        line.stringLiteral = String(repeating: "x", count: 90)
        XCTAssertTrue(style.instruction(line).string.hasSuffix("…\""))
        let listing = CodeListing(instructions: [line], function: nil, section: ".text", showBytes: false, style: style)
        XCTAssertTrue(listing.text.string.hasSuffix("\"\(line.stringLiteral!)\""))
        XCTAssertEqual(listing.addresses, [line.address])
    }

    func testARMFormattingAndDebugSymbolsPreserveSource() {
        var arm = style
        arm.arm = true
        var line = Instruction(address: 0x1004, bytes: "00000000", opcode: "str x8, [sp, 0x10]",
                               type: "store", comment: "", target: nil)
        XCTAssertEqual(arm.instruction(line).string, "STR     X8, [SP, 0x10]")
        XCTAssertEqual(line.opcode, "str x8, [sp, 0x10]")
        line.opcode = "bl dbg.count_words"
        line.type = "call"
        XCTAssertEqual(arm.instruction(line).string, "BL      count_words")
        XCTAssertTrue(line.contains(0x1007))
        XCTAssertFalse(line.contains(0x1008))
        let function = FunctionInfo(address: 0x1000, name: "dbg.main", size: 8, signature: "int dbg.main (int argc);")
        XCTAssertEqual(function.displaySignature, "int main(int argc);")
        XCTAssertEqual(StackVariable(name: "var_8", base: "x29", offset: -8).location, "x29-0x8")
    }

    func testGeneratedRowsKeepAddressAndBranchMapping() throws {
        let start: UInt64 = 0x100000100
        let function = FunctionInfo(address: start, name: "sym._main", size: 16, signature: "int _main(void);")
        let source = [
            Instruction(address: start, bytes: "01020304", opcode: "cbz w0, 0x10000010c",
                        type: "cjmp", comment: "🗂 first\nsecond", target: start + 12),
            Instruction(address: start + 4, bytes: "05060708", opcode: "bl sym.imp.puts",
                        type: "call", comment: "", target: 0x200000000),
            Instruction(address: start + 8, bytes: "090a0b0c", opcode: "b 0x100000100",
                        type: "jmp", comment: "", target: start),
            Instruction(address: start + 12, bytes: "0d0e0f10", opcode: "ret",
                        type: "ret", comment: "", target: nil)
        ]
        let listing = CodeListing(instructions: source, function: function, section: "0.__TEXT.__text",
                                  showBytes: true, style: style)
        let lines = listing.text.string.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, listing.addresses.count)
        XCTAssertEqual(listing.edges.count, 2)
        XCTAssertNotEqual(listing.edges.first?.lane, listing.edges.last?.lane)
        XCTAssertEqual(listing.instructionRows.count, source.count)
        let branch = try XCTUnwrap(listing.instructionRows[start])
        let end = try XCTUnwrap(listing.instructionRows[start + 12])
        XCTAssertTrue(lines[branch].contains("01 02 03 04"))
        XCTAssertTrue(lines[branch].contains("w0, loc_10000010C"))
        XCTAssertTrue(lines[branch].contains("; 🗂 first second"))
        XCTAssertTrue(lines[end - 1].contains("loc_10000010C:"))
        XCTAssertEqual(listing.references[end - 1], start)
        XCTAssertEqual(listing.edges.first(where: \.conditional)?.target, end)
        for (index, address) in listing.addresses.enumerated() {
            let prefix = (listing.text.string as NSString).substring(with: listing.prefixRanges[index])
            XCTAssertEqual(prefix, "__text:" + address.padded(64))
        }
    }

    func testOperandMetadataSurvivesListingPrefixesRewritesAndUTF16Comments() throws {
        let lines = [
            Instruction(address: 0x1000, bytes: "01020304", opcode: "tbz x1, 3, 0x1008",
                        type: "cjmp", comment: "🧭 X1", target: 0x1008),
            Instruction(address: 0x1004, bytes: "05060708", opcode: "bl sym.imp.strcmp",
                        type: "call", comment: "", target: 0x2000),
            Instruction(address: 0x1008, bytes: "090a0b0c", opcode: "ldr x10, [x1, -4]",
                        type: "load", comment: "", target: nil),
            Instruction(address: 0x100c, bytes: "01000090214c2691", opcode: "adrl x1, a1",
                        type: "adrl", comment: "a1", target: 0x2993, stringLiteral: "1")
        ]
        var arm = style
        arm.arm = true
        let text = CodeListing(instructions: lines, function: nil, section: ".text", showBytes: true, style: arm).text
        let ns = text.string as NSString
        func token(_ name: String, last: Bool = false) -> AssemblyToken? {
            text.assemblyToken(at: ns.range(of: name, options: last ? .backwards : []).location)
        }
        XCTAssertEqual(token("loc_1008")?.target, 0x1008)
        XCTAssertEqual(token("loc_1008", last: true), token("loc_1008"))
        XCTAssertEqual(token("_strcmp"), AssemblyToken(text: "_strcmp", target: 0x2000))
        XCTAssertEqual(token("3,"), AssemblyToken(text: "3"))
        XCTAssertEqual(token("-4"), AssemblyToken(text: "-4"))
        XCTAssertEqual(token("a1"), AssemblyToken(text: "a1", target: 0x2993))
        XCTAssertNil(token("a1", last: true))
        XCTAssertNil(token(".text"))
        XCTAssertNil(text.assemblyToken(at: NSNotFound))
        var hits = [NSRange]()
        text.enumerateAssemblyMatches(try XCTUnwrap(token("X1"))) { hits.append($0) }
        XCTAssertEqual(hits.map(ns.substring(with:)), ["X1", "X1", "X1"])
    }

    func testExternalJumpPreservesNumericOperand() {
        let instruction = Instruction(address: 0xc000, bytes: "1234", opcode: "jmp 0xbeef", type: "jmp",
                                      comment: "", target: 0xbeef)
        let listing = CodeListing(instructions: [instruction], function: nil, section: ".text",
                                  showBytes: false, style: style)
        XCTAssertTrue(listing.text.string.hasPrefix(".text:0000C000 "))
        XCTAssertTrue(listing.text.string.hasSuffix("jmp     0xbeef"))
        let index = (listing.text.string as NSString).range(of: "0xbeef").location
        XCTAssertEqual(listing.text.assemblyToken(at: index)?.target, 0xbeef)
        XCTAssertTrue(listing.edges.isEmpty)
    }

    func testPseudocodePreservesSourceAndHighlightsWholeTokens() throws {
        let code = """
        if (uVar7 != 0) {
            sym.imp.puts("λ🌱 // quote"); /* a
            multiline comment */
        }
        """
        for dark in [true, false] {
            let theme = CodeStyle(fontSize: 12, dark: dark)
            let text = theme.pseudocode(code)
            func color(_ substring: String) throws -> NSColor {
                let index = (code as NSString).range(of: substring).location
                return try XCTUnwrap(text.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor)
            }
            XCTAssertEqual(text.string, code)
            XCTAssertEqual(try color("sym.imp.puts"), theme.labelColor)
            XCTAssertEqual(try color("λ"), try color("// quote"))
            XCTAssertEqual(try color("/*"), try color("multiline"))
            XCTAssertNotEqual(try color("λ"), try color("multiline"))
        }
    }
}
