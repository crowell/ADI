import Foundation

enum DebugPane: String, CaseIterable, Identifiable, Codable {
    case registers = "General registers"
    case locals = "Local variables"
    case threads = "Threads"
    case frames = "Stack trace"
    case breakpoints = "Breakpoints"

    var id: Self { self }
    var icon: String {
        switch self {
        case .registers: "cpu"
        case .locals: "curlybraces"
        case .threads: "point.3.connected.trianglepath.dotted"
        case .frames: "square.stack.3d.up"
        case .breakpoints: "record.circle"
        }
    }
    var shortName: String {
        switch self {
        case .registers: "Registers"
        case .locals: "Locals"
        case .frames: "Stack"
        default: rawValue
        }
    }
}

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
    case functions, overview, output, ai
    case debug(DebugPane)
    case view(Subview)

    var id: Self { self }
    var title: String {
        switch self {
        case .functions: "Functions"
        case .overview: "Graph overview"
        case .output: "Output"
        case .ai: "r2ai"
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
        case .ai: "bubble.left.and.bubble.right"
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
        case .ai: .right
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
        case .ai: CGSize(width: 450, height: 575)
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
