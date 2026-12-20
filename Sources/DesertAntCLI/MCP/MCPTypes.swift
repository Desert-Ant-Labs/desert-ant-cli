import Foundation

// MARK: - Protocol Versions

enum MCPProtocolVersion {
    static let v20250618 = "2025-06-18"
    static let v20250326 = "2025-03-26"
    static let v20241105 = "2024-11-05"

    /// Supported protocol revisions in preference order (newest first).
    static let supported: [String] = [v20250618, v20250326, v20241105]
    static let latest: String = v20250618

    /// Per MCP specification: if the client requests a supported revision, echo it;
    /// otherwise reply with our latest supported revision so the client can decide.
    static func negotiate(clientRequested: String?) -> String {
        if let requested = clientRequested, supported.contains(requested) {
            return requested
        }
        return latest
    }

    static func supportsToolAnnotations(_ version: String) -> Bool {
        version >= v20250326
    }

    static func supportsStructuredContent(_ version: String) -> Bool {
        version >= v20250618
    }

    static func supportsTitles(_ version: String) -> Bool {
        version >= v20250618
    }
}

// MARK: - JSON-RPC 2.0 Primitives

enum JSONRPCErrorCode {
    static let parseError = -32700
    static let invalidRequest = -32600
    static let methodNotFound = -32601
    static let invalidParams = -32602
    static let internalError = -32603
    static let resourceNotFound = -32002
}

