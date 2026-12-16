import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// A register selection has meaning only at one instruction. Persist the
/// resolved decompiler variable via TypeTarget, never the register or XML IDs.
struct RegisterSelection: Hashable, Sendable {
    let name: String
    let address: UInt64

    static func supports(_ name: String) -> Bool {
        let word = name.lowercased()
        guard word.first == "x" || word.first == "w", let n = Int(word.dropFirst()) else { return false }
        return (0...28).contains(n) && word.dropFirst() == String(n)
    }

    func resolve(xml: String, targets: [TypeTarget], rows: [[String: Any]]) -> TypeTarget? {
        let word = name.lowercased()
        guard Self.supports(word), let number = UInt64(word.dropFirst()),
              let index = rows.firstIndex(where: { Self.pc($0) == address }),
              let site = Site(rows[index]), site.words.filter({ $0 == word }).count == 1,
              let code = RegisterCode(xml) else { return nil }
        if let owner = rows[index]["fcn_addr"] as? NSNumber, owner.uint64Value != code.entry { return nil }
        let aliases: Set<String> = ["x\(number)", "w\(number)"]
        // AArch64 SLEIGH stores Wn in the low half of Xn.
        let offset = 0x4000 + number * 8
        let operations = code.operations(at: address)
        var refs = Set<String>()
        if let memory = site.memory {
            if memory.base == word {
                guard let base = code.base(of: site, operations: operations) else { return nil }
                refs.insert(base)
            } else if site.words[1] == word {
                // Never select the address expression when clicking the data
                // register, even for LDR W0, [X0, #8].
                if let op = code.access(of: site, operations: operations),
                   let data = site.type == "load" ? op.output : op.inputs.last {
                    refs.insert(data)
                }
            }
        } else if !site.raw.contains("["), site.words.filter({ aliases.contains($0) }).count == 1 {
            for op in operations {
                for ref in op.refs where code.registers[ref] == offset { refs.insert(ref) }
            }
        }

        if refs.isDisjoint(with: code.owners.keys) {
            // Optimized-out spills and register copies have no p-code of
            // their own. Stay in one uninterrupted basic block and stop on
            // the first mention of either width of this register.
            if word.first == "x", site.defines(word), let end = code.endOfRange(at: address) {
                var pc = address
                for row in rows.dropFirst(index + 1) {
                    guard let next = Site(row), next.pc == pc &+ 4, next.pc <= end, next.straightLine else { break }
                    pc = next.pc
                    if aliases.isDisjoint(with: next.words) { continue }
                    guard next.memory?.base == word, next.words[1] != word,
                          let ref = code.base(of: next, operations: code.operations(at: pc)) else { break }
                    refs = [ref]
                    break
                }
            } else if site.spills(word), let end = code.endOfRange(at: code.entry), address <= end {
                var pc = code.entry
                for row in rows.prefix(index) {
                    guard let prior = Site(row), prior.pc == pc, prior.straightLine,
                          aliases.isDisjoint(with: prior.words) else { return nil }
                    pc &+= 4
                }
                guard pc == address else { return nil }
                refs = code.inputs.filter { code.registers[$0] == offset }
            }
        }

        let ids = Set(refs.flatMap { code.owners[$0] ?? [] })
        guard ids.count == 1, let id = ids.first, let symbol = code.names[id],
              code.names.values.filter({ $0 == symbol }).count == 1 else { return nil }
        let matches = targets.filter { $0.sourceName == symbol && $0.storage != .result }
        return matches.count == 1 ? matches.first : nil
    }

    private static func pc(_ row: [String: Any]) -> UInt64? {
        ((row["addr"] ?? row["offset"]) as? NSNumber)?.uint64Value
    }

    fileprivate struct Site {
        let pc: UInt64
        let raw: String
        let type: String
        let words: [String]
        let memory: MemoryOperand?
        let straightLine: Bool

        init?(_ row: [String: Any]) {
            guard let address = RegisterSelection.pc(row), let opcode = row["opcode"] as? String,
                  let kind = row["type"] as? String else { return nil }
            pc = address
            raw = opcode.lowercased()
            type = kind
            words = raw.split { !$0.isLetter && !$0.isNumber }.map(String.init)
            guard !words.isEmpty else { return nil }
            memory = MemoryOperand(raw, type: kind)
            let xrefs = row["xrefs"] as? [[String: Any]] ?? []
            straightLine = ["load", "store", "mov", "add", "sub", "and", "or", "xor", "cmp", "nop"].contains(kind)
                && !xrefs.contains { $0["type"] as? String == "CODE" }
        }

        func defines(_ word: String) -> Bool {
            words.count > 1 && words[1] == word && (type == "load" && memory?.width == 8 || words[0] == "mov")
        }

        func spills(_ word: String) -> Bool {
            type == "store" && words.count > 1 && words[1] == word &&
                (memory?.base == "sp" || memory?.base == "x29" || memory?.base == "fp")
        }
    }
}

