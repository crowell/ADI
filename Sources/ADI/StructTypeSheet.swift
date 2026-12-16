import SwiftUI

struct StructTypeDialog: Identifiable {
    let id = UUID()
    let function: FunctionInfo
    let variable: String?
    let creating: Bool
    var isFrame = false
    var register: RegisterSelection?
}

@MainActor
extension Workspace {
    func showStructTypes(variable: String?, creating: Bool = false) {
        guard active, canEditPseudocode, let function else { return }
        if decompiler == .kuna, let variable, pseudoReferences[variable]?.isEmpty != false { return }
        docking.bringMainForward()
        structDialog = StructTypeDialog(function: function, variable: variable, creating: creating)
    }

    func setStructure(_ type: String, on target: TypeTarget, in function: FunctionInfo) async throws {
        guard let current = info?.functions.first(where: { $0.address == function.address }), active else {
            throw CancellationError()
        }
        let session = engine
        if target.kuna != nil {
            try await updateKunaType(type, on: target, in: current)
            return
        }
        if target.frameEdit != nil {
            try await updateFrameType(type, on: target, in: current)
            return
        }
        switch target.storage {
        case .frame:
            try await updateFrameType(type, on: target, in: current)
        case .parameter, .result:
            let declaration = try await session.functionDeclaration(at: current.address)
            guard session === engine else { throw CancellationError() }
            let index: Int?
            if case .parameter(let i) = target.storage { index = i } else { index = nil }
            let source = try declaration.changingType(type, parameter: index)
            try await applyType(TypeDialog(operation: .function(current), source: source), source: source)
        case .stack(let delta):
            let edit = StackTypeEdit(function: current.address, name: target.sourceName, offset: delta, type: type)
            try await session.setStackType(edit)
            guard session === engine else { throw CancellationError() }
            var edits = database?.typeEdits ?? TypeEdits()
            var locals = edits.stackTypes ?? []
            locals.removeAll { $0.matches(edit) }
            locals.append(database?.originalStackType(edit) ?? edit)
            edits.stackTypes = locals
            database?.typeEdits = edits
            do { try await persistEdits() }
            catch { failure = "Could not save the stack variable type.\n\(error.localizedDescription)" }
            log("Set \(current.displayName) · \(target.name) to \(type).")
            await refreshAfterVariableType()
        case .temporary:
            try await updateTemporary(target, type: type, in: current)
        }
    }

    func updateKunaType(_ type: String?, on target: TypeTarget, in function: FunctionInfo) async throws {
        guard active, database != nil, decompiler == .kuna, target.kuna != nil else {
            throw TypeIssue("Select a Kuna variable before changing its type.")
        }
        let session = engine
        let result = try await session.setKunaType(type, on: target, at: function.address)
        guard session === engine else { throw CancellationError() }
        database?.setKunaEdits(result.edits, at: function.address)
        do { try await persistEdits() }
        catch { failure = "Could not save the Kuna variable type.\n\(error.localizedDescription)" }
        log("Set \(function.displayName) · \(result.name) to \(type ?? "its inferred type").")
        refreshVariable(target.name, as: result.name, code: result.code, at: function.address, using: .kuna)
    }

    func resetFrameType(_ target: TypeTarget, in function: FunctionInfo) async throws {
        try await updateFrameType(nil, on: target, in: function)
    }

    private func updateFrameType(_ type: String?, on target: TypeTarget, in function: FunctionInfo) async throws {
        let slot: StackNameEdit.Slot
        let name: String
        if case .frame(let location) = target.storage {
            slot = location
            name = target.name
        } else if let edit = target.frameEdit {
            slot = edit.slot
            name = edit.name
        } else { throw TypeIssue("Select a stack variable in ADI View.") }
        guard active, database != nil, slot.function == function.address else { throw CancellationError() }
        let session = engine
        let edit = try await session.setFrameType(type, at: slot, named: name)
        guard engine === session else { throw CancellationError() }
        database?.recordFrameType(edit, at: slot)
        do { try await persistEdits() }
        catch { failure = "Could not save the stack variable type.\n\(error.localizedDescription)" }
        log("Set \(function.displayName) · \(name) [\(slot.location)] to \(edit?.type ?? "its inferred type").")
        await refreshStack()
    }

    func resetTemporary(_ target: TypeTarget, in function: FunctionInfo) async throws {
        try await updateTemporary(target, type: nil, in: function)
    }

