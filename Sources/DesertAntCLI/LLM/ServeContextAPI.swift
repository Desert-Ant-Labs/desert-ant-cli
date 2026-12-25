import Foundation
import LLM

/// HTTP API handlers for the Local Context Engine in `da serve`.
///
/// Endpoints:
/// - `GET  /v1/context`: active server context window, model tier, sweet-spot budget, and KV prefix cache stats.
/// - `POST /v1/context/compact`: stateless 3-tier context compaction for external harnesses and local apps.
/// - `GET  /v1/sessions/:id/context`: live breakdown, deterministic working-set ledger, and archived artifacts for a saved session.
/// - `POST /v1/sessions/:id/context/compact`: compact a saved session on disk (Stage 1+2 fast or Stage 3 semantic) with lock safety.
/// - `GET  /v1/sessions/:id/context/artifacts` and `GET /v1/sessions/:id/context/artifacts/:artifactId`: list or expand/search offloaded tool outputs.
/// - `GET  /v1/context/artifacts` and `GET /v1/context/artifacts/:artifactId`: query-param (`?session_id=...`) aliases.
enum ServeContextAPI {
    struct ServerContextSnapshot: Encodable, Sendable {
        let model: String
        let display_name: String
        let model_tier: String
        let context_window: Int
        let max_context_window: Int?
        let context_mode: String
        let context_note: String?
        let sweet_spot_tokens: Int
        let keep_recent_tokens: Int
        let offload_threshold_bytes: Int
        let prefers_deterministic_rollup: Bool
        let kv_cached_tokens: Int
        let kv_prefix_tokens: Int
        let kv_hit_rate: Double
    }

    struct WireMessage: Codable, Equatable, Sendable {
        let role: String
        let content: String

        func toLLMMessage() -> LLMMessage {
            switch role.lowercased() {
            case "system", "developer": return .system(content)
            case "assistant": return .assistant(content)
            case "tool":
                let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("<tool_response") {
                    return .user(content)
                }
                return .user("<tool_response>\n\(ToolBlock.contained(content))\n</tool_response>")
            default: return .user(content)
            }
        }

        static func from(_ msg: LLMMessage) -> WireMessage {
            let roleStr: String
            switch msg.role {
            case .system: roleStr = "system"
            case .user: roleStr = "user"
            case .assistant: roleStr = "assistant"
            }
            return WireMessage(role: roleStr, content: msg.content)
        }
    }

    struct CompactRequest: Decodable, Sendable {
        let messages: [WireMessage]?
        let model: String?
        let context_window: Int?
        let mode: String?
        let session_id: String?
        let previous_summary: String?
        let focus: String?
        let force: Bool?
    }

    struct CompactResponse: Encodable, Sendable {
        let stage: String
        let did_compact: Bool
        let tokens_before: Int
        let tokens_after: Int
        let tokens_saved: Int
        let folded_tool_results: Int
        let folded_turns: Int
        let elapsed_ms: Double
        let messages: [WireMessage]
        let ledger: LocalContextEngine.ContextLedger?
        let summary: String?
        let artifacts: [ContextArtifactStore.Entry]
    }

    struct SessionContextResponse: Encodable, Sendable {
        let session_id: String
        let title: String
        let folder: String?
        let turns: Int
        let breakdown: LocalContextEngine.ContextBreakdown
        let ledger: LocalContextEngine.ContextLedger
        let artifacts: [ContextArtifactStore.Entry]
    }

    struct ArtifactsListResponse: Encodable, Sendable {
        let session_id: String
        let count: Int
        let total_bytes: Int
        let artifacts: [ContextArtifactStore.Entry]
    }

    struct HTTPResult: Sendable {
        let status: String
        let statusCode: Int
        let body: Data
        let detail: String
    }

    static func handleServerContextInfo(engine: ServeEngine) -> HTTPResult {
        let stats = engine.contextEngineStats()
        let spot = LocalContextEngine.SweetSpot.forModel(
            modelID: stats.modelID,
            contextWindow: stats.contextWindow
        )
        let hitRate: Double = stats.kvPrefixTokens > 0
            ? min(1.0, Double(max(0, stats.kvCachedTokens)) / Double(stats.kvPrefixTokens))
            : 0.0
        let payload = ServerContextSnapshot(
            model: stats.modelID,
            display_name: stats.displayName,
            model_tier: spot.modelTier,
            context_window: stats.contextWindow,
            max_context_window: stats.maxContextWindow,
            context_mode: stats.contextMode,
            context_note: stats.contextNote,
            sweet_spot_tokens: spot.sweetSpotTokens,
            keep_recent_tokens: spot.keepRecentTokens,
            offload_threshold_bytes: spot.offloadThresholdBytes,
            prefers_deterministic_rollup: spot.prefersDeterministicRollup,
            kv_cached_tokens: stats.kvCachedTokens,
            kv_prefix_tokens: stats.kvPrefixTokens,
            kv_hit_rate: (hitRate * 1000.0).rounded() / 1000.0
        )
        return HTTPResult(
            status: "200 OK",
            statusCode: 200,
            body: OpenAIFormat.encodeJSON(payload),
            detail: "\(stats.modelID) \(stats.contextWindow) ctx"
        )
    }

