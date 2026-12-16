import Foundation

extension R2Engine {
    /// Both desktops restore persisted types before replaying local names.
    func open(_ binary: URL, restoring edits: Database) async throws
        -> (info: BinaryInfo, strings: [SymbolRow]?, warnings: [String]) {
        var loaded = try await open(binary)
        var warnings = [String]()
        for (address, name) in edits.names {
            try Task.checkCancellation()
            guard let index = loaded.functions.firstIndex(where: { $0.address == address }) else { continue }
            do {
                try await rename(at: address, to: name)
                loaded.renameFunction(index, to: name)
            } catch { warnings.append(error.localizedDescription) }
        }
        var restoredStrings: [SymbolRow]?
        if let labels = edits.stringNames, !labels.isEmpty {
            try Task.checkCancellation()
            warnings += try await restoreStringNames(labels)
            restoredStrings = try await strings()
        }
        if let types = edits.typeEdits {
            warnings += await restoreTypes(types, info: &loaded)
        }
        if let names = edits.stackNames {
            warnings += await restoreStackNames(names)
        }
        if let names = edits.variableNames {
            warnings += try await restoreVariableNames(names, info: &loaded)
        }
        if let kuna = edits.kunaEdits {
            warnings += try await restoreKunaEdits(kuna, in: loaded)
        }
        for (address, comment) in edits.comments {
            try Task.checkCancellation()
            do { try await self.comment(at: address, text: comment) }
            catch { warnings.append(error.localizedDescription) }
        }
        try Task.checkCancellation()
        return (loaded, restoredStrings, warnings)
    }
}

extension BinaryInfo {
    mutating func renameFunction(_ index: Int, to newName: String) {
        let old = functions[index]
        functions[index].name = newName
        if let paren = old.signature.firstIndex(of: "("),
           let range = old.signature[..<paren].range(of: old.name, options: .backwards),
           old.signature[range.upperBound..<paren].allSatisfy({ $0.isWhitespace }) {
            functions[index].signature.replaceSubrange(range, with: newName)
        }
        for row in symbols.indices where symbols[row].address == old.address && symbols[row].name == old.name {
            symbols[row].name = newName
        }
    }
}
