import Foundation

/// r2 distinguishes base-pointer and stack-pointer storage. The printed
/// suffix alone is ambiguous, even within the same function.
struct StackNameEdit: Codable, Equatable, Sendable {
    struct Slot: Codable, Hashable, Sendable {
        let function: UInt64
        let group: String
        let base: String
        let offset: Int64
    }

    let slot: Slot
    let original: String
    var name: String
}

extension Database {
    func stackOverride(at function: UInt64, named name: String) -> StackNameEdit? {
        guard let edits = stackNames,
              let last = edits.last(where: { $0.slot.function == function && $0.name == name }),
              edits.last(where: { $0.slot == last.slot })?.name == name,
              let first = edits.first(where: { $0.slot == last.slot }), first.original != name else { return nil }
        return first
    }

    mutating func recordStackName(_ change: StackNameEdit) {
        var edits = stackNames ?? []
        // Preserve the order when other slots have reused a freed name.
        if let last = edits.lastIndex(where: { $0.slot == change.slot }), edits[last].name == change.original,
           !edits[(last + 1)...].contains(where: {
               $0.slot.function == change.slot.function && ($0.name == edits[last].original || $0.original == change.name)
           }) {
            if edits[last].original == change.name { edits.remove(at: last) }
            else { edits[last].name = change.name }
        } else {
            edits.append(change)
        }
        stackNames = edits.isEmpty ? nil : edits
    }

    /// Stack types are restored before afvn edits. Store the BP variable's
    /// original spelling even when a type is assigned after a rename.
    func originalStackType(_ edit: StackTypeEdit) -> StackTypeEdit {
        guard let first = stackNames?.first(where: {
            $0.slot.function == edit.function && $0.slot.group == "bp" && $0.slot.offset == edit.offset
        }) else { return edit }
        return StackTypeEdit(function: edit.function, name: first.original, offset: edit.offset, type: edit.type)
    }
}