    /// Hard cap on `POST /v1/context/compact` request bodies so callers cannot exhaust RAM or disk.
    static let maxCompactRequestBytes = 4 * 1024 * 1024

    /// Stateless compaction endpoint (`POST /v1/context/compact`).
    static func handleStatelessCompact(
        body: Data,
        defaultModelID: String,
        defaultContextWindow: Int,
        sessionsDirectory: String = ChatTranscript.defaultSessionsDirectory(),
        semanticSummarizer: ((_ sumMessages: [LLMMessage], _ maxTokens: Int) throws -> String)? = nil
    ) -> HTTPResult {
        guard body.count <= maxCompactRequestBytes else {
            return HTTPResult(
                status: "413 Payload Too Large",
                statusCode: 413,
                body: OpenAIFormat.encodeError(
                    message: "Request body exceeds the 4MB limit for /v1/context/compact.",
                    type: "invalid_request_error"
                ),
                detail: "compact payload too large"
            )
        }
        guard let req = try? JSONDecoder().decode(CompactRequest.self, from: body),
              let wireMsgs = req.messages, !wireMsgs.isEmpty else {
            return HTTPResult(
                status: "400 Bad Request",
                statusCode: 400,
                body: OpenAIFormat.encodeError(
                    message: "Request body must be JSON with a non-empty \"messages\" array.",
                    type: "invalid_request_error"
                ),
                detail: "invalid compact payload"
            )
        }

        let modelID = req.model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? req.model!.trimmingCharacters(in: .whitespacesAndNewlines)
            : defaultModelID
        let ctxWin = max(4096, req.context_window ?? defaultContextWindow)
        let mode = LocalContextEngine.CompactMode.parse(req.mode ?? "fast")
        let force = req.force ?? (mode != .auto)

        var sessionLock: ChatSessionLock.Handle? = nil
        defer { sessionLock?.release() }

        let artifactStore: ContextArtifactStore?
        if let rawSid = req.session_id, !rawSid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let cleanSid = ChatTranscript.sanitizeSessionID(rawSid) else {
                return HTTPResult(
                    status: "400 Bad Request",
                    statusCode: 400,
                    body: OpenAIFormat.encodeError(message: "Invalid session_id.", type: "invalid_request_error"),
                    detail: "invalid session_id"
                )
            }
            if let existing = ChatSessionStore.find(idOrName: cleanSid, directory: sessionsDirectory) {
                switch ChatSessionLock.acquire(sessionId: existing.id, filePath: existing.filePath) {
                case .acquired(let handle):
                    sessionLock = handle
                case .alreadyOpen(let activePid):
                    let pidText = activePid > 0 ? "process \(activePid)" : "another process"
                    return HTTPResult(
                        status: "409 Conflict",
                        statusCode: 409,
                        body: OpenAIFormat.encodeError(
                            message: "Session '\(cleanSid)' is currently open in \(pidText). Run /compact inside that chat or omit session_id.",
                            type: "conflict_error"
                        ),
                        detail: "session locked by pid \(activePid)"
                    )
                }
            }
            artifactStore = ContextArtifactStore(sessionId: cleanSid, sessionsDirectory: sessionsDirectory)
        } else {
            artifactStore = nil
        }

        var llmMsgs = wireMsgs.map { $0.toLLMMessage() }
        let started = Date().timeIntervalSinceReferenceDate

