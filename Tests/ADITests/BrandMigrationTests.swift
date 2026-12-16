import Foundation
import XCTest
@testable import ADI

final class BrandMigrationTests: XCTestCase {
    func testPreviouslySavedTabAndDockLayout() throws {
        let decoder = JSONDecoder()
        let saved = Data(#"["IDA View-A","Pseudocode-A","Local Types"]"#.utf8)
        XCTAssertEqual(try decoder.decode([Subview].self, from: saved), [.disassembly, .pseudo, .types])
        var dock = DockLayout()
        dock.place(.view(.disassembly), at: .floating)
        let current = String(decoding: try JSONEncoder().encode(dock), as: UTF8.self)
        XCTAssertTrue(current.contains("ADI View-A"))
        let old = current.replacingOccurrences(of: "ADI View-A", with: "IDA View-A")
        XCTAssertEqual(try decoder.decode(DockLayout.self, from: Data(old.utf8)), dock)
        XCTAssertThrowsError(try decoder.decode(Subview.self, from: Data(#""Invalid Tab""#.utf8)))
    }

    func testPreferenceImportIsScopedAndNeverResurrectsClearedRecents() throws {
        let new = "ADITests.\(UUID())", old = "ADITests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: new))
        defer {
            defaults.removePersistentDomain(forName: old)
            defaults.removePersistentDomain(forName: new)
        }
        defaults.setPersistentDomain(["recentFiles": ["/tmp/a"], "savedDesktop": Data([1]),
                                      "NSWindow Frame R2IDA.IDA View-A": "200 100 800 600",
                                      "NSWindow Frame R2IDA.Functions": "210 120 280 600",
                                      "anotherKey": "old"], forName: old)
        defaults.set(Data([2]), forKey: "savedDesktop")
        LegacyPreferences.importOnce(into: defaults, from: old)
        XCTAssertEqual(defaults.stringArray(forKey: "recentFiles"), ["/tmp/a"])
        XCTAssertEqual(defaults.data(forKey: "savedDesktop"), Data([2]))
        XCTAssertEqual(defaults.string(forKey: "NSWindow Frame ADI.ADI View-A"), "200 100 800 600")
        XCTAssertEqual(defaults.string(forKey: "NSWindow Frame ADI.Functions"), "210 120 280 600")
        XCTAssertNil(defaults.string(forKey: "anotherKey"))
        defaults.removeObject(forKey: "recentFiles")
        LegacyPreferences.importOnce(into: defaults, from: old)
        XCTAssertNil(defaults.object(forKey: "recentFiles"))
        XCTAssertEqual(defaults.persistentDomain(forName: old)?["recentFiles"] as? [String], ["/tmp/a"])
    }
}
