import Foundation
import XCTest
@testable import ADI

final class TabStripTests: XCTestCase {
    private let panel = CGSize(width: 1000, height: 432)

    private func target(_ x: CGFloat, _ y: CGFloat, count: Int = 5) -> TabDrop {
        TabDrop.target(at: CGPoint(x: x, y: y), in: panel, count: count)
    }

    func testTabRowChoosesFinalSlotEvenAtTheOuterEdges() {
        XCTAssertEqual(target(0, 0), .index(0))
        XCTAssertEqual(target(199, 31), .index(0))
        XCTAssertEqual(target(200, 31), .index(1))
        XCTAssertEqual(target(500, 16), .index(2))
        XCTAssertEqual(target(1000, 16), .index(4))
        XCTAssertEqual(target(999, 16, count: 1), .index(0))
    }

    func testSplitTargetsAreRelativeToContentBelowTabRow() {
        XCTAssertEqual(target(100, 32), .left)
        XCTAssertEqual(target(900, 200), .right)
        XCTAssertEqual(target(500, 331), .floating)
        XCTAssertEqual(target(500, 332), .bottom)
        XCTAssertEqual(target(1, 420), .bottom)
        XCTAssertEqual(target(999, 420), .bottom)
    }

    func testDropsOutsideTheWorkspaceFloat() {
        XCTAssertEqual(target(-1, 16), .floating)
        XCTAssertEqual(target(1001, 200), .floating)
        XCTAssertEqual(target(500, -1), .floating)
        XCTAssertEqual(target(500, 433), .floating)
        XCTAssertEqual(target(500, 16, count: 0), .floating)
        XCTAssertEqual(TabDrop.target(at: .zero, in: .zero, count: 1), .floating)
    }
}
