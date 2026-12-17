import Foundation
#if os(Linux)
import Glibc
#elseif os(macOS)
import Darwin
#endif

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<T>(_ work: (inout Value) throws -> T) rethrows -> T {
        try lock.withLock { try work(&value) }
    }
}

extension Pipe {
    /// Convert a subprocess exiting during a write into a catchable EPIPE.
    func preventBrokenPipeSignal() {
        #if os(Linux)
        // Linux has no per-descriptor F_SETNOSIGPIPE for anonymous pipes.
        _ = signal(SIGPIPE, SIG_IGN)
        #elseif os(macOS)
        _ = fcntl(fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        #endif
    }
}

private struct EngineError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// One analysis database per file. The serial queue owns the r2pipe protocol,
/// while the lock also allows close() to stop a long-running analysis immediately.
final class R2Engine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ADI.radare2", qos: .userInitiated)
    private enum State { case idle, running(Session, KunaJob? = nil), closed }
    private let state = Locked(State.idle)

    deinit { close() }

    /// Callers deleting the input immediately must wait for r2's file handles
    /// to close on Windows. Normal UI cancellation stays nonblocking.
    func close(waitForExit: Bool = false) {
        let previous = state.withLock { state in
            defer { state = .closed }
            return state
        }
        if case .running(let session, let job) = previous {
            job?.cancel()
            session.stop(waitForExit: waitForExit)
        }
    }

