import Foundation
import LLM
#if ANTSTRIDE
import CAntStride
#endif

/// The one place where the CLI calls Ant Stride, the precompiled library that decides the steps of a chat with
/// tools. Calls cross `antstride.h` as JSON. The library reads no files and opens no connections: the CLI does
/// what it asks for, after the usual permissions. A build without the library runs the CLI's own tool loop.
enum HarnessEngine {
    #if ANTSTRIDE
    static let hasCompiledLibrary = true
    #else
    static let hasCompiledLibrary = false
    #endif

    /// Whether the harness backend is linked in this build.
    static var isAvailable: Bool { hasCompiledLibrary }

    /// Active whenever the compiled harness library is linked (`-DANTSTRIDE`).
    static var isHarnessEnabled: Bool { hasCompiledLibrary }

    // MARK: - C ABI Session Handle

    final class Session: Policy, @unchecked Sendable {
        private var handle: OpaquePointer?
        private var lastKnownConvo: [Message]
        private var lastKnownTurnStartIndex: Int
        private let simulatedFailureReason: String?

        /// Opens a turn or background-check session through `antstride_session_open`.
        init?(options: SessionOpenOptions) {
            switch options {
            case .turn(let cfg, let initialConvo, _):
                self.lastKnownConvo = initialConvo
                self.lastKnownTurnStartIndex = cfg.initialTurnStartIndex
            case .check(let cfg):
                self.lastKnownConvo = cfg.initialConvo
                self.lastKnownTurnStartIndex = cfg.preTurnStartIndex
            }
            self.simulatedFailureReason = nil

            #if ANTSTRIDE
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(options) else { return nil }
            var out: OpaquePointer? = nil
            let status: Int32 = data.withUnsafeBytes { raw in
                let ptr = raw.baseAddress?.assumingMemoryBound(to: CChar.self)
                return antstride_session_open(ptr, data.count, &out)
            }
            guard status == 0, let out else { return nil }
            self.handle = out
            #else
            return nil
            #endif
        }

        /// Test-only initializer simulating a failed C call so error recovery can be unit-tested.
        init(simulatedFailure detail: String, initialConvo: [Message], turnStartIndex: Int) {
            self.handle = nil
            self.lastKnownConvo = initialConvo
            self.lastKnownTurnStartIndex = turnStartIndex
            self.simulatedFailureReason = detail
        }

        deinit {
            close()
        }

        func close() {
            #if ANTSTRIDE
            if let h = handle {
                antstride_session_close(h)
                handle = nil
            }
            #else
            handle = nil
            #endif
        }

        private func errorFinish(detail: String) -> Action {
            let recovered = turnState()
            let keptConvo = (recovered?.convo.isEmpty == false) ? recovered!.convo : lastKnownConvo
            let keptStart = recovered?.turnStartIndex ?? lastKnownTurnStartIndex
            let promptTokens = recovered?.currentPromptTokens ?? 0
            let totalGenerated = recovered?.currentTotalCompletionTokens ?? 0
            let didCompact = recovered?.compactedSinceLastPrompt ?? false
            let msg = "Error: harness library call failed (\(detail)). Your work so far has been kept in the chat."
            return .finish(Finish(
                reply: msg,
                messages: keptConvo,
                turnStartIndex: keptStart,
                didCompact: didCompact,
                outcome: "error",
                reason: detail,
                loopChannel: nil,
                loopSnippet: nil,
                loopRepeatCount: nil,
                loopPeriodBytes: nil,
                finalPromptTokens: promptTokens,
                totalGeneratedTokens: totalGenerated
            ))
        }

