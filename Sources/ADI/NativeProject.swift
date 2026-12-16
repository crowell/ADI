import Foundation

/// A binary radare2 project references its input through its file-backed maps.
/// Opening the RPRJ itself in r2 loses the binary
/// loader (sections, imports and symbols) and can select a zero-fill map.
struct NativeProject {
    static let fileExtension = "rprj"
    static let typeIdentifier = "org.radare.rprj"

    /// The copy supplied to r2 never contains executable breakpoint bindings.
    let sessionData: Data
    let binary: URL
    struct Actions {
        let command: Data?
        let condition: Data?
    }
    let actions: [UInt64: Actions]
    private let breakpointRows: [UInt64: Int]
    private let stringTable: Range<Int>

    static func matches(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == fileExtension
    }

    init(_ url: URL) throws {
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        let invalid = TypeIssue("Invalid or incomplete radare2 project.")
        func word(_ offset: Int) -> Int {
            bytes.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }
        }
        func long(_ offset: Int) -> UInt64 {
            bytes.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
        }
        guard bytes.count >= 8, bytes.starts(with: "RPRJ".utf8) else { throw invalid }
        guard (5...6).contains(word(4)) else { throw TypeIssue("Unsupported radare2 project version.") }

        // Entries have a little-endian size (including header) and kind.
        // RPRJ_MAPS records contain a byte offset into RPRJ_STRS.
        var maps: Range<Int>?, strings: Range<Int>?, modules: Range<Int>?, breakpoints: Range<Int>?
        var offset = 8
        while offset < bytes.count {
            guard bytes.count - offset >= 8 else { throw invalid }
            let size = word(offset)
            guard size >= 8, size <= bytes.count - offset else { throw invalid }
            let payload = offset + 8 ..< offset + size
            switch word(offset + 4) {
            case 0: guard maps == nil else { throw invalid }; maps = payload
            case 6: guard modules == nil else { throw invalid }; modules = payload
            case 7: guard strings == nil else { throw invalid }; strings = payload
            case 14: guard breakpoints == nil else { throw invalid }; breakpoints = payload
            default: break
            }
            offset += size
        }
        let mapSize = 44
        guard let maps, maps.count.isMultiple(of: mapSize), let strings, bytes[strings].last == 0 else { throw invalid }
        func stringBytes(_ index: Int) throws -> Data {
            let start = strings.lowerBound + index
            guard start < strings.upperBound, let end = bytes[start..<strings.upperBound].firstIndex(of: 0) else {
                throw invalid
            }
            return bytes[start..<end]
        }
        var files = Set<URL>()
        for record in stride(from: maps.lowerBound, to: maps.upperBound, by: mapSize) {
            guard let path = String(data: try stringBytes(word(record + 4)), encoding: .utf8) else { throw invalid }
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
        // RPRJ v6 stores breakpoints as a module index, a 64-bit delta and
        // ten 32-bit fields. The sandbox discards commands and conditions on
        // load. Keep those strings outside the session, keyed by address.
        var staged = bytes
        var rows = [UInt64: Int]()
        var saved = [UInt64: Actions]()
        let absent = Int(UInt32.max)
        if let breakpoints {
            let rowSize = 52, moduleSize = 44
            guard breakpoints.count.isMultiple(of: rowSize) else { throw invalid }
            for row in stride(from: breakpoints.lowerBound, to: breakpoints.upperBound, by: rowSize) {
                let module = word(row)
                var address = long(row + 4)
                if module != absent {
                    guard let modules, module < modules.count / moduleSize else { throw invalid }
                    let record = modules.lowerBound + module * moduleSize
                    let base = long(record + 24), end = long(record + 32)
                    guard end >= base, address <= end - base else { throw invalid }
                    address += base
                }
                guard rows.updateValue(row, forKey: address) == nil else { throw invalid }
                let command = word(row + 16), condition = word(row + 20)
                if command != absent || condition != absent {
                    saved[address] = Actions(command: command == absent ? nil : try stringBytes(command),
                                             condition: condition == absent ? nil : try stringBytes(condition))
                    staged.replaceSubrange(row + 16 ..< row + 24, with: repeatElement(UInt8.max, count: 8))
                }
            }
        }
        binary = file
        sessionData = staged
        actions = saved
        breakpointRows = rows
        stringTable = strings
    }

