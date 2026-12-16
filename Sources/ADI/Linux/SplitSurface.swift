import SwiftUI

/// The secondary pane is resizable. Keep its fraction when the main window resizes.
struct SplitSurface<Main: View, Secondary: View>: View {
    let side: TabDrop
    let split: Bool
    @ViewBuilder let main: () -> Main
    @ViewBuilder let secondary: () -> Secondary
    @State private var fraction: CGFloat = 0.45
    @State private var initial: CGFloat?

    var body: some View {
        if !split { main() }
        else {
            GeometryReader { proxy in
                if side == .bottom {
                    VStack(spacing: 0) {
                        main()
                        divider(proxy.size.height)
                        secondary().frame(height: proxy.size.height * fraction)
                    }
                } else {
                    HStack(spacing: 0) {
                        if side == .left { secondary().frame(width: proxy.size.width * fraction) }
                        if side == .right { main() }
                        divider(proxy.size.width)
                        if side == .left { main() }
                        if side == .right { secondary().frame(width: proxy.size.width * fraction) }
                    }
                }
            }
        }
    }

    private func divider(_ length: CGFloat) -> some View {
        Rectangle().fill(initial == nil ? Ink.line : Ink.cyan)
            .frame(width: side == .bottom ? nil : 5, height: side == .bottom ? 5 : nil)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    let origin = initial ?? fraction
                    if initial == nil { initial = origin }
                    let distance = side == .bottom ? drag.translation.height : drag.translation.width
                    let delta = (side == .left ? distance : -distance) / max(1, length)
                    fraction = min(0.75, max(0.25, origin + delta))
                }
                .onEnded { _ in initial = nil })
    }
}

struct DockHint: View {
    let drop: TabDrop?

    var body: some View {
        if let drop, let label = title(drop) {
            GeometryReader { proxy in
                let size = proxy.size
                let vertical = drop == .bottom
                let width = vertical ? size.width : size.width * 0.45
                let height = vertical || drop == .floating ? size.height * 0.45 : size.height
                ZStack {
                    Rectangle().fill(Ink.blue.opacity(0.18))
                    Text(label).font(.headline).foregroundStyle(Color.white).padding(8).background(Ink.blue)
                }
                .frame(width: width, height: height)
                .offset(x: drop == .right ? size.width - width : drop == .floating ? (size.width - width) / 2 : 0,
                        y: vertical ? size.height - height : drop == .floating ? (size.height - height) / 2 : 0)
            }
        }
    }

    private func title(_ drop: TabDrop) -> String? {
        switch drop {
        case .left: "Dock left"
        case .right: "Dock right"
        case .bottom: "Dock below"
        case .floating: "Float window"
        case .index: nil
        }
    }
}
