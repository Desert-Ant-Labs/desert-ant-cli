import ArgumentParser
import Foundation
import LLM

struct Run: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run a specialist model or a local language model.",
        discussion: """
        Pass a language model id or alias with a prompt, pipe text on stdin, or run with no prompt \
        on a terminal to start an interactive chat session. For specialist models, pass --input or \
        --file. `desertant schema` lists each model's options.
        """
    )

    @Argument(help: "The model id or alias, such as emo, qwen3.5-4b, or gemma4-e2b.")
    var model: String?

    @Argument(help: "Prompt text for a language model.")
    var prompt: [String] = []

    @Option(name: .long, help: "Text for a text model. Without it, desertant reads stdin.")
    var input: String?

    @Option(name: [.short, .long], help: "Attach a file (text/code for LLMs; audio, video, or image for specialist models). Pass -f/--file once per file.")
    var file: [String] = []

    @Flag(help: "Also include the files in subfolders.")
    var recursive = false

    @Option(name: .customLong("option"), help: "A model option as key=value. Pass --option once per option.")
    var options: [String] = []

    @Option(name: .long, help: "System prompt for a language model.")
    var system: String?

    @Option(name: .customLong("max-tokens"), help: "Maximum tokens to generate for a language model. Uncapped by default (uses the remaining context window).")
    var maxTokens: Int?

    @Option(name: .customLong("temp"), help: "Sampling temperature for a language model. Defaults to 0.6 (0 with --json-schema).")
    var temp: Float?

    @Option(name: .long, help: "Random seed for sampling. Defaults to 0.")
    var seed: UInt64 = 0

    @Option(name: .long, help: ArgumentHelp(LLMContextOption.helpText))
    var context: LLMContextOption?

    @Flag(name: .customLong("no-spec"), help: "Disable speculative decoding for a language model.")
    var noSpec = false

    @Flag(name: .customLong("no-scout"), help: "Turn off Desert Ant Scout for this run.")
    var noScout = false

    @Option(name: .long, help: "Compute backend for a language model: auto (default), gpu, metal, cuda, vulkan, or cpu.")
    var backend: LLMBackendPreference = .auto

    @Flag(name: .customLong("no-hardware-check"), help: "Skip memory and hardware preflight checks when loading language model weights.")
    var noHardwareCheck = false

    @Option(name: .long, help: "Edition to run: silver (default) or standard.")
    var edition: LLMEditionPreference?

    @Flag(name: .long, help: "Use the standard Desert Ant edition instead of Desert Ant Silver.")
    var standard = false

    @Flag(name: .customLong("hide-think"), help: "Hide thinking blocks from output.")
    var hideThink = false

    @Flag(name: .customLong("no-think"), help: "Disable thinking output for models that support it.")
    var noThink = false

    @Flag(name: .long, help: "Enable thinking mode for Gemma 4 and DiffusionGemma models.")
    var think = false

    @Option(name: .customLong("canvas-length"), help: "Parallel diffusion canvas length (64, 128, or 256).")
    var canvasLength: Int?

    @Option(name: .customLong("entropy-bound"), help: "Entropy-Bound sampler budget for diffusion models. Defaults to 0.1.")
    var entropyBound: Float?

    @Option(name: .customLong("max-steps"), help: "Maximum denoising steps per canvas for diffusion models. Defaults to 48.")
    var maxSteps: Int?

    @Flag(name: .customLong("live-canvas"), help: "Show live denoising progress on a terminal for diffusion models (on by default in a TTY).")
    var liveCanvas = false

    @Flag(name: .customLong("no-live-canvas"), help: "Disable live denoising progress display for diffusion models.")
    var noLiveCanvas = false

    @Flag(name: .long, help: "Always print speed and memory stats to stderr.")
    var stats = false

    @Flag(name: .customLong("no-stats"), help: "Hide the speed and memory footer on a terminal.")
    var noStats = false

    @Flag(name: .long, help: "Equip the local LLM with Desert Ant specialist tools (voz, redact, emo, tongue, eye, ...).")
    var tools = false

    @Flag(name: .long, help: "Let a language model search the web and read public pages. It asks before each request.")
    var web = false

    @Flag(name: .customLong("allow-web"), help: "Turn web search and page reading on and run public requests without asking. Local addresses stay blocked.")
    var allowWeb = false

    @Flag(name: .customLong("auto-edit"), help: "Apply file edits in --dir without asking (default for new writable folders). Locked lines and Git actions still ask.")
    var autoEdit = false

    @Flag(name: .long, help: "Ask before each file edit or build/test command instead of starting in auto-edit mode.")
    var ask = false

    @Flag(name: [.customLong("allow-all"), .customLong("yolo")], help: "Approve all file edits, Git actions, shell commands, and web requests without asking, even without a terminal. Never saved.")
    var allowAll = false

    @Option(name: .customLong("allow"), help: "Allow matching file or web patterns for this run (e.g. docs/*.md, web:docs.swift.org). Repeat for multiple rules.")
    var allow: [String] = []

    @Option(name: .customLong("max-rounds"), help: "Maximum tool rounds per turn. Defaults to 0 (unlimited).")
    var maxRounds: Int = 0

    @Option(name: .customLong("command-timeout"), help: "Default timeout in seconds for workspace_run commands (1 to 600, default 45).")
    var commandTimeout: Int?

    @Option(name: .customLong("dir"), help: "Grant scoped folder tools (list, read, search, and write unless --read-only) inside this local folder.")
    var dir: String?

    @Flag(name: .customLong("read-only"), help: "Disallow writing files inside --dir.")
    var readOnly = false

    @Option(name: .customLong("json-schema"), help: "Constrain LLM output to a JSON schema (inline JSON or path to a .json file).")
    var jsonSchema: String?

    @Option(name: .customLong("model-path"), help: "Path to a local .antk language model file.")
    var modelPath: String?

    @Option(name: .customLong("model-dir"), help: "Directory to search for local .antk language model files.")
    var modelDir: String?

    @OptionGroup var global: GlobalOptions

    func validate() throws {
        if think && noThink {
            throw ValidationError("Pass either --think or --no-think, not both.")
        }
        if liveCanvas && noLiveCanvas {
            throw ValidationError("Pass either --live-canvas or --no-live-canvas, not both.")
        }
        if readOnly && dir == nil {
            throw ValidationError("--read-only applies to --dir. Pass the folder with --dir.")
        }
        if autoEdit && readOnly {
            throw ValidationError("Pass either --auto-edit or --read-only, not both.")
        }
        if autoEdit && ask {
            throw ValidationError("Pass either --auto-edit or --ask, not both.")
        }
        if allowAll && ask {
            throw ValidationError("Pass either --allow-all or --ask, not both.")
        }
        if allowAll && readOnly {
            throw ValidationError("Pass either --allow-all or --read-only, not both.")
        }
        if autoEdit && dir == nil {
            throw ValidationError("--auto-edit applies to --dir. Pass the folder with --dir.")
        }
        if maxRounds < 0 {
            throw ValidationError("--max-rounds must be 0 (unlimited) or a positive integer.")
        }
        if let t = commandTimeout, t < 1 || t > WorkspaceRunner.maxTimeoutSeconds {
            throw ValidationError("--command-timeout must be between 1 and \(WorkspaceRunner.maxTimeoutSeconds) seconds.")
        }
        for raw in allow {
            do {
                _ = try PermissionStore.parseRule(raw)
            } catch {
                throw ValidationError("Invalid --allow rule '\(raw)': \(error)")
            }
        }
    }

    private func llmRequest(
        modelQuery: String?,
        modelPath: String?,
        promptParts: [String],
        explicitInput: String?,
        workspace: WorkspaceScope?
    ) -> LLMRun.Request {
        let parsedAllowRules = allow.compactMap { try? PermissionStore.parseRule($0) }
        return LLMRun.Request(
            modelQuery: modelQuery,
            modelPath: modelPath,
            modelDir: modelDir,
            editionPreference: edition ?? (standard ? .standard : nil),
            promptParts: promptParts,
            explicitInput: explicitInput,
            attachedFiles: file,
            systemPrompt: system,
            maxTokens: maxTokens,
            temperature: temp ?? (jsonSchema != nil ? 0 : 0.6),
            seed: seed,
            context: context,
            noSpec: noSpec,
            backend: backend,
            checkHardware: !noHardwareCheck,
            hideThink: hideThink,
            noThink: noThink,
            think: think,
            showStats: stats,
            hideStats: noStats,
            canvasLength: canvasLength,
            entropyBound: entropyBound,
            maxSteps: maxSteps,
            liveCanvas: !noLiveCanvas,
            enableTools: tools || workspace != nil,
            enableWeb: web || allowWeb,
            autoEdit: autoEdit,
            ask: ask,
            allowAll: allowAll,
            noScout: noScout,
            allowWeb: allowWeb,
            allowRules: parsedAllowRules,
            maxRounds: maxRounds > 0 ? maxRounds : nil,
            commandTimeout: commandTimeout,
            jsonSchema: jsonSchema,
            workspace: workspace
        )
    }

    func run() async throws {
        let out = Output(options: global)
        if LLMRun.shouldHandle(model: model, modelPath: modelPath) {
            let (resolvedQuery, resolvedPrompt) = LLMRun.resolveModelAndPrompt(
                model: model,
                prompt: prompt,
                modelPath: modelPath
            )
            let workspace = try dir.map { try WorkspaceScope(directory: $0, writable: !readOnly, createIfMissing: false) }
            try await LLMRun.execute(
                llmRequest(
                    modelQuery: resolvedQuery,
                    modelPath: modelPath,
                    promptParts: resolvedPrompt,
                    explicitInput: input,
                    workspace: workspace
                ),
                out: out
            )
            return
        }

        guard let model else {
            if modelPath == nil, prompt.isEmpty, input == nil,
               TerminalPrompt.isInteractive, !out.isJSON, !out.options.quiet {
                let workspace = try dir.map { try WorkspaceScope(directory: $0, writable: !readOnly, createIfMissing: false) }
                guard let picked = ModelPicker.pickLLM(
                    title: "Choose a language model to run",
                    extraDir: modelDir,
                    palette: out.palette
                ) else {
                    return
                }
                out.line()
                try await LLMRun.execute(
                    llmRequest(
                        modelQuery: picked.id,
                        modelPath: nil,
                        promptParts: [],
                        explicitInput: nil,
                        workspace: workspace
                    ),
                    out: out
                )
                return
            }
            throw ValidationError("Pass a model id or --model-path, or run `\(Invocation.name) init` to pick interactively.")
        }

        if Runners.runner(for: model) == nil {
            let suggestions = LLMCatalog.suggestMatches(for: model)
            if !suggestions.isEmpty {
                let names = suggestions.map(\.id).joined(separator: ", ")
                throw RunError("No model named \(model). Did you mean: \(names)? Run `\(Invocation.name) models` or `\(Invocation.name) init` to pick interactively.")
            }
        }

        if file.isEmpty {
            let joined = prompt.isEmpty ? nil : prompt.joined(separator: " ")
            try await Execute.run(id: model, rawInput: input ?? joined,
                                  arguments: RunArguments(options), out: out)
        } else {
            try await Execute.run(id: model, rawInputs: file, recursive: recursive,
                                  arguments: RunArguments(options), out: out)
        }
    }
}

