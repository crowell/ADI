import SwiftUI
import Foundation

struct Toolbar: View {
    let model: LinuxWorkspace
    let focusFunctions: () -> Void
    let toggleOutput: () -> Void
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
            action("Open", "Open binary or database (Ctrl+O)") { model.choosing = true }.disabled(debug.active)
            if model.active {
                action("Save", "Save database as (Ctrl+S)") { model.saveAs() }
                Divider().frame(height: 21)
                action("←", "Back (Esc)") { model.historyMove(false) }.disabled(model.history.previous.isEmpty)
                action("→", "Forward") { model.historyMove(true) }.disabled(model.history.next.isEmpty)
                action("Jump", "Go to address, function or symbol (G)") { model.prompt(.jump) }
                action("Xrefs", "Cross references (X)") { model.xrefs() }
                action("Name", "Rename (N)") { model.rename() }
                action("Type", "Set type (Y)") { model.setType() }
                action(";", "Edit comment (;)") { model.prompt(.comment, model.database?.comments[model.address] ?? "") }
                Divider().frame(height: 21)
                action(model.tab == .disassembly && model.useGraph ? "Text" : "Graph", "Change disassembly view (Space)") {
                    if model.tab != .disassembly { model.graph = true; model.display(.disassembly) }
                    else { model.switchGraph() }
                }
                action("{ }", "Decompile (F5)") { model.display(.pseudo) }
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
                    if case .assign = edit {
                        Text("Enter a type or select a struct pointer below.").font(.footnote)
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 3) {
                                ForEach(model.types.filter { ["Struct","Union","Typedef"].contains($0.kind) }) { type in
                                    HStack {
                                        Button(type.name) { model.text = type.name }
                                        Button(type.name + " *") { model.text = type.name + " *" }
                                        Text(type.kind).font(.caption)
                                    }
                                }
                            }
                        }.frame(height: 155)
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
                if model.hits.isEmpty { Text("No references to display.") }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.hits.indices, id: \.self) { i in
                            let row = model.hits[i]
                            Button {
                                let view = model.tab == .pseudo ? Subview.pseudo : .disassembly
                                model.dismiss()
                                model.navigate(row.address, in: view)
                            } label: {
                                HStack {
                                    Text(row.address.r2Address).foregroundStyle(Ink.blue)
                                    Text(row.name)
                                    Text(row.detail).lineLimit(1)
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
                    Button("Run to") { debug.runTo(model.address) }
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
