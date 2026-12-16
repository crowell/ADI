import SwiftUI

extension Color {
    static let workspaceLine = Color.primary.opacity(0.26)
    static let workSurface = Color(nsColor: .textBackgroundColor)
    static let chrome = Color(nsColor: .windowBackgroundColor)
    static let insetSurface = Color(nsColor: .controlBackgroundColor)
    static let tabBlue = Color(red: 0.025, green: 0.45, blue: 0.93)
}

struct Metal: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        LinearGradient(colors: scheme == .dark ? [Color(white: 0.25), Color(white: 0.18)] :
                        [Color(white: 0.965), Color(white: 0.84)], startPoint: .top, endPoint: .bottom)
    }
}

struct Rule: View {
    var vertical = false
    var body: some View {
        Color.workspaceLine.frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
    }
}

private struct Grip: View {
    var body: some View {
        VStack(spacing: 3) {
            ForEach(0..<5) { _ in Circle().fill(.secondary.opacity(0.62)).frame(width: 1.8, height: 1.8) }
        }.frame(width: 10)
    }
}

struct IconButton: View {
    let icon: String
    let hint: String
    var color: Color = .primary
    var selected = false
    var size: CGFloat = 15
    var width: CGFloat = 27
    var action: () -> Void
    @State private var hovered = false
    @Environment(\.isEnabled) private var enabled

    init(_ icon: String, _ hint: String, color: Color = .primary, selected: Bool = false,
         size: CGFloat = 15, width: CGFloat = 27, action: @escaping () -> Void) {
        self.icon = icon
        self.hint = hint
        self.color = color
        self.selected = selected
        self.size = size
        self.width = width
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .medium))
                .symbolRenderingMode(.palette)
                .foregroundStyle(color, .primary)
                .frame(width: width, height: min(width, 25))
                .background {
                    if enabled && (hovered || selected) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(selected ? Color.blue.opacity(0.17) : Color.primary.opacity(0.11))
                            .stroke(selected ? .blue.opacity(0.48) : Color.primary.opacity(0.12), lineWidth: 0.7)
                    }
                }
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(hint).accessibilityLabel(hint)
            .onHover { hovered = $0 }.opacity(enabled ? 1 : 0.42)
    }
}

struct WorkspaceToolbar: View {
    @Bindable var model: Workspace
    private let teal = Color(red: 0.01, green: 0.58, blue: 0.61)

    var body: some View {
        ViewThatFits(in: .horizontal) {
            buttons(compact: false)
            buttons(compact: true)
        }.padding(.horizontal, 5).frame(height: 33).background(Metal())
    }

    func buttons(compact: Bool) -> some View {
        HStack(spacing: 2) {
            Grip()
            IconButton("folder.fill", "Open file (⌘O)", color: .orange) { model.chooseFile() }
            IconButton("externaldrive.fill", "Save database as… (⌘S)", color: teal) { model.saveAs() }
            Grip()
            IconButton("arrowshape.backward.fill", "Jump back (Esc)", color: .orange) { model.move(forward: false) }
                .disabled(model.history.previous.isEmpty)
            IconButton("arrowshape.forward.fill", "Jump forward (⌘])", color: teal) { model.move(forward: true) }
                .disabled(model.history.next.isEmpty)
            Grip()
            IconButton("magnifyingglass", "Find (⌘F)", color: teal) { model.find() }
            if !compact {
                IconButton("text.magnifyingglass", "Filter functions (⇧F)", color: teal) {
                    model.reveal(.functions)
                    model.focusFilter += 1
                }
            }
            IconButton("arrow.turn.down.right", "Jump to address (G)", color: teal) { model.perform(.jump) }
            IconButton("arrow.triangle.branch", "Cross references (X)", color: .green) { model.perform(.xrefs) }
            Grip()
            IconButton("character.cursor.ibeam", "Rename (N)", color: .blue) { model.perform(.rename) }
                .disabled(!model.canRename)
            IconButton("square.and.pencil", "Edit comment (;)", color: .orange) { model.perform(.comment) }
            IconButton("t.square", "Set type (Y)", color: .blue) { model.perform(.setType) }
                .disabled(!model.canSetType)
            if !compact {
                IconButton("doc.on.doc", "Copy address", color: teal) { model.perform(.copyAddress) }
            }
            Grip()
            IconButton("list.bullet.rectangle", "Linear disassembly (Space)", color: .blue,
                       selected: !model.graphVisible && model.tab == .disassembly) {
                model.setGraphMode(false)
            }
            IconButton("flowchart", "Graph view (Space)", color: .green, selected: model.graphVisible) {
                model.setGraphMode(true)
            }.disabled(model.function == nil)
            IconButton("curlybraces", "Decompile function (F5)", color: .orange, selected: model.tab == .pseudo) {
                model.perform(.decompile)
            }
            if !compact {
                IconButton("number.square", "Hex view", color: .pink, selected: model.tab == .hex) { model.show(.hex) }
                IconButton("text.quote", "Strings (⇧S)", color: teal, selected: model.tab == .strings) { model.show(.strings) }
            }
            Grip()
            DebugToolbar(model: model, compact: compact)
            if !compact {
                Grip()
                IconButton("minus.magnifyingglass", "Zoom out (⌘−)") { model.changeZoom(-1) }
                IconButton("plus.magnifyingglass", "Zoom in (⌘+)") { model.changeZoom(1) }
                IconButton("arrow.up.left.and.down.right.magnifyingglass", "Fit graph or reset font (⌘0)") { model.changeZoom(0) }
            }
            Spacer(minLength: 5)
            if model.loading { ProgressView().controlSize(.small) }
            if !compact {
                Menu {
                    ForEach(Subview.allCases) { view in
                        Button { model.show(view) } label: { Label(view.rawValue, systemImage: view.icon) }
                    }
                } label: { Text(model.tab.rawValue) }
                    .fixedSize().frame(minWidth: 104)
            }
            Grip()
            IconButton("sidebar.left", "Functions", selected: model.showFunctions) { model.setVisible(.functions, !model.showFunctions) }
            IconButton("rectangle.bottomthird.inset.filled", "Output", selected: model.showOutput) { model.setVisible(.output, !model.showOutput) }
            IconButton("questionmark.circle", "Keyboard shortcuts") { model.dialog = .shortcuts }
        }
    }
}

