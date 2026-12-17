import XCTest
@testable import ADI

final class TabLayoutTests: XCTestCase {
    func testChatIsOptionalAndRestoresWithoutChangingTheCodeTab() throws {
        var layout = TabLayout()
        XCTAssertFalse(layout.panels(at: .right).contains(.ai))
        layout.activate(.ai)
        XCTAssertEqual(layout.active(at: .right), .ai)
        layout.place(.ai, at: .site(.floating))
        let data = try JSONEncoder().encode(layout)
        var saved = try JSONDecoder().decode(TabLayout.self, from: data)
        XCTAssertEqual(saved.floating, [.ai])
        saved.hideAI()
        XCTAssertTrue(saved.floating.isEmpty)
        XCTAssertEqual(saved.primary, .disassembly)
        saved.activate(.ai)
        XCTAssertEqual(saved.active(at: .right), .ai)
    }

    func testDraggingActivePseudocodeToSplitRevealsGraph() {
        var layout = TabLayout()
        layout.activate(.view(.pseudo))
        layout.place(.view(.pseudo), at: .site(.right))
        XCTAssertEqual(layout.primary, .disassembly)
        XCTAssertEqual(layout.active(at: .right), .view(.pseudo))
        XCTAssertEqual(layout.visible, [.disassembly, .pseudo])
    }

    func testReorderingUsesFinalIndexAndSelectsMovedTab() {
        var layout = TabLayout()
        XCTAssertEqual(layout.main, Subview.allCases)
        XCTAssertEqual(layout.visible, [.disassembly])
        layout.place(.view(.disassembly), at: .index(2))
        XCTAssertEqual(Array(layout.main.prefix(3)), [.pseudo, .hex, .disassembly])
        layout.place(.view(.hex), at: .index(-10))
        XCTAssertEqual(layout.main.first, .hex)
        layout.place(.view(.pseudo), at: .index(99))
        XCTAssertEqual(layout.main.last, .pseudo)
        XCTAssertEqual(layout.primary, .pseudo)
    }

    func testDetachedTabsRetainTheirSlotsDuringReordering() {
        var layout = TabLayout()
        layout.place(.view(.pseudo), at: .site(.floating))
        layout.place(.view(.hex), at: .site(.floating))
        layout.place(.view(.types), at: .index(0))
        XCTAssertEqual(layout.visible, [.types, .pseudo, .hex])
        layout.activate(.view(.pseudo))
        XCTAssertEqual(layout.primary, .types)
        layout.dock(.view(.pseudo))
        layout.dock(.view(.hex))
        XCTAssertEqual(Array(layout.main.prefix(4)), [.types, .pseudo, .hex, .disassembly])
        XCTAssertEqual(layout.visible, [.hex])
        XCTAssertTrue(layout.floating.isEmpty)
    }

    func testMultipleSplitsAndStackSelectionAreIndependent() {
        var layout = TabLayout()
        layout.place(.view(.names), at: .site(.left))
        layout.place(.view(.types), at: .site(.leftLower))
        layout.place(.view(.pseudo), at: .site(.right))
        layout.place(.view(.hex), at: .site(.rightLower))
        layout.place(.view(.strings), at: .site(.bottom))
        XCTAssertEqual(layout.visible, [.disassembly, .names, .types, .pseudo, .hex, .strings])
        XCTAssertEqual(layout.panels(at: .left), [.functions, .view(.names)])
        XCTAssertEqual(layout.panels(at: .bottom), [.output, .view(.strings)])

        layout.activate(.functions)
        layout.activate(.output)
        XCTAssertEqual(layout.visible, [.disassembly, .types, .pseudo, .hex])
        layout.place(.view(.imports), at: .site(.right))
        XCTAssertEqual(layout.visible, [.disassembly, .types, .imports, .hex])
        layout.place(.view(.imports), at: .site(.floating))
        XCTAssertEqual(layout.active(at: .right), .view(.pseudo))
        XCTAssertEqual(layout.visible, [.disassembly, .types, .pseudo, .imports, .hex])
        layout.dock(.view(.imports))
        XCTAssertEqual(layout.active(at: .right), .view(.imports))
        layout.dock(.view(.imports))
        XCTAssertEqual(layout.active(at: .right), .view(.pseudo))
        XCTAssertEqual(layout.primary, .imports)
    }

