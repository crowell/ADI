import SwiftUI

struct TypeDialog: Identifiable {
    var id = UUID()
    var operation: Operation
    var source: String

    enum Operation {
        case add, parse, edit(String), remove(String), function(FunctionInfo)
    }
    var title: String {
        switch operation {
        case .add: "Add type"
        case .parse: "Parse declarations"
        case .edit(let name): "Edit type — \(name)"
        case .remove(let name): "Delete type “\(name)”?"
        case .function(let function): "Set type for \(function.displayName)"
        }
    }
}

extension Notification.Name {
    static let localTypeSaved = Self("ADI.localTypeSaved")
}

@MainActor
extension Workspace {
    func addLocalType() {
        presentTypeDialog(.add, source: "")
    }

    func presentTypeDialog(_ operation: TypeDialog.Operation, source: String) {
        guard active else { return }
        docking.bringMainForward()
        typeDialog = TypeDialog(operation: operation, source: source)
    }

    func applyType(_ dialog: TypeDialog, source: String) async throws {
        guard active, let db = database else { throw CancellationError() }
        let session = engine
        var edits = db.typeEdits ?? TypeEdits()
        var selectName: String?
        switch dialog.operation {
        case .function(let function):
            let result = try await session.updatePrototype(source, at: function.address)
            guard engine === session,
                  let index = info?.functions.firstIndex(where: { $0.address == function.address }) else {
                throw CancellationError()
            }
            info?.functions[index].signature = result.displayed
            edits.signatures[function.address] = result.source
            database?.setVariableNames(result.edits, at: function.address)
            log("Set type at \(function.address.r2Address)  \(result.displayed)")
        case .parse:
            let batch = try LocalDeclaration.parseGroup(source)
            let next = edits.declarations + batch.map(\.source)
            try await session.setLocalTypes(next)
            guard engine === session else { throw CancellationError() }
            edits.declarations = next
            selectName = batch.first?.name
            log("Parsed \(batch.count) local type declarations.")
        default:
            let name: String?
            let declaration: LocalDeclaration?
            switch dialog.operation {
            case .remove(let old): name = old; declaration = nil
            case .edit(let old): name = old; declaration = try LocalDeclaration(source)
            default: name = nil; declaration = try LocalDeclaration(source)
            }
            let next = try edits.updating(declaration, replacing: name)
            try await session.setLocalTypes(next)
            guard engine === session else { throw CancellationError() }
            edits.declarations = next
            selectName = declaration?.name
            if let declaration { log("Saved local type \(declaration.name).") }
            else if let name { log("Deleted local type \(name).") }
        }
        database?.typeEdits = edits
        do { try persistEdits() }
        catch { failure = "The type changed in this session but could not be saved.\n\(error.localizedDescription)" }
        if types != nil || tab == .types {
            let updated = try? await session.types()
            guard engine === session else { throw CancellationError() }
            types = updated
        }
        if case .function(let function) = dialog.operation {
            await refreshFunction(at: function.address)
        } else if structDialog?.isFrame == true || structDialog?.register != nil {
            await refreshStack()
        } else {
            refresh()
        }
        if let selectName {
            search = ""
            NotificationCenter.default.post(name: .localTypeSaved, object: selectName)
        }
    }
}

/// The two forms keep independent drafts. Only valid changes replace the
/// declaration, so looking at a different tab never discards an incomplete edit.
struct TypeDraft: Equatable {
    enum Tab: String, CaseIterable {
        case structure = "Struct", enumeration = "Enum", declaration = "Declaration"
    }

    struct Member: Identifiable, Equatable {
        let id = UUID()
        var type = "uint32_t"
        var name = ""
        var value = ""  // Array length or explicit enum value
    }

    struct Form: Equatable {
        var name = ""
        var union = false
        var byteCount = ""
        var rows: [Member] = []

