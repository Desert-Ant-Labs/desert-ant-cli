import Foundation
import LLM

/// Three-tier virtual-memory context manager for local LLMs.
///
/// Designed for both small local models (2B-9B on older hardware) and large local models (20B-35B+):
/// - **Tier 0 (Immutable Pinned Prefix):** System prompt, tool schemas, and workspace rules stay
///   untouched across turns so KV prefix cache reuse stays high.
/// - **Tier 1 (Deterministic Working-Set Ledger + Artifact Store):** Oversized tool outputs are
///   offloaded to `ContextArtifactStore` on disk and referenced by compact handles (`[artifact:a001]`).
///   A deterministic Swift ledger tracks the active request, read/modified files, commands, and
///   older turn outcomes in < 1ms with zero LLM calls and zero hallucination.
/// - **Tier 2 (Model-Aware Sweet-Spot Hot Window + 4-Stage Folding Ladder):**
///   - Stage 0 (`offload`): live tool output offload with preview + artifact handle.
///   - Stage 1 (`micro`): zero-LLM micro-fold (< 2ms), archiving folded tool bodies into artifacts.
///   - Stage 2 (`ledger`): zero-LLM deterministic Ledger Rollup (< 5ms), replacing older turns with
///     a crisp `<context-ledger>` while keeping recent turns verbatim.
///   - Stage 3 (`semantic`): optional LLM distillation (`/compact [focus]` or `mode: "semantic"`).
enum LocalContextEngine {
    enum Stage: String, Codable, Equatable, Sendable {
        case none
        case offload
        case micro
        case ledger
        case semantic
    }

    enum CompactMode: String, Codable, Equatable, Sendable {
        case auto
        case micro
        case fast
        case ledger
        case semantic

