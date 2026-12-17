import Foundation
import Observation

#if os(macOS)
typealias AIWorkspace = Workspace
#else
typealias AIWorkspace = LinuxWorkspace
#endif

@MainActor @Observable
final class AIConversation: Identifiable {
    struct Message: Identifiable {
        let id = UUID()
        let author: String
        let text: String
        let address: UInt64?
    }

    let id = UUID()
    var title = "New chat"
    var draft = ""
    var attachFunction = false
    var useTools = false
    var connection: AIConnection?
    var messages = [Message]()
    var previous: Int?
    var submitting = false
    var taskID: Int?
    var address: UInt64 = 0
    var pending: AITask?
    var reviewing = false
    var progress = ""
    var busy: Bool { submitting || taskID != nil }

    func append(_ author: String, _ text: String, at address: UInt64? = nil) {
        messages.append(Message(author: author, text: text, address: address))
    }
}

/// One per open document. Keep conversation handles alive while the dock is
/// hidden, and poll the plugin just once per interval for all running tabs.
@MainActor @Observable
final class AIChat {
    var enabling = false
    var enabled = false
    var setupError = ""
    var settings: AISettings?
    var configuring = false
    var editing = false
    private(set) var tabs: [AIConversation]
    var current: AIConversation
    private var engine: R2Engine?
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored var setup: Task<Void, Never>?

    struct CodeKey: Hashable {
        let backend: DecompilerBackend
        let address: UInt64
    }

    var code = [CodeKey: DecompiledFunction]()
    var generating: CodeKey?
    var codeErrors = [CodeKey: String]()
    @ObservationIgnored var generation: Task<Void, Never>?

    init() {
        let first = AIConversation()
        current = first
        tabs = [first]
    }

    func start(_ session: R2Engine, settings: AISettings?) {
        engine = session
        self.settings = settings
        enabled = true
        current.useTools = settings?.supportsTools == true
    }

    func shutdown() {
        setup?.cancel()
        generation?.cancel()
        poller?.cancel()
        engine = nil
    }

    func addTab() {
        let tab = AIConversation()
        tab.useTools = settings?.supportsTools == true
        tabs.append(tab)
        current = tab
    }

