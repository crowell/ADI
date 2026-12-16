import XCTest
@testable import ADI

final class StackMemberTests: XCTestCase {
    private let digitCount = MemberKey(owner: "WordStats", name: "digitCount")

    private func layout(base: String = "sp", offset: Int64 = 40) -> StackMembers {
        var index = StackMembers()
        index.add(StackVariable(name: "var_28h", base: base, offset: offset), members: [
            .init(key: MemberKey(owner: "WordStats", name: "enabled"), offset: 0, size: 1),
            .init(key: MemberKey(owner: "WordStats", name: "words"), offset: 4, size: 4),
            .init(key: digitCount, offset: 8, size: 4)
        ])
        return index
    }

    private func render(_ raw: String, disasm: String? = nil, in index: StackMembers) -> Instruction {
        var line = Instruction(address: 0x1000, bytes: "", opcode: disasm ?? raw, type: "load",
                               comment: "[sp, 0x30]", target: nil)
        index.apply(to: &line, raw: raw)
        return line
    }

    func testDirectFrameAccessesPreserveBaseSignWidthAndTokenIdentity() throws {
        let stack = layout()
        let line = render("ldr w8, [sp, #0x30]", disasm: "ldr w8, [var_30h]", in: stack)
        XCTAssertEqual(line.opcode, "ldr w8, [var_28h.digitCount]")
        XCTAssertEqual(line.comment, "[sp, 0x30]")
        let operands = AssemblyOperands(line, arm: true)
        XCTAssertEqual(operands.parts.map(\.token), [AssemblyToken(text: "W8"), AssemblyToken(text: "var_28h"),
                                                      AssemblyToken(text: "digitCount", member: digitCount)])
        XCTAssertEqual(operands.parts.last?.token.referenceTitle, "Cross references to WordStats.digitCount")
        XCTAssertEqual(render("strb w0, [sp, 40]", in: stack).opcode, "strb w0, [var_28h.enabled]")
        XCTAssertEqual(render("ldrsw x8, [sp, 44]", in: stack).opcode, "ldrsw x8, [var_28h.words]")
        let arm = layout(base: "x29", offset: -24)
        XCTAssertEqual(render("stur w8, [fp, #-0x10]", in: arm).stackMember?.key, digitCount)
        XCTAssertEqual(render("ldur w8, [x29, -16]", in: arm).stackMember?.key, digitCount)
        let intel = layout(base: "rbp", offset: -24)
        XCTAssertEqual(render("mov dword [rbp - 0x10], eax", in: intel).opcode, "mov dword [var_28h.digitCount], eax")
        XCTAssertNil(render("mov rax, qword [rbp - 0x10]", in: intel).stackMember)
        XCTAssertNil(render("lea rax, [rbp - 0x10]", in: intel).stackMember)
    }

    func testPaddingPairsIndexedAccessAndWideCopiesKeepOriginalText() {
        let index = layout()
        for raw in ["ldr w8, [sp, 0x28]", "ldr x8, [sp, 0x2c]", "strb w1, [sp, 41]",
                    "ldr w8, [sp, 52]", "ldr w8, [x29, 48]", "ldr w8, [x0, 48]", "add x0, sp, 48",
                    "ldp w1, w2, [sp, 48]", "ldr w1, [sp, 48]!", "str w1, [sp, 48], 4",
                    "ldr w1, [sp, x9, lsl 2]", "ldr w8, [sp, 0xFFFFFFFFFFFFFFFF]"] {
            let line = render(raw, in: index)
            XCTAssertNil(line.stackMember, raw)
            XCTAssertEqual(line.opcode, raw)
        }
    }

    func testOverlappingAssignmentsDoNotGuessWhichFieldToShow() {
        var index = layout()
        let slot = StackVariable(name: "other", base: "sp", offset: 48)
        index.add(slot, members: [])
        XCTAssertNil(render("ldr w8, [sp, 48]", in: index).stackMember)
        index.add(slot, members: [.init(key: MemberKey(owner: "Other", name: "n"), offset: 0, size: 4)])
        XCTAssertNil(render("ldr w8, [sp, 48]", in: index).stackMember)
    }
}
