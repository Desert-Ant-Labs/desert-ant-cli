import Foundation
import LLM

/// Decides when it is safe in Ask mode to present a background correction's approval diff
/// without a stray keystroke from active typing accidentally approving it.
struct AskModeDeliveryGate: Equatable, Sendable {
    static let typingQuietWindowSeconds: Double = 1.5

    /// Returns true only when the input line is completely empty AND no key was pressed
    /// in the last 1.5 seconds.
    static func canPromptNow(
        draft: String,
        lastKeypressAt: Double?,
        now: Double = Date().timeIntervalSinceReferenceDate
    ) -> Bool {
        guard draft.isEmpty else { return false }
        if let last = lastKeypressAt, (now - last) < typingQuietWindowSeconds {
            return false
        }
        return true
    }

    static func readyStatusLine(files: [String]) -> String {
        "A correction is ready for \(CLIHarnessFormatting.list(files)). Clear the line to see it."
    }
}

/// Lock-protected coordination state between a background check task and the interactive
/// `LineEditor` / `ChatREPL` main loop.
///
/// Ownership rules:
/// - The background task NEVER writes to the user's real workspace, NEVER touches stdin/stdout/stderr,
///   and NEVER mutates `turns` or `editHistory`.
/// - When the background check finishes (or is cancelled), it stores `(PrivateCopy, BackgroundOutcome)`
///   here and sets `ready = true` so `LineEditor`'s `poll()` wakes up cleanly on the main loop.
final class BackgroundCheckState: @unchecked Sendable {
    let turnId: String?
    let files: [String]
    let cancelBox = TurnCancellationBox()

    private let lock = NSLock()
    private var ready = false
    private var abandoned = false
    private var finished: (privateCopy: PrivateCopy, outcome: PrivateCopy.BackgroundOutcome, firstStepTtftMs: Double?)? = nil
    private var trackedTempDirs: [URL] = []

    init(turnId: String?, files: [String], initialTempDirs: [URL] = []) {
        self.turnId = turnId
        self.files = files
        self.trackedTempDirs = initialTempDirs
    }

    func registerTempDirs(_ dirs: [URL]) {
        lock.withLock {
            for dir in dirs where !trackedTempDirs.contains(dir) {
                trackedTempDirs.append(dir)
            }
        }
    }

    func markFinished(privateCopy: PrivateCopy, outcome: PrivateCopy.BackgroundOutcome, firstStepTtftMs: Double? = nil) {
        let shouldCleanNow: Bool = lock.withLock {
            for dir in privateCopy.trackedTempDirs where !trackedTempDirs.contains(dir) {
                trackedTempDirs.append(dir)
            }
            ready = true
            if abandoned {
                finished = nil
                return true
            }
            finished = (privateCopy, outcome, firstStepTtftMs)
            return false
        }
        if shouldCleanNow {
            var sa = privateCopy
            sa.cleanup()
            forceCleanupTempDirs()
        }
    }

    /// Marks this check as abandoned after a cancellation timeout so the background task
    /// cleans up its own temporary copies and aside folder as soon as it eventually exits.
    func markAbandoned() {
        let alreadyFinished: (privateCopy: PrivateCopy, outcome: PrivateCopy.BackgroundOutcome, firstStepTtftMs: Double?)? = lock.withLock {
            abandoned = true
            let out = finished
            finished = nil
            return out
        }
        if var done = alreadyFinished {
            done.privateCopy.cleanup()
            forceCleanupTempDirs()
        }
    }

    /// Polls `isReady()` until the check finishes or `timeoutSeconds` elapses. Unlike awaiting
    /// `Task.value` inside a task group, this always returns promptly at the deadline even if a
    /// subprocess inside the background task ignores cancellation.
    func waitUntilReady(timeoutSeconds: Double = 2.0) async -> Bool {
        let deadline = Date().timeIntervalSinceReferenceDate + max(0, timeoutSeconds)
        while !isReady() {
            let remaining = deadline - Date().timeIntervalSinceReferenceDate
            if remaining <= 0 { return false }
            let stepNs = UInt64(min(remaining, 0.02) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: max(1_000_000, stepNs))
        }
        return true
    }

    func isReady() -> Bool {
        lock.withLock { ready }
    }