    private func perform<T: Sendable>(job: KunaJob? = nil, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        let cancelled = Locked(false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                queue.async {
                    result.resume(with: Result {
                        guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
                        #if canImport(ObjectiveC)
                        return try autoreleasepool(invoking: work)
                        #else
                        return try work()
                        #endif
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            job?.cancel()
        }
    }

    private func withSession<T: Sendable>(job: KunaJob? = nil,
                                          _ work: @escaping @Sendable (Session) throws -> T) async throws -> T {
        try await perform(job: job) { [state] in
            let session = try state.withLock { state in
                guard case .running(let session, _) = state else { throw CancellationError() }
                if let job { state = .running(session, job) }
                return session
            }
            defer {
                if job != nil {
                    state.withLock { if case .running = $0 { $0 = .running(session) } }
                }
            }
            return try work(session)
        }
    }

    func open(_ url: URL, project: NativeProject? = nil, forExport: Bool = false) async throws -> BinaryInfo {
        try await perform { [state] in
            guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw EngineError("Choose a local binary file.")
            }
            try state.withLock { state in
                guard case .idle = state else { throw CancellationError() }
            }
            let session = try Session(url: url, projects: project != nil || forExport)
            try state.withLock { state in
                guard case .idle = state else { throw CancellationError() }
                state = .running(session)
            }
            do {
                return try session.analyze(project: project)
            } catch {
                session.stop()
                throw error
            }
        }
    }

    func projectEdits(in info: BinaryInfo) async throws -> Database {
        try await withSession { try $0.projectEdits(in: info) }
    }

    func writeProject(_ edits: Database, to file: URL) async throws {
        try await withSession { try $0.writeProject(edits, to: file) }
    }

    func supportsProjectWrites() async throws -> Bool {
        try await withSession { $0.projectDirectory != nil }
    }

    func listing(at address: UInt64, combineAddresses: Bool = false, info: BinaryInfo? = nil) async throws -> [Instruction] {
        try await withSession { try $0.listing(at: address, combineAddresses: combineAddresses, info: info) }
    }

    func listingPage(from edge: Instruction, direction: ListingDirection, info: BinaryInfo,
                     combineAddresses: Bool) async throws -> [Instruction] {
        try await withSession {
            try $0.listingPage(from: edge, direction: direction, info: info, combineAddresses: combineAddresses)
        }
    }

    func graph(at address: UInt64, combineAddresses: Bool = false) async throws -> [BasicBlock] {
        try await withSession { session in
            guard let function = try session.function(at: address) else { return [] }
            guard function.fitsGraph else {
                throw EngineError("This graph is too large. Use the linear disassembly view.")
            }
            let graph = try session.rows("agfj @ \(address)").first
            let frame = session.assemblyFrame(for: function)
            var seen = Set<UInt64>()
            return graph?.rows("blocks").compactMap { block in
                guard let start = block.address, seen.insert(start).inserted else { return nil }
                let lines = session.decode(block.rows("ops"), combineAddresses: combineAddresses, frame: frame)
                return BasicBlock(address: start, instructions: lines,
                                  jump: block.value("jump"), fail: block.value("fail"),
                                  stackVariables: start == function.address ? frame?.variables ?? [] : [])
            } ?? []
        }
    }

    func decompile(at address: UInt64, using backend: DecompilerBackend = .r2ghidra) async throws -> DecompiledFunction {
        if backend.isAI { return try await aiCode(at: address, using: backend) }
        if backend == .kuna {
            return try await withKuna(at: address) { session, job, inferred in
                try session.renderKuna(job, inferred, at: address, edits: session.kunaEdits[address] ?? [],
                                       allowUnresolved: true)
            }
        }
        return try await withSession { try $0.decompile(at: address, using: backend) }
    }

    private func withKuna<T: Sendable>(at address: UInt64,
        _ work: @escaping @Sendable (Session, KunaJob, DecompiledFunction) throws -> T) async throws -> T {
        let job = KunaJob()
        return try await withSession(job: job) { session in
            try work(session, job, session.inferKuna(job, at: address))
        }
    }

    func kunaTargets(at address: UInt64) async throws -> [TypeTarget] {
        try await decompile(at: address, using: .kuna).kunaTargets
    }

    func renameKunaVariable(at address: UInt64, from old: String, to proposed: String) async throws -> KunaUpdate {
        try await withKuna(at: address) { session, job, inferred in
            let existing = session.kunaEdits[address] ?? []
            let current = try session.renderKuna(job, inferred, at: address, edits: existing)
            guard let target = current.kunaTargets.first(where: { $0.name == old }) else {
                throw TypeIssue("Select a uniquely declared Kuna variable or argument.")
            }
            return try session.editKuna(job, inferred, at: address, on: target) { edit in
                let name = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !session.localTypes.contains(where: { $0.name == name }) else {
                    throw TypeIssue("A local type already uses this name.")
                }
                edit.name = name.isEmpty || name == target.sourceName ? nil : name
            }
        }
    }

    func setKunaType(_ type: String?, on target: TypeTarget, at address: UInt64) async throws -> KunaUpdate {
        try await withKuna(at: address) { session, job, inferred in
            try session.editKuna(job, inferred, at: address, on: target) { edit in
                edit.type = try type.map(KunaEdit.normalizedType)
            }
        }
    }

    func restoreKunaEdits(_ saved: [UInt64: [KunaEdit]], in info: BinaryInfo) async throws -> [String] {
        try await withSession { session in
            var warnings = [String]()
            for (address, edits) in saved where info.function(at: address)?.address == address {
                do {
                    for edit in edits { try edit.validate() }
                    guard Set(edits.map(\.identity)).count == edits.count else {
                        throw TypeIssue("Duplicate Kuna locations.")
                    }
                    session.kunaEdits[address] = edits
                } catch { warnings.append("Kuna edits at \(address.r2Address): \(error.localizedDescription)") }
            }
            return warnings
        }
    }

    func frameTypeTarget(at address: UInt64, named name: String) async throws -> TypeTarget {
        try await withSession { session in
            let frame = try session.displayFrame(at: address)
            guard try session.function(at: address)?.address == address,
                  let slot = frame.slot(named: name) else { throw TypeIssue("Select a unique stack variable in ADI View.") }
            let edit = session.frameTypes[address]?[slot]
            var target = TypeTarget(name: name, type: edit?.type ?? frame.originalTypes[name] ?? "Inferred",
                                    storage: .frame(slot), hasOverride: edit != nil)
            // Even a saved register pair or optimized-out slot is editable.
            if let baseline = try? session.pseudocode(at: address), let xml = try? session.ghidraXML(at: address) {
                let targets = TypeTarget.collect(signature: "", xml: xml)
                if let i = session.localIndex(for: slot, name: name, in: frame, xml: xml,
                                              targets: targets, code: baseline) {
                    let local = targets[i].name
                    target.decompilerName = session.variableNames[address]?.resolved(in: targets)[local] ?? local
                }
            }
            return target
        }
    }

    @discardableResult
    func setFrameType(_ type: String?, at slot: StackNameEdit.Slot, named name: String) async throws -> FrameTypeEdit? {
        try await withSession { session in
            let address = slot.function
            guard try session.function(at: address)?.address == address,
                  try session.frame(at: address).slot(named: name) == slot else {
                throw TypeIssue("The selected stack variable has changed. Select it again in ADI View.")
            }
            guard let type else {
                session.frameTypes[address]?[slot] = nil
                if session.frameTypes[address]?.isEmpty == true { session.frameTypes[address] = nil }
                return nil
            }
            let edit = FrameTypeEdit(slot: slot, name: name, type: type)
            let assignment = try edit.assignment()
            guard assignment.type == type, ["struct", "union", "typedef"].contains(try session.text("tk \(assignment.base)")) else {
                throw TypeIssue("Choose a defined struct or union.")
            }
            session.frameTypes[address, default: [:]][slot] = edit
            return edit
        }
    }

    func renameStack(at address: UInt64, from old: String, to name: String,
                     expecting slot: StackNameEdit.Slot? = nil) async throws -> StackNameEdit {
        try await withSession { try $0.renameStack(at: address, from: old, to: name, expecting: slot) }
    }

    func restoreStackNames(_ edits: [StackNameEdit]) async -> [String] {
        var warnings = [String]()
        for edit in edits {
            if Task.isCancelled { break }
            do {
                _ = try await renameStack(at: edit.slot.function, from: edit.original, to: edit.name, expecting: edit.slot)
            } catch {
                warnings.append("Stack name at \(edit.slot.function.r2Address): \(error.localizedDescription)")
            }
        }
        return warnings
    }

    func members(in function: FunctionInfo, using backend: DecompilerBackend = .r2ghidra) async throws -> FunctionMembers {
        let code = try await decompile(at: function.address, using: backend)
        return FunctionMembers(code, in: function)
    }

    func memberOwners(for name: String) async throws -> Set<String> {
        try await withSession { try $0.memberOwners().related(to: name) }
    }

    func memberType(for member: MemberKey) async throws -> String {
        try await withSession { session in
            let tag = try session.memberOwners().canonical(member.owner)
            return try session.memberDeclaration(tag).memberType(member.name)
        }
    }

    func setMemberType(_ type: String, for member: MemberKey, edits: TypeEdits, in address: UInt64? = nil) async throws
        -> (edits: TypeEdits, owners: Set<String>) {
        let job = address.map { _ in KunaJob() }
        return try await withSession(job: job) { session in
            let aliases = try session.memberOwners()
            let tag = aliases.canonical(member.owner)
            let owners = aliases.related(to: tag)
            let record = try session.memberDeclaration(tag)
            let updated = try record.changingMemberType(member.name, to: type)
            guard updated.source != record.source else { return (edits, owners) }
            var result = edits
            let previous = session.localTypes
            let local = previous.contains(where: { $0.name == tag })
            if local {
                result.declarations = try result.updating(updated, replacing: tag)
                try session.replaceLocalTypes(result.declarations.map(LocalDeclaration.init))
            } else {
                try session.setImportedMemberType(member.name, in: record, to: updated, owners: owners)
                let changes = session.importedRecords.values.flatMap(\.edits).sorted {
                    ($0.owner, $0.index) < ($1.owner, $1.index)
                }
                result.importedMemberTypes = changes.isEmpty ? nil : changes
            }
            // The two engines accept different C subsets. Confirm the actual
            // selected function before handing edits back to autosave.
            if let job, let address {
                do {
                    let inferred = try session.inferKuna(job, at: address)
                    _ = try session.renderKuna(job, inferred, at: address, edits: session.kunaEdits[address] ?? [])
                } catch {
                    if local {
                        try session.replaceLocalTypes(previous)
                    } else {
                        try session.setImportedMemberType(member.name, in: updated, to: record, owners: owners)
                    }
                    throw error
                }
            }
            return (result, owners)
        }
    }

    func renameMember(_ member: MemberKey, to name: String, edits: TypeEdits) async throws
        -> (edits: TypeEdits, owners: Set<String>) {
        try CType.renameIdentifier(name)
        return try await withSession { session in
            let aliases = try session.memberOwners()
            let tag = aliases.canonical(member.owner)
            var result = edits
            if let local = session.localTypes.first(where: { $0.name == tag }) {
                let updated = try local.renamingMember(member.name, to: name)
                result.declarations = try result.updating(updated, replacing: tag)
                try session.replaceLocalTypes(result.declarations.map(LocalDeclaration.init))
            } else {
                let edit = try session.renameImportedMember(owner: tag, from: member.name, to: name)
                result.record(edit)
            }
            return (result, aliases.related(to: tag))
        }
    }

    func setTemporaryType(_ edit: TemporaryTypeEdit) async throws {
        try await withSession { session in
            let targets = try session.typeTargets(at: edit.function)
            try session.setTemporaryType(edit, targets: targets, restoring: false)
        }
    }

    func clearTemporaryType(_ binding: TemporaryBinding, at function: UInt64) async throws {
        try await withSession { session in
            guard session.temporaryTypes[function]?.removeValue(forKey: binding) != nil else {
                throw TypeIssue("This variable is already using its inferred type.")
            }
            if session.temporaryTypes[function]?.isEmpty == true { session.temporaryTypes[function] = nil }
        }
    }

    func typeTargets(at address: UInt64) async throws -> [TypeTarget] {
        try await withSession { session in
            try session.displayTargets(session.typeTargets(at: address), at: address)
        }
    }

    func registerTypeTarget(at function: UInt64, selection: RegisterSelection) async throws -> TypeTarget {
        try await withSession { try $0.registerTypeTarget(at: function, selection: selection) }
    }

    func functionDeclaration(at address: UInt64) async throws -> FunctionDeclaration {
        try await withSession { session in
            let signature = try session.signature(at: address)
            return try FunctionDeclaration(session.variableNames[address]?.displaying(signature) ?? signature)
        }
    }

    /// aflj can omit the return type, and afs then assumes void. Prefer an
    /// annotated declaration at the target over guessing from a caller's text.
    func prototypeSource(for function: FunctionInfo, using backend: DecompilerBackend = .r2ghidra) async -> String {
        if backend == .kuna {
            // Preserve qualifiers and varargs that Kuna may omit in the C it prints.
            if let saved = try? await withSession({ session -> String? in
                guard let declaration = session.prototypes[function.address] else { return nil }
                return try declaration.kunaSource(named: function.displayName, edits: session.kunaEdits[function.address] ?? [])
            }) { return saved }
        }
        if (backend != .kuna || function.isImport),
           (try? FunctionDeclaration(function.displaySignature)) != nil { return function.displaySignature }
        if !backend.isAI, !function.isImport, let code = try? await decompile(at: function.address, using: backend),
           let token = code.functionReferences.values.joined().first(where: {
               $0.access == .declaration && $0.address == function.address
           }) {
            let lines = code.code.components(separatedBy: "\n")
            if lines.indices.contains(token.line) {
                let signature = lines[token.line...].joined(separator: "\n").prefix { $0 != "{" }
                if let inferred = try? FunctionDeclaration(String(signature)), inferred.name == token.name,
                   let text = try? inferred.prototype(for: function.displayName) {
                    return text + ";"
                }
            }
        }
        if let declaration = try? await functionDeclaration(at: function.address),
           let text = try? declaration.prototype(for: function.displayName) { return text + ";" }
        return function.signature.isEmpty ? "void \(function.displayName)(void);" : function.displaySignature
    }

    func renameVariable(at address: UInt64, from old: String, to proposed: String) async throws
        -> (name: String, edits: [VariableNameEdit], code: DecompiledFunction, signature: String?) {
        try await withSession { session in
            let baseline = try session.pseudocode(at: address)
            let targets = try session.targets(at: address, baseline: baseline)
            var edits = session.variableNames[address] ?? []
            let names = edits.resolved(in: targets)
            let matches = targets.filter { (names[$0.name] ?? $0.name) == old }
            guard matches.count == 1, let target = matches.first, let storage = target.nameStorage,
                  targets.filter({ $0.nameStorage == storage }).count == 1,
                  baseline.references[target.name]?.isEmpty == false else {
                throw TypeIssue("This variable no longer has a unique location. Select it again in pseudocode.")
            }
            let input = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = input.isEmpty ? target.name : input
            edits.removeAll { $0.storage == storage }
            if name != target.name {
                let edit = VariableNameEdit(storage: storage, name: name)
                try edit.validate()
                guard !targets.contains(where: { $0.name == name }), !edits.contains(where: { $0.name == name }) else {
                    throw TypeIssue("Another variable in this function already has the name “\(name)”.")
                }
                edits.append(edit)
            }
            let code = try session.renderCode(baseline, at: address, targets: targets, edits: edits)
            guard code.references[name]?.isEmpty == false else {
                throw TypeIssue("The decompiler could no longer locate this variable.")
            }
            var signature: String?
            if case .parameter = storage {
                let raw = try session.signature(at: address)
                signature = edits.displaying(raw)
            }
            session.variableNames[address] = edits.isEmpty ? nil : edits
            return (name, edits, code, signature)
        }
    }

    /// Restore after prototypes and local types. Resolve storage lazily during
    /// decompilation so opening a large database doesn't decompile every function.
    func restoreVariableNames(_ saved: [UInt64: [VariableNameEdit]], info: inout BinaryInfo) async throws -> [String] {
        var warnings = [String]()
        for index in info.functions.indices {
            let address = info.functions[index].address
            guard let edits = saved[address], !edits.isEmpty else { continue }
            try Task.checkCancellation()
            do {
                for edit in edits { try edit.validate() }
                guard Set(edits.map(\.storage)).count == edits.count, Set(edits.map(\.name)).count == edits.count else {
                    throw TypeIssue("Duplicate variable names or locations.")
                }
                let signature: String? = try await withSession { session in
                    let raw = edits.parameters.isEmpty ? nil : try session.signature(at: address)
                    session.variableNames[address] = edits
                    return raw.map { edits.displaying($0) }
                }
                if let signature { info.functions[index].signature = signature }
            } catch { warnings.append("Variable names at \(address.r2Address): \(error.localizedDescription)") }
        }
        return warnings
    }

    func setStackType(_ edit: StackTypeEdit, restoring: Bool = false) async throws {
        try await withSession { session in
            try CType.name(edit.name)
            var dependencies = Set<String>()
            let type = try CType.type(edit.type, dependencies: &dependencies)
            guard type != "void", type.utf8.count < 256 else { throw TypeIssue("Choose a valid variable type.") }
            for dependency in dependencies { try session.checkDependency(dependency) }
            let current = try session.typeTargets(at: edit.function)
            guard current.contains(where: { edit.matchesStorage($0, restoring: restoring) }) else {
                throw TypeIssue("This local no longer has the same stack location. Reopen the decompiler and select it again.")
            }
            let frame = try session.json("afvj @ \(edit.function)") as? Row
            let existing = frame?.rows("bp").first {
                (($0["ref"] as? Row)?["offset"] as? NSNumber)?.intValue == edit.offset
            }
            let vars = ["bp", "sp", "reg"].flatMap { frame?.rows($0) ?? [] }
            if let existing {
                guard existing.text("name") == edit.name else {
                    throw TypeIssue("This stack location already belongs to \(existing.text("name")).")
                }
                try session.command("afvt \(edit.name) \(type) @ \(edit.function)")
            } else {
                guard !vars.contains(where: { $0.text("name") == edit.name }) else {
                    throw TypeIssue("This name already belongs to another variable in the function.")
                }
                try session.command("afvb \(edit.offset) \(edit.name) \(type) @ \(edit.function)")
            }
            guard try session.text("afvt \(edit.name) @ \(edit.function)") == type else {
                if existing == nil { try session.command("afvb- \(edit.name) @ \(edit.function)") }
                throw TypeIssue("Radare2 could not apply this stack variable type.")
            }
            if existing == nil { session.createdStackSlots[edit.function, default: []].insert(edit.offset) }
            session.stackDependencies[edit.function, default: [:]][edit.offset] = dependencies
        }
    }

    func types() async throws -> [TypeInfo] {
        try await withSession { session in
            var items = [TypeInfo]()
            let builtins = try session.json("tj") as? Row
            for row in builtins?.rows("types") ?? [] {
                let bits = row.value("size").flatMap(Int.init(exactly:))
                let name = row.text("type")
                items.append(TypeInfo(name: name, kind: "Basic", size: bits.map { $0 / 8 }, declaration: name))
            }
            for (kind, command) in [("struct", "tsj"), ("union", "tuj")] {
                for row in try session.rows(command) {
                    let fields = row.rows("fields")
                    let name = row.text("name")
                    let body = fields.map { field in
                        let count = field.number("array_size")
                        let suffix = count > 0 ? "[\(count)]" : ""
                        return "    \(field.text("type")) \(field.text("name"))\(suffix);"
                    }.joined(separator: "\n")
                    items.append(TypeInfo(name: name, kind: kind.capitalized, size: nil,
                                          declaration: "\(kind) \(name) {\n\(body)\n};", members: row.recordMembers(owner: name)))
                }
            }
            if let aliases = try session.json("ttj") as? [String: String] {
                for (name, type) in aliases {
                    items.append(TypeInfo(name: name, kind: "Typedef", size: nil, declaration: "typedef \(type) \(name);"))
                }
            }
            if let enums = try session.json("tej") as? Row {
                for (name, entry) in enums {
                    guard let values = entry as? [String: NSNumber] else { continue }
                    let body = values.keys.sorted().map { "    \($0) = \(values[$0]!.stringValue)" }.joined(separator: ",\n")
                    items.append(TypeInfo(name: name, kind: "Enum", size: nil, declaration: "enum \(name) {\n\(body)\n};"))
                }
            }
            let functions = try session.json("tfj") as? Row
            var prototypeNames = [String: [Int: String]]()
            for (address, edits) in session.variableNames {
                if let name = session.names[address] { prototypeNames[name] = edits.parameters }
            }
            for row in functions?.rows("types") ?? [] {
                let name = row.text("name")
                let params = prototypeNames[FunctionInfo.displayName(for: name)]
                let args = row.rows("args").enumerated().map { index, argument in
                    let name = params?[index] ?? argument.text("name")
                    return name.isEmpty || name == "(null)" ? argument.text("type") : "\(argument.text("type")) \(name)"
                }.joined(separator: ", ")
                let signature = "\(row.text("ret")) \(name)(\(args));"
                items.append(TypeInfo(name: name, kind: "Prototype", size: nil, declaration: signature))
            }
            for local in session.localTypes {
                guard let index = items.firstIndex(where: { $0.name == local.name }) else { continue }
                if let size = Int(try session.text("tss \(local.name)")), size > 0 {
                    items[index].size = size
                }
            }
            var seen = Set<String>()
            return items.filter { !$0.name.isEmpty && seen.insert($0.id).inserted }
        }
    }

    /// Rebuild local types in dependency order so editing an embedded type also
    /// refreshes its dependents. The r2pipe queue serializes the whole change.
    func setLocalTypes(_ sources: [String]) async throws {
        try await withSession { session in
            let declarations = try sources.map(LocalDeclaration.init)
            try session.replaceLocalTypes(declarations)
        }
    }

    func setPrototype(_ text: String, at address: UInt64, restoring: Bool = false) async throws -> String {
        try await updatePrototype(text, at: address, restoring: restoring).source
    }

    func updatePrototype(_ text: String, at address: UInt64, restoring: Bool = false,
                         using backend: DecompilerBackend = .r2ghidra, caller: UInt64? = nil) async throws
        -> (source: String, displayed: String, edits: [VariableNameEdit], kunaEdits: [KunaEdit]?) {
        let input = try FunctionDeclaration(text)
        let job = backend == .kuna && !restoring ? KunaJob() : nil
        return try await withSession(job: job) { session in
            guard let function = try session.function(at: address), function.address == address else {
                throw TypeIssue("Choose a function before setting a prototype.")
            }
            let name = function.text("name")
            let display = FunctionInfo.displayName(for: name)
            guard restoring || input.name == name || input.name == display else {
                throw TypeIssue("Keep the function name “\(display)”. Use Rename to change its name.")
            }
            for type in input.dependencies { try session.checkDependency(type) }
            let previous = try? FunctionDeclaration(session.signature(at: address))
            // Y edits the displayed declaration. Keep unchanged aliases separate
            // from the raw prototype, so clearing a name still works after Y.
            var edits = session.variableNames[address] ?? []
            var originals = [Int: String]()
            if !restoring, let previous {
                edits.removeAll { edit in
                    guard case .parameter(let i) = edit.storage else { return false }
                    guard backend != .kuna, input.parameters.indices.contains(i), previous.parameters.indices.contains(i),
                          input.parameters[i].name == edit.name else { return true }
                    originals[i] = previous.parameters[i].name
                    return false
                }
            }
            let declaration = originals.isEmpty ? input : try FunctionDeclaration(input.renamingParameters(originals))
            // Validate the complete edit in Kuna before mutating r2 or the
            // database. An explicit prototype now owns its parameter list.
            var kunaEdits: [KunaEdit]?
            if let job {
                let locals = (session.kunaEdits[address] ?? []).filter {
                    if case .parameter = $0.identity { return false }
                    return true
                }
                try session.checkKunaPrototype(declaration, at: address, caller: caller, locals: locals, job: job)
                kunaEdits = locals
            }
            try session.writePrototype(declaration, name: name, at: address)
            guard let result = try session.function(at: address), result.text("name") == name,
                  let updated = try? FunctionDeclaration(result.functionSignature),
                  updated.returnType == declaration.returnType, updated.arguments == declaration.arguments else {
                if let previous {
                    try session.writePrototype(previous, name: name, at: address)
                }
                throw TypeIssue("Radare2 did not accept this prototype. Check the return type and parameters.")
            }
            session.prototypes[address] = declaration
            session.variableNames[address] = edits.isEmpty ? nil : edits
            if let kunaEdits { session.kunaEdits[address] = kunaEdits.isEmpty ? nil : kunaEdits }
            let source = result.functionSignature
            return (source, edits.displaying(source), edits, kunaEdits)
        }
    }

    func restoreTypes(_ edits: TypeEdits, info: inout BinaryInfo) async -> [String] {
        var warnings = [String]()
        for change in edits.importedMemberEdits ?? [] {
            if Task.isCancelled { break }
            do {
                try await withSession { session in
                    _ = try session.renameImportedMember(owner: change.owner, from: change.original,
                                                         to: change.name, restoring: change)
                }
            } catch { warnings.append("Member \(change.owner).\(change.original): \(error.localizedDescription)") }
        }
        if !edits.declarations.isEmpty {
            do { try await setLocalTypes(edits.declarations) }
            catch { warnings.append("Local types: \(error.localizedDescription)") }
        }
        for change in edits.importedMemberTypes ?? [] {
            if Task.isCancelled { break }
            do {
                try await withSession { session in
                    let record = try session.memberDeclaration(change.owner)
                    let updated = try record.changingMemberType(change.name, to: change.type)
                    let owners = try session.memberOwners().related(to: change.owner)
                    try session.setImportedMemberType(change.name, in: record, to: updated,
                                                      owners: owners, restoring: change)
                }
            } catch { warnings.append("Type of \(change.owner).\(change.name): \(error.localizedDescription)") }
        }
        for (address, text) in edits.signatures {
            if Task.isCancelled { break }
            guard let index = info.functions.firstIndex(where: { $0.address == address }) else { continue }
            do { info.functions[index].signature = try await setPrototype(text, at: address, restoring: true) }
            catch { warnings.append("Prototype at \(address.r2Address): \(error.localizedDescription)") }
        }
        for edit in edits.stackTypes ?? [] {
            if Task.isCancelled { break }
            do { try await setStackType(edit, restoring: true) }
            catch { warnings.append("Stack variable at \(edit.function.r2Address): \(error.localizedDescription)") }
        }
        for edit in edits.frameTypes ?? [] {
            if Task.isCancelled { break }
            do { try await setFrameType(edit.type, at: edit.slot, named: edit.name) }
            catch { warnings.append("Stack type at \(edit.slot.function.r2Address): \(error.localizedDescription)") }
        }
        for (function, bindings) in Dictionary(grouping: edits.temporaryTypes ?? [], by: \.function) {
            if Task.isCancelled { break }
            do {
                let messages = try await withSession { session in
                    let targets = try session.typeTargets(at: function)
                    return bindings.compactMap { edit -> String? in
                        do { try session.setTemporaryType(edit, targets: targets, restoring: true); return nil }
                        catch { return "Temporary at \(function.r2Address): \(error.localizedDescription)" }
                    }
                }
                warnings += messages
            } catch { warnings.append("Temporaries at \(function.r2Address): \(error.localizedDescription)") }
        }
        return warnings
    }

    func bytes(at address: UInt64, count: Int) async throws -> [UInt8] {
        guard count > 0 else { return [] }
        guard count <= 1_048_576 else { throw EngineError("Read at most 1 MiB at a time.") }
        return try await withSession { session in
            try JSONDecoder().decode([UInt8].self, from: session.command("pxj \(count) @ \(address)"))
        }
    }

    func strings() async throws -> [SymbolRow] {
        try await withSession { try $0.allStrings() }
    }

    func renameString(at address: UInt64, to name: String) async throws -> (override: String?, strings: [SymbolRow]) {
        try await withSession { session in
            try session.setStringName(at: address, to: name)
            return (session.stringLabels.overrides[address], session.relabelStrings())
        }
    }

    func restoreStringNames(_ overrides: [UInt64: String]) async throws -> [String] {
        try await withSession { session in
            var warnings = [String]()
            for (address, name) in overrides.sorted(by: { $0.key < $1.key }) {
                do { try session.setStringName(at: address, to: name) }
                catch { warnings.append("String label at \(address.r2Address): \(error.localizedDescription)") }
            }
            session.relabelStrings()
            return warnings
        }
    }

    func references(to address: UInt64) async throws -> [SymbolRow] {
        try await withSession { session in
            try session.rows("axtj @ \(address)").compactMap { row in
                guard let source = row.value("from") else { return nil }
                var name = row.text("fcn_name", default: row.text("flag", default: row.text("type")))
                if let start = row.value("fcn_addr"), source > start {
                    name += "+0x" + String(source - start, radix: 16)
                }
                var detail = row.text("opcode", default: row.text("type"))
                if let label = session.stringLabels.overrides[address] {
                    let reference = row.text("refname")
                    if !reference.isEmpty, let range = detail.range(of: reference, options: .backwards) {
                        detail.replaceSubrange(range, with: label)
                    } else {
                        detail += " ; " + label
                    }
                }
                return SymbolRow(address: source, name: name, detail: detail)
            }
        }
    }

    func rename(at address: UInt64, to name: String) async throws {
        guard !name.isEmpty, name.utf8.count <= 255, !name.contains(where: { $0.isNewline || $0 == "\0" }) else {
            throw EngineError("Use a single-line function name of 1 to 255 bytes.")
        }
        try await withSession { session in
            try session.checkFunctionName(name)
            let original = try session.function(at: address)
            let prototype = try? FunctionDeclaration(original?.functionSignature ?? "")
            try session.command("afn base64:\(Data(name.utf8).base64EncodedString()) @ \(address)")
            guard let renamed = try session.function(at: address), renamed.text("name") == name else {
                throw EngineError("Radare2 could not rename this function.")
            }
            // Debug and library prototypes can be keyed by the old spelling.
            // Mirror a known declaration only when afn lost it and the new
            // name has no existing type. Never invent an inferred signature.
            if let prototype, (try? FunctionDeclaration(renamed.functionSignature)) == nil,
               (try? CType.name(name)) != nil, (try? session.text("tk \(name)")) == "",
               let copy = try? prototype.prototype(for: name) {
                try session.command("\"td \(copy);\"")
            }
            session.recordFunctionName(name, at: address)
        }
    }

    func comment(at address: UInt64, text: String) async throws {
        guard !text.contains("\0"), text.utf8.count <= 2_048 else {
            throw EngineError("Use a comment of up to 2048 bytes without NUL characters.")
        }
        try await withSession { session in
            try session.command("CC- @ \(address)")
            if !text.isEmpty {
                try session.command("CCu base64:\(Data(text.utf8).base64EncodedString()) @ \(address)")
            }
            session.editedComments.insert(address)
        }
    }

    func enableAI() async throws -> AISettings? {
        try await withSession { session in
            guard session.projectDirectory != nil else { throw EngineError("Enable AI for this file first.") }
            session.aiEnabled = true
            guard session.decompilers.contains(.r2ai) else { return nil }
            let settings = try session.ai.configure()
            session.aiSettings = settings
            return settings
        }
    }

    func configureAI(_ connection: AIConnection, key: String) async throws {
        try await withSession { session in
            guard session.aiSettings?.providers.contains(connection.provider) == true else {
                throw EngineError("Choose an installed r2ai provider.")
            }
            try session.ai.apply(connection)
            if !key.isEmpty && !connection.isAgent { try AIKeyFile.save(key, for: connection.provider) }
            session.aiSettings?.connection = connection
        }
    }

    func submitAI(_ request: AIRequest, connection: AIConnection) async throws -> Int {
        try await withSession { session in
            guard let settings = session.aiSettings else { throw EngineError("Enable r2ai first.") }
            return try session.ai.enqueue(request.command(), connection: connection, tools: request.tools && settings.supportsTools)
        }
    }

    func aiTasks() async throws -> [AITask] {
        try await withSession { try $0.ai.tasks() }
    }

    func reviewAI(_ task: AITask, approve: Bool, at address: UInt64) async throws {
        try await withSession { try $0.ai.answer(task, approve: approve, at: address) }
    }

    func discardAI(_ id: Int) async {
        guard id > 0 else { return }
        _ = try? await withSession { try $0.text("r2ai -sk \(id)") }
    }

    private func aiCode(at address: UInt64, using backend: DecompilerBackend) async throws -> DecompiledFunction {
        let line = backend.request("", at: address, canRoute: false)
        if backend == .decai {
            return try await withSession { session in
                guard session.aiEnabled, session.decompilers.contains(.decai) else {
                    throw EngineError("Enable decai for this file first.")
                }
                return try R2AI.code(session.text(line), backend: backend)
            }
        }
        let id = try await withSession { session in
            guard let connection = session.aiSettings?.connection else { throw EngineError("Enable r2ai first.") }
            return try session.ai.enqueue(line, connection: connection, tools: false)
        }
        defer { Task { await self.discardAI(id) } }
        while true {
            try await Task.sleep(for: .milliseconds(350))
            guard let task = try await aiTasks().first(where: { $0.id == id }) else {
                throw EngineError("The r2ai decompilation task disappeared.")
            }
            if let message = task.failure { throw EngineError(message) }
            if let result = task.result { return try R2AI.code(result, backend: backend) }
            if task.state == "wait-approve" { throw EngineError("Decompilation does not allow tool calls.") }
        }
    }

    static func readOnlyCommand(_ input: String) throws -> String {
        let parts = input.split(whereSeparator: { $0.isWhitespace })
        let command: String
        switch parts.first {
        case "i", "iI", "iS", "ii", "ie", "is", "iz", "afl", "afi", "pdf", "pdc", "pdg", "axt":
            guard parts.count == 1 else { throw EngineError("This command takes no arguments.") }
            command = String(parts[0])
        case "pd", "px":
            let count = parts.count == 1 ? (parts[0] == "pd" ? 16 : 256) : Int(parts[1])
            guard parts.count <= 2, let count, (1...4096).contains(count) else {
                throw EngineError("Use a decimal count from 1 to 4096.")
            }
            command = "\(parts[0]) \(count)"
        default:
            throw EngineError("Unsupported command. Type ? to list the available read-only commands.")
        }
        return command
    }

    func query(_ input: String, at address: UInt64) async throws -> String {
        let command = try Self.readOnlyCommand(input)
        return try await withSession { try $0.text("\(command) @ \(address)") }
    }
}

private final class Session: @unchecked Sendable {
    let binary: URL
    let kuna: URL?
    var kunaEdits = [UInt64: [KunaEdit]]()
    private var kunaMemberNames = KunaMemberNames()
    var importedRecords = [String: KunaRecordOverride]()
    private(set) var renamedFunctions = [UInt64: String]()
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var sections = [SectionInfo]()
    private var isARM64 = false
    private(set) var decompilers = Set<DecompilerBackend>()
    var ai: R2AI { R2AI(text: text) }
    var aiEnabled = false
    var aiSettings: AISettings?
    private var hasR2Ghidra: Bool { decompilers.contains(.r2ghidra) }
    private var canRoutePlugins = false
    var names = [UInt64: String]()
    private(set) var stringLabels = StringLabels([])
    private var stringTable = [SymbolRow]()
    private var stringsByAddress = [UInt64: String]()
    // The graph, linear listing and Strings window share one index per open file.
    // Page large tables so an individual r2pipe response stays bounded.
    private lazy var indexStrings: Result<Void, Error> = Result {
        let count = Int(try text("izc")) ?? 0
        let pageSize = 16_384
        var result = [SymbolRow]()
        for skip in stride(from: 0, to: max(1, count), by: pageSize) {
            let page = try rows(count > pageSize ? "izj \(skip) \(pageSize)" : "izj")
            for row in page {
                guard let address = row.value("vaddr") else { continue }
                let detail = [row.text("type"), row.text("section")].filter { !$0.isEmpty }.joined(separator: "  ")
                result.append(SymbolRow(address: address, name: row.text("string"), detail: detail))
            }
            if page.count != pageSize { break }
        }
        let reserved = Set(names.values).union(sections.map(\.shortName))
        stringLabels = StringLabels(result, reserved: reserved)
        for i in result.indices { result[i].label = stringLabels[result[i].address] }
        stringTable = result
        stringsByAddress = Dictionary(result.lazy.filter { !$0.name.isEmpty }.map { ($0.address, $0.name) },
                                      uniquingKeysWith: { first, _ in first })
    }

    func allStrings() throws -> [SymbolRow] {
        try indexStrings.get()
        return stringTable
    }

    // ADI labels are annotations on data addresses, separate from radare2's
    // function names. Never put a user label into an r2 command or string bytes.
    func setStringName(at address: UInt64, to name: String) throws {
        try indexStrings.get()
        // A saved short or interior string may not be in the original izj table.
        guard literal(at: address, typed: true) != nil else { throw StringLabels.Issue.unknown }
        try stringLabels.rename(at: address, to: name)
    }

    @discardableResult
    func relabelStrings() -> [SymbolRow] {
        for index in stringTable.indices {
            stringTable[index].label = stringLabels[stringTable[index].address]
        }
        return stringTable
    }

    func checkFunctionName(_ name: String) throws {
        let display = FunctionInfo.displayName(for: name)
        if stringLabels.owns(display) { throw StringLabels.Issue.taken(display) }
    }

    func recordFunctionName(_ name: String, at address: UInt64) {
        let display = FunctionInfo.displayName(for: name)
        renamedFunctions[address] = display
        names[address] = display
        stringLabels.reserve(display)
    }
    private var missingStrings = Set<UInt64>()
    var localTypes = [LocalDeclaration]()
    var prototypes = [UInt64: FunctionDeclaration]()
    var variableNames = [UInt64: [VariableNameEdit]]()
    var stackDependencies = [UInt64: [Int: Set<String>]]()
    var createdStackSlots = [UInt64: Set<Int>]()
    var frameTypes = [UInt64: [StackNameEdit.Slot: FrameTypeEdit]]()
    var temporaryTypes = [UInt64: [TemporaryBinding: TemporaryTypeEdit]]()
    private lazy var hasLocalTyping = (try? text("e~r2ghidra.r2ida").contains("r2ghidra.r2ida")) == true
    var editedComments = Set<UInt64>()

    let projectDirectory: URL?
    private var breakpointActions = [UInt64: NativeProject.Actions]()

    init(url: URL, projects: Bool) throws {
        let environment = ProcessInfo.processInfo.environment
        binary = url.absoluteURL
        kuna = KunaJob.locate(in: environment)
        process.executableURL = try RadareExecutable.locate(in: environment)
        #if os(macOS)
        if let plugins = Bundle.main.builtInPlugInsURL,
           FileManager.default.fileExists(atPath: plugins.appendingPathComponent("core_ghidra.dylib").path) {
            var child = environment
            child["R2_LIBR_PLUGINS"] = plugins.path
            process.environment = child
        }
        #endif
        // Ordinary analysis uses -S, which prohibits prj save and ACP.
        // Project export and opt-in AI sessions keep the binary read-only,
        // disable startup scripts and sandbox the native project loader.
        // r2 6.2.6 treats "--" as opening a session without a file. Pass
        // the absolute filename as one argv element, never a shell command.
        let path = url.absoluteURL.path
        guard ExecutableSearch.isAbsolute(path) else { throw EngineError("Choose a local binary file.") }
        if projects {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            projectDirectory = folder
            process.currentDirectoryURL = folder
        } else { projectDirectory = nil }
        process.arguments = [projects ? "-Nq0" : "-Nq0S", "-e", "scr.color=0", "-e", "bin.relocs.apply=true",
                             "-e", "prj.sandbox=true", path]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        input.preventBrokenPipeSignal()
        try process.run()
    }

    deinit {
        stop()
        if let projectDirectory {
            // Windows keeps the working directory locked until the process exits.
            #if os(Windows)
            if process.isRunning {
                DispatchQueue.global(qos: .utility).async { [process] in
                    process.waitUntilExit()
                    try? FileManager.default.removeItem(at: projectDirectory)
                }
                return
            }
            #endif
            try? FileManager.default.removeItem(at: projectDirectory)
        }
    }

    func stop(waitForExit: Bool = false) {
        guard process.isRunning else { return }
        process.terminate()
        #if os(Windows)
        // Only Windows needs the process to exit before unlinking the input.
        if waitForExit { process.waitUntilExit() }
        #endif
    }

    // r2 -0 emits one NUL-terminated frame at launch, then one per command.
    private func receive() throws -> Data {
        var result = Data()
        while true {
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty else {
                throw EngineError("Radare2 closed the analysis session. Try reopening the file.")
            }
            guard result.count + chunk.count <= 128 * 1024 * 1024 else {
                stop()
                throw EngineError("The radare2 response exceeded 128 MiB. Analysis stopped.")
            }
            if chunk.last == 0 {
                result.append(chunk.dropLast())
                return result
            }
            result.append(chunk)
        }
    }

    @discardableResult
    func command(_ command: String) throws -> Data {
        guard process.isRunning else { throw CancellationError() }
        try input.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8))
        return try receive()
    }

