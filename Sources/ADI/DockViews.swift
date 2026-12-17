import SwiftUI

struct DockActions: View {
    let model: Workspace
    let pane: DockPanel

    var body: some View {
        let floating = model.dock.site(of: pane) == .floating
        Button(floating ? "Dock" : "Float") { model.toggleFloating(pane) }
        Menu("Dock to") {
            ForEach(DockSite.allCases.filter { $0 != .floating && ($0 != .center || pane.view != nil) }, id: \.self) { site in
                Button { model.place(pane, at: site) } label: {
                    if model.dock.site(of: pane) == site { Label(site.rawValue, systemImage: "checkmark") }
                    else { Text(site.rawValue) }
                }
            }
        }
        Divider()
        Button("Close") { model.setVisible(pane, false) }
        if let view = pane.view, model.dock.site(of: pane) == .center {
            Button("Close other tabs") {
                for other in model.panels(at: .center).compactMap(\.view) where other != view { model.closeTab(other) }
                model.show(view)
            }
        }
    }
}

extension View {
    @MainActor
    func dockHandle(_ model: Workspace, _ pane: DockPanel) -> some View {
        self.contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 12, coordinateSpace: .named("dockSurface"))
                .onChanged { model.docking.updateDrag(pane, location: $0.location) }
                .onEnded { model.docking.endDrag(pane, location: $0.location, model: model) })
            .contextMenu { DockActions(model: model, pane: pane) }
    }
}

struct FloatButton: View {
    let model: Workspace
    let pane: DockPanel

    var body: some View {
        let floating = model.dock.site(of: pane) == .floating
        IconButton(floating ? "rectangle.inset.filled" : "macwindow.on.rectangle",
                   (floating ? "Dock " : "Float ") + pane.title, color: .secondary, size: 12, width: 19) {
            model.toggleFloating(pane)
        }
    }
}

private struct DockSurface: NSViewRepresentable {
    let controller: DockController
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        controller.surface = view
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) { controller.surface = nsView }
}

struct DockWorkspace: View {
    @Bindable var model: Workspace

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let hasLeft = !model.panels(at: .left).isEmpty || !model.panels(at: .leftLower).isEmpty
            let hasRight = !model.panels(at: .right).isEmpty || !model.panels(at: .rightLower).isEmpty
            let hasBottom = !model.panels(at: .bottom).isEmpty
            let bottomLimit = max(92, proxy.size.height - 245)
            let bottom = hasBottom ? min(model.outputHeight, bottomLimit) : 0
            let height = max(235, proxy.size.height - (hasBottom ? bottom + 5 : 0))
            let leftLimit = max(185, width - (hasRight ? 660 : 430))
            let left = hasLeft ? min(model.sidebarWidth, leftLimit) : 0
            let rightLimit = max(220, width - left - 430)
            let right = hasRight ? min(model.rightWidth, rightLimit) : 0
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    if hasLeft {
                        DockGroup(model: model, site: .left, lower: .leftLower,
                                  height: height, bottom: $model.mapHeight).frame(width: left)
                        DockDivider(size: $model.sidebarWidth, range: 185...leftLimit, current: left, vertical: true)
                    }
                    VStack(spacing: 0) {
                        TabStrip(model: model)
                        if let tab = model.mainTab {
                            AnalysisInspector(model: model, view: tab)
                        } else {
                            Button("Restore ADI View-A") { model.place(.view(.disassembly), at: .center); model.show(.disassembly) }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
                    if hasRight {
                        DockDivider(size: $model.rightWidth, range: 220...rightLimit, current: right, vertical: true, reverse: true)
                        DockGroup(model: model, site: .right, lower: .rightLower,
                                  height: height, bottom: $model.rightLowerHeight).frame(width: right)
                    }
                }.frame(height: height)
                if hasBottom {
                    DockDivider(size: $model.outputHeight, range: 92...bottomLimit, current: bottom)
                    DockStack(model: model, site: .bottom).frame(height: bottom)
                }
            }
            .background(DockSurface(controller: model.docking))
            .coordinateSpace(name: "dockSurface")
            .overlay {
                if let site = model.docking.preview { DockPreview(site: site).allowsHitTesting(false) }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { event in
            guard let window = event.object as? NSWindow, window === model.docking.surface?.window,
                  model.dock.site(of: .view(model.tab)) == .floating, let tab = model.mainTab else { return }
            model.focus(tab)
        }
    }

}

