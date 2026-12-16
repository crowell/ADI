import XCTest
@testable import ADI

final class MemberReferenceTests: XCTestCase {
    private let key = MemberKey(owner: "WordStats", name: "digitCount")

    func testRenameMemberPreservesArraysPointersAndTypeNames() throws {
        let input = try LocalDeclaration("union Record { const char *text[16]; struct Record *Record; };")
        let edited = try input.renamingMember("Record", to: "next").renamingMember("text", to: "labels")
        XCTAssertEqual(edited.source, """
        union Record {
            const char * labels[16];
            struct Record * next;
        };
        """)
        XCTAssertThrowsError(try edited.renamingMember("next", to: "labels"))
        XCTAssertThrowsError(try edited.renamingMember("next", to: ""))
        XCTAssertThrowsError(try edited.renamingMember("missing", to: "count"))
    }

    func testMemberOwnershipFollowsOnlyRecordAliases() {
        let owners = MemberOwners(aliases: ["Counts": "type_01", "Stats": "struct Counts",
                                            "Other": "type_02", "Pointer": "Counts *"])
        XCTAssertEqual(owners.related(to: "Stats"), ["type_01", "Counts", "Stats"])
        XCTAssertEqual(owners.related(to: "type_01"), owners.related(to: "Counts"))
        XCTAssertEqual(owners.related(to: "Other"), ["Other", "type_02"])
    }

    func testMemberAccessKindsAndFilters() {
        func access(_ before: String, _ after: String, operation: String? = nil) -> VariableReference.Access {
            MemberKey.access(before: before, after: after, operation: operation)
        }
        XCTAssertEqual(access("a->", " = 1;"), .write)
        XCTAssertEqual(access("a->", " == 1;"), .read)
        XCTAssertEqual(access("a->", " += 1;"), .modify)
        XCTAssertEqual(access("a->", "++;"), .modify)
        XCTAssertEqual(access("++stats[i].", ";"), .modify)
        XCTAssertEqual(access("return &stats[i].", ";"), .address)
        XCTAssertEqual(access("mask & stats[i].", ";"), .read)
        XCTAssertEqual(access("a->", "->field = 1;"), .read)
        XCTAssertEqual(access("a->", "[i] = 1;"), .write)
        XCTAssertEqual(access("a->", "[i] = 1;", operation: "read"), .read)
        XCTAssertEqual(access("a->", "", operation: "write"), .write)
        XCTAssertTrue(AccessFilter.all.includes(.address))
        XCTAssertFalse(AccessFilter.reads.includes(.address))
        XCTAssertFalse(AccessFilter.reads.includes(.write))
        XCTAssertFalse(AccessFilter.writes.includes(.read))
        XCTAssertTrue(AccessFilter.reads.includes(.modify))
        XCTAssertTrue(AccessFilter.writes.includes(.modify))
    }

    func testScopedUTF8TokensAndOperatorAddresses() throws {
        let source = "\n/* 🧩 */ p->digitCount = q->digitCount; // p->digitCount\n"
        let bytes = Data(source.utf8)
        let first = try XCTUnwrap(bytes.range(of: Data(key.name.utf8)))
        let second = try XCTUnwrap(bytes.range(of: Data(key.name.utf8), in: first.upperBound..<bytes.count))
        func field(_ range: Range<Int>, owner: String) -> [String: Any] {
            ["name": key.name, "owner": owner, "start": range.lowerBound, "end": range.upperBound]
        }
        let fields = [field(first, owner: key.owner), field(second, owner: "Other"),
                      field(second, owner: "Other"), field(0..<1, owner: key.owner)]
        let code = DecompiledFunction(source: source, annotations: [
            ["type": "offset", "offset": 0xa0, "start": 1, "end": second.upperBound],
            ["type": "offset", "offset": 0x98, "start": second.lowerBound - 2, "end": second.lowerBound]
        ], fields: fields)
        let write = try XCTUnwrap(code.memberReferences[key]?.first)
        let read = try XCTUnwrap(code.memberReferences[MemberKey(owner: "Other", name: key.name)]?.first)
        XCTAssertEqual(code.memberReferences.values.flatMap { $0 }.count, 2)
        XCTAssertEqual(write.address, 0xa0)
        XCTAssertEqual(read.address, 0x98)
        XCTAssertEqual(write.access, .write)
        XCTAssertEqual(read.access, .read)
        XCTAssertEqual(write.column, "/* 🧩 */ p->".utf16.count)
        XCTAssertNotNil(read.range(in: code.code))
        XCTAssertFalse(code.hasMemberMetadata)
    }

    @MainActor
    func testCancelledSearchResumesAndCachesOtherMembers() async throws {
        let functions = (0..<4).map { FunctionInfo(address: UInt64($0), name: "f\($0)", size: 1, signature: "") }
        let index = MemberIndex()
        var code = DecompiledFunction(code: "p->digitCount;", lineAddresses: [:])
        code.hasMemberMetadata = true
        code.memberReferences[key] = [VariableReference(name: key.name, line: 0, column: 3, address: nil, access: .read)]
        var loads = [UInt64]()
        var results = MemberResults()
        do {
            try await index.search(MemberKey(owner: "Other", name: key.name), in: functions) { function in
                if function.address == 1 { throw CancellationError() }
                loads.append(function.address)
                return FunctionMembers(code, in: function)
            } update: { results = $0 }
            XCTFail("Cancellation should stop the scan")
        } catch is CancellationError {}
        XCTAssertTrue(results.hits.isEmpty)
        try await index.search(key, in: functions) { function in
            loads.append(function.address)
            if function.address == 2 { throw CocoaError(.fileReadUnknown) }
            return FunctionMembers(code, in: function)
        } update: { results = $0 }
        XCTAssertEqual(loads, [0, 1, 2, 3])
        XCTAssertEqual(results.hits.map(\.function.address), [0, 1, 3])
        XCTAssertEqual(results.incomplete, 1)
        XCTAssertEqual(results.scanned, 4)
        XCTAssertFalse(results.searching)
        try await index.search(key, in: functions) { _ in
            XCTFail("An indexed function was decompiled again")
            throw CancellationError()
        } update: { results = $0 }
        XCTAssertEqual(results.hits.count, 3)
    }
}
