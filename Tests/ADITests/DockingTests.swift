import Foundation
import XCTest
@testable import ADI

final class DockingTests: XCTestCase {
    func testMoveDetachAndReturnToHome() {
        var dock = DockLayout()
        let hex = DockPanel.view(.hex)
        let tabs: [DockPanel] = [.view(.disassembly), hex, .output]
        XCTAssertEqual(dock.site(of: hex), .center)
        XCTAssertEqual(dock.site(of: .functions), .left)
        XCTAssertEqual(dock.site(of: .overview), .leftLower)
        XCTAssertEqual(dock.site(of: .debug(.registers)), .right)
        XCTAssertEqual(dock.site(of: .debug(.frames)), .rightLower)
        dock.choose(hex)
        XCTAssertEqual(dock.active(at: .center, among: tabs), hex)
        dock.place(hex, at: .bottom)
        XCTAssertEqual(dock.active(at: .bottom, among: tabs), hex)
        XCTAssertEqual(dock.active(at: .center, among: tabs), .view(.disassembly))
        XCTAssertNil(dock.selected[.center])
        dock.place(hex, at: .floating)
        XCTAssertEqual(dock.site(of: hex), .floating)
        XCTAssertEqual(dock.returnSite(for: hex), .bottom)
        XCTAssertEqual(dock.active(at: .bottom, among: tabs), .output)
        XCTAssertNil(dock.selected[.floating])
        dock.place(hex, at: .center)
        XCTAssertNil(dock.placements[hex])
        XCTAssertEqual(dock.active(at: .center, among: tabs), hex)
    }

    func testActiveFallsBackWhenChoiceIsHiddenOrInAnotherSite() {
        var dock = DockLayout()
        let registers = DockPanel.debug(.registers)
        let locals = DockPanel.debug(.locals)
        dock.choose(locals)
        XCTAssertEqual(dock.active(at: .right, among: [registers, locals]), locals)
        XCTAssertEqual(dock.active(at: .right, among: [.output, registers]), registers)
        XCTAssertNil(dock.active(at: .right, among: [.output]))
        dock.selected[.right] = .output
        XCTAssertEqual(dock.active(at: .right, among: [.output, registers]), registers)
        let before = dock
        dock.place(registers, at: .center)
        XCTAssertEqual(dock, before, "Only document views can enter the tab bar")
    }

    func testDropTargetsUseScreenCoordinatesAndPanelKind() {
        let surface = CGRect(x: -1200, y: 40, width: 1000, height: 500)
        func drop(_ x: CGFloat, _ y: CGFloat, _ panel: DockPanel = .view(.pseudo)) -> DockSite {
            let point = CGPoint(x: surface.minX + x, y: surface.minY + y)
            return DockLayout.target(at: point, in: surface, pane: panel)
        }
        XCTAssertEqual(drop(20, 89), .bottom)
        XCTAssertEqual(drop(20, 90), .leftLower)
        XCTAssertEqual(drop(20, 250), .left)
        XCTAssertEqual(drop(980, 249), .rightLower)
        XCTAssertEqual(drop(980, 490), .right)
        XCTAssertEqual(drop(500, 450), .center)
        XCTAssertEqual(drop(500, 450, .functions), .floating)
        XCTAssertEqual(drop(500, 250), .floating)
        XCTAssertEqual(drop(-1, 300), .floating)
        XCTAssertEqual(DockLayout.target(at: .zero, in: .zero, pane: .output), .floating)
    }

    func testLayoutPreservesPanelsAndActiveTabsAcrossEncoding() throws {
        var dock = DockLayout()
        dock.place(.view(.pseudo), at: .right)
        dock.place(.view(.hex), at: .floating)
        dock.place(.debug(.threads), at: .bottom)
        dock.place(.functions, at: .rightLower)
        dock.choose(.debug(.registers))
        let restored = try JSONDecoder().decode(DockLayout.self, from: JSONEncoder().encode(dock))
        XCTAssertEqual(restored, dock)
        XCTAssertEqual(restored.active(at: .right, among: [.view(.pseudo), .debug(.registers)]), .debug(.registers))
        XCTAssertEqual(restored.site(of: .view(.hex)), .floating)
    }

