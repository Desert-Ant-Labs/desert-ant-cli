import ArgumentParser
import Foundation
import LLM
import ModelStore

extension LLMBackendPreference: @retroactive ExpressibleByArgument {}

struct LoadedLLM: @unchecked Sendable {
    let modelID: String
    let displayName: String
    let edition: LLMEdition
    let weightPath: String
    let tokenizerPath: String?
    let fileSizeBytes: UInt64
    let requestedContext: Int?
    let llm: LLM

    init(
        modelID: String,
        displayName: String,
        edition: LLMEdition,
        weightPath: String,
        tokenizerPath: String? = nil,
        fileSizeBytes: UInt64,
        requestedContext: Int? = nil,
        llm: LLM
    ) {
        self.modelID = modelID
        self.displayName = displayName
        self.edition = edition
        self.weightPath = weightPath
        self.tokenizerPath = tokenizerPath
        self.fileSizeBytes = fileSizeBytes
        self.requestedContext = requestedContext
        self.llm = llm
    }
}

struct LLMGenerationMetrics: Sendable, Encodable {
    let promptTokens: Int
    let generatedTokens: Int
    let prefillSeconds: Double
    let decodeSeconds: Double
    let ttftMs: Double
    let promptTokPerSec: Double
    let decodeTokPerSec: Double
    let dirtyMemoryBytes: UInt64
    let rssMemoryBytes: UInt64?
    let cachedPromptTokens: Int
    let draftedTokens: Int
    let acceptedDraftTokens: Int
    let stopped: Bool
    let matchedStopSequence: String?
    let speculative: Bool
    let backend: String
    let tokensPerForward: Double?
    let denoisingSteps: Int?
    let canvasesCompleted: Int?

    init(
        promptTokens: Int,
        generatedTokens: Int,
        prefillSeconds: Double,
        decodeSeconds: Double,
        ttftMs: Double,
        promptTokPerSec: Double,
        decodeTokPerSec: Double,
        dirtyMemoryBytes: UInt64,
        rssMemoryBytes: UInt64? = nil,
        cachedPromptTokens: Int = 0,
        draftedTokens: Int = 0,
        acceptedDraftTokens: Int = 0,
        stopped: Bool,
        matchedStopSequence: String? = nil,
        speculative: Bool,
        backend: String,
        tokensPerForward: Double? = nil,
        denoisingSteps: Int? = nil,
        canvasesCompleted: Int? = nil
    ) {
        self.promptTokens = promptTokens
        self.generatedTokens = generatedTokens
        self.prefillSeconds = prefillSeconds
        self.decodeSeconds = decodeSeconds
        self.ttftMs = ttftMs
        self.promptTokPerSec = promptTokPerSec
        self.decodeTokPerSec = decodeTokPerSec
        self.dirtyMemoryBytes = dirtyMemoryBytes
        self.rssMemoryBytes = rssMemoryBytes
        self.cachedPromptTokens = cachedPromptTokens
        self.draftedTokens = draftedTokens
        self.acceptedDraftTokens = acceptedDraftTokens
        self.stopped = stopped
        self.matchedStopSequence = matchedStopSequence
        self.speculative = speculative
        self.backend = backend
        self.tokensPerForward = tokensPerForward
        self.denoisingSteps = denoisingSteps
        self.canvasesCompleted = canvasesCompleted
    }
}

struct LLMStreamResult: Sendable {
    let text: String
    let metrics: LLMGenerationMetrics
}

/// Incremental streaming matcher for user-supplied stop sequences (`stop` on `/v1/chat/completions`,
/// `stop_sequences` on `/v1/messages`). Holds back only the shortest trailing suffix that could
/// still complete a stop sequence so partial stop text never leaks into a stream, trims the
/// matched sequence immediately, and reports which exact sequence triggered the stop.
struct StopSequenceFilter: Sendable {
    let sequences: [String]
    private var pending: String = ""
    private(set) var matchedSequence: String? = nil

    var isEnabled: Bool { !sequences.isEmpty }
    var didMatch: Bool { matchedSequence != nil }

    init(sequences: [String]) {
        var seen: Set<String> = []
        var clean: [String] = []
        for s in sequences where !s.isEmpty {
            if seen.insert(s).inserted { clean.append(s) }
        }
        self.sequences = clean
    }

    mutating func push(_ chunk: String) -> (emit: String, matched: String?) {
        guard matchedSequence == nil else { return ("", matchedSequence) }
        guard !sequences.isEmpty else { return (chunk, nil) }
        guard !chunk.isEmpty else { return ("", nil) }

        pending += chunk

        var earliestRange: Range<String.Index>? = nil
        var earliestSeq: String? = nil
        for seq in sequences {
            if let r = pending.range(of: seq) {
                if let best = earliestRange {
                    if r.lowerBound < best.lowerBound
                        || (r.lowerBound == best.lowerBound && seq.count > (earliestSeq?.count ?? 0)) {
                        earliestRange = r
                        earliestSeq = seq
                    }
                } else {
                    earliestRange = r
                    earliestSeq = seq
                }
            }
        }

        if let r = earliestRange, let seq = earliestSeq {
            let safe = String(pending[..<r.lowerBound])
            pending = ""
            matchedSequence = seq
            return (safe, seq)
        }

        let holdLen = longestPartialPrefixLength(in: pending)
        let emitCount = pending.count - holdLen
        guard emitCount > 0 else { return ("", nil) }
        let splitIdx = pending.index(pending.startIndex, offsetBy: emitCount)
        let emit = String(pending[..<splitIdx])
        pending = String(pending[splitIdx...])
        return (emit, nil)
    }

    mutating func finish() -> String {
        guard matchedSequence == nil else {
            pending = ""
            return ""
        }
        let tail = pending
        pending = ""
        return tail
    }

    private func longestPartialPrefixLength(in text: String) -> Int {
        var best = 0
        let textCount = text.count
        for seq in sequences {
            let maxCheck = min(textCount, seq.count - 1)
            guard maxCheck > best else { continue }
            for len in stride(from: maxCheck, through: best + 1, by: -1) {
                if text.suffix(len) == seq.prefix(len) {
                    best = len
                    break
                }
            }
        }
        return best
    }
}

struct LLMPreflightResult: Sendable, Equatable {
    let backend: LLMBackend?
    let warnings: [String]
}

/// Thread-safe handle allowing an input monitor (Esc/Ctrl-C) or client disconnect to cancel
/// the currently active `Task` running `LLMRuntime.streamTurn(...)` even while prompt prefill
/// is still in progress.
final class TurnCancellationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var activeCancel: (() -> Void)? = nil

    func register(_ cancel: @escaping () -> Void) {
        let shouldCancelImmediately: Bool = lock.withLock {
            if cancelled {
                return true
            }
            activeCancel = cancel
            return false
        }
        if shouldCancelImmediately {
            cancel()
        }
    }

    func clear() {
        lock.withLock {
            activeCancel = nil
        }
    }

    func cancel() {
        let fn: (() -> Void)? = lock.withLock {
            cancelled = true
            let current = activeCancel
            activeCancel = nil
            return current
        }
        fn?()
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }
}

/// Tracks cached KV prefix tokens and the points a hybrid engine can go back to across
/// sequential tool rounds and chat turns so `LLMRuntime.streamTurn` reuses the KV cache instead
/// of resetting and re-prefilling the entire conversation on every step.
final class SessionPrefixCache: @unchecked Sendable {
    var cachedTokens: [Int] = []
    var restorePoints = RestorePoints<LLMSession.PrefixSnapshot>()
    private(set) var lastReusedPrefixTokens: Int = 0

    func reset() {
        cachedTokens = []
        restorePoints.clear()
        lastReusedPrefixTokens = 0
    }

    func truncate(to position: Int) {
        if position <= 0 {
            cachedTokens = []
        } else if position < cachedTokens.count {
            cachedTokens = Array(cachedTokens.prefix(position))
        }
        lastReusedPrefixTokens = 0
    }

