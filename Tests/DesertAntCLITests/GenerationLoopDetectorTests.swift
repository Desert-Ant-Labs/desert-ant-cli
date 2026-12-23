import Foundation
import LLM
import XCTest
@testable import DesertAntCLI

final class GenerationLoopDetectorTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-loop-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    // MARK: - Live Inkling-2-Mini Loop Reproducers

    func testDetectsLiveInklingTurn2SentenceLoopEarlyInThinking() {
        let detector = GenerationLoopDetector()
        let prefix = "The models page shows Audio, Text, Vision, and Open-weight LLMs.\n\n"
        XCTAssertNil(detector.push(channel: .thinking, text: prefix))

        let repeatedSentence = "Actually, maybe \"kom\" is a typo for \"core\"? Or maybe \"kom\" is a typo for \"LLM\"? Hmm.\n\n"
        var streamedChars = 0
        var hit: GenerationLoopDetector.Detection?

        // Stream in small 4-character token-like chunks, matching live decode.
        for _ in 0..<20 {
            var idx = repeatedSentence.startIndex
            while idx < repeatedSentence.endIndex {
                let next = repeatedSentence.index(idx, offsetBy: 4, limitedBy: repeatedSentence.endIndex) ?? repeatedSentence.endIndex
                let chunk = String(repeatedSentence[idx..<next])
                streamedChars += chunk.count
                if let det = detector.push(channel: .thinking, text: chunk) {
                    hit = det
                    break
                }
                idx = next
            }
            if hit != nil { break }
        }

        let det = try? XCTUnwrap(hit)
        XCTAssertNotNil(det)
        XCTAssertEqual(det?.channel, .thinking)
        // Must catch the loop by ~4 repeats (~352-400 chars), not 29,280 chars.
        XCTAssertLessThan(streamedChars, 480)
        XCTAssertTrue(det?.snippet.contains("typo for") == true)
    }

    func testDetectsLiveInklingTurn1TwoParagraphOscillationInThinking() {
        let detector = GenerationLoopDetector()
        let paraA = "Hmm, maybe the user means \"specialist and core models\" - the \"kom\" could be a typo for \"core\". Or maybe \"kom\" refers to \"Kom\" - a new model? Let me check the website's models page for \"kom\" via web_fetch of the models page - I already fetched it and saw no \"kom\".\n\n"
        let paraB = "Actually, wait - maybe \"kom\" refers to \"Kom\" - a new model? Let me check the website's models page for \"kom\" via web_fetch of the models page - I already fetched it and saw no \"kom\".\n\n"
        let cycle = paraA + paraB

        var streamedChars = 0
        var hit: GenerationLoopDetector.Detection?
        for _ in 0..<8 {
            var idx = cycle.startIndex
            while idx < cycle.endIndex {
                let next = cycle.index(idx, offsetBy: 8, limitedBy: cycle.endIndex) ?? cycle.endIndex
                let chunk = String(cycle[idx..<next])
                streamedChars += chunk.count
                if let det = detector.push(channel: .thinking, text: chunk) {
                    hit = det
                    break
                }
                idx = next
            }
            if hit != nil { break }
        }

        XCTAssertNotNil(hit)
        XCTAssertEqual(hit?.channel, .thinking)
        // 3 cycles of ~446 chars = ~1,340 chars (well below 29,775 chars + 32K overflow).
        XCTAssertLessThan(streamedChars, 1700)
    }

    func testDetectsDriftingNonAdjacentClauseLoopInThinking() {
        let detector = GenerationLoopDetector()
        let anchor = "Let me check the models page again even though I already saw no match there."
        var hit: GenerationLoopDetector.Detection?

        for i in 1...10 {
            let text = "Attempt \(i) considering option \(i * 7). \(anchor) Maybe I should look at file \(i).\n"
            if let det = detector.push(channel: .thinking, text: text) {
                hit = det
                break
            }
        }

        XCTAssertNotNil(hit)
        XCTAssertEqual(hit?.channel, .thinking)
        XCTAssertGreaterThanOrEqual(hit?.repeatCount ?? 0, 6)
    }

    // MARK: - Visible Answer Loops and Token Collapse

    func testDetectsVisibleOutputPhraseAndCollapseLoops() {
        let phraseDetector = GenerationLoopDetector()
        var phraseHit: GenerationLoopDetector.Detection?
        let phrase = "We will check this again shortly.\n"
        for _ in 0..<10 {
            if let det = phraseDetector.push(channel: .answer, text: phrase) {
                phraseHit = det
                break
            }
        }
        XCTAssertEqual(phraseHit?.channel, .answer)

        let collapseDetector = GenerationLoopDetector()
        let collapseHit = collapseDetector.push(channel: .answer, text: String(repeating: "ha ", count: 100))
        XCTAssertEqual(collapseHit?.channel, .answer)
    }

    // MARK: - Zero False Positives on Legitimate Content

    func testSeparateChannelsAllowThinkingToAnswerEcho() {
        let detector = GenerationLoopDetector()
        let text = "The release adds MAP_SHARED weight mapping for Apple Silicon Metal models to prevent VM compressor pauses after each reply."
        XCTAssertNil(detector.push(channel: .thinking, text: text))
        XCTAssertNil(detector.push(channel: .thinking, text: "\n" + text))
        XCTAssertNil(detector.push(channel: .answer, text: text))
        XCTAssertNil(detector.push(channel: .answer, text: "\n" + text))
        XCTAssertFalse(detector.isTriggered)
    }

    func testDoesNotFalseTriggerOnMarkdownTablesJSONSchemaOrCode() {
        let detector = GenerationLoopDetector()

        // 1. Markdown table with 25 distinct rows and horizontal divider.
        var table = "| Model | Speed | Memory |\n|" + String(repeating: "-", count: 40) + "|---|---|\n"
        for i in 1...25 {
            table += "| model-\(i) | \(40 + i).2 tok/s | \(i)GB |\n"
        }
        XCTAssertNil(detector.push(channel: .answer, text: table))

        // 2. JSON Schema with repeated property lines across 12 definitions (not consecutive loops).
        var schema = "{\n"
        for i in 1...12 {
            schema += """
              "record_\(i)": {
                "type": "object",
                "additionalProperties": true,
                "required": ["type", "id", "timestamp", "turnId"],
                "properties": { "name_\(i)": { "type": "string" } }
              },
            """
        }
        schema += "\n}\n}\n}\n}\n}\n"
        XCTAssertNil(detector.push(channel: .answer, text: schema))
        XCTAssertNil(detector.checkNow(channel: .answer))

        // 3. Fenced code block with 4 repeated boilerplate lines does not false-trigger,
        //    while 10 consecutive repeats inside a code block still trigger cleanly.
        let codeBlockOk = "```swift\n" + String(repeating: "    XCTAssertEqual(result.status, expectedStatusCode, file: #file, line: #line)\n", count: 4) + "```\n"
        XCTAssertNil(detector.push(channel: .answer, text: codeBlockOk))
        XCTAssertNil(detector.checkNow(channel: .answer))

        let runawayCodeDetector = GenerationLoopDetector()
        let codeBlockLoop = "```swift\n" + String(repeating: "    XCTAssertEqual(result.status, expectedStatusCode, file: #file, line: #line)\n", count: 10)
        XCTAssertEqual(runawayCodeDetector.push(channel: .answer, text: codeBlockLoop)?.channel, .answer)
    }

    func testHandlesMultibyteUTF8AcrossRollingWindowTruncation() {
        let detector = GenerationLoopDetector(windowBytes: 1024)
        // Push distinct multi-byte UTF-8 paragraphs past the 1KB window boundary, then loop.
        for i in 1...15 {
            let line = "Paragraaf \(i): café résumé naïve 日本語テスト \(i * 13).\n"
            XCTAssertNil(detector.push(channel: .thinking, text: line))
        }
        let loopLine = "Misschien bedoelt de gebruiker café résumé modellen in deze release.\n"
        var hit: GenerationLoopDetector.Detection?
        for _ in 0..<8 {
            if let det = detector.push(channel: .thinking, text: loopLine) {
                hit = det
                break
            }
        }
        XCTAssertNotNil(hit)
        XCTAssertEqual(hit?.channel, .thinking)
    }

    // MARK: - Formatting & SSE Comment Round-Trip

    func testFeedbackCopyAndSSECommentRoundTrip() {
        let thinkDet = GenerationLoopDetector.Detection(
            channel: .thinking,
            snippet: "Actually, maybe \"kom\" is a typo",
            repeatCount: 4,
            periodBytes: 88
        )
        let fb = GenerationLoopDetector.formatUserFeedback(
            thinkDet,
            modelDisplayName: "Inkling-2-Mini",
            compactionRolledBack: true
        )
        XCTAssertTrue(fb.headline.contains("Inkling-2-Mini"))
        XCTAssertTrue(fb.headline.contains("while thinking"))
        XCTAssertTrue(fb.hint.contains("Discarded incomplete context compaction"))
        XCTAssertTrue(fb.hint.contains("/think off"))
        XCTAssertTrue(fb.hint.contains("/retry"))
        XCTAssertFalse(fb.headline.contains("\u{2014}"))
        XCTAssertFalse(fb.headline.contains("\u{2013}"))
        XCTAssertFalse(fb.headline.contains("!"))
        XCTAssertFalse(fb.hint.contains("\u{2014}"))
        XCTAssertFalse(fb.hint.contains("!"))

        let runErr = GenerationLoopDetector.formatRunError(thinkDet, modelDisplayName: "Inkling-2-Mini")
        XCTAssertTrue(runErr.contains("--no-think"))
        XCTAssertFalse(runErr.contains("\u{2014}"))

        let sse = GenerationLoopDetector.encodeSSEComment(thinkDet)
        XCTAssertTrue(sse.hasPrefix(GenerationLoopDetector.sseCommentPrefix))
        let payload = String(sse.dropFirst(GenerationLoopDetector.sseCommentPrefix.count))
        let parsed = GenerationLoopDetector.parseSSEComment(payload)
        XCTAssertEqual(parsed, thinkDet)
    }

    // MARK: - Stale Mid-Turn Compaction Rollback on Transcript Resume

    func testTranscriptLoadDiscardsMidTurnOverflowCompactionFromStoppedTurn() throws {
        let sessionsDir = tempDir.appendingPathComponent("sessions", isDirectory: true).path
        let writer = ChatTranscript.Writer(
            sessionId: "aborted01",
            cwd: "/tmp/marketing",
            sessionsDirectory: sessionsDir
        )
        writer.writeSessionHeader(
            name: "marketing",
            cwd: "/tmp/marketing",
            workspace: "/tmp/marketing",
            workspaceMode: "rw",
            model: "inkling-2-mini",
            displayName: "Inkling-2-Mini",
            edition: "silver",
            thinkingLevel: "on",
            thinkingVisible: false,
            contextWindow: 32768,
            toolsEnabled: true,
            webEnabled: true,
            systemPrompt: nil,
            serverURL: nil
        )

        // Turn 1: typo "kom" -> tool call -> overflow compaction -> stopped by user.
        writer.writeUser(text: "Write 5 LinkedIn messages about specialist and kom models.")
        writer.writeToolCall(callId: "c1", tool: "workspace_search_files", arguments: ToolJSONValue.object(["query": .string("kom")]))
        writer.writeToolResult(callId: "c1", tool: "workspace_search_files", text: "0 matches", payload: "{\"matches\":[]}", isError: false, declined: false, elapsedMs: 10)
        writer.writeContextCompaction(
            tokensBefore: 29000,
            tokensAfter: 10500,
            droppedMessages: 12,
            contextWindow: 32768,
            reason: "overflow",
            summary: "## Active Request\nWrite 5 LinkedIn messages about specialist and kom models.",
            readFiles: ["README.md"],
            modifiedFiles: [],
            keptTurns: 0
        )
        writer.writeTurnEnd(
            stopReason: "stopped",
            usage: ChatTranscript.Usage(promptTokens: 10810, completionTokens: 1, totalTokens: 10811, contextUsed: 10810, contextWindow: 32768)
        )

        // Turn 2: corrected prompt "LLM" completes cleanly.
        writer.writeUser(text: "Write 5 LinkedIn messages about specialist and LLM models.")
        writer.writeAssistant(text: "Here are 5 LinkedIn messages covering our specialist and LLM models.")
        writer.writeTurnEnd(
            stopReason: "done",
            usage: ChatTranscript.Usage(promptTokens: 2000, completionTokens: 400, totalTokens: 2400, contextUsed: 2400, contextWindow: 32768)
        )

        let loaded = try XCTUnwrap(ChatTranscript.loadSession(from: writer.filePath))
        XCTAssertNil(loaded.compactionSummary, "Stale overflow compaction from stopped Turn 1 must not survive")
        XCTAssertEqual(loaded.compactionReadFiles, [String]())
        XCTAssertEqual(loaded.turns.count, 1)
        XCTAssertEqual(loaded.turns.first?.userText, "Write 5 LinkedIn messages about specialist and LLM models.")
    }

    func testTranscriptLoadRestoresPriorValidCompactionWhenLaterTurnAbortsAfterMidTurnCompaction() throws {
        let sessionsDir = tempDir.appendingPathComponent("sessions", isDirectory: true).path
        let writer = ChatTranscript.Writer(
            sessionId: "aborted02",
            cwd: "/tmp/marketing",
            sessionsDirectory: sessionsDir
        )
        writer.writeSessionHeader(
            name: "marketing",
            cwd: "/tmp/marketing",
            workspace: "/tmp/marketing",
            workspaceMode: "rw",
            model: "inkling-2-mini",
            displayName: "Inkling-2-Mini",
            edition: "silver",
            thinkingLevel: "on",
            thinkingVisible: false,
            contextWindow: 32768,
            toolsEnabled: true,
            webEnabled: false,
            systemPrompt: nil,
            serverURL: nil
        )

        // Completed Turn 1 followed by manual compaction between turns.
        writer.writeUser(text: "Summarize SDK 7.1.0 release.")
        writer.writeAssistant(text: "SDK 7.1.0 adds SSD-paged KV cache and session checkpoints.")
        writer.writeTurnEnd(
            stopReason: "done",
            usage: ChatTranscript.Usage(promptTokens: 500, completionTokens: 100, totalTokens: 600, contextUsed: 600, contextWindow: 32768)
        )
        writer.writeContextCompaction(
            tokensBefore: 600,
            tokensAfter: 200,
            droppedMessages: 2,
            contextWindow: 32768,
            reason: "manual",
            summary: "## Earlier Completed Work\n- Summarized SDK 7.1.0 release.",
            readFiles: ["releases/7.1.0.md"],
            modifiedFiles: [],
            keptTurns: 0
        )

        // Turn 2 overflows, compacts mid-turn, and is loop-aborted (`stopped`).
        writer.writeUser(text: "Write about kom models.")
        writer.writeContextCompaction(
            tokensBefore: 30000,
            tokensAfter: 8000,
            droppedMessages: 6,
            contextWindow: 32768,
            reason: "overflow",
            summary: "## Active Request\nWrite about kom models.",
            readFiles: ["releases/7.1.0.md", "README.md"],
            modifiedFiles: [],
            keptTurns: 0
        )
        writer.writeTurnEnd(
            stopReason: "stopped",
            error: "Generation stopped: repetition loop detected while thinking.",
            usage: ChatTranscript.Usage(promptTokens: 8000, completionTokens: 200, totalTokens: 8200, contextUsed: 8200, contextWindow: 32768)
        )

        let loaded = try XCTUnwrap(ChatTranscript.loadSession(from: writer.filePath))
        XCTAssertEqual(loaded.compactionSummary, "## Earlier Completed Work\n- Summarized SDK 7.1.0 release.")
        XCTAssertEqual(loaded.compactionReadFiles, ["releases/7.1.0.md"])
        XCTAssertTrue(loaded.turns.isEmpty)
    }

    func testTranscriptLoadKeepsMidTurnCompactionWhenTurnFinishesCleanly() throws {
        let sessionsDir = tempDir.appendingPathComponent("sessions", isDirectory: true).path
        let writer = ChatTranscript.Writer(
            sessionId: "completed01",
            cwd: "/tmp/marketing",
            sessionsDirectory: sessionsDir
        )
        writer.writeSessionHeader(
            name: "marketing",
            cwd: "/tmp/marketing",
            workspace: "/tmp/marketing",
            workspaceMode: "rw",
            model: "inkling-2-mini",
            displayName: "Inkling-2-Mini",
            edition: "silver",
            thinkingLevel: "on",
            thinkingVisible: false,
            contextWindow: 32768,
            toolsEnabled: true,
            webEnabled: false,
            systemPrompt: nil,
            serverURL: nil
        )

        writer.writeUser(text: "Audit the release docs.")
        writer.writeContextCompaction(
            tokensBefore: 27000,
            tokensAfter: 6000,
            droppedMessages: 8,
            contextWindow: 32768,
            reason: "threshold",
            summary: "## Active Request\nAudit the release docs.",
            readFiles: ["README.md"],
            modifiedFiles: ["docs/release.md"],
            keptTurns: 0
        )
        writer.writeAssistant(text: "Audit complete. Updated docs/release.md.")
        writer.writeTurnEnd(
            stopReason: "done",
            usage: ChatTranscript.Usage(promptTokens: 6200, completionTokens: 80, totalTokens: 6280, contextUsed: 6280, contextWindow: 32768)
        )

        let loaded = try XCTUnwrap(ChatTranscript.loadSession(from: writer.filePath))
        XCTAssertEqual(loaded.compactionSummary, "## Active Request\nAudit the release docs.")
        XCTAssertEqual(loaded.compactionReadFiles, ["README.md"])
        XCTAssertEqual(loaded.compactionModifiedFiles, ["docs/release.md"])
        XCTAssertEqual(loaded.turns.count, 1)
    }

    func testTranscriptLoadDiscardsMidTurnCompactionOnHardCrashEOF() throws {
        let sessionsDir = tempDir.appendingPathComponent("sessions", isDirectory: true).path
        let writer = ChatTranscript.Writer(
            sessionId: "crashed01",
            cwd: "/tmp/marketing",
            sessionsDirectory: sessionsDir
        )
        writer.writeSessionHeader(
            name: "marketing",
            cwd: "/tmp/marketing",
            workspace: "/tmp/marketing",
            workspaceMode: "rw",
            model: "inkling-2-mini",
            displayName: "Inkling-2-Mini",
            edition: "silver",
            thinkingLevel: "on",
            thinkingVisible: false,
            contextWindow: 32768,
            toolsEnabled: true,
            webEnabled: false,
            systemPrompt: nil,
            serverURL: nil
        )

        writer.writeUser(text: "Write about kom models.")
        writer.writeContextCompaction(
            tokensBefore: 29000,
            tokensAfter: 9000,
            droppedMessages: 8,
            contextWindow: 32768,
            reason: "overflow",
            summary: "## Active Request\nWrite about kom models.",
            readFiles: ["README.md"],
            modifiedFiles: [],
            keptTurns: 0
        )
        // Simulate SIGKILL / hard exit with no turn_end and no assistant reply.

        let loaded = try XCTUnwrap(ChatTranscript.loadSession(from: writer.filePath))
        XCTAssertNil(loaded.compactionSummary)
        XCTAssertTrue(loaded.turns.isEmpty)
    }
}
