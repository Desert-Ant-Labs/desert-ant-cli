import Dispatch
import Foundation
import LLM

/// Manages the embedded in-process Desert Ant Scout (`ant-scout`, 1.1GB) companion model
/// for Ant Stride folder sessions (`da chat --dir`, `da run --dir`).
///
/// Design invariants:
/// - Lazy load on first helper/critic call so short sessions pay zero memory or startup cost.
/// - Serial async execution gate so only one load/inference/unload runs at a time without blocking cooperative threads.
/// - Cancellable prefill + decode via `LLMRuntime.streamTurnCancellable` + `TurnCancellationBox`,
///   so `Ctrl-C`, `Esc`, timeouts, `disable()`, and `deactivate()` abort immediately even during prompt prefill.
/// - Non-blocking background auto-download on first use (fails open for the first call instead of freezing the terminal).
/// - Memory headroom check reserving OS/GPU baseline + main model + main KV estimate so Scout never pushes small machines into swap or OOM.
/// - Idle auto-unload (default 10 minutes) guarded by `sessionEpoch`, plus bounded cleanup on `deactivate()`.
/// - Never activates inside a spawned `PrivateServer` child.
final class ScoutRuntime: @unchecked Sendable {
    static let shared = ScoutRuntime()

    static let scoutModelID = "ant-scout"
    static let defaultIdleUnloadSeconds: TimeInterval = 600.0
    static let defaultLargeContext = 32_768
    static let defaultCompactContext = 16_384

    /// Minimum free usable memory headroom above the main model before loading Scout (1.1GB weights + KV/scratch).
    static let minHeadroomBytes: UInt64 = 2_800_000_000
    /// Free usable memory headroom threshold to use 32K Scout context instead of 16K.
    static let largeContextHeadroomBytes: UInt64 = 5_000_000_000
    /// Baseline RAM reserved for the OS and host processes before sizing Scout on unified memory / CPU.
    static let osMemoryReserveBytes: UInt64 = 4_000_000_000
    /// Minimum usable host RAM to fall back to CPU Scout when discrete GPU VRAM is tight.
    static let minCPUFallbackRAMBytes: UInt64 = 12_000_000_000
    /// Host RAM threshold to give CPU fallback Scout 32K context instead of 16K.
    static let largeCPUFallbackRAMBytes: UInt64 = 24_000_000_000
    /// Minimum free disk space required before auto-downloading the 1.1GB Desert Ant Scout companion.
    static let minimumFreeDiskBytes: UInt64 = 2_000_000_000

