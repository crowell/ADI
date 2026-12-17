import Foundation
import XCTest
@testable import ADI

final class ListingPageTests: XCTestCase {
    private func end(_ line: Instruction) -> UInt64 {
        line.address + UInt64(line.bytes.utf8.count / 2)
    }

    private func checkContiguous(_ lines: [Instruction]) {
        XCTAssertFalse(lines.isEmpty)
        XCTAssertTrue(zip(lines, lines.dropFirst()).allSatisfy { end($0) == $1.address && $0.address < $1.address })
    }

    func testNoReadsPastTheMappingOrWrappingThroughZero() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 0, count: 128).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = R2Engine()
        defer { engine.close(waitForExit: true) }
        var info = try await engine.open(file)
        info.mappings = [0...31, 48...95, UInt64.max - 7...UInt64.max]
        for address: UInt64 in [0, 48, .max - 7] {
            let edge = Instruction(address: address, bytes: "00000000", opcode: "", type: "", comment: "")
            let previous = try await engine.listingPage(from: edge, direction: .earlier, info: info, combineAddresses: true)
            XCTAssertTrue(previous.isEmpty)
        }
        for address: UInt64 in [28, 92, .max - 3] {
            let edge = Instruction(address: address, bytes: "00000000", opcode: "", type: "", comment: "")
            let next = try await engine.listingPage(from: edge, direction: .later, info: info, combineAddresses: true)
            XCTAssertTrue(next.isEmpty)
        }
    }

    #if os(macOS)
    private func compile(_ arguments: [String]) throws -> URL {
        let binary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let clang = Process()
        clang.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        clang.arguments = ["clang"] + arguments + ["-o", binary.path]
        try clang.run()
        clang.waitUntilExit()
        XCTAssertEqual(clang.terminationStatus, 0)
        addTeardownBlock { try FileManager.default.removeItem(at: binary) }
        return binary
    }

    func testVariableWidthPagesAcrossLargeFunctionInBothDirections() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".s")
        defer { try? FileManager.default.removeItem(at: source) }
        // Repeat three differently sized instructions (3, 4, 1) beyond the
        // 4096-instruction initial listing limit. Only analyze this object.
        try """
        .text
        .globl _main
        _main:
        .rept 1500
            movq %rsp, %rbp
            leaq 1(%rbp), %rbp
            nop
        .endr
            ret

        """.write(to: source, atomically: true, encoding: .utf8)
        let binary = try compile(["-arch", "x86_64", "-c", source.path])
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        let section = try XCTUnwrap(info.sections.first { $0.name.hasSuffix("__text") })
        let center = section.address + 6_000
        var lines = try await engine.listing(at: center, info: info)
        for direction in [ListingDirection.earlier, .later] {
            for _ in 0..<32 {
                let edge = try XCTUnwrap(direction == .earlier ? lines.first : lines.last)
                let page = try await engine.listingPage(from: edge, direction: direction, info: info, combineAddresses: true)
                if page.isEmpty { break }
                XCTAssertLessThanOrEqual(page.count, 256)
                lines = direction == .earlier ? page + lines : lines + page
            }
        }
        checkContiguous(lines)
        XCTAssertEqual(lines.first?.address, section.address)
        XCTAssertEqual(lines.count, 4_501)
        XCTAssertEqual(end(try XCTUnwrap(lines.last)), section.address + section.size)
    }

    func testWordCountPagesKeepFramesAndAddressPairsAcrossFunctions() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let binary = try compile(["-arch", "arm64", "-O0", root.appendingPathComponent("Examples/WordCount.c").path])
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        let section = try XCTUnwrap(info.section(at: info.entry))
        let initial = try await engine.listing(at: info.entry, combineAddresses: true, info: info)
        let helper = try XCTUnwrap(info.functions.first { $0.name.hasSuffix("analyze_text") })
        let own = try await engine.listing(at: helper.address)
        let frame = try XCTUnwrap(own.first { $0.address == helper.address }?.stackVariableNames)
        XCTAssertFalse(frame.isEmpty)
        XCTAssertEqual(initial.first { $0.address == helper.address }?.stackVariableNames, frame)

        let last = try XCTUnwrap(initial.last)
        let later = try await engine.listingPage(from: last, direction: .later, info: info, combineAddresses: true)
        checkContiguous(initial + later)
        let anchor = try XCTUnwrap(later.last)
        let earlier = try await engine.listingPage(from: anchor, direction: .earlier, info: info, combineAddresses: true)
        checkContiguous(earlier + [anchor])
        XCTAssertTrue(earlier.allSatisfy { section.contains($0.address) })
        // Put a backwards page boundary between ADRP and ADD.
        let pair = try XCTUnwrap(initial.first { $0.secondAddress != nil })
        let start = try XCTUnwrap((initial + later).first { $0.address == pair.address + 4 + 192 * 4 })
        let before = try await engine.listingPage(from: start, direction: .earlier, info: info, combineAddresses: true)
        XCTAssertEqual(before.first?.address, pair.address)
        XCTAssertEqual(before.first?.secondAddress, pair.secondAddress)
        let after = try await engine.listingPage(from: pair, direction: .later, info: info, combineAddresses: true)
        XCTAssertEqual(after.first?.address, pair.address + 8)
        XCTAssertEqual(after.first { $0.address == helper.address }?.stackVariableNames, frame)
    }
    #endif
}
