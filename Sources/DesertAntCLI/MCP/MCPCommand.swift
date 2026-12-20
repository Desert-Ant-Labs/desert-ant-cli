import ArgumentParser
import Foundation
import LLM

struct MCPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Start a local Model Context Protocol (MCP) server over stdio for coding agents.",
        discussion: """
        Exposes Desert Ant specialist models (`desertant_voz`, `desertant_redact`, `desertant_clear`, \
        `desertant_gist`, and the rest), local model discovery (`desertant_models`), local LLM inference \
        (`desertant_llm`), offline documentation resources (`desertant://docs/<page>`), and workflow prompts \
        over newline-delimited JSON-RPC 2.0 on stdio.

        All diagnostic logs are routed to stderr so stdout stays strictly JSON-RPC.

        Examples:
          desertant mcp
          desertant mcp --tools voz,redact,gist --no-llm
          desertant mcp --workspace ~/Documents/media --read-only --no-download
        """
    )

    @Option(name: .long, help: "Default language model id for the desertant_llm tool.")
    var model: String?

    @Option(name: .customLong("model-dir"), help: "Directory to search for local .antk files.")
    var modelDir: String?

    @Option(name: .long, help: "Compute backend for local LLMs: auto (default), gpu, metal, cuda, vulkan, or cpu.")
    var backend: LLMBackendPreference = .auto

    @Option(name: .long, help: "Comma-separated allowlist of tools or short model ids (for example voz,redact,models).")
    var tools: String?

    @Option(name: .customLong("exclude-tools"), help: "Comma-separated denylist of tools or short model ids to hide.")
    var excludeTools: String?

    @Flag(name: .customLong("no-llm"), help: "Hide the desertant_llm tool and expose only specialist tools and desertant_models.")
    var noLLM = false

    @Flag(name: .customLong("no-download"), help: "Refuse on-demand model downloads during MCP tool calls; require models to be pulled first.")
    var noDownload = false

    @Option(name: .long, help: "Optional working folder that confines file-taking specialist tools.")
    var workspace: String?

    @Flag(name: .long, help: "Allow specialist write options (`output`, `output-dir`) inside --workspace.")
    var writable = false

    @Flag(name: .customLong("read-only"), help: "Disable specialist file-writing options (`output`, `output-dir`).")
    var readOnly = false

    @Flag(name: .long, help: "Write verbose MCP request and tool timing logs to stderr.")
    var verbose = false

    @OptionGroup var global: GlobalOptions

    func makeConfiguration() throws -> MCPServerConfiguration {
        let resolvedWorkspace: WorkspaceScope?
        if let workspace {
            resolvedWorkspace = try WorkspaceScope(
                directory: workspace,
                writable: writable && !readOnly,
                createIfMissing: false
            )
        } else {
            resolvedWorkspace = nil
        }

        return MCPServerConfiguration(
            defaultModel: model,
            modelDir: modelDir,
            backend: backend,
            includeTools: MCPToolFilter.parseCSV(tools),
            excludeTools: MCPToolFilter.parseCSV(excludeTools),
            includeLLMTool: !noLLM,
            allowDownload: !noDownload,
            workspace: resolvedWorkspace,
            readOnly: readOnly,
            logLevel: verbose ? .debug : .warning
        )
    }

    func run() async throws {
        let config = try makeConfiguration()
        let server = config.makeServer()
        try await server.registry.validate()

        // Isolate stdout onto a private fd and redirect process fd 1 to stderr before entering
        // the protocol loop so stray logs from kernels or runtimes never corrupt JSON-RPC frames.
        let transport = MCPStdioTransport.makeIsolated()
        try await server.run(transport: transport)
    }
}
