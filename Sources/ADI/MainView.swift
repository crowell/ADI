import SwiftUI

struct MainView: View {
    @Bindable var model: Workspace
    @State private var monitor: Any?
    @State private var targeted = false
    @State private var launched = false

    var body: some View {
        ZStack {
            if model.info != nil {
                Desktop(model: model)
            } else {
                QuickStart(model: model)
            }
            if model.savingProject {
                Color.black.opacity(0.18).ignoresSafeArea()
                ProgressView("Saving project…").padding(28).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            } else if let input = model.opening {
                Color.black.opacity(0.18).ignoresSafeArea()
                VStack(spacing: 16) {
                    ProgressView()
                    Text(input.lastPathComponent).font(.headline).lineLimit(1)
                    Text(NativeProject.matches(input) ? "Loading radare2 project…" : "Running radare2 autoanalysis…").foregroundStyle(.secondary)
                    Button("Cancel") { model.cancelOpen() }.keyboardShortcut(.cancelAction)
                }
                .padding(28).frame(width: 360).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                .shadow(radius: 12, y: 5)
            }
        }
        .frame(minWidth: 900, maxWidth: .infinity, minHeight: 570, maxHeight: .infinity)
        .navigationTitle(model.binary.map { "ADI – " + $0.path } ?? "ADI")
        .sheet(item: $model.dialog) { dialog in AnalysisSheet(model: model, kind: dialog) }
        .sheet(item: $model.typeDialog) { dialog in TypeEditor(model: model, dialog: dialog) }
        .sheet(item: $model.structDialog) { dialog in StructTypeSheet(model: model, dialog: dialog) }
        .sheet(isPresented: $model.debugLaunchVisible) { DebugLaunchSheet(model: model) }
        .alert("ADI", isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } })) {
            Button("OK") { model.failure = nil }
        } message: { Text(model.failure ?? "") }
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 10).stroke(.tint, lineWidth: 5)
                    .background(Color.accentColor.opacity(0.1)).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let item = urls.first, item.isFileURL else { return false }
            model.open(item)
            return true
        } isTargeted: { targeted = $0 }
        .onOpenURL { model.open($0) }
        .onAppear {
            if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak workspace = model] event in
                    workspace?.keyDown(event) == true ? nil : event
                }
            }
            if !launched {
                launched = true
                if let file = CommandLine.arguments.dropFirst().first, !file.hasPrefix("-") {
                    model.open(URL(fileURLWithPath: file))
                }
            }
        }
        .onDisappear {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            model.cancelOpen()
            model.closeFile()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            model.cancelOpen()
            model.debugger.reset()
            model.docking.closeAll()
            model.engine.close()
        }
    }
}

private struct QuickStart: View {
    @Bindable var model: Workspace
    @State private var recent: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high)
                    .frame(width: 84, height: 84).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("ADI").font(.system(size: 34, weight: .bold)).fontWidth(.expanded)
                        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                            Text(verbatim: version).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    Text("Quick start").font(.title3).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Keyboard shortcuts") { model.dialog = .shortcuts }.buttonStyle(.link)
            }.padding(.bottom, 20)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 13) {
                GridRow {
                    Button { model.chooseFile() } label: { Text("New…").frame(width: 90) }.keyboardShortcut(.defaultAction)
                    Text("Disassemble a new file")
                    Spacer().gridCellUnsizedAxes(.vertical)
                    Text("⌘O").foregroundStyle(.secondary)
                }
                if let sample = Workspace.sample {
                    GridRow {
                        Button { model.open(sample) } label: { Text("Sample").frame(width: 90) }
                        Text("Explore the WordCount example")
                    }
                }
                GridRow {
                    Button {
                        if let item = recent ?? model.recents.first { model.open(URL(filePath: item)) }
                    } label: { Text("Previous").frame(width: 90) }.disabled(model.recents.isEmpty)
                    Text("Load a previous disassembly")
                }
            }
            List(model.recents, id: \.self, selection: $recent) { path in
                Text(path).lineLimit(1).truncationMode(.middle).tag(path)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    .onTapGesture(count: 2) { model.open(URL(filePath: path)) }
            }
            .listStyle(.bordered).frame(height: 152)
            .overlay {
                if model.recents.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "arrow.down.doc").font(.title)
                        Text("Drop a binary or app here")
                    }.foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 18)
            HStack {
                Text("radare2  ·  pdc  ·  r2ghidra  ·  Kuna").foregroundStyle(.secondary)
                Spacer()
                Button("Clear recents") {
                    recent = nil
                    model.recents = []
                    UserDefaults.standard.removeObject(forKey: "recentFiles")
                    NSDocumentController.shared.clearRecentDocuments(nil)
                }.buttonStyle(.link).disabled(model.recents.isEmpty)
            }
        }
        .padding(28).frame(width: 530)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).stroke(.quaternary))
        .shadow(color: Color.black.opacity(0.1), radius: 16, y: 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.chrome)
    }
}

