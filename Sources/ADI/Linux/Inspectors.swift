import Foundation
import SwiftUI

struct Pseudocode: View {
    let model: LinuxWorkspace
    @State private var picked: Int?

    var body: some View {
        if let code = model.code {
            let lines = code.code.components(separatedBy: "\n")
            let selected = picked ?? code.lineAddresses.first(where: { $0.value == model.address })?.key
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
    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(0..<((model.bytes.count + 15) / 16), id: \.self) { i in
                    let start = i * 16
                    let slice = model.bytes[start..<min(start + 16, model.bytes.count)]
                    let base = model.hexBase + UInt64(start)
                    HStack(spacing: 8) {
                        Text(base.padded(model.info?.bits ?? 64)).foregroundStyle(Ink.blue)
                        ForEach(slice.indices, id: \.self) { index in
                            let site = model.hexBase + UInt64(index)
                            Button {
                                model.select(site, in: .hex)
                            } label: {
                                Text(String(format: "%02X", model.bytes[index]))
                                    .foregroundStyle(site == model.address ? Color.white : Ink.dark)
                                    .background(site == model.address ? Ink.blue : Color.clear)
                            }.buttonStyle(.plain)
                        }
                        Text(String(slice.map { (32...126).contains($0) ? Character(UnicodeScalar($0)) : "." }))
                            .foregroundStyle(Color.gray)
                    }.font(Ink.mono).frame(height: 19)
                }
            }.padding(12)
        }
    }
}

struct TableView: View {
    let model: LinuxWorkspace
    let view: Subview
    @State private var filter = ""
    let focus: FocusState<Subview?>.Binding
    @State private var type: TypeInfo?
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                TextField("Filter \(view.rawValue)", text: $filter).focused(focus, equals: view).frame(width: 280)
                if view == .types {
                    Button("Add type…") { model.activate(view); model.prompt(.declaration(nil)) }
                    if let type, let local = model.database?.typeEdits?.declarations.first(where: {
                        (try? LocalDeclaration($0).name) == type.name
                    }) {
                        Button("Edit…") { model.activate(view); model.prompt(.declaration(type.name), local) }
                    }
                }
                Spacer()
            }.padding(6).background(Ink.bar)
            if view == .types { typeRows } else { symbols }
        }
    }

    private var symbols: some View {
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
                            .foregroundStyle(Ink.blue).frame(width: 158, alignment: .leading)
                        Text(row.label ?? row.name).lineLimit(1)
                        if row.label != nil { Text(row.name).lineLimit(1) }
                        Spacer()
                        Text(row.detail).lineLimit(1).foregroundStyle(Color.gray)
                        Button("X") { model.select(row.address, AssemblyToken(text: row.label ?? row.name, target: row.address), in: view); model.xrefs() }
                        if view == .strings, let label = row.label {
                            Button("N") { model.activate(view); model.prompt(.string(row.address), label) }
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

    private var typeRows: some View {
        let needle = filter
        let list = needle.isEmpty ? model.types : model.types.filter { $0.name.localizedCaseInsensitiveContains(needle) }
        let current = list.first(where: { $0.id == type?.id }) ?? list.first
        return HStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(list) { item in
                        Button { type = item } label: {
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
            }.frame(width: 300)
            Divider()
            if let current {
                ScrollView([.horizontal, .vertical]) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(current.declaration).font(Ink.mono).fixedSize()
                        ForEach(current.members, id: \.key) { field in
                            HStack {
                                Text(field.label).font(Ink.mono)
                                Button("X") { model.activate(view); model.member = field.key; model.xrefs() }
                                Button("N") { model.activate(view); model.prompt(.field(field.key), field.key.name) }
                            }
                        }
                    }.padding(12)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