    func text(_ command: String) throws -> String {
        String(decoding: try self.command(command), as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    fileprivate func json(_ command: String) throws -> Any {
        let data = try self.command(command)
        do {
            return try JSONSerialization.jsonObject(with: data)
        } catch {
            throw EngineError("Radare2 returned invalid data for \(command).")
        }
    }

    func rows(_ command: String) throws -> [Row] {
        try json(command) as? [Row] ?? []
    }

    func function(at address: UInt64) throws -> Row? {
        try rows("afij @ \(address)").first
    }
}

private extension Session {
    struct Frame {
        var entries: [(slot: StackNameEdit.Slot, name: String)] = []
        var names = [String]()
        var registerTypes = Set<String>()
        var originalTypes = [String: String]()
        var overrides = [String: String]()

        var variables: [StackVariable] {
            entries.map { StackVariable(name: $0.name, base: $0.slot.base, offset: $0.slot.offset, type: overrides[$0.name]) }
        }

        func slot(named name: String) -> StackNameEdit.Slot? {
            guard names.filter({ $0 == name }).count == 1,
                  let slot = entries.first(where: { $0.name == name })?.slot,
                  entries.filter({ $0.slot == slot }).count == 1 else { return nil }
            return slot
        }
    }

    func frame(at address: UInt64, incomingSP: Bool = false) throws -> Frame {
        let mode = incomingSP ? " @e:anal.vars.newstack=true" : ""
        guard let data = try json("afvj @ \(address)\(mode)") as? Row else {
            throw TypeIssue("Could not read this function’s stack frame.")
        }
        var frame = Frame()
        for group in ["bp", "sp", "reg"] {
            for row in data.rows(group) {
                let name = row.text("name")
                guard !name.isEmpty else { continue }
                frame.names.append(name)
                if group == "reg" {
                    frame.registerTypes.insert(row.text("type"))
                    continue
                }
                guard let ref = row["ref"] as? Row, !ref.text("base").isEmpty,
                      let offset = ref["offset"] as? NSNumber else { continue }
                let slot = StackNameEdit.Slot(function: address, group: group, base: ref.text("base"),
                                              offset: offset.int64Value)
                frame.entries.append((slot, name))
                frame.originalTypes[name] = row.text("type")
                frame.overrides[name] = frameTypes[address]?[slot]?.type
            }
        }
        return frame
    }

    func renameStack(at address: UInt64, from old: String, to name: String,
                     expecting expected: StackNameEdit.Slot?) throws -> StackNameEdit {
        try CType.name(old)
        try CType.renameIdentifier(name)
        guard !AssemblyOperands.isRegister(name) else { throw TypeIssue("Choose a name other than a register.") }
        guard try function(at: address)?.address == address else { throw TypeIssue("Choose an analyzed function.") }
        let before = try frame(at: address)
        guard let slot = before.slot(named: old), expected == nil || slot == expected else {
            throw TypeIssue("The selected stack variable has changed. Select it again in ADI View.")
        }
        guard !before.names.contains(name) else {
            throw TypeIssue("This name already belongs to another variable in the function.")
        }
        try command("afvn \(name) \(old) @ \(address)")
        guard let after = try? frame(at: address), after.slot(named: name) == slot, !after.names.contains(old) else {
            _ = try? command("afvn \(old) \(name) @ \(address)")
            throw TypeIssue("Radare2 could not rename this stack variable.")
        }
        frameTypes[address]?[slot]?.name = name
        return StackNameEdit(slot: slot, original: old, name: name)
    }

    func memberOwners() throws -> MemberOwners {
        MemberOwners(aliases: try json("ttj") as? [String: String] ?? [:])
    }

    func memberDeclaration(_ owner: String) throws -> LocalDeclaration {
        try CType.name(owner)
        if let local = localTypes.first(where: { $0.name == owner }) { return local }
        let kind = try text("tk \(owner)")
        guard kind == "struct" || kind == "union" else {
            throw TypeIssue("No struct or union definition was found for \(owner).")
        }
        return try liveDeclaration(owner, kind: kind)
    }

    func liveDeclaration(_ name: String, kind: String) throws -> LocalDeclaration {
        try CType.name(name)
        let commands = ["struct": "tsc", "union": "tuc", "enum": "tec", "typedef": "ttc"]
        guard let command = commands[kind] else { throw TypeIssue("Define \(name) in Local Types first.") }
        let record = try LocalDeclaration(text("\(command) \(name)"))
        guard record.name == name, record.kind == kind else { throw TypeIssue("Could not read \(name).") }
        return record
    }

    func setImportedMemberType(_ name: String, in record: LocalDeclaration, to updated: LocalDeclaration,
                               owners: Set<String>, restoring saved: ImportedMemberType? = nil) throws {
        let owner = record.name, kind = record.kind
        guard !localTypes.contains(where: { $0.name == owner }),
              let index = record.members.firstIndex(of: name), updated.members == record.members else {
            throw TypeIssue("The layout of \(owner) has changed.")
        }
        let key = "\(kind).\(owner).\(name)"
        let original = try text("tk \(key)")
        let parts = original.components(separatedBy: ",")
        let old = TypeDraft.Form.from(record).rows[index]
        let new = TypeDraft.Form.from(updated).rows[index]
        // Use only parsed identifiers, types and numeric storage metadata in r2.
        guard parts.count == 3, parts[0] == old.type, UInt64(parts[1]) != nil,
              parts[2] == (old.value.isEmpty ? "0" : old.value) else {
            throw TypeIssue("This imported field has an unsupported storage layout.")
        }
        var overrides = importedRecords[owner]?.edits ?? []
        let initial = overrides.first { $0.index == index }?.descriptor ?? original
        let change = ImportedMemberType(owner: owner, kind: kind, index: index, name: name,
                                        descriptor: initial, type: try updated.memberType(name))
        guard saved == nil || saved == change else { throw TypeIssue("The original field layout changed.") }
        for dependency in updated.dependencies.subtracting(record.dependencies) { try checkDependency(dependency) }
        let descriptor = "\(new.type),\(parts[1]),\(new.value.isEmpty ? "0" : new.value)"
        let query = kind == "struct" ? "tsj" : "tuj"
        func layout() throws -> [TypeInfo.Member] {
            let row = try json("\(query) \(owner)") as? Row
            let members = row?.recordMembers(owner: owner) ?? []
            guard members.map(\.key.name) == record.members else {
                throw TypeIssue("Cannot verify the imported layout of \(owner).")
            }
            return members
        }
        let before = try layout()
        do {
            try command("tk \(key)=\(descriptor)")
            guard try text("tk \(key)") == descriptor, try layout() == before,
                  try memberDeclaration(owner).source == updated.source else {
                throw TypeIssue("Keep the imported field at its original size of \(before[index].size) bytes.")
            }
        } catch {
            try command("tk \(key)=\(original)")
            throw error
        }
        overrides.removeAll { $0.index == index }
        if descriptor != initial { overrides.append(change) }
        importedRecords[owner] = overrides.isEmpty ? nil :
            KunaRecordOverride(declaration: updated, owners: owners, edits: overrides)
    }

    /// Y in pseudocode can create a BP binding for a Ghidra local measured
    /// from the incoming SP. Project only those bindings, never a real BP
    /// variable that happens to have the same displacement.
    func displayFrame(at address: UInt64) throws -> Frame {
        var result = try frame(at: address)
        guard isARM64, let created = createdStackSlots[address], !created.isEmpty,
              let incoming = try? frame(at: address, incomingSP: true) else { return result }
        for (slot, name) in result.entries where slot.group == "bp" && created.contains(Int(slot.offset)) {
            let matches = incoming.entries.filter { $0.slot.group == "sp" && $0.slot.offset == slot.offset }
            guard matches.count == 1, let sp = matches.first, incoming.slot(named: sp.name) == sp.slot,
                  result.slot(named: sp.name)?.group == "sp" else { continue }
            result.originalTypes[sp.name] = result.originalTypes[name]
        }
        return result
    }

    struct AssemblyFrame {
        let start: UInt64
        let size: UInt64?
        let variables: [StackVariable]
        let names: Set<String>
        let overrides: [String: String]
        var members = StackMembers()
        var pointers = PointerMembers()
    }

    /// Resolve each layout once for the whole listing or graph. The same
    /// offsets drive Local Types, including padding and imported debug layouts.
    func assemblyFrame(for function: Row, linear: Bool = false) -> AssemblyFrame? {
        guard let address = function.address, let frame = try? displayFrame(at: address) else { return nil }
        var result = AssemblyFrame(start: address, size: linear ? function.number("size") : nil, variables: frame.variables,
                                   names: Set(frame.entries.map(\.name)), overrides: frame.overrides)
        let types = frame.originalTypes.merging(frame.overrides) { _, edit in edit }
        let stackTypes = Set(types.values)
        var spellings = stackTypes
        let allowPointers = isARM64 && hasR2Ghidra && function.fitsGraph
        if allowPointers {
            // afs updates the prototype but afvj can retain the original
            // argument types and names. Prefer the edited declaration.
            let signature = prototypes[address] ?? (try? FunctionDeclaration(function.functionSignature))
            if let signature { spellings.formUnion(signature.parameters.map(\.type)) }
            else { spellings.formUnion(frame.registerTypes) }
            if let edits = temporaryTypes[address] { spellings.formUnion(edits.values.map(\.type)) }
        }
        var values = [String: String]()
        var pointers = Set<String>()
        for type in spellings {
            guard let assignment = try? TemporaryAssignment(type) else { continue }
            if assignment.depth == 0, stackTypes.contains(type) { values[type] = assignment.base }
            if assignment.depth == 1, allowPointers { pointers.insert(assignment.base) }
        }
        let layouts = structureLayouts(for: pointers.union(values.values))
        guard !layouts.isEmpty else { return result }
        for variable in result.variables {
            let fields = types[variable.name].flatMap { values[$0] }.flatMap { layouts[$0] }
            guard fields != nil || variable.type != nil,
                  let slot = frame.slot(named: variable.name), (try? CType.name(variable.name)) != nil else { continue }
            if slot.group == "bp", createdStackSlots[address]?.contains(Int(slot.offset)) == true,
               variable.type == nil { continue }
            result.members.add(variable, members: fields ?? [])
        }
        // Ordinary untyped functions stay on the disassembly-only path.
        let fields = pointers.flatMap { layouts[$0] ?? [] }
        if !fields.isEmpty, let code = try? decompile(at: address) {
            result.pointers = PointerMembers(code.pointerAccesses, fields: fields)
        }
        return result
    }

    private func structureLayouts(for bases: Set<String>) -> [String: [TypeInfo.Member]] {
        var layouts = [String: [TypeInfo.Member]]()
        lazy var owners = try? memberOwners()
        // Some valid layouts (e.g. bare "unsigned") have no r2 print format.
        // Their fields are present in the catalog but absent from tsj <name>.
        lazy var catalog = try? rows("tsj")
        for base in bases {
            guard (try? CType.name(base)) != nil, let kind = try? text("tk \(base)") else { continue }
            let tag: String
            switch kind {
            case "struct": tag = base
            case "typedef":
                // The alias target may come directly from the input's debug data.
                guard let target = owners?.canonical(base), target != base,
                      (try? CType.name(target)) != nil, (try? text("tk \(target)")) == "struct" else { continue }
                tag = target
            default: continue
            }
            let detail = try? json("tsj \(tag)") as? Row
            guard let row = detail ?? catalog?.first(where: { $0.text("name") == tag }),
                  row.text("name") == tag else { continue }
            layouts[base] = row.recordMembers(owner: base)
        }
        return layouts
    }

    /// Keep the backend's field descriptor intact, including array sizes and
    /// explicit offsets. Only validated identifiers and a computed list index
    /// enter commands. The descriptor is copied by key within the session.
    func renameImportedMember(owner: String, from old: String, to new: String,
                              restoring saved: ImportedMemberEdit? = nil) throws -> ImportedMemberEdit {
        try CType.name(owner)
        try CType.name(old)
        try CType.renameIdentifier(new)
        let kind = try text("tk \(owner)")
        guard kind == "struct" || kind == "union" else {
            throw TypeIssue("No struct or union definition was found for \(owner).")
        }
        let key = "\(kind).\(owner)"
        var members = try text("tk \(key)").components(separatedBy: ",")
        guard let index = members.firstIndex(of: old), members.lastIndex(of: old) == index else {
            throw TypeIssue("The member \(owner).\(old) no longer has a unique definition.")
        }
        guard !members.contains(new), try text("tk \(key).\(new)").isEmpty else {
            throw TypeIssue("Duplicate member “\(new)” in \(owner).")
        }
        let descriptor = try text("tk \(key).\(old)")
        // Renames replay before type changes. Retain the initial descriptor
        // even when the member was retyped before it was renamed.
        var record = importedRecords[owner]
        let initial = record?.edits.first { $0.index == index }?.descriptor ?? descriptor
        try record?.rename(old, to: new, index: index)
        let edit = ImportedMemberEdit(owner: owner, kind: kind, index: index, descriptor: initial,
                                      original: old, name: new)
        guard !descriptor.isEmpty, saved == nil || saved == edit else {
            throw TypeIssue("The layout of \(owner) has changed.")
        }
        let owners = try memberOwners().related(to: owner)
        members[index] = new
        try command("tk \(key).\(new)=$\(key).\(old)")
        do {
            guard try text("tk \(key).\(new)") == descriptor else {
                throw TypeIssue("Could not preserve the type and offset of \(owner).\(old).")
            }
            try command("tk [\(index)]\(key)=\(new)")
            guard try text("tk \(key)") == members.joined(separator: ",") else {
                throw TypeIssue("Radare2 did not accept the new member name.")
            }
            try command("tk \(key).\(old)=")
            importedRecords[owner] = record
            kunaMemberNames.record(edit, owners: owners)
            return edit
        } catch {
            _ = try? command("tk [\(index)]\(key)=\(old)")
            _ = try? command("tk \(key).\(new)=")
            throw error
        }
    }

    func signature(at address: UInt64) throws -> String {
        guard let function = try function(at: address), function.address == address else {
            throw TypeIssue("Choose an analyzed function.")
        }
        // Inferred signatures in afij can omit the return type. The text
        // prototype includes it even for binaries with no debug information.
        let signature = function.functionSignature
        if (try? FunctionDeclaration(signature)) != nil { return signature }
        return try text("afs @ \(address)")
    }

    func typeTargets(at address: UInt64) throws -> [TypeTarget] {
        let baseline = try pseudocode(at: address)
        return try targets(at: address, baseline: baseline)
    }

    func displayTargets(_ targets: [TypeTarget], at address: UInt64) -> [TypeTarget] {
        guard let names = variableNames[address]?.resolved(in: targets) else { return targets }
        return targets.map { item in
            guard let name = names[item.name] else { return item }
            var result = item
            result.originalName = item.name
            result.name = name
            return result
        }
    }

    func registerTypeTarget(at start: UInt64, selection: RegisterSelection) throws -> TypeTarget {
        guard hasR2Ghidra else { throw TypeIssue("Install r2ghidra to set a register’s type.") }
        guard isARM64, RegisterSelection.supports(selection.name),
              let owner = try function(at: selection.address), owner.address == start, owner.fitsGraph else {
            throw TypeIssue("Select an ARM64 register in the current function.")
        }
        // References in the high variables and operations belong to one XML snapshot.
        let baseline = try pseudocode(at: start)
        let xml = try ghidraXML(at: start)
        let items = try targets(at: start, baseline: baseline, xml: xml)
        let body = try json("pdfj @ \(start)") as? Row
        guard let item = selection.resolve(xml: xml, targets: items, rows: body?.rows("ops") ?? []),
              item.storage != .result, item.storage != .temporary || item.binding != nil,
              let index = items.firstIndex(of: item) else {
            throw TypeIssue("Couldn’t link \(selection.name) at \(selection.address.r2Address) to a single variable. Select another use of the register or press Y on the variable in pseudocode.")
        }
        return displayTargets(items, at: start)[index]
    }

    /// A displayed SP displacement is relative to the allocated frame. Ask r2
    /// for its incoming-SP delta instead of interpreting the variable suffix.
    /// A BP slot already claimed by a different variable wins over a numerical
    /// coincidence (for example the saved x29 pair in ARM64 count_words).
    func localIndex(for slot: StackNameEdit.Slot, name: String, in current: Frame, xml: String,
                    targets: [TypeTarget], code: DecompiledFunction) -> Int? {
        guard current.slot(named: name) == slot,
              let tag = xml.range(of: #"<prototype\b[^>]*\bextrapop="[0-9]+""#, options: .regularExpression),
              let digits = xml[tag].split(separator: "\"").last, let pop = Int32(digits) else { return nil }
        let delta: Int64
        if slot.group == "sp" {
            guard let raw = try? frame(at: slot.function, incomingSP: true).slot(named: name),
                  raw.group == slot.group, raw.base == slot.base else { return nil }
            delta = raw.offset
        } else {
            delta = slot.offset
        }
        guard let base = Int32(exactly: delta) else { return nil }
        let offset = Int(base) - Int(pop)
        let indices = targets.indices.filter { targets[$0].storage == .stack(offset) }
        guard indices.count == 1, let index = indices.first, code.declarations[targets[index].name] != nil else { return nil }
        let local = targets[index].name
        if slot.group == "bp" {
            guard local == name else { return nil }
        } else if let bp = current.entries.first(where: { $0.slot.group == "bp" && $0.slot.offset == delta }) {
            // A previous Y in pseudocode can already have installed this local.
            guard bp.name == local, createdStackSlots[slot.function]?.contains(Int(base)) == true else { return nil }
        } else if current.names.contains(local) {
            return nil
        }
        return index
    }

    func targets(at address: UInt64, baseline: DecompiledFunction, xml snapshot: String? = nil) throws -> [TypeTarget] {
        let signature = try signature(at: address)
        let xml = try snapshot ?? ghidraXML(at: address)
        var targets = TypeTarget.collect(signature: signature, xml: xml)
        let known = Set(targets.map(\.name))
        for name in baseline.variables.subtracting(known).sorted() {
            targets.append(TypeTarget(name: name, type: "Inferred", storage: .temporary))
        }
        if let slots = frameTypes[address], let current = try? frame(at: address) {
            for edit in slots.values {
                guard let i = localIndex(for: edit.slot, name: edit.name, in: current, xml: xml,
                                         targets: targets, code: baseline) else { continue }
                targets[i].frameEdit = edit
                targets[i].type = edit.type
                targets[i].hasOverride = true
            }
        }
        let assigned = temporaryTypes[address] ?? [:]
        lazy var digest = baseline.snapshotDigest
        for i in targets.indices where targets[i].storage == .temporary {
            if targets[i].binding == nil, baseline.variables.contains(targets[i].name) {
                targets[i].binding = .snapshot(name: targets[i].name, digest: digest)
            }
            if let key = targets[i].binding, let edit = assigned[key] {
                targets[i].type = edit.type
                targets[i].hasOverride = true
            }
        }
        return targets
    }

    func setTemporaryType(_ edit: TemporaryTypeEdit, targets: [TypeTarget], restoring: Bool) throws {
        let assignment = try edit.validated()
        guard ["struct", "union", "typedef"].contains(try text("tk \(assignment.base)")) else {
            throw TypeIssue("Define \(assignment.base) before using it.")
        }
        let matches = targets.filter { $0.binding == edit.binding && $0.storage == .temporary }
        guard matches.count == 1, let local = matches.first, restoring || local.name == edit.name else {
            throw TypeIssue("The selected temporary no longer has a unique match in this function.")
        }
        try CType.name(local.name)
        temporaryTypes[edit.function, default: [:]][edit.binding] = edit
    }

    func editKuna(_ job: KunaJob, _ inferred: DecompiledFunction, at address: UInt64, on target: TypeTarget,
                  change: (inout KunaEdit) throws -> Void) throws -> KunaUpdate {
        guard let id = target.kuna else {
            throw TypeIssue("The Kuna variable has changed. Select it again in pseudocode.")
        }
        var edits = kunaEdits[address] ?? []
        var edit = edits.first { $0.identity == id } ?? KunaEdit(identity: id, original: target.sourceName)
        try change(&edit)
        edits.removeAll { $0.identity == id }
        if edit.type != nil || edit.name != nil { edits.append(edit) }
        let result = try renderKuna(job, inferred, at: address, edits: edits)
        guard let updated = result.kunaTarget(id) else { throw TypeIssue("Kuna could not identify the edited variable.") }
        kunaEdits[address] = edits.isEmpty ? nil : edits
        return KunaUpdate(name: updated.name, edits: edits, code: result)
    }

    func inferKuna(_ job: KunaJob, at address: UInt64) throws -> DecompiledFunction {
        guard let kuna else { throw EngineError(DecompilerBackend.kuna.unavailableMessage) }
        var code = try job.run(executable: kuna, binary: binary, address: address, names: renamedFunctions,
                               declarations: localTypes)
        try kunaMemberNames.apply(to: &code)
        return code
    }

    func checkKunaPrototype(_ declaration: FunctionDeclaration, at address: UInt64, caller: UInt64?,
                            locals: [KunaEdit], job: KunaJob) throws {
        let candidate = (address, declaration)
        if let caller, caller != address {
            let inferred = try inferKuna(job, at: caller)
            guard inferred.kunaFunctions(including: caller).contains(address) else {
                throw TypeIssue("The selected call has changed. Select it again in pseudocode.")
            }
            _ = try renderKuna(job, inferred, at: caller, edits: kunaEdits[caller] ?? [], replacing: candidate)
            // Imported functions can be represented by a slot without a body.
            if let name = try function(at: address)?.text("name"),
               name.hasPrefix("sym.imp.") || name.hasPrefix("imp.") { return }
        }
        let inferred = try inferKuna(job, at: address)
        _ = try renderKuna(job, inferred, at: address, edits: locals, replacing: candidate)
    }

    func renderKuna(_ job: KunaJob, _ inferred: DecompiledFunction, at address: UInt64,
                    edits: [KunaEdit], replacing candidate: (address: UInt64, declaration: FunctionDeclaration)? = nil,
                    allowUnresolved: Bool = false)
        throws -> DecompiledFunction {
        guard let kuna else { throw EngineError(DecompilerBackend.kuna.unavailableMessage) }
        var functions = [UInt64: FunctionDeclaration]()
        var required = Set<String>()
        if candidate != nil || !prototypes.isEmpty {
            for target in inferred.kunaFunctions(including: address).sorted() {
                let declaration = candidate?.address == target ? candidate?.declaration : prototypes[target]
                guard let declaration else { continue }
                functions[target] = declaration
                required.formUnion(declaration.dependencies)
            }
        }
        let plan = try KunaRecordPlan(records: importedRecords, code: inferred,
                                      dependencies: required.union(edits.flatMap(\.dependencies)),
                                      hasPrototype: functions[address] != nil)
        if let signature = plan.returnPrototype {
            functions[address] = signature
            required.formUnion(signature.dependencies)
        }
        for definition in plan.definitions { required.formUnion(definition.dependencies) }
        let signatures = functions.sorted { $0.key < $1.key }.map {
            $0.value.kunaAssertion(at: $0.key, typeNames: plan.privateNames)
        }
        func run(_ directives: [String], _ dependencies: Set<String>, _ targets: [TypeTarget]) throws -> DecompiledFunction {
            let requiredTypes = required.union(dependencies).subtracting(plan.privateNames.keys)
            let declarations = try kunaDeclarations(for: requiredTypes, in: inferred)
            let definitions = (declarations + plan.definitions).map {
                "typedef " + $0.source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
            let supplied = declarations + plan.layouts
            var code = try job.run(executable: kuna, binary: binary, address: address, names: renamedFunctions,
                                   declarations: supplied, assertions: definitions + signatures + plan.applying(directives),
                                   inferredTargets: targets, typeNames: plan.publicNames)
            try kunaMemberNames.apply(to: &code, supplied: supplied)
            return code
        }
        // Calling conventions and argument types can change which locals
        // exist. Resolve local overrides against that new variable table.
        var baseline = inferred
        var appliedPrototypes = false
        do {
            if !signatures.isEmpty || !plan.bindings.isEmpty { baseline = try run([], [], []) }
            appliedPrototypes = true
            return try baseline.renderingKunaEdits(edits, retype: run)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard allowUnresolved else { throw error }
            // A stale local in another caller shouldn't hide the new call
            // signature. Keep the last successful pass usable for reset.
            baseline.unresolvedTypes = Set(edits.map(\.original))
            if !appliedPrototypes {
                baseline.unresolvedTypes.formUnion(plan.privateNames.keys)
                for target in inferred.kunaFunctions(including: address) {
                    if let prototype = prototypes[target] { baseline.unresolvedTypes.insert(prototype.name) }
                }
            }
            baseline.hasMemberMetadata = false
            for i in baseline.kunaTargets.indices {
                baseline.kunaTargets[i].hasOverride = edits.contains {
                    $0.identity == baseline.kunaTargets[i].kuna && $0.type != nil
                }
            }
            return baseline
        }
    }

    /// Send only the transitive dependencies of this function's assignments.
    /// Imported definitions go through the same grammar as user-defined types.
    private func kunaDeclarations(for names: Set<String>, in inferred: DecompiledFunction) throws -> [LocalDeclaration] {
        guard !names.isEmpty else { return [] }
        let local = Dictionary(uniqueKeysWithValues: localTypes.map { ($0.name, $0) })
        // Kuna rejects attempts to redefine types it already loaded from
        // debug information, including typedefs of anonymous structures.
        var knownRecords = Set(inferred.memberReferences.keys.map(\.owner))
        knownRecords.formUnion(inferred.kunaTargets.compactMap { try? TemporaryAssignment($0.type).base })
        var result = [LocalDeclaration]()
        var seen = Set<String>()
        func include(_ name: String, depth: Int) throws {
            guard seen.insert(name).inserted else { return }
            guard depth < 64 else { throw TypeIssue("The layout of \(name) is too deeply nested.") }
            try CType.name(name)
            let declaration: LocalDeclaration
            if let defined = local[name] {
                declaration = defined
            } else {
                if knownRecords.contains(name) { return }
                let kind = try text("tk \(name)")
                if kind == "type" {
                    // Kuna does not include stdint.h in its C parser.
                    let widths = [8: "char", 16: "short", 32: "int", 64: "long long"]
                    guard let scalar = widths.first(where: { ["int\($0.key)_t", "uint\($0.key)_t"].contains(name) }) else {
                        return
                    }
                    let prefix = name.hasPrefix("u") ? "unsigned " : ""
                    declaration = try LocalDeclaration("typedef \(prefix)\(scalar.value) \(name);")
                } else {
                    declaration = try liveDeclaration(name, kind: kind)
                }
            }
            for dependency in declaration.dependencies.sorted() { try include(dependency, depth: depth + 1) }
            result.append(declaration)
        }
        for name in names.sorted() { try include(name, depth: 0) }
        return result
    }

    func pdc(_ mode: String, at address: UInt64, using backend: DecompilerBackend = .r2ghidra) -> String {
        backend.request(mode, at: address, canRoute: canRoutePlugins)
    }

    func ghidraXML(at address: UInt64) throws -> String {
        try text(pdc("x", at: address))
    }

    func annotatedCode(_ result: Row, at address: UInt64) -> DecompiledFunction {
        let source = result.text("code")
        var fields = result["r2ida_fields"] as? [Row]
        if fields == nil {
            if !source.contains("->") && !source.contains(".") {
                fields = []
            } else if let xml = try? ghidraXML(at: address) {
                fields = MemberXML.fields(in: xml, source: source)
            }
        }
        return DecompiledFunction(source: source, annotations: result.rows("annotations"), fields: fields)
    }

    func pseudocode(at address: UInt64, using backend: DecompilerBackend = .r2ghidra) throws -> DecompiledFunction {
        guard decompilers.contains(backend) else { throw EngineError(backend.unavailableMessage) }
        if let result = try? json(pdc("j", at: address, using: backend)) as? Row,
           !result.text("code").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if backend == .r2ghidra { return annotatedCode(result, at: address) }
            return DecompiledFunction(source: result.text("code"), annotations: result.rows("annotations"))
        }
        let source = try text(pdc("", at: address, using: backend))
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !source.hasPrefix("You need to install"), !source.hasPrefix("Usage:"), !source.hasPrefix("ERROR:") else {
            throw EngineError("No pseudocode available from \(backend.title). Select an analyzed function.")
        }
        return DecompiledFunction(code: source, lineAddresses: [:])
    }

    func decompile(at address: UInt64, using backend: DecompilerBackend = .r2ghidra) throws -> DecompiledFunction {
        let baseline: DecompiledFunction
        do {
            baseline = try pseudocode(at: address, using: backend)
        } catch is EngineError where backend != .pdc {
            var fallback = try pseudocode(at: address, using: .pdc)
            fallback.usedPDCFallback = true
            return fallback
        }
        guard backend == .r2ghidra else { return baseline }
        guard !temporaryTypes.isEmpty || !variableNames.isEmpty || !prototypes.isEmpty || !frameTypes.isEmpty,
              let start = try function(at: address)?.address else { return baseline }
        let needsTargets = temporaryTypes[start] != nil || variableNames[start] != nil || frameTypes[start] != nil
        guard needsTargets || prototypes[start] != nil else { return baseline }
        let targets = needsTargets ? try targets(at: start, baseline: baseline) : []
        return try renderCode(baseline, at: start, targets: targets, edits: variableNames[start] ?? [])
    }

    func renderCode(_ baseline: DecompiledFunction, at start: UInt64, targets: [TypeTarget],
                    edits: [VariableNameEdit]) throws -> DecompiledFunction {
        var code = try typedCode(baseline, at: start, targets: targets)
        if !edits.isEmpty {
            let replacements = edits.resolved(in: targets).filter { code.variables.contains($0.key) }
            try code.displayNames(replacements)
        }

        // DWARF can add a second, automatic prototype as a line comment.
        // Only project the entry's own prototype and never a user comment.
        if (!edits.parameters.isEmpty || prototypes[start] != nil), !editedComments.contains(start), code.code.contains("//"),
           let comment = try? text("CC. @ \(start)"), !comment.contains(where: \.isNewline),
           let prototype = try? FunctionDeclaration(comment), prototype.name == names[start] {
            var lines = code.code.components(separatedBy: "\n")
            if let row = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "//" + comment }) {
                let updated = try prototypes[start]?.prototype(for: prototype.name)
                lines[row] = String(lines[row].dropLast(comment.count)) + edits.displaying(updated.map { $0 + ";" } ?? comment)
                code.code = lines.joined(separator: "\n")
            }
        }
        return code
    }

    /// r2ghidra imports BP variables but ignores SP variables. Provide a
    /// verified BP binding just for pdgj. Never write an aggregate over other
    /// BP slots, since r2 removes variables inside an aggregate's extent.
    func projectFrame(_ target: TypeTarget, edit: FrameTypeEdit, type: TemporaryAssignment,
                      at start: UInt64) throws -> String? {
        let name = target.name
        try CType.name(name)
        let current = try frame(at: start)
        guard current.slot(named: edit.name) == edit.slot else { return nil }
        let delta: Int64
        if edit.slot.group == "sp" {
            guard let raw = try frame(at: start, incomingSP: true).slot(named: edit.name) else { return nil }
            delta = raw.offset
        } else {
            delta = edit.slot.offset
        }
        guard delta < 0, Int32(exactly: delta) != nil else { return nil }
        let bp = current.entries.filter { $0.slot.group == "bp" }
        if type.depth == 0 {
            guard let size = Int32(try text("tss \(type.base)")), size > 0,
                  delta + Int64(size) <= 0,
                  !bp.contains(where: { $0.slot.offset > delta && $0.slot.offset < delta + Int64(size) })
            else { return nil }
        }
        if let existing = bp.first(where: { $0.slot.offset == delta }) {
            var dependencies = Set<String>()
            guard existing.name == name, let raw = current.originalTypes[name],
                  let old = try? CType.type(raw, dependencies: &dependencies), old == raw else { return nil }
            try command("afvt \(name) \(type.type) @ \(start)")
            return "afvt \(name) \(old) @ \(start)"
        }
        guard !current.names.contains(name) else { return nil }
        try command("afvb \(delta) \(name) \(type.type) @ \(start)")
        return "afvb- \(name) @ \(start)"
    }

    /// The native option lives only for one command on this session's serial queue.
    /// Always start with an unmodified symbol map to prevent edits from drifting
    /// to another variable after a prototype or local definition changes.
    func typedCode(_ baseline: DecompiledFunction, at start: UInt64, targets: [TypeTarget]) throws -> DecompiledFunction {
        guard temporaryTypes[start] != nil || frameTypes[start] != nil else { return baseline }
        let edits = temporaryTypes[start] ?? [:]
        var code = baseline
        var fallback = [String: TemporaryAssignment]()
        var options = [String]()
        var pending = Set(edits.keys)
        var unmatched = frameTypes[start] ?? [:]
        var stacked = Set<String>()
        var rollback = [String]()
        defer { for undo in rollback.reversed() { _ = try? command(undo) } }
        for local in targets where local.hasOverride {
            if let edit = local.frameEdit {
                let type = try edit.assignment()
                unmatched[edit.slot] = nil
                fallback[local.name] = type
                if let undo = try projectFrame(local, edit: edit, type: type, at: start) {
                    rollback.append(undo)
                    stacked.insert(local.name)
                }
                continue
            }
            guard let key = local.binding, let edit = edits[key], code.variables.contains(local.name) else { continue }
            pending.remove(key)
            let type = try edit.validated()
            fallback[local.name] = type
            if case .symbol = key { options.append(try type.option(for: local.name)) }
        }
        let option = options.joined(separator: ",")
        if !option.isEmpty, option.utf8.count < 3000, hasLocalTyping {
            try command("e r2ghidra.r2ida=\(option)")
            rollback.append("e r2ghidra.r2ida=")
        }
        if !rollback.isEmpty, let result = try? json(pdc("j", at: start)) as? Row {
            let applied = result["r2ida_typed"] as? [String] ?? []
            let typed = annotatedCode(result, at: start)
            if (!stacked.isEmpty || !applied.isEmpty), fallback.keys.allSatisfy({ typed.declarations[$0] != nil }) {
                code = typed
                for name in applied where fallback[name]?.constant == false { fallback[name] = nil }
                let bytes = Array(typed.code.utf8)
                for name in stacked {
                    guard let range = typed.declarations[name], let type = fallback[name] else { continue }
                    let raw = String(decoding: bytes[range], as: UTF8.self)
                    if raw.filter({ !$0.isWhitespace }) == type.type.filter({ !$0.isWhitespace }) {
                        fallback[name] = nil
                    }
                }
            }
        }
        code.displayTypes(fallback)
        code.annotateFrame(Array(unmatched.values))
        code.unresolvedTypes = Set(pending.compactMap { edits[$0]?.name })
            .union(Set(fallback.keys).subtracting(code.displayOnlyTypes))
        return code
    }

    func writePrototype(_ declaration: FunctionDeclaration, name: String, at address: UInt64) throws {
        let prototype = try declaration.prototype(for: name)
        // Debug symbols may have a separate linked C declaration. r2ghidra
        // reads that type even when afs has updated the address-bound one.
        var linked = try text("tk fcnlink.\(String(address, radix: 16))")
        if name.hasPrefix("sym.imp.") || name.hasPrefix("imp.") {
            let symbol = String(name.dropFirst(name.hasPrefix("sym.imp.") ? 8 : 4))
            if (try? CType.name(symbol)) != nil, try text("tk \(symbol)") == "func" { linked = symbol }
        }
        let mirror = (try? CType.name(linked)) != nil && linked != name
            ? try declaration.prototype(for: linked) : nil
        try command("afs \(prototype) @ \(address)")
        if let mirror { try command("\"td \(mirror);\"") }
    }

    func checkDependency(_ name: String) throws {
        // All keys originate in the validated identifier grammar.
        guard ["type", "struct", "union", "enum", "typedef"].contains(try text("tk \(name)")) else {
            throw TypeIssue("Unknown type “\(name)”. Define it before using it.")
        }
    }

    func install(_ declaration: LocalDeclaration) throws {
        try command(declaration.command)
        let key = declaration.name
        guard try text("tk \(key)") == declaration.kind else {
            throw TypeIssue("Radare2 could not define \(key).")
        }
        if !declaration.members.isEmpty {
            let actual = try text("tk \(declaration.kind).\(key)")
            guard actual == declaration.members.joined(separator: ",") else {
                throw TypeIssue("Radare2 did not accept all members of \(key).")
            }
        }
    }

    func replaceLocalTypes(_ declarations: [LocalDeclaration]) throws {
        let current = Set(localTypes.map(\.name))
        let next = Set(declarations.map(\.name))
        guard next.count == declarations.count else { throw TypeIssue("This type already exists. Select it and choose Edit.") }
        for name in next.subtracting(current) where !(try text("tk \(name)")).isEmpty {
            throw TypeIssue("“\(name)” is already defined. Choose another name.")
        }
        let removed = current.subtracting(next)
        if !removed.isEmpty {
            for record in importedRecords.values where !record.declaration.dependencies.isDisjoint(with: removed) {
                throw TypeIssue("The imported type \(record.declaration.name) still uses this type.")
            }
            for (address, edits) in kunaEdits where edits.contains(where: { !$0.dependencies.isDisjoint(with: removed) }) {
                throw TypeIssue("A Kuna variable at \(address.r2Address) still uses this type.")
            }
        }
        for (address, slots) in frameTypes {
            for edit in slots.values where removed.contains(try edit.assignment().base) {
                throw TypeIssue("The stack variable \(edit.name) at \(address.r2Address) still uses this type.")
            }
        }
        for (address, bindings) in temporaryTypes {
            for edit in bindings.values where removed.contains(try edit.validated().base) {
                throw TypeIssue("The temporary \(edit.name) at \(address.r2Address) still uses this type.")
            }
        }
        for (address, function) in prototypes where !function.dependencies.isDisjoint(with: removed) {
            throw TypeIssue("The prototype at \(address.r2Address) still uses this type.")
        }
        for (address, variables) in stackDependencies where variables.values.contains(where: { !$0.isDisjoint(with: removed) }) {
            throw TypeIssue("A stack variable at \(address.r2Address) still uses this type.")
        }
        var ordered = [LocalDeclaration]()
        var pending = declarations
        var resolved = Set<String>()
        while !pending.isEmpty {
            guard let index = pending.firstIndex(where: { $0.dependencies.intersection(next).isSubset(of: resolved) }) else {
                throw TypeIssue("Circular dependencies between local types.")
            }
            let type = pending.remove(at: index)
            for dependency in type.dependencies.subtracting(next) {
                guard !removed.contains(dependency) else {
                    throw TypeIssue("“\(type.name)” still uses \(dependency). Edit that declaration first.")
                }
                try checkDependency(dependency)
            }
            ordered.append(type)
            resolved.insert(type.name)
        }
        // Unrelated native types can carry explicit offsets that the C editor
        // cannot express. Only rebuild changed definitions and their dependents.
        let previous = Dictionary(uniqueKeysWithValues: localTypes.map { ($0.name, $0.source) })
        var changed = removed
        for type in ordered where previous[type.name] != type.source || !type.dependencies.isDisjoint(with: changed) {
            changed.insert(type.name)
        }
        let replaced = localTypes.filter { changed.contains($0.name) }
        let installing = ordered.filter { changed.contains($0.name) }
        for type in replaced.reversed() { try command("t- \(type.name)") }
        do {
            for type in installing { try install(type) }
            localTypes = ordered
        } catch {
            for type in installing.reversed() { try command("t- \(type.name)") }
            for type in replaced { try install(type) }
            throw error
        }
    }

    func analyze(project: NativeProject?) throws -> BinaryInfo {
        _ = try receive()
        if let project, let projectDirectory {
            let input = projectDirectory.appendingPathComponent("input.rprj")
            try project.sessionData.write(to: input)
            defer { try? FileManager.default.removeItem(at: input) }
            guard try text("prj load input.rprj && ?e loaded") == "loaded" else {
                throw EngineError("Radare2 could not load the project. Check the file and radare2 version.")
            }
            breakpointActions = project.actions
            if !breakpointActions.isEmpty, try !Set(breakpointActions.keys).isSubset(of: breakpointAddresses()) {
                throw EngineError("Radare2 could not restore all breakpoints with actions in this project.")
            }
        }
        let info = try json("ij") as? Row
        guard let core = info?["core"] as? Row else {
            throw EngineError("Radare2 could not load the file.")
        }
        let bin = info?["bin"] as? Row ?? [:]
        let bits = try bin.value("bits").flatMap(Int.init(exactly:)) ?? Int(text("e asm.bits")) ?? 0
        var arch = try bin["arch"] as? String ?? text("e asm.arch")
        if arch == "arm" && bits == 64 { arch = "arm64" }
        if arch == "x86" && bits == 64 { arch = "x86_64" }
        let format: String
        switch bin.text("bintype", default: core.text("format")) {
        case "mach0", "mach064": format = "Mach-O"
        case "elf", "elf64": format = "ELF"
        case "pe", "pe64": format = "PE"
        case "null", "": format = "Raw"
        case let other: format = other
        }

        if project == nil { try command("aaa") }
        sections = try rows("iSj").compactMap { row in
            guard let address = row.value("vaddr") else { return nil }
            return SectionInfo(address: address, name: row.text("name"),
                               size: row.value("vsize") ?? row.number("size"),
                               permissions: row.text("perm"))
        }.sorted { $0.address < $1.address }
        if sections.isEmpty, core.number("size") > 0 {
            sections = [SectionInfo(address: 0, name: "file", size: core.number("size"), permissions: "r--")]
        }

        var seen = Set<UInt64>()
        let functions = try rows("aflj").compactMap { row -> FunctionInfo? in
            guard let address = row.address, seen.insert(address).inserted else { return nil }
            return FunctionInfo(address: address, name: row.text("name"), size: row.number("size"),
                                signature: row.functionSignature)
        }.sorted { $0.address < $1.address }

        let regions = try rows("omj").compactMap { row -> ClosedRange<UInt64>? in
            guard let from = row.value("from"), let to = row.value("to"), from <= to else { return nil }
            return from...to
        }.sorted { $0.lowerBound < $1.lowerBound }
        var mappings = [ClosedRange<UInt64>]()
        for region in regions {
            if let last = mappings.last, (last.upperBound == .max || region.lowerBound <= last.upperBound + 1) {
                mappings[mappings.count - 1] = last.lowerBound...max(last.upperBound, region.upperBound)
            } else { mappings.append(region) }
        }
        let main = functions.first { ["main", "dbg.main", "sym.main", "sym._main", "_main"].contains($0.name) }
        let entry = try rows("iej").first?.value("vaddr")
        let start = main?.address ?? entry ?? functions.first?.address ?? sections.first?.address ?? 0
        isARM64 = arch == "arm64" || arch == "aarch64"
        canRoutePlugins = try text("e cmd.pdc @e:cmd.pdc=pdg") == "pdg"
        let registry = try? json("LDj") as? Row
        let commands = try registry?["decompilers"] as? [String]
            ?? text("e cmd.pdc=?").split(whereSeparator: \.isNewline).map(String.init)
        decompilers = try DecompilerBackend.discover(commands, help: text)
        if kuna != nil { decompilers.insert(.kuna) }
        let symbols = try self.symbols("isj")
        for symbol in symbols where !symbol.name.isEmpty { names[symbol.address] = symbol.name }
        for function in functions { names[function.address] = function.displayName }
        return try BinaryInfo(format: format, arch: arch.isEmpty ? "unknown" : arch, bits: bits,
                              entry: start, functions: functions, sections: sections, imports: imports(),
                              exports: self.symbols("iEj"), symbols: symbols,
                              decompilers: decompilers,
                              mappings: mappings, imageBase: bin.value("baddr"))
    }

    func symbols(_ command: String) throws -> [SymbolRow] {
        try rows(command).compactMap { row in
            guard let address = row.value("vaddr") else { return nil }
            return SymbolRow(address: address, name: row.text("name"), detail: row.text("type"))
        }
    }

    func imports() throws -> [SymbolRow] {
        let imports = try rows("iij")
        var relocations = [String: UInt64]()
        // Data imports often lack a procedure linkage stub. Use the relocation for these.
        if imports.contains(where: { $0.value("plt") == nil }) {
            for row in try rows("irj") {
                if let name = row["name"] as? String { relocations[name] = row.value("vaddr") }
            }
        }
        return imports.map { row in
            let name = row.text("name")
            let address = row.value("plt") ?? row.value("vaddr") ?? relocations[name]
            let detail = row.text("libname", default: row.text("type"))
            return SymbolRow(address: address ?? 0, name: name, detail: address == nil ? "Unresolved" : detail)
        }
    }

    private func listingBounds(at address: UInt64, info: BinaryInfo?) -> ClosedRange<UInt64>? {
        let mapping = info?.mapping(at: address)
        if let info, !info.mappings.isEmpty, mapping == nil { return nil }
        guard let section = sections.first(where: { $0.contains(address) }) else { return mapping }
        let end = section.address + min(section.size - 1, .max - section.address)
        let range = section.address...end
        return mapping.map { range.clamped(to: $0) } ?? range
    }

    func listingPage(from edge: Instruction, direction: ListingDirection, info: BinaryInfo?,
                     combineAddresses: Bool, count: Int = 192) throws -> [Instruction] {
        guard let range = listingBounds(at: edge.address, info: info) else { return [] }
        let size = direction == .later ? max(1, UInt64(edge.bytes.utf8.count / 2)) : 0
        guard size <= range.upperBound - edge.address else { return [] }
        return try window(at: edge.address + size, direction: direction, count: count, range: range,
                          combineAddresses: combineAddresses, info: info)
    }

    /// The address is the first byte to include going forward, or the first
    /// byte already loaded going backward. Keep the two windows disjoint.
    private func window(at address: UInt64, direction: ListingDirection, count: Int, range: ClosedRange<UInt64>,
                        combineAddresses: Bool, info: BinaryInfo?, frame: AssemblyFrame? = nil) throws -> [Instruction] {
        // Read one extra ARM64 word so a page break cannot split ADRP + ADD.
        let lookahead = combineAddresses && isARM64
        let limit = count + (lookahead ? 1 : 0)
        let raw: [Row]
        let bounds: ClosedRange<UInt64>
        switch direction {
        case .earlier:
            guard address > range.lowerBound else { return [] }
            bounds = range.lowerBound...(address - 1)
            let distance = address - range.lowerBound
            if isARM64 {
                let words = min(UInt64(limit), distance / 4)
                guard words > 0 else { return [] }
                raw = try rows("pdj \(words) @ \(address - 4 * words)")
            } else {
                // Let r2 walk instruction boundaries on variable-width targets.
                // A larger temporary block avoids truncating the tail on older r2s.
                let n = min(UInt64(limit), distance)
                raw = try rows("pdj -\(n) @ \(address)!4096")
            }
        case .later:
            bounds = address...range.upperBound
            raw = try rows("pdj \(limit) @ \(address)")
        }
        // pdj can return padding beyond the end of a mapping, or walk
        // forward again when a backward request reaches address zero.
        var lastByte: UInt64?
        let ops = raw.filter { row in
            guard let start = row.address, bounds.contains(start), lastByte.map({ start > $0 }) ?? true else { return false }
            let extent = max(1, row.number("size")) - 1
            guard extent <= bounds.upperBound - start else { return false }
            lastByte = start + extent
            return true
        }
        var lines = decode(ops, combineAddresses: combineAddresses, frame: frame, linearInfo: info)
        if lookahead, ops.count > count {
            if direction == .later, lines.last?.secondAddress == nil { lines.removeLast() }
            if direction == .earlier, lines.first?.secondAddress == nil { lines.removeFirst() }
        }
        return lines
    }

    func listing(at address: UInt64, combineAddresses: Bool, info: BinaryInfo?) throws -> [Instruction] {
        let range = listingBounds(at: address, info: info)
        var instructions = [Instruction]()
        let enclosing = try function(at: address)
        let frame = enclosing.flatMap { assemblyFrame(for: $0, linear: true) }
        if let function = enclosing, function.number("ninstrs") <= 4_000,
           function.number("size") <= 65_536, let start = function.address {
            let body = try json("pdfj @ \(start)") as? Row
            instructions = decode(body?.rows("ops") ?? [], combineAddresses: combineAddresses, frame: frame)
                .sorted { $0.address < $1.address }
        }
        if !instructions.contains(where: { $0.contains(address) }) {
            instructions = try window(at: address, direction: .later, count: 128, range: range ?? 0 ... .max,
                                      combineAddresses: combineAddresses, info: info, frame: frame)
        } else if let last = instructions.last, let range, range.contains(last.address) {
            instructions += try listingPage(from: last, direction: .later, info: info,
                                            combineAddresses: combineAddresses, count: 48)
        }
        if let first = instructions.first, let range, range.contains(first.address) {
            let previous = try listingPage(from: first, direction: .earlier, info: info,
                                           combineAddresses: combineAddresses, count: 24)
            instructions.insert(contentsOf: previous, at: 0)
        }
        var seen = Set<UInt64>()
        return Array(instructions.filter {
            (range?.contains($0.address) ?? true) && seen.insert($0.address).inserted
        }.prefix(4_096))
    }
}

private extension Session {
    func breakpointAddresses() throws -> Set<UInt64> {
        Set(try rows("dbj").compactMap(\.address))
    }

