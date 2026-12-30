import ArgumentParser
import Foundation
import LLM

// MARK: - Hardware-Aware Model Ranking & Picker

enum ModelPicker {
    struct RankedLLM: Encodable, Equatable {
        let id: String
        let displayName: String
        let summary: String
        let fit: LLMRamFit
        let compatible: Bool
        let compatibilityReason: String?
        let isCached: Bool
        let isDiffusion: Bool
        let estimatedMemoryBytes: UInt64
        let downloadBytes: UInt64?
    }

    /// Display order within the same hardware-fit tier.
    static let catalogOrder: [String] = [
        "qwen4-35b-a3b",
        "muse-glimmer-1.5",
        "inkling-2-mini",
        "diffusion-gemma-26b",
        "qwen3.5-9b",
        "gemma-4-e4b",
        "qwen3.5-4b",
        "ministral-3-3b",
        "gemma-4-e2b",
    ]

    static func rankLLMs(
        entries: [CuratedLLM] = LLMCatalog.all,
        capabilities: LLMDeviceCapabilities = .current(cacheRoot: CacheLocation.cacheRootOverride),
        cachedIDs: Set<String>? = nil,
        extraDir: String? = nil
    ) -> [RankedLLM] {
        struct Candidate {
            let entry: CuratedLLM
            let fit: LLMRamFit
            let compatible: Bool
            let compatReason: String?
            let isCached: Bool
            let estMem: UInt64
            let downloadBytes: UInt64?
            let orderRank: Int
        }

        // A model is offered when its default edition, Silver, is on disk or can download; one that is neither
        // would only fail at `serve` with nothing to fetch. A cached Standard file doesn't count, since `serve` and
        // `chat` with no edition named run Silver.
        let candidates: [Candidate] = entries.compactMap { entry in
            let isCached: Bool
            let local: ResolvedLLMFile?
            if let cachedIDs {
                isCached = cachedIDs.contains(entry.id)
                local = nil
            } else {
                local = LLMCatalog.findLocal(for: entry, edition: entry.defaultEdition, extraDir: extraDir)
                isCached = local != nil
            }
            guard isCached || entry.canDownload else { return nil }

            let activeDesc = entry.descriptor(for: entry.defaultEdition)
            let estMem = activeDesc?.estimatedMemoryBytes ?? entry.defaultEstimatedMemoryBytes
            let coreFit = LLMCatalog.fit(for: entry, edition: entry.defaultEdition, capabilities: capabilities)
            let fit = coreFit.label
            let compat = activeDesc?.checkCompatibility(on: capabilities, alreadyDownloaded: true)
            let compatible = compat?.isSupported ?? true
            let reason: String? = {
                if case .unsupported(let r) = compat { return r }
                return coreFit.reason
            }()
            let orderRank = catalogOrder.firstIndex(of: entry.id) ?? catalogOrder.count
            return Candidate(
                entry: entry,
                fit: fit,
                compatible: compatible,
                compatReason: reason,
                isCached: isCached,
                estMem: estMem,
                downloadBytes: entry.approximateDownloadBytes,
                orderRank: orderRank
            )
        }

        func tier(_ c: Candidate) -> Int {
            if c.isCached && c.compatible && c.fit != .tooLarge { return 0 }
            if c.compatible && c.fit == .fits { return 1 }
            if c.compatible && c.fit == .tight { return 2 }
            return 3
        }

        let sorted = candidates.sorted { a, b in
            let ta = tier(a), tb = tier(b)
            if ta != tb { return ta < tb }
            if a.orderRank != b.orderRank { return a.orderRank < b.orderRank }
            return a.entry.id < b.entry.id
        }

        return sorted.map { c in
            RankedLLM(
                id: c.entry.id,
                displayName: c.entry.displayName,
                summary: c.entry.summary,
                fit: c.fit,
                compatible: c.compatible,
                compatibilityReason: c.compatReason,
                isCached: c.isCached,
                isDiffusion: c.entry.isDiffusion,
                estimatedMemoryBytes: c.estMem,
                downloadBytes: c.downloadBytes
            )
        }
    }

    static func pickLLM(
        title: String = "Choose a language model",
        hint: String? = nil,
        capabilities: LLMDeviceCapabilities = .current(cacheRoot: CacheLocation.cacheRootOverride),
        extraDir: String? = nil,
        palette: Palette
    ) -> CuratedLLM? {
        switch pickLLMStep(
            title: title,
            hint: hint,
            capabilities: capabilities,
            extraDir: extraDir,
            defaultModelID: nil,
            allowBack: false,
            palette: palette
        ) {
        case .selected(let entry):
            return entry
        case .back, .cancelled:
            return nil
        }
    }

    static func pickLLMStep(
        title: String = "Choose a language model",
        hint: String? = nil,
        capabilities: LLMDeviceCapabilities = .current(cacheRoot: CacheLocation.cacheRootOverride),
        extraDir: String? = nil,
        defaultModelID: String? = nil,
        allowBack: Bool = false,
        palette: Palette
    ) -> PromptOutcome<CuratedLLM> {
        let ranked = rankLLMs(capabilities: capabilities, extraDir: extraDir)
        let choices: [PromptChoice<CuratedLLM>] = ranked.compactMap { item in
            guard let entry = LLMCatalog.resolve(item.id) else { return nil }
            let sizeText: String = {
                if let dl = item.downloadBytes {
                    return LLMMemory.formatBytes(dl)
                }
                return "\(LLMMemory.formatBytes(item.estimatedMemoryBytes)) RAM"
            }()

            let badge: String
            let style: PromptChoice<CuratedLLM>.BadgeStyle
            if !item.compatible || item.fit == .tooLarge {
                let need = LLMMemory.formatBytes(item.estimatedMemoryBytes)
                badge = "needs \(need)"
                style = .warn
            } else if item.isCached {
                badge = item.fit == .tight ? "cached · tight" : "cached"
                style = .accent
            } else if item.fit == .tight {
                badge = "tight"
                style = .warn
            } else {
                badge = "fits"
                style = .dim
            }

            let role = LLMCatalog.roleLabel(for: item.id)
            let maxPos = (entry.silverDescriptor ?? entry.descriptor)?.maxPositions ?? 0
            let ctxPart = maxPos > 0 ? " · \(LLMContextOption.formatTokens(maxPos)) ctx" : ""
            let sub = "\(role)\(ctxPart) · \(sizeText)"
            return PromptChoice(
                value: entry,
                title: entry.id,
                subtitle: sub,
                badge: badge,
                badgeStyle: style
            )
        }

        let defaultIndex = defaultModelID.flatMap { id in
            choices.firstIndex { $0.value.id == id }
        } ?? 0
        let fitsCount = ranked.filter { $0.compatible && $0.fit != .tooLarge }.count
        let defaultHint = "\(fitsCount) of \(ranked.count) fit on \(LLMMemory.hardwareSummary())"
        return TerminalPrompt.chooseStep(
            title,
            hint: hint ?? defaultHint,
            choices: choices,
            defaultIndex: defaultIndex,
            allowBack: allowBack,
            palette: palette
        )
    }
}

