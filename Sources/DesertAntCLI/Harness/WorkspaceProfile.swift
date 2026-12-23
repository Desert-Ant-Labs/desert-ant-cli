import Foundation

/// Auto-detects whether a connected working folder is a code repository, a writing/notes
/// folder (such as an Obsidian vault or docs directory), or a mixed folder, and builds a
/// compact, deterministic Turn-1 project snapshot (~150-250 tokens) that stays stable for
/// KV prefix caching while saving small local models multiple discovery turns.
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
    }

    private static let codeMarkers: [(file: String, label: String, command: String)] = [
        ("Package.swift", "Swift tests", "swift test"),
        ("Cargo.toml", "Cargo tests", "cargo test"),
        ("pyproject.toml", "Python tests", "pytest"),
        ("pytest.ini", "Python tests", "pytest"),
        ("go.mod", "Go tests", "go test ./..."),
        ("package.json", "Node tests", "npm test"),
        ("Makefile", "Make check", "make test"),
    ]

    private static let codeExtensions: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "rs", "go", "c", "cc", "cpp",
        "h", "hpp", "m", "mm", "metal", "cu", "cuh", "comp", "java", "kt", "kts", "rb", "php",
        "cs", "zig", "sh", "bash", "zsh", "sql", "html", "css", "scss", "vue", "svelte",
    ]

    private static let writingExtensions: Set<String> = [
        "md", "markdown", "mdx", "txt", "org", "rst", "adoc", "tex",
    ]

    /// Inspects the workspace root and a bounded sample of entries to classify the folder
    /// and produce a deterministic snapshot suitable for Turn-1 system prompts and UI metadata.
    static func inspect(workspace: WorkspaceScope) -> Summary {
        let fm = FileManager.default
        let root = workspace.rootURL

        let isObsidian = fm.fileExists(atPath: root.appendingPathComponent(".obsidian").path)
        let isGit = WorkspaceGit.isGitRepository(at: root)

        var detectedCommands: [DetectedCommand] = []
        var seenCommands: Set<String> = []
        for marker in codeMarkers {
            let markerPath = root.appendingPathComponent(marker.file).path
            if fm.fileExists(atPath: markerPath) {
                if marker.file == "package.json",
                   let data = try? Data(contentsOf: URL(fileURLWithPath: markerPath)),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let scripts = obj["scripts"] as? [String: Any] {
                    if scripts["test"] != nil, seenCommands.insert("npm test").inserted {
                        detectedCommands.append(DetectedCommand(label: "Node tests", command: "npm test"))
                    }
                    if scripts["build"] != nil, seenCommands.insert("npm run build").inserted {
                        detectedCommands.append(DetectedCommand(label: "Node build", command: "npm run build"))
                    }
                } else if seenCommands.insert(marker.command).inserted {
                    detectedCommands.append(DetectedCommand(label: marker.label, command: marker.command))
                }
            }
        }

        // Top-level directory entries (sorted deterministically for KV cache stability).
        let rawTop = (try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let sortedTop = rawTop
            .filter { !WorkspaceScope.isDeniedPathComponent($0.lastPathComponent) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        var topEntries: [String] = []
        topEntries.reserveCapacity(min(18, sortedTop.count))
        for url in sortedTop.prefix(18) {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            topEntries.append(isDir ? "\(url.lastPathComponent)/" : url.lastPathComponent)
        }
        if sortedTop.count > 18 {
            topEntries.append("... (+\(sortedTop.count - 18) more)")
        }

        // Sample up to 120 files via the fast listing engine to classify code vs writing.
        let listed = (try? workspace.listFilesDetailed(limit: 120))?.entries ?? []
        var codeCount = 0
        var writingCount = 0
        var mdCandidates: [WorkspaceScope.FileEntry] = []

        for entry in listed {
            let ext = (entry.path as NSString).pathExtension.lowercased()
            if codeExtensions.contains(ext) {
                codeCount += 1
            } else if writingExtensions.contains(ext) {
                writingCount += 1
                if ext == "md" || ext == "markdown" || ext == "txt" {
                    mdCandidates.append(entry)
                }
            }
        }

        let hasCodeMarker = !detectedCommands.isEmpty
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

        // For writing folders, capture word counts for up to 6 key notes (capped at 128KB each)
        // in deterministic path order so the Turn-1 map stays KV-cacheable.
        var notes: [NoteBrief] = []
        if kind == .writing || isObsidian {
            let picked = mdCandidates
                .filter { $0.bytes <= 128 * 1024 }
                .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                .prefix(6)
            for item in picked {
                if let url = try? workspace.resolve(item.path),
                   let data = try? Data(contentsOf: url),
                   let text = String(data: data, encoding: .utf8) {
                    let words = WorkspaceOutline.countWords(text)
                    notes.append(NoteBrief(path: item.path, words: words))
                }
            }
        }

        return Summary(
            kind: kind,
            topEntries: topEntries,
            codeFiles: codeCount,
            writingFiles: writingCount,
            totalSampledFiles: listed.count,
            isObsidianVault: isObsidian,
            detectedCommands: detectedCommands,
            notableNotes: notes
        )
    }

    /// Renders a compact, deterministic Turn-1 context block (~150-250 tokens) for the system prompt.
    static func promptBlock(for workspace: WorkspaceScope) -> String {
        let summary = inspect(workspace: workspace)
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
}
