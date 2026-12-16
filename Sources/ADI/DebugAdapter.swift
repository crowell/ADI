import Foundation

typealias DAPObject = [String: Any]

struct DebugError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// DAP uses a byte count, independent of the encoding or line breaks in the JSON payload.
struct DAPReader {
    private var buffer = Data()
    private static let separator = Data("\r\n\r\n".utf8)

    mutating func append(_ chunk: Data) throws -> [DAPObject] {
        buffer.append(chunk)
        var messages = [DAPObject]()
        while let boundary = buffer.range(of: Self.separator) {
            let headers = String(decoding: buffer[..<boundary.lowerBound], as: UTF8.self)
            let length = headers.split(whereSeparator: \.isNewline).first { $0.lowercased().hasPrefix("content-length:") }
            guard let length, let count = Int(length.dropFirst(15).trimmingCharacters(in: .whitespaces)),
                  (1...16_777_216).contains(count) else {
                throw DebugError("Invalid LLDB message length.")
            }
            guard buffer.endIndex - boundary.upperBound >= count else { return messages }
            let end = boundary.upperBound + count
            guard let object = try JSONSerialization.jsonObject(with: buffer[boundary.upperBound..<end]) as? DAPObject else {
                throw DebugError("Invalid LLDB response.")
            }
            messages.append(object)
            buffer.removeSubrange(..<end)
        }
        if buffer.count > 8_192 { throw DebugError("Invalid LLDB message header.") }
        return messages
    }
}

/// Private stdin/stdout connection to one LLDB debug adapter. No network listener or shell.
@MainActor
final class DebugAdapter {
    var onEvent: ((String, DAPObject) -> Void)?
    var onFailure: ((String) -> Void)?

    private struct Pending {
        let completion: CheckedContinuation<DAPObject, Error>
        let timeout: DispatchWorkItem
    }
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let sender = DispatchQueue(label: "ADI.LLDB.writer")
    private var pending = [Int: Pending]()
    private var sequence = 0
    private var closed = false

    init() {
        #if os(Windows)
        let environment = ExecutableSearch.windowsEnvironment(ProcessInfo.processInfo.environment)
        if let adapter = ExecutableSearch.find(["lldb-dap.exe"], in: environment) {
            process.executableURL = adapter
            process.currentDirectoryURL = adapter.deletingLastPathComponent()
        }
        process.arguments = []
        #else
        #if os(Linux)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        #else
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        #endif
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.arguments = ["lldb-dap"]
        #endif
        process.arguments?.append(contentsOf: [
            "--repl-mode", "variable",
            "--pre-init-command", "settings set target.load-script-from-symbol-file false",
            "--pre-init-command", "settings set target.load-cwd-lldbinit false"
        ])
        #if os(Linux)
        // Some LLDB versions default to changing the process personality even
        // with disableASLR=false in launch. Leave ASLR enabled in containers.
        process.arguments?.append(contentsOf: ["--pre-init-command", "settings set target.disable-aslr false"])
        #endif
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        input.preventBrokenPipeSignal()
    }

    func start() {
        sender.async { [weak self, process, output] in
            do {
                guard process.executableURL != nil else { throw DebugError("Add lldb-dap.exe to PATH.") }
                try process.run()
            } catch {
                DispatchQueue.main.async { [weak self] in self?.failed(error.localizedDescription) }
                return
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var reader = DAPReader()
                do {
                    while true {
                        let data = output.fileHandleForReading.availableData
                        if data.isEmpty { break }
                        for message in try reader.append(data) {
                            DispatchQueue.main.async { [weak self] in self?.receive(message) }
                        }
                    }
                    DispatchQueue.main.async { [weak self] in
                        self?.failed("The LLDB adapter closed. Verify that lldb-dap is installed.")
                    }
                } catch {
                    DispatchQueue.main.async { [weak self] in self?.failed(error.localizedDescription) }
                }
            }
        }
    }

    func request(_ command: String, _ arguments: DAPObject = [:]) async throws -> DAPObject {
        guard !closed else { throw CancellationError() }
        sequence += 1
        let id = sequence
        let payload = try JSONSerialization.data(withJSONObject: [
            "seq": id, "type": "request", "command": command, "arguments": arguments
        ] as DAPObject)
        let data = Data("Content-Length: \(payload.count)\r\n\r\n".utf8) + payload
        return try await withCheckedThrowingContinuation { completion in
            let timeout = DispatchWorkItem { [weak self] in
                self?.pending.removeValue(forKey: id)?.completion.resume(throwing: DebugError("LLDB timed out during \(command)."))
            }
            pending[id] = Pending(completion: completion, timeout: timeout)
            DispatchQueue.main.asyncAfter(deadline: .now() + (command == "disconnect" ? 2 : 30), execute: timeout)
            sender.async { [input, weak self] in
                do { try input.fileHandleForWriting.write(contentsOf: data) }
                catch { DispatchQueue.main.async { [weak self] in self?.failed(error.localizedDescription) } }
            }
        }
    }

    private func receive(_ message: DAPObject) {
        guard !closed else { return }
        let body = message["body"] as? DAPObject ?? [:]
        if let event = message["event"] as? String {
            onEvent?(event, body)
            return
        }
        guard let id = message["request_seq"] as? Int, let item = pending.removeValue(forKey: id) else { return }
        item.timeout.cancel()
        if message["success"] as? Bool == true { item.completion.resume(returning: body) }
        else {
            let detail = (body["error"] as? DAPObject)?["format"] as? String
            let message = detail ?? message["message"] as? String ?? "LLDB could not complete the request."
            item.completion.resume(throwing: DebugError(message))
        }
    }

    private func failed(_ reason: String) {
        guard !closed else { return }
        close()
        onFailure?(reason)
    }

    func disconnect() async {
        onEvent = nil
        onFailure = nil
        _ = try? await request("disconnect", ["terminateDebuggee": true])
        close()
    }

    private func close() {
        guard !closed else { return }
        closed = true
        for item in pending.values {
            item.timeout.cancel()
            item.completion.resume(throwing: CancellationError())
        }
        pending.removeAll()
        sender.async { [process, input] in
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }
    }
}
