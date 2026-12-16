import SwiftUI

@MainActor
extension Workspace {
    // Assembly context clicks select the operand first. Explicit address
    // actions in other panes must bypass that selection.
    func performAssemblyAction(_ action: ListingAction, at source: UInt64) {
        perform(action, at: action == .xrefs || action == .rename || action == .setType ? nil : source)
    }

    private var selectedStackName: String? {
        guard tab == .disassembly, let operand = selectedOperand, operand.target == nil, operand.member == nil,
              !loadingViews.contains(.disassembly), viewErrors[.disassembly] == nil,
              line(at: address)?.stackVariableNames.contains(operand.text) == true else { return nil }
        return operand.text
    }

    private var selectedRegister: RegisterSelection? {
        guard tab == .disassembly, info?.isARM == true, info?.bits == 64,
              !loadingViews.contains(.disassembly), viewErrors[.disassembly] == nil,
              let operand = selectedOperand, operand.target == nil, operand.member == nil,
              RegisterSelection.supports(operand.text), let line = line(at: address),
              function?.contains(line.address) == true,
              AssemblyOperands(line, arm: true).parts.contains(where: {
                  $0.kind == .register && $0.token == operand
              }) else { return nil }
        return RegisterSelection(name: operand.text, address: line.address)
    }

    var selectedAssemblyMember: MemberKey? {
        guard tab == .disassembly, let operand = selectedOperand, operand.member != nil,
              !loadingViews.contains(.disassembly), viewErrors[.disassembly] == nil,
              line(at: address)?.hasMemberOperand(operand) == true else { return nil }
        return operand.member
    }

    var canEditPseudocode: Bool {
        decompiler.supportsEditing && !usedPDCFallback && !loadingViews.contains(.pseudo) && viewErrors[.pseudo] == nil
    }

    // A Kuna spelling alone can be a local call or an unresolved import.
    // Only offer N and Y when the annotated address is a known function entry.
    func editableFunction(_ token: VariableReference) -> FunctionInfo? {
        guard canEditPseudocode, decompiler == .r2ghidra || token.address != nil else { return nil }
        return info?.functionTarget(token)
    }

    private func renameTarget(at explicit: UInt64?) -> (Dialog, UInt64)? {
        if explicit == nil, tab == .types, let key = selectedTypeMember {
            return (.renameMember(key), address)
        }
        if explicit == nil, tab == .pseudo {
            guard canEditPseudocode else { return nil }
            if let member = selectedMember {
                // A field token can also carry its base. A stale field must
                // never redirect the rename to that variable.
                guard pseudoMembers[member]?.isEmpty == false else { return nil }
                return (.renameMember(member), function?.address ?? address)
            }
            if let token = selectedFunction {
                guard let target = editableFunction(token) else { return nil }
                return (.rename, target.address)
            }
            if let selectedVariable {
                guard let function, pseudoReferences[selectedVariable]?.isEmpty == false else { return nil }
                return (.renameVariable(selectedVariable), function.address)
            }
            // Unresolved Kuna tokens must never fall through to the caller.
            if decompiler == .kuna { return nil }
        }
        if explicit == nil, tab == .disassembly, let operand = selectedOperand {
            if operand.member != nil {
                return selectedAssemblyMember.map { (.renameMember($0), address) }
            }
            if let name = selectedStackName, let function {
                return (.renameStack(name), function.address)
            }
            // A register, immediate or local branch must never rename the
            // enclosing function just because the row belongs to it.
            guard let target = operand.target else { return nil }
            if let row = line(at: address), row.target == target, row.stringLiteral != nil {
                return (.renameString, target)
            }
            guard info?.function(at: target)?.address == target else { return nil }
            return (.rename, target)
        }
        if explicit == nil && tab.isTable { return nil }
        guard let function = info?.function(at: explicit ?? address) else { return nil }
        return (.rename, function.address)
    }

    var canRename: Bool { active && renameTarget(at: nil) != nil }

    private enum SetTypeTarget {
        case member(MemberKey)
        case stack(FunctionInfo, String)
        case register(FunctionInfo, RegisterSelection)
        case variable(String)
        case prototype(FunctionInfo)
    }

