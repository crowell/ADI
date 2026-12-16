/// The address materialized by an adjacent ARM64 ADRP / ADD pair. Decode
/// the original words so radare2's symbolic page operand cannot change it.
struct ARM64AddressPair: Equatable {
    let register: UInt32
    let target: UInt64

    init?(_ page: Instruction, _ add: Instruction) {
        guard page.address.isMultiple(of: 4), page.address <= UInt64.max - 7,
              add.address == page.address + 4,
              page.bytes.utf8.count == 8, add.bytes.utf8.count == 8,
              let first = UInt32(page.bytes, radix: 16)?.byteSwapped,
              let second = UInt32(add.bytes, radix: 16)?.byteSwapped,
              first & 0x9F00_0000 == 0x9000_0000,      // ADRP
              second & 0xFFC0_0000 == 0x9100_0000      // ADD Xd, Xn, #imm12, no shift
        else { return nil }

        let rd = first & 31
        // If Rd differs from Rn the page register remains live after ADD.
        guard rd != 31, second & 31 == rd, (second >> 5) & 31 == rd else { return nil }
        let imm21 = ((first >> 5) & 0x7_FFFF) << 2 | ((first >> 29) & 3)
        let pages = Int64(imm21) - (imm21 & 0x10_0000 != 0 ? 0x20_0000 : 0)
        let base = (page.address & ~UInt64(0xFFF)) &+ UInt64(bitPattern: pages << 12)
        let address = base | UInt64((second >> 10) & 0xFFF)
        guard add.target == nil || add.target == address else { return nil }
        register = rd
        target = address
    }

    func combined(_ page: Instruction, _ add: Instruction, label: String, literal: String?) -> Instruction {
        let comments = [page.comment, add.comment].filter { !$0.isEmpty }
        return Instruction(address: page.address, bytes: page.bytes + add.bytes,
                           opcode: "adrl x\(register), \(label)", type: "adrl",
                           comment: comments.joined(separator: "  ; "), target: target,
                           stringLiteral: literal, stackVariableNames: page.stackVariableNames, stackTypes: page.stackTypes)
    }
}