    private func updateTemporary(_ target: TypeTarget, type: String?, in function: FunctionInfo) async throws {
        guard let binding = target.binding, active, let db = database else {
            throw TypeIssue("Reopen the decompiler and select this variable again.")
        }
        let session = engine
        var edits = db.typeEdits ?? TypeEdits()
        var locals = edits.temporaryTypes ?? []
        locals.removeAll { $0.function == function.address && $0.binding == binding }
        if let type {
            let edit = TemporaryTypeEdit(function: function.address, name: target.sourceName, binding: binding, type: type)
            try await session.setTemporaryType(edit)
            locals.append(edit)
        } else {
            try await session.clearTemporaryType(binding, at: function.address)
        }
        guard session === engine else { throw CancellationError() }
        edits.temporaryTypes = locals.isEmpty ? nil : locals
        database?.typeEdits = edits
        do { try await persistEdits() }
        catch { failure = "Could not save the temporary type.\n\(error.localizedDescription)" }
        log("Set \(function.displayName) · \(target.name) to \(type ?? "its inferred type").")
        await refreshAfterVariableType()
    }

    private func refreshAfterVariableType() async {
        if structDialog?.register != nil { await refreshStack() }
        else { refresh() }
    }
}

/// Keep the assignment open while editing definitions. This allows users to
/// inspect member layouts and create a new type without leaving pseudocode.
struct StructTypeSheet: View {
    @Bindable var model: Workspace
    let dialog: StructTypeDialog
    @State private var editor: TypeDialog?
    @State private var targets = [TypeTarget]()
    @State private var variable = ""
    @State private var selection: String?
    @State private var filter = ""
    @State private var depth = 1
    @State private var constant = false
    @State private var customType: String?
    @State private var loading = true
    @State private var saving = false
    @State private var error = ""

    private var target: TypeTarget? { targets.first { $0.name == variable } }
    private var usesKuna: Bool { model.decompiler == .kuna && !dialog.isFrame && dialog.register == nil }
    private var locals: Set<String> { model.database?.typeEdits?.localNames ?? [] }