    private func typeTarget(at explicit: UInt64?) -> SetTypeTarget? {
        if let explicit { return info?.function(at: explicit).map(SetTypeTarget.prototype) }
        // A layout row belongs to the type itself, even without a current function.
        if tab == .types {
            guard let key = selectedTypeMember, !loadingViews.contains(.types), viewErrors[.types] == nil,
                  types?.containsMember(key) == true else { return nil }
            return .member(key)
        }
        if tab == .disassembly, let operand = selectedOperand {
            guard let function else { return nil }
            if operand.member != nil {
                return selectedAssemblyMember.map(SetTypeTarget.member)
            }
            if let name = selectedStackName { return .stack(function, name) }
            if let register = selectedRegister { return .register(function, register) }
            if operand.target == nil { return nil }
        }
        if tab == .pseudo {
            guard canEditPseudocode else { return nil }
            if let member = selectedMember {
                // A field hit can also identify its base. Never redirect a
                // stale field selection to the variable or its function.
                guard function != nil, let uses = pseudoMembers[member], !uses.isEmpty,
                      selectedReference.map({ uses.contains($0) }) ?? true else { return nil }
                return .member(member)
            }
            if let selectedFunction { return editableFunction(selectedFunction).map(SetTypeTarget.prototype) }
            if let selectedVariable {
                guard function != nil, decompiler != .kuna || pseudoReferences[selectedVariable]?.isEmpty == false else { return nil }
                return .variable(selectedVariable)
            }
            if decompiler == .kuna { return nil }
        }
        return function.map(SetTypeTarget.prototype)
    }

    var canSetType: Bool { active && typeTarget(at: nil) != nil }

    func presentStringRename(at address: UInt64) {
        guard active, strings?.contains(where: { $0.address == address && $0.label != nil }) == true else { return }
        docking.bringMainForward()
        dialogAddress = address
        dialog = .renameString
    }

    func perform(_ action: ListingAction, at value: UInt64? = nil) {
        guard active else { return }
        let target = value ?? address
        switch action {
        case .rename, .comment, .jump, .xrefs, .setType: docking.bringMainForward()
        default: break
        }
        switch action {
        case .setType:
            if target != address { select(target) }
            guard let destination = typeTarget(at: value) else { NSSound.beep(); return }
            switch destination {
            case .member(let member):
                dialogAddress = function?.address ?? address
                dialog = .setMemberType(member)
            case .stack(let owner, let name):
                structDialog = StructTypeDialog(function: owner, variable: name, creating: false, isFrame: true)
            case .register(let owner, let register):
                structDialog = StructTypeDialog(function: owner, variable: nil, creating: false, register: register)
            case .variable(let name):
                showStructTypes(variable: name)
            case .prototype(let owner):
                presentTypeDialog(.function(owner), source: owner.displaySignature)
            }
        case .breakpoint:
            toggleBreakpoint(value ?? instructionAddress)
        case .rename:
            guard let (kind, address) = renameTarget(at: value) else { NSSound.beep(); return }
            dialogAddress = address
            dialog = kind
        case .comment:
            dialogAddress = value ?? (tab == .disassembly ? instructionAddress : address)
            dialog = .comment
        case .xrefs:
            if value == nil, let member = selectedAssemblyMember {
                dialog = .memberReferences(member)
                return
            }
            if value == nil, tab == .types, let key = selectedTypeMember {
                dialog = .memberReferences(key)
                return
            }
            if value == nil, tab == .pseudo, let member = selectedMember,
               pseudoMembers[member]?.isEmpty == false {
                dialog = .memberReferences(member)
                return
            }
            if value == nil, tab == .pseudo, let token = selectedFunction {
                guard let destination = info?.functionTarget(token)?.address else { NSSound.beep(); return }
                referenceOperand = AssemblyToken(text: token.name, target: destination)
                dialogAddress = destination
                dialog = .references
                return
            }
            if value == nil, tab == .pseudo, let name = selectedVariable,
               let rows = pseudoReferences[name], !rows.isEmpty {
                variableReferences = rows
                dialog = .variableReferences
                return
            }
            referenceOperand = value == nil && tab == .disassembly ? selectedOperand : nil
            dialogAddress = referenceOperand?.target ?? target
            if database?.stringNames?[dialogAddress] != nil,
               referenceOperand == nil || referenceOperand?.target == dialogAddress,
               let label = strings?.first(where: { $0.address == dialogAddress })?.label {
                referenceOperand = AssemblyToken(text: label, target: dialogAddress)
            }
            dialog = .references
        case .decompile:
            navigate(to: target, in: .pseudo, record: false)
        case .toggleGraph:
            setGraphMode(!graphEnabled)
        case .jump:
            dialog = .jump
        case .copyAddress:
            copyText(target.r2Address)
        }
    }

