import Foundation

struct BinaryInfo: Sendable {
    var format: String
    var arch: String
    var bits: Int
    var entry: UInt64
    var functions: [FunctionInfo]
    var sections: [SectionInfo]
    var imports: [SymbolRow]
    var exports: [SymbolRow]
    var symbols: [SymbolRow]
    var decompilers: Set<DecompilerBackend>
    var mappings: [ClosedRange<UInt64>] = []
    var imageBase: UInt64?
    var isARM: Bool { arch.hasPrefix("arm") || arch == "aarch64" }

    func mapping(at address: UInt64) -> ClosedRange<UInt64>? {
        mappings.first { $0.contains(address) }
    }

    func section(at address: UInt64) -> SectionInfo? {
        sections.first { $0.contains(address) }
    }

    func function(at address: UInt64) -> FunctionInfo? {
        // aflj results are sorted when loading. Prefer the nearest enclosing start.
        var first = 0, last = functions.count
        while first < last {
            let mid = (first + last) / 2
            if functions[mid].address <= address { first = mid + 1 } else { last = mid }
        }
        guard first > 0 else { return nil }
        let candidate = functions[first - 1]
        if candidate.contains(address) { return candidate }
        return functions[..<(first - 1)].last { $0.contains(address) }
    }
}

struct SymbolRow: Hashable, Sendable {
    var address: UInt64
    var name: String
    var detail: String
    var label: String?
}

struct FunctionInfo: Identifiable, Hashable, Sendable {
    var address: UInt64
    var name: String
    var size: UInt64
    var signature: String

    var id: UInt64 { address }
    func contains(_ value: UInt64) -> Bool {
        value >= address && value - address < max(1, size)
    }
}

struct SectionInfo: Identifiable, Hashable, Sendable {
    var address: UInt64
    var name: String
    var size: UInt64
    var permissions: String

    var id: String { "\(address)-\(name)" }
    func contains(_ value: UInt64) -> Bool {
        value >= address && value - address < size
    }
}

struct BasicBlock: Identifiable, Equatable, Sendable {
    var address: UInt64
    var instructions: [Instruction]
    var jump: UInt64?
    var fail: UInt64?
    var stackVariables: [StackVariable] = []
    var id: UInt64 { address }
}

struct StackVariable: Equatable, Sendable {
    var name: String
    var base: String
    var offset: Int64
    var type: String?

    var location: String {
        guard offset != 0 else { return base }
        return base + (offset < 0 ? "-" : "+") + offset.magnitude.r2Address
    }
}

struct Instruction: Identifiable, Equatable, Sendable {
    var address: UInt64
    var bytes: String
    var opcode: String
    var type: String
    var comment: String
    var target: UInt64?
    var isAutomaticPrototype = false
    /// Referenced data is display-only. Never copy it to the user's comment database.
    var stringLiteral: String?
    /// User label for data references without a folded ADRL operand.
    var stringLabel: String?
    /// Names from the enclosing function's frame, shared by its instructions.
    var stackVariableNames: Set<String> = []
    var stackTypes: [String: String] = [:]
    var stackMember: StackMember?
    var pointerMember: MemberKey?
    var assemblyMember: MemberKey? { pointerMember ?? stackMember?.key }
    var id: UInt64 { address }

    /// A displayed macro still contains two independently addressable instructions.
    var secondAddress: UInt64? { type == "adrl" ? address &+ 4 : nil }

    func instructionAddress(containing byte: UInt64) -> UInt64 {
        if let secondAddress, byte >= secondAddress { return secondAddress }
        return address
    }

    func contains(_ value: UInt64) -> Bool {
        value >= address && value - address < max(1, UInt64(bytes.utf8.count / 2))
    }
}

enum ListingAction {
    case rename, comment, xrefs, decompile, toggleGraph, copyAddress, jump, setType, breakpoint
}

extension UInt64 {
    var hex: String { String(self, radix: 16, uppercase: true) }
    var r2Address: String { "0x" + hex }
    func padded(_ bits: Int) -> String {
        String(format: bits > 32 ? "%016llX" : "%08llX", self)
    }
}

extension SectionInfo {
    var shortName: String {
        if let prefix = name.first, prefix.isNumber, let last = name.split(separator: ".").last {
            return String(last)
        }
        return name
    }
}

extension FunctionInfo {
    var displaySignature: String {
        guard let paren = signature.firstIndex(of: "("),
              let range = signature[..<paren].range(of: name, options: .backwards),
              signature[range.upperBound..<paren].allSatisfy({ $0.isWhitespace }) else { return signature }
        return signature.replacingCharacters(in: range.lowerBound..<paren, with: displayName)
    }

