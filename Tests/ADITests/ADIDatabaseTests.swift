import XCTest
@testable import ADI

final class ADIDatabaseTests: XCTestCase {
    func testStorageDigestIsTheSameOnBothPlatforms() {
        let digest = analysisDigest(Data("abc".utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    private func fixture() throws -> (URL, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let binary = folder.appendingPathComponent("input")
        try Data([1, 2, 3]).write(to: binary)
        return (folder, binary)
    }

    func testExplicitDocumentsPreserveTheirDestinationAndIdentity() throws {
        let (folder, binary) = try fixture()
        var edits = try Database(binary: binary)
        edits.comments[0x123] = "Count"
        let documents = ["saved.ADI", "legacy.R2iDA"].map { folder.appendingPathComponent($0) }
        for url in documents {
            try edits.save(to: url)
            let opened = try Database.open(url, in: folder)
            XCTAssertEqual(opened.binary, binary)
            XCTAssertEqual(opened.edits, edits)
            XCTAssertEqual(opened.documentURL, url)
        }
        try Data([1, 2, 3, 4]).write(to: binary)
        for url in documents {
            XCTAssertThrowsError(try Database.open(url, in: folder)) { error in
                guard case DatabaseError.changed = error else { return XCTFail("Unexpected error \(error)") }
            }
        }
    }

    func testLegacyAutosaveIsReadOnlyAndNewEditsTakePriority() throws {
        let (folder, binary) = try fixture()
        var old = try Database(binary: binary)
        old.names[1] = "old_name"
        let legacy = old.localURL(in: folder, legacy: true)
        let current = old.localURL(in: folder)
        XCTAssertEqual(legacy.deletingLastPathComponent().path, folder.appending(path: "R2IDA/Databases").path)
        XCTAssertEqual(legacy.pathExtension, "r2ida")
        XCTAssertEqual(current.deletingLastPathComponent().path, folder.appending(path: "ADI/Databases").path)
        XCTAssertEqual(current.pathExtension, "adi")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try old.save(to: legacy)
        let original = try Data(contentsOf: legacy)

        var opened = try Database.open(binary, in: folder)
        XCTAssertNil(opened.documentURL)
        XCTAssertEqual(opened.edits, old)
        XCTAssertNil(opened.edits.stringNames)
        XCTAssertNil(opened.edits.variableNames)
        XCTAssertFalse(FileManager.default.fileExists(atPath: current.path))
        opened.edits.names[1] = "new_name"
        opened.edits.stringNames = [2: "flagHelp"]
        opened.edits.setVariableNames([.init(storage: .parameter(0), name: "stats")], at: 1)
        try opened.edits.saveLocal(in: folder)
        XCTAssertEqual(try Database.open(binary, in: folder).edits, opened.edits)
        XCTAssertEqual(try Data(contentsOf: legacy), original)

        try Data([0]).write(to: binary)
        XCTAssertTrue(try Database.open(binary, in: folder).edits.names.isEmpty)
        XCTAssertNil(try Database.open(binary, in: folder).edits.stringNames)
        XCTAssertNil(try Database.open(binary, in: folder).edits.variableNames)
    }

    func testUnrelatedADIFilesNeverBecomeSaveDestinations() throws {
        let (folder, binary) = try fixture()
        let input = binary.appendingPathExtension("adi")
        for bytes in [Data([0xcf, 0xfa, 0xed, 0xfe]), Data("{}".utf8)] {
            try bytes.write(to: input)
            var opened = try Database.open(input, in: folder)
            XCTAssertEqual(opened.binary, input)
            XCTAssertNil(opened.documentURL)
            opened.edits.names[1] = "renamed"
            try opened.edits.saveLocal(in: folder)
            XCTAssertEqual(try Data(contentsOf: input), bytes)
            XCTAssertEqual(try Database.open(input, in: folder).edits, opened.edits)
        }
    }
}
