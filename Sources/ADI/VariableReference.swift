import Foundation

struct VariableReference: Hashable, Sendable {
    enum Access: String, Sendable {
        case declaration = "Declaration"
        case read = "Read"
        case write = "Write"
        case modify = "Read/write"
        case address = "Address"
        case field = "Write field"
    }

    let name: String
    let line: Int
    var column: Int  // TextKit uses UTF-16 within the displayed line.
    let address: UInt64?
    let access: Access

    static func access(after token: Substring, before: Substring, declaration: Bool) -> Access {
        if declaration { return .declaration }
        let suffix = token.trimmingCharacters(in: .whitespaces)
        if suffix.range(of: #"^(?:\+\+|--|[+\-*/%&|^]=|<<=|>>=)"#, options: .regularExpression) != nil {
            return .modify
        }
        if suffix.hasPrefix("=") && !suffix.hasPrefix("==") { return .write }
        if suffix.range(of: #"^(?:(?:->|\.)\w+|\[[^\]]*\])+\s*(?:[+\-*/%&|^]?=(?!=)|\+\+|--)"#,
                        options: .regularExpression) != nil { return .field }
        let left = before.trimmingCharacters(in: .whitespaces)
        if left.hasSuffix("++") || left.hasSuffix("--") { return .modify }
        if left.hasSuffix("&") && !left.hasSuffix("&&") { return .address }
        return .read
    }

    func range(in lineText: String) -> NSRange? {
        let range = NSRange(location: column, length: name.utf16.count)
        guard column >= 0, NSMaxRange(range) <= lineText.utf16.count,
              (lineText as NSString).substring(with: range) == name else { return nil }
        return range
    }
}

struct VariableJump: Identifiable {
    let id = UUID()
    let reference: VariableReference
    var member: MemberKey? = nil
    var isFunction = false
}