        func next(after event: Event) -> Action {
            if let sim = simulatedFailureReason {
                return errorFinish(detail: sim)
            }
            if case .compacted(let outcome) = event, outcome.didShrink, !outcome.messages.isEmpty {
                lastKnownConvo = outcome.messages
                if let idx = outcome.newTurnStartIndex {
                    lastKnownTurnStartIndex = idx
                }
            }

            #if ANTSTRIDE
            guard let h = handle else {
                return errorFinish(detail: "session_closed")
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(event) else {
                return errorFinish(detail: "encode_error")
            }
            var actionPtr: UnsafeMutablePointer<CChar>? = nil
            var actionLen: Int = 0
            let status: Int32 = data.withUnsafeBytes { raw in
                let ptr = raw.baseAddress?.assumingMemoryBound(to: CChar.self)
                return antstride_session_next(h, ptr, data.count, &actionPtr, &actionLen)
            }
            defer { antstride_free(actionPtr) }
            guard status == 0 else {
                return errorFinish(detail: "abi_status_\(status)")
            }
            guard let actionPtr, actionLen > 0,
                  let decoded = try? JSONDecoder().decode(Action.self, from: Data(bytes: actionPtr, count: actionLen)) else {
                return errorFinish(detail: "decode_error")
            }
            if case .modelCall(let req) = decoded, !req.messages.isEmpty {
                lastKnownConvo = req.messages
            }
            return decoded
            #else
            return errorFinish(detail: "library_unavailable")
            #endif
        }

        func turnState() -> TurnStateSnapshot? {
            #if ANTSTRIDE
            guard let h = handle else { return nil }
            var statePtr: UnsafeMutablePointer<CChar>? = nil
            var stateLen: Int = 0
            let status = antstride_session_state(h, &statePtr, &stateLen)
            defer { antstride_free(statePtr) }
            guard status == 0, let statePtr, stateLen > 0 else { return nil }
            return try? JSONDecoder().decode(TurnStateSnapshot.self, from: Data(bytes: statePtr, count: stateLen))
            #else
            return nil
            #endif
        }
    }

    static func openTurnSession(
        config: TurnConfig,
        initialConvo: [Message],
        askBack: AskBackState
    ) -> Session? {
        Session(options: .turn(config: config, initialConvo: initialConvo, askBack: askBack))
    }

    static func openCheckSession(config: CheckConfig) -> Session? {
        Session(options: .check(config: config))
    }

    // MARK: - Low-level C ABI Invocation

    private static func invokeCall<T: Decodable>(_ call: StatelessCall, as type: T.Type) -> T? {
        #if ANTSTRIDE
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(call) else { return nil }
        var outPtr: UnsafeMutablePointer<CChar>? = nil
        var outLen: Int = 0
        let status: Int32 = data.withUnsafeBytes { raw in
            let ptr = raw.baseAddress?.assumingMemoryBound(to: CChar.self)
            return antstride_call(ptr, data.count, &outPtr, &outLen)
        }
        defer { antstride_free(outPtr) }
        guard status == 0, let outPtr, outLen > 0 else { return nil }
        return try? JSONDecoder().decode(T.self, from: Data(bytes: outPtr, count: outLen))
        #else
        return nil
        #endif
    }

    private struct TextAnswer: Decodable { let text: String }
    private struct OptionalTextAnswer: Decodable { let text: String? }
    private struct BoolAnswer: Decodable { let value: Bool }
    private struct IntAnswer: Decodable { let value: Int }
    private struct TierAnswer: Decodable { let tier: String }
    private struct PathsAnswer: Decodable { let paths: [String] }
    private struct BatchSpecAnswer: Decodable { let specs: [ToolSpecAnswer] }

    // MARK: - File Checks & Build Info

    static func checkFile(path: String, before: String, after: String) -> (problems: [String], words: Int?) {
        #if ANTSTRIDE
        struct Request: Encodable { let path: String; let before: String; let after: String }
        struct Answer: Decodable { let problems: [String]; let words: Int? }
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(Request(path: path, before: before, after: after)) else {
            return ([], nil)
        }
        var outPtr: UnsafeMutablePointer<CChar>? = nil
        var outLen: Int = 0
        let status: Int32 = data.withUnsafeBytes { raw in
            let ptr = raw.baseAddress?.assumingMemoryBound(to: CChar.self)
            return antstride_check_file(ptr, data.count, &outPtr, &outLen)
        }
        defer { antstride_free(outPtr) }
        guard status == 0, let outPtr, outLen > 0,
              let ans = try? JSONDecoder().decode(Answer.self, from: Data(bytes: outPtr, count: outLen)) else {
            return ([], nil)
        }
        return (ans.problems, ans.words)
        #else
        return ([], nil)
        #endif
    }

    // MARK: - Stateless Prompt, Tool, Budget, and Formatting Calls

    static func writableWorkspaceNote() -> String {
        invokeCall(.writableWorkspaceNote, as: TextAnswer.self)?.text
            ?? "Workspace is writable. Make changes with the tools."
    }

