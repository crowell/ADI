import SwiftUI

extension Notification.Name {
    static let graphZoomIn = Self("ADI.graphZoomIn")
    static let graphZoomOut = Self("ADI.graphZoomOut")
    static let graphZoomFit = Self("ADI.graphZoomFit")
}

@MainActor
final class GraphViewport: ObservableObject {
    @Published fileprivate(set) var zoom: CGFloat = 1
    @Published fileprivate(set) var visibleRect: CGRect = .zero
    fileprivate weak var graph: GraphCanvas?
    fileprivate weak var overview: GraphOverviewCanvas?
}

struct GraphView: NSViewRepresentable {
    let blocks: [BasicBlock]
    var function: FunctionInfo?
    var arm: Bool
    let selection: UInt64
    let fontSize: CGFloat
    let selectedOperand: AssemblyToken?
    let selectOperand: (UInt64, AssemblyToken?) -> Void
    let follow: (UInt64) -> Void
    let action: (ListingAction, UInt64) -> Void
    let viewport: GraphViewport
    var breakpoints: Set<UInt64> = []
    var programCounter: UInt64? = nil

    func makeNSView(context: Context) -> GraphCanvas { GraphCanvas() }

    func updateNSView(_ view: GraphCanvas, context: Context) {
        view.update(self, dark: context.environment.colorScheme == .dark)
    }

    static func dismantleNSView(_ view: GraphCanvas, coordinator: ()) {
        view.detach()
    }
}

extension NSAttributedString {
    /// The caller has already removed the graph's pan, scale and text inset.
    func graphOperand(at x: CGFloat) -> AssemblyToken? {
        guard x >= 0, length > 0 else { return nil }
        let line = CTLineCreateWithAttributedString(self)
        var index = CTLineGetStringIndexForPosition(line, CGPoint(x: x, y: 0))
        guard index != kCFNotFound else { return nil }
        // Core Text returns a caret. The right half of a glyph still belongs
        // to that glyph, even on the last character before a comma or space.
        if index > 0, CTLineGetOffsetForStringIndex(line, index, nil) > x {
            index = (string as NSString).rangeOfComposedCharacterSequence(at: index - 1).location
        }
        return index < length ? assemblyToken(at: index) : nil
    }

    fileprivate func drawGraphRow(at point: CGPoint, highlighting token: AssemblyToken?, style: CodeStyle) {
        var highlighted: NSMutableAttributedString?
        if let token {
            enumerateAssemblyMatches(token) { range in
                if highlighted == nil { highlighted = NSMutableAttributedString(attributedString: self) }
                highlighted?.addAttribute(.backgroundColor, value: style.tokenColor, range: range)
            }
        }
        (highlighted ?? self).draw(at: point)
    }
}

struct GraphOverview: NSViewRepresentable {
    let viewport: GraphViewport

    func makeNSView(context: Context) -> GraphOverviewCanvas { GraphOverviewCanvas() }

    func updateNSView(_ view: GraphOverviewCanvas, context: Context) {
        viewport.overview = view
        view.viewport = viewport
        view.needsDisplay = true
    }
}

private struct GraphText {
    static let header: CGFloat = 19
    static let inset: CGFloat = 4
    let rows: [NSAttributedString]
    let firstInstruction: Int
    let size: CGSize

