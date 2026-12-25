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

    func testThinkingStaysWithItsToolCallUntilItIsDropped() {
        let call = "<tool_call>\n{\"id\":\"c1\",\"name\":\"workspace_run\",\"arguments\":{\"command\":\"ls\"}}\n</tool_call>"
        let kept = ChatCompaction.withThinking("Look at the files first.", call)
        XCTAssertEqual(ServeToolCodec.extractThinkingText(from: kept), "Look at the files first.")
        XCTAssertEqual(ServeToolCodec.parseToolCalls(from: kept).toolCalls.map(\.name), ["workspace_run"])
        XCTAssertEqual(ChatCompaction.withThinking("", call), call)

        var convo: [LLMMessage] = [.system("s"), .user("<think>not mine</think>"), .assistant(kept)]
        XCTAssertGreaterThan(ChatCompaction.dropThinking(in: &convo), 0)
        XCTAssertEqual(convo[1].content, "<think>not mine</think>")
        XCTAssertEqual(convo[2].content, call)
        XCTAssertEqual(ChatCompaction.dropThinking(in: &convo), 0)
    }

    func testReadByteBudgetScalesToRemainingContextAndParallelCalls() {
        // 32K window, 3K already used -> ~23.2K usable remaining after 20% reserve -> 1/4 share * 2 bytes/tok ~= 11.6 KB.
        let fresh32K = ChatCompaction.readByteBudget(contextWindow: 32768, usedTokens: 3000, toolCount: 1)
        XCTAssertGreaterThanOrEqual(fresh32K, 8 * 1024)
        XCTAssertLessThan(fresh32K, 16 * 1024)

        // Tighter remaining budget shrinks read cap proportionally.
        let tight32K = ChatCompaction.readByteBudget(contextWindow: 32768, usedTokens: 20_000, toolCount: 1)
        XCTAssertLessThan(tight32K, fresh32K)
        XCTAssertGreaterThanOrEqual(tight32K, 1024)

        // Multiple parallel tool calls in one round share the budget rather than each taking 1/4.
        let parallel32K = ChatCompaction.readByteBudget(contextWindow: 32768, usedTokens: 3000, toolCount: 3)
        XCTAssertLessThan(parallel32K, fresh32K)

        // 128K window approaches WorkspaceScope.maxReadBytes while staying below toolResponseByteBudget.
        let fresh128K = ChatCompaction.readByteBudget(contextWindow: 131_072, usedTokens: 4000, toolCount: 1)
        let resp128K = ChatCompaction.toolResponseByteBudget(contextWindow: 131_072, usedTokens: 4000, toolCount: 1)
        XCTAssertGreaterThanOrEqual(fresh128K, 40 * 1024)
        XCTAssertLessThanOrEqual(fresh128K, WorkspaceScope.maxReadBytes)
        XCTAssertLessThan(fresh128K, resp128K)
    }

    func testWorkspaceReadFileHonorsContextByteCapAndReportsOffsetNote() throws {
        let scope = try WorkspaceScope(directory: tempDir.path, writable: true)
        let bigFile = tempDir.appendingPathComponent("quotable-numbers.md")
        let rows = (1...500).map { i in
            "| Row \(i) | 123.45 tok/s | 98.7% | 24,576 MB | Apple M4 Max | Benchmark note \(i) |"
        }.joined(separator: "\n")
        try rows.write(to: bigFile, atomically: true, encoding: .utf8)

        let call = ParsedToolCall(
            id: "read_1",
            name: "workspace_read_file",
            arguments: .object(["path": .string("quotable-numbers.md")])
        )
        let res = scope.execute(call: call, maxReadBytes: 8192)
        XCTAssertFalse(res.isError)

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(res.jsonPayload.utf8)) as? [String: Any])
        XCTAssertEqual(json["truncated"] as? Bool, true)
        let endLine = try XCTUnwrap(json["endLine"] as? Int)
        let totalLines = try XCTUnwrap(json["totalLines"] as? Int)
        let nextOffset = try XCTUnwrap(json["nextOffset"] as? Int)
        XCTAssertEqual(totalLines, 500)
        XCTAssertLessThan(endLine, 200)
        XCTAssertEqual(nextOffset, endLine + 1)
        let note = try XCTUnwrap(json["note"] as? String)
        XCTAssertTrue(note.contains("capped to fit remaining context"))
        XCTAssertTrue(note.contains("offset=\(nextOffset)"))

        // Follow-up slice with offset resumes at the exact next line.
        let nextCall = ParsedToolCall(
            id: "read_2",
            name: "workspace_read_file",
            arguments: .object([
                "path": .string("quotable-numbers.md"),
                "offset": .number(Double(nextOffset)),
            ])
        )
        let res2 = scope.execute(call: nextCall, maxReadBytes: 8192)
        let json2 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(res2.jsonPayload.utf8)) as? [String: Any])
        XCTAssertEqual(json2["startLine"] as? Int, nextOffset)
        XCTAssertTrue((json2["content"] as? String)?.contains("Row \(nextOffset)") == true)
    }

    func testToolResponseTokenEstimatorWeightsDenseToolPayloadsConservatively() {
        let denseTable = String(repeating: "| 123.4 | 567.8 | 90.1% |\n", count: 2000) // ~52 KB
        let msg = LLMMessage.user("<tool_response name=\"workspace_read_file\" id=\"c1\">\n\(denseTable)\n</tool_response>")
        let est = ChatCompaction.estimateTokens(for: msg)
        // Must trigger 32K compaction threshold (~26.2K) rather than underestimating at ~13K.
        XCTAssertGreaterThan(est, 24_000)
    }

    func testTrimOversizedToolResponsesRecoversSingleRoundMidTurnOverflow() throws {
        // Reproduces turn-start compaction followed immediately by one huge tool read on 32K context.
        let hugePayload = String(repeating: "  12 | | 123.45 tok/s | 98.7% | 32K | quotable number |\n", count: 1200)
        var convo: [LLMMessage] = [
            .system("You are a helpful assistant."),
            .user("[Earlier conversation compacted into a handoff summary]\n\n## Goal\nWrite 10 tweets."),
            .assistant("Understood. I have the compacted context and will continue from here."),
            .user("Write 10 tweets from press/quotable-numbers.md"),
            .assistant("<tool_call>\n{\"id\":\"call_42\",\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"press/quotable-numbers.md\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_read_file\" id=\"call_42\">\n\(hugePayload)\n</tool_response>"),
        ]

        let trimmed = try XCTUnwrap(ChatCompaction.trimOversizedToolResponses(in: &convo, contextWindow: 32768))
        XCTAssertEqual(trimmed.trimmedCount, 1)
        XCTAssertGreaterThan(trimmed.tokensBefore, 32768 - 6553)
        XCTAssertLessThanOrEqual(trimmed.tokensAfter, 32768 - 6553)
        XCTAssertEqual(convo[3].content, "Write 10 tweets from press/quotable-numbers.md")
        // Wrapper attributes (`name` and `id`) and actionable continuation hint must survive trimming.
        XCTAssertTrue(convo[5].content.hasPrefix("<tool_response name=\"workspace_read_file\" id=\"call_42\">"))
        XCTAssertTrue(convo[5].content.contains("offset and limit"))
        XCTAssertTrue(convo[5].content.hasSuffix("</tool_response>"))
    }

    func testTrimOversizedToolResponsesTrimsOlderRoundsBeforeNewest() throws {
        let olderPayload = String(repeating: "old_line_1234567890\n", count: 2500) // ~50 KB -> ~25K tokens
        let newerPayload = String(repeating: "new_line_abcdef\n", count: 400)      // ~6.4 KB -> ~3.2K tokens
        var convo: [LLMMessage] = [
            .system("System prompt."),
            .user("Compare two files"),
            .assistant("<tool_call>\n{\"id\":\"c1\",\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"old.md\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_read_file\" id=\"c1\">\n\(olderPayload)\n</tool_response>"),
            .assistant("<tool_call>\n{\"id\":\"c2\",\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"new.md\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_read_file\" id=\"c2\">\n\(newerPayload)\n</tool_response>"),
        ]

        let trimmed = try XCTUnwrap(ChatCompaction.trimOversizedToolResponses(in: &convo, contextWindow: 32768))
        XCTAssertEqual(trimmed.trimmedCount, 1)
        XCTAssertLessThanOrEqual(trimmed.tokensAfter, 32768 - 6553)
        // Older tool response trimmed, newest kept completely intact.
        XCTAssertTrue(convo[3].content.contains("bytes omitted"))
        XCTAssertFalse(convo[5].content.contains("bytes omitted"))
    }

    func testReadBudgetLeavesHeadroomUnderResponseBudgetAndHandlesEmbeddedCloseTag() throws {
        // Parallel reads must stay comfortably below toolResponseByteBudget so JSON metadata survives intact.
        for count in 1...4 {
            let readCap = ChatCompaction.readByteBudget(contextWindow: 32768, usedTokens: 4000, toolCount: count)
            let respCap = ChatCompaction.toolResponseByteBudget(contextWindow: 32768, usedTokens: 4000, toolCount: count)
            XCTAssertLessThan(readCap, respCap, "toolCount=\(count) must leave headroom for JSON + line numbers")
        }

        // Literal `</tool_response>` inside a read file must not break block parsing or skip trimming.
        let bodyWithEmbeddedTag = "let tag = \"</tool_response>\"\n" + String(repeating: "code_line_1234567890\n", count: 3000)
        var convo: [LLMMessage] = [
            .system("System."),
            .user("Inspect ChatCompaction.swift"),
            .assistant("<tool_call>\n{\"id\":\"c9\",\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"ChatCompaction.swift\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_read_file\" id=\"c9\">\n\(bodyWithEmbeddedTag)\n</tool_response>"),
        ]
        let trimmed = try XCTUnwrap(ChatCompaction.trimOversizedToolResponses(
            in: &convo,
            contextWindow: 32768,
            overheadTokens: 3000
        ))
        XCTAssertEqual(trimmed.trimmedCount, 1)
        XCTAssertLessThanOrEqual(trimmed.tokensAfter, 32768 - 6553)
        XCTAssertTrue(convo[3].content.hasPrefix("<tool_response name=\"workspace_read_file\" id=\"c9\">"))
        XCTAssertTrue(convo[3].content.contains("bytes omitted"))
        XCTAssertTrue(convo[3].content.hasSuffix("</tool_response>"))
    }

    func testMicroCompactDeduplicatesSupersededReadsAndMasksStaleRoundsZeroLatency() throws {
        let bigRead1 = "{\"path\":\"notes.md\",\"startLine\":1,\"endLine\":120,\"totalLines\":400,\"content\":\"\(String(repeating: "line\n", count: 2500))\"}"
        let bigSearch = String(repeating: "match_line_abcdef\n", count: 1000)
        let recentRead = "{\"path\":\"stats.py\",\"startLine\":1,\"endLine\":40,\"totalLines\":40,\"content\":\"\(String(repeating: "def f(): pass\n", count: 60))\"}"
        var convo: [LLMMessage] = [
            .system("System."),
            .user("Edit notes.md and stats.py"),
            // Round 1: reads notes.md (later edited in round 2 -> superseded!)
            .assistant("<tool_call>\n{\"id\":\"c1\",\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"notes.md\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_read_file\" id=\"c1\">\n\(bigRead1)\n</tool_response>"),
            // Round 2: edits notes.md + large search (stale because 2 newer tool rounds follow)
            .assistant("<tool_call>\n{\"id\":\"c2\",\"name\":\"workspace_edit_file\",\"arguments\":{\"path\":\"notes.md\"}}\n</tool_call>\n<tool_call>\n{\"id\":\"c3\",\"name\":\"workspace_search_files\",\"arguments\":{\"query\":\"median\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_edit_file\" id=\"c2\">\n{\"ok\":true}\n</tool_response>\n<tool_response name=\"workspace_search_files\" id=\"c3\">\n\(bigSearch)\n</tool_response>"),
            // Round 3 (protected recent round)
            .assistant("<tool_call>\n{\"id\":\"c4\",\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"stats.py\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_read_file\" id=\"c4\">\n\(recentRead)\n</tool_response>"),
            // Round 4 (protected recent round)
            .assistant("<tool_call>\n{\"id\":\"c5\",\"name\":\"workspace_git\",\"arguments\":{\"action\":\"status\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_git\" id=\"c5\">\n{\"clean\":false}\n</tool_response>"),
        ]

        let res = try XCTUnwrap(ChatCompaction.microCompact(
            in: &convo,
            contextWindow: 16384,
            keepRecentToolRounds: 2,
            force: true
        ))
        XCTAssertEqual(res.supersededCount, 1)
        XCTAssertEqual(res.clearedCount, 2)
        XCTAssertLessThan(res.tokensAfter, res.tokensBefore)
        // Superseded read replaced with tombstone, preserving id="c1".
        XCTAssertTrue(convo[3].content.contains("id=\"c1\""))
        XCTAssertTrue(convo[3].content.contains("[Superseded: notes.md"))
        // Stale search masked, while short edit result and both newest rounds remain verbatim.
        XCTAssertTrue(convo[5].content.contains("id=\"c3\""))
        XCTAssertTrue(convo[5].content.contains("[Cleared earlier workspace_search_files"))
        XCTAssertTrue(convo[5].content.contains("{\"ok\":true}"))
        XCTAssertTrue(convo[7].content.contains("def f(): pass"))
    }

    func testHeadAndTailTruncationPreservesTrailingErrorsAndActiveUserRequest() {
        let headMarker = "BEGIN_DIFF_HEADER\n"
        let tailMarker = "\nFINAL_ERROR: AssertionError in test_median"
        let middle = String(repeating: "unchanged context line 1234567890\n", count: 400)
        let diff = headMarker + middle + tailMarker

        let (trimmed, didTrim) = ChatCompaction.trimToolPayload(diff, toolName: "workspace_git", maxBytes: 2048)
        XCTAssertTrue(didTrim)
        XCTAssertTrue(trimmed.contains("BEGIN_DIFF_HEADER"))
        XCTAssertTrue(trimmed.contains("FINAL_ERROR: AssertionError in test_median"))
        XCTAssertTrue(trimmed.contains("bytes omitted"))

        let msgs = ChatCompaction.buildSummarizationMessages(
            messagesToSummarize: [.user("Old task"), .assistant("Finished old task.")],
            previousSummary: "## Active Request\nOld task",
            customInstructions: nil,
            contextWindow: 32768,
            activeUserRequest: "Write 10 tweets from press/quotable-numbers.md"
        )
        XCTAssertTrue(msgs[1].content.contains("<active-user-request>\nWrite 10 tweets from press/quotable-numbers.md\n</active-user-request>"))
        XCTAssertTrue(msgs[1].content.contains("## Active Request"))
        XCTAssertTrue(msgs[1].content.contains("## Earlier Completed Work"))

        // Small maxChars in truncateToolResult must never overlap or expand input.
        let sample = String(repeating: "a", count: 150)
        XCTAssertLessThanOrEqual(ChatCompaction.truncateToolResult(sample, maxChars: 80).count, 80)
        XCTAssertLessThanOrEqual(ChatCompaction.truncateToolResult(sample, maxChars: 120).count, 130)
    }

    func testMicroCompactIgnoresDeclinedEditsAndDoesNotSupersedeNonReadTools() throws {
        let validRead = "{\"path\":\"notes.md\",\"startLine\":1,\"endLine\":20,\"totalLines\":20,\"content\":\"\(String(repeating: "body\n", count: 120))\"}"
        let bigGitDiff = String(repeating: "+diff line 1234567890\n", count: 40)
        var convo: [LLMMessage] = [
            .system("System."),
            .user("Check git diff and edit notes.md"),
            // Round 1: read notes.md + git diff on notes.md
            .assistant("<tool_call>\n{\"id\":\"c1\",\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"notes.md\"}}\n</tool_call>\n<tool_call>\n{\"id\":\"c2\",\"name\":\"workspace_git\",\"arguments\":{\"action\":\"diff\",\"path\":\"notes.md\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_read_file\" id=\"c1\">\n\(validRead)\n</tool_response>\n<tool_response name=\"workspace_git\" id=\"c2\">\n\(bigGitDiff)\n</tool_response>"),
            // Round 2: declined edit on notes.md -> MUST NOT supersede the earlier read!
            .assistant("<tool_call>\n{\"id\":\"c3\",\"name\":\"workspace_edit_file\",\"arguments\":{\"path\":\"notes.md\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_edit_file\" id=\"c3\">\n{\"error\":\"User declined the edit.\"}\n</tool_response>"),
        ]
        let res = ChatCompaction.microCompact(
            in: &convo,
            contextWindow: 32768,
            keepRecentToolRounds: 2,
            force: true
        )
        // Both rounds are within keepRecentToolRounds=2 and the edit failed, so nothing should be superseded.
        XCTAssertNil(res)
        XCTAssertTrue(convo[3].content.contains("body\n"))
        XCTAssertTrue(convo[3].content.contains("+diff line"))
    }

    func testAnthropicMessagesRequestDecodesThinkingControl() throws {
        let disabledJSON = Data(#"{"model":"qwen3.5-4b","max_tokens":256,"thinking":{"type":"disabled"},"messages":[{"role":"user","content":"Say hello in five words"}]}"#.utf8)
        let disabled = try AnthropicFormat.parseMessagesRequest(disabledJSON)
        XCTAssertNil(disabled.temperature)
        XCTAssertEqual(disabled.reasoningEffort, "0")

        let enabledJSON = Data(#"{"model":"qwen3.5-4b","max_tokens":256,"thinking":{"type":"enabled","budget_tokens":1024},"messages":[{"role":"user","content":"Hi"}]}"#.utf8)
        let enabled = try AnthropicFormat.parseMessagesRequest(enabledJSON)
        XCTAssertEqual(enabled.reasoningEffort, "0.7")

        let zeroBudgetJSON = Data(#"{"model":"qwen3.5-4b","max_tokens":256,"thinking":{"type":"enabled","budget_tokens":0},"messages":[{"role":"user","content":"Hi"}]}"#.utf8)
        let zeroBudget = try AnthropicFormat.parseMessagesRequest(zeroBudgetJSON)
        XCTAssertEqual(zeroBudget.reasoningEffort, "0")

        let omittedJSON = Data(#"{"model":"qwen3.5-4b","max_tokens":256,"messages":[{"role":"user","content":"Hi"}]}"#.utf8)
        let omitted = try AnthropicFormat.parseMessagesRequest(omittedJSON)
        XCTAssertNil(omitted.reasoningEffort)
    }
}