        if mode == .semantic, let summarizer = semanticSummarizer {
            let tokensBefore = ChatCompaction.estimateTokens(for: llmMsgs)
            if let plan = ChatCompaction.prepareMessageCompaction(
                messages: llmMsgs,
                previousSummary: req.previous_summary,
                previousReadFiles: [],
                previousModifiedFiles: [],
                contextWindow: ctxWin,
                knownTokensBefore: tokensBefore
            ) {
                let sumMsgs = ChatCompaction.buildSummarizationMessages(
                    messagesToSummarize: plan.messagesToSummarize,
                    previousSummary: plan.previousSummary,
                    customInstructions: req.focus,
                    contextWindow: ctxWin
                )
                let maxSummaryTokens = min(1536, max(512, ctxWin / 8))
                do {
                    let raw = try summarizer(sumMsgs, maxSummaryTokens)
                    let finalized = ChatCompaction.finalizeSummary(
                        rawModelOutput: raw,
                        previousSummary: plan.previousSummary,
                        fileOps: plan.fileOps
                    )
                    var rebuilt: [LLMMessage] = []
                    if let first = llmMsgs.first, first.role == .system { rebuilt.append(first) }
                    let startsWithAssistant = plan.keptMessages.first?.role == .assistant
                    rebuilt.append(contentsOf: ChatCompaction.makeContextMessages(summary: finalized.summary, followedByAssistant: startsWithAssistant))
                    rebuilt.append(contentsOf: plan.keptMessages)
                    let tokensAfter = ChatCompaction.estimateTokens(for: rebuilt)
                    let elapsedMs = (Date().timeIntervalSinceReferenceDate - started) * 1000.0
                    let ledger = LocalContextEngine.ContextLedger.extract(
                        from: plan.messagesToSummarize,
                        previousSummary: req.previous_summary,
                        artifactEntries: artifactStore?.list() ?? []
                    )
                    let resp = CompactResponse(
                        stage: LocalContextEngine.Stage.semantic.rawValue,
                        did_compact: tokensAfter < tokensBefore,
                        tokens_before: tokensBefore,
                        tokens_after: tokensAfter,
                        tokens_saved: max(0, tokensBefore - tokensAfter),
                        folded_tool_results: 0,
                        folded_turns: max(1, plan.messagesToSummarize.count / 2),
                        elapsed_ms: (elapsedMs * 10.0).rounded() / 10.0,
                        messages: rebuilt.map(WireMessage.from),
                        ledger: ledger,
                        summary: finalized.summary,
                        artifacts: artifactStore?.list() ?? []
                    )
                    return HTTPResult(
                        status: "200 OK",
                        statusCode: 200,
                        body: OpenAIFormat.encodeJSON(resp),
                        detail: "semantic \(tokensBefore)->\(tokensAfter)"
                    )
                } catch {
                    // Fall back cleanly to deterministic fast rollup if semantic pass fails.
                }
            }
        }

