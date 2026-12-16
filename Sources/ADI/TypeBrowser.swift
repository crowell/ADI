import SwiftUI

struct TypeBrowser: View {
    @Bindable var model: Workspace
    @State private var selection: TypeInfo.ID?
    @State private var sort = [KeyPathComparator(\TypeInfo.name)]
    @State private var localOnly = false
    private var query: String { model.tab == .types ? model.search : "" }

    private func rows(_ locals: Set<String>) -> [TypeInfo] {
        let search = query
        var matches = model.types ?? []
        if localOnly { matches = matches.filter { locals.contains($0.name) } }
        if !search.isEmpty {
            matches = matches.filter {
                $0.name.localizedCaseInsensitiveContains(search)
                    || $0.kind.localizedCaseInsensitiveContains(search)
                    || $0.declaration.localizedCaseInsensitiveContains(search)
            }
        }
        let sorted = matches.sorted(using: sort)
        if localOnly || locals.isEmpty { return sorted }
        return sorted.filter { locals.contains($0.name) } + sorted.filter { !locals.contains($0.name) }
    }

    var body: some View {
        let locals = model.database?.typeEdits?.localNames ?? []
        let visible = rows(locals)
        let selected = visible.first { $0.id == selection }
        let editable = selected.map { locals.contains($0.name) } ?? false
        VStack(spacing: 0) {
            actions(selected, editable: editable, count: locals.count)
            Divider()
            VSplitView {
                browser(visible, locals: locals, selected: selected)
                if let selected {
                    definition(selected).frame(minHeight: 60, idealHeight: 135, maxHeight: 235)
                }
            }
        }
        .onChange(of: visible.map(\.id), initial: true) { _, ids in
            if selected == nil { selection = ids.first }
        }
        .onChange(of: selected?.members) {
            if let key = model.selectedTypeMember, selected?.members.contains(where: { $0.key == key }) != true {
                model.selectedTypeMember = nil
            }
        }
        .onDisappear { model.selectedTypeMember = nil }
        .onReceive(NotificationCenter.default.publisher(for: .localTypeSaved)) { event in
            if let name = event.object as? String {
                selection = model.types?.first { $0.name == name }?.id
            }
        }
    }

    private func actions(_ selected: TypeInfo?, editable: Bool, count: Int) -> some View {
        HStack(spacing: 9) {
            Button { model.addLocalType() } label: {
                Label("Add type…", systemImage: "plus.circle").foregroundStyle(Color.accentColor)
            }.help("Add type (⌃I)")
            Button { model.presentTypeDialog(.parse, source: "") } label: {
                Image(systemName: "doc.on.clipboard")
            }.help("Parse declarations…").accessibilityLabel("Parse declarations…")
            Button { if let selected { edit(selected, local: editable) } } label: {
                Label(editable ? "Edit…" : "Duplicate…", systemImage: editable ? "square.and.pencil" : "doc.on.doc")
            }
            .keyboardShortcut("e", modifiers: .control)
            .disabled(selected?.canDuplicate != true)
            .help("Edit a local declaration or copy a library type (⌃E)")
            Button { if let selected { delete(selected) } } label: {
                Image(systemName: "trash")
            }.disabled(!editable).help("Delete type").accessibilityLabel("Delete type")
            Spacer(minLength: 0)
            Toggle("Local only (\(count))", isOn: $localOnly).toggleStyle(.checkbox)
        }.buttonStyle(.plain).font(.system(size: 11.5)).lineLimit(1)
            .padding(.horizontal, 7).frame(height: 27).background(Color.chrome)
    }