    init(block: BasicBlock, signature: String?, label: String?, labels: [UInt64: String], collapsed: Bool, style: CodeStyle) {
        var lines = [NSAttributedString]()
        let labelText = label ?? String(format: "loc_%llX", block.address)
        if !collapsed, let signature, !signature.isEmpty {
            lines.append(style.text("; " + CodeStyle.oneLine(signature), color: style.commentColor))
        }
        if label != nil || collapsed || block.instructions.isEmpty {
            lines.append(style.assemblyLabel(labelText, target: block.address, color: style.labelColor,
                                             suffix: collapsed ? ": …" : ":"))
        }
        if !collapsed, !block.stackVariables.isEmpty {
            lines.append(style.text("", color: style.foregroundColor))
            for variable in block.stackVariables.prefix(12) {
                lines.append(style.stackVariableDefinition(variable))
            }
            if block.stackVariables.count > 12 {
                lines.append(style.text("; … \(block.stackVariables.count - 12) more variables", color: style.detailColor))
            }
            lines.append(style.text("", color: style.foregroundColor))
        }
        firstInstruction = lines.count
        if !collapsed {
            for var ins in block.instructions {
                if let target = ins.target, let name = labels[target] {
                    ins.opcode = ins.opcode.replacingOccurrences(of: String(format: "0x%llx", target), with: name,
                                                                options: [.caseInsensitive, .anchored, .backwards])
                }
                if ins.comment.count > 64 { ins.comment = ins.comment.prefix(63) + "…" }
                lines.append(style.instruction(ins, mnemonicWidth: style.arm ? 16 : 8,
                                               includeComment: !ins.isAutomaticPrototype || signature?.isEmpty != false))
            }
        }
        rows = lines
        let width = lines.reduce(CGFloat(96)) { max($0, $1.size().width) }
        size = CGSize(width: ceil(width) + Self.inset * 2,
                      height: Self.header + Self.inset * 2 + CGFloat(rows.count) * style.lineHeight)
    }
}

final class GraphCanvas: NSView {
    private var model: GraphView?
    private var style = CodeStyle(fontSize: 12, dark: false)
    private var text = [GraphText]()
    private var collapsed = Set<UInt64>()
    private var tints = [UInt64: NSColor]()
    private var draggingFrom: CGPoint?
    private var pendingUpdate = false
    private var initialPosition = true
    private var scale: CGFloat = 1
    private var center = CGPoint.zero
    fileprivate var diagram = GraphLayout()
    fileprivate var viewRect: CGRect {
        let w = bounds.width / scale, h = bounds.height / scale
        return CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h)
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Control flow graph")
        let center = NotificationCenter.default
        for name in [Notification.Name.graphZoomIn, .graphZoomOut, .graphZoomFit] {
            center.addObserver(self, selector: #selector(zoomCommand(_:)), name: name, object: nil)
        }
    }

    required init?(coder: NSCoder) { nil }

    fileprivate func detach() {
        if let viewport = model?.viewport, viewport.graph === self {
            viewport.graph = nil
            viewport.overview?.needsDisplay = true
        }
        model = nil
    }

    fileprivate func update(_ input: GraphView, dark: Bool) {
        let newFunction = input.blocks.first?.address != model?.blocks.first?.address || model == nil
        let changed = newFunction || input.fontSize != model?.fontSize || style.dark != dark
            || input.blocks != model?.blocks || input.function != model?.function || input.arm != model?.arm
        let moved = input.selection != model?.selection
        let operandChanged = input.selectedOperand != model?.selectedOperand
        let markersChanged = input.breakpoints != model?.breakpoints || input.programCounter != model?.programCounter
        model = input
        input.viewport.graph = self
        if newFunction {
            collapsed.removeAll()
            tints.removeAll()
            initialPosition = true
            scale = 1
        } else if moved {
            initialPosition = false
        }
        if changed {
            style = CodeStyle(fontSize: input.fontSize, dark: dark)
            style.arm = input.arm
            rebuild()
        }
        if moved || changed { revealSelection() }
        if operandChanged {
            setAccessibilityValue(input.selectedOperand?.text)
            needsDisplay = true
        }
        if markersChanged { refresh() }
    }

