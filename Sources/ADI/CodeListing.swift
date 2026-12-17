import AppKit

/// Maps generated lines (function headers, labels and instructions) back to the address under the cursor.
struct CodeListing {
    static func typeMenuTitle(for operand: AssemblyToken?, arm: Bool, isStack: (String) -> Bool) -> String? {
        guard let operand, operand.target == nil else { return "Set type…" }
        if let member = operand.member { return "Set type for \(member.qualifiedName)…" }
        guard (arm && RegisterSelection.supports(operand.text)) || isStack(operand.text) else { return nil }
        return "Set struct type for \(operand.text)…"
    }

    struct Edge {
        let source: Int
        let target: Int
        let conditional: Bool
        var lane = 0
    }

    let text: NSAttributedString
    let addresses: [UInt64]
    let instructionRows: [UInt64: Int]
    let references: [Int: UInt64]
    let prefixRanges: [NSRange]
    let edges: [Edge]

    /// Keep a text selection on the same characters after rows are inserted
    /// or evicted above it. Discard it if the selected text itself changed.
    func translate(_ selection: NSRange, to next: CodeListing) -> NSRange? {
        guard let row = prefixRanges.lastIndex(where: { $0.location <= selection.location }),
              let instruction = instructionRows[addresses[row]],
              let newInstruction = next.instructionRows[addresses[row]] else { return nil }
        let shift = next.prefixRanges[newInstruction].location - prefixRanges[instruction].location
        let moved = NSRange(location: selection.location + shift, length: selection.length)
        guard moved.location >= 0, NSMaxRange(moved) <= next.text.length,
              (text.string as NSString).substring(with: selection) == (next.text.string as NSString).substring(with: moved)
        else { return nil }
        return moved
    }

    init(instructions: [Instruction], function: FunctionInfo?, section: String, showBytes: Bool, style: CodeStyle) {
        self.init(instructions: instructions, functions: function.map { [$0] } ?? [],
                  section: section, showBytes: showBytes, style: style)
    }

    init(instructions: [Instruction], functions: [FunctionInfo], section: String, showBytes: Bool, style: CodeStyle) {
        let headers = Dictionary(uniqueKeysWithValues: functions.map { ($0.address, $0) })
        let listing = NSMutableAttributedString()
        var rows: [UInt64: Int] = [:]
        var references: [Int: UInt64] = [:]
        var addresses: [UInt64] = []
        var prefixes: [NSRange] = []
        let longest = showBytes ? instructions.map { $0.bytes.utf8.count / 2 }.max() ?? 0 : 0
        let indent = max(16, longest * 3 + 1)
        let wide = instructions.contains { $0.address > UInt32.max }
        let parts = section.components(separatedBy: ".__")
        let segment = CodeStyle.oneLine(parts.count > 1 ? "__" + parts[parts.count - 1] : section)
        let locations = Set(instructions.map(\.address))
        let jumps = instructions.filter { $0.type.contains("jmp") }
        let refs = Dictionary(grouping: jumps, by: \.target)

        func append(_ string: String, _ color: NSColor) {
            listing.append(style.text(string, color: color))
        }

        func beginRow(_ address: UInt64) {
            if !addresses.isEmpty { append("\n", style.foregroundColor) }
            let prefix = segment + ":" + address.padded(wide ? 64 : 32)
            prefixes.append(NSRange(location: listing.length, length: prefix.utf16.count))
            addresses.append(address)
            append(prefix + " ", style.addressColor)
        }

        func pad(_ count: Int) {
            append(String(repeating: " ", count: max(1, count)), style.foregroundColor)
        }

        for var instruction in instructions {
            let address = instruction.address
            if let function = headers[address] {
                beginRow(address)
                append("; =============== S U B R O U T I N E =======================================", style.detailColor)
                beginRow(address)
                if !function.signature.isEmpty {
                    beginRow(address)
                    append("; " + CodeStyle.oneLine(function.displaySignature), style.detailColor)
                    beginRow(address)
                }
                beginRow(address)
                listing.append(style.assemblyLabel(CodeStyle.oneLine(function.displayName), target: address,
                                                   color: style.labelColor, suffix: ":"))
            } else if let sources = refs[address], let first = sources.first {
                references[addresses.count] = first.address
                beginRow(address)
                let label = Self.label(address)
                listing.append(style.assemblyLabel(label, target: address, color: style.foregroundColor, suffix: ":"))
                pad(indent + 24 - label.count - 1)
                let origin: String
                if let function = functions.last(where: { $0.contains(first.address) }) {
                    origin = CodeStyle.oneLine(function.displayName) + "+" + (first.address - function.address).hex
                } else {
                    origin = first.address.hex
                }
                let direction = first.address < address ? "↑j" : "↓j"
                append("; CODE XREF: " + origin + direction + (sources.count > 1 ? " ..." : ""), style.xrefColor)
            }
            rows[address] = addresses.count
            if let second = instruction.secondAddress { rows[second] = addresses.count }
            beginRow(address)
            if showBytes {
                let bytes = Self.groupBytes(instruction.bytes)
                append(bytes, style.byteColor)
                pad(indent - bytes.count)
            } else {
                pad(indent)
            }
            if let target = instruction.target, instruction.type.contains("jmp"), locations.contains(target) {
                let number = "0x" + String(target, radix: 16)
                if instruction.opcode.lowercased().hasSuffix(number) {
                    let symbol = headers[target]?.displayName ?? Self.label(target)
                    instruction.opcode = String(instruction.opcode.dropLast(number.count)) + symbol
                }
            }
            let printedPrototype = headers[address]?.signature.isEmpty == false
            listing.append(style.instruction(instruction, mnemonicWidth: style.arm ? 16 : 8,
                includeComment: !(instruction.isAutomaticPrototype && printedPrototype), stringLimit: 512))
        }
        let edges = jumps.compactMap { jump -> Edge? in
            guard let target = jump.target, let from = rows[jump.address], let to = rows[target] else { return nil }
            return Edge(source: from, target: to, conditional: jump.type.contains("cjmp"))
        }
        self.text = listing
        self.addresses = addresses
        self.instructionRows = rows
        self.references = references
        self.prefixRanges = prefixes
        self.edges = Self.route(edges)
    }

    private static func label(_ address: UInt64) -> String {
        "loc_" + address.hex
    }

    private static func groupBytes(_ hex: String) -> String {
        var result = ""
        for (index, char) in hex.uppercased().enumerated() {
            if index > 0 && index % 2 == 0 { result.append(" ") }
            result.append(char)
        }
        return result
    }

    private static func route(_ edges: [Edge]) -> [Edge] {
        var occupiedThrough = Array(repeating: -1, count: 6)
        return edges.sorted { min($0.source, $0.target) < min($1.source, $1.target) }.map { edge in
            var routed = edge
            let low = min(edge.source, edge.target)
            let high = max(edge.source, edge.target)
            let lane = occupiedThrough.firstIndex { $0 < low } ?? (occupiedThrough.count - 1)
            occupiedThrough[lane] = max(occupiedThrough[lane], high)
            routed.lane = lane
            return routed
        }
    }
}
