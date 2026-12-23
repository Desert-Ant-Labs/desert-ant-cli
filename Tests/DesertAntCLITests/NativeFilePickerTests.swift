import XCTest
@testable import DesertAntCLI

final class NativeFilePickerTests: XCTestCase {
    func testEscapeAppleScriptString() {
        XCTAssertEqual(
            NativeFilePicker.escapeAppleScriptString(#"Pick "My\Folder"\nnow"#),
            #"Pick \"My\\Folder\"\\nnow"#
        )
        XCTAssertEqual(
            NativeFilePicker.escapeAppleScriptString("Line 1\nLine 2\rDone"),
            "Line 1 Line 2 Done"
        )
    }

    func testParsePickedPathsHandlesMultipleAndSpaces() {
        let raw = "/Users/alex/My Photos/shot 1.png\n/Users/alex/Notes/spec.md\r\n\n"
        XCTAssertEqual(
            NativeFilePicker.parsePickedPaths(raw),
            ["/Users/alex/My Photos/shot 1.png", "/Users/alex/Notes/spec.md"]
        )
        XCTAssertEqual(NativeFilePicker.parsePickedPaths(""), [])
        XCTAssertEqual(NativeFilePicker.parsePickedPaths("\n\r\n"), [])
    }

    func testSplitShellPathsHandlesDroppedTerminalPaths() {
        let input = #"/Users/alex/My\ Photos/shot\ 1.png '/tmp/draft note.md' "/tmp/spec v2.txt""#
        XCTAssertEqual(
            NativeFilePicker.splitShellPaths(input),
            ["/Users/alex/My Photos/shot 1.png", "/tmp/draft note.md", "/tmp/spec v2.txt"]
        )
        XCTAssertEqual(NativeFilePicker.splitShellPaths("   "), [])
    }

    func testFormatDisplayPathCollapsesHome() {
        let home = URL(fileURLWithPath: userHomeDirectory(), isDirectory: true).resolvingSymlinksInPath().path
        XCTAssertEqual(NativeFilePicker.formatDisplayPath(home), "~")
        XCTAssertEqual(NativeFilePicker.formatDisplayPath(home + "/"), "~")
        let sub = home + "/Projects/Demo/"
        let formatted = NativeFilePicker.formatDisplayPath(sub)
        XCTAssertTrue(formatted.hasPrefix("~") && formatted.hasSuffix("Demo"), "got \(formatted)")
        XCTAssertEqual(NativeFilePicker.formatDisplayPath("/tmp/example/"), "/tmp/example")
    }

    func testListDirectoriesFiltersHiddenAndSecretFoldersAndMarksGit() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("da-dirpick-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let alpha = root.appendingPathComponent("Alpha", isDirectory: true)
        let beta = root.appendingPathComponent("Beta", isDirectory: true)
        let hidden = root.appendingPathComponent(".ssh", isDirectory: true)
        let denied = root.appendingPathComponent("node_modules", isDirectory: true)
        let plainFile = root.appendingPathComponent("README.md")

        try fm.createDirectory(at: alpha.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: beta, withIntermediateDirectories: true)
        try fm.createDirectory(at: hidden, withIntermediateDirectories: true)
        try fm.createDirectory(at: denied, withIntermediateDirectories: true)
        try? fm.createSymbolicLink(at: root.appendingPathComponent("sneaky-link"), withDestinationURL: hidden)
        try Data("hello".utf8).write(to: plainFile)

        let activeScope = try WorkspaceScope(directory: beta.path, writable: true)
        let listing = try NativeFilePicker.listDirectories(at: root.path, currentWorkspace: activeScope)

        XCTAssertTrue(listing.canConnectWritable)
        XCTAssertNotNil(listing.parentPath)
        XCTAssertFalse(listing.breadcrumbs.isEmpty)
        XCTAssertEqual(listing.directories.map(\.name), ["Alpha", "Beta"])
        XCTAssertEqual(listing.directories[0].hasGit, true)
        XCTAssertEqual(listing.directories[0].isCurrent, false)
        XCTAssertEqual(listing.directories[1].hasGit, false)
        XCTAssertEqual(listing.directories[1].isCurrent, true)

        let homeListing = try NativeFilePicker.listDirectories(at: "~", currentWorkspace: nil)
        XCTAssertEqual(homeListing.currentPath, "~")
        XCTAssertFalse(homeListing.canConnectWritable)
    }

    func testRecentFoldersTrackSaveDeduplicateAndSurviveClear() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("da-recent-\(UUID().uuidString)", isDirectory: true)
        let dirA = tmp.appendingPathComponent("ProjectA", isDirectory: true)
        let dirB = tmp.appendingPathComponent("ProjectB", isDirectory: true)
        let cfgURL = tmp.appendingPathComponent("workspace.json")
        let recentURL = tmp.appendingPathComponent("recent-workspaces.json")
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let scopeA = try WorkspaceConfig.save(path: dirA.path, writable: true, createIfMissing: false, to: cfgURL)
        let scopeB = try WorkspaceConfig.save(path: dirB.path, writable: true, createIfMissing: false, to: cfgURL)

        let recentsWhileActive = WorkspaceConfig.recentFolders(current: scopeB, recentURL: recentURL, limit: 6)
        XCTAssertEqual(recentsWhileActive.first?.displayName, "ProjectB")
        XCTAssertEqual(recentsWhileActive.first?.isCurrent, true)
        XCTAssertTrue(recentsWhileActive.contains { $0.displayName == "ProjectA" && !$0.isCurrent })

        // Disconnecting active workspace keeps recent folders available for quick reconnect.
        WorkspaceConfig.clear(at: cfgURL)
        XCTAssertNil(WorkspaceConfig.load(from: cfgURL))
        let recentsAfterClear = WorkspaceConfig.recentFolders(current: nil, recentURL: recentURL, limit: 6)
        XCTAssertEqual(recentsAfterClear.prefix(2).map(\.displayName), ["ProjectB", "ProjectA"])
        XCTAssertEqual(scopeA.displayName, "ProjectA")
    }

    func testServeUISaveUploadClassifiesExtensionlessTextAndBinaryCleanly() throws {
        let makefile = try ServeUI.saveUpload(
            data: Data("all:\n\techo hello\n".utf8),
            contentType: "application/octet-stream",
            originalName: "Makefile"
        )
        defer { try? FileManager.default.removeItem(atPath: makefile.path) }
        XCTAssertEqual(makefile.kind, "text")
        XCTAssertEqual(makefile.displayName, "Makefile")
        XCTAssertTrue(makefile.textContent?.contains("echo hello") == true)

        let binary = try ServeUI.saveUpload(
            data: Data([0x00, 0xFF, 0x01, 0x02, 0x03]),
            contentType: "application/octet-stream",
            originalName: "blob.unknownext"
        )
        defer { try? FileManager.default.removeItem(atPath: binary.path) }
        XCTAssertEqual(binary.kind, "file")
        XCTAssertNil(binary.textContent)
        XCTAssertTrue(binary.filename.hasSuffix(".bin"))
    }
}
