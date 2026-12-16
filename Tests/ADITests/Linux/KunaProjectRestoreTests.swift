#if os(Linux)
import Foundation
import XCTest
@testable import ADI

final class KunaProjectRestoreTests: XCTestCase {
    func testImportedMemberEditsSurviveProjectReopenAndUndo() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["ADI_KUNA"] != nil, let sample = env["ADI_SAMPLE"] else {
            throw XCTSkip("Set ADI_KUNA and ADI_SAMPLE to test the WordCount debug types.")
        }
        let binary = URL(fileURLWithPath: sample)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".rprj")
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = R2Engine()
        defer { engine.close() }
        let info = try await engine.open(binary)
        let words = try XCTUnwrap(info.functions.first { $0.displayName == "count_words" })
        let old = MemberKey(owner: "Counts", name: "digits")
        let key = MemberKey(owner: old.owner, name: "digitCount")
        let typed = try await engine.setMemberType("float", for: old, edits: TypeEdits())
        let renamed = try await engine.renameMember(old, to: key.name, edits: typed.edits)
        var document = try Database(binary: binary)
        document.typeEdits = renamed.edits
        let writer = try await engine.saveAs(file, edits: document)
        defer { writer.close() }

        let fresh = R2Engine()
        defer { fresh.close() }
        let opened = try await fresh.openDocument(file)
        XCTAssertEqual(opened.warnings, [])
        let edits = try XCTUnwrap(opened.edits.typeEdits)
        XCTAssertEqual(edits, renamed.edits)
        let code = try await fresh.decompile(at: words.address, using: .kuna)
        XCTAssertTrue(code.code.contains(".digitCount = 0.0f"), code.code)
        XCTAssertNil(code.memberReferences[old])
        XCTAssertNotNil(code.memberReferences[key])

        let reset = try await fresh.setMemberType("unsigned int", for: key, edits: edits)
        XCTAssertNil(reset.edits.importedMemberTypes)
        let untyped = try await fresh.decompile(at: words.address, using: .kuna)
        XCTAssertTrue(untyped.code.contains(".digitCount = 0;"), untyped.code)
        let original = try await fresh.renameMember(key, to: old.name, edits: reset.edits)
        XCTAssertNil(original.edits.importedMemberEdits)
        let reverted = try await fresh.decompile(at: words.address, using: .kuna)
        XCTAssertNotNil(reverted.memberReferences[old])
    }
}
#endif
