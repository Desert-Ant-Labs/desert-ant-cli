import Foundation
import LLM
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Cancellation token for an active scheduled run (in-process or cross-process via SIGTERM).
final class CronCancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

/// Tracks active in-process scheduled runs so Web UI / `da chat` / CLI can cancel any running job immediately.
final class CronActiveRegistry: @unchecked Sendable {
    static let shared = CronActiveRegistry()
    private let lock = NSLock()
    private var tokens: [String: CronCancelToken] = [:]

    func register(jobId: String, token: CronCancelToken) {
        lock.withLock { tokens[jobId] = token }
    }

    func unregister(jobId: String, token: CronCancelToken) {
        lock.withLock {
            if tokens[jobId] === token {
                tokens.removeValue(forKey: jobId)
            }
        }
    }

    @discardableResult
    func cancelInProcess(jobId: String) -> Bool {
        lock.withLock {
            guard let tok = tokens[jobId] else { return false }
            tok.cancel()
            return true
        }
    }

    func cancelAll() {
        let all = lock.withLock { Array(tokens.values) }
        for tok in all { tok.cancel() }
    }

    func isRunningInProcess(jobId: String) -> Bool {
        lock.withLock { tokens[jobId] != nil }
    }
}

/// Executes scheduled local tasks on a running `da serve` (preferred, zero cold start) or in-process model,
/// writing standard JSONL transcripts so Swarm and `da chat --resume` can open every run.
enum CronRunner {
    /// Cancels a running job either in-process (instant) or cross-process via SIGTERM on its tracked PID.
    @discardableResult
    static func cancel(
        jobId: String,
        cacheDir: URL = CronStore.defaultCronCacheDirectory()
    ) -> Bool {
        var didCancel = CronActiveRegistry.shared.cancelInProcess(jobId: jobId)
        if let active = CronStore.activeState(for: jobId, cacheDir: cacheDir) {
            let myPid = ProcessInfo.processInfo.processIdentifier
            if active.pid != myPid {
                #if !os(Windows)
                if CronStore.isDesertAntProcess(active.pid) {
                    if kill(active.pid, SIGTERM) == 0 {
                        didCancel = true
                    }
                } else {
                    // PID was recycled to an unrelated process; clean up the stale marker safely.
                    CronStore.clearActiveState(for: jobId, cacheDir: cacheDir)
                }
                #endif
            }
        }
        return didCancel
    }

    /// Runs all currently due jobs sequentially (used by `da cron tick` and `da serve`'s live ticker).
    @discardableResult
    static func runDueJobs(
        preferredServerURL: String? = nil,
        source: String = "tick",
        file: URL = CronStore.defaultSchedulesFile,
        cacheDir: URL = CronStore.defaultCronCacheDirectory()
    ) async -> [CronRunRecord] {
        let due = CronStore.dueJobs(at: Date(), file: file, cacheDir: cacheDir)
        var results: [CronRunRecord] = []
        for job in due {
            if let rec = try? await runJob(
                job,
                preferredServerURL: preferredServerURL,
                source: source,
                file: file,
                cacheDir: cacheDir
            ) {
                results.append(rec)
            }
        }
        return results
    }

