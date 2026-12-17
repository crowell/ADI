#if os(Linux) || os(Windows)
import Foundation
import SwiftUI

/// Canvas draws both views from the same runs used for operand hit testing.
/// The document stays in unscaled points, including during a zoom or pan.
struct LinuxDisassembly: View {
    let blocks: [BasicBlock]
    let instructions: [Instruction]
    let function: FunctionInfo?
    let functions: [FunctionInfo]
    let generation: UInt64
    let extend: (ListingDirection, Int) -> Void
    let graph: Bool
    let arm: Bool
    let address: UInt64
    let selectedOperand: AssemblyToken?
    let zoom: CGFloat
    let select: (UInt64, AssemblyToken?) -> Void
    let follow: (UInt64) -> Void
    var breakpoints: Set<UInt64> = []
    var programCounter: UInt64?

    @State private var cache = AssemblyCache()
    @State private var folded = Set<UInt64>()
    @State private var position = ScrollPosition()
    @State private var previous: AssemblyScroll?
    @State private var dragOrigin: CGPoint?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let input = AssemblyDocument.Input(blocks: graph ? blocks : [], lines: graph ? [] : instructions,
                                           function: graph ? function : nil, graph: graph, arm: arm, folded: folded,
                                           functions: functions)
        let page = cache.document(for: input)
        GeometryReader { proxy in
            let view = AssemblyViewport(page: page, size: proxy.size, zoom: zoom)
            let shift = previous?.shift(to: view, generation: generation) ?? 0
            let viewport = (previous?.rect ?? .zero).offsetBy(dx: 0, dy: shift)
            ScrollViewReader { reader in
                ScrollView([.horizontal, .vertical]) {
                    Canvas { context, _ in
                        view.draw(in: &context, visible: viewport, address: address, operand: selectedOperand,
                                  breakpoints: breakpoints, programCounter: programCounter,
                                  dark: scheme == .dark)
                    }
                    .frame(width: view.size.width, height: view.size.height)
                    .id("assembly")
                    .onTapGesture { (point: CGPoint) in
                        guard let hit = view.hit(point) else { return }
                        if hit.header {
                            if folded.contains(hit.address) { folded.remove(hit.address) }
                            else { folded.insert(hit.address) }
                        } else {
                            select(hit.address, hit.token)
                        }
                    }
                    .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { tap in
                        if let hit = view.hit(tap.location), let target = hit.target { follow(target) }
                    })
                    .simultaneousGesture(DragGesture(minimumDistance: 5, coordinateSpace: .global)
                        .onChanged { drag in
                            let origin = dragOrigin ?? viewport.origin
                            if dragOrigin == nil { dragOrigin = origin }
                            position.scrollTo(x: origin.x - drag.translation.width, y: origin.y - drag.translation.height)
                        }
                        .onEnded { _ in dragOrigin = nil })
                }
                .scrollPosition($position)
                .onScrollGeometryChange(for: AssemblyScroll.self, of: {
                    AssemblyScroll(view: view, rect: $0.visibleRect, generation: generation, address: address)
                }) { _, measured in
                    let old = previous
                    var scroll = measured
                    if shift != 0 {
                        // Qt can receive more wheel events while the next page is
                        // being decoded. Correct the latest offset in this layout.
                        scroll.rect.origin.y += shift
                        reader.scrollTo("assembly", anchor: scroll.anchor)
                        dragOrigin?.y += shift
                    }
                    previous = scroll
                    if let target = scroll.focusChange(from: old) {
                        position.scrollTo(point: target)
                    } else {
                        scroll.prefetch(extend)
                    }
                }
                .onChange(of: function?.address) { folded.removeAll() }
            }
        }
    }
}

// Keep regex parsing, text assembly and edge routing out of every scroll event.
private final class AssemblyCache {
    private var last: AssemblyDocument?

    func document(for input: AssemblyDocument.Input) -> AssemblyDocument {
        if let last, last.input == input { return last }
        let document = AssemblyDocument(input)
        last = document
        return document
    }
}

private struct AssemblyRow {
    enum Ink { case code, label, imported, data, detail, address }

    struct Run {
        let text: String
        let ink: Ink
        let token: AssemblyToken?
        let columns: Range<Int>
    }

    let address: UInt64
    var line: Instruction?
    var runs: [Run] = []
    var count: Int { runs.last?.columns.upperBound ?? 0 }