    private func rebuild() {
        guard let model else { return }
        let blocks = model.blocks
        let targets = Set(blocks.compactMap(\.jump))
        var labels = [UInt64: String]()
        for b in blocks where targets.contains(b.address) {
            labels[b.address] = String(format: "loc_%llX", b.address)
        }
        if let first = blocks.first, let name = model.function?.displayName, !name.isEmpty {
            labels[first.address] = CodeStyle.oneLine(name)
        }
        text = blocks.map {
            GraphText(block: $0, signature: $0.address == model.function?.address ? model.function?.displaySignature : nil,
                      label: labels[$0.address], labels: labels,
                      collapsed: collapsed.contains($0.address), style: style)
        }
        diagram = GraphLayout(blocks: blocks, sizes: text.map(\.size))
        refresh()
    }

    private func refresh() {
        needsDisplay = true
        guard !pendingUpdate else { return }
        pendingUpdate = true
        // Resizing and updating this NSView can both occur during a SwiftUI
        // layout pass. Publish only the final viewport for that pass.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingUpdate = false
            guard let viewport = self.model?.viewport, viewport.graph === self else { return }
            viewport.overview?.needsDisplay = true
            if viewport.zoom != self.scale { viewport.zoom = self.scale }
            if viewport.visibleRect != self.viewRect { viewport.visibleRect = self.viewRect }
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if initialPosition { revealSelection() } else { refresh() }
    }

    private func revealSelection() {
        guard let model, !diagram.nodes.isEmpty, !bounds.isEmpty else { return }
        var node = 0, row = 0
        for (i, block) in model.blocks.enumerated() {
            if let j = block.instructions.firstIndex(where: { $0.address == model.selection }) {
                node = i
                row = collapsed.contains(block.address) ? 0 : text[i].firstInstruction + j
                break
            }
        }
        let box = diagram.nodes[node]
        let y = box.minY + GraphText.header + GraphText.inset + (CGFloat(row) + 0.5) * style.lineHeight
        let x = min(box.midX, box.minX + viewRect.width * 0.4)
        let focus = CGPoint(x: x, y: y)
        if initialPosition {
            center.x = diagram.bounds.width + 30 < viewRect.width ? diagram.bounds.midX : x
            let adjustment = min(viewRect.height / 2 - 18, diagram.bounds.height / 2)
            center.y = max(y, diagram.bounds.minY + adjustment)
        } else if !viewRect.insetBy(dx: 10, dy: 10).contains(focus) {
            center = focus
        }
        center.x = center.x.rounded()
        center.y = center.y.rounded()
        refresh()
    }

    fileprivate func move(to point: CGPoint) {
        let area = diagram.bounds
        guard !area.isNull else { return }
        initialPosition = false
        center.x = min(max(point.x, area.minX), area.maxX)
        center.y = min(max(point.y, area.minY), area.maxY)
        refresh()
    }

    private func worldPoint(_ local: CGPoint) -> CGPoint {
        CGPoint(x: viewRect.minX + local.x / scale, y: viewRect.minY + local.y / scale)
    }

    private func zoom(to value: CGFloat, at cursor: CGPoint? = nil) {
        let anchor = cursor ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let old = worldPoint(anchor)
        scale = max(min(fitScale, 0.1), min(4, value))
        let next = worldPoint(anchor)
        move(to: CGPoint(x: center.x + old.x - next.x, y: center.y + old.y - next.y))
    }

    private var fitScale: CGFloat {
        let area = diagram.bounds
        guard !area.isEmpty, bounds.width > 40, bounds.height > 40 else { return 1 }
        return min(1, (bounds.width - 32) / area.width, (bounds.height - 32) / area.height)
    }

    private func fit() {
        guard !diagram.bounds.isEmpty else { return }
        scale = fitScale
        move(to: CGPoint(x: diagram.bounds.midX, y: diagram.bounds.midY))
    }

