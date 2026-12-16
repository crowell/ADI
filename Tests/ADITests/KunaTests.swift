import Foundation
import XCTest
@testable import ADI

final class KunaTests: XCTestCase {
    func testKunaPrototypeArgumentsAndAddressBinding() throws {
        let empty = try FunctionDeclaration("void sym._done();")
        XCTAssertEqual(empty.kunaAssertion(at: 0xabcd).lowercased(), "prototype 0xabcd void adi_fn(void)")
        let variadic = try FunctionDeclaration("int sym.imp.printf(const char *format, ...);")
        let directive = variadic.kunaAssertion(at: 4096)
        XCTAssertEqual(directive, "prototype 0x1000 int adi_fn(const char * format, ...)")
        let edit = KunaEdit(identity: .parameter(0), original: "format", name: "message")
        let prefill = try FunctionDeclaration(variadic.kunaSource(named: "_printf", edits: [edit]))
        XCTAssertEqual(prefill.name, "_printf")
        XCTAssertEqual(prefill.arguments, ["const char * message", "..."])
    }

    func testBackendFallbackDoesNotReplacePreference() {
        var info = BinaryInfo(format: "ELF", arch: "x86_64", bits: 64, entry: 0, functions: [],
                              sections: [], imports: [], exports: [], symbols: [], decompilers: [])
        let previous = DecompilerBackend.preferred
        defer { DecompilerBackend.preferred = previous }
        DecompilerBackend.preferred = .r2ghidra
        XCTAssertEqual(DecompilerBackend.selected(for: info), .r2ghidra)
        info.decompilers.insert(.kuna)
        XCTAssertEqual(DecompilerBackend.selected(for: info), .kuna)
        info.decompilers.insert(.r2ghidra)
        XCTAssertEqual(DecompilerBackend.selected(for: info), .r2ghidra)
        DecompilerBackend.preferred = .kuna
        info.decompilers.remove(.kuna)
        XCTAssertEqual(DecompilerBackend.selected(for: info), .r2ghidra)
        info.decompilers.insert(.kuna)
        XCTAssertEqual(DecompilerBackend.selected(for: info), .kuna)
    }