    /// Executes a single scheduled job end-to-end with cross-process deduplication, tool loop,
    /// JSONL transcript persistence, and clean cancellation.
    static func runJob(
        _ job: CronJob,
        preferredServerURL: String? = nil,
        source: String = "manual",
        file: URL = CronStore.defaultSchedulesFile,
        cacheDir: URL = CronStore.defaultCronCacheDirectory(),
        onDelta: (@Sendable (String) -> Void)? = nil
    ) async throws -> CronRunRecord {
        if CronActiveRegistry.shared.isRunningInProcess(jobId: job.id) {
            throw RunError("Schedule '\(job.name)' (\(job.id)) is already running.")
        }

        let startedAt = Date()
        let runId = "run_\(String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased())"
        let activeMarker = CronActiveState(
            jobId: job.id,
            runId: runId,
            pid: ProcessInfo.processInfo.processIdentifier,
            startedAt: startedAt.timeIntervalSince1970,
            source: source
        )
        guard CronStore.tryAcquireActiveState(activeMarker, cacheDir: cacheDir) else {
            throw RunError("Schedule '\(job.name)' (\(job.id)) is already running.")
        }
        let token = CronCancelToken()
        CronActiveRegistry.shared.register(jobId: job.id, token: token)
        _ = try? CronStore.update(id: job.id, file: file, syncOS: false) { j in
            j.lastStatus = "running"
        }

        defer {
            CronActiveRegistry.shared.unregister(jobId: job.id, token: token)
            CronStore.clearActiveState(for: job.id, cacheDir: cacheDir)
        }

        let workspace: WorkspaceScope? = {
            if let dir = job.dir, !dir.isEmpty {
                return try? WorkspaceScope(directory: dir, writable: !job.readOnly, createIfMissing: false)
            }
            return try? WorkspaceConfig.resolveForSession(explicitDir: nil, noDir: false, readOnly: job.readOnly)
        }()

        // Unattended scheduled runs never block on interactive terminal approval prompts.
        let permissions: ToolPermissions = job.readOnly ? .denyAll : ToolPermissions { _ in .session }
        let executor = ToolExecutor(
            specialists: job.tools,
            workspace: workspace,
            web: false,
            permissions: permissions
        )

        let resolvedModelID: String = {
            if let m = job.model, !m.isEmpty { return m }
            let cached = LLMCatalog.cachedModels(extraDir: nil)
            if let first = cached.first { return first.entry.id }
            return "qwen3.5-4b"
        }()
        let displayName = LLMCatalog.resolve(resolvedModelID)?.displayName ?? resolvedModelID

        // Discover an active `da serve` first so scheduled jobs reuse the loaded model with zero cold start.
        let serverURL: String? = await {
            if let preferred = preferredServerURL, !preferred.isEmpty {
                return preferred
            }
            let edPref: LLMEditionPreference = job.edition == "standard" ? .standard : .silver
            if let discovered = await ServeDiscovery.autoDiscover(
                requestedModel: resolvedModelID,
                requestedEdition: edPref
            ) {
                return discovered.url
            }
            return nil
        }()

        let sessionId = ChatTranscript.newSessionID()
        let cwd = workspace?.rootURL.path ?? FileManager.default.currentDirectoryPath
        let transcript = ChatTranscript.Writer(sessionId: sessionId, cwd: cwd)
        transcript.writeSessionHeader(
            name: "[Cron] \(job.name)",
            cwd: cwd,
            workspace: workspace?.rootURL.path,
            workspaceMode: workspace?.modeLabel,
            model: resolvedModelID,
            displayName: displayName,
            edition: job.edition,
            thinkingLevel: "off",
            thinkingVisible: false,
            contextWindow: 32768,
            toolsEnabled: job.tools,
            webEnabled: false,
            systemPrompt: nil,
            serverURL: serverURL
        )
        transcript.writeUser(text: job.prompt)

        var outputText = ""
        var runError: String? = nil
        var finalStatus = "ok"

        do {
            if let baseURL = serverURL {
                outputText = try await executeAgainstServer(
                    baseURL: baseURL,
                    modelSpec: "\(resolvedModelID):\(job.edition)",
                    prompt: job.prompt,
                    workspace: workspace,
                    executor: executor,
                    transcript: transcript,
                    token: token,
                    onDelta: onDelta
                )
            } else {
                outputText = try await executeLocally(
                    modelID: resolvedModelID,
                    edition: job.edition,
                    prompt: job.prompt,
                    workspace: workspace,
                    executor: executor,
                    transcript: transcript,
                    token: token,
                    onDelta: onDelta
                )
            }
            if token.isCancelled {
                finalStatus = "cancelled"
            }
        } catch {
            if token.isCancelled {
                finalStatus = "cancelled"
            } else {
                finalStatus = "error"
                runError = LLMRuntime.formatError(error).description
            }
        }

        let finishedAt = Date()
        let durationMs = (finishedAt.timeIntervalSince(startedAt) * 1000.0).rounded()
        transcript.writeTurnEnd(
            stopReason: finalStatus == "ok" ? "done" : (finalStatus == "cancelled" ? "stopped" : "error"),
            error: runError,
            usage: .init(promptTokens: 0, completionTokens: max(0, outputText.count / 4), totalTokens: max(0, outputText.count / 4), contextUsed: 0, contextWindow: 32768)
        )

        let summary: String = {
            if finalStatus == "cancelled" { return "Cancelled." }
            if let err = runError, !err.isEmpty { return "Error: \(err)" }
            let clean = outputText
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty { return "(no output)" }
            return clean.count > 240 ? String(clean.prefix(237)) + "..." : clean
        }()

        let record = CronRunRecord(
            runId: runId,
            jobId: job.id,
            startedAt: startedAt.timeIntervalSince1970,
            finishedAt: finishedAt.timeIntervalSince1970,
            durationMs: durationMs,
            status: finalStatus,
            model: resolvedModelID,
            summary: summary,
            output: outputText,
            error: runError,
            transcriptPath: transcript.filePath
        )

        CronStore.appendRunRecord(record, cacheDir: cacheDir)
        _ = try? CronStore.update(id: job.id, file: file, syncOS: true) { j in
            j.lastRunAt = finishedAt.timeIntervalSince1970
            j.lastStatus = finalStatus
            j.lastSummary = summary
            j.lastDurationMs = durationMs
            j.lastTranscriptPath = transcript.filePath
            j.runCount += 1
            if j.isOneShot {
                j.enabled = false
                j.nextRunAt = nil
            } else {
                j.nextRunAt = j.recomputedNextRunAt(after: finishedAt)
            }
        }
        return record
    }

