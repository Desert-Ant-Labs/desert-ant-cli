import Foundation

/// Reusable skills / custom slash commands for both writers and coders, inspired by Claude Code
/// custom commands and Goose recipes, designed to work effortlessly for non-technical users.
///
/// Discovery order:
/// 1. Built-in starter pack (6 curated prompts for writing and coding).
/// 2. Global user skills: `~/.config/desertant/commands/*.md`.
/// 3. Project skills: `<workspace>/.desertant/commands/*.md` (strictly read-only prompt templates;
///    cannot shadow built-in skills, never escalate to `auto-edit`, reject symlinks and FIFOs).
///
/// Format: plain Markdown with an optional tiny frontmatter block (`description:`, `category:`,
/// `mode:`, `arguments:`). `$ARGUMENTS` is replaced with whatever follows `/skill`; if omitted,
/// arguments are appended cleanly under `Request:`.
enum SkillRegistry {
    enum Source: String, Codable, Equatable, Sendable {
        case builtIn = "built-in"
        case user = "user"
        case project = "project"
    }

    struct Skill: Codable, Equatable, Sendable {
        var schemaVersion: Int = 1
        /// Slash name without leading `/` (lowercase, letters/digits/`-`/`_`), for example `"proofread"`.
        let name: String
        let description: String
        let argumentsHint: String?
        /// `"writing"`, `"coding"`, or `"general"`.
        let category: String
        /// Optional preferred read-only mode (`"plan"`). Never escalates to `"auto-edit"`.
        let preferredMode: String?
        let source: Source
        let filePath: String?
        let promptTemplate: String

        var slashName: String { "/\(name)" }

        enum CodingKeys: String, CodingKey {
            case schemaVersion, name, description, argumentsHint, category, preferredMode, source, filePath, promptTemplate
        }

        init(
            schemaVersion: Int = 1,
            name: String,
            description: String,
            argumentsHint: String?,
            category: String,
            preferredMode: String?,
            source: Source,
            filePath: String?,
            promptTemplate: String
        ) {
            self.schemaVersion = schemaVersion
            self.name = name
            self.description = description
            self.argumentsHint = argumentsHint
            self.category = category
            self.preferredMode = preferredMode
            self.source = source
            self.filePath = filePath
            self.promptTemplate = promptTemplate
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
            self.name = try c.decode(String.self, forKey: .name)
            self.description = try c.decode(String.self, forKey: .description)
            self.argumentsHint = try c.decodeIfPresent(String.self, forKey: .argumentsHint)
            self.category = try c.decode(String.self, forKey: .category)
            self.preferredMode = try c.decodeIfPresent(String.self, forKey: .preferredMode)
            self.source = try c.decode(Source.self, forKey: .source)
            self.filePath = try c.decodeIfPresent(String.self, forKey: .filePath)
            self.promptTemplate = try c.decode(String.self, forKey: .promptTemplate)
        }
    }

    struct SkillSummary: Codable, Equatable, Sendable {
        let name: String
        let description: String
        let argumentsHint: String?
        let category: String
        let preferredMode: String?
        let source: String
    }

    static let maxSkillFileBytes = 32 * 1024
    static let maxCustomSkillsPerScope = 64

    /// Built-in starter skill names that untrusted project repos can never shadow.
    static let builtInNames: Set<String> = Set(builtIn.map(\.name))

