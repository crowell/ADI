import Foundation

extension StackNameEdit.Slot {
    var location: String {
        StackVariable(name: "", base: base, offset: offset).location
    }
}

/// Keep the assembly address separate from Ghidra's incoming-SP displacement.
/// Only the former is stable enough to store across analysis runs.
struct FrameTypeEdit: Codable, Equatable, Sendable {
    let slot: StackNameEdit.Slot
    var name: String
    let type: String

    func assignment() throws -> TemporaryAssignment {
        try CType.name(name)
        return try TemporaryAssignment(type)
    }
}

extension Database {
    mutating func recordFrameType(_ edit: FrameTypeEdit?, at slot: StackNameEdit.Slot) {
        var edits = typeEdits ?? TypeEdits()
        var frames = edits.frameTypes ?? []
        frames.removeAll { $0.slot == slot }
        if var edit {
            // Analysis restores types before renaming the stack variables.
            if let first = stackNames?.first(where: { $0.slot == slot }) { edit.name = first.original }
            frames.append(edit)
        }
        edits.frameTypes = frames.isEmpty ? nil : frames
        typeEdits = edits
    }
}

extension DecompiledFunction {
    /// Saved registers and optimized-out slots can have no C variable.
    /// A same-line comment keeps source offsets and navigation rows intact.
    mutating func annotateFrame(_ slots: [FrameTypeEdit]) {
        guard !slots.isEmpty else { return }
        let descriptions = slots.sorted { $0.name < $1.name }.map {
            "\($0.type) \($0.name) [\($0.slot.location)]"
        }
        let note = "// Stack frame · " + descriptions.joined(separator: ", ")
        var lines = code.components(separatedBy: "\n")
        if let row = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "{" }) {
            lines[row] += "   " + note
        } else {
            lines.append(note)
        }
        code = lines.joined(separator: "\n")
    }
}
