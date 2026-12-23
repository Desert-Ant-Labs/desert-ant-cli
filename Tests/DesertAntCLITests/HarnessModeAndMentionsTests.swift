import Foundation
import XCTest
@testable import DesertAntCLI

final class HarnessModeAndMentionsTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-mode-mentions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testHarnessModeCycleAndPlanModeBlocksMutationsFailClosed() async throws {
        // Safe cycle: default ask -> plan (read-only) -> auto-edit -> ask
        XCTAssertEqual(HarnessMode.ask.next(hasWritableWorkspace: true), .plan)
        XCTAssertEqual(HarnessMode.plan.next(hasWritableWorkspace: true), .autoEdit)
        XCTAssertEqual(HarnessMode.autoEdit.next(hasWritableWorkspace: true), .ask)
        // Without writable workspace, cycle skips auto-edit cleanly.
        XCTAssertEqual(HarnessMode.plan.next(hasWritableWorkspace: false), .ask)

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "hello\n".write(to: dir.appendingPathComponent("note.md"), atomically: true, encoding: .utf8)
        let ws = try WorkspaceScope(directory: dir.path, writable: true)

        // Even with auto-edit permissions, Plan mode omits mutating defs and blocks writes/commands fail-closed!
        let perms = ToolPermissions(autoEdit: true, alwaysAllowWeb: true) { _ in .once }
        let planExec = ToolExecutor(
            specialists: true,
            mode: .plan,
            workspace: ws,
            web: false,
            permissions: perms
        )
        let planDefNames = Set(planExec.definitions().map(\.name))
        XCTAssertFalse(planDefNames.contains("workspace_edit_file"))
        XCTAssertFalse(planDefNames.contains("workspace_write_file"))
        XCTAssertFalse(planDefNames.contains(WorkspaceRunner.toolName))

        // Case-insensitive specialist output write key must also be blocked in Plan mode.
        let specWrite = ParsedToolCall(
            id: "s1",
            name: SpecialistDispatcher.toolName,
            arguments: .object([
                "specialist": .string("clear"),
                "input": .string("a.wav"),
                "options": .object(["Output": .string("out.wav")]),
            ])
        )
        XCTAssertNotNil(HarnessMode.blockedReasonInPlanMode(for: specWrite))

        let editCall = ParsedToolCall(
            id: "e1",
            name: "workspace_edit_file",
            arguments: .object(["path": .string("note.md"), "old_text": .string("hello"), "new_text": .string("changed")])
        )
        let editRes = await planExec.execute(editCall)
        XCTAssertTrue(editRes.isError)
        XCTAssertTrue(editRes.declined)
        XCTAssertTrue(editRes.jsonPayload.contains("Plan mode"))
        // Disk remains untouched.
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("note.md"), encoding: .utf8), "hello\n")

        let runCall = ParsedToolCall(
            id: "r1",
            name: WorkspaceRunner.toolName,
            arguments: .object(["command": .string("echo hi")])
        )
        let runRes = await planExec.execute(runCall)
        XCTAssertTrue(runRes.isError)
        XCTAssertTrue(runRes.jsonPayload.contains("Plan mode"))

        // Read-only tools still succeed in Plan mode.
        let readCall = ParsedToolCall(
            id: "rd1",
            name: "workspace_read_file",
            arguments: .object(["path": .string("note.md")])
        )
        let readRes = await planExec.execute(readCall)
        XCTAssertFalse(readRes.isError)
        XCTAssertTrue(readRes.jsonPayload.contains("hello"))
    }

    func testMentionResolverSuggestsFilesAndHeadingsAndResolvesSafely() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let docs = dir.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let guide = """
        # Guide

        ## Setup

        Install with brew.

        ## Pricing

        Free and local.
        """ + "\n"
        try guide.write(to: docs.appendingPathComponent("guide.md"), atomically: true, encoding: .utf8)
        try "secret=123\n".write(to: dir.appendingPathComponent(".env"), atomically: true, encoding: .utf8)

        let ws = try WorkspaceScope(directory: dir.path, writable: true)

        // File suggestion
        let fileHits = MentionResolver.suggest(query: "gui", in: ws)
        XCTAssertEqual(fileHits.first?.path, "docs/guide.md")
        XCTAssertEqual(fileHits.first?.kind, "file")

        // Heading suggestion
        let headingHits = MentionResolver.suggest(query: "docs/guide.md#set", in: ws)
        XCTAssertEqual(headingHits.count, 1)
        XCTAssertEqual(headingHits.first?.heading, "Setup")
        XCTAssertEqual(headingHits.first?.insertText, "docs/guide.md#Setup")

        // Prompt mention resolution: resolves @docs/guide.md#Setup, ignores email & secret .env & missing paths!
        let prompt = "Tighten @docs/guide.md#Setup, email jane@example.com, ignore @.env and @../etc/passwd."
        let resolved = MentionResolver.resolveMentions(in: prompt, workspace: ws)
        XCTAssertEqual(resolved.mentions.count, 1)
        XCTAssertEqual(resolved.mentions.first?.path, "docs/guide.md")
        XCTAssertEqual(resolved.mentions.first?.heading, "Setup")
        XCTAssertTrue(resolved.contextBlock?.contains("<attached_file ") == true)
        XCTAssertTrue(resolved.contextBlock?.contains("Install with brew.") == true)
        XCTAssertFalse(resolved.contextBlock?.contains("Free and local.") == true)
        XCTAssertFalse(resolved.contextBlock?.contains("secret=123") == true)

        // Quoted path with spaces in suggest() and resolveMentions()
        let spacedDir = dir.appendingPathComponent("my notes")
        try FileManager.default.createDirectory(at: spacedDir, withIntermediateDirectories: true)
        try "# Draft\n\n## My Section\n\nSpaced content here.\n".write(
            to: spacedDir.appendingPathComponent("plan.md"),
            atomically: true,
            encoding: .utf8
        )
        let spacedHits = MentionResolver.suggest(query: "\"my notes/plan.md#My", in: ws)
        XCTAssertEqual(spacedHits.first?.heading, "My Section")
        let spacedResolved = MentionResolver.resolveMentions(in: "Edit @\"my notes/plan.md#My Section\"", workspace: ws)
        XCTAssertEqual(spacedResolved.mentions.count, 1)
        XCTAssertTrue(spacedResolved.contextBlock?.contains("Spaced content here.") == true)
    }
}
