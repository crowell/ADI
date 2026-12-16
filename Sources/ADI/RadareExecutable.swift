import Foundation

enum RadareExecutable {
    /// A desktop launcher may not inherit the user's shell PATH. Prefer the
    /// selected installation before checking common install locations.
    static func locate(in environment: [String: String],
                       home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> URL {
        let files = FileManager.default
        func executable(_ path: String) -> Bool {
            var directory: ObjCBool = false
            return path.hasPrefix("/") && files.fileExists(atPath: path, isDirectory: &directory)
                && !directory.boolValue && files.isExecutableFile(atPath: path)
        }
        if let explicit = environment["ADI_R2"], !explicit.isEmpty {
            guard executable(explicit) else {
                throw ConfigurationError("Set ADI_R2 to the absolute path of an executable radare2 binary.")
            }
            return URL(fileURLWithPath: explicit)
        }
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        #if os(Linux)
        let fallback = [home.appending(path: ".local/bin").path, "/usr/local/bin", "/usr/bin", "/bin"]
        #else
        let fallback = [home.appending(path: ".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
        #endif
        for directory in path + fallback where directory.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: directory).appendingPathComponent("r2")
            if executable(candidate.path) { return candidate }
        }
        throw ConfigurationError("Cannot find radare2. Install r2, add it to PATH or set ADI_R2 to its absolute path.")
    }

    private struct ConfigurationError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
