import Foundation

struct ModelStorageSelection: Sendable, Equatable {
    let cacheRoot: String?
    let modelsPath: String
    let usedDefault: Bool
}

enum ModelStoragePicker {
    enum Option: Equatable {
        case localDefault
        case external(StorageVolume)
        case savedCustom(String)
        case customPrompt
    }

    static func buildChoices(
        volumes: [StorageVolume],
        savedPath: String?,
        defaultRoot: String = CacheLocation.defaultRoot,
        defaultFreeBytes: UInt64? = DiskSpaceCheck.freeBytes(atPath: CacheLocation.defaultRoot),
        defaultExistingBytes: Int64 = {
            let root = CacheLocation.defaultRoot
            return FileManager.default.fileExists(atPath: root) ? CacheLocation.directorySizeBytes(atPath: root) : 0
        }()
    ) -> (choices: [PromptChoice<Option>], defaultIndex: Int) {
        var choices: [PromptChoice<Option>] = []
        var defaultIndex = 0

        let localIsCurrent = (savedPath == nil)
        var localParts = [CacheLocation.displayPath(defaultRoot)]
        if let free = defaultFreeBytes {
            localParts.append("\(LLMMemory.formatBytes(free)) free")
        }
        if defaultExistingBytes > 0 {
            localParts.append("\(CacheLocation.human(defaultExistingBytes)) cached")
        }
        choices.append(PromptChoice(
            value: .localDefault,
            title: "Local drive",
            subtitle: localParts.joined(separator: " · "),
            badge: localIsCurrent ? "current" : "default",
            badgeStyle: localIsCurrent ? .accent : .dim
        ))

        var matchedSavedVolume = false
        for vol in volumes {
            let isCurrent = (savedPath == vol.cacheRoot)
            if isCurrent {
                matchedSavedVolume = true
                defaultIndex = choices.count
            }
            var parts = [CacheLocation.displayPath(vol.modelsPath)]
            if let free = vol.freeBytes {
                parts.append("\(LLMMemory.formatBytes(free)) free")
            }
            if vol.existingCacheBytes > 0 {
                parts.append("\(CacheLocation.human(vol.existingCacheBytes)) cached")
            }
            choices.append(PromptChoice(
                value: .external(vol),
                title: vol.name,
                subtitle: parts.joined(separator: " · "),
                badge: isCurrent ? "current" : "external",
                badgeStyle: isCurrent ? .accent : .model
            ))
        }

        if let savedPath, !savedPath.isEmpty, !matchedSavedVolume {
            defaultIndex = choices.count
            let modelsDir = CacheLocation.modelsPath(forCacheRoot: savedPath)
            let unmounted = CacheLocation.unmountedVolumePath(for: modelsDir) != nil
            var parts = [CacheLocation.displayPath(modelsDir)]
            if unmounted {
                parts.append("not mounted")
            } else if let free = DiskSpaceCheck.freeBytes(atPath: modelsDir) {
                parts.append("\(LLMMemory.formatBytes(free)) free")
            }
            choices.append(PromptChoice(
                value: .savedCustom(savedPath),
                title: "Saved custom folder",
                subtitle: parts.joined(separator: " · "),
                badge: unmounted ? "unmounted" : "current",
                badgeStyle: unmounted ? .warn : .accent
            ))
        }

        choices.append(PromptChoice(
            value: .customPrompt,
            title: "Custom folder",
            subtitle: "Enter any local or external folder path"
        ))

        return (choices, defaultIndex)
    }

    static func summaryHint(volumes: [StorageVolume], defaultFreeBytes: UInt64?) -> String {
        var parts: [String] = []
        if let free = defaultFreeBytes {
            parts.append("Local drive (\(LLMMemory.formatBytes(free)) free)")
        } else {
            parts.append("Local drive")
        }
        if let first = volumes.first {
            if volumes.count == 1 {
                parts.append("external drive (\(first.name))")
            } else {
                parts.append("\(volumes.count) external drives")
            }
        } else {
            parts.append("external drive")
        }
        parts.append("or custom folder")
        return parts.joined(separator: ", ")
    }

