import ArgumentParser
import Foundation

struct Cache: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cache",
        abstract: "Show, move, or clear the downloaded model cache."
    )

    enum Action: String, ExpressibleByArgument {
        case clean
        case clear
        case path
        case status
        case location
        case set
        case prune
    }

    @Argument(help: "Optional action: location (or set), path, status, prune, or clean (or clear).")
    var action: Action?

    @Argument(help: "Folder path when using `cache location <path>` or `cache set <path>`.")
    var directory: String?

    @Flag(name: .long, help: "Print only the cache directory.")
    var path = false

    @Flag(name: .long, help: "Reset model storage to the platform default location (with `cache location`).")
    var `default` = false

    @Flag(name: [.customLong("clean"), .customLong("clear")], help: "Delete every downloaded model.")
    var clean = false

    @Flag(name: [.long, .customLong("yes")], help: "Confirm --clean or prune without prompting.")
    var force = false

    @OptionGroup var options: GlobalOptions

    var wantsPath: Bool { path || action == .path }
    var wantsClean: Bool { clean || action == .clean || action == .clear }
    var wantsLocation: Bool { action == .location || action == .set }
    var wantsPrune: Bool { action == .prune }

    func validate() throws {
        if wantsPath && wantsClean {
            throw ValidationError("Pass either --path or --clean, not both.")
        }
        if wantsLocation && (wantsPath || wantsClean || wantsPrune) {
            throw ValidationError("Use `cache location` by itself, without --path, --clean, or prune.")
        }
        if wantsPrune && (wantsPath || wantsClean) {
            throw ValidationError("Use `cache prune` by itself, without --path or --clean.")
        }
        if !wantsLocation && (directory != nil || `default`) {
            throw ValidationError("Pass a folder or --default with `cache location` (for example: `\(Invocation.name) cache location /Volumes/SSD`).")
        }
        if directory != nil && `default` {
            throw ValidationError("Pass either a folder path or --default, not both.")
        }
    }

    struct Report: Encodable {
        let path: String
        let source: CacheLocation.Source
        let sizeBytes: Int64
        let size: String
        let freeDiskBytes: UInt64?
        let freeDisk: String?
        let nonPurgeableFreeBytes: UInt64?
        let reclaimableBytes: UInt64
        let downloaded: [String]
        let llms: [DownloadedLLMInfo]
    }

    struct LocationReport: Encodable {
        let path: String
        let cacheRoot: String?
        let source: CacheLocation.Source
        let freeDiskBytes: UInt64?
        let freeDisk: String?
    }

    func run() throws {
        let out = Output(options: options)

        if wantsLocation {
            try runLocation(out: out)
            return
        }

        if wantsPrune {
            runPrune(out: out)
            return
        }

        let root = CacheLocation.root

        if wantsPath {
            print(root)
            return
        }

        if wantsClean {
            guard force else {
                if out.isJSON {
                    throw RunError("Refusing to delete \(root) without --force. Run again with --clean --force to confirm.")
                }
                out.warn("This deletes every downloaded model under \(root), a directory other Desert Ant apps share.")
                out.warn("Run again with --clean --force to confirm, or `\(Invocation.name) rm <model>` to delete one model.")
                throw ExitCode.failure
            }
            if FileManager.default.fileExists(atPath: root) {
                try FileManager.default.removeItem(atPath: root)
            }
            if out.isJSON { out.emit(["cleaned": true]) } else {
                out.line("\(out.palette.accent("cleaned"))  the cache is empty.")
            }
            return
        }

        let bytes = CacheLocation.sizeBytes
        let freeBytes = CacheLocation.freeDiskBytes
        let nonPurgeable = DiskSpaceCheck.nonPurgeableFreeBytes(atPath: root)
        let reclaimable = CachePruner.scan(cacheRoot: root)
        let downloaded = CacheLocation.downloadedSpecialists
        let llms = CacheLocation.downloadedLLMs
        let source = CacheLocation.source
        if out.isJSON {
            out.emit(Report(
                path: root,
                source: source,
                sizeBytes: bytes,
                size: CacheLocation.human(bytes),
                freeDiskBytes: freeBytes,
                freeDisk: freeBytes.map(LLMMemory.formatBytes),
                nonPurgeableFreeBytes: nonPurgeable,
                reclaimableBytes: reclaimable.reclaimableBytes,
                downloaded: downloaded,
                llms: llms
            ))
            return
        }

        let p = out.palette
        let sourceTag: String = {
            switch source {
            case .default: return p.faint(" (default)")
            case .saved: return p.faint(" (saved)")
            case .environment: return p.faint(" (DAL_CACHE_DIR)")
            }
        }()
        out.line()
        out.line("\(p.dim("path         "))\(root)\(sourceTag)")
        if let missingMount = CacheLocation.unmountedVolumePath(for: root) {
            out.line("\(p.dim("status       "))\(p.warn("volume \(missingMount) is not mounted"))")
        }
        out.line("\(p.dim("cache size   "))\(CacheLocation.human(bytes))")
        if let freeBytes {
            let freeLabel = LLMMemory.formatBytes(freeBytes)
            let styled = freeBytes < 5 * 1_073_741_824 ? p.warn("\(freeLabel) free") : p.ok("\(freeLabel) free")
            out.line("\(p.dim("volume free  "))\(styled)")
        }
        if reclaimable.reclaimableBytes > 0 {
            let recLabel = LLMMemory.formatBytes(reclaimable.reclaimableBytes)
            out.line("\(p.dim("reclaimable  "))\(p.warn(recLabel)) \(p.faint("(\(reclaimable.items.count) stale \(reclaimable.items.count == 1 ? "item" : "items"); run `\(Invocation.name) cache prune --yes`)"))")
        }
        out.line("\(p.dim("specialists  "))\(downloaded.isEmpty ? p.dim("none downloaded yet") : downloaded.joined(separator: ", "))")
        if llms.isEmpty {
            out.line("\(p.dim("llms         "))\(p.dim("none downloaded yet"))")
        } else {
            out.line("\(p.dim("llms         "))\(llms.count) ready")
            for item in llms {
                let size = item.sizeBytes > 0 ? LLMMemory.formatBytes(item.sizeBytes) : "-"
                let label = "\(item.id) (\(item.edition), \(size))"
                out.line("               \(p.model(label))  \(p.faint(item.path))")
            }
        }
        out.line()
        out.line("\(p.faint("Change location with `\(Invocation.name) cache location`."))")
        out.line()
    }

    private func runLocation(out: Output) throws {
        let p = out.palette

        if `default` {
            try ModelCacheConfig.saveDefault()
            let activeRoot = CacheLocation.root
            let freeBytes = CacheLocation.freeDiskBytes
            if out.isJSON {
                out.emit(LocationReport(
                    path: activeRoot,
                    cacheRoot: CacheLocation.cacheRootOverride,
                    source: CacheLocation.source,
                    freeDiskBytes: freeBytes,
                    freeDisk: freeBytes.map(LLMMemory.formatBytes)
                ))
            } else {
                out.line("  \(p.ok("✓")) \(p.dim("Model storage reset to default:")) \(p.ink(CacheLocation.displayPath(CacheLocation.defaultRoot)))")
                if let envDir = CacheLocation.envOverride() {
                    out.line("  \(p.warn("DAL_CACHE_DIR=\(envDir) is set in this shell and overrides the saved location until unset."))")
                }
            }
            return
        }

        if let directory {
            let oldRoot = CacheLocation.root
            let oldSize = FileManager.default.fileExists(atPath: oldRoot)
                ? CacheLocation.directorySizeBytes(atPath: oldRoot)
                : 0
            let normalized = try ModelCacheConfig.save(cacheRoot: directory)
            let modelsDir = CacheLocation.modelsPath(forCacheRoot: normalized)
            let freeBytes = DiskSpaceCheck.freeBytes(atPath: modelsDir)
            if out.isJSON {
                out.emit(LocationReport(
                    path: CacheLocation.root,
                    cacheRoot: CacheLocation.cacheRootOverride,
                    source: CacheLocation.source,
                    freeDiskBytes: freeBytes,
                    freeDisk: freeBytes.map(LLMMemory.formatBytes)
                ))
            } else {
                let freeSuffix = freeBytes.map { " \(p.faint("(\(LLMMemory.formatBytes($0)) free)"))" } ?? ""
                out.line("  \(p.ok("✓")) \(p.dim("Model storage:")) \(p.ink(CacheLocation.displayPath(modelsDir)))\(freeSuffix)")
                if oldRoot != modelsDir && oldSize > 0 {
                    out.line("  \(p.dim("Existing models in \(CacheLocation.displayPath(oldRoot)) (\(CacheLocation.human(oldSize))) were kept in place."))")
                }
                if let envDir = CacheLocation.envOverride() {
                    out.line("  \(p.warn("DAL_CACHE_DIR=\(envDir) is set in this shell and overrides the saved location until unset."))")
                }
            }
            return
        }

        if out.isJSON || !TerminalPrompt.isInteractive {
            let activeRoot = CacheLocation.root
            let freeBytes = CacheLocation.freeDiskBytes
            if out.isJSON {
                out.emit(LocationReport(
                    path: activeRoot,
                    cacheRoot: CacheLocation.cacheRootOverride,
                    source: CacheLocation.source,
                    freeDiskBytes: freeBytes,
                    freeDisk: freeBytes.map(LLMMemory.formatBytes)
                ))
            } else {
                out.line(activeRoot)
            }
            return
        }

        out.line()
        _ = try ModelStoragePicker.chooseAndSave(
            allowBack: false,
            out: out,
            palette: p
        )
        out.line()
    }

    private func runPrune(out: Output) {
        let p = out.palette
        let result = CachePruner.prune(cacheRoot: CacheLocation.root, dryRun: !force)
        if out.isJSON {
            out.emit(result)
            return
        }
        guard !result.items.isEmpty else {
            out.line("  \(p.ok("✓")) \(p.dim("Cache is clean (\(CacheLocation.displayPath(result.cachePath)))."))")
            return
        }
        let heading = result.dryRun ? "Reclaimable cache" : "Pruned cache"
        out.line()
        out.line("  \(p.heading(heading))  \(p.faint(CacheLocation.displayPath(result.cachePath)))")
        out.line("  \(p.rule(min(Terminal.columns - 4, 80)))")
        for item in result.items {
            let sizeStr = item.bytes > 0 ? LLMMemory.formatBytes(item.bytes) : "0B"
            let paddedSize = sizeStr.count >= 8 ? sizeStr : String(repeating: " ", count: 8 - sizeStr.count) + sizeStr
            out.line("  \(p.dim(paddedSize))  \(p.ink(item.reason))")
        }
        let totalStr = LLMMemory.formatBytes(result.freedBytes)
        out.line()
        if result.dryRun {
            let count = result.items.count
            out.line("  \(p.warn("Dry run:")) \(p.ink(totalStr)) reclaimable across \(count) \(count == 1 ? "item" : "items").")
            out.line("  \(p.faint("Run `\(Invocation.name) cache prune --yes` to delete stale files. Saved chats are never touched."))")
        } else {
            out.line("  \(p.ok("✓")) \(p.dim("Freed \(totalStr) across \(result.removedCount) \(result.removedCount == 1 ? "item" : "items"). Saved chats were not touched."))")
        }
        out.line()
    }
}
