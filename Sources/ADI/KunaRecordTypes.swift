import Foundation

struct KunaRecordOverride {
    var declaration: LocalDeclaration
    let owners: Set<String>
    var edits: [ImportedMemberType]

    mutating func rename(_ old: String, to new: String, index: Int) throws {
        declaration = try declaration.renamingMember(old, to: new)
        if let i = edits.firstIndex(where: { $0.index == index }) { edits[i].name = new }
    }
}

/// Kuna treats a completed DWARF record as immutable. For each affected
/// function, give its declarations a private copy with the edited fields.
/// Only type tokens are mapped back to the public spelling for display.
struct KunaRecordPlan {
    var privateNames = [String: String]()
    var publicNames = [String: String]()
    var layouts = [LocalDeclaration]()
    var definitions = [LocalDeclaration]()
    var bindings = [String]()
    var returnPrototype: FunctionDeclaration?

    init(records: [String: KunaRecordOverride], code: DecompiledFunction, dependencies: Set<String>,
         hasPrototype: Bool) throws {
        guard !records.isEmpty else { return }
        let signature = try? FunctionDeclaration(String(code.code.prefix { $0 != "{" }))
        var used = dependencies
        used.formUnion(code.kunaTargets.compactMap { try? TemporaryAssignment($0.type).base })
        if let signature, !hasPrototype { used.formUnion(signature.dependencies) }
        for record in records.values {
            for owner in record.owners.intersection(used).sorted() {
                try CType.name(owner)
                var form = TypeDraft.Form.from(record.declaration)
                form.name = owner
                layouts.append(try form.declaration(isEnum: false))
                let symbol = "ADI_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
                form.name = symbol
                definitions.append(try form.declaration(isEnum: false))
                privateNames[owner] = symbol
                publicNames[symbol] = owner
            }
        }
        guard !privateNames.isEmpty else { return }
        // Returned-by-value temporaries can only change with their return type.
        if !hasPrototype, let signature, let result = try? TemporaryAssignment(signature.returnType),
           privateNames[result.base] != nil {
            returnPrototype = signature
        }
        for target in code.kunaTargets {
            guard let type = try? TemporaryAssignment(target.type), privateNames[type.base] != nil else { continue }
            if case .parameter = target.storage, hasPrototype || returnPrototype != nil { continue }
            try CType.name(target.name)
            bindings.append("type \(target.name) \(Self.translate(type.type, names: privateNames))")
        }
    }

    /// Local directives have the form "type <variable> <C type>". If the
    /// user retyped a variable, their assignment wins over the debug binding.
    func applying(_ directives: [String]) -> [String] {
        guard !privateNames.isEmpty else { return directives }
        var result = bindings
        for directive in directives {
            let parts = directive.split(separator: " ", maxSplits: 2)
            guard parts.count == 3, parts[0] == "type" else { result.append(directive); continue }
            let prefix = "type \(parts[1]) "
            result.removeAll { $0.hasPrefix(prefix) }
            result.append(prefix + Self.translate(String(parts[2]), names: privateNames))
        }
        return result
    }

    static func translate(_ type: String, names: [String: String]) -> String {
        var result = type
        for (name, replacement) in names where result.contains(name) {
            let word = NSRegularExpression.escapedPattern(for: name)
            result = result.replacingOccurrences(of: "\\b\(word)\\b", with: replacement, options: .regularExpression)
        }
        return result
    }
}
