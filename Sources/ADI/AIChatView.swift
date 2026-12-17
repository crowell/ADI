import Foundation
import SwiftUI

private struct AIAccess: View {
    let model: AIWorkspace

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("AI access for this file").font(.headline)
            Text("For trusted files only. ADI runs radare2 without its sandbox until you close the file. Providers can receive code and session data. ACP runs a local agent with your permissions.")
            if !model.ai.setupError.isEmpty { Text(model.ai.setupError).foregroundStyle(Color.red) }
            if model.ai.enabling {
                HStack {
                    Text("Preparing the session…")
                    Button("Cancel") { model.ai.setup?.cancel() }
                }
            } else {
                Button("Enable AI for this file") { model.enableAI() }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
    }
}

struct AICodeControls: View {
    let model: AIWorkspace

    var body: some View {
        let ai = model.ai
        VStack(alignment: .leading, spacing: 5) {
            if !ai.enabled {
                AIAccess(model: model)
            } else if model.decompiler == .r2ai && ai.settings == nil {
                Text("Update r2ai for async support and reopen the file.").padding()
            } else if let key = model.aiCodeKey {
                HStack {
                    if let running = ai.generating {
                        Text("Decompiling \(running.address.r2Address)…")
                        if running.backend == .r2ai {
                            Button("Stop") { ai.generation?.cancel() }
                        }
                    } else {
                        Button(ai.code[key] == nil ? "Decompile function" : "Regenerate") { model.generateCode() }
                        Text(key.backend == .decai ? "decai · plugin settings" : ai.settings?.connection.title ?? "r2ai")
                            .lineLimit(1)
                    }
                    Spacer()
                    if key.backend == .r2ai {
                        Button("Settings") { ai.configuring = true; model.reveal(.ai) }
                    }
                }.padding(7)
                if let error = ai.codeErrors[key] { Text(error).foregroundStyle(Color.red).padding(.horizontal, 7) }
            }
            Divider()
        }
    }
}

struct AIChatView: View {
    let model: AIWorkspace
    @Bindable var chat: AIChat
    @FocusState private var composing: Bool

