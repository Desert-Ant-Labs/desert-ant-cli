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
            case "workspace_edit_file", DocumentWorkspaceBridge.editToolName:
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
    Summarize the conversation above into a concise, accurate handoff checkpoint so work can continue without losing context. Use these exact Markdown sections:

    ## Active Request
    [Only what the user is asking for right now]

    ## Earlier Completed Work
    - [Brief summary of finished earlier tasks if still relevant, or "(none)"]

    ## Constraints & Preferences
    - [Requirements, style rules, or constraints mentioned by the user, or "(none)"]

    ## Progress
    ### Done
    - [x] [Completed steps for the active request]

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
    Update the <previous-summary> above by incorporating the new conversation in <conversation>. If the user started a new request or topic, replace the old Active Request completely and move finished or superseded tasks under Earlier Completed Work so old tasks do not distract the next reply. Preserve still-relevant constraints and decisions; move completed work to Done; update In Progress and Next Steps; drop details that are no longer relevant.

    Output the full updated summary using these exact Markdown sections:

    ## Active Request
    ## Earlier Completed Work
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

    /// Conservative token estimate, omitting `<think>` blocks.
    /// Tool responses (JSON, line numbers, tables, digits) tokenize much more densely than
    /// English prose (~1.7-2.5 bytes/token vs ~4 bytes/token), so `<tool_response>` messages
    /// and punctuation/digit-heavy text use a conservative divisor to prevent silent overflows.
    static func estimateTokens(for message: LLMMessage) -> Int {
        let visible = message.role == .assistant
            ? ThinkStreamFilter.stripThinkBlocks(message.content)
            : message.content
        guard !visible.isEmpty else { return 0 }
        let byteCount = visible.utf8.count
        if isToolResponseMessage(message) {
            return max(1, (byteCount + 1) / 2)
        }
        // Sample up to the first 4096 bytes to detect dense numeric/JSON/table content.
        let sampleLen = min(byteCount, 4096)
        var denseBytes = 0
        for b in visible.utf8.prefix(sampleLen) {
            let isLetter = (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
            let isSpace = (b == 32)
            if !isLetter && !isSpace {
                denseBytes += 1
            }
        }
        let divisor: Double = (sampleLen >= 128 && Double(denseBytes) / Double(sampleLen) > 0.35) ? 2.5 : 4.0
        return max(1, Int((Double(byteCount) / divisor).rounded(.up)))
    }

    static func estimateTokens(for messages: [LLMMessage]) -> Int {
        messages.reduce(0) { $0 + estimateTokens(for: $1) + 4 }
    }

    // MARK: - Thinking in the conversation

    static func withThinking(_ thinking: String, _ text: String) -> String {
        thinking.isEmpty ? text : "<think>\n\(thinking)\n</think>\n\(text)"
    }

    /// Removes earlier thinking and returns roughly how many tokens that frees.
    static func dropThinking(in messages: inout [LLMMessage]) -> Int {
        var bytes = 0
        for i in messages.indices where messages[i].role == .assistant && messages[i].content.hasPrefix("<think>") {
            let visible = ThinkStreamFilter.stripThinkBlocks(messages[i].content).trimmingCharacters(in: .whitespacesAndNewlines)
            bytes += messages[i].content.utf8.count - visible.utf8.count
            messages[i] = LLMMessage(role: .assistant, content: visible)
        }
        return bytes / 4
    }

    // MARK: - Context-Aware Tool & Read Budgets

    /// Computes how many raw file bytes `workspace_read_file` may return so a single read
    /// takes at most half of the remaining usable context (or less when more tools are
    /// still to run in the same round), while leaving headroom below `toolResponseByteBudget` for
    /// line numbers, JSON escaping, and pagination/lock metadata.
    static func readByteBudget(
        contextWindow: Int,
        usedTokens: Int,
        toolCount: Int = 1,
        maxCapBytes: Int = WorkspaceScope.maxReadBytes,
        useHarness: Bool = HarnessEngine.isHarnessEnabled
    ) -> Int {
        let cap = max(256, maxCapBytes)
        let window = max(4096, contextWindow)
        let effective = Settings.defaults(forContextWindow: window)
        let usableRemaining = max(0, window - effective.reserveTokens - max(0, usedTokens))
        let divisor = useHarness ? (max(1, toolCount) + 1) : max(4, max(1, toolCount) * 2)
        let shareTokens = max(512, usableRemaining / divisor)
        // Dense tables, numbers, line-number prefixes, and JSON escaping tokenize around ~2 bytes/token.
        let respCap = toolResponseByteBudget(contextWindow: window, usedTokens: usedTokens, toolCount: toolCount, useHarness: useHarness)
        let rawBudget = min(shareTokens * 2, (respCap * 62) / 100)
        return min(cap, max(1024, rawBudget))
    }

    /// Computes the maximum UTF-8 byte budget for any single `<tool_response>` payload
    /// given the remaining usable context window.
    static func toolResponseByteBudget(
        contextWindow: Int,
        usedTokens: Int,
        toolCount: Int = 1,
        useHarness: Bool = HarnessEngine.isHarnessEnabled
    ) -> Int {
        let window = max(4096, contextWindow)
        let effective = Settings.defaults(forContextWindow: window)
        let usableRemaining = max(0, window - effective.reserveTokens - max(0, usedTokens))
        let divisor = useHarness ? (max(1, toolCount) + 1) : max(3, max(1, toolCount) * 2)
        let shareTokens = max(768, usableRemaining / divisor)
        return max(1536, min(80 * 1024, shareTokens * 2))
    }

    /// What a result gets at least in a chat, where a fold makes room right after it. Without this, results
    /// shrink to a few lines just before a fold, and the model needs many steps to read one file.
    /// The results of one round share a quarter of the window, which fits after a fold.
    static func roomAfterFold(contextWindow: Int, roundTokens: Int, toolCount: Int = 1) -> Int {
        HarnessEngine.roomAfterFold(contextWindow: contextWindow, roundTokens: roundTokens, toolCount: toolCount)
    }

    /// Trims a single tool payload to `maxBytes` on a UTF-8/line boundary when a tool's
    /// raw response exceeds its share of remaining context, appending an actionable hint.
    /// File reads use pure head truncation so `offset=` pagination stays sequential;
    /// non-read tools (git diffs, search results, web pages, logs) use 60/40 head-and-tail
    /// truncation so trailing errors, totals, and conclusions are preserved.
    static func trimToolPayload(
        _ payload: String,
        toolName: String,
        maxBytes: Int
    ) -> (payload: String, wasTrimmed: Bool) {
        let cap = max(512, maxBytes)
        let data = Data(payload.utf8)
        guard data.count > cap else { return (payload, false) }

        let hint: String
        switch toolName {
        case "workspace_read_file":
            hint = "\n... [output trimmed to fit remaining context; call workspace_read_file with offset and limit, or outline: true / workspace_search_files]"
        case "workspace_search_files":
            hint = "\n... [search output trimmed to fit remaining context; narrow with path, glob, or files_only: true]"
        case "workspace_git":
            hint = "\n... [git output trimmed to fit remaining context; narrow with path, stat: true, or limit]"
        default:
            hint = "\n... [tool output trimmed to fit remaining context]"
        }

        if toolName == "workspace_read_file" {
            let approxSuffix = "\n[... \(data.count) bytes omitted]\(hint)"
            let keepBudget = max(256, cap - approxSuffix.utf8.count)
            let cut = WorkspaceScope.trimIncompleteUTF8Tail(data.prefix(keepBudget))
            var prefixStr = String(decoding: cut, as: UTF8.self)
            if let lastNL = prefixStr.lastIndex(of: "\n"),
               prefixStr.distance(from: prefixStr.startIndex, to: lastNL) > prefixStr.count / 2 {
                prefixStr = String(prefixStr[..<lastNL])
            }
            let omittedBytes = max(1, data.count - prefixStr.utf8.count)
            let suffix = "\n[... \(omittedBytes) bytes omitted]\(hint)"
            return (prefixStr + suffix, true)
        }

        // Head-and-tail (60% head / 40% tail) for diffs, searches, logs, and web pages.
        let approxMarker = "\n\n[... \(data.count) bytes omitted ...]\(hint)\n\n"
        let keepTotal = max(256, cap - approxMarker.utf8.count)
        let headBudget = max(128, (keepTotal * 60) / 100)
        let tailBudget = max(96, keepTotal - headBudget)

        let headCut = WorkspaceScope.trimIncompleteUTF8Tail(data.prefix(headBudget))
        var headStr = String(decoding: headCut, as: UTF8.self)
        if let lastNL = headStr.lastIndex(of: "\n"),
           headStr.distance(from: headStr.startIndex, to: lastNL) > headStr.count / 2 {
            headStr = String(headStr[..<lastNL])
        }

        let tailStartOffset = max(headCut.count, data.count - tailBudget)
        var tailSlice = data[tailStartOffset...]
        // Advance past any leading UTF-8 continuation bytes (0b10xxxxxx).
        while let first = tailSlice.first, (first & 0xC0) == 0x80 {
            tailSlice = tailSlice.dropFirst()
        }
        var tailStr = String(decoding: tailSlice, as: UTF8.self)
        if let firstNL = tailStr.firstIndex(of: "\n"),
           tailStr.distance(from: tailStr.startIndex, to: firstNL) < tailStr.count / 2 {
            tailStr = String(tailStr[tailStr.index(after: firstNL)...])
        }

        let omittedBytes = max(1, data.count - headStr.utf8.count - tailStr.utf8.count)
        let marker = "\n\n[... \(omittedBytes) bytes omitted ...]\(hint)\n\n"
        return (headStr + marker + tailStr, true)
    }

    struct MicroCompactResult: Equatable, Sendable {
        let clearedCount: Int
        let supersededCount: Int
        let tokensBefore: Int
        let tokensAfter: Int
    }

    /// Zero-latency deterministic micro-compaction run BEFORE escalating to an LLM summary:
    /// 1. Deduplicates superseded `workspace_read_file` responses (files that were later edited
    ///    or re-read with the same slice).
    /// 2. Masks stale `<tool_response>` bodies older than the newest `keepRecentToolRounds`
    ///    with compact 1-line metadata stubs (preserving paths, line ranges, and tool IDs).
    /// Returns `nil` if no tool responses were cleared.
    @discardableResult
    static func microCompact(
        in messages: inout [LLMMessage],
        contextWindow: Int,
        keepRecentToolRounds: Int = 3,
        settings: Settings? = nil,
        overheadTokens: Int = 0,
        targetTokensOverride: Int? = nil,
        protectedPaths: Set<String> = [],
        commandChangedByCallId: [String: [String]] = [:],
        force: Bool = false,
        chronologicalStaleOrder: Bool = false
    ) -> MicroCompactResult? {
        let window = max(4096, contextWindow)
        let effective = settings ?? Settings.defaults(forContextWindow: window)
        let extraOverhead = max(0, overheadTokens)
        let targetMaxTokens = targetTokensOverride ?? max(1024, window - effective.reserveTokens)
        let tokensBefore = estimateTokens(for: messages) + extraOverhead
        guard force || tokensBefore > targetMaxTokens else { return nil }

        struct CallMeta {
            let name: String
            let path: String?
            let readKey: String?
            let argSummary: String
        }

        func stringField(_ key: String, in obj: [String: ToolJSONValue]) -> String? {
            if case .string(let s)? = obj[key] {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            return nil
        }
        func intField(_ key: String, in obj: [String: ToolJSONValue]) -> Int? {
            if case .number(let n)? = obj[key], n.isFinite, n >= Double(Int.min), n < Double(Int.max) {
                return Int(n)
            }
            return nil
        }
        func normalizedPath(_ raw: String) -> String {
            var s = raw.replacingOccurrences(of: "\\", with: "/")
            while s.hasPrefix("./") { s = String(s.dropFirst(2)) }
            return WorkspaceScope.normalizedPathKey(s)
        }
        func responseSucceeded(_ body: String) -> Bool {
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            if let json = LocalContextEngine.parseToolResultJSON(trimmed) {
                if let err = json["error"] as? String, !err.isEmpty { return false }
                if let ok = json["ok"] as? Bool, !ok { return false }
                if let declined = json["declined"] as? Bool, declined { return false }
                if let skipped = json["skipped"] as? Bool, skipped { return false }
                if let isError = json["isError"] as? Bool, isError { return false }
                if let timedOut = json["timedOut"] as? Bool, timedOut { return false }
                if let cancelled = json["cancelled"] as? Bool, cancelled { return false }
                if let code = json["exitCode"] as? Int, code != 0 { return false }
            }
            return true
        }

        struct IndexedCall {
            let id: String?
            let meta: CallMeta
        }

        var callsByMsgIndex: [Int: [IndexedCall]] = [:]
        var latestMutatedMsgByPath: [String: Int] = [:]
        var latestReadMsgByKey: [String: Int] = [:]

        for (idx, msg) in messages.enumerated() where msg.role == .assistant {
            let strippedContent = ThinkStreamFilter.stripThinkBlocks(msg.content)
            let parsed = ServeToolCodec.parseToolCalls(from: strippedContent)
            var explicitIDs: [String?] = []
            if let tcRegex = try? NSRegularExpression(pattern: #"<tool_call>\s*([\s\S]*?)\s*</tool_call>"#) {
                let ns = strippedContent as NSString
                for m in tcRegex.matches(in: strippedContent, range: NSRange(location: 0, length: ns.length)) {
                    let rawJSON = ns.substring(with: m.range(at: 1))
                    if let data = rawJSON.data(using: .utf8),
                       let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                       let idStr = obj["id"] as? String, !idStr.isEmpty {
                        explicitIDs.append(idStr)
                    } else {
                        explicitIDs.append(nil)
                    }
                }
            }
            let alignedIDs = explicitIDs.count == parsed.toolCalls.count ? explicitIDs : []

            // Look ahead at the paired `<tool_response>` message (if present) so failed or declined
            // edits/reads never mark an earlier valid read as superseded.
            let pairedResponseBlocks: [(name: String, id: String, body: String)] = {
                let nextIdx = idx + 1
                guard nextIdx < messages.count, isToolResponseMessage(messages[nextIdx]) else { return [] }
                return extractToolResponseBlocks(from: messages[nextIdx].content)
            }()

            var indexedCalls: [IndexedCall] = []
            for (pos, tc) in parsed.toolCalls.enumerated() {
                let obj: [String: ToolJSONValue] = {
                    if case .object(let d) = tc.arguments { return d }
                    return [:]
                }()
                let path = stringField("path", in: obj)
                let normPath = path.map(normalizedPath)
                let readKey: String? = {
                    guard tc.name == "workspace_read_file", let p = normPath else { return nil }
                    let sec = stringField("section", in: obj) ?? ""
                    let off = intField("offset", in: obj) ?? 1
                    let lim = intField("limit", in: obj) ?? 0
                    let outl = (obj["outline"] == .bool(true)) ? 1 : 0
                    return "\(p)#\(sec)#\(off)#\(lim)#\(outl)"
                }()
                let eid = pos < alignedIDs.count ? alignedIDs[pos] : nil
                let callSucceeded: Bool = {
                    guard !pairedResponseBlocks.isEmpty else { return false }
                    if let eid, let matched = pairedResponseBlocks.first(where: { $0.id == eid }) {
                        return responseSucceeded(matched.body)
                    }
                    if pos < pairedResponseBlocks.count {
                        return responseSucceeded(pairedResponseBlocks[pos].body)
                    }
                    return false
                }()
                if callSucceeded {
                    if WorkspaceScope.isMutatingWorkspaceTool(tc.name), let p = normPath {
                        latestMutatedMsgByPath[p] = idx
                    } else if tc.name == WorkspaceRunner.toolName,
                              let changed = commandChangedByCallId[eid ?? tc.id] {
                        for changedPath in changed {
                            latestMutatedMsgByPath[normalizedPath(changedPath)] = idx
                        }
                    }
                    if let rk = readKey {
                        latestReadMsgByKey[rk] = idx
                    }
                }
                let meta = CallMeta(
                    name: tc.name,
                    path: path,
                    readKey: readKey,
                    argSummary: ChatChrome.formatToolArgs(tc.arguments, maxChars: 60)
                )
                indexedCalls.append(IndexedCall(id: eid ?? tc.id, meta: meta))
            }
            callsByMsgIndex[idx] = indexedCalls
        }

        let toolIndices = messages.indices.filter { isToolResponseMessage(messages[$0]) }
        guard !toolIndices.isEmpty else { return nil }
        let protectedStart = max(0, toolIndices.count - max(0, keepRecentToolRounds))

        func formatStub(name: String, meta: CallMeta?, body: String, superseded: Bool) -> String {
            let kb = max(1, (body.utf8.count + 512) / 1024)
            let resolvedName = !name.isEmpty ? name : (meta?.name ?? "tool")
            if superseded, let p = meta?.path {
                return "[Superseded: \(p) was edited or re-read later in this session]"
            }
            if resolvedName == "workspace_read_file",
               let data = body.data(using: .utf8),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                let path = (json["path"] as? String) ?? meta?.path ?? "file"
                if let start = json["startLine"] as? Int, let end = json["endLine"] as? Int, let total = json["totalLines"] as? Int {
                    return "[Cleared earlier read of \(path) (lines \(start)-\(end) of \(total), \(kb)KB) to free context; call workspace_read_file(path=\"\(path)\", offset=\(start)) to re-read]"
                }
                return "[Cleared earlier read of \(path) (\(kb)KB) to free context; call workspace_read_file to re-read]"
            }
            let detail = (meta?.argSummary.isEmpty == false) ? "(\(meta!.argSummary))" : ""
            return "[Cleared earlier \(resolvedName)\(detail) output (\(kb)KB) to free context; re-run if needed]"
        }

        let normalizedProtected = Set(protectedPaths.map(normalizedPath))
        var supersededCount = 0
        var clearedCount = 0

        // Pass 1: Clear superseded reads (files edited or re-read with the same slice later).
        for idx in toolIndices {
            let original = messages[idx].content
            let blocks = extractToolResponseBlocks(from: original)
            guard !blocks.isEmpty else { continue }
            let pairedCalls = (idx > 0) ? (callsByMsgIndex[idx - 1] ?? []) : []

            var changed = false
            let rebuiltParts: [String] = blocks.enumerated().map { (blockIdx, block) in
                var attrs: [String] = []
                if !block.name.isEmpty { attrs.append("name=\"\(block.name)\"") }
                if !block.id.isEmpty { attrs.append("id=\"\(block.id)\"") }
                let openTag = attrs.isEmpty ? "<tool_response>" : "<tool_response \(attrs.joined(separator: " "))>"
                guard block.body.utf8.count > 300 else {
                    return "\(openTag)\n\(block.body)\n</tool_response>"
                }
                let meta: CallMeta? = {
                    if !block.id.isEmpty, let matched = pairedCalls.first(where: { $0.id == block.id }) {
                        return matched.meta
                    }
                    if blockIdx < pairedCalls.count { return pairedCalls[blockIdx].meta }
                    return nil
                }()
                let isSuperseded: Bool = {
                    guard let meta, meta.name == "workspace_read_file" else { return false }
                    if let p = meta.path.map(normalizedPath), let mutIdx = latestMutatedMsgByPath[p], mutIdx > idx {
                        return true
                    }
                    if let rk = meta.readKey, let readIdx = latestReadMsgByKey[rk], readIdx > idx {
                        return true
                    }
                    return false
                }()
                if isSuperseded {
                    let stub = formatStub(name: block.name, meta: meta, body: block.body, superseded: true)
                    if stub.utf8.count < block.body.utf8.count {
                        changed = true
                        supersededCount += 1
                        clearedCount += 1
                        return "\(openTag)\n\(stub)\n</tool_response>"
                    }
                }
                return "\(openTag)\n\(block.body)\n</tool_response>"
            }
            if changed {
                messages[idx] = .user(rebuiltParts.joined(separator: "\n"))
            }
        }

        // Pass 2: If still over targetMaxTokens (or unconditionally when force == true without a target override),
        // clear stale rounds older than `keepRecentToolRounds`, oldest and largest first, never clearing
        // reads of protected instruction documents, and stop as soon as we reach `targetMaxTokens`.
        let alwaysClearStale = force && targetTokensOverride == nil
        var staleCandidates: [(pos: Int, msgIdx: Int, bytes: Int)] = []
        for pos in 0..<protectedStart {
            let idx = toolIndices[pos]
            let sz = messages[idx].content.utf8.count
            if sz > 340 {
                staleCandidates.append((pos: pos, msgIdx: idx, bytes: sz))
            }
        }
        if !chronologicalStaleOrder {
            staleCandidates.sort { lhs, rhs in
                let lhsScore = Double(protectedStart - lhs.pos) * Double(lhs.bytes)
                let rhsScore = Double(protectedStart - rhs.pos) * Double(rhs.bytes)
                if lhsScore != rhsScore { return lhsScore > rhsScore }
                return lhs.pos < rhs.pos
            }
        }

        for cand in staleCandidates {
            let currentTotal = estimateTokens(for: messages) + extraOverhead
            if !alwaysClearStale && currentTotal <= targetMaxTokens { break }

            let idx = cand.msgIdx
            let original = messages[idx].content
            let blocks = extractToolResponseBlocks(from: original)
            guard !blocks.isEmpty else { continue }
            let pairedCalls = (idx > 0) ? (callsByMsgIndex[idx - 1] ?? []) : []

            var changed = false
            let rebuiltParts: [String] = blocks.enumerated().map { (blockIdx, block) in
                var attrs: [String] = []
                if !block.name.isEmpty { attrs.append("name=\"\(block.name)\"") }
                if !block.id.isEmpty { attrs.append("id=\"\(block.id)\"") }
                let openTag = attrs.isEmpty ? "<tool_response>" : "<tool_response \(attrs.joined(separator: " "))>"
                guard block.body.utf8.count > 300 else {
                    return "\(openTag)\n\(block.body)\n</tool_response>"
                }
                let meta: CallMeta? = {
                    if !block.id.isEmpty, let matched = pairedCalls.first(where: { $0.id == block.id }) {
                        return matched.meta
                    }
                    if blockIdx < pairedCalls.count { return pairedCalls[blockIdx].meta }
                    return nil
                }()
                if let meta, meta.name == "workspace_read_file",
                   let p = meta.path.map(normalizedPath),
                   normalizedProtected.contains(p) {
                    return "\(openTag)\n\(block.body)\n</tool_response>"
                }
                let stub = formatStub(name: block.name, meta: meta, body: block.body, superseded: false)
                if stub.utf8.count < block.body.utf8.count {
                    changed = true
                    clearedCount += 1
                    return "\(openTag)\n\(stub)\n</tool_response>"
                }
                return "\(openTag)\n\(block.body)\n</tool_response>"
            }

            if changed {
                messages[idx] = .user(rebuiltParts.joined(separator: "\n"))
            }
        }

        guard clearedCount > 0 else { return nil }
        let tokensAfter = estimateTokens(for: messages) + extraOverhead
        return MicroCompactResult(
            clearedCount: clearedCount,
            supersededCount: supersededCount,
            tokensBefore: tokensBefore,
            tokensAfter: tokensAfter
        )
    }

    struct ToolTrimResult: Equatable, Sendable {
        let trimmedCount: Int
        let tokensBefore: Int
        let tokensAfter: Int
    }

    /// Safety net for mid-turn context overflows when compaction alone cannot shrink the active
    /// conversation below threshold (for example, right after turn-start compaction when a single
    /// tool round brings in more tokens than fit). Trims older `<tool_response>` messages first,
    /// then trims the newest tool response proportionally so the next round has room to answer.
    @discardableResult
    static func trimOversizedToolResponses(
        in messages: inout [LLMMessage],
        contextWindow: Int,
        settings: Settings? = nil,
        overheadTokens: Int = 0,
        targetMaxOverride: Int? = nil
    ) -> ToolTrimResult? {
        let window = max(4096, contextWindow)
        let effective = settings ?? Settings.defaults(forContextWindow: window)
        let extraOverhead = max(0, overheadTokens)
        let defaultTarget = max(1024, window - effective.reserveTokens)
        let targetMaxTokens = targetMaxOverride.map { max(1024, min($0, defaultTarget)) } ?? defaultTarget
        let tokensBefore = estimateTokens(for: messages) + extraOverhead
        guard tokensBefore > targetMaxTokens else { return nil }

        let toolIndices = messages.indices.filter { isToolResponseMessage(messages[$0]) }
        guard !toolIndices.isEmpty else { return nil }

        var trimmedCount = 0
        // Trim oldest tool responses down to a short stub first, preserving the newest round longest.
        for (pos, idx) in toolIndices.enumerated() {
            let currentTotal = estimateTokens(for: messages) + extraOverhead
            guard currentTotal > targetMaxTokens else { break }

            let isNewest = (pos == toolIndices.count - 1)
            let msgTokens = estimateTokens(for: messages[idx])
            let excessTokens = currentTotal - targetMaxTokens
            let desiredTokens: Int
            if !isNewest {
                desiredTokens = min(msgTokens, 320)
            } else {
                desiredTokens = max(512, msgTokens - excessTokens - 256)
            }
            guard desiredTokens < msgTokens else { continue }

            let desiredBytes = max(512, desiredTokens * 2)
            let original = messages[idx].content
            let blocks = extractToolResponseBlocks(from: original)
            let rebuilt: String
            if blocks.isEmpty {
                let (trimmed, didTrim) = trimToolPayload(original, toolName: "", maxBytes: desiredBytes)
                guard didTrim else { continue }
                rebuilt = trimmed
            } else {
                let perBlockBytes = max(512, desiredBytes / max(1, blocks.count))
                var didAnyTrim = false
                let parts: [String] = blocks.map { block in
                    let (trimmedBody, didTrim) = trimToolPayload(block.body, toolName: block.name, maxBytes: perBlockBytes)
                    if didTrim { didAnyTrim = true }
                    var attrs: [String] = []
                    if !block.name.isEmpty { attrs.append("name=\"\(block.name)\"") }
                    if !block.id.isEmpty { attrs.append("id=\"\(block.id)\"") }
                    let openTag = attrs.isEmpty ? "<tool_response>" : "<tool_response \(attrs.joined(separator: " "))>"
                    return "\(openTag)\n\(trimmedBody)\n</tool_response>"
                }
                guard didAnyTrim else { continue }
                rebuilt = parts.joined(separator: "\n")
            }

            if rebuilt.utf8.count < original.utf8.count {
                messages[idx] = .user(rebuilt)
                trimmedCount += 1
            }
        }

        guard trimmedCount > 0 else { return nil }
        let tokensAfter = estimateTokens(for: messages) + extraOverhead
        return ToolTrimResult(
            trimmedCount: trimmedCount,
            tokensBefore: tokensBefore,
            tokensAfter: tokensAfter
        )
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

    /// Head-and-tail truncation for tool results inside compaction summarization input
    /// so the summarizer sees both the opening context and trailing errors/conclusions.
    static func truncateToolResult(_ text: String, maxChars: Int = toolResultMaxChars) -> String {
        let cap = max(1, maxChars)
        guard text.count > cap else { return text }
        guard cap >= 96 else { return String(text.prefix(cap)) }
        let approxMarkerLen = 48
        let keepTotal = max(32, cap - approxMarkerLen)
        let headChars = max(16, (keepTotal * 60) / 100)
        let tailChars = max(16, keepTotal - headChars)
        guard headChars + tailChars < text.count else {
            return String(text.prefix(cap))
        }
        let omitted = max(1, text.count - headChars - tailChars)
        return "\(String(text.prefix(headChars)))\n\n[... \(omitted) more characters truncated]\n\n\(String(text.suffix(tailChars)))"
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
                    let written = ChatMessageOrigin.shared.userText(of: msg.content)
                    let text = (written ?? msg.content).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        blocks.append("\(written == nil ? "[Reminder]" : "[User]"): \(text)")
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

    /// Parses top-level `<tool_response ...>\n...\n</tool_response>` blocks without being fooled
    /// by literal `</tool_response>` text inside file reads, search results, or git diffs.
    private static func extractToolResponseBlocks(from raw: String) -> [(name: String, id: String, body: String)] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<tool_response"), trimmed.hasSuffix("</tool_response>") else {
            return []
        }
        let nameRegex = try? NSRegularExpression(pattern: #"\bname="([^"]*)""#)
        let idRegex = try? NSRegularExpression(pattern: #"\bid="([^"]*)""#)

        let separator = "</tool_response>\n<tool_response"
        var chunks: [String] = []
        var cursor = trimmed.startIndex
        while cursor < trimmed.endIndex {
            if let hit = trimmed.range(of: separator, range: cursor..<trimmed.endIndex) {
                let closeEnd = trimmed.index(hit.lowerBound, offsetBy: "</tool_response>".count)
                chunks.append(String(trimmed[cursor..<closeEnd]))
                cursor = trimmed.index(after: closeEnd)
            } else {
                chunks.append(String(trimmed[cursor..<trimmed.endIndex]))
                break
            }
        }

        var result: [(name: String, id: String, body: String)] = []
        result.reserveCapacity(chunks.count)
        for chunk in chunks {
            guard chunk.hasPrefix("<tool_response"),
                  chunk.hasSuffix("</tool_response>"),
                  let gt = chunk.firstIndex(of: ">") else {
                return []
            }
            let attrStart = chunk.index(chunk.startIndex, offsetBy: "<tool_response".count)
            let attrStr = String(chunk[attrStart..<gt])
            let attrNS = attrStr as NSString
            let attrRange = NSRange(location: 0, length: attrNS.length)
            let name: String = {
                guard let hit = nameRegex?.firstMatch(in: attrStr, range: attrRange),
                      hit.range(at: 1).location != NSNotFound else { return "" }
                return attrNS.substring(with: hit.range(at: 1))
            }()
            let id: String = {
                guard let hit = idRegex?.firstMatch(in: attrStr, range: attrRange),
                      hit.range(at: 1).location != NSNotFound else { return "" }
                return attrNS.substring(with: hit.range(at: 1))
            }()
            let bodyStart = chunk.index(after: gt)
            let bodyEnd = chunk.index(chunk.endIndex, offsetBy: -"</tool_response>".count)
            guard bodyStart <= bodyEnd else { return [] }
            let body = String(chunk[bodyStart..<bodyEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            result.append((name, id, body))
        }
        return result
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

    /// Strips any existing `<read-files>`, `<modified-files>`, `<user-messages>`, `<pinned-documents>`, or `<work-state>` tags before appending fresh deterministic ones.
    static func stripFileOperationsXML(from text: String) -> String {
        var cleaned = text
        for tag in ["read-files", "modified-files", "user-messages", "pinned-documents", "work-state"] {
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
        contextWindow: Int,
        activeUserRequest: String? = nil
    ) -> [LLMMessage] {
        // Reserve ~40% of context window for system prompt, previous summary, and output summary.
        let maxSerializedChars = max(2048, Int(Double(max(4096, contextWindow)) * 0.55 * 3.5))
        let serialized = serializeConversation(messagesToSummarize, maxTotalChars: maxSerializedChars)
        var prompt = "<conversation>\n\(serialized)\n</conversation>\n\n"
        if let prev = previousSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
            let cleanPrev = stripFileOperationsXML(from: prev)
            prompt += "<previous-summary>\n\(cleanPrev)\n</previous-summary>\n\n"
        }
        if let active = activeUserRequest?.trimmingCharacters(in: .whitespacesAndNewlines), !active.isEmpty {
            let clipped = active.count > 1000 ? String(active.prefix(1000)) + "..." : active
            prompt += "<active-user-request>\n\(clipped)\n</active-user-request>\n\n"
        }
        if let prev = previousSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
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

    /// Cleans the model's raw summary output and appends deterministic `<user-messages>`, `<pinned-documents>`, `<work-state>`, `<read-files>`, and `<modified-files>` blocks.
    static func finalizeSummary(
        rawModelOutput: String,
        previousSummary: String?,
        fileOps: FileOperations,
        userMessagesBlock: String? = nil,
        pinnedDocumentsBlock: String? = nil,
        workStateBlock: String? = nil
    ) -> (summary: String, readFiles: [String], modifiedFiles: [String]) {
        let stripped = ServeToolCodec.stripFramingTokens(
            from: ThinkStreamFilter.stripThinkBlocks(rawModelOutput)
        )
        var base = stripFileOperationsXML(from: stripped)
        if base.isEmpty {
            if let prev = previousSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
                base = stripFileOperationsXML(from: prev)
            } else {
                base = "## Earlier Completed Work\nContinue the active conversation from the recent messages below."
            }
        }
        var extraBlocks: [String] = []
        for rawBlock in [userMessagesBlock, pinnedDocumentsBlock, workStateBlock] {
            if let block = rawBlock?.trimmingCharacters(in: .whitespacesAndNewlines), !block.isEmpty {
                extraBlocks.append(block)
            }
        }
        let extraSuffix = extraBlocks.isEmpty ? "" : "\n\n" + extraBlocks.joined(separator: "\n\n")
        let (readFiles, modifiedFiles) = fileOps.computeLists()
        let full = base + extraSuffix + formatFileOperationsXML(readFiles: readFiles, modifiedFiles: modifiedFiles)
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
