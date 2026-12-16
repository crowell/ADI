import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

struct StackTypeEdit: Codable, Equatable, Sendable {
    let function: UInt64
    let name: String
    let offset: Int
    let type: String

    func matches(_ other: Self) -> Bool { function == other.function && offset == other.offset }

    func matchesStorage(_ symbol: TypeTarget, restoring: Bool) -> Bool {
        guard symbol.storage == .stack(offset) else { return false }
        if symbol.name == name { return true }
        // Propagating another function's prototype can change a generated name
        // (e.g. CStack_38 to SStack_38). Require both names and the XML binding
        // to agree on the saved stack slot. User-defined names must match exactly.
        guard restoring else { return false }
        let generated = "^[A-Za-z]+Stack_" + String(offset.magnitude, radix: 16) + "$"
        return [name, symbol.name].allSatisfy { $0.range(of: generated, options: .regularExpression) != nil }
    }
}

struct TypeTarget: Identifiable, Equatable, Sendable {
    enum Storage: Hashable, Sendable {
        case parameter(Int), result, stack(Int), frame(StackNameEdit.Slot), temporary
    }
    var name: String
    var type: String
    let storage: Storage
    var binding: TemporaryBinding?
    var hasOverride = false
    var originalName: String?
    /// The assembly assignment backing a verified decompiler local.
    var frameEdit: FrameTypeEdit?
    var decompilerName: String?
    var kuna: KunaIdentity?
    var sourceName: String { originalName ?? name }
    var id: String { name }
    var description: String {
        switch storage {
        case .parameter(let index): "Argument \(index + 1) · \(name)"
        case .result: "Return value"
        case .stack(let delta): "Stack −0x\(String(delta.magnitude, radix: 16, uppercase: true)) · \(name)"
        case .frame(let slot): "\(name)  [\(slot.location)]"
        case .temporary:
            if case .symbol(let identity) = binding { "\(identity.description) · \(name)" }
            else { "Temporary · \(name)" }
        }
    }

    /// Ghidra's generated variable names can change with the type. Resolve the
    /// storage from its symbol map, never by interpreting a name like uStack_38.
    static func collect(signature: String, xml: String) -> [Self] {
        var result = [Self]()
        let function = try? FunctionDeclaration(signature)
        let symbols = symbolMap(xml)
        let identities = TemporaryIdentity.index(xml: xml)
        if let function {
            for (index, arg) in function.parameters.enumerated() {
                let name = symbols.first { $0.storage == .parameter(index) }?.name ?? arg.name
                result.append(Self(name: name, type: arg.type, storage: .parameter(index)))
            }
            result.append(Self(name: "return", type: function.returnType, storage: .result))
        }
        var names = Set(result.map(\.name))
        for var symbol in symbols where names.insert(symbol.name).inserted {
            // Keep XML parameter positions even when the inferred C signature
            // is too complex for the prototype editor to parse.
            if case .parameter = symbol.storage, result.contains(where: { $0.storage == symbol.storage }) { continue }
            if symbol.storage == .temporary, let identity = identities[symbol.name] {
                symbol.binding = .symbol(identity)
            }
            result.append(symbol)
        }
        return result
    }

    private static func symbolMap(_ xml: String) -> [Self] {
        guard let start = xml.range(of: "<symbollist>"),
              let end = xml.range(of: "</symbollist>", range: start.upperBound..<xml.endIndex),
              let document = try? XMLDocument(xmlString: String(xml[start.lowerBound..<end.upperBound]),
                                              options: .nodeLoadExternalEntitiesNever),
              let root = document.rootElement() else { return [] }

        return root.elements(forName: "mapsym").compactMap { mapping in
            guard let symbol = mapping.elements(forName: "symbol").first,
                  let name = symbol.attribute(forName: "name")?.stringValue,
                  (try? CType.name(name)) != nil else { return nil }
            let address = mapping.elements(forName: "addr").first
            let storage: Storage
            if symbol.attribute(forName: "cat")?.stringValue == "0",
               let raw = symbol.attribute(forName: "index")?.stringValue, let index = Int(raw.dropFirst(2), radix: 16) {
                storage = .parameter(index)
            } else if address?.attribute(forName: "space")?.stringValue == "stack",
                      let raw = address?.attribute(forName: "offset")?.stringValue, raw.hasPrefix("0x"),
                      let bits = UInt64(raw.dropFirst(2), radix: 16),
                      let offset = Int32(exactly: Int64(bitPattern: bits)), offset < 0 {
                storage = .stack(Int(offset))
            } else {
                storage = .temporary
            }
            var node = symbol.children?.first as? XMLElement
            var stars = ""
            while node?.attribute(forName: "metatype")?.stringValue == "ptr" {
                stars += "*"
                node = node?.children?.first as? XMLElement
            }
            let base = node?.attribute(forName: "name")?.stringValue ?? ""
            let type = (base.isEmpty ? "unknown" : base) + (stars.isEmpty ? "" : " " + stars)
            return Self(name: name, type: type, storage: storage)
        }
    }
}
