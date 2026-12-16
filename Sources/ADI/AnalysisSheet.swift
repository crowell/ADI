import SwiftUI

struct AnalysisSheet: View {
    @Bindable var model: Workspace
    let kind: Dialog
    @State private var value = ""
    @State private var stringLiteral = ""
    @State private var error = ""
    @State private var busy = false
    @State private var memberTypeLoaded = false
    @State private var references: [SymbolRow]?
    @State private var selected: Int?
    @FocusState private var focused: Bool

    @State private var results = MemberResults()
    @State private var filter = AccessFilter.all

    init(model: Workspace, kind: Dialog) {
        self.model = model
        self.kind = kind
        // Have the name in the field before the sheet acquires keyboard focus.
        switch kind {
        case .rename: _value = State(initialValue: model.info?.function(at: model.dialogAddress)?.name ?? "")
        case .renameVariable(let name), .renameStack(let name): _value = State(initialValue: name)
        case .renameMember(let key): _value = State(initialValue: key.name)
        default: break
        }
    }

    private var member: MemberKey? {
        if case .memberReferences(let key) = kind { return key }
        return nil
    }

    private var isReferenceList: Bool { kind == .references || kind == .variableReferences || member != nil }
    private var canSubmit: Bool {
        guard !busy else { return false }
        if case .setMemberType = kind {
            return memberTypeLoaded && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !isReferenceList || selected != nil
    }
    private var sheetWidth: CGFloat {
        if member != nil { return 920 }
        return kind == .variableReferences ? 790 : (kind == .references ? 710 : 480)
    }

    private var title: String {
        switch kind {
        case .jump: "Jump to address"
        case .rename: "Rename function"
        case .renameVariable: "Rename variable"
        case .renameStack: "Rename stack variable"
        case .renameMember: "Rename member"
        case .setMemberType: "Set member type"
        case .renameString: "Rename string label"
        case .comment: "Enter comment"
        case .references: model.referenceOperand?.referenceTitle ?? "Cross references to \(model.dialogAddress.r2Address)"
        case .variableReferences: "Cross references to \(model.variableReferences.first?.name ?? model.selectedVariable ?? "variable")"
        case .memberReferences(let key): "Cross references to \(key.qualifiedName)"
        case .shortcuts: "Keyboard shortcuts"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            switch kind {
            case .references:
                if let operand = model.referenceOperand {
                    if let target = operand.target {
                        HStack {
                            Text(target.r2Address)
                            if operand.text.first != "\"", let string = model.strings?.first(where: { $0.address == target }) {
                                Text(CodeStyle.quotedLiteral(string.name, limit: 64)).lineLimit(1)
                            }
                        }.font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
                    } else {
                        Text("Matching instructions in " + (model.function?.displayName ?? "this listing"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                referenceList
            case .variableReferences, .memberReferences: occurrenceList
            case .setMemberType(let key): memberTypeEntry(key)
            case .shortcuts: shortcuts
            default: entry
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                if kind != .shortcuts {
                    Button("Cancel") { model.dialog = nil }.keyboardShortcut(.cancelAction).disabled(busy)
                }
                Button(isReferenceList || kind == .jump ? "Jump" : "OK", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
        }
        .padding(20).frame(width: sheetWidth)
        .interactiveDismissDisabled(busy)
        .onAppear {
            switch kind {
            case .setMemberType: return // Focus after loading the current declaration.
            case .renameString:
                if let string = model.strings?.first(where: { $0.address == model.dialogAddress }) {
                    value = string.label ?? ""
                    stringLiteral = CodeStyle.quotedLiteral(string.name, limit: 120)
                }
            case .comment: value = model.database?.comments[model.dialogAddress] ?? ""
            case .variableReferences:
                if let function = model.function {
                    results.hits = PseudocodeHit.rows(in: function, lines: model.pseudocode.components(separatedBy: "\n"),
                                                      references: model.variableReferences)
                    selected = results.hits.indices.first
                }
            default: break
            }
            focused = true
        }
    }

    private func memberTypeEntry(_ key: MemberKey) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: key.qualifiedName)
                .font(.system(.body, design: .monospaced))
                .lineLimit(2).truncationMode(.middle).help(key.qualifiedName)
            HStack {
                Text("C type")
                TextField("e.g. unsigned int, char * or char[16]", text: $value)
                    .font(.system(.body, design: .monospaced)).accessibilityLabel("C type")
                    .focused($focused).disabled(!memberTypeLoaded || busy)
                    .onChange(of: value) { _, _ in error = "" }
                    .onSubmit(submit)
                if busy || (!memberTypeLoaded && error.isEmpty) { ProgressView().controlSize(.small) }
            }
            Text("Changes the field in Local Types and every function that uses it. Enter only the type, without the field name.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .task(id: key) {
            let session = model.engine
            do {
                let type = try await session.memberType(for: key)
                guard !Task.isCancelled, session === model.engine else { return }
                value = type
                memberTypeLoaded = true
                focused = true
            } catch {
                guard !Task.isCancelled, session === model.engine else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func jumpMatches(_ info: BinaryInfo) -> [SymbolRow] {
        let functions = info.functions.lazy.filter { f in
            value.isEmpty || f.name.localizedCaseInsensitiveContains(value) || f.address.hex.localizedCaseInsensitiveContains(value)
        }.prefix(8).map { SymbolRow(address: $0.address, name: $0.displayName, detail: "") }
        guard !value.isEmpty, let strings = model.strings else { return Array(functions) }
        let labels = strings.lazy.filter { $0.label?.localizedCaseInsensitiveContains(value) == true }.prefix(8)
        return Array((Array(labels) + functions).prefix(8))
    }

    @ViewBuilder var entry: some View {
        if kind == .jump {
            TextField("Address or name", text: $value).focused($focused).onSubmit(submit)
            Text("Hex address, function, string label, symbol, segment, or relative offset (e.g. +10).")
                .font(.callout).foregroundStyle(.secondary)
            if let info = model.info {
                let matches = jumpMatches(info)
                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(matches.indices, id: \.self) { index in
                            let match = matches[index]
                            Button {
                                value = match.label ?? match.address.r2Address
                                submit()
                            } label: {
                                HStack {
                                    Text(match.label ?? match.name).lineLimit(1)
                                    if match.label != nil {
                                        Text(CodeStyle.quotedLiteral(match.name, limit: 32))
                                            .lineLimit(1).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(match.address.padded(info.bits)).font(.custom("Menlo", size: 11)).foregroundStyle(.secondary)
                                }.padding(4).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }.frame(height: 156).background(Color.workSurface).border(.quaternary)
            }
        } else if case .renameMember(let key) = kind {
            Text(verbatim: key.qualifiedName)
                .font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
                .lineLimit(2).truncationMode(.middle).help(key.qualifiedName)
            TextField("Member name", text: $value).focused($focused).onSubmit(submit)
            Text("Updates the type definition and every use of this member across all functions.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else if case .renameStack(let name) = kind {
            let owner = model.info?.function(at: model.dialogAddress)?.displayName ?? model.dialogAddress.r2Address
            Text(verbatim: "\(owner) · \(name)")
                .font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
                .lineLimit(2).truncationMode(.middle)
            TextField("Stack variable name", text: $value).focused($focused).onSubmit(submit)
            if let reset = model.database?.stackOverride(at: model.dialogAddress, named: name) {
                Text("Clear the name to restore \(reset.original).").font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Use a unique C identifier in this function.").font(.callout).foregroundStyle(.secondary)
            }
        } else if case .renameVariable = kind {
            HStack(alignment: .firstTextBaseline) {
                Text(model.dialogAddress.r2Address)
                if let function = model.info?.function(at: model.dialogAddress) {
                    Text(verbatim: function.displayName).lineLimit(1).truncationMode(.middle)
                }
            }.font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
            TextField("Variable name", text: $value).focused($focused).onSubmit(submit)
            Text("Clear the name to restore the inferred name.")
                .font(.callout).foregroundStyle(.secondary)
        } else if kind == .renameString {
            HStack(alignment: .firstTextBaseline) {
                Text(model.dialogAddress.r2Address)
                Text(verbatim: stringLiteral).lineLimit(3)
            }.font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
            TextField("String label", text: $value).focused($focused).onSubmit(submit)
            Text("Clear the name to restore the generated label.")
                .font(.callout).foregroundStyle(.secondary)
        } else {
            Text(model.dialogAddress.padded(model.bits)).font(.custom("Menlo", size: 12)).foregroundStyle(.secondary)
            if kind == .comment {
                TextEditor(text: $value).font(.custom("Menlo", size: 13))
                    .focused($focused).frame(height: 100).border(.quaternary)
                Text("Leave empty to remove your comment.").font(.callout).foregroundStyle(.secondary)
            } else {
                TextField("Function name", text: $value).focused($focused).onSubmit(submit)
            }
        }
    }

    private var referenceList: some View {
        Group {
            if let references {
                if references.isEmpty {
                    Text("No cross references found.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(references.indices, id: \.self, selection: $selected) { index in
                        let source = references[index]
                        let row = model.displayedReference(source)
                        HStack {
                            Text(row.address.padded(model.bits)).frame(width: 136, alignment: .leading)
                            Text(row.name).frame(width: 185, alignment: .leading)
                            Text(row.detail)
                        }
                        .font(.custom("Menlo", size: 12)).lineLimit(1).tag(index)
                        .help(source.address.r2Address + "  " + source.detail)
                    }
                    .listStyle(.bordered)
                    .contextMenu(forSelectionType: Int.self) { _ in } primaryAction: { rows in
                        selected = rows.first
                        submit()
                    }
                }
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }.frame(height: 225)
            .task {
                do {
                    let rows = try await model.referenceRows()
                    references = rows
                    selected = rows.indices.first
                } catch { self.error = error.localizedDescription; references = [] }
            }
    }

    private var occurrenceList: some View {
        let hits = results.hits
        let visible = hits.indices.filter { filter.includes(hits[$0].reference.access) }
        let count = visible.count == 1 ? "1 occurrence" : "\(visible.count) occurrences"
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                if member != nil {
                    Picker("Access", selection: $filter) {
                        ForEach(AccessFilter.allCases, id: \.self) { choice in
                            Text(choice.rawValue).tag(choice)
                        }
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 218)
                    .onChange(of: filter) { selected = visible.first }
                    Spacer()
                    let functions = Set(visible.map { hits[$0].function.address }).count
                    Text("\(count) in \(functions) \(functions == 1 ? "function" : "functions")")
                } else {
                    Text(model.function?.displayName ?? "Pseudocode").lineLimit(1)
                    Spacer()
                    Text(count)
                }
            }.font(.callout).foregroundStyle(.secondary)
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    if member != nil { Text("Function").frame(width: 156, alignment: .leading) }
                    Text("Line").frame(width: 44, alignment: .trailing)
                    Text("Address").frame(width: 126, alignment: .leading)
                    Text("Access").frame(width: 92, alignment: .leading)
                    Text("Pseudocode")
                    Spacer()
                }
                .font(.callout).padding(.horizontal, 8).frame(height: 24).background(Color.chrome)
                Divider()
                List(visible, id: \.self, selection: $selected) { index in
                    let hit = hits[index]
                    let reference = hit.reference
                    HStack(spacing: 10) {
                        if member != nil {
                            Text(hit.function.displayName).truncationMode(.middle)
                                .frame(width: 156, alignment: .leading).help(hit.function.displayName)
                        }
                        Text(String(reference.line + 1)).frame(width: 44, alignment: .trailing)
                        Text(reference.address?.padded(model.bits) ?? "—").frame(width: 126, alignment: .leading)
                        Text(reference.access.rawValue).frame(width: 92, alignment: .leading)
                        Text(context(for: reference, in: hit.context)).help(hit.context)
                        Spacer(minLength: 0)
                    }
                    .font(.custom("Menlo", size: 12)).lineLimit(1).tag(index)
                    .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
                }
                .listStyle(.plain).environment(\.defaultMinListRowHeight, 21)
                .overlay {
                    if visible.isEmpty {
                        Text(results.searching ? "Searching functions…" : "No matching occurrences.")
                            .foregroundStyle(.secondary)
                    }
                }
                .contextMenu(forSelectionType: Int.self) { _ in } primaryAction: { rows in
                    selected = rows.first
                    submit()
                }
            }.frame(height: member == nil ? 252 : 290).border(Color.workspaceLine)
            if member != nil {
                HStack {
                    if results.searching {
                        ProgressView(value: Double(results.scanned), total: Double(results.total)).frame(width: 115)
                        Text("Scanning \(results.scanned) of \(results.total) functions")
                    } else {
                        Text(results.scanned == 1 ? "Searched 1 function" : "Searched \(results.scanned) functions")
                    }
                    if results.incomplete > 0 {
                        Label("\(results.incomplete) with incomplete field information", systemImage: "exclamationmark.triangle")
                    }
                }.font(.callout).foregroundStyle(.secondary).frame(height: 18)
            }
        }
        .task(id: member) {
            guard let member else { return }
            guard model.info?.decompilers.contains(model.decompiler) == true else {
                error = model.decompiler.unavailableMessage
                return
            }
            do {
                try await model.searchMembers(member) { found in
                    results = found
                    if selected == nil {
                        selected = found.hits.indices.first { filter.includes(found.hits[$0].reference.access) }
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                results.total = results.scanned
                self.error = "The search stopped. Reopen the analysis to try again."
            }
        }
    }

    private func context(for reference: VariableReference, in line: String) -> AttributedString {
        guard let range = reference.range(in: line), let token = Range(range, in: line) else {
            return AttributedString(line.trimmingCharacters(in: .whitespaces))
        }
        // Preserve this occurrence when a long line contains the same variable several times.
        let before = line[..<token.lowerBound].drop(while: { $0.isWhitespace })
        var text = AttributedString((before.count > 26 ? "…" : "") + String(before.suffix(26)))
        var match = AttributedString(reference.name)
        match.backgroundColor = Color.yellow
        match.foregroundColor = Color.black
        text.append(match)
        text.append(AttributedString(String(line[token.upperBound...])))
        return text
    }

    var shortcuts: some View {
        Grid(alignment: .leading, horizontalSpacing: 26, verticalSpacing: 7) {
            key("⌘O", "Open a binary or application")
            key("⌘S", "Save a radare2 project")
            key("⇧⌘S", "Save an ADI database")
            key("Space", "Switch graph and text views")
            key("F5", "Decompile the current function")
            key("Tab", "Switch disassembly and pseudocode")
            key("Enter", "Follow a reference")
            key("Esc  /  ⌘]", "Jump back or forward")
            key("G", "Jump to an address or symbol")
            key("X", "List references to an operand, field, variable or address")
            key("N", "Rename a field, local, stack variable, argument, string label or function")
            key("Y", "Set a variable or field type, or edit a function prototype")
            key("⇧F1", "Open Local Types")
            key("⌃I  /  ⌃E", "Add or edit a local type")
            key("⇧⌘D", "Float or dock the current tab")
            key("F2  /  F4", "Toggle a breakpoint or run to cursor")
            key("F9  /  F12  /  ⌘F2", "Start or continue, pause, terminate")
            key("F7  /  F8  /  ⌃F7", "Step into, step over, run until return")
            key(";", "Edit a comment")
            key("⇧F  /  ⇧S", "Filter functions or open Strings")
            key("⌘F  /  ⌘G", "Find or go to the next match")
            key("⌘L", "Focus the r2 command line")
            key("⌘+  /  ⌘−  /  ⌘0", "Zoom in, zoom out or reset")
        }
    }

    func key(_ shortcut: String, _ description: String) -> some View {
        GridRow { Text(shortcut).fontWeight(.medium); Text(description) }
    }

    func submit() {
        guard canSubmit else { return }
        switch kind {
        case .jump:
            guard let destination = model.destination(for: value) else {
                error = "Enter a hexadecimal address or a known name."
                return
            }
            model.dialog = nil
            model.navigate(to: destination.address, in: destination.tab)
        case .references:
            guard let selected, let row = references?[selected] else { return }
            let operand = model.referenceOperand
            model.dialog = nil
            model.navigate(to: row.address)
            if operand?.target == nil { model.selectedOperand = operand }
        case .variableReferences, .memberReferences:
            guard let selected, results.hits.indices.contains(selected) else { return }
            let hit = results.hits[selected]
            guard filter.includes(hit.reference.access) else { return }
            model.dialog = nil
            if let member { model.jumpToMember(member, hit: hit) }
            else { model.jumpToVariableReference(hit.reference) }
        case .shortcuts: model.dialog = nil
        case .rename, .renameVariable, .renameStack, .renameMember, .setMemberType, .renameString, .comment:
            busy = true
            Task {
                defer { busy = false }
                do {
                    try await model.edit(kind, text: value)
                    model.dialog = nil
                } catch { self.error = error.localizedDescription }
            }
        }
    }
}
