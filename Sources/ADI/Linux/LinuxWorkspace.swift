import Foundation
import Observation

/// The Qt desktop owns presentation state. The engine, annotations, database
/// format, replay order and navigation history are shared with the Mac app.
@MainActor @Observable
final class LinuxWorkspace {
    var info: BinaryInfo?
    var binary: URL?
    var database: Database?
    var document: URL?
    var engine = R2Engine()
    let debugger = DebugSession()
    var ai = AIChat()
    var address: UInt64 = 0
    var desktop = DesktopLayout() {
        didSet {
            if desktop != oldValue { scheduleDesktopSave() }
        }
    }
    private(set) var desktopSaved = false
    private(set) var closing = false
    @ObservationIgnored private let desktopURL: URL?
    @ObservationIgnored private var desktopSave: Task<Void, Never>?
    @ObservationIgnored private var desktopWarning: String?
    var tab: Subview { desktop.tab }
    var layout: TabLayout { desktop.layout }
    var graph: Bool {
        get { desktop.graph }
        set { desktop.graph = newValue }
    }
    var zoom: CGFloat {
        get { desktop.zoom }
        set { desktop.zoom = newValue }
    }
    var history = NavigationHistory()
    var blocks: [BasicBlock] = []
    let listingPager = ListingPager()
    var instructions: [Instruction] {
        get { listingPager.lines }
        set { listingPager.reset(newValue) }
    }
    var operand: AssemblyToken?
    private(set) var decompiler = DecompilerBackend.r2ghidra
    var code: DecompiledFunction?
    var reference: VariableReference?
    var variable: String?
    var member: MemberKey?
    var selectedCall: VariableReference?
    var callee: UInt64? { selectedCall.flatMap { info?.functionTarget($0)?.address } }
    var stringTable: [SymbolRow]?
    var tables = [Subview: [SymbolRow]]()
    var types: [TypeInfo] = []
    private(set) var selectedTypeID: TypeInfo.ID?
    var bytes: [UInt8] = []
    var hexBase: UInt64 = 0
    var hexAnchor: UInt64?
    var hexSelection: HexSelection { HexSelection(anchor: hexAnchor ?? address, cursor: address) }
    var logs = [String]()
    var functionFilter = ""
    var command = ""
    var opening: String?
    var loadingViews = Set<Subview>()
    var failedViews = [Subview: String]()
    var loading: Bool { loadingViews.contains(tab) }
    var renderFailed: Bool { failedViews[tab] != nil }
    var error = ""
    var choosing = false
    var focusRequest: DockPanel?
    var edit: Edit?
    var text = ""
    var editError = ""
    var saving = false
    var hits = [SymbolRow]()
    var memberHits: [PseudocodeHit]?
    var resultTitle = ""
    var memberIndex = MemberIndex()
    private enum MemberJump {
        case exact(PseudocodeHit)
        case edited(MemberKey, occurrence: Int, base: String?)
    }
    @ObservationIgnored private var pendingMemberJump: MemberJump?
    @ObservationIgnored var searchTask: Task<Void, Never>?
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var pending: R2Engine?
    @ObservationIgnored private var renderTask: Task<Void, Never>?

    init(desktopURL: URL? = nil) {
        self.desktopURL = desktopURL
        guard let desktopURL, FileManager.default.fileExists(atPath: desktopURL.path) else { return }
        do {
            let saved = try DesktopSettings.read(from: desktopURL)
            desktop = saved.desktop
            desktopSaved = saved.pinned
        } catch {
            desktopWarning = "Could not restore the desktop. Using the default layout."
        }
    }

    var function: FunctionInfo? { info?.function(at: address) }
    var location: Location { Location(address: address, tab: tab) }
    var active: Bool { info != nil && opening == nil }
    var useGraph: Bool { graph && function != nil }
    var instructionAddress: UInt64 {
        selectedLine?.instructionAddress(containing: address) ?? address
    }
    var selectedLine: Instruction? {
        guard tab == .disassembly, !loading, !renderFailed else { return nil }
        if useGraph {
            for block in blocks {
                if let row = block.instructions.first(where: { $0.contains(address) }) { return row }
            }
            return nil
        }
        return listingPager.line(at: address)
    }

