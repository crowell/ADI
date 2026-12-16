import Foundation
import SwiftUI

struct Pseudocode: View {
    let model: LinuxWorkspace
    @State private var picked: Int?

    var body: some View {
        if let code = model.code {
            let lines = code.code.components(separatedBy: "\n")
            let selected = model.reference?.line ?? picked ?? code.lineAddresses.first(where: { $0.value == model.address })?.key
            let pointSize = 14 * model.zoom
            GeometryReader { proxy in
                ScrollViewReader { reader in
                    ScrollView([.horizontal, .vertical]) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(lines.indices, id: \.self) { i in
                                HStack(spacing: 8) {
                                    Text(String(i + 1)).frame(width: 40, alignment: .trailing)
                                        .foregroundStyle(Color.gray)
                                    Text(styled(lines[i], code: code, line: i)).fixedSize()
                                        .onTapGesture { (p: CGPoint) in
                                            select(code, lines: lines, row: i, column: Int(p.x / (pointSize * 0.602)))
                                        }
                                }.font(.system(size: pointSize, design: .monospaced))
                                .frame(maxWidth: .infinity, minHeight: pointSize + 6, alignment: .leading)
                                .background(selected == i ? Ink.line.opacity(0.5) : Color.white).id(i)
                            }
                        }.padding(6).frame(minWidth: proxy.size.width, alignment: .leading)
                    }
                    .onChange(of: selected, initial: true) { _, i in if let i { reader.scrollTo(i) } }
                }
            }
        }
    }

    private func select(_ code: DecompiledFunction, lines: [String], row: Int, column: Int) {
        let offset = lines.prefix(row).reduce(0) { $0 + $1.utf16.count + 1 }
        let selection = PseudocodeMapping.selection(at: offset + min(column, lines[row].utf16.count), in: code.code,
            onLine: row, names: code.variables, variables: code.references, members: code.memberReferences,
            functions: code.functionReferences)
        picked = row
        model.select(selection, at: code.lineAddresses[row] ?? model.address)
    }

    private func styled(_ source: String, code: DecompiledFunction, line: Int) -> AttributedString {
        var result = AttributedString(source)
        result.foregroundColor = Ink.dark
        func highlight(_ ref: VariableReference, _ tint: Color, _ selected: Bool) {
            guard ref.line == line, let raw = ref.range(in: source), let span = Range(raw, in: source),
                  let range = Range(span, in: result) else { return }
            result[range].foregroundColor = tint
            if selected { result[range].backgroundColor = Color.yellow }
        }
        for ref in code.functionReferences[line] ?? [] { highlight(ref, Ink.blue, model.callee != nil && ref.name == model.reference?.name) }
        for (name, refs) in code.references {
            for ref in refs { highlight(ref, Color(red: 0.32, green: 0.20, blue: 0.68), name == model.variable && model.member == nil) }
        }
        for (key, refs) in code.memberReferences {
            for ref in refs { highlight(ref, Color(red: 0, green: 0.42, blue: 0.25), key == model.member) }
        }
        return result
    }
}

