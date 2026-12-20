import Foundation

/// Exposes all registered Desert Ant specialist models as local MCP tools.
struct MCPSpecialistToolsProvider: MCPToolProvider {
    /// Specialists that always write a file beside the input even when no output option is passed.
    static let alwaysWritingSpecialists: Set<String> = ["clear"]

    /// Per-specialist options that trigger writing files to disk.
    static let writeOptionsBySpecialist: [String: Set<String>] = [
        "clear": ["output", "force"],
        "clips": ["output-dir", "captions", "force"],
        "eye": ["output-dir", "crop", "thumbnail", "force"],
        "voz": ["output", "srt", "vtt", "txt", "force"],
        "who": ["output", "force"],
    ]

    let workspace: WorkspaceScope?
    let uploadsDir: URL?
    let readOnly: Bool
    let allowDownload: Bool
    let maxPayloadChars: Int

    /// True when explicit `--read-only` is set or a workspace is mounted without `--writable`.
    var effectiveReadOnly: Bool {
        readOnly || (workspace != nil && !(workspace?.writable ?? false))
    }

    init(
        workspace: WorkspaceScope? = nil,
        uploadsDir: URL? = nil,
        readOnly: Bool = false,
        allowDownload: Bool = true,
        maxPayloadChars: Int = 64_000
    ) {
        self.workspace = workspace
        self.uploadsDir = uploadsDir
        self.readOnly = readOnly
        self.allowDownload = allowDownload
        self.maxPayloadChars = maxPayloadChars
    }

    private static func writeOptions(for specialistID: String) -> Set<String> {
        writeOptionsBySpecialist[specialistID] ?? SpecialistToolRegistry.writePathKeys
    }

    private static func canWriteFiles(specialistID: String, runner: any ModelRunner) -> Bool {
        if alwaysWritingSpecialists.contains(specialistID) {
            return true
        }
        let writeOpts = writeOptions(for: specialistID)
        return runner.options.contains { writeOpts.contains($0.name.lowercased()) }
    }

    func listTools() async -> [MCPToolDescriptor] {
        let sortedRunners = Runners.all.values.sorted { $0.id < $1.id }
        let enforceReadOnly = effectiveReadOnly
        return sortedRunners.compactMap { runner in
            if enforceReadOnly && Self.alwaysWritingSpecialists.contains(runner.id) {
                return nil
            }

            let meta = Manifest.shared.model(runner.id)
            let displayName = meta?.name ?? runner.id
            let summary = meta?.summary ?? "Run Desert Ant \(runner.id) on device."
            let inputKey = runner.inputKind == .text ? "text" : "path"
            let inputDesc = runner.inputKind == .text
                ? "Input text to process."
                : "Absolute or relative path to a local \(runner.inputKind.noun) file."

            var props: [String: ToolJSONValue] = [
                inputKey: .object([
                    "type": .string("string"),
                    "description": .string(inputDesc),
                ]),
            ]

            let writeOpts = Self.writeOptions(for: runner.id)
            for opt in runner.options {
                let lower = opt.name.lowercased()
                if enforceReadOnly && writeOpts.contains(lower) {
                    continue
                }
                props[opt.name] = .object([
                    "type": .array([.string("string"), .string("number"), .string("boolean")]),
                    "description": .string(opt.help),
                ])
            }

            let schema: ToolJSONValue = .object([
                "type": .string("object"),
                "properties": .object(props),
                "required": .array([.string(inputKey)]),
                "additionalProperties": .bool(false),
            ])

            let isToolReadOnly = enforceReadOnly || !Self.canWriteFiles(specialistID: runner.id, runner: runner)
            let annotations = MCPToolAnnotations(
                title: "Desert Ant \(displayName)",
                readOnlyHint: isToolReadOnly,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )

            var description = "\(summary) Runs 100% locally on device."
            if enforceReadOnly && runner.id == "clips" {
                description += " Running in read-only mode (select-only timestamps; no clip files written)."
            }

            return MCPToolDescriptor(
                name: SpecialistToolRegistry.toolName(for: runner.id),
                title: "Desert Ant \(displayName)",
                description: description,
                inputSchema: schema,
                annotations: annotations
            )
        }
    }

    func canHandle(toolName: String) async -> Bool {
        guard toolName.lowercased().hasPrefix(SpecialistToolRegistry.toolPrefix) else {
            return false
        }
        guard let id = SpecialistToolRegistry.resolveSpecialistID(from: toolName) else {
            return false
        }
        if effectiveReadOnly && Self.alwaysWritingSpecialists.contains(id) {
            return false
        }
        return true
    }

    func callTool(name: String, arguments: ToolJSONValue, context: MCPRequestContext) async throws -> MCPToolResult {
        guard let specialistID = SpecialistToolRegistry.resolveSpecialistID(from: name) else {
            throw MCPProtocolError(code: JSONRPCErrorCode.invalidParams, message: "Unknown specialist tool: \(name)")
        }

        var effectiveArgs = arguments
        if effectiveReadOnly {
            if Self.alwaysWritingSpecialists.contains(specialistID) {
                return .error("Tool '\(name)' writes output files and is disabled in read-only mode.")
            }
            let writeOpts = Self.writeOptions(for: specialistID)
            if var obj = arguments.objectValue {
                for (key, value) in obj where writeOpts.contains(key.lowercased()) {
                    if Self.isEnabledOptionValue(value) {
                        return .error("Option '\(key)' writes files and is disabled in read-only mode.")
                    }
                }
                if specialistID == "clips" {
                    if let explicitSelectOnly = obj["select-only"], !Self.isTruthyBoolean(explicitSelectOnly) {
                        return .error("Cutting clip files is disabled in read-only mode; omit 'select-only' or set it to true.")
                    }
                    obj["select-only"] = .bool(true)
                    effectiveArgs = .object(obj)
                }
            }
        }

        let call = ParsedToolCall(
            id: "mcp_\(context.requestID.description)",
            name: name,
            arguments: effectiveArgs
        )

        context.logger.log(.debug, "Executing specialist tool \(name) (id=\(specialistID))")
        let result: ToolExecutionResult
        if let workspace {
            let uploads = uploadsDir ?? workspace.rootURL
            result = await SpecialistToolRegistry.executeScoped(
                call: call,
                workspace: workspace,
                uploadsDir: uploads,
                maxPayloadChars: maxPayloadChars,
                quiet: true,
                allowDownload: allowDownload
            )
        } else {
            result = await SpecialistToolRegistry.execute(
                call: call,
                maxPayloadChars: maxPayloadChars,
                quiet: true,
                allowDownload: allowDownload
            )
        }
        context.logger.log(
            result.isError ? .warning : .info,
            "Tool \(name) finished in \(Int(result.elapsedMs.rounded()))ms (error=\(result.isError))"
        )
        return .jsonText(result.jsonPayload, isError: result.isError)
    }

    private static func isEnabledOptionValue(_ value: ToolJSONValue) -> Bool {
        switch value {
        case .bool(let b):
            return b
        case .string(let s):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !trimmed.isEmpty && trimmed != "false" && trimmed != "off" && trimmed != "0"
        case .null:
            return false
        default:
            return true
        }
    }

    private static func isTruthyBoolean(_ value: ToolJSONValue) -> Bool {
        switch value {
        case .bool(let b): return b
        case .string(let s): return s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
        default: return false
        }
    }
}
