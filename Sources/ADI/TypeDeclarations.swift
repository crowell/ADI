import Foundation

/// On reopening the database every entry passes through the same parser as an interactive edit.
struct TypeEdits: Codable, Equatable, Sendable {
    var declarations: [String] = []
    var signatures: [UInt64: String] = [:]
    var stackTypes: [StackTypeEdit]?
    var frameTypes: [FrameTypeEdit]?
    var temporaryTypes: [TemporaryTypeEdit]?
    var importedMemberEdits: [ImportedMemberEdit]?
    var importedMemberTypes: [ImportedMemberType]?

    var localNames: Set<String> {
        Set(declarations.compactMap { try? LocalDeclaration($0).name })
    }

    func updating(_ declaration: LocalDeclaration?, replacing old: String?) throws -> [String] {
        var next = declarations
        if let old {
            guard let index = next.firstIndex(where: { (try? LocalDeclaration($0).name) == old }) else {
                throw TypeIssue("This type is not a local declaration.")
            }
            if let declaration { next[index] = declaration.source }
            else { next.remove(at: index) }
        } else if let declaration {
            next.append(declaration.source)
        }
        return next
    }
}

struct TypeIssue: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private extension String {
    var stripped: String { trimmingCharacters(in: .whitespacesAndNewlines) }

    func captures(_ expression: String) -> [String]? {
        guard let pattern = try? NSRegularExpression(pattern: "^(?:" + expression + ")\\z"),
              let match = pattern.firstMatch(in: self, range: NSRange(startIndex..., in: self)) else { return nil }
        return (1..<match.numberOfRanges).map {
            guard let range = Range(match.range(at: $0), in: self) else { return "" }
            return String(self[range])
        }
    }
}

// Parse a restricted C declaration grammar, then generate r2 input from its
// components. Neither pasted text nor binary-supplied names are commands.
enum CType {
    static let identifier = #"[a-zA-Z_][a-zA-Z_0-9]*"#
    static let functionName = #"[a-zA-Z_][a-zA-Z_0-9.]*"#
    static let scalars: Set<String> = [
        "void", "bool", "_Bool", "char", "signed char", "unsigned char", "short", "short int",
        "unsigned short", "unsigned short int", "int", "unsigned", "unsigned int", "signed", "signed int",
        "long", "long int", "unsigned long", "unsigned long int", "long long", "unsigned long long",
        "long long int", "unsigned long long int", "double", "long double", "float"
    ]
    static let reserved = scalars.union(["struct", "union", "enum", "typedef", "volatile", "const", "static"])

    static func clean(_ input: String) throws -> String {
        guard input.utf8.count <= 16_384 else { throw TypeIssue("Enter a shorter declaration.") }
        var source = input.replacingOccurrences(of: #"//[^\r\n]*|/\*[\s\S]*?\*/"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if source.last == ";" { source.removeLast() }
        guard !source.isEmpty else { throw TypeIssue("Enter a C declaration.") }
        guard source.utf8.count <= 3_000 else { throw TypeIssue("Keep a declaration under 3,000 bytes.") }
        return source.stripped
    }

    static func name(_ text: String) throws {
        guard text.captures(identifier) != nil, !reserved.contains(text), text.count <= 128 else {
            throw TypeIssue("“\(text)” is not a valid C identifier.")
        }
    }

    static func type(_ text: String, dependencies: inout Set<String>) throws -> String {
        var base = text.stripped
        var suffix = ""
        while base.last == "*" {
            guard suffix.count < 16 else { throw TypeIssue("This pointer type is too deeply nested.") }
            base = String(base.dropLast()).stripped
            suffix += "*"
        }
        if base.hasSuffix(" const") { base = "const " + base.dropLast(6) }
        let qualifier = base.hasPrefix("const ") ? "const " : ""
        if !qualifier.isEmpty { base = String(base.dropFirst(qualifier.count)) }
        if !scalars.contains(base) {
            guard let parts = base.captures("(?:struct |union |enum )?(" + identifier + ")") else {
                throw TypeIssue("Check the type “\(text)”. Use a named type, a scalar, or a pointer.")
            }
            try name(parts[0])
            dependencies.insert(parts[0])
        }
        return qualifier + base + (suffix.isEmpty ? "" : " " + suffix)
    }

    static func variable(_ text: String, dependencies: inout Set<String>) throws -> (type: String, name: String) {
        guard let parts = text.stripped.captures(#"(.+[ *])("# + identifier + ")") else {
            throw TypeIssue("“\(text)” needs a type and a name.")
        }
        try name(parts[1])
        return (try type(parts[0], dependencies: &dependencies), parts[1])
    }
}

struct LocalDeclaration: Sendable {
    let name: String
    let kind: String
    let source: String
    let members: [String]
    let dependencies: Set<String>

