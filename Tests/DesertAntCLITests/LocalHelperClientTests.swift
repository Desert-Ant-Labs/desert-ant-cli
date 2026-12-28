import Foundation
import XCTest
@testable import DesertAntCLI

final class LocalHelperClientTests: XCTestCase {

    // MARK: - Environment Configuration

    func testDisabledByDefaultWhenEnvUnset() {
        let cfg = LocalHelperClient.Config.fromEnvironment([:])
        XCTAssertNil(cfg.helperURL)
        XCTAssertEqual(cfg.helperModel, "default")
        XCTAssertFalse(cfg.distillEnabled)
        XCTAssertFalse(cfg.applyEnabled)
        XCTAssertNil(cfg.criticURL)
        XCTAssertEqual(cfg.criticModel, "default")
        XCTAssertNil(LocalHelperClient.criticTarget(from: [:]))
    }

    func testFeatureFlagsStayDisabledWithoutHelperURL() {
        let cfg = LocalHelperClient.Config.fromEnvironment([
            "DESERTANT_HELPER_DISTILL": "1",
            "DESERTANT_HELPER_APPLY": "true",
            "DESERTANT_HELPER_MODEL": "qwen3-4b",
        ])
        XCTAssertNil(cfg.helperURL)
        XCTAssertFalse(cfg.distillEnabled)
        XCTAssertFalse(cfg.applyEnabled)
        XCTAssertEqual(cfg.helperModel, "qwen3-4b")
    }

    func testHelperAndCriticEnvParsing() {
        let cfg = LocalHelperClient.Config.fromEnvironment([
            "DESERTANT_HELPER_URL": "  http://127.0.0.1:18438///  ",
            "DESERTANT_HELPER_MODEL": "Qwen3-4B",
            "DESERTANT_HELPER_DISTILL": "1",
            "DESERTANT_HELPER_APPLY": "0",
            "DESERTANT_CRITIC_URL": "http://127.0.0.1:18439/",
            "DESERTANT_CRITIC_MODEL": "critic-4b",
        ])
        XCTAssertEqual(cfg.helperURL, "http://127.0.0.1:18438")
        XCTAssertEqual(cfg.helperModel, "Qwen3-4B")
        XCTAssertTrue(cfg.distillEnabled)
        XCTAssertFalse(cfg.applyEnabled)
        XCTAssertEqual(cfg.criticURL, "http://127.0.0.1:18439")
        XCTAssertEqual(cfg.criticModel, "critic-4b")

        let critic = LocalHelperClient.criticTarget(from: [
            "DESERTANT_CRITIC_URL": "http://127.0.0.1:18439/",
            "DESERTANT_CRITIC_MODEL": "critic-4b",
        ])
        XCTAssertEqual(critic?.url, "http://127.0.0.1:18439")
        XCTAssertEqual(critic?.model, "critic-4b")
    }

    func testHelperDefaultsBothHooksOnWhenURLSet() {
        let cfg = LocalHelperClient.Config.fromEnvironment([
            "DESERTANT_HELPER_URL": "http://127.0.0.1:18438",
        ])
        XCTAssertEqual(cfg.helperURL, "http://127.0.0.1:18438")
        XCTAssertEqual(cfg.helperModel, "default")
        XCTAssertTrue(cfg.distillEnabled)
        XCTAssertTrue(cfg.applyEnabled)
    }

    func testInvalidURLIsIgnored() {
        let cfg = LocalHelperClient.Config.fromEnvironment([
            "DESERTANT_HELPER_URL": "not-a-url",
            "DESERTANT_CRITIC_URL": "ftp://127.0.0.1:21",
        ])
        XCTAssertNil(cfg.helperURL)
        XCTAssertFalse(cfg.distillEnabled)
        XCTAssertFalse(cfg.applyEnabled)
        XCTAssertNil(cfg.criticURL)
    }

