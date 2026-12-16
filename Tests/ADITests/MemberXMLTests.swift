import XCTest
@testable import ADI

final class MemberXMLTests: XCTestCase {
    func testExactOffsetsForDifferentOwnersOnOneLine() throws {
        let xml = """
        <result><function><field name="Noise" off="4">digits</field></function><code>
        <function>
          <break indent="4"/>
          <statement>
            <comment>/* 🧩 p-&gt;digits */</comment><syntax> </syntax>
            <variable>p</variable><op>-&gt;</op>
            <field name="WordStats" id="0xff" off="8" opref="0x9b">digits</field>
            <syntax> </syntax><op>=</op><syntax> </syntax>
            <variable>other</variable><op>.</op>
            <field name="Other" off="0x10">digits</field><syntax>;</syntax>
          </statement>
          <break indent="0"/>
        </function></code></result>
        """
        let prefix = "\n    /* 🧩 p->digits */ p->"
        let suffix = prefix + "digits = other."
        let fields = try XCTUnwrap(MemberXML.fields(in: xml, source: suffix + "digits;\n\n"))
        XCTAssertEqual(fields.compactMap { $0["owner"] as? String }, ["WordStats", "Other"])
        XCTAssertEqual(fields.compactMap { $0["offset"] as? Int }, [8, 16])
        XCTAssertEqual(fields.compactMap { $0["name"] as? String }, ["digits", "digits"])
        XCTAssertEqual(fields.compactMap { $0["start"] as? Int }, [prefix.utf8.count, suffix.utf8.count])
        XCTAssertEqual(fields.compactMap { $0["end"] as? Int }, [prefix.utf8.count + 6, suffix.utf8.count + 6])
    }

    func testUnknownOwnersAndMissingOrInconsistentMarkup() {
        let xml = #"<code><variable>p</variable><op>.</op><field name="WordStats" off="8">digits</field></code>"#
        XCTAssertNil(MemberXML.fields(in: "<result/>", source: "p.digits"))
        XCTAssertNil(MemberXML.fields(in: xml, source: "q.digits"))
        XCTAssertNil(MemberXML.fields(in: xml, source: "p.digits2"))
        XCTAssertNil(MemberXML.fields(in: xml, source: ""))
        XCTAssertNil(MemberXML.fields(in: #"<code><break indent="-1"/><field name="T">x</field></code>"#, source: "\nx"))
        XCTAssertEqual(MemberXML.fields(in: "<code><field>digits</field></code>", source: "digits")?.count, 0)
        XCTAssertEqual(MemberXML.fields(in: "<code><comment>p.digits</comment></code>", source: "p.digits")?.count, 0)
    }
}