    func takeResult() -> (privateCopy: PrivateCopy, outcome: PrivateCopy.BackgroundOutcome, firstStepTtftMs: Double?)? {
        lock.withLock {
            let out = finished
            finished = nil
            return out
        }
    }

    func forceCleanupTempDirs() {
        let dirs: [URL] = lock.withLock {
            let out = trackedTempDirs
            trackedTempDirs = []
            return out
        }
        WorkspaceBatchApply.removeDirectories(dirs)
    }
}

/// Thin async task wrapper that runs a background check via the shared `HarnessDriver`
/// plus a cancellable `max_tokens: 1` KV-cache re-warm once the check finishes.
enum BackgroundCheckRunner {
    struct Config: @unchecked Sendable {
        let serverURL: String
        let modelSpec: String
        let modelID: String
        let backendName: String
        let contextWindow: Int
        let baseTemperature: Float
        let baseSeed: UInt64
        let noThink: Bool
        let maxTokensOverride: Int?
        let maxToolRounds: Int?
        let commandTimeoutSeconds: Int
        let allowedAttachmentPaths: Set<String>
        let preTurnConvo: [LLMMessage]
        let preTurnStartIndex: Int
        let request: String
        let maxToolResultBytes: Int
        /// Exact tool definitions sent by the chat so the shared server reuses the system+tools KV prefix.
        let chatToolDefs: [ServeToolDefinition]
        /// Server capability probed during the chat turn so forced tool calls match chat behavior.
        let supportsAllowedTools: Bool
        var answerSeconds: Double = 30.0
        var stepTimeLimitOverride: Double? = nil
        var totalTimeLimitOverride: Double? = nil
    }