enum RegionKind: String, CaseIterable {
    case library = "Library function"
    case regular = "Regular function"
    case code = "Instruction"
    case data = "Data"
    case unknown = "Unexplored"
    case external = "External symbol"
    var color: Color {
        switch self {
        case .library: Color(red: 0.51, green: 0.97, blue: 0.99)
        case .regular: Color(red: 0.0, green: 0.63, blue: 0.9)
        case .code: Color(red: 0.76, green: 0.47, blue: 0.33)
        case .data: Color(white: 0.75)
        case .unknown: Color(red: 0.71, green: 0.72, blue: 0.37)
        case .external: Color(red: 1, green: 0.61, blue: 1)
        }
    }
}

// Omit unmapped virtual address gaps, which can dwarf all the loaded segments combined.
struct AddressScale {
    struct Segment {
        var section: SectionInfo
        var offset: Double
    }
    struct Span {
        var offset: Double
        var count: Double
        var kind: RegionKind
    }
    var segments = [Segment]()
    var spans = [Span]()
    var count: Double = 0

    init(info: BinaryInfo) {
        for section in info.sections where section.size > 0 {
            let title = section.shortName.lowercased()
            let content: RegionKind
            if title.contains("stub") || title.contains("plt") { content = .external }
            else if title.contains("text") || title.contains("code") { content = .code }
            else if title.contains("bss") || title == "file" { content = .unknown }
            else { content = .data }
            segments.append(.init(section: section, offset: count))
            spans.append(.init(offset: count, count: Double(section.size), kind: content))
            count += Double(section.size)
        }
        count = max(count, 1)
        for function in info.functions {
            guard let segment = segments.first(where: { $0.section.contains(function.address) }) else { continue }
            let relative = function.address - segment.section.address
            let size = min(segment.section.size - relative, max(function.size, 1))
            spans.append(.init(offset: segment.offset + Double(relative), count: Double(size),
                               kind: function.isImport ? .external : .regular))
        }
    }

    func position(_ address: UInt64) -> Double? {
        guard let segment = segments.first(where: { $0.section.contains(address) }) else { return nil }
        return (segment.offset + Double(address - segment.section.address)) / count
    }

    func address(_ fraction: Double) -> UInt64? {
        let offset = max(0, min(1, fraction)) * count
        guard let segment = segments.last(where: { $0.offset <= offset }) else { return nil }
        let delta = UInt64(min(Double(UInt64.max).nextDown, max(0, offset - segment.offset)))
        return segment.section.address &+ min(segment.section.size - 1, delta)
    }
}

struct NavigationBand: View {
    @Bindable var model: Workspace
    let scale: AddressScale
    @State private var hover: UInt64?

    var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 4) {
                Grip()
                IconButton("backward.end.fill", "First segment", size: 9, width: 14) { jump(0) }
                GeometryReader { proxy in
                    let width = max(proxy.size.width, 1)
                    Canvas { ctx, size in
                        for span in scale.spans {
                            let rect = CGRect(x: span.offset * width / scale.count, y: 0,
                                              width: max(1, span.count * width / scale.count), height: size.height)
                            ctx.fill(Path(rect), with: .color(span.kind.color))
                        }
                    }.background(Color.black)
                    .overlay(alignment: .leading) {
                        if let pos = scale.position(model.address) {
                            Rectangle().fill(.yellow).frame(width: 3).shadow(color: .black.opacity(0.5), radius: 1)
                                .offset(x: pos * width)
                        }
                        if let hover, let pos = scale.position(hover) {
                            Rectangle().fill(.primary).frame(width: 1).offset(x: pos * width)
                        }
                    }.contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point): hover = scale.address(point.x / width)
                        case .ended: hover = nil
                        }
                    }
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { hover = scale.address($0.location.x / width) }
                        .onEnded { jump($0.location.x / width) })
                }.frame(height: 19)
                IconButton("forward.end.fill", "Last segment", size: 9, width: 14) { jump(1) }
            }.frame(height: 22)
            if model.showLegend {
                HStack(spacing: 12) {
                    ForEach(RegionKind.allCases, id: \.self) { kind in
                        HStack(spacing: 6) {
                            Rectangle().fill(kind.color).frame(width: 15, height: 15)
                            Text(kind.rawValue)
                        }.fixedSize()
                    }
                    Spacer(minLength: 0)
                    if let hover {
                        Text("\(model.info?.section(at: hover)?.shortName ?? ""):\(hover.hex)")
                            .font(.system(size: 11, design: .monospaced)).lineLimit(1)
                    }
                }.padding(.leading, 10).padding(.trailing, 18).frame(height: 20)
            }
        }.font(.system(size: 12)).padding(.vertical, 4).padding(.horizontal, 4)
            .background(Color.chrome)
            .contextMenu { Toggle("Show legend", isOn: $model.showLegend) }
    }

    private func jump(_ fraction: Double) {
        guard let value = scale.address(fraction) else { return }
        if let function = model.info?.function(at: value), model.tab != .hex {
            model.navigate(to: function.address, in: model.tab == .pseudo ? .pseudo : .disassembly)
        } else {
            model.navigate(to: value, in: .hex)
        }
    }
}
