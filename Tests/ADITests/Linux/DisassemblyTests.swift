#if os(Linux) || os(Windows)
import Foundation
import XCTest
@testable import ADI

final class LinuxDisassemblyTests: XCTestCase {
    private let screen = CGSize(width: 830, height: 600)
    private let string = Instruction(address: 0x1000, bytes: "2100009021240091", opcode: "adrl x1, aHelp",
                                     type: "adrl", comment: "", target: 0x2000, stringLiteral: "--help")
    private let branch = Instruction(address: 0x1008, bytes: "02000014", opcode: "b 0x1010",
                                     type: "jmp", comment: "", target: 0x1010)
    private let load = Instruction(address: 0x1010, bytes: "280940b9", opcode: "ldr w8, [x9,#Stats.digits]",
                                   type: "load", comment: "", pointerMember: MemberKey(owner: "Stats", name: "digits"))

    private func document(graph: Bool, folded: Set<UInt64> = []) -> AssemblyDocument {
        let blocks = [BasicBlock(address: string.address, instructions: [string, branch], jump: load.address),
                      BasicBlock(address: load.address, instructions: [load])]
        return AssemblyDocument(.init(blocks: graph ? blocks : [], lines: graph ? [] : [string, branch, load],
                                      function: nil, graph: graph, arm: true, folded: folded))
    }

    private func hits(in view: AssemblyViewport, at address: UInt64) throws -> [AssemblyViewport.Hit] {
        let point = try XCTUnwrap(view.focus(address))
        return stride(from: 0, to: view.size.width, by: 1).compactMap { x in
            view.hit(CGPoint(x: x, y: point.y))
        }
    }

    func testSelectionAndFollowingUseTheDisplayedOperandsAtEachZoom() throws {
        for graph in [true, false] {
            let page = document(graph: graph)
            for zoom in [0.5, 1.0, 1.5] as [CGFloat] {
                let view = AssemblyViewport(page: page, size: screen, zoom: zoom)
                XCTAssertEqual(view.focus(0x1004), view.focus(string.address))
                let first = try hits(in: view, at: 0x1004)
                XCTAssertTrue(first.allSatisfy { $0.address == self.string.address })
                let words = Set(first.compactMap(\.token))
                XCTAssertTrue(words.contains(AssemblyToken(text: "X1")))
                XCTAssertTrue(words.contains(AssemblyToken(text: "aHelp", target: 0x2000)))
                XCTAssertTrue(words.contains(AssemblyToken(text: "\"--help\"", target: 0x2000)))
                let jump = try hits(in: view, at: branch.address)
                XCTAssertTrue(jump.contains { $0.token?.text == "loc_1010" && $0.target == self.load.address })
                let member = try hits(in: view, at: load.address)
                XCTAssertTrue(member.contains { $0.token?.text == "X9" && $0.token?.member == nil })
                XCTAssertTrue(member.contains { $0.token?.member == self.load.pointerMember })
            }
        }
    }

    func testPagingAnchorsTheVisibleInstructionIncludingHeadersAndLabels() throws {
        let lines = (0..<200).map { i in
            Instruction(address: UInt64(i * 4), bytes: "00000000", opcode: "nop", type: "nop", comment: "")
        }
        let function = FunctionInfo(address: 80, name: "neighbor", size: 60, signature: "int neighbor(void)")
        let frame = CGSize(width: 80, height: 140)
        func page(_ range: Range<Int>, zoom: CGFloat) -> AssemblyViewport {
            let document = AssemblyDocument(.init(blocks: [], lines: Array(lines[range]), function: nil,
                graph: false, arm: true, folded: [], functions: [function]))
            return AssemblyViewport(page: document, size: frame, zoom: zoom)
        }
        for zoom in [0.5, 1, 1.5] as [CGFloat] {
            let old = page(40..<140, zoom: zoom), wider = page(0..<100, zoom: zoom)
            let anchor = lines[60].address
            let y = try XCTUnwrap(old.focus(anchor)).y - 2
            let rect = CGRect(origin: CGPoint(x: 4, y: y), size: frame)
            let original = AssemblyScroll(view: old, rect: rect, generation: 1, address: lines[133].address)
            let shift = original.shift(to: wider, generation: 1)
            // Forty prepended instructions and the neighboring signature and name.
            XCTAssertEqual(shift, 42 * AssemblyDocument.height * zoom)
            XCTAssertEqual(original.shift(to: wider, generation: 2), 0, "Explicit navigation starts a new window")
            let after = AssemblyScroll(view: wider, rect: rect.offsetBy(dx: 0, dy: shift),
                generation: 1, address: original.address)
            XCTAssertEqual(wider.hit(CGPoint(x: 8, y: after.rect.minY + 2))?.address, anchor)
            XCTAssertEqual(after.shift(to: old, generation: 1), -shift)
            XCTAssertNil(after.focusChange(from: original))
            XCTAssertNil(original.focusChange(from: after), "Bringing the old selection back into memory must not seek")
            let labelY = try XCTUnwrap(wider.focus(function.address)).y - AssemblyDocument.height * zoom
            let hit = wider.hit(CGPoint(x: 8 * zoom, y: labelY))
            XCTAssertEqual(hit?.token, AssemblyToken(text: "neighbor", target: function.address))

            // An additional wheel tick may land during a page load.
            var measured = AssemblyScroll(view: wider, rect: rect.offsetBy(dx: 0, dy: 60),
                                          generation: 1, address: original.address)
            measured.rect.origin.y += shift
            XCTAssertEqual(measured.anchor.y * (wider.size.height - frame.height), y + 60 + shift, accuracy: 0.01)
            XCTAssertEqual(measured.anchor.x * (wider.size.width - frame.width), rect.minX, accuracy: 0.01)
        }
    }

