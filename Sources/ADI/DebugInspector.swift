import SwiftUI

struct DebugInspector: View {
    @Bindable var model: Workspace
    let pane: DebugPane

    var body: some View {
        let running = pane != .breakpoints && model.debugger.phase == .running
        Group {
            if pane == .registers {
                RegistersView(model: model)
            } else {
                DebuggerTable(model: model, pane: pane).id(pane)
            }
        }
        .accessibilityLabel(pane.rawValue)
        .disabled(running)
        .opacity(running ? 0.35 : 1)
        .overlay(alignment: .bottomTrailing) {
            if running && emptyMessage == nil {
                Text("Last stop")
                    .font(.caption)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 3))
                    .padding(4)
            }
        }
        .overlay {
            if let message = emptyMessage {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.top, pane == .registers ? 0 : 20)
                    .allowsHitTesting(false)
            }
        }
    }

    private var emptyMessage: String? {
        let session = model.debugger
        switch pane {
        case .breakpoints:
            return session.breakpoints.isEmpty ? "Press F2 on an instruction to add a breakpoint." : nil
        case .registers where !session.registers.isEmpty, .locals where !session.locals.isEmpty,
             .frames where !session.frames.isEmpty, .threads where !session.threads.isEmpty:
            return nil
        default: break
        }
        switch session.phase {
        case .running: return "Process running"
        case .launching: return "Starting process…"
        case .stopping: return "Stopping process…"
        case .paused:
            switch pane {
            case .locals: return "No local variables in this frame"
            case .registers: return "No registers available"
            case .threads: return "No threads available"
            case .frames: return "No frames available"
            case .breakpoints: return nil
            }
        case .failed: return "Debugger unavailable. See Output for details."
        case .exited: return "Process exited"
        case .idle: return "Start debugging with F9."
        }
    }
}

private extension Workspace {
    func debugLabel(for address: UInt64) -> String {
        if let function = info?.function(at: address) {
            let delta = address - function.address
            return function.displayName + (delta == 0 ? "" : "+" + delta.hex)
        }
        if let segment = info?.section(at: address) {
            return segment.shortName + ":" + address.hex
        }
        return address.r2Address
    }

    func followDebugValue(_ address: UInt64) {
        let executable = info?.function(at: address) != nil
            || info?.section(at: address)?.permissions.contains("x") == true
        navigate(to: address, in: executable ? .disassembly : .hex)
    }
}

/// LLDB may append a symbol or string summary after a numeric value.
enum DebugRegisterFormat {
    static func number(_ value: String) -> UInt64? {
        guard let token = value.split(whereSeparator: \.isWhitespace).first else { return nil }
        if token.lowercased().hasPrefix("0x") { return UInt64(token.dropFirst(2), radix: 16) }
        return UInt64(token)
    }

    static func flags(name: String, value: String) -> [String] {
        guard let word = number(value) else { return [] }
        let fields: [(String, Int)]
        switch name.lowercased() {
        case "cpsr", "nzcv", "pstate":
            fields = [("N", 31), ("Z", 30), ("C", 29), ("V", 28)]
        case "eflags", "rflags", "flags":
            fields = [("CF", 0), ("PF", 2), ("AF", 4), ("ZF", 6), ("SF", 7),
                      ("TF", 8), ("IF", 9), ("DF", 10), ("OF", 11)]
        default: return []
        }
        return fields.map { "\($0.0) \((word >> $0.1) & 1)" }
    }
}

private struct RegistersView: View {
    let model: Workspace
    @Environment(\.colorScheme) private var scheme
    @State private var selected: String?
    @FocusState private var focused: Bool

    private var session: DebugSession { model.debugger }
    private var style: CodeStyle { CodeStyle(fontSize: model.fontSize, dark: scheme == .dark) }
    private var flags: [String] {
        for register in session.registers {
            let bits = DebugRegisterFormat.flags(name: register.name, value: register.value)
            if !bits.isEmpty { return bits }
        }
        return []
    }