    func extendListing(_ direction: ListingDirection, visibleRows: Int) {
        guard let info, !closing, !useGraph, layout.visible.contains(.disassembly),
              !loadingViews.contains(.disassembly), failedViews[.disassembly] == nil else { return }
        listingPager.request(direction, engine: engine, info: info, combineAddresses: true, visibleRows: visibleRows,
            selection: { [weak self] in self?.address }, updateStrings: { [weak self] rows in
                guard let self, self.stringTable?.count != rows.count else { return }
                self.stringTable = rows
                if self.tables[.strings] != nil { self.tables[.strings] = rows }
            }) { [weak self] message in self?.log(message) }
    }

    var sample: URL? {
        #if os(Windows)
        let name = "WordCount.exe"
        let env = ExecutableSearch.windowsEnvironment(ProcessInfo.processInfo.environment)["ADI_SAMPLE"]
        #else
        let name = "WordCount"
        let env = ProcessInfo.processInfo.environment["ADI_SAMPLE"]
        #endif
        let sibling = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent(name)
        let candidates = [env.map { URL(fileURLWithPath: $0) }, sibling, URL(fileURLWithPath: ".build/Examples/\(name)")]
        return candidates.compactMap { $0 }.first { url in
            #if os(Windows)
            return FileManager.default.isReadableFile(atPath: url.path)
            #else
            return FileManager.default.isExecutableFile(atPath: url.path)
            #endif
        }
    }

    func log(_ message: String) {
        logs.append(contentsOf: message.components(separatedBy: .newlines).suffix(200))
        if logs.count > 300 { logs.removeFirst(logs.count - 300) }
    }

    func start() {
        let args = CommandLine.arguments.dropFirst()
        if let arg = args.first, arg != "--sample" {
            open(URL(fileURLWithPath: arg))
        } else if args.first == "--sample", let sample {
            open(sample)
        }
    }

    func close() {
        ai.shutdown()
        closing = true
        if desktopSave != nil { writeDesktop(pinned: false) }
        cancelOpen()
        dismiss()
        renderTask?.cancel()
        listingPager.cancel()
        debugger.reset()
        engine.close()
    }

    func cancelOpen() {
        openTask?.cancel()
        pending?.close()
        pending = nil
        opening = nil
    }

    func open(_ url: URL) {
        guard !debugger.active, !saving else { error = "Finish the current operation before opening a file."; return }
        cancelOpen()
        dismiss()
        error = ""
        opening = url.lastPathComponent
        let session = R2Engine()
        pending = session
        openTask = Task {
            do {
                let (path, edits, source, loaded, strings, warnings) = try await session.openDocument(url)
                try Task.checkCancellation()
                renderTask?.cancel()
                ai.shutdown()
                ai = AIChat()
                engine.close()
                engine = session
                binary = path
                database = edits
                document = source
                let firstOpen = info == nil
                info = loaded
                decompiler = .selected(for: loaded)
                history = NavigationHistory()
                tables = [:]
                code = nil
                blocks = []
                instructions = []
                bytes = []
                types = []
                selectedTypeID = nil
                stringTable = strings
                memberIndex = MemberIndex()
                command = ""
                functionFilter = ""
                logs = []
                log("Loaded \(path.lastPathComponent)   ·   \(loaded.format)   ·   \(loaded.arch)   ·   \(loaded.functions.count) functions")
                log(decompiler.status(in: loaded))
                if let desktopWarning {
                    log(desktopWarning)
                    self.desktopWarning = nil
                }
                warnings.forEach(log)
                debugger.reset()
                debugger.breakpoints = edits.breakpoints ?? []
                debugger.onOutput = { [weak self] in self?.log($0) }
                debugger.onStop = { [weak self] address in
                    if let address { self?.navigate(address, in: .disassembly) }
                }
                pending = nil
                opening = nil
                if firstOpen || desktopSaved {
                    // Navigating to disassembly would replace a restored tab.
                    select(loaded.entry)
                    render()
                } else {
                    // Opening a different file in this session still starts
                    // at its entry in the graph, with the current splits.
                    graph = true
                    navigate(loaded.entry, in: .disassembly, record: false)
                }
            } catch {
                session.close()
                guard !Task.isCancelled else { return }
                pending = nil
                opening = nil
                self.error = error.localizedDescription
            }
        }
    }

    func activate(_ view: Subview) {
        desktop.layout.activate(.view(view))
        if tab != view {
            desktop.tab = view
            select(address)
        }
    }

