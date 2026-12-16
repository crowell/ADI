import XCTest
@testable import ADI

final class GraphTests: XCTestCase {
    private func diagram(_ edges: [(UInt64?, UInt64?)]) -> GraphLayout {
        let blocks = edges.enumerated().map { i, edge in
            BasicBlock(address: UInt64(i), instructions: [], jump: edge.0, fail: edge.1)
        }
        let sizes = edges.indices.map { i in
            CGSize(width: 113 + (i * 63) % 321, height: 43 + (i * 47) % 235)
        }
        return GraphLayout(blocks: blocks, sizes: sizes)
    }

    func testDiamond() {
        let layout = diagram([(2, 1), (3, nil), (3, nil), (nil, nil)])
        XCTAssertEqual(layout.edges.count, 4)
        XCTAssertEqual(layout.nodes[1].minY, layout.nodes[2].minY)
        XCTAssertLessThan(layout.nodes[2].midX, layout.nodes[0].midX)
        XCTAssertGreaterThan(layout.nodes[1].midX, layout.nodes[0].midX)
        XCTAssertEqual(layout.nodes[0].midX, layout.nodes[3].midX, accuracy: 1)
        XCTAssertEqual(layout.edges.first(where: { $0.to == 2 })?.kind, .taken)
        XCTAssertEqual(layout.edges.first(where: { $0.to == 1 })?.kind, .fallthroughBranch)
        assertClearPaths(layout)
    }

    func testBackEdgesLongBranchesAndSelfLoops() {
        let layout = diagram([(2, 1), (3, nil), (6, 3), (4, 5), (0, 5), (5, 6), (nil, nil)])
        XCTAssertEqual(layout.edges.filter(\.isLoop).count, 2)
        XCTAssertTrue(layout.edges.contains { !$0.isLoop && $0.points.count > 4 })
        assertClearPaths(layout)
    }

    func testDisconnectedAndExternalTargets() {
        let layout = diagram([(1, 1), (99, nil), (nil, nil), (nil, 2)])
        XCTAssertEqual(layout.nodes.count, 4)
        XCTAssertEqual(layout.edges.count, 2)
        XCTAssertTrue(layout.edges.allSatisfy { $0.kind == .jump })
        assertClearPaths(layout)
    }

    func testDeepRoutine() {
        let layout = diagram((0..<1000).map { (UInt64($0 + 1), nil) })
        XCTAssertEqual(layout.edges.count, 999)
        XCTAssertTrue(layout.nodes.allSatisfy { layout.bounds.contains($0) })
    }

    private func assertClearPaths(_ layout: GraphLayout, file: StaticString = #filePath, line: UInt = #line) {
        for (i, rect) in layout.nodes.enumerated() {
            XCTAssertFalse(layout.nodes.dropFirst(i + 1).contains { rect.intersects($0) }, file: file, line: line)
        }
        for edge in layout.edges {
            XCTAssertEqual(edge.points.first?.y, layout.nodes[edge.from].maxY, file: file, line: line)
            XCTAssertEqual(edge.points.last?.y, layout.nodes[edge.to].minY, file: file, line: line)
            for (p, q) in zip(edge.points, edge.points.dropFirst()) {
                XCTAssertTrue(p.x == q.x || p.y == q.y, file: file, line: line)
                let span = CGRect(x: min(p.x, q.x), y: min(p.y, q.y), width: abs(p.x - q.x), height: abs(p.y - q.y))
                XCTAssertTrue(layout.bounds.insetBy(dx: -1, dy: -1).contains(span), file: file, line: line)
                for box in layout.nodes {
                    XCTAssertFalse(box.insetBy(dx: 1, dy: 1).intersects(span.insetBy(dx: -0.5, dy: -0.5)),
                                   "edge \(edge.from)→\(edge.to) intersects \(box)", file: file, line: line)
                }
            }
        }
    }
}