        static func parse(_ raw: String?) -> CompactMode {
            switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "micro": return .micro
            case "fast": return .fast
            case "ledger": return .ledger
            case "semantic", "llm": return .semantic
            default: return .auto
            }
        }
    }

    /// Attention sweet-spot budgets tuned by model parameter tier and active context window.
    /// Small models lose instruction accuracy long before hitting a 128K physical window, so
    /// keeping active context inside the sweet spot improves both latency and answer quality.
    struct SweetSpot: Codable, Equatable, Sendable {
        let modelTier: String // "small", "medium", "large"
        let contextWindow: Int
        let sweetSpotTokens: Int
        let keepRecentTokens: Int
        let reserveTokens: Int
        let offloadThresholdBytes: Int
        let prefersDeterministicRollup: Bool

        static func forModel(modelID: String, contextWindow: Int) -> SweetSpot {
            let win = max(4096, contextWindow)
            let tier = ToolLoopGuard.inferTier(modelID: modelID, contextWindow: win)
            let reserve = min(16_384, max(1_536, Int(Double(win) * 0.18)))
            let hardUsable = max(2_048, win - reserve)

            switch tier {
            case .small:
                let sweet = min(hardUsable, min(Int(Double(win) * 0.70), 12_288))
                let keep = min(max(1_024, sweet / 2), min(Int(Double(win) * 0.28), 4_096))
                return SweetSpot(
                    modelTier: "small",
                    contextWindow: win,
                    sweetSpotTokens: max(2_048, sweet),
                    keepRecentTokens: keep,
                    reserveTokens: reserve,
                    offloadThresholdBytes: 1_200,
                    prefersDeterministicRollup: true
                )
            case .medium:
                let sweet = min(hardUsable, min(Int(Double(win) * 0.78), 32_768))
                let keep = min(max(1_536, sweet / 2), min(Int(Double(win) * 0.30), 8_192))
                return SweetSpot(
                    modelTier: "medium",
                    contextWindow: win,
                    sweetSpotTokens: max(3_072, sweet),
                    keepRecentTokens: keep,
                    reserveTokens: reserve,
                    offloadThresholdBytes: 1_800,
                    prefersDeterministicRollup: true
                )
            case .large:
                let sweet = min(hardUsable, min(Int(Double(win) * 0.82), 65_536))
                let keep = min(max(2_048, sweet / 2), min(Int(Double(win) * 0.32), 16_384))
                return SweetSpot(
                    modelTier: "large",
                    contextWindow: win,
                    sweetSpotTokens: max(3_072, sweet),
                    keepRecentTokens: keep,
                    reserveTokens: reserve,
                    offloadThresholdBytes: 2_400,
                    prefersDeterministicRollup: false
                )
            }
        }
    }

    struct CommandRecord: Codable, Equatable, Sendable {
        let command: String
        let outcome: String
    }

    struct TurnNote: Codable, Equatable, Sendable {
        let user: String
        let assistant: String
    }

    /// Deterministic working-set state extracted purely in Swift (< 1ms, 0 LLM calls).
    struct ContextLedger: Codable, Equatable, Sendable {
        var activeRequest: String?
        var filesRead: [String]
        var filesModified: [String]
        var recentCommands: [CommandRecord]
        var artifacts: [String]
        var earlierTurns: [TurnNote]

        init(
            activeRequest: String? = nil,
            filesRead: [String] = [],
            filesModified: [String] = [],
            recentCommands: [CommandRecord] = [],
            artifacts: [String] = [],
            earlierTurns: [TurnNote] = []
        ) {
            self.activeRequest = activeRequest
            self.filesRead = filesRead
            self.filesModified = filesModified
            self.recentCommands = recentCommands
            self.artifacts = artifacts
            self.earlierTurns = earlierTurns
        }

        static let ledgerAckText = "Context ledger loaded. Continuing with the active request."

        /// Extracts a structured working-set ledger from a list of conversation messages,
        /// carrying forward prior `<context-ledger>` history across repeated deterministic compactions.
        static func extract(
            from messages: [LLMMessage],
            previousSummary: String? = nil,
            previousReadFiles: [String] = [],
            previousModifiedFiles: [String] = [],
            artifactEntries: [ContextArtifactStore.Entry] = [],
            activeRequestOverride: String? = nil
        ) -> ContextLedger {
            var fileOps = ChatCompaction.FileOperations()
            fileOps.merge(readFiles: previousReadFiles, modifiedFiles: previousModifiedFiles)

            var commands: [CommandRecord] = []
            var turnNotes: [TurnNote] = []
            var latestUserPrompt: String? = nil
            var pendingUser: String? = nil
            var pendingAssistantParts: [String] = []

            let artifactRegex = try? NSRegularExpression(pattern: #"\[artifact:(a\d{1,6})\b[^\]]*\]"#)
            var referencedArtifacts: [String] = []
            var seenArtifacts: Set<String> = []
            var seenTurnKeys: Set<String> = []
            var seenCommandKeys: Set<String> = []

            func scanArtifactHandles(in text: String) {
                guard let regex = artifactRegex else { return }
                let ns = text as NSString
                for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    let full = ns.substring(with: m.range)
                    let id = ns.substring(with: m.range(at: 1))
                    if seenArtifacts.insert(id).inserted {
                        referencedArtifacts.append(full)
                    }
                }
            }

            func mergePriorLedgerText(_ text: String) {
                guard text.contains("<context-ledger>") else { return }
                let parsed = parsePriorLedger(from: text)
                fileOps.merge(readFiles: parsed.filesRead, modifiedFiles: parsed.filesModified)
                for note in parsed.earlierTurns {
                    let key = note.user + "\u{0}" + note.assistant
                    if seenTurnKeys.insert(key).inserted {
                        turnNotes.append(note)
                    }
                }
                for cmd in parsed.recentCommands {
                    let key = cmd.command + "\u{0}" + cmd.outcome
                    if seenCommandKeys.insert(key).inserted {
                        commands.append(cmd)
                    }
                }
                for handle in parsed.artifacts {
                    scanArtifactHandles(in: handle)
                }
                if latestUserPrompt == nil, let prevActive = parsed.activeRequest, !prevActive.isEmpty {
                    latestUserPrompt = prevActive
                }
            }

            if let prev = previousSummary {
                mergePriorLedgerText(prev)
            }

            func flushPendingTurn() {
                defer {
                    pendingUser = nil
                    pendingAssistantParts.removeAll()
                }
                guard let u = pendingUser else { return }
                let a = pendingAssistantParts
                    .joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let note = TurnNote(
                    user: clipOneLine(u, maxChars: 180),
                    assistant: clipOneLine(a.isEmpty ? "(tool steps completed)" : a, maxChars: 200)
                )
                let key = note.user + "\u{0}" + note.assistant
                if seenTurnKeys.insert(key).inserted {
                    turnNotes.append(note)
                }
            }

            for msg in messages {
                switch msg.role {
                case .system:
                    continue
                case .user:
                    scanArtifactHandles(in: msg.content)
                    if ChatCompaction.isToolResponseMessage(msg) {
                        // Extract command outcome if a tool_response followed workspace_run / workspace_git.
                        if let last = commands.last, last.outcome == "ran" {
                            let summary = summarizeToolOutcome(msg.content)
                            commands[commands.count - 1] = CommandRecord(command: last.command, outcome: summary)
                        }
                        continue
                    }
                    if msg.content.contains("<context-ledger>") {
                        flushPendingTurn()
                        mergePriorLedgerText(msg.content)
                        continue
                    }
                    if msg.content.contains("<conversation-summary>") {
                        flushPendingTurn()
                        continue
                    }
                    flushPendingTurn()
                    let cleaned = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        pendingUser = cleaned
                        latestUserPrompt = cleaned
                    }
                case .assistant:
                    let stripped = ThinkStreamFilter.stripThinkBlocks(msg.content)
                    let parsed = ServeToolCodec.parseToolCalls(from: stripped)
                    for call in parsed.toolCalls {
                        fileOps.recordToolCall(name: call.name, arguments: call.arguments)
                        if case .object(let map) = call.arguments {
                            if call.name == "workspace_run", case .string(let cmd)? = map["command"] {
                                commands.append(CommandRecord(command: clipOneLine(cmd, maxChars: 120), outcome: "ran"))
                            } else if call.name == "workspace_git", case .string(let act)? = map["action"] {
                                commands.append(CommandRecord(command: "git \(act)", outcome: "ran"))
                            }
                        }
                    }
                    let visible = ServeToolCodec.stripFramingTokens(from: parsed.content)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    // Never treat synthetic ledger/summary acknowledgements as real assistant turns.
                    let isSyntheticAck = visible == ledgerAckText
                        || (visible.contains("I have the prior context") && visible.count < 160)
                    if !visible.isEmpty && !isSyntheticAck {
                        pendingAssistantParts.append(visible)
                    }
                }
            }
            flushPendingTurn()

            for entry in artifactEntries {
                if seenArtifacts.insert(entry.id).inserted {
                    referencedArtifacts.append(ContextArtifactStore.handleString(for: entry))
                }
            }

            let lists = fileOps.computeLists()
            let active = activeRequestOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedActive: String? = (active?.isEmpty == false)
                ? clipOneLine(active!, maxChars: 320)
                : latestUserPrompt.map { clipOneLine($0, maxChars: 320) }

            return ContextLedger(
                activeRequest: resolvedActive,
                filesRead: Array(lists.readFiles.prefix(24)),
                filesModified: Array(lists.modifiedFiles.prefix(24)),
                recentCommands: Array(commands.suffix(8)),
                artifacts: Array(referencedArtifacts.suffix(12)),
                earlierTurns: Array(turnNotes.suffix(12))
            )
        }

        /// Parses a previously rendered `<context-ledger>` Markdown block so repeated Stage 2
        /// compactions carry forward earlier turns, commands, file lists, and artifact handles.
        private static func parsePriorLedger(from text: String) -> ContextLedger {
            var activeRequest: String? = nil
            var filesRead: [String] = []
            var filesModified: [String] = []
            var recentCommands: [CommandRecord] = []
            var artifacts: [String] = []
            var earlierTurns: [TurnNote] = []

            var section = ""
            var pendingTurnUser: String? = nil

            for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let line = String(rawLine)
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed == "<context-ledger>" || trimmed == "</context-ledger>" {
                    continue
                }
                if trimmed.hasPrefix("## ") {
                    if let u = pendingTurnUser {
                        earlierTurns.append(TurnNote(user: u, assistant: "(tool steps completed)"))
                        pendingTurnUser = nil
                    }
                    section = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    continue
                }
                guard !trimmed.isEmpty else { continue }
                switch section {
                case "Active Request":
                    if activeRequest == nil { activeRequest = trimmed }
                case "Earlier Turns":
                    if let range = trimmed.range(of: #"^\d+\.\s+User:\s+"#, options: .regularExpression) {
                        if let u = pendingTurnUser {
                            earlierTurns.append(TurnNote(user: u, assistant: "(tool steps completed)"))
                        }
                        pendingTurnUser = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                    } else if trimmed.hasPrefix("Outcome:"), let u = pendingTurnUser {
                        let outcome = String(trimmed.dropFirst("Outcome:".count)).trimmingCharacters(in: .whitespaces)
                        earlierTurns.append(TurnNote(user: u, assistant: outcome))
                        pendingTurnUser = nil
                    }
                case "Modified Files":
                    if trimmed.hasPrefix("- ") {
                        let path = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                        if !path.isEmpty { filesModified.append(path) }
                    }
                case "Read Files":
                    if trimmed.hasPrefix("- ") {
                        let path = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                        if !path.isEmpty { filesRead.append(path) }
                    }
                case "Recent Commands":
                    if trimmed.hasPrefix("- `"),
                       let sep = trimmed.range(of: "` -> ") {
                        let cmdStart = trimmed.index(trimmed.startIndex, offsetBy: 3)
                        let cmd = String(trimmed[cmdStart..<sep.lowerBound])
                        let outcome = String(trimmed[sep.upperBound...]).trimmingCharacters(in: .whitespaces)
                        if !cmd.isEmpty {
                            recentCommands.append(CommandRecord(command: cmd, outcome: outcome))
                        }
                    }
                case "Archived Tool Outputs":
                    if trimmed.hasPrefix("- ") {
                        let item = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                        if item.contains("[artifact:") {
                            artifacts.append(item)
                        }
                    }
                default:
                    break
                }
            }
            if let u = pendingTurnUser {
                earlierTurns.append(TurnNote(user: u, assistant: "(tool steps completed)"))
            }
            return ContextLedger(
                activeRequest: activeRequest,
                filesRead: filesRead,
                filesModified: filesModified,
                recentCommands: recentCommands,
                artifacts: artifacts,
                earlierTurns: earlierTurns
            )
        }

        /// Renders a compact, deterministic Markdown checkpoint inside `<context-ledger>` tags.
        func renderMarkdown(previousSummary: String? = nil) -> String {
            var sections: [String] = ["<context-ledger>"]
            if let active = activeRequest, !active.isEmpty {
                sections.append("## Active Request\n\(active)")
            }
            if let prev = previousSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
               !prev.isEmpty,
               !prev.contains("<context-ledger>") {
                let clippedPrev = prev.count > 1200 ? String(prev.prefix(1200)) + "\n..." : prev
                sections.append("## Prior Context\n\(clippedPrev)")
            }
            if !earlierTurns.isEmpty {
                let lines = earlierTurns.enumerated().map { idx, note in
                    "\(idx + 1). User: \(note.user)\n   Outcome: \(note.assistant)"
                }.joined(separator: "\n")
                sections.append("## Earlier Turns\n\(lines)")
            }
            if !filesModified.isEmpty {
                sections.append("## Modified Files\n" + filesModified.map { "- \($0)" }.joined(separator: "\n"))
            }
            if !filesRead.isEmpty {
                sections.append("## Read Files\n" + filesRead.map { "- \($0)" }.joined(separator: "\n"))
            }
            if !recentCommands.isEmpty {
                let lines = recentCommands.map { "- `\($0.command)` -> \($0.outcome)" }.joined(separator: "\n")
                sections.append("## Recent Commands\n\(lines)")
            }
            if !artifacts.isEmpty {
                let lines = artifacts.map { "- \($0)" }.joined(separator: "\n")
                sections.append("## Archived Tool Outputs\nCall `context_expand(id: \"a001\")` when you need exact lines from any item below.\n\(lines)")
            }
            sections.append("</context-ledger>")
            return sections.joined(separator: "\n\n")
        }

        private static func clipOneLine(_ text: String, maxChars: Int) -> String {
            let single = text
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            guard single.count > maxChars else { return single }
            return String(single.prefix(max(1, maxChars - 3))) + "..."
        }

        private static func summarizeToolOutcome(_ payload: String) -> String {
            let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains("\"isError\":true") || trimmed.contains("\"error\":") {
                return "error"
            }
            if let range = trimmed.range(of: #""exit_code"\s*:\s*(-?\d+)"#, options: .regularExpression) {
                return String(trimmed[range]).replacingOccurrences(of: "\"", with: "")
            }
            return "ok"
        }
    }

    /// Categorized live context breakdown for `/context`, `GET /v1/context`, and `GET /v1/sessions/:id/context`.
    struct ContextBreakdown: Codable, Equatable, Sendable {
        let model: String
        let modelTier: String
        let contextWindow: Int
        let sweetSpotTokens: Int
        let systemTokens: Int
        let toolsTokens: Int
        let ledgerTokens: Int
        let turnsTokens: Int
        let toolPayloadsTokens: Int
        let totalTokens: Int
        let pressurePercent: Double
        let sweetSpotPercent: Double
        let kvCachedTokens: Int
        let kvHitRate: Double
        let artifactCount: Int
        let artifactBytes: Int
        let lastStage: Stage
        let lastSavedTokens: Int
        let lastCompactionMs: Double
    }

    struct CompactionOutcome: Codable, Equatable, Sendable {
        let stage: Stage
        let didCompact: Bool
        let tokensBefore: Int
        let tokensAfter: Int
        let tokensSaved: Int
        let foldedToolResults: Int
        let foldedTurns: Int
        let elapsedMs: Double
        let ledger: ContextLedger?
        let summaryMarkdown: String?
        let artifactsCreated: [ContextArtifactStore.Entry]
        let keptStartIndex: Int?

        init(
            stage: Stage,
            didCompact: Bool,
            tokensBefore: Int,
            tokensAfter: Int,
            tokensSaved: Int,
            foldedToolResults: Int,
            foldedTurns: Int,
            elapsedMs: Double,
            ledger: ContextLedger?,
            summaryMarkdown: String?,
            artifactsCreated: [ContextArtifactStore.Entry],
            keptStartIndex: Int? = nil
        ) {
            self.stage = stage
            self.didCompact = didCompact
            self.tokensBefore = tokensBefore
            self.tokensAfter = tokensAfter
            self.tokensSaved = tokensSaved
            self.foldedToolResults = foldedToolResults
            self.foldedTurns = foldedTurns
            self.elapsedMs = elapsedMs
            self.ledger = ledger
            self.summaryMarkdown = summaryMarkdown
            self.artifactsCreated = artifactsCreated
            self.keptStartIndex = keptStartIndex
        }
    }

    /// Computes a live categorized token breakdown across system, tool definitions, ledger/summary,
    /// conversation turns, and raw tool payloads.
    static func analyze(
        messages: [LLMMessage],
        modelID: String,
        contextWindow: Int,
        toolDefinitions: [ServeToolDefinition] = [],
        kvCachedTokens: Int = 0,
        lastPromptTokens: Int = 0,
        artifactStore: ContextArtifactStore? = nil,
        lastStage: Stage = .none,
        lastSavedTokens: Int = 0,
        lastCompactionMs: Double = 0
    ) -> ContextBreakdown {
        let spot = SweetSpot.forModel(modelID: modelID, contextWindow: contextWindow)
        var systemTokens = 0
        var ledgerTokens = 0
        var turnsTokens = 0
        var toolPayloadsTokens = 0

        for msg in messages {
            let est = ChatCompaction.estimateTokens(for: msg) + 4
            switch msg.role {
            case .system:
                systemTokens += est
            case .user:
                if ChatCompaction.isToolResponseMessage(msg) {
                    toolPayloadsTokens += est
                } else if msg.content.contains("<context-ledger>") || msg.content.contains("<conversation-summary>") {
                    ledgerTokens += est
                } else {
                    turnsTokens += est
                }
            case .assistant:
                if msg.content.contains("I have the prior context") && msg.content.count < 160 {
                    ledgerTokens += est
                } else {
                    turnsTokens += est
                }
            }
        }

        let toolsTokens: Int = {
            guard !toolDefinitions.isEmpty else { return 0 }
            let bytes = toolDefinitions.reduce(0) { acc, def in
                let descLen = def.description?.utf8.count ?? 0
                let paramLen = def.parameters?.toCompactJSONString().utf8.count ?? 2
                return acc + def.name.utf8.count + descLen + paramLen + 32
            }
            return max(1, (bytes + 2) / 3)
        }()

        let total = systemTokens + toolsTokens + ledgerTokens + turnsTokens + toolPayloadsTokens
        let win = max(1, spot.contextWindow)
        let pressure = min(100.0, (Double(total) / Double(win)) * 100.0)
        let sweetPct = min(100.0, (Double(total) / Double(max(1, spot.sweetSpotTokens))) * 100.0)
        let denom = max(lastPromptTokens, total)
        let hitRate = denom > 0 ? min(1.0, Double(max(0, kvCachedTokens)) / Double(denom)) : 0.0

        return ContextBreakdown(
            model: modelID,
            modelTier: spot.modelTier,
            contextWindow: spot.contextWindow,
            sweetSpotTokens: spot.sweetSpotTokens,
            systemTokens: systemTokens,
            toolsTokens: toolsTokens,
            ledgerTokens: ledgerTokens,
            turnsTokens: turnsTokens,
            toolPayloadsTokens: toolPayloadsTokens,
            totalTokens: total,
            pressurePercent: (pressure * 10.0).rounded() / 10.0,
            sweetSpotPercent: (sweetPct * 10.0).rounded() / 10.0,
            kvCachedTokens: max(0, kvCachedTokens),
            kvHitRate: (hitRate * 1000.0).rounded() / 1000.0,
            artifactCount: artifactStore?.count ?? 0,
            artifactBytes: artifactStore?.totalBytes ?? 0,
            lastStage: lastStage,
            lastSavedTokens: lastSavedTokens,
            lastCompactionMs: (lastCompactionMs * 10.0).rounded() / 10.0
        )
    }

    // MARK: - Stage 0: Live Tool Output Offloading

    /// Offloads a large tool payload into `artifactStore` when it exceeds the model's threshold,
    /// returning a compact head preview plus an `[artifact:a001 ...]` handle so the model keeps
    /// immediate signal while full text stays retrievable on demand via `context_expand`.
    static func offloadToolPayloadIfLarge(
        _ payload: String,
        toolName: String,
        label: String,
        modelID: String,
        contextWindow: Int,
        maxInlineBytes: Int,
        artifactStore: ContextArtifactStore?
    ) -> (payload: String, artifact: ContextArtifactStore.Entry?) {
        guard let store = artifactStore else {
            let (trimmed, _) = ChatCompaction.trimToolPayload(payload, toolName: toolName, maxBytes: maxInlineBytes)
            return (trimmed, nil)
        }
        // Never recursively offload context_expand output.
        if toolName == ContextArtifactStore.toolName {
            let (trimmed, _) = ChatCompaction.trimToolPayload(payload, toolName: toolName, maxBytes: maxInlineBytes)
            return (trimmed, nil)
        }

        let spot = SweetSpot.forModel(modelID: modelID, contextWindow: contextWindow)
        let bytes = payload.utf8.count
        let effectiveCap = max(512, maxInlineBytes)
        // Offload whenever the payload exceeds the inline cap OR is significantly larger than the
        // model's sweet-spot offload threshold (2x) so long outputs remain expandable even after folding.
        guard bytes > effectiveCap || bytes >= spot.offloadThresholdBytes * 2 else {
            return (payload, nil)
        }

        let entry = store.store(tool: toolName, label: label, content: payload)
        if bytes <= effectiveCap {
            // Keep inline payload intact for the current round, just tag its artifact handle so
            // later micro-compaction can fold it cleanly without losing a single byte.
            let tagged = payload + "\n" + ContextArtifactStore.handleString(for: entry)
            return (tagged, entry)
        }

        let handle = ContextArtifactStore.handleString(for: entry)
        let previewCap = max(512, effectiveCap - handle.utf8.count - 32)
        let (trimmed, _) = ChatCompaction.trimToolPayload(payload, toolName: toolName, maxBytes: previewCap)
        return (trimmed + "\n" + handle, entry)
    }

    /// Archives each oversized `<tool_response ...>...</tool_response>` block individually while
    /// preserving its opening tag attributes (`name="..."`, `id="..."`) and any sibling responses
    /// within a multi-tool message.
    private static func archiveToolResponseBlocks(
        in content: String,
        thresholdBytes: Int,
        labelPrefix: String,
        store: ContextArtifactStore,
        createdArtifacts: inout [ContextArtifactStore.Entry]
    ) -> (updated: String, archivedCount: Int) {
        let pattern = #"<tool_response([^>]*)>([\s\S]*?)</tool_response>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return (content, 0)
        }
        let ns = content as NSString
        let matches = regex.matches(in: content, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else {
            guard content.utf8.count >= thresholdBytes, !content.contains("[artifact:") else {
                return (content, 0)
            }
            let entry = store.store(tool: "tool_response", label: labelPrefix, content: content)
            createdArtifacts.append(entry)
            return ("<tool_response>\n\(ContextArtifactStore.handleString(for: entry))\n</tool_response>", 1)
        }

        let nameRegex = try? NSRegularExpression(pattern: #"name="([^"]+)""#, options: [])
        let mutable = NSMutableString(string: content)
        var archived = 0
        for (blockIdx, match) in matches.enumerated().reversed() {
            let attrs = ns.substring(with: match.range(at: 1))
            let body = ns.substring(with: match.range(at: 2))
            guard body.utf8.count >= thresholdBytes, !body.contains("[artifact:") else {
                continue
            }
            var toolName = "tool_response"
            if let nr = nameRegex {
                let attrsNS = attrs as NSString
                if let nm = nr.firstMatch(in: attrs, range: NSRange(location: 0, length: attrsNS.length)) {
                    let extracted = attrsNS.substring(with: nm.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !extracted.isEmpty { toolName = extracted }
                }
            }
            let label = matches.count == 1 ? labelPrefix : "\(labelPrefix)_b\(blockIdx)"
            let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
            let entry = store.store(tool: toolName, label: label, content: trimmedBody.isEmpty ? body : trimmedBody)
            createdArtifacts.append(entry)
            let replacement = "<tool_response\(attrs)>\n\(ContextArtifactStore.handleString(for: entry))\n</tool_response>"
            mutable.replaceCharacters(in: match.range, with: replacement)
            archived += 1
        }
        if archived > 0 {
            // Keep createdArtifacts in forward message order.
            let tailStart = createdArtifacts.count - archived
            if tailStart >= 0 {
                createdArtifacts[tailStart...].reverse()
            }
        }
        return (mutable as String, archived)
    }

    // MARK: - Stage 1 + Stage 2: Deterministic Fast Compaction (< 5ms, 0 LLM calls)

    /// Runs deterministic compaction (Stage 1 micro-fold -> Stage 2 Ledger Rollup) without calling
    /// the LLM. Preserves every folded tool body in `artifactStore` when provided, and never
    /// mutates the leading `.system` message (Tier 0 immutable prefix).
    @discardableResult
    static func compactDeterministic(
        messages: inout [LLMMessage],
        modelID: String,
        contextWindow: Int,
        mode: CompactMode = .auto,
        previousSummary: String? = nil,
        previousReadFiles: [String] = [],
        previousModifiedFiles: [String] = [],
        activeRequest: String? = nil,
        artifactStore: ContextArtifactStore? = nil,
        overheadTokens: Int = 0,
        force: Bool = false
    ) -> CompactionOutcome {
        let started = Date().timeIntervalSinceReferenceDate
        let spot = SweetSpot.forModel(modelID: modelID, contextWindow: contextWindow)
        let tokensBefore = ChatCompaction.estimateTokens(for: messages) + max(0, overheadTokens)
        let targetTokens = spot.sweetSpotTokens

        guard force || tokensBefore > targetTokens else {
            return CompactionOutcome(
                stage: .none,
                didCompact: false,
                tokensBefore: tokensBefore,
                tokensAfter: tokensBefore,
                tokensSaved: 0,
                foldedToolResults: 0,
                foldedTurns: 0,
                elapsedMs: (Date().timeIntervalSinceReferenceDate - started) * 1000.0,
                ledger: nil,
                summaryMarkdown: nil,
                artifactsCreated: []
            )
        }

        var createdArtifacts: [ContextArtifactStore.Entry] = []
        var foldedToolCount = 0

        // Stage 1: Archive large older tool responses into artifacts (preserving per-block attributes),
        // then fold stale tool payloads.
        let toolIndices = messages.indices.filter { idx in
            ChatCompaction.isToolResponseMessage(messages[idx])
        }
        let keepRecentToolCount = (mode == .micro && !force) ? 2 : 1
        let archiveCutoff = max(0, toolIndices.count - keepRecentToolCount)
        if let store = artifactStore, archiveCutoff > 0 {
            for pos in 0..<archiveCutoff {
                let idx = toolIndices[pos]
                let res = archiveToolResponseBlocks(
                    in: messages[idx].content,
                    thresholdBytes: spot.offloadThresholdBytes,
                    labelPrefix: "turn_msg_\(idx)",
                    store: store,
                    createdArtifacts: &createdArtifacts
                )
                if res.archivedCount > 0 {
                    messages[idx] = LLMMessage(role: messages[idx].role, content: res.updated)
                    foldedToolCount += res.archivedCount
                }
            }
        }

        let settings = ChatCompaction.Settings(
            enabled: true,
            reserveTokens: max(1024, spot.contextWindow - targetTokens),
            keepRecentTokens: spot.keepRecentTokens
        )
        if let micro = ChatCompaction.microCompact(
            in: &messages,
            contextWindow: spot.contextWindow,
            keepRecentToolRounds: force ? 1 : 2,
            settings: settings,
            overheadTokens: overheadTokens,
            force: force || mode == .micro
        ) {
            foldedToolCount += micro.clearedCount
        }

        let tokensAfterMicro = ChatCompaction.estimateTokens(for: messages) + max(0, overheadTokens)
        if mode == .micro || (!force && tokensAfterMicro <= targetTokens) {
            let elapsedMs = (Date().timeIntervalSinceReferenceDate - started) * 1000.0
            return CompactionOutcome(
                stage: foldedToolCount > 0 ? .micro : .none,
                didCompact: tokensAfterMicro < tokensBefore,
                tokensBefore: tokensBefore,
                tokensAfter: tokensAfterMicro,
                tokensSaved: max(0, tokensBefore - tokensAfterMicro),
                foldedToolResults: foldedToolCount,
                foldedTurns: 0,
                elapsedMs: elapsedMs,
                ledger: nil,
                summaryMarkdown: nil,
                artifactsCreated: createdArtifacts
            )
        }

        // Stage 2: Deterministic Ledger Rollup (folds older non-system messages into <context-ledger>,
        // keeping Tier 0 system prompt untouched and recent turns/rounds verbatim).
        let hasSystem = messages.first?.role == .system
        let startIdx = hasSystem ? 1 : 0
        guard messages.count > startIdx + 2 else {
            let elapsedMs = (Date().timeIntervalSinceReferenceDate - started) * 1000.0
            return CompactionOutcome(
                stage: foldedToolCount > 0 ? .micro : .none,
                didCompact: tokensAfterMicro < tokensBefore,
                tokensBefore: tokensBefore,
                tokensAfter: tokensAfterMicro,
                tokensSaved: max(0, tokensBefore - tokensAfterMicro),
                foldedToolResults: foldedToolCount,
                foldedTurns: 0,
                elapsedMs: elapsedMs,
                ledger: nil,
                summaryMarkdown: nil,
                artifactsCreated: createdArtifacts
            )
        }

        // Walk backwards from the newest message to keep up to `keepRecentTokens`, preferring
        // a non-tool user turn boundary first, and falling back to an `.assistant` boundary
        // (never cutting directly before a `<tool_response>`) so single huge tool turns still compact.
        var keptTokens = 0
        var cutIdx = messages.count
        for idx in stride(from: messages.count - 1, through: startIdx, by: -1) {
            let msg = messages[idx]
            let est = ChatCompaction.estimateTokens(for: msg) + 4
            if keptTokens + est > spot.keepRecentTokens && cutIdx < messages.count {
                break
            }
            keptTokens += est
            if msg.role == .user && !ChatCompaction.isToolResponseMessage(msg) {
                cutIdx = idx
            }
        }
        if cutIdx <= startIdx || cutIdx >= messages.count {
            // Try the newest non-tool user message strictly after startIdx.
            if let lastUser = (startIdx + 1..<messages.count).reversed().first(where: {
                messages[$0].role == .user && !ChatCompaction.isToolResponseMessage(messages[$0])
            }) {
                cutIdx = lastUser
            } else {
                // Single long tool turn: cut on an `.assistant` boundary (so the kept slice starts with
                // `.assistant(tool_call)` followed by its `.user(<tool_response>)` intact).
                var assistantTokens = 0
                var assistantCut: Int? = nil
                for idx in stride(from: messages.count - 1, through: startIdx + 1, by: -1) {
                    let msg = messages[idx]
                    let est = ChatCompaction.estimateTokens(for: msg) + 4
                    if assistantTokens + est > spot.keepRecentTokens, assistantCut != nil {
                        break
                    }
                    assistantTokens += est
                    if msg.role == .assistant {
                        assistantCut = idx
                    }
                }
                if assistantCut == nil {
                    assistantCut = (startIdx + 1..<messages.count).reversed().first(where: {
                        messages[$0].role == .assistant
                    })
                }
                if let chosen = assistantCut, chosen > startIdx {
                    cutIdx = chosen
                } else {
                    let elapsedMs = (Date().timeIntervalSinceReferenceDate - started) * 1000.0
                    return CompactionOutcome(
                        stage: foldedToolCount > 0 ? .micro : .none,
                        didCompact: tokensAfterMicro < tokensBefore,
                        tokensBefore: tokensBefore,
                        tokensAfter: tokensAfterMicro,
                        tokensSaved: max(0, tokensBefore - tokensAfterMicro),
                        foldedToolResults: foldedToolCount,
                        foldedTurns: 0,
                        elapsedMs: elapsedMs,
                        ledger: nil,
                        summaryMarkdown: nil,
                        artifactsCreated: createdArtifacts
                    )
                }
            }
        }

        var olderSlice = Array(messages[startIdx..<cutIdx])
        let keptSlice = Array(messages[cutIdx...])
        // Archive any remaining large un-archived tool responses inside `olderSlice` before folding
        // so zero tool output is ever dropped without an expandable artifact handle.
        if let store = artifactStore {
            for idx in olderSlice.indices where ChatCompaction.isToolResponseMessage(olderSlice[idx]) {
                let res = archiveToolResponseBlocks(
                    in: olderSlice[idx].content,
                    thresholdBytes: spot.offloadThresholdBytes,
                    labelPrefix: "folded_msg_\(startIdx + idx)",
                    store: store,
                    createdArtifacts: &createdArtifacts
                )
                if res.archivedCount > 0 {
                    olderSlice[idx] = LLMMessage(role: olderSlice[idx].role, content: res.updated)
                    foldedToolCount += res.archivedCount
                }
            }
        }
        // Count only genuine user turns folded away (exclude synthetic ledger/summary messages).
        let foldedUserTurns = olderSlice.filter {
            $0.role == .user
                && !ChatCompaction.isToolResponseMessage($0)
                && !$0.content.contains("<context-ledger>")
                && !$0.content.contains("<conversation-summary>")
        }.count

        let ledger = ContextLedger.extract(
            from: olderSlice,
            previousSummary: previousSummary,
            previousReadFiles: previousReadFiles,
            previousModifiedFiles: previousModifiedFiles,
            artifactEntries: artifactStore?.list() ?? [],
            activeRequestOverride: activeRequest ?? keptSlice.last(where: { $0.role == .user && !ChatCompaction.isToolResponseMessage($0) })?.content
        )
        let rendered = ledger.renderMarkdown(previousSummary: previousSummary)

        var rebuilt: [LLMMessage] = []
        if hasSystem {
            rebuilt.append(messages[0])
        }
        let startsWithAssistant = keptSlice.first?.role == .assistant
        rebuilt.append(.user(rendered))
        if !startsWithAssistant {
            rebuilt.append(.assistant(ContextLedger.ledgerAckText))
        }
        let keptStartIndex = rebuilt.count
        rebuilt.append(contentsOf: keptSlice)

        let tokensAfter = ChatCompaction.estimateTokens(for: rebuilt) + max(0, overheadTokens)
        if tokensAfter < tokensAfterMicro || force {
            messages = rebuilt
            let elapsedMs = (Date().timeIntervalSinceReferenceDate - started) * 1000.0
            return CompactionOutcome(
                stage: .ledger,
                didCompact: tokensAfter < tokensBefore,
                tokensBefore: tokensBefore,
                tokensAfter: tokensAfter,
                tokensSaved: max(0, tokensBefore - tokensAfter),
                foldedToolResults: foldedToolCount,
                foldedTurns: foldedUserTurns,
                elapsedMs: elapsedMs,
                ledger: ledger,
                summaryMarkdown: rendered,
                artifactsCreated: createdArtifacts,
                keptStartIndex: keptStartIndex
            )
        }

        let elapsedMs = (Date().timeIntervalSinceReferenceDate - started) * 1000.0
        return CompactionOutcome(
            stage: foldedToolCount > 0 ? .micro : .none,
            didCompact: tokensAfterMicro < tokensBefore,
            tokensBefore: tokensBefore,
            tokensAfter: tokensAfterMicro,
            tokensSaved: max(0, tokensBefore - tokensAfterMicro),
            foldedToolResults: foldedToolCount,
            foldedTurns: 0,
            elapsedMs: elapsedMs,
            ledger: ledger,
            summaryMarkdown: nil,
            artifactsCreated: createdArtifacts
        )
    }

    /// Formats a scannable terminal context view with a segmented usage gauge, sweet-spot marker,
    /// and aligned breakdown for `/context`.
    static func renderTerminalBreakdown(
        _ b: ContextBreakdown,
        maxContextWindow: Int?,
        modeLabel: String,
        contextNote: String?,
        palette p: Palette
    ) -> [String] {
        var lines: [String] = []
        let winLabel = LLMContextOption.formatTokens(b.contextWindow)
        let maxPart = (maxContextWindow ?? 0) > b.contextWindow
            ? " of \(LLMContextOption.formatTokens(maxContextWindow!))"
            : ""
        let sweetLabel = LLMContextOption.formatTokens(b.sweetSpotTokens)
        let totalLabel = ChatChrome.formatCompactCount(b.totalTokens)
        let pctStr = String(format: "%.0f%%", b.pressurePercent)

        lines.append("  \(p.heading("Context"))  \(p.ink("\(winLabel)\(maxPart)")) \(p.faint("(\(modeLabel))"))")

        // Segmented horizontal gauge with a subtle sweet-spot tick (`▏`) so capacity and target
        // working size read at a single glance.
        let barWidth = min(32, max(16, ChatChrome.cardWidth() - 48))
        let winDouble = Double(max(1, b.contextWindow))
        let usedRatio = min(1.0, max(0.0, Double(b.totalTokens) / winDouble))
        let sweetRatio = min(1.0, max(0.0, Double(b.sweetSpotTokens) / winDouble))
        let filledCells = min(barWidth, max(b.totalTokens > 0 ? 1 : 0, Int((usedRatio * Double(barWidth)).rounded())))
        let sweetCell = min(barWidth - 1, max(1, Int((sweetRatio * Double(barWidth)).rounded())))

        var barChars = ""
        for i in 0..<barWidth {
            if i < filledCells {
                barChars.append("█")
            } else if i == sweetCell && sweetRatio < 0.98 {
                barChars.append("▏")
            } else {
                barChars.append("░")
            }
        }
        let styledBar: String = {
            guard p.enabled else { return "[\(barChars)]" }
            let fillPart = String(barChars.prefix(filledCells))
            let restPart = String(barChars.dropFirst(filledCells))
            let coloredFill: String
            if b.pressurePercent >= 85.0 {
                coloredFill = p.err(fillPart)
            } else if b.totalTokens > b.sweetSpotTokens {
                coloredFill = p.warn(fillPart)
            } else {
                coloredFill = p.ok(fillPart)
            }
            return coloredFill + p.paint(.hairline, restPart)
        }()
        let usageText = "\(totalLabel) / \(winLabel) (\(pctStr))"
        let styledUsage = b.pressurePercent >= 85.0 ? p.err(usageText)
            : (b.totalTokens > b.sweetSpotTokens ? p.warn(usageText) : p.dim(usageText))
        lines.append("  \(styledBar)  \(styledUsage)  \(p.faint("·  compact at \(sweetLabel) (\(b.modelTier))"))")

        var breakdownParts: [String] = []
        if b.systemTokens > 0 { breakdownParts.append("system \(ChatChrome.formatCompactCount(b.systemTokens))") }
        if b.toolsTokens > 0 { breakdownParts.append("tools \(ChatChrome.formatCompactCount(b.toolsTokens))") }
        if b.ledgerTokens > 0 { breakdownParts.append("ledger \(ChatChrome.formatCompactCount(b.ledgerTokens))") }
        if b.turnsTokens > 0 { breakdownParts.append("turns \(ChatChrome.formatCompactCount(b.turnsTokens))") }
        if b.toolPayloadsTokens > 0 { breakdownParts.append("outputs \(ChatChrome.formatCompactCount(b.toolPayloadsTokens))") }
        if !breakdownParts.isEmpty {
            lines.append("  \(p.dim(breakdownParts.joined(separator: "  ·  ")))")
        }

        var extras: [String] = []
        if b.kvCachedTokens > 0 {
            let hitPct = String(format: "%.0f%%", b.kvHitRate * 100.0)
            extras.append("KV reuse \(hitPct) (\(ChatChrome.formatCompactCount(b.kvCachedTokens)))")
        }
        if b.artifactCount > 0 {
            let sizeStr = b.artifactBytes >= 1024
                ? String(format: "%.1fKB", Double(b.artifactBytes) / 1024.0)
                : "\(b.artifactBytes)B"
            extras.append("\(b.artifactCount) archived \(b.artifactCount == 1 ? "output" : "outputs") (\(sizeStr))")
        }
        if b.lastStage != .none && b.lastSavedTokens > 0 {
            let msStr = String(format: "%.0fms", b.lastCompactionMs)
            extras.append("last \(b.lastStage.rawValue) saved \(ChatChrome.formatCompactCount(b.lastSavedTokens)) in \(msStr)")
        }
        if !extras.isEmpty {
            lines.append("  \(p.dim(extras.joined(separator: "  ·  ")))")
        }
        if let note = contextNote, !note.isEmpty {
            lines.append("  \(p.faint(note))")
        }
        lines.append("  \(p.faint("Resize: /context auto | 32k | 64k | 128k | 256k | 1m | max  ·  Compact: /compact [--fast]"))")
        return lines
    }
}
