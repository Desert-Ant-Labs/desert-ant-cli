import Foundation
import LLM

// MARK: - Core MCP Server

/// Actor-isolated Model Context Protocol server supporting JSON-RPC 2.0 over any `MCPTransport`.
///
/// To add new tools, resources, or prompts in the future, implement `MCPToolProvider`,
/// `MCPResourceProvider`, or `MCPPromptProvider` and register it in `MCPRegistry`.
actor MCPServer {
    static let defaultInstructions = """
    Desert Ant runs open-weight language models and specialist models 100% locally on device. \
    Use `desertant_models` (or the `desertant://models` resource) to inspect cached models and hardware fit. \
    Prefer dedicated specialist tools (`desertant_voz`, `desertant_redact`, `desertant_clear`, `desertant_gist`, \
    `desertant_emo`, `desertant_eye`, etc.) over `desertant_llm` when a specialist matches the task.
    """

    let registry: MCPRegistry
    let logger: MCPLogger
    let serverName: String
    let serverVersion: String
    let instructions: String

    private(set) var negotiatedProtocolVersion: String = MCPProtocolVersion.latest
    private(set) var isInitialized: Bool = false

    init(
        registry: MCPRegistry,
        logger: MCPLogger = MCPLogger(),
        serverName: String = "desert-ant",
        serverVersion: String = Version.cli,
        instructions: String = MCPServer.defaultInstructions
    ) {
        self.registry = registry
        self.logger = logger
        self.serverName = serverName
        self.serverVersion = serverVersion
        self.instructions = instructions
    }

    /// Runs the server loop over `transport` until clean EOF.
    func run(transport: any MCPTransport) async throws {
        logger.log(.info, "Starting \(serverName) MCP server v\(serverVersion)")
        while true {
            let incoming: Data?
            do {
                incoming = try await transport.readMessage()
            } catch let error as MCPTransportError {
                logger.log(.error, error.description)
                let errBytes = Data(encodeJSONRPCError(id: .null, code: JSONRPCErrorCode.invalidRequest, message: error.description).utf8)
                try await transport.writeMessage(errBytes)
                continue
            }
            guard let data = incoming else {
                logger.log(.info, "EOF reached; shutting down MCP server")
                return
            }
            if let response = await handleMessage(data) {
                try await transport.writeMessage(response)
            }
        }
    }

    /// Processes a single JSON-RPC 2.0 message or batch and returns raw UTF-8 JSON bytes, or `nil` for notifications.
    func handleMessage(_ data: Data) async -> Data? {
        guard let parsed = ToolJSONValue.parsePreservingNumbers(data) else {
            return Data(encodeJSONRPCError(
                id: .null,
                code: JSONRPCErrorCode.parseError,
                message: "Parse error: invalid JSON."
            ).utf8)
        }

        switch parsed {
        case .object(let dict):
            guard let response = await dispatchSingle(dict) else { return nil }
            return Data(response.toCompactJSONString().utf8)

        case .array(let batch):
            guard !batch.isEmpty else {
                return Data(encodeJSONRPCError(
                    id: .null,
                    code: JSONRPCErrorCode.invalidRequest,
                    message: "Invalid Request: batch array must not be empty."
                ).utf8)
            }
            var responses: [ToolJSONValue] = []
            for element in batch {
                if case .object(let dict) = element {
                    if let resp = await dispatchSingle(dict) {
                        responses.append(resp)
                    }
                } else {
                    responses.append(makeJSONRPCErrorValue(
                        id: .null,
                        code: JSONRPCErrorCode.invalidRequest,
                        message: "Invalid Request: batch item must be a JSON object."
                    ))
                }
            }
            guard !responses.isEmpty else { return nil }
            return Data(ToolJSONValue.array(responses).toCompactJSONString().utf8)

        default:
            return Data(encodeJSONRPCError(
                id: .null,
                code: JSONRPCErrorCode.invalidRequest,
                message: "Invalid Request: expected a JSON-RPC object or batch array."
            ).utf8)
        }
    }

    /// Convenience UTF-8 string wrapper for tests and embedded harnesses.
    func handleLine(_ line: String) async -> String? {
        guard let resp = await handleMessage(Data(line.utf8)) else { return nil }
        return String(data: resp, encoding: .utf8)
    }

    // MARK: - Single Message Dispatch

    private func dispatchSingle(_ req: [String: ToolJSONValue]) async -> ToolJSONValue? {
        // Silently ignore valid JSON-RPC responses sent by a client (e.g. reply to a ping).
        if req["method"] == nil && (req["result"] != nil || req["error"] != nil) {
            return nil
        }

        let rawID = req["id"]
        let parsedID: JSONRPCID?
        if let rawID {
            guard let validID = JSONRPCID.from(rawID) else {
                return makeJSONRPCErrorValue(
                    id: .null,
                    code: JSONRPCErrorCode.invalidRequest,
                    message: "Invalid Request: 'id' must be a string, integer, or null."
                )
            }
            parsedID = validID
        } else {
            parsedID = nil
        }

        guard req["jsonrpc"]?.stringValue == "2.0" else {
            return makeJSONRPCErrorValue(
                id: parsedID ?? .null,
                code: JSONRPCErrorCode.invalidRequest,
                message: "Invalid Request: 'jsonrpc' must be \"2.0\"."
            )
        }

        guard let method = req["method"]?.stringValue, !method.isEmpty else {
            return makeJSONRPCErrorValue(
                id: parsedID ?? .null,
                code: JSONRPCErrorCode.invalidRequest,
                message: "Invalid Request: missing string 'method'."
            )
        }

        // JSON-RPC notifications have no `id` and must never receive a response.
        if parsedID == nil {
            handleNotification(method: method, params: req["params"])
            return nil
        }
        let requestID = parsedID!

        if method.hasPrefix("notifications/") {
            return makeJSONRPCErrorValue(
                id: requestID,
                code: JSONRPCErrorCode.invalidRequest,
                message: "Invalid Request: notification '\(method)' must not include an 'id'."
            )
        }

        let params = req["params"] ?? .object([:])
        let context = MCPRequestContext(
            requestID: requestID,
            protocolVersion: negotiatedProtocolVersion,
            logger: logger
        )

        do {
            let result = try await dispatchMethod(method, params: params, context: context)
            return makeJSONRPCResultValue(id: requestID, result: result)
        } catch let protoErr as MCPProtocolError {
            return makeJSONRPCErrorValue(id: requestID, code: protoErr.code, message: protoErr.message, data: protoErr.data)
        } catch {
            logger.log(.error, "Unhandled error in method '\(method)': \(error)")
            return makeJSONRPCErrorValue(
                id: requestID,
                code: JSONRPCErrorCode.internalError,
                message: "Internal error: \(error.localizedDescription)"
            )
        }
    }

    private func handleNotification(method: String, params: ToolJSONValue?) {
        switch method {
        case "notifications/initialized", "initialized":
            isInitialized = true
            logger.log(.info, "Client initialized (protocol=\(negotiatedProtocolVersion))")
        case "notifications/cancelled":
            let cancelledID = params?.objectValue?["requestId"]?.toCompactJSONString() ?? "unknown"
            logger.log(.debug, "Received cancellation notice for request \(cancelledID)")
        default:
            logger.log(.debug, "Ignored notification '\(method)'")
        }
    }

    private func dispatchMethod(_ method: String, params: ToolJSONValue, context: MCPRequestContext) async throws -> ToolJSONValue {
        switch method {
        case "initialize":
            return handleInitialize(params: params)

        case "ping":
            return .object([:])

        case "logging/setLevel":
            guard let levelName = params.objectValue?["level"]?.stringValue,
                  let level = MCPLogLevel(rawValue: levelName.lowercased()) else {
                throw MCPProtocolError(
                    code: JSONRPCErrorCode.invalidParams,
                    message: "Invalid or missing log level. Valid levels: \(MCPLogLevel.allCases.map(\.rawValue).joined(separator: ", "))."
                )
            }
            logger.setLevel(level)
            return .object([:])

        case "tools/list":
            let tools = await registry.listTools()
            return .object([
                "tools": .array(tools.map { $0.toJSONValue(protocolVersion: negotiatedProtocolVersion) }),
            ])

        case "tools/call":
            guard let obj = params.objectValue,
                  let name = obj["name"]?.stringValue, !name.isEmpty else {
                throw MCPProtocolError(code: JSONRPCErrorCode.invalidParams, message: "Missing required tool 'name'.")
            }
            let args = obj["arguments"] ?? .object([:])
            guard case .object = args else {
                throw MCPProtocolError(code: JSONRPCErrorCode.invalidParams, message: "Tool 'arguments' must be a JSON object.")
            }
            let result = try await registry.callTool(name: name, arguments: args, context: context)
            return result.toJSONValue(protocolVersion: negotiatedProtocolVersion)

        case "resources/list":
            let resources = await registry.listResources()
            return .object([
                "resources": .array(resources.map { $0.toJSONValue(protocolVersion: negotiatedProtocolVersion) }),
            ])

        case "resources/templates/list":
            return .object(["resourceTemplates": .array([])])

        case "resources/read":
            guard let obj = params.objectValue,
                  let uri = obj["uri"]?.stringValue, !uri.isEmpty else {
                throw MCPProtocolError(code: JSONRPCErrorCode.invalidParams, message: "Missing required resource 'uri'.")
            }
            let contents = try await registry.readResource(uri: uri, context: context)
            return .object([
                "contents": .array(contents.map { $0.toJSONValue() }),
            ])

        case "prompts/list":
            let prompts = await registry.listPrompts()
            return .object([
                "prompts": .array(prompts.map { $0.toJSONValue(protocolVersion: negotiatedProtocolVersion) }),
            ])

        case "prompts/get":
            guard let obj = params.objectValue,
                  let name = obj["name"]?.stringValue, !name.isEmpty else {
                throw MCPProtocolError(code: JSONRPCErrorCode.invalidParams, message: "Missing required prompt 'name'.")
            }
            var stringArgs: [String: String] = [:]
            if let rawArgs = obj["arguments"]?.objectValue {
                for (k, v) in rawArgs {
                    if let s = v.stringValue {
                        stringArgs[k] = s
                    } else {
                        stringArgs[k] = v.toCompactJSONString()
                    }
                }
            }
            let result = try await registry.getPrompt(name: name, arguments: stringArgs, context: context)
            return result.toJSONValue()

        default:
            throw MCPProtocolError(code: JSONRPCErrorCode.methodNotFound, message: "Method not found: \(method)")
        }
    }

    private func handleInitialize(params: ToolJSONValue) -> ToolJSONValue {
        let clientRequested = params.objectValue?["protocolVersion"]?.stringValue
        let version = MCPProtocolVersion.negotiate(clientRequested: clientRequested)
        negotiatedProtocolVersion = version

        var capabilities: [String: ToolJSONValue] = [
            "logging": .object([:]),
        ]
        if registry.hasTools {
            capabilities["tools"] = .object(["listChanged": .bool(false)])
        }
        if registry.hasResources {
            capabilities["resources"] = .object([
                "subscribe": .bool(false),
                "listChanged": .bool(false),
            ])
        }
        if registry.hasPrompts {
            capabilities["prompts"] = .object(["listChanged": .bool(false)])
        }

        var serverInfo: [String: ToolJSONValue] = [
            "name": .string(serverName),
            "version": .string(serverVersion),
        ]
        if MCPProtocolVersion.supportsTitles(version) {
            serverInfo["title"] = .string("Desert Ant Local AI")
        }

        var result: [String: ToolJSONValue] = [
            "protocolVersion": .string(version),
            "capabilities": .object(capabilities),
            "serverInfo": .object(serverInfo),
        ]
        if !instructions.isEmpty {
            result["instructions"] = .string(instructions)
        }
        return .object(result)
    }

    // MARK: - JSON-RPC Encoding Helpers

    private func makeJSONRPCResultValue(id: JSONRPCID, result: ToolJSONValue) -> ToolJSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id.jsonValue,
            "result": result,
        ])
    }

    private func makeJSONRPCErrorValue(
        id: JSONRPCID,
        code: Int,
        message: String,
        data: ToolJSONValue? = nil
    ) -> ToolJSONValue {
        var errObj: [String: ToolJSONValue] = [
            "code": .rawNumber(String(code)),
            "message": .string(message),
        ]
        if let data {
            errObj["data"] = data
        }
        return .object([
            "jsonrpc": .string("2.0"),
            "id": id.jsonValue,
            "error": .object(errObj),
        ])
    }

    private func encodeJSONRPCError(id: JSONRPCID, code: Int, message: String) -> String {
        makeJSONRPCErrorValue(id: id, code: code, message: message).toCompactJSONString()
    }
}