    // radare2 6.2.6 reports one-byte fields for these C integer spellings.
    // Use equivalent names its type database recognizes, including in arrays.
    private static func storageType(_ type: String) -> String {
        switch type {
        case "unsigned", "const unsigned": return type + " int"
        case "signed", "signed int": return "int"
        case "const signed", "const signed int": return "const int"
        default: return type
        }
    }

    init(_ input: String) throws {
        let text = try CType.clean(input)
        let id = CType.identifier
        var required = Set<String>()
        if let parts = text.captures(#"(typedef )?(struct|union|enum)(?: ("# + id + #"))? ?\{([^{}]*)\} ?("# + id + ")?") {
            let alias = parts[4]
            guard parts[0].isEmpty == alias.isEmpty,
                  parts[2].isEmpty || alias.isEmpty || parts[2] == alias else {
                throw TypeIssue("Use one name for this type. Add a separate typedef to create a different alias.")
            }
            name = parts[2].isEmpty ? alias : parts[2]
            try CType.name(name)
            kind = parts[1]
            let isEnum = kind == "enum"
            let separator: Character = isEnum ? "," : ";"
            var body = parts[3].stripped
            guard isEnum || body.last == ";" else { throw TypeIssue("End each field with a semicolon.") }
            if body.last == separator { body.removeLast() }
            guard !body.stripped.isEmpty else { throw TypeIssue("Add at least one member.") }
            var names = [String]()
            var definitions = [String]()
            for entry in body.split(separator: separator, omittingEmptySubsequences: false) {
                let item = String(entry).stripped
                let member: String
                if isEnum {
                    guard let value = item.captures("(" + id + #")(?: ?= ?(0[xX][0-9a-fA-F]+|[0-9]+))?"#) else {
                        throw TypeIssue("Use a name and an optional nonnegative decimal or hex value for each constant.")
                    }
                    member = value[0]
                    try CType.name(member)
                    if value[1].isEmpty { definitions.append(member) }
                    else {
                        let hex = value[1].lowercased().hasPrefix("0x")
                        guard let number = UInt32(value[1].dropFirst(hex ? 2 : 0), radix: hex ? 16 : 10) else {
                            throw TypeIssue("Use a 32-bit value for \(member).")
                        }
                        definitions.append("\(member) = \(number)")
                    }
                } else {
                    var field = item, extent = ""
                    if let array = field.captures(#"([^\[\]]+)\[ ?([0-9]+) ?\]"#) {
                        guard let count = Int(array[1]), (1...1_048_576).contains(count) else {
                            throw TypeIssue("Array lengths must be between 1 and 1,048,576.")
                        }
                        field = array[0]
                        extent = "[\(count)]"
                    }
                    let pair = try CType.variable(field, dependencies: &required)
                    member = pair.name
                    guard pair.type != "void" else { throw TypeIssue("A field cannot have type void.") }
                    if required.contains(name), !pair.type.contains("*"),
                       pair.type.split(separator: " ").last.map(String.init) == name {
                        throw TypeIssue("A self-referencing field must be a pointer.")
                    }
                    definitions.append("\(Self.storageType(pair.type)) \(member)\(extent);")
                }
                guard !names.contains(member) else { throw TypeIssue("Duplicate member “\(member)”.") }
                names.append(member)
            }
            members = names
            required.remove(name)
            let bodyText = definitions.joined(separator: isEnum ? ",\n    " : "\n    ")
            source = "\(kind) \(name) {\n    \(bodyText)\n};"
        } else if text.hasPrefix("typedef ") {
            let pair = try CType.variable(String(text.dropFirst(8)), dependencies: &required)
            name = pair.name
            kind = "typedef"
            members = []
            source = "typedef \(Self.storageType(pair.type)) \(pair.name);"
        } else {
            throw TypeIssue("Enter one struct, union, enum, or typedef declaration.")
        }
        dependencies = required
        guard command.utf8.count < 3_072 else { throw TypeIssue("Keep the declaration under 3,000 bytes.") }
    }

