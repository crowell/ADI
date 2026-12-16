import Foundation

/// Kuna reads debug names from the input file, independently of r2's type
/// database. Track the original spelling by slot so chained renames and
/// reusing a vacated name on another field do not cascade.
struct KunaMemberNames {
    private var originals = [String: [Int: String]]()
    private var names = [MemberKey: String]()

    mutating func record(_ edit: ImportedMemberEdit, owners: Set<String>) {
        let original = originals[edit.owner]?[edit.index] ?? edit.original
        originals[edit.owner, default: [:]][edit.index] = original
        for owner in owners {
            names[MemberKey(owner: owner, name: original)] = edit.name == original ? nil : edit.name
        }
    }

    func apply(to code: inout DecompiledFunction, supplied: [LocalDeclaration] = []) throws {
        guard !names.isEmpty, !code.memberReferences.isEmpty else { return }
        // A successfully supplied layout already carries the edited names.
        let declared = Set(supplied.map(\.name))
        var replacements = [MemberKey: String]()
        for key in code.memberReferences.keys where !declared.contains(key.owner) {
            replacements[key] = names[key]
        }
        try code.displayNames([:], members: replacements)
    }
}

/// Kuna can emit a field without its enclosing type. Resolve that case only
/// through an annotated variable or a previously resolved member of this line.
private struct KunaMemberTypes {
    private let declarations: [String: LocalDeclaration]
    private var layouts = [String: [String: String]]()

    init(_ declarations: [LocalDeclaration]) {
        self.declarations = Dictionary(declarations.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func owner(of type: String) -> String? {
        guard type != "Inferred" else { return nil }
        // An array access and its element use the same record definition.
        var current = type.replacingOccurrences(of: #"\b(?:volatile|restrict)\b|\[\s*\d*\s*\]"#,
                                                with: "", options: .regularExpression)
        var seen = Set<String>()
        while !current.contains("enum "), let parsed = try? TemporaryAssignment(current),
              seen.insert(parsed.base).inserted {
            let name = parsed.base
            guard let declaration = declarations[name] else {
                // Debug types can exist only in Kuna. Synthesized struct_N
                // names, however, are numbered independently in each run.
                guard name.range(of: #"^struct_[0-9]+$"#, options: .regularExpression) == nil else { return nil }
                return name
            }
            switch declaration.kind {
            case "struct", "union": return name
            case "typedef":
                current = String(declaration.source.dropFirst("typedef ".count).dropLast(name.count + 2))
            default: return nil
            }
        }
        return nil
    }

    mutating func layout(of name: String) -> [String: String]? {
        if let layout = layouts[name] { return layout }
        guard let declaration = declarations[name] else { return nil }
        let fields = TypeDraft.Form.from(declaration).rows
        let layout = Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.type) })
        layouts[name] = layout
        return layout
    }

    // Only the immediate receiver matters. For p->rows[i].count, rows
    // already has a type from p's layout. Never guess from "count" alone.
    private static let receiver = try! NSRegularExpression(
        pattern: #"(?:(?<![\w)])\(\s*\*\s*(\w+)\s*\)|\b(\w+))(?:\s*\[[^\[\]]*\])*\s*(?:->|\.)\s*\z"#)

    static func receiverRange(in prefix: String) -> NSRange? {
        guard let match = receiver.firstMatch(in: prefix, range: NSRange(prefix.startIndex..., in: prefix))
        else { return nil }
        return match.range(at: 1).location == NSNotFound ? match.range(at: 2) : match.range(at: 1)
    }
}

extension DecompiledFunction {
    mutating func indexKunaMembers(_ fields: [VariableReference], types: [String: String],
                                   declarations: [LocalDeclaration], owners: [VariableReference: String] = [:]) {
        hasMemberMetadata = true
        memberReferences.removeAll()
        guard !fields.isEmpty else { return }
        let lines = code.components(separatedBy: "\n")
        var catalog = KunaMemberTypes(declarations)
        var receivers = [Int: [NSRange: String]]()
        for (name, refs) in references {
            guard let type = types[name], let owner = catalog.owner(of: type) else { continue }
            for ref in refs where lines.indices.contains(ref.line) {
                guard let span = ref.range(in: lines[ref.line]) else { continue }
                receivers[ref.line, default: [:]][span] = owner
            }
        }

        // Fields arrive in render order. A nested access can extend a chain
        // only if its preceding field was itself verified against the layout.
        for field in fields {
            guard lines.indices.contains(field.line), !field.name.isEmpty,
                  let range = field.range(in: lines[field.line]) else {
                hasMemberMetadata = false
                continue
            }
            let line = lines[field.line] as NSString
            let before = line.substring(to: range.location)
            let owner: String?
            if let explicit = owners[field] {
                owner = catalog.owner(of: explicit)
            } else {
                owner = KunaMemberTypes.receiverRange(in: before).flatMap { receivers[field.line]?[$0] }
            }
            guard let owner else { hasMemberMetadata = false; continue }
            if let layout = catalog.layout(of: owner) {
                guard let type = layout[field.name] else { hasMemberMetadata = false; continue }
                receivers[field.line, default: [:]][range] = catalog.owner(of: type)
            }
            let after = line.substring(from: NSMaxRange(range))
            let access = MemberKey.access(before: before, after: after, operation: nil)
            let key = MemberKey(owner: owner, name: field.name)
            memberReferences[key, default: []].append(
                VariableReference(name: field.name, line: field.line, column: field.column,
                                  address: field.address ?? lineAddresses[field.line], access: access))
        }
    }
}
