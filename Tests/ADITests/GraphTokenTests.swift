import AppKit
import XCTest
@testable import ADI

final class GraphTokenTests: XCTestCase {
    func testFoldedAddressHitDistinguishesRegisterSeparatorAndLabel() throws {
        let instruction = Instruction(address: 0x1000004a4, bytes: "01000090214c2691", opcode: "adrl x1, aHelp",
                                      type: "adrl", comment: "", target: 0x100000993, stringLiteral: "--help")
        for size: CGFloat in [10, 12, 19] {
            var style = CodeStyle(fontSize: size, dark: false)
            style.arm = true
            let row = style.instruction(instruction, mnemonicWidth: 16)
            let width = style.characterWidth
            XCTAssertNil(row.graphOperand(at: -1))
            XCTAssertNil(row.graphOperand(at: width * 15.95))
            let register = try XCTUnwrap(row.graphOperand(at: width * 17.95))
            XCTAssertEqual(register.text, "X1")
            XCTAssertNil(register.target)
            XCTAssertNil(row.graphOperand(at: width * 18.05))
            XCTAssertNil(row.graphOperand(at: width * 19.95))
            for column: CGFloat in [20.05, 22.5, 24.95] {
                let label = try XCTUnwrap(row.graphOperand(at: width * column))
                XCTAssertEqual(label.text, "aHelp")
                XCTAssertEqual(label.target, instruction.target)
            }
            XCTAssertNil(row.graphOperand(at: width * 25.05))
            XCTAssertNil(row.graphOperand(at: row.size().width + 0.5))
        }
    }

    func testBlockLabelsExcludeTheirSuffixAndAccountForWideGlyphs() {
        let style = CodeStyle(fontSize: 12, dark: false)
        let name = "func_🔎"
        let label = style.assemblyLabel(name, target: 0x1000, color: style.labelColor, suffix: ": …")
        let edge = style.text(name, color: style.labelColor).size().width
        XCTAssertEqual(label.graphOperand(at: edge - 0.25)?.target, 0x1000)
        XCTAssertNil(label.graphOperand(at: edge + 0.25))
        XCTAssertNil(NSAttributedString().graphOperand(at: 0))
    }

    func testStackVariableDefinitionAndUsesSelectOnlyTheName() throws {
        var style = CodeStyle(fontSize: 12, dark: false)
        style.arm = true
        for name in ["var_10h", "var_sp_8h", "saved_count"] {
            let variable = StackVariable(name: name, base: "x29", offset: -16)
            let definition = style.stackVariableDefinition(variable)
            XCTAssertEqual(definition.string, name + " = x29-0x10")
            let token = try XCTUnwrap(definition.graphOperand(at: style.characterWidth / 2))
            XCTAssertEqual(token, AssemblyToken(text: name))
            XCTAssertNil(definition.graphOperand(at: (CGFloat(name.count) + 1.5) * style.characterWidth))
            XCTAssertNil(definition.graphOperand(at: (CGFloat(name.count) + 3.5) * style.characterWidth))

            let store = Instruction(address: 0x1000, bytes: "00000000", opcode: "str x0, [\(name)]",
                                    type: "store", comment: name, target: nil, stackVariableNames: [name])
            let load = Instruction(address: 0x1004, bytes: "00000000", opcode: "ldr x1, [\(name)]",
                                   type: "load", comment: "", target: nil, stackVariableNames: [name])
            XCTAssertEqual(AssemblyOperands(load, arm: true).parts.last?.kind, .variable)
            let row = style.instruction(store, mnemonicWidth: 16)
            let range = (row.string as NSString).range(of: name)
            guard range.location != NSNotFound else { return XCTFail("Missing \(name)") }
            XCTAssertNil(row.graphOperand(at: (CGFloat(range.location) - 0.5) * style.characterWidth))
            XCTAssertEqual(row.graphOperand(at: (CGFloat(NSMaxRange(range)) - 0.05) * style.characterWidth), token)
            XCTAssertNil(row.graphOperand(at: (CGFloat(NSMaxRange(range)) + 0.5) * style.characterWidth))

            let listing = CodeListing(instructions: [store, load], function: nil, section: ".text",
                                      showBytes: true, style: style)
            var uses = [NSRange]()
            listing.text.enumerateAssemblyMatches(token) { uses.append($0) }
            let source = listing.text.string as NSString
            XCTAssertEqual(uses.map(source.substring(with:)), [name, name])
            let comment = source.range(of: "; " + name)
            guard comment.location != NSNotFound else { return XCTFail("Missing comment") }
            XCTAssertNil(listing.text.assemblyToken(at: comment.location + 2))
        }
    }

