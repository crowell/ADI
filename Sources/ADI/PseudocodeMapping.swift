import Foundation

/// Keep the receiver and field distinct. Kuna can retype the field itself,
/// while r2ghidra's struct picker still operates on the receiver.
struct PseudocodeSelection {
    var variable: String?
    var member: MemberKey?
    var reference: VariableReference?
    var function: VariableReference?
    var referenceName: String? { member?.qualifiedName ?? variable ?? function?.name }
}

enum PseudocodeMapping {
    private static let memberAccess = try! NSRegularExpression(
        pattern: #"\b([a-zA-Z_]\w*)(?:(?:->|\.)[a-zA-Z_]\w*)*"#)

    static func selection(at index: Int, in code: String, onLine row: Int, names: Set<String>,
                          variables: [String: [VariableReference]],
                          members: [MemberKey: [VariableReference]],
                          functions: [Int: [VariableReference]] = [:]) -> PseudocodeSelection {
        let field = memberHit(at: index, in: code, onLine: row, references: members)
        // Only a resolved member can carry a base variable for Y without
        // making a click on the field look like a rename of the base.
        let base = variable(at: index, in: code, names: names, onLine: row, references: variables,
                            includeMembers: field != nil)
        var selection = PseudocodeSelection(variable: base, member: field?.key, reference: field?.reference)
        if let base, field == nil {
            let start = (code as NSString).lineRange(for: NSRange(location: index, length: 0)).location
            selection.reference = variables[base]?.first {
                $0.line == row && $0.column <= index - start && index - start < $0.column + base.utf16.count
            }
        } else if field == nil {
            selection.function = functionHit(at: index, in: code, onLine: row, names: names, references: functions[row] ?? [])
        }
        return selection
    }

    private static let callName = try! NSRegularExpression(
        pattern: #"(?<![\w.$])[\p{L}_$][\w.$]*+(?=\s*\()"#)
    private static let commentOrLiteral = try! NSRegularExpression(
        pattern: #"//[^\n]*|/\*[\s\S]*?(?:\*/|\z)|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'"#)
    private static let nonCalls = CType.reserved.union([
        "if", "else", "switch", "case", "while", "do", "for", "return", "goto", "sizeof", "alignof", "_Alignof",
        "typeof", "__typeof__", "_Generic", "_Atomic", "_Static_assert", "static_assert"
    ])

    /// Prefer a verified token over a spelling. A call with no address still
    /// owns the selection so N cannot accidentally rename its caller.
    private static func functionHit(at index: Int, in code: String, onLine row: Int,
                                    names: Set<String>, references: [VariableReference]) -> VariableReference? {
        let text = code as NSString
        guard index >= 0, index < text.length else { return nil }
        let line = text.lineRange(for: NSRange(location: index, length: 0))
        let column = index - line.location
        let source = text.substring(with: line)
        let matches = references.filter { ref in
            guard ref.line == row, ref.column <= column, let range = ref.range(in: source) else { return false }
            return NSLocationInRange(column, range)
        }
        if matches.count == 1 { return matches[0] }

        // Some plugins omit call annotations. Accept simple calls and r2
        // symbols, but leave member calls and function pointers alone.
        guard let match = callName.matches(in: code, range: line).first(where: { NSLocationInRange(index, $0.range) })
        else { return nil }
        let name = text.substring(with: match.range)
        guard !nonCalls.contains(name), !names.contains(name),
              !name.contains(".") || ["sym.", "dbg.", "fcn.", "imp.", "reloc."].contains(where: name.hasPrefix)
        else { return nil }
        let before = text.substring(with: NSRange(location: line.location, length: match.range.location - line.location))
            .trimmingCharacters(in: .whitespaces)
        guard !before.hasSuffix("->"), !before.hasSuffix(".") else { return nil }
        // Scan through the clicked line so multiline comments are respected.
        let prefix = NSRange(location: 0, length: NSMaxRange(line))
        guard !commentOrLiteral.matches(in: code, range: prefix).contains(where: { NSLocationInRange(index, $0.range) })
        else { return nil }
        return VariableReference(name: name, line: row, column: match.range.location - line.location,
                                 address: nil, access: .read)
    }

    static func variable(at index: Int, in code: String, names: Set<String>,
                         onLine row: Int? = nil, references: [String: [VariableReference]] = [:],
                         includeMembers: Bool = true) -> String? {
        let text = code as NSString
        guard index >= 0, index < text.length, !names.isEmpty else { return nil }
        let line = text.lineRange(for: NSRange(location: index, length: 0))
        guard let match = memberAccess.matches(in: code, range: line).first(where: { NSLocationInRange(index, $0.range) })
        else { return nil }
        guard includeMembers || NSLocationInRange(index, match.range(at: 1)) else { return nil }
        let base = text.substring(with: match.range(at: 1))
        if let row, !references.isEmpty {
            let column = match.range(at: 1).location - line.location
            guard references[base]?.contains(where: { $0.line == row && $0.column == column }) == true else { return nil }
        }
        return names.contains(base) ? base : nil
    }

    static func member(at index: Int, in code: String, onLine row: Int,
                       references: [MemberKey: [VariableReference]]) -> MemberKey? {
        memberHit(at: index, in: code, onLine: row, references: references)?.key
    }

    private static func memberHit(at index: Int, in code: String, onLine row: Int,
                                  references: [MemberKey: [VariableReference]]) -> (key: MemberKey, reference: VariableReference)? {
        let text = code as NSString
        guard !references.isEmpty, index >= 0, index < text.length else { return nil }
        let line = text.lineRange(for: NSRange(location: index, length: 0))
        let column = index - line.location
        let source = text.substring(with: line)
        var result: (key: MemberKey, reference: VariableReference)?
        for (key, uses) in references {
            guard let hit = uses.first(where: { use in
                use.line == row && use.name == key.name && use.column <= column &&
                    column < use.column + use.name.utf16.count && use.range(in: source) != nil
            }) else { continue }
            guard result == nil else { return nil }
            result = (key, hit)
        }
        return result
    }

    // The decompiler may skip offsets or assign one instruction to several source lines.
    // Keep the execution arrow and the automatic selection on the same source line.
    static func row(for address: UInt64, in lines: [Int: UInt64], exact: Bool = false) -> Int? {
        lines.lazy.filter { exact ? $0.value == address : $0.value <= address }.max {
            $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value
        }?.key
    }
}

extension BinaryInfo {
    func functionTarget(_ token: VariableReference) -> FunctionInfo? {
        if let address = token.address {
            let target = function(at: address)
            return target?.address == address ? target : nil
        }
        // Some plugins omit the target. Only trust an unambiguous function
        // name, never the address of the instruction making the call.
        let matches = functions.filter { $0.name == token.name || $0.displayName == token.name }
        return matches.count == 1 ? matches.first : nil
    }
}