    mutating func add(_ text: String, _ ink: Ink = .code, token: AssemblyToken? = nil) {
        guard !text.isEmpty else { return }
        runs.append(Run(text: text, ink: ink, token: token, columns: count..<(count + text.count)))
    }

    mutating func instruction(_ instruction: Instruction, arm: Bool, labels: [UInt64: String], graph: Bool) {
        line = instruction
        var item = instruction
        if let destination = item.target, let name = labels[destination] {
            item.opcode = item.opcode.replacingOccurrences(of: "0x" + destination.hex, with: name,
                                                         options: [.caseInsensitive, .anchored, .backwards])
        }
        let parsed = AssemblyOperands(item, arm: arm)
        let source = parsed.source as NSString
        let start = count
        add(parsed.mnemonic)
        if source.length > 0 { add(String(repeating: " ", count: max(1, 10 - parsed.mnemonic.count))) }
        var cursor = 0
        var types = [String]()
        for part in parsed.parts {
            add(source.substring(with: NSRange(location: cursor, length: part.range.location - cursor)))
            let ink: Ink
            switch part.kind {
            case .number, .member, .variable: ink = .data
            case .imported: ink = .imported
            case .symbol, .location: ink = .label
            default: ink = .code
            }
            add(part.display, ink, token: part.token)
            if part.kind == .variable, let type = item.stackTypes[part.token.text], !types.contains(type) {
                types.append(type)
            }
            cursor = NSMaxRange(part.range)
        }
        add(source.substring(from: cursor))
        if let literal = item.stringLiteral {
            add(String(repeating: " ", count: max(1, start + 24 - count)) + "; ", .detail)
            if let label = item.stringLabel, !parsed.parts.contains(where: { $0.token.text == label }) {
                add(label, .label, token: AssemblyToken(text: label, target: item.target))
                add(" ")
            }
            let quoted = CodeStyle.quotedLiteral(literal, limit: graph ? 48 : 128)
            add(quoted, .detail, token: AssemblyToken(text: quoted, target: item.target))
        }
        if !types.isEmpty { add("  ; " + CodeStyle.oneLine(types.joined(separator: ", ")), .detail) }
        if !item.comment.isEmpty, !item.isAutomaticPrototype {
            let limit = graph ? 56 : 512
            let comment = CodeStyle.oneLine(String(item.comment.prefix(limit + 1)))
            add("  ; " + (comment.count > limit ? String(comment.prefix(limit - 1)) + "…" : comment), .label)
        }
    }

    func text(highlight: AssemblyToken?, dark: Bool) -> Text {
        var output = AttributedString()
        for run in runs {
            var piece = AttributedString(run.text)
            let rgb: UInt32
            switch run.ink {
            case .address: rgb = dark ? 0xb7bec6 : 0x25272e
            case .detail: rgb = dark ? 0xb8bcc8 : 0x6e7379
            case .code: rgb = dark ? 0xdbe2ff : 0x000080
            case .label: rgb = dark ? 0x9dbdff : 0x0034e6
            case .imported: rgb = dark ? 0xff80ef : 0xc200bd
            case .data: rgb = dark ? 0xffaa7f : 0x007400
            }
            piece.foregroundColor = Color(red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255,
                                          blue: Double(rgb & 255) / 255)
            if let highlight, run.token == highlight {
                piece.backgroundColor = dark ? Color(red: 0.43, green: 0.06, blue: 0.43) : Color(red: 1, green: 1, blue: 0.12)
            }
            output.append(piece)
        }
        return Text(output).font(AssemblyDocument.font)
    }
}

final class AssemblyDocument {
    struct Input: Equatable {
        let blocks: [BasicBlock]
        let lines: [Instruction]
        let function: FunctionInfo?
        let graph: Bool
        let arm: Bool
        let folded: Set<UInt64>
        var functions: [FunctionInfo] = []
    }

    static let font = Font.system(size: 13, design: .monospaced)
    static let cell: CGFloat = 8
    static let height: CGFloat = 17
    static let header: CGFloat = 20
    static let inset: CGFloat = 6
    let input: Input
    fileprivate let rows: [[AssemblyRow]]
    let edges: [GraphLayout.Edge]
    let boxes: [CGRect]
    let bounds: CGRect

