import Foundation

// MARK: - Request Context

struct MCPRequestContext: Sendable {
    let requestID: JSONRPCID
    let protocolVersion: String
    let logger: MCPLogger
}

// MARK: - Provider Protocols

/// Implement this protocol and register it in `MCPRegistry` to add a family of tools
/// without changing the MCP server or transport layer.
protocol MCPToolProvider: Sendable {
    func listTools() async -> [MCPToolDescriptor]
    func canHandle(toolName: String) async -> Bool
    func callTool(name: String, arguments: ToolJSONValue, context: MCPRequestContext) async throws -> MCPToolResult
}

/// Implement this protocol and register it in `MCPRegistry` to expose read-only MCP resources.
protocol MCPResourceProvider: Sendable {
    func listResources() async -> [MCPResourceDescriptor]
    func canHandle(uri: String) async -> Bool
    func readResource(uri: String, context: MCPRequestContext) async throws -> [MCPResourceContents]
}

/// Implement this protocol and register it in `MCPRegistry` to expose reusable MCP prompts.
protocol MCPPromptProvider: Sendable {
    func listPrompts() async -> [MCPPromptDescriptor]
    func canHandle(promptName: String) async -> Bool
    func getPrompt(name: String, arguments: [String: String], context: MCPRequestContext) async throws -> MCPPromptResult
}

// MARK: - Lightweight Closure-Based Tool Provider

/// Convenience provider for registering one-off or test tools without defining a dedicated type.
struct MCPStaticToolProvider: MCPToolProvider {
    struct Entry: Sendable {
        let descriptor: MCPToolDescriptor
        let handler: @Sendable (ToolJSONValue, MCPRequestContext) async throws -> MCPToolResult
    }

    private let entries: [Entry]
    private let index: [String: Entry]

    init(_ entries: [Entry]) {
        self.entries = entries
        var map: [String: Entry] = [:]
        for entry in entries {
            map[entry.descriptor.name] = entry
        }
        self.index = map
    }

    func listTools() async -> [MCPToolDescriptor] {
        entries.map(\.descriptor)
    }

    func canHandle(toolName: String) async -> Bool {
        index[toolName] != nil
    }

    func callTool(name: String, arguments: ToolJSONValue, context: MCPRequestContext) async throws -> MCPToolResult {
        guard let entry = index[name] else {
            throw MCPProtocolError(code: JSONRPCErrorCode.invalidParams, message: "Unknown tool: \(name)")
        }
        return try await entry.handler(arguments, context)
    }
}

// MARK: - Tool Filtering

struct MCPToolFilter: Sendable, Equatable {
    /// When non-nil, only tools whose canonical or short name is in this set are exposed.
    let include: Set<String>?
    /// Tools whose canonical or short name is in this set are hidden and blocked.
    let exclude: Set<String>

    static let allowAll = MCPToolFilter(include: nil, exclude: [])

    init(include: [String]? = nil, exclude: [String] = []) {
        if let include, !include.isEmpty {
            self.include = Set(include.map(Self.normalize))
        } else {
            self.include = nil
        }
        self.exclude = Set(exclude.map(Self.normalize))
    }

    static func parseCSV(_ raw: String?) -> [String] {
        guard let raw else { return [] }
        return raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func shortAlias(for toolName: String) -> String {
        let lower = toolName.lowercased()
        let prefix = SpecialistToolRegistry.toolPrefix
        if lower.hasPrefix(prefix) {
            return String(lower.dropFirst(prefix.count))
        }
        return lower
    }

    func allows(toolName: String) -> Bool {
        let canonical = toolName.lowercased()
        let short = Self.shortAlias(for: canonical)
        if exclude.contains(canonical) || exclude.contains(short) {
            return false
        }
        if let include {
            return include.contains(canonical) || include.contains(short)
        }
        return true
    }

    /// Validates that every explicitly requested include/exclude token matches at least one registered tool.
    func validate(against availableToolNames: [String]) throws {
        let canonical = Set(availableToolNames.map { $0.lowercased() })
        let aliases = Set(availableToolNames.map(Self.shortAlias(for:)))
        let known = canonical.union(aliases)

        var unknown: [String] = []
        if let include {
            for token in include.sorted() where !known.contains(token) {
                unknown.append(token)
            }
        }
        for token in exclude.sorted() where !known.contains(token) {
            unknown.append(token)
        }
        if !unknown.isEmpty {
            let names = availableToolNames.sorted().joined(separator: ", ")
            throw RunError("Unknown MCP tool filter(s): \(unknown.joined(separator: ", ")). Available tools: \(names).")
        }
    }
}

// MARK: - Composable Registry

/// Composes any number of tool, resource, and prompt providers behind one routing layer.
final class MCPRegistry: Sendable {
    let toolProviders: [any MCPToolProvider]
    let resourceProviders: [any MCPResourceProvider]
    let promptProviders: [any MCPPromptProvider]
    let toolFilter: MCPToolFilter

