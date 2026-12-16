import SwiftUI

enum DebugPane: String, CaseIterable, Identifiable, Codable {
    case registers = "General registers"
    case locals = "Local variables"
    case threads = "Threads"
    case frames = "Stack trace"
    case breakpoints = "Breakpoints"

    var id: Self { self }
    var icon: String {
        switch self {
        case .registers: "cpu"
        case .locals: "curlybraces"
        case .threads: "point.3.connected.trianglepath.dotted"
        case .frames: "square.stack.3d.up"
        case .breakpoints: "record.circle"
        }
    }
    var shortName: String {
        switch self {
        case .registers: "Registers"
        case .locals: "Locals"
        case .frames: "Stack"
        default: rawValue
        }
    }
}

@MainActor
extension Workspace {
    var canDebug: Bool {
        guard active, let binary else { return false }
        return FileManager.default.isExecutableFile(atPath: binary.path) && info?.format == "Mach-O"
    }

    func configureDebugger() {
        debugger.breakpoints = database?.breakpoints ?? []
        debugger.onOutput = { [weak self] text in
            let line = text.trimmingCharacters(in: .newlines)
            if !line.isEmpty { self?.log(line) }
        }
        debugger.onStop = { [weak self] address in
            guard let self, active, let address, info?.mapping(at: address) != nil else { return }
            navigate(to: address, in: tab == .pseudo && info?.function(at: address) != nil ? .pseudo : .disassembly,
                     record: false)
        }
        debugDirectory = (binary == Self.sample ? FileManager.default.temporaryDirectory : binary?.deletingLastPathComponent())?.path ?? ""
    }

    /// Clicking the marker for a folded row should remove an existing breakpoint
    /// on the ADD before inserting a new one on the ADRP.
    func breakpointAddress(at value: UInt64) -> UInt64 {
        if tab == .disassembly, !debugger.breakpoints.contains(value),
           let row = line(at: value), value == row.address, let second = row.secondAddress,
           debugger.breakpoints.contains(second) { return second }
        return value
    }

    func toggleBreakpoint(_ value: UInt64) {
        guard active else { return }
        let address = breakpointAddress(at: value)
        if !debugger.breakpoints.contains(address) && info?.section(at: address)?.permissions.contains("x") != true {
            failure = "Select an instruction in an executable section."
            return
        }
        debugger.toggleBreakpoint(address)
        database?.breakpoints = debugger.breakpoints
        do { try persistEdits() }
        catch { failure = "Could not save breakpoints.\n" + error.localizedDescription }
    }

    func startOrResume() {
        guard active else { return }
        if debugger.phase == .paused { debugger.resume(); return }
        guard !debugger.active else { return }
        docking.bringMainForward()
        guard canDebug else {
            failure = "Choose an executable Mach-O built for this Mac to start a local debugging session."
            return
        }
        debugLaunchVisible = true
    }

    var canRunToCursor: Bool {
        debugger.phase == .paused && section?.permissions.contains("x") == true &&
            debugger.runtimeAddress(for: instructionAddress) != nil &&
            debugger.frames.first?.address != instructionAddress
    }

    func runToCursor() {
        guard canRunToCursor else { NSSound.beep(); return }
        debugger.runTo(instructionAddress)
    }

    func startDebugging(arguments: [String], directory: String) {
        guard canDebug, let binary, let info, !debugger.active else { return }
        debugArguments = arguments
        debugDirectory = directory
        debugLaunchVisible = false
        if debugPanes.isEmpty || debugPanes == [.breakpoints] {
            debugPanes = Set(DebugPane.allCases)
            dock.choose(.debug(.registers))
            dock.choose(.debug(.frames))
            openFloatingPanels()
        }
        reveal(.output)
        show(.disassembly)
        log("Starting \(binary.lastPathComponent) with the local macOS debugger…")
        debugger.launch(binary, info: info, arguments: arguments, workingDirectory: URL(fileURLWithPath: directory))
    }

    func revealDebuggerPane(_ pane: DebugPane) {
        debugPanes.insert(pane)
        reveal(.debug(pane))
    }

    func jumpToPC() {
        if let pc = debugger.pc { navigate(to: pc) }
    }
}

