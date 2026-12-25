import Foundation

/// Auto-detects whether a connected working folder is a code repository, a writing/notes
/// folder (such as an Obsidian vault or docs directory), or a mixed folder, and builds a
/// compact, deterministic Turn-1 project snapshot (~150-250 tokens).
///
/// Performance & KV-cache invariants:
/// - Uses a bounded shallow walk (max depth 2, max 120 sampled files, zero `git status` spawn)
///   so inspection completes in milliseconds even on 50,000-file monorepos.
/// - Callers cache the rendered Turn-1 `promptBlock` per workspace session so the system prompt
///   remains byte-identical across turns and preserves KV prefix cache hits.
enum WorkspaceProfile {
    enum Kind: String, Codable, Equatable, Sendable {
        case code
        case writing
        case mixed

        var displayLabel: String {
            switch self {
            case .code: return "Code project"
            case .writing: return "Writing folder"
            case .mixed: return "Workspace"
            }
        }
    }

    struct DetectedCommand: Codable, Equatable, Sendable {
        let label: String
        let command: String
    }

    struct NoteBrief: Codable, Equatable, Sendable {
        let path: String
        let words: Int
    }

    struct Summary: Codable, Equatable, Sendable {
        let kind: Kind
        let topEntries: [String]
        let codeFiles: Int
        let writingFiles: Int
        let totalSampledFiles: Int
        let isObsidianVault: Bool
        let detectedCommands: [DetectedCommand]
        let notableNotes: [NoteBrief]
        /// Every file, when there are few enough to name them all.
        var allFiles: [String] = []
        /// What the top-level folders hold, when they have folders of their own.
        var folders: [String] = []
        /// How many notes the sample has, because `notableNotes` stops at six.
        var noteCount = 0
    }

    static let maxListedFiles = 40

    private static let codeMarkerFiles: Set<String> = [
        "Package.swift", "Cargo.toml", "pyproject.toml", "pytest.ini", "setup.py",
        "go.mod", "package.json", "Makefile", "CMakeLists.txt", "pom.xml",
        "build.gradle", "build.gradle.kts", "Gemfile", "mix.exs", "pubspec.yaml",
    ]

    static var codeExtensions: Set<String> { FileKind.codeExtensions }

    private static let writingExtensions: Set<String> = [
        "md", "markdown", "mdx", "txt", "org", "rst", "adoc", "tex",
    ]

    private static let skipDirs: Set<String> = [
        ".git", ".hg", ".svn", "node_modules", ".build", "DerivedData",
        ".swiftpm", "__pycache__", ".venv", "venv", "target", ".next", "dist", "build",
    ]

