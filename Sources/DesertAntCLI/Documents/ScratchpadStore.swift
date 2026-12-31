import Foundation

/// Ephemeral Scratchpad store for interactive HTML, SVG, and AntCanvas
/// visualizations. Stores sketches outside the user's git workspace (under
/// `~/.desertant/scratchpad/` with `0700`/`0600` permissions, or a custom
/// directory in tests) with bounded version history, whitespace-tolerant
/// incremental patching, and fail-fast validation.
final class ScratchpadStore: @unchecked Sendable {
    static let toolName = "scratchpad"
    static let maxContentBytes = 512 * 1024
    static let maxTitleChars = 200
    static let maxEditsPerCall = 50
    static let maxSketches = 80
    static let maxVersionsPerSketch = 12
    static let maxMyersLines = 2000
    static let reservedIds: Set<String> = ["save", "restore"]

    enum Kind: String, Codable, Sendable {
        case app
        case html
        case svg
        case canvas

        init(fromFlexible raw: String?) {
            switch (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "app", "widget", "calculator", "simulator", "interactive": self = .app
            case "svg": self = .svg
            case "canvas", "viz", "chart", "flow", "diagram": self = .canvas
            case "html": self = .html
            default: self = .app
            }
        }

        static func detect(rawKind: String?, content: String, hasStructuredApp: Bool) -> Kind {
            if hasStructuredApp { return .app }
            if let raw = rawKind?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return Kind(fromFlexible: raw)
            }
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            let low = trimmed.lowercased()
            if low.hasPrefix("<svg") { return .svg }
            if low.hasPrefix("<!doctype") || low.hasPrefix("<html") || low.hasPrefix("<div") || low.hasPrefix("<section") || low.hasPrefix("<style") || low.hasPrefix("<canvas") {
                return .html
            }
            if low.hasPrefix("type:") { return .canvas }
            return .app
        }
    }

    struct Edit: Codable, Sendable, Equatable {
        let oldString: String
        let newString: String

        enum CodingKeys: String, CodingKey {
            case oldString = "old_string"
            case newString = "new_string"
        }
    }

    struct Version: Codable, Sendable, Equatable {
        let version: Int
        let kind: Kind
        let title: String
        let content: String
        let summary: String
        let timestampISO: String
    }

    /// Slim version metadata returned over HTTP so responses never duplicate full HTML 12x.
    struct VersionMeta: Codable, Sendable, Equatable {
        let version: Int
        let kind: Kind
        let title: String
        let summary: String
        let timestampISO: String
    }

    struct Record: Codable, Sendable, Equatable {
        let id: String
        var title: String
        var kind: Kind
        var content: String
        var version: Int
        var updatedAtISO: String
        var previousContent: String?
        var versions: [Version]

        var clientView: ClientRecord {
            ClientRecord(
                id: id,
                title: title,
                kind: kind,
                content: content,
                version: version,
                updatedAtISO: updatedAtISO,
                previousContent: previousContent,
                versions: versions.map {
                    VersionMeta(version: $0.version, kind: $0.kind, title: $0.title, summary: $0.summary, timestampISO: $0.timestampISO)
                }
            )
        }
    }

    struct ClientRecord: Codable, Sendable, Equatable {
        let id: String
        let title: String
        let kind: Kind
        let content: String
        let version: Int
        let updatedAtISO: String
        let previousContent: String?
        let versions: [VersionMeta]
    }

    struct Summary: Codable, Sendable, Equatable {
        let id: String
        let title: String
        let kind: Kind
        let version: Int
        let lines: Int
        let bytes: Int
        let updatedAtISO: String
    }

    struct MutationResult: Codable, Sendable {
        let ok: Bool
        let id: String
        let title: String
        let kind: Kind
        let version: Int
        let lines: Int
        let bytes: Int
        let patched: Bool
        let added: Int
        let removed: Int
    }

    enum StoreError: LocalizedError {
        case invalidInput(String)
        case notFound(String)
        case patchFailed(String)
        case validationFailed([String])

        var errorDescription: String? {
            switch self {
            case .invalidInput(let msg): return msg
            case .notFound(let id): return "Scratchpad '\(id)' not found. Omit 'id' or provide 'content' to create a new sketch."
            case .patchFailed(let msg): return msg
            case .validationFailed(let issues): return issues.joined(separator: " ")
            }
        }
    }

    private let lock = NSLock()
    private let storageDir: URL?
    private var records: [String: Record] = [:]

    init(directory: URL? = nil, persist: Bool = true) {
        if persist {
            let dir = directory ?? ScratchpadStore.defaultStorageDirectory()
            self.storageDir = dir
            Self.ensureSecureDirectory(dir)
            self.records = Self.loadFromDisk(dir: dir)
        } else {
            self.storageDir = nil
        }
    }

    static func defaultStorageDirectory() -> URL {
        URL(fileURLWithPath: userHomeDirectory())
            .appendingPathComponent(".desertant/scratchpad", isDirectory: true)
    }

    /// Compact, low-token JSON tool definition optimized for both 3B-9B and 30B+ models.
    static func toolDefinition() -> ServeToolDefinition {
        ServeToolDefinition(
            name: toolName,
            description: "Open or patch an interactive offline app (default: calculators, simulators, sliders, estimators), custom SVG drawing, or freeform HTML widget in the Scratchpad side pane without modifying workspace files. Do NOT call this for static charts, KPIs, tables, or flow/architecture diagrams (emit a fenced ```canvas block in your reply instead). For interactive apps, pass title + controls + compute (optional subtitle, presets). For follow-up edits to an app, pass id with just the updated controls, presets, and/or compute fields (or old_string/new_string for svg/html).",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object([
                        "type": .string("string"),
                        "description": .string("Short kebab-case slug (optional when creating; required when patching an existing sketch)."),
                    ]),
                    "title": .object([
                        "type": .string("string"),
                        "description": .string("Short human title shown in the Scratchpad header."),
                    ]),
                    "subtitle": .object([
                        "type": .string("string"),
                        "description": .string("Optional short subtitle shown under the title for kind='app'."),
                    ]),
                    "kind": .object([
                        "type": .string("string"),
                        "enum": .array([.string("app"), .string("svg"), .string("html"), .string("canvas")]),
                        "description": .string("Sketch format: 'app' (default for interactive calculators/simulators with controls + compute), 'svg' for custom vector drawings, 'html' for custom canvas animations/games, or 'canvas' for AntCanvas blocks."),
                    ]),
                    "controls": .object([
                        "type": .string("array"),
                        "description": .string("For kind='app' (default): array of control specs: slider {id, label, min, max, step, value, prefix, unit}, segmented pills {id, label, options, value, unit}, or switch {id, label, type:'toggle', value}."),
                        "items": .object(["type": .string("object")]),
                    ]),
                    "presets": .object([
                        "type": .string("array"),
                        "description": .string("Optional one-click preset buttons for kind='app', e.g. [{label:'9B Q4', params:9, bits:4}]."),
                        "items": .object(["type": .string("object")]),
                    ]),
                    "compute": .object([
                        "type": .string("string"),
                        "description": .string("For kind='app' (default): pure JS function body using control ids as variables (plus state, fmt(n,d), usd(n,d)) and returning {kpis, chart, charts, table, note}."),
                    ]),
                    "reset": .object([
                        "type": .string("boolean"),
                        "description": .string("Show Reset button in kind='app' header (default true)."),
                    ]),
                    "content": .object([
                        "type": .string("string"),
                        "description": .string("Full sketch source for kind='svg', kind='html', kind='canvas', or raw YAML+JS kind='app'. Omit when passing structured controls + compute."),
                    ]),
                    "old_string": .object([
                        "type": .string("string"),
                        "description": .string("Existing snippet to replace when patching an existing sketch by id."),
                    ]),
                    "new_string": .object([
                        "type": .string("string"),
                        "description": .string("Replacement snippet for old_string."),
                    ]),
                    "edits": .object([
                        "type": .string("array"),
                        "description": .string("Optional list of {old_string, new_string} incremental patches."),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "old_string": .object(["type": .string("string")]),
                                "new_string": .object(["type": .string("string")]),
                            ]),
                            "required": .array([.string("old_string"), .string("new_string")]),
                        ]),
                    ]),
                ]),
            ])
        )
    }

    func list() -> [Summary] {
        lock.withLock {
            records.values
                .sorted { $0.updatedAtISO > $1.updatedAtISO }
                .map(Self.summarize)
        }
    }

    func get(id: String) -> Record? {
        guard let key = Self.validatedLookupId(id) else { return nil }
        return lock.withLock { records[key] }
    }

    func delete(id: String) -> Bool {
        guard let key = Self.validatedLookupId(id) else { return false }
        return lock.withLock {
            guard records.removeValue(forKey: key) != nil else { return false }
            if let dir = storageDir {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(key).json"))
            }
            return true
        }
    }

    func restore(id: String, version: Int) throws -> Record {
        guard let key = Self.validatedLookupId(id) else {
            throw StoreError.invalidInput("Invalid scratchpad id '\(id)'.")
        }
        return try lock.withLock {
            guard var rec = records[key] else { throw StoreError.notFound(key) }
            guard let snap = rec.versions.first(where: { $0.version == version }) else {
                throw StoreError.invalidInput("Version v\(version) not found for '\(key)'.")
            }
            let prev = rec.content
            let nextVer = rec.version + 1
            let now = Self.isoNow()
            rec.previousContent = prev
            rec.content = snap.content
            rec.kind = snap.kind
            rec.title = snap.title
            rec.version = nextVer
            rec.updatedAtISO = now
            rec.versions.append(Version(
                version: nextVer,
                kind: snap.kind,
                title: snap.title,
                content: snap.content,
                summary: "Restored v\(version)",
                timestampISO: now
            ))
            if rec.versions.count > Self.maxVersionsPerSketch {
                rec.versions = Array(rec.versions.suffix(Self.maxVersionsPerSketch))
            }
            records[key] = rec
            persistLocked(rec)
            return rec
        }
    }

    /// Execute a create, replace, or incremental patch operation from parsed JSON arguments.
    func apply(
        id rawId: String?,
        title rawTitle: String?,
        subtitle rawSubtitle: String? = nil,
        reset rawReset: Bool? = nil,
        kind rawKind: String?,
        content rawContent: String?,
        controls rawControls: [ToolJSONValue]? = nil,
        presets rawPresets: [ToolJSONValue]? = nil,
        compute rawCompute: String? = nil,
        replace rawReplace: Bool = false,
        oldString: String?,
        newString: String?,
        edits rawEdits: [Edit]?
    ) throws -> (record: Record, result: MutationResult) {
        var edits: [Edit] = rawEdits ?? []
        if let old = oldString, !old.isEmpty {
            edits.append(Edit(oldString: old, newString: newString ?? ""))
        }
        guard edits.count <= Self.maxEditsPerCall else {
            throw StoreError.invalidInput("Too many edits in one call (limit \(Self.maxEditsPerCall)).")
        }

        let hasRawContent = rawContent?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hasAnyStructuredField = (rawControls != nil && !(rawControls!.isEmpty))
            || rawPresets != nil
            || (rawCompute?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            || rawSubtitle != nil
            || rawReset != nil

        // Structured partial (or full) update on an existing kind='app' sketch by id:
        // allows models to pass `id` + just updated `presets`, `controls`, and/or `compute`
        // without fragile YAML string diffs (and upserts subset controls/presets automatically).
        if !hasRawContent, edits.isEmpty, hasAnyStructuredField,
           let rawId, let key = Self.validatedLookupId(rawId),
           let snapshot: Record = lock.withLock({ records[key] }),
           snapshot.kind == .app
        {
            let merged = try Self.mergeDeclarativeAppContent(
                existing: snapshot.content,
                title: rawTitle,
                subtitle: rawSubtitle,
                reset: rawReset,
                controls: rawControls,
                presets: rawPresets,
                compute: rawCompute,
                replace: rawReplace
            )
            guard merged.utf8.count <= Self.maxContentBytes else {
                throw StoreError.invalidInput("Scratchpad exceeds the \(Self.maxContentBytes / 1024)KB size limit.")
            }
            let nextTitle = Self.clampTitle(
                (rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? snapshot.title
            )
            let issues = Self.validateContent(kind: .app, content: merged, title: nextTitle)
            if !issues.isEmpty {
                throw StoreError.validationFailed(issues)
            }
            let (added, removed) = Self.lineDiffCounts(before: snapshot.content, after: merged)

            return try lock.withLock {
                guard var existing = records[key] else { throw StoreError.notFound(key) }
                guard existing.version == snapshot.version else {
                    throw StoreError.patchFailed("Scratchpad '\(key)' changed concurrently. Retry your patch.")
                }
                let nextVer = existing.version + 1
                let now = Self.isoNow()
                existing.previousContent = existing.content
                existing.content = merged
                existing.kind = .app
                existing.title = nextTitle
                existing.version = nextVer
                existing.updatedAtISO = now
                existing.versions.append(Version(
                    version: nextVer,
                    kind: .app,
                    title: nextTitle,
                    content: merged,
                    summary: "Patched (+\(added)/-\(removed))",
                    timestampISO: now
                ))
                if existing.versions.count > Self.maxVersionsPerSketch {
                    existing.versions = Array(existing.versions.suffix(Self.maxVersionsPerSketch))
                }
                records[key] = existing
                persistLocked(existing)
                let res = MutationResult(
                    ok: true,
                    id: existing.id,
                    title: existing.title,
                    kind: existing.kind,
                    version: existing.version,
                    lines: Self.lineCount(existing.content),
                    bytes: existing.content.utf8.count,
                    patched: true,
                    added: added,
                    removed: removed
                )
                return (existing, res)
            }
        }

        let composedApp = Self.composeDeclarativeAppContent(
            title: rawTitle,
            subtitle: rawSubtitle,
            reset: rawReset,
            controls: rawControls,
            presets: rawPresets,
            compute: rawCompute
        )
        let effectiveContent = hasRawContent ? rawContent : composedApp
        let hasStructuredApp = composedApp != nil && !hasRawContent
        let trimmedContent = effectiveContent?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isPatch = !edits.isEmpty && (trimmedContent == nil || trimmedContent!.isEmpty)

        if isPatch {
            guard let rawId, !rawId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                let latestHint = lock.withLock {
                    records.values.max(by: { $0.updatedAtISO < $1.updatedAtISO })?.id
                }.map { " Most recent scratchpad id: '\($0)'." } ?? ""
                throw StoreError.invalidInput("Patching requires 'id' of an existing scratchpad.\(latestHint)")
            }
            guard let key = Self.validatedLookupId(rawId) else {
                throw StoreError.invalidInput("Invalid scratchpad id '\(rawId)'.")
            }

            // Snapshot under lock, then patch + validate OUTSIDE lock so Node/JSC never blocks other requests.
            let snapshot: Record = try lock.withLock {
                guard let existing = records[key] else { throw StoreError.notFound(key) }
                return existing
            }
            let patchedText = try Self.applyEdits(snapshot.content, edits: edits)
            guard patchedText.utf8.count <= Self.maxContentBytes else {
                throw StoreError.invalidInput("Scratchpad exceeds the \(Self.maxContentBytes / 1024)KB size limit.")
            }
            let nextKind = rawKind.map { Kind(fromFlexible: $0) } ?? snapshot.kind
            let nextTitle = Self.clampTitle(
                (rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? snapshot.title
            )
            let issues = Self.validateContent(kind: nextKind, content: patchedText, title: nextTitle)
            if !issues.isEmpty {
                throw StoreError.validationFailed(issues)
            }
            let (added, removed) = Self.lineDiffCounts(before: snapshot.content, after: patchedText)

            return try lock.withLock {
                guard var existing = records[key] else { throw StoreError.notFound(key) }
                guard existing.version == snapshot.version else {
                    throw StoreError.patchFailed("Scratchpad '\(key)' changed concurrently. Retry your patch.")
                }
                let nextVer = existing.version + 1
                let now = Self.isoNow()
                existing.previousContent = existing.content
                existing.content = patchedText
                existing.kind = nextKind
                existing.title = nextTitle
                existing.version = nextVer
                existing.updatedAtISO = now
                existing.versions.append(Version(
                    version: nextVer,
                    kind: nextKind,
                    title: nextTitle,
                    content: patchedText,
                    summary: "Patched (+\(added)/-\(removed))",
                    timestampISO: now
                ))
                if existing.versions.count > Self.maxVersionsPerSketch {
                    existing.versions = Array(existing.versions.suffix(Self.maxVersionsPerSketch))
                }
                records[key] = existing
                persistLocked(existing)
                let res = MutationResult(
                    ok: true,
                    id: existing.id,
                    title: existing.title,
                    kind: existing.kind,
                    version: existing.version,
                    lines: Self.lineCount(existing.content),
                    bytes: existing.content.utf8.count,
                    patched: true,
                    added: added,
                    removed: removed
                )
                return (existing, res)
            }
        }

        // Metadata-only title update on an existing sketch (helps small models renaming a sketch without rewriting HTML)
        if effectiveContent == nil || effectiveContent?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true,
           let rawId, let key = Self.validatedLookupId(rawId),
           let renamed = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !renamed.isEmpty,
           lock.withLock({ records[key] != nil })
        {
            let clamped = Self.clampTitle(renamed)
            return try lock.withLock {
                guard var existing = records[key] else { throw StoreError.notFound(key) }
                let nextVer = existing.version + 1
                let now = Self.isoNow()
                existing.title = clamped
                existing.version = nextVer
                existing.updatedAtISO = now
                existing.versions.append(Version(
                    version: nextVer,
                    kind: existing.kind,
                    title: clamped,
                    content: existing.content,
                    summary: "Renamed title",
                    timestampISO: now
                ))
                if existing.versions.count > Self.maxVersionsPerSketch {
                    existing.versions = Array(existing.versions.suffix(Self.maxVersionsPerSketch))
                }
                records[key] = existing
                persistLocked(existing)
                let res = MutationResult(
                    ok: true,
                    id: existing.id,
                    title: existing.title,
                    kind: existing.kind,
                    version: existing.version,
                    lines: Self.lineCount(existing.content),
                    bytes: existing.content.utf8.count,
                    patched: true,
                    added: 0,
                    removed: 0
                )
                return (existing, res)
            }
        }

        // Create or full replace
        guard let fullContent = effectiveContent, !fullContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StoreError.invalidInput("Provide structured 'controls' + 'compute' (for kind='app'), 'content' (for svg/html/canvas), or 'id' + 'old_string'/'new_string' to patch an existing sketch.")
        }
        guard fullContent.utf8.count <= Self.maxContentBytes else {
            throw StoreError.invalidInput("Scratchpad exceeds the \(Self.maxContentBytes / 1024)KB size limit.")
        }
        let kind = Kind.detect(rawKind: rawKind, content: fullContent, hasStructuredApp: hasStructuredApp)
        let title = Self.clampTitle(
            (rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? Self.inferTitle(from: fullContent, kind: kind)
        )
        let explicitId = rawId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasExplicitId = explicitId.map { !$0.isEmpty } ?? false
        let baseKey: String
        if hasExplicitId, let rawExplicit = explicitId {
            guard !rawExplicit.contains("/"), !rawExplicit.contains("\\"), !rawExplicit.contains("..") else {
                throw StoreError.invalidInput("Invalid scratchpad id '\(rawExplicit)'. Use letters, digits, and hyphens.")
            }
            let lowerExplicit = rawExplicit.lowercased()
            let stripped = lowerExplicit.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
            guard !stripped.isEmpty else {
                throw StoreError.invalidInput("Invalid scratchpad id '\(rawExplicit)'. Use letters, digits, and hyphens.")
            }
            guard !Self.reservedIds.contains(lowerExplicit), !Self.reservedIds.contains(stripped) else {
                throw StoreError.invalidInput("Scratchpad id '\(rawExplicit)' is reserved.")
            }
            baseKey = Self.sanitizeId(rawExplicit)
        } else {
            baseKey = Self.sanitizeId(title)
        }

        let issues = Self.validateContent(kind: kind, content: fullContent, title: title)
        if !issues.isEmpty {
            throw StoreError.validationFailed(issues)
        }

        return lock.withLock {
            let now = Self.isoNow()
            var key = baseKey
            // When the caller omitted 'id', disambiguate colliding slugs instead of silently overwriting an earlier sketch.
            if !hasExplicitId && records[key] != nil {
                var suffix = 2
                while records["\(String(baseKey.prefix(42)))-\(suffix)"] != nil {
                    suffix += 1
                }
                key = "\(String(baseKey.prefix(42)))-\(suffix)"
            }

            if var existing = records[key] {
                let (added, removed) = Self.lineDiffCounts(before: existing.content, after: fullContent)
                let nextVer = existing.version + 1
                existing.previousContent = existing.content
                existing.content = fullContent
                existing.kind = kind
                existing.title = title
                existing.version = nextVer
                existing.updatedAtISO = now
                existing.versions.append(Version(
                    version: nextVer,
                    kind: kind,
                    title: title,
                    content: fullContent,
                    summary: "Updated (+\(added)/-\(removed))",
                    timestampISO: now
                ))
                if existing.versions.count > Self.maxVersionsPerSketch {
                    existing.versions = Array(existing.versions.suffix(Self.maxVersionsPerSketch))
                }
                records[key] = existing
                persistLocked(existing)
                let res = MutationResult(
                    ok: true,
                    id: existing.id,
                    title: existing.title,
                    kind: existing.kind,
                    version: existing.version,
                    lines: Self.lineCount(existing.content),
                    bytes: existing.content.utf8.count,
                    patched: false,
                    added: added,
                    removed: removed
                )
                return (existing, res)
            } else {
                evictIfFullLocked()
                let lines = Self.lineCount(fullContent)
                let rec = Record(
                    id: key,
                    title: title,
                    kind: kind,
                    content: fullContent,
                    version: 1,
                    updatedAtISO: now,
                    previousContent: nil,
                    versions: [
                        Version(
                            version: 1,
                            kind: kind,
                            title: title,
                            content: fullContent,
                            summary: "Created (\(lines) lines)",
                            timestampISO: now
                        ),
                    ]
                )
                records[key] = rec
                persistLocked(rec)
                let res = MutationResult(
                    ok: true,
                    id: rec.id,
                    title: rec.title,
                    kind: rec.kind,
                    version: rec.version,
                    lines: lines,
                    bytes: rec.content.utf8.count,
                    patched: false,
                    added: lines,
                    removed: 0
                )
                return (rec, res)
            }
        }
    }

    /// Validate syntax + run isolated zero-privilege dry-run verification for `kind == .app`.
    private static func validateContent(kind: Kind, content: String, title: String) -> [String] {
        let issues = AntCanvasBridge.validateScratchpad(kind: kind.rawValue, content: content, title: title)
        if !issues.isEmpty { return issues }
        if kind == .app {
            return AntCanvasBridge.dryRunAppSpec(content: content, title: title)
        }
        return []
    }

    /// Forgiving unified JSON argument entry point shared by `POST /v1/scratchpad` and
    /// `ToolExecutor` (`da chat` / `da run`). Coerces small-model synonyms (`inputs`/`sliders`,
    /// `script`/`code`/`js`, stringified JSON arrays, nested `{ app | spec | sketch }` wrappers,
    /// `old_text`/`new_text`, string booleans) so models never hit cryptic decoding errors.
    func apply(arguments: ToolJSONValue) throws -> (record: Record, result: MutationResult) {
        guard case .object(var args) = arguments else {
            throw StoreError.invalidInput("scratchpad expects a JSON object.")
        }
        // Unwrap nested `{ app: {...} }` / `{ spec: {...} }` / `{ sketch: {...} }` when top-level payload fields are absent.
        if args["controls"] == nil && args["inputs"] == nil && args["compute"] == nil && args["content"] == nil {
            for wrapperKey in ["app", "spec", "sketch"] {
                if case .object(let inner) = args[wrapperKey] {
                    for (k, v) in inner where args[k] == nil {
                        args[k] = v
                    }
                    break
                }
            }
        }

        func firstString(_ keys: [String], in dict: [String: ToolJSONValue]) -> String? {
            for k in keys {
                if let s = dict[k]?.stringValue { return s }
            }
            return nil
        }

        func parseFlexibleBool(_ val: ToolJSONValue?) -> Bool? {
            guard let val else { return nil }
            if let b = val.boolValue { return b }
            if let s = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                if s == "true" || s == "1" || s == "yes" { return true }
                if s == "false" || s == "0" || s == "no" { return false }
            }
            return nil
        }

        func parseFlexibleObjectArray(_ keys: [String], in dict: [String: ToolJSONValue]) -> [ToolJSONValue]? {
            for k in keys {
                guard let val = dict[k], val != .null else { continue }
                if case .array(let arr) = val { return arr }
                if case .object = val { return [val] }
                if case .string(let s) = val {
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.hasPrefix("[") || trimmed.hasPrefix("{"),
                       let data = trimmed.data(using: .utf8),
                       let parsed = ToolJSONValue.parsePreservingNumbers(data)
                    {
                        if case .array(let arr) = parsed { return arr }
                        if case .object = parsed { return [parsed] }
                    }
                }
            }
            return nil
        }

        var parsedEdits: [Edit]? = nil
        if let rawEditItems = parseFlexibleObjectArray(["edits", "patches"], in: args) {
            var list: [Edit] = []
            for item in rawEditItems {
                guard let obj = item.objectValue,
                      let oldS = firstString(["old_string", "old_text", "oldString", "search", "find"], in: obj) else {
                    throw StoreError.invalidInput("Each item in edits must be an object with 'old_string' and 'new_string'.")
                }
                let newS = firstString(["new_string", "new_text", "newString", "replace"], in: obj) ?? ""
                list.append(Edit(oldString: oldS, newString: newS))
            }
            parsedEdits = list
        }

        return try apply(
            id: firstString(["id", "slug", "sketch_id", "sketchId"], in: args),
            title: firstString(["title", "name"], in: args),
            subtitle: firstString(["subtitle", "sub", "description"], in: args),
            reset: parseFlexibleBool(args["reset"]),
            kind: firstString(["kind", "format", "type"], in: args),
            content: firstString(["content", "source", "html", "svg"], in: args),
            controls: parseFlexibleObjectArray(["controls", "inputs", "sliders", "parameters"], in: args),
            presets: parseFlexibleObjectArray(["presets", "examples"], in: args),
            compute: firstString(["compute", "script", "code", "js", "calculate", "fn"], in: args),
            replace: parseFlexibleBool(args["replace"]) ?? false,
            oldString: firstString(["old_string", "old_text", "oldString", "search", "find"], in: args),
            newString: firstString(["new_string", "new_text", "newString", "replace"], in: args),
            edits: parsedEdits
        )
    }

    /// Execute a ParsedToolCall from `ToolExecutor` (`da chat` / `da run`).
    func execute(call: ParsedToolCall) -> ToolExecutionResult {
        let start = Date().timeIntervalSinceReferenceDate
        do {
            let (_, res) = try apply(arguments: call.arguments)
            let elapsed = (Date().timeIntervalSinceReferenceDate - start) * 1000
            let data = (try? JSONEncoder().encode(res)) ?? Data()
            let json = String(decoding: data, as: UTF8.self)
            let verb = res.patched ? "patched" : (res.version > 1 ? "updated" : "sketched")
            return ToolExecutionResult(
                toolName: Self.toolName,
                specialistID: "scratchpad",
                summary: "\(verb) \(res.title) (v\(res.version))",
                jsonPayload: json,
                elapsedMs: elapsed,
                isError: false
            )
        } catch {
            let elapsed = (Date().timeIntervalSinceReferenceDate - start) * 1000
            let errObj = ["ok": false, "error": error.localizedDescription] as [String: Any]
            let data = (try? JSONSerialization.data(withJSONObject: errObj)) ?? Data()
            return ToolExecutionResult(
                toolName: Self.toolName,
                specialistID: "scratchpad",
                summary: "scratchpad failed",
                jsonPayload: String(decoding: data, as: UTF8.self),
                elapsedMs: elapsed,
                isError: true
            )
        }
    }

    // MARK: - Helpers

    /// Serialize structured `controls`, optional `presets`, and `compute` tool arguments into
    /// clean, human-readable, patchable YAML+JS `kind: "app"` content.
    static func composeDeclarativeAppContent(
        title: String?,
        subtitle: String?,
        reset: Bool?,
        controls: [ToolJSONValue]?,
        presets: [ToolJSONValue]?,
        compute: String?
    ) -> String? {
        guard let controls, !controls.isEmpty,
              let rawCompute = compute?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCompute.isEmpty
        else { return nil }
        var lines: [String] = []
        if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            lines.append("title: \(yamlStringScalar(t))")
        }
        if let s = subtitle?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            lines.append("subtitle: \(yamlStringScalar(s))")
        }
        if let r = reset, !r {
            lines.append("reset: false")
        }
        lines.append(contentsOf: renderControlsYAML(controls))
        if let presets, !presets.isEmpty {
            lines.append(contentsOf: renderPresetsYAML(presets))
        }
        lines.append("---")
        lines.append(rawCompute)
        return lines.joined(separator: "\n")
    }

    private static func renderControlsYAML(_ controls: [ToolJSONValue]) -> [String] {
        var lines = ["controls:"]
        let orderedKeys = ["id", "label", "type", "min", "max", "step", "options", "value", "prefix", "unit"]
        for ctrl in controls {
            guard case .object(let obj) = ctrl else { continue }
            let extraKeys = obj.keys.filter { !orderedKeys.contains($0) }.sorted()
            var first = true
            for k in orderedKeys + extraKeys {
                guard let v = obj[k], v != .null else { continue }
                let rendered = yamlToolValue(v)
                lines.append(first ? "  - \(k): \(rendered)" : "    \(k): \(rendered)")
                first = false
            }
        }
        return lines
    }

    private static func renderPresetsYAML(_ presets: [ToolJSONValue]) -> [String] {
        var lines = ["presets:"]
        for pr in presets {
            guard case .object(let obj) = pr else { continue }
            let keys = (obj["label"] != nil ? ["label"] : []) + obj.keys.filter { $0 != "label" }.sorted()
            var first = true
            for k in keys {
                guard let v = obj[k], v != .null else { continue }
                let rendered = yamlToolValue(v)
                lines.append(first ? "  - \(k): \(rendered)" : "    \(k): \(rendered)")
                first = false
            }
        }
        return lines
    }

    /// Merge partial structured app fields (`controls`, `presets`, `compute`, `title`,
    /// `subtitle`, `reset`) onto an existing declarative `kind: "app"` document.
    /// When `replace == false` (default), passing a subset of `controls` or `presets`
    /// upserts by `id`/`label` instead of wiping existing items still referenced by `compute`.
    static func mergeDeclarativeAppContent(
        existing rawExisting: String,
        title: String?,
        subtitle: String?,
        reset: Bool?,
        controls: [ToolJSONValue]?,
        presets: [ToolJSONValue]?,
        compute: String?,
        replace: Bool = false
    ) throws -> String {
        let trimmed = rawExisting.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)

        // Support existing sketches saved in JSON object form `{ title, controls, presets, compute }`
        if trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
           let data = trimmed.data(using: .utf8),
           case .object(let obj) = ToolJSONValue.parsePreservingNumbers(data)
        {
            let exTitle = (title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? { if case .string(let s) = obj["title"] { return s } else { return nil } }()
            let exSub: String? = subtitle ?? {
                if case .string(let s) = obj["subtitle"] ?? obj["sub"] { return s }
                return nil
            }()
            let exReset: Bool? = reset ?? {
                if case .bool(let b) = obj["reset"] { return b }
                return nil
            }()
            let exControls: [ToolJSONValue]? = (controls != nil && !controls!.isEmpty) ? controls : {
                if case .array(let arr) = obj["controls"] ?? obj["inputs"] { return arr }
                return nil
            }()
            let exPresets: [ToolJSONValue]? = presets ?? {
                if case .array(let arr) = obj["presets"] { return arr }
                return nil
            }()
            let exCompute: String? = (compute?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? {
                if case .string(let s) = obj["compute"] ?? obj["script"] ?? obj["js"] { return s }
                return nil
            }()
            guard let composed = composeDeclarativeAppContent(
                title: exTitle,
                subtitle: exSub,
                reset: exReset,
                controls: exControls,
                presets: exPresets,
                compute: exCompute
            ) else {
                throw StoreError.patchFailed("Could not merge structured fields onto existing JSON app sketch.")
            }
            return composed
        }

        // Standard YAML header + `---` (or `compute:`) + JS body form
        let allLines = trimmed.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var splitIdx: Int?
        var splitInclusive = false
        var sawControls = false
        for (i, rawLine) in allLines.enumerated() {
            let t = rawLine.trimmingCharacters(in: .whitespaces)
            if i > 0, t == "---" {
                splitIdx = i
                break
            }
            let low = t.lowercased()
            if low.hasPrefix("controls:") || low.hasPrefix("inputs:") || low.hasPrefix("params:") {
                sawControls = true
            }
            if sawControls, (low == "compute:" || low == "compute: |" || low == "script:" || low == "js:") {
                splitIdx = i
                break
            }
            if sawControls, !rawLine.hasPrefix(" "), !rawLine.hasPrefix("\t"),
               (t.hasPrefix("const ") || t.hasPrefix("let ") || t.hasPrefix("var ") || t.hasPrefix("function ") || t.hasPrefix("return "))
            {
                splitIdx = i
                splitInclusive = true
                break
            }
        }
        guard let sep = splitIdx else {
            throw StoreError.patchFailed("Existing app sketch does not have a separable header and compute body. Provide full controls + compute or use old_string/new_string.")
        }

        let headLines = Array(allLines[..<sep])
        let existingBody = (splitInclusive ? Array(allLines[sep...]) : Array(allLines[(sep + 1)...])).joined(separator: "\n")

        var metaTitle: String?
        var metaSubtitle: String?
        var metaReset: Bool?
        var otherMeta: [String] = []
        var existingControlsBlock: [String] = []
        var existingPresetsBlock: [String] = []
        var section = ""

        for rawLine in headLines {
            let t = rawLine.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t == "---" { continue }
            let isIndented = rawLine.hasPrefix(" ") || rawLine.hasPrefix("\t")
            let isSectionContinuation = isIndented || ((section == "controls" || section == "presets") && t.hasPrefix("-"))
            let low = t.lowercased()
            if !isSectionContinuation {
                if low == "controls:" || low == "inputs:" || low == "params:" {
                    section = "controls"
                    existingControlsBlock = [rawLine]
                    continue
                }
                if low == "presets:" {
                    section = "presets"
                    existingPresetsBlock = [rawLine]
                    continue
                }
                if low.hasPrefix("controls:") || low.hasPrefix("inputs:") || low.hasPrefix("params:") {
                    section = ""
                    existingControlsBlock = [rawLine]
                    continue
                }
                if low.hasPrefix("presets:") {
                    section = ""
                    existingPresetsBlock = [rawLine]
                    continue
                }
                section = ""
                if low.hasPrefix("title:") {
                    metaTitle = String(t.dropFirst("title:".count)).trimmingCharacters(in: .whitespaces)
                } else if low.hasPrefix("subtitle:") {
                    metaSubtitle = String(t.dropFirst("subtitle:".count)).trimmingCharacters(in: .whitespaces)
                } else if low.hasPrefix("sub:") {
                    metaSubtitle = String(t.dropFirst("sub:".count)).trimmingCharacters(in: .whitespaces)
                } else if low.hasPrefix("reset:") {
                    let val = String(t.dropFirst("reset:".count)).trimmingCharacters(in: .whitespaces).lowercased()
                    metaReset = val != "false"
                } else {
                    otherMeta.append(rawLine)
                }
            } else {
                if section == "controls" {
                    existingControlsBlock.append(rawLine)
                } else if section == "presets" {
                    existingPresetsBlock.append(rawLine)
                } else {
                    otherMeta.append(rawLine)
                }
            }
        }

        var out: [String] = []
        if let newT = title?.trimmingCharacters(in: .whitespacesAndNewlines), !newT.isEmpty {
            out.append("title: \(yamlStringScalar(newT))")
        } else if let mt = metaTitle, !mt.isEmpty {
            out.append("title: \(mt)")
        }
        if let newSub = subtitle {
            let trimmedSub = newSub.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedSub.isEmpty { out.append("subtitle: \(yamlStringScalar(trimmedSub))") }
        } else if let ms = metaSubtitle, !ms.isEmpty {
            out.append("subtitle: \(ms)")
        }
        if let newReset = reset {
            if !newReset { out.append("reset: false") }
        } else if let mr = metaReset, !mr {
            out.append("reset: false")
        }
        out.append(contentsOf: otherMeta)

        let effectiveBody = (compute?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? existingBody

        if let newControls = controls, !newControls.isEmpty {
            if !replace, !existingControlsBlock.isEmpty {
                out.append(contentsOf: Self.mergeControlSection(
                    existingLines: existingControlsBlock,
                    incoming: newControls,
                    computeBody: effectiveBody
                ))
            } else {
                out.append(contentsOf: renderControlsYAML(newControls))
            }
        } else {
            out.append(contentsOf: existingControlsBlock)
        }

        if let newPresets = presets {
            if !newPresets.isEmpty {
                if !replace, !existingPresetsBlock.isEmpty {
                    out.append(contentsOf: Self.mergePresetSection(
                        existingLines: existingPresetsBlock,
                        incoming: newPresets
                    ))
                } else {
                    out.append(contentsOf: renderPresetsYAML(newPresets))
                }
            }
        } else if !existingPresetsBlock.isEmpty {
            out.append(contentsOf: existingPresetsBlock)
        }

        out.append("---")
        out.append(effectiveBody)
        return out.joined(separator: "\n")
    }

    private static func splitYAMLSectionItems(_ blockLines: [String], keyField: String) -> [(key: String, lines: [String])] {
        var items: [(key: String, lines: [String])] = []
        var curLines: [String] = []
        var curKey = ""
        func flush() {
            guard !curLines.isEmpty else { return }
            items.append((key: curKey, lines: curLines))
            curLines = []
            curKey = ""
        }
        for (idx, line) in blockLines.enumerated() {
            if idx == 0, line.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("\(keyField == "id" ? "controls" : "presets"):") {
                continue
            }
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            if t.hasPrefix("-") {
                flush()
                curLines = [line]
                let rest = String(t.dropFirst()).trimmingCharacters(in: .whitespaces)
                if rest.lowercased().hasPrefix("\(keyField):") {
                    curKey = String(rest.dropFirst(keyField.count + 1))
                        .trimmingCharacters(in: .whitespaces)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                }
            } else if !curLines.isEmpty {
                curLines.append(line)
                if curKey.isEmpty, t.lowercased().hasPrefix("\(keyField):") {
                    curKey = String(t.dropFirst(keyField.count + 1))
                        .trimmingCharacters(in: .whitespaces)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                }
            }
        }
        flush()
        return items
    }

    private static func identifierReferenced(_ id: String, in code: String) -> Bool {
        guard !id.isEmpty else { return false }
        var candidates = [id]
        if id.contains("_") {
            let parts = id.split(separator: "_", omittingEmptySubsequences: true)
            if parts.count > 1 {
                candidates.append(String(parts[0]) + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined())
            }
        }
        if id.range(of: #"[a-z0-9][A-Z]"#, options: .regularExpression) != nil {
            candidates.append(id.replacingOccurrences(of: #"([a-z0-9])([A-Z])"#, with: "$1_$2", options: .regularExpression).lowercased())
        }
        for cand in candidates {
            let escaped = NSRegularExpression.escapedPattern(for: cand)
            if code.range(of: "\\b\(escaped)\\b", options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    private static func mergeControlSection(
        existingLines: [String],
        incoming: [ToolJSONValue],
        computeBody: String
    ) -> [String] {
        let existingItems = splitYAMLSectionItems(existingLines, keyField: "id")
        guard !existingItems.isEmpty else { return renderControlsYAML(incoming) }
        var incomingById: [String: ToolJSONValue] = [:]
        var incomingOrder: [(id: String, val: ToolJSONValue)] = []
        for ctrl in incoming {
            guard case .object(let obj) = ctrl else { continue }
            let cid = (obj["id"]?.stringValue ?? obj["label"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let low = cid.lowercased()
            incomingOrder.append((low, ctrl))
            if !low.isEmpty { incomingById[low] = ctrl }
        }
        let hasOmittedReferencedExisting = existingItems.contains { item in
            let low = item.key.lowercased()
            return !low.isEmpty && incomingById[low] == nil && identifierReferenced(item.key, in: computeBody)
        }
        guard hasOmittedReferencedExisting else {
            return renderControlsYAML(incoming)
        }
        // Upsert incoming controls by id while keeping existing referenced controls intact.
        var out = ["controls:"]
        var emittedIds = Set<String>()
        for item in existingItems {
            let low = item.key.lowercased()
            if let replacement = incomingById[low] {
                out.append(contentsOf: renderControlsYAML([replacement]).dropFirst())
                emittedIds.insert(low)
            } else {
                out.append(contentsOf: item.lines)
                if !low.isEmpty { emittedIds.insert(low) }
            }
        }
        for entry in incomingOrder where entry.id.isEmpty || !emittedIds.contains(entry.id) {
            out.append(contentsOf: renderControlsYAML([entry.val]).dropFirst())
            if !entry.id.isEmpty { emittedIds.insert(entry.id) }
        }
        return out
    }

    private static func mergePresetSection(
        existingLines: [String],
        incoming: [ToolJSONValue]
    ) -> [String] {
        let existingItems = splitYAMLSectionItems(existingLines, keyField: "label")
        guard !existingItems.isEmpty else { return renderPresetsYAML(incoming) }
        var incomingByLabel: [String: ToolJSONValue] = [:]
        var incomingOrder: [(label: String, val: ToolJSONValue)] = []
        for pr in incoming {
            guard case .object(let obj) = pr else { continue }
            let lbl = (obj["label"]?.stringValue ?? obj["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let low = lbl.lowercased()
            incomingOrder.append((low, pr))
            if !low.isEmpty { incomingByLabel[low] = pr }
        }
        let existingLabels = Set(existingItems.map { $0.key.lowercased() }.filter { !$0.isEmpty })
        let incomingLabels = Set(incomingByLabel.keys)
        // If caller supplied a strict subset/additive preset (new label(s) without repeating existing ones), upsert.
        let isAdditive = !existingLabels.isEmpty && !incomingLabels.isEmpty && existingLabels.isDisjoint(with: incomingLabels)
        guard isAdditive else {
            return renderPresetsYAML(incoming)
        }
        var out = ["presets:"]
        var emitted = Set<String>()
        for item in existingItems {
            let low = item.key.lowercased()
            if let repl = incomingByLabel[low] {
                out.append(contentsOf: renderPresetsYAML([repl]).dropFirst())
                emitted.insert(low)
            } else {
                out.append(contentsOf: item.lines)
                if !low.isEmpty { emitted.insert(low) }
            }
        }
        for entry in incomingOrder where entry.label.isEmpty || !emitted.contains(entry.label) {
            out.append(contentsOf: renderPresetsYAML([entry.val]).dropFirst())
            if !entry.label.isEmpty { emitted.insert(entry.label) }
        }
        return out
    }

    private static func yamlStringScalar(_ raw: String) -> String {
        let s = raw.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ")
        let needsQuote = s.isEmpty || s.hasPrefix(" ") || s.hasSuffix(" ")
            || s.contains(":") || s.contains("#") || s.contains("\"") || s.contains("'")
            || s.hasPrefix("$") || s.hasPrefix("%") || s.hasPrefix("-") || s.hasPrefix("[") || s.hasPrefix("{")
        if needsQuote {
            let escaped = s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }
        return s
    }

    private static func yamlToolValue(_ v: ToolJSONValue) -> String {
        switch v {
        case .string(let s): return yamlStringScalar(s)
        case .number(let n):
            if n.isFinite && n.rounded() == n && abs(n) < 9e15 { return String(Int64(n)) }
            return String(n)
        case .rawNumber(let s): return s
        case .bool(let b): return b ? "true" : "false"
        case .array, .object: return v.toCompactJSONString()
        case .null: return "null"
        }
    }

    static func applyEdits(_ source: String, edits: [Edit]) throws -> String {
        var current = source.replacingOccurrences(of: "\r\n", with: "\n")
        for (idx, edit) in edits.enumerated() {
            let needle = edit.oldString.replacingOccurrences(of: "\r\n", with: "\n")
            let repl = edit.newString.replacingOccurrences(of: "\r\n", with: "\n")
            guard !needle.isEmpty else {
                throw StoreError.patchFailed("Edit \(idx + 1): old_string must not be empty.")
            }
            if let range = current.range(of: needle) {
                if current.range(of: needle, range: range.upperBound..<current.endIndex) != nil {
                    throw StoreError.patchFailed("Edit \(idx + 1): old_string matched multiple places. Include one more line of surrounding context.")
                }
                current.replaceSubrange(range, with: repl)
                continue
            }
            // Tier 2 & 3: Whitespace-tolerant and quote-normalized line match fallbacks for small models.
            var srcLines = current.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            func findLineHits(_ needles: [String], _ norm: (String) -> String) -> [Int] {
                var out: [Int] = []
                guard !needles.isEmpty, needles.count <= srcLines.count else { return out }
                for r in 0...(srcLines.count - needles.count) {
                    var ok = true
                    for k in 0..<needles.count {
                        if norm(srcLines[r + k]) != needles[k] {
                            ok = false
                            break
                        }
                    }
                    if ok { out.append(r) }
                }
                return out
            }
            let trimWS: (String) -> String = { $0.trimmingCharacters(in: .whitespaces) }
            let rawNeedles = needle.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).map(trimWS)
            var matchLen = rawNeedles.count
            var hits = findLineHits(rawNeedles, trimWS)

            // Tier 2b: Retry after stripping stray leading/trailing blank lines on old_string.
            let edgeTrimmed = needle.trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
            if hits.isEmpty, !edgeTrimmed.isEmpty, edgeTrimmed != needle {
                let edgeNeedles = edgeTrimmed.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).map(trimWS)
                let edgeHits = findLineHits(edgeNeedles, trimWS)
                if !edgeHits.isEmpty {
                    hits = edgeHits
                    matchLen = edgeNeedles.count
                }
            }

            // Tier 3: Collapsed internal whitespace + single/double quote normalization (unique match only).
            if hits.isEmpty, !edgeTrimmed.isEmpty {
                let fuzzyNorm: (String) -> String = { line in
                    let parts = line.trimmingCharacters(in: .whitespaces).split(whereSeparator: { $0 == " " || $0 == "\t" })
                    return parts.joined(separator: " ").replacingOccurrences(of: "'", with: "\"")
                }
                let fuzzyNeedles = edgeTrimmed.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).map(fuzzyNorm)
                let fuzzyHits = findLineHits(fuzzyNeedles, fuzzyNorm)
                if fuzzyHits.count == 1 {
                    hits = fuzzyHits
                    matchLen = fuzzyNeedles.count
                }
            }

            if hits.count == 1 {
                let start = hits[0]
                let replLines = repl.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                srcLines.replaceSubrange(start..<(start + matchLen), with: replLines)
                current = srcLines.joined(separator: "\n")
                continue
            }
            if hits.count > 1 {
                throw StoreError.patchFailed("Edit \(idx + 1): old_string matched \(hits.count) blocks after trimming whitespace. Add surrounding context.")
            }
            let hint = Self.nearestLinesHint(srcLines: srcLines, needle: needle)
            throw StoreError.patchFailed("Edit \(idx + 1): old_string not found in current scratchpad.\(hint)")
        }
        return current
    }

    private static func nearestLinesHint(srcLines: [String], needle: String) -> String {
        let words = needle
            .lowercased()
            .split { !($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_")) }
            .map(String.init)
            .filter { $0.count >= 3 }
        guard !words.isEmpty else { return "" }
        var bestIdx = -1
        var bestScore = 0
        for (i, line) in srcLines.enumerated() {
            let low = line.lowercased()
            var score = 0
            for w in words where low.contains(w) { score += 1 }
            if score > bestScore {
                bestScore = score
                bestIdx = i
            }
        }
        guard bestIdx >= 0, bestScore >= 1 else { return "" }
        let lo = max(0, bestIdx - 1)
        let hi = min(srcLines.count - 1, bestIdx + 1)
        let snippet = (lo...hi).map { "L\($0 + 1): \(String(srcLines[$0].prefix(120)))" }.joined(separator: "\n")
        return " Closest lines:\n\(snippet)"
    }

    /// Strict lookup validator so traversal/punctuation IDs (like `../` or `!!!`) never coerce to `"sketch"`.
    /// Normalizes safe ASCII underscores to hyphens so `compound_calculator` matches `compound-calculator`.
    static func validatedLookupId(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "_", with: "-")
        guard !s.isEmpty, s.count <= 48, !reservedIds.contains(s) else { return nil }
        guard let first = s.first, let last = s.last,
              first.isASCII && (first.isLetter || first.isNumber),
              last.isASCII && (last.isLetter || last.isNumber)
        else { return nil }
        for ch in s {
            guard ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-") else { return nil }
        }
        return s
    }

    static func sanitizeId(_ raw: String) -> String {
        let lower = raw.lowercased()
        var out = ""
        var prevDash = false
        for ch in lower {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                out.append(ch)
                prevDash = false
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
            if out.count >= 48 { break }
        }
        while out.hasSuffix("-") { out.removeLast() }
        if out.isEmpty || reservedIds.contains(out) { return "sketch" }
        return out
    }

    private static func clampTitle(_ raw: String) -> String {
        let clean = raw.replacingOccurrences(of: #"[\r\n\t]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(clean.prefix(maxTitleChars))
    }

    private static func inferTitle(from content: String, kind: Kind) -> String {
        if kind == .canvas || kind == .app {
            for line in content.split(separator: "\n").prefix(12) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.lowercased().hasPrefix("title:") {
                    let t = trimmed.dropFirst(6).trimmingCharacters(in: .whitespacesAndNewlines)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    if !t.isEmpty { return String(t.prefix(64)) }
                }
            }
            return kind == .app ? "Interactive App" : "Canvas Sketch"
        }
        if let m = content.range(of: #"<h[12][^>]*>([^<]{2,60})</h[12]>"#, options: [.regularExpression, .caseInsensitive]) {
            let inner = content[m].replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !inner.isEmpty { return inner }
        }
        return kind == .svg ? "SVG Sketch" : "Interactive Sketch"
    }

    private static func lineCount(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return text.split(separator: "\n", omittingEmptySubsequences: false).count
    }

    private static func lineDiffCounts(before: String, after: String) -> (added: Int, removed: Int) {
        let bLines = before.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let aLines = after.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // Bound Myers diff to avoid O(N*M) CPU spikes on very large sketches.
        if bLines.count > maxMyersLines || aLines.count > maxMyersLines {
            return (max(0, aLines.count - bLines.count), max(0, bLines.count - aLines.count))
        }
        let diff = aLines.difference(from: bLines)
        var added = 0
        var removed = 0
        for change in diff {
            switch change {
            case .insert: added += 1
            case .remove: removed += 1
            }
        }
        return (added, removed)
    }

    private static func summarize(_ rec: Record) -> Summary {
        Summary(
            id: rec.id,
            title: rec.title,
            kind: rec.kind,
            version: rec.version,
            lines: lineCount(rec.content),
            bytes: rec.content.utf8.count,
            updatedAtISO: rec.updatedAtISO
        )
    }

    private static func isoNow() -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt.string(from: Date())
    }

    private func evictIfFullLocked() {
        while records.count >= Self.maxSketches {
            guard let oldest = records.values.min(by: { $0.updatedAtISO < $1.updatedAtISO }) else { break }
            records.removeValue(forKey: oldest.id)
            if let dir = storageDir {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(oldest.id).json"))
            }
        }
    }

    private static func ensureSecureDirectory(_ dir: URL) {
        let fm = FileManager.default
        #if os(Windows)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        #else
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        #endif
    }

    private func persistLocked(_ rec: Record) {
        guard let dir = storageDir else { return }
        let url = dir.appendingPathComponent("\(rec.id).json")
        do {
            let data = try JSONEncoder().encode(rec)
            try WorkspaceScope.writeAtomically(data, to: url)
            #if !os(Windows)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            #endif
        } catch {
            FileHandle.standardError.write(Data("warning: failed to persist scratchpad '\(rec.id)': \(error.localizedDescription)\n".utf8))
        }
    }

    private static func loadFromDisk(dir: URL) -> [String: Record] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .fileSizeKey]
        ) else {
            return [:]
        }
        var out: [String: Record] = [:]
        let decoder = JSONDecoder()
        let maxFileBytes = maxContentBytes * (maxVersionsPerSketch + 3)
        for url in files where url.pathExtension == "json" {
            let vals = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey])
            if vals?.isSymbolicLink == true { continue }
            if let sz = vals?.fileSize, sz > maxFileBytes { continue }
            let stem = url.deletingPathExtension().lastPathComponent
            guard let validStem = validatedLookupId(stem), validStem == stem else { continue }
            if let data = try? Data(contentsOf: url),
               let rec = try? decoder.decode(Record.self, from: data),
               rec.id == validStem
            {
                out[validStem] = rec
            }
        }
        return out
    }
}