    static func formatWritableFolderNote(shortPath: String, gitBranch: String?) -> String {
        if let ans = invokeCall(.formatWritableFolderNote(shortPath: shortPath, gitBranch: gitBranch), as: TextAnswer.self) {
            return ans.text
        }
        let branchSuffix = gitBranch.map { " on branch \($0)" } ?? ""
        return "Connected folder (writable): \(shortPath)\(branchSuffix)."
    }

    static func formatWorkspaceProfile(
        kindDisplayLabel: String,
        isCode: Bool,
        isObsidianVault: Bool,
        topEntries: [String],
        allFiles: [String],
        folders: [String],
        detectedCommands: [(label: String, command: String)],
        notableNotes: [(path: String, words: Int)],
        noteCount: Int,
        totalSampledFiles: Int
    ) -> String? {
        invokeCall(.formatWorkspaceProfile(
            kindDisplayLabel: kindDisplayLabel,
            isCode: isCode,
            isObsidianVault: isObsidianVault,
            topEntries: topEntries,
            allFiles: allFiles,
            folders: folders,
            detectedCommands: detectedCommands.map { LabeledCommand(label: $0.label, command: $0.command) },
            notableNotes: notableNotes.map { NoteWords(path: $0.path, words: $0.words) },
            noteCount: noteCount,
            totalSampledFiles: totalSampledFiles
        ), as: TextAnswer.self)?.text
    }

    static func foldingBudget(modelID: String, contextWindow: Int) -> FoldSweetSpot? {
        invokeCall(.foldingBudget(modelID: modelID, contextWindow: contextWindow), as: FoldSweetSpot.self)
    }

    static func compactReadPayload(_ json: String, tool: String, readsInStep: Int) -> String {
        invokeCall(.compactReadPayload(json: json, tool: tool, readsInStep: readsInStep), as: TextAnswer.self)?.text ?? json
    }

    static func shortenedTools(_ tools: [ServeToolDefinition]) -> [ServeToolDefinition] {
        guard !tools.isEmpty else { return tools }
        let inputs: [ToolSpecInput] = tools.map { tool in
            let timeoutDesc: String? = {
                guard tool.name == "workspace_run",
                      case .object(let obj)? = tool.parameters,
                      case .object(let props)? = obj["properties"],
                      case .object(let timeoutObj)? = props["timeout_seconds"],
                      case .string(let desc)? = timeoutObj["description"] else {
                    return nil
                }
                return desc
            }()
            return ToolSpecInput(name: tool.name, runTimeoutDescription: timeoutDesc)
        }
        guard let ans = invokeCall(.shortToolSpecs(tools: inputs), as: BatchSpecAnswer.self) else {
            return tools
        }
        let byName = Dictionary(uniqueKeysWithValues: ans.specs.map { ($0.name, $0) })
        return tools.compactMap { tool in
            guard let info = byName[tool.name] else { return tool }
            if info.omit { return nil }
            guard let spec = info.spec,
                  let params = ToolJSONValue.parsePreservingNumbers(Data(spec.parametersJSON.utf8)) else {
                return tool
            }
            let note = tool.name == WorkspaceRunner.toolName ? WindowsShell.note : ""
            return ServeToolDefinition(name: tool.name, description: spec.description + note, parameters: params)
        }
    }

    static func shouldCompactBeforeTurn(estimatedTokens: Int, modelID: String, contextWindow: Int) -> Bool {
        invokeCall(.shouldCompactBeforeTurn(
            estimatedTokens: estimatedTokens,
            modelID: modelID,
            contextWindow: contextWindow
        ), as: BoolAnswer.self)?.value ?? false
    }

    static func formatFileSummary(_ files: [String]) -> String {
        invokeCall(.formatFileSummary(files: files), as: TextAnswer.self)?.text
            ?? CLIHarnessFormatting.list(files)
    }

    static func formatCorrectionBanner(
        files: [String],
        changes: [ValueChange],
        unsure: [UnsureItem]
    ) -> String {
        invokeCall(.formatCorrectionBanner(files: files, changes: changes, unsure: unsure), as: TextAnswer.self)?.text
            ?? "Updated \(CLIHarnessFormatting.list(files))."
    }

    static func formatUnsureBanner(
        files: [String],
        unsure: [UnsureItem]
    ) -> String {
        invokeCall(.formatUnsureBanner(files: files, unsure: unsure), as: TextAnswer.self)?.text
            ?? "Kept the first result for \(CLIHarnessFormatting.list(files))."
    }

