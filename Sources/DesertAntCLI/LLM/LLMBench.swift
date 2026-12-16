import ArgumentParser
import Foundation
import LLM

struct Bench: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bench",
        abstract: "Measure speed and memory for a language model on this machine."
    )

    @Argument(help: "The language model id or alias, such as qwen3.5-4b or gemma4-e2b.")
    var model: String?

    @Option(name: [.short, .customLong("prompt-tokens")], help: "Prompt length in tokens for pp benchmark. Defaults to 512.")
    var promptTokens: Int = 512

    @Option(name: [.short, .customLong("gen-tokens")], help: "Tokens to generate per run for tg benchmark. Defaults to 128.")
    var genTokens: Int = 128

    @Option(name: .long, help: "Number of timed runs to average. Defaults to 1.")
    var runs: Int = 1

    @Option(name: .long, help: "Context window in tokens.")
    var context: Int?

    @Option(name: .long, help: "Edition to benchmark: silver (default) or standard.")
    var edition: LLMEditionPreference?

    @Flag(name: .long, help: "Benchmark the standard Desert Ant edition instead of Desert Ant Silver.")
    var standard = false

    @Flag(name: .customLong("no-spec"), help: "Disable speculative decoding.")
    var noSpec = false

    @Option(name: .long, help: "Compute backend: auto (default), gpu, metal, cuda, vulkan, or cpu.")
    var backend: LLMBackendPreference = .auto

    @Flag(name: .customLong("no-hardware-check"), help: "Skip memory and hardware preflight checks when loading weights.")
    var noHardwareCheck = false

    @Option(name: .customLong("canvas-length"), help: "Parallel diffusion canvas length (64, 128, or 256).")
    var canvasLength: Int?

    @Option(name: .customLong("entropy-bound"), help: "Entropy-Bound sampler budget for diffusion models. Defaults to 0.1.")
    var entropyBound: Float?

    @Option(name: .customLong("max-steps"), help: "Maximum denoising steps per canvas for diffusion models. Defaults to 48.")
    var maxSteps: Int?

    @Flag(name: .long, help: "Save a shareable benchmark card and copy a Markdown summary to the clipboard.")
    var share = false

    @Option(name: .long, help: "Save results to a file (.png, .svg, .md, .json) or directory.")
    var save: String?

    @Flag(name: .long, help: "Copy a Markdown benchmark summary to the clipboard.")
    var copy = false

    @Flag(name: .long, help: "Open the saved benchmark card after saving.")
    var open = false

    @Flag(name: .long, help: "Benchmark all locally cached language models in sequence.")
    var all = false

    @Flag(name: .long, help: "Open the interactive Benchmark view in your browser.")
    var ui = false

    @Option(name: .customLong("model-path"), help: "Path to a local .antk model file.")
    var modelPath: String?

    @Option(name: .customLong("model-dir"), help: "Directory to search for local .antk files.")
    var modelDir: String?

    @OptionGroup var global: GlobalOptions

    struct RunSample: Encodable {
        let run: Int
        let promptTokPerSec: Double
        let genTokPerSec: Double
        let ttftMs: Double
        let dirtyMemoryBytes: UInt64
        let tokensPerForward: Double?
        let denoisingSteps: Int?
        let canvasesCompleted: Int?
    }

    struct Report: Encodable {
        let model: String
        let displayName: String
        let edition: String
        let backend: String
        let hardware: String
        let system: LLMSystemSpecs
        let weightPath: String
        let weightFileBytes: UInt64
        let promptTokens: Int
        let genTokens: Int
        let runs: Int
        let speculative: Bool
        let ppTokPerSec: Double
        let tgTokPerSec: Double
        let ttftMs: Double
        let peakDirtyMemoryBytes: UInt64
        let tokensPerForward: Double?
        let denoisingSteps: Int?
        let canvasesCompleted: Int?
        let samples: [RunSample]
    }

    static func runDirect(
        model: String,
        share: Bool,
        global: GlobalOptions
    ) async throws {
        var args = [model]
        if share { args.append("--share") }
        if global.json { args.append("--json") }
        if global.quiet { args.append("--quiet") }
        if global.noColor { args.append("--no-color") }
        let cmd = try Bench.parse(args)
        try await cmd.run()
    }

    func run() async throws {
        if ui {
            try await Serve.runBenchmarkUI(
                model: model,
                modelPath: modelPath,
                modelDir: modelDir,
                edition: edition,
                standard: standard,
                noSpec: noSpec,
                backend: backend,
                context: context,
                noHardwareCheck: noHardwareCheck,
                global: global
            )
            return
        }
        guard promptTokens >= 1 else { throw RunError("--prompt-tokens must be at least 1.") }
        guard genTokens >= 1 else { throw RunError("--gen-tokens must be at least 1.") }
        guard runs >= 1 else { throw RunError("--runs must be at least 1.") }

        let out = Output(options: global)
        if all {
            try await runAllCached(out: out)
            return
        }

        var resolvedModel = model
        if resolvedModel == nil, modelPath == nil,
           TerminalPrompt.isInteractive, !out.isJSON, !out.options.quiet {
            guard let picked = ModelPicker.pickLLM(
                title: "Choose a model to benchmark",
                extraDir: modelDir,
                palette: out.palette
            ) else {
                return
            }
            out.line()
            resolvedModel = picked.id
        }

        let (report, loaded) = try await benchmarkSingle(resolvedModel: resolvedModel, explicitPath: modelPath, out: out)

        let reproduceCmd = LLMBenchShare.reproduceCommand(
            modelID: loaded.modelID,
            edition: loaded.edition,
            promptTokens: promptTokens,
            genTokens: genTokens,
            runs: runs,
            backend: report.backend
        )

        var savedPath: String? = nil
        if share || save != nil {
            let saved = try LLMBenchShare.save(
                report: report,
                edition: loaded.edition,
                reproduceCmd: reproduceCmd,
                toPath: save
            )
            savedPath = saved.path
            if open {
                _ = LLMBenchShare.openFile(saved.path)
            }
        }

        var copiedToClipboard = false
        let wantsCopy = share || copy
        if wantsCopy {
            let md = LLMBenchShare.renderMarkdown(
                report: report,
                edition: loaded.edition,
                reproduceCmd: reproduceCmd
            )
            copiedToClipboard = LLMBenchShare.copyToClipboard(md)
        }

        if out.isJSON {
            out.emit(report)
            return
        }

        renderCard(
            report: report,
            loaded: loaded,
            savedPath: savedPath,
            wantsCopy: wantsCopy,
            copiedToClipboard: copiedToClipboard,
            reproduceCmd: reproduceCmd,
            showShareHint: !share,
            out: out
        )

        if let savedPath, savedPath.lowercased().hasSuffix(".png"), !out.options.quiet {
            _ = InlineImage.displayPNG(at: savedPath)
        }
    }

    private func runAllCached(out: Output) async throws {
        // Each model on disk in the edition being benchmarked, Silver unless `--standard`, so `--all` downloads nothing.
        let wanted = edition ?? (standard ? .standard : .silver)
        let onDisk = LLMCatalog.cachedModels(extraDir: modelDir)
        let cached = onDisk.filter { $0.availability.resolved(for: wanted) != nil }
        guard !cached.isEmpty else {
            if wanted == .silver, !onDisk.isEmpty {
                throw RunError("No language models cached in Desert Ant Silver. Pull one with `da pull`, or pass --standard to benchmark the Standard files on disk.")
            }
            throw RunError("No local language models cached yet. Pull one with `da pull` or run `da init`.")
        }

        var reports: [Report] = []
        for (idx, item) in cached.enumerated() {
            if !out.isJSON && !out.options.quiet {
                Terminal.writeError("  \(out.palette.dim("[\(idx + 1)/\(cached.count)]")) Benchmarking \(out.palette.model(item.entry.displayName))…\n")
            }
            let (report, _) = try await benchmarkSingle(resolvedModel: item.entry.id, explicitPath: nil, out: out)
            reports.append(report)
        }

        let reproduceCmd = wanted == .standard ? "da bench --all --standard --share" : "da bench --all --share"
        var savedPath: String? = nil
        if share || save != nil {
            let saved = try LLMBenchShare.saveMulti(
                reports: reports,
                reproduceCmd: reproduceCmd,
                toPath: save
            )
            savedPath = saved.path
            if open {
                _ = LLMBenchShare.openFile(saved.path)
            }
        }

        var copiedToClipboard = false
        let wantsCopy = share || copy
        if wantsCopy {
            let md = LLMBenchShare.renderMultiMarkdown(reports: reports, reproduceCmd: reproduceCmd)
            copiedToClipboard = LLMBenchShare.copyToClipboard(md)
        }

        if out.isJSON {
            out.emit(reports)
            return
        }

        renderMultiCard(
            reports: reports,
            savedPath: savedPath,
            wantsCopy: wantsCopy,
            copiedToClipboard: copiedToClipboard,
            reproduceCmd: reproduceCmd,
            out: out
        )

        if let savedPath, savedPath.lowercased().hasSuffix(".png"), !out.options.quiet {
            _ = InlineImage.displayPNG(at: savedPath)
        }
    }

    private func renderMultiCard(
        reports: [Report],
        savedPath: String?,
        wantsCopy: Bool,
        copiedToClipboard: Bool,
        reproduceCmd: String,
        out: Output
    ) {
        Brand.header(out)
        let p = out.palette
        let cardWidth = min(max(72, Terminal.columns - 4), 96)
        let machine = LLMMemory.hardwareSummary()
        out.line("\(p.heading("Local LLM Scorecard"))  \(p.dim("\(reports.count) models  ·  \(machine)"))")
        out.line(p.rule(cardWidth))

        let maxTG = max(1.0, reports.map(\.tgTokPerSec).max() ?? 1.0)
        let nameCol = max(20, (reports.map(\.displayName.count).max() ?? 20))
        let barWidth = 18

        for (idx, r) in reports.enumerated() {
            let name = r.displayName.padding(toLength: nameCol, withPad: " ", startingAt: 0)
            let bar = p.bar(r.tgTokPerSec / maxTG, width: barWidth, color: idx == 0 ? nil : p.theme.muted)
            let tg = String(format: "%6.1f tok/s", r.tgTokPerSec)
            let pp = String(format: "%6.0f pp", r.ppTokPerSec)
            let ram = LLMMemory.formatBytes(r.peakDirtyMemoryBytes).padding(toLength: 7, withPad: " ", startingAt: 0)
            let nameStyled = idx == 0 ? p.model(name) : name
            let tgStyled = idx == 0 ? p.bold(p.ok(tg)) : p.heading(tg)
            out.line("  \(nameStyled)  \(bar)  \(tgStyled)  \(p.dim(pp))  \(p.dim(ram))")
        }
        out.line(p.rule(cardWidth))

        if let savedPath {
            let label = p.dim("Saved card".padding(toLength: 13, withPad: " ", startingAt: 0))
            out.line("  \(label)\(savedPath)")
        }
        if wantsCopy {
            let label = p.dim("Clipboard".padding(toLength: 13, withPad: " ", startingAt: 0))
            let status = copiedToClipboard ? p.ok("Markdown table copied") : p.warn("clipboard unavailable on this host")
            out.line("  \(label)\(status)")
        }
        if !share && !out.options.quiet {
            out.line("\(p.dim("Save scorecard:"))  \(p.model(reproduceCmd))")
        }
        out.line()
    }

    private func benchmarkSingle(
        resolvedModel: String?,
        explicitPath: String?,
        out: Output
    ) async throws -> (Report, LoadedLLM) {
        let ctx = max(context ?? 2048, promptTokens + genTokens + 128)
        let effectiveEdition: LLMEditionPreference? = edition ?? (standard ? .standard : nil)

        let quietLoader = out.options.quiet || out.isJSON || !Terminal.isTTY(STDERR_FILENO)
        let progress = Progress(palette: out.palette, quiet: quietLoader)
        progress.update(nil, label: "loading \(resolvedModel ?? "model")")
        let loaded: LoadedLLM
        let session: LLMSession
        do {
            loaded = try await LLMRuntime.load(
                modelQuery: resolvedModel,
                modelPath: explicitPath,
                modelDir: modelDir,
                editionPreference: effectiveEdition,
                context: ctx,
                backend: backend,
                checkHardware: !noHardwareCheck,
                progress: progress,
                quiet: out.options.quiet,
                palette: out.palette
            )
            session = try LLMRuntime.openSession(loaded.llm, context: ctx, backend: backend)
        } catch {
            progress.finish()
            throw error
        }
        LLMRuntime.warnIfBackendFallback(session, palette: out.palette, quiet: out.options.quiet)
        guard let tokenizer = loaded.llm.tokenizer else {
            throw RunError("Model has no tokenizer loaded.")
        }

        let ppPromptIDs = Self.makeBenchmarkPrompt(tokenizer: tokenizer, count: promptTokens)
        // Measure tg128 after a short chat prompt (32 tokens at most), as llama-bench does, so plain decoding
        // and drafting, when the model file has a draft head, both run at steady-state speed.
        let tgPromptIDs = Self.makeDecodePrompt(tokenizer: tokenizer, chatFormat: loaded.llm.chatFormat)

        let diffOpts = try LLMRuntime.makeDiffusionOptions(
            canvasLength: canvasLength,
            entropyBound: entropyBound,
            maxSteps: maxSteps,
            seed: 42,
            isDiffusionModel: loaded.llm.info.isDiffusion
        )
        let usableBenchCtx = LLMRuntime.usableContextBudget(session.contextLength)
        let clampedPPIDs = session.contextLength > 0 && ppPromptIDs.count >= usableBenchCtx
            ? Array(ppPromptIDs.prefix(max(1, usableBenchCtx - 2)))
            : ppPromptIDs
        let clampedTGIDs = session.contextLength > 0 && tgPromptIDs.count >= usableBenchCtx
            ? Array(tgPromptIDs.prefix(max(1, usableBenchCtx - 16)))
            : tgPromptIDs
        let clampedGenTokens = LLMRuntime.effectiveMaxTokens(
            requested: genTokens,
            sessionContextLength: session.contextLength,
            promptTokens: clampedTGIDs.count
        )
        let clampedWarmTokens = LLMRuntime.effectiveMaxTokens(
            requested: 4,
            sessionContextLength: session.contextLength,
            promptTokens: min(8, clampedTGIDs.count)
        )
        let ppOpts = LLMRuntime.makeOptions(maxTokens: 1, temperature: 0, seed: 0, noSpec: noSpec, stopTokens: [], diffusion: diffOpts)
        let tgOpts = LLMRuntime.makeOptions(maxTokens: clampedGenTokens, temperature: 0, seed: 0, noSpec: noSpec, stopTokens: [], diffusion: diffOpts)

        progress.update(nil, label: "warming up")
        let warmOpts = LLMRuntime.makeOptions(maxTokens: clampedWarmTokens, temperature: 0, seed: 0, noSpec: noSpec, stopTokens: [], diffusion: diffOpts)
        do {
            _ = try session.generate(prompt: Array(clampedTGIDs.prefix(min(8, clampedTGIDs.count))), options: warmOpts)
        } catch {
            progress.finish()
            throw LLMRuntime.formatError(error)
        }

        var samples: [RunSample] = []
        var peakDirty: UInt64 = LLMMemory.currentDirtyBytes()

        for i in 1...runs {
            progress.update(Double(i - 1) / Double(runs), label: "run \(i)/\(runs)")
            let (ppGen, tgGen) = try {
                do {
                    let pp = try session.generate(prompt: clampedPPIDs, options: ppOpts)
                    let dirtyAfterPP = LLMMemory.currentDirtyBytes()
                    if dirtyAfterPP > peakDirty { peakDirty = dirtyAfterPP }

                    let tg = try session.generate(prompt: clampedTGIDs, options: tgOpts)
                    return (pp, tg)
                } catch {
                    progress.finish()
                    throw LLMRuntime.formatError(error)
                }
            }()
            let tgDiff = session.lastDiffusionMetrics
            let dirtyAfterTG = LLMMemory.currentDirtyBytes()
            if dirtyAfterTG > peakDirty { peakDirty = dirtyAfterTG }

            let pp = ppGen.prefillSeconds > 0 ? Double(ppGen.promptTokens) / ppGen.prefillSeconds : 0
            let tg = tgGen.decodeSeconds > 0 ? Double(tgGen.tokens.count) / tgGen.decodeSeconds : 0
            let ttft = ppGen.prefillSeconds * 1000.0
            samples.append(RunSample(
                run: i,
                promptTokPerSec: round2(pp),
                genTokPerSec: round2(tg),
                ttftMs: round2(ttft),
                dirtyMemoryBytes: max(peakDirty, dirtyAfterTG),
                tokensPerForward: tgDiff.map { round2($0.tokensPerForward) },
                denoisingSteps: tgDiff?.denoisingSteps,
                canvasesCompleted: tgDiff?.canvasesCompleted
            ))
        }
        progress.finish()

        let meanPP = round2(samples.map(\.promptTokPerSec).reduce(0, +) / Double(samples.count))
        let meanTG = round2(samples.map(\.genTokPerSec).reduce(0, +) / Double(samples.count))
        let meanTTFT = round2(samples.map(\.ttftMs).reduce(0, +) / Double(samples.count))
        let tpfVals = samples.compactMap(\.tokensPerForward)
        let meanTPF: Double? = tpfVals.isEmpty ? nil : round2(tpfVals.reduce(0, +) / Double(tpfVals.count))
        let stepVals = samples.compactMap(\.denoisingSteps)
        let meanSteps: Int? = stepVals.isEmpty ? nil : Int((Double(stepVals.reduce(0, +)) / Double(stepVals.count)).rounded())
        let canvasVals = samples.compactMap(\.canvasesCompleted)
        let meanCanvases: Int? = canvasVals.isEmpty ? nil : Int((Double(canvasVals.reduce(0, +)) / Double(canvasVals.count)).rounded())
        let systemSpecs = LLMSystemSpecs.current()
        let hwSummary = LLMMemory.hardwareSummary(backend: session.backend.displayName)

        let report = Report(
            model: loaded.modelID,
            displayName: loaded.displayName,
            edition: loaded.edition.rawValue,
            backend: session.backend.displayName,
            hardware: hwSummary,
            system: systemSpecs,
            weightPath: loaded.weightPath,
            weightFileBytes: loaded.fileSizeBytes,
            promptTokens: promptTokens,
            genTokens: genTokens,
            runs: runs,
            speculative: !noSpec && !loaded.llm.info.isDiffusion,
            ppTokPerSec: meanPP,
            tgTokPerSec: meanTG,
            ttftMs: meanTTFT,
            peakDirtyMemoryBytes: peakDirty,
            tokensPerForward: meanTPF,
            denoisingSteps: meanSteps,
            canvasesCompleted: meanCanvases,
            samples: samples
        )
        return (report, loaded)
    }

    private func renderCard(
        report: Report,
        loaded: LoadedLLM,
        savedPath: String?,
        wantsCopy: Bool,
        copiedToClipboard: Bool,
        reproduceCmd: String,
        showShareHint: Bool,
        out: Output
    ) {
        Brand.header(out)
        let p = out.palette
        let cardWidth = min(max(60, Terminal.columns - 4), 84)

        let edBadge = loaded.edition == .desertAntSilver
            ? p.silverBadge()
            : p.dim(loaded.edition.rawValue)
        let cpuSuffix = report.backend == "CPU" ? "  ·  CPU" : ""
        let machineLine = LLMMemory.hardwareSummary() + cpuSuffix
        out.line("\(p.model(loaded.displayName))  \(edBadge)  \(p.dim(machineLine))")
        out.line(p.rule(cardWidth))

        func metric(_ label: String, _ value: String, emphasis: Bool = false) {
            let key = p.dim(label.padding(toLength: 16, withPad: " ", startingAt: 0))
            let val = emphasis ? p.bold(p.ok(value)) : value
            out.line("  \(key)\(val)")
        }

        metric("Write speed", String(format: "%.1f tok/s", report.tgTokPerSec), emphasis: true)
        if let tpf = report.tokensPerForward {
            metric("Tokens / step", String(format: "%.1f tok/fwd", tpf))
        }
        if let steps = report.denoisingSteps {
            let canvasNote = report.canvasesCompleted.map { " (\($0) \($0 == 1 ? "canvas" : "canvases"))" } ?? ""
            metric("Denoise steps", "\(steps) steps\(canvasNote)")
        }
        metric("Prompt read", String(format: "%.1f tok/s", report.ppTokPerSec))
        metric("First token", String(format: "%.1fms", report.ttftMs))
        metric("Memory", LLMMemory.formatBytes(report.peakDirtyMemoryBytes), emphasis: true)
        if report.weightFileBytes > 0 {
            metric("Model on disk", LLMMemory.formatBytes(report.weightFileBytes))
        }
        metric("Edition", report.edition)
        if report.runs > 1 {
            metric("Runs", "\(report.runs)")
        }
        out.line(p.rule(cardWidth))

        if let savedPath {
            let label = p.dim("Saved card".padding(toLength: 13, withPad: " ", startingAt: 0))
            out.line("  \(label)\(savedPath)")
        }
        if wantsCopy {
            let label = p.dim("Clipboard".padding(toLength: 13, withPad: " ", startingAt: 0))
            let status = copiedToClipboard ? p.ok("Markdown summary copied") : p.warn("clipboard unavailable on this host")
            out.line("  \(label)\(status)")
        }
        if showShareHint && !out.options.quiet {
            if savedPath != nil || wantsCopy {
                out.line()
            }
            out.line("\(p.dim("Share this result:"))  \(p.model(reproduceCmd))")
        }
        out.line()
    }

    static func makeBenchmarkPrompt(tokenizer: LLMTokenizer, count: Int) -> [Int] {
        let passage = "Memory-mapped weight files keep clean pages outside the process dirty footprint on Apple silicon. "
        let seed = tokenizer.encode(passage)
        guard !seed.isEmpty else {
            return Array(repeating: 1, count: count)
        }
        var ids: [Int] = []
        ids.reserveCapacity(count)
        while ids.count < count {
            let take = min(seed.count, count - ids.count)
            ids.append(contentsOf: seed.prefix(take))
        }
        return ids
    }

    static func makeDecodePrompt(tokenizer: LLMTokenizer, chatFormat: LLMChatFormat) -> [Int] {
        let formatted = chatFormat.format(
            messages: [.user("Write a short technical note about memory-mapped files.")],
            addGenerationPrompt: true
        )
        let ids = tokenizer.encode(formatted)
        return ids.isEmpty ? [1] : Array(ids.prefix(32))
    }

    static func findExecutable(named names: [String]) -> String? {
        let envPath = ProcessInfo.processInfo.environment["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        let dirs = envPath.split(separator: ":").map(String.init)
        let fm = FileManager.default
        for name in names {
            for dir in dirs {
                let candidate = (dir as NSString).appendingPathComponent(name)
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    static func formatTable(headers: [String], rows: [[String]]) -> [String] {
        var widths = headers.map(\.count)
        for row in rows {
            for (i, cell) in row.enumerated() where i < widths.count {
                widths[i] = max(widths[i], cell.count)
            }
        }
        func render(_ cells: [String]) -> String {
            cells.enumerated().map { i, cell in
                if i == cells.count - 1 { return cell }
                return cell.padding(toLength: widths[i], withPad: " ", startingAt: 0)
            }.joined(separator: "  ")
        }
        var lines: [String] = []
        lines.append(render(headers))
        lines.append(widths.map { String(repeating: "-", count: $0) }.joined(separator: "  "))
        for row in rows {
            lines.append(render(row))
        }
        return lines
    }

    private func round2(_ v: Double) -> Double {
        (v * 100.0).rounded() / 100.0
    }
}
