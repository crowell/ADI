import AppKit

/// Shared typography and token colors for the disassembly, graph and decompiler.
struct CodeStyle {
    let font: NSFont
    let characterWidth: CGFloat
    let lineHeight: CGFloat
    let dark: Bool
    var arm = false

    init(fontSize: CGFloat, dark: Bool) {
        font = NSFont(name: "Menlo", size: fontSize) ?? .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        characterWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
        lineHeight = ceil(font.ascender - font.descender + font.leading)
        self.dark = dark
    }

    func color(_ light: UInt32, _ night: UInt32) -> NSColor {
        let rgb = dark ? night : light
        return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    var backgroundColor: NSColor { color(0xffffff, 0x2d2d2d) }
    var foregroundColor: NSColor { color(0x000080, 0xc0c0c0) }
    var addressColor: NSColor { color(0x000000, 0xaaaaaa) }
    var commentColor: NSColor { color(0x0000ff, 0xffc5f3) }
    var labelColor: NSColor { color(0x0000ff, 0xffd200) }
    var selectionColor: NSColor { color(0xe5e5e5, 0x404040) }
    var activeNodeColor: NSColor { color(0x9ecece, 0x355b60) }
    var byteColor: NSColor { color(0x0000ff, 0x9d9d9d) }
    var matchColor: NSColor { color(0xffca69, 0x845213) }
    var tokenColor: NSColor { color(0xffff00, 0x600060) }
    var detailColor: NSColor { color(0x808080, 0xaaaaaa) }
    var xrefColor: NSColor { color(0x008000, 0xffaa7f) }

    private var keywordColor: NSColor { color(0x000080, 0xffffff) }
    private var registerColor: NSColor { color(0x000080, 0x73adad) }
    private var numberColor: NSColor { color(0x008000, 0xff7958) }
    private var variableColor: NSColor { color(0x008000, 0xff8000) }

    private func attributes(_ color: NSColor) -> [NSAttributedString.Key: Any] {
        [.foregroundColor: color, .font: font, .ligature: 0]
    }

    func text(_ string: String, color: NSColor) -> NSAttributedString {
        NSAttributedString(string: string, attributes: attributes(color))
    }

    func assemblyLabel(_ name: String, target: UInt64?, color: NSColor, suffix: String) -> NSAttributedString {
        let result = NSMutableAttributedString(string: name + suffix, attributes: attributes(color))
        result.addAttribute(.assemblyToken, value: AssemblyToken(text: name, target: target),
                            range: NSRange(location: 0, length: name.utf16.count))
        return result
    }

    func stackVariableDefinition(_ variable: StackVariable) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: assemblyLabel(
            Self.oneLine(variable.name), target: nil, color: foregroundColor, suffix: " = "))
        result.append(text(Self.oneLine(variable.location), color: xrefColor))
        if let type = variable.type, !type.isEmpty {
            result.append(text("  ; " + Self.oneLine(type), color: detailColor))
        }
        return result
    }

    func instruction(_ instruction: Instruction, mnemonicWidth: Int = 8, includeComment: Bool = true,
                     commentColumn: Int = 24, stringLimit: Int = 64) -> NSAttributedString {
        let line = AssemblyOperands(instruction, arm: arm)
        let result = NSMutableAttributedString(attributedString: text(line.mnemonic, color: keywordColor))
        if !line.source.isEmpty {
            let gap = max(1, mnemonicWidth - line.mnemonic.count)
            result.append(text(String(repeating: " ", count: gap), color: foregroundColor))
            let start = result.length
            result.append(text(line.source, color: foregroundColor))
            // Replacing from right to left keeps source ranges stable even when
            // an import prefix disappears or a register changes case.
            for part in line.parts.reversed() {
                let color: NSColor
                switch part.kind {
                case .register: color = registerColor
                case .number: color = numberColor
                case .variable, .member: color = variableColor
                case .imported: color = self.color(0xff00ff, 0xff5afd)
                case .location: color = keywordColor
                case .symbol: color = labelColor
                case .plain, .generated: color = foregroundColor
                }
                let range = NSRange(location: start + part.range.location, length: part.range.length)
                var attrs = attributes(color)
                attrs[.assemblyToken] = part.token
                result.replaceCharacters(in: range, with: NSAttributedString(string: part.display, attributes: attrs))
            }
        }
        // Only annotate actual frame operands. A call target or a string
        // label can have the same spelling as a renamed stack variable.
        var types = [String]()
        if !instruction.stackTypes.isEmpty {
            for part in line.parts where part.kind == .variable {
                if let type = instruction.stackTypes[part.token.text], !type.isEmpty, !types.contains(type) {
                    types.append(type)
                }
            }
        }
        let showNote = includeComment && !instruction.comment.isEmpty
        if instruction.stringLiteral != nil || !types.isEmpty || showNote {
            let spaces = max(arm ? 1 : 2, commentColumn - result.length)
            result.append(text(String(repeating: " ", count: spaces), color: foregroundColor))
        }
        if let literal = instruction.stringLiteral {
            result.append(text("; ", color: detailColor))
            // An unfolded ADD encodes a page offset. Preserve that immediate
            // and put the selectable label next to its literal instead.
            if let label = instruction.stringLabel, !line.parts.contains(where: { $0.token.text == label && $0.token.target == instruction.target }) {
                result.append(assemblyLabel(label, target: instruction.target, color: labelColor, suffix: " "))
            }
            result.append(assemblyLabel(Self.quotedLiteral(literal, limit: stringLimit), target: instruction.target,
                                        color: detailColor, suffix: ""))
            if !types.isEmpty || showNote { result.append(text("  ", color: foregroundColor)) }
        }
        if !types.isEmpty {
            result.append(text("; " + Self.oneLine(types.joined(separator: ", ")), color: detailColor))
            if showNote { result.append(text("  ", color: foregroundColor)) }
        }
        if showNote {
            result.append(text("; " + Self.oneLine(instruction.comment), color: commentColor))
        }
        return result
    }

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

    private static let cTokens = try! NSRegularExpression(
        pattern: #"""
        (//[^\n]*|/\*[\s\S]*?\*/)|("(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*')|
        (\b(?:if|else|return|for|while|do|goto|switch|case|break|continue|default|sizeof|const|static|volatile|struct|union|enum|typedef)\b)|
        (\b(?:void|char|u?short|u?int(?:\d+_t)?|u?long|undefined\d*|byte|bool|float|double|signed|unsigned|size_t|wchar_t|code)\b)|
        (\b(?:0[xX][\da-fA-F]+|\d+(?:\.\d*)?)[uUlLfF]*\b|\b(?:NULL|true|false)\b)|
        (?<![\w.$])(?:([A-Za-z_$][\w.$]*+(?=\s*\())|([A-Za-z_$][\w.$]*+(?=:))|
        ([A-Za-z_]*?(?:Var|Stack|local_)[_\da-f]*\b))
        """#, options: .allowCommentsAndWhitespace
    )

    func pseudocode(_ code: String) -> NSAttributedString {
        let result = NSMutableAttributedString(string: code, attributes: attributes(foregroundColor))
        let local = color(0x7171ee, 0x99bcff)
        let colors = [local, numberColor, keywordColor, detailColor, keywordColor, labelColor, labelColor, local]
        Self.cTokens.enumerateMatches(in: code, range: NSRange(location: 0, length: result.length)) { match, _, _ in
            guard let match else { return }
            for index in 1..<match.numberOfRanges where match.range(at: index).location != NSNotFound {
                result.addAttribute(.foregroundColor, value: colors[index - 1], range: match.range)
                break
            }
        }
        return result
    }
}