/// Pass an array to LLDB. Quoting groups arguments without evaluating a shell command.
enum ArgumentList {
    enum Problem: LocalizedError {
        case unfinished
        var errorDescription: String? { "Close the quotation mark or finish the escape sequence in Parameters." }
    }

    static func parse(_ text: String) throws -> [String] {
        var result: [String] = []
        var word = "", quote: Character?
        var escape = false, started = false
        for char in text {
            if escape { word.append(char); escape = false }
            else if char == "\\" && quote != "'" { escape = true; started = true }
            else if char == quote { quote = nil }
            else if quote == nil && (char == "'" || char == "\"") { quote = char; started = true }
            else if char.isWhitespace && quote == nil {
                if started { result.append(word); word = ""; started = false }
            } else { word.append(char); started = true }
        }
        guard quote == nil && !escape else { throw Problem.unfinished }
        if started { result.append(word) }
        return result
    }

    static func display(_ arguments: [String]) -> String {
        arguments.map { value in
            if !value.isEmpty && !value.contains(where: { $0.isWhitespace || "'\"\\".contains($0) }) { return value }
            return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }
}

struct DebugLaunchSheet: View {
    @Bindable var model: Workspace
    @State private var parameters = ""
    @State private var directory = ""
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Process options", systemImage: "play.rectangle").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Debugger")
                    Text("Local macOS debugger (LLDB)").fontWeight(.medium)
                }
                GridRow {
                    Text("Application")
                    Text(model.binary?.path ?? "").textSelection(.enabled).lineLimit(3).truncationMode(.middle)
                }
                GridRow {
                    Text("Parameters")
                    TextField("Arguments, separated by spaces", text: $parameters)
                }
                GridRow {
                    Text("Directory")
                    HStack {
                        TextField("Working directory", text: $directory)
                        Button("…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            panel.directoryURL = URL(fileURLWithPath: directory)
                            if panel.runModal() == .OK, let url = panel.url { directory = url.path }
                        }.help("Choose working directory")
                    }
                }
            }.textFieldStyle(.roundedBorder)
            Divider()
            Label("Start runs the program on this Mac and stops at its entry point. Only run software you trust.",
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.primary, .orange).fixedSize(horizontal: false, vertical: true)
            if !error.isEmpty { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { model.debugLaunchVisible = false }.keyboardShortcut(.cancelAction)
                Button("Start") {
                    do {
                        let args = try ArgumentList.parse(parameters)
                        var folder: ObjCBool = false
                        let path = (directory as NSString).expandingTildeInPath
                        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &folder),
                              folder.boolValue else { error = "Choose an existing working directory."; return }
                        if let binary = model.binary, let database = model.database, !database.matches(try Database(binary: binary)) {
                            error = "The program changed on disk. Reopen it to update the analysis before starting."
                            return
                        }
                        model.startDebugging(arguments: args, directory: path)
                    } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 564)
        .onAppear {
            directory = model.debugDirectory
            parameters = ArgumentList.display(model.debugArguments)
        }
    }
}