    func record(promptTokens: [Int], generatedTokens: [Int], reusedPrefix: Int) {
        cachedTokens = promptTokens + generatedTokens
        lastReusedPrefixTokens = reusedPrefix
    }
}

enum LLMRuntime {
    /// Fallback generation limit used only when the active session does not report a context length.
    /// Whenever a context length is known, generation defaults to the full remaining context window.
    static let defaultUnknownContextMaxTokens = 32768

    /// Headroom reserved inside `sessionContextLength` for speculative / MTP draft lookahead
    /// so generation never hits KV-capacity limits near the context boundary.
    static let contextSafetyHeadroom = 16

    /// The tokens of a conversation up to a place, or up to its end, without the start of the next reply.
    static func tokens(
        upTo place: PromptPlace?, of messages: [LLMMessage], llm: LLM, tools: [ServeToolDefinition], toolChoice: String?,
        thinking: Bool?, reasoningEffort: String?
    ) -> [Int]? {
        let format = llm.chatFormat
        let isNative = ServeToolCodec.usesNativeToolTemplate(for: format) && (format == .inkling || !tools.isEmpty || reasoningEffort != nil)
        func isToolResult(_ message: LLMMessage) -> Bool { message.role == .user && message.content.hasPrefix("<tool_response") }
        let part: [LLMMessage]
        switch place {
        case .system:
            part = isNative ? messages : Array(messages.prefix { $0.role == .system }.prefix(1))
            if part.isEmpty { return nil }
        case .userMessage:
            guard let last = messages.lastIndex(where: { $0.role == .user && !isToolResult($0) }) else { return nil }
            part = Array(messages[...last])
        case .toolResult:
            guard let last = messages.last, isToolResult(last) else { return nil }
            part = messages
        case nil:
            part = messages
        }
        let text = isNative
            ? try? ServeToolCodec.renderNativePrompt(
                chatFormat: format, template: llm.chatTemplate, messages: part, tools: tools, toolChoice: toolChoice,
                thinking: thinking, reasoningEffort: reasoningEffort, addGenerationPrompt: false, systemPrefixOnly: place == .system
            )
            : try? llm.formatPrompt(messages: part, addGenerationPrompt: false, thinking: thinking)
        return text.flatMap { $0.isEmpty ? nil : llm.tokenizer?.encode($0) }
    }

    static func usableContextBudget(_ sessionContextLength: Int) -> Int {
        guard sessionContextLength > 64 else { return max(1, sessionContextLength) }
        return sessionContextLength - contextSafetyHeadroom
    }

    static func effectiveMaxTokens(
        requested: Int?,
        sessionContextLength: Int,
        promptTokens: Int
    ) -> Int {
        guard sessionContextLength > 0 else {
            if let requested, requested > 0 { return requested }
            return defaultUnknownContextMaxTokens
        }
        let usable = usableContextBudget(sessionContextLength)
        let remaining = usable - max(0, promptTokens)
        guard remaining > 0 else {
            return (requested ?? 0) > 0 ? 1 : 256
        }
        if let requested, requested > 0 {
            return max(1, min(requested, remaining))
        }
        return max(1, remaining)
    }

    /// Clamps a diffusion model's generation limit so the kernel's rounded-up canvas slots
    /// (`ceil(maxTokens / canvasLength) * canvasLength`) stay within `sessionContextLength`.
    static func clampedDiffusionMaxTokens(
        requested: Int,
        sessionContextLength: Int,
        usedTokens: Int,
        canvasLength: Int
    ) -> Int {
        guard sessionContextLength > 0 else { return max(1, requested) }
        let canvas = max(1, canvasLength)
        let available = sessionContextLength - max(0, usedTokens)
        let wholeCanvases = max(0, available / canvas)
        let maxAllowed = wholeCanvases > 0 ? wholeCanvases * canvas : max(1, available)
        return max(1, min(requested, maxAllowed))
    }

    /// Trims older middle conversation turns (keeping any leading `.system` message and the newest messages)
    /// when a multi-turn conversation would otherwise exceed `maxPromptTokens`.
    static func fitMessagesToPromptBudget(
        messages: [LLMMessage],
        maxPromptTokens: Int,
        encode: ([LLMMessage]) -> [Int]
    ) -> (messages: [LLMMessage], tokens: [Int]) {
        let safeBudget = max(32, maxPromptTokens)
        var current = messages
        var tokens = encode(current)
        guard tokens.count > safeBudget else { return (current, tokens) }

        let hasSystem = current.first?.role == .system
        let dropIndex = hasSystem ? 1 : 0
        let minCount = hasSystem ? 2 : 1
        var candidate = current
        while tokens.count > safeBudget && candidate.count > minCount {
            candidate.remove(at: dropIndex)
            let candidateTokens = encode(candidate)
            // A template can reject a shape (for example no user query left); keep dropping
            // instead of treating the empty render as a prompt that fits.
            guard !candidateTokens.isEmpty else { continue }
            current = candidate
            tokens = candidateTokens
        }

        // Still too long: keep the tail of the newest message's text and re-render, so the prompt
        // stays a well-formed conversation instead of a spliced token sequence.
        if tokens.count > safeBudget, let last = current.indices.last, current[last].role != .system {
            var attempts = 0
            while tokens.count > safeBudget && attempts < 12 {
                attempts += 1
                let msg = current[last]
                let chars = msg.content.count
                guard chars > 1 else { break }
                let overshoot = Double(tokens.count - safeBudget) / Double(tokens.count)
                let keep = max(1, Int(Double(chars) * (1 - min(0.9, overshoot + 0.02))))
                guard keep < chars else { break }
                current[last] = LLMMessage(role: msg.role, content: String(msg.content.suffix(keep)))
                let trimmed = encode(current)
                if !trimmed.isEmpty { tokens = trimmed }
            }
        }

        if tokens.count > safeBudget {
            if hasSystem {
                let sysToks = encode([current[0]])
                if sysToks.count < safeBudget - 16 {
                    let keepTail = safeBudget - sysToks.count
                    tokens = sysToks + Array(tokens.suffix(keepTail))
                } else {
                    tokens = Array(tokens.suffix(safeBudget))
                }
            } else {
                tokens = Array(tokens.suffix(safeBudget))
            }
        }
        return (current, tokens)
    }

    static func preflight(
        descriptor: LLMDescriptor,
        capabilities: LLMDeviceCapabilities = .current(cacheRoot: CacheLocation.cacheRootOverride),
        backend: LLMBackendPreference = .auto,
        alreadyDownloaded: Bool,
        checkHardware: Bool = true,
        cachePath: String = CacheLocation.root,
        freeDiskBytes: UInt64? = nil
    ) throws -> LLMPreflightResult {
        var warnings: [String] = []
        let compat = descriptor.checkCompatibility(
            on: capabilities,
            preferredBackend: backend,
            alreadyDownloaded: true
        )
        if case .unsupported(let reason) = compat {
            if checkHardware {
                let lower = reason.lowercased()
                let isBackendIssue = lower.contains("metal") || lower.contains("cuda")
                    || lower.contains("vulkan") || lower.contains("cpu is not supported")
                    || lower.contains("gpu backend")
                if isBackendIssue && !lower.contains("memory") {
                    throw formatError(LLMError.unsupportedBackend(reason))
                }
                throw formatError(LLMError.incompatibleHardware(reason))
            } else {
                warnings.append("Warning: \(reason) (ignored via --no-hardware-check).")
            }
        }

        if !alreadyDownloaded {
            let availDisk = freeDiskBytes ?? capabilities.freeDiskBytes ?? DiskSpaceCheck.freeBytes(atPath: cachePath)
            try DiskSpaceCheck.validate(
                requiredBytes: descriptor.approximateBytes,
                headroomBytes: DiskSpaceCheck.defaultHeadroomBytes,
                availableBytes: availDisk,
                cachePath: cachePath,
                modelName: descriptor.displayName
            )
        }

        return LLMPreflightResult(backend: compat.backend, warnings: warnings)
    }

