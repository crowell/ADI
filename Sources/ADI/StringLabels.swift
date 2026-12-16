import Foundation

/// Assign names once per data address, independent of the order functions are viewed.
struct StringLabels: Sendable {
    private var generated = [UInt64: String]()
    private(set) var overrides = [UInt64: String]()
    private var used: Set<String>
    private var nextSuffix = [String: Int]()

    init(_ strings: [SymbolRow], reserved: Set<String> = []) {
        used = reserved
        generated.reserveCapacity(strings.count)
        for row in strings.sorted(by: { $0.address < $1.address }) where !row.name.isEmpty {
            assign(row.name, at: row.address)
        }
    }

    subscript(_ address: UInt64) -> String? { overrides[address] ?? generated[address] }

    func owns(_ name: String) -> Bool {
        used.contains(name) && (generated.values.contains(name) || overrides.values.contains(name))
    }

    mutating func reserve(_ name: String) {
        used.insert(name)
    }

    enum Issue: LocalizedError {
        case unknown, invalid, taken(String)
        var errorDescription: String? {
            switch self {
            case .unknown: "No string found at this address."
            case .invalid: "Use up to 255 ASCII letters, digits, underscores, dots or dollar signs. Start with a letter or underscore."
            case .taken(let name): "“\(name)” is already in use. Choose a different name."
            }
        }
    }

    /// Keep the original name reserved so clearing an override is reversible
    /// and never changes the numbering of other strings with the same stem.
    mutating func rename(at address: UInt64, to name: String) throws {
        guard let original = generated[address] else { throw Issue.unknown }
        if name == overrides[address] { return }
        let reset = name.isEmpty || name == original
        if !reset {
            guard name.utf8.count <= 255, name.range(of: #"^[A-Za-z_][A-Za-z0-9_.$]*\z"#, options: .regularExpression) != nil
            else { throw Issue.invalid }
            guard used.insert(name).inserted else { throw Issue.taken(name) }
        }
        if let previous = overrides[address] { used.remove(previous) }
        overrides[address] = reset ? nil : name
    }

    /// Also covers short and interior strings that radare2 omitted from its table.
    @discardableResult
    mutating func assign(_ literal: String, at address: UInt64) -> String {
        if let name = self[address] { return name }
        let base = Self.stem(literal) ?? "asc_" + address.hex
        var name = base
        while !used.insert(name).inserted {
            name = "\(base)_\(nextSuffix[base, default: 0])"
            nextSuffix[base, default: 0] += 1
        }
        generated[address] = name
        return name
    }

    private static func stem(_ literal: String) -> String? {
        var name = "a"
        var wordStart = true
        var escaped = false
        for char in literal {
            // izj represents control characters and backslashes as two-character escapes.
            if escaped {
                escaped = false
                if "abtnvfre\\".contains(char) { continue }
            }
            guard char.isASCII && (char.isLetter || char.isNumber) else {
                escaped = char == "\\"
                wordStart = true
                continue
            }
            name += wordStart ? char.uppercased() : char.lowercased()
            wordStart = false
            if name.utf8.count == 15 { break }
        }
        return name == "a" ? nil : name
    }
}