    @objc private func zoomCommand(_ note: Notification) {
        guard window != nil else { return }
        switch note.name {
        case .graphZoomIn: zoom(to: scale * 1.2)
        case .graphZoomOut: zoom(to: scale / 1.2)
        default: fit()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let factor: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 17
        let dx = factor * event.scrollingDeltaX, dy = factor * event.scrollingDeltaY
        if event.modifierFlags.contains(.command) {
            zoom(to: scale * exp(dy * 0.006), at: convert(event.locationInWindow, from: nil))
        } else {
            move(to: CGPoint(x: center.x - dx / scale, y: center.y - dy / scale))
        }
    }

    override func magnify(with event: NSEvent) {
        zoom(to: scale * (1 + event.magnification), at: convert(event.locationInWindow, from: nil))
    }

    override func smartMagnify(with event: NSEvent) {
        if scale == 1 { fit() } else { zoom(to: 1, at: convert(event.locationInWindow, from: nil)) }
    }

    private func hit(_ event: NSEvent) -> (index: Int, address: UInt64, control: Int?, operand: AssemblyToken?)? {
        let p = worldPoint(convert(event.locationInWindow, from: nil))
        guard let model, let i = diagram.nodes.firstIndex(where: { $0.contains(p) }) else { return nil }
        let b = model.blocks[i]
        let box = diagram.nodes[i]
        let dy = p.y - box.minY - GraphText.header
        if dy < 0 {
            return (i, b.address, Int((p.x - box.minX) / 20), nil)
        }
        let line = Int(floor((dy - GraphText.inset) / style.lineHeight))
        guard text[i].rows.indices.contains(line) else {
            return (i, b.address, nil, nil)
        }
        let row = line - text[i].firstInstruction
        let address = b.instructions.indices.contains(row) ? b.instructions[row].address : b.address
        let x = p.x - box.minX - GraphText.inset
        let operand = scale >= 0.13 ? text[i].rows[line].graphOperand(at: x) : nil
        return (i, address, nil, operand)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let model, let (index, address, control, operand) = hit(event) {
            switch control {
            case 0:
                NSMenu.popUpContextMenu(colorMenu(address), with: event, for: self)
                return
            case 1:
                model.action(.comment, address)
                return
            case 2:
                toggleBlock(index)
                return
            default:
                if event.clickCount == 2 { model.follow(address) }
                else { model.selectOperand(address, operand) }
            }
        }
        draggingFrom = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let previous = draggingFrom else { return }
        NSCursor.closedHand.set()
        let current = convert(event.locationInWindow, from: nil)
        move(to: CGPoint(x: center.x + (previous.x - current.x) / scale,
                         y: center.y + (previous.y - current.y) / scale))
        draggingFrom = current
    }

    override func mouseUp(with event: NSEvent) {
        draggingFrom = nil
        NSCursor.arrow.set()
    }

    private func toggleBlock(_ i: Int) {
        guard let model, model.blocks.indices.contains(i) else { return }
        let id = model.blocks[i].address, box = diagram.nodes[i]
        if !collapsed.insert(id).inserted { collapsed.remove(id) }
        rebuild()
        let next = diagram.nodes[i]
        move(to: CGPoint(x: center.x + next.minX - box.minX, y: center.y + next.minY - box.minY))
    }

    private func add(_ title: String, to menu: NSMenu, _ handler: @escaping () -> Void) {
        let item = menu.addItem(withTitle: title, action: #selector(runMenu(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = handler
    }

    @objc private func runMenu(_ sender: NSMenuItem) {
        (sender.representedObject as? () -> Void)?()
    }

    private func colorMenu(_ id: UInt64) -> NSMenu {
        let menu = NSMenu(title: "Block color")
        let options: [(String, NSColor?)] = [
            ("Default", nil), ("Red", .systemRed), ("Orange", .systemOrange), ("Yellow", .systemYellow),
            ("Green", .systemGreen), ("Blue", .systemBlue), ("Purple", .systemPurple)
        ]
        for (title, color) in options {
            add(title, to: menu) { [weak self] in
                self?.tints[id] = color
                self?.needsDisplay = true
            }
            if let color {
                let dot = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: title)
                menu.items.last?.image = dot?.withSymbolConfiguration(.init(paletteColors: [color]))
            }
        }
        return menu
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        if let model, let (index, address, _, operand) = hit(event) {
            model.selectOperand(address, operand)
            let references = (operand?.referenceTitle ?? "Jump to xref") + "…    X"
            let stack = operand.flatMap { token in
                token.target == nil && token.member == nil && model.blocks.contains(where: { $0.stackVariables.contains { $0.name == token.text } })
                    ? token.text : nil
            }
            let rename = (operand?.member?.qualifiedName ?? stack).map { "Rename \($0)…    N" } ?? "Rename…    N"
            let register = operand.flatMap { token in
                model.arm && token.target == nil && token.member == nil && RegisterSelection.supports(token.text)
                    ? token.text : nil
            }
            let setType = (stack ?? register).map { "Set struct type for \($0)…    Y" } ?? "Set type…    Y"
            let actions: [(String, ListingAction)] = [
                ("Jump to address…    G", .jump), ("Toggle breakpoint    F2", .breakpoint),
                (rename, .rename), (setType, .setType), ("Comment…    ;", .comment),
                (references, .xrefs), ("Decompile    F5", .decompile), ("Copy address", .copyAddress)
            ]
            for (title, action) in actions {
                if action == .setType, operand != nil, operand?.target == nil, stack == nil, register == nil { continue }
                add(title, to: menu) { model.action(action, address) }
            }
            menu.addItem(.separator())
            let start = model.blocks[index].address
            let item = menu.addItem(withTitle: "Block color", action: nil, keyEquivalent: "")
            item.submenu = colorMenu(start)
            add(collapsed.contains(start) ? "Expand block" : "Collapse block", to: menu) { [weak self] in
                self?.toggleBlock(index)
            }
            menu.addItem(.separator())
        }
        add("Fit graph", to: menu) { [weak self] in self?.fit() }
        add("Zoom to 100%", to: menu) { [weak self] in self?.zoom(to: 1) }
        if let model {
            add("Text view    Space", to: menu) { model.action(.toggleGraph, model.selection) }
        }
        return menu
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        drawGraphBackground(bounds, dark: style.dark)
        guard let model else { return }
        let area = viewRect
        context.saveGState()
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -area.minX, y: -area.minY)
        diagram.drawEdges(context, dark: style.dark, scale: scale)
        for (i, block) in model.blocks.enumerated() {
            let box = diagram.nodes[i]
            guard box.insetBy(dx: -18, dy: -6).intersects(area) else { continue }
            drawNode(block, text: text[i], box: box, selected: model.selection, context: context)
        }
        context.restoreGState()
    }