struct Pull: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pull",
        abstract: "Download a specialist or language model's weights to the cache."
    )

    @Argument(help: "The model id or alias, such as emo, voz, gemma-4-e2b, or qwen3.5-4b. Omit to pick interactively.")
    var model: String?

    @Option(name: .long, help: "Edition of a language model to download: silver (default) or standard.")
    var edition: LLMEditionPreference?

    @Flag(name: .long, help: "Download the Desert Ant Silver edition of a language model, the default.")
    var silver = false

    @Flag(name: .long, help: "Download the standard Desert Ant edition of a language model instead of Desert Ant Silver.")
    var standard = false

    @Flag(name: .customLong("no-hardware-check"), help: "Skip memory and hardware preflight checks before downloading a language model.")
    var noHardwareCheck = false

    @Option(name: .long, help: "Compute backend for hardware preflight: auto (default), gpu, metal, cuda, vulkan, or cpu.")
    var backend: LLMBackendPreference = .auto

    @OptionGroup var global: GlobalOptions

    enum Target: Equatable {
        case llm(entry: CuratedLLM, edition: LLMEditionPreference?)
        case specialist(id: String)
    }

    struct Report: Encodable {
        let model: String
        let downloaded: Bool
        let edition: String?
        let path: String?
        let sizeBytes: UInt64?
        let alreadyDownloaded: Bool
    }

    static func resolveTarget(
        _ rawModel: String,
        edition: LLMEditionPreference? = nil,
        silver: Bool = false,
        standard: Bool = false
    ) throws -> Target {
        if silver && standard {
            throw ValidationError("Pass either --silver or --standard, not both.")
        }
        let (query, suffixEdition) = LLMCatalog.parseModelSpec(rawModel)
        let explicitEdition: LLMEditionPreference? = edition ?? (silver ? .silver : (standard ? .standard : suffixEdition))
        if let llm = LLMCatalog.resolve(query) {
            return .llm(entry: llm, edition: explicitEdition)
        }
        if let runner = Runners.runner(for: rawModel) {
            return .specialist(id: runner.id)
        }
        let suggestions = LLMCatalog.suggestMatches(for: rawModel)
        if !suggestions.isEmpty {
            let names = suggestions.map(\.id).joined(separator: ", ")
            throw RunError("No model named \(rawModel). Did you mean: \(names)? Run `\(Invocation.name) pull` to pick interactively.")
        }
        let runner = try Execute.resolveRunner(rawModel)
        return .specialist(id: runner.id)
    }

    func run() async throws {
        let out = Output(options: global)
        let resolvedModel: String
        if let explicit = model {
            resolvedModel = explicit
        } else if TerminalPrompt.isInteractive, !out.isJSON, !out.options.quiet {
            guard let picked = ModelPicker.pickLLM(
                title: "Choose a model to download",
                palette: out.palette
            ) else {
                return
            }
            out.line()
            resolvedModel = picked.id
        } else {
            throw ValidationError("Pass a model id to download, or run `\(Invocation.name) pull` in an interactive terminal.")
        }
        let target = try Self.resolveTarget(resolvedModel, edition: edition, silver: silver, standard: standard)

        switch target {
        case .llm(let entry, let editionPreference):
            let quietProgress = out.options.quiet || out.isJSON || !Terminal.isTTY(STDERR_FILENO)
            let progress = Progress(palette: out.palette, quiet: quietProgress)
            let result: (file: ResolvedLLMFile, alreadyDownloaded: Bool)
            do {
                result = try await LLMRuntime.ensureDownloaded(
                    entry: entry,
                    editionPreference: editionPreference,
                    backend: backend,
                    checkHardware: !noHardwareCheck,
                    progress: progress,
                    quiet: out.options.quiet,
                    palette: out.palette
                )
                progress.finish()
            } catch is DownloadCancelledError {
                progress.finish()
                throw ExitCode(143)
            } catch {
                progress.finish()
                throw error
            }
            if out.isJSON {
                out.emit(Report(
                    model: entry.id,
                    downloaded: true,
                    edition: result.file.edition.rawValue,
                    path: result.file.weightPath,
                    sizeBytes: result.file.fileSizeBytes,
                    alreadyDownloaded: result.alreadyDownloaded
                ))
            } else {
                let sizeStr = result.file.fileSizeBytes > 0 ? " (\(LLMMemory.formatBytes(result.file.fileSizeBytes)))" : ""
                if result.alreadyDownloaded {
                    out.line("\(out.palette.dim("ready"))  \(entry.id)\(sizeStr) was already downloaded.")
                } else {
                    out.line("\(out.palette.accent("ready"))  \(entry.id)\(sizeStr) is downloaded.")
                }
            }

        case .specialist(let id):
            let runner = try Execute.resolveRunner(id)
            let already = runner.isDownloaded()
            if !already {
                try await Execute.ensureDownloaded(runner, out: out)
            }
            if out.isJSON {
                out.emit(Report(
                    model: runner.id,
                    downloaded: true,
                    edition: nil,
                    path: nil,
                    sizeBytes: nil,
                    alreadyDownloaded: already
                ))
            } else if already {
                out.line("\(out.palette.dim("ready"))  \(runner.id) was already downloaded.")
            } else {
                out.line("\(out.palette.accent("ready"))  \(runner.id) is downloaded.")
            }
        }
    }
}
