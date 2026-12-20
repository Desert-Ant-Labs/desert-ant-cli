import ArgumentParser
import Foundation
import LLM

struct MCPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Start a local Model Context Protocol (MCP) server over stdio for coding agents."
    )

    @Option(name: .long, help: "Default language model id for the desertant_llm tool.")
    var model: String?

    @Option(name: .customLong("model-dir"), help: "Directory to search for local .antk files.")
    var modelDir: String?

    @Option(name: .long, help: "Compute backend for local LLMs: auto (default), gpu, metal, cuda, vulkan, or cpu.")
    var backend: LLMBackendPreference = .auto

    @OptionGroup var global: GlobalOptions

    func run() async throws {
        let handler = MCPProtocolHandler(defaultModel: model, modelDir: modelDir, backend: backend)
        while let line = Swift.readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if let response = await handler.handle(line: trimmed) {
                FileHandle.standardOutput.write(Data((response + "\n").utf8))
                fflush(nil)
            }
        }
    }
}

final class MCPProtocolHandler: @unchecked Sendable {
    static let protocolVersion = "2024-11-05"

    let defaultModel: String?
    let modelDir: String?
    let backend: LLMBackendPreference
    private var cachedEngine: (key: String, engine: ServeEngine)?

    init(defaultModel: String? = nil, modelDir: String? = nil, backend: LLMBackendPreference = .auto) {
        self.defaultModel = defaultModel
        self.modelDir = modelDir
        self.backend = backend
    }

    func toolDescriptors() -> [[String: Any]] {
        var list: [[String: Any]] = []
        for def in SpecialistToolRegistry.definitions() {
            var schemaObj: Any = ["type": "object", "properties": [:]]
            if let params = def.parameters,
               let data = params.toCompactJSONString().data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) {
                schemaObj = parsed
            }
            list.append([
                "name": def.name,
                "description": def.description ?? "Run Desert Ant local specialist.",
                "inputSchema": schemaObj,
            ])
        }

        list.append([
            "name": "desertant_models",
            "description": "List available local Desert Ant open-weight LLMs and specialist models with hardware fit and download status.",
            "inputSchema": [
                "type": "object",
                "properties": [:],
            ],
        ])

