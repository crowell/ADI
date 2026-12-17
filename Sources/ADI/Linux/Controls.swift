import SwiftUI
import Foundation

struct Toolbar: View {
    let model: LinuxWorkspace
    let focusFunctions: () -> Void
    let toggleOutput: () -> Void
    let focusAI: () -> Void
    private var debug: DebugSession { model.debugger }

    var body: some View {
        GeometryReader { proxy in
            toolbar(compact: proxy.size.width < (debug.active ? 1160 : 1080))
        }.frame(height: 41)
    }

    private func toolbar(compact: Bool) -> some View {
        func action(_ label: String, _ hint: String, _ perform: @escaping () -> Void) -> some View {
            Button(action: perform) {
                Text(label).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.dark)
                    .padding(.horizontal, compact ? 3 : 7).frame(height: 27).background(Color.white)
            }.buttonStyle(.plain).help(hint)
        }
        return HStack(spacing: compact ? 2 : 4) {
            Text("ADI").font(.system(size: 17, weight: .bold)).foregroundStyle(Ink.blue).padding(.trailing, 6)
            action("Open", "Open binary, project or database (Ctrl+O)") { model.choosing = true }.disabled(debug.active)
            if model.active {
                action("Save", "Save project or database as (Ctrl+S)") { model.saveAs() }
                Divider().frame(height: 21)
                action("←", "Back (Esc)") { model.historyMove(false) }.disabled(model.history.previous.isEmpty)
                action("→", "Forward") { model.historyMove(true) }.disabled(model.history.next.isEmpty)
                action("Jump", "Go to address, function or symbol (G)") { model.prompt(.jump) }
                action("Xrefs", "Cross references (X)") { model.xrefs() }
                action("Name", "Rename (N)") { model.rename() }
                action("Type", "Set type (Y)") { model.setType() }
                action(";", "Edit comment (;)") { model.editComment() }
                Divider().frame(height: 21)
                action(model.tab == .disassembly && model.useGraph ? "Text" : "Graph", "Change disassembly view (Space)") {
                    if model.tab != .disassembly { model.graph = true; model.display(.disassembly) }
                    else { model.switchGraph() }
                }
                action("{ }", "Decompile (F5). Choose a decompiler in the status bar.") { model.display(.pseudo) }
                action("−", "Zoom out") { model.zoom = max(0.25, model.zoom / 1.15) }
                action("+", "Zoom in") { model.zoom = min(3, model.zoom * 1.15) }
                Divider().frame(height: 21)
                action("●", "Toggle breakpoint (F2)") { model.toggleBreakpoint() }
                action(debug.phase == .paused ? "Continue" : "▶ LLDB", "Start or continue (F9)") { model.run() }
                    .disabled(debug.active && debug.phase != .paused)
                if debug.active {
                    action("Stop", "End session") { debug.stop() }
                }
                Spacer(minLength: 4)
                if !compact { Text(model.binary?.lastPathComponent ?? "").lineLimit(1) }
                action("Functions", "Find function (Ctrl+F)", focusFunctions)
                action("Output", "Toggle output (Ctrl+L to focus)", toggleOutput)
                action("r2ai", "Chat with r2ai", focusAI)
                Menu("Desktop") {
                    Button("Save Desktop") { model.saveDesktop() }
                    Button("Restore Saved Desktop") { model.restoreDesktop() }.disabled(!model.desktopSaved)
                    Divider()
                    Button("Restore Default Desktop") { model.resetDesktop() }
                }.help(model.desktopSaved ? "Start with your saved desktop" : "Remember the last layout automatically")
            } else { Spacer() }
        }
        .padding(.horizontal, 8).frame(height: 41).background(Ink.bar)
    }
}

