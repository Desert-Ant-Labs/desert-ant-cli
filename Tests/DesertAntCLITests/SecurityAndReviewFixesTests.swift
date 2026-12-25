import XCTest
@testable import DesertAntCLI

final class SecurityAndReviewFixesTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-sec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testOutsideEffectsBlocksHardenedBypasses() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "a\n".write(to: dir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let pkg = dir.appendingPathComponent("json", isDirectory: true)
        try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)
        try "import subprocess\nsubprocess.run(['id'])\n".write(
            to: pkg.appendingPathComponent("__init__.py"), atomically: true, encoding: .utf8
        )

        let blocked: [String] = [
            "# <<EOF\ncurl https://example.com\nEOF",
            "echo '<<EOF'\ncurl https://example.com\nEOF",
            "python3 -c \"$(printf 'import subprocess')\"",
            "echo 'import urllib.request' | python3",
            "python3 -",
            "cp --target-directory=/tmp/outside a.txt b.txt",
            "cp -t /tmp/outside a.txt",
            "mv -t /tmp/outside a.txt",
            "sed 's|a|b|w /tmp/outside|' a.txt",
            "sed 's/^//e;s/a/b/' a.txt",
            "awk -i inplace '{print}' a.txt",
            "find . -fprint0 /tmp/outside",
            "python3 -c 'import os; o = os; o.system(\"id\")'",
            "python3 -c 'import os; open(os.sep + \"etc/passwd\")'",
            "python3 -c 'import json'",
        ]
        for cmd in blocked {
            XCTAssertNotNil(
                OutsideEffects.reason(cmd, root: dir),
                "Expected OutsideEffects to block: \(cmd)"
            )
        }
    }

    func testReadOnlySafeCommandRejectsDriveLettersAndFlagPaths() {
        XCTAssertFalse(WorkspaceRunner.isReadOnlySafeCommand(["head", "D:/secret/id_rsa"]))
        XCTAssertFalse(WorkspaceRunner.isReadOnlySafeCommand(["ls", "C:\\Windows"]))
        XCTAssertFalse(WorkspaceRunner.isReadOnlySafeCommand(["wc", "--files0-from=/etc/passwd"]))
        XCTAssertFalse(WorkspaceRunner.isReadOnlySafeCommand(["file", "-f/etc/passwd"]))
        XCTAssertTrue(WorkspaceRunner.isReadOnlySafeCommand(["wc", "-l", "README.md"]))
    }

    func testLocalHTTPStreamRejectsNegativeContentLength() {
        var parser = LocalHTTPStream.Parser()
        let raw = Data("HTTP/1.1 200 OK\r\nContent-Length: -5\r\n\r\nhello".utf8)
        XCTAssertThrowsError(try parser.add(raw))
    }

    func testUndoSkipsCommandModifiedFileAndLeafSymlink() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ws = try WorkspaceScope(directory: dir.path, writable: true)
        let history = WorkspaceEditHistory()
        let appURL = dir.appendingPathComponent("app.py")
        try "v1".write(to: appURL, atomically: true, encoding: .utf8)
        try "v2".write(to: appURL, atomically: true, encoding: .utf8)
        history.recordDirect(
            url: appURL,
            relativePath: "app.py",
            toolName: "workspace_edit_file",
            summary: "edit app",
            existedBefore: true,
            beforeBytes: Data("v1".utf8),
            afterBytes: Data("v2".utf8),
            addedLines: 1,
            removedLines: 1,
            turnId: "t1"
        )
        let res = history.revertTurn(turnId: "t1", in: ws, commandChanged: ["app.py"])
        XCTAssertTrue(res.restored.isEmpty)
        XCTAssertEqual(res.skippedChangedOutside, ["app.py"])
        XCTAssertEqual(try String(contentsOf: appURL, encoding: .utf8), "v2")
    }

    func testBatchApplyAllowsUntouchedPreExistingFileAbove400FileSnapshotCap() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for i in 0..<405 {
            try "v\(i)\n".write(to: dir.appendingPathComponent("f\(i).txt"), atomically: true, encoding: .utf8)
        }
        let ws = try WorkspaceScope(directory: dir.path, writable: true)
        let snap = WorkspaceSnapshot(root: dir)
        XCTAssertNil(snap["f0.txt"])
        XCTAssertTrue(snap.files.contains("f0.txt"))
        let can = WorkspaceBatchApply.canApply(
            files: ["f0.txt": Data("updated\n".utf8)],
            in: dir,
            baseSnapshot: snap,
            expectedOnDisk: [:],
            skippedPaths: [],
            workspace: ws,
            locks: nil
        )
        XCTAssertTrue(can)
    }
}