    private func drawNode(_ block: BasicBlock, text: GraphText, box: CGRect, selected: UInt64, context: CGContext) {
        guard let model else { return }
        let border = style.color(0x000000, 0xbcbcbc)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 4, height: -3), blur: 2, color: NSColor.black.withAlphaComponent(0.35).cgColor)
        style.backgroundColor.setFill()
        context.fill(box)
        context.restoreGState()
        if let tint = tints[block.address] {
            tint.withAlphaComponent(style.dark ? 0.25 : 0.16).setFill()
            context.fill(box)
        }

        if scale >= 0.13 {
            let y = box.minY + GraphText.header + GraphText.inset
            let folded = collapsed.contains(block.address)
            for (j, row) in text.rows.enumerated() {
                let rowY = y + style.lineHeight * CGFloat(j)
                guard rowY + style.lineHeight >= viewRect.minY, rowY < viewRect.maxY else { continue }
                let i = j - text.firstInstruction
                let line = CGRect(x: box.minX + 1, y: rowY, width: box.width - 2, height: style.lineHeight)
                if (folded && block.instructions.contains(where: { $0.address == selected })) ||
                    (block.instructions.indices.contains(i) && block.instructions[i].address == selected) {
                    style.selectionColor.setFill()
                    context.fill(line)
                }
                if folded {
                    marker(for: block).draw(in: line, centerX: box.minX - 9, style: style)
                } else if block.instructions.indices.contains(i) {
                    let address = block.instructions[i].address
                    DebugLineMarker(breakpoint: model.breakpoints.contains(address), current: model.programCounter == address)
                        .draw(in: line, centerX: box.minX - 9, style: style)
                }
                row.drawGraphRow(at: CGPoint(x: box.minX + GraphText.inset, y: rowY),
                                 highlighting: model.selectedOperand, style: style)
            }
            if block.instructions.contains(where: { $0.address == selected }) {
                style.activeNodeColor.setFill()
                context.fill(CGRect(x: box.minX, y: box.minY, width: box.width, height: GraphText.header))
            }
            drawHeader(in: box, folded: folded, border: border, context: context)
        }
        border.setStroke()
        context.setLineWidth(max(1, 0.6 / scale))
        context.stroke(box.insetBy(dx: 0.5, dy: 0.5))
    }

    private func marker(for block: BasicBlock) -> DebugLineMarker {
        guard let model else { return DebugLineMarker(breakpoint: false, current: false) }
        return DebugLineMarker(
            breakpoint: !model.breakpoints.isEmpty && block.instructions.contains { model.breakpoints.contains($0.address) },
            current: model.programCounter != nil && block.instructions.contains { $0.address == model.programCounter }
        )
    }

    fileprivate func overviewColor(for index: Int, dark: Bool) -> NSColor {
        let normal: NSColor = dark ? .darkGray : .white
        guard let model, model.blocks.indices.contains(index) else { return normal }
        let state = marker(for: model.blocks[index])
        if state.current { return .systemYellow }
        if state.breakpoint { return .systemRed }
        if model.blocks[index].instructions.contains(where: { $0.address == model.selection }) {
            return style.activeNodeColor
        }
        return normal
    }

    private func drawHeader(in box: CGRect, folded: Bool, border: NSColor, context c: CGContext) {
        c.saveGState()
        c.translateBy(x: box.minX, y: box.minY)
        border.setStroke()
        c.strokeLineSegments(between: [CGPoint(x: 0, y: 19), CGPoint(x: box.width, y: 19)])
        let center = CGPoint(x: 10, y: 9.5)
        let wedges: [NSColor] = [.systemRed, .systemPink, .systemYellow, .systemGreen, .systemTeal, .systemBlue]
        for (n, color) in wedges.enumerated() {
            color.setFill()
            c.move(to: center)
            c.addArc(center: center, radius: 7, startAngle: CGFloat(n) * .pi / 3,
                     endAngle: CGFloat(n + 1) * .pi / 3, clockwise: false)
            c.fillPath()
        }
        border.setFill()
        c.fillEllipse(in: CGRect(x: 7, y: 6.5, width: 6, height: 6))
        c.strokeEllipse(in: CGRect(x: 3, y: 2.5, width: 14, height: 14))
        c.fill(CGRect(x: 23, y: 9, width: 14, height: 6))
        style.backgroundColor.setFill()
        c.fill(CGRect(x: 25, y: 11, width: 10, height: 2))
        c.saveGState()
        c.translateBy(x: 26, y: 12)
        c.rotate(by: -.pi / 4)
        NSColor.systemYellow.setFill()
        c.fill(CGRect(x: 0, y: -2, width: 12, height: 4))
        c.stroke(CGRect(x: 0, y: -2, width: 12, height: 4))
        c.restoreGState()
        NSColor.systemCyan.setFill()
        c.fill(CGRect(x: 43, y: 3, width: 13, height: 3))
        c.stroke(CGRect(x: 43, y: 3, width: 13, height: 13))
        c.strokeLineSegments(between: [CGPoint(x: 43, y: 6), CGPoint(x: 56, y: 6),
                                       CGPoint(x: 46, y: 11), CGPoint(x: 53, y: 11)])
        if folded { c.strokeLineSegments(between: [CGPoint(x: 49.5, y: 8), CGPoint(x: 49.5, y: 14)]) }
        c.restoreGState()
    }
}

