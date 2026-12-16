import SwiftUI
import Foundation

@main
struct LinuxADI: App {
    @State private var model = LinuxWorkspace()

    var body: some Scene {
        Window("ADI", id: "main") { Desktop(model: model, floating: nil) }
            .defaultSize(width: 1320, height: 818)
        WindowGroup("ADI", id: "panel", for: Subview.self) { panel in
            if let view = panel.wrappedValue { Desktop(model: model, floating: view) }
        }
        .defaultLaunchBehavior(.suppressed)
        .defaultSize(width: 810, height: 570)
    }
}

enum Ink {
    static let blue = Color(red: 0.035, green: 0.40, blue: 0.83)
    static let cyan = Color(red: 0.00, green: 0.62, blue: 0.84)
    static let lilac = Color(red: 0.95, green: 0.62, blue: 0.94)
    static let dark = Color(red: 0.08, green: 0.14, blue: 0.27)
    static let line = Color(red: 0.76, green: 0.79, blue: 0.82)
    static let bar = Color(red: 0.93, green: 0.94, blue: 0.95)
    static let light = Color(red: 0.97, green: 0.98, blue: 0.99)
    static let mono = Font.system(size: 13, design: .monospaced)
}

struct Desktop: View {
    let model: LinuxWorkspace
    let floating: Subview?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var preview: TabDrop?
    @FocusState private var filterFocus: Bool
    @FocusState private var tableFocus: Subview?
    @FocusState private var consoleFocus: Bool
    @FocusState private var codeFocus: Subview?

    var body: some View {
        VStack(spacing: 0) {
            if let floating {
                header(floating)
                pane(floating)
                status
            } else {
                mainWindow
            }
            if !model.error.isEmpty {
                HStack {
                    Text(model.error).foregroundStyle(Color.red).lineLimit(3)
                    Spacer()
                    Button("Dismiss") { model.error = "" }
                }.padding(8).background(Ink.bar)
            }
        }
        .font(.system(size: 13)).foregroundStyle(Ink.dark)
        .frame(minWidth: floating == nil ? 960 : 360, maxWidth: .infinity,
               minHeight: floating == nil ? 590 : 210, maxHeight: .infinity)
        .background(Ink.light)
        .disabled(model.opening != nil || model.edit != nil || !model.resultTitle.isEmpty)
        .overlay {
            if let opening = model.opening {
                VStack(spacing: 12) {
                    Text("Analyzing \(opening)…").font(.headline)
                    Button("Cancel") { model.cancelOpen() }
                }.padding(28).background(Color.white)
            }
        }
        .overlay {
            if ownsSelection && (model.edit != nil || !model.resultTitle.isEmpty) {
                ZStack {
                    Color.black.opacity(0.24)
                    Editor(model: model).background(Color.white)
                }
            }
        }
        .onKeyPress(phases: .down) { key in handle(key) }
        .onAppear { if floating == nil { model.start() } }
        .onDisappear {
            if let floating {
                if model.layout.floating.contains(floating) { model.place(floating, at: nil) }
            } else {
                let panels = model.layout.floating
                model.layout = TabLayout()
                for panel in panels { dismissWindow(id: "panel", value: panel) }
                model.close()
            }
        }
    }

    private var ownsSelection: Bool {
        if let floating { return model.tab == floating }
        return !model.layout.floating.contains(model.tab)
    }

