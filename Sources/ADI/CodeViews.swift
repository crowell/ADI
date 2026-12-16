import SwiftUI

extension Notification.Name {
    static let pseudocodeFindNext = Self("ADI.pseudocodeFindNext")
    static let pseudocodeFindPrevious = Self("ADI.pseudocodeFindPrevious")
}

struct ListingView: NSViewRepresentable {
    let instructions: [Instruction]
    let function: FunctionInfo?
    let section: String
    let arm: Bool
    let selection: UInt64
    let fontSize: CGFloat
    let showBytes: Bool
    let search: String
    let selectedOperand: AssemblyToken?
    let selectOperand: (UInt64, AssemblyToken?) -> Void
    let follow: (UInt64) -> Void
    let action: (ListingAction, UInt64) -> Void
    let jump: (UInt64) -> Void
    var breakpoints: Set<UInt64> = []
    var programCounter: UInt64? = nil
    @Environment(\.colorScheme) private var scheme

    func makeNSView(context: Context) -> NSScrollView {
        CodeScrollView.make(pseudocode: false)
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? CodeTextView else { return }
        view.selectOperand = selectOperand
        view.follow = follow
        view.action = action
        view.jump = jump
        view.setMarkers(breakpoints: breakpoints, programCounter: programCounter)
        view.update(.assembly(instructions, function, section, showBytes, arm),
                    fontSize: fontSize, dark: scheme == .dark, selection: selection, search: search,
                    selectedOperand: selectedOperand)
    }
}

struct PseudocodeView: NSViewRepresentable {
    let code: String
    let fontSize: CGFloat
    let search: String
    let followSymbol: (String) -> Void
    let lineAddresses: [Int: UInt64]
    let selection: UInt64
    let select: (UInt64) -> Void
    var breakpoints: Set<UInt64> = []
    var programCounter: UInt64? = nil
    var action: ((ListingAction, UInt64) -> Void)? = nil
    var function: FunctionInfo? = nil
    var variables = Set<String>()
    var selectToken: ((PseudocodeSelection) -> Void)?
    var setStructure: ((String?, Bool) -> Void)?
    var tokenAction: ((ListingAction) -> Void)?
    var variableJump: VariableJump?
    var variableReferences = [String: [VariableReference]]()
    var memberReferences = [MemberKey: [VariableReference]]()
    var functionReferences = [Int: [VariableReference]]()
    @Environment(\.colorScheme) private var scheme

    func makeNSView(context: Context) -> NSScrollView {
        CodeScrollView.make(pseudocode: true)
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? CodeTextView else { return }
        view.followSymbol = followSymbol
        view.variables = variables
        view.selectToken = selectToken
        view.setStructure = setStructure
        view.tokenAction = tokenAction
        view.variableReferences = variableReferences
        view.memberReferences = memberReferences
        view.functionReferences = functionReferences
        view.lineAddresses = lineAddresses
        view.select = select
        view.action = action
        let currentRow = programCounter.flatMap { pc in
            PseudocodeMapping.row(for: pc, in: lineAddresses, exact: function?.contains(pc) != true)
        }
        view.setMarkers(breakpoints: breakpoints, programCounter: programCounter, sourceRow: currentRow)
        view.update(.pseudocode(code), fontSize: fontSize, dark: scheme == .dark, selection: selection, search: search)
        if let variableJump { view.jumpToVariable(variableJump) }
    }
}

/// In `arg1->count`, Y acts on the base variable while X and N target the field.
struct PseudocodeSelection {
    var variable: String?
    var member: MemberKey?
    var reference: VariableReference?
    var function: VariableReference?
    var referenceName: String? { member?.qualifiedName ?? variable ?? function?.name }
}

