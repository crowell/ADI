import XCTest
@testable import ADI

final class DecompilerBackendTests: XCTestCase {
    func testDiscoveryIncludesRegisteredAndOlderPlugins() throws {
        let found = DecompilerBackend.discover(["pdc", "pd:c", "pdd", "pd:w", "pd:r", "a:sla.dec", "bad name"]) {
            switch $0 {
            case "pdq?": "Usage: pdq[?acojle] - r2dq"
            case "pdg?": "You need to install the plugin with r2pm -ci r2ghidra"
            default: ""
            }
        }
        XCTAssertEqual(found.count, 6)
        XCTAssertFalse(found.contains(.r2ghidra))
        for name in ["pdc", "pdd", "pdq", "pd:w", "pd:r", "a:sla.dec"] {
            XCTAssertTrue(found.contains(try XCTUnwrap(DecompilerBackend(command: name))))
        }
        for name in ["", "pdg;pdf", "pdd @ 0", "pdc\npdg", "pdq,foo=1", "!tool", "pdq?"] {
            XCTAssertNil(DecompilerBackend(command: name))
        }
    }

    func testRoutesUseOneBackendAndKeepAnnotations() throws {
        let pdq = try XCTUnwrap(DecompilerBackend(command: "pdq"))
        XCTAssertEqual(pdq.request("j", at: 12, canRoute: true), "pdcj @ 12 @e:cmd.pdc=pdq")
        XCTAssertEqual(pdq.request("", at: 12, canRoute: false), "pdq @ 12")
        XCTAssertEqual(DecompilerBackend.pdc.request("j", at: 12, canRoute: false), "pdcj @ 12")
        let pdd = try XCTUnwrap(DecompilerBackend(command: "pdd"))
        XCTAssertEqual(pdd.request("j", at: 12, canRoute: false), "pddA @ 12")
        let code = DecompiledFunction(source: "f() {\n  return;\n}", annotations: [
            ["type": "offset", "start": 8, "end": 14, "offset": "4096"]
        ])
        XCTAssertEqual(code.lineAddresses, [1: 4096])
    }

    func testUnavailablePluginFallsBackWithoutLosingChoice() throws {
        var info = BinaryInfo(format: "ELF", arch: "arm", bits: 64, entry: 0, functions: [],
                              sections: [], imports: [], exports: [], symbols: [], decompilers: [.r2ghidra, .pdc])
        let previous = DecompilerBackend.preferred
        defer { DecompilerBackend.preferred = previous }
        let plugin = try XCTUnwrap(DecompilerBackend(command: "pd:r"))
        DecompilerBackend.preferred = plugin
        XCTAssertEqual(DecompilerBackend.selected(for: info), .pdc)
        info.decompilers.insert(plugin)
        XCTAssertEqual(DecompilerBackend.selected(for: info), plugin)
        let choices = DecompilerBackend.choices(in: info)
        XCTAssertEqual(choices.first, .pdc)
        XCTAssertTrue(choices.contains(plugin))
        XCTAssertEqual(Set(choices).count, choices.count)
    }
}
