import Foundation

extension LinuxWorkspace {
    enum Edit {
        case jump, comment, save, debug
        case name(FunctionInfo), prototype(FunctionInfo)
        case string(UInt64), variable(String), stack(String), field(MemberKey)
        case declaration(String?), assign(TypeTarget)
        var title: String {
            switch self {
            case .jump: "Jump to address or name"
            case .comment: "Edit comment"
            case .save: "Save database as"
            case .debug: "Run this program under LLDB?"
            case .name(let function): "Rename \(function.displayName)"
            case .prototype(let function): "Set prototype for \(function.displayName)"
            case .string: "Rename string label"
            case .variable(let name), .stack(let name): "Rename \(name)"
            case .field(let key): "Rename \(key.qualifiedName)"
            case .declaration(let name): name.map { "Edit \($0)" } ?? "Add local types"
            case .assign(let item): "Set type for \(item.description)"
            }
        }
    }

    func prompt(_ operation: Edit, _ value: String = "") {
        dismiss()
        text = value
        edit = operation
    }

    func dismiss() {
        searchTask?.cancel()
        edit = nil
        editError = ""
        resultTitle = ""
        hits = []
    }

    private var targetFunction: FunctionInfo? {
        if let selectedCall { return info?.functionTarget(selectedCall) }
        if let target = operand?.target {
            guard let item = info?.function(at: target), item.address == target else { return nil }
            return item
        }
        return operand == nil && !tab.isTable ? function : nil
    }

    private var stackName: String? {
        guard let name = operand?.text, selectedLine?.stackVariableNames.contains(name) == true else { return nil }
        return name
    }

    func rename() {
        guard !loading, !renderFailed else { return }
        if let member { prompt(.field(member), member.name) }
        else if let variable { prompt(.variable(variable), variable) }
        else if let name = stackName { prompt(.stack(name), name) }
        else if let operand, let target = operand.target, selectedLine?.stringLiteral != nil || tab == .strings {
            prompt(.string(target), operand.text)
        } else if let function = targetFunction { prompt(.name(function), function.displayName) }
        else { log("Select a function, variable, member or string label to rename.") }
    }

