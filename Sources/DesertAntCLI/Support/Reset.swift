import ArgumentParser
import Foundation

/// Hidden command that clears local Desert Ant CLI state, for QA and fresh demos.
struct Reset: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reset",
        abstract: "Reset local Desert Ant CLI state (API key, update cache, skills, and model cache).",
        shouldDisplay: false
    )

    @Flag(name: .customLong("keep-models"), help: "Keep downloaded model weights in the cache.")
    var keepModels = false

    @Flag(name: .long, help: "Also remove global coding-agent skills from your home directory.")
    var global = false

    @Flag(name: .long, help: "Confirm removal without prompting.")
    var force = false

    @OptionGroup var options: GlobalOptions

    enum TargetKind: String, Encodable, Equatable {
        case apiKey = "api-key"
        case updateCache = "update-cache"
        case onboarding = "onboarding"
        case workspaceConfig = "workspace-config"
        case cacheConfig = "cache-config"
        case skill = "skill"
        case modelCache = "model-cache"
    }

    struct Target: Encodable, Equatable {
        let kind: TargetKind
        let label: String
        let path: String
        let sizeBytes: Int64
        /// For shared files like `AGENTS.md`, remove only the marked desertant section.
        let sectionOnly: Bool
    }

    struct Report: Encodable, Equatable {
        let dryRun: Bool
        let keepModels: Bool
        let items: [Target]
    }

    static func collectTargets(
        keepModels: Bool,
        includeGlobalSkills: Bool,
        apiKeyFile: URL = APIKey.file,
        updateCacheFile: URL = UpdateCheck.file,
        onboardingFile: URL = OnboardingState.file,
        workspaceConfigFile: URL = WorkspaceConfig.file,
        cacheConfigFile: URL = ModelCacheConfig.file,
        modelCacheRoot: String = CacheLocation.root,
        skillPaths: [(label: String, path: String, sectionOnly: Bool)]? = nil
    ) -> [Target] {
        let fm = FileManager.default
        var targets: [Target] = []

        if fm.fileExists(atPath: apiKeyFile.path) {
            let size = (try? fm.attributesOfItem(atPath: apiKeyFile.path)[.size] as? Int64) ?? 0
            targets.append(Target(
                kind: .apiKey,
                label: "Saved API key",
                path: apiKeyFile.path,
                sizeBytes: size,
                sectionOnly: false
            ))
        }

        if fm.fileExists(atPath: updateCacheFile.path) {
            let size = (try? fm.attributesOfItem(atPath: updateCacheFile.path)[.size] as? Int64) ?? 0
            targets.append(Target(
                kind: .updateCache,
                label: "Update check cache",
                path: updateCacheFile.path,
                sizeBytes: size,
                sectionOnly: false
            ))
        }

        if fm.fileExists(atPath: onboardingFile.path) {
            let size = (try? fm.attributesOfItem(atPath: onboardingFile.path)[.size] as? Int64) ?? 0
            targets.append(Target(
                kind: .onboarding,
                label: "First-run onboarding marker",
                path: onboardingFile.path,
                sizeBytes: size,
                sectionOnly: false
            ))
        }

        if fm.fileExists(atPath: workspaceConfigFile.path) {
            let size = (try? fm.attributesOfItem(atPath: workspaceConfigFile.path)[.size] as? Int64) ?? 0
            targets.append(Target(
                kind: .workspaceConfig,
                label: "Saved working folder setting (keeps your files)",
                path: workspaceConfigFile.path,
                sizeBytes: size,
                sectionOnly: false
            ))
        }

        if fm.fileExists(atPath: cacheConfigFile.path) {
            let size = (try? fm.attributesOfItem(atPath: cacheConfigFile.path)[.size] as? Int64) ?? 0
            targets.append(Target(
                kind: .cacheConfig,
                label: "Saved model storage location setting (keeps your models)",
                path: cacheConfigFile.path,
                sizeBytes: size,
                sectionOnly: false
            ))
        }

        let resolvedSkills: [(label: String, path: String, sectionOnly: Bool)]
        if let skillPaths {
            resolvedSkills = skillPaths
        } else {
            var list: [(String, String, Bool)] = []
            for agent in Skills.Agent.allCases {
                list.append((
                    "\(agent.displayName) skill (project)",
                    agent.destination(global: false),
                    agent == .codex
                ))
                if includeGlobalSkills {
                    list.append((
                        "\(agent.displayName) skill (global)",
                        agent.destination(global: true),
                        agent == .codex
                    ))
                }
            }
            resolvedSkills = list
        }

        for entry in resolvedSkills {
            guard fm.fileExists(atPath: entry.path) else { continue }
            if entry.sectionOnly {
                guard let content = try? String(contentsOfFile: entry.path, encoding: .utf8),
                      Skills.removingSection(from: content) != nil else {
                    continue
                }
                targets.append(Target(
                    kind: .skill,
                    label: entry.label,
                    path: entry.path,
                    sizeBytes: 0,
                    sectionOnly: true
                ))
            } else {
                let size = (try? fm.attributesOfItem(atPath: entry.path)[.size] as? Int64) ?? 0
                targets.append(Target(
                    kind: .skill,
                    label: entry.label,
                    path: entry.path,
                    sizeBytes: size,
                    sectionOnly: false
                ))
            }
        }

        if !keepModels, fm.fileExists(atPath: modelCacheRoot) {
            let size = CacheLocation.directorySizeBytes(atPath: modelCacheRoot)
            targets.append(Target(
                kind: .modelCache,
                label: "Downloaded model cache",
                path: modelCacheRoot,
                sizeBytes: size,
                sectionOnly: false
            ))
        }

        return targets
    }

    static func apply(_ targets: [Target]) throws {
        let fm = FileManager.default
        for item in targets {
            guard fm.fileExists(atPath: item.path) else { continue }
            if item.sectionOnly {
                let text = try String(contentsOfFile: item.path, encoding: .utf8)
                guard let updated = Skills.removingSection(from: text) else { continue }
                if updated.isEmpty {
                    try fm.removeItem(atPath: item.path)
                } else {
                    try updated.write(toFile: item.path, atomically: true, encoding: .utf8)
                }
            } else {
                try fm.removeItem(atPath: item.path)
            }
        }
    }

    func run() throws {
        let out = Output(options: options)
        let p = out.palette
        let targets = Self.collectTargets(keepModels: keepModels, includeGlobalSkills: global)

        if targets.isEmpty {
            if out.isJSON {
                out.emit(Report(dryRun: false, keepModels: keepModels, items: []))
            } else {
                out.line("\(p.dim("clean"))  nothing to reset.")
            }
            return
        }

        if !force {
            if out.isJSON {
                out.emit(Report(dryRun: true, keepModels: keepModels, items: targets))
                return
            }
            out.line()
            out.line("  \(p.heading("Items to remove"))")
            for item in targets {
                let sizeText = item.sizeBytes > 0 ? " (\(CacheLocation.human(item.sizeBytes)))" : ""
                let note = item.sectionOnly ? " (desertant section only)" : ""
                out.line("  \(p.warn("•")) \(p.ink(item.label))\(p.dim(sizeText))\(p.faint(note))")
                out.line("    \(p.faint(item.path))")
            }
            out.line()

            if !TerminalPrompt.isInteractive {
                out.line("  Run again with `\(Invocation.name) reset --force` to confirm.")
                out.line()
                return
            }

            guard TerminalPrompt.confirm("Remove these items?", defaultYes: false, palette: p) else {
                out.line("  \(p.dim("cancelled"))")
                return
            }
        }

        try Self.apply(targets)
        if out.isJSON {
            out.emit(Report(dryRun: false, keepModels: keepModels, items: targets))
        } else {
            out.line("\(p.accent("reset"))  cleared \(targets.count) item\(targets.count == 1 ? "" : "s").")
        }
    }
}
