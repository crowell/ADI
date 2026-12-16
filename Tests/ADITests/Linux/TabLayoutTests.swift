import XCTest
@testable import ADI

final class TabLayoutTests: XCTestCase {
    func testDraggingActivePseudocodeToSplitRevealsGraph() {
        var layout = TabLayout()
        layout.activate(.pseudo)
        layout.place(.pseudo, at: .right)
        XCTAssertEqual(layout.primary, .disassembly)
        XCTAssertEqual(layout.secondary, .pseudo)
    }

    func testReorderingUsesFinalIndexAndSelectsMovedTab() {
        var layout = TabLayout()
        XCTAssertEqual(layout.main, Subview.allCases)
        XCTAssertEqual(layout.visible, [.disassembly])
        layout.place(.disassembly, at: .index(2))
        XCTAssertEqual(Array(layout.main.prefix(3)), [.pseudo, .hex, .disassembly])
        layout.place(.hex, at: .index(-10))
        XCTAssertEqual(layout.main.first, .hex)
        layout.place(.pseudo, at: .index(99))
        XCTAssertEqual(layout.main.last, .pseudo)
        XCTAssertEqual(layout.primary, .pseudo)
    }

    func testDetachedTabsRetainTheirSlotsDuringReordering() {
        var layout = TabLayout()
        layout.place(.pseudo, at: .floating)
        layout.place(.hex, at: .floating)
        layout.place(.types, at: .index(0))
        XCTAssertEqual(layout.visible, [.types, .pseudo, .hex])
        layout.activate(.pseudo)
        XCTAssertEqual(layout.primary, .types)
        layout.dock(.pseudo)
        layout.dock(.hex)
        XCTAssertEqual(Array(layout.main.prefix(4)), [.types, .pseudo, .hex, .disassembly])
        XCTAssertEqual(layout.visible, [.hex])
        XCTAssertTrue(layout.floating.isEmpty)
    }

    func testSplitReplacementAndMovingBetweenSites() {
        var layout = TabLayout()
        layout.place(.disassembly, at: .left)
        XCTAssertEqual(layout.primary, .pseudo)
        layout.place(.hex, at: .bottom)
        XCTAssertEqual(layout.main.first, .disassembly)
        XCTAssertEqual(layout.secondary, .hex)
        XCTAssertEqual(layout.side, .bottom)
        layout.activate(.hex)
        XCTAssertEqual(layout.primary, .pseudo)
        layout.place(.hex, at: .floating)
        XCTAssertNil(layout.secondary)
        layout.place(.hex, at: .right)
        XCTAssertTrue(layout.floating.isEmpty)
        XCTAssertEqual(layout.visible, [.pseudo, .hex])
        layout.dock(.hex)
        XCTAssertEqual(layout.main, Subview.allCases)
        XCTAssertEqual(layout.primary, .hex)
    }

    func testLastMainTabCanSwapButCannotLeaveAnEmptyPane() {
        var layout = TabLayout()
        for tab in Subview.allCases.dropFirst() { layout.place(tab, at: .floating) }
        let before = layout
        layout.place(.disassembly, at: .floating)
        layout.place(.disassembly, at: .left)
        XCTAssertEqual(layout, before)
        layout.place(.pseudo, at: .bottom)
        layout.place(.disassembly, at: .right)
        XCTAssertEqual(layout.main, [.pseudo])
        XCTAssertEqual(layout.primary, .pseudo)
        XCTAssertEqual(layout.secondary, .disassembly)
        layout.place(.hex, at: .index(0))
        XCTAssertEqual(layout.main, [.hex, .pseudo])
        XCTAssertEqual(layout.primary, .hex)
    }

    func testRepeatedMovesKeepEveryTabInExactlyOneSite() {
        var layout = TabLayout()
        let drops: [TabDrop] = [.left, .floating, .index(3), .right, .bottom, .index(0)]
        for drop in drops {
            for view in Subview.allCases {
                layout.place(view, at: drop)
                var tabs = layout.main + Array(layout.floating)
                if let split = layout.secondary { tabs.append(split) }
                XCTAssertEqual(tabs.count, Subview.allCases.count)
                XCTAssertEqual(Set(tabs), Set(Subview.allCases))
                XCTAssertTrue(layout.main.contains(layout.primary))
            }
        }
    }
}