    /// Runs the interactive model storage picker and persists the selection to `~/.config/desertant/cache.json`.
    static func chooseAndSave(
        title: String = "Where should downloaded models be stored?",
        allowBack: Bool,
        out: Output,
        palette p: Palette,
        configURL: URL = ModelCacheConfig.file
    ) throws -> PromptOutcome<ModelStorageSelection> {
        let volumes = CacheLocation.discoverExternalVolumes()
        let oldRoot = CacheLocation.root
        let oldSize = FileManager.default.fileExists(atPath: oldRoot)
            ? CacheLocation.directorySizeBytes(atPath: oldRoot)
            : 0
        let envOverride = CacheLocation.envOverride()
        let savedPath = ModelCacheConfig.load(from: configURL)?.path

        let plan = buildChoices(volumes: volumes, savedPath: savedPath)
        var highlightIndex = plan.defaultIndex

        let hint: String
        if let envOverride {
            hint = "DAL_CACHE_DIR (\(CacheLocation.displayPath(envOverride))) overrides saved settings in this shell"
        } else if volumes.isEmpty {
            hint = "Models download once and are shared across commands"
        } else {
            hint = "External drives detected; models download once and are shared across commands"
        }

        while true {
            let outcome = TerminalPrompt.chooseStep(
                title,
                hint: hint,
                choices: plan.choices,
                defaultIndex: highlightIndex,
                allowBack: allowBack,
                palette: p
            )
            switch outcome {
            case .back:
                return .back
            case .cancelled:
                try TerminalPrompt.throwIfInterrupted()
                return .cancelled
            case .selected(let picked):
                switch picked {
                case .localDefault:
                    try ModelCacheConfig.saveDefault(to: configURL)
                    let modelsDir = CacheLocation.defaultRoot
                    reportSaved(
                        modelsDir: modelsDir,
                        oldRoot: oldRoot,
                        oldSize: oldSize,
                        envOverride: envOverride,
                        out: out,
                        palette: p
                    )
                    return .selected(ModelStorageSelection(cacheRoot: nil, modelsPath: modelsDir, usedDefault: true))

                case .external(let vol):
                    do {
                        let normalized = try ModelCacheConfig.save(cacheRoot: vol.cacheRoot, to: configURL)
                        let modelsDir = CacheLocation.modelsPath(forCacheRoot: normalized)
                        reportSaved(
                            modelsDir: modelsDir,
                            oldRoot: oldRoot,
                            oldSize: oldSize,
                            envOverride: envOverride,
                            out: out,
                            palette: p
                        )
                        return .selected(ModelStorageSelection(cacheRoot: normalized, modelsPath: modelsDir, usedDefault: false))
                    } catch {
                        out.line("  \(p.warn("\(error)"))")
                        out.line()
                        if let idx = plan.choices.firstIndex(where: { $0.value == .external(vol) }) {
                            highlightIndex = idx
                        }
                        continue
                    }

                case .savedCustom(let existingPath):
                    do {
                        let normalized = try ModelCacheConfig.save(cacheRoot: existingPath, to: configURL)
                        let modelsDir = CacheLocation.modelsPath(forCacheRoot: normalized)
                        reportSaved(
                            modelsDir: modelsDir,
                            oldRoot: oldRoot,
                            oldSize: oldSize,
                            envOverride: envOverride,
                            out: out,
                            palette: p
                        )
                        return .selected(ModelStorageSelection(cacheRoot: normalized, modelsPath: modelsDir, usedDefault: false))
                    } catch {
                        out.line("  \(p.warn("\(error)"))")
                        out.line()
                        continue
                    }

                case .customPrompt:
                    let examplePath: String = {
                        #if os(Windows)
                        return "D:\\DesertAntModels or ~\\Models"
                        #elseif os(macOS)
                        return "/Volumes/SSD or ~/Models"
                        #else
                        return "/mnt/ssd or ~/Models"
                        #endif
                    }()
                    Terminal.writeError("  \(p.dim("Model folder path (e.g. \(examplePath), blank to go back):")) ")
                    let line = TerminalPrompt.readLineInterruptible()
                    try TerminalPrompt.throwIfInterrupted()
                    let raw = line?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if raw.isEmpty {
                        // Erase the prompt line and the "✓ ... Custom folder" summary line, then reopen picker.
                        TerminalPrompt.erasePreviousSummary(lines: 2)
                        highlightIndex = max(0, plan.choices.count - 1)
                        continue
                    }
                    do {
                        let normalized = try ModelCacheConfig.save(cacheRoot: raw, to: configURL)
                        let modelsDir = CacheLocation.modelsPath(forCacheRoot: normalized)
                        reportSaved(
                            modelsDir: modelsDir,
                            oldRoot: oldRoot,
                            oldSize: oldSize,
                            envOverride: envOverride,
                            out: out,
                            palette: p
                        )
                        return .selected(ModelStorageSelection(cacheRoot: normalized, modelsPath: modelsDir, usedDefault: false))
                    } catch {
                        out.line("  \(p.warn("\(error)"))")
                        out.line()
                        highlightIndex = max(0, plan.choices.count - 1)
                        continue
                    }
                }
            }
        }
    }

    private static func reportSaved(
        modelsDir: String,
        oldRoot: String,
        oldSize: Int64,
        envOverride: String?,
        out: Output,
        palette p: Palette
    ) {
        let freeSuffix: String = DiskSpaceCheck.freeBytes(atPath: modelsDir).map {
            " \(p.faint("(\(LLMMemory.formatBytes($0)) free)"))"
        } ?? ""
        out.line("  \(p.ok("✓")) \(p.dim("Model storage:")) \(p.ink(CacheLocation.displayPath(modelsDir)))\(freeSuffix)")
        if oldRoot != modelsDir && oldSize > 0 {
            out.line("  \(p.dim("Existing models in \(CacheLocation.displayPath(oldRoot)) (\(CacheLocation.human(oldSize))) were kept in place."))")
        }
        if let envOverride {
            out.line("  \(p.warn("DAL_CACHE_DIR=\(envOverride) is set in this shell and overrides the saved location until unset."))")
        }
    }
}