    func close(_ tab: AIConversation) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        stop(tab)
        if let id = tab.previous { discard(id) }
        tabs.remove(at: index)
        if tabs.isEmpty { addTab() }
        else if current === tab { current = tabs[min(index, tabs.count - 1)] }
    }

    func configure(_ connection: AIConnection, key: String) async throws {
        guard let engine else { throw CancellationError() }
        try await engine.configureAI(connection, key: key)
        settings?.connection = connection
        if current.connection != nil && current.connection != connection { addTab() }
        configuring = false
    }

    func send(at address: UInt64, function: FunctionInfo?, info: BinaryInfo) {
        let tab = current
        let input = tab.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !tab.busy, let engine, let settings else { return }
        let connection = tab.connection ?? settings.connection
        let attach = tab.attachFunction && function != nil && tab.previous == nil
        let tools = tab.useTools && settings.supportsTools
        var context = "ADI selection \(address.r2Address), \(info.arch) \(info.bits)-bit"
        if let function { context += ", function \(function.displayName.prefix(128)) at \(function.address.r2Address)" }
        if tools { context += ". Use r2cmd only for read-only queries such as i, afi, afl, pdf, pdc, pd 16, px 64 or axt" }
        let request = AIRequest(prompt: "\(context).\n\(input)", address: address, attachFunction: attach,
                                tools: tools, previous: tab.previous)
        tab.submitting = true
        tab.address = address
        Task {
            defer { tab.submitting = false }
            do {
                let id = try await engine.submitAI(request, connection: connection)
                guard self.engine === engine, tabs.contains(where: { $0 === tab }) else {
                    await engine.discardAI(id)
                    return
                }
                // ACP hands ownership of its session to the new task. Other
                // providers copy history, so a failed turn can still be retried.
                if connection.isAgent, let previous = tab.previous {
                    discard(previous)
                    tab.previous = nil
                }
                tab.taskID = id
                if tab.connection == nil { tab.title = String(input.prefix(26)) }
                tab.connection = connection
                tab.draft = ""
                tab.attachFunction = false
                tab.append(attach ? "You · function attached" : "You", input, at: address)
                poll(engine)
            } catch {
                tab.append("Error", error.localizedDescription)
            }
        }
    }

    func stop(_ tab: AIConversation) {
        guard let id = tab.taskID else { return }
        discard(id)
        finish(tab, error: "Request stopped.")
    }

    private func discard(_ id: Int) {
        guard let engine else { return }
        Task { await engine.discardAI(id) }
    }

    func review(_ task: AITask, in tab: AIConversation, approve: Bool) {
        guard let engine, tab.taskID == task.id, tab.pending?.pendingToolSequence == task.pendingToolSequence,
              !tab.reviewing else { return }
        tab.reviewing = true
        let address = tab.address
        Task {
            defer { tab.reviewing = false }
            do {
                try await engine.reviewAI(task, approve: approve, at: address)
                guard tab.taskID == task.id else { return }
                tab.pending = nil
                tab.append(approve ? "Approved" : "Declined", task.reviewCommand ?? task.pendingTool ?? "Tool", at: address)
            } catch {
                if tab.taskID == task.id { tab.append("Error", error.localizedDescription) }
            }
        }
    }

    private func poll(_ engine: R2Engine) {
        guard poller == nil else { return }
        poller = Task {
            defer { poller = nil }
            while !Task.isCancelled {
                let running = tabs.compactMap { tab in
                    tab.reviewing ? nil : tab.taskID.map { (tab, $0) }
                }
                if running.isEmpty && !tabs.contains(where: { $0.busy }) { return }
                do {
                    if !running.isEmpty {
                        let tasks = try await engine.aiTasks()
                        try Task.checkCancellation()
                        for (tab, id) in running where !tab.reviewing && tab.taskID == id {
                            guard let task = tasks.first(where: { $0.id == id }) else {
                                finish(tab, error: "The r2ai task is no longer available.")
                                continue
                            }
                            if let error = task.failure {
                                discard(id)
                                finish(tab, error: error)
                            } else if let reply = task.result {
                                if let previous = tab.previous { discard(previous) }
                                tab.previous = id
                                tab.append("r2ai", reply)
                                finish(tab)
                            } else {
                                tab.pending = task.state == "wait-approve" ? task : nil
                                tab.progress = R2AI.clean(task.output ?? "")
                            }
                        }
                    }
                    try await Task.sleep(for: .milliseconds(350))
                } catch {
                    if Task.isCancelled { return }
                    for (tab, id) in running where tab.taskID == id {
                        discard(id)
                        finish(tab, error: error.localizedDescription)
                    }
                }
            }
        }
    }

    private func finish(_ tab: AIConversation, error: String? = nil) {
        tab.taskID = nil
        tab.progress = ""
        tab.pending = nil
        if let error {
            let reset = tab.previous == nil && tab.messages.count > 1
            tab.append("r2ai", reset ? error + " The next message starts a new conversation." : error)
        }
    }
}

@MainActor
extension AIWorkspace {
    func enableAI() {
        guard active, let database, !ai.enabled, !ai.enabling else { return }
        let previous = engine
        ai.enabling = true
        ai.setupError = ""
        ai.setup = Task { [ai] in
            defer { ai.enabling = false; ai.setup = nil }
            do {
                let session = try await previous.projectSession(restoring: database)
                try Task.checkCancellation()
                let settings = try await session.enableAI()
                try Task.checkCancellation()
                guard engine === previous, self.database == database, active else {
                    throw TypeIssue("The analysis changed. Enable AI again.")
                }
                if session !== previous {
                    engine = session
                    previous.close()
                    #if os(macOS)
                    refresh()
                    #else
                    render()
                    #endif
                }
                ai.start(session, settings: settings)
            } catch {
                if !Task.isCancelled { ai.setupError = error.localizedDescription }
            }
        }
    }

    var aiCodeKey: AIChat.CodeKey? {
        guard decompiler.isAI, let function else { return nil }
        return AIChat.CodeKey(backend: decompiler, address: function.address)
    }

    func generateCode() {
        guard active, ai.enabled, let key = aiCodeKey, ai.generating == nil else { return }
        ai.generating = key
        ai.codeErrors[key] = nil
        ai.generation = Task { [engine, ai] in
            defer { ai.generating = nil; ai.generation = nil }
            do {
                let result = try await engine.decompile(at: key.address, using: key.backend)
                try Task.checkCancellation()
                ai.code[key] = result
                if aiCodeKey == key { reloadAICode() }
            } catch {
                if !Task.isCancelled { ai.codeErrors[key] = error.localizedDescription }
            }
        }
    }
}