    static func run(
        initialCopy: PrivateCopy,
        plan: PrivateCopy.BackgroundCheckPlan,
        config: Config,
        state: BackgroundCheckState
    ) async -> (privateCopy: PrivateCopy, outcome: PrivateCopy.BackgroundOutcome, firstStepTtftMs: Double?) {
        state.registerTempDirs(initialCopy.trackedTempDirs)

        func makeCopyExecutor(for rootPath: String) -> ToolExecutor? {
            guard let copyScope = try? WorkspaceScope(directory: rootPath, writable: true) else {
                return nil
            }
            let silentPerms = ToolPermissions(allowAll: true, ask: { _ in .deny })
            let artifacts = ContextArtifactStore(sessionId: "bgcheck_\(UUID().uuidString.prefix(8).lowercased())")
            return ToolExecutor(
                specialists: false,
                mode: .autoEdit,
                workspace: copyScope,
                web: false,
                permissions: silentPerms,
                editHistory: WorkspaceEditHistory(),
                lockStore: WorkspaceLockStore(),
                artifactStore: artifacts,
                allowedAttachmentPaths: config.allowedAttachmentPaths,
                commandTimeoutSeconds: config.commandTimeoutSeconds
            )
        }

        guard let initialExecutor = makeCopyExecutor(for: plan.copyRoot.path) else {
            let reason: PrivateCopy.CheckReason = (state.cancelBox.isCancelled || Task.isCancelled) ? .interrupted : .failed
            return (initialCopy, .stopped(files: plan.files, reason: reason), nil)
        }

        let toolDefs = config.chatToolDefs.isEmpty ? initialExecutor.definitions() : config.chatToolDefs
        let enforceTimeBudget = config.stepTimeLimitOverride != nil || config.totalTimeLimitOverride != nil
        let stepTimeLimit = config.stepTimeLimitOverride ?? 1_200.0
        let totalTimeLimit = config.totalTimeLimitOverride ?? 1_200.0
        let checkStartedAt = Date().timeIntervalSinceReferenceDate

        final class CheckClock: @unchecked Sendable {
            private let lock = NSLock()
            private var startedAt: Double
            init(_ now: Double) { self.startedAt = now }
            func reset(_ now: Double) { lock.withLock { startedAt = now } }
            func elapsed(at now: Double) -> Double { lock.withLock { now - startedAt } }
        }
        let checkClock = CheckClock(checkStartedAt)
        let isTimeBudgetExceeded: @Sendable () -> Bool = {
            guard enforceTimeBudget else { return false }
            let now = Date().timeIntervalSinceReferenceDate
            return checkClock.elapsed(at: now) >= stepTimeLimit || (now - checkStartedAt) >= totalTimeLimit
        }

        final class CheckHostBox: @unchecked Sendable {
            var privateCopy: PrivateCopy
            var workspaceSnapshot: WorkspaceSnapshot
            var checkFolder: URL? = nil
            var outcome: PrivateCopy.BackgroundOutcome

            init(privateCopy: PrivateCopy, copyRoot: URL, files: [String]) {
                self.privateCopy = privateCopy
                self.workspaceSnapshot = WorkspaceSnapshot(root: copyRoot)
                self.outcome = .stopped(files: files, reason: .failed)
            }

            func cleanupCheckFolder() {
                WorkspaceTempStaging.removeTempFolder(checkFolder)
                checkFolder = nil
            }
        }

        let host = CheckHostBox(
            privateCopy: initialCopy,
            copyRoot: plan.copyRoot,
            files: plan.files
        )
        defer { host.cleanupCheckFolder() }

        guard var session = HarnessEngine.openCheckSession(
            config: HarnessEngine.CheckConfig(
                modelID: config.modelID,
                contextWindow: config.contextWindow,
                baseTemperature: config.baseTemperature,
                baseSeed: config.baseSeed,
                noThink: config.noThink,
                maxTokensOverride: config.maxTokensOverride,
                maxToolRounds: config.maxToolRounds,
                request: config.request,
                maxToolResultBytes: config.maxToolResultBytes,
                toolNames: toolDefs.map(\.name),
                allowedToolNames: initialExecutor.allowedToolNames(),
                files: plan.files,
                answerFiles: initialCopy.capturedAnswerFiles,
                preTurnConvo: config.preTurnConvo.map(HarnessEngine.Message.init),
                preTurnStartIndex: config.preTurnStartIndex,
                realRootPath: initialCopy.root?.path ?? plan.copyRoot.path,
                initialConvo: plan.nextConvo.map(HarnessEngine.Message.init),
                initialSnapshot: HarnessEngine.SnapshotMetadata(
                    initialFiles: host.workspaceSnapshot.files,
                    truncated: host.workspaceSnapshot.truncated,
                    initialSizes: host.workspaceSnapshot.initialSizes()
                )
            )
        ) else {
            return (host.privateCopy, .stopped(files: plan.files, reason: .failed), nil)
        }
        defer { session.close() }

        let hooks = HarnessDriver.Hooks(
            target: HarnessDriver.ServerTarget(
                baseURL: config.serverURL,
                place: config.serverURL,
                modelSpec: config.modelSpec,
                modelID: config.modelID,
                backendName: config.backendName,
                contextWindow: config.contextWindow,
                supportsAllowedTools: config.supportsAllowedTools,
                latestUserImages: []
            ),
            toolDefs: toolDefs,
            activeExecutor: initialExecutor,
            reconnectEnabled: false,
            isCancelled: { state.cancelBox.isCancelled || Task.isCancelled },
            isBudgetExceeded: isTimeBudgetExceeded,
            onResetClock: { checkClock.reset(Date().timeIntervalSinceReferenceDate) },
            dequeueQueuedUserMessages: { [] },
            onSwitchWorkspace: { rootPath, _ in
                guard let rootPath else { return nil }
                state.registerTempDirs([URL(fileURLWithPath: rootPath)])
                return makeCopyExecutor(for: rootPath)
            },
            onCompact: { req in
                HarnessEngine.CompactionOutcome(
                    didShrink: false,
                    didMutateHistory: false,
                    didDropOrTrimResults: false,
                    newTurnStartIndex: nil,
                    tokensAfter: nil,
                    messages: req.messages,
                    summaryMarkdown: nil
                )
            },
            onShowStatus: { _, _ in },
            onWriteStdout: { _ in },
            onHostQuery: { query in
                switch query {
                case .checkToolSandbox(let call):
                    return .toolSandboxRefusal(host.privateCopy.refusal(for: call.parsed()))
                case .willRunTool(let call):
                    let parsed = call.parsed()
                    host.privateCopy.willRun(name: parsed.name, arguments: parsed.arguments)
                    return .ack
                case .recordTool(let call, let failed, let declined):
                    let parsed = call.parsed()
                    host.privateCopy.recordToolCall(
                        name: parsed.name,
                        arguments: parsed.arguments,
                        failed: failed,
                        declined: declined,
                        snapshot: host.workspaceSnapshot
                    )
                    return .ack
                case .captureCheckState(let reqText, let capturePassing, let trackedPassing):
                    let snapState = HarnessEngine.WorkspaceCheckState.capture(
                        from: host.workspaceSnapshot,
                        request: reqText,
                        capturePassing: capturePassing,
                        trackedPassing: Set(trackedPassing)
                    )
                    return .checkState(snapState)
                case .readPassingBytes(let trackedFiles):
                    let map = HarnessEngine.WorkspaceCheckState.currentBytes(for: Set(trackedFiles), in: host.workspaceSnapshot)
                    return .fileBytes(map)
                case .resetWorkspaceSnapshot(let rootPath):
                    host.cleanupCheckFolder()
                    let nextSnap = WorkspaceSnapshot(root: rootPath.map { URL(fileURLWithPath: $0) })
                    host.workspaceSnapshot = nextSnap
                    return .snapshotMetadata(HarnessEngine.SnapshotMetadata(
                        initialFiles: nextSnap.files,
                        truncated: nextSnap.truncated,
                        initialSizes: nextSnap.initialSizes()
                    ))
                case .readCopyFiles(let explicitPaths):
                    return .copyFiles(host.privateCopy.readCopyFiles(
                        snapshot: host.workspaceSnapshot,
                        explicitPaths: explicitPaths
                    ))
                case .compareWorkbooks(let pairs):
                    return .workbookDiffs(PrivateCopy.compareWorkbooks(pairs))
                case .makeCopy:
                    let res = host.privateCopy.makeNextCopy(
                        snapshot: host.workspaceSnapshot
                    )
                    return .copyMade(rootPath: res.rootPath, failureReason: res.failureReason)
                case .recordOutcome(let bgOutcome):
                    host.outcome = bgOutcome
                    return .ack
                case .cleanupCheckFolder:
                    host.cleanupCheckFolder()
                    return .ack
                case .stageScript, .restoreFiles, .stepLimitChangedFiles,
                     .startCheck, .launchBackgroundCheck, .applyFiles,
                     .recordCheckSummary, .queryTempPaths, .queryWorkspaceChanges:
                    return .ack
                }
            },
            modelUI: nil,
            toolUI: nil
        )

        let runResult = try? await HarnessDriver.run(policy: &session, hooks: hooks)
        if let finish = runResult?.finish, finish.outcome == "stopped" {
            let reason = finish.reason.flatMap(PrivateCopy.CheckReason.init(rawValue:)) ?? .failed
            if case .stopped = host.outcome {
                host.outcome = .stopped(files: plan.files, reason: reason)
            }
        }
        state.registerTempDirs(host.privateCopy.trackedTempDirs)
        return (host.privateCopy, host.outcome, runResult?.firstStepTtftMs)
    }

