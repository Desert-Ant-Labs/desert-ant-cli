import Foundation

/// Exposes Desert Ant's local catalog and offline documentation as read-only MCP resources,
/// plus reusable local-first workflow prompts.
struct MCPCatalogResourcesProvider: MCPResourceProvider, MCPPromptProvider {
    static let modelsURI = "desertant://models"
    static let docsPrefix = "desertant://docs/"

    let modelDir: String?

    init(modelDir: String? = nil) {
        self.modelDir = modelDir
    }

    // MARK: - MCPResourceProvider

    func listResources() async -> [MCPResourceDescriptor] {
        var resources: [MCPResourceDescriptor] = [
            MCPResourceDescriptor(
                uri: Self.modelsURI,
                name: "models",
                title: "Local Desert Ant Models & Hardware Fit",
                description: "Live JSON catalog of available local open-weight LLMs, specialist models, download state, and hardware fit.",
                mimeType: "application/json"
            ),
        ]

        for doc in Embedded.docs {
            let title = Docs.title(of: doc.markdown)
            resources.append(
                MCPResourceDescriptor(
                    uri: "\(Self.docsPrefix)\(doc.name)",
                    name: "docs/\(doc.name)",
                    title: title.isEmpty ? "Desert Ant Docs: \(doc.name)" : title,
                    description: "Offline Desert Ant CLI documentation page for '\(doc.name)'.",
                    mimeType: "text/markdown"
                )
            )
        }
        return resources
    }

    func canHandle(uri: String) async -> Bool {
        if uri == Self.modelsURI { return true }
        guard uri.hasPrefix(Self.docsPrefix) else { return false }
        let name = String(uri.dropFirst(Self.docsPrefix.count)).lowercased()
        return Embedded.docs.contains { $0.name == name }
    }

    func readResource(uri: String, context: MCPRequestContext) async throws -> [MCPResourceContents] {
        if uri == Self.modelsURI {
            let json = MCPLLMToolsProvider.buildCatalogValue(modelDir: modelDir).toCompactJSONString()
            return [MCPResourceContents(uri: uri, mimeType: "application/json", text: json)]
        }

        guard uri.hasPrefix(Self.docsPrefix) else {
            throw MCPProtocolError(
                code: JSONRPCErrorCode.resourceNotFound,
                message: "Resource not found: \(uri)",
                data: .object(["uri": .string(uri)])
            )
        }
        let name = String(uri.dropFirst(Self.docsPrefix.count)).lowercased()
        guard let doc = Embedded.docs.first(where: { $0.name == name }) else {
            throw MCPProtocolError(
                code: JSONRPCErrorCode.resourceNotFound,
                message: "Documentation page not found: \(uri)",
                data: .object(["uri": .string(uri)])
            )
        }
        return [MCPResourceContents(uri: uri, mimeType: "text/markdown", text: doc.markdown)]
    }

    // MARK: - MCPPromptProvider

    func listPrompts() async -> [MCPPromptDescriptor] {
        [
            MCPPromptDescriptor(
                name: "redact_before_cloud",
                title: "Redact PII Locally Before Sharing",
                description: "Run desertant_redact locally on sensitive text before sending it to an external service.",
                arguments: [
                    MCPPromptArgument(
                        name: "text",
                        description: "Text that may contain personal or sensitive information.",
                        required: true
                    ),
                ]
            ),
            MCPPromptDescriptor(
                name: "transcribe_and_summarize",
                title: "Transcribe & Summarize Local Media",
                description: "Transcribe a local audio or video file with desertant_voz and summarize the transcript with desertant_gist.",
                arguments: [
                    MCPPromptArgument(
                        name: "path",
                        description: "Path to the local audio or video file.",
                        required: true
                    ),
                ]
            ),
        ]
    }

    func canHandle(promptName: String) async -> Bool {
        promptName == "redact_before_cloud" || promptName == "transcribe_and_summarize"
    }

    func getPrompt(name: String, arguments: [String: String], context: MCPRequestContext) async throws -> MCPPromptResult {
        switch name {
        case "redact_before_cloud":
            guard let text = arguments["text"], !text.isEmpty else {
                throw MCPProtocolError(code: JSONRPCErrorCode.invalidParams, message: "Missing required prompt argument 'text'.")
            }
            return MCPPromptResult(
                description: "Redact PII locally on device before sharing.",
                messages: [
                    MCPPromptMessage(
                        role: "user",
                        content: .text("Call the local `desertant_redact` tool on the text below so PII is scrubbed on device, then return the redacted result and a brief count of hidden spans.\n\n\(text)")
                    ),
                ]
            )
        case "transcribe_and_summarize":
            guard let path = arguments["path"], !path.isEmpty else {
                throw MCPProtocolError(code: JSONRPCErrorCode.invalidParams, message: "Missing required prompt argument 'path'.")
            }
            return MCPPromptResult(
                description: "Transcribe and summarize a local audio or video recording.",
                messages: [
                    MCPPromptMessage(
                        role: "user",
                        content: .text("Transcribe the local media file at `\(path)` using `desertant_voz`, then summarize the transcript using `desertant_gist`.")
                    ),
                ]
            )
        default:
            throw MCPProtocolError(code: JSONRPCErrorCode.invalidParams, message: "Unknown prompt: \(name)")
        }
    }
}