        let detMode: LocalContextEngine.CompactMode = (mode == .semantic) ? .fast : mode
        let outcome = LocalContextEngine.compactDeterministic(
            messages: &llmMsgs,
            modelID: modelID,
            contextWindow: ctxWin,
            mode: detMode,
            previousSummary: req.previous_summary,
            artifactStore: artifactStore,
            force: force
        )
        let resp = CompactResponse(
            stage: outcome.stage.rawValue,
            did_compact: outcome.didCompact,
            tokens_before: outcome.tokensBefore,
            tokens_after: outcome.tokensAfter,
            tokens_saved: outcome.tokensSaved,
            folded_tool_results: outcome.foldedToolResults,
            folded_turns: outcome.foldedTurns,
            elapsed_ms: (outcome.elapsedMs * 10.0).rounded() / 10.0,
            messages: llmMsgs.map(WireMessage.from),
            ledger: outcome.ledger,
            summary: outcome.summaryMarkdown,
            artifacts: outcome.artifactsCreated
        )
        return HTTPResult(
            status: "200 OK",
            statusCode: 200,
            body: OpenAIFormat.encodeJSON(resp),
            detail: "\(outcome.stage.rawValue) \(outcome.tokensBefore)->\(outcome.tokensAfter)"
        )
    }

    static func handleSessionContext(
        sessionID rawID: String,
        sessionsDirectory: String = ChatTranscript.defaultSessionsDirectory()
    ) -> HTTPResult {
        guard let sessionID = ChatTranscript.sanitizeSessionID(rawID) else {
            return HTTPResult(
                status: "400 Bad Request",
                statusCode: 400,
                body: OpenAIFormat.encodeError(message: "Invalid session id.", type: "invalid_request_error"),
                detail: "invalid session id"
            )
        }
        guard let loaded = ChatSessionStore.find(idOrName: sessionID, directory: sessionsDirectory) else {
            return HTTPResult(
                status: "404 Not Found",
                statusCode: 404,
                body: OpenAIFormat.encodeError(message: "Session '\(sessionID)' not found.", type: "not_found_error"),
                detail: "session not found"
            )
        }

        let store = ContextArtifactStore(sessionId: loaded.id, sessionsDirectory: sessionsDirectory)
        let msgs = reconstructMessages(from: loaded)
        let ctxWin = max(4096, loaded.contextWindow ?? 32_768)
        let breakdown = LocalContextEngine.analyze(
            messages: msgs,
            modelID: loaded.modelID,
            contextWindow: ctxWin,
            artifactStore: store
        )
        let ledger = LocalContextEngine.ContextLedger.extract(
            from: msgs,
            previousSummary: loaded.compactionSummary,
            previousReadFiles: loaded.compactionReadFiles,
            previousModifiedFiles: loaded.compactionModifiedFiles,
            artifactEntries: store.list()
        )
        let resp = SessionContextResponse(
            session_id: loaded.id,
            title: loaded.displayTitle,
            folder: loaded.workspace ?? loaded.cwd,
            turns: loaded.turns.count,
            breakdown: breakdown,
            ledger: ledger,
            artifacts: store.list()
        )
        return HTTPResult(
            status: "200 OK",
            statusCode: 200,
            body: OpenAIFormat.encodeJSON(resp),
            detail: "session \(loaded.id) \(breakdown.totalTokens) tok"
        )
    }

    static func handleSessionCompact(
        sessionID rawID: String,
        body: Data,
        sessionsDirectory: String = ChatTranscript.defaultSessionsDirectory()
    ) -> HTTPResult {
        guard let sessionID = ChatTranscript.sanitizeSessionID(rawID) else {
            return HTTPResult(
                status: "400 Bad Request",
                statusCode: 400,
                body: OpenAIFormat.encodeError(message: "Invalid session id.", type: "invalid_request_error"),
                detail: "invalid session id"
            )
        }
        guard let initialLoaded = ChatSessionStore.find(idOrName: sessionID, directory: sessionsDirectory) else {
            return HTTPResult(
                status: "404 Not Found",
                statusCode: 404,
                body: OpenAIFormat.encodeError(message: "Session '\(sessionID)' not found.", type: "not_found_error"),
                detail: "session not found"
            )
        }
        // Acquire the single-writer session lock across reload, compaction, and transcript append
        // so we never race with an active `da chat` or another compaction request.
        let lockHandle: ChatSessionLock.Handle
        switch ChatSessionLock.acquire(sessionId: initialLoaded.id, filePath: initialLoaded.filePath) {
        case .acquired(let handle):
            lockHandle = handle
        case .alreadyOpen(let activePid):
            let pidText = activePid > 0 ? "process \(activePid)" : "another process"
            return HTTPResult(
                status: "409 Conflict",
                statusCode: 409,
                body: OpenAIFormat.encodeError(
                    message: "Session '\(initialLoaded.id)' is currently open in \(pidText). Run /compact inside that chat instead.",
                    type: "conflict_error"
                ),
                detail: "session locked by pid \(activePid)"
            )
        }
        defer { lockHandle.release() }

        let loaded = ChatTranscript.loadSession(from: initialLoaded.filePath) ?? initialLoaded

        let req = (try? JSONDecoder().decode(CompactRequest.self, from: body))
        let mode = LocalContextEngine.CompactMode.parse(req?.mode ?? "fast")
        let force = req?.force ?? true
        let store = ContextArtifactStore(sessionId: loaded.id, sessionsDirectory: sessionsDirectory)
        var msgs = reconstructMessages(from: loaded)
        let ctxWin = max(4096, req?.context_window ?? loaded.contextWindow ?? 32_768)

        let outcome = LocalContextEngine.compactDeterministic(
            messages: &msgs,
            modelID: loaded.modelID,
            contextWindow: ctxWin,
            mode: mode == .semantic ? .fast : mode,
            previousSummary: loaded.compactionSummary,
            previousReadFiles: loaded.compactionReadFiles,
            previousModifiedFiles: loaded.compactionModifiedFiles,
            artifactStore: store,
            force: force
        )

        if outcome.didCompact, let summary = outcome.summaryMarkdown, !loaded.isLegacyJSON {
            let writer = ChatTranscript.Writer(
                sessionId: loaded.id,
                cwd: loaded.cwd ?? FileManager.default.currentDirectoryPath,
                sessionsDirectory: sessionsDirectory,
                existingFilePath: loaded.filePath,
                acquireLock: false
            )
            let keptTurns = max(0, loaded.turns.count - outcome.foldedTurns)
            writer.writeContextCompaction(
                tokensBefore: outcome.tokensBefore,
                tokensAfter: outcome.tokensAfter,
                droppedMessages: max(1, outcome.foldedTurns * 2),
                contextWindow: ctxWin,
                reason: "manual",
                summary: summary,
                readFiles: outcome.ledger?.filesRead ?? loaded.compactionReadFiles,
                modifiedFiles: outcome.ledger?.filesModified ?? loaded.compactionModifiedFiles,
                keptTurns: keptTurns
            )
        }

        let resp = CompactResponse(
            stage: outcome.stage.rawValue,
            did_compact: outcome.didCompact,
            tokens_before: outcome.tokensBefore,
            tokens_after: outcome.tokensAfter,
            tokens_saved: outcome.tokensSaved,
            folded_tool_results: outcome.foldedToolResults,
            folded_turns: outcome.foldedTurns,
            elapsed_ms: (outcome.elapsedMs * 10.0).rounded() / 10.0,
            messages: msgs.map(WireMessage.from),
            ledger: outcome.ledger,
            summary: outcome.summaryMarkdown,
            artifacts: outcome.artifactsCreated
        )
        return HTTPResult(
            status: "200 OK",
            statusCode: 200,
            body: OpenAIFormat.encodeJSON(resp),
            detail: "session \(loaded.id) \(outcome.stage.rawValue) \(outcome.tokensBefore)->\(outcome.tokensAfter)"
        )
    }

    static func handleListArtifacts(
        sessionID rawID: String?,
        sessionsDirectory: String = ChatTranscript.defaultSessionsDirectory()
    ) -> HTTPResult {
        guard let rawID, let sessionID = ChatTranscript.sanitizeSessionID(rawID) else {
            return HTTPResult(
                status: "400 Bad Request",
                statusCode: 400,
                body: OpenAIFormat.encodeError(message: "Specify a valid session_id.", type: "invalid_request_error"),
                detail: "missing session_id"
            )
        }
        let store = ContextArtifactStore(sessionId: sessionID, sessionsDirectory: sessionsDirectory)
        let items = store.list()
        let resp = ArtifactsListResponse(
            session_id: sessionID,
            count: items.count,
            total_bytes: store.totalBytes,
            artifacts: items
        )
        return HTTPResult(
            status: "200 OK",
            statusCode: 200,
            body: OpenAIFormat.encodeJSON(resp),
            detail: "\(items.count) artifacts"
        )
    }

    static func handleReadArtifact(
        sessionID rawID: String?,
        artifactID: String,
        offset: Int,
        limit: Int,
        query: String?,
        sessionsDirectory: String = ChatTranscript.defaultSessionsDirectory()
    ) -> HTTPResult {
        guard let rawID, let sessionID = ChatTranscript.sanitizeSessionID(rawID) else {
            return HTTPResult(
                status: "400 Bad Request",
                statusCode: 400,
                body: OpenAIFormat.encodeError(message: "Specify a valid session_id.", type: "invalid_request_error"),
                detail: "missing session_id"
            )
        }
        guard ContextArtifactStore.isValidArtifactID(artifactID) else {
            return HTTPResult(
                status: "400 Bad Request",
                statusCode: 400,
                body: OpenAIFormat.encodeError(message: "Invalid artifact id '\(artifactID)'.", type: "invalid_request_error"),
                detail: "invalid artifact id"
            )
        }
        let store = ContextArtifactStore(sessionId: sessionID, sessionsDirectory: sessionsDirectory)
        guard let res = store.read(id: artifactID, offset: offset, limit: limit, query: query) else {
            return HTTPResult(
                status: "404 Not Found",
                statusCode: 404,
                body: OpenAIFormat.encodeError(message: "Artifact '\(artifactID)' not found.", type: "not_found_error"),
                detail: "artifact not found"
            )
        }
        return HTTPResult(
            status: "200 OK",
            statusCode: 200,
            body: OpenAIFormat.encodeJSON(res),
            detail: "\(artifactID) \(res.returnedLines)L"
        )
    }

    private static func reconstructMessages(from loaded: ChatTranscript.LoadedSession) -> [LLMMessage] {
        var msgs: [LLMMessage] = []
        if let sys = loaded.systemPrompt, !sys.isEmpty {
            msgs.append(.system(sys))
        }
        if let summary = loaded.compactionSummary, !summary.isEmpty {
            let startsWithAssistant = loaded.turns.first?.transcriptMessages.first?.role == .assistant
            msgs.append(contentsOf: ChatCompaction.makeContextMessages(summary: summary, followedByAssistant: startsWithAssistant))
        }
        for turn in loaded.turns {
            if !turn.transcriptMessages.isEmpty {
                msgs.append(contentsOf: turn.transcriptMessages)
            } else {
                msgs.append(.user(turn.userText))
                if !turn.assistantText.isEmpty {
                    msgs.append(.assistant(turn.assistantText))
                }
            }
        }
        return msgs
    }
}
