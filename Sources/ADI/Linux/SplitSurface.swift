import Foundation
import SwiftUI

/// One coordinate space for hit testing, resizing and drawing all dock sites.
/// Store the requested sizes separately so shrinking a window is reversible.
struct DockGeometry {
    let size: CGSize
    private(set) var frames: [DockSite: CGRect] = [:]
    private(set) var dividers: [DockSite: CGRect] = [:]
    private(set) var limits: [DockSite: ClosedRange<CGFloat>] = [:]

    init(size: CGSize, layout: TabLayout, sizes: [DockSite: CGFloat] = [:]) {
        self.size = size
        let width = size.width, height = size.height
        let gap: CGFloat = 5
        let left = layout.active(at: .left) != nil || layout.active(at: .leftLower) != nil
        let right = layout.active(at: .right) != nil || layout.active(at: .rightLower) != nil
        let bottom = layout.active(at: .bottom) != nil

        func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            min(max(low, value), max(0, high))
        }

        let usable = max(0, width - (left ? gap : 0) - (right ? gap : 0))
        let minSide = min(175, usable * 0.25)
        let budget = usable - min(340, usable * 0.47)
        let l = left ? clamp(sizes[.left] ?? 266, minSide, budget - (right ? minSide : 0)) : 0
        let r = right ? clamp(sizes[.right] ?? 420, minSide, budget - l) : 0
        let x = left ? l + gap : 0
        let minBottom = min(110, height * 0.26)
        let maxBottom = max(minBottom, height - min(255, height * 0.55) - gap)
        let b = bottom ? clamp(sizes[.bottom] ?? 134, minBottom, maxBottom) : 0
        let h = max(0, height - (bottom ? b + gap : 0))
        frames[.center] = CGRect(x: x, y: 0, width: max(0, usable - l - r), height: h)
        if bottom {
            frames[.bottom] = CGRect(x: 0, y: h + gap, width: width, height: b)
            dividers[.bottom] = CGRect(x: 0, y: h, width: width, height: gap)
            limits[.bottom] = minBottom...maxBottom
        }

        for (upper, lower, start, length) in [(DockSite.left, DockSite.leftLower, CGFloat.zero, l),
                                              (.right, .rightLower, width - r, r)] where length > 0 {
            let leading = upper == .left
            dividers[upper] = CGRect(x: leading ? l : start - gap, y: 0, width: gap, height: h)
            limits[upper] = minSide...max(minSide, budget - (leading ? r : l))
            let hasUpper = layout.active(at: upper) != nil
            let hasLower = layout.active(at: lower) != nil
            if hasUpper && hasLower {
                let minimum = min(112, max(0, h - gap) * 0.4)
                let maximum = max(minimum, h - gap - minimum)
                let split = clamp(sizes[lower] ?? (h - gap) / 2, minimum, maximum)
                let y = max(0, h - split - gap)
                frames[upper] = CGRect(x: start, y: 0, width: length, height: y)
                dividers[lower] = CGRect(x: start, y: y, width: length, height: gap)
                limits[lower] = minimum...maximum
                frames[lower] = CGRect(x: start, y: y + gap, width: length, height: split)
            } else {
                frames[hasUpper ? upper : lower] = CGRect(x: start, y: 0, width: length, height: h)
            }
        }
    }

    func extent(_ site: DockSite) -> CGFloat {
        switch site {
        case .left: frames[.left]?.width ?? frames[.leftLower]?.width ?? 0
        case .right: frames[.right]?.width ?? frames[.rightLower]?.width ?? 0
        default: frames[site]?.height ?? 0
        }
    }

    func destination(_ point: CGPoint, panel: DockPanel, count: Int) -> TabDrop {
        if panel.view != nil, let center = frames[.center], count > 0, center.contains(point),
           point.y < TabDrop.rowHeight {
            return .index(min(count - 1, Int((point.x - center.minX) / center.width * CGFloat(count))))
        }
        // DockLayout uses a bottom-left origin. Keep the uppermost pixel inside.
        guard CGRect(origin: .zero, size: size).contains(point) else { return .site(.floating) }
        let converted = CGPoint(x: point.x, y: min(size.height.nextDown, size.height - point.y))
        return .site(DockLayout.target(at: converted, in: CGRect(origin: .zero, size: size), pane: panel))
    }
}

struct DockDivider: View {
    let site: DockSite
    let geometry: DockGeometry
    @Binding var sizes: [DockSite: CGFloat]
    @State private var initial: CGFloat?

    var body: some View {
        Rectangle().fill(initial == nil ? Ink.line : Ink.cyan)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    guard let limits = geometry.limits[site] else { return }
                    let origin = initial ?? geometry.extent(site)
                    if initial == nil { initial = origin }
                    let dx = drag.translation.width
                    let delta = site == .left ? dx : site == .right ? -dx : -drag.translation.height
                    sizes[site] = min(limits.upperBound, max(limits.lowerBound, origin + delta))
                }
                .onEnded { _ in initial = nil })
    }
}

struct DockHint: View {
    let site: DockSite
    let rect: CGRect

    var body: some View {
        ZStack {
            Rectangle().fill(Ink.blue.opacity(0.18))
            Text(site == .floating ? "Float window" : "Dock · " + site.rawValue)
                .font(.headline).foregroundStyle(Color.white).padding(8).background(Ink.blue)
        }
        .frame(width: rect.width, height: rect.height)
        .offset(x: rect.minX, y: rect.minY).allowsHitTesting(false)
    }
}
