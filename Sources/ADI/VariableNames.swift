import Foundation

/// A name belongs to a storage location in one function, never to the spelling
/// Ghidra happened to generate. A temporary may share a register with an argument.
struct VariableNameEdit: Codable, Equatable, Sendable {
    enum Storage: Codable, Hashable, Sendable {
        case parameter(Int), stack(Int), temporary(TemporaryBinding)
    }

    let storage: Storage
    let name: String

    func validate() throws {
        try CType.renameIdentifier(name)
        switch storage {
        case .parameter(let index) where index < 0, .stack(let index) where index >= 0:
            throw TypeIssue("Invalid variable location.")
        default: break
        }
    }
}

extension CType {
    static func renameIdentifier(_ name: String) throws {
        try CType.name(name)
        let keywords: Set<String> = [
            "auto", "break", "case", "continue", "default", "do", "else", "extern", "for", "goto",
            "if", "inline", "register", "restrict", "return", "sizeof", "switch", "while", "true",
            "false", "NULL", "nullptr", "alignas", "alignof", "constexpr", "static_assert",
            "thread_local", "typeof", "typeof_unqual", "_Alignas", "_Alignof", "_Atomic", "_BitInt",
            "_Complex", "_Generic", "_Imaginary", "_Noreturn", "_Static_assert", "_Thread_local"
        ]
        guard !keywords.contains(name) else { throw TypeIssue("Choose a name that isn’t a C keyword.") }
    }
}

extension TypeTarget {
    var nameStorage: VariableNameEdit.Storage? {
        switch storage {
        case .parameter(let index): .parameter(index)
        case .stack(let offset): .stack(offset)
        case .temporary: binding.map(VariableNameEdit.Storage.temporary)
        case .frame, .result: nil
        }
    }
}

extension Array where Element == VariableNameEdit {
    /// Never guess between two symbols sharing a slot or shadow a newly
    /// inferred variable after a type edit.
    func resolved(in targets: [TypeTarget]) -> [String: String] {
        guard !isEmpty else { return [:] }
        let grouped = Dictionary(grouping: targets, by: \.nameStorage)
        let reserved = Set(targets.map(\.name))
        var names = [String: String]()
        for edit in self {
            guard let matches = grouped[edit.storage], matches.count == 1,
                  let target = matches.first, !reserved.contains(edit.name) else { continue }
            names[target.name] = edit.name
        }
        return names
    }

    var parameters: [Int: String] {
        var result = [Int: String]()
        for edit in self {
            if case .parameter(let index) = edit.storage { result[index] = edit.name }
        }
        return result
    }

    func displaying(_ signature: String) -> String {
        let slots = parameters
        guard !slots.isEmpty, let declaration = try? FunctionDeclaration(signature),
              let renamed = try? declaration.renamingParameters(slots) else { return signature }
        return renamed
    }
}

extension FunctionDeclaration {
    func renamingParameters(_ names: [Int: String]) throws -> String {
        var args = arguments
        for (index, replacement) in names where parameters.indices.contains(index) {
            let type = parameters[index].type
            args[index] = type + (type.hasSuffix("*") ? "" : " ") + replacement
        }
        let result = "\(returnType) \(name) (\(args.joined(separator: ", ")));"
        _ = try FunctionDeclaration(result)
        return result
    }
}