    var body: some View {
        VStack(spacing: 0) {
            if model.info?.decompilers.contains(.r2ai) != true {
                Text("Install r2ai for this radare2 installation with r2pm -Uci r2ai, then reopen the file.").padding()
            } else if !chat.enabled {
                ScrollView { AIAccess(model: model) }
            } else if let settings = chat.settings {
                if chat.configuring {
                    AISettingsView(chat: chat, settings: settings)
                } else {
                    tabs
                    Divider()
                    conversation(chat.current, settings: settings).id(chat.current.id)
                }
            } else {
                Text("Update r2ai for async conversations and reopen the file.").padding()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        #if os(macOS)
        .background(Color.workSurface)
        #else
        .background(Color.white)
        #endif
        .onChange(of: composing) { _, value in chat.editing = value }
        .onDisappear { chat.editing = false }
    }

    private var tabs: some View {
        HStack(spacing: 4) {
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(chat.tabs) { tab in
                            let selected = tab === chat.current
                            HStack(spacing: 4) {
                                Button {
                                    chat.current = tab
                                } label: {
                                    HStack(spacing: 4) {
                                        if tab.pending != nil { Text("!").foregroundStyle(Color.orange).help("Review tool request") }
                                        else if tab.busy { Text("●").foregroundStyle(Color.blue) }
                                        Text(verbatim: tab.title).lineLimit(1).frame(maxWidth: 76)
                                    }
                                }.buttonStyle(.plain).help(tab.title)
                                Button("×") { chat.close(tab) }.buttonStyle(.plain).help("Close chat")
                            }
                            .padding(.horizontal, 7).frame(height: 27)
                            .background(selected ? Color.blue.opacity(0.17) : Color.gray.opacity(0.08)).id(tab.id)
                        }
                    }
                }
                .onChange(of: chat.current.id, initial: true) { _, id in reader.scrollTo(id) }
            }
            #if os(macOS)
            IconButton("plus", "New chat", size: 13, width: 22) { chat.addTab() }
            IconButton("gearshape", "Settings", size: 14, width: 22) { chat.configuring = true }
            #else
            Button("+") { chat.addTab() }.help("New chat")
            Button("Settings") { chat.configuring = true }
            #endif
        }.padding(5).frame(height: 39)
    }

    private func conversation(_ tab: AIConversation, settings: AISettings) -> some View {
        @Bindable var conversation = tab
        let connection = tab.connection ?? settings.connection
        let send = {
            if let info = model.info { chat.send(at: model.address, function: model.function, info: info) }
        }
        return VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: connection.title).font(.caption).lineLimit(1).padding(8)
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if tab.messages.isEmpty {
                            Text("Ask about the selection, attach the current function, or review read-only radare2 queries as they come in.")
                                .foregroundStyle(Color.gray)
                        }
                        ForEach(tab.messages) { message in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(message.author).font(.headline)
                                    if let address = message.address {
                                        Button(address.r2Address) {
                                            #if os(macOS)
                                            model.navigate(to: address)
                                            #else
                                            model.navigate(address, in: .disassembly)
                                            #endif
                                        }.buttonStyle(.plain).foregroundStyle(Color.blue)
                                    }
                                }
                                reply(message.text)
                            }
                        }
                        if tab.busy {
                            if !tab.progress.isEmpty { reply(tab.progress) }
                            Text(tab.pending == nil ? "Working…" : "Waiting for review").foregroundStyle(Color.blue)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
                .onChange(of: tab.messages.count, initial: true) { _, _ in reader.scrollTo("end", anchor: .bottomLeading) }
                .onChange(of: tab.progress) { _, _ in reader.scrollTo("end", anchor: .bottomLeading) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if let task = tab.pending {
                Divider()
                review(task, tab: tab)
            }
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                Text(verbatim: "\(model.address.r2Address)  \(model.function?.displayName ?? "")")
                    .font(.system(size: 12, design: .monospaced)).lineLimit(1)
                HStack(spacing: 8) {
                    if settings.supportsTools {
                        Toggle("Tools", isOn: $conversation.useTools)
                            .disabled(tab.busy || tab.connection != nil)
                            .help("Review each read-only r2cmd request before it runs")
                    }
                    if tab.previous == nil && !tab.busy {
                        Toggle("Attach function", isOn: $conversation.attachFunction)
                            .disabled(model.function == nil).help("Send function context with r2ai -d")
                    }
                }
                HStack {
                    #if os(macOS)
                    TextField("Ask r2ai", text: $conversation.draft, axis: .vertical)
                        .lineLimit(1...5).focused($composing).onSubmit(send).disabled(tab.submitting)
                    #else
                    TextField("Ask r2ai", text: $conversation.draft).focused($composing).onSubmit(send)
                        .disabled(tab.submitting)
                    #endif
                    if tab.busy {
                        Button("Stop") { chat.stop(tab) }.disabled(tab.taskID == nil)
                    } else {
                        Button("Send", action: send).disabled(tab.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }.padding(9)
        }
    }

    private func reply(_ text: String) -> some View {
        #if os(macOS)
        Text(verbatim: text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        #else
        Text(verbatim: text)
        #endif
    }

    private func review(_ task: AITask, tab: AIConversation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Tool request at \(tab.address.r2Address)").font(.headline)
            Text(verbatim: task.reviewCommand ?? "\(task.pendingTool ?? "Unknown") \(task.pendingToolArgs ?? "")")
                .font(.system(size: 12, design: .monospaced)).lineLimit(4)
            if task.reviewCommand == nil { Text("Only supported read-only queries can run.").foregroundStyle(Color.orange) }
            HStack {
                Button("Allow once") { chat.review(task, in: tab, approve: true) }.disabled(task.reviewCommand == nil)
                Button("Decline") { chat.review(task, in: tab, approve: false) }
            }.disabled(tab.reviewing)
        }.padding(9)
    }
}

private struct AISettingsView: View {
    let chat: AIChat
    let settings: AISettings
    @State private var connection: AIConnection
    @State private var key = ""
    @State private var error = ""
    @State private var saving = false
    @FocusState private var field: String?

    init(chat: AIChat, settings: AISettings) {
        self.chat = chat
        self.settings = settings
        _connection = State(initialValue: settings.connection)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                Text("r2ai connection").font(.headline)
                Text("Applies to new chats and r2ai decompilation for this file. Existing chats keep their connection.")
                HStack {
                    Text("Provider")
                    Menu(connection.provider) {
                        ForEach(settings.providers, id: \.self) { name in
                            Button(name) {
                                if name != connection.provider {
                                    connection.provider = name
                                    connection.model = ""
                                    connection.baseURL = ""
                                    key = ""
                                }
                            }
                        }
                    }
                }
                if connection.isAgent {
                    Text("ACP command")
                    TextField("pmai --acp", text: $connection.agent).focused($field, equals: "agent")
                    Menu("Agent presets") {
                        ForEach(["pmai --acp", "opencode acp", "codex-acp", "claude-agent-acp"], id: \.self) { command in
                            Button(command) { connection.agent = command }
                        }
                    }
                    Text("Use an absolute executable path if the agent is outside ADI’s PATH. Configure the model in your agent.")
                } else {
                    Text("Model")
                    TextField("Provider default", text: $connection.model).focused($field, equals: "model")
                    Text("API base URL")
                    TextField("Provider default", text: $connection.baseURL).focused($field, equals: "url")
                    Text("API key")
                    SecureField("Leave blank to keep current key", text: $key).focused($field, equals: "key")
                    Text("Entering a key replaces this provider’s entry in ~/.config/r2ai/apikeys.txt. The \(connection.provider.uppercased())_API_KEY environment variable takes priority.")
                }
                if !error.isEmpty { Text(error).foregroundStyle(Color.red) }
                HStack {
                    Button("Cancel") { chat.configuring = false }
                    Button("Apply") {
                        saving = true
                        Task {
                            defer { saving = false }
                            do { try await chat.configure(connection, key: key) }
                            catch { self.error = error.localizedDescription }
                        }
                    }
                }
            }.padding(12).disabled(saving)
        }
        .onChange(of: field) { _, value in chat.editing = value != nil }
        .onDisappear { chat.editing = false }
    }
}
