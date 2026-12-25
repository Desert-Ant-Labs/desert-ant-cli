import Foundation

/// Manifest file (`extension.json`) for an external JSON-over-stdio document extension.
/// Accepts both `protocolVersion` (schema v1) and `schemaVersion`, and both `description` and `summary`.
public struct DocumentExtensionManifest: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public var schemaVersion: Int { protocolVersion }
    public let id: String
    public let name: String
    public let version: String
    public let summary: String?
    public let extensions: [String]
    public let capabilities: DocumentCapabilities
    public let priority: Int?
    public let command: [String]
    public let timeoutSeconds: Double?

    public init(
        schemaVersion: Int = 1,
        id: String,
        name: String,
        version: String,
        summary: String? = nil,
        extensions: [String],
        capabilities: DocumentCapabilities,
        priority: Int? = nil,
        command: [String],
        timeoutSeconds: Double? = nil
    ) {
        self.protocolVersion = schemaVersion
        self.id = id
        self.name = name
        self.version = version
        self.summary = summary
        self.extensions = extensions
        self.capabilities = capabilities
        self.priority = priority
        self.command = command
        self.timeoutSeconds = timeoutSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case protocolVersion, schemaVersion, id, name, version, summary, description
        case extensions, capabilities, priority, command, timeoutSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let pv = try c.decodeIfPresent(Int.self, forKey: .protocolVersion)
            ?? c.decodeIfPresent(Int.self, forKey: .schemaVersion)
        guard let versionNum = pv else {
            throw DecodingError.keyNotFound(
                CodingKeys.protocolVersion,
                .init(codingPath: decoder.codingPath, debugDescription: "Manifest requires 'protocolVersion' (or 'schemaVersion').")
            )
        }
        self.protocolVersion = versionNum
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.version = try c.decode(String.self, forKey: .version)
        self.summary = try c.decodeIfPresent(String.self, forKey: .description)
            ?? c.decodeIfPresent(String.self, forKey: .summary)
        self.extensions = try c.decode([String].self, forKey: .extensions)
        self.capabilities = try c.decode(DocumentCapabilities.self, forKey: .capabilities)
        self.priority = try c.decodeIfPresent(Int.self, forKey: .priority)
        self.command = try c.decode([String].self, forKey: .command)
        self.timeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .timeoutSeconds)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(protocolVersion, forKey: .protocolVersion)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(version, forKey: .version)
        try c.encodeIfPresent(summary, forKey: .description)
        try c.encode(extensions, forKey: .extensions)
        try c.encode(capabilities, forKey: .capabilities)
        try c.encodeIfPresent(priority, forKey: .priority)
        try c.encode(command, forKey: .command)
        try c.encodeIfPresent(timeoutSeconds, forKey: .timeoutSeconds)
    }
}
