@_spi(Qt) import SwiftUI
import Foundation

@main
struct LinuxADI: App {
    @State private var model = LinuxWorkspace(desktopURL: DesktopSettings.file)

    var body: some Scene {
        Window("ADI", id: "main") { Desktop(model: model, floating: nil) }
            .defaultSize(width: 1320, height: 818)
            .qtWindowGeometry(geometry(for: nil))
        WindowGroup("ADI", id: "panel", for: DockPanel.self) { panel in
            if let view = panel.wrappedValue { Desktop(model: model, floating: view) }
        }
        .defaultLaunchBehavior(.suppressed)
        .defaultSize(width: 810, height: 570)
        .qtWindowGeometry(for: DockPanel.self) { panel in geometry(for: panel) }
    }

    private func geometry(for panel: DockPanel?) -> Binding<Data?> {
        Binding(get: { model.desktop[window: panel] }, set: { value in
            guard !model.closing, value != model.desktop[window: panel] else { return }
            if let panel, model.layout.site(of: panel) != .floating { return }
            model.desktop[window: panel] = value
        })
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
    let floating: DockPanel?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var preview: DockPreview?
    @FocusState private var filterFocus: Bool
    @State private var clickedFunction: UInt64?
    @FocusState private var tableFocus: Subview?
    @FocusState private var consoleFocus: Bool
    @FocusState private var codeFocus: Subview?

    var body: some View {
        VStack(spacing: 0) {
            if let floating {
                panelContent(floating, geometry: nil)
                if floating.view != nil { status }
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
                // During application shutdown Qt can close the hosts in any
                // order. Only a user closing an individual pane should dock it.
                Task { @MainActor in
                    if !model.closing && model.layout.floating.contains(floating) {
                        model.place(floating, at: nil)
                    }
                }
            } else {
                let panels = model.layout.floating
                model.close()
                Task { @MainActor in
                    for panel in panels { dismissWindow(id: "panel", value: panel) }
                }
            }
        }
    }

    private var ownsSelection: Bool {
        if let floating { return model.tab == floating.view }
        return !model.layout.floating.contains(.view(model.tab))
    }

    private var mainWindow: some View {
        @Bindable var workspace = model
        return VStack(spacing: 0) {
            Toolbar(model: model, focusFunctions: { focus(.functions) }, toggleOutput: toggleOutput, focusAI: { focus(.ai) })
            if let info = model.info {
                NavigationBand(model: model, info: info)
                Divider()
                HStack(spacing: 0) {
                    surface
                    if model.debugger.active {
                        Divider()
                        DebugInspector(model: model).frame(width: 295)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { start }
        }
        .onChange(of: model.info == nil ? [] : model.layout.floating) { previous, next in
            // Wait for a successful open. Never launch detached tools over the
            // welcome screen, or tear them down when opening another binary.
            Task { @MainActor in
                guard !model.closing else { return }
                for panel in previous.subtracting(next) where !model.layout.floating.contains(panel) {
                    dismissWindow(id: "panel", value: panel)
                }
                for panel in model.layout.panels(at: .floating) where !previous.contains(panel) {
                    openWindow(id: "panel", value: panel)
                }
            }
        }
        .fileImporter(isPresented: $workspace.choosing, allowedContentTypes: [.data]) { result in
            do { model.open(try result.get()) } catch { model.error = error.localizedDescription }
        }
    }

    private var start: some View {
        VStack(spacing: 18) {
            Text("ADI").font(.system(size: 42, weight: .bold)).foregroundStyle(Ink.blue)
            Text("Binary analysis with radare2").font(.title3)
            HStack(spacing: 12) {
                Button("Open file…") { model.choosing = true }.keyboardShortcut("o", modifiers: .control)
                if let sample = model.sample { Button("Open WordCount") { model.open(sample) } }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sidebar(_ info: BinaryInfo, geometry: DockGeometry?) -> some View {
        @Bindable var workspace = model
        let needle = model.functionFilter
        let functions = needle.isEmpty ? info.functions : info.functions.filter {
            $0.displayName.localizedCaseInsensitiveContains(needle) || $0.address.hex.localizedCaseInsensitiveContains(needle)
        }
        let current = model.function?.address
        return VStack(spacing: 0) {
            header(.functions, geometry: geometry, count: functions.count)
            TextField("Filter by name or address", text: $workspace.functionFilter)
                .focused($filterFocus).padding(6)
                .onChange(of: model.focusRequest, initial: true) { _, request in
                    if request == .functions { filterFocus = true; model.focusRequest = nil }
                }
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
                    defer { clickedFunction = nil }
                    if let next, next != clickedFunction { reader.scrollTo(next) }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.background(Color.white)
    }

    private func functionRow(_ function: FunctionInfo, active: Bool) -> some View {
        Button {
            clickedFunction = function.address
            model.navigate(function.address, in: model.tab == .pseudo ? .pseudo : .disassembly)
        } label: {
            HStack(spacing: 6) {
                Text("ƒ").font(.system(size: 15, weight: .bold))
                Text(function.displayName).lineLimit(1)
                Spacer(minLength: 2)
                Text(function.address.hex).font(.system(size: 12, design: .monospaced))
                    #if os(Windows)
                    // The native scrollbar occupies the trailing edge of the Qt scroll area.
                    .fixedSize().padding(.trailing, 16)
                    #endif
            }
            .padding(.horizontal, 9).frame(maxWidth: .infinity, minHeight: 23)
            .foregroundStyle(active ? Color.white : Ink.dark)
            .background(active ? Ink.blue : (function.isImport ? Ink.lilac.opacity(0.25) : Color.white))
        }.buttonStyle(.plain)
    }

    private var surface: some View {
        @Bindable var workspace = model
        return GeometryReader { proxy in
            let geometry = DockGeometry(size: proxy.size, layout: model.layout, sizes: model.desktop.sizes)
            let receiver = FloatingDockDrop(floating: model.layout.floating, geometry: geometry,
                                            count: model.layout.main.count, preview: $preview, move: move)
            ZStack(alignment: .topLeading) {
                ForEach(DockSite.allCases, id: \.self) { site in
                    if let frame = geometry.frames[site] {
                        stack(site, geometry: geometry)
                            .frame(width: frame.width, height: frame.height).clipped()
                            .offset(x: frame.minX, y: frame.minY)
                    }
                    if let frame = geometry.dividers[site] {
                        DockDivider(site: site, geometry: geometry, sizes: $workspace.desktop.sizes)
                            .frame(width: frame.width, height: frame.height)
                            .offset(x: frame.minX, y: frame.minY)
                    }
                }
                if let preview, case .site(let site) = preview.drop {
                    hint(for: preview.panel, at: site, size: proxy.size)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .coordinateSpace(name: "workspace")
            .onDrop(of: receiver.formats, delegate: receiver)
        }
    }

    private func hint(for panel: DockPanel, at site: DockSite, size: CGSize) -> some View {
        var next = model.layout
        next.place(panel, at: .site(site))
        let geometry = DockGeometry(size: size, layout: next, sizes: model.desktop.sizes)
        let fallback = CGRect(origin: .zero, size: size).insetBy(dx: size.width * 0.28, dy: size.height * 0.27)
        return DockHint(site: site, rect: geometry.frames[site] ?? fallback)
    }

    @ViewBuilder private func stack(_ site: DockSite, geometry: DockGeometry) -> some View {
        let panels = model.layout.panels(at: site)
        if site == .center {
            VStack(spacing: 0) {
                LinuxTabStrip(items: model.layout.main, current: model.layout.primary, geometry: geometry,
                              select: model.display, move: move, preview: $preview)
                Divider()
                pane(model.layout.primary)
                Divider()
                status
            }
        } else if let active = model.layout.active(at: site) {
            VStack(spacing: 0) {
                panelContent(active, geometry: geometry)
                if panels.count > 1 {
                    selectors(panels, active: active, geometry: geometry)
                }
            }
            .background(Color.white)
        }
    }

    @ViewBuilder private var overview: some View {
        if model.layout.visible.contains(.disassembly) && model.useGraph && !model.blocks.isEmpty {
            Divider()
            Overview(model: model)
        }
    }

    private func selectors(_ panels: [DockPanel], active: DockPanel, geometry: DockGeometry) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 0) {
                ForEach(panels) { panel in
                    DockHandle(panel: panel, geometry: geometry, count: model.layout.main.count,
                               preview: $preview, move: move) {
                        Button { model.reveal(panel) } label: {
                            Text(panel.label).font(.system(size: 12)).lineLimit(1).fixedSize()
                                .padding(.horizontal, 10).frame(height: 24)
                                .foregroundStyle(panel == active ? Color.white : Ink.dark)
                                .background(panel == active ? Ink.blue : Ink.bar)
                        }.buttonStyle(.plain)
                    }
                }
            }
        }.frame(height: 25).background(Ink.bar)
    }

    @ViewBuilder private func panelContent(_ panel: DockPanel, geometry: DockGeometry?) -> some View {
        switch panel {
        case .view(let view):
            header(panel, geometry: geometry)
            if view == .pseudo, model.aiCodeKey != nil { AICodeControls(model: model) }
            pane(view)
        case .functions:
            if let info = model.info {
                GeometryReader { proxy in
                    VStack(spacing: 0) {
                        sidebar(info, geometry: geometry)
                        if proxy.size.height >= 360 { overview }
                    }
                }
            }
        case .output:
            header(panel, geometry: geometry)
            output
        case .ai:
            header(panel, geometry: geometry)
            AIChatView(model: model, chat: model.ai)
        case .overview, .debug: EmptyView()
        }
    }

    private func move(_ panel: DockPanel, _ drop: TabDrop?) {
        // A Qt window change can synchronously lay out every host. Finish
        // delivering the pointer event before removing its source pane.
        Task { @MainActor in
            guard model.active else { return }
            model.place(panel, at: drop)
        }
    }

    private func focus(_ tool: DockPanel) {
        model.reveal(tool)
        model.focusRequest = tool
        if model.layout.floating.contains(tool) { openWindow(id: "panel", value: tool) }
        else if floating != nil { openWindow(id: "main") }
    }

    private func toggleOutput() {
        let site = model.layout.site(of: .output)
        if site == .floating || model.layout.active(at: site) == .output {
            model.hideOutput()
        } else { focus(.output) }
    }

    private func header(_ panel: DockPanel, geometry: DockGeometry?, count: Int? = nil) -> some View {
        HStack(spacing: 8) {
            if let geometry {
                DockHandle(panel: panel, geometry: geometry, count: model.layout.main.count,
                           preview: $preview, move: move) { title(panel, count: count) }
            } else {
                title(panel, count: count)
                    .onDrag { NSItemProvider(item: panel.title as NSString, typeIdentifier: FloatingDockDrop.format(panel)) }
                    .contextMenu { DockCommands(panel: panel, move: move) }
                Button("Left") { move(panel, .site(.left)) }.buttonStyle(.plain)
                Button("Right") { move(panel, .site(.right)) }.buttonStyle(.plain)
                Button("Bottom") { move(panel, .site(.bottom)) }.buttonStyle(.plain)
            }
            if panel == .output {
                Button("Clear") { model.logs = [] }.buttonStyle(.plain)
            }
            if panel == .ai { Button("Close") { model.hideAI() }.buttonStyle(.plain) }
            if floating == nil {
                Button("Float") { move(panel, .site(.floating)) }.buttonStyle(.plain)
                    .help("Detach " + panel.title)
            }
            if floating != nil || panel.home != model.layout.site(of: panel) {
                Button("Dock") { move(panel, nil) }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8).frame(height: 32).background(Ink.bar)
    }

    private func title(_ panel: DockPanel, count: Int?) -> some View {
        HStack(spacing: 5) {
            Text("⠿").foregroundStyle(Color.gray)
            Text(panel.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Spacer(minLength: 1)
            if let count { Text("\(count)").font(.caption) }
        }
        .frame(maxWidth: .infinity, minHeight: 32)
        .background(preview?.panel == panel ? Ink.cyan.opacity(0.22) : Ink.bar)
        .onTapGesture { model.reveal(panel) }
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
            .onChange(of: model.member) { _, key in
                if view == .types && model.tab == view && key != nil { codeFocus = view }
            }
            .onChange(of: model.edit == nil && model.resultTitle.isEmpty) { _, ready in
                if ready && model.tab == view { codeFocus = view }
            }
            .id(view)
    }

    @ViewBuilder private func inspector(_ view: Subview) -> some View {
        // Keep the type filter and scroll position while refreshing a field.
        if model.loadingViews.contains(view) && (view != .types || model.types.isEmpty) {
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
                    functions: model.useGraph ? [] : info.functions(in: model.instructions),
                    generation: model.listingPager.generation, extend: model.extendListing,
                    graph: model.useGraph, arm: info.isARM, address: model.address, selectedOperand: model.operand,
                    zoom: model.zoom, select: { model.select($0, $1, in: .disassembly) },
                    follow: model.follow, breakpoints: model.debugger.breakpoints,
                    programCounter: model.debugger.pc)
            case .pseudo: Pseudocode(model: model).id(model.decompiler)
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
            if model.tab == .hex, let anchor = model.hexAnchor, anchor != model.address {
                Text("\(model.hexSelection.range.count) bytes").foregroundStyle(Ink.blue)
            }
            if let token = model.operand { Text(token.text).foregroundStyle(Ink.blue) }
            if model.tab == .pseudo, let code = model.code {
                if !code.unresolvedTypes.isEmpty {
                    Text("Unresolved edits").foregroundStyle(Color.red)
                        .help(code.unresolvedTypes.sorted().joined(separator: ", "))
                } else if !code.displayOnlyTypes.isEmpty {
                    Text("Display type only").foregroundStyle(Color.gray)
                        .help(code.displayOnlyTypes.sorted().joined(separator: ", "))
                }
            }
            Spacer()
            Text(model.info?.format ?? "")
            Text(model.info?.arch ?? "")
            Text("radare2")
            if let info = model.info { decompilerMenu(info) }
        }
        .font(Ink.mono).lineLimit(1).padding(.horizontal, 9).frame(height: 26).background(Ink.bar)
    }

    private func decompilerMenu(_ info: BinaryInfo) -> some View {
        let current = model.decompiler
        return Menu(info.decompilers.contains(current) ? current.title : "Decompiler") {
            Text("Pseudocode decompiler")
            ForEach(DecompilerBackend.choices(in: info), id: \.self) { backend in
                if info.decompilers.contains(backend) {
                    Toggle(backend.title, isOn: Binding(get: { current == backend },
                        set: { _ in model.selectDecompiler(backend) }))
                } else {
                    Button("Set up \(backend.title)…") { model.selectDecompiler(backend) }
                }
            }
        }.help("Choose the decompiler for Pseudocode (F5)")
    }

    private var output: some View {
        @Bindable var workspace = model
        return VStack(spacing: 0) {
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
            }
            HStack {
                Text("r2").font(Ink.mono).foregroundStyle(Ink.blue)
                TextField("Enter an r2 query, or ? for help", text: $workspace.command)
                    .focused($consoleFocus).onSubmit { model.query() }
                    .onChange(of: model.focusRequest, initial: true) { _, request in
                        if request == .output { consoleFocus = true; model.focusRequest = nil }
                    }
            }.padding(.horizontal, 9).padding(.vertical, 4)
        }.background(Color.white)
    }

    private func handle(_ event: KeyPress) -> KeyPress.Result {
        if model.ai.editing { return .ignored }
        guard model.active, !model.choosing, model.edit == nil, model.resultTitle.isEmpty else { return .ignored }
        let key = event.key
        if event.modifiers.contains(.control) {
            switch key {
            case "o": model.choosing = true
            case "q" where !model.saving: dismissWindow(id: "main")
            case "l": focus(.output)
            case "f": focus(.functions)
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
        if let view = floating?.view { model.activate(view) }
        else if floating == nil && !ownsSelection { model.activate(model.layout.primary) }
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
        case ";": model.editComment()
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
        prompt(.save, document?.path ?? file.appendingPathExtension(NativeProject.fileExtension).path)
    }

    func run() {
        if debugger.phase == .paused { debugger.resume() }
        else if !debugger.active { prompt(.debug) }
    }
}
