/// The full tab order includes slots reserved for detached views, so closing
/// floating windows in any order returns each tab to its original position.
struct TabLayout: Equatable {
    private var order = Subview.allCases
    private var previous: Subview?
    private(set) var primary = Subview.disassembly
    private(set) var secondary: Subview?
    private(set) var side: TabDrop = .right
    private(set) var floating = Set<Subview>()

    var main: [Subview] { order.filter { $0 != secondary && !floating.contains($0) } }

    var visible: Set<Subview> {
        var result = floating
        result.insert(primary)
        if let secondary { result.insert(secondary) }
        return result
    }

    mutating func activate(_ view: Subview) {
        if primary != view, main.contains(view) {
            previous = primary
            primary = view
        }
    }

    mutating func dock(_ view: Subview) {
        if secondary == view { secondary = nil }
        floating.remove(view)
        activate(view)
    }

    mutating func place(_ view: Subview, at drop: TabDrop) {
        let tabs = main
        switch drop {
        case .index(let index):
            dock(view)
            let slots = order.indices.filter { order[$0] != secondary && !floating.contains(order[$0]) }
            var reordered = main.filter { $0 != view }
            reordered.insert(view, at: min(max(0, index), reordered.count))
            for (slot, tab) in zip(slots, reordered) { order[slot] = tab }
        case .floating:
            guard tabs != [view] else { return }
            if secondary == view { secondary = nil }
            floating.insert(view)
        case .left, .right, .bottom:
            // If a split already exists, moving the last main tab there
            // swaps the two panes. Otherwise the main pane must stay put.
            guard tabs != [view] || secondary != nil else { return }
            floating.remove(view)
            secondary = view
            side = drop
        }

        if let index = tabs.firstIndex(of: primary), !main.contains(primary) {
            let remaining = main
            // Dragging the active tab away should reveal the previous tab,
            // especially when splitting pseudocode off from its graph.
            if let previous, remaining.contains(previous) { primary = previous }
            else { primary = remaining[min(index, remaining.count - 1)] }
            previous = nil
        }
    }
}
