import Foundation
import LLM

/// Shared async CLI driver that executes `HarnessEngine.Action`s emitted by a synchronous
/// `HarnessEngine.Policy` (backed by the Ant Stride C ABI) for both foreground remote turns
/// and background checks.
///
/// Owns zero harness prompts or decision thresholds: it performs HTTP streaming, reconnect backoff,
/// local tool execution, offloading, compaction wiring, workspace switching, and optional terminal
/// status callbacks, then feeds each `HarnessEngine.Event` back into the policy.
enum HarnessDriver {
    struct ServerTarget: Sendable {
        let baseURL: String
        let place: String
        let modelSpec: String
        let modelID: String
        let backendName: String
        let contextWindow: Int
        let supportsAllowedTools: Bool
        let latestUserImages: [ChatImageAttachments.DetectedImage]
    }

    struct ModelCallUI {
        let onStartStep: (Int, Bool) async throws -> (supportsAllowedTools: Bool, contextWindow: Int)
        let onPhase: @Sendable (String) -> Void
        let onReasoningDelta: @Sendable (String) -> Void
        let onContentDelta: @Sendable (String) -> Void
        let onReconnectWait: (Double, Double) async throws -> (supportsAllowedTools: Bool, contextWindow: Int)
        let onFinishStep: (ServeChatClient.StreamResult, GenerationLoopDetector.Detection?) -> Double
        let onEmitStepEnd: (HarnessEngine.StepEnd) -> Void
        let onStepError: () -> Void
    }

    struct ToolCallUI {
        let onBeginTool: (ParsedToolCall) -> (willRun: @Sendable () -> Void, didRun: @Sendable () -> Void)
        let onEndTool: (ParsedToolCall) -> Void
        let onCommitTool: (ParsedToolCall, ToolExecutionResult, String) -> Void
        let onCommandChangedFiles: (ParsedToolCall, [String]?) -> Void
    }

    struct Hooks {
        var target: ServerTarget
        let toolDefs: [ServeToolDefinition]
        var activeExecutor: ToolExecutor
        let reconnectEnabled: Bool
        let isCancelled: @Sendable () -> Bool
        let isBudgetExceeded: @Sendable () -> Bool
        let onResetClock: () -> Void
        let onSwitchWorkspace: (String?, [String]) -> ToolExecutor?
        let onCompact: (HarnessEngine.CompactRequest) async -> HarnessEngine.CompactionOutcome
        let onShowStatus: (HarnessEngine.StatusKind, String) -> Void
        var onCompactingStatus: ((String) -> Void)? = nil
        let onWriteStdout: (String) -> Void
        var onHostQuery: ((HarnessEngine.HostQuery) -> HarnessEngine.HostQueryResult)? = nil
        let modelUI: ModelCallUI?
        let toolUI: ToolCallUI?
    }

    struct RunResult {
        let finish: HarnessEngine.Finish
        let lastStreamResult: ServeChatClient.StreamResult?
        let lastLoopDetection: GenerationLoopDetector.Detection?
        let firstStepTtftMs: Double?
        let supportsAllowedTools: Bool
        let latestContextWindow: Int
    }