private func drawGraphBackground(_ bounds: CGRect, dark: Bool) {
    let start: NSColor = dark ? NSColor(white: 0.1, alpha: 1) : .white
    let end = dark ? NSColor(srgbRed: 0.12, green: 0.19, blue: 0.22, alpha: 1)
                   : NSColor(srgbRed: 0.86, green: 0.975, blue: 1, alpha: 1)
    NSGradient(starting: start, ending: end)?.draw(from: .zero, to: CGPoint(x: 0, y: bounds.height), options: [])
}

private extension GraphLayout {
    func drawEdges(_ c: CGContext, dark: Bool, scale: CGFloat, overview: Bool = false) {
        for edge in edges {
            guard let end = edge.points.last else { continue }
            let color: NSColor
            switch edge.kind {
            case .jump: color = dark ? .systemBlue : .blue
            case .taken: color = dark ? .systemGreen : NSColor(srgbRed: 0, green: 0.5, blue: 0, alpha: 1)
            case .fallthroughBranch: color = dark ? .systemRed : .red
            }
            c.setLineWidth(max(edge.isLoop ? 2 : 1, 0.7 / scale))
            color.setStroke()
            c.addLines(between: edge.points)
            c.strokePath()
            if !overview {
                color.setFill()
                c.addLines(between: [end, CGPoint(x: end.x - 4.5, y: end.y - 10),
                                     CGPoint(x: end.x + 4.5, y: end.y - 10)])
                c.fillPath()
            }
        }
    }
}