    func testPrefetchFillsShortListingsButNeverPaginatesGraphs() {
        for graph in [true, false] {
            let view = AssemblyViewport(page: document(graph: graph), size: screen, zoom: 1)
            let scroll = AssemblyScroll(view: view, rect: CGRect(origin: .zero, size: screen),
                                        generation: 0, address: string.address)
            var requests = [ListingDirection]()
            scroll.prefetch { direction, count in
                XCTAssertEqual(count, 36)
                requests.append(direction)
            }
            XCTAssertEqual(requests, graph ? [] : [.earlier, .later])
        }
    }

    @MainActor
    func testMemberEditsRequireTheSelectedFieldInGraphAndListing() async throws {
        let model = LinuxWorkspace()
        defer { model.close() }
        let function = FunctionInfo(address: load.address, name: "count", size: 8, signature: "")
        model.info = BinaryInfo(format: "ELF", arch: "arm", bits: 64, entry: load.address,
                                functions: [function], sections: [], imports: [], exports: [],
                                symbols: [], decompilers: [.r2ghidra])
        let key = try XCTUnwrap(load.pointerMember)
        let stack = Instruction(address: load.address + 4, bytes: "e82b40b9", opcode: "ldr w8, [stats.digits]",
                                type: "load", comment: "", stackVariableNames: ["stats", "digits"],
                                stackMember: StackMember(variable: "stats", key: key))
        for graph in [true, false] {
            model.graph = graph
            model.instructions = graph ? [] : [load, stack]
            model.blocks = graph ? [BasicBlock(address: load.address, instructions: [load, stack])] : []
            let page = AssemblyDocument(.init(blocks: model.blocks, lines: model.instructions,
                function: function, graph: graph, arm: true, folded: []))
            let view = AssemblyViewport(page: page, size: screen, zoom: 1)
            for row in [load, stack] {
                let hit = try XCTUnwrap(hits(in: view, at: row.address).first { $0.token?.member == key })
                model.select(hit.address, hit.token, in: .disassembly)
                XCTAssertEqual(model.selectedTypeField, key)
                model.rename()
                guard case .field(let field) = model.edit else { return XCTFail("Expected a field rename") }
                XCTAssertEqual(field, key)
                XCTAssertEqual(model.text, key.name)
                model.dismiss()
            }
            let base = try XCTUnwrap(hits(in: view, at: stack.address).first { $0.token?.text == "stats" })
            model.select(base.address, base.token, in: .disassembly)
            XCTAssertNil(model.selectedTypeField)
            model.rename()
            guard case .stack("stats") = model.edit else { return XCTFail("Expected a stack rename") }
            model.dismiss()

            let stale = MemberKey(owner: "Other", name: key.name)
            model.select(stack.address, AssemblyToken(text: key.name, member: stale), in: .disassembly)
            model.rename()
            model.setType()
            XCTAssertNil(model.edit)
            XCTAssertNil(model.searchTask, "A stale field must not redirect Y to a same-named stack slot")
        }
    }

    func testFoldedNodeKeepsHeaderAndRouteButHidesInstructions() throws {
        let page = document(graph: true, folded: [string.address])
        let view = AssemblyViewport(page: page, size: screen, zoom: 1.25)
        XCTAssertNil(view.focus(branch.address))
        XCTAssertNotNil(view.focus(load.address))
        XCTAssertEqual(page.edges.count, 1)
        let box = page.boxes[0]
        let point = CGPoint(x: box.midX * view.zoom + view.offset.x, y: box.midY * view.zoom + view.offset.y)
        let header = try XCTUnwrap(view.hit(point))
        XCTAssertTrue(header.header)
        XCTAssertEqual(header.address, string.address)
        XCTAssertNil(view.hit(.zero))
    }
}
#endif
