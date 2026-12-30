import Foundation
import XCTest
@testable import DesertAntCLI

final class WorkspaceEditTests: XCTestCase {

    private func makeWorkspace(writable: Bool = true) throws -> (URL, WorkspaceScope) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-edit-test-\(UUID().uuidString)")
        let dir = base.appendingPathComponent("work", isDirectory: true)
        let state = base.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ws = try WorkspaceScope(directory: dir.path, writable: writable, stateDirectory: state)
        return (dir, ws)
    }

    private func call(_ name: String, _ args: [String: ToolJSONValue]) -> ParsedToolCall {
        ParsedToolCall(id: "call_1", name: name, arguments: .object(args))
    }

    // MARK: - Targeted Editing Semantics

    func testSingleEditReplacesUniqueMatchAndPreservesCRLF() throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir) }

        let initial = "line1\r\nfunc greet() -> String {\r\n    return \"hi\"\r\n}\r\n"
        try initial.write(to: dir.appendingPathComponent("App.swift"), atomically: true, encoding: .utf8)

        let res = try ws.editFile(
            path: "App.swift",
            hunks: [.init(oldText: "    return \"hi\"", newText: "    return \"hello\"\n    // done")]
        )
        XCTAssertEqual(res.relativePath, "App.swift")
        XCTAssertEqual(res.replacements, 1)
        XCTAssertEqual(res.addedLines, 2)
        XCTAssertEqual(res.removedLines, 1)

        let updated = try String(contentsOf: dir.appendingPathComponent("App.swift"), encoding: .utf8)
        XCTAssertEqual(updated, "line1\r\nfunc greet() -> String {\r\n    return \"hello\"\r\n    // done\r\n}\r\n")
    }

    func testMultiHunkEditsAreAtomicOnFailure() throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir) }

        let original = "alpha\nbeta\ngamma\ndelta\n"
        try original.write(to: dir.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)

        // Hunk 2 fails -> file must stay completely untouched.
        XCTAssertThrowsError(try ws.editFile(path: "notes.txt", hunks: [
            .init(oldText: "alpha", newText: "ALPHA"),
            .init(oldText: "nonexistent", newText: "NOPE"),
        ]))
        let stillOriginal = try String(contentsOf: dir.appendingPathComponent("notes.txt"), encoding: .utf8)
        XCTAssertEqual(stillOriginal, original)

        // Both hunks valid -> applied atomically in order.
        let res = try ws.editFile(path: "notes.txt", hunks: [
            .init(oldText: "alpha", newText: "ALPHA"),
            .init(oldText: "delta", newText: "DELTA"),
        ])
        XCTAssertEqual(res.replacements, 2)
        let after = try String(contentsOf: dir.appendingPathComponent("notes.txt"), encoding: .utf8)
        XCTAssertEqual(after, "ALPHA\nbeta\ngamma\nDELTA\n")
    }

    func testAmbiguousMatchReportsLineNumbersAndReplaceAllWorks() throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir) }

        let text = "foo = 1\nbar = 2\nfoo = 1\nbaz = 3\n"
        try text.write(to: dir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)

        do {
            _ = try ws.editFile(path: "a.txt", hunks: [.init(oldText: "foo = 1", newText: "foo = 2")])
            XCTFail("Expected ambiguity error")
        } catch {
            let msg = "\(error)"
            XCTAssertTrue(msg.contains("matched 2 times"), msg)
            XCTAssertTrue(msg.contains("1, 3"), msg)
            XCTAssertTrue(msg.contains("replace_all"), msg)
        }

        let res = try ws.editFile(path: "a.txt", hunks: [.init(oldText: "foo = 1", newText: "foo = 2", replaceAll: true)])
        XCTAssertEqual(res.replacements, 2)
        let updated = try String(contentsOf: dir.appendingPathComponent("a.txt"), encoding: .utf8)
        XCTAssertEqual(updated, "foo = 2\nbar = 2\nfoo = 2\nbaz = 3\n")
    }

    func testTrimmedFallbackPreservesIndentationAndClosestMatchGuidesRecovery() throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        try "func demo() {\n    let timeout = 15\n    return timeout\n}\n"
            .write(to: dir.appendingPathComponent("w.swift"), atomically: true, encoding: .utf8)

        // Unique trimmed-line fallback fixes indentation drift automatically.
        let res = try ws.editFile(
            path: "w.swift",
            hunks: [.init(oldText: "let timeout = 15\nreturn timeout", newText: "let timeout = 30\nreturn timeout")]
        )
        XCTAssertEqual(res.matchedBy, "trimmed")
        let updated = try String(contentsOf: dir.appendingPathComponent("w.swift"), encoding: .utf8)
        XCTAssertTrue(updated.contains("    let timeout = 30\n    return timeout"), updated)

        // When text genuinely differs, the error returns the closest matching numbered region.
        do {
            _ = try ws.editFile(path: "w.swift", hunks: [.init(oldText: "let timeout = 999\nreturn timeout", newText: "let timeout = 60")])
            XCTFail("Expected mismatch with closest region hint")
        } catch {
            let msg = "\(error)"
            XCTAssertTrue(msg.contains("Closest lines"), msg)
            XCTAssertTrue(msg.contains("let timeout = 30"), msg)
        }

        // Blank-line-tolerant unique fallback matches multi-paragraph prose when blank lines drift.
        try "# Heading\n\nFirst paragraph.\n\nSecond paragraph.\n"
            .write(to: dir.appendingPathComponent("prose.md"), atomically: true, encoding: .utf8)
        let normRes = try ws.editFile(
            path: "prose.md",
            hunks: [.init(oldText: "First paragraph.\nSecond paragraph.", newText: "First paragraph, tightened.\n\nSecond paragraph.")]
        )
        XCTAssertEqual(normRes.matchedBy, "normalized")
        let normUpdated = try String(contentsOf: dir.appendingPathComponent("prose.md"), encoding: .utf8)
        XCTAssertEqual(normUpdated, "# Heading\n\nFirst paragraph, tightened.\n\nSecond paragraph.\n")

        XCTAssertThrowsError(try ws.editFile(path: "w.swift", hunks: [.init(oldText: "", newText: "x")]))
        XCTAssertThrowsError(try ws.editFile(path: "w.swift", hunks: [.init(oldText: "return timeout", newText: "return timeout")]))
    }

    func testEditAcceptsPiAndClaudeStyleParameterAliases() async throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "one\ntwo\n".write(to: dir.appendingPathComponent("alias.txt"), atomically: true, encoding: .utf8)

        let executor = ToolExecutor(
            specialists: false,
            workspace: ws,
            web: false,
            permissions: ToolPermissions { _ in .once }
        )

        let r1 = await executor.execute(call("workspace_edit_file", [
            "path": .string("alias.txt"),
            "oldText": .string("one"),
            "newText": .string("ONE"),
        ]))
        XCTAssertFalse(r1.isError, r1.summary)

        let r2 = await executor.execute(call("workspace_edit_file", [
            "path": .string("alias.txt"),
            "old_string": .string("two"),
            "new_string": .string("TWO"),
        ]))
        XCTAssertFalse(r2.isError, r2.summary)

        let content = try String(contentsOf: dir.appendingPathComponent("alias.txt"), encoding: .utf8)
        XCTAssertEqual(content, "ONE\nTWO\n")
    }

    // MARK: - Line-Sliced Read

    func testReadFileSupportsOffsetAndLimit() throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "L1\nL2\nL3\nL4\nL5\n".write(to: dir.appendingPathComponent("lines.txt"), atomically: true, encoding: .utf8)

        let slice = try ws.readFile(path: "lines.txt", offset: 2, limit: 2)
        XCTAssertEqual(slice.totalLines, 5)
        XCTAssertEqual(slice.startLine, 2)
        XCTAssertEqual(slice.endLine, 3)
        XCTAssertTrue(slice.truncated)
        XCTAssertEqual(slice.content, "L2\nL3")

        let tail = try ws.readFile(path: "lines.txt", offset: 4, limit: 10)
        XCTAssertEqual(tail.startLine, 4)
        XCTAssertEqual(tail.endLine, 5)
        XCTAssertFalse(tail.truncated)
        XCTAssertEqual(tail.content, "L4\nL5")

        XCTAssertThrowsError(try ws.readFile(path: "lines.txt", offset: 0, limit: 2))
        XCTAssertThrowsError(try ws.readFile(path: "lines.txt", offset: 1, limit: 0))
    }

    // MARK: - Permissions, Scoping, and TOCTOU

    func testWriteAndEditRequireApprovalWithPerFileScopeAndDiffPreview() async throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "hello\nworld\n".write(to: dir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "other\n".write(to: dir.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)

        // 1. Non-TTY refuses writes and edits without touching disk.
        let denyExec = ToolExecutor(specialists: false, workspace: ws, web: false, permissions: .denyAll)
        let deniedEdit = await denyExec.execute(call("workspace_edit_file", [
            "path": .string("a.txt"), "old_text": .string("hello"), "new_text": .string("HELLO"),
        ]))
        XCTAssertTrue(deniedEdit.isError)
        XCTAssertEqual(deniedEdit.summary, "Did not run: there is no terminal to ask for approval on")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("a.txt"), encoding: .utf8), "hello\nworld\n")

        let deniedWrite = await denyExec.execute(call("workspace_write_file", [
            "path": .string("new.txt"), "content": .string("secret\n"),
        ]))
        XCTAssertTrue(deniedWrite.isError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("new.txt").path))

        // 2. Session grant on a.txt covers follow-up edits to a.txt, but b.txt still asks.
        var askedActions: [ToolAction] = []
        let perms = ToolPermissions { action in
            askedActions.append(action)
            return action.scope == "a.txt" ? .session : .deny
        }
        let exec = ToolExecutor(specialists: false, workspace: ws, web: false, permissions: perms)

        let edit1 = await exec.execute(call("workspace_edit_file", [
            "path": .string("a.txt"), "old_text": .string("hello"), "new_text": .string("hi"),
        ]))
        XCTAssertFalse(edit1.isError, edit1.summary)
        XCTAssertEqual(askedActions.count, 1)
        XCTAssertEqual(askedActions[0].kind, .write)
        XCTAssertEqual(askedActions[0].scope, "a.txt")
        XCTAssertTrue(askedActions[0].summary.contains("Edit a.txt"))
        XCTAssertTrue(askedActions[0].previewLines.contains { $0.kind == .removed && $0.text == "hello" })
        XCTAssertTrue(askedActions[0].previewLines.contains { $0.kind == .added && $0.text == "hi" })

        // Follow-up edit on a.txt reuses the session grant (no second prompt).
        let edit2 = await exec.execute(call("workspace_edit_file", [
            "path": .string("a.txt"), "old_text": .string("world"), "new_text": .string("there"),
        ]))
        XCTAssertFalse(edit2.isError)
        XCTAssertEqual(askedActions.count, 1)

        // Editing b.txt asks separately (and gets denied).
        let editB = await exec.execute(call("workspace_edit_file", [
            "path": .string("b.txt"), "old_text": .string("other"), "new_text": .string("OTHER"),
        ]))
        XCTAssertTrue(editB.isError)
        XCTAssertEqual(editB.summary, "Declined")
        XCTAssertEqual(askedActions.count, 2)
        XCTAssertEqual(askedActions[1].scope, "b.txt")
    }

    func testInvalidOrBlockedEditsFailWithoutPrompting() async throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "hello\n".write(to: dir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)

        var asked = 0
        let exec = ToolExecutor(specialists: false, workspace: ws, web: false, permissions: ToolPermissions { _ in
            asked += 1
            return .once
        })

        // Missing old_text match
        let r1 = await exec.execute(call("workspace_edit_file", [
            "path": .string("a.txt"), "old_text": .string("missing"), "new_text": .string("x"),
        ]))
        XCTAssertTrue(r1.isError)

        // Secret path (.env)
        let r2 = await exec.execute(call("workspace_write_file", [
            "path": .string(".env"), "content": .string("SECRET=1\n"),
        ]))
        XCTAssertTrue(r2.isError)

        // Path escape
        let r3 = await exec.execute(call("workspace_write_file", [
            "path": .string("../outside.txt"), "content": .string("x\n"),
        ]))
        XCTAssertTrue(r3.isError)

        XCTAssertEqual(asked, 0, "Invalid or blocked writes must fail before prompting the user")
    }

    func testTOCTOUDetectsExternalFileModificationDuringApproval() async throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("race.txt")
        try "v1\nkeep\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let exec = ToolExecutor(specialists: false, workspace: ws, web: false, permissions: ToolPermissions { _ in
            // Simulate another editor modifying the file while the user is reading the diff prompt.
            try? "v2-external\nkeep\n".write(to: fileURL, atomically: true, encoding: .utf8)
            return .once
        })

        let res = await exec.execute(call("workspace_edit_file", [
            "path": .string("race.txt"), "old_text": .string("v1"), "new_text": .string("v1-model"),
        ]))
        XCTAssertTrue(res.isError)
        XCTAssertTrue(res.summary.contains("changed on disk"), res.summary)
        // External edit is preserved untouched!
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "v2-external\nkeep\n")
    }

    // MARK: - Diff Preview Formatting & ANSI Safety

    func testWorkspaceDiffMultiHunkTruncationAndANSISanitization() {
        var beforeLines = (1...25).map { "line \($0)" }
        var afterLines = beforeLines
        afterLines[2] = "line 3 edited"
        afterLines[20] = "line 21 edited\u{1B}[2K\rspoof"

        let preview = WorkspaceDiff.previewEdit(
            before: beforeLines.joined(separator: "\n") + "\n",
            after: afterLines.joined(separator: "\n") + "\n",
            contextLines: 1,
            maxLines: 12
        )
        XCTAssertEqual(preview.added, 2)
        XCTAssertEqual(preview.removed, 2)
        XCTAssertEqual(preview.statsLabel, "+2 -2 lines")
        XCTAssertTrue(preview.lines.contains { $0.kind == .meta && $0.text == "..." })

        // Plain formatting strips ANSI escapes from file content completely.
        let plain = TerminalApprovalPrompt.formatPreviewLines(preview.lines, palette: Palette(enabled: false))
        for line in plain {
            XCTAssertFalse(line.contains("\u{1B}"), "Untrusted ANSI escape leaked into plain preview: \(line)")
            XCTAssertFalse(line.contains("\r"), "Carriage return leaked into plain preview: \(line)")
        }
        XCTAssertTrue(plain.contains { $0.contains(" 3 - line 3") })
        XCTAssertTrue(plain.contains { $0.contains(" 3 + line 3 edited") })
        XCTAssertTrue(plain.contains { $0.contains("21 + line 21 editedspoof") })

        // Colored formatting applies palette ANSI only after sanitizing content.
        let colored = TerminalApprovalPrompt.formatPreviewLines(preview.lines, palette: Palette(enabled: true))
        XCTAssertTrue(colored.contains { $0.contains("\u{1B}[32m+ line 3 edited\u{1B}[0m") })
        XCTAssertTrue(colored.contains { $0.contains("\u{1B}[31m- line 3\u{1B}[0m") })
        XCTAssertFalse(colored.joined().contains("\u{1B}[2K"))
    }

    func testCreateAndAppendPreviews() {
        let create = WorkspaceDiff.previewCreate(content: (1...30).map { "row \($0)" }.joined(separator: "\n"), maxLines: 6)
        XCTAssertEqual(create.added, 30)
        XCTAssertEqual(create.removed, 0)
        XCTAssertEqual(create.lines.count, 6)
        XCTAssertTrue(create.lines.last?.text.contains("25 more lines") == true)

        let append = WorkspaceDiff.previewAppend(existing: "a\nb\nc\n", appended: "d\ne\n", contextLines: 2, maxLines: 10)
        XCTAssertEqual(append.added, 2)
        XCTAssertEqual(append.removed, 0)
        XCTAssertTrue(append.lines.contains { $0.kind == .context && $0.lineNumber == 2 && $0.text == "b" })
        XCTAssertTrue(append.lines.contains { $0.kind == .added && $0.lineNumber == 4 && $0.text == "d" })
    }

    // MARK: - Outline, Line-Range Editing, and Search Context

    func testOutlineExtractsMarkdownSectionsWithWordCountsAndCodeDeclarations() throws {
        let md = """
        # Launch Essay

        First paragraph with six clear words.

        ## Why Local Models Matter

        ```swift
        # not a markdown heading inside code fence
        ```

        Second section has eight clear words right here.

        ## Closing Thought

        Final short note.
        """
        let mdEntries = WorkspaceOutline.extract(from: md, pathExtension: "md")
        XCTAssertEqual(mdEntries.count, 3)
        XCTAssertEqual(mdEntries[0].line, 1)
        XCTAssertEqual(mdEntries[0].endLine, 15)
        XCTAssertEqual(mdEntries[0].kind, "h1")
        XCTAssertEqual(mdEntries[1].line, 5)
        XCTAssertEqual(mdEntries[1].endLine, 12)
        XCTAssertGreaterThan(mdEntries[1].wordCount ?? 0, 5)
        XCTAssertEqual(mdEntries[2].line, 13)
        XCTAssertEqual(mdEntries[2].endLine, 15)

        let stats = WorkspaceOutline.documentStats(for: md)
        XCTAssertGreaterThan(stats.words, 20)
        XCTAssertEqual(stats.readingMinutes, 1)

        let swiftCode = """
        // MARK: - Core
        public struct Engine {
            func start() {}
        }
        """
        let codeEntries = WorkspaceOutline.extract(from: swiftCode, pathExtension: "swift")
        XCTAssertEqual(codeEntries.map(\.kind), ["mark", "struct", "func"])
        XCTAssertEqual(codeEntries[1].line, 2)
        XCTAssertEqual(codeEntries[2].line, 3)
    }

    func testLineRangeEditingWithAnchorAndPureInsertion() throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        let initial = "# Title\n\nParagraph one.\n\nParagraph two.\n"
        try initial.write(to: dir.appendingPathComponent("post.md"), atomically: true, encoding: .utf8)

        let anchor = WorkspaceDiff.lineAnchor("Paragraph one.")
        let r1 = try ws.editFile(path: "post.md", hunks: [
            .init(startLine: 3, endLine: 3, newText: "Paragraph one, tightened.", anchor: anchor),
        ])
        XCTAssertEqual(r1.matchedBy, "lines")

        // Stale anchor must fail cleanly without editing.
        XCTAssertThrowsError(try ws.editFile(path: "post.md", hunks: [
            .init(startLine: 3, endLine: 3, newText: "Oops", anchor: "0000"),
        ]))

        // Pure insertion before line 5 (`endLine == startLine - 1`).
        _ = try ws.editFile(path: "post.md", hunks: [
            .init(startLine: 5, endLine: 4, newText: "Inserted transition.\n\n"),
        ])
        let final = try String(contentsOf: dir.appendingPathComponent("post.md"), encoding: .utf8)
        XCTAssertEqual(final, "# Title\n\nParagraph one, tightened.\n\nInserted transition.\n\nParagraph two.\n")
    }

    func testSearchFilesSupportsSingleFilePathAndContextLines() throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        try "one\ntwo\ntarget line\nfour\nfive\n".write(to: dir.appendingPathComponent("a.md"), atomically: true, encoding: .utf8)
        try "target line in b\n".write(to: dir.appendingPathComponent("b.md"), atomically: true, encoding: .utf8)

        let matches = try ws.searchFiles(query: "target", path: "a.md", contextLines: 1)
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].path, "a.md")
        XCTAssertEqual(matches[0].line, 3)
        XCTAssertTrue(matches[0].context?.contains("2| two") == true)
        XCTAssertTrue(matches[0].context?.contains("4| four") == true)
    }

    // MARK: - Protected Line & Range Locks

    func testLineLocksPersistAutoShiftAndEnforceHardApprovalGate() async throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        let draft = """
        # Launch Headline

        This opening hook is locked and must stay verbatim.

        Second paragraph is still rough and needs tightening.

        Third paragraph at the end.
        """ + "\n"
        try draft.write(to: dir.appendingPathComponent("draft.md"), atomically: true, encoding: .utf8)

        let locks = WorkspaceLockStore(storageDirectory: ws.stateDirectory)
        let added = locks.addLock(
            relativePath: "draft.md",
            startLine: 1,
            endLine: 3,
            label: "Headline and hook",
            fileContent: draft
        )
        XCTAssertEqual(added.startLine, 1)
        XCTAssertEqual(added.endLine, 3)

        // Persists across restarts (new WorkspaceLockStore reading same stateDirectory).
        let reloadedLocks = WorkspaceLockStore(storageDirectory: ws.stateDirectory)
        XCTAssertEqual(reloadedLocks.locks(for: "draft.md", content: draft).count, 1)

        // workspace_read_file surfaces lockedRanges + lockNote to the model.
        let readRes = ws.execute(call: call("workspace_read_file", ["path": .string("draft.md")]), locks: reloadedLocks)
        XCTAssertFalse(readRes.isError)
        XCTAssertTrue(readRes.jsonPayload.contains("lockedRanges"), readRes.jsonPayload)
        XCTAssertTrue(readRes.jsonPayload.contains("lines 1-3"), readRes.jsonPayload)

        // Grant a standing session write permission on draft.md.
        var prompts: [ToolAction] = []
        let perms = ToolPermissions(grants: [ToolGrant(kind: .write, scope: "draft.md")]) { action in
            prompts.append(action)
            return .deny
        }
        let history = WorkspaceEditHistory(storageDirectory: ws.stateDirectory, workspaceRoot: ws.rootURL)
        let exec = ToolExecutor(
            specialists: false,
            workspace: ws,
            web: false,
            permissions: perms,
            editHistory: history,
            lockStore: reloadedLocks
        )

        // 1. Editing UNLOCKED paragraph 5 uses the session grant without prompting.
        let unlockedEdit = await exec.execute(call("workspace_edit_file", [
            "path": .string("draft.md"),
            "old_text": .string("Second paragraph is still rough and needs tightening."),
            "new_text": .string("Second paragraph is crisp now."),
        ]))
        XCTAssertFalse(unlockedEdit.isError, unlockedEdit.summary)
        XCTAssertEqual(prompts.count, 0)

        // 2. Attempting to edit LOCKED line 3 MUST bypass the session grant and prompt!
        let lockedAttempt = await exec.execute(call("workspace_edit_file", [
            "path": .string("draft.md"),
            "old_text": .string("This opening hook is locked and must stay verbatim."),
            "new_text": .string("AI rewrote your hook."),
        ]))
        XCTAssertTrue(lockedAttempt.isError)
        XCTAssertEqual(prompts.count, 1, "Touching locked lines must always prompt even with a session grant")
        XCTAssertTrue(prompts[0].forcePrompt)
        XCTAssertTrue(prompts[0].warningLines.joined().contains("lines 1-3"))
        XCTAssertTrue(lockedAttempt.jsonPayload.contains("locked by the user"), lockedAttempt.jsonPayload)

        // 3. Adding lines ABOVE a locked paragraph auto-shifts its line numbers cleanly!
        let lockBottom = reloadedLocks.addLock(
            relativePath: "draft.md",
            startLine: 7,
            endLine: 7,
            label: "Closing line",
            fileContent: try String(contentsOf: dir.appendingPathComponent("draft.md"), encoding: .utf8)
        )
        XCTAssertEqual(lockBottom.startLine, 7)

        let insertAbove = await exec.execute(call("workspace_edit_file", [
            "path": .string("draft.md"),
            "old_text": .string("Second paragraph is crisp now."),
            "new_text": .string("Second paragraph is crisp now.\n\nAdded a brand new bridge paragraph."),
        ]))
        XCTAssertFalse(insertAbove.isError, insertAbove.summary)
        let shifted = reloadedLocks.locks(for: "draft.md")
        XCTAssertEqual(shifted.last?.startLine, 9, "Lock below insertion must auto-shift from line 7 to line 9")
        XCTAssertEqual(shifted.last?.endLine, 9)
    }

    func testInlineLockMarkersAreDetectedAutomatically() {
        let md = """
        # Intro
        <!-- da:lock Opening quote -->
        Never ship without reading the diff.
        <!-- da:unlock -->
        Body text here.
        """
        let locks = WorkspaceLockStore.extractInlineLocks(relativePath: "essay.md", content: md)
        XCTAssertEqual(locks.count, 1)
        XCTAssertEqual(locks[0].startLine, 2)
        XCTAssertEqual(locks[0].endLine, 4)
        XCTAssertEqual(locks[0].label, "Opening quote")
        XCTAssertEqual(locks[0].source, .inline)
    }

    // MARK: - Durable Disk History & Non-Destructive Restore

    func testDiskBackedHistoryPersistsAcrossRestartsAndRestoreSavesSafetyBackup() throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        let fileURL = dir.appendingPathComponent("chapter.md")
        try "Version one.\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let history1 = WorkspaceEditHistory(storageDirectory: ws.stateDirectory, workspaceRoot: ws.rootURL)
        let plan1 = try ws.planEdit(path: "chapter.md", hunks: [.init(oldText: "Version one.", newText: "Version two.")])
        _ = try ws.applyPlannedEdit(plan1)
        let rec1 = history1.record(mutation: .edit(plan1), toolName: "workspace_edit_file", summary: "v1 -> v2")

        let plan2 = try ws.planEdit(path: "chapter.md", hunks: [.init(oldText: "Version two.", newText: "Version three.")])
        _ = try ws.applyPlannedEdit(plan2)
        _ = history1.record(mutation: .edit(plan2), toolName: "workspace_edit_file", summary: "v2 -> v3")

        // Simulate CLI restart: new WorkspaceEditHistory loads persisted index + blobs from disk!
        let history2 = WorkspaceEditHistory(storageDirectory: ws.stateDirectory, workspaceRoot: ws.rootURL)
        XCTAssertEqual(history2.allRecords().count, 2)
        XCTAssertEqual(history2.summaries(for: "chapter.md").count, 2)

        // Restore back to Version one (before rec1): must save a safety backup of Version three first!
        let restored = try history2.restore(id: rec1.id, state: "before", in: ws)
        XCTAssertEqual(restored.restoredText, "Version one.\n")
        XCTAssertNotNil(restored.safetyRecordId)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "Version one.\n")

        // Even the restore itself is undoable via revert!
        let revertedRestore = try history2.revert(in: ws)
        XCTAssertEqual(revertedRestore.restoredText, "Version three.\n")
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "Version three.\n")
    }

    func testLongProseDiffLinesWordWrapCleanlyInsteadOfClipping() {
        let paragraph = "Good editing software stays out of the way of the lines you already love and gives you surgical control over the lines you are still shaping."
        let formatted = TerminalApprovalPrompt.formatPreviewLines(
            [ToolPreviewLine(kind: .removed, lineNumber: 25, text: paragraph)],
            palette: Palette(enabled: false),
            maxChars: 60
        )
        XCTAssertGreaterThan(formatted.count, 1)
        XCTAssertTrue(formatted[0].contains("25 - Good editing software"))
        let combined = formatted.joined(separator: " ")
        XCTAssertTrue(combined.contains("still shaping."), "Full prose sentence must remain visible when wrapped")
    }

    // MARK: - Workspace AGENTS.md Discovery & Scaffolding

    func testWorkspaceAgentsDiscoveryStarterTemplatesAndTruncation() throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        // Initially absent.
        XCTAssertNil(WorkspaceAgents.load(in: ws))
        XCTAssertNil(WorkspaceAgents.promptBlock(for: ws))

        // Create starter from writing template.
        let created = try WorkspaceAgents.createStarter(in: ws, template: .writing)
        XCTAssertEqual(created.relativePath, "AGENTS.md")
        XCTAssertFalse(created.truncated)
        XCTAssertGreaterThan(created.wordCount, 40)
        XCTAssertTrue(created.content.contains("Voice and style"))

        // Refuses to overwrite existing AGENTS.md.
        XCTAssertThrowsError(try WorkspaceAgents.createStarter(in: ws, template: .code))

        // Prompt block wraps instructions cleanly.
        let block = WorkspaceAgents.promptBlock(for: ws)
        XCTAssertNotNil(block)
        XCTAssertTrue(block?.contains("Workspace instructions from AGENTS.md:") == true)
        XCTAssertTrue(block?.contains("workspace_edit_file") == true)

        // Read-only workspace cannot scaffold AGENTS.md.
        let (roDir, roWs) = try makeWorkspace(writable: false)
        defer { try? FileManager.default.removeItem(at: roDir.deletingLastPathComponent()) }
        XCTAssertThrowsError(try WorkspaceAgents.createStarter(in: roWs, template: .writing))

        // Oversized AGENTS.md is safely capped at maxPromptBytes.
        let huge = String(repeating: "Keep prose concise and concrete.\n", count: 600)
        try huge.write(to: dir.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        let loadedHuge = try XCTUnwrap(WorkspaceAgents.load(in: ws))
        XCTAssertTrue(loadedHuge.truncated)
        XCTAssertLessThanOrEqual(loadedHuge.content.utf8.count, WorkspaceAgents.maxPromptBytes)
        XCTAssertTrue(WorkspaceAgents.promptBlock(for: ws)?.contains("truncated") == true)
    }

    func testWebWorkspacePaneAssetIsEmbedded() {
        let paneJS = Embedded.webTextAssets["js/workspace-pane.js"]
        let docJS = Embedded.webTextAssets["js/workspace-doc.js"]
        let browserJS = Embedded.webTextAssets["js/workspace-browser.js"]
        XCTAssertNotNil(paneJS)
        XCTAssertNotNil(docJS)
        XCTAssertNotNil(browserJS)
        XCTAssertTrue(docJS?.contains("segmentMarkdownBlocks") == true)
        XCTAssertTrue(docJS?.contains("parseFrontMatter") == true)
        XCTAssertTrue(paneJS?.contains("/v1/workspace/locks") == true)
        XCTAssertTrue(paneJS?.contains("/v1/workspace/restore") == true)
        XCTAssertTrue(paneJS?.contains("/v1/workspace/save") == true)
        XCTAssertTrue(paneJS?.contains("/v1/workspace/agents/init") == true)

        let md = Embedded.webTextAssets["js/markdown.js"]
        XCTAssertTrue(md?.contains("highlightCode") == true)
    }

    func testSecurityAndEdgeCaseRegressions() throws {
        let (dir, ws) = try makeWorkspace(writable: true)
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        // 1. NUL bytes are rejected in resolve and resolveForWrite.
        XCTAssertThrowsError(try ws.resolve("secret.key\0.txt"))
        XCTAssertThrowsError(try ws.resolveForWrite("secret.key\0.txt"))

        // 2. Markdown heading inline lock locks ONLY that heading line, not to EOF.
        let mdDoc = "# Locked Heading <!-- da:lock -->\n\nBody paragraph 1.\n\nBody paragraph 2.\n"
        let inlineLocks = WorkspaceLockStore.extractInlineLocks(relativePath: "post.md", content: mdDoc)
        XCTAssertEqual(inlineLocks.count, 1)
        XCTAssertEqual(inlineLocks[0].startLine, 1)
        XCTAssertEqual(inlineLocks[0].endLine, 1)

        // 3. Nested indentation is preserved when old_text had zero outer indent.
        let nestedSwift = """
        struct Foo {
            func bar() {
                let x = 1
                print(x)
            }
        }
        """
        try nestedSwift.write(to: dir.appendingPathComponent("Foo.swift"), atomically: true, encoding: .utf8)
        let indentPlan = try ws.planEdit(path: "Foo.swift", hunks: [
            .init(oldText: "func bar() {\n    let x = 1\n    print(x)\n}", newText: "func bar() {\n    let x = 2\n    print(x)\n}")
        ])
        _ = try ws.applyPlannedEdit(indentPlan)
        let updatedSwift = try String(contentsOf: dir.appendingPathComponent("Foo.swift"), encoding: .utf8)
        XCTAssertTrue(updatedSwift.contains("        let x = 2\n"), "Expected 8-space nested indent preserved:\n\(updatedSwift)")

        // 4. Multi-hunk lineRange edits apply bottom-up without drifting line numbers, and reject overlap.
        let numbered = "L1\nL2\nL3\nL4\nL5\n"
        try numbered.write(to: dir.appendingPathComponent("lines.txt"), atomically: true, encoding: .utf8)
        let multiPlan = try ws.planEdit(path: "lines.txt", hunks: [
            .init(startLine: 2, endLine: 2, newText: "L2a\nL2b"),
            .init(startLine: 4, endLine: 4, newText: "L4_updated"),
        ])
        _ = try ws.applyPlannedEdit(multiPlan)
        let multiOut = try String(contentsOf: dir.appendingPathComponent("lines.txt"), encoding: .utf8)
        XCTAssertEqual(multiOut, "L1\nL2a\nL2b\nL3\nL4_updated\nL5\n")
        XCTAssertThrowsError(try ws.planEdit(path: "lines.txt", hunks: [
            .init(startLine: 2, endLine: 4, newText: "A"),
            .init(startLine: 3, endLine: 5, newText: "B"),
        ]))

        // 5. Restoring a created file to "before" saves a safety snapshot before removing it.
        let history = WorkspaceEditHistory(storageDirectory: ws.stateDirectory, workspaceRoot: ws.rootURL)
        let createPlan = try ws.planWrite(path: "brand-new.md", content: "v1\n")
        _ = try ws.applyPlannedWrite(createPlan)
        let rec = history.record(mutation: .write(createPlan), toolName: "workspace_write_file", summary: "created")
        try "v2 manual edits\n".write(to: dir.appendingPathComponent("brand-new.md"), atomically: true, encoding: .utf8)
        let restored = try history.restore(id: rec.id, state: "before", in: ws)
        XCTAssertTrue(restored.removedCreatedFile)
        XCTAssertNotNil(restored.safetyRecordId)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("brand-new.md").path))
        // And the manual edits are recoverable from the safety snapshot!
        let recovered = try history.restore(id: try XCTUnwrap(restored.safetyRecordId), state: "before", in: ws)
        XCTAssertEqual(recovered.restoredText, "v2 manual edits\n")

        // 6. ServeRequestGuard blocks forged IPv6 Host and Sec-Fetch-Site: cross-site.
        XCTAssertFalse(ServeRequestGuard.isAllowedHost("evil.com:foo", extra: []))
        XCTAssertTrue(ServeRequestGuard.isAllowedHost("::1", extra: []))
        XCTAssertTrue(ServeRequestGuard.isCrossOrigin(headers: ["host": "127.0.0.1:8080", "sec-fetch-site": "cross-site"]))

        // 7. readFile handles Int.max limit without integer overflow.
        let overflowRead = try ws.readFile(path: "lines.txt", offset: 2, limit: Int.max)
        XCTAssertEqual(overflowRead.startLine, 2)
    }

    func testContentLockAllowsWritingAroundAndRelocatingContent() throws {
        let (dir, ws) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        let initial = """
        # Launch Post

        Keep this exact headline sentence.
        And keep this second locked line.

        Closing paragraph.
        """ + "\n"
        try initial.write(to: dir.appendingPathComponent("post.md"), atomically: true, encoding: .utf8)

        let locks = WorkspaceLockStore(storageDirectory: ws.stateDirectory)
        let locked = locks.addLock(
            relativePath: "post.md",
            startLine: 3,
            endLine: 4,
            label: "Core claim",
            fileContent: initial
        )
        XCTAssertEqual(locked.startLine, 3)
        XCTAssertEqual(locked.endLine, 4)

        // 1. Writing around the locked block (adding text before AND after it in one edit) must NOT trigger a lock conflict!
        let wrapPlan = try ws.planEdit(
            path: "post.md",
            hunks: [
                .init(
                    oldText: "Keep this exact headline sentence.\nAnd keep this second locked line.",
                    newText: "New intro paragraph.\n\nKeep this exact headline sentence.\nAnd keep this second locked line.\n\nNew follow-up note."
                ),
            ],
            locks: locks
        )
        XCTAssertTrue(wrapPlan.touchedLocks.isEmpty, "Writing around locked content must be allowed")
        XCTAssertFalse(wrapPlan.action.forcePrompt)
        _ = try ws.applyPlannedEdit(wrapPlan, locks: locks)

        // The lock must automatically shift from lines 3-4 to lines 5-6!
        let shifted = locks.locks(for: "post.md")
        XCTAssertEqual(shifted.count, 1)
        XCTAssertEqual(shifted[0].startLine, 5)
        XCTAssertEqual(shifted[0].endLine, 6)

        // 2. Reorganizing the document so the locked block moves even further down must also succeed and track it!
        let movePlan = try ws.planWrite(
            path: "post.md",
            content: """
            # Launch Post

            Section A
            Line A1
            Line A2

            Section B
            Keep this exact headline sentence.
            And keep this second locked line.

            Closing paragraph.
            """ + "\n",
            locks: locks
        )
        XCTAssertTrue(movePlan.touchedLocks.isEmpty, "Moving locked content verbatim must be allowed")
        XCTAssertFalse(movePlan.action.forcePrompt)
        _ = try ws.applyPlannedWrite(movePlan, locks: locks)

        let relocated = locks.locks(for: "post.md")
        XCTAssertEqual(relocated.count, 1)
        XCTAssertEqual(relocated[0].startLine, 8)
        XCTAssertEqual(relocated[0].endLine, 9)

        // 3. Modifying a single word inside the locked block or inserting a line strictly inside it MUST still force confirmation!
        let modifyPlan = try ws.planEdit(
            path: "post.md",
            hunks: [
                .init(
                    oldText: "Keep this exact headline sentence.",
                    newText: "Change this exact headline sentence."
                ),
            ],
            locks: locks
        )
        XCTAssertEqual(modifyPlan.touchedLocks.count, 1)
        XCTAssertTrue(modifyPlan.action.forcePrompt)

        let splitPlan = try ws.planEdit(
            path: "post.md",
            hunks: [
                .init(
                    oldText: "Keep this exact headline sentence.\nAnd keep this second locked line.",
                    newText: "Keep this exact headline sentence.\nInserted inside lock.\nAnd keep this second locked line."
                ),
            ],
            locks: locks
        )
        XCTAssertEqual(splitPlan.touchedLocks.count, 1)
        XCTAssertTrue(splitPlan.action.forcePrompt)
    }
}
