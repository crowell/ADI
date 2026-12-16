import SwiftUI

struct PaneHeader<Content: View>: View {
    let model: Workspace
    let pane: DockPanel
    var icon: String { pane.icon }
    var title: String { pane.title }
    @ViewBuilder var tools: Content

    var body: some View {
        HStack(spacing: 6) {
            if icon == "function" { FunctionBadge() }
            else { Image(systemName: icon).font(.system(size: 13)).frame(width: 17) }
            Text(title).font(.system(size: 13)).lineLimit(1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    model.toggleFloating(pane)
                }
                .dockHandle(model, pane)
            tools
            FloatButton(model: model, pane: pane)
            IconButton("xmark.circle", "Close \(title)", color: .secondary, size: 14, width: 18) {
                model.setVisible(pane, false)
            }
        }.padding(.horizontal, 5).frame(height: 29).background(Color.chrome)
        Rule()
    }
}

struct FunctionBadge: View {
    var body: some View {
        Text("ƒ").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.primary)
            .frame(width: 14, height: 14).background(Color.chrome)
            .overlay(alignment: .top) { Color.cyan.frame(height: 2) }
            .overlay(Rectangle().stroke(.primary.opacity(0.75), lineWidth: 0.7))
    }
}

struct FunctionsPane: View {
    @Bindable var model: Workspace
    @State private var sortByName = false
    @State private var ascending = true
    @FocusState private var field: Bool
    @State private var showFilter = false
    @State private var clickedFunction: UInt64?

    private func open(_ function: FunctionInfo, in view: Subview) {
        clickedFunction = function.address
        model.navigate(to: function.address, in: view)
    }