        list.append([
            "name": "desertant_llm",
            "description": "Generate text locally on device using a Desert Ant open-weight LLM (for example qwen4-35b-a3b, diffusion-gemma-26b, gemma-4-e4b, or qwen3.5-4b).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "prompt": ["type": "string", "description": "User prompt to run locally."],
                    "model": ["type": "string", "description": "Optional model id or alias. Defaults to the best cached fitting model."],
                    "system": ["type": "string", "description": "Optional system prompt."],
                    "max_tokens": ["type": "integer", "description": "Optional maximum tokens to generate."],
                ],
                "required": ["prompt"],
            ],
        ])
        return list
    }

    func handle(line: String) async -> String? {
        guard let data = line.data(using: .utf8),
              let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = req["method"] as? String else {
            return encodeJSONRPCError(id: NSNull(), code: -32700, message: "Invalid JSON-RPC request.")
        }

        let id = req["id"]
        if method.hasPrefix("notifications/") || id == nil {
            return nil
        }
        let responseID = id!

        switch method {
        case "initialize":
            let result: [String: Any] = [
                "protocolVersion": Self.protocolVersion,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": [
                    "name": "desert-ant",
                    "version": Version.cli,
                ],
            ]
            return encodeJSONRPCResult(id: responseID, result: result)

        case "ping":
            return encodeJSONRPCResult(id: responseID, result: [:])

        case "tools/list":
            return encodeJSONRPCResult(id: responseID, result: ["tools": toolDescriptors()])

        case "tools/call":
            guard let params = req["params"] as? [String: Any],
                  let name = params["name"] as? String else {
                return encodeJSONRPCError(id: responseID, code: -32602, message: "Missing tool name.")
            }
            let rawArgs = params["arguments"] ?? [:]
            let toolResult = await callTool(name: name, rawArguments: rawArgs)
            return encodeJSONRPCResult(id: responseID, result: toolResult)

        default:
            return encodeJSONRPCError(id: responseID, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func callTool(name: String, rawArguments: Any) async -> [String: Any] {
        if name == "desertant_models" {
            return [
                "content": [["type": "text", "text": buildModelsJSON()]],
                "isError": false,
            ]
        }

        if name == "desertant_llm" {
            return await runLocalLLMTool(rawArguments: rawArguments)
        }

        let jsonArgs: ToolJSONValue
        if let argData = try? JSONSerialization.data(withJSONObject: rawArguments),
           let decoded = try? JSONDecoder().decode(ToolJSONValue.self, from: argData) {
            jsonArgs = decoded
        } else {
            jsonArgs = .object([:])
        }
        let call = ParsedToolCall(id: "mcp_\(UUID().uuidString.prefix(8))", name: name, arguments: jsonArgs)
        let res = await SpecialistToolRegistry.execute(call: call, maxPayloadChars: 64_000, quiet: true)
        return [
            "content": [["type": "text", "text": res.jsonPayload]],
            "isError": res.isError,
        ]
    }

    private func buildModelsJSON() -> String {
        let caps = LLMDeviceCapabilities.current(cacheRoot: CacheLocation.cacheRootOverride)
        let llms: [[String: Any]] = LLMCatalog.all.map { entry in
            let local = LLMCatalog.findLocalEditions(for: entry, extraDir: modelDir)
            let fit = LLMCatalog.fit(for: entry, local: local.preferred, capabilities: caps).label
            return [
                "id": entry.id,
                "name": entry.displayName,
                "role": LLMCatalog.roleLabel(for: entry.id),
                "cached": local.isAnyLocal,
                "fit": fit.rawValue,
                "is_diffusion": entry.isDiffusion,
            ]
        }
        let specialists: [[String: Any]] = Runners.all.values.sorted { $0.id < $1.id }.map { runner in
            [
                "id": runner.id,
                "tool": SpecialistToolRegistry.toolName(for: runner.id),
                "input": runner.inputKind.rawValue,
                "downloaded": runner.isDownloaded(),
            ]
        }
        let payload: [String: Any] = [
            "hardware": LLMMemory.hardwareSummary(),
            "llms": llms,
            "specialists": specialists,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    private func runLocalLLMTool(rawArguments: Any) async -> [String: Any] {
        guard let obj = rawArguments as? [String: Any],
              let prompt = obj["prompt"] as? String, !prompt.isEmpty else {
            return ["content": [["type": "text", "text": #"{"error":"Missing required 'prompt' argument."}"#]], "isError": true]
        }
        let rawModel = (obj["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedModel = (rawModel?.isEmpty == false ? rawModel : nil)
            ?? defaultModel
            ?? LLMCatalog.cachedModels(extraDir: modelDir).first?.entry.id
        guard let modelQuery = requestedModel else {
            return ["content": [["type": "text", "text": encodeErrorJSON("No local LLM cached yet. Pass a model id (for example qwen3.5-4b) or run \(Invocation.name) pull.")]], "isError": true]
        }
        let system = obj["system"] as? String
        let maxTokens = obj["max_tokens"] as? Int

        do {
            let engine: ServeEngine
            let parsedQuery = LLMCatalog.parseModelSpec(modelQuery)
            let resolvedEntry = LLMCatalog.resolve(parsedQuery.query)
            let resolvedID = resolvedEntry?.id ?? parsedQuery.query
            let resolvedEdition = (parsedQuery.edition ?? resolvedEntry?.defaultEdition ?? .silver).edition.rawValue
            let cacheKey = "\(resolvedID):\(resolvedEdition)"
            if let cached = cachedEngine, cached.key == cacheKey {
                engine = cached.engine
            } else {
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
                engine = try ServeEngine(loaded: loaded, context: nil, noSpec: false, backend: backend, modelDir: modelDir)
                cachedEngine = ("\(loaded.modelID):\(loaded.edition.rawValue)", engine)
            }

            var messages: [LLMMessage] = []
            if let system, !system.isEmpty { messages.append(.system(system)) }
            messages.append(.user(prompt))

            let res = try engine.generate(
                messages: messages,
                maxTokens: maxTokens,
                temperature: 0,
                seed: 0,
                extraStops: []
            ) { _ in true }

            let payload: [String: Any] = [
                "model": engine.loaded.modelID,
                "edition": engine.loaded.edition.rawValue,
                "text": ThinkStreamFilter.stripThinkBlocks(res.text),
                "tok_per_sec": (res.metrics.decodeTokPerSec * 100).rounded() / 100,
                "ttft_ms": (res.metrics.ttftMs * 100).rounded() / 100,
            ]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            let text = String(data: data, encoding: .utf8) ?? "{}"
            return ["content": [["type": "text", "text": text]], "isError": false]
        } catch {
            return ["content": [["type": "text", "text": encodeErrorJSON(error.localizedDescription)]], "isError": true]
        }
    }

    private func encodeErrorJSON(_ message: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: ["error": message], options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"error":"Internal error"}"#
        }
        return text
    }

    private func encodeJSONRPCResult(id: Any, result: [String: Any]) -> String {
        let obj: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"jsonrpc":"2.0","id":null,"result":{}}"#
        }
        return text
    }

    private func encodeJSONRPCError(id: Any, code: Int, message: String) -> String {
        let obj: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "error": ["code": code, "message": message],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Internal error"}}"#
        }
        return text
    }
}
