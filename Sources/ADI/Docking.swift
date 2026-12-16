import SwiftUI

enum DockSite: String, CaseIterable, Codable {
    case left = "Left"
    case leftLower = "Lower left"
    case center = "Tab bar"
    case right = "Right"
    case rightLower = "Lower right"
    case bottom = "Bottom"
    case floating = "Floating"
}

enum DockPanel: Hashable, Identifiable, Codable {
    case functions, overview, output
    case debug(DebugPane)
    case view(Subview)

    var id: Self { self }
    var title: String {
        switch self {
        case .functions: "Functions"
        case .overview: "Graph overview"
        case .output: "Output"
        case .debug(let pane): pane.rawValue
        case .view(let view): view.rawValue
        }
    }

    var label: String {
        if case .debug(let pane) = self { return pane.shortName }
        return title
    }

    var icon: String {
        switch self {
        case .functions: "function"
        case .overview: "flowchart"
        case .output: "list.bullet.rectangle"
        case .debug(let pane): pane.icon
        case .view(let view): view.icon
        }
    }

    var view: Subview? {
        if case .view(let view) = self { return view }
        return nil
    }

    var home: DockSite {
        switch self {
        case .functions: .left
        case .overview: .leftLower
        case .output: .bottom
        case .view: .center
        case .debug(.registers), .debug(.locals): .right
        case .debug: .rightLower
        }
    }

    var defaultSize: CGSize {
        switch self {
        case .functions: CGSize(width: 350, height: 520)
        case .overview: CGSize(width: 350, height: 265)
        case .output: CGSize(width: 730, height: 265)
        case .view: CGSize(width: 790, height: 540)
        case .debug: CGSize(width: 430, height: 360)
        }
    }
}

struct DockLayout: Codable, Equatable {
    var placements: [DockPanel: DockSite] = [:]
    var selected: [DockSite: DockPanel] = [:]
    private(set) var returnSites: [DockPanel: DockSite] = [:]

    func site(of pane: DockPanel) -> DockSite { placements[pane] ?? pane.home }
    func returnSite(for pane: DockPanel) -> DockSite { returnSites[pane] ?? pane.home }

    func active(at site: DockSite, among panes: [DockPanel]) -> DockPanel? {
        if let choice = selected[site], panes.contains(choice), self.site(of: choice) == site { return choice }
        return panes.first { self.site(of: $0) == site }
    }

    mutating func choose(_ pane: DockPanel) {
        let site = site(of: pane)
        if site != .floating { selected[site] = pane }
    }

    mutating func place(_ pane: DockPanel, at site: DockSite) {
        guard site != .center || pane.view != nil else { return }
        let old = self.site(of: pane)
        if site == .floating {
            if old != .floating { returnSites[pane] = old }
        } else {
            returnSites[pane] = nil
        }
        if selected[old] == pane { selected[old] = nil }
        placements[pane] = site == pane.home ? nil : site
        choose(pane)
    }

    mutating func remove(_ pane: DockPanel) {
        let site = site(of: pane)
        if selected[site] == pane { selected[site] = nil }
        placements[pane] = nil
        returnSites[pane] = nil
    }

    static func target(at point: CGPoint, in rect: CGRect, pane: DockPanel) -> DockSite {
        guard rect.contains(point), rect.width > 0, rect.height > 0 else { return .floating }
        let x = (point.x - rect.minX) / rect.width
        let y = (point.y - rect.minY) / rect.height
        if y < 0.18 { return .bottom }
        if x < 0.23 { return y < 0.5 ? .leftLower : .left }
        if x > 0.77 { return y < 0.5 ? .rightLower : .right }
        if pane.view != nil && y > 0.78 { return .center }
        return .floating
    }
}

private struct SavedDesktop: Codable {
    var layout: DockLayout
    var tabs: [Subview]
    var sidebar, right, map, lower, output: CGFloat
    var showFunctions, showOutput, showMap: Bool
    var debugPanes: Set<DebugPane>
    var showLegend, showBytes, graphEnabled: Bool
    var fontSize: CGFloat
}

