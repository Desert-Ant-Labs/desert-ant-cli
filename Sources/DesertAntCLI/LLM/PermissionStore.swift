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
        var schemaVersion: Int
        var version: Int
        var alwaysAllowWeb: Bool

        init(schemaVersion: Int = 1, version: Int = 1, alwaysAllowWeb: Bool = false) {
            self.schemaVersion = schemaVersion
            self.version = version
            self.alwaysAllowWeb = alwaysAllowWeb
        }

        enum CodingKeys: String, CodingKey {
            case schemaVersion, version, alwaysAllowWeb
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
            self.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
            self.alwaysAllowWeb = try c.decodeIfPresent(Bool.self, forKey: .alwaysAllowWeb) ?? false
        }
    }

    struct ProjectSettings: Codable, Equatable, Sendable {
        var schemaVersion: Int
        var version: Int
        var autoEdit: Bool
        var allowWeb: Bool
        var rules: [Rule]
        var protectedPaths: [String]

        init(
            schemaVersion: Int = 1,
            version: Int = 1,
            autoEdit: Bool = false,
            allowWeb: Bool = false,
            rules: [Rule] = [],
            protectedPaths: [String] = []
        ) {
            self.schemaVersion = schemaVersion
            self.version = version
            self.autoEdit = autoEdit
            self.allowWeb = allowWeb
            self.rules = rules
            self.protectedPaths = protectedPaths
        }

        enum CodingKeys: String, CodingKey {
            case schemaVersion, version, autoEdit, allowWeb, rules, protectedPaths
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
            self.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
            self.autoEdit = try c.decodeIfPresent(Bool.self, forKey: .autoEdit) ?? false
            self.allowWeb = try c.decodeIfPresent(Bool.self, forKey: .allowWeb) ?? false
            self.rules = try c.decodeIfPresent([Rule].self, forKey: .rules) ?? []
            self.protectedPaths = try c.decodeIfPresent([String].self, forKey: .protectedPaths) ?? []
        }
    }

    /// Resolves whether a session in `workspace` should start in `auto-edit` mode.
    /// New writable folder sessions default to `auto-edit` unless `--ask` is passed or the project's
    /// saved `permissions.json` explicitly turned `autoEdit` off.
    static func defaultAutoEdit(
        for workspace: WorkspaceScope?,
        explicitAutoEdit: Bool,
        explicitAsk: Bool,
        projectPerms: ProjectSettings
    ) -> Bool {
        guard let ws = workspace, ws.writable else { return false }
        if explicitAsk { return false }
        if explicitAutoEdit { return true }
        if FileManager.default.fileExists(atPath: projectFile(in: ws).path) {
            return projectPerms.autoEdit
        }
        return true
    }

    /// Plain-language warning shown whenever auto-edit is turned on.
    static func autoEditWarning(folderName: String?) -> String {
        let target = (folderName?.isEmpty == false) ? folderName! : "the working folder"
        return "Auto-edit is on for \(target). Unlocked edits and safe build or test commands run without asking. Protected paths, locked lines, destructive Git actions, and shell commands still ask. Backups save to /history."
    }

    /// Plain-language warning shown when `--allow-all` / `--yolo` skips all approval prompts.
    static func allowAllWarning(folderName: String?) -> String {
        let scope = (folderName?.isEmpty == false) ? " in \(folderName!)" : ""
        return "All tool approvals are skipped (--allow-all)\(scope). File edits, Git actions, and shell commands run without asking."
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
        try IntegrationFileIO.withFileLock(for: url) {
            var root = IntegrationFileIO.readJSONObject(from: url)
            root["schemaVersion"] = 1
            root["version"] = 1
            root["alwaysAllowWeb"] = settings.alwaysAllowWeb
            root.removeValue(forKey: "autoEdit")
            try IntegrationFileIO.writeJSONObject(root, to: url)
        }
    }

    static func loadProject(in workspace: WorkspaceScope) -> ProjectSettings {
        loadProject(from: projectFile(in: workspace))
    }

    static func loadProject(from url: URL) -> ProjectSettings {
        guard let data = try? Data(contentsOf: url),
              var decoded = try? JSONDecoder().decode(ProjectSettings.self, from: data) else {
            return ProjectSettings()
        }
        // Sanitize rules even when written directly to disk by an external client so forbidden
        // patterns (`git:commit`, `run:*`, dangerous shell patterns, or `..`) can never bypass prompts.
        decoded.rules = decoded.rules.compactMap(sanitizeLoadedRule)
        decoded.protectedPaths = decoded.protectedPaths
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return decoded
    }

    /// Validates a deserialized rule against the same safety constraints as `parseRule`.
    static func sanitizeLoadedRule(_ rule: Rule) -> Rule? {
        switch rule.kind {
        case .write:
            let lower = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.hasPrefix("git:") {
                return try? parseRule(rule.pattern)
            }
            return try? parseRule("edit:\(rule.pattern)")
        case .network:
            return try? parseRule("web:\(rule.pattern)")
        case .command:
            let raw = rule.pattern.lowercased().hasPrefix("run:") ? rule.pattern : "run:\(rule.pattern)"
            return try? parseRule(raw)
        }
    }

    static func saveProject(_ settings: ProjectSettings, in workspace: WorkspaceScope) throws {
        try saveProject(settings, to: projectFile(in: workspace))
    }

    static func saveProject(_ settings: ProjectSettings, to url: URL) throws {
        try IntegrationFileIO.withFileLock(for: url) {
            var root = IntegrationFileIO.readJSONObject(from: url)
            var existingRulesByKey: [String: [String: Any]] = [:]
            if let rawRules = root["rules"] as? [[String: Any]] {
                for dict in rawRules {
                    if let k = dict["kind"] as? String, let p = dict["pattern"] as? String {
                        existingRulesByKey["\(k)|\(p)"] = dict
                    }
                }
            }
            let sanitizedRules = settings.rules.compactMap(sanitizeLoadedRule)
            let serializedRules: [[String: Any]] = sanitizedRules.map { rule in
                var dict = existingRulesByKey["\(rule.kind.rawValue)|\(rule.pattern)"] ?? [:]
                dict["kind"] = rule.kind.rawValue
                dict["pattern"] = rule.pattern
                return dict
            }
            root["schemaVersion"] = 1
            root["version"] = 1
            root["autoEdit"] = settings.autoEdit
            root["allowWeb"] = settings.allowWeb
            root["rules"] = serializedRules
            root["protectedPaths"] = settings.protectedPaths
            root.removeValue(forKey: "alwaysAllowWeb")
            try IntegrationFileIO.writeJSONObject(root, to: url)
        }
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
            throw ParseError.invalidPattern("Specify a command prefix after run:, such as run:swift test, run:pytest *, or run:read-only.")
        }
        let lower = collapsed.lowercased()
        if lower == "read-only" || lower == "read-only:*" || lower == "readonly" {
            return "run:read-only"
        }
        if collapsed == "*" || collapsed == "**" {
            throw ParseError.invalidPattern("Wildcard run:* is not allowed. Allow specific prefixes such as run:swift test *, run:pytest *, or run:read-only.")
        }

        // Allow safe argument-position globs (`*` and `?`) such as `run:swift test *`, `run:cat *`,
        // `run:ls *`, or `run:swift test --filter Foo*`, while still forbidding shell metacharacters,
        // wildcards in the binary or required subcommand, forbidden binaries, and dangerous flags.
        let tokens = WorkspaceRunner.tokenizeWhitespace(collapsed)
        guard let firstToken = tokens.first, !firstToken.isEmpty else {
            throw ParseError.invalidPattern("Specify a command prefix after run:, such as run:swift test or run:pytest.")
        }
        if firstToken.contains("*") || firstToken.contains("?") {
            throw ParseError.invalidPattern("Wildcards are not allowed in the executable name. Specify a command prefix such as run:swift test * or run:ls *.")
        }

        let bin = WorkspaceRunner.normalizeBinaryName(firstToken)
        if WorkspaceRunner.subcommandRunners.contains(bin) {
            guard tokens.count >= 2 else {
                throw ParseError.invalidPattern("Command '\(bin)' needs an explicit safe subcommand (for example run:swift test * or run:git diff *).")
            }
            if tokens[1].contains("*") || tokens[1].contains("?") {
                throw ParseError.invalidPattern("Wildcards are not allowed in the subcommand for '\(bin)'. Specify a safe subcommand such as run:\(bin) test *.")
            }
            if (bin == "python" || bin == "python3") && tokens.count >= 3 && tokens[1] == "-m" {
                if tokens[2].contains("*") || tokens[2].contains("?") {
                    throw ParseError.invalidPattern("Wildcards are not allowed in the Python module name (for example run:python3 -m pytest *).")
                }
            }
            if bin == "swift" && tokens[1].lowercased() == "package" && tokens.count >= 3 {
                if tokens[2].contains("*") || tokens[2].contains("?") {
                    throw ParseError.invalidPattern("Wildcards are not allowed in the swift package subcommand.")
                }
            }
        }

        // Validate every non-glob character and check safety by substituting `*`/`?` in argument
        // tokens with a harmless literal placeholder before running `isDangerousCommand`.
        let sanitizedTokens: [String] = tokens.enumerated().map { idx, tok in
            guard idx > 0 else { return tok }
            var replaced = tok
                .replacingOccurrences(of: "*", with: "arg")
                .replacingOccurrences(of: "?", with: "a")
            if replaced.isEmpty { replaced = "arg" }
            return replaced
        }
        let safety = WorkspaceRunner.isDangerousCommand(sanitizedTokens.joined(separator: " "))
        if safety.dangerous {
            throw ParseError.invalidPattern(safety.reason ?? "This command always asks for confirmation and cannot be added to the allowlist.")
        }
        return "run:\(lower)"
    }

    // MARK: - Matching

    /// True when `action` is covered by `rule`. Locked lines, protected paths, and other `forcePrompt` actions never match.
    static func matches(_ rule: Rule, action: ToolAction) -> Bool {
        guard !action.forcePrompt else { return false }
        guard rule.kind == action.kind else { return false }
        if action.kind == .command {
            let p = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if p == "run:read-only" || p == "read-only" {
                return action.scope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "run:read-only"
            }
            if matches(kind: .command, pattern: rule.pattern, scope: action.matchTarget ?? action.scope, tool: action.tool) {
                return true
            }
            if action.matchTarget != nil {
                return matches(kind: .command, pattern: rule.pattern, scope: action.scope, tool: action.tool)
            }
            return false
        }
        return matches(kind: rule.kind, pattern: rule.pattern, scope: action.scope, tool: action.tool)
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
            if !tool.isEmpty && !WorkspaceScope.isMutatingWorkspaceTool(tool) {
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
            if pRaw == "read-only" {
                return scopeCmd == "read-only"
            }
            var pTokens = WorkspaceRunner.tokenizeWhitespace(pRaw)
            let sTokens = WorkspaceRunner.tokenizeWhitespace(scopeCmd)
            guard !pTokens.isEmpty else { return false }
            // A trailing bare `*` token matches zero or more trailing arguments (`run:swift test *`
            // matches both `swift test` and `swift test --filter Foo`).
            while pTokens.count > 1 && (pTokens.last == "*" || pTokens.last == "**") {
                pTokens.removeLast()
            }
            guard sTokens.count >= pTokens.count else { return false }
            for idx in 0..<pTokens.count {
                let pt = pTokens[idx]
                let st = sTokens[idx]
                if pt.contains("*") || pt.contains("?") {
                    if !globMatch(pattern: pt, text: st, pathAware: false) {
                        return false
                    }
                } else if pt != st {
                    return false
                }
            }
            return true
        }
    }

    /// True when `action` is an unlocked workspace file edit/write or a safe direct-exec
    /// build/test/lint command eligible for auto-edit mode. Protected paths, locked lines,
    /// destructive Git actions, outside-workspace read-only commands, web requests, and unsafe
    /// shell commands stay ineligible.
    static func isAutoEditEligible(_ action: ToolAction) -> Bool {
        guard !action.forcePrompt else { return false }
        if action.kind == .write {
            return WorkspaceScope.isMutatingWorkspaceTool(action.tool)
        }
        if action.kind == .command {
            if action.scope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "run:read-only" {
                return false
            }
            return action.tool == WorkspaceRunner.toolName
        }
        return false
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
