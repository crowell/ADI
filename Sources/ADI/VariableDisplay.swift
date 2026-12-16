import Foundation

extension DecompiledFunction {
    /// Apply names after type overrides. Work from the original annotations so
    /// two renames cannot cascade, even when a field has the same spelling.
    mutating func displayNames(_ names: [String: String], members: [MemberKey: String] = [:]) throws {
        guard !names.isEmpty || !members.isEmpty else { return }
        func renamed(_ name: String) -> String { names[name] ?? name }
        let nextVariables = Set(variables.map(renamed))
        guard nextVariables.count == variables.count else {
            throw TypeIssue("Another variable in this function already has that name.")
        }
        let stale = TypeIssue("The variable annotations no longer match this function. Reopen the decompiler and try again.")
        for (name, replacement) in names {
            guard variables.contains(name), let uses = references[name], !uses.isEmpty,
                  !replacement.isEmpty, !replacement.contains(where: \.isNewline) else { throw stale }
            guard uses.filter({ $0.access == .declaration }).count <= 1 else {
                throw TypeIssue("More than one variable is declared as “\(name)” in this function.")
            }
        }

        var lines = code.components(separatedBy: "\n")
        enum Token { case variable, member(MemberKey), function }
        var rows = [Int: [(use: VariableReference, token: Token)]]()
        for (name, uses) in references {
            for use in uses {
                guard name == use.name, lines.indices.contains(use.line) else { throw stale }
                rows[use.line, default: []].append((use, .variable))
            }
        }
        for (key, uses) in memberReferences {
            for use in uses {
                guard key.name == use.name, lines.indices.contains(use.line) else { throw stale }
                rows[use.line, default: []].append((use, .member(key)))
            }
        }
        for (line, uses) in functionReferences {
            for use in uses { rows[line, default: []].append((use, .function)) }
        }

        var locals = [String: [VariableReference]]()
        var fields = [MemberKey: [VariableReference]]()
        var functions = [Int: [VariableReference]]()
        for row in lines.indices {
            guard let tokens = rows[row] else { continue }
            let source = lines[row] as NSString
            var output = ""
            var cursor = 0, shift = 0
            for (use, token) in tokens.sorted(by: { $0.use.column < $1.use.column }) {
                let length = use.name.utf16.count
                guard length > 0, use.column >= cursor, use.column <= source.length - length,
                      let range = use.range(in: lines[row]) else { throw stale }
                output += source.substring(with: NSRange(location: cursor, length: use.column - cursor))
                let name: String
                switch token {
                case .variable: name = renamed(use.name)
                case .member(let key): name = members[key] ?? use.name
                case .function: name = use.name
                }
                output += name
                let next = VariableReference(name: name, line: row, column: use.column + shift,
                                             address: use.address, access: use.access)
                switch token {
                case .member(let member):
                    fields[MemberKey(owner: member.owner, name: name), default: []].append(next)
                case .variable: locals[name, default: []].append(next)
                case .function: functions[row, default: []].append(next)
                }
                shift += name.utf16.count - length
                cursor = NSMaxRange(range)
            }
            lines[row] = output + source.substring(from: cursor)
        }

        code = lines.joined(separator: "\n")
        variables = nextVariables
        references = locals
        memberReferences = fields
        functionReferences = functions
        displayOnlyTypes = Set(displayOnlyTypes.map(renamed))
        unresolvedTypes = Set(unresolvedTypes.map(renamed))
        declarations.removeAll() // The original UTF-8 type ranges no longer apply.
    }
}
