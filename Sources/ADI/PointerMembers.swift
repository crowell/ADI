import Foundation

/// Ghidra tracks the value through register copies, spills and control flow.
/// Bind its field to the specific load or store, never to a register for the
/// lifetime of a function. W0 and X0, for example, share the same storage.
struct PointerAccess: Hashable, Sendable {
    let key: MemberKey
    let offset: UInt64
    let access: VariableReference.Access
}

struct PointerMembers {
    private var sites = [UInt64: (field: TypeInfo.Member, access: VariableReference.Access)]()

    init(_ accesses: [UInt64: Set<PointerAccess>] = [:], fields: [TypeInfo.Member] = []) {
        guard !accesses.isEmpty else { return }
        let byName = Dictionary(grouping: fields.filter { $0.size > 0 && (try? CType.name($0.key.name)) != nil }, by: \.key)
        for (address, uses) in accesses {
            guard uses.count == 1, let use = uses.first, let matches = byName[use.key],
                  matches.count == 1, let field = matches.first, field.offset == use.offset else { continue }
            sites[address] = (field, use.access)
        }
    }

    func apply(to line: inout Instruction, raw: String) {
        guard let site = sites[line.address], line.stackMember == nil,
              let memory = MemoryOperand(raw, type: line.type), memory.base.hasPrefix("x"),
              let reg = Int(memory.base.dropFirst()), (0...28).contains(reg),
              UInt64(exactly: memory.offset) == site.field.offset, memory.width <= site.field.size else { return }
        switch (line.type, site.access) {
        case ("load", .read), ("store", .write), ("load", .modify), ("store", .modify): break
        default: return
        }
        let key = site.field.key
        guard line.replaceMemoryOperand(with: "\(memory.base),#\(key.qualifiedName)") else { return }
        line.pointerMember = key
    }
}
