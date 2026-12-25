import Foundation
import XCTest
@testable import DesertAntCLI

final class TranscriptAndSmallModelTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dal-transcript-polish-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testBareToolNameReplyDetectionAndStreamGateFiltering() {
        let allowed: Set<String> = ["workspace_read_file", "workspace_list_files", "workspace_edit_file"]

        XCTAssertTrue(ServeToolCodec.isBareToolNameReply("workspace_read_file", allowedToolNames: allowed))
        XCTAssertTrue(ServeToolCodec.isBareToolNameReply("  `workspace_read_file`  ", allowedToolNames: allowed))
        XCTAssertTrue(ServeToolCodec.isBareToolNameReply("workspace_list_files()", allowedToolNames: allowed))
        XCTAssertTrue(ServeToolCodec.isBareToolNameReply("workspace_edit_file:", allowedToolNames: allowed))
        XCTAssertFalse(ServeToolCodec.isBareToolNameReply("I used workspace_read_file to inspect README.md.", allowedToolNames: allowed))
        XCTAssertFalse(ServeToolCodec.isBareToolNameReply("workspace_read_file\nHere is what I found.", allowedToolNames: allowed))

        // Streaming gate holds back a bare tool name and drops it on finish.
        var gate1 = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: true, allowedToolNames: allowed)
        var emitted1 = ""
        emitted1 += gate1.push("workspace_")
        emitted1 += gate1.push("read_file")
        emitted1 += gate1.finish()
        XCTAssertEqual(emitted1, "", "A bare tool-name-only reply must never leak to stdout")

        // Normal prose that happens to start with a tool name still streams cleanly once prose continues.
        var gate2 = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: true, allowedToolNames: allowed)
        var emitted2 = ""
        emitted2 += gate2.push("workspace_read_file")
        emitted2 += gate2.push(" returned 42 lines.")
        emitted2 += gate2.finish()
        XCTAssertEqual(emitted2, "workspace_read_file returned 42 lines.")

        // Single-chunk `</think>\nworkspace_read_file` must emit `</think>` and drop the trailing bare tool name.
        var gate3 = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: true, allowedToolNames: allowed)
        var emitted3 = ""
        emitted3 += gate3.push("<think>Checking file")
        emitted3 += gate3.push("</think>\nworkspace_read_file")
        emitted3 += gate3.finish()
        XCTAssertEqual(emitted3, "<think>Checking file</think>")

        // Plain English specialist names like "clear" or "who" must never be dropped as bare tool names.
        let withPlainNames: Set<String> = ["clear", "who", "workspace_read_file"]
        XCTAssertFalse(ServeToolCodec.isBareToolNameReply("clear.", allowedToolNames: withPlainNames))
        XCTAssertFalse(ServeToolCodec.isBareToolNameReply("who", allowedToolNames: withPlainNames))
        var gate4 = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: true, allowedToolNames: withPlainNames)
        let emitted4 = gate4.push("clear.") + gate4.finish()
        XCTAssertEqual(emitted4, "clear.")
    }

    func testTurnEndRepetitionPhaseKeptRollbackAndRewindIDsRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let writer = ChatTranscript.Writer(sessionId: "turn01", cwd: "/tmp/proj", sessionsDirectory: dir.path)
        defer { writer.releaseLock() }
        writer.writeSessionHeader(
            name: nil,
            cwd: "/tmp/proj",
            workspace: nil,
            workspaceMode: nil,
            model: "inkling-2-mini",
            displayName: "Inkling-2-Mini",
            edition: "silver",
            thinkingLevel: "auto",
            thinkingVisible: false,
            contextWindow: 32768,
            toolsEnabled: true,
            webEnabled: false,
            systemPrompt: nil
        )

        // Turn 1: normal kept turn with pre-tool remark + tool + final reply
        let u1 = writer.writeUser(text: "Check README.md")
        writer.writeAssistant(text: "Let me check README.md.", role: "remark")
        writer.writeToolCall(callId: "c1", tool: "workspace_read_file", arguments: .object(["path": .string("README.md")]))
        writer.writeToolResult(callId: "c1", tool: "workspace_read_file", text: "ok", payload: "hello", isError: false, declined: false, elapsedMs: 5)
        writer.writeAssistant(text: "README says hello.")
        writer.writeTurnEnd(
            stopReason: "done",
            kept: true,
            usage: ChatTranscript.Usage(promptTokens: 50, completionTokens: 20, totalTokens: 70, contextUsed: 70, contextWindow: 32768)
        )

        // Turn 2: loops in thinking after a mid-turn compaction, then rolls back
        let u2 = writer.writeUser(text: "Looping prompt")
        writer.writeContextCompaction(
            tokensBefore: 28000,
            tokensAfter: 4000,
            droppedMessages: 4,
            contextWindow: 32768,
            reason: "overflow",
            summary: "## Active Request\nLooping prompt",
            keptTurns: 0
        )
        writer.writeContextCompactionRollback(turnId: u2.turnId, reason: "repetition", restoredTurns: 1)
        writer.writeTurnEnd(
            stopReason: "repetition",
            phase: "thinking",
            kept: false,
            error: "Stopped repetition in thinking.",
            usage: ChatTranscript.Usage(promptTokens: 80, completionTokens: 120, totalTokens: 200, contextUsed: 70, contextWindow: 32768)
        )

        // /retry on the unkept turn emits history_rewind with removedTurns == 0 and replacedTurnId == u2.turnId
        writer.writeHistoryRewind(reason: "retry", removedTurns: 0, remainingTurns: 1, replacedTurnId: u2.turnId)

        let records = ChatTranscript.readRecords(from: writer.filePath)
        let remarks = records.compactMap { rec -> ChatTranscript.AssistantRecord? in
            if case .assistant(let a) = rec, a.role == "remark" { return a }
            return nil
        }
        XCTAssertEqual(remarks.count, 1)

        let rollbacks = records.compactMap { rec -> ChatTranscript.ContextCompactionRollbackRecord? in
            if case .contextCompactionRollback(let r) = rec { return r }
            return nil
        }
        XCTAssertEqual(rollbacks.count, 1)
        XCTAssertEqual(rollbacks.first?.turnId, u2.turnId)
        XCTAssertEqual(rollbacks.first?.restoredTurns, 1)

        let repEnd = records.compactMap { rec -> ChatTranscript.TurnEndRecord? in
            if case .turnEnd(let te) = rec, te.stopReason == "repetition" { return te }
            return nil
        }.first
        XCTAssertEqual(repEnd?.phase, "thinking")
        XCTAssertEqual(repEnd?.kept, false)

        let rewind = records.compactMap { rec -> ChatTranscript.HistoryRewindRecord? in
            if case .historyRewind(let rw) = rec { return rw }
            return nil
        }.first
        XCTAssertEqual(rewind?.removedTurns, 0)
        XCTAssertEqual(rewind?.replacedTurnId, u2.turnId)

        // Replaying the session must preserve Turn 1, discard Turn 2, and keep compactionSummary == nil!
        let loaded = try XCTUnwrap(ChatTranscript.loadSession(from: writer.filePath))
        XCTAssertEqual(loaded.turns.count, 1)
        XCTAssertEqual(loaded.turns.first?.userText, "Check README.md")
        XCTAssertNil(loaded.compactionSummary, "Rolled-back compaction summary must never survive replay")
        XCTAssertNotNil(u1.turnId)
    }

    func testDraggedImagePathsAndMultimodalOpenAIAnthropicDecoding() throws {
        // Minimal valid 1x1 red PNG
        let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
        let pngData = try XCTUnwrap(Data(base64Encoded: pngBase64))

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Test macOS Finder/terminal drag-and-drop with spaces, parentheses, and '#'
        let trickyFile = dir.appendingPathComponent("Screenshot 2026-12-23 (2) #1.png")
        try pngData.write(to: trickyFile)

        // Windows separates folders with backslashes, so a terminal there does not escape with them.
        #if !os(Windows)
        let escapedPath = trickyFile.path
            .replacingOccurrences(of: " ", with: "\\ ")
            .replacingOccurrences(of: "(", with: "\\(")
            .replacingOccurrences(of: ")", with: "\\)")
            .replacingOccurrences(of: "#", with: "\\#")
        let extracted = ChatImageAttachments.extract(from: "Describe \(escapedPath) please")
        XCTAssertEqual(extracted.count, 1)
        XCTAssertEqual(extracted.first?.path, trickyFile.resolvingSymlinksInPath().standardizedFileURL.path)
        #endif

        // Test file:// URL drag-and-drop
        let fileURLString = trickyFile.absoluteString
        let extractedURL = ChatImageAttachments.extract(from: "Check \(fileURLString)")
        XCTAssertEqual(extractedURL.count, 1)

        // SSRF check: arbitrary remote HTTP/HTTPS URLs must be rejected by decodeLLMImage(fromOpenAIURL:)
        XCTAssertNil(ChatImageAttachments.decodeLLMImage(fromOpenAIURL: "https://example.com/photo.png"))
        XCTAssertNil(ChatImageAttachments.decodeLLMImage(fromOpenAIURL: "http://127.0.0.1:8080/secret.png"))

        // Decode real PNG via OpenAI multimodal ChatCompletionRequest -> LLMMessage
        let openAIJSON = """
        {
          "model": "gemma-4-e4b",
          "messages": [
            {
              "role": "user",
              "content": [
                { "type": "image_url", "image_url": { "url": "data:image/png;base64,\(pngBase64)" } },
                { "type": "text", "text": "What color is this pixel?" }
              ]
            }
          ]
        }
        """
        let openAIReq = try OpenAIFormat.parseChatRequest(Data(openAIJSON.utf8))
        let openAIMsgs = OpenAIFormat.toLLMMessages(openAIReq.messages)
        XCTAssertEqual(openAIMsgs.count, 1)
        XCTAssertTrue(openAIMsgs[0].hasMultimodalParts)
        XCTAssertEqual(openAIMsgs[0].images.count, 1)
        XCTAssertEqual(openAIMsgs[0].images.first?.width, 1)
        XCTAssertEqual(openAIMsgs[0].images.first?.height, 1)

        // Decode real PNG via Anthropic MessagesRequest -> LLMMessage
        let anthropicJSON = """
        {
          "model": "gemma-4-e4b",
          "max_tokens": 64,
          "messages": [
            {
              "role": "user",
              "content": [
                { "type": "image", "source": { "type": "base64", "media_type": "image/png", "data": "\(pngBase64)" } },
                { "type": "text", "text": "Describe this pixel." }
              ]
            }
          ]
        }
        """
        let anthropicReq = try AnthropicFormat.parseMessagesRequest(Data(anthropicJSON.utf8))
        let anthropicMsgs = AnthropicFormat.toLLMMessages(anthropicReq)
        XCTAssertEqual(anthropicMsgs.count, 1)
        XCTAssertTrue(anthropicMsgs[0].hasMultimodalParts)
        XCTAssertEqual(anthropicMsgs[0].images.count, 1)
    }
}