    func testFloatingToolsReturnToPreviousSitesThenHome() {
        var layout = TabLayout()
        XCTAssertEqual(layout.active(at: .left), .functions)
        XCTAssertEqual(layout.active(at: .bottom), .output)
        layout.place(.functions, at: .site(.right))
        layout.place(.output, at: .site(.leftLower))
        layout.place(.functions, at: .site(.floating))
        layout.place(.output, at: .site(.floating))
        XCTAssertEqual(layout.floating, [.functions, .output])
        XCTAssertEqual(layout.visible, [.disassembly])
        XCTAssertTrue(layout.panels(at: .right).isEmpty)
        XCTAssertTrue(layout.panels(at: .leftLower).isEmpty)
        layout.dock(.output)
        layout.dock(.functions)
        XCTAssertEqual(layout.active(at: .right), .functions)
        XCTAssertEqual(layout.active(at: .leftLower), .output)
        layout.dock(.functions)
        layout.dock(.output)
        XCTAssertEqual(layout.active(at: .left), .functions)
        XCTAssertEqual(layout.active(at: .bottom), .output)
        XCTAssertEqual(layout.main, Subview.allCases)
    }

    func testHidingAndRevealingOutputInAStackOrWindow() {
        var layout = TabLayout()
        layout.place(.view(.hex), at: .site(.rightLower))
        layout.place(.output, at: .site(.rightLower))
        XCTAssertEqual(layout.active(at: .rightLower), .output)
        layout.outputVisible = false
        XCTAssertEqual(layout.panels(at: .rightLower), [.view(.hex)])
        XCTAssertEqual(layout.visible, [.disassembly, .hex])
        layout.outputVisible = true
        XCTAssertEqual(layout.active(at: .rightLower), .output)
        layout.place(.output, at: .site(.floating))
        layout.outputVisible = false
        XCTAssertTrue(layout.floating.isEmpty)
        layout.activate(.output)
        XCTAssertTrue(layout.outputVisible)
        XCTAssertEqual(layout.active(at: .rightLower), .output)
        layout.outputVisible = false
        layout.place(.output, at: .site(.bottom))
        XCTAssertEqual(layout.active(at: .bottom), .output)
    }

    func testMainStripRequiresAtLeastOneDocumentAndRejectsTools() {
        var layout = TabLayout()
        for tab in Subview.allCases.dropFirst() { layout.place(.view(tab), at: .site(.floating)) }
        let before = layout
        layout.place(.view(.disassembly), at: .site(.floating))
        layout.place(.view(.disassembly), at: .site(.left))
        layout.place(.output, at: .site(.center))
        layout.place(.functions, at: .index(0))
        XCTAssertEqual(layout, before)
        layout.place(.view(.hex), at: .index(0))
        XCTAssertEqual(layout.main, [.hex, .disassembly])
        XCTAssertEqual(layout.primary, .hex)
    }

    @MainActor
    func testToolTakingOverAStackCannotLeaveAHiddenSelection() {
        let workspace = LinuxWorkspace()
        workspace.place(.view(.hex), at: .site(.rightLower))
        workspace.select(0x200, AssemblyToken(text: "value", target: 0x400), in: .hex)
        workspace.place(.functions, at: .site(.floating))
        XCTAssertEqual(workspace.tab, .hex)
        XCTAssertEqual(workspace.operand?.target, 0x400)
        workspace.place(.output, at: .site(.rightLower))
        XCTAssertEqual(workspace.tab, .disassembly)
        XCTAssertNil(workspace.operand)
        XCTAssertEqual(workspace.address, 0x200)
        workspace.hideOutput()
        XCTAssertEqual(workspace.layout.visible, [.disassembly, .hex])
        workspace.reveal(.view(.hex))
        XCTAssertEqual(workspace.tab, .hex)
        workspace.reveal(.output)
        XCTAssertEqual(workspace.tab, .disassembly)
    }

