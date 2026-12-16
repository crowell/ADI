import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// A decompiler local within one function. Symbol IDs, varnode references and
/// generated names are only meaningful inside one pdgx result.
struct TemporaryIdentity: Codable, Equatable, Hashable, Sendable {
    private enum Storage: Codable, Hashable, Sendable {
        case register(UInt64)
        case join([String])
        case dynamic
    }

    private struct Span: Codable, Hashable, Sendable {
        let first: UInt64
        let last: UInt64
    }

    private struct Definition: Codable, Hashable, Sendable {
        let pc: UInt64
        let opcode: UInt64
        let size: UInt64
    }

    private let storage: Storage
    private let ranges: [Span]
    private var definitions: [Definition] = []

    var description: String {
        let label: String
        switch storage {
        case .register: label = "Register"
        case .join: label = "Joined registers"
        case .dynamic: label = "Temporary"
        }
        guard let pc = ranges.first?.first ?? definitions.first?.pc else { return label }
        return "\(label) · 0x\(String(pc, radix: 16, uppercase: true))"
    }

    static func index(xml: String) -> [String: Self] {
        guard let list = section("symbollist", in: xml),
              let document = try? XMLDocument(xmlString: String(list), options: .nodeLoadExternalEntitiesNever),
              let root = document.rootElement() else { return [:] }

        typealias Symbol = (name: String, id: UInt64?)
        var groups = [Self: [Symbol]]()
        var counts = [String: Int]()
        for mapping in root.elements(forName: "mapsym") {
            guard let symbol = mapping.elements(forName: "symbol").first,
                  let name = symbol.attribute(forName: "name")?.stringValue, !name.isEmpty else { continue }
            counts[name, default: 0] += 1
            guard symbol.attribute(forName: "cat")?.stringValue == "-1",
                  let storage = storage(of: mapping) else { continue }
            let ranges = mapping.elements(forName: "rangelist").first?.elements(forName: "range") ?? []
            var spans = Set<Span>()
            for range in ranges where range.attribute(forName: "space")?.stringValue == "ram" {
                guard let first = number(range.attribute(forName: "first")?.stringValue) else { continue }
                let last = number(range.attribute(forName: "last")?.stringValue) ?? first
                if first <= last { spans.insert(Span(first: first, last: last)) }
            }
            let sorted = spans.sorted { ($0.first, $0.last) < ($1.first, $1.last) }
            let key = Self(storage: storage, ranges: sorted)
            groups[key, default: []].append((name, number(symbol.attribute(forName: "id")?.stringValue)))
        }

        // Usually storage and first-use ranges suffice. Only inspect the much
        // larger p-code when the location is shared or a range is absent.
        var result = [String: Self]()
        var unresolved = [Self: [Symbol]]()
        var ids = Set<UInt64>()
        for (key, symbols) in groups {
            if symbols.count == 1, !key.ranges.isEmpty {
                if counts[symbols[0].name] == 1 { result[symbols[0].name] = key }
            } else if symbols.allSatisfy({ $0.id != nil }) {
                ids.formUnion(symbols.compactMap(\.id))
                unresolved[key] = symbols
            }
        }
        guard !unresolved.isEmpty else { return result }
        let fingerprints = DefinitionReader.read(xml: xml, ids: ids)
        for (location, group) in unresolved {
            var matches = [Self: [String]]()
            for symbol in group {
                guard let id = symbol.id, let defs = fingerprints[id], !defs.isEmpty else { continue }
                var key = location
                key.definitions = defs.sorted { ($0.pc, $0.opcode, $0.size) < ($1.pc, $1.opcode, $1.size) }
                matches[key, default: []].append(symbol.name)
            }
            for (key, names) in matches where names.count == 1 && counts[names[0]] == 1 {
                result[names[0]] = key
            }
        }
        return result
    }

    private static func storage(of mapping: XMLElement) -> Storage? {
        // Dynamic mappings frequently have the exact same hash value (zero).
        if !mapping.elements(forName: "hash").isEmpty { return .dynamic }
        guard let address = mapping.elements(forName: "addr").first else { return nil }
        switch address.attribute(forName: "space")?.stringValue {
        case "register":
            return number(address.attribute(forName: "offset")?.stringValue).map(Storage.register)
        case "join":
            var pieces = [String]()
            while let raw = address.attribute(forName: "piece\(pieces.count + 1)")?.stringValue {
                let fields = raw.split(separator: ":")
                guard fields.count == 3, fields[0] == "register",
                      let offset = number(String(fields[1])), let size = number(String(fields[2])), size > 0 else { return nil }
                pieces.append("\(offset):\(size)")
            }
            return pieces.isEmpty ? nil : .join(pieces)
        default: return nil
        }
    }

    private static func number(_ raw: String?) -> UInt64? {
        guard let raw else { return nil }
        if raw.hasPrefix("0x") || raw.hasPrefix("0X") { return UInt64(raw.dropFirst(2), radix: 16) }
        return UInt64(raw)
    }

    private static func section(_ name: String, in xml: String) -> Substring? {
        guard let start = xml.range(of: "<\(name)>", options: .literal),
              let end = xml.range(of: "</\(name)>", options: .literal, range: start.upperBound..<xml.endIndex)
        else { return nil }
        return xml[start.lowerBound..<end.upperBound]
    }

    /// Join high-variable members to their defining operations using transient
    /// refs. Stream the AST so we retain only data for the requested symbols.
    private final class DefinitionReader: NSObject, XMLParserDelegate {
        private let ids: Set<UInt64>
        private var symbol: UInt64?
        private var owners = [UInt64: Set<UInt64>]()
        private var sizes = [UInt64: UInt64]()
        private var opcode: UInt64?
        private var pc: UInt64?
        private var definitions = [UInt64: Set<Definition>]()

        private init(ids: Set<UInt64>) { self.ids = ids }

        static func read(xml: String, ids: Set<UInt64>) -> [UInt64: Set<Definition>] {
            let reader = DefinitionReader(ids: ids)
            for tag in ["highlist", "ast"] {
                guard let part = section(tag, in: xml) else { return [:] }
                let parser = XMLParser(data: Data(part.utf8))
                parser.shouldResolveExternalEntities = false
                parser.delegate = reader
                guard parser.parse() else { return [:] }
            }
            return reader.definitions
        }

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            switch element {
            case "high":
                if attributes["class"] == "local", let id = number(attributes["symref"]), ids.contains(id) {
                    symbol = id
                    if let rep = number(attributes["repref"]) { owners[rep, default: []].insert(id) }
                }
            case "op":
                opcode = number(attributes["code"])
            case "seqnum":
                if attributes["space"] == "ram" { pc = number(attributes["offset"]) }
            case "addr":
                guard let ref = number(attributes["ref"]) else { return }
                if let symbol {
                    owners[ref, default: []].insert(symbol)
                } else if let opcode, let pc {
                    // Only the first operand following seqnum is an output.
                    self.pc = nil
                    guard let symbols = owners[ref] else { return }
                    let def = Definition(pc: pc, opcode: opcode, size: sizes[ref] ?? 0)
                    for id in symbols { definitions[id, default: []].insert(def) }
                } else if owners[ref] != nil, let size = number(attributes["size"]) {
                    sizes[ref] = size
                }
            case "void":
                pc = nil
            default: break
            }
        }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            if element == "high" { symbol = nil }
            if element == "op" { pc = nil; opcode = nil }
        }
    }
}
