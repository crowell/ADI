import XCTest
@testable import ADI

final class TemporaryIdentityTests: XCTestCase {
    private func mapping(_ name: String, _ id: String, _ storage: String, _ pc: String, category: Int = -1) -> String {
        let range = pc.isEmpty ? "" : #"<range space="ram" first="\#(pc)" last="\#(pc)"/>"#
        return """
        <mapsym>
          <symbol name="\(name)" id="\(id)" cat="\(category)"><typeref name="int"/></symbol>
          \(storage)
          <rangelist>\(range)</rangelist>
        </mapsym>
        """
    }

    private func index(_ symbols: [String], extra: String = "") -> [String: TemporaryIdentity] {
        TemporaryIdentity.index(xml: "<result><symbollist>\(symbols.joined())</symbollist>\(extra)</result>")
    }

    private let register = #"<addr space="register" offset="0x4000"/>"#
    private let dynamic = #"<hash val="0x0"/>"#

    func testReusedRegisterDoesNotAliasParametersOrOtherLifetimes() throws {
        let original = index([
            mapping("totals", "1", register, "0x1000007cf", category: 0),
            mapping("iVar1", "2", register, "0x1000007e8"),
            mapping("iVar2", "3", register, "0x10000080c"),
            mapping("local", "4", #"<addr space="stack" offset="0xfffffffffffffff0"/>"#, "0x1000007e8")
        ])
        XCTAssertEqual(Set(original.keys), ["iVar1", "iVar2"])
        let id = try XCTUnwrap(original["iVar1"])
        XCTAssertEqual(id.description, "Register · 0x1000007E8")
        XCTAssertNotEqual(id, original["iVar2"])
        let renamed = mapping("pVar7", "0x77", #"<addr offset="16384" space="register"/>"#, "0X01000007E8")
        let restored = try JSONDecoder().decode(TemporaryIdentity.self, from: JSONEncoder().encode(id))
        XCTAssertEqual(restored, index([renamed])["pVar7"])
    }

    func testHashLocalsAndOrderedJoinPieces() throws {
        let join = #"<addr space="join" piece1="register:0x4008:4" piece2="register:0x4000:8"/>"#
        let reversed = #"<addr space="join" piece2="register:0x4008:4" piece1="register:0x4000:8"/>"#
        let locals = index([
            mapping("puVar1", "1", dynamic, "0x694"),
            mapping("c", "2", dynamic, "0x69C"),
            mapping("totals", "3", join, "0x694"),
            mapping("other", "4", reversed, "0x694")
        ])
        XCTAssertEqual(Set(locals.values).count, 4)
        XCTAssertEqual(locals["puVar1"]?.description, "Temporary · 0x694")
        let canonical = #"<addr space="join" piece2="register:16384:8" piece1="register:16392:4"/>"#
        XCTAssertEqual(try XCTUnwrap(locals["totals"]), index([mapping("v", "5", canonical, "1684")])["v"])
    }

    private func colliding(_ ids: [String], _ refs: [String], secondPC: String) -> [String: TemporaryIdentity] {
        let symbols = [mapping("a", ids[0], dynamic, "0x110"), mapping("b", ids[1], dynamic, "0x110")]
        return index(symbols, extra: """
        <ast><block>
          <op code="7"><seqnum space="ram" offset="0x120"/><addr ref="\(refs[0])"/></op>
          <op code="7"><seqnum space="ram" offset="\(secondPC)"/><addr ref="\(refs[1])"/><addr ref="\(refs[0])"/></op>
          <op code="5"><seqnum space="ram" offset="0x140"/><void/><addr ref="\(refs[1])"/></op>
        </block></ast>
        <highlist>
          <high class="local" symref="\(ids[1])"><addr ref="\(refs[1])"/></high>
          <high class="local" symref="\(ids[0])"><addr ref="\(refs[0])"/></high>
        </highlist>
        """)
    }

    func testSameLocationUsesDefiningOperationsOnly() throws {
        let first = colliding(["1", "2"], ["0x10", "0x11"], secondPC: "0x124")
        let second = colliding(["9", "8"], ["0x11", "0x10"], secondPC: "292")
        XCTAssertEqual(first.count, 2)
        XCTAssertNotEqual(first["a"], first["b"])
        XCTAssertEqual(first, second)
        // Reading one local as an input or in a void operation cannot disambiguate them.
        XCTAssertTrue(colliding(["1", "2"], ["3", "4"], secondPC: "0x120").isEmpty)
    }

    func testUnresolvedNamesAndLocationsAreExcluded() {
        let ambiguous = [
            mapping("a", "1", register, "0x100"),
            mapping("b", "2", register, "0x100"),
            mapping("c", "3", dynamic, ""),
            mapping("d", "4", dynamic, "0x104"),
            mapping("d", "5", dynamic, "0x108")
        ]
        XCTAssertTrue(index(ambiguous).isEmpty)
        XCTAssertTrue(TemporaryIdentity.index(xml: "<result><symbollist>").isEmpty)
    }
}
