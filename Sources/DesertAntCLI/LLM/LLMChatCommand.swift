import ArgumentParser
import LLM

struct Chat: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "chat",
        abstract: "Start an interactive chat session with a local language model."
    )

    @Argument(help: "The language model id or alias, such as diffusion-gemma-26b or qwen3.5-4b.")
    var model: String?

    @Option(name: [.short, .long], help: "Attach a local text or code file to the first message. Pass -f/--file once per file.")
    var file: [String] = []

    @Option(name: .long, help: "System prompt for the conversation.")
    var system: String?

    @Option(name: .customLong("max-tokens"), help: "Maximum tokens per reply. Uncapped by default (uses the remaining context window).")
    var maxTokens: Int?

    @Option(name: .customLong("temp"), help: "Sampling temperature. Defaults to 0.6.")
    var temp: Float = 0.6

    @Option(name: .long, help: "Random seed for sampling. Defaults to 0.")
    var seed: UInt64 = 0

    @Option(name: .long, help: "Context window in tokens. Defaults to the model and memory recommendation.")
    var context: Int?

    @Flag(name: .customLong("no-spec"), help: "Disable speculative decoding.")
    var noSpec = false

    @Option(name: .long, help: "Compute backend: auto (default), gpu, metal, cuda, vulkan, or cpu.")
    var backend: LLMBackendPreference = .auto

    @Flag(name: .customLong("no-hardware-check"), help: "Skip memory and hardware preflight checks when loading weights.")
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

    @Flag(name: .long, help: "Let the model read public web pages. It asks before each request.")
    var web = false

    @Option(name: .long, help: "Working folder path for scoped file tools (overrides saved folder).")
    var dir: String?

    @Flag(name: .customLong("no-dir"), help: "Disable working folder access for this session.")
    var noDir = false

    @Flag(name: .customLong("read-only"), help: "Mount the working folder read-only (disables workspace_edit_file and workspace_write_file).")
    var readOnly = false

    @Flag(name: .customLong("continue"), help: "Resume the most recent saved chat session.")
    var resume = false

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
        if dir != nil && noDir {
            throw ValidationError("Pass either --dir or --no-dir, not both.")
        }
    }

    func run() async throws {
        let out = Output(options: global)
        var resolvedModel = model
        if resume, resolvedModel == nil, modelPath == nil,
           let previous = ChatSessionStore.latest() {
            resolvedModel = previous.modelID
        }
        if resolvedModel == nil, modelPath == nil,
           TerminalPrompt.isInteractive, !out.isJSON, !out.options.quiet {
            guard let picked = ModelPicker.pickLLM(
                title: "Choose a model to chat with",
                extraDir: modelDir,
                palette: out.palette
            ) else {
                return
            }
            out.line()
            resolvedModel = picked.id
        }
        let effectiveEdition: LLMEditionPreference? = edition ?? (standard ? .standard : nil)
        let workspace = try WorkspaceConfig.resolveForSession(explicitDir: dir, noDir: noDir, readOnly: readOnly)
        try await LLMRun.execute(
            LLMRun.Request(
                modelQuery: resolvedModel,
                modelPath: modelPath,
                modelDir: modelDir,
                editionPreference: effectiveEdition,
                promptParts: [],
                explicitInput: nil,
                attachedFiles: file,
                systemPrompt: system,
                maxTokens: maxTokens,
                temperature: temp,
                seed: seed,
                context: context,
                noSpec: noSpec,
                backend: backend,
                checkHardware: !noHardwareCheck,
                hideThink: hideThink || !think,
                noThink: noThink,
                think: think,
                showStats: stats,
                hideStats: noStats,
                canvasLength: canvasLength,
                entropyBound: entropyBound,
                maxSteps: maxSteps,
                liveCanvas: !noLiveCanvas,
                enableTools: tools || workspace != nil,
                enableWeb: web,
                resumeSession: resume,
                workspace: workspace,
                conversational: true
            ),
            out: out
        )
    }
}