    init(_ source: Input) {
        input = source
        var labels: [UInt64: String] = [:]
        if source.graph {
            let targets = Set(source.blocks.compactMap(\.jump))
            for block in source.blocks where targets.contains(block.address) {
                labels[block.address] = "loc_" + block.address.hex
            }
        } else {
            let sites = Set(source.lines.map(\.address))
            for line in source.lines where line.type.contains("jmp") {
                if let target = line.target, sites.contains(target) { labels[target] = "loc_" + target.hex }
            }
        }
        var functions = Dictionary(uniqueKeysWithValues: source.functions.map { ($0.address, $0) })
        if let function = source.function { functions[function.address] = function }
        for function in functions.values { labels[function.address] = CodeStyle.oneLine(function.displayName) }

        func preamble(_ address: UInt64) -> [AssemblyRow] {
            var result = [AssemblyRow]()
            if let function = functions[address], !function.signature.isEmpty {
                var signature = AssemblyRow(address: address)
                signature.add("; " + CodeStyle.oneLine(function.displaySignature), .detail)
                result.append(signature)
            }
            if let name = labels[address] {
                var label = AssemblyRow(address: address)
                label.add(name, .label, token: AssemblyToken(text: name, target: address))
                label.add(":", .label)
                result.append(label)
            }
            return result
        }

        if source.graph {
            rows = source.blocks.map { block in
                if source.folded.contains(block.address) { return [] }
                var group = preamble(block.address)
                for slot in block.stackVariables.prefix(12) {
                    var row = AssemblyRow(address: block.address)
                    row.add(slot.name, .code, token: AssemblyToken(text: slot.name))
                    row.add(" = " + slot.location, .data)
                    if let type = slot.type { row.add("  ; " + CodeStyle.oneLine(type), .detail) }
                    group.append(row)
                }
                for line in block.instructions {
                    var row = AssemblyRow(address: line.address)
                    row.instruction(line, arm: source.arm, labels: labels, graph: true)
                    group.append(row)
                }
                return group
            }
            let sizes = rows.map { group in
                CGSize(width: max(132, CGFloat(group.map(\.count).max() ?? 0) * Self.cell + 2 * Self.inset),
                       height: Self.header + (group.isEmpty ? 0 : CGFloat(group.count) * Self.height + 2 * Self.inset))
            }
            let layout = GraphLayout(blocks: source.blocks, sizes: sizes)
            edges = layout.edges
            boxes = layout.nodes
            bounds = layout.bounds.isNull ? .zero : layout.bounds
        } else {
            var listing = [AssemblyRow]()
            let bits = source.lines.contains { $0.address > UInt32.max } ? 64 : 32
            for line in source.lines {
                listing.append(contentsOf: preamble(line.address))
                var row = AssemblyRow(address: line.address)
                row.add(line.address.padded(bits) + "    ", .address)
                row.instruction(line, arm: source.arm, labels: labels, graph: false)
                listing.append(row)
            }
            rows = [listing]
            edges = []
            bounds = CGRect(x: 0, y: 0, width: CGFloat(listing.map(\.count).max() ?? 0) * Self.cell + 2 * Self.inset,
                            height: CGFloat(listing.count) * Self.height + 2 * Self.inset)
            boxes = [bounds]
        }
    }
}

/// The visible range belongs to a particular document. A prepend or a trim can
/// move it even if Qt reports identical scrollbar values and document sizes.
struct AssemblyScroll: Equatable {
    let view: AssemblyViewport
    var rect: CGRect
    let generation: UInt64
    let address: UInt64

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rect == rhs.rect && lhs.address == rhs.address && lhs.generation == rhs.generation &&
            lhs.view.page === rhs.view.page && lhs.view.zoom == rhs.view.zoom && lhs.view.size == rhs.view.size
    }

    // The target is the whole canvas. Identity at either edge maps to
    // zero or one and the available scroll range spans the points between.
    var anchor: UnitPoint {
        UnitPoint(x: rect.minX / max(1, view.size.width - rect.width),
                  y: rect.minY / max(1, view.size.height - rect.height))
    }

    func shift(to next: AssemblyViewport, generation: UInt64) -> CGFloat {
        guard generation == self.generation, view.zoom == next.zoom, view.page !== next.page,
              !view.page.input.graph, !next.page.input.graph else { return 0 }
        // Anchor the first visible instruction, including its fractional
        // position. Function headers and branch labels add rows of their own.
        let height = AssemblyDocument.height * view.zoom
        let top = AssemblyDocument.inset * view.zoom
        let index = max(0, Int(floor((rect.minY - top) / height)))
        let rows = view.page.rows[0]
        guard index < rows.count, let row = rows[index...].firstIndex(where: { $0.line != nil }),
              let point = next.focus(rows[row].address) else { return 0 }
        return (point.y - (top + (CGFloat(row) + 0.5) * height)).rounded()
    }

    func focusChange(from old: Self?) -> CGPoint? {
        let graph = view.page.input.graph
        // Loading another page must never pull the viewport back to the cursor.
        if let old, old.address == address, old.view.zoom == view.zoom, old.generation == generation,
           old.view.page.input.graph == graph {
            if !graph || (old.view.page === view.page && old.view.size == view.size) { return nil }
        }
        guard let point = view.focus(address) else { return nil }
        let visible = graph ? rect.contains(point) : (rect.minY..<rect.maxY).contains(point.y)
        guard !visible else { return nil }
        return CGPoint(x: graph ? point.x - rect.width / 2 : 0, y: point.y - rect.height / 2)
    }

    func prefetch(_ extend: (ListingDirection, Int) -> Void) {
        guard !view.page.input.graph else { return }
        ListingPager.prefetch(viewport: rect, contentHeight: view.size.height,
                              lineHeight: AssemblyDocument.height * view.zoom, request: extend)
    }
}

