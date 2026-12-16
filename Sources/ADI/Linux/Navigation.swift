import Foundation
import SwiftUI

struct NavigationBand: View {
    let model: LinuxWorkspace
    let info: BinaryInfo

    private struct Regions: Equatable {
        let sections: [SectionInfo]
        let functions: [FunctionInfo]
    }

    @State private var scale: AddressScale?
    @State private var hover: UInt64?

    var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 5) {
                Button("◀") { jump(0) }.buttonStyle(.plain).help("First segment")
                GeometryReader { proxy in
                    if let scale {
                        let width = max(proxy.size.width, 1)
                        let cursor = scale.position(model.address)
                        let preview = hover.flatMap(scale.position)
                        Canvas { context, size in
                            for span in scale.spans {
                                let x = span.offset * width / scale.count
                                let length = max(1, span.count * width / scale.count)
                                let rect = CGRect(x: x, y: 0, width: length, height: size.height)
                                context.fill(Path(rect), with: .color(span.kind.color))
                            }
                            if let cursor {
                                let rect = CGRect(x: cursor * width - 1, y: 0, width: 3, height: size.height)
                                context.fill(Path(rect), with: .color(.yellow))
                            }
                            if let preview {
                                let rect = CGRect(x: preview * width, y: 0, width: 1, height: size.height)
                                context.fill(Path(rect), with: .color(Ink.dark))
                            }
                        }
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let point): hover = scale.address(point.x / width)
                            case .ended: hover = nil
                            }
                        }
                        .onTapGesture { (point: CGPoint) in jump(point.x / width) }
                        .simultaneousGesture(DragGesture(minimumDistance: 4)
                            .onChanged { hover = scale.address($0.location.x / width) }
                            .onEnded { jump($0.location.x / width) })
                    }
                }
                Button("▶") { jump(1) }.buttonStyle(.plain).help("Last segment")
            }.frame(height: 17)
            HStack(spacing: 12) {
                ForEach(RegionKind.allCases, id: \.self) { kind in
                    HStack(spacing: 5) {
                        Rectangle().fill(kind.color).frame(width: 12, height: 12)
                        Text(kind.rawValue)
                    }.fixedSize()
                }
                Spacer(minLength: 0)
                if let hover {
                    Text("\(info.section(at: hover)?.shortName ?? ""):\(hover.hex)")
                        .font(.system(size: 11, design: .monospaced)).lineLimit(1)
                }
            }.frame(height: 16)
        }
        .font(.system(size: 12)).padding(.horizontal, 9).padding(.vertical, 4)
        .background(Ink.bar)
        .onChange(of: Regions(sections: info.sections, functions: info.functions), initial: true) { _, _ in
            hover = nil
            scale = AddressScale(info: info)
        }
    }

    private func jump(_ fraction: Double) {
        guard let value = scale?.address(fraction) else { return }
        if model.tab != .hex, let function = info.function(at: value) {
            model.navigate(function.address, in: model.tab == .pseudo ? .pseudo : .disassembly)
        } else {
            model.navigate(value, in: .hex)
        }
    }
}

struct Overview: View {
    let model: LinuxWorkspace
    @State private var page: AssemblyDocument?

    var body: some View {
        let input = AssemblyDocument.Input(blocks: model.blocks, lines: [], function: model.function,
                                           graph: true, arm: model.info?.isARM == true, folded: [])
        VStack(spacing: 0) {
            HStack {
                Text("Graph overview").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("\(input.blocks.count)").font(.caption)
            }.padding(.horizontal, 10).frame(height: 25).background(Ink.bar)
            GeometryReader { proxy in
                if let page, !page.bounds.isEmpty {
                    let size = proxy.size
                    let scale = min(max(1, size.width - 12) / page.bounds.width,
                                    max(1, size.height - 12) / page.bounds.height)
                    let offset = CGPoint(x: size.width / 2 - page.bounds.midX * scale,
                                         y: size.height / 2 - page.bounds.midY * scale)
                    let address = model.address
                    Canvas { context, _ in
                        context.translateBy(x: offset.x, y: offset.y)
                        context.scaleBy(x: scale, y: scale)
                        for edge in page.edges {
                            var line = Path()
                            line.addLines(edge.points)
                            let color: Color
                            switch edge.kind {
                            case .jump: color = Ink.blue
                            case .taken: color = .green
                            case .fallthroughBranch: color = .red
                            }
                            context.stroke(line, with: .color(color), lineWidth: 1 / scale)
                        }
                        for (i, box) in page.boxes.enumerated() {
                            let block = page.input.blocks[i]
                            let active = block.address == address || block.instructions.contains { $0.contains(address) }
                            let tint = Color(red: 0.62, green: 0.81, blue: 0.81)
                            context.fill(Path(box), with: .color(active ? tint : .white))
                            context.stroke(Path(box), with: .color(Ink.dark), lineWidth: (active ? 1.5 : 0.8) / scale)
                        }
                    }
                    .onTapGesture { (point: CGPoint) in
                        let site = CGPoint(x: (point.x - offset.x) / scale, y: (point.y - offset.y) / scale)
                        guard let i = page.boxes.firstIndex(where: { $0.contains(site) }) else { return }
                        let block = page.input.blocks[i]
                        model.select(block.instructions.first?.address ?? block.address, in: .disassembly)
                    }
                }
            }
            .background(Color(red: 0.87, green: 0.96, blue: 0.98))
        }
        .frame(height: 145)
        .onChange(of: input, initial: true) { _, current in page = AssemblyDocument(current) }
    }
}
