import Foundation

/// A job may run an inferred pass and a typed pass. Cancellation and document
/// close can interrupt either pass while the serial engine queue drains stdout.
final class KunaJob: @unchecked Sendable {
    private var active: Process?
    private let lock = NSLock()
    private var cancelled = false

    static func locate(in environment: [String: String],
                       home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        #if os(Windows)
        let environment = ExecutableSearch.windowsEnvironment(environment)
        let name = "kuna.exe"
        #else
        let name = "kuna"
        #endif
        if let path = environment["ADI_KUNA"], !path.isEmpty {
            return ExecutableSearch.executable(path) ? URL(fileURLWithPath: path) : nil
        }
        var fallback = [home.appending(path: ".local/bin").path]
        #if os(macOS)
        fallback += ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
        #elseif os(Linux)
        fallback += ["/usr/local/bin", "/usr/bin", "/bin"]
        #endif
        return ExecutableSearch.find([name], in: environment, fallback: fallback)
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            if let active, active.isRunning { active.terminate() }
        }
    }

    func run(executable: URL, binary: URL, address: UInt64, names: [UInt64: String],
             declarations: [LocalDeclaration], assertions: [String] = [],
             inferredTargets: [TypeTarget] = [], typeNames: [String: String] = [:]) throws -> DecompiledFunction {
        let process = Process()
        let output = Pipe()
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            process.executableURL = executable
            process.currentDirectoryURL = executable.deletingLastPathComponent()
            process.arguments = ["decompile", binary.path, address.r2Address, "--json", "--tokens",
                                 "--language", "c", "--max-fn-seconds", "60"] + assertions.flatMap { ["--assert", $0] }
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() }
            catch { throw KunaError("Could not launch Kuna. \(error.localizedDescription)") }
            active = process
        }
        var data = Data()
        while true {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            guard data.count + chunk.count <= 32 * 1024 * 1024 else {
                cancel()
                throw KunaError("Kuna’s response exceeded 32 MiB. Choose a smaller function.")
            }
            data.append(chunk)
        }
        process.waitUntilExit()
        guard !lock.withLock({ cancelled }) else { throw CancellationError() }
        return try KunaOutput.decode(data, at: address, names: names, status: process.terminationStatus,
                                     declarations: declarations, assertionCount: assertions.count,
                                     inferredTargets: inferredTargets, typeNames: typeNames)
    }
}

private struct KunaError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct KunaOutput: Decodable {
    private struct Mapping: Decodable {
        let line_number: Int
        let addresses: [UInt64]
    }

    private struct Token: Decodable {
        let text: String
        let kind: String
        let decl: String?
        let address: UInt64?
        let function: UInt64?
        let variable: Int?
        let type: String?
    }

    private struct Variable: Decodable {
        let type: String?
        let arg_index: Int?
        let stack_offset: Int?
        let addresses: [UInt64]?
    }

    private struct Assertion: Decodable {
        let status: String
        let detail: String?
    }

    private struct Function: Decodable {
        let address: UInt64
        let error: String?
        let code: String?
        let line_mappings: [Mapping]?
        let tokens: [Token]?
        let variables: [Variable]?
    }

    private let error: String?
    private let functions: [Function]?
    private let assertions: [Assertion]?

    static func decode(_ data: Data, at address: UInt64, names: [UInt64: String] = [:],
                       status: Int32 = 0, declarations: [LocalDeclaration] = [],
                       assertionCount: Int = 0, inferredTargets: [TypeTarget] = [],
                       typeNames: [String: String] = [:]) throws -> DecompiledFunction {
        guard let response = try? JSONDecoder().decode(Self.self, from: data) else {
            throw KunaError("Kuna returned invalid output (exit \(status)). Use a Kuna CLI with --json and --tokens support.")
        }
        // A refused type can return exit status 0 and unchanged C. Never
        // persist an edit just because the subprocess exited successfully.
        if let issue = response.assertions?.first(where: { $0.status != "applied" }) {
            throw TypeIssue("Kuna declined the edit. " + (issue.detail ?? issue.status))
        }
        if let error = response.error { throw KunaError("Kuna: \(error)") }
        guard assertionCount == (response.assertions?.count ?? 0) else {
            throw TypeIssue("Kuna did not confirm all type assignments.")
        }
        guard let function = response.functions?.first(where: { $0.address == address }) else {
            throw KunaError("Kuna did not return the requested function at \(address.r2Address).")
        }
        if let error = function.error { throw KunaError("Kuna: \(error)") }
        guard status == 0, let code = function.code, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw KunaError("Kuna could not decompile \(address.r2Address) (exit \(status)).")
        }