final class GraphOverviewCanvas: NSView {
    fileprivate weak var viewport: GraphViewport?
    private var dragOffset = CGPoint.zero
    override var isFlipped: Bool { true }

    private var transform: CGAffineTransform {
        guard let box = viewport?.graph?.diagram.bounds, !box.isEmpty else { return .identity }
        let zoom = min(max(1, bounds.width - 8) / box.width, max(1, bounds.height - 8) / box.height)
        return CGAffineTransform(translationX: bounds.midX, y: bounds.midY)
            .scaledBy(x: zoom, y: zoom)
            .translatedBy(x: -box.midX, y: -box.midY)
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        drawGraphBackground(bounds, dark: dark)
        guard let graph = viewport?.graph, !graph.diagram.nodes.isEmpty,
              let c = NSGraphicsContext.current?.cgContext else { return }
        let map = transform
        c.saveGState()
        c.concatenate(map)
        graph.diagram.drawEdges(c, dark: dark, scale: map.a, overview: true)
        (dark ? NSColor.white : .black).setStroke()
        c.setLineWidth(0.65 / map.a)
        for (index, box) in graph.diagram.nodes.enumerated() {
            graph.overviewColor(for: index, dark: dark).setFill()
            c.fill(box)
            c.stroke(box)
        }
        c.restoreGState()
        let mask = NSBezierPath(rect: bounds)
        let visible = graph.viewRect.applying(map).intersection(bounds)
        if !visible.isEmpty { mask.appendRect(visible) }
        mask.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(dark ? 0.55 : 0.34).setFill()
        mask.fill()
    }

    override func mouseDown(with event: NSEvent) {
        guard let graph = viewport?.graph else { return }
        let p = convert(event.locationInWindow, from: nil).applying(transform.inverted())
        let rect = graph.viewRect
        dragOffset = rect.contains(p) ? CGPoint(x: rect.midX - p.x, y: rect.midY - p.y) : .zero
        mouseDragged(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil).applying(transform.inverted())
        viewport?.graph?.move(to: CGPoint(x: p.x + dragOffset.x, y: p.y + dragOffset.y))
    }
}
