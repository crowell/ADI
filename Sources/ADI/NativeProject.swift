import Foundation

/// A binary radare2 project references its input through its file-backed maps.
/// Read just the map URIs here. Opening the RPRJ itself in r2 loses the binary
/// loader (sections, imports and symbols) and can select a zero-fill map.
struct NativeProject {
    static let fileExtension = "rprj"
    static let typeIdentifier = "org.radare.rprj"

    let data: Data
    let binary: URL

    static func matches(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == fileExtension
    }

    init(_ url: URL) throws {
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        let invalid = TypeIssue("Invalid or incomplete radare2 project.")
        func word(_ offset: Int) -> Int {
            bytes.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }
        }
        guard bytes.count >= 8, bytes.starts(with: "RPRJ".utf8) else { throw invalid }
        guard (5...6).contains(word(4)) else { throw TypeIssue("Unsupported radare2 project version.") }

        // Entries have a little-endian size (including header) and kind.
        // RPRJ_MAPS records contain a byte offset into RPRJ_STRS.
        var maps: Range<Int>?, strings: Range<Int>?
        var offset = 8
        while offset < bytes.count {
            guard bytes.count - offset >= 8 else { throw invalid }
            let size = word(offset)
            guard size >= 8, size <= bytes.count - offset else { throw invalid }
            let payload = offset + 8 ..< offset + size
            switch word(offset + 4) {
            case 0: maps = payload
            case 7: strings = payload
            default: break
            }
            offset += size
        }
        let mapSize = 44
        guard let maps, maps.count.isMultiple(of: mapSize), let strings, bytes[strings].last == 0 else { throw invalid }
        var files = Set<URL>()
        for record in stride(from: maps.lowerBound, to: maps.upperBound, by: mapSize) {
            let start = strings.lowerBound + word(record + 4)
            guard start < strings.upperBound, let end = bytes[start..<strings.upperBound].firstIndex(of: 0),
                  let path = String(bytes: bytes[start..<end], encoding: .utf8) else { throw invalid }
            if path.isEmpty || path.contains("://") { continue }
            let file = URL(fileURLWithPath: path, relativeTo: url.deletingLastPathComponent())
                .absoluteURL.standardizedFileURL.resolvingSymlinksInPath()
            files.insert(file)
        }
        guard files.count == 1, let file = files.first, file != url.resolvingSymlinksInPath() else {
            throw TypeIssue("Choose a radare2 project with one local binary.")
        }
        guard FileManager.default.isReadableFile(atPath: file.path) else {
            throw TypeIssue("Cannot find the project binary at \(file.path).")
        }
        binary = file
        data = bytes
    }
}

/// Keep display-only edits in a namespaced r2 type database key. Functions,
/// comments and breakpoints are always read from the live native analysis.
struct ProjectAnnotations: Codable {
    static let key = "adi.annotations.v1"
    let stringNames: [UInt64: String]?
    let variableNames: [UInt64: [VariableNameEdit]]?
    let kunaEdits: [UInt64: [KunaEdit]]?
    let stackNames: [StackNameEdit]?
    let typeEdits: TypeEdits?
    let renamed: Set<UInt64>
    let commented: Set<UInt64>

    init(_ edits: Database) {
        stringNames = edits.stringNames
        variableNames = edits.variableNames
        kunaEdits = edits.kunaEdits
        stackNames = edits.stackNames
        typeEdits = edits.typeEdits
        renamed = Set(edits.names.keys)
        commented = Set(edits.comments.keys)
    }
}