    func testSavedLayoutRestoresStackHistoryAndFloatingReturnSites() throws {
        var layout = TabLayout()
        layout.place(.view(.types), at: .index(0))
        layout.activate(.view(.strings))
        layout.place(.view(.hex), at: .site(.rightLower))
        layout.place(.view(.imports), at: .site(.rightLower))
        layout.place(.view(.pseudo), at: .site(.rightLower))
        layout.place(.functions, at: .site(.leftLower))
        layout.place(.functions, at: .site(.floating))
        layout.place(.view(.names), at: .site(.floating))
        layout.place(.output, at: .site(.right))
        layout.outputVisible = false

        var restored = try JSONDecoder().decode(TabLayout.self, from: JSONEncoder().encode(layout))
        XCTAssertEqual(restored, layout)
        XCTAssertEqual(restored.main.first, .types)
        XCTAssertEqual(restored.primary, .strings)
        XCTAssertEqual(restored.floating, [.functions, .view(.names)])
        XCTAssertNil(restored.active(at: .right))
        restored.outputVisible = true
        XCTAssertEqual(restored.active(at: .right), .output)
        restored.dock(.functions)
        XCTAssertEqual(restored.active(at: .leftLower), .functions)
        restored.place(.view(.pseudo), at: .site(.floating))
        XCTAssertEqual(restored.active(at: .rightLower), .view(.imports))
    }

    func testDecodeValidatesTheSavedDesktopBeforeAddingNewTabs() throws {
        struct Saved: Encodable {
            var layout = DockLayout()
            var order = Subview.allCases
            var previous = [DockSite: DockPanel]()
            var outputHidden = false

            func decode() throws -> TabLayout {
                try JSONDecoder().decode(TabLayout.self, from: JSONEncoder().encode(self))
            }
        }

        let older = Saved(order: [.pseudo, .disassembly])
        XCTAssertEqual(try older.decode().main, older.order + Array(Subview.allCases.dropFirst(2)))
        XCTAssertThrowsError(try Saved(order: []).decode())
        XCTAssertThrowsError(try Saved(order: [.hex, .pseudo, .hex]).decode())
        var noCenter = older
        for tab in noCenter.order { noCenter.layout.place(.view(tab), at: .right) }
        XCTAssertThrowsError(try noCenter.decode())

        for (panel, site) in [(DockPanel.functions, DockSite.center), (.overview, .right),
                              (.debug(.locals), .bottom), (.view(.hex), .floating)] {
            var invalid = Saved()
            invalid.layout.placements[panel] = site
            XCTAssertThrowsError(try invalid.decode())
        }
        var hidden = Saved(outputHidden: true)
        hidden.layout.place(.output, at: .floating)
        XCTAssertThrowsError(try hidden.decode())
        var stale = Saved()
        stale.layout.selected[.right] = .view(.pseudo)
        XCTAssertThrowsError(try stale.decode())
    }

    @MainActor
    func testBadDesktopSettingsFallBackAndNeverOverwriteOnLaunch() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        for state in [DesktopLayout(tab: .pseudo), DesktopLayout(sizes: [.left: -1]),
                      DesktopLayout(zoom: 400), DesktopLayout(windows: [.overview: Data()])] {
            try DesktopSettings(state, pinned: true).write(to: file)
            XCTAssertThrowsError(try DesktopSettings.read(from: file))
        }
        let corrupt = Data("incomplete".utf8)
        try corrupt.write(to: file)
        let workspace = LinuxWorkspace(desktopURL: file)
        XCTAssertEqual(workspace.desktop, DesktopLayout())
        workspace.close()
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }

    func testRepeatedMovesKeepEveryPanelInExactlyOneSite() throws {
        var layout = TabLayout()
        let all = [DockPanel.functions, .output] + Subview.allCases.map(DockPanel.view)
        let drops = DockSite.allCases.map(TabDrop.site) + [.index(3), .index(0)]
        for drop in drops {
            for panel in all {
                layout.place(panel, at: drop)
                let placed = DockSite.allCases.flatMap { layout.panels(at: $0) }
                XCTAssertEqual(placed.count, all.count)
                XCTAssertEqual(Set(placed), Set(all))
                XCTAssertTrue(layout.main.contains(layout.primary))
                let saved = try JSONEncoder().encode(layout)
                XCTAssertEqual(try JSONDecoder().decode(TabLayout.self, from: saved), layout)
            }
        }
    }
}
