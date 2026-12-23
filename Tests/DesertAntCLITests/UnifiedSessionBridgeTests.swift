import Foundation
import XCTest
@testable import DesertAntCLI

final class UnifiedSessionBridgeTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-unified-sessions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testCreateAndAppendTurnsReadableByChatSessionStore() throws {
        let dir = tempDir.path
        let req1 = UnifiedSessionBridge.AppendTurnRequest(
            sessionId: nil,
            title: "Drafting intro",
            userText: "Write a 2-sentence opening about local models.",
            assistantText: "Local models run directly on your device. Your drafts stay private.",
            model: "qwen4-26b-a4b",
            displayName: "Qwen 4 26B",
            edition: "Silver",
            contextWindow: 32768,
            systemPrompt: "Be concise.",
            toolsEnabled: true,
            webEnabled: false,
            promptTokens: 40,
            completionTokens: 20
        )

        let first = try UnifiedSessionBridge.appendTurn(
            req1,
            workspace: nil,
            defaultModel: "qwen4-26b-a4b",
            defaultDisplayName: "Qwen 4 26B",
            defaultEdition: "silver",
            defaultContextWindow: 32768,
            directory: dir
        )
        XCTAssertFalse(first.sessionId.isEmpty)
        XCTAssertEqual(first.turnCount, 1)
        XCTAssertEqual(first.title, "Drafting intro")

        let req2 = UnifiedSessionBridge.AppendTurnRequest(
            sessionId: first.sessionId,
            title: nil,
            userText: "Tighten the second sentence.",
            assistantText: "Your drafts stay private on disk.",
            model: "qwen4-26b-a4b",
            displayName: "Qwen 4 26B",
            edition: "silver",
            contextWindow: 32768,
            promptTokens: 60,
            completionTokens: 12
        )
        let second = try UnifiedSessionBridge.appendTurn(
            req2,
            workspace: nil,
            defaultModel: "qwen4-26b-a4b",
            defaultDisplayName: "Qwen 4 26B",
            defaultEdition: "silver",
            defaultContextWindow: 32768,
            directory: dir
        )
        XCTAssertEqual(second.sessionId, first.sessionId)
        XCTAssertEqual(second.turnCount, 2)

        // Must be resumable via ChatSessionStore (CLI `da chat --resume <id>`).
        let cliLoaded = ChatSessionStore.find(idOrName: first.sessionId, directory: dir)
        XCTAssertNotNil(cliLoaded)
        XCTAssertEqual(cliLoaded?.turns.count, 2)
        XCTAssertEqual(cliLoaded?.turns[0].userText, req1.userText)
        XCTAssertEqual(cliLoaded?.turns[1].assistantText, req2.assistantText)