    init(
        toolProviders: [any MCPToolProvider] = [],
        resourceProviders: [any MCPResourceProvider] = [],
        promptProviders: [any MCPPromptProvider] = [],
        toolFilter: MCPToolFilter = .allowAll
    ) {
        self.toolProviders = toolProviders
        self.resourceProviders = resourceProviders
        self.promptProviders = promptProviders
        self.toolFilter = toolFilter
    }

    var hasTools: Bool { !toolProviders.isEmpty }
    var hasResources: Bool { !resourceProviders.isEmpty }
    var hasPrompts: Bool { !promptProviders.isEmpty }

    func listTools() async -> [MCPToolDescriptor] {
        var result: [MCPToolDescriptor] = []
        var seen: Set<String> = []
        for provider in toolProviders {
            for tool in await provider.listTools() {
                guard toolFilter.allows(toolName: tool.name) else { continue }
                guard seen.insert(tool.name).inserted else { continue }
                result.append(tool)
            }
        }
        return result
    }

    func callTool(name: String, arguments: ToolJSONValue, context: MCPRequestContext) async throws -> MCPToolResult {
        guard toolFilter.allows(toolName: name) else {
            throw MCPProtocolError(
                code: JSONRPCErrorCode.invalidParams,
                message: "Tool '\(name)' is disabled by server configuration."
            )
        }
        for provider in toolProviders {
            if await provider.canHandle(toolName: name) {
                return try await provider.callTool(name: name, arguments: arguments, context: context)
            }
        }
        throw MCPProtocolError(
            code: JSONRPCErrorCode.invalidParams,
            message: "Unknown tool: \(name)"
        )
    }

    func listResources() async -> [MCPResourceDescriptor] {
        var result: [MCPResourceDescriptor] = []
        var seen: Set<String> = []
        for provider in resourceProviders {
            for resource in await provider.listResources() {
                guard seen.insert(resource.uri).inserted else { continue }
                result.append(resource)
            }
        }
        return result
    }

    func readResource(uri: String, context: MCPRequestContext) async throws -> [MCPResourceContents] {
        for provider in resourceProviders {
            if await provider.canHandle(uri: uri) {
                return try await provider.readResource(uri: uri, context: context)
            }
        }
        throw MCPProtocolError(
            code: JSONRPCErrorCode.resourceNotFound,
            message: "Resource not found: \(uri)",
            data: .object(["uri": .string(uri)])
        )
    }

    func listPrompts() async -> [MCPPromptDescriptor] {
        var result: [MCPPromptDescriptor] = []
        var seen: Set<String> = []
        for provider in promptProviders {
            for prompt in await provider.listPrompts() {
                guard seen.insert(prompt.name).inserted else { continue }
                result.append(prompt)
            }
        }
        return result
    }

    func getPrompt(name: String, arguments: [String: String], context: MCPRequestContext) async throws -> MCPPromptResult {
        for provider in promptProviders {
            if await provider.canHandle(promptName: name) {
                return try await provider.getPrompt(name: name, arguments: arguments, context: context)
            }
        }
        throw MCPProtocolError(
            code: JSONRPCErrorCode.invalidParams,
            message: "Unknown prompt: \(name)"
        )
    }

    /// Validates provider uniqueness and CLI tool filters at startup.
    func validate() async throws {
        var allToolNames: [String] = []
        var seenTools: Set<String> = []
        for provider in toolProviders {
            for tool in await provider.listTools() {
                if !seenTools.insert(tool.name).inserted {
                    throw RunError("Duplicate MCP tool registered: \(tool.name)")
                }
                allToolNames.append(tool.name)
            }
        }
        try toolFilter.validate(against: allToolNames)

        var seenResources: Set<String> = []
        for provider in resourceProviders {
            for resource in await provider.listResources() {
                if !seenResources.insert(resource.uri).inserted {
                    throw RunError("Duplicate MCP resource registered: \(resource.uri)")
                }
            }
        }

        var seenPrompts: Set<String> = []
        for provider in promptProviders {
            for prompt in await provider.listPrompts() {
                if !seenPrompts.insert(prompt.name).inserted {
                    throw RunError("Duplicate MCP prompt registered: \(prompt.name)")
                }
            }
        }
    }
}
