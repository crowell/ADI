import Foundation

struct StackMember: Equatable, Sendable {
    let variable: String
    let key: MemberKey
    var text: String { variable + "." + key.name }
}

/// A display overlay for one function. Keep r2's original slots intact so a
/// reset can recover them, even when it gave a field its own variable name.
struct StackMembers {
    private struct Location: Hashable {
        let base: String
        let offset: Int64

        init(_ register: String, _ offset: Int64) {
            let lower = register.lowercased()
            base = lower == "fp" ? "x29" : lower
            self.offset = offset
        }
    }

    private struct Field {
        let member: StackMember
        let size: UInt64
    }

    private var fields = [Location: [Field]]()
    private var typedSlots = [Location: String]()

    mutating func add(_ variable: StackVariable, members: [TypeInfo.Member]) {
        let origin = Location(variable.base, variable.offset)
        typedSlots[origin] = variable.name
        for field in members {
            guard let delta = Int64(exactly: field.offset), field.size > 0,
                  (try? CType.name(field.key.name)) != nil else { continue }
            let (offset, overflow) = variable.offset.addingReportingOverflow(delta)
            guard !overflow else { continue }
            let member = StackMember(variable: variable.name, key: field.key)
            fields[Location(variable.base, offset), default: []].append(Field(member: member, size: field.size))
        }
    }

    /// Decode the original operand, before r2 replaces e.g. [sp, 0x30]
    /// with [var_30h]. Never infer storage from the suffix of a label.
    func apply(to line: inout Instruction, raw: String) {
        guard !fields.isEmpty, let memory = MemoryOperand(raw, type: line.type) else { return }
        let location = Location(memory.base, memory.offset)
        guard let matches = fields[location], matches.count == 1, let field = matches.first,
              typedSlots[location].map({ $0 == field.member.variable }) ?? true,
              memory.width <= field.size, line.replaceMemoryOperand(with: field.member.text) else { return }
        line.stackMember = field.member
    }
}

extension Instruction {
    mutating func replaceMemoryOperand(with text: String) -> Bool {
        guard let left = opcode.firstIndex(of: "["), let right = opcode.lastIndex(of: "]"), left < right else { return false }
        let range = opcode.index(after: left)..<right
        guard !opcode[range].contains(where: { $0 == "[" || $0 == "]" }) else { return false }
        opcode.replaceSubrange(range, with: text)
        return true
    }
}

/// One fixed-width operand with a constant displacement, before symbolization.
struct MemoryOperand {
    let base: String
    let offset: Int64
    let width: UInt64

    init?(_ raw: String, type: String) {
        guard let open = raw.firstIndex(of: "["), let close = raw.lastIndex(of: "]"), open < close,
              let location = Self.location(raw[raw.index(after: open)..<close].lowercased()) else { return nil }
        (base, offset) = location

        let prefix = raw[..<open].lowercased().split { $0.isWhitespace || $0 == "," }
        switch base {
        case "rbp", "rsp", "ebp", "esp":
            guard prefix.first != "lea", !type.contains("jmp"), !type.contains("call") else { return nil }
            switch prefix.last {
            case "byte": width = 1
            case "word": width = 2
            case "dword": width = 4
            case "qword": width = 8
            case "xmmword": width = 16
            default: return nil
            }
        default:
            // Writeback and register pairs are not single, fixed accesses.
            guard raw[raw.index(after: close)...].allSatisfy(\.isWhitespace), prefix.count == 2,
                  let width = Self.armWidth(prefix[0], register: prefix[1]) else { return nil }
            self.width = width
        }
    }

    private static let memory = try! NSRegularExpression(
        pattern: #"^\s*([a-z0-9]+)\s*(?:(?:,\s*#?\s*([+-]?)|([+-]))\s*(0x[0-9a-f]+|[0-9]+))?\s*$"#
    )

    private static func location(_ expression: String) -> (String, Int64)? {
        let text = expression as NSString
        guard let match = memory.firstMatch(in: expression, range: NSRange(location: 0, length: text.length)) else { return nil }
        let base = text.substring(with: match.range(at: 1))
        guard match.range(at: 4).location != NSNotFound else { return (base, 0) }
        let number = text.substring(with: match.range(at: 4))
        let sign = text.substring(with: match.range(at: match.range(at: 2).location != NSNotFound ? 2 : 3))
        let hex = number.hasPrefix("0x")
        guard let offset = Int64(sign + number.dropFirst(hex ? 2 : 0), radix: hex ? 16 : 10) else { return nil }
        return (base, offset)
    }

    // ARM64's refptr can be 4 even for a 64-bit load or a byte store.
    private static func armWidth(_ opcode: Substring, register: Substring) -> UInt64? {
        switch opcode {
        case "ldrb", "strb", "ldrsb", "ldurb", "sturb", "ldursb": return 1
        case "ldrh", "strh", "ldrsh", "ldurh", "sturh", "ldursh": return 2
        case "ldrsw", "ldursw": return 4
        case "ldr", "str", "ldur", "stur":
            switch register.first {
            case "b": return 1
            case "h": return 2
            case "w", "s": return 4
            case "x", "d": return 8
            case "q": return 16
            default: return nil
            }
        default: return nil
        }
    }
}