    func projectEdits(in info: BinaryInfo) throws -> Database {
        var edits = try Database(binary: binary)
        edits.breakpoints = try breakpointAddresses()
        for row in try rows("CCj") {
            if let address = row.address { edits.comments[address] = row.text("name") }
        }
        guard let annotations = try ProjectAnnotations.read(using: text) else { return edits }
        edits.stringNames = annotations.stringNames
        edits.variableNames = annotations.variableNames
        edits.kunaEdits = annotations.kunaEdits
        edits.stackNames = annotations.stackNames
        edits.typeEdits = annotations.typeEdits
        editedComments = annotations.commented
        for function in info.functions where annotations.renamed.contains(function.address) {
            edits.names[function.address] = function.name
            recordFunctionName(function.name, at: function.address)
        }
        if var types = edits.typeEdits {
            try restoreProjectTypes(&types, info: info, created: annotations.createdStackSlots ?? [:])
            edits.typeEdits = types
        }
        return edits
    }

    /// The native snapshot is authoritative. Annotations identify the types
    /// ADI owns, but their definitions may have changed in another editor.
    func restoreProjectTypes(_ types: inout TypeEdits, info: BinaryInfo, created: [UInt64: Set<Int>]) throws {
        var seen = Set<String>()
        localTypes = try types.declarations.compactMap { source in
            let name = try LocalDeclaration(source).name
            guard seen.insert(name).inserted else { throw TypeIssue("Duplicate project type \(name).") }
            let kind = try text("tk \(name)")
            // Removed types stay removed. Layouts outside the editable C
            // subset stay in r2 and are never reinstalled from stale text.
            do { return try liveDeclaration(name, kind: kind) }
            catch is TypeIssue { return nil }
        }
        types.declarations = localTypes.map(\.source)
        for function in info.functions where types.signatures[function.address] != nil {
            if let prototype = try? FunctionDeclaration(function.signature) {
                prototypes[function.address] = prototype
                types.signatures[function.address] = function.signature
            }
        }
        var restored = [StackTypeEdit]()
        for edit in types.stackTypes ?? [] {
            let current = try frame(at: edit.function)
            guard let slot = current.slot(named: edit.name), slot.group == "bp",
                  let live = current.originalTypes[edit.name] else { continue }
            var dependencies = Set<String>()
            guard let type = try? CType.type(live, dependencies: &dependencies) else { continue }
            let generated = created[edit.function]?.contains(edit.offset) == true
            if slot.offset != edit.offset {
                // RPRJ can omit the function's BP bias. Re-anchor only ADI's
                // synthetic BP alias with a matching incoming SP slot. Never
                // displace a native variable or override a changed type.
                guard isARM64, generated, type == edit.type, Int32(exactly: edit.offset) != nil,
                      !current.entries.contains(where: { $0.slot.group == "bp" && $0.slot.offset == edit.offset })
                else { continue }
                let incoming = try frame(at: edit.function, incomingSP: true)
                let matches = incoming.entries.filter { $0.slot.group == "sp" && $0.slot.offset == edit.offset }
                guard matches.count == 1 else { continue }
                try CType.name(edit.name)
                try command("afvb- \(edit.name) @ \(edit.function)")
                try command("afvb \(edit.offset) \(edit.name) \(type) @ \(edit.function)")
                let updated = try frame(at: edit.function)
                guard updated.slot(named: edit.name)?.offset == Int64(edit.offset), updated.originalTypes[edit.name] == type else {
                    throw TypeIssue("Could not restore the stack binding for \(edit.name).")
                }
            }
            stackDependencies[edit.function, default: [:]][edit.offset] = dependencies
            if generated { createdStackSlots[edit.function, default: []].insert(edit.offset) }
            restored.append(StackTypeEdit(function: edit.function, name: edit.name, offset: edit.offset, type: type))
        }
        types.stackTypes = restored.isEmpty ? nil : restored
        try restoreProjectMembers(&types)
    }

