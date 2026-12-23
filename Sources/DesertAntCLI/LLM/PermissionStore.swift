import Foundation

/// Persistent permission settings for Desert Ant CLI:
/// - Global user preference (`~/.config/desertant/permissions.json`, `0600`): `alwaysAllowWeb`.
/// - Per-project allowlist (`<workspace.stateDirectory>/permissions.json`, `0600`): `autoEdit`,
///   `allowWeb`, and glob/host allow rules. Stored outside the working folder so git repos and
///   Obsidian vaults stay clean and untrusted repos cannot grant themselves permissions.
enum PermissionStore {
    struct Rule: Codable, Hashable, Sendable {
        let kind: ToolAction.Kind
        let pattern: String

        var displayString: String {
            switch kind {
            case .write:
                return pattern.hasPrefix("git:") ? pattern : "edit:\(pattern)"
            case .network:
                return "web:\(pattern)"
            case .command:
                return pattern.hasPrefix("run:") ? pattern : "run:\(pattern)"
            }
        }
    }

    struct GlobalSettings: Codable, Equatable, Sendable {
        var version: Int
        var alwaysAllowWeb: Bool

        init(version: Int = 1, alwaysAllowWeb: Bool = false) {
            self.version = version
            self.alwaysAllowWeb = alwaysAllowWeb
        }
    }

    struct ProjectSettings: Codable, Equatable, Sendable {
        var version: Int
        var autoEdit: Bool
        var allowWeb: Bool
        var rules: [Rule]
        var protectedPaths: [String]

        init(
            version: Int = 1,
            autoEdit: Bool = false,
            allowWeb: Bool = false,
            rules: [Rule] = [],
            protectedPaths: [String] = []
        ) {
            self.version = version
            self.autoEdit = autoEdit
            self.allowWeb = allowWeb
            self.rules = rules
            self.protectedPaths = protectedPaths
        }

        enum CodingKeys: String, CodingKey {
            case version, autoEdit, allowWeb, rules, protectedPaths
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
            self.autoEdit = try c.decodeIfPresent(Bool.self, forKey: .autoEdit) ?? false
            self.allowWeb = try c.decodeIfPresent(Bool.self, forKey: .allowWeb) ?? false
            self.rules = try c.decodeIfPresent([Rule].self, forKey: .rules) ?? []
            self.protectedPaths = try c.decodeIfPresent([String].self, forKey: .protectedPaths) ?? []
        }
    }

    /// Plain-language warning shown whenever auto-edit is turned on.
    static func autoEditWarning(folderName: String?) -> String {
        let target = (folderName?.isEmpty == false) ? folderName! : "the working folder"
        return "Auto-edit is on for \(target). The model edits unlocked files without asking. Locked lines and Git actions still ask, and every edit saves a backup (/revert or /history)."
    }

    /// Plain-language summary shown when web browsing is set to always allow.
    static let webAlwaysAllowNotice = "Web browsing is set to always allow. Public searches and page reads run without asking. Local and private addresses stay blocked."

    static var globalFile: URL {
        APIKey.file.deletingLastPathComponent().appendingPathComponent("permissions.json")
    }

    static func projectFile(in workspace: WorkspaceScope) -> URL {
        projectFile(stateDirectory: workspace.stateDirectory)
    }

    static func projectFile(stateDirectory: URL) -> URL {
        stateDirectory.appendingPathComponent("permissions.json")
    }

    // MARK: - Persistence

    static func loadGlobal(from url: URL = globalFile) -> GlobalSettings {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(GlobalSettings.self, from: data) else {
            return GlobalSettings()
        }
        return decoded
    }

    static func saveGlobal(_ settings: GlobalSettings, to url: URL = globalFile) throws {
        try writePrivateJSON(settings, to: url)
    }

    static func loadProject(in workspace: WorkspaceScope) -> ProjectSettings {
        loadProject(from: projectFile(in: workspace))
    }

    static func loadProject(from url: URL) -> ProjectSettings {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(ProjectSettings.self, from: data) else {
            return ProjectSettings()
        }
        return decoded
    }

    static func saveProject(_ settings: ProjectSettings, in workspace: WorkspaceScope) throws {
        try saveProject(settings, to: projectFile(in: workspace))
    }

    static func saveProject(_ settings: ProjectSettings, to url: URL) throws {
        try writePrivateJSON(settings, to: url)
    }

