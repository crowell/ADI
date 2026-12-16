import Foundation

/// The two forms keep independent drafts. Only valid changes replace the
/// declaration, so looking at a different tab never discards an incomplete edit.
struct TypeDraft: Equatable {
    enum Tab: String, CaseIterable {
        case structure = "Struct", enumeration = "Enum", declaration = "Declaration"
    }

    struct Member: Identifiable, Equatable {
        let id = UUID()
        var type = "uint32_t"
        var name = ""
        var value = ""  // Array length or explicit enum value
    }

    struct Form: Equatable {
        var name = ""
        var union = false
        var byteCount = ""
        var rows: [Member] = []

        /// Read only the canonical, one-member-per-line output of LocalDeclaration.
        static func from(_ parsed: LocalDeclaration) -> Form {
            let lines = parsed.source.split(separator: "\n").dropFirst().dropLast()
            let rows = zip(parsed.members, lines).map { name, line -> Member in
                let parts = line.split(separator: " ")
                if parsed.kind == "enum" {
                    return Member(name: name, value: parts.count == 3 ? String(parts[2].prefix { $0 != "," }) : "")
                }
                let type = parts.dropLast().joined(separator: " ")
                let suffix = parts.last?.dropFirst(name.count).dropLast() ?? ""
                return Member(type: type, name: name, value: String(suffix.dropFirst().dropLast()))
            }
            return Form(name: parsed.name, union: parsed.kind == "union", rows: rows)
        }

        mutating func addMember() {
            if rows.isEmpty && !byteCount.isEmpty {
                rows.append(Member(type: "uint8_t", name: "data", value: byteCount))
                byteCount = ""
            }
            rows.append(Member())
        }

        func declaration(isEnum: Bool) throws -> LocalDeclaration {
            let kind = isEnum ? "enum" : (union ? "union" : "struct")
            guard !name.isEmpty else { throw TypeIssue("Enter a type name.") }
            let fields: [Member]
            if !isEnum && rows.isEmpty {
                guard !byteCount.isEmpty else { throw TypeIssue("Enter a size in bytes or add a member.") }
                fields = [Member(type: "uint8_t", name: "data", value: byteCount)]
            } else {
                fields = rows
            }
            let lines = try fields.enumerated().map { index, field in
                guard !field.name.isEmpty else { throw TypeIssue("Enter a name for member \(index + 1).") }
                if isEnum {
                    return field.name + (field.value.isEmpty ? "" : " = \(field.value)")
                }
                let count = field.value.isEmpty ? "" : "[\(field.value)]"
                return "\(field.type) \(field.name)\(count);"
            }
            let body = lines.joined(separator: isEnum ? ", " : " ")
            let result = try LocalDeclaration("\(kind) \(name) { \(body) };")
            guard result.name == name, result.kind == kind, result.members == fields.map(\.name) else {
                throw TypeIssue("Enter one C identifier in each name field.")
            }
            return result
        }
    }

    var source = ""
    private(set) var tab = Tab.declaration
    private var structure = Form()
    private var enumeration = Form(rows: [Member()])
    private var lastSource = ""
    private var changed = false

    var form: Form {
        get { tab == .enumeration ? enumeration : structure }
        set {
            if tab == .enumeration { enumeration = newValue }
            else { structure = newValue }
            changed = true
        }
    }

    func submission() throws -> String {
        if tab == .declaration { return source }
        return try form.declaration(isEnum: tab == .enumeration).source
    }

    mutating func select(_ next: Tab) {
        guard tab != next else { return }
        if tab == .declaration {
            if source != lastSource, let parsed = try? LocalDeclaration(source) {
                switch parsed.kind {
                case "struct", "union": structure = .from(parsed)
                case "enum": enumeration = .from(parsed)
                default: break
                }
            }
        } else if changed, let text = try? submission() {
            source = text
        }
        lastSource = source
        changed = false
        tab = next
    }
}
