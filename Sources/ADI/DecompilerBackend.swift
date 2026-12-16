import Foundation

enum DecompilerBackend: String, CaseIterable, Sendable {
    case r2ghidra, kuna

    var title: String { self == .kuna ? "Kuna" : "r2ghidra" }

    var unavailableMessage: String {
        switch self {
        case .r2ghidra:
            "Install r2ghidra for the selected radare2 installation and reopen the file."
        case .kuna:
            "Install the Kuna CLI on PATH or set ADI_KUNA to its absolute executable path, then reopen the file."
        }
    }

    private static let preferenceKey = "decompilerBackend"
    static var preferred: Self {
        get { UserDefaults.standard.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .r2ghidra }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: preferenceKey)
            #if os(Linux) || os(Windows)
            UserDefaults.standard.synchronize()
            #endif
        }
    }

    /// A temporarily missing installation should never overwrite the user's choice.
    static func selected(for info: BinaryInfo) -> Self {
        let preference = preferred
        if info.decompilers.contains(preference) { return preference }
        return allCases.first(where: info.decompilers.contains) ?? preference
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
