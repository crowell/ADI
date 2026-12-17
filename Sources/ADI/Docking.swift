import SwiftUI

private struct SavedDesktop: Codable {
    var layout: DockLayout
    var tabs: [Subview]
    var sidebar, right, map, lower, output: CGFloat
    var showFunctions, showOutput, showMap: Bool
    var debugPanes: Set<DebugPane>
    var showLegend, showBytes, graphEnabled: Bool
    var fontSize: CGFloat
    var showAI: Bool?
}

@MainActor
extension Workspace {
    var openPanels: [DockPanel] {
        var items = tabs.map(DockPanel.view)
        if showFunctions { items.append(.functions) }
        if showOutput { items.append(.output) }
        if showAI { items.append(.ai) }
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
        case .ai: showAI = true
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
        case .ai: showAI = false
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
                                 fontSize: fontSize, showAI: showAI)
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
        showAI = state.showAI ?? false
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
        showAI = false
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
