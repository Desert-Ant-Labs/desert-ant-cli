import Foundation
import XCTest
@testable import DesertAntCLI

final class HarnessIntelligenceTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-harness-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testWorkspaceProfileDetectsCodeAndCommands() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        try "// swift-tools-version:6.0\n".write(to: dir.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        let src = dir.appendingPathComponent("Sources")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try "struct App {}\n".write(to: src.appendingPathComponent("App.swift"), atomically: true, encoding: .utf8)

        let ws = try WorkspaceScope(directory: dir.path, writable: true)
        let summary = WorkspaceProfile.inspect(workspace: ws)
        XCTAssertEqual(summary.kind, .code)
        XCTAssertFalse(summary.isObsidianVault)
        XCTAssertTrue(summary.detectedCommands.contains(where: { $0.command == "swift test" }))

        let prompt = WorkspaceProfile.promptBlock(for: ws)
        XCTAssertTrue(prompt.contains("Code project"))
        XCTAssertTrue(prompt.contains("swift test"))
    }

    func testWorkspaceProfileDetectsObsidianWritingVault() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        try "# Launch Essay\n\nLocal models should feel effortless for writers.\n".write(
            to: dir.appendingPathComponent("essay.md"),
            atomically: true,
            encoding: .utf8
        )
        try "# Notes\n\nSee [[essay]] for the draft.\n".write(
            to: dir.appendingPathComponent("notes.md"),
            atomically: true,
            encoding: .utf8
        )

        let ws = try WorkspaceScope(directory: dir.path, writable: true)
        let summary = WorkspaceProfile.inspect(workspace: ws)
        XCTAssertEqual(summary.kind, .writing)
        XCTAssertTrue(summary.isObsidianVault)
        XCTAssertEqual(summary.notableNotes.count, 2)

        let prompt = WorkspaceProfile.promptBlock(for: ws)
        XCTAssertTrue(prompt.contains("Obsidian vault"))
        XCTAssertTrue(prompt.contains("essay.md"))
    }

    func testTypographicEditRecoveryHandlesCurlyQuotes() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("draft.md")
        // Prose with curly quotes and non-breaking space.
        let original = "# Intro\n\nPaul said \u{201C}keep it\u{00A0}simple\u{201D} when we started.\n"
        try original.write(to: file, atomically: true, encoding: .utf8)

        let ws = try WorkspaceScope(directory: dir.path, writable: true)
        // Small model emits straight ASCII quotes and regular spaces.
        let plan = try ws.planEdit(path: "draft.md", hunks: [
            WorkspaceScope.EditHunk(
                oldText: "Paul said \"keep it simple\" when we started.",
                newText: "Paul said \"make it effortless\" when we started."
            ),
        ])
        XCTAssertEqual(plan.matchedBy, "typographic")
        let res = try ws.applyPlannedEdit(plan)
        XCTAssertEqual(res.replacements, 1)
        let updated = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(updated.contains("make it effortless"))
    }

    func testHeadingTargetedEditPreservesHeadingAndReplacesSection() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("guide.md")
        let original = """
        # Guide

        ## Setup

        Old setup paragraph.
        Second line of setup.

        ## Usage

        Keep usage untouched.
        """ + "\n"
        try original.write(to: file, atomically: true, encoding: .utf8)

        let ws = try WorkspaceScope(directory: dir.path, writable: true)
        let plan = try ws.planEdit(path: "guide.md", hunks: [
            WorkspaceScope.EditHunk(heading: "Setup", newText: "Run `da chat` to start right away."),
        ])
        XCTAssertEqual(plan.matchedBy, "heading")
        _ = try ws.applyPlannedEdit(plan)
        let updated = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(updated.contains("## Setup\n\nRun `da chat` to start right away."))
        XCTAssertTrue(updated.contains("## Usage\n\nKeep usage untouched."))
        XCTAssertFalse(updated.contains("Old setup paragraph."))
    }

    func testCompactSpecialistDispatcherReducesSchemaCountAndUnwraps() throws {
        let perms = ToolPermissions.denyAll
        let compact = ToolExecutor(specialists: true, compactSpecialists: true, workspace: nil, web: false, permissions: perms)
        let full = ToolExecutor(specialists: true, compactSpecialists: false, workspace: nil, web: false, permissions: perms)

        XCTAssertEqual(compact.definitions().map(\.name), [SpecialistDispatcher.toolName])
        XCTAssertGreaterThan(full.definitions().count, 10)

        // Writable workspace sessions with specialists enabled must still expose `run_specialist`.
        let wsTmp = FileManager.default.temporaryDirectory.appendingPathComponent("da-spec-ws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: wsTmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: wsTmp) }
        let ws = try WorkspaceScope(directory: wsTmp.path, writable: true)
        let wsCompact = ToolExecutor(specialists: true, compactSpecialists: true, workspace: ws, web: false, permissions: perms)
        XCTAssertTrue(wsCompact.definitions().map(\.name).contains(SpecialistDispatcher.toolName))
        XCTAssertTrue(SpecialistDispatcher.promptBlock().contains("run_specialist"))
        // Backward compatibility: direct desertant_<id> names remain accepted.
        XCTAssertTrue(compact.allowedToolNames().contains("desertant_redact"))
        XCTAssertTrue(compact.allowedToolNames().contains("redact"))
        XCTAssertTrue(compact.allowedToolNames().contains(SpecialistDispatcher.toolName))

        let call = ParsedToolCall(
            id: "c1",
            name: SpecialistDispatcher.toolName,
            arguments: .object([
                "specialist": .string("redact"),
                "input": .string("Email me at jane@example.com"),
            ])
        )
        guard case .call(let unwrapped) = SpecialistDispatcher.unwrap(call) else {
            return XCTFail("Expected unwrapped call")
        }
        XCTAssertEqual(unwrapped.name, "desertant_redact")
        if case .object(let obj) = unwrapped.arguments {
            XCTAssertEqual(obj["text"], .string("Email me at jane@example.com"))
        } else {
            XCTFail("Expected object arguments")
        }

        // Modality-gated typed tools: pure coding prompts have zero specialist prompt overhead.
        XCTAssertNil(SpecialistDispatcher.promptBlock(for: "Fix the failing unit test in auth.py", workspace: ws))

        // PII / audio / vision intents surface focused typed schemas with explicit parameters.
        let piiExec = ToolExecutor(
            specialists: true,
            compactSpecialists: true,
            workspace: ws,
            web: false,
            permissions: perms,
            userText: "Anonymize all customer tickets in tickets/ and save to redacted/"
        )
        XCTAssertTrue(piiExec.definitions().map(\.name).contains("redact_pii"))
        XCTAssertTrue(piiExec.definitions().map(\.name).contains(SpecialistDispatcher.toolName))
        XCTAssertNotNil(SpecialistDispatcher.promptBlock(for: "Anonymize customer tickets", workspace: ws))
        XCTAssertNotNil(SpecialistDispatcher.promptBlock(for: "Replace the personal details in the text below with the Redact tool", workspace: ws))

        // Regression: a folder containing an image must NOT hide run_specialist or redact_pii.
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: wsTmp.appendingPathComponent("photo.png"))
        let mixedExec = ToolExecutor(
            specialists: true,
            compactSpecialists: true,
            workspace: ws,
            web: false,
            permissions: perms,
            userText: "Replace the personal details in the text below with the Redact tool"
        )
        let mixedNames = Set(mixedExec.definitions().map(\.name))
        XCTAssertTrue(mixedNames.contains("redact_pii"))
        XCTAssertTrue(mixedNames.contains(SpecialistDispatcher.toolName))
        XCTAssertTrue(mixedNames.contains("analyze_photos"))

        // Unwrapping clean_audio maps output_path -> output + force: true cleanly.
        let cleanCall = ParsedToolCall(
            id: "c2",
            name: "clean_audio",
            arguments: .object(["path": .string("voice_memo.wav"), "output_path": .string("voice_memo_clean.wav")])
        )
        guard case .call(let cleanUnwrapped) = SpecialistDispatcher.unwrapTyped(cleanCall),
              case .object(let cleanArgs) = cleanUnwrapped.arguments else {
            return XCTFail("Expected clean_audio to unwrap to desertant_clear")
        }
        XCTAssertEqual(cleanUnwrapped.name, "desertant_clear")
        XCTAssertEqual(cleanArgs["output"], .string("voice_memo_clean.wav"))
        XCTAssertEqual(cleanArgs["force"], .bool(true))

        // Bare folder glob matches nested files (prevents 0-file returns on small models).
        XCTAssertTrue(WorkspaceSearch.matchesGlob("uploads/beach.png", pattern: "uploads"))
        XCTAssertTrue(WorkspaceSearch.matchesGlob("uploads/beach.png", pattern: "uploads/"))
    }

    func testToolLoopGuardDetectsRepeatsAndScalesBudgetsForSmallModels() {
        XCTAssertEqual(BasicToolLoopGuard.inferTier(modelID: "qwen3.5-4b", contextWindow: 65_536), .small)
        XCTAssertEqual(BasicToolLoopGuard.inferTier(modelID: "gemma-4-e4b", contextWindow: 131_072), .small)
        XCTAssertEqual(BasicToolLoopGuard.inferTier(modelID: "qwen4-35b-a3b", contextWindow: 131_072), .medium)

        let smallBudget = BasicToolLoopGuard.effectiveReadBytes(modelID: "qwen3.5-4b", contextWindow: 32_768, contextUsed: 4_000)
        let largeBudget = BasicToolLoopGuard.effectiveReadBytes(modelID: "qwen4-35b-a3b", contextWindow: 131_072, contextUsed: 4_000)
        XCTAssertLessThan(smallBudget, largeBudget)

        let guardObj = BasicToolLoopGuard()
        let call = ParsedToolCall(
            id: "c1",
            name: "workspace_edit_file",
            arguments: .object(["path": .string("notes.md"), "old_text": .string("missing"), "new_text": .string("x")])
        )
        let failResult = ToolExecutionResult(
            toolName: "workspace_edit_file",
            specialistID: "workspace_edit_file",
            summary: "not found",
            jsonPayload: #"{"error":"not found"}"#,
            elapsedMs: 1,
            isError: true
        )
        XCTAssertNil(guardObj.recordAndEvaluate(call: call, result: failResult))
        let hint = guardObj.recordAndEvaluate(call: call, result: failResult)
        XCTAssertNotNil(hint)
        XCTAssertTrue(hint?.contains("Loop notice") == true)
    }
}