    static func formatDownloadError(_ error: Error, entry: CuratedLLM, descriptor: LLMDescriptor) -> RunError {
        if let runError = error as? RunError {
            return runError
        }
        let repo = descriptor.repo ?? entry.id
        let revision = descriptor.revision ?? "main"
        if let storeError = error as? ModelStoreError {
            switch storeError {
            case .notInRepo:
                return RunError(
                    "Could not download \(entry.displayName): weights were not found at \(repo)@\(revision). " +
                    "Set HF_TOKEN if the repository is private, or pass --model-path <file.antk>."
                )
            case .unreachable(let detail):
                let upper = detail.uppercased()
                if upper.contains("HTTP 401") || upper.contains("HTTP 403") {
                    return RunError(
                        "Could not download \(entry.displayName): access denied for \(repo). " +
                        "Run `hf auth login` or set HF_TOKEN with access to this repository, or pass --model-path <file.antk>."
                    )
                }
                if upper.contains("HTTP 404") {
                    return RunError(
                        "Could not download \(entry.displayName): repository \(repo)@\(revision) was not found. " +
                        "Run `hf auth login` or set HF_TOKEN if it is private, or pass --model-path <file.antk>."
                    )
                }
                return RunError(
                    "Could not download \(entry.displayName): \(detail). " +
                    "Check your network connection or pass --model-path <file.antk>."
                )
            case .pinMismatch(let detail), .integrityCheckFailed(let detail):
                return RunError(
                    "Download verification failed for \(entry.displayName): \(detail). " +
                    "Retry `\(Invocation.name) pull \(entry.id)` or pass --model-path <file.antk>."
                )
            default:
                return RunError(
                    "Could not download \(entry.displayName): \(storeError.description). " +
                    "Pass --model-path <file.antk> or set DAL_LLM_DIR."
                )
            }
        }
        return RunError(
            "Could not download \(entry.displayName): \(error). Pass --model-path <file.antk> or set DAL_LLM_DIR."
        )
    }

    static func emitWarnings(_ warnings: [String], palette: Palette, quiet: Bool) {
        guard !quiet else { return }
        for warning in warnings {
            let styled = (palette.enabled && Terminal.isTTY(STDERR_FILENO)) ? palette.warn(warning) : warning
            Terminal.writeError("\(styled)\n")
        }
    }

