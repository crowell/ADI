import SwiftUI

struct HexInspector: View {
    @Bindable var model: Workspace
    @Environment(\.colorScheme) private var scheme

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
        GeometryReader { geometry in
            ScrollView(.horizontal) {
                VStack(spacing: 0) {
                    header(style: style, digits: digits)
                    Divider()
                    ScrollViewReader { reader in
                        ScrollView(.vertical) {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(rows, id: \.self) { address in
                                    let offset = Int(address - base)
                                    let chunk = bytes[offset..<min(offset + 16, bytes.count)]
                                    byteLine(address, chunk: chunk, style: style, digits: digits)
                                }
                            }
                            .padding(.vertical, 2)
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

    private func header(style: CodeStyle, digits: Int) -> some View {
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
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .frame(height: max(23, style.lineHeight + 6))
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func byteLine(_ address: UInt64, chunk: ArraySlice<UInt8>, style: CodeStyle, digits: Int) -> some View {
        let active = model.address >= address && model.address - address < UInt64(chunk.count)
        let index = active ? Int(model.address - address) : 0
        let hex = chunk.map { Self.hex[Int($0)] }
        let ascii = chunk.map { Self.ascii[Int($0)] }.joined()
        let bytes = hex.prefix(8).joined(separator: " ") + "  " + hex.dropFirst(8).joined(separator: " ")
        let start = digits + 2
        let asciiStart = start + 51
        func colored(_ text: String, _ color: NSColor) -> AttributedString {
            var part = AttributedString(text)
            part.foregroundColor = Color(nsColor: color)
            return part
        }

        var line = colored(address.padded(model.bits) + "  ", style.addressColor)
        let paddedBytes = bytes.padding(toLength: 51, withPad: " ", startingAt: 0)
        line.append(colored(paddedBytes, style.foregroundColor))
        line.append(colored(ascii, style.xrefColor))
        if active {
            let offset = start + 3 * index + (index >= 8 ? 1 : 0)
            for (column, length) in [(offset, 2), (asciiStart + index, 1)] {
                let start = line.characters.index(line.startIndex, offsetBy: column)
                let end = line.characters.index(start, offsetBy: length)
                line[start..<end].backgroundColor = Color(nsColor: style.tokenColor)
            }
        }

        func select(at point: CGPoint) {
            let column = Int(point.x / style.characterWidth)
            let position: Int
            switch column {
            case ..<start: position = 0
            case start..<(start + 24): position = (column - start) / 3
            case (start + 25)..<(start + 48): position = (column - start - 1) / 3
            case asciiStart..<(asciiStart + 16): position = column - asciiStart
            default: return
            }
            if position < chunk.count { model.select(address + UInt64(position), in: .hex) }
        }

        return Text(line)
            .font(Font(style.font))
            .fixedSize()
            .frame(height: style.lineHeight)
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { select(at: $0.location) })
            .simultaneousGesture(SpatialTapGesture(count: 2).onEnded {
                select(at: $0.location)
                model.show(.disassembly)
            })
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(active ? Color(nsColor: style.selectionColor) : Color.clear)
            .contextMenu {
                let target = address + UInt64(index)
                Button("Jump to disassembly") { model.navigate(to: target) }
                Button("List cross references") { model.perform(.xrefs, at: target) }
                Divider()
                Button("Copy address") { model.perform(.copyAddress, at: target) }
                Button("Copy hex row") { copyText(hex.joined(separator: " ")) }
                Button("Copy ASCII row") { copyText(ascii) }
            }
    }
}
