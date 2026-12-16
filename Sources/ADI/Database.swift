import Foundation
#if os(Linux)
import COpenSSL
#elseif os(Windows)
import CWindowsCrypto
#else
import CryptoKit
#endif

/// All platforms use the same digest for autosave names and local-variable
/// snapshots. Keep their byte representation independent of the provider.
func analysisDigest(_ data: Data) -> Data {
    #if os(Linux)
    var digest = [UInt8](repeating: 0, count: Int(SHA256_DIGEST_LENGTH))
    let success = data.withUnsafeBytes { bytes in
        SHA256(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &digest) != nil
    }
    precondition(success, "Unable to compute the analysis digest.")
    return Data(digest)
    #elseif os(Windows)
    var digest = [UInt8](repeating: 0, count: 32)
    let success = data.withUnsafeBytes { bytes in
        adi_sha256(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &digest)
    }
    precondition(success, "Unable to compute the analysis digest.")
    return Data(digest)
    #else
    return Data(SHA256.hash(data: data))
    #endif
}

/// Analysis edits are separate from the input. File identity prevents replaying
/// edits against a different binary built at the same path.
struct Database: Codable, Equatable {
    static let fileExtension = "adi"
    static let typeIdentifier = "dev.adi.analysis-database"
    static var supportDirectory: URL {
        #if os(Linux)
        if let dataHome = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], dataHome.hasPrefix("/") {
            return URL(fileURLWithPath: dataHome, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/share")
        #elseif os(Windows)
        let env = ExecutableSearch.windowsEnvironment(ProcessInfo.processInfo.environment)
        if let local = env["LOCALAPPDATA"], ExecutableSearch.isAbsolute(local) {
            return URL(fileURLWithPath: local, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: "AppData/Local")
        #else
        return .applicationSupportDirectory
        #endif
    }

    var path: String
    var size: Int
    var modified: Date
    var names: [UInt64: String] = [:]
    /// Optional so existing ADI and R2IDA documents decode unchanged.
    var stringNames: [UInt64: String]?
    var stackNames: [StackNameEdit]?
    var variableNames: [UInt64: [VariableNameEdit]]?
    var kunaEdits: [UInt64: [KunaEdit]]?
    var comments: [UInt64: String] = [:]
    var typeEdits: TypeEdits?
    var breakpoints: Set<UInt64>?

    mutating func setVariableNames(_ edits: [VariableNameEdit], at address: UInt64) {
        var names = variableNames ?? [:]
        names[address] = edits.isEmpty ? nil : edits
        variableNames = names.isEmpty ? nil : names
    }

    mutating func setKunaEdits(_ edits: [KunaEdit], at address: UInt64) {
        var saved = kunaEdits ?? [:]
        saved[address] = edits.isEmpty ? nil : edits
        kunaEdits = saved.isEmpty ? nil : saved
    }

    init(binary: URL) throws {
        let values = try binary.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
        guard values.isRegularFile == true, let date = values.contentModificationDate, let count = values.fileSize else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        path = binary.path
        size = count
        modified = date
    }

    func localURL(in support: URL, legacy: Bool = false) -> URL {
        let key = analysisDigest(Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        if legacy { return support.appending(path: "R2IDA/Databases/\(key).r2ida") }
        return support.appending(path: "ADI/Databases/\(key).\(Self.fileExtension)")
    }

    func matches(_ other: Self) -> Bool {
        path == other.path && size == other.size && modified == other.modified
    }

    func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    func saveLocal(in support: URL = Database.supportDirectory) throws {
        let url = localURL(in: support)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try save(to: url)
    }

    static func read(_ url: URL) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    static func load(_ input: URL) throws -> (URL, Self) {
        let result = try open(input)
        return (result.binary, result.edits)
    }

    /// Only an explicitly decoded database can be a destination for edits.
    /// Unrelated binaries can also have an .adi extension.
    private static func document(at input: URL) throws -> Self? {
        switch input.pathExtension.lowercased() {
        case "r2ida": return try read(input)
        case fileExtension:
            let file = try FileHandle(forReadingFrom: input)
            defer { try? file.close() }
            guard let header = try file.read(upToCount: 256),
                  header.first(where: { ![9, 10, 13, 32].contains($0) }) == 0x7b else { return nil }
            do { return try read(input) }
            catch is DecodingError { return nil }
        default: return nil
        }
    }

    static func open(_ input: URL, in support: URL = Database.supportDirectory) throws
        -> (binary: URL, edits: Self, documentURL: URL?) {
        let saved = try document(at: input)
        var binary = input
        if let saved {
            guard ExecutableSearch.isAbsolute(saved.path) else { throw CocoaError(.fileReadCorruptFile) }
            binary = URL(fileURLWithPath: saved.path)
        } else if input.pathExtension.lowercased() == "app", let executable = Bundle(url: input)?.executableURL {
            binary = executable
        }
        binary = binary.standardizedFileURL.resolvingSymlinksInPath()
        let fresh = try Database(binary: binary)
        if let saved {
            guard saved.matches(fresh) else { throw DatabaseError.changed }
            return (binary, saved, input)
        }
        // Read old autosaves in place. The first edit writes a new ADI copy.
        for url in [fresh.localURL(in: support), fresh.localURL(in: support, legacy: true)] {
            if let local = try? read(url), local.matches(fresh) {
                return (binary, local, nil)
            }
        }
        return (binary, fresh, nil)
    }
}

enum DatabaseError: LocalizedError {
    case changed
    var errorDescription: String? { "The original binary has changed since this database was saved. Open the binary directly to start a new analysis." }
}