    static func formatConversationCorrectionNote(
        files: [String],
        changes: [ValueChange]
    ) -> String {
        invokeCall(.formatConversationCorrectionNote(files: files, changes: changes), as: TextAnswer.self)?.text
            ?? "A follow-up check updated \(CLIHarnessFormatting.list(files))."
    }

    static func inferModelTier(modelID: String, contextWindow: Int) -> BasicToolLoopGuard.ModelTier {
        guard let ans = invokeCall(.inferModelTier(modelID: modelID, contextWindow: contextWindow), as: TierAnswer.self) else {
            return BasicToolLoopGuard.inferTier(modelID: modelID, contextWindow: contextWindow)
        }
        switch ans.tier {
        case "small": return .small
        case "large": return .large
        default: return .medium
        }
    }

    static func reasoningBudgetTokens(modelID: String, contextWindow: Int, used: Int) -> Int {
        if let ans = invokeCall(.reasoningBudgetTokens(modelID: modelID, contextWindow: contextWindow, used: used), as: IntAnswer.self) {
            return ans.value
        }
        let left = contextWindow - used
        return max(2_000, left - max(5_000, contextWindow / 4))
    }

    static func toolEffort(modelID: String) -> String? {
        invokeCall(.toolEffort(modelID: modelID), as: OptionalTextAnswer.self)?.text
    }

    static func roomAfterFold(contextWindow: Int, roundTokens: Int, toolCount: Int) -> Int {
        invokeCall(.roomAfterFold(
            contextWindow: contextWindow,
            roundTokens: roundTokens,
            toolCount: toolCount
        ), as: IntAnswer.self)?.value ?? 0
    }

    // MARK: - Pinned-Document Preloading & Folding Calls

    /// Reads the documents a conversation names, through `WorkspaceScope`, because the library reads no files.
    private static func preloadPinnedFiles(
        workspace: WorkspaceScope?,
        messages: [Message],
        previousSummary: String?,
        commandChangedByCallId: [String: [String]]
    ) -> [String: PreloadedFile] {
        guard let scope = workspace else { return [:] }
        guard let initial = invokeCall(.pinnedInitialCandidates(
            messages: messages,
            previousSummary: previousSummary,
            commandChangedByCallId: commandChangedByCallId
        ), as: PathsAnswer.self)?.paths, !initial.isEmpty else {
            return [:]
        }

        var preloaded: [String: PreloadedFile] = [:]
        var attempted: Set<String> = []
        var frontier: [String: String] = [:]

        func tryLoad(_ paths: [String]) {
            for rel in paths {
                guard attempted.insert(rel).inserted else { continue }
                if let loaded = scope.readTextForContext(path: rel, maxBytes: 512_000) {
                    let entry = PreloadedFile(relativePath: loaded.relativePath, content: loaded.content)
                    preloaded[rel] = entry
                    preloaded[loaded.relativePath] = entry
                    if frontier[loaded.relativePath] == nil {
                        frontier[loaded.relativePath] = loaded.content
                    }
                }
            }
        }

        tryLoad(initial)
        // Resolve linked documents up to 5 links away.
        for _ in 0..<5 where !frontier.isEmpty {
            let batch = frontier
            frontier = [:]
            guard let linked = invokeCall(.pinnedLinkedCandidates(files: batch), as: PathsAnswer.self)?.paths,
                  !linked.isEmpty else {
                break
            }
            tryLoad(linked)
        }
        return preloaded
    }

    static func runBetweenTurns(
        messages: [Message],
        modelID: String,
        contextWindow: Int,
        reason: String,
        hasCustomInstructions: Bool,
        fastOnly: Bool,
        knownTokensBefore: Int?,
        previousSummary: String?,
        previousReadFiles: [String],
        previousModifiedFiles: [String],
        editHistoryEntries: [String],
        commandChangedByCallId: [String: [String]],
        existingArtifacts: [ArtifactDescriptor],
        hasArtifactStore: Bool,
        messageOrigins: [String: String],
        workspace: WorkspaceScope?
    ) -> TurnFoldDecision {
        let preloaded = preloadPinnedFiles(
            workspace: workspace,
            messages: messages,
            previousSummary: previousSummary,
            commandChangedByCallId: commandChangedByCallId
        )
        return invokeCall(.runBetweenTurns(
            messages: messages,
            modelID: modelID,
            contextWindow: contextWindow,
            reason: reason,
            hasCustomInstructions: hasCustomInstructions,
            fastOnly: fastOnly,
            knownTokensBefore: knownTokensBefore,
            previousSummary: previousSummary,
            previousReadFiles: previousReadFiles,
            previousModifiedFiles: previousModifiedFiles,
            editHistoryEntries: editHistoryEntries,
            commandChangedByCallId: commandChangedByCallId,
            existingArtifacts: existingArtifacts,
            hasArtifactStore: hasArtifactStore,
            messageOrigins: messageOrigins,
            hasWorkspace: workspace != nil,
            preloadedFiles: preloaded
        ), as: TurnFoldDecision.self) ?? (fastOnly ? .noOp : .needSemantic)
    }

