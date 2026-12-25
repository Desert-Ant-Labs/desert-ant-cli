import Foundation
import XCTest
@testable import DesertAntCLI

final class WorkspaceSearchTests: XCTestCase {

    private func makeWorkspace() throws -> (URL, WorkspaceScope) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-search-test-\(UUID().uuidString)")
        let dir = base.appendingPathComponent("work", isDirectory: true)
        let state = base.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ws = try WorkspaceScope(directory: dir.path, writable: true, stateDirectory: state)
        return (dir, ws)
    }

    func testSearchFindsFilesBeyondOld120FileAndDepth4Caps() throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        // Create 160 files so alphabetical order pushes the target past the old 120-file limit.
        let batchDir = dir.appendingPathComponent("batch", isDirectory: true)
        try FileManager.default.createDirectory(at: batchDir, withIntermediateDirectories: true)
        for i in 0..<160 {
            let name = String(format: "file_%03d.txt", i)
            let body = i == 155 ? "line 1\nNEEDLE_PAST_120_FILES\nline 3\n" : "ordinary filler line \(i)\n"
            try body.write(to: batchDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        // Create a file 6 levels deep (past old depth 4 cap) with a non-whitelisted extension (.metal).
        let deepDir = dir.appendingPathComponent("a/b/c/d/e/f", isDirectory: true)
        try FileManager.default.createDirectory(at: deepDir, withIntermediateDirectories: true)
        try "kernel void gemv() { // DEEP_NEEDLE_6 }\n"
            .write(to: deepDir.appendingPathComponent("gemv.metal"), atomically: true, encoding: .utf8)

        for engine in [WorkspaceSearch.Engine.native, .auto] {
            let r1 = try ws.searchFilesDetailed(options: .init(query: "NEEDLE_PAST_120_FILES", engine: engine))
            XCTAssertEqual(r1.matches.count, 1, "engine=\(r1.engine)")
            XCTAssertEqual(r1.matches.first?.path, "batch/file_155.txt")
            XCTAssertEqual(r1.matches.first?.line, 2)

            let r2 = try ws.searchFilesDetailed(options: .init(query: "DEEP_NEEDLE_6", engine: engine))
            XCTAssertEqual(r2.matches.count, 1, "engine=\(r2.engine)")
            XCTAssertEqual(r2.matches.first?.path, "a/b/c/d/e/f/gemv.metal")
        }
    }

    func testSearchRespectsGitignoreBlocksSecretsAndSymlinkEscapes() throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        try "ignored_dir/\n*.log\n".write(to: dir.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        let ignoredDir = dir.appendingPathComponent("ignored_dir", isDirectory: true)
        try FileManager.default.createDirectory(at: ignoredDir, withIntermediateDirectories: true)
        try "SECRET_TOKEN_XYZ\n".write(to: ignoredDir.appendingPathComponent("skip.txt"), atomically: true, encoding: .utf8)
        try "SECRET_TOKEN_XYZ\n".write(to: dir.appendingPathComponent("debug.log"), atomically: true, encoding: .utf8)

        // Secrets that must NEVER be returned even if unignored.
        try "SECRET_TOKEN_XYZ\n".write(to: dir.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try "SECRET_TOKEN_XYZ\n".write(to: dir.appendingPathComponent("cert.pem"), atomically: true, encoding: .utf8)
        try "SECRET_TOKEN_XYZ\n".write(to: dir.appendingPathComponent("id_rsa"), atomically: true, encoding: .utf8)

        // Symlink escaping the workspace root must NEVER be searched.
        let outsideFile = dir.deletingLastPathComponent().appendingPathComponent("outside.txt")
        try "SECRET_TOKEN_XYZ\n".write(to: outsideFile, atomically: true, encoding: .utf8)
        #if !os(Windows)
        try? FileManager.default.createSymbolicLink(
            at: dir.appendingPathComponent("escape.txt"),
            withDestinationURL: outsideFile
        )
        #endif

        // Legitimate file that SHOULD match.
        try "Found SECRET_TOKEN_XYZ here.\n".write(to: dir.appendingPathComponent("visible.md"), atomically: true, encoding: .utf8)

        for engine in [WorkspaceSearch.Engine.native, .auto] {
            let res = try ws.searchFilesDetailed(options: .init(query: "SECRET_TOKEN_XYZ", engine: engine))
            XCTAssertEqual(res.matches.map(\.path), ["visible.md"], "engine=\(res.engine)")
        }

        // listFiles should also honor .gitignore and exclude ignored_dir/ and debug.log.
        let listed = try ws.listFiles()
        XCTAssertEqual(listed.map(\.path), ["visible.md"])
    }

    func testSearchSupportsRegexCaseSensitivityGlobContextTruncationFilesOnlyAndDashQuery() throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        let srcDir = dir.appendingPathComponent("Sources", isDirectory: true)
        let docsDir = dir.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)

        try """
        line one
        func alpha42() {}
        func ALPHA99() {}
        // pass --compact to shrink
        line five
        """.write(to: srcDir.appendingPathComponent("App.swift"), atomically: true, encoding: .utf8)

        try """
        # Guide
        func alpha42() in docs
        pass --compact here too
        """.write(to: docsDir.appendingPathComponent("guide.md"), atomically: true, encoding: .utf8)

        // Binary file containing NUL bytes should be skipped cleanly.
        var binData = Data([0x00, 0x01, 0x02, 0x03])
        binData.append(Data("func alpha42() --compact".utf8))
        try binData.write(to: dir.appendingPathComponent("blob.dat"))

        for engine in [WorkspaceSearch.Engine.native, .auto] {
            // Regex + glob + numbered context lines
            let rx = try ws.searchFilesDetailed(options: .init(
                query: "alpha[0-9]{2}",
                glob: "*.swift",
                regex: true,
                caseSensitive: true,
                contextLines: 1,
                engine: engine
            ))
            XCTAssertEqual(rx.matches.count, 1, "engine=\(rx.engine)")
            XCTAssertEqual(rx.matches[0].path, "Sources/App.swift")
            XCTAssertEqual(rx.matches[0].line, 2)
            XCTAssertTrue(rx.matches[0].context?.contains("1| line one") == true, rx.matches[0].context ?? "")
            XCTAssertTrue(rx.matches[0].context?.contains("3| func ALPHA99()") == true, rx.matches[0].context ?? "")

            // Case-insensitive regex matches both alpha42 and ALPHA99
            let rxCI = try ws.searchFilesDetailed(options: .init(
                query: "alpha[0-9]{2}",
                glob: "*.swift",
                regex: true,
                caseSensitive: false,
                engine: engine
            ))
            XCTAssertEqual(rxCI.matches.count, 2, "engine=\(rxCI.engine)")

            // filesOnly collapses multiple hits in one file to a single path entry
            let filesOnly = try ws.searchFilesDetailed(options: .init(
                query: "alpha[0-9]{2}",
                glob: "*.swift",
                regex: true,
                caseSensitive: false,
                filesOnly: true,
                engine: engine
            ))
            XCTAssertEqual(filesOnly.matches.map(\.path), ["Sources/App.swift"], "engine=\(filesOnly.engine)")

            // Dash-prefixed literal query must never be misinterpreted as a CLI flag
            let dash = try ws.searchFilesDetailed(options: .init(query: "--compact", engine: engine))
            XCTAssertEqual(dash.matches.map(\.path), ["Sources/App.swift", "docs/guide.md"], "engine=\(dash.engine)")

            // Truncation when maxResults is reached
            let capped = try ws.searchFilesDetailed(options: .init(query: "--compact", maxResults: 1, engine: engine))
            XCTAssertEqual(capped.matches.count, 1, "engine=\(capped.engine)")
            XCTAssertTrue(capped.truncated, "engine=\(capped.engine)")
        }

        // Invalid regex throws a clean RunError
        XCTAssertThrowsError(try ws.searchFilesDetailed(options: .init(query: "[unclosed", regex: true)))

        // Glob matching unit checks
        XCTAssertTrue(WorkspaceSearch.matchesGlob("Sources/App.swift", pattern: "*.swift"))
        XCTAssertTrue(WorkspaceSearch.matchesGlob("Sources/App.swift", pattern: "*.{swift,md}"))
        XCTAssertTrue(WorkspaceSearch.matchesGlob("docs/sub/guide.md", pattern: "docs/**/*.md"))
        XCTAssertFalse(WorkspaceSearch.matchesGlob("docs/sub/guide.txt", pattern: "docs/**/*.md"))

        // listFiles glob filter
        let swiftOnly = try ws.listFiles(glob: "*.swift")
        XCTAssertEqual(swiftOnly.map(\.path), ["Sources/App.swift"])
    }

    func testGitGrepAndGitLsFilesWorkInGitRepository() throws {
        guard WorkspaceGit.findGitBinary() != nil else {
            throw XCTSkip("git binary not installed")
        }
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        XCTAssertEqual(WorkspaceGit.runGit(["init", "-q"], in: dir).exitCode, 0)
        try "*.tmp\nignored/\n".write(to: dir.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        let sub = dir.appendingPathComponent("Sources/Core", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try "struct TrackedModel { let tag = \"GIT_GREP_TARGET\" }\n"
            .write(to: sub.appendingPathComponent("Model.swift"), atomically: true, encoding: .utf8)
        try "let note = \"GIT_GREP_TARGET\" // untracked\n"
            .write(to: dir.appendingPathComponent("Untracked.swift"), atomically: true, encoding: .utf8)
        try "GIT_GREP_TARGET\n".write(to: dir.appendingPathComponent("scratch.tmp"), atomically: true, encoding: .utf8)
        try "GIT_GREP_TARGET\n".write(to: dir.appendingPathComponent(".env"), atomically: true, encoding: .utf8)

        XCTAssertEqual(WorkspaceGit.runGit(["add", "Sources/Core/Model.swift", ".gitignore"], in: dir).exitCode, 0)

        let gg = try ws.searchFilesDetailed(options: .init(query: "GIT_GREP_TARGET", glob: "*.swift", engine: .gitGrep))
        XCTAssertEqual(gg.engine, "git-grep")
        XCTAssertEqual(gg.matches.map(\.path), ["Sources/Core/Model.swift", "Untracked.swift"])

        let ggFiles = try ws.searchFilesDetailed(options: .init(query: "GIT_GREP_TARGET", filesOnly: true, engine: .gitGrep))
        XCTAssertEqual(ggFiles.matches.map(\.path), ["Sources/Core/Model.swift", "Untracked.swift"])

        // listFiles uses git ls-files and excludes .gitignore'd scratch.tmp and hidden .env
        let listed = try ws.listFiles()
        XCTAssertEqual(listed.map(\.path), ["Sources/Core/Model.swift", "Untracked.swift"])
    }

    func testRipgrepAndGitGrepLineParsersHandleTextAndBase64() {
        let rgJSON = #"{"type":"match","data":{"path":{"text":"./Sources/App.swift"},"lines":{"text":"let x = 42\n"},"line_number":17}}"#
        let hit = WorkspaceSearch.parseRipgrepJSONLine(Data(rgJSON.utf8))
        XCTAssertEqual(hit, .init(relPath: "Sources/App.swift", line: 17, text: "let x = 42\n"))

        let b64Line = Data("hello world".utf8).base64EncodedString()
        let rgB64 = "{\"type\":\"match\",\"data\":{\"path\":{\"text\":\"notes.md\"},\"lines\":{\"bytes\":\"\(b64Line)\"},\"line_number\":3}}"
        let hit2 = WorkspaceSearch.parseRipgrepJSONLine(Data(rgB64.utf8))
        XCTAssertEqual(hit2, .init(relPath: "notes.md", line: 3, text: "hello world"))

        var ggData = Data("Sources/App.swift".utf8)
        ggData.append(0x00)
        ggData.append(contentsOf: "42".utf8)
        ggData.append(0x00)
        ggData.append(contentsOf: "func run() {}".utf8)
        let ggHit = WorkspaceSearch.parseGitGrepNullLine(ggData)
        XCTAssertEqual(ggHit, .init(relPath: "Sources/App.swift", line: 42, text: "func run() {}"))
    }

    func testStreamingReadAndLargeFileEditExceedingOld512KBCap() throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        // Build a ~1.5 MB file with 25,000 numbered lines.
        var lines: [String] = []
        lines.reserveCapacity(25_000)
        for i in 1...25_000 {
            lines.append(String(format: "row_%05d: payload data for streaming large-file read verification", i))
        }
        let content = lines.joined(separator: "\n") + "\n"
        XCTAssertGreaterThan(content.utf8.count, 1_000_000)
        let bigFile = dir.appendingPathComponent("large.log")
        try content.write(to: bigFile, atomically: true, encoding: .utf8)

        // Default read caps safely at 50 KB / 2000 lines without cutting mid-line.
        let head = try ws.readFile(path: "large.log")
        XCTAssertEqual(head.totalLines, 25_000)
        XCTAssertEqual(head.startLine, 1)
        XCTAssertTrue(head.truncated)
        XCTAssertLessThanOrEqual(head.content.utf8.count, WorkspaceScope.maxReadBytes)
        XCTAssertTrue(head.content.hasPrefix("row_00001:"))

        // Stream deep into the file at line 24,500 (well past old 512 KB cap!).
        let deep = try ws.readFile(path: "large.log", offset: 24_500, limit: 10)
        XCTAssertEqual(deep.totalLines, 25_000)
        XCTAssertEqual(deep.startLine, 24_500)
        XCTAssertEqual(deep.endLine, 24_509)
        XCTAssertTrue(deep.truncated)
        XCTAssertTrue(deep.content.hasPrefix("row_24500:"))
        XCTAssertTrue(deep.content.hasSuffix("row_24509: payload data for streaming large-file read verification"))

        // Targeted edit on >1 MB file succeeds (old cap was 512 KB).
        let editRes = try ws.editFile(path: "large.log", hunks: [
            .init(oldText: "row_24500: payload data for streaming large-file read verification",
                  newText: "row_24500: EDITED_IN_LARGE_FILE"),
        ])
        XCTAssertEqual(editRes.replacements, 1)
        let verify = try ws.readFile(path: "large.log", offset: 24_500, limit: 1)
        XCTAssertEqual(verify.content, "row_24500: EDITED_IN_LARGE_FILE")

        // workspace_read_file tool returns 1-based line numbers by default, and raw text with line_numbers: false.
        let numberedTool = ws.execute(call: ParsedToolCall(
            id: "r1",
            name: "workspace_read_file",
            arguments: .object(["path": .string("large.log"), "offset": .number(24_500), "limit": .number(2)])
        ))
        XCTAssertFalse(numberedTool.isError)
        XCTAssertTrue(numberedTool.jsonPayload.contains("24500| row_24500: EDITED_IN_LARGE_FILE"), numberedTool.jsonPayload)

        let rawTool = ws.execute(call: ParsedToolCall(
            id: "r2",
            name: "workspace_read_file",
            arguments: .object(["path": .string("large.log"), "offset": .number(24_500), "limit": .number(1), "line_numbers": .bool(false)])
        ))
        XCTAssertFalse(rawTool.isError)
        XCTAssertFalse(rawTool.jsonPayload.contains("24500| "))

        // Huge file (> 2 MB) stops streaming early once the requested slice is collected.
        let hugeText = String(repeating: "0123456789abcdef0123456789abcdef0123456789abcdef\n", count: 55_000) // ~2.7 MB
        try hugeText.write(to: dir.appendingPathComponent("huge.log"), atomically: true, encoding: .utf8)
        let t0 = Date().timeIntervalSinceReferenceDate
        let hugeSlice = try ws.readFile(path: "huge.log", offset: 1, limit: 20)
        let elapsedMs = (Date().timeIntervalSinceReferenceDate - t0) * 1000.0
        XCTAssertTrue(hugeSlice.estimatedTotalLines)
        XCTAssertEqual(hugeSlice.startLine, 1)
        XCTAssertEqual(hugeSlice.endLine, 20)
        XCTAssertGreaterThan(hugeSlice.totalLines, 40_000)
        XCTAssertLessThan(elapsedMs, 500.0, "Early-stop streaming read on 2.7 MB file should be fast")
    }

    func testSymbolSearchDefinitionRankingPCRERegexAndFuzzyFileList() throws {
        guard WorkspaceGit.findGitBinary() != nil else {
            throw XCTSkip("git binary not installed")
        }
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        XCTAssertEqual(WorkspaceGit.runGit(["init", "-q", "-b", "main"], in: dir).exitCode, 0)
        let srcDir = dir.appendingPathComponent("Sources/Engine", isDirectory: true)
        let testDir = dir.appendingPathComponent("Tests", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: testDir, withIntermediateDirectories: true)

        // Put call sites alphabetically BEFORE the file that defines the symbol.
        try """
        func caller() {
            runFastDecoder()
            runFastDecoder()
        }
        """.write(to: srcDir.appendingPathComponent("ACallers.swift"), atomically: true, encoding: .utf8)

        try """
        struct ZDecoder {
            public func runFastDecoder() -> Int { 42 }
        }
        """.write(to: srcDir.appendingPathComponent("ZDecoder.swift"), atomically: true, encoding: .utf8)

        try "let testHit = runFastDecoder()\n".write(to: testDir.appendingPathComponent("DecoderTests.swift"), atomically: true, encoding: .utf8)

        XCTAssertEqual(WorkspaceGit.runGit(["add", "."], in: dir).exitCode, 0)

        // 1. Regular search ranks the `func runFastDecoder()` definition #1 ahead of ACallers.swift!
        let ranked = try ws.searchFilesDetailed(options: .init(query: "runFastDecoder", engine: .auto))
        XCTAssertEqual(ranked.matches.first?.path, "Sources/Engine/ZDecoder.swift")
        XCTAssertEqual(ranked.matches.first?.symbolKind, "func")

        // 2. symbols: true returns ONLY the declaration line!
        let symbols = try ws.searchFilesDetailed(options: .init(query: "runFastDecoder", symbolsOnly: true, engine: .auto))
        XCTAssertEqual(symbols.matches.count, 1)
        XCTAssertEqual(symbols.matches[0].path, "Sources/Engine/ZDecoder.swift")
        XCTAssertEqual(symbols.matches[0].line, 2)

        // 3. PCRE regex (`\bfunc\s+\w+`) works inside a git repo without silently returning 0!
        XCTAssertTrue(WorkspaceSearch.regexNeedsPCRE(#"\bfunc\s+\w+"#))
        let pcre = try ws.searchFilesDetailed(options: .init(query: #"\bfunc\s+runFast\w+"#, regex: true, engine: .auto))
        XCTAssertEqual(pcre.matches.map(\.path), ["Sources/Engine/ZDecoder.swift"])

        // 4. Fuzzy file finder ranks ZDecoder.swift first for "zdec", and topDirs summarizes folders.
        let fuzzy = try ws.listFilesDetailed(filter: "zdec")
        XCTAssertEqual(fuzzy.entries.first?.path, "Sources/Engine/ZDecoder.swift")

        let allListed = try ws.listFilesDetailed()
        XCTAssertTrue(allListed.topDirs.contains { $0.path == "Sources/" && $0.files == 2 })
        XCTAssertTrue(allListed.topDirs.contains { $0.path == "Tests/" && $0.files == 1 })
    }

    func testFolderOverviewCountsEveryFolderAndOpensTheLargest() {
        var paths = ["README.md", "small/a.md"]
        paths += (1...30).map { "big/one/f\($0).txt" } + (1...30).map { "big/two/f\($0).txt" }
        let all = WorkspaceSearch.folderOverview(for: paths, under: "")
        XCTAssertEqual(all.map(\.path), ["big/", "big/one/", "big/two/", "small/"])
        XCTAssertEqual(all.map(\.files), [60, 30, 30, 1])
        XCTAssertEqual(WorkspaceSearch.folderOverview(for: paths, under: "big/").map(\.path), ["big/one/", "big/two/"])
        // A folder with too many subfolders stays closed.
        let wide = (1...300).map { "wide/d\($0)/f.txt" }
        XCTAssertEqual(WorkspaceSearch.folderOverview(for: wide, under: "").map(\.path), ["wide/"])
    }
}
