import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Stock r2ghidra puts field ownership in pdgx, but byte ranges in pdgj.
/// Replay just the markup for printed code and require both renderings to
/// agree. This disambiguates repeated fields even on the same line.
enum MemberXML {
    static func fields(in xml: String, source: String) -> [[String: Any]]? {
        guard let start = xml.range(of: "<code>", options: .literal),
              let end = xml.range(of: "</code>", options: .literal, range: start.upperBound..<xml.endIndex)
        else { return nil }
        let markup = xml[start.lowerBound..<end.upperBound]
        guard markup.contains("<field") || markup.contains("<bitfield") else { return [] }
        let reader = Reader(source)
        let parser = XMLParser(data: Data(markup.utf8))
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), reader.matches else { return nil }
        return reader.fields
    }

    private final class Reader: NSObject, XMLParserDelegate {
        private let bytes: [UInt8]
        private var cursor = 0
        private var text = ""
        private var field: [String: String]?
        var fields = [[String: Any]]()
        var matches: Bool { bytes[cursor...].allSatisfy { $0 == 10 } }

        init(_ source: String) { bytes = Array(source.utf8) }

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            guard field == nil else { parser.abortParsing(); return }
            consumeText(parser)
            if element == "break" {
                guard let indent = Int(attributes["indent"] ?? "0"),
                      indent >= 0, indent < bytes.count - cursor, bytes[cursor] == 10,
                      bytes[(cursor + 1)...].prefix(indent).allSatisfy({ $0 == 32 })
                else { parser.abortParsing(); return }
                cursor += 1 + indent
            } else if element == "field" || element == "bitfield" {
                field = attributes
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            consumeText(parser)
            field = nil
        }

        private func consumeText(_ parser: XMLParser) {
            guard !text.isEmpty else { return }
            defer { text = "" }
            // CodeXMLParse trims multi-byte text nodes, including pretty-print
            // indentation. A single space inside a syntax token is significant.
            let token = text.utf8.count > 1 ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
            guard !token.isEmpty, token != "\n" else { return }
            guard bytes[cursor...].starts(with: token.utf8) else { parser.abortParsing(); return }
            let start = cursor
            cursor += token.utf8.count
            guard let owner = field?["name"], !owner.isEmpty else { return }
            let raw = field?["off"] ?? ""
            let offset = raw.hasPrefix("0x") ? Int(raw.dropFirst(2), radix: 16) : Int(raw)
            fields.append(["owner": owner, "name": token, "start": start, "end": cursor, "offset": offset ?? -1])
        }
    }
}