    func testTokensKeepCallDestinationsSeparateFromLineAndVariableAddresses() throws {
        let data = Data(#"""
        {"functions":[{"address":4096,"code":"int f(int a)\n{\n  /* 🔥 */ a = inc(a);\n}",
          "line_mappings":[{"line_number":3,"addresses":[4100,4104,4108]}],
          "tokens":[
            {"kind":"type","text":"int "},{"kind":"function","text":"f","function":4096,"decl":"function"},
            {"kind":"type","text":"(int "},{"kind":"parameter","text":"a","decl":"param"},
            {"kind":"punctuation","text":")\n{\n  /* 🔥 */ "},
            {"kind":"parameter","text":"a","address":4108},{"kind":"operator","text":" = "},
            {"kind":"function","text":"inc","function":8192,"address":4104},
            {"kind":"punctuation","text":"("},{"kind":"parameter","text":"a","address":4100},
            {"kind":"punctuation","text":");\n}"}
          ]}]}
        """#.utf8)
        let code = try KunaOutput.decode(data, at: 4096, names: [8192: "increment"])
        XCTAssertEqual(code.code, "int f(int a)\n{\n  /* 🔥 */ a = increment(a);\n}")
        XCTAssertEqual(code.lineAddresses, [0: 4096, 2: 4100])
        XCTAssertEqual(code.functionReferences[0]?.first?.access, .declaration)
        XCTAssertEqual(code.functionReferences[2]?.first?.address, 8192)
        XCTAssertEqual(code.kunaFunctions(including: 4096), [4096, 8192])
        let uses = try XCTUnwrap(code.references["a"])
        XCTAssertEqual(uses.map(\.access), [.declaration, .write, .read])
        XCTAssertEqual(uses.map(\.address), [4096, 4108, 4100])
        let lines = code.code.components(separatedBy: "\n")
        for reference in uses + code.functionReferences.values.joined() {
            XCTAssertNotNil(reference.range(in: lines[reference.line]))
        }
    }

    func testRejectsWrongFunctionAndFallsBackToMappedTextForStaleTokens() throws {
        let data = Data(#"""
        {"functions":[{"address":1,"code":"f()\n{}","line_mappings":[{"line_number":2,"addresses":[3]}],
          "tokens":[{"kind":"function","text":"g","function":2}]}]}
        """#.utf8)
        XCTAssertThrowsError(try KunaOutput.decode(data, at: 2))
        let code = try KunaOutput.decode(data, at: 1)
        XCTAssertEqual(code.code, "f()\n{}")
        XCTAssertEqual(code.lineAddresses[1], 3)
        XCTAssertTrue(code.functionReferences.isEmpty)
        for failure in [#"{"error":"unsupported input","functions":[]}"#,
                        #"{"functions":[{"address":1,"error":"unsupported input","code":null}]}"#] {
            XCTAssertThrowsError(try KunaOutput.decode(Data(failure.utf8), at: 1, status: 1)) {
                XCTAssertTrue($0.localizedDescription.contains("unsupported input"))
            }
        }
        XCTAssertThrowsError(try KunaOutput.decode(Data(), at: 1))
    }

    func testStackAndTemporaryEditsRequireMatchingDeclarations() throws {
        let json = #"""
        {"functions":[{"address":1,"code":"int slot; int v; v = slot;",
          "variables":[{"stack_offset":-24,"type":"int"}],
          "tokens":[
            {"kind":"type","text":"int","decl":"local"},{"kind":"space","text":" "},
            {"kind":"variable","text":"slot","decl":"local","variable":0},
            {"kind":"punctuation","text":"; "},{"kind":"type","text":"int","decl":"local"},
            {"kind":"space","text":" "},{"kind":"variable","text":"v","decl":"local"},
            {"kind":"punctuation","text":"; "},{"kind":"variable","text":"v"},
            {"kind":"operator","text":" = "},{"kind":"variable","text":"slot"},
            {"kind":"punctuation","text":";"}]}]}
        """#
        let raw = try KunaOutput.decode(Data(json.utf8), at: 1)
        let temporary = try XCTUnwrap(raw.kunaTargets.last?.kuna)
        let edits = [KunaEdit(identity: .stack(-24), original: "slot", name: "count"),
                     KunaEdit(identity: temporary, original: "v", name: "result", type: "long")]
        let changed = json.replacingOccurrences(of: "int v", with: "long v")
            .replacingOccurrences(of: #""; "},{"kind":"type","text":"int""#,
                                  with: #""; "},{"kind":"type","text":"long""#)
        let output = try raw.renderingKunaEdits(edits) { assertions, dependencies, targets in
            XCTAssertEqual(assertions, ["type v long"])
            XCTAssertTrue(dependencies.isEmpty)
            return try KunaOutput.decode(Data(changed.utf8), at: 1, inferredTargets: targets)
        }
        XCTAssertEqual(output.code, "int count; long result; result = count;")
        XCTAssertEqual(output.references["result"]?.map(\.access), [.declaration, .write])
        let other = try KunaOutput.decode(Data(changed.utf8), at: 1)
        XCTAssertThrowsError(try other.renderingKunaEdits(edits) { _, _, _ in
            XCTFail("A temporary with stale output should not receive type directives")
            return other
        })
        for name in ["v", "int", "a;b"] {
            let bad = KunaEdit(identity: .stack(-24), original: "slot", name: name)
            XCTAssertThrowsError(try raw.renderingKunaEdits([bad]) { _, _, _ in raw })
        }
    }

    func testKunaRequiresConfirmationForAllTypes() {
        for reply in [#"[]"#, #"[{"status":"rejected","detail":"incompatible type"}]"#] {
            let json = #"{"functions":[{"address":1,"code":"int a;"}],"assertions":\#(reply)}"#
            XCTAssertThrowsError(try KunaOutput.decode(Data(json.utf8), at: 1, assertionCount: 1)) {
                XCTAssertTrue($0 is TypeIssue)
            }
        }
    }

    func testExplicitPathMustBeAnExecutable() throws {
        let runner = URL(fileURLWithPath: CommandLine.arguments[0])
        #if os(Windows)
        // Windows executable discovery expects an .exe, but XCTest runs a .xctest.
        let files = FileManager.default
        let executable = files.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".exe")
        try files.copyItem(at: runner, to: executable)
        defer { try? files.removeItem(at: executable) }
        let path = executable.path
        #else
        let path = runner.path
        #endif
        XCTAssertEqual(KunaJob.locate(in: ["ADI_KUNA": path])?.path, path)
        XCTAssertNil(KunaJob.locate(in: ["ADI_KUNA": "."]))
        XCTAssertNil(KunaJob.locate(in: ["ADI_KUNA": "./kuna"]))
        XCTAssertNil(KunaJob.locate(in: ["ADI_KUNA": FileManager.default.temporaryDirectory.path]))
    }

    func testWordCountWithBothBackends() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["ADI_KUNA"] != nil, let path = environment["ADI_SAMPLE"] else {
            throw XCTSkip("Set ADI_KUNA and ADI_SAMPLE to test both decompilers on WordCount.")
        }
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(URL(fileURLWithPath: path))
        XCTAssertTrue(info.decompilers.isSuperset(of: [.r2ghidra, .kuna]))
        let first = try await engine.decompile(at: info.entry)
        let kuna = try await engine.decompile(at: info.entry, using: .kuna)
        XCTAssertTrue(kuna.code.contains("--help"))
        XCTAssertFalse(kuna.references.isEmpty)
        XCTAssertGreaterThan(kuna.lineAddresses.count, 1)
        let call = try XCTUnwrap(kuna.functionReferences.values.joined().first {
            $0.access == .read && info.functionTarget($0)?.name.contains("analyze_text") == true
        })
        let again = try await engine.decompile(at: info.entry, using: .r2ghidra)
        XCTAssertEqual(first.code, again.code)
        XCTAssertNotEqual(first.code, kuna.code)
        let target = try XCTUnwrap(call.address)
        try await engine.rename(at: target, to: "my_analysis")
        let caller = try await engine.decompile(at: info.entry, using: .kuna)
        let callee = try await engine.decompile(at: target, using: .kuna)
        XCTAssertTrue(caller.code.contains("my_analysis("))
        XCTAssertTrue(callee.code.contains("my_analysis("))
        #if os(macOS) && arch(arm64)
        let stack = try XCTUnwrap(caller.kunaTargets.first { if case .stack = $0.storage { true } else { false } })
        let rename = try await engine.renameKunaVariable(at: info.entry, from: stack.name, to: "exitStatus")
        let renamed = try XCTUnwrap(rename.code.kunaTargets.first { $0.name == "exitStatus" })
        let typed = try await engine.setKunaType("uint32_t", on: renamed, at: info.entry)
        XCTAssertTrue(typed.code.code.contains("uint32_t exitStatus;"), typed.code.code)
        XCTAssertGreaterThan(typed.code.references["exitStatus"]?.count ?? 0, 1)
        let ghidra = try await engine.decompile(at: info.entry, using: .r2ghidra)
        XCTAssertFalse(ghidra.code.contains("exitStatus"))
        #endif
    }
}
