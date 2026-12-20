import Foundation

/// Persisted user preference for the optional dedicated working folder (`~/.config/desertant/workspace.json`).
enum WorkspaceConfig {
    struct Saved: Codable, Sendable, Equatable {
        let path: String
        let writable: Bool
    }

    static var file: URL {
        APIKey.file.deletingLastPathComponent().appendingPathComponent("workspace.json")
    }

    static var defaultFolderURL: URL {
        URL(fileURLWithPath: userHomeDirectory(), isDirectory: true).appendingPathComponent("DesertAnt", isDirectory: true)
    }

    static var defaultDisplayPath: String {
        #if os(Windows)
        return "~\\DesertAnt"
        #else
        return "~/DesertAnt"
        #endif
    }

    /// Expands `~`, `~/...`, `~\...`, and `%USERPROFILE%` consistently across macOS, Linux, and Windows.
    static func expandPath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        let home = userHomeDirectory()
        if trimmed == "~" {
            return home
        }
        if trimmed.hasPrefix("~/") || trimmed.hasPrefix("~\\") {
            let suffix = String(trimmed.dropFirst(2))
            return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(suffix).path
        }
        if trimmed.uppercased().hasPrefix("%USERPROFILE%") {
            let rest = String(trimmed.dropFirst("%USERPROFILE%".count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
            if rest.isEmpty { return home }
            return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(rest).path
        }
        return NSString(string: trimmed).expandingTildeInPath
    }

    static func load(from url: URL = file) -> Saved? {
        guard let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode(Saved.self, from: data),
              !saved.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return saved
    }

    @discardableResult
    static func save(
        path rawPath: String,
        writable: Bool = true,
        createIfMissing: Bool = true,
        to url: URL = file
    ) throws -> WorkspaceScope {
        let scope = try WorkspaceScope(directory: rawPath, writable: writable, createIfMissing: createIfMissing)
        let saved = Saved(path: scope.rootURL.path, writable: writable)
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(saved)
        try data.write(to: url, options: .atomic)
        return scope
    }

    static func clear(at url: URL = file) {
        try? FileManager.default.removeItem(at: url)
    }

    static func resolveForSession(
        explicitDir: String?,
        noDir: Bool = false,
        readOnly: Bool = false,
        configURL: URL = file
    ) throws -> WorkspaceScope? {
        if noDir { return nil }
        if let dir = explicitDir {
            return try WorkspaceScope(directory: dir, writable: !readOnly, createIfMissing: false)
        }
        guard let saved = load(from: configURL) else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: saved.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return try WorkspaceScope(directory: saved.path, writable: readOnly ? false : saved.writable, createIfMissing: false)
    }
}

/// Thread-safe holder so `da serve` picks up working folder changes made in the local web UI.
final class WorkspaceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var scope: WorkspaceScope?

    init(_ initial: WorkspaceScope?) {
        self.scope = initial
    }

    var current: WorkspaceScope? {
        lock.lock(); defer { lock.unlock() }
        return scope
    }

    func set(_ next: WorkspaceScope?) {
        lock.lock()
        scope = next
        lock.unlock()
    }
}

/// Opt-in single-folder sandbox for `--dir` / saved working folder tools and scoped specialist paths.
/// Resolves symlinks on every read and write and blocks secret/credential files by default.
struct WorkspaceScope: Sendable, Equatable {
    let rootURL: URL
    let displayName: String
    let writable: Bool

    static let maxListEntries = 120
    static let maxReadBytes = LLMFileAttachments.maxBytesPerFile
    static let maxWriteBytes = 512 * 1024
    static let maxSearchMatches = 40
    static let maxSearchFileBytes = 512 * 1024
    static let maxDepth = 4

    private static let ignoredDirectories: Set<String> = [
        ".git", ".hg", ".svn", "node_modules", ".build", "DerivedData",
        ".swiftpm", "__pycache__", ".venv", "venv", "target", ".next",
        ".ssh", ".aws", ".gnupg", ".kube", ".docker", ".azure", "gcloud",
    ]