    private var filtered: [FunctionInfo] {
        var items = model.info?.functions ?? []
        let query = model.filter
        if !query.isEmpty {
            items = items.filter { $0.name.localizedCaseInsensitiveContains(query)
                || $0.address.hex.localizedCaseInsensitiveContains(query)
                || $0.displayName.localizedCaseInsensitiveContains(query) }
        }
        if sortByName { items.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending } }
        if !ascending { items.reverse() }
        return items
    }

    var body: some View {
        let functions = filtered
        let current = model.function?.address
        VStack(spacing: 0) {
            PaneHeader(model: model, pane: .functions) {
                IconButton("line.3.horizontal.decrease.circle", "Filter functions (⇧F)", color: .secondary,
                           selected: showFilter, size: 14, width: 20) { toggleFilter() }
            }
            HStack(spacing: 4) {
                sortButton("Function name", name: true)
                Spacer()
                Rule(vertical: true)
                sortButton("Address", name: false).frame(width: 87)
            }.padding(.horizontal, 5).frame(height: 20).background(Color.chrome)
            Rule()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(functions) { function in
                            let selected = current == function.address
                            HStack(spacing: 6) {
                                FunctionBadge()
                                Text(function.displayName)
                                    .font(.system(size: 12.5, weight: function.isImport ? .regular : .medium))
                                    .lineLimit(1).truncationMode(.tail)
                                Spacer(minLength: 1)
                                Text(function.address.hex).font(.custom("Menlo", size: 11))
                                    .foregroundStyle(selected ? .white : .secondary)
                                    .lineLimit(1).minimumScaleFactor(0.75).frame(width: 88, alignment: .trailing)
                            }
                            .padding(.leading, 10).padding(.trailing, 9)
                            .frame(height: 18).contentShape(Rectangle())
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .background(selected ? Color.tabBlue : function.isImport ? RegionKind.external.color.opacity(0.27) : .clear)
                            .id(function.id)
                            .onTapGesture {
                                open(function, in: model.tab == .pseudo ? .pseudo : .disassembly)
                            }
                            .help("\(function.name)    \(function.address.r2Address)\n\(function.signature)")
                            .contextMenu {
                                Button("Jump to function") { open(function, in: .disassembly) }
                                Button("Decompile") { open(function, in: .pseudo) }
                                Button("List cross references…") { model.perform(.xrefs, at: function.address) }
                                Divider()
                                Button("Set type…") { model.perform(.setType, at: function.address) }
                                Button("Toggle breakpoint") { model.toggleBreakpoint(function.address) }
                                Button("Rename…") { model.perform(.rename, at: function.address) }
                                Button("Copy name") { copyText(function.name) }
                                Button("Copy address") { model.perform(.copyAddress, at: function.address) }
                            }
                        }
                    }
                }
                .background(Color.workSurface)
                .overlay {
                    if functions.isEmpty { Text(model.filter.isEmpty ? "No functions" : "No matches").foregroundStyle(.secondary) }
                }
                .onChange(of: current, initial: true) { _, value in
                    // Follow other panes without moving a row under the pointer.
                    defer { clickedFunction = nil }
                    if let value, value != clickedFunction { proxy.scrollTo(value) }
                }
            }
            if showFilter {
                Rule()
                HStack {
                    TextField("Filter functions", text: $model.filter)
                        .textFieldStyle(.roundedBorder).focused($field)
                        .onSubmit {
                            if let first = functions.first {
                                field = false
                                model.navigate(to: first.address)
                            }
                        }
                        .onExitCommand { toggleFilter() }
                    IconButton("xmark", "Clear filter", size: 10, width: 16) { toggleFilter() }
                }.padding(4)
            }
            Rule()
            HStack(spacing: 8) {
                if let current, let index = functions.firstIndex(where: { $0.address == current }) {
                    Text("Line \(index + 1) of \(functions.count), \(functions[index].displayName)")
                } else {
                    Text("\(functions.count) functions")
                }
                Spacer()
            }.font(.system(size: 12)).lineLimit(1).padding(.horizontal, 6).frame(height: 20).background(Metal())
        }
        .onChange(of: model.focusFilter) { _, _ in showFilter = true; field = true }
        .onAppear { if !model.filter.isEmpty { showFilter = true } }
    }

    private func toggleFilter() {
        showFilter.toggle()
        if !showFilter { model.filter = "" }
        field = showFilter
    }

    private func sortButton(_ text: String, name: Bool) -> some View {
        Button {
            if sortByName == name { ascending.toggle() }
            else { sortByName = name; ascending = true }
        } label: {
            HStack(spacing: 4) {
                Text(text)
                if sortByName == name {
                    Image(systemName: ascending ? "chevron.up" : "chevron.down").font(.system(size: 9))
                }
            }.font(.system(size: 11.5)).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct OutputPane: View {
    @Bindable var model: Workspace
    @State private var input = ""
    @State private var historyIndex = 0
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(model: model, pane: .output) {
                IconButton("doc.on.doc", "Copy output", color: .secondary, size: 12, width: 18) {
                    copyText(model.logs.joined(separator: "\n"))
                }
                IconButton("trash", "Clear output", color: .secondary, size: 12, width: 18) { model.logs.removeAll() }
            }
            ScrollViewReader { proxy in
                ScrollView([.horizontal, .vertical]) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: model.logs.joined(separator: "\n"))
                            .font(.custom("Menlo", size: 12)).lineSpacing(0.5).textSelection(.enabled).fixedSize()
                        Color.clear.frame(width: 1, height: 1).id("end")
                    }.padding(.horizontal, 5).padding(.vertical, 2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.workSurface)
                .onChange(of: model.logs, initial: true) { _, _ in proxy.scrollTo("end", anchor: .bottomLeading) }
            }
            Rule()
            HStack(spacing: 5) {
                Button("r2") { model.run("?"); editing = true }
                    .help("List supported read-only queries")
                TextField("Enter an r2 query, or ? for help", text: $input).focused($editing)
                    .font(.custom("Menlo", size: 12)).textFieldStyle(.squareBorder)
                    .onSubmit {
                        model.run(input)
                        input = ""
                        historyIndex = model.commandHistory.count
                    }
                    .onKeyPress(.upArrow) { recall(-1); return .handled }
                    .onKeyPress(.downArrow) { recall(1); return .handled }
                    .onExitCommand { editing = false }
            }.padding(.vertical, 4).padding(.horizontal, 5)
        }.onChange(of: model.focusConsole) { _, _ in editing = true }
    }

    private func recall(_ delta: Int) {
        historyIndex = min(model.commandHistory.count, max(0, historyIndex + delta))
        input = model.commandHistory.indices.contains(historyIndex) ? model.commandHistory[historyIndex] : ""
    }
}

