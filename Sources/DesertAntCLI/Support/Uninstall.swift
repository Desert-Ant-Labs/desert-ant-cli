import ArgumentParser
import Foundation

struct Uninstall: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "uninstall",
        abstract: "Remove the Desert Ant CLI, local settings, and optionally the model cache."
    )

    @Flag(name: [.customShort("y"), .customLong("yes")], help: "Confirm uninstall without prompting.")
    var yes = false

    @Flag(name: .long, help: "Confirm uninstall without prompting.")
    var force = false

    @Flag(name: .customLong("keep-cache"), help: "Keep downloaded models in the shared model cache.")
    var keepCache = false

    @Flag(name: .customLong("dry-run"), help: "List what would be removed without deleting anything.")
    var dryRun = false

    @OptionGroup var options: GlobalOptions

    var isConfirmed: Bool { yes || force }

    enum InstallMethod: String, Encodable, Equatable {
        case script = "script"
        case homebrew = "homebrew"
        case mise = "mise"
        case scoop = "scoop"
        case source = "source"

        var managerName: String {
            switch self {
            case .homebrew: "Homebrew"
            case .mise: "mise"
            case .scoop: "Scoop"
            case .script, .source: rawValue
            }
        }
    }

    enum TargetKind: String, Encodable, Equatable {
        case config = "config"
        case runtimeCache = "runtime-cache"
        case sessions = "sessions"
        case history = "history"
        case skill = "skill"
        case modelCache = "model-cache"
        case binaryLink = "binary-link"
        case installDir = "install-dir"
    }

    struct Target: Encodable, Equatable {
        let kind: TargetKind
        let label: String
        let path: String
        let sizeBytes: Int64
        /// For shared files like `~/.codex/AGENTS.md`, remove only the marked desertant section.
        let sectionOnly: Bool
    }

    struct Plan: Equatable {
        let installMethod: InstallMethod
        let keepCache: Bool
        let items: [Target]
        let preservedWorkspacePath: String?
        let keptCachePath: String?
        let externalUninstallCommand: String?
    }

    struct ApplyOutcome: Equatable {
        let deferredWindowsCleanupPath: String?
    }

    struct Report: Encodable, Equatable {
        let dryRun: Bool
        let removed: Bool
        let installMethod: InstallMethod
        let keepCache: Bool
        let items: [Target]
        let preservedWorkspacePath: String?
        let externalUninstallCommand: String?
    }

    static func detectInstallMethod(executablePath: String? = Bundle.main.executablePath) -> InstallMethod {
        guard let exe = executablePath, !exe.isEmpty else { return .source }
        let resolved = URL(fileURLWithPath: exe).resolvingSymlinksInPath().path
            .replacingOccurrences(of: "\\", with: "/")
        let raw = exe.replacingOccurrences(of: "\\", with: "/")
        for candidate in [resolved, raw] {
            if candidate.contains("/Cellar/") || candidate.contains("/homebrew/") || candidate.contains("/linuxbrew/") {
                return .homebrew
            }
            if candidate.contains("/mise/") {
                return .mise
            }
            if Release.isScoop(candidate) {
                return .scoop
            }
            if candidate.contains("/.build/") || candidate.contains("/DerivedData/") {
                return .source
            }
        }
        return .script
    }

    static func externalCommand(for method: InstallMethod) -> String? {
        switch method {
        case .homebrew:
            return "brew uninstall desertant"
        case .mise:
            return "mise uninstall \"ubi:\(Release.repo)\""
        case .scoop:
            return "scoop uninstall desertant"
        case .script, .source:
            return nil
        }
    }

    /// Safety guard ensuring `~/DesertAnt`, any configured working folder, `$HOME`, and shared system
    /// parent directories can never be added to an uninstall removal list.
    static func isProtectedUserPath(
        _ candidatePath: String,
        homeDir: String,
        savedWorkspacePath: String? = nil
    ) -> Bool {
        let trimmed = candidatePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        func normalize(_ raw: String) -> String {
            let std = URL(fileURLWithPath: raw).standardizedFileURL.path
                .replacingOccurrences(of: "\\", with: "/")
            if std.count > 1 && std.hasSuffix("/") {
                return String(std.dropLast())
            }
            return std
        }

        let normCandidate = normalize(trimmed)
        let lowerCandidate = normCandidate.lowercased()
        let isWindowsDriveRoot: Bool = {
            let chars = Array(lowerCandidate)
            return (chars.count == 2 && chars[0] >= "a" && chars[0] <= "z" && chars[1] == ":")
                || (chars.count == 3 && chars[0] >= "a" && chars[0] <= "z" && chars[1] == ":" && chars[2] == "/")
        }()
        if normCandidate == "/" || isWindowsDriveRoot {
            return true
        }

        let normHome = normalize(homeDir)
        let defaultWorkspace = normalize((homeDir as NSString).appendingPathComponent("DesertAnt"))
        var protectedExact: [String] = [
            normHome,
            defaultWorkspace,
            normalize((homeDir as NSString).appendingPathComponent(".local")),
            normalize((homeDir as NSString).appendingPathComponent(".local/bin")),
            normalize((homeDir as NSString).appendingPathComponent(".local/share")),
            normalize((homeDir as NSString).appendingPathComponent(".config")),
            normalize((homeDir as NSString).appendingPathComponent(".cache")),
            normalize((homeDir as NSString).appendingPathComponent("Library")),
            normalize((homeDir as NSString).appendingPathComponent("Library/Caches")),
            normalize((homeDir as NSString).appendingPathComponent("AppData")),
            normalize((homeDir as NSString).appendingPathComponent("AppData/Local")),
            normalize((homeDir as NSString).appendingPathComponent("AppData/Local/Programs")),
            normalize((homeDir as NSString).appendingPathComponent("AppData/Roaming")),
            "/usr",
            "/usr/bin",
            "/usr/local",
            "/usr/local/bin",
            "/opt/homebrew",
            "/opt/homebrew/bin",
        ]
        if let ws = savedWorkspacePath, !ws.isEmpty {
            protectedExact.append(normalize(ws))
        }

        for guarded in protectedExact {
            if normCandidate == guarded || lowerCandidate == guarded.lowercased() {
                return true
            }
        }

        // Block a working folder, anything inside one, and any folder that holds one, since
        // removing that folder would take the user's files with it.
        let workspaceRoots = [defaultWorkspace] + (savedWorkspacePath.map { [normalize($0)] } ?? [])
        for root in workspaceRoots where !root.isEmpty {
            let lowerRoot = root.lowercased()
            if lowerCandidate == lowerRoot || lowerCandidate.hasPrefix(lowerRoot + "/")
                || lowerRoot.hasPrefix(lowerCandidate + "/") {
                return true
            }
        }
        return false
    }

    private static func itemExistsOrIsSymlink(atPath path: String) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: path) { return true }
        return (try? fm.attributesOfItem(atPath: path)) != nil
    }

    private static func itemSizeBytes(atPath path: String) -> Int64 {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: path) else { return 0 }
        let fileType = attrs[.type] as? FileAttributeType
        if fileType == .typeSymbolicLink {
            return 0
        }
        if fileType == .typeDirectory {
            return CacheLocation.directorySizeBytes(atPath: path)
        }
        return (attrs[.size] as? Int64) ?? 0
    }

    static func collectPlan(
        keepCache: Bool,
        executablePath: String? = Bundle.main.executablePath,
        homeDir: String = userHomeDirectory(),
        env: [String: String] = ProcessInfo.processInfo.environment,
        configDir: String? = nil,
        runtimeCacheDir: String? = nil,
        sessionsCacheDir: String? = nil,
        cliCacheDir: String? = nil,
        modelCacheRoot: String? = nil,
        scriptInstallDir: String? = nil,
        scriptBinDir: String? = nil,
        includeGlobalSkills: Bool = true,
        globalSkillPaths: [(label: String, path: String, sectionOnly: Bool)]? = nil
    ) -> Plan {
        let fm = FileManager.default
        let method = detectInstallMethod(executablePath: executablePath)

        let resolvedConfigDir = configDir ?? APIKey.file.deletingLastPathComponent().path
        let resolvedRuntimeCacheDir = runtimeCacheDir ?? UpdateCheck.file.deletingLastPathComponent().path
        let resolvedSessionsDir = sessionsCacheDir ?? (homeDir as NSString).appendingPathComponent(".cache/desert-ant")
        let resolvedCLICacheDir = cliCacheDir ?? (homeDir as NSString).appendingPathComponent(".cache/desert-ant-cli")
        let resolvedModelCache = modelCacheRoot ?? CacheLocation.root

        let workspaceConfigURL = URL(fileURLWithPath: resolvedConfigDir).appendingPathComponent("workspace.json")
        let savedWorkspacePath = WorkspaceConfig.load(from: workspaceConfigURL)?.path
        let defaultWorkspacePath = (homeDir as NSString).appendingPathComponent("DesertAnt")

        let preservedWorkspacePath: String? = {
            if fm.fileExists(atPath: defaultWorkspacePath) {
                return defaultWorkspacePath
            }
            if let saved = savedWorkspacePath, !saved.isEmpty, fm.fileExists(atPath: saved) {
                return saved
            }
            return nil
        }()

        var targets: [Target] = []
        var seenPaths: Set<String> = []

        func addTarget(kind: TargetKind, label: String, path: String, sectionOnly: Bool = false) {
            let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
            guard !seenPaths.contains(stdPath) else { return }
            guard !isProtectedUserPath(stdPath, homeDir: homeDir, savedWorkspacePath: savedWorkspacePath) else {
                return
            }
            guard itemExistsOrIsSymlink(atPath: path) else { return }
            if sectionOnly {
                guard let text = try? String(contentsOfFile: path, encoding: .utf8),
                      Skills.removingSection(from: text) != nil else {
                    return
                }
                seenPaths.insert(stdPath)
                targets.append(Target(kind: kind, label: label, path: path, sizeBytes: 0, sectionOnly: true))
                return
            }
            seenPaths.insert(stdPath)
            targets.append(Target(
                kind: kind,
                label: label,
                path: path,
                sizeBytes: itemSizeBytes(atPath: path),
                sectionOnly: false
            ))
        }

        addTarget(kind: .config, label: "CLI settings and saved API key", path: resolvedConfigDir)
        addTarget(kind: .runtimeCache, label: "Release check and load markers", path: resolvedRuntimeCacheDir)
        addTarget(kind: .sessions, label: "Saved chat sessions", path: resolvedSessionsDir)
        addTarget(kind: .history, label: "Chat input history", path: resolvedCLICacheDir)

        if includeGlobalSkills {
            let skillsList: [(label: String, path: String, sectionOnly: Bool)]
            if let globalSkillPaths {
                skillsList = globalSkillPaths
            } else {
                skillsList = [
                    ("Claude Code global skill", (homeDir as NSString).appendingPathComponent(".claude/skills/desertant"), false),
                    ("Pi global skill", (homeDir as NSString).appendingPathComponent(".pi/agent/skills/desertant"), false),
                    ("Codex global AGENTS.md section", (homeDir as NSString).appendingPathComponent(".codex/AGENTS.md"), true),
                ]
            }
            for item in skillsList {
                addTarget(kind: .skill, label: item.label, path: item.path, sectionOnly: item.sectionOnly)
            }
        }

        var keptCachePath: String? = nil
        if keepCache {
            if fm.fileExists(atPath: resolvedModelCache) {
                keptCachePath = resolvedModelCache
            }
        } else {
            addTarget(kind: .modelCache, label: "Downloaded model cache", path: resolvedModelCache)
            if modelCacheRoot == nil {
                let altCache = (homeDir as NSString).appendingPathComponent(".cache/desert-ant-models")
                addTarget(kind: .modelCache, label: "Downloaded model cache", path: altCache)
            }
        }

        if method == .script {
            #if os(Windows)
            let winHome = scriptInstallDir
                ?? env["DESERTANT_HOME"].flatMap { $0.isEmpty ? nil : WorkspaceConfig.expandPath($0) }
                ?? (env["LOCALAPPDATA"].flatMap { $0.isEmpty ? nil : ($0 as NSString).appendingPathComponent("Programs\\desertant") }
                    ?? (homeDir as NSString).appendingPathComponent("AppData\\Local\\Programs\\desertant"))
            addTarget(kind: .installDir, label: "Installed CLI files", path: winHome)
            #else
            let posixHome = scriptInstallDir
                ?? env["DESERTANT_HOME"].flatMap { $0.isEmpty ? nil : WorkspaceConfig.expandPath($0) }
                ?? (homeDir as NSString).appendingPathComponent(".local/share/desertant")
            let posixBin = scriptBinDir
                ?? env["DESERTANT_BIN"].flatMap { $0.isEmpty ? nil : WorkspaceConfig.expandPath($0) }
                ?? (homeDir as NSString).appendingPathComponent(".local/bin")

            addTarget(
                kind: .binaryLink,
                label: "CLI executable link (desertant)",
                path: (posixBin as NSString).appendingPathComponent("desertant")
            )
            addTarget(
                kind: .binaryLink,
                label: "CLI alias link (da)",
                path: (posixBin as NSString).appendingPathComponent("da")
            )

            if let exe = executablePath, !exe.isEmpty {
                let exeName = URL(fileURLWithPath: exe).lastPathComponent
                let resolvedExe = URL(fileURLWithPath: exe).resolvingSymlinksInPath().path
                let resolvedInstallHome = URL(fileURLWithPath: posixHome).resolvingSymlinksInPath().path
                if (exeName == "desertant" || exeName == "da"),
                   resolvedExe.hasPrefix(resolvedInstallHome + "/") {
                    addTarget(kind: .binaryLink, label: "CLI executable link (\(exeName))", path: exe)
                }
            }

            addTarget(kind: .installDir, label: "Installed CLI files", path: posixHome)
            #endif
        }

        return Plan(
            installMethod: method,
            keepCache: keepCache,
            items: targets,
            preservedWorkspacePath: preservedWorkspacePath,
            keptCachePath: keptCachePath,
            externalUninstallCommand: externalCommand(for: method)
        )
    }

    @discardableResult
    static func apply(
        _ plan: Plan,
        homeDir: String = userHomeDirectory()
    ) throws -> ApplyOutcome {
        let fm = FileManager.default
        var deferredWindowsPath: String? = nil

        for item in plan.items {
            guard !isProtectedUserPath(item.path, homeDir: homeDir, savedWorkspacePath: plan.preservedWorkspacePath) else {
                continue
            }
            guard itemExistsOrIsSymlink(atPath: item.path) else { continue }

            if item.sectionOnly {
                let text = try String(contentsOfFile: item.path, encoding: .utf8)
                guard let updated = Skills.removingSection(from: text) else { continue }
                if updated.isEmpty {
                    try fm.removeItem(atPath: item.path)
                } else {
                    try updated.write(toFile: item.path, atomically: true, encoding: .utf8)
                }
                continue
            }

            #if os(Windows)
            if item.kind == .installDir {
                do {
                    try fm.removeItem(atPath: item.path)
                } catch {
                    if fm.fileExists(atPath: item.path) {
                        scheduleWindowsDirectoryCleanup(atPath: item.path)
                        deferredWindowsPath = item.path
                    }
                }
                continue
            }
            #endif

            try fm.removeItem(atPath: item.path)
        }

        return ApplyOutcome(deferredWindowsCleanupPath: deferredWindowsPath)
    }

    #if os(Windows)
    /// Windows locks a running `.exe` and loaded `.dll` files until the process exits.
    /// A short detached `cmd.exe` delay removes the install folder right after `da` terminates.
    private static func scheduleWindowsDirectoryCleanup(atPath path: String) {
        let escaped = path.replacingOccurrences(of: "\"", with: "\"\"")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: SearchPath.find("cmd") ?? #"C:\Windows\System32\cmd.exe"#)
        process.arguments = ["/d", "/c", "ping -n 2 127.0.0.1 >nul & rmdir /s /q \"\(escaped)\""]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }
    #endif

    private static func printPlanPreview(_ plan: Plan, out: Output) {
        let p = out.palette
        out.line()
        if plan.items.isEmpty {
            out.line("  \(p.dim("No local Desert Ant CLI files or settings found to remove."))")
        } else {
            out.line("  \(p.heading("Items to remove"))")
            for item in plan.items {
                let sizeText = item.sizeBytes > 0 ? " (\(CacheLocation.human(item.sizeBytes)))" : ""
                let note = item.sectionOnly ? " (desertant section only)" : ""
                out.line("  \(p.warn("•")) \(p.ink(item.label))\(p.dim(sizeText))\(p.faint(note))")
                out.line("    \(p.faint(item.path))")
            }
        }
        if let kept = plan.keptCachePath {
            out.line()
            out.line("  \(p.dim("Keeping model cache:")) \(p.faint(kept))")
        }
        if let ws = plan.preservedWorkspacePath {
            out.line()
            out.line("  \(p.ok("✓")) \(p.dim("Your working folder files will stay untouched:")) \(p.ink(ws))")
        }
        if let ext = plan.externalUninstallCommand {
            let manager = plan.installMethod.managerName
            out.line()
            out.line("  \(p.dim("Binary managed by \(manager). Run this afterward to remove the package:"))")
            out.line("    \(p.bold(ext))")
        }
        out.line()
    }

    func run() throws {
        let out = Output(options: options)
        let p = out.palette
        let plan = Self.collectPlan(keepCache: keepCache)

        if dryRun {
            if out.isJSON {
                out.emit(Report(
                    dryRun: true,
                    removed: false,
                    installMethod: plan.installMethod,
                    keepCache: keepCache,
                    items: plan.items,
                    preservedWorkspacePath: plan.preservedWorkspacePath,
                    externalUninstallCommand: plan.externalUninstallCommand
                ))
                return
            }
            Self.printPlanPreview(plan, out: out)
            out.line("  \(p.dim("Dry run: no files were removed."))")
            out.line()
            return
        }

        if plan.items.isEmpty {
            if out.isJSON {
                out.emit(Report(
                    dryRun: false,
                    removed: false,
                    installMethod: plan.installMethod,
                    keepCache: keepCache,
                    items: [],
                    preservedWorkspacePath: plan.preservedWorkspacePath,
                    externalUninstallCommand: plan.externalUninstallCommand
                ))
                return
            }
            out.line("\(p.dim("clean"))  no local Desert Ant CLI files to remove.")
            if let ws = plan.preservedWorkspacePath {
                out.line("  \(p.dim("Your files in \(ws) were left untouched."))")
            }
            if let ext = plan.externalUninstallCommand {
                out.line("  Run \(p.bold(ext)) to remove the \(plan.installMethod.rawValue) package.")
            }
            return
        }

        if !isConfirmed {
            if out.isJSON {
                throw RunError("Refusing to uninstall without --yes or --force. Pass --dry-run --json to preview or --yes --json to confirm.")
            }
            Self.printPlanPreview(plan, out: out)
            if !TerminalPrompt.isInteractive {
                out.warn("Refusing to uninstall without confirmation in a non-interactive terminal.")
                out.warn("Run again with `\(Invocation.name) uninstall --yes` to confirm, or `--dry-run` to preview.")
                throw ExitCode.failure
            }
            let proceed = TerminalPrompt.confirm("Uninstall Desert Ant CLI and remove these items?", defaultYes: false, palette: p)
            try TerminalPrompt.throwIfInterrupted()
            guard proceed else {
                out.line("  \(p.dim("cancelled"))")
                return
            }
        }

        let outcome = try Self.apply(plan)

        if out.isJSON {
            out.emit(Report(
                dryRun: false,
                removed: true,
                installMethod: plan.installMethod,
                keepCache: keepCache,
                items: plan.items,
                preservedWorkspacePath: plan.preservedWorkspacePath,
                externalUninstallCommand: plan.externalUninstallCommand
            ))
            return
        }

        out.line("\(p.accent("uninstalled"))  removed \(plan.items.count) item\(plan.items.count == 1 ? "" : "s").")
        if let deferred = outcome.deferredWindowsCleanupPath {
            out.line("  \(p.dim("Scheduled removal of \(deferred) after this process exits."))")
        }
        if let kept = plan.keptCachePath {
            out.line("  \(p.dim("Kept model cache at \(kept)."))")
        }
        if let ws = plan.preservedWorkspacePath {
            out.line("  \(p.dim("Your files in \(ws) were left untouched."))")
        }
        if let ext = plan.externalUninstallCommand {
            let manager = plan.installMethod.managerName
            out.line("  To remove the \(manager) binary itself, run: \(p.bold(ext))")
        }
    }
}