    /// True when the environment disables network downloads (offline flags or CI).
    static func isOfflineEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        if LocalHelperClient.parseBoolFlag(env["DESERTANT_OFFLINE"], defaultValue: false) { return true }
        if LocalHelperClient.parseBoolFlag(env["HF_HUB_OFFLINE"], defaultValue: false) { return true }
        if LocalHelperClient.parseBoolFlag(env["DAL_OFFLINE"], defaultValue: false) { return true }
        if let ci = env["CI"]?.trimmingCharacters(in: .whitespacesAndNewlines), !ci.isEmpty { return true }
        return false
    }

    /// Evaluates whether `da init` should offer/run the companion Desert Ant Scout download for a chosen model.
    static func shouldPrefetchInInit(
        mainModelID: String,
        mainModelEstimatedBytes: UInt64,
        hasWorkspace: Bool,
        isHarnessEnabled: Bool = HarnessEngine.isHarnessEnabled,
        memory: SystemMemory = .current(),
        freeDiskBytes: UInt64? = CacheLocation.freeDiskBytes,
        alreadyCached: Bool? = nil,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard isHarnessEnabled, hasWorkspace, !isOfflineEnvironment(env) else { return false }
        if let free = freeDiskBytes, free < minimumFreeDiskBytes { return false }
        if let cached = alreadyCached {
            if cached { return false }
        } else if resolveLocalWeights(env: env) != nil {
            return false
        }
        guard LLMCatalog.resolve(scoutModelID) != nil else { return false }
        let decision = Plan.evaluate(
            options: SessionOptions(
                mainModelID: mainModelID,
                mainModelEstimatedBytes: mainModelEstimatedBytes,
                mainContextKVEstimateBytes: Plan.estimatedMainKVBytes(contextLength: nil),
                hasWorkspace: true,
                isPrivateServerProcess: false,
                externalHelperURL: LocalHelperClient.normalizedBaseURL(env["DESERTANT_HELPER_URL"]),
                externalCriticURL: LocalHelperClient.normalizedBaseURL(env["DESERTANT_CRITIC_URL"]),
                allowDownload: true
            ),
            memory: memory,
            env: env
        )
        return decision.isEmbedded
    }

    // MARK: - Planning (Pure, Unit-Testable)

    struct SystemMemory: Equatable, Sendable {
        let totalMemoryBytes: UInt64
        let unifiedMemory: Bool
        let gpuMemoryBytes: UInt64?

        static func current() -> SystemMemory {
            let specs = LLMSystemSpecs.current()
            return SystemMemory(
                totalMemoryBytes: specs.totalMemoryBytes,
                unifiedMemory: specs.unifiedMemory,
                gpuMemoryBytes: specs.gpuMemoryBytes
            )
        }
    }

    struct SessionOptions: Equatable, Sendable {
        let mainModelID: String
        let mainModelEstimatedBytes: UInt64
        let mainContextKVEstimateBytes: UInt64
        let isRemoteMainModel: Bool
        let hasWorkspace: Bool
        let explicitNoScout: Bool
        let explicitDisableReason: String?
        let overrideEnvNoScout: Bool
        let isPrivateServerProcess: Bool
        let externalHelperURL: String?
        let externalCriticURL: String?
        let modelDir: String?
        let preferredBackend: LLMBackendPreference
        let allowDownload: Bool

        init(
            mainModelID: String,
            mainModelEstimatedBytes: UInt64,
            mainContextKVEstimateBytes: UInt64 = 0,
            isRemoteMainModel: Bool = false,
            hasWorkspace: Bool,
            explicitNoScout: Bool = false,
            explicitDisableReason: String? = nil,
            overrideEnvNoScout: Bool = false,
            isPrivateServerProcess: Bool = PrivateServer.isCurrentProcess,
            externalHelperURL: String? = nil,
            externalCriticURL: String? = nil,
            hasExternalHelperURL: Bool = false,
            hasExternalCriticURL: Bool = false,
            modelDir: String? = nil,
            preferredBackend: LLMBackendPreference = .auto,
            allowDownload: Bool = true
        ) {
            self.mainModelID = mainModelID
            self.mainModelEstimatedBytes = mainModelEstimatedBytes
            self.mainContextKVEstimateBytes = mainContextKVEstimateBytes
            self.isRemoteMainModel = isRemoteMainModel
            self.hasWorkspace = hasWorkspace
            self.explicitNoScout = explicitNoScout
            self.explicitDisableReason = explicitDisableReason
            self.overrideEnvNoScout = overrideEnvNoScout
            self.isPrivateServerProcess = isPrivateServerProcess
            self.externalHelperURL = externalHelperURL ?? (hasExternalHelperURL ? "external" : nil)
            self.externalCriticURL = externalCriticURL ?? (hasExternalCriticURL ? "external" : nil)
            self.modelDir = modelDir
            self.preferredBackend = preferredBackend
            self.allowDownload = allowDownload
        }

        var hasExternalHelperURL: Bool { externalHelperURL != nil }
        var hasExternalCriticURL: Bool { externalCriticURL != nil }
    }

    enum Decision: Equatable, Sendable {
        case disabled(reason: String)
        case externalHTTP
        case embedded(contextWindow: Int, backend: LLMBackendPreference)

        var isEmbedded: Bool {
            if case .embedded = self { return true }
            return false
        }
    }

    enum Plan {
        /// Computes usable unified/host memory after reserving OS baseline (max of 4GB or 25% of total RAM).
        static func usableUnifiedMemoryBytes(_ totalMemoryBytes: UInt64) -> UInt64 {
            guard totalMemoryBytes > ScoutRuntime.osMemoryReserveBytes else { return 0 }
            let seventyFivePct = (totalMemoryBytes / 4) * 3
            let minusReserve = totalMemoryBytes - ScoutRuntime.osMemoryReserveBytes
            return min(seventyFivePct, minusReserve)
        }

        /// Rough KV-cache memory estimate for the active main model context window.
        static func estimatedMainKVBytes(contextLength: Int?) -> UInt64 {
            guard let ctx = contextLength, ctx > 0 else { return 500_000_000 }
            if ctx >= 131_072 { return 1_500_000_000 }
            if ctx >= 65_536 { return 1_000_000_000 }
            if ctx >= 32_768 { return 600_000_000 }
            return 300_000_000
        }

        static func evaluate(
            options: SessionOptions,
            memory: SystemMemory,
            env: [String: String] = ProcessInfo.processInfo.environment
        ) -> Decision {
            if options.isPrivateServerProcess {
                return .disabled(reason: "private server child")
            }
            if options.explicitNoScout {
                return .disabled(reason: options.explicitDisableReason ?? "disabled by flag or /scout off")
            }
            if !options.overrideEnvNoScout,
               LocalHelperClient.parseBoolFlag(env["DESERTANT_NO_SCOUT"], defaultValue: false) {
                return .disabled(reason: "disabled by DESERTANT_NO_SCOUT")
            }
            let criticAllowedByEnv = LocalHelperClient.parseBoolFlag(env["DESERTANT_SCOUT_CRITIC"], defaultValue: true)
            if options.hasExternalHelperURL && (options.hasExternalCriticURL || !criticAllowedByEnv) {
                return .externalHTTP
            }
            if !options.hasWorkspace {
                return .disabled(reason: "no working folder connected")
            }
            let normID = options.mainModelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normID == ScoutRuntime.scoutModelID || normID == "scout" || normID == "desert-ant-scout" {
                return .disabled(reason: "main model is Desert Ant Scout")
            }

            // When connected to a non-local `da serve`, the main model lives on another host.
            let localMainBytes: UInt64 = options.isRemoteMainModel
                ? 0
                : (options.mainModelEstimatedBytes &+ options.mainContextKVEstimateBytes)

            // Discrete GPU with separate VRAM (unless user explicitly requested CPU backend):
            // prefer GPU if VRAM fits both models; else fall back to CPU Scout when host RAM has room.
            if !memory.unifiedMemory,
               options.preferredBackend != .cpu,
               let vram = memory.gpuMemoryBytes,
               vram > 0 {
                let gpuHeadroom = vram > localMainBytes ? (vram - localMainBytes) : 0
                if gpuHeadroom >= ScoutRuntime.largeContextHeadroomBytes {
                    return .embedded(contextWindow: ScoutRuntime.defaultLargeContext, backend: options.preferredBackend)
                }
                if gpuHeadroom >= ScoutRuntime.minHeadroomBytes {
                    return .embedded(contextWindow: ScoutRuntime.defaultCompactContext, backend: options.preferredBackend)
                }
                if memory.totalMemoryBytes >= ScoutRuntime.largeCPUFallbackRAMBytes {
                    return .embedded(contextWindow: ScoutRuntime.defaultLargeContext, backend: .cpu)
                }
                if memory.totalMemoryBytes >= ScoutRuntime.minCPUFallbackRAMBytes {
                    return .embedded(contextWindow: ScoutRuntime.defaultCompactContext, backend: .cpu)
                }
                return .disabled(reason: "not enough free memory")
            }

            // Unified memory (Apple silicon or shared-memory GPU) or CPU backend.
            let usableRAM = usableUnifiedMemoryBytes(memory.totalMemoryBytes)
            let headroom = usableRAM > localMainBytes ? (usableRAM - localMainBytes) : 0
            if headroom >= ScoutRuntime.largeContextHeadroomBytes {
                return .embedded(contextWindow: ScoutRuntime.defaultLargeContext, backend: options.preferredBackend)
            }
            if headroom >= ScoutRuntime.minHeadroomBytes {
                return .embedded(contextWindow: ScoutRuntime.defaultCompactContext, backend: options.preferredBackend)
            }
            return .disabled(reason: "not enough free memory")
        }
    }

    // MARK: - Local Weight Discovery

    struct ResolvedWeights: Equatable, Sendable {
        let weightPath: String
        let tokenizerPath: String?
    }

    static func estimatedMainModelBytes(
        modelID: String,
        edition: LLMEdition = .desertAntSilver,
        fallbackBytes: UInt64 = 0
    ) -> UInt64 {
        if let entry = LLMCatalog.resolve(modelID) {
            let pref: LLMEditionPreference = edition == .desertAnt ? .standard : .silver
            let desc = entry.descriptor(for: pref)
            if let est = desc?.estimatedMemoryBytes, est > 0 { return est }
            if entry.defaultEstimatedMemoryBytes > 0 { return entry.defaultEstimatedMemoryBytes }
        }
        return fallbackBytes > 0 ? fallbackBytes : 8_000_000_000
    }

    static func isLoopbackServerURL(_ urlString: String?) -> Bool {
        guard let raw = urlString, let url = URL(string: raw), let host = url.host?.lowercased() else {
            return true
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    static func resolveLocalWeights(
        modelDir: String? = nil,
        env: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = userHomeDirectory()
    ) -> ResolvedWeights? {
        let fm = FileManager.default

        func isRegularReadableFile(_ path: String) -> Bool {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { return false }
            return fm.isReadableFile(atPath: path)
        }

        func siblingTokenizer(for weightPath: String) -> String? {
            let weightURL = URL(fileURLWithPath: weightPath)
            let sameDir = weightURL.deletingLastPathComponent().appendingPathComponent("tokenizer.json").path
            if isRegularReadableFile(sameDir) { return sameDir }
            let parentDir = weightURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("tokenizer.json").path
            if isRegularReadableFile(parentDir) { return parentDir }
            return nil
        }

        func resolveCandidatePath(_ candidate: String) -> ResolvedWeights? {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: candidate, isDirectory: &isDir) else { return nil }
            if !isDir.boolValue {
                guard fm.isReadableFile(atPath: candidate) else { return nil }
                return ResolvedWeights(weightPath: candidate, tokenizerPath: siblingTokenizer(for: candidate))
            }
            let dirCandidates = [
                (candidate as NSString).appendingPathComponent("ant/ant-scout.antk"),
                (candidate as NSString).appendingPathComponent("ant-scout.antk"),
            ]
            for file in dirCandidates where isRegularReadableFile(file) {
                return ResolvedWeights(weightPath: file, tokenizerPath: siblingTokenizer(for: file))
            }
            if let entries = try? fm.contentsOfDirectory(atPath: candidate) {
                for name in entries.sorted() where name.hasSuffix(".antk") {
                    let full = (candidate as NSString).appendingPathComponent(name)
                    if isRegularReadableFile(full) {
                        return ResolvedWeights(weightPath: full, tokenizerPath: siblingTokenizer(for: full))
                    }
                }
            }
            return nil
        }

        // 1. Explicit env override (`DESERTANT_SCOUT_PATH`, file or directory).
        if let raw = env["DESERTANT_SCOUT_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let expanded = WorkspaceConfig.expandPath(raw)
            if let resolved = resolveCandidatePath(expanded) {
                return resolved
            }
        }

        // 2. Standard Desert Ant model catalog discovery (cache dir, DAL_LLM_DIR, --model-dir).
        if let scoutEntry = LLMCatalog.resolve(scoutModelID) {
            let avail = LLMCatalog.findLocalEditions(for: scoutEntry, extraDir: modelDir)
            if let found = avail.standard ?? avail.silver, isRegularReadableFile(found.weightPath) {
                return ResolvedWeights(
                    weightPath: found.weightPath,
                    tokenizerPath: siblingTokenizer(for: found.weightPath) ?? found.tokenizerPath
                )
            }
        }

        // 3. Dedicated local share fallback (`~/.local/share/ant-scout/ant/ant-scout.antk`).
        let fallbackPaths = [
            (homeDirectory as NSString).appendingPathComponent(".local/share/ant-scout/ant/ant-scout.antk"),
            (homeDirectory as NSString).appendingPathComponent(".local/share/ant-scout/ant-scout.antk"),
        ]
        for candidate in fallbackPaths {
            if let resolved = resolveCandidatePath(candidate) {
                return resolved
            }
        }

        return nil
    }

    // MARK: - Stats & Status

    struct Stats: Equatable, Sendable {
        var calls: Int = 0
        var successes: Int = 0
        var failures: Int = 0
        var coldLoads: Int = 0
        var lastLoadMs: Int = 0
    }

    struct StatusSnapshot: Equatable, Sendable {
        let decision: Decision
        let isLoaded: Bool
        let isDownloading: Bool
        let downloadProgress: Double?
        let weightPath: String?
        let activeBackend: String?
        let contextWindow: Int?
        let unavailableReason: String?
        let externalURL: String?
        let stats: Stats

        var oneLineSummary: String {
            switch decision {
            case .externalHTTP:
                let url = externalURL ?? "external"
                return "external (\(url))"
            case .disabled(let reason):
                return "off (\(reason))"
            case .embedded(let ctx, let backend):
                let ctxLabel = ctx >= 1024 ? "\(ctx / 1024)K" : "\(ctx)"
                if isDownloading {
                    if let pct = downloadProgress, pct > 0 {
                        return "Desert Ant Scout (downloading \(Int((min(1.0, pct) * 100.0).rounded()))%)"
                    }
                    return "Desert Ant Scout (downloading 1.1GB in background)"
                }
                if let reason = unavailableReason {
                    return "unavailable (\(reason))"
                }
                if isLoaded {
                    let backendLabel = activeBackend ?? backend.rawValue
                    return "Desert Ant Scout (embedded, \(ctxLabel), \(backendLabel), \(stats.successes)/\(stats.calls) calls)"
                }
                if weightPath != nil {
                    return "Desert Ant Scout (embedded, \(ctxLabel), ready)"
                }
                return "Desert Ant Scout (embedded, \(ctxLabel), downloads on first use)"
            }
        }
    }

    /// Test hook allowing unit tests to inject a deterministic in-process responder without disk weights.
    typealias TestCompletionHandler = @Sendable (
        [HarnessEngine.Message],
        Int,
        Float,
        Bool,
        TimeInterval
    ) -> String?

    // MARK: - Runtime State

    private let stateLock = NSLock()
    private let loadQueue = DispatchQueue(label: "com.desertantlabs.scout.load", qos: .userInitiated)

    private var decision: Decision = .disabled(reason: "not configured")
    private var activeOptions: SessionOptions? = nil
    private var cachedWeights: ResolvedWeights? = nil
    private var unavailableReason: String? = nil
    private var externalURL: String? = nil
    private var downloadAttempted = false
    private var isDownloading = false
    private var downloadProgress: Double? = nil
    private var lastDownloadNotifyAt: TimeInterval = 0
    private var downloadTask: Task<ResolvedWeights?, Never>? = nil
    private var sessionEpoch: UInt64 = 0
    private var stats = Stats()

    private var loadedLLM: LLM? = nil
    private var loadedSession: LLMSession? = nil
    private var loadedBackendName: String? = nil
    private var loadedContextWindow: Int? = nil
    private var idleUnloadWorkItem: DispatchWorkItem? = nil
    private var idleUnloadSeconds: TimeInterval = ScoutRuntime.defaultIdleUnloadSeconds
    private var activeCancelBox: TurnCancellationBox? = nil

    // Serial async execution gate so only one Scout call runs at a time without blocking cooperative threads.
    private var isInferenceBusy = false
    private var inferenceWaiters: [CheckedContinuation<Void, Never>] = []

    private var testHandler: TestCompletionHandler? = nil
    private var statusObserver: (@Sendable (StatusSnapshot) -> Void)? = nil

    init() {}

    /// Registers an optional observer called whenever Scout loads, unloads, downloads, or updates stats.
    func setStatusObserver(_ observer: (@Sendable (StatusSnapshot) -> Void)?) {
        stateLock.withLock {
            statusObserver = observer
        }
    }

    /// True when embedded in-process Scout is active and available for helper/critic calls.
    var isEmbeddedActive: Bool {
        stateLock.withLock {
            if testHandler != nil { return decision.isEmbedded }
            return decision.isEmbedded && unavailableReason == nil
        }
    }

    /// True when the user explicitly turned Scout on via `/scout on` (overriding `DESERTANT_NO_SCOUT`).
    var overridesEnvNoScout: Bool {
        stateLock.withLock {
            activeOptions?.overrideEnvNoScout ?? false
        }
    }

    var currentStatus: StatusSnapshot {
        stateLock.withLock {
            snapshotLocked()
        }
    }

    private func snapshotLocked() -> StatusSnapshot {
        StatusSnapshot(
            decision: decision,
            isLoaded: loadedLLM != nil && loadedSession != nil,
            isDownloading: isDownloading,
            downloadProgress: isDownloading ? downloadProgress : nil,
            weightPath: cachedWeights?.weightPath,
            activeBackend: loadedBackendName,
            contextWindow: loadedContextWindow ?? {
                if case .embedded(let ctx, _) = decision { return ctx }
                return nil
            }(),
            unavailableReason: unavailableReason,
            externalURL: externalURL,
            stats: stats
        )
    }

    private func notifyStatusObserver() {
        let (observer, snap): ((@Sendable (StatusSnapshot) -> Void)?, StatusSnapshot) = stateLock.withLock {
            (statusObserver, snapshotLocked())
        }
        observer?(snap)
    }

    /// Evaluates policy and configures embedded Scout for the current folder session.
    /// Idempotent on no-op metadata syncs so prior load/download failures are not wiped into retry loops.
    @discardableResult
    func activate(
        options: SessionOptions,
        memory: SystemMemory = .current(),
        env: [String: String] = ProcessInfo.processInfo.environment,
        forceRefresh: Bool = false
    ) -> Decision {
        let nextDecision = Plan.evaluate(options: options, memory: memory, env: env)
        let extURL = options.externalHelperURL ?? options.externalCriticURL

        let needsProbe: Bool = stateLock.withLock {
            if !forceRefresh,
               activeOptions == options,
               decision == nextDecision,
               externalURL == extURL {
                return false
            }
            return true
        }
        if !needsProbe {
            return nextDecision
        }

        let resolved: ResolvedWeights? = nextDecision.isEmbedded
            ? Self.resolveLocalWeights(modelDir: options.modelDir, env: env)
            : nil

        let (shouldUnload, cancelBoxToCancel): (Bool, TurnCancellationBox?) = stateLock.withLock {
            let previous = decision
            let previousWeightPath = cachedWeights?.weightPath
            decision = nextDecision
            activeOptions = options
            externalURL = extURL
            cachedWeights = resolved

            if !nextDecision.isEmbedded {
                sessionEpoch &+= 1
                unavailableReason = nil
                isDownloading = false
                downloadProgress = nil
                downloadTask?.cancel()
                downloadTask = nil
                idleUnloadWorkItem?.cancel()
                idleUnloadWorkItem = nil
                let box = activeCancelBox
                return (loadedLLM != nil || loadedSession != nil, box)
            }

            let decisionChanged = previous != nextDecision
            let weightsChanged = previousWeightPath != nil && previousWeightPath != resolved?.weightPath
            if decisionChanged || weightsChanged || forceRefresh {
                sessionEpoch &+= 1
                downloadAttempted = false
                isDownloading = false
                downloadProgress = nil
                downloadTask?.cancel()
                downloadTask = nil
                unavailableReason = nil
            }
            if resolved != nil {
                unavailableReason = nil
            } else if !options.allowDownload {
                unavailableReason = "weights not cached (run `da pull scout`)"
            }
            let unload = (decisionChanged || weightsChanged) && (loadedLLM != nil || loadedSession != nil)
            return (unload, unload ? activeCancelBox : nil)
        }

        cancelBoxToCancel?.cancel()
        if shouldUnload {
            unloadLoadedModelAsync()
        }
        notifyStatusObserver()
        return nextDecision
    }

    /// Disables Scout for the current session and releases any loaded weights from memory.
    func disable(reason: String = "turned off") {
        let (hadModel, cancelBox): (Bool, TurnCancellationBox?) = stateLock.withLock {
            sessionEpoch &+= 1
            decision = .disabled(reason: reason)
            unavailableReason = nil
            isDownloading = false
            downloadProgress = nil
            downloadTask?.cancel()
            downloadTask = nil
            idleUnloadWorkItem?.cancel()
            idleUnloadWorkItem = nil
            let box = activeCancelBox
            return (loadedLLM != nil || loadedSession != nil, box)
        }
        cancelBox?.cancel()
        if hadModel {
            unloadLoadedModelAsync()
        }
        notifyStatusObserver()
    }

    /// Cleanly deactivates Scout when a `da chat` or `da run` session exits and frees memory promptly
    /// without hanging process teardown if a cold load is mid-flight.
    func deactivate() {
        let cancelBox: TurnCancellationBox? = stateLock.withLock {
            sessionEpoch &+= 1
            decision = .disabled(reason: "session ended")
            activeOptions = nil
            cachedWeights = nil
            unavailableReason = nil
            externalURL = nil
            downloadAttempted = false
            isDownloading = false
            downloadProgress = nil
            downloadTask?.cancel()
            downloadTask = nil
            idleUnloadWorkItem?.cancel()
            idleUnloadWorkItem = nil
            statusObserver = nil
            return activeCancelBox
        }
        cancelBox?.cancel()

        // Release weights asynchronously on loadQueue and wait up to 500ms so teardown stays deterministic
        // without ever deadlocking exit if a slow cold load is still running.
        let sem = DispatchSemaphore(value: 0)
        loadQueue.async { [weak self] in
            defer { sem.signal() }
            guard let self else { return }
            self.stateLock.withLock {
                self.loadedSession = nil
                self.loadedLLM = nil
                self.loadedBackendName = nil
                self.loadedContextWindow = nil
            }
        }
        _ = sem.wait(timeout: .now() + 0.5)
    }

    /// Test helper to configure an embedded decision with a mock responder (no weights or network).
    func setTestOverride(
        decision: Decision,
        handler: TestCompletionHandler?
    ) {
        stateLock.withLock {
            self.sessionEpoch &+= 1
            self.decision = decision
            self.testHandler = handler
            self.unavailableReason = nil
            self.isDownloading = false
            self.downloadProgress = nil
            self.stats = Stats()
        }
    }

    func resetTestOverride() {
        let box: TurnCancellationBox? = stateLock.withLock {
            sessionEpoch &+= 1
            testHandler = nil
            statusObserver = nil
            decision = .disabled(reason: "not configured")
            activeOptions = nil
            cachedWeights = nil
            unavailableReason = nil
            externalURL = nil
            downloadAttempted = false
            isDownloading = false
            downloadProgress = nil
            downloadTask?.cancel()
            downloadTask = nil
            stats = Stats()
            idleUnloadWorkItem?.cancel()
            idleUnloadWorkItem = nil
            loadedSession = nil
            loadedLLM = nil
            loadedBackendName = nil
            loadedContextWindow = nil
            return activeCancelBox
        }
        box?.cancel()
    }

    // MARK: - Non-Blocking Turnkey Auto-Download

    /// Starts a single-flight background download of `ant-scout` weights when embedded Scout is active,
    /// weights are missing on disk, downloads are allowed, the host is not offline, and disk has >= 2GB free.
    /// Returns `true` only when a new background download was started (so interactive sessions can show one dim notice).
    @discardableResult
    func prefetchInBackgroundIfNeeded(
        env: [String: String] = ProcessInfo.processInfo.environment,
        freeDiskBytes: UInt64? = CacheLocation.freeDiskBytes
    ) -> Bool {
        let result = resolveOrStartBackgroundDownload(env: env, freeDiskBytes: freeDiskBytes)
        return result.startedDownload
    }

    /// Returns cached weights immediately if available on disk.
    /// If weights are missing and `allowDownload` is true, kicks off a single-flight background download
    /// inside `stateLock` and returns `nil` immediately (fail open) so interactive turns never freeze.
    private func resolveWeightsOrStartBackgroundDownload() -> ResolvedWeights? {
        resolveOrStartBackgroundDownload(
            env: ProcessInfo.processInfo.environment,
            freeDiskBytes: CacheLocation.freeDiskBytes
        ).weights
    }

    private func resolveOrStartBackgroundDownload(
        env: [String: String],
        freeDiskBytes: UInt64?
    ) -> (weights: ResolvedWeights?, startedDownload: Bool) {
        var shouldNotify = false
        var startedDownload = false
        let resolved: ResolvedWeights? = stateLock.withLock {
            guard decision.isEmbedded else { return nil }
            if let existing = cachedWeights {
                return existing
            }
            guard let options = activeOptions else {
                return nil
            }
            // Re-check disk in case `da pull scout` or a background download just finished.
            if let fresh = Self.resolveLocalWeights(modelDir: options.modelDir, env: env) {
                cachedWeights = fresh
                unavailableReason = nil
                isDownloading = false
                downloadProgress = nil
                shouldNotify = true
                return fresh
            }
            if downloadTask != nil {
                return nil
            }
            guard options.allowDownload, !downloadAttempted else {
                if unavailableReason == nil {
                    unavailableReason = "weights not cached (run `da pull scout`)"
                    shouldNotify = true
                }
                return nil
            }
            if Self.isOfflineEnvironment(env) {
                downloadAttempted = true
                unavailableReason = "offline (run `da pull scout` when online)"
                shouldNotify = true
                return nil
            }
            if let free = freeDiskBytes, free < Self.minimumFreeDiskBytes {
                downloadAttempted = true
                unavailableReason = "low disk space (need 2GB free for Desert Ant Scout)"
                shouldNotify = true
                return nil
            }
            downloadAttempted = true
            isDownloading = true
            downloadProgress = 0.0
            lastDownloadNotifyAt = 0
            startedDownload = true
            shouldNotify = true
            let epoch = sessionEpoch
            // Create and store the Task atomically inside `stateLock` so concurrent callers always coalesce
            // and `disable()`/`deactivate()` can always cancel it.
            let task = Task<ResolvedWeights?, Never> { [weak self] in
                guard let self else { return nil }
                defer {
                    self.stateLock.withLock {
                        if self.sessionEpoch == epoch {
                            self.downloadTask = nil
                            self.isDownloading = false
                            self.downloadProgress = nil
                        }
                    }
                    self.notifyStatusObserver()
                }
                guard let scoutEntry = LLMCatalog.resolve(Self.scoutModelID) else {
                    self.stateLock.withLock {
                        if self.sessionEpoch == epoch {
                            self.unavailableReason = "scout entry missing from manifest"
                        }
                    }
                    return nil
                }
                let progress = Progress(
                    palette: Palette(enabled: false),
                    quiet: true,
                    onUpdate: { [weak self] fraction, _ in
                        guard let self, let fraction else { return }
                        let clamped = min(1.0, max(0.0, fraction))
                        let now = Date().timeIntervalSinceReferenceDate
                        let notify: Bool = self.stateLock.withLock {
                            guard self.sessionEpoch == epoch, self.isDownloading else { return false }
                            let prev = self.downloadProgress ?? 0.0
                            let delta = abs(clamped - prev)
                            guard delta >= 0.02 || (now - self.lastDownloadNotifyAt) >= 0.25 || clamped >= 1.0 else {
                                return false
                            }
                            self.downloadProgress = clamped
                            self.lastDownloadNotifyAt = now
                            return true
                        }
                        if notify {
                            self.notifyStatusObserver()
                        }
                    }
                )
                do {
                    let (found, _) = try await LLMRuntime.ensureDownloaded(
                        entry: scoutEntry,
                        editionPreference: nil,
                        modelDir: options.modelDir,
                        backend: options.preferredBackend,
                        checkHardware: false,
                        progress: progress,
                        quiet: true,
                        palette: Palette(enabled: false)
                    )
                    let weights = ResolvedWeights(
                        weightPath: found.weightPath,
                        tokenizerPath: found.tokenizerPath
                    )
                    self.stateLock.withLock {
                        if self.sessionEpoch == epoch {
                            self.cachedWeights = weights
                            self.unavailableReason = nil
                        }
                    }
                    return weights
                } catch {
                    self.stateLock.withLock {
                        if self.sessionEpoch == epoch {
                            self.unavailableReason = "not downloaded (run `da pull scout`)"
                        }
                    }
                    return nil
                }
            }
            downloadTask = task
            return nil
        }

        if shouldNotify {
            notifyStatusObserver()
        }
        return (resolved, startedDownload)
    }

    private func isEpochActive(_ epoch: UInt64) -> Bool {
        stateLock.withLock {
            sessionEpoch == epoch && decision.isEmbedded
        }
    }

    // MARK: - Serial Async Gate

    private func acquireInferenceGate() async {
        let immediate: Bool = stateLock.withLock {
            if !isInferenceBusy {
                isInferenceBusy = true
                return true
            }
            return false
        }
        if immediate { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let runNow: Bool = stateLock.withLock {
                if !isInferenceBusy {
                    isInferenceBusy = true
                    return true
                }
                inferenceWaiters.append(cont)
                return false
            }
            if runNow {
                cont.resume()
            }
        }
    }

    private func releaseInferenceGate() {
        let next: CheckedContinuation<Void, Never>? = stateLock.withLock {
            if !inferenceWaiters.isEmpty {
                return inferenceWaiters.removeFirst()
            }
            isInferenceBusy = false
            return nil
        }
        next?.resume()
    }

    // MARK: - In-Process Inference

    /// Runs a single zero-history stateless completion on embedded Desert Ant Scout.
    /// Returns `nil` on disable, missing weights (while background download runs), load error, timeout, or cancellation.
    func completeMessages(
        messages: [HarnessEngine.Message],
        maxTokens: Int,
        temperature: Float = 0.0,
        seed: UInt64? = nil,
        noThink: Bool = true,
        reasoningEffort: String? = "none",
        timeoutSeconds: TimeInterval,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async -> String? {
        guard !isCancelled(), !messages.isEmpty else { return nil }

        let (activeDecision, injectedHandler, callEpoch) = stateLock.withLock {
            (decision, testHandler, sessionEpoch)
        }
        guard case .embedded(let targetCtx, let targetBackend) = activeDecision else {
            return nil
        }

        if let injectedHandler {
            stateLock.withLock { stats.calls += 1 }
            let raw = injectedHandler(messages, maxTokens, temperature, noThink, timeoutSeconds)
            let cleaned = raw.map { LocalHelperClient.stripThinkingBlocks($0) }
            let final = (cleaned?.isEmpty == false) ? cleaned : nil
            stateLock.withLock {
                if final != nil { stats.successes += 1 } else { stats.failures += 1 }
            }
            notifyStatusObserver()
            return final
        }

        guard let weights = resolveWeightsOrStartBackgroundDownload(),
              !isCancelled(),
              isEpochActive(callEpoch) else {
            return nil
        }

        let llmMessages = messages.map(\.llmMessage)
        let clampedMaxTokens = max(1, maxTokens)
        let clampedTimeout = max(1.0, timeoutSeconds)

        await acquireInferenceGate()
        defer { releaseInferenceGate() }

        guard !isCancelled(), isEpochActive(callEpoch) else {
            return nil
        }

        stateLock.withLock { stats.calls += 1 }

        // 1. Lazy-load model and session off the cooperative thread pool if not resident.
        let loadedPair: (llm: LLM, session: LLMSession)? = await withCheckedContinuation { cont in
            loadQueue.async { [weak self] in
                guard let self else {
                    cont.resume(returning: nil)
                    return
                }
                let pair = self.ensureLoadedOnQueue(
                    weights: weights,
                    contextWindow: targetCtx,
                    backend: targetBackend,
                    expectedEpoch: callEpoch
                )
                cont.resume(returning: pair)
            }
        }

        guard let (llm, session) = loadedPair,
              !isCancelled(),
              isEpochActive(callEpoch) else {
            stateLock.withLock { stats.failures += 1 }
            notifyStatusObserver()
            return nil
        }

        // 2. Fresh stateless prompt with cancellable prefill & decode (timeout clock starts after cold load).
        session.reset()
        let deadline = Date().timeIntervalSinceReferenceDate + clampedTimeout
        let cancelBox = TurnCancellationBox()
        stateLock.withLock { activeCancelBox = cancelBox }
        defer {
            stateLock.withLock {
                if activeCancelBox === cancelBox {
                    activeCancelBox = nil
                }
            }
        }

        // Watchdog timer triggers `cancelBox.cancel()` on timeout, user Ctrl-C/Esc, disable(), or deactivate()
        // so even long prompt prefill aborts cleanly within ~50ms.
        let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        watchdog.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        watchdog.setEventHandler { [weak self] in
            let expired = Date().timeIntervalSinceReferenceDate >= deadline
            let inactive = self.map { !$0.isEpochActive(callEpoch) } ?? true
            if expired || inactive || isCancelled() {
                cancelBox.cancel()
            }
        }
        watchdog.resume()
        defer { watchdog.cancel() }

        let stops = LLMRuntime.stopTokens(for: llm)
        let genOptions = LLMRuntime.makeOptions(
            maxTokens: clampedMaxTokens,
            temperature: temperature,
            seed: seed ?? 0,
            noSpec: false,
            stopTokens: stops,
            thinking: noThink ? false : nil
        )

        do {
            let streamResult = try await LLMRuntime.streamTurnCancellable(
                session: session,
                llm: llm,
                messages: llmMessages,
                options: genOptions,
                speculative: temperature <= 0,
                noThink: noThink,
                isFollowUp: false,
                followUpUserText: nil,
                tools: [],
                toolChoice: nil,
                reasoningEffort: noThink ? "none" : reasoningEffort,
                prefixCache: nil,
                cancellationBox: cancelBox,
                onChunk: { [weak self] _ in
                    let inactive = self.map { !$0.isEpochActive(callEpoch) } ?? true
                    if isCancelled() || inactive || cancelBox.isCancelled {
                        return false
                    }
                    if Date().timeIntervalSinceReferenceDate >= deadline {
                        return false
                    }
                    return true
                }
            )
            session.reset()
            if isEpochActive(callEpoch) {
                scheduleIdleUnload(expectedEpoch: callEpoch)
            }

            if cancelBox.isCancelled || isCancelled() || !isEpochActive(callEpoch) || Date().timeIntervalSinceReferenceDate >= deadline {
                stateLock.withLock { stats.failures += 1 }
                notifyStatusObserver()
                return nil
            }
            let cleaned = LocalHelperClient.stripThinkingBlocks(streamResult.text)
            if cleaned.isEmpty {
                stateLock.withLock { stats.failures += 1 }
                notifyStatusObserver()
                return nil
            }
            stateLock.withLock { stats.successes += 1 }
            notifyStatusObserver()
            return cleaned
        } catch {
            session.reset()
            if isEpochActive(callEpoch) {
                scheduleIdleUnload(expectedEpoch: callEpoch)
            }
            stateLock.withLock { stats.failures += 1 }
            notifyStatusObserver()
            return nil
        }
    }

    // MARK: - Internal Queue Helpers

    private func ensureLoadedOnQueue(
        weights: ResolvedWeights,
        contextWindow: Int,
        backend: LLMBackendPreference,
        expectedEpoch: UInt64
    ) -> (llm: LLM, session: LLMSession)? {
        if let existing = stateLock.withLock({ () -> (LLM, LLMSession)? in
            guard sessionEpoch == expectedEpoch, let l = loadedLLM, let s = loadedSession else { return nil }
            return (l, s)
        }) {
            return existing
        }

        let start = Date().timeIntervalSinceReferenceDate
        let scoutFormat = LLMCatalog.resolve(Self.scoutModelID)?.chatFormat ?? .chatML
        do {
            let llm = try LLM.load(
                path: weights.weightPath,
                tokenizerPath: weights.tokenizerPath,
                chatFormat: scoutFormat,
                context: contextWindow,
                backend: backend,
                checkHardware: false
            )
            guard llm.tokenizer != nil else {
                stateLock.withLock {
                    if sessionEpoch == expectedEpoch {
                        unavailableReason = "missing tokenizer.json beside ant-scout.antk"
                    }
                }
                notifyStatusObserver()
                return nil
            }
            let session = try LLMRuntime.openSession(
                llm,
                instructions: nil,
                context: contextWindow,
                backend: backend
            )
            let loadMs = Int(((Date().timeIntervalSinceReferenceDate - start) * 1000.0).rounded())
            let kept: Bool = stateLock.withLock {
                guard sessionEpoch == expectedEpoch, decision.isEmbedded else { return false }
                loadedLLM = llm
                loadedSession = session
                loadedBackendName = session.backend.displayName
                loadedContextWindow = session.contextLength > 0 ? session.contextLength : contextWindow
                unavailableReason = nil
                stats.coldLoads += 1
                stats.lastLoadMs = loadMs
                return true
            }
            if kept {
                notifyStatusObserver()
            }
            return kept ? (llm, session) : nil
        } catch {
            stateLock.withLock {
                if sessionEpoch == expectedEpoch {
                    unavailableReason = "load failed: \(error.localizedDescription)"
                }
            }
            notifyStatusObserver()
            return nil
        }
    }

    private func scheduleIdleUnload(expectedEpoch: UInt64) {
        let scheduled: (item: DispatchWorkItem, delay: TimeInterval)? = stateLock.withLock {
            guard sessionEpoch == expectedEpoch, decision.isEmbedded, idleUnloadSeconds > 0 else {
                return nil
            }
            idleUnloadWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let didUnload: Bool = self.stateLock.withLock {
                    guard self.sessionEpoch == expectedEpoch, !self.isInferenceBusy else { return false }
                    let had = self.loadedLLM != nil || self.loadedSession != nil
                    self.loadedSession = nil
                    self.loadedLLM = nil
                    self.loadedBackendName = nil
                    self.loadedContextWindow = nil
                    self.idleUnloadWorkItem = nil
                    return had
                }
                if didUnload {
                    self.notifyStatusObserver()
                }
            }
            idleUnloadWorkItem = item
            return (item, idleUnloadSeconds)
        }
        if let scheduled {
            loadQueue.asyncAfter(deadline: .now() + scheduled.delay, execute: scheduled.item)
        }
    }

    private func unloadLoadedModelAsync() {
        stateLock.withLock {
            idleUnloadWorkItem?.cancel()
            idleUnloadWorkItem = nil
        }
        loadQueue.async { [weak self] in
            guard let self else { return }
            let didUnload: Bool = self.stateLock.withLock {
                let had = self.loadedLLM != nil || self.loadedSession != nil
                self.loadedSession = nil
                self.loadedLLM = nil
                self.loadedBackendName = nil
                self.loadedContextWindow = nil
                return had
            }
            if didUnload {
                self.notifyStatusObserver()
            }
        }
    }
}