    /// Kuna reads the original debug records from the binary. Rebuild its
    /// overlays only for saved slots that still match the loaded project.
    func restoreProjectMembers(_ types: inout TypeEdits) throws {
        let names = types.importedMemberEdits ?? []
        let overrides = types.importedMemberTypes ?? []
        guard !names.isEmpty || !overrides.isEmpty else { return }
        let aliases = try memberOwners()
        let renamed = Dictionary(grouping: names, by: \.owner)
        let retyped = Dictionary(grouping: overrides, by: \.owner)
        var validNames = [String: Set<Int>]()
        for owner in Set(renamed.keys).union(retyped.keys) {
            try CType.name(owner)
            guard !localTypes.contains(where: { $0.name == owner }) else { continue }
            let kind = try text("tk \(owner)")
            guard kind == "struct" || kind == "union" else { continue }
            let key = "\(kind).\(owner)"
            let members = try text("tk \(key)").components(separatedBy: ",")
            let owners = aliases.related(to: owner)
            if let changes = retyped[owner], let record = try? liveDeclaration(owner, kind: kind) {
                let valid = try changes.filter { change in
                    guard change.kind == kind, members.indices.contains(change.index),
                          members[change.index] == change.name, record.members == members,
                          try record.memberType(change.name) == change.type else { return false }
                    let original = change.descriptor.components(separatedBy: ",")
                    let live = try text("tk \(key).\(change.name)").components(separatedBy: ",")
                    return original.count == 3 && live.count == 3 && original[1] == live[1]
                }
                if !valid.isEmpty {
                    importedRecords[owner] = KunaRecordOverride(declaration: record, owners: owners, edits: valid)
                }
            }
            // A slot can have several successive renames. Only the final
            // spelling remains in r2, while Kuna needs the first spelling.
            for (index, history) in Dictionary(grouping: renamed[owner] ?? [], by: \.index) {
                guard let last = history.last, members.indices.contains(index), members[index] == last.name,
                      history.allSatisfy({ $0.kind == kind && $0.descriptor == last.descriptor }) else { continue }
                try CType.name(last.name)
                let live = try text("tk \(key).\(last.name)")
                let initial = importedRecords[owner]?.edits.first { $0.index == index }?.descriptor ?? live
                guard !live.isEmpty, initial == last.descriptor else { continue }
                for edit in history {
                    try CType.name(edit.original)
                    try CType.renameIdentifier(edit.name)
                    kunaMemberNames.record(edit, owners: owners)
                    // prj load merges with DWARF. A vacated field can leave
                    // an orphan descriptor that prevents undoing the rename.
                    if !members.contains(edit.original), try text("tk \(key).\(edit.original)") == initial {
                        try command("tk \(key).\(edit.original)=")
                    }
                }
                validNames[owner, default: []].insert(index)
            }
        }
        let keptNames = names.filter { validNames[$0.owner]?.contains($0.index) == true }
        let keptTypes = overrides.filter { importedRecords[$0.owner]?.edits.contains($0) == true }
        types.importedMemberEdits = keptNames.isEmpty ? nil : keptNames
        types.importedMemberTypes = keptTypes.isEmpty ? nil : keptTypes
    }