struct HexView: View {
    let model: LinuxWorkspace
    @GestureState private var drag: HexSelection?
    @FocusState private var focused: Bool

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let columns = width >= 725 ? 16 : width >= 438 ? 8 : width >= 290 ? 4 : 2
            let grid = HexGrid(base: model.hexBase, count: model.bytes.count, columns: columns,
                               digits: model.hexBase.padded(model.info?.bits ?? 64).count,
                               characterWidth: 8, rowHeight: 20)
            // Rebuild cached lazy rows when resizing changes the byte grouping.
            ScrollViewReader { reader in
                bytes(grid)
                    .onChange(of: model.address, initial: true) { _, address in
                        if address >= grid.base && address - grid.base < UInt64(grid.count) {
                            reader.scrollTo(Int(address - grid.base) / columns)
                        }
                    }
            }.id(columns)
        }
    }

    private func select(_ selection: HexSelection) {
        model.select(selection.cursor, in: .hex)
        model.hexAnchor = selection.anchor
        focused = true
    }

    private func bytes(_ grid: HexGrid) -> some View {
        let selection = drag ?? model.hexSelection
        let picked = selection.bytes(in: model.bytes, base: grid.base)
        let rows = (grid.count + grid.columns - 1) / grid.columns
        return ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(0..<rows, id: \.self) { i in
                    row(i, grid: grid, picked: picked.indices).id(i)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { (point: CGPoint) in
                if let site = grid.address(at: point) { select(HexSelection(anchor: site, cursor: site)) }
            }
            .simultaneousGesture(DragGesture(minimumDistance: 2)
                .updating($drag) { value, state, _ in
                    state = grid.selection(from: value.startLocation, to: value.location)
                }
                .onEnded { value in
                    if let range = grid.selection(from: value.startLocation, to: value.location) { select(range) }
                })
            .padding(12)
        }
        .focusable().focused($focused)
        .onCopyCommand {
            guard !picked.isEmpty else { return [] }
            return [NSItemProvider(object: picked.hexText as NSString)]
        }
    }

    private func row(_ number: Int, grid: HexGrid, picked: Range<Int>) -> some View {
        let start = number * grid.columns
        let site = grid.base + UInt64(start)
        let width = grid.characterWidth
        return HStack(spacing: 0) {
            Text(site.padded(model.info?.bits ?? 64)).foregroundStyle(Ink.blue)
                .frame(width: CGFloat(grid.hexStart) * width, alignment: .leading)
            ForEach(0..<grid.columns, id: \.self) { column in
                let index = start + column
                let next = column + 1 == grid.columns ? grid.asciiStart : grid.hexColumn(column + 1)
                let value = index < grid.count ? String(format: "%02X", model.bytes[index]) : ""
                Text(value)
                    .foregroundStyle(picked.contains(index) ? Color.white : Ink.dark)
                    .background(picked.contains(index) ? Ink.blue : Color.clear)
                    .frame(width: CGFloat(next - grid.hexColumn(column)) * width, alignment: .leading)
            }
            ForEach(0..<grid.columns, id: \.self) { column in
                let index = start + column
                let value = index < grid.count ? model.bytes[index...index].asciiText : ""
                Text(verbatim: value)
                    .foregroundStyle(picked.contains(index) ? Color.white : Color.gray)
                    .frame(width: width)
                    .background(picked.contains(index) ? Ink.blue : Color.clear)
            }
        }.font(Ink.mono).frame(height: grid.rowHeight)
    }
}

