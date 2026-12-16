import SwiftUI

struct HexInspector: View {
    @Bindable var model: Workspace
    @Environment(\.colorScheme) private var scheme

    @GestureState private var drag: HexSelection?
    @FocusState private var focused: Bool

    private static let pageStep: UInt64 = 96 * 16
    private static let hex = (0...255).map { String(format: "%02X", $0) }
    private static let ascii = (0...255).map { (32...126).contains($0) ? String(UnicodeScalar($0)!) : "." }

    var body: some View {
        let style = CodeStyle(fontSize: model.fontSize, dark: scheme == .dark)
        let bytes = model.rawBytes
        let base = model.base
        let selected = model.address
        let rowAddress: (UInt64) -> UInt64 = { value in base + ((value - min(value, base)) / 16) * 16 }
        let digits = base.padded(model.bits).count
        let rows = stride(from: 0, to: bytes.count, by: 16).map { base + UInt64($0) }
        let width = style.characterWidth
        let grid = HexGrid(base: base, count: bytes.count, columns: 16, digits: digits,
                           characterWidth: width, rowHeight: style.lineHeight)
        let selection = drag ?? model.hexSelection
        let picked = selection.bytes(in: bytes, base: base)
        GeometryReader { geometry in
            ScrollView(.horizontal) {
                VStack(spacing: 0) {
                    header(style: style, digits: digits, count: picked.count)
                    Divider()
                    ScrollViewReader { reader in
                        ScrollView(.vertical) {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(rows, id: \.self) { address in
                                    let offset = Int(address - base)
                                    let chunk = bytes[offset..<min(offset + 16, bytes.count)]
                                    byteLine(address, chunk: chunk, style: style, grid: grid, picked: picked)
                                }
                            }
                            .contentShape(Rectangle())
                            .gesture(dragSelection(grid))
                            .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                                guard let cursor = grid.address(at: tap.location) else { return }
                                let anchor = NSEvent.modifierFlags.contains(.shift) ? model.hexSelection.anchor : cursor
                                model.selectBytes(HexSelection(anchor: anchor, cursor: cursor))
                                focused = true
                            })
                            .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { tap in
                                if let cursor = grid.address(at: tap.location) { model.navigate(to: cursor) }
                            })
                            .padding(.horizontal, 10)
                            .padding(.vertical, 2)
                        }
                        .focusable()
                        .focused($focused)
                        .focusEffectDisabled()
                        .onCopyCommand {
                            guard !picked.isEmpty else { return [] }
                            return [NSItemProvider(object: picked.hexText as NSString)]
                        }
                        .onChange(of: rows.first, initial: true) { _, _ in
                            reader.scrollTo(rowAddress(selected), anchor: .center)
                        }
                        .onChange(of: selected) { _, value in
                            if model.containsByte(value) { reader.scrollTo(rowAddress(value)) }
                        }
                    }
                }
                .frame(width: max(geometry.size.width, CGFloat(digits + 69) * width + 32),
                       height: geometry.size.height, alignment: .topLeading)
            }
        }
        .background(Color(nsColor: style.backgroundColor))
    }

    private func dragSelection(_ grid: HexGrid) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .updating($drag) { value, selection, _ in
                selection = grid.selection(from: value.startLocation, to: value.location)
            }
            .onEnded { value in
                guard let selection = grid.selection(from: value.startLocation, to: value.location) else { return }
                model.selectBytes(selection)
                focused = true
            }
    }

    private func header(style: CodeStyle, digits: Int, count: Int) -> some View {
        let mapping = model.info?.mapping(at: model.address)
        let first = mapping?.lowerBound ?? 0
        let last = mapping?.upperBound ?? .max
        let width = style.characterWidth
        return HStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    model.navigate(to: model.address - min(model.address - first, Self.pageStep), in: .hex)
                } label: { Image(systemName: "chevron.up") }
                    .disabled(model.address == first)
                    .help("Previous page")
                Button {
                    model.navigate(to: model.address + min(last - model.address, Self.pageStep), in: .hex)
                } label: { Image(systemName: "chevron.down") }
                    .disabled(model.address == last)
                    .help("Next page")
                if digits > 8 { Text("Address") }
            }
            .buttonStyle(.plain)
            .font(.system(size: 11))
            .frame(width: CGFloat(digits + 2) * width, alignment: .leading)
            Text("00 01 02 03 04 05 06 07  08 09 0A 0B 0C 0D 0E 0F   ASCII")
                .font(Font(style.font))
            Spacer(minLength: 0)
            if count > 1 { Text("\(count) bytes").font(.caption.monospacedDigit()) }
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .frame(height: max(23, style.lineHeight + 6))
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func byteLine(_ address: UInt64, chunk: ArraySlice<UInt8>, style: CodeStyle,
                          grid: HexGrid, picked: ArraySlice<UInt8>) -> some View {
        let active = model.address >= address && model.address - address < UInt64(chunk.count)
        let index = active ? Int(model.address - address) : 0
        let hex = chunk.map { Self.hex[Int($0)] }
        let ascii = chunk.map { Self.ascii[Int($0)] }.joined()
        let bytes = hex.prefix(8).joined(separator: " ") + "  " + hex.dropFirst(8).joined(separator: " ")
        func colored(_ text: String, _ color: NSColor) -> AttributedString {
            var part = AttributedString(text)
            part.foregroundColor = Color(nsColor: color)
            return part
        }

        var line = colored(address.padded(model.bits) + "  ", style.addressColor)
        let paddedBytes = bytes.padding(toLength: grid.asciiStart - grid.hexStart, withPad: " ", startingAt: 0)
        line.append(colored(paddedBytes, style.foregroundColor))
        line.append(colored(ascii, style.xrefColor))
        let overlap = chunk.indices.clamped(to: picked.indices)
        if !overlap.isEmpty {
            let first = overlap.lowerBound - chunk.startIndex
            let last = overlap.upperBound - chunk.startIndex - 1
            let hexRange = grid.hexColumn(first)..<(grid.hexColumn(last) + 2)
            let asciiRange = (grid.asciiStart + first)..<(grid.asciiStart + last + 1)
            for range in [hexRange, asciiRange] {
                let start = line.characters.index(line.startIndex, offsetBy: range.lowerBound)
                let end = line.characters.index(line.startIndex, offsetBy: range.upperBound)
                line[start..<end].backgroundColor = Color(nsColor: style.tokenColor)
            }
        }

        return Text(line)
            .font(Font(style.font))
            .fixedSize()
            .frame(height: style.lineHeight)
            .contentShape(Rectangle())
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(active ? Color(nsColor: style.selectionColor) : Color.clear)
            .contextMenu {
                let target = address + UInt64(index)
                Button("Jump to disassembly") { model.navigate(to: target) }
                Button("List cross references") { model.perform(.xrefs, at: target) }
                Divider()
                Button("Copy address") { model.perform(.copyAddress, at: target) }
                if picked.count > 1 {
                    Button("Copy selection as hex") { copyText(picked.hexText) }
                    Button("Copy selection as ASCII") { copyText(picked.asciiText) }
                    Divider()
                }
                Button("Copy hex row") { copyText(hex.joined(separator: " ")) }
                Button("Copy ASCII row") { copyText(ascii) }
            }
    }
}
