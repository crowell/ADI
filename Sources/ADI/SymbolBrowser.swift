import SwiftUI

struct SymbolBrowser: View {
    @Bindable var model: Workspace
    let tab: Subview
    private var filter: String { model.tab == tab ? model.search : "" }
    @State private var selection: Int?
    @State private var sort: [KeyPathComparator<Row>] = []
    @State private var rows = [Row]()
    @State private var ready = false

    // Address alone is not unique for symbol aliases or unresolved imports.
    private struct Row: Identifiable, Sendable {
        let id: Int
        let address: UInt64
        let name: String
        let detail: String
        var size: UInt64 = 0
        var label = ""
        var end: UInt64 { address + min(.max - address, size) }
        var resolved: Bool { detail != "Unresolved" || address != 0 }
    }

    private struct Query: Equatable {
        let tab: Subview
        let path: URL?
        let stringCount: Int?
        let stringNames: [UInt64: String]?
        let names: [UInt64: String]
        let search: String
        let sort: [KeyPathComparator<Row>]
    }

    @ViewBuilder
    private var table: some View {
        if tab == .sections {
            Table(rows, selection: $selection, sortOrder: $sort) {
                TableColumn("Name", value: \.name)
                    .width(min: 130, ideal: 300)
                TableColumn("Start", value: \.address) { row in
                    number(row.address.padded(model.bits))
                }.width(min: 104, ideal: 150, max: 220)
                TableColumn("End", value: \.end) { row in
                    number(row.end.padded(model.bits))
                }.width(min: 104, ideal: 150, max: 220)
                TableColumn("Size", value: \.size) { row in
                    number(row.size.r2Address)
                }.width(min: 70, ideal: 100)
                TableColumn("Permissions", value: \.detail)
                    .width(min: 90, ideal: 110)
            }
        } else if tab == .strings {
            Table(rows, selection: $selection, sortOrder: $sort) {
                TableColumn("Address", value: \.address) { row in
                    number(row.address.padded(model.bits))
                }.width(min: 104, ideal: 150, max: 220)
                TableColumn("Length", value: \.size) { row in
                    number(String(row.size))
                }.width(min: 50, ideal: 65, max: 110)
                TableColumn("Type / Segment", value: \.detail)
                    .width(min: 90, ideal: 180, max: 300)
                TableColumn("Name", value: \.label)
                    .width(min: 90, ideal: 145)
                TableColumn("String", value: \.name) { row in
                    Text(verbatim: CodeStyle.oneLine(row.name)).lineLimit(1)
                }.width(min: 130, ideal: 440)
            }
        } else {
            Table(rows, selection: $selection, sortOrder: $sort) {
                TableColumn("Address", value: \.address) { row in
                    number(row.resolved ? row.address.padded(model.bits) : "—")
                }.width(min: 104, ideal: 150, max: 220)
                TableColumn("Name", value: \.name)
                    .width(min: 130, ideal: 350)
                TableColumn(tab == .imports ? "Module / Type" : "Type", value: \.detail)
                    .width(min: 95, ideal: 150)
            }
        }
    }