    static func run<P: HarnessEngine.Policy>(
        policy: inout P,
        hooks initialHooks: Hooks
    ) async throws -> RunResult {
        var hooks = initialHooks
        var supportsAllowedTools = hooks.target.supportsAllowedTools
        var latestContextWindow = hooks.target.contextWindow
        var lastStreamResult: ServeChatClient.StreamResult? = nil
        var lastLoopDetection: GenerationLoopDetector.Detection? = nil
        var firstStepTtftMs: Double? = nil
        var cachedToolResults: [String: (call: ParsedToolCall, result: ToolExecutionResult)] = [:]
        var currentUserRequest = ""

        var event: HarnessEngine.Event = .start
        while true {
            let action = policy.next(after: event)
            switch action {
            case .modelCall(let req):
                if hooks.isCancelled() {
                    event = .stopped(reason: "interrupted")
                    continue
                }
                if hooks.isBudgetExceeded() {
                    event = .stopped(reason: "budget")
                    continue
                }
                let stepToolDefs: [ServeToolDefinition] = {
                    guard let filter = req.toolFilter else { return hooks.toolDefs }
                    let allowed = Set(filter)
                    return hooks.toolDefs.filter { allowed.contains($0.name) }
                }()
                let llmMessages = req.messages.map(\.llmMessage)
                if let latestUser = req.messages.reversed().first(where: {
                    $0.role == "user"
                        && !$0.content.hasPrefix("<tool_response")
                        && !LocalContextEngine.isSyntheticSummaryMessage($0.content)
                        && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }) {
                    currentUserRequest = String(latestUser.content.prefix(1_200))
                }
                let wireMsgs = ServeChatClient.toWireMessages(
                    llmMessages,
                    latestUserImages: req.includeTurnImages ? hooks.target.latestUserImages : []
                )

                if let ui = hooks.modelUI {
                    let meta = try await ui.onStartStep(req.stepIndex, req.isSynthesisRound)
                    if meta.supportsAllowedTools { supportsAllowedTools = true }
                    if meta.contextWindow > 0 { latestContextWindow = meta.contextWindow }
                    if hooks.isCancelled() {
                        event = .stopped(reason: "interrupted")
                        continue
                    }
                }

                let stepLoopDetector = GenerationLoopDetector()
                let thinkingLimit = ThinkingLimit(
                    isEnabled: req.thinkingLimitEnabled,
                    tokens: req.thinkingLimitTokens
                )
                let modelUI = hooks.modelUI
                let isCancelledFn = hooks.isCancelled
                let isBudgetFn = hooks.isBudgetExceeded
                let onPhaseCb = modelUI?.onPhase
                let onReasoningCb = modelUI?.onReasoningDelta
                let onContentCb = modelUI?.onContentDelta
                var onLoopCb: (@Sendable (GenerationLoopDetector.Detection) -> Void)? = nil
                if modelUI == nil {
                    onLoopCb = { _ in }
                }

                var reconnectDeadline: Date? = nil
                var reconnectAttempts = 0
                let maxReconnectAttempts = 5
                let reconnectBackoffSeconds: [Double] = [1.0, 2.0, 4.0, 6.0, 8.0]
                var completedStream: ServeChatClient.StreamResult? = nil

                while completedStream == nil {
                    do {
                        completedStream = try await ServeChatClient.streamCompletion(
                            baseURL: hooks.target.baseURL,
                            modelSpec: hooks.target.modelSpec,
                            messages: wireMsgs,
                            tools: stepToolDefs,
                            toolChoice: req.toolChoice,
                            mustCallOneOf: req.mustCallOneOf,
                            allowedToolsAuto: req.allowedToolsAuto,
                            replyWithText: req.replyWithText,
                            supportsAllowedTools: supportsAllowedTools,
                            maxTokens: req.maxTokens,
                            temperature: req.temperature,
                            seed: req.seed,
                            noThink: req.noThink,
                            reasoningEffort: req.reasoningEffort,
                            maxReasoningTokens: req.maxReasoningTokens,
                            backendName: hooks.target.backendName,
                            isCancelled: {
                                isCancelledFn()
                                    || isBudgetFn()
                                    || stepLoopDetector.isTriggered
                                    || thinkingLimit.isReached
                            },
                            onPhase: onPhaseCb,
                            onLoopDetected: onLoopCb,
                            onReasoningDelta: { delta in
                                if stepLoopDetector.push(channel: .thinking, text: delta) != nil {
                                    return
                                }
                                thinkingLimit.addThinking(delta)
                                onReasoningCb?(delta)
                            },
                            onContentDelta: { delta in
                                if stepLoopDetector.push(channel: .answer, text: delta) != nil {
                                    return
                                }
                                thinkingLimit.markActed()
                                onContentCb?(delta)
                            }
                        )
                    } catch let connErr as ServeChatClient.ConnectionLostError
                        where hooks.reconnectEnabled && !connErr.hadPartialOutput && !isCancelledFn() {
                        let deadline = reconnectDeadline ?? Date().addingTimeInterval(30.0)
                        reconnectDeadline = deadline
                        reconnectAttempts += 1
                        let remaining = deadline.timeIntervalSinceNow
                        guard reconnectAttempts <= maxReconnectAttempts, remaining > 0.5 else {
                            modelUI?.onStepError()
                            throw RunError("Lost connection to Desert Ant server (\(hooks.target.place)). Tried \(reconnectAttempts) times over up to 30s without a working response.")
                        }
                        let minBackoff = min(
                            remaining,
                            reconnectBackoffSeconds[min(reconnectAttempts - 1, reconnectBackoffSeconds.count - 1)]
                        )
                        if let ui = modelUI {
                            let meta = try await ui.onReconnectWait(remaining, minBackoff)
                            if meta.supportsAllowedTools { supportsAllowedTools = true }
                            if meta.contextWindow > 0 { latestContextWindow = meta.contextWindow }
                        }
                    } catch {
                        if hooks.reconnectEnabled {
                            modelUI?.onStepError()
                            throw error
                        }
                        let stopReason = isCancelledFn() ? "interrupted" : (isBudgetFn() ? "budget" : "failed")
                        event = .stopped(reason: stopReason)
                        break
                    }
                }

                guard let streamResult = completedStream else {
                    continue
                }

                lastStreamResult = streamResult
                if firstStepTtftMs == nil && streamResult.metrics.ttftMs > 0 {
                    firstStepTtftMs = (streamResult.metrics.ttftMs * 100.0).rounded() / 100.0
                }
                let det = stepLoopDetector.detection ?? streamResult.loopDetected
                if let det {
                    lastLoopDetection = det
                }
                let elapsedSecs = modelUI?.onFinishStep(streamResult, det) ?? 0.0
                if hooks.isBudgetExceeded() && !hooks.isCancelled() {
                    event = .stopped(reason: "budget")
                    continue
                }

                event = .modelReply(HarnessEngine.ModelReply(
                    content: streamResult.content,
                    reasoning: streamResult.reasoning,
                    toolCalls: streamResult.toolCalls.map(HarnessEngine.ToolCall.init),
                    finishReason: streamResult.finishReason,
                    promptTokens: streamResult.metrics.promptTokens,
                    generatedTokens: streamResult.metrics.generatedTokens,
                    ttftMs: streamResult.metrics.ttftMs,
                    elapsedSeconds: elapsedSecs,
                    cancelled: streamResult.cancelled || hooks.isCancelled(),
                    thinkingLimitReached: thinkingLimit.isReached,
                    loopChannel: det.map { $0.channel == .thinking ? "thinking" : "output" },
                    loopSnippet: det?.snippet,
                    loopRepeatCount: det?.repeatCount,
                    loopPeriodBytes: det?.periodBytes,
                    supportsAllowedTools: supportsAllowedTools,
                    contextWindow: latestContextWindow
                ))

            case .auxCall(let aux):
                if hooks.isCancelled() || hooks.isBudgetExceeded() {
                    event = .auxReply(tag: aux.tag, content: "", failed: true)
                    continue
                }
                if let label = aux.statusLabel {
                    hooks.onCompactingStatus?(label)
                }
                let wireMsgs = ServeChatClient.toWireMessages(aux.messages.map(\.llmMessage))
                let isCancelledFn = hooks.isCancelled
                let isBudgetFn = hooks.isBudgetExceeded
                if LocalHelperClient.isCriticTag(aux.tag),
                   let critic = LocalHelperClient.criticTarget() {
                    if let criticReply = await LocalHelperClient.completeMessages(
                        url: critic.url,
                        model: critic.model,
                        messages: aux.messages,
                        maxTokens: aux.maxTokens,
                        temperature: aux.temperature,
                        seed: aux.seed,
                        noThink: aux.noThink,
                        reasoningEffort: aux.reasoningEffort,
                        timeoutSeconds: LocalHelperClient.criticTimeoutSeconds,
                        isCancelled: { isCancelledFn() || isBudgetFn() }
                    ) {
                        event = .auxReply(
                            tag: aux.tag,
                            content: criticReply,
                            failed: isCancelledFn() || isBudgetFn()
                        )
                        continue
                    }
                    if isCancelledFn() || isBudgetFn() {
                        event = .auxReply(tag: aux.tag, content: "", failed: true)
                        continue
                    }
                }
                do {
                    let res = try await ServeChatClient.streamCompletion(
                        baseURL: hooks.target.baseURL,
                        modelSpec: hooks.target.modelSpec,
                        messages: wireMsgs,
                        tools: aux.includeTools ? hooks.toolDefs : [],
                        toolChoice: aux.toolChoice,
                        replyWithText: aux.replyWithText,
                        supportsAllowedTools: supportsAllowedTools,
                        maxTokens: aux.maxTokens,
                        temperature: aux.temperature,
                        seed: aux.seed,
                        noThink: aux.noThink,
                        reasoningEffort: aux.reasoningEffort,
                        maxReasoningTokens: aux.maxReasoningTokens,
                        backendName: hooks.target.backendName,
                        isCancelled: { isCancelledFn() || isBudgetFn() },
                        onReasoningDelta: { _ in },
                        onContentDelta: { _ in }
                    )
                    event = .auxReply(tag: aux.tag, content: res.content, failed: res.cancelled || isCancelledFn())
                } catch {
                    event = .auxReply(tag: aux.tag, content: "", failed: true)
                }

            case .runTool(let toolReq):
                if hooks.isCancelled() {
                    event = .stopped(reason: "interrupted")
                    continue
                }
                if hooks.isBudgetExceeded() {
                    event = .stopped(reason: "budget")
                    continue
                }
                let parsed = toolReq.call.parsed()
                let callbacks = hooks.toolUI?.onBeginTool(parsed)
                let exec: ToolExecutionResult
                var workspaceChanged: Bool? = nil
                var changedPaths: [String] = []
                let maxResultBytes: Int
                let compactReadsInStep: Int

                switch toolReq.mode {
                case .reject(let summary, let jsonPayload, let isError, let respBudget, let readsInStep):
                    exec = ToolExecutionResult(
                        toolName: parsed.name,
                        specialistID: parsed.name,
                        summary: summary,
                        jsonPayload: jsonPayload,
                        elapsedMs: 0,
                        isError: isError
                    )
                    maxResultBytes = respBudget
                    compactReadsInStep = readsInStep

                case .execute(let readBudget, let respBudget, let readsInStep, let trackContentFP, let trackCmdDiff):
                    maxResultBytes = respBudget
                    compactReadsInStep = readsInStep
                    let beforeFP = trackContentFP
                        ? WorkspaceSnapshot.contentFingerprint(in: hooks.activeExecutor.workspace?.rootURL)
                        : nil
                    let cmdBeforeFP = trackCmdDiff
                        ? WorkspaceSnapshot.commandFingerprint(in: hooks.activeExecutor.workspace?.rootURL)
                        : nil
                    let isCancelledFn = hooks.isCancelled
                    let isBudgetFn = hooks.isBudgetExceeded
                    exec = await hooks.activeExecutor.execute(
                        parsed,
                        maxReadBytes: readBudget,
                        isCancelled: { isCancelledFn() || isBudgetFn() },
                        willRun: callbacks?.willRun ?? {},
                        didRun: callbacks?.didRun ?? {}
                    )
                    if let beforeFP,
                       let afterFP = WorkspaceSnapshot.contentFingerprint(in: hooks.activeExecutor.workspace?.rootURL) {
                        workspaceChanged = (beforeFP != afterFP)
                    }
                    if trackCmdDiff && !exec.declined {
                        let cmdAfterFP = WorkspaceSnapshot.commandFingerprint(in: hooks.activeExecutor.workspace?.rootURL)
                        let diff = WorkspaceSnapshot.diffFingerprints(before: cmdBeforeFP, after: cmdAfterFP)
                        if let diff {
                            changedPaths = diff
                            if !diff.isEmpty && workspaceChanged == nil {
                                workspaceChanged = true
                            }
                        }
                        hooks.toolUI?.onCommandChangedFiles(parsed, diff)
                    }
                }

                hooks.toolUI?.onEndTool(parsed)
                let compactText = HarnessEngine.compactReadPayload(
                    exec.jsonPayload,
                    tool: parsed.name,
                    readsInStep: compactReadsInStep
                )
                let argSummary = ChatChrome.formatToolArgs(parsed.arguments, maxChars: 48)
                let distillCancelledFn = hooks.isCancelled
                let distillBudgetFn = hooks.isBudgetExceeded
                let rawBounded: String
                if !exec.isError,
                   !exec.declined,
                   !distillCancelledFn(),
                   !distillBudgetFn(),
                   let artifactStore = hooks.activeExecutor.artifactStore,
                   LocalHelperClient.isDistillEnabled,
                   LocalHelperClient.shouldDistill(
                       toolName: parsed.name,
                       arguments: parsed.arguments,
                       argSummary: argSummary,
                       payloadBytes: compactText.utf8.count
                   ),
                   let distilled = await LocalHelperClient.distillToolOutput(
                       taskContext: currentUserRequest,
                       toolName: parsed.name,
                       toolArgs: argSummary,
                       rawOutput: compactText,
                       isCancelled: { distillCancelledFn() || distillBudgetFn() }
                   ),
                   LocalHelperClient.isDistillationWorthwhile(
                       distilled: distilled,
                       originalBytes: compactText.utf8.count
                   ) {
                    let entry = artifactStore.store(
                        tool: parsed.name,
                        label: argSummary,
                        content: exec.jsonPayload
                    )
                    let header = LocalHelperClient.distilledHeader(
                        rawBytes: exec.jsonPayload.utf8.count,
                        artifactID: entry.id
                    )
                    let candidate = header + "\n" + distilled
                    if candidate.utf8.count > maxResultBytes {
                        let (trimmed, _) = ChatCompaction.trimToolPayload(
                            candidate,
                            toolName: parsed.name,
                            maxBytes: max(512, maxResultBytes)
                        )
                        rawBounded = trimmed
                    } else {
                        rawBounded = candidate
                    }
                } else {
                    let (offloaded, _) = LocalContextEngine.offloadToolPayloadIfLarge(
                        compactText,
                        toolName: parsed.name,
                        label: argSummary,
                        modelID: hooks.target.modelID,
                        contextWindow: latestContextWindow,
                        maxInlineBytes: maxResultBytes,
                        artifactStore: hooks.activeExecutor.artifactStore
                    )
                    rawBounded = offloaded
                }
                if hooks.isBudgetExceeded() && !hooks.isCancelled() {
                    event = .stopped(reason: "budget")
                    continue
                }
                cachedToolResults[parsed.id] = (call: parsed, result: exec)
                event = .toolResult(HarnessEngine.ToolOutcome(
                    callId: parsed.id,
                    toolName: parsed.name,
                    summary: exec.summary,
                    rawPayload: exec.jsonPayload,
                    boundedPayload: rawBounded,
                    isError: exec.isError,
                    declined: exec.declined,
                    elapsedMs: exec.elapsedMs,
                    workspaceChanged: workspaceChanged,
                    changedPaths: changedPaths,
                    cancelled: hooks.isCancelled()
                ))

            case .commitToolResult(let callId, let payload):
                if let cached = cachedToolResults.removeValue(forKey: callId) {
                    hooks.toolUI?.onCommitTool(cached.call, cached.result, payload)
                }
                event = .toolCommitted

            case .compact(let compactReq):
                let outcome = await hooks.onCompact(compactReq)
                event = .compacted(outcome)

            case .switchWorkspace(let sw):
                if let nextExec = hooks.onSwitchWorkspace(sw.rootPath, sw.trackedFiles) {
                    hooks.activeExecutor = nextExec
                    if sw.resetClock {
                        hooks.onResetClock()
                    }
                    event = .workspaceSwitched(ok: true)
                } else {
                    event = .workspaceSwitched(ok: false)
                }

            case .emitStepEnd(let stepEnd):
                hooks.modelUI?.onEmitStepEnd(stepEnd)
                event = .stepEndEmitted

            case .showStatus(let kind, let text):
                hooks.onShowStatus(kind, text)
                event = .statusShown

            case .writeStdout(let text):
                hooks.onWriteStdout(text)
                event = .stdoutWritten

            case .hostQuery(let query):
                let result = hooks.onHostQuery?(query) ?? .ack
                event = .hostQueryResult(result)

            case .finish(let finish):
                if finish.outcome == "error", !finish.reply.isEmpty {
                    hooks.onShowStatus(.warn, finish.reply)
                }
                return RunResult(
                    finish: finish,
                    lastStreamResult: lastStreamResult,
                    lastLoopDetection: lastLoopDetection,
                    firstStepTtftMs: firstStepTtftMs,
                    supportsAllowedTools: supportsAllowedTools,
                    latestContextWindow: latestContextWindow
                )
            }
        }
    }
}
