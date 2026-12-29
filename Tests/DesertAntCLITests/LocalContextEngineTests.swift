import Foundation
import LLM
import XCTest
@testable import DesertAntCLI

final class LocalContextEngineTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dal-context-engine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testArtifactStoreDeduplicatesPersistsAndSearches() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ContextArtifactStore(sessionId: "sess123", sessionsDirectory: dir.path)
        let body = (1...250).map { "line \($0): payload value=\($0 * 7)" }.joined(separator: "\n")

        let e1 = store.store(tool: "workspace_read_file", label: "README.md", content: body)
        let e2 = store.store(tool: "workspace_read_file", label: "README.md", content: body)
        XCTAssertEqual(e1.id, "a001")
        XCTAssertEqual(e2.id, e1.id, "Identical content must deduplicate to the same artifact ID")
        XCTAssertEqual(store.count, 1)

        // Reloading the store (as on --resume) must recover the persisted index.
        let reloaded = ContextArtifactStore(sessionId: "sess123", sessionsDirectory: dir.path)
        XCTAssertEqual(reloaded.count, 1)
        XCTAssertEqual(reloaded.entry(for: "a001")?.label, "README.md")

        // Line-numbered slicing.
        let slice = try XCTUnwrap(reloaded.read(id: "a001", offset: 10, limit: 5))
        XCTAssertEqual(slice.offset, 10)
        XCTAssertEqual(slice.returnedLines, 5)
        XCTAssertTrue(slice.hasMore)
        XCTAssertTrue(slice.content.contains("10: line 10: payload value=70"))

        // Query search with surrounding context.
        let hit = try XCTUnwrap(reloaded.read(id: "a001", query: "value=1400"))
        XCTAssertTrue(hit.content.contains("200: line 200: payload value=1400"))

        // Reject path traversal IDs.
        XCTAssertFalse(ContextArtifactStore.isValidArtifactID("../etc/passwd"))
        XCTAssertNil(reloaded.read(id: "../a001"))

        // Tool execution via context_expand.
        let call = ParsedToolCall(id: "c1", name: ContextArtifactStore.toolName, arguments: .object([
            "id": .string("a001"),
            "query": .string("value=1400"),
        ]))
        let exec = reloaded.execute(call)
        XCTAssertFalse(exec.isError)
        XCTAssertTrue(exec.jsonPayload.contains("value=1400"))
    }

    func testSweetSpotScalesByModelTier() {
        let small = LocalContextEngine.SweetSpot.forModel(modelID: "gemma-4-e2b", contextWindow: 65_536, useHarness: false)
        let medium = LocalContextEngine.SweetSpot.forModel(modelID: "qwen-3.5-35b", contextWindow: 65_536, useHarness: false)
        let large = LocalContextEngine.SweetSpot.forModel(modelID: "llama-70b", contextWindow: 131_072, useHarness: false)

        XCTAssertEqual(small.modelTier, "small")
        XCTAssertLessThanOrEqual(small.sweetSpotTokens, 12_288)
        XCTAssertTrue(small.prefersDeterministicRollup)

        XCTAssertEqual(medium.modelTier, "medium")
        XCTAssertLessThanOrEqual(medium.sweetSpotTokens, 128_000)
        XCTAssertGreaterThan(medium.sweetSpotTokens, small.sweetSpotTokens)
        XCTAssertTrue(medium.prefersDeterministicRollup)

        XCTAssertEqual(large.modelTier, "large")
        XCTAssertGreaterThan(large.sweetSpotTokens, medium.sweetSpotTokens)
        XCTAssertFalse(large.prefersDeterministicRollup)
    }

    func testDeterministicFastCompactionPreservesTier0AndArchivesOutputsInMilliseconds() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ContextArtifactStore(sessionId: "fast01", sessionsDirectory: dir.path)
        let sysMsg = LLMMessage.system("You are a helpful coding assistant. Pinned Tier-0 rules.")
        var msgs: [LLMMessage] = [sysMsg]

        let bigFileDump = (1...300).map { "line \($0): swift func helper_\($0)() { return \($0) }" }.joined(separator: "\n")
        for turn in 1...6 {
            msgs.append(.user("Inspect module \(turn) and summarize its key function."))
            msgs.append(.assistant("<tool_call>\n{\"id\":\"tc\(turn)\",\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"Sources/Mod\(turn).swift\"}}\n</tool_call>"))
            msgs.append(.user("<tool_response name=\"workspace_read_file\" id=\"tc\(turn)\">\n\(bigFileDump)\n</tool_response>"))
            msgs.append(.assistant("Module \(turn) defines helper functions 1..300."))
        }
        msgs.append(.user("Now add unit tests for Mod6.swift."))

        let outcome = LocalContextEngine.compactDeterministic(
            messages: &msgs,
            modelID: "gemma-4-e4b",
            contextWindow: 16_384,
            mode: .fast,
            artifactStore: store,
            force: true
        )

        XCTAssertTrue(outcome.didCompact)
        XCTAssertEqual(outcome.stage, .ledger)
        XCTAssertLessThan(outcome.tokensAfter, outcome.tokensBefore)
        XCTAssertGreaterThan(outcome.tokensSaved, 1000)
        XCTAssertLessThan(outcome.elapsedMs, 500.0, "Deterministic compaction must run in milliseconds with zero LLM calls")

        // Tier 0 system prompt must stay verbatim at index 0 for KV prefix reuse.
        XCTAssertEqual(msgs.first, sysMsg)

        // Ledger must capture read files and active request.
        let ledger = try XCTUnwrap(outcome.ledger)
        XCTAssertTrue(ledger.filesRead.contains("Sources/Mod1.swift"))
        XCTAssertEqual(ledger.activeRequest, "Now add unit tests for Mod6.swift.")
        XCTAssertGreaterThan(store.count, 0, "Folded tool outputs must be archived into ContextArtifactStore")
        XCTAssertTrue((outcome.summaryMarkdown ?? "").contains("<context-ledger>"))
        XCTAssertTrue((outcome.summaryMarkdown ?? "").contains("context_expand"))
    }

    func testStatelessHTTPCompactAndArtifactEndpoints() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let bigLog = (1...200).map { "log line \($0): build step ok" }.joined(separator: "\n")
        let payload: [String: Any] = [
            "model": "gemma-4-e2b",
            "context_window": 16_384,
            "mode": "fast",
            "session_id": "http01",
            "force": true,
            "messages": [
                ["role": "system", "content": "Pinned system instructions."],
                ["role": "user", "content": "Run the build"],
                ["role": "assistant", "content": "<tool_call>\n{\"id\":\"c1\",\"name\":\"workspace_run\",\"arguments\":{\"command\":\"swift test\"}}\n</tool_call>"],
                ["role": "user", "content": "<tool_response name=\"workspace_run\" id=\"c1\">\n\(bigLog)\n</tool_response>"],
                ["role": "assistant", "content": "Build succeeded across 200 lines."],
                ["role": "user", "content": "Check git status next"],
                ["role": "assistant", "content": "Working tree is clean."],
                ["role": "user", "content": "Now update README.md"],
            ],
        ]
        let reqBody = try JSONSerialization.data(withJSONObject: payload)
        let compactRes = ServeContextAPI.handleStatelessCompact(
            body: reqBody,
            defaultModelID: "gemma-4-e2b",
            defaultContextWindow: 16_384,
            sessionsDirectory: dir.path
        )
        XCTAssertEqual(compactRes.statusCode, 200)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: compactRes.body) as? [String: Any])
        XCTAssertEqual(json["did_compact"] as? Bool, true)
        XCTAssertEqual(json["stage"] as? String, "ledger")
        let saved = json["tokens_saved"] as? Int ?? 0
        XCTAssertGreaterThan(saved, 500)

        // List & read artifacts over the HTTP API handler.
        let listRes = ServeContextAPI.handleListArtifacts(sessionID: "http01", sessionsDirectory: dir.path)
        XCTAssertEqual(listRes.statusCode, 200)
        let listJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: listRes.body) as? [String: Any])
        XCTAssertGreaterThanOrEqual(listJSON["count"] as? Int ?? 0, 1)

        let readRes = ServeContextAPI.handleReadArtifact(
            sessionID: "http01",
            artifactID: "a001",
            offset: 1,
            limit: 10,
            query: nil,
            sessionsDirectory: dir.path
        )
        XCTAssertEqual(readRes.statusCode, 200)
        let readJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: readRes.body) as? [String: Any])
        XCTAssertTrue((readJSON["content"] as? String ?? "").contains("log line 1"))
    }

    func testTurnCancellationBoxCancelsRegisteredAndFutureTasks() {
        let box = TurnCancellationBox()
        var cancelledCount = 0
        box.register { cancelledCount += 1 }
        box.cancel()
        XCTAssertEqual(cancelledCount, 1)
        XCTAssertTrue(box.isCancelled)

        // Registering after cancel fires immediately (no race between Esc and task spawn).
        box.register { cancelledCount += 1 }
        XCTAssertEqual(cancelledCount, 2)
    }

    func testSingleHugeToolTurnCompactsAndPreservesMultiBlockToolAttributes() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ContextArtifactStore(sessionId: "singleturn01", sessionsDirectory: dir.path)
        let sysMsg = LLMMessage.system("Pinned Tier-0 rules.")
        let bigA = (1...120).map { "alpha line \($0): payload_a=\($0)" }.joined(separator: "\n")
        let bigB = (1...120).map { "beta line \($0): payload_b=\($0)" }.joined(separator: "\n")
        let smallTail = "{\"ok\":true,\"note\":\"latest\"}"

        var msgs: [LLMMessage] = [
            sysMsg,
            .user("Audit all files in this single long tool turn."),
            .assistant("<tool_call>\n{\"id\":\"c1\",\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"A.swift\"}}\n</tool_call>\n<tool_call>\n{\"id\":\"c2\",\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"B.swift\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_read_file\" id=\"c1\">\n\(bigA)\n</tool_response>\n<tool_response name=\"workspace_read_file\" id=\"c2\">\n\(bigB)\n</tool_response>"),
            .assistant("<tool_call>\n{\"id\":\"c3\",\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"C.swift\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_read_file\" id=\"c3\">\n\(bigA)\n</tool_response>"),
            .assistant("<tool_call>\n{\"id\":\"c4\",\"name\":\"workspace_list_files\",\"arguments\":{}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_list_files\" id=\"c4\">\n\(smallTail)\n</tool_response>"),
        ]

        // Stage 1 micro-only first: multi-block message must preserve both name/id attributes!
        var microMsgs = msgs
        let microOutcome = LocalContextEngine.compactDeterministic(
            messages: &microMsgs,
            modelID: "gemma-4-e2b",
            contextWindow: 16_384,
            mode: .micro,
            artifactStore: store,
            force: true
        )
        XCTAssertTrue(microOutcome.didCompact)
        XCTAssertTrue(microMsgs[3].content.contains("<tool_response name=\"workspace_read_file\" id=\"c1\">"))
        XCTAssertTrue(microMsgs[3].content.contains("<tool_response name=\"workspace_read_file\" id=\"c2\">"))
        XCTAssertTrue(microMsgs[3].content.contains("[artifact:"))

        // Stage 2 ledger on single huge tool turn must cut cleanly on an `.assistant` boundary.
        let outcome = LocalContextEngine.compactDeterministic(
            messages: &msgs,
            modelID: "gemma-4-e2b",
            contextWindow: 16_384,
            mode: .fast,
            artifactStore: store,
            force: true
        )
        XCTAssertTrue(outcome.didCompact)
        XCTAssertEqual(outcome.stage, .ledger)
        XCTAssertEqual(msgs.first, sysMsg)
        let keptStart = try XCTUnwrap(outcome.keptStartIndex)
        XCTAssertEqual(keptStart, 2, "When kept slice starts with .assistant, prefix is [system, ledger] with no synthetic ack")
        XCTAssertEqual(msgs[keptStart].role, .assistant)
        XCTAssertTrue(msgs.last?.content.contains("workspace_list_files") == true)
    }

    func testRepeatedDeterministicCompactionsCarryForwardPriorLedgerHistory() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ContextArtifactStore(sessionId: "repeat01", sessionsDirectory: dir.path)
        let sysMsg = LLMMessage.system("Pinned Tier-0 rules.")
        let filler = String(repeating: "context data word ", count: 250)

        var msgs: [LLMMessage] = [
            sysMsg,
            .user("First task: inspect Auth.swift"),
            .assistant("<tool_call>\n{\"id\":\"t1\",\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"Auth.swift\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_read_file\" id=\"t1\">\n\(filler)\n</tool_response>"),
            .assistant("Auth.swift validates JWT tokens."),
            .user("Second task: run swift test"),
            .assistant("<tool_call>\n{\"id\":\"t2\",\"name\":\"workspace_run\",\"arguments\":{\"command\":\"swift test\"}}\n</tool_call>"),
            .user("<tool_response name=\"workspace_run\" id=\"t2\">\n{\"exit_code\":0}\n</tool_response>"),
            .assistant("All tests passed."),
            .user("Third task: polish README.md"),
        ]

        let first = LocalContextEngine.compactDeterministic(
            messages: &msgs,
            modelID: "gemma-4-e2b",
            contextWindow: 16_384,
            mode: .fast,
            artifactStore: store,
            force: true
        )
        XCTAssertEqual(first.stage, .ledger)
        let firstSummary = try XCTUnwrap(first.summaryMarkdown)
        XCTAssertTrue(firstSummary.contains("Auth.swift"))

        // Append more turns and compact a second time.
        msgs.append(.assistant("Polished README.md."))
        msgs.append(.user("Fourth task: inspect Metrics.swift"))
        msgs.append(.assistant("<tool_call>\n{\"id\":\"t3\",\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"Metrics.swift\"}}\n</tool_call>"))
        msgs.append(.user("<tool_response name=\"workspace_read_file\" id=\"t3\">\n\(filler)\n</tool_response>"))
        msgs.append(.assistant("Metrics.swift emits Prometheus gauges."))
        msgs.append(.user("Fifth task: summarize everything"))

        let second = LocalContextEngine.compactDeterministic(
            messages: &msgs,
            modelID: "gemma-4-e2b",
            contextWindow: 16_384,
            mode: .fast,
            previousSummary: firstSummary,
            previousReadFiles: first.ledger?.filesRead ?? [],
            previousModifiedFiles: first.ledger?.filesModified ?? [],
            artifactStore: store,
            force: true
        )
        XCTAssertEqual(second.stage, .ledger)
        let secondLedger = try XCTUnwrap(second.ledger)
        XCTAssertTrue(secondLedger.filesRead.contains("Auth.swift"), "Prior read files must survive repeated ledger compaction")
        XCTAssertTrue(secondLedger.earlierTurns.contains { $0.user.contains("First task") }, "Prior earlier turns must carry forward")
        XCTAssertFalse(
            secondLedger.earlierTurns.contains { $0.assistant.contains("Context ledger loaded") },
            "Synthetic ledger ack must never leak into Earlier Turns"
        )
        let secondSummary = try XCTUnwrap(second.summaryMarkdown)
        XCTAssertFalse(secondSummary.contains("## Prior Context"), "Prior ledger must be merged structurally, not nested")
    }

    func testStatelessCompactRejectsOversizedBody() {
        let oversized = Data(repeating: 0x20, count: ServeContextAPI.maxCompactRequestBytes + 1)
        let res = ServeContextAPI.handleStatelessCompact(
            body: oversized,
            defaultModelID: "gemma-4-e2b",
            defaultContextWindow: 16_384
        )
        XCTAssertEqual(res.statusCode, 413)
    }

    func testTerminalUXFormattingGaugeRelativeTimeAndWrappedApprovalChoices() {
        let plain = Palette(enabled: false)
        let breakdown = LocalContextEngine.ContextBreakdown(
            model: "gemma-4-e4b",
            modelTier: "small",
            contextWindow: 32_768,
            sweetSpotTokens: 12_288,
            systemTokens: 420,
            toolsTokens: 1_100,
            ledgerTokens: 0,
            turnsTokens: 1_800,
            toolPayloadsTokens: 880,
            totalTokens: 4_200,
            pressurePercent: 12.8,
            sweetSpotPercent: 34.2,
            kvCachedTokens: 3_100,
            kvHitRate: 0.738,
            artifactCount: 2,
            artifactBytes: 14_540,
            lastStage: .ledger,
            lastSavedTokens: 3_400,
            lastCompactionMs: 2.0
        )
        let lines = LocalContextEngine.renderTerminalBreakdown(
            breakdown,
            maxContextWindow: 131_072,
            modeLabel: "auto",
            contextNote: nil,
            palette: plain
        )
        XCTAssertTrue(lines.contains { $0.contains("█") && $0.contains("compact at 12K") })
        XCTAssertTrue(lines.contains { $0.contains("KV reuse 74%") })

        let now = Date(timeIntervalSince1970: 1_766_500_000)
        XCTAssertEqual(Sessions.relativeTime(from: now.addingTimeInterval(-10), now: now), "just now")
        XCTAssertEqual(Sessions.relativeTime(from: now.addingTimeInterval(-300), now: now), "5m ago")
        XCTAssertEqual(Sessions.relativeTime(from: now.addingTimeInterval(-7200), now: now), "2h ago")
        XCTAssertEqual(Sessions.relativeTime(from: now.addingTimeInterval(-90_000), now: now), "yesterday")

        let edit = ToolAction(kind: .write, tool: "workspace_edit_file", summary: "Edit README.md", scope: "README.md")
        let choices = TerminalApprovalPrompt.choices(for: edit, canExpand: true, allowProject: true, allowAutoEdit: true)
        let wrapped = TerminalApprovalPrompt.formatStyledChoiceLines(choices, maxWidth: 48, palette: plain)
        XCTAssertGreaterThanOrEqual(wrapped.count, 2, "Narrow terminals must wrap cleanly between choices without breaking labels")
        for line in wrapped {
            XCTAssertLessThanOrEqual(line.count, 44)
        }
    }
}