/// Join the local symbol list, high-variable membership and p-code from
/// the same pdgx result. Ghidra can eliminate the physical base register
/// entirely while retaining a precise LOAD/STORE at the selected address.
private struct RegisterCode {
    let entry: UInt64
    let blocks: [XMLElement]
    var registers = [String: UInt64]()
    var inputs = Set<String>()
    var owners = [String: Set<String>]()
    var names = [String: String]()
    private var constants = [String: UInt64]()

    init?(_ xml: String) {
        guard xml.utf8.count <= 16 * 1024 * 1024,
              let doc = try? XMLDocument(xmlString: xml, options: .nodeLoadExternalEntitiesNever),
              let function = doc.rootElement()?.child("function")?.child("function"),
              let start = function.child("addr")?.number("offset"),
              let symbols = function.child("localdb")?.child("scope")?.child("symbollist"),
              let highlist = function.child("highlist"), let ast = function.child("ast"),
              let nodes = ast.child("varnodes") else { return nil }
        entry = start
        blocks = ast.elements(forName: "block")
        for mapping in symbols.elements(forName: "mapsym") {
            guard let symbol = mapping.child("symbol"), let id = symbol.attr("id"),
                  let name = symbol.attr("name"), names[id] == nil else { continue }
            names[id] = name
        }
        for high in highlist.elements(forName: "high") {
            guard let id = high.attr("symref"), names[id] != nil else { continue }
            for ref in high.elements(forName: "addr").compactMap({ $0.attr("ref") }) {
                owners[ref, default: []].insert(id)
            }
        }
        for node in nodes.elements(forName: "addr") {
            guard let ref = node.attr("ref"), let offset = node.number("offset") else { continue }
            switch node.attr("space") {
            case "register":
                registers[ref] = offset
                if node.attr("input") == "true" { inputs.insert(ref) }
            case "const": constants[ref] = offset
            default: break
            }
        }
    }

    func endOfRange(at pc: UInt64) -> UInt64? {
        for block in blocks {
            for range in block.child("rangelist")?.elements(forName: "range") ?? [] {
                guard range.attr("space") == "ram", let first = range.number("first"),
                      let last = range.number("last") else { continue }
                if first <= pc && pc <= last { return last }
            }
        }
        return nil
    }

    struct Operation {
        let code: UInt64
        let output: String?
        let inputs: [String]
        var refs: [String] { output.map { [$0] + inputs } ?? inputs }
    }

    func operations(at pc: UInt64) -> [Operation] {
        blocks.flatMap { $0.elements(forName: "op") }.compactMap { op in
            guard let seq = op.child("seqnum"), seq.attr("space") == "ram", seq.number("offset") == pc,
                  let code = op.number("code") else { return nil }
            let refs = op.elements(forName: "addr").compactMap { $0.attr("ref") }
            // STORE has <void/> in the output slot and <spaceid/> before its address.
            let output = op.child("void") == nil ? refs.first : nil
            return Operation(code: code, output: output, inputs: Array(refs.dropFirst(output == nil ? 0 : 1)))
        }
    }

    func access(of site: RegisterSelection.Site, operations: [Operation]) -> Operation? {
        guard site.type == "load" || site.type == "store" else { return nil }
        let matches = operations.filter { $0.code == (site.type == "load" ? 2 : 3) }
        guard matches.count == 1, let op = matches.first else { return nil }
        switch (op.code, op.output, op.inputs.count) {
        case (2, .some, 1), (3, nil, 2): return op
        default: return nil
        }
    }

    /// Follow only same-instruction casts, copies and constant pointer
    /// arithmetic. The byte displacement must agree with the raw operand.
    func base(of site: RegisterSelection.Site, operations: [Operation]) -> String? {
        guard let offset = site.memory?.offset,
              var ref = access(of: site, operations: operations)?.inputs.first else { return nil }
        var delta: UInt64 = 0
        var seen = Set<String>()
        while seen.insert(ref).inserted {
            if owners[ref] != nil { return delta == UInt64(bitPattern: offset) ? ref : nil }
            let definitions = operations.filter { $0.output == ref }
            guard definitions.count == 1, let op = definitions.first, let first = op.inputs.first else { return nil }
            switch op.code {
            case 1, 64: break // COPY, CAST
            case 19, 20, 65, 66: // INT_ADD, INT_SUB, PTRADD, PTRSUB
                guard op.inputs.count >= 2, let n = constants[op.inputs[1]] else { return nil }
                if op.code == 65 {
                    guard op.inputs.count == 3, let scale = constants[op.inputs[2]] else { return nil }
                    delta &+= n &* scale
                } else {
                    delta &+= op.code == 20 ? 0 &- n : n
                }
            default: return nil
            }
            ref = first
        }
        return nil
    }
}

private extension XMLElement {
    func child(_ name: String) -> XMLElement? { elements(forName: name).first }
    func attr(_ key: String) -> String? { attribute(forName: key)?.stringValue }
    func number(_ key: String) -> UInt64? {
        guard let raw = attr(key) else { return nil }
        return raw.hasPrefix("0x") ? UInt64(raw.dropFirst(2), radix: 16) : UInt64(raw)
    }
}