    // MARK: - Remote (Shared `da serve`) Execution

    private static func executeAgainstServer(
        baseURL: String,
        modelSpec: String,
        prompt: String,
        workspace: WorkspaceScope?,
        executor: ToolExecutor,
        transcript: ChatTranscript.Writer,
        token: CronCancelToken,
        onDelta: (@Sendable (String) -> Void)?
    ) async throws -> String {
        let toolDefs = executor.isEmpty ? [] : executor.definitions()
        var convo: [LLMMessage] = [
            .system(buildSystemPrompt(workspace: workspace)),
            .user(prompt),
        ]
        let maxRounds = executor.isEmpty ? 0 : 8
        var finalReply = ""

        for step in 0...maxRounds {
            if token.isCancelled { break }
            let isSynthesis = (maxRounds > 0 && step == maxRounds)
            let wireMsgs = ServeChatClient.toWireMessages(
                isSynthesis ? (convo + [.user("Provide your concise final summary now using the gathered results.")]) : convo
            )
            let res = try await ServeChatClient.streamCompletion(
                baseURL: baseURL,
                modelSpec: modelSpec,
                messages: wireMsgs,
                tools: toolDefs,
                toolChoice: isSynthesis ? "none" : (toolDefs.isEmpty ? nil : "auto"),
                maxTokens: 2048,
                temperature: 0.2,
                seed: 0,
                noThink: true,
                backendName: "Metal",
                isCancelled: { token.isCancelled },
                onReasoningDelta: { _ in },
                onContentDelta: { delta in onDelta?(delta) }
            )
            let clean = ServeToolCodec.stripFramingTokens(from: res.content).trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                transcript.writeAssistant(text: clean)
            }
            if res.toolCalls.isEmpty || isSynthesis || res.cancelled || token.isCancelled {
                finalReply = clean
                break
            }
            var assistantText = clean
            for call in res.toolCalls {
                if !assistantText.isEmpty { assistantText += "\n" }
                assistantText += "<tool_call>\n{\"id\":\"\(call.id)\",\"name\":\"\(call.name)\",\"arguments\":\(call.arguments.toCompactJSONString())}\n</tool_call>"
            }
            convo.append(.assistant(assistantText))

            var responses: [String] = []
            for call in res.toolCalls {
                if token.isCancelled { break }
                transcript.writeToolCall(callId: call.id, tool: call.name, arguments: call.arguments)
                let exec = await executor.execute(call)
                transcript.writeToolResult(
                    callId: call.id,
                    tool: call.name,
                    text: exec.summary,
                    payload: exec.jsonPayload,
                    isError: exec.isError,
                    declined: exec.declined,
                    elapsedMs: exec.elapsedMs,
                    edit: exec.editMetadata
                )
                responses.append("<tool_response name=\"\(call.name)\" id=\"\(call.id)\">\n\(exec.jsonPayload)\n</tool_response>")
            }
            convo.append(.user(responses.joined(separator: "\n")))
        }
        return finalReply
    }

    // MARK: - Standalone Local Model Execution

    private static func executeLocally(
        modelID: String,
        edition: String,
        prompt: String,
        workspace: WorkspaceScope?,
        executor: ToolExecutor,
        transcript: ChatTranscript.Writer,
        token: CronCancelToken,
        onDelta: (@Sendable (String) -> Void)?
    ) async throws -> String {
        let edPref: LLMEditionPreference = edition == "standard" ? .standard : .silver
        let palette = Palette(enabled: false)
        let progress = Progress(palette: palette, quiet: true)
        let loaded = try await LLMRuntime.load(
            modelQuery: modelID,
            modelPath: nil,
            modelDir: nil,
            editionPreference: edPref,
            context: nil,
            backend: .auto,
            checkHardware: true,
            progress: progress,
            quiet: true,
            palette: palette
        )
        let session = try LLMRuntime.openSession(loaded.llm, instructions: nil, context: nil, backend: .auto)
        let stops = LLMRuntime.stopTokens(for: loaded.llm)
        let opts = LLMRuntime.makeOptions(
            maxTokens: 2048,
            temperature: 0.2,
            seed: 0,
            noSpec: false,
            stopTokens: stops,
            diffusion: nil,
            thinking: false
        )
        let toolDefs = executor.isEmpty ? [] : executor.definitions()
        let allowedNames = executor.isEmpty ? Set<String>() : executor.allowedToolNames()
        let usesNativeTools = !toolDefs.isEmpty && ServeToolCodec.usesNativeToolTemplate(for: loaded.llm.chatFormat)
        var convo: [LLMMessage] = [
            .system(buildSystemPrompt(workspace: workspace)),
            .user(prompt),
        ]
        if !toolDefs.isEmpty && !usesNativeTools {
            convo = ServeToolCodec.injectTools(into: convo, tools: toolDefs, toolChoice: "auto")
        }

        let maxRounds = toolDefs.isEmpty ? 0 : 8
        var finalReply = ""

        for step in 0...maxRounds {
            if token.isCancelled { break }
            let isSynthesis = (maxRounds > 0 && step == maxRounds)
            let stepMessages = isSynthesis
                ? (convo + [.user("Provide your concise final summary now using the gathered results.")])
                : convo
            var gate = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: !toolDefs.isEmpty && !isSynthesis)
            let res = try LLMRuntime.streamTurn(
                session: session,
                llm: loaded.llm,
                messages: stepMessages,
                options: opts,
                speculative: false,
                noThink: true,
                tools: usesNativeTools ? toolDefs : [],
                toolChoice: isSynthesis ? "none" : (toolDefs.isEmpty ? nil : "auto")
            ) { chunk in
                if token.isCancelled { return false }
                let gated = gate.push(chunk)
                if !gated.isEmpty {
                    let visible = ThinkStreamFilter.stripThinkBlocks(gated)
                    if !visible.isEmpty { onDelta?(visible) }
                }
                return true
            }

            if toolDefs.isEmpty {
                let clean = ServeToolCodec.stripFramingTokens(from: ThinkStreamFilter.stripThinkBlocks(res.text))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    transcript.writeAssistant(text: clean)
                }
                finalReply = clean
                break
            }

            let parsed = ServeToolCodec.parseToolCalls(
                from: res.text,
                allowedToolNames: allowedNames,
                toolDefinitions: toolDefs
            )
            let tail = gate.finish(suppressFlush: !parsed.toolCalls.isEmpty)
            if !tail.isEmpty {
                let visible = ThinkStreamFilter.stripThinkBlocks(tail)
                if !visible.isEmpty { onDelta?(visible) }
            }
            let clean = ServeToolCodec.stripFramingTokens(from: ThinkStreamFilter.stripThinkBlocks(parsed.content))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                transcript.writeAssistant(text: clean)
            }
            if parsed.toolCalls.isEmpty || isSynthesis || token.isCancelled {
                finalReply = clean
                break
            }

            convo.append(.assistant(usesNativeTools ? res.text : ThinkStreamFilter.stripThinkBlocks(res.text)))
            var responses: [String] = []
            for call in parsed.toolCalls {
                if token.isCancelled { break }
                transcript.writeToolCall(callId: call.id, tool: call.name, arguments: call.arguments)
                let exec = await executor.execute(call)
                transcript.writeToolResult(
                    callId: call.id,
                    tool: call.name,
                    text: exec.summary,
                    payload: exec.jsonPayload,
                    isError: exec.isError,
                    declined: exec.declined,
                    elapsedMs: exec.elapsedMs,
                    edit: exec.editMetadata
                )
                responses.append("<tool_response name=\"\(call.name)\" id=\"\(call.id)\">\n\(exec.jsonPayload)\n</tool_response>")
            }
            convo.append(.user(responses.joined(separator: "\n")))
        }
        return finalReply
    }

    private static func buildSystemPrompt(workspace: WorkspaceScope?) -> String {
        var parts = [
            "You are running an automated local scheduled task via Desert Ant CLI. Be concise, factual, and direct.",
        ]
        if let ws = workspace {
            let gitNote = WorkspaceGit.currentBranch(in: ws).map { " Git repository detected (branch: \($0)): workspace_git is available." } ?? ""
            parts.append("Connected folder: \(ws.shortPath) (\(ws.modeLabel)).\(gitNote)")
        }
        return parts.joined(separator: " ")
    }
}

/// Lightweight background ticker embedded in `da serve` that fires due local schedules
/// directly against the already-loaded model (zero cold start).
final class CronServeTicker: @unchecked Sendable {
    private let serverURL: String
    private let lock = NSLock()
    private var stopped = false
    private var timer: DispatchSourceTimer?

    init(serverURL: String) {
        self.serverURL = serverURL
    }

    func start() {
        let q = DispatchQueue(label: "com.desertant.cron.ticker", qos: .utility)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 10.0, repeating: 15.0)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let isStopped = self.lock.withLock { self.stopped }
            guard !isStopped else { return }
            let url = self.serverURL
            Task {
                _ = await CronRunner.runDueJobs(preferredServerURL: url, source: "serve")
            }
        }
        lock.withLock { timer = t }
        t.resume()
    }

    func stop() {
        let t: DispatchSourceTimer? = lock.withLock {
            stopped = true
            let current = timer
            timer = nil
            return current
        }
        t?.cancel()
        CronActiveRegistry.shared.cancelAll()
    }
}