    var body: some View {
        let values = session.registers
        let bits = flags
        let nameWidth = CGFloat(values.map { $0.name.count }.max() ?? 4) * style.characterWidth
        VStack(spacing: 0) {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(values) { item in
                            register(item, nameWidth: nameWidth).id(item.id)
                        }
                    }.padding(.vertical, 2)
                }
                .focusable()
                .focused($focused)
                .focusEffectDisabled()
                .onChange(of: focused) { _, value in model.registerInspectorFocused = value }
                .onDisappear { model.registerInspectorFocused = false }
                .onMoveCommand { direction in
                    guard !values.isEmpty, direction == .down || direction == .up else { return }
                    let index = values.firstIndex { $0.id == selected } ?? (direction == .up ? values.count : -1)
                    let next = values[min(values.count - 1, max(0, index + (direction == .up ? -1 : 1)))]
                    selected = next.id
                    reader.scrollTo(next.id)
                }
                .onKeyPress(.return) {
                    guard let item = values.first(where: { $0.id == selected }),
                          let target = destination(item) else { return .ignored }
                    model.followDebugValue(target)
                    return .handled
                }
                .onCopyCommand {
                    guard let item = values.first(where: { $0.id == selected }) else { return [] }
                    return [NSItemProvider(object: item.value as NSString)]
                }
            }
            if !bits.isEmpty {
                Divider()
                ScrollView(.horizontal) {
                    Text(bits.joined(separator: "   "))
                        .font(.custom("Menlo", size: model.fontSize))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .textSelection(.enabled)
                }.frame(height: style.lineHeight + 6).background(Color.primary.opacity(0.06))
            }
        }.background(Color(nsColor: style.color(0xccffff, 0x183337)))
    }

    private func destination(_ register: DebugValue) -> UInt64? {
        guard let runtime = DebugRegisterFormat.number(register.value) else { return nil }
        return session.staticAddress(for: runtime)
    }

    private func register(_ item: DebugValue, nameWidth: CGFloat) -> some View {
        let changed = session.changedRegisters.contains(item.name)
        let target = destination(item)
        let label = target.map { model.debugLabel(for: $0) }
        let isSelected = selected == item.id
        let selectedInk = isSelected && focused
        let value = item.value
        let hex = value.lowercased().hasPrefix("0x") ? String(value.dropFirst(2).prefix(while: \.isHexDigit)).uppercased() : ""
        let row = HStack(spacing: 6) {
            Text(item.name.uppercased())
                .foregroundStyle(selectedInk ? Color.white : Color(nsColor: style.labelColor))
                .frame(width: nameWidth, alignment: .leading)
            Text(verbatim: hex.isEmpty ? value : hex)
                .fontWeight(changed ? .bold : .regular)
                .foregroundStyle(selectedInk ? Color.white : ink(for: item, target: target, changed: changed))
                .layoutPriority(1)
            if let label {
                Text(verbatim: "→ " + label)
                    .foregroundStyle(selectedInk ? Color.white : Color(nsColor: style.foregroundColor))
            }
            Spacer(minLength: 0)
        }
        .font(.custom("Menlo", size: model.fontSize))
        .lineLimit(1)
        .frame(height: max(18, style.lineHeight + 3))
        .padding(.horizontal, 6)

        let selectionColor = focused ? Color.accentColor : Color.primary.opacity(0.12)
        let description = item.name + " = " + value
        return row
            .background(isSelected ? selectionColor : Color.clear)
            .contentShape(Rectangle())
            .help(description + (changed ? "\nChanged since the previous stop" : ""))
            .onTapGesture {
                selected = item.id
                focused = true
            }
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                if let target { model.followDebugValue(target) }
            })
            .contextMenu {
                if let target {
                    Button("Jump to address") { model.followDebugValue(target) }
                    Button("Show in Hex View") { model.navigate(to: target, in: .hex) }
                    Divider()
                }
                Button("Copy value") { copyText(value) }
                Button("Copy register") { copyText(description) }
                Button("Copy all registers") { copyText(session.registers.map { "\($0.name)\t\($0.value)" }.joined(separator: "\n")) }
            }
    }

    private func ink(for item: DebugValue, target: UInt64?, changed: Bool) -> Color {
        if changed { return Color(nsColor: style.color(0xbb4900, 0xffac48)) }
        if let target {
            if let segment = model.info?.section(at: target) {
                if segment.permissions.contains("x") { return Color(nsColor: style.color(0xc10973, 0xff78cc)) }
                if !segment.permissions.contains("w") { return Color(nsColor: style.color(0x8827b8, 0xd598ff)) }
            }
            return Color(nsColor: style.color(0x2056be, 0x6fb3ff))
        }
        if ["sp", "rsp", "esp", "fp", "ebp", "rbp"].contains(item.name.lowercased()) {
            return Color(nsColor: style.color(0x007981, 0x62d4d9))
        }
        return .primary
    }
}

private struct DebuggerTable: View {
    let model: Workspace
    let pane: DebugPane
    @State private var selection: String?

    private struct Row: Identifiable {
        let id: String
        let name: String
        let value: String
        let detail: String
        let address: UInt64?
        var text: String { [name, value, detail].joined(separator: "\t") }
    }

    private var session: DebugSession { model.debugger }

    private var current: String? {
        switch pane {
        case .threads: return session.selectedThread.map(String.init)
        case .frames: return session.selectedFrame.map(String.init)
        default: return nil
        }
    }

    private var rows: [Row] {
        switch pane {
        case .registers: return []
        case .locals:
            return session.locals.map { local in
                let pointer = DebugRegisterFormat.number(local.value).flatMap(session.staticAddress)
                return Row(id: local.id, name: local.name, value: local.value, detail: local.type, address: pointer)
            }
        case .threads:
            return session.threads.map { thread in
                Row(id: String(thread.id), name: String(thread.id), value: String(thread.id, radix: 16, uppercase: true),
                    detail: thread.name, address: nil)
            }
        case .frames:
            return session.frames.map { frame in
                Row(id: String(frame.id), name: frame.runtimeAddress?.padded(model.bits) ?? "—",
                    value: frame.name, detail: frame.location, address: frame.address)
            }
        case .breakpoints:
            return session.breakpoints.sorted().map { address in
                let state = !session.active ? "Enabled" : session.verifiedBreakpoints.contains(address) ? "Verified" : "Pending"
                return Row(id: address.hex, name: address.r2Address, value: model.debugLabel(for: address),
                           detail: state, address: address)
            }
        }
    }