@MainActor
extension Workspace {
    var openPanels: [DockPanel] {
        var items = tabs.map(DockPanel.view)
        if showFunctions { items.append(.functions) }
        if showOutput { items.append(.output) }
        for pane in DebugPane.allCases where debugPanes.contains(pane) { items.append(.debug(pane)) }
        if showMap {
            let site = dock.site(of: .view(.disassembly))
            if dock.site(of: .overview) == .floating ||
                (usesGraph && (site == .floating || dock.active(at: site, among: items) == .view(.disassembly))) {
                items.append(.overview)
            }
        }
        return items
    }

    func panels(at site: DockSite) -> [DockPanel] {
        openPanels.filter { dock.site(of: $0) == site }
    }

    var mainTab: Subview? { dock.active(at: .center, among: openPanels)?.view }

    var visibleViews: Set<Subview> {
        let panes = openPanels
        var views = Set(panes.filter { dock.site(of: $0) == .floating }.compactMap(\.view))
        for site in DockSite.allCases where site != .floating {
            if let view = dock.active(at: site, among: panes)?.view { views.insert(view) }
        }
        return views
    }

    func reveal(_ pane: DockPanel) {
        switch pane {
        case .functions: showFunctions = true
        case .output: showOutput = true
        case .overview: showMap = true
        case .debug(let kind): debugPanes.insert(kind)
        case .view(let view): show(view); return
        }
        dock.choose(pane)
        if dock.site(of: pane) == .floating { docking.open(pane, model: self) }
        else { docking.bringMainForward() }
        reconcileViews()
    }

    func setVisible(_ panel: DockPanel, _ visible: Bool) {
        if visible { reveal(panel); return }
        docking.dismiss(panel)
        switch panel {
        case .functions: showFunctions = false
        case .overview: showMap = false
        case .output: showOutput = false
        case .debug(let kind): debugPanes.remove(kind)
        case .view(let view): closeTab(view); return
        }
        reconcileViews()
    }

    func place(_ pane: DockPanel, at site: DockSite, point: CGPoint? = nil) {
        guard active else { return }
        if site != .floating { docking.dismiss(pane) }
        dock.place(pane, at: site)
        if let view = pane.view { focus(view) }
        if site == .floating { docking.open(pane, model: self, point: point) }
        else { docking.bringMainForward() }
        reconcileViews()
    }

    func toggleFloating(_ pane: DockPanel) {
        place(pane, at: dock.site(of: pane) == .floating ? dock.returnSite(for: pane) : .floating)
    }

    func focus(_ view: Subview) {
        guard tabs.contains(view) else { return }
        if tab != view {
            findVisible = false
            search = ""
            tab = view
        }
        dock.choose(.view(view))
    }

    func openFloatingPanels() {
        for pane in panels(at: .floating) { docking.open(pane, model: self, activate: false) }
    }

    func saveDesktop() {
        let state = SavedDesktop(layout: dock, tabs: tabs, sidebar: sidebarWidth, right: rightWidth, map: mapHeight,
                                 lower: rightLowerHeight, output: outputHeight, showFunctions: showFunctions,
                                 showOutput: showOutput, showMap: showMap, debugPanes: debugPanes,
                                 showLegend: showLegend, showBytes: showBytes, graphEnabled: graphEnabled,
                                 fontSize: fontSize)
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: "savedDesktop")
            log("Saved desktop for future sessions.")
        }
    }

    func restoreDesktopIfSaved() {
        guard let data = UserDefaults.standard.data(forKey: "savedDesktop"),
              let state = try? JSONDecoder().decode(SavedDesktop.self, from: data),
              !state.tabs.isEmpty, Set(state.tabs).count == state.tabs.count else { return }
        docking.closeAll()
        tabs = state.tabs
        dock = state.layout
        sidebarWidth = state.sidebar
        rightWidth = state.right
        rightLowerHeight = state.lower
        outputHeight = state.output
        mapHeight = state.map
        showMap = state.showMap
        showFunctions = state.showFunctions
        showOutput = state.showOutput
        debugPanes = state.debugPanes
        showLegend = state.showLegend
        showBytes = state.showBytes
        graphEnabled = state.graphEnabled
        fontSize = state.fontSize
        tab = mainTab ?? tabs[0]
        openFloatingPanels()
    }

    func resetDesktop() {
        UserDefaults.standard.removeObject(forKey: "savedDesktop")
        docking.closeAll()
        dock = DockLayout()
        showFunctions = true
        showMap = true
        showOutput = true
        showLegend = true
        showBytes = false
        sidebarWidth = 274
        outputHeight = 137
        mapHeight = 155
        rightWidth = 312
        rightLowerHeight = 190
        fontSize = 12
        tabs = Subview.initial
        debugPanes = debugger.active ? Set(DebugPane.allCases) : []
        setGraphMode(true)
    }
}