    /// Include typedefs such as Counts that name an anonymous DWARF structure.
    static func structures(in types: [TypeInfo], locals: Set<String>) -> [TypeInfo] {
        var rows = types.filter { $0.kind == "Struct" || $0.kind == "Union" }
        let definitions = Dictionary(rows.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        for item in types where item.kind == "Typedef" && definitions[item.name] == nil {
            let words = item.declaration.dropLast().split(separator: " ")
            guard let base = words.dropLast().last, var copy = definitions[String(base)] else { continue }
            copy.declaration = copy.declaration.replacingOccurrences(of: "\\b\(NSRegularExpression.escapedPattern(for: copy.name))\\b",
                                                                      with: item.name, options: .regularExpression)
            copy.name = item.name
            rows.append(copy)
        }
        return rows.sorted {
            let left = locals.contains($0.name), right = locals.contains($1.name)
            return left == right ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : left
        }
    }

    private var definitions: [TypeInfo] { Self.structures(in: model.types ?? [], locals: locals) }

    var body: some View {
        let rows = definitions
        let visible = rows.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) }
        let current = visible.first { $0.name == selection }
        let proposed = proposedType(current)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if let register = dialog.register {
                    Text("Set struct type for \(register.name) at \(register.address.r2Address)").font(.headline)
                } else {
                    Text(usesKuna ? "Set type" : "Set struct type").font(.headline)
                }
                Spacer()
                Text(dialog.function.displayName).font(.system(.body, design: .monospaced)).foregroundStyle(.secondary)
            }
            if loading {
                ProgressView(dialog.isFrame ? "Reading stack frame…" : "Reading decompiler variables…")
                    .frame(maxWidth: .infinity, minHeight: 280)
            } else if dialog.register == nil || target != nil {
                HStack {
                    if dialog.isFrame || dialog.register != nil {
                        Text("Apply to")
                        Text(target?.description ?? dialog.variable ?? "").font(.system(.body, design: .monospaced))
                            .lineLimit(1).truncationMode(.middle)
                    } else {
                        Picker("Apply to", selection: $variable) {
                            ForEach(targets) { item in Text(item.description).tag(item.name) }
                        }.frame(width: 360)
                    }
                    Spacer()
                    if let target { Text(target.type).font(.custom("Menlo", size: 12)).lineLimit(1).foregroundStyle(.secondary) }
                }
                if let target, usesKuna || dialog.isFrame || dialog.register != nil || target.frameEdit != nil || target.storage == .temporary {
                    HStack {
                        if usesKuna {
                            Text("C type")
                            TextField("e.g. unsigned int or WordStats *", text: Binding(
                                get: { proposed }, set: { customType = $0 }
                            ))
                            .font(.system(.body, design: .monospaced))
                            .accessibilityLabel("C type")
                            .help("Enter a C type or choose a struct or union below.")
                        } else {
                            Text(scopeDescription(target))
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if target.hasOverride {
                            Button("Use inferred type") { submit(nil, target) }
                        }
                    }
                }
                HStack {
                    TextField("Filter structs and unions", text: $filter).textFieldStyle(.roundedBorder).frame(width: 236)
                    Spacer()
                    Button("New struct…") { create() }.keyboardShortcut("i", modifiers: .control)
                    Button(locals.contains(selection ?? "") ? "Edit…" : "Duplicate…") {
                        if let current { edit(current) }
                    }.keyboardShortcut("e", modifiers: .control).disabled(current == nil)
                }
                HStack(spacing: 0) {
                    List(visible, id: \.name, selection: $selection) { row in
                        HStack {
                            Image(systemName: row.kind == "Struct" ? "list.bullet.rectangle" : "square.on.square")
                                .foregroundStyle(.secondary)
                            Text(row.name).lineLimit(1)
                            Spacer()
                            if let size = row.size { Text("\(size) B").foregroundStyle(.secondary).font(.caption) }
                        }.tag(row.name)
                    }.listStyle(.inset).frame(width: 236)
                    Divider()
                    ScrollView([.horizontal, .vertical]) {
                        if let current {
                            Text(verbatim: current.declaration).font(.custom("Menlo", size: 12))
                                .textSelection(.enabled).fixedSize().padding(10)
                        } else {
                            Text(rows.isEmpty ? "Create a struct to get started." : "Select a type to preview its fields.")
                                .foregroundStyle(.secondary).padding(12)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }.frame(height: 225).background(Color.workSurface).border(Color.workspaceLine)
                HStack(spacing: 14) {
                    Picker("Use as", selection: $depth) {
                        Text("Value").tag(0)
                        Text("Pointer *").tag(1)
                        Text("Pointer **").tag(2)
                    }.pickerStyle(.segmented).frame(width: 350)
                    Toggle("const", isOn: $constant)
                    Spacer()
                    if !usesKuna, let current {
                        Text(typeName(current)).font(.custom("Menlo", size: 12)).lineLimit(1).truncationMode(.middle)
                    }
                }.disabled(usesKuna && current == nil)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { model.structDialog = nil }.keyboardShortcut(.cancelAction)
                Button("Apply") {
                    if let target { submit(proposed, target) }
                }.keyboardShortcut(.defaultAction)
                    .disabled(loading || proposed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || target == nil)
            }
        }.padding(18).frame(width: 710)
        .disabled(saving).interactiveDismissDisabled(saving)
        .task { await load() }
        .onChange(of: variable) { _, _ in chooseDefaults() }
        .onChange(of: selection) { _, _ in customType = nil }
        .onChange(of: depth) { _, _ in customType = nil }
        .onChange(of: constant) { _, _ in customType = nil }
        .sheet(item: $editor) { operation in
            TypeEditor(model: model, dialog: operation, startInStruct: true) { name in
                editor = nil
                if let name {
                    customType = nil
                    filter = ""
                    selection = name
                    error = definitions.contains { $0.name == name } ? "" : "Choose a struct or union to apply."
                }
            }
        }
    }

    private func load() async {
        let session = model.engine
        defer { loading = false }
        do {
            if model.types == nil {
                let loaded = try await session.types()
                guard session === model.engine, !Task.isCancelled else { return }
                model.types = loaded
            }
            if dialog.isFrame || dialog.register != nil {
                let item: TypeTarget
                if let register = dialog.register {
                    item = try await session.registerTypeTarget(at: dialog.function.address, selection: register)
                } else {
                    guard let name = dialog.variable else { throw TypeIssue("Select a stack variable.") }
                    item = try await session.frameTypeTarget(at: dialog.function.address, named: name)
                }
                guard session === model.engine, !Task.isCancelled else { return }
                targets = [item]
                variable = item.name
                chooseDefaults()
                return
            }
            let items: [TypeTarget]
            if usesKuna {
                items = try await session.kunaTargets(at: dialog.function.address)
            } else {
                items = try await session.typeTargets(at: dialog.function.address)
            }
            guard session === model.engine, !Task.isCancelled else { return }
            if let name = dialog.variable, !items.contains(where: { $0.name == name }) {
                guard !usesKuna else { throw TypeIssue("Kuna could not identify \(name). Select a declared variable or argument.") }
                targets = items + [TypeTarget(name: name, type: "Unknown", storage: .temporary)]
            } else {
                targets = items
            }
            variable = dialog.variable ?? targets.first?.name ?? ""
            if targets.isEmpty {
                error = usesKuna ? "Kuna found no editable variables or arguments." : "No typed variables available. Set the function prototype first."
            }
            chooseDefaults()
            if dialog.creating { create() }
        } catch { self.error = error.localizedDescription }
    }

    private func scopeDescription(_ target: TypeTarget) -> String {
        if let register = dialog.register {
            return "Applies to \(target.name) in pseudocode. Other values stored in \(register.name) keep their types."
        }
        if dialog.isFrame {
            if let name = target.decompilerName { return "Also applies to \(name) in pseudocode." }
            return "No matching C local. Pseudocode will show a stack frame comment."
        }
        if let edit = target.frameEdit { return "Also applies to \(edit.name) in ADI View." }
        return "Applies to this variable in \(dialog.function.displayName)."
    }

    private func chooseDefaults() {
        guard let target else { return }
        customType = nil
        let base = target.type.split { $0.isWhitespace || $0 == "*" }.last.map(String.init) ?? ""
        let rows = definitions
        let match = rows.first { $0.name == base }
        selection = match?.name ?? (usesKuna ? nil : rows.first(where: { locals.contains($0.name) })?.name)
        depth = min(2, target.type.filter { $0 == "*" }.count)
        if depth == 0 && match == nil && !dialog.isFrame {
            if case .stack = target.storage, dialog.register == nil { depth = 0 } else { depth = 1 }
        }
        constant = target.type.hasPrefix("const ")
        filter = ""
        error = ""
    }

    private func typeName(_ entry: TypeInfo) -> String {
        (constant ? "const " : "") + entry.name + (depth == 0 ? "" : " " + String(repeating: "*", count: depth))
    }

    private func proposedType(_ entry: TypeInfo?) -> String {
        if usesKuna, let customType { return customType }
        if let entry { return typeName(entry) }
        return usesKuna ? target?.type ?? "" : ""
    }

    private func create() { editor = TypeDialog(operation: .add, source: "") }

    private func edit(_ entry: TypeInfo) {
        if let source = model.database?.typeEdits?.declarations.first(where: { (try? LocalDeclaration($0).name) == entry.name }) {
            editor = TypeDialog(operation: .edit(entry.name), source: source)
        } else {
            let copy = entry.declaration.replacingOccurrences(of: "\\b\(NSRegularExpression.escapedPattern(for: entry.name))\\b",
                                                               with: entry.name + "_copy", options: .regularExpression)
            editor = TypeDialog(operation: .add, source: copy)
        }
    }

    private func submit(_ type: String?, _ target: TypeTarget) {
        saving = true
        Task {
            defer { saving = false }
            do {
                if let register = dialog.register {
                    // Editing a type in the nested editor can change the decompilation.
                    let live = try await model.engine.registerTypeTarget(at: dialog.function.address, selection: register)
                    guard model.structDialog?.id == dialog.id, live.storage == target.storage,
                          live.sourceName == target.sourceName, live.binding == target.binding else {
                        throw TypeIssue("The variable changed. Select the register again.")
                    }
                }
                if usesKuna {
                    let assignment = try type.map(CType.clean)
                    try await model.updateKunaType(assignment, on: target, in: dialog.function)
                } else if let type {
                    try await model.setStructure(type, on: target, in: dialog.function)
                } else if dialog.isFrame || target.frameEdit != nil {
                    try await model.resetFrameType(target, in: dialog.function)
                } else {
                    try await model.resetTemporary(target, in: dialog.function)
                }
                if model.structDialog?.id == dialog.id { model.structDialog = nil }
            } catch { self.error = error.localizedDescription }
        }
    }
}
