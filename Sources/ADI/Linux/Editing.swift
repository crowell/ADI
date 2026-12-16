import Foundation

extension LinuxWorkspace {
    enum Edit {
        case jump, comment, save, debug
        case name(FunctionInfo), prototype(FunctionInfo)
        case string(UInt64), variable(String), stack(String), field(MemberKey)
        case declaration(String?), assign(TypeTarget), fieldType(MemberKey)
        var title: String {
            switch self {
            case .jump: "Jump to address or name"
            case .comment: "Edit comment"
            case .save: "Save as radare2 project (.rprj) or ADI database (.adi)"
            case .debug: "Run this program under LLDB?"
            case .name(let function): "Rename \(function.displayName)"
            case .prototype(let function): "Set prototype for \(function.displayName)"
            case .string: "Rename string label"
            case .variable(let name), .stack(let name): "Rename \(name)"
            case .field(let key): "Rename \(key.qualifiedName)"
            case .fieldType(let key): "Set type for \(key.qualifiedName)"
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

    func editComment() {
        prompt(.comment, database?.comments[instructionAddress] ?? "")
    }

    func dismiss() {
        searchTask?.cancel()
        edit = nil
        editError = ""
        resultTitle = ""
        hits = []
        memberHits = nil
    }

    private var targetFunction: FunctionInfo? {
        if let selectedCall {
            // A spelling-only match can be an indirect call or a shadowing symbol.
            guard decompiler != .kuna || selectedCall.address != nil else { return nil }
            return info?.functionTarget(selectedCall)
        }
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

    var selectedTypeField: MemberKey? {
        if tab == .types {
            guard !loading, !renderFailed, let member, types.containsMember(member) else { return nil }
            return member
        }
        if tab == .disassembly {
            guard let operand, operand.member == member, selectedLine?.hasMemberOperand(operand) == true else { return nil }
            return member
        }
        guard tab == .pseudo, let member,
              let refs = code?.memberReferences[member], !refs.isEmpty,
              reference.map({ refs.contains($0) }) ?? true else { return nil }
        return member
    }

    // A field can carry its base variable or share a name with a stack
    // slot. A stale selection must never redirect N or Y to either one.
    private func canEditSelection() -> Bool {
        guard !loading, !renderFailed else { return false }
        if tab == .pseudo, !decompiler.supportsEditing || code?.usedPDCFallback == true {
            error = "Choose r2ghidra or Kuna to edit pseudocode."
            return false
        }
        if tab == .types, selectedTypeField == nil {
            error = "Select a struct or union member in Local Types."
            return false
        }
        if tab == .disassembly, member != nil || operand?.member != nil, selectedTypeField == nil {
            error = "Select a struct member in ADI View."
            return false
        }
        if tab == .pseudo, member != nil, selectedTypeField == nil {
            error = "Select a struct member in the current pseudocode."
            return false
        }
        return true
    }

    func rename() {
        guard canEditSelection() else { return }
        if let member {
            prompt(.field(member), member.name)
            return
        }
        if tab == .pseudo, decompiler == .kuna {
            if let variable, code?.references[variable]?.isEmpty == false {
                prompt(.variable(variable), variable)
            } else if selectedCall != nil, let target = targetFunction {
                prompt(.name(target), target.displayName)
            } else {
                error = "Select a Kuna local, argument, struct member or resolved function to rename."
            }
            return
        }
        if let variable { prompt(.variable(variable), variable) }
        else if let name = stackName { prompt(.stack(name), name) }
        else if let operand, let target = operand.target, selectedLine?.stringLiteral != nil || tab == .strings {
            prompt(.string(target), operand.text)
        } else if let function = targetFunction { prompt(.name(function), function.displayName) }
        else { log("Select a function, variable, member or string label to rename.") }
    }

    func setType() {
        guard canEditSelection() else { return }
        let function = self.function
        let backend = decompiler
        let kuna = tab == .pseudo && backend == .kuna
        let session = engine, site = address
        let variable = self.variable, stack = stackName, register = operand, target = targetFunction
        let called = selectedCall != nil
        let field = selectedTypeField
        guard field != nil || function != nil else { return }
        let kunaTargets = kuna ? code?.kunaTargets : nil
        if kuna && field == nil {
            if called && target == nil {
                error = "Kuna could not resolve the selected function."
                return
            }
            if !called && (variable == nil || kunaTargets == nil) {
                error = "Select a Kuna local, argument, struct member or resolved function to set its type."
                return
            }
        }
        searchTask?.cancel()
        searchTask = Task {
            do {
                if let field {
                    let type = try await session.memberType(for: field)
                    let list = tab == .types ? nil : try await session.types()
                    guard !Task.isCancelled, session === engine, address == site, selectedTypeField == field else { return }
                    if let list { updateTypes(list) }
                    prompt(.fieldType(field), type)
                    return
                }
                guard let function else { return }
                let item: TypeTarget
                if let stack {
                    item = try await session.frameTypeTarget(at: function.address, named: stack)
                } else if let name = register?.text, register?.target == nil, register?.member == nil,
                          info?.isARM == true, info?.bits == 64, RegisterSelection.supports(name) {
                    item = try await session.registerTypeTarget(at: function.address,
                        selection: RegisterSelection(name: name, address: site))
                } else if let variable, !called {
                    let targets: [TypeTarget]
                    if let kunaTargets { targets = kunaTargets }
                    else { targets = try await session.typeTargets(at: function.address) }
                    let matches = targets.filter { $0.name == variable }
                    guard matches.count == 1, let match = matches.first, (match.kuna != nil) == kuna else {
                        throw TypeIssue("Select a uniquely identified variable in pseudocode.")
                    }
                    item = match
                } else if let target, member == nil {
                    let source = await session.prototypeSource(for: target, using: backend)
                    guard session === engine, address == site, decompiler == backend, !Task.isCancelled else { return }
                    prompt(.prototype(target), source)
                    return
                } else { throw TypeIssue("Select a function, variable or ARM64 register.") }
                let list = try await session.types()
                guard session === engine, address == site, !Task.isCancelled else { return }
                updateTypes(list)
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
            reveal(.output)
            debugger.launch(binary, info: info)
            return
        case .jump:
            dismiss()
            jump(value)
            return
        case .field(let key) where key.name == value:
            dismiss()
            return
        default: break
        }
        saving = true
        Task {
            defer { saving = false }
            do {
                let start = function?.address ?? address
                let update = try await apply(edit, value, at: start)
                dismiss()
                memberIndex = MemberIndex()
                if let update { database?.setKunaEdits(update.edits, at: start) }
                if let update, tab == .pseudo, decompiler == .kuna, function?.address == start {
                    // The engine already decompiled and validated this exact revision.
                    // Keep the selected occurrence so N, Y and X can be used in sequence.
                    let refs = update.code.references[update.name] ?? []
                    let selected = refs.first { $0.line == reference?.line && $0.column == reference?.column }
                        ?? refs.first { $0.address == address } ?? refs.first
                    code = update.code
                    select(PseudocodeSelection(variable: selected?.name, reference: selected), at: address)
                } else if case .field(let key) = edit {
                    refreshMember(key, as: value)
                } else if case .fieldType(let key) = edit {
                    refreshMember(key)
                } else if case .prototype(let target) = edit, tab == .pseudo, decompiler == .kuna,
                          selectedCall?.address == target.address {
                    // Stay at the call site. Rebind the token when the new pseudocode arrives.
                    render()
                } else {
                    select(address)
                    render()
                }
                if case .save = edit { return }
                do { if let database { try await engine.persist(database, to: document) } }
                catch { self.error = "Could not save annotations. \(error.localizedDescription)" }
            } catch { editError = error.localizedDescription }
        }
    }

    private func apply(_ edit: Edit, _ value: String, at start: UInt64) async throws -> KunaUpdate? {
        switch edit {
        case .comment:
            let site = instructionAddress
            try await engine.comment(at: site, text: value)
            database?.comments[site] = value.isEmpty ? nil : value
        case .save:
            let file = URL(fileURLWithPath: value).standardizedFileURL
            guard let database else { throw CancellationError() }
            guard file == document || !FileManager.default.fileExists(atPath: file.path) else {
                throw TypeIssue("That file exists. Choose another name.")
            }
            let previous = engine
            let writer = try await previous.saveAs(file, edits: database)
            guard !closing, previous === engine, self.database == database else { throw CancellationError() }
            if writer !== previous {
                engine = writer
                previous.close()
            }
            document = file
            log("Saved \(file.path)")
        case .name(let target):
            guard let i = info?.functions.firstIndex(where: { $0.address == target.address }) else { return nil }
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
        case .variable(let name) where decompiler == .kuna:
            return try await engine.renameKunaVariable(at: start, from: name, to: value)
        case .variable(let name):
            let updated = try await engine.renameVariable(at: start, from: name, to: value)
            database?.setVariableNames(updated.edits, at: start)
            if let signature = updated.signature, let i = info?.functions.firstIndex(where: { $0.address == start }) {
                info?.functions[i].signature = signature
            }
        case .field(let key), .fieldType(let key):
            if tab == .types, selectedTypeField != key {
                throw TypeIssue("Select the member again in Local Types.")
            }
            if tab == .disassembly, selectedTypeField != key {
                throw TypeIssue("Select the member again in ADI View.")
            }
            if tab == .pseudo, selectedTypeField != key {
                throw TypeIssue("Select the member again in pseudocode.")
            }
            let edits = database?.typeEdits ?? TypeEdits()
            let updated: TypeEdits
            if case .fieldType = edit {
                // A Local Types edit belongs to the record, even when the
                // current address is outside a function.
                let validateKuna = tab != .types && decompiler == .kuna && info?.decompilers.contains(.kuna) == true
                updated = try await engine.setMemberType(value, for: key, edits: edits, in: validateKuna ? start : nil).edits
            } else {
                updated = try await engine.renameMember(key, to: value, edits: edits).edits
            }
            database?.typeEdits = updated
            // Visible Local Types panes reload during render. Refresh the cached
            // declarations used by the type picker when the pane is hidden.
            if !layout.visible.contains(.types) {
                updateTypes((try? await engine.types()) ?? [])
            }
        case .prototype(let target):
            let caller = decompiler == .kuna && tab == .pseudo && selectedCall?.access == .read
                && selectedCall?.address == target.address ? start : nil
            try await prototype(value, at: target.address, using: decompiler, caller: caller)
        case .declaration(let name):
            var edits = database?.typeEdits ?? TypeEdits()
            if let name { edits.declarations = try edits.updating(LocalDeclaration(value), replacing: name) }
            else { edits.declarations += try LocalDeclaration.parseGroup(value).map(\.source) }
            try await engine.setLocalTypes(edits.declarations)
            database?.typeEdits = edits
        case .assign(let item) where item.kuna != nil:
            return try await engine.setKunaType(value.isEmpty ? nil : value, on: item, at: start)
        case .assign(let item):
            try await assign(item, type: value, at: start)
        case .debug, .jump: break
        }
        return nil
    }

    private func prototype(_ value: String, at target: UInt64, using backend: DecompilerBackend = .r2ghidra,
                           caller: UInt64? = nil) async throws {
        let result = try await engine.updatePrototype(value, at: target, using: backend, caller: caller)
        if let i = info?.functions.firstIndex(where: { $0.address == target }) {
            info?.functions[i].signature = result.displayed
        }
        var edits = database?.typeEdits ?? TypeEdits()
        edits.signatures[target] = result.source
        database?.typeEdits = edits
        database?.setVariableNames(result.edits, at: target)
        if let kunaEdits = result.kunaEdits { database?.setKunaEdits(kunaEdits, at: target) }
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
        if tab == .types, selectedTypeField == nil { return }
        dismiss()
        if let selectedCall, callee == nil {
            log("Could not identify a unique target for \(selectedCall.name).")
            return
        }
        let token = operand, site = token?.target ?? callee ?? address
        resultTitle = token?.referenceTitle ?? "References to \(member?.qualifiedName ?? reference?.name ?? site.r2Address)"
        searchTask = Task { [decompiler, memberIndex] in
            do {
                if let member, let info {
                    let backend = try decompiler.memberBackend(in: info)
                    if tab == .pseudo, backend == decompiler, let code, let function, !function.isImport {
                        memberIndex.record(FunctionMembers(code, in: function), at: function.address)
                    }
                    let owners = try await engine.memberOwners(for: member.owner)
                    try await memberIndex.search(member, in: info.functions.filter { !$0.isImport }, owners: owners,
                        load: { try await self.engine.members(in: $0, using: backend) }, update: { results in
                            guard !Task.isCancelled else { return }
                            self.memberHits = results.hits
                            self.hits = results.hits.map {
                                let function = $0.function
                                let pc = $0.reference.address.flatMap { function.contains($0) ? $0 : nil }
                                return SymbolRow(address: pc ?? function.address,
                                                 name: function.displayName + " · " + $0.reference.access.rawValue,
                                                 detail: $0.context)
                            }
                            self.resultTitle = "\(member.qualifiedName)   ·   \(results.scanned)/\(results.total) functions"
                            if results.incomplete > 0 { self.resultTitle += "   ·   \(results.incomplete) incomplete" }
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
