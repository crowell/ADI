import Foundation
import XCTest
@testable import ADI

final class TabStripTests: XCTestCase {
    private let size = CGSize(width: 1320, height: 732)

    func testReorderUsesTheActualCenterStripAfterResizing() throws {
        var layout = TabLayout()
        layout.place(.view(.pseudo), at: .site(.right))
        let g = DockGeometry(size: size, layout: layout, sizes: [.left: 300, .right: 350])
        let strip = try XCTUnwrap(g.frames[.center])
        XCTAssertEqual(strip.minX, 305)
        XCTAssertEqual(strip.width, 660)
        for i in 0..<5 {
            let point = CGPoint(x: strip.minX + strip.width * (CGFloat(i) + 0.5) / 5, y: 16)
            XCTAssertEqual(g.destination(point, panel: .view(.pseudo), count: 5), .index(i))
        }
        let center = CGPoint(x: strip.midX, y: 16)
        XCTAssertEqual(g.destination(center, panel: .functions, count: 5), .site(.floating))
        XCTAssertEqual(g.destination(center, panel: .output, count: 5), .site(.floating))
    }

    func testUpperAndLowerDropTargetsUseTopLeftWindowCoordinates() {
        let g = DockGeometry(size: size, layout: TabLayout())
        func target(_ x: CGFloat, _ y: CGFloat) -> TabDrop {
            g.destination(CGPoint(x: x, y: y), panel: .functions, count: 5)
        }
        XCTAssertEqual(target(75, 0), .site(.left))
        XCTAssertEqual(target(1240, 180), .site(.right))
        XCTAssertEqual(target(75, 430), .site(.leftLower))
        XCTAssertEqual(target(1240, 430), .site(.rightLower))
        XCTAssertEqual(target(640, 345), .site(.floating))
        XCTAssertEqual(target(1240, 660), .site(.bottom))
        XCTAssertEqual(target(-10, 120), .site(.floating))
        XCTAssertEqual(target(1240, 790), .site(.floating))
    }

    func testAllFiveDividersAndSixRegionsFitWithoutOverlaps() {
        var layout = TabLayout()
        layout.place(.view(.strings), at: .site(.leftLower))
        layout.place(.view(.pseudo), at: .site(.right))
        layout.place(.view(.hex), at: .site(.rightLower))
        let sizes: [DockSite: CGFloat] = [.left: 999, .right: 999, .leftLower: 155, .rightLower: 112, .bottom: 1000]
        for window in [size, CGSize(width: 650, height: 430), CGSize(width: 2000, height: 1000)] {
            let g = DockGeometry(size: window, layout: layout, sizes: sizes)
            XCTAssertEqual(g.frames.count, 6)
            XCTAssertEqual(g.dividers.count, 5)
            XCTAssertNotEqual(g.extent(.leftLower), g.extent(.rightLower))
            let rects = Array(g.frames.values) + Array(g.dividers.values)
            var area: CGFloat = 0
            for (index, frame) in rects.enumerated() {
                XCTAssertGreaterThan(frame.width, 0)
                XCTAssertGreaterThan(frame.height, 0)
                area += frame.width * frame.height
                for other in rects.dropFirst(index + 1) {
                    XCTAssertTrue(frame.intersection(other).isEmpty)
                }
            }
            XCTAssertEqual(area, window.width * window.height, accuracy: 0.001)
        }
    }

    func testFloatingToolsReclaimSpaceAndRestoreSizes() throws {
        var layout = TabLayout()
        layout.place(.view(.hex), at: .site(.leftLower))
        let initial = DockGeometry(size: size, layout: layout)
        layout.place(.functions, at: .site(.floating))
        layout.place(.output, at: .site(.floating))
        let g = DockGeometry(size: size, layout: layout)
        XCTAssertEqual(g.frames[.leftLower]?.height, size.height)
        XCTAssertEqual(g.dividers.count, 1)
        XCTAssertNil(g.frames[.bottom])
        XCTAssertEqual(g.frames[.center]?.height, size.height)
        layout.dock(.functions)
        layout.dock(.output)
        XCTAssertEqual(DockGeometry(size: size, layout: layout).frames, initial.frames)
    }
}