struct AssemblyViewport {
    typealias Document = AssemblyDocument
    let page: Document
    let size: CGSize
    let zoom: CGFloat
    let offset: CGPoint
    private let viewportWidth: CGFloat
    var header: CGFloat { page.input.graph ? Document.header : 0 }

    struct Hit {
        let address: UInt64
        var token: AssemblyToken?
        var target: UInt64?
        var header = false
    }

    init(page: Document, size: CGSize, zoom: CGFloat) {
        self.page = page
        let zoom = max(0.1, min(8, zoom))
        self.zoom = zoom
        viewportWidth = size.width / zoom
        let gap: CGFloat = page.input.graph ? 18 : 0
        let width = page.bounds.width * zoom
        self.size = CGSize(width: max(size.width, width + gap * 2),
                           height: max(size.height, page.bounds.height * zoom + gap * 2))
        let left = page.input.graph ? ((self.size.width - width) / 2).rounded() : 0
        offset = CGPoint(x: left - page.bounds.minX * zoom, y: gap - page.bounds.minY * zoom)
    }

    private func local(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - offset.x) / zoom, y: (point.y - offset.y) / zoom)
    }

    func focus(_ address: UInt64) -> CGPoint? {
        for (i, rows) in page.rows.enumerated() {
            guard let row = rows.firstIndex(where: { $0.line?.contains(address) == true }) else { continue }
            let box = page.boxes[i]
            let x = page.input.graph ? min(box.midX, box.minX + viewportWidth * 0.45) : Document.inset
            let y = box.minY + header + Document.inset + (CGFloat(row) + 0.5) * Document.height
            return CGPoint(x: offset.x + x * zoom, y: offset.y + y * zoom)
        }
        return nil
    }

    func hit(_ point: CGPoint) -> Hit? {
        let p = local(point)
        guard let index = page.boxes.firstIndex(where: { $0.contains(p) }) else { return nil }
        let box = page.boxes[index]
        if p.y < box.minY + header { return Hit(address: page.input.blocks[index].address, header: true) }
        let n = Int(floor((p.y - box.minY - header - Document.inset) / Document.height))
        guard page.rows[index].indices.contains(n) else { return nil }
        let row = page.rows[index][n]
        let col = Int(floor((p.x - box.minX - Document.inset) / Document.cell))
        let token = row.runs.first { $0.columns.contains(col) }?.token
        return Hit(address: row.address, token: token, target: token?.target ?? row.line?.target)
    }

    func draw(in context: inout GraphicsContext, visible: CGRect, address: UInt64, operand: AssemblyToken?,
              breakpoints: Set<UInt64>, programCounter: UInt64?, dark: Bool) {
        let paper = dark ? Color(white: 0.17) : .white
        let fill = dark ? Color(red: 0.12, green: 0.19, blue: 0.22) : Color(red: 0.86, green: 0.975, blue: 1)
        let gradient = Gradient(colors: [paper, fill])
        let shading = GraphicsContext.Shading.linearGradient(gradient, startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height))
        context.fill(Path(CGRect(origin: .zero, size: size)), with: page.input.graph ? shading : .color(paper))
        context.translateBy(x: offset.x, y: offset.y)
        context.scaleBy(x: zoom, y: zoom)
        let area = visible.isEmpty ? CGRect(x: 0, y: 0, width: 2048, height: 1600) : visible.insetBy(dx: -64, dy: -96)
        let clip = CGRect(origin: local(area.origin), size: CGSize(width: area.width / zoom, height: area.height / zoom))
        for edge in page.edges {
            guard let end = edge.points.last else { continue }
            let color: Color
            switch edge.kind {
            case .jump: color = dark ? .blue : Color(red: 0.06, green: 0.12, blue: 1)
            case .taken: color = dark ? .green : Color(red: 0, green: 0.5, blue: 0)
            case .fallthroughBranch: color = .red
            }
            var line = Path()
            line.addLines(edge.points)
            context.stroke(line, with: .color(color), lineWidth: max(edge.isLoop ? 2 : 1, 0.8 / zoom))
            var arrow = Path()
            arrow.addLines([end, CGPoint(x: end.x - 5, y: end.y - 10), CGPoint(x: end.x + 5, y: end.y - 10)])
            arrow.closeSubpath()
            context.fill(arrow, with: .color(color))
        }

        // Normalize Qt's actual monospace advance to the same cell width as
        // the diagram and pointer coordinates. Measure a run to avoid rounding.
        let sample = context.resolve(Text(verbatim: String(repeating: "0", count: 64)).font(Document.font))
        let advance = sample.measure(in: CGSize(width: 4096, height: 128)).width / 64
        let correction = Document.cell / max(1, advance)
        for (i, box) in page.boxes.enumerated() where box.intersects(clip) {
            if page.input.graph {
                let block = page.input.blocks[i]
                let active = block.instructions.contains { $0.contains(address) }
                drawBox(box, address: block.address, active: active, dark: dark, paper: paper, in: context)
            }
            let top = box.minY + header + Document.inset
            let first = max(0, Int(floor((clip.minY - top) / Document.height)))
            let end = min(page.rows[i].count, Int(ceil((clip.maxY - top) / Document.height)))
            guard first < end else { continue }
            for n in first..<end {
                let row = page.rows[i][n]
                let y = top + CGFloat(n) * Document.height
                let current = programCounter.map { row.line?.contains($0) == true } ?? false
                if current || row.line?.contains(address) == true {
                    let selection = CGRect(x: box.minX + 1, y: y, width: (page.input.graph ? box.width : size.width / zoom) - 2,
                                           height: Document.height)
                    let color = current ? Color.yellow.opacity(0.45) : Color(white: dark ? 0.26 : 0.90)
                    context.fill(Path(selection), with: .color(color))
                }
                if let line = row.line, breakpoints.contains(line.address) ||
                    line.secondAddress.map(breakpoints.contains) == true {
                    context.fill(Path(CGRect(x: box.minX + 1, y: y, width: 4, height: Document.height)), with: .color(.red))
                }
                var text = context
                text.translateBy(x: box.minX + Document.inset, y: y)
                text.scaleBy(x: correction, y: 1)
                text.draw(row.text(highlight: operand, dark: dark),
                          in: CGRect(x: 0, y: 0, width: box.width / correction, height: Document.height))
            }
        }
    }

    private func drawBox(_ box: CGRect, address: UInt64, active: Bool, dark: Bool, paper: Color, in context: GraphicsContext) {
        let tint = dark ? Color(red: 0.21, green: 0.36, blue: 0.38) : Color(red: 0.62, green: 0.81, blue: 0.81)
        let border = dark ? Color(white: 0.74) : .black
        let bar = CGRect(origin: box.origin, size: CGSize(width: box.width, height: header))
        context.fill(Path(box.offsetBy(dx: 3, dy: 3)), with: .color(Color.black.opacity(0.20)))
        context.fill(Path(box), with: .color(paper))
        if active { context.fill(Path(bar), with: .color(tint)) }
        context.stroke(Path(box), with: .color(border))
        context.stroke(Path(bar), with: .color(border))
        let toggle = CGRect(x: box.minX + 5, y: box.minY + 4, width: 12, height: 12)
        context.stroke(Path(toggle), with: .color(border))
        context.fill(Path(CGRect(x: toggle.minX + 2, y: toggle.midY, width: 8, height: 1)), with: .color(border))
        if page.input.folded.contains(address) {
            context.fill(Path(CGRect(x: toggle.midX, y: toggle.minY + 2, width: 1, height: 8)), with: .color(border))
        }
        let label = Text(verbatim: address.r2Address).font(.system(size: 11, design: .monospaced)).foregroundColor(border)
        context.draw(label, at: CGPoint(x: box.minX + 23, y: bar.midY), anchor: .leading)
    }
}
#endif
