import SwiftUI
import UniformTypeIdentifiers

enum Dialog: Hashable, Identifiable {
    case jump, rename, renameString, comment, references, variableReferences, shortcuts
    case renameVariable(String)
    case renameStack(String)
    case renameMember(MemberKey)
    case setMemberType(MemberKey)
    case memberReferences(MemberKey)
    var id: Self { self }
}

@MainActor @Observable
final class Workspace {
    var binary: URL?
    var info: BinaryInfo?
    var scale: AddressScale?
    var freeSpace: String?
    var database: Database?
    var databaseURL: URL?
    var opening: URL?
    var savingProject = false
    var failure: String?
    var recents = UserDefaults.standard.stringArray(forKey: "recentFiles") ?? []
    var logs: [String] = []
    var commandHistory: [String] = []
    var typeDialog: TypeDialog?
    var structDialog: StructTypeDialog?
    var pseudoVariables = Set<String>()
    var selectedOperand: AssemblyToken?
    var referenceOperand: AssemblyToken?
    var selectedVariable: String?
    var selectedReference: VariableReference?
    var selectedFunction: VariableReference?
    var pseudoFunctions = [Int: [VariableReference]]()
    var pseudoReferences = [String: [VariableReference]]()
    var selectedMember: MemberKey?
    var selectedTypeMember: MemberKey?
    var pseudoMembers = [MemberKey: [VariableReference]]()
    var variableReferences = [VariableReference]()
    var variableJump: VariableJump?
    var displayOnlyTypes = Set<String>()
    var unresolvedTypes = Set<String>()
    var debugLaunchVisible = false
    var registerInspectorFocused = false
    var debugArguments: [String] = []
    var debugDirectory = ""
    let debugger = DebugSession()
    var ai = AIChat()
    var showAI = false
    var debugPanes = Set<DebugPane>()
    let viewport = GraphViewport()
    let docking = DockController()
    var dock = DockLayout()
    var rightWidth: CGFloat = 312
    var rightLowerHeight: CGFloat = 190
    var dialog: Dialog?
    var dialogAddress: UInt64 = 0
    var tabs = Subview.initial
    var tab = Subview.disassembly {
        didSet {
            if tab != oldValue {
                selectedOperand = nil
                hexAnchor = nil
            }
        }
    }
    var address: UInt64 = 0 {
        didSet {
            if address != oldValue {
                selectedOperand = nil
                hexAnchor = nil
            }
        }
    }
    var history = NavigationHistory()
    var graphEnabled = true
    var usesGraph: Bool { graphEnabled && function != nil }
    var graphVisible: Bool { usesGraph && tab == .disassembly }
    var sidebarWidth: CGFloat = 274
    var outputHeight: CGFloat = 137
    var mapHeight: CGFloat = 155
    var showFunctions = true
    var showOutput = true
    var showMap = true
    var showLegend = true
    var showBytes = false
    var combineAddresses = true {
        didSet {
            guard combineAddresses != oldValue else { return }
            selectedOperand = nil
            displayed[.disassembly] = nil
            cancelRender(.disassembly)
            reconcileViews()
        }
    }
    var fontSize: CGFloat = 12
    var findVisible = false
    var search = ""
    var filter = ""
    var focusFilter = 0
    var focusFind = 0
    var focusConsole = 0
    let listingPager = ListingPager()
    var instructions: [Instruction] {
        get { listingPager.lines }
        set { listingPager.reset(newValue) }
    }
    var blocks = [BasicBlock]()
    private(set) var decompiler = DecompilerBackend.r2ghidra
    private(set) var usedPDCFallback = false
    var pseudocode = ""
    var rawBytes = [UInt8]()
    var base: UInt64 = 0
    private var hexAnchor: UInt64?
    var hexSelection: HexSelection { HexSelection(anchor: hexAnchor ?? address, cursor: address) }
    var strings: [SymbolRow]?
    var types: [TypeInfo]?
    var lineAddresses: [Int: UInt64] = [:]
    var loadingViews = Set<Subview>()
    var viewErrors: [Subview: String] = [:]
    var loading: Bool { !loadingViews.isEmpty }
    var viewError: String? { viewErrors[tab] }
    var function: FunctionInfo? { info?.function(at: address) }
    var section: SectionInfo? { info?.section(at: address) }
    var location: Location { Location(address: address, tab: tab) }
    var active: Bool { info != nil && opening == nil && !savingProject }
    var bits: Int { info?.bits ?? 64 }

