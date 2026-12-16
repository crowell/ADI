import Foundation
import Observation

enum DebugPhase: String {
    case idle, launching, running, paused, stopping, exited, failed
}

struct DebugThread: Identifiable, Equatable {
    let id: Int
    let name: String
}

struct DebugFrame: Identifiable, Equatable {
    let id: Int
    let name: String
    let location: String
    let address: UInt64?
    let runtimeAddress: UInt64?
}

struct DebugValue: Identifiable, Equatable {
    let name: String
    let value: String
    let type: String
    var id: String { name }
}

/// An explicitly launched local process. All UI state and callbacks stay on the main actor.
@MainActor @Observable
final class DebugSession {
    private(set) var phase = DebugPhase.idle
    private(set) var reason = ""
    private(set) var processID: Int?
    private(set) var pc: UInt64?
    private(set) var runtimePC: UInt64?
    private(set) var registers = [DebugValue]()
    private(set) var changedRegisters = Set<String>()
    private(set) var locals = [DebugValue]()
    private(set) var threads = [DebugThread]()
    private(set) var frames = [DebugFrame]()
    private(set) var selectedThread: Int?
    private(set) var selectedFrame: Int?
    private(set) var verifiedBreakpoints = Set<UInt64>()

    var active: Bool { phase == .launching || phase == .running || phase == .paused || phase == .stopping }
    var breakpoints = Set<UInt64>() {
        didSet {
            guard oldValue != breakpoints, phase == .paused || phase == .running, let adapter else { return }
            Task { [weak self] in
                guard let self, self.adapter === adapter else { return }
                do { try await self.installBreakpoints(on: adapter) }
                catch { if self.adapter === adapter { self.onOutput?("Breakpoint error: " + error.localizedDescription) } }
            }
        }
    }
    var onOutput: ((String) -> Void)?
    var onStop: ((UInt64?) -> Void)?

    @ObservationIgnored private var adapter: DebugAdapter?
    @ObservationIgnored private var entryBreakpoint: UInt64?
    @ObservationIgnored private var cursorBreakpoint: UInt64?
    @ObservationIgnored private var revision = 0
    private var runtimeBase: UInt64?
    private var imageBase: UInt64?
    private var mappings = [ClosedRange<UInt64>]()

    func staticAddress(for runtime: UInt64) -> UInt64? {
        guard let runtimeBase, let imageBase, runtime >= runtimeBase else { return nil }
        let (address, overflow) = imageBase.addingReportingOverflow(runtime - runtimeBase)
        return !overflow && mappings.contains(where: { $0.contains(address) }) ? address : nil
    }

    func runtimeAddress(for address: UInt64) -> UInt64? {
        guard let runtimeBase, let imageBase, address >= imageBase,
              mappings.contains(where: { $0.contains(address) }) else { return nil }
        let (target, overflow) = runtimeBase.addingReportingOverflow(address - imageBase)
        return overflow ? nil : target
    }

