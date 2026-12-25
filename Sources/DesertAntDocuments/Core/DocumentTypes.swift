import Foundation

/// Capabilities a document extension can declare and implement.
public struct DocumentCapabilities: OptionSet, Hashable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let read     = DocumentCapabilities(rawValue: 1 << 0)
    public static let outline  = DocumentCapabilities(rawValue: 1 << 1)
    public static let search   = DocumentCapabilities(rawValue: 1 << 2)
    public static let edit     = DocumentCapabilities(rawValue: 1 << 3)
    public static let create   = DocumentCapabilities(rawValue: 1 << 4)
    public static let validate = DocumentCapabilities(rawValue: 1 << 5)
    public static let diff     = DocumentCapabilities(rawValue: 1 << 6)
    public static let render   = DocumentCapabilities(rawValue: 1 << 7)

    public static let allStandard: DocumentCapabilities = [.read, .outline, .search, .edit, .create, .validate, .diff]

    public var names: [String] {
        var out: [String] = []
        if contains(.read) { out.append("read") }
        if contains(.outline) { out.append("outline") }
        if contains(.search) { out.append("search") }
        if contains(.edit) { out.append("edit") }
        if contains(.create) { out.append("create") }
        if contains(.validate) { out.append("validate") }
        if contains(.diff) { out.append("diff") }
        if contains(.render) { out.append("render") }
        return out
    }

    public init(names: [String]) {
        var mask: DocumentCapabilities = []
        for raw in names {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "read": mask.insert(.read)
            case "outline": mask.insert(.outline)
            case "search": mask.insert(.search)
            case "edit": mask.insert(.edit)
            case "create": mask.insert(.create)
            case "validate": mask.insert(.validate)
            case "diff": mask.insert(.diff)
            case "render": mask.insert(.render)
            default: break
            }
        }
        self = mask
    }
}

extension DocumentCapabilities: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let names = try container.decode([String].self)
        self.init(names: names)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(names)
    }
}

/// Origin of a registered document extension.
public enum DocumentExtensionSource: Codable, Equatable, Sendable {
    case builtIn
    case userGlobal(manifestPath: String)
    case workspaceLocal(manifestPath: String)

    public var label: String {
        switch self {
        case .builtIn: return "built-in"
        case .userGlobal: return "user"
        case .workspaceLocal: return "workspace"
        }
    }

    public var manifestPath: String? {
        switch self {
        case .builtIn: return nil
        case .userGlobal(let p), .workspaceLocal(let p): return p
        }
    }
}

/// Metadata describing a registered extension.
public struct DocumentExtensionDescriptor: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let version: String
    public let summary: String
    /// Lowercase file extensions without leading dot (for example `["xlsx", "xlsm"]`).
    public let extensions: [String]
    public let capabilities: DocumentCapabilities
    public let priority: Int
    public let source: DocumentExtensionSource

    public init(
        id: String,
        name: String,
        version: String,
        summary: String,
        extensions: [String],
        capabilities: DocumentCapabilities,
        priority: Int = 100,
        source: DocumentExtensionSource = .builtIn
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.summary = summary
        self.extensions = extensions.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". ")) }
        self.capabilities = capabilities
        self.priority = priority
        self.source = source
    }
}

/// Runtime availability & backend diagnostics for an extension.
public struct DocumentExtensionAvailability: Codable, Equatable, Sendable {
    public let available: Bool
    public let backend: String
    public let note: String?

    public init(available: Bool, backend: String, note: String? = nil) {
        self.available = available
        self.backend = backend
        self.note = note
    }
}

/// Safety and resource policy enforced during extension calls (critical for unattended background jobs).
public struct DocumentExtensionPolicy: Codable, Equatable, Sendable {
    public var readOnly: Bool
    public var maxFileBytes: Int
    public var timeoutSeconds: Double
    public var allowNetwork: Bool

