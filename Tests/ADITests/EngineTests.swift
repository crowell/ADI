import Foundation
import XCTest
@testable import ADI

final class EngineTests: XCTestCase {
    /// Compile a known local fixture, then analyze it without executing it.
    func compileSample(source: URL? = nil, optimized: Bool = false) throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let binary = FileManager.default.temporaryDirectory.appendingPathComponent("Word Count - \(UUID())")
        let clang = Process()
        clang.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        let input = source ?? root.appendingPathComponent("Examples/WordCount.c")
        clang.arguments = ["clang", optimized ? "-O2" : "-O0", "-o", binary.path, input.path]
        try clang.run()
        clang.waitUntilExit()
        XCTAssertEqual(clang.terminationStatus, 0)
        addTeardownBlock { try FileManager.default.removeItem(at: binary) }
        return binary
    }

    @MainActor
    func testKunaLocalAndArgumentMemberXrefsAcrossFunctions() async throws {
        guard ProcessInfo.processInfo.environment["ADI_KUNA"] != nil else {
            throw XCTSkip("Set ADI_KUNA to test Kuna edits across functions.")
        }
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).c")
        defer { try? FileManager.default.removeItem(at: source) }
        try """
        typedef struct { unsigned words, letters, digitCount; } Stats;
        unsigned read_count(Stats *s) { return s->digitCount; }
        void write_count(Stats *s, unsigned n) { s->digitCount = n; }
        Stats *get_stats(Stats *s) { return s + 1; }
        unsigned via_local(Stats *s) {
            Stats *a = get_stats(s);
            a->digitCount++;
            return read_count(a);
        }
        int main(void) { Stats x[2] = {0}; write_count(x, 2); return via_local(x); }
        """.write(to: source, atomically: true, encoding: .utf8)
        let binary = try compileSample(source: source)
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        let functions = try ["read_count", "write_count", "via_local"].map { suffix in
            try XCTUnwrap(info.functions.first { $0.name.hasSuffix(suffix) })
        }
        let definition = "struct WordStats { unsigned int words; unsigned int letters; unsigned int digitCount; };"
        try await engine.setLocalTypes([definition])
        var database = try Database(binary: binary)
        database.typeEdits = TypeEdits(declarations: [definition])
        for (index, function) in functions.enumerated() {
            let address = function.address
            let targets = try await engine.kunaTargets(at: address)
            let target = try XCTUnwrap(targets.first {
                index == 2 ? $0.storage == .temporary : $0.kuna == .parameter(0)
            })
            let typed = try await engine.setKunaType("WordStats *", on: target, at: address)
            let alias = index == 2 ? "localStats" : "stats"
            let update = try await engine.renameKunaVariable(at: address, from: typed.name, to: alias)
            XCTAssertTrue(update.code.code.contains("\(alias)->digitCount"), update.code.code)
            database.setKunaEdits(update.edits, at: address)
        }
        // One reader uses a parameter override, the writer a saved prototype
        // and via_local a recovered temporary. All three share the same type.
        let writer = functions[1]
        let signature = try await engine.updatePrototype("void \(writer.displayName)(WordStats *stats, unsigned int value);",
            at: writer.address, using: .kuna)
        database.typeEdits?.signatures[writer.address] = signature.source
        database.setKunaEdits(try XCTUnwrap(signature.kunaEdits), at: writer.address)
        let original = MemberKey(owner: "WordStats", name: "digitCount")
        let key = MemberKey(owner: original.owner, name: "numericCharacters")
        let previous = try XCTUnwrap(database.typeEdits)
        do {
            _ = try await engine.setMemberType("float", for: original, edits: previous, in: .max)
            XCTFail("Saved a field type without reanalyzing the selected function")
        } catch {}
        let unchangedType = try await engine.memberType(for: original)
        XCTAssertEqual(unchangedType, "unsigned int")
        let typed = try await engine.setMemberType("float", for: original, edits: previous, in: writer.address)
        XCTAssertTrue(typed.edits.declarations.first?.contains("float digitCount;") == true)
        let change = try await engine.renameMember(original, to: key.name, edits: typed.edits)
        database.typeEdits = change.edits
        for function in functions {
            let body = try await engine.decompile(at: function.address, using: .kuna)
            XCTAssertNil(body.memberReferences[original])
            XCTAssertNotNil(body.memberReferences[key], body.code)
            XCTAssertFalse(body.code.contains("->digitCount"))
            XCTAssertTrue(body.code.contains("float"), body.code)
        }
        do {
            try await engine.setLocalTypes([])
            XCTFail("Removed a type used by Kuna")
        } catch is TypeIssue {}
        let fresh = R2Engine()
        defer { fresh.close() }
        let reopened = try await fresh.open(binary, restoring: database)
        XCTAssertTrue(reopened.warnings.isEmpty, "\(reopened.warnings)")
        let restoredType = try await fresh.memberType(for: key)
        XCTAssertEqual(restoredType, "float")
        if reopened.info.decompilers.contains(.r2ghidra) {
            let shared = try await fresh.decompile(at: writer.address, using: .r2ghidra)
            XCTAssertTrue(shared.code.contains("->numericCharacters"), shared.code)
        }
        var results = MemberResults()
        try await MemberIndex().search(key, in: functions,
            load: { try await fresh.members(in: $0, using: .kuna) },
            update: { results = $0 })
        XCTAssertEqual(results.incomplete, 0)
        XCTAssertEqual(results.hits.map(\.reference.access), [.read, .write, .write, .read])
        XCTAssertTrue(results.hits.allSatisfy { $0.context.contains("->numericCharacters") })
        XCTAssertEqual(results.hits.map(\.function.address), functions.map(\.address) + [functions[2].address])
        let address = functions[0].address
        let saved = try await fresh.decompile(at: address, using: .kuna)
        let argument = try XCTUnwrap(saved.kunaTargets.first { $0.name == "stats" })
        do {
            _ = try await fresh.setKunaType("WordStats", on: argument, at: address)
            XCTFail("Kuna should reject a 12-byte struct in an 8-byte argument")
        } catch {}
        let unchanged = try await fresh.decompile(at: address, using: .kuna)
        XCTAssertEqual(unchanged.code, saved.code)
        let reset = try await fresh.renameKunaVariable(at: address, from: "stats", to: "")
        XCTAssertEqual(reset.edits.count, 1)
        XCTAssertNil(reset.edits.first?.name)
        XCTAssertEqual(reset.edits.first?.type, "WordStats *")
    }

    #if arch(arm64)
    func testKunaPrototypeReachesOtherCallersAndSurvivesRename() async throws {
        guard ProcessInfo.processInfo.environment["ADI_KUNA"] != nil else {
            throw XCTSkip("Set ADI_KUNA to test Kuna prototypes across callers.")
        }
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).c")
        defer { try? FileManager.default.removeItem(at: source) }
        try """
        int classify(unsigned char c) { return c >= '0' && c <= '9'; }
        int left(char c) { return classify(c); }
        int right(char c) { return !classify(c); }
        int main(int argc, char **argv) { return left(argc) || right(argc); }
        """.write(to: source, atomically: true, encoding: .utf8)
        let binary = try compileSample(source: source)
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        let callee = try XCTUnwrap(info.functions.first { $0.name == "sym._classify" })
        let left = try XCTUnwrap(info.functions.first { $0.name == "sym._left" })
        let right = try XCTUnwrap(info.functions.first { $0.name == "sym._right" })
        let before = try await engine.decompile(at: right.address, using: .kuna)
        let alias = try await engine.renameKunaVariable(at: left.address, from: "a0", to: "inputByte")
        let change = try await engine.updatePrototype("bool _classify(unsigned char value);",
            at: callee.address, using: .kuna, caller: left.address)
        let other = try await engine.decompile(at: right.address, using: .kuna)
        XCTAssertNotEqual(before.code, other.code)
        XCTAssertTrue(other.code.contains("!_classify(a0)"), other.code)
        let first = try await engine.decompile(at: left.address, using: .kuna)
        XCTAssertTrue(first.code.contains("_classify(inputByte)"), first.code)
        do {
            _ = try await engine.updatePrototype("int _classify(int n);",
                at: callee.address, using: .kuna, caller: info.entry)
            XCTFail("A stale selection in main should not change classify")
        } catch is TypeIssue {}
        try await engine.rename(at: callee.address, to: "isDecimal")
        let renamed = try await engine.decompile(at: right.address, using: .kuna)
        XCTAssertTrue(renamed.code.contains("!isDecimal(a0)"), renamed.code)
        var database = try Database(binary: binary)
        database.names[callee.address] = "isDecimal"
        database.typeEdits = TypeEdits(signatures: [callee.address: change.source])
        database.setKunaEdits(alias.edits, at: left.address)
        let fresh = R2Engine()
        defer { fresh.close() }
        let opened = try await fresh.open(binary, restoring: database)
        XCTAssertTrue(opened.warnings.isEmpty, "\(opened.warnings)")
        let restored = try await fresh.decompile(at: right.address, using: .kuna)
        XCTAssertEqual(restored.code, renamed.code)
        let target = try XCTUnwrap(opened.info.function(at: callee.address))
        let prefill = try FunctionDeclaration(await fresh.prototypeSource(for: target, using: .kuna))
        XCTAssertEqual(prefill.name, "isDecimal")
        XCTAssertEqual(prefill.parameters.first?.name, "value")
        let definition = try await fresh.decompile(at: callee.address, using: .kuna)
        XCTAssertTrue(definition.code.contains("bool isDecimal(unsigned char value)"), definition.code)
    }
    #endif

    func testBuiltInPseudocodeAndLineMapping() async throws {
        let binary = try compileSample()
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        XCTAssertTrue(info.decompilers.contains(.pdc))
        let code = try await engine.decompile(at: info.entry, using: .pdc)
        XCTAssertTrue(code.code.contains("main"), code.code)
        XCTAssertFalse(code.lineAddresses.isEmpty)
        let console = try await engine.query("pdc", at: info.entry)
        XCTAssertTrue(console.contains("main"))
        let missing = try XCTUnwrap(DecompilerBackend(command: "missingPlugin"))
        let fallback = try await engine.decompile(at: info.entry, using: missing)
        XCTAssertTrue(fallback.usedPDCFallback)
        XCTAssertEqual(fallback.code, code.code)
        if info.decompilers.contains(.r2ghidra) {
            let ghidra = try await engine.decompile(at: info.entry, using: .r2ghidra)
            XCTAssertFalse(ghidra.variables.isEmpty)
            let again = try await engine.decompile(at: info.entry, using: .pdc)
            XCTAssertEqual(again.code, code.code)
        }
        for name in ["pdq", "pdd", "pdw"] {
            let plugin = try XCTUnwrap(DecompilerBackend(command: name))
            if info.decompilers.contains(plugin) {
                let result = try await engine.decompile(at: info.entry, using: plugin)
                XCTAssertFalse(result.usedPDCFallback, plugin.title)
                XCTAssertFalse(result.code.isEmpty)
                XCTAssertNotEqual(result.code, code.code)
            }
        }
    }

    func testAnalysisAndNavigation() async throws {
        let binary = try compileSample()
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        XCTAssertEqual(info.format, "Mach-O")
        XCTAssertEqual(info.bits, 64)
        let main = try XCTUnwrap(info.function(at: info.entry))
        XCTAssertTrue(main.name.hasSuffix("main"))
        XCTAssertTrue(info.section(at: info.entry)?.permissions.contains("x") == true)
        XCTAssertTrue(info.imports.contains { $0.name.contains("puts") })
        XCTAssertFalse(info.symbols.isEmpty)
        XCTAssertFalse(info.exports.isEmpty)

        async let disassembly = engine.listing(at: info.entry)
        async let cfg = engine.graph(at: info.entry)
        async let strings = engine.strings()
        let (listing, graph, data) = try await (disassembly, cfg, strings)
        XCTAssertTrue(data.contains { $0.name.contains("Hello from radare2") })
        let start = try XCTUnwrap(listing.first { $0.address == info.entry })
        let bytes = try await engine.bytes(at: start.address, count: start.bytes.count / 2)
        XCTAssertEqual(start.bytes, bytes.map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(listing.map(\.address), Set(listing.map(\.address)).sorted())
        XCTAssertTrue(graph.contains { $0.jump != nil && $0.fail != nil })
        XCTAssertTrue(graph.flatMap(\.instructions).contains(start))
        let helper = try XCTUnwrap(info.functions.first { $0.name.contains("analyze_text") })
        let call = try XCTUnwrap(listing.first { $0.target == helper.address })
        let xrefs = try await engine.references(to: helper.address)
        XCTAssertTrue(xrefs.contains { $0.address == call.address })
        let console = try await engine.query("pd 1", at: call.address)
        XCTAssertTrue(console.contains("analyze_text"))
        XCTAssertTrue(info.decompilers.contains(.r2ghidra), "Install r2ghidra to exercise the decompiler.")
        let decompiled = try await engine.decompile(at: info.entry)
        let source = decompiled.code
        let lines = source.components(separatedBy: "\n")
        XCTAssertTrue(decompiled.lineAddresses.contains { row, target in
            target == call.address && lines.indices.contains(row) && lines[row].contains("analyze_text")
        })
        let types = try await engine.types()
        XCTAssertTrue(types.contains { $0.name == "int" && $0.size == 4 })
        XCTAssertTrue(types.contains { $0.kind == "Prototype" })
        XCTAssertNotNil(info.mapping(at: info.entry))
        XCTAssertNil(info.mapping(at: 0xdeadbeef))
        XCTAssertTrue(source.contains("main"))
        XCTAssertTrue(source.contains("return"))
    }

    func testStringLiteralsSurviveCommentEditsInGraphAndListing() async throws {
        let binary = try compileSample()
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)

        // Opening the Strings subview must not be a prerequisite for annotations.
        let graph = try await engine.graph(at: info.entry).flatMap(\.instructions)
        let listing = try await engine.listing(at: info.entry)
        let strings = try await engine.strings()
        XCTAssertFalse(graph.contains { $0.stringLiteral != nil && ($0.type == "call" || $0.opcode.hasPrefix("adrp ")) })
        for literal in ["--help", "Hello from radare2"] {
            let target = try XCTUnwrap(strings.first { $0.name == literal }?.address)
            let reference = try XCTUnwrap(graph.first { $0.stringLiteral == literal })
            let line = try XCTUnwrap(listing.first { $0.address == reference.address })
            XCTAssertEqual(reference.target, target)
            XCTAssertEqual(line.target, target)
            XCTAssertEqual(line.stringLiteral, literal)
            XCTAssertTrue(reference.comment.isEmpty)
            XCTAssertTrue(line.comment.isEmpty)
            let bytes = try await engine.bytes(at: target, count: literal.utf8.count)
            XCTAssertEqual(bytes, Array(literal.utf8))
        }

        let help = try XCTUnwrap(graph.first { $0.stringLiteral == "--help" })
        for note in ["Compare command-line argument", ""] {
            try await engine.comment(at: help.address, text: note)
            let updatedListing = try await engine.listing(at: info.entry)
            let updatedGraph = try await engine.graph(at: info.entry).flatMap(\.instructions)
            for lines in [updatedListing, updatedGraph] {
                let line = try XCTUnwrap(lines.first { $0.address == help.address })
                XCTAssertEqual(line.stringLiteral, "--help")
                XCTAssertEqual(line.comment, note)
                XCTAssertEqual(line.target, help.target)
            }
        }
    }

    @MainActor
    func testStringOperandXrefsInBothDisassemblyViews() async throws {
        let binary = try compileSample()
        let model = Workspace()
        defer { model.closeFile() }
        let info = try await model.engine.open(binary)
        try XCTSkipUnless(info.arch == "arm64")
        model.info = info
        model.blocks = try await model.engine.graph(at: info.entry, combineAddresses: true)
        model.instructions = try await model.engine.listing(at: info.entry, combineAddresses: true)
        let strings = try await model.engine.strings()
        let help = try XCTUnwrap(strings.first { $0.name == "--help" })
        var style = CodeStyle(fontSize: 12, dark: false)
        style.arm = true
        for graph in [true, false] {
            model.graphEnabled = graph
            let lines = graph ? model.blocks.flatMap(\.instructions) : model.instructions
            let line = try XCTUnwrap(lines.first { $0.stringLiteral == help.name })
            let add = try XCTUnwrap(line.secondAddress)
            model.address = line.address
            let row = style.instruction(line, mnemonicWidth: 16)
            for word in ["aHelp", "--help"] {
                let index = (row.string as NSString).range(of: word).location
                let token = try XCTUnwrap(row.assemblyToken(at: index))
                model.selectOperand(at: line.address, token: token)
                if graph { model.perform(.xrefs) }
                else { model.performAssemblyAction(.xrefs, at: line.address) }
                XCTAssertEqual(model.dialog, .references)
                XCTAssertEqual(model.address, line.address)
                XCTAssertEqual(model.dialogAddress, help.address)
                let rows = try await model.referenceRows()
                let source = try XCTUnwrap(rows.first { $0.address == add })
                let displayed = model.displayedReference(source)
                XCTAssertEqual(displayed.address, line.address)
                XCTAssertEqual(displayed.detail, "ADRL X1, aHelp")
                XCTAssertEqual(model.displayAddress(add), line.address)
            }
            let register = try XCTUnwrap(row.assemblyToken(at: (row.string as NSString).range(of: "X1").location))
            model.selectOperand(at: line.address, token: register)
            model.perform(.xrefs)
            let uses = try await model.referenceRows()
            XCTAssertNil(model.referenceOperand?.target)
            XCTAssertTrue(uses.contains { $0.address == line.address })
            XCTAssertTrue(uses.allSatisfy { model.function?.contains($0.address) == true })
            XCTAssertEqual(uses.count, Set(uses.map(\.address)).count)
            model.perform(.xrefs, at: info.entry)
            XCTAssertNil(model.referenceOperand)
            XCTAssertEqual(model.dialogAddress, info.entry)
            model.selectOperand(at: line.address, token: register)
            model.selectOperand(at: line.address, token: nil)
            model.perform(.xrefs)
            XCTAssertNil(model.referenceOperand)
            XCTAssertEqual(model.dialogAddress, line.address)
        }
    }

    @MainActor
    func testStringOperandRenamePersistsAndResetsByAddress() async throws {
        let binary = try compileSample().resolvingSymlinksInPath()
        let document = binary.appendingPathExtension("adi")
        defer { try? FileManager.default.removeItem(at: document) }
        let model = Workspace()
        defer { model.closeFile() }
        let info = try await model.engine.open(binary)
        try XCTSkipUnless(info.arch == "arm64")
        model.info = info
        model.binary = binary
        model.database = try Database(binary: binary)
        model.databaseURL = document
        model.blocks = try await model.engine.graph(at: info.entry, combineAddresses: true)
        model.strings = try await model.engine.strings()
        let line = try XCTUnwrap(model.blocks.flatMap(\.instructions).first { $0.stringLiteral == "--help" })
        let target = try XCTUnwrap(line.target)
        model.address = line.address
        let operands = AssemblyOperands(line, arm: true).parts
        model.selectOperand(at: line.address, token: try XCTUnwrap(operands.first { $0.token.text == "X1" }?.token))
        model.perform(.rename)
        XCTAssertNil(model.dialog)
        model.selectOperand(at: line.address, token: try XCTUnwrap(operands.first { $0.token.text == "aHelp" }?.token))
        model.perform(.rename, at: info.entry)
        XCTAssertEqual(model.dialog, .rename)
        XCTAssertEqual(model.dialogAddress, info.entry)
        model.dialog = nil
        model.perform(.rename)
        XCTAssertEqual(model.dialog, .renameString)
        XCTAssertEqual(model.dialogAddress, target)
        try await model.edit(.renameString, text: "helpOption")
        model.dialog = nil
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.line(at: line.address)?.opcode, "adrl x1, helpOption")
        XCTAssertEqual(model.strings?.first { $0.address == target }?.label, "helpOption")
        XCTAssertNil(model.destination(for: "aHelp"))
        XCTAssertEqual(model.destination(for: "helpOption"), Location(address: target, tab: .hex))
        let listing = try await model.engine.listing(at: line.address, combineAddresses: true)
        let updated = try XCTUnwrap(listing.first { $0.address == line.address })
        XCTAssertEqual(updated.opcode, "adrl x1, helpOption")
        XCTAssertEqual(updated.stringLiteral, "--help")
        XCTAssertEqual(model.selectedOperand?.text, "helpOption")
        let raw = try await model.engine.listing(at: line.address)
        let unfolded = try XCTUnwrap(raw.first { $0.address == line.secondAddress })
        let rendered = CodeStyle(fontSize: 12, dark: false).instruction(unfolded)
        let index = (rendered.string as NSString).range(of: "helpOption").location
        XCTAssertEqual(rendered.assemblyToken(at: index)?.target, target)
        let original = try await model.engine.bytes(at: target, count: 6)
        XCTAssertEqual(original, Array("--help".utf8))
        model.selectOperand(at: line.address, token: AssemblyOperands(updated, arm: true).parts.last?.token)
        model.perform(.xrefs)
        XCTAssertEqual(model.dialogAddress, target)
        let refs = try await model.referenceRows()
        let use = try XCTUnwrap(refs.first { $0.address == line.secondAddress })
        XCTAssertTrue(use.detail.contains("helpOption"))
        XCTAssertEqual(model.displayedReference(use).detail, "ADRL X1, helpOption")

        let saved = try Database.open(document)
        XCTAssertTrue(saved.edits.names.isEmpty)
        XCTAssertEqual(saved.edits.stringNames, [target: "helpOption"])
        let next = Workspace()
        defer { next.closeFile() }
        next.info = try await next.engine.open(saved.binary)
        next.binary = saved.binary
        next.database = saved.edits
        next.databaseURL = try XCTUnwrap(saved.documentURL)
        let warnings = try await next.engine.restoreStringNames(try XCTUnwrap(saved.edits.stringNames))
        XCTAssertTrue(warnings.isEmpty)
        next.strings = try await next.engine.strings()
        next.blocks = try await next.engine.graph(at: info.entry, combineAddresses: true)
        next.address = line.address
        XCTAssertEqual(next.line(at: line.address)?.opcode, updated.opcode)
        next.selectOperand(at: line.address, token: AssemblyToken(text: "\"--help\"", target: target))
        next.performAssemblyAction(.rename, at: line.address)
        XCTAssertEqual(next.dialog, .renameString)
        XCTAssertEqual(next.dialogAddress, target)
        next.dialog = nil
        next.presentStringRename(at: target)
        try await next.edit(.renameString, text: "")
        XCTAssertEqual(next.destination(for: "aHelp")?.address, target)
        XCTAssertNil(try Database.read(document).stringNames?[target])
    }

    func testARM64AddressMacrosInGraphAndListing() async throws {
        let binary = try compileSample()
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        try XCTSkipUnless(info.arch == "arm64")
        let raw = try await engine.listing(at: info.entry)
        let add = try XCTUnwrap(raw.first { $0.stringLiteral == "--help" })
        let page = try XCTUnwrap(raw.first { $0.address + 4 == add.address })
        XCTAssertTrue(page.opcode.hasPrefix("adrp "))
        XCTAssertTrue(add.opcode.hasPrefix("add "))
        try await engine.comment(at: page.address, text: "First word")
        try await engine.comment(at: add.address, text: "Second word")
        let graph = try await engine.graph(at: info.entry, combineAddresses: true).flatMap(\.instructions)
        let listing = try await engine.listing(at: add.address, combineAddresses: true)
        for lines in [graph, listing] {
            let line = try XCTUnwrap(lines.first { $0.address == page.address })
            XCTAssertEqual(line.opcode, "adrl x1, aHelp")
            XCTAssertEqual(line.target, add.target)
            XCTAssertEqual(line.stringLiteral, "--help")
            XCTAssertEqual(line.comment, "First word  ; Second word")
            XCTAssertEqual(line.bytes, page.bytes + add.bytes)
            XCTAssertFalse(lines.contains { $0.address == add.address })
            XCTAssertTrue(lines.contains { $0.opcode == "adrl x0, aHelloFromRadar" })
        }
        var style = CodeStyle(fontSize: 12, dark: false)
        style.arm = true
        let display = CodeListing(instructions: listing, function: nil, section: "__text", showBytes: true, style: style)
        let row = try XCTUnwrap(display.instructionRows[page.address])
        XCTAssertEqual(display.instructionRows[add.address], row)
        XCTAssertTrue(display.text.string.contains(#"ADRL            X1, aHelp ; "--help""#))
        let rawAgain = try await engine.listing(at: add.address)
        XCTAssertEqual(rawAgain.first { $0.address == page.address }?.comment, "First word")
        XCTAssertEqual(rawAgain.first { $0.address == add.address }?.comment, "Second word")
    }

    #if arch(arm64)
    func testBranchIntoAddKeepsBothInstructionsVisible() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).s")
        defer { try? FileManager.default.removeItem(at: source) }
        let code = """
        .text
        .globl _main
        _main:
            adrp x1, Lmessage@PAGE
            cbz w0, Ljoin
            adrp x1, Lmessage@PAGE
        Ljoin:
            add x1, x1, Lmessage@PAGEOFF
            mov w0, #0
            ret
        .cstring
        Lmessage:
            .asciz "Shared target"

        """
        try code.write(to: source, atomically: true, encoding: .utf8)
        let binary = try compileSample(source: source)
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        let graph = try await engine.graph(at: info.entry, combineAddresses: true).flatMap(\.instructions)
        let listing = try await engine.listing(at: info.entry, combineAddresses: true)
        for lines in [graph, listing] {
            XCTAssertTrue(lines.contains { $0.address == info.entry + 8 && $0.opcode.hasPrefix("adrp ") })
            XCTAssertTrue(lines.contains { $0.address == info.entry + 12 && $0.opcode.hasPrefix("add ") })
        }
    }
    #endif

    @MainActor
    func testRenameArgumentUpdatesTypedUsesSignatureAndDatabase() async throws {
        let binary = try compileSample()
        let model = Workspace()
        defer { model.closeFile() }
        let info = try await model.engine.open(binary)
        let function = try XCTUnwrap(info.functions.first { $0.name.hasSuffix("_count_char") })
        let start = function.address
        let document = binary.appendingPathExtension("adi")
        defer { try? FileManager.default.removeItem(at: document) }
        model.info = info
        model.binary = binary
        model.database = try Database(binary: binary)
        model.databaseURL = document
        model.address = start
        model.show(.pseudo)
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        let uses = try XCTUnwrap(model.pseudoReferences["arg1"])
        model.selectedVariable = "arg1"
        model.selectedReference = uses.last
        model.perform(.rename)
        XCTAssertEqual(model.dialog, .renameVariable("arg1"))
        XCTAssertEqual(model.dialogAddress, start)
        let kind = try XCTUnwrap(model.dialog)
        for invalid in ["arg2", "if", "line break", "bad;name", "2stats"] {
            do {
                try await model.edit(kind, text: invalid)
                XCTFail("Accepted \(invalid)")
            } catch is TypeIssue {}
            XCTAssertNil(model.database?.variableNames)
            XCTAssertEqual(model.pseudoReferences["arg1"], uses)
        }
        try await model.edit(kind, text: "stats")
        model.dialog = nil
        XCTAssertTrue(model.pseudocode.split(separator: "\n").first?.contains("stats") == true)
        XCTAssertFalse(model.pseudocode.contains("arg1"))
        XCTAssertTrue(model.function?.displaySignature.contains("stats") == true)
        XCTAssertEqual(model.selectedVariable, "stats")
        XCTAssertEqual(model.variableJump?.reference, model.pseudoReferences["stats"]?.last)
        XCTAssertEqual(model.pseudoReferences["stats"]?.map(\.address), uses.map(\.address))
        XCTAssertNil(model.database?.typeEdits)
        let targets = try await model.engine.typeTargets(at: start)
        let pointer = try XCTUnwrap(targets.first { $0.name == "stats" })
        XCTAssertEqual(pointer.storage, .parameter(0))
        model.perform(.setType)
        XCTAssertEqual(model.structDialog?.variable, "stats")
        model.structDialog = nil
        let source = "struct WordStats { int words; int letters; int digitCount; };"
        try await model.applyType(TypeDialog(operation: .add, source: ""), source: source)
        try await model.setStructure("WordStats *", on: pointer, in: function)
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        let key = MemberKey(owner: "WordStats", name: "digitCount")
        XCTAssertTrue(model.pseudocode.contains("stats->digitCount"))
        XCTAssertTrue(model.function?.signature.contains("stats") == true)
        model.selectedVariable = "stats"
        model.selectedMember = key
        XCTAssertTrue(model.canRename)
        model.selectedMember = nil
        model.perform(.rename)
        XCTAssertEqual(model.dialog, .renameVariable("stats"))
        try await model.edit(try XCTUnwrap(model.dialog), text: "statistics")
        try await model.edit(.renameVariable("statistics"), text: "stats")
        model.dialog = nil
        model.perform(.xrefs)
        XCTAssertEqual(model.dialog, .variableReferences)
        XCTAssertEqual(model.variableReferences.map(\.access), [.declaration, .field, .read, .field, .read])
        let lines = model.pseudocode.components(separatedBy: "\n")
        let fields = try XCTUnwrap(model.pseudoMembers[key])
        for ref in model.variableReferences + fields {
            XCTAssertNotNil(ref.range(in: lines[ref.line]))
        }
        let saved = try Database.read(document)
        XCTAssertEqual(saved.variableNames?[start]?.count, 1)
        let fresh = R2Engine()
        defer { fresh.close() }
        var loaded = try await fresh.open(binary)
        let warnings = await fresh.restoreTypes(try XCTUnwrap(saved.typeEdits), info: &loaded)
        XCTAssertEqual(warnings, [])
        let restored = try await fresh.restoreVariableNames(try XCTUnwrap(saved.variableNames), info: &loaded)
        XCTAssertEqual(restored, [])
        XCTAssertTrue(loaded.function(at: start)?.displaySignature.contains("stats") == true)
        let result = try await fresh.decompile(at: start)
        XCTAssertEqual(result.code, model.pseudocode)
        let signature = try await fresh.functionDeclaration(at: start)
        XCTAssertEqual(signature.parameters.first?.name, "stats")
        let members = try await fresh.members(in: function)
        XCTAssertEqual(members.fields[key]?.filter { $0.context.contains("stats->digitCount") }.count, 2)
        let other = try XCTUnwrap(info.functions.first { $0.name.hasSuffix("_is_digit") })
        let sibling = try await fresh.decompile(at: other.address)
        XCTAssertTrue(sibling.variables.contains("arg1"))
        XCTAssertFalse(sibling.variables.contains("stats"))
        try await model.edit(.renameVariable("stats"), text: "")
        XCTAssertTrue(model.pseudocode.contains("arg1->digitCount"))
        XCTAssertTrue(model.function?.signature.contains("arg1") == true)
        XCTAssertNil(try Database.read(document).variableNames)
    }

    @MainActor
    func testSetCalleePrototypeFromStrippedCallReanalyzesCaller() async throws {
        let binary = try compileSample().resolvingSymlinksInPath()
        let document = binary.appendingPathExtension("adi")
        let model = Workspace()
        defer { model.closeFile(); try? FileManager.default.removeItem(at: document) }
        let info = try await model.engine.open(binary)
        try XCTSkipUnless(info.arch == "arm64", "The example uses ARM64 argument conversions.")
        let caller = try XCTUnwrap(info.functions.first { $0.name == "sym._count_char" })
        let callee = try XCTUnwrap(info.functions.first { $0.name == "sym._is_digit" })
        model.info = info
        model.binary = binary
        model.database = try Database(binary: binary)
        model.databaseURL = document
        model.address = caller.address
        model.show(.pseudo)
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        let token = try XCTUnwrap(model.pseudoFunctions.values.joined().first { $0.address == callee.address })
        let site = try XCTUnwrap(model.lineAddresses[token.line])
        model.select(site, in: .pseudo)
        model.selectedFunction = token
        model.types = try await model.engine.types()
        model.perform(.setType)
        let editor = try XCTUnwrap(model.typeDialog)
        guard case .function(let target) = editor.operation else { return XCTFail("Expected a prototype") }
        XCTAssertEqual(target, callee)
        let prefill = try FunctionDeclaration(await model.engine.prototypeSource(for: target))
        XCTAssertEqual(prefill.name, "_is_digit")
        XCTAssertEqual(prefill.returnType, "bool")
        XCTAssertEqual(prefill.parameters.first?.name, "arg1")
        try await model.applyType(editor, source: "bool _is_digit(unsigned char value);")
        XCTAssertEqual(model.address, site)
        XCTAssertEqual(model.function, caller)
        XCTAssertEqual(model.selectedFunction?.address, callee.address)
        XCTAssertTrue(model.pseudocode.contains("sym._is_digit(arg2)"), model.pseudocode)
        XCTAssertTrue(model.types?.contains { $0.name == callee.name && $0.declaration.contains("unsigned char value") } == true)
        let edits = try XCTUnwrap(Database.read(document).typeEdits)
        XCTAssertNil(edits.signatures[caller.address])
        let fresh = R2Engine()
        defer { fresh.close() }
        var reopened = try await fresh.open(binary)
        let warnings = await fresh.restoreTypes(edits, info: &reopened)
        XCTAssertTrue(warnings.isEmpty, "\(warnings)")
        let body = try await fresh.decompile(at: caller.address)
        XCTAssertEqual(body.code, model.pseudocode)
        let definition = try await fresh.decompile(at: callee.address)
        XCTAssertTrue(definition.code.contains("sym._is_digit(unsigned char value)"), definition.code)
    }

    func testSetCalleePrototypeForImportsAndVarargs() async throws {
        let binary = try compileSample()
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        let compare = try XCTUnwrap(info.functions.first { $0.name == "sym.imp.strcmp" })
        let print = try XCTUnwrap(info.functions.first { $0.name == "sym.imp.printf" })
        _ = try await engine.updatePrototype("long _strcmp(int a, int b);", at: compare.address)
        let main = try await engine.decompile(at: info.entry)
        XCTAssertTrue(main.code.contains("long "), main.code)
        let variadic = try FunctionDeclaration(print.displaySignature)
        XCTAssertEqual(variadic.arguments.last, "...")
        let result = try await engine.updatePrototype("int _printf(const char *message, ...);", at: print.address)
        XCTAssertEqual(try FunctionDeclaration(result.displayed).arguments, ["const char * message", "..."])
    }

    @MainActor
    func testPseudocodeSetTypeWithoutDebugInfo() async throws {
        let binary = try compileSample()
        let model = Workspace()
        defer { model.closeFile() }
        let info = try await model.engine.open(binary)
        let function = try XCTUnwrap(info.functions.first { $0.name.hasSuffix("_count_char") })
        model.info = info
        model.database = try Database(binary: binary)
        model.databaseURL = binary.appendingPathExtension("adi")
        defer { if let url = model.databaseURL { try? FileManager.default.removeItem(at: url) } }
        model.binary = binary
        model.address = function.address
        model.show(.pseudo)
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        let targets = try await model.engine.typeTargets(at: function.address)
        let pointer = try XCTUnwrap(targets.first { $0.storage == .parameter(0) })
        XCTAssertTrue(model.pseudoVariables.contains(pointer.name))
        model.selectedVariable = pointer.name
        model.perform(.setType)
        XCTAssertEqual(model.structDialog?.variable, pointer.name)
        let source = "struct WordStats { int words; int letters; int digits; };"
        try await model.applyType(TypeDialog(operation: .add, source: ""), source: source)
        try await model.setStructure("WordStats *", on: pointer, in: function)
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.pseudocode.contains("\(pointer.name)->digits"))
        XCTAssertTrue(model.pseudocode.contains("\(pointer.name)->letters"))
        XCTAssertTrue(model.database?.typeEdits?.signatures[function.address]?.contains("WordStats") == true)
        model.structDialog = nil
        model.selectedVariable = pointer.name
        model.perform(.xrefs)
        XCTAssertEqual(model.dialog, .variableReferences)
        let refs = model.variableReferences
        XCTAssertEqual(refs.map(\.access), [.declaration, .field, .read, .field, .read])
        let lines = model.pseudocode.components(separatedBy: "\n")
        for ref in refs {
            XCTAssertNotNil(ref.range(in: lines[ref.line]))
        }
        let read = try XCTUnwrap(refs.first { $0.access == .read })
        let write = try XCTUnwrap(refs.first { $0.access == .field })
        XCTAssertEqual(read.line, write.line)
        XCTAssertGreaterThan(read.column, write.column)
        model.dialog = nil
        model.jumpToVariableReference(read)
        XCTAssertEqual(model.tab, .pseudo)
        XCTAssertEqual(model.variableJump?.reference, read)
        XCTAssertEqual(model.address, read.address)
        model.perform(.xrefs, at: function.address)
        XCTAssertEqual(model.dialog, .references)
        XCTAssertEqual(model.dialogAddress, function.address)
    }

    @MainActor
    private func prepareMemberFixture(_ model: Workspace) async throws
        -> (edit: FunctionInfo, read: FunctionInfo, reset: FunctionInfo, unrelated: FunctionInfo) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let binary = try compileSample(source: root.appendingPathComponent("Examples/MemberReferences.c"))
        var info = try await model.engine.open(binary)
        let edit = try XCTUnwrap(info.functions.first { $0.name.hasSuffix("_increment_digits") })
        let read = try XCTUnwrap(info.functions.first { $0.name.hasSuffix("_read_digits") })
        let reset = try XCTUnwrap(info.functions.first { $0.name.hasSuffix("_reset_digits") })
        let unrelated = try XCTUnwrap(info.functions.first { $0.name.hasSuffix("_unrelated") })
        let edits = TypeEdits(declarations: [
            "struct WordStats { unsigned int words; unsigned int letters; unsigned int digitCount; };",
            "struct Other { unsigned int a; unsigned int b; unsigned int digitCount; };"
        ], signatures: [
            edit.address: "void \(edit.name)(WordStats *arg1);",
            read.address: "unsigned int \(read.name)(WordStats *arg1);",
            reset.address: "void \(reset.name)(WordStats *arg1);",
            unrelated.address: "unsigned int \(unrelated.name)(Other *arg1);"
        ])
        let warnings = await model.engine.restoreTypes(edits, info: &info)
        XCTAssertEqual(warnings, [])
        model.info = info
        model.database = try Database(binary: binary)
        model.database?.typeEdits = edits
        let document = binary.appendingPathExtension("adi")
        model.databaseURL = document
        addTeardownBlock { try? FileManager.default.removeItem(at: document) }
        model.binary = binary
        model.address = edit.address
        model.show(.pseudo)
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        return (edit, read, reset, unrelated)
    }

    @MainActor
    func testRenameMemberUpdatesDefinitionAndCrossFunctionReferencesAcrossSessions() async throws {
        let model = Workspace()
        defer { model.closeFile() }
        let (edit, read, reset, unrelated) = try await prepareMemberFixture(model)
        let original = MemberKey(owner: "WordStats", name: "digitCount")
        let renamed = MemberKey(owner: "WordStats", name: "numberOfDigits")
        let other = MemberKey(owner: "Other", name: original.name)
        let initial = try XCTUnwrap(model.database?.typeEdits)
        model.types = try await model.engine.types()
        let layout = try XCTUnwrap(model.types?.first { $0.name == original.owner })
        let uses = try XCTUnwrap(model.pseudoMembers[original])

        // Populate the index first so a stale cache cannot hide behind lazy loading.
        var results = MemberResults()
        try await model.searchMembers(original) { results = $0 }
        let previousCount = results.hits.count
        model.selectedVariable = "arg1"
        model.selectedMember = original
        model.selectedReference = uses.last
        model.perform(.rename)
        XCTAssertEqual(model.dialog, .renameMember(original))
        let kind = try XCTUnwrap(model.dialog)
        for invalid in ["letters", "return", "2digits", "bad;name"] {
            do {
                try await model.edit(kind, text: invalid)
                XCTFail("Accepted \(invalid)")
            } catch is TypeIssue {}
            XCTAssertEqual(model.database?.typeEdits, initial)
            XCTAssertEqual(model.pseudoMembers[original], uses)
        }
        try await model.edit(kind, text: renamed.name)
        model.dialog = nil
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.failure)
        XCTAssertEqual(model.selectedMember, renamed)
        XCTAssertNil(model.pseudoMembers[original])
        XCTAssertEqual(model.pseudoMembers[renamed]?.map(\.access), [.write, .read])
        XCTAssertTrue(model.pseudocode.contains("arg1->numberOfDigits"))
        model.perform(.xrefs)
        XCTAssertEqual(model.dialog, .memberReferences(renamed))
        try await model.searchMembers(renamed) { results = $0 }
        XCTAssertEqual(results.hits.count, previousCount)
        XCTAssertTrue(results.hits.contains { $0.function.address == edit.address && $0.reference.access == .write })
        XCTAssertTrue(results.hits.contains { $0.function.address == read.address && $0.reference.access == .read })
        XCTAssertTrue(results.hits.contains { $0.function.address == reset.address && $0.reference.access == .write })
        XCTAssertFalse(results.hits.contains { $0.function.address == unrelated.address })
        for hit in results.hits { XCTAssertNotNil(hit.reference.range(in: hit.context)) }
        try await model.searchMembers(original) { results = $0 }
        XCTAssertTrue(results.hits.isEmpty)

        let saved = try Database.read(XCTUnwrap(model.databaseURL))
        let edits = try XCTUnwrap(saved.typeEdits)
        XCTAssertEqual(edits.signatures, initial.signatures)
        let definitions = try edits.declarations.map { try LocalDeclaration($0) }
        XCTAssertEqual(definitions.first { $0.name == renamed.owner }?.members, ["words", "letters", renamed.name])
        XCTAssertEqual(definitions.first { $0.name == other.owner }?.members, ["a", "b", other.name])
        let fresh = R2Engine()
        defer { fresh.close() }
        var info = try await fresh.open(XCTUnwrap(model.binary))
        let warnings = await fresh.restoreTypes(edits, info: &info)
        XCTAssertEqual(warnings, [])
        let restored = try await fresh.types()
        let stats = try XCTUnwrap(restored.first { $0.name == renamed.owner })
        XCTAssertEqual(stats.size, layout.size)
        XCTAssertEqual(stats.members.map(\.offset), layout.members.map(\.offset))
        XCTAssertEqual(stats.members.map(\.size), layout.members.map(\.size))
        XCTAssertEqual(stats.members.last?.key, renamed)
        for function in [edit, read, reset, unrelated] {
            let code = try await fresh.decompile(at: function.address)
            let expected = function.address == unrelated.address ? other : renamed
            XCTAssertNotNil(code.memberReferences[expected])
            XCTAssertTrue(code.code.contains("arg1->\(expected.name)"))
            XCTAssertNil(code.memberReferences[original])
        }
    }

    @MainActor
    func testLocalTypesMemberSearchAndJumpWithPDCSelected() async throws {
        let preference = DecompilerBackend.preferred
        let model = Workspace()
        defer {
            model.closeFile()
            DecompilerBackend.preferred = preference
        }
        let (_, read, _, _) = try await prepareMemberFixture(model)
        model.show(.types)
        model.selectDecompiler(.pdc)
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        let key = MemberKey(owner: "WordStats", name: "digitCount")
        model.selectedTypeMember = key
        model.perform(.xrefs)
        XCTAssertEqual(model.dialog, .memberReferences(key))
        var results = MemberResults()
        try await model.searchMembers(key) { results = $0 }
        XCTAssertEqual(model.decompiler, .pdc)
        let hit = try XCTUnwrap(results.hits.first { $0.function.address == read.address })
        model.dialog = nil
        model.jumpToMember(key, hit: hit)
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.tab, .pseudo)
        XCTAssertEqual(model.decompiler, .r2ghidra)
        XCTAssertEqual(model.selectedMember, key)
        XCTAssertEqual(model.selectedReference, hit.reference)
        XCTAssertEqual(DecompilerBackend.preferred, .pdc)
    }

    @MainActor
    func testLocalTypesFieldEditsRefreshBothCodePanesAndPersist() async throws {
        let preference = DecompilerBackend.preferred
        let model = Workspace()
        defer {
            model.closeFile()
            DecompilerBackend.preferred = preference
        }
        let (_, _, reset, _) = try await prepareMemberFixture(model)
        let key = MemberKey(owner: "WordStats", name: "digitCount")
        let other = MemberKey(owner: "Other", name: key.name)
        let signatures = model.database?.typeEdits?.signatures
        let hasKuna = model.info?.decompilers.contains(.kuna) == true
        func waitForViews() async throws {
            for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(model.loading)
            XCTAssertTrue(model.viewErrors.isEmpty, "\(model.viewErrors)")
        }
        func setField(_ type: String) async throws {
            let location = model.location
            XCTAssertTrue(model.canSetType)
            model.perform(.setType)
            let dialog = try XCTUnwrap(model.dialog)
            XCTAssertEqual(dialog, .setMemberType(key))
            try await model.edit(dialog, text: type)
            model.dialog = nil
            XCTAssertEqual(model.location, location)
            XCTAssertEqual(model.selectedTypeMember, key)
            let layout = try XCTUnwrap(model.types?.first { $0.name == key.owner })
            XCTAssertTrue(layout.declaration.contains("\(type) digitCount;"), layout.declaration)
            XCTAssertEqual(model.database?.typeEdits?.signatures, signatures)
            XCTAssertNil(model.failure)
        }

        // Local Types must work off-code even when Kuna is selected.
        model.navigate(to: 0, in: .types)
        if hasKuna { model.selectDecompiler(.kuna) }
        try await waitForViews()
        XCTAssertNil(model.function)
        model.selectedTypeMember = key
        try await setField("int")

        model.selectDecompiler(.r2ghidra)
        model.dock.place(.view(.types), at: .rightLower)
        model.dock.place(.view(.pseudo), at: .right)
        model.navigate(to: reset.address, in: .types)
        try await waitForViews()
        XCTAssertTrue(model.visibleViews.isSuperset(of: [.types, .pseudo, .disassembly]))
        XCTAssertNotNil(model.pseudoMembers[key], model.pseudocode)
        if model.info?.arch == "arm64" {
            let store = try XCTUnwrap(model.blocks.flatMap(\.instructions).first { $0.pointerMember == key })
            // A four-byte store cannot name a field that now covers one byte.
            try await setField("char")
            XCTAssertNil(model.line(at: store.address)?.pointerMember)
        }
        try await setField("float")
        XCTAssertTrue(model.pseudocode.contains("->digitCount = 0.0"), model.pseudocode)
        if model.info?.arch == "arm64" {
            XCTAssertTrue(model.blocks.flatMap(\.instructions).contains { $0.pointerMember == key })
        }
        model.perform(.xrefs)
        XCTAssertEqual(model.dialog, .memberReferences(key))
        model.dialog = nil
        if hasKuna {
            model.selectDecompiler(.kuna)
            try await waitForViews()
            XCTAssertNotNil(model.pseudoMembers[key], model.pseudocode)
            XCTAssertTrue(model.pseudocode.contains("0.0"), model.pseudocode)
        }

        let saved = try Database.read(XCTUnwrap(model.databaseURL))
        let fresh = R2Engine()
        defer { fresh.close() }
        let opened = try await fresh.open(XCTUnwrap(model.binary), restoring: saved)
        XCTAssertEqual(opened.warnings, [])
        let restored = try await fresh.memberType(for: key)
        let untouched = try await fresh.memberType(for: other)
        XCTAssertEqual(restored, "float")
        XCTAssertEqual(untouched, "unsigned int")
    }

    @MainActor
    func testGhidraFieldTypeEditsDefinitionAcrossFunctionsAndReopen() async throws {
        let model = Workspace()
        defer { model.closeFile() }
        let (edit, read, reset, unrelated) = try await prepareMemberFixture(model)
        let key = MemberKey(owner: "WordStats", name: "digitCount")
        let other = MemberKey(owner: "Other", name: key.name)
        let before = try XCTUnwrap(model.database?.typeEdits)
        var results = MemberResults()
        try await model.searchMembers(key) { results = $0 }
        let previousReset = try XCTUnwrap(results.hits.first { $0.function.address == reset.address })
        let use = try XCTUnwrap(model.pseudoMembers[key]?.last)
        let index = try XCTUnwrap(model.pseudocode.range(of: key.name, options: .backwards))
        let token = PseudocodeMapping.selection(at: index.lowerBound.utf16Offset(in: model.pseudocode),
            in: model.pseudocode, onLine: use.line, names: model.pseudoVariables,
            variables: model.pseudoReferences, members: model.pseudoMembers)
        XCTAssertEqual(token.variable, "arg1")
        XCTAssertEqual(token.reference, use)
        model.selectedVariable = token.variable
        model.selectedMember = token.member
        model.selectedReference = token.reference
        model.perform(.setType)
        let dialog = try XCTUnwrap(model.dialog)
        XCTAssertEqual(dialog, .setMemberType(key))
        do {
            try await model.edit(dialog, text: "void")
            XCTFail("Accepted an invalid field type")
        } catch is TypeIssue {}
        XCTAssertEqual(model.database?.typeEdits, before)
        try await model.edit(dialog, text: "float")
        model.dialog = nil
        XCTAssertEqual(model.selectedVariable, token.variable)
        XCTAssertEqual(model.selectedMember, key, model.pseudocode)
        XCTAssertEqual(model.selectedReference, model.pseudoMembers[key]?.last)
        XCTAssertEqual(model.variableJump?.member, key)
        let type = try XCTUnwrap(model.types?.first { $0.name == key.owner })
        XCTAssertTrue(type.declaration.contains("float digitCount;"), type.declaration)
        try await model.searchMembers(key) { results = $0 }
        let updatedReset = try XCTUnwrap(results.hits.first { $0.function.address == reset.address })
        XCTAssertNotEqual(updatedReset.context, previousReset.context)
        XCTAssertTrue(updatedReset.context.contains("0.0"), updatedReset.context)
        let functions = Set(results.hits.map(\.function.address))
        XCTAssertTrue(functions.isSuperset(of: [edit.address, read.address, reset.address]))
        XCTAssertFalse(functions.contains(unrelated.address))

        let saved = try Database.read(XCTUnwrap(model.databaseURL))
        XCTAssertEqual(saved.typeEdits?.signatures, before.signatures)
        let fresh = R2Engine()
        defer { fresh.close() }
        let opened = try await fresh.open(XCTUnwrap(model.binary), restoring: saved)
        XCTAssertEqual(opened.warnings, [])
        let restored = try await fresh.memberType(for: key)
        let separate = try await fresh.memberType(for: other)
        XCTAssertEqual(restored, "float")
        XCTAssertEqual(separate, "unsigned int")
        for function in [edit, read, reset, unrelated] {
            let body = try await fresh.decompile(at: function.address)
            let expected = function.address == unrelated.address ? other : key
            XCTAssertNotNil(body.memberReferences[expected], body.code)
            if function.address == edit.address { XCTAssertEqual(body.code, model.pseudocode) }
        }
    }

    @MainActor
    func testAssemblyFieldEditsRefreshSplitPseudocodeAndSurviveReopen() async throws {
        let preference = DecompilerBackend.preferred
        let model = Workspace()
        defer {
            model.closeFile()
            DecompilerBackend.preferred = preference
        }
        let (edit, read, reset, unrelated) = try await prepareMemberFixture(model)
        try XCTSkipUnless(model.info?.arch == "arm64", "Uses ARM64 pointer displacements.")
        let original = MemberKey(owner: "WordStats", name: "digitCount")
        let renamed = MemberKey(owner: original.owner, name: "digitTotal")
        let other = MemberKey(owner: "Other", name: original.name)
        model.dock.place(.view(.pseudo), at: .right)
        model.setGraphMode(true)
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        let site = try XCTUnwrap(model.blocks.flatMap(\.instructions).first { $0.pointerMember == original })
        XCTAssertNotEqual(site.address, edit.address)
        var style = CodeStyle(fontSize: 12, dark: false)
        style.arm = true
        let row = style.instruction(site, mnemonicWidth: 16)
        let range = (row.string as NSString).range(of: original.qualifiedName)
        guard range.location != NSNotFound else { return XCTFail(row.string) }
        let hit = try XCTUnwrap(row.graphOperand(at: (CGFloat(NSMaxRange(range)) - 0.5) * style.characterWidth))
        model.selectOperand(at: site.address, token: hit)
        XCTAssertTrue(model.canRename)
        model.perform(.rename)
        XCTAssertEqual(model.dialog, .renameMember(original))
        try await model.edit(XCTUnwrap(model.dialog), text: renamed.name)
        model.dialog = nil
        XCTAssertEqual(model.selectedOperand?.member, renamed)
        XCTAssertNotNil(model.pseudoMembers[renamed], model.pseudocode)
        XCTAssertNil(model.pseudoMembers[original])

        // Force the validation path to use the function entry, even when the
        // selected load or store is in the middle of the function.
        if model.info?.decompilers.contains(.kuna) == true {
            model.selectDecompiler(.kuna)
            for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertTrue(model.canSetType)
        model.performAssemblyAction(.setType, at: site.address)
        XCTAssertEqual(model.dialog, .setMemberType(renamed))
        XCTAssertEqual(model.dialogAddress, edit.address)
        XCTAssertNil(model.structDialog)
        XCTAssertNil(model.typeDialog)
        try await model.edit(XCTUnwrap(model.dialog), text: "int")
        model.dialog = nil
        XCTAssertEqual(model.selectedOperand?.member, renamed)
        XCTAssertEqual(model.address, site.address)
        XCTAssertNotNil(model.pseudoMembers[renamed], model.pseudocode)
        XCTAssertNil(model.pseudoMembers[original])
        model.perform(.xrefs)
        XCTAssertEqual(model.dialog, .memberReferences(renamed))
        let saved = try Database.read(XCTUnwrap(model.databaseURL))
        let fresh = R2Engine()
        defer { fresh.close() }
        let reopened = try await fresh.open(XCTUnwrap(model.binary), restoring: saved)
        XCTAssertEqual(reopened.warnings, [])
        let fieldType = try await fresh.memberType(for: renamed)
        let otherType = try await fresh.memberType(for: other)
        XCTAssertEqual(fieldType, "int")
        XCTAssertEqual(otherType, "unsigned int")
        for backend in reopened.info.decompilers where backend.supportsEditing {
            for function in [edit, read, reset, unrelated] {
                let code = try await fresh.decompile(at: function.address, using: backend)
                let key = function.address == unrelated.address ? other : renamed
                XCTAssertNotNil(code.memberReferences[key], code.code)
                XCTAssertNil(code.memberReferences[original])
            }
        }
    }

    @MainActor
    func testMemberSearchAcrossUnvisitedFunctionsAndAfterTypeEdit() async throws {
        let model = Workspace()
        defer { model.closeFile() }
        let (edit, read, reset, unrelated) = try await prepareMemberFixture(model)
        let info = try XCTUnwrap(model.info)
        let key = MemberKey(owner: "WordStats", name: "digitCount")
        let local = try XCTUnwrap(model.pseudoMembers[key])
        XCTAssertEqual(local.map(\.access), [.write, .read])
        XCTAssertEqual(local.first?.line, local.last?.line)
        XCTAssertNotEqual(local.first?.address, local.last?.address)
        model.selectedVariable = "arg1"
        model.selectedMember = key
        model.perform(.xrefs)
        XCTAssertEqual(model.dialog, .memberReferences(key))
        var results = MemberResults()
        try await model.searchMembers(key) { results = $0 }
        XCTAssertEqual(results.scanned, info.functions.count)
        XCTAssertEqual(results.incomplete, 0)
        XCTAssertFalse(results.hits.contains { $0.function.address == unrelated.address || $0.context.contains("OStack") })
        XCTAssertTrue(results.hits.contains { $0.function.address == reset.address && $0.reference.access == .write })
        let match = try XCTUnwrap(results.hits.first { $0.function.address == read.address })
        XCTAssertEqual(match.reference.access, .read)
        XCTAssertNotNil(match.reference.range(in: match.context))

        model.dialog = nil
        model.jumpToMember(key, hit: match)
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.function?.address, read.address)
        XCTAssertEqual(model.selectedMember, key)
        XCTAssertEqual(model.variableJump?.member, key)
        XCTAssertEqual(model.variableJump?.reference, match.reference)
        XCTAssertEqual(model.address, match.reference.address)
        XCTAssertEqual(model.history.previous.last?.address, edit.address)
        model.perform(.xrefs, at: edit.address)
        XCTAssertEqual(model.dialog, .references)
        model.dialog = nil

        let function = try XCTUnwrap(model.function)
        try await model.applyType(TypeDialog(operation: .function(function), source: ""),
                                  source: "unsigned int \(read.name)(Other *arg1);")
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        try await model.searchMembers(key) { results = $0 }
        XCTAssertFalse(results.hits.contains { $0.function.address == read.address })
        let other = MemberKey(owner: "Other", name: "digitCount")
        try await model.searchMembers(other) { results = $0 }
        XCTAssertTrue(results.hits.contains { $0.function.address == read.address })
        XCTAssertTrue(results.hits.contains { $0.function.address == unrelated.address })
        XCTAssertNil(model.selectedMember)
        XCTAssertNil(model.variableJump)

        model.show(.types)
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        let stats = try XCTUnwrap(model.types?.first { $0.name == key.owner })
        let member = try XCTUnwrap(stats.members.first { $0.key == key })
        XCTAssertEqual(member.offset, 8)
        model.selectedTypeMember = member.key
        model.perform(.xrefs)
        XCTAssertEqual(model.dialog, .memberReferences(key))
        model.dialog = nil
        try await model.searchMembers(key) { results = $0 }
        let firstWrite = try XCTUnwrap(results.hits.first { $0.function.address == edit.address })
        model.jumpToMember(key, hit: firstWrite)
        for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.tab, .pseudo)
        XCTAssertEqual(model.variableJump?.reference, local.first)
    }

    func testShortCStringAndEscapedFormatString() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).c")
        defer { try? FileManager.default.removeItem(at: source) }
        let code = #"""
        #include <stdio.h>
        int main(void) {
            puts("hi");
            puts("Héllø 🔥");
            puts("line\n\"quoted\"");
            return 0;
        }
        """#
        try code.write(to: source, atomically: true, encoding: .utf8)
        let binary = try compileSample(source: source)
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        let graph = try await engine.graph(at: info.entry)
        let strings = graph.flatMap(\.instructions).compactMap(\.stringLiteral)
        XCTAssertTrue(strings.contains("hi"))
        let table = try await engine.strings()
        XCTAssertEqual(table.first { $0.name == "hi" }?.label, "aHi")
        XCTAssertTrue(strings.contains("Héllø 🔥"))
        let multiline = try XCTUnwrap(strings.first { $0.hasPrefix("line") })
        XCTAssertEqual(CodeStyle.quotedLiteral(multiline, limit: 64), #""line\n\"quoted\"""#)
    }

    func testAnnotationsAreSessionLocal() async throws {
        let binary = try compileSample()
        let original = try Data(contentsOf: binary)
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        let helper = try XCTUnwrap(info.functions.first { $0.name.contains("analyze_text") })
        let note = "Hello 🌊 ; @ 0x123 | an annotation"
        try await engine.rename(at: helper.address, to: "count_text")
        try await engine.comment(at: helper.address, text: note)
        let updated = try await engine.listing(at: helper.address)
        XCTAssertEqual(updated.first { $0.address == helper.address }?.comment, note)
        let report = try await engine.query("afi", at: helper.address)
        XCTAssertTrue(report.contains("count_text"))
        try await engine.comment(at: helper.address, text: "")
        let cleared = try await engine.listing(at: helper.address)
        XCTAssertEqual(cleared.first { $0.address == helper.address }?.comment, "")
        engine.close()
        engine.close()
        XCTAssertEqual(try Data(contentsOf: binary), original)
        do {
            _ = try await engine.listing(at: helper.address)
            XCTFail("A closed session cannot accept commands.")
        } catch is CancellationError {}
    }

    func testConsoleRejectsUnsupportedInputBeforeSending() async throws {
        let engine = R2Engine()
        for input in ["", "pd 99999", "px -1", "ii 2", "pd 10; i", "pdf\npx", "i|i", "q"] {
            do {
                _ = try await engine.query(input, at: 0)
                XCTFail("Accepted an unsupported command: \(input)")
            } catch {
                XCTAssertFalse(error is CancellationError, "Input reached the session before validation: \(input)")
            }
        }
    }

    @MainActor
    func testWorkspaceNavigationAndEdits() async throws {
        let binary = try compileSample()
        let saved = binary.appendingPathExtension("adi")
        defer { try? FileManager.default.removeItem(at: saved) }
        let model = Workspace()
        defer { model.closeFile() }
        let info = try await model.engine.open(binary)
        model.info = info
        model.database = try Database(binary: binary)
        model.databaseURL = saved
        model.binary = binary
        model.address = info.entry

        func waitForView() async throws {
            for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(model.loading)
        }

        model.refresh()
        try await waitForView()
        XCTAssertTrue(model.graphVisible)
        XCTAssertEqual(model.blocks.first?.address, info.entry)
        let help = try XCTUnwrap(model.blocks.flatMap(\.instructions).first { $0.stringLiteral == "--help" })
        let target = try XCTUnwrap(help.target)
        XCTAssertEqual(model.destination(for: "aHelp"), Location(address: target, tab: .hex))
        if info.arch == "arm64" {
            XCTAssertEqual(help.opcode, "adrl x1, aHelp")
            let add = try XCTUnwrap(help.secondAddress)
            model.select(add)
            XCTAssertEqual(model.instructionAddress, add)
            XCTAssertEqual(model.displayAddress(add), help.address)
            model.toggleBreakpoint(add)
            XCTAssertEqual(model.debugger.breakpoints, [add])
            model.toggleBreakpoint(help.address)
            XCTAssertTrue(model.debugger.breakpoints.isEmpty)
            model.combineAddresses = false
            try await waitForView()
            XCTAssertEqual(model.displayAddress(add), add)
            XCTAssertTrue(model.line(at: add)?.opcode.hasPrefix("add ") == true)
            model.combineAddresses = true
            try await waitForView()
            XCTAssertEqual(model.displayAddress(add), help.address)
            model.select(info.entry)
        }
        model.follow(help.address)
        try await waitForView()
        XCTAssertEqual(model.tab, .hex)
        XCTAssertEqual(model.address, help.target)
        XCTAssertTrue(model.containsByte(model.address))
        model.move(forward: false)
        try await waitForView()
        XCTAssertTrue(model.graphVisible)
        XCTAssertEqual(model.address, info.entry)
        model.perform(.toggleGraph)
        try await waitForView()
        model.search = "--help"
        model.findNext()
        XCTAssertEqual(model.address, help.address)
        if info.arch == "arm64" {
            model.select(info.entry)
            model.search = "aHelp"
            model.findNext()
            XCTAssertEqual(model.address, help.address)
            model.step(1)
            XCTAssertEqual(model.address, help.address + 8)
        }
        model.search = ""
        let helper = try XCTUnwrap(info.functions.first { $0.name.contains("analyze_text") })
        let call = try XCTUnwrap(model.instructions.first { $0.target == helper.address })
        model.select(call.address)
        model.follow(call.address)
        try await waitForView()
        XCTAssertEqual(model.address, helper.address)
        model.perform(.toggleGraph)
        try await waitForView()
        XCTAssertTrue(model.graphVisible)
        XCTAssertEqual(model.blocks.first?.address, helper.address)
        model.move(forward: false)
        try await waitForView()
        XCTAssertEqual(model.address, call.address)
        model.show(.pseudo)
        try await waitForView()
        XCTAssertTrue(model.lineAddresses.values.contains(call.address))
        model.show(.hex)
        try await waitForView()
        XCTAssertTrue(model.containsByte(call.address))
        model.navigate(to: 0xdeadbeef, in: .hex)
        try await waitForView()
        XCTAssertNotNil(model.viewError)
        model.navigate(to: helper.address)
        try await waitForView()
        model.dialogAddress = helper.address
        try await model.edit(.comment, text: "Check the count")
        try await model.edit(.rename, text: "my_analyzer")
        try await waitForView()
        let db = try Database.read(saved)
        XCTAssertEqual(db.comments[helper.address], "Check the count")
        XCTAssertEqual(db.names[helper.address], "my_analyzer")
        XCTAssertEqual(model.function?.name, "my_analyzer")
        XCTAssertEqual(model.line(at: helper.address)?.comment, "Check the count")
        model.show(.strings)
        model.show(.disassembly)
        try await waitForView()
        XCTAssertNil(model.viewError)
        XCTAssertEqual(model.tab, .disassembly)
    }
}