    func place(_ panel: DockPanel, at drop: TabDrop?) {
        let before = layout.visible
        if let drop { desktop.layout.place(panel, at: drop) }
        else { desktop.layout.dock(panel) }
        reconcile(before, selecting: panel.view)
    }

    func reveal(_ panel: DockPanel) {
        let before = layout.visible
        desktop.layout.activate(panel)
        reconcile(before, selecting: panel.view)
    }

    func hideAI() {
        let before = layout.visible
        desktop.layout.hideAI()
        reconcile(before)
    }

    func hideOutput() {
        let before = layout.visible
        desktop.layout.outputVisible = false
        reconcile(before)
    }

    // A tool may share a stack with an analysis view. Never send keyboard
    // actions to a document that just became hidden behind that tool.
    private func reconcile(_ before: Set<Subview>, selecting view: Subview? = nil) {
        let visible = layout.visible
        if let view { activate(view) }
        else if !visible.contains(tab) { activate(layout.primary) }
        if before != visible { render() }
    }

    // Coalesce resize events. A manually saved desktop stays fixed until the
    // user saves again or restores defaults, matching the Mac desktop commands.
    private func scheduleDesktopSave() {
        guard desktopURL != nil, !desktopSaved, !closing, info != nil else { return }
        desktopSave?.cancel()
        desktopSave = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            self?.writeDesktop(pinned: false)
        }
    }

    private func writeDesktop(pinned: Bool) {
        guard let desktopURL else { return }
        desktopSave?.cancel()
        desktopSave = nil
        do {
            try DesktopSettings(desktop, pinned: pinned).write(to: desktopURL)
            desktopSaved = pinned
            if pinned { log("Saved desktop for future sessions.") }
        } catch {
            self.error = "Could not save the desktop. \(error.localizedDescription)"
        }
    }

    func saveDesktop() { writeDesktop(pinned: true) }

    func restoreDesktop() {
        guard let desktopURL, desktopSaved else { return }
        do {
            let saved = try DesktopSettings.read(from: desktopURL)
            applyDesktop(saved.desktop)
            log("Restored the saved desktop.")
        } catch {
            self.error = "Could not restore the desktop. \(error.localizedDescription)"
        }
    }

    func resetDesktop() {
        applyDesktop(DesktopLayout(mainWindow: desktop.mainWindow))
        writeDesktop(pinned: false)
        log("Restored the default desktop.")
    }

    private func applyDesktop(_ value: DesktopLayout) {
        desktop = value
        focusRequest = nil
        select(address)
        render()
    }

    func select(_ value: UInt64, _ token: AssemblyToken? = nil, in source: Subview? = nil) {
        let previous = function?.address
        if let source { activate(source) }
        searchTask?.cancel()
        pendingMemberJump = nil
        hexAnchor = nil
        address = value
        operand = token
        member = token?.member
        reference = nil
        variable = nil
        selectedCall = nil
        if let source, layout.visible.count > 1 {
            let companions = layout.visible.subtracting([source])
            let needsCode = previous != function?.address && !companions.isDisjoint(with: [.disassembly, .pseudo])
            let needsHex = companions.contains(.hex) && (value < hexBase || value - hexBase >= UInt64(bytes.count))
            // Preserve the originating pane's cursor, filter and scroll position
            // while adjacent views catch up to the new address.
            if needsCode || needsHex { render(keeping: source) }
        }
    }

    func select(_ selection: PseudocodeSelection, at value: UInt64) {
        select(value, in: .pseudo)
        member = selection.member
        reference = selection.reference ?? selection.function
        variable = selection.variable
        selectedCall = selection.function
    }

    func selectType(_ record: TypeInfo, member key: MemberKey? = nil) {
        activate(.types)
        select(address)
        selectedTypeID = record.id
        if let key, record.members.contains(where: { $0.key == key }) { member = key }
    }

    func navigate(_ value: UInt64, in view: Subview = .disassembly, record: Bool = true) {
        guard active else { return }
        if record { history.visit(from: location, to: Location(address: value, tab: view)) }
        activate(view)
        select(value)
        render()
    }

    func follow(_ destination: UInt64) {
        let isCode = info?.function(at: destination) != nil || info?.section(at: destination)?.permissions.contains("x") == true
        navigate(destination, in: isCode ? .disassembly : .hex)
    }

    func followReference(_ row: SymbolRow, memberHit: PseudocodeHit?) {
        dismiss()
        guard let memberHit else {
            navigate(row.address, in: tab == .pseudo ? .pseudo : .disassembly)
            return
        }
        let start = memberHit.function.address
        guard let info, info.function(at: start) == memberHit.function,
              let backend = try? decompiler.memberBackend(in: info) else { return }
        if backend != decompiler { selectDecompiler(backend, remember: false) }
        navigate(info.function(at: row.address)?.address == start ? row.address : start, in: .pseudo)
        pendingMemberJump = .exact(memberHit)
    }

    func refreshMember(_ old: MemberKey, as name: String? = nil) {
        let key = MemberKey(owner: old.owner, name: name ?? old.name)
        if tab == .types, member == old {
            member = key
        } else if tab == .disassembly, member == old {
            select(address, AssemblyToken(text: key.name, member: key))
        } else if tab == .pseudo, member == old {
            // Editing a member can shift later columns on the same line. Track the
            // occurrence within this owner's references across the refresh.
            let occurrence = reference.flatMap { code?.memberReferences[old]?.firstIndex(of: $0) }
            let base = variable
            select(address)
            pendingMemberJump = .edited(key, occurrence: occurrence ?? 0, base: base)
        } else {
            select(address)
        }
        render()
    }

    func historyMove(_ forward: Bool) {
        let current = location
        if let next = history.move(from: current, forward: forward) {
            navigate(next.address, in: next.tab, record: false)
        }
    }

    func display(_ view: Subview) { navigate(address, in: view) }

    func selectDecompiler(_ backend: DecompilerBackend, remember: Bool = true) {
        guard active, let info, edit == nil, resultTitle.isEmpty else { return }
        guard info.decompilers.contains(backend) else {
            error = backend.unavailableMessage
            return
        }
        if remember { DecompilerBackend.preferred = backend }
        guard backend != decompiler else { return }
        decompiler = backend
        log(remember ? backend.status(in: info) : "Using \(backend.title) to show member references.")
        memberIndex = MemberIndex()
        code = nil
        failedViews[.pseudo] = nil
        // Keep selections in companion panes, but discard tokens bound to
        // the old pseudocode before the next render can accept input.
        if tab == .pseudo { select(address) }
        if layout.visible.contains(.pseudo) {
            // Rendering cancels the previous batch. Resume any unfinished
            // panes without disturbing completed splits or their scroll state.
            render([.pseudo] + Subview.allCases.filter { $0 != .pseudo && loadingViews.contains($0) })
        }
    }

    func reloadAICode() {
        if layout.visible.contains(.pseudo) {
            render([.pseudo] + Subview.allCases.filter { $0 != .pseudo && loadingViews.contains($0) })
        }
    }

    func switchGraph() {
        graph.toggle()
        display(.disassembly)
    }

    func render(keeping source: Subview? = nil) {
        let visible = layout.visible
        let views = ([tab] + Subview.allCases.filter { $0 != tab && visible.contains($0) })
            .filter { $0 != source }
        failedViews = [:]
        render(views)
    }

    private func render(_ views: [Subview]) {
        guard let info else { return }
        renderTask?.cancel()
        if views.contains(.disassembly) || !layout.visible.contains(.disassembly) { listingPager.cancel() }
        loadingViews = Set(views)
        error = ""
        let site = address, start = function?.address, session = engine
        renderTask = Task {
            for view in views {
                do {
                    try Task.checkCancellation()
                    try await load(view, info: info, site: site, start: start, session: session)
                } catch {
                    guard !Task.isCancelled else { return }
                    failedViews[view] = error.localizedDescription
                }
                guard !Task.isCancelled else { return }
                loadingViews.remove(view)
                // A layout change can remove a field or its assembly operand.
                if tab == view, view == .disassembly || view == .types, member != nil, selectedTypeField == nil {
                    select(address)
                }
            }
        }
    }

    func updateTypes(_ list: [TypeInfo]) {
        let names = database?.typeEdits?.localNames ?? []
        types = list.filter { names.contains($0.name) } + list.filter { !names.contains($0.name) }
    }

    private func load(_ view: Subview, info: BinaryInfo, site: UInt64, start: UInt64?, session: R2Engine) async throws {
        switch view {
        case .disassembly:
            var result = [BasicBlock]()
            if useGraph, let start {
                do { result = try await session.graph(at: start, combineAddresses: true) }
                catch is CancellationError { return }
                catch { log(error.localizedDescription) }
            }
            try Task.checkCancellation()
            if result.isEmpty {
                let lines = try await session.listing(at: site, combineAddresses: true, info: info)
                try Task.checkCancellation()
                if start != nil { graph = false }
                instructions = lines
            }
            blocks = result
        case .pseudo:
            guard let start else { throw TypeIssue("Choose a function to decompile.") }
            guard info.decompilers.contains(decompiler) else { throw TypeIssue(decompiler.status(in: info)) }
            if decompiler.isAI {
                code = ai.code[AIChat.CodeKey(backend: decompiler, address: start)]
                return
            }
            let value = try await session.decompile(at: start, using: decompiler)
            try Task.checkCancellation()
            code = value
            if value.usedPDCFallback { log("\(decompiler.title) returned no code at \(start.r2Address). Using pdc.") }
            if tab == .pseudo, decompiler == .kuna, let previous = selectedCall, let target = previous.address {
                // A prototype edit can shift the declaration or change the caller's layout.
                // Keep recursive calls distinct from the declaration of the same function.
                let matches = value.functionReferences.values.joined().filter {
                    $0.address == target && $0.access == previous.access
                }
                let atSite = matches.filter { value.lineAddresses[$0.line] == site }
                let candidates = atSite.isEmpty ? matches : atSite
                selectedCall = candidates.first { $0.line == previous.line && $0.column == previous.column }
                    ?? (candidates.count == 1 ? candidates.first : nil)
                reference = selectedCall
            }
            if let jump = pendingMemberJump {
                pendingMemberJump = nil
                switch jump {
                case .exact(let hit):
                    guard hit.function.address == start, let key = hit.member,
                          value.memberReferences[key]?.contains(hit.reference) == true else { return }
                    member = key
                    reference = hit.reference
                case .edited(let key, let occurrence, let base):
                    guard let refs = value.memberReferences[key], refs.indices.contains(occurrence) else { return }
                    member = key
                    reference = refs[occurrence]
                    variable = base
                }
            }
        case .hex:
            let base = max(info.mapping(at: site)?.lowerBound ?? 0, site & ~UInt64(15))
            let count = min(1023, (info.mapping(at: site)?.upperBound ?? site) - base) + 1
            let value = try await session.bytes(at: base, count: Int(count))
            try Task.checkCancellation()
            bytes = value
            hexAnchor = nil
            hexBase = base
        case .types:
            let list = try await session.types()
            try Task.checkCancellation()
            updateTypes(list)
        case .strings:
            let list = try await session.strings()
            try Task.checkCancellation()
            stringTable = list
            tables[view] = list
        case .names: tables[view] = info.symbols
        case .imports: tables[view] = info.imports
        case .exports: tables[view] = info.exports
        case .sections:
            tables[view] = info.sections.map {
                SymbolRow(address: $0.address, name: $0.name, detail: "\($0.permissions)   \($0.size) bytes")
            }
        }
    }

    func toggleBreakpoint() {
        guard active else { return }
        debugger.toggleBreakpoint(instructionAddress)
        database?.breakpoints = debugger.breakpoints
        guard let database else { return }
        Task { [engine, document] in
            do { try await engine.persist(database, to: document) }
            catch where engine === self.engine { self.error = error.localizedDescription }
            catch { }
        }
    }

    func query() {
        let source = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { return }
        command = ""
        log("> " + source)
        if source == "?" {
            log("i iI iS ii ie is iz afl afi pdf pdc pdg axt pd [count] px [count] s [symbol or address]")
        } else if source.hasPrefix("s ") {
            jump(String(source.dropFirst(2)))
        } else {
            let session = engine, site = address
            Task {
                do {
                    let reply = try await session.query(source, at: site)
                    if session === engine { log(reply) }
                } catch { if session === engine { log(error.localizedDescription) } }
            }
        }
    }

    func jump(_ input: String) {
        if let target = info?.resolve(input, relativeTo: address) { navigate(target) }
        else if let row = stringTable?.first(where: { $0.label == input }) { navigate(row.address, in: .hex) }
        else { error = "No address or symbol matches “\(input)”." }
    }
}