    func writeProject(_ edits: Database, to file: URL) throws {
        guard let projectDirectory else { throw EngineError("Open a project session to save an RPRJ file.") }
        guard edits.matches(try Database(binary: binary)) else { throw DatabaseError.changed }
        let existing = try breakpointAddresses()
        let wanted = edits.breakpoints ?? []
        for address in existing.subtracting(wanted) { try command("db- \(address)") }
        for address in wanted.subtracting(existing) { try command("db \(address)") }
        guard try breakpointAddresses() == wanted else { throw EngineError("Could not save project breakpoints.") }

        try ProjectAnnotations(edits, createdStackSlots: createdStackSlots).write(using: text)

        // prj save unlinks its destination first. Give it only a generated
        // relative name, then atomically replace the user's file after validation.
        let name = UUID().uuidString + ".rprj"
        let output = projectDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: output) }
        guard try text("prj save \(name) && ?e saved") == "saved",
              let snapshot = try? NativeProject(output), snapshot.binary == binary else {
            throw EngineError("Radare2 could not save this project. Check that your build supports prj save.")
        }
        let retained = breakpointActions.filter { wanted.contains($0.key) }
        try snapshot.restoring(retained).write(to: file, options: .atomic)
        breakpointActions = retained
    }
}

// r2 JSON includes optional keys that depend on the binary format and architecture.
private typealias Row = [String: Any]