        var result = DecompiledFunction(code: code, lineAddresses: [:])
        let lineCount = code.utf8.reduce(1) { $1 == 10 ? $0 + 1 : $0 }
        for mapping in function.line_mappings ?? [] where (1...lineCount).contains(mapping.line_number) {
            result.lineAddresses[mapping.line_number - 1] = mapping.addresses.first
        }
        if result.lineAddresses[0] == nil { result.lineAddresses[0] = address }
        guard let tokens = function.tokens,
              tokens.lazy.flatMap({ $0.text.utf8 }).elementsEqual(code.utf8) else { return result }

        var source = ""
        var row = 0, column = 0
        var variables = [(token: Token, row: Int, column: Int)]()
        var fields = [VariableReference]()
        var owners = [VariableReference: String]()
        var types = [String: String]()
        var declaredType: String?
        var argument = 0
        let records = function.variables ?? []
        // When Kuna omits use sites, bind to the unmodified function on both
        // passes. Applying a type changes the text of the second pass.
        func publicType(_ value: String) -> String { KunaRecordPlan.translate(value, names: typeNames) }
        lazy var fallback = analysisDigest(Data(("code:" + publicType(code)).utf8))
        var inferredDigests = [String: Data]()
        for target in inferredTargets {
            if case .temporary(let name, let digest) = target.kuna { inferredDigests[name] = digest }
        }
        for token in tokens {
            var text = token.kind == "type" ? publicType(token.text) : token.text
            if !text.isEmpty, !text.contains(where: \.isNewline) {
                switch token.kind {
                case "function":
                    // 'address' is the instruction, 'function' is the callee.
                    if let target = token.function, let renamed = names[target] { text = renamed }
                    let ref = VariableReference(name: text, line: row, column: column, address: token.function,
                                                access: token.decl == "function" ? .declaration : .read)
                    result.functionReferences[row, default: []].append(ref)
                case "variable", "parameter":
                    variables.append((token, row, column))
                    if token.decl == "param" || token.decl == "local" {
                        let record = token.variable.flatMap { records.indices.contains($0) ? records[$0] : nil }
                        let type = declaredType ?? record?.type.map(publicType) ?? "Inferred"
                        types[text] = type
                        declaredType = nil
                        let storage: TypeTarget.Storage
                        let identity: KunaIdentity
                        if token.decl == "param" {
                            // Generated argument tokens such as a0 can have no
                            // index even though the variable table says param_1.
                            let index = record?.arg_index ?? argument
                            argument += 1
                            identity = .parameter(index)
                            storage = .parameter(index)
                        } else if let offset = record?.stack_offset {
                            identity = .stack(offset)
                            storage = .stack(offset)
                        } else {
                            identity = .local(text, addresses: record?.addresses ?? [],
                                              fallback: inferredDigests[text] ?? fallback)
                            storage = .temporary
                        }
                        result.kunaTargets.append(TypeTarget(name: text, type: type, storage: storage, kuna: identity))
                    }
                case "type":
                    if token.decl == "param" || token.decl == "local" {
                        declaredType = token.type.map(publicType) ?? text
                    }
                case "field":
                    let field = VariableReference(name: text, line: row, column: column,
                                                  address: token.address ?? result.lineAddresses[row], access: .read)
                    fields.append(field)
                    owners[field] = token.type.map(publicType)
                default: break
                }
                if result.lineAddresses[row] == nil { result.lineAddresses[row] = token.address }
            }
            source += text
            for unit in text.utf16 {
                if unit == 10 {
                    row += 1
                    column = 0
                } else { column += 1 }
            }
        }
        result.code = source
        let lines = source.components(separatedBy: "\n")
        for (token, line, column) in variables {
            let name = token.text
            let range = NSRange(location: column, length: name.utf16.count)
            guard lines.indices.contains(line), let span = Range(range, in: lines[line]) else { continue }
            let access = VariableReference.access(after: lines[line][span.upperBound...],
                                                  before: lines[line][..<span.lowerBound], declaration: token.decl != nil)
            let ref = VariableReference(name: name, line: line, column: column,
                                        address: token.address ?? result.lineAddresses[line], access: access)
            result.variables.insert(name)
            result.references[name, default: []].append(ref)
        }
        let nameCounts = Dictionary(grouping: result.kunaTargets, by: \.name)
        let locationCounts = Dictionary(grouping: result.kunaTargets, by: \.kuna)
        result.kunaTargets.removeAll {
            nameCounts[$0.name]?.count != 1 || locationCounts[$0.kuna]?.count != 1
        }
        for (name, targets) in nameCounts where targets.count > 1 { types[name] = nil }
        result.indexKunaMembers(fields, types: types, declarations: declarations, owners: owners)
        return result
    }
}