    private var mainWindow: some View {
        @Bindable var workspace = model
        return VStack(spacing: 0) {
            Toolbar(model: model)
            if let info = model.info {
                NavigationBand(model: model, info: info)
                Divider()
                HStack(spacing: 0) {
                    sidebar(info)
                    Divider()
                    VStack(spacing: 0) {
                        surface
                        Divider()
                        status
                    }
                    if model.debugger.active {
                        Divider()
                        DebugInspector(model: model).frame(width: 295)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                if model.outputVisible { output }
            } else { start }
        }
        .fileImporter(isPresented: $workspace.choosing, allowedContentTypes: [.data]) { result in
            do { model.open(try result.get()) } catch { model.error = error.localizedDescription }
        }
    }

    private var start: some View {
        VStack(spacing: 18) {
            Text("ADI").font(.system(size: 42, weight: .bold)).foregroundStyle(Ink.blue)
            Text("Binary analysis with radare2 and r2ghidra").font(.title3)
            HStack(spacing: 12) {
                Button("Open file…") { model.choosing = true }.keyboardShortcut("o", modifiers: .control)
                if let sample = model.sample { Button("Open WordCount") { model.open(sample) } }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sidebar(_ info: BinaryInfo) -> some View {
        @Bindable var workspace = model
        let needle = model.functionFilter
        let functions = needle.isEmpty ? info.functions : info.functions.filter {
            $0.displayName.localizedCaseInsensitiveContains(needle) || $0.address.hex.localizedCaseInsensitiveContains(needle)
        }
        let current = model.function?.address
        return VStack(spacing: 0) {
            HStack {
                Text("Functions").font(.system(size: 14, weight: .semibold))
                Spacer()
                Text("\(functions.count)").font(.caption)
            }.padding(.horizontal, 10).frame(height: 32).background(Ink.bar)
            TextField("Filter by name or address", text: $workspace.functionFilter)
                .focused($filterFocus).padding(6)
            Divider()
            ScrollViewReader { reader in
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(functions) { function in
                            functionRow(function, active: function.address == current).id(function.address)
                        }
                    }
                }
                .onChange(of: current, initial: true) { _, next in
                    if let next { reader.scrollTo(next) }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.layout.visible.contains(.disassembly) && model.useGraph && !model.blocks.isEmpty {
                Divider()
                Overview(model: model)
            }
        }.frame(width: 266).background(Color.white)
    }

    private func functionRow(_ function: FunctionInfo, active: Bool) -> some View {
        Button {
            model.navigate(function.address, in: model.tab == .pseudo ? .pseudo : .disassembly)
        } label: {
            HStack(spacing: 6) {
                Text("ƒ").font(.system(size: 15, weight: .bold))
                Text(function.displayName).lineLimit(1)
                Spacer(minLength: 2)
                Text(function.address.hex).font(.system(size: 12, design: .monospaced))
            }
            .padding(.horizontal, 9).frame(maxWidth: .infinity, minHeight: 23)
            .foregroundStyle(active ? Color.white : Ink.dark)
            .background(active ? Ink.blue : (function.isImport ? Ink.lilac.opacity(0.25) : Color.white))
        }.buttonStyle(.plain)
    }

    private var surface: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                LinuxTabStrip(items: model.layout.main, current: model.layout.primary, height: proxy.size.height,
                              select: model.display, dropped: move, preview: { preview = $0 })
                Divider()
                SplitSurface(side: model.layout.side, split: model.layout.secondary != nil) {
                    pane(model.layout.primary)
                } secondary: {
                    if let secondary = model.layout.secondary {
                        VStack(spacing: 0) {
                            header(secondary)
                                .simultaneousGesture(DragGesture(minimumDistance: 6, coordinateSpace: .named("workspace"))
                                    .onChanged { drag in
                                        preview = TabDrop.target(at: drag.location, in: proxy.size, count: model.layout.main.count)
                                    }
                                    .onEnded { drag in
                                        preview = nil
                                        move(secondary, TabDrop.target(at: drag.location, in: proxy.size, count: model.layout.main.count))
                                    })
                            pane(secondary)
                        }
                    }
                }
                .overlay { DockHint(drop: preview).allowsHitTesting(false) }
            }
            .coordinateSpace(name: "workspace")
        }
    }

    private func move(_ view: Subview, _ drop: TabDrop) {
        // Opening a Qt window can synchronously lay out every host. Finish
        // delivering the pointer event before removing its source pane.
        Task { @MainActor in
            guard model.active else { return }
            model.place(view, at: drop)
            if model.layout.floating.contains(view) { openWindow(id: "panel", value: view) }
            else if floating != nil { dismissWindow() }
        }
    }

    private func header(_ view: Subview) -> some View {
        HStack(spacing: 12) {
            Text(view.rawValue).font(.system(size: 13, weight: .semibold))
                .onTapGesture { model.activate(view) }
            Spacer()
            if floating == nil {
                Button("Float") { move(view, .floating) }
            } else {
                Button("Left") { move(view, .left) }
                Button("Right") { move(view, .right) }
                Button("Bottom") { move(view, .bottom) }
            }
            Button("Dock") {
                model.place(view, at: nil)
                if floating != nil { dismissWindow() }
            }
        }
        .padding(.horizontal, 8).frame(height: 32).background(Ink.bar)
    }

    private func pane(_ view: Subview) -> some View {
        inspector(view)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color.white).clipped()
            .focusable().focused($codeFocus, equals: view)
            .onChange(of: model.loadingViews.contains(view), initial: true) { _, busy in
                if !busy && model.tab == view && !view.isTable { codeFocus = view }
            }
            .onChange(of: model.operand) { _, _ in if model.tab == view { codeFocus = view } }
            .onChange(of: model.reference) { _, _ in if model.tab == view { codeFocus = view } }
            .onChange(of: model.edit == nil && model.resultTitle.isEmpty) { _, ready in
                if ready && model.tab == view { codeFocus = view }
            }
            .id(view)
    }

    @ViewBuilder private func inspector(_ view: Subview) -> some View {
        if model.loadingViews.contains(view) {
            Text("Loading \(view.rawValue)…").padding()
        } else if let message = model.failedViews[view] {
            VStack(alignment: .leading) {
                Text(message)
                Button("Reload \(view.rawValue)") { model.render() }
            }.padding()
        } else if let info = model.info {
            switch view {
            case .disassembly:
                LinuxDisassembly(blocks: model.blocks, instructions: model.instructions, function: model.function,
                    graph: model.useGraph, arm: info.isARM, address: model.address, selectedOperand: model.operand,
                    zoom: model.zoom, select: { model.select($0, $1, in: .disassembly) },
                    follow: model.follow, breakpoints: model.debugger.breakpoints,
                    programCounter: model.debugger.pc)
            case .pseudo: Pseudocode(model: model)
            case .hex: HexView(model: model)
            default: TableView(model: model, view: view, focus: $tableFocus)
            }
        }
    }

    private var status: some View {
        let function = model.function
        let offset = function.map { $0.displayName + "+" + (model.address - $0.address).hex } ?? ""
        return HStack(spacing: 14) {
            Text(model.address.r2Address)
            Text(offset)
            if let token = model.operand { Text(token.text).foregroundStyle(Ink.blue) }
            Spacer()
            Text(model.info?.format ?? "")
            Text(model.info?.arch ?? "")
            Text("radare2")
            if model.info?.hasDecompiler == true { Text("r2ghidra") }
        }
        .font(Ink.mono).lineLimit(1).padding(.horizontal, 9).frame(height: 26).background(Ink.bar)
    }

    private var output: some View {
        @Bindable var workspace = model
        return VStack(spacing: 0) {
            Divider()
            HStack {
                Text("Output").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("Clear") { model.logs = [] }.buttonStyle(.plain)
            }.padding(.horizontal, 10).frame(height: 24).background(Ink.bar)
            GeometryReader { proxy in
                ScrollViewReader { reader in
                    ScrollView([.horizontal, .vertical]) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(model.logs.indices, id: \.self) { i in
                                Text(verbatim: model.logs[i]).font(Ink.mono).fixedSize().id(i)
                            }
                        }.padding(6).frame(minWidth: proxy.size.width, alignment: .leading)
                    }
                    .onChange(of: model.logs.last, initial: true) { _, _ in
                        if let end = model.logs.indices.last { reader.scrollTo(end, anchor: .bottomLeading) }
                    }
                }
            }.frame(height: 66)
            HStack {
                Text("r2").font(Ink.mono).foregroundStyle(Ink.blue)
                TextField("Enter an r2 query, or ? for help", text: $workspace.command)
                    .focused($consoleFocus).onSubmit { model.query() }
            }.padding(.horizontal, 9).padding(.vertical, 4)
        }.background(Color.white)
    }

    private func handle(_ event: KeyPress) -> KeyPress.Result {
        guard model.active, !model.choosing, model.edit == nil, model.resultTitle.isEmpty else { return .ignored }
        if let floating { model.activate(floating) }
        else if !ownsSelection { model.activate(model.layout.primary) }
        let key = event.key
        if event.modifiers.contains(.control) {
            switch key {
            case "o": model.choosing = true
            case "l": model.outputVisible = true; consoleFocus = true
            case "f": filterFocus = true
            case "s": model.saveAs()
            case "i": model.prompt(.declaration(nil))
            default: return .ignored
            }
            return .handled
        }
        if filterFocus || consoleFocus || tableFocus != nil {
            guard key == .escape else { return .ignored }
            filterFocus = false
            consoleFocus = false
            tableFocus = nil
            codeFocus = model.tab
            return .handled
        }
        guard !model.loading, !model.renderFailed else { return .ignored }
        switch key {
        case .space: model.switchGraph()
        case .tab: model.display(model.tab == .pseudo ? .disassembly : .pseudo)
        case .escape: model.historyMove(false)
        case .return:
            if let target = model.callee ?? model.operand?.target ?? model.selectedLine?.target { model.follow(target) }
        case "g": model.prompt(.jump)
        case "n": model.rename()
        case "x": model.xrefs()
        case "y": model.setType()
        case ";": model.prompt(.comment, model.database?.comments[model.address] ?? "")
        case "\u{f705}": model.toggleBreakpoint()
        case "\u{f708}": model.display(.pseudo)
        case "\u{f70a}": model.debugger.stepInto()
        case "\u{f70b}": model.debugger.stepOver()
        case "\u{f70c}": model.run()
        default: return .ignored
        }
        return .handled
    }
}

extension LinuxWorkspace {
    func saveAs() {
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(binary?.lastPathComponent ?? "analysis")
        prompt(.save, document?.path ?? file.appendingPathExtension("adi").path)
    }

    func run() {
        if debugger.phase == .paused { debugger.resume() }
        else if !debugger.active { prompt(.debug) }
    }
}