    static func ensureDownloaded(
        entry: CuratedLLM,
        editionPreference: LLMEditionPreference? = nil,
        modelDir: String? = nil,
        backend: LLMBackendPreference = .auto,
        checkHardware: Bool = true,
        progress: Progress? = nil,
        quiet: Bool = false,
        palette: Palette = Palette(enabled: false),
        downloadsDirectory: String = DownloadState.defaultDirectory(),
        onBytes: (@Sendable (_ completed: Int64, _ total: Int64) -> Void)? = nil
    ) async throws -> (file: ResolvedLLMFile, alreadyDownloaded: Bool) {
        // With no edition named, Silver runs: a cached Standard file never stands in for it.
        let wanted = editionPreference ?? entry.defaultEdition
        let avail = LLMCatalog.findLocalEditions(for: entry, extraDir: modelDir)
        if let local = avail.resolved(for: wanted) {
            if let desc = entry.descriptor(for: wanted) {
                let check = try preflight(
                    descriptor: desc,
                    backend: backend,
                    alreadyDownloaded: true,
                    checkHardware: checkHardware
                )
                emitWarnings(check.warnings, palette: palette, quiet: quiet)
            }
            return (local, true)
        }

        guard let descriptor = entry.downloadableDescriptor(for: wanted),
              let repo = descriptor.repo,
              let revision = descriptor.revision,
              let file = descriptor.file else {
            if wanted == .silver, avail.standard != nil {
                throw RunError(
                    "Desert Ant Silver weights for \(entry.id) are not published for automatic download yet. " +
                    "The Standard edition is on disk: pass --standard to run it."
                )
            }
            if wanted == .silver, entry.downloadableDescriptor(for: .standard) != nil {
                throw RunError(
                    "Desert Ant Silver weights for \(entry.id) are not published for automatic download yet. " +
                    "Run `\(Invocation.name) pull \(entry.id) --standard` for the standard edition, or pass --model-path <file.antk>."
                )
            }
            if wanted == .standard, entry.downloadableDescriptor(for: .silver) != nil {
                throw RunError(
                    "Standard weights for \(entry.id) are not published for automatic download yet. " +
                    "Run `\(Invocation.name) pull \(entry.id)` for Desert Ant Silver, or pass --model-path <file.antk>."
                )
            }
            throw RunError(
                "\(entry.displayName) is not published for automatic download yet. " +
                "Pass --model-path <file.antk> or set DAL_LLM_DIR."
            )
        }

        let editionSlug = DownloadState.editionSlug(wanted)
        let lockKey = "llm-\(entry.id)-\(editionSlug)"
        let waitStartedAt = Date()

        return try await DownloadLock.withLockStatus(
            key: lockKey,
            onWaiting: {
                guard let rec = DownloadState.read(
                    model: entry.id,
                    edition: editionSlug,
                    directory: downloadsDirectory
                ) else {
                    progress?.update(nil, label: "Waiting for \(entry.displayName) download")
                    return
                }
                if rec.state == .downloading || rec.state == .verifying {
                    onBytes?(rec.completedBytes, rec.totalBytes)
                    if rec.totalBytes > 0 {
                        let done = LLMMemory.formatBytes(UInt64(max(0, rec.completedBytes)))
                        let total = LLMMemory.formatBytes(UInt64(rec.totalBytes))
                        let frac = min(1.0, Double(rec.completedBytes) / Double(rec.totalBytes))
                        progress?.update(frac, label: "Downloading \(entry.displayName)  \(done) of \(total)")
                    } else {
                        progress?.update(nil, label: "Downloading \(entry.displayName)")
                    }
                }
            }
        ) { didWait in
            // Re-check disk now that we hold the lock: a concurrent pull may have just finished it.
            let latestAvail = LLMCatalog.findLocalEditions(for: entry, extraDir: modelDir)
            if let local = latestAvail.resolved(for: wanted) {
                let check = try preflight(
                    descriptor: descriptor,
                    backend: backend,
                    alreadyDownloaded: true,
                    checkHardware: checkHardware
                )
                emitWarnings(check.warnings, palette: palette, quiet: quiet)
                return (local, !didWait)
            }

            let cacheOverride = CacheLocation.cacheRootOverride
            let store = ModelStore(cacheRoot: cacheOverride)
            let shaMap = descriptor.pinnedSHA256.map { [file: $0] } ?? [:]
            let weightSpec = ModelSpec(repo: repo, revision: revision, files: [file], sha256: shaMap)
            let cachedInStore = store.isDownloaded(weightSpec)

            if cachedInStore {
                let preflightResult = try preflight(
                    descriptor: descriptor,
                    backend: backend,
                    alreadyDownloaded: true,
                    checkHardware: checkHardware,
                    cachePath: CacheLocation.root
                )
                emitWarnings(preflightResult.warnings, palette: palette, quiet: quiet)
                let stored = store.storedModel(for: weightSpec)
                let weightPath = URL(fileURLWithPath: stored.rootPath).appendingPathComponent(file).path
                var tokenizerPath: String? = nil
                if let tf = descriptor.tokenizerFile, !tf.isEmpty {
                    let tokSpec = ModelSpec(repo: repo, revision: revision, files: [tf])
                    if let tokStored = try? await store.download(tokSpec) {
                        tokenizerPath = URL(fileURLWithPath: tokStored.rootPath).appendingPathComponent(tf).path
                    }
                }
                let resolvedTok = tokenizerPath ?? LLMCatalog.findTokenizer(
                    near: weightPath,
                    entry: entry,
                    searchDirs: LLMCatalog.searchDirectories(extraDir: modelDir)
                )
                let resolved = ResolvedLLMFile(
                    weightPath: weightPath,
                    tokenizerPath: resolvedTok,
                    edition: wanted.edition,
                    fileSizeBytes: LLMCatalog.fileSize(weightPath)
                )
                return (resolved, !didWait)
            }

            // If we waited for another downloader that ended in failure or cancellation,
            // exit with its result rather than launching a second download behind it.
            if didWait,
               let prior = DownloadState.read(model: entry.id, edition: editionSlug, directory: downloadsDirectory),
               let updated = DownloadState.parseISO8601(prior.updatedAt),
               updated.timeIntervalSince(waitStartedAt) >= -1.0 {
                if prior.state == .cancelled {
                    throw DownloadCancelledError(model: entry.displayName)
                }
                if prior.state == .failed {
                    throw RunError(prior.error ?? "Could not download \(entry.displayName).")
                }
            }

            let tracker = DownloadState.Tracker(
                model: entry.id,
                edition: editionSlug,
                displayName: entry.displayName,
                totalBytes: Int64(descriptor.approximateBytes),
                directory: downloadsDirectory
            )

            do {
                let preflightResult = try preflight(
                    descriptor: descriptor,
                    backend: backend,
                    alreadyDownloaded: false,
                    checkHardware: checkHardware,
                    cachePath: CacheLocation.root
                )
                emitWarnings(preflightResult.warnings, palette: palette, quiet: quiet)
            } catch {
                let msg = (error as? RunError)?.description ?? "\(error)"
                tracker.finishFailed(msg)
                throw error
            }

            tracker.start()
            progress?.update(0, label: "Downloading \(entry.displayName)")

            let weightPath: String
            var tokenizerPath: String? = nil
            do {
                let downloaded = try await DownloadState.runTracked(tracker: tracker) {
                    final class MonotonicBytes: @unchecked Sendable {
                        private let lock = NSLock()
                        private var highest: Int64 = 0
                        func advance(_ done: Int64) -> Int64 {
                            lock.withLock {
                                if done > highest { highest = done }
                                return highest
                            }
                        }
                    }
                    let highWater = MonotonicBytes()
                    let onProgress: @Sendable (DownloadProgress) -> Void = { p in
                        let monotonicDone = highWater.advance(p.completedBytes)
                        let effectiveTotal = max(p.totalBytes, monotonicDone)
                        tracker.update(completedBytes: monotonicDone, totalBytes: effectiveTotal)
                        onBytes?(monotonicDone, effectiveTotal)
                        if effectiveTotal > 0 {
                            let done = LLMMemory.formatBytes(UInt64(max(0, monotonicDone)))
                            let total = LLMMemory.formatBytes(UInt64(effectiveTotal))
                            let frac = min(1.0, Double(monotonicDone) / Double(effectiveTotal))
                            progress?.update(frac, label: "Downloading \(entry.displayName)  \(done) of \(total)")
                        } else {
                            progress?.update(nil, label: "Downloading \(entry.displayName)")
                        }
                    }

                    // Fetch weights and sibling tokenizer in one ModelSpec when present so ModelStore
                    // issues one Hub tree listing and reuses one Xet/HTTP session across both files.
                    // If the optional tokenizer fails (missing or transient), fall back to weights alone
                    // while keeping monotonic progress so completed weights are never lost.
                    let tf = descriptor.tokenizerFile?.isEmpty == false ? descriptor.tokenizerFile : nil
                    let stored: StoredModel
                    var tPath: String? = nil
                    if let tf, tf != file {
                        let combinedSpec = ModelSpec(repo: repo, revision: revision, files: [file, tf], sha256: shaMap)
                        do {
                            stored = try await store.download(combinedSpec, progress: onProgress)
                            tPath = URL(fileURLWithPath: stored.rootPath).appendingPathComponent(tf).path
                        } catch let storeErr as ModelStoreError {
                            let isTokenizerMissing = storeErr.isMissingFile && "\(storeErr)".contains(tf)
                            let weightAlreadyOnDisk = FileManager.default.fileExists(
                                atPath: URL(fileURLWithPath: store.location(of: weightSpec)).appendingPathComponent(file).path
                            )
                            if isTokenizerMissing || (weightAlreadyOnDisk && !(tracker.isCancelled)) {
                                stored = try await store.download(weightSpec, progress: onProgress)
                            } else {
                                throw storeErr
                            }
                        }
                    } else {
                        stored = try await store.download(weightSpec, progress: onProgress)
                    }
                    let wPath = URL(fileURLWithPath: stored.rootPath).appendingPathComponent(file).path
                    return (wPath, tPath)
                }
                weightPath = downloaded.0
                tokenizerPath = downloaded.1
            } catch let cancelled as DownloadCancelledError {
                tracker.finishCancelled()
                throw cancelled
            } catch {
                if tracker.isCancelled || error is CancellationError {
                    tracker.finishCancelled()
                    throw DownloadCancelledError(model: entry.displayName)
                }
                let failure = formatDownloadError(error, entry: entry, descriptor: descriptor)
                tracker.finishFailed(failure.description)
                // The other edition on disk is named, never run in place of the one asked for.
                if wanted == .silver, latestAvail.standard != nil {
                    throw RunError("\(failure.description) The Standard edition is on disk: pass --standard to run it.")
                }
                throw failure
            }

            let finalSize = LLMCatalog.fileSize(weightPath)
            tracker.finishDone(finalBytes: Int64(finalSize))

            let resolvedTok = tokenizerPath ?? LLMCatalog.findTokenizer(
                near: weightPath,
                entry: entry,
                searchDirs: LLMCatalog.searchDirectories(extraDir: modelDir)
            )
            let resolved = ResolvedLLMFile(
                weightPath: weightPath,
                tokenizerPath: resolvedTok,
                edition: wanted.edition,
                fileSizeBytes: finalSize
            )
            return (resolved, false)
        }
    }
    static func formatError(_ error: Error, path: String? = nil) -> RunError {
        if let runError = error as? RunError {
            return runError
        }
        func clean(_ text: String) -> String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.hasSuffix(".") ? String(trimmed.dropLast()) : trimmed
        }
        if let llmError = error as? LLMError {
            switch llmError {
            case .incompatibleHardware(let reason):
                let fitting = ModelPicker.rankLLMs()
                    .filter { $0.compatible && $0.fit != .tooLarge }
                    .prefix(4)
                    .map(\.id)
                let fitHint = fitting.isEmpty
                    ? ""
                    : " Models that fit on this machine: \(fitting.joined(separator: ", "))."
                return RunError("\(clean(reason)).\(fitHint) Pass --no-hardware-check to override.")
            case .unsupportedBackend(let reason):
                let body = clean(reason)
                if body.lowercased().contains("diffusiongemma") {
                    return RunError("\(body).")
                }
                return RunError("\(body). Try --backend auto or --backend cpu.")
            case .missingTokenizer(let reason):
                return RunError("Missing tokenizer (\(clean(reason))). Place tokenizer.json beside the .antk file.")
            case .loadFailed(let reason):
                if let path {
                    return RunError("Could not load \(path): \(clean(reason)).")
                }
                return RunError("Could not load model: \(clean(reason)).")
            case .nonFiniteLogits(let step):
                return RunError("Model produced non-finite logits at token step \(step). Try a lower temperature or --backend cpu.")
            case .unsupportedFamily(let reason):
                return RunError("Unsupported model format: \(clean(reason)).")
            case .invalidInput(let reason):
                return RunError("Invalid request: \(clean(reason)).")
            }
        }
        if let path {
            return RunError("Could not load \(path): \(clean("\(error)")).")
        }
        return RunError("\(clean("\(error)")).")
    }

    static func warnIfBackendFallback(_ session: LLMSession, palette: Palette, quiet: Bool) {
        guard let reason = session.backendFallbackReason, !quiet else { return }
        let text = reason.hasSuffix(".") ? "Notice: \(reason)" : "Notice: \(reason)."
        let styled = (palette.enabled && Terminal.isTTY(STDERR_FILENO)) ? palette.warn(text) : text
        Terminal.writeError("\(styled)\n")
    }

    static func openSession(
        _ llm: LLM,
        instructions: String? = nil,
        context: Int? = nil,
        backend: LLMBackendPreference? = nil
    ) throws -> LLMSession {
        do {
            return try llm.session(instructions: instructions, context: context, backend: backend)
        } catch {
            throw formatError(error)
        }
    }

    static func resolveLocalPath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        guard !trimmed.isEmpty else { return nil }
        let expanded = NSString(string: trimmed).expandingTildeInPath
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: expanded, isDirectory: &isDir) else { return nil }
        if !isDir.boolValue {
            return expanded.lowercased().hasSuffix(".antk") ? expanded : nil
        }
        guard let items = try? fm.contentsOfDirectory(atPath: expanded) else { return nil }
        let antks = items.filter { $0.lowercased().hasSuffix(".antk") }.sorted()
        guard !antks.isEmpty else { return nil }
        let preferred = antks.first { $0.lowercased().contains("silver") } ?? antks[0]
        return (expanded as NSString).appendingPathComponent(preferred)
    }

    static func resolveContext(
        _ option: LLMContextOption?,
        entry: CuratedLLM?,
        edition: LLMEdition? = nil
    ) -> Int? {
        guard let option else { return nil }
        let maxPos: Int? = {
            guard let entry else { return nil }
            let desc = (edition == .desertAnt ? entry.descriptor : entry.silverDescriptor) ?? entry.descriptor
            return desc.flatMap { $0.maxPositions > 0 ? $0.maxPositions : nil }
        }()
        return option.resolve(maxPositions: maxPos)
    }

    static func load(
        modelQuery: String?,
        modelPath: String?,
        modelDir: String?,
        editionPreference: LLMEditionPreference? = nil,
        context: Int? = nil,
        contextOption: LLMContextOption? = nil,
        backend: LLMBackendPreference = .auto,
        checkHardware: Bool = true,
        progress: Progress? = nil,
        quiet: Bool = false,
        palette: Palette = Palette(enabled: false)
    ) async throws -> LoadedLLM {
        let resolvedPath: String
        let tokenizerPath: String?
        let entry: CuratedLLM?
        let edition: LLMEdition
        let fileSizeBytes: UInt64
        let searchDirs = LLMCatalog.searchDirectories(extraDir: modelDir)

        if let explicit = modelPath {
            guard let foundPath = resolveLocalPath(explicit) else {
                let expanded = NSString(string: explicit).expandingTildeInPath
                throw RunError("Model file not found at \(expanded).")
            }
            resolvedPath = foundPath
            entry = modelQuery.flatMap(LLMCatalog.resolve) ?? LLMCatalog.inferEntry(fromPath: foundPath)
            tokenizerPath = LLMCatalog.findTokenizer(near: foundPath, entry: entry, searchDirs: searchDirs)
            edition = LLMEdition.detect(fromPath: foundPath)
            fileSizeBytes = LLMCatalog.fileSize(foundPath)
        } else if let rawQuery = modelQuery {
            let (query, suffixEdition) = LLMCatalog.parseModelSpec(rawQuery)
            let effectiveEdition = editionPreference ?? suffixEdition
            if let localPath = resolveLocalPath(rawQuery) ?? resolveLocalPath(query) {
                resolvedPath = localPath
                entry = LLMCatalog.inferEntry(fromPath: localPath)
                tokenizerPath = LLMCatalog.findTokenizer(near: localPath, entry: entry, searchDirs: searchDirs)
                edition = LLMEdition.detect(fromPath: localPath)
                fileSizeBytes = LLMCatalog.fileSize(localPath)
            } else if rawQuery.hasSuffix(".antk") || rawQuery.hasPrefix("/") || rawQuery.hasPrefix("./") || rawQuery.hasPrefix("~/") {
                let expanded = NSString(string: rawQuery).expandingTildeInPath
                throw RunError("Model file not found at \(expanded).")
            } else if let matched = LLMCatalog.resolve(query) {
                let (found, _) = try await ensureDownloaded(
                    entry: matched,
                    editionPreference: effectiveEdition,
                    modelDir: modelDir,
                    backend: backend,
                    checkHardware: checkHardware,
                    progress: progress,
                    quiet: quiet,
                    palette: palette
                )
                resolvedPath = found.weightPath
                tokenizerPath = found.tokenizerPath
                entry = matched
                edition = found.edition
                fileSizeBytes = found.fileSizeBytes
            } else {
                let suggestions = LLMCatalog.suggestMatches(for: rawQuery)
                if !suggestions.isEmpty {
                    let names = suggestions.map(\.id).joined(separator: ", ")
                    throw RunError("No language model named \(rawQuery). Did you mean: \(names)? Or run `\(Invocation.name) chat` to pick interactively.")
                }
                throw RunError("No language model named \(rawQuery). Run `\(Invocation.name) models` to list models or `\(Invocation.name) init` for guided setup.")
            }
        } else {
            guard let (matched, found) = LLMCatalog.defaultLocalModel(edition: editionPreference, extraDir: modelDir) else {
                throw RunError(
                    "No local language model downloaded yet. Run `\(Invocation.name) init` or `\(Invocation.name) chat` to pick one for this machine."
                )
            }
            resolvedPath = found.weightPath
            tokenizerPath = found.tokenizerPath
            entry = matched
            edition = found.edition
            fileSizeBytes = found.fileSizeBytes
        }

        progress?.update(nil, label: "Loading \(entry?.displayName ?? URL(fileURLWithPath: resolvedPath).deletingPathExtension().lastPathComponent)")

        let effectiveContext = context ?? resolveContext(contextOption, entry: entry, edition: edition)
        let llm: LLM
        do {
            // Pass discovered sibling tokenizer directly so we never load multi-GB weights twice.
            llm = try LLM.load(
                path: resolvedPath,
                tokenizerPath: tokenizerPath,
                chatFormat: entry?.chatFormat,
                context: effectiveContext,
                backend: backend,
                checkHardware: checkHardware
            )
            if llm.tokenizer == nil {
                throw RunError("No tokenizer found for \(resolvedPath). Place tokenizer.json beside the .antk file.")
            }
        } catch let e as RunError {
            throw e
        } catch {
            throw formatError(error, path: resolvedPath)
        }

        let fallbackName = URL(fileURLWithPath: resolvedPath).deletingPathExtension().lastPathComponent
        return LoadedLLM(
            modelID: entry?.id ?? fallbackName,
            displayName: entry?.displayName ?? fallbackName,
            edition: edition,
            weightPath: resolvedPath,
            tokenizerPath: tokenizerPath,
            fileSizeBytes: fileSizeBytes,
            requestedContext: effectiveContext,
            llm: llm
        )
    }

    static func stopTokens(for llm: LLM, extraStops: [String] = []) -> Set<Int> {
        var stops: Set<Int> = [llm.info.eos]
        if let tokenizer = llm.tokenizer {
            for s in llm.chatFormat.stopTokenStrings() {
                if let id = tokenizer.tokenID(for: s) { stops.insert(id) }
            }
            for s in extraStops {
                if let id = tokenizer.tokenID(for: s) { stops.insert(id) }
            }
        }
        return stops
    }

    static func makeOptions(
        maxTokens: Int,
        temperature: Float,
        seed: UInt64,
        noSpec: Bool,
        stopTokens: Set<Int>?,
        diffusion: LLMDiffusionOptions? = nil,
        thinking: Bool? = nil
    ) -> LLMOptions {
        if temperature > 0 {
            return LLMOptions(
                maxTokens: maxTokens,
                temperature: temperature,
                topP: 0.95,
                topK: 40,
                seed: seed,
                stopTokens: stopTokens,
                diffusion: diffusion,
                thinking: thinking,
                speculative: !noSpec
            )
        }
        return LLMOptions(
            maxTokens: maxTokens,
            temperature: 0,
            seed: seed,
            stopTokens: stopTokens,
            diffusion: diffusion,
            thinking: thinking,
            speculative: !noSpec
        )
    }

    static func makeDiffusionOptions(
        canvasLength: Int?,
        entropyBound: Float?,
        maxSteps: Int?,
        seed: UInt64,
        isDiffusionModel: Bool
    ) throws -> LLMDiffusionOptions? {
        let hasExplicit = canvasLength != nil || entropyBound != nil || maxSteps != nil
        guard isDiffusionModel || hasExplicit else { return nil }
        let opts = LLMDiffusionOptions(
            canvasLength: canvasLength ?? LLMDiffusionOptions.defaultCanvasLength,
            maxDenoisingSteps: maxSteps ?? 48,
            entropyBound: entropyBound ?? 0.1,
            seed: seed == 0 ? 42 : seed
        )
        do {
            try opts.validate()
        } catch {
            throw RunError("\(error)")
        }
        return opts
    }

    static func streamTurn(
        session: LLMSession,
        llm: LLM,
        messages: [LLMMessage],
        options: LLMOptions,
        speculative: Bool,
        noThink: Bool = false,
        isFollowUp: Bool = false,
        followUpUserText: String? = nil,
        tools: [ServeToolDefinition] = [],
        toolChoice: String? = nil,
        reasoningEffort: String? = nil,
        ignoreEOS: Bool = false,
        minTokens: Int = 0,
        nativeStopTokens: Set<Int> = [],
        prefixCache: SessionPrefixCache? = nil,
        onCompaction: ((_ tokensBefore: Int, _ tokensAfter: Int, _ droppedMessages: Int, _ contextWindow: Int) -> Void)? = nil,
        onDiffusionStep: ((LLMDiffusionEvent) -> Bool)? = nil,
        onChunk: @escaping (String) -> Bool
    ) throws -> LLMStreamResult {
        guard let tokenizer = llm.tokenizer else {
            throw RunError("Model has no tokenizer loaded.")
        }

        // Multimodal vision path: when any message contains decoded `LLMImage` parts,
        // dispatch through `LLMSession.stream(_ messages:)` so the native vision encoder runs.
        if messages.contains(where: { $0.hasMultimodalParts }) {
            return try streamMultimodalTurn(
                session: session,
                llm: llm,
                messages: messages,
                options: options,
                speculative: speculative,
                noThink: noThink,
                tools: tools,
                toolChoice: toolChoice,
                prefixCache: prefixCache,
                onDiffusionStep: onDiffusionStep,
                onChunk: onChunk
            )
        }

        let effectiveThinking: Bool? = noThink ? false : options.thinking
        let usesNativeTools = ServeToolCodec.usesNativeToolTemplate(for: llm.chatFormat)
        let renderFull: ([LLMMessage]) throws -> String = { msgs in
            var s: String
            if usesNativeTools && (llm.chatFormat == .inkling || !tools.isEmpty || reasoningEffort != nil) {
                s = try ServeToolCodec.renderNativePrompt(
                    chatFormat: llm.chatFormat,
                    template: llm.chatTemplate,
                    messages: msgs,
                    tools: tools,
                    toolChoice: toolChoice,
                    thinking: effectiveThinking,
                    reasoningEffort: reasoningEffort
                )
            } else {
                do {
                    s = try llm.formatPrompt(messages: msgs, addGenerationPrompt: true, thinking: effectiveThinking)
                } catch {
                    throw formatError(error)
                }
            }
            if llm.chatFormat == .inkling && s.hasSuffix("<|end_message|>\n") {
                s.removeLast()
            }
            return s
        }
        var formatted: String
        if isFollowUp, let userText = followUpUserText {
            formatted = llm.chatFormat.formatTurn(user: userText, instructions: nil, isFirstTurn: false, thinking: effectiveThinking)
            if llm.chatFormat == .inkling && formatted.hasSuffix("<|end_message|>\n") {
                formatted.removeLast()
            }
            if llm.chatFormat == .inkling && effectiveThinking == false && !tools.isEmpty {
                formatted += "<|message_model|><|content_thinking|><|end_message|>"
            }
        } else {
            formatted = try renderFull(messages)
        }

        var promptIDs = tokenizer.encode(formatted)
        guard !promptIDs.isEmpty else {
            throw RunError("Prompt encoded to zero tokens.")
        }

        var clampedOptions = options
        var forceFreshGenerate = false
        var activeMessages = messages
        if llm.info.isDiffusion, session.contextLength > 0 {
            let canvasLen = max(1, (clampedOptions.diffusion ?? .default).canvasLength)
            let maxPromptBudget = max(32, session.contextLength - canvasLen)
            if promptIDs.count > maxPromptBudget {
                let tokensBefore = promptIDs.count
                let msgsBefore = activeMessages.count
                let fitted = fitMessagesToPromptBudget(messages: activeMessages, maxPromptTokens: maxPromptBudget) { candidate in
                    guard let str = try? renderFull(candidate) else { return [] }
                    return tokenizer.encode(str)
                }
                if !fitted.tokens.isEmpty {
                    activeMessages = fitted.messages
                    promptIDs = fitted.tokens
                    if let rerendered = try? renderFull(activeMessages) {
                        formatted = rerendered
                    }
                } else {
                    promptIDs = Array(promptIDs.suffix(maxPromptBudget))
                }
                if promptIDs.count < tokensBefore {
                    onCompaction?(tokensBefore, promptIDs.count, max(0, msgsBefore - activeMessages.count), session.contextLength)
                }
            }
        }
        if !llm.info.isDiffusion, session.contextLength > 0 {
            let usable = usableContextBudget(session.contextLength)
            let maxPromptBudget = max(32, usable - min(64, max(1, usable / 4)))
            if isFollowUp, prefixCache == nil, session.position == 0 || session.position + promptIDs.count >= usable {
                // The follow-up delta only makes sense on top of the cached conversation. Once the
                // cache is gone, render the whole history (system prompt and BOS included) instead.
                session.reset()
                forceFreshGenerate = true
                if !messages.isEmpty {
                    formatted = try renderFull(messages)
                } else if let userText = followUpUserText {
                    formatted = try renderFull([.user(userText)])
                }
                promptIDs = tokenizer.encode(formatted)
            }
            if promptIDs.count > maxPromptBudget {
                let tokensBefore = promptIDs.count
                let msgsBefore = activeMessages.count
                if !isFollowUp || forceFreshGenerate || prefixCache != nil {
                    let fitted = fitMessagesToPromptBudget(messages: activeMessages, maxPromptTokens: maxPromptBudget) { candidate in
                        guard let str = try? renderFull(candidate) else { return [] }
                        return tokenizer.encode(str)
                    }
                    if !fitted.tokens.isEmpty {
                        activeMessages = fitted.messages
                        promptIDs = fitted.tokens
                        if let rerendered = try? renderFull(activeMessages) {
                            formatted = rerendered
                        }
                    } else {
                        promptIDs = Array(promptIDs.suffix(maxPromptBudget))
                    }
                } else {
                    promptIDs = Array(promptIDs.suffix(maxPromptBudget))
                }
                if promptIDs.count < tokensBefore {
                    onCompaction?(tokensBefore, promptIDs.count, max(0, msgsBefore - activeMessages.count), session.contextLength)
                }
            }
        }

        // Reuse the live KV cache via LCP / rewind / restore points when a prefix cache is supplied.
        var useSend = isFollowUp && !forceFreshGenerate
        var runTokens = promptIDs
        var reusedPrefix = 0
        var systemPrefillSeconds: Double = 0
        var systemPrefilledTokens: Int = 0
        var preparedHeldTokens: Int = 0

        if let cache = prefixCache, !llm.info.isDiffusion, !isFollowUp {
            let tokensUpTo = { (place: PromptPlace) in
                tokens(
                    upTo: place, of: activeMessages, llm: llm, tools: tools, toolChoice: toolChoice,
                    thinking: effectiveThinking, reasoningEffort: reasoningEffort
                )
            }
            let reuse = PromptReuse.prepare(
                session, cached: cache.cachedTokens, prompt: promptIDs, points: &cache.restorePoints,
                limit: session.contextLength > 0 ? usableContextBudget(session.contextLength) : .max, tokensUpTo: tokensUpTo
            )
            (reusedPrefix, systemPrefillSeconds, systemPrefilledTokens) = (reuse.reused, reuse.seconds, reuse.held - reuse.reused)
            preparedHeldTokens = reuse.held
            useSend = reuse.held > 0
            runTokens = Array(promptIDs.dropFirst(reuse.held))
        }

        if session.contextLength > 0 {
            if llm.info.isDiffusion {
                let canvasLen = max(1, (clampedOptions.diffusion ?? .default).canvasLength)
                clampedOptions.maxTokens = clampedDiffusionMaxTokens(
                    requested: clampedOptions.maxTokens,
                    sessionContextLength: session.contextLength,
                    usedTokens: runTokens.count,
                    canvasLength: canvasLen
                )
            } else {
                let usable = usableContextBudget(session.contextLength)
                let usedBefore = useSend ? session.position : 0
                let remaining = max(1, usable - (usedBefore + runTokens.count))
                clampedOptions.maxTokens = max(1, min(clampedOptions.maxTokens, remaining))
            }
        }

        var decoder = tokenizer.makeStreamDecoder(skipSpecialTokens: false)
        let prefilledThinkTag = ServeToolCodec.startedReply(in: formatted, chatFormat: llm.chatFormat)
        var emittedThinkPrefix = false
        var fullText = ""
        let start = Date().timeIntervalSinceReferenceDate
        var firstTokenSeconds: Double? = nil
        var emittedTokens = 0
        var stoppedByNativeEOS = false

        let callback: (Int) -> Bool = { tok in
            if firstTokenSeconds == nil {
                firstTokenSeconds = Date().timeIntervalSinceReferenceDate - start
            }
            emittedTokens += 1
            if ServeEngine.shouldStopOnNativeToken(
                token: tok,
                emittedCount: emittedTokens,
                nativeStops: nativeStopTokens,
                ignoreEOS: ignoreEOS,
                minTokens: minTokens
            ) {
                stoppedByNativeEOS = true
                return false
            }
            let piece = decoder.push(tok)
            if !piece.isEmpty {
                let chunk: String
                if let thinkTag = prefilledThinkTag, !emittedThinkPrefix {
                    emittedThinkPrefix = true
                    chunk = thinkTag + piece
                } else {
                    chunk = piece
                }
                fullText += chunk
                return onChunk(chunk)
            }
            return true
        }

        let preCallPosition = session.position
        let gen = try {
            do {
                return useSend
                    ? try session.send(tokens: runTokens, options: clampedOptions, onDiffusionStep: onDiffusionStep, onToken: callback)
                    : try session.generate(prompt: runTokens, options: clampedOptions, onDiffusionStep: onDiffusionStep, onToken: callback)
            } catch is CancellationError {
                // Keep the warm KV prefix cache aligned with what the session actually holds after rollback.
                if let cache = prefixCache {
                    if preCallPosition > 0 && session.position == preCallPosition {
                        if !isFollowUp && preCallPosition == preparedHeldTokens {
                            cache.record(promptTokens: Array(promptIDs.prefix(preparedHeldTokens)), generatedTokens: [], reusedPrefix: 0)
                        } else if isFollowUp {
                            cache.truncate(to: preCallPosition)
                        } else {
                            cache.reset()
                        }
                    } else {
                        cache.reset()
                    }
                }
                throw CancellationError()
            } catch {
                prefixCache?.reset()
                throw formatError(error)
            }
        }()

        if let cache = prefixCache, !llm.info.isDiffusion {
            if stoppedByNativeEOS {
                cache.reset()
            } else {
                cache.record(promptTokens: promptIDs, generatedTokens: gen.tokens, reusedPrefix: reusedPrefix)
            }
        }

        let tail = decoder.flush()
        if !tail.isEmpty {
            let chunk = (prefilledThinkTag != nil && !emittedThinkPrefix) ? (prefilledThinkTag! + tail) : tail
            emittedThinkPrefix = true
            fullText += chunk
            _ = onChunk(chunk)
        }

        let genPrefillSec = gen.prefillSeconds > 0 ? gen.prefillSeconds : (firstTokenSeconds ?? 0)
        let totalPrefillSeconds = systemPrefillSeconds + genPrefillSec
        let ttftSec = totalPrefillSeconds
        let evalPromptCount = max(gen.promptTokens, runTokens.count) + systemPrefilledTokens
        let promptTps = (totalPrefillSeconds >= 0.0001 && evalPromptCount >= 4)
            ? Double(evalPromptCount) / totalPrefillSeconds
            : 0
        let decodeCount = max(0, gen.tokens.count - (stoppedByNativeEOS ? 1 : 0))
        let decodeTps = (gen.decodeSeconds > 0 && decodeCount >= 2) ? Double(decodeCount) / gen.decodeSeconds : 0
        let memSnap = LLMMemory.currentMemorySnapshot()
        let genStats = session.lastGenerationStats
        let diff = session.lastDiffusionMetrics
        let effectiveCachedPromptTokens = (useSend && gen.promptTokens > runTokens.count + 1) ? 0 : reusedPrefix

        let metrics = LLMGenerationMetrics(
            promptTokens: prefixCache != nil ? promptIDs.count : gen.promptTokens,
            generatedTokens: decodeCount,
            prefillSeconds: totalPrefillSeconds,
            decodeSeconds: gen.decodeSeconds,
            ttftMs: ttftSec * 1000.0,
            promptTokPerSec: promptTps,
            decodeTokPerSec: decodeTps,
            dirtyMemoryBytes: memSnap.dirtyBytes,
            rssMemoryBytes: memSnap.rssBytes,
            cachedPromptTokens: effectiveCachedPromptTokens,
            draftedTokens: genStats?.draftedTokens ?? 0,
            acceptedDraftTokens: genStats?.acceptedDraftTokens ?? 0,
            stopped: gen.stopped || stoppedByNativeEOS,
            speculative: genStats?.usedSpeculation ?? speculative,
            backend: session.backend.displayName,
            tokensPerForward: diff?.tokensPerForward,
            denoisingSteps: diff?.denoisingSteps,
            canvasesCompleted: diff?.canvasesCompleted
        )

        return LLMStreamResult(text: fullText, metrics: metrics)
    }

    private final class MultimodalStreamResultBox: @unchecked Sendable {
        var text = ""
        var firstTokenSeconds: Double? = nil
        var chunkCount = 0
        var error: Error? = nil
        var stoppedByCaller = false
    }

    /// Runs a multimodal (`LLMImage`) turn through `LLMSession.stream(_ messages:)` so the model's
    /// native vision encoder encodes every attached image and caches visual embeddings across turns.
    private static func streamMultimodalTurn(
        session: LLMSession,
        llm: LLM,
        messages: [LLMMessage],
        options: LLMOptions,
        speculative: Bool,
        noThink: Bool,
        tools: [ServeToolDefinition],
        toolChoice: String?,
        prefixCache: SessionPrefixCache?,
        onDiffusionStep: ((LLMDiffusionEvent) -> Bool)?,
        onChunk: @escaping (String) -> Bool
    ) throws -> LLMStreamResult {
        prefixCache?.reset()

        var activeMessages = messages
        if !tools.isEmpty {
            activeMessages = ServeToolCodec.injectTools(into: activeMessages, tools: tools, toolChoice: toolChoice)
        }

        var mmOpts = options
        let ctxLimit = max(256, session.contextLength)
        mmOpts.maxTokens = min(max(1, options.maxTokens), ctxLimit)
        mmOpts.allowToolCalls = !tools.isEmpty
        if noThink {
            mmOpts.thinking = false
        }

        let start = Date().timeIntervalSinceReferenceDate
        let box = MultimodalStreamResultBox()
        let sem = DispatchSemaphore(value: 0)
        let cbBox = UncheckedStreamCallbacks(
            session: session,
            llm: llm,
            onCompaction: nil,
            onDiffusionStep: onDiffusionStep,
            onChunk: onChunk
        )
        let sendableDiff: (@Sendable (LLMDiffusionEvent) -> Bool)? = onDiffusionStep != nil
            ? { @Sendable ev in cbBox.onDiffusionStep?(ev) ?? true }
            : nil
        let streamTask = Task.detached(priority: .userInitiated) {
            defer { sem.signal() }
            do {
                for try await piece in cbBox.session.stream(activeMessages, options: mmOpts, onDiffusionStep: sendableDiff) {
                    if Task.isCancelled {
                        box.stoppedByCaller = true
                        break
                    }
                    if !piece.isEmpty {
                        if box.firstTokenSeconds == nil {
                            box.firstTokenSeconds = Date().timeIntervalSinceReferenceDate - start
                        }
                        box.chunkCount += 1
                        box.text += piece
                        if !cbBox.onChunk(piece) {
                            box.stoppedByCaller = true
                            break
                        }
                    }
                }
            } catch {
                box.error = error
            }
        }

        while sem.wait(timeout: .now() + .milliseconds(25)) == .timedOut {
            if Task.isCancelled {
                streamTask.cancel()
                // Wait unconditionally until the stream task exits so LLMSession is never
                // accessed concurrently by the next turn or session.reset().
                sem.wait()
                throw CancellationError()
            }
        }
        if let err = box.error {
            if err is CancellationError { throw CancellationError() }
            throw formatError(err)
        }

        let totalSec = max(0.0001, Date().timeIntervalSinceReferenceDate - start)
        let ttftSec = box.firstTokenSeconds ?? totalSec
        let decodeSec = max(0.0001, totalSec - ttftSec)
        let generatedTokens: Int = {
            if let tokenizer = llm.tokenizer, !box.text.isEmpty {
                return max(1, tokenizer.encode(box.text).count)
            }
            return max(box.chunkCount, box.text.count / 4)
        }()
        let memSnap = LLMMemory.currentMemorySnapshot()
        let genStats = session.lastGenerationStats
        let promptTokens = genStats?.promptTokens ?? max(0, session.position - generatedTokens)
        let metrics = LLMGenerationMetrics(
            promptTokens: promptTokens,
            generatedTokens: generatedTokens,
            prefillSeconds: ttftSec,
            decodeSeconds: decodeSec,
            ttftMs: ttftSec * 1000.0,
            promptTokPerSec: (ttftSec >= 0.0001 && promptTokens >= 4) ? Double(promptTokens) / ttftSec : 0,
            decodeTokPerSec: generatedTokens > 0 ? Double(generatedTokens) / decodeSec : 0,
            dirtyMemoryBytes: memSnap.dirtyBytes,
            rssMemoryBytes: memSnap.rssBytes,
            cachedPromptTokens: 0,
            draftedTokens: genStats?.draftedTokens ?? 0,
            acceptedDraftTokens: genStats?.acceptedDraftTokens ?? 0,
            stopped: !box.stoppedByCaller,
            speculative: genStats?.usedSpeculation ?? speculative,
            backend: session.backend.displayName
        )
        return LLMStreamResult(text: box.text, metrics: metrics)
    }

    private struct UncheckedStreamCallbacks: @unchecked Sendable {
        let session: LLMSession
        let llm: LLM
        let onCompaction: ((_ tokensBefore: Int, _ tokensAfter: Int, _ droppedMessages: Int, _ contextWindow: Int) -> Void)?
        let onDiffusionStep: ((LLMDiffusionEvent) -> Bool)?
        let onChunk: (String) -> Bool
    }

    /// Runs `streamTurn` inside a cancellable `Task` wired to `cancellationBox`, so pressing Esc
    /// or disconnecting cancels the Swift Task immediately even while the model is still reading
    /// the prompt (prefill chunk cancellation in desert-ant-core).
    static func streamTurnCancellable(
        session: LLMSession,
        llm: LLM,
        messages: [LLMMessage],
        options: LLMOptions,
        speculative: Bool,
        noThink: Bool = false,
        isFollowUp: Bool = false,
        followUpUserText: String? = nil,
        tools: [ServeToolDefinition] = [],
        toolChoice: String? = nil,
        reasoningEffort: String? = nil,
        ignoreEOS: Bool = false,
        minTokens: Int = 0,
        nativeStopTokens: Set<Int> = [],
        prefixCache: SessionPrefixCache? = nil,
        cancellationBox: TurnCancellationBox? = nil,
        onCompaction: ((_ tokensBefore: Int, _ tokensAfter: Int, _ droppedMessages: Int, _ contextWindow: Int) -> Void)? = nil,
        onDiffusionStep: ((LLMDiffusionEvent) -> Bool)? = nil,
        onChunk: @escaping (String) -> Bool
    ) async throws -> LLMStreamResult {
        if cancellationBox?.isCancelled == true {
            throw CancellationError()
        }
        let box = UncheckedStreamCallbacks(
            session: session,
            llm: llm,
            onCompaction: onCompaction,
            onDiffusionStep: onDiffusionStep,
            onChunk: onChunk
        )
        let task = Task.detached(priority: .userInitiated) { () throws -> LLMStreamResult in
            try Task.checkCancellation()
            return try streamTurn(
                session: box.session,
                llm: box.llm,
                messages: messages,
                options: options,
                speculative: speculative,
                noThink: noThink,
                isFollowUp: isFollowUp,
                followUpUserText: followUpUserText,
                tools: tools,
                toolChoice: toolChoice,
                reasoningEffort: reasoningEffort,
                ignoreEOS: ignoreEOS,
                minTokens: minTokens,
                nativeStopTokens: nativeStopTokens,
                prefixCache: prefixCache,
                onCompaction: box.onCompaction,
                onDiffusionStep: box.onDiffusionStep,
                onChunk: box.onChunk
            )
        }
        cancellationBox?.register { task.cancel() }
        defer { cancellationBox?.clear() }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func formatTelemetryLine(_ m: LLMGenerationMetrics, edition: LLMEdition, compact: Bool = false) -> String {
        var parts: [String] = [
            String(format: "%.1f tok/s", m.decodeTokPerSec),
        ]
        if let tpf = m.tokensPerForward, let steps = m.denoisingSteps {
            parts.append(String(format: "%.1f tok/fwd", tpf))
            parts.append("\(steps) steps")
        }
        parts.append(String(format: "%.0fms first token", m.ttftMs))
        // 0 means the platform has no reading, not an empty process: leave it out.
        if m.dirtyMemoryBytes > 0 {
            parts.append("\(LLMMemory.formatBytes(m.dirtyMemoryBytes)) memory")
        }
        if !compact {
            parts.append(edition.rawValue)
        }
        if m.backend == "CPU" {
            parts.append("CPU")
        }
        return parts.joined(separator: "  ·  ")
    }

}