    func launch(_ binary: URL, info: BinaryInfo, arguments: [String] = [], workingDirectory: URL? = nil) {
        guard !active else { return }
        clearSnapshot()
        let target = binary.standardizedFileURL.resolvingSymlinksInPath()
        #if os(Linux)
        let nativeFormat = "ELF"
        #elseif os(Windows)
        let nativeFormat = "PE"
        #else
        let nativeFormat = "Mach-O"
        #endif
        guard target.isFileURL, info.format == nativeFormat, info.mapping(at: info.entry) != nil,
              FileManager.default.isExecutableFile(atPath: target.path),
              (try? target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            fail("Select a local executable \(nativeFormat) with a mapped entry point.")
            return
        }
        let directory = workingDirectory ?? target.deletingLastPathComponent()
        guard directory.isFileURL, (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            fail("Select an existing local working directory.")
            return
        }
        let connection = DebugAdapter()
        adapter = connection
        phase = .launching
        reason = "Starting \(target.lastPathComponent)"
        // LLDB's module base corresponds to the image header. ELF's first
        // executable segment can begin several pages after it.
        #if os(Linux) || os(Windows)
        imageBase = info.imageBase ?? info.mappings.first?.lowerBound
        #else
        let text = info.sections.first { $0.name.contains(".__TEXT.") }?.address ?? info.entry
        imageBase = info.mapping(at: text)?.lowerBound ?? info.mapping(at: info.entry)?.lowerBound ?? info.entry
        #endif
        mappings = info.mappings
        entryBreakpoint = info.entry
        connection.onEvent = { [weak self, weak connection] event, body in
            guard let self, let connection, self.adapter === connection else { return }
            self.event(event, body, from: connection)
        }
        connection.onFailure = { [weak self, weak connection] message in
            guard let self, let connection, self.adapter === connection else { return }
            self.fail(message)
        }
        connection.start()
        Task {
            do {
                let capabilities = try await connection.request("initialize", [
                    "clientID": "adi", "adapterID": "lldb", "linesStartAt1": true, "columnsStartAt1": true,
                    "supportsVariableType": true, "supportsMemoryReferences": true, "pathFormat": "path"
                ])
                guard adapter === connection else { return }
                guard capabilities["supportsInstructionBreakpoints"] as? Bool == true else {
                    throw DebugError("This LLDB adapter does not support instruction breakpoints.")
                }
                // LLDB suspends at the loader until configurationDone. Resolve the
                // actual load address and install an entry breakpoint before resuming.
                _ = try await connection.request("launch", [
                    "program": target.path, "cwd": directory.path, "args": arguments,
                    "stopOnEntry": false, "disableASLR": false, "disableSTDIO": false
                ])
                guard adapter === connection else { return }
                let modules = try await connection.request("modules").rows("modules")
                guard adapter === connection else { return }
                let module = modules.first { row in
                    guard let path = row["path"] as? String else { return false }
                    let resolved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
                    #if os(Windows)
                    return resolved.caseInsensitiveCompare(target.path) == .orderedSame
                    #else
                    return resolved == target.path
                    #endif
                }
                guard let base = module?.addressValue("addressRange") else {
                    throw DebugError("LLDB could not resolve the executable’s load address.")
                }
                runtimeBase = base
                var configured: Set<UInt64>
                repeat {
                    configured = breakpoints
                    try await installBreakpoints(on: connection)
                } while configured != breakpoints
                guard adapter === connection else { return }
                phase = .running
                reason = "Running to entry"
                _ = try await connection.request("configurationDone")
            } catch {
                if adapter === connection { fail(error.localizedDescription) }
            }
        }
    }

    func toggleBreakpoint(_ address: UInt64) {
        if breakpoints.contains(address) { breakpoints.remove(address) }
        else { breakpoints.insert(address) }
    }

    private func installBreakpoints(on connection: DebugAdapter) async throws {
        var requested = breakpoints
        if let entryBreakpoint { requested.insert(entryBreakpoint) }
        if let cursorBreakpoint { requested.insert(cursorBreakpoint) }
        let pairs = requested.sorted().compactMap { address in
            runtimeAddress(for: address).map { (address, $0) }
        }
        let specs = pairs.map { ["instructionReference": $0.1.r2Address] }
        let result = try await connection.request("setInstructionBreakpoints", ["breakpoints": specs])
        guard adapter === connection else { throw CancellationError() }
        let verified = Set(zip(pairs, result.rows("breakpoints")).compactMap { pair, row in
            row["verified"] as? Bool == true ? pair.0 : nil
        })
        if let entryBreakpoint, !verified.contains(entryBreakpoint) {
            throw DebugError("LLDB could not set a breakpoint at the program entry point.")
        }
        if let cursorBreakpoint, !verified.contains(cursorBreakpoint) {
            throw DebugError("LLDB could not set a temporary breakpoint at the cursor.")
        }
        verifiedBreakpoints = verified.intersection(breakpoints)
        for unavailable in requested.subtracting(verified) {
            onOutput?("Unresolved breakpoint at \(unavailable.r2Address).")
        }
    }

    func resume() { execute("continue") }
    func stepInto() { execute("stepIn") }
    func stepOver() { execute("next") }
    func stepOut() { execute("stepOut") }

    func runTo(_ address: UInt64) {
        guard phase == .paused, runtimeAddress(for: address) != nil else { return }
        execute("continue", until: address)
    }

