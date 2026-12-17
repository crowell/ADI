import Foundation

struct AIConnection: Equatable, Sendable {
    var provider = ""
    var model = ""
    var baseURL = ""
    var agent = "pmai --acp"

    var isAgent: Bool { provider == "acp" }
    var title: String {
        if isAgent { return "ACP · \(agent)" }
        return model.isEmpty ? provider : "\(provider) · \(model)"
    }

    static func validProvider(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 64 && value.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0))
        }
    }

    func validate() throws {
        guard Self.validProvider(provider) else { throw TypeIssue("Choose an r2ai provider.") }
        if isAgent {
            guard !agent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw TypeIssue("Enter an ACP agent command.")
            }
        } else if !baseURL.isEmpty {
            guard let url = URLComponents(string: baseURL), ["http", "https"].contains(url.scheme?.lowercased()),
                  url.host?.isEmpty == false, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
                throw TypeIssue("Enter an HTTP or HTTPS API root without credentials or query parameters.")
            }
        }
        for value in isAgent ? [agent] : [model, baseURL] {
            guard value.rangeOfCharacter(from: .controlCharacters) == nil,
                  !value.hasPrefix("?"), !value.hasSuffix("\\"), value.utf8.count <= 1024 else {
                throw TypeIssue("Use a single line of up to 1024 bytes for each connection setting.")
            }
        }
    }
}

struct AISettings: Sendable {
    var connection: AIConnection
    var providers: [String]
    var supportsTools: Bool
}

enum AIKeyFile {
    static func save(_ value: String, for provider: String,
                     home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AIConnection.validProvider(provider), provider != "acp", !key.isEmpty,
              key.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw TypeIssue("Enter a single API key for the selected provider.")
        }
        let folder = home.appendingPathComponent(".config/r2ai", isDirectory: true)
        let file = folder.appendingPathComponent("apikeys.txt")
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let existing = manager.fileExists(atPath: file.path) ? try String(contentsOf: file, encoding: .utf8) : ""
        let names = [provider.lowercased(), provider.lowercased() + "_api_key"]
        var lines = existing.components(separatedBy: "\n").filter { line in
            guard let split = line.firstIndex(of: "=") else { return true }
            return !names.contains(line[..<split].trimmingCharacters(in: .whitespaces).lowercased())
        }
        lines.insert("\(provider)=\(key)", at: 0)
        let data = Data(lines.joined(separator: "\n").utf8)
        #if os(Windows)
        try data.write(to: file, options: .atomic)
        #else
        let temporary = folder.appendingPathComponent(UUID().uuidString)
        guard manager.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw TypeIssue("Could not create a private API keys file.")
        }
        defer { try? manager.removeItem(at: temporary) }
        let handle = try FileHandle(forWritingTo: temporary)
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(temporary.path, file.path) == 0 else { throw TypeIssue("Could not update apikeys.txt.") }
        #endif
    }
}

struct AITask: Decodable, Sendable {
    let id: Int
    let state: String
    let response: String?
    let output: String?
    let error: String?
    let pendingTool: String?
    let pendingToolArgs: String?
    let pendingToolSequence: UInt64?

    var result: String? {
        guard state == "complete" else { return nil }
        return R2AI.clean(response ?? output ?? "")
    }

    var failure: String? {
        switch state {
        case "error": return error ?? "r2ai failed. Check the provider settings."
        case "cancelled", "stopped": return "Request stopped."
        case "wait-input", "wait-frontend": return "This task needs an unsupported r2ai tool or input."
        case "complete" where result?.isEmpty == true: return "r2ai returned no response."
        default: return nil
        }
    }

    // -sy runs the plugin's original argument string. Require exactly one
    // unescaped command so both parsers agree on what the user is approving.
    var reviewCommand: String? {
        guard state == "wait-approve", pendingTool == "r2cmd",
              let args = pendingToolArgs, args.utf8.count <= 256,
              let match = args.wholeMatch(of: #/\s*\{\s*"command"\s*:\s*"([a-zA-Z0-9 @]+)"\s*\}\s*/#) else { return nil }
        let command = String(match.1)
        let parts = command.components(separatedBy: " @ ")
        if parts.count == 2 {
            let at = parts[1]
            guard at.hasPrefix("0x"), UInt64(at.dropFirst(2), radix: 16) != nil else { return nil }
        } else if parts.count != 1 { return nil }
        let query = parts[0]
        guard ["s", "aflc", "pd", "px"].contains(query) || (try? R2Engine.readOnlyCommand(query)) == query else { return nil }
        return command
    }
}

struct AIRequest: Sendable {
    let prompt: String
    let address: UInt64
    let attachFunction: Bool
    let tools: Bool
    let previous: Int?