struct DebugToolbar: View {
    let model: Workspace
    let compact: Bool
    var body: some View {
        let session = model.debugger
        let paused = session.phase == .paused
        HStack(spacing: 2) {
            IconButton("play.fill", paused ? "Continue (F9)" : "Start process (F9)", color: .green) {
                model.startOrResume()
            }.disabled(session.active && !paused)
            IconButton("pause.fill", "Pause process (F12)", color: .orange) { session.pause() }
                .disabled(session.phase != .running)
            IconButton("stop.fill", "Terminate process (⌘F2)", color: .red) { session.stop() }
                .disabled(!session.active)
            Menu {
                Button("Process options…") { model.startOrResume() }.disabled(session.active)
                Divider()
                ForEach(DebugPane.allCases) { pane in
                    Button { model.revealDebuggerPane(pane) } label: { Label(pane.rawValue, systemImage: pane.icon) }
                }
                Divider()
                Button("Show debugger desktop") { model.showDebuggerDesktop() }
                Button("Hide debugger windows") { model.hideDebugPanes() }
            } label: {
                if compact {
                    Text("LLDB")
                } else {
                    Text(session.active ? "LLDB · " + session.phase.rawValue.capitalized : "Local macOS debugger")
                }
            }.fixedSize().help("Local macOS debugger (LLDB)")
            IconButton("arrow.down.to.line", "Step into (F7)", color: .teal) { session.stepInto() }.disabled(!paused)
            IconButton("arrow.turn.right.down", "Step over (F8)", color: .teal) { session.stepOver() }.disabled(!paused)
            IconButton("arrow.up.to.line", "Run until return (⌃F7)", color: .teal) { session.stepOut() }.disabled(!paused)
            IconButton("arrow.right.to.line", "Run to cursor (F4)", color: .purple) { model.runToCursor() }
                .disabled(!model.canRunToCursor)
            if !compact {
                IconButton("scope", "Jump to instruction pointer", color: .purple) { model.jumpToPC() }
                    .disabled(!paused || session.pc == nil)
            }
            IconButton("list.bullet.circle", "Breakpoints", color: .pink) { model.revealDebuggerPane(.breakpoints) }
            IconButton("circle.fill", "Toggle breakpoint (F2)", color: .red,
                       selected: session.breakpoints.contains(model.breakpointAddress(at: model.instructionAddress)), size: 12) {
                model.toggleBreakpoint(model.instructionAddress)
            }
        }
    }
}

@MainActor
extension Workspace {
    func hideDebugPanes() {
        for kind in debugPanes { docking.dismiss(.debug(kind)) }
        debugPanes.removeAll()
        reconcileViews()
    }

    func showDebuggerDesktop() {
        debugPanes = Set(DebugPane.allCases)
        dock.choose(.debug(.registers))
        dock.choose(.debug(.frames))
        openFloatingPanels()
        reconcileViews()
    }
}

struct DebugMenu: Commands {
    @Bindable var model: Workspace

    var body: some Commands {
        CommandMenu("Debugger") {
            let session = model.debugger
            let paused = session.phase == .paused
            Group {
                Button(paused ? "Continue" : "Start Process…") { model.startOrResume() }
                    .keyboardShortcut(.functionKey(9), modifiers: []).disabled(session.active && !paused)
                Button("Pause Process") { session.pause() }
                    .keyboardShortcut(.functionKey(12), modifiers: []).disabled(session.phase != .running)
                Button("Terminate Process") { session.stop() }
                    .keyboardShortcut(.functionKey(2), modifiers: .command).disabled(!session.active)
                Divider()
                Button("Step Into") { session.stepInto() }
                    .keyboardShortcut(.functionKey(7), modifiers: []).disabled(!paused)
                Button("Step Over") { session.stepOver() }
                    .keyboardShortcut(.functionKey(8), modifiers: []).disabled(!paused)
                Button("Run Until Return") { session.stepOut() }
                    .keyboardShortcut(.functionKey(7), modifiers: .control).disabled(!paused)
                Button("Run to Cursor") { model.runToCursor() }
                    .keyboardShortcut(.functionKey(4), modifiers: []).disabled(!model.canRunToCursor)
                Button("Jump to Instruction Pointer") { model.jumpToPC() }.disabled(!paused || session.pc == nil)
                Divider()
                Button("Toggle Breakpoint") { model.toggleBreakpoint(model.instructionAddress) }
                    .keyboardShortcut(.functionKey(2), modifiers: [])
                Button("Breakpoints") { model.revealDebuggerPane(.breakpoints) }
                    .keyboardShortcut("b", modifiers: [.command, .option])
                Menu("Debugger Windows") {
                    ForEach(DebugPane.allCases) { kind in
                        Button(kind.rawValue) { model.revealDebuggerPane(kind) }
                    }
                    Divider()
                    Button("Show Debugger Desktop") { model.showDebuggerDesktop() }
                    Button("Hide Debugger Windows") { model.hideDebugPanes() }
                }
            }.disabled(!model.active)
        }
    }
}

extension KeyEquivalent {
    static func functionKey(_ number: Int) -> KeyEquivalent {
        KeyEquivalent(Character(UnicodeScalar(NSF1FunctionKey + number - 1)!))
    }
}