    /// Reattach opaque bytes only to the finished on-disk snapshot. String
    /// offsets in the original project are unrelated to the new table.
    func restoring(_ saved: [UInt64: Actions]) throws -> Data {
        guard !saved.isEmpty else { return sessionData }
        var output = sessionData
        var extra = Data()
        func put(_ value: Int, at offset: Int) throws {
            guard let word = UInt32(exactly: value) else { throw TypeIssue("The project string table is too large.") }
            withUnsafeBytes(of: word.littleEndian) { output.replaceSubrange(offset ..< offset + 4, with: $0) }
        }
        for (address, action) in saved {
            guard let row = breakpointRows[address] else {
                throw TypeIssue("Cannot preserve the breakpoint at \(address.r2Address).")
            }
            for (field, data) in [(16, action.command), (20, action.condition)] {
                guard let data else { continue }
                try put(stringTable.count + extra.count, at: row + field)
                extra.append(data)
                extra.append(0)
            }
        }
        try put(8 + stringTable.count + extra.count, at: stringTable.lowerBound - 8)
        output.insert(contentsOf: extra, at: stringTable.upperBound)
        return output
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
    let createdStackSlots: [UInt64: Set<Int>]?
    let renamed: Set<UInt64>
    let commented: Set<UInt64>

    init(_ edits: Database, createdStackSlots: [UInt64: Set<Int>] = [:]) {
        stringNames = edits.stringNames
        variableNames = edits.variableNames
        kunaEdits = edits.kunaEdits
        stackNames = edits.stackNames
        typeEdits = edits.typeEdits
        self.createdStackSlots = createdStackSlots.isEmpty ? nil : createdStackSlots
        renamed = Set(edits.names.keys)
        commented = Set(edits.comments.keys)
    }
}

extension ProjectAnnotations {
    // r2pipe reads commands into a 4 KiB buffer. Keep the original single
    // value for small documents. For larger ones the root key stores the
    // number of parts and the digest of the unencoded JSON.
    private static let partSize = 3_840
    private static let invalid = TypeIssue("Cannot read the ADI annotations in this project.")

    private static func manifest(_ value: String) throws -> (count: Int, digest: String)? {
        guard value.hasPrefix("parts.") else { return nil }
        let fields = value.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 3, let count = Int(fields[1]),
              (2 ... (128 * 1024 * 1024 / partSize)).contains(count), fields[2].count == 44 else { throw invalid }
        return (count, String(fields[2]))
    }

    static func read(using query: (String) throws -> String) throws -> ProjectAnnotations? {
        let root = try query("tk \(key)")
        guard !root.isEmpty else { return nil }
        let data: Data
        if let parts = try manifest(root) {
            var encoded = Data()
            for i in 0..<parts.count {
                let part = try query("tk \(key).\(i)")
                guard (1...partSize).contains(part.utf8.count),
                      i == parts.count - 1 || part.utf8.count == partSize else { throw invalid }
                encoded.append(contentsOf: part.utf8)
            }
            guard let decoded = Data(base64Encoded: encoded),
                  analysisDigest(decoded).base64EncodedString() == parts.digest else { throw invalid }
            data = decoded
        } else {
            guard let decoded = Data(base64Encoded: root) else { throw invalid }
            data = decoded
        }
        guard let result = try? JSONDecoder().decode(Self.self, from: data) else { throw invalid }
        return result
    }

    func write(using query: (String) throws -> String) throws {
        let key = Self.key, width = Self.partSize
        let oldCount = try Self.manifest(query("tk \(key)"))?.count ?? 0
        let json = try JSONEncoder().encode(self)
        let encoded = json.base64EncodedData()
        let count = encoded.count <= width ? 0 : (encoded.count + width - 1) / width
        let root = count == 0 ? String(decoding: encoded, as: UTF8.self)
                              : "parts.\(count).\(analysisDigest(json).base64EncodedString())"
        _ = try Self.manifest(root)
        func store(_ name: String, _ value: String) throws {
            _ = try query("tk \(name)=\(value)")
            guard try query("tk \(name)") == value else {
                throw TypeIssue("Could not store the ADI annotations in this project.")
            }
        }
        for i in 0..<count {
            let part = encoded[i * width ..< min(encoded.count, (i + 1) * width)]
            try store("\(key).\(i)", String(decoding: part, as: UTF8.self))
        }
        try store(key, root)
        if oldCount > count {
            for i in count..<oldCount { try store("\(key).\(i)", "") }
        }
    }
}
