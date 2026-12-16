import Foundation
import SwiftUI

enum TabDrop: Equatable {
    case index(Int)
    case site(DockSite)

    static let rowHeight: CGFloat = 32
}

struct DockPreview: Equatable {
    let panel: DockPanel
    let drop: TabDrop
}

/// The window manager owns the frame. Dragging the inner title uses Qt's
/// native cross-window transfer, with a private format per open pane. This
/// lets the main window preview a drop before Qt delivers its payload.
struct FloatingDockDrop: DropDelegate {
    let floating: Set<DockPanel>
    let geometry: DockGeometry
    let count: Int
    @Binding var preview: DockPreview?
    let move: (DockPanel, TabDrop?) -> Void

    private static let prefix = "application/x-adi-\(UUID().uuidString.lowercased())-"
    static func format(_ panel: DockPanel) -> String {
        prefix + panel.title.lowercased().replacingOccurrences(of: " ", with: "-")
    }
    var formats: [String] { floating.map(Self.format) }

    private func target(_ info: DropInfo) -> DockPreview? {
        guard let panel = floating.first(where: { info.hasItemsConforming(to: [Self.format($0)]) }) else { return nil }
        let drop = geometry.destination(info.location, panel: panel, count: count)
        return drop == .site(.floating) ? nil : DockPreview(panel: panel, drop: drop)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        preview = target(info)
        return DropProposal(operation: preview == nil ? .forbidden : .move)
    }

    func dropExited(info: DropInfo) { preview = nil }

    func performDrop(info: DropInfo) -> Bool {
        preview = nil
        guard let target = target(info) else { return false }
        move(target.panel, target.drop)
        return true
    }
}

/// Tabs, docked titles and stack selectors all drag in the same coordinate space.
struct DockHandle<Content: View>: View {
    let panel: DockPanel
    let geometry: DockGeometry
    let count: Int
    @Binding var preview: DockPreview?
    let move: (DockPanel, TabDrop?) -> Void
    @ViewBuilder let content: () -> Content
    @GestureState private var hover: TabDrop? = nil

    var body: some View {
        content()
            .contentShape(Rectangle())
            .highPriorityGesture(DragGesture(minimumDistance: 6, coordinateSpace: .named("workspace"))
                .updating($hover) { value, state, _ in
                    state = geometry.destination(value.location, panel: panel, count: count)
                }
                .onEnded { value in
                    preview = nil
                    move(panel, geometry.destination(value.location, panel: panel, count: count))
                })
            .onChange(of: hover) { _, drop in
                if let drop { preview = DockPreview(panel: panel, drop: drop) }
                else if preview?.panel == panel { preview = nil }
            }
            .contextMenu { DockCommands(panel: panel, move: move) }
    }
}

struct DockCommands: View {
    let panel: DockPanel
    let move: (DockPanel, TabDrop?) -> Void

    var body: some View {
        ForEach(DockSite.allCases.filter { $0 != .center || panel.view != nil }, id: \.self) { site in
            Button(site == .floating ? "Float in new window" : "Dock to " + site.rawValue) {
                move(panel, .site(site))
            }
        }
    }
}

struct LinuxTabStrip: View {
    let items: [Subview]
    let current: Subview
    let geometry: DockGeometry
    let select: (Subview) -> Void
    let move: (DockPanel, TabDrop?) -> Void
    @Binding var preview: DockPreview?

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width / CGFloat(max(1, items.count))
            HStack(spacing: 0) {
                ForEach(items) { item in
                    DockHandle(panel: .view(item), geometry: geometry, count: items.count,
                               preview: $preview, move: move) { tab(item, width: width) }
                }
            }
            .overlay(alignment: .leading) {
                if let preview, case .index(let slot) = preview.drop {
                    let old = items.firstIndex { $0 == preview.panel.view }
                    let edge = slot > (old ?? items.count) ? slot + 1 : slot
                    let x = min(proxy.size.width - 3, max(0, CGFloat(edge) * width - 1.5))
                    Ink.cyan.frame(width: 3, height: TabDrop.rowHeight).offset(x: x).allowsHitTesting(false)
                }
            }
        }
        .frame(height: TabDrop.rowHeight)
    }

    private func tab(_ item: Subview, width: CGFloat) -> some View {
        let active = item == current
        let moving = preview?.panel == .view(item)
        return Button { select(item) } label: {
            Text(item.rawValue).font(.system(size: 12, weight: active ? .semibold : .regular))
                .lineLimit(1).frame(width: width, height: TabDrop.rowHeight)
                .foregroundStyle(active || moving ? Color.white : Ink.dark)
                .background(moving ? Ink.cyan : (active ? Ink.blue : Color.white))
                .overlay(alignment: .trailing) { Ink.line.frame(width: 1) }
                .clipped()
        }.buttonStyle(.plain)
    }
}
