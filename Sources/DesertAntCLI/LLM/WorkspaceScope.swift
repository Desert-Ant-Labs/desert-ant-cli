import Foundation

/// Persisted user preference for the optional dedicated working folder (`~/.config/desertant/workspace.json`).
enum WorkspaceConfig {
    struct Saved: Codable, Sendable, Equatable {
        let path: String
        let writable: Bool
    }

    struct RecentFolder: Codable, Sendable, Equatable {
        let displayName: String
        let path: String
        let isCurrent: Bool
    }

    static var file: URL {
        APIKey.file.deletingLastPathComponent().appendingPathComponent("workspace.json")
    }

    static var recentFile: URL {
        APIKey.file.deletingLastPathComponent().appendingPathComponent("recent-workspaces.json")
    }

    private static let maxRecentFolders = 8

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
        let recentURL = url.deletingLastPathComponent().appendingPathComponent("recent-workspaces.json")
        recordRecent(path: scope.rootURL.path, to: recentURL)
        return scope
    }

    static func recordRecent(path rawPath: String, to url: URL = recentFile) {
        let canonical = URL(fileURLWithPath: expandPath(rawPath), isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL.path
        guard !canonical.isEmpty else { return }
        var list = loadRecentPaths(from: url)
        let key = WorkspaceScope.normalizedPathKey(canonical)
        list.removeAll { WorkspaceScope.normalizedPathKey($0) == key }
        list.insert(canonical, at: 0)
        if list.count > maxRecentFolders {
            list = Array(list.prefix(maxRecentFolders))
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func loadRecentPaths(from url: URL = recentFile) -> [String] {
        guard let data = try? Data(contentsOf: url),
              let paths = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return paths.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Returns existing recent working folders (deduplicated, newest first) for quick switching.
    static func recentFolders(
        current: WorkspaceScope? = nil,
        extraPaths: [String] = [],
        recentURL: URL = recentFile,
        limit: Int = 6
    ) -> [RecentFolder] {
        let fm = FileManager.default
        let currentKey = current.map { WorkspaceScope.normalizedPathKey($0.rootURL.path) }
        var seen: Set<String> = []
        var candidates: [String] = []
        if let current {
            candidates.append(current.rootURL.path)
        }
        candidates.append(contentsOf: loadRecentPaths(from: recentURL))
        candidates.append(contentsOf: extraPaths)
        if fm.fileExists(atPath: defaultFolderURL.path) {
            candidates.append(defaultFolderURL.path)
        }

        var result: [RecentFolder] = []
        for raw in candidates {
            let expanded = expandPath(raw)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            let canonical = URL(fileURLWithPath: expanded, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
            let key = WorkspaceScope.normalizedPathKey(canonical.path)
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            let name = canonical.lastPathComponent.isEmpty ? canonical.path : canonical.lastPathComponent
            result.append(RecentFolder(
                displayName: name,
                path: NativeFilePicker.formatDisplayPath(canonical.path),
                isCurrent: currentKey == key
            ))
            if result.count >= limit { break }
        }
        return result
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
    /// Serializes all workspace disk mutations (`save`, `apply`, `revert`, `restore`, `agents/init`).
    let mutationLock = NSLock()
    private var scope: WorkspaceScope?
    let planStore: WorkspacePlanStore
    let commandPlans = WorkspaceRunner.PlanStore()
    let scratchpad = ScratchpadStore()

    init(_ initial: WorkspaceScope?) {
        self.scope = initial
        self.planStore = WorkspacePlanStore(workspace: initial)
    }

    var current: WorkspaceScope? {
        lock.lock(); defer { lock.unlock() }
        return scope
    }

    func snapshot() -> (scope: WorkspaceScope?, planStore: WorkspacePlanStore) {
        lock.lock(); defer { lock.unlock() }
        return (scope, planStore)
    }

    func set(_ next: WorkspaceScope?) {
        lock.lock()
        let changed = scope?.rootURL != next?.rootURL || scope?.writable != next?.writable
        scope = next
        if changed {
            planStore.rebind(to: next)
            commandPlans.clear()
        }
        lock.unlock()
    }
}

/// Opt-in single-folder sandbox for `--dir` / saved working folder tools and scoped specialist paths.
/// Resolves symlinks on every read and write and blocks secret/credential files by default.
struct WorkspaceScope: Sendable, Equatable {
    let rootURL: URL
    let displayName: String
    let writable: Bool
    /// Private state directory outside the workspace root storing backups (`history/`) and line locks (`locks.json`).
    let stateDirectory: URL

    static let maxListEntries = 250
    static let maxReadBytes = 50 * 1024
    static let maxReadLines = 2000
    static let maxStreamFileBytes = 64 * 1024 * 1024
    static let maxOutlineBytes = 4 * 1024 * 1024
    static let maxEditBytes = 4 * 1024 * 1024
    static let maxWriteBytes = 2 * 1024 * 1024
    static let maxSearchMatches = 40
    static let maxSearchFileBytes = 2 * 1024 * 1024
    static let maxDepth = 12

    private static let ignoredDirectories: Set<String> = [
        ".git", ".hg", ".svn", "node_modules", ".build", "DerivedData",
        ".swiftpm", "__pycache__", ".venv", "venv", "target", ".next",
        ".ssh", ".aws", ".gnupg", ".kube", ".docker", ".azure", "gcloud",
    ]

    init(
        directory rawPath: String,
        writable: Bool = false,
        createIfMissing: Bool = false,
        stateDirectory: URL? = nil
    ) throws {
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
            let normCanon = Self.normalizedPathKey(canonicalPath)
            let normHome = Self.normalizedPathKey(home)
            let base = normCanon.hasSuffix("/") ? normCanon : normCanon + "/"
            if normCanon == normHome || Self.isFilesystemRoot(canonicalPath) || Self.isFilesystemRoot(expanded)
                || normHome.hasPrefix(base) {
                throw RunError("Writes are not allowed with the whole home folder as the working folder. Pick a subfolder such as \(WorkspaceConfig.defaultDisplayPath), or connect it read-only.")
            }
        }
        self.rootURL = canonical
        self.displayName = canonical.lastPathComponent.isEmpty ? canonical.path : canonical.lastPathComponent
        self.writable = writable
        self.stateDirectory = stateDirectory ?? WorkspaceStateDirectory.url(for: canonical)
    }

    /// Writes `data` atomically to `url` while preserving existing POSIX file permissions if present.
    static func writeAtomically(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        #if !os(Windows)
        let existingMode = (try? fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
        #endif
        try data.write(to: url, options: .atomic)
        #if !os(Windows)
        if let mode = existingMode {
            try? fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        #endif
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

    /// Normalizes paths for equality/prefix comparisons (case-insensitive on APFS/NTFS, `/` separators).
    static func normalizedPathKey(_ path: String) -> String {
        var s = path.replacingOccurrences(of: "\\", with: "/")
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        #if os(macOS) || os(Windows)
        return s.lowercased()
        #else
        return s
        #endif
    }

    /// Reads at most `maxBytes` from `url` without loading arbitrarily large files into memory.
    /// Rejects named pipes (FIFOs), sockets, and devices so opening never blocks indefinitely.
    static func readBounded(from url: URL, maxBytes: Int, limitLabel: String) throws -> Data {
        if let vals = try? url.resourceValues(forKeys: [.isRegularFileKey]),
           vals.isRegularFile != true {
            throw RunError("'\(url.lastPathComponent)' is not a regular file.")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = (try handle.read(upToCount: maxBytes + 1)) ?? Data()
        guard data.count <= maxBytes else {
            throw RunError("File exceeds the \(limitLabel) limit.")
        }
        return data
    }

    /// True for a path that names its own location rather than one under the working folder.
    /// On Windows that includes drive paths (`C:\Users`, `C:/Users`, `C:rel`) and UNC paths.
    static func isAbsolute(_ path: String) -> Bool {
        if path.hasPrefix("/") || path.hasPrefix("~") || path.uppercased().hasPrefix("%USERPROFILE%") {
            return true
        }
        #if os(Windows)
        if path.hasPrefix("\\") { return true }
        let chars = Array(path.prefix(2))
        if chars.count == 2, chars[0].isASCII, chars[0].isLetter, chars[1] == ":" {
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
        guard !rawPath.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw RunError("Invalid file path.")
        }
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rootURL }

        let candidate: URL
        if Self.isAbsolute(trimmed) {
            let expanded = WorkspaceConfig.expandPath(trimmed)
            candidate = URL(fileURLWithPath: expanded).standardizedFileURL
        } else {
            candidate = rootURL.appendingPathComponent(trimmed).standardizedFileURL
        }

        var resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        #if os(macOS)
        if let canonical = (try? resolved.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath {
            resolved = URL(fileURLWithPath: canonical).standardizedFileURL
        }
        #endif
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
        guard !rawPath.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw RunError("Invalid file path.")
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
        func splitExistingAncestor(_ start: URL, into trailing: inout [String]) -> URL {
            var cur = start
            while !fm.fileExists(atPath: cur.path)
                    && (try? fm.destinationOfSymbolicLink(atPath: cur.path)) == nil {
                let name = cur.lastPathComponent
                let parent = cur.deletingLastPathComponent()
                if parent.path == cur.path { break }
                trailing.insert(name, at: 0)
                cur = parent
            }
            return cur
        }
        var trailing: [String] = []
        var existing = splitExistingAncestor(candidate, into: &trailing)
        // Follow a chain of links by hand: Foundation leaves a dangling link unresolved on
        // Linux, so a link to a dangling link (or through an intermediate workspace symlink)
        // must re-walk ancestors on each hop.
        var hops = 0
        while hops < 32, let linkTarget = try? fm.destinationOfSymbolicLink(atPath: existing.path) {
            hops += 1
            if Self.isAbsolute(linkTarget) {
                existing = URL(fileURLWithPath: linkTarget).standardizedFileURL
            } else {
                existing = existing.deletingLastPathComponent().appendingPathComponent(linkTarget).standardizedFileURL
            }
            existing = splitExistingAncestor(existing, into: &trailing)
            existing = existing.deletingLastPathComponent().resolvingSymlinksInPath()
                .appendingPathComponent(existing.lastPathComponent).standardizedFileURL
        }
        if hops == 32 {
            throw RunError("Too many symbolic links in '\(rawPath)'.")
        }
        var rebuilt = existing.resolvingSymlinksInPath().standardizedFileURL
        #if os(macOS)
        if let canonical = (try? rebuilt.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath {
            rebuilt = URL(fileURLWithPath: canonical).standardizedFileURL
        }
        #endif
        for part in trailing {
            rebuilt = rebuilt.appendingPathComponent(part)
        }
        rebuilt = rebuilt.standardizedFileURL

        guard Self.normalizedPathKey(rebuilt.path) != Self.normalizedPathKey(rootURL.path) else {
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
        let normRoot = Self.normalizedPathKey(rootURL.path)
        let normTarget = Self.normalizedPathKey(target.path)
        let rootPrefix = normRoot == "/" ? "/" : normRoot + "/"
        guard normTarget == normRoot || normTarget.hasPrefix(rootPrefix) else {
            throw RunError("Access denied: '\(rawPath)' is outside the granted folder '\(displayName)'.")
        }
        if normTarget != normRoot {
            let rel = String(target.path.dropFirst(rootURL.path.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
            for part in rel.split(whereSeparator: { $0 == "/" || $0 == "\\" }) {
                let s = String(part)
                #if os(Windows)
                if s.contains(":") || s.hasSuffix(".") || s.hasSuffix(" ") {
                    throw RunError("Access denied: '\(s)' is blocked by the workspace safety filter.")
                }
                #endif
                if s == ".." || Self.isDeniedPathComponent(s) {
                    throw RunError("Access denied: '\(s)' is blocked by the workspace safety filter.")
                }
            }
        }
    }

    func relativePath(for url: URL) -> String {
        let normRoot = Self.normalizedPathKey(rootURL.path)
        let resolvedPath = url.resolvingSymlinksInPath().standardizedFileURL.path
            .replacingOccurrences(of: "\\", with: "/")
        let normPath = Self.normalizedPathKey(resolvedPath)
        let prefix = normRoot == "/" ? "/" : normRoot + "/"
        if normPath == normRoot { return "." }
        guard normPath.hasPrefix(prefix) else { return url.lastPathComponent }
        let trimmed = String(resolvedPath.dropFirst(normRoot.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        return trimmed.isEmpty ? "." : trimmed
    }

    /// Canonicalizes an explicitly attached local file path for read-only tool allowlisting.
    /// Rejects directories and denied secret filenames so attaching one file never exposes siblings or secrets.
    /// When `requireExtensions` is provided, the symlink-resolved target must also match one of those lowercase
    /// extensions (closing symlink-to-non-image bypasses such as `fake.png -> /etc/passwd`).
    static func canonicalAllowedFilePath(
        _ rawPath: String,
        requireExtensions: Set<String>? = nil
    ) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = WorkspaceConfig.expandPath(trimmed)
        let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        guard !isDeniedPathComponent(url.lastPathComponent) else { return nil }
        if let exts = requireExtensions {
            let ext = url.pathExtension.lowercased()
            guard !ext.isEmpty, exts.contains(ext) else { return nil }
        }
        return normalizedPathKey(url.path)
    }

    /// The file a specialist tool may read for `rawPath`: an absolute path inside the uploads
    /// folder, an explicitly attached file in `allowedFiles`, or a path inside the working folder,
    /// where a relative path starts at its root.
    static func resolveMediaPath(
        _ rawPath: String,
        workspace: WorkspaceScope?,
        uploadsDir: URL,
        allowedFiles: Set<String> = []
    ) -> URL? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = WorkspaceConfig.expandPath(trimmed)
        if Self.isAbsolute(expanded) {
            let candidate = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL
            let normUploads = normalizedPathKey(uploadsDir.resolvingSymlinksInPath().standardizedFileURL.path)
            let normCandidate = normalizedPathKey(candidate.path)
            let uploadsPrefix = normUploads == "/" ? "/" : normUploads + "/"
            if normCandidate.hasPrefix(uploadsPrefix) {
                return candidate
            }
            if !allowedFiles.isEmpty,
               !isDeniedPathComponent(candidate.lastPathComponent),
               allowedFiles.contains(normCandidate) {
                return candidate
            }
        }
        return try? workspace?.resolve(trimmed)
    }

    static func isAllowedMediaPath(
        _ rawPath: String,
        workspace: WorkspaceScope?,
        uploadsDir: URL,
        allowedFiles: Set<String> = []
    ) -> Bool {
        resolveMediaPath(rawPath, workspace: workspace, uploadsDir: uploadsDir, allowedFiles: allowedFiles) != nil
    }

    // MARK: - Workspace Tools

    static func toolDefinitions(for workspace: WorkspaceScope) -> [ServeToolDefinition] {
        var defs: [ServeToolDefinition] = [
            ServeToolDefinition(
                name: "workspace_list_files",
                description: "List or fuzzy-find files in '\(workspace.displayName)' (respects .gitignore, modified files first).",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "subdir": .object(["type": .string("string"), "description": .string("Relative subfolder.")]),
                        "filter": .object(["type": .string("string"), "description": .string("Fuzzy path query.")]),
                        "glob": .object(["type": .string("string"), "description": .string("Glob pattern (e.g. *.swift).")]),
                        "limit": .object(["type": .string("integer"), "description": .string("Max entries (default 250).")]),
                    ]),
                ])
            ),
            ServeToolDefinition(
                name: "workspace_read_file",
                description: "Read one UTF-8 file (path) or up to 8 files at once (paths[]) in '\(workspace.displayName)' with 1-based line numbers (use outline: true or offset/limit on large files).",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "path": .object(["type": .string("string"), "description": .string("Relative file path.")]),
                        "paths": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("string")]),
                            "description": .string("Batch-read up to 8 relative file paths in one call."),
                        ]),
                        "outline": .object(["type": .string("boolean"), "description": .string("Return headings/symbols/sections with locations.")]),
                        "section": .object(["type": .string("string"), "description": .string("Optional section, sheet/range, slide, or page range for rich documents (e.g. 'Q4!A1:D20', 'Slide 2', '1-5').")]),
                        "offset": .object(["type": .string("integer"), "description": .string("1-based start line or page/row offset.")]),
                        "limit": .object(["type": .string("integer"), "description": .string("Max lines.")]),
                        "line_numbers": .object(["type": .string("boolean"), "description": .string("Prefix line numbers (default true).")]),
                    ]),
                ])
            ),
            ServeToolDefinition(
                name: "workspace_search_files",
                description: "Search text, regex, or symbol definitions across '\(workspace.displayName)'.",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "query": .object(["type": .string("string"), "description": .string("Text, symbol, or regex.")]),
                        "subdir": .object(["type": .string("string"), "description": .string("Relative subfolder.")]),
                        "path": .object(["type": .string("string"), "description": .string("Single file path.")]),
                        "glob": .object(["type": .string("string"), "description": .string("Filename/path glob.")]),
                        "symbols": .object(["type": .string("boolean"), "description": .string("Definitions only.")]),
                        "regex": .object(["type": .string("boolean"), "description": .string("Treat query as regex.")]),
                        "case_sensitive": .object(["type": .string("boolean"), "description": .string("Exact case match.")]),
                        "files_only": .object(["type": .string("boolean"), "description": .string("Return file paths only.")]),
                        "context": .object(["type": .string("integer"), "description": .string("Context lines (0-3).")]),
                        "max_results": .object(["type": .string("integer"), "description": .string("Max matches (default 40).")]),
                    ]),
                    "required": .array([.string("query")]),
                ])
            ),
        ]

        if workspace.writable {
            defs.append(
                ServeToolDefinition(
                    name: "workspace_edit_file",
                    description: "Propose or apply targeted edits to an existing file in '\(workspace.displayName)' via old_text, start_line/end_line, heading, or edits[]. Shows diff for user approval.",
                    parameters: .object([
                        "type": .string("object"),
                        "properties": .object([
                            "path": .object(["type": .string("string"), "description": .string("Relative file path.")]),
                            "old_text": .object(["type": .string("string"), "description": .string("Exact unique text to replace.")]),
                            "new_text": .object(["type": .string("string"), "description": .string("Replacement text (empty to delete).")]),
                            "start_line": .object(["type": .string("integer"), "description": .string("1-based start line.")]),
                            "end_line": .object(["type": .string("integer"), "description": .string("1-based inclusive end line (start_line-1 to insert).")]),
                            "anchor": .object(["type": .string("string"), "description": .string("Optional 4-char anchor or start-line snippet.")]),
                            "heading": .object(["type": .string("string"), "description": .string("Markdown heading section to replace.")]),
                            "replace_all": .object(["type": .string("boolean"), "description": .string("Replace every match of old_text.")]),
                            "edits": .object([
                                "type": .string("array"),
                                "description": .string("Atomic sequential edits."),
                                "items": .object([
                                    "type": .string("object"),
                                    "properties": .object([
                                        "old_text": .object(["type": .string("string")]),
                                        "new_text": .object(["type": .string("string")]),
                                        "start_line": .object(["type": .string("integer")]),
                                        "end_line": .object(["type": .string("integer")]),
                                        "heading": .object(["type": .string("string")]),
                                        "anchor": .object(["type": .string("string")]),
                                        "replace_all": .object(["type": .string("boolean")]),
                                    ]),
                                    "required": .array([.string("new_text")]),
                                ]),
                            ]),
                        ]),
                        "required": .array([.string("path")]),
                    ])
                )
            )
            defs.append(
                ServeToolDefinition(
                    name: "workspace_write_file",
                    description: "Create, append, or overwrite a UTF-8 file in '\(workspace.displayName)' (prefer workspace_edit_file for existing files).",
                    parameters: .object([
                        "type": .string("object"),
                        "properties": .object([
                            "path": .object(["type": .string("string"), "description": .string("Relative file path.")]),
                            "content": .object(["type": .string("string"), "description": .string("UTF-8 content.")]),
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
        if workspace.writable {
            defs.append(AntCanvasBridge.renderReportToolDefinition(for: workspace))
        }
        if workspace.writable && DocumentWorkspaceBridge.workspaceHasRichDocuments(workspace) {
            defs.append(DocumentWorkspaceBridge.editToolDefinition(for: workspace))
        }
        if WorkspaceGit.isGitRepository(at: workspace.rootURL) {
            defs.append(WorkspaceGit.toolDefinition(for: workspace))
        }
        return defs
    }

    static func isWorkspaceTool(_ name: String) -> Bool {
        name == "workspace_list_files"
            || name == "workspace_read_file"
            || name == "workspace_search_files"
            || name == "workspace_edit_file"
            || name == "workspace_write_file"
            || name == AntCanvasBridge.renderReportToolName
            || name == DocumentWorkspaceBridge.editToolName
            || name == WorkspaceGit.toolName
    }

    static func isMutatingWorkspaceTool(_ name: String) -> Bool {
        name == "workspace_edit_file"
            || name == "workspace_write_file"
            || name == AntCanvasBridge.renderReportToolName
            || name == DocumentWorkspaceBridge.editToolName
    }

    func execute(call: ParsedToolCall, locks: WorkspaceLockStore? = nil, maxReadBytes: Int? = nil) -> ToolExecutionResult {
        let start = Date().timeIntervalSinceReferenceDate
        let ms = { (Date().timeIntervalSinceReferenceDate - start) * 1000.0 }
        let activeLocks = locks ?? WorkspaceLockStore(storageDirectory: stateDirectory)

        do {
            switch call.name {
            case "workspace_list_files":
                let subdir = stringArg("subdir", in: call.arguments)
                    ?? stringArg("path", in: call.arguments)
                    ?? stringArg("dir", in: call.arguments)
                    ?? stringArg("directory", in: call.arguments)
                    ?? ""
                let filter = stringArg("filter", in: call.arguments)
                let glob = stringArg("glob", in: call.arguments)
                let limit = max(1, min(1000, intArg("limit", in: call.arguments) ?? Self.maxListEntries))
                let listed = try listFilesDetailed(subdir: subdir, filter: filter, glob: glob, limit: limit)
                struct ListPayload: Encodable {
                    let root: String
                    let writable: Bool
                    let count: Int
                    let totalMatched: Int
                    let truncated: Bool
                    let topDirs: [WorkspaceSearch.DirectorySummary]?
                    let folders: [WorkspaceSearch.DirectorySummary]?
                    let files: [FileEntry]
                }
                let payload = encodeJSON(ListPayload(
                    root: displayName,
                    writable: writable,
                    count: listed.entries.count,
                    totalMatched: listed.totalMatched,
                    truncated: listed.truncated,
                    topDirs: listed.truncated || listed.topDirs.count > 1 ? listed.topDirs : nil,
                    folders: HarnessEngine.isHarnessEnabled ? listed.folders : nil,
                    files: listed.entries
                ))
                let summaryCount = listed.truncated ? "\(listed.entries.count) of \(listed.totalMatched)" : "\(listed.entries.count)"
                return ToolExecutionResult(
                    toolName: call.name,
                    specialistID: call.name,
                    summary: "\(summaryCount) \(listed.entries.count == 1 && !listed.truncated ? "file" : "files") in \(displayName)",
                    jsonPayload: payload,
                    elapsedMs: ms(),
                    isError: false
                )

            case "workspace_read_file":
                if case .object(let obj) = call.arguments,
                   case .array(let rawPaths) = obj["paths"] {
                    let batchPaths = rawPaths.compactMap { v -> String? in
                        guard case .string(let s) = v else { return nil }
                        let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        return clean.isEmpty ? nil : clean
                    }
                    if !batchPaths.isEmpty {
                        let cappedPaths = Array(batchPaths.prefix(8))
                        let wantNumbers = boolArg("line_numbers", in: call.arguments) ?? true
                        let totalCap = maxReadBytes.map { max(2048, min($0, Self.maxReadBytes)) } ?? Self.maxReadBytes
                        let perFileCap = max(1024, totalCap / max(1, cappedPaths.count))
                        struct BatchItem: Encodable {
                            let path: String
                            let startLine: Int?
                            let endLine: Int?
                            let totalLines: Int?
                            let returnedRange: String?
                            let totalUnits: Int?
                            let truncated: Bool?
                            let content: String?
                            let error: String?
                        }
                        struct BatchReadPayload: Encodable {
                            let batch: Bool
                            let count: Int
                            let files: [BatchItem]
                            let note: String?
                        }
                        var items: [BatchItem] = []
                        for p in cappedPaths {
                            do {
                                if let resolvedURL = try? resolve(p),
                                   DocumentWorkspaceBridge.isRichDocument(url: resolvedURL, workspaceRoot: rootURL) {
                                    var isDir: ObjCBool = false
                                    if FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir), !isDir.boolValue {
                                        let docRes = try DocumentWorkspaceBridge.readBatchItem(
                                            url: resolvedURL,
                                            relativePath: relativePath(for: resolvedURL),
                                            maxBytes: perFileCap,
                                            workspaceRoot: rootURL
                                        )
                                        items.append(BatchItem(
                                            path: docRes.path,
                                            startLine: nil,
                                            endLine: nil,
                                            totalLines: nil,
                                            returnedRange: docRes.returnedRange,
                                            totalUnits: docRes.totalUnits,
                                            truncated: docRes.truncated ? true : nil,
                                            content: docRes.content,
                                            error: nil
                                        ))
                                        continue
                                    }
                                }
                                let res = try readFile(path: p, offset: nil, limit: nil, maxBytes: perFileCap)
                                let text: String = {
                                    guard wantNumbers, !res.content.isEmpty, res.startLine > 0 else { return res.content }
                                    return WorkspaceDiff.formatNumbered(WorkspaceDiff.splitLines(res.content), startLine: res.startLine)
                                }()
                                items.append(BatchItem(
                                    path: res.relativePath,
                                    startLine: res.startLine,
                                    endLine: res.endLine,
                                    totalLines: res.totalLines,
                                    returnedRange: nil,
                                    totalUnits: nil,
                                    truncated: res.truncated ? true : nil,
                                    content: text,
                                    error: nil
                                ))
                            } catch {
                                items.append(BatchItem(
                                    path: p,
                                    startLine: nil,
                                    endLine: nil,
                                    totalLines: nil,
                                    returnedRange: nil,
                                    totalUnits: nil,
                                    truncated: nil,
                                    content: nil,
                                    error: "\(error)"
                                ))
                            }
                        }
                        let note = batchPaths.count > 8 ? "Showing first 8 of \(batchPaths.count) requested files." : nil
                        let payload = encodeJSON(BatchReadPayload(batch: true, count: items.count, files: items, note: note))
                        return ToolExecutionResult(
                            toolName: call.name,
                            specialistID: call.name,
                            summary: "read \(items.count) files",
                            jsonPayload: payload,
                            elapsedMs: ms(),
                            isError: items.allSatisfy { $0.error != nil }
                        )
                    }
                }
                guard let relPath = stringArg("path", in: call.arguments), !relPath.isEmpty else {
                    throw RunError("Missing required 'path' (or 'paths') argument.")
                }
                if let resolvedURL = try? resolve(relPath),
                   DocumentWorkspaceBridge.isRichDocument(url: resolvedURL, workspaceRoot: rootURL) {
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir), !isDir.boolValue {
                        return try DocumentWorkspaceBridge.executeReadOrOutline(
                            url: resolvedURL,
                            relativePath: relativePath(for: resolvedURL),
                            arguments: call.arguments,
                            maxReadBytes: maxReadBytes,
                            workspaceRoot: rootURL,
                            start: start
                        )
                    }
                }
                struct LockedRangeBrief: Encodable {
                    let startLine: Int
                    let endLine: Int
                    let label: String?
                    let preview: String
                }
                let wantOutline = boolArg("outline", in: call.arguments) ?? false
                if wantOutline {
                    let outlined = try outlineFile(path: relPath)
                    let fullContent = (try? readFile(path: relPath))?.content ?? ""
                    let stats = WorkspaceOutline.documentStats(for: fullContent)
                    let fileLocks = activeLocks.locks(for: outlined.relativePath, content: fullContent)
                    let lockedBriefs = fileLocks.map {
                        LockedRangeBrief(startLine: $0.startLine, endLine: $0.endLine, label: $0.label, preview: $0.anchorText)
                    }
                    let lockNote: String? = fileLocks.isEmpty ? nil :
                        "Protected content locks at \(fileLocks.map(\.rangeLabel).joined(separator: ", ")). Keep the locked text verbatim; you may freely write or edit around it and let it shift to new line numbers."
                    struct OutlinePayload: Encodable {
                        let path: String
                        let bytes: Int
                        let totalLines: Int
                        let wordCount: Int
                        let readingMinutes: Int
                        let outline: String
                        let lockedRanges: [LockedRangeBrief]?
                        let lockNote: String?
                    }
                    let formatted = WorkspaceOutline.format(outlined.entries, totalLines: outlined.totalLines)
                    let payload = encodeJSON(OutlinePayload(
                        path: outlined.relativePath,
                        bytes: outlined.bytes,
                        totalLines: outlined.totalLines,
                        wordCount: stats.words,
                        readingMinutes: stats.readingMinutes,
                        outline: formatted,
                        lockedRanges: lockedBriefs.isEmpty ? nil : lockedBriefs,
                        lockNote: lockNote
                    ))
                    return ToolExecutionResult(
                        toolName: call.name,
                        specialistID: call.name,
                        summary: "outline \(outlined.relativePath) (\(outlined.entries.count) items, \(outlined.totalLines) lines)",
                        jsonPayload: payload,
                        elapsedMs: ms(),
                        isError: false
                    )
                }
                let offset = intArg("offset", in: call.arguments)
                let limit = intArg("limit", in: call.arguments)
                let wantNumbers = boolArg("line_numbers", in: call.arguments) ?? true
                let effectiveMaxBytes = maxReadBytes.map { max(1024, min($0, Self.maxReadBytes)) } ?? Self.maxReadBytes
                let result = try readFile(path: relPath, offset: offset, limit: limit, maxBytes: effectiveMaxBytes)
                let lockContent: String
                if (offset != nil || limit != nil || result.truncated) && result.bytes <= 512 * 1024 {
                    lockContent = (try? readFile(path: relPath))?.content ?? result.content
                } else {
                    lockContent = result.content
                }
                let fileLocks = activeLocks.locks(for: result.relativePath, content: lockContent)
                let lockedBriefs = fileLocks.map {
                    LockedRangeBrief(startLine: $0.startLine, endLine: $0.endLine, label: $0.label, preview: $0.anchorText)
                }
                let lockNote: String? = fileLocks.isEmpty ? nil :
                    "Protected content locks at \(fileLocks.map(\.rangeLabel).joined(separator: ", ")). Keep the locked text verbatim; you may freely write or edit around it and let it shift to new line numbers."
                let stats = WorkspaceOutline.documentStats(for: result.content)
                let nextOffset: Int? = result.endLine < result.totalLines ? (result.endLine + 1) : nil
                let approxPrefix = result.estimatedTotalLines ? "~" : ""
                let continuationNote: String? = {
                    if let next = nextOffset {
                        if effectiveMaxBytes < Self.maxReadBytes && result.hitByteCap {
                            return "Showing lines \(result.startLine)-\(result.endLine) of \(approxPrefix)\(result.totalLines) (capped to fit remaining context). Pass offset=\(next) to continue reading, or pass outline=true / use workspace_search_files to jump to a section."
                        }
                        return "Showing lines \(result.startLine)-\(result.endLine) of \(approxPrefix)\(result.totalLines). Pass offset=\(next) to continue reading."
                    }
                    if result.hitByteCap {
                        if effectiveMaxBytes < Self.maxReadBytes {
                            return "Line \(result.startLine) was truncated to fit remaining context."
                        }
                        return "Line \(result.startLine) was truncated at the read size limit."
                    }
                    return nil
                }()
                let formattedContent: String = {
                    guard wantNumbers, !result.content.isEmpty, result.startLine > 0 else { return result.content }
                    let lines = WorkspaceDiff.splitLines(result.content)
                    return WorkspaceDiff.formatNumbered(lines, startLine: result.startLine)
                }()
                struct ReadPayload: Encodable {
                    let path: String
                    let bytes: Int
                    let totalLines: Int
                    let estimatedTotalLines: Bool?
                    let wordCount: Int
                    let startLine: Int
                    let endLine: Int
                    let truncated: Bool
                    let nextOffset: Int?
                    let note: String?
                    let content: String
                    let lockedRanges: [LockedRangeBrief]?
                    let lockNote: String?
                }
                let payload = encodeJSON(ReadPayload(
                    path: result.relativePath,
                    bytes: result.bytes,
                    totalLines: result.totalLines,
                    estimatedTotalLines: result.estimatedTotalLines ? true : nil,
                    wordCount: stats.words,
                    startLine: result.startLine,
                    endLine: result.endLine,
                    truncated: result.truncated,
                    nextOffset: nextOffset,
                    note: continuationNote,
                    content: formattedContent,
                    lockedRanges: lockedBriefs.isEmpty ? nil : lockedBriefs,
                    lockNote: lockNote
                ))
                let kb = max(1, (result.bytes + 512) / 1024)
                let rangeLabel = (offset != nil || limit != nil || result.truncated)
                    ? "lines \(result.startLine)-\(result.endLine) of \(approxPrefix)\(result.totalLines)"
                    : "\(kb) KB"
                return ToolExecutionResult(
                    toolName: call.name,
                    specialistID: call.name,
                    summary: "\(result.relativePath) (\(rangeLabel))",
                    jsonPayload: payload,
                    elapsedMs: ms(),
                    isError: false
                )

            case "workspace_search_files":
                guard let query = stringArg("query", in: call.arguments), !query.isEmpty else {
                    throw RunError("Missing required 'query' argument.")
                }
                let subdir = stringArg("subdir", in: call.arguments) ?? ""
                let singlePath = stringArg("path", in: call.arguments)
                let glob = stringArg("glob", in: call.arguments)
                let symbolsOnly = boolArg("symbols", in: call.arguments) ?? false
                let regex = boolArg("regex", in: call.arguments) ?? false
                let caseSensitive = boolArg("case_sensitive", in: call.arguments) ?? false
                let filesOnly = boolArg("files_only", in: call.arguments) ?? false
                let context = max(0, min(3, intArg("context", in: call.arguments) ?? 0))
                let maxResults = intArg("max_results", in: call.arguments) ?? Self.maxSearchMatches
                let response = try searchFilesDetailed(options: WorkspaceSearch.Options(
                    query: query,
                    subdir: subdir,
                    path: singlePath,
                    glob: glob,
                    regex: regex,
                    caseSensitive: caseSensitive,
                    filesOnly: filesOnly,
                    symbolsOnly: symbolsOnly,
                    contextLines: context,
                    maxResults: maxResults
                ))
                struct SearchPayload: Encodable {
                    let query: String
                    let count: Int
                    let truncated: Bool
                    let engine: String
                    let matches: [SearchMatch]
                }
                let payload = encodeJSON(SearchPayload(
                    query: query,
                    count: response.matches.count,
                    truncated: response.truncated,
                    engine: response.engine,
                    matches: response.matches
                ))
                let truncNote = response.truncated ? "+" : ""
                let noun = symbolsOnly
                    ? (response.matches.count == 1 && !response.truncated ? "symbol" : "symbols")
                    : (response.matches.count == 1 && !response.truncated ? "match" : "matches")
                return ToolExecutionResult(
                    toolName: call.name,
                    specialistID: call.name,
                    summary: "\(response.matches.count)\(truncNote) \(noun) for \"\(query)\"",
                    jsonPayload: payload,
                    elapsedMs: ms(),
                    isError: false
                )

            case WorkspaceGit.toolName:
                return WorkspaceGit.execute(call: call, in: self)

            case "workspace_edit_file":
                let plan = try planEdit(call: call, locks: activeLocks)
                return executePlannedMutation(.edit(plan), toolName: call.name, locks: activeLocks, start: start)

            case "workspace_write_file":
                let plan = try planWrite(call: call, locks: activeLocks)
                return executePlannedMutation(.write(plan), toolName: call.name, locks: activeLocks, start: start)

            case AntCanvasBridge.renderReportToolName:
                let plan = try planRenderReport(call: call, locks: activeLocks)
                return executePlannedMutation(.write(plan), toolName: call.name, locks: activeLocks, start: start)

            case DocumentWorkspaceBridge.editToolName:
                let plan = try DocumentWorkspaceBridge.planDocumentMutation(call: call, in: self, locks: activeLocks)
                return executePlannedMutation(.write(plan), toolName: call.name, locks: activeLocks, start: start)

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

    struct FileEntry: Encodable, Equatable, Sendable {
        let path: String
        let bytes: Int
        let kind: String
        let gitStatus: String?

        init(path: String, bytes: Int, kind: String, gitStatus: String? = nil) {
            self.path = path
            self.bytes = bytes
            self.kind = kind
            self.gitStatus = gitStatus
        }
    }

    struct ReadResult: Equatable, Sendable {
        let relativePath: String
        let bytes: Int
        let totalLines: Int
        let startLine: Int
        let endLine: Int
        let truncated: Bool
        let content: String
        let estimatedTotalLines: Bool
        let hitByteCap: Bool

        init(
            relativePath: String,
            bytes: Int,
            totalLines: Int,
            startLine: Int,
            endLine: Int,
            truncated: Bool,
            content: String,
            estimatedTotalLines: Bool = false,
            hitByteCap: Bool = false
        ) {
            self.relativePath = relativePath
            self.bytes = bytes
            self.totalLines = totalLines
            self.startLine = startLine
            self.endLine = endLine
            self.truncated = truncated
            self.content = content
            self.estimatedTotalLines = estimatedTotalLines
            self.hitByteCap = hitByteCap
        }
    }

    struct WriteResult: Equatable {
        let relativePath: String
        let bytes: Int
        let created: Bool
        let appended: Bool
    }

    struct OutlineResult: Equatable {
        let relativePath: String
        let bytes: Int
        let totalLines: Int
        let entries: [WorkspaceOutline.Entry]
    }

    enum EditTarget: Sendable, Equatable {
        case text(oldText: String, replaceAll: Bool)
        case lineRange(startLine: Int, endLine: Int, anchor: String?)
        case heading(String)
    }

    struct EditHunk: Sendable, Equatable {
        let target: EditTarget
        let newText: String

        init(oldText: String, newText: String, replaceAll: Bool = false) {
            self.target = .text(oldText: oldText, replaceAll: replaceAll)
            self.newText = newText
        }

        init(startLine: Int, endLine: Int, newText: String, anchor: String? = nil) {
            self.target = .lineRange(startLine: startLine, endLine: endLine, anchor: anchor)
            self.newText = newText
        }

        init(heading: String, newText: String) {
            self.target = .heading(heading)
            self.newText = newText
        }
    }

    struct EditResult: Equatable {
        let relativePath: String
        let bytes: Int
        let totalLines: Int
        let replacements: Int
        let addedLines: Int
        let removedLines: Int
        let matchedBy: String
        let contextWindow: String
    }

    struct PlannedEdit: Sendable {
        let url: URL
        let relativePath: String
        let originalBytes: Data
        let finalBytes: Data
        let totalLines: Int
        let replacements: Int
        let matchedBy: String
        let contextWindow: String
        let preview: WorkspaceDiff.Preview
        let touchedLocks: [WorkspaceLock]
        let protectedMatch: ProtectedPaths.Match?

        var action: ToolAction {
            var warnings = WorkspaceScope.lockWarningLines(for: touchedLocks)
            if let protectedMatch {
                warnings.append(ProtectedPaths.warningLine(for: protectedMatch, relativePath: relativePath))
            }
            let declineMsg = WorkspaceScope.lockDeclineMessage(path: relativePath, locks: touchedLocks)
            return ToolAction(
                kind: .write,
                tool: "workspace_edit_file",
                summary: "Edit \(relativePath) (\(preview.statsLabel))",
                scope: relativePath,
                previewLines: preview.lines,
                fullPreviewLines: preview.allLines,
                forcePrompt: !touchedLocks.isEmpty || protectedMatch != nil,
                warningLines: warnings,
                customDeclineMessage: declineMsg
            )
        }
    }

    struct PlannedWrite: Sendable {
        let url: URL
        let relativePath: String
        let existed: Bool
        let appended: Bool
        let originalBytes: Data?
        let finalBytes: Data
        let preview: WorkspaceDiff.Preview
        let touchedLocks: [WorkspaceLock]
        let protectedMatch: ProtectedPaths.Match?
        var toolNameOverride: String? = nil
        var summaryOverride: String? = nil
        var semanticDiffText: String? = nil
        var extensionID: String? = nil

        var action: ToolAction {
            let verb = appended ? "Append to" : (existed ? "Overwrite" : "Create")
            let detail = existed
                ? preview.statsLabel
                : "\(preview.statsLabel), \(finalBytes.count) bytes"
            var warnings = WorkspaceScope.lockWarningLines(for: touchedLocks)
            if let protectedMatch {
                warnings.append(ProtectedPaths.warningLine(for: protectedMatch, relativePath: relativePath))
            }
            let declineMsg = WorkspaceScope.lockDeclineMessage(path: relativePath, locks: touchedLocks)
            return ToolAction(
                kind: .write,
                tool: toolNameOverride ?? "workspace_write_file",
                summary: summaryOverride ?? "\(verb) \(relativePath) (\(detail))",
                scope: relativePath,
                previewLines: preview.lines,
                fullPreviewLines: preview.allLines,
                forcePrompt: !touchedLocks.isEmpty || protectedMatch != nil,
                warningLines: warnings,
                customDeclineMessage: declineMsg
            )
        }
    }

    static func lockWarningLines(for locks: [WorkspaceLock]) -> [String] {
        locks.map { item in
            let title = item.label ?? (item.anchorText.isEmpty ? "protected text" : "\"\(item.anchorText)\"")
            return "Touches locked \(item.rangeLabel): \(title)"
        }
    }

    static func lockDeclineMessage(path: String, locks: [WorkspaceLock]) -> String? {
        guard !locks.isEmpty else { return nil }
        let desc = locks.map { item in
            let quote = item.anchorText.isEmpty ? "" : " (\"\(item.anchorText)\")"
            return "\(item.rangeLabel)\(quote)"
        }.joined(separator: "; ")
        return "Blocked: \(desc) in '\(path)' is locked by the user. Keep locked lines untouched and revise your edit around them, or ask the user before changing locked text."
    }

    enum PlannedMutation: Sendable {
        case edit(PlannedEdit)
        case write(PlannedWrite)

        var action: ToolAction {
            switch self {
            case .edit(let plan): return plan.action
            case .write(let plan): return plan.action
            }
        }

        var touchedLocks: [WorkspaceLock] {
            switch self {
            case .edit(let plan): return plan.touchedLocks
            case .write(let plan): return plan.touchedLocks
            }
        }
    }

    func planMutation(for call: ParsedToolCall, locks: WorkspaceLockStore? = nil) throws -> PlannedMutation? {
        switch call.name {
        case "workspace_edit_file":
            return .edit(try planEdit(call: call, locks: locks))
        case "workspace_write_file":
            return .write(try planWrite(call: call, locks: locks))
        case AntCanvasBridge.renderReportToolName:
            return .write(try planRenderReport(call: call, locks: locks))
        case DocumentWorkspaceBridge.editToolName:
            return .write(try DocumentWorkspaceBridge.planDocumentMutation(call: call, in: self, locks: locks))
        default:
            return nil
        }
    }

    func executePlannedMutation(
        _ mutation: PlannedMutation,
        toolName: String,
        locks: WorkspaceLockStore? = nil,
        start: TimeInterval = Date().timeIntervalSinceReferenceDate
    ) -> ToolExecutionResult {
        let ms = { (Date().timeIntervalSinceReferenceDate - start) * 1000.0 }
        let activeLocks = locks ?? WorkspaceLockStore(storageDirectory: stateDirectory)
        do {
            switch mutation {
            case .edit(let plan):
                let result = try applyPlannedEdit(plan, locks: activeLocks)
                struct EditPayload: Encodable {
                    let path: String
                    let bytes: Int
                    let totalLines: Int
                    let replacements: Int
                    let addedLines: Int
                    let removedLines: Int
                    let matchedBy: String
                    let contextWindow: String
                    let words: Int?
                    let problems: [String]?
                }
                let after = String(decoding: plan.finalBytes, as: UTF8.self)
                let before = String(decoding: plan.originalBytes, as: UTF8.self)
                let problems = !HarnessEngine.isHarnessEnabled ? [] : WorkspaceFileValidators.newProblems(before: before, after: after, path: result.relativePath, workspaceRoot: rootURL)
                let words = !HarnessEngine.isHarnessEnabled ? nil : WorkspaceFileValidators.wordCount(after, path: result.relativePath)
                let payload = encodeJSON(EditPayload(
                    path: result.relativePath,
                    bytes: result.bytes,
                    totalLines: result.totalLines,
                    replacements: result.replacements,
                    addedLines: result.addedLines,
                    removedLines: result.removedLines,
                    matchedBy: result.matchedBy,
                    contextWindow: result.contextWindow,
                    words: words,
                    problems: problems.isEmpty ? nil : problems
                ))
                return ToolExecutionResult(
                    toolName: toolName,
                    specialistID: toolName,
                    summary: "edited \(result.relativePath) (\(plan.preview.statsLabel))",
                    jsonPayload: payload,
                    elapsedMs: ms(),
                    isError: false
                )

            case .write(let plan):
                let result = try applyPlannedWrite(plan, locks: activeLocks)
                if plan.toolNameOverride == DocumentWorkspaceBridge.editToolName {
                    let docIssues: [String]
                    if FileKind.isWorkbook(result.relativePath) {
                        docIssues = WorkspaceFileValidators.workbookProblems(at: plan.url, beforeBytes: plan.originalBytes)
                    } else {
                        docIssues = WorkspaceFileValidators.documentProblems(at: plan.url, workspaceRoot: rootURL)
                    }
                    struct DocWritePayload: Encodable {
                        let path: String
                        let bytes: Int
                        let created: Bool
                        let extensionID: String?
                        let summary: String
                        let diff: String?
                        let problems: [String]?
                    }
                    let summary = plan.summaryOverride ?? (result.created ? "created \(result.relativePath)" : "updated \(result.relativePath)")
                    let payload = encodeJSON(DocWritePayload(
                        path: result.relativePath,
                        bytes: result.bytes,
                        created: result.created,
                        extensionID: plan.extensionID,
                        summary: summary,
                        diff: plan.semanticDiffText,
                        problems: docIssues.isEmpty ? nil : docIssues
                    ))
                    return ToolExecutionResult(
                        toolName: toolName,
                        specialistID: toolName,
                        summary: summary,
                        jsonPayload: payload,
                        elapsedMs: ms(),
                        isError: false
                    )
                }
                struct WritePayload: Encodable {
                    let path: String
                    let bytes: Int
                    let created: Bool
                    let appended: Bool
                    let words: Int?
                    let problems: [String]?
                }
                let after = String(decoding: plan.finalBytes, as: UTF8.self)
                let before = String(decoding: plan.originalBytes ?? Data(), as: UTF8.self)
                let problems = !HarnessEngine.isHarnessEnabled ? [] : WorkspaceFileValidators.newProblems(before: before, after: after, path: result.relativePath, workspaceRoot: rootURL)
                let words = !HarnessEngine.isHarnessEnabled ? nil : WorkspaceFileValidators.wordCount(after, path: result.relativePath)
                let payload = encodeJSON(WritePayload(
                    path: result.relativePath,
                    bytes: result.bytes,
                    created: result.created,
                    appended: result.appended,
                    words: words,
                    problems: problems.isEmpty ? nil : problems
                ))
                let verb = result.appended ? "appended" : (result.created ? "created" : "updated")
                return ToolExecutionResult(
                    toolName: toolName,
                    specialistID: toolName,
                    summary: "\(verb) \(result.relativePath) (\(plan.preview.statsLabel))",
                    jsonPayload: payload,
                    elapsedMs: ms(),
                    isError: false
                )
            }
        } catch {
            let msg = "\(error)"
            struct ErrPayload: Encodable { let error: String }
            return ToolExecutionResult(
                toolName: toolName,
                specialistID: toolName,
                summary: msg,
                jsonPayload: encodeJSON(ErrPayload(error: msg)),
                elapsedMs: ms(),
                isError: true
            )
        }
    }

    struct SearchMatch: Encodable, Equatable, Sendable {
        let path: String
        let line: Int
        let text: String
        let context: String?
        let symbolKind: String?

        init(path: String, line: Int, text: String, context: String? = nil, symbolKind: String? = nil) {
            self.path = path
            self.line = line
            self.text = text
            self.context = context
            self.symbolKind = symbolKind
        }
    }

    /// Builds a 1-step recovery error when a requested path does not exist, suggesting up to 3
    /// closest fuzzy-matched files in the workspace.
    private func missingFileError(_ rawPath: String, extraHint: String? = nil) -> RunError {
        let query = URL(fileURLWithPath: rawPath).lastPathComponent
        let suggestions: [String] = {
            guard !query.isEmpty else { return [] }
            let listed = WorkspaceSearch.listFilesFast(in: self, startURL: rootURL, filter: query, glob: nil, limit: 3)
            return listed.entries.prefix(3).map(\.path)
        }()
        var parts = ["File not found: '\(rawPath)'."]
        if !suggestions.isEmpty {
            parts.append("Did you mean: \(suggestions.joined(separator: ", "))?")
        }
        if let extraHint, !extraHint.isEmpty {
            parts.append(extraHint)
        }
        return RunError(parts.joined(separator: " "))
    }

    func outlineFile(path rawPath: String) throws -> OutlineResult {
        let url = try resolve(rawPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw missingFileError(rawPath)
        }
        guard !isDir.boolValue else {
            throw RunError("'\(rawPath)' is a directory. Use workspace_list_files instead.")
        }
        if let docOutline = try DocumentWorkspaceBridge.outlineFile(url: url, relativePath: relativePath(for: url), workspaceRoot: rootURL) {
            return docOutline
        }
        let data = try Self.readBounded(from: url, maxBytes: Self.maxOutlineBytes, limitLabel: "4MB outline")
        guard let text = String(data: data, encoding: .utf8) else {
            throw RunError("'\(rawPath)' is binary and cannot be outlined as UTF-8 text.")
        }
        let totalLines = WorkspaceDiff.splitLines(text).count
        let entries = WorkspaceOutline.extract(from: text, pathExtension: url.pathExtension)
        return OutlineResult(
            relativePath: relativePath(for: url),
            bytes: data.count,
            totalLines: totalLines,
            entries: entries
        )
    }

    func listFilesDetailed(
        subdir: String = "",
        filter: String? = nil,
        glob: String? = nil,
        limit: Int = maxListEntries
    ) throws -> WorkspaceSearch.ListResponse {
        let startURL = try resolve(subdir)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: startURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw RunError("Directory not found: \(subdir)")
        }
        return WorkspaceSearch.listFilesFast(
            in: self,
            startURL: startURL,
            filter: filter,
            glob: glob,
            limit: limit
        )
    }

    func listFiles(subdir: String = "", filter: String? = nil, glob: String? = nil) throws -> [FileEntry] {
        try listFilesDetailed(subdir: subdir, filter: filter, glob: glob, limit: Self.maxListEntries).entries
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

    /// Reads a workspace UTF-8 text file for automatic context inclusion,
    /// enforcing every `WorkspaceScope` safety check (containment, symlinks, hidden paths, denied
    /// secret/ignored names, regular-file & size bounds, UTF-8 text). Locked files are readable and
    /// allowed here; locks only block edits.
    func readTextForContext(
        path rawPath: String,
        maxBytes: Int = 512_000
    ) -> (relativePath: String, content: String)? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Self.isAbsolute(trimmed) else { return nil }
        let rawParts = trimmed.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
        guard !rawParts.isEmpty,
              !rawParts.contains(where: { $0 == ".." || $0.hasPrefix(".") || Self.isDeniedPathComponent($0) }) else {
            return nil
        }
        guard let url = try? resolve(trimmed) else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        guard let data = try? Self.readBounded(from: url, maxBytes: maxBytes, limitLabel: "context"),
              !data.isEmpty,
              !data.prefix(2048).contains(0),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        let rel = relativePath(for: url)
        guard !rel.isEmpty, rel != "." else { return nil }
        return (relativePath: rel, content: text)
    }

    /// Streams `rawPath` in 64KB chunks so multi-megabyte files can be sliced at any `offset`/`limit`
    /// without loading the whole file into memory. Caps output at `maxReadLines` (2000) or `maxBytes`
    /// (default `maxReadBytes` = 50KB, or a smaller per-call context budget), never splitting a line mid-character.
    func readFile(path rawPath: String, offset: Int? = nil, limit: Int? = nil, maxBytes: Int = WorkspaceScope.maxReadBytes) throws -> ReadResult {
        let effectiveMaxBytes = max(256, min(maxBytes, Self.maxReadBytes))
        let url = try resolve(rawPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw missingFileError(rawPath)
        }
        guard !isDir.boolValue else {
            throw RunError("'\(rawPath)' is a directory. Use workspace_list_files instead.")
        }
        if let offset, offset < 1 {
            throw RunError("'offset' must be a positive 1-based line number.")
        }
        if let limit, limit <= 0 {
            throw RunError("'limit' must be a positive line count.")
        }

        let totalBytes = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int)
            ?? (try? (fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue)
            ?? 0

        let requestedStart = offset ?? 1
        let maxLinesToCollect = limit.map { min($0, Self.maxReadLines) } ?? Self.maxReadLines
        let requestedEndExclusive = requestedStart + maxLinesToCollect

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var storedLines: [String] = []
        var storedBytes = 0
        var hitCap = false
        var currentLineNumber = 1
        var totalLines = 0
        var scannedBytes = 0
        var sawAnyByte = false
        var endedWithNewline = false
        var pendingLineBytes = Data()
        var hitStreamCeiling = false
        var stoppedEarlyForHugeFile = false
        let exactCountCeiling = 2 * 1024 * 1024 // Exact line count up to 2MB; estimate cleanly above 2MB once slice is collected.

        func flushLine(_ rawBytes: Data) throws {
            var clean = rawBytes
            if clean.last == 0x0D { // strip trailing CR from CRLF
                clean.removeLast()
            }
            totalLines += 1
            if currentLineNumber >= requestedStart && currentLineNumber < requestedEndExclusive && !hitCap {
                if clean.count > effectiveMaxBytes {
                    let cut = Self.trimIncompleteUTF8Tail(clean.prefix(effectiveMaxBytes))
                    guard let clippedBase = String(data: cut, encoding: .utf8) else {
                        throw RunError("'\(rawPath)' is binary and cannot be read as UTF-8 text. Use a specialist tool (for example desertant_voz or desertant_eye) if it is audio or an image.")
                    }
                    if storedLines.isEmpty {
                        let kb = max(1, (effectiveMaxBytes + 512) / 1024)
                        let clipped = clippedBase + "... [line truncated at \(kb) KB]"
                        storedLines.append(clipped)
                        storedBytes = clipped.utf8.count
                    }
                    hitCap = true
                } else {
                    guard let lineStr = String(data: clean, encoding: .utf8) else {
                        throw RunError("'\(rawPath)' is binary and cannot be read as UTF-8 text. Use a specialist tool (for example desertant_voz or desertant_eye) if it is audio or an image.")
                    }
                    let addBytes = lineStr.utf8.count + (storedLines.isEmpty ? 0 : 1)
                    if !storedLines.isEmpty && storedBytes + addBytes > effectiveMaxBytes {
                        hitCap = true
                    } else {
                        storedLines.append(lineStr)
                        storedBytes += addBytes
                    }
                }
            }
            currentLineNumber += 1
        }

        while true {
            let chunk = (try handle.read(upToCount: 65536)) ?? Data()
            if chunk.isEmpty { break }
            if !sawAnyByte {
                sawAnyByte = true
                if chunk.prefix(512).contains(0) {
                    throw RunError("'\(rawPath)' is binary and cannot be read as UTF-8 text. Use a specialist tool (for example desertant_voz or desertant_eye) if it is audio or an image.")
                }
            }
            endedWithNewline = (chunk.last == 0x0A)
            scannedBytes += chunk.count

            var cursor = chunk.startIndex
            while cursor < chunk.endIndex {
                if let nl = chunk[cursor...].firstIndex(of: 0x0A) {
                    let part = chunk[cursor..<nl]
                    if pendingLineBytes.isEmpty {
                        try flushLine(Data(part))
                    } else {
                        pendingLineBytes.append(part)
                        let lineData = pendingLineBytes
                        pendingLineBytes.removeAll(keepingCapacity: true)
                        try flushLine(lineData)
                    }
                    cursor = chunk.index(after: nl)
                } else {
                    // Only accumulate bytes we may actually need to decode (or cap runaway 1GB single lines).
                    let needLine = currentLineNumber >= requestedStart && currentLineNumber < requestedEndExclusive && !hitCap
                    if needLine && pendingLineBytes.count <= effectiveMaxBytes + 64 {
                        pendingLineBytes.append(chunk[cursor...])
                    } else if !needLine && pendingLineBytes.isEmpty {
                        // Record that a non-empty trailing line exists without buffering its contents.
                        pendingLineBytes.append(0x20)
                    }
                    break
                }
            }

            // On huge files (> 2MB), stop immediately once we have collected the requested slice
            // instead of scanning tens of megabytes just to count remaining lines.
            if totalBytes > exactCountCeiling && (hitCap || currentLineNumber >= requestedEndExclusive) {
                stoppedEarlyForHugeFile = true
                break
            }
            if scannedBytes >= Self.maxStreamFileBytes {
                hitStreamCeiling = true
                break
            }
        }

        if !stoppedEarlyForHugeFile && !pendingLineBytes.isEmpty {
            try flushLine(pendingLineBytes)
        }

        let effectiveTotalLines: Int
        let estimated: Bool
        if stoppedEarlyForHugeFile && scannedBytes > 0 && scannedBytes < totalBytes && totalLines > 0 {
            let avgBytesPerLine = max(1.0, Double(scannedBytes) / Double(totalLines))
            effectiveTotalLines = max(totalLines + 1, Int((Double(totalBytes) / avgBytesPerLine).rounded()))
            estimated = true
        } else {
            effectiveTotalLines = totalLines
            estimated = false
        }

        let rel = relativePath(for: url)
        if effectiveTotalLines == 0 || requestedStart > effectiveTotalLines {
            return ReadResult(
                relativePath: rel,
                bytes: max(totalBytes, scannedBytes),
                totalLines: effectiveTotalLines,
                startLine: effectiveTotalLines > 0 ? min(requestedStart, effectiveTotalLines) : 0,
                endLine: effectiveTotalLines,
                truncated: hitStreamCeiling,
                content: "",
                estimatedTotalLines: estimated
            )
        }

        let endLine = requestedStart + storedLines.count - 1
        let truncated = hitCap || hitStreamCeiling || stoppedEarlyForHugeFile || endLine < effectiveTotalLines
        var joined = storedLines.joined(separator: "\n")
        if offset == nil && limit == nil && !truncated && endedWithNewline {
            joined += "\n"
        }
        return ReadResult(
            relativePath: rel,
            bytes: max(totalBytes, scannedBytes),
            totalLines: effectiveTotalLines,
            startLine: requestedStart,
            endLine: max(requestedStart, endLine),
            truncated: truncated,
            content: joined,
            estimatedTotalLines: estimated,
            hitByteCap: hitCap
        )
    }

    func planRenderReport(call: ParsedToolCall, locks: WorkspaceLockStore? = nil) throws -> PlannedWrite {
        guard let relPath = stringArg("path", in: call.arguments) ?? stringArg("output_path", in: call.arguments),
              !relPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RunError("Missing required 'path' argument (relative output .html file path).")
        }
        let markdown: String
        if let rawMd = stringArg("markdown", in: call.arguments), !rawMd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            markdown = rawMd
        } else if let inputPath = stringArg("input_path", in: call.arguments), !inputPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let inURL = try resolve(inputPath)
            let data = try Self.readBounded(from: inURL, maxBytes: Self.maxWriteBytes, limitLabel: "2MB read")
            guard let text = String(data: data, encoding: .utf8) else {
                throw RunError("Input file '\(inputPath)' is not valid UTF-8 text.")
            }
            markdown = text
        } else {
            throw RunError("Provide either 'markdown' content or an 'input_path' to an existing Markdown file.")
        }

        let problems = AntCanvasBridge.validateMarkdownBlocks(markdown)
        if !problems.isEmpty {
            throw RunError("Invalid ```canvas block(s): " + problems.joined(separator: " | "))
        }

        let overrides = AntCanvasBridge.ThemeOverrides(
            preset: stringArg("preset", in: call.arguments),
            palette: stringArg("palette", in: call.arguments),
            accent: stringArg("accent", in: call.arguments)
        )
        let html = try AntCanvasBridge.compileDocument(
            markdown: markdown,
            workspaceRoot: rootURL,
            overrides: overrides
        )
        return try planWrite(path: relPath, content: html, append: false, locks: locks)
    }

    func planWrite(call: ParsedToolCall, locks: WorkspaceLockStore? = nil) throws -> PlannedWrite {
        guard let relPath = stringArg("path", in: call.arguments), !relPath.isEmpty else {
            throw RunError("Missing required 'path' argument.")
        }
        guard let content = stringArg("content", in: call.arguments) else {
            throw RunError("Missing required 'content' argument.")
        }
        let ext = URL(fileURLWithPath: relPath).pathExtension.lowercased()
        if (ext == "html" || ext == "htm") && AntCanvasBridge.containsRawCanvasFence(content) {
            throw RunError("Raw ```canvas blocks inside .html files will not render in a browser. Call `\(AntCanvasBridge.renderReportToolName)` with `path` and Markdown (`markdown`) containing ```canvas blocks instead; it compiles the standalone offline HTML file automatically.")
        }
        let append = boolArg("append", in: call.arguments) ?? false
        return try planWrite(path: relPath, content: content, append: append, locks: locks)
    }

    func planWrite(
        path rawPath: String,
        content: String,
        append: Bool = false,
        locks: WorkspaceLockStore? = nil
    ) throws -> PlannedWrite {
        let url = try resolveForWrite(rawPath)
        let incoming = Data(content.utf8)
        guard incoming.count <= Self.maxWriteBytes else {
            throw RunError("File write exceeds the 2MB limit.")
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let existed = fm.fileExists(atPath: url.path, isDirectory: &isDir)
        if existed && isDir.boolValue {
            throw RunError("'\(rawPath)' is a directory and cannot be overwritten.")
        }

        let rel = relativePath(for: url)
        let originalBytes: Data?
        let finalData: Data
        let preview: WorkspaceDiff.Preview
        var touchedLocks: [WorkspaceLock] = []
        let activeLocks = locks ?? WorkspaceLockStore(storageDirectory: stateDirectory)
        if existed {
            let existing = try Self.readBounded(from: url, maxBytes: Self.maxWriteBytes, limitLabel: "2MB write")
            originalBytes = existing
            if append {
                guard existing.count + incoming.count <= Self.maxWriteBytes else {
                    throw RunError("Appended file would exceed the 2MB limit.")
                }
                var combined = existing
                combined.append(incoming)
                finalData = combined
                if let existingText = String(data: existing, encoding: .utf8) {
                    preview = WorkspaceDiff.previewAppend(existing: existingText, appended: content)
                    if let combinedText = String(data: combined, encoding: .utf8) {
                        touchedLocks = activeLocks.overlappingLocks(relativePath: rel, beforeText: existingText, afterText: combinedText)
                    }
                } else {
                    let metaLine = [ToolPreviewLine(kind: .meta, lineNumber: nil, text: "(appending to existing binary file)")]
                    preview = WorkspaceDiff.Preview(
                        added: WorkspaceDiff.splitLines(content).count,
                        removed: 0,
                        lines: metaLine,
                        allLines: metaLine
                    )
                }
            } else {
                finalData = incoming
                if let existingText = String(data: existing, encoding: .utf8) {
                    preview = WorkspaceDiff.previewEdit(before: existingText, after: content)
                    touchedLocks = activeLocks.overlappingLocks(relativePath: rel, beforeText: existingText, afterText: content)
                } else {
                    let metaLine = [ToolPreviewLine(kind: .meta, lineNumber: nil, text: "(replacing existing binary file, \(existing.count) bytes)")]
                    preview = WorkspaceDiff.Preview(
                        added: WorkspaceDiff.splitLines(content).count,
                        removed: 0,
                        lines: metaLine,
                        allLines: metaLine
                    )
                }
            }
        } else {
            originalBytes = nil
            finalData = incoming
            preview = WorkspaceDiff.previewCreate(content: content)
        }

        let userProtected = PermissionStore.loadProject(in: self).protectedPaths
        let protectedMatch = ProtectedPaths.match(relativePath: rel, userPatterns: userProtected)
        return PlannedWrite(
            url: url,
            relativePath: rel,
            existed: existed,
            appended: append && existed,
            originalBytes: originalBytes,
            finalBytes: finalData,
            preview: preview,
            touchedLocks: touchedLocks,
            protectedMatch: protectedMatch
        )
    }

    func applyPlannedWrite(_ plan: PlannedWrite, locks: WorkspaceLockStore? = nil) throws -> WriteResult {
        // Re-verify write permission, path containment, locks, and pre-image so nothing changed on disk
        // while the approval prompt was waiting.
        let rechecked = try resolveForWrite(plan.relativePath)
        guard Self.normalizedPathKey(rechecked.path) == Self.normalizedPathKey(plan.url.path) else {
            throw RunError("Target path for '\(plan.relativePath)' changed while waiting for approval.")
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let nowExists = fm.fileExists(atPath: rechecked.path, isDirectory: &isDir)
        if nowExists && isDir.boolValue {
            throw RunError("'\(plan.relativePath)' is a directory and cannot be overwritten.")
        }
        if plan.existed {
            let maxCheckBytes = plan.toolNameOverride == DocumentWorkspaceBridge.editToolName
                ? DocumentWorkspaceBridge.maxRichDocumentBytes
                : Self.maxWriteBytes
            let limitLabel = plan.toolNameOverride == DocumentWorkspaceBridge.editToolName ? "50MB document" : "2MB write"
            guard nowExists,
                  let current = try? Self.readBounded(from: rechecked, maxBytes: maxCheckBytes, limitLabel: limitLabel),
                  current == plan.originalBytes else {
                throw RunError("'\(plan.relativePath)' changed on disk while waiting for approval. Read the file again before writing.")
            }
            let activeLocks = locks ?? WorkspaceLockStore(storageDirectory: stateDirectory)
            let nowTouched: [WorkspaceLock]
            if let beforeText = String(data: current, encoding: .utf8),
               let afterText = String(data: plan.finalBytes, encoding: .utf8) {
                nowTouched = activeLocks.overlappingLocks(
                    relativePath: plan.relativePath,
                    beforeText: beforeText,
                    afterText: afterText
                )
            } else if current != plan.finalBytes {
                nowTouched = activeLocks.locks(for: plan.relativePath)
            } else {
                nowTouched = []
            }
            let priorLockIDs = Set(plan.touchedLocks.map(\.id))
            if !plan.appended && nowTouched.contains(where: { !priorLockIDs.contains($0.id) }) {
                throw RunError("New locked lines were added to '\(plan.relativePath)' while waiting for approval. Plan the write again.")
            }
        } else if nowExists {
            throw RunError("'\(plan.relativePath)' was created on disk while waiting for approval. Read the file first before overwriting.")
        }
        try fm.createDirectory(at: rechecked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.writeAtomically(plan.finalBytes, to: rechecked)
        if let beforeData = plan.originalBytes,
           let beforeText = String(data: beforeData, encoding: .utf8),
           let afterText = String(data: plan.finalBytes, encoding: .utf8) {
            (locks ?? WorkspaceLockStore(storageDirectory: stateDirectory))
                .adjustLocksAfterEdit(relativePath: plan.relativePath, beforeText: beforeText, afterText: afterText)
        }
        return WriteResult(
            relativePath: plan.relativePath,
            bytes: plan.finalBytes.count,
            created: !plan.existed,
            appended: plan.appended
        )
    }

    func writeFile(path rawPath: String, content: String, append: Bool = false) throws -> WriteResult {
        let plan = try planWrite(path: rawPath, content: content, append: append)
        return try applyPlannedWrite(plan)
    }

    func planEdit(call: ParsedToolCall, locks: WorkspaceLockStore? = nil) throws -> PlannedEdit {
        guard let relPath = stringArg("path", in: call.arguments), !relPath.isEmpty else {
            throw RunError("Missing required 'path' argument.")
        }
        var hunks: [EditHunk] = []
        if case .object(let dict) = call.arguments,
           case .array(let rawEdits) = dict["edits"], !rawEdits.isEmpty {
            for (index, item) in rawEdits.enumerated() {
                hunks.append(try parseSingleHunk(from: item, label: "Edit #\(index + 1): "))
            }
        } else {
            hunks.append(try parseSingleHunk(from: call.arguments, label: ""))
        }
        return try planEdit(path: relPath, hunks: hunks, locks: locks)
    }

    private func parseSingleHunk(from value: ToolJSONValue, label: String) throws -> EditHunk {
        guard let newText = firstStringArg(["new_text", "new_string", "newText"], in: value) else {
            throw RunError("\(label)Missing required 'new_text' argument.")
        }
        if let startLine = intArg("start_line", in: value) ?? intArg("startLine", in: value) {
            let endLine = intArg("end_line", in: value) ?? intArg("endLine", in: value) ?? startLine
            let anchor = firstStringArg(["anchor", "expected_anchor"], in: value)
            return EditHunk(startLine: startLine, endLine: endLine, newText: newText, anchor: anchor)
        }
        if let heading = firstStringArg(["heading", "section"], in: value),
           !heading.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return EditHunk(heading: heading, newText: newText)
        }
        guard let oldText = firstStringArg(["old_text", "old_string", "oldText"], in: value) else {
            throw RunError("\(label)Provide 'old_text', 'heading', or 'start_line'/'end_line' (or an 'edits' array).")
        }
        let replaceAll = boolArg("replace_all", in: value) ?? boolArg("replaceAll", in: value) ?? false
        return EditHunk(oldText: oldText, newText: newText, replaceAll: replaceAll)
    }

    func planEdit(path rawPath: String, hunks: [EditHunk], locks: WorkspaceLockStore? = nil) throws -> PlannedEdit {
        guard !hunks.isEmpty else {
            throw RunError("Provide at least one edit hunk.")
        }
        let url = try resolveForWrite(rawPath)
        let rel = relativePath(for: url)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw missingFileError(rawPath, extraHint: "Use workspace_write_file to create a new file.")
        }
        guard !isDir.boolValue else {
            throw RunError("'\(rawPath)' is a directory and cannot be edited.")
        }

        let originalBytes = try Self.readBounded(from: url, maxBytes: Self.maxEditBytes, limitLabel: "4MB edit")
        guard let originalText = String(data: originalBytes, encoding: .utf8) else {
            throw RunError("'\(rel)' is binary and cannot be edited as UTF-8 text.")
        }

        // If all hunks are lineRange edits, reject overlapping ranges and apply bottom-up so
        // earlier line-count changes never drift subsequent line numbers.
        var orderedHunks: [(originalIndex: Int, hunk: EditHunk)] = hunks.enumerated().map { ($0, $1) }
        let lineRangeEntries: [(idx: Int, start: Int, end: Int)] = orderedHunks.compactMap { entry in
            if case .lineRange(let s, let e, _) = entry.hunk.target {
                return (entry.originalIndex, s, e)
            }
            return nil
        }
        if lineRangeEntries.count == hunks.count && lineRangeEntries.count > 1 {
            let sortedAsc = lineRangeEntries.sorted {
                if $0.start != $1.start { return $0.start < $1.start }
                return $0.end < $1.end
            }
            for i in 1..<sortedAsc.count {
                let prev = sortedAsc[i - 1]
                let cur = sortedAsc[i]
                let prevMax = max(prev.start, prev.end)
                if cur.start <= prevMax && cur.end >= prev.start {
                    throw RunError("Overlapping line-range edits (#\(prev.idx + 1) and #\(cur.idx + 1)) cannot be applied together. Combine them into one range.")
                }
            }
            orderedHunks.sort { a, b in
                guard case .lineRange(let sa, _, _) = a.hunk.target,
                      case .lineRange(let sb, _, _) = b.hunk.target else { return false }
                return sa > sb
            }
        }

        let usesCRLF = originalText.contains("\r\n")
        let hadTrailingNewline = originalText.hasSuffix("\n")
        var working = usesCRLF ? originalText.replacingOccurrences(of: "\r\n", with: "\n") : originalText
        let normalizedOriginal = working
        var totalReplacements = 0
        var matchedStrategies: Set<String> = []
        var firstChangedLine = 1

        for (index, hunk) in orderedHunks {
            let newNorm = hunk.newText.replacingOccurrences(of: "\r\n", with: "\n")
            let label = hunks.count > 1 ? "Edit #\(index + 1): " : ""

            switch hunk.target {
            case .text(let rawOld, let replaceAll):
                let oldNorm = rawOld.replacingOccurrences(of: "\r\n", with: "\n")
                guard !oldNorm.isEmpty else {
                    throw RunError("\(label)'old_text' cannot be empty. Include surrounding lines to anchor the edit, or use start_line/end_line.")
                }
                guard oldNorm != newNorm else {
                    throw RunError("\(label)'new_text' is identical to 'old_text'; no change to make.")
                }

                let exactRanges = findNonOverlappingRanges(of: oldNorm, in: working)
                if !exactRanges.isEmpty {
                    if exactRanges.count > 1 && !replaceAll {
                        let lines = exactRanges.prefix(6).map { String(lineNumber(of: $0.lowerBound, in: working)) }.joined(separator: ", ")
                        let extra = exactRanges.count > 6 ? ", ..." : ""
                        throw RunError("\(label)old_text matched \(exactRanges.count) times in '\(rel)' (lines \(lines)\(extra)). Include more surrounding lines so it matches uniquely, or pass replace_all: true.")
                    }
                    if index == 0 {
                        firstChangedLine = lineNumber(of: exactRanges[0].lowerBound, in: working)
                    }
                    if replaceAll {
                        working = working.replacingOccurrences(of: oldNorm, with: newNorm)
                        totalReplacements += exactRanges.count
                    } else {
                        working.replaceSubrange(exactRanges[0], with: newNorm)
                        totalReplacements += 1
                    }
                    matchedStrategies.insert("exact")
                } else if !replaceAll, let trimmedMatch = findUniqueTrimmedLineBlock(needle: oldNorm, in: working) {
                    // Safe whitespace-tolerant fallback: only fires when the trimmed block match is
                    // strictly unique across the entire file, preserving the file's real indentation.
                    if index == 0 {
                        firstChangedLine = trimmedMatch.startLine
                    }
                    let adjusted = reindentReplacement(newNorm, fromTemplate: oldNorm, toMatchedBlock: trimmedMatch.originalBlock)
                    working = replaceLineRange(
                        in: working,
                        startLine: trimmedMatch.startLine,
                        endLine: trimmedMatch.endLine,
                        replacement: adjusted,
                        preserveTrailingNewline: hadTrailingNewline
                    )
                    totalReplacements += 1
                    matchedStrategies.insert("trimmed")
                } else if !replaceAll, let flexMatch = findUniqueBlankInsensitiveBlock(needle: oldNorm, in: working) {
                    // Safe blank-line-tolerant fallback for multi-paragraph prose blocks when every
                    // non-empty trimmed line matches uniquely in order.
                    if index == 0 {
                        firstChangedLine = flexMatch.startLine
                    }
                    working = replaceLineRange(
                        in: working,
                        startLine: flexMatch.startLine,
                        endLine: flexMatch.endLine,
                        replacement: newNorm,
                        preserveTrailingNewline: hadTrailingNewline
                    )
                    totalReplacements += 1
                    matchedStrategies.insert("normalized")
                } else if !replaceAll, let typoMatch = EditRecovery.findUniqueTypographicBlock(needle: oldNorm, in: working) {
                    // Self-healing typographic fallback: matches curly quotes and non-breaking spaces
                    // uniquely across prose/Markdown drafts when small models emit straight ASCII quotes.
                    if index == 0 {
                        firstChangedLine = typoMatch.startLine
                    }
                    let adjusted = reindentReplacement(newNorm, fromTemplate: oldNorm, toMatchedBlock: typoMatch.originalBlock)
                    working = replaceLineRange(
                        in: working,
                        startLine: typoMatch.startLine,
                        endLine: typoMatch.endLine,
                        replacement: adjusted,
                        preserveTrailingNewline: hadTrailingNewline
                    )
                    totalReplacements += 1
                    matchedStrategies.insert("typographic")
                } else {
                    let oldLineCount = WorkspaceDiff.splitLines(oldNorm).count
                    let largeHint = oldLineCount >= 8
                        ? " Avoid pasting the whole file into old_text: use small 2-6 line hunks (or start_line/end_line), or use workspace_write_file for a full-file rewrite."
                        : ""
                    if let closest = WorkspaceDiff.findClosestRegion(needle: oldNorm, in: working) {
                        throw RunError("\(label)old_text was not found in '\(rel)'.\(largeHint) Closest lines (L\(closest.startLine)-L\(closest.endLine)):\n\(closest.snippet)")
                    }
                    throw RunError("\(label)old_text was not found in '\(rel)'.\(largeHint) Read the file with workspace_read_file (or outline: true) first.")
                }

            case .lineRange(let startLine, let endLine, let anchor):
                let lines = WorkspaceDiff.splitLines(working)
                let total = lines.count
                guard startLine >= 1 && startLine <= total + 1 else {
                    throw RunError("\(label)start_line \(startLine) is out of range for '\(rel)' (\(total) lines).")
                }
                guard endLine >= startLine - 1 && endLine <= total else {
                    throw RunError("\(label)end_line \(endLine) is out of range for '\(rel)' (start_line=\(startLine), \(total) lines).")
                }
                let isPureInsert = endLine == startLine - 1
                if let anchor, !anchor.trimmingCharacters(in: .whitespaces).isEmpty {
                    let checkIdx = min(max(0, startLine - 1), max(0, total - 1))
                    if checkIdx < total {
                        let actualLine = lines[checkIdx]
                        let actualHash = WorkspaceDiff.lineAnchor(actualLine)
                        let cleanAnchor = anchor.trimmingCharacters(in: .whitespaces)
                        if cleanAnchor.lowercased() != actualHash && !actualLine.contains(cleanAnchor) {
                            throw RunError("\(label)Anchor mismatch at line \(checkIdx + 1) of '\(rel)' (expected '\(cleanAnchor)', found hash '\(actualHash)': \(actualLine.trimmingCharacters(in: .whitespaces))). Read the file again before editing.")
                        }
                    }
                }
                if isPureInsert && newNorm.isEmpty {
                    throw RunError("\(label)Pure insertion (end_line = start_line - 1) requires non-empty new_text.")
                }
                if !isPureInsert {
                    let oldSlice = lines[(startLine - 1)..<endLine].joined(separator: "\n")
                    let cleanNew = newNorm.hasSuffix("\n") ? String(newNorm.dropLast()) : newNorm
                    if oldSlice == cleanNew {
                        throw RunError("\(label)'new_text' matches lines \(startLine)-\(endLine) unchanged; no change to make.")
                    }
                }
                if index == 0 {
                    firstChangedLine = startLine
                }
                working = replaceLineRange(
                    in: working,
                    startLine: startLine,
                    endLine: endLine,
                    replacement: newNorm,
                    preserveTrailingNewline: hadTrailingNewline
                )
                totalReplacements += 1
                matchedStrategies.insert("lines")

            case .heading(let headingName):
                let resolution = try EditRecovery.resolveHeading(
                    headingName,
                    in: working,
                    pathExtension: url.pathExtension
                )
                let replacement = EditRecovery.formatHeadingReplacement(newText: newNorm, resolution: resolution)
                let lines = WorkspaceDiff.splitLines(working)
                let oldSlice = lines[(resolution.startLine - 1)..<resolution.endLine].joined(separator: "\n")
                let cleanRep = replacement.hasSuffix("\n") ? String(replacement.dropLast()) : replacement
                if oldSlice == cleanRep {
                    throw RunError("\(label)Section '\(resolution.title)' is already identical to 'new_text'; no change to make.")
                }
                if index == 0 {
                    firstChangedLine = resolution.startLine
                }
                working = replaceLineRange(
                    in: working,
                    startLine: resolution.startLine,
                    endLine: resolution.endLine,
                    replacement: replacement,
                    preserveTrailingNewline: hadTrailingNewline
                )
                totalReplacements += 1
                matchedStrategies.insert("heading")
            }
        }

        let finalText = usesCRLF ? working.replacingOccurrences(of: "\n", with: "\r\n") : working
        let finalBytes = Data(finalText.utf8)
        guard finalBytes.count <= Self.maxEditBytes else {
            throw RunError("Edited file '\(rel)' would exceed the 4MB limit.")
        }

        let preview = WorkspaceDiff.previewEdit(before: normalizedOriginal, after: working)
        let updatedLines = WorkspaceDiff.splitLines(working)
        let ctxLo = max(1, firstChangedLine - 2)
        let ctxHi = min(updatedLines.count, ctxLo + min(19, max(6, preview.added + 4)))
        let contextWindow: String
        if !updatedLines.isEmpty && ctxLo <= ctxHi {
            contextWindow = WorkspaceDiff.formatNumbered(Array(updatedLines[(ctxLo - 1)..<ctxHi]), startLine: ctxLo)
        } else {
            contextWindow = ""
        }
        let matchedBy = matchedStrategies.count == 1 ? matchedStrategies.first! : matchedStrategies.sorted().joined(separator: "+")

        let activeLocks = locks ?? WorkspaceLockStore(storageDirectory: stateDirectory)
        let touchedLocks = activeLocks.overlappingLocks(
            relativePath: rel,
            beforeText: normalizedOriginal,
            afterText: working
        )

        let userProtected = PermissionStore.loadProject(in: self).protectedPaths
        let protectedMatch = ProtectedPaths.match(relativePath: rel, userPatterns: userProtected)
        return PlannedEdit(
            url: url,
            relativePath: rel,
            originalBytes: originalBytes,
            finalBytes: finalBytes,
            totalLines: updatedLines.count,
            replacements: totalReplacements,
            matchedBy: matchedBy,
            contextWindow: contextWindow,
            preview: preview,
            touchedLocks: touchedLocks,
            protectedMatch: protectedMatch
        )
    }

    func applyPlannedEdit(
        _ plan: PlannedEdit,
        locks: WorkspaceLockStore? = nil,
        allowNewLockOverride: Bool = false
    ) throws -> EditResult {
        let rechecked = try resolveForWrite(plan.relativePath)
        guard Self.normalizedPathKey(rechecked.path) == Self.normalizedPathKey(plan.url.path) else {
            throw RunError("Target path for '\(plan.relativePath)' changed while waiting for approval.")
        }
        guard let currentBytes = try? Self.readBounded(from: rechecked, maxBytes: Self.maxEditBytes, limitLabel: "4MB edit"),
              currentBytes == plan.originalBytes else {
            throw RunError("'\(plan.relativePath)' changed on disk while waiting for approval. Read the file again before editing.")
        }
        let activeLocks = locks ?? WorkspaceLockStore(storageDirectory: stateDirectory)
        if !allowNewLockOverride,
           let beforeText = String(data: plan.originalBytes, encoding: .utf8),
           let afterText = String(data: plan.finalBytes, encoding: .utf8) {
            let nowTouched = activeLocks.overlappingLocks(relativePath: plan.relativePath, beforeText: beforeText, afterText: afterText)
            let previouslyConfirmed = Set(plan.touchedLocks.map(\.id))
            let newlyTouched = nowTouched.filter { !previouslyConfirmed.contains($0.id) }
            if !newlyTouched.isEmpty {
                let ranges = newlyTouched.map(\.shortRangeLabel).joined(separator: ", ")
                throw RunError("'\(plan.relativePath)' has newly locked lines (\(ranges)) that were added while waiting for approval. Review and re-run the edit.")
            }
        }
        try Self.writeAtomically(plan.finalBytes, to: rechecked)
        if let beforeText = String(data: plan.originalBytes, encoding: .utf8),
           let afterText = String(data: plan.finalBytes, encoding: .utf8) {
            activeLocks.adjustLocksAfterEdit(relativePath: plan.relativePath, beforeText: beforeText, afterText: afterText)
        }
        return EditResult(
            relativePath: plan.relativePath,
            bytes: plan.finalBytes.count,
            totalLines: plan.totalLines,
            replacements: plan.replacements,
            addedLines: plan.preview.added,
            removedLines: plan.preview.removed,
            matchedBy: plan.matchedBy,
            contextWindow: plan.contextWindow
        )
    }

    func editFile(path rawPath: String, hunks: [EditHunk]) throws -> EditResult {
        let plan = try planEdit(path: rawPath, hunks: hunks)
        return try applyPlannedEdit(plan)
    }

    private func findUniqueTrimmedLineBlock(needle: String, in haystack: String) -> (startLine: Int, endLine: Int, originalBlock: String)? {
        let needleLines = WorkspaceDiff.splitLines(needle).map { $0.trimmingCharacters(in: .whitespaces) }
        guard !needleLines.isEmpty, needleLines.contains(where: { !$0.isEmpty }) else { return nil }
        let fileLines = WorkspaceDiff.splitLines(haystack)
        guard fileLines.count >= needleLines.count else { return nil }

        var hits: [Int] = []
        for start in 0...(fileLines.count - needleLines.count) {
            var matched = true
            for offset in 0..<needleLines.count {
                if fileLines[start + offset].trimmingCharacters(in: .whitespaces) != needleLines[offset] {
                    matched = false
                    break
                }
            }
            if matched {
                hits.append(start)
                if hits.count > 1 { return nil }
            }
        }
        guard hits.count == 1 else { return nil }
        let start = hits[0]
        let end = start + needleLines.count
        return (start + 1, end, fileLines[start..<end].joined(separator: "\n"))
    }

    /// Matches a multi-line block when non-empty trimmed lines match uniquely in order,
    /// tolerating blank-line count differences that small models often introduce in prose.
    private func findUniqueBlankInsensitiveBlock(needle: String, in haystack: String) -> (startLine: Int, endLine: Int)? {
        let needleNonEmpty = WorkspaceDiff.splitLines(needle)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard needleNonEmpty.count >= 2 else { return nil }

        let fileLines = WorkspaceDiff.splitLines(haystack)
        var indexedNonEmpty: [(lineIdx: Int, text: String)] = []
        indexedNonEmpty.reserveCapacity(fileLines.count)
        for (idx, line) in fileLines.enumerated() {
            let t = line.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { indexedNonEmpty.append((idx, t)) }
        }
        guard indexedNonEmpty.count >= needleNonEmpty.count else { return nil }

        var hits: [(Int, Int)] = []
        for start in 0...(indexedNonEmpty.count - needleNonEmpty.count) {
            var ok = true
            for offset in 0..<needleNonEmpty.count {
                if indexedNonEmpty[start + offset].text != needleNonEmpty[offset] {
                    ok = false
                    break
                }
            }
            if ok {
                let lo = indexedNonEmpty[start].lineIdx + 1
                let hi = indexedNonEmpty[start + needleNonEmpty.count - 1].lineIdx + 1
                hits.append((lo, hi))
                if hits.count > 1 { return nil }
            }
        }
        guard hits.count == 1 else { return nil }
        return hits[0]
    }

    private func reindentReplacement(_ replacement: String, fromTemplate template: String, toMatchedBlock matchedBlock: String) -> String {
        func commonIndent(of text: String) -> String {
            let nonEmpty = WorkspaceDiff.splitLines(text).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            guard let first = nonEmpty.first else { return "" }
            var prefix = String(first.prefix { $0 == " " || $0 == "\t" })
            for line in nonEmpty.dropFirst() {
                let ind = String(line.prefix { $0 == " " || $0 == "\t" })
                while !ind.hasPrefix(prefix) && !prefix.isEmpty {
                    prefix.removeLast()
                }
            }
            return prefix
        }
        let templateIndent = commonIndent(of: template)
        let targetIndent = commonIndent(of: matchedBlock)
        guard templateIndent != targetIndent else { return replacement }
        let repLines = WorkspaceDiff.splitLines(replacement)
        return repLines.map { line in
            if line.trimmingCharacters(in: .whitespaces).isEmpty { return "" }
            if templateIndent.isEmpty {
                return targetIndent + line
            }
            if line.hasPrefix(templateIndent) {
                return targetIndent + String(line.dropFirst(templateIndent.count))
            }
            return targetIndent + line.drop { $0 == " " || $0 == "\t" }
        }.joined(separator: "\n")
    }

    private func replaceLineRange(
        in text: String,
        startLine: Int,
        endLine: Int,
        replacement: String,
        preserveTrailingNewline: Bool
    ) -> String {
        var lines = WorkspaceDiff.splitLines(text)
        let insertLines: [String]
        if replacement.isEmpty {
            insertLines = []
        } else {
            insertLines = WorkspaceDiff.splitLines(replacement)
        }
        let lo = startLine - 1
        let hi = endLine // exclusive upper bound for 1-based inclusive endLine (and == lo when endLine == startLine - 1)
        lines.replaceSubrange(lo..<hi, with: insertLines)
        if lines.isEmpty { return "" }
        return lines.joined(separator: "\n") + (preserveTrailingNewline ? "\n" : "")
    }

    private func findNonOverlappingRanges(of needle: String, in haystack: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var cursor = haystack.startIndex
        while cursor < haystack.endIndex,
              let range = haystack.range(of: needle, range: cursor..<haystack.endIndex) {
            ranges.append(range)
            cursor = range.upperBound
        }
        return ranges
    }

    private func lineNumber(of index: String.Index, in text: String) -> Int {
        var line = 1
        var i = text.startIndex
        while i < index {
            if text[i] == "\n" { line += 1 }
            i = text.index(after: i)
        }
        return line
    }

    func searchFilesDetailed(options: WorkspaceSearch.Options) throws -> WorkspaceSearch.Response {
        try WorkspaceSearch.search(in: self, options: options)
    }

    func searchFiles(
        query: String,
        subdir: String = "",
        path singlePath: String? = nil,
        contextLines: Int = 0,
        glob: String? = nil,
        regex: Bool = false,
        caseSensitive: Bool = false,
        maxResults: Int = maxSearchMatches
    ) throws -> [SearchMatch] {
        try WorkspaceSearch.search(
            in: self,
            options: WorkspaceSearch.Options(
                query: query,
                subdir: subdir,
                path: singlePath,
                glob: glob,
                regex: regex,
                caseSensitive: caseSensitive,
                contextLines: contextLines,
                maxResults: maxResults
            )
        ).matches
    }

    static func classifyKind(ext: String) -> String {
        switch ext.lowercased() {
        case "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "avif", "bmp", "tiff":
            return "image"
        case "wav", "mp3", "m4a", "flac", "ogg", "aac", "aiff", "opus":
            return "audio"
        case "mp4", "mov", "mkv", "webm", "m4v", "avi":
            return "video"
        case "txt", "md", "markdown", "mdx", "rst", "org", "adoc", "tex",
             "swift", "py", "ts", "tsx", "js", "jsx", "mjs", "cjs",
             "json", "jsonl", "ndjson", "yaml", "yml", "toml", "ini", "cfg", "conf",
             "csv", "tsv", "html", "css", "scss", "less", "svg", "sql",
             "sh", "zsh", "bash", "fish", "ps1", "bat",
             "rs", "go", "kt", "kts", "java", "scala", "dart", "rb", "php", "lua", "zig", "ex", "exs",
             "c", "h", "cpp", "cc", "cxx", "hpp", "hh", "m", "mm", "cs", "r", "jl",
             "graphql", "proto", "prisma", "vue", "svelte", "astro",
             "xml", "log", "diff", "patch", "lock", "cmake", "gradle":
            return "text"
        default:
            return "file"
        }
    }

    private func stringArg(_ key: String, in args: ToolJSONValue) -> String? {
        guard case .object(let dict) = args, case .string(let s) = dict[key] else { return nil }
        return s
    }

    private func firstStringArg(_ keys: [String], in args: ToolJSONValue) -> String? {
        for key in keys {
            if let s = stringArg(key, in: args) { return s }
        }
        return nil
    }

    private func intArg(_ key: String, in args: ToolJSONValue) -> Int? {
        guard case .object(let dict) = args, let val = dict[key] else { return nil }
        return val.intValue
    }

    private func boolArg(_ key: String, in args: ToolJSONValue) -> Bool? {
        guard case .object(let dict) = args, case .bool(let b) = dict[key] else { return nil }
        return b
    }

    private func encodeJSON<T: Encodable>(_ value: T) -> String {
        let enc = JSONEncoder()
        // The model reads this as text, so `//` must not turn into `\/\/`.
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? enc.encode(value), let s = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return s
    }
}