    func referenceRows() async throws -> [SymbolRow] {
        guard let token = referenceOperand, token.target == nil else {
            return try await engine.references(to: dialogAddress)
        }
        // Non-address operands have local uses. Linear listings can
        // include instructions from the preceding and following functions.
        let scope = function
        let lines = usesGraph ? blocks.flatMap(\.instructions) : instructions
        let arm = info?.isARM == true
        var seen = Set<UInt64>()
        return lines.compactMap { line -> SymbolRow? in
            guard scope?.contains(line.address) != false, seen.insert(line.address).inserted else { return nil }
            let parsed = AssemblyOperands(line, arm: arm)
            guard parsed.parts.contains(where: { $0.token == token }) else { return nil }
            let name = scope.map { $0.displayName + "+" + (line.address - $0.address).hex } ?? ""
            return SymbolRow(address: line.address, name: name, detail: parsed.display)
        }.sorted { $0.address < $1.address }
    }

    /// ARM64 string refs are attributed to the ADD. Match the visible ADRL
    /// in the chooser but retain the original row for Jump and the debugger.
    func displayedReference(_ row: SymbolRow) -> SymbolRow {
        guard combineAddresses, referenceOperand?.target != nil,
              let instruction = line(at: row.address), instruction.secondAddress == row.address,
              instruction.target == dialogAddress else { return row }
        let start = instruction.address
        let name = info?.function(at: start).map { $0.displayName + "+" + (start - $0.address).hex } ?? row.name
        return SymbolRow(address: start, name: name, detail: AssemblyOperands(instruction, arm: true).display)
    }

    func edit(_ kind: Dialog, text: String) async throws {
        let edit = dialogAddress, session = engine
        switch kind {
        case .rename:
            guard let index = info?.functions.firstIndex(where: { $0.address == edit }) else { return }
            try await session.rename(at: edit, to: text)
            guard session === engine else { return }
            info?.renameFunction(index, to: text)
            database?.names[edit] = text
            log("Renamed \(edit.r2Address) to \(text).")
            types = nil
            await refreshFunction(at: edit)
            guard session === engine else { return }
        case .renameStack(let old):
            let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let reset = input.isEmpty ? database?.stackOverride(at: edit, named: old) : nil
            let name = reset?.original ?? input
            guard !name.isEmpty else { throw TypeIssue("Enter a stack variable name.") }
            guard name != old else { return }
            let change = try await session.renameStack(at: edit, from: old, to: name, expecting: reset?.slot)
            guard session === engine else { return }
            database?.recordStackName(change)
            log("Renamed \(old) to \(name) in \(info?.function(at: edit)?.displayName ?? edit.r2Address).")
            await refreshStackName(at: edit, from: old, to: name)
            guard session === engine else { return }
        case .renameMember(let key), .setMemberType(let key):
            if tab == .disassembly, selectedAssemblyMember != key {
                throw TypeIssue("Select the member again in ADI View.")
            }
            let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let settingType = kind == .setMemberType(key)
            if settingType {
                guard case .member(key) = typeTarget(at: nil) else {
                    throw TypeIssue("The selected member has changed. Select \(key.qualifiedName) again.")
                }
            }
            guard settingType || input != key.name else { return }
            guard let database else { throw CancellationError() }
            let edits = database.typeEdits ?? TypeEdits()
            let validateKuna = tab != .types && decompiler == .kuna && info?.decompilers.contains(.kuna) == true
            let result = if settingType {
                try await session.setMemberType(input, for: key, edits: edits, in: validateKuna ? edit : nil)
            } else {
                try await session.renameMember(key, to: input, edits: edits)
            }
            guard session === engine else { return }
            self.database?.typeEdits = result.edits
            await refreshMember(key, as: settingType ? key.name : input, owners: result.owners)
            guard session === engine else { return }
            if settingType { log("Set \(key.qualifiedName) to \(input).") }
            else { log("Renamed \(key.qualifiedName) to \(key.owner).\(input).") }
        case .renameVariable(let old):
            guard let index = info?.functions.firstIndex(where: { $0.address == edit }) else { return }
            let name: String
            switch decompiler {
            case .kuna:
                let result = try await session.renameKunaVariable(at: edit, from: old, to: text)
                guard session === engine else { return }
                name = result.name
                database?.setKunaEdits(result.edits, at: edit)
                refreshVariable(old, as: name, code: result.code, at: edit, using: .kuna)
            case .r2ghidra:
                let result = try await session.renameVariable(at: edit, from: old, to: text)
                guard session === engine else { return }
                name = result.name
                database?.setVariableNames(result.edits, at: edit)
                if let signature = result.signature {
                    info?.functions[index].signature = signature
                    invalidatePrototypes()
                }
                refreshVariable(old, as: name, code: result.code, at: edit, using: .r2ghidra)
            default:
                throw TypeIssue("Choose r2ghidra or Kuna to rename pseudocode variables.")
            }
            log("Renamed \(old) to \(name) in \(info?.functions[index].displayName ?? edit.r2Address).")
        case .renameString:
            let result = try await session.renameString(at: edit, to: text.trimmingCharacters(in: .whitespacesAndNewlines))
            guard session === engine, let label = result.strings.first(where: { $0.address == edit })?.label else { return }
            strings = result.strings
            var names = database?.stringNames ?? [:]
            names[edit] = result.override
            database?.stringNames = names.isEmpty ? nil : names
            await refreshStringLabel(at: edit, label: label)
            guard session === engine else { return }
            log("String label at \(edit.r2Address): \(label).")
        case .comment:
            try await session.comment(at: edit, text: text)
            guard session === engine else { return }
            database?.comments[edit] = text.isEmpty ? nil : text
            log("Updated comment at \(edit.r2Address).")
            refresh()
        default: return
        }
        do { try await persistEdits() }
        catch { failure = "Unable to save annotations.\n" + error.localizedDescription }
    }