    func testChatCompletionsURLNormalization() {
        XCTAssertEqual(
            LocalHelperClient.chatCompletionsURL(from: "http://127.0.0.1:18438")?.absoluteString,
            "http://127.0.0.1:18438/v1/chat/completions"
        )
        XCTAssertEqual(
            LocalHelperClient.chatCompletionsURL(from: "http://127.0.0.1:18438/")?.absoluteString,
            "http://127.0.0.1:18438/v1/chat/completions"
        )
        XCTAssertEqual(
            LocalHelperClient.chatCompletionsURL(from: "http://127.0.0.1:18438/v1")?.absoluteString,
            "http://127.0.0.1:18438/v1/chat/completions"
        )
        XCTAssertEqual(
            LocalHelperClient.chatCompletionsURL(from: "http://127.0.0.1:18438/v1/chat/completions")?.absoluteString,
            "http://127.0.0.1:18438/v1/chat/completions"
        )
        XCTAssertNil(LocalHelperClient.chatCompletionsURL(from: ""))
    }

    // MARK: - Think Tag Stripping

    func testStripThinkingBlocks() {
        XCTAssertEqual(
            LocalHelperClient.stripThinkingBlocks("<think>internal reasoning</think>final answer"),
            "final answer"
        )
        XCTAssertEqual(
            LocalHelperClient.stripThinkingBlocks("<THINK>\nstep 1\nstep 2\n</THINK>\n\n{\"ok\":true}\n"),
            "{\"ok\":true}"
        )
        XCTAssertEqual(
            LocalHelperClient.stripThinkingBlocks("<think>a</think>keep1\n<think>b</think>keep2"),
            "keep1\nkeep2"
        )
        XCTAssertEqual(
            LocalHelperClient.stripThinkingBlocks("<think>truncated without closing tag"),
            ""
        )
        XCTAssertEqual(
            LocalHelperClient.stripThinkingBlocks("prompt primed reasoning\n</think>\n{\"old_text\":\"a\",\"new_text\":\"b\"}"),
            "{\"old_text\":\"a\",\"new_text\":\"b\"}"
        )
        XCTAssertEqual(
            LocalHelperClient.stripThinkingBlocks("  plain output  "),
            "plain output"
        )
    }

    // MARK: - Hook 1: Distiller Gating & Size Reduction

    func testDistillEligibilityAndProtectedInstructionFiles() {
        let codeArgs: ToolJSONValue = .object(["path": .string("Sources/App/Parser.swift")])
        // Untargeted huge file (> 24 KB) is eligible
        XCTAssertTrue(LocalHelperClient.shouldDistill(
            toolName: "workspace_read_file",
            arguments: codeArgs,
            argSummary: "Sources/App/Parser.swift",
            payloadBytes: 25_000
        ))
        // Targeted line slice (offset/limit) MUST stay verbatim even if large
        XCTAssertFalse(LocalHelperClient.shouldDistill(
            toolName: "workspace_read_file",
            arguments: .object(["path": .string("Sources/App/Parser.swift"), "offset": .number(100), "limit": .number(200)]),
            argSummary: "Sources/App/Parser.swift",
            payloadBytes: 28_000
        ))
        // Normal-sized read (<= 24 KB) stays verbatim
        XCTAssertFalse(LocalHelperClient.shouldDistill(
            toolName: "workspace_read_file",
            arguments: codeArgs,
            argSummary: "Sources/App/Parser.swift",
            payloadBytes: 18_000
        ))
        // Noisy test/build command > 24 KB is eligible
        XCTAssertTrue(LocalHelperClient.shouldDistill(
            toolName: "workspace_run",
            arguments: .object(["command": .string("swift test")]),
            argSummary: "swift test",
            payloadBytes: 26_000
        ))
        // Explicit sed -n viewer <= 24 KB stays verbatim
        XCTAssertFalse(LocalHelperClient.shouldDistill(
            toolName: "workspace_run",
            arguments: .object(["command": .string("sed -n '100,260p' django/db/models/query.py")]),
            argSummary: "sed -n '100,260p'",
            payloadBytes: 18_000
        ))
        XCTAssertTrue(LocalHelperClient.shouldDistill(
            toolName: "workspace_search_files",
            arguments: .object(["query": .string("planMutation")]),
            argSummary: "planMutation",
            payloadBytes: 26_000
        ))

        // Below threshold (<= 24,000 bytes)
        XCTAssertFalse(LocalHelperClient.shouldDistill(
            toolName: "workspace_run",
            arguments: .object(["command": .string("swift test")]),
            argSummary: "swift test",
            payloadBytes: 24_000
        ))

        // Error output or non-eligible tool
        XCTAssertFalse(LocalHelperClient.shouldDistill(
            toolName: "workspace_run",
            arguments: .object(["command": .string("swift test")]),
            argSummary: "swift test",
            payloadBytes: 20_000,
            isError: true
        ))
        XCTAssertFalse(LocalHelperClient.shouldDistill(
            toolName: "workspace_edit_file",
            arguments: codeArgs,
            argSummary: "Sources/App/Parser.swift",
            payloadBytes: 28_000
        ))
        XCTAssertFalse(LocalHelperClient.shouldDistill(
            toolName: "context_expand",
            arguments: .object(["id": .string("a001")]),
            argSummary: "a001",
            payloadBytes: 28_000
        ))

        // Protected instruction/rule files must never be distilled.
        let protectedPaths = [
            "RULES.md",
            "docs/conventions.md",
            "CONTRIBUTING.md",
            "CHANGELOG.md",
            "README.md",
            "docs/SPEC.txt",
            "handbook/overview.md",
            "METHOD.md",
            "questions.md",
            "notes/architecture.md",
        ]
        for path in protectedPaths {
            XCTAssertFalse(
                LocalHelperClient.shouldDistill(
                    toolName: "workspace_read_file",
                    arguments: .object(["path": .string(path)]),
                    argSummary: path,
                    payloadBytes: 28_000
                ),
                "Expected \(path) to be excluded from distillation"
            )
        }
    }