private struct DockGroup: View {
    let model: Workspace
    let site: DockSite
    let lower: DockSite
    let height: CGFloat
    @Binding var bottom: CGFloat

    var body: some View {
        let top = !model.panels(at: site).isEmpty
        let maximum = max(86, height - 130)
        let size = min(bottom, maximum)
        VStack(spacing: 0) {
            if top { DockStack(model: model, site: site).frame(maxHeight: .infinity) }
            if !model.panels(at: lower).isEmpty {
                if top { DockDivider(size: $bottom, range: 86...maximum, current: size) }
                DockStack(model: model, site: lower).frame(height: top ? size : nil)
            }
        }
    }
}

private struct DockStack: View {
    let model: Workspace
    let site: DockSite

    var body: some View {
        let items = model.panels(at: site)
        let active = model.dock.active(at: site, among: items)
        VStack(spacing: 0) {
            if let active {
                DockContent(model: model, panel: active).id(active)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
                if items.count > 1 {
                    Rule()
                    ScrollView(.horizontal) {
                        HStack(spacing: 0) {
                            ForEach(items) { item in
                                Button { model.reveal(item) } label: {
                                    Text(item.label).lineLimit(1).font(.system(size: 11.5))
                                        .padding(.horizontal, 9).frame(height: 22)
                                        .foregroundStyle(item == active ? Color.white : .primary)
                                        .background(item == active ? Color.tabBlue : Color.chrome)
                                        .overlay(alignment: .trailing) { Rule(vertical: true) }
                                }.buttonStyle(.plain).dockHandle(model, item)
                            }
                        }
                    }.scrollIndicators(.hidden).frame(height: 22)
                }
            }
        }.background(Color.workSurface)
    }
}

struct DockContent: View {
    let model: Workspace
    let panel: DockPanel

    var body: some View {
        VStack(spacing: 0) {
            switch panel {
            case .functions: FunctionsPane(model: model)
            case .output: OutputPane(model: model)
            case .ai:
                PaneHeader(model: model, pane: panel) { EmptyView() }
                AIChatView(model: model, chat: model.ai)
            case .overview:
                PaneHeader(model: model, pane: panel) {
                    IconButton("arrow.up.left.and.arrow.down.right", "Fit graph", color: .secondary, size: 12, width: 18) {
                        NotificationCenter.default.post(name: .graphZoomFit, object: nil)
                    }
                }
                if model.visibleViews.contains(.disassembly) && model.usesGraph {
                    GraphOverview(viewport: model.viewport)
                } else {
                    Button("Show graph") { model.setGraphMode(true) }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .debug(let kind):
                PaneHeader(model: model, pane: panel) {
                    if kind == .registers, let pc = model.debugger.runtimePC {
                        Text(pc.r2Address).font(.custom("Menlo", size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                DebugInspector(model: model, pane: kind)
            case .view(let view):
                PaneHeader(model: model, pane: panel) { EmptyView() }
                AnalysisInspector(model: model, view: view)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.chrome)
        .clipped()
    }
}

private struct DockPreview: View {
    let site: DockSite
    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            let rect = destination(width: width, height: height)
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.tabBlue.opacity(0.18)).stroke(Color.tabBlue, lineWidth: 1.5)
                .overlay {
                    Text(site == .floating ? "Float window" : "Dock · \(site.rawValue)")
                        .font(.headline).padding(.horizontal, 13).padding(.vertical, 7)
                        .background(Color.tabBlue, in: RoundedRectangle(cornerRadius: 5)).foregroundStyle(.white)
                }.frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
        }
    }
    private func destination(width: CGFloat, height: CGFloat) -> CGRect {
        let third = width * 0.28
        let half = height * 0.48
        switch site {
        case .left, .leftLower, .right, .rightLower:
            return CGRect(x: [.left,.leftLower].contains(site) ? 2 : width - third - 2,
                          y: [.left,.right].contains(site) ? 2 : height - half - 2, width: third, height: half)
        case .center: return CGRect(x: third, y: 3, width: width - 2 * third, height: height * 0.3)
        case .bottom: return CGRect(x: 2, y: height * 0.74, width: width - 4, height: height * 0.25)
        case .floating: return CGRect(x: width * 0.31, y: height * 0.24, width: width * 0.38, height: half)
        }
    }
}