    var body: some View {
        let query = Query(tab: tab, path: model.binary, stringCount: model.strings?.count,
                          stringNames: model.database?.stringNames,
                          names: model.database?.names ?? [:], search: filter, sort: sort)
        table
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .environment(\.defaultMinListRowHeight, 19)
        .contextMenu(forSelectionType: Int.self) { ids in
            if let row = row(ids.first) {
                if row.resolved {
                    Button("Jump to address") { open(row) }
                    Button("Jump to xref…") { model.perform(.xrefs, at: row.address) }
                    if canRename(row) {
                        Button("Rename…") { rename(row) }
                    }
                    Divider()
                    Button("Copy address") { copyText(row.address.r2Address) }
                }
                if tab == .strings && !row.label.isEmpty {
                    Button("Copy name") { copyText(row.label) }
                }
                Button(tab == .strings ? "Copy string" : "Copy name") { copyText(row.name) }
            }
        } primaryAction: { ids in
            if let row = row(ids.first) { open(row) }
        }
        .onKeyPress(.return) {
            guard let row = row(selection) else { return .ignored }
            open(row)
            return .handled
        }
        .onKeyPress("x") {
            guard let row = row(selection), row.resolved else { return .ignored }
            model.perform(.xrefs, at: row.address)
            return .handled
        }
        .onKeyPress("n") {
            guard let row = row(selection), canRename(row) else { return .ignored }
            rename(row)
            return .handled
        }
        .onCopyCommand {
            guard let row = row(selection) else { return [] }
            return [NSItemProvider(object: row.name as NSString)]
        }
        .overlay {
            if ready && rows.isEmpty && !model.loading {
                Text(filter.isEmpty ? "No \(tab.rawValue.lowercased())" : "No matches")
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: query) {
            guard let info = model.info else { return }
            let next = await Self.prepare(query, info: info, strings: model.strings)
            guard !Task.isCancelled else { return }
            rows = next
            if row(selection) == nil { selection = nil }
            ready = true
        }
    }

    private func number(_ value: String) -> some View {
        Text(verbatim: value).font(.system(size: model.fontSize, design: .monospaced)).lineLimit(1)
    }

    private func row(_ id: Int?) -> Row? {
        guard let id else { return nil }
        return rows.first { $0.id == id }
    }

    private func canRename(_ row: Row) -> Bool {
        guard row.resolved, tab == .strings || tab == .names else { return false }
        return !row.label.isEmpty || (tab == .names && model.info?.function(at: row.address)?.address == row.address)
    }

    private func rename(_ row: Row) {
        if row.label.isEmpty { model.perform(.rename, at: row.address) }
        else { model.presentStringRename(at: row.address) }
    }

    private func open(_ row: Row) {
        guard row.resolved else { NSSound.beep(); return }
        let executable = model.info?.section(at: row.address)?.permissions.contains("x")
        let code = tab != .strings && row.label.isEmpty && (executable ?? (model.info?.function(at: row.address) != nil))
        model.navigate(to: row.address, in: code ? .disassembly : .hex)
    }

    // Large string and symbol lists can contain hundreds of thousands of rows.
    private nonisolated static func prepare(_ query: Query, info: BinaryInfo, strings: [SymbolRow]?) async -> [Row] {
        var symbols: [SymbolRow]
        switch query.tab {
        case .imports: symbols = info.imports
        case .exports: symbols = info.exports
        case .strings: symbols = strings ?? []
        case .names:
            symbols = info.symbols
            let known = Set(symbols.map(\.address))
            for function in info.functions where !known.contains(function.address) {
                symbols.append(SymbolRow(address: function.address, name: function.displayName, detail: "FUNC"))
            }
        default: symbols = []
        }
        var result = [Row]()
        let needle = query.search
        func include(_ row: Row) {
            if needle.isEmpty || row.name.localizedCaseInsensitiveContains(needle)
                || (!row.label.isEmpty && row.label.localizedCaseInsensitiveContains(needle))
                || row.detail.localizedCaseInsensitiveContains(needle)
                || row.address.padded(info.bits).localizedCaseInsensitiveContains(needle)
                || row.address.r2Address.localizedCaseInsensitiveContains(needle) {
                result.append(row)
            }
        }
        if query.tab == .sections {
            for (i, section) in info.sections.enumerated() {
                include(Row(id: i, address: section.address, name: section.name, detail: section.permissions, size: section.size))
            }
        } else {
            for (i, symbol) in symbols.enumerated() {
                if i % 1024 == 0 && Task.isCancelled { return [] }
                let name = query.tab == .names ? query.names[symbol.address] ?? symbol.name : symbol.name
                let size = query.tab == .strings ? UInt64(name.count) : 0
                include(Row(id: i, address: symbol.address, name: name, detail: symbol.detail,
                            size: size, label: symbol.label ?? ""))
            }
            if query.tab == .names, let strings {
                var seen = Set<UInt64>()
                for (i, string) in strings.enumerated() {
                    if i % 1024 == 0 && Task.isCancelled { return [] }
                    guard let label = string.label, !label.isEmpty, seen.insert(string.address).inserted else { continue }
                    include(Row(id: symbols.count + i, address: string.address, name: label,
                                detail: "STRING", label: label))
                }
            }
        }
        if !query.sort.isEmpty && !Task.isCancelled { result.sort(using: query.sort) }
        return result
    }
}
