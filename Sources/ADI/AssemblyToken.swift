import Foundation

/// An operand as displayed. Only the operand that represents a decoded
/// reference carries its destination. The row keeps its instruction address.
struct AssemblyToken: Hashable, Sendable {
    let text: String
    var target: UInt64?
    var member: MemberKey?

    var referenceTitle: String {
        if let member { return "Cross references to " + member.qualifiedName }
        let name = text.count > 64 ? String(text.prefix(63)) + "…" : text
        return (target == nil ? "Occurrences of " : "Cross references to ") + name
    }
}

extension Instruction {
    /// A member selection survives a refresh only if the same typed operand is
    /// still on this instruction. A matching spelling alone is insufficient.
    func hasMemberOperand(_ operand: AssemblyToken) -> Bool {
        guard let member = assemblyMember else { return false }
        return operand == AssemblyToken(text: member.name, member: member)
    }
}

extension NSAttributedString.Key {
    static let assemblyToken = Self("ADI.assemblyToken")
}

extension NSAttributedString {
    func assemblyToken(at offset: Int) -> AssemblyToken? {
        guard offset >= 0, offset < length else { return nil }
        return attribute(.assemblyToken, at: offset, effectiveRange: nil) as? AssemblyToken
    }

    func enumerateAssemblyMatches(_ token: AssemblyToken, _ body: (NSRange) -> Void) {
        enumerateAttribute(.assemblyToken, in: NSRange(location: 0, length: length)) { value, range, _ in
            if value as? AssemblyToken == token { body(range) }
        }
    }
}

#if os(Linux) || os(Windows)
enum CodeStyle {}
#endif

extension CodeStyle {
    /// The string table already escapes backslashes. Protect quotes and actual
    /// line breaks as well, so a literal cannot change the instruction row map.
    static func quotedLiteral(_ literal: String, limit: Int) -> String {
        var result = "\""
        for (index, scalar) in literal.unicodeScalars.enumerated() {
            if index == limit { result += "…"; break }
            switch scalar {
            case "\"": result += "\\\""
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\u{2028}", "\u{2029}": result += "\\n"
            case _ where CharacterSet.controlCharacters.contains(scalar):
                result += String(format: "\\u%04X", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }

    static func oneLine(_ value: String) -> String {
        String(value.map { $0.isNewline || $0 == "\t" ? " " : $0 })
    }
}

/// Shared by the renderer and local occurrence search. Ranges refer to the
/// operand string before display substitutions such as sym.imp.puts → _puts.
struct AssemblyOperands {
    enum Kind { case register, number, variable, member, generated, imported, location, symbol, plain }
    struct Part {
        let range: NSRange
        let token: AssemblyToken
        let kind: Kind
        var qualified = false

        var display: String {
            if qualified, let member = token.member { return member.qualifiedName }
            return token.text
        }
    }

    let mnemonic: String
    let source: String
    let parts: [Part]

    private static let words = try! NSRegularExpression(
        pattern: #""(?:\\.|[^"\\])*"|[a-zA-Z_.$][a-zA-Z0-9_.$]*|-?(?:0[xX][0-9a-fA-F]+|\d+)"#
    )
    private static let registers = try! NSRegularExpression(
        pattern: #"^(?:[wxvzpqdsbh]\d+(?:\.\d*[bhsd])?|[wxs]zr|w?sp|fp|lr|pc|nzcv|[re]?(?:[abcd]x|[sd]i|[sb]p|ip|flags)|[abcd][lh]|(?:[sd]i|[sb]p)l|r\d+[bwd]?|[cdefgs]s|[xyz]?mm\d+|[acdfstv]\d+|ra|zero|gp|tp)$"#,
        options: .caseInsensitive
    )

    static func isRegister(_ word: String) -> Bool {
        registers.firstMatch(in: word, range: NSRange(location: 0, length: word.utf16.count)) != nil
    }

    init(_ instruction: Instruction, arm: Bool) {
        let opcode = CodeStyle.oneLine(instruction.opcode)
        let rawMnemonic = opcode.prefix(while: { !$0.isWhitespace })
        mnemonic = arm ? rawMnemonic.uppercased() : String(rawMnemonic)
        let operands = String(opcode.dropFirst(rawMnemonic.count).drop(while: { $0.isWhitespace }))
        source = operands
        let ns = operands as NSString
        let matches = Self.words.matches(in: operands, range: NSRange(location: 0, length: ns.length))
        let branch = instruction.type.contains("call") || instruction.type.contains("jmp")
        var parsed = [Part]()
        for (index, match) in matches.enumerated() {
            let word = ns.substring(with: match.range)
            // The whole qualified displacement is clickable. Keep its identity
            // identical to the same field on a by-value stack variable.
            if let field = instruction.pointerMember, word == field.qualifiedName {
                parsed.append(Part(range: match.range, token: AssemblyToken(text: field.name, member: field),
                                   kind: .member, qualified: true))
                continue
            }
            // Only split a verified frame access. Imported symbols and other
            // dotted names must keep their normal identity and destination.
            if let field = instruction.stackMember, word == field.text,
               ns.range(of: "[").upperBound == match.range.location {
                let base = NSRange(location: match.range.location, length: field.variable.utf16.count)
                let name = NSRange(location: NSMaxRange(base) + 1, length: field.key.name.utf16.count)
                parsed.append(Part(range: base, token: AssemblyToken(text: field.variable), kind: .variable))
                parsed.append(Part(range: name, token: AssemblyToken(text: field.key.name, member: field.key), kind: .member))
                continue
            }
            var text = word
            var target: UInt64?
            let kind: Kind
            let branchDestination = branch && index == matches.count - 1
            if instruction.type == "adrl" && index == 1 {
                // A generated label such as a1 can also look like a register.
                kind = .generated
                target = instruction.target
            } else if word.first?.isNumber == true || word.first == "-" {
                kind = .number
                let number = word.lowercased().hasPrefix("0x") ? UInt64(word.dropFirst(2), radix: 16) : UInt64(word)
                if number == instruction.target && (!branch || branchDestination) {
                    target = instruction.target
                }
            } else if Self.isRegister(word) {
                kind = .register
                if arm { text = word.uppercased() }
            } else if !(branchDestination && instruction.target != nil) &&
                        (instruction.stackVariableNames.contains(word) || word.hasPrefix("var_") || word.hasPrefix("arg_")) {
                // After a rename the prefix is gone. Keep the frame operand
                // local even when another operand references data.
                kind = .variable
            } else {
                if word.hasPrefix("sym.imp.") { kind = .imported }
                else if word.hasPrefix("loc_") { kind = .location }
                else if word.contains(".") || word.contains("_") || word.first == "\"" || branch { kind = .symbol }
                else { kind = .plain }
                if branchDestination {
                    text = FunctionInfo.displayName(for: word)
                    target = instruction.target
                } else if !branch && kind != .plain {
                    target = instruction.target
                    if let label = instruction.stringLabel { text = label }
                }
            }
            parsed.append(Part(range: match.range, token: AssemblyToken(text: text, target: target), kind: kind))
        }
        parts = parsed
    }

    var display: String {
        let result = NSMutableString(string: source)
        for part in parts.reversed() { result.replaceCharacters(in: part.range, with: part.display) }
        return mnemonic + (source.isEmpty ? "" : " " + (result as String))
    }
}