    private func execute(_ command: String, until address: UInt64? = nil) {
        guard phase == .paused, let adapter, let thread = selectedThread else { return }
        phase = .running
        reason = "Running"
        revision += 1
        let token = revision
        Task {
            do {
                guard self.adapter === adapter, token == revision else { return }
                if let address {
                    cursorBreakpoint = address
                    try await installBreakpoints(on: adapter)
                    guard self.adapter === adapter, token == revision else { return }
                }
                var args: DAPObject = ["threadId": thread]
                if command != "continue" { args["granularity"] = "instruction" }
                _ = try await adapter.request(command, args)
            } catch {
                guard self.adapter === adapter, token == revision else { return }
                if cursorBreakpoint != nil {
                    cursorBreakpoint = nil
                    try? await installBreakpoints(on: adapter)
                    guard self.adapter === adapter, token == revision else { return }
                }
                phase = .paused
                reason = error.localizedDescription
                onOutput?(reason)
            }
        }
    }

    func pause() {
        guard phase == .running, let adapter else { return }
        Task {
            do {
                var id = selectedThread
                if id == nil {
                    let available = try await adapter.request("threads").rows("threads")
                    id = available.first?["id"] as? Int
                }
                guard self.adapter === adapter, phase == .running, let id else { return }
                _ = try await adapter.request("pause", ["threadId": id])
            } catch {
                if self.adapter === adapter { onOutput?(error.localizedDescription) }
            }
        }
    }

    func stop() {
        guard let adapter else { return }
        phase = .stopping
        reason = "Stopping"
        self.adapter = nil
        clearSnapshot()
        let token = revision
        Task {
            await adapter.disconnect()
            if token == revision, phase == .stopping { phase = .exited; reason = "Stopped" }
        }
    }

    func reset() {
        stop()
        phase = .idle
        reason = ""
        breakpoints.removeAll()
    }

    private func clearSnapshot() {
        revision += 1
        processID = nil
        pc = nil
        runtimePC = nil
        runtimeBase = nil
        imageBase = nil
        mappings.removeAll()
        registers.removeAll()
        locals.removeAll()
        changedRegisters.removeAll()
        threads.removeAll()
        frames.removeAll()
        selectedFrame = nil
        selectedThread = nil
        verifiedBreakpoints.removeAll()
        entryBreakpoint = nil
        cursorBreakpoint = nil
    }

    private func finish(_ result: DebugPhase, _ message: String) {
        let current = adapter
        adapter = nil
        clearSnapshot()
        phase = result
        reason = message
        if let current { Task { await current.disconnect() } }
    }

    private func fail(_ message: String) {
        finish(.failed, message)
        onOutput?("Debugger: " + message)
    }

    private func event(_ event: String, _ body: DAPObject, from connection: DebugAdapter) {
        switch event {
        case "process":
            processID = body["systemProcessId"] as? Int
        case "output":
            guard let text = body["output"] as? String,
                  !text.hasPrefix("Running preInitCommands:"), !text.hasPrefix("(lldb) settings set target.") else { return }
            onOutput?(text.trimmingCharacters(in: .newlines))
        case "stopped":
            reason = body["description"] as? String ?? body["reason"] as? String ?? "Paused"
            inspect(connection, thread: body["threadId"] as? Int)
        case "exited":
            let code = body["exitCode"] as? Int
            finish(.exited, code.map { "Exited with code \($0)" } ?? "Exited")
        case "terminated":
            finish(.exited, "Terminated")
        default: break
        }
    }

    func selectThread(_ id: Int) {
        guard phase == .paused, let adapter, threads.contains(where: { $0.id == id }) else { return }
        inspect(adapter, thread: id)
    }

    func selectFrame(_ id: Int) {
        guard phase == .paused, let adapter, frames.contains(where: { $0.id == id }) else { return }
        inspect(adapter, thread: selectedThread, frame: id)
    }

