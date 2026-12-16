import Foundation
import SwiftUI

enum TabDrop: Equatable {
    case index(Int), left, right, bottom, floating

    static let rowHeight: CGFloat = 32

    /// The tab strip and the pane below share the same origin. Each tab
    /// represents a final slot, so dragging right needs no index correction.
    static func target(at point: CGPoint, in size: CGSize, count: Int) -> Self {
        guard size.width > 0, size.height > 0, count > 0,
              point.x >= 0, point.x <= size.width, point.y >= 0, point.y <= size.height else {
            return .floating
        }
        if point.y < rowHeight {
            return .index(min(count - 1, Int(point.x / size.width * CGFloat(count))))
        }
        if point.y >= size.height - (size.height - rowHeight) * 0.25 { return .bottom }
        if point.x <= size.width * 0.22 { return .left }
        if point.x >= size.width * 0.78 { return .right }
        return .floating
    }
}

struct LinuxTabStrip: View {
    let items: [Subview]
    let current: Subview
    let height: CGFloat
    let select: (Subview) -> Void
    let dropped: (Subview, TabDrop) -> Void
    let preview: (TabDrop?) -> Void

    private struct Drag {
        let item: Subview
        let target: TabDrop
    }
    @GestureState private var drag: Drag? = nil

    var body: some View {
        GeometryReader { proxy in
            let size = CGSize(width: proxy.size.width, height: height)
            let width = size.width / CGFloat(max(1, items.count))
            HStack(spacing: 0) {
                ForEach(items) { item in
                    tab(item, width: width)
                        .highPriorityGesture(DragGesture(minimumDistance: 6, coordinateSpace: .named("tabStrip"))
                            .updating($drag) { value, state, _ in
                                let target = TabDrop.target(at: value.location, in: size, count: items.count)
                                state = Drag(item: item, target: target)
                            }
                            .onEnded { value in
                                dropped(item, TabDrop.target(at: value.location, in: size, count: items.count))
                            })
                        .contextMenu {
                            Button("Float in new window") { dropped(item, .floating) }
                            Button("Move to left pane") { dropped(item, .left) }
                            Button("Move to right pane") { dropped(item, .right) }
                            Button("Move to bottom pane") { dropped(item, .bottom) }
                        }
                }
            }
            .coordinateSpace(name: "tabStrip")
            .overlay(alignment: .leading) {
                if let drag, case .index(let slot) = drag.target,
                   let old = items.firstIndex(of: drag.item), old != slot {
                    let edge = slot > old ? slot + 1 : slot
                    let x = min(size.width - 3, max(0, CGFloat(edge) * width - 1.5))
                    Ink.cyan.frame(width: 3, height: TabDrop.rowHeight).offset(x: x).allowsHitTesting(false)
                }
            }
        }
        .frame(height: TabDrop.rowHeight)
        .onChange(of: drag?.target) { _, target in preview(target) }
    }

    private func tab(_ item: Subview, width: CGFloat) -> some View {
        let active = item == current
        let moving = drag?.item == item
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
