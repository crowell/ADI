import XCTest
@testable import ADI

private func rows(_ numbers: Range<Int>) -> [Instruction] {
    numbers.map { i in
        Instruction(address: 0x1000 + UInt64(4 * i), bytes: "01020304", opcode: "mov x0, x1",
                    type: "mov", comment: "instruction \(i)", target: nil)
    }
}

final class ListingScrollTests: XCTestCase {
    @MainActor
    func testScrollIsBoundedAndKeepsTheOffscreenSelection() async throws {
        let pager = ListingPager()
        pager.reset(rows(0..<192))
        let generation = pager.generation
        let selection = try XCTUnwrap(pager.lines.first)
        for i in 1...8 {
            pager.extend(rows((192*i)..<(192*(i+1))), from: try XCTUnwrap(pager.lines.last),
                         direction: .later, selection: selection.address)
        }
        XCTAssertEqual(pager.lines, rows(960..<1728))
        XCTAssertEqual(pager.line(at: selection.address + 1), selection)
        let stale = try XCTUnwrap(pager.lines.first)
        for i in (0..<5).reversed() {
            pager.extend(rows((192*i)..<(192*(i+1))), from: try XCTUnwrap(pager.lines.first),
                         direction: .earlier, selection: selection.address)
        }
        pager.extend(rows(768..<960), from: stale, direction: .earlier, selection: selection.address)
        XCTAssertEqual(pager.generation, generation)
        XCTAssertEqual(pager.lines, rows(0..<768))
        pager.reset()
        XCTAssertNil(pager.line(at: selection.address))
        XCTAssertNotEqual(pager.generation, generation)
    }
}

#if os(macOS)
import SwiftUI

extension ListingScrollTests {
    @MainActor
    private func findScroll(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews { if let scroll = findScroll(child) { return scroll } }
        return nil
    }