    @ObservationIgnored var engine = R2Engine()
    @ObservationIgnored private var memberIndex = MemberIndex()
    @ObservationIgnored private var pendingMemberJump: (function: UInt64, jump: VariableJump)?
    @ObservationIgnored private var pending: R2Engine?
    @ObservationIgnored private var renderTasks: [Subview: Task<Void, Never>] = [:]
    @ObservationIgnored private var displayed: [Subview: UInt64] = [:]
    @ObservationIgnored private var pendingAddress: [Subview: UInt64] = [:]
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    static var sample: URL? { Bundle.main.url(forResource: "WordCount", withExtension: nil) }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.title = "Open Binary, Project or Database"
        panel.prompt = "Open"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    func open(_ input: URL) {
        guard input.isFileURL, !savingProject else { return }
        cancelOpen()
        let newEngine = R2Engine()
        pending = newEngine
        opening = input
        failure = nil
        dialog = nil
        loadTask = Task {
            do {
                let (url, edits, documentURL, loaded, restoredStrings, warnings) = try await newEngine.openDocument(input)
                let navigation = await Task.detached { [loaded] in AddressScale(info: loaded) }.value
                try Task.checkCancellation()
                closeFile()
                engine = newEngine
                binary = url
                database = edits
                databaseURL = documentURL
                info = loaded
                decompiler = .selected(for: loaded)
                strings = restoredStrings
                scale = navigation
                if let bytes = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity {
                    freeSpace = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
                }
                address = loaded.entry
                configureDebugger()
                restoreDesktopIfSaved()
                if url != Self.sample {
                    recents = [input.path] + Array(recents.filter { $0 != input.path }.prefix(11))
                    UserDefaults.standard.set(recents, forKey: "recentFiles")
                    NSDocumentController.shared.noteNewRecentDocumentURL(input)
                }
                log("Loading \(url.path)")
                log("File format: \(loaded.format)   Processor: \(loaded.arch) (\(loaded.bits)-bit)")
                log("radare2: \(loaded.functions.count) functions, \(loaded.sections.count) sections, \(loaded.imports.count) imports.")
                log(decompiler.status(in: loaded))
                let slots = Set((edits.stackNames ?? []).map(\.slot))
                let nameCount = edits.names.count + (edits.stringNames?.count ?? 0) + slots.count
                if !edits.comments.isEmpty || nameCount > 0 {
                    let nameLabel = nameCount == 1 ? "name" : "names"
                    let commentLabel = edits.comments.count == 1 ? "comment" : "comments"
                    log("Database: \(nameCount) \(nameLabel), \(edits.comments.count) \(commentLabel).")
                }
                warnings.forEach(log)
                log(NativeProject.matches(input) ? "Loaded project \(input.path)" : "The initial autoanalysis has been finished.")
                refresh()
            } catch {
                newEngine.close()
                guard !Task.isCancelled else { return }
                opening = nil
                pending = nil
                failure = "Could not open \(input.lastPathComponent).\n\(error.localizedDescription)"
            }
        }
    }

    func cancelOpen() {
        loadTask?.cancel()
        loadTask = nil
        pending?.close()
        pending = nil
        opening = nil
    }

    func closeFile() {
        ai.shutdown()
        ai = AIChat()
        showAI = false
        cancelRenders()
        debugger.reset()
        debugPanes.removeAll()
        debugArguments.removeAll()
        debugDirectory = ""
        debugLaunchVisible = false
        typeDialog = nil
        structDialog = nil
        selectedOperand = nil
        referenceOperand = nil
        clearPseudocode()
        selectedTypeMember = nil
        memberIndex = MemberIndex()
        dialog = nil
        docking.closeAll()
        dock = DockLayout()
        engine.close()
        opening = nil
        pending = nil
        binary = nil
        database = nil
        databaseURL = nil
        info = nil
        scale = nil
        freeSpace = nil
        filter = ""
        findVisible = false
        search = ""
        commandHistory = []
        logs = []
        strings = nil
        types = nil
        address = 0
        instructions = []
        blocks = []
        rawBytes = []
        hexAnchor = nil
        history = NavigationHistory()
        tabs = Subview.initial
        tab = .disassembly
    }

