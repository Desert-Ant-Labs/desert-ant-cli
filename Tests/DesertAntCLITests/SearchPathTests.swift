import XCTest
@testable import DesertAntCLI

final class SearchPathTests: XCTestCase {
    func testFindSkipsFoldersWithoutTheCommand() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("da-path-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let empty = base.appendingPathComponent("empty"), bin = base.appendingPathComponent("bin")
        for dir in [empty, bin] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }

        // On Windows, npm installs both files, and only npm.cmd runs there.
        for name in ["npm", "npm.cmd"] {
            let file = bin.appendingPathComponent(name)
            try Data().write(to: file)
            #if !os(Windows)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            #endif
        }
        #if os(Windows)
        let separator = ";", expected = "npm.cmd"
        #else
        let separator = ":", expected = "npm"
        #endif
        let path = [empty.path, bin.path].joined(separator: separator)

        let found = try XCTUnwrap(SearchPath.find("npm", in: path))
        XCTAssertEqual(URL(fileURLWithPath: found).lastPathComponent, expected)
        XCTAssertTrue(FileManager.default.fileExists(atPath: found))
        XCTAssertNil(SearchPath.find("missing", in: path))
    }
}
