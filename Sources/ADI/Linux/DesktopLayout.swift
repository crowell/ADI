import Foundation

/// Per-user presentation settings, independent of any binary or analysis database.
struct DesktopLayout: Codable, Equatable {
    var layout = TabLayout()
    var tab = Subview.disassembly
    var sizes = [DockSite: CGFloat]()
    var graph = true
    var zoom: CGFloat = 1
    var mainWindow: Data?
    var windows = [DockPanel: Data]()

    /// Native Qt geometry is opaque. Keep it for docked panels too, so detaching
    /// one again remembers the last size and screen used by that panel.
    subscript(window panel: DockPanel?) -> Data? {
        get {
            if let panel { return windows[panel] }
            return mainWindow
        }
        set {
            if let panel { windows[panel] = newValue }
            else { mainWindow = newValue }
        }
    }
}

struct DesktopSettings: Codable {
    private var version = 1
    var pinned: Bool
    var desktop: DesktopLayout

    init(_ desktop: DesktopLayout, pinned: Bool) {
        self.desktop = desktop
        self.pinned = pinned
    }

    static var file: URL {
        #if os(Windows)
        let home = Database.supportDirectory
        #else
        let home: URL
        if let path = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], path.hasPrefix("/") {
            home = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            home = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config")
        }
        #endif
        return home.appending(path: "ADI/desktop.json")
    }

    static func read(from file: URL) throws -> Self {
        let saved = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        let value = saved.desktop
        guard saved.version == 1, value.layout.visible.contains(value.tab),
              (0.25...3).contains(value.zoom),
              value.sizes.allSatisfy({ site, length in
                  site != .center && site != .floating && length.isFinite && length > 0
              }),
              value.windows.keys.allSatisfy({ $0 == .functions || $0 == .output || $0 == .ai || $0.view != nil }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return saved
    }

    func write(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
}
