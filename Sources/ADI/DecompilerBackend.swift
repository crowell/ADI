import Foundation

struct DecompilerBackend: Hashable, Sendable {
    static let pdc = Self("pdc")
    static let r2ghidra = Self("pdg")
    static let kuna = Self(nil)
    static let r2ai = Self("r2ai")
    static let decai = Self("decai")
    private static let plugins = [r2ghidra, Self("pdd"), Self("pdq"), Self("pdw")]

    private let command: String?
    private init(_ command: String?) { self.command = command }

    // A decompiler name is one command, never an r2 expression or arguments.
    init?(command: String) {
        guard command.first?.isLetter == true, command.utf8.count <= 64,
              command.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._:".contains($0)) })
        else { return nil }
        self.command = command == "pd:c" ? "pdc" : command
    }

    var title: String {
        switch command {
        case nil: "Kuna"
        case "pdc": "pdc (built-in)"
        case "pdg": "r2ghidra (pdg)"
        case "pdd": "r2dec (pdd)"
        case "pdq": "r2dq (pdq)"
        case "pdw": "r2zword (pdw)"
        case "pd:w": "r2zword (pd:w)"
        case "CLd": "DWARF (CLd)"
        case "r2ai": "r2ai (-d)"
        case "decai": "decai (-d)"
        case let name?: name
        }
    }

    var supportsEditing: Bool { self == .r2ghidra || self == .kuna }
    var isAI: Bool { self == .r2ai || self == .decai }

    /// The index needs field ownership and token ranges from the same backend
    /// that displays a selected result. Read-only plugins lack this metadata.
    func memberBackend(in info: BinaryInfo) throws -> Self {
        if supportsEditing, info.decompilers.contains(self) { return self }
        if info.decompilers.contains(.r2ghidra) { return .r2ghidra }
        if info.decompilers.contains(.kuna) { return .kuna }
        throw TypeIssue("Member references require r2ghidra or Kuna. Install one and reopen the file.")
    }

    var unavailableMessage: String {
        if self == .kuna {
            return "Install the Kuna CLI on PATH or set ADI_KUNA to its absolute executable path, then reopen the file."
        }
        return "Install \(title) for the selected radare2 installation and reopen the file."
    }

    // Older versions omit some working plugins from LDj, especially JS plugins.
    static func discover(_ commands: [String], help: (String) throws -> String) rethrows -> Set<Self> {
        var found = Set(commands.compactMap(Self.init(command:)))
        found.insert(.pdc)
        for plugin in plugins where !found.contains(plugin) {
            guard let name = plugin.command else { continue }
            let usage = try help(name + "?")
            if !usage.hasPrefix("You need to install"), usage.contains(name) {
                found.insert(plugin)
            }
        }
        // The C plugin and older JS plugins can be present without an LDj entry.
        for plugin in [r2ai, decai] where !found.contains(plugin) {
            guard let name = plugin.command else { continue }
            let usage = try help(name + " -h")
            if usage.contains(name + " -d") { found.insert(plugin) }
        }
        return found
    }

    static func choices(in info: BinaryInfo) -> [Self] {
        let known = [pdc] + plugins + [kuna, r2ai, decai]
        let extra = info.decompilers.subtracting(known).sorted { $0.title < $1.title }
        return known.filter(info.decompilers.contains) + extra + known.filter { !info.decompilers.contains($0) }
    }

    // Scope cmd.pdc to the request. Recent sandboxed r2 builds protect this
    // setting and silently return built-in code if we try to change it.
    func request(_ mode: String, at address: UInt64, canRoute: Bool) -> String {
        guard let command, self != .pdc else { return "pdc\(mode) @ \(address)" }
        if isAI { return "\(command) -d @ \(address)" }
        // r2dec uses A for annotated code and j for its own JSON format.
        let suffix = command == "pdd" && mode == "j" ? "A" : mode
        if canRoute { return "pdc\(suffix) @ \(address) @e:cmd.pdc=\(command)" }
        return "\(command)\(suffix) @ \(address)"
    }

    private static let preferenceKey = "decompilerBackend"
    static var preferred: Self {
        get {
            switch UserDefaults.standard.string(forKey: preferenceKey) {
            case "r2ghidra": .r2ghidra
            case "kuna": .kuna
            case let name?: Self(command: name) ?? .pdc
            case nil: .r2ghidra
            }
        }
        set {
            let name = newValue == .r2ghidra ? "r2ghidra" : newValue.command ?? "kuna"
            UserDefaults.standard.set(name, forKey: preferenceKey)
            #if os(Linux) || os(Windows)
            UserDefaults.standard.synchronize()
            #endif
        }
    }

    /// A temporarily missing installation should never overwrite the user's choice.
    static func selected(for info: BinaryInfo) -> Self {
        let preference = preferred
        if info.decompilers.contains(preference) { return preference }
        return choices(in: info).first(where: info.decompilers.contains) ?? preference
    }

    func status(in info: BinaryInfo) -> String {
        guard info.decompilers.contains(self) else {
            return "No decompiler available. Choose Decompiler in the status bar for setup instructions."
        }
        let preference = Self.preferred
        if self != preference { return "\(preference.title) unavailable. Using \(title) for this session." }
        return "Using \(title) for pseudocode."
    }
}