    init(directory rawPath: String, writable: Bool = false, createIfMissing: Bool = false) throws {
        let expanded = WorkspaceConfig.expandPath(rawPath)
        let rawURL = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if !fm.fileExists(atPath: rawURL.path, isDirectory: &isDir) {
            if createIfMissing {
                try fm.createDirectory(at: rawURL, withIntermediateDirectories: true)
                isDir = true
            } else {
                throw RunError("Working folder not found: \(rawPath)")
            }
        }
        guard isDir.boolValue else {
            throw RunError("Working folder path is not a directory: \(rawPath)")
        }
        let canonicalPath = rawURL.resolvingSymlinksInPath().standardizedFileURL.path
        let canonical = URL(fileURLWithPath: canonicalPath, isDirectory: true)
        if writable {
            // Writes into the home folder itself (or above it) reach shell startup files and
            // login items, so a write tool there is one prompt injection away from running code.
            let home = URL(fileURLWithPath: userHomeDirectory(), isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
            let base = canonicalPath.hasSuffix("/") ? canonicalPath : canonicalPath + "/"
            if canonicalPath == home || Self.isFilesystemRoot(canonicalPath) || Self.isFilesystemRoot(expanded)
                || home.hasPrefix(base) {
                throw RunError("Writes are not allowed with the whole home folder as the working folder. Pick a subfolder such as \(WorkspaceConfig.defaultDisplayPath), or connect it read-only.")
            }
        }
        self.rootURL = canonical
        self.displayName = canonical.lastPathComponent.isEmpty ? canonical.path : canonical.lastPathComponent
        self.writable = writable
    }

    var modeLabel: String { writable ? "rw" : "ro" }

    var shortPath: String {
        let home = URL(fileURLWithPath: userHomeDirectory(), isDirectory: true).resolvingSymlinksInPath().path
        if rootURL.path == home { return "~" }
        #if os(Windows)
        let sep = "\\"
        #else
        let sep = "/"
        #endif
        if rootURL.path.hasPrefix(home + "/") || rootURL.path.hasPrefix(home + "\\") {
            let rel = String(rootURL.path.dropFirst(home.count + 1))
            return "~" + sep + rel
        }
        return rootURL.path
    }

    static func isDeniedPathComponent(_ name: String) -> Bool {
        let lower = name.lowercased()
        if ignoredDirectories.contains(name) || ignoredDirectories.contains(lower) {
            return true
        }
        if lower == ".env" || lower.hasPrefix(".env.") || lower == ".envrc" { return true }
        if lower == ".npmrc" || lower.hasPrefix(".netrc") || lower == ".pypirc" { return true }
        if lower == ".git-credentials" || lower == ".pgpass" || lower == ".htpasswd" { return true }
        if lower.hasPrefix("id_rsa") || lower.hasPrefix("id_ed25519") || lower.hasPrefix("id_ecdsa") || lower.hasPrefix("id_dsa") {
            return true
        }
        if lower.hasPrefix("credentials") || lower.hasPrefix("service-account") || lower.hasPrefix("secrets.") {
            return true
        }
        let secretSuffixes = [".pem", ".key", ".p12", ".pfx", ".p8", ".keystore", ".jks", ".kdbx", ".ppk"]
        if secretSuffixes.contains(where: { lower.hasSuffix($0) }) {
            return true
        }
        return false
    }

    /// True for a path that names its own location rather than one under the working folder.
    /// On Windows that includes drive paths (`C:\Users`, `C:/Users`) and UNC paths.
    static func isAbsolute(_ path: String) -> Bool {
        if path.hasPrefix("/") || path.hasPrefix("~") || path.uppercased().hasPrefix("%USERPROFILE%") {
            return true
        }
        #if os(Windows)
        if path.hasPrefix("\\") { return true }
        let chars = Array(path.prefix(3))
        if chars.count == 3, chars[0].isLetter, chars[1] == ":", chars[2] == "\\" || chars[2] == "/" {
            return true
        }
        #endif
        return false
    }

    /// True for `/`, and on Windows for a drive root such as `C:/` or `/D:/`.
    static func isFilesystemRoot(_ path: String) -> Bool {
        if path == "/" { return true }
        #if os(Windows)
        let bare = path.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return bare.isEmpty || (bare.count == 2 && bare.first?.isLetter == true && bare.last == ":")
        #else
        return false
        #endif
    }

    /// Resolves a relative or absolute path inside `rootURL`, blocking escapes and secrets.
    func resolve(_ rawPath: String) throws -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rootURL }