    @MainActor
    func testLinearViewportLoadsBothWaysWithoutMovingTheVisibleInstruction() async throws {
        _ = NSApplication.shared
        var requests = [ListingDirection]()
        let functions = stride(from: 0, to: 640, by: 32).map { i in
            FunctionInfo(address: 0x1000 + UInt64(4 * i), name: "fn_\(i)", size: 128, signature: "int fn_\(i)(void);")
        }
        let info = BinaryInfo(format: "Mach-O", arch: "arm64", bits: 64, entry: 0x1000, functions: functions,
                              sections: [], imports: [], exports: [], symbols: [], decompilers: [])
        func listing(_ range: Range<Int>) -> ListingView {
            let lines = rows(range)
            return ListingView(instructions: lines, functions: info.functions(in: lines), generation: 1,
                               requestPage: { direction, _ in requests.append(direction) }, section: "__text", arm: true,
                               selection: 0x1000 + 240 * 4, fontSize: 12, showBytes: true, search: "",
                               selectedOperand: nil, selectOperand: { _, _ in XCTFail("Scroll changed selection") },
                               follow: { _ in XCTFail() }, action: { _, _ in XCTFail() }, jump: { _ in XCTFail() })
        }
        let host = NSHostingView(rootView: listing(160..<320))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 380, height: 180),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            host.layoutSubtreeIfNeeded()
        }
        try await settle()
        let scroll = try XCTUnwrap(findScroll(host))
        let view = try XCTUnwrap(scroll.documentView as? NSTextView)
        let height = CodeStyle(fontSize: 12, dark: false).lineHeight
        func position(of label: String) throws -> CGFloat {
            let i = try XCTUnwrap(view.string.components(separatedBy: "\n").firstIndex { $0.contains(label) })
            return CGFloat(i) * height - view.visibleRect.minY
        }
        XCTAssertTrue(view.string.contains("fn_160:"))
        XCTAssertTrue(view.string.contains("fn_288:"))
        requests.removeAll()
        view.scroll(NSPoint(x: 36, y: 2 * height + 3))
        try await settle()
        XCTAssertTrue(requests.contains(.earlier))
        let top = try position(of: "instruction 160")
        let token = (view.string as NSString).range(of: "instruction 160")
        view.setSelectedRange(token)
        host.rootView = listing(0..<320)
        try await settle()
        XCTAssertTrue(view.string.contains("fn_0:"))
        XCTAssertEqual(try position(of: "instruction 160"), top, accuracy: 1)
        XCTAssertEqual(view.visibleRect.minX, 36, accuracy: 1)
        XCTAssertLessThan(view.bounds.width, 1500)
        XCTAssertEqual((view.string as NSString).substring(with: view.selectedRange()), "instruction 160")

        requests.removeAll()
        view.scroll(NSPoint(x: 36, y: view.bounds.height - view.visibleRect.height - 3))
        try await settle()
        XCTAssertTrue(requests.contains(.later))
        let end = try position(of: "instruction 319")
        host.rootView = listing(256..<512)
        try await settle()
        XCTAssertEqual(try position(of: "instruction 319"), end, accuracy: 1)
        XCTAssertTrue(view.string.contains("fn_480:"))
        XCTAssertFalse(view.string.contains("fn_160:"))
    }

    @MainActor
    func testInspectorScrollsAcrossFunctionsWithoutSeeking() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("test.s")
        let binary = folder.appendingPathComponent("test.o")
        let assembly = (0..<72).map { ".globl _fn\($0)\n_fn\($0):\n.rept 19\nnop\n.endr\nret\n" }
        try (".text\n" + assembly.joined()).write(to: source, atomically: true, encoding: .utf8)
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = ["clang", "-arch", "arm64", "-c", source.path, "-o", binary.path]
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0)

        let model = Workspace()
        defer { model.closeFile() }
        let info = try await model.engine.open(binary)
        let start = try XCTUnwrap(info.functions.first { $0.name.hasSuffix("_fn36") })
        model.binary = binary
        model.info = info
        model.graphEnabled = false
        model.address = start.address
        model.refresh()
        let host = NSHostingView(rootView: AnalysisInspector(model: model, view: .disassembly))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 560, height: 220),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<300 {
                host.layoutSubtreeIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw TypeIssue("Timed out waiting for the disassembly to update. \(model.viewErrors) \(model.logs)")
        }
        try await wait { !model.loading && findScroll(host)?.documentView is NSTextView }
        let view = try XCTUnwrap(findScroll(host)?.documentView as? NSTextView)
        let generation = model.listingPager.generation
        let operand = AssemblyToken(text: "X0")
        model.selectedOperand = operand
        // r2 versions differ in which symbols they analyze near offset zero
        // in relocatable objects. Check the section bounds and actual headers.
        let section = try XCTUnwrap(info.section(at: start.address))
        let first = try XCTUnwrap(info.functions.first { section.contains($0.address) })
        let last = try XCTUnwrap(info.functions.last { section.contains($0.address) })
        for (direction, function) in [(ListingDirection.later, last), (.earlier, first)] {
            let boundary = direction == .earlier ? section.address : section.address + section.size - 4
            let target = ":" + boundary.padded(32) + " "
            for _ in 0..<12 {
                if view.string.contains(target) { break }
                let old = view.string
                let end = view.bounds.height - view.visibleRect.height
                view.scroll(NSPoint(x: 0, y: direction == .later ? end : 0))
                try await wait { view.string != old }
            }
            XCTAssertTrue(view.string.contains(target))
            XCTAssertTrue(view.string.contains(function.displayName + ":"))
            XCTAssertEqual(model.address, start.address)
            XCTAssertEqual(model.selectedOperand, operand)
            XCTAssertEqual(model.listingPager.generation, generation)
            XCTAssertTrue(model.history.previous.isEmpty)
        }
        model.select(first.address, in: .disassembly)
        XCTAssertFalse(model.loading)
        XCTAssertEqual(model.listingPager.generation, generation)
        XCTAssertEqual(model.function, first)
    }
}
#endif