    func saveAs(legacy: Bool = false) {
        guard active, let binary else { return }
        let panel = NSSavePanel()
        let suffix = legacy ? Database.fileExtension : NativeProject.fileExtension
        let identifier = legacy ? Database.typeIdentifier : NativeProject.typeIdentifier
        panel.title = legacy ? "Save ADI Database As" : "Save radare2 Project As"
        panel.allowedContentTypes = [UTType(identifier) ?? UTType(filenameExtension: suffix) ?? .data]
        panel.nameFieldStringValue = binary.lastPathComponent + "." + suffix
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do { try await saveDocument(to: url) }
            catch { failure = error.localizedDescription }
        }
    }

    func saveDocument(to url: URL) async throws {
        guard active, let database else { return }
        savingProject = true
        defer { savingProject = false }
        let previous = engine
        let writer = try await previous.saveAs(url, edits: database)
        guard previous === engine, self.database == database else { throw CancellationError() }
        databaseURL = url
        if writer !== previous {
            engine = writer
            previous.close()
            refresh()
        }
        log("Saved \(url.path)")
    }

    func log(_ message: String) {
        logs.append(message)
        if logs.count > 500 { logs.removeFirst(logs.count - 500) }
    }

    /// Debugger commands use the actual word. The two words share one screen row.
    var instructionAddress: UInt64 {
        line(at: address)?.instructionAddress(containing: address) ?? address
    }

    func displayAddress(_ value: UInt64) -> UInt64 { line(at: value)?.address ?? value }

    func destination(for expression: String) -> Location? {
        let name = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        if let string = strings?.first(where: { $0.label == name }) {
            return Location(address: string.address, tab: .hex)
        }
        guard let target = info?.resolve(name, relativeTo: address) else { return nil }
        return Location(address: target, tab: tab == .hex ? .hex : .disassembly)
    }

    func line(at value: UInt64) -> Instruction? {
        if usesGraph {
            for block in blocks {
                if let line = block.instructions.first(where: { $0.contains(value) }) { return line }
            }
            return nil
        }
        return listingPager.line(at: value)
    }

    func requestListingPage(_ direction: ListingDirection, visibleRows: Int) {
        guard let info, !usesGraph, visibleViews.contains(.disassembly),
              pendingAddress[.disassembly] == nil, viewErrors[.disassembly] == nil else { return }
        listingPager.request(direction, engine: engine, info: info, combineAddresses: combineAddresses,
                             visibleRows: visibleRows, selection: { [weak self] in self?.address },
                             updateStrings: { [weak self] rows in
            if self?.strings?.count != rows.count { self?.strings = rows }
        }) { [weak self] error in
            self?.log("Could not extend the disassembly. \(error)")
        }
    }

    func setGraphMode(_ enabled: Bool) {
        guard active else { return }
        graphEnabled = enabled
        if enabled { search = ""; findVisible = false }
        displayed[.disassembly] = nil
        cancelRender(.disassembly)
        show(.disassembly)
    }

    func show(_ view: Subview) {
        navigate(to: address, in: view, record: false)
    }

    func closeTab(_ view: Subview) {
        guard let index = tabs.firstIndex(of: view) else { return }
        docking.dismiss(.view(view))
        tabs.remove(at: index)
        dock.remove(.view(view))
        if tabs.isEmpty { tabs = [.disassembly] }
        if view == tab { show(mainTab ?? tabs[min(index, tabs.count - 1)]) }
        else { reconcileViews() }
    }

    func navigate(to destination: UInt64, in view: Subview = .disassembly, record: Bool = true) {
        guard active else { return }
        hexAnchor = nil
        selectedOperand = nil
        pendingMemberJump = nil
        variableJump = nil
        NSApp?.keyWindow?.makeFirstResponder(nil)
        if record {
            history.visit(from: location, to: Location(address: destination, tab: view))
        }
        if !tabs.contains(view) {
            tabs.insert(view, at: view == .pseudo ? min(1, tabs.count) : tabs.count)
        }
        focus(view)
        address = destination
        if dock.site(of: .view(view)) == .floating {
            docking.open(.view(view), model: self)
        } else {
            docking.bringMainForward()
        }
        reconcileViews()
    }

    func move(forward: Bool) {
        guard let go = history.move(from: location, forward: forward) else { return }
        navigate(to: go.address, in: go.tab, record: false)
    }

    func select(_ destination: UInt64, in view: Subview? = nil) {
        selectedOperand = nil
        if let view { focus(view) }
        if tab != .pseudo && view != .hex { NSApp?.keyWindow?.makeFirstResponder(nil) }
        guard address != destination else { return }
        address = destination
        reconcileViews()
    }

    func selectOperand(at source: UInt64, token: AssemblyToken?) {
        select(source, in: .disassembly)
        selectedOperand = token
    }

    func follow(_ source: UInt64) {
        guard let instruction = line(at: source), let target = instruction.target else { NSSound.beep(); return }
        let data = info?.section(at: target).map {
            !$0.permissions.contains("x") || ["__cstring", "__const", ".rodata", "__literal8"].contains($0.shortName)
        } ?? false
        navigate(to: target, in: data || instruction.stringLiteral != nil ? .hex : .disassembly)
    }

    func followSymbol(_ symbol: String) {
        if let selectedFunction, selectedFunction.name == symbol, let target = info?.functionTarget(selectedFunction) {
            navigate(to: target.address, in: .pseudo)
        } else if let destination = info?.resolve(symbol, relativeTo: address) {
            navigate(to: destination, in: info?.function(at: destination) == nil ? .hex : .pseudo)
        } else { NSSound.beep() }
    }

    func jumpToVariableReference(_ ref: VariableReference) {
        guard pseudoReferences[ref.name]?.contains(ref) == true, let function else { return }
        let destination = ref.address.flatMap { function.contains($0) ? $0 : nil } ?? function.address
        navigate(to: destination, in: .pseudo)
        selectedVariable = ref.name
        selectedReference = ref
        selectedFunction = nil
        selectedMember = nil
        variableJump = VariableJump(reference: ref)
    }

    func searchMembers(_ key: MemberKey, update: (MemberResults) -> Void) async throws {
        guard let info else { throw CancellationError() }
        let index = memberIndex, backend = try decompiler.memberBackend(in: info)
        let owners = try await engine.memberOwners(for: key.owner)
        let functions = backend == .kuna ? info.functions.filter { !$0.isImport } : info.functions
        try await index.search(key, in: functions, owners: owners, load: { [engine] function in
            guard index === self.memberIndex else { throw CancellationError() }
            return try await engine.members(in: function, using: backend)
        }, update: { results in
            if index === self.memberIndex { update(results) }
        })
    }

    func jumpToMember(_ key: MemberKey, hit: PseudocodeHit) {
        let start = hit.function.address
        guard let info, info.function(at: start) == hit.function,
              let backend = try? decompiler.memberBackend(in: info) else { return }
        if backend != decompiler { selectDecompiler(backend, remember: false) }
        let destination = hit.reference.address.flatMap { info.function(at: $0)?.address == start ? $0 : nil } ?? start
        search = ""
        navigate(to: destination, in: .pseudo)
        pendingMemberJump = (start, VariableJump(reference: hit.reference, member: hit.member ?? key))
        if !loadingViews.contains(.pseudo) { finishMemberJump() }
    }

    // A jump to another function must wait for its real token map. Never
    // apply line/column coordinates to stale or differently typed pseudocode.
    private func finishMemberJump() {
        guard let pending = pendingMemberJump else { return }
        pendingMemberJump = nil
        guard function?.address == pending.function, let key = pending.jump.member,
              pseudoMembers[key]?.contains(pending.jump.reference) == true else { return }
        selectedMember = key
        selectedVariable = nil
        selectedFunction = nil
        selectedReference = pending.jump.reference
        variableJump = pending.jump
    }

    func containsByte(_ value: UInt64) -> Bool {
        value >= base && value - base < UInt64(rawBytes.count)
    }

    func selectBytes(_ selection: HexSelection) {
        guard containsByte(selection.anchor), containsByte(selection.cursor) else { return }
        select(selection.cursor, in: .hex)
        hexAnchor = selection.anchor
    }

    func extendHexSelection(by delta: Int) {
        guard containsByte(address) else { return }
        let next = min(rawBytes.count - 1, max(0, Int(address - base) + delta))
        selectBytes(HexSelection(anchor: hexSelection.anchor, cursor: base + UInt64(next)))
    }

    private func cancelRender(_ view: Subview) {
        renderTasks.removeValue(forKey: view)?.cancel()
        pendingAddress[view] = nil
        loadingViews.remove(view)
    }

    /// Changing a data label only affects disassembly. Keep the existing
    /// canvas mounted while redecoding so its zoom and scroll position survive.
    func refreshStringLabel(at target: UInt64, label: String) async {
        if let operand = selectedOperand, operand.target == target, operand.text.first != "\"" {
            selectedOperand = AssemblyToken(text: label, target: target)
        }
        displayed[.disassembly] = nil
        if visibleViews.contains(.disassembly) {
            render(.disassembly, keepContent: !loadingViews.contains(.disassembly))
            await renderTasks[.disassembly]?.value
        }
    }

    func selectDecompiler(_ backend: DecompilerBackend, remember: Bool = true) {
        guard active, let info, dialog == nil, typeDialog == nil, structDialog == nil else { return }
        guard info.decompilers.contains(backend) else {
            docking.bringMainForward()
            failure = backend.unavailableMessage
            return
        }
        if remember { DecompilerBackend.preferred = backend }
        guard backend != decompiler else { return }
        decompiler = backend
        memberIndex = MemberIndex()
        log(remember ? backend.status(in: info) : "Using \(backend.title) to show member references.")
        cancelRender(.pseudo)
        displayed[.pseudo] = nil
        viewErrors[.pseudo] = nil
        clearPseudocode()
        if visibleViews.contains(.pseudo) { render(.pseudo) }
    }

    // Token ranges and pending jumps are specific to one decompiler's text.
    private func clearPseudocode() {
        usedPDCFallback = false
        pseudocode = ""
        lineAddresses = [:]
        pseudoVariables = []
        selectedVariable = nil
        selectedReference = nil
        selectedFunction = nil
        pseudoFunctions = [:]
        pseudoReferences = [:]
        selectedMember = nil
        pseudoMembers = [:]
        pendingMemberJump = nil
        variableReferences = []
        variableJump = nil
        displayOnlyTypes = []
        unresolvedTypes = []
    }

    private func installPseudocode(_ result: DecompiledFunction, in function: FunctionInfo) {
        usedPDCFallback = result.usedPDCFallback
        if usedPDCFallback { log("\(decompiler.title) returned no code for \(function.displayName). Using pdc.") }
        pseudocode = result.code
        lineAddresses = result.lineAddresses
        pseudoVariables = result.variables
        pseudoFunctions = result.functionReferences
        selectedFunction = nil
        selectedVariable = nil
        selectedReference = nil
        pseudoReferences = result.references
        selectedMember = nil
        pseudoMembers = result.memberReferences
        variableJump = nil
        displayOnlyTypes = result.displayOnlyTypes
        unresolvedTypes = result.unresolvedTypes
        if decompiler.supportsEditing && (decompiler == .r2ghidra || !function.isImport) {
            memberIndex.record(FunctionMembers(result, in: function), at: function.address)
        }
    }

    func refreshVariable(_ old: String, as name: String, code: DecompiledFunction, at start: UInt64,
                         using backend: DecompilerBackend) {
        guard decompiler == backend else { return }
        // Member results cache the whole line, including the variable spelling.
        memberIndex = MemberIndex()
        pendingMemberJump = nil
        variableReferences = []
        if let function, function.address == start {
            let occurrence = selectedReference.flatMap { pseudoReferences[old]?.firstIndex(of: $0) }
            cancelRender(.pseudo)
            viewErrors[.pseudo] = nil
            displayed[.pseudo] = address
            installPseudocode(code, in: function)
            if let refs = pseudoReferences[name] {
                let exact = occurrence.flatMap { refs.indices.contains($0) ? refs[$0] : nil }
                selectedReference = exact ?? refs.first { $0.address == address } ?? refs.first
                selectedVariable = name
                if let selectedReference { variableJump = VariableJump(reference: selectedReference) }
            }
        } else {
            displayed[.pseudo] = nil
        }
    }

    func invalidatePrototypes() {
        types = nil
        displayed[.types] = nil
        if visibleViews.contains(.types) { render(.types) }
    }

    func refreshStackName(at target: UInt64, from old: String, to name: String) async {
        if function?.address == target, selectedOperand == AssemblyToken(text: old, target: nil) {
            selectedOperand = AssemblyToken(text: name, target: nil)
        }
        await refreshStack()
    }

    /// Invalidate both views while retaining graph zoom, position and operand.
    func refreshStack() async {
        memberIndex = MemberIndex()
        pendingMemberJump = nil
        for view in [Subview.pseudo, .disassembly] {
            displayed[view] = nil
            if visibleViews.contains(view) {
                render(view, keepContent: !loadingViews.contains(view))
            }
        }
        await renderTasks[.disassembly]?.value
        await renderTasks[.pseudo]?.value
    }

    func refreshFunction(at target: UInt64) async {
        if structDialog?.register != nil, tab == .disassembly {
            await refreshStack()
            return
        }
        let session = engine, backend = decompiler
        let selected = tab == .pseudo ? selectedFunction : nil
        let start = function?.address
        let site = selected.flatMap { lineAddresses[$0.line] }
        // A return type change can insert a local, move the call down or
        // change the text before it. Prefer the mapped instruction over its column.
        let ordinal = selected.flatMap { ref in
            pseudoFunctions[ref.line]?.filter { $0.address == ref.address && $0.access == ref.access }
                .firstIndex(of: ref)
        } ?? 0
        refresh()
        guard let selected else { return }
        await renderTasks[.pseudo]?.value
        guard engine === session, backend == decompiler, start == function?.address,
              tab == .pseudo, canEditPseudocode else { return }
        let matches = pseudoFunctions.values.joined().filter {
            $0.address == target && $0.access == selected.access
        }
        let calls = matches.filter { site != nil ? lineAddresses[$0.line] == site : $0.line == selected.line }
            .sorted { ($0.line, $0.column) < ($1.line, $1.column) }
        if let ref = calls.indices.contains(ordinal) ? calls[ordinal] : (matches.count == 1 ? matches.first : nil) {
            selectedFunction = ref
            variableJump = VariableJump(reference: ref, isFunction: true)
        }
    }

    func refreshMember(_ old: MemberKey, as name: String, owners: Set<String>) async {
        let session = engine, backend = decompiler
        let selected = tab == .pseudo && selectedMember == old
        let base = selectedVariable
        let ordinal = selectedReference.flatMap { pseudoMembers[old]?.firstIndex(of: $0) }
        let start = function?.address
        let key = MemberKey(owner: old.owner, name: name)
        if tab == .disassembly, let field = selectedOperand?.member,
           owners.contains(field.owner), field.name == old.name {
            selectedOperand = AssemblyToken(text: name, member: MemberKey(owner: field.owner, name: name))
        }
        variableReferences = []
        await refreshStack()
        guard session === engine else { return }
        // A new layout can turn this field access back into a raw offset.
        if selectedOperand?.member != nil, selectedAssemblyMember == nil { selectedOperand = nil }
        // Keep the Local Types table mounted and retain its exact row, even
        // when the decompiler shows a typedef instead of the backing tag.
        cancelRender(.types)
        let updated = try? await session.types()
        guard session === engine else { return }
        types = updated
        if let picked = selectedTypeMember, owners.contains(picked.owner), picked.name == old.name {
            selectedTypeMember = tab == .types ? MemberKey(owner: picked.owner, name: name) : nil
        }
        guard selected, backend == decompiler, tab == .pseudo, canEditPseudocode, start == function?.address,
              let refs = pseudoMembers[key], !refs.isEmpty else { return }
        let exact = ordinal.flatMap { refs.indices.contains($0) ? refs[$0] : nil }
        let ref = exact ?? refs.first { $0.address == address } ?? refs[0]
        selectedReference = ref
        selectedMember = key
        selectedVariable = base
        variableJump = VariableJump(reference: ref, member: key)
    }

    private func cancelRenders() {
        listingPager.cancel()
        for view in Array(renderTasks.keys) { cancelRender(view) }
        displayed.removeAll()
        viewErrors.removeAll()
    }

    func refresh() {
        selectedOperand = nil
        memberIndex = MemberIndex()
        pendingMemberJump = nil
        if case .memberReferences = dialog { dialog = nil }
        cancelRenders()
        reconcileViews()
    }

    // Every visible inspector has a separate render task, sharing the same r2 session.
    // Moving between instructions in one function should preserve scroll and graph zoom.
    func reconcileViews() {
        guard info != nil else { return }
        let visible = visibleViews
        if !visible.contains(tab), let other = mainTab ?? tabs.first(where: visible.contains) {
            focus(other)
        }
        for old in Array(renderTasks.keys) where !visible.contains(old) { cancelRender(old) }
        if !visible.contains(.disassembly) { listingPager.cancel() }
        for view in tabs where visible.contains(view) {
            if pendingAddress[view] == address { continue }
            if let prior = displayed[view], viewErrors[view] == nil {
                let sameFunction = info?.function(at: prior)?.address == function?.address
                if (view == .hex && containsByte(address)) ||
                    (view == .pseudo && sameFunction && function != nil) ||
                    (view == .disassembly && usesGraph && sameFunction && line(at: address) != nil) ||
                    (view == .disassembly && !usesGraph && instructions.contains { $0.contains(address) }) {
                    cancelRender(view)
                    continue
                }
            }
            render(view)
        }
    }

    func reloadAICode() {
        displayed[.pseudo] = nil
        if visibleViews.contains(.pseudo) { render(.pseudo) }
    }

    private func render(_ view: Subview, keepContent: Bool = false) {
        guard let info else { return }
        if view == .disassembly { listingPager.cancel() }
        cancelRender(view)
        viewErrors[view] = nil
        switch view {
        case .strings where strings != nil, .names where strings != nil,
             .types where types != nil, .imports, .exports, .sections:
            return
        default: break
        }
        let at = address, start = function?.address
        let graph = usesGraph
        pendingAddress[view] = at
        if !keepContent { loadingViews.insert(view) }
        renderTasks[view] = Task { [engine, decompiler] in
            defer {
                if !Task.isCancelled {
                    loadingViews.remove(view)
                    renderTasks[view] = nil
                    pendingAddress[view] = nil
                    displayed[view] = at
                }
            }
            do {
                try Task.checkCancellation()
                let range = info.mapping(at: at)
                guard view.isTable || info.mappings.isEmpty || range != nil else {
                    viewErrors[view] = "Address \(at.r2Address) is outside mapped memory."
                    return
                }
                switch view {
                case .disassembly:
                    if graph {
                        do {
                            let result = try await engine.graph(at: start ?? at, combineAddresses: combineAddresses)
                            try Task.checkCancellation()
                            if !result.isEmpty && result.contains(where: { $0.instructions.contains(where: { $0.contains(at) }) }) {
                                try await updateStringLabels(from: engine)
                                instructions = []
                                blocks = result
                                return
                            }
                        } catch {
                            try Task.checkCancellation()
                            log(error.localizedDescription)
                        }
                        graphEnabled = false
                    }
                    let result = try await engine.listing(at: at, combineAddresses: combineAddresses, info: info)
                    try await updateStringLabels(from: engine)
                    blocks = []
                    instructions = result
                    if result.isEmpty { viewErrors[view] = "No instructions at \(at.r2Address)." }
                case .pseudo:
                    guard info.decompilers.contains(decompiler) else {
                        viewErrors[view] = "No decompiler available. Choose Options > Decompiler for setup instructions."
                        return
                    }
                    guard let function = info.function(at: at) else { viewErrors[view] = "Select a function to decompile."; return }
                    if decompiler.isAI {
                        clearPseudocode()
                        if let key = aiCodeKey, let result = ai.code[key] { installPseudocode(result, in: function) }
                        return
                    }
                    let result = try await engine.decompile(at: function.address, using: decompiler)
                    try Task.checkCancellation()
                    installPseudocode(result, in: function)
                    finishMemberJump()
                case .types:
                    let found = try await engine.types()
                    try Task.checkCancellation()
                    types = found
                case .hex:
                    let first = at & ~UInt64(15)
                    let from = max(first >= 256 ? first - 256 : 0, range?.lowerBound ?? 0)
                    let count = Int(min(2047, (range?.upperBound ?? UInt64.max) - from)) + 1
                    let data = try await engine.bytes(at: from, count: count)
                    try Task.checkCancellation()
                    hexAnchor = nil
                    base = from
                    rawBytes = data
                    if !containsByte(at) { viewErrors[view] = "No bytes at \(at.r2Address)." }
                case .strings, .names:
                    let found = try await engine.strings()
                    try Task.checkCancellation()
                    strings = found
                default: break
                }
            } catch {
                guard !Task.isCancelled else { return }
                viewErrors[view] = error.localizedDescription
                log(error.localizedDescription)
            }
        }
    }

    // Disassembly can discover short literals that are absent from the initial table.
    private func updateStringLabels(from engine: R2Engine) async throws {
        try Task.checkCancellation()
        let table = try? await engine.strings()
        try Task.checkCancellation()
        if let table, strings?.count != table.count { strings = table }
    }
}