        /// Read only the canonical, one-member-per-line output of LocalDeclaration.
        static func from(_ parsed: LocalDeclaration) -> Form {
            let lines = parsed.source.split(separator: "\n").dropFirst().dropLast()
            let rows = zip(parsed.members, lines).map { name, line -> Member in
                let parts = line.split(separator: " ")
                if parsed.kind == "enum" {
                    return Member(name: name, value: parts.count == 3 ? String(parts[2].prefix { $0 != "," }) : "")
                }
                let type = parts.dropLast().joined(separator: " ")
                let suffix = parts.last?.dropFirst(name.count).dropLast() ?? ""
                return Member(type: type, name: name, value: String(suffix.dropFirst().dropLast()))
            }
            return Form(name: parsed.name, union: parsed.kind == "union", rows: rows)
        }

        mutating func addMember() {
            if rows.isEmpty && !byteCount.isEmpty {
                rows.append(Member(type: "uint8_t", name: "data", value: byteCount))
                byteCount = ""
            }
            rows.append(Member())
        }

        func declaration(isEnum: Bool) throws -> LocalDeclaration {
            let kind = isEnum ? "enum" : (union ? "union" : "struct")
            guard !name.isEmpty else { throw TypeIssue("Enter a type name.") }
            let fields: [Member]
            if !isEnum && rows.isEmpty {
                guard !byteCount.isEmpty else { throw TypeIssue("Enter a size in bytes or add a member.") }
                fields = [Member(type: "uint8_t", name: "data", value: byteCount)]
            } else {
                fields = rows
            }
            let lines = try fields.enumerated().map { index, field in
                guard !field.name.isEmpty else { throw TypeIssue("Enter a name for member \(index + 1).") }
                if isEnum {
                    return field.name + (field.value.isEmpty ? "" : " = \(field.value)")
                }
                let count = field.value.isEmpty ? "" : "[\(field.value)]"
                return "\(field.type) \(field.name)\(count);"
            }
            let body = lines.joined(separator: isEnum ? ", " : " ")
            let result = try LocalDeclaration("\(kind) \(name) { \(body) };")
            guard result.name == name, result.kind == kind, result.members == fields.map(\.name) else {
                throw TypeIssue("Enter one C identifier in each name field.")
            }
            return result
        }
    }

    var source = ""
    private(set) var tab = Tab.declaration
    private var structure = Form()
    private var enumeration = Form(rows: [Member()])
    private var lastSource = ""
    private var changed = false

    var form: Form {
        get { tab == .enumeration ? enumeration : structure }
        set {
            if tab == .enumeration { enumeration = newValue }
            else { structure = newValue }
            changed = true
        }
    }

    func submission() throws -> String {
        if tab == .declaration { return source }
        return try form.declaration(isEnum: tab == .enumeration).source
    }

    mutating func select(_ next: Tab) {
        guard tab != next else { return }
        if tab == .declaration {
            if source != lastSource, let parsed = try? LocalDeclaration(source) {
                switch parsed.kind {
                case "struct", "union": structure = .from(parsed)
                case "enum": enumeration = .from(parsed)
                default: break
                }
            }
        } else if changed, let text = try? submission() {
            source = text
        }
        lastSource = source
        changed = false
        tab = next
    }
}

struct TypeEditor: View {
    @Bindable var model: Workspace
    let dialog: TypeDialog
    var startInStruct = false
    var onFinish: ((String?) -> Void)? = nil
    @State private var draft = TypeDraft()
    @State private var catalog = StructLayout.Catalog()
    @State private var error = ""
    @State private var saving = false
    @State private var resolving = false
    @FocusState private var focused: Bool

    private var text: String { draft.source }
    private var usesTabs: Bool {
        switch dialog.operation {
        case .add, .edit: true
        default: false
        }
    }