    @ViewBuilder
    private func table(_ data: [Row]) -> some View {
        switch pane {
        case .locals:
            Table(data, selection: $selection) {
                TableColumn("Name", value: \.name).width(min: 54, ideal: 85)
                TableColumn("Value") { row in
                    mono(row.value).help(row.value)
                }.width(min: 60, ideal: 125)
                TableColumn("Type", value: \.detail).width(min: 45, ideal: 90)
            }
        case .threads:
            Table(data, selection: $selection) {
                TableColumn("Decimal") { row in
                    HStack(spacing: 4) { indicator(row); mono(row.name) }
                }.width(min: 64, ideal: 86)
                TableColumn("Hex") { row in mono(row.value) }.width(min: 48, ideal: 64)
                TableColumn("Name") { row in
                    Text(verbatim: row.detail).lineLimit(1).help(row.detail)
                }.width(min: 70, ideal: 166)
            }
        case .frames:
            Table(data, selection: $selection) {
                TableColumn("Address") { row in
                    HStack(spacing: 4) { indicator(row); mono(row.name) }
                        .help(row.address.map { "Static address " + $0.r2Address } ?? "Outside the loaded image")
                }.width(min: 110, ideal: 145)
                TableColumn("Function") { row in
                    Text(verbatim: row.value).lineLimit(1).help(row.value)
                }.width(min: 64, ideal: 115)
                TableColumn("Source") { row in
                    Text(verbatim: row.detail).lineLimit(1).help(row.detail)
                }.width(min: 52, ideal: 100)
            }
        case .breakpoints:
            Table(data, selection: $selection) {
                TableColumn("Location") { row in
                    HStack(spacing: 5) {
                        Image(systemName: row.detail == "Pending" ? "circle" : "circle.fill")
                            .font(.system(size: 8)).foregroundStyle(.red)
                        mono(row.name)
                    }
                }.width(min: 90, ideal: 122)
                TableColumn("Function") { row in
                    Text(verbatim: row.value).lineLimit(1).help(row.value)
                }.width(min: 64, ideal: 130)
                TableColumn("State", value: \.detail).width(min: 52, ideal: 70, max: 95)
            }
        case .registers: EmptyView()
        }
    }

    var body: some View {
        let data = rows
        let selected = data.first { $0.id == selection }
        table(data)
            .tableStyle(.inset(alternatesRowBackgrounds: false))
            .environment(\.defaultMinListRowHeight, 18)
            .controlSize(.small)
            .onChange(of: current, initial: true) { _, value in
                if pane == .frames || pane == .threads { selection = value }
            }
            .contextMenu(forSelectionType: String.self) { ids in
                if let row = data.first(where: { ids.contains($0.id) }) {
                    menu(row)
                }
            } primaryAction: { ids in
                if let row = data.first(where: { ids.contains($0.id) }) { open(row) }
            }
            .onKeyPress(.return) {
                guard let selected else { return .ignored }
                open(selected)
                return .handled
            }
            .onKeyPress(.delete) {
                guard pane == .breakpoints, let at = selected?.address else { return .ignored }
                model.toggleBreakpoint(at)
                return .handled
            }
            .onCopyCommand {
                guard let selected else { return [] }
                return [NSItemProvider(object: selected.text as NSString)]
            }
    }

    private func mono(_ text: String) -> some View {
        Text(verbatim: text).font(.custom("Menlo", size: model.fontSize - 1)).lineLimit(1)
    }

    private func indicator(_ row: Row) -> some View {
        Image(systemName: row.id == current ? "arrowtriangle.right.fill" : pane.icon)
            .font(.system(size: 10))
            .foregroundStyle(row.id == current ? Color.orange : Color.secondary)
            .frame(width: 12)
            .accessibilityLabel(row.id == current ? "Current" : "")
    }

    @ViewBuilder
    private func menu(_ row: Row) -> some View {
        if pane == .threads { Button("Select thread") { open(row) } }
        if pane == .frames { Button("Select frame") { open(row) } }
        if pane == .breakpoints, let address = row.address {
            Button("Remove breakpoint") { model.toggleBreakpoint(address) }
        }
        if let address = row.address {
            Button("Jump to address") { model.followDebugValue(address) }
            Button("Show in Hex View") { model.navigate(to: address, in: .hex) }
            Divider()
            Button("Copy static address") { copyText(address.r2Address) }
        }
        if pane == .frames { Button("Copy runtime address") { copyText(row.name) } }
        if pane == .locals { Button("Copy value") { copyText(row.value) } }
        Button("Copy row") { copyText(row.text) }
    }

    private func open(_ row: Row) {
        switch pane {
        case .threads:
            if let id = Int(row.id) { session.selectThread(id) }
        case .frames:
            if let id = Int(row.id) { session.selectFrame(id) }
        case .breakpoints, .locals:
            if let address = row.address { model.followDebugValue(address) }
        case .registers: break
        }
    }
}