enum PseudocodeMapping {
    private static let memberAccess = try! NSRegularExpression(
        pattern: #"\b([a-zA-Z_]\w*)(?:(?:->|\.)[a-zA-Z_]\w*)*"#)

    static func selection(at index: Int, in code: String, onLine row: Int, names: Set<String>,
                          variables: [String: [VariableReference]],
                          members: [MemberKey: [VariableReference]],
                          functions: [Int: [VariableReference]] = [:]) -> PseudocodeSelection {
        let field = memberHit(at: index, in: code, onLine: row, references: members)
        // Only a resolved member can carry a base variable for Y without
        // making a click on the field look like a rename of the base.
        let base = variable(at: index, in: code, names: names, onLine: row, references: variables,
                            includeMembers: field != nil)
        var selection = PseudocodeSelection(variable: base, member: field?.key, reference: field?.reference)
        if let base, field == nil {
            let start = (code as NSString).lineRange(for: NSRange(location: index, length: 0)).location
            selection.reference = variables[base]?.first {
                $0.line == row && $0.column <= index - start && index - start < $0.column + base.utf16.count
            }
        } else if field == nil {
            selection.function = functionHit(at: index, in: code, onLine: row, names: names, references: functions[row] ?? [])
        }
        return selection
    }

    private static let callName = try! NSRegularExpression(
        pattern: #"(?<![\w.$])[\p{L}_$][\w.$]*+(?=\s*\()"#)
    private static let commentOrLiteral = try! NSRegularExpression(
        pattern: #"//[^\n]*|/\*[\s\S]*?(?:\*/|\z)|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'"#)
    private static let nonCalls = CType.reserved.union([
        "if", "else", "switch", "case", "while", "do", "for", "return", "goto", "sizeof", "alignof", "_Alignof",
        "typeof", "__typeof__", "_Generic", "_Atomic", "_Static_assert", "static_assert"
    ])

    /// Prefer a verified token over a spelling. A call with no address still
    /// owns the selection so N cannot accidentally rename its caller.
    private static func functionHit(at index: Int, in code: String, onLine row: Int,
                                    names: Set<String>, references: [VariableReference]) -> VariableReference? {
        let text = code as NSString
        guard index >= 0, index < text.length else { return nil }
        let line = text.lineRange(for: NSRange(location: index, length: 0))
        let column = index - line.location
        let source = text.substring(with: line)
        let matches = references.filter { ref in
            guard ref.line == row, ref.column <= column, let range = ref.range(in: source) else { return false }
            return NSLocationInRange(column, range)
        }
        if matches.count == 1 { return matches[0] }

        // Some plugins omit call annotations. Accept simple calls and r2
        // symbols, but leave member calls and function pointers alone.
        guard let match = callName.matches(in: code, range: line).first(where: { NSLocationInRange(index, $0.range) })
        else { return nil }
        let name = text.substring(with: match.range)
        guard !nonCalls.contains(name), !names.contains(name),
              !name.contains(".") || ["sym.", "dbg.", "fcn.", "imp.", "reloc."].contains(where: name.hasPrefix)
        else { return nil }
        let before = text.substring(with: NSRange(location: line.location, length: match.range.location - line.location))
            .trimmingCharacters(in: .whitespaces)
        guard !before.hasSuffix("->"), !before.hasSuffix(".") else { return nil }
        // Scan through the clicked line so multiline comments are respected.
        let prefix = NSRange(location: 0, length: NSMaxRange(line))
        guard !commentOrLiteral.matches(in: code, range: prefix).contains(where: { NSLocationInRange(index, $0.range) })
        else { return nil }
        return VariableReference(name: name, line: row, column: match.range.location - line.location,
                                 address: nil, access: .read)
    }

    static func variable(at index: Int, in code: String, names: Set<String>,
                         onLine row: Int? = nil, references: [String: [VariableReference]] = [:],
                         includeMembers: Bool = true) -> String? {
        let text = code as NSString
        guard index >= 0, index < text.length, !names.isEmpty else { return nil }
        let line = text.lineRange(for: NSRange(location: index, length: 0))
        guard let match = memberAccess.matches(in: code, range: line).first(where: { NSLocationInRange(index, $0.range) })
        else { return nil }
        guard includeMembers || NSLocationInRange(index, match.range(at: 1)) else { return nil }
        let base = text.substring(with: match.range(at: 1))
        if let row, !references.isEmpty {
            let column = match.range(at: 1).location - line.location
            guard references[base]?.contains(where: { $0.line == row && $0.column == column }) == true else { return nil }
        }
        return names.contains(base) ? base : nil
    }

    static func member(at index: Int, in code: String, onLine row: Int,
                       references: [MemberKey: [VariableReference]]) -> MemberKey? {
        memberHit(at: index, in: code, onLine: row, references: references)?.key
    }

    private static func memberHit(at index: Int, in code: String, onLine row: Int,
                                  references: [MemberKey: [VariableReference]]) -> (key: MemberKey, reference: VariableReference)? {
        let text = code as NSString
        guard !references.isEmpty, index >= 0, index < text.length else { return nil }
        let line = text.lineRange(for: NSRange(location: index, length: 0))
        let column = index - line.location
        let source = text.substring(with: line)
        var result: (key: MemberKey, reference: VariableReference)?
        for (key, uses) in references {
            guard let hit = uses.first(where: { use in
                use.line == row && use.name == key.name && use.column <= column &&
                    column < use.column + use.name.utf16.count && use.range(in: source) != nil
            }) else { continue }
            guard result == nil else { return nil }
            result = (key, hit)
        }
        return result
    }

    // The decompiler may skip offsets or assign one instruction to several source lines.
    // Keep the execution arrow and the automatic selection on the same source line.
    static func row(for address: UInt64, in lines: [Int: UInt64], exact: Bool = false) -> Int? {
        lines.lazy.filter { exact ? $0.value == address : $0.value <= address }.max {
            $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value
        }?.key
    }
}

/// Shared instruction markers for the listing, pseudocode and graph nodes.
struct DebugLineMarker {
    var breakpoint: Bool
    var current: Bool

    func draw(in rect: CGRect, centerX: CGFloat, style: CodeStyle) {
        guard breakpoint || current else { return }
        let color = current ? style.color(0xab649c, 0xda91d6) : style.color(0xff0000, 0xff4141)
        color.withAlphaComponent(style.dark ? 0.35 : 0.28).setFill()
        rect.fill()

        let y = rect.midY
        if breakpoint {
            let radius = min(5.5, rect.height / 2 - 0.5)
            let dot = NSBezierPath(ovalIn: NSRect(x: centerX - radius, y: y - radius,
                                                   width: radius * 2, height: radius * 2))
            style.color(0xef183b, 0xff3650).setFill()
            style.color(0xa00011, 0xff8e9a).setStroke()
            dot.lineWidth = 0.9
            dot.fill()
            dot.stroke()
        }
        if current {
            let x = centerX + (breakpoint ? 1.5 : 0)
            let h = min(breakpoint ? 3.5 : 5.5, rect.height / 2 - 0.5)
            let arrow = NSBezierPath()
            arrow.move(to: CGPoint(x: x - 6, y: y - h * 0.46))
            arrow.line(to: CGPoint(x: x, y: y - h * 0.46))
            arrow.line(to: CGPoint(x: x, y: y - h))
            arrow.line(to: CGPoint(x: x + 6, y: y))
            arrow.line(to: CGPoint(x: x, y: y + h))
            arrow.line(to: CGPoint(x: x, y: y + h * 0.46))
            arrow.line(to: CGPoint(x: x - 6, y: y + h * 0.46))
            arrow.close()
            style.color(0xffd000, 0xffe000).setFill()
            NSColor.black.setStroke()
            arrow.lineWidth = 0.75
            arrow.fill()
            arrow.stroke()
        }
    }
}

private enum CodeSource: Equatable {
    case assembly([Instruction], FunctionInfo?, String, Bool, Bool)
    case pseudocode(String)
}

private final class CodeScrollView: NSScrollView {
    static func make(pseudocode: Bool) -> CodeScrollView {
        let scroll = CodeScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let view = CodeTextView(frame: .zero)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.layoutManager?.usesFontLeading = false
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.heightTracksTextView = false
        view.textContainer?.size = view.maxSize
        view.setAccessibilityLabel(pseudocode ? "Pseudocode" : "Disassembly")
        if pseudocode {
            let center = NotificationCenter.default
            center.addObserver(view, selector: #selector(CodeTextView.findMatch), name: .pseudocodeFindNext, object: nil)
            center.addObserver(view, selector: #selector(CodeTextView.findMatch), name: .pseudocodeFindPrevious, object: nil)
        }
        scroll.documentView = view
        return scroll
    }

    override func layout() {
        super.layout()
        (documentView as? CodeTextView)?.resizeDocument()
    }
}

/// TextKit handles glyphs, selection, accessibility and clipboard operations. The fixed-height
/// paragraphs keep address rows and the control-flow gutter aligned as the font size changes.
private final class CodeTextView: NSTextView {
    var select: ((UInt64) -> Void)?
    var selectOperand: ((UInt64, AssemblyToken?) -> Void)?
    private var selectedOperand: AssemblyToken?
    var follow: ((UInt64) -> Void)?
    var action: ((ListingAction, UInt64) -> Void)?
    var jump: ((UInt64) -> Void)?
    var followSymbol: ((String) -> Void)?
    var variables = Set<String>()
    var selectToken: ((PseudocodeSelection) -> Void)?
    var setStructure: ((String?, Bool) -> Void)?
    private var contextToken = PseudocodeSelection()
    var tokenAction: ((ListingAction) -> Void)?
    private var lastVariableJump: UUID?
    var variableReferences = [String: [VariableReference]]()
    var memberReferences = [MemberKey: [VariableReference]]()
    var functionReferences = [Int: [VariableReference]]()
    private var lineStarts = [Int]()

    var lineAddresses: [Int: UInt64] = [:] {
        didSet { if lineAddresses != oldValue { needsDisplay = true } }
    }
    private var source: CodeSource?
    private var listing: CodeListing?
    private var style = CodeStyle(fontSize: 12, dark: false)
    private var activeRow = 0
    private var rowCount = 0
    private var address: UInt64?
    private var query = ""
    private var matches: [NSRange] = []
    private var matchIndex = 0
    private var textSize = NSSize.zero
    private var gutter: CGFloat { textContainerInset.width - 3 }
    private let markerWidth: CGFloat = 18
    private var breakpoints: Set<UInt64> = []
    private var programCounter: UInt64?
    private var currentSourceRow: Int?

    func setMarkers(breakpoints: Set<UInt64>, programCounter: UInt64?, sourceRow: Int? = nil) {
        guard self.breakpoints != breakpoints || self.programCounter != programCounter || currentSourceRow != sourceRow else { return }
        self.breakpoints = breakpoints
        self.programCounter = programCounter
        currentSourceRow = sourceRow
        needsDisplay = true
    }

    func update(_ newSource: CodeSource, fontSize: CGFloat, dark: Bool, selection: UInt64?, search: String,
                selectedOperand: AssemblyToken? = nil) {
        let changed = source != newSource || style.dark != dark || style.font.pointSize != fontSize
        if changed {
            source = newSource
            style = CodeStyle(fontSize: fontSize, dark: dark)
            backgroundColor = style.backgroundColor
            enclosingScrollView?.backgroundColor = style.backgroundColor
            setSelectedRange(NSRange(location: 0, length: 0))
            activeRow = 0
            switch newSource {
            case let .assembly(instructions, function, section, bytes, arm):
                style.arm = arm
                let model = CodeListing(instructions: instructions, function: function, section: section,
                                        showBytes: bytes, style: style)
                listing = model
                rowCount = model.addresses.count
                install(model.text, inset: 47 + markerWidth)
            case let .pseudocode(code):
                listing = nil
                lineStarts = [0] + code.utf16.enumerated().compactMap { $0.element == 10 ? $0.offset + 1 : nil }
                rowCount = lineStarts.count
                install(style.pseudocode(code), inset: CGFloat(max(2, String(rowCount).count)) * style.characterWidth + 32)
                scroll(.zero)
            }
        }
        if changed || address != selection {
            address = selection
            if let selection, let listing {
                let index = listing.instructionRows[selection] ?? listing.addresses.lastIndex { $0 <= selection } ?? 0
                if changed || listing.addresses.indices.contains(activeRow) && listing.addresses[activeRow] != selection {
                    activate(index)
                }
                if changed {
                    DispatchQueue.main.async { [weak self] in self?.reveal(initial: true) }
                } else {
                    reveal(initial: false)
                }
            } else if let selection, lineAddresses[activeRow] != selection, search.isEmpty {
                if let row = PseudocodeMapping.row(for: selection, in: lineAddresses), row < rowCount {
                    activate(row)
                    let source = string as NSString
                    var location = 0
                    for _ in 0..<row {
                        location = NSMaxRange(source.lineRange(for: NSRange(location: location, length: 0)))
                    }
                    setSelectedRange(NSRange(location: location, length: 0))
                    DispatchQueue.main.async { [weak self] in self?.reveal(initial: true) }
                }
            }
        }
        let operandChanged = self.selectedOperand != selectedOperand
        self.selectedOperand = selectedOperand
        if changed || query != search || (operandChanged && search.isEmpty) {
            if matches.indices.contains(matchIndex), matches[matchIndex] == selectedRange() {
                setSelectedRange(NSRange(location: selectedRange().location, length: 0))
            }
            query = search
            highlight(search, token: false)
            if listing == nil && !matches.isEmpty { revealMatch() }
        }
    }

    func jumpToVariable(_ request: VariableJump) {
        guard lastVariableJump != request.id else { return }
        let ref = request.reference
        let text = string as NSString
        guard lineStarts.indices.contains(ref.line) else { return }
        let start = lineStarts[ref.line]
        guard start < text.length else { return }
        let line = text.substring(with: text.lineRange(for: NSRange(location: start, length: 0)))
        guard var range = ref.range(in: line) else { return }
        range.location += start
        let selection = pseudocodeSelection(at: range.location, row: ref.line)
        guard request.member == selection.member else { return }
        if request.isFunction, selection.function != ref { return }
        lastVariableJump = request.id
        activate(ref.line)
        highlight(ref.name, token: true, member: request.member, function: request.isFunction ? ref : nil)
        setSelectedRange(range)
        scrollRangeToVisible(range)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lastVariableJump == request.id, self.selectedRange() == range else { return }
            if request.member != nil { self.selectToken?(selection) }
            self.window?.makeFirstResponder(self)
            self.scrollRangeToVisible(range)
        }
    }

    private func install(_ text: NSAttributedString, inset: CGFloat) {
        guard let storage = textStorage, let container = textContainer, let layout = layoutManager else { return }
        textContainerInset = NSSize(width: ceil(inset), height: 2)
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = style.lineHeight
        paragraph.maximumLineHeight = style.lineHeight
        paragraph.lineBreakMode = .byClipping
        storage.beginEditing()
        storage.setAttributedString(text)
        storage.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: storage.length))
        storage.endEditing()
        layout.ensureLayout(for: container)
        textSize = layout.usedRect(for: container).size
        resizeDocument()
        needsDisplay = true
    }

    func resizeDocument() {
        guard let available = enclosingScrollView?.contentSize else { return }
        let size = NSSize(width: max(available.width, ceil(textSize.width) + textContainerInset.width + 12),
                          height: max(available.height, ceil(textSize.height) + 2 * textContainerInset.height))
        if size != frame.size { setFrameSize(size) }
    }

    private func activate(_ row: Int) {
        guard row >= 0, row < rowCount else { return }
        if let listing, let manager = layoutManager {
            let old = listing.addresses[activeRow]
            let new = listing.addresses[row]
            for index in listing.addresses.indices where listing.addresses[index] == old || listing.addresses[index] == new {
                let color = listing.addresses[index] == new ? style.color(0x0044ff, 0xffaa00) : style.addressColor
                manager.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: listing.prefixRanges[index])
            }
        }
        activeRow = row
        needsDisplay = true
    }

    private func reveal(initial: Bool) {
        let y = textContainerOrigin.y + CGFloat(activeRow) * style.lineHeight
        let viewport = visibleRect
        if initial || y < viewport.minY || y + style.lineHeight > viewport.maxY {
            let before = min(style.lineHeight * 8, floor(viewport.height / 3))
            scroll(NSPoint(x: initial ? 0 : viewport.minX, y: max(0, y - before)))
        }
    }

    private func highlight(_ text: String, token: Bool, member: MemberKey? = nil, function: VariableReference? = nil) {
        guard let manager = layoutManager else { return }
        let entire = NSRange(location: 0, length: string.utf16.count)
        manager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: entire)
        matches = []
        matchIndex = 0
        guard !text.isEmpty else {
            if let listing, let selectedOperand {
                listing.text.enumerateAssemblyMatches(selectedOperand) { range in
                    manager.addTemporaryAttribute(.backgroundColor, value: style.tokenColor, forCharacterRange: range)
                }
            }
            return
        }
        var uses = member.map({ memberReferences[$0] ?? [] }) ?? variableReferences[text]
        if let function {
            let calls = functionReferences.values.joined().filter { $0.name == function.name && $0.address == function.address }
            uses = calls.contains(function) ? calls : [function]
        }
        if token, let references = uses {
            for ref in references where lineStarts.indices.contains(ref.line) {
                let range = NSRange(location: lineStarts[ref.line] + ref.column, length: text.utf16.count)
                if NSMaxRange(range) <= entire.length {
                    manager.addTemporaryAttribute(.backgroundColor, value: style.tokenColor, forCharacterRange: range)
                }
            }
            return
        }
        let escaped = NSRegularExpression.escapedPattern(for: text)
        let pattern = token ? #"(?<![\w.$])"# + escaped + #"(?![\w.$])"# : escaped
        guard let regex = try? NSRegularExpression(pattern: pattern, options: token ? [] : .caseInsensitive) else { return }
        let color = token ? style.tokenColor : style.matchColor
        regex.enumerateMatches(in: string, range: entire) { match, _, _ in
            guard let match else { return }
            manager.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: match.range)
            if !token { self.matches.append(match.range) }
        }
    }

    @objc func findMatch(_ notification: Notification) {
        guard !matches.isEmpty else { return }
        let step = notification.name == .pseudocodeFindPrevious ? -1 : 1
        matchIndex = (matchIndex + step + matches.count) % matches.count
        revealMatch()
    }

    private func revealMatch() {
        let range = matches[matchIndex]
        setSelectedRange(range)
        scrollRangeToVisible(range)
        if let start = lineIndex(for: range.location) {
            activate(start)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, self.activeRow == start, self.selectedRange() == range else { return }
                self.syncAddress(start)
                self.selectToken?(self.pseudocodeSelection(at: range.location, row: start))
            }
        }
    }

    private func lineIndex(for character: Int) -> Int? {
        guard let manager = layoutManager, let container = textContainer, character < string.utf16.count else { return nil }
        let glyphs = manager.glyphRange(forCharacterRange: NSRange(location: character, length: 1), actualCharacterRange: nil)
        return Int(manager.boundingRect(forGlyphRange: glyphs, in: container).midY / style.lineHeight)
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard rowCount > 0 else { return }
        let origin = textContainerOrigin.y
        let height = style.lineHeight
        let rowY = origin + CGFloat(activeRow) * height
        style.selectionColor.setFill()
        NSRect(x: gutter, y: rowY, width: bounds.width - gutter, height: height).fill()
        style.color(0xececec, 0x383838).setFill()
        NSRect(x: gutter - 4, y: rect.minY, width: 4, height: rect.height).fill()
        style.color(0xc0c0c0, 0x575757).setFill()
        NSRect(x: gutter - 1, y: rect.minY, width: 1, height: rect.height).fill()
        let first = max(0, Int(floor((rect.minY - origin) / height)))
        let last = min(rowCount - 1, Int(ceil((rect.maxY - origin) / height)))
        guard first <= last else { return }

        style.color(0xf4f4f4, 0x282828).setFill()
        NSRect(x: 0, y: rect.minY, width: markerWidth, height: rect.height).fill()
        for row in first...last {
            guard let at = markerAddress(row) else { continue }
            let current = listing == nil ? row == currentSourceRow : at == programCounter
            let marker = DebugLineMarker(breakpoint: breakpoints.contains(at), current: current)
            let line = NSRect(x: gutter, y: origin + CGFloat(row) * height, width: bounds.width - gutter, height: height)
            marker.draw(in: line, centerX: markerWidth / 2, style: style)
            if listing == nil && !marker.breakpoint && !marker.current {
                style.color(0x00a3ba, 0x6eccd5).setFill()
                NSBezierPath(ovalIn: NSRect(x: markerWidth / 2 - 2, y: line.midY - 2, width: 4, height: 4)).fill()
            }
        }
        if let listing {
            for edge in listing.edges where min(edge.source, edge.target) <= last && max(edge.source, edge.target) >= first {
                drawArrow(edge)
            }
        } else {
            for row in first...last {
                let number = style.text(String(row + 1), color: style.detailColor)
                number.draw(at: NSPoint(x: gutter - 7 - number.size().width, y: origin + CGFloat(row) * height))
            }
        }
    }

    private func drawArrow(_ edge: CodeListing.Edge) {
        let x = gutter - 15.5 - CGFloat(edge.lane * 5)
        let end = gutter - 5.5
        let y = textContainerOrigin.y + floor(style.lineHeight / 2) + 0.5
        let startY = y + CGFloat(edge.source) * style.lineHeight
        let endY = y + CGFloat(edge.target) * style.lineHeight
        let active = activeRow == edge.source || activeRow == edge.target
        let color = edge.target < edge.source ? style.color(0xa32d2d, 0xff8585) : style.color(0x0000a0, 0x93b7ff)
        color.set()
        let path = NSBezierPath()
        path.lineWidth = active ? 2 : 1
        if edge.conditional { path.setLineDash([3, 2], count: 2, phase: 0) }
        path.move(to: NSPoint(x: end, y: startY))
        path.line(to: NSPoint(x: x, y: startY))
        path.line(to: NSPoint(x: x, y: endY))
        path.line(to: NSPoint(x: end - 4, y: endY))
        path.stroke()
        let head = NSBezierPath()
        head.move(to: NSPoint(x: end, y: endY))
        head.line(to: NSPoint(x: end - 5, y: endY - 3))
        head.line(to: NSPoint(x: end - 5, y: endY + 3))
        head.close()
        head.fill()
    }

    private func row(at event: NSEvent) -> Int? {
        let point = convert(event.locationInWindow, from: nil)
        let index = Int(floor((point.y - textContainerOrigin.y) / style.lineHeight))
        return index >= 0 && index < rowCount ? index : nil
    }

    private static let word = try! NSRegularExpression(pattern: #"[\w.$]+"#)

    private func character(at event: NSEvent) -> Int? {
        guard let container = textContainer, let manager = layoutManager else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let location = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        // Hit the full glyph, including its right half. TextKit returns the nearest
        // glyph even in trailing whitespace, so check its actual bounds too.
        let glyph = manager.glyphIndex(for: location, in: container)
        guard glyph < manager.numberOfGlyphs,
              manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(location)
        else { return nil }
        return manager.characterIndexForGlyph(at: glyph)
    }

    @discardableResult
    private func selectRow(_ address: UInt64, at event: NSEvent) -> AssemblyToken? {
        guard let listing, let selectOperand else { select?(address); return nil }
        let token = character(at: event).flatMap { listing.text.assemblyToken(at: $0) }
        selectOperand(address, token)
        return token
    }

    private func word(at index: Int?) -> String {
        let source = string as NSString
        guard let index, index < source.length else { return "" }
        let line = source.lineRange(for: NSRange(location: index, length: 0))
        let tokens = Self.word.matches(in: string, range: line)
        guard let match = tokens.first(where: { NSLocationInRange(index, $0.range) }) else { return "" }
        return source.substring(with: match.range)
    }

    private func syncAddress(_ row: Int) {
        if let mapped = lineAddresses[row], mapped != address { select?(mapped) }
    }

    private func pseudocodeSelection(at index: Int?, row: Int) -> PseudocodeSelection {
        guard listing == nil, let index else { return PseudocodeSelection() }
        return PseudocodeMapping.selection(at: index, in: string, onLine: row, names: variables,
                                           variables: variableReferences, members: memberReferences, functions: functionReferences)
    }

    private func activateToken(_ token: PseudocodeSelection, fallback: String = "") {
        selectToken?(token)
        if query.isEmpty {
            highlight(token.member?.name ?? token.variable ?? token.function?.name ?? fallback,
                      token: true, member: token.member, function: token.function)
        }
    }

    // Headers and labels can share an instruction's address, but are not instructions themselves.
    private func markerAddress(_ row: Int) -> UInt64? {
        guard let listing else { return lineAddresses[row] }
        let at = listing.addresses[row]
        return listing.instructionRows[at] == row ? at : nil
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if action != nil {
            addCursorRect(NSRect(x: 0, y: 0, width: markerWidth, height: bounds.height), cursor: .pointingHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let row = row(at: event) else {
            super.mouseDown(with: event)
            return
        }
        if convert(event.locationInWindow, from: nil).x < markerWidth, let action {
            if event.clickCount == 1, let at = markerAddress(row) { action(.breakpoint, at) }
            return
        }
        activate(row)
        if let listing {
            let address = listing.addresses[row]
            selectRow(address, at: event)
            if event.clickCount == 2, let origin = listing.references[row] {
                jump?(origin)
                return
            }
            if event.clickCount == 2, listing.instructionRows[address] == row, isFollowable(address) {
                follow?(address)
                return
            }
        } else {
            syncAddress(row)
            let index = character(at: event)
            let selection = pseudocodeSelection(at: index, row: row)
            let fallback = word(at: index)
            activateToken(selection, fallback: fallback)
            if event.clickCount == 2, selection.member == nil, selection.variable == nil,
               let symbol = selection.function?.name ?? (fallback.hasPrefix("sym.") ? fallback : nil) {
                followSymbol?(symbol)
                return
            }
        }
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        super.keyDown(with: event)
        guard listing == nil else { return }
        let location = selectedRange().location
        guard let line = lineIndex(for: location) else { activateToken(PseudocodeSelection()); return }
        activate(line)
        syncAddress(line)
        activateToken(pseudocodeSelection(at: location, row: line))
    }

    private func isFollowable(_ address: UInt64) -> Bool {
        guard case let .assembly(instructions, _, _, _, _) = source else { return false }
        return instructions.first(where: { $0.address == address })?.target != nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let row = row(at: event), let address = listing?.addresses[row] ?? lineAddresses[row] ?? self.address,
              action != nil else { return super.menu(for: event) }
        activate(row)
        let operand = selectRow(address, at: event)
        window?.makeFirstResponder(self)
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ key: String, _ command: ListingAction, forToken: Bool = false) {
            let item = menu.addItem(withTitle: title, action: #selector(runAction), keyEquivalent: key)
            item.keyEquivalentModifierMask = []
            item.representedObject = (command, forToken ? nil : address)
            item.target = self
        }
        if listing == nil {
            contextToken = pseudocodeSelection(at: character(at: event), row: row)
            activateToken(contextToken)
            let contextVariable = contextToken.variable
            let title = contextVariable.map { "Set struct type for \($0)…" } ?? "Set struct type…"
            let apply = menu.addItem(withTitle: title, action: #selector(applyStructType), keyEquivalent: contextVariable == nil ? "" : "y")
            apply.target = self
            apply.keyEquivalentModifierMask = []
            menu.addItem(withTitle: "Create new struct type…", action: #selector(createStructType), keyEquivalent: "").target = self
            let callee = contextToken.function
            add(callee.map { "Set type for \($0.name)…" } ?? "Set function type…",
                contextVariable == nil ? "y" : "", .setType, forToken: callee != nil)
            menu.addItem(.separator())
        }
        if isFollowable(address) {
            let item = menu.addItem(withTitle: "Follow operand", action: #selector(followOperand), keyEquivalent: "\r")
            item.keyEquivalentModifierMask = []
            item.target = self
        }
        add("Jump to address…", "g", .jump)
        if listing == nil, let name = contextToken.referenceName {
            add("Cross references to \(name)…", "x", .xrefs, forToken: true)
        } else if let operand {
            add(operand.referenceTitle + "…", "x", .xrefs)
        } else {
            add("Jump to xref…", "x", .xrefs)
        }
        menu.addItem(.separator())
        add("Toggle breakpoint", "\u{f705}", .breakpoint)
        if listing == nil, let name = contextToken.referenceName {
            add("Rename \(name)…", "n", .rename, forToken: true)
        } else if let member = operand?.member {
            add("Rename \(member.qualifiedName)…", "n", .rename)
        } else {
            add("Rename…", "n", .rename)
        }
        if listing != nil {
            if let operand, operand.target == nil, operand.member == nil, case let .assembly(lines, _, _, _, arm) = source,
               (arm && RegisterSelection.supports(operand.text)) ||
                lines.first(where: { $0.address == address })?.stackVariableNames.contains(operand.text) == true {
                add("Set struct type for \(operand.text)…", "y", .setType)
            } else if operand?.target != nil || operand == nil {
                add("Set type…", "y", .setType)
            }
        }
        add("Edit comment…", ";", .comment)
        menu.addItem(.separator())
        if listing != nil {
            add("Graph view", " ", .toggleGraph)
            add("Decompile", "\u{f708}", .decompile)
            menu.addItem(.separator())
        }
        menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "c").target = self
        add("Copy address", "", .copyAddress)
        return menu
    }

    @objc private func applyStructType() { setStructure?(contextToken.variable, false) }
    @objc private func createStructType() { setStructure?(contextToken.variable, true) }

    @objc private func runAction(_ item: NSMenuItem) {
        guard let (command, at) = item.representedObject as? (ListingAction, UInt64?) else { return }
        if let at {
            action?(command, at)
        } else {
            selectToken?(contextToken)
            tokenAction?(command)
        }
    }

    @objc private func followOperand() {
        guard let listing else { return }
        follow?(listing.addresses[activeRow])
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)), listing?.addresses.indices.contains(activeRow) == true { return true }
        return super.validateUserInterfaceItem(item)
    }

    override func copy(_ sender: Any?) {
        if selectedRange().length > 0 {
            super.copy(sender)
        } else if let listing, listing.prefixRanges.indices.contains(activeRow) {
            let line = (string as NSString).lineRange(for: listing.prefixRanges[activeRow])
            let text = (string as NSString).substring(with: line).trimmingCharacters(in: .newlines)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }
}
