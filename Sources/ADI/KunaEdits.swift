import Foundation

/// Kuna's variable table indices change when a type affects analysis. Keep
/// the location from the pass where the declaration exists.
enum KunaIdentity: Codable, Hashable, Sendable {
    case parameter(Int)
    case stack(Int)
    case temporary(String, Data)

    static func local(_ name: String, addresses: [UInt64], fallback: @autoclosure () -> Data) -> Self {
        guard !addresses.isEmpty else { return .temporary(name, fallback()) }
        let sites = Set(addresses).sorted().map(\.hex).joined(separator: ",")
        return .temporary(name, analysisDigest(Data(("uses:" + sites).utf8)))
    }
}

struct KunaEdit: Codable, Equatable, Sendable {
    let identity: KunaIdentity
    let original: String
    var name: String?
    var type: String?

    static func normalizedType(_ text: String) throws -> String {
        var dependencies = Set<String>()
        let type = try CType.type(text, dependencies: &dependencies)
        guard type != "void", type.utf8.count <= 256 else { throw TypeIssue("Choose a C value or pointer type.") }
        return type
    }

    var dependencies: Set<String> {
        var dependencies = Set<String>()
        if let type { _ = try? CType.type(type, dependencies: &dependencies) }
        return dependencies
    }

    func validate() throws {
        try CType.name(original)
        if let name { try CType.renameIdentifier(name) }
        if let type, try Self.normalizedType(type) != type { throw TypeIssue("Invalid Kuna type.") }
        switch identity {
        case .parameter(let index) where index < 0: throw TypeIssue("Invalid Kuna argument index.")
        case .temporary(let symbol, let digest) where symbol != original || digest.count != 32:
            throw TypeIssue("Invalid Kuna temporary.")
        default: break
        }
    }
}

struct KunaUpdate: Sendable {
    let name: String
    let edits: [KunaEdit]
    let code: DecompiledFunction
}

extension FunctionDeclaration {
    /// The entry address selects the function. Kuna still needs a legal C
    /// identifier inside the declaration, including for dotted r2 symbols.
    func kunaAssertion(at address: UInt64, typeNames: [String: String] = [:]) -> String {
        let result = KunaRecordPlan.translate(returnType, names: typeNames)
        var args = parameters.map { KunaRecordPlan.translate($0.type, names: typeNames) + " " + $0.name }
        if arguments.last == "..." { args.append("...") }
        let list = args.isEmpty ? "void" : args.joined(separator: ", ")
        return "prototype \(address.r2Address) \(result) adi_fn(\(list))"
    }

    /// Show the saved prototype with any later parameter overrides, leaving
    /// variadic tails and qualifiers intact when opening the editor again.
    func kunaSource(named name: String, edits: [KunaEdit]) throws -> String {
        var args = arguments
        for edit in edits {
            guard case .parameter(let index) = edit.identity, parameters.indices.contains(index) else { continue }
            let parameter = parameters[index]
            args[index] = "\(edit.type ?? parameter.type) \(edit.name ?? parameter.name)"
        }
        let updated = try FunctionDeclaration("\(returnType) \(name)(\(args.joined(separator: ", ")))")
        return try updated.prototype(for: name) + ";"
    }
}

extension DecompiledFunction {
    /// Limit prototype assertions to the definition and its direct calls.
    /// In particular an unrelated library signature must not affect a render.
    func kunaFunctions(including address: UInt64) -> Set<UInt64> {
        Set(functionReferences.values.joined().compactMap(\.address)).union([address])
    }

    func kunaTarget(_ id: KunaIdentity) -> TypeTarget? {
        kunaTargets.first { $0.kuna == id }
    }

    func renderingKunaEdits(_ edits: [KunaEdit],
                            retype: ([String], Set<String>, [TypeTarget]) throws -> DecompiledFunction) throws -> DecompiledFunction {
        guard !edits.isEmpty else { return self }
        for edit in edits { try edit.validate() }
        var result = self
        var pending = edits.filter { $0.type != nil }
        var directives = [String]()
        var dependencies = Set<String>()
        // Typing argv as char ** can merge two temporaries into a new v1.
        // Resolve that local only after replaying the types that produced it.
        // Each successful pass consumes at least one pending assignment.
        while let first = pending.first {
            let count = pending.count
            try pending.removeAll { edit in
                guard let type = edit.type, let target = result.kunaTarget(edit.identity) else { return false }
                try CType.name(target.name)
                directives.append("type \(target.name) \(type)")
                dependencies.formUnion(edit.dependencies)
                return true
            }
            guard pending.count < count else {
                throw TypeIssue("Kuna could no longer identify \(first.original) in this function.")
            }
            result = try retype(directives, dependencies, result.kunaTargets)
        }
        var aliases = [String: String]()
        for edit in edits {
            guard let i = result.kunaTargets.firstIndex(where: { $0.kuna == edit.identity }) else {
                throw TypeIssue("The change would remove or split \(edit.original). Choose another type.")
            }
            let source = result.kunaTargets[i].name
            if let type = edit.type {
                result.kunaTargets[i].type = type
                result.kunaTargets[i].hasOverride = true
            }
            if let name = edit.name, name != source {
                guard !result.variables.contains(name),
                      !result.functionReferences.values.joined().contains(where: { $0.name == name }) else {
                    throw TypeIssue("The name “\(name)” is already used in this function.")
                }
                aliases[source] = name
                result.kunaTargets[i].originalName = source
                result.kunaTargets[i].name = name
            }
        }
        // Apply aliases after type inference, including arguments in the
        // prototype. The shared renderer shifts field and call xref columns.
        try result.displayNames(aliases)
        return result
    }
}