struct TabStrip: View {
    @Bindable var model: Workspace
    var body: some View {
        GeometryReader { proxy in
            let tabs = model.panels(at: .center).compactMap(\.view)
            let width = max(124, proxy.size.width / CGFloat(max(1, tabs.count)))
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(tabs) { tab in
                            let active = model.mainTab == tab
                            HStack(spacing: 4) {
                                IconButton("xmark", "Close \(tab.rawValue)",
                                           color: active ? .white : .secondary, size: 10, width: 17) {
                                    model.closeTab(tab)
                                }
                                Button { model.show(tab) } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: tab.icon).font(.system(size: 12))
                                        Text(tab.rawValue).font(.system(size: 12.5)).lineLimit(1)
                                            .minimumScaleFactor(0.84).frame(maxWidth: .infinity)
                                    }.padding(.trailing, 6).frame(maxHeight: .infinity).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                            .padding(.leading, 2).frame(width: width, height: 23)
                            .foregroundStyle(active ? Color.white : Color.primary)
                            .background(active ? Color.tabBlue : Color.workSurface)
                            .overlay(alignment: .trailing) { Rule(vertical: true) }
                            .id(tab)
                            .dockHandle(model, .view(tab))
                        }
                    }
                }.scrollIndicators(.hidden)
                    .onChange(of: model.tab) { _, view in reader.scrollTo(view) }
            }
        }.frame(height: 23)
        Rule()
    }
}

struct FindBar: View {
    @Bindable var model: Workspace
    @FocusState private var searching: Bool

    var body: some View {
        HStack {
            Spacer()
            Image(systemName: "magnifyingglass")
            TextField(model.tab.isTable ? "Filter" : model.tab == .hex ? "Find text or hex in this page" : "Find in view",
                      text: $model.search).textFieldStyle(.roundedBorder).frame(width: 245)
                .focused($searching).onSubmit { model.findNext() }
                .onExitCommand { close() }
            if !model.tab.isTable {
                IconButton("chevron.up", "Previous match", size: 12, width: 18) { model.findNext(previous: true) }
                IconButton("chevron.down", "Next match", size: 12, width: 18) { model.findNext() }
            }
            Button("Done", action: close)
        }.padding(5).background(Color.chrome)
            .onChange(of: model.focusFind, initial: true) { _, _ in
                DispatchQueue.main.async { searching = true }
            }
        Rule()
    }

    func close() { model.findVisible = false; model.search = "" }
}

struct DockDivider: View {
    @Binding var size: CGFloat
    let range: ClosedRange<CGFloat>
    let current: CGFloat
    var vertical = false
    var reverse = false
    @State private var origin: CGFloat?
    @State private var over = false

    var body: some View {
        ZStack {
            (over || origin != nil ? Color.tabBlue.opacity(0.25) : Color.chrome)
            Capsule().fill(Color.secondary.opacity(0.26))
                .frame(width: vertical ? 3 : 12, height: vertical ? 12 : 3)
        }
        .frame(width: vertical ? 5 : nil, height: vertical ? nil : 5)
        .overlay(alignment: vertical ? .leading : .top) { Rule(vertical: vertical) }
        .overlay(alignment: vertical ? .trailing : .bottom) { Rule(vertical: vertical) }
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering { (vertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() }
            else { NSCursor.pop() }
            over = hovering
        }
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { drag in
                if origin == nil { origin = current }
                let delta = vertical ? (reverse ? -drag.translation.width : drag.translation.width) : -drag.translation.height
                size = max(range.lowerBound, min(range.upperBound, (origin ?? current) + delta))
            }.onEnded { _ in origin = nil })
        .accessibilityLabel("Resize pane")
        .accessibilityAdjustableAction { direction in
            size = max(range.lowerBound, min(range.upperBound, current + (direction == .increment ? 10 : -10)))
        }
    }
}