    static func runActiveFold(
        input: ActiveFoldInput,
        heldFold: FoldHoldState,
        workspace: WorkspaceScope?
    ) -> ActiveFoldOutcome? {
        let preloaded = preloadPinnedFiles(
            workspace: workspace,
            messages: input.messages,
            previousSummary: input.previousSummary,
            commandChangedByCallId: input.commandChangedByCallId
        )
        return invokeCall(.runActiveFold(
            input: input,
            heldFold: heldFold,
            hasWorkspace: workspace != nil,
            preloadedFiles: preloaded
        ), as: ActiveFoldOutcome.self)
    }

    static func buildSemanticRetentionBlocks(
        messagesToSummarize: [Message],
        previousSummary: String?,
        modelID: String,
        contextWindow: Int,
        editHistoryEntries: [String],
        commandChangedByCallId: [String: [String]],
        existingArtifacts: [ArtifactDescriptor],
        hasArtifactStore: Bool,
        messageOrigins: [String: String],
        workspace: WorkspaceScope?
    ) -> SemanticRetentionBlocks {
        let preloaded = preloadPinnedFiles(
            workspace: workspace,
            messages: messagesToSummarize,
            previousSummary: previousSummary,
            commandChangedByCallId: commandChangedByCallId
        )
        return invokeCall(.buildSemanticRetentionBlocks(
            messagesToSummarize: messagesToSummarize,
            previousSummary: previousSummary,
            modelID: modelID,
            contextWindow: contextWindow,
            editHistoryEntries: editHistoryEntries,
            commandChangedByCallId: commandChangedByCallId,
            existingArtifacts: existingArtifacts,
            hasArtifactStore: hasArtifactStore,
            messageOrigins: messageOrigins,
            hasWorkspace: workspace != nil,
            preloadedFiles: preloaded
        ), as: SemanticRetentionBlocks.self) ?? SemanticRetentionBlocks(
            userMessagesBlock: "",
            pinnedDocumentsBlock: "",
            workStateBlock: "",
            artifactsToStore: []
        )
    }

    static func compactDeterministic(
        messages: [Message],
        modelID: String,
        contextWindow: Int,
        mode: FoldMode,
        previousSummary: String?,
        previousReadFiles: [String],
        previousModifiedFiles: [String],
        activeRequest: String?,
        omitActiveRequest: Bool,
        editHistoryEntries: [String],
        commandChangedByCallId: [String: [String]],
        existingArtifacts: [ArtifactDescriptor],
        hasArtifactStore: Bool,
        overheadTokens: Int,
        force: Bool,
        messageOrigins: [String: String],
        workspace: WorkspaceScope?
    ) -> CompactDeterministicAnswer? {
        let preloaded = preloadPinnedFiles(
            workspace: workspace,
            messages: messages,
            previousSummary: previousSummary,
            commandChangedByCallId: commandChangedByCallId
        )
        return invokeCall(.compactDeterministic(
            messages: messages,
            modelID: modelID,
            contextWindow: contextWindow,
            mode: mode,
            previousSummary: previousSummary,
            previousReadFiles: previousReadFiles,
            previousModifiedFiles: previousModifiedFiles,
            activeRequest: activeRequest,
            omitActiveRequest: omitActiveRequest,
            editHistoryEntries: editHistoryEntries,
            commandChangedByCallId: commandChangedByCallId,
            existingArtifacts: existingArtifacts,
            hasArtifactStore: hasArtifactStore,
            overheadTokens: overheadTokens,
            force: force,
            messageOrigins: messageOrigins,
            hasWorkspace: workspace != nil,
            preloadedFiles: preloaded
        ), as: CompactDeterministicAnswer.self)
    }
}
