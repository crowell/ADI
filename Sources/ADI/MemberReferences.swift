import Foundation

/// Ghidra records the immediate enclosing type for each field, including in
/// nested expressions. Members of a union can share an offset but not a name.
struct MemberKey: Hashable, Sendable {
    let owner: String
    let name: String
    var qualifiedName: String { "\(owner).\(name)" }

    // The native plugin reports explicit LOAD/STORE operations. Also handle
    // value fields, address-taking, and the unmodified plugin's C expressions.
    static func access(before: String, after: String, operation: String?) -> VariableReference.Access {
        let suffix = after.trimmingCharacters(in: .whitespaces)
        if suffix.hasPrefix("->") { return .read }
        let base = #"(?:\w+|\(\s*\*?\s*\w+\s*\))(?:\s*(?:(?:\.|->)\s*\w+|\[[^\]]*\]))*\s*(?:->|\.)\s*$"#
        let tail = #"^(?:\s*\[[^\]]*\]|\s*\.\s*\w+)*\s*"#
        if suffix.range(of: tail + #"(?:\+\+|--|[+\-*/%&|^]=|<<=|>>=)"#, options: .regularExpression) != nil ||
            before.range(of: #"(?:\+\+|--)\s*"# + base, options: .regularExpression) != nil {
            return .modify
        }
        if operation == "write" { return .write }
        if operation == "read" { return .read }
        if suffix.range(of: tail + #"=(?!=)"#, options: .regularExpression) != nil { return .write }
        if before.range(of: #"(?:^|[=(,?:!;]|\breturn)\s*&\s*"# + base, options: .regularExpression) != nil {
            return .address
        }
        return .read
    }
}

struct PseudocodeHit: Sendable {
    let function: FunctionInfo
    let reference: VariableReference
    let context: String
    var member: MemberKey?

    static func rows(in function: FunctionInfo, lines: [String], references: [VariableReference],
                     member: MemberKey? = nil) -> [Self] {
        references.compactMap { ref in
            guard lines.indices.contains(ref.line), ref.range(in: lines[ref.line]) != nil else { return nil }
            return Self(function: function, reference: ref, context: lines[ref.line], member: member)
        }
    }
}

/// Keep just the referenced source lines, never the entire program's pseudocode.
struct FunctionMembers: Sendable {
    let fields: [MemberKey: [PseudocodeHit]]
    let complete: Bool

    init(_ code: DecompiledFunction, in function: FunctionInfo) {
        complete = code.hasMemberMetadata
        let lines = code.memberReferences.isEmpty ? [] : code.code.components(separatedBy: "\n")
        fields = code.memberReferences.reduce(into: [:]) { result, entry in
            result[entry.key] = PseudocodeHit.rows(in: function, lines: lines,
                                                   references: entry.value, member: entry.key)
        }
    }
}

struct MemberResults {
    var hits = [PseudocodeHit]()
    var scanned = 0
    var total = 0
    var incomplete = 0

    var searching: Bool { scanned < total }
}

/// One index per analysis revision. A dismissed sheet stops at the current
/// function. The next query can resume, including for a different member.
@MainActor
final class MemberIndex {
    private var hits = [MemberKey: [PseudocodeHit]]()
    private var scanned = Set<UInt64>()
    private var incomplete = 0

    func record(_ summary: FunctionMembers, at address: UInt64) {
        guard scanned.insert(address).inserted else { return }
        if !summary.complete { incomplete += 1 }
        for (member, rows) in summary.fields {
            hits[member, default: []].append(contentsOf: rows)
        }
    }

    func search(_ key: MemberKey, in functions: [FunctionInfo], owners: Set<String> = [],
                load: (FunctionInfo) async throws -> FunctionMembers,
                update: (MemberResults) -> Void) async throws {
        let keys = owners.union([key.owner]).sorted().map { MemberKey(owner: $0, name: key.name) }
        func publish() {
            update(MemberResults(hits: keys.flatMap { hits[$0] ?? [] }, scanned: scanned.count,
                                 total: functions.count, incomplete: incomplete))
        }
        try Task.checkCancellation()
        publish()
        guard scanned.count < functions.count else { return }
        var nextUpdate = ContinuousClock.now
        for function in functions where !scanned.contains(function.address) {
            try Task.checkCancellation()
            do {
                let summary = try await load(function)
                try Task.checkCancellation()
                record(summary, at: function.address)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if scanned.insert(function.address).inserted { incomplete += 1 }
            }
            if ContinuousClock.now >= nextUpdate {
                publish()
                nextUpdate = .now + .milliseconds(100)
            }
        }
        publish()
    }
}

enum AccessFilter: String, CaseIterable {
    case all = "All", reads = "Reads", writes = "Writes"

    func includes(_ access: VariableReference.Access) -> Bool {
        switch self {
        case .all: true
        case .reads: access == .read || access == .modify
        case .writes: access == .write || access == .modify || access == .field
        }
    }
}