// MARK: - SDK Quickstart Snippet Generator

enum SDKQuickstart {
    enum PlatformSDK: String, CaseIterable, Encodable {
        case swift
        case kotlin
        case js

        var label: String {
            switch self {
            case .swift: "Swift (iOS, macOS, Linux, Windows)"
            case .kotlin: "Kotlin (Android)"
            case .js: "JavaScript / TypeScript (Browser, Node)"
            }
        }
    }

    struct Snippet: Encodable, Equatable {
        let modelID: String
        let modelName: String
        let sdk: PlatformSDK
        let sdkVersion: String
        let install: String
        let code: String
        let docsCommand: String
    }

    static func availableSDKs(forSpecialist model: Model) -> [PlatformSDK] {
        var out: [PlatformSDK] = []
        if model.sdks["swift"]?.status == .live { out.append(.swift) }
        if model.sdks["kotlin"]?.status == .live { out.append(.kotlin) }
        if model.sdks["js"]?.status == .live { out.append(.js) }
        return out
    }

    static func snippet(
        forLLM entry: CuratedLLM,
        sdkVersion: String = Manifest.shared.sdkVersion
    ) -> Snippet {
        let install = """
        // Package.swift
        .package(url: "https://github.com/Desert-Ant-Labs/desert-ant-core.git", from: "\(sdkVersion)")
        // Target dependency:
        .product(name: "LLM", package: "desert-ant-core")
        """
        let code = Info.swiftSnippet(forLLM: entry)
        let docsCmd = entry.isDiffusion
            ? "\(Invocation.name) docs diffusion"
            : "\(Invocation.name) docs llm"
        return Snippet(
            modelID: entry.id,
            modelName: entry.displayName,
            sdk: .swift,
            sdkVersion: sdkVersion,
            install: install,
            code: code,
            docsCommand: docsCmd
        )
    }

    static func snippet(
        forSpecialist model: Model,
        sdk: PlatformSDK,
        sdkVersion: String = Manifest.shared.sdkVersion
    ) -> Snippet? {
        switch sdk {
        case .swift:
            guard let pkg = model.swift?.package, model.swift?.status == .live else { return nil }
            let install = """
            // Package.swift
            .package(url: "https://github.com/Desert-Ant-Labs/desert-ant-core.git", from: "\(sdkVersion)")
            // Target dependency:
            .product(name: "\(pkg)", package: "desert-ant-core")
            """
            let code = Info.swiftSnippet(forSpecialist: model) ?? "import \(pkg)"
            return Snippet(
                modelID: model.id,
                modelName: model.name,
                sdk: .swift,
                sdkVersion: sdkVersion,
                install: install,
                code: code,
                docsCommand: "\(Invocation.name) info \(model.id)"
            )

        case .kotlin:
            guard let kotlin = model.sdks["kotlin"], let pkg = kotlin.package, kotlin.status == .live else { return nil }
            let install = """
            // build.gradle.kts
            dependencies {
                implementation(platform("ai.desertant:bom:\(sdkVersion)"))
                implementation("\(pkg)")
            }
            """
            let code = kotlinSnippet(for: model)
            return Snippet(
                modelID: model.id,
                modelName: model.name,
                sdk: .kotlin,
                sdkVersion: sdkVersion,
                install: install,
                code: code,
                docsCommand: "\(Invocation.name) info \(model.id)"
            )

        case .js:
            guard let js = model.sdks["js"], let pkg = js.package, js.status == .live else { return nil }
            let install = "npm i \(pkg)"
            let code = jsSnippet(for: model, packageName: pkg)
            return Snippet(
                modelID: model.id,
                modelName: model.name,
                sdk: .js,
                sdkVersion: sdkVersion,
                install: install,
                code: code,
                docsCommand: "\(Invocation.name) info \(model.id)"
            )
        }
    }

    private static func kotlinSnippet(for model: Model) -> String {
        switch model.id {
        case "emo":
            return """
            import ai.desertant.emo.Emo

            val suggestions = Emo(context).suggestions("pay my bills", limit = 3)
            println(suggestions.joinToString(" ") { it.emoji })
            """
        case "redact":
            return """
            import ai.desertant.redact.Redact

            val result = Redact(context).redact("Email Anna at anna@example.com")
            println(result.redactedText)
            """
        case "tongue":
            return """
            import ai.desertant.tongue.Tongue

            val detected = Tongue().detect("Bonjour tout le monde")
            println(detected.language)
            """
        case "voz":
            return """
            import ai.desertant.voz.Voz

            val transcript = Voz(context).transcribe(audioSamples, sampleRate = 16_000)
            println(transcript.text)
            """
        case "clear":
            return """
            import ai.desertant.clear.Clear

            val clean = Clear(context).enhance(audioSamples, sampleRate = 16_000)
            """
        default:
            let cls = model.swift?.package ?? model.name
            return """
            import ai.desertant.\(model.id).\(cls)

            val model = \(cls)(context)
            // See https://desertant.com/docs/\(model.id)/ for full Kotlin API
            """
        }
    }