        let candidate: URL
        if Self.isAbsolute(trimmed) {
            let expanded = WorkspaceConfig.expandPath(trimmed)
            candidate = URL(fileURLWithPath: expanded).standardizedFileURL
        } else {
            candidate = rootURL.appendingPathComponent(trimmed).standardizedFileURL
        }

        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        try validateContainment(resolved, rawPath: rawPath)
        let rel = String(resolved.path.dropFirst(rootURL.path.count))
        if rel.split(whereSeparator: { $0 == "/" || $0 == "\\" }).contains(where: { $0.hasPrefix(".") }) {
            // Hidden folders hold credentials and tool config (.ssh, .config, .aws, shell history).
            throw RunError("Access denied: hidden files and folders in '\(displayName)' are not shared.")
        }
        return resolved
    }

    /// Resolves a write destination (whose parent directories may not exist yet) without allowing symlink escapes.
    func resolveForWrite(_ rawPath: String) throws -> URL {
        guard writable else {
            throw RunError("Folder '\(displayName)' is read-only. Enable writes in Settings or omit --read-only.")
        }
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "/" else {
            throw RunError("Specify a file path inside '\(displayName)' (for example: notes/summary.md).")
        }

        let candidate: URL
        if Self.isAbsolute(trimmed) {
            let expanded = WorkspaceConfig.expandPath(trimmed)
            candidate = URL(fileURLWithPath: expanded).standardizedFileURL
        } else {
            candidate = rootURL.appendingPathComponent(trimmed).standardizedFileURL
        }

        // Walk up until we find an existing ancestor (including dangling symlinks) and canonicalize it.
        let fm = FileManager.default
        var existing = candidate
        var trailing: [String] = []
        while !fm.fileExists(atPath: existing.path)
                && (try? fm.destinationOfSymbolicLink(atPath: existing.path)) == nil {
            let name = existing.lastPathComponent
            let parent = existing.deletingLastPathComponent()
            if parent.path == existing.path { break }
            trailing.insert(name, at: 0)
            existing = parent
        }
        // Follow a chain of links by hand: Foundation leaves a dangling link unresolved on
        // Linux, so a link to a dangling link would otherwise pass for a path inside.
        var hops = 0
        while hops < 32, let linkTarget = try? fm.destinationOfSymbolicLink(atPath: existing.path) {
            hops += 1
            if Self.isAbsolute(linkTarget) {
                existing = URL(fileURLWithPath: linkTarget).standardizedFileURL
            } else {
                existing = existing.deletingLastPathComponent().appendingPathComponent(linkTarget).standardizedFileURL
            }
            existing = existing.deletingLastPathComponent().resolvingSymlinksInPath()
                .appendingPathComponent(existing.lastPathComponent).standardizedFileURL
        }
        if hops == 32 {
            throw RunError("Too many symbolic links in '\(rawPath)'.")
        }
        var rebuilt = existing.resolvingSymlinksInPath().standardizedFileURL
        for part in trailing {
            rebuilt = rebuilt.appendingPathComponent(part)
        }
        rebuilt = rebuilt.standardizedFileURL

        guard rebuilt.path != rootURL.path else {
            throw RunError("Cannot overwrite the working folder itself; pass a file path.")
        }
        try validateContainment(rebuilt, rawPath: rawPath)
        let rel = String(rebuilt.path.dropFirst(rootURL.path.count))
        if rel.split(whereSeparator: { $0 == "/" || $0 == "\\" }).contains(where: { $0.hasPrefix(".") }) {
            // Hidden files hold tool config (.git/hooks, .vscode/tasks.json, .envrc) that can run code.
            throw RunError("Access denied: hidden files and folders in '\(displayName)' are read-only.")
        }
        return rebuilt
    }

    private func validateContainment(_ target: URL, rawPath: String) throws {
        let rootPath = rootURL.path
        let targetPath = target.path
        guard targetPath == rootPath || targetPath.hasPrefix(rootPath == "/" ? "/" : rootPath + "/") else {
            throw RunError("Access denied: '\(rawPath)' is outside the granted folder '\(displayName)'.")
        }
        if targetPath != rootPath {
            let rel = String(targetPath.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            for part in rel.split(separator: "/") {
                let s = String(part)
                if s == ".." || Self.isDeniedPathComponent(s) {
                    throw RunError("Access denied: '\(s)' is blocked by the workspace safety filter.")
                }
            }
        }
    }

    func relativePath(for url: URL) -> String {
        let rootPath = rootURL.path
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard path.hasPrefix(rootPath) else { return url.lastPathComponent }
        let trimmed = String(path.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.isEmpty ? "." : trimmed
    }

    /// The file a specialist tool may read for `rawPath`: an absolute path inside the uploads
    /// folder, or a path inside the working folder, where a relative path starts at its root.
    static func resolveMediaPath(_ rawPath: String, workspace: WorkspaceScope?, uploadsDir: URL) -> URL? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = WorkspaceConfig.expandPath(trimmed)
        if Self.isAbsolute(expanded) {
            let candidate = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL
            let uploads = uploadsDir.resolvingSymlinksInPath().standardizedFileURL.path
            if candidate.path.hasPrefix(uploads + "/") {
                return candidate
            }
        }
        return try? workspace?.resolve(trimmed)
    }

    static func isAllowedMediaPath(_ rawPath: String, workspace: WorkspaceScope?, uploadsDir: URL) -> Bool {
        resolveMediaPath(rawPath, workspace: workspace, uploadsDir: uploadsDir) != nil
    }

    // MARK: - Workspace Tools

    static func toolDefinitions(for workspace: WorkspaceScope) -> [ServeToolDefinition] {
        let scopeNote = "Scoped strictly inside '\(workspace.displayName)'."
        var defs: [ServeToolDefinition] = [
            ServeToolDefinition(
                name: "workspace_list_files",
                description: "List files in the user's working folder. \(scopeNote)",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "subdir": .object([
                            "type": .string("string"),
                            "description": .string("Optional relative subfolder to list. Defaults to root."),
                        ]),
                        "filter": .object([
                            "type": .string("string"),
                            "description": .string("Optional filename substring filter (case-insensitive)."),
                        ]),
                    ]),
                ])
            ),
            ServeToolDefinition(
                name: "workspace_read_file",
                description: "Read a UTF-8 text or code file from the user's working folder (up to 128 KB). \(scopeNote)",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "path": .object([
                            "type": .string("string"),
                            "description": .string("Relative file path inside the working folder."),
                        ]),
                    ]),
                    "required": .array([.string("path")]),
                ])
            ),
            ServeToolDefinition(
                name: "workspace_search_files",
                description: "Search UTF-8 text files inside the user's working folder for a query string. \(scopeNote)",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "query": .object([
                            "type": .string("string"),
                            "description": .string("Text to search for (case-insensitive)."),
                        ]),
                        "subdir": .object([
                            "type": .string("string"),
                            "description": .string("Optional relative subfolder to search within."),
                        ]),
                    ]),
                    "required": .array([.string("query")]),
                ])
            ),
        ]

        if workspace.writable {
            defs.append(
                ServeToolDefinition(
                    name: "workspace_write_file",
                    description: "Save a note, transcript, summary, or draft file into the user's working folder (up to 512 KB). \(scopeNote)",
                    parameters: .object([
                        "type": .string("object"),
                        "properties": .object([
                            "path": .object([
                                "type": .string("string"),
                                "description": .string("Relative file path inside the working folder, such as notes/summary.md."),
                            ]),
                            "content": .object([
                                "type": .string("string"),
                                "description": .string("UTF-8 text content to write."),
                            ]),
                            "append": .object([
                                "type": .string("boolean"),
                                "description": .string("Optional. When true, appends to an existing file instead of replacing it."),
                            ]),
                        ]),
                        "required": .array([.string("path"), .string("content")]),
                    ])
                )
            )
        }
        return defs
    }

    static func isWorkspaceTool(_ name: String) -> Bool {
        name == "workspace_list_files"
            || name == "workspace_read_file"
            || name == "workspace_search_files"
            || name == "workspace_write_file"
    }

    func execute(call: ParsedToolCall) -> ToolExecutionResult {
        let start = Date().timeIntervalSinceReferenceDate
        let ms = { (Date().timeIntervalSinceReferenceDate - start) * 1000.0 }

        do {
            switch call.name {
            case "workspace_list_files":
                let subdir = stringArg("subdir", in: call.arguments) ?? ""
                let filter = stringArg("filter", in: call.arguments)?.lowercased()
                let entries = try listFiles(subdir: subdir, filter: filter)
                struct ListPayload: Encodable {
                    let root: String
                    let writable: Bool
                    let count: Int
                    let truncated: Bool
                    let files: [FileEntry]
                }
                let truncated = entries.count >= Self.maxListEntries
                let payload = encodeJSON(ListPayload(root: displayName, writable: writable, count: entries.count, truncated: truncated, files: entries))
                return ToolExecutionResult(
                    toolName: call.name,
                    specialistID: call.name,
                    summary: "\(entries.count) \(entries.count == 1 ? "file" : "files") in \(displayName)",
                    jsonPayload: payload,
                    elapsedMs: ms(),
                    isError: false
                )

            case "workspace_read_file":
                guard let relPath = stringArg("path", in: call.arguments), !relPath.isEmpty else {
                    throw RunError("Missing required 'path' argument.")
                }
                let result = try readFile(path: relPath)
                struct ReadPayload: Encodable {
                    let path: String
                    let bytes: Int
                    let truncated: Bool
                    let content: String
                }
                let payload = encodeJSON(ReadPayload(
                    path: result.relativePath,
                    bytes: result.bytes,
                    truncated: result.truncated,
                    content: result.content
                ))
                let kb = max(1, (result.bytes + 512) / 1024)
                return ToolExecutionResult(
                    toolName: call.name,
                    specialistID: call.name,
                    summary: "\(result.relativePath) (\(kb) KB\(result.truncated ? ", truncated" : ""))",
                    jsonPayload: payload,
                    elapsedMs: ms(),
                    isError: false
                )

            case "workspace_search_files":
                guard let query = stringArg("query", in: call.arguments), !query.isEmpty else {
                    throw RunError("Missing required 'query' argument.")
                }
                let subdir = stringArg("subdir", in: call.arguments) ?? ""
                let matches = try searchFiles(query: query, subdir: subdir)
                struct SearchPayload: Encodable {
                    let query: String
                    let count: Int
                    let matches: [SearchMatch]
                }
                let payload = encodeJSON(SearchPayload(query: query, count: matches.count, matches: matches))
                return ToolExecutionResult(
                    toolName: call.name,
                    specialistID: call.name,
                    summary: "\(matches.count) \(matches.count == 1 ? "match" : "matches") for \"\(query)\"",
                    jsonPayload: payload,
                    elapsedMs: ms(),
                    isError: false
                )

            case "workspace_write_file":
                guard let relPath = stringArg("path", in: call.arguments), !relPath.isEmpty else {
                    throw RunError("Missing required 'path' argument.")
                }
                guard let content = stringArg("content", in: call.arguments) else {
                    throw RunError("Missing required 'content' argument.")
                }
                let append = boolArg("append", in: call.arguments) ?? false
                let result = try writeFile(path: relPath, content: content, append: append)
                struct WritePayload: Encodable {
                    let path: String
                    let bytes: Int
                    let created: Bool
                    let appended: Bool
                }
                let payload = encodeJSON(WritePayload(
                    path: result.relativePath,
                    bytes: result.bytes,
                    created: result.created,
                    appended: result.appended
                ))
                let verb = result.appended ? "appended" : (result.created ? "created" : "updated")
                return ToolExecutionResult(
                    toolName: call.name,
                    specialistID: call.name,
                    summary: "\(verb) \(result.relativePath) (\(result.bytes) bytes)",
                    jsonPayload: payload,
                    elapsedMs: ms(),
                    isError: false
                )

            default:
                throw RunError("Unknown workspace tool: \(call.name)")
            }
        } catch {
            let msg = "\(error)"
            struct ErrPayload: Encodable { let error: String }
            return ToolExecutionResult(
                toolName: call.name,
                specialistID: call.name,
                summary: msg,
                jsonPayload: encodeJSON(ErrPayload(error: msg)),
                elapsedMs: ms(),
                isError: true
            )
        }
    }

    struct FileEntry: Encodable, Equatable {
        let path: String
        let bytes: Int
        let kind: String
    }

    struct ReadResult: Equatable {
        let relativePath: String
        let bytes: Int
        let truncated: Bool
        let content: String
    }

    struct WriteResult: Equatable {
        let relativePath: String
        let bytes: Int
        let created: Bool
        let appended: Bool
    }

    struct SearchMatch: Encodable, Equatable {
        let path: String
        let line: Int
        let text: String
    }

    func listFiles(subdir: String = "", filter: String? = nil) throws -> [FileEntry] {
        let startURL = try resolve(subdir)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: startURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw RunError("Directory not found: \(subdir)")
        }

        var entries: [FileEntry] = []
        collectFiles(in: startURL, depth: 0, filter: filter, into: &entries)
        return entries.sorted { $0.path < $1.path }
    }

    /// Trims an incomplete trailing UTF-8 sequence created by slicing a byte buffer at a fixed cap.
    static func trimIncompleteUTF8Tail(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        var end = data.count
        var continuations = 0
        while end > 0 && continuations < 3 && (data[data.index(data.startIndex, offsetBy: end - 1)] & 0xC0) == 0x80 {
            end -= 1
            continuations += 1
        }
        guard end > 0 else { return data }
        let lead = data[data.index(data.startIndex, offsetBy: end - 1)]
        let expected: Int
        if lead < 0x80 { expected = 1 }
        else if (lead & 0xE0) == 0xC0 { expected = 2 }
        else if (lead & 0xF0) == 0xE0 { expected = 3 }
        else if (lead & 0xF8) == 0xF0 { expected = 4 }
        else { return data }
        let actual = continuations + 1
        return actual < expected ? data.prefix(end - 1) : data
    }

    func readFile(path rawPath: String) throws -> ReadResult {
        let url = try resolve(rawPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw RunError("File not found: \(rawPath)")
        }
        guard !isDir.boolValue else {
            throw RunError("'\(rawPath)' is a directory. Use workspace_list_files instead.")
        }
        let totalBytes = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int)
            ?? (try? (fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let rawChunk = (try handle.read(upToCount: Self.maxReadBytes + 1)) ?? Data()
        let truncated = rawChunk.count > Self.maxReadBytes
        let slice = truncated ? Self.trimIncompleteUTF8Tail(rawChunk.prefix(Self.maxReadBytes)) : rawChunk
        guard let text = String(data: slice, encoding: .utf8) else {
            throw RunError("'\(rawPath)' is binary and cannot be read as UTF-8 text. Use a specialist tool (for example desertant_voz or desertant_eye) if it is audio or an image.")
        }
        return ReadResult(relativePath: relativePath(for: url), bytes: totalBytes ?? rawChunk.count, truncated: truncated, content: text)
    }

    func writeFile(path rawPath: String, content: String, append: Bool = false) throws -> WriteResult {
        let url = try resolveForWrite(rawPath)
        let incoming = Data(content.utf8)
        guard incoming.count <= Self.maxWriteBytes else {
            throw RunError("File write exceeds the 512 KB limit.")
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let existed = fm.fileExists(atPath: url.path, isDirectory: &isDir)
        if existed && isDir.boolValue {
            throw RunError("'\(rawPath)' is a directory and cannot be overwritten.")
        }

        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        let finalData: Data
        if append && existed {
            if let existingSize = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue,
               existingSize + incoming.count > Self.maxWriteBytes {
                throw RunError("Appended file would exceed the 512 KB limit.")
            }
            let existing = try Data(contentsOf: url)
            guard existing.count + incoming.count <= Self.maxWriteBytes else {
                throw RunError("Appended file would exceed the 512 KB limit.")
            }
            var combined = existing
            combined.append(incoming)
            finalData = combined
        } else {
            finalData = incoming
        }
        try finalData.write(to: url, options: .atomic)
        return WriteResult(
            relativePath: relativePath(for: url),
            bytes: finalData.count,
            created: !existed,
            appended: append && existed
        )
    }

    func searchFiles(query: String, subdir: String = "") throws -> [SearchMatch] {
        let needle = query.lowercased()
        let files = try listFiles(subdir: subdir, filter: nil)
        var matches: [SearchMatch] = []
        for entry in files where entry.kind == "text" && entry.bytes <= Self.maxSearchFileBytes {
            if matches.count >= Self.maxSearchMatches { break }
            guard let url = try? resolve(entry.path),
                  let data = try? Data(contentsOf: url),
                  let text = String(data: data, encoding: .utf8) else { continue }
            var lineNum = 0
            for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
                lineNum += 1
                if rawLine.lowercased().contains(needle) {
                    let snippet = rawLine.trimmingCharacters(in: .whitespaces)
                    let clipped = snippet.count > 160 ? String(snippet.prefix(160)) + "..." : snippet
                    matches.append(SearchMatch(path: entry.path, line: lineNum, text: clipped))
                    if matches.count >= Self.maxSearchMatches { break }
                }
            }
        }
        return matches
    }

    private func collectFiles(in dir: URL, depth: Int, filter: String?, into out: inout [FileEntry]) {
        guard depth <= Self.maxDepth, out.count < Self.maxListEntries else { return }
        let fm = FileManager.default
        // Names only: on Windows, reading properties up front fails the whole listing on one broken link.
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }

        for name in names.sorted() {
            if out.count >= Self.maxListEntries { break }
            let item = dir.appendingPathComponent(name)
            if name.hasPrefix(".") || Self.isDeniedPathComponent(name) { continue }
            guard let resolved = try? resolve(item.path), fm.fileExists(atPath: resolved.path) else { continue }
            let vals = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if vals?.isDirectory == true {
                collectFiles(in: resolved, depth: depth + 1, filter: filter, into: &out)
                continue
            }
            let rel = relativePath(for: resolved)
            if let filter, !filter.isEmpty, !rel.lowercased().contains(filter) { continue }
            let size = vals?.fileSize ?? 0
            out.append(FileEntry(path: rel, bytes: size, kind: Self.classifyKind(ext: resolved.pathExtension.lowercased())))
        }
    }

    static func classifyKind(ext: String) -> String {
        switch ext {
        case "png", "jpg", "jpeg", "webp", "gif", "heic":
            return "image"
        case "wav", "mp3", "m4a", "flac", "ogg", "aac", "aiff":
            return "audio"
        case "mp4", "mov", "mkv", "webm", "m4v":
            return "video"
        case "txt", "md", "markdown", "swift", "py", "ts", "tsx", "js", "jsx", "mjs",
             "json", "yaml", "yml", "toml", "csv", "html", "css", "sql", "sh", "zsh",
             "rs", "go", "kt", "java", "c", "h", "cpp", "hpp", "xml", "log":
            return "text"
        default:
            return "file"
        }
    }

    private func stringArg(_ key: String, in args: ToolJSONValue) -> String? {
        guard case .object(let dict) = args, case .string(let s) = dict[key] else { return nil }
        return s
    }

    private func boolArg(_ key: String, in args: ToolJSONValue) -> Bool? {
        guard case .object(let dict) = args, case .bool(let b) = dict[key] else { return nil }
        return b
    }

    private func encodeJSON<T: Encodable>(_ value: T) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(value), let s = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return s
    }
}
