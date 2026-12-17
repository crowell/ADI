/// DockLayout owns panel placement and selection, as on macOS. Keep a full
/// strip order, including reserved slots for split and detached documents.
struct TabLayout: Equatable {
    private var layout = DockLayout()
    private var order = Subview.allCases
    private var previous = [DockSite: DockPanel]()
    private var outputHidden = false
    private var aiVisible = false

    mutating func hideAI() {
        if site(of: .ai) == .floating { dock(.ai) }
        aiVisible = false
    }

    var outputVisible: Bool {
        get { !outputHidden }
        set {
            if newValue {
                activate(.output)
            } else {
                // A hidden window should reappear in its former dock.
                if site(of: .output) == .floating { dock(.output) }
                outputHidden = true
            }
        }
    }

    private var panels: [DockPanel] {
        let tools: [DockPanel] = outputVisible ? [.functions, .output] : [.functions]
        return tools + (aiVisible ? [.ai] : []) + order.map(DockPanel.view)
    }

    var main: [Subview] { panels(at: .center).compactMap(\.view) }
    var primary: Subview { active(at: .center)?.view ?? .disassembly }
    var floating: Set<DockPanel> { Set(panels(at: .floating)) }

    /// Each dock displays its selected panel. Floating windows are independent.
    var visible: Set<Subview> {
        let all = panels
        var result = Set(all.filter { site(of: $0) == .floating }.compactMap(\.view))
        for site in DockSite.allCases where site != .floating {
            if let view = layout.active(at: site, among: all)?.view { result.insert(view) }
        }
        return result
    }

    func panels(at site: DockSite) -> [DockPanel] {
        panels.filter { layout.site(of: $0) == site }
    }

    func active(at site: DockSite) -> DockPanel? {
        site == .floating ? nil : layout.active(at: site, among: panels)
    }

    func site(of panel: DockPanel) -> DockSite { layout.site(of: panel) }

    mutating func activate(_ panel: DockPanel) {
        select(panel, at: site(of: panel))
    }

    mutating func dock(_ panel: DockPanel) {
        let target = site(of: panel) == .floating ? layout.returnSite(for: panel) : panel.home
        place(panel, at: .site(target))
    }

    mutating func place(_ panel: DockPanel, at drop: TabDrop) {
        switch drop {
        case .site(let site):
            guard site != .center || panel.view != nil else { return }
            guard site == .center || self.site(of: panel) != .center || main.count > 1 else { return }
            select(panel, at: site)
        case .index(let index):
            guard let view = panel.view else { return }
            select(panel, at: .center)
            let slots = order.indices.filter { site(of: .view(order[$0])) == .center }
            var reordered = main.filter { $0 != view }
            reordered.insert(view, at: min(max(0, index), reordered.count))
            for (slot, tab) in zip(slots, reordered) { order[slot] = tab }
        }
    }

    private mutating func select(_ panel: DockPanel, at target: DockSite) {
        let origin = site(of: panel)
        let leaving = origin != target && active(at: origin) == panel
        if let current = active(at: target), current != panel { previous[target] = current }
        if panel == .output { outputHidden = false }
        if panel == .ai { aiVisible = true }
        layout.place(panel, at: target)

        // Dragging the active tab away should reveal the previous selection
        // in that stack, especially when splitting pseudocode off its graph.
        if leaving, let prior = previous.removeValue(forKey: origin), panels(at: origin).contains(prior) {
            layout.choose(prior)
        }
    }
}

extension TabLayout: Codable {
    init(from decoder: Decoder) throws {
        let state = try decoder.container(keyedBy: CodingKeys.self)
        layout = try state.decode(DockLayout.self, forKey: .layout)
        order = try state.decode([Subview].self, forKey: .order)
        previous = try state.decode([DockSite: DockPanel].self, forKey: .previous)
        outputHidden = try state.decode(Bool.self, forKey: .outputHidden)
        aiVisible = try state.decodeIfPresent(Bool.self, forKey: .aiVisible) ?? false

        let saved = Set(order)
        guard saved.count == order.count, !main.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .order, in: state,
                debugDescription: "The desktop needs unique tabs and at least one central tab.")
        }

        // Hidden Output still owns a dock. A previous selection can have
        // moved since it was active, but a current selection must belong here.
        let supported = Set(panels + [.output, .ai])
        func valid(_ panel: DockPanel, at site: DockSite) -> Bool {
            supported.contains(panel) && (site != .center || panel.view != nil)
        }
        guard layout.placements.allSatisfy({ valid($0.key, at: $0.value) }),
              outputVisible || site(of: .output) != .floating,
              aiVisible || site(of: .ai) != .floating,
              Set(layout.returnSites.keys) == floating,
              layout.returnSites.allSatisfy({ $0.value != .floating && valid($0.key, at: $0.value) }),
              layout.selected.allSatisfy({ site, panel in
                  site != .floating && valid(panel, at: site) && layout.site(of: panel) == site
              }),
              previous.allSatisfy({ $0.key != .floating && valid($0.value, at: $0.key) }) else {
            throw DecodingError.dataCorruptedError(forKey: .layout, in: state,
                debugDescription: "The desktop contains invalid pane placements or selections.")
        }

        // A new release can add views without disturbing saved tab slots.
        order += Subview.allCases.filter { !saved.contains($0) }
    }
}