    private static func jsSnippet(for model: Model, packageName: String) -> String {
        let cls = model.swift?.package ?? model.name
        switch model.id {
        case "emo":
            return """
            import { Emo } from "\(packageName)";

            const emo = await Emo.load();
            const suggestions = await emo.suggestions("pay my bills", { limit: 3 });
            console.log(suggestions.map((s) => s.emoji).join(" "));
            """
        case "redact":
            return """
            import { Redact } from "\(packageName)";

            const redact = await Redact.load();
            const result = await redact.redact("Email Anna at anna@example.com");
            console.log(result.redactedText);
            """
        case "tongue":
            return """
            import { Tongue } from "\(packageName)";

            const tongue = await Tongue.load();
            const result = tongue.detect("Bonjour tout le monde");
            console.log(result.language);
            """
        case "voz":
            return """
            import { Voz } from "\(packageName)";

            const voz = await Voz.load();
            const transcript = await voz.transcribe(pcmFloat32Samples, 16000);
            console.log(transcript.text);
            """
        case "clear":
            return """
            import { Clear } from "\(packageName)";

            const clear = await Clear.load();
            const enhanced = await clear.enhance(pcmFloat32Samples, 16000);
            """
        default:
            return """
            import { \(cls) } from "\(packageName)";

            const model = await \(cls).load();
            // See https://desertant.com/docs/\(model.id)/ for full TypeScript API
            """
        }
    }
}

// MARK: - `da init` Command

enum OnboardingState {
    static var file: URL {
        APIKey.file.deletingLastPathComponent().appendingPathComponent("onboarded")
    }

    static var isComplete: Bool {
        FileManager.default.fileExists(atPath: file.path)
    }

    static func markComplete(to url: URL = file) {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? "\(Version.cli)\n".write(to: url, atomically: true, encoding: .utf8)
    }

    static func shouldAutoLaunch(
        isInteractive: Bool,
        cachedLLMsEmpty: Bool,
        env: [String: String] = ProcessInfo.processInfo.environment,
        markerURL: URL = file
    ) -> Bool {
        guard isInteractive, cachedLLMsEmpty else { return false }
        if env["DESERTANT_NO_INIT"]?.isEmpty == false { return false }
        if env["CI"]?.isEmpty == false { return false }
        return !FileManager.default.fileExists(atPath: markerURL.path)
    }
}