    /// Inspects the workspace root using a fast shallow walk (max depth 2, up to 120 files).
    /// Set `includeNotes: false` for lightweight UI polling (`GET /v1/workspace`).
    static func inspect(workspace: WorkspaceScope, includeNotes: Bool = true) -> Summary {
        let fm = FileManager.default
        let root = workspace.rootURL

        let isObsidian = fm.fileExists(atPath: root.appendingPathComponent(".obsidian").path)
        let isGit = WorkspaceGit.isGitRepository(at: root)

        let rawTop = (try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let sortedTop = rawTop
            .filter { !WorkspaceScope.isDeniedPathComponent($0.lastPathComponent) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        let topNames = Set(sortedTop.map(\.lastPathComponent))
        let hasCodeMarker = !topNames.isDisjoint(with: codeMarkerFiles)

        // Detect concrete test/build commands without guessing non-existent targets.
        var detectedCommands: [DetectedCommand] = []
        var seenCmds: Set<String> = []
        func addCmd(_ label: String, _ command: String) {
            if seenCmds.insert(command).inserted {
                detectedCommands.append(DetectedCommand(label: label, command: command))
            }
        }
        if topNames.contains("Package.swift") { addCmd("Swift tests", "swift test") }
        if topNames.contains("Cargo.toml") { addCmd("Cargo tests", "cargo test") }
        if topNames.contains("pyproject.toml") || topNames.contains("pytest.ini") { addCmd("Python tests", "pytest") }
        if topNames.contains("go.mod") { addCmd("Go tests", "go test ./...") }
        if topNames.contains("package.json"),
           let pkgURL = try? workspace.resolve("package.json"),
           let data = try? WorkspaceScope.readBounded(from: pkgURL, maxBytes: 256 * 1024, limitLabel: "256KB"),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let scripts = obj["scripts"] as? [String: Any] {
            if scripts["test"] != nil { addCmd("Node tests", "npm test") }
            if scripts["build"] != nil { addCmd("Node build", "npm run build") }
        }
        if topNames.contains("Makefile"),
           let makeURL = try? workspace.resolve("Makefile"),
           let makeData = try? WorkspaceScope.readBounded(from: makeURL, maxBytes: 128 * 1024, limitLabel: "128KB"),
           let makeText = String(data: makeData, encoding: .utf8),
           makeText.split(separator: "\n").contains(where: { $0.hasPrefix("test:") }) {
            addCmd("Make tests", "make test")
        }

        var topEntries: [String] = []
        topEntries.reserveCapacity(min(18, sortedTop.count))
        for url in sortedTop.prefix(18) {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            topEntries.append(isDir ? "\(url.lastPathComponent)/" : url.lastPathComponent)
        }
        if sortedTop.count > 18 {
            topEntries.append("... (+\(sortedTop.count - 18) more)")
        }

        // Fast bounded shallow sample (depth <= 2, max 120 files, deterministic alphabetical order).
        var sampledFiles: [(rel: String, url: URL, bytes: Int)] = []
        var isComplete = true
        func sampleDirectory(_ dirURL: URL, relPrefix: String, depth: Int) {
            guard sampledFiles.count < 120 else { isComplete = false; return }
            let items = (try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            let ordered = items
                .filter { !WorkspaceScope.isDeniedPathComponent($0.lastPathComponent) }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            for item in ordered {
                if sampledFiles.count >= 120 { isComplete = false; return }
                let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey])
                if vals?.isSymbolicLink == true { continue }
                let name = item.lastPathComponent
                let rel = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"
                if vals?.isDirectory == true {
                    if depth < 2 && !skipDirs.contains(name) {
                        sampleDirectory(item, relPrefix: rel, depth: depth + 1)
                    } else {
                        isComplete = false
                    }
                } else {
                    sampledFiles.append((rel: rel, url: item, bytes: vals?.fileSize ?? 0))
                }
            }
        }
        sampleDirectory(root, relPrefix: "", depth: 0)

        var codeCount = 0
        var writingCount = 0
        var mdCandidates: [(rel: String, url: URL, bytes: Int)] = []
        for entry in sampledFiles {
            let ext = (entry.rel as NSString).pathExtension.lowercased()
            if codeExtensions.contains(ext) {
                codeCount += 1
            } else if writingExtensions.contains(ext) {
                writingCount += 1
                if ext == "md" || ext == "markdown" || ext == "mdx" || ext == "txt" {
                    mdCandidates.append(entry)
                }
            }
        }

        let kind: Kind = {
            if isObsidian && codeCount == 0 { return .writing }
            if hasCodeMarker && writingCount <= codeCount * 2 { return .code }
            if codeCount > 0 && writingCount == 0 { return .code }
            if writingCount > 0 && codeCount == 0 { return .writing }
            if isObsidian && writingCount >= codeCount { return .writing }
            if writingCount >= 3 && writingCount >= codeCount * 2 && !hasCodeMarker { return .writing }
            if codeCount >= 3 && codeCount >= writingCount * 2 { return .code }
            if isGit && hasCodeMarker { return .code }
            if writingCount > codeCount { return .writing }
            if codeCount > writingCount { return .code }
            return .mixed
        }()

        var notes: [NoteBrief] = []
        if includeNotes && (kind == .writing || isObsidian) {
            for item in mdCandidates.filter({ $0.bytes <= 128 * 1024 }).prefix(6) {
                if let url = try? workspace.resolve(item.rel),
                   let data = try? WorkspaceScope.readBounded(from: url, maxBytes: 128 * 1024, limitLabel: "128KB"),
                   let text = String(data: data, encoding: .utf8) {
                    notes.append(NoteBrief(path: item.rel, words: WorkspaceOutline.countWords(text)))
                }
            }
        }

        var folders: [String] = []
        for url in sortedTop.prefix(18) where !skipDirs.contains(url.lastPathComponent) {
            guard let topVals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  topVals.isSymbolicLink != true,
                  topVals.isDirectory == true else { continue }
            let inside = ((try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? [])
                .filter {
                    guard let v = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
                    return v.isSymbolicLink != true && v.isDirectory == true && !WorkspaceScope.isDeniedPathComponent($0.lastPathComponent)
                }
                .map(\.lastPathComponent).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            guard inside.count > 1 else { continue }
            let names = inside.prefix(maxListedFiles).joined(separator: ", ") + (inside.count > maxListedFiles ? ", and \(inside.count - maxListedFiles) more" : "")
            folders.append("\(url.lastPathComponent)/ has \(inside.count) folders: \(names)")
        }

        return Summary(
            kind: kind,
            topEntries: topEntries,
            codeFiles: codeCount,
            writingFiles: writingCount,
            totalSampledFiles: sampledFiles.count,
            isObsidianVault: isObsidian,
            detectedCommands: detectedCommands,
            notableNotes: notes,
            allFiles: isComplete && sampledFiles.count <= maxListedFiles ? sampledFiles.map(\.rel) : [],
            folders: Array(folders.prefix(4)),
            noteCount: mdCandidates.count
        )
    }

    /// Renders the first turn's context block for builds without Ant Stride from a cached summary.
    static func formatPromptBlock(from summary: Summary) -> String {
        var lines: [String] = []
        let vaultNote = summary.isObsidianVault ? " (Obsidian vault)" : ""
        lines.append("Workspace map (\(summary.kind.displayLabel)\(vaultNote)):")
        if !summary.topEntries.isEmpty {
            lines.append("Top-level: \(summary.topEntries.joined(separator: ", "))")
        }
        if !summary.detectedCommands.isEmpty {
            let cmds = summary.detectedCommands.prefix(3).map { "\($0.label): `\($0.command)`" }.joined(separator: "; ")
            lines.append("Detected project commands: \(cmds)")
        }
        if !summary.notableNotes.isEmpty {
            let noteList = summary.notableNotes.map { "\($0.path) (\($0.words) words)" }.joined(separator: ", ")
            lines.append("Notes: \(noteList)")
        }
        switch summary.kind {
        case .writing:
            lines.append("Writing workflow: read outline=true first on long drafts, edit by heading or small hunks, preserve frontmatter, [[wikilinks]], and the author's voice.")
        case .code:
            lines.append("Coding workflow: inspect symbols or outline first on large files, keep edits minimal, and verify changes with tests when available.")
        case .mixed:
            lines.append("Workflow: inspect file outlines first on large files and prefer targeted edits with workspace_edit_file.")
        }
        return lines.joined(separator: "\n")
    }

    static func promptBlock(
        from summary: Summary,
        useHarness: Bool = HarnessEngine.isHarnessEnabled
    ) -> String {
        guard useHarness else {
            return formatPromptBlock(from: summary)
        }
        return HarnessEngine.formatWorkspaceProfile(
            kindDisplayLabel: summary.kind.displayLabel,
            isCode: summary.kind == .code,
            isObsidianVault: summary.isObsidianVault,
            topEntries: summary.topEntries,
            allFiles: summary.allFiles,
            folders: summary.folders,
            detectedCommands: summary.detectedCommands.map { ($0.label, $0.command) },
            notableNotes: summary.notableNotes.map { ($0.path, $0.words) },
            noteCount: summary.noteCount,
            totalSampledFiles: summary.totalSampledFiles
        ) ?? formatPromptBlock(from: summary)
    }

    static func promptBlock(
        for workspace: WorkspaceScope,
        useHarness: Bool = HarnessEngine.isHarnessEnabled
    ) -> String {
        promptBlock(from: inspect(workspace: workspace, includeNotes: true), useHarness: useHarness)
    }
}