    /// Re-warms the shared server's KV cache on the user's real conversation (`max_tokens: 1`)
    /// after a background check finishes so the user's next turn does not have to re-prefill
    /// from token 0. Cancelled immediately when the user presses Enter or quits.
    static func rewarmConversation(
        serverURL: String,
        modelSpec: String,
        backendName: String,
        wireMessages: [ServeChatClient.WireMessage],
        tools: [ServeToolDefinition],
        noThink: Bool,
        reasoningEffort: String?,
        cancelBox: TurnCancellationBox
    ) async {
        guard !cancelBox.isCancelled, !Task.isCancelled, !wireMessages.isEmpty else { return }
        _ = try? await ServeChatClient.streamCompletion(
            baseURL: serverURL,
            modelSpec: modelSpec,
            messages: wireMessages,
            tools: tools,
            toolChoice: tools.isEmpty ? nil : "auto",
            // For a server from before `prompt_only`.
            maxTokens: 1,
            temperature: 0,
            seed: 0,
            // As in the chat, because some models have it in their prompt.
            noThink: noThink,
            reasoningEffort: reasoningEffort,
            promptOnly: true,
            backendName: backendName,
            isCancelled: { cancelBox.isCancelled },
            onReasoningDelta: { _ in },
            onContentDelta: { _ in }
        )
    }
}