    func testLaunchParametersGroupQuotedSegmentsWithoutExpansion() throws {
        XCTAssertEqual(try ArgumentList.parse(" \t\n "), [])
        XCTAssertEqual(try ArgumentList.parse(#"--name="word count" a\ b 'two "quotes"' "" ''"#),
                       ["--name=word count", "a b", #"two "quotes""#, "", ""])
        XCTAssertEqual(try ArgumentList.parse(#"one' two'" three" "a\"b" 'a\b' $HOME *.txt"#),
                       ["one two three", #"a"b"#, #"a\b"#, "$HOME", "*.txt"])
        for incomplete in ["'unclosed", "\"unclosed", "dangling\\"] {
            XCTAssertThrowsError(try ArgumentList.parse(incomplete)) { error in
                XCTAssertTrue(error is ArgumentList.Problem)
            }
        }
    }

    func testLaunchParametersRoundTripExactArgumentBoundaries() throws {
        let arguments = ["", " ", "name's", "a\"b", "a\\", "two\nlines", "\t", "🔥 café", "-v", "", "'"]
        XCTAssertEqual(try ArgumentList.parse(ArgumentList.display(arguments)), arguments)
        XCTAssertEqual(ArgumentList.display([]), "")
    }

    @MainActor
    func testVisibleViewsIncludeDetachedTabsAndOnlyActiveDockedTabs() async {
        let model = Workspace()
        defer { model.closeFile() }
        model.tabs = [.disassembly, .pseudo, .hex, .imports]
        // Test the layout model directly so no native windows are created.
        model.dock.place(.view(.pseudo), at: .floating)
        model.dock.place(.view(.hex), at: .bottom)
        XCTAssertEqual(model.visibleViews, [.disassembly, .pseudo, .hex])
        model.focus(.imports)
        XCTAssertEqual(model.visibleViews, [.imports, .pseudo, .hex])
        model.dock.choose(.output)
        XCTAssertEqual(model.visibleViews, [.imports, .pseudo])
        model.showOutput = false
        XCTAssertEqual(model.visibleViews, [.imports, .pseudo, .hex])
    }

    @MainActor
    func testDockedViewsFollowSelectionsAndRecoverWhenUncovered() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let binary = FileManager.default.temporaryDirectory.appendingPathComponent("WordCount-\(UUID())")
        defer { try? FileManager.default.removeItem(at: binary) }
        let clang = Process()
        clang.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        clang.arguments = ["clang", "-O0", "-o", binary.path, root.appendingPathComponent("Examples/WordCount.c").path]
        try clang.run()
        clang.waitUntilExit()
        guard clang.terminationStatus == 0 else { return XCTFail("Unable to compile WordCount") }

        let model = Workspace()
        defer { model.closeFile() }
        let info = try await model.engine.open(binary)
        let helper = try XCTUnwrap(info.functions.first { $0.name.contains("analyze_text") })
        model.info = info
        model.binary = binary
        model.address = info.entry
        model.graphEnabled = false
        model.tabs = [.disassembly, .pseudo, .hex]
        model.dock.place(.view(.pseudo), at: .right)
        model.dock.place(.view(.hex), at: .bottom)

        func waitForViews() async throws {
            for _ in 0..<1000 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(model.loadingViews.isEmpty, "\(model.loadingViews)")
            XCTAssertTrue(model.viewErrors.isEmpty, "\(model.viewErrors)")
        }

        model.refresh()
        try await waitForViews()
        XCTAssertEqual(model.visibleViews, [.disassembly, .pseudo, .hex])
        let call = try XCTUnwrap(model.instructions.first { $0.target == helper.address })
        XCTAssertTrue(model.lineAddresses.values.contains(call.address))
        model.select(call.address, in: .pseudo)
        try await waitForViews()
        XCTAssertEqual(model.tab, .pseudo)
        XCTAssertEqual(model.mainTab, .disassembly)
        XCTAssertEqual(model.line(at: model.address), call)
        XCTAssertTrue(model.containsByte(call.address))

        model.select(helper.address, in: .hex)
        try await waitForViews()
        XCTAssertEqual(model.tab, .hex)
        XCTAssertEqual(model.line(at: model.address)?.address, helper.address)
        XCTAssertTrue(model.lineAddresses.values.contains(where: helper.contains))
        XCTAssertFalse(model.lineAddresses.values.contains(call.address))
        XCTAssertTrue(model.containsByte(helper.address))

        model.revealDebuggerPane(.registers)
        XCTAssertEqual(model.visibleViews, [.disassembly, .hex])
        model.select(call.address, in: .disassembly)
        try await waitForViews()
        model.setVisible(.debug(.registers), false)
        try await waitForViews()
        XCTAssertEqual(model.visibleViews, [.disassembly, .pseudo, .hex])
        XCTAssertTrue(model.lineAddresses.values.contains(call.address))
        XCTAssertEqual(model.address, call.address)
        model.setGraphMode(true)
        try await waitForViews()
        model.select(call.address + 1, in: .hex)
        try await waitForViews()
        XCTAssertTrue(model.usesGraph)
        XCTAssertEqual(model.address, call.address + 1)
        XCTAssertEqual(model.instructionAddress, call.address)
    }
}