    func command() throws -> String {
        let line: String
        if let previous {
            let encoded = Data(prompt.utf8).base64EncodedString()
            line = "r2ai -sc \(previous) \(encoded)"
        } else {
            let prefix = attachFunction ? "r2ai -d " : "r2ai "
            // Keep leading '-' and '?' from selecting plugin options.
            line = R2AI.literal(prefix + "Question: " + prompt) + " @ \(address)"
        }
        // The r2pipe command reader uses a 4096-byte line buffer. Never
        // allow a prompt to get split into a second command or reply frame.
        guard line.utf8.count < 4095 else { throw TypeIssue("The prompt is too long for r2pipe. Shorten it and try again.") }
        return line
    }
}

/// All calls run on the analysis engine's serial queue. Only the plugin's
/// workers wait for the model. The same r2pipe stays available to the views.
struct R2AI {
    let text: (String) throws -> String

    static func literal(_ input: String) -> String {
        var line = input.components(separatedBy: .controlCharacters).joined(separator: " ")
            .replacingOccurrences(of: "\"", with: "\\\"")
        if line.hasSuffix("\\") { line += " " }
        return "\"\(line)\""
    }

    static func clean(_ input: String) -> String {
        input.replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func set(_ name: String, _ value: String) throws {
        _ = try text(Self.literal("e r2ai.\(name)=\(value)"))
        guard try text("e r2ai.\(name)") == value else { throw TypeIssue("r2ai rejected the \(name) setting.") }
    }

    func configure() throws -> AISettings? {
        let help = try text("r2ai -s?")
        guard help.contains("r2ai -sj"), help.contains("r2ai -sc") else { return nil }
        try set("async", "true")
        try set("async.purge", "false")
        try set("auto.yolo", "false")
        try set("auto.query", "false")
        try set("history", "false")
        if help.contains("r2ai -sr") { try set("async.tools", "[]") }
        var providers = try text("e r2ai.api=?").split(whereSeparator: \.isNewline).map(String.init)
            .filter(AIConnection.validProvider)
        #if os(Windows)
        providers.removeAll { $0 == "acp" }
        #endif
        let connection = try AIConnection(provider: text("e r2ai.api"), model: text("e r2ai.model"),
                                          baseURL: text("e r2ai.baseurl"), agent: text("e r2ai.acp.command"))
        let tools = try !text("e r2ai.async.r2cmd").isEmpty && help.contains("r2ai -sy") && help.contains("r2ai -sn")
        return AISettings(connection: connection, providers: providers, supportsTools: tools)
    }

    func apply(_ connection: AIConnection) throws {
        try connection.validate()
        try set("api", connection.provider)
        if connection.isAgent {
            try set("acp.command", connection.agent)
        } else {
            try set("model", connection.model)
            try set("baseurl", connection.baseURL)
        }
    }

    func enqueue(_ line: String, connection: AIConnection, tools: Bool) throws -> Int {
        try apply(connection)
        if try !text("e r2ai.async.r2cmd").isEmpty { try set("async.r2cmd", tools ? "true" : "false") }
        guard try text("e r2ai.async") == "true", try text("e r2ai.auto.yolo") == "false" else {
            throw TypeIssue("Enable async r2ai with tool approval first.")
        }
        let reply = Self.clean(try text(line))
        guard let match = reply.firstMatch(of: #/\[async\]\s+task\s+(\d+)\s+queued/#),
              let id = Int(match.1), id > 0 else {
            throw TypeIssue(reply.isEmpty ? "r2ai did not queue the request. Check the connection settings." : reply)
        }
        return id
    }

    func tasks() throws -> [AITask] {
        struct Queue: Decodable { let tasks: [AITask] }
        let reply = try text("r2ai -sj")
        guard let start = reply.firstIndex(of: "{"), let end = reply.lastIndex(of: "}"), start < end,
              let queue = try? JSONDecoder.ai.decode(Queue.self, from: Data(reply[start...end].utf8)) else {
            throw TypeIssue("Could not read the r2ai task queue.")
        }
        return queue.tasks
    }

    func answer(_ task: AITask, approve: Bool, at address: UInt64) throws {
        guard task.id > 0, task.state == "wait-approve", let sequence = task.pendingToolSequence, sequence > 0,
              !approve || task.reviewCommand != nil else { throw TypeIssue("Invalid r2ai tool request.") }
        let action = approve ? "-sy" : "-sn"
        let result = try text("r2ai \(action) \(task.id) \(sequence) @ \(address)")
        let expected = approve ? "Approved" : "Declined"
        guard result.contains("\(expected) task \(task.id)") else { throw TypeIssue("The tool request is no longer pending.") }
    }

    static func code(_ output: String, backend: DecompilerBackend) throws -> DecompiledFunction {
        var source = clean(output)
        if source.hasPrefix("```"), source.hasSuffix("```"), let first = source.firstIndex(of: "\n") {
            source = String(source[first...].dropLast(3)).trimmingCharacters(in: .newlines)
        }
        guard !source.isEmpty, !["ERROR:", "Error:", "Usage:", "You need to install"].contains(where: source.hasPrefix) else {
            throw TypeIssue("No code from \(backend.title). Check the plugin’s provider and model settings.")
        }
        return DecompiledFunction(code: source, lineAddresses: [:])
    }
}

private extension JSONDecoder {
    static var ai: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}
