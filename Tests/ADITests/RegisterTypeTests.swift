import Foundation
import XCTest
@testable import ADI

extension EngineTests {
    @MainActor
    func testRegisterTypeFromAssemblyReachesPseudocodeAndSurvivesReopen() async throws {
        let binary = try compileSample().resolvingSymlinksInPath()
        let document = binary.appendingPathExtension("adi")
        addTeardownBlock { try? FileManager.default.removeItem(at: document) }
        let model = Workspace()
        defer { model.closeFile() }
        let info = try await model.engine.open(binary)
        try XCTSkipUnless(info.arch == "arm64", "Exercises the ARM64 WordCount register assignments.")
        let function = try XCTUnwrap(info.functions.first { $0.name == "sym._count_char" })
        let start = function.address
        model.info = info
        model.binary = binary
        model.database = try Database(binary: binary)
        model.databaseURL = document
        model.address = start

        @MainActor func waitForView() async throws {
            for _ in 0..<500 where model.loading { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(model.loading)
            XCTAssertNil(model.viewError)
            XCTAssertNil(model.failure)
        }

        model.setGraphMode(true)
        try await waitForView()
        try await model.applyType(TypeDialog(operation: .add, source: ""),
            source: "struct WordStats { unsigned int words; unsigned int letters; unsigned int digitCount; };")
        try await waitForView()
        let graph = model.blocks.flatMap(\.instructions)
        let load = try XCTUnwrap(graph.first { AssemblyOperands($0, arm: true).display == "LDR W8, [X9, 8]" })
        let parts = AssemblyOperands(load, arm: true).parts
        let base = try XCTUnwrap(parts.first { $0.kind == .register && $0.token.text == "X9" }?.token)
        model.selectOperand(at: load.address, token: AssemblyToken(text: "X7"))
        XCTAssertFalse(model.canSetType, "A stale token must not open a prototype editor.")
        model.selectOperand(at: load.address, token: base)
        XCTAssertTrue(model.canSetType)
        XCTAssertFalse(model.canRename)
        model.perform(.setType)
        XCTAssertNil(model.typeDialog)
        let dialog = try XCTUnwrap(model.structDialog)
        XCTAssertEqual(dialog.function.address, start)
        XCTAssertFalse(dialog.isFrame)
        let selection = try XCTUnwrap(dialog.register)
        XCTAssertEqual(selection, RegisterSelection(name: "X9", address: load.address))
        let target = try await model.engine.registerTypeTarget(at: start, selection: selection)
        XCTAssertEqual(target.storage, .parameter(0))

        // The preceding spill reload has been optimized out of the pseudocode.
        let reload = try XCTUnwrap(graph.first { $0.address + 4 == load.address })
        XCTAssertEqual(AssemblyOperands(reload, arm: true).display, "LDR X9, [var_8h]")
        let definition = RegisterSelection(name: "X9", address: reload.address)
        let alias = try await model.engine.registerTypeTarget(at: start, selection: definition)
        XCTAssertEqual(alias.storage, target.storage)

        // The same physical register carries the incoming pointer and then a
        // new temporary containing the return value of is_digit.
        let spill = try XCTUnwrap(graph.first { AssemblyOperands($0, arm: true).display == "STR X0, [var_8h]" })
        let branch = try XCTUnwrap(graph.first { AssemblyOperands($0, arm: true).display.hasPrefix("CBZ W0,") })
        let incoming = try await model.engine.registerTypeTarget(at: start,
            selection: RegisterSelection(name: "X0", address: spill.address))
        let result = try await model.engine.registerTypeTarget(at: start,
            selection: RegisterSelection(name: "W0", address: branch.address))
        XCTAssertEqual(incoming.storage, target.storage)
        XCTAssertEqual(result.storage, .temporary)
        XCTAssertNotNil(result.binding)

        try await model.setStructure("WordStats *", on: target, in: function)
        model.structDialog = nil
        try await waitForView()
        let field = MemberKey(owner: "WordStats", name: "digitCount")
        XCTAssertEqual(model.address, load.address)
        XCTAssertEqual(model.selectedOperand, base)
        XCTAssertEqual(model.line(at: load.address)?.pointerMember, field)
        model.show(.pseudo)
        try await waitForView()
        XCTAssertTrue(model.pseudocode.contains("\(target.name)->digitCount"), model.pseudocode)
        model.setGraphMode(false)
        try await waitForView()
        let store = try XCTUnwrap(model.instructions.first {
            function.contains($0.address) && $0.type == "store" && $0.pointerMember == field
        })
        model.selectOperand(at: store.address, token: base)
        model.performAssemblyAction(.setType, at: store.address)
        let write = try XCTUnwrap(model.structDialog?.register)
        XCTAssertEqual(write, RegisterSelection(name: "X9", address: store.address))
        model.structDialog = nil

        let edits = try XCTUnwrap(Database.read(document).typeEdits)
        XCTAssertEqual(Array(edits.signatures.keys), [start])
        XCTAssertTrue((edits.temporaryTypes ?? []).isEmpty)
        let fresh = R2Engine()
        defer { fresh.close() }
        var reopened = try await fresh.open(binary)
        let warnings = await fresh.restoreTypes(edits, info: &reopened)
        XCTAssertEqual(warnings, [])
        let restored = try await fresh.registerTypeTarget(at: start, selection: write)
        XCTAssertEqual(restored.storage, target.storage)
        XCTAssertEqual(restored.type, "WordStats *")
        let code = try await fresh.decompile(at: start).code
        XCTAssertTrue(code.contains("\(target.name)->digitCount"), code)
        let listing = try await fresh.listing(at: start)
        XCTAssertEqual(listing.first { $0.address == store.address }?.pointerMember, field)
    }
}

final class RegisterTypeTests: XCTestCase {
    func testRegisterTypeRejectsClobberedAmbiguousAndUnrelatedRegisters() {
        // The single surviving LOAD uses arg1 as its address. The original
        // register reload can only inherit this identity along a safe path.
        let xml = """
        <result><function><function name="read" size="12">
          <addr space="ram" offset="0x1000"/>
          <localdb><scope><symbollist><mapsym>
            <symbol name="arg1" id="0x7" cat="0" index="0x0"/>
            <addr space="register" offset="0x4000"/>
          </mapsym></symbollist></scope></localdb>
          <ast><varnodes>
            <addr space="register" offset="0x4000" size="8" ref="0xd4" input="true"/>
            <addr space="register" offset="0x4040" size="4" ref="0x53"/>
          </varnodes><block index="0">
            <rangelist><range space="ram" first="0x1000" last="0x1008"/></rangelist>
            <op code="2"><seqnum space="ram" offset="0x1008" uniq="0x1"/>
              <addr ref="0x53"/><spaceid name="ram"/><addr ref="0xd4"/>
            </op>
          </block></ast>
          <highlist><high repref="0xd4" class="param" symref="0x7"><addr ref="0xd4"/></high></highlist>
        </function></function></result>
        """
        let targets = [TypeTarget(name: "arg1", type: "int *", storage: .parameter(0))]
        func resolve(_ name: String, at address: UInt64, middle: String = "nop", type: String = "nop",
                     load: String = "ldr w8, [x9]") -> TypeTarget? {
            let rows: [[String: Any]] = [
                ["addr": 0x1000, "size": 4, "type": "load", "opcode": "ldr x9, [sp, 8]"],
                ["addr": 0x1004, "size": 4, "type": type, "opcode": middle],
                ["addr": 0x1008, "size": 4, "type": "load", "opcode": load]
            ]
            return RegisterSelection(name: name, address: address).resolve(xml: xml, targets: targets, rows: rows)
        }
        XCTAssertEqual(resolve("X9", at: 0x1008)?.storage, .parameter(0))
        XCTAssertEqual(resolve("X9", at: 0x1000)?.storage, .parameter(0))
        XCTAssertNil(resolve("W8", at: 0x1008))
        XCTAssertNil(resolve("X9", at: 0x1008, load: "ldr x9, [x9]"))
        XCTAssertNil(resolve("X9", at: 0x1008, load: "ldr w8, [x9, 8]"))
        XCTAssertNil(resolve("X9", at: 0x1000, middle: "mov w9, w1", type: "mov"))
        XCTAssertNil(resolve("X9", at: 0x1000, middle: "bl 0x2000", type: "call"))
        XCTAssertNil(resolve("X9", at: 0x1000, middle: "b 0x1008", type: "jmp"))
    }
}