// MARK: - Default Server Factory & Backwards-Compatible Facade

struct MCPServerConfiguration: Sendable {
    var defaultModel: String? = nil
    var modelDir: String? = nil
    var backend: LLMBackendPreference = .auto
    var includeTools: [String] = []
    var excludeTools: [String] = []
    var includeLLMTool: Bool = true
    var allowDownload: Bool = true
    var workspace: WorkspaceScope? = nil
    var readOnly: Bool = false
    var logLevel: MCPLogLevel = .warning

    func makeServer(logger: MCPLogger? = nil) -> MCPServer {
        let specialistProvider = MCPSpecialistToolsProvider(
            workspace: workspace,
            uploadsDir: workspace?.rootURL,
            readOnly: readOnly,
            allowDownload: allowDownload
        )
        let llmProvider = MCPLLMToolsProvider(
            defaultModel: defaultModel,
            modelDir: modelDir,
            backend: backend,
            includeLLMTool: true,
            allowDownload: allowDownload
        )
        let canvasProvider = MCPCanvasToolsProvider(
            workspace: workspace,
            readOnly: readOnly
        )
        let catalogProvider = MCPCatalogResourcesProvider(modelDir: modelDir)
        var effectiveExclude = excludeTools
        if !includeLLMTool {
            effectiveExclude.append(MCPLLMToolsProvider.llmToolName)
        }
        let filter = MCPToolFilter(
            include: includeTools.isEmpty ? nil : includeTools,
            exclude: effectiveExclude
        )
        let registry = MCPRegistry(
            toolProviders: [specialistProvider, llmProvider, canvasProvider],
            resourceProviders: [catalogProvider],
            promptProviders: [catalogProvider],
            toolFilter: filter
        )
        return MCPServer(
            registry: registry,
            logger: logger ?? MCPLogger(minLevel: logLevel)
        )
    }
}

/// Facade over `MCPServer` for direct line-based callers and existing tests.
final class MCPProtocolHandler: Sendable {
    static let protocolVersion = MCPProtocolVersion.latest

    let server: MCPServer

    init(
        defaultModel: String? = nil,
        modelDir: String? = nil,
        backend: LLMBackendPreference = .auto
    ) {
        let config = MCPServerConfiguration(
            defaultModel: defaultModel,
            modelDir: modelDir,
            backend: backend
        )
        self.server = config.makeServer()
    }

    init(server: MCPServer) {
        self.server = server
    }

    func handle(line: String) async -> String? {
        await server.handleLine(line)
    }
}
