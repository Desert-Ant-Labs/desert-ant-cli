import Foundation
import LLM

/// Pi-inspired context compaction for long local chat sessions.
///
/// Summarizes older turns into a structured Markdown handoff (Goal, Constraints & Preferences,
/// Progress, Key Decisions, Next Steps, Critical Context) plus deterministic `<read-files>`
/// and `<modified-files>` lists extracted from tool calls. Runs on the already-loaded model
/// with thinking disabled and no tools, keeping the full raw transcript intact on disk.
enum ChatCompaction {
    enum Reason: String, Codable, Equatable, Sendable {
        case threshold
        case manual
        case overflow
    }

    struct Settings: Equatable, Sendable {
        let enabled: Bool
        let reserveTokens: Int
        let keepRecentTokens: Int

        /// Scales Pi's reserve and keep-recent budgets to local 4K..128K context windows.
        /// Triggers around 80% full on 16K..64K windows and caps at Pi's 16K reserve on large windows.
        static func defaults(forContextWindow contextWindow: Int) -> Settings {
            let window = max(4096, contextWindow)
            let reserve = min(16384, max(2048, Int(Double(window) * 0.20)))
            let keepRecent = min(16384, max(2048, Int(Double(window) * 0.30)))
            return Settings(enabled: true, reserveTokens: reserve, keepRecentTokens: keepRecent)
        }
    }

    struct FileOperations: Equatable, Sendable {
        var read: Set<String> = []
        var written: Set<String> = []
        var edited: Set<String> = []

        mutating func merge(readFiles: [String]?, modifiedFiles: [String]?) {
            if let r = readFiles {
                for f in r where !f.isEmpty { read.insert(f) }
            }
            if let m = modifiedFiles {
                for f in m where !f.isEmpty { edited.insert(f) }
            }
        }

        mutating func recordToolCall(name: String, arguments: ToolJSONValue) {
            guard case .object(let map) = arguments else { return }
            guard case .string(let rawPath)? = map["path"] else { return }
            let path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return }
            switch name {
            case "workspace_read_file", "workspace_list_files":
                read.insert(path)
            case "workspace_edit_file":
                edited.insert(path)
            case "workspace_write_file":
                written.insert(path)
            default:
                break
            }
        }

