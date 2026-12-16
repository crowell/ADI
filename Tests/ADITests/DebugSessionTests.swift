import Foundation
import XCTest
@testable import ADI

final class DebugSessionTests: XCTestCase {
    func testFramingHandlesPartialUTF8AndMultipleMessages() throws {
        var reader = DAPReader()
        let body = Data(#"{"event":"output","body":{"output":"🧩"}}"#.utf8)
        let wire = Data("Content-Length: \(body.count)\r\n\r\n".utf8) + body
        XCTAssertTrue(try reader.append(wire.prefix(7)).isEmpty)
        XCTAssertTrue(try reader.append(wire.dropFirst(7).dropLast(5)).isEmpty)
        let result = try reader.append(wire.suffix(5) + wire)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.first?["event"] as? String, "output")
        XCTAssertThrowsError(try reader.append(Data("Content-Length: -4\r\n\r\n".utf8)))
    }

    @MainActor
    func testBreakpointStateAcrossSessions() async {
        let debugger = DebugSession()
        debugger.breakpoints = [0x1000, 0x1010]
        debugger.toggleBreakpoint(0x1010)
        XCTAssertEqual(debugger.breakpoints, [0x1000])
        XCTAssertFalse(debugger.active)
        debugger.reset()
        XCTAssertEqual(debugger.phase, .idle)
        XCTAssertTrue(debugger.breakpoints.isEmpty)
        XCTAssertNil(debugger.staticAddress(for: 0x1000))
    }

    /// Only this opt-in integration test executes code, compiled here from the sample.
    @MainActor
    func testLocalLLDB() async throws {
        guard ProcessInfo.processInfo.environment["ADI_TEST_DEBUGGER"] == "1" else {
            throw XCTSkip("Set ADI_TEST_DEBUGGER=1 to launch the sample under LLDB.")
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let program = directory.appendingPathComponent("Word Count")
        let clang = Process()
        #if os(Linux)
        clang.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        #else
        clang.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        #endif
        clang.arguments = ["clang", "-g", "-O0", "-o", program.path, root.appendingPathComponent("Examples/WordCount.c").path]
        try clang.run()
        clang.waitUntilExit()
        XCTAssertEqual(clang.terminationStatus, 0)

        let engine = R2Engine()
        let debugger = DebugSession()
        defer { debugger.reset(); engine.close() }
        let info = try await engine.open(program)
        let helper = try XCTUnwrap(info.functions.first { $0.name.contains("analyze_text") })
        let listing = try await engine.listing(at: info.entry)
        var output = [String]()
        debugger.onOutput = { output.append($0) }
        func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<1200 {
                if condition() { return }
                if debugger.phase == .failed { break }
                try await Task.sleep(for: .milliseconds(15))
            }
            throw DebugError("Unexpected state \(debugger.phase): \(debugger.reason). \(output)")
        }

        debugger.breakpoints = [helper.address]
        debugger.launch(program, info: info, arguments: ["count 123"])
        try await wait { debugger.phase == .paused }
        XCTAssertEqual(debugger.pc, info.entry)
        XCTAssertEqual(debugger.verifiedBreakpoints, [helper.address])
        XCTAssertEqual(debugger.runtimeAddress(for: info.entry), debugger.runtimePC)
        XCTAssertEqual(debugger.staticAddress(for: try XCTUnwrap(debugger.runtimePC)), info.entry)
        XCTAssertNotNil(debugger.processID)
        XCTAssertFalse(debugger.threads.isEmpty)
        XCTAssertTrue(debugger.frames.first?.name.contains("main") == true)
        XCTAssertFalse(debugger.registers.isEmpty)
        XCTAssertTrue(debugger.locals.contains { $0.name == "argc" })

        debugger.stepInto()
        try await wait { debugger.phase == .paused }
        let next = try XCTUnwrap(listing.first { $0.address > info.entry })
        XCTAssertEqual(debugger.pc, next.address)
        debugger.stepOver()
        try await wait { debugger.phase == .paused }
        XCTAssertNotEqual(debugger.pc, next.address)
        debugger.resume()
        try await wait { debugger.phase == .paused }
        XCTAssertEqual(debugger.pc, helper.address)
        let caller = try XCTUnwrap(debugger.frames.dropFirst().first)
        debugger.selectFrame(caller.id)
        try await wait { debugger.selectedFrame == caller.id }
        XCTAssertEqual(debugger.pc, caller.address)
        let first = try XCTUnwrap(debugger.frames.first)
        debugger.selectFrame(first.id)
        try await wait { debugger.selectedFrame == first.id }
        debugger.toggleBreakpoint(helper.address)
        try await wait { debugger.verifiedBreakpoints.isEmpty }
        debugger.stepOut()
        try await wait { debugger.phase == .paused }
        XCTAssertTrue(debugger.frames.first?.name.contains("main") == true)
        debugger.resume()
        try await wait { debugger.phase == .exited }
        XCTAssertTrue(output.joined().contains("2 words"), "\(output)")

        debugger.launch(program, info: info)
        try await wait { debugger.phase == .paused }
        if info.arch == "arm64" {
            let folded = try await engine.listing(at: info.entry, combineAddresses: true)
            let macro = try XCTUnwrap(folded.first { $0.stringLiteral == "Hello from radare2" })
            let second = try XCTUnwrap(macro.secondAddress)
            debugger.runTo(macro.address)
            try await wait { debugger.phase == .paused }
            XCTAssertEqual(debugger.pc, macro.address)
            debugger.stepInto()
            try await wait { debugger.phase == .paused }
            XCTAssertEqual(debugger.pc, second)
            debugger.stepInto()
            try await wait { debugger.phase == .paused }
            XCTAssertEqual(debugger.pc, macro.address + 8)
        }
        debugger.runTo(helper.address)
        try await wait { debugger.phase == .paused }
        XCTAssertEqual(debugger.pc, helper.address)
        XCTAssertEqual(debugger.reason, "Run to cursor")
        XCTAssertTrue(debugger.breakpoints.isEmpty)
        XCTAssertTrue(debugger.verifiedBreakpoints.isEmpty)
        debugger.stop()
        try await wait { debugger.phase == .exited }
        XCTAssertNil(debugger.processID)
        XCTAssertFalse(debugger.active)
    }
}
