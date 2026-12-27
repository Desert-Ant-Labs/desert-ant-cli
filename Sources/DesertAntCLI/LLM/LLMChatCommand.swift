import ArgumentParser
import Foundation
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

    @Option(name: .long, help: ArgumentHelp(LLMContextOption.helpText))
    var context: LLMContextOption?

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

    @Flag(name: .long, help: "Let the model search the web and read public pages. It asks before each request.")
    var web = false

    @Flag(name: .customLong("allow-web"), help: "Turn web search and page reading on and run public requests without asking. Local addresses stay blocked.")
    var allowWeb = false

    @Flag(name: .customLong("auto-edit"), help: "Apply file edits in the working folder without asking (default for new writable sessions). Locked lines and Git actions still ask.")
    var autoEdit = false

    @Flag(name: .long, help: "Ask before each file edit or build/test command instead of starting in auto-edit mode.")
    var ask = false

    @Flag(name: [.customLong("allow-all"), .customLong("yolo")], help: "Approve all file edits, Git actions, shell commands, and web requests without asking, even without a terminal. Never saved.")
    var allowAll = false

    @Flag(name: .customLong("no-check"), help: "Turn off the check after answers.")
    var noCheck = false

    @Flag(name: .customLong("no-scout"), help: "Turn off Desert Ant Scout for this session.")
    var noScout = false

    @Option(name: .customLong("allow"), help: "Allow matching file or web patterns for this session (e.g. docs/*.md, src/**, web:docs.swift.org). Repeat for multiple rules.")
    var allow: [String] = []

    @Option(name: .customLong("max-rounds"), help: "Maximum tool rounds per turn. Defaults to 0 (unlimited).")
    var maxRounds: Int = 0

    @Option(name: .customLong("command-timeout"), help: "Default timeout in seconds for workspace_run commands (1 to 600, default 45).")
    var commandTimeout: Int?

    @Option(name: .long, help: "Working folder path for scoped file tools (overrides saved folder).")
    var dir: String?

    @Flag(name: .customLong("no-dir"), help: "Disable working folder access for this session.")
    var noDir = false

    @Flag(name: .customLong("read-only"), help: "Mount the working folder read-only (disables workspace_edit_file and workspace_write_file).")
    var readOnly = false

    @Flag(name: .customLong("continue"), help: "Resume the most recent saved chat session.")
    var continueLatest = false

    @Option(name: .long, help: "Resume a specific saved chat session by id or name.")
    var resume: String?

    @Flag(name: .long, help: "Open a forked copy of a resumed session instead of appending to the original transcript.")
    var fork = false

    @Option(name: [.short, .long], help: "Title for this chat session, written to the transcript header.")
    var name: String?

    @Option(name: .customLong("session-id"), help: "Explicit session id for the transcript file (letters, digits, '-' or '_').")
    var sessionId: String?

    @Option(name: .long, help: "Connect to a running `da serve` URL so multiple sessions share one loaded model.")
    var server: String?

    @Flag(name: .customLong("no-server"), help: "Load the model in this process, without a server.")
    var noServer = false

    @Flag(name: .customLong("list-commands"), help: "Print available slash commands (combine with --json for machine-readable output) and exit.")
    var listCommands = false

    @Flag(name: .long, help: "Print chat capabilities and transcript format metadata (combine with --json) and exit.")
    var capabilities = false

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
        if server != nil && noServer {
            throw ValidationError("Pass either --server or --no-server, not both.")
        }
        if continueLatest && resume != nil {
            throw ValidationError("Pass either --continue or --resume <id>, not both.")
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
        if autoEdit && noDir {
            throw ValidationError("--auto-edit requires a working folder. Omit --no-dir or pass --dir.")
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
        if let sid = sessionId, ChatTranscript.sanitizeSessionID(sid) == nil {
            throw ValidationError("Invalid --session-id '\(sid)'. Use 1 to 64 letters, digits, '-' or '_'.")
        }
    }

    func run() async throws {
        let out = Output(options: global)

        if capabilities {
            let payload = ChatSlashCommands.capabilities()
            if out.isJSON {
                out.emit(payload)
            } else {
                out.line("Desert Ant CLI \(payload.cliVersion) (transcript v\(payload.transcriptVersion))")
                out.line("Transcripts: \(payload.transcriptDirectory)")
                out.line("Flags: \(payload.flags.joined(separator: " "))")
            }
            return
        }

        if listCommands {
            let payload = ChatSlashCommands.CommandsPayload(commands: ChatSlashCommands.all)
            if out.isJSON {
                out.emit(payload)
            } else {
                for cmd in payload.commands {
                    let sig = cmd.arguments.map { "\(cmd.name) \($0)" } ?? cmd.name
                    out.line("  \(sig.padding(toLength: 32, withPad: " ", startingAt: 0)) \(cmd.description)")
                }
            }
            return
        }

        // Resolve resumed session before picking model or workspace so `--resume <id>` reopens
        // the chat on its original model, edition, and working folder unless overridden.
        var resumedSession: ChatTranscript.LoadedSession? = nil
        if let resumeQuery = resume {
            guard let found = ChatSessionStore.find(idOrName: resumeQuery) else {
                throw RunError("No saved chat session matching '\(resumeQuery)'. Run `\(Invocation.name) sessions list` to see available chats.")
            }
            resumedSession = found
        } else if continueLatest {
            resumedSession = ChatSessionStore.latestLoaded(forModel: model)
        }

        if let found = resumedSession, !found.isLegacyJSON, !fork {
            if let openPid = ChatSessionLock.holderPID(
                forSessionId: found.id,
                filePath: found.filePath,
                excludingPID: ProcessInfo.processInfo.processIdentifier
            ) {
                throw RunError(
                    "Session '\(found.id)' is already open in process \(openPid). " +
                    "Close that session first or pass --fork to open an independent copy."
                )
            }
        }

        var resolvedModel = model ?? resumedSession?.modelID
        var effectiveEdition: LLMEditionPreference? = edition ?? (standard ? .standard : nil)
        if effectiveEdition == nil, let resumedEd = resumedSession?.edition,
           let parsed = LLMEditionPreference(rawValue: resumedEd.lowercased()) {
            effectiveEdition = parsed
        }

        // When no model is specified and no server was explicitly requested, check if a live
        // local `da serve` is already running before showing an interactive picker.
        let discoveredServer: ServeDiscovery.LiveServer?
        if let explicitServer = server {
            discoveredServer = try await ServeDiscovery.connect(explicitURL: explicitServer)
        } else if !noServer && modelPath == nil {
            discoveredServer = await ServeDiscovery.autoDiscover(
                requestedModel: resolvedModel,
                requestedEdition: effectiveEdition
            )
        } else {
            discoveredServer = nil
        }

        if resolvedModel == nil, let live = discoveredServer {
            resolvedModel = live.modelID
            if effectiveEdition == nil,
               let parsed = LLMEditionPreference(rawValue: live.edition.lowercased()) {
                effectiveEdition = parsed
            }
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

        let explicitDir = dir ?? (noDir ? nil : resumedSession?.workspace)
        let effectiveReadOnly = readOnly || (dir == nil && resumedSession?.workspaceMode == "ro")
        if allowAll && effectiveReadOnly {
            throw RunError("Cannot use --allow-all with a read-only resumed session. Pass --dir <folder> to reconnect it writable, or omit --allow-all.")
        }
        let workspace = try WorkspaceConfig.resolveForSession(
            explicitDir: explicitDir,
            noDir: noDir,
            readOnly: effectiveReadOnly
        )

        let effectiveSystem = system ?? resumedSession?.systemPrompt
        let effectiveNoThink: Bool
        let effectiveHideThink: Bool
        if think {
            effectiveNoThink = false
            effectiveHideThink = hideThink
        } else if noThink {
            effectiveNoThink = true
            effectiveHideThink = true
        } else if let prevLevel = resumedSession?.thinkingLevel {
            effectiveNoThink = (prevLevel == "off")
            effectiveHideThink = hideThink || !(resumedSession?.thinkingVisible ?? false)
        } else {
            effectiveNoThink = false
            effectiveHideThink = hideThink || !think
        }

        try await LLMRun.execute(
            LLMRun.Request(
                modelQuery: resolvedModel,
                modelPath: modelPath,
                modelDir: modelDir,
                editionPreference: effectiveEdition,
                promptParts: [],
                explicitInput: nil,
                attachedFiles: file,
                systemPrompt: effectiveSystem,
                maxTokens: maxTokens,
                temperature: temp,
                seed: seed,
                context: context,
                noSpec: noSpec,
                backend: backend,
                checkHardware: !noHardwareCheck,
                hideThink: effectiveHideThink,
                noThink: effectiveNoThink,
                think: think,
                showStats: stats,
                hideStats: noStats,
                canvasLength: canvasLength,
                entropyBound: entropyBound,
                maxSteps: maxSteps,
                liveCanvas: !noLiveCanvas,
                enableTools: tools,
                enableWeb: web || allowWeb,
                autoEdit: autoEdit,
                ask: ask,
                allowAll: allowAll,
                noCheck: noCheck,
                noScout: noScout,
                allowWeb: allowWeb,
                allowRules: try allow.map { try PermissionStore.parseRule($0) },
                maxRounds: maxRounds > 0 ? maxRounds : nil,
                commandTimeout: commandTimeout,
                resumeSession: continueLatest || resume != nil,
                resumedSession: resumedSession,
                forkSession: fork,
                sessionName: name,
                explicitSessionId: sessionId.flatMap(ChatTranscript.sanitizeSessionID),
                connectedServer: discoveredServer,
                inProcess: noServer,
                workspace: workspace,
                conversational: true
            ),
            out: out
        )
    }
}
