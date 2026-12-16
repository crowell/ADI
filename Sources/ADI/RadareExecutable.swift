import Foundation

/// Search only fully qualified directories. In particular, never fall back to
/// a program alongside a document opened from an untrusted working directory.
enum ExecutableSearch {
    static func isAbsolute(_ path: String) -> Bool {
        #if os(Windows)
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        if normalized.hasPrefix("//") {
            let components = normalized.dropFirst(2).split(separator: "/")
            return components.count >= 2 && components[0] != "."
        }
        guard let drive = normalized.first, drive.isASCII, drive.isLetter else { return false }
        return normalized.dropFirst().hasPrefix(":/")
        #else
        return path.hasPrefix("/")
        #endif
    }

    static func executable(_ path: String) -> Bool {
        var directory: ObjCBool = false
        let files = FileManager.default
        return isAbsolute(path) && files.fileExists(atPath: path, isDirectory: &directory)
            && !directory.boolValue && files.isExecutableFile(atPath: path)
    }

    static func find(_ names: [String], in environment: [String: String], fallback: [String] = []) -> URL? {
        #if os(Windows)
        let path = (environment["PATH"] ?? "").split(separator: ";").map { entry -> String in
            if entry.first == "\"", entry.last == "\"" { return String(entry.dropFirst().dropLast()) }
            return String(entry)
        }
        #else
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        #endif
        for directory in path + fallback where isAbsolute(directory) {
            let root = URL(fileURLWithPath: directory, isDirectory: true)
            for name in names {
                let candidate = root.appendingPathComponent(name)
                if executable(candidate.path) { return candidate }
            }
        }
        return nil
    }

    #if os(Windows)
    static func windowsEnvironment(_ values: [String: String]) -> [String: String] {
        Dictionary(values.map { ($0.key.uppercased(), $0.value) }, uniquingKeysWith: { _, last in last })
    }
    #endif
}

enum RadareExecutable {
    /// A desktop launcher may not inherit the user's shell PATH. Prefer the
    /// selected installation before checking common install locations.
    static func locate(in environment: [String: String],
                       home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> URL {
        #if os(Windows)
        let environment = ExecutableSearch.windowsEnvironment(environment)
        #endif
        if let explicit = environment["ADI_R2"], !explicit.isEmpty {
            guard ExecutableSearch.executable(explicit) else {
                throw ConfigurationError("Set ADI_R2 to the absolute path of an executable radare2 binary.")
            }
            return URL(fileURLWithPath: explicit)
        }
        var fallback = [home.appending(path: ".local/bin").path]
        #if os(Windows)
        let names = ["r2.exe", "radare2.exe"]
        if let programFiles = environment["PROGRAMFILES"], ExecutableSearch.isAbsolute(programFiles) {
            let root = URL(fileURLWithPath: programFiles).appendingPathComponent("radare2")
            fallback += [root.appendingPathComponent("bin").path, root.path]
        }
        #else
        let names = ["r2"]
        #if os(Linux)
        fallback += ["/usr/local/bin", "/usr/bin", "/bin"]
        #else
        fallback += ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
        #endif
        #endif
        if let candidate = ExecutableSearch.find(names, in: environment, fallback: fallback) { return candidate }
        throw ConfigurationError("Cannot find radare2. Install r2, add it to PATH or set ADI_R2 to its absolute path.")
    }

    private struct ConfigurationError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
