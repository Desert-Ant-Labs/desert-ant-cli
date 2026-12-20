import Foundation
import LLM

/// Exposes local model discovery (`desertant_models`) and on-device LLM inference (`desertant_llm`).
actor MCPLLMToolsProvider: MCPToolProvider {
    static let modelsToolName = "desertant_models"
    static let llmToolName = "desertant_llm"

    let defaultModel: String?
    let modelDir: String?
    let backend: LLMBackendPreference
    let includeLLMTool: Bool
    let allowDownload: Bool

    private var cachedEngine: (key: String, engine: ServeEngine)?
    private let inferenceQueue = DispatchQueue(label: "desertant.mcp.llm.generate", qos: .userInitiated)

    init(
        defaultModel: String? = nil,
        modelDir: String? = nil,
        backend: LLMBackendPreference = .auto,
        includeLLMTool: Bool = true,
        allowDownload: Bool = true
    ) {
        self.defaultModel = defaultModel
        self.modelDir = modelDir
        self.backend = backend
        self.includeLLMTool = includeLLMTool
        self.allowDownload = allowDownload
    }

    nonisolated func listTools() async -> [MCPToolDescriptor] {
        var tools: [MCPToolDescriptor] = [
            MCPToolDescriptor(
                name: Self.modelsToolName,
                title: "List Local Models",
                description: "List available local Desert Ant open-weight LLMs and specialist models with hardware fit and download status.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([:]),
                    "additionalProperties": .bool(false),
                ]),
                annotations: MCPToolAnnotations(
                    title: "List Local Models",
                    readOnlyHint: true,
                    destructiveHint: false,
                    idempotentHint: true,
                    openWorldHint: false
                )
            ),
        ]

        if includeLLMTool {
            tools.append(
                MCPToolDescriptor(
                    name: Self.llmToolName,
                    title: "Run Local LLM",
                    description: "Generate text locally on device using a Desert Ant open-weight LLM (for example qwen4-35b-a3b, diffusion-gemma-26b, gemma-4-e4b, or qwen3.5-4b). Runs 100% on device.",
                    inputSchema: .object([
                        "type": .string("object"),
                        "properties": .object([
                            "prompt": .object([
                                "type": .string("string"),
                                "description": .string("Single-turn user prompt to run locally. Provide either 'prompt' or 'messages'."),
                            ]),
                            "messages": .object([
                                "type": .string("array"),
                                "description": .string("Optional multi-turn conversation messages ({role: 'system'|'user'|'assistant', content: string})."),
                                "items": .object([
                                    "type": .string("object"),
                                    "properties": .object([
                                        "role": .object(["type": .string("string")]),
                                        "content": .object(["type": .string("string")]),
                                    ]),
                                    "required": .array([.string("role"), .string("content")]),
                                ]),
                            ]),
                            "model": .object([
                                "type": .string("string"),
                                "description": .string("Optional model id or alias (for example qwen4-35b-a3b, gemma-4-e4b, or qwen3.5-4b). Defaults to the server's --model or best cached model."),
                            ]),
                            "system": .object([
                                "type": .string("string"),
                                "description": .string("Optional system prompt prepended when using 'prompt'."),
                            ]),
                            "max_tokens": .object([
                                "type": .string("integer"),
                                "description": .string("Optional maximum tokens to generate."),
                            ]),
                            "temperature": .object([
                                "type": .string("number"),
                                "description": .string("Optional sampling temperature (default 0 for greedy deterministic output)."),
                            ]),
                            "seed": .object([
                                "type": .string("integer"),
                                "description": .string("Optional RNG seed when sampling (default 0)."),
                            ]),
                            "include_thinking": .object([
                                "type": .string("boolean"),
                                "description": .string("When true, preserves <think> reasoning blocks in the returned text (default false)."),
                            ]),
                            "no_spec": .object([
                                "type": .string("boolean"),
                                "description": .string("When true, disables speculative drafting for this call (default false)."),
                            ]),
                        ]),
                        "additionalProperties": .bool(false),
                    ]),
                    annotations: MCPToolAnnotations(
                        title: "Run Local LLM",
                        readOnlyHint: true,
                        destructiveHint: false,
                        idempotentHint: false,
                        openWorldHint: false
                    )
                )
            )
        }
        return tools
    }

    nonisolated func canHandle(toolName: String) async -> Bool {
        if toolName == Self.modelsToolName { return true }
        if includeLLMTool && toolName == Self.llmToolName { return true }
        return false
    }

    func callTool(name: String, arguments: ToolJSONValue, context: MCPRequestContext) async throws -> MCPToolResult {
        switch name {
        case Self.modelsToolName:
            let catalog = Self.buildCatalogValue(modelDir: modelDir)
            return .json(catalog, isError: false)
        case Self.llmToolName where includeLLMTool:
            return await runLocalLLMTool(arguments: arguments, context: context)
        default:
            throw MCPProtocolError(code: JSONRPCErrorCode.invalidParams, message: "Unknown LLM tool: \(name)")
        }
    }

    static func buildCatalogValue(modelDir: String?) -> ToolJSONValue {
        let caps = LLMDeviceCapabilities.current(cacheRoot: CacheLocation.cacheRootOverride)
        let llms: [ToolJSONValue] = LLMCatalog.all.map { entry in
            let local = LLMCatalog.findLocalEditions(for: entry, extraDir: modelDir)
            let fit = LLMCatalog.fit(for: entry, local: local.preferred, capabilities: caps).label
            return .object([
                "id": .string(entry.id),
                "name": .string(entry.displayName),
                "role": .string(LLMCatalog.roleLabel(for: entry.id)),
                "cached": .bool(local.isAnyLocal),
                "fit": .string(fit.rawValue),
                "default_edition": .string(entry.defaultEdition.edition.rawValue),
                "is_diffusion": .bool(entry.isDiffusion),
            ])
        }

        let specialists: [ToolJSONValue] = Runners.all.values.sorted { $0.id < $1.id }.map { runner in
            .object([
                "id": .string(runner.id),
                "tool": .string(SpecialistToolRegistry.toolName(for: runner.id)),
                "input": .string(runner.inputKind.rawValue),
                "downloaded": .bool(runner.isDownloaded()),
            ])
        }

        return .object([
            "hardware": .string(LLMMemory.hardwareSummary()),
            "llms": .array(llms),
            "specialists": .array(specialists),
        ])
    }

    private func runLocalLLMTool(arguments: ToolJSONValue, context: MCPRequestContext) async -> MCPToolResult {
        guard let obj = arguments.objectValue else {
            return .error("Arguments for \(Self.llmToolName) must be a JSON object.")
        }

        let messages: [LLMMessage]
        if let rawMessages = obj["messages"]?.arrayValue, !rawMessages.isEmpty {
            var parsed: [LLMMessage] = []
            var sawSystem = false
            for item in rawMessages {
                guard let msgObj = item.objectValue,
                      let role = msgObj["role"]?.stringValue?.lowercased(),
                      let content = msgObj["content"]?.stringValue else {
                    return .error("Each entry in 'messages' must have string 'role' and 'content' fields.")
                }
                switch role {
                case "system":
                    sawSystem = true
                    parsed.append(.system(content))
                case "user": parsed.append(.user(content))
                case "assistant": parsed.append(.assistant(content))
                default:
                    return .error("Unsupported message role '\(role)'. Expected 'system', 'user', or 'assistant'.")
                }
            }
            if !sawSystem, let system = obj["system"]?.stringValue, !system.isEmpty {
                parsed.insert(.system(system), at: 0)
            }
            messages = parsed
        } else if let prompt = obj["prompt"]?.stringValue, !prompt.isEmpty {
            var built: [LLMMessage] = []
            if let system = obj["system"]?.stringValue, !system.isEmpty {
                built.append(.system(system))
            }
            built.append(.user(prompt))
            messages = built
        } else {
            return .error("Missing required 'prompt' or 'messages' argument.")
        }

        let rawModel = obj["model"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedModel = (rawModel?.isEmpty == false ? rawModel : nil)
            ?? defaultModel
            ?? LLMCatalog.cachedModels(extraDir: modelDir).first?.entry.id
        guard let modelQuery = requestedModel else {
            return .error("No local LLM cached yet. Pass a model id (for example qwen3.5-4b) or run `\(Invocation.name) pull`.")
        }

        let maxTokens = obj["max_tokens"]?.intValue
        if let maxTokens, maxTokens <= 0 {
            return .error("'max_tokens' must be a positive integer.")
        }
        let temperature = Float(obj["temperature"]?.doubleValue ?? 0)
        if !temperature.isFinite || temperature < 0 {
            return .error("'temperature' must be a non-negative number.")
        }
        let seedVal = obj["seed"]?.intValue ?? 0
        let seed = UInt64(max(0, seedVal))
        let includeThinking = obj["include_thinking"]?.boolValue ?? false
        let noSpec = obj["no_spec"]?.boolValue ?? false

        do {
            let parsedQuery = LLMCatalog.parseModelSpec(modelQuery)
            let resolvedEntry = LLMCatalog.resolve(parsedQuery.query)
            if !allowDownload, let entry = resolvedEntry {
                let local = LLMCatalog.findLocalEditions(for: entry, extraDir: modelDir)
                if local.resolved(for: parsedQuery.edition) == nil {
                    return .error("Model '\(entry.id)' is not downloaded yet and auto-download is disabled (--no-download). Run `\(Invocation.name) pull \(entry.id)` first.")
                }
            }

            let resolvedID = resolvedEntry?.id ?? parsedQuery.query
            let resolvedEdition = (parsedQuery.edition ?? resolvedEntry?.defaultEdition ?? .silver).edition.rawValue
            let cacheKey = "\(resolvedID):\(resolvedEdition):noSpec=\(noSpec)"

            let engine: ServeEngine
            if let cached = cachedEngine, cached.key == cacheKey {
                engine = cached.engine
            } else {
                // Release any previously loaded model and KV cache before allocating the next one
                // so switching large models does not peak at 2x VRAM / unified memory.
                cachedEngine = nil
                context.logger.log(.info, "Loading local LLM \(modelQuery) (backend=\(backend.rawValue))")
                let quietPalette = Palette(enabled: false)
                let progress = Progress(palette: quietPalette, quiet: true)
                let loaded = try await LLMRuntime.load(
                    modelQuery: modelQuery,
                    modelPath: nil,
                    modelDir: modelDir,
                    editionPreference: nil,
                    context: nil,
                    backend: backend,
                    checkHardware: true,
                    progress: progress,
                    quiet: true,
                    palette: quietPalette
                )
                engine = try ServeEngine(loaded: loaded, context: nil, noSpec: noSpec, backend: backend, modelDir: modelDir)
                cachedEngine = ("\(loaded.modelID):\(loaded.edition.rawValue):noSpec=\(noSpec)", engine)
            }

            let res = try await runGenerationOffPool(
                engine: engine,
                messages: messages,
                maxTokens: maxTokens,
                temperature: temperature,
                seed: seed
            )

            let outputText = includeThinking ? res.text : ThinkStreamFilter.stripThinkBlocks(res.text)
            let tokPerSec = (res.metrics.decodeTokPerSec * 100).rounded() / 100
            let ttftMs = (res.metrics.ttftMs * 100).rounded() / 100
            let payload: ToolJSONValue = .object([
                "model": .string(engine.loaded.modelID),
                "edition": .string(engine.loaded.edition.rawValue),
                "text": .string(outputText),
                "tok_per_sec": .number(tokPerSec),
                "ttft_ms": .number(ttftMs),
            ])
            return .json(payload, isError: false)
        } catch {
            return .error(error.localizedDescription)
        }
    }

    private func runGenerationOffPool(
        engine: ServeEngine,
        messages: [LLMMessage],
        maxTokens: Int?,
        temperature: Float,
        seed: UInt64
    ) async throws -> LLMStreamResult {
        try await withCheckedThrowingContinuation { continuation in
            inferenceQueue.async {
                do {
                    let result = try engine.generate(
                        messages: messages,
                        maxTokens: maxTokens,
                        temperature: temperature,
                        seed: seed,
                        extraStops: []
                    ) { _ in true }
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