    func testDistillationSizeReductionGate() {
        let originalBytes = 4_000
        // Empty -> rejected
        XCTAssertFalse(LocalHelperClient.isDistillationWorthwhile(distilled: "   \n", originalBytes: originalBytes))
        // Exactly 25% smaller (3,000 bytes vs 4,000 bytes) -> accepted
        XCTAssertTrue(LocalHelperClient.isDistillationWorthwhile(
            distilled: String(repeating: "a", count: 3_000),
            originalBytes: originalBytes
        ))
        // Only 24.975% smaller (3,001 bytes vs 4,000 bytes) -> rejected
        XCTAssertFalse(LocalHelperClient.isDistillationWorthwhile(
            distilled: String(repeating: "a", count: 3_001),
            originalBytes: originalBytes
        ))
        // Larger than original -> rejected
        XCTAssertFalse(LocalHelperClient.isDistillationWorthwhile(
            distilled: String(repeating: "a", count: 5_000),
            originalBytes: originalBytes
        ))

        let header = LocalHelperClient.distilledHeader(rawBytes: 10_240, artifactID: "a007")
        XCTAssertTrue(header.contains("Desert Ant Scout"))
        XCTAssertTrue(header.contains("10.0KB"))
        XCTAssertTrue(header.contains("[artifact:a007]"))
        XCTAssertTrue(header.contains("context_expand"))
    }

    // MARK: - Hook 2: Edit Recovery Anchor Extraction & Safety Checks

    func testEditMatchErrorClassification() {
        XCTAssertTrue(LocalHelperClient.isEditMatchError("old_text was not found in 'App.swift'."))
        XCTAssertTrue(LocalHelperClient.isEditMatchError("old_text matched 3 times in 'App.swift' (lines 10, 20, 30)."))
        XCTAssertTrue(LocalHelperClient.isEditMatchError("Heading 'Intro' matched multiple sections."))
        XCTAssertTrue(LocalHelperClient.isEditMatchError("The snippet did not match any lines."))
        XCTAssertTrue(LocalHelperClient.isEditMatchError("Found 2 occurrences in file."))
        XCTAssertTrue(LocalHelperClient.isEditMatchError("Anchor mismatch at line 12 of 'App.swift'."))

        XCTAssertFalse(LocalHelperClient.isEditMatchError("File not found: 'Missing.swift'."))
        XCTAssertFalse(LocalHelperClient.isEditMatchError("'new_text' is identical to 'old_text'; no change to make."))
        XCTAssertFalse(LocalHelperClient.isEditMatchError("Folder 'work' is read-only."))
    }