    private var isFunction: Bool {
        if case .function = dialog.operation { return true }
        return false
    }
    private var removing: Bool {
        if case .remove = dialog.operation { return true }
        return false
    }
    private var summary: String {
        if case .parse = dialog.operation {
            return "Separate declarations with semicolons. Types are applied together in dependency order."
        }
        if text.isEmpty { return "Enter one C declaration or start with a template." }
        if isFunction, let function = try? FunctionDeclaration(text) {
            return "\(function.returnType)   ·   \(function.arguments.count) parameters"
        }
        if let type = try? LocalDeclaration(text) {
            let count = type.members.count
            return "\(type.kind.capitalized)   ·   \(type.name)" + (count == 0 ? "" : "   ·   \(count) members")
        }
        return isFunction ? "Include a return type and a name for each argument." : "Use one named field per line. Fixed-size arrays and pointers are supported."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(dialog.title).font(.headline).lineLimit(2)
            if removing {
                Text("This removes the definition from the current analysis database.")
                ScrollView { Text(verbatim: dialog.source).font(.custom("Menlo", size: 12)).frame(maxWidth: .infinity, alignment: .leading) }
                    .padding(7).frame(height: 130).background(Color.workSurface).border(.quaternary)
            } else {
                if usesTabs {
                    Picker("Type editor", selection: Binding(get: { draft.tab }, set: { draft.select($0) })) {
                        ForEach(TypeDraft.Tab.allCases, id: \.self) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }.pickerStyle(.segmented).labelsHidden()
                }
                Group {
                    if draft.tab == .declaration {
                        declarationEditor
                    } else {
                        TypeMemberEditor(form: $draft.form, isEnum: draft.tab == .enumeration, catalog: catalog)
                            .id(draft.tab)
                    }
                }.frame(height: usesTabs ? 348 : nil)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if saving || resolving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { finish(nil) }.keyboardShortcut(.cancelAction)
                Button(removing ? "Delete" : "OK", role: removing ? .destructive : nil, action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(resolving || (!removing && (draft.tab == .declaration ? text.isEmpty : draft.form.name.isEmpty)))
            }
        }
        .padding(18).frame(width: removing ? 445 : (usesTabs ? 750 : 585))
        .disabled(saving).interactiveDismissDisabled(saving)
        .task(id: dialog.id) {
            draft.source = dialog.source
            if case .function(let function) = dialog.operation, (try? FunctionDeclaration(dialog.source)) == nil {
                resolving = true
                let source = await model.engine.prototypeSource(for: function)
                guard !Task.isCancelled else { return }
                draft.source = source
                resolving = false
                focused = true
            }
            guard usesTabs else { return }
            catalog = StructLayout.Catalog(bits: model.bits, format: model.info?.format ?? "Mach-O",
                                           arch: model.info?.arch ?? "arm64", types: model.types ?? [],
                                           declarations: model.database?.typeEdits?.declarations ?? [])
            let kind = try? LocalDeclaration(dialog.source).kind
            if startInStruct || kind == "struct" || kind == "union" { draft.select(.structure) }
        }
        .onChange(of: draft) { _, _ in error = "" }
    }