    private static func writePrivateJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        #if !os(Windows)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        #endif
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(value)
        try data.write(to: url, options: .atomic)
        #if !os(Windows)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #endif
    }

    // MARK: - Rule Parsing

    enum ParseError: Error, Equatable, CustomStringConvertible {
        case empty
        case forcePromptGitAction(String)
        case invalidPattern(String)

        var description: String {
            switch self {
            case .empty:
                return "Specify a rule pattern, such as docs/*.md, src/**, run:swift test, git:stage, or web:docs.swift.org."
            case .forcePromptGitAction(let action):
                return "\(action) always asks for confirmation and cannot be added to the allowlist."
            case .invalidPattern(let msg):
                return msg
            }
        }
    }

    /// Actions that always require explicit one-time confirmation even when an allowlist exists.
    private static let alwaysPromptGitScopes: Set<String> = [
        "git:commit", "git:checkout", "git:discard", "git:stash",
    ]

    /// Parses user-friendly rule syntax (`docs/*.md`, `edit:README.md`, `web:*.swift.org`, `git:stage`,
    /// or a full `https://...` URL) into a normalized `Rule`.
    static func parseRule(_ raw: String) throws -> Rule {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ParseError.empty }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("web:") || lower.hasPrefix("network:") {
            let idx = trimmed.firstIndex(of: ":")!
            let rest = trimmed[trimmed.index(after: idx)...].trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = try normalizeNetworkPattern(rest)
            return Rule(kind: .network, pattern: normalized)
        }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            let normalized = try normalizeNetworkPattern(trimmed)
            return Rule(kind: .network, pattern: normalized)
        }
        if lower.hasPrefix("edit:") || lower.hasPrefix("write:") {
            let idx = trimmed.firstIndex(of: ":")!
            let rest = trimmed[trimmed.index(after: idx)...].trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = try normalizeWritePattern(rest)
            return Rule(kind: .write, pattern: normalized)
        }
        if lower.hasPrefix("run:") || lower.hasPrefix("cmd:") || lower.hasPrefix("command:") {
            let idx = trimmed.firstIndex(of: ":")!
            let rest = trimmed[trimmed.index(after: idx)...].trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = try normalizeCommandPattern(rest)
            return Rule(kind: .command, pattern: normalized)
        }
        if lower.hasPrefix("git:") {
            let normalized = lower.trimmingCharacters(in: .whitespacesAndNewlines)
            if alwaysPromptGitScopes.contains(normalized) {
                throw ParseError.forcePromptGitAction(normalized)
            }
            guard normalized == "git:stage" || normalized == "git:unstage" || normalized == "git:*" else {
                throw ParseError.invalidPattern("Allowed Git allowlist rules: git:stage, git:unstage, or git:*.")
            }
            return Rule(kind: .write, pattern: normalized)
        }
        let normalized = try normalizeWritePattern(trimmed)
        return Rule(kind: .write, pattern: normalized)
    }

    private static func normalizeNetworkPattern(_ raw: String) throws -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty else {
            throw ParseError.invalidPattern("Specify a host or wildcard after web:, such as web:docs.swift.org or web:*.github.com.")
        }
        if s == "*" || s == "**" { return "*" }
        if s.hasPrefix("http://") || s.hasPrefix("https://") {
            guard let url = URL(string: s), let host = url.host?.lowercased(), !host.isEmpty else {
                throw ParseError.invalidPattern("Could not read host from '\(raw)'.")
            }
            s = host
        }
        if let slash = s.firstIndex(of: "/") {
            s = String(s[..<slash])
        }
        while s.hasSuffix(".") { s.removeLast() }
        guard !s.isEmpty, !s.contains(" ") else {
            throw ParseError.invalidPattern("Invalid host pattern '\(raw)'.")
        }
        return s
    }

    private static func normalizeWritePattern(_ raw: String) throws -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while s.hasPrefix("./") { s = String(s.dropFirst(2)) }
        while s.hasPrefix("/") { s = String(s.dropFirst()) }
        guard !s.isEmpty else {
            throw ParseError.invalidPattern("Specify a file path or glob pattern, such as README.md or docs/*.md.")
        }
        if s.split(separator: "/").contains("..") {
            throw ParseError.invalidPattern("Allowlist patterns stay inside the working folder (cannot contain '..').")
        }
        if s.hasSuffix("/") {
            s += "**"
        }
        return s
    }

    private static func normalizeCommandPattern(_ raw: String) throws -> String {
        let collapsed = raw.split(whereSeparator: \.isWhitespace).map(String.init).joined(separator: " ")
        guard !collapsed.isEmpty else {
            throw ParseError.invalidPattern("Specify a command prefix after run:, such as run:swift test or run:pytest.")
        }
        if collapsed == "*" || collapsed == "**" {
            throw ParseError.invalidPattern("Wildcard run:* is not allowed. Allow specific prefixes such as run:swift test or run:pytest.")
        }
        let safety = WorkspaceRunner.isDangerousCommand(collapsed)
        if safety.dangerous {
            throw ParseError.invalidPattern(safety.reason ?? "This command always asks for confirmation and cannot be added to the allowlist.")
        }
        return "run:\(collapsed.lowercased())"
    }

    // MARK: - Matching

    /// True when `action` is covered by `rule`. Locked lines, protected paths, and other `forcePrompt` actions never match.
    static func matches(_ rule: Rule, action: ToolAction) -> Bool {
        guard !action.forcePrompt else { return false }
        guard rule.kind == action.kind else { return false }
        let target = (action.kind == .command ? (action.matchTarget ?? action.scope) : action.scope)
        return matches(kind: rule.kind, pattern: rule.pattern, scope: target, tool: action.tool)
    }

    static func matches(
        kind: ToolAction.Kind,
        pattern rawPattern: String,
        scope rawScope: String,
        tool: String = ""
    ) -> Bool {
        let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { return false }

        switch kind {
        case .network:
            let p = pattern.lowercased()
            let s = rawScope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if p == "*" || p == "**" { return true }
            if p == s { return true }
            if p.hasPrefix("*.") {
                let domain = String(p.dropFirst(2))
                if s == domain || s.hasSuffix("." + domain) {
                    return true
                }
            }
            return globMatch(pattern: p, text: s, pathAware: false)

        case .write:
            let s = rawScope.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\\", with: "/")
            if s.hasPrefix("git:") {
                let p = pattern.lowercased()
                let sl = s.lowercased()
                if alwaysPromptGitScopes.contains(sl) { return false }
                if p == "git:*" { return sl == "git:stage" || sl == "git:unstage" }
                return p == sl
            }
            // Git rules never match file edits, and bare `*`/`**` matches unlocked file edits only.
            if pattern.lowercased().hasPrefix("git:") { return false }
            if !tool.isEmpty && tool != "workspace_edit_file" && tool != "workspace_write_file" {
                return false
            }
            var p = pattern.replacingOccurrences(of: "\\", with: "/")
            while p.hasPrefix("./") { p = String(p.dropFirst(2)) }
            while p.hasPrefix("/") { p = String(p.dropFirst()) }
            if p.hasSuffix("/") { p += "**" }

            var cleanScope = s
            while cleanScope.hasPrefix("./") { cleanScope = String(cleanScope.dropFirst(2)) }
            while cleanScope.hasPrefix("/") { cleanScope = String(cleanScope.dropFirst()) }

            if p == "*" || p == "**" { return true }
            return globMatch(pattern: p, text: cleanScope, pathAware: true)

        case .command:
            let pRaw = pattern.lowercased().hasPrefix("run:") ? String(pattern.lowercased().dropFirst(4)) : pattern.lowercased()
            let sRaw = rawScope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let scopeCmd = sRaw.hasPrefix("run:") ? String(sRaw.dropFirst(4)) : sRaw
            let pTokens = WorkspaceRunner.tokenizeWhitespace(pRaw)
            let sTokens = WorkspaceRunner.tokenizeWhitespace(scopeCmd)
            guard !pTokens.isEmpty, sTokens.count >= pTokens.count else { return false }
            return Array(sTokens.prefix(pTokens.count)) == pTokens
        }
    }

    /// True when `action` is an unlocked workspace file edit/write eligible for auto-edit mode.
    static func isAutoEditEligible(_ action: ToolAction) -> Bool {
        guard !action.forcePrompt, action.kind == .write else { return false }
        return action.tool == "workspace_edit_file" || action.tool == "workspace_write_file"
    }

    /// Glob matcher supporting `*`, `?`, and `**` (including `dir/**/*.md` matching `dir/a.md`
    /// while respecting path-segment boundaries so `docs/**/readme.md` never matches `docs/not_readme.md`).
    static func globMatch(pattern: String, text: String, pathAware: Bool) -> Bool {
        guard pattern.count <= 512 else { return false }
        let p = Array(pattern)
        let t = Array(text)
        var memo: [Int: Bool] = [:]
        let stride = t.count + 1

        func match(_ pi: Int, _ ti: Int) -> Bool {
            let key = pi * stride + ti
            if let cached = memo[key] { return cached }
            let result: Bool
            if pi == p.count {
                result = ti == t.count
            } else if pathAware, p[pi] == "*", pi + 1 < p.count, p[pi + 1] == "*" {
                // Consume consecutive `*` as `**`
                var nextPi = pi + 2
                while nextPi < p.count && p[nextPi] == "*" { nextPi += 1 }
                if nextPi < p.count && p[nextPi] == "/" {
                    // `**/` matches zero or more whole directory segments at a segment boundary.
                    let atBoundary = (ti == 0) || (t[ti - 1] == "/")
                    if atBoundary && match(nextPi + 1, ti) {
                        result = true
                    } else if atBoundary {
                        var k = ti
                        var matched = false
                        while k < t.count {
                            if t[k] == "/" && match(nextPi + 1, k + 1) {
                                matched = true
                                break
                            }
                            k += 1
                        }
                        result = matched
                    } else {
                        result = false
                    }
                } else {
                    // Trailing `**` matches anything remaining (including `/`).
                    result = match(nextPi, ti) || (ti < t.count && match(pi, ti + 1))
                }
            } else if p[pi] == "*" {
                // Single `*` matches zero or more chars, stopping at `/` when path-aware.
                result = match(pi + 1, ti) || (ti < t.count && (!pathAware || t[ti] != "/") && match(pi, ti + 1))
            } else if p[pi] == "?" {
                result = ti < t.count && (!pathAware || t[ti] != "/") && match(pi + 1, ti + 1)
            } else {
                result = ti < t.count && p[pi] == t[ti] && match(pi + 1, ti + 1)
            }
            memo[key] = result
            return result
        }

        return match(0, 0)
    }
}
