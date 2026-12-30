import Foundation
import LLM
import XCTest
@testable import DesertAntCLI
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class ChatTranscriptAndSwarmTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-chat-swarm-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    // MARK: - 1. Folder Key, File Path & All JSONL Record Types

    func testFolderKeyEncodingMatchesPiConvention() {
        XCTAssertEqual(ChatTranscript.folderKey(for: "/Users/pv/Notes"), "--Users-pv-Notes--")
        XCTAssertEqual(ChatTranscript.folderKey(for: "/Users/pv/Notes/"), "--Users-pv-Notes--")
        XCTAssertEqual(ChatTranscript.folderKey(for: "/"), "--root--")
        XCTAssertEqual(ChatTranscript.folderKey(for: "C:\\Users\\pv\\Notes"), "--C--Users-pv-Notes--")
    }

    func testAllTranscriptRecordTypesRoundTripAndFlushImmediately() throws {
        let sessionsDir = tempDir.appendingPathComponent("sessions", isDirectory: true).path
        let cwd = "/Users/pv/Developer/notes"
        let writer = ChatTranscript.Writer(
            sessionId: "abc123def456",
            cwd: cwd,
            sessionsDirectory: sessionsDir
        )

        XCTAssertTrue(writer.filePath.contains("/--Users-pv-Developer-notes--/"))
        XCTAssertTrue(writer.filePath.hasSuffix("_abc123def456.jsonl"))

        // 1. session header
        let header = writer.writeSessionHeader(
            name: "Notes review",
            cwd: cwd,
            workspace: cwd,
            workspaceMode: "rw",
            model: "qwen4-35b-a3b",
            displayName: "Qwen4 35B-A3B",
            edition: "silver",
            thinkingLevel: "on",
            thinkingVisible: false,
            contextWindow: 65536,
            cliVersion: "1.1.4",
            pid: 42424,
            systemPrompt: "Be concise.",
            serverURL: "http://127.0.0.1:8080"
        )
        XCTAssertEqual(header.type, "session")
        XCTAssertEqual(header.pid, 42424)
        XCTAssertEqual(header.name, "Notes review")

        // Verify immediate flush after line 1
        let lineCountAfterHeader = try String(contentsOfFile: writer.filePath, encoding: .utf8)
            .split(separator: "\n").count
        XCTAssertEqual(lineCountAfterHeader, 1)

        // 2. session_info (/rename)
        writer.writeSessionInfo(name: "Renamed chat")

        // 3. model_change & thinking_level_change
        writer.writeModelChange(
            model: "gemma-4-e4b",
            displayName: "Gemma 4 E4B",
            edition: "standard",
            contextWindow: 131072
        )
        writer.writeThinkingLevelChange(thinkingLevel: "off", thinkingVisible: false)

        // 4. user with file + image attachments
        writer.writeUser(
            text: "Review these files",
            attachments: [
                .init(path: "/tmp/notes.md", displayPath: "notes.md", kind: "file", mimeType: "text/plain", byteCount: 120, truncated: false),
                .init(path: "/tmp/diagram.png", displayPath: "diagram.png", kind: "image", mimeType: "image/png", byteCount: 4096, truncated: false),
            ]
        )

        // 5. thinking (written even when hidden)
        writer.writeThinking(text: "Let me check notes.md first.", elapsedMs: 420.5)

        // 6. tool_call (arguments stored as JSON object, not double-encoded string)
        writer.writeToolCall(
            callId: "call_1",
            tool: "workspace_edit_file",
            arguments: .object([
                "path": .string("notes.md"),
                "old_text": .string("hello"),
                "new_text": .string("world"),
            ])
        )

        // 7. approval_request & approval_response
        writer.writeApprovalRequest(
            approvalId: "apr_001",
            callId: "call_1",
            tool: "workspace_edit_file",
            kind: "write",
            prompt: "? Edit notes.md (+1 -1 lines)",
            scope: "notes.md",
            forcePrompt: false,
            choices: [
                .init(key: "y", label: "yes", action: "once"),
                .init(key: "a", label: "yes to notes.md for this session", action: "always"),
                .init(key: "n", label: "no", action: "no"),
            ],
            diff: "-hello\n+world"
        )
        writer.writeApprovalResponse(
            approvalId: "apr_001",
            callId: "call_1",
            tool: "workspace_edit_file",
            decision: "once",
            key: "y"
        )

        // 8. tool_result with workspace edit metadata
        writer.writeToolResult(
            callId: "call_1",
            tool: "workspace_edit_file",
            text: "edited notes.md (+1 -1 lines)",
            payload: #"{"path":"notes.md"}"#,
            isError: false,
            declined: false,
            elapsedMs: 4.2,
            edit: .init(
                path: "notes.md",
                startLine: 1,
                endLine: 1,
                addedLines: 1,
                removedLines: 1,
                diff: "-hello\n+world",
                snapshotId: "edit_deadbeef"
            )
        )

        // 9. assistant raw Markdown
        writer.writeAssistant(text: "Updated `notes.md` with **world**.")

        // 10. context_compaction
        writer.writeContextCompaction(tokensBefore: 130000, tokensAfter: 80000, droppedMessages: 4, contextWindow: 131072)

        // 11. turn_end (done)
        writer.writeTurnEnd(
            stopReason: "done",
            usage: .init(promptTokens: 500, completionTokens: 60, totalTokens: 560, contextUsed: 560, contextWindow: 131072),
            metrics: .init(decodeTokPerSec: 95.4, promptTokPerSec: 1200.0, ttftMs: 140.0, dirtyMemoryBytes: 4_000_000_000)
        )

        // 12. Stopped turn (Esc / Ctrl-C keeping partial output)
        writer.writeUser(text: "Write a long poem")
        writer.writeThinking(text: "Planning stanzas...")
        writer.writeAssistant(text: "First stanza partial...")
        writer.writeTurnEnd(
            stopReason: "stopped",
            usage: .init(promptTokens: 580, completionTokens: 12, totalTokens: 592, contextUsed: 592, contextWindow: 131072)
        )

        // 13. Error turn
        writer.writeUser(text: "Trigger error")
        writer.writeTurnEnd(
            stopReason: "error",
            error: "Context limit exceeded",
            usage: .init(promptTokens: 0, completionTokens: 0, totalTokens: 0, contextUsed: 592, contextWindow: 131072)
        )

        // 14. history_rewind
        writer.writeHistoryRewind(reason: "undo", removedTurns: 1, remainingTurns: 1)

        // Read back every single record and assert fields
        let records = ChatTranscript.readRecords(from: writer.filePath)
        XCTAssertEqual(records.count, 20)

        let types = records.map(\.typeName)
        XCTAssertEqual(types, [
            "session",
            "session_info",
            "model_change",
            "thinking_level_change",
            "user",
            "thinking",
            "tool_call",
            "approval_request",
            "approval_response",
            "tool_result",
            "assistant",
            "context_compaction",
            "turn_end",
            "user",
            "thinking",
            "assistant",
            "turn_end",
            "user",
            "turn_end",
            "history_rewind",
        ])
    }

    func testEveryRecordTypeCountAndReplayIncludingRewind() throws {
        let sessionsDir = tempDir.appendingPathComponent("sessions2", isDirectory: true).path
        let writer = ChatTranscript.Writer(sessionId: "sess_replay_1", cwd: "/Users/pv/Work", sessionsDirectory: sessionsDir)

        writer.writeSessionHeader(
            name: "Initial",
            cwd: "/Users/pv/Work",
            workspace: "/Users/pv/Work",
            workspaceMode: "rw",
            model: "qwen3.5-4b",
            displayName: "Qwen3.5 4B",
            edition: "silver",
            thinkingLevel: "on",
            thinkingVisible: false,
            contextWindow: 65536,
            pid: 1001,
            systemPrompt: "System rule"
        )
        writer.writeSessionInfo(name: "Final Title")
        writer.writeModelChange(model: "gemma-4-e4b", displayName: "Gemma 4 E4B", edition: "standard", contextWindow: 131072)
        writer.writeThinkingLevelChange(thinkingLevel: "off", thinkingVisible: false)

        // Turn 1 with tool call + edit result
        writer.writeUser(text: "Edit notes.md")
        writer.writeThinking(text: "Need to edit line 2")
        writer.writeToolCall(callId: "c1", tool: "workspace_edit_file", arguments: .object(["path": .string("notes.md")]))
        writer.writeApprovalRequest(
            approvalId: "a1",
            callId: "c1",
            tool: "workspace_edit_file",
            kind: "write",
            prompt: "? Edit notes.md (+1 -1 lines)",
            scope: "notes.md",
            forcePrompt: false,
            choices: [.init(key: "y", label: "yes", action: "once")],
            diff: "-old\n+new"
        )
        writer.writeApprovalResponse(approvalId: "a1", callId: "c1", tool: "workspace_edit_file", decision: "once", key: "y")
        writer.writeToolResult(
            callId: "c1",
            tool: "workspace_edit_file",
            text: "edited notes.md (+1 -1 lines)",
            payload: #"{"path":"notes.md","addedLines":1}"#,
            isError: false,
            declined: false,
            elapsedMs: 3.1,
            edit: .init(path: "notes.md", startLine: 2, endLine: 2, addedLines: 1, removedLines: 1, diff: "-old\n+new", snapshotId: "edit_12345678")
        )
        writer.writeAssistant(text: "Done editing notes.md.")
        writer.writeContextCompaction(tokensBefore: 120000, tokensAfter: 60000, droppedMessages: 3, contextWindow: 131072)
        writer.writeTurnEnd(
            stopReason: "done",
            usage: .init(promptTokens: 200, completionTokens: 40, totalTokens: 240, contextUsed: 240, contextWindow: 131072)
        )

        // Turn 2 (stopped mid-reply, then rewound via /undo)
        writer.writeUser(text: "Write a novel")
        writer.writeAssistant(text: "Chapter 1...")
        writer.writeTurnEnd(
            stopReason: "stopped",
            usage: .init(promptTokens: 260, completionTokens: 10, totalTokens: 270, contextUsed: 270, contextWindow: 131072)
        )
        writer.writeHistoryRewind(reason: "undo", removedTurns: 1, remainingTurns: 1)

        // Verify raw JSONL structure: tool_call arguments are a JSON object (not string)
        let rawText = try String(contentsOfFile: writer.filePath, encoding: .utf8)
        XCTAssertTrue(rawText.contains(#""arguments":{"path":"notes.md"}"#))
        XCTAssertTrue(rawText.contains(#""snapshotId":"edit_12345678""#))
        XCTAssertTrue(rawText.contains(#""stopReason":"stopped""#))
        XCTAssertTrue(rawText.contains(#""type":"context_compaction""#))
        XCTAssertTrue(rawText.contains(#""type":"history_rewind""#))
        XCTAssertTrue(rawText.contains(#""turnId":"t_0001_"#))
        XCTAssertTrue(rawText.contains(#""turnId":"t_0002_"#))

        // Verify full resume reconstruction
        let loaded = try XCTUnwrap(ChatTranscript.loadSession(from: writer.filePath))
        XCTAssertEqual(loaded.id, "sess_replay_1")
        XCTAssertEqual(loaded.name, "Final Title")
        XCTAssertEqual(loaded.modelID, "gemma-4-e4b")
        XCTAssertEqual(loaded.edition, "standard")
        XCTAssertEqual(loaded.workspace, "/Users/pv/Work")
        XCTAssertEqual(loaded.workspaceMode, "rw")
        XCTAssertEqual(loaded.thinkingLevel, "off")
        XCTAssertEqual(loaded.systemPrompt, "System rule")
        // Turn 2 was rewound, leaving Turn 1 with its tool call and tool response intact!
        XCTAssertEqual(loaded.turns.count, 1)
        XCTAssertEqual(loaded.turns[0].userText, "Edit notes.md")
        XCTAssertEqual(loaded.turns[0].assistantText, "Done editing notes.md.")
        XCTAssertTrue(loaded.turns[0].transcriptMessages.contains(where: { $0.role == .assistant && $0.content.contains("<tool_call>") && $0.content.contains(#""id":"c1""#) }))
        XCTAssertTrue(loaded.turns[0].transcriptMessages.contains(where: { $0.role == .user && $0.content.contains("<tool_response name=\"workspace_edit_file\" id=\"c1\">") }))

        // Verify attach() switches writer to an existing JSONL file (as /sessions does) and continues turn numbering
        let firstPath = writer.filePath
        writer.rotate(newSessionId: "sess_replay_2", cwd: "/Users/pv/Work")
        writer.writeSessionHeader(
            name: "Second chat",
            cwd: "/Users/pv/Work",
            workspace: "/Users/pv/Work",
            workspaceMode: "rw",
            model: "gemma-4-e4b",
            displayName: "Gemma 4 E4B",
            edition: "standard",
            thinkingLevel: "off",
            thinkingVisible: false,
            contextWindow: 131072,
            pid: 1001,
            systemPrompt: nil
        )
        XCTAssertNotEqual(writer.filePath, firstPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: writer.filePath))

        writer.attach(sessionId: "sess_replay_1", filePath: firstPath)
        XCTAssertEqual(writer.filePath, firstPath)
        XCTAssertEqual(writer.sessionId, "sess_replay_1")
        let resumedInfo = writer.writeSessionInfo(pid: 2002)
        XCTAssertEqual(resumedInfo.pid, 2002)
        let followUpUser = writer.writeUser(text: "Back in session 1")
        XCTAssertEqual(followUpUser.turnId?.hasPrefix("t_0003_"), true)
        let firstRecordsAfterAttach = ChatTranscript.readRecords(from: firstPath)
        XCTAssertEqual(firstRecordsAfterAttach.last?.typeName, "user")
    }

    func testRemoteReasoningDeltaStylesEachLineIndependently() {
        let palette = Palette(enabled: true)
        let rail = "  \(palette.paint(.hairline, "│ "))"
        let formatted = ChatREPL.formatReasoningDelta("first line\nsecond line", palette: palette, rail: rail)
        let lines = formatted.split(separator: "\n", omittingEmptySubsequences: false)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].contains("first line"))
        XCTAssertTrue(lines[1].hasPrefix(rail))
        XCTAssertTrue(lines[1].contains(palette.faint("second line")))

        let plain = ChatREPL.formatReasoningDelta("first\nsecond", palette: Palette(enabled: false), rail: "  │ ")
        XCTAssertEqual(plain, "first\nsecond")
    }

    // MARK: - 2. Session Store: JSONL + Legacy .json Compatibility & --resume Lookup

    func testSessionStoreFindsJSONLAndLegacyJSON() throws {
        let sessionsDir = tempDir.appendingPathComponent("store", isDirectory: true).path

        // Write a legacy flat <id>.json session
        let legacy = SavedChatSession(
            id: "legacy999",
            modelID: "qwen3.5-4b",
            edition: "silver",
            systemPrompt: nil,
            turns: [SavedChatTurn(user: "Legacy hello", assistant: "Legacy hi")],
            updatedAt: Date().timeIntervalSince1970 - 60
        )
        ChatSessionStore.save(legacy, directory: sessionsDir)

        // Write a newer JSONL transcript
        let writer = ChatTranscript.Writer(sessionId: "modern123abc", cwd: "/Users/pv/Demo", sessionsDirectory: sessionsDir)
        writer.writeSessionHeader(
            name: "Demo Sprint",
            cwd: "/Users/pv/Demo",
            workspace: "/Users/pv/Demo",
            workspaceMode: "rw",
            model: "qwen4-35b-a3b",
            displayName: "Qwen4 35B-A3B",
            edition: "silver",
            thinkingLevel: "on",
            thinkingVisible: false,
            contextWindow: 65536,
            pid: 555,
            systemPrompt: nil
        )
        writer.writeUser(text: "Modern hello")
        writer.writeAssistant(text: "Modern hi")
        writer.writeTurnEnd(
            stopReason: "done",
            usage: .init(promptTokens: 10, completionTokens: 5, totalTokens: 15, contextUsed: 15, contextWindow: 65536)
        )

        let listed = ChatSessionStore.listLoaded(directory: sessionsDir, limit: 10)
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(listed[0].id, "modern123abc")
        XCTAssertEqual(listed[1].id, "legacy999")
        XCTAssertTrue(listed[1].isLegacyJSON)

        // Find by exact id, unique prefix, name, and legacy id
        XCTAssertEqual(ChatSessionStore.find(idOrName: "modern123abc", directory: sessionsDir)?.name, "Demo Sprint")
        XCTAssertEqual(ChatSessionStore.find(idOrName: "modern1", directory: sessionsDir)?.id, "modern123abc")
        XCTAssertEqual(ChatSessionStore.find(idOrName: "Demo Sprint", directory: sessionsDir)?.id, "modern123abc")
        XCTAssertEqual(ChatSessionStore.find(idOrName: "legacy999", directory: sessionsDir)?.turns.first?.userText, "Legacy hello")

        // --continue shortcut returns latest
        XCTAssertEqual(ChatSessionStore.latestLoaded(directory: sessionsDir)?.id, "modern123abc")
        XCTAssertEqual(ChatSessionStore.latestLoaded(forModel: "qwen3.5-4b", directory: sessionsDir)?.id, "legacy999")
    }

    // MARK: - 3. Real Workspace Edit, Approvals Answered Each Way, and Failed/Declined Tool

    func testToolExecutorRecordsWorkspaceEditApprovalOnceAlwaysNoUnansweredAndFailure() async throws {
        let wsRoot = tempDir.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: wsRoot, withIntermediateDirectories: true)
        let notesURL = wsRoot.appendingPathComponent("notes.md")
        try "Line 1\nLine 2\nLine 3\n".write(to: notesURL, atomically: true, encoding: .utf8)

        let sessionsDir = tempDir.appendingPathComponent("ws_sessions", isDirectory: true).path
        let writer = ChatTranscript.Writer(sessionId: "tooltest01", cwd: wsRoot.path, sessionsDirectory: sessionsDir)
        writer.writeSessionHeader(
            name: "Tool tests",
            cwd: wsRoot.path,
            workspace: wsRoot.path,
            workspaceMode: "rw",
            model: "qwen3.5-4b",
            displayName: "Qwen3.5 4B",
            edition: "silver",
            thinkingLevel: "off",
            thinkingVisible: false,
            contextWindow: 32768,
            pid: 9001,
            systemPrompt: nil
        )

        let ws = try WorkspaceScope(directory: wsRoot.path, writable: true)
        let history = WorkspaceEditHistory(storageDirectory: tempDir.appendingPathComponent("state"), workspaceRoot: wsRoot)
        let locks = WorkspaceLockStore(storageDirectory: tempDir.appendingPathComponent("state"))

        let answersQueue = AnswerBox([
            ToolApprovalOutcome(approval: .once, key: "y"),
            ToolApprovalOutcome(approval: .deny, key: "n"),
            ToolApprovalOutcome(approval: .session, key: "a"),
            nil, // unanswered (non-TTY)
        ])

        let observer = ToolApprovalObserver(
            onRequest: { approvalId, callId, action, prompt, choices in
                let diff = ChatTranscript.formatUnifiedDiff(action.fullPreviewLines)
                writer.writeApprovalRequest(
                    approvalId: approvalId,
                    callId: callId,
                    tool: action.tool,
                    kind: action.kind.rawValue,
                    prompt: prompt,
                    scope: action.scope,
                    forcePrompt: action.forcePrompt,
                    choices: choices,
                    diff: diff.isEmpty ? nil : diff
                )
            },
            onResponse: { approvalId, callId, action, decision, key in
                writer.writeApprovalResponse(
                    approvalId: approvalId,
                    callId: callId,
                    tool: action.tool,
                    decision: decision,
                    key: key
                )
            }
        )

        let perms = ToolPermissions(observer: observer) { _ in answersQueue.next() }
        let executor = ToolExecutor(
            specialists: false,
            workspace: ws,
            web: true,
            permissions: perms,
            editHistory: history,
            lockStore: locks
        )

        // 1. Answered `once` (y) -> succeeds with full edit metadata + snapshotId
        let editCall1 = ParsedToolCall(
            id: "call_edit_1",
            name: "workspace_edit_file",
            arguments: .object([
                "path": .string("notes.md"),
                "old_text": .string("Line 2"),
                "new_text": .string("Line Two"),
            ])
        )
        let res1 = await executor.execute(editCall1)
        XCTAssertFalse(res1.isError)
        XCTAssertFalse(res1.declined)
        let meta1 = try XCTUnwrap(res1.editMetadata)
        XCTAssertEqual(meta1.path, "notes.md")
        XCTAssertEqual(meta1.addedLines, 1)
        XCTAssertEqual(meta1.removedLines, 1)
        XCTAssertTrue(meta1.diff.contains("-Line 2"))
        XCTAssertTrue(meta1.diff.contains("+Line Two"))
        XCTAssertNotNil(meta1.snapshotId)
        writer.writeToolResult(callId: editCall1.id, tool: editCall1.name, text: res1.summary, payload: res1.jsonPayload, isError: res1.isError, declined: res1.declined, elapsedMs: res1.elapsedMs, edit: res1.editMetadata)

        // 2. Answered `no` (n) -> declined = true, file untouched
        let editCall2 = ParsedToolCall(
            id: "call_edit_2",
            name: "workspace_edit_file",
            arguments: .object([
                "path": .string("notes.md"),
                "old_text": .string("Line 3"),
                "new_text": .string("Line Three"),
            ])
        )
        let res2 = await executor.execute(editCall2)
        XCTAssertTrue(res2.isError)
        XCTAssertTrue(res2.declined)
        XCTAssertNil(res2.editMetadata)
        writer.writeToolResult(callId: editCall2.id, tool: editCall2.name, text: res2.summary, payload: res2.jsonPayload, isError: res2.isError, declined: res2.declined, elapsedMs: res2.elapsedMs, edit: res2.editMetadata)

        // 3. Answered `always` (a) -> succeeds and grants session permission for notes.md
        let editCall3 = ParsedToolCall(
            id: "call_edit_3",
            name: "workspace_edit_file",
            arguments: .object([
                "path": .string("notes.md"),
                "old_text": .string("Line 3"),
                "new_text": .string("Line Three"),
            ])
        )
        let res3 = await executor.execute(editCall3)
        XCTAssertFalse(res3.isError)
        XCTAssertTrue(perms.hasGrant(ToolGrant(kind: .write, scope: "notes.md")))

        // 4. Answered `nil` (unanswered) on a different file -> declined = true
        let writeCall4 = ParsedToolCall(
            id: "call_write_4",
            name: "workspace_write_file",
            arguments: .object([
                "path": .string("other.md"),
                "content": .string("hello\n"),
            ])
        )
        let res4 = await executor.execute(writeCall4)
        XCTAssertTrue(res4.isError)
        XCTAssertTrue(res4.declined)

        // 5. Failed tool (non-existent file read, no approval required, declined == false)
        let failCall = ParsedToolCall(
            id: "call_fail_5",
            name: "workspace_read_file",
            arguments: .object(["path": .string("missing.md")])
        )
        let res5 = await executor.execute(failCall)
        XCTAssertTrue(res5.isError)
        XCTAssertFalse(res5.declined)
        writer.writeToolResult(callId: failCall.id, tool: failCall.name, text: res5.summary, payload: res5.jsonPayload, isError: res5.isError, declined: res5.declined, elapsedMs: res5.elapsedMs, edit: nil)

        // Check recorded approval decisions in JSONL
        let records = ChatTranscript.readRecords(from: writer.filePath)
        let responses = records.compactMap { rec -> ChatTranscript.ApprovalResponseRecord? in
            if case .approvalResponse(let r) = rec { return r }
            return nil
        }
        XCTAssertEqual(responses.map(\.decision), ["once", "no", "always", "unanswered"])
        XCTAssertEqual(responses.map(\.key), ["y", "n", "a", nil] as [String?])

        let requests = records.compactMap { rec -> ChatTranscript.ApprovalRequestRecord? in
            if case .approvalRequest(let r) = rec { return r }
            return nil
        }
        XCTAssertEqual(requests.count, 4)
        for req in requests {
            XCTAssertTrue(req.prompt.hasPrefix("? "), "Approval prompt must start with '? ' at column 0: \(req.prompt)")
        }
    }

    // MARK: - 4. Single-Key Approval Prompt Contract

    func testSingleKeyApprovalPromptFormatAndByteMapping() {
        let editAction = ToolAction(
            kind: .write,
            tool: "workspace_edit_file",
            summary: "Edit notes.md (+1 -1 lines)",
            scope: "notes.md"
        )
        XCTAssertEqual(TerminalApprovalPrompt.promptLine(for: editAction), "? Edit notes.md (+1 -1 lines)")

        let webAction = ToolAction(
            kind: .network,
            tool: "web_fetch",
            summary: "Fetch https://example.com/a\u{1B}[31m",
            scope: "example.com"
        )
        let webPrompt = TerminalApprovalPrompt.promptLine(for: webAction)
        XCTAssertTrue(webPrompt.hasPrefix("? Fetch https://example.com/a"))
        XCTAssertFalse(webPrompt.contains("\u{1B}"))

        // Single-key byte mapping (no Enter needed)
        XCTAssertEqual(
            TerminalApprovalPrompt.interpretSingleKeyByte(UInt8(ascii: "y"), allowAlways: true, allowExpand: false),
            .answer(.init(approval: .once, key: "y"))
        )
        XCTAssertEqual(
            TerminalApprovalPrompt.interpretSingleKeyByte(UInt8(ascii: "a"), allowAlways: true, allowExpand: false),
            .answer(.init(approval: .session, key: "a"))
        )
        // Locked lines disallow `a`
        XCTAssertNil(
            TerminalApprovalPrompt.interpretSingleKeyByte(UInt8(ascii: "a"), allowAlways: false, allowExpand: false)
        )
        XCTAssertEqual(
            TerminalApprovalPrompt.interpretSingleKeyByte(UInt8(ascii: "d"), allowAlways: true, allowExpand: true),
            .expand
        )
        XCTAssertEqual(
            TerminalApprovalPrompt.interpretSingleKeyByte(UInt8(ascii: "n"), allowAlways: true, allowExpand: false),
            .answer(.init(approval: .deny, key: "n"))
        )
        XCTAssertEqual(
            TerminalApprovalPrompt.interpretSingleKeyByte(0x1B, allowAlways: true, allowExpand: false, isBareEscape: true),
            .answer(.init(approval: .deny, key: "esc"))
        )
        XCTAssertNil(
            TerminalApprovalPrompt.interpretSingleKeyByte(0x1B, allowAlways: true, allowExpand: false, isBareEscape: false)
        )
        XCTAssertEqual(
            TerminalApprovalPrompt.interpretSingleKeyByte(0x03, allowAlways: true, allowExpand: false),
            .answer(.init(approval: .deny, key: "ctrl-c"))
        )
        XCTAssertNil(
            TerminalApprovalPrompt.interpretSingleKeyByte(UInt8(ascii: "x"), allowAlways: true, allowExpand: false)
        )
    }

    // MARK: - 5. Screen State: Fixed Working Line & Narrow 50-Col Status Line

    func testFixedWorkingLineFitsNarrowScreens() {
        let plain = Palette(enabled: false)
        let narrow = ChatChrome.formatWorkingLine(
            frame: "⠋",
            detail: "workspace_read_file(path=\"very/long/path/to/file.md\")",
            elapsedSeconds: 3.2,
            queuedCount: 1,
            maxWidth: 48,
            palette: plain
        )
        XCTAssertTrue(narrow.hasPrefix("── ⠋ Working"))
        XCTAssertTrue(narrow.hasSuffix(" ──"))
        XCTAssertLessThanOrEqual(narrow.count, 48)

        let minimal = ChatChrome.formatWorkingLine(
            frame: "⠙",
            detail: "Working",
            elapsedSeconds: 0.4,
            queuedCount: 0,
            maxWidth: 48,
            palette: plain
        )
        XCTAssertEqual(minimal, "── ⠙ Working · 0s ──")
    }

    func testNarrowStatusLineDropsFolderBeforeModelAndContext() {
        let plain = Palette(enabled: false)
        let narrowWidth = ChatChrome.cardWidth(columns: 50) // 46 cols
        XCTAssertEqual(narrowWidth, 46)
        XCTAssertEqual(ChatChrome.composerWidth(columns: 50), 46)
        XCTAssertEqual(ChatChrome.composerWidth(columns: 160), 156)

        let line50 = ChatChrome.formatStatusLine(
            displayName: "Gemma 4 E4B",
            editionLabel: "Silver",
            workspaceLabel: "my-very-long-workspace-folder (rw)",
            webEnabled: true,
            position: 4000,
            contextLength: 131072,
            width: narrowWidth,
            palette: plain
        )
        let stripped50 = line50.trimmingCharacters(in: .whitespaces)
        XCTAssertLessThanOrEqual(stripped50.count, narrowWidth)
        XCTAssertTrue(stripped50.contains("Gemma 4 E4B"))
        XCTAssertTrue(stripped50.contains("3.9K/128K ctx"))
        XCTAssertFalse(stripped50.contains("my-very-long-workspace-folder"))

        // Wide screen retains folder and right hints
        let wideLine = ChatChrome.formatStatusLine(
            displayName: "Gemma 4 E4B",
            editionLabel: "Silver",
            workspaceLabel: "notes (rw)",
            webEnabled: false,
            position: 4000,
            contextLength: 131072,
            width: 84,
            palette: plain
        )
        XCTAssertTrue(wideLine.contains("notes (rw)"))
        XCTAssertTrue(wideLine.contains("/help"))
    }

    // MARK: - 6. Typing While Working: Esc Stop & Queued Input

    func testTurnInputStateHandlesEscStopArrowsAndQueuedMessages() {
        var state = TurnInputState()

        // Bare Esc cancels
        XCTAssertEqual(state.handleBareEscape(), .cancelled)
        // Ctrl-C cancels
        XCTAssertEqual(state.handleByte(0x03), .cancelled)
        // Arrow escape sequence does not cancel
        state.handleEscapeSequence([0x5B, 0x41])

        // Type "hello!" with backspace and Enter -> queues "hello"
        for b in Array("hellox".utf8) {
            _ = state.handleByte(b)
        }
        _ = state.handleByte(0x7F) // backspace 'x'
        XCTAssertEqual(state.handleByte(0x0D), .queued("hello"))

        // Bracketed paste keeps newlines inside one queued message
        state.handleEscapeSequence([0x5B, 0x32, 0x30, 0x30, 0x7E])
        for b in Array("line 1\nline 2".utf8) {
            _ = state.handleByte(b)
        }
        state.handleEscapeSequence([0x5B, 0x32, 0x30, 0x31, 0x7E])
        XCTAssertEqual(state.handleByte(0x0D), .queued("line 1\nline 2"))
    }

    func testTurnInputMonitorUpRecallsQueuedMessagesIntoDraftAndClearsQueue() {
        var recalledPayloads: [[String]] = []
        var queuedEvents: [(String, Int)] = []
        let monitor = TurnInputMonitor(
            initialQueued: ["first"],
            onQueued: { text, count in queuedEvents.append((text, count)) },
            onQueueRecalled: { recalled in recalledPayloads.append(recalled) }
        )

        // Queue a second message during the active turn.
        for b in Array("second".utf8) { monitor.processByte(b) }
        monitor.processByte(0x0D)
        XCTAssertEqual(monitor.snapshotAllQueued(), ["first", "second"])
        XCTAssertEqual(queuedEvents.last?.1, 2)

        // Up with non-empty draft does nothing.
        monitor.processByte(UInt8(ascii: "x"))
        monitor.processEscapeSequence([0x5B, 0x41])
        XCTAssertEqual(monitor.snapshotAllQueued(), ["first", "second"])
        XCTAssertTrue(recalledPayloads.isEmpty)

        // Clear draft with backspace, then Up recalls both messages joined by newline and clears queue.
        monitor.processByte(0x7F)
        monitor.processEscapeSequence([0x5B, 0x41])
        XCTAssertEqual(recalledPayloads, [["first", "second"]])
        XCTAssertEqual(monitor.snapshotAllQueued(), [])
        XCTAssertTrue(monitor.didRecallInitialQueue)

        // Up again with nothing queued does nothing.
        monitor.processEscapeSequence([0x4F, 0x41])
        XCTAssertEqual(recalledPayloads.count, 1)

        // Ctrl-U clears the recalled draft, then typing + Enter queues only the new message.
        monitor.processByte(0x15)
        for b in Array("kept".utf8) { monitor.processByte(b) }
        monitor.processByte(0x0D)
        XCTAssertEqual(monitor.snapshotAllQueued(), ["kept"])
        XCTAssertEqual(monitor.takePendingDraft(), "")

        // Recall again via SS3 Up and verify draft holds the recalled message.
        monitor.processEscapeSequence([0x4F, 0x41])
        XCTAssertEqual(monitor.snapshotAllQueued(), [])
        XCTAssertEqual(monitor.takePendingDraft(), "kept")
    }

    func testTurnInputMonitorDraftCallbacksAndWorkingLineEcho() {
        var draftUpdates: [String] = []
        let monitor = TurnInputMonitor(
            onDraftChanged: { draft in draftUpdates.append(draft) }
        )

        for b in Array("hi!".utf8) { monitor.processByte(b) }
        XCTAssertEqual(monitor.currentDraft, "hi!")
        XCTAssertEqual(draftUpdates, ["h", "hi", "hi!"])

        monitor.processByte(0x7F) // Backspace
        XCTAssertEqual(monitor.currentDraft, "hi")
        XCTAssertEqual(draftUpdates.last, "hi")

        monitor.processByte(0x0D) // Enter queues and clears draft
        XCTAssertEqual(monitor.currentDraft, "")
        XCTAssertEqual(draftUpdates.last, "")
        XCTAssertEqual(monitor.snapshotAllQueued(), ["hi"])

        // Up arrow recalls queued item and emits its text to the draft callback.
        monitor.processEscapeSequence([0x5B, 0x41])
        XCTAssertEqual(monitor.currentDraft, "hi")
        XCTAssertEqual(draftUpdates.last, "hi")

        let plain = Palette(enabled: false)
        let shortLine = ChatChrome.formatWorkingLine(
            frame: "⠋",
            detail: "Gathering...",
            elapsedSeconds: 12,
            queuedCount: 1,
            draftPreview: "follow up",
            maxWidth: 80,
            palette: plain
        )
        XCTAssertTrue(shortLine.contains("1q"))
        XCTAssertTrue(shortLine.contains("› follow up▏"))
        XCTAssertLessThanOrEqual(shortLine.count, 80)

        // Initial draft carries over across auto-dequeued turns and supports immediate Backspace.
        let carried = TurnInputMonitor(initialDraft: "abc")
        XCTAssertEqual(carried.currentDraft, "abc")
        carried.processByte(0x7F)
        XCTAssertEqual(carried.currentDraft, "ab")

        // Wide Unicode (CJK, VS16 emoji, flags) and C1 control scalars never wrap or leak escape codes.
        let wideLine = ChatChrome.formatWorkingLine(
            frame: "⠋",
            detail: "Working",
            elapsedSeconds: 5,
            queuedCount: 0,
            draftPreview: "\u{009B}31m❤️🇺🇸你好世界テスト",
            maxWidth: 36,
            palette: plain
        )
        XCTAssertFalse(wideLine.unicodeScalars.contains(where: { $0.value == 0x9B }))
        XCTAssertTrue(wideLine.contains("› "))
        XCTAssertLessThanOrEqual(wideLine.count, 36)

        let longDraft = "We want to focus on the whole harness and show real benchmark wins across every local model"
        let narrowLine = ChatChrome.formatWorkingLine(
            frame: "⠋",
            detail: "Gathering...",
            elapsedSeconds: 95,
            queuedCount: 0,
            draftPreview: longDraft,
            maxWidth: 48,
            palette: plain
        )
        XCTAssertTrue(narrowLine.contains("..."))
        XCTAssertTrue(narrowLine.contains("model▏"))
        XCTAssertLessThanOrEqual(narrowLine.count, 48)
    }

    // MARK: - 7. Shared Server Registry, Auto-Discovery & SSE Streaming Client

    func testServeDiscoveryRegistryAndDeadPIDPruning() {
        let regDir = tempDir.appendingPathComponent("servers", isDirectory: true).path
        let livePID = Int(ProcessInfo.processInfo.processIdentifier)

        let liveRec = ServeDiscovery.ServerRecord(
            pid: livePID,
            url: "https://pv-mb.tailnet.ts.net",
            directURL: "http://127.0.0.1:8080",
            bindHost: "127.0.0.1",
            port: 8080,
            model: "qwen4-35b-a3b",
            edition: "silver",
            contextWindow: 65536,
            startedAt: ChatTranscript.formatISO8601()
        )
        let deadRec = ServeDiscovery.ServerRecord(
            pid: 999_999,
            url: "http://127.0.0.1:8081",
            directURL: "http://127.0.0.1:8081",
            bindHost: "127.0.0.1",
            port: 8081,
            model: "gemma-4-e4b",
            edition: "silver",
            contextWindow: 32768,
            startedAt: ChatTranscript.formatISO8601()
        )
        ServeDiscovery.register(liveRec, directory: regDir)
        ServeDiscovery.register(deadRec, directory: regDir)

        let listed = ServeDiscovery.listRegistered(directory: regDir, checkPIDAlive: true)
        XCTAssertEqual(listed.map(\.pid), [livePID])
        XCTAssertEqual(ServeDiscovery.directLocalURL(bindHost: "0.0.0.0", port: 8080), "http://127.0.0.1:8080")
        XCTAssertEqual(ServeDiscovery.directLocalURL(bindHost: "100.64.1.2", port: 8080), "http://100.64.1.2:8080")

        ServeDiscovery.unregister(pid: livePID, directory: regDir)
        XCTAssertTrue(ServeDiscovery.listRegistered(directory: regDir, checkPIDAlive: false).isEmpty)
    }

    func testServeDiscoveryAndSSEClientAgainstLoopbackMockServer() async throws {
        #if !os(Windows)
        let mock = try LoopbackMockServe()
        defer { mock.stop() }

        let regDir = tempDir.appendingPathComponent("mock_servers", isDirectory: true).path
        ServeDiscovery.register(
            ServeDiscovery.ServerRecord(
                pid: Int(ProcessInfo.processInfo.processIdentifier),
                url: "https://mock.tailnet.ts.net",
                directURL: mock.baseURL,
                bindHost: "127.0.0.1",
                port: mock.port,
                model: "qwen4-35b-a3b",
                edition: "silver",
                contextWindow: 65536,
                startedAt: ChatTranscript.formatISO8601()
            ),
            directory: regDir
        )

        // Auto-discover matches same model
        let matched = await ServeDiscovery.autoDiscover(
            requestedModel: "qwen4-35b-a3b",
            requestedEdition: .silver,
            registryDirectory: regDir,
            probeDefaultPort: false
        )
        XCTAssertEqual(matched?.url, mock.baseURL)
        XCTAssertEqual(matched?.displayURL, "https://mock.tailnet.ts.net")
        XCTAssertEqual(matched?.contextWindow, 65536)

        // Auto-discover does NOT hijack a server running a different model
        let mismatch = await ServeDiscovery.autoDiscover(
            requestedModel: "gemma-4-e2b",
            requestedEdition: .silver,
            registryDirectory: regDir,
            probeDefaultPort: false
        )
        XCTAssertNil(mismatch)

        // Stream SSE reasoning + content + tool call + usage from mock server
        let streamedReasoning = StringCollector()
        let streamedContent = StringCollector()
        let result = try await ServeChatClient.streamCompletion(
            baseURL: mock.baseURL,
            modelSpec: "qwen4-35b-a3b:silver",
            messages: ServeChatClient.toWireMessages([.user("Read notes.md")]),
            tools: [],
            maxTokens: 256,
            temperature: 0.0,
            seed: 0,
            noThink: false,
            backendName: "Metal",
            isCancelled: { false },
            onReasoningDelta: { streamedReasoning.append($0) },
            onContentDelta: { streamedContent.append($0) }
        )
        XCTAssertEqual(streamedReasoning.value, "Checking notes")
        XCTAssertEqual(streamedContent.value, "Hello from shared server.")
        XCTAssertEqual(result.toolCalls.count, 1)
        XCTAssertEqual(result.toolCalls[0].name, "workspace_read_file")
        XCTAssertEqual(result.metrics.promptTokens, 42)
        XCTAssertEqual(result.metrics.generatedTokens, 11)
        XCTAssertFalse(result.cancelled)
        #endif
    }

    // MARK: - 8. Capabilities, Slash Commands Registry & CLI Flag Parsing

    func testCapabilitiesAndSlashCommandsPayloads() throws {
        let caps = ChatSlashCommands.capabilities(sessionsDirectory: "/tmp/sessions")
        XCTAssertEqual(caps.transcriptVersion, 1)
        XCTAssertEqual(caps.approval.promptPrefix, "? ")
        XCTAssertTrue(caps.approval.singleKey)
        XCTAssertTrue(caps.features.liveTranscript)
        XCTAssertTrue(caps.features.sharedServer)
        XCTAssertTrue(caps.features.escStop)
        XCTAssertTrue(caps.features.queuedInput)
        XCTAssertTrue(caps.flags.contains("--resume"))
        XCTAssertTrue(caps.flags.contains("--name"))
        XCTAssertTrue(caps.flags.contains("--server"))
        XCTAssertTrue(caps.flags.contains("--list-commands"))
        XCTAssertTrue(caps.flags.contains("--capabilities"))
        XCTAssertTrue(caps.recordTypes.contains("session"))
        XCTAssertTrue(caps.recordTypes.contains("thinking_delta"))
        XCTAssertTrue(caps.recordTypes.contains("assistant_delta"))
        XCTAssertTrue(caps.recordTypes.contains("turn_end"))
        XCTAssertTrue(caps.recordTypes.contains("approval_request"))
        XCTAssertTrue(caps.recordTypes.contains("context_compaction"))
        XCTAssertTrue(caps.recordTypes.contains("history_rewind"))
        XCTAssertTrue(caps.features.liveText)
        XCTAssertTrue(caps.features.imagePathAttachments)
        XCTAssertFalse(caps.serverRegistryDirectory.isEmpty)

        let names = Set(ChatSlashCommands.all.map(\.name))
        XCTAssertTrue(names.contains("/rename"))
        XCTAssertTrue(names.contains("/new"))
        XCTAssertTrue(names.contains("/model"))
        XCTAssertTrue(names.contains("/edition"))
        XCTAssertTrue(names.contains("/sessions"))

        // Verify JSON encoding produces clean JSON
        let capsData = try JSONEncoder().encode(caps)
        let cmdsData = try JSONEncoder().encode(ChatSlashCommands.CommandsPayload(commands: ChatSlashCommands.all))
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: capsData))
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: cmdsData))

        // Verify ArgumentParser parses every new flag
        let parsed = try Chat.parse([
            "qwen4-35b-a3b",
            "--dir", "/tmp",
            "-n", "Swarm test",
            "--session-id", "swarm_01",
            "--server", "http://127.0.0.1:8080",
        ])
        XCTAssertEqual(parsed.model, "qwen4-35b-a3b")
        XCTAssertEqual(parsed.name, "Swarm test")
        XCTAssertEqual(parsed.sessionId, "swarm_01")
        XCTAssertEqual(parsed.server, "http://127.0.0.1:8080")

        let parsedResume = try Chat.parse(["--resume", "abc123"])
        XCTAssertEqual(parsedResume.resume, "abc123")

        // Mutually exclusive flags fail validation
        XCTAssertThrowsError(try Chat.parse(["--continue", "--resume", "abc123"]))
        XCTAssertThrowsError(try Chat.parse(["--server", "http://127.0.0.1:8080", "--no-server"]))
        XCTAssertThrowsError(try Chat.parse(["--session-id", "../escape"]))
    }

    // MARK: - 9. Live Streaming Deltas (200 ms / Newline Flush, itemId, Stopped Mid-Reply)

    func testLiveDeltaEmitterCoalesces200msAndNewlinesAndPreservesItemID() throws {
        let sessionsDir = tempDir.appendingPathComponent("deltas", isDirectory: true).path
        let writer = ChatTranscript.Writer(sessionId: "delta_test_1", cwd: "/Users/pv/Notes", sessionsDirectory: sessionsDir)
        writer.writeSessionHeader(
            name: "Live text",
            cwd: "/Users/pv/Notes",
            workspace: "/Users/pv/Notes",
            workspaceMode: "rw",
            model: "gemma-4-e4b",
            displayName: "Gemma 4 E4B",
            edition: "silver",
            thinkingLevel: "on",
            thinkingVisible: false,
            contextWindow: 131072,
            pid: 7777,
            systemPrompt: nil
        )
        let userRec = writer.writeUser(text: "Explain this")

        let clock = FakeClock(start: 1000.0)
        let emitter = ChatTranscript.LiveDeltaEmitter(
            writer: writer,
            flushInterval: 0.200,
            clock: { clock.now }
        )

        // Thinking tokens within 200ms without newline stay coalesced
        emitter.pushThinking("Check ")
        clock.advance(0.050)
        emitter.pushThinking("file ")
        clock.advance(0.050)
        emitter.pushThinking("first.")
        XCTAssertEqual(ChatTranscript.readRecords(from: writer.filePath).count, 2) // session + user only

        // Crossing 200ms flushes one coalesced thinking_delta
        clock.advance(0.110)
        emitter.pushThinking(" Now plan")
        var recs = ChatTranscript.readRecords(from: writer.filePath)
        XCTAssertEqual(recs.count, 3)
        guard case .thinkingDelta(let td1) = recs[2] else {
            return XCTFail("Expected thinking_delta, got \(recs[2])")
        }
        XCTAssertEqual(td1.text, "Check file first. Now plan")
        XCTAssertEqual(td1.turnId, userRec.turnId)

        // Newline flushes immediately even at +10ms
        clock.advance(0.010)
        emitter.pushThinking(".\n")
        recs = ChatTranscript.readRecords(from: writer.filePath)
        XCTAssertEqual(recs.count, 4)
        guard case .thinkingDelta(let td2) = recs[3] else {
            return XCTFail("Expected second thinking_delta")
        }
        XCTAssertEqual(td2.itemId, td1.itemId)
        XCTAssertEqual(td2.text, ".\n")

        // First assistant token flushes remaining thinking + final `thinking` record BEFORE assistant_delta!
        clock.advance(0.020)
        emitter.pushThinking("Done.")
        clock.advance(0.010)
        emitter.pushAssistant("Here is ")
        clock.advance(0.050)
        emitter.pushAssistant("line 1.\n") // newline flushes assistant_delta immediately

        recs = ChatTranscript.readRecords(from: writer.filePath)
        XCTAssertEqual(recs.map(\.typeName), [
            "session",
            "user",
            "thinking_delta",
            "thinking_delta",
            "thinking_delta",
            "thinking",
            "assistant_delta",
        ])

        guard case .thinking(let finalThink) = recs[5],
              case .assistantDelta(let ad1) = recs[6] else {
            return XCTFail("Expected thinking followed by assistant_delta")
        }
        XCTAssertEqual(finalThink.itemId, td1.itemId)
        XCTAssertEqual(finalThink.text, "Check file first. Now plan.\nDone.")
        XCTAssertEqual(ad1.text, "Here is line 1.\n")
        XCTAssertNotEqual(ad1.itemId, td1.itemId)

        // Buffer another token, then finishStep -> flushes final delta + writes final `assistant` with same itemId
        clock.advance(0.020)
        emitter.pushAssistant("Line 2.")
        emitter.finishStep()
        writer.writeTurnEnd(
            stopReason: "done",
            usage: .init(promptTokens: 20, completionTokens: 15, totalTokens: 35, contextUsed: 35, contextWindow: 131072)
        )

        let finalRecs = ChatTranscript.readRecords(from: writer.filePath)
        XCTAssertEqual(finalRecs.map(\.typeName), [
            "session",
            "user",
            "thinking_delta",
            "thinking_delta",
            "thinking_delta",
            "thinking",
            "assistant_delta",
            "assistant_delta",
            "assistant",
            "turn_end",
        ])
        guard case .assistant(let finalAsst) = finalRecs[8] else {
            return XCTFail("Expected final assistant record")
        }
        XCTAssertEqual(finalAsst.itemId, ad1.itemId)
        XCTAssertEqual(finalAsst.text, "Here is line 1.\nLine 2.")

        // Replay ignores deltas cleanly and restores the single complete assistant reply
        let loaded = try XCTUnwrap(ChatTranscript.loadSession(from: writer.filePath))
        XCTAssertEqual(loaded.turns.count, 1)
        XCTAssertEqual(loaded.turns[0].assistantText, "Here is line 1.\nLine 2.")
    }

    func testLiveDeltaEmitterStoppedTurnMidReplyWritesPartialFinalBeforeTurnEnd() throws {
        let sessionsDir = tempDir.appendingPathComponent("deltas_stop", isDirectory: true).path
        let writer = ChatTranscript.Writer(sessionId: "delta_stop_1", cwd: "/Users/pv/Notes", sessionsDirectory: sessionsDir)
        writer.writeSessionHeader(
            name: nil,
            cwd: "/Users/pv/Notes",
            workspace: nil,
            workspaceMode: nil,
            model: "gemma-4-e4b",
            displayName: "Gemma 4 E4B",
            edition: "silver",
            thinkingLevel: "off",
            thinkingVisible: false,
            contextWindow: 131072,
            pid: 8888,
            systemPrompt: nil
        )
        writer.writeUser(text: "Long essay")

        let clock = FakeClock(start: 2000.0)
        let emitter = ChatTranscript.LiveDeltaEmitter(writer: writer, flushInterval: 0.200, clock: { clock.now })
        emitter.pushAssistant("Paragraph one.\n")
        clock.advance(0.040)
        emitter.pushAssistant("Half of paragraph")
        // User hits Esc mid-reply!
        emitter.finishStep(finalAssistant: "Paragraph one.\nHalf of paragraph")
        writer.writeTurnEnd(
            stopReason: "stopped",
            usage: .init(promptTokens: 10, completionTokens: 7, totalTokens: 17, contextUsed: 17, contextWindow: 131072)
        )

        let recs = ChatTranscript.readRecords(from: writer.filePath)
        XCTAssertEqual(recs.map(\.typeName), [
            "session",
            "user",
            "assistant_delta",
            "assistant_delta",
            "assistant",
            "turn_end",
        ])
        guard case .assistantDelta(let d1) = recs[2],
              case .assistantDelta(let d2) = recs[3],
              case .assistant(let final) = recs[4],
              case .turnEnd(let end) = recs[5] else {
            return XCTFail("Unexpected record sequence")
        }
        XCTAssertEqual(d1.itemId, final.itemId)
        XCTAssertEqual(d2.itemId, final.itemId)
        XCTAssertEqual(final.text, "Paragraph one.\nHalf of paragraph")
        XCTAssertEqual(end.stopReason, "stopped")
    }

    // MARK: - 10. Inline Image Path Attachments

    func testImagePathsInMessageAttachExistingImagesAndLeaveMissingAsText() throws {
        let imgDir = tempDir.appendingPathComponent("photos", isDirectory: true)
        try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)

        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let shotPNG = imgDir.appendingPathComponent("shot.png")
        let spacedJPG = imgDir.appendingPathComponent("my photo.jpeg")
        let relHEIC = imgDir.appendingPathComponent("capture.heic")
        try pngBytes.write(to: shotPNG)
        try Data([0xFF, 0xD8, 0xFF, 0xE0]).write(to: spacedJPG)
        try Data([0x00, 0x00, 0x00, 0x18]).write(to: relHEIC)

        let missingPath = imgDir.appendingPathComponent("does-not-exist.webp").path
        let escapedSpaced = spacedJPG.path.replacingOccurrences(of: " ", with: "\\ ")
        let msg = "Check (\(shotPNG.path)), \(escapedSpaced), capture.heic. Also ignore \(missingPath) and https://example.com/pic.png!"

        let detected = ChatImageAttachments.extract(from: msg, baseDirectory: imgDir.path)
        XCTAssertEqual(detected.count, 3)
        XCTAssertEqual(detected.map(\.mimeType), ["image/png", "image/jpeg", "image/heic"])
        XCTAssertEqual(detected[0].byteCount, pngBytes.count)

        // Original text stays untouched when written to transcript alongside attachments
        let sessionsDir = tempDir.appendingPathComponent("img_sessions", isDirectory: true).path
        let writer = ChatTranscript.Writer(sessionId: "img_test_1", cwd: imgDir.path, sessionsDirectory: sessionsDir)
        let userRec = writer.writeUser(text: msg, attachments: detected.map(\.transcriptAttachment))
        XCTAssertEqual(userRec.text, msg)
        XCTAssertEqual(userRec.attachments?.count, 3)
        XCTAssertEqual(userRec.attachments?.map(\.kind), ["image", "image", "image"])

        // Multimodal OpenAI wire encoding preserves text and adds base64 image_url parts
        let wire = ServeChatClient.toWireMessages([.user(msg)], latestUserImages: [detected[0]])
        let wireEnc = JSONEncoder()
        wireEnc.outputFormatting = [.withoutEscapingSlashes]
        let encoded = try wireEnc.encode(wire)
        let jsonStr = String(decoding: encoded, as: UTF8.self)
        XCTAssertTrue(jsonStr.contains(#""type":"image_url""#))
        XCTAssertTrue(jsonStr.contains("data:image/png;base64,"))
        XCTAssertTrue(jsonStr.contains("shot.png"))

        // Vision model capability flags
        XCTAssertEqual(LLMCatalog.resolve("gemma-4-e4b")?.supportsVision, true)
        XCTAssertEqual(LLMCatalog.resolve("qwen4-35b-a3b")?.supportsVision, true)
        XCTAssertEqual(LLMCatalog.resolve("inkling-2-mini")?.supportsVision, false)
    }

    func testWorkingLineFormatsTurnTokensReadingPhaseAndNarrowFit() throws {
        let p = Palette(enabled: false)
        XCTAssertEqual(ChatChrome.formatTokenCount(412), "412 tokens")
        XCTAssertEqual(ChatChrome.formatTokenCount(1420), "1.4k tokens")
        XCTAssertEqual(ChatChrome.formatTokenCount(125_000), "125k tokens")

        // Matches Swarm's `([\d.,]+k?)\s*tokens` pattern
        let re = try NSRegularExpression(pattern: #"([\d.,]+k?)\s*tokens"#)

        let readingLine = ChatChrome.formatWorkingLine(
            frame: "⠋",
            detail: "reading",
            elapsedSeconds: 3,
            tokenCount: 0,
            queuedCount: 0,
            maxWidth: 50,
            palette: p
        )
        XCTAssertEqual(readingLine, "── ⠋ Working · reading · 3s ──")
        XCTAssertLessThanOrEqual(readingLine.count, 50)

        let tokenLine = ChatChrome.formatWorkingLine(
            frame: "⠋",
            detail: "Working",
            elapsedSeconds: 12,
            tokenCount: 412,
            queuedCount: 0,
            maxWidth: 50,
            palette: p
        )
        XCTAssertEqual(tokenLine, "── ⠋ Working · 12s · 412 tokens ──")
        XCTAssertLessThanOrEqual(tokenLine.count, 50)
        XCTAssertNotNil(re.firstMatch(in: tokenLine, range: NSRange(tokenLine.startIndex..., in: tokenLine)))

        let kiloLine = ChatChrome.formatWorkingLine(
            frame: "⠙",
            detail: "Working",
            elapsedSeconds: 17,
            tokenCount: 1420,
            queuedCount: 1,
            maxWidth: 50,
            palette: p
        )
        XCTAssertTrue(kiloLine.contains("1.4k tokens"))
        XCTAssertTrue(kiloLine.contains("1 queued"))
        XCTAssertLessThanOrEqual(kiloLine.count, 50)
        XCTAssertNotNil(re.firstMatch(in: kiloLine, range: NSRange(kiloLine.startIndex..., in: kiloLine)))

        let longDetailNarrow = ChatChrome.formatWorkingLine(
            frame: "⠹",
            detail: "Checking every section in the very long document before editing",
            elapsedSeconds: 24,
            tokenCount: 830,
            queuedCount: 0,
            maxWidth: 50,
            palette: p
        )
        XCTAssertLessThanOrEqual(longDetailNarrow.count, 50)
        XCTAssertTrue(longDetailNarrow.contains("830 tokens"))
    }

    func testTurnInputStatePreservesPartialDraftAndQueuesTurnEndSlashCommand() {
        var state = TurnInputState()
        for b in Array("/compact".utf8) {
            _ = state.handleByte(b)
        }
        // Unsubmitted partial text typed right as a turn ends is still in draft
        XCTAssertEqual(state.draft, "/compact")

        // Pressing Enter submits it as a queued command so ChatREPL drains it after finish()
        XCTAssertEqual(state.handleByte(0x0D), .queued("/compact"))
        XCTAssertEqual(state.draft, "")
    }
}

private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval
    init(start: TimeInterval) { self.current = start }
    var now: TimeInterval { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
}

// MARK: - Test Helpers

private final class AnswerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ToolApprovalOutcome?]
    init(_ items: [ToolApprovalOutcome?]) { self.items = items }
    func next() -> ToolApprovalOutcome? {
        lock.withLock {
            guard !items.isEmpty else { return nil }
            return items.removeFirst()
        }
    }
}

private final class StringCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buf = ""
    func append(_ s: String) { lock.withLock { buf += s } }
    var value: String { lock.withLock { buf } }
}

#if !os(Windows)
private final class LoopbackMockServe: @unchecked Sendable {
    let port: UInt16
    var baseURL: String { "http://127.0.0.1:\(port)" }
    private let serverFD: Int32
    private let lock = NSLock()
    private var stopped = false

    init() throws {
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { throw NSError(domain: "mock", code: 1) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw NSError(domain: "mock", code: 2)
        }

        var sin = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        self.port = UInt16(bigEndian: sin.sin_port)
        self.serverFD = fd

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        lock.withLock { stopped = true }
        shutdown(serverFD, Int32(SHUT_RDWR))
        close(serverFD)
    }

    private func isStopped() -> Bool {
        lock.withLock { stopped }
    }

    private func acceptLoop() {
        while !isStopped() {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(serverFD, sa, &clientLen)
                }
            }
            if cfd < 0 { break }
            handle(clientFD: cfd)
            close(cfd)
        }
    }

    private func handle(clientFD: Int32) {
        let req = readMockRequest(from: clientFD)
        if req.hasPrefix("GET /health ") {
            let body = #"{"status":"ok","model":"qwen4-35b-a3b","edition":"silver","backend":"Metal","context_window":65536}"#
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nX-Desert-Ant-Server: 1\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            _ = resp.withCString { write(clientFD, $0, strlen($0)) }
        } else if req.hasPrefix("POST /v1/chat/completions ") {
            let sse = [
                #"data: {"choices":[{"delta":{"reasoning_content":"Checking notes"}}]}"#,
                #"data: {"choices":[{"delta":{"content":"Hello from shared server."}}]}"#,
                #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_mock_1","type":"function","function":{"name":"workspace_read_file","arguments":"{\"path\":\"notes.md\"}"}}]}}]}"#,
                #"data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":42,"completion_tokens":11,"total_tokens":53},"timings":{"tok_per_sec":88.5,"prompt_tok_per_sec":900.0,"ttft_ms":45.0,"dirty_memory_bytes":1000}}"#,
                "data: [DONE]",
                "",
            ].joined(separator: "\n\n")
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nX-Desert-Ant-Server: 1\r\nConnection: close\r\n\r\n\(sse)"
            _ = resp.withCString { write(clientFD, $0, strlen($0)) }
        }
    }
}
#endif