    /// Split a pasted group only at top-level semicolons. The single-declaration
    /// parser still validates every member before sending anything to radare2.
    static func parseGroup(_ text: String) throws -> [LocalDeclaration] {
        guard text.utf8.count <= 131_072 else { throw TypeIssue("Paste up to 128 KiB at once.") }
        let source = text.replacingOccurrences(of: #"//[^\r\n]*|/\*[\s\S]*?\*/"#, with: " ", options: .regularExpression)
        var start = source.startIndex
        var inside = false
        var result = [LocalDeclaration]()
        for i in source.indices {
            switch source[i] {
            case "{":
                guard !inside else { throw TypeIssue("Define nested types separately.") }
                inside = true
            case "}":
                guard inside else { throw TypeIssue("Unexpected closing brace.") }
                inside = false
            case ";" where !inside:
                result.append(try LocalDeclaration(String(source[start...i])))
                start = source.index(after: i)
            default: break
            }
        }
        if !String(source[start...]).stripped.isEmpty { result.append(try LocalDeclaration(String(source[start...]))) }
        guard !result.isEmpty else { throw TypeIssue("Paste C type declarations.") }
        return result
    }

    var command: String {
        let line = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return "\"td \(line)\""
    }
}

extension LocalDeclaration {
    private func memberIndex(_ member: String) throws -> Int {
        guard kind == "struct" || kind == "union", let index = members.firstIndex(of: member) else {
            throw TypeIssue("This member is no longer present in \(name).")
        }
        return index
    }

    func memberType(_ member: String) throws -> String {
        let row = TypeDraft.Form.from(self).rows[try memberIndex(member)]
        return row.type + (row.value.isEmpty ? "" : "[\(row.value)]")
    }

    func changingMemberType(_ member: String, to input: String) throws -> LocalDeclaration {
        let index = try memberIndex(member)
        var type = try CType.clean(input)
        var length = ""
        if let array = type.captures(#"([^\[\]]+)\[ ?([0-9]+) ?\]"#) {
            type = array[0].stripped
            length = array[1]
        }
        var dependencies = Set<String>()
        let base = try CType.type(type, dependencies: &dependencies)
        guard base != "void", base != "const void" else { throw TypeIssue("A field cannot have type void.") }
        var form = TypeDraft.Form.from(self)
        form.rows[index].type = base
        form.rows[index].value = length
        return try form.declaration(isEnum: false)
    }
}

struct FunctionDeclaration: Sendable {
    let name: String
    let returnType: String
    let arguments: [String]
    let dependencies: Set<String>
    let parameters: [(type: String, name: String)]

    init(_ input: String) throws {
        let text = try CType.clean(input)
        guard let parts = text.captures(#"(.+[ *])("# + CType.functionName + #") ?\(([^()]*)\)"#) else {
            throw TypeIssue("Use a return type, the function name, and a parenthesized list of named parameters.")
        }
        name = parts[1]
        var required = Set<String>()
        returnType = try CType.type(parts[0], dependencies: &required)
        let args = parts[2].stripped
        var result = [String]()
        var named = [(type: String, name: String)]()
        if !args.isEmpty && args != "void" {
            var names = Set<String>()
            let fields = args.split(separator: ",", omittingEmptySubsequences: false)
            for (index, item) in fields.enumerated() {
                if String(item).stripped == "...", index == fields.count - 1, index > 0 {
                    result.append("...")
                    continue
                }
                let arg = try CType.variable(String(item), dependencies: &required)
                guard arg.type != "void", names.insert(arg.name).inserted else {
                    throw TypeIssue("Each parameter needs a unique name and a non-void type.")
                }
                result.append("\(arg.type) \(arg.name)")
                named.append(arg)
            }
        }
        arguments = result
        parameters = named
        dependencies = required
    }

    func changingType(_ type: String, parameter index: Int?) throws -> String {
        var args = arguments
        var result = returnType
        var dependencies = Set<String>()
        let newType = try CType.type(type, dependencies: &dependencies)
        if let index {
            guard parameters.indices.contains(index) else { throw TypeIssue("That parameter is no longer available.") }
            args[index] = "\(newType) \(parameters[index].name)"
        } else {
            result = newType
        }
        return "\(result) \(name) (\(args.joined(separator: ", ")));"
    }

    func prototype(for name: String) throws -> String {
        guard name.captures(CType.functionName) != nil else {
            throw TypeIssue("Rename this function to a simple identifier before setting its type.")
        }
        let prototype = "\(returnType) \(name) (\(arguments.joined(separator: ", ")))"
        guard prototype.utf8.count < 3_000 else { throw TypeIssue("The signature is too long.") }
        return prototype
    }
}