    private func inspect(_ connection: DebugAdapter, thread: Int?, frame: Int? = nil) {
        revision += 1
        let token = revision
        Task {
            do {
                let all = try await connection.request("threads").rows("threads").compactMap { row -> DebugThread? in
                    guard let id = row["id"] as? Int else { return nil }
                    return DebugThread(id: id, name: row["name"] as? String ?? "Thread \(id)")
                }
                guard token == revision else { return }
                guard let selected = all.first(where: { $0.id == thread }) ?? all.first else {
                    throw DebugError("No threads available at this stop.")
                }
                let trace = try await connection.request("stackTrace", ["threadId": selected.id, "levels": 100])
                guard token == revision else { return }
                let stack = trace.rows("stackFrames").compactMap { row -> DebugFrame? in
                    guard let id = row["id"] as? Int else { return nil }
                    let location = (row["source"] as? DAPObject)?["name"] as? String ?? ""
                    let line = row["line"] as? Int ?? 0
                    let runtime = row.addressValue("instructionPointerReference")
                    return DebugFrame(id: id, name: row["name"] as? String ?? "?", location: location +
                        (line > 0 && !location.isEmpty ? ":\(line)" : ""), address: runtime.flatMap(staticAddress),
                        runtimeAddress: runtime)
                }
                guard let current = stack.first(where: { $0.id == frame }) ?? stack.first else {
                    throw DebugError("No stack frames available at this stop.")
                }
                if let entry = entryBreakpoint, current.address == entry {
                    entryBreakpoint = nil
                    reason = "Program entry"
                    if !breakpoints.contains(entry) { try await installBreakpoints(on: connection) }
                }
                // One-shot even if another breakpoint, exception or manual pause interrupted the run.
                if let destination = cursorBreakpoint {
                    cursorBreakpoint = nil
                    if current.address == destination { reason = "Run to cursor" }
                    if !breakpoints.contains(destination) { try await installBreakpoints(on: connection) }
                }
                let snapshot = await readValues(connection, frame: current.id)
                guard token == revision else { return }
                let old = Dictionary(registers.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
                changedRegisters = Set(snapshot.registers.compactMap { reg in
                    guard let previous = old[reg.name], previous != reg.value else { return nil }
                    return reg.name
                })
                threads = all
                selectedThread = selected.id
                frames = stack
                selectedFrame = current.id
                pc = current.address
                runtimePC = current.runtimeAddress
                registers = snapshot.registers
                locals = snapshot.locals
                phase = .paused
                onStop?(current.address)
            } catch {
                if token == revision { fail(error.localizedDescription) }
            }
        }
    }

    private func readValues(_ connection: DebugAdapter, frame: Int) async -> (registers: [DebugValue], locals: [DebugValue]) {
        let scopes = try? await connection.request("scopes", ["frameId": frame]).rows("scopes")
        func children(_ row: DAPObject?) async -> [DAPObject] {
            guard let ref = row?["variablesReference"] as? Int, ref > 0 else { return [] }
            let items = try? await connection.request("variables", ["variablesReference": ref, "count": 512])
            return items?.rows("variables") ?? []
        }
        func values(_ rows: [DAPObject]) -> [DebugValue] {
            var seen = Set<String>()
            return rows.compactMap { row in
                guard let name = row["name"] as? String, seen.insert(name).inserted else { return nil }
                return DebugValue(name: name, value: row["value"] as? String ?? "", type: row["type"] as? String ?? "")
            }
        }
        let localRows = await children(scopes?.first { $0["presentationHint"] as? String == "locals" })
        let groups = await children(scopes?.first { $0["presentationHint"] as? String == "registers" })
        let general = groups.first { ($0["name"] as? String)?.hasPrefix("General Purpose") == true } ?? groups.first
        let registerRows = await children(general)
        return (values(registerRows.isEmpty ? groups : registerRows), values(localRows))
    }
}

private extension Dictionary where Key == String, Value == Any {
    func rows(_ name: String) -> [DAPObject] { self[name] as? [DAPObject] ?? [] }
    func addressValue(_ name: String) -> UInt64? {
        guard let text = self[name] as? String else { return nil }
        // Different LLDB adapters emit decimal or 0x-prefixed addresses.
        let hexadecimal = text.lowercased().hasPrefix("0x")
        let digits = (hexadecimal ? text.dropFirst(2) : text[...]).prefix(while: \.isHexDigit)
        return UInt64(digits, radix: hexadecimal ? 16 : 10)
    }
}