        func computeLists() -> (readFiles: [String], modifiedFiles: [String]) {
            let modified = edited.union(written)
            let readOnly = read.subtracting(modified).sorted()
            return (readOnly, modified.sorted())
        }
    }

    struct TurnInput: Equatable, Sendable {
        let messages: [LLMMessage]
    }

    struct TurnPlan: Equatable, Sendable {
        let summarizedTurnCount: Int
        let keptStartTurnIndex: Int
        let messagesToSummarize: [LLMMessage]
        let keptTurns: [TurnInput]
        let fileOps: FileOperations
        let tokensBefore: Int
        let previousSummary: String?
    }

    struct MessagePlan: Equatable, Sendable {
        let keptStartIndex: Int
        let messagesToSummarize: [LLMMessage]
        let keptMessages: [LLMMessage]
        let fileOps: FileOperations
        let tokensBefore: Int
        let previousSummary: String?
    }

    struct Result: Equatable, Sendable {
        let summary: String
        let readFiles: [String]
        let modifiedFiles: [String]
        let tokensBefore: Int
        let tokensAfter: Int
        let droppedMessages: Int
        let reason: Reason
    }

    static let toolResultMaxChars = 2000

    static let summarizationSystemPrompt = """
    You are a context summarization assistant. Read the conversation inside <conversation> tags and produce a structured handoff summary following the exact Markdown sections requested.

    Do NOT continue the conversation. Do NOT answer questions from the conversation. Do NOT call any tools. Output ONLY the structured summary.
    """

    static let initialSummarizationPrompt = """
    Summarize the conversation above into a concise, accurate handoff checkpoint so work can continue seamlessly. Use these exact Markdown sections:

    ## Goal
    [What the user is trying to accomplish]

    ## Constraints & Preferences
    - [Requirements, style rules, or constraints mentioned by the user, or "(none)"]

    ## Progress
    ### Done
    - [x] [Completed tasks]

    ### In Progress
    - [ ] [Active work]

    ### Blocked
    - [Issues or open questions, or "(none)"]

    ## Key Decisions
    - **[Decision]**: [Rationale]

    ## Next Steps
    1. [Immediate next action]

    ## Critical Context
    - [Exact file paths, values, errors, or facts needed to continue]

    Keep it factual and concise. Preserve exact file paths, identifiers, numbers, and user decisions.
    """

    static let updateSummarizationPrompt = """
    Update the <previous-summary> above by incorporating the new conversation in <conversation>. Preserve still-relevant goals, constraints, and decisions; move completed work to Done; update In Progress and Next Steps; drop details that are no longer relevant.

    Output the full updated summary using these exact Markdown sections:

    ## Goal
    ## Constraints & Preferences
    ## Progress
    ### Done
    ### In Progress
    ### Blocked
    ## Key Decisions
    ## Next Steps
    ## Critical Context

    Keep it factual and concise. Preserve exact file paths, identifiers, numbers, and user decisions.
    """

    // MARK: - Threshold & Token Estimation

    static func shouldCompact(
        contextTokens: Int,
        contextWindow: Int,
        settings: Settings? = nil
    ) -> Bool {
        let effective = settings ?? Settings.defaults(forContextWindow: contextWindow)
        guard effective.enabled, contextWindow >= 4096 else { return false }
        return contextTokens > max(1024, contextWindow - effective.reserveTokens)
    }

    /// Conservative chars/4 token estimate (matching Pi's `estimateTokens`), omitting `<think>` blocks.
    static func estimateTokens(for message: LLMMessage) -> Int {
        let visible = message.role == .assistant
            ? ThinkStreamFilter.stripThinkBlocks(message.content)
            : message.content
        guard !visible.isEmpty else { return 0 }
        return max(1, Int(ceil(Double(visible.utf8.count) / 4.0)))
    }

    static func estimateTokens(for messages: [LLMMessage]) -> Int {
        messages.reduce(0) { $0 + estimateTokens(for: $1) + 4 }
    }

    // MARK: - Turn & Message Cut-Point Planning

    /// Plans a compaction across completed chat turns, keeping up to `keepRecentTokens`
    /// of the newest turns verbatim. For manual `/compact`, summarizes older turns even
    /// when total context is still under `keepRecentTokens`.
    static func prepareTurnCompaction(
        turns: [TurnInput],
        previousSummary: String?,
        previousReadFiles: [String] = [],
        previousModifiedFiles: [String] = [],
        contextWindow: Int,
        reason: Reason,
        settings: Settings? = nil,
        knownTokensBefore: Int? = nil
    ) -> TurnPlan? {
        guard !turns.isEmpty else { return nil }
        let effective = settings ?? Settings.defaults(forContextWindow: contextWindow)
        let allMessages = turns.flatMap(\.messages)
        let summaryToks = previousSummary.map { max(1, $0.utf8.count / 4) } ?? 0
        let estTotal = summaryToks + estimateTokens(for: allMessages)
        let tokensBefore = max(estTotal, knownTokensBefore ?? 0)

        let cutIndex: Int
        if reason == .manual {
            // Manual /compact always compacts something useful: keep up to keepRecentTokens
            // while ensuring at least 1 turn is summarized (keep newest turn if >= 2 turns).
            var keptToks = 0
            var idx = turns.count
            for i in stride(from: turns.count - 1, through: 0, by: -1) {
                let t = estimateTokens(for: turns[i].messages)
                if keptToks + t > effective.keepRecentTokens && idx < turns.count {
                    break
                }
                keptToks += t
                idx = i
            }
            if idx == 0 {
                cutIndex = turns.count >= 2 ? turns.count - 1 : turns.count
            } else {
                cutIndex = idx
            }
        } else {
            // Threshold / overflow: walk backwards keeping up to keepRecentTokens.
            var keptToks = 0
            var idx = turns.count
            for i in stride(from: turns.count - 1, through: 0, by: -1) {
                let t = estimateTokens(for: turns[i].messages)
                if keptToks + t > effective.keepRecentTokens && idx < turns.count {
                    break
                }
                keptToks += t
                idx = i
            }
            if idx == 0 && turns.count >= 2 {
                // Keep at least the newest turn if everything exceeded keepRecentTokens only slightly
                // or if knownTokensBefore (including system prompt) crossed the threshold.
                cutIndex = max(1, turns.count - 1)
            } else if idx == 0 && turns.count == 1 && shouldCompact(contextTokens: tokensBefore, contextWindow: contextWindow, settings: effective) {
                // Single massive turn exceeded the compaction threshold: summarize it so the next turn fits.
                cutIndex = 1
            } else {
                cutIndex = idx
            }
        }

        guard cutIndex > 0 else { return nil }
        let toSummarize = turns[..<cutIndex].flatMap(\.messages)
        guard !toSummarize.isEmpty else { return nil }
        let kept = Array(turns[cutIndex...])

        var fileOps = FileOperations()
        fileOps.merge(readFiles: previousReadFiles, modifiedFiles: previousModifiedFiles)
        extractFileOps(from: toSummarize, into: &fileOps)

        return TurnPlan(
            summarizedTurnCount: cutIndex,
            keptStartTurnIndex: cutIndex,
            messagesToSummarize: toSummarize,
            keptTurns: kept,
            fileOps: fileOps,
            tokensBefore: tokensBefore,
            previousSummary: previousSummary
        )
    }

    /// True if `message` is a `<tool_response>` user message that must stay attached to its preceding tool call.
    static func isToolResponseMessage(_ message: LLMMessage) -> Bool {
        guard message.role == .user else { return false }
        let trimmed = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("<tool_response")
    }

    /// Plans a mid-turn compaction on a live message array (e.g., between tool rounds when
    /// reading large files fills the window). Never cuts between a tool call and its tool result,
    /// and always keeps any leading `.system` message out of the summarized span.
    static func prepareMessageCompaction(
        messages: [LLMMessage],
        previousSummary: String?,
        previousReadFiles: [String] = [],
        previousModifiedFiles: [String] = [],
        contextWindow: Int,
        settings: Settings? = nil,
        knownTokensBefore: Int? = nil
    ) -> MessagePlan? {
        let effective = settings ?? Settings.defaults(forContextWindow: contextWindow)
        var startIndex = messages.first?.role == .system ? 1 : 0
        // Skip an existing compaction summary prefix so repeat mid-turn compaction does not
        // duplicate the previous summary inside <conversation>.
        if startIndex < messages.count,
           messages[startIndex].role == .user,
           messages[startIndex].content.hasPrefix("[Earlier conversation compacted") {
            startIndex += 1
            if startIndex < messages.count,
               messages[startIndex].role == .assistant,
               messages[startIndex].content.hasPrefix("Understood. I have the compacted context") {
                startIndex += 1
            }
        }
        guard messages.count > startIndex + 2 else { return nil }

        // Valid cut points: user messages (not <tool_response>) and assistant messages.
        var validCuts: [Int] = []
        for i in startIndex..<messages.count {
            if !isToolResponseMessage(messages[i]) && messages[i].role != .system {
                validCuts.append(i)
            }
        }
        guard validCuts.count >= 2 else { return nil }

        // Walk backwards accumulating tokens up to keepRecentTokens.
        var keptToks = 0
        var chosenCut = validCuts.first!
        var exceeded = false
        for i in stride(from: messages.count - 1, through: startIndex, by: -1) {
            keptToks += estimateTokens(for: messages[i])
            if keptToks >= effective.keepRecentTokens {
                exceeded = true
                // Choose the first valid cut at or after i so we don't sever a tool pair.
                if let nextCut = validCuts.first(where: { $0 >= i }) {
                    chosenCut = nextCut
                } else {
                    chosenCut = validCuts.last!
                }
                break
            }
        }
        if !exceeded {
            // Even if messages alone fit under keepRecentTokens (e.g. system prompt + tools took space),
            // keep the last assistant+tool_response pair (or last 2 valid cuts).
            chosenCut = validCuts.count >= 2 ? validCuts[validCuts.count - 2] : validCuts.last!
        }

        guard chosenCut > startIndex else { return nil }
        let toSummarize = Array(messages[startIndex..<chosenCut])
        let kept = Array(messages[chosenCut...])
        guard !toSummarize.isEmpty, !kept.isEmpty else { return nil }

        var fileOps = FileOperations()
        fileOps.merge(readFiles: previousReadFiles, modifiedFiles: previousModifiedFiles)
        extractFileOps(from: toSummarize, into: &fileOps)

        let estTotal = estimateTokens(for: messages)
        return MessagePlan(
            keptStartIndex: chosenCut,
            messagesToSummarize: toSummarize,
            keptMessages: kept,
            fileOps: fileOps,
            tokensBefore: max(estTotal, knownTokensBefore ?? 0),
            previousSummary: previousSummary
        )
    }

    // MARK: - Serialization & File Operation Extraction

    static func extractFileOps(from messages: [LLMMessage], into fileOps: inout FileOperations) {
        for msg in messages where msg.role == .assistant {
            let parsed = ServeToolCodec.parseToolCalls(from: msg.content)
            for call in parsed.toolCalls {
                fileOps.recordToolCall(name: call.name, arguments: call.arguments)
            }
        }
    }

    static func truncateToolResult(_ text: String, maxChars: Int = toolResultMaxChars) -> String {
        guard text.count > maxChars else { return text }
        let omitted = text.count - maxChars
        return "\(String(text.prefix(maxChars)))\n\n[... \(omitted) more characters truncated]"
    }

    /// Serializes conversation messages into plain labeled text so the summarizer never
    /// mistakes the history for an active conversation to continue.
    static func serializeConversation(_ messages: [LLMMessage], maxTotalChars: Int? = nil) -> String {
        var blocks: [String] = []
        for msg in messages {
            switch msg.role {
            case .system:
                continue
            case .user:
                if isToolResponseMessage(msg) {
                    let parsed = extractToolResponseBlocks(from: msg.content)
                    if parsed.isEmpty {
                        blocks.append("[Tool result]: \(truncateToolResult(msg.content.trimmingCharacters(in: .whitespacesAndNewlines)))")
                    } else {
                        for item in parsed {
                            let label = item.name.isEmpty ? "[Tool result]" : "[Tool result (\(item.name))]"
                            blocks.append("\(label): \(truncateToolResult(item.body))")
                        }
                    }
                } else {
                    let text = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        blocks.append("[User]: \(text)")
                    }
                }
            case .assistant:
                let stripped = ThinkStreamFilter.stripThinkBlocks(msg.content)
                let parsed = ServeToolCodec.parseToolCalls(from: stripped)
                let prose = ServeToolCodec.stripFramingTokens(from: parsed.content)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !prose.isEmpty {
                    blocks.append("[Assistant]: \(prose)")
                }
                if !parsed.toolCalls.isEmpty {
                    let callsStr = parsed.toolCalls.map { tc -> String in
                        let args = ChatChrome.formatToolArgs(tc.arguments, maxChars: 120)
                        return args.isEmpty ? "\(tc.name)()" : "\(tc.name)(\(args))"
                    }.joined(separator: "; ")
                    blocks.append("[Assistant tool calls]: \(callsStr)")
                }
            }
        }

        let joined = blocks.joined(separator: "\n\n")
        guard let cap = maxTotalChars, cap > 256, joined.count > cap else {
            return joined
        }
        // Keep the most recent portion of the serialized conversation so the summary request fits.
        let omitted = joined.count - cap
        return "[... \(omitted) earlier characters omitted to fit context window ...]\n\n" + String(joined.suffix(cap))
    }

    private static func extractToolResponseBlocks(from raw: String) -> [(name: String, body: String)] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<tool_response(?:\s+name="([^"]*)")?[^>]*>([\s\S]*?)</tool_response>"#,
            options: []
        ) else {
            return []
        }
        let ns = raw as NSString
        let matches = regex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        return matches.map { m in
            let name = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : ""
            let body = m.range(at: 2).location != NSNotFound
                ? ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            return (name, body)
        }
    }

    static func formatFileOperationsXML(readFiles: [String], modifiedFiles: [String]) -> String {
        var sections: [String] = []
        if !readFiles.isEmpty {
            sections.append("<read-files>\n\(readFiles.joined(separator: "\n"))\n</read-files>")
        }
        if !modifiedFiles.isEmpty {
            sections.append("<modified-files>\n\(modifiedFiles.joined(separator: "\n"))\n</modified-files>")
        }
        guard !sections.isEmpty else { return "" }
        return "\n\n" + sections.joined(separator: "\n\n")
    }

    /// Strips any existing `<read-files>` / `<modified-files>` tags before appending fresh deterministic ones.
    static func stripFileOperationsXML(from text: String) -> String {
        var cleaned = text
        for tag in ["read-files", "modified-files"] {
            if let regex = try? NSRegularExpression(pattern: #"\s*<\#(tag)>[\s\S]*?</\#(tag)>"#, options: []) {
                cleaned = regex.stringByReplacingMatches(
                    in: cleaned,
                    range: NSRange(location: 0, length: (cleaned as NSString).length),
                    withTemplate: ""
                )
            }
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Builds the summarization prompt messages (`[.system, .user]`) ready to send to the model
    /// with `noThink: true`, `temperature: 0`, and `tools: []`.
    static func buildSummarizationMessages(
        messagesToSummarize: [LLMMessage],
        previousSummary: String?,
        customInstructions: String?,
        contextWindow: Int
    ) -> [LLMMessage] {
        // Reserve ~40% of context window for system prompt, previous summary, and output summary.
        let maxSerializedChars = max(2048, Int(Double(max(4096, contextWindow)) * 0.55 * 3.5))
        let serialized = serializeConversation(messagesToSummarize, maxTotalChars: maxSerializedChars)
        var prompt = "<conversation>\n\(serialized)\n</conversation>\n\n"
        if let prev = previousSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
            let cleanPrev = stripFileOperationsXML(from: prev)
            prompt += "<previous-summary>\n\(cleanPrev)\n</previous-summary>\n\n"
            prompt += updateSummarizationPrompt
        } else {
            prompt += initialSummarizationPrompt
        }
        if let focus = customInstructions?.trimmingCharacters(in: .whitespacesAndNewlines), !focus.isEmpty {
            prompt += "\n\nAdditional focus: \(focus)"
        }
        return [
            .system(summarizationSystemPrompt),
            .user(prompt),
        ]
    }

    /// Cleans the model's raw summary output and appends deterministic `<read-files>` / `<modified-files>` lists.
    static func finalizeSummary(
        rawModelOutput: String,
        previousSummary: String?,
        fileOps: FileOperations
    ) -> (summary: String, readFiles: [String], modifiedFiles: [String]) {
        let stripped = ServeToolCodec.stripFramingTokens(
            from: ThinkStreamFilter.stripThinkBlocks(rawModelOutput)
        )
        var base = stripFileOperationsXML(from: stripped)
        if base.isEmpty {
            if let prev = previousSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
                base = stripFileOperationsXML(from: prev)
            } else {
                base = "## Goal\nContinue the active conversation from the recent messages below."
            }
        }
        let (readFiles, modifiedFiles) = fileOps.computeLists()
        let full = base + formatFileOperationsXML(readFiles: readFiles, modifiedFiles: modifiedFiles)
        return (full, readFiles, modifiedFiles)
    }

    /// Formats a persisted compaction summary as context messages placed right after the system prompt.
    /// Pass `followedByAssistant: true` when the first kept message has `.assistant` role so strict
    /// chat templates (Gemma, Ministral) never receive consecutive `.assistant` messages.
    static func makeContextMessages(summary: String, followedByAssistant: Bool = false) -> [LLMMessage] {
        let userMsg = LLMMessage.user("[Earlier conversation compacted into a handoff summary]\n\n\(summary)")
        if followedByAssistant {
            return [userMsg]
        }
        return [
            userMsg,
            .assistant("Understood. I have the compacted context and will continue from here."),
        ]
    }
}