    func testStackTypeAppearsInFrameAndInstructionsWithoutBecomingAnOperand() throws {
        var style = CodeStyle(fontSize: 12, dark: false)
        style.arm = true
        let name = "var_10h", type = "const WordStats *"
        var variable = StackVariable(name: name, base: "sp", offset: 16)
        variable.type = type
        let definition = style.stackVariableDefinition(variable)
        XCTAssertEqual(definition.string, "var_10h = sp+0x10  ; const WordStats *")
        let token = try XCTUnwrap(definition.graphOperand(at: style.characterWidth))
        XCTAssertEqual(token, AssemblyToken(text: name))
        XCTAssertNil(definition.graphOperand(at: definition.size().width - style.characterWidth))

        var line = Instruction(address: 0x1000, bytes: "00000000", opcode: "ldr x0, [var_10h]",
                               type: "load", comment: "my note", target: nil, stackVariableNames: [name])
        line.stackTypes = [name: type, "var_8h": "Other"]
        let row = style.instruction(line, mnemonicWidth: 16)
        let listing = CodeListing(instructions: [line], function: nil, section: ".text", showBytes: false, style: style)
        for text in [row, listing.text] {
            XCTAssertTrue(text.string.hasSuffix("[var_10h] ; const WordStats *  ; my note"), text.string)
            let annotation = (text.string as NSString).range(of: type)
            XCTAssertNil(text.assemblyToken(at: annotation.location))
            var uses = [NSRange]()
            text.enumerateAssemblyMatches(token) { uses.append($0) }
            XCTAssertEqual(uses, [(text.string as NSString).range(of: name)])
        }
        XCTAssertTrue(style.instruction(line, includeComment: false).string.hasSuffix("; const WordStats *"))
        XCTAssertEqual(line.comment, "my note")
    }

    func testRenamedStackOperandKeepsItsIdentityBesideADataReference() {
        var line = Instruction(address: 0x1000, bytes: "", opcode: "mov [saved_arg], str.hello",
                               type: "store", comment: "", target: 0x2000,
                               stringLiteral: "hello", stringLabel: "aHello")
        line.stackVariableNames = ["saved_arg"]
        line.stackTypes = ["saved_arg": "WordStats"]
        let parts = AssemblyOperands(line, arm: false).parts
        XCTAssertEqual(parts.map(\.token), [AssemblyToken(text: "saved_arg"), AssemblyToken(text: "aHello", target: 0x2000)])
        let style = CodeStyle(fontSize: 12, dark: false)
        XCTAssertTrue(style.instruction(line).string.hasSuffix("; \"hello\"  ; WordStats"))
        var call = Instruction(address: 0x1004, bytes: "", opcode: "bl saved_arg", type: "call",
                               comment: "", target: 0x3000, stackVariableNames: ["saved_arg"])
        call.stackTypes = line.stackTypes
        XCTAssertEqual(AssemblyOperands(call, arm: true).parts.last?.token.target, call.target)
        XCTAssertFalse(style.instruction(call).string.contains("WordStats"))
        XCTAssertTrue(AssemblyOperands.isRegister("X1"))
        XCTAssertFalse(AssemblyOperands.isRegister("saved_x1"))
    }
}