struct DecompilerChoices: View {
    let model: Workspace

    var body: some View {
        if let info = model.info {
            ForEach(DecompilerBackend.choices(in: info), id: \.self) { backend in
                Button { model.selectDecompiler(backend) } label: {
                    if !info.decompilers.contains(backend) {
                        Text("\(backend.title) (unavailable)…")
                    } else if model.decompiler == backend {
                        Label(backend.title, systemImage: "checkmark")
                    } else {
                        Text(backend.title)
                    }
                }
            }
        }
    }
}

private struct DecompilerMenu: View {
    let model: Workspace

    var body: some View {
        if let info = model.info {
            Menu {
                DecompilerChoices(model: model)
            } label: {
                Text(info.decompilers.contains(model.decompiler) ? model.decompiler.title : "Decompiler")
            }
            .menuStyle(.borderlessButton).controlSize(.small).fixedSize()
            .accessibilityLabel("Decompiler")
            .help("Choose a decompiler for Pseudocode-A (F5)")
            .disabled(!model.active)
        }
    }
}

private struct Desktop: View {
    @Bindable var model: Workspace

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceToolbar(model: model)
            Rule()
            if let scale = model.scale {
                NavigationBand(model: model, scale: scale)
                Rule()
            }
            DockWorkspace(model: model)
            Rule()
            HStack(spacing: 18) {
                Text(model.loading ? "AU: busy" : "AU: idle")
                if model.debugger.phase == .idle {
                    Text("Down")
                } else {
                    if model.debugger.phase != .exited {
                        Text(model.debugger.phase.rawValue.capitalized).foregroundStyle(model.debugger.phase == .failed ? Color.red : .primary)
                    }
                    if let pid = model.debugger.processID { Text("PID " + String(pid)) }
                    Text(model.debugger.reason).lineLimit(1).truncationMode(.tail)
                }
                if let space = model.freeSpace { Text("Disk: \(space)") }
                Spacer()
                Text(model.info?.format ?? "")
                Text(model.info?.arch ?? "")
                Text("radare2")
                DecompilerMenu(model: model)
            }.font(.custom("Menlo", size: 11.5)).lineLimit(1)
                .padding(.horizontal, 6).frame(height: 22).background(Metal())
        }
        .background(Color.chrome)
        .onAppear { DispatchQueue.main.async { NSApp.mainWindow?.makeFirstResponder(nil) } }
    }

}

struct AnalysisInspector: View {
    let model: Workspace
    let view: Subview
    var pc: UInt64? { model.debugger.phase == .paused ? model.debugger.pc : nil }
    var search: String { model.tab == view ? model.search : "" }