extension DecompiledFunction {
    /// r2 annotations use byte offsets in the original UTF-8 buffer. Resolve
    /// them before removing leading blank lines or applying any display types.
    init(source: String, annotations: [[String: Any]], fields: [[String: Any]]? = nil) {
        let bytes = Array(source.utf8)
        let prefix = bytes.prefix(while: { $0 == 10 }).count
        let starts = [0] + bytes.indices.compactMap { bytes[$0] == 10 ? $0 + 1 : nil }
        let body = bytes.firstIndex(of: 123) ?? 0
        func line(of offset: Int) -> Int {
            var lower = 0, upper = starts.count
            while lower < upper {
                let mid = (lower + upper) / 2
                if starts[mid] <= offset { lower = mid + 1 } else { upper = mid }
            }
            return lower - 1
        }
        self.init(code: source.trimmingCharacters(in: .newlines), lineAddresses: [:])
        var datatypes = Set<Int>()
        var offsets = [Int: [(Range<Int>, UInt64)]]()
        var tokens = [(start: Int, end: Int, name: String, parameter: Bool)]()
        var seen = Set<Int>()
        for item in annotations {
            guard let start = item["start"] as? Int, start >= prefix, start < bytes.count else { continue }
            let end = item["end"] as? Int ?? start
            switch item["type"] as? String {
            case "offset":
                // r2dec emits decimal address strings.
                let offset = (item["offset"] as? NSNumber)?.uint64Value ?? (item["offset"] as? String).flatMap(UInt64.init)
                guard let address = offset, address != .max else { continue }
                let row = line(of: start) - prefix
                if lineAddresses[row] == nil { lineAddresses[row] = address }
                if end > start { offsets[row, default: []].append((start..<end, address)) }
            case "syntax_highlight" where item["syntax_highlight"] as? String == "datatype":
                datatypes.insert(start)
            case "function_name":
                guard end > start, end <= bytes.count, let name = item["name"] as? String,
                      bytes[start..<end].elementsEqual(name.utf8), !name.contains(where: \.isNewline),
                      seen.insert(start).inserted else { continue }
                let index = line(of: start)
                let row = index - prefix
                let column = String(decoding: bytes[starts[index]..<start], as: UTF8.self).utf16.count
                let target = (item["offset"] as? NSNumber)?.uint64Value
                let ref = VariableReference(name: name, line: row, column: column,
                                            address: target == .max ? nil : target,
                                            access: start < body ? .declaration : .read)
                functionReferences[row, default: []].append(ref)
            case "function_parameter", "local_variable":
                guard end > start, end <= bytes.count, let name = item["name"] as? String,
                      bytes[start..<end].elementsEqual(name.utf8), seen.insert(start).inserted else { continue }
                variables.insert(name)
                tokens.append((start, end, name, item["type"] as? String == "function_parameter"))
            default: break
            }
        }
        for token in tokens.sorted(by: { $0.start < $1.start }) {
            let index = line(of: token.start)
            let row = index - prefix
            let limit = index + 1 < starts.count ? starts[index + 1] - 1 : bytes.count
            guard token.end <= limit else { continue }
            let before = String(decoding: bytes[starts[index]..<token.start], as: UTF8.self)
            let after = String(decoding: bytes[token.end..<limit], as: UTF8.self)
            let declaration = Self.declarationRange(name: token.name, start: token.start, end: token.end,
                                                     bytes: bytes, datatypeStarts: datatypes, prefix: prefix)
            if let declaration { declarations[token.name] = declaration }
            let access = VariableReference.access(after: after[...], before: before[...],
                                                   declaration: declaration != nil || (token.parameter && token.start < body))
            let address = offsets[row]?.filter { $0.0.contains(token.start) }.min { $0.0.count < $1.0.count }?.1
            let ref = VariableReference(name: token.name, line: row, column: before.utf16.count,
                                        address: address ?? lineAddresses[row], access: access)
            references[token.name, default: []].append(ref)
        }

        guard let fields else { return }
        hasMemberMetadata = true
        for field in fields {
            guard let start = field["start"] as? Int, let end = field["end"] as? Int,
                  start >= prefix, start < end, end <= bytes.count,
                  let owner = field["owner"] as? String, !owner.isEmpty,
                  let name = field["name"] as? String, bytes[start..<end].elementsEqual(name.utf8),
                  !name.contains(where: \.isNewline) else {
                hasMemberMetadata = false
                continue
            }
            guard seen.insert(start).inserted else { continue }
            let index = line(of: start)
            let row = index - prefix
            let limit = index + 1 < starts.count ? starts[index + 1] - 1 : bytes.count
            let before = String(decoding: bytes[starts[index]..<start], as: UTF8.self)
            let after = String(decoding: bytes[end..<limit], as: UTF8.self)
            let access = MemberKey.access(before: before, after: after, operation: field["access"] as? String)
            // On stock r2ghidra the operator, e.g. "->", has a more specific
            // instruction address than the assignment enclosing both operands.
            let native = (field["address"] as? NSNumber)?.uint64Value
            let operators = Set((offsets[row] ?? []).compactMap { span, pc -> UInt64? in
                guard span.upperBound == start, span.count == 1 || span.count == 2,
                      bytes[span].elementsEqual("->".utf8) || bytes[span].elementsEqual(".".utf8) else { return nil }
                return pc
            })
            let exact = (native == .max ? nil : native) ?? (operators.count == 1 ? operators.first : nil)
            let key = MemberKey(owner: owner, name: name)
            if let exact, before.hasSuffix("->"), let offset = field["offset"] as? Int, offset >= 0 {
                pointerAccesses[exact, default: []].insert(PointerAccess(key: key, offset: UInt64(offset), access: access))
            }
            let ref = VariableReference(name: name, line: row, column: before.utf16.count,
                                        address: exact ?? lineAddresses[row], access: access)
            memberReferences[key, default: []].append(ref)
        }
    }
}
