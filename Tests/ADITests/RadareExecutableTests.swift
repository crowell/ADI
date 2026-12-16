import Foundation
import XCTest
@testable import ADI

final class RadareExecutableTests: XCTestCase {
    func testCustomInstallAndFinderFallback() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("ADI test " + UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        func fixture(_ path: String) throws -> URL {
            let url = root.appending(path: path)
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }
        let user = try fixture(".local/bin/r2")
        let shell = try fixture("custom bin/r2")
        let explicit = try fixture("other/radare2")
        var environment = ["PATH": ":.:bin:" + shell.deletingLastPathComponent().path]
        XCTAssertEqual(try RadareExecutable.locate(in: [:], home: root).path, user.path)
        XCTAssertEqual(try RadareExecutable.locate(in: environment, home: root).path, shell.path)
        environment["ADI_R2"] = explicit.path
        XCTAssertEqual(try RadareExecutable.locate(in: environment, home: root).path, explicit.path)
        for invalid in ["./r2", root.path, root.appending(path: "missing").path] {
            environment["ADI_R2"] = invalid
            XCTAssertThrowsError(try RadareExecutable.locate(in: environment, home: root))
        }
    }
}