struct InitCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "init",
        abstract: "Interactive setup: pick a model for your hardware, try it, or add it to your app.",
        discussion: """
        Detects your chip, memory, and GPU backend, recommends models that fit this machine, \
        and helps you start chatting, run a benchmark, copy SDK install snippets, or install \
        coding-agent skills. Use --json for non-interactive machine-readable output.
        """
    )

    @OptionGroup var global: GlobalOptions

    struct Report: Encodable {
        let hardware: String
        let sdkVersion: String
        let cliVersion: String
        let fittingLLMs: [String]
        let tightLLMs: [String]
        let rankedLLMs: [ModelPicker.RankedLLM]
        let cachedLLMs: [String]
        let apiKeyConfigured: Bool
        let detectedAgents: [String]
        let nextSteps: [String]
    }

    static func buildReport(
        capabilities: LLMDeviceCapabilities = .current(cacheRoot: CacheLocation.cacheRootOverride),
        extraDir: String? = nil,
        apiKeyConfigured: Bool = APIKey.current != nil,
        detectedAgents: [String] = Skills.Agent.allCases.filter(\.isPresent).map(\.rawValue)
    ) -> Report {
        let ranked = ModelPicker.rankLLMs(capabilities: capabilities, extraDir: extraDir)
        let fitting = ranked.filter { $0.compatible && $0.fit == .fits }.map(\.id)
        let tight = ranked.filter { $0.compatible && $0.fit == .tight }.map(\.id)
        let cached = ranked.filter(\.isCached).map(\.id)
        let me = Invocation.name
        let exampleModel = fitting.first ?? tight.first ?? "gemma-4-e4b"
        var steps = [
            "\(me) serve \(exampleModel)",
            "\(me) chat \(exampleModel)",
            "\(me) bench \(exampleModel) --ui",
            "\(me) models",
        ]
        if !detectedAgents.isEmpty {
            steps.append("\(me) skills")
        }
        let backendLabel: String = {
            if capabilities.hasMetal { return "Metal" }
            if capabilities.hasCUDA { return "CUDA" }
            if capabilities.hasVulkan { return "Vulkan" }
            return "CPU"
        }()
        let specs = LLMSystemSpecs.current(capabilities: capabilities)
        let hardwareLine = "\(specs.chip) · \(specs.memorySummary) · \(backendLabel)"
        return Report(
            hardware: hardwareLine,
            sdkVersion: Manifest.shared.sdkVersion,
            cliVersion: Version.cli,
            fittingLLMs: fitting,
            tightLLMs: tight,
            rankedLLMs: ranked,
            cachedLLMs: cached,
            apiKeyConfigured: apiKeyConfigured,
            detectedAgents: detectedAgents,
            nextSteps: steps
        )
    }

    func run() async throws {
        let out = Output(options: global)
        if out.isJSON {
            out.emit(Self.buildReport())
            return
        }
        if !TerminalPrompt.isInteractive {
            printNonInteractiveGuide(out: out)
            return
        }
        try await Self.runInteractive(out: out, global: global)
    }

    private func printNonInteractiveGuide(out: Output) {
        let report = Self.buildReport()
        let p = out.palette
        let me = Invocation.name
        out.line()
        out.line("\(p.mark(Brand.mark)) \(p.wordmark(Brand.name))  \(p.dim(report.hardware))")
        out.line()
        if !report.fittingLLMs.isEmpty {
            out.line("Models that fit comfortably: \(report.fittingLLMs.joined(separator: ", "))")
        }
        if !report.tightLLMs.isEmpty {
            out.line("Tight fit: \(report.tightLLMs.joined(separator: ", "))")
        }
        out.line("SDK version: \(report.sdkVersion)")
        out.line()
        out.line("Try these commands:")
        for step in report.nextSteps {
            out.line("  \(step)")
        }
        out.line()
        out.line("Run `\(me) init` in an interactive terminal for the guided setup.")
        out.line()
    }

    private enum Goal: Equatable {
        case serve
        case chat
        case benchmark
        case specialist
        case skills
        case sdk
        case storage
    }

    private enum BenchmarkMode {
        case ui
        case terminalShare
        case terminalPlain
    }

    private enum FlowResult {
        case completed
        case back
        case cancelled
    }

    static func runInteractive(out: Output, global: GlobalOptions) async throws {
        OnboardingState.markComplete()
        // Probe Tailscale in the background while the user moves through setup menus.
        let tailscaleProbe = TailscaleSupport.startBackgroundProbe()
        let p = out.palette
        let me = Invocation.name
        var caps = LLMDeviceCapabilities.current(cacheRoot: CacheLocation.cacheRootOverride)
        let report = buildReport(capabilities: caps)
        let width = min(max(72, Terminal.columns), 88)

        let hwSpec = report.hardware
        let leftVisible = 1 + 1 + Brand.name.count
        let gap = max(2, width - leftVisible - hwSpec.count)
        out.line()
        out.line("\(p.mark(Brand.mark)) \(p.wordmark(Brand.name))\(String(repeating: " ", count: gap))\(p.dim(hwSpec))")
        out.line(p.rule(width))
        out.line()

        let runnableCount = report.fittingLLMs.count + report.tightLLMs.count
        let cachedNote = report.cachedLLMs.isEmpty
            ? "ready to download your first model"
            : "\(report.cachedLLMs.count) cached locally"
        out.line("  \(p.ink("\(runnableCount) of \(report.rankedLLMs.count) local language models fit on this machine"))  \(p.faint("·"))  \(p.dim(cachedNote))")
        if let savedWS = WorkspaceConfig.load() {
            let mode = savedWS.writable ? "read & write" : "read-only"
            out.line("  \(p.dim("Working folder:")) \(p.ink(savedWS.path)) \(p.faint("(\(mode))"))")
        }
        let storageRoot = CacheLocation.root
        if let missingMount = CacheLocation.unmountedVolumePath(for: storageRoot) {
            out.line("  \(p.dim("Model storage:"))  \(p.warn("\(CacheLocation.displayPath(storageRoot)) (volume \(missingMount) not mounted)"))")
        } else {
            let freeNote = CacheLocation.freeDiskBytes.map { " \(p.faint("(\(LLMMemory.formatBytes($0)) free)"))" } ?? ""
            out.line("  \(p.dim("Model storage:"))  \(p.ink(CacheLocation.displayPath(storageRoot)))\(freeNote)")
        }
        out.line()

        if WorkspaceConfig.load() == nil {
            try configureOptionalWorkspace(out: out, palette: p)
        }

        let detectedVolumes = CacheLocation.discoverExternalVolumes()
        if ModelCacheConfig.load() == nil && CacheLocation.envOverride() == nil && !detectedVolumes.isEmpty {
            let storageChoice = try ModelStoragePicker.chooseAndSave(
                title: "Where should downloaded models be stored?",
                allowBack: false,
                out: out,
                palette: p
            )
            if case .selected = storageChoice {
                caps = LLMDeviceCapabilities.current(cacheRoot: CacheLocation.cacheRootOverride)
            }
            out.line()
        }

        let agentNote = report.detectedAgents.isEmpty
            ? "Configure Claude Code, Codex, Pi, or MCP"
            : "Detected: \(report.detectedAgents.joined(separator: ", "))"

        var lastGoalIndex = 0
        while true {
            let currentVolumes = CacheLocation.discoverExternalVolumes()
            let storageSubtitle = ModelStoragePicker.summaryHint(
                volumes: currentVolumes,
                defaultFreeBytes: DiskSpaceCheck.freeBytes(atPath: CacheLocation.defaultRoot)
            )
            let goalChoices: [PromptChoice<Goal>] = [
                PromptChoice(
                    value: .serve,
                    title: "Open Web Chat + Benchmark",
                    subtitle: "Local server + browser UI",
                    badge: "recommended",
                    badgeStyle: .accent
                ),
                PromptChoice(
                    value: .chat,
                    title: "Chat in your terminal",
                    subtitle: "Interactive chat right here"
                ),
                PromptChoice(
                    value: .benchmark,
                    title: "Benchmark this machine",
                    subtitle: "Measure tok/s, TTFT, and RAM"
                ),
                PromptChoice(
                    value: .specialist,
                    title: "Try a specialist demo",
                    subtitle: "Redact PII, Emo, or Tongue"
                ),
                PromptChoice(
                    value: .skills,
                    title: "Connect your coding agent",
                    subtitle: agentNote
                ),
                PromptChoice(
                    value: .sdk,
                    title: "Add a model to an app",
                    subtitle: "Swift, Kotlin, or JS SDK snippet"
                ),
                PromptChoice(
                    value: .storage,
                    title: "Choose model storage",
                    subtitle: storageSubtitle
                ),
            ]

            let goal: Goal
            switch TerminalPrompt.chooseStep(
                "How would you like to get started?",
                choices: goalChoices,
                defaultIndex: lastGoalIndex,
                allowBack: false,
                palette: p
            ) {
            case .selected(let picked):
                goal = picked
                lastGoalIndex = goalChoices.firstIndex { $0.value == picked } ?? 0
            case .back, .cancelled:
                try TerminalPrompt.throwIfInterrupted()
                printQuickReference(out: out, palette: p, me: me)
                return
            }
            out.line()

            switch goal {
            case .serve:
                var lastModelID: String?
                var steppedBackToRoot = false
                serveLoop: while true {
                    let entry: CuratedLLM
                    switch ModelPicker.pickLLMStep(
                        title: "Choose a model for Web Chat",
                        capabilities: caps,
                        defaultModelID: lastModelID,
                        allowBack: true,
                        palette: p
                    ) {
                    case .selected(let picked):
                        entry = picked
                        lastModelID = picked.id
                    case .back:
                        TerminalPrompt.erasePreviousSummary(lines: 2)
                        steppedBackToRoot = true
                        break serveLoop
                    case .cancelled:
                        try TerminalPrompt.throwIfInterrupted()
                        return
                    }

                    let existingServe = try? ServeConfig.resolve(cli: ServeConfig.Layer(), envFilePath: nil)
                    let alreadyConfigured = existingServe.map {
                        $0.tailscale || $0.tailscaleHTTPS || !ServeRequestGuard.isLoopbackBind($0.host)
                    } ?? false
                    let exposure: ServeExposureChoice
                    switch TailscaleSupport.promptInteractiveExposureStep(
                        probe: tailscaleProbe,
                        alreadyConfigured: alreadyConfigured,
                        allowBack: true,
                        palette: p
                    ) {
                    case .selected(let picked):
                        exposure = picked
                    case .back:
                        TerminalPrompt.erasePreviousSummary(lines: 1)
                        continue
                    case .cancelled:
                        try TerminalPrompt.throwIfInterrupted()
                        return
                    }
                    let useTailscaleHTTP = exposure == .tailscaleHTTP
                    let useTailscaleHTTPS = exposure == .tailscaleHTTPS
                    let openBrowser = !alreadyConfigured && !exposure.isTailscale
                    let launchFlag = exposure.cliFlag ?? (openBrowser ? "--open" : nil)
                    let launchCmd = [me, "serve", entry.id, launchFlag].compactMap { $0 }.joined(separator: " ")
                    try await prefetchScoutIfRecommended(
                        for: entry,
                        hasWorkspace: WorkspaceConfig.load() != nil,
                        out: out,
                        palette: p
                    )
                    out.line()
                    out.line("  \(p.dim("Running:")) \(p.ink(launchCmd))")
                    out.line()
                    try await Serve.runDirect(
                        model: entry.id,
                        open: openBrowser,
                        tailscale: useTailscaleHTTP,
                        tailscaleHTTPS: useTailscaleHTTPS,
                        global: global
                    )
                    return
                }
                if steppedBackToRoot { continue }

            case .chat:
                let entry: CuratedLLM
                switch ModelPicker.pickLLMStep(
                    title: "Choose a model to chat with",
                    capabilities: caps,
                    allowBack: true,
                    palette: p
                ) {
                case .selected(let picked):
                    entry = picked
                case .back:
                    TerminalPrompt.erasePreviousSummary(lines: 2)
                    continue
                case .cancelled:
                    try TerminalPrompt.throwIfInterrupted()
                    return
                }
                let activeWorkspace = try? WorkspaceConfig.resolveForSession(explicitDir: nil)
                try await prefetchScoutIfRecommended(
                    for: entry,
                    hasWorkspace: activeWorkspace != nil,
                    out: out,
                    palette: p
                )
                out.line()
                out.line("  \(p.dim("Running:")) \(p.ink("\(me) chat \(entry.id)"))")
                out.line()
                try await LLMRun.execute(
                    LLMRun.Request(
                        modelQuery: entry.id,
                        modelPath: nil,
                        modelDir: nil,
                        editionPreference: nil,
                        promptParts: [],
                        explicitInput: nil,
                        systemPrompt: nil,
                        maxTokens: nil,
                        temperature: 0.6,
                        seed: 0,
                        noSpec: false,
                        hideThink: true,
                        noThink: false,
                        showStats: false,
                        hideStats: false,
                        liveCanvas: true,
                        enableTools: activeWorkspace != nil,
                        workspace: activeWorkspace
                    ),
                    out: out
                )
                return

            case .benchmark:
                var lastModelID: String?
                var steppedBackToRoot = false
                benchLoop: while true {
                    let entry: CuratedLLM
                    switch ModelPicker.pickLLMStep(
                        title: "Choose a model to benchmark",
                        capabilities: caps,
                        defaultModelID: lastModelID,
                        allowBack: true,
                        palette: p
                    ) {
                    case .selected(let picked):
                        entry = picked
                        lastModelID = picked.id
                    case .back:
                        TerminalPrompt.erasePreviousSummary(lines: 2)
                        steppedBackToRoot = true
                        break benchLoop
                    case .cancelled:
                        try TerminalPrompt.throwIfInterrupted()
                        return
                    }

                    out.line()
                    let benchModeChoices: [PromptChoice<BenchmarkMode>] = [
                        PromptChoice(
                            value: .ui,
                            title: "Open interactive Benchmark UI",
                            subtitle: "Live scorecard and PNG export",
                            badge: "browser",
                            badgeStyle: .accent
                        ),
                        PromptChoice(
                            value: .terminalShare,
                            title: "Run in terminal + save share card",
                            subtitle: "Measures pp512 & tg128 and saves a shareable PNG"
                        ),
                        PromptChoice(
                            value: .terminalPlain,
                            title: "Run in terminal only",
                            subtitle: "Fast pp512 & tg128 printout with no files saved"
                        ),
                    ]
                    let mode: BenchmarkMode
                    switch TerminalPrompt.chooseStep(
                        "How would you like to benchmark \(entry.id)?",
                        choices: benchModeChoices,
                        defaultIndex: 0,
                        allowBack: true,
                        palette: p
                    ) {
                    case .selected(let picked):
                        mode = picked
                    case .back:
                        TerminalPrompt.erasePreviousSummary(lines: 2)
                        continue
                    case .cancelled:
                        try TerminalPrompt.throwIfInterrupted()
                        return
                    }
                    out.line()
                    switch mode {
                    case .ui:
                        out.line("  \(p.dim("Running:")) \(p.ink("\(me) bench \(entry.id) --ui"))")
                        out.line()
                        try await Serve.runBenchmarkUI(
                            model: entry.id,
                            modelPath: nil,
                            modelDir: nil,
                            edition: nil,
                            standard: false,
                            noSpec: false,
                            backend: .auto,
                            context: nil,
                            noHardwareCheck: false,
                            global: global
                        )
                    case .terminalShare, .terminalPlain:
                        let shareCard = (mode == .terminalShare)
                        let flags = shareCard ? " --share" : ""
                        out.line("  \(p.dim("Running:")) \(p.ink("\(me) bench \(entry.id)\(flags)"))")
                        out.line()
                        try await Bench.runDirect(
                            model: entry.id,
                            share: shareCard,
                            global: global
                        )
                    }
                    return
                }
                if steppedBackToRoot { continue }

            case .specialist:
                switch try await runSpecialistDemo(out: out, palette: p) {
                case .back:
                    TerminalPrompt.erasePreviousSummary(lines: 2)
                    continue
                case .completed:
                    printQuickReference(out: out, palette: p, me: me)
                    return
                case .cancelled:
                    return
                }

            case .sdk:
                let outcome = try runSDKFlow(caps: caps, out: out, palette: p, width: width)
                switch outcome.result {
                case .back:
                    TerminalPrompt.erasePreviousSummary(lines: 2)
                    continue
                case .completed:
                    try await offerPostInitBenchmark(modelID: outcome.llmID, caps: caps, out: out, global: global)
                    return
                case .cancelled:
                    return
                }

            case .skills:
                switch try runSkillsFlow(detectedAgents: report.detectedAgents, out: out, palette: p) {
                case .back:
                    TerminalPrompt.erasePreviousSummary(lines: 2)
                    continue
                case .completed:
                    try await offerPostInitBenchmark(modelID: nil, caps: caps, out: out, global: global)
                    return
                case .cancelled:
                    return
                }

            case .storage:
                switch try ModelStoragePicker.chooseAndSave(
                    allowBack: true,
                    out: out,
                    palette: p
                ) {
                case .back:
                    TerminalPrompt.erasePreviousSummary(lines: 2)
                    continue
                case .selected:
                    caps = LLMDeviceCapabilities.current(cacheRoot: CacheLocation.cacheRootOverride)
                    out.line()
                    lastGoalIndex = 0
                    continue
                case .cancelled:
                    return
                }
            }
        }
    }

    private enum WorkspaceChoice {
        case defaultFolder
        case custom
        case skip
    }

    private static func configureOptionalWorkspace(out: Output, palette p: Palette) throws {
        let choices: [PromptChoice<WorkspaceChoice>] = [
            PromptChoice(
                value: .defaultFolder,
                title: "Use \(WorkspaceConfig.defaultDisplayPath)",
                subtitle: "Create one dedicated folder so chat can read and save your notes, transcripts, and drafts",
                badge: "recommended",
                badgeStyle: .accent
            ),
            PromptChoice(
                value: .custom,
                title: "Choose another folder",
                subtitle: "Enter any local folder path on this machine"
            ),
            PromptChoice(
                value: .skip,
                title: "Skip for now",
                subtitle: "Chat without folder storage (you can enable it anytime in Settings or --dir)"
            ),
        ]
        guard let picked = TerminalPrompt.choose(
            "Set up a local working folder? (optional)",
            hint: "Strictly scoped to this single folder; symlinks outside and secrets like .env are always blocked",
            choices: choices,
            defaultIndex: 0,
            palette: p
        ) else {
            try TerminalPrompt.throwIfInterrupted()
            out.line()
            return
        }

        switch picked {
        case .defaultFolder:
            do {
                let scope = try WorkspaceConfig.save(path: WorkspaceConfig.defaultFolderURL.path, writable: true, createIfMissing: true)
                out.line("  \(p.ok("✓")) \(p.dim("Working folder ready:")) \(p.ink(scope.shortPath)) \(p.faint("(read & write)"))")
                out.line()
            } catch {
                out.line("  \(p.warn("Could not create \(WorkspaceConfig.defaultDisplayPath): \(error)"))")
                out.line()
            }
        case .custom:
            Terminal.writeError("  \(p.dim("Folder path (e.g. ~/Documents/notes):")) ")
            let line = TerminalPrompt.readLineInterruptible()
            try TerminalPrompt.throwIfInterrupted()
            if let raw = line?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                do {
                    let scope = try WorkspaceConfig.save(path: raw, writable: true, createIfMissing: true)
                    out.line("  \(p.ok("✓")) \(p.dim("Working folder saved:")) \(p.ink(scope.shortPath)) \(p.faint("(read & write)"))")
                } catch {
                    out.line("  \(p.warn("Could not set folder: \(error)"))")
                }
            }
            out.line()
        case .skip:
            out.line()
        }
    }

    /// Pre-downloads Desert Ant Scout (1.1GB) during `da init` when the user configured a working folder
    /// and this machine has enough free memory headroom above the chosen primary model.
    /// Fails open on network errors so setup always proceeds to launch the primary model.
    private static func prefetchScoutIfRecommended(
        for entry: CuratedLLM,
        hasWorkspace: Bool,
        out: Output,
        palette p: Palette
    ) async throws {
        let mainMem = ScoutRuntime.estimatedMainModelBytes(
            modelID: entry.id,
            edition: entry.defaultEdition.edition
        )
        guard ScoutRuntime.shouldPrefetchInInit(
            mainModelID: entry.id,
            mainModelEstimatedBytes: mainMem,
            hasWorkspace: hasWorkspace
        ), let scoutEntry = LLMCatalog.resolve(ScoutRuntime.scoutModelID) else {
            return
        }

        out.line()
        let quietProgress = out.options.quiet || out.isJSON || !Terminal.isTTY(STDERR_FILENO)
        let progress = Progress(palette: p, quiet: quietProgress)
        progress.update(nil, label: "Downloading Desert Ant Scout (1.1GB companion)")
        do {
            let (_, alreadyDownloaded) = try await LLMRuntime.ensureDownloaded(
                entry: scoutEntry,
                editionPreference: nil,
                backend: .auto,
                checkHardware: false,
                progress: progress,
                quiet: out.options.quiet,
                palette: p
            )
            progress.finish()
            if !alreadyDownloaded {
                out.line("  \(p.ok("✓")) \(p.dim("Desert Ant Scout ready (1.1GB companion for folder tasks)"))")
            }
        } catch is DownloadCancelledError {
            progress.finish()
            throw ExitCode(143)
        } catch {
            progress.finish()
            out.line("  \(p.warn("!")) \(p.dim("Skipped Desert Ant Scout download (run `\(Invocation.name) pull scout` later)"))")
        }
    }

    private static func printQuickReference(out: Output, palette p: Palette, me: String) {
        out.line("  \(p.dim("Anytime:"))  \(p.model("\(me) serve"))  \(p.faint("·"))  \(p.model("\(me) chat"))  \(p.faint("·"))  \(p.model("\(me) bench --ui"))  \(p.faint("·"))  \(p.model("\(me) init"))")
        out.line()
    }

    private enum SpecialistDemo {
        case redact
        case emo
        case tongue
    }

    private static func runSpecialistDemo(out: Output, palette p: Palette) async throws -> FlowResult {
        let me = Invocation.name
        let choices: [PromptChoice<SpecialistDemo>] = [
            PromptChoice(value: .redact, title: "redact", subtitle: "Mask names, emails, and phone numbers on device"),
            PromptChoice(value: .emo, title: "emo", subtitle: "Suggest matching emoji for any message"),
            PromptChoice(value: .tongue, title: "tongue", subtitle: "Detect language across 84 languages (weights bundled)"),
        ]
        let picked: SpecialistDemo
        switch TerminalPrompt.chooseStep(
            "Choose a specialist model to try",
            choices: choices,
            allowBack: true,
            palette: p
        ) {
        case .selected(let choice):
            picked = choice
        case .back:
            return .back
        case .cancelled:
            try TerminalPrompt.throwIfInterrupted()
            return .cancelled
        }
        out.line()

        let (id, sample): (String, String) = {
            switch picked {
            case .redact: return ("redact", "Email Anna at anna@example.com or call +31 6 1234 5678.")
            case .emo: return ("emo", "Booked flights to Amsterdam for Friday")
            case .tongue: return ("tongue", "Bonjour tout le monde, comment allez-vous aujourd'hui ?")
            }
        }()
        out.line("  \(p.dim("Running:")) \(p.ink("\(me) \(id) \"\(sample)\""))")
        out.line()
        try await Execute.run(id: id, rawInput: sample, arguments: RunArguments([]), out: out)
        out.line()
        out.line("  \(p.dim("Try any of the 18 specialist models with:")) \(p.ink("\(me) models"))")
        out.line()
        return .completed
    }

    private static func offerPostInitBenchmark(
        modelID: String?,
        caps: LLMDeviceCapabilities,
        out: Output,
        global: GlobalOptions
    ) async throws {
        let p = out.palette
        let me = Invocation.name
        let prompt = modelID.map { "Benchmark \($0) on this machine now?" }
            ?? "Run a benchmark on this machine now?"
        let wantBenchmark = TerminalPrompt.confirm(prompt, defaultYes: true, palette: p)
        try TerminalPrompt.throwIfInterrupted()
        guard wantBenchmark else {
            return
        }
        let targetID: String
        if let modelID {
            targetID = modelID
        } else {
            out.line()
            guard let picked = ModelPicker.pickLLM(
                title: "Choose a model to benchmark",
                capabilities: caps,
                palette: p
            ) else {
                try TerminalPrompt.throwIfInterrupted()
                return
            }
            targetID = picked.id
        }
        let shareCard = TerminalPrompt.confirm(
            "Save a shareable benchmark card (--share)?",
            defaultYes: true,
            palette: p
        )
        try TerminalPrompt.throwIfInterrupted()
        let flags = shareCard ? " --share" : ""
        out.line()
        out.line("  \(p.dim("Running:")) \(p.ink("\(me) bench \(targetID)\(flags)"))")
        out.line()
        try await Bench.runDirect(
            model: targetID,
            share: shareCard,
            global: global
        )
    }

    private enum ModelKind: Equatable {
        case llm
        case specialist
    }

    private static func runSDKFlow(
        caps: LLMDeviceCapabilities,
        out: Output,
        palette p: Palette,
        width: Int
    ) throws -> (result: FlowResult, llmID: String?) {
        let kindChoices: [PromptChoice<ModelKind>] = [
            PromptChoice(
                value: .llm,
                title: "Open-weight LLMs",
                subtitle: "8 models (Qwen4, Gemma 4, Inkling, Ministral, DiffusionGemma)",
                badge: "Swift",
                badgeStyle: .dim
            ),
            PromptChoice(
                value: .specialist,
                title: "Specialized models",
                subtitle: "18 models for audio, text, and vision (Voz, Clear, Redact, Eye...)",
                badge: "Swift · Kotlin · JS",
                badgeStyle: .dim
            ),
        ]

        var lastKindIndex = 0
        var snippet: SDKQuickstart.Snippet? = nil
        var pickedLLMID: String? = nil

        while snippet == nil {
            let kind: ModelKind
            switch TerminalPrompt.chooseStep(
                "Which kind of model are you adding?",
                choices: kindChoices,
                defaultIndex: lastKindIndex,
                allowBack: true,
                palette: p
            ) {
            case .selected(let picked):
                kind = picked
                lastKindIndex = kindChoices.firstIndex { $0.value == picked } ?? 0
            case .back:
                return (.back, nil)
            case .cancelled:
                try TerminalPrompt.throwIfInterrupted()
                return (.cancelled, nil)
            }
            out.line()

            switch kind {
            case .llm:
                switch ModelPicker.pickLLMStep(
                    title: "Choose an open-weight LLM",
                    capabilities: caps,
                    allowBack: true,
                    palette: p
                ) {
                case .selected(let entry):
                    pickedLLMID = entry.id
                    snippet = SDKQuickstart.snippet(forLLM: entry)
                case .back:
                    TerminalPrompt.erasePreviousSummary(lines: 2)
                    continue
                case .cancelled:
                    try TerminalPrompt.throwIfInterrupted()
                    return (.cancelled, nil)
                }

            case .specialist:
                let shipping = Manifest.shared.byID.filter(\.ships)
                let specChoices = shipping.map { m in
                    PromptChoice(
                        value: m,
                        title: m.id,
                        subtitle: truncate(m.tagline, to: 46),
                        badge: Group.of(m).rawValue,
                        badgeStyle: .dim
                    )
                }
                var lastSpecIndex = 0
                specLoop: while snippet == nil {
                    let model: Model
                    switch TerminalPrompt.chooseStep(
                        "Choose a specialized model",
                        choices: specChoices,
                        defaultIndex: lastSpecIndex,
                        allowBack: true,
                        palette: p
                    ) {
                    case .selected(let picked):
                        model = picked
                        lastSpecIndex = specChoices.firstIndex { $0.value.id == picked.id } ?? 0
                    case .back:
                        TerminalPrompt.erasePreviousSummary(lines: 2)
                        break specLoop
                    case .cancelled:
                        try TerminalPrompt.throwIfInterrupted()
                        return (.cancelled, nil)
                    }
                    let sdks = SDKQuickstart.availableSDKs(forSpecialist: model)
                    let pickedSDK: SDKQuickstart.PlatformSDK
                    if sdks.count == 1, let only = sdks.first {
                        pickedSDK = only
                    } else {
                        out.line()
                        let sdkChoices = sdks.map { sdk in
                            PromptChoice(value: sdk, title: sdk.label)
                        }
                        switch TerminalPrompt.chooseStep(
                            "Choose your platform SDK",
                            choices: sdkChoices,
                            allowBack: true,
                            palette: p
                        ) {
                        case .selected(let chosen):
                            pickedSDK = chosen
                        case .back:
                            TerminalPrompt.erasePreviousSummary(lines: 2)
                            continue
                        case .cancelled:
                            try TerminalPrompt.throwIfInterrupted()
                            return (.cancelled, nil)
                        }
                    }

                    guard let built = SDKQuickstart.snippet(forSpecialist: model, sdk: pickedSDK) else {
                        throw RunError("No SDK snippet available for \(model.id).")
                    }
                    snippet = built
                }
            }
        }

        guard let snippet else { return (.cancelled, nil) }

        out.line()
        out.line(p.rule(width))
        out.line("  \(p.heading("\(snippet.modelName) · \(snippet.sdk.label)"))  \(p.faint("SDK \(snippet.sdkVersion)"))")
        out.line()
        out.line("  \(p.dim("1. Install"))")
        for line in snippet.install.split(separator: "\n", omittingEmptySubsequences: false) {
            out.line("     \(p.ink(String(line)))")
        }
        out.line()
        out.line("  \(p.dim("2. Quickstart"))")
        for line in snippet.code.split(separator: "\n", omittingEmptySubsequences: false) {
            out.line("     \(p.ink(String(line)))")
        }
        out.line()
        if let key = APIKey.current {
            out.line("  \(p.ok("✓")) \(p.dim("API key configured (\(APIKey.masked(key.key)))"))")
        } else {
            out.line("  \(p.dim("No API key is required to build and test locally."))")
            out.line("  \(p.dim("When ready for production, create a free key with:")) \(p.ink("\(Invocation.name) auth login"))")
        }
        out.line("  \(p.dim("More details:")) \(p.ink(snippet.docsCommand))")
        out.line(p.rule(width))
        out.line()
        return (.completed, pickedLLMID)
    }

    private enum SkillScope {
        case project
        case global
    }

    private static func runSkillsFlow(
        detectedAgents: [String],
        out: Output,
        palette p: Palette
    ) throws -> FlowResult {
        var agentChoice: Skills.Agent? = nil
        var lastAgentIndex = 0
        let agentChoices = Skills.Agent.allCases.map { a in
            PromptChoice(value: a, title: a.displayName, subtitle: a.destination(global: false))
        }
        let scopeChoices: [PromptChoice<SkillScope>] = [
            PromptChoice(
                value: .project,
                title: "Current project",
                subtitle: FileManager.default.currentDirectoryPath,
                badge: "recommended",
                badgeStyle: .accent
            ),
            PromptChoice(
                value: .global,
                title: "Global (all projects)",
                subtitle: "Install in your home directory (--global)"
            ),
        ]

        while true {
            if detectedAgents.isEmpty {
                switch TerminalPrompt.chooseStep(
                    "No coding agent auto-detected. Which one do you use?",
                    choices: agentChoices,
                    defaultIndex: lastAgentIndex,
                    allowBack: true,
                    palette: p
                ) {
                case .selected(let picked):
                    agentChoice = picked
                    lastAgentIndex = agentChoices.firstIndex { $0.value == picked } ?? 0
                case .back:
                    return .back
                case .cancelled:
                    try TerminalPrompt.throwIfInterrupted()
                    return .cancelled
                }
                out.line()
            }

            let scope: SkillScope
            switch TerminalPrompt.chooseStep(
                "Where should the skills be installed?",
                choices: scopeChoices,
                allowBack: true,
                palette: p
            ) {
            case .selected(let picked):
                scope = picked
            case .back:
                if detectedAgents.isEmpty {
                    TerminalPrompt.erasePreviousSummary(lines: 2)
                    continue
                }
                return .back
            case .cancelled:
                try TerminalPrompt.throwIfInterrupted()
                return .cancelled
            }
            out.line()
            try Skills.install(agent: agentChoice, global: scope == .global, out: out)
            out.line()
            return .completed
        }
    }
}