    var isImport: Bool { name.hasPrefix("sym.imp.") || name.hasPrefix("imp.") }
    var displayName: String { Self.displayName(for: name) }
    static func displayName(for name: String) -> String {
        if name.hasPrefix("sym.imp.") { return "_" + name.dropFirst(8) }
        if name.hasPrefix("dbg.") { return String(name.dropFirst(4)) }
        if name.hasPrefix("sym.") { return String(name.dropFirst(4)) }
        if name.hasPrefix("fcn.") { return "sub_" + name.dropFirst(4).uppercased() }
        return name
    }
}

enum Subview: String, CaseIterable, Identifiable, Codable {
    case disassembly = "ADI View-A"
    case pseudo = "Pseudocode-A"
    case hex = "Hex View-1"
    case types = "Local Types"
    case imports = "Imports"
    case exports = "Exports"
    case names = "Names"
    case strings = "Strings"
    case sections = "Segments"

    // Saved desktops encode the tab title, including in nested dock panels.
    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        let title = try value.decode(String.self)
        if title == "IDA View-A" { self = .disassembly }
        else if let view = Self(rawValue: title) { self = view }
        else { throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unknown view \(title)") }
    }

    var id: Self { self }
    static let initial: [Self] = [.disassembly, .hex, .types, .imports, .exports]
    var icon: String {
        switch self {
        case .disassembly: "list.bullet.rectangle"
        case .pseudo: "curlybraces"
        case .hex: "number.square"
        case .types: "t.circle.fill"
        case .imports: "arrow.right.to.line.square"
        case .exports: "arrow.left.to.line.square"
        case .names: "textformat.abc"
        case .strings: "text.quote"
        case .sections: "square.stack.3d.up"
        }
    }

    var isTable: Bool {
        switch self {
        case .disassembly, .hex, .pseudo: false
        default: true
        }
    }
}

struct Location: Equatable {
    var address: UInt64
    var tab: Subview
}

struct NavigationHistory {
    private(set) var previous = [Location]()
    private(set) var next = [Location]()

    mutating func visit(from old: Location, to new: Location) {
        guard old != new else { return }
        if previous.last != old { previous.append(old) }
        if previous.count > 500 { previous.removeFirst() }
        next.removeAll()
    }

    mutating func move(from current: Location, forward: Bool) -> Location? {
        if forward, let destination = next.popLast() {
            previous.append(current)
            return destination
        } else if !forward, let destination = previous.popLast() {
            next.append(current)
            return destination
        }
        return nil
    }
}

extension BinaryInfo {
    func resolve(_ text: String, relativeTo address: UInt64) -> UInt64? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if let match = functions.first(where: { $0.name == value || $0.displayName == value }) { return match.address }
        if let match = symbols.first(where: { $0.name == value }) { return match.address }
        if let match = sections.first(where: { $0.name == value || $0.shortName == value }) { return match.address }
        var number = String(value.split(separator: ":").last ?? "").lowercased()
        let sign = number.first
        if sign == "+" || sign == "-" { number.removeFirst() }
        if number.hasPrefix("0x") { number.removeFirst(2) }
        if number.hasSuffix("h") { number.removeLast() }
        guard let magnitude = UInt64(number, radix: 16) else { return nil }
        if sign == "+" { return magnitude > .max - address ? nil : address + magnitude }
        if sign == "-" { return magnitude > address ? nil : address - magnitude }
        return magnitude
    }
}

struct TypeInfo: Identifiable, Hashable, Sendable {
    struct Member: Hashable, Sendable {
        let key: MemberKey
        let offset: UInt64
        let size: UInt64
        var label: String { "+0x\(offset.hex)  \(key.name)  ·  \(size) B" }
    }

    var name: String
    var kind: String
    var size: Int?
    var declaration: String
    var members: [Member] = []
    var memberLayout: [String] { members.map(\.label) }
    var id: String { kind + ":" + name }
}

extension Array where Element == TypeInfo {
    func containsMember(_ key: MemberKey) -> Bool {
        contains { type in
            type.name == key.owner && type.members.contains { $0.key == key }
        }
    }
}

struct DecompiledFunction: Sendable {
    var code: String
    var lineAddresses: [Int: UInt64]
    var usedPDCFallback = false
    var kunaTargets = [TypeTarget]()
    var variables: Set<String> = []
    var declarations = [String: Range<Int>]()
    var displayOnlyTypes = Set<String>()
    var unresolvedTypes = Set<String>()
    var references = [String: [VariableReference]]()
    var memberReferences = [MemberKey: [VariableReference]]()
    /// Only instruction-specific field accesses can annotate assembly. A
    /// single C line can contain several loads and stores at different PCs.
    var pointerAccesses = [UInt64: Set<PointerAccess>]()
    /// Function tokens carry the destination, independently of the instruction
    /// address mapped to the source line. Several calls may share a line.
    var functionReferences = [Int: [VariableReference]]()
    var hasMemberMetadata = false
}