struct TableView: View {
    let model: LinuxWorkspace
    let view: Subview
    @State private var filter = ""
    let focus: FocusState<Subview?>.Binding
    var body: some View {
        let list = view == .types ? filteredTypes : []
        let type = list.first { $0.id == model.selectedTypeID } ?? list.first
        GeometryReader { proxy in
            let width = proxy.size.width
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    TextField("Filter \(view.rawValue)", text: $filter)
                        .focused(focus, equals: view)
                        .frame(width: min(280, max(60, width - (view == .types ? 104 : 12))))
                    if view == .types {
                        Button("Add…") { model.activate(view); model.prompt(.declaration(nil)) }.buttonStyle(.plain)
                        if let type, let local = model.database?.typeEdits?.declarations.first(where: {
                            (try? LocalDeclaration($0).name) == type.name
                        }) {
                            Button("Edit…") { model.activate(view); model.prompt(.declaration(type.name), local) }.buttonStyle(.plain)
                        }
                    }
                    Spacer(minLength: 0)
                }.padding(6).background(Ink.bar)
                    // Keep the filter out of the pane's focus proxy. Otherwise
                    // selecting a member sends the next shortcut to the filter.
                    .focusable(view == .types)
                if view == .types { typeRows(list, current: type) } else { symbols(width: width) }
            }
        }
    }

    private func symbols(width: CGFloat) -> some View {
        let needle = filter
        let all = model.tables[view] ?? []
        let rows = needle.isEmpty ? all : all.filter {
            [$0.name, $0.label ?? "", $0.detail, $0.address.hex].contains { $0.localizedCaseInsensitiveContains(needle) }
        }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows.indices, id: \.self) { i in
                    let row = rows[i]
                    HStack(spacing: 8) {
                        Button(row.address.r2Address) { model.follow(row.address) }.buttonStyle(.plain)
                            .lineLimit(1).foregroundStyle(Ink.blue).frame(width: min(158, width * 0.32), alignment: .leading)
                        Text(row.label ?? row.name).lineLimit(1)
                        if row.label != nil && width > 360 { Text(row.name).lineLimit(1) }
                        Spacer()
                        if width > 500 { Text(row.detail).lineLimit(1).foregroundStyle(Color.gray) }
                        Button("X") { model.select(row.address, AssemblyToken(text: row.label ?? row.name, target: row.address), in: view); model.xrefs() }.buttonStyle(.plain)
                        if view == .strings, let label = row.label {
                            Button("N") { model.activate(view); model.prompt(.string(row.address), label) }.buttonStyle(.plain)
                        }
                    }.font(Ink.mono).padding(.horizontal, 8).frame(height: 27)
                        .background(i.isMultiple(of: 2) ? Color.white : Ink.light)
                        .onTapGesture {
                            model.select(row.address, AssemblyToken(text: row.label ?? row.name, target: row.address), in: view)
                        }
                }
                if rows.isEmpty { Text("No entries").padding() }
            }
        }
    }

    private var filteredTypes: [TypeInfo] {
        let needle = filter
        return needle.isEmpty ? model.types : model.types.filter { $0.name.localizedCaseInsensitiveContains(needle) }
    }

    private func typeRows(_ list: [TypeInfo], current: TypeInfo?) -> some View {
        GeometryReader { proxy in
            if proxy.size.width < 500 {
                VStack(spacing: 0) {
                    typeList(list, current: current).frame(height: proxy.size.height * 0.55)
                    Divider()
                    if let current { declaration(current) }
                }
            } else {
                HStack(spacing: 0) {
                    typeList(list, current: current).frame(width: min(300, proxy.size.width * 0.43))
                    Divider()
                    if let current { declaration(current) }
                }
            }
        }
        .onChange(of: current?.id) { _, id in
            if model.tab == .types, id != model.selectedTypeID { model.select(model.address) }
        }
    }

    private func typeList(_ list: [TypeInfo], current: TypeInfo?) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(list) { item in
                    Button { select(item) } label: {
                        HStack {
                            Text(item.name).lineLimit(1)
                            Spacer()
                            Text(item.kind)
                        }.font(Ink.mono).padding(6)
                            .foregroundStyle(current == item ? Color.white : Ink.dark)
                            .background(current == item ? Ink.blue : Color.white)
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private func select(_ record: TypeInfo, _ key: MemberKey? = nil) {
        focus.wrappedValue = nil
        model.selectType(record, member: key)
    }

    private func declaration(_ current: TypeInfo) -> some View {
        func action(_ label: String, _ hint: String, _ key: MemberKey, _ perform: @escaping () -> Void) -> some View {
            Button {
                select(current, key)
                perform()
            } label: {
                Text(label).font(Ink.mono).foregroundStyle(Ink.blue)
                    .frame(width: 26, height: 24).background(Ink.light)
            }.buttonStyle(.plain).help(hint)
        }
        return ScrollView([.horizontal, .vertical]) {
            VStack(alignment: .leading, spacing: 7) {
                Text(current.declaration).font(Ink.mono).fixedSize()
                ForEach(current.members, id: \.key) { field in
                    let selected = model.tab == .types && model.member == field.key
                    HStack(spacing: 4) {
                        Button { select(current, field.key) } label: {
                            Text(field.label).font(Ink.mono).frame(minWidth: 192, alignment: .leading).padding(4)
                                .foregroundStyle(selected ? Color.white : Ink.dark)
                                .background(selected ? Ink.blue : Color.clear)
                        }.buttonStyle(.plain)
                        action("X", "Cross references", field.key, model.xrefs)
                        action("N", "Rename member", field.key, model.rename)
                        action("Y", "Set member type", field.key, model.setType)
                    }
                }
            }.padding(12)
        }
    }
}