    var body: some View {
        VStack(spacing: 0) {
            if model.findVisible && model.tab == view { FindBar(model: model) }
            if view == .pseudo, model.aiCodeKey != nil { AICodeControls(model: model) }
            inspector.frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.workSurface).clipped()
                .simultaneousGesture(TapGesture().onEnded { model.focus(view) })
            Rule()
            ViewStatus(model: model, viewport: model.viewport, view: view)
        }
    }

    @ViewBuilder var inspector: some View {
        if let error = model.viewErrors[view] {
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle").font(.title)
                Text(error).multilineTextAlignment(.center)
                HStack {
                    Button("Retry") { model.refresh() }
                    if view != .hex { Button("Hex view") { model.show(.hex) } }
                    Button("Jump…") { model.perform(.jump) }
                }
            }.padding()
        } else if model.loadingViews.contains(view) {
            ProgressView(view == .pseudo ? "Decompiling with \(model.decompiler.title)…" : "Loading…").controlSize(.small)
        } else {
            switch view {
            case .disassembly:
                let arm = model.info?.isARM == true
                let selection = model.displayAddress(model.address)
                let displayPC = pc.map(model.displayAddress)
                let breakpoints = Set(model.debugger.breakpoints.map(model.displayAddress))
                if model.usesGraph {
                    GraphView(blocks: model.blocks, function: model.function, arm: arm, selection: selection,
                              fontSize: model.fontSize, selectedOperand: model.selectedOperand, selectOperand: model.selectOperand,
                              follow: model.follow, action: model.performAssemblyAction, viewport: model.viewport,
                              breakpoints: breakpoints, programCounter: displayPC)
                } else {
                    ListingView(instructions: model.instructions, functions: model.info?.functions(in: model.instructions) ?? [],
                                generation: model.listingPager.generation, requestPage: model.requestListingPage,
                                section: model.section?.shortName ?? "seg", arm: arm, selection: selection,
                                fontSize: model.fontSize, showBytes: model.showBytes, search: search,
                                selectedOperand: model.selectedOperand, selectOperand: model.selectOperand,
                                follow: model.follow, action: model.performAssemblyAction,
                                jump: { model.navigate(to: $0) }, breakpoints: breakpoints, programCounter: displayPC)
                }
            case .pseudo:
                PseudocodeView(code: model.pseudocode, fontSize: model.fontSize, search: search,
                               followSymbol: model.followSymbol, lineAddresses: model.lineAddresses,
                               selection: model.address, select: { destination in
                    if model.function?.contains(destination) == true { model.select(destination, in: .pseudo) }
                }, breakpoints: model.debugger.breakpoints, programCounter: pc,
                action: { model.perform($0, at: $1) }, function: model.function,
                decompiler: model.usedPDCFallback ? .pdc : model.decompiler, canEditFunction: { model.editableFunction($0) != nil },
                variables: model.pseudoVariables, selectToken: { token in
                    model.selectedVariable = token.variable
                    model.selectedMember = token.member
                    model.selectedReference = token.reference
                    model.selectedFunction = token.function
                },
                setStructure: { model.showStructTypes(variable: $0, creating: $1) },
                tokenAction: { action in
                    model.focus(.pseudo)
                    model.perform(action)
                }, variableJump: model.variableJump, variableReferences: model.pseudoReferences,
                memberReferences: model.pseudoMembers, functionReferences: model.pseudoFunctions)
            case .types: TypeBrowser(model: model)
            case .hex: HexInspector(model: model)
            default: SymbolBrowser(model: model, tab: view).id(view)
            }
        }
    }
}

private struct ViewStatus: View {
    var model: Workspace
    @ObservedObject var viewport: GraphViewport
    let view: Subview
    var body: some View {
        HStack(spacing: 9) {
            if model.usesGraph && view == .disassembly {
                Text(String(format: "%.2f%% (%d,%d)", Double(viewport.zoom) * 100,
                            Int(viewport.visibleRect.minX), Int(viewport.visibleRect.minY)))
            }
            Text("\(model.section?.shortName ?? ""):\(model.address.padded(model.bits))")
            if let function = model.function {
                let delta = model.address - function.address
                Text(function.displayName + (delta == 0 ? "" : "+" + delta.hex))
            }
            if view == .disassembly && model.tabs.contains(.hex) {
                Text("(Synchronized with Hex View-1)").layoutPriority(-1)
            }
            if view == .pseudo, !model.displayOnlyTypes.isEmpty {
                Text("Display type only · " + model.displayOnlyTypes.sorted().joined(separator: ", "))
                    .foregroundStyle(.secondary)
                    .help("The declaration shows your saved type. \(model.decompiler.title) could not propagate it through expressions.")
            }
            if view == .pseudo, !model.unresolvedTypes.isEmpty {
                let label = model.decompiler == .kuna ? "Unmatched edits" : "Unmatched type"
                Text(label + " · " + model.unresolvedTypes.sorted().joined(separator: ", "))
                    .foregroundStyle(.orange)
            }
            Spacer(minLength: 0)
            if view == .pseudo, model.dock.site(of: .view(.pseudo)) == .floating { DecompilerMenu(model: model) }
        }.font(.custom("Menlo", size: 12)).lineLimit(1)
            .padding(.horizontal, 5).frame(height: 20).background(Metal())
    }
}