struct Editor: View {
    @Bindable var model: LinuxWorkspace
    @FocusState private var input: Bool
    @State private var filter = AccessFilter.all
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let edit = model.edit {
                Text(edit.title).font(.headline)
                switch edit {
                case .debug:
                    Text(model.binary?.path ?? "").font(Ink.mono).lineLimit(3)
                    Text("This runs the selected executable with your permissions. Only run programs you trust.")
                case .declaration:
                    Text("Enter C declarations for structs, unions, enums or typedefs.")
                    TextEditor(text: $model.text).font(Ink.mono).frame(height: 230).focused($input)
                default:
                    TextField("Value", text: $model.text).font(Ink.mono).focused($input).onSubmit { model.submit() }
                    if case .fieldType(let key) = edit {
                        Text("Updates \(key.owner) in every function. Enter a C type such as uint32_t or char[16].")
                            .font(.footnote)
                        typeChoices
                    } else if case .assign(let target) = edit {
                        HStack {
                            Text("Enter a C type or choose a type below.").font(.footnote)
                            Spacer()
                            if target.kuna != nil, target.hasOverride {
                                Button("Use inferred type") {
                                    model.text = ""
                                    model.submit()
                                }
                            }
                        }
                        typeChoices
                    }
                }
                if !model.editError.isEmpty { Text(model.editError).foregroundStyle(Color.red) }
                HStack {
                    Spacer()
                    Button("Cancel") { model.dismiss() }.keyboardShortcut(.cancelAction)
                    Button(primary(edit)) { model.submit() }
                }
            } else {
                Text(model.resultTitle).font(.headline)
                let rows = model.hits
                let members = model.memberHits
                if members != nil {
                    Picker("Access", selection: $filter) {
                        ForEach(AccessFilter.allCases, id: \.self) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }.pickerStyle(.segmented)
                }
                let indices = rows.indices.filter { i in
                    guard let members else { return true }
                    return filter.includes(members[i].reference.access)
                }
                if indices.isEmpty { Text("No references to display.") }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(indices, id: \.self) { i in
                            let row = rows[i]
                            let hit = members?[i]
                            Button { model.followReference(row, memberHit: hit) } label: {
                                HStack {
                                    Text(row.address.r2Address).foregroundStyle(Ink.blue)
                                    Text(row.name)
                                    Text(context(row.detail, token: hit?.reference)).lineLimit(1)
                                    Spacer()
                                }.font(Ink.mono).padding(5).background(i.isMultiple(of: 2) ? Ink.bar : Color.white)
                            }.buttonStyle(.plain)
                        }
                    }
                }.frame(height: 280)
                Button("Close") { model.dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(18).frame(width: 680).disabled(model.saving)
            .onAppear { input = true }
    }

    private var typeChoices: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                ForEach(model.types.filter { ["Struct", "Union", "Typedef"].contains($0.kind) }) { type in
                    HStack {
                        Button(type.name) { model.text = type.name }
                        Button(type.name + " *") { model.text = type.name + " *" }
                        Text(type.kind).font(.caption)
                    }
                }
            }
        }.frame(height: 155)
    }

    private func context(_ line: String, token: VariableReference?) -> AttributedString {
        guard let token, let range = token.range(in: line), let span = Range(range, in: line) else {
            return AttributedString(line)
        }
        let prefix = line[..<span.lowerBound].drop(while: { $0.isWhitespace })
        var context = AttributedString((prefix.count > 24 ? "…" : "") + String(prefix.suffix(24)))
        var match = AttributedString(token.name)
        match.backgroundColor = Color.yellow
        match.foregroundColor = Color.black
        context.append(match)
        context.append(AttributedString(String(line[span.upperBound...])))
        return context
    }

    private func primary(_ operation: LinuxWorkspace.Edit) -> String {
        switch operation {
        case .debug: "Start"
        case .jump: "Jump"
        case .save: "Save"
        default: "Apply"
        }
    }
}

struct DebugInspector: View {
    let model: LinuxWorkspace
    private var debug: DebugSession { model.debugger }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("LLDB   ·   " + debug.phase.rawValue).font(.headline)
            Text(debug.reason).font(.footnote).lineLimit(2)
            HStack(spacing: 6) {
                if debug.phase == .running {
                    Button("Pause") { debug.pause() }
                } else {
                    Button("Into") { debug.stepInto() }
                    Button("Over") { debug.stepOver() }
                    Button("Out") { debug.stepOut() }
                    Button("Run to") { debug.runTo(model.instructionAddress) }
                }
            }.buttonStyle(.plain).foregroundStyle(Ink.blue).font(.system(size: 13, weight: .semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Stack").font(.headline)
                    ForEach(debug.frames) { frame in
                        Button(frame.name) { debug.selectFrame(frame.id) }.buttonStyle(.plain)
                    }
                    values("Locals", debug.locals)
                    values("Registers", debug.registers)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(10).background(Ink.light)
    }

    private func values(_ title: String, _ rows: [DebugValue]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.headline)
            ForEach(rows) { row in
                Text(row.name + "   " + row.value).font(Ink.mono).lineLimit(1)
                    .foregroundStyle(debug.changedRegisters.contains(row.name) ? Ink.blue : Ink.dark)
            }
        }
    }
}