    private var declarationEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if case .function(let function) = dialog.operation {
                    Text(function.address.padded(model.bits)).font(.custom("Menlo", size: 12))
                    Text("C function prototype")
                } else if case .parse = dialog.operation {
                    Text("Paste C structures, unions, enumerations and typedefs")
                } else {
                    Text("C declaration")
                    Spacer()
                    Menu("Template") {
                        Button("Structure") { insert("struct NewType {\n    uint32_t count;\n    char name[32];\n};") }
                        Button("Union") { insert("union NewValue {\n    uint32_t bits;\n    float value;\n};") }
                        Button("Enumeration") { insert("enum State {\n    Idle = 0,\n    Running = 1,\n    Finished = 2\n};") }
                        Button("Typedef") { insert("typedef uint32_t Identifier;") }
                    }.fixedSize()
                }
            }.font(.callout)
            TextEditor(text: $draft.source)
                .font(.custom("Menlo", size: 13)).padding(6).focused($focused)
                .frame(height: isFunction ? 100 : (usesTabs ? 280 : 225))
                .background(Color.workSurface).border(Color.workspaceLine)
                .accessibilityLabel(isFunction ? "Function prototype" : "C declaration")
                .disabled(resolving)
                .onAppear { focused = true }
            Text(summary).foregroundStyle(.secondary).font(.callout)
        }
    }

    private func insert(_ declaration: String) {
        draft.source = declaration
        focused = true
    }

    private func finish(_ savedName: String?) {
        if let onFinish { onFinish(savedName) }
        else if model.typeDialog?.id == dialog.id { model.typeDialog = nil }
    }

    private func submit() {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                let source = try draft.submission()
                try await model.applyType(dialog, source: source)
                finish(try? LocalDeclaration(source).name)
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct TypeMemberEditor: View {
    @Binding var form: TypeDraft.Form
    let isEnum: Bool
    let catalog: StructLayout.Catalog
    private enum Field: Hashable { case typeName, member(UUID), count(UUID) }
    @FocusState private var focus: Field?

    var body: some View {
        let layout = isEnum ? nil : StructLayout(form, catalog: catalog)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("Name")
                TextField("Type name", text: $form.name).focused($focus, equals: .typeName)
                if !isEnum {
                    Toggle("Union", isOn: $form.union).toggleStyle(.checkbox)
                }
            }
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    if !isEnum {
                        column("Offset", width: 76)
                        column("Type")
                    }
                    column("Name")
                    column(isEnum ? "Value" : "Count", width: isEnum ? 160 : 70)
                    if !isEnum { column("Bytes", width: 60) }
                    Spacer().frame(width: 102)
                }
                .font(.callout).padding(.horizontal, 8).frame(height: 24).background(Color.chrome)
                Divider()
                if form.rows.isEmpty && !isEnum {
                    byteSize
                } else {
                    rows(layout)
                }
            }
            .background(Color.workSurface).border(Color.workspaceLine)
            HStack {
                Button {
                    form.addMember()
                    if let id = form.rows.last?.id { focus = .member(id) }
                } label: {
                    Label(isEnum ? "Add constant" : "Add member", systemImage: "plus")
                }
                .keyboardShortcut("i", modifiers: .control)
                .help("Append a field (⌃I)")
                Spacer()
                feedback(layout)
            }
        }
        .textFieldStyle(.squareBorder)
        .onAppear { focus = .typeName }
    }

    private var byteSize: some View {
        VStack(spacing: 9) {
            HStack {
                Text(form.union ? "Union size" : "Structure size")
                TextField("Size", text: $form.byteCount).frame(width: 100)
                Text("bytes")
            }
            Text("Enter a size for a byte array, or add named members.")
                .font(.callout).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func feedback(_ layout: StructLayout?) -> some View {
        Group {
            if let layout {
                if form.rows.isEmpty {
                    if !form.byteCount.isEmpty { Text("Creates uint8_t data[\(form.byteCount)]") }
                } else if let id = form.rows.first(where: { layout.fields[$0.id]?.problem != nil })?.id,
                          let problem = layout.fields[id]?.problem {
                    Button {
                        focus = .member(id)
                    } label: {
                        Label(problem, systemImage: "exclamationmark.triangle").lineLimit(1).foregroundStyle(.red)
                    }.buttonStyle(.plain)
                } else if let size = layout.size, let alignment = layout.alignment, let padding = layout.padding {
                    Text("C layout preview   ·   \(size) bytes   ·   Alignment \(alignment)   ·   \(padding) bytes padding")
                        .monospacedDigit().help("Natural C alignment. Check the saved radare2 offsets in Local Types.")
                } else {
                    Text("Size unknown. Check member types and array counts.")
                }
            } else {
                Text("Use decimal, hex, or a blank value for auto-increment.")
            }
        }.font(.callout).foregroundStyle(.secondary)
    }

    private func column(_ title: String, width: CGFloat? = nil) -> some View {
        Text(title).frame(width: width, alignment: .leading)
            .frame(maxWidth: width ?? .infinity, alignment: .leading)
    }

    private func rows(_ layout: StructLayout?) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(spacing: 5) {
                    ForEach($form.rows) { $row in
                        member($row, field: layout?.fields[row.id]).id(row.id)
                    }
                }.padding(8).font(.custom("Menlo", size: 12))
            }
            .onChange(of: focus) { _, next in
                switch next {
                case .member(let id), .count(let id): scroll.scrollTo(id)
                default: break
                }
            }
        }
    }

    private func member(_ binding: Binding<TypeDraft.Member>, field: StructLayout.Field?) -> some View {
        let id = binding.wrappedValue.id
        let padding = field?.padding ?? 0
        return HStack(spacing: 6) {
            if !isEnum {
                Text(field?.offset.map { "+0x" + String($0, radix: 16, uppercase: true) } ?? "—")
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 76, alignment: .leading)
                    .help(padding == 0 ? "Byte offset" : "\(padding) alignment bytes before this field")
                HStack(spacing: 1) {
                    TextField("C type", text: binding.type).accessibilityLabel("Member type")
                    typeMenu(binding.type)
                }.frame(maxWidth: .infinity)
            }
            TextField(isEnum ? "Constant" : "Member", text: binding.name)
                .focused($focus, equals: .member(id)).frame(maxWidth: .infinity)
            TextField(isEnum ? "Auto" : "—", text: binding.value)
                .focused($focus, equals: .count(id))
                .accessibilityLabel(isEnum ? "Value" : "Array length")
                .help(isEnum ? "Optional constant value" : "Optional number of array elements")
                .frame(width: isEnum ? 160 : 70)
            if !isEnum {
                Text(field?.size.map(String.init) ?? "—")
                    .frame(width: 60, alignment: .leading).foregroundStyle(.secondary)
            }
            controls(id)
        }
        .lineLimit(1)
        .background(field?.problem == nil ? Color.clear : Color.red.opacity(0.08))
    }

    private func typeMenu(_ type: Binding<String>) -> some View {
        Menu {
            ForEach(["uint8_t", "uint16_t", "uint32_t", "uint64_t", "int8_t", "int16_t", "int32_t",
                     "int64_t", "float", "double", "char", "char *", "void *", "size_t"], id: \.self) { item in
                Button(item) { type.wrappedValue = item }
            }
            if !catalog.choices.isEmpty {
                Menu("Named types") {
                    ForEach(catalog.choices, id: \.self) { item in Button(item) { type.wrappedValue = item } }
                }
            }
            Divider()
            Button("Make pointer") { type.wrappedValue += " *" }
            if type.wrappedValue.hasSuffix("*") {
                Button("Remove pointer") {
                    type.wrappedValue = String(type.wrappedValue.dropLast()).trimmingCharacters(in: .whitespaces)
                }
            }
        } label: {
            Image(systemName: "chevron.down")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 18)
        .accessibilityLabel("Choose type").help("Choose a type or change pointer depth")
    }

    private func controls(_ id: UUID) -> some View {
        HStack(spacing: 7) {
            Button { move(id, by: -1) } label: { Image(systemName: "chevron.up") }
                .disabled(id == form.rows.first?.id).help("Move up").accessibilityLabel("Move up")
            Button { move(id, by: 1) } label: { Image(systemName: "chevron.down") }
                .disabled(id == form.rows.last?.id).help("Move down").accessibilityLabel("Move down")
            Menu {
                Button("Insert above") { insert(before: id) }
                Button("Duplicate") { duplicate(id) }
                if !isEnum && !form.union {
                    Button("Insert padding above") { insert(before: id, padding: true) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 18)
            .accessibilityLabel("Member actions").help("Insert or duplicate a member")
            Button { form.rows.removeAll { $0.id == id } } label: { Image(systemName: "minus.circle") }
                .help("Remove").accessibilityLabel("Remove")
        }.buttonStyle(.borderless).frame(width: 102)
    }

    private func unique(_ base: String) -> String {
        let names = Set(form.rows.map(\.name))
        var suffix = 1
        while names.contains(base + String(suffix)) { suffix += 1 }
        return base + String(suffix)
    }

    private func insert(before id: UUID, padding: Bool = false) {
        guard let index = form.rows.firstIndex(where: { $0.id == id }) else { return }
        let row = padding ? TypeDraft.Member(type: "uint8_t", name: unique("padding_"), value: "1") : TypeDraft.Member()
        form.rows.insert(row, at: index)
        focus = padding ? .count(row.id) : .member(row.id)
    }

    private func duplicate(_ id: UUID) {
        guard let index = form.rows.firstIndex(where: { $0.id == id }) else { return }
        let old = form.rows[index]
        let copy = TypeDraft.Member(type: old.type, name: unique(old.name + "_"), value: isEnum ? "" : old.value)
        form.rows.insert(copy, at: index + 1)
        focus = .member(copy.id)
    }

    private func move(_ id: UUID, by offset: Int) {
        guard let index = form.rows.firstIndex(where: { $0.id == id }),
              form.rows.indices.contains(index + offset) else { return }
        form.rows.swapAt(index, index + offset)
        focus = .member(id)
    }
}
