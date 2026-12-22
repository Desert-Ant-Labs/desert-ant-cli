import Foundation
import XCTest
@testable import DesertAntCLI

/// Linux behavior that the macOS suite does not reach: $HOME, /proc, the shared /tmp,
/// and symbolic links that dangle or point into /proc.
final class LinuxPortabilityTests: XCTestCase {
    func testUploadsStayInThisUsersFolder() {
        #if os(Linux)
        let tmp = URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath().path
        XCTAssertFalse(ServeUI.uploadsDirectory().path.hasPrefix(tmp + "/"))
        #endif
    }

    func testTheDefaultFolderFollowsHome() {
        XCTAssertEqual(WorkspaceConfig.defaultFolderURL.path, URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("DesertAnt").path)
        XCTAssertEqual(WorkspaceConfig.expandPath("~/notes"), URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("notes").path)
    }

    func testLinuxDirtyBytesExcludesFileMmapAndReportsTotalRSSSeparately() {
        let status = "Name:\tdesertant\nVmRSS:\t  900 kB\nRssAnon:\t  512 kB\nRssFile:\t  300 kB\nRssShmem:\t  88 kB\n"
        XCTAssertEqual(LLMMemory.linuxDirtyBytes(fromProcStatus: status), (512 + 88) * 1024)
        XCTAssertEqual(LLMMemory.linuxRSSBytes(fromProcStatus: status), 900 * 1024)

        let zeroAnon = "Name:\tdesertant\nVmRSS:\t  300 kB\nRssAnon:\t  0 kB\nRssFile:\t  300 kB\nRssShmem:\t  0 kB\n"
        XCTAssertEqual(LLMMemory.linuxDirtyBytes(fromProcStatus: zeroAnon), 0)

        let legacyKernel = "Name:\tdesertant\nVmRSS:\t  900 kB\n"
        XCTAssertEqual(LLMMemory.linuxDirtyBytes(fromProcStatus: legacyKernel), 900 * 1024)

        let noVmRSS = "Name:\tdesertant\nRssAnon:\t  512 kB\nRssFile:\t  300 kB\nRssShmem:\t  88 kB\n"
        XCTAssertEqual(LLMMemory.linuxDirtyBytes(fromProcStatus: noVmRSS), (512 + 88) * 1024)
        XCTAssertEqual(LLMMemory.linuxRSSBytes(fromProcStatus: noVmRSS), 900 * 1024)

        XCTAssertEqual(LLMMemory.linuxDirtyBytes(fromProcStatus: ""), 0)
        XCTAssertEqual(LLMMemory.linuxRSSBytes(fromProcStatus: ""), 0)
        #if os(Linux)
        XCTAssertGreaterThan(LLMMemory.currentDirtyBytes(), 0)
        XCTAssertNotNil(LLMMemory.currentRSSBytes())
        #endif
    }

    func testWorkspaceSymlinksCannotLeaveTheFolder() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("da-ws-links-\(UUID().uuidString)")
        let root = base.appendingPathComponent("root")
        let outside = base.appendingPathComponent("outside")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try "inside".write(to: root.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        try "outside".write(to: outside.appendingPathComponent("secret.md"), atomically: true, encoding: .utf8)

        func link(_ name: String, _ target: String) throws {
            try fm.createSymbolicLink(atPath: root.appendingPathComponent(name).path, withDestinationPath: target)
        }
        try link("out-dir", outside.path)
        try link("out-rel", "../outside/secret.md")
        try link("passwd", "/etc/passwd")
        try link("chain-a", "chain-b")
        try link("chain-b", outside.appendingPathComponent("new.md").path)
        try link("dangling-dir", outside.appendingPathComponent("missing").path)
        try link("chain-dir", "dangling-dir")
        #if os(Linux)
        try link("proc-root", "/proc/self/root")
        try link("proc-cwd", "/proc/self/cwd")
        #endif

        let ws = try WorkspaceScope(directory: root.path, writable: true)
        XCTAssertEqual(try ws.readFile(path: "notes.md").content, "inside")
        for path in [
            "out-dir/secret.md", "out-rel", "passwd", "../outside/secret.md", outside.appendingPathComponent("secret.md").path,
            "/etc/passwd", "notes.md/../../outside/secret.md",
        ] {
            XCTAssertThrowsError(try ws.readFile(path: path), path)
        }
        for path in ["out-dir/new.md", "out-rel", "chain-a", "dangling-dir/new.md", "chain-dir/new.md", "../outside/new.md", "/tmp/da-ws-escape.md"] {
            XCTAssertThrowsError(try ws.writeFile(path: path, content: "x"), path)
        }
        XCTAssertFalse(fm.fileExists(atPath: outside.appendingPathComponent("new.md").path))
        XCTAssertFalse(fm.fileExists(atPath: outside.appendingPathComponent("missing/new.md").path))
        #if os(Linux)
        XCTAssertThrowsError(try ws.readFile(path: "proc-root/etc/passwd"))
        XCTAssertThrowsError(try ws.listFiles(subdir: "proc-cwd"))
        XCTAssertThrowsError(try ws.writeFile(path: "proc-root/tmp/da-ws-escape.md", content: "x"))
        XCTAssertThrowsError(try ws.readFile(path: "/proc/self/root/etc/passwd"))
        #endif
        let listed = try ws.listFiles().map(\.path)
        XCTAssertEqual(listed, ["notes.md"])
        for secret in [".env", ".ssh/id_ed25519", "deploy.pem", "keys/server.key"] {
            XCTAssertThrowsError(try ws.writeFile(path: secret, content: "x"), secret)
        }
    }
}

final class JSONSchemaAnswerTests: XCTestCase {
    func testTheFirstJSONValueIsKeptAndTheRestDropped() {
        XCTAssertEqual(LLMRun.extractJSONValue(from: "{\"name\":\"Anna\"}\n```"), "{\"name\":\"Anna\"}")
        XCTAssertEqual(LLMRun.extractJSONValue(from: "```json\n[1, 2]\n```\nDone."), "[1, 2]")
        XCTAssertEqual(LLMRun.extractJSONValue(from: "Here: {\"a\":\"}{\",\"b\":{\"c\":1}} and more"), "{\"a\":\"}{\",\"b\":{\"c\":1}}")
        XCTAssertEqual(LLMRun.extractJSONValue(from: "{not json} {\"ok\":true}"), "{\"ok\":true}")
        XCTAssertNil(LLMRun.extractJSONValue(from: "no json here"))
        XCTAssertNil(LLMRun.extractJSONValue(from: "{\"cut\": \"off"))
    }
}

final class BenchCardTests: XCTestCase {
    func testTheCardWidthIsReadFromTheSVG() {
        XCTAssertEqual(LLMBenchShare.svgWidth("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"1200\" height=\"630\">"), 1200)
        XCTAssertNil(LLMBenchShare.svgWidth("<svg viewBox=\"0 0 10 10\">"))
    }

    func testLongHardwareNamesAreCutToFit() {
        XCTAssertEqual(LLMBenchShare.fit("Apple M4 Max", maxChars: 28), "Apple M4 Max")
        let cut = LLMBenchShare.fit("AMD Ryzen 9 8945HS w/ Radeon 780M Graphics · AMD Radeon 780M Graphics (RADV PHOENIX)", maxChars: 28)
        XCTAssertEqual(cut.count, 28)
        XCTAssertTrue(cut.hasSuffix("\u{2026}"))
    }
}
