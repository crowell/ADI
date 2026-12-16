import CryptoKit
import Foundation

/// A symbol is scoped to one function. When a plugin supplies only local
/// tokens, require the same untyped output before replaying a name.
enum TemporaryBinding: Codable, Hashable, Sendable {
    case symbol(TemporaryIdentity)
    case snapshot(name: String, digest: String)
}

struct TemporaryTypeEdit: Codable, Equatable, Sendable {
    let function: UInt64
    let name: String
    let binding: TemporaryBinding
    let type: String

    /// Parse before sending any data from a file or saved database to r2.
    func validated() throws -> TemporaryAssignment {
        try CType.name(name)
        return try TemporaryAssignment(type)
    }
}

extension TemporaryAssignment {
    init(_ type: String) throws {
        var dependencies = Set<String>()
        let spelling = try CType.type(type, dependencies: &dependencies)
        guard spelling.utf8.count < 256, dependencies.count == 1, let base = dependencies.first else {
            throw TypeIssue("Choose a named struct or union.")
        }
        let depth = spelling.filter { $0 == "*" }.count
        guard depth <= 2 else { throw TypeIssue("Choose a value, pointer or double pointer.") }
        self.init(base: base, depth: depth, constant: spelling.hasPrefix("const "))
    }
}

struct TemporaryAssignment: Equatable, Sendable {
    let base: String
    let depth: Int
    let constant: Bool
    var prefix: String { (constant ? "const " : "") + base + " " + String(repeating: "*", count: depth) }
    var type: String { prefix.trimmingCharacters(in: .whitespaces) }

    func option(for name: String) throws -> String {
        try CType.name(name)
        try CType.name(base)
        return "\(name):\(base):\(depth):\(constant ? 1 : 0)"
    }
}

extension DecompiledFunction {
    var snapshotDigest: String {
        Data(SHA256.hash(data: Data(code.utf8))).base64EncodedString()
    }

    /// The source ranges come from pdgj local_variable annotations. A fallback
    /// only replaces the type of a verified declaration, leaving expressions,
    /// similar names, strings, comments and the instruction line map intact.
    mutating func displayTypes(_ types: [String: TemporaryAssignment]) {
        guard !types.isEmpty else { return }
        let bytes = Array(code.utf8)
        var result = bytes
        let ordered = types.keys.sorted { (declarations[$0]?.lowerBound ?? 0) > (declarations[$1]?.lowerBound ?? 0) }
        for name in ordered {
            guard let type = types[name], let range = declarations[name],
                  range.lowerBound >= 0, range.upperBound <= bytes.count else { continue }
            let difference = type.prefix.utf16.count - range.count
            if let i = references[name]?.firstIndex(where: { $0.access == .declaration }) {
                references[name]?[i].column += difference
            }
            result.replaceSubrange(range, with: type.prefix.utf8)
            displayOnlyTypes.insert(name)
        }
        code = String(decoding: result, as: UTF8.self)
        declarations.removeAll()
    }

    /// Find the type preceding a Ghidra local declaration, never a use. Offsets
    /// are in the untrimmed UTF-8 buffer, including the leading blank lines.
    static func declarationRange(name: String, start: Int, end: Int, bytes: [UInt8],
                                 datatypeStarts: Set<Int>, prefix: Int) -> Range<Int>? {
        guard start >= prefix, end > start, end <= bytes.count,
              bytes[start..<end].elementsEqual(name.utf8) else { return nil }
        let lineStart = bytes[..<start].lastIndex(of: 10).map { $0 + 1 } ?? 0
        guard let typeStart = bytes[lineStart..<start].firstIndex(where: { $0 != 32 && $0 != 9 }),
              datatypeStarts.contains(typeStart) else { return nil }
        let next = bytes[end...].drop(while: { $0 == 32 || $0 == 9 }).first
        guard next == 59 || next == 91 else { return nil }  // semicolon or array extent
        let text = String(decoding: bytes[typeStart..<start], as: UTF8.self)
        guard text.range(of: #"^[a-zA-Z_][a-zA-Z_0-9 \t*]*$"#, options: .regularExpression) != nil else { return nil }
        return (typeStart - prefix)..<(start - prefix)
    }
}