        let list = UnifiedSessionBridge.listSessions(directory: dir)
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].id, first.sessionId)
        XCTAssertEqual(list[0].edition, "silver")
        XCTAssertEqual(list[0].turnCount, 2)

        let detail = UnifiedSessionBridge.loadSession(id: first.sessionId, directory: dir)
        XCTAssertEqual(detail?.turns.count, 2)
        XCTAssertEqual(detail?.systemPrompt, "Be concise.")
        XCTAssertEqual(detail?.nameIsExplicit, true)
    }

    func testResumeCLISessionFromWebChatAndStrictIDMatching() throws {
        let dir = tempDir.path
        let cliID = "cli123456789"
        let writer = ChatTranscript.Writer(sessionId: cliID, cwd: tempDir.path, sessionsDirectory: dir)
        writer.writeSessionHeader(
            name: nil,
            cwd: tempDir.path,
            workspace: tempDir.path,
            workspaceMode: "read-write",
            model: "diffusion-gemma-26b",
            displayName: "Diffusion Gemma 26B",
            edition: "silver",
            thinkingLevel: "auto",
            thinkingVisible: false,
            contextWindow: 32768,
            systemPrompt: nil
        )
        writer.writeUser(text: "Explain paged KV cache.")
        writer.writeAssistant(text: "Paged KV cache stores keys and values in fixed-size blocks.")
        writer.writeTurnEnd(
            stopReason: "stop",
            usage: .init(promptTokens: 10, completionTokens: 15, totalTokens: 25, contextUsed: 25, contextWindow: 32768)
        )

        // Exact ID loads cleanly; partial prefix or traversal must return nil.
        let loaded = UnifiedSessionBridge.loadSession(id: cliID, directory: dir)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.nameIsExplicit, false)
        XCTAssertNil(UnifiedSessionBridge.loadSession(id: "cli123", directory: dir))
        XCTAssertNil(UnifiedSessionBridge.loadSession(id: "../etc/passwd", directory: dir))

        // While the CLI writer is still open and holds the single-writer session lock,
        // Web Chat must refuse to append to the same transcript.
        let appendReq = UnifiedSessionBridge.AppendTurnRequest(
            sessionId: cliID,
            userText: "How big is each block?",
            assistantText: "Each page holds a fixed number of token slots.",
            model: "diffusion-gemma-26b",
            displayName: "Diffusion Gemma 26B",
            edition: "Desert Ant Silver",
            contextWindow: 32768,
            promptTokens: 30,
            completionTokens: 12
        )
        XCTAssertThrowsError(try UnifiedSessionBridge.appendTurn(
            appendReq,
            defaultModel: "diffusion-gemma-26b",
            defaultDisplayName: "Diffusion Gemma 26B",
            defaultEdition: "silver",
            defaultContextWindow: 32768,
            directory: dir
        ))

        // Once the CLI chat closes and releases its lock, Web Chat resumes the exact CLI file.
        writer.releaseLock()
        let res = try UnifiedSessionBridge.appendTurn(
            appendReq,
            defaultModel: "diffusion-gemma-26b",
            defaultDisplayName: "Diffusion Gemma 26B",
            defaultEdition: "silver",
            defaultContextWindow: 32768,
            directory: dir
        )
        XCTAssertEqual(res.sessionId, cliID)
        XCTAssertEqual(res.turnCount, 2)

        // Retry with replaceLastTurn writes a rewind and keeps turn count at 2.
        let retryReq = UnifiedSessionBridge.AppendTurnRequest(
            sessionId: cliID,
            userText: "How big is each block?",
            assistantText: "Each page stores 16 or 32 token slots.",
            model: "diffusion-gemma-26b",
            displayName: "Diffusion Gemma 26B",
            edition: "silver",
            contextWindow: 32768,
            replaceLastTurn: true
        )
        let retried = try UnifiedSessionBridge.appendTurn(
            retryReq,
            defaultModel: "diffusion-gemma-26b",
            defaultDisplayName: "Diffusion Gemma 26B",
            defaultEdition: "silver",
            defaultContextWindow: 32768,
            directory: dir
        )
        XCTAssertEqual(retried.turnCount, 2)

        let detail = UnifiedSessionBridge.loadSession(id: cliID, directory: dir)
        XCTAssertEqual(detail?.turns.count, 2)
        XCTAssertEqual(detail?.turns[1].assistant, "Each page stores 16 or 32 token slots.")
    }

    func testResumingLegacyJSONMigratesAllPriorTurns() throws {
        let dir = tempDir.path
        let legacy = SavedChatSession(
            id: "legacy987654",
            modelID: "qwen4-26b-a4b",
            edition: "silver",
            systemPrompt: "Keep it brief.",
            turns: [
                SavedChatTurn(user: "Turn one question", assistant: "Turn one answer"),
                SavedChatTurn(user: "Turn two question", assistant: "Turn two answer"),
            ],
            updatedAt: Date().timeIntervalSince1970 - 60
        )
        ChatSessionStore.save(legacy, directory: dir)

        let appendReq = UnifiedSessionBridge.AppendTurnRequest(
            sessionId: legacy.id,
            userText: "Turn three question",
            assistantText: "Turn three answer",
            model: "qwen4-26b-a4b",
            displayName: "Qwen 4 26B",
            edition: "silver",
            contextWindow: 32768
        )
        let res = try UnifiedSessionBridge.appendTurn(
            appendReq,
            defaultModel: "qwen4-26b-a4b",
            defaultDisplayName: "Qwen 4 26B",
            defaultEdition: "silver",
            defaultContextWindow: 32768,
            directory: dir
        )
        XCTAssertEqual(res.sessionId, legacy.id)
        XCTAssertEqual(res.turnCount, 3)

        let detail = UnifiedSessionBridge.loadSession(id: legacy.id, directory: dir)
        XCTAssertEqual(detail?.turns.count, 3)
        XCTAssertEqual(detail?.turns[0].user, "Turn one question")
        XCTAssertEqual(detail?.turns[1].assistant, "Turn two answer")
        XCTAssertEqual(detail?.turns[2].assistant, "Turn three answer")
        XCTAssertEqual(detail?.systemPrompt, "Keep it brief.")
    }

    func testExtremeTokenCountsDoNotOverflow() throws {
        let dir = tempDir.path
        let req = UnifiedSessionBridge.AppendTurnRequest(
            userText: "Hi",
            assistantText: "Hello",
            promptTokens: Int.max,
            completionTokens: Int.max
        )
        let res = try UnifiedSessionBridge.appendTurn(
            req,
            defaultModel: "m",
            defaultDisplayName: "M",
            defaultEdition: "silver",
            defaultContextWindow: 8192,
            directory: dir
        )
        XCTAssertEqual(res.turnCount, 1)
    }

    func testRejectsSymlinkEscapeOnRead() throws {
        let outsideDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outsideDir) }

        let outsideWriter = ChatTranscript.Writer(sessionId: "secret123456", cwd: outsideDir.path, sessionsDirectory: outsideDir.path)
        outsideWriter.writeSessionHeader(
            name: "Outside Secret",
            cwd: outsideDir.path,
            workspace: nil,
            workspaceMode: nil,
            model: "m",
            displayName: "M",
            edition: "silver",
            thinkingLevel: "auto",
            thinkingVisible: false,
            contextWindow: 8192,
            systemPrompt: nil
        )
        outsideWriter.writeUser(text: "secret prompt")
        outsideWriter.writeAssistant(text: "secret reply")
        outsideWriter.writeTurnEnd(
            stopReason: "stop",
            usage: .init(promptTokens: 1, completionTokens: 1, totalTokens: 2, contextUsed: 2, contextWindow: 8192)
        )

        let symlinkPath = tempDir.appendingPathComponent("2026-12-23T00-00-00-000Z_secret123456.jsonl").path
        try FileManager.default.createSymbolicLink(atPath: symlinkPath, withDestinationPath: outsideWriter.filePath)

        XCTAssertTrue(UnifiedSessionBridge.listSessions(directory: tempDir.path).isEmpty)
        XCTAssertNil(UnifiedSessionBridge.loadSession(id: "secret123456", directory: tempDir.path))
    }

    func testRejectsInvalidIDsAndEmptyFields() throws {
        let dir = tempDir.path
        let badIDReq = UnifiedSessionBridge.AppendTurnRequest(
            sessionId: "../../escape",
            userText: "hello",
            assistantText: "hi"
        )
        XCTAssertThrowsError(try UnifiedSessionBridge.appendTurn(
            badIDReq,
            defaultModel: "m",
            defaultDisplayName: "M",
            defaultEdition: "silver",
            defaultContextWindow: 8192,
            directory: dir
        ))

        let emptyAssistantReq = UnifiedSessionBridge.AppendTurnRequest(
            userText: "hello",
            assistantText: "   "
        )
        XCTAssertThrowsError(try UnifiedSessionBridge.appendTurn(
            emptyAssistantReq,
            defaultModel: "m",
            defaultDisplayName: "M",
            defaultEdition: "silver",
            defaultContextWindow: 8192,
            directory: dir
        ))
    }

    func testSanitizeSingleLineStripsCSI_OSC_C1_AndBiDi() {
        let raw = "\u{001B}[31mHello\u{001B}[0m\u{001B}]0;evil-title\u{0007}\n\t\u{202E}World\u{0085}!"
        XCTAssertEqual(UnifiedSessionBridge.sanitizeSingleLine(raw, maxChars: 64), "Hello World !")
    }
}