@MainActor @Observable
final class DockController: NSObject, NSWindowDelegate {
    @ObservationIgnored weak var surface: NSView?
    @ObservationIgnored private weak var model: Workspace?
    @ObservationIgnored private var windows: [DockPanel: NSWindow] = [:]
    var preview: DockSite?

    func bringMainForward() {
        if let window = surface?.window, !window.isKeyWindow && window.attachedSheet == nil {
            window.makeKeyAndOrderFront(nil)
        }
    }

    func open(_ pane: DockPanel, model: Workspace, point: CGPoint? = nil, activate: Bool = true) {
        self.model = model
        if let window = windows[pane] {
            if let point { window.setFrameTopLeftPoint(NSPoint(x: point.x - 65, y: point.y + 15)) }
            if activate { window.makeKeyAndOrderFront(nil) }
            return
        }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: pane.defaultSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.title = "\(pane.title) — ADI"
        window.minSize = NSSize(width: pane.view == nil ? 246 : 380, height: 155)
        let content = DockContent(model: model, panel: pane).coordinateSpace(name: "dockSurface")
        window.contentViewController = NSHostingController(rootView: content)
        window.setContentSize(pane.defaultSize)
        window.center()
        _ = window.setFrameAutosaveName("ADI.\(pane.title)")
        if let point {
            window.setFrameTopLeftPoint(NSPoint(x: point.x - 65, y: point.y + 15))
            window.setFrame(window.constrainFrameRect(window.frame, to: window.screen), display: false)
        }
        window.delegate = self
        windows[pane] = window
        if activate { window.makeKeyAndOrderFront(nil) }
        else { window.orderFront(nil) }
    }

    func dismiss(_ pane: DockPanel) {
        guard let window = windows.removeValue(forKey: pane) else { return }
        window.delegate = nil
        window.close()
        window.contentViewController = nil
    }

    func closeAll() {
        for pane in Array(windows.keys) { dismiss(pane) }
        preview = nil
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let pane = windows.first(where: { $0.value === window })?.key else { return }
        windows[pane] = nil
        if let model { model.place(pane, at: model.dock.returnSite(for: pane)) }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let view = windows.first(where: { $0.value === window })?.key.view else { return }
        model?.focus(view)
    }

    // A drag can originate in another window or on a display with a different scale.
    // Use the gesture's last event, including mouse-up, instead of polling the pointer.
    private func destination(_ pane: DockPanel, location: CGPoint) -> (DockSite, CGPoint)? {
        guard let surface, let window = surface.window else { return nil }
        let rect = window.convertToScreen(surface.convert(surface.bounds, to: nil))
        let origin: CGRect
        if let floating = windows[pane], let content = floating.contentView {
            origin = floating.convertToScreen(content.convert(content.bounds, to: nil))
        } else {
            origin = rect
        }
        let point = CGPoint(x: origin.minX + location.x, y: origin.maxY - location.y)
        return (DockLayout.target(at: point, in: rect, pane: pane), point)
    }

    func updateDrag(_ pane: DockPanel, location: CGPoint) {
        preview = destination(pane, location: location)?.0
    }

    func endDrag(_ pane: DockPanel, location: CGPoint, model: Workspace) {
        preview = nil
        guard let (site, point) = destination(pane, location: location) else { return }
        model.place(pane, at: site, point: site == .floating ? point : nil)
    }
}