    func persistEdits() async throws {
        if let database { try await engine.persist(database, to: databaseURL) }
    }

    func find() {
        if graphVisible { perform(.toggleGraph) }
        findVisible = true
        focusFind += 1
    }

    func findNext(previous: Bool = false) {
        guard !search.isEmpty else { find(); return }
        if tab == .pseudo {
            NotificationCenter.default.post(name: previous ? .pseudocodeFindPrevious : .pseudocodeFindNext, object: nil)
        } else if tab == .disassembly {
            let needle = search.replacingOccurrences(of: "loc_", with: "0x", options: [.caseInsensitive])
            let matches = instructions.filter {
                "\($0.address.hex) \($0.opcode) \($0.comment) \($0.bytes) \($0.stringLiteral ?? "") \($0.stringLabel ?? "")"
                    .localizedCaseInsensitiveContains(needle)
            }
            let result = previous ? matches.last { $0.address < address } ?? matches.last :
                                    matches.first { $0.address > address } ?? matches.first
            if let result { address = result.address; reconcileViews() } else { NSSound.beep() }
        } else if tab == .hex {
            guard search.utf8.count <= 8192 else { NSSound.beep(); return }
            let clean = Array(search.utf8.filter { $0 != 32 })
            let pairs = stride(from: 0, to: clean.count - 1, by: 2).compactMap {
                UInt8(String(decoding: clean[$0...($0 + 1)], as: UTF8.self), radix: 16)
            }
            let needle = clean.count == pairs.count * 2 && !pairs.isEmpty ? pairs : Array(search.utf8)
            let hits = rawBytes.indices.filter { rawBytes[$0...].starts(with: needle) }.map { base + UInt64($0) }
            let result = previous ? hits.last { $0 < address } ?? hits.last : hits.first { $0 > address } ?? hits.first
            if let result { address = result; reconcileViews() } else { NSSound.beep() }
        }
    }

    func changeZoom(_ delta: Int) {
        if graphVisible {
            let name: Notification.Name = delta == 0 ? .graphZoomFit : (delta > 0 ? .graphZoomIn : .graphZoomOut)
            NotificationCenter.default.post(name: name, object: nil)
        } else {
            fontSize = delta == 0 ? 12 : max(8, min(28, fontSize + CGFloat(delta)))
        }
    }

    func step(_ delta: Int) {
        if tab == .hex {
            let next = delta > 0 ? address &+ UInt64(delta) : address &- UInt64(-delta)
            guard (delta > 0) == (next > address) else { return }
            navigate(to: next, in: .hex, record: false)
        } else if tab == .disassembly {
            let lines = graphVisible ? blocks.flatMap(\.instructions).sorted { $0.address < $1.address } : instructions
            guard let index = lines.firstIndex(where: { $0.contains(address) }) else { return }
            if lines.indices.contains(index + delta) { select(lines[index + delta].address) }
            else if !graphVisible && delta > 0 {
                let next = lines[index].address &+ UInt64(max(lines[index].bytes.count / 2, 1))
                if next > address { navigate(to: next, record: false) }
            }
        }
    }