    public init(
        readOnly: Bool = false,
        maxFileBytes: Int = 64 * 1024 * 1024,
        timeoutSeconds: Double = 30,
        allowNetwork: Bool = false
    ) {
        self.readOnly = readOnly
        self.maxFileBytes = maxFileBytes
        self.timeoutSeconds = timeoutSeconds
        self.allowNetwork = allowNetwork
    }

    public static let `default` = DocumentExtensionPolicy()
}


/// Normalized bounding box (points or page coordinates) for UI highlights (for example PDF matches).
public struct DocumentRect: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// A structural section in a document outline (sheet, heading, slide, page, bookmark, or table).
public struct DocumentSection: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let kind: String
    public let level: Int
    public let location: String
    public let itemCount: Int?
    public let detail: String?

    public init(
        id: String,
        title: String,
        kind: String,
        level: Int = 1,
        location: String,
        itemCount: Int? = nil,
        detail: String? = nil
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.level = level
        self.location = location
        self.itemCount = itemCount
        self.detail = detail
    }
}

/// Structural outline of a rich document.
public struct DocumentOutline: Codable, Equatable, Sendable {
    public let format: String
    public let fileName: String
    public let summary: String
    public let metadata: [String: String]
    public let sections: [DocumentSection]

    public init(
        format: String,
        fileName: String,
        summary: String,
        metadata: [String: String] = [:],
        sections: [DocumentSection] = []
    ) {
        self.format = format
        self.fileName = fileName
        self.summary = summary
        self.metadata = metadata
        self.sections = sections
    }
}

/// Structured table returned alongside formatted text for native UI binding.
public struct DocumentTable: Codable, Equatable, Sendable {
    public let name: String
    public let headers: [String]
    public let rows: [[String]]

    public init(name: String, headers: [String], rows: [[String]]) {
        self.name = name
        self.headers = headers
        self.rows = rows
    }
}

/// Structured content block (paragraph, heading, slide text, page text, comment, revision).
public struct DocumentBlock: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let kind: String
    public let section: String?
    public let text: String

    public init(id: String, kind: String, section: String? = nil, text: String) {
        self.id = id
        self.kind = kind
        self.section = section
        self.text = text
    }
}

/// Parameters controlling a bounded structured document read.
public struct DocumentReadRequest: Codable, Equatable, Sendable {
    /// Optional sheet name, range (`Sheet1!A1:H40`), heading title, slide selector (`Slide 3`), or page range (`1-5`).
    public var section: String?
    /// 1-based starting line/row/page offset.
    public var offset: Int?
    /// Maximum units (rows, paragraphs, slides, or pages) to return.
    public var limit: Int?
    public var maxBytes: Int
    public var includeFormulas: Bool
    public var includeComments: Bool
    public var includeTrackedChanges: Bool

    public init(
        section: String? = nil,
        offset: Int? = nil,
        limit: Int? = nil,
        maxBytes: Int = 32 * 1024,
        includeFormulas: Bool = true,
        includeComments: Bool = true,
        includeTrackedChanges: Bool = true
    ) {
        self.section = section
        self.offset = offset
        self.limit = limit
        self.maxBytes = maxBytes
        self.includeFormulas = includeFormulas
        self.includeComments = includeComments
        self.includeTrackedChanges = includeTrackedChanges
    }
}

/// Result of reading a rich document, containing both LLM/CLI text and UI-ready structured models.
public struct DocumentReadResult: Codable, Equatable, Sendable {
    public let format: String
    public let text: String
    public let returnedRange: String
    public let totalUnits: Int
    public let truncated: Bool
    public let sections: [DocumentSection]
    public let tables: [DocumentTable]
    public let blocks: [DocumentBlock]
    public let metadata: [String: String]

    public init(
        format: String,
        text: String,
        returnedRange: String,
        totalUnits: Int,
        truncated: Bool,
        sections: [DocumentSection] = [],
        tables: [DocumentTable] = [],
        blocks: [DocumentBlock] = [],
        metadata: [String: String] = [:]
    ) {
        self.format = format
        self.text = text
        self.returnedRange = returnedRange
        self.totalUnits = totalUnits
        self.truncated = truncated
        self.sections = sections
        self.tables = tables
        self.blocks = blocks
        self.metadata = metadata
    }
}

