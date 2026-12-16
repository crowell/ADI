import Foundation

/// Imported layouts can include packing, arrays or debug information that
/// cannot round-trip through the C declaration editor. Replay only the field
/// name change and check the original slot before applying it.
struct ImportedMemberEdit: Codable, Equatable, Sendable {
    let owner: String
    let kind: String
    let index: Int
    let descriptor: String
    let original: String
    var name: String
}

/// Identify an imported slot independently of its current spelling. On
/// reopen, names are restored first and the original descriptor is verified
/// before any type is written.
struct ImportedMemberType: Codable, Equatable, Sendable {
    let owner: String
    let kind: String
    let index: Int
    var name: String
    let descriptor: String
    let type: String
}

extension TypeEdits {
    mutating func record(_ edit: ImportedMemberEdit) {
        if let i = importedMemberTypes?.firstIndex(where: { $0.owner == edit.owner && $0.index == edit.index }) {
            importedMemberTypes?[i].name = edit.name
        }
        var entries = importedMemberEdits ?? []
        // Preserve order when names have been reused between different slots.
        if var last = entries.last, last.owner == edit.owner, last.index == edit.index,
           last.name == edit.original, last.descriptor == edit.descriptor {
            entries.removeLast()
            last.name = edit.name
            if last.original != last.name { entries.append(last) }
        } else {
            entries.append(edit)
        }
        importedMemberEdits = entries.isEmpty ? nil : entries
    }
}

/// Ghidra may use the typedef in a field annotation, while tsj exposes the
/// same record under a compiler-generated tag. Never conflate pointer aliases.
struct MemberOwners {
    let aliases: [String: String]

    func canonical(_ name: String) -> String {
        var current = name
        var seen = Set<String>()
        while let next = aliases[current], seen.insert(current).inserted {
            let words = next.split(whereSeparator: \.isWhitespace)
            guard let target = words.last,
                  words.count == 1 || (words.count == 2 && ["struct", "union"].contains(words[0])),
                  !target.contains("*") else { break }
            current = String(target)
        }
        return current
    }

    func related(to name: String) -> Set<String> {
        let tag = canonical(name)
        return Set(aliases.keys.filter { canonical($0) == tag }).union([name, tag])
    }
}

extension LocalDeclaration {
    func renamingMember(_ old: String, to new: String) throws -> LocalDeclaration {
        guard kind == "struct" || kind == "union", let index = members.firstIndex(of: old) else {
            throw TypeIssue("This member is no longer present in \(name).")
        }
        try CType.renameIdentifier(new)
        var form = TypeDraft.Form.from(self)
        form.rows[index].name = new
        return try form.declaration(isEnum: false)
    }
}