enum JSONRPCID: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    case string(String)
    case int(Int64)
    case null

    var description: String {
        switch self {
        case .string(let s): return s
        case .int(let n): return String(n)
        case .null: return "null"
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if (try? c.decode(Bool.self)) != nil {
            throw DecodingError.typeMismatch(
                JSONRPCID.self,
                .init(codingPath: decoder.codingPath, debugDescription: "JSON-RPC id cannot be a boolean.")
            )
        } else if let n = try? c.decode(Int64.self) {
            self = .int(n)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else {
            throw DecodingError.typeMismatch(
                JSONRPCID.self,
                .init(codingPath: decoder.codingPath, debugDescription: "JSON-RPC id must be a string, integer, or null.")
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .int(let n): try c.encode(n)
        case .null: try c.encodeNil()
        }
    }

    var jsonValue: ToolJSONValue {
        switch self {
        case .string(let s): return .string(s)
        case .int(let n): return .rawNumber(String(n))
        case .null: return .null
        }
    }

    static func from(_ value: ToolJSONValue) -> JSONRPCID? {
        switch value {
        case .string(let s):
            return .string(s)
        case .rawNumber(let s):
            guard let n = Int64(s) else { return nil }
            return .int(n)
        case .number(let n):
            guard n.isFinite, n.rounded() == n, abs(n) < 9e15 else { return nil }
            return .int(Int64(n))
        case .null:
            return .null
        default:
            return nil
        }
    }
}

struct MCPProtocolError: Error, Sendable, Equatable {
    let code: Int
    let message: String
    let data: ToolJSONValue?

    init(code: Int, message: String, data: ToolJSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

// MARK: - Logging Levels (RFC 5424 / MCP Spec)

enum MCPLogLevel: String, CaseIterable, Sendable, Comparable {
    case debug
    case info
    case notice
    case warning
    case error
    case critical
    case alert
    case emergency

    private var rank: Int {
        switch self {
        case .debug: return 0
        case .info: return 1
        case .notice: return 2
        case .warning: return 3
        case .error: return 4
        case .critical: return 5
        case .alert: return 6
        case .emergency: return 7
        }
    }

    static func < (lhs: MCPLogLevel, rhs: MCPLogLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

// MARK: - Tool Types

struct MCPToolAnnotations: Equatable, Sendable {
    var title: String?
    var readOnlyHint: Bool?
    var destructiveHint: Bool?
    var idempotentHint: Bool?
    var openWorldHint: Bool?

    init(
        title: String? = nil,
        readOnlyHint: Bool? = nil,
        destructiveHint: Bool? = nil,
        idempotentHint: Bool? = nil,
        openWorldHint: Bool? = nil
    ) {
        self.title = title
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.idempotentHint = idempotentHint
        self.openWorldHint = openWorldHint
    }

    func toJSONValue() -> ToolJSONValue {
        var obj: [String: ToolJSONValue] = [:]
        if let title { obj["title"] = .string(title) }
        if let readOnlyHint { obj["readOnlyHint"] = .bool(readOnlyHint) }
        if let destructiveHint { obj["destructiveHint"] = .bool(destructiveHint) }
        if let idempotentHint { obj["idempotentHint"] = .bool(idempotentHint) }
        if let openWorldHint { obj["openWorldHint"] = .bool(openWorldHint) }
        return .object(obj)
    }
}

struct MCPToolDescriptor: Equatable, Sendable {
    let name: String
    let title: String?
    let description: String
    let inputSchema: ToolJSONValue
    let outputSchema: ToolJSONValue?
    let annotations: MCPToolAnnotations?

    init(
        name: String,
        title: String? = nil,
        description: String,
        inputSchema: ToolJSONValue,
        outputSchema: ToolJSONValue? = nil,
        annotations: MCPToolAnnotations? = nil
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.annotations = annotations
    }

    func toJSONValue(protocolVersion: String) -> ToolJSONValue {
        var obj: [String: ToolJSONValue] = [
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema,
        ]
        if let title, MCPProtocolVersion.supportsTitles(protocolVersion) {
            obj["title"] = .string(title)
        }
        if let outputSchema, MCPProtocolVersion.supportsStructuredContent(protocolVersion) {
            obj["outputSchema"] = outputSchema
        }
        if let annotations, MCPProtocolVersion.supportsToolAnnotations(protocolVersion) {
            let ann = annotations.toJSONValue()
            if case .object(let dict) = ann, !dict.isEmpty {
                obj["annotations"] = ann
            }
        }
        return .object(obj)
    }
}

enum MCPContentBlock: Equatable, Sendable {
    case text(String)
    case image(data: String, mimeType: String)

    func toJSONValue() -> ToolJSONValue {
        switch self {
        case .text(let text):
            return .object([
                "type": .string("text"),
                "text": .string(text),
            ])
        case .image(let data, let mimeType):
            return .object([
                "type": .string("image"),
                "data": .string(data),
                "mimeType": .string(mimeType),
            ])
        }
    }
}

struct MCPToolResult: Equatable, Sendable {
    let content: [MCPContentBlock]
    let structuredContent: ToolJSONValue?
    let isError: Bool

    init(
        content: [MCPContentBlock],
        structuredContent: ToolJSONValue? = nil,
        isError: Bool = false
    ) {
        self.content = content
        self.structuredContent = structuredContent
        self.isError = isError
    }

    static func text(_ text: String, isError: Bool = false) -> MCPToolResult {
        MCPToolResult(content: [.text(text)], structuredContent: nil, isError: isError)
    }

    static func json(_ value: ToolJSONValue, isError: Bool = false) -> MCPToolResult {
        let structured: ToolJSONValue?
        if case .object = value {
            structured = value
        } else {
            structured = nil
        }
        return MCPToolResult(
            content: [.text(value.toCompactJSONString())],
            structuredContent: structured,
            isError: isError
        )
    }

    static func jsonText(_ rawJSON: String, isError: Bool = false) -> MCPToolResult {
        let parsed = ToolJSONValue.fromJSONString(rawJSON)
        let structured: ToolJSONValue?
        if case .object = parsed {
            structured = parsed
        } else {
            structured = nil
        }
        return MCPToolResult(
            content: [.text(rawJSON)],
            structuredContent: structured,
            isError: isError
        )
    }

    static func error(_ message: String) -> MCPToolResult {
        let obj: ToolJSONValue = .object(["error": .string(message)])
        return MCPToolResult(
            content: [.text(obj.toCompactJSONString())],
            structuredContent: obj,
            isError: true
        )
    }

    func toJSONValue(protocolVersion: String) -> ToolJSONValue {
        var obj: [String: ToolJSONValue] = [
            "content": .array(content.map { $0.toJSONValue() }),
            "isError": .bool(isError),
        ]
        if let structuredContent,
           !isError,
           MCPProtocolVersion.supportsStructuredContent(protocolVersion) {
            obj["structuredContent"] = structuredContent
        }
        return .object(obj)
    }
}

// MARK: - Resource Types

struct MCPResourceDescriptor: Equatable, Sendable {
    let uri: String
    let name: String
    let title: String?
    let description: String?
    let mimeType: String?

    init(
        uri: String,
        name: String,
        title: String? = nil,
        description: String? = nil,
        mimeType: String? = nil
    ) {
        self.uri = uri
        self.name = name
        self.title = title
        self.description = description
        self.mimeType = mimeType
    }

    func toJSONValue(protocolVersion: String) -> ToolJSONValue {
        var obj: [String: ToolJSONValue] = [
            "uri": .string(uri),
            "name": .string(name),
        ]
        if let title, MCPProtocolVersion.supportsTitles(protocolVersion) {
            obj["title"] = .string(title)
        }
        if let description { obj["description"] = .string(description) }
        if let mimeType { obj["mimeType"] = .string(mimeType) }
        return .object(obj)
    }
}

struct MCPResourceContents: Equatable, Sendable {
    let uri: String
    let mimeType: String?
    let text: String

    func toJSONValue() -> ToolJSONValue {
        var obj: [String: ToolJSONValue] = [
            "uri": .string(uri),
            "text": .string(text),
        ]
        if let mimeType { obj["mimeType"] = .string(mimeType) }
        return .object(obj)
    }
}

// MARK: - Prompt Types

struct MCPPromptArgument: Equatable, Sendable {
    let name: String
    let description: String?
    let required: Bool

    init(name: String, description: String? = nil, required: Bool = false) {
        self.name = name
        self.description = description
        self.required = required
    }

    func toJSONValue() -> ToolJSONValue {
        var obj: [String: ToolJSONValue] = [
            "name": .string(name),
            "required": .bool(required),
        ]
        if let description { obj["description"] = .string(description) }
        return .object(obj)
    }
}

struct MCPPromptDescriptor: Equatable, Sendable {
    let name: String
    let title: String?
    let description: String?
    let arguments: [MCPPromptArgument]

    init(
        name: String,
        title: String? = nil,
        description: String? = nil,
        arguments: [MCPPromptArgument] = []
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.arguments = arguments
    }

    func toJSONValue(protocolVersion: String) -> ToolJSONValue {
        var obj: [String: ToolJSONValue] = [
            "name": .string(name),
        ]
        if let title, MCPProtocolVersion.supportsTitles(protocolVersion) {
            obj["title"] = .string(title)
        }
        if let description { obj["description"] = .string(description) }
        if !arguments.isEmpty {
            obj["arguments"] = .array(arguments.map { $0.toJSONValue() })
        }
        return .object(obj)
    }
}

struct MCPPromptMessage: Equatable, Sendable {
    let role: String
    let content: MCPContentBlock

    func toJSONValue() -> ToolJSONValue {
        .object([
            "role": .string(role),
            "content": content.toJSONValue(),
        ])
    }
}

struct MCPPromptResult: Equatable, Sendable {
    let description: String?
    let messages: [MCPPromptMessage]

    func toJSONValue() -> ToolJSONValue {
        var obj: [String: ToolJSONValue] = [
            "messages": .array(messages.map { $0.toJSONValue() }),
        ]
        if let description { obj["description"] = .string(description) }
        return .object(obj)
    }
}

// MARK: - ToolJSONValue Convenience Helpers

extension ToolJSONValue {
    static func fromJSONString(_ raw: String) -> ToolJSONValue? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return ToolJSONValue.parsePreservingNumbers(data)
    }

    var objectValue: [String: ToolJSONValue]? {
        if case .object(let dict) = self { return dict }
        return nil
    }

    var arrayValue: [ToolJSONValue]? {
        if case .array(let arr) = self { return arr }
        return nil
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .rawNumber(let s):
            return Int(s)
        case .number(let n):
            guard n.isFinite, n.rounded() == n, abs(n) < 9e15 else { return nil }
            return Int(n)
        default:
            return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .number(let n): return n
        case .rawNumber(let s): return Double(s)
        default: return nil
        }
    }
}