    func run(_ command: String) {
        let input = command.trimmingCharacters(in: .whitespaces)
        guard !input.isEmpty else { return }
        if commandHistory.last != input { commandHistory = Array(commandHistory.suffix(99)) + [input] }
        log("[\(address.r2Address)]> \(input)")
        switch input {
        case "clear": logs.removeAll()
        case "?", "help":
            log("i  iI  iS  ii  ie  is  iz  afl  afi  pdf  pd [count]  px [count]  pdc  pdg  axt  s [address or name]  clear")
        case "s": log(address.r2Address)
        case _ where input.hasPrefix("s "):
            if let seek = destination(for: String(input.dropFirst(2))) {
                navigate(to: seek.address, in: seek.tab)
            } else { log("Unknown name or address.") }
        default:
            Task { [engine, address] in
                do {
                    let result = try await engine.query(input, at: address)
                    guard self.engine === engine else { return }
                    log(String(result.prefix(64_000)) + (result.utf8.count > 64_000 ? "\n… Output truncated." : ""))
                } catch {
                    if self.engine === engine { log(error.localizedDescription) }
                }
            }
        }
    }

    func keyDown(_ event: NSEvent) -> Bool {
        guard dialog == nil, typeDialog == nil, structDialog == nil, !debugLaunchVisible, failure == nil, active, let window = NSApp.keyWindow,
              window == event.window, window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        if let editor = window.firstResponder as? NSTextView, editor.isEditable { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let character = event.charactersIgnoringModifiers?.lowercased()
        if modifiers == .shift {
            if tab == .hex, !registerInspectorFocused, !(window.firstResponder is NSTableView) {
                switch event.keyCode {
                case 123, 124: extendHexSelection(by: event.keyCode == 123 ? -1 : 1); return true
                case 125, 126: extendHexSelection(by: event.keyCode == 125 ? 16 : -16); return true
                default: break
                }
            }
            switch event.keyCode {
            case 122: show(.types); return true
            case 101 where debugger.active: debugger.stop(); return true
            default: break
            }
            switch character {
            case "f": reveal(.functions); focusFilter += 1
            case "s": show(.strings)
            default: return false
            }
            return true
        }
        guard modifiers.isEmpty else { return false }
        if (registerInspectorFocused || window.firstResponder is NSTableView), [36, 51, 76, 117, 123, 124, 125, 126].contains(Int(event.keyCode)) { return false }
        switch event.keyCode {
        case 120: toggleBreakpoint(instructionAddress)
        case 118 where debugger.phase == .paused: runToCursor()
        case 98 where debugger.phase == .paused: debugger.stepInto()
        case 100 where debugger.phase == .paused: debugger.stepOver()
        case 101: startOrResume()
        case 111 where debugger.phase == .running: debugger.pause()
        case 96: perform(.decompile)
        case 48: show(tab == .pseudo ? .disassembly : .pseudo)
        case 49 where tab == .disassembly: perform(.toggleGraph)
        case 53:
            if findVisible { findVisible = false; search = "" }
            else if !history.previous.isEmpty { move(forward: false) }
            else if tab != .disassembly { show(.disassembly) }
            else { return false }
        case 36, 76:
            if tab == .disassembly { follow(address) }
            else if tab == .hex { show(.disassembly) }
            else { return false }
        case 125, 126:
            guard tab == .hex || tab == .disassembly else { return false }
            step((event.keyCode == 125 ? 1 : -1) * (tab == .hex ? 16 : 1))
        case 123, 124:
            guard tab == .hex else { return false }
            step(event.keyCode == 124 ? 1 : -1)
        default:
            switch character {
            case "g": perform(.jump)
            case "x" where tab.isTable && !(tab == .types && selectedTypeMember != nil): return false
            case "x": perform(.xrefs)
            case "n" where tab.isTable && !(tab == .types && selectedTypeMember != nil): return false
            case "n": perform(.rename)
            case "y" where tab == .types && selectedTypeMember == nil: return false
            case "y": perform(.setType)
            case ";": perform(.comment)
            case "+" where graphVisible, "=" where graphVisible: changeZoom(1)
            case "-" where graphVisible: changeZoom(-1)
            default: return false
            }
        }
        return true
    }
}

func copyText(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
}