private extension Dictionary where Key == String, Value == Any {
    func text(_ key: String, default fallback: String = "") -> String { self[key] as? String ?? fallback }
    func rows(_ key: String) -> [Row] { self[key] as? [Row] ?? [] }
    func value(_ key: String) -> UInt64? {
        guard let n = (self[key] as? NSNumber)?.uint64Value, n != .max else { return nil }
        return n
    }
    func number(_ key: String) -> UInt64 { value(key) ?? 0 }
    var address: UInt64? { value("addr") ?? value("offset") }
    var fitsGraph: Bool { number("nbbs") <= 1_000 && number("ninstrs") <= 5_000 }
    func recordMembers(owner: String) -> [TypeInfo.Member] {
        rows("fields").compactMap { field in
            guard let offset = field.value("offset"), let size = field.value("size") else { return nil }
            return TypeInfo.Member(key: MemberKey(owner: owner, name: field.text("name")),
                                   offset: offset, size: size)
        }
    }
    // aflj and afij annotate an ellipsis with a synthetic type. afs and
    // the C editor both use the ordinary variadic declaration.
    var functionSignature: String {
        text("signature").replacingOccurrences(of: "vararg ...", with: "...")
    }
}

private extension Session {
    /// r2's string index can omit short C strings and references to a suffix.
    /// Only probe a typed string reference or an actual C string section.
    func literal(at address: UInt64, typed: Bool) -> String? {
        _ = indexStrings
        if let literal = stringsByAddress[address] { return literal }
        guard !missingStrings.contains(address),
              let section = sections.first(where: { $0.contains(address) }),
              typed || section.shortName == "__cstring" || section.shortName.hasPrefix(".rodata.str") else {
            return nil
        }
        let count = min(512, section.size - (address - section.address))
        guard let data = try? command("pxj \(count) @ \(address)"),
              let bytes = try? JSONDecoder().decode([UInt8].self, from: data),
              let end = bytes.firstIndex(of: 0), end > 0,
              let value = String(bytes: bytes[..<end], encoding: .utf8),
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) || $0 == "\t" || $0 == "\n" || $0 == "\r" })
        else {
            missingStrings.insert(address)
            return nil
        }
        // Match the escaped backslashes returned by izj.
        let literal = value.replacingOccurrences(of: "\\", with: "\\\\")
        stringsByAddress[address] = literal
        stringTable.append(SymbolRow(address: address, name: literal, detail: "cstring  " + section.shortName,
                                     label: stringLabels.assign(literal, at: address)))
        return literal
    }

    func reference(in row: Row) -> (target: UInt64?, literal: String?) {
        if let jump = row.value("jump") { return (jump, nil) }
        let refs = row.rows("refs")
        // On ARM64 the ADD following ADRP carries the resolved STRN reference.
        // A page base alone is not a reference to the first string on that page.
        let page = row.text("opcode").hasPrefix("adrp ")
        if !page {
            for ref in refs where ref.text("type").hasPrefix("STR") {
                if let address = ref.address, let text = literal(at: address, typed: true) {
                    return (address, text)
                }
            }
        }

        // Some architectures report a data reference or just a decoded pointer.
        // Ignore synthetic stack pointers outside the loaded image.
        var addresses = refs.compactMap(\.address)
        if let pointer = row.value("ptr"), !addresses.contains(pointer) { addresses.append(pointer) }
        var target: UInt64?
        for address in addresses where sections.contains(where: { $0.contains(address) }) {
            if target == nil { target = address }
            if !page, let text = literal(at: address, typed: false) { return (address, text) }
        }
        return (target, nil)
    }

    /// Fold within a block or listing only. A branch, symbol or other incoming
    /// reference to the ADD must keep its own entry point visible.
    func decode(_ rows: [Row], combineAddresses: Bool, frame: AssemblyFrame?,
                linearInfo: BinaryInfo? = nil) -> [Instruction] {
        // pdj can span several functions. Refresh the frame once per owner,
        // without borrowing stack slots from the function under the cursor.
        var owner = frame?.start
        var current = frame
        func line(_ row: Row) -> Instruction? {
            if let linearInfo, row.value("fcn_addr") != owner {
                owner = row.value("fcn_addr")
                current = nil
                if let owner, linearInfo.function(at: owner)?.address == owner,
                   let function = try? function(at: owner), function.address == owner {
                    current = assemblyFrame(for: function, linear: true)
                }
            }
            return instruction(row, frame: current)
        }
        guard combineAddresses, isARM64 else { return rows.compactMap(line) }
        let targets = Set(rows.compactMap { $0.value("jump") })
        var lines = [Instruction]()
        for row in rows {
            guard let op = line(row) else { continue }
            if row.text("opcode").hasPrefix("add "), let page = lines.last,
               let pair = ARM64AddressPair(page, op),
               !targets.contains(op.address), row.rows("xrefs").isEmpty,
               (row["flags"] as? [String] ?? []).isEmpty, row.value("fcn_addr") != op.address,
               names[op.address] == nil, sections.contains(where: { $0.contains(pair.target) }) {
                let text = op.stringLiteral ?? literal(at: pair.target, typed: false)
                let label = text.map { stringLabels.assign($0, at: pair.target) }
                    ?? names[pair.target] ?? "unk_" + pair.target.hex
                lines[lines.count - 1] = pair.combined(page, op, label: label, literal: text)
            } else {
                lines.append(op)
            }
        }
        return lines
    }

    func instruction(_ row: Row, frame: AssemblyFrame?) -> Instruction? {
        guard let address = row.address else { return nil }
        let comment = Data(base64Encoded: row.text("comment")).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let (target, literal) = reference(in: row)
        let generated = !comment.isEmpty && !editedComments.contains(address) &&
            row.value("fcn_addr") == address && (try? FunctionDeclaration(comment)) != nil
        let raw = row.text("opcode")
        var line = Instruction(address: address, bytes: row.text("bytes"), opcode: row.text("disasm", default: raw),
                               type: row.text("type"), comment: comment, target: target, isAutomaticPrototype: generated,
                               stringLiteral: literal,
                               stringLabel: literal == nil ? nil : target.flatMap { stringLabels.overrides[$0] })
        if let frame, frame.size.map({ address >= frame.start && address - frame.start < $0 }) ?? true {
            line.stackVariableNames = frame.names
            line.stackTypes = frame.overrides
            frame.members.apply(to: &line, raw: raw)
            frame.pointers.apply(to: &line, raw: raw)
        }
        return line
    }
}
