import Foundation

extension R2Engine {
    func openDocument(_ input: URL) async throws
        -> (binary: URL, edits: Database, document: URL?, info: BinaryInfo, strings: [SymbolRow]?, warnings: [String]) {
        if NativeProject.matches(input) {
            let project = try await Task.detached { try NativeProject(input) }.value
            try Task.checkCancellation()
            let info = try await open(project.binary, project: project)
            let edits = try await projectEdits(in: info)
            let result = try await restore(edits, in: info, native: true)
            return (project.binary, edits, input, result.info, result.strings, result.warnings)
        }
        let (binary, edits, source) = try await Task.detached { try Database.open(input) }.value
        try Task.checkCancellation()
        let result = try await open(binary, restoring: edits)
        return (binary, edits, source, result.info, result.strings, result.warnings)
    }

    /// The first export from a sandboxed binary replays its edits once in a
    /// project session. Subsequent saves snapshot that live session directly.
    func saveAs(_ file: URL, edits: Database) async throws -> R2Engine {
        let binary = URL(fileURLWithPath: edits.path)
        guard file.isFileURL, file.standardizedFileURL.resolvingSymlinksInPath() != binary else {
            throw CocoaError(.fileWriteFileExists)
        }
        if file.pathExtension.lowercased() == Database.fileExtension {
            try edits.save(to: file)
            return self
        }
        guard NativeProject.matches(file) else { throw TypeIssue("Choose a .rprj or .adi file.") }
        let writer = try await projectSession(restoring: edits)
        try await writer.writeProject(edits, to: file)
        return writer
    }

    /// Project export and opt-in AI both require an r2 session without -S.
    /// Keep the original running until the replacement has replayed every edit.
    func projectSession(restoring edits: Database) async throws -> R2Engine {
        if try await supportsProjectWrites() { return self }
        let binary = URL(fileURLWithPath: edits.path)
        guard edits.matches(try Database(binary: binary)) else { throw DatabaseError.changed }
        let writer = R2Engine()
        let info = try await writer.open(binary, forExport: true)
        let result = try await writer.restore(edits, in: info, native: false)
        if let warning = result.warnings.first { throw TypeIssue(warning) }
        try Task.checkCancellation()
        return writer
    }

    func persist(_ edits: Database, to file: URL?) async throws {
        if let file, NativeProject.matches(file) { try await writeProject(edits, to: file) }
        else if let file { try edits.save(to: file) }
        else { try edits.saveLocal() }
    }

    /// Both desktops restore persisted types before replaying local names.
    func open(_ binary: URL, restoring edits: Database) async throws
        -> (info: BinaryInfo, strings: [SymbolRow]?, warnings: [String]) {
        try await restore(edits, in: open(binary), native: false)
    }

    private func restore(_ edits: Database, in info: BinaryInfo, native: Bool) async throws
        -> (info: BinaryInfo, strings: [SymbolRow]?, warnings: [String]) {
        var loaded = info
        var warnings = [String]()
        for (address, name) in edits.names where !native {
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
        if var types = edits.typeEdits {
            if native {
                // Only the display bindings still need to be applied.
                types = TypeEdits(frameTypes: types.frameTypes, temporaryTypes: types.temporaryTypes)
            }
            warnings += await restoreTypes(types, info: &loaded)
        }
        if !native, let names = edits.stackNames {
            warnings += await restoreStackNames(names)
        }
        if let names = edits.variableNames {
            warnings += try await restoreVariableNames(names, info: &loaded)
        }
        if let kuna = edits.kunaEdits {
            warnings += try await restoreKunaEdits(kuna, in: loaded)
        }
        for (address, comment) in edits.comments where !native {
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