    /// Reserved CLI and Web Chat command names that custom skills cannot shadow.
    static let reservedNames: Set<String> = Set(
        ChatSlashCommands.all.flatMap { cmd in
            let main = cmd.name.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            let aliases = (cmd.aliases ?? []).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() }
            return [main] + aliases
        } + [
            "skills", "commands", "load", "preset", "canvas", "entropy", "steps",
            "files", "folder", "settings", "theme", "reset", "temperature", "max",
            "benchmark", "workspace",
        ]
    )

    static var globalDirectory: URL {
        APIKey.file.deletingLastPathComponent().appendingPathComponent("commands", isDirectory: true)
    }

    static func projectDirectory(in workspace: WorkspaceScope) -> URL {
        workspace.rootURL.appendingPathComponent(".desertant/commands", isDirectory: true)
    }

    // MARK: - Built-In Starter Pack (Writing + Coding)

    static let builtIn: [Skill] = [
        Skill(
            name: "proofread",
            description: "Fix grammar, typos, and awkward phrasing while preserving your voice",
            argumentsHint: "[@file or text]",
            category: "writing",
            preferredMode: nil,
            source: .builtIn,
            filePath: nil,
            promptTemplate: """
            Proofread the text or referenced file carefully. Fix spelling, grammar, punctuation, and clunky phrasing while keeping the author's voice, structure, and meaning intact.
            - If a workspace file is referenced or connected, propose minimal targeted edits with workspace_edit_file and never touch locked lines.
            - Never introduce em dashes, en dashes, or corporate filler.
            - Briefly summarize what you fixed at the end.

            $ARGUMENTS
            """
        ),
        Skill(
            name: "tighten",
            description: "Make a draft shorter, clearer, and easier to scan without losing detail",
            argumentsHint: "[@file or section]",
            category: "writing",
            preferredMode: nil,
            source: .builtIn,
            filePath: nil,
            promptTemplate: """
            Tighten the text or referenced section so every sentence carries weight. Cut filler words, repetition, and hedging while preserving concrete facts, tone, and author voice.
            - If editing a workspace file, prefer heading or small-hunk edits with workspace_edit_file and keep locked lines untouched.
            - Avoid em dashes and en dashes; use periods, commas, or parentheses.

            $ARGUMENTS
            """
        ),
        Skill(
            name: "outline",
            description: "Draft a clear, structured heading outline before writing",
            argumentsHint: "<topic or @file>",
            category: "writing",
            preferredMode: "plan",
            source: .builtIn,
            filePath: nil,
            promptTemplate: """
            Build a clean, scannable heading outline for this topic or draft before writing full prose.
            - Include the core thesis or goal in 1 sentence, followed by ordered Markdown headings with 1 to 2 bullet points under each section and rough target word counts.
            - Do not edit files yet; wait for feedback on the structure first.

            $ARGUMENTS
            """
        ),
        Skill(
            name: "summarize",
            description: "Distill key points, decisions, and open questions from a file or note",
            argumentsHint: "[@file or topic]",
            category: "writing",
            preferredMode: nil,
            source: .builtIn,
            filePath: nil,
            promptTemplate: """
            Summarize the referenced file, notes, or text into three crisp parts:
            1. Bottom line (1 to 2 sentences)
            2. Key points or decisions (tight bullets)
            3. Open questions or next steps (only if any exist)

            $ARGUMENTS
            """
        ),
        Skill(
            name: "review",
            description: "Review recent Git changes or a file for bugs, edge cases, and clarity",
            argumentsHint: "[@file or diff]",
            category: "coding",
            preferredMode: "plan",
            source: .builtIn,
            filePath: nil,
            promptTemplate: """
            Act as a careful code reviewer. Inspect the referenced file or run read-only workspace_git (status and diff) to check recent changes.
            Report concrete findings ordered by severity (bugs, security/edge cases, missing tests, readability) with exact file paths and line numbers. Do not edit files unless asked afterward.

            $ARGUMENTS
            """
        ),
        Skill(
            name: "explain",
            description: "Explain how a file, function, or section works in plain English",
            argumentsHint: "[@file or symbol]",
            category: "coding",
            preferredMode: nil,
            source: .builtIn,
            filePath: nil,
            promptTemplate: """
            Explain the referenced file, symbol, or topic in clear, plain English without unnecessary jargon.
            Start with a 2-sentence overview of what it does and why it exists, then walk through the key moving parts and how they connect.

            $ARGUMENTS
            """
        ),
    ]

    // MARK: - Strict Directory Validation (Symlink-Safe)

    /// Validates `<workspace>/.desertant/commands` component-by-component so a symlinked
    /// `.desertant` or `commands` directory can never read, write, or delete outside the workspace.
    static func validatedProjectCommandsDirectory(
        in workspace: WorkspaceScope,
        createIfMissing: Bool
    ) throws -> URL? {
        let fm = FileManager.default
        let rootPath = workspace.rootURL.path
        let dotDir = workspace.rootURL.appendingPathComponent(".desertant", isDirectory: true)
        let cmdDir = dotDir.appendingPathComponent("commands", isDirectory: true)

        func verifyComponent(_ url: URL, mustExist: Bool) throws -> Bool {
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: url.path, isDirectory: &isDir)
            if !exists {
                // Also reject dangling symlinks via lstat/resourceValues.
                if let vals = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]),
                   vals.isSymbolicLink == true {
                    throw RunError("Refusing symlinked directory at '\(url.lastPathComponent)'.")
                }
                if mustExist { return false }
                return false
            }
            let vals = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            if vals?.isSymbolicLink == true || !isDir.boolValue {
                throw RunError("'\(url.lastPathComponent)' inside working folder must be a real directory (not a symlink or file).")
            }
            return true
        }

        let dotExists = try verifyComponent(dotDir, mustExist: !createIfMissing)
        if !dotExists {
            guard createIfMissing else { return nil }
            try fm.createDirectory(at: dotDir, withIntermediateDirectories: false)
        }
        let cmdExists = try verifyComponent(cmdDir, mustExist: !createIfMissing)
        if !cmdExists {
            guard createIfMissing else { return nil }
            try fm.createDirectory(at: cmdDir, withIntermediateDirectories: false)
        }

        let resolvedCmd = cmdDir.resolvingSymlinksInPath().standardizedFileURL.path
        let expectedCmd = URL(fileURLWithPath: rootPath, isDirectory: true)
            .appendingPathComponent(".desertant/commands", isDirectory: true)
            .standardizedFileURL.path
        guard WorkspaceScope.normalizedPathKey(resolvedCmd) == WorkspaceScope.normalizedPathKey(expectedCmd) else {
            throw RunError("Project commands directory resolves outside working folder.")
        }
        return cmdDir
    }

    // MARK: - Discovery & Parsing

    /// Loads all available skills (built-in -> optional global user -> project), sorted by category then name.
    /// Pass `globalDir: nil` for remote network clients so host personal skills are never disclosed.
    static func loadAll(
        workspace: WorkspaceScope? = nil,
        globalDir: URL? = globalDirectory
    ) -> [Skill] {
        var byName: [String: Skill] = [:]
        for skill in builtIn {
            byName[skill.name] = skill
        }
        var userNames: Set<String> = []
        if let globalDir {
            for skill in loadDirectory(globalDir, source: .user) {
                byName[skill.name] = skill
                userNames.insert(skill.name)
            }
        }
        if let workspace,
           let projDir = try? validatedProjectCommandsDirectory(in: workspace, createIfMissing: false) {
            for skill in loadDirectory(projDir, source: .project) {
                // Untrusted project repos cannot shadow built-in starter skills or the user's personal global skills.
                if builtInNames.contains(skill.name) || userNames.contains(skill.name) { continue }
                byName[skill.name] = skill
            }
        }
        return byName.values.sorted { a, b in
            if a.category != b.category { return a.category < b.category }
            return a.name < b.name
        }
    }

    static func resolve(
        slashCommand: String,
        workspace: WorkspaceScope? = nil,
        globalDir: URL? = globalDirectory
    ) -> Skill? {
        let clean = slashCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        guard !clean.isEmpty, !reservedNames.contains(clean) else { return nil }
        return loadAll(workspace: workspace, globalDir: globalDir).first { $0.name == clean }
    }

    /// Expands a skill prompt with the user's arguments (`$ARGUMENTS` / `{{args}}` replacement or clean append).
    static func expand(_ skill: Skill, arguments rawArgs: String) -> String {
        let args = rawArgs.trimmingCharacters(in: .whitespacesAndNewlines)
        if skill.promptTemplate.contains("$ARGUMENTS") || skill.promptTemplate.contains("{{args}}") {
            let replaced = skill.promptTemplate
                .replacingOccurrences(of: "$ARGUMENTS", with: args)
                .replacingOccurrences(of: "{{args}}", with: args)
            return replaced.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let base = skill.promptTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        if args.isEmpty { return base }
        return "\(base)\n\nRequest:\n\(args)"
    }

    static func summaries(for skills: [Skill]) -> [SkillSummary] {
        skills.map {
            SkillSummary(
                name: $0.name,
                description: $0.description,
                argumentsHint: $0.argumentsHint,
                category: $0.category,
                preferredMode: $0.preferredMode,
                source: $0.source.rawValue
            )
        }
    }

    /// Validates a skill name (lowercase letters, digits, hyphens, underscores; 1 to 32 chars; non-reserved).
    static func normalizeSkillName(_ raw: String, allowBuiltInOverride: Bool = false) throws -> String {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        guard !clean.isEmpty, clean.count <= 32 else {
            throw RunError("Skill name must be 1 to 32 characters (letters, digits, hyphens, or underscores).")
        }
        guard clean.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
              clean.first?.isLetter == true else {
            throw RunError("Skill name '\(clean)' must start with a letter and use only letters, digits, '-' or '_'.")
        }
        guard !reservedNames.contains(clean) else {
            throw RunError("'\(clean)' is a built-in command name. Choose a different skill name.")
        }
        if !allowBuiltInOverride && builtInNames.contains(clean) {
            throw RunError("'\(clean)' is a built-in skill name. Choose a custom skill name.")
        }
        return clean
    }

    /// Creates or updates a plain Markdown skill file in either the project (`.desertant/commands/`)
    /// or global (`~/.config/desertant/commands/`) directory.
    @discardableResult
    static func saveCustomSkill(
        name rawName: String,
        description: String,
        prompt: String,
        category: String = "general",
        preferredMode: String? = nil,
        workspace: WorkspaceScope? = nil,
        globalDir: URL = globalDirectory
    ) throws -> Skill {
        let isProjectTarget = workspace?.writable == true
        let name = try normalizeSkillName(rawName, allowBuiltInOverride: !isProjectTarget)
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrompt.isEmpty else {
            throw RunError("Skill instructions cannot be empty.")
        }
        let rawDesc = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalDesc = TerminalApprovalPrompt.sanitize(
            rawDesc.isEmpty ? firstSentenceSummary(of: cleanPrompt) : rawDesc,
            allowNewlines: false
        )
        let cleanCat = ["writing", "coding", "general"].contains(category.lowercased()) ? category.lowercased() : "general"
        // Security invariant: custom skills can request read-only `plan`, never `auto-edit`.
        let safeMode: String? = (preferredMode?.lowercased() == "plan") ? "plan" : nil

        var headerLines = [
            "---",
            "description: \(String(finalDesc.prefix(120)))",
            "category: \(cleanCat)",
        ]
        if let safeMode {
            headerLines.append("mode: \(safeMode)")
        }
        headerLines.append("---")
        let body = headerLines.joined(separator: "\n") + "\n\n" + cleanPrompt + "\n"
        let bodyData = Data(body.utf8)
        guard bodyData.count <= maxSkillFileBytes else {
            throw RunError("Skill file exceeds the 32KB size limit.")
        }

        let targetDir: URL
        let source: Source
        let fm = FileManager.default
        if let workspace, workspace.writable {
            guard let validated = try validatedProjectCommandsDirectory(in: workspace, createIfMissing: true) else {
                throw RunError("Could not prepare project commands directory.")
            }
            targetDir = validated
            source = .project
        } else {
            try fm.createDirectory(at: globalDir, withIntermediateDirectories: true)
            targetDir = globalDir
            source = .user
        }

        let fileURL = targetDir.appendingPathComponent("\(name).md")
        // Reject symlinked or directory target file before writing.
        if let vals = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]) {
            if vals.isSymbolicLink == true || vals.isDirectory == true {
                throw RunError("Refusing to overwrite symlink or directory at '\(name).md'.")
            }
        }
        let existingCount = ((try? fm.contentsOfDirectory(atPath: targetDir.path)) ?? [])
            .filter { $0.lowercased().hasSuffix(".md") }.count
        if !fm.fileExists(atPath: fileURL.path) && existingCount >= maxCustomSkillsPerScope {
            throw RunError("Maximum of \(maxCustomSkillsPerScope) custom skills reached in this scope.")
        }

        try WorkspaceScope.writeAtomically(bodyData, to: fileURL)
        return Skill(
            name: name,
            description: String(finalDesc.prefix(120)),
            argumentsHint: (cleanPrompt.contains("$ARGUMENTS") || cleanPrompt.contains("{{args}}")) ? "[input]" : nil,
            category: cleanCat,
            preferredMode: safeMode,
            source: source,
            filePath: fileURL.path,
            promptTemplate: cleanPrompt
        )
    }

    /// Removes the highest-precedence custom copy of `rawName` (project copy if present,
    /// otherwise user copy) without silently deleting both. Returns `(name, source)` if deleted.
    @discardableResult
    static func deleteCustomSkill(
        name rawName: String,
        workspace: WorkspaceScope? = nil,
        globalDir: URL = globalDirectory
    ) throws -> (name: String, source: Source)? {
        let name = try normalizeSkillName(rawName, allowBuiltInOverride: true)
        let fm = FileManager.default
        if let workspace,
           let projDir = try validatedProjectCommandsDirectory(in: workspace, createIfMissing: false) {
            let projFile = projDir.appendingPathComponent("\(name).md")
            if let vals = try? projFile.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
               vals.isSymbolicLink != true, vals.isRegularFile == true {
                guard workspace.writable else {
                    throw RunError("Skill '/\(name)' lives in read-only working folder '\(workspace.displayName)'. Reconnect writable to remove it.")
                }
                try fm.removeItem(at: projFile)
                return (name, .project)
            }
        }
        let userFile = globalDir.appendingPathComponent("\(name).md")
        if let vals = try? userFile.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
           vals.isSymbolicLink != true, vals.isRegularFile == true {
            try fm.removeItem(at: userFile)
            return (name, .user)
        }
        return nil
    }

    // MARK: - Directory Loader & Frontmatter Parser

    private static func loadDirectory(_ dir: URL, source: Source) -> [Skill] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return [] }
        guard let entries = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let mdFiles = entries
            .filter { $0.pathExtension.lowercased() == "md" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .prefix(maxCustomSkillsPerScope)

        var out: [Skill] = []
        for fileURL in mdFiles {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true else {
                continue
            }
            let stem = fileURL.deletingPathExtension().lastPathComponent
            guard let name = try? normalizeSkillName(stem, allowBuiltInOverride: source != .project) else { continue }
            guard let data = try? WorkspaceScope.readBounded(from: fileURL, maxBytes: maxSkillFileBytes, limitLabel: "32KB skill"),
                  let text = String(data: data, encoding: .utf8) else {
                continue
            }
            if let parsed = parseSkillMarkdown(name: name, text: text, source: source, filePath: fileURL.path) {
                out.append(parsed)
            }
        }
        return out
    }

    static func parseSkillMarkdown(
        name: String,
        text: String,
        source: Source,
        filePath: String?
    ) -> Skill? {
        let norm = text.replacingOccurrences(of: "\r\n", with: "\n")
        var description: String? = nil
        var argumentsHint: String? = nil
        var category = "general"
        var preferredMode: String? = nil
        var body = norm

        if norm.hasPrefix("---\n") {
            let lines = norm.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if let closeIdx = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
                for line in lines[1..<closeIdx] {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    var val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
                        if val.count >= 2 { val = String(val.dropFirst().dropLast()) }
                    }
                    let cleanVal = TerminalApprovalPrompt.sanitize(val, allowNewlines: false)
                    guard !cleanVal.isEmpty else { continue }
                    switch key {
                    case "description", "desc", "summary":
                        description = String(cleanVal.prefix(120))
                    case "arguments", "args":
                        argumentsHint = String(cleanVal.prefix(40))
                    case "category", "kind":
                        let low = cleanVal.lowercased()
                        if ["writing", "coding", "general"].contains(low) { category = low }
                    case "mode":
                        if cleanVal.lowercased() == "plan" { preferredMode = "plan" }
                    default:
                        break
                    }
                }
                body = lines[(closeIdx + 1)...].joined(separator: "\n")
            }
        }

        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBody.isEmpty else { return nil }
        let finalDesc = TerminalApprovalPrompt.sanitize(
            description ?? firstSentenceSummary(of: cleanBody),
            allowNewlines: false
        )
        if argumentsHint == nil && (cleanBody.contains("$ARGUMENTS") || cleanBody.contains("{{args}}")) {
            argumentsHint = "[input]"
        }
        return Skill(
            name: name,
            description: String(finalDesc.prefix(120)),
            argumentsHint: argumentsHint,
            category: category,
            preferredMode: preferredMode,
            source: source,
            filePath: filePath,
            promptTemplate: cleanBody
        )
    }

    private static func firstSentenceSummary(of text: String) -> String {
        let firstLine = text.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? text
        let stripped = firstLine.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        if stripped.count <= 72 { return stripped }
        return String(stripped.prefix(69)).trimmingCharacters(in: .whitespaces) + "..."
    }
}
