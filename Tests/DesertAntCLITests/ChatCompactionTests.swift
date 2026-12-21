import Foundation
import LLM
import XCTest
@testable import DesertAntCLI

final class ChatCompactionTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-compaction-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    func testWindowScaledDefaultsAndThresholdTrigger() {
        let small = ChatCompaction.Settings.defaults(forContextWindow: 8192)
        XCTAssertEqual(small.reserveTokens, 2048)
        XCTAssertEqual(small.keepRecentTokens, 2457)

        let med = ChatCompaction.Settings.defaults(forContextWindow: 32768)
        XCTAssertEqual(med.reserveTokens, 6553)
        XCTAssertEqual(med.keepRecentTokens, 9830)
        XCTAssertFalse(ChatCompaction.shouldCompact(contextTokens: 25_000, contextWindow: 32768))
        XCTAssertTrue(ChatCompaction.shouldCompact(contextTokens: 27_000, contextWindow: 32768))

        let huge = ChatCompaction.Settings.defaults(forContextWindow: 131_072)
        XCTAssertEqual(huge.reserveTokens, 16384)
        XCTAssertEqual(huge.keepRecentTokens, 16384)
    }

    func testPrepareMessageCompactionNeverCutsAtToolResponse() throws {
        let bigBody = String(repeating: "a", count: 8000)
        let messages: [LLMMessage] = [
            .system("You are helpful."),
            .user("Read bench.md"),
            .assistant("<tool_call>\n{\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"bench.md\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_read_file\" id=\"c1\">\n\(bigBody)\n</tool_response>"),
            .assistant("I read bench.md."),
            .user("Now edit post.md"),
            .assistant("<tool_call>\n{\"name\":\"workspace_edit_file\",\"arguments\":{\"path\":\"post.md\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_edit_file\" id=\"c2\">\n{\"ok\":true}\n</tool_response>"),
        ]

        let plan = try XCTUnwrap(ChatCompaction.prepareMessageCompaction(
            messages: messages,
            previousSummary: nil,
            contextWindow: 16384,
            settings: ChatCompaction.Settings(enabled: true, reserveTokens: 2048, keepRecentTokens: 400)
        ))

        XCTAssertFalse(ChatCompaction.isToolResponseMessage(plan.keptMessages[0]))
        XCTAssertFalse(plan.messagesToSummarize.isEmpty)
        let (readFiles, _) = plan.fileOps.computeLists()
        XCTAssertTrue(readFiles.contains("bench.md"))
    }

    func testSerializeConversationStripsThinkingAndTruncatesLargeToolResults() {
        let longTool = String(repeating: "x", count: 3500)
        let messages: [LLMMessage] = [
            .system("hidden system"),
            .user("Check post.md"),
            .assistant("<think>secret internal thoughts</think>Checking post.md.\n<tool_call>\n{\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"post.md\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_read_file\" id=\"call_1\">\n\(longTool)\n</tool_response>"),
        ]

        let serialized = ChatCompaction.serializeConversation(messages)
        XCTAssertFalse(serialized.contains("hidden system"))
        XCTAssertFalse(serialized.contains("secret internal thoughts"))
        XCTAssertTrue(serialized.contains("[User]: Check post.md"))
        XCTAssertTrue(serialized.contains("[Assistant]: Checking post.md."))
        XCTAssertTrue(serialized.contains("[Assistant tool calls]: workspace_read_file("))
        XCTAssertTrue(serialized.contains("[Tool result (workspace_read_file)]:"))
        XCTAssertTrue(serialized.contains("more characters truncated]"))
    }

    func testDeterministicCumulativeFileTrackingAndIterativePrompt() {
        var ops = ChatCompaction.FileOperations()
        ops.merge(readFiles: ["bench.md", "notes.md"], modifiedFiles: ["README.md"])
        ops.recordToolCall(name: "workspace_edit_file", arguments: .object(["path": .string("bench.md")]))
        ops.recordToolCall(name: "workspace_read_file", arguments: .object(["path": .string("post.md")]))

        let finalized = ChatCompaction.finalizeSummary(
            rawModelOutput: "## Goal\nPolish release docs.\n\n<read-files>\nhallucinated.md\n</read-files>",
            previousSummary: nil,
            fileOps: ops
        )

        // bench.md was both read and edited, so it belongs only in modifiedFiles.
        XCTAssertEqual(finalized.readFiles, ["notes.md", "post.md"])
        XCTAssertEqual(finalized.modifiedFiles, ["README.md", "bench.md"])
        XCTAssertFalse(finalized.summary.contains("hallucinated.md"))
        XCTAssertTrue(finalized.summary.contains("<read-files>\nnotes.md\npost.md\n</read-files>"))
        XCTAssertTrue(finalized.summary.contains("<modified-files>\nREADME.md\nbench.md\n</modified-files>"))

        // Iterative update prompt wraps previous summary and includes focus instructions.
        let updatePrompt = ChatCompaction.buildSummarizationMessages(
            messagesToSummarize: [.user("Next step"), .assistant("Done.")],
            previousSummary: finalized.summary,
            customInstructions: "Focus on API changes",
            contextWindow: 32768
        )
        XCTAssertEqual(updatePrompt.count, 2)
        XCTAssertTrue(updatePrompt[1].content.contains("<previous-summary>"))
        XCTAssertTrue(updatePrompt[1].content.contains("Additional focus: Focus on API changes"))
        XCTAssertFalse(updatePrompt[1].content.contains("<read-files>"))
    }

    func testTranscriptCompactionRoundTripAndResumeProjection() throws {
        let sessionsDir = tempDir.appendingPathComponent("sessions").path
        let writer = ChatTranscript.Writer(
            sessionId: "compact_test_01",
            cwd: tempDir.path,
            sessionsDirectory: sessionsDir
        )
        writer.writeSessionHeader(
            name: "Compaction test",
            cwd: tempDir.path,
            workspace: tempDir.path,
            workspaceMode: "rw",
            model: "qwen4-35b-a3b",
            displayName: "Qwen4 35B-A3B",
            edition: "silver",
            thinkingLevel: "on",
            thinkingVisible: false,
            contextWindow: 32768,
            cliVersion: "1.1.4",
            pid: 1234,
            systemPrompt: nil,
            serverURL: nil
        )

        for i in 1...4 {
            writer.writeUser(text: "Turn \(i)")
            writer.writeAssistant(text: "Reply \(i)")
            writer.writeTurnEnd(
                stopReason: "done",
                usage: .init(promptTokens: 100 * i, completionTokens: 50, totalTokens: 100 * i + 50, contextUsed: 100 * i + 50, contextWindow: 32768)
            )
        }

        // Compact turns 1-3, keeping turn 4 verbatim.
        writer.writeContextCompaction(
            tokensBefore: 26800,
            tokensAfter: 3200,
            droppedMessages: 6,
            contextWindow: 32768,
            reason: "threshold",
            summary: "## Goal\nFinish the release notes.\n\n<read-files>\nbench.md\n</read-files>\n\n<modified-files>\npost.md\n</modified-files>",
            readFiles: ["bench.md"],
            modifiedFiles: ["post.md"],
            keptTurns: 1
        )

        // Turn 5 happens after compaction.
        writer.writeUser(text: "Turn 5")
        writer.writeAssistant(text: "Reply 5")
        writer.writeTurnEnd(
            stopReason: "done",
            usage: .init(promptTokens: 3400, completionTokens: 40, totalTokens: 3440, contextUsed: 3440, contextWindow: 32768)
        )

        let loaded = try XCTUnwrap(ChatTranscript.loadSession(from: writer.filePath))
        XCTAssertTrue(loaded.compactionSummary?.contains("Finish the release notes.") == true)
        XCTAssertEqual(loaded.compactionReadFiles, ["bench.md"])
        XCTAssertEqual(loaded.compactionModifiedFiles, ["post.md"])
        // Kept turn 4 + post-compaction turn 5 = 2 turns replayed after summary.
        XCTAssertEqual(loaded.turns.map(\.userText), ["Turn 4", "Turn 5"])

        // Raw JSONL still retains all 5 original turns non-destructively.
        let records = ChatTranscript.readRecords(from: writer.filePath)
        let userRecords = records.filter { if case .user = $0 { return true }; return false }
        XCTAssertEqual(userRecords.count, 5)
    }

    func testCapabilitiesAndCommandsExposeAutoCompactionAndCompactCommand() {
        let caps = ChatSlashCommands.capabilities()
        XCTAssertTrue(caps.features.autoCompaction)
        XCTAssertTrue(ChatSlashCommands.all.contains { $0.name == "/compact" })
    }

    func testMidTurnCompactionResumePreservesRemainingTurnRecords() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-midturn-resume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let writer = ChatTranscript.Writer(
            sessionId: "midturn_resume_1",
            cwd: "/Users/pv/Project",
            sessionsDirectory: tempDir.path
        )
        writer.writeSessionHeader(
            name: "Mid-turn compaction",
            cwd: "/Users/pv/Project",
            workspace: "/Users/pv/Project",
            workspaceMode: "rw",
            model: "qwen4-35b-a3b",
            displayName: "Qwen4 35B-A3B",
            edition: "silver",
            thinkingLevel: "off",
            thinkingVisible: false,
            contextWindow: 32768,
            pid: 4242,
            systemPrompt: nil
        )

        writer.writeUser(text: "Audit the large repo")
        writer.writeToolCall(callId: "c1", tool: "workspace_read_file", arguments: .object(["path": .string("big.md")]))
        writer.writeToolResult(callId: "c1", tool: "workspace_read_file", text: "ok", payload: "huge file", isError: false, declined: false, elapsedMs: 5)
        // Mid-turn compaction happens BEFORE turn_end!
        writer.writeContextCompaction(
            tokensBefore: 27000,
            tokensAfter: 1800,
            droppedMessages: 3,
            contextWindow: 32768,
            reason: "threshold",
            summary: "## Goal\nAudit big.md and update summary.md.",
            readFiles: ["big.md"],
            modifiedFiles: [],
            keptTurns: 0
        )
        writer.writeToolCall(callId: "c2", tool: "workspace_write_file", arguments: .object(["path": .string("summary.md")]))
        writer.writeToolResult(callId: "c2", tool: "workspace_write_file", text: "wrote summary.md", payload: "ok", isError: false, declined: false, elapsedMs: 4)
        writer.writeAssistant(text: "Wrote summary.md after compacting context.")
        writer.writeTurnEnd(
            stopReason: "done",
            usage: .init(promptTokens: 2100, completionTokens: 30, totalTokens: 2130, contextUsed: 2130, contextWindow: 32768)
        )

        let loaded = try XCTUnwrap(ChatTranscript.loadSession(from: writer.filePath))
        XCTAssertEqual(loaded.compactionSummary, "## Goal\nAudit big.md and update summary.md.")
        XCTAssertEqual(loaded.turns.count, 1)
        XCTAssertEqual(loaded.turns[0].userText, "Audit the large repo")
        XCTAssertEqual(loaded.turns[0].assistantText, "Wrote summary.md after compacting context.")
        XCTAssertTrue(loaded.turns[0].transcriptMessages.contains { $0.content.contains("summary.md") })
    }

    func testZeroKeptTurnCompactedSessionStaysVisibleInSessionStore() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-zero-kept-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let writer = ChatTranscript.Writer(
            sessionId: "zero_kept_1",
            cwd: "/Users/pv/Project",
            sessionsDirectory: tempDir.path
        )
        writer.writeSessionHeader(
            name: nil,
            cwd: "/Users/pv/Project",
            workspace: nil,
            workspaceMode: nil,
            model: "qwen3.5-4b",
            displayName: "Qwen3.5 4B",
            edition: "silver",
            thinkingLevel: "off",
            thinkingVisible: false,
            contextWindow: 32768,
            pid: 4242,
            systemPrompt: nil
        )
        writer.writeUser(text: "First turn")
        writer.writeAssistant(text: "First reply")
        writer.writeTurnEnd(
            stopReason: "done",
            usage: .init(promptTokens: 100, completionTokens: 20, totalTokens: 120, contextUsed: 120, contextWindow: 32768)
        )
        writer.writeContextCompaction(
            tokensBefore: 120,
            tokensAfter: 40,
            droppedMessages: 2,
            contextWindow: 32768,
            reason: "manual",
            summary: "## Goal\nShip Desert Ant CLI 1.1.5 cleanly.",
            readFiles: [],
            modifiedFiles: [],
            keptTurns: 0
        )

        let listed = ChatSessionStore.listLoaded(directory: tempDir.path, limit: 10)
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed[0].id, "zero_kept_1")
        XCTAssertEqual(listed[0].turns.count, 0)
        XCTAssertEqual(listed[0].displayTitle, "Ship Desert Ant CLI 1.1.5 cleanly.")
    }

    func testMakeContextMessagesAvoidsConsecutiveAssistantRolesAndSkipsPriorPrefix() throws {
        let pair = ChatCompaction.makeContextMessages(summary: "## Goal\nTest", followedByAssistant: false)
        XCTAssertEqual(pair.map(\.role), [.user, .assistant])

        let single = ChatCompaction.makeContextMessages(summary: "## Goal\nTest", followedByAssistant: true)
        XCTAssertEqual(single.map(\.role), [.user])

        // Repeat mid-turn compaction skips the prior summary prefix.
        let priorPrefix = ChatCompaction.makeContextMessages(summary: "## Goal\nOld summary", followedByAssistant: true)
        let messages: [LLMMessage] = [
            .system("You are helpful."),
        ] + priorPrefix + [
            .assistant("<tool_call>\n{\"id\":\"c1\",\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"a.md\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_read_file\" id=\"c1\">\n\(String(repeating: "A", count: 8000))\n</tool_response>"),
            .assistant("<tool_call>\n{\"id\":\"c2\",\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"b.md\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_read_file\" id=\"c2\">\n\(String(repeating: "B", count: 8000))\n</tool_response>"),
        ]
        let plan = try XCTUnwrap(ChatCompaction.prepareMessageCompaction(
            messages: messages,
            previousSummary: "## Goal\nOld summary",
            contextWindow: 8192,
            settings: .init(enabled: true, reserveTokens: 2048, keepRecentTokens: 2048)
        ))
        XCTAssertFalse(plan.messagesToSummarize.contains { $0.content.contains("[Earlier conversation compacted") })
        XCTAssertEqual(plan.keptMessages.first?.role, .assistant)
    }

    func testSingleMassiveTurnAutoCompactsWhenOverThreshold() throws {
        let hugeTurn = ChatCompaction.TurnInput(messages: [
            .user("Summarize this huge pasted log: \(String(repeating: "logline ", count: 5000))"),
            .assistant("Here is a detailed analysis: \(String(repeating: "detail ", count: 2000))"),
        ])
        let plan = try XCTUnwrap(ChatCompaction.prepareTurnCompaction(
            turns: [hugeTurn],
            previousSummary: nil,
            contextWindow: 8192,
            reason: .threshold,
            settings: .init(enabled: true, reserveTokens: 2048, keepRecentTokens: 2048)
        ))
        XCTAssertEqual(plan.summarizedTurnCount, 1)
        XCTAssertTrue(plan.keptTurns.isEmpty)
    }
}