/// Query for searching inside a rich document.
public struct DocumentSearchQuery: Codable, Equatable, Sendable {
    public let query: String
    public let caseSensitive: Bool
    public let isRegex: Bool
    public let maxMatches: Int

    public init(query: String, caseSensitive: Bool = false, isRegex: Bool = false, maxMatches: Int = 40) {
        self.query = query
        self.caseSensitive = caseSensitive
        self.isRegex = isRegex
        self.maxMatches = max(1, min(500, maxMatches))
    }
}

/// A search hit inside a rich document with semantic location and optional page bounding box.
public struct DocumentSearchHit: Codable, Equatable, Sendable {
    public let location: String
    public let section: String?
    public let snippet: String
    public let matchText: String
    public let boundingBox: DocumentRect?

    public init(
        location: String,
        section: String? = nil,
        snippet: String,
        matchText: String,
        boundingBox: DocumentRect? = nil
    ) {
        self.location = location
        self.section = section
        self.snippet = snippet
        self.matchText = matchText
        self.boundingBox = boundingBox
    }
}

/// A single structured edit operation passed to a document extension.
public struct DocumentOperation: Codable, Equatable, Sendable {
    /// Operation name (for example `set_cells`, `replace_text`, `add_comment`, `set_notes`, `rotate_pages`, `redact_text`).
    public let op: String
    public let params: [String: DocumentJSONValue]

    public init(op: String, params: [String: DocumentJSONValue] = [:]) {
        self.op = op
        self.params = params
    }

    private struct DynamicKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicKey.self)
        guard let opKey = DynamicKey(stringValue: "op"),
              let opVal = (try? container.decode(String.self, forKey: opKey))
                ?? (DynamicKey(stringValue: "operation").flatMap { try? container.decode(String.self, forKey: $0) }),
              !opVal.isEmpty else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "DocumentOperation requires a non-empty 'op' string."))
        }
        self.op = opVal
        var merged: [String: DocumentJSONValue] = [:]
        if let paramsKey = DynamicKey(stringValue: "params"),
           let nested = try? container.decode([String: DocumentJSONValue].self, forKey: paramsKey) {
            for (k, v) in nested { merged[k] = v }
        }
        for key in container.allKeys where key.stringValue != "op" && key.stringValue != "operation" && key.stringValue != "params" {
            if let val = try? container.decode(DocumentJSONValue.self, forKey: key) {
                merged[key.stringValue] = val
            }
        }
        self.params = merged
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicKey.self)
        try container.encode(op, forKey: DynamicKey(stringValue: "op")!)
        try container.encode(params, forKey: DynamicKey(stringValue: "params")!)
    }
}

/// Options shared across document edits (such as Word Tracked Changes, author attribution,
/// and optional workspace-root containment for operations like PDF `merge`).
public struct DocumentEditOptions: Codable, Equatable, Sendable {
    public var trackChanges: Bool
    public var author: String
    /// Optional root directory confining any secondary input paths (such as PDF `merge` `paths`).
    public var allowedRoot: URL?

    public init(trackChanges: Bool = false, author: String = "Desert Ant", allowedRoot: URL? = nil) {
        self.trackChanges = trackChanges
        self.author = author
        self.allowedRoot = allowedRoot
    }
}

/// Specification for creating a brand-new document.
public struct DocumentCreateSpec: Codable, Equatable, Sendable {
    public let title: String?
    public let operations: [DocumentOperation]
    public let options: DocumentEditOptions

    public init(title: String? = nil, operations: [DocumentOperation] = [], options: DocumentEditOptions = DocumentEditOptions()) {
        self.title = title
        self.operations = operations
        self.options = options
    }
}
