import AppKit
import XCTest
@testable import ADI

final class AboutTests: XCTestCase {
    @MainActor
    func testSwiftPackageAboutPanelUsesTheProjectIconAndVersion() async throws {
        let bundle = Bundle(for: AboutTests.self)
        try XCTSkipUnless(bundle.bundleURL.path.contains("/.build/"), "Requires a SwiftPM build directory")
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "App")
        let data = try Data(contentsOf: source.appending(path: "Info.plist"))
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let options = AboutADI.options(for: bundle)
        XCTAssertEqual(options[.applicationName] as? String, "ADI")
        XCTAssertEqual(options[.applicationVersion] as? String, try XCTUnwrap(info["CFBundleShortVersionString"] as? String))
        XCTAssertEqual(options[.version] as? String, try XCTUnwrap(info["CFBundleVersion"] as? String))
        let logo = try XCTUnwrap(options[.applicationIcon] as? NSImage)
        XCTAssertTrue(logo.isValid)
        XCTAssertTrue(logo.representations.contains { $0.pixelsWide >= 128 && $0.pixelsWide == $0.pixelsHigh })
    }
}