    func testExtractEditAnchorsFormats() {
        // Plain JSON
        let plain = #"{"old_text": "let x = 1", "new_text": "let x = 2"}"#
        XCTAssertEqual(
            LocalHelperClient.extractEditAnchors(from: plain),
            [.init(oldText: "let x = 1", newText: "let x = 2")]
        )

        // Thinking tag + fenced JSON + braces inside strings
        let fenced = """
        <think>Look at {fake} first.</think>
        ```json
        {"old_text": "if ok { return \\"}\\" }", "new_text": "if ok { return \\"done\\" }"}
        ```
        """
        XCTAssertEqual(
            LocalHelperClient.extractEditAnchors(from: fenced),
            [.init(oldText: "if ok { return \"}\" }", newText: "if ok { return \"done\" }")]
        )

        // Multi-hunk edits array
        let multi = #"Here is the fix: {"edits": [{"old_text": "a = 1", "new_text": "a = 2"}, {"old_text": "b = 3", "new_text": "b = 4"}]}"#
        XCTAssertEqual(
            LocalHelperClient.extractEditAnchors(from: multi),
            [
                .init(oldText: "a = 1", newText: "a = 2"),
                .init(oldText: "b = 3", newText: "b = 4"),
            ]
        )

        // Invalid / non-anchor JSON
        XCTAssertNil(LocalHelperClient.extractEditAnchors(from: "no json here"))
        XCTAssertNil(LocalHelperClient.extractEditAnchors(from: #"{"old_text": "only old"}"#))
    }

    func testValidateAnchorsSafetyChecks() {
        let disk = """
        func alpha() -> Int {
            return 1
        }

        func beta() -> Int {
            return 1
        }
        """

        // Unique verbatim match -> valid
        XCTAssertTrue(LocalHelperClient.validateAnchors(
            [.init(oldText: "func alpha() -> Int {\n    return 1\n}", newText: "func alpha() -> Int {\n    return 42\n}")],
            against: disk
        ))

        // Ambiguous match (appears twice) -> rejected
        XCTAssertFalse(LocalHelperClient.validateAnchors(
            [.init(oldText: "    return 1", newText: "    return 42")],
            against: disk
        ))

        // Missing substring -> rejected
        XCTAssertFalse(LocalHelperClient.validateAnchors(
            [.init(oldText: "func gamma() -> Int {", newText: "func gamma() -> String {")],
            against: disk
        ))

        // Identical old_text and new_text -> rejected
        XCTAssertFalse(LocalHelperClient.validateAnchors(
            [.init(oldText: "func alpha() -> Int {", newText: "func alpha() -> Int {")],
            against: disk
        ))

        // Empty old_text -> rejected
        XCTAssertFalse(LocalHelperClient.validateAnchors(
            [.init(oldText: "", newText: "something")],
            against: disk
        ))

        // CRLF normalization on disk works cleanly
        let crlfDisk = "line1\r\nlet timeout = 10\r\nline3\r\n"
        XCTAssertTrue(LocalHelperClient.validateAnchors(
            [.init(oldText: "let timeout = 10", newText: "let timeout = 30")],
            against: crlfDisk
        ))
    }

    func testRecoveredEditCallPassesThroughPlanMutationAndHistory() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("da-helper-apply-\(UUID().uuidString)")
        let dir = base.appendingPathComponent("work", isDirectory: true)
        let state = base.appendingPathComponent("state", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let initial = "func greet() -> String {\n    return \"hi\"\n}\n"
        try initial.write(to: dir.appendingPathComponent("App.swift"), atomically: true, encoding: .utf8)

        let ws = try WorkspaceScope(directory: dir.path, writable: true, stateDirectory: state)
        let originalCall = ParsedToolCall(
            id: "call_recover_1",
            name: "workspace_edit_file",
            arguments: .object([
                "path": .string("App.swift"),
                "old_text": .string("return \"wrong\""),
                "new_text": .string("return \"hello\""),
            ])
        )
        let anchors = [LocalHelperClient.SemanticEditAnchor(
            oldText: "    return \"hi\"",
            newText: "    return \"hello\""
        )]
        guard let recoveredCall = LocalHelperClient.buildRecoveredEditCall(
            originalCall: originalCall,
            path: "App.swift",
            anchors: anchors
        ) else {
            return XCTFail("Expected recovered tool call")
        }

        let locks = WorkspaceLockStore(storageDirectory: state)
        guard let mutation = try ws.planMutation(for: recoveredCall, locks: locks) else {
            return XCTFail("Expected planned mutation")
        }
        let result = ws.executePlannedMutation(mutation, toolName: "workspace_edit_file", locks: locks)
        XCTAssertFalse(result.isError, result.summary)

        let history = WorkspaceEditHistory(storageDirectory: state)
        let snap = history.record(mutation: mutation, toolName: "workspace_edit_file", summary: result.summary)
        XCTAssertNotNil(snap)

        let updated = try String(contentsOf: dir.appendingPathComponent("App.swift"), encoding: .utf8)
        XCTAssertEqual(updated, "func greet() -> String {\n    return \"hello\"\n}\n")
    }

    // MARK: - Hook 3 & Disabled No-Op Behavior

    func testCriticTags() {
        XCTAssertTrue(LocalHelperClient.isCriticTag("last_check_audit"))
        XCTAssertTrue(LocalHelperClient.isCriticTag("falsify"))
        XCTAssertFalse(LocalHelperClient.isCriticTag("compact"))
        XCTAssertFalse(LocalHelperClient.isCriticTag("title"))
        XCTAssertFalse(LocalHelperClient.isCriticTag(""))
    }

    func testDisabledConfigReturnsNilImmediately() async {
        let disabled = LocalHelperClient.Config.fromEnvironment([:])
        let distilled = await LocalHelperClient.distillToolOutput(
            taskContext: "fix parser",
            toolName: "workspace_run",
            toolArgs: "swift test",
            rawOutput: String(repeating: "x", count: 5_000),
            config: disabled
        )
        XCTAssertNil(distilled)

        let applied = await LocalHelperClient.applySemanticEdit(
            path: "App.swift",
            originalContent: "let a = 1\n",
            requestedEdit: #"{"old_text":"let a = 2","new_text":"let a = 3"}"#,
            config: disabled
        )
        XCTAssertNil(applied)

        let completed = await LocalHelperClient.complete(
            url: "",
            model: "default",
            system: "sys",
            user: "usr",
            maxTokens: 32,
            timeoutSeconds: 1.0
        )
        XCTAssertNil(completed)

        let cancelled = await LocalHelperClient.complete(
            url: "http://127.0.0.1:1",
            model: "default",
            system: "sys",
            user: "usr",
            maxTokens: 32,
            timeoutSeconds: 2.0,
            isCancelled: { true }
        )
        XCTAssertNil(cancelled)

        let unreachable = await LocalHelperClient.complete(
            url: "http://127.0.0.1:1",
            model: "default",
            system: "sys",
            user: "usr",
            maxTokens: 32,
            timeoutSeconds: 2.0
        )
        XCTAssertNil(unreachable)
    }

    func testAntScoutManifestResolvesFromEmbeddedStrideManifest() throws {
        let scout = try XCTUnwrap(LLMCatalog.resolve("ant-scout"))
        XCTAssertEqual(scout.id, "ant-scout")
        XCTAssertEqual(scout.displayName, "Desert Ant Scout")
        XCTAssertEqual(LLMCatalog.resolve("scout")?.id, "ant-scout")
        XCTAssertEqual(LLMCatalog.resolve("desert-ant-scout")?.id, "ant-scout")
        XCTAssertFalse(LLMCatalog.all.contains(where: { $0.id == "ant-scout" }))

        let desc = try XCTUnwrap(scout.downloadableDescriptor(for: nil))
        XCTAssertEqual(desc.repo, "desert-ant-labs/ant-scout")
        XCTAssertEqual(desc.revision, "v0.1.0")
        XCTAssertEqual(desc.file, "ant/ant-scout.antk")
        XCTAssertEqual(desc.sha256, "69960900e6ec247aff8d86a9faad97de8965a9c257b82a7efd6ff7f473e084ac")
        XCTAssertEqual(desc.approximateBytes, 1_097_973_792)
        XCTAssertEqual(desc.family.description, "qwen35")
    }
}