    func setType() {
        guard let function, !loading, !renderFailed else { return }
        let session = engine, site = address
        let variable = self.variable, stack = stackName, register = operand, target = targetFunction
        let called = selectedCall != nil
        searchTask?.cancel()
        searchTask = Task {
            do {
                let item: TypeTarget
                if let stack {
                    item = try await session.frameTypeTarget(at: function.address, named: stack)
                } else if let name = register?.text, register?.target == nil, register?.member == nil,
                          info?.isARM == true, info?.bits == 64, RegisterSelection.supports(name) {
                    item = try await session.registerTypeTarget(at: function.address,
                        selection: RegisterSelection(name: name, address: site))
                } else if let variable, !called {
                    let targets = try await session.typeTargets(at: function.address)
                    guard let match = targets.first(where: { $0.name == variable }) else {
                        throw TypeIssue("Select a variable in pseudocode.")
                    }
                    item = match
                } else if let target, member == nil {
                    let source = await session.prototypeSource(for: target)
                    guard session === engine, address == site, !Task.isCancelled else { return }
                    prompt(.prototype(target), source)
                    return
                } else { throw TypeIssue("Select a function, variable or ARM64 register.") }
                let list = try await session.types()
                guard session === engine, address == site, !Task.isCancelled else { return }
                types = list
                prompt(.assign(item), item.type)
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    func submit() {
        guard let edit, !saving, let binary, let info else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch edit {
        case .debug:
            dismiss()
            outputVisible = true
            debugger.launch(binary, info: info)
            return
        case .jump:
            dismiss()
            jump(value)
            return
        default: break
        }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await apply(edit, value)
                dismiss()
                memberIndex = MemberIndex()
                select(address)
                render()
                do { try persist() }
                catch { self.error = "Could not save annotations. \(error.localizedDescription)" }
            } catch { editError = error.localizedDescription }
        }
    }

    private func apply(_ edit: Edit, _ value: String) async throws {
        let start = function?.address ?? address
        switch edit {
        case .comment:
            try await engine.comment(at: address, text: value)
            database?.comments[address] = value.isEmpty ? nil : value
        case .save:
            let file = URL(fileURLWithPath: value).standardizedFileURL
            guard file.pathExtension == "adi", file != binary else { throw TypeIssue("Choose a new .adi file.") }
            guard file == document || !FileManager.default.fileExists(atPath: file.path) else {
                throw TypeIssue("That file exists. Choose another name.")
            }
            try database?.save(to: file)
            document = file
            log("Saved \(file.path)")
        case .name(let target):
            guard let i = info?.functions.firstIndex(where: { $0.address == target.address }) else { return }
            try await engine.rename(at: target.address, to: value)
            info?.renameFunction(i, to: value)
            database?.names[target.address] = value
        case .string(let target):
            let result = try await engine.renameString(at: target, to: value)
            stringTable = result.strings
            var names = database?.stringNames ?? [:]
            names[target] = result.override
            database?.stringNames = names.isEmpty ? nil : names
        case .stack(let name):
            let old = database?.stackOverride(at: start, named: name)
            let change = try await engine.renameStack(at: start, from: name, to: value.isEmpty ? old?.original ?? "" : value)
            database?.recordStackName(change)
        case .variable(let name):
            let updated = try await engine.renameVariable(at: start, from: name, to: value)
            database?.setVariableNames(updated.edits, at: start)
            if let signature = updated.signature, let i = info?.functions.firstIndex(where: { $0.address == start }) {
                info?.functions[i].signature = signature
            }
        case .field(let key):
            let result = try await engine.renameMember(key, to: value, edits: database?.typeEdits ?? TypeEdits())
            database?.typeEdits = result.edits
        case .prototype(let target):
            try await prototype(value, at: target.address)
        case .declaration(let name):
            var edits = database?.typeEdits ?? TypeEdits()
            if let name { edits.declarations = try edits.updating(LocalDeclaration(value), replacing: name) }
            else { edits.declarations += try LocalDeclaration.parseGroup(value).map(\.source) }
            try await engine.setLocalTypes(edits.declarations)
            database?.typeEdits = edits
        case .assign(let item):
            try await assign(item, type: value, at: start)
        case .debug, .jump: break
        }
    }

    private func prototype(_ value: String, at target: UInt64) async throws {
        let result = try await engine.updatePrototype(value, at: target)
        if let i = info?.functions.firstIndex(where: { $0.address == target }) {
            info?.functions[i].signature = result.displayed
        }
        var edits = database?.typeEdits ?? TypeEdits()
        edits.signatures[target] = result.source
        database?.typeEdits = edits
        database?.setVariableNames(result.edits, at: target)
    }

    private func assign(_ item: TypeTarget, type: String, at start: UInt64) async throws {
        var edits = database?.typeEdits ?? TypeEdits()
        if let edit = item.frameEdit {
            let updated = try await engine.setFrameType(type, at: edit.slot, named: edit.name)
            database?.recordFrameType(updated, at: edit.slot)
            return
        }
        switch item.storage {
        case .parameter(let index):
            let declaration = try await engine.functionDeclaration(at: start)
            try await prototype(declaration.changingType(type, parameter: index), at: start)
            return
        case .frame(let slot):
            let updated = try await engine.setFrameType(type.isEmpty ? nil : type, at: slot, named: item.name)
            database?.recordFrameType(updated, at: slot)
            return
        case .stack(let offset):
            let edit = StackTypeEdit(function: start, name: item.sourceName, offset: offset, type: type)
            try await engine.setStackType(edit)
            var list = edits.stackTypes ?? []
            list.removeAll { $0.matches(edit) }
            list.append(database?.originalStackType(edit) ?? edit)
            edits.stackTypes = list
        case .temporary:
            guard let binding = item.binding else { throw TypeIssue("The temporary has no unique binding.") }
            var list = edits.temporaryTypes ?? []
            list.removeAll { $0.function == start && $0.binding == binding }
            if type.isEmpty { try await engine.clearTemporaryType(binding, at: start) }
            else {
                let edit = TemporaryTypeEdit(function: start, name: item.sourceName, binding: binding, type: type)
                try await engine.setTemporaryType(edit)
                list.append(edit)
            }
            edits.temporaryTypes = list
        case .result: throw TypeIssue("Edit the function prototype to change the result.")
        }
        database?.typeEdits = edits
    }

    func xrefs() {
        guard !loading, !renderFailed else { return }
        dismiss()
        if let selectedCall, callee == nil {
            log("Could not identify a unique target for \(selectedCall.name).")
            return
        }
        let token = operand, site = token?.target ?? callee ?? address
        resultTitle = token?.referenceTitle ?? "References to \(member?.qualifiedName ?? reference?.name ?? site.r2Address)"
        searchTask = Task {
            do {
                if let member, let info {
                    let owners = try await engine.memberOwners(for: member.owner)
                    try await memberIndex.search(member, in: info.functions.filter { !$0.isImport }, owners: owners,
                        load: { try await self.engine.members(in: $0) }, update: { results in
                            guard !Task.isCancelled else { return }
                            self.hits = results.hits.map {
                                SymbolRow(address: $0.reference.address ?? $0.function.address,
                                          name: $0.function.displayName + " · " + $0.reference.access.rawValue, detail: $0.context)
                            }
                            self.resultTitle = "\(member.qualifiedName)   ·   \(results.scanned)/\(results.total) functions"
                        })
                } else if callee == nil, let reference, let code {
                    let lines = code.code.components(separatedBy: .newlines)
                    hits = code.references[reference.name, default: []].compactMap {
                        guard lines.indices.contains($0.line) else { return nil }
                        return SymbolRow(address: $0.address ?? function?.address ?? site, name: $0.access.rawValue,
                                         detail: lines[$0.line])
                    }
                } else if let token, token.target == nil {
                    let lines = useGraph ? blocks.flatMap(\.instructions) : instructions
                    hits = lines.compactMap { row in
                        let parsed = AssemblyOperands(row, arm: info?.isARM == true)
                        guard function?.contains(row.address) != false, parsed.parts.contains(where: { $0.token == token }) else { return nil }
                        return SymbolRow(address: row.address, name: token.text, detail: parsed.display)
                    }
                } else {
                    let results = try await engine.references(to: site)
                    try Task.checkCancellation()
                    hits = results
                }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription; dismiss() } }
        }
    }
}