    private func browser(_ visible: [TypeInfo], locals: Set<String>, selected: TypeInfo?) -> some View {
        Table(visible, selection: $selection, sortOrder: $sort) {
            TableColumn("Type name", value: \.name) { row in
                HStack(spacing: 5) {
                    if locals.contains(row.name) {
                        Image(systemName: "t.circle.fill").foregroundStyle(.teal).help("Local type")
                    }
                    Text(verbatim: row.name).lineLimit(1)
                }
            }.width(min: 90, ideal: 190)
            TableColumn("Kind", value: \.kind).width(min: 60, ideal: 90, max: 155)
            TableColumn("Size", value: \.sizeOrder) { row in
                Text(row.size.map(String.init) ?? "—")
                    .monospacedDigit().help("Size in bytes")
            }.width(min: 40, ideal: 55, max: 110)
            TableColumn("Declaration", value: \.declaration) { row in
                Text(verbatim: CodeStyle.oneLine(row.declaration))
                    .font(.custom("Menlo", size: model.fontSize)).lineLimit(1)
            }.width(min: 100, ideal: 430)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .environment(\.defaultMinListRowHeight, 19)
        .contextMenu(forSelectionType: TypeInfo.ID.self) { ids in
            Button("Add type…") { model.addLocalType() }
            Button("Parse declarations…") { model.presentTypeDialog(.parse, source: "") }
            if let type = visible.first(where: { ids.contains($0.id) }) {
                if locals.contains(type.name) {
                    Button("Edit type…") { edit(type, local: true) }
                    Button("Delete type…") { delete(type) }
                }
                if type.canDuplicate { Button("Duplicate type…") { edit(type, local: false) } }
                Divider()
                Button("Copy declaration") { copyText(type.declaration) }
                Button("Copy type name") { copyText(type.name) }
            }
        } primaryAction: { ids in
            if let type = visible.first(where: { ids.contains($0.id) }), type.canDuplicate {
                edit(type, local: locals.contains(type.name))
            }
        }
        .onDeleteCommand {
            if let selected, locals.contains(selected.name) { delete(selected) }
        }
        .onKeyPress("n") {
            guard let selected, locals.contains(selected.name) else { return .ignored }
            edit(selected, local: true)
            return .handled
        }
        .onCopyCommand {
            guard let selected else { return [] }
            return [NSItemProvider(object: selected.declaration as NSString)]
        }
        .overlay {
            if visible.isEmpty && model.types != nil {
                Text(query.isEmpty ? "No local types" : "No matches").foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: 65, idealHeight: 320)
    }

    private func edit(_ item: TypeInfo, local: Bool) {
        let custom = model.database?.typeEdits?.declarations.first { (try? LocalDeclaration($0).name) == item.name }
        let source = custom ?? item.declaration
        if local { model.presentTypeDialog(.edit(item.name), source: source) }
        else {
            let copy = item.kind == "Basic" ? "typedef \(item.name) NewAlias;" :
                source.replacingOccurrences(of: "\\b\(NSRegularExpression.escapedPattern(for: item.name))\\b",
                                             with: "\(item.name)_copy", options: .regularExpression)
            model.presentTypeDialog(.add, source: copy)
        }
    }

    private func delete(_ item: TypeInfo) {
        model.presentTypeDialog(.remove(item.name), source: item.declaration)
    }

    private func memberList(_ type: TypeInfo) -> some View {
        List(type.members, id: \.key, selection: $model.selectedTypeMember) { member in
            Text(verbatim: member.label).lineLimit(1).truncationMode(.middle)
                .tag(member.key).help("\(member.key.qualifiedName) · Rename (N) · Set type (Y) · Cross references (X)")
        }
        .listStyle(.plain).environment(\.defaultMinListRowHeight, 20)
        .frame(minWidth: 130, idealWidth: 230, maxWidth: 300, maxHeight: .infinity)
        .onChange(of: model.selectedTypeMember) {
            if model.selectedTypeMember != nil { model.focus(.types) }
        }
        .contextMenu(forSelectionType: MemberKey.self) { keys in
            if let key = keys.first {
                Button("Rename \(key.qualifiedName)…") { perform(.rename, on: key) }
                Button("Set type for \(key.qualifiedName)…") { perform(.setType, on: key) }
                Button("Cross references to \(key.qualifiedName)…") { perform(.xrefs, on: key) }
                Button("Copy member name") { copyText(key.name) }
            }
        } primaryAction: { keys in
            if let key = keys.first { perform(.xrefs, on: key) }
        }
        .onCopyCommand {
            guard let member = type.members.first(where: { $0.key == model.selectedTypeMember }) else { return [] }
            return [NSItemProvider(object: member.label as NSString)]
        }
    }

    private func perform(_ action: ListingAction, on key: MemberKey) {
        model.focus(.types)
        model.selectedTypeMember = key
        model.perform(action)
    }

    private func definition(_ type: TypeInfo) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(type.name).lineLimit(1)
                Spacer()
                Button { copyText(type.declaration) } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.plain).help("Copy declaration").accessibilityLabel("Copy declaration")
            }
            .font(.system(size: 12)).padding(.horizontal, 7).frame(height: 23).background(Color.chrome)
            Divider()
            HStack(spacing: 0) {
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: type.declaration).textSelection(.enabled).fixedSize().padding(7)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                if !type.members.isEmpty {
                    Divider()
                    memberList(type)
                }
            }.font(.custom("Menlo", size: model.fontSize)).id(type.id)
        }
    }
}

private extension TypeInfo {
    var sizeOrder: Int { size ?? -1 }
    var canDuplicate: Bool { kind != "Prototype" }
}
