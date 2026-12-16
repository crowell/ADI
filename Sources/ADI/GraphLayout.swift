#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// Layers the non-loop edges, then routes longer branches through the free
/// space between the intervening blocks. Everything is in unscaled points.
struct GraphLayout {
    struct Edge {
        enum Kind { case jump, taken, fallthroughBranch }
        let from: Int
        let to: Int
        let kind: Kind
        var points = [CGPoint]()
        var isLoop = false
    }

    private(set) var nodes = [CGRect]()
    private(set) var edges = [Edge]()
    private(set) var bounds = CGRect.null

    init(blocks: [BasicBlock] = [], sizes: [CGSize] = []) {
        guard !blocks.isEmpty, sizes.count == blocks.count else { return }
        let index = Dictionary(blocks.indices.map { (blocks[$0].address, $0) }, uniquingKeysWith: { a, _ in a })
        var outgoing = Array(repeating: [Int](), count: blocks.count)
        var incoming = outgoing
        for (i, block) in blocks.enumerated() {
            func add(_ target: UInt64?, _ kind: Edge.Kind) {
                guard let target, let next = index[target] else { return }
                outgoing[i].append(edges.count)
                incoming[next].append(edges.count)
                edges.append(Edge(from: i, to: next, kind: kind))
            }
            if block.fail != block.jump {
                add(block.fail, block.jump == nil ? .jump : .fallthroughBranch)
            }
            add(block.jump, block.fail == nil || block.jump == block.fail ? .jump : .taken)
        }

        let layers = Self.layers(outgoing: outgoing, edges: edges)
        var rank = Array(repeating: 0, count: blocks.count)
        for (i, layer) in layers.enumerated() {
            for node in layer { rank[node] = i }
        }

        // Adjacent levels share a horizontal track. A loop or long jump
        // needs a separate track at each end of its vertical run.
        var tracks = Array(repeating: 0, count: layers.count + 1)
        var slots = [(Int, Int)]()
        for edge in edges {
            let start = rank[edge.from] + 1, end = rank[edge.to]
            slots.append((tracks[start], tracks[end]))
            tracks[start] += 1
            if start != end { tracks[end] += 1 }
        }
        var gaps = [CGFloat]()
        var y: CGFloat = 0
        nodes = sizes.map { CGRect(origin: .zero, size: $0) }
        for (i, layer) in layers.enumerated() {
            gaps.append(y)
            y += 30 + CGFloat(min(11, max(tracks[i] - 1, 0))) * 6
            var row = [(id: Int, center: CGFloat)]()
            for node in layer {
                let parents = incoming[node].map { edges[$0].from }.filter { rank[$0] < i }
                let x = parents.reduce(0) { $0 + nodes[$1].midX } / CGFloat(max(1, parents.count))
                row.append((node, x))
            }
            row.sort { $0.center < $1.center }
            // Average the two possible packing directions to keep siblings
            // symmetric under their parent even when they have different widths.
            var left = row.map(\.center), right = left
            for j in row.indices.dropFirst() {
                let k = row.count - j - 1
                func separation(_ p: Int) -> CGFloat {
                    (sizes[row[p].id].width + sizes[row[p + 1].id].width) / 2 + 22
                }
                left[j] = max(left[j], left[j - 1] + separation(j - 1))
                right[k] = min(right[k], right[k + 1] - separation(k))
            }
            for (j, item) in row.enumerated() {
                let x = ((left[j] + right[j] - sizes[item.id].width) / 2).rounded()
                nodes[item.id].origin = CGPoint(x: x, y: y)
                bounds = bounds.union(nodes[item.id])
            }
            y += layer.map { sizes[$0].height }.max() ?? 0
        }
        gaps.append(y)

        for node in nodes.indices {
            outgoing[node].sort { nodes[edges[$0].to].midX < nodes[edges[$1].to].midX }
            incoming[node].sort { nodes[edges[$0].from].midX < nodes[edges[$1].from].midX }
        }
        func port(_ edge: Int, _ group: [Int], _ node: Int) -> CGFloat {
            let position = CGFloat(group.firstIndex(of: edge) ?? 0) - CGFloat(group.count - 1) / 2
            let spacing = min(20, (nodes[node].width - 14) / CGFloat(group.count))
            return (nodes[node].midX + spacing * position).rounded()
        }

        var lanes = [(rows: Range<Int>, x: CGFloat)]()
        for (i, edge) in edges.enumerated() {
            let a = edge.from, b = edge.to
            let sx = port(i, outgoing[a], a), tx = port(i, incoming[b], b)
            let start = rank[a] + 1, end = rank[b]
            let sy = gaps[start] + 15 + CGFloat(slots[i].0 % 12) * 6
            let ty = gaps[end] + 15 + CGFloat(slots[i].1 % 12) * 6
            var points = [CGPoint(x: sx, y: nodes[a].maxY), CGPoint(x: sx, y: sy)]
            if start != end {
                let rows = min(start, end)..<max(start, end)
                var blocked = rows.flatMap { r in
                    layers[r].map { (nodes[$0].minX - 10)...(nodes[$0].maxX + 10) }
                }
                for lane in lanes where lane.rows.overlaps(rows) {
                    blocked.append((lane.x - 6)...(lane.x + 6))
                }
                let x = Self.freeLane(near: ((sx + tx) / 2).rounded(), avoiding: blocked)
                lanes.append((rows, x))
                points.append(CGPoint(x: x, y: sy))
                points.append(CGPoint(x: x, y: ty))
            }
            points.append(CGPoint(x: tx, y: ty))
            points.append(CGPoint(x: tx, y: nodes[b].minY))
            edges[i].points = points
            edges[i].isLoop = end < start
            for point in points { bounds = bounds.union(CGRect(origin: point, size: .zero)) }
        }
    }

    private static func freeLane(near x: CGFloat, avoiding spans: [ClosedRange<CGFloat>]) -> CGFloat {
        var current: ClosedRange<CGFloat>?
        for span in spans.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let range = current, range.overlaps(span) {
                current = range.lowerBound...max(range.upperBound, span.upperBound)
            } else if span.lowerBound > x {
                break
            } else {
                current = span
            }
        }
        guard let current, current.contains(x) else { return x }
        return x - current.lowerBound < current.upperBound - x ? current.lowerBound : current.upperBound
    }

    private static func layers(outgoing: [[Int]], edges: [Edge]) -> [[Int]] {
        var result = [[Int]]()
        var seen = Array(repeating: false, count: outgoing.count)
        var depth = Array(repeating: 0, count: outgoing.count)
        for root in outgoing.indices where !seen[root] {
            // Iterative reverse postorder also handles very deep routines.
            var postorder = [Int]()
            var stack = [(root, false)]
            while let (n, done) = stack.popLast() {
                if done {
                    postorder.append(n)
                } else if !seen[n] {
                    seen[n] = true
                    stack.append((n, true))
                    for e in outgoing[n].reversed() { stack.append((edges[e].to, false)) }
                }
            }
            let base = result.count
            var pending = Set(postorder)
            for node in postorder.reversed() {
                pending.remove(node)
                let row = base + depth[node]
                if row == result.count { result.append([]) }
                result[row].append(node)
                for i in outgoing[node] where pending.contains(edges[i].to) {
                    let next = edges[i].to
                    depth[next] = max(depth[next], depth[node] + 1)
                }
            }
        }
        return result
    }
}
